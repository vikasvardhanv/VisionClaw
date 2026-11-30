"""
LivePortrait Real-Time Avatar Streaming Server.

Runs on Thor GPU (port 5083). Takes TTS audio and animates
the Edith coworker portrait in real time using FasterLivePortrait,
streaming MJPEG frames back to VisionClaw on the iPhone.

Endpoints:
  POST /v1/avatar/animate   - Audio WAV in, MJPEG video out
  GET  /v1/avatar/stream    - SSE frame stream for persistent connections
  GET  /health              - Health check
"""

import os
import io
import sys
import time
import json
import queue
import struct
import logging
import tempfile
import threading
from typing import Optional

import cv2
import numpy as np
import uvicorn
from fastapi import FastAPI, HTTPException, Request, Response
from fastapi.responses import StreamingResponse, JSONResponse

logger = logging.getLogger("liveportrait-server")
logger.setLevel(logging.INFO)
logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s [%(name)s] %(levelname)s: %(message)s",
)

# ---- Configuration ----
LIVEPORTRAIT_DIR = os.path.expanduser("~/FasterLivePortrait")
SOURCE_IMAGE_PATH = os.getenv(
    "EDITH_SOURCE_IMAGE",
    os.path.expanduser("~/FasterLivePortrait/edith_source.jpg"),
)
OUTPUT_FPS = 25
FRAME_WIDTH = 512
FRAME_HEIGHT = 512
JPEG_QUALITY = 82

app = FastAPI(title="LivePortrait Avatar Server", version="1.0.0")

# ---- LivePortrait Engine Wrapper ----

