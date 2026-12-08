import type { Request, Response, NextFunction } from "express";

export function rateLimiter(maxPerMinute: number) {
  const hits = new Map<string, { count: number; windowStart: number }>();

  return (req: Request, res: Response, next: NextFunction) => {
    const ip = req.ip ?? "unknown";
    const now = Date.now();
    const hit = hits.get(ip);

    if (!hit || now - hit.windowStart > 60_000) {
      hits.set(ip, { count: 1, windowStart: now });
      next();
      return;
    }

    hit.count++;
    if (hit.count > maxPerMinute) {
      res.status(429).json({ error: { code: "rate_limited", message: "slow down" } });
      return;
    }
    next();
  };
}

export class RequestQueue {
  private running = 0;
  private queue: Array<() => Promise<void>> = [];

  constructor(private concurrency: number) {}

  enqueue<T>(fn: () => Promise<T>): Promise<T> {
    return new Promise((resolve, reject) => {
      this.queue.push(async () => {
        try {
          resolve(await fn());
        } catch (err) {
          reject(err);
        }
      });
      this.drain();
    });
  }

  private async drain(): Promise<void> {
    if (this.running >= this.concurrency || this.queue.length === 0) return;
    this.running++;
    const task = this.queue.shift()!;
    try {
      await task();
    } finally {
      this.running--;
      await this.drain();
    }
  }
}
