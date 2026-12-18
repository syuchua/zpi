import { ZpiWasmRuntime } from './core.mjs';
import { ChatError, runTurn } from './chat.mjs';

let runtime;
let state;
let active;

self.onmessage = async ({ data }) => {
  if (data.type === 'stop') {
    active?.abort();
    return;
  }
  if (active) return;
  const controller = new AbortController();
  active = controller;
  try {
    if (!runtime) {
      const response = await fetch('./zpi-core.wasm', { signal: controller.signal });
      if (!response.ok) throw new ChatError('WebAssembly module unavailable. Rebuild Zpi Web.');
      runtime = await ZpiWasmRuntime.load(await response.arrayBuffer());
    }
    controller.signal.throwIfAborted();
    const result = await runTurn(runtime, { ...data, state }, text => {
      self.postMessage({ type: 'delta', text });
    }, controller.signal);
    controller.signal.throwIfAborted();
    state = result.state;
    self.postMessage({ type: 'done', text: result.text });
  } catch (error) {
    // Never echo server bodies, headers, or the raw request to the page.
    const text = controller.signal.aborted ? 'Stopped. Your message is back in the editor.'
      : error instanceof ChatError ? error.message
      : 'Could not read the stream. Check the endpoint, CORS and Chat Completions support.';
    self.postMessage({ type: 'error', text });
  } finally {
    active = null;
  }
};
