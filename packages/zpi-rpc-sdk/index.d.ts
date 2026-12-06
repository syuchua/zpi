import { EventEmitter } from 'node:events';

export type ThinkingLevel = 'off' | 'minimal' | 'low' | 'medium' | 'high' | 'xhigh' | 'max';
export type ApprovalDecision = 'allow_once' | 'allow_session' | 'deny';

export interface ZpiRpcClientOptions {
  binary?: string;
  args?: string[];
  cwd?: string;
  env?: NodeJS.ProcessEnv;
}

export interface InitializeParams {
  client?: { name?: string; version?: string };
  capabilities?: { approval?: boolean; turnEvents?: boolean; errorCodes?: boolean };
}

export interface InitializeResult {
  protocolVersion: string;
  zpiVersion: string;
  commands: string[];
  capabilities: {
    approval: boolean;
    turnEvents: boolean;
    errorCodes: boolean;
    images: boolean;
    steering: boolean;
    sessionTree: boolean;
    securityMode: string;
    sandboxMode: string;
    unattended: boolean;
  };
}

export interface ModelSummary {
  id: string;
  provider: string;
  api: string;
  contextWindow: number;
}

export interface StateResult {
  protocolVersion: string;
  zpiVersion: string;
  model: ModelSummary;
  thinkingLevel: ThinkingLevel;
  isStreaming: boolean;
  sessionFile?: string;
  activeLeaf?: string;
  cwd: string;
  pendingMessageCount: number;
  pendingApprovalCount: number;
  planMode: boolean;
  todoCount: number;
  securityMode: string;
  sandboxMode: string;
  tools: string[];
  mcpServers: string[];
}

export interface TodoItem {
  id: string;
  content: string;
  status: 'pending' | 'in_progress' | 'completed' | 'cancelled';
}

export interface SubagentSummary {
  id: string;
  name: string;
  status: string;
  turns: number;
  toolCalls: number;
  durationMs: number;
  model?: string;
  sessionId?: string;
}

export class ZpiRpcError extends Error {
  code: string;
  command: string;
  constructor(message: string, code?: string, command?: string);
}

export class ZpiRpcClient extends EventEmitter {
  constructor(options?: ZpiRpcClientOptions);
  start(initOptions?: InitializeParams | false): Promise<InitializeResult | null>;
  request<T = unknown>(type: string, params?: Record<string, unknown>): Promise<T>;
  initialize(params?: InitializeParams): Promise<InitializeResult>;
  getState(): Promise<StateResult>;
  abort(): Promise<null>;
  prompt(
    message: string,
    options?: { images?: Array<{ mimeType: string; data: string }>; streamingBehavior?: 'reject' | 'steer' },
  ): Promise<Record<string, unknown>>;
  steer(message: string): Promise<{ pendingMessageCount: number }>;
  approvalResponse(requestId: string, decision: ApprovalDecision): Promise<{ requestId: string; decision: ApprovalDecision }>;
  getModels(): Promise<{ activeProvider: string; activeModel: string; models: ModelSummary[] }>;
  setModel(model: string, provider?: string): Promise<{ model: ModelSummary; thinkingLevel: ThinkingLevel }>;
  setThinkingLevel(level: ThinkingLevel): Promise<{ thinkingLevel: ThinkingLevel }>;
  newSession(): Promise<{ sessionFile?: string; activeLeaf?: string }>;
  resumeSession(path: string): Promise<{ sessionFile?: string; activeLeaf?: string; messageCount: number }>;
  listSessions(): Promise<{ sessions: Array<{ path: string; basename: string; preview: string; messageCount: number; modifiedMs: number }> }>;
  getMessages(options?: { includeSystem?: boolean; limit?: number }): Promise<{ total: number; messages: unknown[] }>;
  compact(focus?: string): Promise<{ compacted: boolean; activeLeaf?: string }>;
  getTree(before?: string): Promise<{ active: string; earlierId?: string; entries: unknown[] }>;
  switchBranch(targetId: string, summarize?: boolean): Promise<{ status: string; target: string; summarized: boolean; activeLeaf?: string }>;
  getStats(): Promise<Record<string, unknown>>;
  setPlanMode(enabled: boolean): Promise<{ planMode: boolean; tools: string[] }>;
  getTodos(): Promise<{ todos: TodoItem[] }>;
  rewind(options?: { target?: string; branch?: boolean }): Promise<{ message: string; activeLeaf?: string }>;
  exportSession(path?: string): Promise<{ path: string }>;
  listSubagents(): Promise<{ subagents: SubagentSummary[] }>;
  waitForTurnEnd(timeoutMs?: number): Promise<Record<string, unknown>>;
  close(timeoutMs?: number): Promise<void>;
}

export default ZpiRpcClient;
