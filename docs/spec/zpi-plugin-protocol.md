# Zpi plugin worker protocol v1

**Status: v1.0 wire specification (active).** The transport serves the first-party Zpi JS/TS API in [plugin contract](zpi-plugin-contract.md), not pi SDK wire compatibility. It is a local child-process protocol, not a sandbox. Plain `.mjs` plugins require Node **20.0.0+**; native `.mts` TypeScript plugins require Node **22.18+ / 24+** (checked during `setup`). Use standard input and output only for protocol frames; child stderr is separately drained and never forwarded verbatim to users.

## Negotiation and framing

The parent launches one worker per plugin directly in its own process group. Its arguments contain the validated manifest ID and a private protocol-mode argument. Entry paths travel in the `setup` frame. Use a minimal non-credential environment and the required OS sandbox in secure mode. Each direction is independent UTF-8 JSON Lines, one object per LF, optional CR only immediately before LF. Max frame 1 MiB including framing, 64 JSON nesting levels, 65,536 value nodes, strings ≤256 KiB and total decoded strings/keys ≤512 KiB per frame. Reject invalid UTF-8, duplicate object keys, non-finite numbers, unpaired surrogates, an unterminated final frame at EOF, and trailing non-whitespace in a frame. Parse and validate the entire record before dispatch. Reserve protocol stdout for framed records.

```json
{"type":"hello","protocolMajor":1,"protocolMinor":0,"pluginApiMajor":1,"pluginId":"example","capabilities":["tools","commands","session_hooks","cancel","progress"],"requires":["cancel"]}
{"type":"hello_ok","protocolMajor":1,"protocolMinor":0,"pluginId":"example","capabilities":["tools","commands","session_hooks","cancel","progress"]}
```

The shipped bootstrap sends `hello` before importing the plugin. The parent verifies the ID and API major against its validated manifest. Both endpoints require protocol major 1 and support minor versions from zero through their respective maxima. The parent selects the smaller maximum and returns the capability intersection, ignoring unrecognized optional IDs. It rejects missing capabilities from `requires` or from the five capabilities required by the v1.0 parent. The worker checks `hello_ok` before accepting `setup` and imports the canonical entry from that request. Handshake mismatch, stdout noise, invalid framing or a missed 5 s startup deadline fails before import.

Every record is a JSON object with a required `type`. Frame types, operation names, required fields and field types must match the negotiated protocol. Unknown fields may be ignored only where they are optional additions; unknown frame types and operations are protocol faults. The parent assigns strictly increasing positive safe-integer request IDs per worker; `callId` is the provider's opaque tool call ID and is not used for wire routing. Responses and notifications echo the associated request ID. Protocol v1 serializes calls: at most one host request is active per worker, and requests are never reentrant. `progress` notifications carry the active tool or command request ID. Any duplicate/late response, unknown request ID, unsolicited registration, or out-of-order terminal response is a protocol fault. After catalog publication, a child fault disables that plugin, not its peers. Before publication, it fails startup and discards the whole catalog. Do not restart the worker or replay the call.

## Core records

Host requests:

```json
{"type":"request","id":1,"op":"setup","payload":{"entry":"/work/plugins/example/plugin.mjs","pluginId":"example","version":"0.1.0","apiMajor":1}}
{"type":"request","id":2,"op":"session_open","payload":{"session":{"id":"opaque-run-id","cwd":"/work"},"reason":"startup"}}
{"type":"request","id":3,"op":"tool_execute","payload":{"name":"greet","callId":"call-1","arguments":{"name":"Ada"},"session":{"id":"opaque-run-id","cwd":"/work"}}}
{"type":"request","id":4,"op":"command_execute","payload":{"name":"about","arguments":"details","session":{"id":"opaque-run-id","cwd":"/work"}}}
{"type":"request","id":5,"op":"tool_result","payload":{"session":{"id":"opaque-run-id","cwd":"/work"},"tool":"read","isError":false,"summary":"..."}}
{"type":"request","id":6,"op":"turn_end","payload":{"session":{"id":"opaque-run-id","cwd":"/work"},"reason":"stop","hasToolCalls":true}}
{"type":"request","id":7,"op":"render_block","payload":{"session":{"id":"opaque-run-id","cwd":"/work"},"kind":"mermaid","lang":"mermaid","content":"graph TD\n  A --> B","width":80,"colorMode":"truecolor","theme":"amber"}}
{"type":"request","id":8,"op":"session_close","payload":{"session":{"id":"opaque-run-id","cwd":"/work"},"reason":"exit"}}
{"type":"request","id":9,"op":"dispose","payload":{}}
```

Worker responses:

```json
{"type":"response","id":1,"ok":true,"result":{"tools":[{"name":"greet","description":"Greet someone","parameters":{"type":"object","properties":{"name":{"type":"string"}},"required":["name"],"additionalProperties":false}}],"commands":[{"name":"about","description":"Plugin info"}]}}
{"type":"response","id":3,"ok":true,"result":{"text":"Hello, Ada!","details":{"greeted":true}}}
{"type":"response","id":3,"ok":false,"error":{"code":"HANDLER_FAILED"}}
```

`setup` is the first operation and runs once. It executes the default export and returns buffered registration metadata on success. The parent validates the catalog before publication. Tool and command requests address local registration names and carry the currently open session ID. A successful setup permits one session at a time. The scope opens when `session_open` settles and clears when `session_close` settles, including when an observer throws. A missing observer returns `result:null`.

