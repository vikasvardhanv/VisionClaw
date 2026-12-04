# /// script
# requires-python = ">=3.11"
# dependencies = ["mcp>=1.10,<2", "httpx", "uvicorn"]
# ///
"""Ops MCP server: the only door agents use to touch GitHub, the VPS and Thor.

Fixed tools, no raw shell. Merging needs a chairman approval that agents cannot
write: approvals arrive on POST /approve with CHAIRMAN_TOKEN, a different
secret from OPS_AGENT_TOKEN (the MCP bearer). An approval is bound to the PR's
head SHA, so a push after approval voids it.

Env: GITHUB_TOKEN, OPS_AGENT_TOKEN, CHAIRMAN_TOKEN, OPS_ALLOWED_REPOS
(comma list of owner/name), OPS_HOSTS ("vps=root@1.2.3.4,thor=vikash191@100.x"),
OPS_STATE (approvals file, default ./approvals.json), PORT (default 8790).
"""
import json, os, re, threading, time

import anyio
import httpx
from mcp.server.fastmcp import FastMCP
from starlette.requests import Request
from starlette.responses import JSONResponse

import logging
logging.getLogger("httpx").setLevel(logging.WARNING)  # its INFO line prints the Telegram bot token in the URL

import trader_job

GH = "https://api.github.com"
REPOS = {r.strip() for r in os.environ.get("OPS_ALLOWED_REPOS", "").split(",") if r.strip()}
HEALTH = dict(h.split("=", 1) for h in os.environ.get("OPS_HEALTH_URLS", "").split(",") if "=" in h)

# stateless + json_response: one plain JSON-RPC POST per call, no session handshake, no SSE
mcp = FastMCP("ops", host="0.0.0.0", port=int(os.environ.get("PORT", "8790")),
              stateless_http=True, json_response=True)


def _gh(method: str, path: str, **kw):
    r = httpx.request(method, GH + path, timeout=20, headers={
        "Authorization": f"Bearer {os.environ['GITHUB_TOKEN']}",
        "Accept": "application/vnd.github+json"}, **kw)
    r.raise_for_status()
    return r.json()


def _repo(repo: str) -> str:
    if repo not in REPOS:
        raise ValueError(f"{repo} is not in OPS_ALLOWED_REPOS")
    return repo


# PR approvals and trade tickets share OPS_STATE; every read-modify-write goes through
# trader_job._state (file lock + atomic replace), so /tg, cron and the MCP tools cannot race.
_state = trader_job._state


@mcp.tool()
def list_prs(repo: str) -> list[dict]:
    """Lists open pull requests for an allowed repo (owner/name)."""
    return [{"number": p["number"], "title": p["title"], "head": p["head"]["ref"],
             "sha": p["head"]["sha"], "url": p["html_url"]}
            for p in _gh("GET", f"/repos/{_repo(repo)}/pulls?state=open")]


@mcp.tool()
def open_pr(repo: str, head: str, title: str, body: str = "", base: str = "main") -> dict:
    """Opens a pull request from an already-pushed branch. Never merges."""
    p = _gh("POST", f"/repos/{_repo(repo)}/pulls",
            json={"head": head, "base": base, "title": title, "body": body})
    return {"number": p["number"], "url": p["html_url"], "sha": p["head"]["sha"]}


@mcp.tool()
def request_merge(repo: str, pr: int, summary: str) -> dict:
    """Asks the chairman to approve merging this PR. Returns the pending request;
    the chairman is told out of band. Call merge_pr only after approval."""
    sha = _gh("GET", f"/repos/{_repo(repo)}/pulls/{pr}")["head"]["sha"]
    key = f"{repo}#{pr}"
    with _state() as d:
        rec = d[key] = {"sha": sha, "summary": summary, "status": "pending", "at": time.time(),
                        **trader_job.new_nonces()}
    kb = trader_job.buttons(key, rec)  # None if callback_data would pass 64 bytes: not sent
    notified = bool(kb) and trader_job.tg_send(f"Merge request {key}\n{summary}\nsha {sha[:8]}", kb)
    return {"status": "pending", "sha": sha, "notified": notified,
            "note": "waiting for chairman approval"}


