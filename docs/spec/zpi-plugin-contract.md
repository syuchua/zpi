# Zpi plugin contract — v1.0

**Status: v1.0 contract (active).** This document specifies the Zpi first-party JS/TS plugin author API, manifest schema ([`zpi-plugin-manifest.schema.json`](zpi-plugin-manifest.schema.json)), and lifecycle guarantees (distinct from legacy pi extension compatibility). Runtime contracts are versioned independently: [sidecar protocol](zpi-plugin-protocol.md) and [experimental C ABI](native-plugin-runtime.md).

## Release decision

Explicitly selected local JS/TS plugins expose model tools, interactive commands, and read-only session/turn/tool observers. They run in an optional Node sidecar without the pi SDK. The Zig core owns routing, tool schema validation, authorization, session state, and terminal output. There is no plugin access to internal Zig objects. The experimental tool-only C ABI and its regression coverage remain independent. Existing pi extensions remain behind the separate `-e`/`--pi-sdk` path with no new compatibility commitment.

| Surface | v1.0 Committed | Deferred / External |
| --- | --- | --- |
| Distribution | Local manifest ([schema](zpi-plugin-manifest.schema.json)), `zpi plugin init\|add\|install\|list\|remove` CLI, user `settings.json` `"plugins"` array, `@zpi/plugin-sdk` types/helpers, runnable `.mjs`/`.mts` examples (`examples/zpi-plugin`, `examples/zpi-memory-plugin`); Node **20.0.0+** for `.mjs` and Node **22.18+ / 24+** for `.mts` | Package registry, automatic project discovery |
| Contributions | Typed tools with bounded JSON Schema; TUI `/plugin:<id>:<cmd>` slash commands; lifecycle hooks (`session_open`, `session_close`, `turn_end`, `tool_result` with optional bounded `{ appendNote }`, `context_snippet` with optional bounded `{ text }`, and `render_block` for optional rich TUI rendering of `mermaid`, `latex`, and `code` blocks returning bounded SGR-sanitized `{ text }`) | Arbitrary prompt mutations, authorization hooks, provider/MCP registration, custom UI, dynamic registration |
| Modes | Tools in native TUI (regular/fullscreen), `-p`, `--mode json`, and `--mode rpc`; commands in TUI (rejected in `--mode acp` and `--unattended`) | ACP/unattended plugin execution, background jobs, nested tool/model calls, hot reload |
| ABI | Experimental C/Zig tool ABI (`include/zpi_plugin.h`, `include/zpi_plugin_runtime.h`) with standalone C & Zig examples (`examples/zpi-native-plugin`) | Frozen native ABI v1, Rust compatibility claim, parity of JS and native surfaces, shared memory |

## Architecture and ownership

```text
CLI / TUI ──→ Zig plugin manager ──→ versioned JSONL ──→ one Node worker per plugin
Agent ──────→ normal tool registry ──→ plugin tool adapter ──┘
Agent ──────→ existing native tool adapter ──→ experimental C ABI (unchanged)
```

The manager belongs to the CLI invocation, not the current session store. It owns worker handles and copies catalog metadata before publishing it. Session replacement updates the worker's session view without reimporting the module or rerunning `setup`. The worker owns JS objects and callbacks; the host owns decoded results and copies data that must outlive the request, such as persisted `details`. Share tool dispatch semantics with the native adapter, not its memory layout or transport. Track API major, protocol major/minor, and native ABI version separately from the Zpi release version.

## Selection, manifest, and catalog

`zpi --plugin PATH` (repeatable) or the `"plugins"` array in user `~/.zpi/agent/settings.json` (managed via `zpi plugin add|remove|list|init`; bypassed per invocation with `--no-plugins`) selects local `zpi-plugin.json` manifests or directories containing them. Validated plugin catalogs (tools, commands, subscribed hooks) are cached in user-private `~/.zpi/agent/plugin-cache.json` keyed by manifest/entry `(mtime, size)`, allowing unchanged plugins without a `session_open` hook to publish their catalog immediately and spawn their Node worker lazily on first tool, command, or hook demand. Plugin commands are invoked through TUI completion as `/plugin:<id>:<command>`. CLI paths resolve from launch CWD, not `--cwd`. No plugin starts when none are configured; the core works without Node or the pi SDK. Project-local plugins are never auto-loaded, even with `--trust-project`. Mixing `--plugin` with `-e` or `--native-plugin` in the same invocation is rejected. `--no-tools` and `--tools` affect model exposure and dispatch, not whether an explicitly selected plugin loads or exposes its TUI commands.