The parent may send `dispose` after setup failure, registration rollback or session close. The worker attempts any registered disposal callback once, flushes its response and exits. Successful `session_open`, `session_close`, `turn_end`, `tool_result`, and `dispose` responses carry `result:null` (or `{ appendNote }` for `tool_result`, `{ text }` up to 4 KiB for `context_snippet`, and `{ text }` up to 128 KiB for `render_block`, where `null` falls back to built-in TUI rendering). Host-side SGR sanitization strips non-SGR escape sequences from `render_block` output. Concurrent host tool completions are serialized by the host before dispatching `tool_result` to a worker so at most one request is ever in flight per worker. Tool and command results follow the author API.

A response carries either `ok:true` and `result` or `ok:false` and `error.code`. Worker error codes are `SETUP_FAILED`, `HANDLER_FAILED`, `INVALID_RESULT` and `CANCELED`. Map the first three to `PluginSetupFailed`, `PluginHandlerFailed` and `PluginInvalidResult`. Accept `CANCELED` only for a request the parent has canceled; it confirms draining, not a new user-visible outcome. Use `PluginProtocolFault` for invalid running-worker records, `PluginUnavailable` when a disabled contribution is addressed, and `PluginCleanupFailed` for a failed reap. The parent generates fixed user-facing messages from the operation and code.

Worker notifications:

```json
{"type":"progress","id":3,"text":"Formatting greeting"}
```

Each operation allows up to 1024 progress notifications, 8 KiB per notification and 1 MiB total text. The worker-side API rejects calls beyond these bounds locally. The parent treats an excess or late wire notification as a protocol fault. Route plugin `console` output to stderr. Drain stderr without retaining raw content and monitor stdout and worker exit even between requests. Keep pending writes bounded. Apply the structural limits above to every frame.

## Cancellation and operation deadlines

For an active request, the parent may send an out-of-band control frame. The parent sends at most one cancellation for each active request ID with reason `user`, `deadline` or `shutdown`. The worker aborts the matching operation's `AbortSignal` when the author API exposes one. `setup` and `dispose` have no author-facing signal; cancellation of either can require worker termination. A responsive worker still sends one terminal `response` only after the callback settles. A cancellation acknowledgement is unnecessary and must not be sent. The first terminal outcome recorded by the parent wins. A response received after the parent has recorded cancellation or timeout only completes draining; it does not change the reported result. A cancel for the most recently settled ID is ignored to allow crossed frames; a cancel for any other ID is a protocol fault. While draining a cancelled call, discard progress notifications. Cancellation is cooperative, does not roll back effects and never replays the call. Report `PluginCanceled` for user or shutdown cancellation and `PluginTimeout` for deadline cancellation.

```json
{"type":"cancel","id":3,"reason":"user"}
```

Start monotonic request deadlines before writing the frame so pipe backpressure counts against the budget. Use 10 s for setup, 2 s for each observer or disposal call and 60 s for a command or tool. Cancellation gets 1 s of cooperative drain, including writing the cancel frame. If that expires or the worker dies or sends malformed output, terminate the original process group and wait up to 5 s to reap the direct worker. If reaping fails, report cleanup failure and retain the supervisor reference until process exit. Forced termination quarantines the plugin and discards pending frames. Hosts own these deadline values. Tests may inject shorter values.

## Fault and shutdown rules

| Condition | Host action |
| --- | --- |
| Invalid hello/version/capability | Do not import plugin entry or publish metadata; kill/reap; stable `PluginHandshakeFailed`. |
| Valid operation error | On `SETUP_FAILED`, fail startup and dispose responsive workers. On `HANDLER_FAILED` or `INVALID_RESULT`, fail the call without disabling a responsive worker. `CANCELED` completes a cancellation already requested by the parent. |
| Invalid frame shape, size or sequence, or unsolicited stdout | Mark the worker faulty, remove its contributions from dispatch, and terminate and reap it. Discard subsequent frames. A well-formed setup response with invalid contribution metadata instead follows startup rollback. |
| Cancelled cooperative handler | Wait for one terminal response within grace; worker remains active. |
| Missed drain deadline, unexpected EOF, crash, failed reap | Quarantine; remove contributions; don't replay; preserve peers. EOF after a valid terminal `dispose` response is expected, even when the disposal callback reports an error. |
| Host shutdown | Stop admissions; cancel and drain active work; close opened sessions in reverse start order; send `dispose` in reverse start order; reap children. Report disposal and cleanup failures; never dispatch again on a disposed worker. |

Never pass a provider credential or unrestricted copy of the environment to the worker. Do not treat this rule as a full sandbox: an explicitly loaded plugin can read files or use OS/network APIs available to its process. Authorization of its model tool call remains on the parent side before `tool_execute`. `command_execute` uses the same dispatch-level `extension.load` check. The `process.exec` check applies to worker launch.

## Compatibility and conformance

Protocol major changes break framing, sequencing, ownership or callback semantics and require major 2. Minor additions are optional operations, fields or capabilities and must have a defined absent-capability path. API major controls plugin source-level registration semantics independently of wire major. Both endpoints MUST enforce message and value bounds. The Zig host validates contribution schemas and model arguments using the core validator. No frame includes native pointers or process-local handles.

The conformance fixture must run against a real Node 24 worker and a deterministic fake worker. Cover successful and failed handshake, unknown optional and missing required capabilities, version mismatch before import (side-effect marker absent), valid setup, invalid/duplicate registration, result/error/progress, bounded error reporting, cooperative cancel, response/cancel race, timeout/kill/reap, wrong/late IDs, malformed/oversize/deep/duplicate-key frames, stdout noise, crash, EOF, reverse disposal, and isolation of peer plugins. Assert single terminal outcomes, no retry, no partial publication, no leaked child in the fixture's process group, and unchanged protocol stdout purity in the Zpi CLI.
