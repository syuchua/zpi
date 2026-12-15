# TUI module boundaries

`src/tui.zig` is the application coordinator. It connects the agent callbacks,
session state, terminal input loop, command dispatch, and live-turn lifecycle.

The `src/tui/` directory owns reusable terminal and interaction behavior.

- `editor.zig` owns prompt-buffer state, cursor movement, multiline paste
  folding, command/path completion, history navigation, and editor painting.
  Completion receives only the command list and working directory it needs.
- `terminal.zig` owns raw terminal mode, byte input buffering, terminal size,
  UTF-8 display width, and safe terminal output.
- `renderer.zig` and `fullscreen_render.zig` own retained rendering and
  transcript layout.
- `mouse_interaction.zig` owns fullscreen hit-testing, prompt cursor placement,
  task-drawer interaction, transcript selection, and scroll navigation.
- `components/` contains focused widgets and transcript primitives. The prompt
  overlay component owns prompt, loader, and pending-message layout during an
  active turn.
- `components/search.zig` owns bounded transcript-search state, result refresh,
  focus preservation, and wrapped result navigation.
- `command_palette.zig` and `pickers.zig` own searchable command menus and
  selection flows.
- `commands.zig` contains slash-command parsing, help text, and output-lifetime
  policy.

The dependency direction is from the coordinator into these modules. Reusable
modules receive the smallest context they need and do not depend on `Submit` or
agent-session implementation details. The next extraction target is the
live-turn screen lifecycle, which still resides in `src/tui.zig` because it
coordinates concurrent tool output and queued user input.
