#!/usr/bin/env python3
"""Exercise deterministic runtime packaging and destination safety."""
import hashlib
import os
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parents[2]
PACKAGER = ROOT / 'scripts/package-release.py'
EXAMPLE_DIR = ROOT / 'examples/zpi-plugin'
MEMORY_DIR = ROOT / 'examples/zpi-memory-plugin'
NATIVE_DIR = ROOT / 'examples/zpi-native-plugin'
PACKAGES_DIR = ROOT / 'packages'


def main():
    with tempfile.TemporaryDirectory(prefix='zpi-package-test-') as temporary:
        root = Path(temporary)
        prefix = root / 'prefix'
        output = root / 'zpi.tar.gz'
        fixture_files = [
            ('bin/zpi', b'fake executable\n'),
            ('include/zpi_plugin.h', b'header\n'),
            ('include/zpi_plugin_runtime.h', b'runtime header\n'),
            ('LICENSE', b'license\n'),
            ('share/zpi/pi-sdk.mjs', b'helper\n'),
            ('share/zpi/ts-host.mjs', b'host\n'),
            ('share/zpi/zpi-plugin-host.mjs', b'plugin host\n'),
        ]
        fixture_files.extend((f'share/zpi/examples/zpi-plugin/{name}', (EXAMPLE_DIR / name).read_bytes())
                             for name in ('zpi-plugin.json', 'typescript.json', 'plugin.mjs', 'plugin.mts', 'zpi-plugin.d.ts'))
        fixture_files.extend((f'share/zpi/examples/zpi-memory-plugin/{name}', (MEMORY_DIR / name).read_bytes())
                             for name in ('zpi-plugin.json', 'plugin.mjs'))
        fixture_files.extend((f'share/zpi/examples/zpi-native-plugin/{name}', (NATIVE_DIR / name).read_bytes())
                             for name in ('README.md', 'c/Makefile', 'c/hello_plugin.c', 'zig/build.zig', 'zig/hello_plugin.zig', 'zig/zpi_abi.zig'))
        fixture_files.extend((f'share/zpi/packages/{name}', (PACKAGES_DIR / name).read_bytes())
                             for name in (
                                 'zpi-plugin-sdk/README.md', 'zpi-plugin-sdk/index.d.ts', 'zpi-plugin-sdk/index.mjs', 'zpi-plugin-sdk/package.json',
                                 'zpi-rpc-sdk/README.md', 'zpi-rpc-sdk/index.d.ts', 'zpi-rpc-sdk/index.mjs', 'zpi-rpc-sdk/package.json',
                                 'zpi-rpc-sdk-py/README.md', 'zpi-rpc-sdk-py/pyproject.toml', 'zpi-rpc-sdk-py/zpi_rpc_sdk/__init__.py', 'zpi-rpc-sdk-py/zpi_rpc_sdk/client.py',
                             ))
        expected_relatives = [rel for rel, _ in fixture_files]
        for relative, data in fixture_files:
            path = prefix / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data)
        first = subprocess.run([sys.executable, str(PACKAGER), str(prefix), str(output)],
                               check=True, text=True, capture_output=True)
        original = output.read_bytes()
        for relative, _ in fixture_files:
            os.utime(prefix / relative, (1234, 1234))
            (prefix / relative).chmod(0o600)
        second_output = root / 'second.tar.gz'
        second = subprocess.run([sys.executable, str(PACKAGER), str(prefix), str(second_output)],
                                check=True, text=True, capture_output=True)
        assert original == second_output.read_bytes()
        assert first.stdout.split()[0] == hashlib.sha256(original).hexdigest()
        assert second.stdout.split()[0] == first.stdout.split()[0]
        assert output.stat().st_mode & 0o777 == 0o644
        release_root = 'zpi-0.3.0-linux-x64-gnu'
        release_output = root / 'release.tar.gz'
        subprocess.run([sys.executable, str(PACKAGER), str(prefix), str(release_output), '--root-name', release_root],
                       check=True, text=True, capture_output=True)
        with tarfile.open(output, 'r:gz') as archive:
            names = archive.getnames()
            assert names == [f'zpi/{rel}' for rel in expected_relatives], names
            assert [member.mode for member in archive.getmembers()] == [0o755] + [0o644] * (len(fixture_files) - 1)
            for relative in expected_relatives:
                assert archive.extractfile(f'zpi/{relative}').read() == (prefix / relative).read_bytes()
        with tarfile.open(release_output, 'r:gz') as archive:
            assert [m.name for m in archive.getmembers()] == [f'{release_root}/{rel}' for rel in expected_relatives]
        bad_root = subprocess.run([sys.executable, str(PACKAGER), str(prefix), str(root / 'bad-root.tar.gz'),
                                   '--root-name', '../escape'], text=True, capture_output=True)
        assert bad_root.returncode == 2 and not (root / 'bad-root.tar.gz').exists(), bad_root
        refusal = subprocess.run([sys.executable, str(PACKAGER), str(prefix), str(output)],
                                 text=True, capture_output=True)
        assert refusal.returncode == 1 and output.read_bytes() == original, refusal
        executable = prefix / 'bin/zpi'
        executable.unlink()
        missing = root / 'missing.tar.gz'
        for kind in ('missing', 'symlink', 'fifo'):
            if kind == 'symlink':
                executable.symlink_to(prefix / 'include/zpi_plugin.h')
            elif kind == 'fifo':
                os.mkfifo(executable)
            refusal = subprocess.run([sys.executable, str(PACKAGER), str(prefix), str(missing)],
                                     text=True, capture_output=True, timeout=5)
            assert refusal.returncode == 1 and not missing.exists(), refusal
            if kind != 'missing':
                executable.unlink()
        # Exercise deterministic Windows .zip packaging as well.
        win_prefix = root / 'win-prefix'
        win_files = [('bin/zpi.exe', b'MZfake windows exe\n'), ('README.md', b'# zpi\n')]
        win_files.extend((rel, data) for rel, data in fixture_files if rel != 'bin/zpi')
        for relative, data in win_files:
            path = win_prefix / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data)
        win_root = 'zpi-0.6.2-windows-x64'
        win_zip = root / f'{win_root}.zip'
        win_first = subprocess.run([sys.executable, str(PACKAGER), str(win_prefix), str(win_zip), '--root-name', win_root],
                                   check=True, text=True, capture_output=True)
        win_bytes = win_zip.read_bytes()
        for relative, _ in win_files:
            os.utime(win_prefix / relative, (4321, 4321))
        win_zip_2 = root / 'second-win.zip'
        win_second = subprocess.run([sys.executable, str(PACKAGER), str(win_prefix), str(win_zip_2), '--root-name', win_root],
                                    check=True, text=True, capture_output=True)
        assert win_bytes == win_zip_2.read_bytes()
        assert win_first.stdout.split()[0] == hashlib.sha256(win_bytes).hexdigest()
        assert win_second.stdout.split()[0] == win_first.stdout.split()[0]
        with zipfile.ZipFile(win_zip, 'r') as zf:
            assert zf.namelist() == [f'{win_root}/{rel}' for rel, _ in win_files]
            assert zf.read(f'{win_root}/bin/zpi.exe') == b'MZfake windows exe\n'
            assert zf.read(f'{win_root}/README.md') == b'# zpi\n'
        win_refusal = subprocess.run([sys.executable, str(PACKAGER), str(win_prefix), str(win_zip), '--root-name', win_root],
                                     text=True, capture_output=True)
        assert win_refusal.returncode == 1 and win_zip.read_bytes() == win_bytes, win_refusal
        print('Release package fixture passed (stable bytes and modes, tar.gz + zip, no overwrite, invalid inputs rejected)')


if __name__ == '__main__':
    main()
