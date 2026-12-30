import { test } from 'node:test';
import assert from 'node:assert/strict';
import { chmodSync, mkdirSync, mkdtempSync, rmSync, statSync, symlinkSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { EventEmitter } from 'node:events';
import { PassThrough } from 'node:stream';
import { localToken, childEnvironment, launchBridge } from './local.mjs';
import { bridgeCommands } from '../server/src/terminal.ts';
import { liveDirectory } from './broker.mjs';

test('the Live broker and USB setup reuse previous state without resetting credentials or limits', t => {
  const home = mkdtempSync(join(tmpdir(),'display-home-'));
  t.after(() => rmSync(home,{recursive:true,force:true}));
  const previous = join(home,'.codex-vision','live');
  assert.equal(liveDirectory({},home),join(home,'.codex-display','live'));
  mkdirSync(previous,{recursive:true,mode:0o700});
  assert.equal(liveDirectory({},home),previous);
  assert.equal(liveDirectory({LIVE_STATE_DIR:'custom'},home),'custom');
});

test('local authorization state is owner-only and cannot be replaced by a symlink', t => {
  const root = mkdtempSync(join(tmpdir(),'cv-local-'));
  t.after(() => rmSync(root, {recursive:true,force:true}));
  const dir = join(root,'state');
  const token = localToken(dir);
  assert.ok(/^[0-9a-f]{64}$/.test(token));
  assert.ok(token === localToken(dir));
  const file = join(dir,'device.token');
  assert.equal(statSync(file).mode & 0o777, 0o600);
  chmodSync(file,0o644);
  assert.throws(() => localToken(dir));
  symlinkSync(dir,join(root,'link'));
  assert.throws(() => localToken(join(root,'link')));
});

test('bridge subprocess never receives API keys or local device credentials', () => {
  assert.deepEqual(childEnvironment({PATH:'/usr/bin', OPENAI_API_KEY:'example', LIVE_DEVICE_TOKEN:'fixture', SECRET:'private'}), {PATH:'/usr/bin'});
});

test('Live starts immediately and only an explicit copy command copies the token, including after pairing', () => {
  const child = new EventEmitter();
  const input = new PassThrough();
  const env = { PATH:'/usr/bin', OPENAI_API_KEY:'fake-provider', LIVE_DEVICE_TOKEN:'fake-device' };
  const output = [], messages = [], actions = [], copies = [];
  const print = line => output.push(line);
  const bridge = launchBridge(env.LIVE_DEVICE_TOKEN, ['--tailnet'], {
    env, print,
    start(file,args,options) {
      assert.equal(file,process.execPath);
      assert.deepEqual(args,['server/src/main.ts','--live-proxy','--tailnet']);
      assert.deepEqual(options.env,{PATH:'/usr/bin'});
      assert.deepEqual(options.stdio,['inherit','inherit','inherit','ipc']);
      return child;
    },
    clipboard(file,args,options) {
      assert.equal(file,'/usr/bin/pbcopy');
      assert.deepEqual(args,[]);
      assert.deepEqual(options.env,{PATH:'/usr/bin'});
      copies.push(options.input);
      return {status:0};
    },
  });
  assert.equal(bridge,child);
  bridgeCommands(input,{
    pair: () => actions.push('pair'),
    revoke: () => actions.push('revoke'),
    quit: () => actions.push('quit'),
    send: value => { messages.push(value); child.emit('message',value); },
  },print);
  input.write('\ncopy extra\npair\n');
  child.emit('message',{command:'copy'});
  assert.deepEqual(actions,['pair']);
  assert.deepEqual(copies,[]);
  input.end('copy\nrevoke\npair\ncopy\nquit\n');
  assert.deepEqual(actions,['pair','revoke','pair','quit']);
  assert.deepEqual(messages,['copy-live-token','copy-live-token']);
  assert.deepEqual(copies,['fake-device','fake-device']);
  assert.doesNotMatch(output.join(' '),/fake-provider|fake-device/);
});

test('clipboard failure is recoverable and never prints utility output or secrets', () => {
  const output = [];
  let attempts = 0;
  const child = launchBridge('fake-device',[],{
    start: () => new EventEmitter(), env:{}, print: message => output.push(message),
    clipboard: () => {
      if (++attempts === 1) throw Error('fake-device');
      if (attempts === 2) return {status:1,stderr:'fake-device'};
      return {status:0};
    },
  });
  for (let i=0;i<3;i++) child.emit('message','copy-live-token');
  assert.equal(attempts,3);
  assert.match(output[0],/Could not copy/);
  assert.match(output[1],/Could not copy/);
  assert.match(output[2],/copied/i);
  assert.doesNotMatch(output.join(' '),/fake-device/);
});

test('a regular terminal has no Live copy command and retains the original commands', () => {
  const actions = [], output = [];
  const input = new PassThrough();
  bridgeCommands(input,{
    pair: () => actions.push('pair'), revoke: () => actions.push('revoke'), quit: () => actions.push('quit'),
  },message => output.push(message));
  input.end('copy\npair\nrevoke\nquit\n');
  assert.deepEqual(actions,['pair','revoke','quit']);
  assert.doesNotMatch(output.join(' '),/copy/);
});
