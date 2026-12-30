import { readFileSync } from 'node:fs';

export const defaultPhone = {bundle:'app.codexdisplay', legacy:false};

// Share the installer's local identity. An older paired app checks both the
// invitation scheme and the exact filename on an approved draft receipt.
export function phoneTarget(file: URL | string = new URL('../../ios/Local.xcconfig',import.meta.url)) {
  let text: string;
  try { text = readFileSync(file,'utf8'); }
  catch (error) {
    if ((error as NodeJS.ErrnoException).code === 'ENOENT') return defaultPhone;
    throw Error('Could not read ios/Local.xcconfig.');
  }
  const settings = new Map<string,string>();
  const invalid = 'Check CODEX_DISPLAY_BUNDLE_ID and CODEX_DISPLAY_LEGACY_CLIENT in ios/Local.xcconfig.';
  for (const line of text.split(/\r?\n/)) {
    const entry = line.split('//')[0].trim();
    if (!/^CODEX_DISPLAY_(BUNDLE_ID|LEGACY_CLIENT)\b/.test(entry)) continue;
    const match = /^(\w+)\s*=\s*(\S+)$/.exec(entry);
    if (!match || settings.has(match[1])) throw Error(invalid);
    settings.set(match[1],match[2]);
  }
  const bundle = settings.get('CODEX_DISPLAY_BUNDLE_ID');
  const mode = settings.get('CODEX_DISPLAY_LEGACY_CLIENT');
  if (!bundle || !/^[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+$/.test(bundle) || (mode && !['YES','NO'].includes(mode))) {
    throw Error(invalid);
  }
  return {bundle, legacy:mode ? mode==='YES' : bundle.endsWith('.codexvision')};
}

export function phoneScheme(legacy: boolean) {
  return legacy ? 'codexvision' : 'codexdisplay';
}
