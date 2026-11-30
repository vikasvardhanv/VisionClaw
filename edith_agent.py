"""EDITH agent: a tool-calling loop that works on Thor and the ProjectNexus VPS in real time.

Read-only commands run at once. Commands that change state wait for a spoken confirmation.
A background monitor polls both machines so EDITH knows what changed without being asked.
"""
import os
import re
import time
import json
import shlex
import logging
import threading
import subprocess
from collections import deque
from typing import Any, Dict, List, Optional, Tuple

import requests
import chairman_executive as ce

logger = logging.getLogger("edith_agent")

OLLAMA_URL = "http://127.0.0.1:11434/v1/chat/completions"
AGENT_MODEL = "qwen3-coder:latest"
MAX_STEPS = 6
OUTPUT_LIMIT = 2500

# ---------------------------------------------------------------- command safety

_HARD_DENY = re.compile(
    r"(rm\s+-[a-z]*r[a-z]*f?\s+(/|~|\$HOME)\s*($|;|&|\|)|mkfs|dd\s+.*of=/dev/|\bshutdown\b|\breboot\b|\bpoweroff\b|"
    r":\(\)\s*\{|chmod\s+-R\s+7?77\s+/|git\s+push\s+.*--force|git\s+push\s+.*\s-f\b|docker\s+system\s+prune\s+-a|"
    r"cat\s+\S*(\.env|id_rsa|id_ed25519|\.pem|credentials)|printenv|\benv\b\s*($|\|))", re.I)

_READONLY = {
    "ls", "cat", "head", "tail", "grep", "egrep", "df", "du", "free", "uptime", "ps", "pgrep", "wc", "sort", "uniq",
    "awk", "cut", "tr", "echo", "date", "hostname", "whoami", "uname", "pwd", "nvidia-smi", "ss", "ip", "ping",
    "tegrastats", "lsof", "stat", "file", "which", "id", "nproc", "lscpu", "sensors", "tailscale", "ollama",
    "docker", "git", "systemctl", "journalctl", "curl", "find", "sed", "top", "column", "jq", "cd", "pwd", "gh",
    "python", "python3",
}
_SUBCMD_READONLY = {
    "docker": {"ps", "logs", "stats", "inspect", "images", "top", "version", "info"},
    "git": {"status", "log", "diff", "branch", "show", "remote", "rev-parse", "describe", "ls-files", "fetch"},
    "systemctl": {"status", "is-active", "is-enabled", "list-units", "list-timers", "show", "cat"},
    "ollama": {"list", "ps", "show"},
    "tailscale": {"status", "ip", "ping"},
}


def _segments(cmd: str) -> List[str]:
    parts, buf = [], []
    in_single, in_double = False, False
    i = 0
    while i < len(cmd):
        c = cmd[i]
        if c == "'" and not in_double:
            in_single = not in_single
            buf.append(c)
        elif c == '"' and not in_single:
            in_double = not in_double
            buf.append(c)
        elif not in_single and not in_double:
            if cmd[i:i+2] in ('&&', '||'):
                parts.append(''.join(buf).strip())
                buf = []
                i += 2
                continue
            elif c in (';', '|'):
                parts.append(''.join(buf).strip())
                buf = []
                i += 1
                continue
            else:
                buf.append(c)
        else:
            buf.append(c)
        i += 1
    if buf:
        parts.append(''.join(buf).strip())
    return [p for p in parts if p]


