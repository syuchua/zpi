# Context Mode, Code Mode & Token/Cache Analytics

Zpi `v0.5.0` introduces three tightly integrated primitives for keeping long coding sessions fast, accurate, and cost-efficient without external Node/Python MCP sidecars.

---

## 1. Context Mode (`context_search` / `context_read`)

Large tool outputs (`bash` build/test logs, big `grep` results, long files, `web_fetch` pages, `code_exec` dumps, or MCP tool payloads) normally either flood the context window or get blindly truncated so critical middle lines are lost.

With **Context Mode**, Zpi automatically indexes bulky tool outputs in a fast, session-scoped pure-Zig store with an `O(1)` line-offset table and BM25 + substring search engine:

- **Compact Digest**: Instead of injecting 30–50 KiB verbatim, the model receives a ~2 KiB structured digest containing:
  - Entry handle (`ctx_1`, `ctx_2`, …), raw byte/line/token counts
  - Up to 5 extracted diagnostic/error signal lines (`error:`, `FAIL`, `panic:`, `Traceback`, `Exception:`, etc.) with exact line numbers
  - UTF-8-safe head and tail previews
- **On-Demand Retrieval**:
  - `context_search(query, id?, limit?, contextLines?)` — BM25 + exact substring search (supports code identifiers, hex/error codes, and CJK) across one or all indexed outputs in the session.
  - `context_read(id?, startLine?, limit?)` — Paginate exact numbered lines from any `ctx_N` entry, or omit `id` to list all indexed outputs.

### Modes & Live Controls

| Mode | Threshold | Behavior |
| --- | --- | --- |
| `auto` (default) | 16 KiB (`~4.5k` tokens) | Keeps small/medium outputs verbatim; automatically indexes bulky outputs |
| `on` | 4 KiB (`~1.1k` tokens) | Aggressively indexes medium and large tool outputs for maximum token savings |
| `off` | — | Disables Context Mode indexing |

Switch live inside the TUI:
- `/context` — Context breakdown, Context Mode status, observation masking, and top tool token consumers
- `/context mode <auto|on|off>` — Change mode immediately
- `/context list` — Inspect indexed `ctx_N` entries and byte/token savings
- `/context clear` — Clear the session index

Configure persistently in `~/.zpi/agent/settings.json` (see [docs/settings.md](settings.md)).

---

## 2. Code Mode (`code_exec`)

When a task requires scanning dozens of files, filtering large datasets, or chaining multiple read-only / Context Mode / MCP tool calls, round-tripping raw intermediate outputs through the LLM wastes both tokens and turns.

**Code Mode** provides the built-in `code_exec` tool to execute short **Python 3**, **JavaScript (Node.js)**, or **POSIX shell** scripts directly inside Zpi's active **OS sandbox** (Seatbelt / Landlock / `bwrap`):

```python
import zpi

# Programmatically invoke allowed Zpi & MCP tools inside one turn
matches = zpi.call("grep", pattern="TODO", path="src")
ctx = zpi.call("context_search", query="AES_GCM")
print(f"TODOs: {len(matches.splitlines())}, matches found: {'yes' if ctx else 'no'}")
```

In JavaScript (`language: "javascript"`), `zpi` is pre-bound with `zpi.listTools()` and `zpi.call(name, args)`.

### Zero-Socket Sandbox Security

- **Works with `sandboxNetwork: "off"`**: The `zpi` bridge uses a per-invocation 64-bit random-nonce stdio framing channel—no listening TCP ports, no Unix sockets, no sandbox network exceptions.
- **Strict Tool Allowlist & Policy Enforcement**: Scripts can only bridge read-only tools (`read`, `grep`, `find`, `ls`, `context_search`, `context_read`, `get_content`) and authorized MCP tools (`source == .mcp`). Recursive `code_exec`, `bash`, `write`, `edit`, and `subagent` are blocked on the bridge. Every bridged call passes through Zpi's JSON schema validation, security policy authorization, shell hook gates, and audit log (capped at 64 calls per execution).
- **Composable with Context Mode**: If a script's stdout still exceeds the Context Mode threshold, it is automatically indexed as `ctx_N`.

---

## 3. Token, Prompt Cache & Cost Analytics (`/cost` · `/stats`)

Run `/cost` or `/stats` at any time (and view live badges in the TUI footer):

- **Provider-Accurate Cost Math**: Distinguishes Anthropic's additive `input_tokens + cache_read + cache_write` billing from OpenAI & Gemini where `input_tokens` already includes cached tokens—eliminating double-counting.
- **Prompt Cache Hit Rate & Dollar Savings**: Displays exact cache hit percentage, gross cache-read savings, and net savings after cache-write surcharges.
- **Context Mode Savings**: Shows total indexed outputs, raw → digest byte reduction, estimated tokens saved, and estimated USD saved at the active model's input rate.
- **Per-Tool Context Breakdown**: Ranks the top tools consuming active conversation context tokens.
- **Live Footer Indicators**: Wide terminals display `↑in ↓out (XX% cache) · $cost` and a green `ctx -Xk` badge when Context Mode is saving tokens.
