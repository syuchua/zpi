// Install command presets
const installPresets = {
  curl: "curl -fsSL https://zpi.yuchu.me/install.sh | bash",
  brew: "brew install syuchua/tap/zpi",
  windows: "irm https://zpi.yuchu.me/install.ps1 | iex",
  docker: "docker run --rm -it -e ANTHROPIC_API_KEY -v \"$PWD:/workspace\" ghcr.io/syuchua/zpi:latest",
  update: "zpi update",
};

const installCodeEl = document.getElementById("installCode");
document.querySelectorAll(".install-tab").forEach((tab) => {
  tab.addEventListener("click", () => {
    document.querySelectorAll(".install-tab").forEach((t) => t.classList.remove("active"));
    tab.classList.add("active");
    installCodeEl.textContent = installPresets[tab.dataset.install];
  });
});

// Generic copy helper
async function copyText(text, btn) {
  try {
    await navigator.clipboard.writeText(text);
  } catch {
    const ta = document.createElement("textarea");
    ta.value = text;
    document.body.appendChild(ta);
    ta.select();
    document.execCommand("copy");
    document.body.removeChild(ta);
  }
  const orig = btn.textContent;
  btn.textContent = currentLang === "zh" ? "已复制" : "Copied!";
  setTimeout(() => {
    btn.textContent = orig;
  }, 1500);
}

document.getElementById("copyInstallBtn").addEventListener("click", (e) => {
  copyText(installCodeEl.textContent, e.currentTarget);
});

document.querySelectorAll("[data-copy]").forEach((btn) => {
  btn.addEventListener("click", () => copyText(btn.dataset.copy, btn));
});

// Interactive TUI scenarios
const terminalDemos = {
  context: `
<div><span class="t-amber">&gt;</span> Run the full test suite, find the failing cipher block, and verify with Python</div>
<div class="t-box">
  <div><span class="t-sky">bash</span> pytest -v <span class="t-dim">(48.2 KiB → indexed as <span class="t-green">ctx_1</span>, saved ~12.8k tok)</span></div>
  <div><span class="t-sky">code_exec</span> <span class="t-dim">python · 5 lines · 2 bridged tool calls (Seatbelt network=off)</span></div>
  <div class="t-green">↳ zpi.call("context_search", id="ctx_1", query="AES_GCM") → L57 nonce mismatch</div>
</div>
<div><span class="t-green">●</span> Fixed nonce reuse in <span class="t-amber">crypto.py:57</span>. Session: <span class="t-amber">88.4% cache hit</span> · <span class="t-green">ctx -12.8k tok</span> · <span class="t-dim">$0.011</span></div>`,

  lsp: `
<div><span class="t-amber">&gt;</span> Fix checksum validation in src/cli/self_update.zig and verify</div>
<div class="t-box">
  <div><span class="t-sky">edit</span> src/cli/self_update.zig <span class="t-dim">(+14 -3 · 11 ms)</span></div>
  <div class="t-green">↳ [plugin:lsp] zls diagnostics: 0 errors, 0 warnings (38 ms, poll loop)</div>
</div>
<div><span class="t-green">●</span> Updated SHA-256 verification and confirmed clean compile via native <span class="t-amber">zpi-lsp</span> worker (zero Node.js).</div>
<div class="t-dim" style="margin-top:10px;">$ zpi plugin list → lsp (runtime=executable · 459 KB), memory (runtime=executable · 475 KB)</div>`,

  memory: `
<div><span class="t-amber">&gt;</span> /plugin:memory:search zig cache tmp</div>
<div class="t-box">
  <div><span class="t-amber">[project · score 4.82]</span> Never rm -rf .zig-cache/tmp on CI cache hits; clear contents with rm -rf .zig-cache/tmp/* instead.</div>
  <div class="t-dim" style="margin-top:6px;">[global · score 2.91] Zero-libc Linux musl builds use std.os.linux.fcntl &amp; getpid instead of std.c.*.</div>
</div>
<div><span class="t-green">●</span> Recalled 2 notes in <span class="t-amber">0.6 ms</span> via bilingual English + CJK BM25 index (atomic mode 0600).</div>`,

  subagent: `
<div><span class="t-amber">&gt;</span> Audit OAuth refresh logic and add worktree diff tests in parallel</div>
<div class="t-box">
  <div><span class="t-green">✓</span> <span class="t-amber">review</span>   readOnly=true  · 4 turns · 3.1s · <span class="t-dim">src/auth.zig audited</span></div>
  <div><span class="t-green">✓</span> <span class="t-amber">tests</span>    worktree=iso   · 6 turns · 8.4s · <span class="t-dim">+42 -3 unified diff captured</span></div>
</div>
<div><span class="t-green">●</span> Both subagents settled cleanly. Usage rolled up into <span class="t-amber">/cost</span> ($0.018 · 91% prompt cache hit).</div>`,

  sandbox: `
<div><span class="t-amber">$</span> zpi --security secure --sandbox workspace-write</div>
<div class="t-box">
  <div><span class="t-rose">!</span> <span class="t-amber">Approval Required</span> · tool: <span class="t-sky">bash</span></div>
  <div class="t-dim">command: curl -sSf https://api.github.com/repos/syuchua/zpi/releases/latest</div>
  <div style="margin-top:6px;"><span class="t-green">[y]</span> once &nbsp; <span class="t-sky">[s]</span> session &nbsp; <span class="t-amber">[a]</span> always (0600 rule) &nbsp; <span class="t-rose">[N]</span> deny</div>
</div>
<div class="t-dim">OS confinement active: Seatbelt (macOS) / Landlock (Linux) · SSRF filter fail-closed.</div>`,

  goal: `
<div><span class="t-amber">&gt;</span> /goal --verify "zig build test" Guard Linux ENAMETOOLONG in system_prompt.zig</div>
<div class="t-box">
  <div><span class="t-violet">[iter 1/5]</span> Added isStatSafePath() segment check (&lt;= 255 B) + unit tests</div>
  <div><span class="t-green">[verify]</span>   zig build test → <span class="t-green">369/369 passed</span> (2.4s under workspace-write sandbox)</div>
</div>
<div><span class="t-green">&lt;goal-complete/&gt;</span> Regression fixed and verified cleanly.</div>`,
};

