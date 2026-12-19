/**
 * `@zpi/core` — Universal zero-dependency JS/TS host binding for `zpi-core.wasm`
 * (`wasm32-freestanding`, 0 host imports).
 *
 * Runs identically in browsers, Chrome Extensions (MV3), Cloudflare Workers /
 * Durable Objects, Deno, Bun, and Node.js.
 */

const encoder = new TextEncoder();
const decoder = new TextDecoder();

export class ZpiWasmRuntime {
  constructor(instance) {
    this.instance = instance;
    this.exports = instance.exports;
  }

  /**
   * Instantiate from a `WebAssembly.Module`, `Response`, `Uint8Array`, or `ArrayBuffer`.
   */
  static async load(source) {
    if (source instanceof WebAssembly.Module) {
      const instance = await WebAssembly.instantiate(source, {});
      return new ZpiWasmRuntime(instance);
    }
    if (typeof Response !== 'undefined' && source instanceof Response) {
      if (WebAssembly.instantiateStreaming) {
        const { instance } = await WebAssembly.instantiateStreaming(source, {});
        return new ZpiWasmRuntime(instance);
      }
      const bytes = await source.arrayBuffer();
      const { instance } = await WebAssembly.instantiate(bytes, {});
      return new ZpiWasmRuntime(instance);
    }
    const { instance } = await WebAssembly.instantiate(source, {});
    return new ZpiWasmRuntime(instance);
  }

  _writeBytes(bytes) {
    const ptr = this.exports.zpi_alloc(bytes.length);
    if (!ptr) throw new Error('zpi-core.wasm: allocation failed');
    new Uint8Array(this.exports.memory.buffer, ptr, bytes.length).set(bytes);
    return ptr;
  }

  _readResultText() {
    const ptr = this.exports.zpi_result_ptr();
    const len = this.exports.zpi_result_len();
    if (!len) return '';
    return decoder.decode(new Uint8Array(this.exports.memory.buffer, ptr, len));
  }

  _readResultJson() {
    const text = this._readResultText();
    return text ? JSON.parse(text) : null;
  }

  _withBytes(input, fn) {
    const bytes = typeof input === 'string' ? encoder.encode(input) : input;
    const ptr = bytes.length > 0 ? this._writeBytes(bytes) : 0;
    try {
      return fn(ptr, bytes.length);
    } finally {
      if (ptr) this.exports.zpi_free(ptr, bytes.length);
    }
  }

  version() {
    const rc = this.exports.zpi_version();
    const res = this._readResultJson();
    if (rc !== 0) throw new Error(res?.error || `zpi_version failed (${rc})`);
    return res;
  }

  createSession(config) {
    const payload = typeof config === 'string' ? config : JSON.stringify(config);
    const handle = this._withBytes(payload, (ptr, len) => this.exports.zpi_session_create(ptr, len));
    if (!handle) {
      const err = this._readResultJson();
      throw new Error(`zpi_session_create failed: ${err?.error || 'unknown error'}`);
    }
    return new ZpiWasmSession(this, handle);
  }

  /**
   * Sans-I/O MCP Streamable HTTP JSON-RPC 2.0 request encoder inside WASM.
   */
  encodeMcpRequest(request) {
    const payload = typeof request === 'string' ? request : JSON.stringify(request);
    const rc = this._withBytes(payload, (ptr, len) => this.exports.zpi_mcp_encode_request(ptr, len));
    const res = this._readResultJson();
    if (rc !== 0) throw new Error(res?.error || `encodeMcpRequest failed (${rc})`);
    return res;
  }

  /**
   * Sans-I/O MCP Streamable HTTP response decoder (JSON or `text/event-stream`) inside WASM.
   */
  decodeMcpResponse(response) {
    const payload = typeof response === 'string' ? response : JSON.stringify(response);
    const rc = this._withBytes(payload, (ptr, len) => this.exports.zpi_mcp_decode_response(ptr, len));
    const res = this._readResultJson();
    if (rc !== 0) throw new Error(res?.error || `decodeMcpResponse failed (${rc})`);
    return res;
  }

