#!/usr/bin/env node
/**
 * Local dev server for `examples/wasm-browser/`.
 * - Serves `index.html`, `zpi-wasm.js`, and `zig-out/bin/zpi-core.wasm`.
 * - Provides safe localhost mock endpoints (`/mock-api/*`) for HTTP header/config audit tools.
 * - Provides a localhost-only dev proxy (`/api/local-profiles`, `/api/local-llm`) that reads
 *   `~/.zpi/agent/models.json` server-side so browser tests can run real LLM models without
 *   exposing API keys in browser JS or hitting third-party CORS walls.
 */
import http from 'node:http';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const wasmPath = path.resolve(__dirname, '../../zig-out/bin/zpi-core.wasm');
const bindingPath = path.resolve(__dirname, '../../packages/zpi-core/index.mjs');
const port = Number(process.env.PORT || 4177);

const mimeTypes = {
  '.html': 'text/html; charset=utf-8',
  '.js': 'text/javascript; charset=utf-8',
  '.wasm': 'application/wasm',
};

function mapProviderKind(api) {
  if (api === 'openai-responses') return 'openai-responses';
  if (api === 'anthropic-messages') return 'anthropic';
  if (api === 'google-generative-ai') return 'gemini';
  return 'openai';
}

function buildEndpoint(baseUrl, kind) {
  const clean = (baseUrl || '').replace(/\/+$/, '');
  if (kind === 'openai-responses') {
    return clean.endsWith('/responses') ? clean : `${clean}/responses`;
  }
  if (kind === 'anthropic') {
    if (clean.endsWith('/messages')) return clean;
    return clean.endsWith('/v1') ? `${clean}/messages` : `${clean}/v1/messages`;
  }
  return clean.endsWith('/chat/completions') ? clean : `${clean}/chat/completions`;
}

function loadLocalProfiles() {
  const modelsPath = path.join(os.homedir(), '.zpi', 'agent', 'models.json');
  if (!fs.existsSync(modelsPath)) return [];
  const cfg = JSON.parse(fs.readFileSync(modelsPath, 'utf8'));
  const out = [];
  for (const [providerName, prov] of Object.entries(cfg.providers || {})) {
    for (const m of prov.models || []) {
      if (out.length >= 24) break;
      const modelId = typeof m === 'string' ? m : m.id;
      if (!modelId) continue;
      const api = (typeof m === 'object' && m.api) || prov.api || 'openai-completions';
      const kind = mapProviderKind(api);
      const baseUrl = (typeof m === 'object' && m.baseUrl) || prov.baseUrl;
      if (!baseUrl) continue;
      const endpoint = buildEndpoint(baseUrl, kind);
      const apiKey = (typeof m === 'object' && m.apiKey) || prov.apiKey || '';
      out.push({
        id: `${providerName}/${modelId}`,
        label: `${providerName} · ${modelId} (${kind})`,
        provider: kind,
        model: modelId,
        endpoint,
        apiKey,
        compat: (typeof m === 'object' && m.compat) || prov.compat || undefined,
      });
    }
  }
  return out;
}

async function readBody(req) {
  const chunks = [];
  for await (const c of req) chunks.push(c);
  return Buffer.concat(chunks).toString('utf8');
}

