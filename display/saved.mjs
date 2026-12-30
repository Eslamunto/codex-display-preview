// The Mac selects one directory. Only opaque, session-local handles leave it.
import {randomUUID} from 'node:crypto';
import {threadReader} from '../server/src/threads.ts';
import {readHistory, ReplyNotSent, ThreadInUse} from '../server/src/codex.ts';
import {validateProjectRoots} from '../server/src/projects.ts';

function fail(status) { throw Object.assign(Error(),{status}); }
function fields(data,...keys) {
  if (!data || typeof data!=='object' || Array.isArray(data) ||
      Object.keys(data).length!==keys.length || keys.some(key=>!Object.hasOwn(data,key))) fail(400);
}
function clean(text,limit=4000) {
  const value=String(text??'').replace(/[\p{Cc}\p{Bidi_Control}]/gu,' ').replace(/\s+/gu,' ').trim();
  return value.length>limit?value.slice(0,limit-1)+'…':value;
}
function visibleTurns(data) {
  return data.slice(0,10).filter(turn=>turn.status==='completed').flatMap(turn=>{
    const question=turn.items.filter(i=>i.type==='userMessage').flatMap(i=>
      (i.content??[]).filter(c=>c.type==='text').map(c=>c.text)).join(' ');
    const answer=turn.items.findLast(i=>i.type==='agentMessage' &&
      (i.phase==null || i.phase==='final_answer') && i.text?.trim())?.text;
    return answer?[{question:clean(question,1600),answer:clean(answer)}]:[];
  });
}

export function savedSession({project,mode,now=Date.now,read=readHistory,run,writer}) {
  if (!['browse','reply'].includes(mode)) fail(403);
  validateProjectRoots([project]);
  const rows=new Map();
  let closed=false,reading=false,turns,selected,review,receipt,controller;
  let reads=0,sends=0;
  // Use the native reader's exact project and active-writer checks. Capture only
  // visible messages from the same scoped lookup, never tools or raw transcripts.
  const reader=threadReader([project],async(method,args)=>{
    if (method==='thread/turns/list' && args.itemsView==='full') {
      const result=await read(method,{...args,limit:10});
      turns=visibleTurns(result.data);
      return result;
    }
    return read(method,args);
  },run,writer);

  function check() { if (closed) fail(401); }
  async function load(action,data) {
    if (reading || receipt?.status==='running') fail(409);
    if (++reads>90) fail(429);
    reading=true;
    selected=review=undefined;
    try {
      if (action==='list') {
        fields(data);
        rows.clear();
        const recent=await reader.list();
        check();
        const items=recent.map(({id,title,updatedAt})=>{
          const handle=randomUUID();
          rows.set(handle,{id,title,updatedAt});
          return {handle,title,updatedAt};
        });
        return {items};
      }
      fields(data,'handle');
      const row=rows.get(data.handle);
      if (!row) fail(404);
      const result=await reader.open(row.id,mode==='reply');
      check();
      if (!result) fail(404);
      const ready=mode==='reply' && !result.writerActive && result.revision && result.answer;
      if (ready) selected={...row,revision:result.revision,handle:data.handle,until:now()+180000};
      return {turns:turns??[],canReply:!!ready,writerActive:!!result.writerActive};
    } finally { turns=undefined; reading=false; }
  }
  function confirm(ticket) {
    if (receipt?.ticket===ticket && ticket) return receipt;
    if (!review || review.ticket!==ticket || review.until<=now() || reading || receipt?.status==='running') fail(409);
    if (++sends>10) fail(429);
    const {id,revision,text}=review;
    review=selected=undefined;
    const entry=receipt={ticket,status:'running'};
    const abort=controller=new AbortController();
    const timeout=setTimeout(()=>{entry.status='uncertain';abort.abort();},120000).unref();
    void reader.reply(id,revision,text,abort.signal).then(answer=>{
      if (closed || abort.signal.aborted) return;
      if (!answer) throw Error();
      Object.assign(entry,{status:'completed',answer});
    }).catch(error=>{
      if (closed || abort.signal.aborted) return;
      entry.status=error instanceof ReplyNotSent?'not_sent':'uncertain';
      if (error instanceof ThreadInUse) entry.writerActive=true;
    }).finally(()=>{clearTimeout(timeout); if (controller===abort) controller=undefined;});
    return entry;
  }
  async function dispatch(action,data) {
    check();
    if (action==='list'||action==='open') return load(action,data);
    if (mode!=='reply') fail(403);
    if (action==='review') {
      fields(data,'handle','text');
      const {handle,text}=data;
      if (!selected || selected.handle!==handle || selected.until<=now() || reading) fail(409);
      if (typeof text!=='string' || !text.trim() || text.length>240 ||
          /[\p{Cc}\p{Bidi_Control}]/u.test(text) || text!==text.trim()) fail(400);
      review={...selected,ticket:randomUUID(),text};
      return {ticket:review.ticket,title:review.title,updatedAt:review.updatedAt,text};
    }
    fields(data,'ticket');
    if (action==='confirm') return confirm(data.ticket);
    if (action==='discard' && review && data.ticket===review.ticket) {
      review=undefined;
      return {ok:true};
    }
    if (action==='receipt' && receipt && receipt.ticket===data.ticket) return receipt;
    fail(404);
  }
  function close() {
    closed=true;
    controller?.abort();
    rows.clear();
    turns=selected=review=receipt=undefined;
  }
  return {dispatch,close,sending:()=>receipt?.status==='running'};
}
