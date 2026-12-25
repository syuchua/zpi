#!/usr/bin/env python3
"""Lightweight CI performance & binary-size regression guard for Zpi.

Measures isolated cold-start `--version` / `--help` p50/p95 latency, 2,048-message
JSONL session RPC restore p50/p95 latency, and executable size. Latency breaches
trigger one automatic re-measurement to filter transient CI jitter; size,
timeout, and invalid-response errors fail immediately.
"""

from __future__ import annotations

import argparse
import json
import os
import queue
import statistics
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path
from typing import Callable


def percentile(samples: list[float], p: float) -> float:
    ordered = sorted(samples)
    idx = min(len(ordered) - 1, max(0, int(round((len(ordered) - 1) * p))))
    return ordered[idx]


def bench_cli(
    zpi_bin: Path,
    argv: list[str],
    env: dict[str, str],
    warmups: int,
    samples: int,
    timeout_s: float = 15.0,
) -> tuple[float, float]:
    times: list[float] = []
    for i in range(warmups + samples):
        t0 = time.perf_counter()
        res = subprocess.run(
            [str(zpi_bin), *argv],
            env=env,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
            timeout=timeout_s,
        )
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


def _readline_with_timeout(stream, timeout_s: float) -> bytes:
    result_q: queue.Queue[bytes | BaseException] = queue.Queue(maxsize=1)

    def _reader() -> None:
        try:
            result_q.put(stream.readline())
        except BaseException as exc:
            result_q.put(exc)

    thread = threading.Thread(target=_reader, daemon=True)
    thread.start()
    try:
        item = result_q.get(timeout=timeout_s)
    except queue.Empty as exc:
        raise TimeoutError(f"Timed out after {timeout_s:.1f}s waiting for RPC response line") from exc
    if isinstance(item, BaseException):
        raise item
    return item


def bench_rpc_restore(
    zpi_bin: Path,
    session_path: Path,
    cwd: Path,
    env: dict[str, str],
    warmups: int,
    samples: int,
    timeout_s: float = 10.0,
) -> tuple[float, float]:
    times: list[float] = []
    req = (json.dumps({"id": "1", "type": "get_state"}) + "\n").encode("utf-8")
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
        assert proc.stdin is not None and proc.stdout is not None and proc.stderr is not None
        try:
            try:
                proc.stdin.write(req)
                proc.stdin.flush()
            except BrokenPipeError:
                pass
            state_line = _readline_with_timeout(proc.stdout, timeout_s)
            dt_ms = (time.perf_counter() - t0) * 1000.0
            try:
                proc.stdin.close()
            except BrokenPipeError:
                pass
            remaining = max(0.5, timeout_s - (time.perf_counter() - t0))
            proc.wait(timeout=remaining)
            stderr_text = proc.stderr.read().decode("utf-8", "replace")
        except BaseException:
            proc.kill()
            try:
                proc.wait(timeout=2)
            except subprocess.TimeoutExpired:
                pass
            raise

        if proc.returncode != 0:
            raise RuntimeError(f"RPC restore exited with rc={proc.returncode}: stderr={stderr_text!r}")
        if not state_line:
            raise RuntimeError(f"Empty RPC state reply: stderr={stderr_text!r}")
        try:
            payload = json.loads(state_line.decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError) as exc:
            raise RuntimeError(f"Invalid JSON RPC state reply: {state_line!r} stderr={stderr_text!r}") from exc
        if payload.get("type") != "response" or payload.get("success") is not True:
            raise RuntimeError(f"Unexpected RPC state reply: {payload!r} stderr={stderr_text!r}")
        if i >= warmups:
            times.append(dt_ms)
    return statistics.median(times), percentile(times, 0.95)


