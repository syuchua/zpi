import { spawn } from 'node:child_process';
import { EventEmitter } from 'node:events';

export class ZpiRpcError extends Error {
  /** @param {string} message @param {string} [code] @param {string} [command] */
  constructor(message, code, command) {
    super(message);
    this.name = 'ZpiRpcError';
    this.code = code ?? 'RpcError';
    this.command = command ?? '';
  }
}

export class ZpiRpcClient extends EventEmitter {
  /** @param {import('./index.d.ts').ZpiRpcClientOptions} [options] */
  constructor(options = {}) {
    super();
    this._binary = options.binary ?? 'zpi';
    this._args = options.args ?? [];
    this._cwd = options.cwd;
    this._env = options.env;
    this._child = null;
    this._pending = new Map();
    this._nextId = 1;
    this._buffer = '';
    this._closed = false;
  }

  /** Spawn `zpi --mode rpc` and optionally run `initialize`. */
  async start(initOptions) {
    if (this._child) throw new ZpiRpcError('Client already started', 'AlreadyStarted');
    const argv = ['--mode', 'rpc', ...this._args];
    const child = spawn(this._binary, argv, {
      cwd: this._cwd,
      env: this._env ?? process.env,
      stdio: ['pipe', 'pipe', 'pipe'],
    });
    this._child = child;
    this._closed = false;

    child.stdout.setEncoding('utf8');
    child.stdout.on('data', (chunk) => this._onData(chunk));
    child.stderr.setEncoding('utf8');
    child.stderr.on('data', (chunk) => this.emit('stderr', chunk));
    child.on('error', (err) => this._failAll(err));
    child.on('exit', (code, signal) => {
      this._closed = true;
      this._child = null;
      this._failAll(new ZpiRpcError(`zpi rpc exited (code=${code}, signal=${signal})`, 'ProcessExited'));
      this.emit('exit', { code, signal });
    });

    if (initOptions !== false) {
      return this.initialize(initOptions ?? {
        client: { name: '@zpi/rpc-sdk', version: '0.1.0' },
        capabilities: { approval: true, turnEvents: true, errorCodes: true },
      });
    }
    return null;
  }

  _onData(chunk) {
    this._buffer += chunk;
    let idx;
    while ((idx = this._buffer.indexOf('\n')) !== -1) {
      const line = this._buffer.slice(0, idx).replace(/\r$/, '');
      this._buffer = this._buffer.slice(idx + 1);
      if (!line.trim()) continue;
      let frame;
      try {
        frame = JSON.parse(line);
      } catch (err) {
        this.emit('protocol_error', err);
        continue;
      }
      if (frame && frame.type === 'response') {
        const entry = frame.id != null ? this._pending.get(frame.id) : null;
        if (entry) {
          this._pending.delete(frame.id);
          if (frame.success) entry.resolve(frame.data ?? null);
          else entry.reject(new ZpiRpcError(frame.error ?? 'RPC command failed', frame.error_code, frame.command));
        } else {
          this.emit('response', frame);
        }
      } else if (frame && typeof frame.type === 'string') {
        this.emit('event', frame);
        this.emit(frame.type, frame);
      }
    }
  }

  _failAll(err) {
    for (const entry of this._pending.values()) entry.reject(err);
    this._pending.clear();
  }

  /** Send a raw RPC request and resolve with `response.data`. */
  request(type, params = {}) {
    if (!this._child || this._closed) {
      return Promise.reject(new ZpiRpcError('RPC process is not running', 'NotRunning', type));
    }
    const id = `req_${this._nextId++}`;
    const payload = JSON.stringify({ id, type, ...params }) + '\n';
    return new Promise((resolve, reject) => {
      this._pending.set(id, { resolve, reject });
      this._child.stdin.write(payload, (err) => {
        if (err) {
          this._pending.delete(id);
          reject(err);
        }
      });
    });
  }