const terminalOutput = document.getElementById("terminalOutput");
terminalOutput.innerHTML = terminalDemos.context;

document.querySelectorAll(".demo-tab").forEach((btn) => {
  btn.addEventListener("click", () => {
    document.querySelectorAll(".demo-tab").forEach((b) => b.classList.remove("active"));
    btn.classList.add("active");
    terminalOutput.innerHTML = terminalDemos[btn.dataset.demo];
  });
});

// 5-way same-host benchmark data (Apple M4, macOS 27.2.1 arm64, 3 warmups + 20 samples, isolated HOME)
const benchData = {
  help_ms: {
    unit: "ms",
    noteEn: "CLI --help p50 wall time (lower is better). Codex measured directly on its Rust native binary (npm wrapper adds ~25 ms → 37.74 ms).",
    noteZh: "CLI --help p50 耗时（越低越好）。Codex 直接测底层 Rust 原生二进制以保证公平（通过默认 npm 包装器启动为 37.74 ms）。",
    rows: [
      { name: "zpi 0.4.0", sub: "Zig 0.17.0 · Native", val: 2.85, p95: "p95 3.83 ms", isZpi: true },
      { name: "codex 0.174.0", sub: "Rust · Native binary*", val: 12.49, p95: "p95 13.08 ms" },
      { name: "opencode 2.4.5", sub: "Bun · Compiled JS", val: 40.92, p95: "p95 43.07 ms" },
      { name: "claude 2.1.337", sub: "Bun · Compiled JS", val: 52.68, p95: "p95 54.37 ms" },
      { name: "pi 1.7.0", sub: "Node.js 24 · TS/JS", val: 137.48, p95: "p95 143.99 ms" },
    ],
  },
  version_ms: {
    unit: "ms",
    noteEn: "Fresh-process --version p50 wall time via Python wait4 (lower is better). Codex npm wrapper measured 38.15 ms.",
    noteZh: "新进程 --version p50 耗时，基于 Python wait4 同机采样（越低越好）。Codex 通过默认 npm 包装器为 38.15 ms。",
    rows: [
      { name: "zpi 0.4.0", sub: "Zig 0.17.0 · Native", val: 3.41, p95: "p95 4.27 ms", isZpi: true },
      { name: "codex 0.174.0", sub: "Rust · Native binary*", val: 11.11, p95: "p95 11.50 ms" },
      { name: "claude 2.1.337", sub: "Bun · Compiled JS", val: 14.61, p95: "p95 14.89 ms" },
      { name: "opencode 2.4.5", sub: "Bun · Compiled JS", val: 41.83, p95: "p95 42.89 ms" },
      { name: "pi 1.7.0", sub: "Node.js 24 · TS/JS", val: 115.4, p95: "p95 117.89 ms" },
    ],
  },
  rss_mib: {
    unit: "MiB",
    noteEn: "Maximum sampled peak resident set size (ru_maxrss) during --help (lower is better).",
    noteZh: "执行 --help 期间采样的峰值常驻内存 ru_maxrss（越低越好）。",
    rows: [
      { name: "zpi 0.4.0", sub: "Zig 0.17.0 · Native", val: 2.11, p95: "static exec", isZpi: true },
      { name: "codex 0.174.0", sub: "Rust · Native binary", val: 18.53, p95: "Rust CLI" },
      { name: "opencode 2.4.5", sub: "Bun · Compiled JS", val: 86.52, p95: "Bun VM" },
      { name: "claude 2.1.337", sub: "Bun · Compiled JS", val: 88.38, p95: "Bun VM" },
      { name: "pi 1.7.0", sub: "Node.js 24 · TS/JS", val: 126.2, p95: "V8 heap" },
    ],
  },
  size_mb: {
    unit: "MB",
    noteEn: "Inode-deduplicated installed footprint on disk (macOS arm64). pi requires an external Node.js runtime on top of its 121 MB package.",
    noteZh: "按 inode 去重后的本地磁盘占用（macOS arm64）。pi 在 121 MB 依赖包之外还需额外部署 Node.js 运行时。",
    rows: [
      { name: "zpi 0.4.0", sub: "Single Zig binary", val: 3.69, p95: "zero runtime deps", isZpi: true },
      { name: "pi 1.7.0", sub: "npm package (+ Node)", val: 120.99, p95: "+ Node.js runtime" },
      { name: "opencode 2.4.5", sub: "Bun single executable", val: 224.92, p95: "Mach-O arm64" },
      { name: "codex 0.174.0", sub: "Rust native binary", val: 266.13, p95: "347.4 MB w/ npm pkg" },
      { name: "claude 2.1.337", sub: "Bun single executable", val: 393.29, p95: "Mach-O arm64" },
    ],
  },
};

