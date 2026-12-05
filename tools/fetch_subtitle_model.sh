#!/usr/bin/env bash
# Downloads the sherpa-onnx streaming multilingual model used for subtitles.
# About 340 MB. The files are renamed to the stable names the app expects.
set -euo pipefail

DEST="${1:-$HOME/Library/Application Support/StringsX/models/sherpa-onnx-streaming-multilingual}"
BASE="https://huggingface.co/csukuangfj/sherpa-onnx-streaming-zipformer-ar_en_id_ja_ru_th_vi_zh-2025-02-10/resolve/main"

mkdir -p "$DEST"

have_all() {
  for f in encoder.onnx decoder.onnx joiner.onnx tokens.txt; do
    [ -s "$DEST/$f" ] || return 1
  done
}

if have_all; then
  echo "Subtitles model already present in: $DEST"
  exit 0
fi

fetch() {
  local src="$1" dst="$2"
  echo "Downloading $dst ..."
  curl -fL --retry 3 --progress-bar -o "$DEST/$dst.part" "$BASE/$src"
  mv "$DEST/$dst.part" "$DEST/$dst"
}

fetch "tokens.txt" "tokens.txt"
fetch "encoder-epoch-75-avg-11-chunk-16-left-128.int8.onnx" "encoder.onnx"
fetch "decoder-epoch-75-avg-11-chunk-16-left-128.onnx" "decoder.onnx"
fetch "joiner-epoch-75-avg-11-chunk-16-left-128.int8.onnx" "joiner.onnx"

echo "Subtitles model installed in: $DEST"
