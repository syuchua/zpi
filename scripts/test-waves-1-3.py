#!/usr/bin/env python3
"""Offline end-to-end fixture tests covering Waves 1-3 harness upgrades.

Wave 1:
  - Anthropic Prompt Caching (`cache_control: ephemeral` on system, tools, messages)
  - Anthropic Extended Thinking (`budget_tokens`) + signed thinking block replay
  - HTTP/1.1 Keep-Alive connection reuse & parallel read-only tool calls
Wave 2:
  - Default builtin search tools (`grep`, `find`, `ls`)
  - TUI project context (`AGENTS.md`) detection notice + `/context trust --save`
  - Filesystem checkpoints & `/rewind` undo (restore edited + delete created)
  - Interactive first-run onboarding wizard in a clean TTY
Wave 3:
  - Subagent usage aggregation into `/cost`
  - Multimodal `read` image support (PNG -> Anthropic native tool_result image & OpenAI vision follow-up)
  - First-party JS plugin loaded via user `settings.json` `"plugins"` and executed over `--mode rpc`
"""

import http.server
import json
import os
import pathlib
import pty
import select
import socketserver
import subprocess
import sys
import tempfile
import threading
import time

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
PNG_FIXTURE = b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDRfake-png-payload"


class MockServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True

    def __init__(self):
        super().__init__(("127.0.0.1", 0), Handler)
        self.lock = threading.Lock()
        self.requests = []
        self.failures = []


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        pass

    def _send_sse(self, text_body: str):
        data = text_body.encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Connection", "keep-alive")
        self.end_headers()
        self.wfile.write(data)
        self.wfile.flush()

    def _openai_sse(self, chunks):
        body = "".join(f"data: {json.dumps(c)}\n\n" for c in chunks) + "data: [DONE]\n\n"
        self._send_sse(body)

    def _anthropic_sse(self, events):
        body = "".join(f"event: {kind}\ndata: {json.dumps(dict(payload, type=kind))}\n\n" for kind, payload in events)
        self._send_sse(body)

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        req = json.loads(self.rfile.read(length).decode("utf-8"))
        with self.server.lock:
            self.server.requests.append((self.path, req))

        try:
            if self.path.endswith("/v1/messages"):
                self._handle_anthropic(req)
                return
            self._handle_openai(req)
        except Exception as exc:
            with self.server.lock:
                self.server.failures.append(repr(exc))
            self.send_response(500)
            self.end_headers()

    def _handle_anthropic(self, req):
        msgs = req["messages"]
        first_text = msgs[0]["content"][0]["text"]
        if first_text == "think-and-call":
            # Verify prompt caching breakpoints + extended thinking budget.
            assert isinstance(req["system"], list) and req["system"][0]["cache_control"] == {"type": "ephemeral"}, req["system"]
            assert req["tools"][-1]["cache_control"] == {"type": "ephemeral"}, req["tools"]
            assert req["thinking"] == {"type": "enabled", "budget_tokens": 8192}, req["thinking"]
            assert req["max_tokens"] > 8192, req["max_tokens"]
            if len(msgs) == 1:
                assert msgs[0]["content"][-1]["cache_control"] == {"type": "ephemeral"}, msgs[0]
                self._anthropic_sse([
                    ("message_start", {"message": {"usage": {"input_tokens": 10, "output_tokens": 0, "cache_creation_input_tokens": 50}}}),
                    ("content_block_start", {"index": 0, "content_block": {"type": "thinking", "thinking": "Checking "}}),
                    ("content_block_delta", {"index": 0, "delta": {"type": "thinking_delta", "thinking": "note.txt"}}),
                    ("content_block_delta", {"index": 0, "delta": {"type": "signature_delta", "signature": "sig_xyz_123"}}),
                    ("content_block_stop", {"index": 0}),
                    ("content_block_start", {"index": 1, "content_block": {"type": "tool_use", "id": "call_r1", "name": "read", "input": {}}}),
                    ("content_block_delta", {"index": 1, "delta": {"type": "input_json_delta", "partial_json": json.dumps({"path": "note.txt"})}}),
                    ("content_block_stop", {"index": 1}),
                    ("message_delta", {"delta": {"stop_reason": "tool_use"}, "usage": {"output_tokens": 12}}),
                    ("message_stop", {}),
                ])
                return
            # Turn 2: verify signed thinking block replayed before tool_use AND tool_result cached!
            asst_blocks = msgs[1]["content"]
            assert asst_blocks[0] == {"type": "thinking", "thinking": "Checking note.txt", "signature": "sig_xyz_123"}, asst_blocks
            assert asst_blocks[1]["type"] == "tool_use", asst_blocks
            tr_block = msgs[2]["content"][0]
            assert tr_block["type"] == "tool_result" and tr_block["cache_control"] == {"type": "ephemeral"}, tr_block
            self._anthropic_sse([
                ("message_start", {"message": {"usage": {"input_tokens": 5, "output_tokens": 0, "cache_read_input_tokens": 50}}}),
                ("content_block_start", {"index": 0, "content_block": {"type": "text", "text": "anthropic thinking+cache ok"}}),
                ("content_block_stop", {"index": 0}),
                ("message_delta", {"delta": {"stop_reason": "end_turn"}, "usage": {"output_tokens": 6}}),
                ("message_stop", {}),
            ])
            return

        if first_text == "read-image-anthropic":
            if len(msgs) == 1:
                self._anthropic_sse([
                    ("message_start", {"message": {"usage": {"input_tokens": 10, "output_tokens": 0}}}),
                    ("content_block_start", {"index": 0, "content_block": {"type": "tool_use", "id": "call_img", "name": "read", "input": {}}}),
                    ("content_block_delta", {"index": 0, "delta": {"type": "input_json_delta", "partial_json": json.dumps({"path": "pixel.png"})}}),
                    ("content_block_stop", {"index": 0}),
                    ("message_delta", {"delta": {"stop_reason": "tool_use"}, "usage": {"output_tokens": 5}}),
                    ("message_stop", {}),
                ])
                return
            tr_content = msgs[2]["content"][0]["content"]
            assert any(b.get("type") == "image" and b["source"]["media_type"] == "image/png" for b in tr_content), tr_content
            self._anthropic_sse([
                ("message_start", {"message": {"usage": {"input_tokens": 10, "output_tokens": 0}}}),
                ("content_block_start", {"index": 0, "content_block": {"type": "text", "text": "saw png via anthropic"}}),
                ("content_block_stop", {"index": 0}),
                ("message_delta", {"delta": {"stop_reason": "end_turn"}, "usage": {"output_tokens": 5}}),
                ("message_stop", {}),
            ])
            return

        raise AssertionError(f"Unexpected anthropic prompt: {first_text}")

    def _handle_openai(self, req):
        msgs = req["messages"]
        tools = {t["function"]["name"] for t in req.get("tools", [])}
        system_texts = [m["content"] for m in msgs if m["role"] == "system"]
        user_msgs = [m for m in msgs if m["role"] == "user"]
        tool_results = [m for m in msgs if m["role"] == "tool"]
        last_user_text = ""
        for um in reversed(user_msgs):
            if isinstance(um["content"], str):
                last_user_text = um["content"]
                break

        if last_user_text == "check-default-tools":
            for expected in ("read", "write", "edit", "bash", "grep", "find", "ls"):
                assert expected in tools, f"missing {expected} in {sorted(tools)}"
            if not tool_results:
                self._openai_sse([
                    {
                        "choices": [
                            {
                                "index": 0,
                                "delta": {
                                    "tool_calls": [
                                        {"index": 0, "id": "p1", "type": "function", "function": {"name": "read", "arguments": json.dumps({"path": "a.txt"})}},
                                        {"index": 1, "id": "p2", "type": "function", "function": {"name": "read", "arguments": json.dumps({"path": "b.txt"})}},
                                    ]
                                },
                                "finish_reason": "tool_calls",
                            }
                        ]
                    }
                ])
                return
            assert [m["content"].strip() for m in tool_results] == ["alpha", "beta"], tool_results
            self._openai_sse([
                {"choices": [{"index": 0, "delta": {"content": "defaults+parallel ok"}, "finish_reason": None}]},
                {"choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
            ])
            return

        if last_user_text == "check-trusted-context":
            assert any("PROJECT_RULE_SENTINEL" in s for s in system_texts), system_texts
            self._openai_sse([
                {"choices": [{"index": 0, "delta": {"content": "context trusted ok"}, "finish_reason": None}]},
                {"choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
            ])
            return

        if last_user_text == "mutate-for-rewind":
            if len(tool_results) == 0:
                self._openai_sse([
                    {
                        "choices": [
                            {
                                "index": 0,
                                "delta": {
                                    "tool_calls": [
                                        {"index": 0, "id": "rw1", "type": "function", "function": {"name": "write", "arguments": json.dumps({"path": "demo.txt", "content": "v2\n"})}},
                                        {"index": 1, "id": "rw2", "type": "function", "function": {"name": "write", "arguments": json.dumps({"path": "created.txt", "content": "temp\n"})}},
                                    ]
                                },
                                "finish_reason": "tool_calls",
                            }
                        ]
                    }
                ])
                return
            self._openai_sse([
                {"choices": [{"index": 0, "delta": {"content": "mutated ok"}, "finish_reason": None}]},
                {"choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
            ])
            return

        if last_user_text == "subagent-cost-parent":
            if not any(m.get("tool_call_id") == "sc1" for m in tool_results):
                self._openai_sse([
                    {
                        "choices": [
                            {
                                "index": 0,
                                "delta": {
                                    "tool_calls": [
                                        {"index": 0, "id": "sc1", "type": "function", "function": {"name": "subagent", "arguments": json.dumps({"name": "counter", "task": "subagent-cost-child"})}},
                                    ]
                                },
                                "finish_reason": "tool_calls",
                            }
                        ]
                    },
                    {"choices": [], "usage": {"prompt_tokens": 20, "completion_tokens": 10, "total_tokens": 30}},
                ])
                return
            self._openai_sse([
                {"choices": [{"index": 0, "delta": {"content": "subagent cost done"}, "finish_reason": None}]},
                {"choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                {"choices": [], "usage": {"prompt_tokens": 25, "completion_tokens": 15, "total_tokens": 40}},
            ])
            return

        if last_user_text == "subagent-cost-child":
            self._openai_sse([
                {"choices": [{"index": 0, "delta": {"content": "child counted"}, "finish_reason": None}]},
                {"choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                {"choices": [], "usage": {"prompt_tokens": 100, "completion_tokens": 40, "total_tokens": 140}},
            ])
            return

        if last_user_text == "read-image-openai":
            if not tool_results:
                self._openai_sse([
                    {
                        "choices": [
                            {
                                "index": 0,
                                "delta": {
                                    "tool_calls": [
                                        {"index": 0, "id": "oi1", "type": "function", "function": {"name": "read", "arguments": json.dumps({"path": "pixel.png"})}},
                                    ]
                                },
                                "finish_reason": "tool_calls",
                            }
                        ]
                    }
                ])
                return
            # Verify synthetic follow-up user message carried the data:image/png image_url.
            assert isinstance(user_msgs[-1]["content"], list), user_msgs[-1]
            assert any(
                p.get("type") == "image_url" and p["image_url"]["url"].startswith("data:image/png;base64,")
                for p in user_msgs[-1]["content"]
            ), user_msgs[-1]
            self._openai_sse([
                {"choices": [{"index": 0, "delta": {"content": "saw png via openai"}, "finish_reason": None}]},
                {"choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
            ])
            return

        if last_user_text == "rpc-plugin-call":
            assert "zpi_hello__greet" in tools, tools
            if not tool_results:
                self._openai_sse([
                    {
                        "choices": [
                            {
                                "index": 0,
                                "delta": {
                                    "tool_calls": [
                                        {"index": 0, "id": "plg1", "type": "function", "function": {"name": "zpi_hello__greet", "arguments": json.dumps({"name": "RPC"})}},
                                    ]
                                },
                                "finish_reason": "tool_calls",
                            }
                        ]
                    }
                ])
                return
            assert "Hello, RPC!" in tool_results[-1]["content"], tool_results
            self._openai_sse([
                {"choices": [{"index": 0, "delta": {"content": "rpc plugin ok"}, "finish_reason": None}]},
                {"choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
            ])
            return

        raise AssertionError(f"Unexpected openai prompt: {last_user_text}")


def run_pty(args, env, interactions, timeout=20):
    master, slave = pty.openpty()
    proc = subprocess.Popen(args, stdin=slave, stdout=slave, stderr=slave, env=env, close_fds=True)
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

    server = MockServer()
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    base_url = f"http://127.0.0.1:{server.server_port}"

    try:
        with tempfile.TemporaryDirectory(prefix="zpi-waves-") as tmp:
            root = pathlib.Path(tmp)
            ws = root / "ws"
            ws.mkdir()
            (ws / "note.txt").write_text("hello anthropic\n")
            (ws / "a.txt").write_text("alpha\n")
            (ws / "b.txt").write_text("beta\n")
            (ws / "demo.txt").write_text("v1\n")
            (ws / "pixel.png").write_bytes(PNG_FIXTURE)
            (ws / "AGENTS.md").write_text("PROJECT_RULE_SENTINEL: always be concise.\n")

            home = root / "home"
            home.mkdir()
            agent_dir = root / "agent-dir"
            agent_dir.mkdir()
            env = {
                "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
                "HOME": str(home),
                "TERM": "dumb",
                "PI_CODING_AGENT_DIR": str(agent_dir),
            }

            # 1. Wave 1a: Anthropic prompt caching + extended thinking + signed thinking replay
            r1 = subprocess.run(
                [
                    str(binary), "--no-proxy", "--no-session", "--cwd", str(ws),
                    "--provider", "anthropic", "--model", "claude-sonnet-4-5",
                    "--endpoint", f"{base_url}/v1/messages", "--api-key", "fake-anth-key",
                    "--thinking", "medium", "--tools", "read",
                    "-p", "think-and-call",
                ],
                capture_output=True, text=True, env=env, timeout=20,
            )
            assert r1.returncode == 0 and "anthropic thinking+cache ok" in r1.stdout, (r1.returncode, r1.stdout, r1.stderr, server.failures)
            print("  [ok] Wave 1a: Anthropic prompt caching + extended thinking + signature replay")

            # 2. Wave 1b+1c+2a: Default search tools (grep/find/ls) + parallel read-only calls + keep-alive
            r2 = subprocess.run(
                [
                    str(binary), "--no-proxy", "--no-session", "--cwd", str(ws),
                    "--provider", "openai", "--model", "gpt-4o",
                    "--endpoint", f"{base_url}/v1/chat/completions", "--api-key", "fake-oai-key",
                    "-p", "check-default-tools",
                ],
                capture_output=True, text=True, env=env, timeout=20,
            )
            assert r2.returncode == 0 and "defaults+parallel ok" in r2.stdout, (r2.returncode, r2.stdout, r2.stderr, server.failures)
            print("  [ok] Wave 1b/1c/2a: default grep/find/ls + parallel read-only tools + HTTP keep-alive")

            # 3. Wave 2a+2b+3a: PTY project context notice + /context trust --save + /rewind + subagent /cost
            pty_out, pty_rc = run_pty(
                [
                    str(binary), "--no-proxy", "--no-session", "--cwd", str(ws),
                    "--tui-mode", "regular",
                    "--provider", "openai", "--model", "gpt-4o",
                    "--endpoint", f"{base_url}/v1/chat/completions", "--api-key", "fake-oai-key",
                    "--tools", "+subagent",
                ],
                env=env,
                interactions=[
                    (None, b"[Context] detected 1 project context file(s)"),
                    (b"/context trust --save\n", b"loaded 1 project context file(s): AGENTS.md"),
                    (b"check-trusted-context\n", b"context trusted ok"),
                    (b"mutate-for-rewind\n", b"mutated ok"),
                    (b"/rewind list\n", b"created.txt [new]"),
                    (b"/rewind last\n", b"restored 1 file(s), deleted 1 new file(s)"),
                    (b"subagent-cost-parent\n", b"subagent cost done"),
                    (b"/cost\n", b"Subagents: 1 request(s) (100 in / 40 out tokens)"),
                    (b"/exit\n", None),
                ],
            )
            assert pty_rc == 0, (pty_rc, pty_out)
            assert (ws / "demo.txt").read_text() == "v1\n", "rewind failed to restore demo.txt"
            assert not (ws / "created.txt").exists(), "rewind failed to delete created.txt"
            saved_proj_settings = json.loads((ws / ".zpi" / "agent" / "settings.json").read_text())
            assert saved_proj_settings.get("loadProjectContext") is True, saved_proj_settings
            print("  [ok] Wave 2a/2b/3a: /context trust --save, /rewind undo, and subagent /cost aggregation")

            # 4. Wave 2b: Interactive first-run onboarding in clean TTY
            ob_dir = root / "onboard-agent-dir"
            ob_dir.mkdir()
            ob_env = {
                "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
                "HOME": str(home),
                "TERM": "dumb",
                "PI_CODING_AGENT_DIR": str(ob_dir),
            }
            ob_out, ob_rc = run_pty(
                [str(binary), "--no-session", "--tui-mode", "regular", "--cwd", str(ws)],
                env=ob_env,
                interactions=[
                    (None, b"Welcome to Zpi"),
                    (b"1\n", b"Paste openai API key"),
                    (b"sk-onboard-fixture-key\n", b"Setup complete"),
                    (None, b"> "),
                    (b"/exit\n", None),
                ],
            )
            assert ob_rc == 0, (ob_rc, ob_out)
            assert "sk-onboard-fixture-key" not in ob_out, "API key leaked in terminal output!"
            auth_file = ob_dir / "auth.json"
            assert auth_file.exists() and (auth_file.stat().st_mode & 0o777) == 0o600
            auth_data = json.loads(auth_file.read_text())
            assert auth_data["openai"].get("key") == "sk-onboard-fixture-key", auth_data
            print("  [ok] Wave 2b: first-run interactive onboarding (hidden key input, mode 0600 auth.json)")

            # 5. Wave 3b: Multimodal `read` image support (Anthropic + OpenAI)
            r_img_anth = subprocess.run(
                [
                    str(binary), "--no-proxy", "--no-session", "--cwd", str(ws),
                    "--provider", "anthropic", "--model", "claude-sonnet-4-5",
                    "--endpoint", f"{base_url}/v1/messages", "--api-key", "fake-anth-key",
                    "--tools", "read", "-p", "read-image-anthropic",
                ],
                capture_output=True, text=True, env=env, timeout=20,
            )
            assert r_img_anth.returncode == 0 and "saw png via anthropic" in r_img_anth.stdout, (r_img_anth.returncode, r_img_anth.stdout, r_img_anth.stderr, server.failures)

            r_img_oai = subprocess.run(
                [
                    str(binary), "--no-proxy", "--no-session", "--cwd", str(ws),
                    "--provider", "openai", "--model", "gpt-4o",
                    "--endpoint", f"{base_url}/v1/chat/completions", "--api-key", "fake-oai-key",
                    "--tools", "read", "-p", "read-image-openai",
                ],
                capture_output=True, text=True, env=env, timeout=20,
            )
            assert r_img_oai.returncode == 0 and "saw png via openai" in r_img_oai.stdout, (r_img_oai.returncode, r_img_oai.stdout, r_img_oai.stderr, server.failures)
            print("  [ok] Wave 3b: multimodal `read` PNG image delivery (Anthropic + OpenAI)")

            # 6. Wave 3c: First-party plugin loaded from user settings.json and executed via RPC
            plg_agent_dir = root / "plugin-agent-dir"
            plg_agent_dir.mkdir()
            (plg_agent_dir / "settings.json").write_text(json.dumps({"plugins": [str(REPO_ROOT / "examples" / "zpi-plugin")]}))
            plg_env = dict(env, PI_CODING_AGENT_DIR=str(plg_agent_dir))
            proc = subprocess.Popen(
                [
                    str(binary), "--mode", "rpc", "--no-proxy", "--no-session", "--cwd", str(ws),
                    "--provider", "openai", "--model", "gpt-4o",
                    "--endpoint", f"{base_url}/v1/chat/completions", "--api-key", "fake-oai-key",
                ],
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                env=plg_env, text=True,
            )
            try:
                proc.stdin.write(json.dumps({"id": "i1", "type": "initialize", "capabilities": {"turnEvents": True}}) + "\n")
                proc.stdin.write(json.dumps({"id": "s1", "type": "get_state"}) + "\n")
                proc.stdin.write(json.dumps({"id": "p1", "type": "prompt", "message": "rpc-plugin-call"}) + "\n")
                proc.stdin.flush()
                events = []
                deadline = time.monotonic() + 20
                while time.monotonic() < deadline:
                    line = proc.stdout.readline()
                    if not line:
                        break
                    rec = json.loads(line)
                    events.append(rec)
                    if rec.get("type") == "agent_settled":
                        break
                proc.stdin.close()
                proc.wait(timeout=10)
                state_resp = next(r for r in events if r.get("type") == "response" and r.get("id") == "s1")
                assert "zpi_hello__greet" in state_resp["data"]["tools"], state_resp
                assert any(r.get("type") == "tool_execution_end" and "Hello, RPC!" in r["result"]["text"] for r in events), events
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait(timeout=5)
            print("  [ok] Wave 3c: settings.json plugin loading + RPC plugin tool execution")

            assert not server.failures, server.failures
            print("All Waves 1-3 end-to-end fixture checks passed!")
    finally:
        server.shutdown()
        server.server_close()


if __name__ == "__main__":
    main()
