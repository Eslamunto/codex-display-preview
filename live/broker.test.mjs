import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { makeBroker } from './broker.mjs';

const token = 'dummy-test-only-'.repeat(3);
const apiKey = 'fixture-private-key';
const sdp = [
  'v=0', 'm=audio 9 UDP/TLS/RTP/SAVPF 111', 'm=video 9 UDP/TLS/RTP/SAVPF 98',
  'a=rtpmap:98 H264/90000', 'm=application 9 UDP/DTLS/SCTP webrtc-datachannel',
  'a=fingerprint:sha-256 synthetic', 'a=ice-ufrag:synthetic', '',
].join('\r\n');

async function setup(t, options = {}) {
  const directory = options.directory ?? mkdtempSync(join(tmpdir(), 'cv-live-broker-'));
  if (!options.directory) t.after(() => rmSync(directory, { recursive: true, force: true }));
  const calls = [];
  let now = Date.parse('2026-12-01T13:12:00Z');
  const server = makeBroker({
    directory, apiKey, token, clock: () => now,
    request: async (url, init) => {
      calls.push({ url, ...init });
      return Response.json({
        session: { id: 'id-never-logged' },
        transport: { type: 'webrtc', sdp: 'v=0 answer' },
        secret: 'never-forward',
      }, {status: 201});
    },
    ...options,
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  const close = () => server.listening && server.close();
  t.after(close);
  const url = 'http://127.0.0.1:' + server.address().port;
  const post = (body = { sdp }, headers = {}) => fetch(url + '/v1/session', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', Authorization: 'Bearer ' + token, ...headers },
    body: JSON.stringify(body),
  });
  return { post, calls, url, directory, close, advance: ms => { now += ms; } };
}

test('no broker opens with absent, weak or reused credentials or unlimited starts', () => {
  for (const bad of [undefined, '', 'password', token]) {
    assert.throws(() => makeBroker({ token: bad, apiKey: token }), /LIVE_DEVICE_TOKEN/);
  }
  assert.throws(() => makeBroker({ token, apiKey, dailyLimit: 0 }), /LIVE_DAILY_STARTS/);
});

test('only an authenticated, bounded, native WebRTC offer can start a session', async t => {
  const { post, calls, url } = await setup(t);
  assert.deepEqual(await (await fetch(url + '/health')).json(), { status: 'ok' });
  assert.equal((await fetch(url + '/v1/session')).status, 404);
  assert.equal((await post(undefined, { Authorization: 'Bearer wrong' })).status, 401);
  assert.equal((await post(undefined, { Origin: 'https://example.org' })).status, 401);
  assert.equal((await post(undefined, { 'Content-Type': 'text/plain' })).status, 415);
  assert.equal((await post({ sdp: 'x'.repeat(66000) })).status, 413);
  assert.equal((await post({ sdp: 'not sdp' })).status, 400);
  assert.equal((await post({ sdp, session: { store: true } })).status, 400);
  assert.equal(calls.length, 0);
});

test('device authorization checks validate the request without starting a session or changing quota', async t => {
  const { post, calls, directory } = await setup(t, { dailyLimit: 1 });
  const check = { check: 'authorization' };
  assert.equal((await post(check, { Authorization: 'Bearer wrong' })).status, 401);
  assert.equal((await post(check, { Origin: 'https://example.invalid' })).status, 401);
  assert.equal((await post(check, { 'Content-Type': 'text/plain' })).status, 415);
  for (const body of [{ ...check, sdp }, { ...check, extra: true }, { check: 'other' }, [check], null]) {
    assert.equal((await post(body)).status, 400);
  }
  const response = await post(check);
  assert.equal(response.status, 200);
  assert.equal(response.headers.get('cache-control'), 'no-store');
  assert.deepEqual(await response.json(), { authorized: true });
  assert.deepEqual(readdirSync(directory), []);
  assert.equal(calls.length, 0);
  assert.equal((await post()).status, 201);
  const counter = join(directory, 'daily.json');
  const used = readFileSync(counter, 'utf8');
  assert.equal((await post(check)).status, 200);
  assert.equal(readFileSync(counter, 'utf8'), used);
  assert.equal(calls.length, 1);
});

test('device gets an SDP answer without a reusable OpenAI credential or storage', async t => {
  const { post, calls, directory } = await setup(t);
  const response = await post();
  assert.equal(response.status, 201);
  assert.equal(response.headers.get('cache-control'), 'no-store');
  assert.deepEqual(await response.json(), { sdp: 'v=0 answer' });
  assert.equal(calls.length, 1);
  const call = calls[0];
  assert.equal(call.url, 'https://api.openai.com/v1/live/sessions');
  assert.equal(call.headers.Authorization, 'Bearer ' + apiKey);
  assert.equal(call.redirect, 'error');
  const { session, transport } = JSON.parse(call.body);
  assert.equal(session.model, 'gpt-live-1.2');
  assert.equal(session.store, false);
  assert.equal(session.delegation.type, 'client');
  for (const heading of ['Backchannel policy', 'Interruption policy', 'Delegation policy']) {
    assert.ok(session.instructions.includes(heading));
  }
  assert.deepEqual(transport, { type: 'webrtc', sdp });
  assert.deepEqual(JSON.parse(readFileSync(join(directory, 'daily.json'), 'utf8')), {
    day: '2026-12-01', count: 1, nextAllowedAt: Date.parse('2026-12-01T13:12:05Z'),
  });
});

test('no double-start on replay or bursts, even with concurrent requests', async t => {
  const { post, calls, advance } = await setup(t);
  const responses = await Promise.all([post(), post(), post({ sdp: sdp + '2' })]);
  assert.deepEqual(responses.map(r => r.status).sort(), [201,429,429]);
  advance(6000);
  assert.equal((await post({ sdp: JSON.parse(calls[0].body).transport.sdp })).status, 429);
  assert.equal(calls.length, 1);
});

test('daily count persists across restarts, then resets at UTC midnight', async t => {
  const { post, directory, close } = await setup(t, {dailyLimit: 1});
  assert.equal((await post()).status, 201);
  close();
  const restart = await setup(t, {directory, dailyLimit: 1});
  restart.advance(5000);
  assert.equal((await restart.post()).status, 429);
  restart.advance(86400000);
  assert.equal((await restart.post()).status, 201);
});

test('a restart preserves the five-second cooldown without consuming another start', async t => {
  const first = await setup(t, {dailyLimit: 2});
  assert.equal((await first.post()).status, 201);
  first.close();
  const restart = await setup(t, {directory: first.directory, dailyLimit: 2});
  const next = {sdp: sdp + '2'};
  restart.advance(4999);
  assert.equal((await restart.post(next)).status, 429);
  assert.equal(restart.calls.length, 0);
  assert.equal((await restart.post({check: 'authorization'})).status, 200);
  restart.advance(1);
  assert.equal((await restart.post(next)).status, 201);
  assert.equal(restart.calls.length, 1);
  restart.advance(5000);
  assert.equal((await restart.post({sdp: sdp + '3'})).status, 429);
});

test('a cooldown crosses UTC midnight and a clock rollback cannot reset the day', async t => {
  let now = Date.parse('2026-12-01T23:59:58Z');
  const options = {dailyLimit: 1, clock: () => now};
  const first = await setup(t, options);
  assert.equal((await first.post()).status, 201);
  first.close();
  now += 2000;
  const restart = await setup(t, {...options, directory: first.directory});
  assert.equal((await restart.post()).status, 429);
  now += 3000;
  assert.equal((await restart.post()).status, 201);
  const counter = join(first.directory, 'daily.json');
  const saved = readFileSync(counter, 'utf8');
  now -= 86400000;
  assert.equal((await restart.post({sdp: sdp + 'back'})).status, 429);
  now += 86405000;
  assert.equal((await restart.post({sdp: sdp + 'forward'})).status, 429);
  assert.equal(readFileSync(counter, 'utf8'), saved);
});

test('legacy counters retain used starts and gain a deadline on the next reservation', async t => {
  const directory = mkdtempSync(join(tmpdir(), 'cv-live-legacy-'));
  t.after(() => rmSync(directory, {recursive: true, force: true}));
  const path = join(directory, 'daily.json');
  writeFileSync(path, JSON.stringify({day: '2026-12-01', count: 1}));
  const broker = await setup(t, {directory, dailyLimit: 2});
  assert.equal((await broker.post()).status, 201);
  assert.deepEqual(JSON.parse(readFileSync(path, 'utf8')), {
    day: '2026-12-01', count: 2, nextAllowedAt: Date.parse('2026-12-01T13:12:05Z'),
  });
  broker.advance(5000);
  assert.equal((await broker.post({sdp: sdp + '2'})).status, 429);
});

test('invalid or inconsistent deadlines cannot silently lift the cooldown', t => {
  const directory = mkdtempSync(join(tmpdir(), 'cv-live-invalid-'));
  t.after(() => rmSync(directory, {recursive: true, force: true}));
  for (const nextAllowedAt of [null, -1, 'tomorrow', Date.parse('2026-12-04T00:00:00Z')]) {
    writeFileSync(join(directory, 'daily.json'), JSON.stringify({day: '2026-12-01', count: 1, nextAllowedAt}));
    assert.throws(() => makeBroker({directory, token, apiKey}), /Invalid daily counter/);
  }
});

test('a provider spend limit consumes one start and stays distinct from the local limit', async t => {
  let attempts = 0;
  const { post, advance } = await setup(t, {
    dailyLimit: 1,
    request: async () => {
      attempts++;
      return Response.json({
        error: { code: 'api_key_spend_limit_exceeded', message: 'Private billing details' },
      }, { status: 429 });
    },
  });
  const rejected = await post();
  assert.equal(rejected.status, 429);
  assert.deepEqual(await rejected.json(), { error: 'live_limit' });

  // A successful token check says nothing about billing and must not reset the counter.
  const check = await post({ check: 'authorization' });
  assert.equal(check.status, 200);
  assert.deepEqual(await check.json(), { authorized: true });
  advance(6000);
  const next = await post({ sdp: sdp.replace('ufrag:synthetic', 'ufrag:fresh') });
  assert.equal(next.status, 429);
  assert.deepEqual(await next.json(), { error: 'start_limit' });
  assert.equal(attempts, 1);
});

test('upstream failures do not leak provider messages or retry', async t => {
  for (const [code, expected] of [[401,503], [403,503], [429,429], [500,502], [201,502], [0,502]]) {
    let attempts = 0;
    const { post } = await setup(t, { request: async () => {
      attempts++;
      if (!code) throw new Error(apiKey);
      return Response.json({message: apiKey}, {status: code});
    }});
    const response = await post();
    assert.equal(response.status, expected);
    assert.equal((await response.text()).includes(apiKey), false);
    assert.equal(attempts, 1);
  }
});
