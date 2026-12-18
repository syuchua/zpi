// Run with Node 24 after zig build. Real stdio RPC, temporary Git repository,
// synthetic model and no provider credentials or external network requests.
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { once } from 'node:events';
import { mkdtempSync, mkdirSync, writeFileSync, readFileSync, rmSync, symlinkSync, existsSync } from 'node:fs';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { setTimeout as pause } from 'node:timers/promises';
import { startBridge } from '../packages/zpi-web/bridge.mjs';

const home = mkdtempSync(join(tmpdir(), 'zpi-web-test-'));
const workspace = join(home, 'project');
mkdirSync(workspace);
const model = createServer(async (req, res) => {
  let body = '';
  for await (const chunk of req) body += chunk;
  const { messages } = JSON.parse(body);
  const last = messages.at(-1);
  const write = last.role === 'user' && last.content.startsWith('write-');
  const delta = write ? {
    tool_calls: [{ index: 0, id: 'call_write', type: 'function', function: {
      name: 'write', arguments: JSON.stringify({ path: last.content + '.txt', content: 'approved' }),
    } }],
  } : { content: '**你好**<b>!' };
  res.writeHead(200, { 'Content-Type': 'text/event-stream' });
  res.write('data: ' + JSON.stringify({ choices: [{ index: 0, delta, finish_reason: write ? 'tool_calls' : 'stop' }] }) + '\n\n');
  res.end('data: [DONE]\n\n');
});
model.listen(0, '127.0.0.1');
await once(model, 'listening');
const options = {
  workspace, binary: resolve(process.argv[2] || 'zig-out/bin/zpi'),
  env: { HOME: home, PATH: process.env.PATH, PI_CODING_AGENT_DIR: join(home, '.zpi/agent'), OPENAI_API_KEY: 'offline' },
  args: ['--no-proxy', '--provider', 'openai', '--model', 'fixture', '--endpoint',
    'http://127.0.0.1:' + model.address().port + '/v1', '--tools', 'write'],
};
let bridge;
function post(name, body = {}, headers = {}, signal = AbortSignal.timeout(10000)) {
  return fetch(bridge.origin + '/api/' + name, {
    method: 'POST', headers: { 'Content-Type': 'application/json', Origin: bridge.origin,
      Authorization: 'Bearer ' + bridge.token, ...headers }, body: JSON.stringify(body), signal,
  });
}
async function api(name, body, status = 200) {
  const response = await post(name, body);
  const data = await response.json();
  assert.equal(response.status, status, name + ' ' + JSON.stringify(data));
  return data;
}
async function turn(text, decision) {
  const controller = new AbortController();
  const response = await post('turn', { text }, {}, AbortSignal.any([controller.signal, AbortSignal.timeout(10000)]));
  assert.equal(response.status, 200);
  const events = [];
  let buffer = '';
  for await (const chunk of response.body.pipeThrough(new TextDecoderStream())) {
    buffer += chunk;
    const lines = buffer.split('\n');
    buffer = lines.pop();
    for (const line of lines) {
      const event = JSON.parse(line);
      events.push(event);
      if (event.type !== 'approval_request') continue;
      assert.equal(event.capability, 'filesystem.write');
      await api('turn', { text: 'busy' }, 409);
      if (decision === 'disconnect') { controller.abort(); return events; }
      if (decision === 'stop') await api('stop');
      else await api('approval', { decision, requestId: event.requestId });
    }
  }
  return events;
}
try {
  const git = (...args) => execFileSync('git', args, { cwd: workspace, env: options.env });
  git('init', '-q');
  mkdirSync(join(workspace, 'src'));
  const path = 'src/a file 中文.txt';
  writeFileSync(join(workspace, path), 'first\nsecond\n');
  git('add', '.');
  git('-c', 'user.name=Test', '-c', 'user.email=test@example.invalid', 'commit', '-qm', 'initial');
  symlinkSync(home, join(workspace, 'link'));
  symlinkSync(join(workspace, path), join(workspace, 'shortcut'));
  bridge = await startBridge(options);
  const html = await (await fetch(bridge.origin)).text();
  assert.ok(html.includes('workspace.mjs') && !html.includes(bridge.token));
  assert.equal((await fetch(bridge.origin + '/bridge.mjs')).status, 403);
  assert.equal((await post('state', {}, { Origin: 'https://example.invalid' })).status, 403);
  assert.equal((await post('state', {}, { Authorization: 'Bearer wrong' })).status, 403);
  const state = await api('state');
  assert.equal(state.security, 'secure');
  assert.equal(state.edit, false);
  assert.ok(Array.isArray(await api('models')));
  assert.equal((await api('thinking', { level: 'low' })).thinking, 'low');
  await api('thinking', { level: 'unknown' }, 400);
  await api('model', { provider: 'not-a-provider', id: 'no-model' }, 400);
  await api('unknown', {}, 404);
  await api('turn', { text: 'x'.repeat(262145) }, 400);
  await api('read', { path: 'x'.repeat(1024 * 1024) }, 413);
  assert.equal((await api('read', { path })).text, 'first\nsecond\n');
  await api('save', { path: 'file', version: null, text: 'test' }, 403);
  for (const name of ['../file', '/etc/passwd', '.git/config', 'link/file', 'shortcut', '.env']) {
    await api('read', { path: name }, 400);
  }
  await api('resume', { session: '../file' }, 400);
  await api('approval', { requestId: 'expired', decision: 'allow_once' }, 400);
  const allowed = await turn('write-allowed', 'allow_once');
  assert.deepEqual(allowed.map(event => event.type), ['tool', 'approval_request', 'result', 'delta', 'done']);
  assert.equal(allowed[3].text, '**你好**<b>!');
  assert.equal(readFileSync(join(workspace, 'write-allowed.txt'), 'utf8'), 'approved');
  const recent = await api('sessions');
  assert.equal(recent[0].basename, state.session);
  assert.equal((await api('new')).total, 0);
  assert.equal((await api('resume', { session: state.session })).messages.at(-1).text, allowed[3].text);
  for (const decision of ['deny', 'stop', 'disconnect']) {
    const events = await turn('write-' + decision, decision);
    assert.ok(events.some(event => event.type === 'approval_request'));
    if (decision === 'stop') assert.equal(events.at(-1).type, 'error');
    if (decision === 'disconnect') {
      for (let i = 0; i < 100; i++) {
        if ((await post('state')).ok) break;
        await pause(20);
      }
      await api('state');
    }
    assert.equal(existsSync(join(workspace, 'write-' + decision + '.txt')), false);
  }
  await bridge.close();
  bridge = await startBridge({ ...options, edit: true });
  const file = await api('read', { path });
  const updated = { path, version: file.version, text: 'first\nthird\n' };
  await api('save', updated);
  await api('save', updated, 409);
  await api('save', { path: 'link/oops', version: null, text: 'test' }, 400);
  const create = { path: 'src/new.txt', version: null, text: 'created\n' };
  await api('save', create);
  await api('save', create, 400);
  assert.ok((await api('list', { path: 'src' })).entries.some(item => item.name === 'new.txt'));
  assert.ok((await api('changes')).entries.some(item => item.path === path));
  assert.match((await api('diff', { path })).patch, /-second\n\+third/);
  assert.match((await api('diff', create)).patch, /\+created/);
  console.log('Zpi Web bridge passed real RPC, approvals, cancellation, history, scoped files and Git diffs.');
} finally {
  await bridge?.close();
  model.close();
  model.closeAllConnections();
  rmSync(home, { recursive: true, force: true });
}