  /**
   * Sans-I/O MCP Server request handler inside WASM (for Cloudflare Workers / edge hosts).
   */
  handleMcpRequest(input) {
    const payload = typeof input === 'string' ? input : JSON.stringify(input);
    const rc = this._withBytes(payload, (ptr, len) => this.exports.zpi_mcp_handle_request(ptr, len));
    const res = this._readResultJson();
    if (rc !== 0) throw new Error(res?.error || `handleMcpRequest failed (${rc})`);
    return res;
  }

  /**
   * Encodes a host-executed MCP tool result into a JSON-RPC 2.0 `tools/call` response body.
   */
  encodeMcpToolResult(result) {
    const payload = typeof result === 'string' ? result : JSON.stringify(result);
    const rc = this._withBytes(payload, (ptr, len) => this.exports.zpi_mcp_encode_tool_result(ptr, len));
    const text = this._readResultText();
    if (rc !== 0) {
      let msg = text;
      try {
        msg = JSON.parse(text)?.error || text;
      } catch {}
      throw new Error(msg || `encodeMcpToolResult failed (${rc})`);
    }
    return text;
  }
}

export class ZpiWasmSession {
  constructor(runtime, handle) {
    this.rt = runtime;
    this.handle = handle;
  }

  _ensureOpen() {
    if (!this.handle) throw new Error('ZpiWasmSession is closed');
  }

  destroy() {
    if (this.handle) {
      this.rt.exports.zpi_session_destroy(this.handle);
      this.handle = 0;
    }
  }

  pushUser(textOrPayload) {
    this._ensureOpen();
    const payload = typeof textOrPayload === 'string' ? textOrPayload : JSON.stringify(textOrPayload);
    const rc = this.rt._withBytes(payload, (ptr, len) => this.rt.exports.zpi_session_push_user(this.handle, ptr, len));
    const res = this.rt._readResultJson();
    if (rc !== 0) throw new Error(res?.error || `pushUser failed (${rc})`);
    return res;
  }

  step() {
    this._ensureOpen();
    const rc = this.rt.exports.zpi_session_step(this.handle);
    const res = this.rt._readResultJson();
    if (rc !== 0) throw new Error(res?.error || `step failed (${rc})`);
    return res;
  }

  feedSse(chunk) {
    this._ensureOpen();
    const rc = this.rt._withBytes(chunk, (ptr, len) => this.rt.exports.zpi_session_feed_sse(this.handle, ptr, len));
    const res = this.rt._readResultJson();
    if (rc !== 0) throw new Error(res?.error || `feedSse failed (${rc})`);
    return res;
  }

  finishStream() {
    this._ensureOpen();
    const rc = this.rt.exports.zpi_session_finish_stream(this.handle);
    const res = this.rt._readResultJson();
    if (rc !== 0) throw new Error(res?.error || `finishStream failed (${rc})`);
    return res;
  }

  submitToolResult({ tool_call_id, tool_name, output, is_error = false, hint = '', images = undefined }) {
    this._ensureOpen();
    const body = { tool_call_id, tool_name, output, is_error, hint };
    if (images && images.length > 0) body.images = images;
    const rc = this.rt._withBytes(JSON.stringify(body), (ptr, len) =>
      this.rt.exports.zpi_session_submit_tool_result(this.handle, ptr, len),
    );
    const res = this.rt._readResultJson();
    if (rc !== 0) throw new Error(res?.error || `submitToolResult failed (${rc})`);
    return res;
  }

  stats() {
    this._ensureOpen();
    const rc = this.rt.exports.zpi_session_stats(this.handle);
    const res = this.rt._readResultJson();
    if (rc !== 0) throw new Error(res?.error || `stats failed (${rc})`);
    return res;
  }

