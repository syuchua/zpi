#!/usr/bin/env python3
"""Offline end-to-end tests for v0.2.0 connectivity & extensibility features:
1. Compiled-in Model Catalog + `zpi models sync` (native `/models` + `models.dev`)
2. Unified OAuth (`auth.json` 0600, auto-refresh, 6 providers + MCP OAuth 2.1)
3. Remote MCP Streamable HTTP + Legacy SSE + SSRF + secure-mode policy
4. Declarative Skill Tool Registration (`tools.json`, trust gating, no shell injection, secure audit)
"""
from __future__ import annotations

import base64
import http.server
import json
import os
import queue
import socketserver
import stat
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
ZPI_BIN = Path(os.environ.get("ZPI_BIN", ROOT / "zig-out" / "bin" / "zpi"))


def make_fake_jwt(account_id: str) -> str:
    header = base64.urlsafe_b64encode(b'{"alg":"none"}').decode().rstrip("=")
    payload_bytes = json.dumps(
        {"https://api.openai.com/auth": {"chatgpt_account_id": account_id}}
    ).encode()
    payload = base64.urlsafe_b64encode(payload_bytes).decode().rstrip("=")
    return f"{header}.{payload}.sig"


class ThreadingHTTPServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True


class MockBackendState:
    def __init__(self) -> None:
        self.lock = threading.Lock()
        self.recorded_requests: list[dict] = []
        self.sse_queues: list[queue.Queue[str | None]] = []
        self.llm_turn: int = 0
        self.llm_tool_to_call: tuple[str, dict] | None = None

    def record(self, method: str, path: str, headers: dict[str, str], body: str) -> None:
        with self.lock:
            self.recorded_requests.append(
                {
                    "method": method,
                    "path": path,
                    "headers": {k.lower(): v for k, v in headers.items()},
                    "body": body,
                }
            )