  initialize(params = {}) { return this.request('initialize', params); }
  getState() { return this.request('get_state'); }
  abort() { return this.request('abort'); }
  prompt(message, options = {}) { return this.request('prompt', { message, ...options }); }
  steer(message) { return this.request('steer', { message }); }
  approvalResponse(requestId, decision) { return this.request('approval_response', { requestId, decision }); }
  getModels() { return this.request('get_models'); }
  setModel(model, provider) { return this.request('set_model', provider ? { model, provider } : { model }); }
  setThinkingLevel(level) { return this.request('set_thinking_level', { level }); }
  newSession() { return this.request('new_session'); }
  resumeSession(path) { return this.request('resume_session', { path }); }
  listSessions() { return this.request('list_sessions'); }
  getMessages(options = {}) { return this.request('get_messages', options); }
  compact(focus) { return this.request('compact', focus != null ? { focus } : {}); }
  getTree(before) { return this.request('get_tree', before ? { before } : {}); }
  switchBranch(targetId, summarize = false) { return this.request('switch_branch', { targetId, summarize }); }
  getStats() { return this.request('get_stats'); }
  setPlanMode(enabled) { return this.request('set_plan_mode', { enabled }); }
  getTodos() { return this.request('get_todos'); }
  rewind(options = {}) { return this.request('rewind', options); }
  exportSession(path) { return this.request('export_session', path ? { path } : {}); }
  listSubagents() { return this.request('list_subagents'); }

  /**
   * Register an automatic handler for interactive `approval_request` events.
   * Returns an unsubscribe function. Handler exceptions fail closed as `'deny'`.
   */
  onApproval(handler) {
    const listener = async (req) => {
      let decision = 'deny';
      try {
        const res = await handler(req);
        if (res === 'allow_once' || res === 'allow_session' || res === 'deny') {
          decision = res;
        }
      } catch {
        decision = 'deny';
      }
      try {
        await this.approvalResponse(req.requestId, decision);
      } catch {
        // Ignore if the request was already aborted or process closed.
      }
    };
    this.on('approval_request', listener);
    return () => this.off('approval_request', listener);
  }

  /**
   * Submit a prompt and collect all events and streamed assistant text until
   * `turn_end` or `agent_settled`.
   */
  async promptAndWait(message, options = {}, timeoutMs = 120000) {
    const events = [];
    let text = '';
    const onEvent = (ev) => {
      events.push(ev);
      if (ev.type === 'provider_event' && ev.event && typeof ev.event.text_delta === 'string') {
        text += ev.event.text_delta;
      }
    };
    this.on('event', onEvent);
    try {
      const turnPromise = this.waitForTurnEnd(timeoutMs);
      const response = await this.prompt(message, options);
      if (response && (response.disposition === 'handled' || response.disposition === 'steered')) {
        return { response, turnEnd: null, text, events };
      }
      const turnEnd = await turnPromise;
      return { response, turnEnd, text, events };
    } finally {
      this.off('event', onEvent);
    }
  }

  /** Wait for the next terminal turn event (`turn_end` or `agent_settled`). */
  waitForTurnEnd(timeoutMs = 120000) {
    return new Promise((resolve, reject) => {
      const onEnd = (ev) => { cleanup(); resolve(ev); };
      const onExit = () => { cleanup(); reject(new ZpiRpcError('Process exited before turn ended', 'ProcessExited')); };
      const timer = setTimeout(() => { cleanup(); reject(new ZpiRpcError('Timed out waiting for turn end', 'Timeout')); }, timeoutMs);
      const cleanup = () => {
        clearTimeout(timer);
        this.off('turn_end', onEnd);
        this.off('agent_settled', onEnd);
        this.off('exit', onExit);
      };
      this.on('turn_end', onEnd);
      this.on('agent_settled', onEnd);
      this.on('exit', onExit);
    });
  }

  /** Gracefully close stdin and wait for the process to exit. */
  async close(timeoutMs = 5000) {
    const child = this._child;
    if (!child) return;
    return new Promise((resolve) => {
      const timer = setTimeout(() => {
        try { child.kill('SIGKILL'); } catch {}
        resolve();
      }, timeoutMs);
      child.once('exit', () => { clearTimeout(timer); resolve(); });
      try { child.stdin.end(); } catch {}
    });
  }
}

export default ZpiRpcClient;
