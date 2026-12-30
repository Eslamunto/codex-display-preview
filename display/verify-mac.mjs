// Explicit integration check. Uses one signed-in Codex turn with synthetic data.
import assert from 'node:assert/strict';
import {setTimeout as wait} from 'node:timers/promises';
import {start} from './server.mjs';

const app=await start({port:18787});
let token;
async function post(path,body,expected=200) {
  const response=await fetch(app.origin+'/api/'+path,{
    method:'POST',headers:{origin:app.origin,'content-type':'application/json',
      ...(token?{authorization:'Bearer '+token}:{})},
    body:JSON.stringify(body),redirect:'error',signal:AbortSignal.timeout(8000)
  });
  assert.equal(response.status,expected,path);
  if (expected===200) return response.json();
}
try {
  token=(await post('pair',{code:app.issue()})).token;
  const id=crypto.randomUUID();
  const deadline=Date.now()+125000;
  let receipt=await post('ask',{id,text:'Read Welcome.md and return only the project marker.'});
  while (receipt.status==='running' && Date.now()<deadline) {
    await wait(1000);
    receipt=await post('status',{id});
  }
  assert.equal(receipt.status,'completed');
  assert.ok(receipt.answer.includes('Aurora 42'),'Demo marker missing');
  await post('disconnect',{});
  await post('status',{id},401);
  console.log('Passed one real read-only Demo turn, marker, disconnect and denial after revocation.');
} finally { app.close(); }