class LivePortraitEngine:
    """Wraps FasterLivePortrait inference for audio-driven animation."""

    def __init__(self):
        self.ready = False
        self.source_image: Optional[np.ndarray] = None
        self.pipeline = None
        self._lock = threading.Lock()

    def initialize(self):
        """Lazy-load the LivePortrait model and source image."""
        if self.ready:
            return

        with self._lock:
            if self.ready:
                return

            logger.info("Loading Edith source portrait from %s", SOURCE_IMAGE_PATH)
            if os.path.exists(SOURCE_IMAGE_PATH):
                self.source_image = cv2.imread(SOURCE_IMAGE_PATH)
                if self.source_image is not None:
                    self.source_image = cv2.resize(
                        self.source_image, (FRAME_WIDTH, FRAME_HEIGHT)
                    )
                    logger.info(
                        "Source image loaded: %dx%d",
                        self.source_image.shape[1],
                        self.source_image.shape[0],
                    )
            else:
                logger.warning(
                    "Source image not found at %s, using placeholder",
                    SOURCE_IMAGE_PATH,
                )
                self.source_image = np.zeros(
                    (FRAME_HEIGHT, FRAME_WIDTH, 3), dtype=np.uint8
                )
                cv2.putText(
                    self.source_image,
                    "EDITH AVATAR",
                    (80, 260),
                    cv2.FONT_HERSHEY_SIMPLEX,
                    1.2,
                    (0, 230, 255),
                    2,
                )

            # Try loading FasterLivePortrait pipeline
            try:
                sys.path.insert(0, LIVEPORTRAIT_DIR)
                # ponytail: attempt import; fall back to audio-amplitude animation
                from src.pipelines.faster_live_portrait_pipeline import (
                    FasterLivePortraitPipeline,
                )

                self.pipeline = FasterLivePortraitPipeline(
                    cfg=None,  # uses default config
                    source_image=self.source_image,
                )
                logger.info("FasterLivePortrait pipeline loaded (GPU)")
            except Exception as e:
                logger.warning(
                    "FasterLivePortrait unavailable (%s). "
                    "Using audio-amplitude fallback animation.",
                    e,
                )
                self.pipeline = None

            self.ready = True
            logger.info("LivePortrait engine ready.")

    def animate_from_audio(self, audio_wav_bytes: bytes) -> list:
        """
        Given raw WAV audio bytes, produce a list of animated JPEG frames.

        If FasterLivePortrait pipeline is available, uses full neural animation.
        Otherwise, falls back to amplitude-driven mouth/head movement.
        """
        self.initialize()

        if self.source_image is None:
            return []

        # Decode WAV audio to numpy samples
        samples, sample_rate = self._decode_wav(audio_wav_bytes)
        if samples is None or len(samples) == 0:
            return []

        duration_s = len(samples) / sample_rate
        n_frames = max(1, int(duration_s * OUTPUT_FPS))

        if self.pipeline is not None:
            return self._animate_neural(samples, sample_rate, n_frames)
        else:
            return self._animate_amplitude(samples, sample_rate, n_frames)

    def _decode_wav(self, wav_bytes: bytes):
        """Decode WAV bytes to float32 numpy array + sample_rate."""
        try:
            import soundfile as sf

            audio, sr = sf.read(io.BytesIO(wav_bytes), dtype="float32")
            if audio.ndim > 1:
                audio = audio.mean(axis=1)  # mono
            return audio, sr
        except Exception:
            pass

        # Manual WAV header parse fallback
        try:
            if len(wav_bytes) < 44:
                return None, 0
            # RIFF header
            sr = struct.unpack_from("<I", wav_bytes, 24)[0]
            bits = struct.unpack_from("<H", wav_bytes, 34)[0]
            data_start = wav_bytes.find(b"data")
            if data_start < 0:
                return None, 0
            data_start += 8
            raw = wav_bytes[data_start:]
            if bits == 16:
                samples = (
                    np.frombuffer(raw, dtype=np.int16).astype(np.float32) / 32768.0
                )
            elif bits == 32:
                samples = np.frombuffer(raw, dtype=np.float32)
            else:
                samples = (
                    np.frombuffer(raw, dtype=np.int16).astype(np.float32) / 32768.0
                )
            return samples, sr
        except Exception:
            return None, 0

    def _animate_neural(
        self, samples: np.ndarray, sample_rate: int, n_frames: int
    ) -> list:
        """Full FasterLivePortrait neural animation from audio."""
        frames = []
        try:
            # Save audio to temp file for pipeline input
            import soundfile as sf

            tmp = tempfile.NamedTemporaryFile(suffix=".wav", delete=False)
            sf.write(tmp.name, samples, sample_rate)

            # Run inference
            result = self.pipeline.run_audio_driven(
                audio_path=tmp.name,
                fps=OUTPUT_FPS,
            )
            os.unlink(tmp.name)

            if result is not None:
                for frame_bgr in result:
                    resized = cv2.resize(frame_bgr, (FRAME_WIDTH, FRAME_HEIGHT))
                    _, buf = cv2.imencode(
                        ".jpg", resized, [cv2.IMWRITE_JPEG_QUALITY, JPEG_QUALITY]
                    )
                    frames.append(buf.tobytes())
        except Exception as e:
            logger.error("Neural animation error: %s", e)
            # Fallback
            frames = self._animate_amplitude(samples, sample_rate, n_frames)

        return frames

    def _animate_amplitude(
        self, samples: np.ndarray, sample_rate: int, n_frames: int
    ) -> list:
        """
        Audio-amplitude-driven animation fallback.
        Modulates the source portrait with:
        - Jaw drop / mouth opening proportional to volume
        - Subtle head sway based on pitch energy
        - Eye blink every ~3.6 seconds
        """
        frames = []
        samples_per_frame = max(1, len(samples) // n_frames)

        for i in range(n_frames):
            start = i * samples_per_frame
            end = min(start + samples_per_frame, len(samples))
            chunk = samples[start:end]

            # RMS amplitude for this frame
            rms = float(np.sqrt(np.mean(chunk**2))) if len(chunk) > 0 else 0.0
            amplitude = min(1.0, rms * 4.0)  # normalize

            frame = self.source_image.copy()
            h, w = frame.shape[:2]

            # 1. Mouth animation: darken/open mouth region proportional to volume
            mouth_y_start = int(h * 0.62)
            mouth_y_end = int(h * 0.78)
            mouth_x_start = int(w * 0.30)
            mouth_x_end = int(w * 0.70)
            mouth_open_px = int(amplitude * 12)

            if amplitude > 0.05:
                # Create mouth opening effect by darkening and shifting
                mouth_roi = frame[
                    mouth_y_start : mouth_y_end + mouth_open_px,
                    mouth_x_start:mouth_x_end,
                ]
                if mouth_roi.size > 0:
                    darken = np.full_like(mouth_roi, (15, 8, 8))
                    alpha = min(0.6, amplitude * 0.8)
                    cv2.addWeighted(mouth_roi, 1.0 - alpha, darken, alpha, 0, mouth_roi)

            # 2. Head tilt based on low-frequency energy
            tilt_angle = np.sin(i * 0.15) * amplitude * 2.5
            if abs(tilt_angle) > 0.1:
                center = (w // 2, h // 2)
                M = cv2.getRotationMatrix2D(center, tilt_angle, 1.0)
                frame = cv2.warpAffine(
                    frame, M, (w, h), borderMode=cv2.BORDER_REPLICATE
                )

            # 3. Breathing: subtle vertical oscillation
            breath_offset = int(np.sin(i * 0.08) * 2)
            if breath_offset != 0:
                M_translate = np.float32([[1, 0, 0], [0, 1, breath_offset]])
                frame = cv2.warpAffine(
                    frame, M_translate, (w, h), borderMode=cv2.BORDER_REPLICATE
                )

            # 4. Eye blink every ~90 frames (3.6s at 25fps)
            if i % 90 < 3:
                eye_y = int(h * 0.36)
                eye_h = 4
                cv2.rectangle(
                    frame,
                    (int(w * 0.25), eye_y),
                    (int(w * 0.75), eye_y + eye_h),
                    (int(frame[eye_y, w // 2][0]), int(frame[eye_y, w // 2][1]), int(frame[eye_y, w // 2][2])),
                    -1,
                )

            # Encode to JPEG
            _, buf = cv2.imencode(
                ".jpg", frame, [cv2.IMWRITE_JPEG_QUALITY, JPEG_QUALITY]
            )
            frames.append(buf.tobytes())

        return frames

    def generate_idle_frames(self, count: int = 75) -> list:
        """Generate 3 seconds of idle breathing/blink animation (no audio)."""
        self.initialize()
        if self.source_image is None:
            return []

        # Synthesize silent audio (zero samples)
        silent = np.zeros(16000 * 3, dtype=np.float32)  # 3s silence
        return self._animate_amplitude(silent, 16000, count)


# Singleton
engine = LivePortraitEngine()

# Latest animated frame buffer for streaming
_frame_queue: queue.Queue = queue.Queue(maxsize=100)
_latest_frame: Optional[bytes] = None
_latest_frame_lock = threading.Lock()


def _set_latest_frame(jpeg_bytes: bytes):
    global _latest_frame
    with _latest_frame_lock:
        _latest_frame = jpeg_bytes
    try:
        _frame_queue.put_nowait(jpeg_bytes)
    except queue.Full:
        try:
            _frame_queue.get_nowait()
            _frame_queue.put_nowait(jpeg_bytes)
        except Exception:
            pass


# ---- API Endpoints ----

@app.get("/health")
async def health():
    return {
        "status": "ok",
        "service": "liveportrait-avatar",
        "engine_ready": engine.ready,
        "source_image": os.path.exists(SOURCE_IMAGE_PATH),
        "fps": OUTPUT_FPS,
        "resolution": f"{FRAME_WIDTH}x{FRAME_HEIGHT}",
    }


@app.post("/v1/avatar/animate")
async def animate_avatar(request: Request):
    """
    Accept WAV audio bytes (raw body or JSON with base64),
    animate the Edith portrait, return MJPEG multipart stream.
    """
    t0 = time.time()

    content_type = request.headers.get("content-type", "")
    audio_bytes = None

    if "application/json" in content_type:
        body = await request.json()
        import base64
        audio_b64 = body.get("audio_base64", "")
        if audio_b64:
            audio_bytes = base64.b64decode(audio_b64)
    elif "audio/" in content_type or "application/octet-stream" in content_type:
        audio_bytes = await request.body()
    else:
        # Try raw body as WAV
        audio_bytes = await request.body()

    if not audio_bytes or len(audio_bytes) < 44:
        raise HTTPException(status_code=400, detail="No valid WAV audio provided")

    # Animate
    frames = engine.animate_from_audio(audio_bytes)
    if not frames:
        raise HTTPException(status_code=500, detail="Animation failed: no frames generated")

    duration_ms = int((time.time() - t0) * 1000)
    logger.info(
        "Animated %d frames in %dms (%.1f FPS effective)",
        len(frames),
        duration_ms,
        len(frames) / max(0.001, (time.time() - t0)),
    )

    # Update the stream buffer
    for f in frames:
        _set_latest_frame(f)

    # Return as MJPEG multipart stream
    def mjpeg_generator():
        for jpeg_bytes in frames:
            yield (
                b"--frame\r\n"
                b"Content-Type: image/jpeg\r\n"
                b"Content-Length: " + str(len(jpeg_bytes)).encode() + b"\r\n"
                b"\r\n" + jpeg_bytes + b"\r\n"
            )

    return StreamingResponse(
        mjpeg_generator(),
        media_type="multipart/x-mixed-replace; boundary=frame",
        headers={
            "X-Frame-Count": str(len(frames)),
            "X-Duration-Ms": str(duration_ms),
            "X-FPS": str(OUTPUT_FPS),
            "Cache-Control": "no-cache, no-store",
        },
    )


@app.post("/v1/avatar/frames")
async def animate_avatar_frames(request: Request):
    """
    Same as /animate but returns a JSON array of base64 JPEG frames
    for iOS to consume frame-by-frame.
    """
    import base64

    t0 = time.time()
    content_type = request.headers.get("content-type", "")
    audio_bytes = None

    if "application/json" in content_type:
        body = await request.json()
        audio_b64 = body.get("audio_base64", "")
        if audio_b64:
            audio_bytes = base64.b64decode(audio_b64)
    else:
        audio_bytes = await request.body()

    if not audio_bytes or len(audio_bytes) < 44:
        raise HTTPException(status_code=400, detail="No valid WAV audio provided")

    frames = engine.animate_from_audio(audio_bytes)
    duration_ms = int((time.time() - t0) * 1000)

    # Return as JSON array of base64 frames
    frames_b64 = [base64.b64encode(f).decode("ascii") for f in frames]

    return JSONResponse({
        "ok": True,
        "frame_count": len(frames_b64),
        "fps": OUTPUT_FPS,
        "duration_ms": duration_ms,
        "resolution": f"{FRAME_WIDTH}x{FRAME_HEIGHT}",
        "frames": frames_b64,
    })


@app.get("/v1/avatar/stream")
async def avatar_stream():
    """
    Persistent MJPEG stream endpoint.
    Clients connect once and receive a continuous stream of the latest
    animated frames. When no speech audio is active, serves idle
    breathing/blink animation.
    """
    engine.initialize()

    def stream_generator():
        idle_frames = engine.generate_idle_frames(75)
        idle_idx = 0

        while True:
            frame = None
            try:
                frame = _frame_queue.get(timeout=0.04)  # 25fps target
            except queue.Empty:
                pass

            if frame is None:
                # Serve idle animation
                if idle_frames:
                    frame = idle_frames[idle_idx % len(idle_frames)]
                    idle_idx += 1
                else:
                    time.sleep(0.04)
                    continue

            yield (
                b"--frame\r\n"
                b"Content-Type: image/jpeg\r\n"
                b"Content-Length: " + str(len(frame)).encode() + b"\r\n"
                b"\r\n" + frame + b"\r\n"
            )

    return StreamingResponse(
        stream_generator(),
        media_type="multipart/x-mixed-replace; boundary=frame",
        headers={"Cache-Control": "no-cache, no-store"},
    )


if __name__ == "__main__":
    logger.info("=" * 70)
    logger.info("LivePortrait Avatar Streaming Server")
    logger.info("  Port: 5083")
    logger.info("  Source: %s", SOURCE_IMAGE_PATH)
    logger.info("  FPS: %d | Resolution: %dx%d", OUTPUT_FPS, FRAME_WIDTH, FRAME_HEIGHT)
    logger.info("=" * 70)
    uvicorn.run(app, host="0.0.0.0", port=5083, log_level="info")
