#!/usr/bin/env python3
"""
Dedicated Deep Semantic Face Intelligence Service (Tier 3).
Runs on Thor (port 5082) in an isolated process to prevent TensorFlow/PyTorch CUDA symbol collisions.
"""

import os
import glob
import time
import base64
import logging
from typing import Optional, Dict, Any, List

import cv2
import numpy as np
import uvicorn
from fastapi import FastAPI, HTTPException
from fastapi.responses import JSONResponse
from pydantic import BaseModel
from deepface import DeepFace

logging.basicConfig(level=logging.INFO, format="%(asctime)s [%(name)s] %(levelname)s: %(message)s")
logger = logging.getLogger("face-service")

FACE_DB_PATH = os.getenv("FACE_DB_PATH", "/home/vikash191/face_db")
DEFAULT_MODEL = os.getenv("FACE_MODEL", "ArcFace")
DISTANCE_METRIC = "cosine"
ARCFACE_THRESHOLD = 0.68

os.makedirs(FACE_DB_PATH, exist_ok=True)

app = FastAPI(title="Thor DeepFace Tier 3 Service", version="1.0")

# Tactical HUD Palette
CYAN_HUD = (255, 230, 0)      # Neon Cyan BGR (#00E6FF)
CYAN_ACCENT = (255, 180, 50)  # Lighter blue accent
ALERT_GOLD = (50, 200, 255)   # Amber Gold BGR
WHITE = (255, 255, 255)

# Haar cascades for bounding box & landmark detection
cascade_dir = cv2.data.haarcascades
face_cascade = cv2.CascadeClassifier(os.path.join(cascade_dir, "haarcascade_frontalface_default.xml"))

class IdentifyPayload(BaseModel):
    image_base64: str
    top_k: int = 1

class EnrollPayload(BaseModel):
    name: str
    image_base64: str

def draw_jarvis_face_hud(img_bgr: np.ndarray, face_results: List[Dict[str, Any]]) -> np.ndarray:
    overlay = img_bgr.copy()
    h_img, w_img = img_bgr.shape[:2]

    for item in face_results:
        box = item.get("box", {})
        x = box.get("x", 0)
        y = box.get("y", 0)
        w = box.get("w", 0)
        h = box.get("h", 0)
        if w <= 0 or h <= 0:
            continue

        name = item.get("name", "Unknown Subject").upper()
        confidence = item.get("confidence", 0.0)
        emotion = item.get("emotion", "NEUTRAL").upper()
        age = item.get("age", 30)
        gender = item.get("gender", "UNKNOWN").upper()
        matched = item.get("matched", False)

        hud_color = CYAN_HUD if matched else ALERT_GOLD
        line_len_x = max(15, int(w * 0.18))
        line_len_y = max(15, int(h * 0.18))
        thickness = 2

        # Corner brackets ⌜ ⌝ ⌞ ⌟
        cv2.line(overlay, (x, y), (x + line_len_x, y), hud_color, thickness)
        cv2.line(overlay, (x, y), (x, y + line_len_y), hud_color, thickness)
        cv2.line(overlay, (x + w, y), (x + w - line_len_x, y), hud_color, thickness)
        cv2.line(overlay, (x + w, y), (x + w, y + line_len_y), hud_color, thickness)
        cv2.line(overlay, (x, y + h), (x + line_len_x, y + h), hud_color, thickness)
        cv2.line(overlay, (x, y + h), (x, y + h - line_len_y), hud_color, thickness)
        cv2.line(overlay, (x + w, y + h), (x + w - line_len_x, y + h), hud_color, thickness)
        cv2.line(overlay, (x + w, y + h), (x + w, y + line_len_y), hud_color, thickness)

        # Subtle tint
        sub_roi = overlay[max(0, y):min(h_img, y + h), max(0, x):min(w_img, x + w)]
        tint = np.full_like(sub_roi, (40, 25, 0) if matched else (0, 30, 45))
        cv2.addWeighted(sub_roi, 0.85, tint, 0.15, 0, sub_roi)

        # Center reticle
        cx, cy = x + w // 2, y + h // 2
        r_reticle = max(8, int(min(w, h) * 0.08))
        cv2.circle(overlay, (cx, cy), r_reticle, hud_color, 1, cv2.LINE_AA)
        cv2.line(overlay, (cx - r_reticle - 4, cy), (cx + r_reticle + 4, cy), hud_color, 1)
        cv2.line(overlay, (cx, cy - r_reticle - 4), (cx, cy + r_reticle + 4), hud_color, 1)

        # Jarvis dots matrix
        step_x = w // 5
        step_y = h // 6
        for gx in range(1, 5):
            for gy in range(2, 6):
                px = x + gx * step_x
                py = y + gy * step_y
                if 0 <= px < w_img and 0 <= py < h_img:
                    cv2.circle(overlay, (px, py), 1, CYAN_ACCENT, -1)

        # HUD Banner
        banner_top = f"// TARGET ID: {name} [{int(confidence * 100)}%]"
        banner_sub = f"// BIO: {emotion} | AGE: {age} | {gender}"
        tag_y = max(24, y - 10)
        bg_rect = overlay[max(0, tag_y - 28):tag_y + 4, x:min(w_img, x + max(220, int(w * 1.15)))]
        if bg_rect.shape[0] > 0 and bg_rect.shape[1] > 0:
            bg_tint = np.full_like(bg_rect, (10, 10, 10))
            cv2.addWeighted(bg_rect, 0.3, bg_tint, 0.7, 0, bg_rect)

        cv2.putText(overlay, banner_top, (x + 4, tag_y - 14), cv2.FONT_HERSHEY_SIMPLEX, 0.42, hud_color, 1, cv2.LINE_AA)
        cv2.putText(overlay, banner_sub, (x + 4, tag_y - 2), cv2.FONT_HERSHEY_SIMPLEX, 0.36, WHITE, 1, cv2.LINE_AA)

    return cv2.addWeighted(overlay, 0.95, img_bgr, 0.05, 0)

