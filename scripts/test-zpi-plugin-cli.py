#!/usr/bin/env python3
"""Exercise the installed Zpi worker through a loopback provider and a PTY."""
import argparse
import errno
import fcntl
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import pty
import select
import signal
import struct
import subprocess
import sys
import tempfile
import termios
import threading
import time

ROOT = Path(__file__).resolve().parent.parent
BINARY = Path(os.environ.get('ZPI_TEST_BINARY', ROOT / 'zig-out/bin/zpi')).resolve()
TOOL = 'zpi_demo__echo'
SECOND_TOOL = 'zpi_alpha__echo'
PLUGIN = r'''
import { appendFileSync } from 'node:fs';
const pluginId = 'demo';
const trace = (kind, value) => appendFileSync('trace.jsonl', JSON.stringify([kind, value]) + '\n');
export default function setup(api) {
  trace('setup', pluginId);
  trace('worker-pid', process.pid);
  api.onDispose(() => trace('dispose', pluginId));
  trace('env-scrubbed', !process.env.ZPI_FIXTURE_SECRET);
  api.tool({ name: 'echo', description: 'Echo fixture text', parameters: {
    type: 'object', properties: { text: { type: 'string' } }, required: ['text'], additionalProperties: false,
  }, run: ({ text }, ctx) => {
    trace('tool', [pluginId, text]);
    if (text === 'crash') process.exit(42);
    if (text === 'throw') throw new Error('private fixture handler error');
    console.log('fixture log');
    ctx.progress('fixture tool progress');
    return { text: `plugin says: ${text}`, details: { source: 'fixture' } };
  }});
  api.command({ name: 'say', description: 'Show fixture text', run: async (args, ctx) => {
    trace('command', [pluginId, args]);
    if (args === 'wait') {
      await new Promise(resolve => {
        ctx.signal.addEventListener('abort', resolve, { once: true });
        ctx.progress('waiting for cancel');
      });
      trace('aborted', [pluginId, ctx.session.id]);
    }
    if (args === 'hang') {
      ctx.progress('blocked forever');
      await new Promise(() => {});
    }
    if (args === 'ignore-cancel') {
      ctx.progress('ignoring cancellation');
      await new Promise(() => {});
    }
    return { text: `local result [${args}]\x1b]777;fixture-control\x07` };
  }});
  api.on('session_open', ({ reason }, ctx) => trace('open', [pluginId, reason, ctx.session.id]));
  api.on('session_close', ({ reason }, ctx) => trace('close', [pluginId, reason, ctx.session.id]));
  // SETUP_END
}
'''


