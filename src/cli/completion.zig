//! Shell completion script generator (`zpi completion bash|zsh|fish`).
const std = @import("std");

const usage =
    \\Usage:
    \\  zpi completion <bash|zsh|fish>
    \\
    \\Examples:
    \\  eval "$(zpi completion zsh)"
    \\  eval "$(zpi completion bash)"
    \\  zpi completion fish | source
    \\
;

const bash_script =
    \\# bash completion for zpi
    \\_zpi_completions() {
    \\  local cur prev cmd
    \\  COMPREPLY=()
    \\  cur="${COMP_WORDS[COMP_CWORD]}"
    \\  prev="${COMP_WORDS[COMP_CWORD-1]}"
    \\  cmd="${COMP_WORDS[1]}"
    \\
    \\  if [[ $COMP_CWORD -eq 1 ]]; then
    \\    COMPREPLY=( $(compgen -W "doctor auth models mcp plugin web sessions completion update -p --print --mode --provider --model --thinking --cwd --session --continue --branch --tools --exclude-tools --plugin --native-plugin --security --sandbox --help --version" -- "$cur") )
    \\    return 0
    \\  fi
    \\
    \\  case "$cmd" in
    \\    auth)
    \\      if [[ $COMP_CWORD -eq 2 ]]; then
    \\        COMPREPLY=( $(compgen -W "status login logout set remove --help" -- "$cur") )
    \\      fi
    \\      ;;
    \\    models)
    \\      if [[ $COMP_CWORD -eq 2 ]]; then
    \\        COMPREPLY=( $(compgen -W "list sync set-default --help" -- "$cur") )
    \\      fi
    \\      ;;
    \\    mcp)
    \\      if [[ $COMP_CWORD -eq 2 ]]; then
    \\        COMPREPLY=( $(compgen -W "list add login remove serve --help" -- "$cur") )
    \\      fi
    \\      ;;
    \\    plugin)
    \\      if [[ $COMP_CWORD -eq 2 ]]; then
    \\        COMPREPLY=( $(compgen -W "list add install update remove run init --help" -- "$cur") )
    \\      fi
    \\      ;;
    \\    web)
    \\      COMPREPLY=( $(compgen -W "--workspace --edit --open --mcp --allow-playground --cors-origin --binary --provider --model --endpoint --export-extension --help" -- "$cur") )
    \\      ;;
    \\    update)
    \\      COMPREPLY=( $(compgen -W "--check --version --plugins --only-plugins --help" -- "$cur") )
    \\      ;;
    \\    sessions)
    \\      if [[ $COMP_CWORD -eq 2 ]]; then
    \\        COMPREPLY=( $(compgen -W "list export --help" -- "$cur") )
    \\      fi
    \\      ;;
    \\    completion)
    \\      if [[ $COMP_CWORD -eq 2 ]]; then
    \\        COMPREPLY=( $(compgen -W "bash zsh fish" -- "$cur") )
    \\      fi
    \\      ;;
    \\    *)
    \\      case "$prev" in
    \\        --mode) COMPREPLY=( $(compgen -W "text json rpc acp" -- "$cur") ); return 0 ;;
    \\        --tui-mode) COMPREPLY=( $(compgen -W "fullscreen regular" -- "$cur") ); return 0 ;;
    \\        --thinking) COMPREPLY=( $(compgen -W "off minimal low medium high xhigh max" -- "$cur") ); return 0 ;;
    \\        --security) COMPREPLY=( $(compgen -W "compatibility secure" -- "$cur") ); return 0 ;;
    \\        --sandbox) COMPREPLY=( $(compgen -W "off read-only workspace-write" -- "$cur") ); return 0 ;;
    \\        --subagent-isolation) COMPREPLY=( $(compgen -W "shared worktree auto" -- "$cur") ); return 0 ;;
    \\      esac
    \\      COMPREPLY=( $(compgen -W "-p --print --mode --tui-mode --provider --model --thinking --show-thinking --models-file --endpoint --image --cwd --session --session-dir --continue --branch --no-session --tools --exclude-tools --no-tools --no-builtin-tools --plugin --no-plugins --native-plugin --mcp-stdio --mcp-http --mcp-sse --security --security-policy --audit-log --sandbox --sandbox-network --env-isolation --subagent-isolation --unattended --max-turns --output-schema --enable-project-context --trust-project --verbose --help --version" -- "$cur") )
    \\      ;;
    \\  esac
    \\}
    \\complete -F _zpi_completions zpi
    \\
;

