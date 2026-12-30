// Opt in with "npm run test:ios -- --live-gateway" from server/.
// The real gateway talks to the real broker. Only the OpenAI request is
// intercepted and answered by a second iOS peer via a one-use loopback relay.
import { createServer } from 'node:http';
import { randomBytes } from 'node:crypto';
import { once } from 'node:events';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { makeBroker } from './broker.mjs';
import { localToken } from './local.mjs';

export async function startGatewayTest(directory, port = 8791) {
  const apiKey = randomBytes(32).toString('hex');
  const token = localToken(directory);
  const relayToken = randomBytes(32).toString('hex');
  const offer = Promise.withResolvers();
  const answer = Promise.withResolvers();
  let calls = 0, delivered = false, answered = false;
  const broker = makeBroker({
    apiKey, token, directory, dailyLimit: 1,
    request: async (url, options) => {
      const { session, transport } = JSON.parse(options.body);
      if (++calls !== 1 || url !== 'https://api.openai.com/v1/live/sessions' ||
          options.method !== 'POST' || options.headers.Authorization !== 'Bearer ' + apiKey ||
          session.model !== 'gpt-live-1.2' || session.delegation.type !== 'client' ||
          session.store !== false || transport.type !== 'webrtc' ||
          !transport.sdp.includes('a=candidate:') || !transport.sdp.includes('a=sendonly')) {
        throw Error('Unexpected upstream contract');
      }
      offer.resolve(transport.sdp);
      const sdp = await answer.promise;
      if (!sdp) throw Error('No answer from simulated provider');
      return Response.json({session:{id:'offline'}, transport:{type:'webrtc', sdp}}, {status:201});
    },
  });

  // Keep both SDP descriptions in memory. No other headers or server-side
  // credentials cross this test-only channel to the simulator.
  const relay = createServer(async (req, res) => {
    res.setHeader('Cache-Control','no-store');
    if (req.headers.authorization !== 'Bearer ' + relayToken || req.headers.origin) {
      return res.writeHead(401).end();
    }
    try {
      if (req.method === 'GET' && req.url === '/offer' && !delivered) {
        delivered = true;
        const sdp = await offer.promise;
        return res.writeHead(200, {'Content-Type':'application/sdp'}).end(sdp);
      }
      if (req.method === 'POST' && req.url === '/answer' && delivered && !answered &&
          Number(req.headers['content-length']) <= 131072) {
        const chunks = [];
        for await (const chunk of req) chunks.push(chunk);
        const sdp = Buffer.concat(chunks).toString('utf8');
        if (!sdp.startsWith('v=0') || !sdp.includes('a=candidate:')) throw Error();
        answered = true;
        answer.resolve(sdp);
        return res.writeHead(204).end();
      }
    } catch { /* Never log signaling. */ }
    res.writeHead(400).end();
  });
  function close() {
    offer.resolve('');
    answer.resolve('');
    for (const server of [relay,broker]) {
      server.close();
      server.closeAllConnections();
    }
  }
  try {
    broker.listen(port, '127.0.0.1');
    await once(broker, 'listening');
    relay.listen(0, '127.0.0.1');
    await once(relay, 'listening');
  } catch {
    close();
    throw Error(port ? 'Port 8791 must be available for this test.' : 'Cannot start the test broker on loopback.');
  }
  return {
    brokerPort: broker.address().port,
    fixture: { token, relayToken, relayPort: relay.address().port },
    close,
    verify() {
      const counter = JSON.parse(readFileSync(join(directory,'daily.json'),'utf8'));
      if (counter.count !== 1 || calls !== 1 || !delivered || !answered) {
        throw Error('Expected exactly one completed offline authorization.');
      }
    },
  };
}
