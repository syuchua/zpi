# Zpi RPC completeness, ACP integration, and optimization backlog — 2026-11-29

Scope: working tree at `a1ff20d` plus the uncommitted RPC v1.1 work (`src/rpc.zig` +1000 lines, `docs/spec/zpi-rpc-v1.md`, `rpc-v1.schema.json`, `scripts/test-rpc-client.mjs`), `zpi 0.2.1`. macOS arm64, Zig 0.17.0, Node 24.22.1. Questions answered: (1) how complete is RPC today, (2) can it be plugged into other processes via RPC **and** via ACP, (3) what else is worth optimizing.

## TL;DR

- **RPC is now genuinely complete for editor/bridge integration.** v1.1 exposes 17 commands (control, inspection, session management, steering, images, interactive approval) and 15 event types, with capability negotiation, a checked-in JSON Schema, and two reference clients (Python black-box + Node). All verified green on this host.
- **RPC is a complete *transport*, but it is not ACP.** ACP is a different protocol (JSON-RPC 2.0 with `session/new`, `session/prompt`, `session/update`, `session/request_permission`, `fs/*`). Zpi does not speak ACP. Mapping from Zpi's RPC to ACP is **straightforward and low-risk** (every ACP turn concept already has a Zpi event), but it requires a **thin adapter**, not just a flag.
- **The one real architectural mismatch for ACP** is filesystem ownership: ACP assumes the *client* (IDE) owns `fs/read_text_file`/`fs/write_text_file` and the agent asks the client to do IO. Zpi owns the filesystem itself. A bridge must therefore advertise `fs.readTextFile=false`/`fs.writeTextFile=false` to the client and let Zpi use its own tools — which ACP permits — rather than routing IO through the editor.
- **Beyond RPC**, the highest-value optimizations are: regular-mode TUI restore (948 ms), subagent discoverability, a `zpi exec` one-shot + stable RPC versioning story, real-time `edit` diff visibility, and Herdr lifecycle reporting.

## RPC completeness (verified)

Live probe against `zpi --mode rpc` confirmed every command and event below responds correctly.

### Commands (17)

| Group | Commands | Status |
| --- | --- | --- |
| Handshake | `initialize` (capability negotiation) | ✅ |
| Turn control | `prompt` (text + images + `streamingBehavior: reject\|steer`), `abort`, `steer`, `approval_response` | ✅ |
| Live state | `get_state` (model, thinking, tools, mcp, security/sandbox mode, pending counts) | ✅ |
| Model/thinking | `get_models`, `set_model`, `set_thinking_level` | ✅ |
| Sessions | `new_session`, `resume_session`, `list_sessions`, `get_messages` | ✅ |
| Context | `compact`, `get_tree`, `switch_branch`, `get_stats` | ✅ |

### Events (15)

`turn_start`, `turn_end` (with `stopReason` + `usage`), `agent_settled`, `provider_event` (carries `text_delta`, `thinking_delta`, `usage`, `done`), `message_end`, `tool_execution_start/update/end`, `approval_request`, `auto_retry_start/end`, `compaction`, `extension_event`, `zpi_performance`, `error`.

### What's good

- **Capability negotiation** (`capabilities.approval/turnEvents/errorCodes`) with v1.0 wire compatibility when `initialize` is skipped.
- **Concurrency model is sound:** one worker owns harness mutation; the reader thread keeps serving `get_state`/`abort`/`steer`/`approval_response`, so approvals never deadlock on stdin.
- **Security is wired in:** approvals, grants, and denials land in the redacted audit log; `rpc.control` is authorized in secure mode.
- **Schema + two reference clients** are checked in and tested in CI.

### Verified green on this host

- `python3 scripts/test-rpc.py <bin>` → pass (v1.0 compat, initialize, live state, session controls, steering, images, approval roundtrip, schema).
- `node scripts/test-rpc-client.mjs <bin>` → pass (initialize, live state, tool args, interactive approval, turn usage).
- `zig build test` → pass.

### Gaps (not blockers for an editor bridge, but worth noting)

