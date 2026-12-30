// Launched only by scripts/test-iphone.py. A pipe ties the temporary service
// lifetime to that harness. Its exit status checks the server-side counters.
import { startTestBridge } from './ios-bridge.mjs';

const [, , directory, codeFile, mode = 'ask'] = process.argv;
if (!['ask','draft','restart','outage','review-outage'].includes(mode)) throw Error('Unknown iPhone test.');
const bridge = await startTestBridge({directory, codeFile, port:18787, phoneMode:mode});
for (const signal of ['SIGINT','SIGTERM']) process.once(signal, () => {
  bridge.close();
  process.exit(1);
});
try {
  console.log(bridge.address);
  process.stdin.setEncoding('utf8');
  let command = '';
  for await (const chunk of process.stdin) {
    command += chunk;
    if (command.length > 16) throw Error('Unexpected control message.');
    if (mode === 'restart' && command.startsWith('resume\n')) {
      bridge.resume();
      command = command.slice('resume\n'.length);
      console.log('RESUMED');
    }
  }
  if (command !== 'verify') throw Error('Physical test interrupted.');
  bridge.verify();
  if (mode === 'outage') console.log('OUTAGE_MS=' + bridge.outageMs);
  if (mode === 'review-outage') console.log('REVIEW_OUTAGE_MS=' + bridge.outageMs);
} finally {
  bridge.close();
}
