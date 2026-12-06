#!/usr/bin/env python3
"""End-to-end verification for the 4 optimization directions:
1. zpi plugin init / add / list / remove CLI + auto-load from settings.json
2. First-party cross-session memory plugin (examples/zpi-memory-plugin) + turn_end hook
3. Mid-stream SSE disconnect continuation recovery without token duplication
4. @git:diff and @git:staged context reference expansion
5. RPC v1.1+ commands (set_plan_mode, get_todos, rewind, export_session, list_subagents) via @zpi/rpc-sdk
6. ACP slash commands (/plan, /todo, /diff, /history, /rewind)
"""
import http.server
import json
import os
import shutil
import socketserver
import stat
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


class ScriptedServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True

    def __init__(self, handler_fn):
        self.handler_fn = handler_fn
        self.requests = []
        self.lock = threading.Lock()
        super().__init__(("127.0.0.1", 0), _Handler)


class _Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        pass

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        raw = self.rfile.read(length) if length else b"{}"
        body = json.loads(raw.decode("utf-8"))
        with self.server.lock:
            self.server.requests.append(body)
            idx = len(self.server.requests)
        self.server.handler_fn(self, body, idx)


def send_sse_events(handler, events):
    chunks = []
    for ev in events:
        chunks.append(f"data: {json.dumps(ev)}\n\n".encode("utf-8"))
    chunks.append(b"data: [DONE]\n\n")
    payload = b"".join(chunks)
    handler.send_response(200)
    handler.send_header("Content-Type", "text/event-stream")
    handler.send_header("Content-Length", str(len(payload)))
    handler.send_header("Connection", "close")
    handler.end_headers()
    handler.wfile.write(payload)
    handler.wfile.flush()


