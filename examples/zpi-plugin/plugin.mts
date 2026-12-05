import type { PluginApi } from './zpi-plugin.d.ts';

export default function setup(api: PluginApi): void {
  api.tool({
    name: 'greet',
    description: 'Greet someone by name',
    parameters: {
      type: 'object',
      properties: { name: { type: 'string' } },
      required: ['name'],
      additionalProperties: false,
    },
    run: ({ name }, context) => {
      context.progress(`Preparing a greeting for ${name}`);
      return { text: `Hello, ${name}!` };
    },
  });

  api.command({
    name: 'about',
    description: 'Show information about this example plugin',
    run: (argumentsText) => ({ text: `Hello example plugin. Arguments: ${argumentsText}` }),
  });
}
