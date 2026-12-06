#!/usr/bin/env python3
"""End-to-end verification for v1 protocol schemas, lightweight SDKs, and standalone native examples:
1. zpi-plugin-manifest.schema.json structural & manifest validation
2. zpi plugin init --ts typed scaffolding (zpi-plugin.d.ts + plugin.mts) + live run
3. @zpi/plugin-sdk (definePlugin/defineTool/defineCommand) live run
4. @zpi/rpc-sdk (promptAndWait + onApproval in --security secure)
5. packages/zpi-rpc-sdk-py (ZpiRpcClient + prompt_and_wait + on_approval in --security secure)
6. Standalone C native plugin example (examples/zpi-native-plugin/c) compile + live run
7. Standalone Zig native plugin example (examples/zpi-native-plugin/zig) compile + live run
"""
import http.server
import json
import os
import platform
import re
import shutil
import socketserver
import subprocess
import sys
import tempfile
import threading
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "packages" / "zpi-rpc-sdk-py"))

from zpi_rpc_sdk import ZpiRpcClient  # noqa: E402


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


def send_sse(handler, events):
    chunks = [f"data: {json.dumps(ev)}\n\n".encode("utf-8") for ev in events]
    chunks.append(b"data: [DONE]\n\n")
    payload = b"".join(chunks)
    handler.send_response(200)
    handler.send_header("Content-Type", "text/event-stream")
    handler.send_header("Content-Length", str(len(payload)))
    handler.send_header("Connection", "close")
    handler.end_headers()
    handler.wfile.write(payload)
    handler.wfile.flush()


