import { test, type TestContext } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { createServer } from 'node:http';
import { once } from 'node:events';
import { createBridge } from '../src/bridge.ts';
import { ReplyNotSent, replyToThread, Session } from '../src/codex.ts';
import { project } from '../src/projects.ts';
import { threadReader, type ThreadReader } from '../src/threads.ts';

const demo=project('demo','demo','Demo'), id=randomUUID();
const row={id,cwd:demo.root,updatedAt:12,name:'Thread',ephemeral:false};
const turn={id:randomUUID(),status:'completed',items:[{type:'agentMessage',phase:'final_answer',text:'First'}]};

const revision={projectId:demo.id,turnId:turn.id};
test('scope replies to a reviewed turn and reject changed, busy or moved threads', async () => {
  let recent={...row}, last={...turn}, calls=0;
  const other=project('other','test','Other');
  const reader=threadReader([demo,other],async method=>({data:[method==='thread/list'?recent:last]}),async (p,thread,revision,text)=>{
    assert.equal(p.root,demo.root);
    assert.deepEqual([thread,revision,text],[id,turn.id,'text']);
    calls++;
    return 'done';
  });
  const opened=await reader.open(id);
  assert.deepEqual(opened?.revision,revision);
  const send=()=>reader.reply!(id,revision,'text',new AbortController().signal);
  last.status='inProgress';
  assert.equal((await reader.open(id))?.revision,undefined);
  await assert.rejects(send(),{reason:'changed'});
  last={...turn,id:randomUUID()};
  await assert.rejects(send(),{reason:'changed'});
  last=turn;
  recent.cwd+='/elsewhere';
  await assert.rejects(send(),{reason:'changed'});
  recent.cwd=other.root;
  await assert.rejects(send(),{reason:'changed'});
  recent=row;
  assert.equal(await send(),'done');
  assert.equal(calls,1);
});

async function voiceClient(t:TestContext, threads:ThreadReader, now=Date.now){
  const bridge=createBridge({projects:[demo],now,replies:true,threads});
  const server=createServer(bridge.handle).listen(0,'127.0.0.1');
  await once(server,'listening');
  t.after(()=>{bridge.close();server.close();server.closeAllConnections();});
  const address=server.address();
  if(!address||typeof address==='string') throw Error();
  const port=address.port;
  let token='';
  async function call(path:string,status:number,body?:object){
    const r=await fetch('http://127.0.0.1:'+port+'/v1/'+path,{
      method:body?'POST':'GET',body:body&&JSON.stringify(body),
      headers:{'content-type':'application/json',authorization:'Bearer '+token}});
    assert.equal(r.status,status);
    return await r.json() as any;
  }
  const code=bridge.pairCode(), path='threads/'+id, send=path+'/replies';
  await call('threads/pair',401,{code});
  await call(send,401,{});
  token=(await call('replies/pair',200,{code})).token;
  await call('tasks',404,{});
  const ticket=async()=>(await call(path,200)).ticket;
  return {bridge,call,send,ticket};
}

test('only a separate pairing can use a bound, expiring, single-use reply ticket',async t=>{
  let calls=0, now=100, aborted=false;
  const {bridge,call,send,ticket}=await voiceClient(t,{
    async list(){return [];},
    async open(){return {id,answer:'First',revision};},
    async reply(thread,rev,text,signal) {
      calls++;
      assert.deepEqual([thread,rev,text],[id,revision,'Voice']);
      if(calls===2) return new Promise<string>((_,reject)=>signal.addEventListener('abort',()=>{aborted=true;reject(Error());}));
      return 'Answer';
    }
  },()=>now);
  const old=await ticket();
  now+=180001;
  await call(send,409,{ticket:old,text:'Voice'});
  const body={ticket:await ticket(),text:'Voice'};
  await call('threads/'+randomUUID()+'/replies',409,body);
  await call(send,400,{...body,text:' '});
  await call(send,400,{...body,image:'bad'});
  await call(send,200,body);
  await call(send,409,body);
  assert.equal(calls,1);
  const result=await call(send+'/'+body.ticket,200);
  assert.deepEqual(result,{id,ticket:body.ticket,status:'completed',answer:'Answer'});
  await call(send,200,{ticket:await ticket(),text:'Voice'});
  bridge.revoke();
  assert.ok(aborted);
  await call(send+'/'+body.ticket,401);
});

