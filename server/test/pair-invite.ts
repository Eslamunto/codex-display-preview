import { once } from 'node:events';
import { readdirSync } from 'node:fs';
import type { IncomingMessage, ServerResponse } from 'node:http';
import { createServer } from 'node:https';
import { createBridge } from '../src/bridge.ts';
import { pairingInvitation } from '../src/invite.ts';
import { lanCertificate, tailnetAddress } from '../src/lan.ts';
import { project, readProjectFile } from '../src/projects.ts';

// Both codes must be available before XCUITest launches. Use separate bridge
// sessions behind one pinned listener so the first code really expires instead
// of being invalidated by requesting a replacement. Never start a Codex agent.
export function inviteFlow(directory: string) {
  const demo = project('project-1',directory,'Demo');
  const welcome = readProjectFile(demo,'Welcome.md');
  const agent = { async run(): Promise<string> { throw Error('No task allowed.'); }, close() {} };
  let offset = 0;
  const expired = createBridge({projects:[demo], agent, now:() => Date.now() + offset});
  const fresh = createBridge({projects:[demo], agent});
  const expiredCode = expired.pairCode();
  offset = 300001;
  let code = fresh.pairCode();
  while (code === expiredCode) code = fresh.pairCode();
  let pairs = 0, projects = 0, revoked = false, failed = false, pending = 0;

  async function handle(req: IncomingMessage, res: ServerResponse) {
    const pair = req.method === 'POST' && req.url === '/v1/pair' && pairs < 2;
    const list = req.method === 'GET' && req.url === '/v1/projects' && pairs === 2;
    const revoke = req.method === 'DELETE' && req.url === '/v1/pair' && projects > 0;
    if (revoked || !(pair || list || revoke)) {
      failed = true;
      req.resume();
      res.writeHead(409).end();
      return;
    }

    // A 401 alone does not prove that the app submitted the expired code.
    // Inspect only these two small JSON requests and never log their contents.
    const stale = pair && pairs === 0;
    let body = '';
    if (pair) req.on('data', chunk => {
      if (body.length + chunk.length > 512) failed = true;
      else body += chunk;
    });
    pending++;
    try {
      await (stale ? expired : fresh).handle(req,res);
      if (res.statusCode !== (stale ? 401 : 200)) failed = true;
      if (pair) {
        if (JSON.parse(body).code !== (stale ? expiredCode : code)) failed = true;
        pairs++;
      } else if (list) projects++;
      else revoked = true;
    } catch {
      failed = true;
      if (!res.writableEnded) res.destroy();
    } finally {
      pending--;
    }
  }
  return {
    code, expiredCode, handle,
    stage: () => failed ? 'unexpected request' : revoked ? 'revoked' : projects ? 'listed' :
      pairs === 2 ? 'paired' : pairs === 1 ? 'expiry confirmed' : 'no pair request',
    close() { expired.close(); fresh.close(); },
    verify() {
      if (failed || pending || pairs !== 2 || !projects || !revoked || readdirSync(directory).length !== 1 ||
          readProjectFile(demo,'Welcome.md') !== welcome) throw Error('Incomplete invitation check.');
    },
  };
}

export async function startInviteBridge(directory: string, port: number) {
  const ip = tailnetAddress();
  const tls = lanCertificate(ip,'tailnet');
  const address = 'https://' + ip + ':' + port + '#' + tls.fingerprint;
  const invitation = pairingInvitation(address);
  if (!invitation) throw Error('Cannot prepare invitation.');
  const flow = inviteFlow(directory);
  const server = createServer({key:tls.key, cert:tls.cert, minVersion:'TLSv1.2', requestTimeout:25000}, flow.handle);
  function close() {
    server.close();
    server.closeAllConnections();
    flow.close();
  }
  try {
    server.listen(port,ip);
    await once(server,'listening');
  } catch {
    close();
    throw Error('Cannot start invitation listener.');
  }
  return {address, invitation, code:flow.code, expiredCode:flow.expiredCode, close, verify:flow.verify, stage:flow.stage};
}
