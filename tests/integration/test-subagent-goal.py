#!/usr/bin/env python3
"""Offline end-to-end fixture tests for enhanced subagent capabilities and `/goal`.

Covers:
1. Subagent `readOnly` and `tools` subset filtering (strict intersection, zero privilege escalation)
2. Subagent per-task `model`, `thinkingLevel`, `systemPrompt`, `context`, `maxTurns`,
   plus structured telemetry (`turns`, `toolCalls`, `durationMs`, `usage`, `summary`)
3. Worktree untracked file diff capture + `settings.json` `subagentIsolation: "auto"`
4. `/goal` multi-iteration loop ignoring fenced `<goal-complete/>` until real completion
5. `/goal --verify "<cmd>"` fail -> diagnose/fix -> pass loop in `--mode json`
6. `/goal` `<goal-blocked>` clean early stop & `--max-iterations` cap
7. `/goal --verify` fail-closed security enforcement under `--security secure`
8. Interactive PTY TUI `/goal`, `/goal status`, and formatted subagent tool cards
9. RPC v1.1 `goal_update` lifecycle events with single terminal `turn_end` / `agent_settled`
"""

import http.server
import json
import os
import pathlib
import pty
import select
import shutil
import socketserver
import subprocess
import sys
import tempfile
import threading
import time