def send_text(handler, text):
    send_sse(
        handler,
        [
            {"choices": [{"index": 0, "delta": {"content": text}, "finish_reason": None}]},
            {"choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
        ],
    )


def send_tool_call(handler, call_id, name, arguments):
    send_sse(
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
    for k in ("OPENAI_API_KEY", "ANTHROPIC_API_KEY", "GEMINI_API_KEY"):
        env.pop(k, None)
    return env


def test_manifest_schema():
    schema_path = ROOT / "docs" / "spec" / "zpi-plugin-manifest.schema.json"
    schema = json.loads(schema_path.read_text("utf-8"))
    assert schema["$schema"].startswith("https://json-schema.org/"), schema
    required = set(schema["required"])
    assert required == {"manifestVersion", "apiMajor", "id", "version", "entry"}, required
    props = schema["properties"]
    id_re = re.compile(props["id"]["pattern"])
    ver_re = re.compile(props["version"]["pattern"])
    entry_re = re.compile(props["entry"]["pattern"])
    entry_not_re = re.compile(props["entry"]["not"]["pattern"])

    for manifest_path in (
        ROOT / "examples" / "zpi-plugin" / "zpi-plugin.json",
        ROOT / "examples" / "zpi-memory-plugin" / "zpi-plugin.json",
    ):
        data = json.loads(manifest_path.read_text("utf-8"))
        assert set(data.keys()) == required, (manifest_path, data)
        assert data["manifestVersion"] == 1 and data["apiMajor"] == 1
        assert id_re.match(data["id"]), data
        assert ver_re.match(data["version"]), data
        assert entry_re.match(data["entry"]) and not entry_not_re.search(data["entry"]), data

    # Negative sanity checks
    assert not id_re.match("Bad_ID")
    assert entry_not_re.search("../escape.mjs")
    print("[PASS] test_manifest_schema")


def test_ts_plugin_init_and_sdk(zpi_bin: Path, tmp: Path):
    agent_dir = tmp / "agent_ts"
    home_dir = tmp / "home_ts"
    ws = tmp / "ws_ts"
    for d in (agent_dir, home_dir, ws):
        d.mkdir(parents=True, exist_ok=True)
    env = base_env(agent_dir, home_dir)

    # 1. `zpi plugin init --ts` emits zpi-plugin.d.ts + strongly typed plugin.mts (no `any`)
    plug_dir = tmp / "typed-plug"
    r = subprocess.run(
        [str(zpi_bin), "plugin", "init", str(plug_dir), "--id", "typed-plug", "--ts"],
        cwd=str(ws),
        env=env,
        capture_output=True,
        text=True,
        timeout=20,
    )
    assert r.returncode == 0, r.stderr
    assert (plug_dir / "zpi-plugin.d.ts").exists(), "zpi-plugin.d.ts missing"
    mts_src = (plug_dir / "plugin.mts").read_text("utf-8")
    assert "import type { PluginApi } from './zpi-plugin.d.ts'" in mts_src, mts_src
    assert ": any" not in mts_src, mts_src

    # 2. Plugin authored with `@zpi/plugin-sdk` (`definePlugin` / `defineTool`)
    sdk_plug_dir = tmp / "sdk-plug"
    sdk_plug_dir.mkdir(parents=True, exist_ok=True)
    sdk_uri = (ROOT / "packages" / "zpi-plugin-sdk" / "index.mjs").as_uri()
    (sdk_plug_dir / "zpi-plugin.json").write_text(
        json.dumps(
            {
                "manifestVersion": 1,
                "apiMajor": 1,
                "id": "sdk-plug",
                "version": "1.0.0",
                "entry": "./plugin.mjs",
            }
        ),
        encoding="utf-8",
    )
    (sdk_plug_dir / "plugin.mjs").write_text(
        f"""import {{ definePlugin, defineTool }} from '{sdk_uri}';
export default definePlugin((api) => {{
  api.tool(defineTool({{
    name: 'greet',
    description: 'Greet via @zpi/plugin-sdk',
    parameters: {{
      type: 'object',
      properties: {{ who: {{ type: 'string' }} }},
      required: ['who'],
      additionalProperties: false,
    }},
    run: ({{ who }}) => ({{ text: `SDK hello ${{who}}` }}),
  }}));
}});
""",
        encoding="utf-8",
    )

    def handler(h, body, idx):
        if idx == 1:
            names = [t["function"]["name"] for t in body.get("tools", [])]
            assert "zpi_typed-plug__ping" in names and "zpi_sdk-plug__greet" in names, names
            send_tool_call(h, "c1", "zpi_sdk-plug__greet", {"who": "Zpi"})
        else:
            tmsgs = [m for m in body["messages"] if m.get("role") == "tool"]
            assert any("SDK hello Zpi" in str(m.get("content", "")) for m in tmsgs), tmsgs
            send_text(h, "plugin-sdk-ok")

    server = ScriptedServer(handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        ep = f"http://127.0.0.1:{server.server_port}/v1/chat/completions"
        r = subprocess.run(
            [
                str(zpi_bin),
                "-p",
                "--no-session",
                "--plugin",
                str(plug_dir),
                "--plugin",
                str(sdk_plug_dir),
                "--provider",
                "openai",
                "--model",
                "gpt-test",
                "--endpoint",
                ep,
                "--api-key",
                "test",
                "run plugins",
            ],
            cwd=str(ws),
            env=env,
            capture_output=True,
            text=True,
            timeout=30,
        )
        assert r.returncode == 0, f"plugin SDK run failed: {r.stderr}\n{r.stdout}"
        assert "plugin-sdk-ok" in r.stdout, r.stdout
    finally:
        server.shutdown()
    print("[PASS] test_ts_plugin_init_and_sdk")


def test_ts_and_python_rpc_sdks(zpi_bin: Path, tmp: Path):
    agent_dir = tmp / "agent_rpc"
    home_dir = tmp / "home_rpc"
    ws = tmp / "ws_rpc"
    for d in (agent_dir, home_dir, ws):
        d.mkdir(parents=True, exist_ok=True)
    (ws / "note.txt").write_text("hello-from-note\n", encoding="utf-8")
    env = base_env(agent_dir, home_dir)

    def handler(h, body, idx):
        # Every odd request asks to read note.txt, every even request finishes with text
        if idx % 2 == 1:
            send_tool_call(h, f"call_{idx}", "read", {"path": "note.txt"})
        else:
            tmsgs = [m for m in body["messages"] if m.get("role") == "tool"]
            assert any("hello-from-note" in str(m.get("content", "")) for m in tmsgs), tmsgs
            send_text(h, f"turn-done-{idx}")

    server = ScriptedServer(handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        ep = f"http://127.0.0.1:{server.server_port}/v1/chat/completions"

        # 1. Node `@zpi/rpc-sdk` promptAndWait + onApproval in --security secure
        audit_ts = tmp / "audit-ts.jsonl"
        sdk_uri = (ROOT / "packages" / "zpi-rpc-sdk" / "index.mjs").as_uri()
        node_script = f"""
import assert from 'node:assert/strict';
import {{ ZpiRpcClient }} from '{sdk_uri}';

const client = new ZpiRpcClient({{
  binary: {json.dumps(str(zpi_bin))},
  args: [
    '--no-session', '--security', 'secure', '--sandbox', 'off',
    '--allow-capability', 'rpc.control',
    '--audit-log', {json.dumps(str(audit_ts))},
    '--provider', 'openai', '--model', 'gpt-test',
    '--endpoint', {json.dumps(ep)}, '--api-key', 'test',
  ],
  cwd: {json.dumps(str(ws))},
}});
const approvals = [];
await client.start();
client.onApproval((req) => {{
  approvals.push(req.capability);
  return 'allow_once';
}});
const res = await client.promptAndWait('read note');
assert(res.text.includes('turn-done-'), res.text);
assert(approvals.includes('filesystem.read'), approvals);
await client.close();
console.log('TS_RPC_SDK_OK');
"""
        r = subprocess.run(
            ["node", "--input-type=module", "-e", node_script],
            cwd=str(ws),
            env=env,
            capture_output=True,
            text=True,
            timeout=30,
        )
        assert r.returncode == 0, f"TS RPC SDK failed:\n{r.stdout}\n{r.stderr}"
        assert "TS_RPC_SDK_OK" in r.stdout, r.stdout

        # 2. Python `zpi-rpc-sdk-py` context manager + prompt_and_wait + on_approval in --security secure
        audit_py = tmp / "audit-py.jsonl"
        py_approvals = []
        with ZpiRpcClient(
            binary=zpi_bin,
            args=[
                "--no-session",
                "--security",
                "secure",
                "--sandbox",
                "off",
                "--allow-capability",
                "rpc.control",
                "--audit-log",
                str(audit_py),
                "--provider",
                "openai",
                "--model",
                "gpt-test",
                "--endpoint",
                ep,
                "--api-key",
                "test",
            ],
            cwd=ws,
            env=env,
        ) as client:
            client.on_approval(lambda req: (py_approvals.append(req["capability"]), "allow_once")[1])
            st = client.get_state()
            assert st["planMode"] is False
            client.set_plan_mode(True)
            assert client.get_state()["planMode"] is True
            client.set_plan_mode(False)
            res = client.prompt_and_wait("read note")
            assert "turn-done-" in res.text, res
            assert "filesystem.read" in py_approvals, py_approvals
            todos = client.get_todos()
            assert todos["todos"] == []
            subs = client.list_subagents()
            assert subs["subagents"] == []
    finally:
        server.shutdown()
    print("[PASS] test_ts_and_python_rpc_sdks")


def test_standalone_native_examples(zpi_bin: Path, tmp: Path):
    agent_dir = tmp / "agent_nat"
    home_dir = tmp / "home_nat"
    ws = tmp / "ws_nat"
    for d in (agent_dir, home_dir, ws):
        d.mkdir(parents=True, exist_ok=True)
    env = base_env(agent_dir, home_dir)
    ext = "dylib" if platform.system() == "Darwin" else "so"

    # 1. Compile C example standalone using only `include/`
    c_out = tmp / f"libzpi-native-hello.{ext}"
    c_src = ROOT / "examples" / "zpi-native-plugin" / "c" / "hello_plugin.c"
    cc = os.environ.get("CC", "cc")
    r = subprocess.run(
        [cc, "-std=c11", "-O2", "-Wall", "-Wextra", "-Werror", "-shared", "-fPIC", f"-I{ROOT / 'include'}", str(c_src), "-o", str(c_out)],
        capture_output=True,
        text=True,
        timeout=30,
    )
    assert r.returncode == 0, f"C native plugin build failed: {r.stderr}"

    # 2. Compile Zig example standalone (in an isolated temp copy so repo stays clean)
    zig_copy = tmp / "zig-native-example"
    shutil.copytree(ROOT / "examples" / "zpi-native-plugin" / "zig", zig_copy)
    r = subprocess.run(["zig", "build"], cwd=str(zig_copy), capture_output=True, text=True, timeout=60)
    assert r.returncode == 0, f"Zig native plugin build failed:\n{r.stdout}\n{r.stderr}"
    zig_out = zig_copy / "zig-out" / "lib" / f"libzpi-native-zig-hello.{ext}"
    assert zig_out.exists(), f"missing {zig_out}"

    # 3. Load BOTH standalone native plugins into Zpi and call both tools
    def handler(h, body, idx):
        if idx == 1:
            names = [t["function"]["name"] for t in body.get("tools", [])]
            assert "native_hello" in names and "native_zig_hello" in names, names
            send_tool_call(h, "nat_c", "native_hello", {"name": "Ada"})
        elif idx == 2:
            tmsgs = [m for m in body["messages"] if m.get("role") == "tool"]
            assert any("Hello from C native plugin, Ada!" in str(m.get("content", "")) for m in tmsgs), tmsgs
            send_tool_call(h, "nat_z", "native_zig_hello", {"name": "Grace"})
        else:
            tmsgs = [m for m in body["messages"] if m.get("role") == "tool"]
            assert any("Hello from Zig native plugin, Grace!" in str(m.get("content", "")) for m in tmsgs), tmsgs
            send_text(h, "native-examples-ok")

    server = ScriptedServer(handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        ep = f"http://127.0.0.1:{server.server_port}/v1/chat/completions"
        r = subprocess.run(
            [
                str(zpi_bin),
                "-p",
                "--no-session",
                "--native-plugin",
                str(c_out),
                "--native-plugin",
                str(zig_out),
                "--provider",
                "openai",
                "--model",
                "gpt-test",
                "--endpoint",
                ep,
                "--api-key",
                "test",
                "greet both",
            ],
            cwd=str(ws),
            env=env,
            capture_output=True,
            text=True,
            timeout=30,
        )
        assert r.returncode == 0, f"native examples run failed:\n{r.stderr}\n{r.stdout}"
        assert "native-examples-ok" in r.stdout, r.stdout
    finally:
        server.shutdown()
    print("[PASS] test_standalone_native_examples")


def test_completion_sessions_and_doctor(zpi_bin: Path, tmp: Path):
    agent_dir = tmp / "agent_cli_v030"
    home_dir = tmp / "home_cli_v030"
    ws = tmp / "ws_cli_v030"
    for d in (agent_dir, home_dir, ws):
        d.mkdir(parents=True, exist_ok=True)
    env = base_env(agent_dir, home_dir)

    # 1. `zpi completion bash|zsh|fish`
    for sh, marker in (
        ("bash", "complete -F _zpi_completions zpi"),
        ("zsh", "compdef _zpi zpi"),
        ("fish", "complete -c zpi"),
    ):
        r = subprocess.run([str(zpi_bin), "completion", sh], cwd=str(ws), env=env, capture_output=True, text=True, timeout=15)
        assert r.returncode == 0 and marker in r.stdout, (sh, r.returncode, r.stderr)

    # 2. `zpi doctor` reports plugins, hooks, and v0.3.0
    r = subprocess.run([str(zpi_bin), "doctor"], cwd=str(ws), env=env, capture_output=True, text=True, timeout=15)
    assert r.returncode == 0, r.stderr
    assert "zpi doctor 0.3.0" in r.stdout, r.stdout
    assert "plugins:" in r.stdout and "hooks:" in r.stdout, r.stdout

    # 3. `zpi sessions list` and `zpi sessions export`
    sess_dir = tmp / "sessions_v030"
    sess_dir.mkdir(parents=True, exist_ok=True)
    sess_file = sess_dir / "demo.jsonl"

    def handler(h, body, idx):
        send_text(h, "hello-session-export")

    server = ScriptedServer(handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        ep = f"http://127.0.0.1:{server.server_port}/v1/chat/completions"
        r = subprocess.run(
            [str(zpi_bin), "-p", "--session", str(sess_file), "--provider", "openai", "--model", "gpt-test", "--endpoint", ep, "--api-key", "test", "hello export"],
            cwd=str(ws),
            env=env,
            capture_output=True,
            text=True,
            timeout=20,
        )
        assert r.returncode == 0, r.stderr
    finally:
        server.shutdown()

    r = subprocess.run([str(zpi_bin), "sessions", "list", "--session-dir", str(sess_dir)], cwd=str(ws), env=env, capture_output=True, text=True, timeout=15)
    assert r.returncode == 0 and "demo.jsonl" in r.stdout, (r.stdout, r.stderr)

    export_md = tmp / "exported-cli.md"
    r = subprocess.run([str(zpi_bin), "sessions", "export", str(sess_file), str(export_md)], cwd=str(ws), env=env, capture_output=True, text=True, timeout=15)
    assert r.returncode == 0 and export_md.exists(), (r.stdout, r.stderr)
    md_text = export_md.read_text("utf-8")
    assert "hello export" in md_text and "hello-session-export" in md_text, md_text
    print("[PASS] test_completion_sessions_and_doctor")


def main():
    zpi_bin = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else ROOT / "zig-out" / "bin" / "zpi"
    assert zpi_bin.exists(), f"zpi binary not found at {zpi_bin}"
    test_manifest_schema()
    with tempfile.TemporaryDirectory(prefix="zpi-sdk-e2e-") as td:
        tmp = Path(td)
        test_ts_plugin_init_and_sdk(zpi_bin, tmp)
        test_ts_and_python_rpc_sdks(zpi_bin, tmp)
        test_standalone_native_examples(zpi_bin, tmp)
        test_completion_sessions_and_doctor(zpi_bin, tmp)
    print("All protocol schema, SDK, and standalone native example checks passed.")


if __name__ == "__main__":
    main()
