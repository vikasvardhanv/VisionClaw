# Channel Mode

The phone sends messages to a Claude Code session on this Mac. The session can use all of its tools.

**Warning:** A person who has the channel token controls that Claude Code session. Do not start the session with `bypassPermissions`.

## Start

1. Go to the repository root.
2. Run `(cd channel && bun install)`.
3. Run the command below.

```bash
claude --mcp-config channel/mcp.json \
  --dangerously-load-development-channels server:visionclaw \
  --add-dir ~/.claude/channels/visionclaw
```

At start, Claude Code asks you to trust the channel folder and the development channel. Accept each prompt only for this repository's channel.

## Connect the phone

1. Connect the phone to Tailscale.
2. In the app settings, set the Claude gateway URL to `http://<Mac Tailscale IP>:18790`.
3. On the Mac, run `pbcopy < ~/.claude/channels/visionclaw/token`.
4. Paste the value into the Claude API key setting in the app.

The app has one Claude URL setting. While the URL points to the Mac, the cloud gateway does not get Claude requests.

## Limits

- The server listens on the Tailscale address only.
- The app waits 60 seconds. If a task takes longer, ask for the status later.
- A permission prompt in Claude Code needs an answer on the Mac.
- The app has an HTTP exception for one Tailscale address in `Info.plist`. If the Mac address changes, update `Info.plist`.

## Test

Run `(cd channel && bun test.ts)`.
