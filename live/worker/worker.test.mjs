import assert from 'node:assert/strict';
import { randomBytes } from 'node:crypto';
import { mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { test } from 'node:test';
import { setTimeout as delay } from 'node:timers/promises';
import { Miniflare, Response } from 'miniflare';
import { reserve } from './limits.mjs';

const config = JSON.parse(readFileSync(new URL('wrangler.jsonc', import.meta.url), 'utf8'));
const endpoint = 'https://display.invalid/v1/session';
const token = randomBytes(32).toString('hex');
const key = randomBytes(32).toString('hex');
const offer = (suffix = '1') => [
  'v=0', 'm=audio 9 UDP/TLS/RTP/SAVPF 111', 'm=video 9 UDP/TLS/RTP/SAVPF 98',
  'a=rtpmap:98 H264/90000', 'm=application 9 UDP/DTLS/SCTP webrtc-datachannel',
  'a=fingerprint:sha-256 synthetic', 'a=ice-ufrag:sample' + suffix, '',
].join('\r\n');

function start({ path, limit = '12', credential = token, status = 201, omitGate = false } = {}) {
  const calls = [];
  const worker = config.name;
  const modulesRoot = resolve(import.meta.dirname, '..');
  const modules = Object.fromEntries(['worker/worker.mjs', 'worker/limits.mjs', 'session.mjs'].map(name =>
    [name, { type: 'esm', contents: readFileSync(join(modulesRoot, name), 'utf8') }]));
  const env = {
    OPENAI_API_KEY: { type: 'text', value: key },
    LIVE_DEVICE_TOKEN: { type: 'text', value: credential },
    LIVE_DAILY_STARTS: { type: 'text', value: limit },
  };
  if (!omitGate) env.STARTS = { type: 'durable-object', worker, exportName: 'OfferLimits' };
  const app = new Miniflare({
    cf: false, enableDevRegistry: false, logRequests: false, telemetry: {enabled: false},
    resourcePersistencePath: path,
    workers: [{
      config: {
        name: worker, compatibilityDate: config.compatibility_date,
        manifest: { mainModule: 'worker/worker.mjs', modulesRoot, modules },
        env, exports: { OfferLimits: { type: 'durable-object', storage: 'sqlite' } },
      },
      dev: {
        rootPath: import.meta.dirname, unsafeRegisterWorker: false,
        outboundService: {
          type: 'fetcher',
          handler: async request => {
            calls.push({ url: request.url, auth: request.headers.get('Authorization'), body: await request.json() });
            return Response.json({
              session: { id: 'simulated' }, transport: { type: 'webrtc', sdp: 'v=0 synthetic-answer' },
              debug: key,
            }, { status });
          },
        },
      },
    }],
  });
  const post = (body = { sdp: offer() }, headers = {}, url = endpoint) =>
    app.dispatchFetch(url, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', Authorization: 'Bearer ' + token, ...headers },
      body: JSON.stringify(body),
    });
  return { app, post, calls };
}

test('deployment has no default public route or embedded credentials', () => {
  assert.equal(config.workers_dev, false);
  assert.equal(config.preview_urls, false);
  assert.equal(config.observability.enabled, false);
  assert.equal(config.routes, undefined);
  assert.deepEqual(config.secrets.required.sort(), ['LIVE_DEVICE_TOKEN', 'OPENAI_API_KEY']);
  assert.deepEqual(config.vars, { LIVE_DAILY_STARTS: '12' });
  assert.deepEqual(config.migrations[0].new_sqlite_classes, ['OfferLimits']);
});

test('replay protection spans UTC midnight and expires after 24 hours', () => {
  const time = Date.parse('2026-12-01T23:59:50Z');
  const first = reserve(null, 'a', time, 1);
  assert.equal(reserve(first, 'b', time + 6_000, 1), null);
  assert.equal(reserve(first, 'a', time + 15_000, 1), null);
  assert.equal(reserve(first, 'b', time + 15_000, 1).count, 1);
  assert.equal(reserve(first, 'a', time + 86_400_000, 1).seen.length, 1);
});

