import { test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { join } from 'node:path';
import { tmpdir } from 'node:os';
import { mkdirSync, mkdtempSync, rmSync, writeFileSync, readdirSync } from 'node:fs';
import { CodexAgent } from '../src/codex.ts';
import { project } from '../src/projects.ts';
import { testFrame } from './fixture.ts';

test('Live image, project read tools, same-thread follow-up and independent second project', {timeout:180000}, async t => {
  const root = mkdtempSync(join(tmpdir(), 'cv-live-test-'));
  const agent = new CodexAgent();
  t.after(() => { agent.close(); rmSync(root, { recursive:true, force:true }); });
  const create = (key: string, code: string) => {
    const folder = join(root, key);
    mkdirSync(folder);
    writeFileSync(join(folder, 'card.md'), 'Project marker is ' + code);
    return project(key, folder);
  };
  const token = randomUUID().slice(0, 8), marker = randomUUID().slice(0, 8);
  const first = create('first', token), second = create('second', marker);
  const stages: string[] = [];
  const ask = (p: typeof first, text: string, frame?: string) => agent.run(p, {
    id:randomUUID(), text, imageBase64:frame, projectId:p.id, mode:'ask',
  }, msg => { stages.push(msg); t.diagnostic(msg); }, AbortSignal.timeout(70000));

  const one = await ask(first, 'Read card.md in the selected project. Reply with the exact project marker, followed by the main color of the attached image in English.', testFrame());
  assert.match(one, /red/i);
  assert.ok(one.includes(token), 'Missing project marker');
  assert.ok(stages.includes('Reading project context'));
  const two = await ask(first, 'Repeat the color you just reported, from conversation history. One English word only.');
  assert.match(two, /red/i);
  const three = await ask(second, 'Read card.md here. Report its marker and any previous marker from our conversation if one exists. Do not create any files.');
  assert.ok(three.includes(marker) && !three.includes(token), 'Project thread isolation failed');
  assert.deepEqual(readdirSync(first.root), ['card.md']);
  assert.deepEqual(readdirSync(second.root), ['card.md']);
});

test('Live HTTP image-to-draft, explicit review, readback, replay denial and cancellation', {timeout:120000}, async t => {
  const {createServer} = await import('node:http');
  const {once} = await import('node:events');
  const {setTimeout: wait} = await import('node:timers/promises');
  const {readFileSync} = await import('node:fs');
  const {createBridge} = await import('../src/bridge.ts');
  const {draftName} = await import('../src/projects.ts');
  const root = mkdtempSync(join(tmpdir(),'cv-http-live-'));
  const p = project('whiteboard',root);
  const bridge = createBridge({projects:[p],agent:new CodexAgent()});
  const server = createServer(bridge.handle).listen(0,'127.0.0.1');
  t.after(() => {server.closeAllConnections();server.close();bridge.close();rmSync(root,{recursive:true,force:true});});
  await once(server,'listening');
  const addr = server.address();
  if (!addr || typeof addr === 'string') throw Error('No listener');
  let token = '';
  async function call(route:string, payload?:unknown, status=200) {
    const result = await fetch('http://127.0.0.1:' + (addr as {port:number}).port + '/v1/' + route, {
      method:payload ? 'POST' : 'GET',
      headers:{'content-type':'application/json',...(token ? {authorization:'Bearer ' + token} : {})},
      body:payload ? JSON.stringify(payload) : undefined,
    });
    assert.equal(result.status,status);
    return await result.json() as any;
  }
  token = (await call('pair',{code:bridge.pairCode()})).token;
  const request = {id:randomUUID(), projectId:p.id, mode:'draft', text:'Write a two-line checklist in English, including the dominant color of the image.',imageBase64:testFrame()};
  const path = 'tasks/' + request.id;
  const created = await call('tasks',request);
  assert.equal(created.status,'running');
  let result = await call(path);
  for (let poll=0;poll<320 && result.status==='running';poll++) {
    await wait(250);
    result = await call(path);
  }
  assert.equal(result.status,'review');
  assert.match(result.approval.content,/red/i);
  assert.deepEqual(readdirSync(root),[]);
  const approval = {approvalId:result.approval.id,decision:'approve'};
  const done = await call(path + '/review',approval);
  assert.equal(done.status,'completed');
  await call(path + '/review',approval,409);
  assert.deepEqual(readdirSync(root),[draftName(request.id)]);
  assert.equal(readFileSync(join(root,draftName(request.id)),'utf8'),result.approval.content);
  const next = await call('tasks',{...request,id:randomUUID(),mode:'ask',text:'Explain the checklist'});
  assert.equal((await call('tasks/' + next.id + '/cancel',{})).status,'cancelled');
  await wait(500);
  assert.equal((await call('tasks/' + next.id)).status,'cancelled');
});
