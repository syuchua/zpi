# Zpi JSONL RPC Protocol (v1.1)

This document defines the Zpi stdio JSONL RPC protocol (`--mode rpc`), version **1.1**.

RPC v1.1 is strictly backward-compatible with v1.0 clients:

- Clients that never send `initialize` receive the exact v1.0 response and terminal-event shapes (`prompt`, `abort`, `error`, `agent_settled`, parse errors).
- Clients that send `initialize` discover `protocolVersion`, `zpiVersion`, the supported command set, and server security posture, and may opt into `turnEvents`, `errorCodes`, and interactive `approval` roundtrips.
- Pi RPC interoperability is outside this contract.

A machine-readable JSON Schema for every request, response, and asynchronous event is published alongside this specification in [`rpc-v1.schema.json`](rpc-v1.schema.json).

## Transport and framing

- The client writes one UTF-8 JSON object per line to stdin; the server writes one UTF-8 JSON object per line to stdout. LF and CRLF delimiters are accepted; a trailing CR is stripped before parsing.
- A record is at most **1 MiB** excluding LF and optional CR. Oversized records are drained through their next LF and produce an error response; the stream remains usable.
- EOF ends input. A final unterminated record within the size limit produces `{"type":"response","command":"parse","success":false,"error":"Unterminated RPC record"}` (plus `"error_code":"ParseError"` if `errorCodes` was negotiated). On EOF, any pending approval requests are woken and denied immediately, and the server waits for an accepted turn to settle before exiting.
- Inputs must be valid UTF-8 with unique object keys, at most 32 nested containers, and at most 4,096 JSON scanner tokens. JSON strings may contain U+2028/U+2029.
- RPC records and events are the only protocol data on stdout. Diagnostics may be written to stderr. Clients must parse each stdout line independently and tolerate interleaving of asynchronous events with synchronous responses.
- Transport EOF is process shutdown, not a request. There is no TCP listener or remote authentication layer.

## Request and response envelopes

Every request is a JSON object with a string `type` naming the command and an optional string `id`. The server echoes `id` on the corresponding synchronous `response` envelope:

```json
{"type":"response","id":"optional","command":"get_state","success":true,"data":{}}
```

On failure:

```json
{"type":"response","id":"optional","command":"prompt","success":false,"error":"Agent is busy"}
```

When the client negotiated `capabilities.errorCodes: true` via `initialize`, failure responses also carry a machine-readable `error_code` field:

```json
{"type":"response","id":"optional","command":"prompt","success":false,"error_code":"AgentBusy","error":"Agent is busy"}
```

Common `error_code` values include `ParseError`, `FrameTooLarge`, `InvalidParams`, `UnsupportedCommand`, `AgentBusy`, `NotStreaming`, `CapabilityDenied`, `UnknownApprovalRequest`, `ApprovalAlreadyResolved`, `UnknownSessionEntry`, and Zig error names returned by the underlying harness.

## Commands

### Busy-safe commands (accepted while a turn is active)

#### `initialize`

Must be called while idle. Negotiates optional v1.1 protocol features and reports server capabilities.

Request:

```json
{
  "id": "init-1",
  "type": "initialize",
  "client": {"name": "editor-plugin", "version": "1.0.0"},
  "capabilities": {
    "approval": true,
    "turnEvents": true,
    "errorCodes": true
  }
}
```

Response `data`:

```json
{
  "protocolVersion": "1.1",
  "zpiVersion": "0.2.1",
  "commands": [
    "initialize", "get_state", "prompt", "abort", "steer",
    "get_models", "set_model", "set_thinking_level",
    "new_session", "resume_session", "list_sessions", "get_messages",
    "compact", "get_tree", "switch_branch", "get_stats",
    "approval_response",
    "set_plan_mode", "get_todos", "rewind", "export_session", "list_subagents"
  ],
  "capabilities": {
    "approval": true,
    "turnEvents": true,
    "errorCodes": true,
    "images": true,
    "steering": true,
    "sessionTree": true,
    "securityMode": "secure",
    "sandboxMode": "workspace-write",
    "unattended": false
  }
}
```

When `--unattended` is active, the server always negotiates `capabilities.approval: false` and enforces fail-stop security policy.

#### `get_state`

Returns live harness state. May be called while idle or streaming.

Response `data`:

