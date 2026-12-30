import { test, type TestContext } from 'node:test';
import assert from 'node:assert/strict';
import { createHash, randomUUID } from 'node:crypto';
import { once } from 'node:events';
import { mkdtempSync, readdirSync, rmSync, writeFileSync } from 'node:fs';
import { createServer, request } from 'node:https';
import { connect } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { setTimeout as wait } from 'node:timers/promises';
import { createBridge } from '../src/bridge.ts';
import { lanCertificate } from '../src/lan.ts';
import { project } from '../src/projects.ts';
import { testFrame } from './fixture.ts';
import { listenerOutage } from './outage.ts';

const tls = lanCertificate('100.64.2.3','tailnet');
const host = '127.0.0.1';

async function setup(t: TestContext, mode: 'ask' | 'draft' = 'ask') {
  const root = mkdtempSync(join(tmpdir(),'cv-outage-'));
  const welcome = join(root,'Welcome.md');
  writeFileSync(welcome,'test');
  const demo = project('project-1',root,'Demo');
  const answer = Promise.withResolvers<string>();
  let turns = 0;
  const bridge = createBridge({projects:[demo],agent:{
    run() { turns++; return answer.promise; },
    close() { answer.resolve('stopped'); },
  }});
  const server = createServer(tls);
  const outage = listenerOutage(server,demo,{mode,delayMs:150});
  server.on('request',(req,res) => { void outage.handle(bridge,req,res); });
  t.after(() => {
    outage.cancel();
    server.close();
    bridge.close();
    rmSync(root,{recursive:true,force:true});
  });
  server.listen(0,host);
  await once(server,'listening');
  const address = server.address();
  if (!address || typeof address === 'string') throw Error('Missing test listener');
  const {port} = address;
  let token = '';
  function call(path: string, body?: object, method = body ? 'POST' : 'GET') {
    return new Promise<{status?:number, connection?:string, data:ReturnType<typeof JSON.parse>}>((resolve,reject) => {
      const req = request({host, port, path:'/v1/' + path, method, ca:tls.cert, agent:false,
        headers:{'content-type':'application/json',authorization:'Bearer ' + token,connection:'keep-alive'},
        checkServerIdentity:(_name,peer) => createHash('sha256').update(peer.raw).digest('hex') === tls.fingerprint
          ? undefined : Error('The original TLS pin changed.'),
      }, res => {
        let payload = '';
        res.on('data',part => { payload += part; });
        res.once('error',reject);
        res.on('end',() => resolve({status:res.statusCode,connection:res.headers.connection,data:JSON.parse(payload)}));
      });
      req.once('error',reject);
      req.end(body && JSON.stringify(body));
    });
  }
  token = (await call('pair',{code:bridge.pairCode()})).data.token;
  // A TCP client that never starts TLS must not delay or survive the restart.
  const idle = connect({host,port});
  t.after(() => { idle.destroy(); });
  await once(idle,'connect');
  const drained = once(idle,'close',{signal:AbortSignal.timeout(3000)});
  const input = {id:randomUUID(), projectId:demo.id, mode, text:'sample', imageBase64:testFrame()};
  const path = 'tasks/' + input.id;
  const disconnected = once(server,'close',{signal:AbortSignal.timeout(3000)});
  const pending = await call('tasks',input);
  assert.equal(pending.status,200);
  assert.equal(pending.data.id,input.id);
  assert.equal(pending.data.status,'running');
  let review;
  if (mode === 'draft') {
    assert.equal((await call(path)).data.status,'running');
    answer.resolve('test draft');
    review = (await call(path)).data;
    assert.equal(review.status,'review');
    assert.equal(review.approval.content,'test draft');
    assert.equal(server.listening,true);
    assert.equal(outage.outageMs,0);
    const second = await call(path);
    assert.equal(second.connection,'close');
    assert.deepEqual(second.data,review);
  } else {
    assert.equal(pending.connection,'close');
  }
  await Promise.all([disconnected,drained]);
  assert.equal(server.listening,false);
  return {server,call,outage,answer,turns:() => turns,input,path,welcome,review,root};
}

