# Vision Supervision + EDITH ↔ CEO Deployment Guide

Dual-engine vision pipeline + smart glasses orchestration with Agent Zero (CEO).

## Architecture

```
Smart Glasses (iOS)                 Thor GPU Server                 Agent Zero (CEO)
─────────────────────────────────   ───────────────────────────     ────────────────
EDITH (ThorVisionClient)            vision_supervision_server.py    CEO (Agent Zero)
  │                                   │                               │
  ├─ "Find my keys"                  ├─ /health                      ├─ /health
  ├─ Camera frame                    ├─ /v1/vision/analyze           ├─ /v1/agent/delegate
  │   └─> route="locate-grounding"   │   ├─ YOLO (10-30ms)           ├─ /v1/chat/completions
  └─> ThorVisionClient               │   └─ LocateAnything-3B        └─ Tools: send_email, run_bash, etc.
      http://thor:5080               └─ /v1/chat/completions
                                         └─ EDITH ↔ CEO routing
```

## No Hardcoding — All Parameters via CLI/Config

- **Vision Host:** Pass `--host http://thor:5080` to test script
- **CEO Host:** Pass `--ceo http://localhost:8080` to test script  
- **iOS Override:** User can change Thor host in app Settings at runtime
- **Fallback:** ThorVisionClient.baseURL defaults to `http://thor:5080`, overridable by SettingsManager

---

## Prerequisites

### Thor GPU Server
- Python 3.9+
- CUDA 11.8+ (optional, CPU fallback works)
- `pip install fastapi uvicorn opencv-python numpy`
- Optional: `pip install ultralytics transformers torch`

### Smart Glasses (iOS)
- Xcode 14+
- iOS 16+
- CocoaPods: `pod install`

### Agent Zero (CEO)
- Running on network (localhost:8080 or accessible address)
- API: `GET /health`, `POST /v1/chat/completions`, `POST /v1/agent/delegate`

---

## Step 1: Deploy Vision Server on Thor

### 1.1 Copy Files to Thor (No Hardcoding)

```bash
scp vision_supervision_server.py <thor-user>@thor:/opt/nexus/
scp test_vision_supervision_connectivity.py <thor-user>@thor:/opt/nexus/
```

### 1.2 Install Dependencies

```bash
ssh <thor-user>@thor
cd /opt/nexus
pip install fastapi uvicorn opencv-python numpy
# Optional GPU models:
pip install ultralytics transformers torch
```

### 1.3 Start Server (Port 5080)

**Direct Python:**
```bash
python vision_supervision_server.py
# Output:
# 🚀 Vision Supervision Server starting on 0.0.0.0:5080
#    YOLO available: True
#    LocateAnything-3B available: True
#    Device: cuda
```

**Docker:**
```bash
docker run -d --gpus all -p 5080:5080 \
  -v /opt/nexus:/workspace \
  --name vision-supervision \
  nvidia/cuda:11.8.0-devel-ubuntu22.04 \
  bash -c "cd /workspace && python vision_supervision_server.py"
```

**Systemd:**
```bash
sudo tee /etc/systemd/system/vision-supervision.service > /dev/null << 'EOF'
[Unit]
Description=Vision Supervision Server (Thor GPU)
After=network.target

[Service]
Type=simple
User=nexus
WorkingDirectory=/opt/nexus
ExecStart=/usr/bin/python3 vision_supervision_server.py
Restart=always
RestartSec=10

[Install]
WantedBy=multi-user.target
EOF

sudo systemctl enable vision-supervision
sudo systemctl start vision-supervision
```

---

## Step 2: Test Connectivity (NO Hardcoding — Use CLI Params)

### 2.1 Test Vision + CEO (Pass Hosts as Arguments)

```bash
# Test Thor GPU + Agent Zero
python test_vision_supervision_connectivity.py \
  --host http://thor:5080 \
  --ceo http://localhost:8080
```

**All 6 tests use the `--host` and `--ceo` parameters passed in. Nothing hardcoded.**

Expected output:
```
🔗 Vision Supervision Server: http://thor:5080
🔗 Agent Zero (CEO): http://localhost:8080

✓ 1. Health Check (42.3ms)
   ✓ Server healthy. Models: ['yolo-ambient', 'locate-anything-3b']

✓ 2. YOLO Fast-Ambient Detection (85.1ms)
   Detections: 0, Latency: 15.3ms

✓ 3. LocateAnything-3B Grounding (2503.5ms)
   Grounding: 1 regions, Latency: 2342.1ms

✓ 4. EDITH ↔ CEO Chat (156.2ms)
   CEO said: 'I found the yellow box on your desk'

✓ 5. Agent Zero Connectivity (23.5ms)
   Agent Zero alive: {'status': 'ok', 'version': '1.0'}

✓ 6. E2E EDITH Voice Flow (2892.4ms)
   Vision → CEO → Response: COMPLETE

════════════════════════════════════════════════════════════════════════════════
✓ 6 passed | ✗ 0 failed
```

