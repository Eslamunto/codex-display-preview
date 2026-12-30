import type { IncomingMessage, ServerResponse } from 'node:http';

// Standalone broker authorization is deliberately separate from Mac pairing.
// Never forward a host, path, cookie or arbitrary request headers.
export async function proxyLive(req: IncomingMessage, res: ServerResponse, request: typeof fetch | null) {
  function fail(status: number, error: string) {
    res.writeHead(status, {'content-type':'application/json','cache-control':'no-store'});
    res.end(JSON.stringify({error}));
  }
  if (req.method !== 'POST' || req.url !== '/live/v1/session') return fail(404,'not_found');
  if ('origin' in req.headers || 'sec-fetch-site' in req.headers) return fail(403,'native_client_only');
  const auth = req.headers.authorization ?? '';
  if (!/^Bearer [a-zA-Z0-9_-]{32,256}$/.test(auth)) return fail(401,'unauthorized');
  if (!request) return fail(503,'live_gateway_disabled');
  const type = req.headers['content-type'] ?? '';
  if (!/^application\/json(?:\s*;|$)/i.test(type)) return fail(415,'expected_json');
  const size = Number(req.headers['content-length']);
  if (!Number.isInteger(size) || size < 1) return fail(411,'length_required');
  if (size > 65536) return fail(413,'offer_too_large');
  try {
    const chunks: Buffer[] = [];
    for await (const chunk of req) chunks.push(chunk);
    const response = await request('http://127.0.0.1:8791/v1/session', {
      method:'POST', redirect:'error', signal:AbortSignal.timeout(20000), body:Buffer.concat(chunks),
      headers:{'content-type':type, authorization:auth},
    });
    if (!response.body || !response.headers.get('content-type')?.startsWith('application/json')) {
      await response.body?.cancel();
      return fail(502,'invalid_broker_response');
    }
    const body: Uint8Array[] = [];
    let bytes = 0;
    for await (const chunk of response.body) {
      bytes += chunk.byteLength;
      if (bytes > 131072) return fail(502,'response_too_large');
      body.push(chunk);
    }
    res.writeHead(response.status, {'content-type':'application/json','cache-control':'no-store'});
    res.end(Buffer.concat(body));
  } catch { fail(502,'broker_unavailable'); }
}