test('HTTPS and native device credentials required before any upstream call', async t => {
  const { app, post, calls } = start();
  t.after(() => app.dispose());
  assert.equal((await app.dispatchFetch('https://display.invalid/health')).status, 200);
  assert.equal((await app.dispatchFetch('http://display.invalid/health')).status, 400);
  assert.equal((await post(undefined, {}, endpoint+'?key=x')).status, 404);
  assert.equal((await post(undefined, { Authorization: 'Bearer invalid' })).status, 401);
  assert.equal((await post(undefined, { Origin: 'https://example.org' })).status, 401);
  assert.equal((await post(undefined, { 'Sec-Fetch-Site': 'same-origin' })).status, 401);
  assert.equal((await post(undefined, { 'Content-Type': 'text/plain' })).status, 415);
  assert.equal((await post({ sdp: 'z'.repeat(65537) })).status, 413);
  assert.equal((await post({ sdp: offer(), session: { store: true } })).status, 400);
  assert.equal((await post({ sdp: 'not an offer' })).status, 400);
  assert.equal(calls.length, 0);
});

test('device authorization checks require valid credentials and bypass quota and upstream services', async t => {
  const { app, post, calls } = start({ omitGate: true });
  t.after(() => app.dispose());
  const check = { check: 'authorization' };
  assert.equal((await post(check, { Authorization: 'Bearer wrong' })).status, 401);
  assert.equal((await post(check, { Origin: 'https://example.invalid' })).status, 401);
  assert.equal((await post(check, { 'Content-Type': 'text/plain' })).status, 415);
  for (const body of [{ ...check, sdp: offer() }, { ...check, extra: true }, { check: 'other' }, [check], null]) {
    assert.equal((await post(body)).status, 400);
  }
  const response = await post(check);
  assert.equal(response.status, 200);
  assert.equal(response.headers.get('cache-control'), 'no-store');
  assert.deepEqual(await response.json(), { authorized: true });
  assert.equal((await post()).status, 503);
  assert.equal(calls.length, 0);
});

test('one authorization in a burst, client delegation only, no response data leakage', async t => {
  const { app, post, calls } = start();
  t.after(() => app.dispose());
  const responses = await Promise.all([post(), post(), post({ sdp: offer('other') })]);
  assert.deepEqual(responses.map(r => r.status).sort(), [201,429,429]);
  const ok = responses.find(r => r.status === 201);
  assert.equal(ok.headers.get('cache-control'), 'no-store');
  assert.deepEqual(await ok.json(), { sdp: 'v=0 synthetic-answer' });
  assert.equal(calls.length, 1);
  assert.equal(calls[0].url, 'https://api.openai.com/v1/live/sessions');
  assert.equal(calls[0].auth, 'Bearer ' + key);
  assert.equal(calls[0].body.session.model, 'gpt-live-1.2');
  assert.equal(calls[0].body.session.store, false);
  assert.deepEqual(calls[0].body.session.delegation, { type: 'client' });
  assert.equal(calls[0].body.transport.type, 'webrtc');
});

test('credential rotation and cold starts retain quota and replay state in SQLite', async t => {
  const path = mkdtempSync(join(tmpdir(), 'display-worker-'));
  t.after(() => rmSync(path, { recursive: true, force: true }));
  let instance = start({ path, limit: '2' });
  try {
    const first = await instance.post();
    assert.equal(first.status, 201);
  } finally { await instance.app.dispose(); }
  await delay(5100);
  instance = start({ path, limit: '2', credential: randomBytes(32).toString('hex') });
  try {
    assert.equal((await instance.post()).status, 401);
    assert.equal(instance.calls.length, 0);
  } finally { await instance.app.dispose(); }
  instance = start({ path, limit: '2' });
  try {
    assert.equal((await instance.post({ sdp: offer() + 'a=candidate:changed\r\n' })).status, 429);
    assert.equal((await instance.post({ sdp: offer('new') })).status, 201);
    assert.equal(instance.calls.length, 1);
  } finally { await instance.app.dispose(); }
  await delay(5100);
  instance = start({ path, limit: '2' });
  try {
    assert.equal((await instance.post({ sdp: offer('third') })).status, 429);
    assert.equal(instance.calls.length, 0);
  } finally { await instance.app.dispose(); }
});

test('configuration and quota errors fail closed, provider errors are redacted', async () => {
  for (const [params, reason] of [
    [{ credential: '' }, 'configuration_required'],
    [{ omitGate: true }, 'quota_unavailable'],
    [{ status: 403 }, 'live_access'],
  ]) {
    const { app, calls, post } = start(params);
    try {
      const response = await post();
      assert.equal(response.status, 503);
      assert.deepEqual(await response.json(), { error: reason });
      assert.equal(calls.length, params.status ? 1 : 0);
    } finally { await app.dispose(); }
  }
});