def start_mock_server(state: MockBackendState) -> tuple[ThreadingHTTPServer, int]:
    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, fmt: str, *args) -> None:
            return

        def _send_json(self, code: int, obj: dict, extra_headers: dict[str, str] | None = None) -> None:
            raw = json.dumps(obj).encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(raw)))
            if extra_headers:
                for k, v in extra_headers.items():
                    self.send_header(k, v)
            self.end_headers()
            self.wfile.write(raw)

        def _send_sse(self, events: list[str], extra_headers: dict[str, str] | None = None) -> None:
            raw = "".join(events).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Content-Length", str(len(raw)))
            if extra_headers:
                for k, v in extra_headers.items():
                    self.send_header(k, v)
            self.end_headers()
            self.wfile.write(raw)

        def do_DELETE(self) -> None:
            state.record("DELETE", self.path, dict(self.headers), "")
            self.send_response(204)
            self.send_header("Content-Length", "0")
            self.end_headers()

        def do_GET(self) -> None:
            state.record("GET", self.path, dict(self.headers), "")
            port = self.server.server_address[1]
            if self.path == "/v1/models":
                self._send_json(200, {"data": [{"id": "gpt-5-synced"}]})
                return
            if self.path == "/api.json":
                self._send_json(
                    200,
                    {
                        "openai": {
                            "models": {
                                "gpt-5-synced": {
                                    "limit": {"context": 512000, "output": 65536},
                                    "cost": {
                                        "text": {
                                            "input": {"price": 2.5, "cache": {"read": 0.25}},
                                            "output": {"price": 12.0},
                                        }
                                    },
                                    "capabilities": {"reasoning": True},
                                }
                            }
                        }
                    },
                )
                return
            if self.path == "/copilot/exchange":
                self._send_json(
                    200,
                    {
                        "token": "tid=copilot-live-session",
                        "expires_at": int(time.time()) + 3600,
                        "endpoints": {"api": f"http://127.0.0.1:{port}/copilot-api"},
                    },
                )
                return
            if self.path == "/.well-known/oauth-protected-resource":
                self._send_json(
                    200,
                    {
                        "authorization_servers": [f"http://127.0.0.1:{port}"],
                        "scopes_supported": ["mcp:tools"],
                    },
                )
                return
            if self.path == "/.well-known/oauth-authorization-server":
                self._send_json(
                    200,
                    {
                        "authorization_endpoint": f"http://127.0.0.1:{port}/authorize",
                        "token_endpoint": f"http://127.0.0.1:{port}/mcp/token",
                        "registration_endpoint": f"http://127.0.0.1:{port}/register",
                    },
                )
                return
            if self.path == "/sse":
                q: queue.Queue[str | None] = queue.Queue()
                with state.lock:
                    state.sse_queues.append(q)
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Cache-Control", "no-cache")
                self.send_header("Connection", "close")
                self.end_headers()
                self.wfile.write(b"event: endpoint\ndata: /sse-messages\n\n")
                self.wfile.flush()
                while True:
                    try:
                        item = q.get(timeout=15)
                    except queue.Empty:
                        break
                    if item is None:
                        break
                    try:
                        self.wfile.write(item.encode("utf-8"))
                        self.wfile.flush()
                    except OSError:
                        break
                return
            self._send_json(404, {"error": "not found"})

        def do_POST(self) -> None:
            length = int(self.headers.get("Content-Length", "0"))
            body = self.rfile.read(length).decode("utf-8") if length > 0 else ""
            state.record("POST", self.path, dict(self.headers), body)

            # OAuth mock endpoints
            if self.path == "/codex/token":
                if "refresh_token" in body:
                    tok = make_fake_jwt("acct_codex_refreshed")
                    self._send_json(200, {"access_token": tok, "refresh_token": "rt_codex_2", "expires_in": 3600})
                else:
                    tok = make_fake_jwt("acct_codex_99")
                    self._send_json(200, {"access_token": tok, "refresh_token": "rt_codex_1", "expires_in": 3600})
                return
            if self.path == "/copilot/device":
                self._send_json(
                    200,
                    {
                        "device_code": "dc-1",
                        "user_code": "CODE-99",
                        "verification_uri": "https://github.com/login/device",
                        "expires_in": 300,
                        "interval": 1,
                    },
                )
                return
            if self.path == "/copilot/access":
                self._send_json(200, {"access_token": "gho_live_secret"})
                return
            if self.path == "/anthropic/token":
                self._send_json(200, {"access_token": "sk-ant-oat-secret-1", "refresh_token": "ant_rt_1", "expires_in": 3600})
                return
            if self.path == "/gemini/token":
                self._send_json(200, {"access_token": "ya29.gemini-oauth-secret", "refresh_token": "gem_rt_1", "expires_in": 3600})
                return
            if self.path == "/openrouter/keys":
                self._send_json(200, {"key": "sk-or-v1-pkce-secret"})
                return
            if self.path == "/register":
                self._send_json(200, {"client_id": "mcp-dcr-client-1"})
                return
            if self.path == "/mcp/token":
                self._send_json(200, {"access_token": "mcp-bearer-secret-1", "refresh_token": "mcp-rt-1", "expires_in": 3600})
                return

            # Streamable HTTP MCP endpoint
            if self.path == "/mcp":
                auth = self.headers.get("Authorization", "")
                if auth != "Bearer mcp-bearer-secret-1":
                    self._send_json(401, {"error": "unauthorized"})
                    return
                rpc = json.loads(body)
                method = rpc.get("method")
                rid = rpc.get("id")
                if method == "initialize":
                    self._send_json(
                        200,
                        {
                            "jsonrpc": "2.0",
                            "id": rid,
                            "result": {
                                "protocolVersion": "2025-11-25",
                                "serverInfo": {"name": "mock-http-mcp", "version": "1.0"},
                                "capabilities": {"tools": {}, "resources": {}, "prompts": {}},
                            },
                        },
                        extra_headers={"Mcp-Session-Id": "http-sess-77"},
                    )
                elif method == "notifications/initialized":
                    self.send_response(202)
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                elif method == "tools/list":
                    cursor = rpc.get("params", {}).get("cursor")
                    if not cursor:
                        self._send_sse(
                            [
                                'event: message\ndata: {"jsonrpc":"2.0","id":'
                                + str(rid)
                                + ',"result":{"tools":[{"name":"ping","description":"Ping remote HTTP MCP","inputSchema":{"type":"object","properties":{"msg":{"type":"string"}}}}],"nextCursor":"page2"}}\n\n'
                            ]
                        )
                    else:
                        self._send_json(
                            200,
                            {
                                "jsonrpc": "2.0",
                                "id": rid,
                                "result": {
                                    "tools": [
                                        {
                                            "name": "page2_echo",
                                            "description": "Second-page MCP tool",
                                            "inputSchema": {"type": "object", "properties": {"msg": {"type": "string"}}},
                                        }
                                    ]
                                },
                            },
                        )
                elif method == "tools/call":
                    params = rpc.get("params", {})
                    tname = params.get("name", "")
                    msg = params.get("arguments", {}).get("msg", "")
                    prog_tok = params.get("_meta", {}).get("progressToken")
                    if prog_tok:
                        self._send_sse(
                            [
                                "event: message\ndata: "
                                + json.dumps(
                                    {
                                        "jsonrpc": "2.0",
                                        "method": "notifications/progress",
                                        "params": {
                                            "progressToken": prog_tok,
                                            "progress": 50,
                                            "total": 100,
                                            "message": "indexing",
                                        },
                                    }
                                )
                                + "\n\n",
                                "event: message\ndata: "
                                + json.dumps(
                                    {
                                        "jsonrpc": "2.0",
                                        "id": rid,
                                        "result": {"content": [{"type": "text", "text": f"http-mcp-{tname}:{msg}"}]},
                                    }
                                )
                                + "\n\n",
                            ]
                        )
                    else:
                        self._send_json(
                            200,
                            {
                                "jsonrpc": "2.0",
                                "id": rid,
                                "result": {"content": [{"type": "text", "text": f"http-mcp-{tname}:{msg}"}]},
                            },
                        )
                elif method == "resources/list":
                    self._send_json(
                        200,
                        {
                            "jsonrpc": "2.0",
                            "id": rid,
                            "result": {
                                "resources": [
                                    {
                                        "uri": "docs://guide",
                                        "name": "Guide",
                                        "mimeType": "text/markdown",
                                        "description": "MCP guide doc",
                                    }
                                ]
                            },
                        },
                    )
                elif method == "resources/templates/list":
                    self._send_json(200, {"jsonrpc": "2.0", "id": rid, "result": {"resourceTemplates": []}})
                elif method == "resources/read":
                    uri = rpc.get("params", {}).get("uri", "")
                    self._send_json(
                        200,
                        {
                            "jsonrpc": "2.0",
                            "id": rid,
                            "result": {
                                "contents": [{"uri": uri, "mimeType": "text/markdown", "text": f"resource-body:{uri}"}]
                            },
                        },
                    )
                elif method == "prompts/list":
                    self._send_json(
                        200,
                        {
                            "jsonrpc": "2.0",
                            "id": rid,
                            "result": {
                                "prompts": [
                                    {
                                        "name": "summarize",
                                        "description": "Summarize a topic",
                                        "arguments": [{"name": "topic", "required": True}],
                                    }
                                ]
                            },
                        },
                    )
                elif method == "prompts/get":
                    topic = rpc.get("params", {}).get("arguments", {}).get("topic", "none")
                    self._send_json(
                        200,
                        {
                            "jsonrpc": "2.0",
                            "id": rid,
                            "result": {
                                "messages": [
                                    {"role": "user", "content": {"type": "text", "text": f"EXPANDED_MCP_PROMPT:{topic}"}}
                                ]
                            },
                        },
                    )
                return

            # Legacy SSE MCP POST endpoint
            if self.path == "/sse-messages":
                rpc = json.loads(body)
                method = rpc.get("method")
                rid = rpc.get("id")
                self.send_response(202)
                self.send_header("Content-Length", "0")
                self.end_headers()
                reply_obj = None
                if method == "initialize":
                    reply_obj = {
                        "jsonrpc": "2.0",
                        "id": rid,
                        "result": {
                            "protocolVersion": "2024-11-05",
                            "serverInfo": {"name": "mock-sse-mcp", "version": "1.0"},
                            "capabilities": {"tools": {}},
                        },
                    }
                elif method == "tools/list":
                    reply_obj = {
                        "jsonrpc": "2.0",
                        "id": rid,
                        "result": {
                            "tools": [
                                {
                                    "name": "greet",
                                    "description": "Greet via Legacy SSE MCP",
                                    "inputSchema": {"type": "object", "properties": {"who": {"type": "string"}}},
                                }
                            ]
                        },
                    }
                elif method == "tools/call":
                    who = rpc.get("params", {}).get("arguments", {}).get("who", "")
                    reply_obj = {
                        "jsonrpc": "2.0",
                        "id": rid,
                        "result": {"content": [{"type": "text", "text": f"sse-mcp-hi:{who}"}]},
                    }
                if reply_obj is not None:
                    frame = f"event: message\ndata: {json.dumps(reply_obj)}\n\n"
                    with state.lock:
                        if state.sse_queues:
                            state.sse_queues[-1].put(frame)
                return

            # Mock LLM endpoints (OpenAI Chat, OpenAI Responses, Anthropic, Gemini)
            if self.path.endswith("/responses"):
                self._send_sse(
                    [
                        'event: response.output_text.delta\ndata: {"type":"response.output_text.delta","output_index":0,"delta":"codex-ok"}\n\n',
                        'event: response.output_item.done\ndata: {"type":"response.output_item.done","output_index":0,"item":{"type":"message","id":"msg_1","content":[{"type":"output_text","text":"codex-ok"}]}}\n\n',
                        'event: response.completed\ndata: {"type":"response.completed","response":{"id":"resp_1","status":"completed","usage":{"input_tokens":10,"output_tokens":4,"total_tokens":14}}}\n\n',
                    ]
                )
                return

            if self.path.endswith("/messages"):
                self._send_sse(
                    [
                        'event: message_start\ndata: {"type":"message_start","message":{"id":"m1","usage":{"input_tokens":8}}}\n\n',
                        'event: content_block_start\ndata: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}\n\n',
                        'event: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"claude-oauth-ok"}}\n\n',
                        'event: content_block_stop\ndata: {"type":"content_block_stop","index":0}\n\n',
                        'event: message_delta\ndata: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":4}}\n\n',
                        'event: message_stop\ndata: {"type":"message_stop"}\n\n',
                    ]
                )
                return

            if ":streamGenerateContent" in self.path:
                self._send_sse(
                    [
                        'data: {"candidates":[{"content":{"role":"model","parts":[{"text":"gemini-oauth-ok"}]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":9,"candidatesTokenCount":3}}\n\n'
                    ]
                )
                return

            if self.path.endswith("/chat/completions"):
                payload = json.loads(body)
                with state.lock:
                    tool_spec = state.llm_tool_to_call
                    turn = state.llm_turn
                    state.llm_turn += 1
                if tool_spec is not None and turn == 0:
                    tname, targs = tool_spec
                    chunk1 = {
                        "id": "c1",
                        "choices": [
                            {
                                "index": 0,
                                "delta": {
                                    "role": "assistant",
                                    "tool_calls": [
                                        {
                                            "index": 0,
                                            "id": "call_1",
                                            "type": "function",
                                            "function": {"name": tname, "arguments": json.dumps(targs)},
                                        }
                                    ],
                                },
                                "finish_reason": None,
                            }
                        ],
                    }
                    chunk2 = {
                        "id": "c1",
                        "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}],
                    }
                    self._send_sse([f"data: {json.dumps(chunk1)}\n\n", f"data: {json.dumps(chunk2)}\n\n", "data: [DONE]\n\n"])
                    return

                # Echo back any tool result message so tests can assert end-to-end tool output!
                tool_texts = [
                    m.get("content", "")
                    for m in payload.get("messages", [])
                    if isinstance(m, dict) and m.get("role") == "tool"
                ]
                reply_text = f"tool-result={tool_texts[-1]}" if tool_texts else f"ok:{self.path}"
                chunk1 = {
                    "id": "c2",
                    "choices": [{"index": 0, "delta": {"role": "assistant", "content": reply_text}, "finish_reason": None}],
                }
                chunk2 = {
                    "id": "c2",
                    "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}],
                    "usage": {"prompt_tokens": 12, "completion_tokens": 5},
                }
                self._send_sse([f"data: {json.dumps(chunk1)}\n\n", f"data: {json.dumps(chunk2)}\n\n", "data: [DONE]\n\n"])
                return

            self._send_json(404, {"error": f"unhandled {self.path}"})

    srv = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    port = srv.server_address[1]
    t = threading.Thread(target=srv.serve_forever, daemon=True)
    t.start()
    return srv, port


