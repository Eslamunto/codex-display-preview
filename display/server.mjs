// The web endpoint has its own origin, one-time code and temporary workspace.
// Never pass a browser request through to the native bridge.
import {createServer} from 'node:http';
import {randomBytes, randomInt, timingSafeEqual} from 'node:crypto';
import {copyFileSync, mkdtempSync, readFileSync, rmSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {once} from 'node:events';
import {CodexAgent} from '../server/src/codex.ts';
import {project} from '../server/src/projects.ts';

export const files = new Map(Object.entries({
  '/':'text/html', '/index.html':'text/html', '/display.css':'text/css',
  '/saved.js':'text/javascript', '/channel.js':'text/javascript', '/app.js':'text/javascript', '/model.js':'text/javascript',
  '/icon.png':'image/png', '/lens.svg':'image/svg+xml',
  '/.well-known/meta-wearables-manifest.json':'application/json'
}));
const uuid = /^[a-f\d]{8}(?:-[a-f\d]{4}){3}-[a-f\d]{12}$/;
const matches = (a,b) => typeof a === 'string' && Buffer.byteLength(a) === Buffer.byteLength(b)
  && timingSafeEqual(Buffer.from(a),Buffer.from(b));
function reject(status) { throw Object.assign(new Error(),{status}); }

async function parse(req) {
  if (req.headers['content-type'] !== 'application/json') reject(415);
  const size = Number(req.headers['content-length']);
  if (!Number.isSafeInteger(size) || size<2 || size>2048) reject(413);
  const chunks = [];
  for await (const piece of req) chunks.push(piece);
  let data;
  try { data=JSON.parse(Buffer.concat(chunks).toString()); } catch { reject(400); }
  if (!data || typeof data!=='object' || Array.isArray(data)) reject(400);
  return data;
}

export function createDemo({makeAgent=()=>new CodexAgent(), now=Date.now}={}) {
  let challenge, session;
  function revoke() {
    challenge=undefined;
    const previous=session;
    session=undefined;
    if (!previous) return;
    clearTimeout(previous.timer);
    previous.current?.abort.abort();
    previous.agent.close();
    rmSync(previous.folder,{force:true,recursive:true});
  }
  function expire() {
    if (session && now()>=session.until) revoke();
    if (challenge && now()>=challenge.until) challenge=undefined;
  }
  function issue() {
    revoke();
    const code=randomInt(0,100000000).toString().padStart(8,'0');
    challenge={code,until:now()+300000,attempts:5};
    return code;
  }
  function pair(code) {
    if (!challenge || !matches(code,challenge.code)) {
      if (challenge && --challenge.attempts<=0) challenge=undefined;
      reject(401);
    }
    challenge=undefined;
    const folder=mkdtempSync(join(tmpdir(),'cv-display-'));
    try {
      copyFileSync(new URL('../server/demo/Welcome.md',import.meta.url),join(folder,'Welcome.md'));
      session={folder,project:project('demo',folder,'Demo'),token:randomBytes(32).toString('base64url'),
        agent:makeAgent(),until:now()+900000,used:new Set()};
      return {token:session.token,ttlMs:session.until-now()};
    } catch (error) {
      rmSync(folder,{force:true,recursive:true});
      throw error;
    }
  }
  function cancel(s,status) {
    clearTimeout(s.timer);
    s.current.receipt.status=status;
    s.current.abort.abort();
  }
  function ask(s,id,text) {
    if (typeof text!=='string'||!text.trim()||text.length>120) reject(400);
    if (s.current?.id===id && s.current.text===text) return s.current.receipt;
    if (s.used.has(id)||s.current?.receipt.status==='running') reject(409);
    if (s.used.size>=30) reject(429);
    s.used.add(id);
    const abort=new AbortController();
    const receipt={status:'running'};
    s.current={id,text,abort,receipt};
    s.timer=setTimeout(()=>cancel(s,'failed'),120000).unref();
    const request={id,text,mode:'ask',projectId:'demo'};
    void s.agent.run(s.project,request,()=>{},abort.signal).then(answer=>{
      if (abort.signal.aborted) return;
      if (!answer?.trim() || answer.length>64000) throw Error();
      clearTimeout(s.timer);
      Object.assign(receipt,{status:'completed',answer});
    }).catch(()=>{
      if (!abort.signal.aborted) cancel(s,'failed');
    });
    return receipt;
  }
  function dispatch(url,body,authorization) {
    if (!body || typeof body!=='object' || Array.isArray(body)) reject(400);
    expire();
    const keys=Object.keys(body);
    if (!keys.every(key=>['code','text','id'].includes(key))) reject(400);
    const fields=keys.sort().join(',');
    if (url==='/api/pair' && fields==='code') return pair(body.code);
    if (!session || !matches(authorization,'Bearer '+session.token)) reject(401);
    if (url==='/api/session' && !fields) return {ok:true};
    if (url==='/api/disconnect' && !fields) { revoke(); return {ok:true}; }
    const {id,text}=body;
    if (typeof id!=='string'||!uuid.test(id)) reject(400);
    if (url==='/api/ask' && fields==='id,text') return ask(session,id,text);
    if (fields!=='id' || session.current?.id!==id) reject(404);
    if (url==='/api/cancel' && session.current.receipt.status==='running') cancel(session,'cancelled');
    if (url==='/api/status'||url==='/api/cancel') return session.current.receipt;
    reject(404);
  }

  const cleanup=setInterval(expire,1000).unref();
  return {issue,revoke,dispatch,close() { clearInterval(cleanup); revoke(); }};
}

export async function start({port=18790, ...options}={}) {
  let origin;
  const demo=createDemo(options);
  const server=createServer({maxHeaderSize:4096,headersTimeout:5000,requestTimeout:8000},async(req,res)=>{
    const {headers:h,url,method}=req;
    res.setHeader('Cache-Control','no-store');
    res.setHeader('X-Content-Type-Options','nosniff');
    res.setHeader('Referrer-Policy','no-referrer');
    res.setHeader('Permissions-Policy','camera=(), microphone=(), geolocation=()');
    res.setHeader('Content-Security-Policy',"default-src 'self'; object-src 'none'; base-uri 'none'; frame-ancestors 'none'; form-action 'none'");
    try {
      if ('http://'+h.host!==origin) reject(403);
      if (method==='GET' && files.has(url)) {
        const path=url==='/'?'/index.html':url;
        res.setHeader('Content-Type',files.get(url)+(url.endsWith('.png')?'':'; charset=utf-8'));
        return res.end(readFileSync(new URL('./public'+path,import.meta.url)));
      }
      if (method!=='POST' || !url.startsWith('/api/')) reject(404);
      if (h.origin!==origin || (h['sec-fetch-site'] && h['sec-fetch-site']!=='same-origin')) reject(403);
      res.setHeader('Content-Type','application/json');
      res.end(JSON.stringify(demo.dispatch(url,await parse(req),h.authorization)));
    } catch (err) { res.writeHead(err.status||500).end(); }
  });
  server.listen(port,'127.0.0.1');
  await once(server,'listening');
  origin='http://127.0.0.1:'+server.address().port;
  return {origin,issue:demo.issue,revoke:demo.revoke,close() {
    demo.close();
    server.close();
    server.closeAllConnections();
  }};
}
