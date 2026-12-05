// ysf_rx — YSF receive-path CLI.
//
//   gen      PCM WAV -> synthetic or real YSFD datagram file
//   rx       datagram file -> WAV (jitter buffer + AMBE+2 decode)
//   selftest gen + clean/reordered/lossy decode, reporting correlation
//   loopback a fake reflector for local tests
//   connect  live receive only: record datagrams (no audio)
//   play     live receive and play through CoreAudio (shared engine with the app)
//
// The decode/jitter/audio machinery comes from app/engine.{h,cpp}; `play` drives
// the same engine the menu-bar app uses (app/ysfcore.{h,cpp}). No callsign is
// ever written anywhere: `connect` and `play` read YSF_CALLSIGN.

#include <mbevocoder/mbevocoder.h>

#include "engine.h"
#include "ysf_dn.h"
#include "ysfcore.h"

#include <arpa/inet.h>
#include <netdb.h>
#include <sys/select.h>
#include <sys/socket.h>
#include <unistd.h>

#include <algorithm>
#include <cmath>
#include <csignal>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <string>
#include <vector>

namespace {

constexpr size_t kDatagram = 155;
constexpr size_t kHeader = 35;
constexpr size_t kPayload = 120;
constexpr size_t kBlocks = 5;
constexpr size_t kBlock = 24;
constexpr size_t kAmbeBytes = 9;
constexpr int kFrameSamples = eng::kFrameSamples;

volatile std::sig_atomic_t g_stop = 0;
extern "C" void onSigInt(int) { g_stop = 1; }

// --------------------------------------------------------------------------
// WAV helpers
// --------------------------------------------------------------------------
struct Wav {
    std::vector<int16_t> pcm;
    uint32_t rate = 8000;
};

bool readWav(const char* path, Wav& out) {
    FILE* f = std::fopen(path, "rb");
    if (!f) return false;
    uint8_t h[44];
    if (std::fread(h, 1, sizeof h, f) != sizeof h || std::memcmp(h, "RIFF", 4) ||
        std::memcmp(h + 8, "WAVE", 4)) {
        std::fclose(f);
        return false;
    }
    out.rate = h[24] | (h[25] << 8) | (h[26] << 16) | (uint32_t(h[27]) << 24);
    uint16_t channels = h[22] | (h[23] << 8);
    uint16_t bits = h[34] | (h[35] << 8);
    if (channels != 1 || bits != 16) {
        std::fprintf(stderr, "wav must be mono 16-bit (got %u ch %u bit)\n", channels, bits);
        std::fclose(f);
        return false;
    }
    std::fseek(f, 0, SEEK_END);
    long size = std::ftell(f);
    std::fseek(f, 44, SEEK_SET);
    out.pcm.resize(size_t((size - 44) / 2));
    std::fread(out.pcm.data(), 2, out.pcm.size(), f);
    std::fclose(f);
    return true;
}

bool writeWav(const char* path, const std::vector<int16_t>& pcm, uint32_t rate) {
    FILE* f = std::fopen(path, "wb");
    if (!f) return false;
    uint32_t data = uint32_t(pcm.size() * 2);
    uint32_t riff = 36 + data;
    auto u32 = [&](uint32_t v) { std::fwrite(&v, 4, 1, f); };
    auto u16 = [&](uint16_t v) { std::fwrite(&v, 2, 1, f); };
    std::fwrite("RIFF", 1, 4, f);
    u32(riff);
    std::fwrite("WAVEfmt ", 1, 8, f);
    u32(16);
    u16(1);
    u16(1);
    u32(rate);
    u32(rate * 2);
    u16(2);
    u16(16);
    std::fwrite("data", 1, 4, f);
    u32(data);
    std::fwrite(pcm.data(), 2, pcm.size(), f);
    std::fclose(f);
    return true;
}

// --------------------------------------------------------------------------
// Datagram packing
// --------------------------------------------------------------------------
void setCall(char* dst, const std::string& call) {
    std::memset(dst, ' ', 10);
    std::memcpy(dst, call.data(), std::min<size_t>(10, call.size()));
}

void packDatagram(uint8_t* d, uint8_t seq, const std::string& src, const std::string& dst,
                  const uint8_t ambe[kBlocks][kAmbeBytes], const uint8_t* payload) {
    std::memset(d, 0, kDatagram);
    std::memcpy(d, "YSFD", 4);
    setCall(reinterpret_cast<char*>(d + 4), src);
    setCall(reinterpret_cast<char*>(d + 14), src);
    setCall(reinterpret_cast<char*>(d + 24), dst);
    d[34] = uint8_t((seq & 0x7f) << 1);
    if (payload) {
        std::memcpy(d + kHeader, payload, kPayload);
    } else {
        for (size_t i = 0; i < kBlocks; ++i)
            std::memcpy(d + kHeader + i * kBlock, ambe[i], kAmbeBytes);
    }
}

// --------------------------------------------------------------------------
// gen: WAV -> YSFD file
// --------------------------------------------------------------------------
bool gen(const char* wav, const char* out, const std::string& src, const std::string& dst,
         bool ysf) {
    Wav in;
    if (!readWav(wav, in)) return false;
    if (in.rate != 8000) {
        std::fprintf(stderr, "input must be 8 kHz (got %u)\n", in.rate);
        return false;
    }
    mbe_encoder* enc = mbe_encoderCreate(MBE_RATE_AMBE3600x2450, nullptr);
    if (!enc) return false;
    FILE* f = std::fopen(out, "wb");
    if (!f) return false;

    uint8_t seq = 0;
    size_t frames = in.pcm.size() / kFrameSamples;
    static const short zero[kFrameSamples] = {};
    for (size_t base = 0; base < frames; base += kBlocks) {
        uint8_t ambe[kBlocks][kAmbeBytes] = {};
        uint8_t payload[kPayload] = {};
        ysfdn::Payload p{};
        p.fi = 2;
        p.dt = 2;  // V/D mode 2, what the live reflectors send
        p.ft = 6;
        for (size_t i = 0; i < kBlocks; ++i) {
            const short* block = base + i < frames ? &in.pcm[(base + i) * kFrameSamples] : zero;
            if (ysf) {
                char d[88] = {};
                int b[9] = {};
                mbe_encoderEncodeParms(enc, block, d, b);
                for (int k = 0; k < ysfdn::kAmbeBits; ++k) p.ambe[i][k] = uint8_t(d[k]);
            } else {
                mbe_encoderEncodeDvsi(enc, block, ambe[i]);
            }
        }
        uint8_t d[kDatagram];
        if (ysf) {
            p.fn = uint8_t(seq % 7);
            ysfdn::encode(p, payload);
            packDatagram(d, seq++, src, dst, nullptr, payload);
        } else {
            packDatagram(d, seq++, src, dst, ambe, nullptr);
        }
        std::fwrite(d, 1, kDatagram, f);
    }
    mbe_encoderDestroy(enc);
    std::fclose(f);
    std::printf("%zu frames -> %zu datagrams\n", frames, (frames + kBlocks - 1) / kBlocks);
    return true;
}

// --------------------------------------------------------------------------
// rx: YSFD file -> WAV
// --------------------------------------------------------------------------
struct Counters {
    size_t frames = 0, silence = 0, good = 0;
    int dgid = -1;
    std::string src, dst;
};

bool rx(const char* in, const char* out, int delay, bool shuffle, bool drop, bool ysf) {
    FILE* f = std::fopen(in, "rb");
    if (!f) return false;
    std::vector<std::vector<uint8_t>> dgrams;
    uint8_t d[kDatagram];
    while (std::fread(d, 1, kDatagram, f) == kDatagram) dgrams.emplace_back(d, d + kDatagram);
    std::fclose(f);

    if (shuffle && dgrams.size() > 4) {
        for (size_t i = 0; i + 1 < dgrams.size(); i += 2) std::swap(dgrams[i], dgrams[i + 1]);
        if (dgrams.size() > 10) dgrams.insert(dgrams.begin() + 5, dgrams[4]);
    }
    if (drop && dgrams.size() > 20) dgrams.erase(dgrams.begin() + 15);

    std::vector<int16_t> pcm;
    Counters c;
    eng::Decoder decoder;
    eng::Jitter jitter(delay);

    // Synthetic layout: 5 x 24-byte blocks, AMBE-3000R bytes first.
    struct Synth {
        mbe_parms cur{}, prev{}, prevEnh{};
        Synth() { mbe_initMbeParms(&cur, &prev, &prevEnh); }
        bool decode(const uint8_t* payload, int16_t out[kBlocks * kFrameSamples]) {
            for (size_t b = 0; b < kBlocks; ++b) {
                char bits[72], fr[4][24], dd[49];
                const uint8_t* a = payload + b * kBlock;
                for (int i = 0; i < 72; ++i) bits[i] = (a[i / 8] >> (7 - (i & 7))) & 1;
                if (mbe_ambeFrameFromBits(MBE_LAYOUT_DMR, bits, fr) != 0) return false;
                mbe_process_result r{};
                mbe_processAmbe3600x2450Frame(out + b * kFrameSamples, &r, fr, dd, &cur, &prev,
                                              &prevEnh);
            }
            return true;
        }
    } synth;

    auto silenceFrame = [&] {
        pcm.insert(pcm.end(), kFrameSamples, 0);
        ++c.silence;
    };

    auto deliver = [&](const uint8_t* payload) {
        int16_t out[kBlocks * kFrameSamples];
        bool ok = ysf ? decoder.decode(payload, out) : synth.decode(payload, out);
        if (!ok) {
            for (size_t i = 0; i < kBlocks; ++i) silenceFrame();
            return;
        }
        ++c.good;
        pcm.insert(pcm.end(), out, out + kBlocks * kFrameSamples);
        c.frames += kBlocks;
        if (ysf) {
            const auto& info = decoder.lastInfo();
            if (c.dgid < 0) c.dgid = info.dgid;
            if (info.fn <= 1 && info.dch[0]) {
                std::string who(info.dch, strnlen(info.dch, 10));
                while (!who.empty() && who.back() == ' ') who.pop_back();
                bool alpha = false;
                for (char ch : who) alpha = alpha || (ch > ' ');
                if (alpha) (info.fn == 0 ? c.dst : c.src) = who;
            }
        }
    };

    size_t bad = 0;
    for (auto& g : dgrams) {
        if (std::memcmp(g.data(), "YSFD", 4) != 0) {
            ++bad;
            continue;
        }
        jitter.push(uint8_t(g[34] >> 1), g.data() + kHeader, deliver, silenceFrame);
    }
    jitter.flush(deliver, silenceFrame);
    if (bad) std::fprintf(stderr, "skipped %zu non-YSFD datagrams\n", bad);

    std::printf("decoded %zu frames (%zu datagrams with good FICH), %zu silence frames, %.2f s\n",
                c.frames, c.good, c.silence, double(pcm.size()) / 8000.0);
    if (!c.src.empty()) std::printf("source: %s\n", c.src.c_str());
    if (!c.dst.empty()) std::printf("destination: %s\n", c.dst.c_str());
    if (c.dgid >= 0) std::printf("DG-ID: %d\n", c.dgid);
    return writeWav(out, pcm, 8000);
}

// --------------------------------------------------------------------------
// selftest
// --------------------------------------------------------------------------
double envelopeCorrelation(const char* aPath, const char* bPath) {
    Wav a, b;
    if (!readWav(aPath, a) || !readWav(bPath, b)) return -2;
    auto env = [](const Wav& w) {
        std::vector<double> e;
        for (size_t i = 0; i + kFrameSamples <= w.pcm.size(); i += kFrameSamples) {
            double s = 0;
            for (int j = 0; j < kFrameSamples; ++j) s += double(w.pcm[i + j]) * w.pcm[i + j];
            e.push_back(std::sqrt(s / kFrameSamples));
        }
        return e;
    };
    std::vector<double> ea = env(a), eb = env(b);
    double best = -2;
    for (int lag = 0; lag < 10; ++lag) {
        size_t n = std::min(ea.size(), eb.size() - size_t(lag));
        if (n < 10) break;
        double ma = 0, mb = 0;
        for (size_t i = 0; i < n; ++i) {
            ma += ea[i];
            mb += eb[i + lag];
        }
        ma /= n;
        mb /= n;
        double num = 0, da = 0, db = 0;
        for (size_t i = 0; i < n; ++i) {
            num += (ea[i] - ma) * (eb[i + lag] - mb);
            da += (ea[i] - ma) * (ea[i] - ma);
            db += (eb[i + lag] - mb) * (eb[i + lag] - mb);
        }
        if (da > 0 && db > 0) best = std::max(best, num / std::sqrt(da * db));
    }
    return best;
}

// --------------------------------------------------------------------------
// loopback reflector
// --------------------------------------------------------------------------
int loopbackCmd(const char* in, int port) {
    FILE* f = std::fopen(in, "rb");
    if (!f) return 1;
    struct addrinfo hints{}, *res = nullptr;
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_DGRAM;
    hints.ai_flags = AI_PASSIVE;
    char portStr[8];
    std::snprintf(portStr, sizeof portStr, "%d", port);
    if (getaddrinfo(nullptr, portStr, &hints, &res) != 0) {
        std::fclose(f);
        return 1;
    }
    int fd = ::socket(res->ai_family, res->ai_socktype, res->ai_protocol);
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
    if (fd < 0 || ::bind(fd, res->ai_addr, res->ai_addrlen) != 0) {
        std::fprintf(stderr, "cannot bind port %d\n", port);
        std::fclose(f);
        return 1;
    }
    freeaddrinfo(res);
    std::signal(SIGINT, onSigInt);
    std::printf("loopback reflector on 127.0.0.1:%d\n", port);

    uint8_t buf[2048];
    struct sockaddr_storage peer{};
    socklen_t peerLen = sizeof peer;
    if (::recvfrom(fd, buf, sizeof buf, 0, reinterpret_cast<sockaddr*>(&peer), &peerLen) <= 0) {
        std::fclose(f);
        return 1;
    }
    uint8_t d[kDatagram];
    int sent = 0;
    while (!g_stop && std::fread(d, 1, kDatagram, f) == kDatagram) {
        ::sendto(fd, d, kDatagram, 0, reinterpret_cast<sockaddr*>(&peer), peerLen);
        ++sent;
        ::usleep(100000);  // 10 datagrams per second, as a YSF stream
    }
    std::fclose(f);
    ::close(fd);
    std::printf("loopback sent %d datagrams\n", sent);
    return 0;
}

// --------------------------------------------------------------------------
// connect: record only
// --------------------------------------------------------------------------
int connectCmd(const char* host, int port, const char* record, int want, int seconds,
               const char* logPath) {
    const char* env = std::getenv("YSF_CALLSIGN");
    if (!env || !*env) {
        std::fprintf(stderr, "YSF_CALLSIGN is not set; refusing to connect without a station identity\n");
        return 2;
    }
    std::string callsign = env;
    if (callsign.size() > 10) callsign.resize(10);

    int fd = eng::openUdp(host, port);
    if (fd < 0) {
        std::fprintf(stderr, "cannot reach %s:%d\n", host, port);
        return 1;
    }
    FILE* out = record && *record ? std::fopen(record, "wb") : nullptr;
    FILE* log = logPath && *logPath ? std::fopen(logPath, "a") : nullptr;
    if (record && *record && !out) {
        std::fprintf(stderr, "cannot open %s\n", record);
        return 1;
    }

    std::signal(SIGINT, onSigInt);
    std::printf("connected %s:%d as %s (receive only)\n", host, port, callsign.c_str());
    eng::sendYsflp(fd, callsign.data(), callsign.size());

    const time_t started = time(nullptr);
    time_t lastPing = started, lastReport = started;
    int got = 0, other = 0;
    uint8_t buf[2048];
    while (!g_stop && (want <= 0 || got < want) &&
           (seconds <= 0 || time(nullptr) - started < seconds)) {
        fd_set rfds;
        FD_ZERO(&rfds);
        FD_SET(fd, &rfds);
        struct timeval tv{0, 200000};
        if (::select(fd + 1, &rfds, nullptr, nullptr, &tv) > 0) {
            ssize_t r = ::recv(fd, buf, sizeof buf, 0);
            if (r <= 0) continue;
            if (log) {
                std::fprintf(log, "%ld %zd ", long(time(nullptr)), r);
                for (ssize_t i = 0; i < r; ++i) std::fprintf(log, "%02X", buf[i]);
                std::fprintf(log, "\n");
                std::fflush(log);
            }
            if (r == 155 && std::memcmp(buf, "YSFD", 4) == 0) {
                if (out) std::fwrite(buf, 1, 155, out);
                if (got == 0) {
                    ysfdn::Payload p;
                    if (ysfdn::decode(buf + 35, p)) {
                        std::string who(p.dch, strnlen(p.dch, 10));
                        while (!who.empty() && who.back() == ' ') who.pop_back();
                        std::printf("  voice started (fi=%d fn=%d), DCH '%s'\n", p.fi, p.fn,
                                    who.c_str());
                    } else {
                        std::printf("  voice started (payload did not decode)\n");
                    }
                    std::fflush(stdout);
                }
                ++got;
            } else {
                if (other < 4) {
                    std::printf("  other packet: %zd bytes:", r);
                    for (ssize_t i = 0; i < r && i < 16; ++i) std::printf(" %02X", buf[i]);
                    std::printf("\n");
                    std::fflush(stdout);
                }
                ++other;
            }
        }
        if (time(nullptr) - lastPing >= 5) {
            eng::sendYsflp(fd, callsign.data(), callsign.size());
            lastPing = time(nullptr);
        }
        if (time(nullptr) - lastReport >= 10) {
            std::printf("  ... %d datagrams so far, still listening\n", got);
            std::fflush(stdout);
            lastReport = time(nullptr);
        }
        if (out) std::fflush(out);
    }
    if (out) std::fclose(out);
    if (log) std::fclose(log);
    ::close(fd);
    std::printf("%s: recorded %d voice datagrams (%d other)\n", g_stop ? "interrupted" : "stopped",
                got, other);
    return got > 0 ? 0 : 1;
}

// --------------------------------------------------------------------------
// play: live decode through the shared engine
// --------------------------------------------------------------------------
int playCmd(const char* host, int port, const char* callsign, int delay, int room, float gain) {
    YsfCore* core = ysf_create(callsign);
    ysf_set_delay(core, delay);
    if (room >= 0) ysf_set_room(core, room);
    ysf_set_gain(core, gain);
    int rc = ysf_start(core, host, port);
    if (rc != 0) {
        std::fprintf(stderr, rc == -2 ? "callsign required\n" : "cannot start\n");
        ysf_destroy(core);
        return 1;
    }
    std::signal(SIGINT, onSigInt);
    std::printf("listening on %s:%d as %s%s\n", host, port, callsign,
                room >= 0 ? (" (announcing DG-ID " + std::to_string(room) + ")").c_str() : "");

    char status[64] = {0}, source[64] = {0};
    bool announced = false;
    time_t voiceAt = 0, lastReport = time(nullptr);
    while (!g_stop) {
        ::usleep(200000);
        ysf_get_status(core, status, sizeof status);
        ysf_get_source(core, source, sizeof source);
        if (!announced && std::strcmp(status, "listening") == 0) {
            if (!voiceAt) voiceAt = time(nullptr);
            if (source[0] || time(nullptr) - voiceAt >= 2) {
                if (source[0])
                    std::printf("  voice started, DCH '%s'\n", source);
                else
                    std::printf("  voice started\n");
                std::fflush(stdout);
                announced = true;
            }
        }
        if (time(nullptr) - lastReport >= 10) {
            std::printf("  ... %d datagrams, %d frames played\n", ysf_get_packets(core),
                        ysf_get_frames(core));
            std::fflush(stdout);
            lastReport = time(nullptr);
        }
    }
    int got = ysf_get_packets(core);
    ysf_stop(core);
    ysf_destroy(core);
    std::printf("%s: %d datagrams\n", g_stop ? "interrupted" : "stopped", got);
    return got > 0 ? 0 : 1;
}

}  // namespace

