/**
 * Minimal Cloudflare Workers PoC running Zpi Core (`zpi-core.wasm`, wasm32-freestanding)
 * directly on Cloudflare's global edge network.
 *
 * Routes:
 *   GET  /           — Health + WASM instantiation latency + edge PoP (`cf.colo`)
 *   GET  /health     — Same health readout
 *   POST /demo/bm25  — Zero-API-key end-to-end WASM sans-I/O + BM25 Context Mode self-test on edge
 *   POST /agent/run  — Live multi-turn LLM + `edge_fetch` + WASM BM25 Context Mode execution on edge
 */
import zpiWasm from "./zpi-core.wasm?module";
import { ZpiWasmRuntime, fetchSseTransport } from "./zpi-wasm.js";

const EDGE_TOOLS = [
  {
    name: "edge_fetch",
    description:
      "Fetch a public HTTPS/HTTP URL from the Cloudflare edge node and return status, response headers, and body (large bodies are automatically indexed by pure-Zig BM25 Context Mode).",
    parameters: {
      type: "object",
      properties: {
        url: { type: "string", description: "Public https:// or http:// URL to fetch" },
      },
      required: ["url"],
    },
  },
];

function isDisallowedHost(hostname) {
  const h = (hostname || "").toLowerCase().replace(/^\[|\]$/g, "");
  if (!h || h === "localhost" || h.endsWith(".localhost") || h.endsWith(".local") || h.endsWith(".internal")) {
    return true;
  }
  // Block IPv4 loopback, private, link-local / cloud metadata ranges.
  const m = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/.exec(h);
  if (m) {
    const [a, b] = [Number(m[1]), Number(m[2])];
    if (a === 10 || a === 127 || a === 0) return true;
    if (a === 169 && b === 254) return true;
    if (a === 172 && b >= 16 && b <= 31) return true;
    if (a === 192 && b === 168) return true;
    if (a === 100 && b >= 64 && b <= 127) return true;
  }
  if (h === "::1" || h.startsWith("fc") || h.startsWith("fd") || h.startsWith("fe80")) return true;
  return false;
}

async function executeEdgeTool(call) {
  if (call.name !== "edge_fetch") {
    return { output: `Unknown edge tool: ${call.name}`, is_error: true };
  }
  let parsed;
  try {
    parsed = new URL(String(call.arguments?.url || ""));
  } catch {
    return { output: "Invalid URL", is_error: true };
  }
  if (parsed.protocol !== "https:" && parsed.protocol !== "http:") {
    return { output: `Unsupported protocol: ${parsed.protocol}`, is_error: true };
  }
  if (isDisallowedHost(parsed.hostname)) {
    return { output: `Blocked private/local host: ${parsed.hostname}`, is_error: true };
  }

  const resp = await fetch(parsed.toString(), {
    method: "GET",
    redirect: "follow",
    headers: { "user-agent": "zpi-wasm-edge-poc/0.5.5" },
  });
  const headers = {};
  for (const [k, v] of resp.headers.entries()) headers[k] = v;
  const body = await resp.text();
  const capped = body.length > 64 * 1024 ? body.slice(0, 64 * 1024) + "\n...[truncated at 64 KiB]" : body;
  return {
    output: JSON.stringify(
      {
        url: resp.url,
        status: resp.status,
        headers,
        body_bytes: body.length,
        body: capped,
      },
      null,
      2,
    ),
    hint: `edge_fetch(${parsed.hostname}${parsed.pathname})`,
  };
}

function edgeMeta(request) {
  return {
    colo: request.cf?.colo || "LOCAL",
    country: request.cf?.country || "LOCAL",
    httpProtocol: request.cf?.httpProtocol || "HTTP/1.1",
  };
}

async function handleHealth(request) {
  const t0 = performance.now();
  const rt = await ZpiWasmRuntime.load(zpiWasm);
  const instantiateMs = Number((performance.now() - t0).toFixed(3));
  const version = rt.version();
  return Response.json({
    ok: true,
    service: "zpi-wasm-poc",
    wasm: {
      ...version,
      imports: WebAssembly.Module.imports(zpiWasm).length,
      instantiate_ms: instantiateMs,
    },
    edge: edgeMeta(request),
    routes: ["GET /health", "POST /demo/bm25", "POST /agent/run"],
  });
}