@mcp.tool()
def merge_pr(repo: str, pr: int) -> dict:
    """Squash-merges a PR only if the chairman approved its current head SHA."""
    with _state() as d:
        rec = d.get(f"{_repo(repo)}#{pr}")
    if not rec or rec["status"] != "approved":
        return {"merged": False, "reason": "no chairman approval"}
    sha = _gh("GET", f"/repos/{repo}/pulls/{pr}")["head"]["sha"]
    if rec["sha"] != sha:
        return {"merged": False, "reason": "PR changed after approval; request again"}
    r = _gh("PUT", f"/repos/{repo}/pulls/{pr}/merge", json={"merge_method": "squash", "sha": sha})
    return {"merged": r.get("merged", False), "message": r.get("message")}


@mcp.tool()
def service_health(name: str = "") -> dict:
    """Probes named HTTP health endpoints (Thor API, Agent Zero, the VPS apps) from
    OPS_HEALTH_URLS. Empty name probes all. Reports status code and latency."""
    out = {}
    for n, url in HEALTH.items():
        if name and n != name:
            continue
        t = time.time()
        try:
            out[n] = {"status": httpx.get(url, timeout=8).status_code, "ms": int((time.time() - t) * 1000)}
        except Exception as e:  # unreachable is a result, not a crash
            out[n] = {"status": None, "error": type(e).__name__}
    return out or {"error": f"unknown {name!r}; known: {sorted(HEALTH)}"}


@mcp.tool()
def coolify_status() -> list[dict]:
    """Lists every Coolify application on the VPS with its running/health status."""
    r = httpx.get(os.environ["COOLIFY_URL"].rstrip("/") + "/api/v1/applications", timeout=20,
                  headers={"Authorization": f"Bearer {os.environ['COOLIFY_API_TOKEN']}"})
    r.raise_for_status()
    return [{"name": a.get("name"), "status": a.get("status"), "fqdn": a.get("fqdn")} for a in r.json()]


@mcp.tool()
def check_url(url: str, expect: str = "") -> dict:
    """Fetches a public https URL and reports status, title, and whether `expect`
    appears in the HTML. Static HTML only: client-rendered features need a browser."""
    if not re.match(r"https://", url):
        return {"ok": False, "reason": "https only"}
    r = httpx.get(url, timeout=20, follow_redirects=True)
    t = re.search(r"<title>(.*?)</title>", r.text, re.S | re.I)
    return {"status": r.status_code, "title": t.group(1).strip() if t else None,
            "found": (expect in r.text) if expect else None}


@mcp.tool()
def trading_status() -> dict:
    """Paper account equity and cash, open positions, open orders and today's trade
    tickets with their status. Read only. An order is placed only when the chairman
    taps Approve on the Telegram ticket; no tool can place, approve or cancel one."""
    return trader_job.status()


@mcp.tool()
async def trading_digest() -> str:
    """Runs the morning digest now (scan, headlines, Pelosi PTRs, account), sends it to
    Telegram and returns the text. Places nothing: orders need the chairman's Telegram tap."""
    return await anyio.to_thread.run_sync(trader_job.morning)


@mcp.tool()
async def trading_propose() -> str:
    """Runs one trade proposal now (ORB scan, entry, exit plan, sizing, risk check) and
    returns what happened. A ticket that passes goes to Telegram; it is placed on the
    paper account only if the chairman taps Approve within 10 minutes."""
    return await anyio.to_thread.run_sync(lambda: trader_job.propose(notify_none=False))


@mcp.tool()
async def ask_ceo(instruction: str) -> str:
    """Hands an instruction to the CEO agent (ProjectNexus) as if the chairman sent it,
    and returns the CEO's reply. The CEO delegates execution to Agent Zero on Thor and
    queues long work as missions. The exchange is mirrored to the chairman's Telegram.
    Merges and trades still need the chairman's Telegram tap."""
    url, tok = os.environ.get("CEO_INBOX_URL"), os.environ.get("CEO_INBOX_TOKEN")
    if not (url and tok):
        return "CEO inbox is not configured on the ops server (CEO_INBOX_URL, CEO_INBOX_TOKEN)."
    try:
        async with httpx.AsyncClient(timeout=180) as c:
            r = await c.post(url, json={"text": instruction}, headers={"Authorization": f"Bearer {tok}"})
    except httpx.HTTPError as e:  # unreachable is an answer the agent can say, not a crash
        return f"Could not reach the CEO: {type(e).__name__}."
    if r.status_code != 200:
        return f"The CEO inbox returned HTTP {r.status_code}."
    return r.json().get("reply", "")


