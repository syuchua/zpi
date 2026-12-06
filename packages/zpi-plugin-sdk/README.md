# `@zpi/plugin-sdk`

Zero-dependency TypeScript declarations and tiny authoring helpers for first-party Zpi JS/TS plugins (API v1).

- Plain `.mjs` plugins run on **Node 20+**.
- Native `.mts` TypeScript plugins run directly without a build step on **Node 22.18+ / 24+**.
- Manifest format is validated by [`docs/spec/zpi-plugin-manifest.schema.json`](../../docs/spec/zpi-plugin-manifest.schema.json).

## Quickstart

```sh
zpi plugin init ./my-plugin --ts
zpi plugin add ./my-plugin
```

Or author directly using `@zpi/plugin-sdk`:

```ts
import { definePlugin } from '@zpi/plugin-sdk';

export default definePlugin((api) => {
  api.tool({
    name: 'echo',
    description: 'Echo a message',
    parameters: {
      type: 'object',
      properties: { text: { type: 'string' } },
      required: ['text'],
      additionalProperties: false,
    },
    run: ({ text }) => ({ text: String(text) }),
  });

  api.on('turn_end', (event, ctx) => {
    // Observe completed turns without blocking the main agent
    void event.hasToolCalls;
    void ctx.session.cwd;
  });
});
```