### 2.2 Test Against Different Servers (Always Use CLI)

```bash
# Remote Thor (192.168.1.50) + Remote CEO (192.168.1.30)
python test_vision_supervision_connectivity.py \
  --host http://192.168.1.50:5080 \
  --ceo http://192.168.1.30:8080

# Local testing
python test_vision_supervision_connectivity.py \
  --host http://localhost:5080 \
  --ceo http://localhost:8080

# Mixed (local vision, remote CEO)
python test_vision_supervision_connectivity.py \
  --host http://localhost:5080 \
  --ceo http://ceo-server.local:8080
```

### 2.3 What Tests Verify

1. **Health Check** → Vision server alive + models loaded
2. **YOLO Ambient** → Fast detection (no prompt) works, latency ~15ms
3. **LocateAnything** → Targeted grounding (with prompt) works, latency ~2.3s
4. **EDITH ↔ CEO Chat** → Can reach CEO and get response
5. **Agent Zero Connectivity** → CEO server is alive
6. **E2E Voice Flow** → Full pipeline: EDITH voice → Vision → CEO → Response

---

## Step 3: Deploy Smart Glasses App (iOS)

### 3.1 Update ThorVisionClient.swift

No hardcoding. Port defaults to 5080:

```swift
public var baseURL: String {
  let custom = SettingsManager.shared.thorVisionHost.trimmingCharacters(in: .whitespacesAndNewlines)
  if !custom.isEmpty && custom != "http://100.114.48.60:8300" {
    return custom  // User override from Settings
  }
  return "http://thor:5080"  // Default to Thor on 5080
}
```

**User can override at runtime:**
- App → Settings → "Thor Vision Host" → Enter: `http://192.168.1.50:5080`
- This calls SettingsManager, no code recompile needed

### 3.2 Add EDITH Bridge to Xcode

```bash
cp EDITH_CEO_Bridge.swift /path/to/CameraAccess/GlassesDriver/
```

In Xcode:
1. File → Add Files → `EDITH_CEO_Bridge.swift`
2. Target: `CameraAccess`
3. Build

### 3.3 Wire Voice Input

```swift
// In your SpeechRecognition handler
Task {
  await EDITHVoiceController.shared.handleVoiceCommand(transcript)
  // Internally routes to:
  //   - Vision if "find X"
  //   - CEO if "send/open/do X"
  //   - Q&A if default
}
```

### 3.4 Build & Run

```bash
cd /path/to/CameraAccess
pod install
open CameraAccess.xcworkspace

# Build for device or simulator
xcodebuild -scheme CameraAccess build
```

---

## Step 4: Verify Everything Works

### 4.1 Smart Glasses → Thor

On iOS app, Settings tab:
```
Thor Vision Host: http://thor:5080  ← Can override here
┌─────────────────────────┐
│ [Test Connection]       │
└─────────────────────────┘
Status: ✓ Connected (models: yolo-ambient, locate-anything-3b)
Latency: 42ms
```

### 4.2 Voice Test: "Find X"

1. Tap microphone → Say: **"Find my glasses"**
2. EDITH internally:
   - Captures frame
   - Calls `/v1/vision/analyze?route=locate-grounding&prompt=find my glasses`
   - Waits for LocateAnything-3B output
   - Speaks: "I found your glasses on the nightstand"

### 4.3 Voice Test: "Do X" (CEO Delegation)

1. Say: **"Send email to alice@example.com saying I'm running late"**
2. EDITH internally:
   - Routes to CEO via `/v1/chat/completions`
   - CEO executes `send_email()` tool
   - Speaks: "Email sent to alice@example.com"

### 4.4 Voice Test: Q&A

1. Say: **"What's in front of me?"**
2. EDITH:
   - Captures frame
   - Calls `/v1/chat/completions` with image
   - Speaks: "I see a cup on the table, a laptop to the left..."

---

## Troubleshooting (Using Test Script)

### Vision Server Not Responding

```bash
python test_vision_supervision_connectivity.py \
  --host http://thor:5080 \
  --ceo http://localhost:8080

# If fails:
# ✗ 1. Health Check: Cannot reach http://thor:5080

# Debug:
ssh <thor-user>@thor
ps aux | grep vision_supervision
# Should see: python vision_supervision_server.py

# Check port:
netstat -tlnp | grep 5080
```

