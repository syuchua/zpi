#!/usr/bin/env node
import { createServer } from 'node:http';
import { randomBytes } from 'node:crypto';
import { existsSync, mkdirSync, readFileSync, realpathSync } from 'node:fs';
import { homedir } from 'node:os';
import { basename, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { parseArgs } from 'node:util';
import { once } from 'node:events';
import { ZpiRpcClient } from '../zpi-rpc-sdk/index.mjs';
import { workspaceFiles, WebError } from './host/files.mjs';
import { connectTurns } from './host/turns.mjs';

const assets = new Map([
  ['/', ['workspace.html', 'text/html']],
  ['/workspace.mjs', ['workspace.mjs', 'text/javascript']],
  ['/panel.mjs', ['panel.mjs', 'text/javascript']],
  ['/workspace.css', ['workspace.css', 'text/css']],
  ['/style.css', ['style.css', 'text/css']],
].map(([url, [name, type]]) => [url, { type, body: readFileSync(new URL(name, import.meta.url)) }]));

async function bodyOf(request) {
  const chunks = [];
  let bytes = 0;
  for await (const chunk of request) {
    bytes += chunk.length;
    if (bytes > 1024 * 1024) throw new WebError('Request too large.', 413);
    chunks.push(chunk);
  }
  try {
    const body = JSON.parse(Buffer.concat(chunks).toString());
    if (body && typeof body === 'object' && !Array.isArray(body)) return body;
  } catch {}
  throw new WebError('Invalid request.');
}

function describeError(error) {
  if (error instanceof WebError) return error.message;
  return ({
    ENOENT: 'Path not found.', EEXIST: 'File already exists.', ELOOP: 'Links are disabled.',
    EACCES: 'Access denied.', ProcessExited: 'Zpi exited. Restart the bridge.',
    NotRunning: 'Zpi offline. Restart the bridge.',
  })[error.code] || (error.name === 'ZpiRpcError' ? error.code : 'Workspace operation failed.');
}

export async function startBridge({ workspace, binary, edit = false, args = [], env = process.env }) {
  if (process.platform === 'win32') throw new WebError('Run the native bridge on macOS or Linux, including WSL.');
  const root = realpathSync(workspace);
  const files = workspaceFiles(root, edit);
  const auditDir = join(env.HOME || homedir(), '.zpi', 'web');
  mkdirSync(auditDir, { recursive: true, mode: 0o700 });
  const rpc = new ZpiRpcClient({ binary, cwd: root, env, args: [
    '--security=secure', '--audit-log', join(auditDir, 'audit.jsonl'), '--allow-capability=rpc.control',
    '--sandbox=workspace-write', '--env-isolation=strict', '--sandbox-network=off',
    '--no-plugins', '--no-mcp-config', ...args,
  ] });
  const turns = connectTurns(rpc);
  const token = randomBytes(24).toString('base64url');
  let init;
  try {
    init = await rpc.start({ client: { name: 'zpi-web', version: '0.1.0' },
      capabilities: { approval: true, turnEvents: true, errorCodes: true } });
    if (!init.capabilities.approval || !init.capabilities.turnEvents || init.capabilities.securityMode !== 'secure') {
      throw new WebError('This Zpi binary lacks secure RPC approval or turn events.');
    }
  } catch (error) {
    await rpc.close(500);
    throw error;
  }

  async function snapshot() {
    const state = await rpc.getState();
    const { messages, total } = await rpc.getMessages({ limit: 60 });
    return {
      root: basename(root), edit, version: init.zpiVersion, security: state.securityMode, sandbox: state.sandboxMode,
      model: state.model, thinking: state.thinkingLevel, session: state.sessionFile && basename(state.sessionFile),
      commands: init.commands, total,
      messages: messages.map(message => ({
        role: message.role, name: message.tool_name,
        text: message.content.map(part => part.text ?? (part.image ? '[Image]' : '')).join('').slice(0, 65536),
      })),
    };
  }

  let changing = false;
  async function action(url, body, response) {
    switch (url) {
      case '/api/stop': await turns.abort(); return {};
      case '/api/approval': await turns.approve(body); return {};
      case '/api/list': return files.list(body.path);
      case '/api/read': return files.read(body.path);
      case '/api/changes': return files.changes();
      case '/api/diff': return files.patch(body.path);
    }
    if (turns.busy() || changing) throw new WebError('Workspace busy. Wait for the active operation.', 409);
    changing = true;
    try {
      switch (url) {
        case '/api/turn': return turns.start(response, body.text);
        case '/api/save': return files.save(body);
        case '/api/state': break;
        case '/api/new': await rpc.newSession(); break;
        case '/api/sessions': {
          const { sessions } = await rpc.listSessions();
          return sessions.map(({ basename, preview, messageCount }) => ({ basename, preview, messageCount }));
        }
        case '/api/resume': {
          const { sessions } = await rpc.listSessions();
          const choice = sessions.find(item => item.basename === body.session);
          if (!choice) throw new WebError('Unknown workspace session.');
          await rpc.resumeSession(choice.path);
          break;
        }
        case '/api/models': return (await rpc.getModels()).models;
        case '/api/model': {
          const { models } = await rpc.getModels();
          if (!models.some(item => item.id === body.id && item.provider === body.provider)) throw new WebError('Unknown model.');
          await rpc.setModel(body.id, body.provider);
          break;
        }
        case '/api/thinking':
          if (!['off', 'minimal', 'low', 'medium', 'high', 'xhigh', 'max'].includes(body.level)) throw new WebError('Invalid level.');
          await rpc.setThinkingLevel(body.level);
          break;
        default: throw new WebError('Unknown operation.', 404);
      }
      return await snapshot();
    } finally { changing = false; }
  }

  let origin;
  const server = createServer(async (request, response) => {
    response.setHeader('Cache-Control', 'no-store');
    response.setHeader('X-Content-Type-Options', 'nosniff');
    response.setHeader('Content-Security-Policy', "default-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'");
    response.setHeader('Cross-Origin-Resource-Policy', 'same-origin');
    response.setHeader('Referrer-Policy', 'no-referrer');
    try {
      const { headers, method, url } = request;
      if ('http://' + headers.host !== origin) throw new WebError('Invalid host.', 403);
      if (method === 'GET' && assets.has(url)) {
        const asset = assets.get(url);
        return response.writeHead(200, { 'Content-Type': asset.type + '; charset=utf-8' }).end(asset.body);
      }
      if (method !== 'POST' || headers.origin !== origin || headers['content-type'] !== 'application/json'
        || headers.authorization !== 'Bearer ' + token) throw new WebError('Check the terminal pairing code.', 403);
      const body = await bodyOf(request);
      if (response.destroyed) return;
      const result = await action(url, body, response);
      if (!response.headersSent) response.writeHead(200, { 'Content-Type': 'application/json' }).end(JSON.stringify(result));
    } catch (error) {
      if (response.headersSent) return response.destroy();
      response.writeHead(error.status ?? 400, { 'Content-Type': 'application/json' }).end(JSON.stringify({ error: describeError(error) }));
    }
  });
  server.listen(0, '127.0.0.1');
  try { await once(server, 'listening'); }
  catch (error) { await rpc.close(); throw error; }
  origin = 'http://127.0.0.1:' + server.address().port;
  return { origin, token, async close() {
    server.close();
    server.closeAllConnections();
    void turns.abort();
    await rpc.close();
  } };
}

if (import.meta.main) {
  const { values } = parseArgs({ options: {
    workspace: { type: 'string', default: '.' }, binary: { type: 'string' }, edit: { type: 'boolean' },
    provider: { type: 'string' }, model: { type: 'string' }, endpoint: { type: 'string' }, help: { type: 'boolean' },
  } });
  if (values.help) {
    console.log('node packages/zpi-web/bridge.mjs [--workspace DIR] [--edit] [--binary PATH] [--provider ID] [--model ID] [--endpoint URL]');
  } else {
    const built = fileURLToPath(new URL('../../zig-out/bin/zpi', import.meta.url));
    const binary = values.binary ? resolve(values.binary) : existsSync(built) ? built : 'zpi';
    const args = ['provider', 'model', 'endpoint'].flatMap(key => values[key] ? ['--' + key, values[key]] : []);
    try {
      const bridge = await startBridge({ ...values, binary, args });
      console.log('Zpi Web  ' + bridge.origin + '\nWorkspace  ' + realpathSync(values.workspace)
        + '\nFile panel  ' + (values.edit ? 'editable' : 'read-only') + '\nPairing code  ' + bridge.token);
      const stop = () => { void bridge.close(); };
      process.once('SIGINT', stop);
      process.once('SIGTERM', stop);
    } catch (error) {
      console.error('Cannot start Zpi Web. Check zpi, model configuration and secure sandbox support.', error.code || error.message);
      process.exitCode = 1;
    }
  }
}
