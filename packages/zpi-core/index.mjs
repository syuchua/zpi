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
   * High-level async driver loop: pushes `userInput` and drives `step()` until
   * `done`, handling streaming LLM requests, automatic context compaction,
   * built-in in-WASM `context_search`/`context_read` calls, and host tool calls.
   */
  async runTurn(userInput, { transport, executeTool, onEvent, onAction, onToolResult, maxSteps = 16 } = {}) {
    this.pushUser(userInput);
    for (let i = 0; i < maxSteps; i++) {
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
        for (const call of action.calls) {
          let result;
          try {
            result = await executeTool(call);
          } catch (err) {
            result = { output: `Tool error: ${err?.message || String(err)}`, is_error: true };
          }
          const normalized = typeof result === 'string' ? { output: result, is_error: false } : result;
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
  }
}

/**
 * Default browser / Cloudflare Workers / Node 20+ `fetch()` SSE transport.
 */
export async function fetchSseTransport(httpReq, onChunk, { signal } = {}) {
  const resp = await fetch(httpReq.url, {
    method: httpReq.method || 'POST',
    headers: httpReq.headers,
    body: httpReq.body,
    signal,
  });
  if (!resp.ok) {
    const errText = await resp.text().catch(() => '');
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