1. **`thinking` is only inside `provider_event`**, not a first-class `thinking_delta` event. A consumer that wants "reasoning vs answer" separation must unpack `provider_event.event`. Fine for a bridge; slightly awkward for simple SDKs.
2. **`abort` is a request, not a notification.** ACP uses a `session/cancel` *notification* (no response). A bridge can map it, but the return semantics differ (Zpi awaits worker settlement before responding).
3. **Single active turn.** Fine for ACP (one prompt per session at a time); a limitation for multi-agent multiplexing over one process.
4. **No `set_mode`/plan concept.** ACP's `session/set_mode` and `plan` updates have no Zpi equivalent; a bridge would advertise no modes and skip plan updates.
5. **Still labeled "experimental"** in `--help` even though it now has a schema and two clients. The label undersells it (see backlog).

## Can it integrate with other processes via RPC?

**Yes.** The stdio JSONL transport is a complete control surface. Any process that can spawn `zpi --mode rpc` and speak line-JSON can drive it: prompt, stream, steer, abort, approve tool calls, switch models, manage sessions and branches. Two reference clients already do exactly this. This is the right path for **custom integrations** (your own UI, CI orchestrator, IDE plugin you write yourself).

Caveat: it is **local stdio only** — no socket/WebSocket listener and no authentication. The spec explicitly says "treat the RPC peer as an authorized controller." Do not expose the pipes to untrusted clients.

## Can it integrate via ACP?

**Not today, but it is a close and low-risk adaptation.** Zpi does not implement ACP. ACP is JSON-RPC 2.0 (string/integer ids, `method`-based) whereas Zpi RPC is line-JSON with `type` commands and `id` strings. A bridge (separate small process or a `--mode acp` frontend) is required.

### Mapping table (ACP ← Zpi RPC)

| ACP | Zpi source | Effort |
| --- | --- | --- |
| `initialize` (negotiate capabilities) | `initialize` response `capabilities` | trivial; map `loadSession`, `promptCapabilities.image`, `mcpCapabilities.http/sse` |
| `session/new` → `sessionId` | `new_session` / session file path | trivial; session id = Zpi session file stem |
| `session/load` (resume) | `resume_session` + `get_messages` replay as `session/update` | small; replay history as `agent_message_chunk`/`tool_call` |
| `session/prompt` (ContentBlock[]) | `prompt` (join text blocks; images via `images`) | trivial |
| `session/update` `agent_message_chunk` | `provider_event.text_delta` | trivial |
| `session/update` `agent_thought_chunk` | `provider_event.thinking_delta` | trivial once unpacked |
| `session/update` `tool_call` / `tool_call_update` | `tool_execution_start/update/end` | small; map `id`,`name`,`arguments`→`rawInput`, result→`content` |
| `session/request_permission` | `approval_request` + `approval_response` | small; map `allow_once/allow_session/deny`→ACP options |
| `session/cancel` (notification) | `abort` (request) | trivial wrapper |
| prompt `stopReason` | `turn_end.stopReason` (`stop→end_turn`, `length→max_tokens`, `aborted→cancelled`, `tool_use→end_turn`) | trivial enum map |
| `fs/read_text_file` / `fs/write_text_file` | — | **advertise false**; let Zpi use its own tools |
| `terminal/*` | — | advertise false |
| `session/set_mode` / `plan` | — | omit |

### The one real design decision: filesystem ownership

ACP's model is "the editor owns the filesystem; the agent asks the client to read/write/run." Zpi's model is "the agent owns the filesystem; the editor is a thin UI." Both models are valid; ACP only *requires* the agent to support `ContentBlock::Text` and `ContentBlock::ResourceLink` in prompts and to fall back gracefully when the client advertises no `fs`/`terminal` capabilities.

So the recommended ACP bridge:

- Declare `agentCapabilities` with `loadSession: true`, `promptCapabilities.image: true`, `mcpCapabilities.http/sse` matching Zpi.
- Accept `ContentBlock::ResourceLink` but resolve it with Zpi's own `read` tool, not `fs/read_text_file`.
- Never call client `fs/*` or `terminal/*`; Zpi sandbox + capability grants already govern effects, which is *stronger* than ACP's permission roundtrip.

