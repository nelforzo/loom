// ysf_dn — the YSF "V/D mode 1" (DN) 120-byte payload layer.
//
// Layout (as used by the network datagram payload, see third_party/ysf/README):
//   [0..4]   sync            (0xD4 0x71 0xC9 0x63 0x4D)
//   [5..29]  FICH            (25 bytes, Viterbi + Golay + CRC)
//   [30..]   voice area      (90 bytes = 5 sections of 144 bits)
//              each section: 40 bits (sync/EMB) + 104 bits interleaved VCH
//
// Interleave tables and the whitening sequence are copied from
// ~/Developer/DroidStar ysf.cpp (GPL-2.0-or-later), same source as
// third_party/ysf.
//
// Only V/D mode 1 (dt == 0, AMBE+2) is implemented. Mode 2 and the VW (IMBE)
// mode are not; the decoder refuses them instead of guessing.

#ifndef YSF_DN_H
#define YSF_DN_H

#include <cstdint>

namespace ysfdn {

constexpr int kPayload = 120;
constexpr int kAmbeBits = 49;
constexpr int kBlocks = 5;

struct Payload {
    bool fichOk = false;
    uint8_t fi = 0, dt = 0, fn = 0, ft = 0, dgid = 0;
    bool voip = false;
    char dch[21] = {};        // first 10 = one callsign, next 10 = the other
    uint8_t ambe[kBlocks][kAmbeBits] = {};
};

// Returns false for a bad FICH or an unsupported mode.
bool decode(const uint8_t payload[kPayload], Payload& out);

// Inverse of decode(), for round-trip tests. Produces a valid FICH and DCH.
void encode(const Payload& in, uint8_t payload[kPayload]);

}  // namespace ysfdn

#endif
