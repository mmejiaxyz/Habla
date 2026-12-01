#!/bin/zsh
# Installs the Libra TTS voice ("Nina") into a target folder (Habla runs it when Nina is chosen).
#   install-libra.sh <target-dir>
# Self-contained like Tools/kokoro/install.sh: its own uv and Python 3.12 inside the target folder,
# Libra's code pinned to one commit, the model pinned to one revision and checked file by file
# (about 1 GB). Libra runs on the GPU with MLX, so only Macs with Apple silicon can use it.
# Removing the folder removes everything.
set -euo pipefail
export PATH="/usr/bin:/bin:/usr/sbin:/sbin"
SRC="${0:A:h}"
DEST="${1:?target dir}"

[[ "$(uname -m)" == arm64 ]] || { echo "Nina needs a Mac with Apple silicon."; exit 1; }

# Pinned versions (bump all together, and LibraEngine.version with them).
LIBRA_CODE="https://github.com/ekambrar100/Libra-TTS/archive/2642632179db91866041ba1a90d0988705217a09.zip"
MODEL_REPO="Ekam/Libra-TTS"
MODEL_REV="a29b9e64155bffd08966f180502ca412cb358c92"
typeset -A sha
sha=(
  config.json                d303cca62a64645eab90a33701efeb4a8651bcc1f0cb8a9f1938a8d072a27bab
  tokenizer.json             21cbba93fc2b3723c68db44ba5a8ff1a22a3f7bed34a5adbd5a165e17fff551c
  model.safetensors          f57fbe7cf62a429e470a7b90b4ad5ca4405ae909d17db6f641c5b9cec1ed9ec2
  codec.safetensors          6e943a7e31d72f3d51e012562756af941a7a01b60eb42c9a32f4fc166d62c00c
  frontend/en_acronyms.txt   b822dfe17a9d52285954a2962a6405805ba8aa24719931e75466c1d5a49bfda5
  frontend/en_lexicon.tsv    38bef48d028c75d0a2ac140d5411d90ce4efc58ac9f79a9ccb0506e060f749f3
  frontend/zh_rare_tokens.json 87edf2f08cdb9db1b3632b5004fcb7dd449d364b7c9766967f790985a9cf2cd3
)

mkdir -p "$DEST/model/frontend" "$DEST/bin"
cp "$SRC/libra_worker.py" "$DEST/libra_worker.py"
cd "$DEST"

export UV_PYTHON_INSTALL_DIR="$DEST/python"
export UV_CACHE_DIR="$DEST/.uv-cache"
export UV_PYTHON_PREFERENCE=only-managed
export UV_NO_CONFIG=1

if [[ ! -x bin/uv ]]; then
  echo "STEP Downloading the installer…"
  base="https://github.com/astral-sh/uv/releases/latest/download"
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' EXIT
  curl -fsSL --retry 3 -o "$tmp/uv.tar.gz" "$base/uv-aarch64-apple-darwin.tar.gz"
  curl -fsSL --retry 3 -o "$tmp/uv.sha256" "$base/uv-aarch64-apple-darwin.tar.gz.sha256"
  want="$(awk '{print $1}' "$tmp/uv.sha256")"
  got="$(shasum -a 256 "$tmp/uv.tar.gz" | awk '{print $1}')"
  [[ -n "$want" && "$want" == "$got" ]] || { echo "The installer download was damaged. Try again."; exit 1; }
  tar -xzf "$tmp/uv.tar.gz" -C "$tmp"
  mv "$tmp/uv-aarch64-apple-darwin/uv" bin/uv
  chmod +x bin/uv
  xattr -d com.apple.quarantine bin/uv 2>/dev/null || true
fi

echo "STEP Preparing Python…"
bin/uv venv -q --allow-existing --python 3.12 .venv
echo "STEP Installing Libra…"
# The versions Habla was tested with (2026-12-01).
bin/uv pip install -q --python .venv/bin/python "libra-tts @ $LIBRA_CODE" \
  "mlx==0.32.5" "mlx-metal==0.32.5" "numpy==2.5.5" "tokenizers==0.23.3" "soundfile==0.14.0"
.venv/bin/python -I -c "import libra_tts, mlx.core, numpy" || { echo "Libra didn't install correctly."; exit 1; }
rm -rf "$UV_CACHE_DIR"

if [[ -z "${HABLA_SKIP_MODELS:-}" ]]; then
  for f in ${(k)sha}; do
    if [[ -s "model/$f" && "$(shasum -a 256 "model/$f" | awk '{print $1}')" == "${sha[$f]}" ]]; then continue; fi
    echo "STEP Downloading Nina's voice (${f:t})…"
    curl -fsSL --retry 3 -C - -o "model/$f.part" "https://huggingface.co/$MODEL_REPO/resolve/$MODEL_REV/$f"
    if [[ "$(shasum -a 256 "model/$f.part" | awk '{print $1}')" != "${sha[$f]}" ]]; then
      rm -f "model/$f.part"; echo "The voice download was incomplete. Check the internet connection and try again."; exit 1
    fi
    mv "model/$f.part" "model/$f"
  done
fi
echo "DONE"
