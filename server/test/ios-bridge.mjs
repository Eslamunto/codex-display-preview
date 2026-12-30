// Test-only listener for the iOS integration harness. Everything below uses a
// disposable project and a fresh pairing. No failure controls ship in main.ts.
import { createServer } from 'node:https';
import { hash } from 'node:crypto';
import { once } from 'node:events';
import { readFileSync, readdirSync, unlinkSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { isDeepStrictEqual } from 'node:util';
import { createBridge } from '../src/bridge.ts';
import { CodexAgent } from '../src/codex.ts';
import { project, readProjectFile } from '../src/projects.ts';
import { proxyLive } from '../src/live-proxy.ts';
import { tailnetAddress, lanCertificate } from '../src/lan.ts';
import { declineOnly, listenerOutage } from './outage.ts';

// Send one byte of an incomplete response, then break just this TLS connection.
// A missing response is ambiguous even if a file has already been saved.
function disconnect(res) {
  res.writeHead(200, { 'Content-Length': '256', 'Content-Type': 'application/json', 'Connection': 'close' });
  res.write('{', () => res.destroy());
}

// Alter only the first two authenticated task reads after both TLS drops.
// The real job continues unchanged even if Codex finishes before the phone retries.
export function receiptGuard(projectId) {
  let id, sent = 0, malformed = 0, recovered = 0, failed = false;
  return {
    accept(job) {
      if (!job.id || id || job.projectId !== projectId) failed = true;
      id = job.id;
    },
    intercept(url,res) {
      const end = res.end.bind(res);
      res.end = payload => {
        res.end = end;
        const job = JSON.parse(payload);
        if (res.statusCode !== 200 || !id || job.id !== id || job.projectId !== projectId ||
            url !== '/v1/tasks/' + id || recovered || sent !== malformed) failed = true;
        if (failed) return end(payload);
        if (malformed < 2) {
          const step = sent++;
          const replacement = step === 0
            ? {id,projectId,status:'completed',progress:'Done'}
            : {id,projectId,status:'running',progress:'Working',answer:'Premature'};
          res.once('finish', () => malformed++);
          return end(JSON.stringify(replacement));
        }
        if (job.status === 'completed' && job.answer?.trim()) res.once('finish', () => recovered++);
        return end(payload);
      };
    },
    verify() {
      if (failed || malformed !== 2 || recovered !== 1) throw Error('Missing original recovery after invalid receipts.');
      return {malformed,recovered};
    },
  };
}

// The default phone check probes directly, then through the idle and resumed
// TaskDesk. Only count finished 401s for the same disposable credential.
export function revocationGuard(expected = 3) {
  let revoked, reads = 0, denied = 0, writes = 0;
  return {
    observe({method,url,headers}, res) {
      if (!revoked && !(method === 'DELETE' && url === '/v1/pair')) return;
      if (revoked && method !== 'GET') {
        writes++;
        return;
      }
      const credential = headers.authorization && hash('sha256',headers.authorization);
      if (!revoked) {
        res.once('finish', () => { if (res.statusCode === 200) revoked = credential; });
      } else {
        reads++;
        if (url === '/v1/projects' && credential === revoked) {
          res.once('finish', () => { if (res.statusCode === 401) denied++; });
        }
      }
    },
    verify() {
      if (reads !== expected || denied !== expected || writes !== 0) throw Error('Unexpected access after revocation.');
      return {denied,writes};
    },
  };
}

// Allow only pairing, project-list probes and Live signaling. Reject even
// attempted task requests before the bridge can start work or save a file.
export function gatewayGuard(demo) {
  const welcome = readProjectFile(demo,'Welcome.md');
  const revocation = revocationGuard(1);
  let failed = false, revokes = 0;
  return {
    accept(req,res) {
      const {method,url} = req;
      const revoke = method === 'DELETE' && url === '/v1/pair';
      if (revoke) revokes++;
      const allowed = revoke || (method === 'GET' && url === '/v1/projects') ||
        (method === 'POST' && (url === '/v1/pair' || url === '/live/v1/session'));
      if (!allowed) failed = true;
      revocation.observe(req,res);
      return allowed;
    },
    verify() {
      if (failed || revokes !== 1 || readdirSync(demo.root).length !== 1 ||
          readProjectFile(demo,'Welcome.md') !== welcome) throw Error('Unexpected gateway request or Demo contents.');
      revocation.verify();
    },
  };
}

// Only the controlling process can advance this check past a verified app exit.
// A poll that started before that boundary cannot count as recovery.
export function restartGuard(demo) {
  const welcome = readProjectFile(demo, 'Welcome.md');
  const unchanged = () => readdirSync(demo.root).length === 1 && readProjectFile(demo, 'Welcome.md') === welcome;
  let task, proposal, resumed = false, recovered = false, declined = false, revoked = false, confirmed = false;
  let failed = false;
  function requireStep(condition) {
    if (!condition) {
      failed = true;
      throw Error('Unexpected restart check sequence or Demo contents.');
    }
  }
  return {
    resume() {
      requireStep(!failed && !resumed && proposal && unchanged());
      resumed = true;
    },
    verify() {
      requireStep(!failed && confirmed && unchanged());
    },
    async handle(bridge, req, res) {
      const {method, url} = req;
      const submit = method === 'POST' && url === '/v1/tasks';
      const read = method === 'GET' && url.startsWith('/v1/tasks/');
      const review = method === 'POST' && !submit && url !== '/v1/pair';
      const revoke = method === 'DELETE' && url === '/v1/pair';
      const confirm = revoked && method === 'GET' && url === '/v1/projects';
      if (!(submit || read || review || revoke || confirm)) return bridge.handle(req, res);
      const afterExit = resumed;
      const end = res.end.bind(res);
      try {
        if (review) {
          // Never let an approval reach the file writer, even on a broken client.
          requireStep(recovered && !declined && url === '/v1/tasks/' + task + '/review' && unchanged());
          req = await declineOnly(req,proposal.id);
        }
        res.end = payload => {
          res.end = end;
          const job = JSON.parse(payload);
          requireStep(res.statusCode === (confirm ? 401 : 200));
          if (submit) {
            requireStep(!task && job.id && job.projectId === demo.id);
            task = job.id;
            disconnect(res);
            return res;
          }
          if (confirm) confirmed = true;
          if (revoke) {
            requireStep(declined && job.ok);
            revoked = true;
          }
          if (read || review) {
            requireStep(job.id === task && job.projectId === demo.id);
            if (review || declined) {
              requireStep(job.status === 'cancelled' && job.progress === 'Draft declined' && !job.approval && !job.answer);
              declined = true;
            } else if (job.status === 'review') {
              if (!proposal && !afterExit) proposal = job.approval;
              requireStep(proposal?.id && proposal.content && proposal.destination === 'Demo/CodexDisplay-' + task + '.md'
                && isDeepStrictEqual(proposal, job.approval));
              if (afterExit) recovered = true;
            } else {
              requireStep(!proposal && ['queued','running'].includes(job.status));
            }
          }
          return end(payload);
        };
        await bridge.handle(req,res);
      } catch {
        failed = true;
        req.resume();
        res.statusCode = 409;
        end('{"error":"Restart check failed."}');
      }
    },
  };
}

export async function startTestBridge({directory, codeFile, port, brokerPort, gatewayOnly = false, phoneMode, cameraSwitch = false}) {
  if (gatewayOnly && [port,brokerPort].some(p => !Number.isInteger(p) || p < 1024 || p > 65535 || p === 8787 || p === 8791)) {
    throw Error('Isolated Live requires temporary listener and broker ports.');
  }
  if (phoneMode && brokerPort) throw Error('The physical test never enables Live.');
  if (cameraSwitch && (phoneMode || brokerPort)) throw Error('Camera switching requires a dedicated listener.');
  const draft = !cameraSwitch && !brokerPort && phoneMode !== 'ask' && phoneMode !== 'outage';
  const images = new Set();
  let firstPrompt;
  const reviewOutage = phoneMode === 'review-outage';
  const ip = tailnetAddress();
  const tls = lanCertificate(ip, 'tailnet');
  const agent = gatewayOnly ? undefined : new CodexAgent();
  const calls = {submits:0, turns:0, reviews:0, revokes:0, reads:0, wrongInput:false, lost:false, unavailable:false};
  let outcome;
  const demo = project('project-1', directory);
  const gateway = gatewayOnly ? gatewayGuard(demo) : undefined;
  const restart = phoneMode === 'restart' ? restartGuard(demo) : undefined;
  const revocation = phoneMode === 'ask' ? revocationGuard() : undefined;
  const receipts = phoneMode === 'ask' ? receiptGuard(demo.id) : undefined;
  const bridge = createBridge({
    projects:[demo],
    pairingConsumed: () => unlinkSync(codeFile),
    agent: {
      close: () => agent?.close(),
      run: async (selected, request, progress, signal) => {
        calls.turns++;
        if (!agent || selected.id !== 'project-1' || !request.text.trim() || !request.imageBase64 ||
            request.mode !== (draft ? 'draft' : 'ask')) {
          calls.wrongInput = true;
          throw Error('Unexpected project or task');
        }
        if (cameraSwitch) {
          // A changing prompt could leak the expected answer. The second
          // phone card has its own visible marker to rule out a replay.
          firstPrompt ??= request.text;
          if (request.text !== firstPrompt || images.has(request.imageBase64) || images.size >= 3) {
            calls.wrongInput = true;
            throw Error('Expected a new frame and the same question each time.');
          }
          images.add(request.imageBase64);
        }
        return agent.run(selected, request, progress, signal);
      },
    },
  });
  const server = createServer({key:tls.key, cert:tls.cert, minVersion:'TLSv1.2', requestTimeout:25000},
    async (req,res) => {
      if (gateway && !gateway.accept(req,res)) {
        req.resume();
        return res.writeHead(409).end();
      }
      revocation?.observe(req,res);
      if (req.url === '/live/v1/session') {
        // Keep the production proxy policy. Only this fixture can substitute
        // the ephemeral loopback broker that uses the local WebRTC peer.
        return proxyLive(req, res, brokerPort ? (url, options) => {
          if (url !== 'http://127.0.0.1:8791/v1/session') throw Error('Unexpected gateway route');
          return fetch('http://127.0.0.1:' + brokerPort + '/v1/session', options);
        } : null);
      }
      const post = req.method === 'POST';
      const submit = post && req.url === '/v1/tasks';
      const review = post && /^\/v1\/tasks\/[a-f0-9-]+\/review$/.test(req.url);
      if (submit) calls.submits++;
      if (review) calls.reviews++;
      if (req.method === 'DELETE' && req.url === '/v1/pair') calls.revokes++;
      if (req.method === 'GET' && req.url.startsWith('/v1/tasks/')) calls.reads++;
      if (restart) return restart.handle(bridge, req, res);
      if (outage) return outage.handle(bridge, req, res);
      if (phoneMode === 'ask') {
        // Lose the acknowledgement after the Mac accepts the image. The
        // first reconnect also fails. Both interruptions are real TLS drops
        // on the isolated listener. The paired app service stays online.
        if (submit) {
          res.end = payload => {
            const job = JSON.parse(payload);
            receipts.accept(job);
            calls.lost = !!job.id;
            disconnect(res);
            return res;
          };
        } else if (calls.lost && !calls.unavailable && req.url === '/v1/projects') {
          calls.unavailable = true;
          return disconnect(res);
        } else if (calls.unavailable && req.method === 'GET' && req.url.startsWith('/v1/tasks/')) {
          receipts.intercept(req.url,res);
        } else if (post && calls.lost) {
          calls.wrongInput = true;
        }
      } else if (draft) {
        if (review && calls.reviews === 1) {
          // First approval cannot reach the handler. Verify no draft exists.
          req.resume();
          if (readdirSync(directory).length !== 1) calls.wrongInput = true;
          return disconnect(res);
        }
        if (submit || review) {
          // Lose the task acknowledgment and, later, the acknowledgment of
          // the explicitly repeated approval after the verified write.
          res.end = payload => {
            const job = JSON.parse(payload);
            if (review) {
              calls.lost = job.status === 'completed';
              if (calls.lost) outcome = job.answer;
            }
            disconnect(res);
            return res;
          };
        } else if (calls.lost && !calls.unavailable && req.url === '/v1/projects') {
          calls.unavailable = true;
          return disconnect(res);
        }
      }
      await bridge.handle(req,res);
    });
  const outage = phoneMode === 'outage' || reviewOutage
    ? listenerOutage(server,demo,{mode:reviewOutage ? 'draft' : 'ask'}) : undefined;
  function close() {
    outage?.cancel();
    server.close();
    server.closeAllConnections();
    bridge.close();
  }
  try {
    writeFileSync(codeFile, bridge.pairCode(), {flag:'wx', mode:0o600});
    server.listen(port, ip);
    await once(server,'listening');
  } catch {
    close();
    throw Error('Could not start the isolated Tailscale listener.');
  }
  return {
    address:'https://' + ip + ':' + port + '#' + tls.fingerprint,
    close,
    resume:restart?.resume,
    get outageMs() { return outage?.outageMs; },
    verify() {
      if (gateway) {
        if (calls.turns || calls.submits || calls.reads || calls.reviews) throw Error('Unexpected task during Live.');
        return gateway.verify();
      }
      const expected = cameraSwitch ? 3 : 1;
      if (calls.turns !== expected || calls.submits !== expected || calls.wrongInput || calls.revokes !== 1 ||
          (cameraSwitch && images.size !== expected) || calls.reads < expected ||
          calls.reviews !== (restart || reviewOutage ? 1 : draft ? 2 : 0)) {
        throw Error('Unexpected test request counts or input type.');
      }
      if (restart) return restart.verify();
      if (outage) return outage.verify();
      if (phoneMode && (!calls.lost || !calls.unavailable)) throw Error('Missing iPhone transport interruptions.');
      if (revocation) {
        const {denied,writes} = revocation.verify();
        const {malformed,recovered} = receipts.verify();
        console.log('CVReceipts malformed=' + malformed + ' recovered=' + recovered);
        console.log('CVRevoked denied=' + denied + ' writes=' + writes);
      }
      if (draft) {
        const files = readdirSync(directory).filter(name => /^CodexDisplay-.*\.md$/.test(name));
        if (!calls.lost || !calls.unavailable || files.length !== 1 || !outcome?.endsWith(
          '\n\n' + readFileSync(join(directory,files[0]),'utf8'))) {
          throw Error('The lost approval response did not match a single verified draft.');
        }
      }
    },
  };
}
