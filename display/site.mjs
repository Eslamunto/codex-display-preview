import {readFileSync,mkdirSync,mkdtempSync,writeFileSync} from 'node:fs';
import {dirname,join} from 'node:path';
import {tmpdir} from 'node:os';
import {release} from './assets.mjs';

export function validateHosting({site,upstream}) {
  if (typeof site!=='string' || typeof upstream!=='string' ||
      !/^https:\/\/[a-z0-9-]+\.vercel\.app$/.test(site) ||
      !/^https:\/\/[a-z0-9-]+\.(ngrok-free\.(dev|app)|ngrok\.(dev|app|io))$/.test(upstream))
    throw Error('Expected exact Vercel and ngrok HTTPS origins without paths.');
  return {site,upstream};
}

export function hostingConfig() {
  try {
    return validateHosting(JSON.parse(readFileSync(new URL('../.private/display.json',import.meta.url),'utf8')));
  } catch(error) {
    if (error.code==='ENOENT') return undefined;
    throw Error('Invalid private Display configuration.');
  }
}

// Stage a new directory outside the checkout. No Mac files or Git connection.
export function stage(config) {
  const {upstream}=validateHosting(config);
  const dir=mkdtempSync(join(tmpdir(),'display-site-'));
  for (const [path,data] of release().assets) {
    if (path==='/') continue;
    const file=join(dir,path);
    mkdirSync(dirname(file),{recursive:true});
    writeFileSync(file,data);
  }
  const headers={
    'Cache-Control':'no-store',
    'X-Content-Type-Options':'nosniff',
    'Referrer-Policy':'no-referrer',
    'Permissions-Policy':'camera=(), microphone=(), geolocation=()',
    'Content-Security-Policy':"default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self'; connect-src 'self'; frame-ancestors 'none'; object-src 'none'; base-uri 'none'; form-action 'none'; worker-src 'none'"
  };
  writeFileSync(join(dir,'vercel.json'),JSON.stringify({
    framework:null,
    headers:[{source:'/(.*)',headers:Object.entries(headers).map(([key,value])=>({key,value}))}],
    rewrites:['/offer','/exchange'].map(source=>({source,destination:upstream+source}))
  },null,2));
  return dir;
}
if (import.meta.main) {
  let config;
  try {
    config=hostingConfig();
    if (!config) throw Error('Missing hosting configuration.');
  } catch (error) {
    console.error(error.message+' Set site and upstream in .private/display.json. See “Stable glasses shortcut” in docs/standalone.md.');
    process.exitCode=1;
  }
  if (config) console.log(stage(config));
}
