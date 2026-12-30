import { test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { createServer } from 'node:http';
import { once } from 'node:events';
import { createBridge } from '../src/bridge.ts';
import { project } from '../src/projects.ts';
import { threadReader } from '../src/threads.ts';

const demo = project('demo', 'demo', 'Demo');
const id = randomUUID();
const row = {id, name:'Build  31', preview:'private', updatedAt:42, cwd:demo.root, ephemeral:false, parentThreadId:null};
test('restrict the recent list and answer to exact selected projects and completed assistant text', async () => {
  let moved = false;
  const reads: string[] = [];
  const reader = threadReader([demo], async (method, params) => {
    reads.push(method);
    if (method === 'thread/list') {
      assert.deepEqual(params.cwd,[demo.root]);
      assert.equal(params.archived,false);
      return {data:[{...row,cwd:moved ? demo.root+'/nested' : demo.root}, {...row,id:randomUUID(),cwd:'/other'},
        {...row,id:randomUUID(),parentThreadId:id},{...row,id:randomUUID(),ephemeral:true}]};
    }
    assert.equal(method,'thread/turns/list');
    assert.equal(params.threadId,id);
    return {data:[{status:'inProgress',items:[{type:'agentMessage',text:'unfinished'}]},
      {status:'completed',items:[{type:'agentMessage',text:'Answer',phase:'final_answer'},
        {type:'agentMessage',text:'progress',phase:'commentary'},{type:'commandExecution',text:'private'}]}]};
  });
  assert.deepEqual(await reader.list(), [{id,title:'Build 31',project:'Demo',updatedAt:42}]);
  assert.deepEqual(await reader.open(id),{id,answer:'Answer'});
  moved = true;
  assert.equal(await reader.open(id), undefined);
  assert.equal(reads.filter(m=>m==='thread/turns/list').length,1);
});

test('thread pairing is separate, read-only, no-store and revocation fences a pending reply', async t => {
  let unblock!: () => void;
  const wait = new Promise<void>(resolve=>{unblock=resolve;});
  let entered!: () => void;
  const started = new Promise<void>(resolve=>{entered=resolve;});
  const bridge = createBridge({projects:[demo],threads:{
    async list(){return [];},async open(){entered();await wait;return {id,answer:'private'};}
  }});
  const server = createServer(bridge.handle).listen(0,'127.0.0.1');
  await once(server,'listening');
  t.after(()=>{server.close();bridge.close();});
  const address = server.address();
  if (!address || typeof address==='string') throw Error();
  let token = '';
  const call = (route:string,body?:object) => fetch('http://127.0.0.1:'+address.port+'/v1/'+route,{
    method:body?'POST':'GET',headers:{authorization:'Bearer '+token,'content-type':'application/json'},
    body:body?JSON.stringify(body):undefined});
  const code=bridge.pairCode();
  assert.equal((await call('threads')).status,401);
  assert.equal((await call('pair',{code})).status,401);
  token=(await (await call('threads/pair',{code})).json() as {token:string}).token;
  assert.deepEqual(await (await call('threads/check')).json(),{ok:true});
  const list=await call('threads');
  assert.equal(list.headers.get('cache-control'),'no-store');
  assert.deepEqual(await list.json(),{threads:[]});
  for(const res of [await call('threads/'+id+'/replies',{}),await call('projects'),await call('tasks',{}),await call('threads/'+id,{}),await call('threads/bad')])
    assert.equal(res.status,404);
  const pending = call('threads/'+id);
  await started;
  bridge.revoke();
  unblock();
  const result=await pending;
  assert.equal(result.status,401);
  assert.doesNotMatch(await result.text(),/private/);
});
