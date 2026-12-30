import { spawnSync, type SpawnSyncOptionsWithStringEncoding } from 'node:child_process';
import { X509Certificate, createHash } from 'node:crypto';
import { mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { isIPv4 } from 'node:net';
import { networkInterfaces, tmpdir } from 'node:os';
import { delimiter, isAbsolute, join } from 'node:path';

export function privateAddress(ip: string) {
  return isIPv4(ip) && /^(?:10\.|192\.168\.|172\.(?:1[6-9]|2\d|3[01])\.)/.test(ip);
}

export function lanAddress(arg: string, interfaces = networkInterfaces()) {
  const addresses = Object.entries(interfaces).flatMap(([name, items]) =>
    (items ?? []).filter(i => !i.internal && privateAddress(i.address)).map(i => ({name,ip:i.address})));
  if (arg === 'auto') {
    const candidates = addresses.filter(item => /^en\d+$/.test(item.name));
    if (candidates.length === 1) return candidates[0].ip;
  } else if (addresses.some(item => item.ip === arg)) return arg;
  throw Error('Specify one assigned, private IPv4 address (10.x, 172.16–31.x, or 192.168.x) with --lan.');
}

export function tailnetIPv4(ip: string) {
  return isIPv4(ip) && /^100\.(?:6[4-9]|[7-9]\d|1[01]\d|12[0-7])\./.test(ip);
}

type StatusRunner = (file: string, args: string[], options: SpawnSyncOptionsWithStringEncoding) =>
  { status: number | null; stdout: string; error?: NodeJS.ErrnoException };

// A CGNAT address alone can belong to an ISP or a different VPN. Ask the local
// daemon for this node's addresses only, then check the actual interface list.
export function tailnetAddress(run: StatusRunner = spawnSync, interfaces = networkInterfaces()) {
  const args = ['status','--json','--peers=false'];
  const options: SpawnSyncOptionsWithStringEncoding = {
    encoding:'utf8',shell:false,stdio:['ignore','pipe','ignore'],timeout:5000,maxBuffer:512*1024,
    env:{
      HOME:process.env.HOME, USER:process.env.USER, TAILSCALE_BE_CLI:'1',
      PATH:(process.env.PATH ?? '').split(delimiter).filter(isAbsolute).join(delimiter),
    },
  };
  let result = run('/Applications/Tailscale.app/Contents/MacOS/Tailscale',args,options);
  if (result.error?.code === 'ENOENT') result = run('tailscale',args,options);
  if (result.error || result.status !== 0) {
    throw Error('Cannot read Tailscale status. Install and open Tailscale on the Mac, then sign in and connect.');
  }
  // Do not include raw output or parser errors. Status can contain account information.
  let status: {BackendState?: unknown; HaveNodeKey?: unknown; TailscaleIPs?: unknown} | null;
  try { status = JSON.parse(result.stdout); }
  catch { throw Error('Could not read the local Tailscale status. Check the Tailscale CLI version.'); }
  if (status?.BackendState !== 'Running' || status.HaveNodeKey === false) {
    throw Error('Tailscale is not connected. Sign in and connect on the Mac, then try again.');
  }
  const ips = Array.isArray(status.TailscaleIPs) ? status.TailscaleIPs : [];
  const addresses = ips.filter((ip): ip is string => typeof ip === 'string' && tailnetIPv4(ip));
  if (addresses.length !== 1 || !Object.values(interfaces).some(items =>
    items?.some(item => !item.internal && item.address === addresses[0]))) {
    throw Error('Tailscale must assign this Mac one local IPv4 address in 100.64.0.0/10.');
  }
  return addresses[0];
}

// Ephemeral per-process certificate. A server restart requires fresh local
// pairing, so the private key does not need to survive a process restart.
export function lanCertificate(ip: string, mode: 'lan' | 'tailnet' = 'lan') {
  if (mode === 'tailnet' ? !tailnetIPv4(ip) : !privateAddress(ip)) throw Error('Expected a private IPv4 address.');
  const dir = mkdtempSync(join(tmpdir(), 'cv-cert-'));
  const keyFile = join(dir, 'key.pem');
  try {
    const result = spawnSync('/usr/bin/openssl', [
      'req','-x509','-newkey','rsa:2048','-keyout',keyFile,'-nodes','-batch','-days','14','-sha256',
      '-subj','/CN=' + ip,
      '-addext','subjectAltName=IP:' + ip,
      '-addext','extendedKeyUsage=serverAuth',
      '-addext','keyUsage=critical,digitalSignature,keyEncipherment',
      '-addext','basicConstraints=critical,CA:FALSE',
    ], {timeout:12000});
    if (result.status !== 0) throw Error('Could not create a local TLS certificate with /usr/bin/openssl.');
    const cert = result.stdout;
    const fingerprint = createHash('sha256').update(new X509Certificate(cert).raw).digest('hex');
    return {cert, key:readFileSync(keyFile), fingerprint};
  } finally {
    rmSync(dir, {recursive:true, force:true});
  }
}
