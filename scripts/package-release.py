#!/usr/bin/env python3
"""Write a reproducible Zpi runtime archive (.tar.gz or .zip) from an install prefix."""
import argparse
import gzip
import hashlib
import os
import stat
import tarfile
import tempfile
import zipfile
from pathlib import Path


COMMON_FILES = {
    'include/zpi_plugin.h': 0o644,
    'include/zpi_plugin_runtime.h': 0o644,
    'LICENSE': 0o644,
    'share/zpi/pi-sdk.mjs': 0o644,
    'share/zpi/ts-host.mjs': 0o644,
    'share/zpi/zpi-plugin-host.mjs': 0o644,
    'share/zpi/examples/zpi-plugin/zpi-plugin.json': 0o644,
    'share/zpi/examples/zpi-plugin/typescript.json': 0o644,
    'share/zpi/examples/zpi-plugin/plugin.mjs': 0o644,
    'share/zpi/examples/zpi-plugin/plugin.mts': 0o644,
    'share/zpi/examples/zpi-plugin/zpi-plugin.d.ts': 0o644,
    'share/zpi/examples/zpi-memory-plugin/zpi-plugin.json': 0o644,
    'share/zpi/examples/zpi-memory-plugin/plugin.mjs': 0o644,
    'share/zpi/examples/zpi-native-plugin/README.md': 0o644,
    'share/zpi/examples/zpi-native-plugin/c/Makefile': 0o644,
    'share/zpi/examples/zpi-native-plugin/c/hello_plugin.c': 0o644,
    'share/zpi/examples/zpi-native-plugin/zig/build.zig': 0o644,
    'share/zpi/examples/zpi-native-plugin/zig/hello_plugin.zig': 0o644,
    'share/zpi/examples/zpi-native-plugin/zig/zpi_abi.zig': 0o644,
    'share/zpi/packages/zpi-plugin-sdk/README.md': 0o644,
    'share/zpi/packages/zpi-plugin-sdk/index.d.ts': 0o644,
    'share/zpi/packages/zpi-plugin-sdk/index.mjs': 0o644,
    'share/zpi/packages/zpi-plugin-sdk/package.json': 0o644,
    'share/zpi/packages/zpi-rpc-sdk/README.md': 0o644,
    'share/zpi/packages/zpi-rpc-sdk/index.d.ts': 0o644,
    'share/zpi/packages/zpi-rpc-sdk/index.mjs': 0o644,
    'share/zpi/packages/zpi-rpc-sdk/package.json': 0o644,
    'share/zpi/packages/zpi-rpc-sdk-py/README.md': 0o644,
    'share/zpi/packages/zpi-rpc-sdk-py/pyproject.toml': 0o644,
    'share/zpi/packages/zpi-rpc-sdk-py/zpi_rpc_sdk/__init__.py': 0o644,
    'share/zpi/packages/zpi-rpc-sdk-py/zpi_rpc_sdk/client.py': 0o644,
}

FILES = {'bin/zpi': 0o755, **COMMON_FILES}
WINDOWS_FILES = {'bin/zpi.exe': 0o755, 'README.md': 0o644, **COMMON_FILES}


def _open_regular(path):
    # Nonblocking open lets us reject a FIFO without waiting for a writer.
    fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
    try:
        metadata = os.fstat(fd)
        if not stat.S_ISREG(metadata.st_mode):
            raise ValueError(f'Expected a regular installed file: {path}')
    except Exception:
        os.close(fd)
        raise
    return os.fdopen(fd, 'rb'), metadata


def _finalize_archive(staging, output):
    staging.flush()
    os.fchmod(staging.fileno(), 0o644)
    staging.seek(0)
    digest = hashlib.sha256()
    while chunk := staging.read(64 * 1024):
        digest.update(chunk)
    os.link(staging.name, output)
    return digest.hexdigest()


def package(prefix, output, root_name='zpi'):
    # Publish the complete archive without replacing a previous build.
    with tempfile.NamedTemporaryFile(dir=output.parent, prefix='.zpi-package-') as staging:
        with gzip.GzipFile(filename='', fileobj=staging, mode='wb', mtime=0) as compressed:
            with tarfile.open(fileobj=compressed, mode='w', format=tarfile.USTAR_FORMAT) as archive:
                for name, mode in FILES.items():
                    source, metadata = _open_regular(prefix / name)
                    with source:
                        entry = tarfile.TarInfo(f'{root_name}/{name}')
                        entry.size = metadata.st_size
                        entry.mode = mode
                        archive.addfile(entry, source)
        return _finalize_archive(staging, output)


def package_zip(prefix, output, root_name='zpi'):
    # Publish a deterministic Windows runtime ZIP without replacing a previous build.
    with tempfile.NamedTemporaryFile(dir=output.parent, prefix='.zpi-package-') as staging:
        with zipfile.ZipFile(staging, mode='w', compression=zipfile.ZIP_DEFLATED, compresslevel=9) as archive:
            for name, mode in WINDOWS_FILES.items():
                source, _ = _open_regular(prefix / name)
                with source:
                    data = source.read()
                info = zipfile.ZipInfo(f'{root_name}/{name}', date_time=(1980, 1, 1, 0, 0, 0))
                info.compress_type = zipfile.ZIP_DEFLATED
                info.create_system = 3  # Unix permissions preserved for reproducible attributes
                info.external_attr = (stat.S_IFREG | mode) << 16
                archive.writestr(info, data)
        return _finalize_archive(staging, output)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('prefix', type=Path, help='Prefix populated by zig build install')
    parser.add_argument('output', type=Path, help='New .tar.gz or .zip archive in an existing directory')
    parser.add_argument('--root-name', default='zpi', help='Top-level archive directory')
    args = parser.parse_args()
    is_tar_gz = args.output.name.endswith('.tar.gz')
    is_zip = args.output.name.endswith('.zip')
    if (not is_tar_gz and not is_zip) or any(c.isspace() or c == '\\' for c in args.output.name):
        parser.error('Use a .tar.gz or .zip filename without whitespace or backslashes')
    if not args.root_name or args.root_name in ('.', '..') or any(c in args.root_name for c in '/\\') or any(c.isspace() for c in args.root_name):
        parser.error('Root name must be one safe path component without whitespace')
    try:
        checksum = package_zip(args.prefix, args.output, args.root_name) if is_zip else package(args.prefix, args.output, args.root_name)
    except (OSError, ValueError, tarfile.TarError, zipfile.BadZipFile) as error:
        parser.exit(1, f'zpi package: {error}\n')
    print(f'{checksum}  {args.output.name}')


if __name__ == '__main__':
    main()
