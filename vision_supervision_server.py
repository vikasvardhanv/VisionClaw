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

import asyncio
import json
import base64
import logging
import time
from typing import Optional, Dict, List, Tuple, Any
import os

import numpy as np
import cv2
import uvicorn
from fastapi import FastAPI, HTTPException, BackgroundTasks, Query, Request, Response
from fastapi.responses import HTMLResponse, JSONResponse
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
    TORCH_AVAILABLE = True
except ImportError:
    TORCH_AVAILABLE = False
    torch = None

try:
    import chairman_executive as ce
except ImportError:
    ce = None

try:
    import edith_agent as ea
    ea.start_monitor()
except ImportError:
    ea = None

FACE_SERVICE_URL = os.getenv("FACE_SERVICE_URL", "http://127.0.0.1:5082")

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s [%(name)s] %(levelname)s: %(message)s"
)
logger = logging.getLogger("vision-supervision")

# RelateAnything is used from its git checkout, not pip: it ships a patched
# segment_anything whose masks carry the feature vector RAM needs.
RELATE_REPO = os.path.expanduser("~/RelateAnything")

# ════════════════════════════════════════════════════════════════════════════════
# MODEL REGISTRY (Lazy Load on First Request to Avoid Boot Overhead)
# ════════════════════════════════════════════════════════════════════════════════

class ModelRegistry:
    """Lazy-load YOLO only (on-demand). Qwen via Agent Zero for reasoning."""

    def __init__(self):
        self.yolo_model = None
        self.locate_model = None
        self.locate_processor = None
        self.locate_tokenizer = None
        self.locate_failed = False
        self.ram_generator = None
        self.ram_predictor = None
        self.ram_relation_classes = None
        self.ram_dedupe = None
        self.ram_failed = False
        self.device = "cuda" if torch and torch.cuda.is_available() else "cpu"
        self.locate_dtype = torch.bfloat16 if torch else None

    def get_yolo(self):
        if self.yolo_model is None and YOLO_AVAILABLE:
            logger.info("🚀 Loading YOLOv11n (fast ambient detection, on-demand)...")
            import os
            model_path = os.path.expanduser("~/yolo11n.pt")
            if not os.path.exists(model_path):
                model_path = "yolov11n.pt"
            self.yolo_model = YOLO(model_path)
            if torch:
                self.yolo_model.to(self.device)
        return self.yolo_model

    def get_locate_anything(self):
        """Only ever called from the explicit locate-grounding route, never
        from the ambient stream — this model takes seconds per frame."""
        if self.locate_failed:
            return None, None
        if self.locate_model is None and TORCH_AVAILABLE:
            logger.info("🚀 Loading NVIDIA LocateAnything-3B (first grounding request)...")
            try:
                from transformers import AutoModel, AutoProcessor, AutoTokenizer
                name = "nvidia/LocateAnything-3B"
                # Loaded as the model card prescribes: auto_map exposes AutoModel
                # only, and generate() wants the tokenizer handed to it.
                self.locate_tokenizer = AutoTokenizer.from_pretrained(name, trust_remote_code=True)
                self.locate_processor = AutoProcessor.from_pretrained(name, trust_remote_code=True)
                self.locate_model = AutoModel.from_pretrained(
                    name, trust_remote_code=True, torch_dtype=self.locate_dtype,
                ).to(self.device).eval()
                logger.info("✓ LocateAnything-3B ready")
            except Exception as e:
                logger.warning(f"LocateAnything-3B unavailable ({e}); grounding falls back to YOLO")
                self.locate_failed = True
                self.locate_model = None
        return self.locate_model, self.locate_processor

    def get_relate_anything(self):
        """SAM + RelateAnything scene graph. Seconds per image, explicit route only.

        Loaded from the repo checkout rather than a package: RelateAnything ships
        a patched segment_anything that attaches a per-mask 'feat' vector, which
        is what RAM consumes.
        """
        if self.ram_failed:
            return None, None, None, None
        if self.ram_predictor is None:
            logger.info("🚀 Loading SAM + RelateAnything (first relation request)...")
            try:
                import sys
                if RELATE_REPO not in sys.path:
                    sys.path.insert(0, RELATE_REPO)
                from segment_anything import build_sam, SamAutomaticMaskGenerator
                from ram_train_eval import RamModel, RamPredictor
                from utils import relation_classes, sort_and_deduplicate
                from mmengine.config import Config

                sam_ckpt = os.path.join(RELATE_REPO, "checkpoints", "sam_vit_h_4b8939.pth")
                ram_ckpt = os.path.join(RELATE_REPO, "checkpoints", "ram_epoch12.pth")
                for label, path in (("SAM", sam_ckpt), ("RAM", ram_ckpt)):
                    if not os.path.exists(path):
                        raise FileNotFoundError(f"{label} checkpoint missing at {path}")

                sam = build_sam(checkpoint=sam_ckpt).to(self.device)
                self.ram_generator = SamAutomaticMaskGenerator(sam)

                # Model hyperparameters come from the upstream demo; they must
                # match the checkpoint or load_state_dict fails.
                cfg = Config(dict(
                    model=dict(
                        pretrained_model_name_or_path="bert-base-uncased",
                        load_pretrained_weights=False,
                        num_transformer_layer=2,
                        input_feature_size=256,
                        output_feature_size=768,
                        cls_feature_size=512,
                        num_relation_classes=56,
                        pred_type="attention",
                        loss_type="multi_label_ce",
                    ),
                    load_from=ram_ckpt,
                ))

                device = self.device

                class _Predictor(RamPredictor):
                    # Upstream __init__ builds a training dataset and dataloader;
                    # inference needs neither.
                    def __init__(self, config):
                        self.config = config
                        self.device = torch.device(device)
                        self._build_model()

                    def _build_model(self):
                        self.model = RamModel(**self.config.model).to(self.device)
                        state = torch.load(self.config.load_from, map_location=self.device)
                        # Older transformers saved BERT's position_ids as a
                        # persistent buffer; current versions do not register it,
                        # so the checkpoint carries one key the model rejects. It
                        # is a fixed arange, not a learned weight. Drop just that
                        # key and keep strict loading so real mismatches surface.
                        state.pop("model.embeddings.position_ids", None)
                        self.model.load_state_dict(state)
                        self.model.eval()

                self.ram_predictor = _Predictor(cfg)
                self.ram_relation_classes = relation_classes
                self.ram_dedupe = sort_and_deduplicate
                logger.info("✓ SAM + RelateAnything ready")
            except Exception as e:
                logger.warning(f"RelateAnything unavailable ({e}); relations disabled")
                self.ram_failed = True
                self.ram_predictor = None
        return self.ram_generator, self.ram_predictor, self.ram_relation_classes, self.ram_dedupe

models = ModelRegistry()

# ════════════════════════════════════════════════════════════════════════════════
# FAST AMBIENT DETECTION (YOLO)
# ════════════════════════════════════════════════════════════════════════════════

def run_yolo_detect(image_cv: np.ndarray, conf_threshold: float = 0.25) -> Tuple[List[Dict], np.ndarray, float]:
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
                    # bool(): numpy comparisons yield numpy.bool_, which FastAPI
                    # cannot serialize - it made every frame containing a
                    # detection fail with a 500 while empty frames looked fine.
                    in_center = bool(abs(bbox_center_x - center_x) < w * 0.25
                                     and abs(bbox_center_y - center_y) < h * 0.25)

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
# TARGETED GROUNDING (NVIDIA LocateAnything-3B) — explicit requests only
# ════════════════════════════════════════════════════════════════════════════════

