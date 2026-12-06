/**
 * Zero-dependency helper wrappers for first-party Zpi JS/TS plugins.
 * Works on Node 20+ (.mjs) and Node 22.18+/24+ (.mts with native strip-types).
 */

/** @type {import('./index.d.ts').definePlugin} */
export function definePlugin(setup) {
  if (typeof setup !== 'function') {
    throw new TypeError('definePlugin expects a setup(api) function');
  }
  return setup;
}

/** @type {import('./index.d.ts').defineTool} */
export function defineTool(definition) {
  return definition;
}

/** @type {import('./index.d.ts').defineCommand} */
export function defineCommand(definition) {
  return definition;
}
