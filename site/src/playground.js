import { ZpiWasmRuntime, ZpiMcpClient } from '../../packages/zpi-core/index.mjs';

const $ = (id) => document.getElementById(id);

// ---------------------------------------------------------------------------
// Bilingual UI dictionary (EN / 中文)
// ---------------------------------------------------------------------------
const i18nZh = {
  'nav.playground': '在线体验',
  'nav.docs': '文档',
  'nav.bench': '基准测试',
  'nav.changelog': '更新日志',
  'nav.cta': '安装',
  'pg.kicker': '浏览器原生运行 · WASM32-FREESTANDING',
  'pg.title': 'zpi-core.wasm 在线演练场',
  'pg.sub': '真正的 ~412 KiB（~143 KiB gzip）纯 Zig 0.17 sans-I/O Agent 内核直接运行在你的浏览器标签页里——零服务端代理、0 host imports。一键体验内置离线 WASM 演示、接入自有 CORS 模型，或通过内置 WASM MCP Client 直连本机 zpi mcp serve / zpi web --mcp。',
  'pg.modeDemo': '⚡ 一键 WASM 实测',
  'pg.modeLive': '🔌 接入自有模型',
  'stat.kernel': 'WASM 内核',
  'stat.boot': '实例化耗时',
  'stat.imports': 'Host Imports',
  'stat.saved': 'BM25 节省字节',
  'stat.entries': '索引 ctx_N',
  'stat.cache': 'Prompt 缓存',
  'pg.demoPrompt': '一键运行真实 WASM 场景（无需 API Key，全链路真实经过 zpi-core.wasm）：',
  'pg.reset': '↺ 重置 WASM 会话',
  'demo.bm25.title': 'BM25 Context Mode',
  'demo.bm25.desc': '自动将 24 KB 冗余日志离境索引为 ctx_1（节省 ~94%），再在 WASM 内执行 context_search / context_read 精准定位。',
  'demo.dom.title': '实时 DOM 浏览器 Agent',
  'demo.dom.desc': '观看 WASM 内核通过工具调用实时读取、高亮、填写并点击右侧沙盒应用控件。',
  'demo.snap.title': '状态快照 + 上下文压缩',
  'demo.snap.desc': '调用 exportState() 导出完整状态、销毁并重建新 WASM 会话导入恢复，再执行 compact() 压缩。',
  'demo.anth.title': 'Anthropic 协议 + 缓存',
  'demo.anth.desc': '同一份 WASM 切换 Anthropic Messages 协议，流式解析 thinking_delta 与 96% 缓存命中。',
  'demo.mcp.title': 'MCP Client + SSE',
  'demo.mcp.desc': '在 WASM 内完成 Streamable HTTP MCP 握手、解析 SSE 工具响应并动态挂载 MCP 工具。',
  'byok.provider': '协议格式',
  'byok.endpoint': '支持 CORS 的接口 URL',
  'byok.model': '模型 ID',
  'byok.key': 'API Key（仅存内存）',
  'byok.privacy': '🔒 浏览器直连目标接口（credentials: omit, redirect: error），Key 仅留在内存，绝不发往 zpi.yuchu.me。',
  'byok.apply': '应用并新建会话',
  'chat.title': 'WASM Agent 状态机',
  'chat.compact': '压缩上下文',
  'chat.clear': '清屏',
  'chat.send': '运行 ↑',
  'tab.sandbox': 'DOM 沙盒目标',
  'tab.mcp': 'MCP 客户端',
  'tab.bm25': 'BM25 检索',
  'tab.wire': '协议与快照',
  'sb.desc': '可供 WASM 工具调用实时操控的页面沙盒控件（dom_read / dom_fill / dom_click / dom_highlight）。',
  'mcp.desc': '直接连接本机 zpi mcp serve --http --allow-playground 或 zpi web --mcp --allow-playground；JSON-RPC 与 SSE 解码全部在 zpi-core.wasm 内完成。',
  'mcp.url': 'MCP 服务地址（Streamable HTTP）',
  'mcp.token': 'Bearer Token（仅存内存）',
  'mcp.ns': '命名空间',
  'mcp.connect': '连接 MCP',
  'mcp.disconnect': '断开连接',
  'mcp.demoBtn': '▶ 内置 MCP 演示',
  'mcp.call': '调用工具',
  'mcp.output': 'MCP 调用输出与报文',
  'bm25.desc': '直接调用 WebAssembly 内部的 zpi_session_search_context() 对所有已索引 ctx_N 执行纯 Zig BM25 检索。',
  'embed.title': '在你的项目里嵌入同一份 ~143 KB gzip Zig Agent 内核',
};

const i18nEn = {};
document.querySelectorAll('[data-i18n]').forEach((el) => {
  i18nEn[el.dataset.i18n] = el.textContent;
});

let lang = localStorage.getItem('zpi-lang') || (navigator.language?.startsWith('zh') ? 'zh' : 'en');
function applyLang(next) {
  lang = next;
  localStorage.setItem('zpi-lang', lang);
  const dict = lang === 'zh' ? i18nZh : i18nEn;
  document.querySelectorAll('[data-i18n]').forEach((el) => {
    const key = el.dataset.i18n;
    if (dict[key] !== undefined) el.textContent = dict[key];
  });
  $('langToggle').textContent = lang === 'zh' ? 'EN' : '中文';
}
applyLang(lang);
$('langToggle').onclick = () => applyLang(lang === 'zh' ? 'en' : 'zh');

// ---------------------------------------------------------------------------
// XSS-safe DOM Markdown renderer (zero innerHTML, streaming-safe)
// ---------------------------------------------------------------------------
function safeHref(raw) {
  try {
    const u = new URL(raw);
    return (u.protocol === 'https:' || u.protocol === 'http:') ? u.href : null;
  } catch { return null; }
}

