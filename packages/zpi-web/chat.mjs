// A turn is committed only when the caller accepts the new snapshot.
// The credential stays in the transport and never enters the WASM session.
export class ChatError extends Error {}

export function validateEndpoint(value) {
  const url = URL.parse(value);
  const local = url && ['localhost', '127.0.0.1', '[::1]'].includes(url.hostname);
  if (!url || url.username || url.password || url.search || url.hash ||
      !(url.protocol === 'https:' || (url.protocol === 'http:' && local))) {
    throw new ChatError('Use a full HTTPS or loopback URL without credentials, query or fragment.');
  }
  return url.href;
}

export async function runTurn(runtime, { endpoint, model, key, text, state }, onDelta, signal) {
  const url = validateEndpoint(endpoint);
  if (!model.trim() || !text.trim()) throw new ChatError('Enter a model and a message.');
  const session = runtime.createSession({
    provider: 'openai', endpoint: url, model, context_mode: 'off', compaction: false, tools: [],
  });
  try {
    if (state) session.importState(state);
    const result = await session.runTurn({ text }, {
      maxSteps: 2,
      async transport(request, feed) {
        if (request.url !== url) throw new ChatError('Unexpected provider endpoint.');
        const headers = new Headers(request.headers);
        if (key) headers.set('Authorization', 'Bearer ' + key);
        const response = await fetch(url, {
          method: 'POST', headers, body: request.body, signal,
          credentials: 'omit', redirect: 'error', cache: 'no-store', referrerPolicy: 'no-referrer',
        });
        if (!response.ok) throw new ChatError('Provider returned HTTP ' + response.status + '.');
        if (!response.body) throw new ChatError('The provider returned no stream.');
        const reader = response.body.getReader();
        try {
          while (true) {
            const { done, value } = await reader.read();
            if (done) break;
            feed(value);
          }
        } finally {
          await reader.cancel().catch(() => {});
        }
      },
      onEvent(event) {
        if (event.type === 'text_delta') onDelta(event.text);
      },
      onAction(action) {
        if (action.action === 'tool_calls') throw new ChatError('Tools are disabled in this preview.');
      },
    });
    if (!result.text) throw new ChatError('The provider returned no assistant text.');
    return { text: result.text, state: session.exportState() };
  } finally {
    session.destroy();
  }
}
