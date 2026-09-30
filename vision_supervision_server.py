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
import logging
import time
from typing import Optional, Dict, List, Tuple, Any
import os

import numpy as np
import cv2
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
    TORCH_AVAILABLE = True
except ImportError:
    TORCH_AVAILABLE = False
    torch = None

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
    conf_threshold: float = 0.4
    top_k: int = 8  # relate-graph only: how many relations to return

@app.get("/health")
async def health_check():
    """Health endpoint returning available models."""
    return {
        "status": "healthy",
        "models": [
            "yolo-ambient" if YOLO_AVAILABLE else None,
            "locate-anything-3b" if (TORCH_AVAILABLE and not models.locate_failed) else None,
        ],
        "yolo_loaded": models.yolo_model is not None,
        "locate_loaded": models.locate_model is not None,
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
    logger.info("🚀 Vision Supervision Server (YOLO only, on-demand lazy load)")
    logger.info("   Port: 5081")
    logger.info(f"   YOLO available: {YOLO_AVAILABLE}")
    logger.info(f"   Device: {models.device}")
    logger.info("   Reasoning: Route to Agent Zero (CEO) for Qwen/LLM analysis")
    logger.info("=" * 80)
    uvicorn.run(app, host="0.0.0.0", port=5081, log_level="info")
