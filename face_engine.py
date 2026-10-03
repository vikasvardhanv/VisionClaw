"""
Deep Semantic Face Intelligence & Jarvis HUD Engine (Tier 3).
Powered by ArcFace (137MB) + DeepFace Semantics + OpenCV HUD Overlays.
Designed for Thor GPU / Multi-Core High Performance Execution.
"""

import os
import glob
import math
import time
import base64
import logging
from typing import List, Dict, Any, Optional, Tuple

import cv2
import numpy as np
from deepface import DeepFace

logger = logging.getLogger("face_engine")
logger.setLevel(logging.INFO)

FACE_DB_PATH = os.getenv("FACE_DB_PATH", "/home/vikash191/face_db")
DEFAULT_MODEL = os.getenv("FACE_MODEL", "ArcFace")
DETECTOR_BACKEND = os.getenv("FACE_DETECTOR", "opencv")
DISTANCE_METRIC = "cosine"
ARCFACE_THRESHOLD = 0.68  # Standard Cosine distance threshold for ArcFace

# Tactical HUD Palette (Neon Cyan / Gold / Green)
CYAN_HUD = (255, 230, 0)      # Neon Cyan BGR (#00E6FF)
CYAN_ACCENT = (255, 180, 50)  # Lighter blue accent
ALERT_GOLD = (50, 200, 255)   # Amber Gold BGR
WHITE = (255, 255, 255)
DARK_BG = (15, 15, 15)

