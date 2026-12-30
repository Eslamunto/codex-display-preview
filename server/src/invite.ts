import { privateAddress, tailnetIPv4 } from './lan.ts';
import { phoneScheme } from './phone.ts';

// The terminal QR and Xcode handoff both carry the address and pin only.
export function pairingInvitation(address: string, threads = false, replies = false, legacy = false): string | undefined {
  const match = /^https:\/\/([\d.]+):([1-9]\d{3,4})#[a-f0-9]{64}$/.exec(address);
  if (!match || Number(match[2]) < 1024 || Number(match[2]) > 65535 ||
      !(privateAddress(match[1]) || tailnetIPv4(match[1]))) return;
  const mode = replies ? 'replies' : threads ? 'threads' : 'pair';
  return phoneScheme(legacy) + '://' + mode + '?address=' + encodeURIComponent(address);
}