```json
{
  "protocolVersion": "1.1",
  "zpiVersion": "0.2.1",
  "model": {"id": "MODEL", "provider": "PROVIDER", "api": "openai-completions", "contextWindow": 0},
  "thinkingLevel": "off",
  "isStreaming": false,
  "sessionFile": "/abs/path.jsonl",
  "activeLeaf": "entry-id",
  "cwd": "/absolute/path",
  "pendingMessageCount": 0,
  "pendingApprovalCount": 0,
  "planMode": false,
  "todoCount": 0,
  "securityMode": "compatibility",
  "sandboxMode": "off",
  "tools": ["read", "write", "edit", "bash", "grep", "find", "ls"],
  "mcpServers": []
}
```

Optional fields (`sessionFile`, `activeLeaf`) are omitted when null.

#### `abort`

Cancels any active turn, wakes and denies any pending approval requests, waits for the worker to settle, and responds `{"type":"response","id":"...","command":"abort","success":true}`. Succeeds immediately when idle.

#### `steer`

Queues a steering message for an active turn (injected between tool steps). Requires an active turn (`NotStreaming` when idle) and `rpc.control` authorization in secure mode.

Request: `{"id":"s1","type":"steer","message":"Focus on src/protocol/rpc.zig only"}`

Response `data`: `{"pendingMessageCount": 1}`

#### `approval_response`

Answers an active `approval_request` emitted by the server during a turn.

Request:

```json
{"id": "a1", "type": "approval_response", "requestId": "apr-1", "decision": "allow_once"}
```

`decision` must be one of:

- `"allow_once"`: approves the single pending authorization check (`policySource: "approval"`, `reason: "interactive-approval"`).
- `"allow_session"`: grants the requested capability for the remainder of the current session (expires on `new_session` or `resume_session`, audited with `policySource: "session"`, `reason: "explicit-grant"`). Explicit deny rules in `--security-policy` always take precedence.
- `"deny"`: denies the pending check (`policySource: "approval"`, `reason: "interactive-denial"`).

Response `data`: `{"requestId": "apr-1", "decision": "allow_once"}`

### Prompt submission

#### `prompt`

Submits a user turn. Requires `rpc.control` authorization in secure mode.

Request:

```json
{
  "id": "p1",
  "type": "prompt",
  "message": "Inspect build.zig",
  "images": [
    {"mimeType": "image/png", "data": "<base64>"}
  ],
  "streamingBehavior": "reject"
}
```

- `message`: text prompt (required unless `images` is non-empty).
- `images` (optional): up to 8 base64-encoded PNG/JPEG/GIF/WebP images (validated against magic bytes, total decoded size bounded by `Image.max_message_bytes` and the 1 MiB frame limit).
- `streamingBehavior` (optional): `"reject"` (default; returns `AgentBusy` while streaming) or `"steer"` (while streaming with text-only input, enqueues steering and returns `{"disposition":"steered","pendingMessageCount":N}`).

Response `data` when idle:

- Started (v1.0): `{"disposition": "started"}`
- Started (with `turnEvents: true`): `{"disposition": "started", "turnId": "turn-1"}`
- Extension-handled: `{"disposition": "handled"}`

### Idle-only control and inspection commands

All commands below require the server to be idle (`AgentBusy` otherwise):

| Command | Request parameters | Response `data` |
| --- | --- | --- |
| `get_models` | *(none)* | `{active: {provider, id, api, thinkingLevel}, models: [{provider, id, api, contextWindow, source}]}` |
| `set_model` | `model` (string), optional `provider` (string) | `{model: {id, provider, api, contextWindow}, thinkingLevel}` |
| `set_thinking_level` | `level` (`off\|minimal\|low\|medium\|high\|xhigh`) | `{thinkingLevel}` |
| `new_session` | *(none)* | `{sessionFile?, activeLeaf?, cwd}` (expires session grants) |
| `resume_session` | `path` (string) | `{sessionFile?, activeLeaf?, messageCount}` (expires session grants) |
| `list_sessions` | *(none)* | `{sessions: [{path, basename, preview, messageCount, modifiedMs}]}` |
| `get_messages` | optional `includeSystem` (bool, default `false`), optional `limit` (1..1000) | `{total, messages: [...]}` |
| `compact` | optional `focus` (string) | `{compacted, activeLeaf?}` |
| `get_tree` | optional `before` (entry id) | `{active, earlierId?, entries: [{id, parentId?, label, preview, isActive}]}` |
| `switch_branch` | `targetId` (string), optional `summarize` (bool, default `false`) | `{status: "branched"\|"already_active", target, summarized, activeLeaf?}` |
| `get_stats` | *(none)* | `{sessionFile?, provider, model, api, thinkingLevel, totalMessages, userMessages, assistantMessages, toolCalls, toolResults, activeLeaf?, contextTokensEstimate, contextWindow}` |
| `set_plan_mode` | `enabled` (bool) | `{planMode, tools: [...]}` |
| `get_todos` | *(none)* | `{todos: [{id, content, status}]}` |
| `rewind` | optional `target` (string, e.g. `"list"`, `"last"`, `"#1"`), optional `branch` (bool) | `{message, activeLeaf?}` |
| `export_session` | optional `path` (string) | `{path}` |
| `list_subagents` | *(none)* | `{subagents: [{id, name, status, turns, toolCalls, durationMs, model?, sessionId?}]}` |

