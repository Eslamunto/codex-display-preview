import { test, type TestContext } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { createServer } from 'node:http';
import { once } from 'node:events';
import { mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, symlinkSync, writeFileSync, linkSync } from 'node:fs';
import { join } from 'node:path';
import { tmpdir } from 'node:os';
import { setTimeout as wait } from 'node:timers/promises';
import { createBridge } from '../src/bridge.ts';
import { listFiles, project, readProjectFile, draftName } from '../src/projects.ts';
import type { Agent } from '../src/types.ts';
import { testFrame } from './fixture.ts';

function directory(t: TestContext) {
  const root = mkdtempSync(join(tmpdir(),'cv-test-'));
  t.after(() => rmSync(root, {recursive:true,force:true}));
  return root;
}
async function setup(t: TestContext, timeoutMs = 1000, legacyDrafts = false) {
  const root = directory(t);
  const p = project('alpha',root,'Alpha');
  let calls = 0, stops = 0;
  const agent: Agent = {
    async run(_project,input,progress,signal) {
      calls++;
      if (input.text === 'error') throw new Error('private details here');
      progress('Collecting context');
      if (input.text === 'slow') {
        signal.addEventListener('abort', () => { stops++; });
        await wait(200, undefined, {signal});
      }
      return 'Draft 📝\n' + input.text;
    },
    close() {},
  };
  let now = Date.now();
  const bridge = createBridge({projects:[p], agent, now:() => now, timeoutMs, legacyDrafts});
  const server = createServer(bridge.handle).listen(0,'127.0.0.1');
  await once(server,'listening');
  t.after(() => {server.close(); server.closeAllConnections(); bridge.close();});
  const address = server.address();
  if (!address || typeof address === 'string') throw Error('Server unavailable');
  const base = 'http://127.0.0.1:' + address.port;
  let token = '';
  async function call(path: string, body?: unknown, status=200, method=body ? 'POST' : 'GET', origin?:string) {
    const res = await fetch(base + '/v1/' + path, {
      method, headers:{'content-type':'application/json', ...(token && {authorization:'Bearer ' + token}), ...(origin && {origin})},
      body:body ? JSON.stringify(body) : undefined,
    });
    assert.equal(res.status,status,method + ' ' + path);
    assert.equal(res.headers.get('cache-control'),'no-store');
    return await res.json() as any;
  }
  async function pair() {
    const code = bridge.pairCode();
    token = (await call('pair',{code})).token;
    return code;
  }
  function input(text='sample', mode='ask') {
    return {text, mode, id:randomUUID(), projectId:'alpha', imageBase64:testFrame()};
  }
  async function draft() {
    const request = input('Coffee ☕','draft');
    await call('tasks', request);
    const path = 'tasks/' + request.id;
    const task = await call(path);
    assert.equal(task.status, 'review');
    const approve = {approvalId:task.approval.id, decision:'approve'};
    const file = join(root,draftName(request.id,legacyDrafts));
    assert.equal(task.approval.destination, 'Alpha/' + draftName(request.id,legacyDrafts));
    return {path,task,approve,file,request};
  }
  return {root,call,pair,bridge,input,draft, advance:(ms:number) => {now += ms;}, counts:()=>({calls,stops})};
}

test('single-use pairing, expiry, brute-force limits and revocation', async t => {
  const {bridge,call,pair,advance} = await setup(t);
  await call('projects',undefined,401);
  const stale = bridge.pairCode();
  advance(300001);
  await call('pair',{code:stale},401);
  const locked = bridge.pairCode();
  for (let i=0;i<5;i++) await call('pair',{code:'wrong'},401);
  await call('pair',{code:locked},401);
  const code = await pair();
  await call('pair',{code},401);
  assert.deepEqual((await call('projects')).projects,[{id:'alpha',name:'Alpha'}]);
  await call('projects',undefined,403,'GET','https://example.invalid');
  await call('pair',undefined,200,'DELETE');
  await call('projects',undefined,401);
  await pair();
  bridge.revoke();
  await call('projects',undefined,401);
});

test('only allowed request shapes, no external connectors, no image URLs or raw server RPC', async t => {
  const {pair,call,input,counts} = await setup(t);
  await pair();
  const req = input();
  await call('tasks',{...req, projectId:'unknown'},404);
  for (const patch of [{connector:'email'},{id:'../../other'},{mode:'send'},{text:' '},{imageBase64:'file://example.jpg'},{threadId:'other'}]) {
    await call('tasks',{...req,...patch},400);
  }
  await call('tasks',{...req,imageBase64:Buffer.alloc(5*1024*1024+1).toString('base64')},413);
  await call('rpc',{method:'thread/start'},404);
  assert.equal(counts().calls,0);
});

test('read-only answer, polling, dedupe conflicting and expired IDs, private error handling', async t => {
  const {root,pair,input,call,counts,advance} = await setup(t);
  await pair();
  const req = input('Question');
  await call('tasks', req);
  const poll = 'tasks/' + req.id;
  const answer = await call(poll);
  assert.equal(answer.status,'completed');
  assert.match(answer.answer,/Question/);
  assert.equal(answer.approval,undefined);
  assert.deepEqual(await call('tasks',req),answer);
  await call('tasks',{...req,text:'different'},409);
  assert.equal(counts().calls,1);
  advance(1800001);
  await call(poll,undefined,404);
  await call('tasks',req,409);
  const fails = input('error');
  await call('tasks',fails);
  const failed = await call('tasks/' + fails.id);
  assert.equal(failed.status,'failed');
  assert.doesNotMatch(failed.error,/private details/);
  assert.deepEqual(readdirSync(root),[]);
});