def tool_call(index, ident, arguments, name=TOOL):
    return {'index': index, 'id': ident, 'type': 'function',
            'function': {'name': name, 'arguments': json.dumps(arguments)}}


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_args):
        pass

    def do_POST(self):
        try:
            request = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
            self.server.requests.append(request)
            delta, reason = self.reply(request)
        except Exception as error:
            self.server.failures.append(repr(error))
            self.send_error(400)
            return
        response = {'choices': [{'index': 0, 'delta': delta, 'finish_reason': reason}]}
        body = ('data: ' + json.dumps(response) + '\n\ndata: [DONE]\n\n').encode()
        self.send_response(200)
        self.send_header('Content-Type', 'text/event-stream')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def reply(self, request):
        assert self.path == '/v1/chat/completions', self.path
        messages = request['messages']
        users = [m['content'] for m in messages if m['role'] == 'user']
        assert not any('/plugin:' in user for user in users), users
        prompt = users[-1]
        last_user_index = max(i for i, message in enumerate(messages) if message['role'] == 'user')
        results = [m for i, m in enumerate(messages) if i > last_user_index and m['role'] == 'tool']
        if prompt == 'without plugins':
            assert not any(t['function']['name'].startswith('zpi_') for t in request.get('tools', []))
            return {'content': 'core verified'}, 'stop'
        if prompt == 'selected peer tool':
            assert {t['function']['name'] for t in request['tools']} == {SECOND_TOOL}, request['tools']
            if not results:
                return {'tool_calls': [tool_call(0, 'peer-selected', {'text': 'selected'}, SECOND_TOOL)]}, 'tool_calls'
            assert [(item['tool_call_id'], item['content']) for item in results] == [
                ('peer-selected', 'plugin says: selected')], results
            return {'content': 'peer selection verified'}, 'stop'
        if prompt == 'secure plugin':
            assert TOOL in {t['function']['name'] for t in request['tools']}, request['tools']
            if not results:
                return {'tool_calls': [tool_call(0, 'secure', {'text': 'secure'}, TOOL)]}, 'tool_calls'
            assert [(r['tool_call_id'], r['content']) for r in results] == [('secure', 'plugin says: secure')], results
            return {'content': 'secure plugin verified'}, 'stop'
        if prompt == 'secure plugin denied dispatch':
            assert TOOL in {t['function']['name'] for t in request['tools']}, request['tools']
            if not results:
                return {'tool_calls': [tool_call(0, 'secure-denied', {'text': 'must not run'}, TOOL)]}, 'tool_calls'
            assert len(results) == 1 and 'Capability denied by security policy.' in results[0]['content'], results
            return {'content': 'secure denial verified'}, 'stop'
        if prompt == 'greet with example':
            assert 'zpi_hello__greet' in {t['function']['name'] for t in request['tools']}, request['tools']
            if not results:
                return {'tool_calls': [tool_call(0, 'greet', {'name': 'Zpi'}, 'zpi_hello__greet')]}, 'tool_calls'
            assert [(r['tool_call_id'], r['content']) for r in results] == [('greet', 'Hello, Zpi!')], results
            return {'content': 'example verified'}, 'stop'
        if prompt == 'hold fixture turn':
            self.server.entered.set()
            assert self.server.release.wait(15), 'test did not release blocked turn'
            return {'content': 'fixture turn complete'}, 'stop'
        if prompt == 'two plugins':
            names = {t['function']['name'] for t in request['tools']}
            assert {TOOL, SECOND_TOOL} <= names, names
            if not results:
                return {'tool_calls': [
                    tool_call(0, 'demo-call', {'text': 'one'}),
                    tool_call(1, 'alpha-call', {'text': 'two'}, SECOND_TOOL),
                ]}, 'tool_calls'
            assert [(r['tool_call_id'], r['content']) for r in results] == [
                ('demo-call', 'plugin says: one'), ('alpha-call', 'plugin says: two')], results
            return {'content': 'both plugins verified'}, 'stop'
        names = {t['function']['name'] for t in request.get('tools', [])}
        if prompt == 'plugin crash':
            paired = [(r['tool_call_id'], r['content']) for r in results]
            if not paired:
                assert {TOOL, SECOND_TOOL} <= names, names
                return {'tool_calls': [tool_call(0, 'crash', {'text': 'crash'})]}, 'tool_calls'
            assert SECOND_TOOL in names and TOOL not in names, names
            assert paired[0] == ('crash', 'Tool failed: PluginProtocolFault'), paired
            if len(paired) == 1:
                return {'tool_calls': [tool_call(0, 'stale', {'text': 'never run'}),
                                       tool_call(1, 'peer', {'text': 'still running'}, SECOND_TOOL)]}, 'tool_calls'
            assert paired[1:] == [('stale', 'Tool failed: PluginUnavailable'),
                                  ('peer', 'plugin says: still running')], paired
            return {'content': 'crash isolated'}, 'stop'
        if prompt == 'plugin exception':
            assert {TOOL, SECOND_TOOL} <= names, names
            paired = [(r['tool_call_id'], r['content']) for r in results]
            if not paired:
                return {'tool_calls': [tool_call(0, 'throws', {'text': 'throw'}),
                                       tool_call(1, 'retry', {'text': 'works'})]}, 'tool_calls'
            assert paired == [('throws', 'Tool failed: PluginHandlerFailed'),
                              ('retry', 'plugin says: works')], paired
            return {'content': 'exception isolated'}, 'stop'
        if prompt == 'hidden tool':
            assert TOOL not in names, names
            if not results:
                return {'tool_calls': [tool_call(0, 'hidden', {'text': 'never run'})]}, 'tool_calls'
            assert 'Unknown tool' in results[0]['content'], results
        elif prompt == 'invalid batch':
            assert TOOL in names, names
            if not results:
                return {'tool_calls': [tool_call(0, 'good', {'text': 'never run'}),
                                       tool_call(1, 'bad', {'text': 17})]}, 'tool_calls'
            assert [r['tool_call_id'] for r in results] == ['good', 'bad'], results
            assert all('No calls in this batch were executed' in r['content'] for r in results), results
        else:
            assert prompt == 'call plugin tool' and TOOL in names, (prompt, names)
            if not results:
                return {'tool_calls': [tool_call(0, 'echo', {'text': 'from fake provider'})]}, 'tool_calls'
            result, = results
            assert result['tool_call_id'] == 'echo' and result['content'] == 'plugin says: from fake provider', result
            assert 'fixture tool progress' not in json.dumps(messages)
        return {'content': 'fixture verified'}, 'stop'


