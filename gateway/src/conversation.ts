import { type ClaudeMessage } from "./types.js";

interface ConversationEntry {
  id: string;
  messages: ClaudeMessage[];
  updatedAt: number;
}

export class ConversationStore {
  private conversations = new Map<string, ConversationEntry>();
  private readonly maxAgeMs = 24 * 60 * 60 * 1000; // 24 hours

  get(conversationId: string): ClaudeMessage[] | undefined {
    const entry = this.conversations.get(conversationId);
    if (!entry) return undefined;
    if (Date.now() - entry.updatedAt > this.maxAgeMs) {
      this.conversations.delete(conversationId);
      return undefined;
    }
    return [...entry.messages];
  }

  set(conversationId: string, messages: ClaudeMessage[]): void {
    this.conversations.set(conversationId, {
      id: conversationId,
      messages,
      updatedAt: Date.now(),
    });
    this.gc();
  }

  append(conversationId: string, message: ClaudeMessage): void {
    const entry = this.conversations.get(conversationId);
    const messages = entry ? [...entry.messages, message] : [message];
    this.conversations.set(conversationId, {
      id: conversationId,
      messages,
      updatedAt: Date.now(),
    });
    this.gc();
  }

  destroy(conversationId: string): void {
    this.conversations.delete(conversationId);
  }

  destroyAll(): void {
    this.conversations.clear();
  }

  private gc(): void {
    const now = Date.now();
    for (const [id, entry] of this.conversations) {
      if (now - entry.updatedAt > this.maxAgeMs) {
        this.conversations.delete(id);
      }
    }
  }

  get count(): number {
    return this.conversations.size;
  }
}