  searchContext(query, opts = {}) {
    this._ensureOpen();
    const rc = this.rt._withBytes(JSON.stringify({ query, ...opts }), (ptr, len) =>
      this.rt.exports.zpi_session_search_context(this.handle, ptr, len),
    );
    const text = this.rt._readResultText();
    if (rc !== 0) {
      let errMsg = text;
      try {
        errMsg = JSON.parse(text)?.error || text;
      } catch {}
      throw new Error(errMsg || `searchContext failed (${rc})`);
    }
    return text;
  }

  /**
   * Plans context compaction. If `needed: true`, the session transitions to
   * `needs_compaction_request` so `step()` emits a compaction `http_request`.
   */
  requestCompaction(options = {}) {
    this._ensureOpen();
    const payload = JSON.stringify(options);
    const rc = this.rt._withBytes(payload, (ptr, len) => this.rt.exports.zpi_session_compact(this.handle, ptr, len));
    const res = this.rt._readResultJson();
    if (rc !== 0) throw new Error(res?.error || `requestCompaction failed (${rc})`);
    return res;
  }

  /**
   * High-level helper to run a full manual (or threshold-checked) compaction pass
   * over the provided SSE `transport`.
   */
  async compact({ force = true, instructions, transport, onEvent, onAction } = {}) {
    const plan = this.requestCompaction({ force, instructions });
    if (!plan.needed) return { compacted: false, plan };
    const req = this.step();
    if (onAction) onAction(req);
    if (req.action !== 'http_request') {
      throw new Error(`Expected http_request for compaction, got: ${req.action}`);
    }
    await transport(req, (chunk) => {
      const events = this.feedSse(chunk);
      if (onEvent) {
        for (const ev of events) onEvent(ev);
      }
    });
    const fin = this.finishStream();
    if (onAction) onAction({ action: 'stream_finished', ...fin });
    const done = this.step();
    return {
      compacted: Boolean(fin.compacted),
      plan,
      before_messages: fin.before_messages,
      after_messages: fin.after_messages,
      compactions: fin.compactions,
      summary: done.text || '',
      stats: done.stats || this.stats(),
    };
  }

  /**
   * Exports the full session snapshot (messages, thinking signatures, tool calls,
   * images, cumulative usage/compaction counters, and all BM25 `ctx_N` entries).
   */
  exportState() {
    this._ensureOpen();
    const rc = this.rt.exports.zpi_session_export_state(this.handle);
    const res = this.rt._readResultJson();
    if (rc !== 0) throw new Error(res?.error || `exportState failed (${rc})`);
    return res;
  }

  /**
   * Restores a previously exported session snapshot JSON/object into this session.
   */
  importState(state) {
    this._ensureOpen();
    const payload = typeof state === 'string' ? state : JSON.stringify(state);
    const rc = this.rt._withBytes(payload, (ptr, len) =>
      this.rt.exports.zpi_session_import_state(this.handle, ptr, len),
    );
    const res = this.rt._readResultJson();
    if (rc !== 0) throw new Error(res?.error || `importState failed (${rc})`);
    return res;
  }

  /**
   * Dynamically registers (or replaces) host / MCP tools on this live WASM session.
   */
  registerTools(tools, { namespace = '', replaceNamespace = Boolean(namespace) } = {}) {
    this._ensureOpen();
    const payload = JSON.stringify({
      namespace,
      replace_namespace: replaceNamespace,
      tools: tools || [],
    });
    const rc = this.rt._withBytes(payload, (ptr, len) =>
      this.rt.exports.zpi_session_register_tools(this.handle, ptr, len),
    );
    const res = this.rt._readResultJson();
    if (rc !== 0) throw new Error(res?.error || `registerTools failed (${rc})`);
    return res;
  }

  /**
   * Removes all previously registered tools belonging to `namespace`.
   */
  unregisterTools(namespace) {
    return this.registerTools([], { namespace, replaceNamespace: true });
  }

  /**
   * Safely aborts any in-flight stream, compaction, or partial tool batch and
   * returns the session state machine cleanly to `idle`.
   */
  abort({ keepPartialText = false } = {}) {
    this._ensureOpen();
    const payload = JSON.stringify({ keep_partial_text: Boolean(keepPartialText) });
    const rc = this.rt._withBytes(payload, (ptr, len) => this.rt.exports.zpi_session_abort(this.handle, ptr, len));
    const res = this.rt._readResultJson();
    if (rc !== 0) throw new Error(res?.error || `abort failed (${rc})`);
    return res;
  }

