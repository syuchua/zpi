export type JsonValue = null | boolean | number | string | JsonValue[] | { [key: string]: JsonValue };
export type JsonSchema = { [key: string]: JsonValue };
export type SessionReason = 'startup' | 'new' | 'resume' | 'exit';

export interface SessionView {
  readonly id: string;
  readonly cwd: string;
}

export interface SessionContext {
  readonly session: SessionView;
}

export interface OperationContext extends SessionContext {
  readonly signal: AbortSignal;
  progress(text: string): void;
}

export interface ToolResult {
  text: string;
  details?: JsonValue;
}

export interface CommandResult {
  text: string;
}

export interface ToolDefinition<Args extends Record<string, JsonValue> = Record<string, JsonValue>> {
  name: string;
  description: string;
  parameters: JsonSchema & { type: 'object' };
  run(args: Args, context: OperationContext): ToolResult | Promise<ToolResult>;
}

export interface CommandDefinition {
  name: string;
  description: string;
  run(argumentsText: string, context: OperationContext): CommandResult | Promise<CommandResult>;
}

export interface TurnEndEvent {
  readonly reason: string;
  readonly hasToolCalls: boolean;
}

export interface ToolResultEvent {
  readonly tool: string;
  readonly isError: boolean;
  readonly summary: string;
  readonly path?: string;
}

export interface ToolResultHookReturn {
  appendNote: string;
}

export interface ContextSnippetEvent {
  readonly reason: 'startup' | 'compaction' | 'new' | 'resume';
}

export interface ContextSnippetHookReturn {
  text: string;
}

export interface PluginApi {
  tool<Args extends Record<string, JsonValue> = Record<string, JsonValue>>(definition: ToolDefinition<Args>): void;
  command(definition: CommandDefinition): void;
  on(event: 'session_open', handler: (event: { readonly reason: 'startup' | 'new' | 'resume' }, context: SessionContext) => void | Promise<void>): void;
  on(event: 'session_close', handler: (event: { readonly reason: 'new' | 'resume' | 'exit' }, context: SessionContext) => void | Promise<void>): void;
  on(event: 'turn_end', handler: (event: TurnEndEvent, context: SessionContext) => void | Promise<void>): void;
  on(event: 'tool_result', handler: (event: ToolResultEvent, context: SessionContext) => void | null | ToolResultHookReturn | Promise<void | null | ToolResultHookReturn>): void;
  on(event: 'context_snippet', handler: (event: ContextSnippetEvent, context: SessionContext) => void | null | ContextSnippetHookReturn | Promise<void | null | ContextSnippetHookReturn>): void;
  onDispose(handler: () => void | Promise<void>): void;
}

export type PluginSetup = (api: PluginApi) => void | Promise<void>;

export declare function definePlugin(setup: PluginSetup): PluginSetup;
export declare function defineTool<Args extends Record<string, JsonValue> = Record<string, JsonValue>>(
  definition: ToolDefinition<Args>,
): ToolDefinition<Args>;
export declare function defineCommand(definition: CommandDefinition): CommandDefinition;
