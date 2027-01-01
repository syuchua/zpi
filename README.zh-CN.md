<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/zpi-banner-dark.svg" />
  <source media="(prefers-color-scheme: light)" srcset="assets/zpi-banner-light.svg" />
  <img alt="Zpi — 原生 Zig 终端编码 Agent" src="assets/zpi-banner-dark.svg" width="520" />
</picture>

<p>
  <strong>原生 Zig 终端编码 Agent —— 毫秒启动、极低内存、默认操作系统沙箱。</strong><br />
  macOS 2.45 MB · Linux 无头版 1.73 MB · 2.98 ms 启动 · 32 会话仅 87.2 MiB · 零 Node.js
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
  <a href="#基准测试">基准测试</a> ·
  <a href="#快速开始">快速开始</a> ·
  <a href="#官方-zig-插件">官方插件</a> ·
  <a href="docs/github-action.md">GitHub Action</a> ·
  <a href="#文档">文档</a> ·
  <a href="README.md">English</a> ·
  <strong>简体中文</strong>
</p>

<p>
  <a href="https://media.zpiagent.com/zpi-zh-16x9.mp4">
    <img alt="Zpi 动态预览 — 32 会话内存横评（87.2 MiB）、20.35 ms 恢复 8,192 条消息与 Context Mode −79.1%；点击观看完整 50 秒高清宣传片" src="assets/promo-zh.gif" width="840" />
  </a><br />
  <sub>首屏自动循环预览 —— 点击观看完整 50 秒高清有声版（<a href="https://media.zpiagent.com/zpi-zh-16x9.mp4">中文版 MP4</a> · <a href="https://media.zpiagent.com/zpi-en-16x9.mp4">English MP4</a>）· 或零安装体验 <a href="https://zpiagent.com/playground/">399.7 KiB WASM Playground</a></sub>
</p>

</div>

---

**Zpi** 是用 **Zig 0.17.0** 编写的独立原生编码 Agent —— 自由接入 OpenAI、Anthropic、Gemini、Codex、Copilot、OpenRouter 或任意自定义中转，内置默认操作系统沙箱、纯 Zig BM25 Context Mode、并行 Git Worktree 子 Agent、零 Node 原生插件与官方 GitHub Action。

```sh
curl -fsSL https://zpiagent.com/install.sh | sh
```

---

## 基准测试

**内存比 Claude Code 省 60×**（比 Codex 省 `11×`）、**1.08 ms 输入回显 P95**、**2.98 ms 冷启动**、**8,192 条消息恢复快 12–80×**、Context Mode **请求体字节减少 79.1%**。

同一主机 **Apple M4（`macOS arm64`）** 实测对比 **Zpi 0.6.4**（`+ 3c2061a`）与 Codex、pi、OpenCode、Claude Code（32 并发会话 × 512 条合成消息，不含模型推理）：

| Agent | 32 会话内存 | 空闲 CPU | 输入回显 P95 | `--version` | 恢复 8,192 条消息 |
| --- | ---: | ---: | ---: | ---: | ---: |
| **Zpi 0.6.4**（`Zig 0.17.0`） | **87.2 MiB** | 0.086% | **1.08 ms** | **2.98 ms** | **20.35 ms** |
| **Codex 0.179.0** | 994.8 MiB（`11×`） | 0.586% | 25.67 ms（`24×`） | 34.41 ms（`11.5×`） | 1,621.81 ms（`80×`） |
| **pi 1.10.0** | 3,091.2 MiB（`35×`） | 0.040% | 9.62 ms（`9×`） | 107.81 ms（`36×`） | 267.15 ms（`13×`） |
| **OpenCode 2.5.1** | 4,602.3 MiB（`53×`） | 28.933% | 14.39 ms（`13×`） | 37.00 ms（`12×`） | 314.51 ms（`15×`） |
| **Claude Code 2.1.337** | 5,245.1 MiB（`60×`） | 9.234% | 14.11 ms（`13×`） | 12.55 ms（`4.2×`） | 249.20 ms（`12×`） |

