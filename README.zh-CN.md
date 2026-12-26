<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/zpi-banner-dark.svg" />
  <source media="(prefers-color-scheme: light)" srcset="assets/zpi-banner-light.svg" />
  <img alt="Zpi — 原生 Zig 终端编码 Agent" src="assets/zpi-banner-dark.svg" width="520" />
</picture>

<p>
  <strong>一个用 Zig 0.17.0 编写的实验性终端编码 Agent。</strong><br />
  2.18–3.24 MB 独立二进制（Linux 无头版 1.73 MB）· 2.98 ms 启动 · 32 会话仅 87.2 MiB · 操作系统级沙箱 · 零 Node 官方插件
</p>

<p>
  <a href="https://zpiagent.com"><img src="https://img.shields.io/badge/Website-zpiagent.com-F7A41D?style=flat-square&logoColor=09090B" alt="Website" /></a>
  <a href="https://github.com/syuchua/zpi/releases/latest"><img src="https://img.shields.io/github/v/release/syuchua/zpi?style=flat-square&color=10B981" alt="Latest Release" /></a>
  <a href="https://github.com/syuchua/zpi/actions/workflows/ci.yml"><img src="https://img.shields.io/github/actions/workflow/status/syuchua/zpi/ci.yml?style=flat-square&label=CI" alt="CI" /></a>
  <a href="https://github.com/syuchua/zpi-plugins"><img src="https://img.shields.io/badge/Plugins-syuchua%2Fzpi--plugins-18181B?style=flat-square" alt="Official Plugins" /></a>
  <img src="https://img.shields.io/badge/Zig-0.17.0-F7A41D?style=flat-square&logo=zig&logoColor=white" alt="Zig 0.17.0" />
</p>

<p>
  <a href="https://zpiagent.com">官网</a> ·
  <a href="https://zpiagent.com/playground/">WASM Playground</a> ·
  <a href="#快速开始">快速开始</a> ·
  <a href="#基准测试">基准测试</a> ·
  <a href="#官方-zig-插件">官方插件</a> ·
  <a href="#文档">文档</a> ·
  <a href="README.md">English</a> ·
  <strong>简体中文</strong>
</p>

<p>
  <img alt="Zpi v0.5.5 终端编码 Agent 演示 — 操作系统沙箱、内联 diff、浮动设置抽屉、BM25 Context Mode 与 /cost 缓存分析" src="assets/hero.gif" width="840" /><br />
  <sub><code>zpi doctor</code> · 全屏 TUI · 自动展开的内联 diff · 浮动设置抽屉 · 纯 Zig BM25 Context Mode（<code>ctx -631</code>）· 实时 <code>/cost</code> 缓存分析</sub>
</p>

</div>

---