function appendInline(parent, text) {
  const re = /(`[^`\n]+`)|(\[([^\]\n]+)\]\(([^)\s]+)\))|(\*\*([^*\n]+)\*\*)|(~~([^~\n]+)~~)|(\*([^*\n]+)\*)/g;
  let last = 0;
  for (const m of text.matchAll(re)) {
    if (m.index > last) parent.append(document.createTextNode(text.slice(last, m.index)));
    if (m[1]) {
      const code = document.createElement('code');
      code.textContent = m[1].slice(1, -1);
      parent.append(code);
    } else if (m[2]) {
      const href = safeHref(m[4]);
      if (href) {
        const a = document.createElement('a');
        a.href = href; a.target = '_blank'; a.rel = 'noopener noreferrer';
        a.textContent = m[3];
        parent.append(a);
      } else {
        parent.append(document.createTextNode(m[2]));
      }
    } else if (m[5]) {
      const s = document.createElement('strong');
      appendInline(s, m[6]);
      parent.append(s);
    } else if (m[7]) {
      const d = document.createElement('del');
      appendInline(d, m[8]);
      parent.append(d);
    } else if (m[9]) {
      const e = document.createElement('em');
      appendInline(e, m[10]);
      parent.append(e);
    }
    last = m.index + m[0].length;
  }
  if (last < text.length) parent.append(document.createTextNode(text.slice(last)));
}

function renderMarkdown(source) {
  const frag = document.createDocumentFragment();
  if (!source) return frag;
  const lines = source.replace(/\r\n/g, '\n').split('\n');
  let i = 0;
  const isSep = (l) => /^\s*\|?\s*:?-{3,}:?\s*(\|\s*:?-{3,}:?\s*)+\|?\s*$/.test(l);
  const splitRow = (l) => l.trim().replace(/^\|/, '').replace(/\|$/, '').split('|').map((c) => c.trim());

  while (i < lines.length) {
    const line = lines[i];
    if (!line.trim()) { i++; continue; }

    const fence = /^(\s*)(`{3,}|~{3,})\s*([^\s`~]*)\s*$/.exec(line);
    if (fence) {
      const marker = fence[2][0], minLen = fence[2].length, codeLang = fence[3];
      const body = [];
      i++;
      while (i < lines.length && !new RegExp(`^\\s*${marker}{${minLen},}\\s*$`).test(lines[i])) {
        body.push(lines[i++]);
      }
      if (i < lines.length) i++;
      const wrap = document.createElement('div');
      wrap.className = 'md-code';
      const bar = document.createElement('div');
      bar.className = 'md-code-bar';
      const lbl = document.createElement('span');
      lbl.textContent = codeLang || 'text';
      bar.append(lbl);
      const pre = document.createElement('pre');
      const code = document.createElement('code');
      code.textContent = body.join('\n');
      pre.append(code);
      wrap.append(bar, pre);
      frag.append(wrap);
      continue;
    }

    const h = /^(#{1,6})\s+(.*)$/.exec(line);
    if (h) {
      const el = document.createElement('h' + Math.min(h[1].length + 1, 4));
      if (h[2]) appendInline(el, h[2]);
      frag.append(el);
      i++;
      continue;
    }

    if (line.includes('|') && i + 1 < lines.length && isSep(lines[i + 1])) {
      const headers = splitRow(line);
      i += 2;
      const rows = [];
      while (i < lines.length && lines[i].includes('|') && lines[i].trim()) rows.push(splitRow(lines[i++]));
      const table = document.createElement('table');
      const thead = document.createElement('thead');
      const hr = document.createElement('tr');
      for (const c of headers) { const th = document.createElement('th'); appendInline(th, c); hr.append(th); }
      thead.append(hr);
      const tbody = document.createElement('tbody');
      for (const r of rows) {
        const tr = document.createElement('tr');
        for (let k = 0; k < headers.length; k++) { const td = document.createElement('td'); appendInline(td, r[k] ?? ''); tr.append(td); }
        tbody.append(tr);
      }
      table.append(thead, tbody);
      frag.append(table);
      continue;
    }

    if (/^\s*>\s?/.test(line)) {
      const bqLines = [];
      while (i < lines.length && /^\s*>\s?/.test(lines[i])) bqLines.push(lines[i++].replace(/^\s*>\s?/, ''));
      const bq = document.createElement('blockquote');
      bq.append(renderMarkdown(bqLines.join('\n')));
      frag.append(bq);
      continue;
    }

    const ul = /^\s*[-*+]\s+(.*)$/.exec(line);
    const ol = /^\s*\d+\.\s+(.*)$/.exec(line);
    if (ul || ol) {
      const ordered = !!ol;
      const list = document.createElement(ordered ? 'ol' : 'ul');
      const itemRe = ordered ? /^\s*\d+\.\s+(.*)$/ : /^\s*[-*+]\s+(.*)$/;
      while (i < lines.length) {
        const m = itemRe.exec(lines[i]);
        if (!m) break;
        const li = document.createElement('li');
        if (m[1]) appendInline(li, m[1]);
        list.append(li);
        i++;
      }
      frag.append(list);
      continue;
    }

    const para = [];
    while (
      i < lines.length && lines[i].trim() &&
      !/^\s*(`{3,}|~{3,})/.test(lines[i]) && !/^#{1,6}\s+/.test(lines[i]) &&
      !/^\s*>\s?/.test(lines[i]) && !/^\s*(?:[-*+]|\d+\.)\s+/.test(lines[i]) &&
      !(lines[i].includes('|') && i + 1 < lines.length && isSep(lines[i + 1]))
    ) {
      para.push(lines[i++]);
    }
    if (para.length === 0) para.push(lines[i++]);
    const p = document.createElement('p');
    para.forEach((pl, idx) => { if (idx > 0) p.append(document.createElement('br')); appendInline(p, pl); });
    frag.append(p);
  }
  return frag;
}

// ---------------------------------------------------------------------------
// Sandbox DOM Tools (driven by both Instant Demos and BYOK live models)
// ---------------------------------------------------------------------------
const SANDBOX_TOOL_DEFS = [
  {
    name: 'fetch_ci_log',
    description: 'Return a large simulated Zig CI build & SafeAllocator test log (~24 KB) to exercise in-WASM BM25 Context Mode.',
    parameters: { type: 'object', properties: { build_id: { type: 'string' } } },
  },
  {
    name: 'dom_read',
    description: 'Read current values and status of the embedded Release Gate sandbox widget.',
    parameters: { type: 'object', properties: {} },
  },
  {
    name: 'dom_highlight',
    description: 'Highlight an element inside the sandbox widget by ID (sbVersion, sbChannel, sbNotes, sbCheckTests, sbCheckWasm, sbApproveBtn).',
    parameters: { type: 'object', properties: { id: { type: 'string' } }, required: ['id'] },
  },
  {
    name: 'dom_fill',
    description: 'Set the value of an input/select or toggle a checkbox inside the sandbox widget.',
    parameters: {
      type: 'object',
      properties: { id: { type: 'string' }, value: { type: 'string' } },
      required: ['id', 'value'],
    },
  },
  {
    name: 'dom_click',
    description: 'Click a button inside the sandbox widget (sbApproveBtn or sbResetBtn).',
    parameters: { type: 'object', properties: { id: { type: 'string' } }, required: ['id'] },
  },
];

const ALLOWED_SANDBOX_IDS = new Set([
  'sbVersion', 'sbChannel', 'sbNotes', 'sbCheckTests', 'sbCheckWasm', 'sbApproveBtn', 'sbResetBtn',
]);

function generateNoisyBuildLog(buildId = 'run-5029351') {
  const lines = [`=== Zpi CI Build ${buildId} (zig 0.17.0, ReleaseSafe + SafeAllocator) ===`];
  for (let i = 1; i <= 340; i++) {
    if (i === 184) {
      lines.push(`[184] error(SafeAllocator): leaked [addr: 0x7f4a200180, len: 476 bytes] allocated in src/cli/manage.zig:buildAppPluginArgv — missing defer a.free(self_exe)`);
    } else if (i === 241) {
      lines.push(`[241] warning(wasm32-freestanding): zpi-core.wasm size = 309.0 KiB raw / 109.9 KiB gzip (0 host imports verified)`);
    } else if (i === 295) {
      lines.push(`[295] info(bench): Apple M4 --help p50 = 2.85ms, peak RSS = 2.11 MiB, session restore (8192 msgs) = 11.90ms`);
    } else {
      lines.push(`[${String(i).padStart(3, '0')}] zig test step #${i} ok — checked module checksum 0x${(i * 2654435761 >>> 0).toString(16).padStart(8, '0')} in ${(1 + (i % 7))}ms`);
    }
  }
  return lines.join('\n');
}

function highlightEl(id) {
  document.querySelectorAll('.sb-highlight').forEach((n) => n.classList.remove('sb-highlight'));
  const target = $(id);
  if (target) {
    target.classList.add('sb-highlight');
    setTimeout(() => target.classList.remove('sb-highlight'), 1800);
  }
}

function resetSandboxWidget() {
  $('sbVersion').value = 'v0.5.6';
  $('sbChannel').value = 'staging';
  $('sbNotes').value = '';
  $('sbCheckTests').checked = false;
  $('sbCheckWasm').checked = false;
  $('sbStatus').textContent = 'PENDING';
  $('sbStatus').classList.remove('approved');
  $('sbLog').textContent = 'Widget reset to initial PENDING state.';
}

$('sbApproveBtn').onclick = () => {
  $('sbStatus').textContent = 'APPROVED';
  $('sbStatus').classList.add('approved');
  $('sbLog').textContent = `Approved ${$('sbVersion').value} -> ${$('sbChannel').value} (${$('sbNotes').value || 'no notes'})`;
};
$('sbResetBtn').onclick = resetSandboxWidget;