This means ACP integration is **~1 small module + an event translator**, not a rewrite. Estimated effort: a focused adapter (~600–900 lines) plus an ACP conformance test against a reference client (Zed's `acp` test harness or a hand-rolled one).

### Verdict

- RPC ↔ custom process: **ready today.**
- RPC → ACP: **feasible now with a thin bridge; not a flag.** Recommended as the next integration milestone because it unlocks Zed/Neovim/any-ACP editor with little new protocol surface.

## ACP adapter status (implemented)

`zpi --mode acp` ships an ACP v1 frontend (`src/acp.zig`, `scripts/test-acp.py`):

- Implemented: `initialize` (protocolVersion 1 negotiation and truthful capability advertisement), `session/new`, `session/load`, `session/prompt`, `session/cancel`, `session/update` for `agent_message_chunk`, `agent_thought_chunk`, `tool_call` and `tool_call_update`, and `session/request_permission` reverse calls in secure mode mapped to Zpi capability approvals (`allow_once`/`allow_always`/reject).
- Persistent ACP session IDs are stable Zpi session-file paths. `session/load` validates the session directory and requested workspace, restores the transcript across ACP process restarts, and replays text and tool updates. `loadSession` is not advertised with `--no-session`.
- Deliberately not advertised: client `fs/*` and `terminal/*` capabilities, images, MCP server overrides in `session/new`, and plans/modes. Zpi keeps filesystem and tool ownership; unknown sessions and workspace mismatches are rejected.
- Verified by a black-box fixture covering handshake, text/tool streaming, prompt reuse, ACP process restart, cross-process `session/load`, replayed history and error paths. The fixture is wired into CI.
- Zed 1.30.2's `agent_servers.zpi` configuration was updated to remove `--no-session`, and the configured binary was verified to negotiate ACP v1 and advertise `loadSession: true`. A fresh Zed-managed ACP thread was not confirmed end-to-end. Existing threads created by the earlier process-local implementation (`zpi-1`) cannot be loaded and must be replaced; new persistent threads receive stable session-path IDs.

## Herdr support

Herdr 0.9.5's built-in `agent start` kinds do not include Zpi, but its `pane.report_agent` API accepts a string agent name. A direct local probe with `agent="zpi"` made the active Zpi pane appear in `herdr agent list`; no Herdr kind registration or extension was required.

The interactive Zpi CLI now reports `agent="zpi"`, `idle`/`working`, the current session path, and resume argv over the inherited Herdr Unix socket when `HERDR_ENV=1`. It releases its reported agent entry on normal TUI exit. These reports are best-effort and are isolated from non-Herdr runs. `--no-session` reports no resumable path.

The ACP subprocess itself is not represented as a second Herdr agent: its lifecycle belongs to the Zed thread, while the interactive CLI reports the pane it actually occupies. The live Herdr session was left running during validation.

## Other optimization opportunities (beyond RPC)

Ordered by value-to-effort.

### P0 — cheap, high perceived value

0. **History replay has the edit diff; live TUI already renders it.** Static review found `writeDiffPreview` is wired from the live `.tool_end` handler and the new `tool_result` history path includes `details.diff`. Verify both fullscreen and regular modes remain covered by PTY tests when changing tool-card rendering.
1. **Fix the stale `compatibility-matrix.md` RPC row.** It still says RPC "supports bounded LF/CRLF JSONL commands `prompt`, `get_state`, and `abort` … other commands … remain unsupported." That contradicts the current 17-command v1.1 reality and the checked-in schema. One-line doc fix; prevents reviewers and integrators from under-crediting the work. **(done in this pass)**
2. **Drop the "experimental" label from `--mode rpc`** (or qualify it as "RPC v1.1, schema-backed"). It now has a schema, two reference clients, and CI coverage. Update `--help`, `main.zig` tagline where relevant, and `docs/spec/zpi-rpc-v1.md` header. **(done in this pass: help now reads "Serve JSONL RPC v1.1 (schema-backed)")**
3. **Promote `thinking_delta` to a first-class RPC event** alongside `text_delta`. It is already parsed; surfacing it removes `provider_event` unpacking from every consumer and makes ACP `agent_thought_chunk` mapping one line.

### P1 — integration & performance

4. **Add `--mode acp`** (or a separate `zpi-acp` bridge binary) per the mapping above. Highest-leverage next integration step.
5. **Regular-mode TUI restore (948 ms for 8,192 messages)** vs 47 ms fullscreen. Add a `--restore-last N` option, or render incrementally in chunks so native scrollback is preserved without re-streaming the whole history. This is the single largest remaining latency outlier.
6. **`zpi exec --json`** one-shot: a stable, documented, non-streaming command that runs one prompt and prints a machine-readable result object. Complements `--mode rpc` for scripts/CI that don't want a long-lived process.
7. **Stable RPC versioning story:** document a deprecation policy (v1.0 → v1.1 → v2.0) and keep `protocol_version` in every response so clients can branch. Currently `1.1` with v1.0 compat — formalize the contract.

### P2 — strategic

8. **Concurrency:** allow more than one active turn per process (multi-session multiplexing) if a bridge wants to host several editor tabs on one `zpi` child. Today it's one turn at a time.
9. **Windows support** or an explicit non-goal — biggest cross-cutting gap vs pi/opencode/codex.
10. **Native plugin ABI stabilization** — currently "experimental"; pinning it would make the extension story credible beyond the TS host.

## Concrete next steps

1. ~~Fix `docs/spec/compatibility-matrix.md` RPC row~~ (done).
2. ~~Re-label `--mode rpc` from "experimental" to "v1.1 (schema-backed)"~~ (done).
3. **Add a focused regression test for edit diff history replay in both TUI modes.** Live diff rendering already exists; ensure resumed/transcript history retains and paints the same preview.
4. Emit `thinking_delta` as a top-level RPC event (small change in `src/rpc.zig` `emit`).
5. Prototype `--mode acp`: start with `initialize` + `session/new` + `session/prompt` + `session/update`(text) + `session/cancel`, then add tool calls, permission requests, and `session/load`.
6. Add `--restore-last N` for regular TUI mode.

## Caveats

- ACP details are taken from the published `agent-client-protocol` schema (commit `4f58953`) and its docs; the protocol is evolving, so re-check method names against the version Zed ships before publishing an adapter.
- RPC tests in this review were run on macOS arm64 only.
- Effort estimates are rough and assume familiarity with Zpi's harness event model.
- Local Herdr inspection was read-only: `HERDR_ENV=1`, Herdr 0.9.5, `herdr config check` passed, and the installed schema contains `pane.report_agent` / `pane.report_agent_session`. No Herdr config, integration installation, or Herdr source was changed.

## TUI Workflow Notes

- Multiline input is supported: `Alt+Enter` inserts a newline. A trailing backslash followed by Enter also inserts a newline; bracketed paste preserves embedded newlines. Shift+Enter is supported when the terminal sends Kitty CSI-u `13;2u`.
- While a turn is active, Enter queues a follow-up message. It does not interrupt the current model response or inject immediately.
- `Ctrl+S` is the separate steering action: it queues a steer that the agent loop pops between tool calls/provider turns. This is the intended "guide after the next tool call" behavior. It cannot preempt an in-flight provider request or a tool currently executing.
- Slash-command autocomplete is available while editing, but a slash command submitted during an active turn is treated as queued follow-up text; command dispatch happens when the loop regains idle control. This explains why it can look like slash commands do nothing or lack completion while busy. Consider explicit UI labeling for queued commands/steers and a distinct `/steer` affordance.

## Turn Limits

Main-agent turns are now unlimited by default (`max_turns = null`). `--max-turns N` remains an explicit per-prompt guardrail (1..10000), and `settings.json` may set `maxTurns` to a positive integer or `null`. Subagents retain their separate bounded default of 16 turns per child (`maxTurns` override up to 32), which limits recursive/cost exposure.

## Note on `web_search` / `web_fetch` reliability

During this analysis a `web_search`-then-`web_fetch` chain appeared to error twice. Investigated and cleared: the failure was in the **reviewer's own external fetch tool** (short default timeout) and a misuse of a content-pagination parameter, **not** in Zpi. Zpi's own tools were verified working:

- `web_search "zig 0.17 release notes"` returned ranked results (`ziglang.org` 0.17.0 notes and news).
- `zpi --tools web_fetch` fetched `https://agentclientprotocol.com/protocol/v2/overview` in ~5.3 s (default timeout 30 s, configurable to 120 s).

So `web_search`/`web_fetch` are not a reliability concern at this time.

## `RequestTimeout` diagnosis

`RequestTimeout` is generated locally by each provider adapter (`openai.zig`, `openai_responses.zig`, `anthropic.zig`, `gemini.zig`) when its in-process request deadline expires. The default is now 120 seconds for these clients (raised from 60 during this review, because long reasoning turns and slow gateways were hitting the local deadline). It is not a gateway-specific error. Gateway HTTP statuses and transport failures follow a separate path through `http_transport.zig`, where retryability is inferred from status/transport error and `Retry-After` headers. A gateway 504 can therefore surface as an HTTP request failure with a retry hint, while a client-side deadline surfaces as `RequestTimeout`. Both can be caused by a slow/unresponsive gateway in practice, but their origin and retry classification differ. The RPC/ACP adapter should preserve the distinction in its machine-readable error or stop-reason details.
