import { DurableObject } from 'cloudflare:workers';
import { checkConfiguration, exchangeOffer, maxOfferBytes, validOffer } from '../session.mjs';
import { reserve } from './limits.mjs';

// One global gate for this single-owner deployment. An RPC contains only a
// transient digest, never a device token, the provider key or raw SDP.
export class OfferLimits extends DurableObject {
  async allow(key) {
    const storage = this.ctx.storage;
    // Synchronous SQLite KV operations prevent interleaving before reservation.
    const next = reserve(storage.kv.get('starts'), key, Date.now(), Number(this.env.LIVE_DAILY_STARTS));
    if (!next) return false;
    storage.kv.put('starts', next);
    await storage.setAlarm(next.seen[0].expires);
    return true;
  }

  async alarm() {
    const storage = this.ctx.storage;
    const previous = storage.kv.get('starts');
    if (!previous) return;
    const now = Date.now();
    const seen = previous.seen.filter(item => item.expires > now);
    if (!seen.length) {
      storage.kv.delete('starts');
      return;
    }
    storage.kv.put('starts', { ...previous, seen });
    await storage.setAlarm(seen[0].expires);
  }
}

const bytes = new TextEncoder();
const digest = text => crypto.subtle.digest('SHA-256', bytes.encode(text));
const respond = (status, body) => Response.json(body, {
  status,
  headers: { 'Cache-Control': 'no-store', 'X-Content-Type-Options': 'nosniff' },
});
const fail = (status, error) => respond(status, { error });

async function readOffer(request) {
  const reader = request.body?.getReader();
  if (!reader) throw new SyntaxError();
  const chunks = [];
  let size = 0;
  while (true) {
    const { done, value } = await reader.read();
    if (done) break;
    size += value.byteLength;
    if (size > maxOfferBytes) {
      await reader.cancel();
      throw new RangeError();
    }
    chunks.push(value);
  }
  return JSON.parse(await new Blob(chunks).text());
}

// Reordering ICE candidates or changing whitespace on the same credentials
// does not make a captured offer a new call. The app uses one peer per call.
async function replayKey(sdp) {
  const identifiers = sdp.split(/\r?\n/)
    .filter(line => /^a=(fingerprint|ice-ufrag):/i.test(line))
    .map(line => line.trim().replace(/\s+/g, ' '));
  const hash = await digest([...new Set(identifiers)].sort().join('\n'));
  return Array.from(new Uint8Array(hash), byte => byte.toString(16).padStart(2, '0')).join('');
}

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (url.protocol !== 'https:') return fail(400, 'https_required');
    if (url.search) return fail(404, 'not_found');
    try {
      checkConfiguration(env.OPENAI_API_KEY, env.LIVE_DEVICE_TOKEN, Number(env.LIVE_DAILY_STARTS));
    } catch {
      return fail(503, 'configuration_required');
    }
    if (request.method === 'GET' && url.pathname === '/health') return respond(200, { status: 'ok' });
    if (request.method !== 'POST' || url.pathname !== '/v1/session') return fail(404, 'not_found');
    const headers = request.headers;
    if (headers.has('Origin') || headers.has('Sec-Fetch-Site') || !headers.has('Authorization')) {
      return fail(401, 'unauthorized');
    }
    const [given, expected] = await Promise.all([
      digest(headers.get('Authorization')), digest('Bearer ' + env.LIVE_DEVICE_TOKEN),
    ]);
    if (!crypto.subtle.timingSafeEqual(given, expected)) return fail(401, 'unauthorized');
    if (!/^application\/json(?:\s*;|$)/i.test(headers.get('Content-Type') ?? '')) {
      return fail(415, 'expected_json');
    }
    if (Number(headers.get('Content-Length')) > maxOfferBytes) return fail(413, 'offer_too_large');
    let offer;
    try {
      offer = await readOffer(request);
    } catch (error) {
      return error instanceof RangeError ? fail(413, 'offer_too_large') : fail(400, 'invalid_json');
    }
    if (offer?.check === 'authorization' && Object.keys(offer).length === 1) {
      return respond(200, { authorized: true });
    }
    if (!validOffer(offer?.sdp) || Object.keys(offer).length !== 1) return fail(400, 'invalid_offer');
    try {
      const gate = env.STARTS.getByName('owner');
      if (!await gate.allow(await replayKey(offer.sdp))) return fail(429, 'start_limit');
    } catch {
      return fail(503, 'quota_unavailable');
    }
    const { status, body } = await exchangeOffer(offer.sdp, env.OPENAI_API_KEY, fetch, 'manual');
    return respond(status, body);
  },
};
