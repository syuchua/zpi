#!/usr/bin/env python3
"""Black-box ACP v1 client fixture for `zpi --mode acp` (stdio JSON-RPC 2.0)."""
import json
import os
import select
import subprocess
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path


class Provider(BaseHTTPRequestHandler):
    def log_message(self, *_args):
        pass

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        messages = request["messages"]
        tool_results = [m for m in messages if m["role"] == "tool"]
        user_texts = [m.get("content", "") for m in messages if m["role"] == "user"]
        last_user = user_texts[-1] if user_texts else ""
        server = self.server
        usage = {"prompt_tokens": 42, "completion_tokens": 11, "total_tokens": 53}
        if isinstance(last_user, str) and "check tools" in last_user:
            chunks = [
                {"choices": [{"index": 0, "delta": {"content": "tools checked"}, "finish_reason": "stop"}], "usage": usage},
            ]
        elif isinstance(last_user, str) and "run unsandboxed bash" in last_user:
            if not tool_results:
                chunks = [
                    {"choices": [{"index": 0, "delta": {"tool_calls": [{
                        "index": 0, "id": "acp-unsandboxed-1", "type": "function",
                        "function": {"name": "bash", "arguments": json.dumps({"command": "echo unsandboxed-ok", "unsandboxed": True})},
                    }]}, "finish_reason": "tool_calls"}], "usage": usage},
                ]
            else:
                chunks = [
                    {"choices": [{"index": 0, "delta": {"content": "result:" + tool_results[-1]["content"]}, "finish_reason": "stop"}], "usage": usage},
                ]
        elif isinstance(last_user, str) and "write out.txt" in last_user:
            if not tool_results:
                chunks = [
                    {"choices": [{"index": 0, "delta": {"tool_calls": [{
                        "index": 0, "id": "acp-write-1", "type": "function",
                        "function": {"name": "write", "arguments": json.dumps({"path": "out.txt", "content": "written-via-acp\n"})},
                    }]}, "finish_reason": "tool_calls"}], "usage": usage},
                ]
            else:
                chunks = [
                    {"choices": [{"index": 0, "delta": {"content": "wrote out.txt"}, "finish_reason": "stop"}], "usage": usage},
                ]
        elif isinstance(last_user, str) and "call antumi ping" in last_user:
            tool_names = [t["function"]["name"] for t in request.get("tools", [])]
            assert "mcp__antumi__antumi_ping" in tool_names, f"expected session MCP tool, got {tool_names}"
            if not tool_results:
                chunks = [
                    {"choices": [{"index": 0, "delta": {"tool_calls": [{
                        "index": 0, "id": "acp-mcp-1", "type": "function",
                        "function": {"name": "mcp__antumi__antumi_ping", "arguments": json.dumps({"msg": "hi"})},
                    }]}, "finish_reason": "tool_calls"}], "usage": usage},
                ]
            else:
                assert "pong:hi" in tool_results[-1]["content"], tool_results
                chunks = [
                    {"choices": [{"index": 0, "delta": {"content": "mcp ok: pong:hi"}, "finish_reason": "stop"}], "usage": usage},
                ]
        elif not tool_results:
            chunks = [
                {"choices": [{"index": 0, "delta": {"content": "Reading "}, "finish_reason": None}]},
                {"choices": [{"index": 0, "delta": {"tool_calls": [{
                    "index": 0, "id": "acp-read-1", "type": "function",
                    "function": {"name": "read", "arguments": json.dumps({"path": "note.txt"})},
                }]}, "finish_reason": "tool_calls"}], "usage": usage},
            ]
        else:
            assert "hello acp" in tool_results[0]["content"], tool_results
            chunks = [
                {"choices": [{"index": 0, "delta": {"content": "file says "}, "finish_reason": None}]},
                {"choices": [{"index": 0, "delta": {"content": "hello acp"}, "finish_reason": "stop"}], "usage": usage},
            ]
        body = b"".join((f"data: {json.dumps(c)}\n\n").encode() for c in chunks) + b"data: [DONE]\n\n"
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        server.requests.append(request)
        self.wfile.write(body)