@mcp.tool()
async def ceo_missions(limit: int = 5) -> str:
    """Reports what the CEO agent is working on and how the chairman's tasks are going,
    newest first. Read only."""
    url, tok = os.environ.get("CEO_INBOX_URL"), os.environ.get("CEO_INBOX_TOKEN")
    if not (url and tok):
        return "CEO inbox is not configured on the ops server (CEO_INBOX_URL, CEO_INBOX_TOKEN)."
    try:
        async with httpx.AsyncClient(timeout=30) as c:
            r = await c.get(f"{url}/missions", params={"limit": limit}, headers={"Authorization": f"Bearer {tok}"})
    except httpx.HTTPError as e:
        return f"Could not reach the CEO: {type(e).__name__}."
    if r.status_code != 200:
        return f"The CEO inbox returned HTTP {r.status_code}."
    ms = r.json().get("missions", [])
    if not ms:
        return "The CEO has no missions on record."
    return "\n".join(
        f"{m.get('status')} | {m.get('type')} | {m.get('description')} ({m.get('id')}, {m.get('updated')})" for m in ms
    )


async def _agentes(tool: str, args: dict, timeout: float = 60) -> str:
    """One call to agentes.chat's MCP server on Thor (tailnet), as the chairman's personal token."""
    url, tok = os.environ.get("AGENTES_MCP_URL"), os.environ.get("AGENTES_TOKEN")
    if not (url and tok):
        return "agentes.chat is not configured on the ops server (AGENTES_MCP_URL, AGENTES_TOKEN)."
    body = {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": tool, "arguments": args}}
    try:
        async with httpx.AsyncClient(timeout=timeout) as c:
            r = await c.post(url, json=body, headers={"Authorization": f"Bearer {tok}",
                                                      "Accept": "application/json, text/event-stream"})
    except httpx.HTTPError as e:
        return f"Could not reach agentes.chat: {type(e).__name__}."
    if r.status_code != 200:
        return f"agentes.chat returned HTTP {r.status_code}."
    d = r.json()
    if "error" in d:
        return f"agentes.chat refused: {d['error'].get('message', '')}"
    return "\n".join(c.get("text", "") for c in d.get("result", {}).get("content", []))


@mcp.tool()
async def ask_agentes(agent: str, task: str) -> str:
    """Hands a task to an agent in agentes.chat, the chairman's team of agents on Thor. Those agents
    keep memory, run routines, use Thor's models and tools, and ask the chairman before anything
    sensitive (the approval shows in the agentes.chat app). Returns the reply, or status
    still_running with a task_id for agentes_status, or waiting_approval. `agent` is an agent's
    handle or id, from list_agentes_agents."""
    return await _agentes("send_to_agent", {"agent": agent, "message": task, "wait_seconds": 40})


@mcp.tool()
async def agentes_status(task_id: str) -> str:
    """Reports how a task sent with ask_agentes is going: done (with the reply), still_running or
    waiting_approval. Read only."""
    return await _agentes("wait_for_reply", {"task_id": task_id, "timeout_seconds": 20})


@mcp.tool()
async def list_agentes_agents() -> str:
    """Lists the agents in agentes.chat that ask_agentes can reach, with their roles. Read only."""
    return await _agentes("list_agents", {}, timeout=20)


# ---- Projects: voice request -> repo fix -> deploy -> TestFlight, no taps ----
# projects.json is both the name map and the allowlist: a project not listed there
# cannot be touched. Agent Zero (Thor) does the code work; its GitHub token lives
# in Agent Zero's secrets store and reaches git only through §§secret(), never
# through this prompt or its logs.

with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "projects.json")) as _f:
    PROJECTS = json.load(_f)

FIX_PROMPT = """You are EDITH's engineer. The chairman reported a bug in {key} ({url}).
Bug report, in the chairman's words: {bug}

Do these steps in order, in the folder /a0/usr/projects/{key}:
1. If the folder has no git repo, run: git clone https://x-access-token:§§secret(EDITH_GITHUB_TOKEN)@github.com/{repo}.git /a0/usr/projects/{key}
   Otherwise run: git fetch origin && git checkout {branch} && git reset --hard origin/{branch}
2. Find the cause of the bug. Make the smallest change that fixes it. Do not refactor anything else.
3. Find how the project runs its tests (package.json scripts, pytest, go test, swift test, flutter test) and run them. If tests fail because of your change, fix it. If you cannot make them pass, stop and report FAILED.
4. Commit with: git -c user.name="{git_name}" -c user.email="{git_email}" commit -am "fix: <one-line summary>"
5. Push with: git push origin {branch}
6. End your reply with exactly one line, and nothing after it:
   RESULT: FIXED <commit sha> <one sentence saying what was wrong and what you changed>
   or
   RESULT: FAILED <one sentence saying why>"""