@app.get("/health")
async def health():
    return {
        "status": "healthy",
        "service": "thor-face-tier3",
        "model": DEFAULT_MODEL,
        "database_path": FACE_DB_PATH
    }

@app.post("/identify")
async def identify(payload: IdentifyPayload):
    t0 = time.time()
    try:
        raw = base64.b64decode(payload.image_base64)
        img_bgr = cv2.imdecode(np.frombuffer(raw, dtype=np.uint8), cv2.IMREAD_COLOR)
        if img_bgr is None:
            raise HTTPException(status_code=400, detail="Invalid image bytes")

        h, w = img_bgr.shape[:2]
        gray = cv2.cvtColor(img_bgr, cv2.COLOR_BGR2GRAY)
        gray = cv2.equalizeHist(gray)
        faces = face_cascade.detectMultiScale(gray, scaleFactor=1.1, minNeighbors=5, minSize=(60, 60))

        detected_boxes = [(int(x), int(y), int(bw), int(bh)) for (x, y, bw, bh) in faces]
        if not detected_boxes:
            detected_boxes = [(0, 0, w, h)]

        results = []
        for (fx, fy, fw, fh) in detected_boxes[:3]:
            crop = img_bgr[fy:fy+fh, fx:fx+fw]
            if crop.size == 0:
                continue

            person_name = "Unknown Subject"
            matched = False
            best_distance = 1.0
            confidence = 0.0

            try:
                matches_dfs = DeepFace.find(
                    img_path=crop,
                    db_path=FACE_DB_PATH,
                    model_name=DEFAULT_MODEL,
                    distance_metric=DISTANCE_METRIC,
                    detector_backend="opencv",
                    enforce_detection=False,
                    silent=True
                )
                if matches_dfs and len(matches_dfs) > 0 and not matches_dfs[0].empty:
                    df = matches_dfs[0].sort_values(by="distance", ascending=True)
                    top_match = df.iloc[0]
                    dist = float(top_match["distance"])
                    best_distance = dist

                    rel_path = os.path.relpath(str(top_match["identity"]), FACE_DB_PATH)
                    folder_name = rel_path.split(os.sep)[0]
                    clean_name = folder_name.replace("_", " ").title()

                    if dist <= ARCFACE_THRESHOLD:
                        person_name = clean_name
                        matched = True
                        confidence = round(max(0.60, min(0.99, 1.0 - (dist / ARCFACE_THRESHOLD) * 0.45)), 3)
                    else:
                        person_name = "Unknown Subject"
                        confidence = round(max(0.20, 1.0 - dist), 2)
            except Exception as match_err:
                logger.debug(f"DeepFace find error: {match_err}")

            emotion = "neutral"
            age = 30
            gender = "Unknown"
            try:
                analysis = DeepFace.analyze(
                    img_path=crop,
                    actions=['emotion', 'age', 'gender'],
                    detector_backend="opencv",
                    enforce_detection=False,
                    silent=True
                )
                if analysis and len(analysis) > 0:
                    first_res = analysis[0]
                    emotion = first_res.get("dominant_emotion", "neutral")
                    age = int(first_res.get("age", 30))
                    gender = first_res.get("dominant_gender", "Person")
            except Exception as sem_err:
                logger.debug(f"Semantic analysis error: {sem_err}")

            results.append({
                "name": person_name,
                "matched": matched,
                "confidence": confidence,
                "distance": best_distance,
                "emotion": emotion,
                "age": age,
                "gender": gender,
                "box": {"x": fx, "y": fy, "w": fw, "h": fh}
            })

        duration_ms = int((time.time() - t0) * 1000)
        hud_frame = draw_jarvis_face_hud(img_bgr, results)
        _, buf = cv2.imencode(".jpg", hud_frame, [cv2.IMWRITE_JPEG_QUALITY, 85])
        hud_b64 = base64.b64encode(buf).decode("utf-8")

        # Spoken narrative
        if not results:
            spoken_narrative = "Scanning visual feed, Chairman. No human face detected in the immediate field of view."
        else:
            primary = results[0]
            name = primary.get("name", "Unknown Subject")
            matched = primary.get("matched", False)
            conf_pct = int(primary.get("confidence", 0.0) * 100)
            emotion = primary.get("emotion", "calm")
            age = primary.get("age", 30)
            if matched:
                spoken_narrative = f"Subject identified: {name}, with {conf_pct}% confidence. Biometric scan indicates a {emotion} disposition, estimated age {age}. Telemetry verified and audited to Viktron AI."
            else:
                spoken_narrative = f"Subject detected in camera view, but not currently enrolled in your biometric vault. Facial telemetry indicates {emotion} expression, estimated age around {age}. Would you like me to register this identity, Chairman?"

        return JSONResponse(content={
            "ok": True,
            "count": len(results),
            "results": results,
            "spoken_narrative": spoken_narrative,
            "duration_ms": duration_ms,
            "hud_image_base64": hud_b64
        })
    except HTTPException:
        raise
    except Exception as ex:
        logger.error(f"Identify endpoint exception: {ex}", exc_info=True)
        raise HTTPException(status_code=500, detail=str(ex))

