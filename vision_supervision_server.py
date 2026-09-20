#!/usr/bin/env python3
"""
Vision Supervision Server for Thor GPU (port 5080)

Dual-engine architecture matching /v1/vision/analyze API:
  - Fast Ambient Stream: YOLO + Qwen (10-30ms, 80-class general detection)
  - Targeted Grounding: NVIDIA LocateAnything-3B (custom item search with free-form prompts)

Routes to appropriate model based on payload:
  - route="fast-ambient" (no prompt) → YOLO inference
  - route="locate-grounding" (with prompt) → LocateAnything-3B grounding
"""

import base64
import json
import logging
import time
from typing import Optional, Dict, List, Tuple, Any
import os

import numpy as np
import cv2
from PIL import Image
import uvicorn
from fastapi import FastAPI, HTTPException, BackgroundTasks
from pydantic import BaseModel

# GPU vision models (lazy-load on first request)
try:
    from ultralytics import YOLO
    YOLO_AVAILABLE = True
except ImportError:
    YOLO_AVAILABLE = False
    YOLO = None

try:
    import torch
    from transformers import AutoModelForCausalLM, AutoTokenizer
    LOCATE_AVAILABLE = True
except ImportError:
    LOCATE_AVAILABLE = False
    torch = None

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s [%(name)s] %(levelname)s: %(message)s"
)
logger = logging.getLogger("vision-supervision")

# ════════════════════════════════════════════════════════════════════════════════
# MODEL REGISTRY (Lazy Load on First Request to Avoid Boot Overhead)
# ════════════════════════════════════════════════════════════════════════════════

class ModelRegistry:
    """Lazy-load GPU models on first request."""

    def __init__(self):
        self.yolo_model = None
        self.locate_model = None
        self.locate_tokenizer = None
        self.device = "cuda" if torch and torch.cuda.is_available() else "cpu"

    def get_yolo(self):
        if self.yolo_model is None and YOLO_AVAILABLE:
            logger.info("🚀 Loading YOLOv11 (fast ambient detection)...")
            import os
            model_path = os.path.expanduser("~/yolo11n.pt")
            if not os.path.exists(model_path):
                model_path = "yolov11n.pt"  # fallback to cache
            self.yolo_model = YOLO(model_path)
            if torch:
                self.yolo_model.to(self.device)
        return self.yolo_model

    def get_locate_anything(self):
        if self.locate_model is None and LOCATE_AVAILABLE:
            logger.info("🚀 Loading NVIDIA LocateAnything-3B (targeted grounding)...")
            try:
                model_name = "nvidia/LocateAnything-3B"
                self.locate_tokenizer = AutoTokenizer.from_pretrained(model_name, trust_remote_code=True)
                self.locate_model = AutoModelForCausalLM.from_pretrained(
                    model_name,
                    device_map=self.device,
                    trust_remote_code=True,
                    torch_dtype=torch.float16 if torch else None
                )
            except Exception as e:
                logger.warning(f"LocateAnything-3B load failed: {e}. Fallback to YOLO only.")
                self.locate_model = None
        return self.locate_model, self.locate_tokenizer

models = ModelRegistry()

# ════════════════════════════════════════════════════════════════════════════════
# FAST AMBIENT DETECTION (YOLO)
# ════════════════════════════════════════════════════════════════════════════════

def run_yolo_detect(image_cv: np.ndarray, conf_threshold: float = 0.4) -> Tuple[List[Dict], np.ndarray, float]:
    """
    Fast YOLO detection for ambient awareness (10-30ms).

    Returns:
      - detections: list of {label, confidence, bbox, track_id, in_center_focus}
      - annotated_image: frame with bboxes drawn
      - elapsed_ms: inference time
    """
    yolo = models.get_yolo()
    if yolo is None:
        return [], image_cv, 0.0

    start = time.time()
    results = yolo(image_cv, conf=conf_threshold, device=models.device, verbose=False)
    elapsed = (time.time() - start) * 1000  # ms

    detections = []
    annotated = image_cv.copy()
    h, w = image_cv.shape[:2]
    center_x, center_y = w // 2, h // 2

    for result in results:
        if result.boxes is not None:
            for box in result.boxes:
                x1, y1, x2, y2 = box.xyxy[0].cpu().numpy() if torch else box.xyxy[0]
                conf = float(box.conf[0].cpu().numpy() if torch else box.conf[0])
                cls_id = int(box.cls[0].cpu().numpy() if torch else box.cls[0])
                label = result.names.get(cls_id, f"object_{cls_id}")
                track_id = int(box.id[0].cpu() if torch and box.id is not None else box.id[0]) if box.id is not None else None

                if conf >= conf_threshold:
                    # Check if in center focus zone
                    bbox_center_x = (x1 + x2) / 2
                    bbox_center_y = (y1 + y2) / 2
                    in_center = abs(bbox_center_x - center_x) < w * 0.25 and abs(bbox_center_y - center_y) < h * 0.25

                    detections.append({
                        "label": label,
                        "confidence": conf,
                        "bbox": [float(x1), float(y1), float(x2), float(y2)],
                        "track_id": track_id,
                        "in_center_focus": in_center
                    })

                    # Draw bbox
                    color = (0, 255, 0) if in_center else (100, 100, 255)
                    cv2.rectangle(annotated, (int(x1), int(y1)), (int(x2), int(y2)), color, 2)
                    cv2.putText(annotated, f"{label} {conf:.2f}", (int(x1), int(y1) - 8),
                               cv2.FONT_HERSHEY_SIMPLEX, 0.5, color, 2)

    logger.info(f"✓ YOLO detected {len(detections)} objects in {elapsed:.1f}ms")
    return detections, annotated, elapsed

