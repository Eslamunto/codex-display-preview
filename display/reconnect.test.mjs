import test from 'node:test';
import assert from 'node:assert/strict';
import {setImmediate as tick} from 'node:timers/promises';
import {rememberDevice,ephemeral} from './public/channel.js';

test('a background launch restores the protected key on return and retries without a pairing code',async t=>{
  let record,attempts=0;
  const controls={};
  const root={dataset:{},innerHTML:'',querySelector(){},addEventListener(name,fn){controls[name]=fn;}};
  const store={
    put(value){ record=value; return {}; },
    get(){return {result:record};},
    delete(){record=undefined;return {};}
  };
  const fake={
    indexedDB:{open(){
      const req={result:{close(){},transaction(){
        const tx={objectStore:()=>store};
        queueMicrotask(()=>tx.oncomplete());
        return tx;
      }}};
      queueMicrotask(()=>req.onsuccess());
      return req;
    }},
    location:{protocol:'https:',origin:'https://fixture.example'},
    document:{hidden:true,querySelector:()=>root,getElementById(){},addEventListener(name,fn){controls[name]=fn;}},
    history:{pushState(){},replaceState(){}},
    window:{addEventListener(){}},
    fetch:async(url,options)=>{
      attempts++;
      assert.equal(url,'/offer');
      assert.deepEqual(JSON.parse(options.body),{challenge:true});
      return new Response(null,{status:503});
    }
  };
  const old=Object.getOwnPropertyDescriptors(globalThis);
  Object.assign(globalThis,fake);
  t.after(()=>{for(const name of Object.keys(fake)) {
    if(old[name]) Object.defineProperty(globalThis,name,old[name]); else delete globalThis[name];
  }});
  const a=await ephemeral(),b=await ephemeral();
  const channel=await a.connect(b.local,location.origin);
  await rememberDevice(await channel.rememberKey());
  await import('./public/app.js');
  await tick();
  assert.doesNotMatch(root.innerHTML,/Open threads/);
  document.hidden=false;
  await controls.visibilitychange();
  assert.match(root.innerHTML,/Manage/);
  assert.match(root.innerHTML,/Open threads/);
  controls.click({target:{closest:()=>({id:'reconnect'})}});
  for(let i=0;i<100&&!attempts;i++) await new Promise(resolve=>setTimeout(resolve,2));
  await tick();
  assert.equal(attempts,1);
  assert.doesNotMatch(root.innerHTML,/Show code/);
  assert.match(root.innerHTML,/Open threads/);
  assert.equal(record.key.extractable,false);
});
