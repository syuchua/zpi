#!/usr/bin/env node
// Read-only capability probe of the locally installed pi SDK package.
// Never loads credentials, performs network IO, or scans extension locations.
import { readFileSync } from 'node:fs';
import { resolve, join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { loadPiAi } from '../../runtime/js/pi-sdk.mjs';
const root = resolve(process.argv[2] ?? process.env.ZPI_PI_SDK ?? '');
if (!process.argv[2] && !process.env.ZPI_PI_SDK) throw new Error('Provide explicit SDK package directory');
const manifest = JSON.parse(readFileSync(join(root, 'package.json'), 'utf8'));
if (manifest.name !== '@earendil-works/pi-coding-agent' || typeof manifest.version !== 'string') throw new Error('InvalidPiSdkManifest');
const sdk = await import(pathToFileURL(join(root, 'dist/index.js')).href);
const loader = await import(pathToFileURL(join(root, 'dist/core/extensions/index.js')).href);
const { api: ai, version: piAiVersion } = await loadPiAi(root, manifest.version);
for (const key of ['createExtensionRuntime', 'ExtensionRunner', 'createEventBus']) if (typeof sdk[key] !== 'function') throw new Error(`MissingSdkExport:${key}`);
const runnerMethods = ['getAllRegisteredTools', 'getToolDefinition', 'getExtensionPaths', 'bindCore', 'setUIContext',
  'onError', 'emit', 'emitInput', 'emitToolCall', 'emitToolResult', 'createToolContext', 'invalidate'];
if (typeof loader.loadExtensions !== 'function' || runnerMethods.some(name => typeof sdk.ExtensionRunner.prototype[name] !== 'function') ||
    typeof ai.validateToolArguments !== 'function') throw new Error('MissingExtensionCapabilities');
process.stdout.write(JSON.stringify({ package: manifest.name, version: manifest.version, piAiVersion,
  loaderExportedInternally: true, capabilities: ['createExtensionRuntime', 'ExtensionRunner', 'createEventBus', 'loadExtensions', 'validateToolArguments'],
  validator: true, dependencies: ['jiti', 'typebox'] }) + '\n');
