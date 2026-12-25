# Install Zpi

Use an existing source tree to build Zpi with Zig **0.17.0**, or install an archive built for your OS, CPU architecture and C library. The build script can produce local development archives.

For release tags, CI first completes native checks on macOS x64/arm64, Linux x64/arm64, and Windows x64, then creates or verifies the tagged GitHub Release. Six macOS/Linux archive jobs, a Windows x64 ZIP job, and a WASM job build and upload their artifacts and checksums. The macOS/Linux jobs run offline smoke checks against unpacked archives. The Windows job checks the staged executable version before packaging. A failed platform can be rerun without removing other assets. `workflow_dispatch` with `refresh_release` rebuilds assets only when the tagged runtime sources match the selected default-branch revision. Uploads replace identically named assets and leave the version tag unchanged.

Install `rg` and `fd` (or `fdfind`) separately if you use the corresponding search tools. To run existing pi TypeScript extensions, provide Node and your own pi SDK (**1.5.2** or **1.6.0**) installation. The default installation includes the Zpi extension host scripts and native ABI headers. [TypeScript extension setup](spec/typescript-extension-host.md)

For a browser UI, install the optional pure-Zig [Zpi Web plugin](zpi-web.md) (`zpi plugin install syuchua/zpi-plugins/plugins/web`) and launch it with `zpi web --workspace /path/to/project --open` (zero Node.js required).

## Install with the release script

The release installer detects macOS or Linux and x64 or ARM64, selects the matching glibc or musl archive on Linux, verifies its SHA-256 checksum, and installs the validated tree under `~/.local/opt/zpi`. It switches `~/.local/bin/zpi` atomically and keeps previous version directories available for rollback. It refuses to replace a regular file at that link.

```sh
curl -fsSL https://zpiagent.com/install.sh | bash
```

(Mirror: `https://raw.githubusercontent.com/syuchua/zpi/main/install.sh`.)

The script is POSIX `sh`-compatible, so `| sh` works identically. It checks for `rg` and `fd` or `fdfind`. These are optional dependencies for the `grep` and `find` tools. With a terminal, it asks before using the detected package manager. Use `--without-search-tools` to skip the question or `--with-search-tools` to request installation explicitly.

```sh
curl -fsSL https://zpiagent.com/install.sh | bash -s -- --without-search-tools
curl -fsSL https://zpiagent.com/install.sh | bash -s -- --with-search-tools
```

Add `~/.local/bin` to `PATH` when needed:

```sh
export PATH="$HOME/.local/bin:$PATH"
```

## Install on Windows x64 preview

The Windows preview provides `zpi-VERSION-windows-x64.zip` and a matching `.sha256` file. Run the installer from PowerShell.

```powershell
irm https://zpiagent.com/install.ps1 | iex
zpi doctor
zpi --shell pwsh
```

The installer verifies the archive checksum, stores the runtime under `%LOCALAPPDATA%\Programs\zpi\opt\zpi`, copies the executable to `%LOCALAPPDATA%\Programs\zpi\bin`, and adds that directory to the user `PATH`. Restart existing terminals if they do not see the updated path. Set `ZPI_VERSION` to select a published version or `ZPI_INSTALL_ROOT` to choose a different installation root.

Install PowerShell 7 (`pwsh.exe`) or Git for Windows separately for agent shell commands. `--shell auto` prefers PowerShell 7 and then Git Bash. `--shell pwsh` and `--shell git-bash` select one explicitly. Windows PowerShell 5.1 can launch the installer, while agent shell execution requires PowerShell 7 or Git Bash. CMD and the WSL Bash launcher are excluded as agent shells. Windows ARM64 archives are not provided.

Windows has no OS sandbox backend. Compatibility mode warns and runs with the launching account's permissions. `--require-sandbox` and explicit enabled sandbox configurations fail closed. Job Objects provide child process cleanup without filesystem or network isolation. The interactive terminal, clipboard image paste, and clean-profile installation/update flows remain preview features requiring manual verification. See [Windows support](spec/windows-and-web.md).

`zpi update` downloads a verified ZIP and replaces the executable using a rename swap. To uninstall, remove the installation directory and its user `PATH` entry. Configuration and sessions remain separate under the user's `.zpi` directory.

## Install with Homebrew

```sh
brew install syuchua/tap/zpi
```

Upgrade with `brew upgrade syuchua/tap/zpi`. The formula installs `zpi`, native ABI headers, extension host scripts, and shell completions (`bash`/`zsh`/`fish`).

## Run via Container (GHCR)

Multi-arch (`linux/amd64`, `linux/arm64`) Alpine images built from the verified `musl` release archives (with `ca-certificates`, `git`, `rg`, and `fd` included) are published to GitHub Container Registry:

