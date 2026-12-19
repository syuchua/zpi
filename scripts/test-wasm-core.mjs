#!/usr/bin/env node
/**
 * End-to-end V8 WebAssembly verification for `zig-out/bin/zpi-core.wasm` and `packages/zpi-core`.
 * Verifies zero host imports, multi-provider encoding/SSE decoding (OpenAI, Anthropic, Gemini),
 * pure-Zig BM25 Context Mode indexing + built-in `context_search`, full session state
 * export/import persistence (including BM25 `ctx_N` entries), and manual + auto compaction.
 */
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { ZpiWasmRuntime, ZpiMcpClient } from '../packages/zpi-core/index.mjs';
import { spawn } from 'node:child_process';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const wasmPath = path.resolve(__dirname, '../zig-out/bin/zpi-core.wasm');

const wasmBytes = fs.readFileSync(wasmPath);
const wasmMod = await WebAssembly.compile(wasmBytes);

// 1. Verify strictly freestanding: zero host imports required.
const imports = WebAssembly.Module.imports(wasmMod);
assert.equal(imports.length, 0, `Expected 0 WASM imports, got: ${JSON.stringify(imports)}`);
console.log(`[ok] freestanding check passed (0 imports, ${(wasmBytes.length / 1024).toFixed(1)} KiB)`);

const rt = await ZpiWasmRuntime.load(wasmMod);
const ver = rt.version();
assert.equal(ver.target, 'wasm32-freestanding');
assert.ok(ver.version.length > 0);
console.log(`[ok] version: zpi ${ver.version} (${ver.target})`);