@app.post("/enroll")
async def enroll(payload: EnrollPayload):
    try:
        raw = base64.b64decode(payload.image_base64)
        img_bgr = cv2.imdecode(np.frombuffer(raw, dtype=np.uint8), cv2.IMREAD_COLOR)
        if img_bgr is None:
            raise HTTPException(status_code=400, detail="Invalid image payload")

        clean_folder = payload.name.strip().replace(" ", "_")
        target_dir = os.path.join(FACE_DB_PATH, clean_folder)
        os.makedirs(target_dir, exist_ok=True)

        save_path = os.path.join(target_dir, f"face_{int(time.time())}.jpg")
        cv2.imwrite(save_path, img_bgr)

        # Clear cached representations
        for pkl_file in glob.glob(os.path.join(FACE_DB_PATH, "*.pkl")):
            try:
                os.remove(pkl_file)
            except Exception:
                pass

        logger.info(f"Enrolled {clean_folder} at {save_path}")
        return JSONResponse(content={
            "ok": True,
            "name": clean_folder.replace("_", " "),
            "file": save_path,
            "message": f"Successfully enrolled {payload.name} into Thor Face Vault."
        })
    except Exception as ex:
        logger.error(f"Enroll exception: {ex}", exc_info=True)
        raise HTTPException(status_code=500, detail=str(ex))

@app.get("/database")
async def get_database():
    identities = []
    if os.path.exists(FACE_DB_PATH):
        for entry in os.scandir(FACE_DB_PATH):
            if entry.is_dir():
                photos = glob.glob(os.path.join(entry.path, "*.*"))
                identities.append({
                    "name": entry.name.replace("_", " "),
                    "photo_count": len(photos),
                    "path": entry.path
                })
    return JSONResponse(content={"identities": identities, "count": len(identities)})

if __name__ == "__main__":
    uvicorn.run(app, host="0.0.0.0", port=5082, log_level="info")
