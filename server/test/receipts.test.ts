import assert from 'node:assert/strict';
import { EventEmitter } from 'node:events';
import { test } from 'node:test';

const { receiptGuard } = await import(new URL('./ios-bridge.mjs', import.meta.url).href);

function probe() {
  const guard = receiptGuard('demo');
  const task = {id:'sample', projectId:'demo'};
  const original = {...task, status:'completed', progress:'Done', answer:'Real answer'};
  guard.accept(task);
  function read(job: object = original, statusCode = 200) {
    let result;
    const res = Object.assign(new EventEmitter(), {
      statusCode, end(payload: string) { result = JSON.parse(payload); },
    });
    guard.intercept('/v1/tasks/sample',res);
    res.end(JSON.stringify(job));
    return {result,finish:() => res.emit('finish')};
  }
  return {read,original,verify:guard.verify};
}

test('two malformed receipts precede the original completed answer and count only after delivery', () => {
  const {read,original,verify} = probe();
  const first = read();
  assert.deepEqual(first.result,{id:'sample',projectId:'demo',status:'completed',progress:'Done'});
  first.finish();
  const second = read();
  assert.deepEqual(second.result,{id:'sample',projectId:'demo',status:'running',progress:'Working',answer:'Premature'});
  second.finish();
  const running = {id:'sample',projectId:'demo',status:'running',progress:'Working'};
  const poll = read(running);
  assert.deepEqual(poll.result,running);
  poll.finish();
  const restored = read();
  assert.deepEqual(restored.result,original);
  assert.throws(verify);
  restored.finish();
  assert.deepEqual(verify(),{malformed:2,recovered:1});
  read().finish();
  assert.throws(verify);
});

test('a rejected, mismatched or interrupted lookup cannot satisfy receipt recovery', () => {
  for (const failure of ['status','id','projectId','interrupted']) {
    const {read,original,verify} = probe();
    const job = failure === 'status' ? {error:'Denied'} :
      failure === 'interrupted' ? original : {...original,[failure]:'other'};
    const rejected = read(job, failure === 'status' ? 401 : 200);
    if (failure !== 'interrupted') {
      assert.deepEqual(rejected.result,job);
      rejected.finish();
    }
    read().finish();
    read().finish();
    read().finish();
    assert.throws(verify);
  }
});
