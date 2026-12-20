# Configuration Reference (`settings.json`)

Zpi loads user preferences from `~/.zpi/agent/settings.json` (or `$PI_CODING_AGENT_DIR/settings.json` when `PI_CODING_AGENT_DIR` is set).

- **Format**: Bounded JSONC subset (supports `//` line comments, `/* ... */` block comments, and trailing commas), max size **4 MiB**.
- **Fail-closed validation**: Invalid JSON, wrong field types, or out-of-range values fail startup with `InvalidSettings` rather than silently falling back.
- **CLI precedence**: Explicit CLI flags always override values from `settings.json`.
- **Project-local settings**: `<project>/.zpi/agent/settings.json` is never trusted automatically. Only `loadProjectContext: true` is read from it, and only when `--trust-project` is passed (or saved interactively via `/context trust --save`).

---

## Quick Example

```jsonc
{
  // Model & reasoning defaults
  "defaultProvider": "anthropic",
  "defaultModel": "claude-sonnet-4-5",
  "defaultThinkingLevel": "medium",
  "modelThinkingLevels": {
    "openai/gpt-5": "high"
  },

  // Sandbox & subagents
  // By default, compatibility mode enables workspace-write + /tmp writes when supported.
  // Uncomment to disable the default sandbox or add extra readable/writable directories:
  // "sandboxMode": "off",
  "sandboxExtraReadPaths": ["~/docs-reference"],
  "sandboxExtraWritePaths": ["~/shared-cache"],
  "subagentIsolation": "auto",

  // Plugins (managed automatically by `zpi plugin install|add|remove`)
  "plugins": [
    "~/.zpi/agent/plugins/lsp",
    "~/.zpi/agent/plugins/memory"
  ],

  // Context management
  "contextMode": {
    "mode": "auto",
    "thresholdBytes": 16384
  },
  "compaction": {
    "enabled": true,
    "reserveTokens": 16384,
    "keepRecentTokens": 20000
  },
  "observationMasking": {
    "enabled": true,
    "keepRecentToolResults": 6,
    "keepRecentImages": 3
  },

  // Terminal UI
  "theme": "amber",
  "hideThinkingBlock": false,
  "quietStartup": false
}
```

---

## Reference

### Models & Thinking

| Key | Type | Default | Description |
| --- | --- | --- | --- |
| `defaultProvider` | `string` | `null` | Default provider ID (e.g. `"anthropic"`, `"openai"`, `"gemini"`, or a custom provider from `models.json`). Overridden by `--provider` or `--model PROVIDER/ID`. |
| `defaultModel` | `string` | `null` | Default model ID. Overridden by `--model`. |
| `defaultThinkingLevel` | `string` | `null` | Default reasoning level: `"off"`, `"minimal"`, `"low"`, `"medium"`, `"high"`, `"xhigh"`, `"max"`. Overridden by `--thinking` or `:<level>` model suffix. |
| `modelThinkingLevels` | `Record<string, string>` | `{}` | Per-model thinking level overrides keyed by `"<provider>/<modelId>"`. Takes precedence over `defaultThinkingLevel`. |

### Tools, Plugins & Hooks

| Key | Type | Default | Description |
| --- | --- | --- | --- |
| `defaultTools` | `string[]` | `null` | Tool selection patterns/deltas applied before CLI `--tools` / `--exclude-tools` (e.g. `["-subagent"]` or `["read", "grep", "find"]`). |
| `shell` | `string` | `"auto"` | Windows agent shell selection. `"auto"` prefers PowerShell 7 and then Git Bash. `"pwsh"` and `"git-bash"` require that shell. Overridden by `--shell`. Windows PowerShell 5.1 and CMD are excluded as agent shells. |
| `plugins` | `string[]` | `[]` | Up to 8 local plugin manifest/directory paths (`~/` and paths relative to `settings.json` are supported). Managed by `zpi plugin install\|add\|remove`; skipped per run with `--no-plugins`. |
| `hooks` | `object` | `{}` | Local shell lifecycle hooks with optional arrays `preToolUse`, `postToolUse`, and `stop` (max 16 rules per event). Each rule accepts `{ "command": "...", "matcher": "*", "timeoutMs": 10000 }` (`timeoutMs`: `100`–`60000`). |

### Security, Sandbox & Agent Limits