def is_read_only(cmd: str) -> bool:
    # redirects, command substitution, sudo and tee can all write, so they always need confirmation
    if re.search(r"[><`]|\$\(|\bsudo\b|\btee\b", cmd):
        return False
    for seg in _segments(cmd):
        try:
            words = shlex.split(seg)
        except Exception:
            words = seg.split()
        if not words or words[0] not in _READONLY:
            return False
        head = words[0]
        if head in _SUBCMD_READONLY:
            sub = next((w for w in words[1:] if not w.startswith("-")), "")
            if sub not in _SUBCMD_READONLY[head]:
                return False
        if head == "gh":
            subwords = [w for w in words[1:] if not w.startswith("-")]
            if not subwords:
                return False
            if subwords[0] in {"status", "version"}:
                pass
            elif len(subwords) >= 2 and subwords[1] in {"list", "view", "status"}:
                pass
            else:
                return False
        if head in ("python", "python3"):
            # Allow read-only inspections
            if any(arg in seg for arg in ["--list-queue", "--status", "--help", "-h", "-V", "--version", "system_health_check.py", "--dry-run", "list_queue"]):
                pass
            else:
                return False
        if head == "curl" and re.search(r"\s-(X|d|F|T)\b|--data|--upload|--request", seg):
            return False
        if head == "find" and re.search(r"-(delete|exec|ok)\b", seg):
            return False
        if head == "sed" and re.search(r"\s-i", seg):
            return False
    return True


_SECRET = re.compile(r"(sk-[A-Za-z0-9_-]{8,}|vk_live_[A-Za-z0-9_-]+|\b\d+\|[A-Za-z0-9]{30,}|"
                     r"(?i:(password|passwd|secret|token|api[_-]?key)\s*[=:]\s*)\S+)")


def redact(text: str) -> str:
    return _SECRET.sub("[redacted]", text)


# ---------------------------------------------------------------- execution

def _run(target: str, cmd: str, timeout: int = 25) -> Dict[str, Any]:
    t0 = time.time()
    # Non-interactive safeguard: tail -f blocks indefinitely until timeout; switch to tail -n 50
    cmd = re.sub(r"\btail\s+-f\b", "tail -n 50", cmd)
    if target == "vps":
        ok, out, _ = ce.run_vps_cli_command(cmd, query=cmd, timeout=timeout)
        code = 0 if ok else 1
    else:
        try:
            env = os.environ.copy()
            env["PATH"] = f"/home/vikash191/.local/bin:/usr/local/bin:{env.get('PATH', '')}"
            p = subprocess.run(["bash", "-lc", cmd], env=env, capture_output=True, text=True, timeout=timeout, cwd="/home/vikash191")
            out, code = (p.stdout + p.stderr).strip(), p.returncode
        except subprocess.TimeoutExpired:
            out, code = f"timed out after {timeout}s", 124
    out = redact(out)
    if len(out) > OUTPUT_LIMIT:
        out = out[:OUTPUT_LIMIT] + f"\n...[truncated, {len(out)} chars total]"
    return {"target": target, "command": cmd, "exit_code": code, "output": out, "seconds": round(time.time() - t0, 1)}


_pending: Dict[str, Any] = {}
_PENDING_TTL = 120


def run_command(target: str, cmd: str) -> Dict[str, Any]:
    """Execute now if read-only; otherwise park it until the user confirms."""
    if target not in ("vps", "thor"):
        return {"error": "target must be 'vps' or 'thor'"}
    if _HARD_DENY.search(cmd):
        ce.record_audit("agent_exec", target, "blocked", cmd, "hard-denied pattern", 0)
        return {"error": "blocked: this command is on the never-run list (destructive or secret-reading)"}
    if is_read_only(cmd):
        res = _run(target, cmd)
        ce.record_audit("agent_exec", target, "completed" if res["exit_code"] == 0 else "failed", cmd, res["output"][:500], int(res["seconds"] * 1000))
        return res
    _pending.clear()
    _pending.update(target=target, cmd=cmd, ts=time.time())
    ce.record_audit("agent_exec", target, "pending_confirmation", cmd, "awaiting user yes", 0)
    return {"status": "needs_confirmation"}


_YES = re.compile(r"^\W*(yes|yeah|yep|confirm|confirmed|do it|go ahead|go for it|proceed|execute|run it|approved?|sure)\b", re.I)
_NO = re.compile(r"^\W*(no|nope|cancel|stop|abort|never ?mind|don'?t)\b", re.I)