def make_plugin(directory, plugin_id, *, ending='', schema_extra='', api_major=1):
    directory.mkdir()
    source = PLUGIN.replace("const pluginId = 'demo';", f'const pluginId = {json.dumps(plugin_id)};')
    source = source.replace('// SETUP_END', ending).replace('additionalProperties: false,',
                                                                'additionalProperties: false,' + schema_extra)
    (directory / 'plugin.mjs').write_text(source)
    (directory / 'zpi-plugin.json').write_text(json.dumps({
        'manifestVersion': 1, 'apiMajor': api_major, 'id': plugin_id, 'version': '1.0.0', 'entry': './plugin.mjs',
    }))
    return directory


def read_trace(root):
    path = root / 'trace.jsonl'
    return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []


def plugin_args(*directories):
    return [flag for directory in directories for flag in ('--plugin', str(directory))]


def run_print(command, root, env, prompt):
    return subprocess.run(command + ['--no-session', '-p', prompt], cwd=root, env=env, text=True,
                          stdin=subprocess.DEVNULL, capture_output=True, timeout=20)


def assert_reaped(trace, count):
    pids = [value for kind, value in trace if kind == 'worker-pid']
    assert len(pids) == count and len(set(pids)) == count, trace
    for pid in pids:
        deadline = time.monotonic() + 2
        while True:
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                break
            assert time.monotonic() < deadline, ('worker still present after cleanup', pid)
            time.sleep(.01)


def test_registry(command, root, env, server, demo, alpha):
    duplicate = make_plugin(root / 'duplicate', 'demo')
    bad_version = make_plugin(root / 'bad-version', 'beta', api_major=2)
    setup_error = make_plugin(root / 'setup-error', 'beta', ending="throw new Error('private fixture error');")
    duplicate_command = make_plugin(root / 'duplicate-command', 'beta', ending="""try {
        api.command({ name: 'say', description: 'duplicate', run: () => ({ text: 'never' }) });
    } catch {}""")
    invalid_schema = make_plugin(root / 'invalid-schema', 'beta', schema_extra=' unsupportedKeyword: true,')
    duplicate_tool = make_plugin(root / 'duplicate-tool', 'beta', ending="api.tool({ name: 'echo', description: 'duplicate', parameters: { type: 'object' }, run: () => ({ text: 'never' }) });")
    for second, code, imported in [
        (duplicate, 'DuplicatePluginId', False), (bad_version, 'UnsupportedPluginVersion', False),
        (setup_error, 'PluginSetupFailed', True), (duplicate_command, 'PluginSetupFailed', True),
        (duplicate_tool, 'PluginSetupFailed', True), (invalid_schema, 'InvalidSchema', True),
    ]:
        before_trace, before_requests = len(read_trace(root)), len(server.requests)
        result = run_print(command + plugin_args(demo, second), root, env, 'must not call provider')
        assert result.returncode != 0 and code in result.stderr and not result.stdout, result
        assert 'private fixture error' not in result.stderr, result.stderr
        assert len(server.requests) == before_requests, server.requests[before_requests:]
        trace = read_trace(root)[before_trace:]
        if imported:
            assert [event for event in trace if event[0] in ('setup', 'dispose', 'open', 'close', 'tool', 'command')] == [
                ['setup', 'demo'], ['setup', 'beta'], ['dispose', 'beta'], ['dispose', 'demo']], trace
            assert_reaped(trace, 2)
        else:
            assert trace == [], trace

    before = len(read_trace(root))
    result = run_print(command + plugin_args(demo, alpha), root, env, 'two plugins')
    assert result.returncode == 0 and result.stdout == 'both plugins verified\n', result
    trace = read_trace(root)[before:]
    assert [v for k, v in trace if k == 'tool'] == [['demo', 'one'], ['alpha', 'two']], trace
    assert_lifecycle(trace, ['startup'], ['exit'])
    assert_reaped(trace, 2)
    provider_request = next(req for req in server.requests if any(m.get('content') == 'two plugins' for m in req['messages']))
    assert {t['function']['name'] for t in provider_request['tools']} >= {TOOL, SECOND_TOOL}, provider_request


