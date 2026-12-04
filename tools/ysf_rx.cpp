// ysf_rx — headless YSF receive-path harness (private research tool).
//
// Validates the parts that do not need a network or an identity:
//   * 155-byte "YSFD" datagram framing
//   * an 8-bit sequence byte at payload-1
//   * a reordering jitter buffer with duplicate / late / loss handling
//   * AMBE+2 decode and 8 kHz WAV output through mbevocoder
//
// Payload mode is SYNTHETIC and deliberately not the on-air YSF layout: each
// 120-byte payload is 5 blocks of 24 bytes, matching YSF's 5 x 20 ms cadence,
// with the 9 AMBE-3000R channel bytes in each block's first 9 bytes. The real
// YSF payload additionally carries FICH, interleaving and whitening; that layer
// is not implemented here and the tool says so.
//
// Build:
//   cmake --build artifacts/vendor/mbevocoder/build --target mbevocoder
//   clang++ -std=c++17 -O2 tools/ysf_rx.cpp \
//       -I artifacts/vendor/mbevocoder/include \
//       artifacts/vendor/mbevocoder/build/libmbevocoder.a -lc++ -o /tmp/ysf_rx
//
// Usage:
//   ysf_rx gen  in.wav out.ysfd [--src CALL] [--dst ALL]
//   ysf_rx rx   in.ysfd out.wav [--delay N]
//   ysf_rx selftest in.wav [--delay N] [--payload ysf|synthetic]

#include <mbevocoder/mbevocoder.h>

#include "ysf_dn.h"

#include <algorithm>
#include <arpa/inet.h>
#include <netdb.h>
#include <sys/socket.h>
#include <unistd.h>
#include <ctime>
#include <csignal>
#include <mutex>
#include <AudioToolbox/AudioToolbox.h>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

namespace {

constexpr size_t kDatagram = 155;
constexpr size_t kHeader = 35;
constexpr size_t kPayload = 120;
constexpr size_t kBlocks = 5;
constexpr size_t kBlock = 24;
constexpr size_t kAmbeBytes = 9;
constexpr int kFrameSamples = 160;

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
    out.pcm.resize((size - 44) / 2);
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

struct Receiver {
    bool ysf = true;  // true: real DN payload; false: synthetic layout
    std::vector<int16_t> pcm;
    mbe_parms cur{}, prev{}, prevEnh{};
    size_t decoded = 0, silences = 0, fichOk = 0;
    std::string srcDch, dstDch;
    uint8_t highest = 0, next = 0, startSeq = 0;
    bool started = false;

    Receiver() { mbe_initMbeParms(&cur, &prev, &prevEnh); }

    void decodeBlock(const uint8_t* ambe9) {
        char bits[72], fr[4][24], d[49];
        for (int i = 0; i < 72; ++i)
            bits[i] = (ambe9[i / 8] >> (7 - (i & 7))) & 1;
        if (mbe_ambeFrameFromBits(MBE_LAYOUT_DMR, bits, fr) != 0) {
            silence();
            return;
        }
        mbe_process_result res{};
        short out[kFrameSamples] = {};
        mbe_processAmbe3600x2450Frame(out, &res, fr, d, &cur, &prev, &prevEnh);
        emit(out, kFrameSamples);
        ++decoded;
    }

    // Live playback: when set, decoded audio goes here instead of `pcm`.
    void (*sink)(void*, const int16_t*, size_t) = nullptr;
    void* sinkCtx = nullptr;

    void emit(const int16_t* p, size_t n) {
        if (sink) sink(sinkCtx, p, n);
        else pcm.insert(pcm.end(), p, p + n);
    }

    void silence() {
        const int16_t zero[kFrameSamples] = {};
        emit(zero, kFrameSamples);
        ++silences;
    }

    // Real YSF V/D mode 1: one datagram is five 20 ms AMBE frames.
    void decodeYsf(const uint8_t* payload) {
        ysfdn::Payload p;
        if (!ysfdn::decode(payload, p)) {
            for (size_t i = 0; i < kBlocks; ++i) silence();
            return;
        }
        ++fichOk;
        // In DN the callsign sits in the frame-0 (destination) and frame-1
        // (source) DCH only; other frames carry voice in that area.
        if (p.fn <= 1) {
            std::string t(p.dch, strnlen(p.dch, 10));
            while (!t.empty() && t.back() == ' ') t.pop_back();
            bool alpha = false;
            for (char c : t) alpha = alpha || (c > ' ');
            if (alpha) (p.fn == 0 ? dstDch : srcDch) = t;
        }
        for (size_t b = 0; b < kBlocks; ++b) {
            char d[ysfdn::kAmbeBits];
            for (int i = 0; i < ysfdn::kAmbeBits; ++i) d[i] = char(p.ambe[b][i]);
            mbe_process_result res{};
            short out[kFrameSamples] = {};
            mbe_processAmbe2450Data(out, &res, d, &cur, &prev, &prevEnh);
            emit(out, kFrameSamples);
            ++decoded;
        }
    }

