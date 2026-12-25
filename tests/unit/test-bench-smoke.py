#!/usr/bin/env python3
"""Deterministic unit tests for benchmarks/bench-smoke.py budget and timeout handling."""
from __future__ import annotations

import importlib.util
import stat
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("bench_smoke", ROOT / "benchmarks/bench-smoke.py")
assert SPEC is not None and SPEC.loader is not None
bench = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(bench)


def test_exact_boundary_passes_without_retry() -> None:
    retries: list[str] = []
    failures, notes = bench.evaluate_budgets(
        size_mb=8.0,
        max_binary_mb=8.0,
        first_round={"version": (50.0, 55.0), "help": (50.0, 55.0), "restore": (150.0, 160.0)},
        limits_ms={"version": 50.0, "help": 50.0, "restore": 150.0},
        remeasure_fn=lambda name: (retries.append(name) or (1.0, 1.0)),
    )
    assert not failures, failures
    assert not notes, notes
    assert retries == [], retries


def test_first_breach_second_pass_recovers() -> None:
    retries: list[str] = []

    def remeasure(name: str) -> tuple[float, float]:
        retries.append(name)
        return (12.0, 14.0)

    failures, notes = bench.evaluate_budgets(
        size_mb=5.2,
        max_binary_mb=8.0,
        first_round={"version": (62.0, 70.0), "help": (10.0, 12.0), "restore": (40.0, 45.0)},
        limits_ms={"version": 50.0, "help": 50.0, "restore": 150.0},
        remeasure_fn=remeasure,
    )
    assert not failures, failures
    assert retries == ["version"], retries
    assert len(notes) == 1 and "version" in notes[0], notes


def test_consecutive_breach_fails() -> None:
    retries: list[str] = []

    def remeasure(name: str) -> tuple[float, float]:
        retries.append(name)
        return (165.0, 180.0)

    failures, notes = bench.evaluate_budgets(
        size_mb=5.2,
        max_binary_mb=8.0,
        first_round={"version": (10.0, 12.0), "help": (10.0, 12.0), "restore": (175.0, 190.0)},
        limits_ms={"version": 50.0, "help": 50.0, "restore": 150.0},
        remeasure_fn=remeasure,
    )
    assert retries == ["restore"], retries
    assert len(failures) == 1 and "restore" in failures[0], failures
    assert len(notes) == 1, notes


def test_binary_size_breach_fails_without_retry() -> None:
    retries: list[str] = []
    failures, notes = bench.evaluate_budgets(
        size_mb=8.01,
        max_binary_mb=8.0,
        first_round={"version": (1.0, 2.0), "help": (1.0, 2.0), "restore": (5.0, 6.0)},
        limits_ms={"version": 50.0, "help": 50.0, "restore": 150.0},
        remeasure_fn=lambda name: (retries.append(name) or (1.0, 1.0)),
    )
    assert retries == [], retries
    assert not notes, notes
    assert len(failures) == 1 and "binary size" in failures[0], failures


def test_rpc_restore_timeout_and_invalid_reply() -> None:
    with tempfile.TemporaryDirectory(prefix="zpi-bench-unit-") as td:
        tmp = Path(td)
        sess = tmp / "s.jsonl"
        bench.write_synthetic_session(sess, str(tmp), 4)

        # 1. Hanging process hits bounded readline timeout cleanly and is killed.
        hang = tmp / "hang.sh"
        hang.write_text("#!/bin/sh\nsleep 30\n", encoding="utf-8")
        hang.chmod(hang.stat().st_mode | stat.S_IXUSR)
        try:
            bench.bench_rpc_restore(hang, sess, tmp, {"PATH": "/usr/bin:/bin"}, warmups=0, samples=1, timeout_s=0.3)
        except TimeoutError:
            pass
        else:
            raise AssertionError("Expected TimeoutError for hanging RPC binary")

        # 2. Non-success RPC response fails validation (even if process exits without reading stdin).
        bad = tmp / "bad.sh"
        bad.write_text('#!/bin/sh\nprintf \'{"id":"1","type":"response","success":false}\\n\'\n', encoding="utf-8")
        bad.chmod(bad.stat().st_mode | stat.S_IXUSR)
        try:
            bench.bench_rpc_restore(bad, sess, tmp, {"PATH": "/usr/bin:/bin"}, warmups=0, samples=1, timeout_s=2.0)
        except RuntimeError as exc:
            assert "Unexpected RPC state reply" in str(exc), exc
        else:
            raise AssertionError("Expected RuntimeError for unsuccessful RPC response")


def main() -> int:
    test_exact_boundary_passes_without_retry()
    test_first_breach_second_pass_recovers()
    test_consecutive_breach_fails()
    test_binary_size_breach_fails_without_retry()
    test_rpc_restore_timeout_and_invalid_reply()
    print("Bench smoke unit tests passed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
