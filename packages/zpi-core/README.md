# `@zpi/core`

Zero-dependency (~143 KiB gzip) freestanding Zig/WASM sans-I/O agent kernel compiled from Zpi's native core (`zig build wasm`).

- **0 host imports** (`wasm32-freestanding`): works identically in browsers, Chrome MV3 extensions, Cloudflare Workers / Durable Objects, Deno, Bun, and Node.js.
- **4 native provider codecs + incremental SSE decoder**: OpenAI Chat Completions, OpenAI Responses, Anthropic Messages (with prompt caching and thinking blocks), and Google Gemini SSE.
- **Pure-Zig BM25 Context Mode**: bulky tool outputs are automatically indexed off-context (`ctx_N`) and queried by built-in `context_search` / `context_read` tools directly inside WebAssembly, with lossy UTF-8 sanitization and hard output bounds.
- **Observation Masking + Auto/Manual Compaction + `output_schema`**: sliding-window multimodal image pruning, tool-batch-safe compaction, JSON Schema tool-argument auto-rejection, and automatic structured-output validation/retry.
- **Full Session Control**: safe `abort()`, hot `updateConfig()`, lightweight `getMessages()`, `rewind(turns)`, `parallelTools`, exponential backoff `fetchSseTransport`, and portable `exportState()` / `importState()` snapshots.
- **Streamable HTTP MCP Client + Server (`2025-11-25`)**: `ZpiMcpClient` (JSON + SSE decoding + dynamic `registerTools` into live WASM sessions) and `ZpiMcpServer` (Web Standard `Request -> Response` edge MCP server for Cloudflare Workers).

## Quickstart: Agent + Local MCP Client

```ts
import { ZpiWasmRuntime, ZpiMcpClient, fetchSseTransport } from '@zpi/core';

const runtime = await ZpiWasmRuntime.load(await fetch('/zpi-core.wasm'));
const session = runtime.createSession({
  provider: 'anthropic',
  endpoint: 'https://api.anthropic.com/v1/messages',
  model: 'claude-sonnet-4-5',
  api_key: process.env.ANTHROPIC_API_KEY,
  context_mode: 'auto',
  compaction: { enabled: true, reserve_tokens: 16384, keep_recent_tokens: 20000 },
});

// Mount tools from local `zpi mcp serve --http --allow-playground` (or any Streamable HTTP MCP server):
const mcp = new ZpiMcpClient(runtime, {
  url: 'http://127.0.0.1:3927/mcp',
  token: process.env.ZPI_MCP_TOKEN,
  namespace: 'local',
});
await mcp.connect();
const binding = mcp.attachToSession(session);

const ac = new AbortController();
const result = await session.runTurn('Inspect package.json and summarize scripts', {
  transport: (req, onChunk) => fetchSseTransport(req, onChunk, { signal: ac.signal, retries: 2 }),
  executeTool: (call) => binding.executeTool(call),
  parallelTools: true,
  signal: ac.signal,
  keepPartialTextOnAbort: true,
  onEvent: (ev) => {
    if (ev.type === 'text_delta') process.stdout.write(ev.text);
  },
});

// Hot-switch provider/model without losing history or BM25 ctx_N entries:
session.updateConfig({ provider: 'openai', model: 'gpt-4.1-mini', thinking_level: 'off' });

// Persist across browser reloads or Cloudflare Durable Object hibernation:
const snapshot = session.exportState();
// Later: restoredSession.importState(snapshot);

await mcp.close();
session.destroy();
```

## Edge MCP Server on Cloudflare Workers

```ts
import wasmModule from '@zpi/core/wasm';
import { ZpiWasmRuntime, ZpiMcpServer } from '@zpi/core';

let serverPromise;
function getServer(env) {
  return (serverPromise ??= ZpiWasmRuntime.load(wasmModule).then(
    (runtime) =>
      new ZpiMcpServer(runtime, {
        name: 'edge-tools',
        version: '1.0.0',
        bearerToken: env.MCP_TOKEN,
        corsOrigins: ['https://zpiagent.com'],
        tools: [
          {
            name: 'kv_get',
            description: 'Read a key from Cloudflare KV',
            parameters: {
              type: 'object',
              properties: { key: { type: 'string' } },
              required: ['key'],
              additionalProperties: false,
            },
          },
        ],
        executeTool: async (call, { env }) => ({
          output: (await env.MY_KV.get(String(call.arguments.key))) ?? '(not found)',
        }),
      }),
  ));
}

export default {
  async fetch(request, env, ctx) {
    const server = await getServer(env);
    return server.handleFetch(request, env, ctx);
  },
};
```
