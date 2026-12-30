// Opt-in check using two real Codex turns in one disposable project. Never
// select a pre-existing thread. The default uses a local simulated HTTPS hop.
import {Session,readHistory} from '../server/src/codex.ts';
import {project} from '../server/src/projects.ts';
import {mkdtempSync,rmSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {request} from 'node:http';
import {setTimeout as wait} from 'node:timers/promises';
import {gateway} from './relay.mjs';
import {link} from './public/channel.js';
import {tunnel} from './tunnel.mjs';
import {hostingConfig} from './site.mjs';

const hosted=process.argv.includes('--hosted');
const hosting=hosted?hostingConfig():undefined;
if (hosted && !hosting) throw Error('Configure the Display site first.');
const online=hosted||process.argv.includes('--https');
const folder=mkdtempSync(join(tmpdir(),'display-saved-'));
const remember=process.argv.includes('--remember');
const trustDir=remember?mkdtempSync(join(tmpdir(),'display-trust-')):undefined;
const scope=project('fixture',folder,'Test');
let created,web,agent,step='setup',origin='https://display.example';
function check(value) { if (!value) throw Error(); }
function local(url,init) {
  return new Promise((resolve,reject)=>{
    const path=new URL(url).pathname;
    const req=request({host:'127.0.0.1',port:web.port,path,method:init.method??'GET',
      headers:{host:new URL(origin).host,'x-forwarded-proto':'https',...init.headers}
    },res=>{
      const chunks=[];
      res.on('data',c=>chunks.push(c));
      res.on('end',()=>resolve(new Response(Buffer.concat(chunks),{status:res.statusCode})));
    });
    req.on('error',reject);
    req.end(init.body);
  });
}
async function send(path,body) {
  const response=await (online?fetch:local)(origin+'/'+path,{
    method:'POST',headers:{origin,'content-type':'application/json'},
    body:JSON.stringify(body),redirect:'error',signal:AbortSignal.timeout(45000)
  });
  if (!response.ok) throw Object.assign(Error(),{status:response.status});
  return response.json();
}
try {
  web=await gateway({port:18787,hosting,trustDir,verifyFetch:online?fetch:local});
  if (online) {
    agent=await tunnel(web);
    origin=hosting?.site??agent.origin;
    await wait(2000);
  } else web.setOrigin(origin);
  step='private session';
  await web.armSaved('reply',scope,remember);
  let client=await link(origin,send);
  check((await client.call('approval')).waiting);
  check(web.approve(client.digits));
  const first=await client.call('approval');
  check(first.mode==='reply');
  let token=first.token,key;
  if (remember) {
    step='remember and reconnect';
    check(first.remember);
    key=await client.rememberKey();
    check(!key.extractable);
    check((await client.call('remember',{},token)).days===7);
    await client.call('disconnect',{},token);
    client=await link(origin,send,key);
    const fresh=await client.call('approval');
    check(fresh.token && fresh.token!==token && fresh.mode==='reply' && !fresh.remember);
    token=fresh.token;
    console.log('Reconnected with a new encrypted session without another code.');
  }
  const call=(action,data={})=>client.call(action,data,token);
  check((await call('list')).items.length===0);
  step='create synthetic conversation';
  const label='Pear'+crypto.randomUUID().slice(0,6);
  const question='Remember the label '+label+'. Answer READY only.';
  const seed=new Session();
  let handle;
  try {
    await seed.ready;
    const models=(await seed.call('model/list',{})).data;
    const model=(models.find(m=>m.isDefault)??models[0]).model;
    const {thread}=await seed.call('thread/start',{model,cwd:scope.root,permissions:'display',
      approvalPolicy:'never',environments:[],ephemeral:false});
    check(thread.cwd===scope.root && !thread.ephemeral);
    created=seed.threadId=thread.id;
    await seed.sendInput(scope,[{type:'text',text:question,text_elements:[]}],()=>{});
    await wait(900);
    step='open writer';
    const {items}=await call('list');
    check(items.length===1);
    handle=items[0].handle;
    const held=await call('open',{handle});
    check(held.turns[0].question.includes(label) && held.turns[0].answer.includes('READY'));
    check(held.writerActive && !held.canReply);
    console.log('Read the question and final answer. Active writer blocked sending.');
  } finally { seed.close(); }
  await wait(900);
  step='review after release';
  check((await call('open',{handle})).canReply);
  const text='Repeat the label only.';
  const discarded=await call('review',{handle,text:'Discard this draft.'});
  await call('discard',{ticket:discarded.ticket});
  const review=await call('review',{handle,text});
  check(review.text===text && review.ticket);
  step='confirm and resolve';
  const {ticket}=review;
  await call('confirm',{ticket});
  let result=await call('confirm',{ticket});
  for(let i=0;i<85 && result.status==='running';i++) {
    await wait(1500);
    result=await call('receipt',{ticket});
  }
  check(result.status==='completed' && result.answer.includes(label));
  step='verify persisted conversation';
  const {data}=await readHistory('thread/turns/list',{threadId:created,limit:3,sortDirection:'desc',itemsView:'full'});
  check(data.length===2 && data[0].items.some(i=>i.type==='userMessage' && i.content[0].text===text)
    && data[0].items.some(i=>i.type==='agentMessage' && i.text.includes(label)));
  const refreshed=await call('open',{handle});
  check(refreshed.turns.length===2 && refreshed.turns[0].question===text);
  await call('disconnect');
  check(await call('list').then(()=>false,e=>e.status===401));
  if (remember) {
    web.revoke();
    check(await link(origin,send,key).then(()=>false,e=>e.status===401));
    console.log('Revoked device denied.');
  }
  console.log('Verified exactly one saved reply, retained context, two displayed turns, and disconnect.');
} catch {
  console.error('Saved check failed at '+step);
  process.exitCode=1;
} finally {
  web?.close();
  if (trustDir) rmSync(trustDir,{recursive:true,force:true});
  await agent?.close();
  if (created) {
    const cleanup=new Session();
    try {
      await cleanup.ready;
      await cleanup.call('thread/archive',{threadId:created});
      console.log('Archived only the synthetic conversation.');
    } finally { cleanup.close(); }
  }
  rmSync(folder,{recursive:true,force:true});
}