async function executeSandboxTool(call) {
  const args = call.arguments || {};
  switch (call.name) {
    case 'fetch_ci_log':
      return { output: generateNoisyBuildLog(args.build_id || 'run-5029351') };
    case 'dom_read':
      return {
        output: JSON.stringify({
          status: $('sbStatus').textContent,
          sbVersion: $('sbVersion').value,
          sbChannel: $('sbChannel').value,
          sbNotes: $('sbNotes').value,
          sbCheckTests: $('sbCheckTests').checked,
          sbCheckWasm: $('sbCheckWasm').checked,
        }, null, 2),
      };
    case 'dom_highlight': {
      if (!ALLOWED_SANDBOX_IDS.has(args.id)) return { output: 'Unknown sandbox ID', is_error: true };
      highlightEl(args.id);
      $('sbLog').textContent = `Highlighted #${args.id}`;
      return { output: `Highlighted #${args.id}` };
    }
    case 'dom_fill': {
      if (!ALLOWED_SANDBOX_IDS.has(args.id)) return { output: 'Unknown sandbox ID', is_error: true };
      const target = $(args.id);
      highlightEl(args.id);
      if (target.type === 'checkbox') {
        target.checked = args.value === 'true' || args.value === '1';
      } else {
        target.value = String(args.value);
      }
      $('sbLog').textContent = `Filled #${args.id} = ${args.value}`;
      return { output: `Set #${args.id} to ${args.value}` };
    }
    case 'dom_click': {
      if (!ALLOWED_SANDBOX_IDS.has(args.id)) return { output: 'Unknown sandbox ID', is_error: true };
      highlightEl(args.id);
      $(args.id).click();
      return { output: `Clicked #${args.id}; status is now ${$('sbStatus').textContent}` };
    }
    default:
      return { output: `Unknown tool: ${call.name}`, is_error: true };
  }
}

// ---------------------------------------------------------------------------
// WASM Kernel Lifecycle & Telemetry
// ---------------------------------------------------------------------------
let runtime = null;
let session = null;
let mode = 'demo'; // 'demo' | 'live'
let running = false;
let activeAbort = null;
let lastSnapshot = null;
let mcpClient = null;
let mcpBinding = null;

function fmtBytes(b) {
  if (!b) return '0 B';
  if (b >= 1024) return (b / 1024).toFixed(1) + ' KiB';
  return `${b} B`;
}

function refreshStats() {
  if (!session) return;
  try {
    const st = session.stats();
    const cm = st.context_mode || {};
    const u = st.usage || {};
    $('statSaved').textContent = fmtBytes(cm.bytes_saved_total || 0);
    $('statEntries').textContent = String(cm.active_entries || 0);
    const ratio = u.cache_hit_ratio;
    $('statCache').textContent = u.cache_read_tokens > 0 && ratio != null
      ? `${(ratio * 100).toFixed(1)}%`
      : (u.total_tokens ? `${u.total_tokens} tok` : '—');
  } catch {}
}

function createDefaultSession(overrides = {}) {
  if (session) { session.destroy(); session = null; }
  const cfg = {
    provider: overrides.provider || 'openai',
    endpoint: overrides.endpoint || 'https://wasm-demo.local/v1/chat/completions',
    model: overrides.model || 'zpi-wasm-demo',
    system_prompt: overrides.system_prompt || 'You are Zpi running inside a 412 KiB freestanding Zig WebAssembly kernel. Use tools concisely.',
    context_mode: overrides.context_mode || 'auto',
    compaction: overrides.compaction ?? true,
    tools: SANDBOX_TOOL_DEFS,
  };
  session = runtime.createSession(cfg);
  if (mcpClient && mcpClient.tools.length > 0) {
    mcpBinding = mcpClient.attachToSession(session, { namespace: mcpClient.namespace });
  } else {
    mcpBinding = null;
  }
  const mcpSuffix = mcpBinding ? ` · +${mcpBinding.registered.length} MCP` : '';
  $('activeCodecBadge').textContent = `${cfg.provider} · context_mode=${cfg.context_mode}${mcpSuffix}`;
  refreshStats();
  return session;
}

async function bootWasm() {
  const t0 = performance.now();
  const resp = await fetch('/wasm/zpi-core.wasm');
  if (!resp.ok) throw new Error(`Failed to fetch /wasm/zpi-core.wasm (HTTP ${resp.status})`);
  const bytes = await resp.arrayBuffer();
  const mod = await WebAssembly.compile(bytes);
  const imports = WebAssembly.Module.imports(mod);
  const tInst = performance.now();
  runtime = await ZpiWasmRuntime.load(mod);
  const instMs = performance.now() - tInst;
  const ver = runtime.version();

  $('statKernel').textContent = `${ver.version} (${(bytes.byteLength / 1024).toFixed(0)} KiB)`;
  $('statBoot').textContent = `${instMs.toFixed(1)} ms`;
  $('statImports').textContent = `${imports.length} imports ✓`;
  createDefaultSession();
  showWelcome();
}

// ---------------------------------------------------------------------------
// UI Helpers (Tabs, Feed Cards, Status)
// ---------------------------------------------------------------------------
function showWelcome() {
  const feed = $('chatFeed');
  feed.replaceChildren();
  const w = document.createElement('div');
  w.className = 'pg-welcome';
  const h = document.createElement('h3');
  h.textContent = lang === 'zh' ? 'zpi-core.wasm 已在本地就绪' : 'zpi-core.wasm is live in your browser';
  const p = document.createElement('p');
  p.textContent = lang === 'zh'
    ? '点击上方任意一个「一键 WASM 场景」即可零配置体验真实的 Zig 0.17 WebAssembly Agent 状态机、纯 Zig BM25 检索与实时 DOM 操控。'
    : 'Click any 1-Click WASM Scenario above to watch the real Zig 0.17 WebAssembly state machine, pure-Zig BM25 indexing, and live DOM tools execute with zero API key.';
  w.append(h, p);
  feed.append(w);
}

function clearWelcome() {
  const w = $('chatFeed').querySelector('.pg-welcome');
  if (w) w.remove();
}

function scrollFeed() {
  const feed = $('chatFeed');
  feed.scrollTop = feed.scrollHeight;
}

function addMsg(role, text = '', cls = '') {
  clearWelcome();
  const box = document.createElement('div');
  box.className = `pg-msg pg-msg-${role} ${cls}`.trim();
  if (role === 'user' || role === 'assistant') {
    const head = document.createElement('div');
    head.className = 'pg-msg-role';
    head.textContent = role === 'user' ? 'User' : 'Zpi (WASM)';
    box.append(head);
  }
  let thinkingEl = null;
  const body = document.createElement('div');
  body.className = role === 'assistant' ? 'pg-md' : '';
  if (text) {
    if (role === 'assistant') body.append(renderMarkdown(text));
    else body.textContent = text;
  }
  box.append(body);
  $('chatFeed').append(box);
  scrollFeed();

  let raw = text;
  return {
    el: box,
    appendThinking(chunk) {
      if (!thinkingEl) {
        const d = document.createElement('details');
        d.className = 'pg-thinking';
        d.open = true;
        const s = document.createElement('summary');
        s.textContent = 'Thinking (thinking_delta)';
        const pre = document.createElement('pre');
        d.append(s, pre);
        body.before(d);
        thinkingEl = { d, s, pre };
      }
      thinkingEl.pre.textContent += chunk;
      scrollFeed();
    },
    appendText(chunk) {
      raw += chunk;
      body.replaceChildren(renderMarkdown(raw));
      scrollFeed();
    },
    finish() {
      if (thinkingEl) thinkingEl.d.open = false;
    },
  };
}