def assert_lifecycle(trace, opens, closes):
    lifecycle = [event for event in trace if event[0] in ('setup', 'open', 'close', 'dispose')]
    scopes = [v[2] for k, v in lifecycle if k == 'open' and v[0] == 'demo']
    assert len(set(scopes)) == len(opens), trace
    expected = [['setup', 'demo'], ['setup', 'alpha']]
    for open_reason, close_reason, scope in zip(opens, closes, scopes):
        expected.extend([['open', ['demo', open_reason, scope]], ['open', ['alpha', open_reason, scope]],
                         ['close', ['alpha', close_reason, scope]], ['close', ['demo', close_reason, scope]]])
    assert lifecycle == expected + [['dispose', 'alpha'], ['dispose', 'demo']], trace


def test_secure_plugin(command, root, env, server, demo):
    audit = root / 'secure-plugin-audit.jsonl'
    policy = root / 'secure-plugin-policy.json'
    launch_grants = [
        {'capability': 'extension.load', 'effect': 'allow'},
        {'capability': 'process.exec', 'effect': 'allow',
         'target': {'kind': 'command', 'value': 'node', 'match': 'exact'}},
    ]
    process_deny = root / 'secure-plugin-process-deny.json'
    process_deny.write_text(json.dumps({'version': 1, 'grants': [
        {'capability': 'extension.load', 'effect': 'allow'},
        {'capability': 'process.exec', 'effect': 'deny',
         'target': {'kind': 'command', 'value': 'node', 'match': 'exact'}},
    ]}))
    process_deny.chmod(0o600)
    base = command + ['--security=secure', '--audit-log', str(audit)]

    for extra, expected in (([], 'CapabilityDenied'),
                            (['--security-policy', str(process_deny)], 'CapabilityDenied')):
        before_trace, before_requests = len(read_trace(root)), len(server.requests)
        result = run_print(base + extra + plugin_args(demo), root, env, 'must not call provider')
        assert result.returncode != 0 and expected in result.stderr, result
        assert not any(kind == 'setup' for kind, _ in read_trace(root)[before_trace:]), read_trace(root)[before_trace:]
        assert len(server.requests) == before_requests, server.requests[before_requests:]

    policy.write_text(json.dumps({'version': 1, 'grants': launch_grants}))
    policy.chmod(0o600)
    before_trace = len(read_trace(root))
    result = run_print(base + ['--security-policy', str(policy)] + plugin_args(demo),
                       root, env, 'secure plugin')
    assert result.returncode == 0 and result.stdout == 'secure plugin verified\n', result
    trace = read_trace(root)[before_trace:]
    assert ['tool', ['demo', 'secure']] in trace, trace
    audit_text = audit.read_text()
    assert str(demo) not in audit_text and 'fixture-secret' not in audit_text, audit_text
    assert ['setup', 'demo'] in trace and ['dispose', 'demo'] in trace, trace
    assert 'extension.load' in audit_text and 'process.exec' in audit_text
    denied_dispatch_policy = root / 'secure-denied-dispatch-policy.json'
    denied_dispatch_policy.write_text(json.dumps({'version': 1, 'grants': [
        {'capability': 'process.exec', 'effect': 'allow'},
    ]}))
    denied_dispatch_policy.chmod(0o600)
    before = len(read_trace(root))
    denied = run_print(base + ['--security-policy', str(denied_dispatch_policy),
        '--allow-capability-once', 'extension.load'] + plugin_args(demo),
                       root, env, 'secure plugin denied dispatch')
    assert denied.returncode == 0 and denied.stdout == 'secure denial verified\n', denied
    trace = read_trace(root)[before:]
    assert ['setup', 'demo'] in trace and not any(value == ['demo', 'must not run'] for kind, value in trace if kind == 'tool'), trace
    denied_audit = (root / 'secure-plugin-audit.jsonl').read_text()
    assert 'extension.load' in denied_audit and 'process.exec' in denied_audit, denied_audit

    project = root / 'trusted-project'
    project.mkdir()
    (project / '.zpi').mkdir()
    (project / '.zpi/plugins').mkdir()
    (project / '.zpi/plugins/plugin.mjs').write_text(PLUGIN.replace("'demo'", "'secure'"))
    (project / '.zpi/plugins/zpi-plugin.json').write_text(json.dumps({
        'manifestVersion': 1, 'apiMajor': 1, 'id': 'secure', 'version': '1.0.0', 'entry': './plugin.mjs',
    }))
    before = len(read_trace(root))
    trust_result = run_print(command + ['--cwd', str(project), '--trust-project'], root, env, 'without plugins')
    assert trust_result.returncode == 0 and trust_result.stdout == 'core verified\n', trust_result
    assert not any(kind == 'setup' for kind, _ in read_trace(root)[before:]), read_trace(root)[before:]


