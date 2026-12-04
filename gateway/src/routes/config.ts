import express from "express";
import { ClaudeClient } from "../claude-client.js";

export function createConfigRouter(claudeClient: ClaudeClient): express.Router {
  const router = express.Router();

  router.get("/", (_req, res) => {
    res.json(claudeClient.getConfig());
  });

  router.post("/", (req, res) => {
    const { system_prompt, model, max_tokens } = req.body as {
      system_prompt?: string;
      model?: string;
      max_tokens?: number;
    };

    claudeClient.updateConfig({
      systemPrompt: system_prompt ?? claudeClient.getConfig().systemPrompt,
      model: model ?? claudeClient.getConfig().model,
      maxTokens: max_tokens ?? claudeClient.getConfig().maxTokens,
    });

    res.json(claudeClient.getConfig());
  });

  return router;
}
