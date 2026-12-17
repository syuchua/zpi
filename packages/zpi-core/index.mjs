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