    void deliver(const uint8_t* payload) {
        if (ysf) {
            decodeYsf(payload);
        } else {
            for (size_t i = 0; i < kBlocks; ++i) decodeBlock(payload + i * kBlock);
        }
    }

    // Ordered emit with an 8-bit sequence and a fixed look-ahead. `next` is
    // the sequence number that will be emitted next; anything older is either
    // already played or too late to be useful.
    void push(uint8_t seq, const uint8_t* payload, int delay) {
        if (!started) {
            started = true;
            highest = seq;
            startSeq = seq;
            next = uint8_t(seq - delay);  // pre-roll slots are skipped, not silenced
        } else {
            int8_t d = int8_t(seq - highest);
            if (d > 0)
                highest = seq;
            else if (d < -64)
                return;  // late by more than half the sequence space
        }
        if (int8_t(seq - next) < 0) return;  // already emitted
        bool known = false;
        for (auto& p : pending) known = known || p.first == seq;
        if (!known)
            pending.emplace_back(seq, std::vector<uint8_t>(payload, payload + kPayload));

        const uint8_t target = uint8_t(highest - delay);
        while (int8_t(target - next) >= 0) {
            auto it = std::find_if(pending.begin(), pending.end(),
                                   [&](const auto& p) { return p.first == next; });
            if (it != pending.end()) {
                deliver(it->second.data());
                pending.erase(it);
            } else if (int8_t(next - startSeq) >= 0) {
                for (size_t i = 0; i < kBlocks; ++i) silence();
            }
            ++next;
        }
    }

    void flush() {
        std::sort(pending.begin(), pending.end(),
                  [](const auto& a, const auto& b) { return int8_t(a.first - b.first) < 0; });
        for (auto& p : pending) {
            if (int8_t(p.first - next) < 0) continue;
            deliver(p.second.data());
        }
        pending.clear();
    }

