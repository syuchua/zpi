#!/usr/bin/env python3
"""Exercise ACP v1 thinking-level config and slash-command advertisement."""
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
        self.server.requests.append(request)
        body = b"data: " + json.dumps({"choices": [{"index": 0, "delta": {"content": "ok"}, "finish_reason": "stop"}]}).encode() + b"\n\ndata: [DONE]\n\n"
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def spawn(command, env, cwd):
    process = subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                               stderr=subprocess.PIPE, env=env, cwd=cwd, bufsize=0)
    os.set_blocking(process.stdout.fileno(), False)
    return process


def send(process, payload):
    process.stdin.write((json.dumps(payload) + "\n").encode())
    process.stdin.flush()


def read_until(process, timeout=20.0):
    deadline = time.monotonic() + timeout
    buffer = getattr(process, "_buffer", None)
    if buffer is None:
        buffer = bytearray()
        process._buffer = buffer
    while True:
        newline = buffer.find(b"\n")
        if newline >= 0:
            line = bytes(buffer[:newline])
            del buffer[:newline + 1]
            return json.loads(line)
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise AssertionError(f"timed out; process={process.poll()} stderr={process.stderr.read()}")
        if not select.select([process.stdout], [], [], remaining)[0]:
            continue
        try:
            chunk = os.read(process.stdout.fileno(), 65536)
        except BlockingIOError:
            continue
        if not chunk:
            raise AssertionError(f"ACP process exited: {process.poll()} stderr={process.stderr.read()}")
        buffer.extend(chunk)


def call(process, rid, method, params):
    send(process, {"jsonrpc": "2.0", "id": rid, "method": method, "params": params})
    while True:
        message = read_until(process)
        if message.get("id") == rid and ("result" in message or "error" in message):
            return message
        if message.get("method") == "session/update":
            update = message.get("params", {}).get("update", {})
            if update.get("sessionUpdate") == "available_commands_update":
                process.commands = update.get("availableCommands")


def main():
    binary = Path(sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin/zpi").resolve()
    with tempfile.TemporaryDirectory(prefix="zpi-acp-controls-") as directory:
        root = Path(directory)
        server = ThreadingHTTPServer(("127.0.0.1", 0), Provider)
        server.daemon_threads = True
        server.requests = []
        threading.Thread(target=server.serve_forever, daemon=True).start()
        models = root / "models.json"
        models.write_text(json.dumps({"providers": {"acpctl": {
            "api": "openai-completions",
            "baseUrl": f"http://127.0.0.1:{server.server_port}/v1",
            "apiKey": "fixture",
            "models": [{"id": "ctl-model", "maxTokens": 512}],
        }}}))
        skills = root / ".zpi" / "agent" / "skills" / "demo"
        skills.mkdir(parents=True)
        (skills / "SKILL.md").write_text("---\nname: acp-demo\ndescription: ACP demo skill\n---\nDemo body.\n")
        env = {k: v for k, v in os.environ.items() if k not in (
            "OPENAI_API_KEY", "OPENAI_BASE_URL", "ZPI_MODELS_FILE", "PI_CODING_AGENT_DIR",
            "PI_CODING_AGENT_SESSION_DIR")}
        env["HOME"] = str(root)
        env["PI_CODING_AGENT_DIR"] = str(root / ".zpi" / "agent")
        process = spawn([str(binary), "--mode", "acp", "--no-proxy", "--models-file", str(models),
                         "--provider", "acpctl", "--model", "ctl-model", "--cwd", str(root)], env, root)
        try:
            init = call(process, 1, "initialize", {"protocolVersion": 1, "clientCapabilities": {}})
            assert init["result"]["protocolVersion"] == 1, init
            created = call(process, 2, "session/new", {"cwd": str(root), "mcpServers": []})
            assert "result" in created, created
            session_id = created["result"]["sessionId"]
            config = {option["id"]: option for option in created["result"]["configOptions"]}
            assert set(config) == {"model", "thought_level", "mode"}, config
            assert config["mode"]["category"] == "mode" and config["mode"]["currentValue"] == "default", config
            thought = config["thought_level"]
            assert thought["category"] == "thought_level" and thought["type"] == "select", thought
            thinking_values = [option["value"] for option in thought["options"]]
            assert thinking_values == ["off", "minimal", "low", "medium", "high", "xhigh", "max"], thought
            assert thought["currentValue"] in thinking_values, thought

            changed = call(process, 3, "session/set_config_option", {
                "sessionId": session_id, "configId": "thought_level", "value": "high",
            })
            assert "result" in changed, changed
            current = {option["id"]: option["currentValue"] for option in changed["result"]["configOptions"]}
            assert current["thought_level"] == "high", changed
            assert current["model"] == "acpctl/ctl-model", changed
            rejected = call(process, 4, "session/set_config_option", {
                "sessionId": session_id, "configId": "thought_level", "value": "turbo",
            })
            assert "error" in rejected, rejected
            unknown = call(process, 5, "session/set_config_option", {
                "sessionId": session_id, "configId": "nope", "value": "high",
            })
            assert "error" in unknown, unknown

            # The command list arrives as a session/update notification right
            # after the session/new response. Interleaved notifications are
            # captured while the request is in flight.
            commands = getattr(process, "commands", None)
            deadline = time.monotonic() + 10
            while commands is None and time.monotonic() < deadline:
                message = read_until(process, max(0.1, deadline - time.monotonic()))
                if message.get("method") != "session/update":
                    continue
                update = message["params"]["update"]
                if update.get("sessionUpdate") == "available_commands_update":
                    commands = update["availableCommands"]
            assert commands is not None, "no available_commands_update"
            names = {command["name"] for command in commands}
            assert "skill:acp-demo" in names, names
            for command in commands:
                assert isinstance(command["name"], str) and not command["name"].startswith("/"), command
                assert isinstance(command["description"], str) and command["description"], command

            # A slash command is executed before it reaches the model.
            before = len(server.requests)
            reply = call(process, 6, "session/prompt", {
                "sessionId": session_id,
                "prompt": [{"type": "text", "text": "/skill:acp-demo explain"}],
            })
            assert reply["result"]["stopReason"] == "end_turn", reply
            user_messages = []
            for request in server.requests[before:]:
                for message in request["messages"]:
                    if message.get("role") == "user":
                        content = message["content"]
                        user_messages.append(content if isinstance(content, str) else content[0]["text"])
            assert user_messages, "no provider request"
            assert any("Demo body." in text for text in user_messages), user_messages
            assert all(not text.startswith("/skill:acp-demo") for text in user_messages), user_messages
            print("Zpi ACP controls fixture passed: thought_level config and slash commands")
        finally:
            process.stdin.close()
            process.wait(timeout=10)
            server.shutdown()


if __name__ == "__main__":
    main()
