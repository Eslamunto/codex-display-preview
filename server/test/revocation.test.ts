import assert from 'node:assert/strict';
import { EventEmitter } from 'node:events';
import { test } from 'node:test';

const { revocationGuard } = await import(new URL('./ios-bridge.mjs', import.meta.url).href);

function probe() {
  const guard = revocationGuard();
  function request(method = 'GET', url = '/v1/projects', statusCode = 401, authorization = 'Bearer test') {
    const res = Object.assign(new EventEmitter(), {statusCode});
    guard.observe({method,url,headers:{authorization}},res);
    return () => res.emit('finish');
  }
  return {request, verify:guard.verify};
}

test('only completed denials after the temporary pairing is revoked count', () => {
  const {request,verify} = probe();
  request()(); // The initial unauthenticated check must not count.
  const early = request();
  request('DELETE','/v1/pair',200)();
  early();
  request()();
  request()();
  const resume = request();
  assert.throws(verify);
  resume();
  assert.deepEqual(verify(),{denied:3,writes:0});
  request('POST','/v1/tasks')(); // Even a denied write is an attempted resend.
  assert.throws(verify);
});

test('failed revoke, different credentials and non-401 responses cannot satisfy the check', () => {
  for (const failure of ['revoke','token','status']) {
    const {request,verify} = probe();
    request('DELETE','/v1/pair',failure === 'revoke' ? 401 : 200)();
    request()();
    request()();
    request('GET','/v1/projects',failure === 'status' ? 403 : 401,
      failure === 'token' ? 'Bearer different' : 'Bearer test')();
    assert.throws(verify);
  }
});
