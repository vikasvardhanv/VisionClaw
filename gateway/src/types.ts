export interface ClaudeMessage {
  role: "user" | "assistant";
  content: string;
}

export interface ServerConfig {
  systemPrompt: string;
  model: string;
  maxTokens: number;
}

export interface MCPServerConfig {
  command?: string;
  args?: string[];
  env?: Record<string, string>;
  url?: string;
  headers?: Record<string, string>;
}

export interface ClaudeDesktopConfig {
  [key: string]: MCPServerConfig;
}

export interface DiscoveredTool {
  serverName: string;
  name: string;
  description: string;
  inputSchema: Record<string, unknown>;
}

export interface Tool {
  name: string;
  description: string;
  input_schema: Record<string, unknown>;
}