// 2. OpenAI multi-turn loop + bulky BM25 Context Mode + export/import state + manual compaction.
{
  const baseCfg = {
    provider: 'openai',
    endpoint: 'https://api.example.test/v1/chat/completions',
    model: 'gpt-4.1-mini',
    api_key: 'sk-demo',
    system_prompt: 'You are an authorized browser AppSec copilot.',
    context_mode: { mode: 'on', threshold_bytes: 1024, on_threshold_bytes: 1024 },
    tools: [
      {
        name: 'dom_inspect',
        description: 'Inspect page scripts and DOM',
        parameters: {
          type: 'object',
          properties: { selector: { type: 'string' } },
          required: ['selector'],
        },
      },
    ],
  };

  const session = rt.createSession(baseCfg);
  let reqCount = 0;
  const seenEvents = [];
  const toolMetas = [];

  const done = await session.runTurn('Audit scripts on this page for hidden internal endpoints.', {
    onEvent: (ev) => seenEvents.push(ev.type),
    onToolResult: (_call, _res, meta) => toolMetas.push(meta),
    transport: async (httpReq, onChunk) => {
      reqCount++;
      assert.equal(httpReq.method, 'POST');
      assert.equal(httpReq.purpose, 'turn');
      assert.equal(httpReq.headers.authorization, 'Bearer sk-demo');
      const parsedBody = JSON.parse(httpReq.body);

      if (reqCount === 1) {
        const names = parsedBody.tools.map((t) => t.function.name);
        assert.ok(names.includes('dom_inspect'));
        assert.ok(names.includes('context_search'));
        assert.ok(names.includes('context_read'));
        const sse1 =
          'data: {"choices":[{"index":0,"delta":{"role":"assistant","tool_calls":[{"index":0,"id":"call_dom","type":"function","function":{"name":"dom_inspect","arguments":"{\\"selector\\":\\"script\\"}"}}]}}]}\n\n' +
          'data: {"choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}],"usage":{"prompt_tokens":200,"completion_tokens":24,"total_tokens":224,"prompt_tokens_details":{"cached_tokens":100}}}\n\n' +
          'data: [DONE]\n\n';
        onChunk(sse1.slice(0, 73));
        onChunk(sse1.slice(73));
      } else if (reqCount === 2) {
        const toolMsg = parsedBody.messages.find((m) => m.role === 'tool');
        assert.ok(toolMsg.content.includes('ctx_1'), 'Expected bulky output to be BM25-indexed as ctx_1');
        assert.ok(!toolMsg.content.includes('/api/internal/netrunner_token'), 'Hidden line should remain off-context until searched');
        const sse2 =
          'data: {"choices":[{"index":0,"delta":{"role":"assistant","tool_calls":[{"index":0,"id":"call_bm25","type":"function","function":{"name":"context_search","arguments":"{\\"query\\":\\"netrunner_token\\"}"}}]}}]}\n\n' +
          'data: {"choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]}\n\n' +
          'data: [DONE]\n\n';
        onChunk(sse2);
      } else if (reqCount === 3) {
        const bm25Msg = parsedBody.messages.find((m) => m.tool_call_id === 'call_bm25');
        assert.ok(bm25Msg.content.includes('/api/internal/netrunner_token'), 'Expected WASM BM25 search hit in request 3');
        const sse3 =
          'data: {"choices":[{"delta":{"role":"assistant","content":"Found hidden endpoint ","tool_calls":null}}]}\n\n' +
          'data: {"choices":[{"index":0,"delta":{"content":"`/api/internal/netrunner_token` via WASM BM25."}}]}\n\n' +
          'data: {"choices":[{"delta":null,"finish_reason":"stop"}],"usage":{"prompt_tokens":260,"completion_tokens":18,"total_tokens":278,"prompt_tokens_details":{"cached_tokens":180}}}\n\n' +
          'data: [DONE]\n\n';
        onChunk(sse3);
      } else {
        throw new Error(`Unexpected request #${reqCount}`);
      }
    },
    executeTool: async (call) => {
      assert.equal(call.name, 'dom_inspect');
      assert.equal(call.arguments.selector, 'script');
      const lines = [];
      for (let i = 0; i < 90; i++) {
        if (i === 44) {
          lines.push("const DEBUG_URL = '/api/internal/netrunner_token'; // exposed in bundle");
        } else {
          lines.push(`/* chunk ${i} */ export function vendorHelper_${i}(x) { return x * ${i} + "padding_bytes_for_bundle"; }`);
        }
      }
      return { output: lines.join('\n'), hint: 'script bundle (90 lines)' };
    },
  });

  assert.equal(reqCount, 3);
  assert.equal(done.action, 'done');
  assert.ok(done.text.includes('/api/internal/netrunner_token'));
  assert.equal(toolMetas.length, 1);
  assert.equal(toolMetas[0].indexed, true);
  assert.ok(toolMetas[0].bytes_saved > 5000);
  assert.ok(seenEvents.includes('text_delta'));
  assert.ok(seenEvents.includes('tool_call_end'));

  const stats = session.stats();
  assert.equal(stats.context_mode.indexed_count, 1);
  assert.equal(stats.context_mode.search_calls, 1);
  assert.ok(stats.context_mode.tokens_saved_estimate > 1000);
  assert.ok(stats.usage.cache_hit_ratio > 0.3);

  // 2b. Export complete session state -> restore into fresh session -> verify BM25 ctx_1 survives!
  const snapshot = session.exportState();
  assert.equal(snapshot.schema_version, 1);
  assert.equal(snapshot.turns, 3);
  assert.equal(snapshot.context_entries.length, 1);
  assert.equal(snapshot.context_entries[0].id, 'ctx_1');
  session.destroy();

  const restored = rt.createSession(baseCfg);
  const imp = restored.importState(snapshot);
  assert.equal(imp.ok, true);
  assert.equal(imp.context_entries, 1);
  assert.equal(imp.turns, 3);

  const bm25HitAfterRestore = restored.searchContext('netrunner_token');
  assert.ok(bm25HitAfterRestore.includes('/api/internal/netrunner_token'), 'BM25 ctx_1 should remain searchable after restore');

  // 2c. Manual compaction on restored session!
  const compactRes = await restored.compact({
    force: true,
    instructions: 'Preserve all discovered endpoint paths',
    transport: async (httpReq, onChunk) => {
      assert.equal(httpReq.purpose, 'compaction');
      const body = JSON.parse(httpReq.body);
      assert.equal(body.tools, undefined, 'Compaction request should omit tools');
      assert.ok(body.messages[1].content.includes('Preserve all discovered endpoint paths'));
      onChunk(
        'data: {"choices":[{"index":0,"delta":{"role":"assistant","content":"## Goal\\nAudit page scripts.\\n## Critical Context\\n- /api/internal/netrunner_token"}}]}\n\n' +
          'data: {"choices":[{"index":0,"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":150,"completion_tokens":30,"total_tokens":180}}\n\n' +
          'data: [DONE]\n\n',
      );
    },
  });

  assert.equal(compactRes.compacted, true);
  assert.equal(compactRes.compactions, 1);
  assert.ok(compactRes.after_messages < compactRes.before_messages);
  assert.ok(compactRes.summary.includes('/api/internal/netrunner_token'));

  const postCompactSnapshot = restored.exportState();
  assert.equal(postCompactSnapshot.compactions, 1);
  assert.ok(postCompactSnapshot.messages.some((m) => m.texts?.some((t) => t.includes('<summary>'))));
  restored.destroy();

  console.log(
    `[ok] OpenAI + BM25 + export/import + manual compaction passed (saved ${stats.context_mode.bytes_saved_total} B, compacted ${compactRes.before_messages}->${compactRes.after_messages} msgs)`,
  );
}

