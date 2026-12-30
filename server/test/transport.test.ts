import assert from 'node:assert/strict';
import { test } from 'node:test';
import { spawn, spawnSync } from 'node:child_process';
import { createHash, X509Certificate } from 'node:crypto';
import { once } from 'node:events';
import { copyFileSync, existsSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { createServer as tls, get } from 'node:https';
import { tmpdir, type NetworkInterfaceInfo } from 'node:os';
import { join } from 'node:path';
import { setTimeout as wait } from 'node:timers/promises';
import { lanAddress, lanCertificate, privateAddress, tailnetAddress } from '../src/lan.ts';
import { proxyLive } from '../src/live-proxy.ts';
import { sendUSBInvite } from '../src/usb.ts';
import { pairingInvitation } from '../src/invite.ts';
import { phoneTarget } from '../src/phone.ts';

test('the local phone identity selects matching QR, USB and installed app schemes', async t => {
  const root = mkdtempSync(join(tmpdir(),'display-phone-'));
  t.after(() => rmSync(root,{recursive:true,force:true}));
  const file = join(root,'Local.xcconfig');
  assert.deepEqual(phoneTarget(file),{bundle:'app.codexdisplay',legacy:false});
  const bundle = 'org.example.codexvision';
  const address = 'https://100.64.1.2:8789#'+'a'.repeat(64);
  const setting = 'CODEX_DISPLAY_BUNDLE_ID = '+bundle+'\n';
  for (const legacy of [true,false]) {
    writeFileSync(file, setting + (legacy ? '' : 'CODEX_DISPLAY_LEGACY_CLIENT = NO'));
    const target = phoneTarget(file);
    assert.deepEqual(target,{bundle,legacy});
    const url = (legacy ? 'codexvision' : 'codexdisplay')+'://replies?address='+encodeURIComponent(address);
    assert.equal(pairingInvitation(address,true,true,target.legacy),url);
    const commands: string[][] = [];
    assert.ok(await sendUSBInvite(address,async args => {
      commands.push(args);
      return args[0] === 'list' ? {devices:[{identifier:'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee',properties:{
        hardware:{productFamily:'iPhone',fidelity:'physical'},
        connection:{state:'connected',pairingState:'paired',transportType:'usb'},
      }}]} : {process:{}};
    },true,true,target));
    assert.deepEqual(commands[1].slice(-2),[url,bundle]);
  }
  for (const invalid of ['', setting+setting, setting+'CODEX_DISPLAY_LEGACY_CLIENT = maybe', 'CODEX_DISPLAY_BUNDLE_ID = --bad']) {
    writeFileSync(file,invalid);
    assert.throws(() => phoneTarget(file),/Local.xcconfig/);
  }
});

test('USB sends just the same pinned address as the QR to one trusted wired iPhone', async () => {
  const url = 'https://100.64.1.2:8787#' + 'c'.repeat(64);
  const id = 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee';
  const hardware = { productFamily:'iPhone', fidelity:'physical' };
  const connection = { state:'connected', pairingState:'paired', transportType:'wired' };
  const phone = { identifier:id, properties:{hardware, connection} };
  const commands: string[][] = [];
  const run = async (args: string[]) => {
    commands.push(args);
    return args[0] === 'list' ? { devices:[phone] } : { process:{} };
  };
  assert.equal(await sendUSBInvite(url,run),true);
  assert.deepEqual(commands,[['list','devices'],['device','process','launch','--device',id,
    '--payload-url','codexdisplay://pair?address=' + encodeURIComponent(url),'app.codexdisplay']]);
  for (const malformed of [url + '&code=00000000',url + '#token','https://example.org:8787#'+'d'.repeat(64),
    'http://127.0.0.1:8787',url.split('#')[0]]) {
    assert.equal(await sendUSBInvite(malformed,run),false);
  }
  assert.equal(commands.length,2);
  for (const devices of [
    [], [phone,phone],
    [{...phone, properties:{hardware:{...hardware,fidelity:'simulator'},connection}}],
    [{...phone, properties:{hardware,connection:{...connection,transportType:'localNetwork'}}}],
    [{...phone, properties:{hardware,connection:{...connection,pairingState:'unpaired'}}}],
    [{...phone, properties:{hardware,connection:{...connection,state:'disconnected'}}}],
  ]) {
    const attempts: string[][] = [];
    assert.equal(await sendUSBInvite(url,async args => { attempts.push(args); return {devices}; }),false);
    assert.deepEqual(attempts,[['list','devices']]);
  }
  assert.equal(await sendUSBInvite(url,async () => { throw Error('Private Xcode diagnostics'); }),false);
});

test('only explicitly assigned RFC1918 addresses are eligible for LAN mode', () => {
  for (const host of ['127.0.0.1','::','0.0.0.0','example.com','192.168.1.300','192.167.1.1','172.32.1.1','8.8.8.8','10.1.1.2/8','100.64.1.2']) {
    assert.ok(!privateAddress(host));
  }
  const fake = (address: string) => [{address,internal:false} as NetworkInterfaceInfo];
  const interfaces = {en0:fake('192.168.1.9'), utun:fake('10.1.2.3')};
  assert.equal(lanAddress('auto', interfaces),'192.168.1.9');
  assert.equal(lanAddress('10.1.2.3', interfaces),'10.1.2.3');
  assert.throws(() => lanAddress('10.1.2.5',interfaces));
  assert.throws(() => lanAddress('auto',{...interfaces,en2:fake('172.16.0.4')}));
});

const tailnet = (address: string, internal = false) => ({utun8:[{address,internal} as NetworkInterfaceInfo]});
const running = (ip: string) => ({BackendState:'Running', HaveNodeKey:true, TailscaleIPs:[ip,'fd7a:115c:a1e0::1']});
const output = (data: unknown) => ({status:0, stdout:JSON.stringify(data)});

test('tailnet CLI checks local node status only, uses CLI mode and falls back only when the app is missing', () => {
  const app = '/Applications/Tailscale.app/Contents/MacOS/Tailscale';
  const ip = '100.80.10.21';
  const calls: string[] = [];
  assert.equal(tailnetAddress((file,args,opts) => {
    calls.push(file);
    assert.deepEqual(args,['status','--json','--peers=false']);
    assert.equal(opts.env?.TAILSCALE_BE_CLI,'1');
    assert.equal(opts.shell,false);
    assert.deepEqual(opts.stdio,['ignore','pipe','ignore']);
    assert.ok(opts.timeout && opts.maxBuffer);
    if (file === app) return {status:null,stdout:'',error:Object.assign(Error(),{code:'ENOENT'})};
    return output(running(ip));
  },tailnet(ip)),ip);
  assert.deepEqual(calls,[app,'tailscale']);
  for (const attempt of [
    {status:1,stdout:'account detail'},
    {status:null,stdout:'',error:Object.assign(Error('account detail'),{code:'ETIMEDOUT'})},
    {status:0,stdout:'{account detail'},
  ]) {
    assert.throws(() => tailnetAddress(file => {
      assert.equal(file,app);
      return attempt;
    },tailnet(ip)), error => error instanceof Error && /Tailscale/.test(error.message) && !/account detail/.test(error.message));
  }
});

test('tailnet mode requires a running backend and this node’s assigned CGNAT address', () => {
  for (const ip of ['100.64.0.1','100.99.2.4','100.100.30.1','100.119.40.1','100.127.255.254']) {
    const interfaces = tailnet(ip);
    assert.equal(tailnetAddress(() => output(running(ip)),interfaces),ip);
    assert.throws(() => lanAddress(ip,interfaces));
    assert.throws(() => lanCertificate(ip));
  }
  const ip = '100.92.10.22';
  const ok = running(ip);
  for (const invalid of [
    null, {}, {...ok, HaveNodeKey:false}, {...ok,BackendState:'NeedsLogin'}, {...ok,BackendState:'Stopped'},
    {...ok,BackendState:'Starting'}, {...ok,BackendState:'NeedsMachineAuth'}, {...ok,TailscaleIPs:ip},
    {...ok,TailscaleIPs:['fd7a:115c:a1e0::1']}, {...ok,TailscaleIPs:[ip,'100.72.0.1']},
    {BackendState:'Running',Peer:{other:{TailscaleIPs:[ip]}}}, {...ok,TailscaleIPs:[],Self:{TailscaleIPs:[ip]}},
  ]) assert.throws(() => tailnetAddress(() => output(invalid),tailnet(ip)),/Tailscale/);
  for (const other of ['100.63.255.255','100.128.0.0','100.100.10.300','10.1.1.1','127.0.0.1','8.8.8.8','0.0.0.0','::','100.90.2.3/10']) {
    assert.throws(() => tailnetAddress(() => output(running(other)),tailnet(other)),/Tailscale/);
    assert.throws(() => lanCertificate(other,'tailnet'));
  }
  assert.throws(() => tailnetAddress(() => output(ok),tailnet('100.92.10.23')),/Tailscale/);
  assert.throws(() => tailnetAddress(() => output(ok),tailnet(ip,true)),/Tailscale/);
  assert.throws(() => tailnetAddress(() => output(ok),{}),/Tailscale/);
});

test('the bridge rejects conflicting network flags before invoking the Tailscale CLI', () => {
  const child = spawnSync(process.execPath,['src/main.ts','--tailnet','--lan','auto'],{encoding:'utf8',timeout:5000});
  assert.equal(child.status,1);
  assert.match(child.stderr,/Choose either --tailnet or --lan/);
  assert.equal(child.stdout,'');
});

for (const mode of ['lan','tailnet'] as const) {
test(mode + ' TLS handshake uses a valid short-lived host-specific key and DER leaf pin', async t => {
  const ip = mode === 'lan' ? '192.168.23.141' : '100.97.34.141';
  const {cert,key,fingerprint} = lanCertificate(ip,mode);
  const leaf = new X509Certificate(cert);
  assert.equal(leaf.checkIP(ip),ip);
  assert.equal(leaf.checkIP('192.168.23.142'),undefined);
  assert.equal(leaf.publicKey.asymmetricKeyDetails?.modulusLength,2048);
  assert.ok(leaf.validToDate.getTime() - Date.now() <= 15 * 86400000);
  assert.deepEqual(leaf.keyUsage,['1.3.6.1.5.5.7.3.1']);
  assert.equal(fingerprint,createHash('sha256').update(leaf.raw).digest('hex'));
  const server = tls({key,cert},(_req,res) => res.end('healthy')).listen(0,'127.0.0.1');
  await once(server,'listening');
  t.after(() => {server.closeAllConnections();server.close();});
  const address = server.address();
  if (!address || typeof address === 'string') throw Error('Missing listener');
  await new Promise<void>((resolve,reject) => {
    get({host:ip,port:address.port,ca:cert,agent:false,
      createConnection:undefined,lookup:undefined,
      // Connect to loopback locally while verifying the test certificate SAN.
      hostname:'127.0.0.1',checkServerIdentity:(_name,peer) =>
        new X509Certificate(peer.raw).checkIP(ip) && createHash('sha256').update(peer.raw).digest('hex') === fingerprint
          ? undefined : Error('Mismatched certificate'),
    }, res => {res.resume();assert.equal(res.statusCode,200);resolve();}).once('error',reject);
  });
});
}

test('disabled Live reports a setup error after the native bearer checks', async t => {
  const server = createServer((req,res) => {void proxyLive(req,res,null);}).listen(0,'127.0.0.1');
  await once(server,'listening');
  t.after(() => {server.closeAllConnections();server.close();});
  const address = server.address();
  if (!address || typeof address === 'string') throw Error('Missing listener');
  const url = 'http://127.0.0.1:' + address.port + '/live/v1/session';
  const headers = {authorization:'Bearer ' + 'z'.repeat(42),'content-type':'application/json'};
  const body = JSON.stringify({sdp:'dummy'});
  const send = (extra={}) => fetch(url,{method:'POST',headers,body,...extra});
  assert.equal((await send({headers:{}})).status,401);
  assert.equal((await send({headers:{...headers,origin:'https://example.org'}})).status,403);
  assert.equal((await fetch(url,{headers})).status,404);
  const result = await send();
  assert.equal(result.status,503);
  assert.equal(result.headers.get('cache-control'),'no-store');
  assert.deepEqual(await result.json(),{error:'live_gateway_disabled'});
});

test('double-click Live launchers select private transport and preserve argument boundaries', t => {
  const dir = mkdtempSync(join(tmpdir(),'cv live launcher-'));
  t.after(() => rmSync(dir,{recursive:true,force:true}));
  // Stub the shared launcher. No Codex, broker, secrets or real network are used.
  writeFileSync(join(dir,'Start Mac.command'), '#!/bin/bash\nprintf "%s\\0" "$@"\n', {mode:0o700});
  const copy = (name: string) => copyFileSync(join(import.meta.dirname,'../..',name),join(dir,name));
  copy('Start with Tailscale.command');
  for (const [name, flags] of [
    ['Start Live on Wi-Fi.command',['--live']],
    ['Start Live with Tailscale.command',['--live','--tailnet']],
  ] as const) {
    copy(name);
    for (const args of [[],['--project','Folder with spaces','--port','18999']]) {
      const child = spawnSync(join(dir,name),args,{encoding:'utf8',timeout:3000,env:{PATH:'/usr/bin:/bin'}});
      assert.equal(child.status,0);
      assert.equal(child.stderr,'');
      assert.deepEqual(child.stdout.split('\0'),[...flags,...args,'']);
    }
  }
});

test('live proxy forwards a bounded SDP offer with separate bearer and rejects untrusted destinations', async t => {
  const calls: unknown[] = [];
  let reply = () => Response.json({sdp:'response'}, {status:201});
  const request = (async (url: string, options: RequestInit) => {
    calls.push({url,headers:options.headers,method:options.method,redirect:options.redirect,body:String(options.body)});
    return reply();
  }) as typeof fetch;
  const server = createServer((req,res) => {void proxyLive(req,res,request);}).listen(0,'127.0.0.1');
  await once(server,'listening');
  t.after(() => {server.closeAllConnections();server.close();});
  const address = server.address();
  if (!address || typeof address === 'string') throw Error('Missing listener');
  const url = 'http://127.0.0.1:' + address.port + '/live/v1/session';
  const body = JSON.stringify({sdp:'dummy'});
  const headers = {authorization:'Bearer ' + 'z'.repeat(42),'content-type':'application/json'};
  const send = (mods={}) => fetch(url,{headers:{...headers,cookie:'never-forward'},body,method:'POST',...mods});
  assert.equal((await send({headers:{...headers,origin:'https://example.org'}})).status,403);
  assert.equal((await send({headers:{}})).status,401);
  assert.equal((await send({body:'a'.repeat(65537)})).status,413);
  assert.equal((await fetch(url + '?path=/bad',{method:'POST',headers,body})).status,404);
  const response = await send();
  assert.equal(response.status,201);
  assert.equal(response.headers.get('cache-control'),'no-store');
  assert.deepEqual(await response.json(),{sdp:'response'});
  assert.deepEqual(calls,[{url:'http://127.0.0.1:8791/v1/session',method:'POST',headers,body,redirect:'error'}]);
  for (const error of ['live_limit', 'start_limit']) {
    reply = () => Response.json({error}, {status:429});
    const limited = await send();
    assert.equal(limited.status,429);
    assert.equal(limited.headers.get('cache-control'),'no-store');
    assert.deepEqual(await limited.json(),{error});
  }
  reply = () => Response.json({sdp:'x'.repeat(140000)}, {status:201});
  assert.equal((await send()).status,502);
});

test('real CLI binds loopback, protects a one-use pairing file and avoids logging credentials', async t => {
  const root = mkdtempSync(join(tmpdir(),'cv-cli-'));
  const file = join(root,'pair-code');
  const probe = createServer().listen(0,'127.0.0.1');
  await once(probe,'listening');
  const address = probe.address();
  if (!address || typeof address === 'string') throw Error('Missing probe');
  probe.close();
  await once(probe,'close');
  const child = spawn(process.execPath,['src/main.ts','--pair-file',file,'--port',String(address.port)],{stdio:['ignore','pipe','pipe']});
  let out = '';
  child.stdout.on('data',d => {out += d;});
  child.stderr.on('data',d => {out += d;});
  t.after(() => {child.kill();rmSync(root,{recursive:true,force:true});});
  for (let n=0;n<100 && !existsSync(file);n++) await wait(30);
  const code = readFileSync(file,'utf8');
  assert.match(code,/^\d{8}$/);
  assert.equal(statSync(file).mode & 0o777,0o600);
  const base = 'http://127.0.0.1:' + address.port;
  const res = await fetch(base + '/v1/pair',{method:'POST',headers:{'content-type':'application/json'},body:JSON.stringify({code})});
  assert.equal(res.status,200);
  const {token} = await res.json() as {token:string};
  assert.equal(existsSync(file),false);
  const projects = await fetch(base + '/v1/projects',{headers:{authorization:'Bearer ' + token}});
  assert.deepEqual(await projects.json(),{projects:[{id:'demo',name:'Demo'}]});
  assert.equal((await fetch(base + '/live/v1/session',{method:'POST'})).status,401);
  const disabled = await fetch(base + '/live/v1/session',{
    method:'POST',headers:{authorization:'Bearer ' + 'x'.repeat(64),'content-type':'application/json'},
    body:JSON.stringify({sdp:'synthetic'}),
  });
  assert.equal(disabled.status,503);
  assert.deepEqual(await disabled.json(),{error:'live_gateway_disabled'});
  child.kill();
  await once(child,'close');
  assert.ok(out.includes(base) && !out.includes(token) && !out.includes(code));
});

test('the wired Threads invitation opens the dedicated screen without the code', async () => {
  const address='https://100.64.1.2:8788#'+'a'.repeat(64);
  const commands:string[][]=[];
  const phone={identifier:'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee',properties:{
    hardware:{productFamily:'iPhone',fidelity:'physical'},
    connection:{state:'connected',pairingState:'paired',transportType:'usb'},
  }};
  assert.equal(await sendUSBInvite(address,async args=>{
    commands.push(args);
    return args[0]==='list' ? {devices:[phone]} : {process:{}};
  },true),true);
  assert.equal(commands[1][6],'codexdisplay://threads?address='+encodeURIComponent(address));
});
