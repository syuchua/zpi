#!/usr/bin/env python3
"""Run Zpi's offline E2E suites in parallel with fast loopback HTTPServer binding."""

from __future__ import annotations

import argparse
import concurrent.futures
import os
import platform
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CI_SITE = ROOT / "tests" / "helpers"


def build_unit_suites() -> list[tuple[str, list[str]]]:
    py = sys.executable
    return [
        ("unit/test-package-release.py", [py, "tests/unit/test-package-release.py"]),
        ("unit/test-install.py", [py, "tests/unit/test-install.py"]),
        ("unit/test-bench-smoke.py", [py, "tests/unit/test-bench-smoke.py"]),
    ]


def build_integration_suites(zpi: Path, pi_sdk: str) -> list[tuple[str, list[str]]]:
    py = sys.executable
    zpi_str = str(zpi)
    # Schedule heavier suites first (LPT) to minimize parallel tail latency.
    suites: list[tuple[str, list[str]]] = [
        ("integration/test-cli.py", [py, "tests/integration/test-cli.py"]),
        ("integration/test-sdk-and-examples.py", [py, "tests/integration/test-sdk-and-examples.py", zpi_str]),
        ("integration/test-zpi-plugin-cli.py", [py, "tests/integration/test-zpi-plugin-cli.py"]),
        ("integration/test-zpi-plugin-cli.py --examples-only", [py, "tests/integration/test-zpi-plugin-cli.py", "--examples-only"]),
        ("integration/test-trusted-execution.py", [py, "tests/integration/test-trusted-execution.py", zpi_str]),
        ("integration/test-rpc.py", [py, "tests/integration/test-rpc.py", zpi_str]),
        ("integration/test-opt4.py", [py, "tests/integration/test-opt4.py", zpi_str]),
        ("integration/test-waves-1-3.py", [py, "tests/integration/test-waves-1-3.py", zpi_str]),
        ("integration/test-ux-protocol-subagent.py", [py, "tests/integration/test-ux-protocol-subagent.py", zpi_str]),
        ("integration/test-subagent-goal.py", [py, "tests/integration/test-subagent-goal.py", zpi_str]),
        ("integration/test-usability-upgrades.py", [py, "tests/integration/test-usability-upgrades.py", zpi_str]),
        ("integration/test-connectivity-extensibility.py", [py, "tests/integration/test-connectivity-extensibility.py"]),
        ("integration/test-context-budget.py", [py, "tests/integration/test-context-budget.py"]),
        ("integration/test-acp.py", [py, "tests/integration/test-acp.py", zpi_str]),
        ("integration/test-acp-controls.py", [py, "tests/integration/test-acp-controls.py", zpi_str]),
        ("integration/test-rpc-client.mjs", ["node", "tests/integration/test-rpc-client.mjs", zpi_str]),
        ("integration/test-zpi-plugin-host.py", [py, "tests/integration/test-zpi-plugin-host.py"]),
    ]
    if pi_sdk:
        suites.append(("integration/test-ts-host.py", [py, "tests/integration/test-ts-host.py", pi_sdk]))
    return suites


def build_suites(zpi: Path, pi_sdk: str, tier: str = "all") -> list[tuple[str, list[str]]]:
    if tier == "unit":
        return build_unit_suites()
    if tier == "integration":
        return build_integration_suites(zpi, pi_sdk)
    return build_integration_suites(zpi, pi_sdk) + build_unit_suites()


def make_env(zpi: Path) -> dict[str, str]:
    env = os.environ.copy()
    env["ZPI_BIN"] = str(zpi)
    env["ZPI_TEST_BINARY"] = str(zpi)
    existing_pp = env.get("PYTHONPATH", "")
    env["PYTHONPATH"] = f"{CI_SITE}{os.pathsep}{existing_pp}" if existing_pp else str(CI_SITE)
    if not env.get("ZPI_TEST_NATIVE_PLUGINS"):
        ext = "dylib" if platform.system() == "Darwin" else "so"
        lib_dir = zpi.parent.parent / "lib"
        c_lib = lib_dir / f"libzpi-native-c-fixture.{ext}"
        zig_lib = lib_dir / f"libzpi-native-zig-fixture.{ext}"
        if c_lib.exists() and zig_lib.exists():
            env["ZPI_TEST_NATIVE_PLUGINS"] = f"{c_lib}:{zig_lib}"
    return env


def run_one(name: str, cmd: list[str], env: dict[str, str]) -> tuple[str, int, float, str]:
    started = time.monotonic()
    proc = subprocess.run(
        cmd,
        cwd=ROOT,
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        errors="replace",
    )
    elapsed = time.monotonic() - started
    return name, proc.returncode, elapsed, proc.stdout


def main() -> int:
    parser = argparse.ArgumentParser(description="Run Zpi offline E2E suites in parallel.")
    parser.add_argument("--zpi", type=Path, default=ROOT / "zig-out" / "bin" / "zpi")
    parser.add_argument("--pi-sdk", default=os.environ.get("ZPI_PI_SDK", ""))
    parser.add_argument("--tier", choices=["unit", "integration", "all"], default="all")
    parser.add_argument("--jobs", type=int, default=min(4, max(2, os.cpu_count() or 2)))
    args = parser.parse_args()

    zpi = args.zpi.resolve()
    if args.tier != "unit" and not zpi.exists():
        print(f"error: zpi binary not found at {zpi}", file=sys.stderr)
        return 2

    suites = build_suites(zpi, args.pi_sdk, args.tier)
    env = make_env(zpi)
    jobs = max(1, min(args.jobs, len(suites)))
    print(f"Running {len(suites)} E2E suites with jobs={jobs} (zpi={zpi})", flush=True)

    wall_start = time.monotonic()
    failures: list[tuple[str, int, float, str]] = []
    sum_elapsed = 0.0

    with concurrent.futures.ThreadPoolExecutor(max_workers=jobs) as pool:
        future_map = {
            pool.submit(run_one, name, cmd, env): name
            for name, cmd in suites
        }
        for fut in concurrent.futures.as_completed(future_map):
            name, rc, elapsed, output = fut.result()
            sum_elapsed += elapsed
            if rc == 0:
                print(f"[PASS] {name} ({elapsed:.1f}s)", flush=True)
            else:
                print(f"[FAIL] {name} (exit={rc}, {elapsed:.1f}s)", flush=True)
                failures.append((name, rc, elapsed, output))

    wall_elapsed = time.monotonic() - wall_start
    if failures:
        for name, rc, elapsed, output in failures:
            print(f"\n===== FAILURE: {name} (exit={rc}, {elapsed:.1f}s) =====", file=sys.stderr)
            print(output, file=sys.stderr, end="" if output.endswith("\n") else "\n")
        print(
            f"\n{len(failures)}/{len(suites)} E2E suites failed "
            f"(wall={wall_elapsed:.1f}s, cpu_sum={sum_elapsed:.1f}s).",
            file=sys.stderr,
        )
        return 1

    print(
        f"All {len(suites)} E2E suites passed "
        f"(wall={wall_elapsed:.1f}s, cpu_sum={sum_elapsed:.1f}s).",
        flush=True,
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
