#!/bin/sh
# Automated receive-only reflector check.
#
# Walks a short list of public YSF reflectors until one of them delivers voice
# datagrams, saving every attempt under artifacts/ysf-captures/ (git-ignored).
# The callsign comes only from YSF_CALLSIGN and is never written to disk.
#
# Usage:
#   YSF_CALLSIGN=JA1ABC tools/ysf_scan.sh [--seconds N] [--want N] [--hosts "h:p ..."]
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
VENDOR="$ROOT/artifacts/vendor/mbevocoder"
WORK="$ROOT/artifacts/ysf-captures"
SECONDS_PER_HOST=60
WANT=4
HOSTS="94.72.113.36:42000 161.97.73.43:42000 153.227.62.147:42000 27.91.233.142:42000 153.127.50.48:42000"

while [ $# -gt 0 ]; do
    case "$1" in
        --seconds) SECONDS_PER_HOST=$2; shift 2 ;;
        --want)    WANT=$2; shift 2 ;;
        --hosts)   HOSTS=$2; shift 2 ;;
        *) echo "unknown option $1" >&2; exit 2 ;;
    esac
done

if [ -z "${YSF_CALLSIGN:-}" ]; then
    echo "YSF_CALLSIGN is not set; refusing to connect without a station identity" >&2
    exit 2
fi

if [ ! -d "$VENDOR" ]; then
    mkdir -p "$ROOT/artifacts/vendor"
    git clone --depth 1 https://github.com/srcejon/mbevocoder.git "$VENDOR"
fi
if [ ! -f "$VENDOR/build/libmbevocoder.a" ]; then
    cmake -S "$VENDOR" -B "$VENDOR/build" -DCMAKE_BUILD_TYPE=Release \
        -DMBEVOCODER_BUILD_TOOLS=OFF -DMBEVOCODER_BUILD_TESTS=OFF >/dev/null
    cmake --build "$VENDOR/build" --target mbevocoder -j8 >/dev/null
fi

BIN="$WORK/ysf_rx"
mkdir -p "$WORK"
clang++ -std=c++17 -O2 "$ROOT/tools/ysf_rx.cpp" "$ROOT/tools/ysf_dn.cpp" \
    "$ROOT/app/engine.cpp" "$ROOT/app/ysfcore.cpp" \
    "$ROOT/third_party/ysf/YSFConvolution.cpp" "$ROOT/third_party/ysf/Golay24128.cpp" \
    "$ROOT/third_party/ysf/CRCenc.cpp" "$ROOT/third_party/ysf/YSFFICH.cpp" \
    -I "$VENDOR/include" -I "$VENDOR/build/include" -I "$ROOT/tools" -I "$ROOT/third_party/ysf" -I "$ROOT/app" \
    "$VENDOR/build/libmbevocoder.a" -framework AudioToolbox -o "$BIN"

STAMP=$(date +%Y%m%d-%H%M%S)
echo "scan $STAMP: ${SECONDS_PER_HOST}s per host, stopping at $WANT voice datagrams"
printf '%-22s %6s %6s %8s  %s\n' host voice other secs result

BEST=""
for hp in $HOSTS; do
    host=${hp%:*}
    port=${hp#*:}
    tag=$(echo "$hp" | tr ':' '_')
    out="$WORK/${STAMP}_${tag}.ysfd"
    log="$WORK/${STAMP}_${tag}.log"
    start=$(date +%s)
    debug=0
    if "$BIN" connect --host "$host" --port "$port" --record "$out" --log "$log" \
            --seconds "$SECONDS_PER_HOST" --count "$WANT" >/tmp/ysf_scan_out.$$ 2>&1; then
        debug=0
    else
        debug=$?
    fi
    secs=$(( $(date +%s) - start ))
    voice=$(($(stat -f%z "$out" 2>/dev/null || echo 0) / 155))
    other=$(wc -l < "$log" 2>/dev/null || echo 0)
    [ "$voice" -gt 0 ] && other=$((other - voice))
    cause="-"
    if [ "$voice" -ge "$WANT" ]; then cause="got voice"
    elif [ "$other" -gt 0 ]; then cause="idle (status replies only)"
    else cause="no reply"; fi
    printf '%-22s %6s %6s %8s  %s\n' "$hp" "$voice" "$other" "$secs" "$cause"
    if [ -z "$BEST" ] || [ "$voice" -gt "$(($(stat -f%z "$BEST" 2>/dev/null || echo 0) / 155))" ]; then
        BEST="$out"
    fi
    if [ "$voice" -ge "$WANT" ]; then break; fi
done
rm -f /tmp/ysf_scan_out.$$

[ -n "$BEST" ] || { echo "nothing recorded"; exit 1; }
voice=$(($(stat -f%z "$BEST" 2>/dev/null || echo 0) / 155))
if [ "$voice" -eq 0 ]; then
    echo "no voice captured on any host; captures and logs are in $WORK"
    exit 1
fi
wav="${BEST%.ysfd}.wav"
echo "best capture: $BEST ($voice datagrams)"
"$BIN" rx "$BEST" "$wav"
echo "audio: $wav"