```sh
docker run --rm -it -e ANTHROPIC_API_KEY -v "$PWD:/workspace" ghcr.io/syuchua/zpi:latest
```

## Install a release archive

GitHub release archives cover Linux x64 and arm64 with separate glibc and musl builds, plus macOS x64 and arm64. Each versioned `.tar.gz` has a matching `.sha256` file and extracts to a version/platform-named directory containing `bin/`, `include/` and `share/`. The Windows x64 preview uses a ZIP with the same runtime directories. Linux glibc archives target glibc 2.17 and run offline CLI smoke tests in manylinux2014 containers. The search-tool scenarios run in the standard Linux CI matrix, which installs `rg` and `fd`. Musl archives are tested on Alpine 3.24. The macOS x64 binary declares a Catalina 10.15 deployment target and Apple Silicon declares a Big Sur 11.0 target. CI checks these load-command minimums and runs the binaries on current macOS runners. Execution on macOS 10.15/11 systems remains unverified. macOS/Linux release builds target baseline CPU features. Verify the checksum before extraction.

You can also build a local archive for the machine running Zig. Choose a filename that identifies its OS, architecture and, on Linux, libc. The script requires Python 3 and a filesystem that supports hard links. It runs the core offline CLI suite from the unpacked archive before creating the output files.

```sh
sh scripts/build-release.sh zpi-macos-arm64.tar.gz zig-out/release-archives
```

Run the following from the directory containing an archive you trust and its checksum. The subshell stops before extraction if verification fails or the selected prefix already exists.

```sh
(
    set -eu
    archive=zpi-macos-arm64.tar.gz
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum -c "$archive.sha256"
    else
        shasum -a 256 -c "$archive.sha256"
    fi
    zpi_prefix="$HOME/.local/opt/zpi/local-1"
    mkdir -p "$(dirname "$zpi_prefix")"
    mkdir "$zpi_prefix"
    tar -xzf "$archive" -C "$zpi_prefix" --strip-components=1
    "$zpi_prefix/bin/zpi" --version
    "$zpi_prefix/bin/zpi" --help
)
```

The archive contains `bin/zpi`, `LICENSE`, native plugin headers, and the `share/zpi` TypeScript host scripts. The installer validates the archive layout and binary version before switching the active link. It does not install Zig, Node, the pi SDK, `rg`, or `fd`/`fdfind`. Linux builds link to the target C library. For glibc and musl, choose a build compatible with the target loader and libc baseline; a macOS cross-build is not evidence of native execution or a general Linux ABI guarantee.

## Build from source

From the root of the source tree, choose a new directory dedicated to this build. `local-1` is an example directory name. Use a different name for each revision you install.

```sh
zpi_prefix="$HOME/.local/opt/zpi/local-1"
zig version
zig build --prefix "$zpi_prefix"            # ReleaseSafe by default
zig build -Doptimize=Debug --prefix "$zpi_prefix-debug"   # separate explicit Debug build
"$zpi_prefix/bin/zpi" --version
"$zpi_prefix/bin/zpi" --help
```

## Verify the installed CLI

The offline CLI test uses a temporary workspace and local fake provider. Run it from the source tree with Python 3:

```sh
ZPI_TEST_BINARY="$zpi_prefix/bin/zpi" python3 tests/integration/test-cli.py
```

For an archive install, set `zpi_prefix` to the directory where you extracted it. `python3 tests/unit/test-package-release.py` separately checks deterministic archive creation from fixed inputs.

Add the selected build's `bin` directory to `PATH` in your shell startup file, before other Zpi installation paths. Keep `bin/zpi` and `share/zpi` in the same prefix so Zpi can find the TypeScript host. A working models configuration and credentials are needed for live requests. [Build and run](../README.md#build-and-run)

```sh
export PATH="$HOME/.local/opt/zpi/local-1/bin:$PATH"
```

## Upgrade or roll back

Verify the new archive checksum and install it under a new prefix, or build a new source revision into a fresh prefix. Run the version, help, and offline CLI checks against that path before changing `PATH`. Back up persistent sessions and configuration before opening them with a new build. Wait for active sessions to close before copying their files. Older versions can reject session record versions they do not support. To roll back, point your shell back at the previous prefix and restore the session backup if the older binary cannot open data written by the newer one.

## Uninstall

Remove the selected prefix from your shell startup file, then delete the dedicated install directory you created for that build. Start a new shell to pick up the updated `PATH`. This removes the executable, host scripts, and ABI headers in that prefix. Configuration and sessions live separately, by default under `~/.zpi/agent`. See the README for the flags and environment variables that can redirect them. [Build and run](../README.md#build-and-run)
