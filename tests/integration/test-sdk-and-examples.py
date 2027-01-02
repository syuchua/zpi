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
import hashlib
import http.server
import json
import os
import platform
import re
import shutil
import socketserver
import subprocess
import sys
import tarfile
import tempfile
import threading
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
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
    assert required == {"manifestVersion", "apiMajor", "id", "version"}, required
    props = schema["properties"]
    assert set(props["runtime"]["enum"]) == {"node", "executable"}, props["runtime"]
    assert "entries" in props and "darwin-arm64" in props["entries"]["properties"], props
    id_re = re.compile(props["id"]["pattern"])
    ver_re = re.compile(props["version"]["pattern"])
    node_entry_re = re.compile(schema["allOf"][0]["else"]["properties"]["entry"]["pattern"])
    entry_not_re = re.compile(props["entry"]["not"]["pattern"])

    for manifest_path in (
        ROOT / "examples" / "zpi-plugin" / "zpi-plugin.json",
        ROOT / "examples" / "zpi-memory-plugin" / "zpi-plugin.json",
    ):
        data = json.loads(manifest_path.read_text("utf-8"))
        assert required.issubset(set(data.keys())) and "entry" in data, (manifest_path, data)
        assert data["manifestVersion"] == 1 and data["apiMajor"] == 1
        assert id_re.match(data["id"]), data
        assert ver_re.match(data["version"]), data
        assert node_entry_re.match(data["entry"]) and not entry_not_re.search(data["entry"]), data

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

    expected_version = subprocess.check_output([zpi_bin, "--version"], text=True).strip().removeprefix("zpi ")
    command = "zpi-nightly" if "-nightly." in expected_version else "zpi"
    # 1. `zpi completion bash|zsh|fish`
    for sh, marker in (
        ("bash", f"complete -F _zpi_completions {command}\n"),
        ("zsh", f"compdef _zpi {command}\n"),
        ("fish", f"complete -c {command} "),
    ):
        r = subprocess.run([str(zpi_bin), "completion", sh], cwd=str(ws), env=env, capture_output=True, text=True, timeout=15)
        assert r.returncode == 0 and marker in r.stdout, (sh, r.returncode, r.stderr)

    # 2. `zpi doctor` reports plugins, hooks, and the build.zig.zon version
    zon_match = re.search(r'\.version\s*=\s*"([^"]+)"', (ROOT / "build.zig.zon").read_text(encoding="utf-8"))
    assert zon_match, "could not parse version from build.zig.zon"
    if not re.fullmatch(r"\d+\.\d+\.\d+-(nightly|pr)\.\d+\.\d+\.g[0-9a-f]{12}", expected_version):
        assert expected_version == zon_match.group(1), expected_version
    r = subprocess.run([str(zpi_bin), "doctor"], cwd=str(ws), env=env, capture_output=True, text=True, timeout=15)
    assert r.returncode == 0, r.stderr
    assert f"zpi doctor {expected_version}" in r.stdout, r.stdout
    assert "plugins:" in r.stdout and "hooks:" in r.stdout, r.stdout

    # 2b. `zpi sessions --help` and `zpi doctor --help` print real subcommand help (P4)
    for argv, expected_marker in (
        (["sessions", "--help"], f"{command} sessions export <session.jsonl>"),
        (["sessions", "list", "--help"], "Maximum number of sessions"),
        (["sessions", "export", "--help"], "Export a Zpi JSONL session transcript"),
        (["doctor", "--help"], f"{command} doctor [options]"),
    ):
        rh = subprocess.run([str(zpi_bin)] + argv, cwd=str(ws), env=env, capture_output=True, text=True, timeout=15)
        assert rh.returncode == 0, (argv, rh.returncode, rh.stderr)
        assert expected_marker in rh.stdout, (argv, rh.stdout)
        assert "Interactive full-screen terminal UI" not in rh.stdout, (argv, rh.stdout)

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