  /**
   * Hot-updates session settings (`provider`, `endpoint`, `model`, `api_key`,
   * `system_prompt`, `thinking_level`, `context_mode`, `compaction`, `output_schema`, ...)
   * while preserving conversation history, BM25 entries, and usage counters.
   */
  updateConfig(patch) {
    this._ensureOpen();
    const payload = typeof patch === 'string' ? patch : JSON.stringify(patch);
    const rc = this.rt._withBytes(payload, (ptr, len) =>
      this.rt.exports.zpi_session_update_config(this.handle, ptr, len),
    );
    const res = this.rt._readResultJson();
    if (rc !== 0) throw new Error(res?.error || `updateConfig failed (${rc})`);
    return res;
  }

  /**
   * Returns a lightweight structured message history (excluding raw BM25 blobs).
   */
  getMessages({ limit = 0, includeSystem = false } = {}) {
    this._ensureOpen();
    const payload = JSON.stringify({ limit, include_system: Boolean(includeSystem) });
    const rc = this.rt._withBytes(payload, (ptr, len) =>
      this.rt.exports.zpi_session_get_messages(this.handle, ptr, len),
    );
    const res = this.rt._readResultJson();
    if (rc !== 0) throw new Error(res?.error || `getMessages failed (${rc})`);
    return res;
  }

  /**
   * Rewinds conversation history by `turns` user turns (default 1), preserving
   * any leading system prompt and resetting active stream / pending tool state.
   */
  rewind(turns = 1) {
    this._ensureOpen();
    const payload = JSON.stringify({ turns });
    const rc = this.rt._withBytes(payload, (ptr, len) => this.rt.exports.zpi_session_rewind(this.handle, ptr, len));
    const res = this.rt._readResultJson();
    if (rc !== 0) throw new Error(res?.error || `rewind failed (${rc})`);
    return res;
  }

  /**
   * High-level async driver loop: pushes `userInput` and drives `step()` until
   * `done`, handling streaming LLM requests, automatic context compaction,
   * built-in in-WASM `context_search`/`context_read` calls, automatic schema
   * validation / `output_schema` retries, and sequential or parallel host tool calls.
   */
  async runTurn(
    userInput,
    {
      transport,
      executeTool,
      onEvent,
      onAction,
      onToolResult,
      maxSteps = 16,
      parallelTools = false,
      signal,
      keepPartialTextOnAbort = false,
    } = {},
  ) {
    this.pushUser(userInput);
    try {
      for (let i = 0; i < maxSteps; i++) {
        if (signal?.aborted) {
          this.abort({ keepPartialText: keepPartialTextOnAbort });
          throw signal.reason || new DOMException('Aborted', 'AbortError');
        }
        const action = this.step();
        if (onAction) onAction(action);

        if (action.action === 'http_request') {
          await transport(action, (chunk) => {
            const events = this.feedSse(chunk);
            if (onEvent) {
              for (const ev of events) onEvent(ev);
            }
          });
          const fin = this.finishStream();
          if (onAction) onAction({ action: 'stream_finished', ...fin });
        } else if (action.action === 'tool_calls') {
          const runOne = async (call) => {
            try {
              const res = await executeTool(call);
              return typeof res === 'string' ? { output: res, is_error: false } : res;
            } catch (err) {
              return { output: `Tool error: ${err?.message || String(err)}`, is_error: true };
            }
          };
          const results = parallelTools
            ? await Promise.all(action.calls.map(runOne))
            : await (async () => {
                const arr = [];
                for (const call of action.calls) arr.push(await runOne(call));
                return arr;
              })();
          for (let j = 0; j < action.calls.length; j++) {
            const call = action.calls[j];
            const normalized = results[j] || { output: '', is_error: false };
            const meta = this.submitToolResult({
              tool_call_id: call.id,
              tool_name: call.name,
              output: normalized.output ?? '',
              is_error: Boolean(normalized.is_error),
              hint: normalized.hint ?? '',
              images: normalized.images,
            });
            if (onToolResult) onToolResult(call, normalized, meta);
          }
        } else if (action.action === 'done' || action.action === 'idle') {
          return action;
        } else {
          throw new Error(`Unexpected action: ${JSON.stringify(action)}`);
        }
      }
      throw new Error(`Exceeded maxSteps (${maxSteps})`);
    } catch (err) {
      try {
        const st = this.stats();
        if (st.phase === 'streaming' || st.phase === 'needs_tool_results' || st.phase === 'needs_compaction_request') {
          this.abort({ keepPartialText: keepPartialTextOnAbort });
        }
      } catch {}
      throw err;
    }
  }
}

