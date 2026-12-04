#!/bin/sh
# Headless YSF receive-path selftest (no radio, no network, no account).
#
# Builds mbevocoder and tools/ysf_rx, synthesises speech with macOS `say`,
# packs it into synthetic 155-byte YSFD datagrams, then runs the receiver three
# ways: clean, reordered+duplicated, and with one datagram lost.
#
# The payload is SYNTHETIC (5 x 24-byte blocks, AMBE-3000R bytes in the first 9
# of each). It exercises framing, the sequence/jitter buffer, the decoder and
# WAV output, not the real YSF FICH/interleave/whitening layer.
#
# Usage: tools/ysf_rx_selftest.sh [--play]
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
VENDOR="$ROOT/artifacts/vendor/mbevocoder"
WORK="${TMPDIR:-/tmp}/ysf-rx-selftest"
PLAY=0
[ "${1:-}" = "--play" ] && PLAY=1

if [ ! -d "$VENDOR" ]; then
    mkdir -p "$ROOT/artifacts/vendor"
    git clone --depth 1 https://github.com/srcejon/mbevocoder.git "$VENDOR"
fi
if [ ! -f "$VENDOR/build/libmbevocoder.a" ]; then
    cmake -S "$VENDOR" -B "$VENDOR/build" -DCMAKE_BUILD_TYPE=Release \
        -DMBEVOCODER_BUILD_TOOLS=OFF -DMBEVOCODER_BUILD_TESTS=OFF >/dev/null
    cmake --build "$VENDOR/build" --target mbevocoder -j8 >/dev/null
fi

mkdir -p "$WORK"
clang++ -std=c++17 -O2 "$ROOT/tools/ysf_rx.cpp" "$ROOT/tools/ysf_dn.cpp" \
    "$ROOT/app/engine.cpp" "$ROOT/app/ysfcore.cpp" \
    "$ROOT/third_party/ysf/YSFConvolution.cpp" "$ROOT/third_party/ysf/Golay24128.cpp" \
    "$ROOT/third_party/ysf/CRCenc.cpp" "$ROOT/third_party/ysf/YSFFICH.cpp" \
    -I "$VENDOR/include" -I "$VENDOR/build/include" -I "$ROOT/tools" -I "$ROOT/third_party/ysf" -I "$ROOT/app" \
    "$VENDOR/build/libmbevocoder.a" -framework AudioToolbox -o "$WORK/ysf_rx"

say -o "$WORK/speech.aiff" \
    "Testing the headless Y S F receiver. Alpha bravo charlie delta echo foxtrot."
afconvert -f WAVE -d LEI16@8000 -c 1 "$WORK/speech.aiff" "$WORK/speech.wav"

echo "clean / reordered / lossy:"
"$WORK/ysf_rx" selftest "$WORK/speech.wav" --delay 4

if [ "$PLAY" = 1 ]; then
    afplay /tmp/ysf_rx_clean.wav
fi
echo "outputs: /tmp/ysf_rx_clean.wav /tmp/ysf_rx_jitter.wav /tmp/ysf_rx_loss.wav"
