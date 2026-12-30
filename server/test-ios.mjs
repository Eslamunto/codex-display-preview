// Use a separate bundle, private fixture directory and independent DerivedData.
// No credentials pass through a test plan, command-line args or xcodebuild output.
import {
  cpSync, existsSync, mkdtempSync, mkdirSync, readFileSync, readdirSync, rmSync, symlinkSync,
  writeFileSync,
} from 'node:fs';
import { spawn, execFileSync } from 'node:child_process';
import { join, resolve } from 'node:path';
import { randomUUID } from 'node:crypto';
import { tmpdir } from 'node:os';
import { parseArgs } from 'node:util';
import { setTimeout as wait } from 'node:timers/promises';

const { values } = parseArgs({options:{
  lan: {type:'string'}, simulator: {type:'string'}, port: {type:'string', default:'18787'},
  ui: {type:'boolean'}, 'live-gateway': {type:'boolean'}, 'isolated-live-gateway': {type:'boolean'}, tailnet: {type:'boolean'},
  'live-task': {type:'boolean'}, 'connection-loss': {type:'boolean'}, outage: {type:'boolean'},
  'review-outage': {type:'boolean'}, 'camera-switch': {type:'boolean'}, 'pair-invite': {type:'boolean'},
  'voice-replies': {type:'boolean'},
}});
const pairInvite = values['pair-invite'];
const voiceReplies = values['voice-replies'];
const liveTask = values['live-task'];
const cameraSwitch = values['camera-switch'];
const recovery = values['connection-loss'];
const reviewOutage = values['review-outage'];
const outage = reviewOutage ? 'review-outage' : values.outage ? 'outage' : undefined;
const gatewayOnly = values['isolated-live-gateway'];
const gateway = values['live-gateway'] || liveTask || gatewayOnly;
const paths = [pairInvite, voiceReplies, liveTask, cameraSwitch, recovery, values.outage, reviewOutage, values['live-gateway'], gatewayOnly, values.ui];
if (paths.filter(Boolean).length > 1) throw Error('Choose one test path.');
if (voiceReplies && (!values.tailnet || !values.simulator || values.port !== '18787')) {
  throw Error('Voice Replies requires --tailnet, --simulator and test port 18787.');
}
if (gatewayOnly && (!values.tailnet || !values.simulator || ['8787','8791'].includes(values.port))) {
  throw Error('Isolated Live requires --tailnet, --simulator and a test port other than 8787 or 8791.');
}
if ((pairInvite || liveTask || cameraSwitch || recovery || outage) && !values.tailnet) throw Error('Use --tailnet for this opt-in integration.');
if (pairInvite && !values.simulator) throw Error('Choose a separate test simulator with --simulator for invitation delivery.');
if (!/^[1-9][0-9]{3,4}$/.test(values.port) || +values.port < 1024 || +values.port > 65535) throw Error('Invalid test port.');
if (values.tailnet && values.lan !== undefined) throw Error('Choose --tailnet or --lan, not both.');
const route = values.tailnet ? 'Tailscale with TLS pinning'
  : values.lan !== undefined || gateway ? 'LAN with TLS pinning' : 'loopback';
const targets = pairInvite ? ['DisplayUITests/ProjectUITests/testPairInvitation']
  : voiceReplies ? ['DisplayTests/MacIntegrationTests/testReviewedVoiceReply']
  : liveTask ? ['DisplayTests/LiveTaskTests/testApprovedLiveTask']
  : cameraSwitch ? ['DisplayTests/MacIntegrationTests/testReviewedCameraSwitch']
  : recovery ? ['DisplayTests/ConnectionLossTests/testOneSaveAfterDisconnection']
  : gateway ? ['DisplayTests/LiveGatewayTests/testPinnedMacGateway']
  : values.ui || outage ? ['DisplayTests/MacIntegrationTests/testPrepareUI', 'DisplayUITests/ProjectUITests/' +
    (reviewOutage ? 'testMacOfflineDismissesOpenReviewUntilNewTap'
      : outage ? 'testMacOfflineDuringTaskRecoversWithoutReplay' : 'testReviewSelectedFrameThenApproveOneFollowUpDraft')]
  : ['DisplayTests/MacIntegrationTests/testPrivateBridge'];
