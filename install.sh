#!/bin/sh
# Parse the complete script before running it when streamed into sh.
{
set -eu

# ANSI palette (enabled only on interactive TTY unless NO_COLOR is set)
if [ -z "${NO_COLOR:-}" ] && [ "${TERM:-}" != "dumb" ] && { [ -t 1 ] || [ -n "${CLICOLOR_FORCE:-}" ]; }; then
    c_reset=$(printf '\033[0m')
    c_bold=$(printf '\033[1m')
    c_dim=$(printf '\033[2m')
    c_green=$(printf '\033[32m')
    c_cyan=$(printf '\033[36m')
    c_red=$(printf '\033[31m')
    case ${TERM:-} in
        *256color*|*truecolor*|*direct*|xterm-ghostty|xterm-kitty|wezterm)
            c_amber=$(printf '\033[38;5;214m')
            ;;
        *)
            c_amber=$(printf '\033[33m')
            ;;
    esac
else
    c_reset=
    c_bold=
    c_dim=
    c_green=
    c_cyan=
    c_red=
    c_amber=
fi

banner() {
    printf '\n'
    printf '  %s▀▀▀▀▀█  █████▄  ▀█▀%s   %szpi installer%s\n' "$c_amber$c_bold" "$c_reset" "$c_bold" "$c_reset"
    printf '  %s   ▄█▀  ██  ██   █ %s   %sNative Zig Terminal Coding Agent%s\n' "$c_amber$c_bold" "$c_reset" "$c_dim" "$c_reset"
    printf '  %s ▄█▀    █████▀   █ %s   %shttps://zpiagent.com%s\n' "$c_amber$c_bold" "$c_reset" "$c_dim" "$c_reset"
    printf '  %s█▄▄▄▄▄  ██      ▄█▄%s\n\n' "$c_amber$c_bold" "$c_reset"
}

step() {
    printf '  %s→%s %-12s %s\n' "$c_amber" "$c_reset" "$1" "$2"
}

ok() {
    printf '  %s✓%s %-12s %s\n' "$c_green$c_bold" "$c_reset" "$1" "$2"
}

warn() {
    printf '  %s!%s %-12s %s\n' "$c_amber$c_bold" "$c_reset" "$1" "$2"
}

usage() {
    printf '%s\n' 'Usage: install.sh [--headless] [--with-search-tools | --without-search-tools]' \
        'Set ZPI_VERSION to select a release. The default is the latest stable release.' \
        'Set ZPI_HEADLESS=1 or pass --headless on Linux to install the smaller no-TUI build.'
}

fail() {
    if [ -z "${NO_COLOR:-}" ] && [ "${TERM:-}" != "dumb" ] && [ -t 2 ]; then
        printf '  \033[31;1m✗\033[0m zpi installer: %s\n' "$1" >&2
    else
        printf 'zpi installer: %s\n' "$1" >&2
    fi
    exit 1
}

search_tools=ask
headless=0
case ${ZPI_HEADLESS:-} in
    1|true|yes) headless=1 ;;
    ''|0|false|no) ;;
    *) fail 'Expected ZPI_HEADLESS to be 1/true or 0/false.' ;;
esac
while [ "$#" -gt 0 ]; do
    case $1 in
        --with-search-tools) search_tools=install ;;
        --without-search-tools) search_tools=skip ;;
        --headless) headless=1 ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
    shift
done

banner

case $(uname -m) in
    arm64|aarch64) arch=arm64 ;;
    x86_64|amd64) arch=x64 ;;
    *) fail 'Supported CPU architectures are x86-64 and ARM64.' ;;
esac
os=$(uname -s)
case $os in
    Darwin)
        if [ "$headless" = 1 ]; then
            fail 'Prebuilt headless archives are published for Linux only. On macOS, build with: zig build -Dtui=none'
        fi
        platform=macos-$arch
        ;;
    Linux)
        if getconf GNU_LIBC_VERSION >/dev/null 2>&1; then
            libc=gnu
        else
            ldd_version=$(ldd --version 2>&1 || :)
            case $ldd_version in
                *musl*) libc=musl ;;
                *GLIBC*|*'GNU libc'*) libc=gnu ;;
                *) fail 'Could not identify the Linux C library. Select an archive manually.' ;;
            esac
        fi
        platform=linux-$arch-$libc
        if [ "$headless" = 1 ]; then
            platform=$platform-headless
        fi
        ;;
    *) fail 'Supported operating systems are macOS and Linux.' ;;
esac

for tool in curl tar; do
    command -v "$tool" >/dev/null 2>&1 || fail "Required utility missing: $tool."
done
if command -v sha256sum >/dev/null 2>&1; then
    hash_archive() { sha256sum < "$1"; }
elif command -v shasum >/dev/null 2>&1; then
    hash_archive() { shasum -a 256 < "$1"; }
