import test from 'node:test';
import assert from 'node:assert/strict';
import {request} from 'node:http';
import {project} from '../server/src/projects.ts';
import {mkdtempSync,rmSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {release} from './assets.mjs';
import {gateway} from './relay.mjs';
import {link} from './public/channel.js';

const origin='https://display.example';
async function fixture(t,options={}) {
  const turns=[];
  let clock=1;
  const web=await gateway({...options,now:()=>clock,makeAgent:()=>({
    async run(project,request,progress,signal) {
      turns.push({project,request,signal});
      return 'Synthetic answer';
    },close(){}
  })});
  t.after(()=>web.close());
  web.setOrigin(origin);
  function raw(path,body,headers={}) {
    return new Promise((resolve,reject)=>{
      const req=request({host:'127.0.0.1',port:web.port,path:'/'+path,method:body?'POST':'GET',
        headers:{host:'display.example',origin,'x-forwarded-proto':'https','content-type':'application/json',...headers}
      },res=>{
        let data='';
        res.on('data',chunk=>data+=chunk);
        res.on('end',()=>resolve({status:res.statusCode,data}));
      });
      req.on('error',reject);
      req.end(body?JSON.stringify(body):undefined);
    });
  }
  const frames=[];
  async function send(path,body) {
    const result=await raw(path,body);
    if (result.status!==200) throw Object.assign(Error(),{status:result.status});
    frames.push({path,body,reply:result.data});
    return JSON.parse(result.data);
  }
  return {web,turns,raw,send,frames,advance:ms=>{clock+=ms;}};
}
test('relay exposes only the app and gated handshake over its exact HTTPS origin',async t=>{
  const {raw}=await fixture(t);
  assert.match((await raw('')).data,/Codex Display/);
  assert.match((await raw('app.js')).data,/TT for 7 days only if listed/);
  assert.equal((await raw('channel.js')).status,200);
  assert.equal((await raw('',null,{'x-forwarded-proto':'http'})).status,403);
  assert.equal((await raw('',null,{host:'other.example'})).status,403);
  for (const path of ['api/pair','api/ask','health','server.mjs','../.git/config','index.html?x=1'])
    assert.equal((await raw(path)).status,404);
  assert.equal((await raw('offer',{}, {origin:'https://other.example'})).status,403);
  assert.equal((await raw('offer',{}, {'sec-fetch-site':'cross-site'})).status,403);
  assert.equal((await raw('offer',{peer:'x'.repeat(5000)})).status,413);
  assert.equal((await raw('offer',{})).status,401);
});
test('only a locally approved client can use Demo and no credential or message appears in transit',async t=>{
  const {web,turns,send,frames,raw}=await fixture(t);
  web.arm();
  const client=await link(origin,send);
  assert.match(client.digits,/^\d{8}$/);
  assert.deepEqual(await client.call('approval'),{waiting:true,mode:'demo'});
  await assert.rejects(client.call('ask',{text:'deny'}),{status:401});
  await assert.rejects(link(origin,send),{status:409});
  assert.equal(web.approve(client.digits),true);
  const {token}=await client.call('approval');
  await assert.rejects(client.call('approval'),{status:401});
  await assert.rejects(client.call('ask',{},'bad'),{status:401});
  await assert.rejects(client.call('pair',{},token),{status:401});
  const id=crypto.randomUUID(),text='Synthetic question about the project';
  await assert.rejects(client.call('ask',{id,text,projectId:'private'},token),{status:400});
  await client.call('ask',{id,text},token);
  const frame=frames.at(-1).body;
  assert.equal((await raw('exchange',frame)).status,401);
  assert.equal((await raw('exchange',{...frame,n:314})).status,400);
  assert.equal(turns.length,1);
  assert.equal(turns[0].project.id,'demo');
  assert.equal(turns[0].request.mode,'ask');
  const receipt=await client.call('status',{id},token);
  assert.equal(receipt.answer,'Synthetic answer');
  for (const secret of [client.digits,token,id,text,receipt.answer])
    assert.equal(JSON.stringify(frames).includes(secret),false);
  await client.call('disconnect',{},token);
  await assert.rejects(client.call('session',{},token),{status:401});
});
test('wrong approval, timeout, revocation and rearming invalidate pending and linked keys',async t=>{
  const {web,send,advance}=await fixture(t);
  web.arm();
  const first=await link(origin,send);
  for (let i=0;i<3;i++) assert.equal(web.approve('invalid'),false);
  assert.equal(web.approve(first.digits),false);
  web.arm();
  const late=await link(origin,send);
  advance(180000);
  assert.equal(web.approve(late.digits),false);
  for (const reset of [web.revoke,web.arm,()=>advance(900000)]) {
    web.arm();
    const client=await link(origin,send);
    assert.equal(web.approve(client.digits),true);
    const {token}=await client.call('approval');
    reset();
    await assert.rejects(client.call('session',{},token),{status:401});
  }
});
test('quota throttles even unpaired offers',async t=>{
  const {raw}=await fixture(t);
  for(let i=0;i<90;i++) assert.equal((await raw('offer',{})).status,401);
  assert.equal((await raw('offer',{})).status,429);
});

async function saved(t,mode='reply',options={}) {
  const folder=mkdtempSync(join(tmpdir(),'cv-history-'));
  t.after(()=>rmSync(folder,{recursive:true,force:true}));
  const scope=project('test',folder,'Sample');
  const thread=crypto.randomUUID(),other=crypto.randomUUID();
  const state={writer:false,revision:'one',sent:[]};
  const historyOptions={
    writer:async()=>state.writer,
    async read(method,args) {
      if (method==='thread/list') {
        const row={id:thread,cwd:scope.root,updatedAt:100,name:'Synthetic title',ephemeral:false};
        return {data:[row,{...row,id:other,cwd:tmpdir()},{...row,id:other,ephemeral:true},
          {...row,id:other,parentThreadId:thread}]};
      }
      assert.equal(args.threadId,thread);
      return {data:[{id:state.revision,status:'completed',items:[
        {type:'userMessage',content:[{type:'text',text:'Question'},{type:'image',url:'private-image'}]},
        {type:'agentMessage',phase:'commentary',text:'hidden'},
        {type:'commandExecution',text:'private-command'},
        {type:'agentMessage',phase:'final_answer',text:'Final answer'}
      ]}]};
    },
    async run(p,id,revision,text,signal) {
      state.sent.push({p,id,revision,text,signal});
      if (state.wait) return state.wait;
      if (state.failure) throw Error('private error');
      return 'Saved result';
    }
  };
  const {assets}=release();
  const service=await fixture(t,{historyOptions,verifyFetch:async url=>new Response(assets.get(new URL(url).pathname)),...options});
  const {web,send}=service;
  await web.armSaved(mode,scope);
  const client=await link(origin,send);
  assert.deepEqual(await client.call('approval'),{waiting:true,mode});
  assert.equal(web.approve(client.digits),true);
  const grant=await client.call('approval');
  assert.equal(grant.mode,mode);
  assert.equal(grant.project,'Sample');
  assert.equal(grant.ttlMs,600000);
  const call=(action,data={})=>client.call(action,data,grant.token);
  const {items}=await call('list');
  assert.equal(items.length,1);
  const {handle}=items[0];
  assert.ok(!JSON.stringify(items).includes(thread));
  return {...service,state,client,call,handle,thread,scope};
}
test('Mac checks every asset, rejects altered releases and leaves private pairing locked',async t=>{
  const {web,send,raw}=await fixture(t,{verifyFetch:async()=>new Response('changed')});
  assert.match((await raw('')).data,/integrity="sha384-/);
  await assert.rejects(web.armSaved('browse',{}));
  await assert.rejects(link(origin,send),{status:401});
});
test('browse excludes foreign rows, tools, hidden text and every send route',async t=>{
  const {call,client,handle,frames,thread}=await saved(t,'browse');
  await assert.rejects(client.call('list',{},'wrong'),{status:401});
  await assert.rejects(call('list',{path:'other'}),{status:400});
  await assert.rejects(call('open',{handle:thread}),{status:404});
  assert.deepEqual(await call('open',{handle}),{
    turns:[{question:'Question',answer:'Final answer'}],canReply:false,writerActive:false});
  for (const action of ['ask','review','confirm','receipt','pair'])
    await assert.rejects(call(action,{handle,text:'Blocked'}),{status:403});
  assert.doesNotMatch(JSON.stringify(frames),/Question|Final answer|Synthetic title/);
});
test('review is destination-bound, single use and immutable',async t=>{
  const {call,handle,state,scope,thread}=await saved(t);
  const text='Confirmed text';
  assert.equal((await call('open',{handle})).canReply,true);
  await assert.rejects(call('review',{handle,text:'x\nunsafe'}),{status:400});
  await assert.rejects(call('review',{handle:'foreign',text}),{status:409});
  const first=await call('review',{handle,text});
  await call('discard',{ticket:first.ticket});
  await assert.rejects(call('confirm',{ticket:first.ticket}),{status:409});
  const {ticket}=await call('review',{handle,text});
  await assert.rejects(call('confirm',{ticket,text:'replacement'}),{status:400});
  assert.equal(state.sent.length,0);
  await Promise.all([call('confirm',{ticket}),call('confirm',{ticket})]);
  assert.equal((await call('receipt',{ticket})).answer,'Saved result');
  assert.equal(state.sent.length,1);
  const record=state.sent[0];
  assert.equal(record.p.root,scope.root);
  assert.equal(record.id,thread);
  assert.equal(record.text,text);
});
test('writer, new turn, elapsed review window and relisting invalidate reply eligibility',async t=>{
  const {call,state,handle,advance}=await saved(t);
  const text='Hello';
  state.writer=true;
  assert.equal((await call('open',{handle})).writerActive,true);
  await assert.rejects(call('review',{handle,text}),{status:409});
  state.writer=false;
  await call('open',{handle});
  const {ticket}=await call('review',{handle,text});
  state.revision='newer';
  await call('confirm',{ticket});
  assert.equal((await call('receipt',{ticket})).status,'not_sent');
  await call('open',{handle});
  const late=await call('review',{handle,text});
  advance(180000);
  await assert.rejects(call('confirm',{ticket:late.ticket}),{status:409});
  await call('list');
  await assert.rejects(call('open',{handle}),{status:404});
  assert.equal(state.sent.length,0);
});
test('unverified delivery cannot be replayed, access expires and Mac revocation aborts late work',async t=>{
  const {call,state,handle,advance}=await saved(t);
  state.failure=true;
  await call('open',{handle});
  const {ticket}=await call('review',{handle,text:'Check once'});
  await call('confirm',{ticket});
  assert.deepEqual(await call('receipt',{ticket}),{ticket,status:'uncertain'});
  assert.equal((await call('confirm',{ticket})).status,'uncertain');
  assert.equal(state.sent.length,1);
  advance(600000);
  await assert.rejects(call('list'),{status:401});
  const second=await saved(t);
  const hold=Promise.withResolvers();
  second.state.wait=hold.promise;
  await second.call('open',{handle:second.handle});
  const draft=await second.call('review',{handle:second.handle,text:'Wait'});
  await second.call('confirm',{ticket:draft.ticket});
  assert.equal(second.state.sent.length,1);
  second.web.revoke();
  assert.ok(second.state.sent[0].signal.aborted);
  hold.resolve('Too late');
  await assert.rejects(second.call('list'),{status:401});
});

test('Display Demo has its own identity and cannot arm saved conversations',async t=>{
  const {web,raw,send}=await fixture(t,{demoOnly:true});
  assert.equal(web.armSaved,undefined);
  assert.match((await raw('')).data,/<title>Display Demo<\/title>/);
  assert.equal(JSON.parse((await raw('.well-known/meta-wearables-manifest.json')).data).name,'Display Demo');
  const app=(await raw('app.js')).data;
  assert.match(app,/In Display Demo on the Mac, type P/);
  assert.doesNotMatch(app,/TT for 7 days|B to browse/);
  assert.equal((await raw('offer',{})).status,401);
  web.arm();
  const client=await link(origin,send);
  assert.deepEqual(await client.call('approval'),{waiting:true,mode:'demo'});
  assert.ok(web.approve(client.digits));
  const {token}=await client.call('approval');
  await assert.rejects(client.call('list',{},token),{status:401});
  web.revoke();
  await assert.rejects(client.call('session',{},token),{status:401});
});

test('a hosted client binds approval to the exact public site and pins the tunnel',async t=>{
  const site='https://display-test.vercel.app';
  const assets=release().assets;
  const {web,raw}=await fixture(t,{hosting:{site,upstream:origin},verifyFetch:async (url,options)=>{
    assert.match(options.headers?.['user-agent']??'',/Mozilla/);
    assert.equal(new URL(url).origin,site);
    return new Response(assets.get(new URL(url).pathname));
  }});
  assert.equal((await raw('offer',{})).status,403);
  const forwarded={origin:site,'x-forwarded-proto':'https, https'};
  assert.equal((await raw('offer',{},forwarded)).status,401);
  for (const proto of ['https','http, https','https, http','https, https, https'])
    assert.equal((await raw('offer',{},{origin:site,'x-forwarded-proto':proto})).status,403);
  assert.equal((await raw('offer',{},{...forwarded,host:'display-test.vercel.app'})).status,403);
  assert.equal((await raw('offer',{},{...forwarded,origin:site+'.example.org'})).status,403);
  const folder=mkdtempSync(join(tmpdir(),'cv-hosted-'));
  t.after(()=>rmSync(folder,{recursive:true,force:true}));
  await web.armSaved('browse',project('fixture',folder));
  const client=await link(site,async(path,data)=>{
    const res=await raw(path,data,forwarded);
    assert.equal(res.status,200);
    return JSON.parse(res.data);
  });
  assert.equal(web.approve(client.digits),true);
  assert.equal((await client.call('approval')).mode,'browse');
  const wrong=await gateway({hosting:{site,upstream:origin}});
  t.after(()=>wrong.close());
  assert.throws(()=>wrong.setOrigin('https://different.example'));
});

async function trusted(t) {
  const dir=mkdtempSync(join(tmpdir(),'cv-trust-'));
  t.after(()=>rmSync(dir,{recursive:true,force:true}));
  const scope=project('chosen',dir,'Selected');
  const assets=release().assets;
  let changed=false;
  const options={trustDir:join(dir,'device'),historyOptions:{read:async()=>({data:[]})},
    verifyFetch:async url=>new Response(changed?'changed':assets.get(new URL(url).pathname))};
  const f=await fixture(t,options);
  await f.web.armSaved('reply',scope,true);
  const client=await link(origin,f.send);
  assert.ok(f.web.approve(client.digits));
  const first=await client.call('approval');
  assert.equal(first.remember,true);
  const key=await client.rememberKey();
  assert.deepEqual(await client.call('remember',{},first.token),{days:7});
  await assert.rejects(client.call('remember',{},first.token),{status:403});
  await client.call('disconnect',{},first.token);
  return {...f,key,first,scope,options,change:()=>{changed=true;}};
}
test('trusted reconnect survives a relay restart and expires exactly seven days from approval',async t=>{
  const {web,options,key,first}=await trusted(t);
  web.close();
  const other=await fixture(t,options);
  const days=7*86400000;
  other.advance(days-30000);
  const linked=await link(origin,other.send,key);
  const grant=await linked.call('approval');
  assert.equal(grant.ttlMs,30000);
  assert.notEqual(grant.token,first.token);
  assert.equal(grant.mode,'reply');
  assert.equal(grant.project,'Selected');
  assert.deepEqual(await linked.call('list',{},grant.token),{items:[]});
  other.advance(30000);
  await assert.rejects(linked.call('session',{},grant.token),{status:401});
  await assert.rejects(link(origin,other.send,key),{status:401});
});
test('reconnect requires fresh proof, verified files and explicit enrollment, R forgets across restarts',async t=>{
  const {web,options,key,send,frames,advance,change}=await trusted(t);
  const stranger=await crypto.subtle.generateKey({name:'HMAC',hash:'SHA-256'},false,['sign','verify']);
  await assert.rejects(link(origin,send,stranger),{status:401});
  const conn=await link(origin,send,key);
  const {token}=await conn.call('approval');
  const frame=frames.find(f=>f.body.proof);
  await assert.rejects(send('offer',frame.body),{status:401});
  assert.equal((await conn.call('session',{},token)).ok,true);
  advance(600000);
  await assert.rejects(conn.call('session',{},token),{status:401});
  const again=await link(origin,send,key);
  const grant=await again.call('approval');
  await again.call('disconnect',{},grant.token);
  change();
  await assert.rejects(link(origin,send,key));
  web.revoke();
  const other=await fixture(t,options);
  await assert.rejects(link(origin,other.send,key),{status:401});
});
test('a temporary session cannot opt itself into remembered access',async t=>{
  const {call}=await saved(t);
  await assert.rejects(call('remember'),{status:403});
});

test('a held reconnect cannot restore a locally revoked grant',async t=>{
  const {web,key,options}=await trusted(t);
  web.close();
  const start=Promise.withResolvers(),finish=Promise.withResolvers();
  const next=await fixture(t,{...options,verifyFetch:async url=>{
    start.resolve();
    await finish.promise;
    return options.verifyFetch(url);
  }});
  const pending=link(origin,next.send,key);
  await start.promise;
  next.web.revoke();
  finish.resolve();
  await assert.rejects(pending,{status:401});
  await assert.rejects(link(origin,next.send,key),{status:401});
});
test('replacing the chosen project directory cannot move trusted access',async t=>{
  const {key,web,scope,options}=await trusted(t);
  web.close();
  const {renameSync,mkdirSync}=await import('node:fs');
  const old=scope.root+'-old';
  renameSync(scope.root,old);
  t.after(()=>rmSync(old,{recursive:true,force:true}));
  mkdirSync(scope.root);
  const next=await fixture(t,{...options,trustDir:join(old,'device')});
  await assert.rejects(link(origin,next.send,key));
});
test('an expired challenge cannot be used to establish a new session',async t=>{
  const {key,advance,send}=await trusted(t);
  await assert.rejects(link(origin,async(path,data)=>{
    const result=await send(path,data);
    if (data.challenge) advance(30001);
    return result;
  },key),{status:401});
});
test('only the Mac user can read the saved key and R removes it',async t=>{
  const {options,web}=await trusted(t);
  const {existsSync,statSync}=await import('node:fs');
  const file=join(options.trustDir,'device.json');
  assert.equal(statSync(file).mode&0o777,0o600);
  assert.equal(statSync(options.trustDir).mode&0o777,0o700);
  web.revoke();
  assert.equal(existsSync(file),false);
});
