import { createServer } from 'node:http';
import { timingSafeEqual, createHash, randomUUID } from 'node:crypto';
import { lstatSync, mkdirSync, readFileSync, renameSync, writeFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';

import { checkConfiguration, exchangeOffer, maxOfferBytes, validOffer } from './session.mjs';

function respond(response, status, body) {
  response.writeHead(status, {
    'Content-Type': 'application/json',
    'Cache-Control': 'no-store',
    'X-Content-Type-Options': 'nosniff',
  });
  response.end(JSON.stringify(body));
}

const digest = value => createHash('sha256').update(value).digest();
const cooldown = 5_000;

// Keep existing device credentials and daily limits together across upgrades.
export function liveDirectory(env = process.env, home = homedir()) {
  if (env.LIVE_STATE_DIR) return env.LIVE_STATE_DIR;
  const previous = join(home,'.codex-vision','live');
  return lstatSync(previous,{throwIfNoEntry:false}) ? previous : join(home,'.codex-display','live');
}

// Legacy counters have no deadline. Validate any saved deadline against the
// day of the reservation, including a cooldown that crosses UTC midnight.
function validCounter(state) {
  const start = Date.parse(state?.day);
  if (!Number.isFinite(start) || new Date(start).toISOString().slice(0, 10) !== state.day ||
      !Number.isSafeInteger(state.count) || state.count < 0) return false;
  if (state.nextAllowedAt === undefined) return true;
  const reserved = state.nextAllowedAt - cooldown;
  return Number.isSafeInteger(state.nextAllowedAt) && state.count > 0 &&
    reserved >= start && reserved < start + 86_400_000;
}

// One broker per state directory. Only the day, count and next start time
// survive a restart. Offer digests stay in memory.
function offerGate(directory, dailyLimit, clock) {
  mkdirSync(directory, { mode: 0o700, recursive: true });
  const path = join(directory, 'daily.json');
  let state;
  try {
    state = JSON.parse(readFileSync(path, 'utf8'));
    if (!validCounter(state)) throw new Error('Invalid daily counter.');
  } catch (error) {
    if (error.code !== 'ENOENT') throw error;
  }
  const seen = new Set();
  return sdp => {
    const now = clock();
    const day = new Date(now).toISOString().slice(0, 10);
    // Check before rolling the counter forward. A backwards clock must not
    // create an extra day's allowance or shorten the waiting period.
    if (state && (day < state.day || now < (state.nextAllowedAt ?? 0))) return false;
    const sameDay = state?.day === day;
    const count = sameDay ? state.count : 0;
    const id = digest(sdp).toString('hex');
    if ((sameDay && seen.has(id)) || count >= dailyLimit) return false;
    const draft = { day, count: count + 1, nextAllowedAt: now + cooldown };
    const tmp = join(directory, randomUUID());
    writeFileSync(tmp, JSON.stringify(draft), { mode: 0o600, flag: 'wx' });
    renameSync(tmp, path);
    if (!sameDay) seen.clear();
    seen.add(id);
    state = draft;
    return true;
  };
}

export function makeBroker({
  apiKey, token, directory, dailyLimit = 12, request = fetch, clock = Date.now,
}) {
  checkConfiguration(apiKey, token, dailyLimit);
  const reserve = offerGate(directory, dailyLimit, clock);
  const expected = digest('Bearer ' + token);
  const broker = createServer({ requestTimeout: 20_000, headersTimeout: 5_000 }, async (req, res) => {
    const fail = (status, error) => respond(res, status, { error });
    if (req.method === 'GET' && req.url === '/health') return respond(res, 200, { status: 'ok' });
    if (req.method !== 'POST' || req.url !== '/v1/session') return fail(404, 'not_found');
    if ('origin' in req.headers || 'sec-fetch-site' in req.headers || !timingSafeEqual(expected, digest(req.headers.authorization ?? ''))) {
      return fail(401, 'unauthorized');
    }
    if (!/^application\/json(?:\s*;|$)/i.test(req.headers['content-type'] ?? '')) {
      return fail(415, 'expected_json');
    }
    const size = Number(req.headers['content-length']);
    if (!Number.isInteger(size) || size < 1) return fail(411, 'length_required');
    if (size > maxOfferBytes) return fail(413, 'offer_too_large');
    let offer;
    try {
      const parts = [];
      for await (const chunk of req) parts.push(chunk);
      offer = JSON.parse(Buffer.concat(parts).toString('utf8'));
    } catch {
      return fail(400, 'invalid_json');
    }
    if (offer?.check === 'authorization' && Object.keys(offer).length === 1) {
      return respond(res, 200, { authorized: true });
    }
    if (!validOffer(offer?.sdp) || Object.keys(offer).length !== 1) return fail(400, 'invalid_offer');
    try {
      if (!reserve(offer.sdp)) return fail(429, 'start_limit');
    } catch {
      return fail(503, 'quota_unavailable');
    }

    const { status, body } = await exchangeOffer(offer.sdp, apiKey, request);
    return respond(res, status, body);
  });
  broker.maxHeadersCount = 32;
  broker.maxRequestsPerSocket = 30;
  return broker;
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const broker = makeBroker({
    apiKey: process.env.OPENAI_API_KEY,
    token: process.env.LIVE_DEVICE_TOKEN,
    directory: liveDirectory(),
    dailyLimit: Number(process.env.LIVE_DAILY_STARTS || '12'),
  });
  broker.listen(Number(process.env.LIVE_PORT || '8791'), '127.0.0.1', () => {
    console.log('Live authorization listening on loopback port ' + broker.address().port);
  });
}