function isRetryableStatus(status) {
  return status === 429 || status === 500 || status === 502 || status === 503 || status === 504;
}

function sleepAbortable(ms, signal) {
  return new Promise((resolve, reject) => {
    if (signal?.aborted) return reject(signal.reason || new DOMException('Aborted', 'AbortError'));
    const timer = setTimeout(() => {
      signal?.removeEventListener?.('abort', onAbort);
      resolve();
    }, ms);
    const onAbort = () => {
      clearTimeout(timer);
      reject(signal.reason || new DOMException('Aborted', 'AbortError'));
    };
    signal?.addEventListener?.('abort', onAbort, { once: true });
  });
}

/**
 * Default browser / Cloudflare Workers / Node 20+ `fetch()` SSE transport
 * with exponential backoff retries on 429 / 5xx / transient network errors.
 */
export async function fetchSseTransport(
  httpReq,
  onChunk,
  { signal, retries = 2, baseDelayMs = 500, fetchImpl = globalThis.fetch?.bind(globalThis), onRetry = null } = {},
) {
  let attempt = 0;
  while (true) {
    let resp;
    try {
      resp = await fetchImpl(httpReq.url, {
        method: httpReq.method || 'POST',
        headers: httpReq.headers,
        body: httpReq.body,
        signal,
      });
    } catch (err) {
      if (signal?.aborted || attempt >= retries) throw err;
      const delay = baseDelayMs * Math.pow(2, attempt);
      attempt++;
      if (onRetry) onRetry({ attempt, delayMs: delay, error: err });
      await sleepAbortable(delay, signal);
      continue;
    }

    if (!resp.ok) {
      const errText = await resp.text().catch(() => '');
      if (isRetryableStatus(resp.status) && attempt < retries && !signal?.aborted) {
        const retryAfterSec = Number(resp.headers?.get?.('retry-after'));
        const delay = Number.isFinite(retryAfterSec) && retryAfterSec > 0
          ? Math.min(retryAfterSec * 1000, 30_000)
          : baseDelayMs * Math.pow(2, attempt);
        attempt++;
        if (onRetry) onRetry({ attempt, delayMs: delay, status: resp.status });
        await sleepAbortable(delay, signal);
        continue;
      }
      throw new Error(`HTTP ${resp.status} ${resp.statusText}: ${errText.slice(0, 400)}`);
    }

    if (!resp.body) {
      const text = await resp.text();
      onChunk(text);
      return;
    }
    const reader = resp.body.getReader();
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      if (value && value.byteLength > 0) onChunk(value);
    }
    return;
  }
}

/**
 * Zero-dependency Streamable HTTP MCP client driven by `zpi-core.wasm`
 * (`zpi_mcp_encode_request` / `zpi_mcp_decode_response`).
 *
 * Works in browsers, Chrome extensions, Cloudflare Workers, Deno, Bun, and Node.
 */
