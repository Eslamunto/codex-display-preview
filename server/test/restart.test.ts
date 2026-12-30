import { test, type TestContext } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { mkdtempSync, readdirSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { Readable } from 'node:stream';
import { createBridge } from '../src/bridge.ts';
import { project } from '../src/projects.ts';
import { testFrame } from './fixture.ts';

const { restartGuard } = await import(new URL('./ios-bridge.mjs', import.meta.url).href);

// Use the actual bridge without a socket, Xcode, Codex or a phone.
async function pending(t: TestContext) {
  const root = mkdtempSync(join(tmpdir(),'cv-restart-'));
  t.after(() => rmSync(root,{recursive:true,force:true}));
  const welcome = join(root,'Welcome.md');
  writeFileSync(welcome,'test');
  const demo = project('project-1',root,'Demo');
  const bridge = createBridge({projects:[demo], agent:{async run() { return 'sample'; }, close() {}}});
  t.after(() => bridge.close());
  const guard = restartGuard(demo);
  let token = '';
  async function call(url: string, body?: object, method = body ? 'POST' : 'GET') {
    const headers = {'content-type':'application/json', authorization:'Bearer ' + token};
    const req = Object.assign(Readable.from(body ? [Buffer.from(JSON.stringify(body))] : []), {method,url,headers});
    let result: ReturnType<typeof JSON.parse>, disconnected = false;
    const res = {
      statusCode:200, setHeader() {}, writeHead() {},
      write(_part: string, done: () => void) { done(); },
      destroy() { disconnected = true; },
      end(payload: string) { result = JSON.parse(payload); },
    };
    await guard.handle(bridge,req,res);
    return {status:res.statusCode, result, disconnected};
  }
  token = (await call('/v1/pair',{code:bridge.pairCode()})).result.token;
  const id = randomUUID();
  const path = '/v1/tasks/' + id;
  const sent = await call('/v1/tasks',{id,projectId:demo.id,mode:'draft',text:'sample',imageBase64:testFrame()});
  assert.equal(sent.disconnected,true);
  return {guard,root,welcome,call,path};
}

test('restart handoff requires a fresh matching review and a declined draft before revocation', async t => {
  const {guard,root,call,path} = await pending(t);
  const first = (await call(path)).result;
  guard.resume();
  assert.deepEqual((await call(path)).result,first);
  const reply = await call(path + '/review',{approvalId:first.approval.id,decision:'deny'});
  assert.equal(reply.result.status,'cancelled');
  assert.equal((await call('/v1/pair',undefined,'DELETE')).status,200);
  assert.equal((await call('/v1/projects')).status,401);
  guard.verify();
  assert.deepEqual(readdirSync(root),['Welcome.md']);
});

test('restart rejects decisions before recovery and blocks file creation even after recovery', async t => {
  for (const step of ['before exit','before lookup','approve']) {
    const {guard,root,call,path} = await pending(t);
    const {approval} = (await call(path)).result;
    if (step !== 'before exit') guard.resume();
    if (step === 'approve') await call(path);
    const res = await call(path + '/review',{approvalId:approval.id,decision:step === 'approve' ? 'approve' : 'deny'});
    assert.equal(res.status,409);
    assert.deepEqual(readdirSync(root),['Welcome.md']);
    assert.throws(() => guard.verify());
  }
});

test('restart refuses missing review evidence and a changed Demo at the exit boundary', async t => {
  const missing = await pending(t);
  assert.throws(() => missing.guard.resume());
  const changed = await pending(t);
  await changed.call(changed.path);
  writeFileSync(changed.welcome,'changed');
  assert.throws(() => changed.guard.resume());
});