def test_examples(command, root, env, server):
    example_root = BINARY.parents[1] / 'share/zpi/examples/zpi-plugin'
    for filename in ('zpi-plugin.json', 'typescript.json'):
        before = len(server.requests)
        result = run_print(command + plugin_args(example_root / filename), root, env, 'greet with example')
        assert result.returncode == 0 and result.stdout == 'example verified\n', (filename, result)
        assert len(server.requests) == before + 2, server.requests[before:]

    empty_path = root / 'empty-path'
    empty_path.mkdir()
    (empty_path / 'dirname').symlink_to('/usr/bin/dirname')
    node_absent = dict(env, PATH=str(empty_path))
    core = run_print(command, root, node_absent, 'without plugins')
    assert core.returncode == 0 and core.stdout == 'core verified\n', core
    before = len(server.requests)
    missing = run_print(command + plugin_args(example_root), root, node_absent, 'must not call provider')
    assert missing.returncode == 2 and 'PluginNodeMissing' in missing.stderr and not missing.stdout, missing
    assert len(server.requests) == before, server.requests[before:]


def test_fault_isolation(command, root, env):
    for prompt, answer, calls, closed in (
        ('plugin exception', 'exception isolated', [['demo', 'throw'], ['demo', 'works']], ['alpha', 'demo']),
        ('plugin crash', 'crash isolated', [['demo', 'crash'], ['alpha', 'still running']], ['alpha']),
    ):
        start = len(read_trace(root))
        result = run_print(command, root, env, prompt)
        assert result.returncode == 0 and result.stdout == answer + '\n', result
        assert 'private fixture handler error' not in result.stderr, result.stderr
        trace = read_trace(root)[start:]
        assert [value for kind, value in trace if kind == 'tool'] == calls, trace
        assert [value[0] for kind, value in trace if kind == 'close'] == closed, trace
        assert [value for kind, value in trace if kind == 'dispose'] == closed, trace
        assert_reaped(trace, 2)


def test_selected_peer_tool(command, root, env, alpha):
    before = len(read_trace(root))
    result = run_print(command + plugin_args(alpha) + ['--no-tools', '--tools', '+' + SECOND_TOOL],
                       root, env, 'selected peer tool')
    assert result.returncode == 0 and result.stdout == 'peer selection verified\n', result
    trace = read_trace(root)[before:]
    assert ['tool', ['alpha', 'selected']] in trace, trace
    assert trace[-1] == ['dispose', 'alpha'], trace


