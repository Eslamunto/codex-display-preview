import {execFileSync} from 'node:child_process';
import {createInterface} from 'node:readline';
import {start} from './server.mjs';

const web=await start().catch(err=>{
  console.error(err.code==='EADDRINUSE'?'Port 18790 is busy. Check the existing standalone window.':'Could not start the standalone app.');
  process.exit(1);
});
console.log('Codex Display • Standalone\n'+web.origin+'/');
console.log('Use arrows and Return in your browser. The Meta Ray-Ban Display Simulator extension is optional.');
console.log('Samples work immediately. For real questions choose Link Mac and type P here, then Return.');
console.log('P starts a new private Demo session. R revokes access. Control-C quits.');
const input=createInterface({input:process.stdin});
input.on('line',line=>{
  if (line.trim().toLowerCase()==='p') {
    console.log('One-time code (5 minutes): '+web.issue());
  } else if (line.trim().toLowerCase()==='r') {
    web.revoke();
    console.log('Disconnected.');
  }
});
function stop() { web.close(); process.exit(); }
input.on('close',stop);
for (const signal of ['SIGHUP','SIGTERM','SIGINT']) process.once(signal,stop);
if (process.platform==='darwin' && !process.argv.includes('--no-open')) {
  try { execFileSync('open',['-a','Google Chrome',web.origin+'/']); }
  catch { console.log('Open the address above in your browser.'); }
}