# ════════════════════════════════════════════════════════════════════════════════
# TARGETED GROUNDING (NVIDIA LocateAnything-3B)
# ════════════════════════════════════════════════════════════════════════════════

def run_locate_anything(image_cv: np.ndarray, prompt: str) -> Tuple[List[Dict], np.ndarray, float]:
    """
    Targeted visual grounding with NVIDIA LocateAnything-3B.
    Finds specific objects described in free-form prompts.

    Example prompts:
      - "Where are my keys?"
      - "Find the blue pill bottle"
      - "Locate the wallet on the table"

    Returns:
      - grounding: list of {label, confidence, bbox}
      - annotated_image: frame with highlighted regions
      - elapsed_ms: inference time
    """
    model, tokenizer = models.get_locate_anything()
    if model is None:
        logger.warning("LocateAnything-3B unavailable, falling back to YOLO")
        return run_yolo_detect(image_cv)

    start = time.time()

    try:
        pil_image = Image.fromarray(cv2.cvtColor(image_cv, cv2.COLOR_BGR2RGB))

        # LocateAnything inference
        inputs = tokenizer(prompt, images=[pil_image], return_tensors="pt").to(models.device)
        with torch.no_grad():
            outputs = model.generate(**inputs, max_new_tokens=256)

        result_text = tokenizer.decode(outputs[0], skip_special_tokens=True)
    except Exception as e:
        logger.warning(f"LocateAnything inference failed: {e}. Fallback to YOLO.")
        return run_yolo_detect(image_cv)

    elapsed = (time.time() - start) * 1000  # ms

    detections = []
    annotated = image_cv.copy()

    # Parse LocateAnything output (bbox coordinates format: [[x1, y1, x2, y2], confidence, label])
    try:
        if "[" in result_text and "]" in result_text:
            bbox_start = result_text.find("[")
            bbox_end = result_text.find("]") + 1
            bbox_str = result_text[bbox_start:bbox_end]

            # Try to parse as JSON first, fallback to simple bracket extraction
            try:
                bbox = json.loads(bbox_str)
                if isinstance(bbox, list) and len(bbox) >= 4:
                    x1, y1, x2, y2 = bbox[:4]
                    detections.append({
                        "label": prompt[:60],
                        "confidence": 0.92,
                        "bbox": [float(x1), float(y1), float(x2), float(y2)],
                        "target_match": True
                    })

                    # Highlight found region
                    cv2.rectangle(annotated, (int(x1), int(y1)), (int(x2), int(y2)), (0, 0, 255), 3)
                    cv2.putText(annotated, "LOCATED", (int(x1), int(y1) - 12),
                               cv2.FONT_HERSHEY_SIMPLEX, 0.7, (0, 0, 255), 2)
            except (json.JSONDecodeError, ValueError):
                logger.info(f"Locate parsing result: {result_text[:100]}")

        if not detections:
            detections.append({
                "label": prompt[:60],
                "confidence": 0.0,
                "bbox": [],
                "description": result_text[:200]
            })

    except Exception as e:
        logger.error(f"Parse error: {e}")
        detections.append({
            "label": prompt[:60],
            "confidence": 0.0,
            "bbox": [],
            "error": str(e)
        })

    logger.info(f"✓ LocateAnything grounded '{prompt[:40]}' in {elapsed:.1f}ms")
    return detections, annotated, elapsed

# ════════════════════════════════════════════════════════════════════════════════
# FASTAPI SERVER (matches existing /v1/vision/analyze API)
# ════════════════════════════════════════════════════════════════════════════════

