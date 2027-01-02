# Configuration Reference (`settings.json`)

Zpi loads user preferences from the active profile's `settings.json`. Stable uses `~/.zpi/agent/`, Nightly uses `~/.zpi/nightly/` and PR Preview uses `~/.zpi/pr-NUMBER/`. Setting `PI_CODING_AGENT_DIR` overrides the settings, credentials and managed plugin directory. Set `PI_CODING_AGENT_SESSION_DIR` separately to override the session directory. Examples below use Stable paths. Project-local paths stay the same across channels. See [development builds](install.md#development-builds).

- **Format**: Bounded JSONC subset (supports `//` line comments and trailing commas; block comments are unsupported), max size **4 MiB**.
- **Fail-closed validation**: Invalid JSON, wrong field types, or out-of-range values fail startup with `InvalidSettings` rather than silently falling back.
- **CLI precedence**: Explicit CLI flags always override values from `settings.json`.
- **Project-local settings**: `<project>/.zpi/agent/settings.json` is never trusted automatically. Only `loadProjectContext: true` is read from it, and only when `--trust-project` is passed (or saved interactively via `/context trust --save`).

---

## When changes take effect

| Change | How to apply it |
| --- | --- |
| First launch with no credentials | Finish the wizard. The TUI immediately uses the saved provider and model unless a CLI override applies. In an interactive terminal, selecting **7 → Custom provider** prompts for the base URL (for example `https://relay.example/v1`), API protocol, and optional API key, then probes `<base_url>/models` so you can pick a discovered model (or enter one manually). Non-TTY/piped `zpi init` preserves the scripted order (model ID before API key) without network probing unless `--probe-models` is passed; pass `--no-probe` (or `ZPI_NO_MODEL_PROBE=1`) to skip discovery and `--no-proxy` to bypass `HTTP(S)_PROXY`. |
| Edit the active definition in `models.json` or rotate credentials in `auth.json` | Run `/reload` or `/reload models`. Check the model, source and CLI overrides with `/reload status`. |
| Add a model or switch providers | Run `/model --list` to refresh the catalog, then `/model provider/id` to select a model. |
| Change the launch default | Run `zpi models set-default provider/id` or `zpi init` in a separate terminal. Use `/model provider/id` to switch an existing session. A resumed session can restore its saved model. |
| Edit `settings.json` or change environment variables externally | Start a new process with the updated environment. Running sessions keep their startup settings. `/new` starts a conversation with the current model. |

Check the active model with `/settings`. Use `zpi doctor` in a separate terminal to check the configuration a new process would load. CLI flags such as `--endpoint`, `--models-file` and `--api-key` can affect model selection and credentials throughout a session. Verify the endpoint before sending a prompt.

### Reload the current model

In the TUI or an ACP session, `/reload` rereads the current provider and literal model ID. It applies the resolved endpoint, credentials, headers, API, token limits, pricing and sampling options to the next request. A level set with `/thinking` or `--thinking` stays in effect. Otherwise, a model's updated default can take effect subject to the existing settings and model suffix. Conversations and usage totals survive the change.

