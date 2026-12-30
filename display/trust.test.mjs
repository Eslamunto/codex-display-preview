import test from 'node:test';
import assert from 'node:assert/strict';
import {mkdirSync,mkdtempSync,rmSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {ephemeral,proof,validProof} from './public/channel.js';
import {trustDirectory} from './trust.mjs';

test('a renamed relay finds existing enrollment without copying or resetting it',t=>{
  const home=mkdtempSync(join(tmpdir(),'display-home-'));
  t.after(()=>rmSync(home,{recursive:true,force:true}));
  const support=join(home,'Library','Application Support');
  assert.equal(trustDirectory(home),join(support,'Codex Display','Display Relay'));
  const previous=join(support,'Codex Vision','Display Relay');
  mkdirSync(previous,{recursive:true,mode:0o700});
  assert.equal(trustDirectory(home),previous);
});

const origin='https://display.example';
test('only the paired peers share the non-exportable reconnect key',async()=>{
  const a=await ephemeral(), b=await ephemeral();
  const client=await a.connect(b.local,origin);
  const mac=await b.connect(a.local,origin,true);
  const key=await client.rememberKey();
  assert.equal(key.extractable,false);
  await assert.rejects(crypto.subtle.exportKey('raw',key));
  const stored=await mac.rememberKey();
  const next=await ephemeral();
  const input=[origin,'challenge',next.local];
  const signature=await proof(key,...input);
  assert.ok(await validProof(stored,signature,...input));
  assert.ok(!await validProof(stored,signature,...input,b.local));
  assert.ok(!await validProof(stored,signature,origin,'fresh',next.local));
  assert.ok(!await validProof(stored,signature,'https://other.example','challenge',next.local));
  const server=await proof(stored,...input,b.local);
  assert.ok(await validProof(key,server,...input,b.local));
  assert.ok(!await validProof(key,server,...input,a.local));
});

test('storage failures never fall back to storing a string credential',async()=>{
  const {rememberDevice,loadDevice}=await import('./public/channel.js');
  assert.equal(await loadDevice(),undefined);
  await assert.rejects(rememberDevice('token'));
  const key=await crypto.subtle.generateKey({name:'HMAC',hash:'SHA-256'},false,['sign','verify']);
  await assert.rejects(rememberDevice(key));
});
test('client requires the paired Mac to authenticate the fresh channel',async()=>{
  const {link}=await import('./public/channel.js');
  const key=await crypto.subtle.generateKey({name:'HMAC',hash:'SHA-256'},false,['sign','verify']);
  const server=await ephemeral();
  await assert.rejects(link(origin,async(_,data)=>data.challenge?{nonce:'x'.repeat(43)}:
    {peer:server.local,proof:data.proof},key),/Unrecognized Mac/);
});
