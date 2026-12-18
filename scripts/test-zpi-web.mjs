// Run after zig build web. Exercise the packaged host and real WASM with local SSE.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { createServer } from 'node:http';
import { once } from 'node:events';
import { ZpiWasmRuntime } from '../zig-out/zpi-web/core.mjs';
import { runTurn, validateEndpoint } from '../zig-out/zpi-web/chat.mjs';

const asset = name => readFile(new URL('../zig-out/zpi-web/' + name, import.meta.url));
const runtime = await ZpiWasmRuntime.load(await asset('zpi-core.wasm'));
const manifest = JSON.parse(await asset('manifest.json'));
assert.equal(manifest.manifest_version, 3);
assert.equal(manifest.host_permissions, undefined);
assert.equal(manifest.content_scripts, undefined);
for (const invalid of ['http://example.org', 'file:///tmp/key', 'https://a:b@example.org', 'https://example.org/?key=test']) {
  assert.throws(() => validateEndpoint(invalid));
}

const requests = [];
const server = createServer(async (req, res) => {
  let raw = '';
  for await (const chunk of req) raw += chunk;
  requests.push({ path: req.url, key: req.headers.authorization, body: JSON.parse(raw) });
  if (req.url === '/bad') return res.writeHead(401).end('private error detail');
  if (req.url === '/move') return res.writeHead(307, { location: '/unexpected' }).end();
  res.writeHead(200, { 'content-type': 'text/event-stream' });
  res.write('data: {"choices":[{"delta":{"role":"assistant","content":"**你好**"}}]}\n\n');
  if (req.url === '/stop') return;
  res.end('data: {"choices":[{"delta":{"content":"!"}}]}\n\ndata: {"choices":[{"delta":{},"finish_reason":"stop"}]}\n\ndata: [DONE]\n\n');
});
server.listen(0, '127.0.0.1');
await once(server, 'listening');
try {
  const origin = 'http://127.0.0.1:' + server.address().port;
  const config = { endpoint: origin + '/chat', key: 'test-only-token', model: 'mock', text: '{"text":"literal JSON"}' };
  const chunks = [];
  const first = await runTurn(runtime, config, text => chunks.push(text));
  assert.equal(first.text, '**你好**!');
  assert.equal(first.text, chunks.join(''));
  assert.equal(requests[0].key, 'Bearer ' + config.key);
  assert.equal(requests[0].body.messages.at(-1).content, config.text);
  assert.ok(!JSON.stringify(first.state).includes(config.key));
  const next = { ...config, state: first.state, text: 'discard' };
  const controller = new AbortController();
  await assert.rejects(runTurn(runtime, { ...next, endpoint: origin + '/stop' },
    () => controller.abort(), AbortSignal.any([controller.signal, AbortSignal.timeout(5000)])), { name: 'AbortError' });
  await assert.rejects(runTurn(runtime, { ...next, endpoint: origin + '/bad' }, assert.fail),
    { message: 'Provider returned HTTP 401.' });
  await assert.rejects(runTurn(runtime, { ...next, endpoint: origin + '/move' }, assert.fail));
  await runTurn(runtime, { ...next, text: 'continue', key: '' }, () => {});
  assert.equal(requests.length, 5);
  assert.equal(requests.at(-1).key, undefined);
  assert.deepEqual(requests.at(-1).body.messages.slice(-3).map(msg => msg.content), [config.text, first.text, 'continue']);
  // A module worker can drop its first message if it awaits WASM before
  // registering onmessage. Exercise the packaged entry point with a Worker-like scope.
  const events = [];
  const fetch = globalThis.fetch;
  globalThis.self = { postMessage: event => events.push(event) };
  globalThis.fetch = async (url, options) => {
    if (url !== './zpi-core.wasm') return fetch(url, options);
    assert.equal(typeof self.onmessage, 'function');
    return new Response(await asset('zpi-core.wasm'));
  };
  try {
    await import('../zig-out/zpi-web/worker.mjs');
    await self.onmessage({ data: config });
    assert.deepEqual(events.at(-1), { type: 'done', text: first.text });
    await self.onmessage({ data: { ...config, endpoint: origin + '/bad' } });
    assert.deepEqual(events.at(-1), { type: 'error', text: 'Provider returned HTTP 401.' });
    assert.ok(!JSON.stringify(events).includes(config.key));
  } finally {
    delete globalThis.self;
    globalThis.fetch = fetch;
  }
  console.log('Zpi Web passed worker, streaming, cancellation, history, credential and redirect checks.');
} finally {
  server.close();
  server.closeAllConnections();
}