test('recover proof of an expired unused offer without displacing an accepted receipt',async t=>{
  let now=0,calls=0;
  const {bridge,call,send,ticket}=await voiceClient(t,{
    async list(){return [];},
    async open(){return {id,answer:'First',revision};},
    async reply(){calls++;return 'Answer';}
  },()=>now);
  const post=(ticket:string,status:number)=>call(send,status,{ticket,text:'Voice'});
  const accepted=await ticket();
  await post(accepted,200);
  const superseded=await ticket(), stale=await ticket();
  now+=180000;
  await call('threads/check',200); // Sweep before the expired request arrives.
  for(const key of [superseded,stale,accepted]) await post(key,409);
  await call(send+'/'+superseded,404);
  await call('threads/'+randomUUID()+'/replies/'+stale,404);
  assert.deepEqual(await call(send+'/'+stale,200),{id,ticket:stale,status:'not_sent',reason:'expired'});
  assert.deepEqual(await call(send+'/'+accepted,200),{id,ticket:accepted,status:'completed',answer:'Answer'});
  assert.equal(calls,1);
  now+=300000;
  await call(send+'/'+stale,404);
  const revoked=await ticket();
  now+=180000;
  await post(revoked,409);
  bridge.revoke();
  await call(send+'/'+revoked,401);
});

test('report only verified pre-dispatch rejection and keep ambiguous sends private',async t=>{
  let state='open', calls=0;
  const reader=threadReader([demo],async method=>{
    if(state==='unavailable') throw Error('private failure');
    return {data:[method==='thread/list'?row:{...turn,status:state==='changed'?'inProgress':'completed'}]};
  },async ()=>{
    calls++;
    throw Object.assign(Error('private failure'),{reason:'changed'});
  });
  const {call,send,ticket}=await voiceClient(t,reader);
  for(const stage of ['changed','unavailable','dispatched']){
    state='open';
    const key=await ticket();
    state=stage;
    await call(send,200,{ticket:key,text:'Voice'});
    assert.deepEqual(await call(send+'/'+key,200),{
      id,ticket:key,...(stage==='dispatched'?{status:'failed'}:{status:'not_sent',reason:stage})
    });
  }
  assert.equal(calls,1);
});

test('distinguish failed resume and a changed last turn from errors after dispatch',async ()=>{
  // Do not spawn App Server or access any saved history.
  const session=Object.create(Session.prototype) as Session;
  let state='resume', sent=0, closed=0;
  session.close=()=>{closed++;};
  session.initialize=async ()=>{
    if(state==='resume') throw Error('private session error');
    return {model:'fixture',models:[],disabledServers:0,enabledProjectTools:[],configuredSkills:[]};
  };
  session.call=async <T>()=>({data:[state==='changed'?{...turn,id:randomUUID()}:turn]}) as T;
  session.sendTurn=async ()=>{
    sent++;
    if(state==='late') throw new ReplyNotSent('unavailable');
    throw Error('lost after turn/start');
  };
  const send=()=>replyToThread(demo,id,turn.id,'Voice',new AbortController().signal,()=>session);
  await assert.rejects(send(),{reason:'unavailable'});
  state='changed';
  await assert.rejects(send(),{reason:'changed'});
  state='dispatch';
  await assert.rejects(send(),error=>!(error instanceof ReplyNotSent));
  state='late';
  await assert.rejects(send(),error=>!(error instanceof ReplyNotSent));
  assert.equal(sent,2);
  assert.equal(closed,4);
});

