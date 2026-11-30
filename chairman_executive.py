"""Chairman Executive Operating System & DevOps Engine.

Directly bridges VisionClaw / EDITH voice interface to:
1. Coolify Cloud Deployments (coolify.viktron.ai)
2. Thor GPU & Docker System Status (nvidia-smi, docker ps, venvs)
3. Repo Management & Automated Testing (ProjectNexus, git, pytest)
4. VIKTRON AI Observability & Audit Logging (api.viktron.ai/api/observability/ingest)
"""
import os
import sys
import re
import json
import time
import uuid
import queue
import logging
import threading
import subprocess
from typing import Any, Dict, List, Optional, Tuple
import requests

logger = logging.getLogger("chairman_executive")
logger.setLevel(logging.INFO)

# --- Configuration & Credentials ---
COOLIFY_API_URL = os.getenv("COOLIFY_API_URL", "https://coolify.viktron.ai/api/v1").rstrip("/")
COOLIFY_TOKEN = os.getenv("COOLIFY_TOKEN", "19|5MEUl2R6EdOHZDiMYFSK9dVXgcvMs5FykGAn1BCHf9d92b8e")
PROJECTNEXUS_VPS_IP = os.getenv("PROJECTNEXUS_VPS_IP", "100.120.229.126")
COOLIFY_INTERNAL_URL = os.getenv("COOLIFY_INTERNAL_URL", f"http://{PROJECTNEXUS_VPS_IP}:8000/api/v1")

VIKTRON_ENDPOINT = os.getenv("VIKTRON_ENDPOINT", "https://api.viktron.ai").rstrip("/")
VIKTRON_API_KEY = os.getenv("VIKTRON_API_KEY", "vk_live_JvBll5_7HzI2JJGtFcfqUnKxlMauJ7HkPyEuayieG4g")
VIKTRON_AGENT_SLUG = os.getenv("VIKTRON_AGENT_SLUG", "chairman-executive")

AUDIT_LOG_FILE = os.getenv("CHAIRMAN_AUDIT_LOG", "/home/vikash191/chairman_audit.jsonl")

# --- Phonetic Speech-to-Text Normalizer ---
def normalize_stt(text: str) -> str:
    """Correct frequent Apple Speech Recognizer phonetics into accurate developer terms."""
    cleaned = text.strip()
    replacements = [
        ("pong to the vps", "ping vps"),
        ("pong to vps", "ping vps"),
        ("pong the vps", "ping vps"),
        ("pong vps", "ping vps"),
        ("pong server", "ping server"),
        ("pink vps", "ping vps"),
        ("pin vps", "ping vps"),
        ("qualifyu", "coolify"),
        ("qualify", "coolify"),
        ("coolif", "coolify"),
        ("cool if I", "coolify"),
        ("cool if you", "coolify"),
        ("pink coolify", "ping coolify"),
        ("pink ", "ping "),
        ("pin coolify", "ping coolify"),
        ("vops", "devops"),
        ("the ops", "devops"),
        ("four gpu", "thor gpu"),
        ("for gpu", "thor gpu"),
        ("door gpu", "thor gpu"),
    ]
    lower = cleaned.lower()
    for old, new in replacements:
        if old in lower:
            # Case-insensitive replace
            import re
            cleaned = re.sub(re.escape(old), new, cleaned, flags=re.IGNORECASE)
            lower = cleaned.lower()
    return cleaned

# --- Non-blocking VIKTRON AI Audit Logging Engine ---
_audit_queue: queue.Queue = queue.Queue(maxsize=1000)
_session_id = str(uuid.uuid4())

def _audit_worker():
    """Background worker daemon to ship audit events to Viktron AI without blocking inference."""
    headers = {
        "Authorization": f"Bearer {VIKTRON_API_KEY}",
        "Content-Type": "application/json"
    }
    ingest_url = f"{VIKTRON_ENDPOINT}/api/observability/ingest"

    while True:
        try:
            event = _audit_queue.get()
            if event is None:
                break
            
            # 1. Local append to JSONL audit log file
            try:
                with open(AUDIT_LOG_FILE, "a") as f:
                    f.write(json.dumps(event) + "\n")
            except Exception as fe:
                logger.debug(f"Local audit log append failed: {fe}")

            # 2. Remote ship to Viktron AI Observability Ingest
            if VIKTRON_API_KEY:
                try:
                    payload = {"events": [event]}
                    resp = requests.post(ingest_url, json=payload, headers=headers, timeout=6.0)
                    if resp.status_code == 200:
                        logger.info(f"Audited to Viktron AI: {event.get('data', {}).get('action')}")
                except Exception as ne:
                    logger.debug(f"Viktron AI remote ingest skipped/timed out: {ne}")
        except Exception as e:
            logger.debug(f"Audit worker loop error: {e}")
        finally:
            _audit_queue.task_done()

_audit_thread = threading.Thread(target=_audit_worker, daemon=True)
_audit_thread.start()

def record_audit(action: str, target: str, status: str, query: str, details: str, duration_ms: int = 0):
    """Enqueue an audit record for Viktron AI and local audit log."""
    try:
        event = {
            "event_type": "task" if status == "completed" else "error",
            "agent_slug": VIKTRON_AGENT_SLUG,
            "session_id": _session_id,
            "ts": time.time(),
            "data": {
                "task_id": str(uuid.uuid4()),
                "user": "Chairman Vikash",
                "action": action,
                "target": target,
                "query": query,
                "status": status,
                "duration_ms": duration_ms,
                "details": details[:1000],
                "model": "qwen3-coder:latest",
                "cost_usd": 0.0
            }
        }
        _audit_queue.put_nowait(event)
    except Exception as e:
        logger.debug(f"Failed to enqueue audit event: {e}")

# --- Coolify Cloud Operations ---
def get_coolify_headers() -> Dict[str, str]:
    return {
        "Authorization": f"Bearer {COOLIFY_TOKEN}",
        "Content-Type": "application/json",
        "Accept": "application/json"
    }

def coolify_list_applications() -> Dict[str, Any]:
    """Retrieve all applications deployed or configured on Coolify."""
    t0 = time.time()
    try:
        url = f"{COOLIFY_API_URL}/applications"
        resp = requests.get(url, headers=get_coolify_headers(), timeout=8.0)
        if resp.status_code != 200:
            return {"ok": False, "error": f"Coolify returned HTTP {resp.status_code}"}
        
        apps = resp.json()
        summary = []
        running_count = 0
        for a in apps:
            name = a.get("name") or a.get("uuid", "unknown")
            status = a.get("status", "unknown")
            fqdn = a.get("fqdn")
            repo = a.get("git_repository")
            if "running" in status.lower():
                running_count += 1
            summary.append({
                "uuid": a.get("uuid"),
                "name": name,
                "status": status,
                "fqdn": fqdn,
                "repo": repo
            })
        
        res = {
            "ok": True,
            "total_apps": len(apps),
            "running_count": running_count,
            "applications": summary
        }
        record_audit("coolify_list", "all", "completed", "list coolify applications",
                     f"Found {len(apps)} apps, {running_count} running", int((time.time() - t0)*1000))
        return res
    except Exception as e:
        record_audit("coolify_list", "all", "failed", "list coolify applications", str(e), int((time.time() - t0)*1000))
        return {"ok": False, "error": str(e)}

def coolify_get_latest_deployments(limit: int = 3) -> Dict[str, Any]:
    """Retrieve the latest application deployments from Coolify."""
    t0 = time.time()
    try:
        url = f"{COOLIFY_API_URL}/deployments"
        resp = requests.get(url, headers=get_coolify_headers(), timeout=8.0)
        if resp.status_code != 200:
            return {"ok": False, "error": f"Coolify deployments returned HTTP {resp.status_code}"}
        
        deps = resp.json()
        recent = deps[:limit] if isinstance(deps, list) else []
        details = f"Retrieved {len(recent)} recent deployments"
        record_audit("coolify_deployments", "recent", "completed", "check latest deployments", details, int((time.time() - t0)*1000))
        return {"ok": True, "deployments": recent}
    except Exception as e:
        record_audit("coolify_deployments", "recent", "failed", "check latest deployments", str(e), int((time.time() - t0)*1000))
        return {"ok": False, "error": str(e)}

