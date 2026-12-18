import { createPanel } from './panel.mjs';

const el = id => document.getElementById(id);
const messages = el('messages');
const status = el('status');
const prompt = el('prompt');
let token, state, busy = false, refreshPanel;

async function request(action, body, signal) {
  const response = await fetch('/api/' + action, {
    method: 'POST', signal, credentials: 'omit', redirect: 'error',
    headers: { Authorization: 'Bearer ' + token, 'Content-Type': 'application/json' },
    body: JSON.stringify(body ?? {}),
  });
  if (!response.ok) throw new Error((await response.json()).error);
  return response;
}
const api = async (action, body) => (await request(action, body)).json();
function node(tag, text = '') {
  const item = document.createElement(tag);
  item.textContent = text;
  return item;
}
function bottom() { messages.scrollTop = messages.scrollHeight; }
function message(label, text) {
  const card = node('article');
  const body = node('div', text);
  card.append(node('strong', label), body);
  messages.append(card);
  return body;
}
function copyButton(body) {
  const copy = node('button', 'Copy Markdown');
  copy.onclick = async () => {
    try { await navigator.clipboard.writeText(body.textContent); copy.textContent = 'Copied'; }
    catch { copy.textContent = 'Select text to copy'; }
  };
  body.before(copy);
}
function tool(name, text) {
  const item = node('details');
  item.append(node('summary', name), node('pre', text));
  messages.append(item);
  return item;
}

function lock(value) {
  busy = value;
  for (const [id, command] of Object.entries({
    history: 'list_sessions', new: 'new_session', model: 'set_model', thinking: 'set_thinking_level',
  })) el(id).disabled = value || !state.commands.includes(command);
  el('send').disabled = value;
}
function render(snapshot) {
  state = snapshot;
  el('project').textContent = state.root;
  document.title = state.root + ' · Zpi';
  el('policy').textContent = state.security + ' · ' + state.sandbox.replaceAll('_', '-');
  el('model').textContent = state.model.provider + '/' + state.model.id + ' ▾';
  el('thinking').value = state.thinking;
  messages.replaceChildren();
  if (!state.total) {
    const intro = node('div');
    intro.id = 'intro';
    intro.append(node('small', 'LOCAL RPC / ZPI ' + state.version), node('h1', 'Work in ' + state.root),
      node('p', 'Explore files, ask for an edit and review the changes. Zpi will show any permission requests here.'));
    messages.append(intro);
  } else {
    if (state.total > state.messages.length) messages.append(node('small', 'Showing the latest 60 messages.'));
    for (const item of state.messages) {
      if (item.role === 'tool_result') tool(item.name || 'Tool', item.text);
      else if (item.text) {
        const body = message(item.role === 'user' ? 'You' : 'Zpi', item.text);
        if (item.role === 'assistant') copyButton(body);
      }
    }
  }
  lock(false);
  bottom();
  status.textContent = state.session || 'In memory';
  prompt.focus();
}
el('pair').onsubmit = async event => {
  event.preventDefault();
  if (token) return;
  token = el('code').value.trim();
  try {
    const snapshot = await api('state');
    el('code').value = '';
    el('pair').hidden = true;
    el('controls').hidden = el('desk').hidden = false;
    render(snapshot);
    refreshPanel = createPanel(api, snapshot);
  } catch (error) { token = ''; el('pairError').textContent = error.message; }
};

