import {createInterface} from 'node:readline';
import {project} from '../server/src/projects.ts';
import {gateway} from './relay.mjs';
import {tunnel} from './tunnel.mjs';
import {hostingConfig} from './site.mjs';
import {trustDirectory} from './trust.mjs';

const hosting=hostingConfig();
const trustDir=hosting?trustDirectory():undefined;
const web=await gateway({hosting,trustDir});
let agent,closing=false,input;
async function stop() {
  if (closing) return;
  closing=true;
  web.close();
  input?.close();
  await agent?.close();
  process.exit();
}
for (const signal of ['SIGHUP','SIGTERM','SIGINT']) process.once(signal,stop);
try {
  agent=await tunnel(web,()=>{
    if (agent) { console.error('Relay closed. Restart the launcher.'); void stop(); }
  });
} catch(error) {
  web.close();
  console.error('Unable to open an HTTPS address. '+error.message);
  process.exit(1);
}
console.log('Codex Display • Display Relay\n'+(hosting?.site??agent.origin)+'/');
console.log('Add this HTTPS address as a shortcut in Meta AI. Keep this window open.');
console.log('P  Temporary Demo     B  Browse saved threads     T  Browse and send text replies');
if (hosting) console.log('TT  Remember browsing and reviewed replies for 7 days. Use Open threads on the display to reconnect.');
console.log('Saved modes default to this Codex Display project. For another project, add a space and its full folder path.');
console.log('Private modes trust the HTTPS provider to serve the verified app. Use only on your own display.');
console.log('Type the eight digits shown on your own display here to approve the selected mode.');
console.log('New modes replace trust. Input is hidden. R revokes and forgets. Control-C only stops the relay.');
// Suppress the digits in Terminal scrollback. No shell history or clipboard.
input=createInterface({input:process.stdin,terminal:process.stdin.isTTY});
input.on('SIGINT',stop);
async function commandLine(line) {
  const command=line.trim().toLowerCase();
  if (command==='p') {
    web.arm();
    console.log('Ready for one device for 3 minutes. Choose Show code on the display.');
  } else if (/^[bt]( |$)/.test(command) || (hosting && /^tt( |$)/.test(command))) {
    web.revoke();
    const mode=command[0]==='t'?'reply':'browse';
    const remember=command.startsWith('tt');
    const folder=line.trim().slice(remember?2:1).trim() || process.cwd();
    try {
      if (!folder.startsWith('/') || /[\p{Cc}\p{Bidi_Control}]/u.test(folder)) throw Error();
      const scope=project('selected',folder);
      console.log('Checking the public client before pairing…');
      if (await web.armSaved(mode,scope,remember)) {
        console.log('Check the folder before entering the digits',JSON.stringify(scope.root));
        console.log(mode==='reply'?'READ AND SEND. Confirmed replies will be saved in this project.':'BROWSE ONLY. Sending is disabled.');
        if (remember) console.log('Anyone using this display can reopen this project for 7 days. R removes trust.');
        console.log('Choose Link Mac → Show code. Type the eight digits here within 3 minutes.');
      }
    } catch { console.log('Private mode locked. Check the folder and public client, then try again.'); }
  } else if (command==='r') {
    web.revoke();
    console.log('Access revoked. Remembered display removed.');
  } else if (/^\d{8}$/.test(command)) {
    console.log(web.approve(command)?'Linked. Saved access lasts 10 minutes. Demo lasts 15.':'No match. Select the same mode to start over.');
  } else console.log('Use P for Demo, B to browse, T for replies or R to revoke.');
}
input.on('line',line=>void commandLine(line).catch(()=>{
  console.error('Could not update local trust. Stop Display Relay and check device storage before restarting.');
  void stop();
}));
input.once('close',stop);
