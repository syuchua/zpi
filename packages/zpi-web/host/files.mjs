// Local, single-user editor. The browser never supplies an absolute path or a Git command.
import { constants, closeSync, fstatSync, fsyncSync, lstatSync, openSync, opendirSync,
  readSync, realpathSync, renameSync, unlinkSync, writeFileSync } from 'node:fs';
import { execFile } from 'node:child_process';
import { createHash, randomUUID } from 'node:crypto';
import { dirname, join } from 'node:path';
import { promisify } from 'node:util';

export class WebError extends Error {
  constructor(message, status = 400) { super(message); this.status = status; }
}

const maxFile = 256 * 1024;
const maxItems = 500;
const digest = bytes => createHash('sha256').update(bytes).digest('hex');
const safeName = name => name && !name.startsWith('.') && !/[\\/:\x00-\x1f\x7f]/.test(name)
  && !/^(node_modules|zig-out|id_rsa|id_ed25519)$|\.(pem|key|pfx|p12)$/i.test(name);
function validate(path) {
  if (typeof path !== 'string' || path.length > 2048 || !path.split('/').every(safeName)) {
    throw new WebError('Choose a visible path inside this workspace.');
  }
}

function decode(bytes) {
  if (bytes.includes(0)) throw new WebError('Binary file.');
  try { return new TextDecoder('utf-8', { fatal: true, ignoreBOM: true }).decode(bytes); }
  catch { throw new WebError('Only UTF-8 text files are supported.'); }
}

export function workspaceFiles(root, edit) {
  function directory(path) {
    if (realpathSync(root) !== root) throw new WebError('Workspace moved. Restart the bridge.');
    if (path === '') return root;
    validate(path);
    let dir = root;
    for (const name of path.split('/')) {
      dir = join(dir, name);
      if (!lstatSync(dir).isDirectory()) throw new WebError('Directory links are disabled.');
    }
    if (realpathSync(dir) !== dir) throw new WebError('Directory changed.');
    return dir;
  }

  function location(path) {
    validate(path);
    const names = path.split('/');
    const name = names.pop();
    return join(directory(names.join('/')), name);
  }

  function list(path) {
    const dir = opendirSync(directory(path));
    const entries = [];
    try {
      for (let item; (item = dir.readSync()) && entries.length <= maxItems;) {
        if (!safeName(item.name) || !(item.isDirectory() || item.isFile())) continue;
        entries.push({ name: item.name, folder: item.isDirectory() });
      }
    } finally { dir.closeSync(); }
    entries.sort((a, b) => b.folder - a.folder || a.name.localeCompare(b.name));
    return { entries: entries.slice(0, maxItems), more: entries.length > maxItems };
  }

  function read(path) {
    const file = location(path);
    const info = lstatSync(file);
    if (!info.isFile() || info.nlink !== 1) throw new WebError('Expected a regular file without links.');
    const fd = openSync(file, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
    try {
      const stat = fstatSync(fd);
      if (info.dev !== stat.dev || info.ino !== stat.ino || !stat.isFile() || stat.nlink !== 1 || realpathSync(file) !== file) throw new WebError('Expected a regular file without links.');
      if (stat.size > maxFile) throw new WebError('File exceeds 256 KiB.');
      const data = Buffer.alloc(stat.size);
      if (readSync(fd, data) !== stat.size) throw new WebError('File changed. Reload it.', 409);
      return { text: decode(data), version: digest(data), mode: stat.mode & 0o777 };
    } finally { closeSync(fd); }
  }

  function save({ path, text, version }) {
    if (!edit) throw new WebError('The file panel is read-only.', 403);
    if (typeof text !== 'string' || text.includes('\0') || Buffer.byteLength(text) > maxFile) {
      throw new WebError('Expected UTF-8 text up to 256 KiB.');
    }
    const file = location(path);
    const create = version === null;
    const before = create ? null : read(path);
    if (!create && version !== before.version) throw new WebError('File changed on disk. Reload before saving.', 409);
    const temp = create ? file : join(dirname(file), '.zpi-' + randomUUID());
    const fd = openSync(temp, 'wx', before?.mode ?? 0o600);
    try {
      writeFileSync(fd, text);
      fsyncSync(fd);
      if (!create) {
        if (read(path).version !== version) throw new WebError('File changed on disk.', 409);
        renameSync(temp, file);
      }
    } catch (error) {
      try { unlinkSync(temp); } catch {}
      throw error;
    } finally { closeSync(fd); }
    return { version: digest(text) };
  }

  async function git(args) {
    try {
      const { stdout } = await promisify(execFile)('git', [
        '--no-pager', '--no-optional-locks', '--literal-pathspecs', '-c', 'core.fsmonitor=false', ...args,
      ], { cwd: root, timeout: 5000, maxBuffer: 1024 * 1024, encoding: 'buffer',
        env: { PATH: process.env.PATH, GIT_TERMINAL_PROMPT: '0', GIT_CONFIG_NOSYSTEM: '1',
          GIT_CONFIG_GLOBAL: '/dev/null', GIT_NO_LAZY_FETCH: '1' } });
      return decodeGit(stdout);
    } catch { throw new WebError('Git unavailable, outside a repository or output exceeds 1 MiB.'); }
  }

  async function changes() {
    const raw = await git(['status', '--porcelain=v1', '--no-renames', '-z', '--untracked-files=all', '--', '.']);
    const prefix = (await git(['rev-parse', '--show-prefix'])).replace(/\n$/, '');
    const items = [];
    for (const record of raw.split('\0')) {
      const name = record.slice(3);
      if (!name.startsWith(prefix)) continue;
      const path = name.slice(prefix.length);
      try { validate(path); } catch { continue; }
      items.push({ path, status: record.slice(0, 2).trim() });
    }
    return { entries: items.slice(0, maxItems), more: items.length > maxItems };
  }

  async function patch(path) {
    validate(path);
    const item = (await changes()).entries.find(entry => entry.path === path);
    if (!item) throw new WebError('Change no longer available. Refresh the list.');
    if (!item.status.includes('D')) {
      const info = lstatSync(location(path));
      if (!info.isFile() || info.nlink !== 1) throw new WebError('Only regular file diffs are available.');
    }
    if (item.status === '??' || item.status.startsWith('A')) {
      const { text } = read(path);
      const lines = text ? text.replace(/\n$/, '').split('\n') : [];
      return { patch: ['--- /dev/null', '+++ b/' + path, '@@ -0,0 +1,' + lines.length + ' @@',
        ...lines.map(line => '+' + line)].join('\n') };
    }
    const patch = await git(['diff', '--relative', '--no-ext-diff', '--no-textconv', '--no-renames',
      '--no-color', 'HEAD', '--', path]);
    return { patch };
  }

  return { list, read, save, changes, patch };
}

function decodeGit(bytes) {
  return new TextDecoder('utf-8', { fatal: true }).decode(bytes);
}