def run_locate_anything(image_cv: np.ndarray, prompt: str) -> Tuple[List[Dict], np.ndarray, float, str]:
    """Open-vocabulary grounding for 'find the X' style questions.

    Seconds per frame, so this must never be reached from the ambient stream.
    Falls back to YOLO whenever the model is missing or inference fails.

    Returns the name of the model that actually produced the result, so a
    fallback cannot be reported as a successful grounding.
    """
    def _fallback():
        dets, ann, ms = run_yolo_detect(image_cv)
        return dets, ann, ms, "yolo-ambient"

    model, processor = models.get_locate_anything()
    if model is None:
        return _fallback()

    start = time.time()
    try:
        from PIL import Image
        pil = Image.fromarray(cv2.cvtColor(image_cv, cv2.COLOR_BGR2RGB))

        # Call shape is dictated by the model card: chat template, then
        # process_vision_info, then explicit generate kwargs. The processor
        # returns None if handed a bare image or an unwrapped prompt.
        # Single-instance phrasing from the model card. "Find my keys" means one
        # object; the "all the instances" prompt invites the model to keep
        # emitting near-duplicate boxes of the same thing until it runs out of
        # tokens.
        messages = [{"role": "user", "content": [
            {"type": "image", "image": pil},
            {"type": "text", "text":
                f"Locate a single instance that matches the following description: {prompt}."},
        ]}]
        chat = processor.py_apply_chat_template(
            messages, tokenize=False, add_generation_prompt=True
        )
        imgs, vids = processor.process_vision_info(messages)
        inputs = processor(
            text=[chat], images=imgs, videos=vids, return_tensors="pt"
        ).to(models.device)

        with torch.no_grad():
            response = model.generate(
                pixel_values=inputs["pixel_values"].to(models.locate_dtype),
                input_ids=inputs["input_ids"],
                attention_mask=inputs["attention_mask"],
                image_grid_hws=inputs.get("image_grid_hws", None),
                tokenizer=models.locate_tokenizer,
                max_new_tokens=256,
                use_cache=True,
                generation_mode="hybrid",
                # Sampling settings from the model card. Greedy decoding sent it
                # into a loop that re-emitted the same box ~85 times.
                do_sample=True,
                temperature=0.7,
                top_p=0.9,
                repetition_penalty=1.1,
                verbose=False,
            )
        text = response[0] if isinstance(response, tuple) else response
        if isinstance(text, list):
            text = text[0]
        text = str(text)
    except Exception as e:
        logger.warning(f"LocateAnything inference failed ({e}); using YOLO for this frame")
        return _fallback()

    elapsed = (time.time() - start) * 1000
    annotated = image_cv.copy()
    detections = []

    # The model emits <box><x1><y1><x2><y2></box> with each coordinate
    # normalised to 0-1000, per the model card's parse_boxes helper.
    import re
    h, w = image_cv.shape[:2]
    for m in re.finditer(r"<box><(\d+)><(\d+)><(\d+)><(\d+)></box>", text):
        x1, y1, x2, y2 = (int(g) for g in m.groups())
        x1, x2 = x1 / 1000 * w, x2 / 1000 * w
        y1, y2 = y1 / 1000 * h, y2 / 1000 * h
        detections.append({
            "label": prompt[:60],
            "confidence": 0.9,
            "bbox": [x1, y1, x2, y2],
            "target_match": True,
        })
        cv2.rectangle(annotated, (int(x1), int(y1)), (int(x2), int(y2)), (0, 0, 255), 3)
        cv2.putText(annotated, "LOCATED", (int(x1), max(int(y1) - 12, 12)),
                    cv2.FONT_HERSHEY_SIMPLEX, 0.7, (0, 0, 255), 2)

    if not detections:
        # Nothing matched; keep the raw answer so the caller can still speak it.
        detections.append({
            "label": prompt[:60],
            "confidence": 0.0,
            "bbox": [],
            "description": text[:200],
        })

    logger.info(f"✓ LocateAnything grounded '{prompt[:40]}' in {elapsed:.0f}ms")
    return detections, annotated, elapsed, "locate-anything-3b"


# ════════════════════════════════════════════════════════════════════════════════
# SCENE-GRAPH RELATIONS (SAM + RelateAnything) — explicit route only
# ════════════════════════════════════════════════════════════════════════════════

def run_relate_anything(image_cv: np.ndarray, top_k: int = 8):
    """Pairwise semantic relations between everything SAM segments.

    Returns (detections, relations, annotated, elapsed_ms, model_name). Each
    relation names two detection indices and one of 56 predicates such as "on",
    "in front of" or "holding".

    SAM segments the whole frame before RAM runs, so this costs seconds and must
    never be reached from the ambient stream.
    """
    generator, predictor, relation_classes, dedupe = models.get_relate_anything()
    if predictor is None:
        dets, ann, ms = run_yolo_detect(image_cv)
        return dets, [], ann, ms, "yolo-ambient"

    start = time.time()
    try:
        rgb = cv2.cvtColor(image_cv, cv2.COLOR_BGR2RGB)
        # Upstream caps the long edge at 800px; SAM cost grows sharply beyond it.
        h, w = rgb.shape[:2]
        if max(h, w) > 800:
            scale = 800 / max(h, w)
            rgb = cv2.resize(rgb, (int(w * scale), int(h * scale)))

        masks = dedupe(generator.generate(rgb))
        if len(masks) < 2:
            logger.info("RelateAnything: fewer than two masks, no pairs to relate")
            return [], [], image_cv, (time.time() - start) * 1000, "relate-anything"

        feats = [torch.Tensor(m["feat"]).unsqueeze(0).unsqueeze(0).to(models.device)
                 for m in masks]
        _, triplets = predictor.predict(torch.cat(feats, dim=1).to(models.device))
    except Exception as e:
        logger.warning(f"RelateAnything inference failed ({e}); using YOLO for this frame")
        dets, ann, ms = run_yolo_detect(image_cv)
        return dets, [], ann, ms, "yolo-ambient"

    elapsed = (time.time() - start) * 1000
    sy, sx = image_cv.shape[0] / rgb.shape[0], image_cv.shape[1] / rgb.shape[1]

    # SAM masks carry no class, so relations would read "region_3 holding
    # region_10". YOLO already labels boxes in ~14ms, so borrow its names by
    # best overlap and fall back to "object" for regions YOLO does not know.
    yolo_dets, _, _ = run_yolo_detect(image_cv, 0.25)

    def _iou(a, b):
        ix1, iy1 = max(a[0], b[0]), max(a[1], b[1])
        ix2, iy2 = min(a[2], b[2]), min(a[3], b[3])
        iw, ih = max(0.0, ix2 - ix1), max(0.0, iy2 - iy1)
        inter = iw * ih
        if inter <= 0:
            return 0.0
        area_a = max(0.0, a[2] - a[0]) * max(0.0, a[3] - a[1])
        area_b = max(0.0, b[2] - b[0]) * max(0.0, b[3] - b[1])
        union = area_a + area_b - inter
        return inter / union if union > 0 else 0.0

    detections = []
    for i, m in enumerate(masks):
        x, y, bw, bh = m["bbox"]  # SAM emits XYWH
        box = [float(x * sx), float(y * sy), float((x + bw) * sx), float((y + bh) * sy)]
        label, best = "object", 0.35  # below this an overlap is not the same thing
        for yd in yolo_dets:
            score = _iou(box, yd["bbox"])
            if score > best:
                label, best = yd["label"], score
        detections.append({
            "label": label,
            "region": i,
            "confidence": float(m.get("predicted_iou", 0.0)),
            "bbox": box,
        })

    annotated = image_cv.copy()
    relations = []
    for t in triplets[:top_k]:
        s_i, o_i, r_i = int(t[0]), int(t[1]), int(t[2])
        if not (0 <= s_i < len(detections) and 0 <= o_i < len(detections)):
            continue
        predicate = relation_classes[r_i] if r_i < len(relation_classes) else f"rel_{r_i}"
        relations.append({
            "subject": s_i,
            "object": o_i,
            "predicate": predicate,
            "subject_label": detections[s_i]["label"],
            "object_label": detections[o_i]["label"],
        })

        sb, ob = detections[s_i]["bbox"], detections[o_i]["bbox"]
        cv2.rectangle(annotated, (int(sb[0]), int(sb[1])), (int(sb[2]), int(sb[3])), (0, 0, 255), 2)
        cv2.rectangle(annotated, (int(ob[0]), int(ob[1])), (int(ob[2]), int(ob[3])), (255, 0, 0), 2)

    logger.info(f"✓ RelateAnything: {len(masks)} regions, {len(relations)} relations in {elapsed:.0f}ms")
    return detections, relations, annotated, elapsed, "relate-anything"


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
    conf_threshold: float = 0.25
    top_k: int = 8  # relate-graph only: how many relations to return