test('a reviewed draft is exactly the exclusive new file, even with concurrent replays', async t => {
  const {root,pair,call,draft} = await setup(t);
  await pair();
  const {path,task,file,approve,request} = await draft();
  assert.deepEqual(readdirSync(root),[]);
  await call(path + '/review',{...approve,content:'different'},400);
  await call(path + '/review',{...approve,destination:'../other'},400);
  await call(path + '/review',{...approve,approvalId:randomUUID()},409);
  assert.deepEqual(readdirSync(root),[]);
  const results = await Promise.all([call(path + '/review',approve), call(path + '/review',approve,409)]);
  assert.equal(results[0].status,'completed');
  assert.deepEqual(readdirSync(root),[draftName(request.id)]);
  assert.equal(readFileSync(file,'utf8'),task.approval.content);
  const after = await call(path);
  assert.equal(after.approval,undefined);
  assert.equal((await call('tasks',request)).status,'completed');
  await call(path + '/review',approve,409);
});

test('a decline, expiry, cancellation, existing destination and revocation cannot write', async t => {
  const {root,pair,call,draft,advance} = await setup(t);
  await pair();
  const decline = await draft();
  await call(decline.path + '/review',{...decline.approve,decision:'deny'});
  await call(decline.path + '/review',decline.approve,409);
  const expired = await draft();
  advance(300000);
  await call(expired.path + '/review',expired.approve,409);
  const cancelled = await draft();
  await call(cancelled.path + '/cancel',{});
  await call(cancelled.path + '/review',cancelled.approve,409);
  assert.deepEqual(readdirSync(root),[]);
  const exists = await draft();
  writeFileSync(exists.file,'unchanged');
  assert.equal((await call(exists.path + '/review',exists.approve)).status,'failed');
  assert.equal(readFileSync(exists.file,'utf8'),'unchanged');
  const pending = await draft();
  await call('pair',undefined,200,'DELETE');
  await call(pending.path + '/review',pending.approve,401);
  await pair();
  await call(pending.path + '/review',pending.approve,404);
  assert.equal(readdirSync(root).length,1);
});

test('cancel and timeout abort the agent, including when a poll reconnects', async t => {
  const {pair,call,input,counts} = await setup(t,80);
  await pair();
  const first = input('slow');
  await call('tasks', first);
  await call('tasks', input(),409);
  const progress = await call('tasks/' + first.id);
  assert.equal(progress.status,'running');
  assert.equal(progress.progress,'Collecting context');
  const cancelled = await call('tasks/' + first.id + '/cancel',{});
  assert.equal(cancelled.status,'cancelled');
  const second = input('slow');
  await call('tasks',second);
  await wait(120);
  assert.equal((await call('tasks/' + second.id)).status,'failed');
  assert.equal((await call('tasks/' + first.id)).status,'cancelled');
  assert.deepEqual(counts(),{calls:2,stops:2});
});

test('each app generation approves only its own filename and both draft prefixes stay private', async t => {
  for (const legacy of [false,true]) {
    const {root,call,pair,draft} = await setup(t,1000,legacy);
    await pair();
    const {path,task,approve,request} = await draft();
    const name = (legacy ? 'CodexVision-' : 'CodexDisplay-') + request.id + '.md';
    assert.equal(task.approval.destination,'Alpha/' + name);
    await call(path + '/review',approve);
    assert.deepEqual(readdirSync(root),[name]);
    assert.equal(readFileSync(join(root,name),'utf8'),task.approval.content);
    const scope = project('test',root);
    assert.deepEqual(listFiles(scope),[]);
    assert.throws(() => readProjectFile(scope,name));
  }
});

test('project tool scope excludes symlinks, hardlinks, sensitive files and external reads', t => {
  const root = directory(t), outside = directory(t);
  const p = project('test',root);
  writeFileSync(join(root,'demo.md'),'hello');
  writeFileSync(join(root,'.secret.txt'),'hidden');
  writeFileSync(join(root,'credentials.txt'),'hidden');
  const other = join(outside,'other.md');
  writeFileSync(other,'hidden');
  symlinkSync(other,join(root,'link.md'));
  symlinkSync(outside,join(root,'outside'));
  linkSync(other,join(root,'hard.md'));
  assert.deepEqual(listFiles(p),['demo.md']);
  assert.equal(readProjectFile(p,'demo.md'),'hello');
  for (const path of ['../other.md',other,'hard.md','link.md','outside/other.md','.secret.txt','credentials.txt']) {
    assert.throws(() => readProjectFile(p,path));
  }
});

test('bridge requires distinct projects without duplicate, aliased or nested roots', t => {
  const base = directory(t);
  const parent = join(base, 'work');
  const child = join(parent, 'group', 'client');
  const sibling = join(base, 'work-other');
  const alias = join(base, 'alias');
  mkdirSync(child, {recursive:true});
  mkdirSync(sibling);
  symlinkSync(parent, alias);
  const a = project('a', parent);
  const b = project('b', child);
  const c = project('c', sibling);
  const agent: Agent = { async run() { throw Error('unexpected model call'); }, close() {} };
  const create = (...projects: typeof a[]) => createBridge({projects, agent});
  assert.throws(() => create(a, project('d', parent, 'copy')), /separate project folders/);
  assert.throws(() => create(a, project('d', alias, 'alias')), /separate project folders/);
  assert.throws(() => create(a, b), /separate project folders/);
  assert.throws(() => create(b, a), /separate project folders/);
  assert.throws(() => create(a, project('d', join(alias, 'group', 'client'))), /separate project folders/);
  assert.throws(() => create(a, project('a', sibling)), /distinct project IDs/);
  create(a, c).close();
  create(b, c).close();
});
