import {homedir} from 'node:os';
import {join} from 'node:path';
import {fileURLToPath} from 'node:url';
import {spawn} from 'node:child_process';
import {createInterface} from 'node:readline';
import {once} from 'node:events';

// No request inspection, public port forwarding to an existing service, or
// printing provider logs. Accept only provider-owned HTTPS endpoints.
export async function tunnel(web,onExit=()=>{}) {
  const upstream='http://127.0.0.1:'+web.port;
  const config=join(homedir(),'Library','Application Support','ngrok','ngrok.yml');
  const overlay=fileURLToPath(new URL('./ngrok.yml',import.meta.url));
  const child=spawn('ngrok',['http',upstream,'--config',config,'--config',overlay,
    '--inspect=false','--log','stdout','--log-format','json'],{stdio:['ignore','pipe','pipe']});
  let stopped=false;
  const stop=()=>{
    if (stopped) return;
    stopped=true;
    child.kill('SIGTERM');
  };
  const ended=once(child,'exit').catch(()=>{});
  const lines=createInterface({input:child.stdout});
  child.stderr.resume();
  let hint='';
  try {
    const origin=await new Promise((resolve,reject)=>{
      const timer=setTimeout(()=>reject(Error('Relay start timed out.')),35000);
      ended.then(()=>{
        clearTimeout(timer);
        reject(Error('Relay agent stopped. '+hint));
        if (!stopped) onExit();
      });
      lines.on('line',line=>{
        hint=line.match(/ERR_NGROK_\d+/)?.[0]||hint;
        const match=line.match(/https:\/\/[a-z0-9-]+\.(?:ngrok-free\.(?:dev|app)|ngrok\.(?:dev|app|io))(?=")/);
        if (match) { clearTimeout(timer); resolve(match[0]); }
      });
    });
    web.setOrigin(origin);
    return {origin,close:async()=>{ stop(); await ended; }};
  } catch(error) { stop(); throw error; }
}