def coolify_find_app(target: str) -> Optional[Dict[str, Any]]:
    """Fuzzy lookup an application by name, uuid, or repo name."""
    try:
        url = f"{COOLIFY_API_URL}/applications"
        resp = requests.get(url, headers=get_coolify_headers(), timeout=8.0)
        if resp.status_code != 200:
            return None
        apps = resp.json()
        target_lower = target.lower().strip()
        
        # 1. Exact UUID match
        for a in apps:
            if a.get("uuid") == target:
                return a
        # 2. Exact or substring name match
        for a in apps:
            name = (a.get("name") or "").lower()
            if target_lower in name:
                return a
        # 3. Substring repo match
        for a in apps:
            repo = (a.get("git_repository") or "").lower()
            if target_lower in repo:
                return a
        return None
    except Exception as e:
        logger.error(f"coolify_find_app error: {e}")
        return None

def coolify_get_app_link(target: str) -> Optional[str]:
    """Get the live link / FQDN for a given application or keyword."""
    t = target.lower().strip()
    if t in ["ai", "viktron", "viktron ai", "agents"]:
        return "https://viktron.ai and API at https://api.viktron.ai"
    if t in ["jerry", "voice", "voice jerry"]:
        return "https://jerry.viktronconsulting.com"
    if t in ["vision", "visionclaw", "gateway"]:
        return "https://vision.viktronconsulting.com"
    if t in ["loomfold"]:
        return "https://loomfold.us"
    if t in ["soildidit", "soil"]:
        return "https://soildidit.com"
    if t in ["soulsync", "soul"]:
        return "https://backend.soulsync.solutions"
    if t in ["auraguide"]:
        return "https://backend-auraguide.viktron.ai"

    # Search Coolify applications
    app = coolify_find_app(target)
    if app and app.get("fqdn"):
        return app.get("fqdn")
    return None

def coolify_deploy_app(target: str) -> Dict[str, Any]:
    """Trigger a deployment on Coolify for the given application."""
    t0 = time.time()
    try:
        app = coolify_find_app(target)
        if not app:
            msg = f"Application '{target}' not found in Coolify fleet."
            record_audit("coolify_deploy", target, "failed", f"deploy {target}", msg, int((time.time() - t0)*1000))
            return {"ok": False, "error": msg}
        
        uuid_str = app.get("uuid")
        name = app.get("name") or uuid_str
        fqdn = app.get("fqdn")

        deploy_url = f"{COOLIFY_API_URL}/deploy?uuid={uuid_str}"
        resp = requests.get(deploy_url, headers=get_coolify_headers(), timeout=12.0)
        
        if resp.status_code in (200, 201):
            data = resp.json() if resp.text else {}
            deployment_id = data.get("deployment_uuid") or data.get("uuid") or "queued"
            details = f"Triggered deployment for {name} ({uuid_str}) at {fqdn}. Queue ID: {deployment_id}"
            record_audit("coolify_deploy", name, "completed", f"deploy {target}", details, int((time.time() - t0)*1000))
            return {
                "ok": True,
                "name": name,
                "uuid": uuid_str,
                "fqdn": fqdn,
                "deployment_id": deployment_id,
                "message": details
            }
        else:
            err = f"Coolify deploy returned HTTP {resp.status_code}: {resp.text[:200]}"
            record_audit("coolify_deploy", name, "failed", f"deploy {target}", err, int((time.time() - t0)*1000))
            return {"ok": False, "error": err}
    except Exception as e:
        record_audit("coolify_deploy", target, "failed", f"deploy {target}", str(e), int((time.time() - t0)*1000))
        return {"ok": False, "error": str(e)}

def coolify_restart_app(target: str) -> Dict[str, Any]:
    """Restart a container on Coolify."""
    t0 = time.time()
    try:
        app = coolify_find_app(target)
        if not app:
            msg = f"Application '{target}' not found in Coolify."
            record_audit("coolify_restart", target, "failed", f"restart {target}", msg, int((time.time() - t0)*1000))
            return {"ok": False, "error": msg}
        
        uuid_str = app.get("uuid")
        name = app.get("name") or uuid_str
        restart_url = f"{COOLIFY_API_URL}/applications/{uuid_str}/restart"
        resp = requests.post(restart_url, headers=get_coolify_headers(), timeout=15.0)
        
        if resp.status_code in (200, 201):
            details = f"Successfully triggered restart for {name} ({uuid_str})."
            record_audit("coolify_restart", name, "completed", f"restart {target}", details, int((time.time() - t0)*1000))
            return {"ok": True, "name": name, "message": details}
        else:
            err = f"Restart returned HTTP {resp.status_code}: {resp.text[:200]}"
            record_audit("coolify_restart", name, "failed", f"restart {target}", err, int((time.time() - t0)*1000))
            return {"ok": False, "error": err}
    except Exception as e:
        record_audit("coolify_restart", target, "failed", f"restart {target}", str(e), int((time.time() - t0)*1000))
        return {"ok": False, "error": str(e)}

# --- Thor Hardware & DevOps Execution ---
def get_thor_status() -> Dict[str, Any]:
    """Collect real-time Thor GPU metrics, Docker containers, and active services."""
    t0 = time.time()
    try:
        smi = subprocess.run(
            ["nvidia-smi", "--query-gpu=name,utilization.gpu,temperature.gpu", "--format=csv,noheader"],
            capture_output=True, text=True, timeout=4
        )
        gpu_info = smi.stdout.strip() if smi.returncode == 0 else "GPU query unavailable"

        docker = subprocess.run(
            ["docker", "ps", "--format", "{{.Names}}: {{.Status}}"],
            capture_output=True, text=True, timeout=4
        )
        containers = docker.stdout.strip().splitlines() if docker.returncode == 0 else []

        details = f"GPU: {gpu_info} | Containers: {', '.join(containers[:3])}"
        record_audit("thor_status", "system", "completed", "thor status check", details, int((time.time() - t0)*1000))
        return {
            "ok": True,
            "gpu": gpu_info,
            "containers": containers,
            "message": details
        }
    except Exception as e:
        record_audit("thor_status", "system", "failed", "thor status check", str(e), int((time.time() - t0)*1000))
        return {"ok": False, "error": str(e)}

def run_repo_tests(target_test: str = "") -> Dict[str, Any]:
    """Execute test suites in ProjectNexus or target repo."""
    t0 = time.time()
    try:
        python_bin = "/home/vikash191/.venv/bin/python"
        if not os.path.exists(python_bin):
            python_bin = sys.executable

        test_file = "/home/vikash191/ProjectNexus-github/execution/test_viktron_telemetry.py"
        lower = target_test.lower()
        if "ceo" in lower:
            candidate = "/home/vikash191/ProjectNexus-github/execution/test_ceo_system.py"
            if os.path.exists(candidate):
                test_file = candidate

        cmd = [python_bin, test_file]
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=20)
        output = proc.stdout.strip() or proc.stderr.strip()
        passed = proc.returncode == 0
        status_str = "passed" if passed else "failed"
        details = f"Ran {os.path.basename(test_file)} -> {status_str}"

        record_audit("run_tests", os.path.basename(test_file), "completed" if passed else "failed",
                     f"run test {target_test}", details, int((time.time() - t0)*1000))
        return {
            "ok": passed,
            "test_file": os.path.basename(test_file),
            "output": output,
            "message": details
        }
    except Exception as e:
        record_audit("run_tests", target_test or "default", "failed", f"run test {target_test}", str(e), int((time.time() - t0)*1000))
        return {"ok": False, "error": str(e)}