test('disable project and user integrations before resuming a voice thread and verify runtime isolation',async ()=>{
  const session=Object.create(Session.prototype) as Session;
  session.cwd='scratch';
  session.ready=Promise.resolve();
  session.close=()=>{};
  let mode='normal', sent=0, resumes=0, overrides:unknown;
  session.call=async <T>(method:string,params:unknown)=>{
    switch(method){
      case 'account/read': return {account:{}} as T;
      case 'config/read': {
        const scoped=(params as {cwd?:string}).cwd===demo.root;
        if(scoped && mode==='unreadable') throw Error('Unavailable');
        const entry={enabled:true,command:'fixture'};
        return {config:{
          features:{
            apps:false,browser_use:false,computer_use:false,hooks:false,image_generation:false,
            js_repl:false,memories:false,multi_agent:false,plugins:false,remote_plugin:false,
            shell_snapshot:false,shell_tool:false,skip_host_skill_discovery:true,
          },
          web_search:'disabled',mcp_servers:{user:entry,...(scoped?{local:entry}:{})},
        }} as T;
      }
      case 'model/list': return {data:[{model:'fixture',inputModalities:['text','image']}]} as T;
      case 'skills/list': return {data:[]} as T;
      case 'thread/resume':
        resumes++;
        overrides=(params as {config:{mcp_servers:unknown}}).config.mcp_servers;
        return {thread:{...row,status:{type:'idle'}},activePermissionProfile:{id:'display'},
          sandbox:{type:'readOnly',networkAccess:false},approvalPolicy:'never'} as T;
      case 'mcpServerStatus/list':
        return {data:[{runtimeStatus:mode==='failed'?'failed':'disabled',tools:mode==='tools'?{extra:{}}:{}}]} as T;
      case 'thread/turns/list': return {data:sent ? [saved,turn] : [turn]} as T;
      default: throw Error('Unexpected method');
    }
  };
  const savedId=randomUUID();
  session.sendTurn=async ()=>{sent++;return {id:savedId,answer:'Answer'};};
  const saved={id:savedId,status:'completed',items:[
    {type:'userMessage',content:[{type:'text',text:'Voice'}]},
    {type:'agentMessage',phase:'final_answer',text:'Answer'},
  ]};
  const send=()=>replyToThread(demo,id,turn.id,'Voice',new AbortController().signal,()=>session);
  assert.equal(await send(),'Answer');
  assert.deepEqual(overrides,{user:{enabled:false},local:{enabled:false}});
  for(mode of ['failed','tools','unreadable']) await assert.rejects(send(),{reason:'unavailable'});
  assert.equal(resumes,3);
  assert.equal(sent,1);
});

test('an open writer keeps the answer readable but prevents a voice ticket until the next open',async t=>{
  let active=true, checks=0, sends=0;
  const reader=threadReader([demo],async method=>({data:[method==='thread/list'?row:turn]}),
    async()=>{sends++;return 'Answer';},async chosen=>{checks++;assert.equal(chosen,id);return active;});
  const {call,send,ticket}=await voiceClient(t,reader);
  const path='threads/'+id;
  assert.equal((await reader.open(id))?.answer,'First');
  await call('threads/'+randomUUID(),404);
  assert.equal(checks,0);
  active=false;
  const old=await ticket();
  active=true;
  assert.deepEqual(await call(path,200),{id,answer:'First',writerActive:true});
  await call(send,409,{ticket:old,text:'Voice'});
  assert.equal(sends,0);
  active=false;
  const fresh=await ticket();
  assert.ok(fresh && fresh!==old);
  await call(send,200,{ticket:fresh,text:'Voice'});
  assert.equal((await call(send+'/'+fresh,200)).status,'completed');
  assert.equal(sends,1);
  assert.equal(checks,3);
});

test('only a matching resume refusal identifies a writer that arrived after review',async t=>{
  const session=Object.create(Session.prototype) as Session;
  session.pending=new Map();
  session.seq=0;
  let method='thread/resume',code=-32600,target=id;
  session.send=request=>{
    const requestId=(request as {id:number}).id;
    session.receive({id:requestId,error:{code,message:'thread '+target+' already has an active writer'}});
  };
  session.close=()=>{};
  session.initialize=()=>session.call(method,{threadId:id});
  const {call,send,ticket}=await voiceClient(t,{
    async list(){return [];},async open(){return {id,answer:'First',revision};},
    reply:(_,rev,text,signal)=>replyToThread(demo,id,rev.turnId,text,signal,()=>session)
  });
  const tryOnce=async()=>{
    const key=await ticket();
    await call(send,200,{ticket:key,text:'Voice'});
    const result=await call(send+'/'+key,200);
    const {ticket:_,...outcome}=result;
    return outcome;
  };
  assert.deepEqual(await tryOnce(),{id,status:'not_sent',reason:'changed',writerActive:true});
  const other={id,status:'not_sent',reason:'unavailable'};
  target=randomUUID();
  assert.deepEqual(await tryOnce(),other);
  target=id;code=-32000;
  assert.deepEqual(await tryOnce(),other);
  code=-32600;method='account/read';
  assert.deepEqual(await tryOnce(),other);
});

