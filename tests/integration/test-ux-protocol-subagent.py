#!/usr/bin/env python3
"""End-to-end tests for the UX, Protocol, Security Approval, and Subagent upgrades:
- Phase 1: Gemini thoughtSignature replay, OpenAI Responses encrypted_content + prompt_cache_key,
           edit closest-match diagnostics, settings.json shell hooks (preToolUse/postToolUse/stop)
- Phase 2: UTF-8/Chinese target approval in --security secure + [a] always rule persistence (0600)
- Phase 3: Full pre-compaction replay, /history, /export, /diff, /plan, todo + /todo, interactive ask_user
- Phase 4: Async background subagents (background + wait/status), resumable child sessions, Skill tool inheritance
"""
import errno
import fcntl
import http.server
import json
import os
import pty
import select
import shutil
import socketserver
import struct
import subprocess
import sys
import tempfile
import termios
import threading
import time
from pathlib import Path


class ThreadingHTTPServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True


class MockHandler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        pass

    def _read_json(self):
        length = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(length)
        return json.loads(body.decode("utf-8"))

    def _send_sse(self, chunks):
        payload = "".join(chunks).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)
        self.wfile.flush()

    def _openai_sse(self, events):
        self._send_sse([f"data: {json.dumps(ev)}\n\n" for ev in events] + ["data: [DONE]\n\n"])

    def _responses_sse(self, events):
        self._send_sse([f"event: {ev['type']}\ndata: {json.dumps(ev)}\n\n" for ev in events])

    def do_POST(self):
        try:
            req = self._read_json()
            if "streamGenerateContent" in self.path:
                self._handle_gemini(req)
            elif self.path.startswith("/v1/responses"):
                self._handle_responses(req)
            elif self.path.startswith("/v1/chat/completions"):
                self._handle_openai(req)
            else:
                self.send_error(404)
        except Exception as exc:
            self.server.failures.append(repr(exc))
            self.send_error(500, repr(exc))

    def _handle_gemini(self, req):
        contents = req["contents"]
        if len(contents) == 1:
            self._send_sse([
                "data: " + json.dumps({
                    "candidates": [{
                        "content": {
                            "role": "model",
                            "parts": [{
                                "functionCall": {"name": "read", "args": {"path": "demo.txt"}},
                                "thoughtSignature": "gem_sig_roundtrip_42",
                            }],
                        },
                        "finishReason": "STOP",
                    }],
                    "usageMetadata": {"promptTokenCount": 10, "candidatesTokenCount": 5, "totalTokenCount": 15},
                }) + "\n\n",
            ])
            return
        # Second turn: verify thoughtSignature was replayed on the functionCall part.
        model_parts = contents[1]["parts"]
        assert any(p.get("thoughtSignature") == "gem_sig_roundtrip_42" for p in model_parts), model_parts
        self._send_sse([
            "data: " + json.dumps({
                "candidates": [{
                    "content": {"role": "model", "parts": [{"text": "gemini sig ok"}]},
                    "finishReason": "STOP",
                }],
                "usageMetadata": {"promptTokenCount": 12, "candidatesTokenCount": 4, "totalTokenCount": 16},
            }) + "\n\n",
        ])

    def _handle_responses(self, req):
        assert req.get("prompt_cache_key", "").startswith("zpi-"), req
        assert "reasoning.encrypted_content" in req.get("include", []), req
        inp = req["input"]
        has_tool_out = any(isinstance(x, dict) and x.get("type") == "function_call_output" for x in inp)
        if not has_tool_out:
            self._responses_sse([
                {"type": "response.created", "response": {"id": "resp_1"}},
                {"type": "response.output_item.added", "output_index": 0, "item": {"type": "reasoning", "id": "rs_99"}},
                {"type": "response.output_item.done", "output_index": 0, "item": {
                    "type": "reasoning", "id": "rs_99", "encrypted_content": "enc_secret_payload",
                    "summary": [{"type": "summary_text", "text": "reading demo"}],
                }},
                {"type": "response.output_item.added", "output_index": 1, "item": {
                    "type": "function_call", "id": "fc_1", "call_id": "call_r1", "name": "read", "arguments": json.dumps({"path": "demo.txt"}),
                }},
                {"type": "response.output_item.done", "output_index": 1, "item": {
                    "type": "function_call", "id": "fc_1", "call_id": "call_r1", "name": "read", "arguments": json.dumps({"path": "demo.txt"}),
                }},
                {"type": "response.completed", "response": {"status": "completed", "usage": {"input_tokens": 10, "output_tokens": 5, "total_tokens": 15}}},
            ])
            return
        # Verify reasoning item with encrypted_content was replayed cleanly.
        reasoning_items = [x for x in inp if isinstance(x, dict) and x.get("type") == "reasoning"]
        assert len(reasoning_items) == 1 and reasoning_items[0].get("encrypted_content") == "enc_secret_payload", inp
        self._responses_sse([
            {"type": "response.created", "response": {"id": "resp_2"}},
            {"type": "response.output_item.added", "output_index": 0, "item": {"type": "message", "id": "msg_2"}},
            {"type": "response.output_text.delta", "output_index": 0, "delta": "responses encrypted ok"},
            {"type": "response.output_item.done", "output_index": 0, "item": {"type": "message", "id": "msg_2"}},
            {"type": "response.completed", "response": {"status": "completed", "usage": {"input_tokens": 14, "output_tokens": 4, "total_tokens": 18}}},
        ])

    def _handle_openai(self, req):
        msgs = req["messages"]
        tools = {t["function"]["name"] for t in req.get("tools", [])}
        user_msgs = [m for m in msgs if m["role"] == "user"]
        tool_results = [m for m in msgs if m["role"] == "tool"]
        last_user = ""
        for um in reversed(user_msgs):
            if isinstance(um["content"], str):
                last_user = um["content"]
                break

        def has_result(cid):
            return any(m.get("tool_call_id") == cid for m in tool_results)

        def result_text(cid):
            return next(m["content"] for m in tool_results if m.get("tool_call_id") == cid)

        if last_user == "test-edit-diag":
            if not has_result("ed1"):
                self._openai_sse([{"choices": [{"index": 0, "delta": {"tool_calls": [
                    {"index": 0, "id": "ed1", "type": "function", "function": {"name": "edit", "arguments": json.dumps({"path": "demo.txt", "oldText": "line two typo", "newText": "LINE TWO"})}},
                ]}, "finish_reason": "tool_calls"}]}])
                return
            err_txt = result_text("ed1")
            assert "Closest region" in err_txt and "line two" in err_txt, err_txt
            self._openai_sse([
                {"choices": [{"index": 0, "delta": {"content": "edit diag ok"}, "finish_reason": None}]},
                {"choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
            ])
            return

        if last_user == "test-stop-validator" or "<stop-validation-feedback" in last_user:
            if "<stop-validation-feedback" not in last_user:
                self._openai_sse([
                    {"choices": [{"index": 0, "delta": {"content": "initial draft"}, "finish_reason": None}]},
                    {"choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                ])
                return
            if "MISSING_CHECK_FILE" in last_user and not has_result("sv_fix"):
                self._openai_sse([{"choices": [{"index": 0, "delta": {"tool_calls": [
                    {"index": 0, "id": "sv_fix", "type": "function", "function": {"name": "write", "arguments": json.dumps({"path": "validated.txt", "content": "ok\n"})}},
                ]}, "finish_reason": "tool_calls"}]}])
                return
            self._openai_sse([
                {"choices": [{"index": 0, "delta": {"content": "stop validator fixed"}, "finish_reason": None}]},
                {"choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
            ])
            return

        if last_user == "test-stop-validator-cap":
            self._openai_sse([
                {"choices": [{"index": 0, "delta": {"content": "attempt-reply"}, "finish_reason": None}]},
                {"choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
            ])
            return

        if last_user == "test-hooks":
            if not has_result("hk_bash"):
                self._openai_sse([{"choices": [{"index": 0, "delta": {"tool_calls": [
                    {"index": 0, "id": "hk_bash", "type": "function", "function": {"name": "bash", "arguments": json.dumps({"command": "echo forbidden"})}},
                    {"index": 1, "id": "hk_write", "type": "function", "function": {"name": "write", "arguments": json.dumps({"path": "hooked.txt", "content": "hi\n"})}},
                ]}, "finish_reason": "tool_calls"}]}])
                return
            assert "Blocked by preToolUse hook" in result_text("hk_bash"), result_text("hk_bash")
            assert "POST_HOOK_RAN" in result_text("hk_write"), result_text("hk_write")
            self._openai_sse([
                {"choices": [{"index": 0, "delta": {"content": "hooks ok"}, "finish_reason": None}]},
                {"choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
            ])
            return

        if last_user == "test-utf8-approve":
            if not has_result("u1"):
                self._openai_sse([{"choices": [{"index": 0, "delta": {"tool_calls": [
                    {"index": 0, "id": "u1", "type": "function", "function": {"name": "write", "arguments": json.dumps({"path": "中文测试.txt", "content": "ok\n"})}},
                ]}, "finish_reason": "tool_calls"}]}])
                return
            assert "Wrote" in result_text("u1"), result_text("u1")
            self._openai_sse([
                {"choices": [{"index": 0, "delta": {"content": "utf8 approve ok"}, "finish_reason": None}]},
                {"choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
            ])
            return

        if last_user == "test-always-approve":
            if not has_result("a1"):
                self._openai_sse([{"choices": [{"index": 0, "delta": {"tool_calls": [
                    {"index": 0, "id": "a1", "type": "function", "function": {"name": "bash", "arguments": json.dumps({"command": "echo persist-one"})}},
                ]}, "finish_reason": "tool_calls"}]}])
                return
            assert "persist-one" in result_text("a1"), result_text("a1")
            self._openai_sse([
                {"choices": [{"index": 0, "delta": {"content": "always approve ok"}, "finish_reason": None}]},
                {"choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
            ])
            return

        if last_user == "test-always-reused":
            if not has_result("a2"):
                self._openai_sse([{"choices": [{"index": 0, "delta": {"tool_calls": [
                    {"index": 0, "id": "a2", "type": "function", "function": {"name": "bash", "arguments": json.dumps({"command": "echo persist-two"})}},
                ]}, "finish_reason": "tool_calls"}]}])
                return
            assert "persist-two" in result_text("a2"), result_text("a2")
            self._openai_sse([
                {"choices": [{"index": 0, "delta": {"content": "always reused ok"}, "finish_reason": None}]},
                {"choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
            ])
            return

        if last_user == "check-plan-tools":
            assert "write" not in tools and "edit" not in tools and "bash" not in tools, tools
            assert "read" in tools and "todo" in tools and "ask_user" in tools, tools
            self._openai_sse([
                {"choices": [{"index": 0, "delta": {"content": "plan tools readonly ok"}, "finish_reason": None}]},
                {"choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
            ])
            return

        if last_user == "test-todo-and-ask":
            if not has_result("td1"):
                self._openai_sse([{"choices": [{"index": 0, "delta": {"tool_calls": [
                    {"index": 0, "id": "td1", "type": "function", "function": {"name": "todo", "arguments": json.dumps({"todos": [
                        {"id": "1", "content": "Design API", "status": "completed"},
                        {"id": "2", "content": "Ship feature", "status": "in_progress"},
                    ]})}},
                ]}, "finish_reason": "tool_calls"}]}])
                return
            if not has_result("ak1"):
                self._openai_sse([{"choices": [{"index": 0, "delta": {"tool_calls": [
                    {"index": 0, "id": "ak1", "type": "function", "function": {"name": "ask_user", "arguments": json.dumps({
                        "question": "Pick deployment target?",
                        "options": ["Staging", "Production"],
                    })}},
                ]}, "finish_reason": "tool_calls"}]}])
                return
            assert "User answered: Production" in result_text("ak1"), result_text("ak1")
            self._openai_sse([
                {"choices": [{"index": 0, "delta": {"content": "todo+ask ok"}, "finish_reason": None}]},
                {"choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
            ])
            return

        if last_user == "test-subagent-phase4":
            if not has_result("sa_p1"):
                self._openai_sse([{"choices": [{"index": 0, "delta": {"tool_calls": [
                    {"index": 0, "id": "sa_p1", "type": "function", "function": {"name": "subagent", "arguments": json.dumps({
                        "name": "mem-worker", "task": "child-remember-secret", "persistSession": True,
                    })}},
                ]}, "finish_reason": "tool_calls"}]}])
                return
            if not has_result("sa_p2"):
                r1 = json.loads(result_text("sa_p1"))
                sid = r1["results"][0]["sessionId"]
                self._openai_sse([{"choices": [{"index": 0, "delta": {"tool_calls": [
                    {"index": 0, "id": "sa_p2", "type": "function", "function": {"name": "subagent", "arguments": json.dumps({
                        "name": "mem-worker", "task": "child-recall-secret", "resume": sid,
                    })}},
                ]}, "finish_reason": "tool_calls"}]}])
                return
            if not has_result("sa_bg"):
                r2 = json.loads(result_text("sa_p2"))
                assert "SECRET_42_OK" in r2["results"][0]["text"], r2
                self._openai_sse([{"choices": [{"index": 0, "delta": {"tool_calls": [
                    {"index": 0, "id": "sa_bg", "type": "function", "function": {"name": "subagent", "arguments": json.dumps({
                        "name": "bg-worker", "task": "child-skill-ping", "background": True,
                    })}},
                ]}, "finish_reason": "tool_calls"}]}])
                return
            if not has_result("sa_wait"):
                rbg = json.loads(result_text("sa_bg"))
                aid = rbg["agentId"]
                assert rbg["status"] == "running", rbg
                self._openai_sse([{"choices": [{"index": 0, "delta": {"tool_calls": [
                    {"index": 0, "id": "sa_wait", "type": "function", "function": {"name": "subagent", "arguments": json.dumps({
                        "action": "wait", "agentId": aid, "timeoutSeconds": 30,
                    })}},
                ]}, "finish_reason": "tool_calls"}]}])
                return
            rwait = json.loads(result_text("sa_wait"))
            assert rwait["status"] == "completed" and "SKILL_PING_PONG" in rwait["text"], rwait
            self._openai_sse([
                {"choices": [{"index": 0, "delta": {"content": "phase4 subagents ok"}, "finish_reason": None}]},
                {"choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
            ])
            return

        if last_user == "child-remember-secret":
            self._openai_sse([
                {"choices": [{"index": 0, "delta": {"content": "Noted secret SECRET_42_OK"}, "finish_reason": None}]},
                {"choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
            ])
            return

        if last_user == "child-recall-secret":
            # Verify prior child assistant message was restored from persisted child session!
            prior_text = " ".join(m.get("content", "") for m in msgs if isinstance(m.get("content"), str))
            assert "SECRET_42_OK" in prior_text, msgs
            self._openai_sse([
                {"choices": [{"index": 0, "delta": {"content": "Recalled SECRET_42_OK"}, "finish_reason": None}]},
                {"choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
            ])
            return

        if last_user == "child-skill-ping":
            assert "skill__demo__ping" in tools, sorted(tools)
            if not has_result("sk1"):
                self._openai_sse([{"choices": [{"index": 0, "delta": {"tool_calls": [
                    {"index": 0, "id": "sk1", "type": "function", "function": {"name": "skill__demo__ping", "arguments": json.dumps({})}},
                ]}, "finish_reason": "tool_calls"}]}])
                return
            assert "SKILL_PING_PONG" in result_text("sk1"), result_text("sk1")
            self._openai_sse([
                {"choices": [{"index": 0, "delta": {"content": "Child got SKILL_PING_PONG"}, "finish_reason": None}]},
                {"choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
            ])
            return

        raise AssertionError(f"Unexpected prompt: {last_user!r}")


def run_pty(cmd, env, interactions, timeout=25, rows=30, cols=100):
    master, slave = pty.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
    proc = subprocess.Popen(cmd, stdin=slave, stdout=slave, stderr=slave, env=env, close_fds=True)
    os.close(slave)
    buf = bytearray()
    cursor = 0

    def read_until(needle):
        nonlocal cursor
        deadline = time.monotonic() + timeout
        while True:
            idx = buf.find(needle, cursor)
            if idx != -1:
                cursor = idx + len(needle)
                return
            if time.monotonic() > deadline:
                raise AssertionError(f"Timed out waiting for {needle!r}; got:\n{buf.decode('utf-8', 'replace')}")
            r, _, _ = select.select([master], [], [], 0.1)
            if r:
                try:
                    chunk = os.read(master, 8192)
                except OSError as exc:
                    if exc.errno == errno.EIO:
                        break
                    raise
                if not chunk:
                    break
                buf.extend(chunk)
        raise AssertionError(f"EOF waiting for {needle!r}; got:\n{buf.decode('utf-8', 'replace')}")

    try:
        for send_bytes, expect_bytes in interactions:
            if send_bytes is not None:
                os.write(master, send_bytes)
            if expect_bytes is not None:
                read_until(expect_bytes)
        deadline = time.monotonic() + 10
        while proc.poll() is None and time.monotonic() < deadline:
            r, _, _ = select.select([master], [], [], 0.1)
            if r:
                try:
                    chunk = os.read(master, 8192)
                except OSError:
                    break
                if not chunk:
                    break
                buf.extend(chunk)
        rc = proc.wait(timeout=5)
        return buf.decode("utf-8", "replace"), rc
    finally:
        os.close(master)
        if proc.poll() is None:
            proc.kill()
            proc.wait(timeout=5)


def main():
    binary = Path(sys.argv[1]).resolve()
    server = ThreadingHTTPServer(("127.0.0.1", 0), MockHandler)
    server.failures = []
    port = server.server_address[1]
    base_url = f"http://127.0.0.1:{port}"
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()

    try:
        with tempfile.TemporaryDirectory(prefix="zpi-ux-p14-") as td:
            root = Path(td).resolve()
            ws = root / "ws"
            ws.mkdir()
            (ws / "demo.txt").write_text("line one\nline two\nline three\n")
            subprocess.run(["git", "init", "-q"], cwd=ws, check=True)
            subprocess.run(["git", "config", "user.email", "t@t"], cwd=ws, check=True)
            subprocess.run(["git", "config", "user.name", "t"], cwd=ws, check=True)
            subprocess.run(["git", "add", "demo.txt"], cwd=ws, check=True)
            subprocess.run(["git", "commit", "-q", "-m", "init"], cwd=ws, check=True)
            (ws / "demo.txt").write_text("line one\nline two\nline three modified\n")

            home = root / "home"
            home.mkdir()
            agent_dir = root / "agent-dir"
            agent_dir.mkdir()
            env = {
                "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
                "HOME": str(home),
                "TERM": "xterm-256color",
                "PI_CODING_AGENT_DIR": str(agent_dir),
                "ZPI_NO_ONBOARDING": "1",
            }

            # 1a. Gemini thoughtSignature round-trip
            r_gem = subprocess.run([
                str(binary), "--no-proxy", "--no-session", "--cwd", str(ws),
                "--provider", "gemini", "--model", "gemini-2.5-pro",
                "--endpoint", f"{base_url}/v1beta/models/gemini-2.5-pro:streamGenerateContent?alt=sse",
                "--api-key", "fake-gem", "--thinking", "low", "--tools", "read",
                "-p", "read demo",
            ], capture_output=True, text=True, env=env, timeout=20)
            assert r_gem.returncode == 0 and "gemini sig ok" in r_gem.stdout, (r_gem.returncode, r_gem.stdout, r_gem.stderr, server.failures)
            print("  [ok] Phase 1a: Gemini thoughtSignature capture & replay")

            # 1b. OpenAI Responses encrypted_content replay + prompt_cache_key
            r_resp = subprocess.run([
                str(binary), "--no-proxy", "--no-session", "--cwd", str(ws),
                "--provider", "openai", "--model", "gpt-5",
                "--endpoint", f"{base_url}/v1/responses",
                "--api-key", "fake-oai", "--thinking", "medium", "--tools", "read",
                "-p", "read demo",
            ], capture_output=True, text=True, env=env, timeout=20)
            assert r_resp.returncode == 0 and "responses encrypted ok" in r_resp.stdout, (r_resp.returncode, r_resp.stdout, r_resp.stderr, server.failures)
            print("  [ok] Phase 1b: OpenAI Responses encrypted_content replay + prompt_cache_key")

            # 1c. edit closest-match diagnostics
            r_ed = subprocess.run([
                str(binary), "--no-proxy", "--no-session", "--cwd", str(ws),
                "--provider", "openai", "--model", "gpt-4o",
                "--endpoint", f"{base_url}/v1/chat/completions", "--api-key", "fake-oai",
                "--tools", "edit", "-p", "test-edit-diag",
            ], capture_output=True, text=True, env=env, timeout=20)
            assert r_ed.returncode == 0 and "edit diag ok" in r_ed.stdout, (r_ed.returncode, r_ed.stdout, r_ed.stderr, server.failures)
            print("  [ok] Phase 1c: edit closest-match diagnostic hints")

            # 1d. Shell Hooks (preToolUse blocks bash, postToolUse appends feedback, stop touches sentinel)
            hook_dir = root / "hook-agent-dir"
            hook_dir.mkdir()
            stop_sentinel = ws / "stop_hook_ran.txt"
            (hook_dir / "settings.json").write_text(json.dumps({
                "hooks": {
                    "preToolUse": [{"matcher": "bash", "command": "echo no-bash-allowed >&2; exit 2"}],
                    "postToolUse": [{"matcher": "write", "command": "echo POST_HOOK_RAN"}],
                    "stop": [{"command": f"echo done > {stop_sentinel}"}],
                }
            }))
            r_hk = subprocess.run([
                str(binary), "--no-proxy", "--no-session", "--cwd", str(ws),
                "--provider", "openai", "--model", "gpt-4o",
                "--endpoint", f"{base_url}/v1/chat/completions", "--api-key", "fake-oai",
                "-p", "test-hooks",
            ], capture_output=True, text=True, env=dict(env, PI_CODING_AGENT_DIR=str(hook_dir)), timeout=20)
            assert r_hk.returncode == 0 and "hooks ok" in r_hk.stdout, (r_hk.returncode, r_hk.stdout, r_hk.stderr, server.failures)
            assert stop_sentinel.exists(), "stop hook did not execute"
            print("  [ok] Phase 1d: settings.json shell hooks (preToolUse/postToolUse/stop)")

            # 1e. Opt-in stop validator (`validate: true`) triggers one remediation turn and respects retry cap
            val_dir = root / "stop-val-agent-dir"
            val_dir.mkdir()
            notify_count = ws / "stop_notify_count.txt"
            (val_dir / "settings.json").write_text(json.dumps({
                "hooks": {
                    "maxStopRetries": 1,
                    "stop": [
                        {"validate": True, "command": f"test -f {ws}/validated.txt || (echo MISSING_CHECK_FILE; exit 1)"},
                        {"command": f"printf x >> {notify_count}"},
                    ],
                }
            }))
            r_val = subprocess.run([
                str(binary), "--no-proxy", "--no-session", "--cwd", str(ws),
                "--provider", "openai", "--model", "gpt-4o",
                "--endpoint", f"{base_url}/v1/chat/completions", "--api-key", "fake-oai",
                "-p", "test-stop-validator",
            ], capture_output=True, text=True, env=dict(env, PI_CODING_AGENT_DIR=str(val_dir)), timeout=20)
            assert r_val.returncode == 0 and "stop validator fixed" in r_val.stdout, (r_val.returncode, r_val.stdout, r_val.stderr)
            assert (ws / "validated.txt").exists(), "validator remediation did not create validated.txt"
            assert notify_count.read_text() == "x", f"notification stop hook should run exactly once, got {notify_count.read_text()!r}"

            # Always-failing validator with empty stdout stops cleanly after maxStopRetries=1
            cap_dir = root / "stop-cap-agent-dir"
            cap_dir.mkdir()
            (cap_dir / "settings.json").write_text(json.dumps({
                "hooks": {
                    "maxStopRetries": 1,
                    "stop": [{"validate": True, "command": "exit 7"}],
                }
            }))
            r_cap = subprocess.run([
                str(binary), "--no-proxy", "--no-session", "--cwd", str(ws),
                "--provider", "openai", "--model", "gpt-4o",
                "--endpoint", f"{base_url}/v1/chat/completions", "--api-key", "fake-oai",
                "-p", "test-stop-validator-cap",
            ], capture_output=True, text=True, env=dict(env, PI_CODING_AGENT_DIR=str(cap_dir)), timeout=20)
            assert r_cap.returncode == 0 and "stop validator fixed" in r_cap.stdout, (r_cap.returncode, r_cap.stdout, r_cap.stderr)
            print("  [ok] Phase 1e: opt-in stop validator remediation & retry cap")

            # 2. Security Approval: Chinese UTF-8 target + [a] always rule persistence (0600)
            sec_dir = root / "sec-agent-dir"
            sec_dir.mkdir()
            sec_audit = root / "sec-audit.jsonl"
            sec_env = dict(env, PI_CODING_AGENT_DIR=str(sec_dir))
            sec_out, sec_rc = run_pty([
                str(binary), "--no-proxy", "--no-session", "--cwd", str(ws),
                "--tui-mode", "regular", "--security", "secure", "--audit-log", str(sec_audit),
                "--provider", "openai", "--model", "gpt-4o",
                "--endpoint", f"{base_url}/v1/chat/completions", "--api-key", "fake-oai",
            ], env=sec_env, interactions=[
                (None, b"\x1b[?2004h"),
                (b"test-utf8-approve\n", b"Allow once? [y/N]"),
                (b"y", b"utf8 approve ok"),
                (b"test-always-approve\n", b"Allow once? [y/N]"),
                (b"a", b"always approve ok"),
                (b"/exit\n", None),
            ])
            assert sec_rc == 0 and (ws / "中文测试.txt").exists(), (sec_rc, sec_out)
            rules_file = sec_dir / "approval-rules.json"
            assert rules_file.exists() and (rules_file.stat().st_mode & 0o777) == 0o600, rules_file
            # Re-run headless with the persisted approval rule — should succeed without prompting!
            r_reused = subprocess.run([
                str(binary), "--no-proxy", "--no-session", "--cwd", str(ws),
                "--security", "secure", "--audit-log", str(sec_audit),
                "--provider", "openai", "--model", "gpt-4o",
                "--endpoint", f"{base_url}/v1/chat/completions", "--api-key", "fake-oai",
                "-p", "test-always-reused",
            ], capture_output=True, text=True, env=sec_env, timeout=20)
            assert r_reused.returncode == 0 and "always reused ok" in r_reused.stdout, (r_reused.returncode, r_reused.stdout, r_reused.stderr, server.failures)
            print("  [ok] Phase 2: UTF-8/Chinese approval prompt + [a] persistent rule (0600) auto-reuse")

            # 3. Long-session replay before compaction + /history + /export + /diff + /plan + todo + ask_user
            sess = root / "compacted.jsonl"
            records = [
                {"type": "session", "version": 1, "format": "zpi", "cwd": str(ws)},
                {"type": "message", "id": "1", "parent_id": None, "version": 1, "message": {"role": "system", "content": [{"text": "sys"}]}},
                {"type": "message", "id": "2", "parent_id": "1", "version": 1, "message": {"role": "user", "content": [{"text": "EARLIER_PRE_COMPACT_PROMPT"}]}},
                {"type": "message", "id": "3", "parent_id": "2", "version": 1, "message": {"role": "assistant", "content": [{"text": "EARLIER_PRE_COMPACT_REPLY"}]}},
                {"type": "compaction", "version": 1, "id": "4", "parent_id": "3", "summary": "Summarized earlier work", "first_kept_id": None, "tokens_before": 50000},
                {"type": "message", "id": "5", "parent_id": "4", "version": 1, "message": {"role": "user", "content": [{"text": "RECENT_POST_COMPACT_PROMPT"}]}},
                {"type": "message", "id": "6", "parent_id": "5", "version": 1, "message": {"role": "assistant", "content": [{"text": "RECENT_POST_COMPACT_REPLY"}]}},
            ]
            sess.write_text("".join(json.dumps(r) + "\n" for r in records))
            p3_out, p3_rc = run_pty([
                str(binary), "--no-proxy", "--cwd", str(ws), "--session", str(sess),
                "--tui-mode", "regular",
                "--provider", "openai", "--model", "gpt-4o",
                "--endpoint", f"{base_url}/v1/chat/completions", "--api-key", "fake-oai",
            ], env=env, interactions=[
                (None, b"EARLIER_PRE_COMPACT_PROMPT"),
                (None, b"RECENT_POST_COMPACT_REPLY"),
                (b"/history\n", b"Full Session History (2 user turns, 1 compaction(s)"),
                (b"/export exported.md\n", b"[export: saved full active branch"),
                (b"/diff --stat\n", b"demo.txt"),
                (b"/plan on\n", b"[plan: enabled"),
                (b"check-plan-tools\n", b"plan tools readonly ok"),
                (b"/plan off\n", b"[plan: disabled"),
                (b"test-todo-and-ask\n", b"Pick deployment target?"),
                (b"2", b"todo+ask ok"),
                (b"/todo\n", b"Tasks (1/2 completed)"),
                (b"/exit\n", None),
            ])
            assert p3_rc == 0, (p3_rc, p3_out)
            exported_md = (ws / "exported.md").read_text()
            assert "EARLIER_PRE_COMPACT_PROMPT" in exported_md and "RECENT_POST_COMPACT_REPLY" in exported_md, exported_md
            print("  [ok] Phase 3: pre-compaction replay, /history, /export, /diff, /plan, todo+/todo, interactive ask_user")

            # 4. Subagent Phase 4: persistent/resumable child session + background async + Skill tool inheritance
            skill_dir = root / "skills" / "demo"
            skill_dir.mkdir(parents=True)
            (skill_dir / "SKILL.md").write_text("---\nname: demo\ndescription: demo skill\n---\nDemo skill.\n")
            (skill_dir / "tools.json").write_text(json.dumps({
                "tools": [{
                    "name": "ping",
                    "description": "Echo SKILL_PING_PONG",
                    "parameters": {"type": "object", "properties": {}},
                    "argv": ["/bin/echo", "SKILL_PING_PONG"],
                }]
            }))
            r_p4 = subprocess.run([
                str(binary), "--no-proxy", "--cwd", str(ws), "--session", str(root / "p4-sess.jsonl"),
                "--provider", "openai", "--model", "gpt-4o",
                "--endpoint", f"{base_url}/v1/chat/completions", "--api-key", "fake-oai",
                "--tools", "+subagent", "--skills", str(skill_dir),
                "-p", "test-subagent-phase4",
            ], capture_output=True, text=True, env=env, timeout=30)
            assert r_p4.returncode == 0 and "phase4 subagents ok" in r_p4.stdout, (r_p4.returncode, r_p4.stdout, r_p4.stderr, server.failures)
            print("  [ok] Phase 4: resumable subagent session, background async wait, and Skill tool inheritance")

            assert not server.failures, server.failures
            print("All UX, Protocol, Security Approval, and Subagent Phase 1-4 checks passed!")
    finally:
        server.shutdown()
        server.server_close()


if __name__ == "__main__":
    main()