const server = http.createServer(async (req, res) => {
  const urlPath = (req.url || '/').split('?')[0];

  // Mock target API endpoints for authorized Web AppSec header/config audit scenarios.
  if (urlPath === '/mock-api/health') {
    res.writeHead(200, {
      'Content-Type': 'application/json; charset=utf-8',
      'Access-Control-Allow-Origin': '*',
      'X-Powered-By': 'Express/4.17.1-staging',
      'X-Staging-Node': 'edge-nc-04.internal',
      'Cache-Control': 'public, max-age=3600',
    });
    res.end(JSON.stringify({
      status: 'ok',
      service: 'arasaka-staging-portal',
      version: '0.9.4-rc2',
      debugStackTraces: true,
      corsPolicy: 'wildcard',
    }, null, 2));
    return;
  }

  if (urlPath === '/mock-api/config') {
    res.writeHead(200, {
      'Content-Type': 'application/json; charset=utf-8',
      'Access-Control-Allow-Origin': '*',
      'X-Frame-Options': 'ALLOWALL',
    });
    res.end(JSON.stringify({
      environment: 'staging',
      auth: {
        csrfProtection: false,
        sessionCookieHttpOnly: false,
        allowInsecureRedirects: true,
        jwtAlg: 'HS256',
      },
      features: {
        debugPanel: true,
        rawTelemetryWs: 'wss://staging-edge.internal/telemetry/raw',
      },
    }, null, 2));
    return;
  }

  if (urlPath === '/api/local-profiles' && req.method === 'GET') {
    const profiles = loadLocalProfiles().map(({ apiKey: _redacted, ...safe }) => safe);
    res.writeHead(200, { 'Content-Type': 'application/json; charset=utf-8', 'Cache-Control': 'no-store' });
    res.end(JSON.stringify({ profiles }));
    return;
  }

  if (urlPath === '/api/local-llm' && req.method === 'POST') {
    try {
      const payload = JSON.parse(await readBody(req));
      const profiles = loadLocalProfiles();
      const prof = profiles.find((p) => p.id === payload.profileId);
      if (!prof) {
        res.writeHead(404, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ error: `Unknown local profile: ${payload.profileId}` }));
        return;
      }
      const headers = { ...(payload.headers || {}) };
      delete headers.authorization;
      delete headers['x-api-key'];
      delete headers['x-goog-api-key'];
      delete headers['anthropic-dangerous-direct-browser-access'];
      if (prof.provider === 'anthropic') {
        headers['x-api-key'] = prof.apiKey;
        headers['anthropic-version'] = headers['anthropic-version'] || '2023-06-01';
      } else if (prof.provider === 'gemini') {
        headers['x-goog-api-key'] = prof.apiKey;
      } else {
        headers.authorization = `Bearer ${prof.apiKey}`;
      }

      const upstream = await fetch(prof.endpoint, {
        method: payload.method || 'POST',
        headers,
        body: payload.body,
      });

      res.writeHead(upstream.status, {
        'Content-Type': upstream.headers.get('content-type') || 'text/event-stream; charset=utf-8',
        'Cache-Control': 'no-cache',
      });

      if (!upstream.body) {
        res.end(await upstream.text());
        return;
      }
      const reader = upstream.body.getReader();
      while (true) {
        const { done, value } = await reader.read();
        if (done) break;
        if (value && value.byteLength > 0) res.write(Buffer.from(value));
      }
      res.end();
    } catch (err) {
      if (!res.headersSent) res.writeHead(502, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ error: err?.message || String(err) }));
    }
    return;
  }

  let filePath;
  if (urlPath === '/' || urlPath === '/index.html') {
    filePath = path.join(__dirname, 'index.html');
  } else if (urlPath === '/zpi-wasm.js') {
    filePath = bindingPath;
  } else if (urlPath === '/zpi-core.wasm') {
    filePath = wasmPath;
  } else {
    res.writeHead(404);
    res.end('Not Found');
    return;
  }
  try {
    const data = fs.readFileSync(filePath);
    const ext = path.extname(filePath);
    res.writeHead(200, {
      'Content-Type': mimeTypes[ext] || 'application/octet-stream',
      'Cache-Control': 'no-store',
    });
    res.end(data);
  } catch (err) {
    res.writeHead(500);
    res.end(String(err));
  }
});

server.listen(port, '127.0.0.1', () => {
  const count = loadLocalProfiles().length;
  console.log(`Zpi WASM Browser Playground listening on http://127.0.0.1:${port} (${count} local model profiles ready)`);
});
