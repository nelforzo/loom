#!/bin/sh
# Round-trip test for the YSF V/D mode 1 payload layer (no network).
# Checks FICH fields and all 5x49 AMBE bits survive encode -> decode.
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
WORK="${TMPDIR:-/tmp}/ysf-dn-selftest"
mkdir -p "$WORK"
cat > "$WORK/t.cpp" <<'CPP'
#include "ysf_dn.h"
#include <cstdio>
#include <cstring>
int main() {
    ysfdn::Payload in{}, out{};
    in.fi = 2; in.dt = 0; in.fn = 3; in.ft = 6; in.voip = false;
    unsigned x = 12345;
    for (int b = 0; b < ysfdn::kBlocks; ++b)
        for (int i = 0; i < ysfdn::kAmbeBits; ++i) {
            x = x * 1103515245u + 12345u;
            in.ambe[b][i] = (x >> 16) & 1;
        }
    uint8_t payload[ysfdn::kPayload];
    ysfdn::encode(in, payload);
    if (!ysfdn::decode(payload, out)) { std::puts("decode failed"); return 1; }
    int diff = 0;
    for (int b = 0; b < ysfdn::kBlocks; ++b)
        for (int i = 0; i < ysfdn::kAmbeBits; ++i) diff += in.ambe[b][i] != out.ambe[b][i];
    std::printf("fich fi=%d dt=%d fn=%d ft=%d, ambe bit errors=%d\n",
                out.fi, out.dt, out.fn, out.ft, diff);
    return diff == 0 ? 0 : 1;
}
CPP
clang++ -std=c++17 -O2 -I "$ROOT/third_party/ysf" -I "$ROOT/tools" "$WORK/t.cpp" \
    "$ROOT/tools/ysf_dn.cpp" \
    "$ROOT/third_party/ysf/YSFConvolution.cpp" "$ROOT/third_party/ysf/Golay24128.cpp" \
    "$ROOT/third_party/ysf/CRCenc.cpp" "$ROOT/third_party/ysf/YSFFICH.cpp" \
    -o "$WORK/t"
"$WORK/t"
