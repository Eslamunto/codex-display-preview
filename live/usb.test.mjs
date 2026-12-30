import assert from 'node:assert/strict';
import { test } from 'node:test';
import { generateKeyPairSync, privateDecrypt, constants, createHash } from 'node:crypto';
import { EventEmitter } from 'node:events';
import { mkdtempSync, readFileSync, writeFileSync, readdirSync, rmSync, mkdirSync, statSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, dirname } from 'node:path';
import { setupLiveUSB } from './usb.mjs';

const testPhone = {
  identifier:'11111111-1234-1234-1234-111111111111',
  properties:{hardware:{productFamily:'iPhone', fidelity:'physical'},
    connection:{state:'connected', pairingState:'paired', transportType:'wired'}},
};
const app = 'app.codexdisplay';
const pair = generateKeyPairSync('rsa',{modulusLength:3072});
const pub = pair.publicKey.export({type:'pkcs1',format:'der'});
const device = 'synthetic-device-'.repeat(4);
const api = 'synthetic-provider-'.repeat(4);
const ip = '100.78.23.44';
const leaf = Buffer.from('synthetic-local-certificate');

function scenario(t,options={}) {
  const root = mkdtempSync(join(tmpdir(),'cv-fake-usb-'));
  t.after(() => rmSync(root,{recursive:true,force:true}));
  const directory = join(root,'state');
  const env = {PATH:'/usr/bin',LIVE_STATE_DIR:directory,LIVE_DEVICE_TOKEN:device,OPENAI_API_KEY:api,...options.env};
  const messages = [], calls = [], uploads = [], statuses = [], sockets = [];
  const status = (file,args,settings) => {
    statuses.push({file,args,settings});
    return {status:0,stdout:JSON.stringify({BackendState:'Running',TailscaleIPs:[options.ip ?? ip]})};
  };
  const tls = settings => {
    sockets.push(settings);
    const socket = new EventEmitter();
    socket.getPeerCertificate = () => ({raw:options.leaf ?? leaf});
    socket.destroy = () => socket.emit('close');
    queueMicrotask(() => socket.emit('secureConnect'));
    return socket;
  };
  let id, request, time = 0, count = 0, scratch;
  const run = async (file,args,settings) => {
    calls.push({file,args,settings});
    const get = name => args[args.indexOf(name)+1];
    const out = result => ({stdout: JSON.stringify({result})});
    if (args[1] === 'list') return out({devices:options.phones ?? [testPhone]});
    if (args[2] === 'process') {
      request = get('--payload-url');
      return out({process:{}});
    }
    if (args[3] === 'to') {
      const local = get('--source');
      const bytes = readFileSync(local);
      scratch = dirname(local);
      uploads.push({path:get('--destination'),bytes,mode:statSync(local).mode & 0o777,dir:statSync(scratch).mode & 0o777});
      if (uploads.length === 1) id = JSON.parse(bytes.toString()).request;
      return out({});
    }
    const source = get('--source');
    if (options.timeout) throw Error(api);
    if (source.endsWith('.pub')) {
      if (options.early || count++ < 1) throw Error(api);
      writeFileSync(get('--destination'),options.pub ?? pub);
    } else {
      if (uploads.length === 1 && !options.early) throw Error(api);
      writeFileSync(get('--destination'),options.result ?? 'saved');
    }
    return out({});
  };
  return {calls,uploads,messages,directory,root,statuses,sockets,get id(){return id;},get request(){return request;},
    get time(){return time;},get scratch(){return scratch;},
    start:() => setupLiveUSB({env,run,status,tls,target:options.target??{bundle:app,legacy:false},
      interfaces:{utun1:[{internal:false,address:ip}]},
      temporary:root,print:s=>messages.push(s),
      clock:()=>time,wait:async ms=>{time+=ms;}})};
}

test('USB setup keeps the installed app identity and legacy handoff together', async t => {
  const target = {bundle:'org.example.codexvision',legacy:true};
  const f = scenario(t,{target});
  assert.equal(await f.start(),true);
  assert.equal(f.request,'codexvision://live-usb?request='+f.id);
  for (const {args} of f.calls.slice(1)) assert.ok(args.includes(target.bundle));
});

