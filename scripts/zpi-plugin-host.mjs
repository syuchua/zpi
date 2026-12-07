#!/usr/bin/env node
// First-party Zpi plugin worker. The parent owns timeouts, policy and the catalog.
import { writeSync } from 'node:fs';
import { pathToFileURL } from 'node:url';
import { isAbsolute } from 'node:path';
import { Console } from 'node:console';

const MAX_FRAME = 1024 * 1024;
const [nodeMajor, nodeMinor] = process.versions.node.split('.').map(Number);
if (nodeMajor < 20) {
  process.stderr.write('Zpi JS plugins require Node 20.0.0 or newer (.mts plugins require Node 22.18+ / 24+).\n');
  process.exit(2);
}
function supportsNativeTypeScript() {
  return nodeMajor >= 24 || (nodeMajor === 22 && nodeMinor >= 18);
}
const MAX_STRING = 256 * 1024;
const NAME = /^[a-z][a-z0-9-]{0,23}$/;
const CAPABILITIES = ['tools', 'commands', 'session_hooks', 'cancel', 'progress'];
const utf8 = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true });
const exit = process.exit.bind(process);
const abort = AbortController.prototype.abort;
const output = new Console(process.stderr);
globalThis.console = output;

function requireValue(condition) {
  if (!condition) throw new Error('InvalidPluginRecord');
}
function text(s, limit, required = false) {
  requireValue(typeof s === 'string' && (!required || s.length > 0) && s.isWellFormed() && Buffer.byteLength(s) <= limit);
  return s;
}
function isRecord(x) {
  return x !== null && typeof x === 'object' && !Array.isArray(x);
}
function name(s) {
  requireValue(typeof s === 'string' && NAME.test(s) && s.trim() === s);
  return s;
}
function shape(x, required, optional = []) {
  requireValue(isRecord(x) && required.every(k => Object.hasOwn(x, k)) &&
    Object.keys(x).every(k => required.includes(k) || optional.includes(k)));
}

// JSON.parse alone loses duplicate keys and accepts escaped lone surrogates.
// This pass checks structure before constructing the decoded object.
function parseFrame(bytes) {
  const s = utf8.decode(bytes);
  let i = 0, nodes = 0, strings = 0;
  const number = /-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?/y;
  function space() { while (s[i] === ' ' || s[i] === '\t' || s[i] === '\r') i++; }
  function string() {
    const start = i++;
    while (i < s.length) {
      const c = s[i++];
      if (c === '\\') { i++; continue; }
      if (c !== '"') continue;
      const value = text(JSON.parse(s.slice(start, i)), MAX_STRING);
      strings += Buffer.byteLength(value);
      requireValue(strings <= 512 * 1024);
      return value;
    }
    throw new Error('UnterminatedString');
  }
  function value(depth) {
    requireValue(depth <= 64 && ++nodes <= 65536);
    space();
    const c = s[i];
    if (c === '"') { string(); return; }
    if (c === '{' || c === '[') {
      i++;
      space();
      const object = c === '{';
      const end = object ? '}' : ']';
      const keys = object ? new Set() : null;
      if (s[i] === end) { i++; return; }
      while (true) {
        if (object) {
          requireValue(s[i] === '"');
          const key = string();
          requireValue(!keys.has(key));
          keys.add(key);
          space();
          requireValue(s[i++] === ':');
        }
        value(depth + 1);
        space();
        if (s[i] === end) { i++; return; }
        requireValue(s[i++] === ',');
        space();
      }
    }
    for (const literal of ['true', 'false', 'null']) {
      if (s.startsWith(literal, i)) { i += literal.length; return; }
    }
    number.lastIndex = i;
    const match = number.exec(s);
    requireValue(match);
    const n = Number(match[0]);
    requireValue(Number.isFinite(n) && (!Number.isInteger(n) || Number.isSafeInteger(n)));
    i = number.lastIndex;
  }
  value(0);
  space();
  requireValue(i === s.length);
  return JSON.parse(s);
}

