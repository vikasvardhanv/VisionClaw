import { config } from "./config.js";
import { CHAIRMAN_SYSTEM_PROMPT } from "./provision.js";

// Chairman (EDITH) turns run on the Thor model server, not on Anthropic.
// Tools are the ops MCP server's tools, called over its stateless JSON-RPC endpoint.
const THOR_URL = (process.env.THOR_URL || "http://100.114.48.60:11434").replace(/\/$/, "");
const THOR_MODEL = process.env.THOR_MODEL || "qwen3.6:35b-a3b";
const MAX_STEPS = 6;
const HISTORY_MESSAGES = 20;

type ChatMessage = {
  role: string;
  content: string;
  tool_calls?: Array<{ function: { name: string; arguments: unknown } }>;
  tool_name?: string;
};
type Tool = { type: "function"; function: { name: string; description: string; parameters: unknown } };

const histories = new Map<string, ChatMessage[]>();
let toolCache: { at: number; tools: Tool[] } | null = null;

async function opsRpc(method: string, params?: unknown): Promise<any> {
  const r = await fetch(config.opsMcpUrl!, {
    method: "POST",
    headers: {
      Authorization: `Bearer ${config.opsAgentToken}`,
      "Content-Type": "application/json",
      Accept: "application/json, text/event-stream",
    },
    body: JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }),
    signal: AbortSignal.timeout(90_000),
  });
  const raw = await r.text();
  const body = JSON.parse(raw.startsWith("data:") ? raw.replace(/^data:\s*/m, "") : raw);
  if (!r.ok || body.error) throw new Error(body.error?.message ?? `ops HTTP ${r.status}`);
  return body.result;
}

async function opsTools(): Promise<Tool[]> {
  if (toolCache && Date.now() - toolCache.at < 300_000) return toolCache.tools;
  const res = await opsRpc("tools/list");
  const tools: Tool[] = (res.tools as any[]).map((t) => ({
    type: "function",
    function: {
      name: t.name,
      description: t.description ?? "",
      parameters: t.inputSchema ?? { type: "object", properties: {} },
    },
  }));
  toolCache = { at: Date.now(), tools };
  return tools;
}

async function callOpsTool(name: string, args: unknown): Promise<string> {
  const res = await opsRpc("tools/call", { name, arguments: args ?? {} });
  const text = (res.content ?? [])
    .filter((c: any) => c.type === "text")
    .map((c: any) => c.text)
    .join("\n");
  return res.isError ? `error: ${text}` : text || "(no output)";
}

/** One chairman turn on Thor: chat with tools until the model gives a plain answer. */
export async function runThorChat(userId: string, userText: string): Promise<string> {
  if (!config.opsMcpUrl || !config.opsAgentToken) throw new Error("ops tools not configured");
  const tools = await opsTools();
  const history = histories.get(userId) ?? [];
  const messages: ChatMessage[] = [
    { role: "system", content: CHAIRMAN_SYSTEM_PROMPT },
    ...history,
    { role: "user", content: userText },
  ];

  let reply = "";
  for (let step = 0; step < MAX_STEPS && !reply; step++) {
    const r = await fetch(`${THOR_URL}/api/chat`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        model: THOR_MODEL,
        messages,
        tools,
        stream: false,
        think: false,
        options: { num_ctx: 32768, temperature: 0.4 },
      }),
      signal: AbortSignal.timeout(180_000),
    });
    if (!r.ok) throw new Error(`thor HTTP ${r.status}: ${(await r.text()).slice(0, 200)}`);
    const msg = (await r.json()).message as ChatMessage;
    messages.push({ role: "assistant", content: msg.content ?? "", tool_calls: msg.tool_calls });

    if (!msg.tool_calls?.length) {
      reply = (msg.content ?? "").trim();
      break;
    }
    for (const call of msg.tool_calls) {
      const name = call.function.name;
      let args: unknown = call.function.arguments;
      if (typeof args === "string") {
        try {
          args = JSON.parse(args);
        } catch {
          args = {};
        }
      }
      let out: string;
      try {
        out = await callOpsTool(name, args);
      } catch (err) {
        out = `error: ${(err as Error).message}`;
      }
      messages.push({ role: "tool", content: out.slice(0, 4000), tool_name: name });
    }
  }
  if (!reply) reply = "I could not finish that. Try again.";

  histories.set(
    userId,
    [...history, { role: "user", content: userText }, { role: "assistant", content: reply }].slice(-HISTORY_MESSAGES),
  );
  return reply;
}
