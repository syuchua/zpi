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
        server = self.server
        if not tool_results:
            chunks = [
                {"choices": [{"index": 0, "delta": {"content": "Reading "}, "finish_reason": None}]},
                {"choices": [{"index": 0, "delta": {"tool_calls": [{
                    "index": 0, "id": "acp-read-1", "type": "function",
                    "function": {"name": "read", "arguments": json.dumps({"path": "note.txt"})},
                }]}, "finish_reason": "tool_calls"}]},
            ]
        else:
            assert "hello acp" in tool_results[0]["content"], tool_results
            chunks = [
                {"choices": [{"index": 0, "delta": {"content": "file says "}, "finish_reason": None}]},
                {"choices": [{"index": 0, "delta": {"content": "hello acp"}, "finish_reason": "stop"}]},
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
            caps = init["result"]["agentCapabilities"]
            assert caps["loadSession"] is True, init
            assert isinstance(init["result"]["authMethods"], list), init
            assert caps["promptCapabilities"] == {"audio": False, "embeddedContext": False, "image": False}, caps
            assert caps["mcpCapabilities"] == {"http": False, "sse": False}, caps
            # Mirror Zed: it sends its own MCP server list with session/new.
            new = acp.call("session/new", {"cwd": str(root), "mcpServers": [{"name": "zed-mcp", "command": "/bin/true", "args": [], "env": []}]})
            session_id = new["result"]["sessionId"]
            assert Path(session_id).is_absolute() and session_id.endswith(".jsonl"), new
            config = new["result"]["configOptions"]
            ids = [option["id"] for option in config]
            assert ids == ["model", "thought_level"], config
            assert config[0]["category"] == "model" and config[0]["type"] == "select", config
            assert config[0]["currentValue"] == "acp/acp-model", config
            option_values = {option["value"] for option in config[0]["options"]}
            assert {"acp/acp-model", "acp/acp-model-2"} <= option_values, config
            assert config[1]["category"] == "thought_level" and config[1]["type"] == "select", config
            assert config[1]["currentValue"] == "off", config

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
            texts, tools, final = [], [], None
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
            assert final["stopReason"] == "end_turn", final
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
