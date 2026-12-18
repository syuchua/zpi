import { validateEndpoint } from './chat.mjs';

const byId = id => document.getElementById(id);
const [settings, endpoint, model, key, prompt, messages, status, intro, send, stop, reset, target] =
  'settings endpoint model key prompt messages status intro send stop reset target'.split(' ').map(byId);
const form = prompt.form;
let worker;
let pending;

function bubble(label, text) {
  const article = document.createElement('article');
  const heading = document.createElement('strong');
  heading.textContent = label;
  const body = document.createElement('div');
  body.textContent = text;
  article.append(heading, body);
  messages.append(article);
  return body;
}

function finish(error) {
  if (error) {
    prompt.value = pending.question.textContent;
    pending.question.parentNode.remove();
    pending.reply.parentNode.remove();
    settings.open = true;
  }
  pending = null;
  intro.hidden = !!messages.querySelector('article');
  endpoint.disabled = model.disabled = !intro.hidden;
  key.disabled = reset.disabled = prompt.disabled = send.hidden = false;
  stop.hidden = true;
  status.textContent = error || '';
  prompt.focus();
}

function startWorker() {
  const host = new Worker('./worker.mjs', { type: 'module' });
  host.onerror = () => {
    host.terminate();
    worker = null;
    finish('Worker unavailable. Start a new chat and check the WASM installation.');
    send.disabled = true;
  };
  host.onmessage = ({ data }) => {
    if (data.type === 'error') return finish(data.text);
    const follow = messages.scrollHeight - messages.scrollTop - messages.clientHeight < 48;
    const reply = pending.reply;
    if (data.type === 'delta') {
      reply.append(data.text);
    } else if (data.type === 'done') {
      reply.textContent = data.text;
      const copy = document.createElement('button');
      copy.textContent = 'Copy Markdown';
      copy.onclick = async () => {
        try {
          await navigator.clipboard.writeText(data.text);
          copy.textContent = 'Copied';
        } catch {
          copy.textContent = 'Select text to copy';
        }
      };
      reply.before(copy);
      finish();
    }
    if (follow) messages.scrollTop = messages.scrollHeight;
  };
  return host;
}

form.onsubmit = event => {
  event.preventDefault();
  if (pending || !prompt.value.trim() || send.disabled) return;
  let url;
  try {
    url = validateEndpoint(endpoint.value.trim());
    if (!model.value.trim()) throw new Error('Enter a model ID.');
    worker ??= startWorker();
  } catch (error) {
    settings.open = true;
    status.textContent = error.message;
    return;
  }
  const text = prompt.value;
  settings.open = false;
  target.textContent = model.value.trim() + ' · ' + new URL(url).host;
  intro.hidden = true;
  pending = { question: bubble('You', text), reply: bubble('Zpi', '') };
  messages.scrollTop = messages.scrollHeight;
  prompt.value = '';
  endpoint.disabled = model.disabled = key.disabled = reset.disabled = prompt.disabled = send.hidden = true;
  stop.hidden = false;
  status.textContent = 'Receiving response…';
  worker.postMessage({ endpoint: url, model: model.value.trim(), key: key.value.trim(), text });
};

prompt.onkeydown = event => {
  if (event.key === 'Enter' && !event.shiftKey && !event.isComposing) {
    event.preventDefault();
    form.requestSubmit();
  }
};
endpoint.oninput = () => { key.value = ''; };
stop.onclick = () => worker.postMessage({ type: 'stop' });
reset.onclick = () => {
  worker?.terminate();
  worker = null;
  messages.replaceChildren(intro);
  intro.hidden = endpoint.disabled = model.disabled = send.disabled = false;
  key.value = prompt.value = status.textContent = '';
  target.textContent = 'Chat Completions';
  settings.open = true;
  prompt.focus();
};

// Keep native controls on the bridge's own origin. No extension host permissions.
const bridge = byId('bridge');
const address = byId('address');
byId('workspace').onclick = () => bridge.showModal();
byId('cancelBridge').onclick = () => bridge.close();
address.oninput = () => address.setCustomValidity('');
address.form.onsubmit = event => {
  const value = address.value.trim();
  if (!/^http:\/\/127\.0\.0\.1:\d{1,5}\/?$/.test(value) || !URL.canParse(value)) {
    event.preventDefault();
    address.setCustomValidity('Paste the loopback URL printed by Zpi Web.');
    address.reportValidity();
    return;
  }
  window.open(value, '_blank', 'noopener,noreferrer');
};