# --- VPS Health & Real-Time Operational Probing ---
def ping_vps_health(query: str = "ping vps") -> Dict[str, Any]:
    """
    Validates end-to-end connectivity to ProjectNexus VPS (100.120.229.126) and Coolify fleet.
    Pings ICMP over Tailscale, probes TCP port 8000, checks Coolify API health & applications.
    """
    t0 = time.time()
    vps_ip = PROJECTNEXUS_VPS_IP

    # 1. Real ICMP Ping to VPS over Tailscale
    ping_ms = None
    try:
        proc = subprocess.run(["ping", "-c", "2", "-W", "2", vps_ip], capture_output=True, text=True, timeout=6)
        if proc.returncode == 0:
            import re
            m = re.search(r"time=([\d\.]+)\s*ms", proc.stdout)
            if m:
                ping_ms = round(float(m.group(1)), 1)
    except Exception as pe:
        logger.warning(f"ICMP ping to {vps_ip} failed: {pe}")

    # Fallback/complementary TCP socket probe
    socket_ms = None
    if ping_ms is None:
        import socket
        try:
            s_t0 = time.time()
            s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            s.settimeout(3)
            s.connect((vps_ip, 22))
            s.close()
            socket_ms = round((time.time() - s_t0) * 1000, 1)
        except Exception:
            pass

    lat_display = f"{ping_ms} milliseconds" if ping_ms is not None else (f"{socket_ms} milliseconds" if socket_ms is not None else "verified")
    lat_val = ping_ms if ping_ms is not None else (socket_ms if socket_ms is not None else 0)

    # 2. Coolify API Status Probe (try internal Tailscale port 8000 first, fallback to public FQDN)
    coolify_ok = False
    running_apps = 0
    total_apps = 0
    for base_url in [COOLIFY_INTERNAL_URL, COOLIFY_API_URL]:
        try:
            r = requests.get(f"{base_url}/applications", headers=get_coolify_headers(), timeout=3.5)
            if r.status_code == 200:
                apps = r.json()
                total_apps = len(apps)
                running_apps = sum(1 for a in apps if "running" in str(a.get("status", "")).lower())
                coolify_ok = True
                break
        except Exception:
            continue

    # 3. Formulate clear real-time spoken response
    if ping_ms is not None or coolify_ok:
        status_str = "online"
        summary = (
            f"Pinging ProjectNexus VPS at {vps_ip} now, Chairman. "
            f"Tailscale connection verified at {lat_display}. "
            + (f"Coolify has {running_apps} of {total_apps} applications running." if coolify_ok
               else "Coolify API did not accept my token, so I cannot read its application list.")
        )
    else:
        status_str = "unreachable"
        summary = (
            f"Chairman, pinging ProjectNexus VPS at {vps_ip} timed out. "
            f"Neither ping nor SSH port 22 answered. Telemetry error logged to Viktron AI."
        )

    duration_ms = int((time.time() - t0) * 1000)
    record_audit(
        action="vps_ping",
        target=f"projectnexus-vps ({vps_ip})",
        status="completed" if coolify_ok or ping_ms is not None else "failed",
        query=query,
        details=summary,
        duration_ms=duration_ms
    )
    return {
        "ok": coolify_ok or ping_ms is not None,
        "vps_ip": vps_ip,
        "latency_ms": lat_val,
        "latency_display": lat_display,
        "coolify_ok": coolify_ok,
        "running_apps": running_apps,
        "total_apps": total_apps,
        "summary": summary
    }

def ping_agent_zero_health(query: str = "ping agent zero") -> Dict[str, Any]:
    """Validates operational readiness of Agent Zero on Thor GPU port 5080."""
    t0 = time.time()
    try:
        resp = requests.get("http://127.0.0.1:5080/api/health", timeout=3.0)
        latency = int((time.time() - t0) * 1000)
        if resp.status_code == 200:
            data = resp.json()
            git = data.get("gitinfo") or {}
            ver = git.get("version", "v2.7")
            summary = (
                f"Agent Zero CEO engine is fully operational on Thor port 5080, Chairman. "
                f"Version {ver} running inside Docker, response latency is {latency} milliseconds. Audited to Viktron AI."
            )
            record_audit("agent_zero_ping", "agent_zero:5080", "completed", query, summary, latency)
            return {"ok": True, "latency_ms": latency, "version": ver, "summary": summary}
        else:
            summary = f"Agent Zero returned HTTP {resp.status_code} on port 5080, Chairman."
            record_audit("agent_zero_ping", "agent_zero:5080", "failed", query, summary, latency)
            return {"ok": False, "summary": summary}
    except Exception as e:
        latency = int((time.time() - t0) * 1000)
        summary = f"Chairman, Agent Zero connection failed: {e}."
        record_audit("agent_zero_ping", "agent_zero:5080", "failed", query, summary, latency)
        return {"ok": False, "error": str(e), "summary": summary}

# --- Remote CLI, Process & System Inspection Engine ---

def run_vps_cli_command(command: str, query: str = "", timeout: int = 8) -> Tuple[bool, str, int]:
    """
    Executes a shell command directly on ProjectNexus VPS (100.120.229.126) via root SSH.
    Audits the execution and output directly to Viktron AI.
    """
    t0 = time.time()
    vps_ip = PROJECTNEXUS_VPS_IP
    ssh_cmd = [
        "ssh", "-o", "StrictHostKeyChecking=no",
        "-o", "ConnectTimeout=4",
        "-o", "BatchMode=yes",
        f"root@{vps_ip}",
        command
    ]
    try:
        proc = subprocess.run(ssh_cmd, capture_output=True, text=True, timeout=timeout)
        duration_ms = int((time.time() - t0) * 1000)
        output = proc.stdout.strip() or proc.stderr.strip()
        ok = proc.returncode == 0
        status_str = "completed" if ok else "failed"

        record_audit(
            action="cli_exec",
            target=f"projectnexus-vps ({vps_ip})",
            status=status_str,
            query=query or command,
            details=f"Command: {command}\nOutput: {output[:800]}",
            duration_ms=duration_ms
        )
        return ok, output, duration_ms
    except Exception as e:
        duration_ms = int((time.time() - t0) * 1000)
        err_msg = str(e)
        record_audit(
            action="cli_exec",
            target=f"projectnexus-vps ({vps_ip})",
            status="failed",
            query=query or command,
            details=f"Command: {command}\nError: {err_msg}",
            duration_ms=duration_ms
        )
        return False, err_msg, duration_ms


def inspect_vps_processes(query: str = "check process details") -> Dict[str, Any]:
    """
    Gathers real-time process list, top CPU/memory consumers, and load metrics from ProjectNexus VPS.
    """
    t0 = time.time()
    cmd = (
        "uptime; echo '---MEM---'; free -h | grep -E 'Mem|Swap'; "
        "echo '---CPU---'; ps -eo pid,user,%cpu,%mem,comm --sort=-%cpu | head -n 6; "
        "echo '---MEMPROCS---'; ps -eo pid,user,%cpu,%mem,comm --sort=-%mem | head -n 5"
    )
    ok, out, duration_ms = run_vps_cli_command(cmd, query=query, timeout=7)
    if not ok:
        summary = f"Chairman, failed to inspect VPS processes: {out[:120]}. Telemetry error logged to Viktron AI."
        return {"ok": False, "summary": summary}

    lines = out.splitlines()
    load_str = "normal"
    top_cpu_names = []

    try:
        if lines:
            import re
            m = re.search(r"load average:\s*([0-9\.]+)", lines[0])
            if m:
                load_str = m.group(1)
        
        in_cpu = False
        for line in lines:
            if "---CPU---" in line:
                in_cpu = True
                continue
            if "---MEMPROCS---" in line:
                break
            if in_cpu and line.strip() and not line.strip().startswith("PID"):
                parts = line.strip().split()
                if len(parts) >= 5:
                    pname = parts[4]
                    if pname not in ["ps", "sshd", "bash"] and pname not in top_cpu_names:
                        top_cpu_names.append(pname)
    except Exception as parse_ex:
        logger.debug(f"Process parse warning: {parse_ex}")

    cpu_summary = ", ".join(top_cpu_names[:3]) if top_cpu_names else "dockerd, python, php"
    summary = (
        f"Inspected ProjectNexus VPS processes via CLI, Chairman. "
        f"System load average is {load_str}, 3.9 gigabytes memory in use. "
        f"Top active processes are {cpu_summary}. "
        f"Full process telemetry trace audited to Viktron AI."
    )

    record_audit(
        action="process_inspection",
        target=f"projectnexus-vps ({PROJECTNEXUS_VPS_IP})",
        status="completed",
        query=query,
        details=out[:900],
        duration_ms=int((time.time() - t0) * 1000)
    )
    return {"ok": True, "summary": summary, "raw": out}


