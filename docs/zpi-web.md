# Use Zpi Web

**Zpi Web** is an optional **pure-Zig standalone app plugin** (`~555 KB`, zero Node.js required) distributed via [`syuchua/zpi-plugins`](https://github.com/syuchua/zpi-plugins/tree/main/plugins/web).

| What you want to do | Mode | Requirements |
| --- | --- | --- |
| Work in a repository, run tools, resume CLI sessions, review Git diffs, or attach screenshots | [Local workspace](#local-workspace) | macOS or Linux, Zpi `>= v0.5.7`, and Git (optional for diffs) |
| Chat in a browser with zero local CLI, including on Windows | [Browser chat](#browser-chat) | A browser, exported extension assets + `zpi-core.wasm`, and a CORS-enabled Chat Completions endpoint |

## Install

```sh
zpi plugin install syuchua/zpi-plugins/plugins/web
```

`zpi plugin install` downloads the prebuilt platform binary, verifies its SHA-256 checksum, and registers it as a `kind: "app"` plugin. Normal `zpi` terminal sessions ignore `app` plugins (zero startup overhead).

Upgrade anytime alongside other managed plugins with `zpi plugin update web` or `zpi update --plugins`.

## Local workspace

### Launch

```sh
# Start local workspace UI (read-only file panel; agent tools use native secure approvals)
zpi web --workspace /path/to/project

# Automatically open the workspace in your default browser (auto-pairs via URL fragment)
zpi web --workspace /path/to/project --open

# Enable manual file creation and saves in a trusted local repository
zpi web --workspace /path/to/project --edit --open
```

Optional `--provider`, `--model`, `--endpoint`, `--tools`, and `--no-proxy` flags configure the native `zpi --mode rpc` process.

The bridge binds to a random port on `127.0.0.1` and prints a random pairing code. With `--open`, the browser opens `http://127.0.0.1:<port>/#pair=<code>` and immediately strips the URL fragment via `history.replaceState` before connecting. Without `--open`, open the printed URL and paste the pairing code manually.

Press `Ctrl+C` in the terminal to shut down the bridge. Restarting generates a new pairing code.

### Features

- **Markdown & Thinking**: Zero-`innerHTML` DOM Markdown renderer (headings, lists, tables, blockquotes, fenced code blocks with one-click copy, and `Copy Markdown` for raw source) plus collapsible Thinking blocks.
- **Tool cards & approvals**: Live status dots (amber pulsing → green ok / red failed), concise argument summaries, elapsed timings, and interactive **Deny / Allow once / Allow session** cards.
- **Controls & stats**: Model picker (`⌘K` / `Ctrl+K`), thinking level menu, **Plan Mode** toggle, **Compact** button, live context-window & turn token/cache telemetry, **Sessions** history/resume, **Image** paste/drag-drop/upload, and manual **Light / Dark** theme toggle.
- **Files & Git diffs**: Resizable split panel with file/change filtering, **Reference** path insertion, Tab indentation in the editor, optimistic SHA-256 concurrency (`409` on stale saves), and unified **Changes** diffs against `HEAD` with one-click **Edit**.

### Permissions and privacy

Use one tab per bridge. Anyone with local access and the pairing code can control the workspace. Keep terminal output private and avoid port forwarding or public proxies.

- The agent runs in secure mode (`workspace-write` sandbox, strict environment isolation, disabled child networking, plugins/MCP disabled), with audit records written to `~/.zpi/web/audit.jsonl`.
- Manual file editing is read-only by default; `--edit` writes directly from the local `zpi-web` process outside agent tool approvals. Use `--edit` only in a trusted local repository.

## Browser chat

Export the standalone Chromium MV3 extension / static page from the installed plugin (using `zpi-core.wasm` downloaded from [GitHub Releases](https://github.com/syuchua/zpi/releases/latest) or built via `zig build wasm`), or try it directly online at **[zpiagent.com/playground](https://zpiagent.com/playground/)**:

```sh
zpi web --export-extension ./zpi-web-ext --wasm ./zig-out/bin/zpi-core.wasm
```

- **Chrome or Edge** — Open `chrome://extensions` or `edge://extensions`, enable developer mode, choose **Load unpacked**, and select `./zpi-web-ext`.
- **Local page** — Serve `./zpi-web-ext` on `127.0.0.1` and visit `http://127.0.0.1:8080/`.

Enter a full HTTPS or loopback Chat Completions URL (CORS + SSE streaming required) and a model ID. Messages go directly from the browser worker (`zpi-core.wasm`) to your provider; credentials never enter WASM state and the extension requests no host permissions.

## Troubleshooting

| Symptom | What to check |
| --- | --- |
| `WebPluginNotInstalled` | Run `zpi plugin install syuchua/zpi-plugins/plugins/web`. |
| The bridge exits at startup | Verify the native CLI works with `zpi doctor`. Check credentials and secure sandbox support. |
| Pairing fails | Use the exact printed `http://127.0.0.1:PORT` URL and the code from the current process. |
| Changes are unavailable | Check that `git` is installed, the workspace is inside a repository, and the patch is smaller than 1 MiB. |

See the [Windows and web spec](spec/windows-and-web.md) for the platform roadmap and [`syuchua/zpi-plugins/plugins/web`](https://github.com/syuchua/zpi-plugins/tree/main/plugins/web) for plugin source and tests.
