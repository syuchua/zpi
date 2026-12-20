//! Actionable startup errors. Hints are static text chosen by error name, so
//! diagnostics never echo configuration values, URLs, commands, project file
//! contents, or child/provider output. Verbose detail is build metadata only.
const std = @import("std");

/// Exit codes keep historical behavior: 1 for runtime failures, 2 for
/// argument/configuration mistakes detected before work starts.
pub const Hint = struct { text: []const u8, exit_code: u8 = 1 };

const Rule = struct { name: []const u8, text: []const u8, exit_code: u8 = 1 };

/// Unlisted errors keep the bare name and exit 1.
pub fn hintFor(name: []const u8) ?Hint {
    for (&rules) |*rule| {
        if (std.mem.eql(u8, name, rule.name)) return .{ .text = rule.text, .exit_code = rule.exit_code };
    }
    return null;
}

/// Print an error name and, with `verbose`, static build details. The first
/// line keeps the historical `zpi: <ErrorName>` shape. No argv, environment,
/// credential, URL, project content, or child/provider output is echoed.
pub fn report(stderr: *std.Io.Writer, err: anyerror, verbose: bool) !void {
    try stderr.print("zpi: {s}\n", .{@errorName(err)});
    if (hintFor(@errorName(err))) |hint| try stderr.print("zpi: hint: {s}\n", .{hint.text});
    if (verbose) {
        try stderr.print("zpi: version {s}, optimize mode {s}\n", .{ @import("zpi").VERSION, @tagName(@import("builtin").mode) });
        try stderr.writeAll("zpi: diagnostics omit conversation, configuration, URLs and command output\n");
    }
}

