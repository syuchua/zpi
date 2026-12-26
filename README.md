<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/zpi-banner-dark.svg" />
  <source media="(prefers-color-scheme: light)" srcset="assets/zpi-banner-light.svg" />
  <img alt="Zpi — Native Zig Terminal Coding Agent" src="assets/zpi-banner-dark.svg" width="520" />
</picture>

<p>
  <strong>An experimental terminal coding agent written in Zig 0.17.0.</strong><br />
  2.18–3.24 MB standalone binary (1.73 MB Linux headless) · 2.98 ms startup · 87.2 MiB for 32 sessions · OS-sandboxed · Zero-Node official plugins
</p>

<p>
  <a href="https://zpiagent.com"><img src="https://img.shields.io/badge/Website-zpiagent.com-F7A41D?style=flat-square&logoColor=09090B" alt="Website" /></a>
  <a href="https://github.com/syuchua/zpi/releases/latest"><img src="https://img.shields.io/github/v/release/syuchua/zpi?style=flat-square&color=10B981" alt="Latest Release" /></a>
  <a href="https://github.com/syuchua/zpi/actions/workflows/ci.yml"><img src="https://img.shields.io/github/actions/workflow/status/syuchua/zpi/ci.yml?style=flat-square&label=CI" alt="CI" /></a>
  <a href="https://github.com/syuchua/zpi-plugins"><img src="https://img.shields.io/badge/Plugins-syuchua%2Fzpi--plugins-18181B?style=flat-square" alt="Official Plugins" /></a>
  <img src="https://img.shields.io/badge/Zig-0.17.0-F7A41D?style=flat-square&logo=zig&logoColor=white" alt="Zig 0.17.0" />
</p>

<p>
  <a href="https://zpiagent.com">Website</a> ·
  <a href="https://zpiagent.com/playground/">WASM Playground</a> ·
  <a href="#quick-start">Quick Start</a> ·
  <a href="#benchmarks">Benchmarks</a> ·
  <a href="#official-zig-plugins">Official Plugins</a> ·
  <a href="#documentation">Docs</a> ·
  <strong>English</strong> ·
  <a href="README.zh-CN.md">简体中文</a>
</p>

<p>
  <img alt="Zpi v0.5.5 terminal coding agent demo — OS sandbox, inline diff, floating settings drawer, BM25 Context Mode, and /cost cache analytics" src="assets/hero.gif" width="840" /><br />
  <sub><code>zpi doctor</code> · fullscreen TUI · auto-expanded inline diff · floating settings drawer · pure-Zig BM25 Context Mode (<code>ctx -631</code>) · live <code>/cost</code> cache analytics</sub>
</p>

</div>

---