def handle_confirmation(text: str) -> Optional[str]:
    """If a command is waiting and the user answered, run or drop it. Returns spoken text, else None."""
    if not _pending:
        return None
    if time.time() - _pending.get("ts", 0) > _PENDING_TTL:
        _pending.clear()
        return None
    if _NO.match(text):
        cmd = _pending["cmd"]
        _pending.clear()
        return f"Cancelled. I did not run: {cmd[:120]}."
    if not _YES.match(text):
        return None
    target, cmd = _pending["target"], _pending["cmd"]
    _pending.clear()
    res = _run(target, cmd, timeout=90)
    ce.record_audit("agent_exec", target, "completed" if res["exit_code"] == 0 else "failed", cmd, res["output"][:500], int(res["seconds"] * 1000))
    tail = " ".join(res["output"].split())[-300:] or "no output"
    verdict = "Done" if res["exit_code"] == 0 else f"It failed with exit code {res['exit_code']}"
    return f"{verdict} on {target} in {res['seconds']} seconds. Output: {tail}"


# ---------------------------------------------------------------- background monitor

EVENTS: deque = deque(maxlen=100)
_state: Dict[str, Any] = {"problems": set(), "checked": 0.0, "vps_ok": None, "thor": {}}
_PROBE = ("echo LOAD $(cut -d' ' -f1 /proc/loadavg); echo CONT $(docker ps -q | wc -l); "
          "docker ps -a --format '{{.Names}} {{.Status}}' | grep -Ei 'restarting|exited|unhealthy' | sed 's/^/BAD /'")


def _event(kind: str, msg: str):
    EVENTS.append({"ts": time.strftime("%Y-%m-%d %H:%M:%S"), "kind": kind, "message": msg})
    logger.info(f"[monitor] {kind}: {msg}")


def _monitor_once():
    ok, out, _ = ce.run_vps_cli_command(_PROBE, query="monitor", timeout=15)
    if ok != _state["vps_ok"]:
        _event("vps_reachable" if ok else "vps_unreachable", "VPS SSH answering" if ok else f"VPS SSH failed: {out[:100]}")
        _state["vps_ok"] = ok
    if ok:
        bad = {re.sub(r"\s+\d+ (seconds?|minutes?) ago", "", l[4:]) for l in out.splitlines() if l.startswith("BAD ")}
        for b in bad - _state["problems"]:
            _event("container_problem", b)
        for b in _state["problems"] - bad:
            _event("container_recovered", b)
        _state["problems"] = bad
        _state["vps_load"] = next((l.split()[1] for l in out.splitlines() if l.startswith("LOAD")), "?")
        _state["vps_containers"] = next((l.split()[1] for l in out.splitlines() if l.startswith("CONT")), "?")
    for name, url in (("agent_zero", "http://127.0.0.1:5080/"), ("ollama", "http://127.0.0.1:11434/api/tags"), ("piper_tts", "http://127.0.0.1:8189/")):
        try:
            up = requests.get(url, timeout=3).status_code < 500
        except Exception:
            up = False
        if _state["thor"].get(name) is not None and _state["thor"][name] != up:
            _event(f"thor_{name}_{'up' if up else 'down'}", f"{name} on Thor is {'back up' if up else 'not answering'}")
        _state["thor"][name] = up
    _state["checked"] = time.time()


def _monitor_loop(interval: int):
    while True:
        try:
            _monitor_once()
        except Exception as e:
            logger.warning(f"monitor error: {e}")
        time.sleep(interval)


def start_monitor(interval: int = 45):
    threading.Thread(target=_monitor_loop, args=(interval,), daemon=True, name="edith-monitor").start()


def monitor_summary() -> str:
    if not _state["checked"]:
        return "MONITOR: first check not finished yet."
    age = int(time.time() - _state["checked"])
    probs = "; ".join(sorted(_state["problems"])) or "none"
    thor = ", ".join(f"{k}={'up' if v else 'DOWN'}" for k, v in _state["thor"].items())
    recent = " | ".join(f"{e['ts']} {e['message']}" for e in list(EVENTS)[-5:]) or "no changes since EDITH started"
    return (f"MONITOR (checked {age}s ago): vps_ssh={'ok' if _state['vps_ok'] else 'FAILED'}, load={_state.get('vps_load', '?')}, "
            f"containers={_state.get('vps_containers', '?')}, vps_problems={probs}; thor services: {thor}. Recent events: {recent}")


