# Zpi agent harness evaluation — 2026-11-29

Status: same-host evaluation snapshot for `zpi 0.2.0`. This is a usability, generality, performance and TUI review relative to other coding-agent harnesses. It is not a compatibility guarantee, a performance guarantee, or a security audit.

Scope: working tree at the `v0.2.0` line plus the local fixes listed in "Changes made during this evaluation"; macOS arm64, Zig 0.17.0, Node 24.22.1, Python 3.9.6. Local comparisons used pi `1.6.0` and opencode `2.4.2`, both installed on the same host with the same provider/model (`vive/deepseek/deepseek-flash`). Codex CLI and Claude Code were **not** installed; their rows are documentation-based, not same-host measurements.

## TL;DR

Since the 2026-11-27 review, Zpi closed almost every P0 daily-use blocker. `zpi doctor`, `zpi auth|models|mcp`, project context files, OS sandboxing (macOS Seatbelt / Linux Landlock / bwrap), capability authorization with a redacted audit log, `web_search`, Gemini, MCP HTTP/SSE/OAuth, and a far richer TUI are all present and were verified working in live tests.

What is genuinely strong:

- **Performance is still best-in-class.** 2.5 ms startup, 2.2 MiB RSS, 13.7 ms resume of 8,192 messages (CLI) / 47 ms fullscreen TUI restore, 0.84 ms submit-to-first-text, 2.3 ms compaction.
- **The security model is real, not a draft.** Writing outside the workspace under `--sandbox workspace-write` returned `Operation not permitted`; secure mode denied a read without a grant and recorded a redacted JSONL audit event; `--allow-capability filesystem.read` re-enabled it and logged `allow`.
- **The TUI is competitive.** Tool-call panels, spinner, token/context status line, slash autocomplete with descriptions and pagination, `/cost` and `/context` breakdowns that are more detailed than pi's.

What still holds it back from being a drop-in daily driver for every workflow:

1. **`subagent` is opt-in only.** Parallel subagents are a headline feature but the model does not see the tool by default (`--tools +subagent` required). A first-run user asking for parallel delegation gets "that tool isn't available".
2. **pi session import rejects signed thinking content.** Real pi sessions that contain Gemini `thoughtSignature` / `textSignature` blocks fail with `UnsupportedPiSessionContent`; sessions above 32 MiB fail with `PiSessionTooLarge` (both now carry an actionable hint, see below).
3. **Regular (native-scrollback) TUI restore is slow:** ~948 ms for 8,192 messages vs 47 ms fullscreen. Fullscreen is now the default, so this only bites users who opt into regular mode.
4. **Generality gaps remain:** no Windows, no Bedrock, RPC still experimental, no IDE/ACP bridge.

Previously listed as a P0, **opaque default errors are now fixed**: every error with an entry in the hint table prints its one-line hint by default (the error-name line is still first). See "Changes made during this evaluation".

Recommended positioning is unchanged: Zpi is the fastest, smallest, most hackable **native** agent runtime with a now-credible security model, and a practical pi-compatible runtime. It is not yet a universal replacement for the Claude Code / Codex ecosystem, and it should not try to be.

## Changes made during this evaluation

The user hit `zpi: TurnLimitExceeded` twice on long multi-step tasks. Root cause: the agent's per-prompt turn cap was hard-coded to 32 with no override and no diagnostic. Fixes applied and verified:

