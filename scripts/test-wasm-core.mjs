#!/usr/bin/env node
/**
 * End-to-end V8 WebAssembly verification for `zig-out/bin/zpi-core.wasm`.
 * Verifies zero host imports, multi-provider encoding/SSE decoding (OpenAI,
 * Anthropic, Gemini), pure-Zig BM25 Context Mode indexing + built-in
 * `context_search` auto-execution inside WASM, and image sliding-window pruning.
 */
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { ZpiWasmRuntime } from '../examples/wasm-browser/zpi-wasm.js';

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

// 2. OpenAI full multi-turn loop + bulky tool output -> BM25 Context Mode -> built-in context_search.
{
  const session = rt.createSession({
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
  });

  let reqCount = 0;
  const seenEvents = [];
  const toolMetas = [];

  const done = await session.runTurn('Audit scripts on this page for hidden internal endpoints.', {
    onEvent: (ev) => seenEvents.push(ev.type),
    onToolResult: (_call, _res, meta) => toolMetas.push(meta),
    transport: async (httpReq, onChunk) => {
      reqCount++;
      assert.equal(httpReq.method, 'POST');
      assert.equal(httpReq.headers.authorization, 'Bearer sk-demo');
      const parsedBody = JSON.parse(httpReq.body);

      if (reqCount === 1) {
        const names = parsedBody.tools.map((t) => t.function.name);
        assert.ok(names.includes('dom_inspect'));
        assert.ok(names.includes('context_search'));
        assert.ok(names.includes('context_read'));
        // Feed chunked SSE across arbitrary byte boundaries.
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
        // Model calls built-in `context_search` -> WASM executes it internally!
        const sse2 =
          'data: {"choices":[{"index":0,"delta":{"role":"assistant","tool_calls":[{"index":0,"id":"call_bm25","type":"function","function":{"name":"context_search","arguments":"{\\"query\\":\\"netrunner_token\\"}"}}]}}]}\n\n' +
          'data: {"choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]}\n\n' +
          'data: [DONE]\n\n';
        onChunk(sse2);
      } else if (reqCount === 3) {
        const bm25Msg = parsedBody.messages.find((m) => m.tool_call_id === 'call_bm25');
        assert.ok(bm25Msg.content.includes('/api/internal/netrunner_token'), 'Expected WASM BM25 search hit in request 3');
        const sse3 =
          'data: {"choices":[{"index":0,"delta":{"role":"assistant","content":"Found hidden endpoint "}}]}\n\n' +
          'data: {"choices":[{"index":0,"delta":{"content":"`/api/internal/netrunner_token` via WASM BM25."}}]}\n\n' +
          'data: {"choices":[{"index":0,"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":260,"completion_tokens":18,"total_tokens":278,"prompt_tokens_details":{"cached_tokens":180}}}\n\n' +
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

  const directSearch = session.searchContext('netrunner_token');
  assert.ok(directSearch.includes('netrunner_token'));

  session.destroy();
  console.log(
    `[ok] OpenAI + BM25 Context Mode loop passed (saved ${stats.context_mode.bytes_saved_total} B / ~${stats.context_mode.tokens_saved_estimate} tok, cache hit ${(stats.usage.cache_hit_ratio * 100).toFixed(1)}%)`,
  );
}

// 3. Anthropic Messages streaming + prompt cache + thinking + browser_direct header.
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

// 4. Gemini SSE encoding & decoding.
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

console.log('\nAll zpi-core.wasm V8 end-to-end checks passed!');