function addToolCard(name, args, { inWasm = false, isMcp = false } = {}) {
  clearWelcome();
  const d = document.createElement('details');
  d.className = 'pg-tool' + (inWasm ? ' wasm' : '');
  const s = document.createElement('summary');
  const dot = document.createElement('span');
  dot.className = 'pg-tool-dot';
  const nm = document.createElement('span');
  nm.className = 'pg-tool-name';
  const summaryArg = args?.query || args?.path || args?.id || args?.build_id || args?.entry_id || '';
  nm.textContent = summaryArg ? `${name} · ${summaryArg}` : name;
  s.append(dot, nm);
  if (inWasm) {
    const tag = document.createElement('span');
    tag.className = 'pg-tool-tag';
    tag.textContent = 'IN-WASM';
    s.append(tag);
  } else if (isMcp) {
    const tag = document.createElement('span');
    tag.className = 'pg-tool-tag mcp';
    tag.textContent = 'MCP';
    s.append(tag);
  }
  const meta = document.createElement('span');
  meta.className = 'pg-tool-meta';
  meta.textContent = 'running…';
  s.append(meta);
  const pre = document.createElement('pre');
  pre.textContent = JSON.stringify(args ?? {}, null, 2);
  d.append(s, pre);
  $('chatFeed').append(d);
  scrollFeed();
  const t0 = performance.now();
  return {
    finish(output, isError = false, extraNote = '') {
      d.classList.add(isError ? 'err' : 'ok');
      const ms = (performance.now() - t0).toFixed(1);
      meta.textContent = `${isError ? 'error' : 'ok'} · ${ms}ms${extraNote ? ' · ' + extraNote : ''}`;
      const preview = String(output || '');
      const clipped = preview.length > 1600 ? preview.slice(0, 1600) + `\n… (${preview.length} bytes total)` : preview;
      const outPre = document.createElement('pre');
      outPre.textContent = clipped;
      d.append(outPre);
      scrollFeed();
    },
  };
}

function setBusy(v, label = 'Ready') {
  running = v;
  $('runDot').classList.toggle('busy', v);
  $('statusText').textContent = label;
  $('sendBtn').disabled = v;
  $('stopBtn').hidden = !v;
  $('compactBtn').disabled = v;
  document.querySelectorAll('.pg-demo-card').forEach((b) => { b.disabled = v; });
}

function switchTab(name) {
  document.querySelectorAll('.pg-tab').forEach((t) => t.classList.toggle('active', t.dataset.tab === name));
  ['sandbox', 'mcp', 'bm25', 'wire'].forEach((k) => { $(`panel-${k}`).hidden = k !== name; });
}

document.querySelectorAll('.pg-tab').forEach((t) => {
  t.onclick = () => switchTab(t.dataset.tab);
});

// Mode switch
function setMode(next) {
  mode = next;
  $('modeDemoBtn').classList.toggle('active', mode === 'demo');
  $('modeLiveBtn').classList.toggle('active', mode === 'live');
  $('demosBar').hidden = mode !== 'demo';
  $('byokBar').hidden = mode !== 'live';
  $('promptInput').placeholder = mode === 'live'
    ? 'Prompt your live model (can read/fill/click the Sandbox widget or call fetch_ci_log)…'
    : 'Pick a 1-click WASM demo above, or switch to Connect Your Model to prompt a live LLM…';
}
$('modeDemoBtn').onclick = () => setMode('demo');
$('modeLiveBtn').onclick = () => setMode('live');

// ---------------------------------------------------------------------------
// Streaming SSE Helper for Instant Real-WASM Demos
// ---------------------------------------------------------------------------
const pause = (ms) => new Promise((r) => setTimeout(r, ms));

function oaDelta(delta, finishReason = null, usage = null) {
  const frame = { choices: [{ index: 0, delta, finish_reason: finishReason }] };
  if (usage) frame.usage = usage;
  return `data: ${JSON.stringify(frame)}\n\n`;
}

async function feedChunksSmooth(feed, chunks, delayMs = 38) {
  for (const ch of chunks) {
    if (activeAbort?.signal.aborted) throw new Error('Stopped');
    feed(ch);
    await pause(delayMs);
  }
}