// 3. Auto-compaction triggered automatically inside runTurn() when context_window budget is exceeded.
{
  const session = rt.createSession({
    provider: 'openai',
    endpoint: 'https://api.example.test/v1/chat/completions',
    model: 'gpt-4.1-mini',
    api_key: 'sk-demo',
    context_window: 300,
    compaction: { enabled: true, reserve_tokens: 100, keep_recent_tokens: 40 },
    context_mode: 'off',
  });

  // Seed enough history to push estimated tokens over (300 - 100 = 200).
  const filler = 'alpha beta gamma delta epsilon zeta eta theta '.repeat(14);
  session.importState({
    schema_version: 1,
    turns: 2,
    compactions: 0,
    usage: { input_tokens: 0, output_tokens: 0, total_tokens: 0, cache_read_tokens: 0, cache_write_tokens: 0 },
    messages: [
      { role: 'system', texts: ['Be concise.'] },
      { role: 'user', texts: [filler] },
      { role: 'assistant', texts: [filler] },
      { role: 'user', texts: [filler] },
      { role: 'assistant', texts: [filler] },
    ],
    context_entries: [],
  });

  const purposes = [];
  const done = await session.runTurn('Now summarize next step.', {
    transport: async (httpReq, onChunk) => {
      purposes.push(httpReq.purpose);
      if (httpReq.purpose === 'compaction') {
        onChunk(
          'data: {"choices":[{"index":0,"delta":{"role":"assistant","content":"## Goal\\nKeep going."}}]}\n\n' +
            'data: {"choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}\n\n' +
            'data: [DONE]\n\n',
        );
      } else {
        const body = JSON.parse(httpReq.body);
        assert.ok(body.messages.some((m) => typeof m.content === 'string' && m.content.includes('<summary>')));
        onChunk(
          'data: {"choices":[{"index":0,"delta":{"role":"assistant","content":"Next step ready after auto-compaction."}}]}\n\n' +
            'data: {"choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}\n\n' +
            'data: [DONE]\n\n',
        );
      }
    },
  });

  assert.deepEqual(purposes, ['compaction', 'turn']);
  assert.equal(done.text, 'Next step ready after auto-compaction.');
  assert.equal(done.stats.compactions, 1);
  session.destroy();
  console.log('[ok] Auto-compaction inside runTurn() passed');
}

