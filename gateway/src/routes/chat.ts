import express from "express";
import { ClaudeClient } from "../claude-client.js";
import { ConversationStore } from "../conversation.js";
import { RequestQueue } from "../middleware.js";
import type { ServerConfig } from "../types.js";

export function createChatRouter(
  claudeClient: ClaudeClient,
  conversations: ConversationStore,
  requestQueue: RequestQueue
): express.Router {
  const router = express.Router();

  router.post("/", async (req, res) => {
    const { conversation_id, text, images } = req.body as {
      conversation_id?: string;
      text?: string;
      images?: string[];
    };

    if (!text) {
      res.status(400).json({ error: { message: "text is required" } });
      return;
    }

    const conversationId = conversation_id || `conv_${Date.now()}`;
    // The key includes the user, so one user cannot read the history of a different user.
    const historyKey = `${res.locals.userId}:${conversationId}`;
    const history = (conversations.get(historyKey) ?? []) as Array<{ role: "user" | "assistant"; content: string }>;

    try {
      const result = await requestQueue.enqueue(() =>
        claudeClient.chat(history, text, images)
      );

      const updatedHistory: Array<{ role: "user" | "assistant"; content: string }> = [
        ...history,
        { role: "user", content: text },
        { role: "assistant", content: result.responseText },
      ];
      conversations.set(historyKey, updatedHistory);

      res.json({
        id: `msg_${Date.now()}`,
        type: "message",
        role: "assistant",
        content: result.responseText,
        conversation_id: conversationId,
        tool_calls: result.toolCalls,
        model: claudeClient.getConfig().model,
      });
    } catch (err) {
      console.error("[claude/chat] error:", err);
      res.status(502).json({ error: { message: "Claude API error" } });
    }
  });

  return router;
}
