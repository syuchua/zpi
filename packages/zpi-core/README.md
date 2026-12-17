# `@zpi/core`

Zero-dependency (~110 KiB gzip) freestanding Zig/WASM sans-I/O agent kernel compiled from Zpi's native core (`zig build wasm`).

- **0 host imports** (`wasm32-freestanding`): works identically in browsers, Chrome MV3 extensions, Cloudflare Workers / Durable Objects, Deno, Bun, and Node.js.
- **4 native provider codecs + incremental SSE decoder**: OpenAI Chat Completions, OpenAI Responses, Anthropic Messages (with prompt caching and thinking blocks), and Google Gemini SSE.
- **Pure-Zig BM25 Context Mode**: bulky tool outputs are automatically indexed off-context (`ctx_N`) and queried by built-in `context_search` / `context_read` tools directly inside WebAssembly.
- **Observation Masking + Auto/Manual Compaction**: sliding-window multimodal image pruning, tool-batch-safe compaction cut-point selection, and structured checkpoint summarization.
- **Portable Session Snapshots**: `exportState()` / `importState()` serialize full conversation history, usage/cache counters, and active BM25 `ctx_N` entries for `localStorage`, IndexedDB, or Cloudflare Durable Objects.

## Quickstart

```ts
import { ZpiWasmRuntime, fetchSseTransport } from '@zpi/core';

const runtime = await ZpiWasmRuntime.load(await fetch('/zpi-core.wasm'));
const session = runtime.createSession({
  provider: 'anthropic',
  endpoint: 'https://api.anthropic.com/v1/messages',
  model: 'claude-sonnet-4-5',
  api_key: process.env.ANTHROPIC_API_KEY,
  context_mode: 'auto',
  compaction: { enabled: true, reserve_tokens: 16384, keep_recent_tokens: 20000 },
  tools: [
    {
      name: 'http_fetch',
      description: 'Fetch a URL and return headers and body',
      parameters: { type: 'object', properties: { url: { type: 'string' } }, required: ['url'] },
    },
  ],
});

const result = await session.runTurn('Inspect https://example.com headers', {
  transport: fetchSseTransport,
  executeTool: async (call) => {
    const res = await fetch(String(call.arguments.url));
    return { output: await res.text() };
  },
  onEvent: (ev) => {
    if (ev.type === 'text_delta') process.stdout.write(ev.text);
  },
});

// Persist across browser reloads or Cloudflare Durable Object hibernation:
const snapshot = session.exportState();
// Later: restoredSession.importState(snapshot);

session.destroy();
```
