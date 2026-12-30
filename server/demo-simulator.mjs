// Run from the repository root via Try in Simulator.command.
import { execFileSync } from 'node:child_process';
import { once } from 'node:events';
import {
  cpSync, existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, symlinkSync, writeFileSync,
} from 'node:fs';
import { createServer } from 'node:http';
import { join, resolve } from 'node:path';
import { setTimeout as wait } from 'node:timers/promises';
import { parseArgs } from 'node:util';
import { createBridge } from './src/bridge.ts';
import { CodexAgent, inspectCodex } from './src/codex.ts';
import { project } from './src/projects.ts';

const { values: { verify, preview } } = parseArgs({options: {
  verify: {type: 'boolean'}, preview: {type: 'boolean'},
}});
const bundle = preview ? 'app.codexdisplay.preview' : 'app.codexdisplay.demo';
const appName = preview ? 'Display Preview' : 'Display Demo';
const previewURL = 'http://127.0.0.1:9000/';
const root = resolve(preview ? '.build/display-preview' : '.build/simulator-demo');
const ios = join(root,'ios');
const data = join(root,'DerivedData');
const run = (cmd,...args) => execFileSync(cmd,args,{
  encoding:'utf8',timeout:420000,maxBuffer:16*1024*1024,stdio:['ignore','pipe','pipe'],
}).trim();
const simctl = (...args) => run('xcrun','simctl',...args);
let target, handoff, result, projectRoot, bridge, paired = false;

// Reserve the one demo port before touching the demo app. A second double-click
// must never terminate an existing launch or change its pairing.
const server = createServer({headersTimeout:10000,requestTimeout:25000,maxHeaderSize:4096},(req,res) => {
  if (bridge) void bridge.handle(req,res);
  else res.writeHead(503).end();
});

function removePairFiles() {
  if (handoff) rmSync(handoff,{force:true});
  if (result) rmSync(result,{force:true});
}

function stop() {
  server.close();
  server.closeAllConnections();
  bridge?.close();
  removePairFiles();
  if (projectRoot && readdirSync(projectRoot).every(f => f === 'Welcome.md')) {
    rmSync(projectRoot,{recursive:true});
  }
  if ((verify || preview) && target) {
    try { simctl('terminate',target.udid,bundle); } catch {}
    if (verify && target.state === 'Shutdown') {
      try { simctl('shutdown',target.udid); } catch {}
    }
  }
}
for (const signal of ['SIGHUP','SIGINT','SIGTERM']) {
  process.once(signal, () => { stop(); process.exit(0); });
}

function chooseDevice() {
  const devices = JSON.parse(simctl('list','devices','available','-j')).devices;
  const runtimes = Object.keys(devices).filter(key => {
    const version = key.match(/\.iOS-(\d+)-(\d+)/);
    return version && (+version[1] > 17 || +version[1] === 17 && +version[2] >= 2);
  }).sort((a,b) => b.localeCompare(a,'en',{numeric:true}));
  const phones = runtimes.flatMap(key => devices[key]).filter(d => d.name.startsWith('iPhone'));
  const phone = phones.find(d => d.name === 'iPhone 17') ?? phones[0];
  if (!phone) throw Error('Install an iPhone simulator for iOS 17.2 or later in Xcode.');
  if (!preview) return phone;
  // Other test runs may shut down their own simulators between cases.
  const runtime = runtimes.find(key => devices[key].includes(phone));
  const existing = devices[runtime].find(d => d.name === appName && d.deviceTypeIdentifier === phone.deviceTypeIdentifier);
  if (existing) return existing;
  const udid = simctl('create',appName,phone.deviceTypeIdentifier,runtime);
  return {udid,name:appName,state:'Shutdown'};
}

function build() {
  // A separate project copy keeps both the normal Xcode build and phone credentials intact.
  rmSync(ios,{force:true,recursive:true});
  mkdirSync(ios,{recursive:true});
  for (const name of ['Config','Display','Tests','UITests']) {
    cpSync(join('ios',name),join(ios,name),{recursive:true,preserveTimestamps:true});
  }
  symlinkSync(resolve('ios/Frameworks'),join(ios,'Frameworks'),'dir');
  const spec = readFileSync('ios/project.yml','utf8').replaceAll('app.codexdisplay',bundle);
  writeFileSync(join(ios,'project.yml'),spec);
  const plist = join(ios,'Config/Bluetooth.plist');
  writeFileSync(plist,readFileSync(plist,'utf8')
    .replace('<string>Codex Display</string>','<string>' + appName + '</string>')
    .replace(/<string>codex(display|vision)/g, (_,scheme) => '<string>codex' + scheme + (preview ? 'preview' : 'demo')));
  run('xcodegen','generate','--spec',join(ios,'project.yml'));
  run('xcodebuild','-quiet','build','-project',join(ios,'CodexDisplay.xcodeproj'),'-scheme','CodexDisplay',
    '-destination','platform=iOS Simulator,id=' + target.udid,'-derivedDataPath',data);
  const app = join(data,'Build/Products/Debug-iphonesimulator/CodexDisplay.app');
  if (run('plutil','-extract','CFBundleIdentifier','raw',join(app,'Info.plist')) !== bundle) {
    throw Error('Unexpected app identifier. The demo was not installed.');
  }
  return app;
}

