import { existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';

const MAX_ENTRIES = 200;
const MAX_KEY_BYTES = 128;
const MAX_VALUE_BYTES = 8 * 1024;

function storePath(cwd) {
  return join(cwd, '.zpi', 'memory.json');
}

function loadStore(cwd) {
  const path = storePath(cwd);
  if (!existsSync(path)) {
    return { version: 1, entries: {}, stats: { turns: 0, lastTurnAt: null } };
  }
  try {
    const parsed = JSON.parse(readFileSync(path, 'utf8'));
    if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
      return { version: 1, entries: {}, stats: { turns: 0, lastTurnAt: null } };
    }
    const entries = parsed.entries && typeof parsed.entries === 'object' && !Array.isArray(parsed.entries)
      ? parsed.entries
      : {};
    const stats = parsed.stats && typeof parsed.stats === 'object' && !Array.isArray(parsed.stats)
      ? { turns: Number(parsed.stats.turns) || 0, lastTurnAt: parsed.stats.lastTurnAt ?? null }
      : { turns: 0, lastTurnAt: null };
    return { version: 1, entries, stats };
  } catch {
    return { version: 1, entries: {}, stats: { turns: 0, lastTurnAt: null } };
  }
}

function saveStore(cwd, data) {
  const path = storePath(cwd);
  mkdirSync(dirname(path), { recursive: true, mode: 0o700 });
  const tmp = `${path}.${process.pid}.tmp`;
  writeFileSync(tmp, JSON.stringify(data, null, 2) + '\n', { mode: 0o600 });
  renameSync(tmp, path);
}

function normalizeKey(raw) {
  const key = String(raw ?? '').trim();
  if (!key || Buffer.byteLength(key) > MAX_KEY_BYTES) {
    throw new Error('Memory key must be 1..128 bytes');
  }
  return key;
}

export default function setup(api) {
  api.tool({
    name: 'remember',
    description: 'Save or update a persistent workspace memory note across Zpi sessions.',
    parameters: {
      type: 'object',
      properties: {
        key: { type: 'string', description: 'Short topic key (e.g. build-command, style-rule)' },
        value: { type: 'string', description: 'Concise fact or preference to remember' },
        tags: { type: 'array', items: { type: 'string' }, description: 'Optional searchable tags' },
      },
      required: ['key', 'value'],
      additionalProperties: false,
    },
    run: ({ key, value, tags }, context) => {
      const cleanKey = normalizeKey(key);
      const cleanVal = String(value ?? '').trim();
      if (!cleanVal || Buffer.byteLength(cleanVal) > MAX_VALUE_BYTES) {
        throw new Error('Memory value must be 1..8192 bytes');
      }
      const cleanTags = Array.isArray(tags)
        ? tags.map((t) => String(t).trim()).filter(Boolean).slice(0, 12)
        : [];
      const store = loadStore(context.session.cwd);
      const keys = Object.keys(store.entries);
      if (!Object.hasOwn(store.entries, cleanKey) && keys.length >= MAX_ENTRIES) {
        throw new Error(`Memory store limit reached (${MAX_ENTRIES} entries)`);
      }
      store.entries[cleanKey] = {
        value: cleanVal,
        tags: cleanTags,
        updatedAt: new Date().toISOString(),
      };
      saveStore(context.session.cwd, store);
      return {
        text: `Remembered "${cleanKey}" (${Object.keys(store.entries).length} total memories in workspace).`,
        details: { key: cleanKey, count: Object.keys(store.entries).length },
      };
    },
  });

  api.tool({
    name: 'recall',
    description: 'Search or list persistent workspace memories saved in previous sessions.',
    parameters: {
      type: 'object',
      properties: {
        query: { type: 'string', description: 'Optional case-insensitive filter across keys, values, and tags' },
      },
      additionalProperties: false,
    },
    run: ({ query }, context) => {
      const store = loadStore(context.session.cwd);
      const needle = typeof query === 'string' ? query.trim().toLowerCase() : '';
      const matches = Object.entries(store.entries).filter(([k, item]) => {
        if (!needle) return true;
        if (k.toLowerCase().includes(needle)) return true;
        if (String(item?.value ?? '').toLowerCase().includes(needle)) return true;
        if (Array.isArray(item?.tags) && item.tags.some((t) => String(t).toLowerCase().includes(needle))) return true;
        return false;
      });
      if (matches.length === 0) {
        return {
          text: needle ? `No workspace memories matched "${query}".` : 'No workspace memories saved yet.',
          details: { count: 0, turns: store.stats.turns },
        };
      }
      const lines = matches.map(([k, item]) => {
        const tagText = Array.isArray(item.tags) && item.tags.length > 0 ? ` [${item.tags.join(', ')}]` : '';
        return `- ${k}${tagText}: ${item.value}`;
      });
      return {
        text: `Workspace memories (${matches.length}):\n${lines.join('\n')}`,
        details: { count: matches.length, turns: store.stats.turns },
      };
    },
  });

  api.tool({
    name: 'forget',
    description: 'Delete a saved workspace memory entry by key.',
    parameters: {
      type: 'object',
      properties: {
        key: { type: 'string', description: 'Exact memory key to remove' },
      },
      required: ['key'],
      additionalProperties: false,
    },
    run: ({ key }, context) => {
      const cleanKey = normalizeKey(key);
      const store = loadStore(context.session.cwd);
      if (!Object.hasOwn(store.entries, cleanKey)) {
        return { text: `Memory "${cleanKey}" not found.`, details: { removed: false } };
      }
      delete store.entries[cleanKey];
      saveStore(context.session.cwd, store);
      return { text: `Forgot "${cleanKey}".`, details: { removed: true, remaining: Object.keys(store.entries).length } };
    },
  });

  api.command({
    name: 'list',
    description: 'List persistent memories saved for this workspace',
    run: (argumentsText, context) => {
      const store = loadStore(context.session.cwd);
      const needle = argumentsText.trim().toLowerCase();
      const entries = Object.entries(store.entries).filter(([k, item]) => {
        if (!needle) return true;
        return k.toLowerCase().includes(needle) || String(item?.value ?? '').toLowerCase().includes(needle);
      });
      if (entries.length === 0) {
        return { text: `No workspace memories (recorded turns: ${store.stats.turns}).` };
      }
      const lines = entries.map(([k, item]) => `  - ${k}: ${item.value}`);
      return { text: `Workspace memories (${entries.length}, turns: ${store.stats.turns}):\n${lines.join('\n')}` };
    },
  });

  api.command({
    name: 'clear',
    description: 'Clear all saved memories for this workspace',
    run: (_argumentsText, context) => {
      const store = loadStore(context.session.cwd);
      const count = Object.keys(store.entries).length;
      store.entries = {};
      saveStore(context.session.cwd, store);
      return { text: `Cleared ${count} workspace memory entries.` };
    },
  });

  api.on('turn_end', (_event, context) => {
    const store = loadStore(context.session.cwd);
    store.stats.turns = (store.stats.turns || 0) + 1;
    store.stats.lastTurnAt = new Date().toISOString();
    saveStore(context.session.cwd, store);
  });
}