export class ZpiMcpClient {
  constructor(
    runtime,
    {
      url,
      token = '',
      headers = {},
      namespace = 'mcp',
      clientName = 'zpi-wasm',
      clientVersion = '',
      protocolVersion = '2025-11-25',
      fetchImpl = globalThis.fetch?.bind(globalThis),
      onTraffic = null,
    } = {},
  ) {
    if (!runtime) throw new Error('ZpiMcpClient requires a ZpiWasmRuntime instance');
    if (!url) throw new Error('ZpiMcpClient requires an MCP server URL');
    this.rt = runtime;
    this.url = url;
    this.token = token;
    this.extraHeaders = headers;
    this.namespace = namespace;
    this.clientName = clientName;
    this.clientVersion = clientVersion;
    this.protocolVersion = protocolVersion;
    this.fetchImpl = fetchImpl;
    this.onTraffic = onTraffic;
    this.sessionId = '';
    this.serverInfo = null;
    this.instructions = '';
    this.tools = [];
    this._nextId = 1;
    this._exposedToOriginal = new Map();
  }

  _buildHeaders(encodedHeaders) {
    const merged = { ...(encodedHeaders || {}), ...(this.extraHeaders || {}) };
    if (this.token && !merged.Authorization && !merged.authorization) {
      merged.Authorization = `Bearer ${this.token}`;
    }
    return merged;
  }

  async _sendRpc(reqSpec, { kind = 'raw', signal } = {}) {
    const id = reqSpec.method?.startsWith('notifications/') ? undefined : this._nextId++;
    const encoded = this.rt.encodeMcpRequest({
      ...reqSpec,
      ...(id !== undefined ? { id } : {}),
      session_id: this.sessionId || undefined,
      protocol_version: this.protocolVersion,
      client_name: this.clientName,
      ...(this.clientVersion ? { client_version: this.clientVersion } : {}),
    });
    const headers = this._buildHeaders(encoded.headers);
    if (this.onTraffic) {
      this.onTraffic({ direction: 'request', url: this.url, method: reqSpec.method, id, body: encoded.body });
    }
    const resp = await this.fetchImpl(this.url, {
      method: encoded.method || 'POST',
      headers,
      body: encoded.body,
      signal,
      credentials: 'omit',
      redirect: 'error',
      cache: 'no-store',
      referrerPolicy: 'no-referrer',
    });
    const sid = resp.headers?.get?.('mcp-session-id') || resp.headers?.get?.('Mcp-Session-Id');
    if (sid) this.sessionId = sid;

    if (resp.status === 202 || resp.status === 204) {
      if (resp.status === 202) await resp.arrayBuffer().catch(() => {});
      return { ok: true, empty: true };
    }
    const text = await resp.text();
    if (!resp.ok) {
      throw new Error(`MCP server HTTP ${resp.status}: ${text.slice(0, 300)}`);
    }
    const contentType = resp.headers?.get?.('content-type') || 'application/json';
    const decoded = this.rt.decodeMcpResponse({
      content_type: contentType,
      body: text,
      ...(id !== undefined ? { expected_id: id } : {}),
      kind,
    });
    if (this.onTraffic) {
      this.onTraffic({ direction: 'response', status: resp.status, contentType, decoded });
    }
    if (!decoded.ok) {
      const msg = decoded.error?.message || JSON.stringify(decoded.error || decoded);
      throw new Error(`MCP error (${decoded.error?.code ?? 'unknown'}): ${msg}`);
    }
    return decoded;
  }

  async connect({ signal } = {}) {
    const init = await this._sendRpc({ method: 'initialize' }, { kind: 'initialize', signal });
    this.protocolVersion = init.protocol_version || this.protocolVersion;
    this.serverInfo = init.server_info || null;
    this.instructions = init.instructions || '';
    await this._sendRpc({ method: 'notifications/initialized' }, { kind: 'raw', signal }).catch(() => {});
    const tools = await this.listTools({ signal });
    return {
      protocolVersion: this.protocolVersion,
      serverInfo: this.serverInfo,
      sessionId: this.sessionId,
      instructions: this.instructions,
      tools,
    };
  }

  async listTools({ signal } = {}) {
    const res = await this._sendRpc({ method: 'tools/list' }, { kind: 'tools_list', signal });
    this.tools = Array.isArray(res.tools) ? res.tools : [];
    return this.tools;
  }