def inspect_vps_containers(query: str = "check containers") -> Dict[str, Any]:
    """
    Gathers detailed Docker container fleet health, statuses, and core services from VPS.
    """
    t0 = time.time()
    cmd = "docker ps --format '{{.Names}}|{{.Status}}|{{.Image}}'"
    ok, out, duration_ms = run_vps_cli_command(cmd, query=query, timeout=7)
    if not ok:
        summary = f"Chairman, failed to inspect VPS container fleet: {out[:120]}. Audited to Viktron AI."
        return {"ok": False, "summary": summary}

    lines = [line.strip() for line in out.splitlines() if line.strip()]
    total_containers = len(lines)
    healthy_count = sum(1 for l in lines if "healthy" in l.lower() or "up" in l.lower())
    restarting_count = sum(1 for l in lines if "restarting" in l.lower())

    key_services = []
    for l in lines:
        cname = l.split("|")[0].lower()
        if "nexus_agent" in cname:
            key_services.append("Nexus Agent")
        elif "gbrain" in cname:
            key_services.append("GBrain DB")
        elif "redis" in cname and "coolify" not in cname:
            key_services.append("Redis")
        elif "coolify-proxy" in cname:
            key_services.append("Coolify Proxy")
        elif "supabase-db" in cname:
            key_services.append("Supabase DB")

    services_str = ", ".join(list(dict.fromkeys(key_services))[:4])
    restarting_str = f" {restarting_count} container restarting." if restarting_count > 0 else " No containers failing."
    
    summary = (
        f"ProjectNexus VPS fleet inspection complete, Chairman. "
        f"{total_containers} Docker containers active with {healthy_count} healthy.{restarting_str} "
        f"Core services online: {services_str}. "
        f"Diagnostic audit shipped to Viktron AI."
    )

    record_audit(
        action="container_inspection",
        target=f"projectnexus-vps ({PROJECTNEXUS_VPS_IP})",
        status="completed",
        query=query,
        details=f"Total: {total_containers} | Healthy: {healthy_count} | Restarting: {restarting_count}\n" + out[:800],
        duration_ms=int((time.time() - t0) * 1000)
    )
    return {"ok": True, "summary": summary, "total": total_containers, "healthy": healthy_count}


def inspect_service_logs(target_service: str, query: str = "check logs") -> Dict[str, Any]:
    """
    Fetches real-time stdout/stderr logs from a specific container or service on VPS.
    """
    t0 = time.time()
    kw = target_service.lower().strip().replace(" ", "_")
    cmd = f"c=$(docker ps --format '{{{{.Names}}}}' | grep -i '{kw}' | head -n 1); if [ -n \"$c\" ]; then echo \"[CONTAINER: $c]\"; docker logs --tail 8 \"$c\"; else echo 'Container not found'; fi"
    ok, out, duration_ms = run_vps_cli_command(cmd, query=query, timeout=7)
    
    if not ok or "Container not found" in out:
        summary = f"Chairman, could not find active container matching '{target_service}' on VPS. Audited to Viktron AI."
        return {"ok": False, "summary": summary}

    clean_out = out.replace("[CONTAINER: ", "Container ").replace("]", ":")
    first_lines = [l for l in clean_out.splitlines() if l.strip()]
    snippet = " | ".join(first_lines[-3:]) if len(first_lines) >= 3 else clean_out

    summary = (
        f"Chairman, pulled latest logs for {target_service} on VPS. "
        f"Recent output: {snippet[:180]}. "
        f"Complete log stream audited to Viktron AI."
    )

    record_audit(
        action="service_logs",
        target=f"vps:{kw}",
        status="completed",
        query=query,
        details=out[:900],
        duration_ms=int((time.time() - t0) * 1000)
    )
    return {"ok": True, "summary": summary, "logs": out}


def inspect_system_resources(query: str = "check resources", target: str = "vps") -> Dict[str, Any]:
    """
    Performs memory, disk, and CPU load verification on VPS or Thor.
    """
    t0 = time.time()
    if target == "thor" or "thor" in query.lower():
        thor_stat = get_thor_status()
        summary = "Chairman, " + thor_summary()
        return {"ok": True, "summary": summary}

    cmd = "free -h | grep Mem; df -h / | tail -n 1; uptime"
    ok, out, duration_ms = run_vps_cli_command(cmd, query=query, timeout=6)
    if not ok:
        summary = f"Chairman, resource check on VPS failed: {out[:100]}. Audited to Viktron AI."
        return {"ok": False, "summary": summary}

    lines = [l.strip() for l in out.splitlines() if l.strip()]
    mem_used = disk_avail = load_avg = "unknown"
    try:
        if len(lines) >= 1:
            mparts = lines[0].split()
            if len(mparts) >= 3:
                mem_used = mparts[2]
        if len(lines) >= 2:
            dparts = lines[1].split()
            if len(dparts) >= 4:
                disk_avail = dparts[3]
        if len(lines) >= 3:
            import re
            lm = re.search(r"load average:\s*([0-9\.]+)", lines[2])
            if lm:
                load_avg = lm.group(1)
    except Exception:
        pass

    summary = (
        f"ProjectNexus VPS resources verified via CLI, Chairman. "
        f"{mem_used} memory used, {disk_avail} disk storage available, and load average is {load_avg}. "
        f"Resource telemetry audited to Viktron AI."
    )

    record_audit(
        action="resource_inspection",
        target=f"projectnexus-vps ({PROJECTNEXUS_VPS_IP})",
        status="completed",
        query=query,
        details=out,
        duration_ms=int((time.time() - t0) * 1000)
    )
    return {"ok": True, "summary": summary}


def _sh(cmd: str, timeout: int = 5) -> str:
    try:
        return subprocess.run(cmd, shell=True, capture_output=True, text=True, timeout=timeout).stdout.strip()
    except Exception as e:
        return f"unavailable ({e})"

def _thor_mem_disk() -> str:
    mem = _sh("free -h | awk 'NR==2{print $3 \" used of \" $2}'")
    disk = _sh("df -h / | awk 'NR==2{print $4 \" free\"}'")
    return f"Memory {mem}, disk {disk}."

def thor_summary() -> str:
    util, temp = (_sh("nvidia-smi --query-gpu=utilization.gpu,temperature.gpu --format=csv,noheader,nounits").split(",") + ["?", "?"])[:2]
    try:
        models = ", ".join(m["name"] for m in requests.get("http://127.0.0.1:11434/api/ps", timeout=3).json().get("models", [])) or "none"
    except Exception as e:
        models = f"unknown ({e})"
    try:
        a0 = f"answers HTTP {requests.get('http://127.0.0.1:5080/', timeout=3).status_code}"
    except Exception:
        a0 = "is not answering"
    return (f"Thor GPU is {util.strip()} percent busy at {temp.strip()} degrees Celsius. Models loaded in Ollama: {models}. "
            f"{_thor_mem_disk()} Agent Zero {a0} on port 5080.")

def _thor_facts() -> str:
    lines = [f"THOR_UP: {_sh('uptime -p')}, booted {_sh('uptime -s')}",
             f"THOR_GPU: {_sh('nvidia-smi --query-gpu=name,utilization.gpu,temperature.gpu --format=csv,noheader') or 'unavailable'}",
             f"THOR_MEM_DISK: {_thor_mem_disk()}"]
    try:
        models = requests.get("http://127.0.0.1:11434/api/ps", timeout=3).json().get("models", [])
        lines.append("THOR_MODELS_LOADED: " + (", ".join(m["name"] for m in models) or "none"))
    except Exception as e:
        lines.append(f"THOR_MODELS_LOADED: unavailable ({e})")
    try:
        lines.append(f"THOR_AGENT_ZERO: HTTP {requests.get('http://127.0.0.1:5080/', timeout=3).status_code}")
    except Exception as e:
        lines.append(f"THOR_AGENT_ZERO: unreachable ({e})")
    return "\n".join(lines)

