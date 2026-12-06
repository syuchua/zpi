# `@zpi/rpc-sdk`

Zero-dependency TypeScript/JavaScript client for `zpi --mode rpc`.

## Usage

```js
import { ZpiRpcClient } from './packages/zpi-rpc-sdk/index.mjs';

const client = new ZpiRpcClient({
  binary: 'zpi',
  args: ['--no-session'],
  cwd: process.cwd(),
});

const init = await client.start();
console.log('Connected:', init.protocolVersion, init.commands);

client.on('provider_event', (ev) => {
  if (ev.event?.text_delta) process.stdout.write(ev.event.text_delta);
});

await client.setPlanMode(true);
const state = await client.getState();
console.log('Plan mode:', state.planMode, 'Todos:', state.todoCount);

await client.close();
```
