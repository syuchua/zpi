/**
 * TypeScript definitions for `@zpi/core` (`zpi-core.wasm` sans-I/O agent kernel).
 */

export type ZpiProviderKind = 'openai' | 'openai-responses' | 'anthropic' | 'gemini';
export type ZpiThinkingLevel = 'off' | 'minimal' | 'low' | 'medium' | 'high' | 'xhigh' | 'max';
export type ZpiContextMode = 'off' | 'auto' | 'on';
export type ZpiSessionPhase =
  | 'idle'
  | 'needs_request'
  | 'needs_compaction_request'
  | 'streaming'
  | 'needs_tool_results'
  | 'done';
export type ZpiStopReason = 'stop' | 'tool_use' | 'length' | 'error_response' | 'aborted' | 'deferred';
export type ZpiMessageRole = 'system' | 'user' | 'assistant' | 'tool_result';

export interface ZpiVersionInfo {
  version: string;
  target: 'wasm32-freestanding';
}

export interface ZpiOpenAiCompat {
  supports_usage_in_streaming?: boolean;
  supports_finish_reason?: boolean;
  supports_store?: boolean;
}

export interface ZpiContextModeConfig {
  mode?: ZpiContextMode;
  threshold_bytes?: number;
  on_threshold_bytes?: number;
  preview_head_bytes?: number;
  preview_tail_bytes?: number;
}

export interface ZpiCompactionConfig {
  enabled?: boolean;
  reserve_tokens?: number;
  keep_recent_tokens?: number;
}

export interface ZpiToolDefinition {
  name: string;
  description?: string;
  parameters?: Record<string, unknown>;
}

export interface ZpiSessionConfig {
  provider?: ZpiProviderKind;
  endpoint?: string;
  model: string;
  api_key?: string;
  system_prompt?: string;
  max_tokens?: number;
  context_window?: number;
  thinking_level?: ZpiThinkingLevel;
  browser_direct?: boolean;
  compat?: ZpiOpenAiCompat;
  context_mode?: ZpiContextMode | ZpiContextModeConfig;
  compaction?: boolean | ZpiCompactionConfig;
  keep_recent_images?: number;
  keep_recent_tool_results?: number;
  tools?: ZpiToolDefinition[];
}

export interface ZpiImageAttachment {
  mime_type: 'image/png' | 'image/jpeg' | 'image/gif' | 'image/webp' | string;
  /** Standard base64-encoded image bytes. */
  data: string;
}

export interface ZpiUserPayload {
  text?: string;
  images?: ZpiImageAttachment[];
}

export interface ZpiToolCall {
  id: string;
  name: string;
  arguments: Record<string, unknown>;
}

export interface ZpiUsage {
  input_tokens: number;
  output_tokens: number;
  total_tokens: number;
  cache_read_tokens: number;
  cache_write_tokens: number;
}

export interface ZpiUsageStats extends ZpiUsage {
  cache_hit_ratio: number;
}

export interface ZpiContextModeStats {
  mode: ZpiContextMode;
  indexed_count: number;
  active_entries: number;
  raw_bytes_total: number;
  digest_bytes_total: number;
  bytes_saved_total: number;
  tokens_saved_estimate: number;
  search_calls: number;
  read_calls: number;
}

export interface ZpiObservationMaskStats {
  last_masked_count: number;
  last_images_pruned: number;
  last_bytes_saved: number;
}

export interface ZpiSessionStats {
  version: string;
  provider: ZpiProviderKind;
  model: string;
  phase: ZpiSessionPhase;
  turns: number;
  compactions: number;
  messages: number;
  estimated_context_tokens: number;
  usage: ZpiUsageStats;
  context_mode: ZpiContextModeStats;
  observation_mask: ZpiObservationMaskStats;
}

export interface ZpiHttpRequestAction {
  action: 'http_request';
  purpose: 'turn' | 'compaction';
  provider: ZpiProviderKind;
  method: 'POST';
  url: string;
  headers: Record<string, string>;
  body: string;
}

export interface ZpiToolCallsAction {
  action: 'tool_calls';
  calls: ZpiToolCall[];
}

export interface ZpiDoneAction {
  action: 'done';
  stop_reason: ZpiStopReason;
  text: string;
  thinking: string;
  stats: ZpiSessionStats;
}

export interface ZpiIdleAction {
  action: 'idle';
}

export interface ZpiStreamingAction {
  action: 'streaming';
}

export type ZpiAction =
  | ZpiHttpRequestAction
  | ZpiToolCallsAction
  | ZpiDoneAction
  | ZpiIdleAction
  | ZpiStreamingAction;