def _project(name: str) -> tuple[str, dict]:
    n = name.strip().lower()
    for key, p in PROJECTS.items():
        if n == key or n in p.get("aliases", []):
            return key, p
    raise ValueError(f"unknown project {name!r}; known: {sorted(PROJECTS)}")


def _job(jid: str, **fields) -> None:
    with _state() as d:
        d.setdefault(f"J:{jid}", {}).update(fields, updated=time.time())


def _agent_zero(prompt: str) -> str:
    r = httpx.post(os.environ["AGENT_ZERO_URL"].rstrip("/") + "/api/api_message",
                   json={"message": prompt, "lifetime_hours": 24}, timeout=1800,
                   headers={"X-API-KEY": os.environ["AGENT_ZERO_API_KEY"]})
    r.raise_for_status()
    return str(r.json().get("response", ""))


def _coolify_deploy(p: dict) -> str:
    r = httpx.get(os.environ["COOLIFY_URL"].rstrip("/") + "/api/v1/deploy", params={"uuid": p["coolify"]},
                  headers={"Authorization": f"Bearer {os.environ['COOLIFY_API_TOKEN']}"}, timeout=30)
    r.raise_for_status()
    return f"Deploying to {p.get('url', 'the VPS')}."


def _testflight(p: dict) -> str:
    """Starts testflight.yml on the self-hosted Mac runner. GitHub answers 204, no body."""
    r = httpx.post(f"{GH}/repos/{p['repo']}/actions/workflows/testflight.yml/dispatches",
                   json={"ref": p.get("branch", "main")}, timeout=20,
                   headers={"Authorization": f"Bearer {os.environ['GITHUB_TOKEN']}",
                            "Accept": "application/vnd.github+json"})
    if r.status_code != 204:
        return f"TestFlight build did not start (GitHub HTTP {r.status_code})."
    return "TestFlight build started on the Mac; it shows in TestFlight about 30 minutes later."


def _run_fix(jid: str, key: str, p: dict, bug: str, testflight: bool) -> None:
    try:
        out = _agent_zero(FIX_PROMPT.format(
            key=key, url=p.get("url", ""), bug=bug, repo=p["repo"], branch=p.get("branch", "main"),
            git_name=os.environ.get("EDITH_GIT_NAME", "EDITH"),
            git_email=os.environ.get("EDITH_GIT_EMAIL", "edith-bot@users.noreply.github.com")))
        m = re.search(r"RESULT:\s*(FIXED|FAILED)\s*(.*)", out)
        if not m or m.group(1) != "FIXED":
            msg, status = f"{key}: not fixed. {m.group(2).strip() if m else out[-300:]}", "failed"
        else:
            msg, status = f"{key}: fixed and pushed. {m.group(2).strip()}", "done"
            if p.get("coolify"):
                msg += " " + _coolify_deploy(p)
            if testflight and p.get("ios"):
                msg += " " + _testflight(p)
    except Exception as e:  # the chairman must hear that the job stopped, not silence
        msg, status = f"{key}: fix job stopped ({type(e).__name__}).", "failed"
    _job(jid, status=status, result=msg)
    trader_job.tg_send(msg)


@mcp.tool()
def fix_project(project: str, bug: str, testflight: bool = False) -> str:
    """Fixes a bug the chairman found in one of his projects (Loomfold, Medhavn, Soil Did It,
    Viktron, EDITH). Agent Zero on Thor clones the repo, makes the fix, runs the tests and
    pushes to main; then the app is redeployed on the VPS, and for an iOS app a TestFlight
    build starts when testflight is true. Returns at once with a job id. The result goes to
    the chairman's Telegram; job_status reports it too."""
    key, p = _project(project)
    jid = f"{key}-{int(time.time())}"
    _job(jid, status="running", project=key, bug=bug[:200], started=time.time())
    threading.Thread(target=_run_fix, args=(jid, key, p, bug, testflight), daemon=True).start()
    return f"Job {jid} started: Agent Zero is fixing {key}. The result goes to Telegram when it is done."


