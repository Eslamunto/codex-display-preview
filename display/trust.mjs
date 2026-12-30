// One Mac-local grant, outside the checkout. Never persist a session bearer,
// conversation, pairing digits or a browser-supplied project path.
import {lstatSync,mkdirSync,readFileSync,unlinkSync,writeFileSync} from 'node:fs';
import {join} from 'node:path';
import {homedir} from 'node:os';

// Keep one trust store, including after revocation on a pre-rename install.
export function trustDirectory(home=homedir()) {
  const support=join(home,'Library','Application Support');
  const previous=join(support,'Codex Vision','Display Relay');
  return lstatSync(previous,{throwIfNoEntry:false}) ? previous : join(support,'Codex Display','Display Relay');
}

export const week=7*86400000;
export function trustStore(dir,now) {
  const file=join(dir,'device.json');
  let active;
  function check(path,folder) {
    const s=lstatSync(path);
    if (s.uid!==process.getuid() || (s.mode&0o077) ||
        !(folder?s.isDirectory():s.isFile() && s.nlink===1)) throw Error('Unsafe Display trust location');
  }
  function forget() {
    active=undefined;
    try { check(dir,true); unlinkSync(file); }
    catch(error) { if (error.code!=='ENOENT') throw error; }
  }
  function load(origin) {
    try {
      check(dir,true);
      check(file,false);
      const data=JSON.parse(readFileSync(file,'utf8'));
      if (data.origin!==origin || !['browse','reply'].includes(data.mode) ||
          !Number.isSafeInteger(data.created) || now()<data.created || now()>=data.created+week ||
          typeof data.secret!=='string' || Buffer.from(data.secret,'base64').length!==32) {
        forget();
        return;
      }
      active=data;
    } catch(error) { if (error.code!=='ENOENT') throw Error('Cannot read device trust.'); }
  }
  function save(data) {
    mkdirSync(dir,{recursive:true,mode:0o700});
    check(dir,true);
    writeFileSync(file,JSON.stringify(data),{mode:0o600,flag:'wx'});
    active=data;
  }
  function current() {
    if (active && (now()<active.created || now()>=active.created+week)) return undefined;
    return active;
  }
  return {load,save,current,forget};
}