class FaceIdentifyRequest(BaseModel):
    image_base64: Optional[str] = None
    top_k: int = 1

class FaceEnrollRequest(BaseModel):
    name: str
    image_base64: str

@app.get("/health")
async def health_check():
    """Health endpoint returning available models."""
    return {
        "status": "healthy",
        "models": [
            "yolo-ambient" if YOLO_AVAILABLE else None,
            "locate-anything-3b" if (TORCH_AVAILABLE and not models.locate_failed) else None,
            "deepface-arcface-tier3",
        ],
        "yolo_loaded": models.yolo_model is not None,
        "locate_loaded": models.locate_model is not None,
        "face_engine_loaded": True,
        "device": models.device,
        "version": "1.0"
    }

@app.get("/api/audit")
async def get_audit_api(limit: int = 80, action: Optional[str] = None, category: Optional[str] = None, filter_ambient: bool = True):
    """Returns recent audit events in JSON format with noise filtering."""
    events = ce.get_recent_audits(limit=limit, filter_empty_ambient=filter_ambient, category=category) if (ce and hasattr(ce, "get_recent_audits")) else []
    if action and action.lower() != "all":
        act_lower = action.lower()
        events = [e for e in events if act_lower in e.get("data", {}).get("action", "").lower()]
    
    total = len(events)
    completed = sum(1 for e in events if e.get("data", {}).get("status") == "completed")
    failed = sum(1 for e in events if e.get("data", {}).get("status") == "failed")
    latencies = [e.get("data", {}).get("duration_ms", 0) for e in events if e.get("data", {}).get("duration_ms")]
    avg_lat = int(sum(latencies) / len(latencies)) if latencies else 0

    return {
        "status": "ok",
        "total": total,
        "completed": completed,
        "failed": failed,
        "avg_latency_ms": avg_lat,
        "events": events
    }

@app.post("/api/audit/prune")
async def prune_audit_api():
    """Prunes empty 0-object ambient frames from the audit log."""
    if ce and hasattr(ce, "prune_empty_ambient_audits"):
        pruned = ce.prune_empty_ambient_audits()
        return {"status": "ok", "pruned": pruned}
    return {"status": "error", "message": "prune function not available"}

