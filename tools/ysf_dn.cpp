// See ysf_dn.h. Interleave tables and the whitening sequence are copied from
// ~/Developer/DroidStar ysf.cpp (GPL-2.0-or-later).

#include "ysf_dn.h"

#include "CRCenc.h"
#include "YSFConvolution.h"
#include "YSFFICH.h"

#include <cstring>

namespace ysfdn {
namespace {

const uint8_t kSync[5] = {0xD4, 0x71, 0xC9, 0x63, 0x4D};
const int kSyncLen = 5;   // bytes
const int kFichLen = 25;  // bytes
const int kDataOffset = kSyncLen + kFichLen;

const uint8_t kBitMask[8] = {0x80, 0x40, 0x20, 0x10, 0x08, 0x04, 0x02, 0x01};
#define READ_BIT(p, i) ((p)[(i) >> 3] & kBitMask[(i) & 7])
#define WRITE_BIT(p, i, b) \
    (p)[(i) >> 3] = (b) ? ((p)[(i) >> 3] | kBitMask[(i) & 7]) : ((p)[(i) >> 3] & ~kBitMask[(i) & 7])

const uint32_t kInterleave9_20[180] = {
    0, 40, 80, 120, 160, 200, 240, 280, 320, 2, 42, 82, 122, 162, 202, 242, 282, 322,
    4, 44, 84, 124, 164, 204, 244, 284, 324, 6, 46, 86, 126, 166, 206, 246, 286, 326,
    8, 48, 88, 128, 168, 208, 248, 288, 328, 10, 50, 90, 130, 170, 210, 250, 290, 330,
    12, 52, 92, 132, 172, 212, 252, 292, 332, 14, 54, 94, 134, 174, 214, 254, 294, 334,
    16, 56, 96, 136, 176, 216, 256, 296, 336, 18, 58, 98, 138, 178, 218, 258, 298, 338,
    20, 60, 100, 140, 180, 220, 260, 300, 340, 22, 62, 102, 142, 182, 222, 262, 302, 342,
    24, 64, 104, 144, 184, 224, 264, 304, 344, 26, 66, 106, 146, 186, 226, 266, 306, 346,
    28, 68, 108, 148, 188, 228, 268, 308, 348, 30, 70, 110, 150, 190, 230, 270, 310, 350,
    32, 72, 112, 152, 192, 232, 272, 312, 352, 34, 74, 114, 154, 194, 234, 274, 314, 354,
    36, 76, 116, 156, 196, 236, 276, 316, 356, 38, 78, 118, 158, 198, 238, 278, 318, 358};

// 100 entries: 5 columns of 20, value = 2*i + 40*j
uint32_t kInterleave5_20[100];
struct Init520 {
    Init520() {
        for (int i = 0; i < 100; ++i) kInterleave5_20[i] = 2 * (i / 5) + 40 * (i % 5);
    }
} g_init520;

const uint32_t kInterleave26_4[104] = {
    0, 4, 8, 12, 16, 20, 24, 28, 32, 36, 40, 44, 48, 52, 56, 60, 64, 68, 72, 76, 80, 84, 88, 92, 96, 100,
    1, 5, 9, 13, 17, 21, 25, 29, 33, 37, 41, 45, 49, 53, 57, 61, 65, 69, 73, 77, 81, 85, 89, 93, 97, 101,
    2, 6, 10, 14, 18, 22, 26, 30, 34, 38, 42, 46, 50, 54, 58, 62, 66, 70, 74, 78, 82, 86, 90, 94, 98, 102,
    3, 7, 11, 15, 19, 23, 27, 31, 35, 39, 43, 47, 51, 55, 59, 63, 67, 71, 75, 79, 83, 87, 91, 95, 99, 103};

const uint8_t kWhitening[20] = {0x93, 0xD7, 0x51, 0x21, 0x9C, 0x2F, 0x6C, 0xD0, 0xEF, 0x0F,
                                0xF8, 0x3D, 0xF1, 0x73, 0x20, 0x94, 0xED, 0x1E, 0x7C, 0xD8};

// Voice-channel block: 104 interleaved bits -> 13 whitened bytes.
void deinterleaveVch(const uint8_t* data, int bitOffset, uint8_t vch[13]) {
    std::memset(vch, 0, 13);
    for (int i = 0; i < 104; ++i)
        WRITE_BIT(vch, i, READ_BIT(data, bitOffset + kInterleave26_4[i]) != 0);
    for (int i = 0; i < 13; ++i) vch[i] ^= kWhitening[i];
}

void interleaveVch(const uint8_t vch[13], uint8_t* data, int bitOffset) {
    uint8_t plain[13];
    for (int i = 0; i < 13; ++i) plain[i] = vch[i] ^ kWhitening[i];
    for (int i = 0; i < 104; ++i)
        WRITE_BIT(data, bitOffset + kInterleave26_4[i], READ_BIT(plain, i) != 0);
}

// DCH: five 9-byte pieces spread over the voice area -> 20-byte text.
bool decodeDch(const uint8_t* data, char out[21]) {
    uint8_t dch[45];
    for (int i = 0; i < 5; ++i) std::memcpy(dch + i * 9, data + i * 18, 9);

    CYSFConvolution conv;
    conv.start();
    for (int i = 0; i < 180; ++i) {
        uint32_t n = kInterleave9_20[i];
        conv.decode(READ_BIT(dch, n) ? 1 : 0, READ_BIT(dch, n + 1) ? 1 : 0);
    }
    uint8_t output[23];
    conv.chainback(output, 176);
    if (!CCRC::checkCCITT162(output, 22)) return false;
    for (int i = 0; i < 20; ++i) output[i] ^= kWhitening[i];
    std::memcpy(out, output, 20);
    out[20] = '\0';
    return true;
}

// V/D mode 2: five 5-byte pieces -> 10-byte callsign.
bool decodeDchVd2(const uint8_t* data, char out[21]) {
    uint8_t dch[25];
    for (int i = 0; i < 5; ++i) std::memcpy(dch + i * 5, data + i * 18, 5);

    CYSFConvolution conv;
    conv.start();
    for (int i = 0; i < 100; ++i) {
        uint32_t n = kInterleave5_20[i];
        conv.decode(READ_BIT(dch, n) ? 1 : 0, READ_BIT(dch, n + 1) ? 1 : 0);
    }
    uint8_t output[13];
    conv.chainback(output, 96);
    if (!CCRC::checkCCITT162(output, 12)) return false;
    for (int i = 0; i < 10; ++i) output[i] ^= kWhitening[i];
    std::memcpy(out, output, 10);
    out[10] = '\0';
    std::memset(out + 11, 0, 9);
    return true;
}

void encodeDch(const char in[21], uint8_t* data) {
    uint8_t output[25];
    std::memcpy(output, in, 20);
    for (int i = 0; i < 20; ++i) output[i] ^= kWhitening[i];
    CCRC::addCCITT162(output, 22);
    output[22] = 0;

    uint8_t convolved[45];
    CYSFConvolution conv;
    conv.encode(output, convolved, 180);

    uint8_t bytes[45] = {};
    int j = 0;
    for (int i = 0; i < 180; ++i) {
        uint32_t n = kInterleave9_20[i];
        bool s0 = READ_BIT(convolved, j) != 0;
        ++j;
        bool s1 = READ_BIT(convolved, j) != 0;
        ++j;
        WRITE_BIT(bytes, n, s0);
        WRITE_BIT(bytes, n + 1, s1);
    }
    for (int i = 0; i < 5; ++i) std::memcpy(data + i * 18, bytes + i * 9, 9);
}

}  // namespace

bool decode(const uint8_t payload[kPayload], Payload& out) {
    CYSFFICH fich;
    if (!fich.decode(payload)) return false;
    out.fichOk = true;
    out.fi = fich.getFI();
    out.dt = fich.getDT();
    out.fn = fich.getFN();
    out.ft = fich.getFT();
    out.dgid = fich.getDGId();
    out.voip = fich.getVoIP();
    if (out.dt != 0 && out.dt != 2) return false;  // V/D mode 1 or 2

    const uint8_t* data = payload + kDataOffset;
    bool dchOk = (out.dt == 2) ? decodeDchVd2(data, out.dch) : decodeDch(data, out.dch);
    if (!dchOk) out.dch[0] = '\0';

    for (int j = 0; j < kBlocks; ++j) {
        uint8_t vch[13];
        deinterleaveVch(data, 40 + 144 * j, vch);

        uint32_t a = 0, b = 0, c = 0;
        for (int i = 0; i < 12; ++i) a = (a << 1) | (READ_BIT(vch, 3 * i + 1) ? 1 : 0);
        for (int i = 0; i < 12; ++i) b = (b << 1) | (READ_BIT(vch, 3 * (i + 12) + 1) ? 1 : 0);
        for (int i = 0; i < 3; ++i) c = (c << 1) | (READ_BIT(vch, 3 * (i + 24) + 1) ? 1 : 0);
        for (int i = 0; i < 22; ++i) c = (c << 1) | (READ_BIT(vch, i + 81) ? 1 : 0);

        for (int i = 0; i < 12; ++i) out.ambe[j][i] = (a >> (11 - i)) & 1;
        for (int i = 0; i < 12; ++i) out.ambe[j][12 + i] = (b >> (11 - i)) & 1;
        for (int i = 0; i < 25; ++i) out.ambe[j][24 + i] = (c >> (24 - i)) & 1;
    }
    return true;
}

void encode(const Payload& in, uint8_t payload[kPayload]) {
    std::memset(payload, 0, kPayload);
    std::memcpy(payload, kSync, sizeof kSync);

    CYSFFICH fich;
    fich.setFI(in.fi);
    fich.setDT(in.dt);
    fich.setFN(in.fn);
    fich.setFT(in.ft);
    fich.setVoIP(in.voip);
    fich.setDGId(in.dgid);
    fich.setCS(2);
    fich.setCM(0);
    fich.setBN(0);
    fich.setBT(0);
    fich.setDev(0);
    fich.setMR(0);
    fich.setSQL(0);
    // NB: in this FICH layout the "SQ" byte *is* the DG-ID (low 7 bits of
    // m_fich[3]); setSQ() would clear it, so setDGId() is the only writer.
    fich.encode(payload);

    uint8_t* data = payload + kDataOffset;
    // NOTE: the DCH (callsign) pieces as read by the reference decoder overlap
    // the VCH region (bytes 5..8 of each 18-byte section). Until that is
    // resolved against a real capture, the encoder leaves the DCH zeroed
    // rather than writing over the voice data.
    (void)encodeDch;

    for (int j = 0; j < kBlocks; ++j) {
        uint32_t a = 0, b = 0, c = 0;
        for (int i = 0; i < 12; ++i) a = (a << 1) | in.ambe[j][i];
        for (int i = 0; i < 12; ++i) b = (b << 1) | in.ambe[j][12 + i];
        for (int i = 0; i < 25; ++i) c = (c << 1) | in.ambe[j][24 + i];

        uint8_t vch[13] = {};
        for (int i = 0; i < 12; ++i) WRITE_BIT(vch, 3 * i + 1, (a >> (11 - i)) & 1);
        for (int i = 0; i < 12; ++i) WRITE_BIT(vch, 3 * (i + 12) + 1, (b >> (11 - i)) & 1);
        for (int i = 0; i < 3; ++i) WRITE_BIT(vch, 3 * (i + 24) + 1, (c >> (24 - i)) & 1);
        for (int i = 0; i < 22; ++i) WRITE_BIT(vch, i + 81, (c >> (21 - i)) & 1);
        interleaveVch(vch, data, 40 + 144 * j);
    }
}

}  // namespace ysfdn
