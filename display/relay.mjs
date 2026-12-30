// Only this gateway can be exposed by the outbound agent. No reverse proxy,
// native bridge access, general file server or plaintext application endpoints.
import {createServer} from 'node:http';
import {once} from 'node:events';
import {randomBytes} from 'node:crypto';
import {savedSession} from './saved.mjs';
import {release} from './assets.mjs';
import {createDemo,files} from './server.mjs';
import {trustStore,week} from './trust.mjs';
import {ephemeral,proof,validProof} from './public/channel.js';

function fail(status=400) { throw Object.assign(Error(),{status}); }
async function read(req) {
  if (req.headers['content-type']!=='application/json') fail(415);
  const chunks=[];
  let size=0;
  for await (const part of req) {
    if ((size+=part.length)>4096) fail(413);
    chunks.push(part);
  }
  const body=JSON.parse(Buffer.concat(chunks).toString());
  if (!body || Array.isArray(body) || typeof body!=='object') fail();
  return body;
}

export async function gateway({port=0,now=Date.now,makeAgent,verifyFetch,historyOptions,hosting,trustDir,demoOnly=false}={}) {
  const build=release({demoOnly});
  // Vercel and ngrok each append the protocol of their incoming request.
  const expectedProtocol=hosting?'https, https':'https';
  // A plain command-line request may miss a browser-only warning page.
  const checkClient=hosting ? (url,options)=>(verifyFetch??fetch)(url,{
    ...options,headers:{'user-agent':'Mozilla/5.0 (Android) AppleWebKit/537.36 Chrome/132.0.0.0 Mobile Safari/537.36'}
  }) : verifyFetch;
  const trust=trustDir && !demoOnly ? trustStore(trustDir,now) : undefined;
  const challenges=new Map();
  let version=0;
  const demo=createDemo({now,makeAgent});
  let origin, upstream, current, quota=0, windowEnd=0;
  function revoke() {
    endSession();
    trust?.forget();
  }
  function endSession() {
    version++;
    challenges.clear();
    current?.saved?.close();
    current=undefined;
    demo.revoke();
  }
  async function armSaved(mode,project,remember=false) {
    revoke();
    if (remember && !trust) fail(403);
    const attempt=version;
    await build.verify(origin,checkClient);
    if (attempt!==version) return false;
    const saved=savedSession({...historyOptions,mode,project,now});
    current={saved,mode,scope:project,remember,project:project.name,until:now()+180000,attempts:3,seen:new Set()};
    return true;
  }
  function arm() {
    revoke();
    current={until:now()+180000,attempts:3,seen:new Set()};
  }
  function expire() { if (current && now()>=current.until) endSession(); }
  function approve(digits) {
    expire();
    const slot=current;
    if (!slot?.channel || slot.grant) return false;
    if (slot.channel.digits!==digits) {
      if (--slot.attempts===0) revoke();
      return false;
    }
    // The loopback pairing code stays inside this process.
    slot.grant=slot.saved ? {token:randomBytes(32).toString('base64url'),ttlMs:600000} :
      demo.dispatch('/api/pair',{code:demo.issue()});
    slot.approved=now();
    slot.until=slot.approved+slot.grant.ttlMs;
    return true;
  }
  async function offer(slot,peer) {
    if (slot.busy || slot.channel) fail(409);
    slot.busy=true;
    try {
      const keys=await ephemeral();
      const channel=await keys.connect(peer,origin,true);
      expire();
      if (slot!==current) fail(401);
      slot.channel=channel;
      return {peer:keys.local};
    } finally { slot.busy=false; }
  }
  async function enroll(slot) {
    if (!slot.remember || !trust) fail(403);
    slot.remember=false;
    const key=await slot.channel.rememberKey();
    const secret=Buffer.from(await crypto.subtle.exportKey('raw',key)).toString('base64');
    expire();
    if (current!==slot) fail(401);
    trust.save({secret,origin,mode:slot.mode,scope:slot.scope,created:slot.approved});
    return {days:7};
  }
  async function resume({challenge,peer,nonce,proof:signature}) {
    const device=trust?.current();
    if (!device) fail(401);
    if (challenge===true) {
      if (challenges.size>=32) challenges.delete(challenges.keys().next().value);
      const nonce=randomBytes(32).toString('base64url');
      challenges.set(nonce,now()+30000);
      return {nonce};
    }
    const until=challenges.get(nonce);
    if (!until || now()>=until || typeof peer!=='string' || peer.length!==88) fail(401);
    challenges.delete(nonce);
    const attempt=version;
    const key=await crypto.subtle.importKey('raw',Buffer.from(device.secret,'base64'),
      {name:'HMAC',hash:'SHA-256'},false,['sign','verify']);
    if (!await validProof(key,signature,origin,nonce,peer)) fail(401);
    const keys=await ephemeral();
    const channel=await keys.connect(peer,origin,true);
    const answer=await proof(key,origin,nonce,peer,keys.local);
    // Verify the shipped page on each new grant, only after authenticating.
    await build.verify(origin,checkClient);
    expire();
    if (attempt!==version || trust.current()!==device || now()>=until) fail(401);
    if (current?.saved?.sending()) fail(409);
    const {mode,scope}=device;
    const saved=savedSession({...historyOptions,mode,project:scope,now});
    endSession();
    const expires=Math.min(now()+600000,device.created+week);
    current={mode,project:scope.name,saved,channel,until:expires,seen:new Set(),
      grant:{token:randomBytes(32).toString('base64url')}};
    return {peer:keys.local,proof:answer};
  }
  async function perform(slot,{action,payload,auth}) {
    if (action==='approval') {
      if (slot.claimed) fail(401);
      if (!slot.grant) return {waiting:true,mode:slot.mode??'demo'};
      slot.claimed=true;
      return {token:slot.grant.token,ttlMs:slot.until-now(),mode:slot.mode??'demo',project:slot.project,...(slot.remember?{remember:true}:{})};
    }
    if (slot.saved) {
      if (!slot.claimed || auth!==slot.grant.token) fail(401);
      if (action==='remember') return enroll(slot);
      if (action==='disconnect') { endSession(); return {ok:true}; }
      if (action==='session') return {ok:true};
      const value=await slot.saved.dispatch(action,payload);
      expire();
      if (slot!==current) fail(401);
      return value;
    }
    if (!slot.claimed || !['ask','status','cancel','session','disconnect'].includes(action)) fail(401);
    const result=demo.dispatch('/api/'+action,payload,'Bearer '+auth);
    if (action==='disconnect') revoke();
    return result;
  }
  async function exchange(slot,{n,box}) {
    if (!slot.channel || slot.seen.has(n)) fail(401);
    const message=await slot.channel.open(n,box);
    expire();
    if (slot!==current || slot.seen.has(n)) fail(401);
    slot.seen.add(n);
    let reply;
    try { reply={status:200,value:await perform(slot,message)}; }
    catch (error) { reply={status:Number.isInteger(error.status)?error.status:503}; }
    return {box:await slot.channel.seal(n,reply)};
  }

  const server=createServer({maxHeaderSize:8192,headersTimeout:5000,requestTimeout:8000},async(req,res)=>{
    res.setHeader('Cache-Control','no-store');
    res.setHeader('X-Content-Type-Options','nosniff');
    res.setHeader('Referrer-Policy','no-referrer');
    res.setHeader('Permissions-Policy','camera=(), microphone=(), geolocation=()');
    res.setHeader('Content-Security-Policy',"default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self'; connect-src 'self'; frame-ancestors 'none'; object-src 'none'; base-uri 'none'; form-action 'none'; worker-src 'none'");
    try {
      const {url,method,headers:h}=req;
      if (!origin || 'https://'+h.host!==upstream || h['x-forwarded-proto']!==expectedProtocol) fail(403);
      if (['HEAD','GET'].includes(method) && files.has(url)) {
        const data=build.assets.get(url);
        res.setHeader('Content-Type',files.get(url)+(url.endsWith('.png')?'':'; charset=utf-8'));
        return res.end(data);
      }
      if (method!=='POST' || !['/offer','/exchange'].includes(url)) fail(404);
      if (h.origin!==origin || (h['sec-fetch-site'] && h['sec-fetch-site']!=='same-origin')) fail(403);
      if (now()>=windowEnd) { quota=90; windowEnd=now()+10000; }
      if (--quota<0) fail(429);
      const body=await read(req);
      expire();
      const reconnect=url==='/offer' && (body.challenge===true || Object.hasOwn(body,'nonce'));
      if (!current && !reconnect) fail(401);
      const result=await (reconnect?resume(body):url==='/offer'?offer(current,body.peer):exchange(current,body));
      res.setHeader('Content-Type','application/json');
      res.end(JSON.stringify(result));
    } catch (error) { res.writeHead(error.status||400).end(); }
  });
  server.maxConnections=32;
  server.listen(port,'127.0.0.1');
  await once(server,'listening');
  const timer=setInterval(expire,1000).unref();
  return {port:server.address().port,arm,...(demoOnly?{}:{armSaved}),approve,revoke,
    setOrigin(url) {
      if (origin || !url.startsWith('https://') || new URL(url).origin!==url) fail();
      if (hosting && url!==hosting.upstream) fail();
      upstream=url;
      origin=hosting?.site??url;
      trust?.load(origin);
    },
    close() {
      clearInterval(timer);
      endSession();
      demo.close();
      server.close();
      server.closeAllConnections();
    }
  };
}
