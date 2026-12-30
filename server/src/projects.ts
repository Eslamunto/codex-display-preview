import {
  closeSync, constants, fstatSync, fsyncSync, lstatSync, openSync, readFileSync, readSync,
  readdirSync, realpathSync, writeFileSync,
} from 'node:fs';
import { basename, dirname, isAbsolute, join, relative, sep } from 'node:path';
import { homedir } from 'node:os';

export type Project = { id: string; name: string; root: string; device: number; inode: number };

export function project(id: string, path: string, name?: string): Project {
  const root = realpathSync(path);
  const stat = lstatSync(root);
  if (!stat.isDirectory() || root === '/' || root === homedir()) throw Error('Select a dedicated project directory.');
  return { id, root, name: name ?? basename(root), device: stat.dev, inode: stat.ino };
}

function checkRoot(p: Project) {
  const stat = lstatSync(p.root);
  if (!stat.isDirectory() || stat.dev !== p.device || stat.ino !== p.inode || realpathSync(p.root) !== p.root) {
    throw Error('Project unavailable');
  }
}

// Project tools traverse descendants. A nested project's files would also
// be available in its parent's thread. Compare filesystem identities to
// cover aliases and case-insensitive volumes without rejecting siblings.
export function validateProjectRoots(projects: readonly Project[]) {
  if (new Set(projects.map(p => p.id)).size !== projects.length) throw Error('Choose distinct project IDs.');
  const roots = new Set<string>();
  const overlap = 'Choose separate project folders. A folder cannot contain another project.';
  for (const p of projects) {
    checkRoot(p);
    const id = p.device + ':' + p.inode;
    if (roots.has(id)) throw Error(overlap);
    roots.add(id);
  }
  for (const {root} of projects) {
    for (let path = dirname(root); path !== dirname(path); path = dirname(path)) {
      const parent = lstatSync(path);
      if (roots.has(parent.dev + ':' + parent.ino)) throw Error(overlap);
    }
  }
}

const excluded = /^(?:node_modules|vendor|target|dist|DerivedData|build|coverage|Pods|__pycache__|venv|Secrets?)(?:$|\.)/i;
const allowed = /\.(?:txt|md|mdx|rst|csv|swift|m|mm|h|kt|java|cs|go|rs|py|rb|c|cpp|ts|tsx|js|jsx|html|css|sql|sh)$/i;
const sensitive = /(?:password|credential|token|secret|private[-_]?key|(?:^|\W)auth(?:\W|$)|^Codex(?:Display|Vision)-)/i;
const MAX_BYTES = 128 * 1024;

// Files are resolved by the bridge, not by the model's host environment. Never
// follow symlinks or expose hidden directories, credentials or arbitrary paths.
export function listFiles(p: Project): string[] {
  checkRoot(p);
  const files: string[] = [];
  let left = 5000;
  function visit(path: string, depth: number) {
    if (depth > 8 || left < 1) return;
    for (const entry of readdirSync(path, { withFileTypes: true })) {
      if (--left < 0 || files.length === 800) break;
      if (entry.name.startsWith('.') || excluded.test(entry.name) || sensitive.test(entry.name)) continue;
      const child = join(path, entry.name);
      if (entry.isDirectory()) visit(child, depth + 1);
      else if (entry.isFile() && allowed.test(entry.name)) {
        const stat = lstatSync(child);
        if (stat.size <= MAX_BYTES && stat.nlink === 1) files.push(relative(p.root, child));
      }
    }
  }
  visit(p.root, 0);
  return files;
}

export function readProjectFile(p: Project, path: string) {
  if (isAbsolute(path) || path.split(sep).some(part => !part || part.startsWith('.') || excluded.test(part) || sensitive.test(part))
    || !allowed.test(path)) throw Error('Unavailable file');
  checkRoot(p);
  const full = join(p.root, path);
  if (realpathSync(full) !== full) throw Error('Unavailable file');
  const fd = openSync(full, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
  try {
    const stat = fstatSync(fd);
    if (!stat.isFile() || stat.nlink !== 1 || stat.size > MAX_BYTES || realpathSync(full) !== full || lstatSync(full).ino !== stat.ino) {
      throw Error('Unavailable file');
    }
    const buffer = Buffer.alloc(stat.size);
    const bytes = readSync(fd, buffer);
    if (buffer.includes(0)) throw Error('Invalid text');
    return buffer.toString('utf8', 0, bytes);
  } finally { closeSync(fd); }
}

// One flat filename in a preselected directory. No client- or model-selected
// destination, directory creation, existing file replacement or second write.
export function saveDraft(p: Project, id: string, text: string, legacy = false) {
  checkRoot(p);
  const path = join(p.root, draftName(id,legacy));
  const fd = openSync(path, constants.O_CREAT | constants.O_EXCL | constants.O_RDWR | constants.O_NOFOLLOW, 0o600);
  try {
    writeFileSync(fd, text, 'utf8');
    fsyncSync(fd);
    const file = fstatSync(fd);
    const target = lstatSync(path);
    if (!target.isFile() || file.dev !== target.dev || file.ino !== target.ino || file.nlink !== 1 || readFileSync(path, 'utf8') !== text) {
      throw Error('Could not verify draft');
    }
  } finally { closeSync(fd); }
}

export function draftName(id: string, legacy = false) {
  if (!/^[0-9a-f-]{36}$/i.test(id)) throw Error('Invalid task ID');
  return (legacy ? 'CodexVision-' : 'CodexDisplay-') + id + '.md';
}