- **`--max-turns N`** (range 1..10000, default 32) added in `src/cli/args.zig`, threaded through `harness.Options.max_turns` and applied at all four `Agent.init` sites in `src/harness.zig` (initial, resume, continue, tree-branch). A 40-file sequential task that previously aborted at 32 turns now completes with `--max-turns 60`; the override was confirmed to take effect on a resumed session too.
- **Actionable hint for `TurnLimitExceeded`** and `InvalidMaxTurns` added to `src/cli/error_hint.zig`.
- **Duplicate `--help` lines removed** in `src/main.zig` (`--enable-project-context` / `--no-context-files` were printed twice, and a stray `doctor` line sat mid-option-list).
- **Regression test** added in `src/cli/args.zig` for `--max-turns` parsing (valid, inline `=`, default null, zero/too-big/non-numeric → `InvalidMaxTurns`, missing value → `MissingValue`).
- **Error hints are now shown by default.** `error_hint.report` prints the one-line hint for any error in the table without needing `--verbose`; `--verbose` still adds the build-metadata block. The error-name line remains first (`zpi: <ErrorName>`), preserving prefix-based assertions and the scriptable contract.
- **New hints for pi-import failures:** `PiSessionTooLarge` (32 MiB bound), `TooManyPiSessionEntries` (100k bound), `SessionRecordTooLarge`, `TooManyPiToolCalls`, `PiSessionNotRegularFile`, `UnsupportedPiSessionContent` (signed/encrypted thinking), `UnsupportedPiSessionVersion`.
- The four exact-stderr assertions in `scripts/test-cli.py` that assumed a single error line were relaxed to `startswith('zpi: <ErrorName>\n')`; the secure-mode diagnostics check now also asserts the hint text is present.

`zig build test` is green; `cli-tests` went from 10 → 11 tests. All integration suites re-run green after the change.

## What was tested

### Automated checks (all pass, `zpi 0.2.0`, ReleaseSafe)

| Check | Result |
| --- | --- |
| `zig build test` | Pass (all unit suites, `cli-tests` 11/11) |
| `python3 scripts/test-cli.py` | Pass (write/edit/read/bash/grep/find/ls, OpenAI + Anthropic loops, session reload, pi v3 import, PTY, Skills, MCP stdio) |
| `python3 scripts/test-rpc.py` | Pass (framing, state, streaming, abort, EOF, grant lifetimes, audit) |
| `python3 scripts/test-context-budget.py` | Pass (84 recalculated budgets across three APIs) |
| `python3 scripts/test-usability-upgrades.py` | Pass |
| `python3 scripts/test-connectivity-extensibility.py` | Pass |
| `python3 scripts/test-ts-host.py <real pi SDK>` | Pass (hello/input-transform, SDK imports, tool gates, errors, progress, cancel, shutdown) |
| `zig fmt --check` on edited files | Pass |

Repository size at review: ~41.2k lines of Zig across 84 files, 312 inline test declarations, and a 5,284-line CLI integration suite.

### Live tasks (real provider, `vive/deepseek/deepseek-flash`)

| Task | Result | Wall time |
| --- | --- | --- |
| Read `hello.txt`, change to `hello zpi`, `cat` to confirm | Correct | 3.6 s |
| Run `calc.py`, observe wrong output, fix bug, rerun | Correctly printed `42` | 4.1 s |
| Three parallel `read` calls in one turn | 3 distinct calls, contiguous indices 0/1/2, args reassembled, combined answer | — |
| 40-file strict one-read-per-turn task | Aborts at 32 by default; completes with `--max-turns 60` | 41 s |
| Session create + `-c` resume remembering a number | Read-it-back = `7` | Normal |
| Import a real worker session | 3.7 KB session rejected over Gemini signatures (see findings) | — |
| MCP stdio echo server via `--mcp-stdio` | Handshake, `tools/list`, `tools/call` → `ECHO:hello mcp` | — |
| Two parallel subagents (`--tools +subagent`) | Both children completed correctly | 4.8 s |
| Live TUI turn + `/cost` + `/context` | Tool panel, spinner, token footer; cost and context breakdowns rendered | — |

## Performance

### Startup and memory

| Tool | `--version` p50 / p95 | Peak RSS |
| --- | ---: | ---: |
| **Zpi 0.2.0 ReleaseSafe** | **2.53 ms / 3.08 ms** | **2.18 MiB** |
| pi 1.6.0 | 115.95 ms / 133.13 ms | 120.5 MiB |