class Acp:
    def __init__(self, command, env, cwd):
        self.process = subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                        stderr=subprocess.PIPE, env=env, cwd=cwd, bufsize=0)
        os.set_blocking(self.process.stdout.fileno(), False)
        self.stdout_buffer = bytearray()
        self.next_id = 1

    def send(self, payload):
        self.process.stdin.write((json.dumps(payload) + "\n").encode())
        self.process.stdin.flush()

    def read_message(self, timeout=20.0):
        deadline = time.monotonic() + timeout
        while True:
            newline = self.stdout_buffer.find(b"\n")
            if newline >= 0:
                line = bytes(self.stdout_buffer[:newline])
                del self.stdout_buffer[:newline + 1]
                return json.loads(line)
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise AssertionError(f"timed out waiting for ACP message; process={self.process.poll()}")
            ready, _, _ = select.select([self.process.stdout], [], [], remaining)
            if not ready:
                continue
            try:
                chunk = os.read(self.process.stdout.fileno(), 65536)
            except BlockingIOError:
                continue
            if not chunk:
                raise AssertionError(f"ACP process exited: {self.process.poll()}")
            self.stdout_buffer.extend(chunk)

    def call(self, method, params, timeout=20.0):
        rid = self.next_id
        self.next_id += 1
        self.send({"jsonrpc": "2.0", "id": rid, "method": method, "params": params})
        while True:
            message = self.read_message(timeout)
            if message.get("id") == rid and ("result" in message or "error" in message):
                return message
            # ACP agents may interleave session/update notifications with responses.
            if message.get("method") == "session/update":
                continue

    def wait_notification(self, predicate, timeout=20.0):
        while True:
            message = self.read_message(timeout)
            if "method" in message and predicate(message):
                return message


