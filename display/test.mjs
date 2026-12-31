import test from 'node:test';
import assert from 'node:assert/strict';
import {request} from 'node:http';
import {existsSync,readdirSync} from 'node:fs';
import {nextFocus,paginate} from './public/model.js';
import {start} from './server.mjs';

test('directions stop at edges and move between rows and actions',()=>{
  const rows=[['mac'],['ask'],['one'],['prev','next']];
  for (const [from,key,to] of [
    ['ask','Down','one'],['one','Up','ask'],['mac','Up','mac'],
    ['prev','Right','next'],['next','Left','prev'],['next','Up','one'],
    ['next','Down','next'],['ask','Right','ask']
  ]) assert.equal(nextFocus(rows,from,'Arrow'+key),to);
});
test('pages preserve words, wide characters and long identifiers',()=>{
  const message='On the trail   '+ '山'.repeat(55)+' '+ 'x'.repeat(299)+' 😀';
  const pages=paginate(message);
  assert.equal(pages.join('').replaceAll(' ',''),message.replaceAll(' ',''));
  assert.ok(pages.every(p=>p.length>0 && p.length<=108));
  assert.ok(pages.some(p=>p==='山'.repeat(54)));
});

test('page breaks keep combining accents and family emoji together',()=>{
  for (const [prefix,cluster] of [['a'.repeat(107),'e\u0301'],['b'.repeat(106),'👨‍👩‍👧‍👦']]) {
    const message=prefix+cluster;
    const pages=paginate(message);
    assert.equal(pages.join(''),message);
    assert.ok(pages.every(page=>page.length>0));
    assert.ok(pages.some(page=>page.includes(cluster)));
  }
});

async function fixture(t) {
  let time=0,token;
  const turns=[];
  const app=await start({port:0,now:()=>time,makeAgent:()=>({
    run(project,request,progress,signal) {
      return new Promise((resolve,reject)=>turns.push({project,request,signal,resolve,reject}));
    }, close() {}
  })});
  t.after(()=>app.close());
  const post=async (path,body,expected=200,extra={})=>{
    const response=await fetch(app.origin+'/api/'+path,{
      method:'POST',headers:{origin:app.origin,'content-type':'application/json',
        ...(token?{authorization:'Bearer '+token}:{}),...extra},
      body:JSON.stringify(body)
    });
    assert.equal(response.status,expected,path);
    assert.equal(response.headers.get('access-control-allow-origin'),null);
    if (expected===200) return response.json();
  };
  async function pair(code=app.issue()) {
    const result=await post('pair',{code});
    assert.equal(result.ttlMs,900000);
    token=result.token;
  }
  return {...app,turns,post,pair,advance:ms=>{ time+=ms; }};
}

test('serve only packaged assets with a valid launcher and restrictive headers',async t=>{
  const {origin}=await fixture(t);
  const home=await fetch(origin);
  assert.match(await home.text(),/mrbd-web-app-capable/);
  assert.equal(home.headers.get('cache-control'),'no-store');
  assert.match(home.headers.get('content-security-policy'),/frame-ancestors 'none'/);
  const manifest=await fetch(origin+'/.well-known/meta-wearables-manifest.json');
  const info=await manifest.json();
  assert.equal(info.name,'Codex Display');
  assert.equal(info.version,1);
  assert.match((await fetch(new URL(info.appearance.icon.src,manifest.url))).headers.get('content-type'),/image\/svg/);
  for (const path of ['/server.mjs','/server/demo/Welcome.md','/api/status','/app.js?token=x'])
    assert.equal((await fetch(origin+path)).status,404);
});
test('enforce exact host, origin, request type, size and authentication',async t=>{
  const {origin,post}=await fixture(t);
  const status=await new Promise((resolve,reject)=>{
    request(origin,{headers:{host:'example.invalid'}},res=>{ res.resume();resolve(res.statusCode); })
      .on('error',reject).end();
  });
  assert.equal(status,403);
  await post('pair',{},403,{origin:'https://example.invalid'});
  await post('pair',{},403,{'sec-fetch-site':'cross-site'});
  await post('pair',{},415,{'content-type':'text/plain'});
  await post('pair',{code:'x'.repeat(2050)},413);
  await post('ask',{id:crypto.randomUUID(),text:'Demo'},401);
});
test('limit attempts, expire challenges, consume once and revoke on rotation',async t=>{
  const {issue,post,pair,advance}=await fixture(t);
  let code=issue();
  for (let i=0;i<5;i++) await post('pair',{code:'invalid'},401);
  await post('pair',{code},401);
  code=issue();
  advance(300000);
  await post('pair',{code},401);
  code=issue();
  await pair(code);
  await post('pair',{code},401);
  issue();
  await post('disconnect',{},401);
  await pair();
  advance(900000);
  await post('disconnect',{},401);
});
test('only the isolated Demo is visible and one reviewed request starts one turn',async t=>{
  const {post,pair,turns}=await fixture(t);
  await pair();
  const id=crypto.randomUUID(), text='Marker?';
  await post('ask',{id,text,projectId:'other'},400);
  await post('ask',{id,text,mode:'draft'},400);
  await post('ask',{id,text:'a'.repeat(121)},400);
  for (let i=0;i<2;i++) assert.equal((await post('ask',{id,text})).status,'running');
  await post('ask',{id,text:'changed'},409);
  await post('ask',{id:crypto.randomUUID(),text},409);
  assert.equal(turns.length,1);
  const {project,request,resolve}=turns[0];
  assert.deepEqual(request,{id,text,projectId:'demo',mode:'ask'});
  assert.deepEqual(readdirSync(project.root),['Welcome.md']);
  resolve('Aurora 42');
  assert.deepEqual(await post('status',{id}),{status:'completed',answer:'Aurora 42'});
  await post('ask',{id:crypto.randomUUID(),text});
  await post('ask',{id,text},409);
  await post('status',{id},404);
  await post('disconnect',{});
  assert.equal(turns[1].signal.aborted,true);
  assert.ok(!existsSync(project.root));
  await post('status',{id},401);
});
test('cancel suppresses late answers and failures do not disclose agent errors',async t=>{
  const {post,pair,turns}=await fixture(t);
  await pair();
  let id=crypto.randomUUID();
  await post('ask',{id,text:'first'});
  await post('cancel',{id});
  assert.equal(turns[0].signal.aborted,true);
  turns[0].resolve('late');
  assert.deepEqual(await post('status',{id}),{status:'cancelled'});
  id=crypto.randomUUID();
  await post('ask',{id,text:'second'});
  turns[1].reject(new Error('private detail'));
  assert.deepEqual(await post('status',{id}),{status:'failed'});
});

test('an idle client can detect Terminal revocation without reading the last answer',async t=>{
  const {post,pair,revoke}=await fixture(t);
  await pair();
  assert.deepEqual(await post('session',{}),{ok:true});
  revoke();
  await post('session',{},401);
});