```json
{
  "manifestVersion": 1,
  "id": "example",
  "version": "0.1.0",
  "apiMajor": 1,
  "entry": "./plugin.mjs"
}
```

Require all five fields, with integer values of `1` for `manifestVersion` and `apiMajor`. Reject unknown or duplicate keys. The manifest is a regular UTF-8 JSON file, at most 32 KiB. IDs and local tool/command names match `[a-z][a-z0-9-]{0,23}`. `version` is a strict three-component SemVer string (optional prerelease/build suffix, max 64 UTF-8 bytes), used only for diagnostics, not negotiation. Reject percent-encoded path separators and control characters in the entry. The entry is a relative `.mjs` or `.mts` path, at most 1 KiB, resolving to a regular file under the canonical manifest directory. Reject absolute paths, `..` segments, symlink escapes, malformed paths, and duplicate plugin IDs after resolving manifests. This checks the selected entry, not transitive Node imports or sandbox containment. Validate all manifests, mode combinations and required host/runtime availability before any plugin code runs. Activate in CLI order. Allow at most eight manifests per invocation and up to 32 tools and 32 commands per manifest.

Public names are `zpi_<id>__<tool>` and `/plugin:<id>:<command>`. Reject collisions, including with another tool source; never replace a built-in or silently rename a contribution. Registrations become visible as a single registry update only after all explicitly selected plugins are ready and the complete contributed catalog is valid. If any setup, schema, or catalog validation fails, dispose responsive workers in reverse start order, terminate and reap the rest, publish no contributions, and fail startup before the first provider turn. Registration rollback does **not** undo effects executed by plugin module imports or setup code.

## Author API major 1

The release includes a self-contained `.mjs` example, a directly runnable `.mts` example and TypeScript declarations. No build step, npm package, pi SDK, or TypeBox is required. `.mts` uses Node's built-in type stripping: ESM and erasable TypeScript only (no enums, TSX, tsconfig path aliases, or runtime transpilation). Dependencies, if any, are installed by the author outside Zpi; the shipped examples must run with no installed npm dependencies.

```js
export default function setup(api) {
  api.tool({
    name: 'greet', description: 'Greet someone by name',
    parameters: {
      type: 'object', properties: { name: { type: 'string' } },
      required: ['name'], additionalProperties: false,
    },
    run: ({ name }, ctx) => {
      ctx.progress('Formatting greeting');
      return { text: `Hello, ${name}!` };
    },
  });
  api.command({ name: 'about', description: 'Show plugin info',
    run: (args, ctx) => ({ text: `Example plugin ${args}` }) });
  api.on('session_open', (event, ctx) => { /* initialize per-session state */ });
  api.on('tool_result', (event, ctx) => { /* observe tool outcome summary */ });
  api.on('turn_end', (event, ctx) => { /* observe completed model turn */ });
  api.onDispose(() => { /* close plugin-owned resources */ });
}
```

Type declarations and lightweight zero-dependency helpers (`definePlugin`, `defineTool`, `defineCommand`) are published in [`packages/zpi-plugin-sdk`](../../packages/zpi-plugin-sdk/) and scaffolded locally by `zpi plugin init <dir> --ts`.

