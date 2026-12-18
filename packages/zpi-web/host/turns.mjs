import { WebError } from './files.mjs';

// Exactly one RPC worker owns the workspace. End HTTP streaming only at the
// settlement barrier so a new prompt cannot race a pending tool or approval.
export function connectTurns(rpc) {
  let current;
  const approvals = new Set();

  function finish(event) {
    if (!current) return;
    const turn = current;
    current = null;
    approvals.clear();
    clearTimeout(turn.timer);
    turn.response.end(JSON.stringify(event) + '\n');
  }

  function abort() {
    if (!current) return;
    if (!current.aborting) {
      approvals.clear();
      current.aborting = rpc.abort().catch(() => rpc.close());
    }
    return current.aborting;
  }

  function send(event) {
    if (!current || current.aborting) return;
    const line = JSON.stringify(event) + '\n';
    current.bytes += Buffer.byteLength(line);
    if (current.bytes > 8 * 1024 * 1024 || current.response.writableLength > 1024 * 1024) {
      current.failure = 'Turn output limit exceeded.';
      void abort();
      return;
    }
    current.response.write(line);
  }

  rpc.on('error', () => {}); // SDK also emits named events. Handle the envelope below.
  rpc.on('protocol_error', () => { void abort(); });
  rpc.on('exit', () => finish({ type: 'error', text: 'Zpi exited. Restart the bridge.' }));
  rpc.on('event', event => {
    if (!current) return;
    switch (event.type) {
      case 'provider_event':
        if (typeof event.event.text_delta === 'string') send({ type: 'delta', text: event.event.text_delta });
        break;
      case 'tool_execution_start':
        send({ type: 'tool', id: event.id, name: event.name, args: JSON.stringify(event.arguments ?? {}).slice(0, 8192) });
        break;
      case 'tool_execution_end':
        send({ type: 'result', id: event.id, failed: event.result.is_error, text: event.result.text?.slice(0, 16384) });
        break;
      case 'approval_request':
        approvals.add(event.requestId);
        send(event);
        break;
      case 'error':
        current.failure ??= event.error_code || 'Turn failed.';
        break;
      case 'turn_end':
        current.usage = event.usage;
        break;
      case 'agent_settled':
        if (current.failure || event.aborted) finish({ type: 'error', text: current.failure || 'Stopped.' });
        else finish({ type: 'done', usage: current.usage });
        break;
    }
  });

  function start(response, text) {
    if (current) throw new WebError('Another turn is running.', 409);
    if (typeof text !== 'string' || !text.trim() || Buffer.byteLength(JSON.stringify(text)) > 256 * 1024) {
      throw new WebError('Enter a message up to 256 KiB.');
    }
    const turn = current = { response, bytes: 0 };
    turn.timer = setTimeout(() => { turn.failure = 'Turn timed out.'; void abort(); }, 15 * 60_000);
    response.on('close', () => { if (current === turn) void abort(); });
    response.writeHead(200, { 'Content-Type': 'application/x-ndjson' });
    response.flushHeaders();
    rpc.prompt(text).then(reply => {
      if (current === turn && reply.disposition !== 'started') finish({ type: 'done' });
    }).catch(error => {
      if (current === turn) finish({ type: 'error', text: error.code || 'Prompt failed.' });
    });
  }

  async function approve({ requestId, decision }) {
    if (!['deny', 'allow_once', 'allow_session'].includes(decision) || !approvals.delete(requestId)) {
      throw new WebError('Invalid or expired approval.');
    }
    try { await rpc.approvalResponse(requestId, decision); }
    catch (error) { await abort(); throw error; }
  }

  return { start, approve, abort, busy: () => !!current };
}