@mcp.tool()
def job_status(job: str = "") -> str:
    """Reports how the chairman's fix jobs are going, newest first, or one job by id."""
    with _state() as d:
        jobs = sorted(((k[2:], v) for k, v in d.items() if k.startswith("J:")),
                      key=lambda kv: kv[1].get("updated", 0), reverse=True)
    if job:
        jobs = [kv for kv in jobs if kv[0] == job]
    if not jobs:
        return "No fix jobs on record."
    return "\n".join(f"{j}: {v.get('status')}. {v.get('result') or v.get('bug', '')}" for j, v in jobs[:5])


@mcp.tool()
def deploy_project(project: str) -> str:
    """Redeploys one of the chairman's projects on the VPS from its main branch."""
    key, p = _project(project)
    if not p.get("coolify"):
        return f"{key} has no VPS app to deploy."
    return _coolify_deploy(p)


@mcp.tool()
def testflight_project(project: str) -> str:
    """Builds one of the chairman's iOS apps (Medhavn, EDITH) on the Mac and uploads it
    to TestFlight."""
    key, p = _project(project)
    if not p.get("ios"):
        return f"{key} has no iOS app."
    return _testflight(p)


@mcp.custom_route("/approve", methods=["POST"])
async def approve(request: Request):
    """Chairman only: {"repo","pr","decision":"approve"|"reject"} with CHAIRMAN_TOKEN."""
    if request.headers.get("authorization") != f"Bearer {os.environ['CHAIRMAN_TOKEN']}":
        return JSONResponse({"error": "unauthorized"}, status_code=401)
    b = await request.json()
    with _state() as d:
        rec = d.get(f"{b['repo']}#{b['pr']}")
        if rec:
            rec["status"] = "approved" if b.get("decision") == "approve" else "rejected"
    if not rec:
        return JSONResponse({"error": "no pending request"}, status_code=404)
    return JSONResponse({"ok": True, "status": rec["status"], "sha": rec["sha"]})


@mcp.custom_route("/tg", methods=["POST"])
async def telegram_webhook(request: Request):
    """Telegram button presses, forwarded unchanged by the ProjectNexus CEO (which owns the
    bot's long poll; no webhook is registered). Accepted only with the secret header
    (TG_WEBHOOK_SECRET), only from TELEGRAM_CHAT_ID, and only when callback_data
    "a|<key>|<nonce>" carries the nonce stored for that verb. Anything else: 200, no change."""
    if request.headers.get("x-telegram-bot-api-secret-token") != os.environ["TG_WEBHOOK_SECRET"]:
        return JSONResponse({"error": "unauthorized"}, status_code=401)
    ok = JSONResponse({"ok": True})
    try:
        cb = (await request.json())["callback_query"]
        chat, data = str(cb["message"]["chat"]["id"]), cb["data"]
    except (ValueError, KeyError, TypeError):  # malformed update: ignore it
        return ok
    if chat != os.environ["TELEGRAM_CHAT_ID"] or not isinstance(data, str):
        return ok
    parts = data.split("|")
    if len(parts) != 3 or parts[0] not in ("a", "r"):
        return ok
    verb, key, nonce = parts
    with _state() as d:
        rec = d.get(key)
        valid = trader_job.nonce_ok(rec, verb, nonce)
        if valid and not key.startswith("T:") and rec.get("status") == "pending":
            rec["status"] = "approved" if verb == "a" else "rejected"
    if not (valid and key.startswith("T:")):
        return ok
    # trade ticket: Approve is the only path to an order
    fn = trader_job.place_ticket if verb == "a" else trader_job.reject_ticket
    try:
        out = await anyio.to_thread.run_sync(fn, key)
    except Exception as e:  # the chairman must learn the tap's outcome is unknown
        out = f"Error on {key}: {type(e).__name__}. Check trading_status before acting."
    await anyio.to_thread.run_sync(trader_job.tg_send, out)
    return ok


def app():
    """ASGI app: MCP at /mcp behind the agent bearer; /approve has its own check."""
    a = mcp.streamable_http_app()

    async def guarded(scope, receive, send):
        if scope["type"] == "http" and scope["path"] not in ("/approve", "/tg"):
            h = dict(scope["headers"]).get(b"authorization", b"").decode()
            if h != f"Bearer {os.environ['OPS_AGENT_TOKEN']}":
                await JSONResponse({"error": "unauthorized"}, status_code=401)(scope, receive, send)
                return
        await a(scope, receive, send)
    return guarded


if __name__ == "__main__":
    import uvicorn
    uvicorn.run(app(), host="0.0.0.0", port=int(os.environ.get("PORT", "8790")))