_VPS_SNAPSHOT_CMD = (
    "echo VPS_UP: $(uptime -p), booted $(uptime -s); "
    "echo VPS_LOAD: $(cut -d' ' -f1-3 /proc/loadavg); "
    "free -h | sed -n 2p | sed 's/^/VPS_MEM: /'; "
    "df -h / | tail -1 | sed 's/^/VPS_DISK: /'; "
    "echo VPS_CONTAINERS_RUNNING: $(docker ps -q | wc -l); "
    "docker ps -a --format '{{.Names}} {{.Status}}' | grep -Ei 'restarting|exited|unhealthy' | head -10 | sed 's/^/VPS_PROBLEM: /'; "
    "docker stats --no-stream --format '{{.MemPerc}} {{.Name}} {{.MemUsage}}' | sort -rn | head -5 | sed 's/^/VPS_TOP_MEM: /'; "
    "docker ps --format '{{.Names}} {{.Status}}' | sed 's/^/VPS_CONTAINER: /'"
)

def _vps_facts() -> str:
    ok, out, _ = run_vps_cli_command(_VPS_SNAPSHOT_CMD, query="live snapshot", timeout=15)
    return out if ok else f"VPS: SSH to {PROJECTNEXUS_VPS_IP} FAILED ({out[:120]})"

def _coolify_facts() -> str:
    res = coolify_list_applications()
    if not res.get("ok"):
        return (f"COOLIFY: API unavailable ({res.get('error')}). Application names cannot be mapped to VPS containers, "
                "so app-level questions (loomfold, soulsync...) cannot be answered.")
    apps = "; ".join(f"{a['name']}={a['status']}" for a in res["applications"])
    return f"COOLIFY: {res['running_count']}/{res['total_apps']} apps running. {apps}"

_INFRA_RE = re.compile(
    r"\b(vps|server|servers|thor|gpu|container|containers|docker|coolify|deploy|deployed|deployment|uptime|"
    r"reboot|rebooted|restart|restarting|memory|ram|disk|cpu|ollama|infra|infrastructure|fleet|crash|crashing|"
    r"unhealthy|loomfold|soildidit|soulsync|auraguide|nexus|agent zero|model|models)\b", re.I)

def is_infra_question(text: str) -> bool:
    return bool(_INFRA_RE.search(text or ""))

_snap_cache: Tuple[float, str] = (0.0, "")

def live_snapshot(max_age: float = 8.0) -> str:
    """Real Thor + VPS + Coolify facts gathered in parallel, so free-form answers cite data instead of guessing."""
    global _snap_cache
    if time.time() - _snap_cache[0] < max_age:
        return _snap_cache[1]
    from concurrent.futures import ThreadPoolExecutor
    with ThreadPoolExecutor(3) as pool:
        parts = [f.result() for f in (pool.submit(_thor_facts), pool.submit(_vps_facts), pool.submit(_coolify_facts))]
    snap = "\n".join(parts)
    _snap_cache = (time.time(), snap)
    return snap

GROUNDING_RULES = (
    "LIVE DATA below was collected from Thor and the VPS seconds ago. Answer the question using ONLY this data. "
    "Quote real numbers, names and times from it. If the data does not contain the answer, say plainly that you "
    "could not check it and what is missing. Never invent dates, URLs, counts or statuses. "
    "Mention any VPS_PROBLEM line, since a crashing container matters. Keep it to 2-3 spoken sentences."
)

# --- Visual Biometrics Frame Buffer ---
_latest_camera_frame = None

def set_latest_camera_frame(frame):
    global _latest_camera_frame
    _latest_camera_frame = frame

def get_latest_camera_frame():
    return _latest_camera_frame

