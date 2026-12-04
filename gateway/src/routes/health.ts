import express from "express";
import { MCPManager } from "../mcp-manager.js";
import { ConversationStore } from "../conversation.js";
import { SkillLoader } from "../skill-loader.js";

export function createHealthRouter(
  mcpManager: MCPManager,
  conversations: ConversationStore,
  skillLoader: SkillLoader
): express.Router {
  const router = express.Router();

  router.get("/", async (_req, res) => {
    const health = await mcpManager.healthCheck();
    res.json({
      status: "ok",
      mode: "claude-gateway",
      conversations: conversations.count,
      skills: skillLoader.count,
      mcp: {
        healthy: health.healthy,
        unhealthy: health.unhealthy,
      },
    });
  });

  return router;
}
