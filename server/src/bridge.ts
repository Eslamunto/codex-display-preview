import { createHash, randomBytes, randomInt, randomUUID, timingSafeEqual } from 'node:crypto';
import type { IncomingMessage, ServerResponse } from 'node:http';
import type { Revision, ThreadReader } from './threads.ts';
import { ReplyNotSent, ThreadInUse } from './codex.ts';
import { draftName, saveDraft, validateProjectRoots, type Project } from './projects.ts';
import { type Agent, type Request, type Snapshot, SafeError } from './types.ts';

const uuid = /^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$/i;
const MAX_IMAGE = 5 * 1024 * 1024;
const MAX_BODY = Math.ceil(MAX_IMAGE * 4 / 3) + 100_000;
const digest = (value: string) => createHash('sha256').update(value).digest();
const same = (hash: Buffer, value: string) => timingSafeEqual(hash, digest(value));
type Json = Record<string, unknown>;
type Entry = { task: Snapshot; inputHash: Buffer; abort: AbortController; touched: number };

class Fault extends Error {
  status: number;
  constructor(status: number, message: string) { super(message); this.status = status; }
}

function objectKeys(value: Json, allowed: string[]) {
  if (Object.keys(value).some(key => !allowed.includes(key))) throw new Fault(400, 'Unexpected request fields.');
}

async function payload(req: IncomingMessage, limit: number): Promise<Json> {
  const length = Number(req.headers['content-length']);
  if (length === 0) return {};
  if (length > limit) throw new Fault(413, 'Request too large.');
  if (req.headers['content-type']?.split(';')[0].trim() !== 'application/json') throw new Fault(415, 'Expected JSON.');
  const pieces: Buffer[] = [];
  let bytes = 0;
  for await (const chunk of req) {
    bytes += chunk.length;
    if (bytes > limit) throw new Fault(413, 'Request too large.');
    pieces.push(chunk);
  }
  if (!bytes) return {};
  let value;
  try { value = JSON.parse(Buffer.concat(pieces).toString('utf8')); } catch { throw new Fault(400, 'Malformed JSON.'); }
  if (!value || typeof value !== 'object' || Array.isArray(value)) throw new Fault(400, 'Expected JSON object.');
  return value;
}

function requestFrom(value: Json): Request {
  objectKeys(value, ['id','projectId','text','mode','imageBase64']);
  const {id, projectId, text, mode, imageBase64} = value;
  if (typeof id !== 'string' || !uuid.test(id) || typeof projectId !== 'string' ||
      typeof text !== 'string' || !text.trim() || text.length > 12000 || (mode !== 'ask' && mode !== 'draft')) {
    throw new Fault(400, 'Expected a task UUID, allowed project, request and mode.');
  }
  if (imageBase64 !== undefined) {
    if (typeof imageBase64 !== 'string') throw new Fault(400, 'Expected a JPEG or PNG frame.');
    const bytes = Buffer.from(imageBase64, 'base64');
    if (bytes.length > MAX_IMAGE) throw new Fault(413, 'Selected frame exceeds 5 MB.');
    const signature = bytes.subarray(0, 8).toString('hex');
    if (bytes.toString('base64') !== imageBase64 || (!signature.startsWith('ffd8ff') && signature !== '89504e470d0a1a0a')) {
      throw new Fault(400, 'Expected a JPEG or PNG frame.');
    }
  }
  return {id, projectId, text, mode, imageBase64};
}

export type Settings = ({ agent: Agent; threads?: never; replies?:never } | { threads: ThreadReader; agent?: never; replies?:boolean }) & {
  projects: Project[];
  legacyDrafts?: boolean;
  pairingConsumed?: () => void;
  now?: () => number;
  timeoutMs?: number;
}

const working = (task: Snapshot) => task.status === 'queued' || task.status === 'running';
function cancel(entry: Entry, reason: string) {
  entry.task.status = 'cancelled';
  entry.task.progress = reason;
  delete entry.task.approval;
  entry.abort.abort();
}