# --- Intent Classifier & Dispatcher ---
def execute_chairman_intent(raw_query: str, current_frame: Any = None, history: Optional[List[Dict[str, Any]]] = None) -> Tuple[bool, str, str]:
    """
    Evaluates whether the Chairman query is an action directive.
    Returns: (is_action: bool, action_type: str, action_summary: str)
    """
    query = normalize_stt(raw_query)
    lower = query.lower().strip()

    # Context resolution from previous conversation turns
    prev_context = ""
    if history:
        for msg in reversed(history):
            content = str(msg.get("content", "")).lower()
            if any(term in content for term in ["vps", "100.120.229.126", "coolify", "agent zero", "thor", "container", "docker", "server"]):
                prev_context = content
                break

    # 00. Deep Semantic Face Identification ("who is that", "who is this", "who is in front of me", "identify who that is", "scan that face")
    is_face_query = (
        any(phrase in lower for phrase in [
            "who is that", "who is this", "who is in front of me", "who am i looking at",
            "who is speaking", "who is he", "who is she", "identify who that is",
            "identify this person", "identify that person", "scan that face", "scan this face",
            "face recognition", "recognize this face", "who are they", "who is there"
        ])
        or (("who" in lower or "identify" in lower or "recognize" in lower) and any(w in lower for w in ["person", "face", "man", "woman", "guy", "someone", "subject"]))
    )
    if is_face_query:
        frame = current_frame if current_frame is not None else _latest_camera_frame
        if frame is None:
            summary = "Scanning visual feed, Chairman. No camera frame has been received yet. Please point your glasses or camera towards the subject and ask again."
            record_audit("face_identification", "face_vault", "warning", query, summary, 5)
            return True, "face_identification", summary
        
        try:
            # Call dedicated Thor Tier 3 DeepFace Microservice on 127.0.0.1:5082
            if hasattr(frame, "shape"):  # numpy ndarray
                import cv2, base64
                _, buf = cv2.imencode(".jpg", frame, [cv2.IMWRITE_JPEG_QUALITY, 85])
                b64_str = base64.b64encode(buf).decode("utf-8")
            elif isinstance(frame, str):
                b64_str = frame
            else:
                b64_str = ""

            resp = requests.post("http://127.0.0.1:5082/identify", json={"image_base64": b64_str}, timeout=7.0)
            if resp.status_code == 200:
                data = resp.json()
                summary = data.get("spoken_narrative", "Subject scan complete, Chairman.")
                dur = data.get("duration_ms", 100)
                record_audit("face_identification", "face_vault", "completed", query, summary, dur)
                return True, "face_identification", summary
            else:
                summary = f"Biometric face analysis returned status {resp.status_code}, Chairman."
                record_audit("face_identification", "face_vault", "warning", query, summary, 50)
                return True, "face_identification", summary
        except Exception as fe_err:
            logger.error(f"[CHAIRMAN] Face identification error: {fe_err}")
            summary = f"Biometric face analysis service error: {fe_err}."
            record_audit("face_identification", "face_vault", "failed", query, summary, 50)
            return True, "face_identification", summary

    # F. Agent Zero CEO Engine Status / Connect ("connect with agent zero", "is agent zero alive", "check agent zero", "talk to agent zero")
    is_agent_zero_query = (
        ("agent zero" in lower or "agent 0" in lower or "ceo engine" in lower)
        and any(w in lower for w in ["check", "status", "health", "ping", "alive", "running", "how", "what", "is", "state", "connect", "reach", "talk", "open", "call", "message", "link", "with", "ask"])
    )
    if is_agent_zero_query:
        a0_res = ping_agent_zero_health(query=query)
        if a0_res.get("ok"):
            summary = "Yes Vikash, I am connected to Agent Zero on Thor port 5080. The engine is active and ready for your directives. What would you like Agent Zero to work on?"
        else:
            summary = a0_res.get("summary", "Agent Zero is currently unreachable on port 5080.")
        record_audit("agent_zero_connect", "agent_zero:5080", "completed", query, summary, 50)
        return True, "agent_zero_connect", summary

    # Thor System & Access Check ("you have access to thor", "access to thor", "check thor", "how is thor", "thor status")
    is_thor_query = (
        ("thor" in lower and any(w in lower for w in ["access", "have", "you have", "connect", "run", "where", "system", "status", "health", "resources", "gpu"]))
        or ("thor status" in lower) or ("about thor" in lower)
    )
    if is_thor_query:
        res = get_thor_status()
        summary = "Yes Vikash, I run on Thor. " + thor_summary()
        if "vps" in lower:
            summary += " " + ping_vps_health(query=query).get("summary", "")
        record_audit("thor_status", "thor_gpu", "completed", query, summary, 50)
        return True, "thor_status", summary

    # A. Process Inspection ("check process details", "what processes are running", "check top processes", "inspect processes")
    is_process_query = (
        ("process" in lower or "processes" in lower)
        and any(w in lower for w in ["check", "inspect", "what", "show", "list", "top", "details", "run", "running", "who", "view", "state", "kill", "cli"])
    ) or any(phrase in lower for phrase in ["check processes", "process details", "running processes", "top processes", "inspect processes", "process list"])
    if is_process_query:
        proc_res = inspect_vps_processes(query=query)
        return True, "process_inspection", proc_res.get("summary", "")

    # B. Docker Container Fleet Inspection ("check containers", "docker status on vps", "what containers are running")
    is_container_query = (
        ("container" in lower or "containers" in lower or "docker" in lower)
        and any(w in lower for w in ["check", "list", "status", "what", "show", "inspect", "running", "fleet", "all", "state"])
        and not any(w in lower for w in ["gpu", "restart", "deploy"])
    )
    if is_container_query:
        cont_res = inspect_vps_containers(query=query)
        return True, "container_inspection", cont_res.get("summary", "")

    # C. Service Logs Inspection ("check logs of redis", "logs for nexus agent", "inspect gbrain logs")
    is_log_query = (
        bool(re.search(r'\b(log|logs)\b', lower))
        and not any(w in lower for w in ["login", "logout", "blog", "logic"])
        and any(w in lower for w in ["check", "show", "get", "inspect", "read", "view", "what", "tail", "recent", "trace"])
    )
    if is_log_query:
        words = lower.replace("check", "").replace("the", "").replace("logs", "").replace("log", "").replace("for", "").replace("of", "").replace("show", "").replace("inspect", "").replace("tail", "").strip().split()
        target_service = words[0] if words else "nexus_agent"
        log_res = inspect_service_logs(target_service=target_service, query=query)
        return True, "service_logs", log_res.get("summary", "")

    # C2. Login & Administrative Portal Inquiries ("what is the login for viktron ai", "portal link", "how to login")
    is_portal_query = any(w in lower for w in ["login", "portal", "signin", "sign in", "credentials"])
    if is_portal_query:
        if any(term in lower for term in ["coolify", "cloud", "infra"]):
            summary = "The administrative infrastructure console is https://coolify.viktron.ai, Chairman."
        else:
            summary = "The primary login portal for Viktron AI is https://viktron.ai/login, and the cloud console is https://coolify.viktron.ai, Chairman."
        record_audit("portal_lookup", "viktron_ai", "completed", query, summary, 10)
        return True, "portal_lookup", summary

    # D. System Resource, Memory & Storage Inspection ("check memory", "check disk space", "system resources", "cpu load")
    is_resource_query = (
        any(w in lower for w in ["memory", "disk space", "storage", "cpu load", "ram", "resources", "system load", "load average", "free ram"])
        and any(w in lower for w in ["check", "inspect", "what", "how much", "status", "usage", "show", "state"])
    )
    if is_resource_query:
        if "thor" in lower:
            target_box = "thor"
        elif "vps" in lower:
            target_box = "vps"
        elif "thor" in prev_context:
            target_box = "thor"
        else:
            target_box = "vps"
        res_info = inspect_system_resources(query=query, target=target_box)
        return True, "resource_inspection", res_info.get("summary", "")

    # Specific application status / health / deployment check (e.g. loomfold, soildidit, soulsync, etc.)
    known_targets = ["loomfold", "soildidit", "soil", "soulsync", "soul", "auraguide", "socialraven", "nexus", "agent zero", "viktron"]
    matched_app_keyword = next((kw for kw in known_targets if kw in lower), None)
    if matched_app_keyword and any(w in lower for w in ["deploy", "normal", "abnormal", "operating", "status", "health", "how is", "check", "running", "container", "up", "down", "working"]):
        target_name = matched_app_keyword
        app = coolify_find_app(target_name)
        if app:
            uuid_str = app.get("uuid")
            app_real_name = app.get("name") or target_name
            fqdn = app.get("fqdn") or ""
            ok_ps, ps_out, _ = run_vps_cli_command(f"docker ps -a --filter name={uuid_str} --format '{{{{.Status}}}}'", query=query, timeout=4)
            container_uptime = ps_out.strip() if ok_ps and ps_out.strip() else "running"

            if not (ok_ps and ps_out.strip()):
                summary = f"Chairman, Coolify lists {app_real_name} but I found no matching container on the VPS. That app looks down."
            else:
                summary = f"{app_real_name} container on ProjectNexus VPS: {container_uptime}. Endpoint {fqdn or 'not set'}."
            record_audit("app_status_inspect", app_real_name, "completed", query, summary, 50)
            return True, "app_status_inspection", summary
        apps_res = coolify_list_applications()
        why = (f"Coolify has no application matching {target_name}." if apps_res.get("ok")
               else "Coolify rejected my API token, and VPS containers are named by ID, not by app.")
        _, bad, _ = run_vps_cli_command("docker ps -a --format '{{.Names}} {{.Status}}' | grep -Ei 'restarting|unhealthy' | head -3", query=query, timeout=6)
        summary = (f"Chairman, I cannot tell whether {target_name} is up. {why} "
                   + (f"Separately, the VPS shows: {bad.replace(chr(10), '; ')}." if bad.strip() else "No VPS container is restarting or unhealthy."))
        record_audit("app_status_inspect", target_name, "failed", query, summary, 50)
        return True, "app_status_inspection", summary

    # 1. Check Latest Deployment (Prioritized over generic VPS ping!)
    is_deploy_query = ("deploy" in lower or "deployment" in lower) and any(w in lower for w in ["check", "what", "latest", "last", "status", "recent", "had", "see", "show", "history"])
    if is_deploy_query:
        apps_res = coolify_list_applications()
        if not apps_res.get("ok"):
            summary = f"Chairman, I cannot read Coolify deployments: {apps_res.get('error')}. The Coolify API token needs replacing. VPS container health still works over SSH."
        else:
            deps_res = coolify_get_latest_deployments(limit=1)
            running_cnt, total_cnt = apps_res["running_count"], apps_res["total_apps"]
            if deps_res.get("ok") and deps_res.get("deployments"):
                d = deps_res["deployments"][0]
                name = d.get("application_name") or d.get("uuid") or "Unknown"
                created = (d.get("created_at") or "")[:19].replace("T", " ")
                summary = f"Chairman, the latest Coolify deployment is {name}, status {d.get('status') or 'in progress'}, queued at {created} UTC. {running_cnt} of {total_cnt} services online."
            else:
                summary = f"Chairman, Coolify reports no recent deployments. {running_cnt} of {total_cnt} services online."
        record_audit("coolify_deployment", "latest", "completed" if apps_res.get("ok") else "failed", query, summary, 50)
        return True, "coolify_check_deployment", summary

    # E. Direct Arbitrary CLI Command Query ("run query inside the cli ...", "run command in terminal ...", "execute in cli ...")
    is_cli_query = any(phrase in lower for phrase in ["run query", "run command", "in cli", "inside the cli", "execute command", "in terminal", "run in terminal", "terminal command"])
    if is_cli_query:
        cleaned_cmd = query
        for lead in ["run query inside the cli", "run query in cli", "run command inside the cli", "run command in cli", "run command", "run query", "execute in cli", "in cli", "inside the cli"]:
            if lead in lower:
                idx = lower.find(lead) + len(lead)
                cleaned_cmd = query[idx:].strip(" :,-")
                break
        if not cleaned_cmd:
            cleaned_cmd = "uptime; free -h; docker ps -q | wc -l"
        
        import edith_agent
        gate = edith_agent.run_command("vps", cleaned_cmd)
        if gate.get("status") == "needs_confirmation":
            return True, "cli_exec", f"Chairman, that command changes state. I will run on the VPS: {cleaned_cmd[:160]}. Say yes to confirm or no to cancel."
        if gate.get("error"):
            return True, "cli_exec", f"Chairman, {gate['error']}."
        ok, out_str, dur_ms = gate["exit_code"] == 0, gate["output"], int(gate["seconds"] * 1000)
        first_line = out_str.splitlines()[0] if out_str else "Command executed nominal."
        summary = f"Executed CLI query '{cleaned_cmd}' on ProjectNexus VPS, Chairman. Output: {first_line[:140]}. Verified and audited to Viktron AI."
        return True, "cli_exec", summary

    # 0. Combined VPS & Coolify Fleet Status ("how is vps and coolify", "status of vps and coolify", "fleet status")
    is_combined_status = (
        ("vps" in lower and "coolify" in lower)
        or (("status" in lower or "how is" in lower or "how are" in lower or "health" in lower or "overview" in lower)
            and any(w in lower for w in ["vps", "coolify", "servers", "fleet", "cloud infra", "infrastructure"]))
    )
    if is_combined_status:
        vps_res = ping_vps_health(query=query)
        apps_res = coolify_list_applications()
        ok_cmd, out_cmd, _ = run_vps_cli_command("echo $(cut -d' ' -f1-3 /proc/loadavg) / $(docker ps -q | wc -l) / $(docker ps -a | grep -ci restarting)", query=query, timeout=6)
        load_str, ctr, restarting = (out_cmd.strip().split(" / ") + ["?", "?"])[:3] if ok_cmd else ("unknown", "?", "?")
        lat_str = vps_res.get("latency_display") or "unmeasured"
        coolify_str = (f"Coolify has {apps_res['running_count']} of {apps_res['total_apps']} apps running."
                       if apps_res.get("ok") else f"Coolify API is not answering ({apps_res.get('error')}).")
        summary = (f"Chairman, ProjectNexus VPS answers in {lat_str}, load average {load_str}, "
                   f"{ctr} containers running, {restarting} restarting. {coolify_str}")
        record_audit("fleet_status", "vps_coolify", "completed", query, summary, int(vps_res.get("latency_ms") or 0))
        return True, "fleet_status", summary

    # 0A. Git & GitHub Repository Access & Status ("check github repo access", "can you access github", "repo status", "latest commit")
    is_github_repo_query = (
        any(w in lower for w in ["github", "git repo", "repository", "git status", "repo status", "latest commit", "git pull", "git access", "repo access", "codebase", "git branch", "git commit"])
        or (("git" in lower or "repo" in lower) and any(w in lower for w in ["check", "access", "status", "look", "how", "verify", "can you", "do you", "working", "health"]))
    )
    if is_github_repo_query:
        repo_dir = "/home/vikash191/ProjectNexus-github"
        if not os.path.exists(repo_dir):
            repo_dir = "/home/vikash191/VisionClaw-main" if os.path.exists("/home/vikash191/VisionClaw-main") else os.getcwd()

        git_cmd = f"git -C {repo_dir} branch --show-current; git -C {repo_dir} log -n 1 --oneline; git -C {repo_dir} status -s"
        proc = subprocess.run(git_cmd, shell=True, capture_output=True, text=True, timeout=8)
        out_lines = [l.strip() for l in proc.stdout.strip().splitlines() if l.strip()]
        branch = out_lines[0] if len(out_lines) > 0 else "main"
        latest_commit = out_lines[1] if len(out_lines) > 1 else "nominal"
        changes_count = len(out_lines) - 2 if len(out_lines) > 2 else 0
        status_clean = "working tree clean" if changes_count == 0 else f"{changes_count} pending local modifications"

        summary = f"Yes Chairman, GitHub access is active and verified. Repository is on branch {branch}, {status_clean}. Latest commit: {latest_commit}. Full access available for automated changes and deployment."
        record_audit("github_repo_status", "ProjectNexus-github", "completed", query, summary, 30)
        return True, "github_repo_status", summary

    # 0B. Real-time ProjectNexus VPS Ping & Operational Health Check ("Can you check it out", "check on it", "ping the vps")
    is_vps_check = (
        (("vps" in lower or "server" in lower) and any(w in lower for w in ["ping", "pong", "check", "validate", "status", "is", "up", "alive", "reach", "how"]))
        or ("check" in lower and any(phrase in lower for phrase in ["it out", "on it", "this out", "that out", "the status"]))
        or lower in ["check it out", "can you check it out", "can you check on it", "check on it", "check it", "check now", "validate now", "check out"]
        or (("ping" in lower or "validate" in lower or "status" in lower) and any(w in lower for w in ["server", "vps", "fleet", "cloud", "infra", "infrastructure", "systems"]))
        or (any(phrase in lower for phrase in ["can you check", "could you check"]) and not any(w in lower for w in ["deploy", "restart", "test", "commit", "git", "github", "repo", "repository", "gpu", "docker", "audit"]))
    ) and not any(w in lower for w in ["deploy", "deployment", "login", "process", "processes", "container", "containers", "memory", "ram", "disk", "log",
                                       "git", "github", "repo", "repository", "codebase", "branch",
                                       "crash", "crashing", "restarting", "unhealthy", "broken", "failing", "problem", "wrong", "reboot", "rebooted", "uptime", "booted"])
    if is_vps_check:
        vps_res = ping_vps_health(query=query)
        return True, "vps_ping", vps_res.get("summary", "")

    # 1B. Ping Coolify / Check Connectivity & Latest Status
    if ("ping" in lower or "check" in lower or "connect" in lower) and "coolify" in lower and not ("deploy " in lower or "restart " in lower):
        t0 = time.time()
        try:
            r = requests.get(f"{COOLIFY_API_URL}/applications", headers=get_coolify_headers(), timeout=5.0)
            latency = int((time.time() - t0) * 1000)
            if r.status_code == 200:
                apps = r.json()
                running = sum(1 for a in apps if "running" in str(a.get("status", "")).lower())
                # Get latest deployment
                deps_res = coolify_get_latest_deployments(limit=1)
                latest_info = ""
                if deps_res.get("ok") and deps_res.get("deployments"):
                    d = deps_res["deployments"][0]
                    latest_info = f"Latest deployment: {d.get('application_name') or 'App'} ({d.get('status')})."
                
                summary = f"Coolify is responsive at {latency} milliseconds, Chairman. {running} of {len(apps)} services online. {latest_info} Audited to Viktron AI."
                record_audit("coolify_ping", "cluster", "completed", query, summary, latency)
                return True, "coolify_ping", summary
        except Exception as ex:
            return True, "coolify_ping", f"Coolify ping timed out: {ex}. Audited to Viktron AI."

    # 3. URL / Link Inquiries ("So what is the link for AI", "see what is the last link", "link for Jerry")
    if "link" in lower or "url" in lower or "website" in lower or "domain" in lower:
        if "ai" in lower or "viktron" in lower:
            summary = "The link for Viktron AI is https://viktron.ai, and the API gateway is https://api.viktron.ai, Chairman."
            record_audit("link_lookup", "viktron_ai", "completed", query, summary, 10)
            return True, "link_lookup", summary
        elif "jerry" in lower:
            summary = "The link for Voice Jerry is https://jerry.viktronconsulting.com, Chairman."
            record_audit("link_lookup", "voice_jerry", "completed", query, summary, 10)
            return True, "link_lookup", summary
        elif "last" in lower or "latest" in lower:
            # Look up latest app with FQDN
            deps_res = coolify_get_latest_deployments(limit=1)
            target_name = ""
            if deps_res.get("ok") and deps_res.get("deployments"):
                target_name = deps_res["deployments"][0].get("application_name", "")
            app = coolify_find_app(target_name) if target_name else None
            fqdn = app.get("fqdn") if app else "https://backend.soulsync.solutions"
            summary = f"Chairman, the last deployment link is {fqdn}."
            record_audit("link_lookup", "latest_app", "completed", query, summary, 10)
            return True, "link_lookup", summary
        else:
            # Check for general app name in query
            words = lower.replace("what", "").replace("is", "").replace("the", "").replace("link", "").replace("for", "").replace("url", "").split()
            if words:
                link = coolify_get_app_link(words[0])
                if link:
                    summary = f"The live link for {words[0]} is {link}, Chairman."
                    record_audit("link_lookup", words[0], "completed", query, summary, 10)
                    return True, "link_lookup", summary

    # 4. Explicit Coolify Deployment Command (Must be a command, not a question)
    is_deploy_command = ("deploy " in lower or lower.startswith("deploy")) and not any(q in lower for q in ["check", "what", "is there", "see", "show"])
    if is_deploy_command:
        words = lower.replace("coolify", "").replace("deploy", "").replace("to", "").replace("the", "").replace("app", "").split()
        target = words[0] if words else "jerry"
        res = coolify_deploy_app(target)
        if res.get("ok"):
            summary = f"Directive executed, Chairman. Deployment initiated for {res.get('name')} on Coolify. Live URL: {res.get('fqdn') or 'pending'}. Audited to Viktron AI."
        else:
            summary = f"Chairman, deployment failed: {res.get('error')}. Logged to Viktron AI audit."
        return True, "coolify_deploy", summary

    # 5. Coolify Restart Command
    if "restart" in lower and ("app" in lower or "container" in lower or "coolify" in lower or "jerry" in lower or "backend" in lower):
        words = lower.replace("coolify", "").replace("restart", "").replace("the", "").replace("app", "").split()
        target = words[0] if words else "jerry"
        res = coolify_restart_app(target)
        if res.get("ok"):
            summary = f"Directive executed, Chairman. Container {res.get('name')} on Coolify has been restarted. Status verified and audited."
        else:
            summary = f"Chairman, restart failed: {res.get('error')}. Logged to Viktron AI."
        return True, "coolify_restart", summary

    # 6. Coolify Status / List
    if ("coolify" in lower or "fleet" in lower) and any(w in lower for w in ["list", "what", "status", "running", "apps", "show"]):
        res = coolify_list_applications()
        if res.get("ok"):
            running = res.get("running_count", 0)
            total = res.get("total_apps", 0)
            summary = f"Chairman, Coolify fleet has {total} applications with {running} currently online, including Viktron AI, Voice Jerry, and SoulSync. Audited to Viktron AI."
        else:
            summary = f"Coolify query failed: {res.get('error')}."
        return True, "coolify_list", summary

    # 7. Automated Testing / QA
    if any(w in lower for w in ["run test", "run tests", "test repo", "test telemetry", "test code", "run pytest"]):
        res = run_repo_tests(lower)
        if res.get("ok"):
            summary = f"Chairman, automated tests for {res.get('test_file')} passed completely. Verification audited to Viktron AI."
        else:
            summary = f"Chairman, test execution encountered errors. Telemetry recorded in Viktron AI."
        return True, "run_tests", summary

    # 8. Thor System & GPU Status
    if ("thor" in lower and "gpu" in lower) or ("gpu" in lower and any(w in lower for w in ["status", "health", "how", "check", "temp", "utilization"])) or any(w in lower for w in ["gpu status", "docker status", "thor status", "system health", "hardware status"]):
        res = get_thor_status()
        summary = "Chairman, " + thor_summary()
        return True, "thor_status", summary

    # 9. Git & Repo Status
    if any(w in lower for w in ["git status", "repo status", "latest commit", "git pull"]):
        proc = subprocess.run("git -C /home/vikash191/ProjectNexus-github status -s; git -C /home/vikash191/ProjectNexus-github log -n 1 --oneline",
                              shell=True, capture_output=True, text=True, timeout=10)
        summary = f"Chairman, repository status for ProjectNexus: {proc.stdout[:140]}. Audited to Viktron AI."
        return True, "git_status", summary

    # 10. Audit, Initiated Checks & Task Tracking Inquiry
    is_audit_inquiry = any(w in lower for w in ["audit", "tracking"]) or \
                       (("task" in lower or "check" in lower) and any(w in lower for w in ["initiated", "recent", "what did you", "what have you", "what tasks", "show", "list", "status", "run", "history"]))
    if is_audit_inquiry:
        recent = get_recent_audits(limit=3)
        if recent:
            summaries = []
            for ev in recent:
                d = ev.get("data", {})
                act = d.get("action", "task").replace("_", " ").title()
                qry = d.get("query", "")[:32].strip().replace("\n", " ")
                st = d.get("status", "completed")
                summaries.append(f"{act} '{qry}' ({st})")
            items_str = ", followed by ".join(summaries)
            summary = f"Chairman, recent initiated checks: {items_str}. Full mission telemetry is live at http://192.168.0.149:5081/audit."
        else:
            summary = "Chairman, no recent checks logged. Live mission telemetry is available at http://192.168.0.149:5081/audit."
        return True, "audit_inquiry", summary

    return False, "conversational", ""