// ---------------------------------------------------------------------------
// 4 Real-WASM 1-Click Demos (100% driven through zpi-core.wasm!)
// ---------------------------------------------------------------------------
async function runDemo(kind) {
  if (running || !runtime) return;
  activeAbort = new AbortController();
  const cardBtn = document.querySelector(`.pg-demo-card[data-demo="${kind}"]`);
  cardBtn?.classList.add('running');
  setBusy(true, `Running ${kind} demo inside zpi-core.wasm…`);

  try {
    if (kind === 'bm25') {
      switchTab('bm25');
      createDefaultSession({ provider: 'openai', model: 'wasm-bm25-demo', context_mode: 'auto' });
      const userPrompt = 'Fetch the latest CI build log and find any SafeAllocator memory leak.';
      addMsg('user', userPrompt);

      let stepCount = 0;
      let reply = null;
      const toolCards = new Map();

      await session.runTurn({ text: userPrompt }, {
        maxSteps: 12,
        async transport(req, feed) {
          $('wireOut').textContent = JSON.stringify({ url: req.url, headers: req.headers, body: JSON.parse(req.body) }, null, 2);
          stepCount++;
          if (stepCount === 1) {
            await feedChunksSmooth(feed, [
              oaDelta({ tool_calls: [{ index: 0, id: 'call_log_1', type: 'function', function: { name: 'fetch_ci_log', arguments: '{"build_id":"run-5029351"}' } }] }, 'tool_calls'),
              'data: [DONE]\n\n',
            ], 60);
          } else if (stepCount === 2) {
            // Model sees the compact ctx_1 digest instead of 24 KB raw log, and calls built-in in-WASM context_search!
            const inWasmCard = addToolCard('context_search', { query: 'SafeAllocator leaked' }, { inWasm: true });
            toolCards.set('call_bm25_1', inWasmCard);
            await feedChunksSmooth(feed, [
              oaDelta({ tool_calls: [{ index: 0, id: 'call_bm25_1', type: 'function', function: { name: 'context_search', arguments: '{"query":"SafeAllocator leaked"}' } }] }, 'tool_calls'),
              'data: [DONE]\n\n',
            ], 60);
          } else {
            const bm25Card = toolCards.get('call_bm25_1');
            if (bm25Card && !bm25Card.done) {
              bm25Card.done = true;
              const hits = session.searchContext('SafeAllocator leaked');
              bm25Card.finish(JSON.stringify(hits, null, 2), false, '0 host calls');
            }
            const answer = [
              '### Found Leak via In-WASM BM25 Context Mode',
              '',
              'Instead of pushing all **24+ KiB** of noisy CI output into the prompt, `zpi-core.wasm` indexed it off-context as `ctx_1` and ran pure-Zig `context_search("SafeAllocator leaked")` **entirely inside WebAssembly**.',
              '',
              '| Line | Location | Detail |',
              '| --- | --- | --- |',
              '| `184` | `src/cli/manage.zig:buildAppPluginArgv` | `476 bytes` leaked (`missing defer a.free(self_exe)`) |',
              '',
              '> Try typing `SafeAllocator`, `wasm32`, or `2.85ms` in the **BM25 Search** tab on the right to query `zpi-core.wasm` yourself!',
            ].join('\n');
            const chunks = answer.match(/.{1,28}/gs) || [answer];
            await feedChunksSmooth(feed, [
              ...chunks.map((c) => oaDelta({ content: c })),
              oaDelta({}, 'stop', { prompt_tokens: 610, completion_tokens: 128, total_tokens: 738 }),
              'data: [DONE]\n\n',
            ], 22);
          }
        },
        onAction(act) {
          if (act.action === 'tool_calls') {
            for (const c of act.calls || []) {
              const inWasm = c.name === 'context_search' || c.name === 'context_read';
              toolCards.set(c.id, addToolCard(c.name, c.arguments, { inWasm }));
            }
          }
        },
        async executeTool(call) {
          const res = await executeSandboxTool(call);
          const card = toolCards.get(call.id);
          if (card) card.finish(res.output, res.is_error, `${(res.output.length / 1024).toFixed(1)} KiB raw → indexed`);
          return res;
        },
        onEvent(ev) {
          if (ev.type === 'text_delta') {
            if (!reply) reply = addMsg('assistant');
            reply.appendText(ev.text);
          }
        },
      });
      $('bm25Query').value = 'SafeAllocator leaked';
      runBm25Search();
      reply?.finish();
      refreshStats();
    } else if (kind === 'dom') {
      switchTab('sandbox');
      resetSandboxWidget();
      createDefaultSession({ provider: 'openai', model: 'wasm-dom-agent', context_mode: 'auto' });
      const userPrompt = 'Inspect the Release Gate widget, bump version to v0.5.8, select production, check both gates, write release notes, and approve.';
      addMsg('user', userPrompt);

      let stepCount = 0;
      let reply = null;
      const toolCards = new Map();

      await session.runTurn({ text: userPrompt }, {
        maxSteps: 12,
        async transport(req, feed) {
          $('wireOut').textContent = JSON.stringify({ url: req.url, body: JSON.parse(req.body) }, null, 2);
          stepCount++;
          if (stepCount === 1) {
            await feedChunksSmooth(feed, [
              oaDelta({ tool_calls: [{ index: 0, id: 'dom_1', type: 'function', function: { name: 'dom_read', arguments: '{}' } }] }, 'tool_calls'),
              'data: [DONE]\n\n',
            ], 80);
          } else if (stepCount === 2) {
            await feedChunksSmooth(feed, [
              oaDelta({
                tool_calls: [
                  { index: 0, id: 'dom_2', type: 'function', function: { name: 'dom_fill', arguments: '{"id":"sbVersion","value":"v0.5.8"}' } },
                  { index: 1, id: 'dom_3', type: 'function', function: { name: 'dom_fill', arguments: '{"id":"sbChannel","value":"production"}' } },
                  { index: 2, id: 'dom_4', type: 'function', function: { name: 'dom_fill', arguments: '{"id":"sbNotes","value":"Pure-Zig zpi-web + 110KB WASM playground"}' } },
                  { index: 3, id: 'dom_5', type: 'function', function: { name: 'dom_fill', arguments: '{"id":"sbCheckTests","value":"true"}' } },
                  { index: 4, id: 'dom_6', type: 'function', function: { name: 'dom_fill', arguments: '{"id":"sbCheckWasm","value":"true"}' } },
                ],
              }, 'tool_calls'),
              'data: [DONE]\n\n',
            ], 80);
          } else if (stepCount === 3) {
            await feedChunksSmooth(feed, [
              oaDelta({ tool_calls: [{ index: 0, id: 'dom_7', type: 'function', function: { name: 'dom_click', arguments: '{"id":"sbApproveBtn"}' } }] }, 'tool_calls'),
              'data: [DONE]\n\n',
            ], 80);
          } else {
            const answer = 'Done! `zpi-core.wasm` inspected the live DOM widget, updated all 5 fields to **`v0.5.8` / `production`**, checked both release gates, and clicked **Approve Release**.';
            const chunks = answer.match(/.{1,20}/gs) || [answer];
            await feedChunksSmooth(feed, [
              ...chunks.map((c) => oaDelta({ content: c })),
              oaDelta({}, 'stop', { prompt_tokens: 720, completion_tokens: 46, total_tokens: 766 }),
              'data: [DONE]\n\n',
            ], 22);
          }
        },
        onAction(act) {
          if (act.action === 'tool_calls') {
            for (const c of act.calls || []) toolCards.set(c.id, addToolCard(c.name, c.arguments));
          }
        },
        async executeTool(call) {
          await pause(180);
          const res = await executeSandboxTool(call);
          toolCards.get(call.id)?.finish(res.output, res.is_error);
          return res;
        },
        onEvent(ev) {
          if (ev.type === 'text_delta') {
            if (!reply) reply = addMsg('assistant');
            reply.appendText(ev.text);
          }
        },
      });
      reply?.finish();
      refreshStats();
    } else if (kind === 'snapshot') {
      switchTab('wire');
      createDefaultSession({ provider: 'openai', model: 'wasm-edge-resume', context_mode: 'auto' });

      const turns = [
        ['Remember deployment target: Cloudflare Durable Objects (EWR edge PoP).', 'Noted — deployment target is **Cloudflare Durable Objects (`EWR`)**.'],
        ['Remember WASM budget: stay under 120 KiB gzipped with 0 host imports.', 'Recorded — strict WASM budget: **< 120 KiB gzip** and **0 host imports**.'],
      ];
      for (const [q, a] of turns) {
        addMsg('user', q);
        let r = null;
        await session.runTurn({ text: q }, {
          async transport(req, feed) {
            $('wireOut').textContent = JSON.stringify(JSON.parse(req.body), null, 2);
            await feedChunksSmooth(feed, [oaDelta({ content: a }), oaDelta({}, 'stop', { prompt_tokens: 240, completion_tokens: 24, total_tokens: 264 }), 'data: [DONE]\n\n'], 35);
          },
          onEvent(ev) { if (ev.type === 'text_delta') { if (!r) r = addMsg('assistant'); r.appendText(ev.text); } },
        });
      }

      // Export state, destroy WASM session, restore in a brand-new WASM session, then compact!
      lastSnapshot = session.exportState();
      $('snapOut').textContent = JSON.stringify(lastSnapshot, null, 2);
      addMsg('system', `1) exportState() serialized ${JSON.stringify(lastSnapshot).length} B (${lastSnapshot.messages?.length || 0} messages) -> destroying WASM session…`);
      await pause(300);

      createDefaultSession({ provider: 'openai', model: 'wasm-edge-resume', context_mode: 'auto' });
      session.importState(lastSnapshot);
      addMsg('system', `2) Restored full history into a brand-new WASM session via importState() ✓`);
      await pause(300);

      // Run manual compaction inside WASM!
      const cRes = await session.compact({
        async transport(req, feed) {
          $('wireOut').textContent = JSON.stringify(JSON.parse(req.body), null, 2);
          await feedChunksSmooth(feed, [
            oaDelta({ content: 'Summary: Target is Cloudflare Durable Objects (EWR), WASM budget < 120 KiB gzip with 0 host imports.' }),
            oaDelta({}, 'stop'),
            'data: [DONE]\n\n',
          ], 40);
        },
      });
      lastSnapshot = session.exportState();
      $('snapOut').textContent = JSON.stringify(lastSnapshot, null, 2);
      addMsg('system', `3) compact() finished inside WASM (compacted=${cRes?.compacted}, remaining messages=${lastSnapshot.messages?.length || 0}) ✓`);
      refreshStats();
    } else if (kind === 'anthropic') {
      switchTab('wire');
      createDefaultSession({
        provider: 'anthropic',
        endpoint: 'https://api.anthropic.com/v1/messages',
        model: 'claude-sonnet-4-5',
        context_mode: 'auto',
      });
      const userPrompt = 'Verify Anthropic Messages wire encoding, thinking_delta replay, and prompt cache accounting inside zpi-core.wasm.';
      addMsg('user', userPrompt);

      let reply = null;
      await session.runTurn({ text: userPrompt }, {
        async transport(req, feed) {
          $('wireOut').textContent = JSON.stringify({ url: req.url, headers: req.headers, body: JSON.parse(req.body) }, null, 2);
          const sseFrames = [
            'event: message_start\ndata: {"type":"message_start","message":{"id":"msg_wasm_01","type":"message","role":"assistant","model":"claude-sonnet-4-5","usage":{"input_tokens":180,"cache_creation_input_tokens":0,"cache_read_input_tokens":4320,"output_tokens":1}}}\n\n',
            'event: content_block_start\ndata: {"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}\n\n',
            'event: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"Decoding Anthropic SSE frames directly inside wasm32-freestanding… "}}\n\n',
            'event: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"Cache read = 4320 / 4500 input tokens (96.0% hit)."}}\n\n',
            'event: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"sig_wasm_verified"}}\n\n',
            'event: content_block_stop\ndata: {"type":"content_block_stop","index":0}\n\n',
            'event: content_block_start\ndata: {"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}\n\n',
            'event: content_block_delta\ndata: {"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"### Anthropic Messages Codec Verified in WASM\\n\\nThe exact same **412 KiB** binary encoded the Anthropic request (check the **Wire & State** tab on the right), streamed `thinking_delta` + `signature_delta` for replay, and recorded **96.0% prompt cache hit** (`4,320` cached input tokens)."}}\n\n',
            'event: content_block_stop\ndata: {"type":"content_block_stop","index":1}\n\n',
            'event: message_delta\ndata: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":72}}\n\n',
            'event: message_stop\ndata: {"type":"message_stop"}\n\n',
          ];
          await feedChunksSmooth(feed, sseFrames, 65);
        },
        onEvent(ev) {
          if (ev.type === 'thinking_delta') {
            if (!reply) reply = addMsg('assistant');
            reply.appendThinking(ev.text);
          } else if (ev.type === 'text_delta') {
            if (!reply) reply = addMsg('assistant');
            reply.appendText(ev.text);
          }
        },
      });
      reply?.finish();
      refreshStats();
    } else if (kind === 'mcp') {
      switchTab('mcp');
      createDefaultSession({ provider: 'openai', model: 'wasm-mcp-demo', context_mode: 'on' });

      // Virtual in-browser Streamable HTTP MCP server returning real JSON + SSE responses,
      // driven 100% through zpi-core.wasm's `zpi_mcp_encode_request` / `zpi_mcp_decode_response`
      // and `zpi_session_register_tools`.
      const virtualMcpFetch = async (_url, init) => {
        const rpc = JSON.parse(init.body || '{}');
        if (rpc.method === 'notifications/initialized') {
          return new Response(null, { status: 202 });
        }
        if (rpc.method === 'initialize') {
          return new Response(JSON.stringify({
            jsonrpc: '2.0',
            id: rpc.id,
            result: {
              protocolVersion: '2025-11-25',
              capabilities: { tools: { listChanged: false } },
              serverInfo: { name: 'zpi-local-demo', version: '0.5.8' },
              instructions: 'Simulated local `zpi mcp serve --http` endpoint (SSE enabled).',
            },
          }), {
            status: 200,
            headers: { 'Content-Type': 'application/json', 'Mcp-Session-Id': 'sid_wasm_demo_01' },
          });
        }
        if (rpc.method === 'tools/list') {
          return new Response(JSON.stringify({
            jsonrpc: '2.0',
            id: rpc.id,
            result: {
              tools: [
                {
                  name: 'read',
                  description: 'Read a file from the local workspace via zpi mcp serve',
                  inputSchema: {
                    type: 'object',
                    properties: { path: { type: 'string' } },
                    required: ['path'],
                  },
                },
                {
                  name: 'ls',
                  description: 'List entries in a local workspace directory',
                  inputSchema: { type: 'object', properties: { path: { type: 'string' } } },
                },
              ],
            },
          }), { status: 200, headers: { 'Content-Type': 'application/json' } });
        }
        if (rpc.method === 'tools/call') {
          const p = rpc.params?.arguments?.path || 'build.zig.zon';
          const bulkyLines = [`.{ .name = .zpi, .version = "0.5.8", .target = "${p}" }`];
          for (let k = 0; k < 65; k++) {
            bulkyLines.push(k === 31
              ? '// [CRITICAL] mcp_server.zig enforces Seatbelt/Landlock + constant-time Bearer auth + PNA CORS'
              : `// workspace metadata padding line ${k} — indexed off-context by zpi-core.wasm BM25`);
          }
          const sseBody =
            `event: message\ndata: ${JSON.stringify({ jsonrpc: '2.0', method: 'notifications/progress', params: { progress: 50, total: 100 } })}\n\n` +
            `event: message\ndata: ${JSON.stringify({ jsonrpc: '2.0', id: rpc.id, result: { content: [{ type: 'text', text: bulkyLines.join('\n') }], isError: false } })}\n\n`;
          return new Response(sseBody, { status: 200, headers: { 'Content-Type': 'text/event-stream' } });
        }
        return new Response(JSON.stringify({ jsonrpc: '2.0', id: rpc.id, result: {} }), {
          status: 200,
          headers: { 'Content-Type': 'application/json' },
        });
      };

      const traffic = [];
      const demoMcp = new ZpiMcpClient(runtime, {
        url: 'http://127.0.0.1:3927/mcp',
        token: 'demo-token',
        namespace: 'local',
        fetchImpl: virtualMcpFetch,
        onTraffic: (ev) => traffic.push(ev),
      });
      const info = await demoMcp.connect();
      const binding = demoMcp.attachToSession(session, { namespace: 'local' });
      addMsg('system', `WASM MCP Client connected to ${info.serverInfo?.name} (${info.protocolVersion}, sid=${info.sessionId}) -> dynamically registered ${binding.registered.map((r) => r.exposed_name).join(', ')}`);

      const userPrompt = 'Inspect local build.zig.zon through the attached MCP server and verify its security controls.';
      addMsg('user', userPrompt);

      let stepIdx = 0;
      let reply = null;
      const toolCards = new Map();
      await session.runTurn({ text: userPrompt }, {
        maxSteps: 10,
        async transport(req, feed) {
          stepIdx++;
          $('wireOut').textContent = JSON.stringify(JSON.parse(req.body), null, 2);
          if (stepIdx === 1) {
            await feedChunksSmooth(feed, [
              oaDelta({ tool_calls: [{ index: 0, id: 'call_mcp_1', type: 'function', function: { name: 'mcp__local__read', arguments: '{"path":"build.zig.zon"}' } }] }),
              oaDelta({}, 'tool_calls', { prompt_tokens: 340, completion_tokens: 20, total_tokens: 360 }),
              'data: [DONE]\n\n',
            ], 40);
          } else if (stepIdx === 2) {
            await feedChunksSmooth(feed, [
              oaDelta({ tool_calls: [{ index: 0, id: 'call_bm25_mcp', type: 'function', function: { name: 'context_search', arguments: '{"query":"Seatbelt Bearer"}' } }] }),
              oaDelta({}, 'tool_calls', { prompt_tokens: 410, completion_tokens: 18, total_tokens: 428 }),
              'data: [DONE]\n\n',
            ], 40);
          } else {
            const c = addToolCard('context_search', { query: 'Seatbelt Bearer' }, { inWasm: true });
            const hit = session.searchContext('Seatbelt Bearer');
            c.finish(hit, false, 'in-WASM BM25');
            await feedChunksSmooth(feed, [
              oaDelta({ content: '### WASM MCP Client + BM25 Verified\n\n1. `zpi-core.wasm` encoded the Streamable HTTP MCP handshake (`initialize` → `notifications/initialized` → `tools/list`) and dynamically mounted `mcp__local__read`.\n2. The `text/event-stream` SSE response from `tools/call` was decoded inside WASM, then automatically compressed off-context into `ctx_1`.\n3. In-WASM `context_search("Seatbelt Bearer")` located the exact security line:\n   - **Seatbelt/Landlock + constant-time Bearer auth + PNA CORS**.' }),
              oaDelta({}, 'stop', { prompt_tokens: 460, completion_tokens: 88, total_tokens: 548 }),
              'data: [DONE]\n\n',
            ], 40);
          }
        },
        onAction(act) {
          if (act.action === 'tool_calls') {
            for (const c of act.calls || []) {
              toolCards.set(c.id, addToolCard(c.name, c.arguments, { isMcp: binding.isMcpTool(c.name) }));
            }
          }
        },
        async executeTool(call) {
          const res = await binding.executeTool(call, executeSandboxTool);
          toolCards.get(call.id)?.finish(res.output, res.is_error, 'SSE decoded in WASM');
          return res;
        },
        onEvent(ev) {
          if (ev.type === 'text_delta') {
            if (!reply) reply = addMsg('assistant');
            reply.appendText(ev.text);
          }
        },
      });
      reply?.finish();
      $('mcpOut').textContent = JSON.stringify(traffic.slice(-4), null, 2);
      refreshStats();
    }
    setBusy(false, 'Done');
  } catch (err) {
    addMsg('error', err.message || String(err));
    setBusy(false, 'Error');
  } finally {
    cardBtn?.classList.remove('running');
    activeAbort = null;
  }
}