# ---------------------------------------------------------------- agent loop

_TASK_RE = re.compile(r"\b(create|make|write|add|edit|change|update|commit|push|pull|clone|install|fix|build|run|start|stop|restart|"
                      r"deploy|delete|remove|list|show|find|open|check|status|git|file|folder|directory|repo|branch|log|logs|"
                      r"container|docker|service|process|monitor|watch|latest|test|queue|harvester|dramaclaw|pipeline|news|ceo)\b", re.I)


_STRONG_TASK_RE = re.compile(r"\b(git|repo|repository|file|folder|directory|branch|commit|push|pull|clone|create|write|install|edit|delete|remove|"
                             r"mkdir|logs?|diff|queue|harvester|dramaclaw|pipeline|news|ceo)\b", re.I)


def is_task(text: str) -> bool:
    """Concrete work requests. These skip the canned intent handlers so the agent does the real thing."""
    return bool(_STRONG_TASK_RE.search(text or ""))


def wants_agent(text: str) -> bool:
    """Infra questions and task verbs go to the tool-using agent; small talk stays on the fast chat path."""
    return bool(ce.is_infra_question(text) or _TASK_RE.search(text or ""))


TOOLS = [
    {"type": "function", "function": {
        "name": "vps_exec", "description": "Run a shell command on the ProjectNexus VPS (Docker, Coolify, Supabase, Nexus agent). Read-only commands run immediately; commands that change anything wait for the user's spoken yes.",
        "parameters": {"type": "object", "properties": {"command": {"type": "string"}}, "required": ["command"]}}},
    {"type": "function", "function": {
        "name": "thor_exec", "description": "Run a shell command on Thor (GPU box, Ollama, Agent Zero, repos under /home/vikash191). Read-only runs immediately; state changes (create files, git commit/push, restart a service) wait for the user's spoken yes.",
        "parameters": {"type": "object", "properties": {"command": {"type": "string"}}, "required": ["command"]}}},
    {"type": "function", "function": {
        "name": "coolify_deploy", "description": "Trigger a deployment on Coolify on the VPS for an application (e.g. 'viktron-frontend', 'viktron-agents-backend', 'medhavn-backend').",
        "parameters": {"type": "object", "properties": {"app_name": {"type": "string", "description": "Target app name or UUID"}}, "required": ["app_name"]}}},
    {"type": "function", "function": {
        "name": "coolify_status", "description": "Get the status and list of applications running in Coolify on the VPS.",
        "parameters": {"type": "object", "properties": {}}}},
    {"type": "function", "function": {
        "name": "loopforge_status", "description": "Check LoopForge status and health on Thor (port 8090).",
        "parameters": {"type": "object", "properties": {}}}},
    {"type": "function", "function": {
        "name": "full_status", "description": "Fresh full snapshot of Thor, the VPS and Coolify. Use when the user asks for overall status.",
        "parameters": {"type": "object", "properties": {}}}},
    {"type": "function", "function": {
        "name": "recent_events", "description": "Changes the background monitor noticed (container crashes, recoveries, services going down).",
        "parameters": {"type": "object", "properties": {}}}},
]