const zsh_script =
    \\#compdef zpi
    \\_zpi() {
    \\  local -a subcommands
    \\  subcommands=(
    \\    'doctor:Offline configuration and runtime checks'
    \\    'auth:Manage OAuth and API credentials'
    \\    'models:Browse, sync, or set default models'
    \\    'mcp:Manage stdio/HTTP/SSE MCP servers'
    \\    'plugin:Manage Zpi plugins (worker & standalone apps)'
    \\    'web:Launch optional zpi-web browser UI plugin'
    \\    'sessions:List or export saved sessions'
    \\    'completion:Generate shell completion scripts'
    \\    'update:Update zpi binary and/or managed plugins'
    \\  )
    \\  if (( CURRENT == 2 )); then
    \\    _describe -t commands 'zpi command' subcommands
    \\    _arguments \
    \\      '-p[Print final response and exit]' \
    \\      '--mode[Output mode]:mode:(text json rpc acp)' \
    \\      '--tui-mode[TUI mode]:tui_mode:(fullscreen regular)' \
    \\      '--provider[Provider ID]:provider:' \
    \\      '--model[Model ID]:model:' \
    \\      '--thinking[Thinking level]:level:(off minimal low medium high xhigh max)' \
    \\      '--cwd[Working directory]:dir:_files -/' \
    \\      '--session[Session file]:file:_files' \
    \\      '-c[Continue newest session]' \
    \\      '--continue[Continue newest session]' \
    \\      '--no-session[Keep conversation in memory]' \
    \\      '--plugin[Load local JS/TS plugin]:path:_files' \
    \\      '--native-plugin[Load native plugin]:path:_files' \
    \\      '--security[Security mode]:mode:(compatibility secure)' \
    \\      '--sandbox[Sandbox mode]:mode:(off read-only workspace-write)' \
    \\      '--help[Show help]' \
    \\      '--version[Show version]'
    \\    return
    \\  fi
    \\  case "$words[2]" in
    \\    auth) compadd status login logout set remove ;;
    \\    models) compadd list sync set-default ;;
    \\    mcp) compadd list add login remove ;;
    \\    plugin) compadd list add install update remove run init ;;
    \\    web) compadd --workspace --edit --binary --provider --model --endpoint --export-extension --help ;;
    \\    sessions) compadd list export ;;
    \\    completion) compadd bash zsh fish ;;
    \\    update) compadd --check --version --plugins --only-plugins --help ;;
    \\    *) _files ;;
    \\  esac
    \\}
    \\compdef _zpi zpi
    \\
;

const fish_script =
    \\# fish completion for zpi
    \\complete -c zpi -f -n "__fish_use_subcommand" -a "doctor" -d "Offline configuration and runtime checks"
    \\complete -c zpi -f -n "__fish_use_subcommand" -a "auth" -d "Manage OAuth and API credentials"
    \\complete -c zpi -f -n "__fish_use_subcommand" -a "models" -d "Browse, sync, or set default models"
    \\complete -c zpi -f -n "__fish_use_subcommand" -a "mcp" -d "Manage stdio/HTTP/SSE MCP servers"
    \\complete -c zpi -f -n "__fish_use_subcommand" -a "plugin" -d "Manage Zpi plugins (worker & standalone apps)"
    \\complete -c zpi -f -n "__fish_use_subcommand" -a "web" -d "Launch optional zpi-web browser UI plugin"
    \\complete -c zpi -f -n "__fish_use_subcommand" -a "sessions" -d "List or export saved sessions"
    \\complete -c zpi -f -n "__fish_use_subcommand" -a "completion" -d "Generate shell completion scripts"
    \\complete -c zpi -f -n "__fish_seen_subcommand_from auth" -a "status login logout set remove"
    \\complete -c zpi -f -n "__fish_seen_subcommand_from models" -a "list sync set-default"
    \\complete -c zpi -f -n "__fish_seen_subcommand_from mcp" -a "list add login remove"
    \\complete -c zpi -f -n "__fish_seen_subcommand_from plugin" -a "list add install update remove run init"
    \\complete -c zpi -f -n "__fish_seen_subcommand_from sessions" -a "list export"
    \\complete -c zpi -f -n "__fish_seen_subcommand_from completion" -a "bash zsh fish"
    \\complete -c zpi -s p -l print -d "Print final response and exit"
    \\complete -c zpi -l mode -x -a "text json rpc acp" -d "Output mode"
    \\complete -c zpi -l tui-mode -x -a "fullscreen regular" -d "Interactive TUI mode"
    \\complete -c zpi -l thinking -x -a "off minimal low medium high xhigh max" -d "Reasoning effort"
    \\complete -c zpi -l security -x -a "compatibility secure" -d "Security policy mode"
    \\complete -c zpi -l sandbox -x -a "off read-only workspace-write" -d "OS sandbox mode"
    \\complete -c zpi -l subagent-isolation -x -a "shared worktree auto" -d "Subagent workspace mode"
    \\complete -c zpi -l no-plugins -d "Ignore plugins configured in settings.json"
    \\complete -c zpi -s c -l continue -d "Continue newest session"
    \\complete -c zpi -s h -l help -d "Show help"
    \\complete -c zpi -s v -l version -d "Show version"
    \\
;

pub fn run(args: []const [:0]const u8, writer: *std.Io.Writer) !void {
    if (args.len == 0 or std.mem.eql(u8, args[0], "--help") or std.mem.eql(u8, args[0], "-h")) {
        try writer.writeAll(usage);
        return;
    }
    if (args.len != 1) return error.InvalidCompletionArguments;
    if (std.mem.eql(u8, args[0], "bash")) {
        try writer.writeAll(bash_script);
        return;
    }
    if (std.mem.eql(u8, args[0], "zsh")) {
        try writer.writeAll(zsh_script);
        return;
    }
    if (std.mem.eql(u8, args[0], "fish")) {
        try writer.writeAll(fish_script);
        return;
    }
    return error.InvalidCompletionArguments;
}

test "completion emits bash, zsh, and fish scripts and rejects unknown shells" {
    const a = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();

    try run(&.{"bash"}, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "complete -F _zpi_completions zpi") != null);

    out.clearRetainingCapacity();
    try run(&.{"zsh"}, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "compdef _zpi zpi") != null);

    out.clearRetainingCapacity();
    try run(&.{"fish"}, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "complete -c zpi") != null);

    try std.testing.expectError(error.InvalidCompletionArguments, run(&.{"powershell"}, &out.writer));
}