| Key | Type | Default | Description |
| --- | --- | --- | --- |
| `securityMode` | `string` | `"compatibility"` | Policy mode: `"compatibility"` or `"secure"`. Overridden by `--security`. |
| `securityPolicy` | `string` | `null` | Path to persistent capability policy JSON used in `secure` mode (`~/` or relative to `settings.json`). Ignored by `--unattended`, which requires explicit `--security-policy`. |
| `auditLog` | `string` | `null` | Path to redacted JSONL audit log (`~/` or relative to `settings.json`). Required in `secure` mode. Overridden by `--audit-log`. |
| `sandboxMode` | `string` | `null` (implicit `workspace-write`) | OS confinement mode: `"off"`, `"read-only"`, or `"workspace-write"`. When omitted in `compatibility` mode, Zpi enables `workspace-write` + `/tmp` writes whenever Seatbelt/Landlock/`bwrap` is available and falls back gracefully if unavailable. Setting an explicit value fails closed if no backend is available. Switch live in the TUI with `/sandbox off\|on\|mode <mode> [--save]`, or override with `--sandbox`. |
| `sandboxNetwork` | `string` | `null` | Child process network policy under sandbox: `"on"` or `"off"`. Defaults to `"on"` in implicit `compatibility` mode and `"off"` in `secure` mode or when `sandboxMode` / `--sandbox` is set explicitly. Overridden by `--sandbox-network`. |
| `sandboxRequired` | `boolean` | `false` | When `true`, fail closed (`SandboxUnavailable` / `SandboxRequired`) if no OS sandbox backend is available or if `--sandbox off` is passed, while keeping `compatibility` ergonomics (reads, `/tmp`, network, inherited env). Overridden by `--require-sandbox`. |
| `sandboxExtraReadPaths` | `string[]` | `[]` | Up to 32 additional readable directories under confinement (`~/` and paths relative to `settings.json` are supported). Can also be granted interactively on demand or via `/sandbox allow read <path> --save`. |
| `sandboxExtraWritePaths` | `string[]` | `[]` | Up to 32 additional writable (and readable) directories under `workspace-write` confinement (`~/` and paths relative to `settings.json` are supported). Can also be granted interactively on demand or via `/sandbox allow write <path> --save`. |
| `subagentIsolation` | `string` | `null` (`"auto"`) | Subagent workspace isolation: `"auto"` (isolates parallel batches in git worktrees), `"shared"`, or `"worktree"`. Overridden by `--subagent-isolation`. |
| `maxTurns` | `integer \| null` | `null` (unlimited) | Maximum agent turns per prompt (`1`–`10000`, or `null` for unlimited). Overridden by `--max-turns`. |
| `sessionDir` | `string` | `~/.zpi/agent/sessions` | Directory for persisted JSONL sessions. Overridden by `PI_CODING_AGENT_SESSION_DIR` or `--session-dir`. |
| `loadProjectContext` | `boolean` | `false` | Opt in to loading `AGENTS.md` / `CLAUDE.md` as inert data. Overridden by `--enable-project-context` / `--no-context-files`. |

### Context Compaction, Observation Masking & Retries

#### `compaction`

| Key | Type | Default | Description |
| --- | --- | --- | --- |
| `compaction.enabled` | `boolean` | `true` | Enable automatic context compaction before hitting context limits. |
| `compaction.reserveTokens` | `integer` | `16384` | Token headroom reserved for model output and tool schemas. |
| `compaction.keepRecentTokens` | `integer` | `20000` | Approximate recent token budget preserved verbatim when compacting. |
| `compaction.modelOverrides` | `Record<string, { reserveTokens?, keepRecentTokens? }>` | `{}` | Per-model overrides keyed by `"<provider>/<modelId>"`. |

#### `contextMode`

Controls Zpi's off-context indexing for large tool outputs (see [docs/context-mode.md](context-mode.md)). Accepts a shorthand string (`"auto"`, `"on"`, `"off"`), boolean (`true` → `"on"`, `false` → `"off"`), or an object:

| Key | Type | Default | Description |
| --- | --- | --- | --- |
| `contextMode.mode` | `string` | `"auto"` | `"auto"` indexes bulky outputs above `thresholdBytes`; `"on"` indexes aggressively above `onThresholdBytes`; `"off"` disables indexing. Switch live with `/context mode <auto\|on\|off>`. |
| `contextMode.thresholdBytes` | `integer` | `16384` | Minimum tool output size (bytes) indexed in `"auto"` mode (`1024`–`4194304`). |
| `contextMode.onThresholdBytes` | `integer` | `4096` | Minimum tool output size (bytes) indexed in `"on"` mode (`1024`–`4194304`). |
| `contextMode.previewHeadBytes` | `integer` | `1200` | UTF-8-safe leading bytes retained in the compact digest (`0`–`32768`). |
| `contextMode.previewTailBytes` | `integer` | `600` | UTF-8-safe trailing bytes retained in the compact digest (`0`–`32768`). |
| `contextMode.maxEntries` | `integer` | `128` | Maximum stored `ctx_N` entries per session before FIFO eviction (`1`–`1024`). |

