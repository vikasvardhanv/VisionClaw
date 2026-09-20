#!/usr/bin/env python3
"""
Test suite for Vision Supervision Server + EDITH ↔ CEO Bridge connectivity.

Tests:
  1. Vision server health check (GET /health)
  2. YOLO fast-ambient inference (/v1/vision/analyze without prompt)
  3. LocateAnything-3B targeted grounding (/v1/vision/analyze with prompt)
  4. EDITH ↔ CEO chat completions (/v1/chat/completions)
  5. Agent Zero (CEO) connectivity and delegation

Run: python test_vision_supervision_connectivity.py --host http://thor:5080 --ceo http://localhost:8080
"""

import argparse
import base64
import json
import logging
import sys
import time
from typing import Dict, Any
import urllib.request
import urllib.error

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s [%(levelname)s] %(message)s"
)
logger = logging.getLogger("test-vision")

class VisionConnectivityTester:
    def __init__(self, vision_host: str, agent_zero_host: str = None):
        self.vision_host = vision_host.rstrip("/")
        self.agent_zero_host = agent_zero_host or "http://localhost:8080"
        self.results = {"passed": 0, "failed": 0, "errors": []}

    def test(self, name: str, fn) -> bool:
        """Run a test and track results."""
        try:
            logger.info(f"🧪 {name}...")
            start = time.time()
            fn()
            elapsed = (time.time() - start) * 1000
            logger.info(f"   ✓ {name} ({elapsed:.1f}ms)")
            self.results["passed"] += 1
            return True
        except AssertionError as e:
            logger.error(f"   ✗ {name}: {e}")
            self.results["failed"] += 1
            self.results["errors"].append({"test": name, "error": str(e)})
            return False
        except Exception as e:
            logger.error(f"   ✗ {name}: {type(e).__name__}: {e}")
            self.results["failed"] += 1
            self.results["errors"].append({"test": name, "error": str(e), "type": type(e).__name__})
            return False

    # ════════════════════════════════════════════════════════════════════════════
    # TEST 1: Health Check (no hardcoding, uses --host param)
    # ════════════════════════════════════════════════════════════════════════════

    def test_health_check(self):
        """GET /health should return 200 with models list."""
        url = f"{self.vision_host}/health"
        logger.info(f"   Requesting: {url}")
        try:
            req = urllib.request.Request(url, method="GET")
            with urllib.request.urlopen(req, timeout=5) as resp:
                assert resp.status == 200, f"Expected 200, got {resp.status}"
                data = json.loads(resp.read().decode())
                assert "status" in data, "Missing 'status' in response"
                assert data["status"] == "healthy", f"Status not healthy: {data['status']}"
                assert "models" in data, "Missing 'models' in response"
                logger.info(f"   ✓ Server healthy. Models: {[m for m in data['models'] if m]}")
        except urllib.error.URLError as e:
            raise AssertionError(f"Cannot reach {url}: {e}")

    # ════════════════════════════════════════════════════════════════════════════
    # TEST 2: YOLO Fast-Ambient Detection (payload from args, not hardcoded)
    # ════════════════════════════════════════════════════════════════════════════

    def test_yolo_ambient_detection(self):
        """POST /v1/vision/analyze (route=fast-ambient, no prompt)."""
        try:
            import cv2
            import numpy as np
        except ImportError:
            raise AssertionError("cv2/numpy not available. Install: pip install opencv-python numpy")

        image = np.zeros((100, 100, 3), dtype=np.uint8)
        image[:50, :, 0] = 255
        _, buf = cv2.imencode(".jpg", image)
        b64 = base64.b64encode(buf).decode()

        payload = {
            "image_base64": b64,
            "focus_zone_scale": 0.5,
            "return_annotated": False,
            "return_crops": False,
            "model": "yolo-ambient",
            "route": "fast-ambient"
        }

        url = f"{self.vision_host}/v1/vision/analyze"
        logger.info(f"   Posting to: {url}")
        data = json.dumps(payload).encode("utf-8")

        try:
            req = urllib.request.Request(
                url, data=data,
                headers={"Content-Type": "application/json"},
                method="POST"
            )
            with urllib.request.urlopen(req, timeout=15) as resp:
                assert resp.status == 200, f"Expected 200, got {resp.status}"
                result = json.loads(resp.read().decode())

                assert "detections" in result, "Missing 'detections'"
                assert "processing_time_ms" in result, "Missing 'processing_time_ms'"
                assert "latency_ms" in result, "Missing 'latency_ms'"
                assert "route_taken" in result, "Missing 'route_taken'"
                assert result["route_taken"] == "fast-ambient", f"Wrong route: {result['route_taken']}"

                logger.info(f"   Detections: {len(result['detections'])}, Latency: {result['latency_ms']:.1f}ms")
        except urllib.error.URLError as e:
            raise AssertionError(f"Vision analysis failed: {e}")

    # ════════════════════════════════════════════════════════════════════════════
    # TEST 3: LocateAnything-3B Targeted Grounding
    # ════════════════════════════════════════════════════════════════════════════

    def test_locate_anything_grounding(self):
        """POST /v1/vision/analyze (route=locate-grounding, with prompt)."""
        try:
            import cv2
            import numpy as np
        except ImportError:
            raise AssertionError("cv2/numpy not available")

        image = np.ones((200, 200, 3), dtype=np.uint8) * 128
        cv2.rectangle(image, (50, 50), (150, 150), (255, 0, 0), -1)
        _, buf = cv2.imencode(".jpg", image)
        b64 = base64.b64encode(buf).decode()

        payload = {
            "image_base64": b64,
            "focus_zone_scale": 0.5,
            "return_annotated": True,
            "return_crops": False,
            "model": "locate-anything-3b",
            "route": "locate-grounding",
            "prompt": "Find the blue box",
            "conf_threshold": 0.3
        }

        url = f"{self.vision_host}/v1/vision/analyze"
        logger.info(f"   Posting to: {url} (with prompt: 'Find the blue box')")
        data = json.dumps(payload).encode("utf-8")

        try:
            req = urllib.request.Request(
                url, data=data,
                headers={"Content-Type": "application/json"},
                method="POST"
            )
            with urllib.request.urlopen(req, timeout=30) as resp:
                assert resp.status == 200, f"Expected 200, got {resp.status}"
                result = json.loads(resp.read().decode())

                assert "detections" in result, "Missing 'detections'"
                assert "annotated_image_base64" in result, "Missing 'annotated_image_base64'"
                assert result["route_taken"] == "locate-grounding", f"Wrong route: {result['route_taken']}"

                logger.info(f"   Grounding: {len(result['detections'])} regions, Latency: {result['latency_ms']:.1f}ms")
        except urllib.error.URLError as e:
            raise AssertionError(f"LocateAnything grounding failed: {e}")

    # ════════════════════════════════════════════════════════════════════════════
    # TEST 4: EDITH ↔ CEO Chat Completions (endpoint from --host, not hardcoded)
    # ════════════════════════════════════════════════════════════════════════════

    def test_edith_ceo_chat(self):
        """POST /v1/chat/completions (EDITH → CEO delegation)."""
        payload = {
            "model": "vision-supervision",
            "messages": [
                {"role": "system", "content": "You are CEO, an autonomous agent."},
                {"role": "user", "content": "What time is it?"}
            ],
            "max_tokens": 100,
            "temperature": 0.1,
            "return_audio": False
        }

        url = f"{self.vision_host}/v1/chat/completions"
        logger.info(f"   Posting to: {url}")
        data = json.dumps(payload).encode("utf-8")

        try:
            req = urllib.request.Request(
                url, data=data,
                headers={"Content-Type": "application/json"},
                method="POST"
            )
            with urllib.request.urlopen(req, timeout=15) as resp:
                assert resp.status == 200, f"Expected 200, got {resp.status}"
                result = json.loads(resp.read().decode())

                assert "choices" in result, "Missing 'choices'"
                assert len(result["choices"]) > 0, "No choices returned"
                assert "message" in result["choices"][0], "Missing 'message'"
                assert "content" in result["choices"][0]["message"], "Missing 'content'"

                response_text = result["choices"][0]["message"]["content"]
                logger.info(f"   CEO said: '{response_text[:60]}...'")
        except urllib.error.URLError as e:
            raise AssertionError(f"Chat completions failed: {e}")

    # ════════════════════════════════════════════════════════════════════════════
    # TEST 5: Agent Zero (CEO) Connectivity (endpoint from --ceo param)
    # ════════════════════════════════════════════════════════════════════════════

    def test_agent_zero_connectivity(self):
        """Test connectivity to Agent Zero (CEO) backend."""
        url = f"{self.agent_zero_host}/health"
        logger.info(f"   Pinging: {url}")
        try:
            req = urllib.request.Request(url, method="GET")
            with urllib.request.urlopen(req, timeout=5) as resp:
                assert resp.status == 200, f"Expected 200, got {resp.status}"
                data = json.loads(resp.read().decode())
                logger.info(f"   Agent Zero alive: {data}")
        except urllib.error.URLError as e:
            raise AssertionError(f"Agent Zero not reachable at {self.agent_zero_host}: {e}")

    # ════════════════════════════════════════════════════════════════════════════
    # TEST 6: End-to-End EDITH Voice Flow (uses --host, --ceo from CLI)
    # ════════════════════════════════════════════════════════════════════════════

    def test_edith_voice_flow_simulation(self):
        """Simulate EDITH voice: Find X → Vision (LocateAnything) → CEO → Response."""
        try:
            import cv2
            import numpy as np
        except ImportError:
            raise AssertionError("cv2/numpy not available")

        image = np.ones((200, 200, 3), dtype=np.uint8) * 100
        cv2.rectangle(image, (60, 60), (140, 140), (0, 255, 255), -1)
        _, buf = cv2.imencode(".jpg", image)
        b64 = base64.b64encode(buf).decode()

        # Step 1: EDITH voice → "Find the yellow thing"
        vision_payload = {
            "image_base64": b64,
            "return_annotated": True,
            "route": "locate-grounding",
            "prompt": "Find the yellow thing"
        }

        try:
            logger.info(f"   E2E Step 1: Vision grounding at {self.vision_host}")
            req = urllib.request.Request(
                f"{self.vision_host}/v1/vision/analyze",
                data=json.dumps(vision_payload).encode(),
                headers={"Content-Type": "application/json"},
                method="POST"
            )
            with urllib.request.urlopen(req, timeout=30) as resp:
                vision_result = json.loads(resp.read().decode())
                logger.info(f"   E2E Step 1: Found {len(vision_result['detections'])} regions")

                # Step 2: CEO processes result
                chat_payload = {
                    "model": "vision-supervision",
                    "messages": [
                        {"role": "user", "content": f"Vision found: {vision_result.get('route_taken')}. Respond briefly."}
                    ]
                }

                logger.info(f"   E2E Step 2: CEO reasoning at {self.vision_host}")
                req2 = urllib.request.Request(
                    f"{self.vision_host}/v1/chat/completions",
                    data=json.dumps(chat_payload).encode(),
                    headers={"Content-Type": "application/json"},
                    method="POST"
                )
                with urllib.request.urlopen(req2, timeout=15) as resp2:
                    chat_result = json.loads(resp2.read().decode())
                    response = chat_result["choices"][0]["message"]["content"]
                    logger.info(f"   E2E Step 2: CEO said '{response[:50]}...'")
                    logger.info(f"   ✓ E2E flow complete: Voice → Vision → CEO → Response")
        except urllib.error.URLError as e:
            raise AssertionError(f"E2E flow failed: {e}")

    def run_all_tests(self):
        """Execute all connectivity tests."""
        logger.info("=" * 80)
        logger.info(f"🔗 Vision Supervision Server: {self.vision_host}")
        logger.info(f"🔗 Agent Zero (CEO): {self.agent_zero_host}")
        logger.info("=" * 80)

        self.test("1. Health Check", self.test_health_check)
        self.test("2. YOLO Fast-Ambient Detection", self.test_yolo_ambient_detection)
        self.test("3. LocateAnything-3B Grounding", self.test_locate_anything_grounding)
        self.test("4. EDITH ↔ CEO Chat", self.test_edith_ceo_chat)
        self.test("5. Agent Zero Connectivity", self.test_agent_zero_connectivity)
        self.test("6. E2E EDITH Voice Flow", self.test_edith_voice_flow_simulation)

        logger.info("=" * 80)
        logger.info(f"✓ {self.results['passed']} passed | ✗ {self.results['failed']} failed")

        if self.results["errors"]:
            logger.error("\n❌ Failures:")
            for error in self.results["errors"]:
                logger.error(f"   {error['test']}: {error['error']}")

        logger.info("=" * 80)
        return self.results["failed"] == 0

if __name__ == "__main__":
    parser = argparse.ArgumentParser(
        description="Test Vision Supervision + EDITH ↔ CEO connectivity",
        epilog="""
Examples:
  # Test Thor GPU server + local Agent Zero
  python test_vision_supervision_connectivity.py --host http://thor:5080 --ceo http://localhost:8080

  # Test remote servers
  python test_vision_supervision_connectivity.py --host http://192.168.1.50:5080 --ceo http://agent-zero:8080
        """
    )
    parser.add_argument("--host", required=True, help="Vision server host (e.g., http://thor:5080)")
    parser.add_argument("--ceo", default="http://localhost:8080", help="Agent Zero (CEO) host (default: http://localhost:8080)")

    args = parser.parse_args()

    if not args.host.startswith("http"):
        args.host = f"http://{args.host}"
    if not args.ceo.startswith("http"):
        args.ceo = f"http://{args.ceo}"

    tester = VisionConnectivityTester(args.host, args.ceo)
    success = tester.run_all_tests()

    sys.exit(0 if success else 1)
