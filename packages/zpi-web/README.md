# Zpi Web

[Setup and usage](../../docs/zpi-web.md) · [Architecture](../../docs/spec/windows-and-web.md) · [RPC protocol](../../docs/spec/zpi-rpc-v1.md)

From the repository root, build the native CLI with Zig 0.17.0 and start the workspace with Node 24.2+ and Git on macOS or Linux.

```sh
zig build
node packages/zpi-web/bridge.mjs --workspace /path/to/project
```

Open the printed URL and enter the terminal pairing code. Add `--edit` to enable manual saves in a trusted project. These saves use Node directly, outside the agent approval and audit flow. Native tools retain their secure policy.

For standalone chat, run `zig build web` and load `zig-out/zpi-web/` as an unpacked Chromium extension. The **Workspace** button opens a separately launched bridge in a new tab.

## Source layout

- `app.mjs`, `worker.mjs` and `chat.mjs` run the browser-only [WASM core](../zpi-core/).
- `bridge.mjs` starts the [RPC SDK](../zpi-rpc-sdk/) and serves a fixed set of assets from this directory. `host/turns.mjs` handles turn events and approvals. `host/files.mjs` scopes the file panel and Git operations.
- `workspace.mjs` and `panel.mjs` implement the native workspace UI. Both modes share `style.css`. There are no npm dependencies.

## Offline checks

```sh
zig build install web
node scripts/test-zpi-web.mjs
node scripts/test-zpi-web-bridge.mjs
```

The fixtures use loopback servers, synthetic messages and test credentials. The bridge test creates a temporary Git repository and starts the real CLI.