## Asynchronous turn events

| `type` | Payload fields | Notes |
| --- | --- | --- |
| `turn_start` | `turnId` | Emitted only when `capabilities.turnEvents` is negotiated `true`. |
| `provider_event` | `event` | E.g. `{"text_delta":"..."}`, `{"thinking_delta":"..."}`, `{"usage":{...}}`, `{"done":"stop"}`. |
| `message_end` | `message` | Complete message appended to conversation (`role`, `content`, optional `tool_call_id`, `tool_name`, `is_error`, `details`). |
| `tool_execution_start` | `id`, `name`, `arguments` | `arguments` is the parsed JSON object passed to the tool. |
| `tool_execution_update` | `id`, `name`, `result` | Live streaming tool update (`text`, `is_error`, optional `details`). |
| `tool_execution_end` | `id`, `result` | Final tool result (`text`, `is_error`, optional `details`). |
| `approval_request` | `requestId`, `capability`, `source`, `targetKind`, optional `target`, `scopeOptions` | Emitted in `--security secure` when `capabilities.approval` is negotiated `true` (never in `--unattended`). |
| `auto_retry_start` | `attempt`, `max_attempts`, `delay_ms`, `error_code` | Automatic transient provider retry scheduled. |
| `auto_retry_end` | `success`, `attempt`, optional `error_code` | Retry attempt settled. |
| `compaction` | `tokens_before`, optional `first_kept_id`, `automatic` | Context compaction completed. |
| `extension_event` | `event` | Payload forwarded from the TypeScript extension host. |
| `zpi_performance` | `phase`, `elapsed_ns` | Timing probe emitted when timings are enabled. |
| `error` | `error_code` | Turn-level failure emitted before settlement. |
| `turn_end` | `turnId`, `aborted`, `elapsedMs`, optional `stopReason`, `usage` | Emitted right before `agent_settled` when `capabilities.turnEvents` is negotiated `true`. |
| `goal_update` | `phase`, `iteration`, `maxIterations`, optional `detail` | Emitted during `/goal` autonomous loops when `capabilities.turnEvents` is negotiated `true`. |
| `plugin_diagnostic` | `pluginId`, `phase`, `code` | Emitted for first-party JS/TS plugin lifecycle diagnostics when `capabilities.turnEvents` is negotiated `true`. |
| `agent_settled` | `aborted` | Settlement barrier for every started turn. |

## Lifecycle and security

- One worker thread owns harness mutation during an active turn; the reader thread concurrently serves `get_state`, `abort`, `steer`, and `approval_response`.
- Interactive approval hooks are installed **only** while the worker thread executes a turn and **only** when the client opted into `capabilities.approval: true` without `--unattended`. The reader thread's `rpc.control` authorization never blocks on stdin, eliminating approval deadlocks.
- Every approval request, one-time grant, session grant, and denial is recorded in the redacted `--audit-log` without leaking raw paths, commands, URLs, or prompt text.
- Explicit `deny` rules in `--security-policy` always override interactive or session approvals.
- RPC is a local control interface, not a remote auth boundary. See [security boundaries](security-boundaries.md).

## Client fixtures and verification

- Python black-box suite (v1.0 backward compatibility + v1.1 commands, images, steering, session tree, interactive approval roundtrip, and JSON Schema validation):

```sh
python3 tests/integration/test-rpc.py /absolute/path/to/zpi
```

- Reference Node/TypeScript client fixture (`tests/integration/test-rpc-client.mjs`):

```sh
node tests/integration/test-rpc-client.mjs /absolute/path/to/zpi
```
