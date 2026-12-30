// Use a temporary iPhone public key to deliver the existing Live credential.
// Only the request metadata and sealed bytes go to the app's cache via USB.
import { execFile, spawnSync } from 'node:child_process';
import { constants, createHash, createPublicKey, publicEncrypt, randomUUID } from 'node:crypto';
import { lstatSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { connect } from 'node:tls';
import { promisify } from 'node:util';
import { pathToFileURL } from 'node:url';
import { tailnetAddress } from '../server/src/lan.ts';
import { phoneScheme, phoneTarget } from '../server/src/phone.ts';
import { liveDirectory } from './broker.mjs';
import { childEnvironment, localToken } from './local.mjs';

const messages = {
  token: 'Start Live with Tailscale on this Mac first. Keep its Terminal window open.',
  tailnet: 'Connect Tailscale on this Mac and start the Live gateway on port 8787.',
  phone: 'Connect exactly one unlocked, trusted iPhone to this Mac by USB.',
  launch: 'Could not open Codex Display. Check the installed app, developer mode and USB connection.',
  confirm: 'Keep your iPhone unlocked while Codex Display checks your paired Mac.',
  rejected: 'The iPhone declined setup. Check that it is paired to this running Mac gateway.',
  failed: 'Live setup was not confirmed. Check the iPhone and try again.',
  timeout: 'The Mac did not receive a result in time. Check Live settings on your iPhone before retrying.',
  saved: 'The iPhone confirmed that the Live connection was saved. No call was started.',
};

function existingToken(env) {
  let token = env.LIVE_DEVICE_TOKEN;
  if (!token) {
    const dir = liveDirectory(env);
    if (!lstatSync(join(dir,'device.token')).isFile()) throw Error();
    token = localToken(dir);
  }
  if (token === env.OPENAI_API_KEY || token.startsWith('sk-') || !/^[A-Za-z0-9_-]{32,256}$/.test(token)) throw Error();
  return token;
}

async function pinnedAddress(env, status, interfaces, tls, remaining) {
  const ip = tailnetAddress((file,args,options) => status(file,args,{
    ...options, timeout:Math.min(5000,remaining()),
    env:{...childEnvironment(env),TAILSCALE_BE_CLI:'1'},
  }),interfaces);
  // The gateway creates a self-signed leaf on each launch. Read it without
  // sending any application data. The iPhone checks the pin it already trusts.
  return new Promise((resolve,reject) => {
    const timeout = Math.min(5000,remaining());
    const socket = tls({host:ip,port:8787,minVersion:'TLSv1.2',rejectUnauthorized:false});
    const timer = setTimeout(() => socket.destroy(),timeout);
    socket.once('error',reject);
    socket.once('close',() => {clearTimeout(timer);reject(Error());});
    socket.once('secureConnect',() => {
      try {
        const raw = socket.getPeerCertificate().raw;
        if (!raw?.length) throw Error();
        resolve('https://' + ip + ':8787#' + createHash('sha256').update(raw).digest('hex'));
      } catch { reject(Error()); }
      finally { clearTimeout(timer); socket.destroy(); }
    });
  });
}

export async function setupLiveUSB({
  target = phoneTarget(),
  env = process.env, temporary = tmpdir(), run = promisify(execFile), status = spawnSync,
  interfaces, tls = connect, print = console.log, clock = () => performance.now(), wait = delay,
} = {}) {
  const app = target.bundle;
  let directory, failure = messages.token;
  let deadline = clock() + 60000;
  function remaining() {
    const ms = Math.ceil(deadline - clock());
    if (ms <= 0) throw Error();
    return ms;
  }
  async function device(...args) {
    const timeout = Math.min(15000,remaining());
    const {stdout} = await run('/usr/bin/xcrun',[
      'devicectl',...args,'--quiet','--timeout',String(Math.ceil(timeout/1000)),'--json-output','-',
    ],{env:childEnvironment(env),encoding:'utf8',timeout,maxBuffer:4194304,killSignal:'SIGKILL'});
    const result = JSON.parse(stdout);
    if (result.info?.outcome === 'failed') throw Error();
    return result.result;
  }
  try {
    const token = existingToken(env);
    failure = messages.tailnet;
    const address = await pinnedAddress(env,status,interfaces,tls,remaining);
    failure = messages.phone;
    const {devices} = await device('list','devices');
    const phones = devices.filter(({properties}) => {
      const c = properties?.connection, h = properties?.hardware;
      return h?.productFamily === 'iPhone' && h.fidelity === 'physical' &&
        c?.state === 'connected' && c.pairingState === 'paired' && ['wired','usb'].includes(c.transportType);
    });
    const phone = phones[0]?.identifier;
    if (phones.length !== 1 || !/^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i.test(phone)) throw Error();

    failure = messages.launch;
    directory = mkdtempSync(join(temporary,'cv-live-usb-'));
    const request = randomUUID().toLowerCase();
    const prefix = 'Library/Caches/cv-live-' + request + '.';
    const domain = ['--device',phone,'--domain-type','appDataContainer','--domain-identifier',app];
    async function upload(ext,bytes) {
      const source = join(directory,ext);
      writeFileSync(source,bytes,{mode:0o600,flag:'wx'});
      await device('device','copy','to',...domain,'--source',source,'--destination',prefix+ext);
    }
    async function download(ext) {
      const file = join(directory,ext);
      try {
        await device('device','copy','from',...domain,'--source',prefix+ext,'--destination',file);
      } catch { return; }
      const stat = lstatSync(file);
      if (!stat.isFile() || stat.size > 1024) throw Error();
      if (stat.size) return readFileSync(file);
    }
    async function poll(ext) {
      const file = join(directory,ext);
      while (remaining()) {
        rmSync(file,{force:true});
        const data = await download(ext);
        if (data) return data;
        if (ext === 'pub') {
          rmSync(join(directory,'result'),{force:true});
          const early = await download('result');
          if (early) {
            if (early.equals(Buffer.from('rejected'))) failure = messages.rejected;
            throw Error();
          }
        }
        await wait(Math.min(650,remaining()));
      }
    }
    await upload('start',JSON.stringify({request,address}));
    const opened = await device('device','process','launch','--device',phone,
      '--payload-url',phoneScheme(target.legacy)+'://live-usb?request='+request,app);
    if (!opened?.process) throw Error();
    print(messages.confirm);
    failure = messages.failed;
    const der = await poll('pub');
    const key = createPublicKey({key:der,format:'der',type:'pkcs1'});
    if (key.asymmetricKeyType !== 'rsa' || key.asymmetricKeyDetails.modulusLength !== 3072 ||
        !key.export({format:'der',type:'pkcs1'}).equals(der)) throw Error();
    const sealed = publicEncrypt({key,padding:constants.RSA_PKCS1_OAEP_PADDING,oaepHash:'sha256'},Buffer.from(token));
    await upload('sealed',sealed);
    // Allow for the project check and both legacy gateway responses.
    deadline = clock() + 60000;
    const result = await poll('result');
    remaining();
    if (result.equals(Buffer.from('rejected'))) failure = messages.rejected;
    if (!result.equals(Buffer.from('saved'))) throw Error();
    print(messages.saved);
    return true;
  } catch {
    print(clock() >= deadline ? messages.timeout : failure);
    return false;
  } finally {
    if (directory) rmSync(directory,{recursive:true,force:true});
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  setupLiveUSB().then(saved => { if (!saved) process.exitCode = 1; }).catch(() => {
    console.error(messages.failed);
    process.exitCode = 1;
  });
}