**Zpi** takes inspiration from [pi](https://github.com/earendil-works/pi) and [pi-rust](https://github.com/bigfish1913/pi-rust), focusing on instant native startup, minimal memory footprint, a Zig-native interactive terminal, OS-level sandboxing, and pure-Zig executable worker plugins. Zpi is an independent implementation, not a drop-in replacement for pi — see the [compatibility matrix](docs/spec/compatibility-matrix.md) for feature-level parity.

## Quick Start

### Install a Prebuilt Release

Supports **macOS (`arm64` / `x64`)**, **Linux (`x64` / `arm64`, both `glibc` and `musl`)**, and a **Windows x64 preview**.

```sh
# Shell installer (auto-detects OS/Arch/libc, SHA-256 verified, atomic symlink)
curl -fsSL https://zpiagent.com/install.sh | bash

# Smaller no-TUI headless build on Linux (servers / CI / containers)
curl -fsSL https://zpiagent.com/install.sh | ZPI_HEADLESS=1 bash

# Homebrew (macOS & Linux)
brew install syuchua/tap/zpi

# Container image (multi-arch linux/amd64 & linux/arm64 on GHCR)
docker run --rm -it -e ANTHROPIC_API_KEY -v "$PWD:/workspace" ghcr.io/syuchua/zpi:latest
```

> The shell installer is POSIX `sh`-compatible (`| sh` also works). Pass `--headless` (or `ZPI_HEADLESS=1`) on Linux for the no-TUI build, and `--without-search-tools` or `--with-search-tools` to control optional `rg` / `fd` installation. Upgrade Zpi anytime with `zpi update` (add `--plugins` to also update managed plugins, or `--only-plugins` for plugins only).

On Windows x64, install from PowerShell and use PowerShell 7 or Git Bash for agent shell commands.

```powershell
irm https://zpiagent.com/install.ps1 | iex
zpi doctor
zpi --shell pwsh
```

Windows runs without OS sandbox confinement and displays a warning. Required sandbox configurations fail closed. See the [installation guide](docs/install.md#install-on-windows-x64-preview) and [Windows support limits](docs/spec/windows-and-web.md).

### First Five Minutes

Run `zpi` directly in a terminal — if no credentials are configured yet, the **interactive first-run wizard** walks you through choosing a provider (OpenAI, Anthropic, Gemini, Codex, Copilot, OpenRouter), logging in via API key (`0600`) or OAuth, setting a default model, and checking OS sandbox status. Re-run the wizard anytime with `zpi init`.

```sh
# 1. Interactive one-step setup (or simply run `zpi` on first launch)
zpi init
# Non-interactive alternative:
#   zpi auth login anthropic               # or: zpi auth set openai --api-key-env OPENAI_API_KEY
#   zpi models set-default anthropic/claude-sonnet-4-6

# 2. Optional: install official pure-Zig plugins (zero Node.js required)
zpi plugin install syuchua/zpi-plugins/plugins/lsp
zpi plugin install syuchua/zpi-plugins/plugins/memory

# 3. Verify credentials, OS sandbox backend, and tools (add --strict for non-zero exit on warnings)
zpi doctor

# 4. Run a one-shot prompt or open the interactive TUI
zpi -p "Explain this project"
zpi
```

#### Custom Endpoints / API Relays (Skip First-Run Wizard)

If you use a custom OpenAI/Anthropic/Gemini-compatible relay or already have a `pi` config, you can skip `zpi init` completely by copying `~/.pi/agent/models.json` into `~/.zpi/agent/models.json` (or setting `PI_CODING_AGENT_DIR=~/.pi/agent`) and creating a minimal `~/.zpi/agent/settings.json`:

```sh
mkdir -p ~/.zpi/agent
cp ~/.pi/agent/models.json ~/.zpi/agent/models.json   # reuse existing pi relay/provider definitions
cat <<'EOF' > ~/.zpi/agent/settings.json
{
  "defaultProvider": "your-relay-provider",
  "defaultModel": "your-model-id"
}
EOF
zpi   # launches straight into the TUI without the first-run wizard
```

See [docs/settings.md](docs/settings.md) for full `settings.json` and `models.json` options.

### Build from Source

Requires **Zig 0.17.0** on macOS, Linux, or Windows x64 (`rg` and `fd`/`fdfind` are optional for `grep`/`find`).

```sh
zig build                      # ReleaseSafe binary -> ./zig-out/bin/zpi (recommended for local debugging)
zig build -Doptimize=ReleaseSmall -Dstrip  # Compact release binary (default for GitHub Releases)
zig build -Doptimize=Debug     # Debug build
zig build -Dtui=none           # Headless binary for -p, --mode json, --mode rpc, --mode acp
```

### Optional browser UI (`zpi-web` plugin) &amp; Live WASM Playground

- **Live in your browser (zero install)**: Try the 399.7 KiB (0 host imports) freestanding Zig WASM kernel at **[zpiagent.com/playground](https://zpiagent.com/playground/)** — includes 1-click BM25 Context Mode, live DOM agent, state snapshot/compaction, Anthropic wire/cache demos, and BYOK mode.
- **Local workspace (`zpi-web`)**: [Zpi Web](docs/zpi-web.md) is an optional **pure-Zig app plugin** (`~555 KB`, zero Node.js required) with safe Markdown rendering, collapsible Thinking blocks, live tool cards &amp; native approvals, Plan Mode / Compact / token telemetry, image attachments, session history, scoped file editing, Git diffs, and a standalone WASM Chromium extension exporter:

```sh
zpi plugin install syuchua/zpi-plugins/plugins/web
zpi web --workspace /path/to/project --open    # add --edit for manual file saves
```

---

## Benchmarks

### Multi-Agent Benchmark (Same Host, Apple M4 / macOS arm64)

Measured on Apple M4 (`macOS arm64`) comparing **Zpi 0.6.4** against Codex, pi, OpenCode, and Claude Code across 32 concurrent sessions (512 synthetic messages each, median of 31 samples, shared backend servers included, no model inference), typing echo latency (96 inputs), idle CPU (3 × 10 s, 100% = 1 core), `--version` launch, and 8,192-message resume (3 warmups, median of 15 samples):

| Agent | 32 Sessions RAM | Idle CPU | Echo P95 | `--version` | Resume 8,192 Msgs |
| --- | ---: | ---: | ---: | ---: | ---: |
| **Zpi 0.6.4** (`Zig 0.17.0`) | **87.2 MiB** | 0.086% | **1.08 ms** | **2.98 ms** | **20.35 ms** |
| **Codex 0.179.0** | 994.8 MiB | 0.586% | 25.67 ms | 34.41 ms | 1,621.81 ms |
| **pi 1.10.0** | 3,091.2 MiB | 0.040% | 9.62 ms | 107.81 ms | 267.15 ms |
| **OpenCode 2.5.1** | 4,602.3 MiB | 28.933% | 14.39 ms | 37.00 ms | 314.51 ms |
| **Claude Code 2.1.337** | 5,245.1 MiB | 9.234% | 14.11 ms | 12.55 ms | 249.20 ms |

<sub>`v0.6.4` `ReleaseSmall` stripped standalone binaries: **2.45 MB** (macOS arm64, `1.30 MB` `.tar.gz`), **2.75 MB** (Linux x64 gnu/musl), **2.18 MB** (Linux arm64 gnu/musl), **2.14 MB / 1.73 MB** (Linux x64 / arm64 `-Dtui=none` headless), **3.24 MB** (Windows x64 preview), and **399.7 KiB** (`zpi-core.wasm`). Context Mode local 800-line log replay measured **−79.1% total request bytes** (`139.3 kB` OFF → `29.1 kB` AUTO, including retrieval). Full tables on [zpiagent.com/benchmarks](https://zpiagent.com/benchmarks/).</sub>

### Deep Session Restore, Streaming & Native TUI

Same-host loopback RPC and 80×24 PTY measurements from [docs/spec/performance-baseline.md](docs/spec/performance-baseline.md):

| Workload | Zpi | rpi | pi |
| --- | ---: | ---: | ---: |
| Load 128-message session (RPC ready p50) | **3.45 ms** | 26.00 ms | 125.69 ms |
| Load 8,192-message session (2.28 MB JSONL, p50) | **11.90 ms** | 70.00 ms | 133.47 ms |
| Stream 64 KiB in 64 SSE chunks (settled p50) | **1.81 ms** | 2.22 ms | 21.78 ms |
| Read 4 KiB file tool round-trip (p50) | **0.91 ms** (`0.054 ms` tool) | 1.38 ms | 21.85 ms |
| Fullscreen TUI restore (8,192 messages, p50) | **38.1 ms** (`19.5 MiB` RSS) | — | — |
| TUI editor keypress → synchronized frame (p50) | **0.050 ms** | — | — |

---

## Core Capabilities

- **Native Fullscreen & Scrollback TUI**: Syntax-highlighted Markdown code blocks, dynamically reflowing CJK pipe tables, inline `/diff`, pre-turn filesystem checkpoints with `/rewind`, autonomous verification loops (`/goal --verify`), mouse selection copy, and OSC 7501 idle/working/blocked status.
- **Multi-Provider Engine & 3-Layer Model Catalog**: Native OpenAI (Chat Completions & Responses with `prompt_cache_key` and encrypted reasoning replay), Anthropic Messages (automatic ephemeral prompt caching & signed extended thinking), and Google Gemini (`streamGenerateContent?alt=sse` with `thoughtSignature` replay) over persistent HTTP keep-alive. Supports image input (`--image`, `Ctrl+V`, `read` on PNG/JPEG/GIF/WebP), OAuth logins (`zpi auth login`), and `zpi models sync`.
- **Built-in Tools, Context Mode, Code Mode & Default OS Sandboxing**: Concurrent read-only tool batching (`read`, `grep`, `find`, `ls`, `web_search`, `web_fetch`, `get_content`, `context_search`, `context_read`), `write`/`edit`/`bash`/`code_exec`/`todo`/`ask_user`/`subagent`, persistent background jobs (`bg_run`, `bg_status`, `bg_logs`, `bg_kill`), pure-Zig SSRF-hardened web search (Exa default, Brave, Tavily, SearXNG, DuckDuckGo), and **default `workspace-write` OS confinement** (Seatbelt on macOS, Landlock/`bwrap` on Linux; opt out with `--sandbox off`, or harden with `--security secure` for strict read/network/env confinement + `[y/s/a/N]` approvals).
- **Context Mode & Code Mode ([`docs/context-mode.md`](docs/context-mode.md))**: Pure-Zig session-scoped BM25 off-context indexing automatically turns bulky tool outputs into compact signal-preserving digests (`ctx_N`) retrievable via `context_search`/`context_read`, while `code_exec` runs Python/JS/shell scripts inside the OS sandbox with a zero-socket `zpi.call(...)` bridge to read-only, Context Mode, and authorized MCP tools. Live `/cost` (`/stats`) and footer badges track API-accurate prompt cache hit rate, dollar savings, and Context Mode token savings.
- **Untrusted Project Context Protection**: `AGENTS.md` and `CLAUDE.md` are never silently trusted — opt in live via `/context trust [--save]` or `--enable-project-context` (bounded to 64 KiB/file, 128 KiB total, framed as data).
- **Parallel Git-Worktree Subagents**: Enabled by default (`--subagent-isolation auto` isolates parallel batches in git worktrees automatically; disable with `--tools -subagent`). Runs up to 8 concurrent child agents with strict tool subsetting (`readOnly`, `tools`), auto-compaction, unified diff capture, and aggregated `/cost` reporting.
- **MCP, JSONL RPC v1.1, Zed ACP v1 & Opt-In Pi Extension Host**:
  - Persistent **stdio**, **Streamable HTTP**, and **Legacy SSE** MCP client (`zpi mcp list|add|login|remove`) plus a built-in sandboxed **Streamable HTTP + OAuth 2.1 MCP server** (`zpi mcp serve --http`, listed on [Glama MCP Directory](https://glama.ai/mcp/servers/syuchua/zpi) & testable with [MCP Inspector](https://glama.ai/mcp/inspector): [![syuchua/zpi MCP server](https://glama.ai/mcp/servers/syuchua/zpi/badges/score.svg)](https://glama.ai/mcp/servers/syuchua/zpi)).
  - Schema-backed `--mode rpc` with zero-dependency TypeScript ([`packages/zpi-rpc-sdk`](packages/zpi-rpc-sdk/)) and Python ([`packages/zpi-rpc-sdk-py`](packages/zpi-rpc-sdk-py/)) SDKs.
  - Native `--mode acp` (Agent Client Protocol v1) for editors like **Zed** with model selection, streaming updates, permission prompts, and slash commands.
  - Experimental opt-in **pi TypeScript/Node extension host** (`--pi-sdk` + `-e`) powered by your installed `@earendil-works/pi-coding-agent` SDK + `pi-ai` validator, plus offline **pi v3 session import** (`--import-pi-session`).
- **Atomic Self-Updater**: `zpi update [--check] [--version vX.Y.Z] [--plugins] [--only-plugins]` verifies SHA-256 checksums, smoke-tests `--version`, and switches `~/.local/bin/zpi` atomically.

---

## Official Zig Plugins

Zpi supports **native executable worker plugins** (`runtime: "executable"` in `zpi-plugin.json`) that run inside the Zpi sandbox over NDJSON with **zero Node.js dependency** (JS/TS Node workers remain supported as well).

Official prebuilt pure-Zig plugins live in **[`syuchua/zpi-plugins`](https://github.com/syuchua/zpi-plugins)** (~460 KB stripped binaries, auto-downloaded and SHA-256 verified per platform):

| Plugin | Size (stripped) | What it does | Install |
| --- | ---: | --- | --- |
| **`zpi-lsp`** | 459–572 KB | Single-threaded `poll()` JSON-RPC 2.0 LSP bridge (`zls`, `tsserver`, `pyright`, `ruff`, `gopls`, `rust-analyzer`, `clangd`); 5 tools + automatic post-edit diagnostics | `zpi plugin install syuchua/zpi-plugins/plugins/lsp` |
| **`zpi-memory`** | 475–601 KB | Dual-scope (`project` + `global`) atomic `0600` store with bilingual EN + CJK BM25 recall and silent session context injection | `zpi plugin install syuchua/zpi-plugins/plugins/memory` |
| **`zpi-render`** | 457–567 KB | Lazy-loaded `render_block` renderer for 2D Unicode LaTeX math (`$$...$$`, ```` ```latex ````), Mermaid diagrams (`flowchart`, `sequenceDiagram`, `stateDiagram`, `pie`), and 30+ language syntax cards | `zpi plugin install syuchua/zpi-plugins/plugins/render` |
| **`zpi-browser`** | 475–595 KB | Pure-Zig Chrome DevTools Protocol (CDP) worker (`open`, `snapshot` with `[eN]` refs, `act`, multimodal `screenshot`, `logs`, `eval`) — zero Node.js/Playwright | `zpi plugin install syuchua/zpi-plugins/plugins/browser` |
| **`zpi-web`** | 555–678 KB | Pure-Zig standalone browser workspace (`kind: "app"`, `zpi web`): safe Markdown, Thinking, live tool approvals, Plan/Compact/stats, image paste, file editor, Git diffs & WASM extension export | `zpi plugin install syuchua/zpi-plugins/plugins/web` |

Scaffold your own native Zig worker plugin in one command:

```sh
zpi plugin init my-plugin --zig
zpi plugin update                 # or: zpi update --plugins
```

<p align="center">
  <img alt="zpi-browser demo — pure-Zig CDP headless Chrome worker returning multimodal screenshots" src="assets/browser.gif" width="800" /><br />
  <sub><code>zpi-browser</code> (pure-Zig CDP worker, zero Node.js/Playwright): open URL → DOM snapshot → multimodal screenshot analysis</sub>
</p>

### Pi TypeScript/Node Extensions &amp; SDK Compatibility (Opt-In)

While Zpi's core and official Zig plugins require **zero Node.js**, Zpi also ships an opt-in Node extension host (`share/zpi/ts-host.mjs` + `pi-sdk.mjs`) that loads an explicitly supplied `@earendil-works/pi-coding-agent` SDK (verified with `1.5.2` / `1.6.0` and matching `pi-ai` TypeBox schema validation) and explicit pi TypeScript extensions:

```sh
# Run an unmodified pi TypeScript extension using your installed pi SDK
zpi --pi-sdk /path/to/@earendil-works/pi-coding-agent \
    -e /path/to/extension.ts \
    -p "Use my extension tool"

# Import a supported pi v3 JSONL session into Zpi
zpi --import-pi-session /path/to/pi-session.jsonl --session ./imported.jsonl
```

Supported extension hooks cover `input` (transform/handle), `tool_call` (block/mutate), `tool_result` (transform), `session_start` / `session_shutdown`, and custom TypeBox-validated extension tools in print-mode context. Extensions run as explicit trusted user code outside the OS sandbox; pi TUI widgets, commands, provider registries, and auto-discovery are not implemented — see [`docs/spec/typescript-extension-host.md`](docs/spec/typescript-extension-host.md) for the exact contract.

---

<details>
<summary><strong>Interactive Commands, Keybindings &amp; Subagent Example</strong></summary>

### Slash Commands
`/help`, `/hotkeys`, `/changelog`, `/model`, `/login`, `/logout`, `/auth`, `/security` (interactive policy and sandbox menu), `/full-access` (confirmed unrestricted mode), `/sandbox [status|off|on|mode|allow|remove]`, `/settings`, `/thinking` (level menu or explicit level), `/theme` (palette and save menu, or `/theme [amber|default|nord|catppuccin] [--save]`), `/cost`, `/context` (overview and mode menu, or `/context [trust [--save]]`), `/plan` (action menu or `/plan [on|off|toggle|status]`), `/todo`, `/diff [--staged|--stat]`, `/export [path.md]`, `/history [N|full|compact]`, `/rewind [list|last|<N>] [--branch]`, `/resume`, `/rename <title>`, `/new`, `/tree`, `/compact`, `/goal [--max-iterations N] [--verify "<cmd>"] <objective>`, `/copy`, `/session`, `/jobs [list|run|logs|kill|clear]`, `/plugins`, `/mcp [ping]`, `/search`, `/exit`.

### Keybindings
- `Shift+Tab` — cycle thinking levels
- `Ctrl+O` — toggle compact/expanded tool outputs
- `Ctrl+L` — force clear and redraw terminal screen
- `Ctrl+B` — detach a running foreground `bash` command to background (when prompt is empty)
- `Ctrl+S` — steer an active turn
- `Ctrl+F` — search retained transcript rows (`Ctrl+P` / `Ctrl+N` cycle matches or jump between user prompts)
- `Ctrl+V` — paste clipboard image (`pbcopy`/`wl-paste`/`xclip`)
- `Ctrl+X` — copy last assistant reply as raw Markdown
- `@git:diff`, `@git:staged`, `@path` — inline git & `fd`-backed fuzzy file context expansion

In fullscreen mode, drag over the transcript to copy on release. Hold the pointer at the top or bottom edge to scroll through retained history. Selecting complete Markdown lines restores the source, including fences and pipe tables. Selecting part of a line keeps the selected text and restores delimiters for complete inline spans when possible.

For OpenAI Chat Completions stream failures, run `ZPI_TRACE_PROVIDER=1 zpi`. The trace writes the error name, SSE event number, processing stage, parser error (if any), and cumulative payload bytes to stderr. It omits request and response bodies and headers.

In fullscreen mode, typing `/` opens a searchable command drawer. Enter accepts a partial command suggestion, and a second Enter runs it. `/security`, `/sandbox`, `/thinking`, `/plan`, `/context`, and `/theme` open searchable settings menus that highlight the current value. Full Access and sandbox removal require confirmation. Short status output clears automatically while command errors remain visible. The `/help` and `/hotkeys` dialogs support arrow-key scrolling and Page Up/Page Down navigation.

### Parallel Subagent Call Example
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

## At a Glance: Zpi vs pi

| | Zpi | pi |
| --- | --- | --- |
| Runtime | Standalone Zig executable (`2.18–3.24 MB` full, `1.73–2.14 MB` Linux headless `-Dtui=none`); zero Node required for core & Zig plugins | Node.js 22.19+ |
| Interactive UI | Fullscreen & native-scrollback Zig TUI, streaming, search, `/rewind`, `/goal`, OSC 7501 | Full-featured interactive TUI with broader extension UI |
| Built-in Web & Jobs | Pure-Zig `web_search`, `web_fetch`, `get_content` (SSRF-hardened), `bg_run` / `bg_*` | Available via tool/extension ecosystem |
| Plugins & Extensions | Native Zig/C executable workers (`lsp`, `memory`, `render`, `browser`), JS/TS workers, opt-in pi TS extension host | Broad TypeScript extension and package ecosystem |
| Sessions | Zpi JSONL format + offline import for supported pi v3 sessions | pi session format and broader session tooling |

### Current Status & Known Gaps

Native CI covers macOS x64/arm64 and Linux x64/arm64 with Zig tests, offline integration suites, and startup/restore regression guards. The Windows x64 preview has a native platform/core test job and C/Zig DLL fixtures. OS sandboxing is available on supported macOS/Linux hosts. Windows runs unconfined with a warning, and manual terminal and clean-profile install/update checks remain pending. Feature gaps and verification scope are tracked in the [compatibility matrix](docs/spec/compatibility-matrix.md).

---

## Documentation

- **Website**: [zpiagent.com](https://zpiagent.com)
- **Community**: [LINUX DO](https://linux.do) — shared & discussed with the LINUX DO community
- **Guides & Operations**: [Install, upgrade & remove](docs/install.md) · [Configuration (`settings.json`)](docs/settings.md) · [Security notes](docs/security.md) · [Capability & audit contract](docs/spec/security-capabilities.md) · [Execution boundaries](docs/spec/security-boundaries.md)
- **Specs & Benchmarks**: [Compatibility matrix](docs/spec/compatibility-matrix.md) · [Performance baseline](docs/spec/performance-baseline.md) · [Platform verification](docs/spec/platform-verification.md) · [Windows and web roadmap](docs/spec/windows-and-web.md) · [Zpi Web and RPC bridge](docs/zpi-web.md) · [Implementation spec](docs/spec/implementation-spec.md) · [Coding style & contributing](docs/spec/coding-style-and-contributing.md)
- **Plugins & Protocols**: [Zpi plugin contract](docs/spec/zpi-plugin-contract.md) · [Manifest schema](docs/spec/zpi-plugin-manifest.schema.json) · [Worker protocol](docs/spec/zpi-plugin-protocol.md) · [JSONL RPC v1](docs/spec/zpi-rpc-v1.md) · [Native C/Zig ABI](docs/spec/native-plugin-abi.md) · [TypeScript extension host](docs/spec/typescript-extension-host.md)
- **Recent Releases**: [v0.6.4](docs/releases/v0.6.4.md) · [v0.6.3](docs/releases/v0.6.3.md) · [v0.6.2](docs/releases/v0.6.2.md) · [v0.6.1](docs/releases/v0.6.1.md) · [v0.6.0](docs/releases/v0.6.0.md) · [v0.5.9](docs/releases/v0.5.9.md) · [v0.5.8](docs/releases/v0.5.8.md) · [v0.5.7](docs/releases/v0.5.7.md) · [v0.5.6](docs/releases/v0.5.6.md) · [v0.5.5](docs/releases/v0.5.5.md) · [v0.5.4](docs/releases/v0.5.4.md) · [v0.5.3](docs/releases/v0.5.3.md) · [v0.5.2](docs/releases/v0.5.2.md) · [v0.5.1](docs/releases/v0.5.1.md) · [v0.5.0](docs/releases/v0.5.0.md) · [v0.4.4](docs/releases/v0.4.4.md) · [v0.4.3](docs/releases/v0.4.3.md) · [v0.4.2](docs/releases/v0.4.2.md) · [v0.4.1](docs/releases/v0.4.1.md) · [v0.4.0](docs/releases/v0.4.0.md) · [v0.3.7](docs/releases/v0.3.7.md) · [v0.3.6](docs/releases/v0.3.6.md) · [v0.3.5](docs/releases/v0.3.5.md) · [v0.3.4](docs/releases/v0.3.4.md) · [v0.3.3](docs/releases/v0.3.3.md) · [v0.3.2](docs/releases/v0.3.2.md) · [v0.3.1](docs/releases/v0.3.1.md) · [v0.3.0](docs/releases/v0.3.0.md) · [All releases](https://github.com/syuchua/zpi/releases)

## Development Checks

```sh
zig fmt --check build.zig build.zig.zon src
zig build test -Ddebug
zig build wasm && node tests/unit/test-wasm-core.mjs
zig build install native-fixtures
python3 tests/e2e/run-all.py --zpi ./zig-out/bin/zpi
```

Set `ZPI_PI_SDK` to an installed pi SDK to include SDK-dependent Zig tests, and pass the same directory through `--pi-sdk` to the integration runner. Without the SDK, the relevant extension checks are skipped.