const rules = [_]Rule{
    .{ .name = "UnknownOption", .text = "unrecognized option; run `zpi --help` for the complete flag list", .exit_code = 2 },
    .{ .name = "MissingValue", .text = "an option is missing its value; run `zpi --help` for accepted forms", .exit_code = 2 },
    .{ .name = "AcpPromptArguments", .text = "--mode acp serves ACP over stdin/stdout and takes no prompt, @file or --image arguments", .exit_code = 2 },
    .{ .name = "InvalidMode", .text = "use --mode text|json|print|rpc|acp", .exit_code = 2 },
    .{ .name = "ConflictingMode", .text = "choose one output mode: -p or --mode text|json|rpc|acp", .exit_code = 2 },
    .{ .name = "EmptyPrompt", .text = "pass a prompt, pipe text on stdin, or run without arguments in a terminal for the TUI", .exit_code = 2 },
    .{ .name = "ConflictingSessionOptions", .text = "--continue, --session and --no-session cannot be combined", .exit_code = 2 },
    .{ .name = "TuiDisabled", .text = "this binary was built with -Dtui=none; use -p, --mode json or --mode rpc", .exit_code = 2 },
    .{ .name = "InvalidSecurityMode", .text = "choose --security compatibility or --security secure" },
    .{ .name = "InvalidCapability", .text = "use an exact capability ID such as filesystem.read (see docs/spec/security-capabilities.md)" },
    .{ .name = "InvalidSecurityPolicy", .text = "pass a policy file with version 1 JSON and a grants array containing valid persistent rules" },
    .{ .name = "InvalidAuditPath", .text = "--audit-log needs a writable path to a private regular file" },
    .{ .name = "AuditIdExhausted", .text = "the audit event sequence is exhausted. Start a new audit run" },
    .{ .name = "InvalidAuditTime", .text = "check the system clock for a timestamp within the audit format range" },
    .{ .name = "SecureModeRequiresAuditLog", .text = "secure mode requires --audit-log PATH so decisions can be recorded" },
    .{ .name = "RequestGrantRequiresAuditLog", .text = "one-shot grants require --audit-log PATH for durable authorization records" },
    .{ .name = "PersistentPolicyRequiresSecureMode", .text = "use --security-policy with --security secure and --audit-log PATH" },
    .{ .name = "InsecureSecurityPolicyPermissions", .text = "use a regular policy file you own with one hard link and owner-only permissions" },
    .{ .name = "SecurityPolicyTooLarge", .text = "reduce the policy file to 64 KiB or less" },
    .{ .name = "SecurityPolicyChanged", .text = "the policy file changed during validation. Inspect it before retrying" },
    .{ .name = "CapabilityDenied", .text = "check for an explicit deny or a missing grant for the operation" },
    .{ .name = "UnsupportedTargetScopedGrant", .text = "grant a capability without a target scope" },
    .{ .name = "AuditLogBusy", .text = "wait for the other process to release the log or select a separate log" },
    .{ .name = "InvalidAuditFile", .text = "use a regular audit file you own with one hard link and owner-only permissions" },
    .{ .name = "IncompleteAuditLog", .text = "preserve the log with the partial final record and select a valid log" },
    .{ .name = "AuditLogFailed", .text = "check write permissions and free space for the audit log" },
    .{ .name = "InvalidSandboxMode", .text = "use --sandbox off|read-only|workspace-write", .exit_code = 2 },
    .{ .name = "InvalidSandboxNetwork", .text = "use --sandbox-network off|on", .exit_code = 2 },
    .{ .name = "InvalidSandboxBackend", .text = "use --sandbox-backend auto|seatbelt|landlock|bwrap", .exit_code = 2 },
    .{ .name = "InvalidEnvIsolation", .text = "use --env-isolation inherit|strict", .exit_code = 2 },
    .{ .name = "PluginNodeMissing", .text = "install Node.js 20+ (22.18+/24+ for .mts plugins), or remove --plugin", .exit_code = 2 },
    .{ .name = "PluginHostMissing", .text = "reinstall Zpi with the packaged share/zpi/zpi-plugin-host.mjs runtime file", .exit_code = 2 },
    .{ .name = "PluginRequiresConfinement", .text = "plugins in secure mode require an active OS sandbox and strict child environment isolation", .exit_code = 2 },
    .{ .name = "PluginUnsupportedMode", .text = "first-party --plugin workers are supported in native TUI, print, JSON, and RPC modes", .exit_code = 2 },
    .{ .name = "PluginModeConflict", .text = "do not combine --plugin with pi extensions or --native-plugin in one invocation", .exit_code = 2 },
    .{ .name = "DuplicatePluginId", .text = "each explicitly selected plugin must have a unique manifest ID", .exit_code = 2 },
    .{ .name = "UnsupportedPluginVersion", .text = "the selected plugin requires an unsupported Zpi plugin API version", .exit_code = 2 },
    .{ .name = "PluginPlatformUnsupported", .text = "the executable plugin does not provide a binary entry for this OS/architecture", .exit_code = 2 },
    .{ .name = "PluginChecksumMismatch", .text = "downloaded plugin binary failed SHA-256 verification; check manifest downloads checksum", .exit_code = 1 },
    .{ .name = "InvalidUpdateArguments", .text = "use `zpi update [--check] [--version vX.Y.Z] [--plugins] [--only-plugins]`", .exit_code = 2 },
    .{ .name = "InvalidUpdateVersion", .text = "pass a valid semantic version such as `v0.3.4` or `0.3.4`", .exit_code = 2 },
    .{ .name = "UpdateChecksumMismatch", .text = "release archive failed SHA-256 verification; aborting update", .exit_code = 1 },
    .{ .name = "UpdateRefusedNonSymlink", .text = "refusing to replace a non-symlink binary at ~/.local/bin/zpi (if installed via Homebrew/system package manager, update with that tool)", .exit_code = 1 },
    .{ .name = "UpdateFailed", .text = "could not download or verify the requested Zpi release; check network access and curl/tar availability", .exit_code = 1 },
    .{ .name = "PluginHandshakeFailed", .text = "verify the plugin runtime (Node.js or executable worker binary) and Zpi plugin protocol handshake", .exit_code = 2 },
    .{ .name = "PluginSetupFailed", .text = "the plugin failed during setup; check its entry module and registration metadata", .exit_code = 1 },
    .{ .name = "PluginInvalidCatalog", .text = "a plugin registered an invalid tool or command definition", .exit_code = 1 },
    .{ .name = "PluginCommandCollision", .text = "two plugins registered the same public command name", .exit_code = 2 },
    .{ .name = "PluginToolCollision", .text = "two plugin tools or another tool source use the same public name", .exit_code = 2 },
    .{ .name = "UnknownPluginCommand", .text = "choose a loaded command from /plugin:<id>:<command> completion", .exit_code = 1 },
    .{ .name = "PluginSessionClosed", .text = "run the plugin command again in the current session", .exit_code = 1 },
    .{ .name = "PluginUnavailable", .text = "the plugin worker is no longer available; close this invocation and inspect the plugin before retrying", .exit_code = 1 },
    .{ .name = "InvalidEnvAllowlist", .text = "pass a valid environment variable name without = or NUL bytes", .exit_code = 2 },
    .{ .name = "InvalidSubagentIsolation", .text = "use --subagent-isolation shared|worktree|auto", .exit_code = 2 },
    .{ .name = "InvalidSubagentTools", .text = "subagent `tools` must be an array of up to 16 non-empty tool names", .exit_code = 1 },
    .{ .name = "InvalidSubagentModel", .text = "subagent `model` must reference a configured provider/model (see `zpi models list`)", .exit_code = 1 },
    .{ .name = "InvalidSubagentThinkingLevel", .text = "subagent `thinkingLevel` must be one of off|minimal|low|medium|high|xhigh|max", .exit_code = 1 },
    .{ .name = "InvalidGoalArguments", .text = "use `/goal [--max-iterations N] [--verify \"<cmd>\"] <objective>` or `/goal status`", .exit_code = 2 },
    .{ .name = "InvalidRewindArguments", .text = "use `/rewind [list|last|<N>] [--branch]`", .exit_code = 2 },
    .{ .name = "NoCheckpointsAvailable", .text = "no file edits have been checkpointed in this session yet", .exit_code = 1 },
    .{ .name = "UnknownCheckpoint", .text = "checkpoint id not found; run `/rewind list` to see available checkpoints", .exit_code = 1 },
    .{ .name = "InvalidMaxTurns", .text = "use --max-turns N with an integer between 1 and 10000", .exit_code = 2 },
    .{ .name = "TurnLimitExceeded", .text = "the agent ran out of turns; raise --max-turns N for long multi-step tasks or narrow the request", .exit_code = 1 },
    .{ .name = "SandboxUnavailable", .text = "no supported OS sandbox backend is available on this host (Windows has no kernel sandbox backend yet, and --security secure requires a sandbox); run without --require-sandbox/--sandbox/--security secure, or install bwrap on older Linux kernels", .exit_code = 1 },
    .{ .name = "SandboxRequired", .text = "--require-sandbox (or settings.json sandboxRequired) forbids running with --sandbox off", .exit_code = 2 },
    .{ .name = "DoctorWarnings", .text = "zpi doctor --strict reported warnings; resolve the hints above and re-run", .exit_code = 1 },
    .{ .name = "SandboxBackendUnsupported", .text = "the requested sandbox backend is not supported on this OS", .exit_code = 2 },
    .{ .name = "PathOutsideWorkspace", .text = "canonical path escapes the confined workspace", .exit_code = 1 },
    .{ .name = "SandboxWriteDenied", .text = "writes are denied in read-only sandbox mode", .exit_code = 1 },
    .{ .name = "UnattendedRequiresHeadlessMode", .text = "--unattended requires headless print, JSON, or RPC mode", .exit_code = 2 },
    .{ .name = "UnattendedRequiresSecureMode", .text = "--unattended requires --security secure", .exit_code = 2 },
    .{ .name = "UnattendedRequiresSecurityPolicy", .text = "--unattended requires an explicit private --security-policy PATH", .exit_code = 2 },
    .{ .name = "UnattendedRequiresSandbox", .text = "--unattended requires an active OS sandbox (workspace-write or read-only)", .exit_code = 2 },
    .{ .name = "UnattendedRequiresEnvIsolation", .text = "--unattended requires strict child environment isolation", .exit_code = 2 },
    .{ .name = "WorktreeRequiresGitRepository", .text = "worktree subagent isolation requires a git repository with a valid HEAD commit", .exit_code = 1 },
    .{ .name = "ProviderNotConfigured", .text = "configure a provider in models.json or choose openai/anthropic/gemini; run `zpi doctor` or `zpi auth status`", .exit_code = 2 },
    .{ .name = "InvalidModel", .text = "model ID must be nonempty and valid for the selected provider; inspect models.json or run `zpi models list`", .exit_code = 2 },
    .{ .name = "AmbiguousModelReference", .text = "model ID matches multiple providers; pass `--provider NAME --model ID` or `--model PROVIDER/ID`", .exit_code = 2 },
    .{ .name = "MissingProviderEndpoint", .text = "a configured provider needs baseUrl in models.json or --endpoint", .exit_code = 2 },
    .{ .name = "MissingCredentialEnvironment", .text = "a credential environment variable is unset or empty; run `zpi doctor` to check availability", .exit_code = 2 },
    .{ .name = "MissingProviderCredential", .text = "no credential or recognized auth header is available; run `zpi doctor` or `zpi auth status` before making a provider request", .exit_code = 2 },
    .{ .name = "InvalidCredential", .text = "credentials must be one line of at most 16 KiB; supply them via environment, models.json, or `zpi auth set`", .exit_code = 1 },
    .{ .name = "CommandCredentialUnsupported", .text = "credential commands are not executed; use $ENV_NAME interpolation or a literal value", .exit_code = 2 },
    .{ .name = "InvalidModelsConfig", .text = "models.json uses an unsupported shape; run `zpi doctor` to see which file is in effect", .exit_code = 1 },
    .{ .name = "InvalidModelsUtf8", .text = "models.json must be UTF-8 text", .exit_code = 1 },
    .{ .name = "InvalidSettings", .text = "settings.json uses an unsupported shape; fix or remove it and rerun", .exit_code = 1 },
    .{ .name = "UnsupportedProviderApi", .text = "supported api values are openai-completions, openai-responses, anthropic-messages, and gemini-generate-content", .exit_code = 1 },
    .{ .name = "InvalidAuthArguments", .text = "run `zpi auth --help` for usage (`zpi auth status|login|logout|set|remove`)", .exit_code = 2 },
    .{ .name = "InvalidProviderName", .text = "provider names must be 1..64 ASCII letters, digits, '_', '-', or '.'", .exit_code = 2 },
    .{ .name = "UnsupportedOAuthProvider", .text = "supported login providers: openai-codex, github-copilot, anthropic, gemini, openrouter, opencode-go, mcp:<name>", .exit_code = 2 },
    .{ .name = "OAuthAccessDenied", .text = "authorization was denied; retry `zpi auth login <provider>`", .exit_code = 1 },
    .{ .name = "OAuthStateMismatch", .text = "OAuth state mismatch; retry the login flow", .exit_code = 1 },
    .{ .name = "OAuthTimedOut", .text = "OAuth authorization timed out; retry `zpi auth login <provider>`", .exit_code = 1 },
    .{ .name = "McpOAuthLoginRequired", .text = "remote MCP server requires OAuth; run `zpi mcp login <name>` first", .exit_code = 1 },
    .{ .name = "McpUnauthorized", .text = "remote MCP server returned 401 Unauthorized; check headers or run `zpi mcp login <name>`", .exit_code = 1 },
    .{ .name = "McpSsrfBlocked", .text = "remote MCP or OAuth discovery/token URL targets a private/loopback address blocked by SSRF policy (pass --allow-loopback-web-fetch for local testing)", .exit_code = 1 },
    .{ .name = "InvalidSkillToolsFile", .text = "skill tools.json must be valid UTF-8 JSON with a bounded tools array and object schemas", .exit_code = 1 },
    .{ .name = "InvalidSkillToolExecutable", .text = "skill tool argv[0] must be a literal command or {{skill_dir}}/... path without traversal", .exit_code = 1 },
    .{ .name = "SkillToolNameCollision", .text = "a skill tool name collided with an existing tool", .exit_code = 1 },
    .{ .name = "InvalidModelsArguments", .text = "run `zpi models --help` for usage (`zpi models list|sync|set-default <provider>/<model>`)", .exit_code = 2 },
    .{ .name = "InvalidMcpArguments", .text = "run `zpi mcp --help` for usage (`zpi mcp list|add|login|remove`)", .exit_code = 2 },
    .{ .name = "InvalidPluginArguments", .text = "run `zpi plugin --help` for usage (`zpi plugin list|add|install|update|remove|run|init`)", .exit_code = 2 },
    .{ .name = "PluginInstallFailed", .text = "plugin installation failed; check git availability, source URL/path, --subdir/--ref, and manifest validity", .exit_code = 1 },
    .{ .name = "PluginNotFound", .text = "no configured plugin matched that ID or path; run `zpi plugin list`", .exit_code = 1 },
    .{ .name = "PluginNotApp", .text = "only standalone `kind: \"app\"` plugins can be launched via `zpi plugin run`", .exit_code = 2 },
    .{ .name = "WebPluginNotInstalled", .text = "optional zpi-web plugin is not installed; install it with `zpi plugin install syuchua/zpi-plugins/plugins/web`", .exit_code = 1 },
    .{ .name = "InvalidSessionsArguments", .text = "run `zpi sessions --help` for usage (`zpi sessions list|export`)", .exit_code = 2 },
    .{ .name = "InvalidCompletionArguments", .text = "run `zpi completion --help` for usage (`zpi completion bash|zsh|fish`)", .exit_code = 2 },
    .{ .name = "InvalidOutputSchema", .text = "--output-schema must point to a readable JSON Schema file (max 64 KiB) using the supported schema subset", .exit_code = 2 },
    .{ .name = "OutputSchemaValidationFailed", .text = "the model response did not conform to --output-schema after self-repair retries", .exit_code = 1 },
    .{ .name = "InvalidMcpConfig", .text = "mcp.json must be a UTF-8 JSON object with an `mcpServers` map of stdio or remote http/sse entries", .exit_code = 1 },
    .{ .name = "McpConfigTooLarge", .text = "mcp.json exceeds the 1 MiB limit", .exit_code = 1 },
    .{ .name = "McpServerNotFound", .text = "no MCP server with that name was found in mcp.json", .exit_code = 1 },
    .{ .name = "InvalidAgentDirectory", .text = "PI_CODING_AGENT_DIR must be a UTF-8 path without NUL bytes", .exit_code = 2 },
    .{ .name = "MissingHome", .text = "a ~ path needs HOME to be set", .exit_code = 2 },
    .{ .name = "FileNotFound", .text = "a referenced file is missing; check --session, --models-file, --image and @file paths", .exit_code = 2 },
    .{ .name = "AccessDenied", .text = "permission denied for a referenced path", .exit_code = 2 },
    .{ .name = "NotDir", .text = "a referenced path component is not a directory", .exit_code = 2 },
    .{ .name = "InvalidSessionDirectory", .text = "--session-dir needs a local directory path", .exit_code = 2 },
    .{ .name = "InvalidForkSessionArguments", .text = "use `zpi --fork-session SOURCE --session DESTINATION` to copy committed history into a new independent writable session; this mode cannot be combined with `-p`", .exit_code = 2 },
    .{ .name = "SameSessionPath", .text = "choose a different destination path; a fork must never overwrite its source", .exit_code = 2 },
    .{ .name = "SessionBusy", .text = "this session is locked for writing by another Zpi process. Use `zpi --fork-session SOURCE --session DESTINATION` to continue from an independent snapshot" },
    .{ .name = "UnsupportedSessionDirectoryUrl", .text = "--session-dir needs a local directory path, not a URL", .exit_code = 2 },
    .{ .name = "StdinTooLarge", .text = "piped stdin is limited to 1 MiB of UTF-8 text", .exit_code = 1 },
    .{ .name = "InvalidStdinUtf8", .text = "piped stdin must be UTF-8 text", .exit_code = 1 },
    .{ .name = "UnsupportedImageType", .text = "--image accepts PNG, JPEG, GIF or WebP files, up to 8 files and 2 MiB total", .exit_code = 1 },
    .{ .name = "RipgrepNotInstalled", .text = "the grep tool needs `rg` on PATH; run `zpi doctor`", .exit_code = 1 },
    .{ .name = "FdNotInstalled", .text = "the find tool needs `fd` or `fdfind` on PATH; run `zpi doctor`", .exit_code = 1 },
    .{ .name = "HttpRequestFailed", .text = "the provider request failed; check connectivity, endpoint and credentials (`zpi doctor` checks presence only)", .exit_code = 1 },
    .{ .name = "HttpConnectionClosing", .text = "the provider or proxy closed the connection before sending response headers. Check provider and proxy logs for disconnects or upstream time limits", .exit_code = 1 },
    .{ .name = "RequestTimeout", .text = "the provider request exceeded Zpi's end-to-end deadline, including streaming time", .exit_code = 1 },
    .{ .name = "HttpStatusError", .text = "the provider rejected the request; check provider, model and credentials", .exit_code = 1 },
    .{ .name = "ConnectionTimedOut", .text = "the provider connection timed out; check network and endpoint", .exit_code = 1 },
    .{ .name = "TlsInitializationFailed", .text = "TLS setup failed; check SSL_CERT_FILE and system certificate stores", .exit_code = 1 },
    .{ .name = "MissingPiSdk", .text = "-e/--extension also needs --pi-sdk pointing at an installed pi SDK", .exit_code = 2 },
    .{ .name = "PiSdkDependencyNotFound", .text = "the pi SDK directory is missing @earendil-works/pi-ai; reinstall it or run `zpi doctor`", .exit_code = 1 },
    .{ .name = "PiSdkDependencyVersionDrift", .text = "the installed pi-ai version differs from the SDK; reinstall matching versions", .exit_code = 1 },
    .{ .name = "InvalidExtensionHandshake", .text = "the extension host reported an unsupported SDK or protocol; check `zpi doctor`", .exit_code = 1 },
    .{ .name = "ExtensionHostFailed", .text = "the extension host failed; check Node availability and --pi-sdk (host output is never printed)", .exit_code = 1 },
    .{ .name = "ExtensionHostDisconnected", .text = "the extension host exited unexpectedly during startup or execution; verify Node and --pi-sdk with `zpi doctor`", .exit_code = 1 },
    .{ .name = "ExtensionHostRejected", .text = "the extension host rejected loading or running the extension; verify extension exports and compatibility", .exit_code = 1 },
    .{ .name = "ExtensionHostTimeout", .text = "the extension host timed out and was terminated", .exit_code = 1 },
    .{ .name = "InvalidExtensionPaths", .text = "each -e/--extension path must point to an existing regular file (max 64)", .exit_code = 2 },
    .{ .name = "InvalidExtensionConfig", .text = "--pi-sdk must point to an installed pi SDK directory (containing package.json) and the host script must exist", .exit_code = 2 },
    .{ .name = "PiSessionTooLarge", .text = "pi sessions are limited to 32 MiB on import; split or trim the transcript before converting", .exit_code = 1 },
    .{ .name = "TooManyPiSessionEntries", .text = "pi sessions are limited to 100000 entries on import", .exit_code = 1 },
    .{ .name = "SessionRecordTooLarge", .text = "a single session record exceeds the per-record limit; the transcript contains an oversized message", .exit_code = 1 },
    .{ .name = "TooManyPiToolCalls", .text = "a single assistant record has more tool calls than the import limit allows", .exit_code = 1 },
    .{ .name = "PiSessionNotRegularFile", .text = "--import-pi-session needs a regular file, not a directory, symlink or special file", .exit_code = 2 },
    .{ .name = "UnsupportedPiSessionContent", .text = "the pi transcript contains unsupported content (such as embedded images, encryptedContent, or malformed tool calls) that cannot be imported", .exit_code = 1 },
    .{ .name = "UnsupportedPiSessionVersion", .text = "only pi v3 session transcripts are supported for import", .exit_code = 1 },
};

