#!/usr/bin/env python3
"""Generate and verify release asset manifests, binary headers, checksums, and size budgets."""
from __future__ import annotations

import argparse
import hashlib
import json
import struct
import sys
import tarfile
import zipfile
from pathlib import Path

EXPECTED_SPECS = [
    ("linux-x64-gnu", "tar.gz", "elf", 62, None),
    ("linux-x64-gnu-headless", "tar.gz", "elf", 62, None),
    ("linux-arm64-gnu", "tar.gz", "elf", 183, None),
    ("linux-arm64-gnu-headless", "tar.gz", "elf", 183, None),
    ("linux-x64-musl", "tar.gz", "elf", 62, None),
    ("linux-x64-musl-headless", "tar.gz", "elf", 62, None),
    ("linux-arm64-musl", "tar.gz", "elf", 183, None),
    ("linux-arm64-musl-headless", "tar.gz", "elf", 183, None),
    ("macos-x64", "tar.gz", "macho", 0x01000007, "10.15"),
    ("macos-arm64", "tar.gz", "macho", 0x0100000C, "11.0"),
    ("windows-x64", "zip", "pe", 0x8664, None),
    ("wasm", "wasm", "wasm", None, None),
]


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as fh:
        while chunk := fh.read(65536):
            digest.update(chunk)
    return digest.hexdigest()


def verify_sha256_sidecar(asset: Path) -> str:
    sidecar = asset.parent / f"{asset.name}.sha256"
    if not sidecar.is_file():
        raise ValueError(f"Missing checksum file: {sidecar.name}")
    parts = sidecar.read_text(encoding="utf-8").strip().split()
    if len(parts) < 2 or parts[1] != asset.name:
        raise ValueError(f"Invalid checksum file format in {sidecar.name}: {parts!r}")
    expected = parts[0].lower()
    actual = sha256_file(asset)
    if actual != expected:
        raise ValueError(f"SHA-256 mismatch for {asset.name}: expected {expected}, got {actual}")
    return actual


def inspect_elf(data: bytes, expected_machine: int) -> dict[str, object]:
    if len(data) < 64 or data[:4] != b"\x7fELF" or data[4] != 2 or data[5] != 1:
        raise ValueError("Not a 64-bit little-endian ELF binary")
    (machine,) = struct.unpack_from("<H", data, 18)
    if machine != expected_machine:
        raise ValueError(f"Unexpected ELF e_machine: got {machine}, expected {expected_machine}")
    return {"format": "elf64", "e_machine": machine}


def inspect_macho(data: bytes, expected_cputype: int, expected_minos: str) -> dict[str, object]:
    if len(data) < 32:
        raise ValueError("Mach-O binary too short")
    magic, cputype, _, filetype, ncmds, sizeofcmds, _, _ = struct.unpack_from("<IIIIIIII", data, 0)
    if magic != 0xFEEDFACF:
        raise ValueError(f"Not a 64-bit little-endian Mach-O binary (magic=0x{magic:08x})")
    if cputype != expected_cputype:
        raise ValueError(f"Unexpected Mach-O cputype: got 0x{cputype:08x}, expected 0x{expected_cputype:08x}")
    if filetype != 2:
        raise ValueError(f"Unexpected Mach-O filetype: {filetype}")
    offset = 32
    end = min(len(data), 32 + sizeofcmds)
    found_minos: str | None = None
    has_code_sig = False
    for _ in range(ncmds):
        if offset + 8 > end:
            break
        cmd, cmdsize = struct.unpack_from("<II", data, offset)
        if cmdsize < 8 or offset + cmdsize > end:
            raise ValueError("Corrupt Mach-O load command size")
        if cmd == 0x32 and cmdsize >= 24:  # LC_BUILD_VERSION
            _, _, _, minos, _, _ = struct.unpack_from("<IIIIII", data, offset)
            major = (minos >> 16) & 0xFFFF
            minor = (minos >> 8) & 0xFF
            patch = minos & 0xFF
            found_minos = f"{major}.{minor}" if patch == 0 else f"{major}.{minor}.{patch}"
        elif cmd == 0x1D:  # LC_CODE_SIGNATURE
            has_code_sig = True
        offset += cmdsize
    if found_minos != expected_minos:
        raise ValueError(f"Unexpected Mach-O minos: got {found_minos!r}, expected {expected_minos!r}")
    if expected_cputype == 0x0100000C and not has_code_sig:
        raise ValueError("macOS arm64 binary is missing LC_CODE_SIGNATURE (ad-hoc signature required)")
    return {"format": "macho64", "cputype": hex(cputype), "minos": found_minos, "code_signature": has_code_sig}