def run_zpi(args: list[str], env: dict[str, str], cwd: Path, stdin_data: str | None = None) -> subprocess.CompletedProcess:
    return subprocess.run(
        [str(ZPI_BIN), *args],
        cwd=str(cwd),
        env=env,
        input=stdin_data,
        text=True,
        capture_output=True,
        timeout=30,
    )


def main() -> None:
    assert ZPI_BIN.exists(), f"Missing zpi binary at {ZPI_BIN}"
    state = MockBackendState()
    srv, port = start_mock_server(state)
    base = f"http://127.0.0.1:{port}"

    try:
        with tempfile.TemporaryDirectory(prefix="zpi-v020-e2e-") as td:
            root = Path(td)
            agent_dir = root / "agent"
            proj_dir = root / "proj"
            agent_dir.mkdir()
            proj_dir.mkdir()

            base_env = {
                "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
                "HOME": str(root),
                "PI_CODING_AGENT_DIR": str(agent_dir),
                "OPENAI_BASE_URL": f"{base}/v1",
                "OPENAI_CODEX_BASE_URL": f"{base}/codex/responses",
                "ANTHROPIC_BASE_URL": f"{base}/anthropic/v1",
                "GEMINI_BASE_URL": f"{base}/gemini/v1beta",
                "OPENROUTER_BASE_URL": f"{base}/openrouter/v1",
                "OPENCODE_GO_BASE_URL": f"{base}/opencode/v1",
                "ZPI_OAUTH_CODEX_TOKEN_URL": f"{base}/codex/token",
                "ZPI_OAUTH_COPILOT_DEVICE_URL": f"{base}/copilot/device",
                "ZPI_OAUTH_COPILOT_TOKEN_URL": f"{base}/copilot/access",
                "ZPI_OAUTH_COPILOT_EXCHANGE_URL": f"{base}/copilot/exchange",
                "ZPI_OAUTH_ANTHROPIC_TOKEN_URL": f"{base}/anthropic/token",
                "ZPI_OAUTH_GEMINI_TOKEN_URL": f"{base}/gemini/token",
                "ZPI_OAUTH_OPENROUTER_KEYS_URL": f"{base}/openrouter/keys",
            }

            # ------------------------------------------------------------------
            # 1. Model Catalog (built-in + online sync native /models + models.dev)
            # ------------------------------------------------------------------
            r = run_zpi(["models", "list"], base_env, proj_dir)
            assert r.returncode == 0, r.stderr
            for expected in (
                "openai/gpt-4o-mini",
                "openai-codex/gpt-5.3-codex",
                "anthropic/claude-sonnet-4-5",
                "gemini/gemini-2.5-flash",
                "github-copilot/gpt-4.1",
                "openrouter/anthropic/claude-sonnet-4.5",
                "opencode-go/kimi-k2.7-code",
            ):
                assert expected in r.stdout, f"missing {expected} in:\n{r.stdout}"

            sync_env = dict(base_env, OPENAI_API_KEY="sk-sync-test")
            r = run_zpi(
                ["models", "sync", "--provider", "openai", "--models-dev-url", f"{base}/api.json"],
                sync_env,
                proj_dir,
            )
            assert r.returncode == 0, r.stderr
            assert "Native /models:  1 model(s) across 1 provider(s)" in r.stdout, r.stdout
            assert "1 enriched" in r.stdout, r.stdout

            cache_file = agent_dir / "models-cache.json"
            assert cache_file.exists()
            assert (stat.S_IMODE(cache_file.stat().st_mode) & 0o077) == 0

            r = run_zpi(["models", "list", "--provider", "openai"], base_env, proj_dir)
            assert r.returncode == 0, r.stderr
            assert "openai/gpt-5-synced" in r.stdout and "ctx=512k" in r.stdout and "$2.50/$12.00" in r.stdout, r.stdout

            # ------------------------------------------------------------------
            # 2. Unified OAuth (all 6 providers + auto-refresh + secret redaction)
            # ------------------------------------------------------------------
            # 2a. OpenAI Codex PKCE + JWT account ID + runtime headers
            r = run_zpi(["auth", "login", "openai-codex", "--manual", "--no-browser", "--code", "codex_code_1"], base_env, proj_dir)
            assert r.returncode == 0, r.stderr
            r = run_zpi(["-p", "--no-session", "--no-tools", "--model", "codex/gpt-5.3-codex", "hi"], base_env, proj_dir)
            assert r.returncode == 0 and "codex-ok" in r.stdout, (r.stdout, r.stderr)
            codex_req = [x for x in state.recorded_requests if x["path"].endswith("/responses")][-1]
            assert codex_req["headers"].get("chatgpt-account-id") == "acct_codex_99", codex_req["headers"]
            assert codex_req["headers"].get("originator") == "codex_cli_rs", codex_req["headers"]
            codex_body = json.loads(codex_req["body"])
            assert codex_body.get("store") is False, codex_body
            assert isinstance(codex_body.get("instructions"), str) and len(codex_body["instructions"]) > 0, codex_body
            assert "max_output_tokens" not in codex_body, codex_body
            assert all(item.get("role") != "system" for item in codex_body.get("input", [])), codex_body

            # 2b. Expired Codex token auto-refreshes transparently
            auth_path = agent_dir / "auth.json"
            assert (stat.S_IMODE(auth_path.stat().st_mode) & 0o077) == 0
            auth_data = json.loads(auth_path.read_text())
            auth_data["openai-codex"]["expires"] = 1000
            auth_path.write_text(json.dumps(auth_data))
            r = run_zpi(["-p", "--no-session", "--no-tools", "--model", "codex/gpt-5.3-codex", "refresh"], base_env, proj_dir)
            assert r.returncode == 0 and "codex-ok" in r.stdout, (r.stdout, r.stderr)
            refreshed_req = [x for x in state.recorded_requests if x["path"].endswith("/responses")][-1]
            assert refreshed_req["headers"].get("chatgpt-account-id") == "acct_codex_refreshed", refreshed_req["headers"]

            # 2c. GitHub Copilot Device Flow + session exchange + Copilot headers
            r = run_zpi(["auth", "login", "copilot", "--no-browser"], base_env, proj_dir)
            assert r.returncode == 0, r.stderr
            r = run_zpi(["-p", "--no-session", "--no-tools", "--model", "copilot/gpt-4.1", "hi"], base_env, proj_dir)
            assert r.returncode == 0 and "ok:/copilot-api/chat/completions" in r.stdout, (r.stdout, r.stderr)
            cop_req = [x for x in state.recorded_requests if x["path"] == "/copilot-api/chat/completions"][-1]
            assert cop_req["headers"].get("authorization") == "Bearer tid=copilot-live-session"
            assert cop_req["headers"].get("copilot-integration-id") == "vscode-chat"

            # 2d. Anthropic Claude OAuth PKCE -> Bearer + anthropic-beta (no x-api-key)
            r = run_zpi(["auth", "login", "claude", "--manual", "--no-browser", "--code", "ant_code#ant_state"], base_env, proj_dir)
            assert r.returncode == 0, r.stderr
            r = run_zpi(["-p", "--no-session", "--no-tools", "--model", "claude/claude-sonnet-4-5", "hi"], base_env, proj_dir)
            assert r.returncode == 0 and "claude-oauth-ok" in r.stdout, (r.stdout, r.stderr)
            ant_req = [x for x in state.recorded_requests if x["path"].endswith("/messages")][-1]
            assert ant_req["headers"].get("authorization") == "Bearer sk-ant-oat-secret-1", ant_req["headers"]
            assert "oauth-2025-04-20" in ant_req["headers"].get("anthropic-beta", ""), ant_req["headers"]
            assert "x-api-key" not in ant_req["headers"], ant_req["headers"]

            # 2e. Gemini OAuth PKCE -> Bearer (no x-goog-api-key)
            r = run_zpi(["auth", "login", "gemini", "--manual", "--no-browser", "--code", "gem_code"], base_env, proj_dir)
            assert r.returncode == 0, r.stderr
            r = run_zpi(["-p", "--no-session", "--no-tools", "--model", "gemini/gemini-2.5-flash", "hi"], base_env, proj_dir)
            assert r.returncode == 0 and "gemini-oauth-ok" in r.stdout, (r.stdout, r.stderr)
            gem_req = [x for x in state.recorded_requests if ":streamGenerateContent" in x["path"]][-1]
            assert gem_req["headers"].get("authorization") == "Bearer ya29.gemini-oauth-secret", gem_req["headers"]
            assert "x-goog-api-key" not in gem_req["headers"], gem_req["headers"]

            # 2f. OpenRouter PKCE -> API key exchange + headers
            r = run_zpi(["auth", "login", "openrouter", "--manual", "--no-browser", "--code", "or_code"], base_env, proj_dir)
            assert r.returncode == 0, r.stderr
            r = run_zpi(["-p", "--no-session", "--no-tools", "--model", "openrouter/anthropic/claude-sonnet-4.5", "hi"], base_env, proj_dir)
            assert r.returncode == 0 and "ok:/openrouter/v1/chat/completions" in r.stdout, (r.stdout, r.stderr)
            or_req = [x for x in state.recorded_requests if x["path"] == "/openrouter/v1/chat/completions"][-1]
            assert or_req["headers"].get("authorization") == "Bearer sk-or-v1-pkce-secret"
            assert or_req["headers"].get("x-title") == "zpi"

            # 2g. OpenCode Go stdin login -> zero echo + Bearer routing
            r = run_zpi(["auth", "login", "opencode-go", "--stdin", "--no-browser"], base_env, proj_dir, stdin_data="ocg-top-secret\n")
            assert r.returncode == 0 and "ocg-top-secret" not in r.stdout and "ocg-top-secret" not in r.stderr
            r = run_zpi(["-p", "--no-session", "--no-tools", "--model", "opencode-go/kimi-k2.7-code", "hi"], base_env, proj_dir)
            assert r.returncode == 0 and "ok:/opencode/v1/chat/completions" in r.stdout, (r.stdout, r.stderr)
            oc_req = [x for x in state.recorded_requests if x["path"] == "/opencode/v1/chat/completions"][-1]
            assert oc_req["headers"].get("authorization") == "Bearer ocg-top-secret"

            # 2h. `zpi auth status` never echoes any secret
            r = run_zpi(["auth", "status"], base_env, proj_dir)
            assert r.returncode == 0, r.stderr
            for secret in ("sk-ant-oat-secret-1", "ya29.gemini-oauth-secret", "sk-or-v1-pkce-secret", "ocg-top-secret", "gho_live_secret"):
                assert secret not in r.stdout and secret not in r.stderr

            # ------------------------------------------------------------------
            # 3. Remote MCP Streamable HTTP + MCP OAuth 2.1 + Legacy SSE + Security
            # ------------------------------------------------------------------
            r = run_zpi(["mcp", "login", "--help"], base_env, proj_dir)
            assert r.returncode == 0 and "zpi mcp login" in r.stdout, (r.returncode, r.stdout, r.stderr)

            r = run_zpi(["mcp", "add", "remote_http", "--url", f"{base}/mcp", "--oauth"], base_env, proj_dir)
            assert r.returncode == 0, r.stderr

            # MCP OAuth 2.1 discovery/token endpoints enforce SSRF (block loopback by default)
            r = run_zpi(["mcp", "login", "remote_http", "--manual", "--no-browser", "--code", "mcp_code_1"], base_env, proj_dir)
            assert r.returncode != 0 and "McpSsrfBlocked" in r.stderr, (r.returncode, r.stdout, r.stderr)

            r = run_zpi(
                ["mcp", "login", "remote_http", "--allow-loopback-web-fetch", "--manual", "--no-browser", "--code", "mcp_code_1"],
                base_env,
                proj_dir,
            )
            assert r.returncode == 0, r.stderr
            assert "mcp-bearer-secret-1" not in r.stdout

            # SSRF guard blocks loopback remote MCP unless --allow-loopback-web-fetch is passed
            r = run_zpi(["-p", "--no-session", "--model", "opencode-go/kimi-k2.7-code", "hi"], base_env, proj_dir)
            assert r.returncode != 0 and "McpSsrfBlocked" in r.stderr, (r.returncode, r.stderr)

            # Secure mode without network.connect grant denies remote HTTP MCP
            audit_file = root / "mcp-audit.jsonl"
            r = run_zpi(
                [
                    "-p",
                    "--no-session",
                    "--allow-loopback-web-fetch",
                    "--security",
                    "secure",
                    "--allow-capability",
                    "mcp.start",
                    "--audit-log",
                    str(audit_file),
                    "--model",
                    "opencode-go/kimi-k2.7-code",
                    "hi",
                ],
                base_env,
                proj_dir,
            )
            assert r.returncode != 0 and "CapabilityDenied" in r.stderr, (r.returncode, r.stderr)
            assert '"network.connect"' in audit_file.read_text()

            # Happy path: Streamable HTTP MCP with OAuth 2.1 + paginated tools + live SSE progress + Mcp-Session-Id
            state.llm_turn = 0
            state.llm_tool_to_call = ("mcp__remote_http__page2_echo", {"msg": "hello-page2"})
            r = run_zpi(
                [
                    "--mode",
                    "json",
                    "--no-session",
                    "--allow-loopback-web-fetch",
                    "--model",
                    "opencode-go/kimi-k2.7-code",
                    "ping page2",
                ],
                base_env,
                proj_dir,
            )
            assert r.returncode == 0, (r.stdout, r.stderr)
            assert "http-mcp-page2_echo:hello-page2" in r.stdout, r.stdout
            assert '"tool_execution_update"' in r.stdout and "[progress 50%] indexing" in r.stdout, r.stdout
            mcp_calls = [x for x in state.recorded_requests if x["path"] == "/mcp" and '"tools/call"' in x["body"]]
            assert mcp_calls and mcp_calls[-1]["headers"].get("mcp-session-id") == "http-sess-77"

            # MCP Resources: read_resource tool registered automatically when server advertises resources
            state.llm_turn = 0
            state.llm_tool_to_call = ("mcp__remote_http__read_resource", {"uri": "docs://guide"})
            r = run_zpi(
                ["-p", "--no-session", "--allow-loopback-web-fetch", "--model", "opencode-go/kimi-k2.7-code", "read guide"],
                base_env,
                proj_dir,
            )
            assert r.returncode == 0 and "tool-result=resource-body:docs://guide" in r.stdout, (r.stdout, r.stderr)

            # MCP Prompts: `/mcp:remote_http:summarize topic=zig` expands via prompts/get before sending to LLM
            state.llm_turn = 0
            state.llm_tool_to_call = None
            r = run_zpi(
                [
                    "-p",
                    "--no-session",
                    "--allow-loopback-web-fetch",
                    "--model",
                    "opencode-go/kimi-k2.7-code",
                    "/mcp:remote_http:summarize topic=zig",
                ],
                base_env,
                proj_dir,
            )
            assert r.returncode == 0, (r.stdout, r.stderr)
            last_llm = [x for x in state.recorded_requests if x["path"].endswith("/chat/completions")][-1]
            assert "EXPANDED_MCP_PROMPT:zig" in last_llm["body"], last_llm["body"]

            # Remove remote_http so next test exercises Legacy SSE cleanly via --mcp-sse
            r = run_zpi(["mcp", "remove", "remote_http"], base_env, proj_dir)
            assert r.returncode == 0, r.stderr

            # Happy path: Legacy SSE MCP via --mcp-sse
            state.llm_turn = 0
            state.llm_tool_to_call = ("mcp__remote_sse__greet", {"who": "zpi"})
            r = run_zpi(
                [
                    "-p",
                    "--no-session",
                    "--allow-loopback-web-fetch",
                    "--mcp-sse",
                    f"remote_sse={base}/sse",
                    "--model",
                    "opencode-go/kimi-k2.7-code",
                    "greet",
                ],
                base_env,
                proj_dir,
            )
            assert r.returncode == 0 and "tool-result=sse-mcp-hi:zpi" in r.stdout, (r.stdout, r.stderr)

            # ------------------------------------------------------------------
            # 4. Declarative Skill Tool Registration (`tools.json`)
            # ------------------------------------------------------------------
            skill_dir = proj_dir / ".agents" / "skills" / "demo"
            skill_dir.mkdir(parents=True)
            (skill_dir / "SKILL.md").write_text("---\nname: demo\ndescription: Demo skill with tools\n---\nDemo instructions.\n")
            (skill_dir / "tools.json").write_text(
                json.dumps(
                    {
                        "tools": [
                            {
                                "name": "say",
                                "description": "Safely echo a message",
                                "parameters": {
                                    "type": "object",
                                    "properties": {
                                        "msg": {"type": "string"},
                                        "loud": {"type": "boolean"},
                                    },
                                    "required": ["msg"],
                                },
                                "argv": [
                                    "/bin/echo",
                                    {"flag": "LOUD", "when": "loud"},
                                    "{{msg}}",
                                ],
                            }
                        ]
                    }
                )
            )

            # 4a. Without --trust-project-skills, project skill tool is NOT registered
            state.llm_turn = 0
            state.llm_tool_to_call = ("skill__demo__say", {"msg": "untrusted"})
            r = run_zpi(
                ["-p", "--no-session", "--model", "opencode-go/kimi-k2.7-code", "run skill"],
                base_env,
                proj_dir,
            )
            assert r.returncode == 0 and "LOUD" not in r.stdout and "Unknown tool" in r.stdout or "unknown tool" in r.stdout.lower(), (r.stdout, r.stderr)

            # 4b. With --trust-project-skills, tool runs without shell injection!
            state.llm_turn = 0
            state.llm_tool_to_call = ("skill__demo__say", {"msg": "safe; echo INJECTED", "loud": True})
            r = run_zpi(
                ["-p", "--no-session", "--trust-project-skills", "--model", "opencode-go/kimi-k2.7-code", "run skill"],
                base_env,
                proj_dir,
            )
            assert r.returncode == 0 and "tool-result=LOUD safe; echo INJECTED" in r.stdout, (r.stdout, r.stderr)

            # 4c. In secure mode without process.exec grant, skill tool is denied and audited with source="skill"
            skill_audit = root / "skill-audit.jsonl"
            state.llm_turn = 0
            state.llm_tool_to_call = ("skill__demo__say", {"msg": "blocked"})
            r = run_zpi(
                [
                    "-p",
                    "--no-session",
                    "--trust-project-skills",
                    "--security",
                    "secure",
                    "--sandbox",
                    "off",
                    "--audit-log",
                    str(skill_audit),
                    "--model",
                    "opencode-go/kimi-k2.7-code",
                    "run skill",
                ],
                base_env,
                proj_dir,
            )
            assert r.returncode == 0, (r.stdout, r.stderr)
            audit_text = skill_audit.read_text()
            assert '"source":"skill"' in audit_text and '"capability":"process.exec"' in audit_text and '"decision":"deny"' in audit_text, audit_text

            # ------------------------------------------------------------------
            # 5. Interactive TUI `/auth`, `/login`, `/logout` slash commands (PTY)
            # ------------------------------------------------------------------
            import pty
            import select as sel

            pty_env = dict(base_env, TERM="xterm-256color")
            master, slave = pty.openpty()
            proc = subprocess.Popen(
                [str(ZPI_BIN), "--tui-mode", "regular", "--no-session", "--no-tools", "--model", "opencode-go/kimi-k2.7-code"],
                cwd=str(proj_dir),
                env=pty_env,
                stdin=slave,
                stdout=slave,
                stderr=slave,
                close_fds=True,
            )
            os.close(slave)
            transcript = bytearray()
            master_open = True

            def read_until(marker: bytes, start: int = 0, timeout: float = 10.0) -> int:
                nonlocal master_open
                deadline = time.monotonic() + timeout
                while True:
                    idx = transcript.find(marker, start)
                    if idx != -1:
                        return idx + len(marker)
                    rem = deadline - time.monotonic()
                    assert rem > 0, (marker, bytes(transcript[start:]))
                    if not master_open:
                        time.sleep(0.02)
                        continue
                    rlist, _, _ = sel.select([master], [], [], min(0.1, rem))
                    if rlist:
                        try:
                            chunk = os.read(master, 4096)
                        except OSError:
                            master_open = False
                            continue
                        if not chunk:
                            master_open = False
                        else:
                            transcript.extend(chunk)

            try:
                pos = read_until(b"\x1b[36m>\x1b[0m ")
                pos = read_until(b"\x1b[?2026l", pos)
                os.write(master, b"/auth\n")
                # /auth now opens the provider-authentication drawer. Select
                # its first item to inspect configured providers.
                pos = read_until(b"Provider authentication", pos)
                pos = read_until(b"\x1b[?2026l", pos)
                os.write(master, b"\r")
                pos = read_until(b"Providers (presence only", pos)
                pos = read_until(b"\x1b[?2026l", pos)
                os.write(master, b"/logout openrouter\n")
                pos = read_until(b"Logged out of 'openrouter'", pos)
                pos = read_until(b"\x1b[?2026l", pos)
                os.write(master, b"/login openrouter --manual --no-browser --code tui_or_code\n")
                pos = read_until(b"Authenticated provider 'openrouter'", pos)
                pos = read_until(b"\x1b[?2026l", pos)
                os.write(master, b"/exit\n")
                proc.wait(timeout=10)
                assert proc.returncode == 0, (proc.returncode, bytes(transcript))
                assert b"sk-or-v1-pkce-secret" not in transcript
                assert "openrouter" in json.loads(auth_path.read_text())
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait(timeout=5)
                os.close(master)

        print("All v0.2.0 connectivity & extensibility E2E checks passed.")
    finally:
        with state.lock:
            for q in state.sse_queues:
                q.put(None)
        srv.shutdown()
        srv.server_close()


if __name__ == "__main__":
    main()