let activeMetric = "help_ms";
let currentLang = localStorage.getItem("zpi_lang") || "en";

function renderBenchBars() {
  const ds = benchData[activeMetric];
  const maxVal = Math.max(...ds.rows.map((r) => r.val));
  const zpiVal = ds.rows.find((r) => r.isZpi).val;
  const container = document.getElementById("benchBars");
  const noteEl = document.getElementById("benchMetricNote");

  container.innerHTML = ds.rows
    .map((r) => {
      const pct = Math.max(1.8, (r.val / maxVal) * 100);
      const mult = r.isZpi
        ? currentLang === "zh"
          ? "1.0× 基准"
          : "1.0× baseline"
        : `${(r.val / zpiVal).toFixed(1)}× ${currentLang === "zh" ? "高于 Zpi" : "vs Zpi"}`;

      return `
      <div class="bar-item">
        <div class="bar-agent">
          <div class="bar-agent-name ${r.isZpi ? "is-zpi" : ""}">${r.name}</div>
          <div class="bar-agent-sub">${r.sub}</div>
        </div>
        <div class="bar-track">
          <div class="bar-fill ${r.isZpi ? "is-zpi" : ""}" style="width:${pct.toFixed(1)}%"></div>
        </div>
        <div class="bar-val ${r.isZpi ? "is-zpi" : ""}">
          ${r.val.toFixed(2)} ${ds.unit}
          <span class="ratio">${mult} · ${r.p95}</span>
        </div>
      </div>`;
    })
    .join("");

  noteEl.textContent = currentLang === "zh" ? ds.noteZh : ds.noteEn;
}