  async callTool(name, args = {}, { signal } = {}) {
    const originalName = this._exposedToOriginal.get(name) || name;
    const res = await this._sendRpc(
      {
        method: 'tools/call',
        params: { name: originalName, arguments: args || {} },
      },
      { kind: 'tools_call', signal },
    );
    return {
      output: res.output ?? '',
      is_error: Boolean(res.is_error),
      images: res.images,
      hint: `mcp:${originalName}`,
      raw_result: res.raw_result,
    };
  }

  /**
   * Registers all discovered MCP tools on `session` under `namespace` and returns
   * a routing helper for `session.runTurn({ executeTool })`.
   */
  attachToSession(session, { namespace = this.namespace } = {}) {
    this.namespace = namespace;
    const reg = session.registerTools(this.tools, { namespace, replaceNamespace: true });
    this._exposedToOriginal.clear();
    for (const entry of reg.registered || []) {
      this._exposedToOriginal.set(entry.exposed_name, entry.original_name);
    }
    return {
      registered: reg.registered || [],
      totalTools: reg.total_tools,
      isMcpTool: (toolName) => this._exposedToOriginal.has(toolName),
      executeTool: async (call, fallback) => {
        if (this._exposedToOriginal.has(call.name)) {
          return this.callTool(call.name, call.arguments || {});
        }
        if (fallback) return fallback(call);
        return { output: `Unknown tool: ${call.name}`, is_error: true };
      },
    };
  }

  detachFromSession(session) {
    this._exposedToOriginal.clear();
    if (session && this.namespace) {
      return session.unregisterTools(this.namespace);
    }
    return null;
  }

  async close() {
    if (!this.sessionId) return;
    const headers = this._buildHeaders({
      'MCP-Protocol-Version': this.protocolVersion,
      'Mcp-Session-Id': this.sessionId,
    });
    this.sessionId = '';
    await this.fetchImpl(this.url, {
      method: 'DELETE',
      headers,
      credentials: 'omit',
      redirect: 'error',
      cache: 'no-store',
      referrerPolicy: 'no-referrer',
    }).catch(() => {});
  }
}