else
    fail 'Install sha256sum or shasum to verify the release archive.'
fi

repo_url=https://github.com/syuchua/zpi
get_https() {
    curl -q --proto '=https' --proto-redir '=https' -fsSL --retry 3 \
        --connect-timeout 15 --max-time 300 "$@"
}

step 'Target' "${c_bold}${platform}${c_reset}"

version=${ZPI_VERSION:-}
if [ -z "$version" ]; then
    latest_url=$repo_url/releases/latest
    release_url=$(get_https -o /dev/null -w '%{url_effective}' "$latest_url")
    case $release_url in
        "$repo_url"/releases/tag/v*) version=${release_url##*/} ;;
        *) fail 'Could not resolve the latest GitHub release.' ;;
    esac
fi
version=${version#v}
printf '%s\n' "$version" | awk 'NR != 1 || $0 !~ /^[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9.-]+)?$/ { bad = 1 } END { exit (NR != 1 || bad) }' ||
    fail 'Expected ZPI_VERSION in the form vMAJOR.MINOR.PATCH.'

step 'Release' "${c_amber}v${version}${c_reset}"

umask 077
local_root=${HOME:?HOME must be set}/.local
opt_dir=$local_root/opt/zpi
bin_dir=$local_root/bin
link=$bin_dir/zpi
if [ -e "$link" ] && [ ! -L "$link" ]; then
    fail "Refusing to replace a non-symlink at $link."
fi
mkdir -p "$opt_dir" "$bin_dir"
release=zpi-$version-$platform
archive=$release.tar.gz
base_url=$repo_url/releases/download/v$version
tmp=$(mktemp -d "$opt_dir/.install.XXXXXX")
link_stage=
trap 'rm -rf "${tmp:?}"; if [ -n "$link_stage" ]; then rm -rf "$link_stage"; fi' EXIT
trap 'exit 1' HUP INT TERM

step 'Downloading' "${c_dim}${archive}${c_reset}"
get_https "$base_url/$archive" -o "$tmp/$archive"
get_https "$base_url/$archive.sha256" -o "$tmp/$archive.sha256"
expected=$(awk -v archive="$archive" 'NR != 1 || NF != 2 || $2 != archive || length($1) != 64 || $1 ~ /[^0-9a-f]/ { bad = 1 } { digest = $1 } END { if (NR != 1 || bad) exit 1; print digest }' "$tmp/$archive.sha256") ||
    fail 'The release checksum file has an unexpected format.'
actual=$(hash_archive "$tmp/$archive")
[ "${actual%% *}" = "$expected" ] || fail 'Release archive checksum mismatch.'
short_hash=$(printf '%s' "$expected" | awk '{ print substr($0, 1, 12) }')
ok 'Verified' "SHA-256 ${c_dim}(${short_hash}…)${c_reset}"

# Extract only known archive members into regular files we create ourselves.
package=$tmp/runtime
mkdir -p "$package/bin" "$package/include" "$package/share/zpi"
for member in bin/zpi LICENSE include/zpi_plugin.h include/zpi_plugin_runtime.h share/zpi/pi-sdk.mjs share/zpi/ts-host.mjs; do
    tar -xOzf "$tmp/$archive" "$release/$member" > "$package/$member" ||
        fail 'Release archive has an unexpected layout.'
    [ -s "$package/$member" ] || fail 'Release archive contains an empty runtime file.'
done
# Older releases omit the Zpi plugin worker.
plugin_host=share/zpi/zpi-plugin-host.mjs
if tar -tf "$tmp/$archive" "$release/$plugin_host" >/dev/null 2>&1; then
    tar -xOzf "$tmp/$archive" "$release/$plugin_host" > "$package/$plugin_host" ||
        fail 'Could not extract the Zpi plugin worker.'
    [ -s "$package/$plugin_host" ] || fail 'Release archive contains an empty plugin worker.'
    example_dir=share/zpi/examples/zpi-plugin
    mkdir -p "$package/$example_dir"
    for example in zpi-plugin.json typescript.json plugin.mjs plugin.mts zpi-plugin.d.ts; do
        tar -xOzf "$tmp/$archive" "$release/$example_dir/$example" > "$package/$example_dir/$example" ||
            fail 'Release archive is missing a Zpi plugin example file.'
        [ -s "$package/$example_dir/$example" ] || fail 'Release archive contains an empty plugin example file.'
    done
fi
chmod 700 "$package/bin/zpi"
[ "$("$package/bin/zpi" --version)" = "zpi $version" ] || fail 'Release binary version mismatch.'

# Keep installations separate from the staging area so upgrades preserve the
# working version until the new tree is ready and the symlink has been switched.
destination=$(mktemp -d "$opt_dir/$version-$platform.XXXXXX")
install_committed=0
trap 'rm -rf "${tmp:?}"; if [ -n "$link_stage" ]; then rm -rf "$link_stage"; fi; if [ "$install_committed" = 0 ] && [ "$(readlink "$link" 2>/dev/null || :)" != "$destination/runtime/bin/zpi" ]; then rm -rf "$destination"; fi' EXIT
if ! mv "$package" "$destination/runtime"; then
    rmdir "$destination"
    fail 'Could not move the validated release into place.'
fi
link_stage=$(mktemp -d "$bin_dir/.zpi-link.XXXXXX")
ln -s "$destination/runtime/bin/zpi" "$link_stage/zpi"
if [ -e "$link" ] && [ ! -L "$link" ]; then
    fail "Refusing to replace a non-symlink at $link."
fi
case $os in
    Darwin) mv -fh "$link_stage/zpi" "$link" ;;
    Linux) mv -fT "$link_stage/zpi" "$link" ;;
