#!/bin/sh
# Offline validation of the YSF voice path (no radio, no network, no account).
#
#  1. builds the mbevocoder CLI from a local clone (artifacts/vendor/mbevocoder)
#  2. synthesises a speech sample with macOS `say` (no real voice recorded)
#  3. encodes it as YSF DN  (AMBE+2 2450) and YSF VW (IMBE 7200)
#  4. decodes both back to WAV
#  5. reports the frame-energy envelope correlation, which is the meaningful
#     check for a parametric vocoder (waveform correlation is not)
#
# Usage: tools/ysf_selftest.sh [--play]
#   --play  also play the decoded files with afplay
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
VENDOR="$ROOT/artifacts/vendor/mbevocoder"
WORK="${TMPDIR:-/tmp}/ysf-selftest"
PLAY=0
[ "${1:-}" = "--play" ] && PLAY=1

if [ ! -d "$VENDOR" ]; then
    mkdir -p "$ROOT/artifacts/vendor"
    git clone --depth 1 https://github.com/srcejon/mbevocoder.git "$VENDOR"
fi

CLI="$VENDOR/build/tools/mbe-cli/mbe-cli"
if [ ! -x "$CLI" ]; then
    cmake -S "$VENDOR" -B "$VENDOR/build" -DCMAKE_BUILD_TYPE=Release \
        -DMBEVOCODER_BUILD_TOOLS=ON -DMBEVOCODER_BUILD_TESTS=OFF >/dev/null
    cmake --build "$VENDOR/build" -j8 >/dev/null
fi

mkdir -p "$WORK"
say -o "$WORK/speech.aiff" \
    "CQ CQ, this is a receive only audio pipeline test. One two three four five."
afconvert -f WAVE -d LEI16@8000 -c 1 "$WORK/speech.aiff" "$WORK/speech.wav"

run() { # name rate layout
    "$CLI" encode --rate "$2" "$WORK/speech.wav" "$WORK/$1.dvsi" >/dev/null
    "$CLI" decode --rate "$2" --layout "$3" "$WORK/$1.dvsi" "$WORK/$1.wav" >/dev/null
    echo "  $1: $(stat -f%z "$WORK/$1.dvsi") bytes of frames"
    if [ "$PLAY" = 1 ]; then afplay "$WORK/$1.wav"; fi
}

echo "encoding/decoding:"
run ambe2450_ysf_dn ambe2450 dmr
run imbe7200_ysf_vw imbe7200 ysf_vw

echo "envelope correlation (1.0 = perfect tracking):"
python3 - "$WORK" <<'PY'
import sys, wave, struct, math
work = sys.argv[1]

def read(p):
    w = wave.open(p)
    n = w.getnframes()
    return struct.unpack('<%dh' % n, w.readframes(n))

def env(x, start, frames):
    out = []
    for i in range(frames):
        chunk = x[start + i * 160:start + (i + 1) * 160]
        out.append(math.sqrt(sum(v * v for v in chunk) / len(chunk)))
    return out

a = read(f'{work}/speech.wav')
ea = env(a, 0, 290)
for name in ('ambe2450_ysf_dn', 'imbe7200_ysf_vw'):
    eo = env(read(f'{work}/{name}.wav'), 0, 290)
    best = (-2.0, 0)
    for lag in range(20):
        n = 290 - lag
        ma = sum(ea[:n]) / n
        mo = sum(eo[lag:lag + n]) / n
        num = sum((ea[i] - ma) * (eo[lag + i] - mo) for i in range(n))
        da = math.sqrt(sum((ea[i] - ma) ** 2 for i in range(n)))
        db = math.sqrt(sum((eo[lag + i] - mo) ** 2 for i in range(n)))
        c = num / (da * db) if da and db else -2.0
        if c > best[0]:
            best = (c, lag)
    c, lag = best
    print(f'  {name}: {c:.4f} at {lag * 20} ms')
PY

echo "files in $WORK"
