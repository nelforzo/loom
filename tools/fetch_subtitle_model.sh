#!/usr/bin/env bash
# Downloads the English-only Kroko streaming model used for subtitles.
# About 71 MB. Community model, CC-BY-SA (see Banafo/Kroko-ASR on Hugging Face).
set -euo pipefail

DEST="${1:-$HOME/Library/Application Support/StringsX/models/sherpa-onnx-streaming-en}"
BASE="https://huggingface.co/csukuangfj/sherpa-onnx-streaming-zipformer-en-kroko-2025-08-06/resolve/main"

mkdir -p "$DEST"

have_all() {
  for f in encoder.onnx decoder.onnx joiner.onnx tokens.txt; do
    [ -s "$DEST/$f" ] || return 1
  done
}

if have_all; then
  echo "English subtitles model already present in: $DEST"
  exit 0
fi

fetch() {
  local name="$1"
  echo "Downloading $name ..."
  curl -fL --retry 3 --progress-bar -o "$DEST/$name.part" "$BASE/$name"
  mv "$DEST/$name.part" "$DEST/$name"
}

fetch "tokens.txt"
fetch "encoder.onnx"
fetch "decoder.onnx"
fetch "joiner.onnx"

echo "English subtitles model installed in: $DEST"