test('offline listener refuses TCP twice and recovers one task with the original pin and pairing', async t => {
  const {server,call,outage,answer,turns,path,welcome} = await setup(t);
  await assert.rejects(call('projects'),{code:'ECONNREFUSED'});
  answer.resolve('synthetic reply');
  await once(server,'listening',{signal:AbortSignal.timeout(3000)});
  assert.equal((await call(path)).data.answer,'synthetic reply');
  assert.ok(outage.outageMs >= 150);
  assert.throws(() => outage.verify());
  assert.equal((await call('pair',undefined,'DELETE')).status,200);
  assert.equal((await call('projects')).status,401);
  assert.equal(turns(),1);
  outage.verify();
  writeFileSync(welcome,'changed');
  assert.throws(() => outage.verify());
});

test('cancelling the outage never reopens its port', async t => {
  const {server,outage,call} = await setup(t);
  await wait(30);
  outage.cancel();
  await wait(200);
  assert.equal(server.listening,false);
  assert.equal(outage.outageMs,0);
  await assert.rejects(call('projects'),{code:'ECONNREFUSED'});
  assert.throws(() => outage.verify());
});

test('replays, reviews and cancellations cannot change the recovered task or pass verification', async t => {
  const {server,outage,call,input,answer,path,turns} = await setup(t);
  await once(server,'listening',{signal:AbortSignal.timeout(3000)});
  assert.equal((await call('tasks',input)).status,409);
  assert.equal((await call(path + '/review',{decision:'approve'})).status,409);
  assert.equal((await call(path + '/cancel',{})).status,409);
  answer.resolve('still active');
  assert.equal((await call(path)).data.answer,'still active');
  assert.equal((await call('pair',undefined,'DELETE')).status,200);
  assert.equal(turns(),1);
  assert.throws(() => outage.verify());
});

test('open review survives an outage with one fresh lookup, decline and revocation', async t => {
  const {server,call,path,review,root,outage,turns} = await setup(t,'draft');
  await assert.rejects(call(path),{code:'ECONNREFUSED'});
  await once(server,'listening',{signal:AbortSignal.timeout(3000)});
  assert.deepEqual((await call(path)).data,review);
  assert.ok(outage.outageMs >= 150);
  assert.throws(() => outage.verify());
  const result = await call(path + '/review',{approvalId:review.approval.id,decision:'deny'});
  assert.equal(result.status,200);
  assert.equal(result.data.status,'cancelled');
  assert.equal(result.data.progress,'Draft declined');
  assert.equal(result.data.approval,undefined);
  assert.throws(() => outage.verify());
  assert.equal((await call('pair',undefined,'DELETE')).status,200);
  assert.equal((await call('projects')).status,401);
  assert.equal(turns(),1);
  assert.deepEqual(readdirSync(root),['Welcome.md']);
  outage.verify();
});

test('decisions without a post-outage review cannot reach the draft handler', async t => {
  const {server,call,path,review,root,outage} = await setup(t,'draft');
  await once(server,'listening',{signal:AbortSignal.timeout(3000)});
  assert.equal((await call('projects')).status,200);
  const response = await call(path + '/review',{approvalId:review.approval.id,decision:'deny'});
  assert.equal(response.status,409);
  assert.deepEqual((await call(path)).data,review);
  assert.deepEqual(readdirSync(root),['Welcome.md']);
  assert.throws(() => outage.verify());
});

test('review outage rejects approvals, mismatches, cancellation, replays and duplicate declines', async t => {
  const {server,call,path,input,review,root,outage,turns} = await setup(t,'draft');
  await once(server,'listening',{signal:AbortSignal.timeout(3000)});
  assert.deepEqual((await call(path)).data,review);
  const deny = {approvalId:review.approval.id,decision:'deny'};
  assert.equal((await call(path + '/review',{...deny,decision:'approve'})).status,409);
  assert.equal((await call(path + '/review',{...deny,approvalId:randomUUID()})).status,409);
  assert.equal((await call(path + '/cancel',{})).status,409);
  assert.equal((await call('tasks',input)).status,409);
  assert.deepEqual((await call(path)).data,review);
  assert.equal((await call(path + '/review',deny)).status,200);
  assert.equal((await call(path + '/review',deny)).status,409);
  assert.equal((await call('pair',undefined,'DELETE')).status,200);
  assert.equal(turns(),1);
  assert.deepEqual(readdirSync(root),['Welcome.md']);
  assert.throws(() => outage.verify());
});
