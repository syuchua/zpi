# Native Windows and browser hosts

Updated for the Zpi v0.5.10 preview, 2026-12-20. Native Windows x64 (`zpi.exe`) is implemented. [CI at `b4be48e`](https://github.com/syuchua/zpi/actions/runs/50594184977) passed native Windows platform/core probes, C/Zig DLL fixtures, and CLI version/help/doctor checks. Interactive Windows Terminal, VS Code, Mintty, and clean-profile install/update checks remain pending.

## Decision

Build a native `zpi.exe` for Windows 11 x64. Prioritize Windows Terminal and the VS Code integrated terminal with PowerShell **7** (`pwsh.exe`). Git Bash from Git for Windows is the second shell. Test Mintty separately because its pipes and console detection differ from ConPTY. ARM64 can follow the x64 preview. Exclude Windows PowerShell 5.1 (`powershell.exe`) and CMD as agent shells. WSL, Node.js and a WASM runtime are unnecessary for the native CLI. Existing optional Node-based extensions retain their own runtime requirements.

Keep the native agent and the browser host separate at the I/O boundary. Both can reuse Zig codecs, SSE framing, context search, masking and compaction. The native CLI drives the agent through `src/runtime/harness.zig` and `src/core/agent.zig`. The browser runs the explicit `CoreSession` state machine in `src/wasm/wasm_core.zig`. Its snapshots and the native session JSONL log have different schemas and semantics. Keep the existing native agent loop on Windows and document the separate session formats.

## Initial cross-compilation results

Zig 0.17.0 on macOS arm64, working tree based on `1429e39`. Both commands first stopped at POSIX `openat` in the session import and fork paths. Disabling the frontend still compiles session handling.

```sh
zig build -Dtarget=x86_64-windows-gnu -Ddebug
zig build -Dtarget=x86_64-windows-gnu -Ddebug -Dtui=none
```

Isolated compile-only probes in a temporary build graph gave the following results. A PE executable confirms compilation and linking only. No Windows process was run.

| Probe | Initial result |
| --- | --- |
| Native CoreSession test, HTTP transport tests, OpenAI provider smoke executable | Produced x64 PE executables |
| Security and sandbox tests | Linked. The current OS confinement backends support macOS and Linux only |
| Model, agent, provider cancellation | POSIX self-pipe, nonblocking flags and signal handling |
| Session, import, audit, harness | File open flags, owner and mode checks, persistence |
| Tools, background tasks, MCP, plugins, clipboard | Process groups, pipe waiting, PID versus handle assumptions |
| TUI | Terminal attributes, size ioctl and input polling |

## Implementation status (`v0.5.10` preview)

The [platform module](../../src/platform/root.zig) owns interrupt and console handlers, timed terminal reads, Win32 Job Object process trees and non-blocking pipes, PowerShell 7 / Git Bash shell discovery, owner-only DACL file security, Windows environment resolution (`USERPROFILE`/`TEMP`/`TMP`), and AFD + `iphlpapi.GetExtendedTcpTable` connected-peer verification. The WASM build retains zero platform imports.

| Area | Implementation | Verification and limits |
| --- | --- | --- |
| Console & TUI | VT output (`ENABLE_VIRTUAL_TERMINAL_PROCESSING`), UTF-8 code pages (`65001`), raw VT input, non-key resize record draining, full restore on exit, `WT_SESSION`/`vscode` 24-bit truecolor, Win32 `CF_UNICODETEXT` clipboard, PowerShell STA PNG clipboard paste | Ready for live Windows Terminal & VS Code interactive visual check |
| Shell & Process Trees | Auto-discovery for PowerShell 7 (`pwsh.exe`) and Git Bash (`bash.exe`, excluding WSL `System32\bash.exe`), `--shell auto\|pwsh\|git-bash`, UTF-16LE `-EncodedCommand` with UTF-8/stderr/exit-code fidelity, Win32 Job Objects (`JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`), `PeekNamedPipe` non-blocking I/O | Legacy PowerShell 5.1 and CMD remain excluded as agent shells |
| Storage & Security | Win32 owner-only protected DACL (`SetSecurityInfo`/`GetSecurityInfo` via `ReOpenFile`), sentinel byte-range exclusive writer locks (`LockFileEx`), symlink/reparse-point `SymLinkLoop` rejection, Windows path & drive-root guards | OS kernel sandboxing (AppContainer) is deferred; Zpi explicitly warns and runs unconfined while keeping path checks and approval gates active |
| Network, MCP & Plugins | `connectedPeer` via `IOCTL_AFD_GET_ADDRESS` + `GetExtendedTcpTable` (IPv4/IPv6), `web_fetch` SSRF guard, `zpi mcp serve --http --oauth` (OAuth 2.1 + PKCE + DCR + chunked body), native `.dll` plugins (`LoadLibraryW`/`GetProcAddress`/`FreeLibrary`) | Native DLL loading is verified with C and Zig fixtures. Automated MCP HTTP tests run in the Windows platform suite |
| Distribution & CI | `windows-latest` CI test suite, `windows-x64` `.zip` + `.sha256` release job, `install.ps1`, and Windows `zpi update` (`.zip` + running `.exe` rename swap) | Archive publication runs on version tags. Clean-profile install/update/uninstall remains unverified |

Reproduce the checks from the repository root with Zig 0.17.0. Use separate prefixes to avoid overwriting a host installation.

```sh
zig build test-platform -Ddebug
zig build platform-check -Dtarget=x86_64-linux-gnu -Ddebug
zig build platform-check -Dtarget=x86_64-windows-gnu -Ddebug
zig build -Dtarget=x86_64-windows-gnu -Ddebug --prefix zig-out/windows
zig build -Dtarget=x86_64-windows-gnu -Ddebug -Dtui=none --prefix zig-out/windows-headless
zig build wasm
node tests/unit/test-wasm-core.mjs
```

The Linux x64 CI job cross-compiles the CLI and 20 platform/core test executables for Windows. The native `windows-latest` job runs `zig build test-platform -Ddebug`, installs the probes, runs the C/Zig DLL runtime tests, and builds a stripped CLI before checking version, help, and doctor. The Windows job covers a subset of the full macOS/Linux suite. Manual terminal and clean-profile distribution checks remain part of preview validation.

## Platform contracts

Keep OS handles and policy decisions separate. Use Zig standard I/O where it supplies equivalent semantics. Put OS-specific behavior behind compile-time selected modules in `src/platform/`. Keep the freestanding WASM build independent of native I/O and libc.

| Boundary | POSIX baseline | Windows work and invariants |
| --- | --- | --- |
| Interrupt and shutdown | Signal-safe self-pipe, SIGINT, optional TERM and PIPE handling | Manual-reset event and console control handling. Cancellation wins over wake or input. Avoid blocking a worker indefinitely on shutdown |
| Terminal | Raw mode, hidden input, resize and timed reads | VT input/output, Unicode, size changes, restore modes, distinguish redirected handles. Check paste, CJK, mouse drag, resize and Ctrl+C in real terminals |
| Process | Process groups, timed pipe drain, TERM then KILL | Job Object per process tree, attach before resume. Test timeout, detach, orphan cleanup and concurrent output without pipe deadlocks. Job Objects alone do not provide filesystem isolation |
| Files and paths | Nonblocking no-follow open, regular-file checks, private owner and mode, locks, atomic publish | Check handle identity, reparse points, ACLs and sharing. Test drive roots, UNC paths, separator and case rules, junctions, Unicode, CRLF and long paths. Never replace owner verification with an unconditional success |
| Environment and clipboard | HOME, TMPDIR, PATH, desktop helpers | USERPROFILE, TEMP/TMP, semicolon search paths and executable extensions. Use Unicode clipboard data under the existing clipboard policy |
| Sandbox and grants | Seatbelt, Landlock or bubblewrap, audit and command scopes | Declare capabilities honestly. Reject required isolation when unavailable. Show unconfined operation explicitly. Review command grants per shell and keep grants separate across dialects |

### Shell contract

The launcher and the shell that executes tools are independent. User settings accept `"shell": "auto"` and the CLI accepts `--shell auto|pwsh|git-bash`. On Windows, auto prefers PowerShell 7 and then Git for Windows Bash. Reject an unavailable explicit choice. Avoid resolving WSL's bash launcher as Git Bash. Never invoke legacy Windows PowerShell as a fallback. Preserve the existing POSIX default.

Use a common command builder for foreground commands, background jobs and hooks. Keep explicit argv tools such as Git and MCP out of the shell. Keep the `bash` tool identifier compatible with existing histories and hook matchers. Tell the model which dialect is active and display that shell on tool cards. Interactive shells require a distinct launch path. For PowerShell 7, test `-NoLogo -NoProfile -NonInteractive -EncodedCommand` with UTF-16LE Base64. Authorize the original command before encoding. Validate resulting command-line length, stdin payload delivery, text output and exit semantics for both cmdlets and native programs. Avoid recording encoded commands as a substitute for redaction.

## Browser hosts

[Zpi Web](https://github.com/syuchua/zpi-plugins/tree/main/plugins/web) is shipped as an optional pure-Zig `kind: "app"` plugin (`zpi plugin install syuchua/zpi-plugins/plugins/web`) with zero Node.js runtime requirements. The native CLI and freestanding `zpi-core.wasm` remain in this repository.

| Capability | Browser chat | Local workspace |
| --- | --- | --- |
| Entry | `zpi web --export-extension DIR --wasm zpi-core.wasm` exports a static page and Chromium MV3 extension | `zpi web --workspace DIR [--edit] [--open]` serves the embedded workspace UI |
| Runtime | [Zpi Core](../../packages/zpi-core/) in a dedicated worker | Pure-Zig loopback HTTP/1.1 server driving one native `zpi --mode rpc` process |
| Provider | OpenAI-compatible Chat Completions with CORS and SSE | Native provider, credentials, model selection and thinking levels |
| Session | Last successful WASM snapshot in worker memory | Host JSONL history, new session, compact and workspace-scoped resume |
| Tools | No host tools or browser page access | Native tool events, thinking stream, image attachments, Plan Mode and approval responses, plus a separate human-operated file panel and Git diff viewer |
| Windows | Runs in the browser | Requires a working native host on macOS or Linux. WSL loopback forwarding needs separate verification |

The extension can open a loopback workspace URL in a new tab. Pairing and all workspace requests stay on the bridge origin. The extension has no blanket host permissions. Sessions and provider credentials do not migrate between modes.

### RPC boundary

The bridge binds to a random port on `127.0.0.1`. A random pairing code is printed at startup. The client holds it in memory and supplies it as a bearer token. API requests require matching Host and Origin headers, JSON POST and a valid token. Serve only bundled UI assets. Do not proxy arbitrary RPC frames, shell commands, session paths or workspace files as web content.

The [JSONL protocol](zpi-rpc-v1.md) stays on stdio. The bridge negotiates approval, turn events and error codes before serving a page. A prompt streams newline-delimited events over a single HTTP response until `agent_settled`. Separate requests handle approvals and cancellation. A disconnected response triggers RPC abort, waking and denying pending approvals. A new turn cannot start until settlement. The bridge limits request size, turn output, duration and buffered output. Render all model, tool, file and patch text as untrusted text.

Native tools use secure mode, workspace-write sandboxing, strict environment isolation, child networking disabled and a private audit log. The bridge grants RPC control at launch. Existing user grants may still authorize individual capabilities. The browser file panel is a separate editor for a trusted local checkout. Reads are scoped to visible relative paths. Manual writes require the launcher’s `--edit` flag and reject stale versions. These writes are independent of agent approval rules. Never expose this service as a multi-user or public endpoint.

### Verification

Run `zig build test` and `node test/test-zpi-web.mjs` in [`syuchua/zpi-plugins`](https://github.com/syuchua/zpi-plugins) with Git and a built `zpi` binary. The fixture launches the pure-Zig `zpi-web` binary against the real CLI in a temporary repository, verifies authentication, Plan/Compact/Stats endpoints, scoped file operations, extension export, and exercises allowed, denied, stopped and disconnected turns against a local model fixture. Verify the two browser modes separately. A browser-only test does not establish native Windows support.

## Rollout and release gates

| Stage | Acceptance criteria |
| --- | --- |
| Platform boundary | Build native platform probes for Windows, keep existing macOS/Linux and zero-import WASM tests green |
| Headless | Native help, doctor, print, JSON, RPC, cancellation, provider TLS, create/resume and concurrent session locking |
| PowerShell 7 | Read/edit/write, quoted paths, native exit codes, timeout, hooks and entire child-tree cleanup |
| Interactive preview | Windows Terminal and VS Code, input restoration after errors, UTF-8 streaming, menus, clipboard and mouse selection |
| Compatibility | Git Bash, Mintty, MCP and plugin host subprocesses, background jobs |
| Distribution | Windows runner, archive and checksums, installation, update and uninstall in a clean user profile |

Keep Windows release artifacts gated on Windows runtime tests. Cross-compilation alone cannot establish terminal behavior, ACL enforcement or process cleanup.