// 4. Anthropic Messages streaming + prompt cache + thinking + browser_direct header.
{
  const session = rt.createSession({
    provider: 'anthropic',
    endpoint: 'https://api.anthropic.com/v1/messages',
    model: 'claude-sonnet-4-5',
    api_key: 'sk-ant-demo',
    thinking_level: 'low',
    browser_direct: true,
    context_mode: 'off',
  });

  const done = await session.runTurn('Say hello from WASM.', {
    transport: async (httpReq, onChunk) => {
      assert.equal(httpReq.headers['x-api-key'], 'sk-ant-demo');
      assert.equal(httpReq.headers['anthropic-dangerous-direct-browser-access'], 'true');
      const body = JSON.parse(httpReq.body);
      assert.equal(body.stream, true);
      assert.ok(body.thinking?.budget_tokens >= 1024);

      const sse = [
        'event: message_start\ndata: {"type":"message_start","message":{"usage":{"input_tokens":50,"cache_read_input_tokens":150,"cache_creation_input_tokens":0}}}\n\n',
        'event: content_block_start\ndata: {"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}\n\n',
        'event: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"Checking WASM runtime..."}}\n\n',
        'event: content_block_stop\ndata: {"type":"content_block_stop","index":0}\n\n',
        'event: content_block_start\ndata: {"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}\n\n',
        'event: content_block_delta\ndata: {"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"Hello from zpi-core.wasm!"}}\n\n',
        'event: content_block_stop\ndata: {"type":"content_block_stop","index":1}\n\n',
        'event: message_delta\ndata: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":9}}\n\n',
        'event: message_stop\ndata: {"type":"message_stop"}\n\n',
      ].join('');
      onChunk(sse);
    },
  });

  assert.equal(done.text, 'Hello from zpi-core.wasm!');
  assert.equal(done.thinking, 'Checking WASM runtime...');
  assert.equal(done.stats.usage.cache_read_tokens, 150);
  session.destroy();
  console.log('[ok] Anthropic Messages SSE + thinking + prompt cache passed');
}

// 5. Gemini SSE encoding & decoding.
{
  const session = rt.createSession({
    provider: 'gemini',
    endpoint: 'https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:streamGenerateContent?alt=sse',
    model: 'gemini-2.5-flash',
    api_key: 'AIza-demo',
    context_mode: 'off',
  });

  const done = await session.runTurn('Ping Gemini', {
    transport: async (httpReq, onChunk) => {
      assert.equal(httpReq.headers['x-goog-api-key'], 'AIza-demo');
      const body = JSON.parse(httpReq.body);
      assert.ok(Array.isArray(body.contents));
      const sse =
        'data: {"candidates":[{"content":{"role":"model","parts":[{"text":"Pong from Gemini WASM!"}]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":12,"candidatesTokenCount":6,"totalTokenCount":18}}\n\n';
      onChunk(sse);
    },
  });

  assert.equal(done.text, 'Pong from Gemini WASM!');
  assert.equal(done.stats.usage.total_tokens, 18);
  session.destroy();
  console.log('[ok] Gemini SSE encoding/decoding passed');
}