test('encrypted USB setup uses an isolated app cache, one wired phone and a fresh request', async t => {
  const f = scenario(t);
  assert.equal(await f.start(),true);
  assert.match(f.id,/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/);
  assert.equal(f.request,'codexdisplay://live-usb?request='+f.id);
  assert.equal(f.uploads.length,2);
  assert.deepEqual(JSON.parse(f.uploads[0].bytes),{
    request:f.id,address:'https://'+ip+':8787#'+createHash('sha256').update(leaf).digest('hex'),
  });
  assert.equal(f.statuses.length,1);
  assert.deepEqual(f.statuses[0].settings.env,{PATH:'/usr/bin',TAILSCALE_BE_CLI:'1'});
  assert.deepEqual(f.statuses[0].args,['status','--json','--peers=false']);
  assert.deepEqual(f.sockets,[{host:ip,port:8787,minVersion:'TLSv1.2',rejectUnauthorized:false}]);
  assert.deepEqual(f.uploads.map(u=>u.path),['start','sealed'].map(ext=>'Library/Caches/cv-live-'+f.id+'.'+ext));
  assert.ok(f.uploads.every(u=>u.mode===0o600 && u.dir===0o700));
  assert.equal(f.uploads[1].bytes.length,384);
  assert.equal(privateDecrypt({key:pair.privateKey,padding:constants.RSA_PKCS1_OAEP_PADDING,oaepHash:'sha256'},
    f.uploads[1].bytes).toString(),device);
  for (const {file,args,settings} of f.calls) {
    assert.equal(file,'/usr/bin/xcrun');
    assert.equal(args[0],'devicectl');
    assert.deepEqual(args.slice(-2),['--json-output','-']);
    assert.deepEqual(settings.env,{PATH:'/usr/bin'});
    assert.ok(settings.timeout>0 && settings.timeout<=60000);
    if (args[1] === 'device') assert.equal(args[args.indexOf('--device')+1],testPhone.identifier);
    if (args[2] === 'copy') {
      assert.equal(args[args.indexOf('--domain-type')+1],'appDataContainer');
      assert.equal(args[args.indexOf('--domain-identifier')+1],app);
    } else if (args[2] === 'process') {
      assert.ok(args.includes(app));
      assert.ok(!args.includes('--terminate-existing'));
    }
  }
  assert.ok(!JSON.stringify([f.messages,f.calls]).includes(api));
  assert.ok(!JSON.stringify([f.messages,f.calls]).includes(device));
  assert.deepEqual(readdirSync(f.root),[]);
});

test('missing or unassigned Tailscale host and missing TLS leaf stop before device access',async t => {
  for (const options of [{ip:'192.168.1.2'},{ip:'100.80.34.89'},{leaf:Buffer.alloc(0)}]) {
    const f = scenario(t,options);
    assert.equal(await f.start(),false);
    assert.equal(f.calls.length,0);
    assert.deepEqual(readdirSync(f.root),[]);
  }
});

test('USB requires an existing private token and never uses an API key or generates a token', async t => {
  for (const token of [undefined,api,'sk-'+device,'short',device+'\n']) {
    const f = scenario(t,{env:{LIVE_DEVICE_TOKEN:token}});
    assert.equal(await f.start(),false);
    assert.equal(f.calls.length,0);
    assert.deepEqual(readdirSync(f.root),[]);
  }
  const f = scenario(t,{env:{LIVE_DEVICE_TOKEN:undefined}});
  mkdirSync(f.directory,{mode:0o700});
  writeFileSync(join(f.directory,'device.token'),'c'.repeat(64),{mode:0o600});
  assert.equal(await f.start(),true);
  assert.equal(privateDecrypt({key:pair.privateKey,oaepHash:'sha256'},f.uploads[1].bytes).toString(),'c'.repeat(64));
});

test('no ambiguous, wireless, unpaired, simulated, disconnected or non-phone device receives a file', async t => {
  const dev = props => [{...testPhone,properties:{...testPhone.properties,...props}}];
  for (const phones of [[],[testPhone,testPhone],
    dev({connection:{...testPhone.properties.connection,transportType:'wireless'}}),
    dev({connection:{...testPhone.properties.connection,state:'disconnected'}}),
    dev({connection:{...testPhone.properties.connection,pairingState:'unpaired'}}),
    dev({hardware:{productFamily:'iPhone',fidelity:'simulator'}}),
    dev({hardware:{productFamily:'iPad',fidelity:'physical'}})]) {
    const f = scenario(t,{phones});
    assert.equal(await f.start(),false);
    assert.equal(f.calls.length,1);
    assert.deepEqual(f.uploads,[]);
  }
});

test('invalid public keys, rejection, malformed receipt and 60-second timeout fail safely', async t => {
  const short = generateKeyPairSync('rsa',{modulusLength:2048}).publicKey.export({type:'pkcs1',format:'der'});
  for (const options of [{pub:Buffer.from('bad')},{pub:short},{pub:Buffer.concat([pub,Buffer.from('trailing')])},
    {early:true,result:'rejected'},{result:'rejected'},{result:'saved\n'},{timeout:true}]) {
    const f = scenario(t,options);
    assert.equal(await f.start(),false);
    assert.deepEqual(readdirSync(f.root),[]);
    assert.ok(!f.messages.join('').includes(api));
    assert.ok(!f.messages.join('').includes(device));
    if (options.pub || options.early || options.timeout) assert.equal(f.uploads.length,1);
    if (options.timeout) assert.equal(f.time,60000);
  }
});
