#!/bin/sh
# Build, package and smoke-test a release binary.
set -eu
if [ "$#" -ne 2 ]; then
    printf '%s\n' 'Usage: sh scripts/build-release.sh ARCHIVE_BASENAME OUTPUT_DIRECTORY' >&2
    exit 2
fi
name=$1
out=$2
case "$name" in
    -*|*[!A-Za-z0-9._-]*|'') printf '%s\n' 'Archive basename contains unsupported characters.' >&2; exit 2 ;;
esac
case "$name" in
    *.tar.gz|*.zip) ;;
    *) printf '%s\n' 'Archive basename must end in .tar.gz or .zip.' >&2; exit 2 ;;
esac
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
mkdir -p "$out"
out=$(CDPATH= cd -- "$out" && pwd)
for dest in "$out/$name" "$out/$name.sha256"; do
    if [ -e "$dest" ] || [ -L "$dest" ]; then
        printf '%s\n' 'Refusing to overwrite an existing release archive or checksum.' >&2
        exit 1
    fi
done
stage=$(mktemp -d "$out/.zpi-release.XXXXXX")
trap 'rm -rf "$stage"' EXIT
cd "$root"
version=$(zig version)
if [ "$version" != 0.17.0 ]; then
    printf 'Release builds require Zig 0.17.0 (found %s).\n' "$version" >&2
    exit 1
fi
release_optimize=${ZPI_RELEASE_OPTIMIZE:-ReleaseSmall}
release_tui=${ZPI_RELEASE_TUI:-native}
case "$release_optimize" in
    ReleaseSmall|ReleaseSafe|ReleaseFast) ;;
    *) printf 'Unsupported ZPI_RELEASE_OPTIMIZE: %s\n' "$release_optimize" >&2; exit 2 ;;
esac
case "$release_tui" in
    native|none) ;;
    *) printf 'Unsupported ZPI_RELEASE_TUI: %s\n' "$release_tui" >&2; exit 2 ;;
esac
set -- "-Doptimize=$release_optimize" -Dcpu=baseline -Dstrip "-Dtui=$release_tui" --prefix "$stage/prefix" --summary all
if [ -n "${ZPI_RELEASE_TARGET:-}" ]; then
    set -- "$@" "-Dtarget=$ZPI_RELEASE_TARGET"
fi
if [ "${ZPI_RELEASE_SKIP_PRECHECKS:-0}" != 1 ]; then
    zig fmt --check build.zig build.zig.zon src
    python3 tests/unit/test-package-release.py
fi
zig build "$@"
cp LICENSE "$stage/prefix/LICENSE"
case "$name" in
    *.zip)
        cp README.md "$stage/prefix/README.md"
        root_name=zpi
        if [ -n "${ZPI_RELEASE_VERSION:-}" ]; then root_name=${name%.zip}; fi
        ;;
    *.tar.gz)
        root_name=zpi
        if [ -n "${ZPI_RELEASE_VERSION:-}" ]; then root_name=${name%.tar.gz}; fi
        ;;
esac
python3 scripts/package-release.py "$stage/prefix" "$stage/$name" --root-name "$root_name" > "$stage/$name.sha256"

if [ "${ZPI_RELEASE_BUILD_ONLY:-0}" != 1 ]; then
    case "$name" in
        *.tar.gz)
            smoke_mode=full
            if [ "$release_tui" = none ]; then smoke_mode=runtime; fi
            sh scripts/verify-release-archive.sh "$stage/$name" "${ZPI_RELEASE_VERSION:-}" "$smoke_mode"
            ;;
        *.zip)
            printf '%s\n' 'Set ZPI_RELEASE_BUILD_ONLY=1 when cross-building Windows .zip archives on Unix.' >&2
            exit 2
            ;;
    esac
fi

python3 - "$stage/$name" "$out/$name" <<'PY'
import os
import sys

source, destination = sys.argv[1:]
os.link(source, destination)
try:
    os.link(source + '.sha256', destination + '.sha256')
except OSError:
    os.unlink(destination)
    raise
PY
printf '%s  %s\n' "$(awk 'NR == 1 { print $1 }' "$out/$name.sha256")" "$name"
printf '%s\n' "Archive: $out/$name"
printf '%s\n' "Checksum: $out/$name.sha256"
