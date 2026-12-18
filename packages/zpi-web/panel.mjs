const el = id => document.getElementById(id);
const parent = path => path.split('/').slice(0, -1).join('/');
function row(label, title, open) {
  const button = document.createElement('button');
  const badge = document.createElement('code');
  badge.textContent = label;
  button.append(badge, title);
  button.onclick = open;
  return button;
}

// Gutter labels are CSS-generated to keep line numbers out of copied text.
function renderDiff(patch) {
  const fragment = document.createDocumentFragment();
  let before, after, added = 0, removed = 0;
  const lines = patch.replace(/\n$/, '').split('\n', 5001);
  for (const line of lines.slice(0, 5000)) {
    const span = document.createElement('span');
    const hunk = /^@@ -(\d+)(?:,\d+)? \+(\d+)/.exec(line);
    if (line.startsWith('diff --git')) before = after = undefined;
    if (hunk) {
      before = Number(hunk[1]);
      after = Number(hunk[2]);
      span.className = 'hunk';
    } else if (before !== undefined) {
      if (line.startsWith('+')) {
        span.className = 'added';
        span.dataset.line = after++;
        added++;
      } else if (line.startsWith('-')) {
        span.className = 'removed';
        span.dataset.line = before++;
        removed++;
      } else if (line.startsWith(' ')) {
        span.dataset.line = after++;
        before++;
      }
    }
    span.textContent = line;
    fragment.append(span);
  }
  el('diff').replaceChildren(fragment);
  el('notice').textContent = '+' + added + '  −' + removed + (lines.length > 5000 ? ' · Showing the first 5,000 lines' : '');
}

export function createPanel(api, state) {
  const editor = el('editor');
  const panel = el('panel');
  const notice = el('notice');
  const entries = el('entries');
  let view = 'list', path = '', baseline = '', version, crlf, generation = 0, saving = false;
  const dirty = () => view === 'read' && (version === null || editor.value !== baseline);
  const refresh = () => show(view, path);
  const toggle = hidden => { panel.hidden = hidden; el('desk').classList.toggle('single', hidden); };
  const update = () => {
    el('save').disabled = !dirty() || saving;
    el('path').textContent = (path || (view === 'changes' ? 'Working tree · HEAD' : state.root)) + (dirty() ? ' *' : '');
    el('path').title = path;
  };

  async function show(next, target, create = false) {
    if (saving || (dirty() && !confirm('Discard unsaved changes?'))) return;
    const id = ++generation;
    notice.textContent = 'Loading…';
    try {
      const data = create ? { text: '', version: null } : await api(next, { path: target });
      if (id !== generation) return;
      view = next;
      path = target;
      entries.replaceChildren();
      notice.textContent = '';
      editor.hidden = view !== 'read';
      el('diff').hidden = view !== 'diff';
      entries.hidden = !editor.hidden || !el('diff').hidden;
      el('browse').ariaPressed = String(view === 'list' || view === 'read');
      el('changes').ariaPressed = String(view === 'diff' || view === 'changes');
      el('add').hidden = view !== 'list' || !state.edit;
      el('reference').hidden = editor.hidden || create;
      el('save').hidden = editor.hidden || !state.edit;
      el('back').disabled = !path;
      if (view === 'read') {
        version = data.version;
        crlf = data.text.includes('\r\n') && !data.text.replaceAll('\r\n', '').includes('\n');
        const mixed = data.text.includes('\r') && (!crlf || data.text.replaceAll('\r\n', '').includes('\r'));
        editor.readOnly = !state.edit || mixed;
        el('save').hidden = editor.readOnly;
        editor.value = data.text;
        baseline = editor.value;
        notice.textContent = mixed ? 'Mixed line endings · read-only' : state.edit ? '' : 'Read-only · start with --edit to save';
        if (create) editor.focus();
      } else if (view === 'diff') {
        renderDiff(data.patch || 'No net changes against HEAD.');
      } else {
        if (view === 'list' && path) entries.append(row('↑', '..', () => show('list', parent(path))));
        for (const item of data.entries) {
          if (view === 'changes') {
            entries.append(row(item.status, item.path, () => show('diff', item.path)));
          } else {
            const full = path ? path + '/' + item.name : item.name;
            entries.append(row(item.folder ? '▸' : '·', item.name, () => show(item.folder ? 'list' : 'read', full)));
          }
        }
        if (!data.entries.length) notice.textContent = view === 'changes' ? 'No visible changes.' : 'No visible files.';
        if (data.more) notice.textContent = 'Showing the first 500 entries.';
      }
      update();
      for (const area of [entries, editor, el('diff')]) area.scrollTop = area.scrollLeft = 0;
    } catch (error) {
      if (id === generation) notice.textContent = error.message;
    }
  }

  async function save() {
    if (saving || !dirty() || editor.readOnly) return;
    saving = true;
    ++generation;
    const draft = editor.value;
    update();
    try {
      const text = crlf ? draft.replaceAll('\n', '\r\n') : draft;
      const result = await api('save', { path, text, version });
      version = result.version;
      baseline = draft;
      notice.textContent = 'Saved.';
      el('reference').hidden = false;
    } catch (error) { notice.textContent = error.message; }
    finally { saving = false; update(); }
  }

  editor.oninput = () => { ++generation; notice.textContent = ''; update(); };
  editor.onkeydown = event => {
    if ((event.ctrlKey || event.metaKey) && event.key === 's') { event.preventDefault(); void save(); }
  };
  window.addEventListener('beforeunload', event => {
    if (dirty()) { event.preventDefault(); event.returnValue = true; }
  });
  el('files').onclick = () => toggle(!panel.hidden);
  el('closePanel').onclick = () => toggle(true);
  el('browse').onclick = () => show('list', parent(path));
  el('changes').onclick = () => show('changes', '');
  el('refresh').onclick = refresh;
  el('back').onclick = () => view === 'diff' ? show('changes', '') : show('list', parent(path));
  el('save').onclick = save;
  el('add').onclick = () => {
    const name = window.prompt('File name');
    if (!name) return;
    if (/^[.]|[\\/:]/.test(name)) { notice.textContent = 'Choose a visible file name.'; return; }
    void show('read', path ? path + '/' + name : name, true);
  };
  el('reference').onclick = () => {
    const prompt = el('prompt');
    prompt.setRangeText(JSON.stringify(path) + ' ', prompt.selectionStart, prompt.selectionEnd, 'end');
    if (matchMedia('(max-width: 780px)').matches) toggle(true);
    prompt.focus();
  };
  toggle(matchMedia('(max-width: 780px)').matches);
  void refresh();
  return () => {
    if (view === 'read') {
      if (version !== null) notice.textContent = 'The agent may have changed this file. Refresh to reload.';
    } else if (!panel.hidden) void refresh();
  };
}