Zpi stays ~46x faster to start and ~55x lighter in memory.

### Agent loop / session (ReleaseSafe, local loopback + real provider)

| Workload | Zpi |
| --- | ---: |
| Resume 128 messages (CLI) | 4.07 ms p50 |
| Resume 8,192 messages (CLI) | 13.67 ms p50 |
| Fullscreen TUI restore 8,192 msgs (2.29 MB) | 47.5 ms p50, 16.1 MB RSS, 2.1 KB PTY output |
| Regular TUI restore 8,192 msgs | 948 ms p50 (native-scrollback tradeoff) |
| Submit-to-first-text (TUI) | 0.84 ms p50 |
| Stream completion | 13.9 ms p50 |
| Compaction | 2.3 ms p50 |

### End-to-end prompt (same provider/model, real network)

| Tool | p50 (5 runs) |
| --- | ---: |
| **Zpi** | **0.54–0.88 s** |
| pi | 2.06–2.41 s |

Model/network latency dominates, but the harness-side fixed overhead (process start + RPC) is where the ~3.5x difference lives.

## Dimension assessment

Scores are subjective, relative to other current harnesses, and reflect the state after this review's fixes.

| Dimension | Score | Assessment |
| --- | ---: | --- |
| Performance | **5/5** | Best-in-class startup, memory, restore, tool round trip; only regular-mode restore is slow |
| Core functionality | **4.5/5** | Loop, tools, sessions, images, subagents, MCP, TS extensions, compaction, tree, background tasks all work |
| Daily-use maturity | **3.5/5** | Was 2.5; `doctor`/`auth`/`models`/`mcp`, project context, sandbox, and default error hints are in. Subagent discoverability is the remaining gap |
| Ease of use | **4/5** | Strong help/doctor/TUI and now actionable errors by default; first-run flow is good but subagent needs a flag |
| Generality | **3.5/5** | Was 2.5; Gemini, OAuth, MCP HTTP/SSE/OAuth, web_search added. Still no Windows/Bedrock, RPC experimental |
| Safety | **4/5** | Was 1.5; real OS sandbox + capability grants + audit log, verified. Approval UX in headless flows is thinner than Claude Code hooks |
| Ecosystem/integration | **2.5/5** | No package manager, IDE/ACP, or stable plugin ABI; pi session import is partial |
| Engineering quality | **4.5/5** | 312 inline tests + 5.3k-line integration suite + TS-host tests; honest docs; clean fmt |
| Maturity | **3/5** | `0.2.0`, still labels itself experimental, but behavior is far more predictable than at 0.1.2 |

## Comparison

| Dimension | Zpi 0.2.0 | pi 1.6.0 | opencode 2.4.2 | Codex CLI | Claude Code |
| --- | --- | --- | --- | --- | --- |
| Runtime/distribution | Zig single binary, ~3.4 MB | Node; npm | Client/server; brew/npm | Rust; npm/brew | Node; npm |
| Startup / memory | **2.5 ms / 2.2 MiB** | 116 ms / 120 MiB | ~38 ms / — | Not measured | Not measured |
| Provider/auth | OpenAI Chat/Responses, Anthropic, Gemini; API key + OAuth | Broad; OAuth | Broad; auth | OpenAI/ChatGPT | Anthropic/Claude |
| Project context | AGENTS.md/CLAUDE.md (opt-in) | AGENTS.md/CLAUDE.md | AGENTS.md | AGENTS.md | CLAUDE.md |
| Permissions/sandbox | **Seatbelt/Landlock/bwrap + capability grants + audit** | Project trust; no OS sandbox | Permission prompts | OS sandbox + approvals | Permission modes/hooks |
| MCP | stdio/HTTP/SSE/OAuth + `mcp.json` + login | stdio/HTTP/OAuth | MCP | MCP | MCP |
| Extensions | pi TS host (real SDK verified) + native ABI | Rich TS/packages | Plugins | Skills/MCP/cloud | Plugins/hooks/skills |
| Subagents | **Working, 4 parallel — opt-in (`+subagent`)** | Extension/package | Agents | Cloud/limited | Strong |
| Web search | **Native + zero-config Exa** | Extension/package | Config-dependent | Yes | Yes |
| IDE/protocol | Experimental RPC; `--mode json` events | RPC/SDK | ACP/server | IDE/exec | IDE/stream-json |
| Windows | **No** | Yes | Yes | Yes | Yes |
| Maturity | 0.2.0 experimental | 1.6.0 | 2.4.2 | 0.167.x | 2.1.332 |