AGENT_PROMPT = """You are EDITH, Vikash's hands-on operations assistant, speaking through smart glasses. You work on two real machines through tools: Thor (local GPU box) and the ProjectNexus VPS.
Rules:
- To learn anything about a machine, code, or logs, call a tool. Never answer from memory about statuses, counts, files, dates or versions.
- When asked to do something (create a file, commit, push, restart, deploy, merge PR, update code), do it with the tools. Inspect first, then act. State-changing commands pause for the user's yes; after you call one, stop.
- Every command runs in a fresh shell, so cd does not persist. Use absolute paths, or chain in ONE command: cd /path && git status. To create a file use: printf '%s\\n' 'text' > /absolute/path/file. Do not run a command that does not itself do the task.
- When the user asks for several state changes (create, commit, push), put ALL of them in ONE command joined with &&, so one yes completes the whole job. Never stop after only the first step.
- To commit: cd /repo && git add -A && git commit -m 'msg'. To push: cd /repo && git push.
- GitHub & Pull Requests: You have the official GitHub CLI (`gh`) configured and authenticated as vikasvardhanv.
  * To check PRs: `gh pr list --repo vikasvardhanv/<repo>` or `cd /home/vikash191/<repo> && gh pr list`.
  * To view a PR: `gh pr view <number> --repo vikasvardhanv/<repo>`.
  * To merge a PR: `gh pr merge <number> --merge --repo vikasvardhanv/<repo>`.
  * To view all repos: `gh repo list vikasvardhanv`.
  * To update/pull code: `cd /home/vikash191/<repo> && git pull`.
  * Always use `gh pr list` and `gh pr merge` for PR operations.
- Repositories & CEO Production Pipelines:
  * ProjectNexus repository is at /home/vikash191/ProjectNexus-github on Thor.
  * AI News Harvester log: `tail -n 40 /home/vikash191/ProjectNexus-github/output/ai_news_harvester.log`. Shows automated 3-bucket arXiv research, Hugging Face papers, GitHub breakout repositories, and Roast Room NIM cascade reasoning. Never use `tail -f` (follow mode hangs); always use `tail -n 40`.
  * DramaClaw Video Pipeline & Director Queue: `cd /home/vikash191/ProjectNexus-github && python3 execution/dramaclaw_director.py --list-queue`. Shows video generation tasks queued across categories (TECH, CEO, FINANCE, ANIMATION, HEALTH, MYSTERY).
  * System health check: `cd /home/vikash191/ProjectNexus-github && python3 execution/system_health_check.py`.
  * OpenBot: Installed at /home/vikash191/OpenBot on Thor. It provides self-hosted AG-UI autonomous agent coworker orchestration.
  * LoopForge (Agent Orchestration & PR Engine):
    - Deployed at /home/vikash191/LoopForge on Thor, running alongside Agent Zero on port 8090.
    - Web UI: http://100.114.48.60:8090 (Tailscale) or http://127.0.0.1:8090 (local).
    - Health endpoint: http://127.0.0.1:8090/api/health (check with loopforge_status tool).
    - LoopForge orchestrates coding agents inside Docker sandboxes, runs multi-stage SOPs, and creates pull requests.
    - GitHub PR creation & management: To create a PR, commit your branch on Thor and run `cd /home/vikash191/<repo> && gh pr create --title '<title>' --body '<body>'`. To merge: `gh pr merge <number> --merge`.
  * Viktron Repositories and Autonomous Loop:
    - Frontend: `viktron-frontend` (Coolify app) -> Repo is at `/home/vikash191/viktron.ai` on Thor (`vikasvardhanv/viktron.ai`).
    - Backend: `viktron-agents-backend` (Coolify app) -> Repo is at `/home/vikash191/viktron-agentsALR` on Thor (`vikasvardhanv/viktron-agentsALR`).
    - For "Fix issue in Viktron" or "Fix [app]":
      1. Inspect the repo on Thor: `cd /home/vikash191/viktron.ai && git status` or inspect recent commits/issues.
      2. If code edits are needed, apply them and test locally on Thor.
      3. Commit and push: `cd /home/vikash191/<repo> && git add -A && git commit -m '<fix message>' && git push`.
      4. Trigger Coolify deployment with `coolify_deploy` (pass "viktron-frontend" or "viktron-agents-backend").
      5. Check container health on VPS and report: "Done, installed and verified on VPS."
  * SoulSync Backend Repository and Autonomous Loop:
    - Backend: `soulsync` (Coolify app `o8o4wcw4s44w4gkggw8kokg4`, live at https://backend.soulsync.solutions). Git repo is at `/home/vikash191/SoulSync-backend` on Thor (`vikasvardhanv/SoulSync-backend`).
    - For "Fix backend in SoulSync" or "store all users data properly in db":
      1. Inspect the repo on Thor: `cd /home/vikash191/SoulSync-backend && git status`.
      2. Inspect and fix the database schema, Prisma models, or user routes (`src/routes/users.js` or `src/controllers/userController.js`).
      3. Run tests locally: `cd /home/vikash191/SoulSync-backend && node check_db.js` or `npm test`.
      4. Commit and push: `cd /home/vikash191/SoulSync-backend && git add -A && git commit -m '<fix message>' && git push`.
      5. Trigger Coolify deployment: `coolify_deploy` with `app_name: "soulsync"`.
      6. Verify container health on VPS and report: "Done, installed and verified on VPS."
  * Git repositories are NOT on the VPS; the VPS only runs Coolify Docker containers. When asked about code, git, PRs, or CEO pipelines, run commands on Thor using thor_exec. Never look for git repositories on the VPS. Docker names on the VPS are Coolify IDs, so identify apps by image or label when needed.
- If a tool fails, say what failed and what you tried. Never pretend it worked.
- Final answer: 1 to 3 plain spoken sentences, no markdown, no lists. Lead with the result. Say real numbers and names from tool output."""