def evaluate_budgets(
    size_mb: float,
    max_binary_mb: float,
    first_round: dict[str, tuple[float, float]],
    limits_ms: dict[str, float],
    remeasure_fn: Callable[[str], tuple[float, float]],
) -> tuple[list[str], list[str]]:
    """Evaluate binary size and latency budgets with 1 retry for latency breaches.

    Returns (failures, notes). Size failures do not retry.
    """
    failures: list[str] = []
    notes: list[str] = []

    if size_mb > max_binary_mb:
        failures.append(f"binary size {size_mb:.2f} MiB > {max_binary_mb:.2f} MiB")

    for name, limit in limits_ms.items():
        p50, p95 = first_round[name]
        if p50 <= limit:
            continue
        retry_p50, retry_p95 = remeasure_fn(name)
        notes.append(
            f"{name} exceeded {limit:.1f}ms on round 1 "
            f"(p50={p50:.2f}ms, p95={p95:.2f}ms); "
            f"round 2 p50={retry_p50:.2f}ms, p95={retry_p95:.2f}ms"
        )
        if retry_p50 > limit:
            failures.append(
                f"{name} p50 {p50:.2f}ms -> retry {retry_p50:.2f}ms > {limit:.1f}ms"
            )

    return failures, notes


def main() -> int:
    parser = argparse.ArgumentParser(description="Zpi CI performance & binary-size regression guard")
    parser.add_argument("--zpi", required=True, help="Path to zpi binary")
    parser.add_argument("--warmups", type=int, default=2)
    parser.add_argument("--samples", type=int, default=15)
    parser.add_argument("--restore-messages", type=int, default=2048)
    parser.add_argument("--max-version-ms", type=float, default=50.0)
    parser.add_argument("--max-help-ms", type=float, default=50.0)
    parser.add_argument("--max-restore-ms", type=float, default=150.0)
    parser.add_argument("--max-binary-mb", type=float, default=8.0)
    args = parser.parse_args()

    zpi_bin = Path(args.zpi).resolve()
    if not zpi_bin.is_file():
        print(f"error: zpi binary not found: {zpi_bin}", file=sys.stderr)
        return 2

    size_bytes = zpi_bin.stat().st_size
    size_mb = size_bytes / (1024 * 1024)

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

        sess = tmp / "bench.jsonl"
        write_synthetic_session(sess, str(ws), args.restore_messages)

        def measure(metric: str) -> tuple[float, float]:
            if metric == "version":
                return bench_cli(zpi_bin, ["--version"], env, args.warmups, args.samples)
            if metric == "help":
                return bench_cli(zpi_bin, ["--help"], env, args.warmups, args.samples)
            if metric == "restore":
                return bench_rpc_restore(zpi_bin, sess, ws, env, args.warmups, args.samples)
            raise ValueError(f"Unknown metric: {metric}")

        first_round = {
            "version": measure("version"),
            "help": measure("help"),
            "restore": measure("restore"),
        }
        limits = {
            "version": args.max_version_ms,
            "help": args.max_help_ms,
            "restore": args.max_restore_ms,
        }

        print(
            f"zpi perf smoke: size={size_mb:.3f} MiB ({size_bytes} B, limit {args.max_binary_mb:.2f} MiB), "
            f"--version p50={first_round['version'][0]:.2f}ms (p95={first_round['version'][1]:.2f}ms, limit {args.max_version_ms:.0f}ms), "
            f"--help p50={first_round['help'][0]:.2f}ms (p95={first_round['help'][1]:.2f}ms, limit {args.max_help_ms:.0f}ms), "
            f"rpc-restore({args.restore_messages} msgs) p50={first_round['restore'][0]:.2f}ms (p95={first_round['restore'][1]:.2f}ms, limit {args.max_restore_ms:.0f}ms)"
        )

        failures, notes = evaluate_budgets(size_mb, args.max_binary_mb, first_round, limits, measure)

    for note in notes:
        print(f"[REMEASURE] {note}")

    if failures:
        print("PERF REGRESSION FAILED: " + "; ".join(failures), file=sys.stderr)
        return 1
    print("[PASS] bench-smoke")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
