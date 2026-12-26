#!/bin/sh
# Verify a pre-built Zpi Unix release archive (.tar.gz + .sha256) on target OS/container.
set -eu
if [ "$#" -lt 1 ] || [ "$#" -gt 3 ]; then
    printf '%s\n' 'Usage: sh scripts/verify-release-archive.sh ARCHIVE_PATH [EXPECTED_VERSION] [full|runtime]' >&2
    exit 2
fi
archive_in=$1
expected_version=${2:-${ZPI_RELEASE_VERSION:-}}
smoke_mode=${3:-${ZPI_RELEASE_SMOKE_MODE:-full}}
archive_dir=$(CDPATH= cd -- "$(dirname -- "$archive_in")" && pwd)
name=$(basename -- "$archive_in")
archive="$archive_dir/$name"
checksum="$archive.sha256"
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)

case "$name" in
    *.tar.gz) ;;
    *) printf 'Expected a .tar.gz archive, got %s\n' "$name" >&2; exit 2 ;;
esac
if [ ! -f "$archive" ] || [ ! -f "$checksum" ]; then
    printf 'Missing release archive or checksum: %s\n' "$archive" >&2
    exit 1
fi

(
    cd "$archive_dir"
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum -c "$name.sha256"
    else
        shasum -a 256 -c "$name.sha256"
    fi
)

stage=$(mktemp -d "${TMPDIR:-/tmp}/zpi-verify.XXXXXX")
trap 'rm -rf "$stage"' EXIT
mkdir "$stage/unpacked"
tar -xzf "$archive" -C "$stage/unpacked"

if [ -n "$expected_version" ]; then
    root_name=${name%.tar.gz}
else
    root_name=zpi
fi
binary="$stage/unpacked/$root_name/bin/zpi"
if [ ! -x "$binary" ]; then
    printf 'Expected executable at %s\n' "$binary" >&2
    exit 1
fi

cd "$root"
if [ -n "${ZPI_RELEASE_MACOS_MIN:-}" ]; then
    xcrun vtool -show-build "$binary" | awk -v expected="$ZPI_RELEASE_MACOS_MIN" '
        $1 == "minos" && $2 == expected { print; found = 1 } END { exit !found }'
    sw_vers -productVersion
fi
if [ -n "${ZPI_RELEASE_CONTAINER_IMAGE:-}" ]; then
    platform=${ZPI_RELEASE_CONTAINER_PLATFORM:?Set the container platform}
    case "$ZPI_RELEASE_CONTAINER_IMAGE" in
        quay.io/pypa/manylinux2014_*) runtime_kind=gnu ;;
        alpine:*) runtime_kind=musl ;;
        *) printf 'Unsupported release runtime image.\n' >&2; exit 1 ;;
    esac
    docker_args="--rm --platform $platform"
    node_mount=
    if [ "$runtime_kind" = gnu ] && [ "${ZPI_RELEASE_TEST_PLUGIN_EXAMPLES:-0}" = 1 ]; then
        host_node=$(command -v node) || { printf '%s\n' 'Node 24 is required for release plugin-example tests.' >&2; exit 1; }
        node_mount="-v $host_node:/opt/zpi/node:ro"
    fi
    # Deliberately split the fixed Docker options and the trusted executable path.
    # The runner-provisioned Node binary is mounted only for the GNU smoke container.
    # shellcheck disable=SC2086
    docker run $docker_args -e ZPI_RELEASE_TEST_PLUGIN_EXAMPLES $node_mount \
        -v "$stage/unpacked:/release:ro" -v "$root:/source:ro" -w /source \
        "$ZPI_RELEASE_CONTAINER_IMAGE" sh -ec '
            case "$1" in
                gnu)
                    getconf GNU_LIBC_VERSION
                    test "$(getconf GNU_LIBC_VERSION)" = "glibc 2.17"
                    export PATH=/opt/python/cp312-cp312/bin:/opt/zpi:$PATH
                    ;;
                musl)
                    if [ "$4" = full ]; then
                        apk add --no-cache python3 ripgrep fd bash ca-certificates openssl nodejs
                        node --version
                    fi
                    ;;
                *) exit 2 ;;
            esac
            sh /source/tests/e2e/smoke-release.sh "$2" "$3" "$4"
            if [ "$1" = musl ] && [ "$4" = full ] && [ "${ZPI_RELEASE_TEST_PLUGIN_EXAMPLES:-0}" = 1 ]; then
                ZPI_TEST_BINARY="$2" python3 /source/tests/integration/test-zpi-plugin-cli.py --examples-only
            fi
        ' sh "$runtime_kind" "/release/$root_name/bin/zpi" "$expected_version" "$smoke_mode"
else
    sh tests/e2e/smoke-release.sh "$binary" "$expected_version" "$smoke_mode"
fi
if [ "$smoke_mode" = full ] && [ "${ZPI_RELEASE_TEST_PLUGIN_EXAMPLES:-0}" = 1 ] &&
    { [ -z "${ZPI_RELEASE_CONTAINER_IMAGE:-}" ] || [ "$runtime_kind" = gnu ]; }; then
    ZPI_TEST_BINARY="$binary" python3 tests/integration/test-zpi-plugin-cli.py --examples-only
fi