esac
install_committed=1

ok 'Installed' "Zpi ${c_bold}${version}${c_reset} (${platform}) → ${c_cyan}${link}${c_reset}"

case :$PATH: in
    *:"$bin_dir":*) ;;
    *)
        printf '\n'
        warn 'PATH' "Add ${c_cyan}${bin_dir}${c_reset} to PATH to run zpi:"
        printf '                 %sexport PATH="%s:$PATH"%s\n' "$c_dim" "$bin_dir" "$c_reset"
        ;;
esac

printf '\n'
printf '  %sNext steps%s\n' "$c_bold" "$c_reset"
printf '    %s1.%s Authenticate  %szpi auth login anthropic%s\n' "$c_amber" "$c_reset" "$c_cyan" "$c_reset"
printf '    %s2.%s Zig plugins   %szpi plugin install syuchua/zpi-plugins/plugins/lsp%s\n' "$c_amber" "$c_reset" "$c_cyan" "$c_reset"
printf '                     %szpi plugin install syuchua/zpi-plugins/plugins/memory%s\n' "$c_cyan" "$c_reset"
printf '    %s3.%s Verify & run  %szpi doctor && zpi%s\n' "$c_amber" "$c_reset" "$c_cyan" "$c_reset"
printf '    %s*%s  Upgrade later %szpi update%s %s(add --plugins to also update plugins)%s\n' "$c_dim" "$c_reset" "$c_dim" "$c_reset" "$c_dim" "$c_reset"
printf '\n'

need_rg=0
need_fd=0
command -v rg >/dev/null 2>&1 || need_rg=1
command -v fd >/dev/null 2>&1 || command -v fdfind >/dev/null 2>&1 || need_fd=1
if [ "$need_rg$need_fd" = 00 ]; then exit 0; fi
[ "$need_rg" = 0 ] || warn 'Optional' 'Missing rg (ripgrep), used by grep.'
[ "$need_fd" = 0 ] || warn 'Optional' 'Missing fd or fdfind, used by find.'

case $os in
    Darwin) candidates=brew ;;
    Linux) candidates='apt-get dnf pacman apk' ;;
esac
manager=
for candidate in $candidates; do
    if command -v "$candidate" >/dev/null 2>&1; then
        manager=$candidate
        break
    fi
done
[ "$search_tools" != skip ] || exit 0
[ -n "$manager" ] || { printf '  %sInstall the missing tools with your system package manager.%s\n' "$c_dim" "$c_reset"; exit 0; }

confirm_install() (
    { exec 3<> /dev/tty; } 2>/dev/null || exit 1
    printf '  %s?%s Install missing search tools using %s? [y/N] ' "$c_amber$c_bold" "$c_reset" "$manager" >&3
    IFS= read -r answer <&3 || exit 1
    case $answer in y|Y|yes|YES) exit 0 ;; *) exit 1 ;; esac
)
if [ "$search_tools" = ask ] && ! confirm_install; then exit 0; fi

set --
[ "$need_rg" = 0 ] || set -- "$@" ripgrep
if [ "$need_fd" = 1 ]; then
    case $manager in
        apt-get|dnf) set -- "$@" fd-find ;;
        *) set -- "$@" fd ;;
    esac
fi
run_system() {
    if [ "$(id -u)" = 0 ]; then "$@"; else sudo "$@"; fi
}
install_extras() {
    case $manager in
        brew) brew install "$@" ;;
        apt-get) run_system apt-get install -y "$@" ;;
        dnf) run_system dnf install -y "$@" ;;
        pacman) run_system pacman -S --needed --noconfirm "$@" ;;
        apk) run_system apk add "$@" ;;
    esac
}
if ! install_extras "$@"; then
    printf '  %s!%s Zpi is installed. The package manager could not install the optional search tools.\n' "$c_amber$c_bold" "$c_reset" >&2
fi
}
