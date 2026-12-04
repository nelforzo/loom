#!/bin/sh
# Loopback test of the live-capture path (no external network, no real identity).
#
# Starts the fake reflector on 127.0.0.1, connects the receive-only client with
# a placeholder callsign, records the datagrams and checks the capture is
# byte-identical to what the reflector sent.
#
# Usage: tools/ysf_capture_selftest.sh [port]
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
VENDOR="$ROOT/artifacts/vendor/mbevocoder"
WORK="${TMPDIR:-/tmp}/ysf-capture-selftest"
PORT="${1:-42000}"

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

say -o "$WORK/speech.aiff" "Loopback capture test for the receive only client."
afconvert -f WAVE -d LEI16@8000 -c 1 "$WORK/speech.aiff" "$WORK/speech.wav"
"$WORK/ysf_rx" gen "$WORK/speech.wav" "$WORK/source.ysfd" >/dev/null
COUNT=$(($(stat -f%z "$WORK/source.ysfd") / 155))

"$WORK/ysf_rx" loopback "$WORK/source.ysfd" --port "$PORT" >"$WORK/reflector.log" 2>&1 &
REF=$!
sleep 1
YSF_CALLSIGN=N0CALL "$WORK/ysf_rx" connect --host 127.0.0.1 --port "$PORT" \
    --record "$WORK/capture.ysfd" --count "$COUNT"
wait "$REF" 2>/dev/null || true

cat "$WORK/reflector.log"
if cmp -s "$WORK/source.ysfd" "$WORK/capture.ysfd"; then
    echo "capture identical to source ($COUNT datagrams)"
else
    echo "capture DIFFERS from source"
    exit 1
fi

echo "--- refusing to connect without YSF_CALLSIGN:"
if "$WORK/ysf_rx" connect --host 127.0.0.1 --port "$PORT" 2>/dev/null; then
    echo "unexpectedly connected"
    exit 1
else
    echo "refused, as intended"
fi