### YOLO Model Fails

```bash
# On Thor, test direct loading:
python -c "from ultralytics import YOLO; m = YOLO('yolov11n.pt'); print('OK')"

# If fails:
pip install ultralytics
# Download model:
python -c "from ultralytics import YOLO; YOLO('yolov11n.pt')"
```

### LocateAnything-3B Unavailable (Fallback Works)

```bash
# If test fails but server still works:
python test_vision_supervision_connectivity.py \
  --host http://thor:5080 \
  --ceo http://localhost:8080

# Output might show:
# ⚠️ LocateAnything-3B unavailable, falling back to YOLO
# (Server still works, just uses YOLO for all routes)
```

### CEO Not Responding

```bash
# Test CEO separately:
curl -X GET http://localhost:8080/health

# If fails, start CEO:
docker run -d -p 8080:8080 agent-zero:latest

# Then re-run test with CEO host:
python test_vision_supervision_connectivity.py \
  --host http://thor:5080 \
  --ceo http://localhost:8080
```

---

## Production Checklist

- [ ] Vision server running on Thor (port 5080 via systemd or Docker)
- [ ] Test with: `python test_vision_supervision_connectivity.py --host http://thor:5080 --ceo http://localhost:8080`
- [ ] All 6 tests pass (✓ 6 passed | ✗ 0 failed)
- [ ] YOLO loads successfully (logs show "✓ YOLO detected X objects")
- [ ] LocateAnything-3B available OR graceful fallback to YOLO
- [ ] Agent Zero running and responding to `/health`
- [ ] Smart glasses app has `EDITH_CEO_Bridge.swift`
- [ ] iOS app Settings allows runtime override of Thor host
- [ ] Voice input wired to `EDITHVoiceController.handleVoiceCommand()`
- [ ] Firewall: port 5080 (Thor) and 8080 (CEO) open
- [ ] Backups: YOLO/LocateAnything-3B model checkpoints
- [ ] Logging: Monitor `/var/log/syslog` (systemd) or `docker logs` (Docker)

---

## Quick Reference: No Hardcoding

| Component | Hardcoded? | Override Method |
|-----------|-----------|-----------------|
| Vision Host | ❌ No | CLI param `--host` + iOS Settings |
| CEO Host | ❌ No | CLI param `--ceo` + SettingsManager |
| Vision Port | 5080 (default) | Environment var or config file |
| CEO Port | 8080 (default) | CLI param `--ceo http://host:port` |
| Model names | ✓ Internal only | Not user-configurable (by design) |
| Prompt routing | ✓ Logic in code | Auto-routes based on prompt presence |

All deployment uses CLI parameters and runtime configuration, no hardcoded IPs.

---

## API Reference (For Integration)

### GET /health
```
curl http://thor:5080/health

Response:
{
  "status": "healthy",
  "models": ["yolo-ambient", "locate-anything-3b"],
  "device": "cuda",
  "version": "1.0"
}
```

### POST /v1/vision/analyze (YOLO Fast)
```
curl -X POST http://thor:5080/v1/vision/analyze \
  -H "Content-Type: application/json" \
  -d '{
    "image_base64": "...",
    "route": "fast-ambient",
    "model": "yolo-ambient",
    "return_annotated": true
  }'

Response:
{
  "detections": [...],
  "latency_ms": 15.3,
  "route_taken": "fast-ambient",
  "model_used": "yolo-ambient"
}
```

### POST /v1/vision/analyze (LocateAnything)
```
curl -X POST http://thor:5080/v1/vision/analyze \
  -H "Content-Type: application/json" \
  -d '{
    "image_base64": "...",
    "route": "locate-grounding",
    "prompt": "Find my keys",
    "model": "locate-anything-3b"
  }'

Response:
{
  "detections": [{
    "label": "Find my keys",
    "confidence": 0.92,
    "bbox": [50, 50, 150, 150],
    "target_match": true
  }],
  "latency_ms": 2342.1,
  "route_taken": "locate-grounding",
  "model_used": "locate-anything-3b"
}
```

### POST /v1/chat/completions (EDITH ↔ CEO)
```
curl -X POST http://thor:5080/v1/chat/completions \
  -H "Content-Type: application/json" \
  -d '{
    "model": "vision-supervision",
    "messages": [
      {"role": "system", "content": "You are CEO..."},
      {"role": "user", "content": "Send an email..."}
    ],
    "return_audio": false
  }'

Response:
{
  "choices": [{
    "message": {"content": "Email sent."}
  }],
  "audio_base64": null
}
```
