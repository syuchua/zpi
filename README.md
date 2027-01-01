<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/zpi-banner-dark.svg" />
  <source media="(prefers-color-scheme: light)" srcset="assets/zpi-banner-light.svg" />
  <img alt="Zpi — Native Zig Terminal Coding Agent" src="assets/zpi-banner-dark.svg" width="520" />
</picture>

<p>
  <strong>A native Zig terminal coding agent built for instant startup, minimal RAM, and OS-sandboxed execution.</strong><br />
  2.45 MB macOS · 1.73 MB Linux headless · 2.98 ms startup · 87.2 MiB for 32 sessions · Zero Node.js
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
  <a href="#benchmarks">Benchmarks</a> ·
  <a href="#quick-start">Quick Start</a> ·
  <a href="#official-zig-plugins">Plugins</a> ·
  <a href="docs/github-action.md">GitHub Action</a> ·
  <a href="#documentation">Docs</a> ·
  <strong>English</strong> ·
  <a href="README.zh-CN.md">简体中文</a>
</p>

<p>
  <a href="https://media.zpiagent.com/zpi-en-16x9.mp4">
    <img alt="Zpi animated preview — 32-session memory race (87.2 MiB), 20.35 ms 8,192-message resume, and -79.1% Context Mode; click for full 50s HD film" src="assets/promo-en.gif" width="840" />
  </a><br />
  <sub>Auto-playing preview — click for the full 50s HD film with audio (<a href="https://media.zpiagent.com/zpi-en-16x9.mp4">English MP4</a> · <a href="https://media.zpiagent.com/zpi-zh-16x9.mp4">中文版 MP4</a>) · Or try the zero-install <a href="https://zpiagent.com/playground/">399.7 KiB WASM Playground</a></sub>
</p>

</div>

---

**Zpi** is a standalone coding agent written in **Zig 0.17.0** — bring your own OpenAI, Anthropic, Gemini, Codex, Copilot, OpenRouter, or custom relay endpoint, with default OS sandboxing, pure-Zig BM25 Context Mode, parallel git-worktree subagents, zero-Node native plugins, and an official GitHub Action.

```sh
curl -fsSL https://zpiagent.com/install.sh | sh
```

---

## Benchmarks

**60× less RAM than Claude Code** (`11×` less than Codex), **1.08 ms typing P95**, **2.98 ms cold launch**, **12–80× faster 8,192-message resume**, and **−79.1% request bytes** in Context Mode.

Same-host **Apple M4 (`macOS arm64`)** measurements comparing **Zpi 0.6.4** (`+ 3c2061a`) against Codex, pi, OpenCode, and Claude Code across 32 concurrent sessions (512 synthetic messages each, no model inference):

| Agent | 32 Sessions RAM | Idle CPU | Echo P95 | `--version` | Resume 8,192 Msgs |
| --- | ---: | ---: | ---: | ---: | ---: |
| **Zpi 0.6.4** (`Zig 0.17.0`) | **87.2 MiB** | 0.086% | **1.08 ms** | **2.98 ms** | **20.35 ms** |
| **Codex 0.179.0** | 994.8 MiB (`11×`) | 0.586% | 25.67 ms (`24×`) | 34.41 ms (`11.5×`) | 1,621.81 ms (`80×`) |
| **pi 1.10.0** | 3,091.2 MiB (`35×`) | 0.040% | 9.62 ms (`9×`) | 107.81 ms (`36×`) | 267.15 ms (`13×`) |
| **OpenCode 2.5.1** | 4,602.3 MiB (`53×`) | 28.933% | 14.39 ms (`13×`) | 37.00 ms (`12×`) | 314.51 ms (`15×`) |
| **Claude Code 2.1.337** | 5,245.1 MiB (`60×`) | 9.234% | 14.11 ms (`13×`) | 12.55 ms (`4.2×`) | 249.20 ms (`12×`) |

