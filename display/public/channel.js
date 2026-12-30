// Session keys, confirmation digits and tokens stay in memory. Only a
// separate, non-exportable reconnect key may be retained by the client.
const utf8 = new TextEncoder();
const curve = {name:'ECDH',namedCurve:'P-256'};
function encode(data) {
  const bytes = new Uint8Array(data);
  let raw = '';
  for (let i=0; i<bytes.length; i+=8192)
    raw += String.fromCharCode(...bytes.subarray(i,i+8192));
  return btoa(raw);
}
function decode(text) {
  if (typeof text!=='string') throw Error();
  return Uint8Array.from(atob(text), c=>c.charCodeAt(0));
}

export async function ephemeral() {
  const keys = await crypto.subtle.generateKey(curve,false,['deriveBits']);
  const local = encode(await crypto.subtle.exportKey('raw',keys.publicKey));
  return {local, async connect(peer,origin,mac=false) {
    if (typeof peer!=='string' || peer.length!==88 || peer===local) throw Error();
    const raw=decode(peer);
    if (raw.length!==65 || raw[0]!==4 || encode(raw)!==peer) throw Error();
    const remote = await crypto.subtle.importKey('raw',raw,curve,false,[]);
    const shared = await crypto.subtle.deriveBits({name:'ECDH',public:remote},keys.privateKey,256);
    const base = await crypto.subtle.importKey('raw',shared,'HKDF',false,['deriveKey','deriveBits']);
    const pair = mac ? [peer,local] : [local,peer];
    const context = utf8.encode(JSON.stringify(['cv-display-v1',origin,...pair]));
    const params = label=>({name:'HKDF',hash:'SHA-256',salt:context,info:utf8.encode(label)});
    const key = label=>crypto.subtle.deriveKey(params(label),base,{name:'AES-GCM',length:256},false,['encrypt','decrypt']);
    const outgoing=await key(mac?'response':'request');
    const incoming=await key(mac?'request':'response');
    const check=await crypto.subtle.deriveBits(params('display confirmation'),base,32);
    const digits=String(new DataView(check).getUint32(0)%100000000).padStart(8,'0');
    const cipher = n=>{
      if (!Number.isSafeInteger(n) || n<1 || n>4096) throw Error();
      const iv = new Uint8Array(12);
      new DataView(iv.buffer).setUint32(8,n);
      return {name:'AES-GCM',iv,additionalData:context};
    };
    const sent=new Set();
    return {digits,
      rememberKey:()=>crypto.subtle.deriveKey(params('remember device v1'),base,
        {name:'HMAC',hash:'SHA-256',length:256},mac,['sign','verify']),
      async seal(n,message) {
        if (sent.has(n)) throw Error();
        sent.add(n);
        return encode(await crypto.subtle.encrypt(cipher(n),outgoing,utf8.encode(JSON.stringify(message))));
      },
      async open(n,box) {
        const data=await crypto.subtle.decrypt(cipher(n),incoming,decode(box));
        return JSON.parse(new TextDecoder().decode(data));
      }
    };
  }};
}

function transcript(origin,nonce,client,server) {
  return utf8.encode(JSON.stringify(['cv-reconnect-v1',server?'mac':'display',origin,nonce,client,server]));
}
export async function proof(key,...fields) {
  return encode(await crypto.subtle.sign('HMAC',key,transcript(...fields)));
}
export async function validProof(key,value,...fields) {
  if (typeof value!=='string' || value.length!==44) return false;
  try { return await crypto.subtle.verify('HMAC',key,decode(value),transcript(...fields)); }
  catch { return false; }
}

export async function link(origin,send,remembered) {
  const keys=await ephemeral();
  const request={peer:keys.local};
  if (remembered) {
    const {nonce}=await send('offer',{challenge:true});
    if (typeof nonce!=='string' || nonce.length!==43) throw Error();
    request.nonce=nonce;
    request.proof=await proof(remembered,origin,nonce,keys.local);
  }
  const {peer,proof:answer}=await send('offer',request);
  if (remembered && (!peer || !await validProof(remembered,answer,origin,request.nonce,keys.local,peer)))
    throw Error('Unrecognized Mac');
  const channel=await keys.connect(peer,origin);
  let serial=0;
  return {digits:channel.digits,rememberKey:channel.rememberKey,async call(action,payload={},auth='') {
    const n=++serial;
    const box=await channel.seal(n,{action,payload,auth});
    const reply=await send('exchange',{n,box},action==='disconnect');
    const {status,value}=await channel.open(n,reply.box);
    if (status!==200) throw Object.assign(Error(),{status});
    return value;
  }};
}

// IndexedDB structured-clones CryptoKeys without exposing their bytes to JS.
// A blocked, unsupported or evicted database always falls back to manual pairing.
function deviceRecord(value) {
  return new Promise((resolve,reject)=>{
    // The name is part of the deployed storage format for non-exportable keys.
    const open=indexedDB.open('codex-vision-device',1);
    let expired=false;
    const timer=setTimeout(()=>{ expired=true; reject(Error('Device storage timeout')); },3500);
    open.onupgradeneeded=()=>open.result.createObjectStore('trust');
    open.onerror=open.onblocked=()=>{ expired=true; clearTimeout(timer); reject(Error('Device storage unavailable')); };
    open.onsuccess=()=>{
      const db=open.result;
      if (expired) return db.close();
      try {
        const tx=db.transaction('trust',value===undefined?'readonly':'readwrite');
        const store=tx.objectStore('trust');
        const op=value===undefined?store.get('mac'):value===null?store.delete('mac'):store.put(value,'mac');
        tx.oncomplete=()=>{ clearTimeout(timer); resolve(op.result); };
        tx.onabort=()=>{ clearTimeout(timer); reject(Error('Device storage failed')); };
      } catch(error) { clearTimeout(timer); reject(error); }
      finally { db.close(); }
    };
  });
}
function protectedKey(key) {
  return key instanceof CryptoKey && key.extractable===false && key.algorithm.name==='HMAC' &&
    key.algorithm.hash.name==='SHA-256' && key.usages.includes('sign') && key.usages.includes('verify');
}
export async function loadDevice() {
  try {
    const value=await deviceRecord();
    if (value && value.until>Date.now() && protectedKey(value.key)) return value.key;
    if (value) await deviceRecord(null);
  } catch { /* A code is still available. */ }
}
export async function rememberDevice(key) {
  if (!protectedKey(key)) throw Error('Invalid device key');
  await deviceRecord({key,until:Date.now()+7*86400000});
  const loaded=await loadDevice();
  const test=crypto.randomUUID();
  if (!loaded || !await validProof(loaded,await proof(key,location.origin,test,'storage'),location.origin,test,'storage'))
    throw Error('Cannot restore device key');
  return loaded;
}
export const forgetDevice=()=>deviceRecord(null);
