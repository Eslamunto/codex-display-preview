// Opt-in. Exercise the real CLI and an empty, disposable project without a turn.
import { spawn, spawnSync } from 'node:child_process';
import { once } from 'node:events';
import { mkdtempSync, readFileSync, existsSync, rmSync } from 'node:fs';
import { join } from 'node:path';
import { tmpdir } from 'node:os';
import { request } from 'node:https';
import { createHash } from 'node:crypto';
import { setTimeout as wait } from 'node:timers/promises';
import { pairingInvitation } from '../src/invite.ts';

// --voice-replies creates two synthetic conversations and continues only the reviewed one.
import { Session, readHistory } from '../src/codex.ts';
import { realpathSync } from 'node:fs';
import { randomUUID } from 'node:crypto';
const voice = process.argv.includes('--voice-replies');
const mode = voice ? 'replies' : 'threads';
const created=[];
const dir = mkdtempSync(join(tmpdir(),'cv-threads-'));
const file = join(dir,'invite');
const child = spawn(process.execPath,['src/main.ts','--tailnet','--threads-only',...(voice?['--voice-replies']:[]),'--project',dir,
  '--pair-file',file,'--port','18787'],{stdio:['ignore','pipe','ignore']});
const stopped = once(child,'close');
let output = '', step = 'startup';
child.stdout.on('data',chunk=>{output+=chunk;});
function requireCheck(value) { if (!value) throw Error(); }
try {
  for (let i=0;i<150 && (!existsSync(file) || !output.includes('https://'));i++) await wait(100);
  const address = output.split('\n').find(line=>line.startsWith('https://'));
  const [base,pin] = address.split('#');
  step = 'address-only QR';
  const invite = pairingInvitation(address,true,voice);
  requireCheck(invite?.startsWith('codexdisplay://'+mode+'?address='));
  const swift = (name,input)=>spawnSync('/usr/bin/swift',[name],{input,timeout:30000,encoding:'utf8'});
  const image = swift('src/invite.swift',invite+'\n');
  requireCheck(image.status===0 && swift('test/read-invite.swift',image.stdout).stdout===invite);
  step = 'pinned HTTPS';
  // Pin the socket before sending any headers or the one-time code.
  let token;
  async function call(path,method='GET',body) {
    const req = request(base+'/v1/'+path,{agent:false,method,rejectUnauthorized:false,
      headers:{'content-type':'application/json',...(token && {authorization:'Bearer '+token})}});
    req.setTimeout(30000,()=>req.destroy());
    const response = once(req,'response');
    const [socket] = await once(req,'socket');
    await once(socket,'secureConnect');
    if (createHash('sha256').update(socket.getPeerCertificate().raw).digest('hex')!==pin) {
      req.destroy();
      throw Error();
    }
    req.end(body && JSON.stringify(body));
    const [res] = await response;
    let data='';
    for await (const chunk of res) data+=chunk;
    return {code:res.statusCode,data:JSON.parse(data)};
  }
  requireCheck((await call('threads')).code===401);
  step='pairing';
  const code=readFileSync(file,'utf8');
  token=(await call(mode+'/pair','POST',{code})).data.token;
  requireCheck(token && !existsSync(file) && !output.includes(code) && !output.includes(token));
  step='empty project and task rejection';
  requireCheck((await call('threads')).data.threads.length===0);
  requireCheck((await call('tasks','POST',{})).code===404);
  if (voice) {
    const root=realpathSync(dir);
    async function seed(label,checkWriter=false) {
      const session=new Session();
      try {
        await session.ready;
        const models=(await session.call('model/list',{})).data;
        const model=(models.find(m=>m.isDefault)??models[0]).model;
        const {thread}=await session.call('thread/start',{model,cwd:root,permissions:'display',
          approvalPolicy:'never',environments:[],ephemeral:false});
        requireCheck(thread.cwd===root && !thread.ephemeral && thread.id && !created.includes(thread.id));
        created.push(thread.id);
        session.threadId=thread.id;
        const prompt='Remember the label '+label+'. Answer READY only.';
        const answer=await session.sendInput({root},[{type:'text',text:prompt,text_elements:[]}],()=>{});
        requireCheck(answer.includes('READY'));
        await wait(800);
        if(checkWriter){
          step='completed answer with desktop writer';
          const held=(await call('threads/'+thread.id)).data;
          requireCheck(held.id===thread.id && held.answer?.includes('READY') && held.writerActive===true && !held.ticket);
          console.log('Verified that a completed answer stays readable without a reply ticket while the writer is open.');
        }
        return {id:thread.id,label,prompt};
      } finally { session.close(); }
    }
    step='seed target';
    const target=await seed('Plum'+randomUUID().slice(0,6),true);
    step='open saved conversation';
    await wait(800);
    requireCheck((await call('threads')).data.threads[0]?.id===target.id);
    const path='threads/'+target.id;
    const {ticket,answer,writerActive}= (await call(path)).data;
    requireCheck(ticket && !writerActive && answer.includes('READY'));
    // Another conversation becomes the newest while the wearer reviews the target.
    // Inspect the same ordering directly. Refreshing the phone list invalidates the ticket.
    step='seed newer conversation';
    const decoy=await seed('Pear'+randomUUID().slice(0,6));
    step='verify changed conversation order';
    const {data:rows}=await readHistory('thread/list',{cwd:[root],archived:false,sortKey:'updated_at',
      sortDirection:'desc',limit:50,useStateDbOnly:true,sourceKinds:['cli','vscode','appServer']});
    requireCheck(rows.length===2 && rows[0].id===decoy.id && rows[1].id===target.id);
    step='confirm once';
    const text='Repeat the label only.';
    const post=()=>call(path+'/replies','POST',{ticket,text});
    requireCheck((await post()).code===200 && (await post()).code===409);
    step='resume and answer';
    let receipt;
    for(let i=0;i<120;i++){
      await wait(1000);
      receipt=(await call(path+'/replies/'+ticket)).data;
      if(receipt.status!=='running') break;
    }
    requireCheck(receipt.id===target.id && receipt.ticket===ticket && receipt.status==='completed'
      && receipt.answer?.includes(target.label) && !receipt.answer.includes(decoy.label));
    step='persisted history';
    for(const fixture of [target,decoy]){
      const {data}=await readHistory('thread/turns/list',{threadId:fixture.id,limit:3,sortDirection:'desc',itemsView:'full'});
      const expected=fixture===target ? [text,target.prompt] : [decoy.prompt];
      requireCheck(data.length===expected.length && data.every((turn,index)=>{
        const inputs=turn.items.filter(i=>i.type==='userMessage');
        return turn.status==='completed' && inputs.length===1 && inputs[0].content[0]?.text===expected[index];
      }));
      if(fixture===target) requireCheck(data[0].items.some(i=>i.type==='agentMessage'
        && i.text.includes(target.label) && !i.text.includes(decoy.label)));
    }
    console.log('Verified one saved reply to the reviewed thread after reordering and no reply to the newer conversation.');
  }
  step='revocation';
  requireCheck((await call(mode+'/pair','DELETE')).data.ok && (await call('threads')).code===401);
  console.log('Verified Threads QR, TLS pin, isolated pairing, empty project, task rejection and revocation.');
} catch {
  console.error('Threads check failed at '+step+'.');
  process.exitCode=1;
} finally {
  child.kill();
  await stopped;
  for(const threadId of created){
    let cleanup;
    try {
      cleanup=new Session();
      await cleanup.ready;
      await cleanup.call('thread/archive',{threadId});
      console.log('Archived a synthetic thread.');
    } catch {
      console.error('Could not archive a synthetic thread.');
      process.exitCode=1;
    } finally {cleanup?.close();}
  }
  rmSync(dir,{recursive:true,force:true});
}