## Findings

### P0 — remaining daily-use blockers

1. **`subagent` is invisible to the model by default.**
   - `isDefaultBuiltin` omits `subagent`; README documents opt-in via `--tools +subagent`.
   - A first-run user asking for parallel delegation is told the tool doesn't exist.
   - If opt-in is intentional (it is: recursive delegation risk), make it discoverable in the TUI `[Tools]` line and in `doctor` ("subagent: available with --tools +subagent"), and mention it in `--help`/first-run text.

2. **pi session import is partial.**
   - Real pi sessions containing Gemini `thoughtSignature` / `textSignature` blocks → `UnsupportedPiSessionContent`.
   - Sessions > 32 MiB → `PiSessionTooLarge`; > 100k entries → `TooManyPiSessionEntries`.
   - The bounds are defensible safety limits, and (after this review's fix) each now prints a hint naming the bound or block type, so users can act on it.

Resolved during this review: error hints are no longer `--verbose`-gated, and the most common failures (`HttpRequestFailed`, `FileNotFound`, `InvalidModelsConfig`, `UnknownOption`, `MissingValue`, and the pi-import rejections) now print an actionable hint by default.

### P1 — generality / polish

4. **Regular-mode TUI restore is slow (948 ms for 8,192 messages).** Fullscreen (default) is 47 ms. Document the tradeoff prominently and consider a "restore last N" option for regular mode.
5. **Generality:** no Windows, no Bedrock; RPC is `experimental`; no ACP/IDE bridge; no package manager / plugin registry.
6. **Subagent shared-filesystem caveat** is documented in `docs/security.md` but worth surfacing in the tool description so the model doesn't assume isolation.

## Recommendations

### If only three things are done

1. **Surface `subagent` everywhere it's discoverable** (doctor, TUI tool line, help, first-run) while keeping it opt-in.
2. **Add a `doctor` line for `subagent`** so "is delegation available?" is a one-command answer.
3. **Decide on Windows** (support or explicit non-goal) — it is the largest remaining cross-cutting gap.

### P2 longer term

- Windows support or an explicit non-goal.
- Stable RPC schema + `zpi exec --json` + ACP server for IDE integration.
- Package manager / plugin registry and a stable native plugin ABI.
- Regular-mode incremental restore that keeps native scrollback without re-streaming the whole history.

## Caveats

- Codex CLI and Claude Code were not installed; their rows are documentation-based.
- `bench-cli.py` and `bench-rpc.py` could not run end-to-end on this host: `bench-rpc` requires `rpi` (not installed), and `bench-cli`'s synthetic 8,192-message session triggers a compaction/summarization request that its fixed provider rejects — this is a **bench-script vs. current-compaction mismatch, pre-existing on clean HEAD and unrelated to the changes in this review**. The resume numbers above were measured with a purpose-built loopback provider instead.
- End-to-end wall-clock comparisons use one provider/model and real network latency; treat them as indicative, not a benchmark contract.
- Scores are subjective and intended to guide priorities, not to rank projects absolutely.
- The security tests confirm the *mechanism* (deny/allow + audit) works; they are not a security audit of the sandbox backends.