#### `observationMasking`

| Key | Type | Default | Description |
| --- | --- | --- | --- |
| `observationMasking.enabled` | `boolean` | `true` | Fold bulky older `tool_result` outputs and prune older multimodal images in outbound provider requests while keeping persisted transcripts intact. |
| `observationMasking.keepRecentToolResults` | `integer` | `6` | Number of most recent tool results kept unmasked (`0`–`256`). |
| `observationMasking.keepRecentImages` | `integer` | `3` | Number of most recent multimodal image attachments kept intact across `user` and `tool_result` messages (`0`–`64`); older images are replaced with compact text placeholders to protect context and prompt cache. |
| `observationMasking.minTotalToolBytes` | `integer` | `24576` | Minimum total tool result bytes before masking activates (`0`–`67108864`). |
| `observationMasking.minEntryBytes` | `integer` | `1536` | Minimum individual tool result size eligible for masking (`0`–`4194304`). |

#### `retry`

| Key | Type | Default | Description |
| --- | --- | --- | --- |
| `retry.enabled` | `boolean` | `true` | Retry transient HTTP/provider errors (429, 5xx, network resets). |
| `retry.maxRetries` | `integer` | `3` | Maximum retry attempts (`0`–`20`). |
| `retry.baseDelayMs` | `integer` | `1000` | Initial exponential backoff delay in milliseconds. |
| `retry.maxAgentDelayMs` | `integer` | `60000` | Upper bound for backoff / `Retry-After` waits in milliseconds. |

### Terminal UI

| Key | Type | Default | Description |
| --- | --- | --- | --- |
| `theme` | `string` | `"amber"` | Color palette preset for the TUI: `"amber"` (Obsidian × Zig Amber), `"default"` (Classic Dark), `"nord"`, or `"catppuccin"`. Switch live in the TUI with `/theme <preset> [--save]`. |
| `hideThinkingBlock` | `boolean` | `false` | Completely hide model reasoning blocks in the TUI. |
| `collapseThinking` | `boolean` | `null` | Initial collapsed state for reasoning blocks when visible. |
| `collapseToolOutput` | `boolean` | `true` | Collapse long tool outputs by default (`Ctrl+O` toggles). |
| `toolOutputsExpanded` | `boolean` | `false` | Start interactive sessions with tool details expanded. |
| `quietStartup` | `boolean \| "header"` | `false` | Suppress the startup banner/resource summary (`true`), or show the standard header (`false` / `"header"`). |
| `transcriptMaxLines` | `integer` | `32768` | Maximum retained lines in the fullscreen TUI scrollback (`1024`–`262144`). |
| `imagePasteMaxBytes` | `integer` | `2097152` | Maximum clipboard image paste size in bytes (`1`–`2097152`). |

---

## Default Sandbox vs Strict Sandbox

| Setting | Default (`compatibility`, implicit `workspace-write`) | Strict (`--security secure` or explicit `sandboxMode` / `--sandbox`) |
| --- | --- | --- |
| Workspace writes | Allowed | Allowed (`workspace-write`) / Denied (`read-only`) |
| `/tmp` & safe `$TMPDIR` writes | **Allowed** (Seatbelt, Landlock, `bwrap`, and file tools) | **Denied** (host `/tmp` protected; child `TMPDIR` isolated to workspace) |
| `$HOME` & system writes | **Denied** (`~/.ssh`, `~/.aws`, other repos protected) | **Denied** |
| `sandboxExtraReadPaths` | Allowed | Denied |
| `sandboxExtraWritePaths` | Allowed | Allowed (`workspace-write`) |
| Network | On (unless `sandboxNetwork: "off"`) | Off (unless `sandboxNetwork: "on"`) |
| Environment variables | Inherited | Strict allowlist (`PATH`, `TERM`, etc.; secrets stripped) |
| Missing OS backend | Graceful fallback to `off` with visible TUI/stderr/doctor warning (or fail closed with `--require-sandbox` / `sandboxRequired: true`) | Fails closed (`SandboxUnavailable`) |

For deeper security and capability policy details, see [docs/security.md](security.md) and [docs/spec/security-capabilities.md](spec/security-capabilities.md).
