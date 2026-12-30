// A temporary public endpoint for a physical Display test. Only the Demo
// gateway is reachable. The native listeners and saved modes stay separate.
import {spawn} from 'node:child_process';
import {createInterface} from 'node:readline';
import {gateway} from './relay.mjs';
import {release} from './assets.mjs';

const web=await gateway({demoOnly:true});
const agent=spawn('cloudflared',['tunnel','--no-autoupdate','--protocol','http2',
  '--url','http://127.0.0.1:'+web.port],{stdio:['ignore','ignore','pipe']});
let closing=false,origin,checking=false,input;
function close(message) {
  if (closing) return;
  closing=true;
  console.log(message);
  web.close();
  input?.close();
  agent.kill('SIGTERM');
}
const quit=()=>close('Display Demo closed.');
for (const signal of ['SIGHUP','SIGTERM','SIGINT']) process.once(signal,quit);
agent.once('error',()=>close('Could not start cloudflared.'));
agent.once('exit',()=>close('The temporary tunnel stopped.'));
const startup=setTimeout(()=>close('The temporary tunnel did not start.'),45000).unref();
setTimeout(()=>close('One-hour test finished.'),3600000).unref();
let generation=0;
async function command(line) {
  const value=line.trim().toLowerCase();
  if (value==='r') {
    generation++;
    web.revoke();
    console.log('Access revoked.');
  } else if (value==='p' && !checking) {
    const attempt=++generation;
    checking=true;
    web.revoke();
    console.log('Checking the public page…');
    try {
      await release({demoOnly:true}).verify(origin,(url,options)=>
        fetch(url,{...options,headers:{'user-agent':'Mozilla/5.0 (Android) AppleWebKit/537.36 Chrome/132.0.0.0 Mobile Safari/537.36'}}));
      if (closing || generation!==attempt) return;
      web.arm();
      console.log('Ready for 3 minutes. Select Link Mac → Show code in Display Demo.');
      console.log('Type the eight digits from your glasses here and press Return. Input is hidden.');
    } catch {
      console.log('Page verification failed. Wait for DNS and try P again.');
    } finally { checking=false; }
  } else if (/^\d{8}$/.test(value)) {
    console.log(web.approve(value)?'Linked for 15 minutes. Choose Ask Codex.':'No match. Press P and Return to restart.');
  } else console.log('Use P to start Demo or R to revoke.');
}
const logs=createInterface({input:agent.stderr});
logs.on('line',line=>{
  if (closing || origin) return;
  const match=line.match(/https:\/\/[a-z0-9-]+\.trycloudflare\.com(?=\s|$)/);
  if (!match) return;
  clearTimeout(startup);
  origin=match[0];
  web.setOrigin(origin);
  console.log('Display Demo • Temporary address for one hour\n'+origin+'/');
  console.log('Read-only Demo only. No saved conversations. A new address is issued each launch.');
  console.log('Type P and press Return to start. R revokes. Control-C closes. Input is hidden.');
  input=createInterface({input:process.stdin,terminal:process.stdin.isTTY});
  input.on('line',command);
  input.once('SIGINT',quit);
  input.once('close',quit);
});