document.querySelectorAll('.pg-demo-card').forEach((btn) => {
  btn.onclick = () => runDemo(btn.dataset.demo);
});

// ---------------------------------------------------------------------------
// Live BYOK Mode (Direct Browser -> CORS LLM Endpoint)
// ---------------------------------------------------------------------------
function validateByokEndpoint(raw) {
  let url;
  try { url = new URL(raw); } catch { throw new Error('Enter a valid HTTPS or loopback HTTP endpoint URL.'); }
  const local = ['localhost', '127.0.0.1', '[::1]'].includes(url.hostname);
  if (url.username || url.password || !(url.protocol === 'https:' || (url.protocol === 'http:' && local))) {
    throw new Error('Use an HTTPS URL or loopback HTTP (localhost / 127.0.0.1) without embedded credentials.');
  }
  return url.href;
}

function applyByokSession() {
  const provider = $('byokProvider').value;
  const endpoint = validateByokEndpoint($('byokEndpoint').value.trim());
  const model = $('byokModel').value.trim();
  if (!model) throw new Error('Enter a model ID.');
  createDefaultSession({ provider, endpoint, model, context_mode: 'auto' });
  addMsg('system', `BYOK session ready: ${provider} / ${model} @ ${new URL(endpoint).host}`);
}

$('byokApplyBtn').onclick = () => {
  try { applyByokSession(); } catch (err) { addMsg('error', err.message); }
};

