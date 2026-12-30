import { createInterface } from 'node:readline';
import type { Readable } from 'node:stream';

type Commands = {
  pair: () => void;
  revoke: () => void;
  quit: () => void;
  usb?: () => Promise<boolean>;
  send?: (message: 'copy-live-token') => void;
};

// Only the foreground terminal owns these commands. The HTTP API cannot
// ask the parent launcher to place a device credential on the clipboard.
export function bridgeCommands(input: Readable, commands: Commands, print = console.log) {
  print('Commands: pair (new code), ' + (commands.usb ? 'usb (send address), ' : '') + 'revoke (disconnect), ' +
    (commands.send ? 'copy (Live device token), ' : '') + 'quit.');
  createInterface({input}).on('line', text => {
    switch (text.trim()) {
      case 'pair':
        try { commands.pair(); } catch { print('Revoke any paired phone first and check the pairing file path.'); }
        break;
      case 'revoke': commands.revoke(); print('Device revoked and sessions cleared.'); break;
      case 'usb':
        void commands.usb?.().then(sent => print(sent
          ? 'Address sent. Check the fingerprint and enter the code on the iPhone.'
          : 'Connect and unlock one trusted iPhone with Codex Display installed, or scan the QR.'));
        break;
      case 'copy': commands.send?.('copy-live-token'); break;
      case 'quit': commands.quit(); break;
    }
  });
}
