const c = {
  label: (s: string) => `\x1b[36m[${s}]\x1b[0m`,
  success: (s: string) => `\x1b[32m${s}\x1b[0m`,
  error: (s: string) => `\x1b[31m${s}\x1b[0m`,
  dim: (s: string) => `\x1b[90m${s}\x1b[0m`,
  value: (s: string) => `\x1b[33m${s}\x1b[0m`,
  cyan: (s: string) => `\x1b[36m${s}\x1b[0m`,
  orange: (s: string) => `\x1b[38;2;255;149;0m${s}\x1b[0m`,
};

export { c };
