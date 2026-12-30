import assert from 'node:assert/strict';
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { once } from 'node:events';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test, type TestContext } from 'node:test';
import { pairingInvitation } from '../src/invite.ts';
import { inviteFlow } from './pair-invite.ts';

test('the Camera and USB invitation contains only the full pinned private address', () => {
  for (const host of ['10.1.2.3', '100.64.1.2']) {
    const origin = 'https://' + host + ':8787';
    const address = origin + '#' + 'c'.repeat(64);
    assert.equal(pairingInvitation(address), 'codexdisplay://pair?address=' + encodeURIComponent(address));
    for (const other of [origin, address + '&code=00000000', address + '#extra',
      address.replace(host,'example.org'), address.replace(':8787',':65536')]) {
      assert.equal(pairingInvitation(other), undefined);
    }
  }
});

async function example(t: TestContext) {
  const dir = mkdtempSync(join(tmpdir(), 'cv-invite-'));
  t.after(() => rmSync(dir,{recursive:true,force:true}));
  writeFileSync(join(dir,'Welcome.md'),'Fixture');
  const flow = inviteFlow(dir);
  const server = createServer(flow.handle).listen(0,'127.0.0.1');
  t.after(() => { server.close(); server.closeAllConnections(); flow.close(); });
  await once(server,'listening');
  const socket = server.address();
  if (!socket || typeof socket === 'string') throw Error('Fixture unavailable.');
  const base = 'http://127.0.0.1:' + socket.port + '/v1/';
  let token = '';
  async function send(method: string, route: string, code?: string) {
    const response = await fetch(base + route, {
      method, headers:{'content-type':'application/json', ...(token && {authorization:'Bearer ' + token})},
      body:code && JSON.stringify({code}),
    });
    if (response.ok && method === 'POST') token = (await response.json() as {token:string}).token;
    return response.status;
  }
  return {flow, send, dir};
}

test('invitation requires expiry, fresh pairing, a project listing, revocation and an unchanged Demo', async t => {
  const {flow,send,dir} = await example(t);
  assert.equal(await send('POST','pair',flow.expiredCode),401);
  assert.equal(await send('POST','pair',flow.code),200);
  assert.equal(await send('GET','projects'),200);
  assert.throws(() => flow.verify());
  assert.equal(await send('DELETE','pair'),200);
  flow.verify();
  writeFileSync(join(dir,'Welcome.md'),'Changed');
  assert.throws(() => flow.verify());
});

test('the invitation check refuses a wrong first code and any task endpoint', async t => {
  const {flow, send} = await example(t);
  assert.equal(await send('POST','pair',flow.code),401);
  assert.equal(await send('POST','pair',flow.code),200);
  assert.equal(await send('GET','projects'),200);
  assert.equal(await send('DELETE','pair'),200);
  assert.throws(() => flow.verify());
  const extra = await example(t);
  assert.equal(await extra.send('POST','tasks'),409);
  assert.throws(() => extra.flow.verify());
});