// 6. Sans-I/O MCP Client (JSON + SSE decoding, dynamic registerTools, and live `zpi mcp serve --http`).
{
  const enc = rt.encodeMcpRequest({ method: 'initialize', id: 1, client_name: 'v8-test' });
  assert.equal(enc.method, 'POST');
  assert.equal(enc.headers['MCP-Protocol-Version'], '2025-11-25');
  assert.ok(enc.body.includes('v8-test'));

  const sseDecoded = rt.decodeMcpResponse({
    content_type: 'text/event-stream',
    expected_id: 5,
    kind: 'tools_call',
    body:
      'event: message\ndata: {"jsonrpc":"2.0","method":"notifications/progress","params":{"progress":1}}\n\n' +
      'event: message\ndata: {"jsonrpc":"2.0","id":5,"result":{"content":[{"type":"text","text":"mcp sse ok"}],"isError":false}}\n\n',
  });
  assert.equal(sseDecoded.ok, true);
  assert.equal(sseDecoded.output, 'mcp sse ok');
  assert.equal(sseDecoded.is_error, false);

  const zpiBin = path.resolve(__dirname, '../zig-out/bin/zpi');
  if (fs.existsSync(zpiBin)) {
    const child = spawn(
      zpiBin,
      ['mcp', 'serve', '--http', '--port', '0', '--read-only', '--allow-playground', '--workspace', path.resolve(__dirname, '..')],
      { stdio: ['ignore', 'pipe', 'pipe'] },
    );
    try {
      let banner = '';
      await new Promise((resolve, reject) => {
        const timer = setTimeout(() => reject(new Error(`Timed out waiting for zpi mcp serve banner: ${banner}`)), 8000);
        child.stdout.on('data', (chunk) => {
          banner += chunk.toString('utf8');
          if (banner.includes('Endpoint') && banner.includes('Bearer token') && banner.includes('CORS')) {
            clearTimeout(timer);
            resolve();
          }
        });
        child.on('exit', (code) => {
          clearTimeout(timer);
          reject(new Error(`zpi mcp serve exited early (${code}): ${banner}`));
        });
      });
      const urlMatch = banner.match(/Endpoint\s+(http:\/\/[^\s]+)/);
      const tokMatch = banner.match(/Bearer token\s+([^\s]+)/);
      assert.ok(urlMatch && tokMatch, `Unexpected banner:\n${banner}`);

      const mcp = new ZpiMcpClient(rt, {
        url: urlMatch[1],
        token: tokMatch[1],
        namespace: 'local',
        headers: { Origin: 'https://zpi.yuchu.me' },
      });
      const info = await mcp.connect();
      assert.equal(info.serverInfo?.name, 'zpi');
      assert.ok(info.sessionId.length > 0);
      assert.ok(info.tools.some((t) => t.name === 'read'));
      assert.ok(!info.tools.some((t) => t.name === 'bash'));

      // Attach MCP tools to a live WASM session & run a model turn calling mcp__local__read.
      const sess = rt.createSession({
        provider: 'openai',
        model: 'gpt-4.1-mini',
        context_mode: { mode: 'on', threshold_bytes: 512, on_threshold_bytes: 512 },
      });
      const binding = mcp.attachToSession(sess, { namespace: 'local' });
      assert.ok(binding.isMcpTool('mcp__local__read'));

      let turnStep = 0;
      const done = await sess.runTurn('Read build.zig.zon via local MCP', {
        transport: async (httpReq, onChunk) => {
          turnStep++;
          const body = JSON.parse(httpReq.body);
          if (turnStep === 1) {
            const names = body.tools.map((t) => t.function.name);
            assert.ok(names.includes('mcp__local__read'), 'Expected dynamically registered MCP tool in provider payload');
            onChunk(
              'data: {"choices":[{"index":0,"delta":{"role":"assistant","tool_calls":[{"index":0,"id":"c_mcp","type":"function","function":{"name":"mcp__local__read","arguments":"{\\"path\\":\\"build.zig.zon\\"}"}}]}}]}\n\n' +
              'data: {"choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]}\n\n' +
              'data: [DONE]\n\n',
            );
          } else {
            const toolMsg = body.messages.find((m) => m.tool_call_id === 'c_mcp');
            assert.ok(toolMsg.content.includes('zpi'), 'Expected real workspace file content from local zpi mcp serve');
            onChunk(
              'data: {"choices":[{"index":0,"delta":{"role":"assistant","content":"Read build.zig.zon via zpi-core.wasm MCP client!"}}]}\n\n' +
              'data: {"choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}\n\n' +
              'data: [DONE]\n\n',
            );
          }
        },
        executeTool: (call) => binding.executeTool(call),
      });
      assert.equal(done.text, 'Read build.zig.zon via zpi-core.wasm MCP client!');
      await mcp.close();
      sess.destroy();
      console.log('[ok] Live zpi-core.wasm ZpiMcpClient <-> zpi mcp serve (--http) end-to-end passed');
    } finally {
      child.kill('SIGTERM');
    }
  } else {
    console.log('[ok] Sans-I/O MCP client codec passed (skipping live binary test: zig-out/bin/zpi not built)');
  }
}

console.log('\nAll zpi-core.wasm V8 end-to-end checks passed!');
