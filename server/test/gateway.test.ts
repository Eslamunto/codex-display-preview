import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { EventEmitter } from 'node:events';
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test, type TestContext } from 'node:test';
import { project } from '../src/projects.ts';

const {gatewayGuard} = await import(new URL('./ios-bridge.mjs',import.meta.url).href);

test('isolated Live requires Tailscale, an explicit simulator and a separate port before Xcode', () => {
  const runner = join(import.meta.dirname,'../test-ios.mjs');
  const sim = ['--simulator','fixture'];
  for (const args of [sim,['--tailnet'],...['8787','8791'].map(port => [...sim,'--tailnet','--port',port]),
    [...sim,'--tailnet','--live-task'],[...sim,'--tailnet','--live-gateway']]) {
    const result = spawnSync(process.execPath,[runner,'--isolated-live-gateway',...args],
      {encoding:'utf8',env:{PATH:''},timeout:5000});
    assert.equal(result.status,1);
    assert.match(result.stderr,/Isolated Live requires|Choose one test path/);
  }
});

function fixture(t: TestContext) {
  const dir = mkdtempSync(join(tmpdir(),'cv-gateway-'));
  t.after(() => rmSync(dir,{recursive:true,force:true}));
  const welcome = join(dir,'Welcome.md');
  writeFileSync(welcome,'Original');
  const guard = gatewayGuard(project('project-1',dir,'Demo'));
  function request(method: string, url: string, statusCode = 200, authorization = 'Bearer disposable') {
    const res = Object.assign(new EventEmitter(),{statusCode});
    const allowed = guard.accept({method,url,headers:{authorization}},res);
    res.emit('finish');
    return allowed;
  }
  assert.ok(request('POST','/v1/pair'));
  assert.ok(request('GET','/v1/projects'));
  assert.ok(request('GET','/v1/projects',401,'Bearer live'));
  assert.ok(request('POST','/live/v1/session',401));
  assert.ok(request('POST','/live/v1/session',201,'Bearer live'));
  return {request,welcome,verify:guard.verify};
}

test('isolated Live requires one revoked credential denial and unchanged Demo', t => {
  const {request,welcome,verify} = fixture(t);
  assert.ok(request('DELETE','/v1/pair'));
  assert.throws(verify);
  assert.ok(request('GET','/v1/projects',401));
  verify();
  writeFileSync(welcome,'Changed');
  assert.throws(verify);
  writeFileSync(welcome,'Original');
  request('GET','/v1/projects',401);
  assert.throws(verify);
});

test('isolated Live blocks every task route before the bridge and fails the run', t => {
  for (const [method,url] of [['POST','/v1/tasks'],['GET','/v1/tasks/id'],['POST','/v1/tasks/id/review'],
    ['POST','/v1/tasks/id/cancel']]) {
    const {request,verify} = fixture(t);
    assert.equal(request(method,url),false);
    request('DELETE','/v1/pair');
    request('GET','/v1/projects',401);
    assert.throws(verify);
  }
});