<sub>Standalone stripped binaries (`v0.6.4`): **2.45 MB** macOS arm64 (`1.30 MB` `.tar.gz`), **2.75 / 2.18 MB** Linux x64/arm64, **2.14 / 1.73 MB** Linux headless (`-Dtui=none`), **3.24 MB** Windows x64 preview, **399.7 KiB** `zpi-core.wasm` (0 imports). Context Mode 800-line log replay: **−79.1% total request body bytes** (`139.3 kB → 29.1 kB`, including retrieval; bytes only, not a fixed billing ratio). Full methodology, RPC/TUI latency tables & charts: [zpiagent.com/benchmarks](https://zpiagent.com/benchmarks/) · [docs/spec/performance-baseline.md](docs/spec/performance-baseline.md).</sub>

---

## Quick Start

Supports **macOS (`arm64` / `x64`)**, **Linux (`x64` / `arm64`, `glibc` & `musl`)**, and **Windows x64 (preview)**.

```sh
# macOS & Linux (SHA-256 verified, atomic symlink)
curl -fsSL https://zpiagent.com/install.sh | sh

# Linux headless (1.73 MB arm64 / 2.14 MB x64, no TUI — servers / CI / containers)
curl -fsSL https://zpiagent.com/install.sh | ZPI_HEADLESS=1 sh

# Homebrew / Docker
brew install syuchua/tap/zpi
docker run --rm -it -e ANTHROPIC_API_KEY -v "$PWD:/workspace" ghcr.io/syuchua/zpi:latest

# Windows x64 preview (PowerShell; runs without OS sandbox confinement)
irm https://zpiagent.com/install.ps1 | iex
```

Run `zpi` in any repo to launch the first-run wizard (OpenAI, Anthropic, Gemini, Codex, Copilot, OpenRouter, or custom relay with automatic `/models` probing and `models.dev` enrichment):

```sh
zpi init                      # interactive setup (or just run `zpi`)
zpi doctor                    # verify auth, OS sandbox backend, and tools
zpi -p "Explain this repo"    # one-shot prompt, or run `zpi` for fullscreen TUI
zpi update                    # atomic self-update (--plugins to update plugins too)
```

<sub>Need Nightly/PR builds, custom relays, `ZPI_MODELS_JSON`, or `pi` migration? See [docs/install.md](docs/install.md) and [docs/settings.md](docs/settings.md).</sub>

### GitHub Action (`zpi-action`)

Run Zpi in CI on the **1.73 MB Linux headless binary** with SHA-256 verification, `--permission-mode deny` fail-stop, and hard `--max-cost` / `--timeout` budgets ([guide](docs/github-action.md) · [recipes](examples/github-actions/)):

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

### Build from Source

Requires **Zig 0.17.0** (`rg` / `fd` optional):

```sh
zig build                                  # ReleaseSafe -> ./zig-out/bin/zpi
zig build -Doptimize=ReleaseSmall -Dstrip  # Compact release binary
zig build -Dtui=none                       # Headless binary (-p / json / rpc / acp)
```

---

## Core Capabilities

- **Default OS Sandboxing & Permission Boundaries**: Out-of-the-box `workspace-write` confinement (Seatbelt on macOS, Landlock/`bwrap` on Linux), `--security secure` strict isolation, `--permission-mode interactive|once-only|deny` fail-stop across CLI/ACP/RPC/subagents, endpoint-bound credentials, and opt-in `AGENTS.md`/`CLAUDE.md` trust (`/context trust`).
- **Context Mode 2.0 & Code Mode ([docs](docs/context-mode.md))**: Pure-Zig BM25 + structural off-context indexing compresses bulky tool output into retrievable digests (`context_search`/`context_read`), while `code_exec` runs sandboxed scripts with a zero-socket `zpi.call(...)` bridge; `/cost` tracks API-accurate prompt cache hits and savings.
- **Native Zig TUI**: Fullscreen & scrollback modes, syntax-highlighted Markdown, CJK pipe tables, inline `/diff`, persistent `/rewind --branch` checkpoints, autonomous `/goal --verify` loops, searchable `/` drawers, mouse drag-to-copy, and OSC 7501 status.
- **Multi-Provider Engine & Governance**: Native OpenAI (Completions & Responses), Anthropic Messages (auto ephemeral prompt caching), and Gemini (`thoughtSignature`) over HTTP keep-alive; `models.dev` enrichment, `/models` probing, tiered routing/fallbacks, `~/.zpi/agent/SYSTEM.md` & `APPEND_SYSTEM.md`, and tiered `SKILL.md` disclosure (`skill_search`).
- **CI Budgets & Parallel Subagents**: Hard invocation-wide `--max-cost <usd>` and preemptive `--timeout <sec>` across turns and subagents; up to 8 concurrent git-worktree subagents (`--subagent-isolation auto`), persistent background jobs (`bg_*`), and SSRF-hardened pure-Zig web search (Exa default, Brave, Tavily, SearXNG, DuckDuckGo, opt-in Keenable).
- **MCP, RPC, Zed ACP v1 & 399.7 KiB WASM**: Persistent stdio/HTTP/SSE MCP client + sandboxed OAuth 2.1 MCP server ([![syuchua/zpi MCP server](https://glama.ai/mcp/servers/syuchua/zpi/badges/score.svg)](https://glama.ai/mcp/servers/syuchua/zpi)), schema-backed JSONL RPC with zero-dep [TS](packages/zpi-rpc-sdk/) / [Python](packages/zpi-rpc-sdk-py/) SDKs, native Zed ACP v1 ([Zig SDK](packages/zpi-acp-sdk/README.md)), live [WASM Playground](https://zpiagent.com/playground/), and opt-in [pi TS extension host & v3 session import](docs/spec/typescript-extension-host.md).

<p align="center">
  <img alt="Zpi v0.6.6 terminal demo — instant 8,192-message session resume, sandboxed edit/test, and side-by-side TrueColor /diff review" src="assets/hero.gif" width="840" /><br />
  <sub>Instant 8,192-message session resume (<code>1.8M</code> JSONL) · OS-sandboxed <code>edit</code> &amp; tests · side-by-side TrueColor inline <code>/diff</code> review (<code>Ctrl+O</code> expand)</sub>
</p>

---

## Official Zig Plugins

Official prebuilt **zero-Node** pure-Zig workers from **[`syuchua/zpi-plugins`](https://github.com/syuchua/zpi-plugins)** (~460 KB stripped, SHA-256 verified per platform; scaffold your own with `zpi plugin init my-plugin --zig`):

| Plugin | Size | What it does | Install |
| --- | ---: | --- | --- |
| **`zpi-lsp`** | 459–572 KB | JSON-RPC 2.0 LSP bridge (`zls`, `tsserver`, `pyright`, `ruff`, `gopls`, `rust-analyzer`, `clangd`) + post-edit diagnostics | `zpi plugin install syuchua/zpi-plugins/plugins/lsp` |
| **`zpi-memory`** | 475–601 KB | Dual-scope (`project` + `global`) `0600` store with bilingual EN + CJK BM25 recall | `zpi plugin install syuchua/zpi-plugins/plugins/memory` |
| **`zpi-render`** | 457–567 KB | 2D Unicode LaTeX math, Mermaid diagrams, and 30+ language syntax cards | `zpi plugin install syuchua/zpi-plugins/plugins/render` |
| **`zpi-browser`** | 475–595 KB | Pure-Zig Chrome DevTools Protocol (CDP) worker (`open`, `snapshot`, `act`, multimodal `screenshot`) | `zpi plugin install syuchua/zpi-plugins/plugins/browser` |
| **`zpi-web`** | 555–678 KB | Pure-Zig local browser UI (`zpi web`): Markdown, live approvals, diffs, file editor & WASM extension export | `zpi plugin install syuchua/zpi-plugins/plugins/web` |

---

## Documentation

> Inspired by [pi](https://github.com/earendil-works/pi) and [pi-rust](https://github.com/bigfish1913/pi-rust), Zpi is an independent native implementation — see the [compatibility matrix](docs/spec/compatibility-matrix.md) and [platform verification](docs/spec/platform-verification.md) for parity and Windows preview limits.

- **Guides**: [Install & upgrade](docs/install.md) · [Settings & models](docs/settings.md) · [GitHub Action (`zpi-action`)](docs/github-action.md) · [Context & Code Mode](docs/context-mode.md) · [Zpi Web](docs/zpi-web.md) · [Security](docs/security.md)
- **Specs**: [Roadmap](docs/roadmap.md) · [Performance baseline](docs/spec/performance-baseline.md) · [Security boundaries](docs/spec/security-boundaries.md) · [Plugin contract](docs/spec/zpi-plugin-contract.md) · [JSONL RPC v1](docs/spec/zpi-rpc-v1.md) · [Zig ACP SDK](packages/zpi-acp-sdk/README.md) · [TS extension host](docs/spec/typescript-extension-host.md)
- **Releases & Community**: [v0.6.6](docs/releases/v0.6.6.md) · [v0.6.5](docs/releases/v0.6.5.md) · [v0.6.4](docs/releases/v0.6.4.md) · [All releases](https://github.com/syuchua/zpi/releases) · [LINUX DO](https://linux.do) · [Contributing](CONTRIBUTING.md) · [SECURITY.md](SECURITY.md)

## Development Checks

```sh
zig fmt --check build.zig build.zig.zon src
zig build test -Ddebug
zig build wasm && node tests/unit/test-wasm-core.mjs
zig build install native-fixtures
python3 tests/e2e/run-all.py --zpi ./zig-out/bin/zpi
```