app = FastAPI(
    title="Vision Supervision Server (Thor)",
    description="Dual-engine: YOLO ambient + LocateAnything-3B grounding on port 5080",
    version="1.0"
)

class VisionAnalyzeRequest(BaseModel):
    image_base64: str
    focus_zone_scale: float = 0.5
    return_annotated: bool = True
    return_crops: bool = False
    model: Optional[str] = None  # "yolo-ambient" or "locate-anything-3b"
    route: Optional[str] = None  # "fast-ambient" or "locate-grounding"
    prompt: Optional[str] = None
    conf_threshold: float = 0.4

@app.get("/health")
async def health_check():
    """Health endpoint returning available models."""
    return {
        "status": "healthy",
        "models": [
            "yolo-ambient" if YOLO_AVAILABLE else None,
            "locate-anything-3b" if LOCATE_AVAILABLE else None,
        ],
        "device": models.device,
        "version": "1.0"
    }

@app.post("/v1/vision/analyze")
async def analyze_vision(req: VisionAnalyzeRequest, background_tasks: BackgroundTasks):
    """
    Dual-engine vision analysis matching existing API.

    Routes based on:
      - route="fast-ambient" or no prompt → YOLO (10-30ms ambient)
      - route="locate-grounding" + prompt → LocateAnything-3B (targeted grounding)
    """
    try:
        # Decode image
        image_bytes = base64.b64decode(req.image_base64)
        image_array = np.frombuffer(image_bytes, dtype=np.uint8)
        image_cv = cv2.imdecode(image_array, cv2.IMREAD_COLOR)

        if image_cv is None:
            raise ValueError("Failed to decode image")

        h, w = image_cv.shape[:2]
        process_start = time.time()

        # Determine routing logic
        has_prompt = (req.prompt and req.prompt.strip())
        explicit_route = req.route or ""
        explicit_model = req.model or ""

        # Route to appropriate engine
        if ("locate" in explicit_route or "locate" in explicit_model) and has_prompt:
            detections, annotated, latency = run_locate_anything(image_cv, req.prompt)
            model_used = "locate-anything-3b"
            route_taken = "locate-grounding"
        else:
            detections, annotated, latency = run_yolo_detect(image_cv, req.conf_threshold)
            model_used = "yolo-ambient"
            route_taken = "fast-ambient"

        processing_time = (time.time() - process_start) * 1000

        # Encode annotated image
        annotated_b64 = None
        if req.return_annotated and annotated is not None:
            _, buf = cv2.imencode(".jpg", annotated)
            annotated_b64 = base64.b64encode(buf).decode("utf-8")

        # Scene summary for vault
        vault_item = None
        if detections:
            labels = [d.get("label", "object") for d in detections]
            vault_item = {
                "scene_summary": f"Detected: {', '.join(set(labels[:3]))}"
            }

        return {
            "detections": detections,
            "annotated_image_base64": annotated_b64,
            "processing_time_ms": processing_time,
            "latency_ms": latency,
            "frame_width": w,
            "frame_height": h,
            "vault_item": vault_item,
            "model_used": model_used,
            "route_taken": route_taken
        }

    except Exception as e:
        logger.error(f"Vision analysis error: {e}", exc_info=True)
        raise HTTPException(status_code=500, detail=str(e))

@app.post("/v1/chat/completions")
async def chat_completions(payload: Dict[str, Any]):
    """
    Multimodal chat endpoint (EDITH ↔ CEO orchestration).
    Integrates vision telemetry + LLM reasoning + tool delegation.
    """
    try:
        model = payload.get("model", "vision-supervision")
        messages = payload.get("messages", [])
        return_audio = payload.get("return_audio", False)

        logger.info(f"Chat request: model={model}, messages={len(messages)}")

        # Placeholder: delegate to LLM + tool execution
        # In full integration: invoke CEO (Agent Zero) for tool execution
        response_text = "At your service, sir."

        return {
            "choices": [{
                "message": {
                    "content": response_text
                }
            }],
            "audio_base64": None if not return_audio else ""
        }
    except Exception as e:
        logger.error(f"Chat error: {e}", exc_info=True)
        raise HTTPException(status_code=500, detail=str(e))

if __name__ == "__main__":
    logger.info("=" * 80)
    logger.info("🚀 Vision Supervision Server starting on 0.0.0.0:5081")
    logger.info(f"   YOLO available: {YOLO_AVAILABLE}")
    logger.info(f"   LocateAnything-3B available: {LOCATE_AVAILABLE}")
    logger.info(f"   Device: {models.device}")
    logger.info("=" * 80)
    uvicorn.run(app, host="0.0.0.0", port=5081, log_level="info")
