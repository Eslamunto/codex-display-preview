import { execFile } from 'node:child_process';
import { lstat } from 'node:fs/promises';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { promisify } from 'node:util';
import { prepareReply, readHistory, ReplyNotSent, replyToThread } from './codex.ts';
import { validateProjectRoots, type Project } from './projects.ts';

type Summary = {id:string; title:string; project:string; updatedAt:number};
export type Revision = {projectId:string; turnId:string};
export interface ThreadReader {
  list(): Promise<Summary[]>;
  open(id:string, forReply?:boolean): Promise<{id:string; answer:string|null; revision?:Revision; writerActive?:true} | undefined>;
  reply?(id:string, revision:Revision, text:string, signal:AbortSignal): Promise<string>;
}

type Row = {id:string; name?:string; preview?:string; cwd:string; updatedAt:number;
  ephemeral:boolean; parentThreadId?:string};
type Turn = {id?:string; status:string; items:{type:string; phase?:string; text?:string}[]};
const clean = (s:string) => s.replace(/[\p{Cc}\p{Bidi_Control}]/gu,' ').replace(/\s+/g,' ').trim();

// A completed turn can still have a desktop writer. Lock files outlive the
// writer, so check only for an open handle on the selected thread's file.
// This is a hint. Codex always arbitrates ownership at thread/resume.
const execute = promisify(execFile);
async function hasWriter(id:string): Promise<boolean> {
  if (process.platform !== 'darwin' || !/^[0-9a-f-]{36}$/i.test(id)) return false;
  const home = process.env.CODEX_HOME || join(homedir(),'.codex');
  const lock = join(home,'thread-writer-locks',id+'.lock');
  try {
    if (!(await lstat(lock)).isFile()) return false;
    const {stdout} = await execute('/usr/sbin/lsof',['-nP','-t','--',lock],{timeout:1500,maxBuffer:4096});
    return /^\d+$/m.test(stdout);
  } catch { return false; } // Absent file or unsupported layout. Never acquire or remove a lock.
}

export function threadReader(projects: Project[], call = readHistory, run = replyToThread,
                             writerActive = hasWriter): ThreadReader {
  // One paired phone. Serialize reads so repeated taps cannot spawn a process per tap.
  let busy = false;
  function checkScope() {
    try { validateProjectRoots(projects); }
    catch { throw new ReplyNotSent('changed'); }
  }
  async function exclusive<T>(read:()=>Promise<T>) {
    if (busy) throw new ReplyNotSent('changed');
    busy = true;
    try {
      checkScope();
      const result = await read();
      // After a reply, even a failed scope check cannot rule out delivery.
      validateProjectRoots(projects);
      return result;
    } finally { busy = false; }
  }

  async function recent() {
    const {data} = await call('thread/list', {
      cwd:projects.map(p=>p.root), archived:false, sortKey:'updated_at', sortDirection:'desc',
      limit:50, useStateDbOnly:true, sourceKinds:['cli','vscode','appServer'],
    }) as {data:Row[]};
    return data.slice(0,50).flatMap(row => {
      const project = projects.find(p=>p.root === row.cwd);
      if (!project || row.parentThreadId || row.ephemeral !== false ||
          !Number.isSafeInteger(row.updatedAt) || !/^[a-f0-9-]{36}$/i.test(row.id)) return [];
      const title = clean(row.name ?? '') || clean(row.preview ?? '') || 'Untitled thread';
      return [{id:row.id,title:[...title].slice(0,120).join(''),project:project.name,updatedAt:row.updatedAt,scope:project}];
    });
  }
  return {
    list:()=>exclusive(async ()=>(await recent()).map(({scope,...row})=>row)),
    reply:(id,revision,text,signal)=>exclusive(async()=>{
      const scope=await prepareReply(async()=>{
        const selected=(await recent()).find(row=>row.id===id);
        if(!selected || selected.scope.id!==revision.projectId) throw new ReplyNotSent('changed');
        const {data}=await call('thread/turns/list',{threadId:id,limit:1,sortDirection:'desc',itemsView:'summary'}) as {data:Turn[]};
        if(!revision.turnId || data[0]?.id!==revision.turnId || data[0].status!=='completed') throw new ReplyNotSent('changed');
        checkScope();
        signal.throwIfAborted();
        return selected.scope;
      });
      const result=await run(scope,id,revision.turnId,text,signal);
      const answer = clean(result);
      return answer.length > 4000 ? answer.slice(0,3999)+'…' : answer;
    }),
    open:(id,forReply)=>exclusive(async () => {
      // Never accept a path, a raw RPC, or a thread outside the current allowed list.
      const selected = (await recent()).find(row=>row.id === id);
      if (!selected) return;
      const {data} = await call('thread/turns/list', {
        threadId:id, sortDirection:'desc', limit:3, itemsView:'full',
      }) as {data:Turn[]};
      for (const turn of data) {
        if (turn.status !== 'completed') continue;
        const answer = turn.items.findLast(item=>item.type === 'agentMessage' &&
          (item.phase == null || item.phase === 'final_answer') && item.text?.trim())?.text;
        if (answer) {
          const text = clean(answer);
          const revision = turn === data[0] && turn.id && {projectId:selected.scope.id,turnId:turn.id};
          const displayed = text.length > 4000 ? text.slice(0,3999)+'…' : text;
          if (forReply && await writerActive(selected.id)) return {id,answer:displayed,writerActive:true};
          return {id,...(revision ? {revision} : {}),answer:displayed};
        }
      }
      return {id,answer:null};
    }),
  };
}