test('a streamed answer without matching saved history is uncertain and never replayed',async ()=>{
  const submitted=randomUUID();
  const session=Object.create(Session.prototype) as Session;
  const input={type:'userMessage',content:[{type:'text',text:'Voice'}]};
  const final={type:'agentMessage',phase:'final_answer',text:'Target'};
  const saved={id:submitted,status:'completed',items:[input,final]};
  let history:unknown[]=[], sends=0, reads=0, closed=0;
  session.close=()=>{closed++;};
  session.ready=Promise.resolve();
  session.initialize=async ()=>({model:'fixture',models:[],disabledServers:0,enabledProjectTools:[],configuredSkills:[]});
  session.call=async <T>()=>({data:[turn]}) as T;
  session.sendTurn=async ()=>{sends++;return {id:submitted,answer:'Target'};};
  const reader=Object.create(Session.prototype) as Session;
  reader.close=session.close;
  reader.ready=Promise.resolve();
  reader.call=async <T>(method:string,params:unknown)=>{
    assert.equal(method,'thread/turns/list');
    assert.equal((params as {threadId:string}).threadId,id);
    reads++;
    return {data:history} as T;
  };
  const send=(signal=new AbortController().signal)=>{
    let opens=0;
    return replyToThread(demo,id,turn.id,'Voice',signal,()=>opens++ ? reader : session);
  };
  const bad=[
    [turn], [saved], [saved,{...turn,id:randomUUID()}], [{...saved,id:randomUUID()},turn],
    [{...saved,status:'failed'},turn], [{...saved,items:[input,{...final,text:'Other answer'}]},turn],
    [{...saved,items:[{...input,content:[{type:'text',text:'Other'}]},final]},turn],
    [{...saved,items:[input,input,final]},turn], [{...saved,items:[input,{...final,phase:'commentary'}]},turn],
  ];
  for(history of bad) await assert.rejects(send(),e=>!(e instanceof ReplyNotSent));
  history=[saved,turn];
  assert.equal(await send(),'Target');
  assert.equal(sends,bad.length+1);
  assert.equal(closed,2*sends);
  assert.ok(reads>sends);

  // A delayed history projection can retry reads, never the submission.
  const views:string[]=[];
  reader.call=async <T>(_method:string,params:unknown)=>{
    views.push((params as {itemsView:string}).itemsView);
    return {data:views.length===1 ? [turn] : [saved,turn]} as T;
  };
  assert.equal(await send(),'Target');
  assert.deepEqual(views,['notLoaded','notLoaded','full']);
  assert.equal(sends,bad.length+2);

  const cancel=new AbortController();
  reader.call=async <T>()=>{
    cancel.abort();
    return {data:[turn]} as T;
  };
  await assert.rejects(send(cancel.signal),e=>!(e instanceof ReplyNotSent));
  assert.equal(sends,bad.length+3);
});

test('old stream events cannot complete a new request before turn/start acknowledges it',async ()=>{
  const session=Object.create(Session.prototype) as Session;
  session.threadId=id;
  session.pending=new Map();
  session.seq=0;
  session.send=()=>{
    session.receive({method:'turn/started',params:{threadId:id,turn:{id:turn.id,status:'inProgress'}}});
    session.receive({method:'item/completed',params:{threadId:id,turnId:turn.id,item:{type:'agentMessage',text:'Old'}}});
    session.receive({method:'turn/completed',params:{threadId:id,turn:{id:turn.id,status:'completed'}}});
    session.receive({id:1,result:{turn:{id:randomUUID()}}});
  };
  await assert.rejects(session.sendInput(demo,[],()=>{}));
});