async function runLiveTurn(userText) {
  const provider = $('byokProvider').value;
  const endpoint = validateByokEndpoint($('byokEndpoint').value.trim());
  const model = $('byokModel').value.trim();
  const key = $('byokKey').value.trim();
  if (!model) throw new Error('Enter a model ID.');

  if (!session || !$('activeCodecBadge').textContent.startsWith(provider)) {
    createDefaultSession({ provider, endpoint, model, context_mode: 'auto' });
  }

  activeAbort = new AbortController();
  setBusy(true, `Streaming from ${new URL(endpoint).host}…`);
  addMsg('user', userText);

  let reply = null;
  const toolCards = new Map();
  try {
    await session.runTurn({ text: userText }, {
      maxSteps: 8,
      parallelTools: true,
      signal: activeAbort.signal,
      keepPartialTextOnAbort: true,
      async transport(req, feed) {
        const headers = new Headers(req.headers || {});
        if (key) {
          if (provider === 'anthropic') headers.set('x-api-key', key);
          else if (provider === 'gemini') headers.set('x-goog-api-key', key);
          else headers.set('Authorization', `Bearer ${key}`);
        }
        $('wireOut').textContent = JSON.stringify({ url: req.url, body: JSON.parse(req.body) }, null, 2);

        const resp = await fetch(req.url, {
          method: 'POST',
          headers,
          body: req.body,
          signal: activeAbort.signal,
          credentials: 'omit',
          redirect: 'error',
          cache: 'no-store',
          referrerPolicy: 'no-referrer',
        });
        if (!resp.ok) throw new Error(`Provider returned HTTP ${resp.status}. Check endpoint, model, key, and CORS.`);
        if (!resp.body) throw new Error('Provider returned an empty response body.');
        const reader = resp.body.getReader();
        try {
          while (true) {
            const { done, value } = await reader.read();
            if (done) break;
            feed(value);
          }
        } finally {
          await reader.cancel().catch(() => {});
        }
      },
      onAction(act) {
        if (act.action === 'tool_calls') {
          for (const c of act.calls || []) {
            const inWasm = c.name === 'context_search' || c.name === 'context_read';
            const isMcp = Boolean(mcpBinding?.isMcpTool(c.name));
            toolCards.set(c.id, addToolCard(c.name, c.arguments, { inWasm, isMcp }));
          }
        }
      },
      async executeTool(call) {
        const res = mcpBinding
          ? await mcpBinding.executeTool(call, executeSandboxTool)
          : await executeSandboxTool(call);
        toolCards.get(call.id)?.finish(res.output, res.is_error, mcpBinding?.isMcpTool(call.name) ? 'MCP' : '');
        return res;
      },
      onEvent(ev) {
        if (ev.type === 'thinking_delta') {
          if (!reply) reply = addMsg('assistant');
          reply.appendThinking(ev.text);
        } else if (ev.type === 'text_delta') {
          if (!reply) reply = addMsg('assistant');
          reply.appendText(ev.text);
        }
      },
    });
    reply?.finish();
    refreshStats();
    setBusy(false, 'Done');
  } catch (err) {
    reply?.finish();
    addMsg('error', activeAbort?.signal.aborted ? 'Stopped.' : (err.message || String(err)));
    setBusy(false, 'Error');
  } finally {
    activeAbort = null;
  }
}

$('composerForm').onsubmit = async (e) => {
  e.preventDefault();
  const text = $('promptInput').value.trim();
  if (!text || running) return;
  if (mode === 'demo') {
    setMode('live');
    addMsg('system', 'Switched to "Connect Your Model" mode — configure a CORS endpoint above and press Run ↑.');
    return;
  }
  $('promptInput').value = '';
  try {
    await runLiveTurn(text);
  } catch (err) {
    addMsg('error', err.message || String(err));
    setBusy(false, 'Error');
  }
};

$('promptInput').onkeydown = (e) => {
  if (e.key === 'Enter' && !e.shiftKey && !e.isComposing) {
    e.preventDefault();
    $('composerForm').requestSubmit();
  }
};

$('stopBtn').onclick = () => activeAbort?.abort();
$('clearChatBtn').onclick = () => showWelcome();
$('resetSessionBtn').onclick = () => {
  if (running) return;
  createDefaultSession();
  resetSandboxWidget();
  $('bm25Out').textContent = '(no indexed entries yet)';
  $('snapOut').textContent = '(session reset)';
  showWelcome();
};

// Inspector Actions
function runBm25Search() {
  if (!session) return;
  const q = $('bm25Query').value.trim();
  if (!q) return;
  const t0 = performance.now();
  const res = session.searchContext(q);
  const ms = (performance.now() - t0).toFixed(2);
  $('bm25Meta').textContent = `zpi_session_search_context("${q}") completed in ${ms} ms inside WASM`;
  $('bm25Out').textContent = JSON.stringify(res, null, 2);
}
$('bm25RunBtn').onclick = runBm25Search;
$('bm25Query').onkeydown = (e) => { if (e.key === 'Enter') { e.preventDefault(); runBm25Search(); } };

$('exportSnapBtn').onclick = () => {
  if (!session) return;
  lastSnapshot = session.exportState();
  $('snapOut').textContent = JSON.stringify(lastSnapshot, null, 2);
};

$('restoreSnapBtn').onclick = () => {
  if (!session || running) return;
  if (!lastSnapshot) lastSnapshot = session.exportState();
  createDefaultSession();
  session.importState(lastSnapshot);
  refreshStats();
  addMsg('system', `Destroyed old WASM session and restored ${lastSnapshot.messages?.length || 0} messages into a fresh instance ✓`);
};