def test_tools(command, root, env):
    cases = [
        (['-p'], 'call plugin tool', True),
        (['--mode', 'json'], 'call plugin tool', True),
        (['-p', '--no-tools', '--tools', '+' + TOOL], 'call plugin tool', True),
        (['-p'], 'invalid batch', False),
        (['-p', '--no-tools'], 'hidden tool', False),
        (['-p', '--tools', '+' + TOOL, '--exclude-tools', TOOL], 'hidden tool', False),
    ]
    saved_session = root / 'tool-session-0.jsonl'
    for index, (flags, prompt, invoked) in enumerate(cases):
        trace_start = len(read_trace(root))
        session = root / f'tool-session-{index}.jsonl'
        if index == 0:
            saved_session = session
        session_flags = ['--session', str(session)] if flags == ['-p'] and invoked else ['--no-session']
        result = subprocess.run(command + [*session_flags, *flags, prompt], cwd=root, env=env,
                                text=True, stdin=subprocess.DEVNULL, capture_output=True, timeout=20)
        assert result.returncode == 0, (flags, result.returncode, result.stdout, result.stderr)
        trace = read_trace(root)[trace_start:]
        assert ['env-scrubbed', True] in trace, trace
        assert [value for kind, value in trace if kind == 'tool'] == ([['demo', 'from fake provider']] if invoked else []), trace
        assert trace[-1] == ['dispose', 'demo'], trace
        assert 'fixture log' not in result.stdout + result.stderr
        if flags[0] == '--mode':
            events = [json.loads(line) for line in result.stdout.splitlines()]
            progress, = (e for e in events if e['type'] == 'plugin_progress')
            assert progress['pluginId'] == 'demo' and progress['callId'] == 'echo', progress
            assert 'fixture tool progress' in json.dumps(progress), progress
            result_event, = (e for e in events if e['type'] == 'tool_execution_end')
            assert result_event['id'] == 'echo' and result_event['result']['details'] == {'source': 'fixture'}, result_event
        else:
            assert result.stdout == 'fixture verified\n', result.stdout
            assert 'fixture tool progress' not in result.stdout + result.stderr
    saved = [row['message'] for row in map(json.loads, saved_session.read_text().splitlines())
             if row['type'] == 'message']
    tool_result, = (message for message in saved if message['role'] == 'tool_result')
    assert tool_result['details'] == {'source': 'fixture'}, tool_result
    assert 'fixture tool progress' not in saved_session.read_text()


