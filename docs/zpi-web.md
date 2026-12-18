# Use Zpi Web

| What you want to do | Mode | Requirements |
| --- | --- | --- |
| Work in a repository, run tools, resume CLI sessions or review Git changes | [Local workspace](#local-workspace) | macOS or Linux, Zpi, Node 24.2+ and Git |
| Chat in a browser, including on Windows | [Browser chat](#browser-chat) | A browser, the built Web assets and a CORS-enabled Chat Completions endpoint |

Both modes use the [Zpi source tree](https://github.com/syuchua/zpi/tree/v0.5.7). The native release archives contain the CLI. The optional Web code lives under `packages/zpi-web/`. Neither mode requires an npm install.

## Local workspace

### Start with an installed CLI

Run `zpi --version` and `node --version` to check the versions. Use `zpi init` to configure the native provider if needed. Get the matching source and launch the bridge from its root.

```sh
git clone --depth 1 --branch v0.5.7 https://github.com/syuchua/zpi.git zpi-0.5.7
cd zpi-0.5.7
node packages/zpi-web/bridge.mjs --binary "$(command -v zpi)" --workspace /path/to/project
```

Replace `/path/to/project` with the absolute path to a trusted local checkout. The bridge serves one workspace on a random port at `127.0.0.1`. Open the printed URL in a browser and paste the pairing code from the same terminal. You can also use **Workspace** in the browser extension and paste the URL there.

Leave the terminal open while working. Reloading the page requires the pairing code again. Press Ctrl+C in the terminal to shut down the bridge. A restart generates a new code.

### Start from an existing source checkout

Build the CLI with Zig 0.17.0 and run the bridge. The launcher prefers `zig-out/bin/zpi` and falls back to `zpi` on PATH.

```sh
zig build
node packages/zpi-web/bridge.mjs --workspace /path/to/project
```

Optional `--provider`, `--model` and `--endpoint` configure the native process. Use native configuration or environment variables for provider keys. Only use endpoints you trust with those credentials.

### Chat and review a change

1. Ask Zpi to explain a file. Expand a tool card to see the arguments and result. When asked for permission, check the target and choose **Deny**, **Allow once** or **Allow session**.
2. Open **Files** to browse folders. Select a UTF-8 text file, then choose **Reference** to insert its relative path into the prompt. Only the saved file is visible to the agent.
3. After an edit, open **Changes** and select a path to see a unified diff against HEAD. Green lines show additions and red lines show deletions. Untracked files appear as additions. Select **↻** to refresh after an external edit.
4. Use the model picker and thinking menu to change the active configuration. **Sessions** reopens recent conversations for this workspace. The page displays up to 60 recent messages, with up to 65,536 characters per message. The native process retains the session on disk.
5. **Stop** or closing the tab cancels the active turn and denies pending approvals. Completed tool effects remain on disk. **Copy Markdown** copies the displayed assistant source.

### Edit files manually

The file panel opens read-only. To create or save files from the browser, restart the bridge with `--edit`.

```sh
node packages/zpi-web/bridge.mjs --workspace /path/to/project --edit
```

Open a directory and select **＋ File** or open an existing file. Save with **Save**, Ctrl+S or Cmd+S. If the file changed on disk, copy your draft before refreshing, then reapply your edits. The editor rejects stale saves. Files with mixed line endings open read-only.

The file panel accepts UTF-8 text up to 256 KiB. It excludes hidden paths, links, some credential filenames and selected build or dependency directories. These filters cannot identify every sensitive file. Lists show up to 500 entries and patch rendering shows up to 5,000 lines.

### Permissions and privacy

Use one tab per bridge. Anyone with local access and the pairing code can control the workspace. Keep terminal output private and avoid port forwarding or a public proxy.

- The agent uses secure mode, workspace-write sandboxing, strict environment isolation and disabled child networking. The bridge grants RPC control. Native approval policy and existing user grants apply to agent tools. Configured plugins and MCP servers are disabled. Audit records go to `~/.zpi/web/audit.jsonl`.
- The read-only default applies to manual file editing. Agent writes remain subject to the native policy. **Manual saves use the Node process directly and bypass agent approvals and auditing.** Use this mode only in a trusted local repository. The panel does not isolate files from other processes running on the host.

## Browser chat

Use Zig 0.17.0 in the source checkout to run `zig build web`. The output is `zig-out/zpi-web/`. You can copy that directory to another machine, including a Windows machine, without installing a native CLI there.

- **Chrome or Edge** — Open `chrome://extensions` or `edge://extensions`, enable developer mode, choose **Load unpacked** and select the output directory. Click the Zpi Web action to open a tab.
- **Local page** — Run `python3 -m http.server 8080 --bind 127.0.0.1 --directory zig-out/zpi-web` and visit <http://127.0.0.1:8080/>.

Enter a full Chat Completions URL, for example `http://127.0.0.1:11434/v1/chat/completions`, and a model ID available on that server. Supply a bearer token only when required. Prefer a short-lived, restricted token. The endpoint must support SSE streaming and allow CORS from the page or extension origin, including preflight for JSON and Authorization.

The [WASM core](../packages/zpi-core/) runs in a dedicated worker. Messages go directly to the chosen provider over HTTPS or loopback HTTP. The app omits browser credentials and rejects redirects. The extension asks for no host permissions and injects no page scripts.

Stopping a turn restores the prompt and the previous successful in-memory conversation. **New chat** clears the token and unlocks the model and endpoint. Reloading discards the browser conversation. The provider may retain requests. Browser chat has no local tools and does not import native sessions.

## Troubleshooting

| Symptom | What to check |
| --- | --- |
| The bridge exits at startup | Verify the native CLI works with `zpi doctor`. Check the binary path, model, credentials and secure sandbox support. |
| Pairing fails | Use the exact printed `http://127.0.0.1:PORT` URL and the code from the current bridge process. |
| Changes are unavailable | Check that Git is installed, the workspace belongs to a repository and the patch is smaller than 1 MiB. |
| Browser chat cannot read the stream | Check the complete endpoint path, CORS and SSE support. For providers that reject browser origins, use the local workspace with native credentials. |
| Clipboard access fails | Use a secure context or localhost. Select the text manually if your browser denies clipboard writes. |

See the [Windows and web spec](spec/windows-and-web.md) for the platform roadmap and the [Web package](../packages/zpi-web/) for development checks.
