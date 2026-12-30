// Development launcher. Only this process reads the Live API environment.
// The Mac bridge and its Codex subprocess receive neither provider nor device secrets.
import { spawn, spawnSync } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import { constants, closeSync, fstatSync, lstatSync, mkdirSync, openSync, readFileSync, writeFileSync } from 'node:fs';
import { once } from 'node:events';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { liveDirectory, makeBroker } from './broker.mjs';

export function localToken(directory) {
  mkdirSync(directory, { mode: 0o700, recursive: true });
  const owner = process.getuid();
  const dir = lstatSync(directory);
  const file = join(directory, 'device.token');
  const problem = 'Use a private, owner-only Live state directory and device token file.';
  if (!dir.isDirectory() || dir.uid !== owner || (dir.mode & 0o077)) throw Error(problem);
  try {
    writeFileSync(file, randomBytes(32).toString('hex'), { flag: 'wx', mode: 0o600 });
  } catch (e) { if (e.code !== 'EEXIST') throw e; }
  const fd = openSync(file, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
  try {
    const stat = fstatSync(fd);
    if (!stat.isFile() || stat.uid !== owner || stat.nlink !== 1 || (stat.mode & 0o077) || stat.size !== 64) throw Error(problem);
    const value = readFileSync(fd, 'ascii');
    if (!/^[a-f0-9]{64}$/.test(value)) throw Error(problem);
    return value;
  } finally { closeSync(fd); }
}

export function childEnvironment(source) {
  return Object.fromEntries(['HOME','PATH','LANG','TERM','LC_ALL','LC_CTYPE','TMPDIR','CODEX_HOME','NO_COLOR']
    .filter(key => source[key]).map(key => [key, source[key]]));
}

// The bridge owns the terminal. The IPC channel carries a fixed request from
// the bridge to this parent, never the device token or the project API key.
export function launchBridge(token,args,{
  env = process.env, start = spawn, clipboard = spawnSync, print = console.log,
} = {}) {
  const child = start(process.execPath, ['server/src/main.ts','--live-proxy',...args], {
    env:childEnvironment(env), stdio:['inherit','inherit','inherit','ipc'],
  });
  child.on('message',message => {
    if (message !== 'copy-live-token') return;
    let copied = false;
    try {
      copied = clipboard('/usr/bin/pbcopy', [], {
        input:token, env:childEnvironment(env), stdio:['pipe','ignore','ignore'], timeout:3000,
      }).status === 0;
    } catch { /* Never print a clipboard error that could include sensitive input. */ }
    print(copied
      ? 'Live device token copied. Paste it under Use paired Mac as gateway, save and clear the clipboard.'
      : 'Could not copy the Live device token. Type copy to try again.');
  });
  return child;
}

async function main() {
  if (!process.stdin.isTTY || !process.stdout.isTTY) throw Error('Open this launcher in a private Terminal.');
  const apiKey = process.env.OPENAI_API_KEY;
  if (!apiKey?.trim()) throw Error('Finish secure OpenAI project setup before starting Live.');
  const directory = liveDirectory();
  const token = process.env.LIVE_DEVICE_TOKEN || localToken(directory);
  const broker = makeBroker({ apiKey, token, directory, dailyLimit: Number(process.env.LIVE_DAILY_STARTS || 12) });
  try {
    broker.listen(8791, '127.0.0.1');
    await once(broker, 'listening');
    console.log('Live authorization is ready. Starting a call incurs separate API charges.');
    const child = launchBridge(token,process.argv.slice(2));
    const stop = () => child.kill('SIGTERM');
    for (const event of ['SIGINT','SIGTERM','SIGHUP']) process.once(event,stop);
    const [code] = await once(child,'exit');
    process.exitCode = code ?? 1;
  } finally {
    broker.close();
    broker.closeAllConnections();
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  main().catch(error => {
    console.error(error.code ? 'Could not start local Live. Check directory permissions and port 8791.' : error.message);
    process.exitCode = 1;
  });
}