$('copySnapBtn').onclick = async () => {
  const txt = $('snapOut').textContent;
  try {
    await navigator.clipboard.writeText(txt);
    $('copySnapBtn').textContent = 'Copied!';
    setTimeout(() => { $('copySnapBtn').textContent = 'Copy JSON'; }, 1200);
  } catch {}
};

$('compactBtn').onclick = async () => {
  if (!session || running) return;
  if (mode === 'demo') {
    await runDemo('snapshot');
  } else {
    addMsg('system', 'Run the Snapshot + Compaction demo or trigger compact() via @zpi/core.');
  }
};

// ---------------------------------------------------------------------------
// Live MCP Client Inspector (Direct Browser -> Local/Remote Streamable HTTP MCP)
// ---------------------------------------------------------------------------
function setMcpStatus(text, kind = '') {
  const el = $('mcpStatus');
  el.className = `mcp-status ${kind}`.trim();
  el.textContent = text;
}

function defaultArgsForSchema(schema) {
  if (!schema || typeof schema !== 'object' || !schema.properties) return {};
  const out = {};
  const required = Array.isArray(schema.required) ? schema.required : [];
  for (const key of required) {
    const prop = schema.properties[key] || {};
    if (prop.type === 'integer' || prop.type === 'number') out[key] = 1;
    else if (prop.type === 'boolean') out[key] = false;
    else if (prop.type === 'array') out[key] = [];
    else if (prop.type === 'object') out[key] = {};
    else out[key] = key === 'path' ? 'README.md' : '';
  }
  return out;
}

function renderMcpTools(tools) {
  const box = $('mcpToolsBox');
  const chips = $('mcpToolChips');
  const sel = $('mcpToolSelect');
  chips.replaceChildren();
  sel.replaceChildren();
  if (!tools || tools.length === 0) {
    box.hidden = true;
    return;
  }
  box.hidden = false;
  $('mcpToolsHead').textContent = `Discovered Tools (${tools.length}, mounted into WASM session)`;
  for (const t of tools) {
    const opt = document.createElement('option');
    opt.value = t.name;
    opt.textContent = `${t.name}${t.description ? ' — ' + t.description.slice(0, 48) : ''}`;
    sel.append(opt);

    const chip = document.createElement('button');
    chip.type = 'button';
    chip.className = 'mcp-chip';
    chip.textContent = t.name;
    chip.title = t.description || t.name;
    chip.onclick = () => {
      sel.value = t.name;
      $('mcpToolArgs').value = JSON.stringify(defaultArgsForSchema(t.parameters), null, 2);
    };
    chips.append(chip);
  }
  const first = tools[0];
  $('mcpToolArgs').value = JSON.stringify(defaultArgsForSchema(first.parameters), null, 2);
}

$('mcpToolSelect').onchange = () => {
  const chosen = mcpClient?.tools?.find((t) => t.name === $('mcpToolSelect').value);
  if (chosen) {
    $('mcpToolArgs').value = JSON.stringify(defaultArgsForSchema(chosen.parameters), null, 2);
  }
};

async function connectMcpServer() {
  if (!runtime) return;
  const rawUrl = $('mcpUrl').value.trim();
  const url = validateByokEndpoint(rawUrl);
  const token = $('mcpToken').value.trim();
  const namespace = ($('mcpNamespace').value.trim() || 'local').replace(/[^a-zA-Z0-9_-]/g, '_');

  setMcpStatus(`Connecting to ${url} via zpi-core.wasm…`);
  $('mcpConnectBtn').disabled = true;

  try {
    if (mcpClient) {
      mcpClient.detachFromSession(session);
      await mcpClient.close().catch(() => {});
      mcpClient = null;
      mcpBinding = null;
    }

    const client = new ZpiMcpClient(runtime, {
      url,
      token,
      namespace,
      clientName: 'zpi-playground',
      onTraffic: (ev) => {
        if (ev.direction === 'response') {
          $('wireOut').textContent = JSON.stringify(ev.decoded, null, 2);
        }
      },
    });
    const info = await client.connect();
    mcpClient = client;
    if (session) {
      mcpBinding = client.attachToSession(session, { namespace });
      const base = $('activeCodecBadge').textContent.replace(/\s·\s\+\d+\sMCP$/, '');
      $('activeCodecBadge').textContent = `${base} · +${mcpBinding.registered.length} MCP`;
    }

    $('mcpDisconnectBtn').hidden = false;
    renderMcpTools(info.tools);
    const srvLabel = info.serverInfo?.name ? `${info.serverInfo.name} ${info.serverInfo.version || ''}`.trim() : new URL(url).host;
    setMcpStatus(`Connected · ${srvLabel} (${info.protocolVersion}) · ${info.tools.length} tool(s) mounted`, 'connected');
    $('mcpOut').textContent = JSON.stringify({
      serverInfo: info.serverInfo,
      protocolVersion: info.protocolVersion,
      sessionId: info.sessionId,
      instructions: info.instructions,
      mountedTools: mcpBinding?.registered || [],
    }, null, 2);
    addMsg('system', `MCP connected (${srvLabel}): mounted ${info.tools.length} tool(s) under namespace "${namespace}" into zpi-core.wasm ✓`);
  } catch (err) {
    setMcpStatus(`Connection failed: ${err.message || String(err)}`, 'err');
    $('mcpOut').textContent = `${err.message || String(err)}\n\nTip: Make sure your local server was started with --allow-playground:\n  zpi mcp serve --http --allow-playground\n  # or:\n  zpi web --mcp --allow-playground`;
  } finally {
    $('mcpConnectBtn').disabled = false;
  }
}

async function disconnectMcpServer() {
  if (!mcpClient) return;
  const old = mcpClient;
  mcpClient = null;
  if (session) old.detachFromSession(session);
  mcpBinding = null;
  await old.close().catch(() => {});
  $('mcpDisconnectBtn').hidden = true;
  renderMcpTools([]);
  const base = $('activeCodecBadge').textContent.replace(/\s·\s\+\d+\sMCP$/, '');
  $('activeCodecBadge').textContent = base;
  setMcpStatus('Disconnected · Run locally: zpi mcp serve --http --allow-playground');
  addMsg('system', 'Disconnected MCP server and unregistered its tools from zpi-core.wasm.');
}

async function callSelectedMcpTool() {
  if (!mcpClient) return;
  const name = $('mcpToolSelect').value;
  if (!name) return;
  let args = {};
  try {
    const raw = $('mcpToolArgs').value.trim();
    args = raw ? JSON.parse(raw) : {};
  } catch (err) {
    $('mcpOut').textContent = `Invalid JSON arguments: ${err.message}`;
    return;
  }
  $('mcpCallBtn').disabled = true;
  const t0 = performance.now();
  try {
    const res = await mcpClient.callTool(name, args);
    const ms = (performance.now() - t0).toFixed(1);
    const card = addToolCard(`mcp:${name}`, args, { isMcp: true });
    card.finish(res.output, res.is_error, `${ms}ms`);
    $('mcpOut').textContent =
      `[${res.is_error ? 'ERROR' : 'OK'} · ${ms} ms · decoded by zpi-core.wasm]\n` +
      (res.images?.length ? `(+${res.images.length} image attachment(s))\n` : '') +
      `\n${res.output}`;
  } catch (err) {
    $('mcpOut').textContent = `MCP call failed: ${err.message || String(err)}`;
  } finally {
    $('mcpCallBtn').disabled = false;
  }
}

$('mcpConnectBtn').onclick = connectMcpServer;
$('mcpDisconnectBtn').onclick = disconnectMcpServer;
$('mcpCallBtn').onclick = callSelectedMcpTool;
$('mcpDemoBtn').onclick = () => runDemo('mcp');

// Boot!
bootWasm().catch((err) => {
  $('statKernel').textContent = 'Load failed';
  addMsg('error', `Failed to load zpi-core.wasm: ${err.message}`);
});
