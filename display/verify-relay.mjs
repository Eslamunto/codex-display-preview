// Opt-in public round trip. Only the in-process client can be approved here.
// The default responder is synthetic. --codex uses one real read-only turn.
import assert from 'node:assert/strict';
import {setTimeout as wait} from 'node:timers/promises';
import {release} from './assets.mjs';
import {gateway} from './relay.mjs';
import {link} from './public/channel.js';
import {tunnel} from './tunnel.mjs';

const real=process.argv.includes('--codex');
const web=await gateway({port:18787,makeAgent:real?undefined:()=>({
  async run() { return 'Synthetic remote answer'; },close(){}
})});
let agent;
try {
  agent=await tunnel(web);
  const {origin}=agent;
  console.log('HTTPS endpoint ready',origin);
  async function send(path,body) {
    const response=await fetch(origin+'/'+path,{
      method:'POST',headers:{origin,'content-type':'application/json'},
      body:JSON.stringify(body),redirect:'error',signal:AbortSignal.timeout(10000)
    });
    if (!response.ok) throw Object.assign(Error('Request failed'),{status:response.status});
    return response.json();
  }
  for (let i=0;i<12;i++) {
    try {
      const response=await fetch(origin,{redirect:'error',signal:AbortSignal.timeout(6000)});
      if (response.ok) break;
      if (i===11) throw Error('Unexpected status '+response.status);
    } catch(error) { if(i===11) throw error; }
    await wait(1500);
  }
  await release().verify(origin);
  console.log('All public assets match the checkout.');
  await assert.rejects(send('api/pair',{}),{status:404});
  await assert.rejects(send('offer',{}),{status:401});
  web.arm();
  const client=await link(origin,send);
  assert.equal((await client.call('approval')).waiting,true);
  assert.ok(web.approve(client.digits));
  const {token}=await client.call('approval');
  const id=crypto.randomUUID();
  let receipt=await client.call('ask',{id,text:'Read Welcome.md and return only the project marker.'},token);
  for (let attempt=0; receipt.status==='running' && attempt<90; attempt++) {
    await wait(1500);
    receipt=await client.call('status',{id},token);
  }
  assert.equal(receipt.status,'completed');
  assert.ok(receipt.answer.includes(real?'Aurora 42':'Synthetic remote answer'));
  web.revoke();
  await assert.rejects(client.call('session',{},token),{status:401});
  console.log('Passed HTTPS, encrypted approval, '+(real?'real Codex Demo marker':'synthetic reply')+' and revocation.');
} finally {
  web.close();
  await agent?.close();
}