def inspect_pe(data: bytes, expected_machine: int) -> dict[str, object]:
    if len(data) < 0x40 or data[:2] != b"MZ":
        raise ValueError("Not a PE binary (missing MZ header)")
    (pe_off,) = struct.unpack_from("<I", data, 0x3C)
    if pe_off + 6 > len(data) or data[pe_off : pe_off + 4] != b"PE\x00\x00":
        raise ValueError("Not a PE binary (missing PE signature)")
    (machine,) = struct.unpack_from("<H", data, pe_off + 4)
    if machine != expected_machine:
        raise ValueError(f"Unexpected PE Machine: got 0x{machine:04x}, expected 0x{expected_machine:04x}")
    return {"format": "pe32+", "machine": hex(machine)}


def inspect_wasm(data: bytes) -> dict[str, object]:
    if len(data) < 8 or data[:8] != b"\x00asm\x01\x00\x00\x00":
        raise ValueError("Not a valid WebAssembly v1 binary")
    return {"format": "wasm1"}


def extract_binary_from_asset(asset: Path, fmt: str, root_name: str) -> bytes:
    if fmt == "tar.gz":
        member_name = f"{root_name}/bin/zpi"
        with tarfile.open(asset, "r:gz") as tf:
            member = tf.getmember(member_name)
            if member.mode != 0o755:
                raise ValueError(f"{asset.name}: {member_name} mode is {oct(member.mode)}, expected 0o755")
            fh = tf.extractfile(member)
            if fh is None:
                raise ValueError(f"{asset.name}: unable to read {member_name}")
            return fh.read()
    if fmt == "zip":
        member_name = f"{root_name}/bin/zpi.exe"
        with zipfile.ZipFile(asset, "r") as zf:
            return zf.read(member_name)
    if fmt == "wasm":
        return asset.read_bytes()
    raise ValueError(f"Unsupported format: {fmt}")


def inspect_one_artifact(dist: Path, target: str, version: str, max_binary_bytes: int) -> dict[str, object]:
    spec = next((s for s in EXPECTED_SPECS if s[0] == target), None)
    if spec is None:
        raise ValueError(f"Unknown release target: {target}")
    _, fmt, bin_kind, expected_arch, expected_minos = spec
    if fmt == "wasm":
        filename = "zpi-core.wasm"
        root_name = ""
    else:
        root_name = f"zpi-{version}-{target}"
        filename = f"{root_name}.{fmt}"
    asset = dist / filename
    if not asset.is_file():
        raise ValueError(f"Missing expected release artifact: {filename}")
    digest = verify_sha256_sidecar(asset)
    bin_bytes = extract_binary_from_asset(asset, fmt, root_name)
    if bin_kind == "elf":
        header = inspect_elf(bin_bytes, expected_arch)
    elif bin_kind == "macho":
        header = inspect_macho(bin_bytes, expected_arch, expected_minos)
    elif bin_kind == "pe":
        header = inspect_pe(bin_bytes, expected_arch)
    else:
        header = inspect_wasm(bin_bytes)

    bin_mib = len(bin_bytes) / (1024 * 1024)
    print(
        f"  {target:24s}  archive={asset.stat().st_size:9d} B  "
        f"binary={len(bin_bytes):9d} B ({bin_mib:.3f} MiB)  sha256={digest[:12]}  {header}"
    )
    if bin_kind != "wasm" and len(bin_bytes) > max_binary_bytes:
        raise ValueError(f"Binary size budget exceeded: {target}: {bin_mib:.3f} MiB > {max_binary_bytes / (1024 * 1024):.2f} MiB")

    return {
        "target": target,
        "filename": filename,
        "checksum_filename": f"{filename}.sha256",
        "sha256": digest,
        "archive_bytes": asset.stat().st_size,
        "binary_bytes": len(bin_bytes),
        "header": header,
    }


def cmd_inspect_single(args: argparse.Namespace) -> int:
    dist = Path(args.dir).resolve()
    version = args.version.lstrip("v")
    max_binary_bytes = int(args.max_binary_mb * 1024 * 1024)
    targets = [t.strip() for t in args.targets.split(",") if t.strip()]
    if not targets:
        raise ValueError("Provide at least one target in --targets")
    print(f"Inspecting target(s) {', '.join(targets)} in {dist} (version={version}, limit={args.max_binary_mb:.2f} MiB):")
    for target in targets:
        inspect_one_artifact(dist, target, version, max_binary_bytes)
    print(f"[PASS] Inspected {len(targets)} target(s)")
    return 0


