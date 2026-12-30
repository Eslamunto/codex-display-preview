import { inspectCodex } from './codex.ts';
import { SafeError } from './types.ts';

try {
  const info = await inspectCodex();
  console.log('Codex ready. Default vision model:', info.model);
  console.log('Image-capable models:', info.models.join(', '));
  console.log('Project tools:', info.enabledProjectTools.join(', '));
  console.log('Host integrations disabled:', info.disabledServers);
  console.log('Host skills excluded:', info.configuredSkills.length);
  if (process.argv.includes('--list-skills')) console.log(info.configuredSkills.join('\n'));
} catch (e) {
  console.error(e instanceof SafeError ? e.message : 'Could not verify Codex. Check the CLI installation and sign-in.');
  process.exitCode = 1;
}
