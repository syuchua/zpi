/** @param {import('./zpi-plugin.d.ts').PluginApi} api */
export default function setup(api) {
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

  api.on('session_open', ({ reason }, context) => {
    console.error(`hello plugin opened session (${reason}): ${context.session.id}`);
  });
}
