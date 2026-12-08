// Run: bun test.ts
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StdioClientTransport } from "@modelcontextprotocol/sdk/client/stdio.js";
import assert from "node:assert";
import { mkdtempSync, readFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const dir = mkdtempSync(join(tmpdir(), "vc-channel-"));
const transport = new StdioClientTransport({
  command: "bun",
  args: [join(import.meta.dir, "server.ts")],
  env: {
    ...(process.env as Record<string, string>),
    VISIONCLAW_CHANNEL_DIR: dir,
    VISIONCLAW_CHANNEL_HOST: "127.0.0.1",
    VISIONCLAW_CHANNEL_PORT: "18799",
    VISIONCLAW_CHANNEL_WAIT_MS: "500",
  },
});
const client = new Client({ name: "test", version: "1" });
let autoReply = true;
client.fallbackNotificationHandler = async (n) => {
  const { message_id } = (n.params as { meta: { message_id: string } }).meta;
  if (autoReply) await client.callTool({ name: "reply", arguments: { text: "pong", reply_to: message_id } });
};
await client.connect(transport);
await Bun.sleep(300);

const url = "http://127.0.0.1:18799/claude";
const auth = `Bearer ${readFileSync(join(dir, "token"), "utf8")}`;
const send = (authorization: string) =>
  fetch(url, { method: "POST", headers: { authorization }, body: JSON.stringify({ text: "ping", images: ["aGk="] }) });

assert.equal((await send("")).status, 401);
assert.equal((await send("Bearer wrong")).status, 401);
assert.equal(((await (await send(auth)).json()) as { content: string }).content, "pong");

autoReply = false;
assert.match(((await (await send(auth)).json()) as { content: string }).content, /still working/);
await client.callTool({ name: "reply", arguments: { text: "late result" } });
assert.match(((await (await send(auth)).json()) as { content: string }).content, /^late result/);

await client.close();
console.log("channel check passed");
