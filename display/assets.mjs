import {readFileSync} from 'node:fs';
import {createHash} from 'node:crypto';
import {files} from './server.mjs';

// Snapshot a complete release at launch. The Mac checks the public origin
// before each private pairing. This cannot attest a particular browser.
export function release({demoOnly=false}={}) {
  const assets=new Map();
  for (const path of files.keys()) {
    if (path!=='/') assets.set(path,readFileSync(new URL('./public'+path,import.meta.url)));
  }
  if (demoOnly) {
    // Give the temporary shortcut a distinct name before calculating integrity hashes.
    for (const path of ['/index.html','/.well-known/meta-wearables-manifest.json','/app.js']) {
      assets.set(path,Buffer.from(assets.get(path).toString()
        .replaceAll('Codex Display','Display Demo')
        .replace('On the Mac use B to browse, T to reply or P for Demo. TT for 7 days only if listed.', 'In Display Demo on the Mac, type P.')));
    }
  }
  const integrity=path=>'sha384-'+createHash('sha384').update(assets.get(path)).digest('base64');
  const html=Buffer.from(assets.get('/index.html').toString()
    .replace('src="./app.js"','src="./app.js" integrity="'+integrity('/app.js')+'"')
    .replace('href="./display.css"','href="./display.css" integrity="'+integrity('/display.css')+'"'));
  assets.set('/',html);
  assets.set('/index.html',html);
  async function verify(origin,request=fetch) {
    const signal=AbortSignal.timeout(12000);
    await Promise.all(Array.from(assets,async ([path,bytes])=>{
      const response=await request(origin+path,{signal,credentials:'omit',cache:'no-store',redirect:'error'});
      if (response.status!==200 || !response.body) throw Error();
      let offset=0;
      for await (const chunk of response.body) {
        if (!bytes.subarray(offset,offset+chunk.length).equals(chunk)) throw Error();
        offset+=chunk.length;
      }
      if (offset!==bytes.length) throw Error();
    }));
  }
  return {assets,verify};
}