def send_text_reply(handler, text):
    send_sse_events(
        handler,
        [
            {"choices": [{"index": 0, "delta": {"content": text}, "finish_reason": None}]},
            {"choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
        ],
    )


def send_tool_call(handler, call_id, name, arguments):
    send_sse_events(
        handler,
        [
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
        ],
    )


def base_env(agent_dir: Path, home_dir: Path):
    env = os.environ.copy()
    env["HOME"] = str(home_dir)
    env["PI_CODING_AGENT_DIR"] = str(agent_dir)
    env["ZPI_NO_ONBOARDING"] = "1"
    env.pop("OPENAI_API_KEY", None)
    env.pop("ANTHROPIC_API_KEY", None)
    env.pop("GEMINI_API_KEY", None)
    return env


def run_zpi(zpi_bin, args, cwd, env, timeout=30):
    return subprocess.run(
        [str(zpi_bin)] + args,
        cwd=str(cwd),
        env=env,
        capture_output=True,
        text=True,
        timeout=timeout,
    )


def test_plugin_cli(zpi_bin: Path, tmp: Path):
    agent_dir = tmp / "agent_cli"
    home_dir = tmp / "home_cli"
    ws = tmp / "ws_cli"
    for d in (agent_dir, home_dir, ws):
        d.mkdir(parents=True, exist_ok=True)
    env = base_env(agent_dir, home_dir)

    plug_dir = tmp / "custom-plug"
    r = run_zpi(zpi_bin, ["plugin", "init", str(plug_dir), "--id", "custom-plug"], ws, env)
    assert r.returncode == 0, f"plugin init failed: {r.stderr}"
    assert "Initialized Zpi plugin 'custom-plug'" in r.stdout, r.stdout

    r = run_zpi(zpi_bin, ["plugin", "add", str(plug_dir)], ws, env)
    assert r.returncode == 0, f"plugin add failed: {r.stderr}"
    assert "Added plugin 'custom-plug'" in r.stdout, r.stdout

    r = run_zpi(zpi_bin, ["plugin", "list"], ws, env)
    assert r.returncode == 0, f"plugin list failed: {r.stderr}"
    assert "custom-plug" in r.stdout, r.stdout

    # Run zpi -p without --plugin; it should auto-load from settings.json and expose zpi_custom-plug__ping
    def handler(h, body, idx):
        if idx == 1:
            tool_names = [t["function"]["name"] for t in body.get("tools", [])]
            assert "zpi_custom-plug__ping" in tool_names, tool_names
            send_tool_call(h, "call_ping", "zpi_custom-plug__ping", {"message": "hello-cli"})
        else:
            tool_msgs = [m for m in body["messages"] if m.get("role") == "tool"]
            assert any("hello-cli (from custom-plug)" in str(m.get("content", "")) for m in tool_msgs), tool_msgs
            send_text_reply(h, "plugin-cli-ok")

    server = ScriptedServer(handler)
    th = threading.Thread(target=server.serve_forever, daemon=True)
    th.start()
    try:
        ep = f"http://127.0.0.1:{server.server_port}/v1/chat/completions"
        r = run_zpi(
            zpi_bin,
            ["-p", "--no-session", "--provider", "openai", "--model", "gpt-test", "--endpoint", ep, "--api-key", "test", "ping"],
            ws,
            env,
        )
        assert r.returncode == 0, f"zpi -p with auto-loaded plugin failed: {r.stderr}\n{r.stdout}"
        assert "plugin-cli-ok" in r.stdout, r.stdout
    finally:
        server.shutdown()

    r = run_zpi(zpi_bin, ["plugin", "remove", "custom-plug"], ws, env)
    assert r.returncode == 0, f"plugin remove failed: {r.stderr}"
    r = run_zpi(zpi_bin, ["plugin", "list"], ws, env)
    assert r.returncode == 0 and "No plugins configured" in r.stdout, r.stdout
    print("[PASS] test_plugin_cli")


def test_memory_plugin_and_hooks(zpi_bin: Path, tmp: Path):
    agent_dir = tmp / "agent_mem"
    home_dir = tmp / "home_mem"
    ws = tmp / "ws_mem"
    for d in (agent_dir, home_dir, ws):
        d.mkdir(parents=True, exist_ok=True)
    env = base_env(agent_dir, home_dir)
    mem_plugin = ROOT / "examples" / "zpi-memory-plugin"

    # Session 1: remember + verify turn_end hook increments stats.turns
    def handler_s1(h, body, idx):
        if idx == 1:
            tool_names = [t["function"]["name"] for t in body.get("tools", [])]
            assert "zpi_memory__remember" in tool_names, tool_names
            assert "zpi_memory__recall" in tool_names, tool_names
            assert "zpi_memory__forget" in tool_names, tool_names
            send_tool_call(
                h,
                "call_rem",
                "zpi_memory__remember",
                {"key": "build-cmd", "value": "zig build install test", "tags": ["zig", "ci"]},
            )
        else:
            tool_msgs = [m for m in body["messages"] if m.get("role") == "tool"]
            assert any("Remembered" in str(m.get("content", "")) for m in tool_msgs), tool_msgs
            send_text_reply(h, "saved-memory")

    server1 = ScriptedServer(handler_s1)
    threading.Thread(target=server1.serve_forever, daemon=True).start()
    try:
        ep = f"http://127.0.0.1:{server1.server_port}/v1/chat/completions"
        r = run_zpi(
            zpi_bin,
            [
                "-p",
                "--no-session",
                "--plugin",
                str(mem_plugin),
                "--provider",
                "openai",
                "--model",
                "gpt-test",
                "--endpoint",
                ep,
                "--api-key",
                "test",
                "remember build cmd",
            ],
            ws,
            env,
        )
        assert r.returncode == 0, f"session 1 failed: {r.stderr}\n{r.stdout}"
        assert "saved-memory" in r.stdout, r.stdout
    finally:
        server1.shutdown()

    mem_file = ws / ".zpi" / "memory.json"
    assert mem_file.exists(), "memory.json not created"
    mode = stat.S_IMODE(mem_file.stat().st_mode)
    assert mode == 0o600, f"expected 0600, got {oct(mode)}"
    data = json.loads(mem_file.read_text("utf-8"))
    assert data["entries"]["build-cmd"]["value"] == "zig build install test", data
    assert data["stats"]["turns"] >= 1, f"expected turn_end hook to increment turns: {data}"

    # Session 2: brand new zpi process recalls the saved memory, then forgets it
    def handler_s2(h, body, idx):
        if idx == 1:
            send_tool_call(h, "call_rec", "zpi_memory__recall", {"query": "zig"})
        elif idx == 2:
            tool_msgs = [m for m in body["messages"] if m.get("role") == "tool"]
            assert any("zig build install test" in str(m.get("content", "")) for m in tool_msgs), tool_msgs
            send_tool_call(h, "call_fgt", "zpi_memory__forget", {"key": "build-cmd"})
        else:
            tool_msgs = [m for m in body["messages"] if m.get("role") == "tool"]
            assert any("Forgot" in str(m.get("content", "")) for m in tool_msgs), tool_msgs
            send_text_reply(h, "recalled-and-forgot")

    server2 = ScriptedServer(handler_s2)
    threading.Thread(target=server2.serve_forever, daemon=True).start()
    try:
        ep = f"http://127.0.0.1:{server2.server_port}/v1/chat/completions"
        r = run_zpi(
            zpi_bin,
            [
                "-p",
                "--no-session",
                "--plugin",
                str(mem_plugin),
                "--provider",
                "openai",
                "--model",
                "gpt-test",
                "--endpoint",
                ep,
                "--api-key",
                "test",
                "recall and forget",
            ],
            ws,
            env,
        )
        assert r.returncode == 0, f"session 2 failed: {r.stderr}\n{r.stdout}"
        assert "recalled-and-forgot" in r.stdout, r.stdout
    finally:
        server2.shutdown()

    data2 = json.loads(mem_file.read_text("utf-8"))
    assert "build-cmd" not in data2["entries"], data2
    assert data2["stats"]["turns"] >= 2, data2
    print("[PASS] test_memory_plugin_and_hooks")


def test_midstream_disconnect_recovery(zpi_bin: Path, tmp: Path):
    agent_dir = tmp / "agent_mid"
    home_dir = tmp / "home_mid"
    ws = tmp / "ws_mid"
    for d in (agent_dir, home_dir, ws):
        d.mkdir(parents=True, exist_ok=True)
    env = base_env(agent_dir, home_dir)

    def handler(h, body, idx):
        if idx == 1:
            # Send SSE headers with chunked-less close and partial delta, then drop without [DONE]
            chunk = b'data: {"choices":[{"index":0,"delta":{"content":"PART_ONE "},"finish_reason":null}]}\n\n'
            h.send_response(200)
            h.send_header("Content-Type", "text/event-stream")
            h.send_header("Content-Length", str(len(chunk) + 200))  # promise more bytes, then close early!
            h.send_header("Connection", "close")
            h.end_headers()
            h.wfile.write(chunk)
            h.wfile.flush()
            h.close_connection = True
        else:
            msgs = body["messages"]
            assert any(m.get("role") == "assistant" and "PART_ONE" in str(m.get("content", "")) for m in msgs), msgs
            assert any(m.get("role") == "user" and "Continue seamlessly" in str(m.get("content", "")) for m in msgs), msgs
            send_text_reply(h, "PART_TWO")

    server = ScriptedServer(handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        ep = f"http://127.0.0.1:{server.server_port}/v1/chat/completions"
        r = run_zpi(
            zpi_bin,
            ["-p", "--no-session", "--provider", "openai", "--model", "gpt-test", "--endpoint", ep, "--api-key", "test", "tell story"],
            ws,
            env,
        )
        assert r.returncode == 0, f"midstream recovery failed: {r.stderr}\n{r.stdout}"
        assert "PART_TWO" in r.stdout, r.stdout
        assert len(server.requests) == 2, f"expected 2 requests, got {len(server.requests)}"
    finally:
        server.shutdown()
    print("[PASS] test_midstream_disconnect_recovery")


def test_git_at_references(zpi_bin: Path, tmp: Path):
    agent_dir = tmp / "agent_git"
    home_dir = tmp / "home_git"
    ws = tmp / "ws_git"
    for d in (agent_dir, home_dir, ws):
        d.mkdir(parents=True, exist_ok=True)
    env = base_env(agent_dir, home_dir)

    subprocess.run(["git", "init", "-q"], cwd=str(ws), check=True)
    subprocess.run(["git", "config", "user.email", "test@example.com"], cwd=str(ws), check=True)
    subprocess.run(["git", "config", "user.name", "Test"], cwd=str(ws), check=True)
    (ws / "a.txt").write_text("base-a\n", encoding="utf-8")
    (ws / "b.txt").write_text("base-b\n", encoding="utf-8")
    subprocess.run(["git", "add", "."], cwd=str(ws), check=True)
    subprocess.run(["git", "commit", "-q", "-m", "init"], cwd=str(ws), check=True)
    (ws / "a.txt").write_text("base-a\nstaged-change-marker\n", encoding="utf-8")
    subprocess.run(["git", "add", "a.txt"], cwd=str(ws), check=True)
    (ws / "b.txt").write_text("base-b\nunstaged-change-marker\n", encoding="utf-8")

    def handler(h, body, idx):
        user_text = "\n".join(str(m.get("content", "")) for m in body["messages"] if m.get("role") == "user")
        assert '<git-diff scope="unstaged">' in user_text, user_text
        assert "unstaged-change-marker" in user_text, user_text
        assert '<git-diff scope="staged">' in user_text, user_text
        assert "staged-change-marker" in user_text, user_text
        send_text_reply(h, "git-refs-ok")

    server = ScriptedServer(handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        ep = f"http://127.0.0.1:{server.server_port}/v1/chat/completions"
        r = run_zpi(
            zpi_bin,
            ["-p", "--no-session", "--provider", "openai", "--model", "gpt-test", "--endpoint", ep, "--api-key", "test", "@git:diff", "@git:staged", "review"],
            ws,
            env,
        )
        assert r.returncode == 0, f"@git refs failed: {r.stderr}\n{r.stdout}"
        assert "git-refs-ok" in r.stdout, r.stdout
    finally:
        server.shutdown()
    print("[PASS] test_git_at_references")


def test_rpc_and_ts_sdk(zpi_bin: Path, tmp: Path):
    agent_dir = tmp / "agent_rpc"
    home_dir = tmp / "home_rpc"
    ws = tmp / "ws_rpc"
    for d in (agent_dir, home_dir, ws):
        d.mkdir(parents=True, exist_ok=True)
    env = base_env(agent_dir, home_dir)

    sdk_path = (ROOT / "packages" / "zpi-rpc-sdk" / "index.mjs").as_uri()
    script = f"""
import assert from 'node:assert/strict';
import {{ existsSync }} from 'node:fs';
import {{ join }} from 'node:path';
import {{ ZpiRpcClient }} from '{sdk_path}';

const client = new ZpiRpcClient({{
  binary: {json.dumps(str(zpi_bin))},
  args: ['--no-session', '--provider', 'openai', '--model', 'gpt-test', '--endpoint', 'http://127.0.0.1:1/v1/chat/completions', '--api-key', 'test'],
  cwd: {json.dumps(str(ws))},
}});
const init = await client.start();
for (const cmd of ['set_plan_mode', 'get_todos', 'rewind', 'export_session', 'list_subagents']) {{
  assert(init.commands.includes(cmd), `missing command ${{cmd}}`);
}}
const st0 = await client.getState();
assert.equal(st0.planMode, false);
assert.equal(st0.todoCount, 0);

const pOn = await client.setPlanMode(true);
assert.equal(pOn.planMode, true);
assert(!pOn.tools.includes('write'), 'write should be disabled in plan mode');
assert(!pOn.tools.includes('bash'), 'bash should be disabled in plan mode');
const st1 = await client.getState();
assert.equal(st1.planMode, true);

const pOff = await client.setPlanMode(false);
assert.equal(pOff.planMode, false);
assert(pOff.tools.includes('write'), 'write should be restored');

const todos = await client.getTodos();
assert(Array.isArray(todos.todos));
const subs = await client.listSubagents();
assert(Array.isArray(subs.subagents));
const rew = await client.rewind({{ target: 'list' }});
assert.equal(typeof rew.message, 'string');
const exp = await client.exportSession('rpc-export.md');
assert(existsSync(exp.path), `missing exported file ${{exp.path}}`);
await client.close();
console.log('SDK_OK');
"""
    r = subprocess.run(["node", "--input-type=module", "-e", script], cwd=str(ws), env=env, capture_output=True, text=True, timeout=30)
    assert r.returncode == 0, f"RPC SDK test failed:\nSTDOUT:\n{r.stdout}\nSTDERR:\n{r.stderr}"
    assert "SDK_OK" in r.stdout, r.stdout
    print("[PASS] test_rpc_and_ts_sdk")


def test_acp_commands(zpi_bin: Path, tmp: Path):
    agent_dir = tmp / "agent_acp"
    home_dir = tmp / "home_acp"
    ws = tmp / "ws_acp"
    for d in (agent_dir, home_dir, ws):
        d.mkdir(parents=True, exist_ok=True)
    env = base_env(agent_dir, home_dir)

    proc = subprocess.Popen(
        [
            str(zpi_bin),
            "--mode",
            "acp",
            "--no-session",
            "--provider",
            "openai",
            "--model",
            "gpt-test",
            "--endpoint",
            "http://127.0.0.1:1/v1/chat/completions",
            "--api-key",
            "test",
            "--cwd",
            str(ws.resolve()),
        ],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        cwd=str(ws),
        env=env,
    )

    def send(msg):
        proc.stdin.write(json.dumps(msg) + "\n")
        proc.stdin.flush()

    def recv_until_id(req_id):
        updates = []
        while True:
            line = proc.stdout.readline()
            assert line, f"ACP EOF waiting for id={req_id}, stderr={proc.stderr.read()}"
            obj = json.loads(line)
            if obj.get("id") == req_id:
                return obj, updates
            updates.append(obj)

    try:
        send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": 1}})
        res, _ = recv_until_id(1)
        assert "result" in res, res

        send({"jsonrpc": "2.0", "id": 2, "method": "session/new", "params": {"cwd": str(ws.resolve())}})
        res, updates = recv_until_id(2)
        assert "result" in res, f"session/new failed: {res}"
        sid = res["result"]["sessionId"]

        # Next notification should be available_commands_update
        cmd_line = proc.stdout.readline()
        cmd_notif = json.loads(cmd_line)
        avail = {c["name"] for c in cmd_notif["params"]["update"]["availableCommands"]}
        for expected in ("goal", "plan", "todo", "diff", "history", "rewind"):
            assert expected in avail, f"missing ACP command {expected} in {avail}"

        for idx, (cmd_text, expect_sub) in enumerate(
            [
                ("/plan on", "Plan Mode enabled"),
                ("/plan status", "Plan Mode is active"),
                ("/plan off", "Plan Mode disabled"),
                ("/todo", "No active tasks"),
                ("/rewind list", "checkpoint"),
            ],
            start=10,
        ):
            send({"jsonrpc": "2.0", "id": idx, "method": "session/prompt", "params": {"sessionId": sid, "prompt": [{"type": "text", "text": cmd_text}]}})
            reply, ulist = recv_until_id(idx)
            assert reply["result"]["stopReason"] == "end_turn", reply
            chunks = [
                u["params"]["update"]["content"]["text"]
                for u in ulist
                if u.get("method") == "session/update" and u["params"]["update"].get("sessionUpdate") == "agent_message_chunk"
            ]
            combined = "".join(chunks).lower()
            assert expect_sub.lower() in combined, f"command {cmd_text} -> {chunks}"
    finally:
        proc.stdin.close()
        proc.wait(timeout=10)
    print("[PASS] test_acp_commands")


def main():
    zpi_bin = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else ROOT / "zig-out" / "bin" / "zpi"
    assert zpi_bin.exists(), f"zpi binary not found at {zpi_bin}"
    with tempfile.TemporaryDirectory(prefix="zpi-opt4-e2e-") as td:
        tmp = Path(td)
        test_plugin_cli(zpi_bin, tmp)
        test_memory_plugin_and_hooks(zpi_bin, tmp)
        test_midstream_disconnect_recovery(zpi_bin, tmp)
        test_git_at_references(zpi_bin, tmp)
        test_rpc_and_ts_sdk(zpi_bin, tmp)
        test_acp_commands(zpi_bin, tmp)
    print("All opt4 E2E tests passed.")


if __name__ == "__main__":
    main()