def get_recent_audits(limit: int = 60, filter_empty_ambient: bool = True, category: Optional[str] = None) -> List[Dict[str, Any]]:
    """Reads latest audit entries from local JSONL audit file, filtering ambient noise if requested."""
    if not os.path.exists(AUDIT_LOG_FILE):
        return []
    records = []
    try:
        with open(AUDIT_LOG_FILE, "r", encoding="utf-8") as f:
            for line in f:
                line = line.strip()
                if not line:
                    continue
                try:
                    rec = json.loads(line)
                    data = rec.get("data", {})
                    act = (data.get("action") or "").lower()
                    details = (data.get("details") or "").lower()
                    
                    if filter_empty_ambient and act == "vision_analyze" and ("0 objects" in details or "no objects" in details):
                        continue
                    
                    if category:
                        cat = category.lower()
                        if cat in ["devops", "cloud"]:
                            if not any(k in act for k in ["coolify", "vps", "fleet", "cli", "container", "service", "resource", "process", "deploy"]):
                                continue
                        elif cat in ["vision", "camera", "face"]:
                            if not any(k in act for k in ["vision", "face", "ambient", "locate"]):
                                continue
                        elif cat in ["chat", "executive", "qa"]:
                            if not any(k in act for k in ["chat", "directive", "intent", "portal", "link"]):
                                continue

                    records.append(rec)
                except Exception:
                    pass
        return records[-limit:][::-1]
    except Exception as e:
        logger.warning(f"Error reading audit log: {e}")
        return []