export function createBridge(settings: Settings) {
  const {projects, agent, threads, pairingConsumed, now = Date.now, timeoutMs = 120000} = settings;
  validateProjectRoots(projects);
  let pairing: { hash: Buffer; until: number; remaining: number } | undefined;
  let tokenHash: Buffer | undefined;
  const records = new Map<string, Entry>();
  const used = new Set<string>();
  // A ticket belongs to the last opened thread and latest completed turn. A
  // send consumes it synchronously. Recovery only reads the resulting receipt.
  let offer: {ticket:string; id:string; revision:Revision; expires:number} | undefined;
  let expired: {ticket:string; id:string; until:number} | undefined;
  let receipt: {ticket:string; id:string; status:'running'|'completed'|'failed'|'not_sent'; answer?:string; reason?:ReplyNotSent['reason']; writerActive?:true} | undefined;
  let replying: AbortController | undefined;
  let receiptExpiry = 0;

  function clearCode() {
    if (!pairing) return;
    pairing = undefined;
    pairingConsumed?.();
  }

  function revoke() {
    clearCode();
    tokenHash = undefined;
    offer = receipt = expired = undefined;
    replying?.abort();
    replying = undefined;
    for (const entry of records.values()) cancel(entry, 'Device unpaired');
    agent?.close();
    records.clear();
    used.clear();
  }

  function pairCode() {
    if (tokenHash) throw new SafeError('Device already paired. Revoke it before pairing again.');
    clearCode();
    const code = randomInt(0, 100000000).toString().padStart(8, '0');
    pairing = { hash:digest(code), until:now() + 300000, remaining:5 };
    return code;
  }

  function prune() {
    // An unused ticket can expire while the previous receipt is still useful.
    // Keep that proof separately. Superseded and consumed offers never enter here.
    if (offer && now() >= offer.expires) {
      expired = {id:offer.id, ticket:offer.ticket, until:offer.expires+300000};
      offer = undefined;
    }
    if (expired && now() >= expired.until) expired = undefined;
    if (!replying && now() >= receiptExpiry) receipt = undefined;
    if (pairing && now() >= pairing.until) clearCode();
    for (const [id, entry] of records) {
      if (entry.task.approval && Date.parse(entry.task.approval.expiresAt) <= now()) cancel(entry, 'Review expired');
      if (!working(entry.task) && !entry.task.approval && now() - entry.touched > 30 * 60000) records.delete(id);
    }
  }

  const sweep = setInterval(prune, 30000).unref();
  function close() { clearInterval(sweep); revoke(); }

  async function run(entry: Entry, project: Project, request: Request) {
    const {task, abort} = entry;
    const timeout = setTimeout(() => {
      task.status = 'failed';
      task.error = task.progress = 'Task timed out. No changes were made.';
      abort.abort();
    }, timeoutMs);
    try {
      task.status = 'running';
      if (!agent) throw Error();
      const answer = await agent.run(project, request, message => {
        if (!abort.signal.aborted) task.progress = message;
      }, abort.signal);
      if (abort.signal.aborted) return;
      if (!answer.trim() || answer.length > 64000) throw new SafeError('Response too long or empty. Try a shorter request.');
      if (request.mode === 'draft') {
        task.status = 'review';
        task.progress = 'Review the new file on your phone';
        task.approval = {
          id:randomUUID(),
          content:answer, destination:project.name + '/' + draftName(task.id,settings.legacyDrafts),
          expiresAt:new Date(now() + 300000).toISOString().replace(/\.\d{3}Z$/, 'Z'),
        };
      } else {
        task.status = 'completed';
        task.progress = 'Answer ready';
        task.answer = answer;
      }
    } catch (error) {
      if (abort.signal.aborted) return;
      task.status = 'failed';
      task.error = task.progress = error instanceof SafeError ? error.message : 'Codex could not complete the request.';
    } finally {
      entry.touched = now();
      clearTimeout(timeout);
    }
  }

  function start(request: Request) {
    const project = projects.find(p => p.id === request.projectId);
    if (!project) throw new Fault(404, 'Project unavailable.');
    const fingerprint = JSON.stringify(request);
    const existing = records.get(request.id);
    if (existing && same(existing.inputHash, fingerprint)) return existing.task;
    if (used.has(request.id.toLowerCase())) throw new Fault(409, 'Task ID already used. Retrieve the original task.');
    if (used.size >= 4096 || records.size >= 256) throw new Fault(429, 'Too many tasks. Wait before starting another.');
    for (const {task} of records.values()) {
      if (task.projectId === project.id && working(task)) throw new Fault(409, 'This project is busy.');
    }
    const task: Snapshot = {id:request.id, projectId:project.id, status:'queued', progress:'Request received'};
    const entry: Entry = { task, inputHash:digest(fingerprint), abort:new AbortController(), touched:now() };
    used.add(request.id.toLowerCase());
    records.set(task.id, entry);
    void run(entry, project, request);
    return task;
  }

  function review(entry: Entry, body: Json) {
    objectKeys(body, ['approvalId', 'decision']);
    const {task} = entry;
    if (task.status !== 'review' || !task.approval || body.approvalId !== task.approval.id ||
        (body.decision !== 'approve' && body.decision !== 'deny')) throw new Fault(409, 'Review is no longer valid.');
    entry.touched = now();
    if (body.decision === 'deny') {
      cancel(entry, 'Draft declined');
      return task;
    }
    // Consume the one-time challenge before synchronous exclusive creation.
    // No gap for a second handler to modify, cancel or repeat the approval.
    const approval = task.approval;
    delete task.approval;
    try {
      saveDraft(projects.find(p => p.id === task.projectId)!, task.id, approval.content,settings.legacyDrafts);
      task.status = 'completed';
      task.progress = 'Saved and verified ' + approval.destination;
      task.answer = task.progress + '\n\n' + approval.content;
    } catch {
      task.status = 'failed';
      task.error = task.progress = 'Could not verify the file. Inspect the destination before trying again.';
    }
    return task;
  }

  function authenticate(req: IncomingMessage) {
    const auth = req.headers.authorization;
    if (!auth?.startsWith('Bearer ') || !tokenHash || !same(tokenHash, auth.slice(7))) {
      throw new Fault(401, 'Pair this device with your Mac.');
    }
  }

  async function voice(req: IncomingMessage, id:string, ticket?:string) {
    if (!threads?.reply || !uuid.test(id)) throw new Fault(404,'Unavailable.');
    if (req.method === 'GET' && ticket && receipt?.ticket === ticket && receipt.id === id) return receipt;
    if (req.method === 'GET' && ticket && expired?.ticket === ticket && expired.id === id) {
      return {id,ticket,status:'not_sent',reason:'expired'};
    }
    if (req.method !== 'POST' || ticket) throw new Fault(404,'Unavailable.');
    const body = await payload(req,4096);
    authenticate(req);
    objectKeys(body,['ticket','text']);
    const {text} = body;
    if (typeof text !== 'string' || !text.trim() || text.length>600 || /[\p{Cc}\p{Bidi_Control}]/u.test(text)) {
      throw new Fault(400,'Invalid dictation.');
    }
    if (!offer || offer.expires<=now() || offer.id!==id || offer.ticket!==body.ticket || replying) {
      throw new Fault(409,'Open the latest answer and review again.');
    }
    const accepted=offer;
    offer=undefined;
    const abort=new AbortController();
    replying=abort;
    receipt={id,ticket:accepted.ticket,status:'running'};
    const current=receipt;
    const timeout=setTimeout(()=>abort.abort(),timeoutMs).unref();
    void threads.reply(id,accepted.revision,text,abort.signal).then(answer=>{
      if(!answer || abort.signal.aborted) throw Error();
      current.answer=answer;
      current.status='completed';
    }).catch(error=>{
      if(error instanceof ReplyNotSent && (error.reason==='changed' || error.reason==='unavailable')) {
        current.status='not_sent';
        current.reason=error.reason;
        if(error instanceof ThreadInUse) current.writerActive=true;
      } else current.status='failed';
    }).finally(()=>{
      clearTimeout(timeout);
      if(replying===abort) {
        replying=undefined;
        receiptExpiry=now()+300000;
      }
    });
    return current;
  }

  async function route(req: IncomingMessage) {
    const {url, method} = req;
    if (!url || 'origin' in req.headers || 'sec-fetch-site' in req.headers) throw new Fault(403, 'Native client required.');
    prune();
    if (method === 'GET' && url === '/health') return {ok:true};
    const pairingRoute = settings.replies ? '/v1/replies/pair' : threads ? '/v1/threads/pair' : '/v1/pair';
    if (method === 'POST' && url === pairingRoute) {
      const body = await payload(req, 512);
      objectKeys(body, ['code']);
      prune();
      if (!pairing || typeof body.code !== 'string' || !same(pairing.hash, body.code)) {
        if (pairing && --pairing.remaining <= 0) clearCode();
        throw new Fault(401, 'Invalid or expired code. Request a new one on the Mac.');
      }
      clearCode();
      const token = randomBytes(32).toString('base64url');
      tokenHash = digest(token);
      return {token};
    }
    authenticate(req);
    if (method === 'DELETE' && url === pairingRoute) { revoke(); return {ok:true}; }
    if (threads) {
      if (method === 'GET' && url === '/v1/threads/check') return {ok:true};
      const reply = /^\/v1\/threads\/([a-f0-9-]+)\/replies(?:\/([a-f0-9-]+))?$/.exec(url);
      if (settings.replies && reply) return voice(req,reply[1],reply[2]);
      const id = url.slice('/v1/threads/'.length);
      if (method !== 'GET' || !(url === '/v1/threads' || (url.startsWith('/v1/threads/') && uuid.test(id)))) {
        throw new Fault(404, 'Unknown route.');
      }
      offer=undefined;
      if (url === '/v1/threads') {
        const rows=await threads.list();
        authenticate(req);
        return {threads:rows};
      }
      const result=await threads.open(id,settings.replies);
      authenticate(req);
      if (!result || result.id!==id) throw new Fault(404, 'Thread unavailable.');
      if (settings.replies && result.writerActive) return {id,answer:result.answer,writerActive:true};
      if (settings.replies && result.revision && !replying) {
        offer={id,ticket:randomUUID(),revision:result.revision,expires:now()+180000};
      }
      return {id,answer:result.answer,ticket:offer?.ticket};
    }
    if (method === 'GET' && url === '/v1/projects') return {projects:projects.map(({id,name}) => ({id,name}))};
    const match = /^\/v1\/tasks\/([a-f0-9-]+)(?:\/(review|cancel))?$/i.exec(url);
    const create = method === 'POST' && url === '/v1/tasks';
    const body = method === 'POST' ? await payload(req, create ? MAX_BODY : 1024) : {};
    authenticate(req); // Session could have been revoked during a large upload.
    prune();
    if (create) return start(requestFrom(body));
    if (match) {
      const [,id, action] = match;
      const entry = records.get(id);
      if (!entry) throw new Fault(404, 'No task in this session.');
      if (!action && method === 'GET') return entry.task;
      if (action === 'review' && method === 'POST') return review(entry, body);
      if (action === 'cancel' && method === 'POST') {
        objectKeys(body, []);
        if (working(entry.task) || entry.task.approval) cancel(entry, 'Task cancelled');
        return entry.task;
      }
    }
    throw new Fault(404, 'Unknown route.');
  }

  async function handle(req: IncomingMessage, res: ServerResponse) {
    res.setHeader('Content-Type', 'application/json; charset=utf-8');
    res.setHeader('Cache-Control', 'no-store');
    res.setHeader('X-Content-Type-Options', 'nosniff');
    try { res.end(JSON.stringify(await route(req))); }
    catch (error) {
      const fault = error instanceof Fault ? error : new Fault(500, 'Bridge request failed.');
      res.statusCode = fault.status;
      res.end(JSON.stringify({error:fault.message}));
    }
  }

  return {handle, pairCode, revoke, close};
}