async function change(action, params) {
  if (busy) return;
  lock(true);
  try { render(await api(action, params)); }
  catch (error) { status.textContent = error.message; el('thinking').value = state.thinking; }
  finally { lock(false); }
}
for (const level of ['off', 'minimal', 'low', 'medium', 'high', 'xhigh', 'max']) {
  el('thinking').add(new Option('Thinking · ' + level, level));
}
el('thinking').onchange = event => change('thinking', { level: event.target.value });
el('new').onclick = () => change('new');
async function choose(sessions) {
  lock(true);
  try {
    const items = await api(sessions ? 'sessions' : 'models');
    el('title').textContent = sessions ? 'Workspace sessions' : 'Choose model';
    const filter = el('filter');
    filter.value = '';
    filter.oninput = () => {
      const list = el('options');
      list.replaceChildren();
      for (const item of items) {
        const label = sessions ? (item.preview || item.basename) + ' · ' + item.messageCount + ' messages'
          : item.provider + '/' + item.id;
        if (!label.toLowerCase().includes(filter.value.toLowerCase())) continue;
        const button = node('button', label);
        button.onclick = () => {
          el('picker').close();
          if (sessions) void change('resume', { session: item.basename });
          else void change('model', { id: item.id, provider: item.provider });
        };
        list.append(button);
      }
      if (!list.childElementCount) list.append(node('p', 'No matching entries.'));
    };
    filter.oninput();
    el('picker').showModal();
    filter.focus();
  } catch (error) { status.textContent = error.message; }
  finally { lock(false); }
}
el('history').onclick = () => choose(true);
el('model').onclick = () => choose(false);
el('closePicker').onclick = () => el('picker').close();

function approval(event) {
  const card = node('section');
  card.append(node('strong', event.capability + ' · ' + event.source),
    node('pre', event.target || event.targetKind));
  for (const [decision, label] of [['deny', 'Deny'], ['allow_once', 'Allow once'], ['allow_session', 'Allow session']]) {
    if (!event.scopeOptions.includes(decision)) continue;
    const button = node('button', label);
    button.onclick = async () => {
      for (const option of card.querySelectorAll('button')) option.disabled = true;
      try { await api('approval', { requestId: event.requestId, decision }); card.remove(); }
      catch (error) {
        status.textContent = error.message;
        for (const option of card.querySelectorAll('button')) option.disabled = false;
      }
    };
    card.append(button);
  }
  el('approvals').append(card);
}

async function* events(response) {
  const reader = response.body.pipeThrough(new TextDecoderStream()).getReader();
  let buffer = '';
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) return;
      buffer += value;
      const lines = buffer.split('\n');
      buffer = lines.pop();
      for (const line of lines) yield JSON.parse(line);
    }
  } finally { await reader.cancel().catch(() => {}); }
}

el('compose').onsubmit = async event => {
  event.preventDefault();
  const text = prompt.value;
  if (busy || !text.trim()) return;
  const tools = new Map();
  const controller = new AbortController();
  el('stop').onclick = () => controller.abort();
  el('send').hidden = true;
  el('stop').hidden = false;
  lock(true);
  prompt.value = '';
  el('intro')?.remove();
  message('You', text);
  bottom();
  status.textContent = 'Working…';
  let reply;
  try {
    const response = await request('turn', { text }, controller.signal);
    for await (const item of events(response)) {
      const follow = messages.scrollHeight - messages.scrollTop - messages.clientHeight < 50;
      if (item.type === 'delta') {
        if (!reply) { reply = message('Zpi'); copyButton(reply); }
        reply.append(item.text);
      } else if (item.type === 'tool') {
        reply = null;
        tools.set(item.id, tool(item.name, item.args));
      } else if (item.type === 'result') {
        const card = tools.get(item.id);
        if (card) {
          card.firstChild.append(item.failed ? ' · Failed' : ' · Done');
          card.append(node('pre', item.text));
        }
      } else if (item.type === 'approval_request') approval(item);
      else if (item.type === 'error') throw new Error(item.text);
      else if (item.type === 'done') {
        status.textContent = item.usage?.totalTokens ? item.usage.totalTokens + ' tokens' : 'Done';
        return;
      }
      if (follow) bottom();
    }
    throw new Error('Bridge disconnected.');
  } catch (error) {
    const reason = controller.signal.aborted ? 'Stopped.' : error.message;
    messages.append(node('small', reason));
    status.textContent = reason;
    bottom();
  } finally {
    el('approvals').replaceChildren();
    lock(false);
    el('send').hidden = false;
    el('stop').hidden = true;
    refreshPanel();
    prompt.focus();
  }
};
prompt.onkeydown = event => {
  if (event.key === 'Enter' && !event.shiftKey && !event.isComposing) {
    event.preventDefault();
    el('compose').requestSubmit();
  }
};