process.chdir(import.meta.dirname);
const run = (cmd,...args) => execFileSync(cmd,args,{encoding:'utf8',timeout:180000,stdio:['ignore','pipe','pipe']}).trim();
const simctl = (...args) => run('xcrun','simctl',...args);
const devices = Object.values(JSON.parse(simctl('list','devices','available','-j')).devices).flat();
const target = devices.find(d => values.simulator ? d.udid === values.simulator : d.name === 'iPhone 17');
if (!target) throw Error('No matching simulator. Supply --simulator <UDID>.');
const root = mkdtempSync(join(tmpdir(),'codex-display-ios-'));
const bundle = 'app.codexdisplay.bridge' + randomUUID().replaceAll('-','');
const ios = join(root,'ios');
const project = join(root,'Demo');
const data = join(root, 'DerivedData');
const codeFile = join(root,'pair');
let installed = false, booted = false, fixture, mac, currentChild, gatewayTest, isolated, voice;
let inviteStage = 'preparation';

function cleanup() {
  currentChild?.kill();
  mac?.kill();
  isolated?.close();
  gatewayTest?.close();
  if (fixture && existsSync(fixture)) rmSync(fixture);
  if (pairInvite && installed) { try { simctl('uninstall',target.udid,bundle + '.uitests.xctrunner'); } catch {} }
  if (installed) { try { simctl('uninstall',target.udid,bundle); } catch {} }
  if (booted) { try { simctl('shutdown',target.udid); } catch {} }
  rmSync(root,{recursive:true,force:true});
}
async function archiveVoice() {
  try { await voice?.archive(); }
  catch {
    console.error('Could not archive the disposable voice thread.');
    process.exitCode = 1;
  }
}
for (const signal of ['SIGINT','SIGTERM']) process.once(signal,async () => {
  await archiveVoice();
  cleanup();
  process.exit(1);
});

async function xcode(operation, selections = targets) {
  const args = [operation,'-project',join(ios,'CodexDisplay.xcodeproj'),'-scheme','CodexDisplay',
    '-destination','platform=iOS Simulator,id=' + target.udid,'-derivedDataPath',data,
    '-parallel-testing-enabled','NO',...selections.map(t => '-only-testing:' + t)];
  return new Promise((done,fail) => {
    const child = currentChild = spawn('xcodebuild',args,{cwd:ios,stdio:['ignore','pipe','pipe'],timeout:420000});
    let log = '';
    for (const pipe of [child.stdout,child.stderr]) pipe.on('data',chunk => {log = (log + chunk).slice(-500000);});
    child.once('error', () => fail(Error('Cannot run xcodebuild.')));
    child.once('close',code => {
      currentChild = undefined;
      if (code !== 0) {
        if (pairInvite) {
          // XCUITest activities can include the invitation or keyboard events.
          // Return only source line numbers. The scratch bundle is removed below.
          const lines = [...log.matchAll(/ProjectUITests\.swift:(\d{1,5}):.*error:/g)].map(m => m[1]);
          if (lines.length) inviteStage += ' (ProjectUITests.swift line ' + lines.at(-1) + ')';
          if (isolated?.stage) inviteStage += ', listener ' + isolated.stage();
          return fail(Error('Invitation test failed.'));
        }
        const lines = log.split('\n').filter(l => /error:|failed during|Failed to|fatal error|Testing failed/i.test(l));
        const safe = lines.slice(-12).join('\n').replaceAll(root,'<temporary>').replace(/https?:\/\/[^\s]+|\d+\.\d+\.\d+\.\d+|\b\d{8}\b|[a-zA-Z0-9_-]{40,}/g,'<redacted>');
        fail(Error(operation + ' failed. ' + safe));
      } else if (operation === 'test-without-building' && selections.some(target => {
        const name = target.split('/').at(-1);
        return !new RegExp('Test Case .*' + name + '.*passed','i').test(log)
          || new RegExp('Test Case .*' + name + '.*skipped','i').test(log);
      })) {
        fail(Error('An opt-in test did not run. Check the simulator test container.'));
      } else done();
    });
  });
}

