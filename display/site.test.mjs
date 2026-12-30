import test from 'node:test';
import assert from 'node:assert/strict';
import {spawnSync} from 'node:child_process';
import {copyFileSync,mkdirSync,mkdtempSync,readFileSync,readdirSync,rmSync,writeFileSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {release} from './assets.mjs';
import {validateHosting,stage} from './site.mjs';

const site='https://display-test.vercel.app',upstream='https://display-test.ngrok-free.dev';
test('staging explains missing or invalid hosting settings without printing private details',t=>{
  // Run a separate copy so the CLI can never read a developer's hosting settings.
  const root=mkdtempSync(join(tmpdir(),'display-cli-'));
  t.after(()=>rmSync(root,{recursive:true,force:true}));
  mkdirSync(join(root,'display'));
  copyFileSync(new URL('./site.mjs',import.meta.url),join(root,'display/site.mjs'));
  writeFileSync(join(root,'display/assets.mjs'),'export {release} from '+JSON.stringify(new URL('./assets.mjs',import.meta.url).href));
  for (const invalid of [false,true]) {
    if (invalid) {
      mkdirSync(join(root,'.private'));
      writeFileSync(join(root,'.private/display.json'),'malformed-configuration');
    }
    const result=spawnSync(process.execPath,['display/site.mjs'],{cwd:root,encoding:'utf8'});
    assert.equal(result.status,1);
    assert.equal(result.stdout,'');
    assert.match(result.stderr,/\.private\/display\.json/);
    assert.match(result.stderr,/docs\/standalone\.md/);
    assert.doesNotMatch(result.stderr,/TypeError|malformed-configuration|\n\s+at /);
    assert.ok(!result.stderr.includes(root));
  }
});
test('hosting only accepts separate exact HTTPS origins',()=>{
  assert.deepEqual(validateHosting({site,upstream}),{site,upstream});
  for (const value of [site+'/',site+'.other.org',site+'?x',[site],site.replace('https','http'),null,upstream])
    assert.throws(()=>validateHosting({site:value,upstream}));
  for (const value of ['http://localhost:8788',upstream+'/api',upstream+'.test',[upstream],site,undefined])
    assert.throws(()=>validateHosting({site,upstream:value}));
});
test('stage just the checked release and two exact encrypted routes',t=>{
  const dir=stage({site,upstream});
  t.after(()=>rmSync(dir,{recursive:true,force:true}));
  const assets=release().assets;
  const entries=readdirSync(dir,{recursive:true,withFileTypes:true}).filter(f=>f.isFile());
  assert.equal(entries.length,assets.size);
  for (const [path,data] of assets) if(path!=='/') assert.deepEqual(readFileSync(join(dir,path)),data);
  const config=JSON.parse(readFileSync(join(dir,'vercel.json')));
  assert.deepEqual(config.rewrites,['/offer','/exchange'].map(source=>({source,destination:upstream+source})));
  const headers=Object.fromEntries(config.headers[0].headers.map(h=>[h.key,h.value]));
  assert.match(headers['Content-Security-Policy'],/connect-src 'self'/);
  assert.match(headers['Cache-Control'],/no-store/);
});
