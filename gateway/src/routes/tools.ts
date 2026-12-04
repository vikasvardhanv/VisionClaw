import express from "express";
import { MCPManager } from "../mcp-manager.js";
import { SkillLoader } from "../skill-loader.js";

export function createToolsRouter(mcpManager: MCPManager, skillLoader: SkillLoader): express.Router {
  const router = express.Router();

  router.get("/", (_req, res) => {
    res.json({
      tools: mcpManager.getToolsForClaude(),
      skills: skillLoader.getSkillList(),
    });
  });

  router.get("/skills", (_req, res) => {
    res.json({
      skills: skillLoader.getSkillList(),
      count: skillLoader.count,
    });
  });

  router.post("/skills/reload", (_req, res) => {
    skillLoader.reload();
    res.json({
      message: "Skills reloaded",
      skills: skillLoader.getSkillList(),
      count: skillLoader.count,
    });
  });

  return router;
}
