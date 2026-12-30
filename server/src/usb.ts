import { execFile } from 'node:child_process';
import { promisify } from 'node:util';
import { pairingInvitation } from './invite.ts';
import { defaultPhone } from './phone.ts';

type Phone = {
  identifier?: string;
  properties?: {
    connection?: { state?: string; pairingState?: string; transportType?: string };
    hardware?: { productFamily?: string; fidelity?: string };
  };
};

async function deviceControl(args: string[]): Promise<{devices?: Phone[]; process?: object}> {
  const {stdout} = await promisify(execFile)('/usr/bin/xcrun',
    ['devicectl',...args,'--quiet','--timeout','15','--json-output','-'], {timeout:20000,maxBuffer:4194304});
  return JSON.parse(stdout).result;
}

// Xcode can deliver the same invitation as Camera without transferring the
// pairing code, touching the clipboard, or terminating an existing app.
export async function sendUSBInvite(address: string, run = deviceControl, threads = false, replies = false, target = defaultPhone) {
  const invite = pairingInvitation(address, threads, replies, target.legacy);
  if (!invite) return false;
  try {
    const {devices} = await run(['list','devices']);
    const phones = devices?.filter(({properties}) => {
      const connection = properties?.connection, hardware = properties?.hardware;
      return hardware?.productFamily === 'iPhone' && hardware.fidelity === 'physical' &&
        connection?.state === 'connected' && connection.pairingState === 'paired' &&
        ['wired','usb'].includes(connection.transportType ?? '');
    });
    const id = phones?.length === 1 && phones[0].identifier;
    if (!id || !/^[A-Fa-f0-9-]{36}$/.test(id)) return false;
    const launched = await run(['device','process','launch','--device',id,
      '--payload-url',invite,target.bundle]);
    return Boolean(launched.process);
  } catch {
    // devicectl output can include device names and identifiers.
    return false;
  }
}