function snapshot(value) {
  let nodes = 0, strings = 0;
  const seen = new Set();
  function copy(v, depth) {
    requireValue(depth <= 60 && ++nodes <= 65000);
    if (v === null || typeof v === 'boolean') return v;
    if (typeof v === 'string') {
      strings += Buffer.byteLength(text(v, MAX_STRING));
      requireValue(strings <= 512 * 1024);
      return v;
    }
    if (typeof v === 'number') {
      requireValue(Number.isFinite(v) && (!Number.isInteger(v) || Number.isSafeInteger(v)));
      return v;
    }
    requireValue(typeof v === 'object' && !seen.has(v));
    seen.add(v);
    try {
      if (Array.isArray(v)) {
        requireValue(v.length <= 65000 && Reflect.ownKeys(v).length === v.length + 1);
        const out = [];
        for (let i = 0; i < v.length; i++) {
          const item = Object.getOwnPropertyDescriptor(v, i);
          requireValue(item && 'value' in item && item.enumerable);
          out.push(copy(item.value, depth + 1));
        }
        return out;
      }
      const proto = Object.getPrototypeOf(v);
      requireValue(proto === Object.prototype || proto === null);
      const out = Object.create(null);
      for (const k of Reflect.ownKeys(v)) {
        strings += Buffer.byteLength(text(k, MAX_STRING));
        requireValue(strings <= 512 * 1024);
        const item = Object.getOwnPropertyDescriptor(v, k);
        requireValue(item && 'value' in item && item.enumerable);
        out[k] = copy(item.value, depth + 1);
      }
      return out;
    } finally { seen.delete(v); }
  }
  return copy(value, 0);
}

function send(record) {
  const buf = Buffer.from(JSON.stringify(record) + '\n');
  requireValue(buf.length <= MAX_FRAME);
  let offset = 0;
  while (offset < buf.length) offset += writeSync(1, buf, offset, buf.length - offset);
}

const [, , mode, pluginId, ...extra] = process.argv;
requireValue(mode === '--worker' && extra.length === 0 && name(pluginId));
let ready = false, setupStarted = false, setupDone = false, registering = false, registrationFailed = false;
let active = null, lastId = 0, session = null, dispose = null;
const tools = new Map(), commands = new Map(), hooks = new Map();

function register(fn) {
  if (!registering) throw new Error('RegistrationClosed');
  try { return fn(); }
  catch (err) { registrationFailed = true; throw err; }
}
function contribution(map, definition, tool) {
  register(() => {
    shape(definition, tool ? ['name', 'description', 'parameters', 'run'] : ['name', 'description', 'run']);
    const localName = name(definition.name);
    requireValue(map.size < 32 && !map.has(localName) && typeof definition.run === 'function');
    const meta = { name: localName, description: text(definition.description, 512, true) };
    if (tool) {
      meta.parameters = snapshot(definition.parameters);
      requireValue(isRecord(meta.parameters) && meta.parameters.type === 'object');
    }
    map.set(localName, { meta, run: definition.run });
  });
}
const api = Object.freeze({
  tool: def => contribution(tools, def, true),
  command: def => contribution(commands, def, false),
  on: (event, fn) => register(() => {
    requireValue(['session_open', 'session_close', 'turn_end', 'tool_result', 'context_snippet', 'render_block'].includes(event) && !hooks.has(event) && typeof fn === 'function');
    hooks.set(event, fn);
  }),
  onDispose: fn => register(() => { requireValue(dispose === null && typeof fn === 'function'); dispose = fn; }),
});

function sessionView(value) {
  shape(value, ['id', 'cwd']);
  text(value.id, 128, true);
  text(value.cwd, 4096, true);
  requireValue(isAbsolute(value.cwd));
  return Object.freeze({ id: value.id, cwd: value.cwd });
}
function sameSession(value) {
  const current = sessionView(value);
  requireValue(session && session.id === current.id && session.cwd === current.cwd);
}
function ctx(call, withProgress) {
  const signal = call.controller.signal;
  const context = { signal, session };
  if (withProgress) context.progress = value => {
    requireValue(active === call && !call.settled && !call.canceled);
    text(value, 8 * 1024);
    const size = Buffer.byteLength(value);
    requireValue(call.updates < 1024 && call.progressBytes + size <= MAX_FRAME);
    call.updates++;
    call.progressBytes += size;
    send({ type: 'progress', id: call.id, text: value });
  };
  return Object.freeze(context);
}