<sub>独立 strip 二进制体积（`v0.6.4`）：macOS arm64 **2.45 MB**（压缩包 `1.30 MB`）、Linux x64/arm64 **2.75 / 2.18 MB**、Linux 无头版 **2.14 / 1.73 MB**（`-Dtui=none`）、Windows x64 预览版 **3.24 MB**、`zpi-core.wasm` **399.7 KiB**（0 导入）。Context Mode 800 行日志回放实测**总请求正文字节 −79.1%**（`139.3 kB → 29.1 kB`，含检索回合；仅指字节数，不等同于固定费用比例）。完整方法、RPC/TUI 延迟表与交互图表见 [zpiagent.com/benchmarks](https://zpiagent.com/benchmarks/) · [docs/spec/performance-baseline.md](docs/spec/performance-baseline.md)。</sub>

---

## 快速开始

支持 **macOS（`arm64` / `x64`）**、**Linux（`x64` / `arm64`，`glibc` 与 `musl`）** 与 **Windows x64（预览版）**。

```sh
# macOS & Linux（SHA-256 校验，原子符号链接）
curl -fsSL https://zpiagent.com/install.sh | sh

# Linux 无头版（arm64 1.73 MB / x64 2.14 MB，无 TUI —— 服务器 / CI / 容器）
curl -fsSL https://zpiagent.com/install.sh | ZPI_HEADLESS=1 sh

# Homebrew / Docker
brew install syuchua/tap/zpi
docker run --rm -it -e ANTHROPIC_API_KEY -v "$PWD:/workspace" ghcr.io/syuchua/zpi:latest

# Windows x64 预览版（PowerShell；目前无操作系统沙箱隔离）
irm https://zpiagent.com/install.ps1 | iex
```

在任意仓库运行 `zpi` 即可进入首次配置向导（支持 OpenAI、Anthropic、Gemini、Codex、Copilot、OpenRouter 或自定义中转，自动探测 `/models` 并用 `models.dev` 补全元数据）：

```sh
zpi init                      # 交互式一步配置（或首次直接运行 `zpi`）
zpi doctor                    # 验证凭据、操作系统沙箱后端与工具
zpi -p "Explain this repo"    # 一次性 prompt，或直接运行 `zpi` 打开全屏 TUI
zpi update                    # 原子自更新（加 --plugins 同步更新插件）
```

<sub>Nightly/PR 预览版、自定义中转、`ZPI_MODELS_JSON` 与 `pi` 配置迁移详见 [docs/install.md](docs/install.md) 和 [docs/settings.md](docs/settings.md)。</sub>

### GitHub Action（`zpi-action`）

基于 **1.73 MB Linux 无头二进制** 在 CI 中运行，强制 SHA-256 校验、`--permission-mode deny` 边界拒止，以及 `--max-cost` / `--timeout` 硬预算熔断（[文档](docs/github-action.md) · [模板](examples/github-actions/)）：

```yaml
- uses: syuchua/zpi@v0.6.6
  with:
    prompt: "Review this PR diff for correctness and security regressions."
    provider: anthropic
    model: claude-sonnet-4-6
    permission-mode: deny
    max-cost: "0.50"
    timeout: "180"
  env:
    ANTHROPIC_API_KEY: ${{ secrets.ANTHROPIC_API_KEY }}
```

### 从源码构建

需要 **Zig 0.17.0**（`rg` / `fd` 可选）：

```sh
zig build                                  # ReleaseSafe -> ./zig-out/bin/zpi
zig build -Doptimize=ReleaseSmall -Dstrip  # 精简发布二进制
zig build -Dtui=none                       # 无头二进制（-p / json / rpc / acp）
```

---

## 核心能力

- **默认操作系统沙箱与安全边界**：开箱启用 `workspace-write` 隔离（macOS Seatbelt / Linux Landlock & `bwrap`）、`--security secure` 严格隔离、覆盖 CLI/ACP/RPC/子 Agent 的 `--permission-mode interactive|once-only|deny` 边界拒止、按端点绑定的凭据保护，以及 `AGENTS.md`/`CLAUDE.md` 显式信任机制（`/context trust`）。
- **Context Mode 2.0 与 Code Mode（[文档](docs/context-mode.md)）**：纯 Zig BM25 + 结构化离上下文索引将大段工具输出压缩为可按需检索的摘要（`context_search`/`context_read`）；`code_exec` 在沙箱内执行脚本并通过零 socket `zpi.call(...)` 桥接调用工具；`/cost` 展示 API 精确口径的缓存命中率与节省量。
- **原生 Zig TUI**：全屏与滚动回溯双模式、语法高亮 Markdown、CJK 管道表格、内联 `/diff`、持久化 `/rewind --branch` 检查点、自主验证循环（`/goal --verify`）、可搜索 `/` 抽屉、鼠标拖选复制与 OSC 7501 状态上报。
- **多 Provider 引擎与提示词/技能治理**：原生 OpenAI（Completions & Responses）、Anthropic Messages（自动 ephemeral prompt 缓存）与 Gemini（`thoughtSignature`）持久连接；`models.dev` 目录补全、`/models` 自动探测、多级模型路由与回退、`~/.zpi/agent/SYSTEM.md` & `APPEND_SYSTEM.md`，以及 `SKILL.md` 分层披露（`skill_search`）。
- **CI 预算熔断与并行子 Agent**：全局 `--max-cost <usd>` 与抢占式 `--timeout <sec>` 覆盖主回合与子 Agent；最多 8 个并行 Git Worktree 子 Agent（`--subagent-isolation auto`）、持久后台任务（`bg_*`）与纯 Zig SSRF 加固搜索（默认 Exa，另支持 Brave、Tavily、SearXNG、DuckDuckGo 与可选 Keenable）。
- **MCP、RPC、Zed ACP v1 与 399.7 KiB WASM**：持久 stdio/HTTP/SSE MCP 客户端 + 沙箱化 OAuth 2.1 MCP 服务端（[![syuchua/zpi MCP server](https://glama.ai/mcp/servers/syuchua/zpi/badges/score.svg)](https://glama.ai/mcp/servers/syuchua/zpi)）、带零依赖 [TS](packages/zpi-rpc-sdk/) / [Python](packages/zpi-rpc-sdk-py/) SDK 的 JSONL RPC、原生 Zed ACP v1（[Zig SDK](packages/zpi-acp-sdk/README.md)）、在线 [WASM Playground](https://zpiagent.com/playground/)，以及可选的 [pi TS 扩展宿主与 v3 会话导入](docs/spec/typescript-extension-host.md)。

<p align="center">
  <img alt="Zpi v0.6.6 终端实录 — 秒开 8,192 条长会话、沙箱内编辑与测试，以及左右分栏 TrueColor /diff 审查" src="assets/hero.gif" width="840" /><br />
  <sub>秒开 8,192 条消息长会话（<code>1.8M</code> JSONL）· 操作系统沙箱内 <code>edit</code> 与单测 · 左右分栏 TrueColor 内联 <code>/diff</code> 审查（<code>Ctrl+O</code> 展开）</sub>
</p>

---

## 官方 Zig 插件

官方预构建的**零 Node** 纯 Zig 插件位于 **[`syuchua/zpi-plugins`](https://github.com/syuchua/zpi-plugins)**（strip 后约 460 KB，按平台自动校验 SHA-256；一条命令脚手架：`zpi plugin init my-plugin --zig`）：

| 插件 | 大小 | 功能 | 安装 |
| --- | ---: | --- | --- |
| **`zpi-lsp`** | 459–572 KB | JSON-RPC 2.0 LSP 桥（`zls`、`tsserver`、`pyright`、`ruff`、`gopls`、`rust-analyzer`、`clangd`）+ 编辑后自动诊断 | `zpi plugin install syuchua/zpi-plugins/plugins/lsp` |
| **`zpi-memory`** | 475–601 KB | 双作用域（`project` + `global`）`0600` 存储，支持中英双语 BM25 召回 | `zpi plugin install syuchua/zpi-plugins/plugins/memory` |
| **`zpi-render`** | 457–567 KB | 2D Unicode LaTeX 数学公式、Mermaid 图表与 30+ 语言语法卡片 | `zpi plugin install syuchua/zpi-plugins/plugins/render` |
| **`zpi-browser`** | 475–595 KB | 纯 Zig Chrome DevTools Protocol（CDP）worker（`open`、`snapshot`、`act`、多模态 `screenshot`） | `zpi plugin install syuchua/zpi-plugins/plugins/browser` |
| **`zpi-web`** | 555–678 KB | 纯 Zig 本地浏览器工作区（`zpi web`）：Markdown、实时审批、Git diff、文件编辑与 WASM 扩展导出 | `zpi plugin install syuchua/zpi-plugins/plugins/web` |

---

## 文档

> Zpi 的灵感来自 [pi](https://github.com/earendil-works/pi) 与 [pi-rust](https://github.com/bigfish1913/pi-rust)，属于独立原生实现——功能对等与 Windows 预览版限制见[兼容性矩阵](docs/spec/compatibility-matrix.md)与[平台验证](docs/spec/platform-verification.md)。

- **使用指南**：[安装与升级](docs/install.md) · [配置与模型](docs/settings.md) · [GitHub Action（`zpi-action`）](docs/github-action.md) · [Context 与 Code Mode](docs/context-mode.md) · [Zpi Web](docs/zpi-web.md) · [安全说明](docs/security.md)
- **架构与规范**：[路线图](docs/roadmap.md) · [性能基线](docs/spec/performance-baseline.md) · [执行边界](docs/spec/security-boundaries.md) · [插件契约](docs/spec/zpi-plugin-contract.md) · [JSONL RPC v1](docs/spec/zpi-rpc-v1.md) · [Zig ACP SDK](packages/zpi-acp-sdk/README.md) · [TS 扩展宿主](docs/spec/typescript-extension-host.md)
- **发布与社区**：[v0.6.6](docs/releases/v0.6.6.md) · [v0.6.5](docs/releases/v0.6.5.md) · [v0.6.4](docs/releases/v0.6.4.md) · [全部版本](https://github.com/syuchua/zpi/releases) · [LINUX DO](https://linux.do) · [参与贡献](CONTRIBUTING.md) · [安全报告](SECURITY.md)

## 开发检查

```sh
zig fmt --check build.zig build.zig.zon src
zig build test -Ddebug
zig build wasm && node tests/unit/test-wasm-core.mjs
zig build install native-fixtures
python3 tests/e2e/run-all.py --zpi ./zig-out/bin/zpi
```