- In the TUI, repeated reloads during a turn run once after the entire turn finishes, before the next prompt. A separate `/model` or `/thinking` change can still take effect between tool calls. In ACP, send the command between turns.
- A background subagent that has already started using a model keeps its original endpoint and credentials until it finishes. Stop outstanding tasks if the old credentials must no longer be used. Revoke compromised keys at the provider.
- `/reload status` reads only the in-memory state. It shows the configuration source and whether a reload is pending. It omits endpoint URLs and credential values.
- If reading, validating or persisting the active selection fails, the previous configuration stays in use. Fix the file and retry before sending sensitive prompts. A successful reload confirms local configuration resolution. It does not test provider connectivity or validate the key with a model request.
- Removing a stored key can leave another source active. Check CLI overrides, environment variables and model-specific credentials. If a login or logout is saved but the refresh fails, restart or retry `/reload` before continuing.
- `/reload` keeps the startup settings, environment, permissions, sandbox, project trust, plugins, skills and MCP servers unchanged. Use a fresh process for those changes.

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

  // Tiered model routing & provider fallbacks
  "routing": {
    "compaction": "deepseek/deepseek-flash",
    "subagent": "anthropic/claude-haiku-4-5",
    "subagentReadOnly": "ollama/qwen3-coder:low",
    "fallbacks": ["openrouter/anthropic/claude-sonnet-4-5"]
  },

  // Plugins & extra skill directories
  "plugins": [
    "~/.zpi/agent/plugins/lsp",
    "~/.zpi/agent/plugins/memory"
  ],
  "skillPaths": [
    "~/shared-skills"
  ],
  "skills": {
    "promptMode": "auto",
    "tieredThreshold": 16,
    "maxDescriptionBytes": 200,
    "pinned": [],
    "disabled": [],
    "discoverExternal": true
  },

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
  "promptCache": {
    "enabled": true,
    "ttl": "5m",
    "retention": null
  },
  "observationMasking": {
    "enabled": true,
    "keepRecentToolResults": 6,
    "batchStep": 16,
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

### Custom Models & Routing (`models.json`)

Custom provider entries in `~/.zpi/agent/models.json` accept the following optional fields at provider, `models[]`, and `modelOverrides` level. Later layers override earlier ones (provider → model → override); object-valued `extra_body` (max nesting depth 32) and `reasoningEffortAliases` merge recursively, while arrays and scalars replace.

**`ZPI_MODELS_JSON` (environment provider injection).** Set `ZPI_MODELS_JSON` to a JSON string with the same `{"providers": {...}}` schema as `models.json` (max **4 MiB**; `apiKey` and header values may use `$NAME` / `${NAME}` environment interpolation, so secrets need not be written to disk). When a models file is also present (`--models-file` > `ZPI_MODELS_FILE` > `PI_CODING_AGENT_DIR/models.json` > `~/.zpi/agent/models.json`), differently named providers from both sources coexist, while a same-name provider in `ZPI_MODELS_JSON` **replaces the entire file provider entry** (fields, credentials, headers, and `models[]` are never merged across sources, preventing env-supplied endpoints from inheriting file credentials). Provider `baseUrl` values must be `http(s)` URLs without query or fragment suffixes, and provider/model identifiers reject control and BiDi characters. Zpi never writes `ZPI_MODELS_JSON` back to disk. Invalid JSON, a wrong shape, or a value over 4 MiB fails startup with `InvalidModelsEnvJson` or `ModelsEnvJsonTooLarge`; diagnostics name the variable and never print its value or resolved credentials. `zpi models list`, `zpi doctor`, and ACP `session/new` model choices all see the injected providers.

| Key | Type | Description |
| --- | --- | --- |
| `temperature` | `number` | Sampling temperature from `0` to `2`. Sent for OpenAI Chat Completions providers. |
| `topP` | `number` | Nucleus sampling `top_p` from `0` to `1`. Sent for OpenAI Chat Completions providers. |
| `defaultThinkingLevel` | `string` | Default reasoning level (`off`, `minimal`, `low`, `medium`, `high`, `xhigh`, `max`) when neither CLI/session nor `settings.json` selects one. |
| `reasoningEffortAliases` | `Record<string, string \| null>` | Maps Zpi thinking levels to wire `reasoning_effort` values for OpenAI Chat Completions. A `null` value clears an inherited alias; without an `off` alias, `off` omits `reasoning_effort`. |
| `extra_body` | `object` | Additional OpenAI Chat Completions request fields merged after Zpi-managed fields (max nesting depth 32). Managed keys (`model`, `messages`, `stream`, `stream_options`, `store`, `max_tokens`, `max_completion_tokens`, `temperature`, `top_p`, `reasoning_effort`, `tools`, `tool_choice`, `functions`, `function_call`) are ignored case-insensitively if present. |

Example with OpenRouter upstream pinning and reasoning-effort aliases:

```jsonc
{
  "providers": {
    "or-deepseek": {
      "api": "openai-completions",
      "baseUrl": "https://openrouter.ai/api/v1",
      "apiKey": "$OPENROUTER_API_KEY",
      "temperature": 0.2,
      "topP": 1,
      "defaultThinkingLevel": "max",
      "reasoningEffortAliases": {
        "off": "none", "minimal": "low", "low": "low", "medium": "high",
        "high": "high", "xhigh": "max", "max": "max"
      },
      "extra_body": { "provider": { "only": ["deepseek"], "allow_fallbacks": false } },
      "models": [{ "id": "deepseek/deepseek-chat" }]
    }
  }
}
```

### Tools, Plugins & Hooks

| Key | Type | Default | Description |
| --- | --- | --- | --- |
| `defaultTools` | `string[]` | `null` | Tool selection patterns/deltas applied before CLI `--tools` / `--exclude-tools` (e.g. `["-subagent"]` or `["read", "grep", "find"]`). |
| `shell` | `string` | `"auto"` | Windows agent shell selection. `"auto"` prefers PowerShell 7 and then Git Bash. `"pwsh"` and `"git-bash"` require that shell. Overridden by `--shell`. Windows PowerShell 5.1 and CMD are excluded as agent shells. |
| `plugins` | `string[]` | `[]` | Up to 8 local plugin manifest/directory paths (`~/` and paths relative to `settings.json` are supported). Managed by `zpi plugin install\|add\|remove`; skipped per run with `--no-plugins`. ACP always ignores this list. Use [`--mode acp --plugin PATH`](../packages/zpi-acp-sdk/README.md) for each trusted Worker. |
| `skillPaths` | `string[]` | `[]` | Up to 32 additional `SKILL.md` directories or files (`~/` and paths relative to `settings.json` are supported), loaded alongside `~/.agents/skills`, `~/.zpi/agent/skills`, `~/.claude/skills`, `~/.codex/skills`, and `~/.opencode/skills`. Skipped with `--no-skills`. |
| `skills` | `object` | `{}` | Controls tiered skill prompt disclosure (`L0` / `L1` / `L2`), description truncation, pinned/disabled skills, and external root scanning. See [Tiered Skill Disclosure (`skills`)](#tiered-skill-disclosure-skills). |
| `hooks` | `object` | `{}` | Local shell lifecycle hooks with optional arrays `preToolUse`, `postToolUse`, and `stop` (max 16 rules per event). Each rule accepts `{ "command": "...", "matcher": "*", "timeoutMs": 10000, "validate": false }` (`timeoutMs`: `100`–`60000`). `hooks.maxStopRetries` (`0`–`3`, default `1`) bounds opt-in `stop` validation retries. |

#### Tiered Skill Disclosure (`skills`)

When many `SKILL.md` files are installed across user directories, injecting every full XML entry into the system prompt consumes tokens on every turn. Zpi automatically switches from full disclosure to tiered disclosure (`L0` / `L1` / `L2`) once visible skills exceed `tieredThreshold`:

- **`full`** (default when visible skills `<= tieredThreshold`): injects `<skill>` XML entries for all visible skills (truncating long descriptions at `maxDescriptionBytes`). `skill_search` is **not** registered (zero extra tool schema tokens).
- **`tiered`** (automatic in `"auto"` when visible skills `> tieredThreshold`, or always when `"promptMode": "tiered"`):
  - **Hot skills** (`pinned`, trusted `project:*` skills, and CLI `--skill` explicit skills) keep full `<skill>` XML entries with description and `SKILL.md` path (**L1**).
  - **Cold skills** (remaining user skills) appear only as a compact comma-separated name index inside `<other_skills>` (**L0**).
  - The built-in read-only `skill_search` tool is enabled automatically (including in Plan Mode and Read-Only Mode) so the model can query cold skills on demand to fetch their description and path (**L1**), then load `SKILL.md` with `read` (**L2**).
- **`off`**: omits `<available_skills>` from the system prompt and does not register `skill_search`; manual `/skill:<name>` expansion still works.

| Key | Type | Default | Description |
| --- | --- | --- | --- |
| `skills.promptMode` | `string` | `"auto"` | `"auto"` (switches to tiered above `tieredThreshold`), `"full"`, `"tiered"`, or `"off"`. |
| `skills.tieredThreshold` | `integer` | `16` | Visible skill count above which `"auto"` activates tiered mode (`1`–`256`). |
| `skills.maxDescriptionBytes` | `integer` | `200` | UTF-8-safe byte cap for each `<description>` emitted into the system prompt (`32`–`1024`). |
| `skills.pinned` | `string[]` | `[]` | Up to 64 skill names always kept in the hot `<skill>` tier during tiered disclosure. |
| `skills.disabled` | `string[]` | `[]` | Up to 256 skill names hidden from the system prompt and `skill_search` (still invocable manually with `/skill:<name>`). |
| `skills.discoverExternal` | `boolean` | `true` | Scan `~/.claude/skills`, `~/.codex/skills`, and `~/.opencode/skills` in addition to `~/.agents/skills`, `~/.zpi/agent/skills`, and `skillPaths`. Set `false` to skip external ecosystems. |

### Tiered Model Routing & Fallbacks (`routing`)

Never read from untrusted project `.zpi/agent/settings.json`. Each model spec uses `"<provider>/<modelId>"` (with optional `:<thinking>` suffix):

| Key | Type | Default | Description |
| --- | --- | --- | --- |
| `routing.compaction` | `string \| null` | `null` | Model used for `/compact`, automatic context compaction, and `/tree --summary` (falls back gracefully to the primary model on error). |
| `routing.subagent` | `string \| null` | `null` | Default model for `subagent` tasks when a task does not specify `model`. |
| `routing.subagentReadOnly` | `string \| null` | `null` | Optional lighter/cheaper model tier specifically for `readOnly: true` subagent tasks (takes precedence over `routing.subagent`; overridden by explicit `task.model`). |
| `routing.fallbacks` | `string[]` | `[]` | Up to 8 ordered fallback model specs tried automatically when the primary model exhausts retries on transient rate-limit / 5xx / network errors before emitting any output. |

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
| `sessionDir` | `string` | `sessions/` in the active profile | Directory for persisted JSONL sessions. Overridden by `PI_CODING_AGENT_SESSION_DIR` or `--session-dir`. |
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

#### `promptCache`

| Key | Type | Default | Description |
| --- | --- | --- | --- |
| `promptCache` | `boolean \| object` | `{ "enabled": true, "ttl": "5m", "retention": null }` | Controls provider prompt caching. Set `false` to disable Anthropic `cache_control` breakpoints and OpenAI `prompt_cache_key` / `prompt_cache_retention` fields (including suppressing them from `extra_body`). One-shot compaction and branch summaries always disable caching automatically. |
| `promptCache.enabled` | `boolean` | `true` | Enables Anthropic ephemeral breakpoints (including static/dynamic system prompt splitting) and session-stable OpenAI `prompt_cache_key` routing. |
| `promptCache.ttl` | `string` | `"5m"` | Anthropic ephemeral cache TTL: `"5m"` (or `"default"`, omits `ttl` for maximum relay compatibility; 1.25× write rate) or `"1h"` (emits `cache_control.ttl = "1h"` for longer idle windows; billed by Anthropic at 2.0× base input write rate, tracked in `/cost` and `--max-cost`). |
| `promptCache.retention` | `string \| null` | `null` | Optional OpenAI prompt cache retention policy: `null` / `"default"` (omitted), `"in_memory"`, or `"24h"`. Automatically enabled only on official `https://api.openai.com` endpoints with compatible models (`gpt-5*`, `gpt-4.1*`), omitted on Codex backends, and configurable per-provider/model in `models.json` via `compat.supportsPromptCacheKey` and `compat.supportsPromptCacheRetention`. |

#### `observationMasking`

| Key | Type | Default | Description |
| --- | --- | --- | --- |
| `observationMasking.enabled` | `boolean` | `true` | Fold bulky older `tool_result` outputs and prune older multimodal images in outbound provider requests while keeping persisted transcripts intact. |
| `observationMasking.keepRecentToolResults` | `integer` | `6` | Number of most recent tool results kept unmasked (`0`–`256`). |
| `observationMasking.batchStep` | `integer` | `16` | Quantizes the text masking cutoff down to multiples of `batchStep` (`0`–`256`) so the outbound message prefix stays append-only between batches instead of busting provider KV prompt caches every turn. Set to `1` (or `0`) for per-turn sliding masking. |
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

## Custom System Prompt (`SYSTEM.md` & `APPEND_SYSTEM.md`)

You can customize Zpi's default system prompt globally without passing CLI flags on every run by placing Markdown files in your active profile directory (`~/.zpi/agent/` on Stable, `~/.zpi/nightly/` on Nightly, or `$PI_CODING_AGENT_DIR`):

- **`SYSTEM.md`**: Replaces Zpi's built-in default system prompt (useful for tailoring overall behavior, memory conventions, or compact skill/tool usage instructions). Zpi's built-in default prompt is:
  > `You are a coding assistant. Use the available tools when needed. Read files before editing. Tool paths resolve from the working directory; do not assume a sandbox. Report results truthfully and concisely.`
  (On Windows, Zpi also appends a one-line note naming the active `bash` shell.)
- **`APPEND_SYSTEM.md`**: Appends persistent instructions after the base system prompt (whether built-in or from `SYSTEM.md`), without having to copy the default prompt.

Precedence and behavior:
- **New sessions**: `SYSTEM.md` (if non-empty) replaces the built-in default; `APPEND_SYSTEM.md` (if non-empty) appends after it; CLI `--append-system-prompt`, discovered skills (`--no-skills` to disable), and opt-in project context (`AGENTS.md` / `CLAUDE.md`) append after that. Deleting or emptying `SYSTEM.md` (or `APPEND_SYSTEM.md`) immediately restores Zpi's built-in default on new sessions.
- **Explicit CLI override**: Passing `--system-prompt TEXT_OR_PATH` replaces both `SYSTEM.md` and `APPEND_SYSTEM.md` for that invocation. Pass `--system-prompt ""` to reset to Zpi's built-in default prompt.
- **Resumed sessions**: Existing sessions keep the system prompt persisted in their transcript (so `APPEND_SYSTEM.md` is not duplicated across `-c` / `--session` resumes).
- **Security & limits**: Only read from the user's active profile directory — never auto-discovered from untrusted project workspaces. Files must be regular UTF-8 files (BOM is stripped; empty files are ignored), up to **1 MiB** total. Run `zpi doctor` to verify whether Zpi detected your `SYSTEM.md` / `APPEND_SYSTEM.md`.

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