def test_tui(command, root, env, server, mode, stop=None):
    server.entered.clear()
    server.release.clear()
    trace_start = len(read_trace(root))
    session = root / f'{mode}.jsonl'
    args = command + ['--tui-mode', mode] + (['--no-session'] if stop else ['--session', str(session)])
    master, slave = pty.openpty()
    try:
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack('HHHH', 30, 110, 0, 0))
        tty_exec = 'import fcntl, os, sys, termios; fcntl.ioctl(0, termios.TIOCSCTTY, 0); os.execv(sys.argv[1], sys.argv[1:])'
        proc = subprocess.Popen([sys.executable, '-c', tty_exec, *args], cwd=root, env=env,
                                stdin=slave, stdout=slave, stderr=slave, start_new_session=True)
    finally:
        os.close(slave)
    transcript = bytearray()
    cursor = 0
    ready = b'\x1b[?2004h'

    def expect(text):
        nonlocal cursor
        deadline = time.monotonic() + 10
        while (offset := transcript.find(text, cursor)) < 0:
            remaining = deadline - time.monotonic()
            assert remaining > 0, (mode, text, bytes(transcript[-4500:]))
            if select.select([master], [], [], remaining)[0]:
                try:
                    chunk = os.read(master, 16384)
                except OSError as exc:
                    if exc.errno != errno.EIO:
                        raise
                    chunk = b''
                assert chunk, (mode, proc.poll(), text, bytes(transcript[-4500:]))
                transcript.extend(chunk)
        cursor = offset + len(text)

    def send(text):
        os.write(master, text)

    def expect_prompt():
        expect(ready)
        expect(b'\x1b[?2026l')

    def expect_command_done(text):
        if mode == 'regular':
            expect(text)
            expect_prompt()
        else:
            # Fullscreen paints the final transcript on the next editor frame.
            expect(text)
            expect(b'\x1b[?2026l')

    def expect_exit(status):
        # Drain the PTY while Zpi writes its final editor frame and restores the terminal.
        deadline = time.monotonic() + 10
        while proc.poll() is None:
            assert time.monotonic() < deadline, (mode, bytes(transcript[-1800:]))
            if select.select([master], [], [], 0.05)[0]:
                try:
                    transcript.extend(os.read(master, 16384))
                except OSError as exc:
                    if exc.errno != errno.EIO:
                        raise
                    break
        assert proc.wait(timeout=1) == status, bytes(transcript[-1800:])

    try:
        expect_prompt()
        if stop:
            if stop in ('active', 'blocked', 'deadline'):
                args = {'active': b'wait', 'blocked': b'hang', 'deadline': b'ignore-cancel'}[stop]
                send(b'/plugin:alpha:say ' + args + b'\r')
                expect({'active': b'waiting for cancel', 'blocked': b'blocked forever',
                        'deadline': b'ignoring cancellation'}[stop])
                if stop != 'deadline':
                    send(b'/plugin:demo:say queued-after-signal\r')
                    expect(b'[queued 1]')
            started = time.monotonic()
            proc.send_signal(signal.SIGTERM)
            expect_exit(143)
            assert time.monotonic() - started < 8, ('SIGTERM cleanup exceeded deadline', stop)
            trace = read_trace(root)[trace_start:]
            assert_reaped(trace, 2)
            if stop in ('blocked', 'deadline'):
                scope, = [value[2] for kind, value in trace if kind == 'open' and value[0] == 'demo']
                lifecycle = [event for event in trace if event[0] in ('setup', 'open', 'close', 'dispose')]
                assert lifecycle == [['setup', 'demo'], ['setup', 'alpha'],
                                     ['open', ['demo', 'startup', scope]], ['open', ['alpha', 'startup', scope]],
                                     ['close', ['demo', 'exit', scope]], ['dispose', 'demo']], lifecycle
                assert [value for kind, value in trace if kind == 'command'] == ([['alpha', 'hang']] if stop == 'blocked' else [['alpha', 'ignore-cancel']]), trace
                assert not any(kind == 'aborted' for kind, _ in trace), trace
            else:
                assert_lifecycle(trace, ['startup'], ['exit'])
                assert [value for kind, value in trace if kind == 'command'] == ([['alpha', 'wait']] if stop == 'active' else []), trace
                if stop == 'active':
                    kinds = [kind for kind, _ in trace]
                    assert kinds.index('aborted') < kinds.index('close'), trace
            return
        send(b'/new\r')
        expect_command_done(b'[new session]')
        assert not session.exists()
        send(b'hold fixture turn\r')
        expect(b'state=working:app=zpi')
        assert server.entered.wait(10), (mode, server.failures)
        send(b'/plugin:demo:say queued  \x13')
        expect(b'Use Enter to queue a plugin command')
        send(b'\r')
        expect(b'[queued 1]')
        send(b'/new\r/plugin:demo:say stale\r')
        expect(b'[queued 3]')
        server.release.set()
        if mode == 'regular':
            expect(b'local result [queued  ]')
        expect_command_done(b'PluginSessionClosed')
        send(b'/plugin:demo:sa\t')
        expect(b'/plugin:demo:say')
        send(b'\r')
        expect_command_done(b'local result []')
        send(b'/plugin:alpha:say peer\r')
        expect_command_done(b'local result [peer]')
        send(b'/plugin:demo:missing x\r')
        expect_command_done(b'UnknownPluginCommand')
        send(b'/plugin:demo:say wait\r')
        expect(b'waiting for cancel')
        send(b'\x03')
        expect_command_done(b'zpi: Canceled')
        send(b'/plugin:alpha:say ignore-cancel\r')
        expect(b'ignoring cancellation')
        send(b'\x03')
        expect_command_done(b'zpi: Canceled')
        send(b'/plugin:alpha:say after-quarantine\r')
        expect_command_done(b'PluginUnavailable')
        send(b'/plugin:demo:say peer-survives\r')
        expect_command_done(b'local result [peer-survives]')
        send(b'/resume missing-fixture-session.jsonl\r')
        expect_command_done(b'FileNotFound')
        send(f'/resume {session.name}\r'.encode())
        expect_command_done(f'[resumed: {session.name}]'.encode())
        send(b'/exit\r')
        expect_exit(0)
        assert b'\x1b]777;fixture-control' not in transcript and b']777;fixture-control' in transcript
        trace = read_trace(root)[trace_start:]
        assert [value for kind, value in trace if kind == 'command'] == [
            ['demo', 'queued  '], ['demo', ''], ['alpha', 'peer'], ['demo', 'wait'],
            ['alpha', 'ignore-cancel'], ['demo', 'peer-survives']], trace
        assert len([value for kind, value in trace if kind == 'aborted']) == 1, trace
        lifecycle = [event for event in trace if event[0] in ('setup', 'open', 'close', 'dispose')]
        by_transition = {reason: scope for kind, value in trace if kind == 'open' and value[0] == 'demo'
                         for reason, scope in [(value[1], value[2])]}
        startup, new_scope, resumed = (by_transition[reason] for reason in ('startup', 'new', 'resume'))
        expected = [
            ['setup', 'demo'], ['setup', 'alpha'],
            ['open', ['demo', 'startup', startup]], ['open', ['alpha', 'startup', startup]],
            ['close', ['alpha', 'new', startup]], ['close', ['demo', 'new', startup]],
            ['open', ['demo', 'new', new_scope]], ['open', ['alpha', 'new', new_scope]],
            ['close', ['demo', 'resume', new_scope]], ['open', ['demo', 'resume', resumed]],
            ['close', ['demo', 'exit', resumed]], ['dispose', 'demo'],
        ]
        assert lifecycle == expected, lifecycle
        assert_reaped(trace, 2)
        saved = session.read_text()
        assert '/plugin:' not in saved and 'local result' not in saved
        assert 'fixture turn complete' in saved, saved
    finally:
        server.release.set()
        if proc.poll() is None:
            proc.kill()
            proc.wait(timeout=5)
        os.close(master)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--examples-only', action='store_true', help='Test the examples alongside ZPI_TEST_BINARY')
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix='zpi-plugin-cli-') as temp:
        server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        root = Path(temp)
        server.requests, server.failures = [], []
        server.entered, server.release = threading.Event(), threading.Event()
        demo = make_plugin(root / 'plugin', 'demo')
        alpha = make_plugin(root / 'peer', 'alpha')
        config = root / 'models.json'
        config.write_text(json.dumps({'providers': {'fixture': {
            'api': 'openai-completions', 'apiKey': 'fixture',
            'baseUrl': f'http://127.0.0.1:{server.server_port}/v1',
            'models': [{'id': 'fixture-model'}],
        }}}))
        env = dict(os.environ, PI_CODING_AGENT_DIR=str(root / 'agent'), TERM='xterm-256color',
                   ZPI_FIXTURE_SECRET='fixture-secret', ZPI_PROGRAM_STATUS='1')
        for key in ('NO_COLOR', 'TMUX'):
            env.pop(key, None)
        command = [str(BINARY), '--no-proxy', '--models-file', str(config), '--provider', 'fixture',
                   '--model', 'fixture-model', '--no-mcp-config']
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            test_examples(command, root, env, server)
            if args.examples_only:
                assert not server.failures, server.failures
                print('Shipped JS and TS plugin examples and Node-absent CLI passed')
                return
            test_registry(command, root, env, server, demo, alpha)
            test_secure_plugin(command, root, env, server, demo)
            test_tools(command + plugin_args(demo), root, env)
            test_selected_peer_tool(command, root, env, alpha)
            test_fault_isolation(command + plugin_args(demo, alpha), root, env)
            for mode in ('regular', 'fullscreen'):
                test_tui(command + plugin_args(demo, alpha), root, env, server, mode)
            for stop in ('idle', 'active', 'blocked', 'deadline'):
                test_tui(command + plugin_args(demo, alpha), root, env, server, 'regular', stop=stop)
            assert len(server.requests) == 33 and not server.failures, (len(server.requests), server.failures)
        finally:
            server.shutdown()
            thread.join(timeout=5)
            server.server_close()
    print('Plugin CLI and PTY fixtures passed (loopback provider, registry rollback, crash isolation, local commands, lifecycle and SIGTERM)')


if __name__ == '__main__':
    main()