@app.get("/audit", response_class=HTMLResponse)
async def get_audit_dashboard():
    """Interactive E.D.I.T.H. Mission Control & Chairman Audit Dashboard."""
    html_content = """<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0">
  <title>E.D.I.T.H. Mission Control & Tactical Audit</title>
  <link rel="preconnect" href="https://fonts.googleapis.com">
  <link href="https://fonts.googleapis.com/css2?family=JetBrains+Mono:wght@400;600;700&family=Outfit:wght@400;500;600;700;800&display=swap" rel="stylesheet">
  <style>
    :root {
      --bg-dark: #070a0f;
      --bg-card: rgba(15, 23, 42, 0.75);
      --border-color: rgba(56, 189, 248, 0.25);
      --cyan: #00e5ff;
      --emerald: #10b981;
      --amber: #f59e0b;
      --crimson: #ef4444;
      --purple: #a855f7;
      --text-main: #f8fafc;
      --text-muted: #94a3b8;
    }
    * { box-sizing: border-box; margin: 0; padding: 0; }
    body {
      background-color: var(--bg-dark);
      background-image: 
        radial-gradient(circle at 15% 15%, rgba(0, 229, 255, 0.08) 0%, transparent 40%),
        radial-gradient(circle at 85% 85%, rgba(168, 85, 247, 0.06) 0%, transparent 40%);
      color: var(--text-main);
      font-family: 'Outfit', sans-serif;
      min-height: 100vh;
      padding: 24px;
    }
    .container { max-width: 1280px; margin: 0 auto; }
    
    header {
      display: flex;
      justify-content: space-between;
      align-items: center;
      padding-bottom: 20px;
      border-bottom: 1px solid var(--border-color);
      margin-bottom: 24px;
      flex-wrap: wrap;
      gap: 16px;
    }
    .brand { display: flex; align-items: center; gap: 14px; }
    .reactor-icon {
      width: 44px; height: 44px;
      border-radius: 50%;
      border: 2px solid var(--cyan);
      box-shadow: 0 0 16px rgba(0, 229, 255, 0.45);
      display: flex; align-items: center; justify-content: center;
      background: radial-gradient(circle, rgba(0, 229, 255, 0.25) 0%, transparent 70%);
      animation: pulse 2.5s infinite;
      font-size: 20px;
    }
    @keyframes pulse {
      0% { box-shadow: 0 0 10px rgba(0, 229, 255, 0.3); }
      50% { box-shadow: 0 0 22px rgba(0, 229, 255, 0.7); }
      100% { box-shadow: 0 0 10px rgba(0, 229, 255, 0.3); }
    }
    .brand h1 { font-size: 24px; font-weight: 800; letter-spacing: 0.5px; }
    .brand p { font-size: 13px; color: var(--text-muted); }
    .system-status { display: flex; align-items: center; gap: 8px; font-family: 'JetBrains Mono', monospace; font-size: 12px; }
    .dot { width: 9px; height: 9px; border-radius: 50%; background: var(--emerald); box-shadow: 0 0 8px var(--emerald); }

    .fleet-grid {
      display: grid;
      grid-template-columns: repeat(auto-fit, minmax(250px, 1fr));
      gap: 16px;
      margin-bottom: 24px;
    }
    .fleet-card {
      background: var(--bg-card);
      backdrop-filter: blur(12px);
      border: 1px solid var(--border-color);
      border-radius: 14px;
      padding: 16px 20px;
      display: flex;
      flex-direction: column;
      gap: 8px;
    }
    .fleet-title { font-size: 12px; font-weight: 700; text-transform: uppercase; color: var(--text-muted); letter-spacing: 0.8px; display: flex; justify-content: space-between; align-items: center; }
    .fleet-val { font-size: 20px; font-weight: 800; font-family: 'JetBrains Mono', monospace; color: var(--cyan); }
    .fleet-sub { font-size: 12px; color: #94a3b8; }

    .console-card {
      background: linear-gradient(135deg, rgba(15, 23, 42, 0.9) 0%, rgba(15, 23, 42, 0.7) 100%);
      border: 1px solid rgba(0, 229, 255, 0.35);
      border-radius: 16px;
      padding: 20px 24px;
      margin-bottom: 28px;
      box-shadow: 0 8px 32px rgba(0, 0, 0, 0.4);
    }
    .console-header {
      display: flex;
      justify-content: space-between;
      align-items: center;
      margin-bottom: 14px;
    }
    .console-header h2 { font-size: 16px; font-weight: 700; color: var(--cyan); letter-spacing: 0.5px; display: flex; align-items: center; gap: 8px; }
    .quick-prompts { display: flex; gap: 8px; flex-wrap: wrap; margin-bottom: 14px; }
    .prompt-btn {
      background: rgba(255, 255, 255, 0.06);
      border: 1px solid rgba(255, 255, 255, 0.12);
      border-radius: 8px;
      padding: 6px 12px;
      font-size: 12px;
      color: #cbd5e1;
      cursor: pointer;
      transition: all 0.15s ease;
    }
    .prompt-btn:hover { background: rgba(0, 229, 255, 0.15); border-color: var(--cyan); color: #fff; }
    .input-row { display: flex; gap: 10px; }
    .cmd-input {
      flex: 1;
      background: rgba(0, 0, 0, 0.4);
      border: 1px solid rgba(56, 189, 248, 0.3);
      border-radius: 10px;
      padding: 12px 16px;
      color: #fff;
      font-family: 'Outfit', sans-serif;
      font-size: 14px;
      outline: none;
    }
    .cmd-input:focus { border-color: var(--cyan); box-shadow: 0 0 12px rgba(0, 229, 255, 0.25); }
    .exec-btn {
      background: linear-gradient(135deg, #00e5ff 0%, #0284c7 100%);
      border: none;
      border-radius: 10px;
      padding: 0 24px;
      color: #000;
      font-weight: 700;
      font-size: 14px;
      cursor: pointer;
      transition: opacity 0.2s;
      display: flex;
      align-items: center;
      gap: 6px;
    }
    .exec-btn:hover { opacity: 0.9; }
    .console-output {
      margin-top: 14px;
      background: rgba(0, 0, 0, 0.55);
      border-left: 3px solid var(--cyan);
      border-radius: 6px;
      padding: 14px 16px;
      display: none;
    }
    .console-output-text { font-size: 14px; color: #f1f5f9; line-height: 1.5; margin-bottom: 10px; }
    .console-audio { width: 100%; height: 36px; outline: none; margin-top: 8px; }

    .controls-bar {
      display: flex;
      justify-content: space-between;
      align-items: center;
      margin-bottom: 20px;
      flex-wrap: wrap;
      gap: 12px;
    }
    .filter-pills { display: flex; gap: 8px; flex-wrap: wrap; }
    .pill {
      background: rgba(255, 255, 255, 0.05);
      border: 1px solid rgba(255, 255, 255, 0.1);
      border-radius: 20px;
      padding: 6px 14px;
      font-size: 12px;
      font-weight: 600;
      color: var(--text-muted);
      cursor: pointer;
      transition: all 0.2s ease;
    }
    .pill.active, .pill:hover {
      background: rgba(0, 229, 255, 0.15);
      border-color: var(--cyan);
      color: var(--cyan);
    }
    .prune-btn {
      background: rgba(239, 68, 68, 0.15);
      border: 1px solid rgba(239, 68, 68, 0.4);
      color: #fca5a5;
      border-radius: 20px;
      padding: 6px 14px;
      font-size: 12px;
      font-weight: 600;
      cursor: pointer;
      transition: all 0.2s;
    }
    .prune-btn:hover { background: rgba(239, 68, 68, 0.3); color: #fff; }
    .search-box {
      background: rgba(15, 23, 42, 0.9);
      border: 1px solid var(--border-color);
      border-radius: 10px;
      padding: 8px 14px;
      color: #fff;
      font-size: 13px;
      outline: none;
      width: 240px;
    }
    .search-box:focus { border-color: var(--cyan); }

    .task-stream { display: flex; flex-direction: column; gap: 14px; }
    .task-card {
      background: var(--bg-card);
      backdrop-filter: blur(12px);
      border: 1px solid var(--border-color);
      border-radius: 12px;
      padding: 16px 20px;
      display: flex;
      flex-direction: column;
      gap: 10px;
      position: relative;
    }
    .task-header {
      display: flex;
      justify-content: space-between;
      align-items: center;
      font-size: 12px;
      font-family: 'JetBrains Mono', monospace;
    }
    .badge {
      padding: 3px 8px;
      border-radius: 6px;
      font-weight: 700;
      font-size: 11px;
      text-transform: uppercase;
      letter-spacing: 0.5px;
    }
    .badge-vision { background: rgba(168, 85, 247, 0.2); color: var(--purple); border: 1px solid rgba(168, 85, 247, 0.4); }
    .badge-devops { background: rgba(0, 229, 255, 0.2); color: var(--cyan); border: 1px solid rgba(0, 229, 255, 0.4); }
    .badge-cli { background: rgba(59, 130, 246, 0.2); color: #60a5fa; border: 1px solid rgba(59, 130, 246, 0.4); }
    .badge-chat { background: rgba(16, 185, 129, 0.2); color: var(--emerald); border: 1px solid rgba(16, 185, 129, 0.4); }
    .badge-system { background: rgba(245, 158, 11, 0.2); color: var(--amber); border: 1px solid rgba(245, 158, 11, 0.4); }

    .status-completed { color: var(--emerald); font-weight: 700; }
    .status-failed { color: var(--crimson); font-weight: 700; }

    .query-text {
      font-size: 15px;
      font-weight: 600;
      color: #fff;
    }
    .details-box {
      background: rgba(0, 0, 0, 0.35);
      border-left: 3px solid var(--cyan);
      padding: 10px 14px;
      border-radius: 4px;
      font-size: 13px;
      color: #cbd5e1;
      line-height: 1.5;
    }
    .task-footer {
      display: flex;
      justify-content: space-between;
      align-items: center;
      font-size: 11px;
      color: var(--text-muted);
      font-family: 'JetBrains Mono', monospace;
    }
    .latency-pill {
      background: rgba(255, 255, 255, 0.08);
      padding: 2px 8px;
      border-radius: 10px;
      color: var(--cyan);
    }
  </style>
</head>
<body>
  <div class="container">
    <header>
      <div class="brand">
        <div class="reactor-icon">⚡</div>
        <div>
          <h1>E.D.I.T.H. MISSION CONTROL</h1>
          <p>Tactical Executive Telemetry, Voice Synthesis & Visual Supervision</p>
        </div>
      </div>
      <div class="system-status">
        <span class="dot"></span>
        <span>FLEET TELEMETRY: ACTIVE (3s)</span>
        <span style="color: var(--cyan); margin-left: 8px;">CHAIRMAN: VIKASH</span>
      </div>
    </header>

    <div class="fleet-grid">
      <div class="fleet-card">
        <div class="fleet-title"><span>ProjectNexus VPS</span><span style="color: var(--emerald);">ONLINE</span></div>
        <div class="fleet-val" id="vps-val">100.120.229.126</div>
        <div class="fleet-sub" id="vps-sub">Tailscale Mesh • Verified</div>
      </div>
      <div class="fleet-card">
        <div class="fleet-title"><span>Coolify Cloud Fleet</span><span style="color: var(--cyan);">ACTIVE</span></div>
        <div class="fleet-val" id="coolify-val">13 / 20 Active</div>
        <div class="fleet-sub">0 Pending • Viktron AI Ingest</div>
      </div>
      <div class="fleet-card">
        <div class="fleet-title"><span>Thor RTX 4090 AI Engine</span><span style="color: var(--purple);">ACTIVE</span></div>
        <div class="fleet-val" id="thor-val">Qwen Coder</div>
        <div class="fleet-sub">Piper TTS ~35ms • Sub-second Voice</div>
      </div>
      <div class="fleet-card">
        <div class="fleet-title"><span>Face Vault Intelligence</span><span style="color: var(--amber);">ACTIVE</span></div>
        <div class="fleet-val" id="face-val">Vikash Enrolled</div>
        <div class="fleet-sub">Haar Cascade + LBPH Tier 3</div>
      </div>
    </div>

    <div class="console-card">
      <div class="console-header">
        <h2>⚡ DIRECT EDITH COMMAND & VOICE CONSOLE</h2>
        <span style="font-size: 12px; color: var(--text-muted); font-family: 'JetBrains Mono', monospace;">Direct /v1/chat/completions</span>
      </div>
      <div class="quick-prompts">
        <button class="prompt-btn" onclick="sendPrompt('Hey can you hear me')">🎙️ "Hey can you hear me"</button>
        <button class="prompt-btn" onclick="sendPrompt('Edith check what was the last deployment in VPS')">🚀 "Check VPS Deployment"</button>
        <button class="prompt-btn" onclick="sendPrompt('What is the login for Vikram AI')">🔐 "Login for Vikram AI"</button>
        <button class="prompt-btn" onclick="sendPrompt('Ping ProjectNexus VPS')">📡 "Ping VPS"</button>
        <button class="prompt-btn" onclick="sendPrompt('Thor GPU status')">⚡ "Thor GPU Status"</button>
      </div>
      <div class="input-row">
        <input type="text" id="commandInput" class="cmd-input" placeholder="Type a directive for EDITH (e.g., 'Check Coolify status', 'What is the login for Vikram AI')..." onkeydown="if(event.key==='Enter') executeCommand()">
        <button class="exec-btn" id="execBtn" onclick="executeCommand()">
          <span>EXECUTE</span> ⚡
        </button>
      </div>
      <div class="console-output" id="consoleOutput">
        <div style="display: flex; justify-content: space-between; align-items: center; margin-bottom: 6px;">
          <span style="font-size: 11px; font-weight: 700; color: var(--cyan); font-family: 'JetBrains Mono', monospace;" id="outputMeta">EDITH RESPONSE</span>
          <span class="latency-pill" id="outputLatency">--</span>
        </div>
        <div class="console-output-text" id="outputText"></div>
        <audio id="outputAudio" class="console-audio" controls autoplay style="display: none;"></audio>
      </div>
    </div>

    <div class="controls-bar">
      <div class="filter-pills">
        <button class="pill active" onclick="setFilter(event, 'all')">All Directives</button>
        <button class="pill" onclick="setFilter(event, 'devops')">🚀 DevOps & Coolify</button>
        <button class="pill" onclick="setFilter(event, 'chat')">💬 Spoken QA & Voice</button>
        <button class="pill" onclick="setFilter(event, 'vision')">👁️ Vision & Faces</button>
        <button class="pill" onclick="setFilter(event, 'raw')">📋 Raw Stream</button>
      </div>
      <div style="display: flex; gap: 10px; align-items: center;">
        <button class="prune-btn" onclick="pruneAmbientNoise()">🧹 Prune Empty Ambient</button>
        <input type="text" id="searchInput" class="search-box" placeholder="Search tasks..." oninput="renderEvents()">
      </div>
    </div>

    <div class="task-stream" id="taskStream">
      <div style="text-align: center; color: var(--text-muted); padding: 40px;">Connecting to Thor telemetry pipeline...</div>
    </div>
  </div>

  <script>
    let allEvents = [];
    let currentFilter = 'all';

    function setFilter(e, filter) {
      currentFilter = filter;
      document.querySelectorAll('.pill').forEach(b => b.classList.remove('active'));
      if (e && e.target) e.target.classList.add('active');
      fetchAuditData();
    }

    function timeAgo(ts) {
      const seconds = Math.floor((Date.now() / 1000) - ts);
      if (seconds < 5) return 'Just now';
      if (seconds < 60) return `${seconds}s ago`;
      const minutes = Math.floor(seconds / 60);
      if (minutes < 60) return `${minutes}m ago`;
      const hours = Math.floor(minutes / 60);
      return `${hours}h ago`;
    }

    function getBadgeClass(action) {
      if (action.includes('cli') || action.includes('process') || action.includes('container') || action.includes('service') || action.includes('resource') || action.includes('vps')) return 'badge-cli';
      if (action.includes('vision') || action.includes('face')) return 'badge-vision';
      if (action.includes('coolify') || action.includes('deploy')) return 'badge-devops';
      if (action.includes('chat') || action.includes('portal') || action.includes('link')) return 'badge-chat';
      return 'badge-system';
    }

    function renderEvents() {
      const query = (document.getElementById('searchInput').value || '').toLowerCase();
      const container = document.getElementById('taskStream');

      let filtered = allEvents.filter(ev => {
        const d = ev.data || {};
        const act = (d.action || '').toLowerCase();
        const qry = (d.query || '').toLowerCase();
        const det = (d.details || '').toLowerCase();
        const matchesSearch = !query || qry.includes(query) || det.includes(query) || act.includes(query);
        return matchesSearch;
      });

      if (!filtered.length) {
        container.innerHTML = '<div style="text-align: center; color: var(--text-muted); padding: 40px;">No audit events matching criteria.</div>';
        return;
      }

      container.innerHTML = filtered.map(ev => {
        const d = ev.data || {};
        const isCompleted = d.status === 'completed';
        const actionDisplay = (d.action || 'Task').replace(/_/g, ' ').toUpperCase();
        const durationSec = ((d.duration_ms || 0) / 1000).toFixed(2);

        return `
          <div class="task-card">
            <div class="task-header">
              <span class="badge ${getBadgeClass(d.action || '')}">${actionDisplay}</span>
              <span class="${isCompleted ? 'status-completed' : 'status-failed'}">${(d.status || 'DONE').toUpperCase()}</span>
            </div>
            <div class="query-text">"${d.query || 'Directive received'}"</div>
            <div class="details-box">${d.details || 'Task execution nominal.'}</div>
            <div class="task-footer">
              <span>${timeAgo(ev.ts)} • Target: ${d.target || 'thor-cluster'}</span>
              <span class="latency-pill">⚡ ${d.duration_ms || 0}ms (${durationSec}s)</span>
            </div>
          </div>
        `;
      }).join('');
    }

    async function fetchAuditData() {
      try {
        let url = '/api/audit?limit=80';
        if (currentFilter === 'devops') url += '&category=devops';
        else if (currentFilter === 'chat') url += '&category=chat';
        else if (currentFilter === 'vision') url += '&category=vision';
        else if (currentFilter === 'raw') url += '&filter_ambient=false';

        const res = await fetch(url);
        const data = await res.json();
        if (data.status === 'ok') {
          allEvents = data.events || [];
          renderEvents();
        }
      } catch (err) {
        console.error('Audit fetch error:', err);
      }
    }

    function sendPrompt(text) {
      document.getElementById('commandInput').value = text;
      executeCommand();
    }

    async function executeCommand() {
      const input = document.getElementById('commandInput');
      const text = input.value.trim();
      if (!text) return;

      const btn = document.getElementById('execBtn');
      const outBox = document.getElementById('consoleOutput');
      const outText = document.getElementById('outputText');
      const outLatency = document.getElementById('outputLatency');
      const outAudio = document.getElementById('outputAudio');

      btn.disabled = true;
      btn.innerHTML = '<span>RUNNING...</span>';
      outBox.style.display = 'block';
      outText.textContent = 'Executing tactical directive on Thor...';
      outLatency.textContent = '...';
      outAudio.style.display = 'none';

      const t0 = performance.now();
      try {
        const resp = await fetch('/v1/chat/completions', {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({
            messages: [{ role: 'user', content: text }],
            return_audio: true
          })
        });

        const dt = Math.round(performance.now() - t0);
        const data = await resp.json();
        const content = (data.choices && data.choices[0] && data.choices[0].message && data.choices[0].message.content) || 'No response returned.';

        outText.textContent = content;
        outLatency.textContent = `⚡ ${dt}ms`;

        if (data.audio_base64) {
          outAudio.src = 'data:audio/wav;base64,' + data.audio_base64;
          outAudio.style.display = 'block';
          outAudio.play().catch(e => console.log('Audio autoplay prevented:', e));
        }

        setTimeout(fetchAuditData, 800);
      } catch (err) {
        outText.textContent = 'Error executing command: ' + err;
        outLatency.textContent = 'FAILED';
      } finally {
        btn.disabled = false;
        btn.innerHTML = '<span>EXECUTE</span> ⚡';
      }
    }

    async function pruneAmbientNoise() {
      if (!confirm('Prune empty 0-object background camera frames from audit log?')) return;
      try {
        const res = await fetch('/api/audit/prune', { method: 'POST' });
        const d = await res.json();
        alert('Pruned ' + (d.pruned || 0) + ' empty background frames.');
        fetchAuditData();
      } catch (err) {
        alert('Prune error: ' + err);
      }
    }

    fetchAuditData();
    setInterval(fetchAuditData, 3000);
  </script>
</body>
</html>
"""

    return HTMLResponse(content=html_content)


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

        # Cache latest ambient camera frame for Chairman Executive & Face Intelligence
        if ce and hasattr(ce, "set_latest_camera_frame"):
            ce.set_latest_camera_frame(image_cv)

        h, w = image_cv.shape[:2]
        process_start = time.time()

        # Grounding is opt-in: the client must ask for it by route AND supply a
        # prompt. Everything else — including the continuous stream — is YOLO.
        wants_grounding = (req.route == "locate-grounding"
                           and req.prompt is not None
                           and req.prompt.strip() != "")

        relations = []
        if req.route == "relate-graph":
            detections, relations, annotated, latency, model_used = run_relate_anything(
                image_cv, top_k=req.top_k
            )
            route_taken = "relate-graph"
        elif wants_grounding:
            detections, annotated, latency, model_used = run_locate_anything(
                image_cv, req.prompt.strip()
            )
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

        if relations:
            # RAM often emits the same pair under several predicates, so dedupe
            # on the spoken phrase rather than the raw triplet.
            # Relations whose other side YOLO could not name read "person
            # leaning on object", which tells the wearer nothing. Prefer pairs
            # where both sides are named, keeping RAM's confidence order within
            # each group.
            ranked = sorted(
                relations,
                key=lambda r: (r["subject_label"] == "object") + (r["object_label"] == "object"),
            )
            phrases, seen = [], set()
            for r in ranked:
                phrase = f"{r['subject_label']} {r['predicate']} {r['object_label']}"
                if phrase not in seen:
                    seen.add(phrase)
                    phrases.append(phrase)
                if len(phrases) == 3:
                    break
            vault_item = {"scene_summary": "; ".join(phrases)}

        # Record vision analysis in Chairman audit log ONLY when objects or prompt present
        if ce and (len(detections) > 0 or req.prompt):
            det_summary = ", ".join([f"{d.get('class_name')} ({d.get('confidence',0):.2f})" for d in detections[:4]]) if detections else "no objects"
            ce.record_audit(
                action="vision_analyze",
                target=route_taken or "ambient",
                status="completed",
                query=req.prompt or f"camera frame ({route_taken})",
                details=f"Detected {len(detections)} objects: {det_summary}",
                duration_ms=int(latency)
            )

        return {
            "detections": detections,
            "relations": relations,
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

@app.post("/v1/vision/face/identify")
async def identify_face_endpoint(req: FaceIdentifyRequest):
    """
    Tier 3: Deep Semantic Facial Intelligence.
    Proxies to isolated Thor DeepFace Service (port 5082).
    """
    try:
        b64 = req.image_base64
        if not b64 and ce and hasattr(ce, "get_latest_camera_frame"):
            frame = ce.get_latest_camera_frame()
            if frame is not None:
                _, buf = cv2.imencode(".jpg", frame, [cv2.IMWRITE_JPEG_QUALITY, 85])
                b64 = base64.b64encode(buf).decode("utf-8")

        if not b64:
            raise HTTPException(status_code=400, detail="No visual frame provided and no ambient camera frame cached.")

        import httpx
        async with httpx.AsyncClient(timeout=10.0) as client:
            resp = await client.post(f"{FACE_SERVICE_URL}/identify", json={"image_base64": b64, "top_k": req.top_k})
            if resp.status_code == 200:
                res = resp.json()
                if ce and hasattr(ce, "record_audit"):
                    ce.record_audit(
                        action="face_identification",
                        target="face_vault",
                        status="completed",
                        query="API /v1/vision/face/identify",
                        details=res.get("spoken_narrative", ""),
                        duration_ms=res.get("duration_ms", 100)
                    )
                return JSONResponse(content=res)
            else:
                raise HTTPException(status_code=resp.status_code, detail=resp.text)
    except HTTPException:
        raise
    except Exception as ex:
        logger.error(f"Face identify error: {ex}", exc_info=True)
        raise HTTPException(status_code=500, detail=str(ex))

@app.post("/v1/vision/face/enroll")
async def enroll_face_endpoint(req: FaceEnrollRequest):
    """
    Enrolls a VIP identity into Thor Face Vault (/home/vikash191/face_db).
    """
    try:
        import httpx
        async with httpx.AsyncClient(timeout=10.0) as client:
            resp = await client.post(f"{FACE_SERVICE_URL}/enroll", json={"name": req.name, "image_base64": req.image_base64})
            if resp.status_code == 200:
                res = resp.json()
                if ce and hasattr(ce, "record_audit"):
                    ce.record_audit(
                        action="face_enrollment",
                        target=f"face_vault:{req.name}",
                        status="completed",
                        query="API /v1/vision/face/enroll",
                        details=res.get("message", ""),
                        duration_ms=25
                    )
                return JSONResponse(content=res)
            else:
                raise HTTPException(status_code=resp.status_code, detail=resp.text)
    except HTTPException:
        raise
    except Exception as ex:
        logger.error(f"Face enroll error: {ex}", exc_info=True)
        raise HTTPException(status_code=500, detail=str(ex))

@app.get("/v1/vision/face/database")
async def list_face_database():
    """
    Lists enrolled identities and photo counts in Thor Face Vault.
    """
    try:
        import httpx
        async with httpx.AsyncClient(timeout=5.0) as client:
            resp = await client.get(f"{FACE_SERVICE_URL}/database")
            if resp.status_code == 200:
                return JSONResponse(content=resp.json())
            else:
                return JSONResponse(content={"identities": [], "count": 0})
    except Exception as ex:
        logger.error(f"Face database query error: {ex}")
        return JSONResponse(content={"identities": [], "count": 0})

def clean_speech_output(text: str) -> str:
    """
    Cleans raw LLM outputs to produce natural, spoken conversational responses.
    Strips robotic signatures, status blocks, markdown formatting, and canned delegation boilerplate.
    """
    if not text:
        return ""
    import re
    cleaned = re.sub(r'```.*?```', '', text, flags=re.DOTALL)
    cleaned = re.sub(r'[*#_`~]', '', cleaned)
    cleaned = re.sub(r'\s*\([^\)]*EDITH[^\)]*\)', '', cleaned, flags=re.IGNORECASE)
    cleaned = re.sub(r'\s*\(EDITH[^\)]*\)', '', cleaned, flags=re.IGNORECASE)
    filtered_lines = []
    for line in cleaned.splitlines():
        line_strip = line.strip()
        if not line_strip:
            continue
        lower_line = line_strip.lower()
        if any(lower_line.startswith(prefix) for prefix in [
            "status:", "systems:", "location:", "role:", "telemetry:", "target:",
            "core fleet:", "tactical status:", "system status:", "fleet status:"
        ]):
            continue
        filtered_lines.append(line_strip)
    cleaned = " ".join(filtered_lines).strip()
    cleaned = re.sub(r'Chairman,\s*I\'?m delegating [^.]+ to Agent Zero for immediate execution\.\s*I\'?ll provide a tactical summary[^.]*\.?', '', cleaned, flags=re.IGNORECASE).strip()
    cleaned = re.sub(r'\s+', ' ', cleaned).strip()
    return cleaned

@app.get("/v1/edith/events")
async def edith_events(limit: int = 20):
    """Changes the background monitor noticed on Thor and the VPS (container crashes, services down)."""
    return {"summary": ea.monitor_summary() if ea else "agent unavailable", "events": list(ea.EVENTS)[-limit:] if ea else []}

@app.post("/v1/chat/completions")
async def chat_completions(payload: Dict[str, Any]):
    """
    Multimodal chat & Executive DevOps endpoint (EDITH ↔ Thor Qwen LLM ↔ Coolify ↔ Viktron AI).
    Integrates vision telemetry + Qwen LLM reasoning + Coolify actions + Viktron AI observability + TTS audio.
    """
    try:
        messages = payload.get("messages", [])
        return_audio = payload.get("return_audio", False)
        max_tokens = max(payload.get("max_tokens", 350), 300)
        temperature = payload.get("temperature", 0.7)

        logger.info(f"Chat request: messages={len(messages)}")

        # Check if an image is attached to the request or inside messages
        chat_frame = None
        if payload.get("image_base64"):
            try:
                raw_bytes = base64.b64decode(payload["image_base64"])
                chat_frame = cv2.imdecode(np.frombuffer(raw_bytes, dtype=np.uint8), cv2.IMREAD_COLOR)
            except Exception:
                pass

        # Format messages for Ollama / LLM
        clean_messages = []
        for m in messages:
            role = m.get("role", "user")
            content = m.get("content", "")
            if isinstance(content, list):
                text_parts = []
                for part in content:
                    if isinstance(part, dict):
                        if part.get("type") == "text":
                            text_parts.append(part.get("text", ""))
                        elif part.get("type") == "image_url" and chat_frame is None:
                            url_val = part.get("image_url", {}).get("url", "")
                            if "base64," in url_val:
                                b64 = url_val.split("base64,")[1]
                                try:
                                    raw_b = base64.b64decode(b64)
                                    chat_frame = cv2.imdecode(np.frombuffer(raw_b, dtype=np.uint8), cv2.IMREAD_COLOR)
                                except Exception:
                                    pass
                clean_messages.append({"role": role, "content": " ".join(text_parts)})
            else:
                clean_messages.append({"role": role, "content": str(content)})

        # Check for Chairman action intent (Face ID, Coolify deploy/restart/list, DevOps test, Thor status, Git)
        latest_user_text = ""
        for m in reversed(clean_messages):
            if m.get("role") == "user":
                latest_user_text = m.get("content", "").strip()
                break

        response_text = ""
        action_taken = False
        t_start = time.time()

        if ea and latest_user_text:
            confirmed = await asyncio.to_thread(ea.handle_confirmation, latest_user_text)
            if confirmed:
                action_taken = True
                response_text = clean_speech_output(confirmed)
                logger.info(f"[AGENT] Confirmation handled: {response_text[:120]}")

        if ce and latest_user_text and not action_taken and not (ea and ea.is_task(latest_user_text)):
            is_action, action_type, action_summary = ce.execute_chairman_intent(latest_user_text, current_frame=chat_frame, history=clean_messages)
            if is_action:
                action_taken = True
                response_text = clean_speech_output(action_summary)
                logger.info(f"[CHAIRMAN] Executed action: {action_type} -> {response_text}")

        if not action_taken:
            # Consolidate all system messages into a single system message at index 0
            system_prompt = ce.CHAIRMAN_SYSTEM_PROMPT if (ce and hasattr(ce, "CHAIRMAN_SYSTEM_PROMPT")) else "You are Edith, an intelligent and friendly AI coworker for Vikash. Respond concisely in 1-2 spoken sentences."
            dialog_messages = []
            for m in clean_messages:
                if m.get("role") != "system":
                    dialog_messages.append(m)

            grounded = bool(ce and any(ce.is_infra_question(m.get("content", "")) for m in dialog_messages[-4:]))
            if grounded:
                snapshot = await asyncio.to_thread(ce.live_snapshot)
                system_prompt += f"\n\n{ce.GROUNDING_RULES}\n\nLIVE DATA:\n{snapshot}"
                logger.info(f"[CHAIRMAN] Grounded free-form answer with live snapshot ({len(snapshot)} chars)")

            final_messages = [{"role": "system", "content": system_prompt}] + dialog_messages

            import httpx

            # Instant reflex for audio/mic checks
            lower_text = latest_user_text.lower().strip("?!. ")
            if any(phrase in lower_text for phrase in ["can you hear me", "do you hear me", "hear me", "are you there", "are you online"]):
                response_text = "Yes Vikash, I can hear you. What are we working on?"

            if not response_text and ea and ea.wants_agent(latest_user_text):
                t_agent = time.time()
                answer, trace = await asyncio.to_thread(ea.run_agent, dialog_messages)
                response_text = clean_speech_output(answer)
                logger.info(f"[AGENT] {len(trace)} tool calls in {time.time() - t_agent:.1f}s -> {response_text[:120]}")
                if ce:
                    ce.record_audit("agent_task", "thor+vps", "completed", latest_user_text,
                                    json.dumps(trace)[:900], int((time.time() - t_agent) * 1000))

            if not response_text:
                # 1. Primary: Fast resident model on Ollama (qwen3-coder:latest, ~800ms, non-thinking)
                try:
                    async with httpx.AsyncClient(timeout=20.0) as client:
                        resp = await client.post(
                            "http://127.0.0.1:11434/v1/chat/completions",
                            json={
                                "model": "qwen3-coder:latest",
                                "messages": final_messages,
                                "max_tokens": 220 if grounded else 120,
                                "temperature": 0.2 if grounded else 0.3
                            }
                        )
                        if resp.status_code == 200:
                            data = resp.json()
                            msg = data.get("choices", [{}])[0].get("message", {})
                            content = msg.get("content", "").strip()
                            if content:
                                response_text = clean_speech_output(content)
                except Exception as ex:
                    logger.warning(f"Fast Ollama qwen3-coder call failed: {ex}")

            # 2. Fallback: LiteLLM proxy on 4000
            if not response_text:
                try:
                    async with httpx.AsyncClient(timeout=25.0) as client:
                        resp = await client.post(
                            "http://127.0.0.1:4000/v1/chat/completions",
                            headers={"Authorization": "Bearer sk-thor-e5e8512bbff3249d8bfc4e0716e67265"},
                            json={
                                "model": "thor-qwen3-coder",
                                "messages": final_messages,
                                "max_tokens": 220 if grounded else 120,
                                "temperature": 0.2 if grounded else 0.3
                            }
                        )
                        if resp.status_code == 200:
                            data = resp.json()
                            msg = data.get("choices", [{}])[0].get("message", {})
                            content = msg.get("content", "").strip()
                            if content:
                                response_text = clean_speech_output(content)
                except Exception as ex:
                    logger.warning(f"LiteLLM fallback failed: {ex}")

            if not response_text:
                response_text = "Vikash, my language model did not answer in time, so I have nothing reliable to tell you. Ask again in a moment."

            response_text = clean_speech_output(response_text)

            # Audit conversational query to Viktron AI
            if ce and latest_user_text:
                duration_ms = int((time.time() - t_start) * 1000)
                ce.record_audit(
                    action="chat_completion",
                    target="qwen_llm",
                    status="completed",
                    query=latest_user_text,
                    details=response_text,
                    duration_ms=duration_ms
                )

        # Audio synthesis if requested
        audio_b64 = None
        if return_audio:
            try:
                import httpx
                async with httpx.AsyncClient(timeout=4.0) as client:
                    # Try Piper first (fast, ~35ms)
                    piper_resp = await client.post("http://127.0.0.1:8189/tts", data={"text": response_text})
                    if piper_resp.status_code == 200 and len(piper_resp.content) > 100:
                        audio_b64 = base64.b64encode(piper_resp.content).decode("utf-8")
                    else:
                        # Fall back to Qwen-TTS cloned voice on 8200
                        tts_resp = await client.post("http://127.0.0.1:8200/tts", data={"text": response_text})
                        if tts_resp.status_code == 200:
                            audio_b64 = base64.b64encode(tts_resp.content).decode("utf-8")
            except Exception as e:
                logger.warning(f"Audio synthesis error: {e}")

        return {
            "choices": [{
                "message": {
                    "content": response_text
                }
            }],
            "audio_base64": audio_b64
        }
    except Exception as e:
        logger.error(f"Chat error: {e}", exc_info=True)
        raise HTTPException(status_code=500, detail=str(e))

@app.post("/tts")
@app.post("/v1/audio/speech")
async def tts_proxy_endpoint(request: Request):
    """
    Public TTS synthesis endpoint for EDITH smart glasses.
    Works anywhere in the world via https://vision.viktronconsulting.com/tts.
    """
    try:
        text = ""
        content_type = request.headers.get("content-type", "")
        if "application/json" in content_type:
            body = await request.json()
            text = body.get("text") or body.get("input", "")
        else:
            try:
                form = await request.form()
                text = form.get("text", "")
            except Exception:
                raw_bytes = await request.body()
                text = raw_bytes.decode("utf-8", errors="ignore")
                if text.startswith("text="):
                    import urllib.parse
                    text = urllib.parse.unquote_plus(text[5:])

        if not text.strip():
            raise HTTPException(status_code=400, detail="Missing text for speech synthesis")

        import httpx
        async with httpx.AsyncClient(timeout=6.0) as client:
            # 1. Try Piper on 8189 (sub-second synthesis)
            try:
                p_resp = await client.post("http://127.0.0.1:8189/tts", data={"text": text.strip()})
                if p_resp.status_code == 200 and len(p_resp.content) > 100:
                    return Response(content=p_resp.content, media_type="audio/wav")
            except Exception:
                pass

            # 2. Try Qwen3-TTS on 8200
            try:
                q_resp = await client.post("http://127.0.0.1:8200/tts", data={"text": text.strip()})
                if q_resp.status_code == 200 and len(q_resp.content) > 100:
                    return Response(content=q_resp.content, media_type="audio/wav")
            except Exception:
                pass

        raise HTTPException(status_code=502, detail="Thor TTS servers unavailable")
    except HTTPException:
        raise
    except Exception as ex:
        logger.error(f"TTS endpoint error: {ex}", exc_info=True)
        raise HTTPException(status_code=500, detail=str(ex))

LIVEPORTRAIT_URL = os.getenv("LIVEPORTRAIT_URL", "http://127.0.0.1:5083")


@app.post("/v1/avatar/speak")
async def avatar_speak_endpoint(request: Request):
    """
    Chained TTS + LivePortrait endpoint.
    Input:  JSON {"text": "Hello, Vikash"} or form data text=...
    Output: JSON {
      "audio_base64": "<WAV>",
      "frames": ["<JPEG b64>", ...],
      "frame_count": N,
      "fps": 25
    }

    The iPhone plays the audio and renders each JPEG frame at 25 FPS
    to produce a perfectly lip-synced animated avatar.
    """
    try:
        text = ""
        content_type = request.headers.get("content-type", "")
        if "application/json" in content_type:
            body = await request.json()
            text = body.get("text") or body.get("input", "")
        else:
            try:
                form = await request.form()
                text = form.get("text", "")
            except Exception:
                raw_bytes = await request.body()
                text = raw_bytes.decode("utf-8", errors="ignore")

        if not text.strip():
            raise HTTPException(status_code=400, detail="Missing text for avatar speech")

        import httpx
        import base64 as b64mod

        audio_wav = None

        # 1. Synthesize TTS audio (Piper -> Qwen3 fallback)
        async with httpx.AsyncClient(timeout=8.0) as client:
            for tts_url in ["http://127.0.0.1:8189/tts", "http://127.0.0.1:8200/tts"]:
                try:
                    tts_resp = await client.post(tts_url, data={"text": text.strip()})
                    if tts_resp.status_code == 200 and len(tts_resp.content) > 100:
                        audio_wav = tts_resp.content
                        break
                except Exception:
                    continue

        if not audio_wav:
            raise HTTPException(status_code=502, detail="TTS synthesis failed on all engines")

        # 2. Send audio to LivePortrait server for animation
        frames_b64 = []
        try:
            async with httpx.AsyncClient(timeout=15.0) as client:
                lp_resp = await client.post(
                    f"{LIVEPORTRAIT_URL}/v1/avatar/frames",
                    json={"audio_base64": b64mod.b64encode(audio_wav).decode("ascii")},
                    headers={"Content-Type": "application/json"},
                )
                if lp_resp.status_code == 200:
                    lp_data = lp_resp.json()
                    frames_b64 = lp_data.get("frames", [])
        except Exception as lp_err:
            logger.warning(f"LivePortrait animation unavailable: {lp_err}")
            # Return audio-only if LivePortrait is down

        audio_b64 = b64mod.b64encode(audio_wav).decode("ascii")

        return JSONResponse({
            "ok": True,
            "audio_base64": audio_b64,
            "audio_size_bytes": len(audio_wav),
            "frames": frames_b64,
            "frame_count": len(frames_b64),
            "fps": 25,
        })

    except HTTPException:
        raise
    except Exception as ex:
        logger.error(f"Avatar speak endpoint error: {ex}", exc_info=True)
        raise HTTPException(status_code=500, detail=str(ex))


if __name__ == "__main__":
    logger.info("=" * 80)
    logger.info("🚀 Vision Supervision Server (YOLO only, on-demand lazy load)")
    logger.info("   Port: 5081")
    logger.info(f"   YOLO available: {YOLO_AVAILABLE}")
    logger.info(f"   Device: {models.device}")
    logger.info("   Reasoning: Route to Agent Zero (CEO) for Qwen/LLM analysis")
    logger.info("=" * 80)
    uvicorn.run(app, host="0.0.0.0", port=5081, log_level="info")