test "diagnostics keep the error-name line and add static detail only when verbose" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try report(&out.writer, error.SomeUnlistedError, false);
    try std.testing.expectEqualStrings("zpi: SomeUnlistedError\n", out.written());
    // Listed errors show their hint by default; only the build-metadata block is verbose-gated.
    out.clearRetainingCapacity();
    try report(&out.writer, error.FileNotFound, false);
    try std.testing.expect(std.mem.startsWith(u8, out.written(), "zpi: FileNotFound\n"));
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "zpi: hint: a referenced file is missing") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "optimize mode") == null);
    out.clearRetainingCapacity();
    try report(&out.writer, error.FileNotFound, true);
    try std.testing.expect(std.mem.startsWith(u8, out.written(), "zpi: FileNotFound\n"));
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "zpi: hint: a referenced file is missing") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "optimize mode") != null);
    try std.testing.expectEqualStrings("use --mode text|json|print|rpc|acp", hintFor("InvalidMode").?.text);
    try std.testing.expectEqual(@as(u8, 2), hintFor("UnknownOption").?.exit_code);
    try std.testing.expectEqual(@as(u8, 1), hintFor("HttpRequestFailed").?.exit_code);
    inline for (.{
        "InvalidSecurityMode",                "InvalidCapability",                 "InvalidSecurityPolicy",      "InvalidAuditPath",
        "AuditIdExhausted",                   "InvalidAuditTime",                  "SecureModeRequiresAuditLog", "RequestGrantRequiresAuditLog",
        "PersistentPolicyRequiresSecureMode", "InsecureSecurityPolicyPermissions", "SecurityPolicyTooLarge",     "SecurityPolicyChanged",
        "CapabilityDenied",                   "UnsupportedTargetScopedGrant",      "AuditLogBusy",               "InvalidAuditFile",
        "IncompleteAuditLog",                 "AuditLogFailed",
    }) |name| try std.testing.expect(hintFor(name) != null);
    try std.testing.expect(hintFor("SomeUnlistedError") == null);
    try std.testing.expect(std.mem.indexOf(u8, hintFor("HttpConnectionClosing").?.text, "before sending response headers") != null);
    try std.testing.expect(std.mem.indexOf(u8, hintFor("RequestTimeout").?.text, "end-to-end deadline") != null);
    for (&rules) |*rule| {
        try std.testing.expect(rule.text.len > 0);
        try std.testing.expect(!std.mem.endsWith(u8, rule.text, " "));
    }
}
