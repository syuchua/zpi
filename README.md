# Zpi

```text
 ____  ____  ___
|__ / |  _ \|_ _|
 / /  | |_) || |
/___| |  __/|___|
      |_|   zpi
```

**Zpi is an experimental terminal coding agent written in Zig.** It takes inspiration from [pi](https://github.com/earendil-works/pi) and [pi-rust](https://github.com/bigfish1913/pi-rust), with a focus on native startup, a small standalone executable, and a Zig-native interactive terminal. Zpi is an independent implementation, not a drop-in replacement for pi; the compatibility matrix documents the supported subset.

## First five minutes

Zpi needs a supported provider credential. Building from source requires Zig **0.17.0**. `rg` and `fd` (or `fdfind`) power the optional `grep` and `find` tools.

For a published release, the installer detects macOS or Linux (x64/arm64 and glibc/musl), verifies the matching archive checksum, extracts it under `~/.local/opt/zpi`, and updates `~/.local/bin/zpi` atomically without replacing a regular file. It also checks for `rg` and `fd` or `fdfind`. In a terminal it asks whether the detected package manager should install missing search tools. Use `--without-search-tools` to skip the question or `--with-search-tools` to request installation explicitly.

```sh
curl -fsSL https://raw.githubusercontent.com/syuchua/zpi/main/install.sh | bash
```

(The installer is POSIX `sh`-compatible and also works with `| sh`.) Add `~/.local/bin` to `PATH` if it is not already present.

1. Build and check the install: `zig build` then `./zig-out/bin/zpi --version`. Plain `zig build` produces a ReleaseSafe binary; add `-Doptimize=Debug` for a debug build, or `--release=fast|small` for other modes. `-Dtui=none` builds a headless binary for `-p`, `--mode json` and `--mode rpc`.
2. Configure a provider with `zpi auth set <provider> --api-key-env <ENV>` (or pipe a key via `--stdin`), set your default with `zpi models set-default <provider>/<model>`, or edit `~/.zpi/agent/models.json` directly (`--models-file` selects an existing file). OpenAI, Anthropic, and Gemini are built in.
3. Run `zpi doctor`. It reports the build mode, the effective provider/model and which file supplied it, whether a credential is available (never its value), configured MCP servers, `rg`/`fd` availability, Node and the configured pi SDK version, project context opt-in, OS sandbox backend, and terminal capabilities. Use `zpi doctor --trust-project` to include project skills, templates, MCP entries, and the context loadable count in the report. Doctor runs no network requests, project instructions, or MCP commands, and exits 0 with advisories.
4. Make a first request: `zpi -p "Explain this project"`, or start the interactive UI with `zpi`.
5. When something fails, rerun with `--verbose`. Diagnostics print the error name plus a static hint and, with `--verbose`, the build mode. They never print configuration values, credentials, URLs, commands, project contents, or child/provider output.

Optional next steps: `zpi --continue` resumes the newest session in this directory; `-s/--skills PATH` and `--prompt-template PATH` add Skills and Markdown commands; run `zpi --help` for the complete flag list and worked examples.

### Project context files

Zpi treats `AGENTS.md` and `CLAUDE.md` in the project root as **untrusted project data**. When interactive mode starts in a workspace with unloaded project context files, Zpi displays a non-intrusive notice and you can opt in live with `/context trust` (or `/context trust --save` to persist `"loadProjectContext": true` to `<cwd>/.zpi/agent/settings.json`). You can also pass `--enable-project-context`, set `"loadProjectContext": true` in your user settings, or pass `--trust-project` to honor the project's `.zpi/agent/settings.json`. Zpi reads up to 64 KiB per file and 128 KiB total, skips symlinks and oversized or non-UTF-8 files, and frames the text in the system prompt as data. `--no-context-files` overrides all opt-ins.

## At A Glance

| | Zpi | pi |
| --- | --- | --- |
| Runtime | Zig executable; no Node runtime required for core CLI/TUI | Node.js 22.19+ |
| Interactive UI | Fullscreen transcript with search and an optional native-scrollback mode, plus streaming, session resume, steering and queued prompts; interactive TUI reports idle/working/blocked lifecycle through OSC 7501 | Full-featured interactive TUI with a broader extension UI |
| Built-in web/background tools | `web_search`, `web_fetch`, `get_content`, `bg_run`, `bg_status`, `bg_logs`, `bg_kill` | `web_search`, `web_fetch` and related tools are available through pi's tool/extension ecosystem, depending on setup |
| Sessions | Zpi JSONL format; offline import for a supported subset of pi v3 sessions | pi session format and broader session tooling |
| Extensions | Experimental opt-in compatibility host for selected pi TypeScript extensions; experimental C/Zig native plugins | Broad TypeScript extension and package ecosystem |

Zpi's `web_search` is a pure-Zig native HTTP search tool (auto-selecting Brave, Tavily, or SearXNG when configured via `BRAVE_API_KEY` / `TAVILY_API_KEY` / `SEARXNG_URL`, or zero-config **Exa** via `https://mcp.exa.ai/mcp` by default; `ZPI_SEARCH_BACKEND=duckduckgo` is also supported), and `web_fetch` retrieves URLs with cached pagination via `get_content`. Both apply fail-closed SSRF protections and `network.connect` capability/audit checks. Background commands run in separate process groups and can notify the agent on completion. Tools run with the current user's OS permissions in default `compatibility` mode; pass `--security secure` or `--sandbox workspace-write|read-only` to enable OS confinement.

### Startup Snapshot

On macOS arm64, a same-host 20-sample `--version` comparison measured Zpi 0.1.1 at **2.562 ms p50 / 2.999 ms p95**, with **2.06 MiB maximum peak RSS**; rpi 0.29.0 at **4.762 ms / 6.783 ms**, with **8.87 MiB**; and pi 1.6.0 at **103.877 ms / 105.099 ms**, with **114.67 MiB**. This is a narrow CLI startup measurement, not interactive TUI readiness or steady-state memory. It does not establish a general speedup. See [method, hashes, comparison rules and caveats](docs/spec/performance-baseline.md#cli-startup-comparison-zpi-vs-pi).

## Build And Run

Requires Zig **0.17.0** on macOS or Linux. The binary uses system C library facilities for native plugins. `grep` uses `rg`; `find` uses `fd` or `fdfind`. These utilities are optional and installed separately.

```sh
zig build
./zig-out/bin/zpi --help
export OPENAI_API_KEY=...    # or configure another supported provider
./zig-out/bin/zpi -p "Explain this project"
./zig-out/bin/zpi             # interactive terminal
```

Zpi supports OpenAI Chat Completions, OpenAI Responses (with `prompt_cache_key` and `reasoning.encrypted_content` replay), Anthropic Messages (with automatic `cache_control: {"type": "ephemeral"}` prompt caching and extended thinking with signed thinking block replay via `--thinking` / `/thinking`), and native Google Gemini (`gemini-generate-content` via `streamGenerateContent?alt=sse`, with `thinkingBudget` and `thoughtSignature` replay, using `x-goog-api-key` or OAuth Bearer), all over persistent HTTP keep-alive connections. Contiguous read-only built-in tool calls (`read`, `grep`, `find`, `ls`, `web_fetch`, `get_content`, `web_search`) execute concurrently and commit results in deterministic order; `grep`, `find`, `ls`, `todo`, and `ask_user` are enabled by default alongside `read`, `write`, `edit`, and `bash` (with closest-match line diagnostics on `edit` failures). User `~/.zpi/agent/settings.json` also supports lightweight shell hooks (`hooks.preToolUse`, `hooks.postToolUse`, `hooks.stop`, never loaded from untrusted project settings) and `transcriptMaxLines` (default 32,768). OpenAI, Anthropic, and Gemini can receive images both from `--image PATH` / `Ctrl+V` clipboard paste and natively when the `read` tool opens PNG/JPEG/GIF/WebP files (up to 2 MiB). Launching `zpi` in a clean interactive terminal with no configured credentials starts a first-run setup wizard (with hidden API-key input written to mode `0600` `auth.json` or OAuth login; set `ZPI_NO_ONBOARDING=1` to skip).

A built-in three-layer **Model Catalog** provides curated context windows, output limits, and pricing out of the box (without hand-writing `models.json`) across `openai`, `openai-codex`, `anthropic`, `gemini`, `github-copilot`, `openrouter`, `opencode-go`, and `deepseek`. Run `zpi models sync` to refresh live provider `/models` endpoints (enriched with `models.dev/api.json` pricing/limits) into `~/.zpi/agent/models-cache.json` (`0600`), while `models.json` remains supported as the highest-precedence override layer.

Manage credentials and OAuth subscription logins in `~/.zpi/agent/auth.json` (`0600`, auto-refreshing) with `zpi auth login|logout|status|set|remove` (supporting `openai-codex`, `github-copilot`, `anthropic`, `gemini`, `openrouter`, `opencode-go`, and remote MCP OAuth 2.1). Manage persistent **stdio**, **Streamable HTTP**, and **Legacy SSE** MCP servers in `~/.zpi/agent/mcp.json` with `zpi mcp list|add|login|remove` or one-shot `--mcp-stdio` / `--mcp-http` / `--mcp-sse` flags (project `.zpi/mcp.json` / `.mcp.json` is never auto-loaded without `--trust-project-mcp`). Skills may also ship a declarative `tools.json` beside `SKILL.md` to register zero-dependency, sandboxed CLI tools (`skill__<skill>__<tool>`) without shell interpolation. Choose a provider/model with `--provider` and `--model`.

Useful options include `--continue`, `--session PATH`, `--no-session`, `--max-turns N` (optional per-prompt guardrail; unlimited by default), `--tui-mode fullscreen|regular` (fullscreen is the default; regular preserves native terminal scrollback), `--tools`, `--no-tools`, `-s/--skills PATH`, `--prompt-template PATH`, `--system-prompt`, and `--cwd`. Offline utilities include `zpi sessions list|export` and `zpi completion bash|zsh|fish`. Skills in `~/.agents/skills` load automatically; `-s/--skills PATH` adds a skill directory or `SKILL.md`, and `--no-skills` disables skill discovery. Run `zpi --help` for the complete CLI reference. Build a headless binary without the interactive UI using `zig build -Dtui=none`.

First-party JS/TS plugins can be scaffolded and managed with `zpi plugin init|add|list|remove` (stored in user `~/.zpi/agent/settings.json` `"plugins"`, never auto-loaded from project settings) or loaded per-run with repeatable `--plugin PATH` in interactive, print, JSON, and `--mode rpc` sessions (rejected in `--mode acp` and `--unattended`). Plain `.mjs` plugins require Node 20+, while native `.mts` TypeScript plugins require Node 22.18+ / 24+. Plugins can register tools, `/plugin:<id>:<cmd>` slash commands, and `session_open` / `session_close` / `turn_end` / `tool_result` lifecycle hooks. The release includes runnable samples under `share/zpi/examples/zpi-plugin` and a first-party cross-session workspace memory plugin under `share/zpi/examples/zpi-memory-plugin` (`zpi_memory__remember`, `zpi_memory__recall`, `zpi_memory__forget`, `/plugin:memory:list`, `/plugin:memory:clear`). Plugins and their Node workers execute local code and are not an untrusted-code sandbox. See the [plugin author contract](docs/spec/zpi-plugin-contract.md) for scope and limitations.

Interactive commands include `/help`, `/hotkeys`, `/model`, `/login`, `/logout`, `/auth`, `/thinking`, `/cost`, `/context`, `/plan`, `/todo`, `/diff`, `/export`, `/history`, `/rewind`, `/resume`, `/new`, `/tree`, `/compact`, `/goal`, `/copy`, `/session`, `/jobs`, and `/exit`. `/plan [on|off|toggle|status]` switches into read-only Plan Mode (displaying a `PLAN` footer badge and restricting tools to read/search/web/`todo`/`ask_user`). `/todo` displays the structured session task checklist (also summarized live in the footer). `/diff [--staged|--stat]` renders the workspace git diff inline. `/history [N|full|compact]` inspects the complete uncompacted active branch (and resumed sessions replay pre-compaction turns in the TUI by default while keeping LLM context compacted); `/export [path.md]` exports the complete active branch to Markdown. `/rewind [list|last|<N>] [--branch]` inspects or restores pre-turn filesystem checkpoints captured automatically before `write` and `edit` mutations (and optionally rolls back the conversation branch with `--branch`). `/goal [--max-iterations N] [--verify "<cmd>"] <objective>` runs an autonomous multi-iteration loop until the agent emits `<goal-complete/>` (and any `--verify` command passes under the active security policy and sandbox) or stops on `<goal-blocked>reason</goal-blocked>` / max iterations; `/goal status` shows the current or last goal summary. In `--security secure` interactive mode, approval prompts support UTF-8 paths/commands and offer `[y]` once, `[s]` session, `[a]` always (persisting a safe scoped rule to mode `0600` `approval-rules.json`), or `[N]` deny. `/login` opens an interactive provider selector (or accepts `/login <provider>`) to run OAuth/token login and refresh credentials without leaving the session; `/auth` displays redacted credential status. `/cost` reports session and subagent request counts, input/output and cache read/write tokens, plus estimated USD from the Model Catalog or `models.json`; `/context` breaks down the current context window usage by category and supports `/context trust [--save]`. `/new` starts a fresh session without leaving the process. Use `--image PATH` with an initial prompt, or press `Ctrl+V` in the TUI editor to attach an image from the desktop clipboard. On Linux, clipboard image paste requires `wl-paste` on Wayland or `xclip` on X11. Set `toolOutputsExpanded` in `~/.zpi/agent/settings.json` to `true` to start with tool output expanded; it defaults to `false` and is reapplied when resuming another session. The editor supports `Shift+Tab` to cycle thinking levels, `Ctrl+O` to toggle compact output, `Ctrl+S` to steer an active turn, `Ctrl-X` to copy the last assistant reply, and queued follow-up prompts.

`/resume`, `--continue`, and `--session PATH` restore the saved provider, model, and thinking level. Explicit startup model and thinking flags take precedence when reopening from the CLI. Sessions without saved settings use the current selection. Sessions with the new configuration records require a Zpi version that supports them. While a turn is running, slash-command suggestions remain available. Enter queues the command for execution after the turn finishes.

In the default full-screen interface, use `Ctrl-F` or `/search` to search visible transcript rows, with `Ctrl-P`/`Ctrl-N` or Up/Down cycling matches. Search is ASCII case-insensitive and matches non-ASCII text exactly. Folded tool-result text and matches that cross line boundaries are excluded. Use `Ctrl-P`/`Ctrl-N` at an empty prompt to jump between user messages. `Esc` restores the previous history page. Use `/copy` or `Ctrl-X` to copy the last assistant reply as raw Markdown to the system clipboard. This requires `pbcopy` on macOS or `wl-copy` for Wayland / `xclip` for X11 on Linux. The query limit is 256 bytes, and search covers the retained transcript rows (32,768 by default, configurable via `transcriptMaxLines` in `settings.json`). Click the pinned user message at the top to jump to it in the transcript. It keeps its text and vertical padding while you browse, switching to the preceding user message when you scroll past it. Scroll the wheel or use `PgUp` and `PgDn` to browse history. Click **Jump to latest** near the editor or press `End` to resume following new output. Tool results that wrap to more than two display rows at the current terminal width show `click to show more` below the preview; resizing the terminal recalculates the preview. Click the result or its hint to toggle that call, or press `Ctrl+O` to toggle all results. Startup and `/resume` use `toolOutputsExpanded` from the agent's `settings.json`, which defaults to `false`. Clicking a slash-command candidate fills the editor. Press `Enter` to submit it. Mouse support requires an ANSI terminal with xterm SGR mouse reports. In fullscreen mode, drag across transcript text with the left button and release to copy the selected terminal cells; a plain click keeps existing tool and navigation behavior. Use `--tui-mode regular` for native terminal scrollback and text selection; restored sessions retain their complete history display. On `/quit` or `/exit`, Zpi restores the terminal and prints one line with the saved session's JSONL filename, if a session file exists.

In interactive mode, Markdown pipe tables use terminal-width columns, left/center/right alignment, and wrapping within cells, including for CJK text. Tables that cannot fit all columns fall back to source text. Fenced code blocks retain syntax highlighting and indentation on wrapped rows. In fullscreen mode, Markdown pipe tables dynamically reflow their columns when the terminal is resized. Print mode and `/copy` still return the original Markdown. Math and Mermaid are not rendered as graphics.

`--mode rpc` serves schema-backed JSONL RPC v1.1 over stdin/stdout. It supports capability negotiation, prompts with images and steering, approvals, model/session/tree/plan-mode/todo/rewind/export/subagent controls, compaction, stats, and structured asynchronous events, with v1.0 wire compatibility when `initialize` is skipped. Zero-dependency TypeScript/JavaScript and Python clients are included under [`packages/zpi-rpc-sdk`](packages/zpi-rpc-sdk/) and [`packages/zpi-rpc-sdk-py`](packages/zpi-rpc-sdk-py/). RPC works with `-Dtui=none`. See the [Zpi JSONL RPC v1 contract](docs/spec/zpi-rpc-v1.md) and the checked-in schema/reference client.

`--mode acp` serves the Agent Client Protocol (ACP) v1 over stdin/stdout for editors such as Zed. It implements `initialize`, `session/new`, `session/load`, `session/prompt`, `session/cancel`, streaming `session/update` text/thought/tool-call events, `session/request_permission` in secure mode, and slash commands (`/goal`, `/plan`, `/todo`, `/diff`, `/history`, `/rewind`, skills, templates, MCP prompts). `session/new` and `session/load` return a `model` session config option, and `session/set_config_option` switches the configured provider/model, so ACP clients such as Zed can render a native model selector. Persistent sessions save and restore the selected provider/model and thinking level across ACP process restarts. Session IDs are stable Zpi session-file paths and load replays the active history. Zpi keeps filesystem and tool ownership; client filesystem/terminal capabilities, images, and MCP server overrides are not advertised. `--no-session` disables ACP session loading. Prompts in CLI, TUI, RPC, and ACP also expand `@git:diff` and `@git:staged` context references (with `fd`-backed fuzzy `@path` completion in the TUI) and automatically recover once from mid-stream SSE network truncation without duplicating emitted text.

## Native Subagents

Enable `subagent` with `--tools +subagent` (or via `defaultTools` in `settings.json`). The tool accepts a self-contained `task`, up to eight concurrent `tasks`, or `background: true` for asynchronous background execution (managed with `action: "status" | "wait" | "list" | "cancel"` and `agentId`). Children inherit the current model, thinking level, system instructions, and eligible parent-enabled native, MCP, and Skill tools by default (never recursive `subagent`, `bg_*`, or interactive tools), and support per-batch or per-task overrides: `readOnly`, `tools` (strict subset — never escalates privileges), `includeMcp`, `includeSkills`, `model`, `thinkingLevel`, `systemPrompt`, `context`, `maxTurns` (1–64, default 16), `isolation` (`"shared"` or `"worktree"`), `keepWorktree`, `persistSession` (saving child JSONL sessions under `subagents/` and returning `sessionId`), and `resume` (continuing a persisted child session by `sessionId`). Default workspace isolation can also be configured via `subagentIsolation` (`"shared" | "worktree" | "auto"`) in `settings.json` or `--subagent-isolation`.

```json
{"tasks":[{"name":"review","task":"Review src/agent.zig and summarize cancellation handling","readOnly":true,"thinkingLevel":"low"},{"name":"tests","task":"Add unit tests for worktree diff capture","isolation":"worktree","maxTurns":12}],"timeoutSeconds":120}
```

The parent receives live progress (with structured `subagentProgress` updates for TUI progress bars) and bounded results in task order, including `turns`, `toolCalls`, `durationMs`, `usage`, `model`, `summary`, individual errors, truncation flags, and — for worktree-isolated runs — `changedFiles` and unified `diff` (including newly created untracked files) before cleanup. Long-running children automatically compact their in-memory conversation before context overflow, and child token usage is aggregated into the parent session's `/cost` summary. Parent cancellation stops the batch. `timeoutSeconds` defaults to 300 and applies to the whole batch. Child results contain up to 8 KiB of text each. Cancellation and deadlines are cooperative, and cleanup waits for child tools to return. Child tools are drawn from the parent's enabled native, MCP, and Skill tools (subject to `readOnly`, `tools`, `includeMcp`, and `includeSkills`). Background task tools, interactive prompts, and recursive delegation remain outside the child tool set. In `shared` isolation, parallel workers share the parent working directory and permissions; use `isolation="worktree"` (or `--subagent-isolation auto|worktree`) to isolate concurrent file edits safely.

## Current Status

Zpi is a tested, useful subset and is **not production-ready or broadly pi-compatible**. Current strengths include:

- Fast native CLI startup and low measured process memory for the `--version` command; see the caveats and reproducible results above.
- Native Zig terminal UI with framed syntax-highlighted Markdown code blocks, diff/table/link styling, live progress rules, tool duration badges, session history display and resume, compaction, and branch navigation.
- Built-in file/shell tools, pure-Zig `web_search` and `web_fetch`/`get_content` with SSRF protection, persistent background task management (`bg_run` and companions), opt-in native single/parallel subagents (with optional git worktree isolation), and opt-in OS sandboxing (`--sandbox`, `--security secure`, `--unattended`).
- Native OpenAI (Chat Completions & Responses), Anthropic Messages, and Google Gemini (`streamGenerateContent?alt=sse`) workflows; three-layer Model Catalog with `zpi models sync` (native `/models` + `models.dev` cache); unified OAuth & `auth.json` login (`openai-codex`, `github-copilot`, `anthropic`, `gemini`, `openrouter`, `opencode-go`, MCP OAuth 2.1); `/cost` and `/context` inspection; stdio + Streamable HTTP + Legacy SSE MCP clients with `nextCursor` pagination, resources (`list_resources`/`read_resource`), `/mcp:<server>:<prompt>` slash prompts, and live `notifications/progress`; declarative Skill tool registration (`tools.json`); and experimental native C/Zig plugins.
- Offline import of a limited subset of pi v3 session history and an opt-in host for a limited set of existing pi TypeScript extensions.

Important gaps include image input to experimental RPC/extensions and pi session export/parity, full RPC compatibility, stable plugin ABI/Rust interoperability, and optional LSP/Tree-sitter integration. See the [compatibility matrix](docs/spec/compatibility-matrix.md) for feature-level status.

## Roadmap

Priorities are subject to change; this is a project direction, not a release promise.

1. **Compatibility and daily-use reliability**: broaden provider/auth and session compatibility, improve project trust and tool approval controls, and keep native macOS/Linux verification current.
2. **Search and orchestration**: evaluate a first-party `web_search` integration and extend native subagents with additional model selection, persistent child sessions and background orchestration.
3. **Integration surface**: extend the experimental RPC command and event subset, then strengthen plugin lifecycle/ABI guarantees and Rust interoperability.
4. **Product maturity**: assess package/resource management, settings parity, further fullscreen TUI behavior, and release provenance/signing based on user needs and maintenance capacity.

## Performance Benchmarks

The performance benchmark document now includes same-host Zpi/pi/rpi measurements for native-session loading (128 and 8,192 messages), a local 64 KiB streamed response, and a local file-read tool call. Results include p50/p95 and methodology caveats; see [the benchmark report and reproduction commands](docs/spec/performance-baseline.md#cross-tool-rpc-benchmark).

## Documentation

- [Compatibility matrix](docs/spec/compatibility-matrix.md)
- [Performance baseline and comparison method](docs/spec/performance-baseline.md)
- [Platform verification](docs/spec/platform-verification.md)
- [Security notes](docs/security.md), [capability authorization and audit contract](docs/spec/security-capabilities.md), and [execution policy boundaries](docs/spec/security-boundaries.md)
- [Install, upgrade and remove](docs/install.md)
- [v0.3.0 release notes](docs/releases/v0.3.0.md), [v0.2.5 release notes](docs/releases/v0.2.5.md), [v0.2.4 release notes](docs/releases/v0.2.4.md), [v0.2.3 release notes](docs/releases/v0.2.3.md), [v0.2.2 release notes](docs/releases/v0.2.2.md), [v0.2.1 release notes](docs/releases/v0.2.1.md), [v0.2.0 release notes](docs/releases/v0.2.0.md), [v0.1.5 release notes](docs/releases/v0.1.5.md), [v0.1.4 release notes](docs/releases/v0.1.4.md), [v0.1.3 release notes](docs/releases/v0.1.3.md), [v0.1.2 release notes](docs/releases/v0.1.2.md), [v0.1.1 release notes](docs/releases/v0.1.1.md), and [v0.1.0 release notes](docs/releases/v0.1.0.md)
- [Native plugin ABI](docs/spec/native-plugin-abi.md), [runtime](docs/spec/native-plugin-runtime.md), and [standalone C/Zig examples](examples/zpi-native-plugin/)
- [TypeScript extension host](docs/spec/typescript-extension-host.md)
- [Zpi plugin API v1.0 contract](docs/spec/zpi-plugin-contract.md), [manifest schema](docs/spec/zpi-plugin-manifest.schema.json), [worker protocol](docs/spec/zpi-plugin-protocol.md), and [`@zpi/plugin-sdk`](packages/zpi-plugin-sdk/)
- [Implementation specification](docs/spec/implementation-spec.md)

Run the core checks with `zig build test`, `zig build`, `zig fmt --check build.zig build.zig.zon src`, and `python3 scripts/test-cli.py`. Plain `zig build` emits ReleaseSafe; use `-Doptimize=Debug` for a debug build or `zig build -Dtui=none` for a headless binary. The platform verification document lists additional SDK, native-plugin, release, and Linux guest checks.
