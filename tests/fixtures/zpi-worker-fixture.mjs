// Scripted peer for the Zig worker transport tests.
import { writeSync } from 'node:fs';
import { createInterface } from 'node:readline';

const [, , flag, pluginId] = process.argv;
if (flag !== '--worker') process.exit(1);
const capabilities = ['tools', 'commands', 'session_hooks', 'cancel', 'progress'];
const response = (id, result) => ({ type: 'response', id, ok: true, result });
const send = (...frames) => writeSync(1, frames.map(frame => JSON.stringify(frame) + '\n').join(''));
send({ type: 'hello', protocolMajor: 1, protocolMinor: 0, pluginApiMajor: 1,
  pluginId, capabilities, requires: ['cancel'] });

let pending;
for await (const line of createInterface({ input: process.stdin, crlfDelay: Infinity })) {
  const frame = JSON.parse(line);
  if (frame.type === 'hello_ok') continue;
  if (frame.type === 'cancel') {
    if (!pending || frame.id !== pending.id || frame.reason !== 'deadline') process.exit(2);
    const { id, op } = pending;
    pending = undefined;
    if (op === 'blocked') continue;
    if (op === 'duplicate') {
      send({ type: 'response', id, ok: false, error: { code: 'CANCELED' } }, response(id, 'duplicate'));
    } else {
      send({ type: 'progress', id, text: 'late progress' }, response(id, 'late success'));
    }
  } else if (frame.type === 'request' && !pending) {
    if (frame.op === 'probe') send(response(frame.id, 'reused'));
    else if (frame.op === 'setup') send(response(frame.id, { tools: [], commands: [], hooks: ['session_open'] }));
    else if (frame.op === 'session_open') send(response(frame.id, null));
    else pending = frame;
  } else {
    process.exit(3);
  }
}