async function handleDemoBm25(request) {
  const t0 = performance.now();
  const rt = await ZpiWasmRuntime.load(zpiWasm);
  const session = rt.createSession({
    provider: "openai",
    endpoint: "https://simulated.edge.local/v1/chat/completions",
    model: "edge-bm25-selftest",
    api_key: "demo",
    context_mode: { mode: "on", threshold_bytes: 1024, on_threshold_bytes: 1024 },
    tools: [
      {
        name: "edge_dump",
        description: "Synthetic bulky output for edge BM25 self-test",
        parameters: { type: "object", properties: {} },
      },
    ],
  });

  try {
    let reqNum = 0;
    let autoCtxCalls = 0;
    const done = await session.runTurn("Run edge BM25 self-test", {
      onAction: (act) => {
        if (act.action === "stream_finished" && act.auto_executed_context_calls) {
          autoCtxCalls += act.auto_executed_context_calls;
        }
      },
      transport: async (_httpReq, onChunk) => {
        reqNum++;
        if (reqNum === 1) {
          onChunk(
            'data: {"choices":[{"index":0,"delta":{"role":"assistant","tool_calls":[{"index":0,"id":"c1","type":"function","function":{"name":"edge_dump","arguments":"{}"}}]}}]}\n\n' +
              'data: {"choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]}\n\n' +
              "data: [DONE]\n\n",
          );
        } else if (reqNum === 2) {
          onChunk(
            'data: {"choices":[{"index":0,"delta":{"role":"assistant","tool_calls":[{"index":0,"id":"c2","type":"function","function":{"name":"context_search","arguments":"{\\"query\\":\\"EDGE_SECRET_SIGNAL\\"}"}}]}}]}\n\n' +
              'data: {"choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]}\n\n' +
              "data: [DONE]\n\n",
          );
        } else {
          onChunk(
            'data: {"choices":[{"index":0,"delta":{"role":"assistant","content":"Located EDGE_SECRET_SIGNAL inside Cloudflare edge WASM BM25 store."}}]}\n\n' +
              'data: {"choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}\n\n' +
              "data: [DONE]\n\n",
          );
        }
      },
      executeTool: async () => {
        const lines = [];
        for (let i = 1; i <= 160; i++) {
          if (i === 91) {
            lines.push("line 91: EDGE_SECRET_SIGNAL = 'cf-edge-wasm-bm25-ok';");
          } else {
            lines.push(`line ${i}: edge telemetry log payload padding alpha beta gamma delta ${i}`);
          }
        }
        return { output: lines.join("\n"), hint: "edge-log-dump (160 lines)" };
      },
    });

    const bm25Hit = session.searchContext("EDGE_SECRET_SIGNAL");
    const stats = session.stats();
    return Response.json({
      ok: true,
      elapsed_ms: Number((performance.now() - t0).toFixed(2)),
      edge: edgeMeta(request),
      auto_executed_wasm_bm25_calls: autoCtxCalls,
      answer: done.text,
      bm25_hit: bm25Hit,
      stats,
    });
  } finally {
    session.destroy();
  }
}

async function handleAgentRun(request) {
  let body;
  try {
    body = await request.json();
  } catch {
    return Response.json({ ok: false, error: "Expected JSON body" }, { status: 400 });
  }
  const { provider, endpoint, model, api_key, prompt, system_prompt, max_tokens } = body || {};
  if (!model || !prompt || !endpoint) {
    return Response.json(
      { ok: false, error: "Required fields: provider, endpoint, model, api_key, prompt" },
      { status: 400 },
    );
  }

  const t0 = performance.now();
  const rt = await ZpiWasmRuntime.load(zpiWasm);
  const session = rt.createSession({
    provider: provider || "openai",
    endpoint,
    model,
    api_key: api_key || "",
    browser_direct: false,
    max_tokens: Number(max_tokens || 1024),
    system_prompt:
      system_prompt ||
      "You are Zpi Core running inside WebAssembly on a Cloudflare Workers edge node. Use edge_fetch and built-in context_search/context_read tools concisely.",
    context_mode: { mode: "on", threshold_bytes: 2048, on_threshold_bytes: 2048 },
    tools: EDGE_TOOLS,
  });

  const trace = [];
  let autoCtxCalls = 0;

  try {
    const done = await session.runTurn(String(prompt), {
      transport: fetchSseTransport,
      executeTool: executeEdgeTool,
      maxSteps: 10,
      onAction: (act) => {
        if (act.action === "http_request") {
          trace.push({ step: "llm_request", provider: act.provider, body_bytes: act.body.length });
        } else if (act.action === "stream_finished" && act.auto_executed_context_calls) {
          autoCtxCalls += act.auto_executed_context_calls;
          trace.push({ step: "wasm_bm25_auto", calls: act.auto_executed_context_calls });
        }
      },
      onToolResult: (call, _res, meta) => {
        trace.push({
          step: "edge_tool",
          tool: call.name,
          url: call.arguments?.url,
          indexed: meta.indexed,
          raw_bytes: meta.raw_bytes,
          bytes_saved: meta.bytes_saved,
        });
      },
    });

    const stats = session.stats();
    console.log(
      JSON.stringify({
        event: "zpi_edge_agent_run",
        colo: request.cf?.colo || "LOCAL",
        provider: stats.provider,
        model: stats.model,
        turns: stats.turns,
        bm25_saved: stats.context_mode.bytes_saved_total,
        wasm_bm25_calls: autoCtxCalls,
      }),
    );

    return Response.json({
      ok: true,
      elapsed_ms: Number((performance.now() - t0).toFixed(1)),
      edge: edgeMeta(request),
      auto_executed_wasm_bm25_calls: autoCtxCalls,
      trace,
      answer: done.text,
      thinking: done.thinking || undefined,
      stats,
    });
  } catch (err) {
    return Response.json(
      { ok: false, error: err?.message || String(err), edge: edgeMeta(request), trace },
      { status: 500 },
    );
  } finally {
    session.destroy();
  }
}

export default {
  async fetch(request) {
    try {
      const url = new URL(request.url);
      if (request.method === "GET" && (url.pathname === "/" || url.pathname === "/health")) {
        return await handleHealth(request);
      }
      if (request.method === "POST" && url.pathname === "/demo/bm25") {
        return await handleDemoBm25(request);
      }
      if (request.method === "POST" && url.pathname === "/agent/run") {
        return await handleAgentRun(request);
      }
      return Response.json({ ok: false, error: "Not Found" }, { status: 404 });
    } catch (err) {
      console.error("Worker unhandled error:", err?.stack || String(err));
      return Response.json(
        {
          ok: false,
          error: err?.message || String(err),
          stack: err?.stack,
          wasm_type: typeof zpiWasm,
          is_module: zpiWasm instanceof WebAssembly.Module,
        },
        { status: 500 },
      );
    }
  },
};