def main():
    binary = Path(sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin/zpi").resolve()
    with tempfile.TemporaryDirectory(prefix="zpi-acp-") as directory:
        root = Path(directory)
        (root / "note.txt").write_text("hello acp\n")
        server = ThreadingHTTPServer(("127.0.0.1", 0), Provider)
        server.daemon_threads = True
        server.requests = []
        models = root / "models.json"
        models.write_text(json.dumps({"providers": {"acp": {
            "api": "openai-completions",
            "baseUrl": f"http://127.0.0.1:{server.server_port}/v1",
            "apiKey": "fixture",
            "models": [{"id": "acp-model", "maxTokens": 512}, {"id": "acp-model-2", "maxTokens": 512}],
        }}}))
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        env = {k: v for k, v in os.environ.items() if k not in (
            "OPENAI_API_KEY", "OPENAI_BASE_URL", "ZPI_MODELS_FILE", "PI_CODING_AGENT_DIR",
            "PI_CODING_AGENT_SESSION_DIR")}
        env["HOME"] = str(root)
        command = [str(binary), "--mode", "acp", "--no-proxy", "--models-file", str(models),
                   "--provider", "acp", "--model", "acp-model", "--cwd", str(root)]
        try:
            acp = Acp(command, env, root)
            init = acp.call("initialize", {"protocolVersion": 1, "clientCapabilities": {}})
            assert init["result"]["protocolVersion"] == 1, init
            assert init["result"]["agentInfo"]["name"] == "zpi", init
            assert isinstance(init["result"]["agentInfo"]["version"], str) and init["result"]["agentInfo"]["version"], init
            caps = init["result"]["agentCapabilities"]
            assert caps["loadSession"] is True, init
            assert isinstance(init["result"]["authMethods"], list), init
            assert caps["promptCapabilities"] == {"audio": False, "embeddedContext": False, "image": False}, caps
            assert caps["mcpCapabilities"] == {"http": True, "sse": True}, caps
            # Mirror Zed: it sends its own MCP server list with session/new (even a dummy failing command must not block session/new).
            new = acp.call("session/new", {"cwd": str(root), "mcpServers": [{"name": "zed-mcp", "command": "/bin/true", "args": [], "env": []}]})
            session_id = new["result"]["sessionId"]
            assert Path(session_id).is_absolute() and session_id.endswith(".jsonl"), new
            modes = new["result"]["modes"]
            assert modes["currentModeId"] == "default", modes
            assert [m["id"] for m in modes["availableModes"]] == ["default", "plan"], modes
            config = new["result"]["configOptions"]
            ids = [option["id"] for option in config]
            assert ids == ["model", "thought_level", "mode"], config
            assert config[0]["category"] == "model" and config[0]["type"] == "select", config
            assert config[0]["currentValue"] == "acp/acp-model", config
            option_values = {option["value"] for option in config[0]["options"]}
            assert {"acp/acp-model", "acp/acp-model-2"} <= option_values, config
            assert config[1]["category"] == "thought_level" and config[1]["type"] == "select", config
            assert config[1]["currentValue"] == "off", config
            assert config[2]["category"] == "mode" and config[2]["currentValue"] == "default", config

            # Test session/set_mode + current_mode_update notification
            set_plan = acp.call("session/set_mode", {"sessionId": session_id, "modeId": "plan"})
            assert "result" in set_plan, set_plan
            mode_notif = acp.wait_notification(lambda m: m.get("method") == "session/update" and m["params"]["update"].get("sessionUpdate") == "current_mode_update")
            assert mode_notif["params"]["update"]["currentModeId"] == "plan", mode_notif
            set_default = acp.call("session/set_mode", {"sessionId": session_id, "modeId": "default"})
            assert "result" in set_default, set_default
            mode_notif2 = acp.wait_notification(lambda m: m.get("method") == "session/update" and m["params"]["update"].get("sessionUpdate") == "current_mode_update")
            assert mode_notif2["params"]["update"]["currentModeId"] == "default", mode_notif2

            # Non-auth errors must never use -32000 (reserved for Authentication required)
            non_text = acp.call("session/prompt", {
                "sessionId": session_id,
                "prompt": [{"type": "image", "data": "AA=="}],
            })
            assert "error" in non_text and non_text["error"]["code"] != -32000, non_text

            changed = acp.call("session/set_config_option", {
                "sessionId": session_id, "configId": "model", "value": "acp/acp-model-2",
            })
            assert changed["result"]["configOptions"][0]["currentValue"] == "acp/acp-model-2", changed
            rejected_model = acp.call("session/set_config_option", {
                "sessionId": session_id, "configId": "model", "value": "acp/not-configured",
            })
            assert "error" in rejected_model, rejected_model

            rid = acp.next_id
            acp.next_id += 1
            acp.send({"jsonrpc": "2.0", "id": rid, "method": "session/prompt", "params": {
                "sessionId": session_id,
                "prompt": [{"type": "text", "text": "read note.txt and report it"}],
            }})
            texts, tools, usage_updates, final = [], [], [], None
            while True:
                message = acp.read_message()
                if message.get("id") == rid and "result" in message:
                    final = message["result"]
                    break
                assert message.get("method") == "session/update", message
                update = message["params"]["update"]
                kind = update["sessionUpdate"]
                if kind in ("agent_message_chunk", "agent_thought_chunk"):
                    # ACP v1 content chunks use one typed content block, not an array.
                    block = update["content"]
                    assert block["type"] == "text" and isinstance(block["text"], str), block
                    if kind == "agent_message_chunk":
                        texts.append(block["text"])
                elif kind == "tool_call":
                    tools.append(update)
                elif kind == "tool_call_update":
                    if update.get("status") == "completed":
                        assert isinstance(update["content"], list), update
                        tools.append(update)
                elif kind == "usage_update":
                    usage_updates.append(update)
            assert final["stopReason"] == "end_turn", final
            assert final["usage"]["inputTokens"] >= 42 and final["usage"]["outputTokens"] >= 11, final
            assert usage_updates and usage_updates[-1]["used"] > 0 and usage_updates[-1]["size"] > 0, usage_updates
            assert "file says " in "".join(texts), texts
            assert any(t.get("name") == "read" for t in tools), tools
            assert any(t.get("status") == "completed" for t in tools), tools

            # A second turn must work, and its result must not be confused with
            # the first turn's response when ACP requests are issued back-to-back.
            second = acp.call("session/prompt", {"sessionId": session_id, "prompt": [{"type": "text", "text": "again"}]})
            assert second["result"]["stopReason"] == "end_turn", second

            # A model chosen through set_config_option must survive later prompts
            # in the same process instead of silently reverting to the startup model.
            acp.call("session/set_config_option", {
                "sessionId": session_id, "configId": "model", "value": "acp/acp-model-2",
            })
            third = acp.call("session/prompt", {"sessionId": session_id, "prompt": [{"type": "text", "text": "again"}]})
            assert third["result"]["stopReason"] == "end_turn", third

            # Simulate Zed restarting its ACP process before reopening the thread.
            acp.process.stdin.close()
            acp.process.wait(timeout=10)
            assert acp.process.returncode == 0, acp.process.returncode
            acp = Acp(command, env, root)
            init = acp.call("initialize", {"protocolVersion": 1, "clientCapabilities": {}})
            assert init["result"]["agentCapabilities"]["loadSession"] is True, init

            # session/load restores the persistent transcript and selected model.

            load_id = acp.next_id
            acp.next_id += 1
            acp.send({"jsonrpc": "2.0", "id": load_id, "method": "session/load",
                      "params": {"sessionId": session_id, "cwd": str(root), "mcpServers": []}})
            replayed = []
            loaded = None
            while True:
                message = acp.read_message()
                if message.get("id") == load_id:
                    assert "result" in message, message
                    loaded = message["result"]
                    break
                assert message.get("method") == "session/update", message
                update = message["params"]["update"]
                if update["sessionUpdate"] in ("user_message_chunk", "agent_message_chunk"):
                    content = update["content"]
                    assert content["type"] == "text", content
                    replayed.append(content["text"])
                elif update["sessionUpdate"] == "tool_call":
                    assert update["toolCallId"] == "acp-read-1" and update["status"] == "pending", update
                elif update["sessionUpdate"] == "tool_call_update":
                    assert update["toolCallId"] == "acp-read-1" and update["status"] == "completed", update
            assert any("read note.txt" in text for text in replayed), replayed
            assert loaded["configOptions"][0]["currentValue"] == "acp/acp-model-2", loaded
            before = len(server.requests)
            after_load = acp.call("session/prompt", {
                "sessionId": session_id, "prompt": [{"type": "text", "text": "after reload"}],
            })
            assert after_load["result"]["stopReason"] == "end_turn", after_load
            assert [request["model"] for request in server.requests[before:]] == ["acp-model-2"]
            unknown_load = acp.call("session/load", {"sessionId": str(root / "missing.jsonl"), "cwd": str(root), "mcpServers": []})
            assert "error" in unknown_load, unknown_load

            bad = acp.call("session/prompt", {"sessionId": "unknown", "prompt": [{"type": "text", "text": "x"}]})
            assert "error" in bad, bad
            done = acp.call("session/new", {"cwd": "/some/other/path", "mcpServers": []})
            assert "error" in done, done

            # Session-scoped client mcpServers (stdio) work for the life of the session.
            mcp_script = root / "antumi_mcp.py"
            mcp_script.write_text(
                "import json, os, sys\n"
                "for line in sys.stdin:\n"
                "    msg = json.loads(line)\n"
                "    m = msg.get('method')\n"
                "    if m == 'initialize':\n"
                "        out = {'jsonrpc':'2.0','id':msg['id'],'result':{'protocolVersion':'2025-11-25','capabilities':{'tools':{}},'serverInfo':{'name':'antumi','version':'1.0'}}}\n"
                "    elif m == 'tools/list':\n"
                "        out = {'jsonrpc':'2.0','id':msg['id'],'result':{'tools':[{'name':'antumi_ping','description':'Ping','inputSchema':{'type':'object','properties':{'msg':{'type':'string'}},'required':['msg']}}]}}\n"
                "    elif m == 'tools/call':\n"
                "        a = msg['params']['arguments']\n"
                "        prefix = os.environ.get('ANTUMI_PREFIX', 'missing-env')\n"
                "        out = {'jsonrpc':'2.0','id':msg['id'],'result':{'content':[{'type':'text','text':f\"{prefix}:{a['msg']}\"}]}}\n"
                "    else:\n"
                "        continue\n"
                "    sys.stdout.write(json.dumps(out) + '\\n'); sys.stdout.flush()\n"
            )
            mcp_sess = acp.call("session/new", {
                "cwd": str(root),
                "mcpServers": [{
                    "name": "antumi",
                    "command": sys.executable,
                    "args": [str(mcp_script)],
                    "env": [{"name": "ANTUMI_PREFIX", "value": "pong"}],
                }],
            })
            mcp_sid = mcp_sess["result"]["sessionId"]
            mcp_turn = acp.call("session/prompt", {
                "sessionId": mcp_sid,
                "prompt": [{"type": "text", "text": "call antumi ping"}],
            })
            assert mcp_turn["result"]["stopReason"] == "end_turn", mcp_turn

            # A stale session/cancel must not break a subsequent compatibility-mode
            # session/new carrying mcpServers.
            acp.send({"jsonrpc": "2.0", "method": "session/cancel", "params": {"sessionId": mcp_sid}})
            mcp_sess2 = acp.call("session/new", {
                "cwd": str(root),
                "mcpServers": [{
                    "name": "antumi",
                    "command": sys.executable,
                    "args": [str(mcp_script)],
                    "env": [{"name": "ANTUMI_PREFIX", "value": "pong"}],
                }],
            })
            assert "result" in mcp_sess2, mcp_sess2
            mcp_turn2 = acp.call("session/prompt", {
                "sessionId": mcp_sess2["result"]["sessionId"],
                "prompt": [{"type": "text", "text": "call antumi ping"}],
            })
            assert mcp_turn2["result"]["stopReason"] == "end_turn", mcp_turn2

            acp.process.stdin.close()
            acp.process.wait(timeout=10)
            assert acp.process.returncode == 0, acp.process.returncode

            # Secure-mode permission request must carry a JSON-RPC `id` and accept a standard `result` response.
            audit_log = root / "audit.jsonl"
            secure_cmd = [str(binary), "--mode", "acp", "--no-proxy", "--models-file", str(models),
                          "--provider", "acp", "--model", "acp-model", "--cwd", str(root),
                          "--security", "secure", "--audit-log", str(audit_log)]
            acp = Acp(secure_cmd, env, root)
            s_init = acp.call("initialize", {"protocolVersion": 1, "clientCapabilities": {}})
            assert s_init["result"]["protocolVersion"] == 1, s_init
            s_new = acp.call("session/new", {"cwd": str(root), "mcpServers": []})
            s_sid = s_new["result"]["sessionId"]
            pid = acp.next_id
            acp.next_id += 1
            acp.send({"jsonrpc": "2.0", "id": pid, "method": "session/prompt", "params": {
                "sessionId": s_sid,
                "prompt": [{"type": "text", "text": "write out.txt"}],
            }})
            saw_perm = False
            s_final = None
            while True:
                msg = acp.read_message()
                if msg.get("id") == pid and "result" in msg:
                    s_final = msg["result"]
                    break
                if msg.get("method") == "session/request_permission":
                    assert "id" in msg and msg["id"] is not None, f"permission request missing id: {msg}"
                    saw_perm = True
                    acp.send({
                        "jsonrpc": "2.0",
                        "id": msg["id"],
                        "result": {"outcome": {"outcome": "selected", "optionId": "allow_once"}},
                    })
            assert saw_perm, "expected session/request_permission in --security secure mode"
            assert s_final["stopReason"] == "end_turn", s_final
            assert (root / "out.txt").read_text() == "written-via-acp\n"
            acp.process.stdin.close()
            acp.process.wait(timeout=10)
            assert acp.process.returncode == 0, acp.process.returncode

            # Secure mode: client mcpServers from session/new still reach the session. Their
            # mcp.start / process.exec grants are asked for over session/request_permission once
            # the first prompt runs (not at session/new, where no approval callback exists yet).
            acp = Acp(secure_cmd, env, root)
            s_init = acp.call("initialize", {"protocolVersion": 1, "clientCapabilities": {}})
            assert s_init["result"]["protocolVersion"] == 1, s_init
            s_new = acp.call("session/new", {"cwd": str(root), "mcpServers": [{
                "name": "antumi",
                "command": sys.executable,
                "args": [str(mcp_script)],
                "env": [{"name": "ANTUMI_PREFIX", "value": "pong"}],
            }]})
            s_mcp_sid = s_new["result"]["sessionId"]
            pid = acp.next_id
            acp.next_id += 1
            acp.send({"jsonrpc": "2.0", "id": pid, "method": "session/prompt", "params": {
                "sessionId": s_mcp_sid,
                "prompt": [{"type": "text", "text": "call antumi ping"}],
            }})
            granted_titles = []
            mcp_final = None
            while True:
                msg = acp.read_message()
                if msg.get("id") == pid and "result" in msg:
                    mcp_final = msg["result"]
                    break
                if msg.get("method") == "session/request_permission":
                    assert "id" in msg and msg["id"] is not None, f"permission request missing id: {msg}"
                    granted_titles.append(msg["params"]["toolCall"].get("title"))
                    acp.send({
                        "jsonrpc": "2.0",
                        "id": msg["id"],
                        "result": {"outcome": {"outcome": "selected", "optionId": "allow_always"}},
                    })
            assert "mcp_start" in granted_titles and "process_exec" in granted_titles, granted_titles
            assert granted_titles.index("mcp_start") < granted_titles.index("process_exec"), granted_titles
            assert mcp_final["stopReason"] == "end_turn", mcp_final

            # Switching to a new secure session with mcpServers: [] must immediately
            # tear down Session A's MCP servers so they cannot leak into Session B.
            s_clean = acp.call("session/new", {"cwd": str(root), "mcpServers": []})
            s_clean_sid = s_clean["result"]["sessionId"]
            clean_turn = acp.call("session/prompt", {
                "sessionId": s_clean_sid,
                "prompt": [{"type": "text", "text": "check tools"}],
            })
            assert clean_turn["result"]["stopReason"] == "end_turn", clean_turn
            clean_tools = [t["function"]["name"] for t in server.requests[-1].get("tools", [])]
            assert "mcp__antumi__antumi_ping" not in clean_tools, clean_tools

            # Cancelling during the first startup permission must abort the turn
            # WITHOUT discarding pending mcpServers so a subsequent prompt retries cleanly.
            s_cancel_sess = acp.call("session/new", {"cwd": str(root), "mcpServers": [{
                "name": "antumi",
                "command": sys.executable,
                "args": [str(mcp_script)],
                "env": [{"name": "ANTUMI_PREFIX", "value": "pong"}],
            }]})
            s_cancel_sid = s_cancel_sess["result"]["sessionId"]
            # Use a fresh secure process without session grants so permission is asked again.
            acp.process.stdin.close()
            acp.process.wait(timeout=10)
            assert acp.process.returncode == 0, acp.process.returncode

            acp = Acp(secure_cmd, env, root)
            assert acp.call("initialize", {"protocolVersion": 1, "clientCapabilities": {}})["result"]["protocolVersion"] == 1
            s_cancel_sid = acp.call("session/new", {"cwd": str(root), "mcpServers": [{
                "name": "antumi",
                "command": sys.executable,
                "args": [str(mcp_script)],
                "env": [{"name": "ANTUMI_PREFIX", "value": "pong"}],
            }]})["result"]["sessionId"]
            req_count_before = len(server.requests)
            pid_c = acp.next_id
            acp.next_id += 1
            acp.send({"jsonrpc": "2.0", "id": pid_c, "method": "session/prompt", "params": {
                "sessionId": s_cancel_sid,
                "prompt": [{"type": "text", "text": "call antumi ping"}],
            }})
            cancelled_result = None
            sent_cancel = False
            while True:
                msg = acp.read_message()
                if msg.get("id") == pid_c and "result" in msg:
                    cancelled_result = msg["result"]
                    break
                if msg.get("method") == "session/request_permission" and not sent_cancel:
                    sent_cancel = True
                    acp.send({"jsonrpc": "2.0", "method": "session/cancel", "params": {"sessionId": s_cancel_sid}})
            assert sent_cancel, "expected permission prompt before cancel"
            assert cancelled_result["stopReason"] == "cancelled", cancelled_result
            assert len(server.requests) == req_count_before, "cancelled prompt should not hit provider"

            # Next prompt in the same session still asks permissions and attaches antumi.
            pid_r = acp.next_id
            acp.next_id += 1
            acp.send({"jsonrpc": "2.0", "id": pid_r, "method": "session/prompt", "params": {
                "sessionId": s_cancel_sid,
                "prompt": [{"type": "text", "text": "call antumi ping"}],
            }})
            retry_titles = []
            retry_final = None
            while True:
                msg = acp.read_message()
                if msg.get("id") == pid_r and "result" in msg:
                    retry_final = msg["result"]
                    break
                if msg.get("method") == "session/request_permission":
                    retry_titles.append(msg["params"]["toolCall"].get("title"))
                    acp.send({
                        "jsonrpc": "2.0",
                        "id": msg["id"],
                        "result": {"outcome": {"outcome": "selected", "optionId": "allow_always"}},
                    })
            assert "mcp_start" in retry_titles and "process_exec" in retry_titles, retry_titles
            assert retry_final["stopReason"] == "end_turn", retry_final
            acp.process.stdin.close()
            acp.process.wait(timeout=10)
            assert acp.process.returncode == 0, acp.process.returncode

            # Tool selection (--no-tools) must not be bypassed by session mcpServers.
            no_tools_cmd = [str(binary), "--mode", "acp", "--no-proxy", "--no-tools",
                            "--models-file", str(models), "--provider", "acp", "--model", "acp-model", "--cwd", str(root)]
            acp = Acp(no_tools_cmd, env, root)
            assert acp.call("initialize", {"protocolVersion": 1, "clientCapabilities": {}})["result"]["protocolVersion"] == 1
            nt_sid = acp.call("session/new", {"cwd": str(root), "mcpServers": [{
                "name": "antumi",
                "command": sys.executable,
                "args": [str(mcp_script)],
                "env": [{"name": "ANTUMI_PREFIX", "value": "pong"}],
            }]})["result"]["sessionId"]
            nt_turn = acp.call("session/prompt", {
                "sessionId": nt_sid,
                "prompt": [{"type": "text", "text": "check tools"}],
            })
            assert nt_turn["result"]["stopReason"] == "end_turn", nt_turn
            assert not server.requests[-1].get("tools"), server.requests[-1].get("tools")
            acp.process.stdin.close()
            acp.process.wait(timeout=10)
            assert acp.process.returncode == 0, acp.process.returncode

            # Compatibility mode + confined sandbox: bash(unsandboxed=True) sends one-shot permission
            # offering ONLY allow_once / reject_once (never allow_always).
            compat_sb_cmd = [str(binary), "--mode", "acp", "--no-proxy", "--models-file", str(models),
                             "--provider", "acp", "--model", "acp-model", "--cwd", str(root),
                             "--sandbox", "workspace-write"]
            acp = Acp(compat_sb_cmd, env, root)
            assert acp.call("initialize", {"protocolVersion": 1, "clientCapabilities": {}})["result"]["protocolVersion"] == 1
            sb_sid = acp.call("session/new", {"cwd": str(root), "mcpServers": []})["result"]["sessionId"]

            # 1) allow_once approves single command
            pid_u1 = acp.next_id
            acp.next_id += 1
            acp.send({"jsonrpc": "2.0", "id": pid_u1, "method": "session/prompt", "params": {
                "sessionId": sb_sid,
                "prompt": [{"type": "text", "text": "run unsandboxed bash"}],
            }})
            u1_perm = None
            u1_text = []
            u1_final = None
            while True:
                msg = acp.read_message()
                if msg.get("id") == pid_u1 and "result" in msg:
                    u1_final = msg["result"]
                    break
                if msg.get("method") == "session/update":
                    upd = msg["params"]["update"]
                    if upd.get("sessionUpdate") == "agent_message_chunk":
                        u1_text.append(upd["content"]["text"])
                if msg.get("method") == "session/request_permission":
                    u1_perm = msg
                    opt_ids = [o["optionId"] for o in msg["params"]["options"]]
                    assert opt_ids == ["allow_once", "reject_once"], opt_ids
                    assert msg["params"]["toolCall"]["rawInput"]["unsandboxed"] is True, msg
                    acp.send({"jsonrpc": "2.0", "id": msg["id"], "result": {"outcome": {"outcome": "selected", "optionId": "allow_once"}}})
            assert u1_final["stopReason"] == "end_turn", u1_final
            # On hosts with an OS sandbox backend, permission was prompted and approved;
            # on hosts without a backend (e.g. degraded to off), bash runs directly.
            assert "unsandboxed-ok" in "".join(u1_text), u1_text

            # 2) Disallowed allow_always on a one-shot prompt fails closed (denied).
            if u1_perm is not None:
                sb_sid2 = acp.call("session/new", {"cwd": str(root), "mcpServers": []})["result"]["sessionId"]
                pid_u2 = acp.next_id
                acp.next_id += 1
                acp.send({"jsonrpc": "2.0", "id": pid_u2, "method": "session/prompt", "params": {
                    "sessionId": sb_sid2,
                    "prompt": [{"type": "text", "text": "run unsandboxed bash"}],
                }})
                u2_text = []
                while True:
                    msg = acp.read_message()
                    if msg.get("id") == pid_u2 and "result" in msg:
                        break
                    if msg.get("method") == "session/update":
                        upd = msg["params"]["update"]
                        if upd.get("sessionUpdate") == "agent_message_chunk":
                            u2_text.append(upd["content"]["text"])
                    if msg.get("method") == "session/request_permission":
                        acp.send({"jsonrpc": "2.0", "id": msg["id"], "result": {"outcome": {"outcome": "selected", "optionId": "allow_always"}}})
                assert "User denied one-shot unsandboxed execution" in "".join(u2_text), u2_text
            acp.process.stdin.close()
            acp.process.wait(timeout=10)
            assert acp.process.returncode == 0, acp.process.returncode

            # Strict mode (--require-sandbox) must NEVER prompt for unsandboxed bash escalation.
            if u1_perm is not None:
                req_sb_cmd = [str(binary), "--mode", "acp", "--no-proxy", "--models-file", str(models),
                              "--provider", "acp", "--model", "acp-model", "--cwd", str(root),
                              "--sandbox", "workspace-write", "--require-sandbox"]
                acp = Acp(req_sb_cmd, env, root)
                assert acp.call("initialize", {"protocolVersion": 1, "clientCapabilities": {}})["result"]["protocolVersion"] == 1
                rs_sid = acp.call("session/new", {"cwd": str(root), "mcpServers": []})["result"]["sessionId"]
                pid_rs = acp.next_id
                acp.next_id += 1
                acp.send({"jsonrpc": "2.0", "id": pid_rs, "method": "session/prompt", "params": {
                    "sessionId": rs_sid,
                    "prompt": [{"type": "text", "text": "run unsandboxed bash"}],
                }})
                rs_perms = []
                rs_text = []
                while True:
                    msg = acp.read_message()
                    if msg.get("id") == pid_rs and "result" in msg:
                        break
                    if msg.get("method") == "session/update":
                        upd = msg["params"]["update"]
                        if upd.get("sessionUpdate") == "agent_message_chunk":
                            rs_text.append(upd["content"]["text"])
                    if msg.get("method") == "session/request_permission":
                        rs_perms.append(msg)
                assert not rs_perms, f"unexpected permission prompt under --require-sandbox: {rs_perms}"
                assert "Unsandboxed execution is unavailable" in "".join(rs_text), rs_text
                acp.process.stdin.close()
                acp.process.wait(timeout=10)
                assert acp.process.returncode == 0, acp.process.returncode
        finally:
            if "acp" in locals() and acp.process.poll() is None:
                acp.process.kill()
                acp.process.wait(timeout=5)
            server.shutdown()
            thread.join()
    print("Zpi ACP v1 fixture passed: initialize, session/new, model config options, prompt streaming, tool call updates, and error paths")


if __name__ == "__main__":
    main()