    std::vector<std::pair<uint8_t, std::vector<uint8_t>>> pending;
};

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
    for (size_t base = 0; base < frames; base += kBlocks) {
        uint8_t ambe[kBlocks][kAmbeBytes] = {};
        uint8_t payload[kPayload] = {};
        ysfdn::Payload p{};
        p.fi = 2;  // communications
        p.dt = 2;  // V/D mode 2, what the live reflectors actually send
        p.ft = 6;
        for (size_t i = 0; i < kBlocks; ++i) {
            const short* block = (base + i < frames) ? &in.pcm[(base + i) * kFrameSamples]
                                                     : nullptr;
            static const short zero[kFrameSamples] = {};
            if (ysf) {
                char d[88] = {};
                int b[9] = {};
                mbe_encoderEncodeParms(enc, block ? block : zero, d, b);
                for (int k = 0; k < ysfdn::kAmbeBits; ++k) p.ambe[i][k] = uint8_t(d[k]);
            } else {
                mbe_encoderEncodeDvsi(enc, block ? block : zero, ambe[i]);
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
    std::printf("%zu frames -> %zu datagrams\n", frames, size_t((frames + kBlocks - 1) / kBlocks));
    return true;
}

bool rx(const char* in, const char* out, int delay, bool shuffle, bool drop, bool ysf) {
    FILE* f = std::fopen(in, "rb");
    if (!f) return false;
    std::vector<std::vector<uint8_t>> dgrams;
    uint8_t d[kDatagram];
    while (std::fread(d, 1, kDatagram, f) == kDatagram) dgrams.emplace_back(d, d + kDatagram);
    std::fclose(f);

    if (shuffle && dgrams.size() > 4) {
        // Reorder inside the jitter window and duplicate one datagram. No loss,
        // so the audio timeline must be intact afterwards.
        for (size_t i = 0; i + 1 < dgrams.size(); i += 2) std::swap(dgrams[i], dgrams[i + 1]);
        if (dgrams.size() > 10) dgrams.insert(dgrams.begin() + 5, dgrams[4]);
    }
    if (drop && dgrams.size() > 20) dgrams.erase(dgrams.begin() + 15);

    Receiver r;
    r.ysf = ysf;
    size_t bad = 0;
    for (auto& g : dgrams) {
        if (std::memcmp(g.data(), "YSFD", 4) != 0) {
            ++bad;
            continue;
        }
        r.push(uint8_t(g[34] >> 1), g.data() + kHeader, delay);
    }
    r.flush();
    if (bad) std::fprintf(stderr, "skipped %zu non-YSFD datagrams\n", bad);
    std::printf("decoded %zu frames (%zu datagrams with good FICH), %zu silence frames, %.2f s\n",
                r.decoded, r.fichOk, r.silences, double(r.pcm.size()) / 8000.0);
    if (!r.srcDch.empty()) std::printf("source: %s\n", r.srcDch.c_str());
    if (!r.dstDch.empty()) std::printf("destination: %s\n", r.dstDch.c_str());
    return writeWav(out, r.pcm, 8000);
}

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
        for (size_t i = 0; i < n; ++i) { ma += ea[i]; mb += eb[i + lag]; }
        ma /= n; mb /= n;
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


// ---------------------------------------------------------------------------
// Live capture (receive only). The callsign is read from the environment; it
// is never taken from a file, a flag, or the repository.
// ---------------------------------------------------------------------------
volatile std::sig_atomic_t g_stop = 0;
extern "C" void onSigInt(int) { g_stop = 1; }

int openUdp(const char* host, int port, bool bindAny) {
    struct addrinfo hints{}, *res = nullptr;
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_DGRAM;
    if (bindAny) hints.ai_flags = AI_PASSIVE;
    char portStr[8];
    std::snprintf(portStr, sizeof portStr, "%d", port);
    if (getaddrinfo(bindAny ? nullptr : host, portStr, &hints, &res) != 0) return -1;
    int fd = -1;
    for (auto* p = res; p; p = p->ai_next) {
        fd = ::socket(p->ai_family, p->ai_socktype, p->ai_protocol);
        if (fd < 0) continue;
        int one = 1;
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
        if ((bindAny ? ::bind(fd, p->ai_addr, p->ai_addrlen)
                     : ::connect(fd, p->ai_addr, p->ai_addrlen)) == 0)
            break;
        ::close(fd);
        fd = -1;
    }
    freeaddrinfo(res);
    return fd;
}

bool sendYsflp(int fd, const std::string& callsign) {
    uint8_t out[14];
    std::memcpy(out, "YSFP", 4);
    std::memset(out + 4, ' ', 10);
    std::memcpy(out + 4, callsign.data(), std::min<size_t>(10, callsign.size()));
    return ::send(fd, out, sizeof out, 0) == ssize_t(sizeof out);
}

int connectCmd(const char* host, int port, const char* record, int want, int seconds,
               const char* logPath) {
    const char* env = std::getenv("YSF_CALLSIGN");
    if (!env || !*env) {
        std::fprintf(stderr, "YSF_CALLSIGN is not set; refusing to connect without a station identity\n");
        return 2;
    }
    std::string callsign = env;
    if (callsign.size() > 10) callsign.resize(10);
    int fd = openUdp(host, port, false);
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
    sendYsflp(fd, callsign);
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
        int n = ::select(fd + 1, &rfds, nullptr, nullptr, &tv);
        if (n > 0) {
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
                    std::printf("  '%s'\n", std::string(reinterpret_cast<char*>(buf),
                                                           std::min<ssize_t>(r, 16)).c_str());
                    std::fflush(stdout);
                }
                ++other;
            }
        }
        if (time(nullptr) - lastPing >= 5) {
            sendYsflp(fd, callsign);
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
    std::printf("%s: recorded %d voice datagrams (%d other)\n",
                g_stop ? "interrupted" : "stopped", got, other);
    return got > 0 ? 0 : 1;
}

// Minimal fake reflector for loopback tests: waits for any packet, then sends
// the datagrams from a .ysfd file at 10 per second.
int loopbackCmd(const char* in, int port) {
    FILE* f = std::fopen(in, "rb");
    if (!f) return 1;
    int fd = openUdp(nullptr, port, true);
    if (fd < 0) {
        std::fclose(f);
        return 1;
    }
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


// ---------------------------------------------------------------------------
// Live playback: a small ring buffer feeding a CoreAudio output queue.
// ---------------------------------------------------------------------------
struct Ring {
    std::vector<int16_t> buf;
    size_t head = 0, tail = 0;
    std::mutex m;
    explicit Ring(size_t n) : buf(n, 0) {}

    void push(const int16_t* p, size_t n) {
        std::lock_guard<std::mutex> lk(m);
        for (size_t i = 0; i < n; ++i) {
            buf[head] = p[i];
            head = (head + 1) % buf.size();
            if (head == tail) tail = (tail + 1) % buf.size();  // overwrite oldest
        }
    }

    size_t pop(int16_t* p, size_t n) {
        std::lock_guard<std::mutex> lk(m);
        size_t i = 0;
        while (i < n && tail != head) {
            p[i++] = buf[tail];
            tail = (tail + 1) % buf.size();
        }
        return i;
    }
};

void ringWrite(void* ctx, const int16_t* p, size_t n) {
    static_cast<Ring*>(ctx)->push(p, n);
}

void aqCallback(void* ud, AudioQueueRef q, AudioQueueBufferRef b) {
    Ring* ring = static_cast<Ring*>(ud);
    int16_t* out = static_cast<int16_t*>(b->mAudioData);
    const size_t want = b->mAudioDataBytesCapacity / sizeof(int16_t);
    size_t got = ring->pop(out, want);
    if (got < want) std::memset(out + got, 0, (want - got) * sizeof(int16_t));
    b->mAudioDataByteSize = UInt32(want * sizeof(int16_t));
    AudioQueueEnqueueBuffer(q, b, 0, nullptr);
}

int playCmd(const char* host, int port, const char* callsignIn, int delay) {
    std::string callsign = callsignIn;
    int fd = openUdp(host, port, false);
    if (fd < 0) {
        std::fprintf(stderr, "cannot reach %s:%d\n", host, port);
        return 1;
    }

    Ring ring(8000 * 3);  // 3 s
    AudioStreamBasicDescription fmt{};
    fmt.mSampleRate = 8000;
    fmt.mFormatID = kAudioFormatLinearPCM;
    fmt.mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
    fmt.mChannelsPerFrame = 1;
    fmt.mBitsPerChannel = 16;
    fmt.mBytesPerFrame = 2;
    fmt.mBytesPerPacket = 2;
    fmt.mFramesPerPacket = 1;

    AudioQueueRef aq = nullptr;
    if (AudioQueueNewOutput(&fmt, aqCallback, &ring, nullptr, nullptr, 0, &aq) != noErr) {
        std::fprintf(stderr, "cannot open audio output\n");
        return 1;
    }
    const UInt32 framesPerBuffer = 640;  // 80 ms
    for (int i = 0; i < 2; ++i) {
        AudioQueueBufferRef b = nullptr;
        AudioQueueAllocateBuffer(aq, framesPerBuffer * 2, &b);
        std::memset(b->mAudioData, 0, b->mAudioDataBytesCapacity);
        b->mAudioDataByteSize = b->mAudioDataBytesCapacity;
        AudioQueueEnqueueBuffer(aq, b, 0, nullptr);
    }
    AudioQueueStart(aq, nullptr);

    std::signal(SIGINT, onSigInt);
    std::printf("listening on %s:%d as %s (receive only, playing)\n", host, port,
                callsign.c_str());
    sendYsflp(fd, callsign);
    time_t lastPing = time(nullptr), lastReport = lastPing;

    Receiver r;
    r.ysf = true;
    r.sink = ringWrite;
    r.sinkCtx = &ring;

    int got = 0, other = 0;
    uint8_t buf[2048];
    while (!g_stop) {
        fd_set rfds;
        FD_ZERO(&rfds);
        FD_SET(fd, &rfds);
        struct timeval tv{0, 200000};
        if (::select(fd + 1, &rfds, nullptr, nullptr, &tv) > 0) {
            ssize_t n = ::recv(fd, buf, sizeof buf, 0);
            if (n == 155 && std::memcmp(buf, "YSFD", 4) == 0) {
                if (got == 0) {
                    ysfdn::Payload p;
                    if (ysfdn::decode(buf + 35, p)) {
                        std::string who(p.dch, strnlen(p.dch, 10));
                        while (!who.empty() && who.back() == ' ') who.pop_back();
                        std::printf("  voice started (fi=%d fn=%d), DCH '%s'\n", p.fi, p.fn,
                                    who.c_str());
                    }
                    std::fflush(stdout);
                }
                ++got;
                r.push(uint8_t(buf[34] >> 1), buf + 35, delay);
            } else if (n > 0) {
                ++other;
            }
        }
        if (time(nullptr) - lastPing >= 5) {
            sendYsflp(fd, callsign);
            lastPing = time(nullptr);
        }
        if (time(nullptr) - lastReport >= 10) {
            std::printf("  ... %d voice datagrams, %zu frames played\n", got, r.decoded);
            std::fflush(stdout);
            lastReport = time(nullptr);
        }
    }

    r.flush();  // push whatever is still buffered
    AudioQueueStop(aq, false);
    AudioQueueDispose(aq, true);
    ::close(fd);
    std::printf("stopped: %d voice datagrams, %zu frames, %d other packets\n", got, r.decoded,
                other);
    return got > 0 ? 0 : 1;
}

}  // namespace

int main(int argc, char** argv) {
    if (argc < 3) {
        std::fprintf(stderr, "%s", R"(usage:
  ysf_rx gen  in.wav out.ysfd [--src CALL] [--dst CALL] [--payload ysf|synthetic]
  ysf_rx rx   in.ysfd out.wav [--delay N] [--shuffle] [--payload ysf|synthetic]
  ysf_rx selftest in.wav [--delay N] [--payload ysf|synthetic]
  ysf_rx loopback in.ysfd [--port N, default 42000]
  ysf_rx connect --host H [--port N, default 42000] [--record out.ysfd] [--count K] [--seconds N] [--log packets.log]
  ysf_rx play --host H [--port N, default 42000] [--delay N]
              (callsign from YSF_CALLSIGN; live decode to the audio output)
                 (callsign from YSF_CALLSIGN; refuses without one)
)");
        return 2;
    }
    std::string cmd = argv[1];
    int delay = 4;
    bool shuffle = false, drop = false, ysf = true;
    std::string src = "N0CALL", dst = "ALL";
    for (int i = 3; i + 1 < argc; ++i) {
        std::string a = argv[i];
        if (a == "--delay") delay = std::atoi(argv[++i]);
        else if (a == "--src") src = argv[++i];
        else if (a == "--dst") dst = argv[++i];
    }
    for (int i = 3; i < argc; ++i)
        { std::string a = argv[i]; if (a == "--shuffle") shuffle = true; if (a == "--drop") drop = true;
          if (a == "--payload" && i + 1 < argc) ysf = std::string(argv[++i]) != "synthetic"; }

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
        int port = 42000, count = 0, seconds = 0;
        bool portSet = false;
        const char* logPath = nullptr;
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
        // Accept --host name:port as well as separate --host/--port, since the
        // reflectors are usually written that way.
        std::string hostStr = host;
        if (!portSet) {
            size_t c = hostStr.rfind(':');
            if (c != std::string::npos && c + 1 < hostStr.size() &&
                hostStr.find(':') == c) {
                int p = std::atoi(hostStr.c_str() + c + 1);
                if (p > 0 && p < 65536) {
                    port = p;
                    hostStr.resize(c);
                }
            }
        }
        return connectCmd(hostStr.c_str(), port, record, count, seconds, logPath);
    }
    if (cmd == "play") {
        const char* env = std::getenv("YSF_CALLSIGN");
        if (!env || !*env) {
            std::fprintf(stderr, "YSF_CALLSIGN is not set; refusing to connect\n");
            return 2;
        }
        const char* host = nullptr;
        int port = 42000, pd = 3;
        bool portSet = false;
        for (int i = 2; i + 1 < argc; ++i) {
            std::string a = argv[i];
            if (a == "--host") host = argv[++i];
            else if (a == "--port") { port = std::atoi(argv[++i]); portSet = true; }
            else if (a == "--delay") pd = std::atoi(argv[++i]);
        }
        if (!host) {
            std::fprintf(stderr, "play needs --host\n");
            return 2;
        }
        std::string h = host;
        if (!portSet) {
            size_t c = h.rfind(':');
            if (c != std::string::npos && c + 1 < h.size() && h.find(':') == c) {
                int q = std::atoi(h.c_str() + c + 1);
                if (q > 0 && q < 65536) { port = q; h.resize(c); }
            }
        }
        return playCmd(h.c_str(), port, env, pd);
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
