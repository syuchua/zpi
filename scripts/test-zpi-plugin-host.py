#!/usr/bin/env python3
"""Protocol and lifetime tests for the built-in Zpi plugin worker."""
import json
import os
from pathlib import Path
import queue
import subprocess
import sys
import threading
import time

ROOT = Path(__file__).resolve().parent.parent
HOST = ROOT / 'scripts/zpi-plugin-host.mjs'

PLUGIN = r'''
export default function setup(api) {
  api.tool({ name: 'echo', description: 'Echo text', parameters: {
    type: 'object', properties: { text: { type: 'string' } },
    required: ['text'], additionalProperties: false,
  }, run: async ({ text }, ctx) => {
    ctx.progress('entered');
    if (text === 'wait') await new Promise(resolve => setTimeout(resolve, 120));
    if (text === 'cancel') await new Promise((resolve, reject) => {
      ctx.signal.addEventListener('abort', () => reject(new Error('cancelled')), { once: true });
    });
    return { text, details: { length: text.length } };
  }});
  api.command({ name: 'say', description: 'Say something', run: (arg) => ({ text: arg }) });
  api.on('session_open', ({ reason }) => { globalThis.opened = reason; });
  api.on('session_close', () => { globalThis.opened = undefined; });
  api.onDispose(() => {});
}
'''


class Worker:
    def __init__(self, plugin_dir):
        self.proc = subprocess.Popen(['node', str(HOST), '--worker', 'example'], cwd=plugin_dir,
                                     stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.records = queue.Queue()
        self.stderr = bytearray()
        def read_stdout():
            for line in iter(self.proc.stdout.readline, b''):
                try:
                    self.records.put(json.loads(line))
                except Exception as exc:
                    self.records.put(exc)
            self.records.put(EOFError('stdout closed'))
        def read_stderr():
            for chunk in iter(lambda: self.proc.stderr.read(4096), b''):
                self.stderr.extend(chunk)
        self.threads = [threading.Thread(target=read_stdout, daemon=True),
                        threading.Thread(target=read_stderr, daemon=True)]
        for t in self.threads: t.start()
        self.send({'type': 'hello_ok', 'protocolMajor': 1, 'protocolMinor': 0, 'pluginId': 'example',
                   'capabilities': ['tools', 'commands', 'session_hooks', 'cancel', 'progress']})
        self.seq = 0
        self.open_id = None

    def send(self, record):
        self.proc.stdin.write((json.dumps(record, separators=(',', ':')) + '\n').encode())
        self.proc.stdin.flush()

    def wait_frame(self, timeout=5):
        item = self.records.get(timeout=timeout)
        if isinstance(item, BaseException):
            raise AssertionError((item, self.stderr))
        return item

    def request(self, op, payload, progress=False):
        self.seq += 1
        ident = self.seq
        self.send({'type': 'request', 'id': ident, 'op': op, 'payload': payload})
        while True:
            frame = self.wait_frame()
            if frame.get('type') == 'progress':
                assert progress and frame['id'] == ident, frame
                assert frame['text'] == 'entered'
                continue
            assert frame.get('type') == 'response' and frame.get('id') == ident, frame
            return frame

    def stop(self):
        if self.proc.poll() is None:
            self.proc.kill()
        self.proc.wait(timeout=5)
        self.proc.stdin.close()
        for stream in (self.proc.stdout, self.proc.stderr): stream.close()


def main():
    with __import__('tempfile').TemporaryDirectory(prefix='zpi-plugin-test-') as temp:
        root = Path(temp)
        plugin = root / 'plugin'
        plugin.mkdir()
        (plugin / 'plugin.mjs').write_text(PLUGIN)
        worker = Worker(plugin)
        try:
            assert worker.wait_frame() == {'type': 'hello', 'protocolMajor': 1, 'protocolMinor': 0,
                'pluginApiMajor': 1, 'pluginId': 'example',
                'capabilities': ['tools', 'commands', 'session_hooks', 'cancel', 'progress'], 'requires': ['cancel']}
            entry = str((plugin / 'plugin.mjs').resolve())
            setup = worker.request('setup', {'entry': entry, 'pluginId': 'example', 'version': '1.0.0', 'apiMajor': 1})
            assert setup['ok'] and [t['name'] for t in setup['result']['tools']] == ['echo']
            assert setup['result']['commands'][0]['name'] == 'say'
            session = {'id': 'opaque-session', 'cwd': str(root)}
            opened = worker.request('session_open', {'session': session, 'reason': 'startup'})
            assert opened['ok'] and opened['result'] is None
            echo = worker.request('tool_execute', {'name': 'echo', 'callId': 'call-1',
                'arguments': {'text': 'hello'}, 'session': session}, progress=True)
            assert echo['ok'] and echo['result'] == {'text': 'hello', 'details': {'length': 5}}
            cmd = worker.request('command_execute', {'name': 'say', 'arguments': 'hello', 'session': session})
            assert cmd['ok'] and cmd['result'] == {'text': 'hello'}
            try:
                worker.request('tool_execute', {'name': 'echo', 'callId': 'stale',
                    'arguments': {'text': 'x'}, 'session': {'id': 'stale', 'cwd': str(root)}})
            except AssertionError:
                pass
            else:
                raise AssertionError('stale session accepted')
        finally:
            worker.stop()

    with __import__('tempfile').TemporaryDirectory(prefix='zpi-plugin-fault-') as temp:
        plugin = Path(temp)
        (plugin / 'bad.mjs').write_text("process.stdout.write('noise\\n'); export default () => {};\n")
        proc = subprocess.run(['node', str(HOST), '--worker', 'example'], input='not-json\n',
                              text=True, capture_output=True, timeout=5)
        assert proc.returncode != 0
    print('Zpi plugin worker protocol fixtures passed: handshake, tool/command, progress, session, shutdown faults')


if __name__ == '__main__':
    main()
