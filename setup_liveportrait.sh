#!/usr/bin/env bash
# Setup FasterLivePortrait on Thor GPU for real-time avatar streaming.
# Run on Thor (192.168.0.149) as vikash191.
set -euo pipefail

INSTALL_DIR="$HOME/FasterLivePortrait"
VENV_DIR="$HOME/.venv-liveportrait"
MODEL_DIR="$INSTALL_DIR/checkpoints"

echo "=== LivePortrait Setup for Thor GPU ==="
echo "Install dir: $INSTALL_DIR"
echo "Python venv: $VENV_DIR"

# 1. Clone FasterLivePortrait
if [ ! -d "$INSTALL_DIR" ]; then
  echo "[1/5] Cloning FasterLivePortrait..."
  git clone https://github.com/warmshao/FasterLivePortrait.git "$INSTALL_DIR"
else
  echo "[1/5] FasterLivePortrait already cloned."
fi

# 2. Create Python venv
if [ ! -d "$VENV_DIR" ]; then
  echo "[2/5] Creating Python virtual environment..."
  python3 -m venv "$VENV_DIR"
fi
source "$VENV_DIR/bin/activate"

# 3. Install dependencies
echo "[3/5] Installing Python dependencies..."
pip install --upgrade pip
pip install torch torchvision torchaudio --index-url https://download.pytorch.org/whl/cu121
pip install onnxruntime-gpu opencv-python-headless numpy scipy pillow
pip install fastapi uvicorn httpx librosa soundfile

# Install FasterLivePortrait requirements
cd "$INSTALL_DIR"
if [ -f requirements.txt ]; then
  pip install -r requirements.txt
fi

# 4. Download model checkpoints
echo "[4/5] Downloading model checkpoints..."
if [ -f scripts/download_models.sh ]; then
  bash scripts/download_models.sh
else
  echo "  Manual download needed. See: https://github.com/warmshao/FasterLivePortrait#download-models"
  mkdir -p "$MODEL_DIR"
fi

# 5. Copy the Edith portrait source image
echo "[5/5] Setting up source portrait..."
EDITH_IMG="$INSTALL_DIR/edith_source.jpg"
if [ ! -f "$EDITH_IMG" ]; then
  echo "  Place your Edith coworker neutral portrait at: $EDITH_IMG"
  echo "  (Copy from VisionClaw Assets or generate one)"
fi

echo ""
echo "=== Setup Complete ==="
echo "Start the LivePortrait avatar server with:"
echo "  source $VENV_DIR/bin/activate"
echo "  python $HOME/liveportrait_server.py"
