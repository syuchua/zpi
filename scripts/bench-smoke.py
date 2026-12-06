#!/usr/bin/env python3
"""Lightweight CI performance & binary-size regression guard for Zpi.

Measures isolated cold-start `--version` / `--help` p50 latency, 2,048-message
JSONL session RPC restore p50 latency, and executable size. Default thresholds
are intentionally generous for shared CI runners so they catch order-of-magnitude
regressions without flaky false positives.
"""

from __future__ import annotations

import argparse
import json
import os
import statistics
import subprocess
import sys
import tempfile
import time
from pathlib import Path


def percentile(samples: list[float], p: float) -> float:
    ordered = sorted(samples)
    idx = min(len(ordered) - 1, max(0, int(round((len(ordered) - 1) * p))))
    return ordered[idx]


def bench_cli(zpi_bin: Path, argv: list[str], env: dict[str, str], warmups: int, samples: int) -> tuple[float, float]:
    times: list[float] = []
    for i in range(warmups + samples):
        t0 = time.perf_counter()
        res = subprocess.run([str(zpi_bin), *argv], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, timeout=15)
        dt_ms = (time.perf_counter() - t0) * 1000.0
        if res.returncode != 0:
            raise RuntimeError(f"{argv} failed (rc={res.returncode}): {res.stderr.decode('utf-8', 'replace')}")
        if i >= warmups:
            times.append(dt_ms)
    return statistics.median(times), percentile(times, 0.95)


def write_synthetic_session(path: Path, cwd: str, count: int) -> None:
    lines: list[str] = [json.dumps({"type": "session", "version": 1, "cwd": cwd})]
    for i in range(1, count + 1):
        role = "user" if i % 2 == 1 else "assistant"
        lines.append(
            json.dumps({
                "type": "message",
                "id": f"{i:016x}",
                "parent_id": f"{i - 1:016x}" if i > 1 else None,
                "message": {
                    "role": role,
                    "content": [{"text": f"Benchmark turn {i}: verifying fast Zig JSONL session restore path."}],
                },
            })
        )
    path.write_text("\n".join(lines) + "\n", encoding="utf-8")


def bench_rpc_restore(zpi_bin: Path, session_path: Path, cwd: Path, env: dict[str, str], warmups: int, samples: int) -> tuple[float, float]:
    times: list[float] = []
    req = json.dumps({"id": "1", "type": "get_state"}) + "\n"
    for i in range(warmups + samples):
        t0 = time.perf_counter()
        proc = subprocess.Popen(
            [
                str(zpi_bin), "--mode", "rpc", "--no-tools", "--no-skills",
                "--no-prompt-templates", "--no-mcp-config", "--no-plugins",
                "--sandbox", "off", "--cwd", str(cwd), "--session", str(session_path),
            ],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
        )
        assert proc.stdin is not None and proc.stdout is not None
        proc.stdin.write(req.encode("utf-8"))
        proc.stdin.flush()
        state_line = proc.stdout.readline()
        dt_ms = (time.perf_counter() - t0) * 1000.0
        proc.stdin.close()
        proc.wait(timeout=10)
        if not state_line or '"type":"response"' not in state_line.decode("utf-8", "replace"):
            err = proc.stderr.read().decode("utf-8", "replace") if proc.stderr else ""
            raise RuntimeError(f"Unexpected RPC state reply: {state_line!r} stderr={err!r}")
        if i >= warmups:
            times.append(dt_ms)
    return statistics.median(times), percentile(times, 0.95)


def main() -> int:
    parser = argparse.ArgumentParser(description="Zpi CI performance & binary-size regression smoke")
    parser.add_argument("--zpi", required=True, help="Path to zpi binary")
    parser.add_argument("--warmups", type=int, default=2)
    parser.add_argument("--samples", type=int, default=9)
    parser.add_argument("--restore-messages", type=int, default=2048)
    parser.add_argument("--max-version-ms", type=float, default=150.0)
    parser.add_argument("--max-help-ms", type=float, default=150.0)
    parser.add_argument("--max-restore-ms", type=float, default=400.0)
    parser.add_argument("--max-binary-mb", type=float, default=25.0)
    args = parser.parse_args()

    zpi_bin = Path(args.zpi).resolve()
    if not zpi_bin.is_file():
        print(f"error: zpi binary not found: {zpi_bin}", file=sys.stderr)
        return 2

    size_mb = zpi_bin.stat().st_size / (1024 * 1024)

    with tempfile.TemporaryDirectory(prefix="zpi-bench-smoke-") as td:
        tmp = Path(td)
        ws = tmp / "ws"
        home = tmp / "home"
        ws.mkdir()
        home.mkdir()
        env = {
            "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
            "HOME": str(home),
            "TERM": "dumb",
            "ZPI_NO_ONBOARDING": "1",
        }

        ver_p50, ver_p95 = bench_cli(zpi_bin, ["--version"], env, args.warmups, args.samples)
        help_p50, help_p95 = bench_cli(zpi_bin, ["--help"], env, args.warmups, args.samples)

        sess = tmp / "bench.jsonl"
        write_synthetic_session(sess, str(ws), args.restore_messages)
        rest_p50, rest_p95 = bench_rpc_restore(zpi_bin, sess, ws, env, args.warmups, args.samples)

    print(
        f"zpi perf smoke: size={size_mb:.2f} MiB (limit {args.max_binary_mb:.1f}), "
        f"--version p50={ver_p50:.2f}ms (p95={ver_p95:.2f}ms, limit {args.max_version_ms:.0f}ms), "
        f"--help p50={help_p50:.2f}ms (p95={help_p95:.2f}ms, limit {args.max_help_ms:.0f}ms), "
        f"rpc-restore({args.restore_messages} msgs) p50={rest_p50:.2f}ms (p95={rest_p95:.2f}ms, limit {args.max_restore_ms:.0f}ms)"
    )

    failures: list[str] = []
    if size_mb > args.max_binary_mb:
        failures.append(f"binary size {size_mb:.2f} MiB > {args.max_binary_mb:.1f} MiB")
    if ver_p50 > args.max_version_ms:
        failures.append(f"--version p50 {ver_p50:.2f} ms > {args.max_version_ms:.0f} ms")
    if help_p50 > args.max_help_ms:
        failures.append(f"--help p50 {help_p50:.2f} ms > {args.max_help_ms:.0f} ms")
    if rest_p50 > args.max_restore_ms:
        failures.append(f"rpc restore p50 {rest_p50:.2f} ms > {args.max_restore_ms:.0f} ms")

    if failures:
        print("PERF REGRESSION FAILED: " + "; ".join(failures), file=sys.stderr)
        return 1
    print("[PASS] bench-smoke")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