document.querySelectorAll(".metric-tab").forEach((btn) => {
  btn.addEventListener("click", () => {
    document.querySelectorAll(".metric-tab").forEach((b) => b.classList.remove("active"));
    btn.classList.add("active");
    activeMetric = btn.dataset.metric;
    renderBenchBars();
  });
});

// Full EN / ZH dictionary
const i18nZh = {
  "nav.playground": "在线体验",
  "nav.docs": "文档",
  "nav.bench": "性能基准",
  "nav.feat": "核心架构",
  "nav.plugins": "官方插件",
  "nav.changelog": "更新日志",
  "nav.quickstart": "快速上手",
  "nav.cta": "立即安装",
  "hero.playground": "在线试玩 110 KB WASM 演练场 →",
  "hero.pill": "纯 Zig 0.17.0 · Context Mode · Code Mode · OS 沙盒 · 零 Node.js 插件",
  "hero.title": "为原生速度而生的终端编程代理。",
  "hero.sub": "单一独立 Zig 可执行文件。~2.8 ms 启动、~2.1 MiB 峰值内存，内置纯 Zig Context Mode (BM25)、OS 沙盒 Code Mode、缓存与成本观测，以及零 Node.js 官方 LSP / Memory / Render 插件。",
  "kpi.1.lbl": "CLI --help 启动 (p50)",
  "kpi.1.delta": "比 Claude Code 快 18.5× · 比 pi 快 48.2×",
  "kpi.2.lbl": "峰值内存 RSS",
  "kpi.2.delta": "比 OpenCode / Claude 小 41×+",
  "kpi.3.lbl": "单一可执行体积",
  "kpi.3.delta": "比 Codex / Claude 小 64×–94×",
  "kpi.4.lbl": "官方 Zig LSP 插件",
  "kpi.4.delta": "零 Node.js · SHA-256 自动校验",
  "bench.kicker": "多维度同机实测基准",
  "bench.title": "把启动耗时、内存与体积压缩到原生极限。",
  "bench.desc": "基于同一台 Apple M4 (macOS arm64) 主机、独立临时 HOME 环境，与 Codex、Claude Code、OpenCode 和 pi 进行 20 次同口径对比实测。",
  "bench.tab.help": "CLI --help 启动",
  "bench.tab.ver": "冷启动 --version",
  "bench.tab.rss": "峰值内存 RSS",
  "bench.tab.size": "磁盘体积 Footprint",
  "bench.deep.1": "大历史会话恢复 (RPC)",
  "bench.deep.2": "流式 SSE 与文件工具往返",
  "bench.deep.3": "Zpi 全屏原生 TUI 实测",
  "bench.matrix.kicker": "架构与能力多维对比矩阵",
  "feat.kicker": "核心架构",
  "feat.title": "用 Zig 从第一性原理构建的完整 Agent 运行时。",
  "feat.desc": "不靠臃肿运行时堆砌：原生全屏终端、多 Provider 协议、OS 级沙盒、并行子代理、MCP/RPC/Zed ACP 与原子自更新全部内建。",
  "f1.title": "原生全屏 TUI 与滚动模式",
  "f1.desc": "支持代码语法高亮、CJK 表格动态重排、/diff、/rewind 文件快照回滚、/goal 自主验证循环，以及 OSC 7501 生命周期状态。",
  "f2.title": "多 Provider 与三层模型目录",
  "f2.desc": "原生支持 OpenAI Responses/Chat、Anthropic 缓存与思考链、Google Gemini SSE、OAuth 登录及 zpi models sync 在线同步。",
  "f3.title": "OS 沙盒与可信边界",
  "f3.desc": "默认开启 workspace-write OS 沙盒（Seatbelt / Landlock / bwrap），防 SSRF 的纯 Zig web_search/web_fetch，--security secure 交互审批与不可信 AGENTS.md 隔离。",
  "f4.title": "并行 Worktree 子代理",
  "f4.desc": "默认开箱可用，并发批次自动启用 git worktree 隔离（单批最多 8 个子代理）、严格工具权限子集、自动压缩与 /cost 汇总。",
  "f5.title": "MCP、JSONL RPC 与 Zed ACP",
  "f5.desc": "完整支持 stdio / Streamable HTTP / SSE MCP 客户端，附零依赖 TS/Python RPC SDK，并原生支持 Zed 编辑器的 ACP v1 协议。",
  "f6.title": "内置原子自更新",
  "f6.desc": "一条 zpi update 即可完成主程序 SHA-256 校验与原子软链切换；附带 --plugins 可同步更新全部托管插件（--only-plugins 仅更新插件）。",
  "plug.kicker": "官方插件生态 · syuchua/zpi-plugins",
  "plug.title": "纯 Zig 原生 Worker 插件，彻底告别 Node.js 依赖。",
  "plug.desc": "基于 runtime: \"executable\" 协议，安装时自动按平台拉取约 460 KB 裁剪二进制并校验 SHA-256，全程在 Zpi 沙盒内通过 NDJSON 通信。",
  "p1.desc": "单线程 poll() JSON-RPC 2.0 客户端，开箱支持 zls、typescript-language-server、pyright、ruff、gopls、rust-analyzer 与 clangd，每次 edit/write 后自动附加编译诊断。",
  "p2.desc": "支持 project + global 双作用域与原子 0600 JSON 存储，内置中英双语（英文分词 + CJK unigram/bigram）BM25 召回，在会话开启时静默注入高相关记忆。",
  "p3.desc": "基于 render_block 按需懒加载的终端渲染引擎：2D Unicode LaTeX 公式（分式/根号/求和/矩阵）、Mermaid 流程图/时序图/状态图/饼图，以及 30+ 语言多主题代码卡片。",
  "p4.desc": "纯 Zig Chrome DevTools Protocol (CDP) 浏览器自动化 Worker，零 Node.js / Playwright 依赖：紧凑 [eN] DOM 快照、点击/表单交互、多模态截图直传模型、JS 执行与实时 console/network 报错捕获。",
  "sdk.title": "用 Zig 开发你自己的原生插件",
  "sdk.desc": "一条命令脚手架即可生成可编译的 Zig 0.17.0 Worker 项目与 zpi-plugin.json 清单。",
  "qs.kicker": "5 分钟快速上手",
  "qs.title": "从零到原生 Agent 工作流，只需四步。",
  "qs.1.t": "1. 安装 Zpi",
  "qs.1.d": "自动识别 macOS / Linux (x64, arm64, glibc, musl) 并校验 SHA-256。",
  "qs.2.t": "2. 交互式初始化",
  "qs.2.d": "运行 zpi init（或直接首次启动 zpi）选择服务商、保存 0600 凭据/OAuth 登录、设置默认模型并检查沙盒。",
  "qs.3.t": "3. 安装原生插件",
  "qs.3.d": "一键安装纯 Zig 的 LSP 实时诊断和跨会话 BM25 记忆插件。",
  "qs.4.t": "4. 体检并启动",
  "qs.4.d": "运行 zpi doctor 检查沙盒与模型配置，随后直接进入交互终端。",
  "footer.copy": "Zpi · 基于 Zig 0.17.0 构建的原生终端编程代理",
};

const i18nEn = {};
document.querySelectorAll("[data-i18n]").forEach((el) => {
  i18nEn[el.dataset.i18n] = el.textContent;
});

function applyLang(lang) {
  currentLang = lang;
  localStorage.setItem("zpi_lang", lang);
  const dict = lang === "zh" ? i18nZh : i18nEn;
  document.querySelectorAll("[data-i18n]").forEach((el) => {
    if (dict[el.dataset.i18n]) {
      el.textContent = dict[el.dataset.i18n];
    }
  });
  document.getElementById("langToggle").textContent = lang === "zh" ? "EN" : "中文";
  document.documentElement.lang = lang === "zh" ? "zh-CN" : "en";
  renderBenchBars();
}

document.getElementById("langToggle").addEventListener("click", () => {
  applyLang(currentLang === "zh" ? "en" : "zh");
});

applyLang(currentLang);