export type ZpiStreamEvent =
  | { type: 'start' }
  | { type: 'text_delta'; text: string }
  | { type: 'thinking_delta'; text: string }
  | { type: 'thinking_block'; text: string }
  | { type: 'tool_call_start'; index: number; id: string; name: string }
  | { type: 'tool_call_delta'; index: number; arguments_fragment: string }
  | { type: 'tool_call_end'; index: number; id: string; name: string; arguments: Record<string, unknown> }
  | ({ type: 'usage' } & ZpiUsage)
  | { type: 'done'; stop_reason: ZpiStopReason };

export interface ZpiFinishStreamResult {
  phase: ZpiSessionPhase;
  stop_reason?: ZpiStopReason;
  pending_host_calls?: number;
  auto_executed_context_calls?: number;
  compacted?: boolean;
  before_messages?: number;
  after_messages?: number;
  compactions?: number;
}

export interface ZpiToolResultInput {
  tool_call_id: string;
  tool_name: string;
  output: string;
  is_error?: boolean;
  hint?: string;
  images?: ZpiImageAttachment[];
}

export interface ZpiToolResultMeta {
  indexed: boolean;
  raw_bytes: number;
  stored_bytes: number;
  bytes_saved: number;
  remaining_calls: number;
  phase: ZpiSessionPhase;
}

export interface ZpiSearchContextOptions {
  id?: string;
  limit?: number;
  contextLines?: number;
}

export interface ZpiCompactionPlan {
  needed: boolean;
  messages?: number;
  estimated_tokens?: number;
  cut_index?: number;
  summarize_count?: number;
  kept_count?: number;
  estimated_tokens_before?: number;
  phase?: ZpiSessionPhase;
}

export interface ZpiCompactionResult {
  compacted: boolean;
  plan: ZpiCompactionPlan;
  before_messages?: number;
  after_messages?: number;
  compactions?: number;
  summary?: string;
  stats?: ZpiSessionStats;
}

export interface ZpiSerializedThinking {
  text: string;
  signature?: string;
  redacted_data?: string;
  item_id?: string;
  encrypted_content?: string;
}

export interface ZpiSerializedToolCall extends ZpiToolCall {
  thought_signature?: string;
}

export interface ZpiSerializedMessage {
  role: ZpiMessageRole;
  tool_call_id?: string;
  tool_name?: string;
  is_error?: boolean;
  texts?: string[];
  thinkings?: ZpiSerializedThinking[];
  images?: ZpiImageAttachment[];
  tool_calls?: ZpiSerializedToolCall[];
}

export interface ZpiSerializedContextEntry {
  id: string;
  tool_name: string;
  hint: string;
  content: string;
  digest_bytes: number;
  is_error: boolean;
}

export interface ZpiSessionState {
  schema_version: 1;
  version: string;
  provider: ZpiProviderKind;
  model: string;
  turns: number;
  compactions: number;
  usage: ZpiUsage;
  messages: ZpiSerializedMessage[];
  context_entries: ZpiSerializedContextEntry[];
}

export interface ZpiImportStateResult {
  ok: true;
  messages: number;
  context_entries: number;
  turns: number;
  compactions: number;
}

export type ZpiSseTransport = (
  httpReq: ZpiHttpRequestAction,
  onChunk: (chunk: Uint8Array | string) => void,
) => Promise<void>;

export type ZpiToolExecutor = (
  call: ZpiToolCall,
) => Promise<string | { output: string; is_error?: boolean; hint?: string; images?: ZpiImageAttachment[] }>;

export interface ZpiRunTurnOptions {
  transport: ZpiSseTransport;
  executeTool?: ZpiToolExecutor;
  onEvent?: (event: ZpiStreamEvent) => void;
  onAction?: (action: ZpiAction | ({ action: 'stream_finished' } & ZpiFinishStreamResult)) => void;
  onToolResult?: (
    call: ZpiToolCall,
    result: { output: string; is_error?: boolean; hint?: string; images?: ZpiImageAttachment[] },
    meta: ZpiToolResultMeta,
  ) => void;
  maxSteps?: number;
}

export interface ZpiCompactOptions {
  force?: boolean;
  instructions?: string;
  transport: ZpiSseTransport;
  onEvent?: (event: ZpiStreamEvent) => void;
  onAction?: (action: ZpiAction | ({ action: 'stream_finished' } & ZpiFinishStreamResult)) => void;
}

export type ZpiWasmSource = WebAssembly.Module | Response | BufferSource;

export interface ZpiMcpEncodeRequestInput {
  method: string;
  id?: number | string;
  params?: Record<string, unknown>;
  session_id?: string;
  protocol_version?: string;
  client_name?: string;
  client_version?: string;
  cursor?: string;
  notification?: boolean;
}