// Validate request shape and state before calling any plugin code.
function validateRequest(op, p) {
  switch (op) {
    case 'setup':
      requireValue(!setupStarted);
      shape(p, ['entry', 'pluginId', 'version', 'apiMajor']);
      text(p.entry, 4096, true);
      text(p.version, 64, true);
      requireValue(p.pluginId === pluginId && p.apiMajor === 1 && isAbsolute(p.entry) && /\.(mjs|mts)$/.test(p.entry));
      return;
    case 'session_open':
      requireValue(setupDone && session === null);
      shape(p, ['session', 'reason']);
      requireValue(['startup', 'new', 'resume'].includes(p.reason));
      sessionView(p.session);
      return;
    case 'session_close':
      shape(p, ['session', 'reason']);
      requireValue(['new', 'resume', 'exit'].includes(p.reason));
      sameSession(p.session);
      return;
    case 'turn_end':
      shape(p, ['session', 'reason', 'hasToolCalls']);
      text(p.reason, 64, true);
      requireValue(typeof p.hasToolCalls === 'boolean');
      sameSession(p.session);
      return;
    case 'tool_result':
      shape(p, ['session', 'tool', 'isError', 'summary'], ['path']);
      text(p.tool, 128, true);
      requireValue(typeof p.isError === 'boolean');
      text(p.summary, 4096);
      if (Object.hasOwn(p, 'path')) text(p.path, 1024);
      sameSession(p.session);
      return;
    case 'context_snippet':
      shape(p, ['session', 'reason']);
      requireValue(['startup', 'compaction', 'new', 'resume'].includes(p.reason));
      sameSession(p.session);
      return;
    case 'render_block':
      shape(p, ['session', 'kind', 'lang', 'content', 'width', 'colorMode'], ['theme']);
      requireValue(['mermaid', 'latex', 'code'].includes(p.kind));
      text(p.lang, 128);
      text(p.content, 64 * 1024);
      requireValue(Number.isSafeInteger(p.width) && p.width >= 1 && p.width <= 1024);
      requireValue(['truecolor', 'ansi256', 'ansi16', 'none'].includes(p.colorMode));
      if (Object.hasOwn(p, 'theme')) text(p.theme, 64);
      sameSession(p.session);
      return;
    case 'tool_execute':
      shape(p, ['name', 'callId', 'arguments', 'session']);
      text(p.callId, MAX_STRING, true);
      requireValue(tools.has(p.name) && isRecord(p.arguments));
      sameSession(p.session);
      return;
    case 'command_execute':
      shape(p, ['name', 'arguments', 'session']);
      requireValue(commands.has(p.name));
      text(p.arguments, 8192);
      sameSession(p.session);
      return;
    case 'dispose':
      shape(p, []);
      requireValue(setupStarted && session === null);
      return;
    default: throw new Error('UnknownPluginOperation');
  }
}

async function invoke(call, op, p) {
  switch (op) {
    case 'setup': {
      setupStarted = true;
      if (p.entry.endsWith('.mts') && !supportsNativeTypeScript()) {
        throw new Error('TypeScriptPluginsRequireNode22_18Plus');
      }
      const module = await import(pathToFileURL(p.entry).href);
      requireValue(typeof module.default === 'function');
      registering = true;
      try { requireValue((await module.default(api)) === undefined && !registrationFailed); }
      finally { registering = false; }
      const result = snapshot({
        tools: [...tools.values()].map(x => x.meta),
        commands: [...commands.values()].map(x => x.meta),
        hooks: [...hooks.keys()],
      });
      const frame = { type: 'response', id: call.id, ok: true, result };
      requireValue(Buffer.byteLength(JSON.stringify(frame)) < MAX_FRAME);
      setupDone = !call.canceled;
      return result;
    }
    case 'session_open':
      session = sessionView(p.session);
      await hooks.get(op)?.(Object.freeze({ reason: p.reason }), ctx(call, false));
      return null;
    case 'session_close':
      try { await hooks.get(op)?.(Object.freeze({ reason: p.reason }), ctx(call, false)); }
      finally { session = null; }
      return null;
    case 'turn_end':
      await hooks.get(op)?.(Object.freeze({ reason: p.reason, hasToolCalls: p.hasToolCalls }), ctx(call, false));
      return null;
    case 'tool_result': {
      const ev = Object.hasOwn(p, 'path')
        ? Object.freeze({ tool: p.tool, isError: p.isError, summary: p.summary, path: p.path })
        : Object.freeze({ tool: p.tool, isError: p.isError, summary: p.summary });
      const returned = await hooks.get(op)?.(ev, ctx(call, false));
      if (returned === undefined || returned === null) return null;
      try {
        const result = snapshot(returned);
        shape(result, ['appendNote']);
        text(result.appendNote, 2048);
        return result.appendNote.trim().length > 0 ? result : null;
      } catch { call.invalidResult = true; throw new Error('InvalidPluginResult'); }
    }
    case 'context_snippet': {
      const returned = await hooks.get(op)?.(Object.freeze({ reason: p.reason }), ctx(call, false));
      if (returned === undefined || returned === null) return null;
      try {
        const result = snapshot(returned);
        shape(result, ['text']);
        text(result.text, 4096);
        return result.text.trim().length > 0 ? result : null;
      } catch { call.invalidResult = true; throw new Error('InvalidPluginResult'); }
    }
    case 'render_block': {
      const ev = Object.freeze({
        kind: p.kind,
        lang: p.lang,
        content: p.content,
        width: p.width,
        colorMode: p.colorMode,
        ...(Object.hasOwn(p, 'theme') ? { theme: p.theme } : {}),
      });
      const returned = await hooks.get(op)?.(ev, ctx(call, false));
      if (returned === undefined || returned === null) return null;
      try {
        const result = snapshot(returned);
        shape(result, ['text']);
        text(result.text, 128 * 1024);
        return result.text.length > 0 ? result : null;
      } catch { call.invalidResult = true; throw new Error('InvalidPluginResult'); }
    }
    case 'dispose': {
      const callback = dispose;
      dispose = null;
      await callback?.();
      return null;
    }
    default: {
      const tool = op === 'tool_execute';
      const { run } = (tool ? tools : commands).get(p.name);
      const returned = await run(p.arguments, ctx(call, true));
      try {
        const result = snapshot(returned);
        shape(result, ['text'], tool ? ['details'] : []);
        text(result.text, 50 * 1024);
        if (Object.hasOwn(result, 'details')) requireValue(Buffer.byteLength(JSON.stringify(result.details)) <= 16 * 1024);
        return result;
      } catch { call.invalidResult = true; throw new Error('InvalidPluginResult'); }
    }
  }
}