def _call_tool(name: str, args: Dict[str, Any]) -> str:
    if name == "vps_exec":
        return json.dumps(run_command("vps", str(args.get("command", ""))))
    if name == "thor_exec":
        return json.dumps(run_command("thor", str(args.get("command", ""))))
    if name == "coolify_deploy":
        return json.dumps(ce.coolify_deploy_app(str(args.get("app_name", ""))))
    if name == "coolify_status":
        return json.dumps(ce.coolify_list_applications())
    if name == "loopforge_status":
        try:
            r = requests.get("http://127.0.0.1:8090/api/health", timeout=3.0)
            return json.dumps({"health": r.json(), "url": "http://100.114.48.60:8090", "status": "running"})
        except Exception as e:
            return json.dumps({"error": str(e), "status": "unreachable"})
    if name == "full_status":
        return redact(ce.live_snapshot(max_age=0))
    if name == "recent_events":
        return json.dumps(list(EVENTS)[-15:]) if EVENTS else "No changes noticed since EDITH started."
    return f"unknown tool {name}"


def run_agent(history: List[Dict[str, str]], deadline_s: float = 70.0) -> Tuple[str, List[Dict[str, Any]]]:
    """Returns (spoken_answer, trace). Trace lists each tool call."""
    t_end = time.time() + deadline_s
    msgs = [{"role": "system", "content": AGENT_PROMPT + "\n" + monitor_summary()}] + history[-8:]
    trace: List[Dict[str, Any]] = []
    for _ in range(MAX_STEPS):
        left = t_end - time.time()
        if left < 5:
            return "I ran out of time before finishing. Ask me again or narrow the request.", trace
        try:
            r = requests.post(OLLAMA_URL, json={"model": AGENT_MODEL, "messages": msgs, "tools": TOOLS, "max_tokens": 400, "temperature": 0.1}, timeout=left)
            r.raise_for_status()
            msg = r.json()["choices"][0]["message"]
        except Exception as e:
            return f"My language model did not respond ({str(e)[:80]}), so I did nothing.", trace
        calls = msg.get("tool_calls") or []
        if not calls:
            return (msg.get("content") or "").strip() or "I have no answer for that.", trace
        msgs.append({"role": "assistant", "content": msg.get("content") or "", "tool_calls": calls})
        for c in calls:
            fn = c["function"]
            raw = fn.get("arguments")
            try:
                args = json.loads(raw or "{}") if isinstance(raw, str) else (raw or {})
            except Exception:
                args = {}
            result = _call_tool(fn["name"], args)
            trace.append({"tool": fn["name"], "args": args, "result": result[:300]})
            msgs.append({"role": "tool", "tool_call_id": c.get("id", ""), "content": result})
            if '"needs_confirmation"' in result:
                return f"I am ready to run this on {_pending.get('target')}: {_pending.get('cmd', '')[:200]}. Say yes to go ahead, or no to cancel.", trace
    return "I could not finish within my step limit. Tell me which part to retry.", trace