- The default export is `setup(api): void | Promise<void>`. `tool`, `command`, `on`, `onDispose` register only until `setup` settles; a late registration raises `RegistrationClosed`. At most one handler per event and one disposal callback. Double-registration or an unsupported event name is a setup error. `onDispose` registers a `() => void | Promise<void>` callback. Tool and command descriptions are nonempty UTF-8 strings of at most 512 bytes. No runtime host service calls during setup/dispose.
- Tools take a JSON object and return `{text, details?}` (or a promise); `text` is required UTF-8, max 50 KiB. Optional `details` is a JSON value, max 16 KiB encoded and persisted with the result when session persistence is enabled; it is not shown to the model. Commands receive the raw argument tail (leading separator whitespace removed; no shell expansion, max 8 KiB) and return `{text}` up to 50 KiB. Command output is terminal-safe plain text, not a model turn or a persisted model message. Both regular and fullscreen TUI list commands in completion. Enter during a turn queues the command with the current session ID. At dispatch, resolve its name against the current catalog and check that the queued session ID is still active. Report a local error for an unknown command or a closed session. Reserve `/plugin:` input for local dispatch in the TUI. Ctrl+S leaves plugin commands in the editor with a local hint. Ctrl+C cancels a running plugin command and returns control to the editor after host-side cleanup.
- `ctx` exposes `signal: AbortSignal` and an immutable `session: {id, cwd}`. The session ID is an opaque invocation-local identifier, not a filename. It works with `--no-session` and changes on a successful session replacement, not on model switches or branch navigation within that session. Observers receive immutable event payloads: `session_open` (`{reason: 'startup' | 'new' | 'resume'}`), `session_close` (`{reason: 'new' | 'resume' | 'exit'}`), `turn_end` (`{reason, hasToolCalls}`), and `tool_result` (`{tool, isError, summary}`, with `summary` truncated safely to 512 UTF-8 bytes). A failed session replacement leaves the old session open. Hook return values are ignored and observer errors never interrupt the main agent turn. Tool/command context additionally has `progress(text): void`, scoped to that active operation; calls after completion/cancellation fail locally. The TUI displays sanitized progress; JSON mode emits a `plugin_progress` event with the plugin ID and tool call ID. Print mode suppresses progress, and no progress is sent to the model or persisted. No arbitrary host file, shell, network, UI, credential, or transcript methods are exposed.
- Tool schemas use the [bounded host subset](native-plugin-runtime.md#argument-validation) with an explicit object root and no `null` schema. Validate metadata before publication. Every proposed call goes through the existing whole-batch schema check and then normal selection and authorization before dispatch. Invalid arguments never enter a handler; if schema validation rejects a batch, none of its calls run and all receive paired results. Do not fork schema policy into the JS worker. JSON numbers must be finite. Check integer-valued arguments against the JavaScript safe-integer range before converting them to `Number`, including exponent-form inputs. An incompatible argument gets a paired error result before its handler runs; it is distinct from a whole-batch schema rejection. Results and schema constants must also use the interoperable numeric range. Reject unsupported JS values such as `bigint`, `undefined` inside results, and cycles instead of silently dropping or coercing them. This does not change the native exact-number contract.

## Lifecycle and failure semantics

```text
manifest checked → worker starting → setup → active → draining → stopped
                                             ↘ worker fault → quarantined → stopped
```

Start workers in CLI order. Allow only one solicited plugin callback in flight across the catalog in v0.2.5. An intentional cancellation ends the caller's operation but does not permit the next callback on that worker until draining succeeds. A worker that cannot drain is removed from dispatch before the next operation may run. No reentrant dispatch, detached work on behalf of an operation, or implicit restart. Plugin-owned resources must be closed by `onDispose`; the host cannot verify external work stopped just because a callback returned.

| Boundary | Rules |
| --- | --- |
| First session | `session_open {reason:"startup"}` is attempted once before any tool/command can run, including for no-session mode. |
| `/new`, `/resume` | Stop dispatch through the old session scope. After the core commits the replacement, attempt all old `session_close` callbacks with the old session snapshot, then all new `session_open` callbacks with the new snapshot. Both receive `"new"` or `"resume"`, as appropriate. On failure, keep the old scope and emit neither event. A core no-op such as `/new` on an already empty deferred session also keeps its scope and emits neither event. Session hooks run in load order on open and reverse order on close. Observer results have no effect on the transition, and old-scope operations cannot update the new session. |
| Normal exit / SIGTERM | Stop admitting calls, request cancellation of any active operation, drain within the deadline, attempt `session_close {reason:"exit"}` for opened instances, then `onDispose` in reverse activation order, and reap children. TUI `/exit`, `/quit` and input EOF enter this cleanup path. In print and JSON modes, EOF while reading the initial prompt is not a shutdown request. Ctrl+C that cancels only a turn does not close the session. No cleanup guarantee on forced termination of Zpi itself. |
| Setup failure | If the worker responds to the failed setup, send `dispose` so it can run any previously registered disposal callback once. If it cannot drain, terminate and reap it instead. No session hook is emitted before registry publication. |
| Handler error | A caught callback exception gives `PluginHandlerFailed`: tool gets a paired error result, command displays an error, observer logs a diagnostic and remaining observers still run. It does not by itself disable the worker. |
| Cancellation / fault | Produce one host-visible terminal outcome per admitted operation. A cooperative cancel leaves the worker usable. Unexpected EOF, a protocol fault, a crash or a missed drain deadline disables that worker's tools and commands and reports a sanitized reason. Other workers remain usable. Subsequent provider requests omit the disabled tools and a stale call receives a paired unavailable result. In-flight invocations retain their routing metadata until they settle. Interrupted operations can have partial effects and are never replayed. |

`session_close` and `onDispose` are best effort after a fault: do not dispatch them into a dead or unresponsive worker. A worker fault during a session observer does not undo the session transition. Terminal and JSON diagnostics include plugin ID, phase and stable error code, not raw stderr, stack traces, inputs, paths or credentials. Plugin-returned text is user/model data, not a trusted diagnostic; terminal rendering strips control sequences. Print stdout is reserved for the final model answer; JSON stdout contains only structured events/results.

## Trust, permissions, native ABI

- Explicit selection is consent to execute local code, not a sandbox and not a grant in secure mode. Check host `extension.load` and `process.exec` policy before launch, and keep `extension.load` attribution/checks for tool/command dispatch. Denied operations have no handler effect. Use the existing authorization/audit path; no plugin-defined capability can grant itself access. Host-driven session observers are part of the authorized plugin lifecycle, not model tool calls.
- Spawn directly with bounded pipes, minimal non-credential environment, and normal child lifecycle management. In secure mode require the existing OS sandbox and environment isolation for the new host; fail before running plugin code if the required confinement cannot be applied, including when a configuration tries to disable it. No fallback to an unsandboxed worker. This covers host-controlled launch and dispatch, not arbitrary direct Node effects in compatibility mode. Process-group cleanup is not containment of escaped descendants.
- Keep the existing provisional `zpi_plugin_descriptor_v1`/headers as-is for this release. Native operations still borrow callback input; return owned outputs using producer release; `cancel` does not free live handles; do not `dlclose` after a failed shutdown or undrained operation. Native code shares the host process and cannot be forcibly stopped by this ABI. Use the existing typed value path, not JSONL or Node. A separate RFC and compiled C/Zig/Rust, layout/ownership and old/new compatibility evidence are prerequisites to freezing an ABI. The `1` in the symbol is not a stability promise.

GitHub CI run `47506324066` for commit `569a07c` passed the native macOS arm64/x64 and Linux arm64/x64 jobs. That commit is the base implementation and predates the current follow-up fixtures. On the current local macOS arm64 working tree, secure launch authorization, dispatch denial, secure sandbox-off rejection, trusted-project non-discovery, and an out-of-workspace file-read denial have been exercised. The Zig fake-worker timeout tests pass for late-response drain and duplicate-frame quarantine, and the built-in host's Node 24 protocol fixture passes. The full provider/PTY suite must still be rerun after the final edits and the release matrix must run again for the current revision.

## v0.2.5 release gates

These are **required measurements/tests, not results**. Use fake providers, local scripts and disposable fixtures; no credentials or network-backed provider required. Run the new conformance suite and the existing Zig, CLI, legacy TS and native regression suites on the native macOS arm64/x64 and Linux arm64/x64 CI matrix. Cross-compilation alone does not satisfy runtime gates.

| ID | Pass condition |
| --- | --- |
| P1 — authoring/package | From an unpacked release on a host with the supported Node runtime, `.mjs` and `.mts` examples run without npm or the pi SDK. The same binary without plugin flags works with Node absent; a selected plugin with Node missing fails clearly. Manifest limits, bad API version, bad entry, duplicate ID and unsupported mode/flag combinations fail before plugin code, verified by marker absence. |
| P2 — registry/dispatch | Two valid plugins publish namespaced tools and commands; any invalid registration/collision leaves no usable partial catalog and disposes responsive workers. Fake provider round-trips both valid tool calls and invalid multi-call batches; `--no-tools`, explicit re-enable, and final exclusion agree at declaration and dispatch. Session replay preserves `details`. Print stdout has no plugin progress or logs. **Local fixture implemented:** two plugins and tool calls, setup/catalog rollback, invalid tool batch, tool selection, details replay, and log/stdout checks. Cross-source collision coverage remains. |
| P3 — UI/session | PTY fixtures exercise command completion, busy Enter queueing and execution in both TUI modes; no command is sent to the model. Trace exact callback order and once-per-transition counts for startup, successful `/new` and `/resume`, failed resume, a no-op `/new`, `--no-session`, TUI `/exit` and SIGTERM. Verify that unknown or stale commands and Ctrl+S never send command text to the provider, and that Ctrl+C cancels a running command. **Local fixture implemented:** regular/fullscreen completion, raw args, busy queue, Ctrl+S, cancellation, no-op new, stale queued command after new, failed/successful resume, no model-message routing, and SIGTERM during idle, cooperative cancellation, and a permanently blocked handler. Two-plugin lifecycle ordering is covered for normal exit and session transitions; blocked-worker cleanup checks remaining responsive plugins. |
| P4 — cancel/fault | Deterministic fixtures exercise success, handler exception, cooperative cancellation, timeout with blocked JS, stale/late frames, malformed/oversize frame, progress bounds, crash and EOF. Assert a single terminal outcome, no replay, removal of faulted contributions, still-usable peer worker, and bounded cancellation/reap of the worker and test processes in its original group. **Local fixture implemented:** setup-time duplicate registrations and catalog rollback, handler exceptions, worker crash during a tool batch, paired stale-call errors, omission of quarantined tools from the next provider declaration, successful peer calls, and child reaping. Protocol fixtures cover malformed startup frames and worker cancellation. Setup rollback, worker crash, handler exception, peer survival and child reaping pass locally. The Zig fake-worker suite covers cooperative late-response drain, duplicate late-response quarantine, and unresponsive-worker kill/reap; the Node host fixture covers the real JSONL handshake/tool/cancel path. Late progress received while draining and release CI after the final edits remain open. |
| P5 — trust | No discovery even with `--trust-project`. Missing launch grants or an unavailable required sandbox means no module import; a denied dispatch means no handler effect. Check scrubbed environment with sentinel secrets, no raw sensitive data in startup/dispatch audits, normal authorized execution in the secure fixture, and existing unattended fail-stop behavior unchanged. |
| P6 — native regression | Run independent C and Zig fixtures and CLI invocation unchanged, including version/size mismatch, invalid metadata, cancel/drain, producer release exactly once and retention/no unload for undrained work. Reuse semantic cases for tool result, schema rejection, cancellation and ownership where applicable; JS crash isolation is not a native guarantee. |

For P3, use a trace from two plugins selected as A then B. Expected order (each listed callback occurs once):

```text
startup:        setup A, setup B, open A(S0), open B(S0)
no-op new:      no callbacks while S0 is empty and deferred
persist S0:     complete a prompt; no session callbacks
failed resume:  no callbacks, S0 stays active
successful new: close B(S0), close A(S0), open A(S1), open B(S1)
resume S0 file: close B(S1), close A(S1), open A(S2), open B(S2)
exit:           close B(S2), close A(S2), dispose B, dispose A
```

`S2` must be a fresh scope ID even when reopening the same file. On P4, assert terminal outcomes at host dispatch, not exactly-once external effects. Use fixture synchronization to control which event wins the response/cancel race. Assert handler entry counts and matching result IDs with a fake provider.

Implement in this order: (1) manifest preflight and worker conformance with no provider or TUI; (2) registry and tool dispatch using a fake provider; (3) TUI commands and session transitions; (4) package examples and run the complete CI matrix. Each step must have executable failure-path fixtures before the next layer is added.

Publish a capability table, a plugin author quickstart, fixture command lines, and the CI links identifying platform, Zig and Node versions. The release may claim the above scope only when these gates pass. Do not claim pi parity, stable native/Rust support, or untrusted code containment. Breaking API/wire changes after initial publication require a new respective major; additive registrations and operations need explicit capability checks. Changes to implementation details may not change observable lifecycle semantics without updating this contract and its fixtures.
