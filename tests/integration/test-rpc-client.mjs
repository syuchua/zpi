#!/usr/bin/env node
/**
 * Zero-dependency reference Node.js client fixture for Zpi JSONL RPC v1.1.
 * Exercises initialize, live state, thinking control, streaming turn events,
 * tool arguments, and interactive security approval roundtrips.
 */
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync } from 'node:fs';
import http from 'node:http';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import readline from 'node:readline';

const binary = process.argv[2];
if (!binary) {
  console.error('Usage: node tests/integration/test-rpc-client.mjs /path/to/zpi');
  process.exit(2);
}

class ZpiRpcClient {
  constructor(child) {
    this.child = child;
    this.nextId = 1;
    this.pending = new Map();
    this.eventHandlers = [];
    this.events = [];
    this.rl = readline.createInterface({ input: child.stdout });
    this.rl.on('line', (line) => {
      if (!line.trim()) return;
      const msg = JSON.parse(line);
      if (msg.type === 'response' && msg.id && this.pending.has(msg.id)) {
        const { resolve: res } = this.pending.get(msg.id);
        this.pending.delete(msg.id);
        res(msg);
      } else {
        this.events.push(msg);
        for (const fn of this.eventHandlers) fn(msg);
      }
    });
  }

  onEvent(fn) {
    this.eventHandlers.push(fn);
  }

  request(type, params = {}) {
    const id = `req-${this.nextId++}`;
    const payload = JSON.stringify({ id, type, ...params }) + '\n';
    return new Promise((res, rej) => {
      const timer = setTimeout(() => rej(new Error(`RPC timeout waiting for ${type} (${id})`)), 10000);
      this.pending.set(id, {
        resolve: (msg) => {
          clearTimeout(timer);
          res(msg);
        },
      });
      this.child.stdin.write(payload);
    });
  }

  waitForEvent(predicate, timeoutMs = 10000) {
    for (const ev of this.events) {
      if (predicate(ev)) return Promise.resolve(ev);
    }
    return new Promise((res, rej) => {
      const timer = setTimeout(() => rej(new Error('RPC timeout waiting for event')), timeoutMs);
      const handler = (ev) => {
        if (predicate(ev)) {
          clearTimeout(timer);
          this.eventHandlers = this.eventHandlers.filter((h) => h !== handler);
          res(ev);
        }
      };
      this.eventHandlers.push(handler);
    });
  }

  async close() {
    this.child.stdin.end();
    await new Promise((res, rej) => {
      this.child.once('exit', (code) => (code === 0 ? res() : rej(new Error(`zpi exited with ${code}`))));
    });
    this.rl.close();
  }
}

const server = http.createServer((req, res) => {
  let body = '';
  req.on('data', (chunk) => { body += chunk; });
  req.on('end', () => {
    const parsed = JSON.parse(body);
    const last = parsed.messages[parsed.messages.length - 1];
    res.writeHead(200, { 'Content-Type': 'text/event-stream' });
    if (last.role === 'tool') {
      res.write(`data: ${JSON.stringify({ choices: [{ index: 0, delta: { content: 'node-rpc-complete' }, finish_reason: 'stop' }] })}\n\n`);
      res.write(`data: ${JSON.stringify({ choices: [], usage: { prompt_tokens: 10, completion_tokens: 4, total_tokens: 14 } })}\n\n`);
      res.end('data: [DONE]\n\n');
      return;
    }
    const call = {
      choices: [{
        index: 0,
        delta: {
          tool_calls: [{
            index: 0,
            id: 'call_node_write',
            type: 'function',
            function: { name: 'write', arguments: JSON.stringify({ path: 'node-approved.txt', content: 'from-node-client' }) },
          }],
        },
        finish_reason: 'tool_calls',
      }],
    };
    res.write(`data: ${JSON.stringify(call)}\n\n`);
    res.end('data: [DONE]\n\n');
  });
});

await new Promise((res) => server.listen(0, '127.0.0.1', res));
const { port } = server.address();
const root = mkdtempSync(join(tmpdir(), 'zpi-rpc-node-'));
const audit = join(root, 'audit.jsonl');

try {
  const child = spawn(resolve(binary), [
    '--mode', 'rpc', '--no-session', '--no-proxy', '--cwd', root,
    '--endpoint', `http://127.0.0.1:${port}/v1`,
    '--api-key', 'fixture', '--provider', 'openai', '--model', 'node-fixture-model',
    '--tools', 'write',
    '--security=secure', '--audit-log', audit,
    '--allow-capability=rpc.control',
  ], {
    cwd: root,
    stdio: ['pipe', 'pipe', 'pipe'],
    env: { ...process.env, HOME: root, PI_CODING_AGENT_DIR: join(root, '.zpi', 'agent') },
  });

  let stderr = '';
  child.stderr.on('data', (d) => { stderr += d.toString(); });
  const client = new ZpiRpcClient(child);

  const init = await client.request('initialize', {
    client: { name: 'node-rpc-fixture', version: '1.0.0' },
    capabilities: { approval: true, turnEvents: true, errorCodes: true },
  });
  assert.equal(init.success, true);
  assert.equal(init.data.protocolVersion, '1.1');
  assert.equal(init.data.capabilities.approval, true);

  const think = await client.request('set_thinking_level', { level: 'medium' });
  assert.equal(think.success, true);
  assert.equal(think.data.thinkingLevel, 'medium');

  const state = await client.request('get_state');
  assert.equal(state.success, true);
  assert.equal(state.data.thinkingLevel, 'medium');
  assert.equal(state.data.securityMode, 'secure');

  let approvalCount = 0;
  client.onEvent((ev) => {
    if (ev.type === 'approval_request') {
      approvalCount += 1;
      client.request('approval_response', { requestId: ev.requestId, decision: 'allow_once' });
    }
  });

  const started = await client.request('prompt', { message: 'create node-approved.txt' });
  assert.equal(started.success, true);
  assert.equal(started.data.turnId, 'turn-1');

  const settled = await client.waitForEvent((ev) => ev.type === 'agent_settled');
  assert.equal(settled.aborted, false);
  assert.equal(approvalCount, 1);

  const toolStart = client.events.find((ev) => ev.type === 'tool_execution_start');
  assert.equal(toolStart.name, 'write');
  assert.deepEqual(toolStart.arguments, { path: 'node-approved.txt', content: 'from-node-client' });

  const turnEnd = client.events.find((ev) => ev.type === 'turn_end');
  assert.equal(turnEnd.turnId, 'turn-1');
  assert.equal(turnEnd.usage.totalTokens, 14);

  const msgs = await client.request('get_messages');
  assert.equal(msgs.success, true);
  assert.ok(msgs.data.total >= 3);

  assert.equal(readFileSync(join(root, 'node-approved.txt'), 'utf8'), 'from-node-client');
  await client.close();
  assert.equal(stderr, '');
  console.log('Node.js RPC v1.1 reference client passed: initialize, live state, tool args, interactive approval, turn usage');
} finally {
  server.close();
  rmSync(root, { recursive: true, force: true });
}