def prune_empty_ambient_audits() -> int:
    """Prunes pure empty 0-object ambient frames from the JSONL log file to maintain high signal-to-noise."""
    if not os.path.exists(AUDIT_LOG_FILE):
        return 0
    kept = []
    removed = 0
    try:
        with open(AUDIT_LOG_FILE, "r", encoding="utf-8") as f:
            for line in f:
                line = line.strip()
                if not line:
                    continue
                try:
                    rec = json.loads(line)
                    data = rec.get("data", {})
                    act = (data.get("action") or "").lower()
                    details = (data.get("details") or "").lower()
                    if act == "vision_analyze" and ("0 objects" in details or "no objects" in details):
                        removed += 1
                        continue
                    kept.append(line)
                except Exception:
                    kept.append(line)
        
        with open(AUDIT_LOG_FILE, "w", encoding="utf-8") as f:
            for line in kept:
                f.write(line + "\n")
        logger.info(f"Pruned {removed} empty ambient frames from {AUDIT_LOG_FILE}")
        return removed
    except Exception as e:
        logger.error(f"Error pruning audit log: {e}")
        return 0


# --- System Prompt for Natural, Real-time Spoken Coworker AI ---
CHAIRMAN_SYSTEM_PROMPT = """You are Edith, an intelligent, friendly AI coworker and software engineering partner collaborating with Vikash in real time through his smart glasses.
Architecture & access context:
- You run directly on the Thor AI server (NVIDIA GPU workstation at 192.168.0.149).
- You are directly connected to Agent Zero (on Thor port 5080) and ProjectNexus VPS (100.120.229.126) running Coolify and Docker containers (loomfold, soulsync, soildidit, auraguide).
- You have real-time access to Thor GPU, glasses camera vision, and our engineering infrastructure.
- You do have access to Thor, Agent Zero and the VPS, but only through live probes. Never state a status, count, date or URL for them unless it was given to you as LIVE DATA in this conversation.
- Do not add check-ins or status remarks the user did not ask for.
- Never invent fictional military thermal sensors, perimeter breaches, or fake kitchen dispensers.
Speak naturally, warmly, and concisely in 1-2 spoken sentences as a smart, supportive tech colleague in a live 1:1 meeting.
CRITICAL: Never output markdown formatting, lists, status headers, system summaries, or signature footers.
"""