def cmd_build_manifest(args: argparse.Namespace) -> int:
    dist = Path(args.dir).resolve()
    version = args.version.lstrip("v")
    max_binary_bytes = int(args.max_binary_mb * 1024 * 1024)
    entries = []
    size_failures = []

    print(f"Inspecting release artifacts in {dist} (version={version}, binary limit={args.max_binary_mb:.2f} MiB):")
    for target, _, _, _, _ in EXPECTED_SPECS:
        try:
            entries.append(inspect_one_artifact(dist, target, version, max_binary_bytes))
        except ValueError as exc:
            if "Binary size budget exceeded:" in str(exc):
                size_failures.append(str(exc))
            else:
                raise

    if size_failures:
        raise ValueError("; ".join(size_failures))

    manifest = {
        "schema_version": 1,
        "release_tag": args.tag,
        "version": version,
        "source_sha": args.source_sha,
        "run_id": args.run_id,
        "run_attempt": args.run_attempt,
        "zig_version": args.zig_version,
        "artifacts": entries,
    }
    manifest_path = dist / "manifest.json"
    manifest_path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    print(f"[PASS] Wrote {manifest_path.name} ({len(entries)} artifacts, {len(entries) * 2} public files)")
    return 0


def cmd_verify_manifest(args: argparse.Namespace) -> int:
    dist = Path(args.dir).resolve()
    manifest_path = dist / "manifest.json"
    if not manifest_path.is_file():
        raise ValueError(f"Missing manifest.json in {dist}")
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    if args.expect_tag and manifest.get("release_tag") != args.expect_tag:
        raise ValueError(f"Manifest tag mismatch: got {manifest.get('release_tag')!r}, expected {args.expect_tag!r}")
    if args.expect_source_sha and manifest.get("source_sha") != args.expect_source_sha:
        raise ValueError(f"Manifest source_sha mismatch: got {manifest.get('source_sha')!r}, expected {args.expect_source_sha!r}")

    artifacts = manifest.get("artifacts", [])
    subset = set(t.strip() for t in args.targets.split(",") if t.strip()) if args.targets else None
    checked_files: set[str] = set()
    matched_targets: set[str] = set()

    for entry in artifacts:
        target = entry["target"]
        if subset is not None and target not in subset:
            continue
        matched_targets.add(target)
        asset = dist / entry["filename"]
        if not asset.is_file():
            raise ValueError(f"Missing artifact {entry['filename']} for target {target}")
        actual_sha = verify_sha256_sidecar(asset)
        if actual_sha != entry["sha256"]:
            raise ValueError(f"Manifest digest mismatch for {entry['filename']}: {actual_sha} != {entry['sha256']}")
        if asset.stat().st_size != entry["archive_bytes"]:
            raise ValueError(f"Manifest size mismatch for {entry['filename']}")
        checked_files.add(entry["filename"])
        checked_files.add(entry["checksum_filename"])

    if subset is not None:
        missing = subset - matched_targets
        if missing:
            raise ValueError(f"Targets not found in manifest: {sorted(missing)}")
    else:
        expected_targets = {spec[0] for spec in EXPECTED_SPECS}
        if matched_targets != expected_targets:
            raise ValueError(f"Manifest targets mismatch: got {sorted(matched_targets)}, expected {sorted(expected_targets)}")
        actual_public = {p.name for p in dist.iterdir() if p.is_file() and p.name != "manifest.json"}
        if actual_public != checked_files:
            raise ValueError(
                f"Public artifact set mismatch: extra={sorted(actual_public - checked_files)}, "
                f"missing={sorted(checked_files - actual_public)}"
            )
    print(f"[PASS] Verified manifest ({len(matched_targets)} targets, {len(checked_files)} files)")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)

    p_build = sub.add_parser("build-manifest")
    p_build.add_argument("--dir", required=True)
    p_build.add_argument("--tag", required=True)
    p_build.add_argument("--version", required=True)
    p_build.add_argument("--source-sha", required=True)
    p_build.add_argument("--run-id", default="local")
    p_build.add_argument("--run-attempt", default="1")
    p_build.add_argument("--zig-version", default="0.17.0")
    p_build.add_argument("--max-binary-mb", type=float, default=8.0)

    p_single = sub.add_parser("inspect-single")
    p_single.add_argument("--dir", required=True)
    p_single.add_argument("--targets", required=True)
    p_single.add_argument("--version", required=True)
    p_single.add_argument("--max-binary-mb", type=float, default=8.0)

    p_verify = sub.add_parser("verify-manifest")
    p_verify.add_argument("--dir", required=True)
    p_verify.add_argument("--expect-tag", default="")
    p_verify.add_argument("--expect-source-sha", default="")
    p_verify.add_argument("--targets", default="")

    args = parser.parse_args()
    try:
        if args.command == "build-manifest":
            return cmd_build_manifest(args)
        if args.command == "inspect-single":
            return cmd_inspect_single(args)
        return cmd_verify_manifest(args)
    except (OSError, ValueError, KeyError, tarfile.TarError, zipfile.BadZipFile) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