**Zpi** 的灵感来自 [pi](https://github.com/earendil-works/pi) 与 [pi-rust](https://github.com/bigfish1913/pi-rust)，专注于原生极速启动、极低的内存占用、Zig 原生交互式终端、操作系统级沙箱，以及纯 Zig 可执行 worker 插件。Zpi 是独立实现，并非 pi 的即插即用替代品——功能层面的对等情况见[兼容性矩阵](docs/spec/compatibility-matrix.md)。

## 快速开始

### 安装预构建版本

支持 **macOS（`arm64` / `x64`）**、**Linux（`x64` / `arm64`，`glibc` 与 `musl` 均可）**，以及 **Windows x64 预览版**。

```sh
# Shell 安装脚本（自动识别操作系统/架构/libc，SHA-256 校验，原子符号链接）
curl -fsSL https://zpiagent.com/install.sh | bash

# Linux 更轻量的无头版（无 TUI，适合服务器 / CI / 容器）
curl -fsSL https://zpiagent.com/install.sh | ZPI_HEADLESS=1 bash

# Homebrew（macOS 与 Linux）
brew install syuchua/tap/zpi

# 容器镜像（GHCR 上的多架构 linux/amd64 与 linux/arm64）
docker run --rm -it -e ANTHROPIC_API_KEY -v "$PWD:/workspace" ghcr.io/syuchua/zpi:latest
```

> Shell 安装脚本兼容 POSIX `sh`（`| sh` 同样可用）。Linux 上可传 `--headless`（或 `ZPI_HEADLESS=1`）安装无 TUI 版本；可传 `--without-search-tools` 或 `--with-search-tools` 控制是否安装可选的 `rg` / `fd`。随时可用 `zpi update` 升级 Zpi（加 `--plugins` 同时更新受管插件，加 `--only-plugins` 则只更新插件）。

在 Windows x64 上，通过 PowerShell 安装，并使用 PowerShell 7 或 Git Bash 执行 Agent 的 shell 命令。

```powershell
irm https://zpiagent.com/install.ps1 | iex
zpi doctor
zpi --shell pwsh
```

Windows 上运行时没有操作系统沙箱隔离，并会显示警告。要求沙箱的配置会 fail closed（拒绝运行）。详见[安装指南](docs/install.md#install-on-windows-x64-preview)与 [Windows 支持限制](docs/spec/windows-and-web.md)。

### 上手五分钟

直接在终端运行 `zpi`——如果尚未配置凭据，**交互式首次运行向导**会引导你选择 provider（OpenAI、Anthropic、Gemini、Codex、Copilot、OpenRouter），通过 API key（`0600`）或 OAuth 登录，设置默认模型，并检查操作系统沙箱状态。随时可用 `zpi init` 重新运行向导。

```sh
# 1. 交互式一步配置（或首次启动时直接运行 `zpi`）
zpi init
# 非交互式替代方式：
#   zpi auth login anthropic               # 或：zpi auth set openai --api-key-env OPENAI_API_KEY
#   zpi models set-default anthropic/claude-sonnet-4-6

# 2. 可选：安装官方纯 Zig 插件（完全不需要 Node.js）
zpi plugin install syuchua/zpi-plugins/plugins/lsp
zpi plugin install syuchua/zpi-plugins/plugins/memory

# 3. 验证凭据、操作系统沙箱后端与工具（加 --strict 可在有警告时以非零码退出）
zpi doctor

# 4. 运行一次性 prompt，或打开交互式 TUI
zpi -p "Explain this project"
zpi
```

#### 自定义端点 / API 中转（跳过首次运行向导）

如果你使用自定义的 OpenAI/Anthropic/Gemini 兼容中转，或已有 `pi` 配置，可以把 `~/.pi/agent/models.json` 复制到 `~/.zpi/agent/models.json`（或设置 `PI_CODING_AGENT_DIR=~/.pi/agent`），再创建一个最小的 `~/.zpi/agent/settings.json`，从而完全跳过 `zpi init`：

```sh
mkdir -p ~/.zpi/agent
cp ~/.pi/agent/models.json ~/.zpi/agent/models.json   # 复用已有的 pi 中转/provider 定义
cat <<'EOF' > ~/.zpi/agent/settings.json
{
  "defaultProvider": "your-relay-provider",
  "defaultModel": "your-model-id"
}
EOF
zpi   # 直接进入 TUI，不出现首次运行向导
```

完整的 `settings.json` 与 `models.json` 选项见 [docs/settings.md](docs/settings.md)。

### 从源码构建

需要 macOS、Linux 或 Windows x64 上的 **Zig 0.17.0**（`rg` 与 `fd`/`fdfind` 为 `grep`/`find` 的可选项）。

```sh
zig build                      # ReleaseSafe 二进制 -> ./zig-out/bin/zpi（本地调试与问题排查推荐）
zig build -Doptimize=ReleaseSmall -Dstrip  # 精简发布构建（GitHub Releases 默认）
zig build -Doptimize=Debug     # Debug 构建
zig build -Dtui=none           # 无头二进制，用于 -p、--mode json、--mode rpc、--mode acp
```

### 可选浏览器 UI（`zpi-web` 插件）与在线 WASM Playground

- **在浏览器中直接体验（零安装）**：在 **[zpiagent.com/playground](https://zpiagent.com/playground/)** 试用 399.7 KiB（0 个 host import）的 freestanding Zig WASM 内核——包含一键 BM25 Context Mode、实时 DOM Agent、状态快照/压缩、Anthropic wire/cache 演示与 BYOK 模式。
- **本地工作区（`zpi-web`）**：[Zpi Web](docs/zpi-web.md) 是一个可选的**纯 Zig app 插件**（约 555 KB，完全不需要 Node.js），提供安全的 Markdown 渲染、可折叠的 Thinking 块、实时工具卡片与原生审批、Plan Mode / Compact / token 遥测、图片附件、会话历史、受限范围的文件编辑、Git diff，以及独立的 WASM Chromium 扩展导出器：

```sh
zpi plugin install syuchua/zpi-plugins/plugins/web
zpi web --workspace /path/to/project --open    # 加 --edit 可手动保存文件
```

---

## 基准测试

### 多 Agent 实测对比（同一主机，Apple M4 / macOS arm64）

在 Apple M4（`macOS arm64`）上对比 **Zpi 0.6.4** 与 Codex、pi、OpenCode、Claude Code：32 并发会话内存（每会话 512 条合成消息，31 次采样中位数，包含共享后端服务，无模型推理）、终端输入回显延迟（96 次输入）、空闲 CPU（3 × 10 s，100% = 1 核）、`--version` 启动及 8,192 条消息恢复（3 次预热，15 次采样中位数）：

| Agent | 32 会话内存 | 空闲 CPU | 输入回显 P95 | `--version` | 恢复 8,192 条消息 |
| --- | ---: | ---: | ---: | ---: | ---: |
| **Zpi 0.6.4**（`Zig 0.17.0`） | **87.2 MiB** | 0.086% | **1.08 ms** | **2.98 ms** | **20.35 ms** |
| **Codex 0.179.0** | 994.8 MiB | 0.586% | 25.67 ms | 34.41 ms | 1,621.81 ms |
| **pi 1.10.0** | 3,091.2 MiB | 0.040% | 9.62 ms | 107.81 ms | 267.15 ms |
| **OpenCode 2.5.1** | 4,602.3 MiB | 28.933% | 14.39 ms | 37.00 ms | 314.51 ms |
| **Claude Code 2.1.337** | 5,245.1 MiB | 9.234% | 14.11 ms | 12.55 ms | 249.20 ms |

<sub>`v0.6.4` `ReleaseSmall` strip 后的独立二进制大小：**2.45 MB**（macOS arm64，压缩包 `1.30 MB`）、**2.75 MB**（Linux x64 gnu/musl）、**2.18 MB**（Linux arm64 gnu/musl）、**2.14 MB / 1.73 MB**（Linux x64 / arm64 `-Dtui=none` 无头版）、**3.24 MB**（Windows x64 预览版）与 **399.7 KiB**（`zpi-core.wasm`）。Context Mode 本地 800 行日志回放实测**总请求字节数减少 79.1%**（关闭 `139.3 kB` → 自动 `29.1 kB`，含检索回合）。完整数据见 [zpiagent.com/benchmarks](https://zpiagent.com/benchmarks/)。</sub>

### 深度会话恢复、流式传输与原生 TUI

来自 [docs/spec/performance-baseline.md](docs/spec/performance-baseline.md) 的同主机回环 RPC 与 80×24 PTY 测量：

| 工作负载 | Zpi | rpi | pi |
| --- | ---: | ---: | ---: |
| 加载 128 条消息的会话（RPC 就绪 p50） | **3.45 ms** | 26.00 ms | 125.69 ms |
| 加载 8,192 条消息的会话（2.28 MB JSONL，p50） | **11.90 ms** | 70.00 ms | 133.47 ms |
| 以 64 个 SSE 分块流式传输 64 KiB（settled p50） | **1.81 ms** | 2.22 ms | 21.78 ms |
| 读取 4 KiB 文件的工具往返（p50） | **0.91 ms**（工具本身 `0.054 ms`） | 1.38 ms | 21.85 ms |
| 全屏 TUI 恢复（8,192 条消息，p50） | **38.1 ms**（RSS `19.5 MiB`） | — | — |
| TUI 编辑器按键 → 同步帧（p50） | **0.050 ms** | — | — |

---

## 核心能力

- **原生全屏与滚动回溯 TUI**：带语法高亮的 Markdown 代码块、动态重排的 CJK 管道表格、内联 `/diff`、回合前文件系统检查点与 `/rewind`、自主验证循环（`/goal --verify`）、鼠标选中复制，以及 OSC 7501 空闲/工作中/受阻状态。
- **多 Provider 引擎与三层模型目录**：原生支持 OpenAI（Chat Completions 与 Responses，含 `prompt_cache_key` 与加密 reasoning 回放）、Anthropic Messages（自动 ephemeral prompt 缓存与签名 extended thinking）、Google Gemini（`streamGenerateContent?alt=sse`，含 `thoughtSignature` 回放），均走持久 HTTP keep-alive。支持图片输入（`--image`、`Ctrl+V`、对 PNG/JPEG/GIF/WebP 使用 `read`）、OAuth 登录（`zpi auth login`）与 `zpi models sync`。
- **内置工具、Context Mode、Code Mode 与默认操作系统沙箱**：并发只读工具批处理（`read`、`grep`、`find`、`ls`、`web_search`、`web_fetch`、`get_content`、`context_search`、`context_read`），`write`/`edit`/`bash`/`code_exec`/`todo`/`ask_user`/`subagent`，持久后台任务（`bg_run`、`bg_status`、`bg_logs`、`bg_kill`），纯 Zig、经 SSRF 加固的网络搜索（默认 Exa，另有 Brave、Tavily、SearXNG、DuckDuckGo），以及**默认 `workspace-write` 操作系统隔离**（macOS 上为 Seatbelt，Linux 上为 Landlock/`bwrap`；可用 `--sandbox off` 关闭，或用 `--security secure` 加强为严格的读/网络/环境隔离 + `[y/s/a/N]` 审批）。
- **Context Mode 与 Code Mode（[`docs/context-mode.md`](docs/context-mode.md)）**：纯 Zig、会话作用域的 BM25 离上下文索引会自动把臃肿的工具输出变成紧凑且保留信号的摘要（`ctx_N`），可通过 `context_search`/`context_read` 取回；`code_exec` 则在操作系统沙箱内运行 Python/JS/shell 脚本，并通过零 socket 的 `zpi.call(...)` 桥接访问只读工具、Context Mode 与已授权的 MCP 工具。实时 `/cost`（`/stats`）与底栏徽章跟踪 API 精确口径的 prompt 缓存命中率、节省金额与 Context Mode token 节省量。
- **不受信任的项目上下文保护**：`AGENTS.md` 与 `CLAUDE.md` 绝不会被默默信任——需通过 `/context trust [--save]` 或 `--enable-project-context` 显式开启（上限为单文件 64 KiB、总计 128 KiB，并以数据形式框定）。
- **并行 Git Worktree 子 Agent**：默认启用（`--subagent-isolation auto` 会自动把并行批次隔离到 git worktree 中；用 `--tools -subagent` 关闭）。最多同时运行 8 个子 Agent，带严格的工具子集限制（`readOnly`、`tools`）、自动压缩、统一 diff 捕获与聚合的 `/cost` 报告。
- **MCP、JSONL RPC v1.1、Zed ACP v1 与可选的 Pi 扩展宿主**：
  - 持久的 **stdio**、**Streamable HTTP** 与 **Legacy SSE** MCP 客户端（`zpi mcp list|add|login|remove`），外加内置的沙箱化 **Streamable HTTP + OAuth 2.1 MCP 服务器**（`zpi mcp serve --http`，已收录于 [Glama MCP Directory](https://glama.ai/mcp/servers/syuchua/zpi)，可用 [MCP Inspector](https://glama.ai/mcp/inspector) 测试：[![syuchua/zpi MCP server](https://glama.ai/mcp/servers/syuchua/zpi/badges/score.svg)](https://glama.ai/mcp/servers/syuchua/zpi)）。
  - 基于 schema 的 `--mode rpc`，附带零依赖 TypeScript（[`packages/zpi-rpc-sdk`](packages/zpi-rpc-sdk/)）与 Python（[`packages/zpi-rpc-sdk-py`](packages/zpi-rpc-sdk-py/)）SDK。
  - 原生 `--mode acp`（Agent Client Protocol v1），面向 **Zed** 等编辑器，支持模型选择、流式更新、权限提示与 slash 命令。
  - 实验性的可选 **pi TypeScript/Node 扩展宿主**（`--pi-sdk` + `-e`），由你已安装的 `@earendil-works/pi-coding-agent` SDK + `pi-ai` 校验器驱动，外加离线 **pi v3 会话导入**（`--import-pi-session`）。
- **原子自更新器**：`zpi update [--check] [--version vX.Y.Z] [--plugins] [--only-plugins]` 会校验 SHA-256 校验和、冒烟测试 `--version`，并原子切换 `~/.local/bin/zpi`。

---

## 官方 Zig 插件

Zpi 支持**原生可执行 worker 插件**（`zpi-plugin.json` 中的 `runtime: "executable"`），它们在 Zpi 沙箱内通过 NDJSON 运行，**完全不依赖 Node.js**（同时也支持 JS/TS Node worker）。

官方预构建的纯 Zig 插件位于 **[`syuchua/zpi-plugins`](https://github.com/syuchua/zpi-plugins)**（strip 后约 460 KB，按平台自动下载并做 SHA-256 校验）：

| 插件 | 大小（strip 后） | 功能 | 安装 |
| --- | ---: | --- | --- |
| **`zpi-lsp`** | 459–572 KB | 单线程 `poll()` JSON-RPC 2.0 LSP 桥（`zls`、`tsserver`、`pyright`、`ruff`、`gopls`、`rust-analyzer`、`clangd`）；5 个工具 + 编辑后自动诊断 | `zpi plugin install syuchua/zpi-plugins/plugins/lsp` |
| **`zpi-memory`** | 475–601 KB | 双作用域（`project` + `global`）原子 `0600` 存储，带英文 + CJK 双语 BM25 召回与静默的会话上下文注入 | `zpi plugin install syuchua/zpi-plugins/plugins/memory` |
| **`zpi-render`** | 457–567 KB | 懒加载的 `render_block` 渲染器，支持 2D Unicode LaTeX 数学公式（`$$...$$`、```` ```latex ````）、Mermaid 图（`flowchart`、`sequenceDiagram`、`stateDiagram`、`pie`）与 30 多种语言的语法卡片 | `zpi plugin install syuchua/zpi-plugins/plugins/render` |
| **`zpi-browser`** | 475–595 KB | 纯 Zig Chrome DevTools Protocol（CDP）worker（`open`、带 `[eN]` 引用的 `snapshot`、`act`、多模态 `screenshot`、`logs`、`eval`）——零 Node.js/Playwright | `zpi plugin install syuchua/zpi-plugins/plugins/browser` |
| **`zpi-web`** | 555–678 KB | 纯 Zig 独立浏览器工作区（`kind: "app"`，`zpi web`）：安全 Markdown、Thinking、实时工具审批、Plan/Compact/stats、图片粘贴、文件编辑器、Git diff 与 WASM 扩展导出 | `zpi plugin install syuchua/zpi-plugins/plugins/web` |

一条命令即可脚手架生成你自己的原生 Zig worker 插件：

```sh
zpi plugin init my-plugin --zig
zpi plugin update                 # 或：zpi update --plugins
```

<p align="center">
  <img alt="zpi-browser 演示 — 纯 Zig CDP 无头 Chrome worker 返回多模态截图" src="assets/browser.gif" width="800" /><br />
  <sub><code>zpi-browser</code>（纯 Zig CDP worker，零 Node.js/Playwright）：打开 URL → DOM 快照 → 多模态截图分析</sub>
</p>

### Pi TypeScript/Node 扩展与 SDK 兼容（可选开启）

虽然 Zpi 的核心与官方 Zig 插件**完全不需要 Node.js**，Zpi 也提供了一个可选开启的 Node 扩展宿主（`share/zpi/ts-host.mjs` + `pi-sdk.mjs`），可加载显式提供的 `@earendil-works/pi-coding-agent` SDK（已用 `1.5.2` / `1.6.0` 与匹配的 `pi-ai` TypeBox schema 校验验证）与显式指定的 pi TypeScript 扩展：

```sh
# 用你已安装的 pi SDK 运行一个未修改的 pi TypeScript 扩展
zpi --pi-sdk /path/to/@earendil-works/pi-coding-agent \
    -e /path/to/extension.ts \
    -p "Use my extension tool"

# 把受支持的 pi v3 JSONL 会话导入 Zpi
zpi --import-pi-session /path/to/pi-session.jsonl --session ./imported.jsonl
```

支持的扩展钩子包括 `input`（transform/handle）、`tool_call`（block/mutate）、`tool_result`（transform）、`session_start` / `session_shutdown`，以及 print 模式上下文中经 TypeBox 校验的自定义扩展工具。扩展作为显式的受信任用户代码在操作系统沙箱外运行；pi TUI widget、命令、provider 注册表与自动发现均未实现——确切契约见 [`docs/spec/typescript-extension-host.md`](docs/spec/typescript-extension-host.md)。

---

<details>
<summary><strong>交互命令、快捷键与子 Agent 示例</strong></summary>

### Slash 命令
`/help`、`/hotkeys`、`/changelog`、`/model`、`/login`、`/logout`、`/auth`、`/security`（交互式策略与沙箱菜单）、`/full-access`（经确认的无限制模式）、`/sandbox [status|off|on|mode|allow|remove]`、`/settings`、`/thinking`（等级菜单或显式等级）、`/theme`（配色与保存菜单，或 `/theme [amber|default|nord|catppuccin] [--save]`）、`/cost`、`/context`（概览与模式菜单，或 `/context [trust [--save]]`）、`/plan`（操作菜单或 `/plan [on|off|toggle|status]`）、`/todo`、`/diff [--staged|--stat]`、`/export [path.md]`、`/history [N|full|compact]`、`/rewind [list|last|<N>] [--branch]`、`/resume`、`/rename <title>`、`/new`、`/tree`、`/compact`、`/goal [--max-iterations N] [--verify "<cmd>"] <objective>`、`/copy`、`/session`、`/jobs [list|run|logs|kill|clear]`、`/plugins`、`/mcp [ping]`、`/search`、`/exit`。

### 快捷键
- `Shift+Tab` — 循环切换 thinking 等级
- `Ctrl+O` — 切换工具输出的紧凑/展开显示
- `Ctrl+L` — 强制清屏并重绘终端
- `Ctrl+B` — 把正在前台运行的 `bash` 命令 detach 到后台（输入框为空时）
- `Ctrl+S` — steer（引导）正在进行的回合
- `Ctrl+F` — 搜索保留的 transcript 行（`Ctrl+P` / `Ctrl+N` 循环匹配项或在用户 prompt 间跳转）
- `Ctrl+V` — 粘贴剪贴板图片（`pbcopy`/`wl-paste`/`xclip`）
- `Ctrl+X` — 把上一条 assistant 回复复制为原始 Markdown
- `@git:diff`、`@git:staged`、`@path` — 内联 git 与基于 `fd` 的模糊文件上下文展开

在全屏模式下，在 transcript 上拖动即可在松开时复制。把指针停在顶部或底部边缘可滚动浏览保留的历史。选中完整的 Markdown 行会还原源码，包括围栏与管道表格。选中一行的一部分则保留所选文本，并尽可能为完整的内联 span 还原定界符。

OpenAI Chat Completions 流失败时，运行 `ZPI_TRACE_PROVIDER=1 zpi`。该 trace 会把错误名、SSE 事件编号、处理阶段、解析器错误（如有）与累计 payload 字节数写入 stderr。它会省略请求与响应的 body 和 header。

在全屏模式下，输入 `/` 会打开可搜索的命令抽屉。按 Enter 接受部分命令建议，再按一次 Enter 运行它。`/security`、`/sandbox`、`/thinking`、`/plan`、`/context` 与 `/theme` 会打开可搜索的设置菜单并高亮当前值。Full Access 与移除沙箱需要确认。简短的状态输出会自动清除，而命令错误会保持可见。`/help` 与 `/hotkeys` 对话框支持方向键滚动与 Page Up/Page Down 翻页。

### 并行子 Agent 调用示例
```json
{
  "tasks": [
    { "name": "review", "task": "Review src/core/agent.zig cancellation handling", "readOnly": true, "thinkingLevel": "low" },
    { "name": "tests", "task": "Add unit tests for worktree diff capture", "isolation": "worktree", "maxTurns": 12 }
  ],
  "timeoutSeconds": 120
}
```

</details>

---

## 一览：Zpi 与 pi 对比

| | Zpi | pi |
| --- | --- | --- |
| 运行时 | 独立 Zig 可执行文件（完整版 `2.18–3.24 MB`，Linux `-Dtui=none` 无头版 `1.73–2.14 MB`）；核心与 Zig 插件零 Node 依赖 | Node.js 22.19+ |
| 交互 UI | 全屏与原生滚动回溯 Zig TUI、流式传输、搜索、`/rewind`、`/goal`、OSC 7501 | 功能完整的交互式 TUI，扩展 UI 更丰富 |
| 内置 Web 与任务 | 纯 Zig `web_search`、`web_fetch`、`get_content`（SSRF 加固）、`bg_run` / `bg_*` | 通过工具/扩展生态提供 |
| 插件与扩展 | 原生 Zig/C 可执行 worker（`lsp`、`memory`、`render`、`browser`）、JS/TS worker、可选开启的 pi TS 扩展宿主 | 丰富的 TypeScript 扩展与包生态 |
| 会话 | Zpi JSONL 格式 + 受支持 pi v3 会话的离线导入 | pi 会话格式与更丰富的会话工具 |

### 当前状态与已知差距

原生 CI 覆盖 macOS x64/arm64 与 Linux x64/arm64，包含 Zig 测试、离线集成套件与启动/恢复回归守卫。Windows x64 预览版有原生 platform/core 测试任务与 C/Zig DLL fixture。操作系统沙箱在受支持的 macOS/Linux 主机上可用。Windows 无隔离运行并显示警告，手动终端检查与干净 profile 的安装/更新检查仍待完成。功能差距与验证范围在[兼容性矩阵](docs/spec/compatibility-matrix.md)中跟踪。

---

## 文档

- **官网**：[zpiagent.com](https://zpiagent.com)
- **社区**：[LINUX DO](https://linux.do) — 在 LINUX DO 社区分享与讨论
- **指南与运维**：[安装、升级与移除](docs/install.md) · [配置（`settings.json`）](docs/settings.md) · [安全说明](docs/security.md) · [能力与审计契约](docs/spec/security-capabilities.md) · [执行边界](docs/spec/security-boundaries.md)
- **规范与基准**：[兼容性矩阵](docs/spec/compatibility-matrix.md) · [性能基线](docs/spec/performance-baseline.md) · [平台验证](docs/spec/platform-verification.md) · [Windows 与 Web 路线图](docs/spec/windows-and-web.md) · [Zpi Web 与 RPC 桥](docs/zpi-web.md) · [实现规范](docs/spec/implementation-spec.md) · [Zig 代码风格与贡献指南](docs/spec/coding-style-and-contributing.md)
- **插件与协议**：[Zpi 插件契约](docs/spec/zpi-plugin-contract.md) · [Manifest schema](docs/spec/zpi-plugin-manifest.schema.json) · [Worker 协议](docs/spec/zpi-plugin-protocol.md) · [JSONL RPC v1](docs/spec/zpi-rpc-v1.md) · [原生 C/Zig ABI](docs/spec/native-plugin-abi.md) · [TypeScript 扩展宿主](docs/spec/typescript-extension-host.md)
- **近期版本**：[v0.6.4](docs/releases/v0.6.4.md) · [v0.6.3](docs/releases/v0.6.3.md) · [v0.6.2](docs/releases/v0.6.2.md) · [v0.6.1](docs/releases/v0.6.1.md) · [v0.6.0](docs/releases/v0.6.0.md) · [v0.5.9](docs/releases/v0.5.9.md) · [v0.5.8](docs/releases/v0.5.8.md) · [v0.5.7](docs/releases/v0.5.7.md) · [v0.5.6](docs/releases/v0.5.6.md) · [v0.5.5](docs/releases/v0.5.5.md) · [v0.5.4](docs/releases/v0.5.4.md) · [v0.5.3](docs/releases/v0.5.3.md) · [v0.5.2](docs/releases/v0.5.2.md) · [v0.5.1](docs/releases/v0.5.1.md) · [v0.5.0](docs/releases/v0.5.0.md) · [v0.4.4](docs/releases/v0.4.4.md) · [v0.4.3](docs/releases/v0.4.3.md) · [v0.4.2](docs/releases/v0.4.2.md) · [v0.4.1](docs/releases/v0.4.1.md) · [v0.4.0](docs/releases/v0.4.0.md) · [v0.3.7](docs/releases/v0.3.7.md) · [v0.3.6](docs/releases/v0.3.6.md) · [v0.3.5](docs/releases/v0.3.5.md) · [v0.3.4](docs/releases/v0.3.4.md) · [v0.3.3](docs/releases/v0.3.3.md) · [v0.3.2](docs/releases/v0.3.2.md) · [v0.3.1](docs/releases/v0.3.1.md) · [v0.3.0](docs/releases/v0.3.0.md) · [全部版本](https://github.com/syuchua/zpi/releases)

## 开发检查

```sh
zig fmt --check build.zig build.zig.zon src
zig build test -Ddebug
zig build wasm && node tests/unit/test-wasm-core.mjs
zig build install native-fixtures
python3 tests/e2e/run-all.py --zpi ./zig-out/bin/zpi
```

把 `ZPI_PI_SDK` 设为已安装的 pi SDK 可纳入依赖 SDK 的 Zig 测试，并通过 `--pi-sdk` 把同一目录传给集成运行器。没有 SDK 时，相关的扩展检查会被跳过。