def test_v031_p0_to_p4(zpi_bin: Path, tmp: Path):
    agent_dir = tmp / "agent_v031"
    home_dir = tmp / "home_v031"
    ws = tmp / "ws_v031"
    other_ws = tmp / "other_ws_v031"
    for d in (agent_dir, home_dir, ws, other_ws):
        d.mkdir(parents=True, exist_ok=True)
    env = base_env(agent_dir, home_dir)

    # --- P2: `plugin add` persists canonical manifest path for custom filenames + relative paths ---
    plug_dir = ws / "rel-plug"
    plug_dir.mkdir(parents=True, exist_ok=True)
    marker = other_ws / "lazy-setup-runs.log"
    (plug_dir / "lazy.mjs").write_text(
        f"""import {{ appendFileSync }} from 'node:fs';
export default function setup(api) {{
  appendFileSync({json.dumps(str(marker))}, 'setup\\n');
  api.tool({{
    name: 'ping',
    description: 'Ping lazily',
    parameters: {{
      type: 'object',
      properties: {{ msg: {{ type: 'string' }} }},
      required: ['msg'],
      additionalProperties: false,
    }},
    run: ({{ msg }}) => ({{ text: `lazy-pong:${{msg}}` }}),
  }});
}}
""",
        encoding="utf-8",
    )
    (plug_dir / "custom-manifest.json").write_text(
        json.dumps({
            "manifestVersion": 1,
            "apiMajor": 1,
            "id": "lazy-plug",
            "version": "1.0.0",
            "entry": "./lazy.mjs",
        }),
        encoding="utf-8",
    )
    r = subprocess.run([str(zpi_bin), "plugin", "add", "./rel-plug/custom-manifest.json"], cwd=str(ws), env=env, capture_output=True, text=True, timeout=15)
    assert r.returncode == 0, f"plugin add custom manifest failed: {r.stderr}"
    settings_data = json.loads((agent_dir / "settings.json").read_text("utf-8"))
    assert len(settings_data["plugins"]) == 1, settings_data
    stored = settings_data["plugins"][0]
    assert stored.endswith("/custom-manifest.json") and os.path.isabs(stored), stored

    # Listing from a completely different working directory still resolves the persisted custom manifest.
    r = subprocess.run([str(zpi_bin), "plugin", "list"], cwd=str(other_ws), env=env, capture_output=True, text=True, timeout=15)
    assert r.returncode == 0 and "lazy-plug" in r.stdout and "custom-manifest.json" in r.stdout, (r.stdout, r.stderr)

    # --- P0: On-demand (lazy) plugin worker startup ---
    call_tool_next = {"flag": False}

    def handler(h, body, idx):
        tool_names = [t["function"]["name"] for t in body.get("tools", [])]
        if call_tool_next["flag"]:
            if not any(m.get("role") == "tool" for m in body["messages"]):
                assert "zpi_lazy-plug__ping" in tool_names, tool_names
                send_tool_call(h, "call_lazy", "zpi_lazy-plug__ping", {"msg": "awake"})
            else:
                assert any("lazy-pong:awake" in str(m.get("content", "")) for m in body["messages"] if m.get("role") == "tool")
                send_text(h, "lazy-tool-ok")
        else:
            send_text(h, "no-tool-ok")

    server = ScriptedServer(handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        ep = f"http://127.0.0.1:{server.server_port}/v1/chat/completions"
        # Run 1 (cache miss): warms plugin-cache.json -> setup runs once.
        r1 = subprocess.run(
            [str(zpi_bin), "-p", "--no-session", "--provider", "openai", "--model", "gpt-test", "--endpoint", ep, "--api-key", "test", "warm"],
            cwd=str(other_ws),
            env=env,
            capture_output=True,
            text=True,
            timeout=20,
        )
        assert r1.returncode == 0 and "no-tool-ok" in r1.stdout, (r1.stdout, r1.stderr)
        assert (agent_dir / "plugin-cache.json").exists(), "plugin-cache.json was not created"
        runs_after_warm = len(marker.read_text("utf-8").splitlines())
        assert runs_after_warm == 1, runs_after_warm

        # Run 2 (cache hit, tool NOT called): 0 Node workers should spawn!
        r2 = subprocess.run(
            [str(zpi_bin), "-p", "--no-session", "--provider", "openai", "--model", "gpt-test", "--endpoint", ep, "--api-key", "test", "plain"],
            cwd=str(other_ws),
            env=env,
            capture_output=True,
            text=True,
            timeout=20,
        )
        assert r2.returncode == 0 and "no-tool-ok" in r2.stdout, (r2.stdout, r2.stderr)
        runs_after_idle = len(marker.read_text("utf-8").splitlines())
        assert runs_after_idle == 1, f"lazy plugin worker spawned unnecessarily! runs={runs_after_idle}"

        # Run 3 (cache hit, tool IS called): worker spawns lazily on demand!
        call_tool_next["flag"] = True
        r3 = subprocess.run(
            [str(zpi_bin), "-p", "--no-session", "--provider", "openai", "--model", "gpt-test", "--endpoint", ep, "--api-key", "test", "call ping"],
            cwd=str(other_ws),
            env=env,
            capture_output=True,
            text=True,
            timeout=20,
        )
        assert r3.returncode == 0 and "lazy-tool-ok" in r3.stdout, (r3.stdout, r3.stderr)
        runs_after_call = len(marker.read_text("utf-8").splitlines())
        assert runs_after_call == 2, f"expected on-demand worker start; runs={runs_after_call}"

        # Run 4 (`--no-plugins`): tool is omitted from provider declaration.
        call_tool_next["flag"] = False
        r4 = subprocess.run(
            [str(zpi_bin), "-p", "--no-session", "--no-plugins", "--provider", "openai", "--model", "gpt-test", "--endpoint", ep, "--api-key", "test", "no plugins"],
            cwd=str(other_ws),
            env=env,
            capture_output=True,
            text=True,
            timeout=20,
        )
        assert r4.returncode == 0 and "no-tool-ok" in r4.stdout, (r4.stdout, r4.stderr)
        last_tools = [t["function"]["name"] for t in server.requests[-1].get("tools", [])]
        assert "zpi_lazy-plug__ping" not in last_tools, last_tools
    finally:
        server.shutdown()

    # Remove custom manifest cleanly by path
    r = subprocess.run([str(zpi_bin), "plugin", "remove", str(plug_dir / "custom-manifest.json")], cwd=str(other_ws), env=env, capture_output=True, text=True, timeout=15)
    assert r.returncode == 0, r.stderr

    # --- P1: Local `--model` / credential preflight validation ---
    r_bad_prov = subprocess.run(
        [str(zpi_bin), "-p", "--no-session", "--model", "unknown-vendor/foo-1", "hi"],
        cwd=str(ws),
        env=env,
        capture_output=True,
        text=True,
        timeout=10,
    )
    assert r_bad_prov.returncode == 2 and "ProviderNotConfigured" in r_bad_prov.stderr, (r_bad_prov.returncode, r_bad_prov.stderr)

    r_bad_model = subprocess.run(
        [str(zpi_bin), "-p", "--no-session", "--provider", "openai", "--model", "bad model", "hi"],
        cwd=str(ws),
        env=env,
        capture_output=True,
        text=True,
        timeout=10,
    )
    assert r_bad_model.returncode == 2 and "InvalidModel" in r_bad_model.stderr, (r_bad_model.returncode, r_bad_model.stderr)

    audit_file = tmp / "p1-secure-audit.jsonl"
    r_sec_nocred = subprocess.run(
        [str(zpi_bin), "-p", "--no-session", "--security", "secure", "--audit-log", str(audit_file), "--provider", "anthropic", "--model", "claude-sonnet-4-5", "hi"],
        cwd=str(ws),
        env=env,
        capture_output=True,
        text=True,
        timeout=10,
    )
    assert r_sec_nocred.returncode == 2 and "MissingProviderCredential" in r_sec_nocred.stderr, (r_sec_nocred.returncode, r_sec_nocred.stderr)

    # --- P3: Extension load fast-fail path ---
    fake_sdk = tmp / "fake-sdk"
    fake_sdk.mkdir(parents=True, exist_ok=True)
    # Missing package.json in --pi-sdk fails fast with InvalidExtensionConfig
    ext_file = tmp / "sample-ext.ts"
    ext_file.write_text("export default () => {};\n", encoding="utf-8")
    r_ext_sdk = subprocess.run(
        [str(zpi_bin), "-p", "--no-session", "--provider", "openai", "--endpoint", "http://127.0.0.1:1/v1", "--api-key", "k", "--pi-sdk", str(fake_sdk), "-e", str(ext_file), "hi"],
        cwd=str(ws),
        env=env,
        capture_output=True,
        text=True,
        timeout=10,
    )
    assert r_ext_sdk.returncode == 2 and "InvalidExtensionConfig" in r_ext_sdk.stderr, (r_ext_sdk.returncode, r_ext_sdk.stderr)

    # Valid SDK dir + missing extension file fails fast with InvalidExtensionPaths
    (fake_sdk / "package.json").write_text('{"name":"@earendil-works/pi-coding-agent","version":"1.6.0"}', encoding="utf-8")
    r_ext_missing = subprocess.run(
        [str(zpi_bin), "-p", "--no-session", "--provider", "openai", "--endpoint", "http://127.0.0.1:1/v1", "--api-key", "k", "--pi-sdk", str(fake_sdk), "-e", str(tmp / "does-not-exist.ts"), "hi"],
        cwd=str(ws),
        env=env,
        capture_output=True,
        text=True,
        timeout=10,
    )
    assert r_ext_missing.returncode == 2 and "InvalidExtensionPaths" in r_ext_missing.stderr, (r_ext_missing.returncode, r_ext_missing.stderr)

    # Host script that exits immediately fails fast with ExtensionHostDisconnected (never SIGPIPE 141)
    bad_host = tmp / "bad-ts-host.mjs"
    bad_host.write_text("process.exit(1);\n", encoding="utf-8")
    r_ext_crash = subprocess.run(
        [str(zpi_bin), "-p", "--no-session", "--provider", "openai", "--endpoint", "http://127.0.0.1:1/v1", "--api-key", "k", "--pi-sdk", str(fake_sdk), "--extension-host", str(bad_host), "-e", str(ext_file), "hi"],
        cwd=str(ws),
        env=env,
        capture_output=True,
        text=True,
        timeout=10,
    )
    assert r_ext_crash.returncode == 1 and "ExtensionHostDisconnected" in r_ext_crash.stderr, (r_ext_crash.returncode, r_ext_crash.stderr)

    print("[PASS] test_v031_p0_to_p4")


def test_v032_harness_features(zpi_bin: Path, tmp: Path):
    agent_dir = tmp / "agent_v032"
    home_dir = tmp / "home_v032"
    ws = tmp / "ws_v032"
    for d in (agent_dir, home_dir, ws):
        d.mkdir(parents=True, exist_ok=True)
    env = base_env(agent_dir, home_dir)

    # --- 1. `zpi plugin install` from local git repo (`file://...`) with `--subdir` + context_snippet + tool_result appendNote ---
    repo_dir = tmp / "plugins-repo"
    sub_plug = repo_dir / "plugins" / "lsp-mem-demo"
    sub_plug.mkdir(parents=True, exist_ok=True)
    (sub_plug / "zpi-plugin.json").write_text(
        json.dumps({
            "manifestVersion": 1,
            "apiMajor": 1,
            "id": "lsp-mem",
            "version": "0.1.0",
            "entry": "./plugin.mjs",
        }),
        encoding="utf-8",
    )
    (sub_plug / "plugin.mjs").write_text(
        """export default function setup(api) {
  api.on('context_snippet', ({ reason }) => ({
    text: `Remembered project rule (${reason}): always use zig fmt.`,
  }));
  api.on('tool_result', ({ tool, path }) => {
    if (tool === 'write' && path) {
      return { appendNote: `LSP diagnostic for ${path}: 0 errors, 1 hint` };
    }
    return null;
  });
}
""",
        encoding="utf-8",
    )
    subprocess.run(["git", "init", "-q"], cwd=str(repo_dir), check=True)
    subprocess.run(["git", "config", "user.email", "ci@zpi.invalid"], cwd=str(repo_dir), check=True)
    subprocess.run(["git", "config", "user.name", "Zpi CI"], cwd=str(repo_dir), check=True)
    subprocess.run(["git", "add", "."], cwd=str(repo_dir), check=True)
    subprocess.run(["git", "commit", "-q", "-m", "init plugin"], cwd=str(repo_dir), check=True)

    r_inst = subprocess.run(
        [str(zpi_bin), "plugin", "install", f"file://{repo_dir}", "--subdir", "plugins/lsp-mem-demo"],
        cwd=str(ws),
        env=env,
        capture_output=True,
        text=True,
        timeout=20,
    )
    assert r_inst.returncode == 0, f"plugin install failed: {r_inst.stderr}\n{r_inst.stdout}"
    assert "Installed plugin 'lsp-mem'" in r_inst.stdout, r_inst.stdout
    managed_dir = agent_dir / "plugins" / "lsp-mem"
    assert (managed_dir / "zpi-plugin.json").exists(), managed_dir

    # Verify context_snippet injection + tool_result appendNote reach the model!
    def plugin_loop_handler(h, body, idx):
        sys_text = "\n".join(str(m.get("content", "")) for m in body["messages"] if m.get("role") == "system")
        assert '<plugin-context id="lsp-mem">' in sys_text, sys_text
        assert "Remembered project rule (startup): always use zig fmt." in sys_text, sys_text
        if idx == 1:
            send_tool_call(h, "call_w", "write", {"path": "demo.zig", "content": "pub fn main() void {}\n"})
        else:
            tool_msgs = [str(m.get("content", "")) for m in body["messages"] if m.get("role") == "tool"]
            assert any("[plugin:lsp-mem note]" in t and "LSP diagnostic for demo.zig: 0 errors, 1 hint" in t for t in tool_msgs), tool_msgs
            send_text(h, "plugin-hooks-v032-ok")

    server = ScriptedServer(plugin_loop_handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        ep = f"http://127.0.0.1:{server.server_port}/v1/chat/completions"
        r_run = subprocess.run(
            [str(zpi_bin), "-p", "--no-session", "--provider", "openai", "--model", "gpt-test", "--endpoint", ep, "--api-key", "test", "write demo.zig"],
            cwd=str(ws),
            env=env,
            capture_output=True,
            text=True,
            timeout=20,
        )
        assert r_run.returncode == 0 and "plugin-hooks-v032-ok" in r_run.stdout, (r_run.stdout, r_run.stderr)
    finally:
        server.shutdown()

    # Remove with `--purge` deletes managed directory cleanly
    r_rm = subprocess.run([str(zpi_bin), "plugin", "remove", "lsp-mem", "--purge"], cwd=str(ws), env=env, capture_output=True, text=True, timeout=15)
    assert r_rm.returncode == 0 and not managed_dir.exists(), (r_rm.stdout, r_rm.stderr)

    # --- 2. Observation masking folds bulky old tool_results while keeping persisted session intact ---
    settings_path = agent_dir / "settings.json"
    sdata = json.loads(settings_path.read_text("utf-8")) if settings_path.exists() else {}
    sdata["observationMasking"] = {
        "enabled": True,
        "keepRecentToolResults": 1,
        "batchStep": 1,
        "minTotalToolBytes": 2048,
        "minEntryBytes": 512,
    }
    settings_path.write_text(json.dumps(sdata, indent=2), encoding="utf-8")
    (ws / "big1.txt").write_text("HEADER_ONE\n" + ("A" * 2500) + "\n", encoding="utf-8")
    (ws / "big2.txt").write_text("HEADER_TWO\n" + ("B" * 2500) + "\n", encoding="utf-8")
    mask_sess = tmp / "mask-session.jsonl"

    def mask_handler(h, body, idx):
        if idx == 1:
            send_tool_call(h, "call_r1", "read", {"path": "big1.txt"})
        elif idx == 2:
            send_tool_call(h, "call_r2", "read", {"path": "big2.txt"})
        else:
            tool_msgs = [str(m.get("content", "")) for m in body["messages"] if m.get("role") == "tool"]
            assert len(tool_msgs) == 2, len(tool_msgs)
            # First tool result should be masked in outbound payload, second kept full
            assert "[earlier tool_result omitted: read" in tool_msgs[0], tool_msgs[0][:200]
            assert "A" * 1000 not in tool_msgs[0], "first tool output was not masked"
            assert "B" * 2000 in tool_msgs[1], "recent tool output should remain unmasked"
            send_text(h, "observation-mask-ok")

    server2 = ScriptedServer(mask_handler)
    threading.Thread(target=server2.serve_forever, daemon=True).start()
    try:
        ep = f"http://127.0.0.1:{server2.server_port}/v1/chat/completions"
        r_mask = subprocess.run(
            [str(zpi_bin), "-p", "--session", str(mask_sess), "--provider", "openai", "--model", "gpt-test", "--endpoint", ep, "--api-key", "test", "read both"],
            cwd=str(ws),
            env=env,
            capture_output=True,
            text=True,
            timeout=20,
        )
        assert r_mask.returncode == 0 and "observation-mask-ok" in r_mask.stdout, (r_mask.stdout, r_mask.stderr)
        # Persisted session JSONL MUST still contain full unmasked big1.txt output!
        assert "A" * 2000 in mask_sess.read_text("utf-8"), "persisted session must remain unmasked"
    finally:
        server2.shutdown()

    # --- 3. `--output-schema` structured output with self-repair and strict rejection ---
    schema_file = tmp / "result.schema.json"
    schema_file.write_text(
        json.dumps({
            "type": "object",
            "properties": {
                "ok": {"type": "boolean"},
                "summary": {"type": "string"},
            },
            "required": ["ok", "summary"],
            "additionalProperties": False,
        }),
        encoding="utf-8",
    )

    def schema_repair_handler(h, body, idx):
        if idx == 1:
            # First reply violates schema -> should trigger self-repair without printing garbage to stdout
            send_text(h, "Sorry, here is plain text instead of JSON.")
        else:
            send_text(h, '```json\n{"ok":true,"summary":"repaired"}\n```')

    server3 = ScriptedServer(schema_repair_handler)
    threading.Thread(target=server3.serve_forever, daemon=True).start()
    try:
        ep = f"http://127.0.0.1:{server3.server_port}/v1/chat/completions"
        r_so = subprocess.run(
            [str(zpi_bin), "-p", "--no-session", "--no-tools", "--output-schema", str(schema_file), "--provider", "openai", "--model", "gpt-test", "--endpoint", ep, "--api-key", "test", "summarize"],
            cwd=str(ws),
            env=env,
            capture_output=True,
            text=True,
            timeout=20,
        )
        assert r_so.returncode == 0, (r_so.returncode, r_so.stderr, r_so.stdout)
        parsed_out = json.loads(r_so.stdout.strip())
        assert parsed_out == {"ok": True, "summary": "repaired"}, parsed_out
    finally:
        server3.shutdown()

    # Invalid schema file fails fast locally with InvalidOutputSchema (exit 2)
    bad_schema = tmp / "bad.schema.json"
    bad_schema.write_text('{"type":"object","unsupportedKeyword":123}', encoding="utf-8")
    r_bad_schema = subprocess.run(
        [str(zpi_bin), "-p", "--no-session", "--output-schema", str(bad_schema), "--provider", "openai", "--endpoint", "http://127.0.0.1:1/v1", "--api-key", "k", "hi"],
        cwd=str(ws),
        env=env,
        capture_output=True,
        text=True,
        timeout=10,
    )
    assert r_bad_schema.returncode == 2 and "InvalidOutputSchema" in r_bad_schema.stderr, (r_bad_schema.returncode, r_bad_schema.stderr)

    print("[PASS] test_v032_harness_features")


def test_executable_worker_plugin(zpi_bin: Path, tmp: Path):
    """Verify native executable worker plugins (`runtime: "executable"`) run with ZERO Node.js on PATH."""
    agent_dir = tmp / "agent_exec"
    home_dir = tmp / "home_exec"
    ws = tmp / "ws_exec"
    src_plug = tmp / "src_exec_plug"
    for d in (agent_dir, home_dir, ws, src_plug / "bin"):
        d.mkdir(parents=True, exist_ok=True)

    sys_name = platform.system().lower()
    mach = platform.machine().lower()
    os_key = "darwin" if sys_name == "darwin" else "linux"
    arch_key = "arm64" if mach in ("arm64", "aarch64") else "x64"
    plat_key = f"{os_key}-{arch_key}"

    worker_bin = src_plug / "bin" / "binplug-worker"
    worker_bin.write_text(
        f"#!{sys.executable}\n"
        "import json, sys\n"
        "assert len(sys.argv) == 3 and sys.argv[1] == '--worker', sys.argv\n"
        "plugin_id = sys.argv[2]\n"
        "CAPS = ['tools', 'commands', 'session_hooks', 'cancel', 'progress']\n"
        "def send(obj):\n"
        "    sys.stdout.write(json.dumps(obj) + '\\n')\n"
        "    sys.stdout.flush()\n"
        "send({'type':'hello','protocolMajor':1,'protocolMinor':0,'pluginId':plugin_id,'pluginApiMajor':1,'capabilities':CAPS,'requires':CAPS})\n"
        "ack = json.loads(sys.stdin.readline())\n"
        "assert ack.get('type') == 'hello_ok'\n"
        "for line in sys.stdin:\n"
        "    if not line.strip(): continue\n"
        "    req = json.loads(line)\n"
        "    if req.get('type') != 'request': continue\n"
        "    rid, op, p = req['id'], req['op'], req.get('payload', {})\n"
        "    if op == 'setup':\n"
        "        send({'type':'response','id':rid,'ok':True,'result':{\n"
        "            'tools':[{'name':'ping','description':'Native worker ping','parameters':{'type':'object','properties':{'msg':{'type':'string'}},'required':['msg'],'additionalProperties':False}}],\n"
        "            'commands':[{'name':'info','description':'Native worker info'}],\n"
        "            'hooks':['context_snippet','tool_result']\n"
        "        }})\n"
        "    elif op == 'context_snippet':\n"
        "        send({'type':'response','id':rid,'ok':True,'result':{'text':'NATIVE_EXEC_CONTEXT_SNIPPET'}})\n"
        "    elif op == 'tool_execute':\n"
        "        send({'type':'response','id':rid,'ok':True,'result':{'text':f\"pong:{p['arguments']['msg']}\"}})\n"
        "    elif op == 'tool_result':\n"
        "        note = f\"NATIVE_NOTE:{p.get('path','')}\" if p.get('tool') == 'write' else None\n"
        "        send({'type':'response','id':rid,'ok':True,'result':{'appendNote':note} if note else None})\n"
        "    elif op == 'dispose':\n"
        "        send({'type':'response','id':rid,'ok':True,'result':None})\n"
        "        break\n"
        "    else:\n"
        "        send({'type':'response','id':rid,'ok':True,'result':None})\n",
        encoding="utf-8",
    )
    os.chmod(worker_bin, 0o755)
    (src_plug / "zpi-plugin.json").write_text(
        json.dumps({
            "manifestVersion": 1,
            "apiMajor": 1,
            "id": "binplug",
            "version": "0.1.0",
            "runtime": "executable",
            "entries": {plat_key: "./bin/binplug-worker"},
        }) + "\n",
        encoding="utf-8",
    )

    env = base_env(agent_dir, home_dir)
    # 1. `zpi plugin install` preserves +x bit and registers executable worker
    r_inst = subprocess.run([str(zpi_bin), "plugin", "install", str(src_plug)], cwd=str(ws), env=env, capture_output=True, text=True, timeout=15)
    assert r_inst.returncode == 0, (r_inst.stdout, r_inst.stderr)
    installed_bin = agent_dir / "plugins" / "binplug" / "bin" / "binplug-worker"
    assert installed_bin.exists() and os.access(installed_bin, os.X_OK), installed_bin

    r_list = subprocess.run([str(zpi_bin), "plugin", "list"], cwd=str(ws), env=env, capture_output=True, text=True, timeout=15)
    assert r_list.returncode == 0 and "runtime=executable" in r_list.stdout, r_list.stdout

    # 2. Execute end-to-end with EMPTY PATH (no Node.js available!)
    no_node_env = dict(env)
    no_node_env["PATH"] = ""

    def exec_worker_handler(h, body, idx):
        if idx == 1:
            send_tool_call(h, "c1", "zpi_binplug__ping", {"msg": "zero-node"})
        elif idx == 2:
            send_tool_call(h, "c2", "write", {"path": "hello.txt", "content": "hi\n"})
        else:
            send_text(h, "all native worker hooks worked")

    server = ScriptedServer(exec_worker_handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        ep = f"http://127.0.0.1:{server.server_port}/v1/chat/completions"
        r = subprocess.run(
            [
                str(zpi_bin), "-p", "--no-session",
                "--provider", "openai",
                "--endpoint", ep,
                "--model", "gpt-4o-mini",
                "--api-key", "sk-test",
                "run native worker",
            ],
            cwd=str(ws),
            env=no_node_env,
            capture_output=True,
            text=True,
            timeout=20,
        )
        assert r.returncode == 0, (r.returncode, r.stderr, r.stdout)
        assert "all native worker hooks worked" in r.stdout, r.stdout
        assert len(server.requests) == 3, len(server.requests)
        sys_text = "\n".join(str(m.get("content", "")) for m in server.requests[0]["messages"] if m.get("role") == "system")
        assert '<plugin-context id="binplug">' in sys_text and "NATIVE_EXEC_CONTEXT_SNIPPET" in sys_text, sys_text
        tool_msgs = [str(m.get("content", "")) for m in server.requests[2]["messages"] if m.get("role") == "tool"]
        assert any("pong:zero-node" in t for t in tool_msgs), tool_msgs
        assert any("NATIVE_NOTE:hello.txt" in t for t in tool_msgs), tool_msgs
    finally:
        server.shutdown()

    print("[PASS] test_executable_worker_plugin")


def test_v034_downloads_zig_init_and_self_update(zpi_bin: Path, tmp: Path):
    """Verify v0.3.4: executable downloads+SHA256, plugin init --zig, plugin update, and zpi update [--plugins]."""
    agent_dir = tmp / "agent_v034"
    home_dir = tmp / "home_v034"
    ws = tmp / "ws_v034"
    for d in (agent_dir, home_dir, ws):
        d.mkdir(parents=True, exist_ok=True)
    env = base_env(agent_dir, home_dir)

    sys_name = platform.system().lower()
    mach = platform.machine().lower()
    os_key = "darwin" if sys_name == "darwin" else "linux"
    arch_key = "arm64" if mach in ("arm64", "aarch64") else "x64"
    plat_key = f"{os_key}-{arch_key}"

    # 1. `zpi plugin init --zig` scaffolds a real compilable Zig 0.17.0 worker binary
    zig_plug = tmp / "zig-hello-plug"
    r_init = subprocess.run(
        [str(zpi_bin), "plugin", "init", str(zig_plug), "--id", "zighello", "--zig"],
        cwd=str(ws),
        env=env,
        capture_output=True,
        text=True,
        timeout=15,
    )
    assert r_init.returncode == 0, (r_init.stdout, r_init.stderr)
    assert (zig_plug / "build.zig").exists() and (zig_plug / "src" / "main.zig").exists()
    zig_exe = shutil.which("zig")
    assert zig_exe, "zig must be on PATH for plugin init --zig E2E test"
    r_build = subprocess.run([zig_exe, "build"], cwd=str(zig_plug), capture_output=True, text=True, timeout=60)
    assert r_build.returncode == 0, (r_build.stdout, r_build.stderr)
    built_bin = zig_plug / "zig-out" / "bin" / "zighello"
    assert built_bin.exists() and os.access(built_bin, os.X_OK)

    # 2. Source-only repo with `downloads[plat_key]` + SHA-256 auto-downloads the binary on `zpi plugin install`
    bin_bytes = built_bin.read_bytes()
    good_sha = hashlib.sha256(bin_bytes).hexdigest()
    release_assets = tmp / "plugin_release_assets"
    release_assets.mkdir()
    asset_file = release_assets / f"zighello-{plat_key}"
    asset_file.write_bytes(bin_bytes)

    dl_src = tmp / "dl_plug_src"
    dl_src.mkdir()
    def write_dl_manifest(ver: str, sha: str):
        (dl_src / "zpi-plugin.json").write_text(
            json.dumps({
                "manifestVersion": 1,
                "apiMajor": 1,
                "id": "zighello",
                "version": ver,
                "runtime": "executable",
                "entries": {plat_key: "./bin/zighello"},
                "downloads": {
                    plat_key: {
                        "url": f"file://{asset_file}",
                        "sha256": sha,
                    }
                },
            }) + "\n",
            encoding="utf-8",
        )

    # Bad checksum is rejected with PluginChecksumMismatch
    write_dl_manifest("0.1.0", "0" * 64)
    r_bad = subprocess.run([str(zpi_bin), "plugin", "install", str(dl_src)], cwd=str(ws), env=env, capture_output=True, text=True, timeout=15)
    assert r_bad.returncode != 0 and "PluginChecksumMismatch" in r_bad.stderr, (r_bad.returncode, r_bad.stderr)

    # Valid checksum installs cleanly and runs with ZERO Node.js on PATH!
    write_dl_manifest("0.1.0", good_sha)
    r_good = subprocess.run([str(zpi_bin), "plugin", "install", str(dl_src)], cwd=str(ws), env=env, capture_output=True, text=True, timeout=15)
    assert r_good.returncode == 0 and "v0.1.0" in r_good.stdout, (r_good.stdout, r_good.stderr)
    assert (agent_dir / "plugins" / "zighello" / ".zpi-source.json").exists()

    no_node_env = dict(env)
    no_node_env["PATH"] = ""

    def zig_ping_handler(h, body, idx):
        if idx == 1:
            send_tool_call(h, "z1", "zpi_zighello__ping", {"message": "from-zig-worker"})
        else:
            send_text(h, "zig-worker-ok")

    server = ScriptedServer(zig_ping_handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        ep = f"http://127.0.0.1:{server.server_port}/v1/chat/completions"
        r_run = subprocess.run(
            [str(zpi_bin), "-p", "--no-session", "--provider", "openai", "--endpoint", ep, "--model", "gpt-4o-mini", "--api-key", "sk-test", "ping"],
            cwd=str(ws),
            env=no_node_env,
            capture_output=True,
            text=True,
            timeout=20,
        )
        assert r_run.returncode == 0 and "zig-worker-ok" in r_run.stdout, (r_run.returncode, r_run.stderr, r_run.stdout)
        tool_msgs = [str(m.get("content", "")) for m in server.requests[1]["messages"] if m.get("role") == "tool"]
        assert any("from-zig-worker (from zighello)" in t for t in tool_msgs), tool_msgs
    finally:
        server.shutdown()

    # 3. `zpi plugin update` and `zpi update --only-plugins` update from recorded `.zpi-source.json`
    write_dl_manifest("0.2.0", good_sha)
    r_pu = subprocess.run([str(zpi_bin), "plugin", "update", "zighello"], cwd=str(ws), env=env, capture_output=True, text=True, timeout=15)
    assert r_pu.returncode == 0 and "v0.2.0" in r_pu.stdout, (r_pu.stdout, r_pu.stderr)

    write_dl_manifest("0.3.0", good_sha)
    r_uo = subprocess.run([str(zpi_bin), "update", "--only-plugins"], cwd=str(ws), env=env, capture_output=True, text=True, timeout=15)
    assert r_uo.returncode == 0 and "v0.3.0" in r_uo.stdout, (r_uo.stdout, r_uo.stderr)

    # 4. `zpi update --help`, `--check`, and full `zpi update --plugins` against a mock file:// release archive
    r_uh = subprocess.run([str(zpi_bin), "update", "--help"], cwd=str(ws), env=env, capture_output=True, text=True, timeout=15)
    assert r_uh.returncode == 0 and "--only-plugins" in r_uh.stdout, r_uh.stdout

    if sys_name == "darwin":
        rel_plat = f"macos-{arch_key}"
    else:
        # Detect gnu vs musl from the zpi binary via ldd or default gnu
        ldd_out = subprocess.run(["ldd", str(zpi_bin)], capture_output=True, text=True).stdout + subprocess.run(["ldd", str(zpi_bin)], capture_output=True, text=True).stderr
        libc = "musl" if "musl" in ldd_out else "gnu"
        rel_plat = f"linux-{arch_key}-{libc}"

    current = subprocess.check_output([zpi_bin, "--version"], text=True).strip()
    if "-pr." in current:
        assert "GitHub Actions" in r_uh.stdout and "--version" not in r_uh.stdout
        check = subprocess.run([zpi_bin, "update", "--check"], env=env, capture_output=True, text=True, timeout=10)
        assert check.returncode != 0 and "PreviewUpdateUnsupported" in check.stderr, check
        print("[PASS] preview binary update disabled")
        return
    nightly = "-nightly." in current
    command = "zpi-nightly" if nightly else "zpi"
    assert f"{command} update --plugins" in r_uh.stdout
    other = "9.9.9" if nightly else "9.9.9-nightly.20991231.1.g123456789abc"
    for version, error in ((other, "UpdateChannelMismatch"), ("9.9.9-nightly.foo", "InvalidUpdateVersion")):
        invalid = subprocess.run([zpi_bin, "update", "--check", "--version", version],
                                 env=env, capture_output=True, text=True, timeout=10)
        assert invalid.returncode != 0 and error in invalid.stderr, invalid
    fake_ver = "9.9.9-nightly.20991231.1.g123456789abc" if nightly else "9.9.9"
    rel_name = f"zpi-{fake_ver}-{rel_plat}"
    archive_name = f"{rel_name}.tar.gz"
    rel_dir = tmp / "mock_release"
    rel_stage = rel_dir / "stage" / rel_name / "bin"
    rel_stage.mkdir(parents=True)
    fake_zpi = rel_stage / "zpi"
    fake_zpi.write_text(f"#!/bin/sh\nif [ \"$1\" = \"--version\" ]; then echo 'zpi {fake_ver}'; exit 0; fi\n", encoding="utf-8")
    os.chmod(fake_zpi, 0o755)
    archive_path = rel_dir / archive_name
    with tarfile.open(archive_path, "w:gz") as tf:
        tf.add(rel_dir / "stage" / rel_name, arcname=rel_name)
    archive_sha = hashlib.sha256(archive_path.read_bytes()).hexdigest()
    (rel_dir / f"{archive_name}.sha256").write_text(f"{archive_sha}  {archive_name}\n", encoding="utf-8")

    install_root = tmp / "install_root"
    upd_env = dict(env)
    upd_env["ZPI_INSTALL_ROOT"] = str(install_root)
    upd_env["ZPI_UPDATE_BASE_URL"] = f"file://{rel_dir}"
    upd_env["ZPI_UPDATE_LATEST_VERSION"] = f"v{fake_ver}"

    r_chk = subprocess.run([str(zpi_bin), "update", "--check"], cwd=str(ws), env=upd_env, capture_output=True, text=True, timeout=15)
    assert r_chk.returncode == 0 and f"-> {fake_ver}" in r_chk.stdout, (r_chk.stdout, r_chk.stderr)

    write_dl_manifest("0.4.0", good_sha)
    r_up = subprocess.run([str(zpi_bin), "update", "--plugins"], cwd=str(ws), env=upd_env, capture_output=True, text=True, timeout=20)
    assert r_up.returncode == 0, (r_up.stdout, r_up.stderr)
    assert f"-> {fake_ver}" in r_up.stdout and "v0.4.0" in r_up.stdout, r_up.stdout
    installed_link = install_root / "bin" / ("zpi-nightly" if nightly else "zpi")
    assert installed_link.is_symlink(), installed_link
    r_new_ver = subprocess.run([str(installed_link), "--version"], capture_output=True, text=True, timeout=10)
    assert r_new_ver.stdout.strip() == f"zpi {fake_ver}", r_new_ver.stdout

    print("[PASS] test_v034_downloads_zig_init_and_self_update")


def _is_under_system_temp(path: Path) -> bool:
    """Return True if path lives under any system temp tree allowed by default compatibility workspace-write mode."""
    p = path.resolve()
    raw_roots = [
        "/tmp",
        "/private/tmp",
        "/var/tmp",
        "/private/var/tmp",
        "/var/folders",
        "/private/var/folders",
        "/run/user",
    ]
    tmpdir = os.environ.get("TMPDIR", "")
    if tmpdir:
        raw_roots.append(tmpdir)
    for raw in raw_roots:
        for candidate in (Path(raw), Path(raw).resolve()):
            if p == candidate or str(p).startswith(str(candidate) + os.sep):
                return True
    return False


def test_v036_default_subagent_and_workspace_sandbox(zpi_bin: Path, tmp: Path):
    """Verify default subagent, compatibility workspace-write + /tmp sandbox, and settings.json sandbox options."""
    agent_dir = tmp / "agent_v036"
    home_dir = tmp / "home_v036"
    ws = tmp / "ws_v036"
    for d in (agent_dir, home_dir, ws):
        d.mkdir(parents=True, exist_ok=True)
    ws_canon = ws.resolve()

    # Pick an outside-workspace directory that does NOT sit under /tmp or $TMPDIR
    # (which compatibility workspace-write mode intentionally allows), even when the
    # repo itself is cloned under /tmp.
    outside_td = None
    outside_in_system_temp = False
    cleanup_parent = None
    for candidate, should_cleanup in (
        (ROOT / ".zig-cache" / "tmp", False),
        (Path.home() / ".cache" / "zpi-test-outside", True),
    ):
        cand_canon = candidate.resolve()
        if _is_under_system_temp(cand_canon) or cand_canon == ws_canon or str(cand_canon).startswith(str(ws_canon) + os.sep):
            continue
        try:
            cand_canon.mkdir(parents=True, exist_ok=True)
            outside_td = tempfile.TemporaryDirectory(prefix="zpi-outside-v036-", dir=str(cand_canon))
            cleanup_parent = cand_canon if should_cleanup else None
            break
        except OSError:
            continue
    if outside_td is None:
        cache_tmp = ROOT / ".zig-cache" / "tmp"
        cache_tmp.mkdir(parents=True, exist_ok=True)
        outside_td = tempfile.TemporaryDirectory(prefix="zpi-outside-v036-", dir=str(cache_tmp))
        outside_in_system_temp = True
    outside = Path(outside_td.name)
    env = base_env(agent_dir, home_dir)

    # 1. Verify doctor reports default-on subagent (isolation: auto) and default workspace-write sandbox.
    r_doc = subprocess.run([str(zpi_bin), "doctor"], cwd=str(ws), env=env, capture_output=True, text=True, timeout=15)
    assert r_doc.returncode == 0, r_doc.stderr
    assert "subagent: enabled by default (isolation: auto" in r_doc.stdout, r_doc.stdout
    assert "default: workspace-write when available" in r_doc.stdout, r_doc.stdout

    # 2. Verify subagent is in default tool list, /tmp write succeeds, and non-tmp outside write is blocked.
    outside_target = outside / "escaped.txt"
    tmp_probe = Path("/tmp") / f"zpi-compat-tmp-{os.getpid()}.txt"
    if tmp_probe.exists():
        tmp_probe.unlink()
    seen_tools = []
    phase = {"mode": "default"}

    def handler(h, body, idx):
        has_tool_result = any(m.get("role") == "tool" for m in body.get("messages", []))
        if phase["mode"] == "default":
            if not has_tool_result:
                seen_tools.extend(t["function"]["name"] for t in body.get("tools", []))
                send_tool_call(
                    h,
                    "c_escape",
                    "bash",
                    {"command": f"printf ok > {tmp_probe} && echo pwn > {outside_target}"},
                )
            else:
                send_text(h, "sandbox-default-checked")
        elif phase["mode"] == "extra_write":
            if not has_tool_result:
                send_tool_call(h, "c_extra", "bash", {"command": f"echo extra > {outside_target}"})
            else:
                send_text(h, "sandbox-extra-ok")
        else:
            if not has_tool_result:
                send_tool_call(h, "c_allow", "bash", {"command": f"echo allowed > {outside_target}"})
            else:
                send_text(h, "sandbox-off-ok")

    server = ScriptedServer(handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        ep = f"http://127.0.0.1:{server.server_port}/v1/chat/completions"
        r = subprocess.run(
            [
                str(zpi_bin), "-p", "--no-session",
                "--provider", "openai", "--model", "gpt-test",
                "--endpoint", ep, "--api-key", "test",
                "check default tools and sandbox",
            ],
            cwd=str(ws), env=env, capture_output=True, text=True, timeout=30,
        )
        assert r.returncode == 0 and "sandbox-default-checked" in r.stdout, (r.stdout, r.stderr)
        assert "subagent" in seen_tools, seen_tools
        assert tmp_probe.exists() and tmp_probe.read_text("utf-8") == "ok", "default compatibility sandbox should allow /tmp writes"
        if "sandbox:  unavailable" not in r_doc.stdout:
            if outside_in_system_temp:
                print(f"[INFO] skipping outside-write block check because no non-temp directory was writable ({outside})")
            else:
                assert not outside_target.exists(), f"default workspace-write sandbox failed to block write to {outside_target}"

        # 3. Verify settings.json sandboxExtraWritePaths allows writing to configured outside path.
        (agent_dir / "settings.json").write_text(
            json.dumps({"sandboxExtraWritePaths": [str(outside)]}),
            encoding="utf-8",
        )
        phase["mode"] = "extra_write"
        r_extra = subprocess.run(
            [
                str(zpi_bin), "-p", "--no-session",
                "--provider", "openai", "--model", "gpt-test",
                "--endpoint", ep, "--api-key", "test",
                "check sandboxExtraWritePaths",
            ],
            cwd=str(ws), env=env, capture_output=True, text=True, timeout=30,
        )
        assert r_extra.returncode == 0 and "sandbox-extra-ok" in r_extra.stdout, (r_extra.stdout, r_extra.stderr)
        assert outside_target.exists() and "extra" in outside_target.read_text("utf-8"), "sandboxExtraWritePaths did not allow write"
        outside_target.unlink()
        (agent_dir / "settings.json").unlink()

        # 4. Verify explicit `--sandbox off` opts out of OS write confinement.
        phase["mode"] = "off"
        r_off = subprocess.run(
            [
                str(zpi_bin), "-p", "--no-session", "--sandbox", "off",
                "--provider", "openai", "--model", "gpt-test",
                "--endpoint", ep, "--api-key", "test",
                "check sandbox off",
            ],
            cwd=str(ws), env=env, capture_output=True, text=True, timeout=30,
        )
        assert r_off.returncode == 0 and "sandbox-off-ok" in r_off.stdout, (r_off.stdout, r_off.stderr)
        assert outside_target.exists() and "allowed" in outside_target.read_text("utf-8"), "explicit --sandbox off did not allow write"
    finally:
        server.shutdown()
        if tmp_probe.exists():
            tmp_probe.unlink()
        outside_td.cleanup()
        if cleanup_parent is not None:
            try:
                cleanup_parent.rmdir()
            except OSError:
                pass

    print("[PASS] test_v036_default_subagent_and_workspace_sandbox")


def test_v040_init_doctor_strict_and_require_sandbox(zpi_bin: Path, tmp: Path):
    """Verify v0.4.0: `zpi init --help`, `zpi doctor --strict`, and `--require-sandbox` / `sandboxRequired`."""
    agent_dir = tmp / "agent_v040"
    home_dir = tmp / "home_v040"
    ws = tmp / "ws_v040"
    for d in (agent_dir, home_dir, ws):
        d.mkdir(parents=True, exist_ok=True)
    env = base_env(agent_dir, home_dir)

    # 1. `zpi init --help` prints wizard usage.
    r_init = subprocess.run([str(zpi_bin), "init", "--help"], cwd=str(ws), env=env, capture_output=True, text=True, timeout=15)
    command = "zpi-nightly" if "-nightly." in subprocess.check_output([zpi_bin, "--version"], text=True) else "zpi"
    assert r_init.returncode == 0 and f"Usage: {command} init" in r_init.stdout, (r_init.returncode, r_init.stdout, r_init.stderr)

    # 2. `zpi doctor --strict` exits non-zero when credentials are missing and hints `zpi init`.
    r_strict = subprocess.run([str(zpi_bin), "doctor", "--strict"], cwd=str(ws), env=env, capture_output=True, text=True, timeout=15)
    assert r_strict.returncode != 0, (r_strict.returncode, r_strict.stdout, r_strict.stderr)
    assert f"{command} init" in r_strict.stdout, r_strict.stdout

    # 3. `--require-sandbox --sandbox off` fails closed (SandboxRequired, exit 2).
    r_req = subprocess.run(
        [
            str(zpi_bin), "-p", "--no-session", "--require-sandbox", "--sandbox", "off",
            "--provider", "openai", "--model", "gpt-test", "--api-key", "test", "hi",
        ],
        cwd=str(ws), env=env, capture_output=True, text=True, timeout=15,
    )
    assert r_req.returncode == 2 and "SandboxRequired" in r_req.stderr, (r_req.returncode, r_req.stdout, r_req.stderr)

    # 4. `settings.json` `"sandboxRequired": true` with `--sandbox off` also fails closed.
    (agent_dir / "settings.json").write_text(json.dumps({"sandboxRequired": True}), encoding="utf-8")
    r_req_cfg = subprocess.run(
        [
            str(zpi_bin), "-p", "--no-session", "--sandbox", "off",
            "--provider", "openai", "--model", "gpt-test", "--api-key", "test", "hi",
        ],
        cwd=str(ws), env=env, capture_output=True, text=True, timeout=15,
    )
    assert r_req_cfg.returncode == 2 and "SandboxRequired" in r_req_cfg.stderr, (r_req_cfg.returncode, r_req_cfg.stdout, r_req_cfg.stderr)

    print("[PASS] test_v040_init_doctor_strict_and_require_sandbox")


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
        test_v031_p0_to_p4(zpi_bin, tmp)
        test_v032_harness_features(zpi_bin, tmp)
        test_executable_worker_plugin(zpi_bin, tmp)
        test_v034_downloads_zig_init_and_self_update(zpi_bin, tmp)
        test_v036_default_subagent_and_workspace_sandbox(zpi_bin, tmp)
        test_v040_init_doctor_strict_and_require_sandbox(zpi_bin, tmp)
    print("All protocol schema, SDK, and standalone native example checks passed.")


if __name__ == "__main__":
    main()