async function launch(band = false) {
  removePairFiles();
  paired = false;
  writeFileSync(handoff,bridge.pairCode(),{flag:'wx',mode:0o600});
  simctl('launch','--terminate-running-process',target.udid,bundle,'--mock-glasses','--simulator-demo',
    ...(preview ? ['--display-preview'] : []), ...(band ? ['--preview-band'] : []));
  for (let n=0;n<300 && !existsSync(result);n++) await wait(100);
  if (!existsSync(result) || readFileSync(result,'utf8') !== 'ready' || !paired || existsSync(handoff)) {
    throw Error(preview ? 'Display Preview failed. Check port 9000 and restart the glasses simulator.'
      : 'Pairing or simulated glasses setup failed. Check the demo app and restart the launcher.');
  }
  removePairFiles();
  if (preview) {
    const page = await fetch(previewURL,{signal:AbortSignal.timeout(3000),redirect:'error'});
    if (!page.ok || !(await page.text()).includes('name="simulator-source" content="DAT"')) {
      throw Error('Meta DAT preview page unavailable.');
    }
    if (verify) {
      failure = 'MockDevice check failed. Run python3 scripts/setup-mockdevice.py and retry.';
      try {
        console.log(run('python3','scripts/check-mockdevice.py',target.udid,...(band ? ['--band'] : [])));
      } catch (error) {
        console.error(error.stderr?.trim().split('\n').slice(-2).join('\n'));
        throw Error(failure);
      }
    }
  }
}

let failure = 'The demo port is busy. Close the other demo terminal and try again.';
try {
  server.listen(preview ? 18789 : 18788,'127.0.0.1');
  await once(server,'listening');
  if (preview) {
    failure = 'Port 9000 is already in use. Stop the other preview and retry.';
    const probe = createServer();
    probe.listen(9000,'127.0.0.1');
    await once(probe,'listening');
    probe.close();
    await once(probe,'close');
  }
  console.log('Checking the signed-in Codex CLI without sending a task…');
  failure = 'Check that Codex is signed in. Run codex login and then npm run doctor in server/.';
  await inspectCodex();
  failure = 'Check Xcode and install an iOS simulator in Xcode Settings.';
  target = chooseDevice();
  console.log('Building ' + appName + '…');
  failure = 'Could not build the demo. Check Xcode, XcodeGen and scripts/bootstrap.sh.';
  const app = build();
  failure = 'Could not start the simulator. Check available space and the installed simulator runtime.';
  simctl('bootstatus',target.udid,'-b');
  simctl('install',target.udid,app);
  const docs = join(simctl('get_app_container',target.udid,bundle,'data'),'Documents');
  mkdirSync(docs,{recursive:true});
  handoff = join(docs,'.simulatorPair');
  result = join(docs,'.simulatorReady');
  mkdirSync('.private',{recursive:true,mode:0o700});
  projectRoot = mkdtempSync('.private/demo-');
  cpSync('server/demo/Welcome.md',join(projectRoot,'Welcome.md'));
  bridge = createBridge({
    projects:[project('demo',projectRoot,'Demo')], agent:new CodexAgent(),
    pairingConsumed: () => { paired = true; },
  });
  failure = 'Could not open Display Demo. Check Simulator and try again.';
  await launch(preview && verify);
  if (verify) {
    bridge.revoke();
    await launch();
    console.log('PASS. ' + appName + ' paired twice, connected simulated glasses and cleared the handoff files.');
  } else {
    const developer = process.env.DEVELOPER_DIR || run('xcode-select','-p');
    const hub = resolve(developer,'../Applications/DeviceHub.app');
    if (existsSync(hub)) {
      run('open',hub);
      console.log('In Device Hub, select ' + target.name + ' in the sidebar.');
    } else {
      run('open','-a','Simulator','--args','-CurrentDeviceUDID',target.udid);
    }
    console.log('\nReady. Simulated Ray-Ban Display glasses and the local demo project are connected.');
    if (preview) {
      console.log('In Chrome, enable Meta Ray-Ban Display Simulator on ' + previewURL);
      console.log('Use the arrows and Return. To restore the samples, choose Settings → Preview sample threads.');
      console.log('MockDevice MCP target: ' + bundle + ' on simulator ' + target.udid);
      try { run('open','-a','Google Chrome',previewURL); }
      catch { console.warn('Open the preview URL manually in Chrome.'); }
    }
    console.log('1. Tap Open camera, then Take frame.');
    console.log('2. Ask “What should I pack? Also read the marker in Welcome.md.”');
    console.log('3. Tap Review and choose Send to Codex. Sending uses your signed-in Codex account.');
    console.log('\nApproved drafts stay in ' + resolve(projectRoot));
    console.log('Leave this window open. Press Control-C here to disconnect the demo.');
    await once(server,'close');
  }
} catch (error) {
  console.error(error?.cmd || error?.code || !bridge && !target ? failure : error.message);
  process.exitCode = 1;
} finally {
  stop();
}