int main(int argc, char** argv) {
    if (argc < 3) {
        std::fprintf(stderr, "%s", R"(usage:
  ysf_rx gen  in.wav out.ysfd [--src CALL] [--dst CALL] [--payload ysf|synthetic]
  ysf_rx rx   in.ysfd out.wav [--delay N] [--shuffle] [--drop] [--payload ysf|synthetic]
  ysf_rx selftest in.wav [--delay N] [--payload ysf|synthetic]
  ysf_rx loopback in.ysfd [--port N, default 42000]
  ysf_rx connect --host H [--port N, default 42000] [--record out.ysfd] [--count K]
                 [--seconds N] [--log packets.log]
  ysf_rx play    --host H [--port N, default 42000] [--delay N] [--room DGID] [--gain X]
                 (callsign from YSF_CALLSIGN; live decode to the audio output)
)");
        return 2;
    }
    std::string cmd = argv[1];
    int delay = 4;
    bool shuffle = false, drop = false, ysf = true;
    std::string src = "N0CALL", dst = "ALL";
    for (int i = 3; i < argc; ++i) {
        std::string a = argv[i];
        if (a == "--delay" && i + 1 < argc) delay = std::atoi(argv[++i]);
        else if (a == "--src" && i + 1 < argc) src = argv[++i];
        else if (a == "--dst" && i + 1 < argc) dst = argv[++i];
        else if (a == "--shuffle") shuffle = true;
        else if (a == "--drop") drop = true;
        else if (a == "--payload" && i + 1 < argc) ysf = std::string(argv[++i]) != "synthetic";
    }

    if (cmd == "gen") return gen(argv[2], argv[3], src, dst, ysf) ? 0 : 1;
    if (cmd == "rx") return rx(argv[2], argv[3], delay, shuffle, drop, ysf) ? 0 : 1;

    if (cmd == "loopback") {
        int port = 42000;
        for (int i = 3; i + 1 < argc; ++i)
            if (std::string(argv[i]) == "--port") port = std::atoi(argv[++i]);
        return loopbackCmd(argv[2], port);
    }

    if (cmd == "connect") {
        const char* host = nullptr;
        const char* record = nullptr;
        const char* logPath = nullptr;
        int port = 42000, count = 0, seconds = 0;
        bool portSet = false;
        for (int i = 2; i + 1 < argc; ++i) {
            std::string a = argv[i];
            if (a == "--host") host = argv[++i];
            else if (a == "--port") { port = std::atoi(argv[++i]); portSet = true; }
            else if (a == "--record") record = argv[++i];
            else if (a == "--count") count = std::atoi(argv[++i]);
            else if (a == "--seconds") seconds = std::atoi(argv[++i]);
            else if (a == "--log") logPath = argv[++i];
        }
        if (!host) {
            std::fprintf(stderr, "connect needs --host\n");
            return 2;
        }
        std::string h = host;
        if (!portSet) {
            size_t c = h.rfind(':');
            if (c != std::string::npos && c + 1 < h.size() && h.find(':') == c) {
                int p = std::atoi(h.c_str() + c + 1);
                if (p > 0 && p < 65536) { port = p; h.resize(c); }
            }
        }
        return connectCmd(h.c_str(), port, record, count, seconds, logPath);
    }

    if (cmd == "play") {
        const char* env = std::getenv("YSF_CALLSIGN");
        if (!env || !*env) {
            std::fprintf(stderr, "YSF_CALLSIGN is not set; refusing to connect\n");
            return 2;
        }
        const char* host = nullptr;
        int port = 42000, pd = 3, room = -1;
        float gain = 12.0f;
        bool portSet = false;
        for (int i = 2; i + 1 < argc; ++i) {
            std::string a = argv[i];
            if (a == "--host") host = argv[++i];
            else if (a == "--port") { port = std::atoi(argv[++i]); portSet = true; }
            else if (a == "--delay") pd = std::atoi(argv[++i]);
            else if (a == "--room") room = std::atoi(argv[++i]);
            else if (a == "--gain") gain = float(std::atof(argv[++i]));
        }
        if (!host) {
            std::fprintf(stderr, "play needs --host\n");
            return 2;
        }
        std::string h = host;
        if (!portSet) {
            size_t c = h.rfind(':');
            if (c != std::string::npos && c + 1 < h.size() && h.find(':') == c) {
                int p = std::atoi(h.c_str() + c + 1);
                if (p > 0 && p < 65536) { port = p; h.resize(c); }
            }
        }
        return playCmd(h.c_str(), port, env, pd, room, gain);
    }

    if (cmd == "selftest") {
        std::string tmp = std::string(argv[2]) + ".ysfd";
        if (!gen(argv[2], tmp.c_str(), src, dst, ysf)) return 1;
        if (!rx(tmp.c_str(), "/tmp/ysf_rx_clean.wav", delay, false, false, ysf)) return 1;
        if (!rx(tmp.c_str(), "/tmp/ysf_rx_jitter.wav", delay, true, false, ysf)) return 1;
        if (!rx(tmp.c_str(), "/tmp/ysf_rx_loss.wav", delay, false, true, ysf)) return 1;
        std::printf("envelope correlation vs input: clean %.4f, reordered+dup %.4f\n",
                    envelopeCorrelation(argv[2], "/tmp/ysf_rx_clean.wav"),
                    envelopeCorrelation(argv[2], "/tmp/ysf_rx_jitter.wav"));
        return 0;
    }
    std::fprintf(stderr, "unknown command\n");
    return 2;
}
