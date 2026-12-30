import { createServer as http } from 'node:http';
import { createServer as https } from 'node:https';
import { spawnSync } from 'node:child_process';
import { lstatSync, unlinkSync, writeFileSync } from 'node:fs';
import { parseArgs } from 'node:util';
import { join } from 'node:path';
import { createBridge } from './bridge.ts';
import { CodexAgent } from './codex.ts';
import { pairingInvitation } from './invite.ts';
import { defaultPhone, phoneTarget } from './phone.ts';
import { lanAddress, lanCertificate, tailnetAddress } from './lan.ts';
import { proxyLive } from './live-proxy.ts';
import { project } from './projects.ts';
import { threadReader } from './threads.ts';
import { bridgeCommands } from './terminal.ts';
import { sendUSBInvite } from './usb.ts';

const { values } = parseArgs({ options: {
  'voice-replies':{type:'boolean'}, 'threads-only':{type:'boolean'}, project: {type:'string', multiple:true}, port:{type:'string', default:'8787'}, lan:{type:'string'},
  'pair-file':{type:'string'}, 'live-proxy':{type:'boolean'}, tailnet:{type:'boolean'},
}});
const browsing = values['threads-only'];
const replies = values['voice-replies'];
if (replies && !browsing) throw Error('Voice replies require --threads-only.');
if (browsing && (!values.project || values['live-proxy'] || values.lan !== undefined)) {
  throw Error('Use --threads-only with explicit projects and Tailscale or loopback only.');
}
const port = Number(values.port);
if (!Number.isInteger(port) || port < 1024 || port > 65535) throw Error('Choose a port between 1024 and 65535.');
function listener() {
  if (values.tailnet) {
    if (values.lan !== undefined) throw Error('Choose either --tailnet or --lan.');
    const address = tailnetAddress();
    return {address,tls:lanCertificate(address,'tailnet')};
  }
  if (values.lan !== undefined) {
    const address = lanAddress(values.lan);
    return {address,tls:lanCertificate(address)};
  }
  return {address:'127.0.0.1',tls:null};
}
const {address,tls} = listener();
const projects = values.project?.map((path, i) => project('project-' + (i+1), path))
  ?? [project('demo', join(import.meta.dirname, '../demo'), 'Demo')];
if (projects.length > 12 || new Set(projects.map(p => p.name)).size !== projects.length) {
  throw Error('Choose at most twelve projects with distinct folder names.');
}
const pairFile = values['pair-file'];
const phone = pairFile ? defaultPhone : phoneTarget();
if (pairFile === '') throw Error('Choose a new file path for --pair-file.');
if (!pairFile && !process.stdout.isTTY) throw Error('Use a local terminal or --pair-file <new file> to receive a code.');
let pairFileInode: number | undefined;
function removeCode() {
  if (pairFile && pairFileInode !== undefined) {
    try {
      if (lstatSync(pairFile).ino === pairFileInode) unlinkSync(pairFile);
    } catch { /* The owner can remove their code file manually. */ }
    pairFileInode = undefined;
  }
}
const bridge = browsing
  ? createBridge({projects,replies,threads:threadReader(projects),pairingConsumed:removeCode})
  : createBridge({projects,agent:new CodexAgent(),pairingConsumed:removeCode,legacyDrafts:phone.legacy});
function printInvite(url: string) {
  const terminal = process.stdout;
  if (!tls || pairFile !== undefined || process.platform !== 'darwin' || !terminal.isTTY ||
      process.env.TERM === 'dumb' || process.env.NO_COLOR !== undefined || terminal.getColorDepth() < 4) return;
  const locale = process.env.LC_ALL || process.env.LC_CTYPE || process.env.LANG;
  if (locale && !/utf-?8/i.test(locale)) return;

  // The URL contains only a private address and a certificate fingerprint. Keep
  // the one-time code separate and always leave manual entry available.
  const input = pairingInvitation(url, browsing, replies, phone.legacy);
  if (!input) return;
  const result = spawnSync('/usr/bin/swift', [join(import.meta.dirname, 'invite.swift')], {
    input, encoding: 'utf8',
    timeout: 8000, maxBuffer: 16384, stdio: 'pipe',
  });
  if (result.status !== 0 || !result.stdout) return;
  const rows = result.stdout.split('\n').slice(0, -1);
  if (!rows.length || rows.some(row => !/^[ ▀▄█]+$/.test(row))) return;
  if (terminal.columns <= rows[0].length || terminal.rows < rows.length + 3) {
    if (process.stdin.isTTY) console.log('Enlarge the terminal and type pair for a QR code.');
    return;
  }
  console.log('Scan with iPhone Camera to fill in the address. Enter the code separately.');
  const colors = terminal.getColorDepth() >= 8 ? '\x1b[38;5;16;48;5;231m' : '\x1b[30;107m';
  for (const row of rows) console.log(colors + row + '\x1b[0m');
}
function issueCode(url: string) {
  const code = bridge.pairCode();
  if (pairFile) {
    writeFileSync(pairFile, code, {mode:0o600, flag:'wx'});
    pairFileInode = lstatSync(pairFile).ino;
    console.log('One-use code written to the requested file. Expires in 5 minutes.');
  } else {
    printInvite(url);
    console.log('Pairing code (one use, 5 minutes): ' + code);
  }
}
const options = {headersTimeout:10000,requestTimeout:25000,maxHeaderSize:4096};
const server = tls
  ? https({...options,key:tls.key,cert:tls.cert,minVersion:'TLSv1.2'})
  : http(options);
server.on('request', (req,res) => {
  // Never send a Live credential through the Mac task authorization path.
  if (req.url === '/live/v1/session') void proxyLive(req,res,values['live-proxy'] ? fetch : null);
  else void bridge.handle(req,res);
});
server.on('error', () => {
  console.error('Cannot listen at that address. Check your network and port.');
  process.exitCode = 1;
});
server.listen(port, address, () => {
  const url = tls ? 'https://' + address + ':' + port + '#' + tls.fingerprint : 'http://127.0.0.1:' + port;
  console.log(replies ? 'Codex Display · Voice Replies · writes to saved conversations' : browsing ? 'Codex Display · Threads only (read-only)' : 'Codex Display bridge');
  console.log(url);
  console.log('Allowed projects:', projects.map(p => p.name).join(', '));
  if (values['live-proxy']) console.log('Live broker route enabled under /live with independent authorization.');
  else if (!browsing && tls && !pairFile) {
    const launcher = values.tailnet ? 'Start Live with Tailscale.command' : 'Start Live on Wi-Fi.command';
    console.log('Live is off. To use it, type quit and open ' + launcher);
  }
  issueCode(url);
  if (process.stdin.isTTY) {
    bridgeCommands(process.stdin,{
      pair: () => issueCode(url), revoke:bridge.revoke, quit:stop,
      usb: tls && !pairFile && process.platform === 'darwin' ? () => sendUSBInvite(url, undefined, browsing, replies, phone) : undefined,
      send: values['live-proxy'] && process.connected && process.send
        ? message => process.send?.(message)
        : undefined,
    });
  }
});
function stop() {
  bridge.close();
  server.close();
  server.closeAllConnections();
  process.exit(0);
}
process.once('SIGINT', stop);
process.once('SIGTERM', stop);
process.once('exit', removeCode);