class MockProvider(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True

    def __init__(self):
        super().__init__(("127.0.0.1", 0), Handler)
        self.lock = threading.Lock()
        self.requests = []
        self.goal_counters = {}
        self.failures = []


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        pass

    def _send_sse(self, chunks):
        body = "".join(f"data: {json.dumps(c)}\n\n" for c in chunks) + "data: [DONE]\n\n"
        encoded = body.encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(encoded)))
        self.end_headers()
        self.wfile.write(encoded)

    def _text_chunks(self, text, usage=None):
        chunks = [
            {"choices": [{"index": 0, "delta": {"content": text}, "finish_reason": None}]},
            {"choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
        ]
        if usage:
            chunks.append({"choices": [], "usage": usage})
        return chunks

    def _tool_chunks(self, call_id, name, arguments, usage=None):
        chunks = [
            {
                "choices": [
                    {
                        "index": 0,
                        "delta": {
                            "tool_calls": [
                                {
                                    "index": 0,
                                    "id": call_id,
                                    "type": "function",
                                    "function": {"name": name, "arguments": json.dumps(arguments)},
                                }
                            ]
                        },
                        "finish_reason": "tool_calls",
                    }
                ]
            }
        ]
        if usage:
            chunks.append({"choices": [], "usage": usage})
        return chunks

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        raw = self.rfile.read(length)
        req = json.loads(raw.decode("utf-8"))
        messages = req.get("messages", [])
        tools = {t["function"]["name"] for t in req.get("tools", [])}
        model_id = req.get("model", "")
        reasoning_effort = req.get("reasoning_effort")
        system_texts = [m["content"] for m in messages if m.get("role") == "system"]
        user_texts = [m["content"] for m in messages if m.get("role") == "user"]
        tool_results = [m for m in messages if m.get("role") == "tool"]

        with self.server.lock:
            self.server.requests.append(
                {
                    "model": model_id,
                    "reasoning_effort": reasoning_effort,
                    "tools": sorted(tools),
                    "system": system_texts,
                    "users": user_texts,
                }
            )

        first_user = user_texts[0] if user_texts else ""
        last_user = user_texts[-1] if user_texts else ""

        try:
            # --- Subagent test scenarios ---
            if first_user == "sub-filter-test":
                if not tool_results:
                    self._send_sse(
                        self._tool_chunks(
                            "call-filter",
                            "subagent",
                            {
                                "tasks": [
                                    {"name": "ro", "task": "child-ro", "readOnly": True},
                                    {"name": "narrow", "task": "child-narrow", "tools": ["read", "grep", "bash"]},
                                    {
                                        "name": "ro-combo",
                                        "task": "child-ro-combo",
                                        "readOnly": True,
                                        "tools": ["read", "bash"],
                                    },
                                ]
                            },
                        )
                    )
                    return
                payload = json.loads(tool_results[-1]["content"])
                assert payload["summary"] == {"completed": 3, "failed": 0, "total": 3}, payload
                by_name = {r["name"]: r for r in payload["results"]}
                assert by_name["ro"]["text"] == "tools=read", by_name["ro"]
                assert by_name["narrow"]["text"] == "tools=bash,read", by_name["narrow"]
                assert by_name["ro-combo"]["text"] == "tools=read", by_name["ro-combo"]
                self._send_sse(self._text_chunks("filter ok"))
                return

            if first_user in ("child-ro", "child-narrow", "child-ro-combo"):
                self._send_sse(
                    self._text_chunks(
                        "tools=" + ",".join(sorted(tools)),
                        usage={"prompt_tokens": 12, "completion_tokens": 5, "total_tokens": 17},
                    )
                )
                return

            if first_user == "sub-override-test":
                if not tool_results:
                    self._send_sse(
                        self._tool_chunks(
                            "call-override",
                            "subagent",
                            {
                                "tasks": [
                                    {
                                        "name": "fast-auditor",
                                        "task": "audit-a",
                                        "model": "openai/fast-model",
                                        "thinkingLevel": "low",
                                        "systemPrompt": "You are a strict auditor.",
                                        "context": "Module X handles auth.",
                                        "maxTurns": 2,
                                        "readOnly": True,
                                    },
                                    {
                                        "name": "deep-reviewer",
                                        "task": "audit-b",
                                        "model": "openai/deep-model",
                                        "thinkingLevel": "high",
                                        "maxTurns": 3,
                                    },
                                ]
                            },
                        )
                    )
                    return
                payload = json.loads(tool_results[-1]["content"])
                by_name = {r["name"]: r for r in payload["results"]}
                a = by_name["fast-auditor"]
                b = by_name["deep-reviewer"]
                assert a["status"] == "completed" and a["model"] == "openai/fast-model", a
                assert a["turns"] == 1 and a["toolCalls"] == 0 and a["durationMs"] >= 0, a
                assert a["usage"]["totalTokens"] == 45, a
                assert b["status"] == "completed" and b["model"] == "openai/deep-model", b
                assert b["turns"] == 2 and b["toolCalls"] == 1, b
                assert b["usage"]["totalTokens"] == 70, b
                self._send_sse(self._text_chunks("override ok"))
                return

            if "audit-a" in first_user:
                assert model_id == "fast-model", model_id
                assert reasoning_effort == "low", reasoning_effort
                assert any("You are a strict auditor." in s for s in system_texts), system_texts
                assert "Module X handles auth." in first_user, first_user
                assert "write" not in tools, tools
                self._send_sse(
                    self._text_chunks(
                        "audit-a done",
                        usage={"prompt_tokens": 30, "completion_tokens": 15, "total_tokens": 45},
                    )
                )
                return

            if first_user == "audit-b":
                assert model_id == "deep-model", model_id
                assert reasoning_effort == "high", reasoning_effort
                if not tool_results:
                    self._send_sse(
                        self._tool_chunks(
                            "child-read-1",
                            "read",
                            {"path": "tracked.txt"},
                            usage={"prompt_tokens": 20, "completion_tokens": 10, "total_tokens": 30},
                        )
                    )
                    return
                self._send_sse(
                    self._text_chunks(
                        "audit-b done",
                        usage={"prompt_tokens": 25, "completion_tokens": 15, "total_tokens": 40},
                    )
                )
                return

            if first_user == "sub-worktree-untracked":
                if not tool_results:
                    self._send_sse(
                        self._tool_chunks(
                            "call-wt",
                            "subagent",
                            {
                                "tasks": [
                                    {"name": "creator", "task": "wt-create-new"},
                                    {"name": "editor", "task": "wt-edit-tracked"},
                                ]
                            },
                        )
                    )
                    return
                payload = json.loads(tool_results[-1]["content"])
                by_name = {r["name"]: r for r in payload["results"]}
                c = by_name["creator"]
                e = by_name["editor"]
                assert c["status"] == "completed" and c["worktree"]["isolated"] is True, c
                assert "new_module.txt" in c["worktree"]["changedFiles"], c["worktree"]
                assert "+hello from untracked file" in c["worktree"]["diff"], c["worktree"]
                assert e["status"] == "completed" and e["worktree"]["isolated"] is True, e
                assert "tracked.txt" in e["worktree"]["changedFiles"], e["worktree"]
                assert "+edited tracked" in e["worktree"]["diff"], e["worktree"]
                self._send_sse(self._text_chunks("worktree untracked ok"))
                return

            if first_user == "wt-create-new":
                if not tool_results:
                    self._send_sse(
                        self._tool_chunks(
                            "wt-w1",
                            "write",
                            {"path": "new_module.txt", "content": "hello from untracked file\n"},
                        )
                    )
                    return
                self._send_sse(self._text_chunks("created new_module.txt"))
                return

            if first_user == "wt-edit-tracked":
                if not tool_results:
                    self._send_sse(
                        self._tool_chunks(
                            "wt-w2",
                            "write",
                            {"path": "tracked.txt", "content": "edited tracked\n"},
                        )
                    )
                    return
                self._send_sse(self._text_chunks("edited tracked.txt"))
                return

            if last_user == "tui-subagent-card":
                if not tool_results:
                    self._send_sse(
                        self._tool_chunks(
                            "call-tui-sub",
                            "subagent",
                            {"name": "inspector", "task": "child-ro", "readOnly": True},
                        )
                    )
                    return
                self._send_sse(self._text_chunks("TUI subagent finished"))
                return

            # --- /goal scenarios ---
            if "[Goal Mode" in first_user:
                if "Ship feature X" in first_user:
                    n = len(user_texts)
                    if n == 1:
                        self._send_sse(self._text_chunks("Step 1 done, continuing..."))
                    elif n == 2:
                        self._send_sse(
                            self._text_chunks("Example marker:\n```xml\n<goal-complete/>\n```\nStill verifying.")
                        )
                    else:
                        self._send_sse(self._text_chunks("All verified.\n<goal-complete/>"))
                    return

                if "Create verified.ok" in first_user:
                    n = len(user_texts)
                    if n == 1:
                        self._send_sse(self._text_chunks("Prematurely claiming done.\n<goal-complete/>"))
                        return
                    # Iteration 2 sees verification failure and fixes it with write tool.
                    assert "verification failed" in last_user, last_user
                    if not tool_results:
                        self._send_sse(
                            self._tool_chunks(
                                "goal-write-ok",
                                "write",
                                {"path": "verified.ok", "content": "ok\n"},
                            )
                        )
                        return
                    self._send_sse(self._text_chunks("Fixed and verified.\n<goal-complete/>"))
                    return

                if "Deploy to prod" in first_user:
                    self._send_sse(self._text_chunks("Cannot deploy.\n<goal-blocked>Missing PROD_TOKEN</goal-blocked>"))
                    return

                if "Never finishes" in first_user:
                    self._send_sse(self._text_chunks(f"Still working step {len(user_texts)}..."))
                    return

                if "Secure verify check" in first_user:
                    self._send_sse(self._text_chunks("Done.\n<goal-complete/>"))
                    return

                if "Complete demo" in first_user or "RPC goal" in first_user:
                    n = len(user_texts)
                    if n == 1:
                        self._send_sse(self._text_chunks("First pass progress."))
                    else:
                        self._send_sse(self._text_chunks("Goal finished cleanly.\n<goal-complete/>"))
                    return

            self._send_sse(self._text_chunks("unexpected: " + first_user[:60]))
        except Exception as exc:
            with self.server.lock:
                self.server.failures.append(repr(exc))
            self.send_response(500)
            self.end_headers()


def init_git_repo(repo_dir: pathlib.Path):
    repo_dir.mkdir(parents=True, exist_ok=True)
    for cmd in (
        ["git", "init"],
        ["git", "config", "user.email", "test@example.com"],
        ["git", "config", "user.name", "Test"],
    ):
        subprocess.run(cmd, cwd=repo_dir, check=True, capture_output=True)
    (repo_dir / "tracked.txt").write_text("original\n")
    subprocess.run(["git", "add", "tracked.txt"], cwd=repo_dir, check=True, capture_output=True)
    subprocess.run(["git", "commit", "-m", "initial"], cwd=repo_dir, check=True, capture_output=True)


def run_pty_session(args, env, interactions, timeout=20):
    master, slave = pty.openpty()
    proc = subprocess.Popen(
        args,
        stdin=slave,
        stdout=slave,
        stderr=slave,
        env=env,
        close_fds=True,
    )
    os.close(slave)
    buf = bytearray()
    try:
        def read_until(needle: bytes, wait_s: float = timeout):
            deadline = time.monotonic() + wait_s
            while needle not in buf:
                rem = deadline - time.monotonic()
                if rem <= 0:
                    raise AssertionError(f"Timed out waiting for {needle!r}; got:\n{buf.decode('utf-8', 'replace')}")
                ready, _, _ = select.select([master], [], [], min(0.2, rem))
                if ready:
                    try:
                        chunk = os.read(master, 8192)
                    except OSError:
                        break
                    if not chunk:
                        break
                    buf.extend(chunk)

        for send_bytes, expect_bytes in interactions:
            if send_bytes is not None:
                os.write(master, send_bytes)
            if expect_bytes is not None:
                read_until(expect_bytes)
        proc.wait(timeout=10)
        return buf.decode("utf-8", "replace"), proc.returncode
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait(timeout=5)
        os.close(master)


def main():
    binary = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin/zpi").resolve()
    assert binary.exists(), f"missing binary: {binary}"

    server = MockProvider()
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    endpoint = f"http://127.0.0.1:{server.server_port}/v1"

    try:
        with tempfile.TemporaryDirectory(prefix="zpi-subagent-goal-") as tmp:
            root = pathlib.Path(tmp)
            repo = root / "repo"
            init_git_repo(repo)
            agent_dir = root / "agent-dir"
            agent_dir.mkdir()
            (agent_dir / "settings.json").write_text(json.dumps({"subagentIsolation": "auto"}))

            env = {
                "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
                "HOME": str(root / "home"),
                "TERM": "dumb",
                "PI_CODING_AGENT_DIR": str(agent_dir),
            }
            (root / "home").mkdir()

            base = [
                str(binary),
                "--no-proxy",
                "--no-session",
                "--cwd",
                str(repo),
                "--endpoint",
                endpoint,
                "--api-key",
                "test-key",
                "--provider",
                "openai",
                "--model",
                "base-model",
            ]

            # 1. Subagent readOnly & tools subset filtering
            r1 = subprocess.run(
                base + ["--tools", "subagent,read,write,edit,bash", "-p", "sub-filter-test"],
                capture_output=True,
                text=True,
                env=env,
                timeout=20,
            )
            assert r1.returncode == 0 and r1.stdout.strip() == "filter ok", (r1.returncode, r1.stdout, r1.stderr, server.failures)
            print("  [ok] subagent readOnly + tools subset filtering (no privilege escalation)")

            # 2. Subagent model/thinkingLevel/systemPrompt/context/maxTurns + telemetry
            r2 = subprocess.run(
                base + ["--tools", "subagent,read,write", "-p", "sub-override-test"],
                capture_output=True,
                text=True,
                env=env,
                timeout=20,
            )
            assert r2.returncode == 0 and r2.stdout.strip() == "override ok", (r2.returncode, r2.stdout, r2.stderr, server.failures)
            print("  [ok] subagent model/thinkingLevel/systemPrompt/context overrides + telemetry")

            # 3. Worktree untracked file diff capture via settings.json subagentIsolation: "auto"
            r3 = subprocess.run(
                base + ["--tools", "subagent,read,write", "-p", "sub-worktree-untracked"],
                capture_output=True,
                text=True,
                env=env,
                timeout=20,
            )
            assert r3.returncode == 0 and r3.stdout.strip() == "worktree untracked ok", (r3.returncode, r3.stdout, r3.stderr, server.failures)
            assert not (repo / "new_module.txt").exists(), "worktree leaked untracked file into parent"
            assert (repo / "tracked.txt").read_text() == "original\n", "worktree modified parent tracked file"
            print("  [ok] worktree untracked file diff capture + settings.json subagentIsolation=auto")

            # 4. /goal multi-iteration continuation ignoring fenced <goal-complete/>
            r4 = subprocess.run(
                base + ["--no-tools", "-p", "/goal --max-iterations 4 Ship feature X"],
                capture_output=True,
                text=True,
                env=env,
                timeout=20,
            )
            assert r4.returncode == 0 and "All verified." in r4.stdout, (r4.returncode, r4.stdout, r4.stderr, server.failures)
            print("  [ok] /goal multi-iteration continuation + fenced marker immunity")

            # 5. /goal --verify fail -> fix -> pass in --mode json
            r5 = subprocess.run(
                base + ["--mode", "json", "--tools", "write,read", '/goal --max-iterations 4 --verify "test -f verified.ok" Create verified.ok'],
                capture_output=True,
                text=True,
                env=env,
                timeout=20,
            )
            assert r5.returncode == 0, (r5.returncode, r5.stderr, server.failures)
            events = [json.loads(line) for line in r5.stdout.splitlines() if line.strip()]
            goal_phases = [e["phase"] for e in events if e.get("type") == "goal_update"]
            assert goal_phases == [
                "started",
                "iteration_start",
                "verifying",
                "verify_failed",
                "iteration_start",
                "verifying",
                "verify_passed",
                "achieved",
            ], goal_phases
            settled = [e for e in events if e.get("type") == "agent_settled"]
            assert len(settled) == 1, settled
            assert (repo / "verified.ok").exists()
            print("  [ok] /goal --verify fail -> diagnose/fix -> pass lifecycle")

            # 6. /goal <goal-blocked> early stop & --max-iterations cap
            r6 = subprocess.run(
                base + ["--mode", "json", "--no-tools", "/goal --max-iterations 5 Deploy to prod"],
                capture_output=True,
                text=True,
                env=env,
                timeout=20,
            )
            assert r6.returncode == 0, (r6.returncode, r6.stderr)
            ev6 = [json.loads(line) for line in r6.stdout.splitlines() if line.strip()]
            blocked_ev = [e for e in ev6 if e.get("type") == "goal_update" and e.get("phase") == "blocked"]
            assert len(blocked_ev) == 1 and blocked_ev[0]["iteration"] == 1 and blocked_ev[0]["detail"] == "Missing PROD_TOKEN", ev6

            r7 = subprocess.run(
                base + ["--mode", "json", "--no-tools", "/goal --max-iterations 2 Never finishes"],
                capture_output=True,
                text=True,
                env=env,
                timeout=20,
            )
            assert r7.returncode == 0, (r7.returncode, r7.stderr)
            ev7 = [json.loads(line) for line in r7.stdout.splitlines() if line.strip()]
            inc_ev = [e for e in ev7 if e.get("type") == "goal_update" and e.get("phase") == "incomplete"]
            assert len(inc_ev) == 1 and inc_ev[0]["iteration"] == 2, ev7
            print("  [ok] /goal <goal-blocked> early stop and --max-iterations cap")

            # 7. /goal --verify obeys --security secure (fail-closed)
            sec_audit = root / "goal-sec-audit.jsonl"
            r8 = subprocess.run(
                base
                + [
                    "--no-tools",
                    "--security",
                    "secure",
                    "--audit-log",
                    str(sec_audit),
                    "-p",
                    '/goal --max-iterations 2 --verify "echo pwned > escaped.txt" Secure verify check',
                ],
                capture_output=True,
                text=True,
                env=env,
                timeout=20,
            )
            assert r8.returncode != 0 and "CapabilityDenied" in r8.stderr, (r8.returncode, r8.stderr)
            assert not (repo / "escaped.txt").exists()
            print("  [ok] /goal --verify fail-closed under --security secure")

            # 8. Interactive PTY TUI: /goal usage, /goal status, /goal run, /new reset, formatted subagent card
            pty_out, pty_rc = run_pty_session(
                base + ["--tui-mode", "regular", "--tools", "subagent,read"],
                env=env,
                interactions=[
                    (None, b"> "),
                    (b"/goal\n", b"Usage: /goal"),
                    (b"/goal status\n", b"No active or recent goal."),
                    (b"/goal --max-iterations 3 Complete demo\n", b"[goal: achieved in 2/3 iterations]"),
                    (b"/goal status\n", b"Goal status: achieved (iteration 2/3"),
                    (b"/new\n", b"[new session]"),
                    (b"/goal status\n", b"No active or recent goal."),
                    (b"tui-subagent-card\n", b"TUI subagent finished"),
                    (b"/exit\n", None),
                ],
            )
            assert pty_rc == 0, (pty_rc, pty_out)
            assert "inspector" in pty_out and "tools=read" in pty_out, pty_out
            assert '"timedOut"' not in pty_out, f"Raw JSON leaked into TUI subagent card:\n{pty_out}"
            print("  [ok] TUI /goal, /goal status, and human-readable subagent tool card")

            # 9. RPC v1.1 goal_update events
            proc = subprocess.Popen(
                base + ["--mode", "rpc", "--no-tools"],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                env=env,
                text=True,
            )
            try:
                proc.stdin.write(json.dumps({"id": "init", "type": "initialize", "capabilities": {"turnEvents": True}}) + "\n")
                proc.stdin.write(json.dumps({"id": "g1", "type": "prompt", "message": "/goal --max-iterations 3 RPC goal"}) + "\n")
                proc.stdin.flush()
                rpc_events = []
                deadline = time.monotonic() + 15
                while time.monotonic() < deadline:
                    line = proc.stdout.readline()
                    if not line:
                        break
                    rec = json.loads(line)
                    rpc_events.append(rec)
                    if rec.get("type") == "agent_settled":
                        break
                proc.stdin.close()
                proc.wait(timeout=5)
                rpc_goal_phases = [e["phase"] for e in rpc_events if e.get("type") == "goal_update"]
                assert rpc_goal_phases == ["started", "iteration_start", "continuing", "iteration_start", "achieved"], rpc_events
                assert sum(1 for e in rpc_events if e.get("type") == "turn_end") == 1, rpc_events
                assert sum(1 for e in rpc_events if e.get("type") == "agent_settled") == 1, rpc_events
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait(timeout=5)
            print("  [ok] RPC v1.1 goal_update lifecycle events")

            assert not server.failures, server.failures
            print("Subagent + /goal fixture suite passed!")
    finally:
        server.shutdown()
        server.server_close()


if __name__ == "__main__":
    main()
