// Drop only the disposable listener. The TLS identity, bridge, in-flight
// agent and pairing must all outlive the outage.
import { once } from 'node:events';
import { readdirSync } from 'node:fs';
import type { IncomingMessage, ServerResponse } from 'node:http';
import type { Server } from 'node:https';
import { connect, type Socket } from 'node:net';
import { Readable } from 'node:stream';
import { setTimeout as wait } from 'node:timers/promises';
import { isDeepStrictEqual } from 'node:util';
import type { createBridge } from '../src/bridge.ts';
import { tailnetIPv4 } from '../src/lan.ts';
import { readProjectFile, type Project } from '../src/projects.ts';
import type { Snapshot } from '../src/types.ts';

// Inspect the small decision before allowing any bytes near the file writer.
// Both interruption probes use the real handler to authenticate and decline.
export async function declineOnly(req: IncomingMessage, approvalId: string) {
  const parts: Buffer[] = [];
  let bytes = 0;
  for await (const part of req) {
    bytes += part.length;
    if (bytes > 1024) throw Error('Unexpected review size.');
    parts.push(part);
  }
  const body = JSON.parse(Buffer.concat(parts).toString('utf8'));
  if (!approvalId || !isDeepStrictEqual(body,{approvalId,decision:'deny'})) throw Error('Expected a decline.');
  const {method,url,headers} = req;
  return Object.assign(Readable.from(parts),{method,url,headers}) as IncomingMessage;
}

async function expectRefusal(host: string, port: number, signal: AbortSignal) {
  const socket = connect({host,port,family:4,signal});
  socket.setTimeout(1500, () => socket.destroy(Error('Listener check timed out.')));
  try {
    await once(socket,'connect',{signal});
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === 'ECONNREFUSED') return;
    throw Error('Could not verify the listener outage.');
  } finally {
    socket.destroy();
  }
  throw Error('The test endpoint still accepts connections.');
}

export function listenerOutage(server: Server, demo: Project, options: {mode?: 'ask' | 'draft'; delayMs?: number} = {}) {
  const {mode = 'ask',delayMs = 22000} = options;
  const welcome = readProjectFile(demo,'Welcome.md');
  const unchanged = () => readdirSync(demo.root).length === 1 && readProjectFile(demo,'Welcome.md') === welcome;
  const controller = new AbortController();
  const {signal} = controller;
  const sockets = new Set<Socket>();
  server.on('connection', socket => {
    sockets.add(socket);
    socket.once('close', () => sockets.delete(socket));
  });
  let task: string | undefined, review: Snapshot | undefined;
  let submitted = false, failed = false, finished = false, revoked = false, outageMs = 0;
  let stopping = false, recovered = false, declining = false;

  async function interrupt() {
    signal.throwIfAborted();
    const endpoint = server.address();
    if (!endpoint || typeof endpoint === 'string' ||
        (endpoint.address !== '127.0.0.1' && !tailnetIPv4(endpoint.address))) throw Error('Unexpected test binding.');
    const {address:host, port} = endpoint;
    const closed = once(server,'close',{signal});
    server.close();
    // Let the complete acknowledgement drain. Also close partial TLS
    // handshakes, which closeAllConnections alone does not cover.
    const drain = setTimeout(() => { for (const socket of sockets) socket.destroy(); },100);
    try { await closed; } finally { clearTimeout(drain); }
    await expectRefusal(host,port,signal);
    const start = performance.now();
    await wait(delayMs + 1,undefined,{signal});
    await expectRefusal(host,port,signal);
    const elapsed = Math.floor(performance.now() - start);
    signal.throwIfAborted();
    server.listen({host,port,signal});
    await once(server,'listening',{signal});
    outageMs = elapsed;
  }

  function stopAfter(res: ServerResponse) {
    stopping = true;
    res.setHeader('Connection','close');
    res.once('finish', () => { interrupt().catch(() => { failed = true; }); });
  }

  function checkDraft(job: Snapshot, res: ServerResponse, decision: boolean) {
    if (decision || finished) {
      if (job.status !== 'cancelled' || job.progress !== 'Draft declined' || job.answer || job.approval) failed = true;
      else finished = true;
      return;
    }
    if (!review && ['queued','running'].includes(job.status) && !job.approval && !job.answer) return;
    const change = job.approval;
    if (job.status !== 'review' || job.answer || !change?.id || !change.content ||
        change.destination !== demo.name + '/CodexDisplay-' + task + '.md' ||
        !(Date.parse(change.expiresAt) > Date.now()) || (review && !isDeepStrictEqual(review,job))) {
      failed = true;
      return;
    }
    // Let the phone open the first proposal. Its next normal five-second
    // poll must see that same proposal before we interrupt the listener.
    if (!review) review = job;
    else if (!stopping) stopAfter(res);
    else if (outageMs) recovered = true;
  }

  return {
    get outageMs() { return outageMs; },
    cancel() {
      controller.abort();
      for (const socket of sockets) socket.destroy();
    },
    verify() {
      if (failed || !finished || !revoked || outageMs < delayMs || !unchanged()) {
        throw Error('Incomplete outage recovery or changed Demo.');
      }
    },
    async handle(bridge: ReturnType<typeof createBridge>, req: IncomingMessage, res: ServerResponse) {
      const submit = req.method === 'POST' && req.url === '/v1/tasks';
      const read = req.method === 'GET' && req.url?.startsWith('/v1/tasks/');
      const revoke = req.method === 'DELETE' && req.url === '/v1/pair';
      const decision = req.method === 'POST' && req.url === '/v1/tasks/' + task + '/review';
      function reject() {
        failed = true;
        req.resume();
        res.writeHead(409).end('{"error":"Unexpected outage request."}');
      }
      if (decision) {
        if (!recovered || !review?.approval || declining) return reject();
        try {
          req = await declineOnly(req,review.approval.id);
          if (declining || !unchanged()) return reject();
          declining = true;
        } catch { return reject(); }
      } else if ((req.method === 'POST' && req.url !== '/v1/pair' && (!submit || submitted)) ||
          (read && (!task || (stopping && !outageMs) || req.url !== '/v1/tasks/' + task)) ||
          (revoke && !finished)) {
        return reject();
      }
      if (submit) submitted = true;
      if (submit || read || decision || revoke) {
        const end = res.end.bind(res);
        res.end = ((payload: string) => {
          res.end = end;
          const job = JSON.parse(payload);
          if (res.statusCode !== 200) failed = true;
          else if (revoke) revoked = job.ok === true;
          else if (!job.id || job.projectId !== demo.id) failed = true;
          else if (submit && ['queued','running'].includes(job.status) && !job.answer && !job.approval) {
            task = job.id;
            if (mode === 'ask') stopAfter(res);
          } else if (submit || job.id !== task) failed = true;
          else if (mode === 'draft') checkDraft(job,res,decision);
          else if (job.approval) failed = true;
          else if (job.status === 'completed' && job.answer) finished = true;
          else if (!['queued','running'].includes(job.status)) failed = true;
          return end(payload);
        }) as ServerResponse['end'];
      }
      await bridge.handle(req,res);
    },
  };
}