export interface ZpiMcpEncodedRequest {
  method: 'POST';
  headers: Record<string, string>;
  body: string;
  is_notification: boolean;
}

export interface ZpiMcpDecodeResponseInput {
  content_type?: string;
  body: string;
  expected_id?: number | string;
  kind?: 'raw' | 'initialize' | 'tools_list' | 'tools_call';
}

export interface ZpiRegisteredToolMapping {
  exposed_name: string;
  original_name: string;
}

export interface ZpiRegisterToolsResult {
  registered: ZpiRegisteredToolMapping[];
  total_tools: number;
}

export interface ZpiMcpClientOptions {
  url: string;
  token?: string;
  headers?: Record<string, string>;
  namespace?: string;
  clientName?: string;
  clientVersion?: string;
  protocolVersion?: string;
  fetchImpl?: typeof fetch;
  onTraffic?: (event: Record<string, unknown>) => void;
}

export interface ZpiMcpConnectResult {
  protocolVersion: string;
  serverInfo: { name?: string; version?: string } | null;
  sessionId: string;
  instructions: string;
  tools: ZpiToolDefinition[];
}

export declare class ZpiWasmRuntime {
  readonly instance: WebAssembly.Instance;
  readonly exports: WebAssembly.Exports;

  constructor(instance: WebAssembly.Instance);
  static load(source: ZpiWasmSource): Promise<ZpiWasmRuntime>;

  version(): ZpiVersionInfo;
  createSession(config: ZpiSessionConfig | string): ZpiWasmSession;
  encodeMcpRequest(request: ZpiMcpEncodeRequestInput | string): ZpiMcpEncodedRequest;
  decodeMcpResponse(response: ZpiMcpDecodeResponseInput | string): Record<string, unknown>;
}

export declare class ZpiWasmSession {
  readonly rt: ZpiWasmRuntime;
  handle: number;

  constructor(runtime: ZpiWasmRuntime, handle: number);
  destroy(): void;

  pushUser(textOrPayload: string | ZpiUserPayload): { ok: true };
  step(): ZpiAction;
  feedSse(chunk: Uint8Array | string): ZpiStreamEvent[];
  finishStream(): ZpiFinishStreamResult;
  submitToolResult(result: ZpiToolResultInput): ZpiToolResultMeta;
  stats(): ZpiSessionStats;
  searchContext(query: string, opts?: ZpiSearchContextOptions): string;
  requestCompaction(options?: { force?: boolean; instructions?: string }): ZpiCompactionPlan;
  compact(options: ZpiCompactOptions): Promise<ZpiCompactionResult>;
  exportState(): ZpiSessionState;
  importState(state: ZpiSessionState | string): ZpiImportStateResult;
  registerTools(
    tools: ZpiToolDefinition[],
    options?: { namespace?: string; replaceNamespace?: boolean },
  ): ZpiRegisterToolsResult;
  unregisterTools(namespace: string): ZpiRegisterToolsResult;
  runTurn(userInput: string | ZpiUserPayload, options: ZpiRunTurnOptions): Promise<ZpiDoneAction | ZpiIdleAction>;
}

export declare class ZpiMcpClient {
  readonly rt: ZpiWasmRuntime;
  url: string;
  token: string;
  namespace: string;
  sessionId: string;
  serverInfo: { name?: string; version?: string } | null;
  instructions: string;
  tools: ZpiToolDefinition[];

  constructor(runtime: ZpiWasmRuntime, options: ZpiMcpClientOptions);
  connect(options?: { signal?: AbortSignal }): Promise<ZpiMcpConnectResult>;
  listTools(options?: { signal?: AbortSignal }): Promise<ZpiToolDefinition[]>;
  callTool(
    name: string,
    args?: Record<string, unknown>,
    options?: { signal?: AbortSignal },
  ): Promise<{ output: string; is_error: boolean; images?: ZpiImageAttachment[]; hint?: string; raw_result?: unknown }>;
  attachToSession(
    session: ZpiWasmSession,
    options?: { namespace?: string },
  ): {
    registered: ZpiRegisteredToolMapping[];
    totalTools: number;
    isMcpTool: (toolName: string) => boolean;
    executeTool: (
      call: ZpiToolCall,
      fallback?: ZpiToolExecutor,
    ) => Promise<string | { output: string; is_error?: boolean; hint?: string; images?: ZpiImageAttachment[] }>;
  };
  detachFromSession(session: ZpiWasmSession): ZpiRegisterToolsResult | null;
  close(): Promise<void>;
}

export declare function fetchSseTransport(
  httpReq: ZpiHttpRequestAction,
  onChunk: (chunk: Uint8Array | string) => void,
  options?: { signal?: AbortSignal },
): Promise<void>;