async function run(call, op, p) {
  let result, code;
  try { result = await invoke(call, op, p); }
  catch { code = op === 'setup' ? 'SETUP_FAILED' : call.invalidResult ? 'INVALID_RESULT' : 'HANDLER_FAILED'; }
  if (call.canceled) {
    code = 'CANCELED';
    if (op === 'setup') setupDone = false;
  }
  call.settled = true;
  active = null;
  send(code ? { type: 'response', id: call.id, ok: false, error: { code } } :
    { type: 'response', id: call.id, ok: true, result });
  if (op === 'dispose') exit(0);
}

function accept(frame) {
  requireValue(isRecord(frame));
  if (!ready) {
    shape(frame, ['type', 'protocolMajor', 'protocolMinor', 'pluginId', 'capabilities']);
    requireValue(frame.type === 'hello_ok' && frame.pluginId === pluginId && frame.protocolMajor === 1 && frame.protocolMinor === 0 &&
      Array.isArray(frame.capabilities) && frame.capabilities.length === CAPABILITIES.length &&
      CAPABILITIES.every(cap => frame.capabilities.includes(cap)));
    ready = true;
    return;
  }
  requireValue(Number.isSafeInteger(frame.id) && frame.id > 0);
  if (frame.type === 'cancel') {
    shape(frame, ['type', 'id', 'reason']);
    requireValue(['user', 'deadline', 'shutdown'].includes(frame.reason));
    if (active && frame.id === active.id) {
      if (!active.canceled) {
        active.canceled = true;
        abort.call(active.controller);
      }
    } else requireValue(frame.id === lastId && active === null);
    return;
  }
  shape(frame, ['type', 'id', 'op', 'payload']);
  requireValue(frame.type === 'request' && active === null && frame.id > lastId);
  validateRequest(frame.op, frame.payload);
  lastId = frame.id;
  active = { id: frame.id, controller: new AbortController(), canceled: false, settled: false, updates: 0, progressBytes: 0 };
  void run(active, frame.op, frame.payload).catch(() => exit(1));
}

const pending = Buffer.allocUnsafe(MAX_FRAME);
let length = 0;
send({ type: 'hello', protocolMajor: 1, protocolMinor: 0, pluginApiMajor: 1, pluginId, capabilities: CAPABILITIES, requires: ['cancel'] });
process.stdin.on('data', chunk => {
  try {
    let offset = 0;
    while (offset < chunk.length) {
      const newline = chunk.indexOf(10, offset);
      const end = newline === -1 ? chunk.length : newline;
      requireValue(length + end - offset < MAX_FRAME);
      chunk.copy(pending, length, offset, end);
      length += end - offset;
      if (newline === -1) return;
      accept(parseFrame(pending.subarray(0, length)));
      length = 0;
      offset = newline + 1;
    }
  } catch { exit(1); }
});
// An absent parent cannot coordinate cleanup. Never keep running callbacks.
process.stdin.on('end', () => exit(1));
process.stdin.on('error', () => exit(1));