function constantTimeStringEql(a, b) {
  if (typeof a !== 'string' || typeof b !== 'string' || a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}

/**
 * Zero-dependency Web Standard (`Request` -> `Response`) Streamable HTTP MCP Server
 * driven by `zpi-core.wasm` (`zpi_mcp_handle_request` / `zpi_mcp_encode_tool_result`).
 *
 * Designed for Cloudflare Workers, Durable Objects, Deno, Bun, and Node Fetch servers.
 */
export class ZpiMcpServer {
  constructor(
    runtime,
    {
      name = 'zpi-edge-mcp',
      version = '0.5.8',
      instructions = '',
      tools = [],
      executeTool,
      bearerToken = '',
      corsOrigins = [],
      sessionId = '',
    } = {},
  ) {
    if (!runtime) throw new Error('ZpiMcpServer requires a ZpiWasmRuntime instance');
    this.rt = runtime;
    this.name = name;
    this.version = version;
    this.instructions = instructions;
    this.tools = tools;
    this.executeTool = executeTool;
    this.bearerToken = bearerToken;
    this.corsOrigins = Array.isArray(corsOrigins) ? corsOrigins : [];
    this.sessionId = sessionId || (globalThis.crypto?.randomUUID?.() ?? `zpi_mcp_${Date.now()}`);
  }

  _resolveCorsOrigin(origin) {
    if (!origin || this.corsOrigins.length === 0) return '';
    if (this.corsOrigins.includes('*')) return origin;
    return this.corsOrigins.includes(origin) ? origin : '';
  }

  _baseHeaders(corsOrigin, sessionId = '') {
    const h = {
      'Cache-Control': 'no-store',
      'X-Content-Type-Options': 'nosniff',
    };
    if (corsOrigin) {
      h['Access-Control-Allow-Origin'] = corsOrigin;
      h['Access-Control-Expose-Headers'] = 'Mcp-Session-Id';
      h['Access-Control-Allow-Private-Network'] = 'true';
      h['Vary'] = 'Origin';
    }
    if (sessionId) h['Mcp-Session-Id'] = sessionId;
    return h;
  }

  async handleFetch(request, env = undefined, ctx = undefined) {
    const origin = request.headers.get('origin') || '';
    const corsOrigin = this._resolveCorsOrigin(origin);

    if (request.method === 'OPTIONS') {
      if (origin && !corsOrigin) {
        return new Response(JSON.stringify({ error: 'Origin not allowed' }), {
          status: 403,
          headers: { 'Content-Type': 'application/json' },
        });
      }
      return new Response(null, {
        status: 204,
        headers: {
          ...this._baseHeaders(corsOrigin),
          'Access-Control-Allow-Methods': 'POST, DELETE, OPTIONS',
          'Access-Control-Allow-Headers': 'Content-Type, Authorization, Accept, Mcp-Session-Id, MCP-Protocol-Version',
          'Access-Control-Max-Age': '600',
        },
      });
    }

    if (origin && this.corsOrigins.length > 0 && !corsOrigin) {
      return new Response(JSON.stringify({ error: 'Origin not allowed' }), {
        status: 403,
        headers: { 'Content-Type': 'application/json' },
      });
    }

    if (this.bearerToken) {
      const auth = request.headers.get('authorization') || '';
      if (!constantTimeStringEql(auth, `Bearer ${this.bearerToken}`)) {
        return new Response(JSON.stringify({ error: 'Unauthorized' }), {
          status: 401,
          headers: { ...this._baseHeaders(corsOrigin), 'Content-Type': 'application/json' },
        });
      }
    }

    if (request.method === 'DELETE') {
      return new Response(null, { status: 204, headers: this._baseHeaders(corsOrigin) });
    }

    if (request.method !== 'POST') {
      return new Response(JSON.stringify({ error: 'Method not allowed' }), {
        status: 405,
        headers: { ...this._baseHeaders(corsOrigin), 'Content-Type': 'application/json' },
      });
    }

    const body = await request.text();
    const res = this.rt.handleMcpRequest({
      body,
      server_name: this.name,
      server_version: this.version,
      ...(this.instructions ? { instructions: this.instructions } : {}),
      tools: this.tools,
    });

    const reqSid = request.headers.get('mcp-session-id') || '';
    if (res.kind === 'notification') {
      return new Response(null, { status: 202, headers: this._baseHeaders(corsOrigin, reqSid) });
    }
    if (res.kind === 'response') {
      const sid = res.is_initialize ? this.sessionId : reqSid;
      return new Response(res.response_json, {
        status: res.http_status || 200,
        headers: { ...this._baseHeaders(corsOrigin, sid), 'Content-Type': 'application/json' },
      });
    }
    if (res.kind === 'tool_call') {
      let toolResult;
      try {
        if (!this.executeTool) throw new Error('No executeTool handler configured');
        const raw = await this.executeTool({ id: res.id, name: res.tool_name, arguments: res.arguments || {} }, { request, env, ctx });
        toolResult = typeof raw === 'string' ? { output: raw, is_error: false } : (raw || { output: '', is_error: false });
      } catch (err) {
        toolResult = { output: `Tool error: ${err?.message || String(err)}`, is_error: true };
      }
      const encoded = this.rt.encodeMcpToolResult({
        id: res.id,
        output: toolResult.output ?? '',
        is_error: Boolean(toolResult.is_error),
        images: toolResult.images,
      });
      return new Response(encoded, {
        status: 200,
        headers: { ...this._baseHeaders(corsOrigin, reqSid), 'Content-Type': 'application/json' },
      });
    }

    return new Response(JSON.stringify({ error: 'Internal MCP handler error' }), {
      status: 500,
      headers: { ...this._baseHeaders(corsOrigin), 'Content-Type': 'application/json' },
    });
  }
}