try {
  console.log('Building the iPhone target in an isolated test bundle…');
  mkdirSync(ios);
  for (const name of ['Config','Display','Tests','UITests']) cpSync('../ios/' + name,join(ios,name),{recursive:true});
  symlinkSync(resolve('../ios/Frameworks'),join(ios,'Frameworks'),'dir');
  const spec = readFileSync('../ios/project.yml','utf8').replaceAll('app.codexdisplay',bundle);
  writeFileSync(join(ios,'project.yml'),spec);
  run('xcodegen','generate','--spec',join(ios,'project.yml'));
  inviteStage = 'building';
  await xcode('build-for-testing');
  inviteStage = 'installing';
  const app = join(data,'Build/Products/Debug-iphonesimulator/CodexDisplay.app');
  if (run('plutil','-extract','CFBundleIdentifier','raw',join(app,'Info.plist')) !== bundle) {
    throw Error('Unexpected test app identifier. Nothing was installed.');
  }
  booted = target.state === 'Shutdown';
  simctl('bootstatus',target.udid,'-b');
  simctl('install',target.udid,app);
  installed = true;
  const docs = join(simctl('get_app_container',target.udid,bundle,'data'),'Documents');
  mkdirSync(docs,{recursive:true});
  fixture = pairInvite ? join(ios,'UITests','.testPairInvite')
    : voiceReplies ? join(docs,'.testVoice')
    : join(docs,gateway ? '.testGateway' : recovery ? '.testRecovery' : cameraSwitch ? '.testSwitch' : '.testPair');
  mkdirSync(project);
  cpSync('demo/Welcome.md',join(project,'Welcome.md'));
  const args = ['src/main.ts','--project',project,'--pair-file',codeFile,'--port',values.port];
  if (voiceReplies) args.push('--threads-only','--voice-replies');
  if (gateway) {
    const {startGatewayTest} = await import('../live/test-gateway.mjs');
    gatewayTest = await startGatewayTest(join(root,'gateway'), values['live-gateway'] ? 8791 : 0);
    if (values['live-gateway']) args.push('--live-proxy');
  }
  if (values.tailnet) args.push('--tailnet');
  else if (values.lan !== undefined || gateway) args.push('--lan',values.lan ?? 'auto');
  let address;
  if (pairInvite) {
    inviteStage = 'starting the temporary Tailscale listener';
    const {startInviteBridge} = await import('./test/pair-invite.ts');
    isolated = await startInviteBridge(project,+values.port);
    address = isolated.address;
  } else if (recovery || liveTask || gatewayOnly || outage || cameraSwitch) {
    const {startTestBridge} = await import('./test/ios-bridge.mjs');
    isolated = await startTestBridge({directory:project, codeFile, port:+values.port,
      brokerPort:gatewayTest?.brokerPort, gatewayOnly, phoneMode:outage, cameraSwitch});
    address = isolated.address;
  } else {
    mac = spawn(process.execPath,args,{stdio:['ignore','pipe','ignore']});
    let output = '';
    mac.stdout.on('data',chunk => {output += chunk;});
    for (let n=0;n<200 && mac.exitCode === null && (!existsSync(codeFile) || !output.includes('One-use code'));n++) await wait(50);
    address = output.split('\n').find(l => /^https?:\/\//.test(l));
    if (mac.exitCode !== null || !address || !existsSync(codeFile)) throw Error('Cannot start isolated bridge. Check network, address and port.');
  }
  if (values.tailnet) {
    const {tailnetAddress} = await import('./src/lan.ts');
    const endpoint = new URL(address);
    if (endpoint.origin !== 'https://' + tailnetAddress() + ':' + values.port || !/^#[0-9a-f]{64}$/.test(endpoint.hash)) {
      throw Error('The isolated bridge is missing the pinned Tailscale address.');
    }
  }
  const code = pairInvite ? isolated.code : readFileSync(codeFile,'utf8');
  if (!/^\d{8}$/.test(code)) throw Error('Invalid pairing fixture.');
  let extra = gatewayTest?.fixture;
  if (voiceReplies) {
    const {voiceFixture} = await import('./test/voice-fixture.mjs');
    voice = voiceFixture(project);
    console.log('Seeding a disposable Codex conversation for a pinned iOS voice reply…');
    extra = await voice.seed();
  }
  if (pairInvite) {
    inviteStage = 'decoding the rendered terminal QR';
    const swift = (file, input) => execFileSync('/usr/bin/swift',[file], {
      input, encoding:'utf8', stdio:'pipe', timeout:30000, maxBuffer:16384,
    });
    // Preserve the quiet zone at both edges, including trailing spaces.
    const rows = swift('src/invite.swift',isolated.invitation);
    const invitation = swift('test/read-invite.swift',rows);
    if (invitation !== isolated.invitation) throw Error('Invitation mismatch.');
    extra = {invitation, expiredCode:isolated.expiredCode};
  }
  writeFileSync(fixture, JSON.stringify({code,address,...extra}), {flag:'wx',mode:0o600});
  if (voiceReplies) console.log('Checking on-device review with synthetic speech and one real Codex follow-up…');
  else if (pairInvite) console.log('Checking the address-only invitation, expired code and manual pairing over Tailscale…');
  else if (liveTask) console.log('Testing a reviewed image and transcript with real Codex while local WebRTC continues…');
  else if (gatewayOnly) console.log('Testing pinned Tailscale HTTPS with an isolated gateway, temporary broker and local WebRTC peer…');
  else if (cameraSwitch) console.log('Reading three reviewed frames in one conversation over pinned Tailscale HTTPS…');
  else if (reviewOutage) console.log('Stopping the temporary listener during file review, then checking recovery and decline…');
  else if (outage) console.log('Checking the offline UI and automatic recovery with the temporary listener stopped…');
  else if (recovery) console.log('Testing task and approval response loss with real Codex over pinned Tailscale HTTPS…');
  else if (gateway) console.log('Testing ' + route + ', the local Live gateway and native WebRTC with an in-process provider…');
  else console.log('Testing ' + route +
    (values.ui ? ', real Codex task flow through the iPhone UI…' : ', real Codex image analysis, DAT sample, reconnect, review, cancel and revoke…'));
  inviteStage = 'running the invitation UI';
  for (const target of targets) await xcode('test-without-building', [target]);
  inviteStage = 'checking fixture removal';
  const files = readdirSync(project).filter(f => /^CodexDisplay-.*\.md$/.test(f));
  if (existsSync(codeFile) || existsSync(fixture)) throw Error('The pairing fixture was not consumed.');
  inviteStage = 'verifying the request sequence and project';
  isolated?.verify();
  if (voiceReplies) {
    await voice.verify();
    if (readdirSync(project).length !== 1 || !readFileSync(join(project,'Welcome.md')).equals(readFileSync('demo/Welcome.md'))) {
      throw Error('Voice reply changed the temporary Demo.');
    }
    await voice.archive();
    console.log('PASS: pinned iOS pairing, silent review, one saved reply, retained context, revocation and archive.');
  } else if (pairInvite) {
    console.log('PASS: terminal QR decoded, expired code rejected, manual pairing, relaunch, revocation and unchanged Demo. No tasks.');
  } else if (cameraSwitch) {
    if (readdirSync(project).length !== 1 || !readFileSync(join(project,'Welcome.md')).equals(readFileSync('demo/Welcome.md'))) {
      throw Error('Camera switching changed the temporary Demo.');
    }
    console.log('PASS: three distinct reviewed images, phone to mock DAT to phone, current answers, unchanged Demo and revocation.');
  } else if (gateway) {
    gatewayTest.verify();
    if (files.length) throw Error('Unexpected draft during Live test.');
    console.log(liveTask ? 'PASS: one reviewed image request to real Codex during local WebRTC, reply and revocation.'
      : gatewayOnly ? 'PASS: isolated gateway, one native offer, mock DAT video, confirmed close, revocation and unchanged Demo. No tasks.'
      : 'PASS: one authorized native offer, pinned Mac proxy, two WebRTC peers, DAT video and confirmed close.');
  } else if (outage) {
    if (files.length || !(isolated.outageMs >= 21000)) throw Error('The outage or project checks were incomplete.');
    console.log(reviewOutage
      ? 'PASS: UI hid the open review, reopened it on tap and declined once after ' + isolated.outageMs + ' ms offline.'
      : 'PASS: UI recovered the original answer without resubmission after ' + isolated.outageMs + ' ms offline.');
  } else if (recovery) {
    console.log('PASS: lost task response, failed first approval, lost save response, offline check and exactly one verified draft.');
  } else if (files.length !== 1 || !/jacket/i.test(readFileSync(join(project, files[0]),'utf8'))) {
    throw Error('The integration did not consume both credentials and produce exactly one test draft.');
  } else {
    console.log('PASS: the simulator and Mac bridge completed the full task flow. One reviewed draft verified.');
  }
} catch (error) {
  // Suppress command paths, private IPs and network error payloads from failed children.
  if (pairInvite) console.error('Invitation check failed during ' + inviteStage + '.');
  else console.error(error?.cmd ? 'Local tool failed. Check Xcode, xcodegen, simulator and dependencies.' : error.message);
  process.exitCode = 1;
} finally {
  await archiveVoice();
  cleanup();
}