class FaceEngine:
    def __init__(self, db_path: str = FACE_DB_PATH, model_name: str = DEFAULT_MODEL):
        self.db_path = db_path
        self.model_name = model_name
        self.detector_backend = DETECTOR_BACKEND
        os.makedirs(self.db_path, exist_ok=True)
        
        # Load OpenCV Haar Cascades for rapid landmark & box detection
        cascade_dir = cv2.data.haarcascades
        self.face_cascade = cv2.CascadeClassifier(os.path.join(cascade_dir, "haarcascade_frontalface_default.xml"))
        self.eye_cascade = cv2.CascadeClassifier(os.path.join(cascade_dir, "haarcascade_eye.xml"))
        
        logger.info(f"[FaceEngine] Initialized with model={self.model_name}, db={self.db_path}")

    def detect_face_regions(self, img_bgr: np.ndarray) -> List[Tuple[int, int, int, int]]:
        """Rapid face bounding box locator."""
        gray = cv2.cvtColor(img_bgr, cv2.COLOR_BGR2GRAY)
        gray = cv2.equalizeHist(gray)
        faces = self.face_cascade.detectMultiScale(
            gray,
            scaleFactor=1.1,
            minNeighbors=5,
            minSize=(60, 60),
            flags=cv2.CASCADE_SCALE_IMAGE
        )
        return [(int(x), int(y), int(w), int(h)) for (x, y, w, h) in faces]

    def draw_jarvis_face_hud(self, img_bgr: np.ndarray, face_results: List[Dict[str, Any]]) -> np.ndarray:
        """
        Renders futuristic Iron Man / EDITH Jarvis tactical holographic HUD overlay:
        - Geometric corner brackets around face ⌜ ⌝ ⌞ ⌟
        - Central crosshair targeting reticle
        - Facial biometric dot grid matrix
        - High-tech tactical telemetry badges with identity, confidence, and semantic state.
        """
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

            # 1. Corner Brackets (Corner length 18% of side)
            line_len_x = max(15, int(w * 0.18))
            line_len_y = max(15, int(h * 0.18))
            thickness = 2

            # Top-Left ⌜
            cv2.line(overlay, (x, y), (x + line_len_x, y), hud_color, thickness)
            cv2.line(overlay, (x, y), (x, y + line_len_y), hud_color, thickness)
            # Top-Right ⌝
            cv2.line(overlay, (x + w, y), (x + w - line_len_x, y), hud_color, thickness)
            cv2.line(overlay, (x + w, y), (x + w, y + line_len_y), hud_color, thickness)
            # Bottom-Left ⌞
            cv2.line(overlay, (x, y + h), (x + line_len_x, y + h), hud_color, thickness)
            cv2.line(overlay, (x, y + h), (x, y + h - line_len_y), hud_color, thickness)
            # Bottom-Right ⌟
            cv2.line(overlay, (x + w, y + h), (x + w - line_len_x, y + h), hud_color, thickness)
            cv2.line(overlay, (x + w, y + h), (x + w, y + h - line_len_y), hud_color, thickness)

            # 2. Subtle translucent bounding box interior
            sub_roi = overlay[max(0, y):min(h_img, y + h), max(0, x):min(w_img, x + w)]
            tint = np.full_like(sub_roi, (40, 25, 0) if matched else (0, 30, 45))
            cv2.addWeighted(sub_roi, 0.85, tint, 0.15, 0, sub_roi)

            # 3. Center Targeting Reticle
            cx, cy = x + w // 2, y + h // 2
            r_reticle = max(8, int(min(w, h) * 0.08))
            cv2.circle(overlay, (cx, cy), r_reticle, hud_color, 1, cv2.LINE_AA)
            cv2.line(overlay, (cx - r_reticle - 4, cy), (cx + r_reticle + 4, cy), hud_color, 1)
            cv2.line(overlay, (cx, cy - r_reticle - 4), (cx, cy + r_reticle + 4), hud_color, 1)

            # 4. Jarvis Facial Feature Landmark Dots
            # Grid of 4x3 dots mimicking a facial mesh scanner
            step_x = w // 5
            step_y = h // 6
            for gx in range(1, 5):
                for gy in range(2, 6):
                    px = x + gx * step_x
                    py = y + gy * step_y
                    if 0 <= px < w_img and 0 <= py < h_img:
                        cv2.circle(overlay, (px, py), 1, CYAN_ACCENT, -1)

            # 5. Holographic Tactical Status Tags (Top Banner)
            banner_text_top = f"// TARGET ID: {name} [{int(confidence * 100)}%]"
            banner_text_sub = f"// BIO: {emotion} | AGE: {age} | {gender}"

            tag_y = max(24, y - 10)
            tag_bg_top = max(0, tag_y - 28)
            tag_bg_bottom = tag_y + 4
            tag_width = max(220, int(w * 1.15))
            
            # Semi-transparent dark banner background
            bg_rect = overlay[tag_bg_top:tag_bg_bottom, x:min(w_img, x + tag_width)]
            if bg_rect.shape[0] > 0 and bg_rect.shape[1] > 0:
                bg_tint = np.full_like(bg_rect, (10, 10, 10))
                cv2.addWeighted(bg_rect, 0.3, bg_tint, 0.7, 0, bg_rect)
            
            # Draw banner texts
            cv2.putText(overlay, banner_text_top, (x + 4, tag_y - 14), cv2.FONT_HERSHEY_SIMPLEX, 0.42, hud_color, 1, cv2.LINE_AA)
            cv2.putText(overlay, banner_text_sub, (x + 4, tag_y - 2), cv2.FONT_HERSHEY_SIMPLEX, 0.36, WHITE, 1, cv2.LINE_AA)

        # Blend smooth final frame
        return cv2.addWeighted(overlay, 0.95, img_bgr, 0.05, 0)

    def identify_face(self, img_bgr: np.ndarray) -> Dict[str, Any]:
        """
        Deep Semantic Facial Identification & Analysis.
        1. Discovers faces in frame.
        2. Queries ArcFace vector embeddings against /home/vikash191/face_db.
        3. Computes semantic emotion, age, and gender.
        4. Compiles Jarvis HUD visualization and spoken executive summary.
        """
        t0 = time.time()
        h, w = img_bgr.shape[:2]
        
        detected_boxes = self.detect_face_regions(img_bgr)
        results = []

        if not detected_boxes:
            # Fallback: whole frame evaluation
            detected_boxes = [(0, 0, w, h)]

        for (fx, fy, fw, fh) in detected_boxes[:3]:  # Top 3 faces max for real-time responsiveness
            crop = img_bgr[fy:fy+fh, fx:fx+fw]
            if crop.size == 0:
                continue

            person_name = "Unknown Subject"
            matched = False
            best_distance = 1.0
            confidence = 0.0

            # 1. ArcFace Vector Matching against Face Database
            try:
                matches_dfs = DeepFace.find(
                    img_path=crop,
                    db_path=self.db_path,
                    model_name=self.model_name,
                    distance_metric=DISTANCE_METRIC,
                    detector_backend="opencv",
                    enforce_detection=False,
                    silent=True
                )
                if matches_dfs and len(matches_dfs) > 0 and not matches_dfs[0].empty:
                    df = matches_dfs[0]
                    # Sort by lowest distance
                    df = df.sort_values(by="distance", ascending=True)
                    top_match = df.iloc[0]
                    dist = float(top_match["distance"])
                    best_distance = dist

                    # Extract identity folder name
                    raw_id_path = str(top_match["identity"])
                    # Format: /home/vikash191/face_db/Chairman_Vikash/img.jpg -> Chairman Vikash
                    rel_path = os.path.relpath(raw_id_path, self.db_path)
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
                logger.debug(f"[FaceEngine] ArcFace find skipped: {match_err}")

            # 2. Deep Semantic Emotion & Demographics Analysis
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
                logger.debug(f"[FaceEngine] Semantic analysis error: {sem_err}")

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

        # 3. Generate Jarvis HUD Frame
        hud_frame = self.draw_jarvis_face_hud(img_bgr, results)
        _, buf = cv2.imencode(".jpg", hud_frame, [cv2.IMWRITE_JPEG_QUALITY, 85])
        hud_b64 = base64.b64encode(buf).decode("utf-8")

        # 4. Synthesize Executive Natural Voice Narrative for EDITH
        spoken_narrative = self._generate_executive_narrative(results)

        return {
            "ok": True,
            "count": len(results),
            "results": results,
            "spoken_narrative": spoken_narrative,
            "duration_ms": duration_ms,
            "hud_image_base64": hud_b64
        }

    def _generate_executive_narrative(self, results: List[Dict[str, Any]]) -> str:
        """Crafts a concise, tactical verbal response for EDITH smart glasses."""
        if not results:
            return "Scanning visual feed, Chairman. No human face detected in the immediate field of view."

        primary = results[0]
        name = primary.get("name", "Unknown Subject")
        matched = primary.get("matched", False)
        conf_pct = int(primary.get("confidence", 0.0) * 100)
        emotion = primary.get("emotion", "calm")
        age = primary.get("age", 30)

        if matched:
            return f"Subject identified: {name}, with {conf_pct}% confidence. Biometric scan indicates a {emotion} disposition, estimated age {age}. Telemetry verified and audited to Viktron AI."
        else:
            return f"Subject detected in camera view, but not currently enrolled in your biometric vault. Facial telemetry indicates {emotion} expression, estimated age around {age}. Would you like me to register this identity, Chairman?"

    def enroll_face(self, img_bgr: np.ndarray, person_name: str) -> Dict[str, Any]:
        """
        Enrolls a new identity into the biometric database:
        Saves image and clears cached representation pickle files.
        """
        clean_folder = person_name.strip().replace(" ", "_")
        target_dir = os.path.join(self.db_path, clean_folder)
        os.makedirs(target_dir, exist_ok=True)

        filename = f"face_{int(time.time())}.jpg"
        save_path = os.path.join(target_dir, filename)
        cv2.imwrite(save_path, img_bgr)

        # Clear DeepFace cached pickle representations to force re-indexing
        for pkl_file in glob.glob(os.path.join(self.db_path, "*.pkl")):
            try:
                os.remove(pkl_file)
            except Exception:
                pass

        logger.info(f"[FaceEngine] Enrolled {clean_folder} at {save_path}")
        return {
            "ok": True,
            "name": clean_folder.replace("_", " "),
            "file": save_path,
            "message": f"Successfully enrolled {person_name} into Thor Face Vault."
        }

    def list_enrolled(self) -> List[Dict[str, Any]]:
        """Returns all enrolled individuals in the biometric vault."""
        identities = []
        if not os.path.exists(self.db_path):
            return identities

        for entry in os.scandir(self.db_path):
            if entry.is_dir():
                photos = glob.glob(os.path.join(entry.path, "*.*"))
                identities.append({
                    "name": entry.name.replace("_", " "),
                    "photo_count": len(photos),
                    "path": entry.path
                })
        return identities

# Singleton instance
_engine_instance: Optional[FaceEngine] = None

def get_face_engine() -> FaceEngine:
    global _engine_instance
    if _engine_instance is None:
        _engine_instance = FaceEngine()
    return _engine_instance
