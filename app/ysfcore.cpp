// YSF receive engine for the menu-bar app: UDP socket, sequence jitter buffer,
// AMBE+2 decode and CoreAudio playback, driven from a worker thread.
//
// This duplicates the small pieces that tools/ysf_rx.cpp also has (ring buffer,
// audio callback, jitter logic). The CLI predates the app; the two should be
// consolidated once the app settles. The payload layer (ysf_dn) is shared.

#include "ysfcore.h"

#include "ysf_dn.h"

#include <AudioToolbox/AudioToolbox.h>
#include <mbevocoder/mbevocoder.h>

#include <arpa/inet.h>
#include <netdb.h>
#include <sys/socket.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <cctype>
#include <cstdio>
#include <cstring>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

namespace {

constexpr size_t kDatagram = 155;
constexpr size_t kHeader = 35;
constexpr size_t kPayload = 120;
constexpr int kFrameSamples = 160;
constexpr int kBlocks = 5;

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
            if (head == tail) tail = (tail + 1) % buf.size();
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

void aqCallback(void* ud, AudioQueueRef q, AudioQueueBufferRef b) {
    auto* ring = static_cast<Ring*>(ud);
    auto* out = static_cast<int16_t*>(b->mAudioData);
    const size_t want = b->mAudioDataBytesCapacity / sizeof(int16_t);
    size_t got = ring->pop(out, want);
    if (got < want) std::memset(out + got, 0, (want - got) * sizeof(int16_t));
    b->mAudioDataByteSize = UInt32(want * sizeof(int16_t));
    AudioQueueEnqueueBuffer(q, b, 0, nullptr);
}

int openUdp(const char* host, int port) {
    struct addrinfo hints{}, *res = nullptr;
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_DGRAM;
    char portStr[8];
    std::snprintf(portStr, sizeof portStr, "%d", port);
    if (getaddrinfo(host, portStr, &hints, &res) != 0) return -1;
    int fd = -1;
    for (auto* p = res; p; p = p->ai_next) {
        fd = ::socket(p->ai_family, p->ai_socktype, p->ai_protocol);
        if (fd < 0) continue;
        if (::connect(fd, p->ai_addr, p->ai_addrlen) == 0) break;
        ::close(fd);
        fd = -1;
    }
    freeaddrinfo(res);
    return fd;
}

}  // namespace

struct YsfCore {
    std::string callsign;
    std::thread worker;
    std::atomic<bool> running{false};
    std::atomic<bool> muted{false};

    Ring ring{8000 * 3};
    AudioQueueRef aq = nullptr;
    std::atomic<int> packets{0};
    std::atomic<int> frames{0};

    std::mutex m;
    std::string status = "idle";
    std::string source;
    std::string message;

    mbe_parms cur{}, prev{}, prevEnh{};
    YsfCore() { mbe_initMbeParms(&cur, &prev, &prevEnh); }

    void setStatus(const std::string& s, const std::string& msg = {}) {
        std::lock_guard<std::mutex> lk(m);
        status = s;
        if (!msg.empty()) message = msg;
    }

    void emit(const int16_t* pcm, size_t n) {
        if (muted) {
            std::vector<int16_t> zero(n, 0);
            ring.push(zero.data(), n);
        } else {
            ring.push(pcm, n);
        }
    }

    void silenceTarget() {
        static const int16_t zero[kFrameSamples] = {};
        emit(zero, kFrameSamples);
    }

    // One datagram: 5 x 20 ms AMBE+2 frames.
    void onVoice(const uint8_t* payload, bool& firstVoice) {
        ysfdn::Payload p;
        if (!ysfdn::decode(payload, p)) {
            for (int i = 0; i < kBlocks; ++i) silenceTarget();
            return;
        }
        ++packets;
        // Only frame 0 (destination) and frame 1 (source) carry a callsign in
        // the DCH; other frames use that area for voice and decode to noise.
        if (p.fn <= 1 && p.dch[0]) {
            std::string who(p.dch, strnlen(p.dch, 10));
            while (!who.empty() && who.back() == ' ') who.pop_back();
            bool looksLikeCall = who.size() >= 3;
            for (char ch : who)
                looksLikeCall = looksLikeCall &&
                                (std::isalnum(static_cast<unsigned char>(ch)) || ch == '/');
            if (looksLikeCall) {
                std::lock_guard<std::mutex> lk(m);
                source = who;
            }
        }
        if (firstVoice) {
            firstVoice = false;
            setStatus("listening", "voice from " + source);
        }
        for (int b = 0; b < kBlocks; ++b) {
            char d[49];
            for (int i = 0; i < 49; ++i) d[i] = char(p.ambe[b][i]);
            mbe_process_result r{};
            short out[kFrameSamples] = {};
            mbe_processAmbe2450Data(out, &r, d, &cur, &prev, &prevEnh);
            emit(out, kFrameSamples);
            ++frames;
        }
    }

    void workerMain(const std::string host, int port) {
        AudioStreamBasicDescription fmt{};
        fmt.mSampleRate = 8000;
        fmt.mFormatID = kAudioFormatLinearPCM;
        fmt.mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
        fmt.mChannelsPerFrame = 1;
        fmt.mBitsPerChannel = 16;
        fmt.mBytesPerFrame = 2;
        fmt.mBytesPerPacket = 2;
        fmt.mFramesPerPacket = 1;
        if (AudioQueueNewOutput(&fmt, aqCallback, &ring, nullptr, nullptr, 0, &aq) != noErr) {
            setStatus("error", "cannot open audio output");
            running = false;
            return;
        }
        for (int i = 0; i < 2; ++i) {
            AudioQueueBufferRef b = nullptr;
            AudioQueueAllocateBuffer(aq, 640 * 2, &b);
            std::memset(b->mAudioData, 0, b->mAudioDataBytesCapacity);
            b->mAudioDataByteSize = b->mAudioDataBytesCapacity;
            AudioQueueEnqueueBuffer(aq, b, 0, nullptr);
        }
        AudioQueueStart(aq, nullptr);

        int fd = openUdp(host.c_str(), port);
        if (fd < 0) {
            setStatus("error", "cannot reach " + host + ":" + std::to_string(port));
            stopAudio();
            running = false;
            return;
        }
        setStatus("connected", host + ":" + std::to_string(port));

        auto ping = [&] {
            uint8_t out[14];
            std::memcpy(out, "YSFP", 4);
            std::memset(out + 4, ' ', 10);
            std::memcpy(out + 4, callsign.data(), std::min<size_t>(10, callsign.size()));
            ::send(fd, out, sizeof out, 0);
        };
        ping();

        const uint8_t delay = 3;
        uint8_t highest = 0, next = 0, startSeq = 0;
        bool started = false, firstVoice = true;
        std::vector<std::pair<uint8_t, std::vector<uint8_t>>> pending;

        time_t lastPing = time(nullptr), lastReport = lastPing;
        uint8_t buf[2048];
        while (running) {
            fd_set rfds;
            FD_ZERO(&rfds);
            FD_SET(fd, &rfds);
            struct timeval tv{0, 200000};
            if (::select(fd + 1, &rfds, nullptr, nullptr, &tv) > 0) {
                ssize_t n = ::recv(fd, buf, sizeof buf, 0);
                if (n == 155 && std::memcmp(buf, "YSFD", 4) == 0) {
                    uint8_t seq = uint8_t(buf[34] >> 1);
                    if (!started) {
                        started = true;
                        highest = startSeq = seq;
                        next = uint8_t(seq - delay);
                    } else {
                        int8_t d = int8_t(seq - highest);
                        if (d > 0) highest = seq;
                        else if (d < -64) continue;
                    }
                    if (int8_t(seq - next) >= 0) {
                        bool known = false;
                        for (auto& p : pending) known = known || p.first == seq;
                        if (!known)
                            pending.emplace_back(seq,
                                                 std::vector<uint8_t>(buf + kHeader,
                                                                      buf + kHeader + kPayload));
                    }
                    const uint8_t target = uint8_t(highest - delay);
                    while (int8_t(target - next) >= 0) {
                        auto it = pending.end();
                        for (auto i = pending.begin(); i != pending.end(); ++i)
                            if (i->first == next) { it = i; break; }
                        if (it != pending.end()) {
                            onVoice(it->second.data(), firstVoice);
                            pending.erase(it);
                        } else if (int8_t(next - startSeq) >= 0) {
                            for (int i = 0; i < kBlocks; ++i) silenceTarget();
                        }
                        ++next;
                    }
                }
            }
            if (time(nullptr) - lastPing >= 5) {
                ping();
                lastPing = time(nullptr);
            }
            if (time(nullptr) - lastReport >= 10) lastReport = time(nullptr);
        }

        ::close(fd);
        stopAudio();
        setStatus("idle", "disconnected");
    }

    void stopAudio() {
        if (aq) {
            AudioQueueStop(aq, false);
            AudioQueueDispose(aq, true);
            aq = nullptr;
        }
    }
};

extern "C" {

YsfCore* ysf_create(const char* callsign) {
    auto* c = new YsfCore();
    c->callsign = callsign ? callsign : "";
    if (c->callsign.size() > 10) c->callsign.resize(10);
    return c;
}

void ysf_destroy(YsfCore* c) {
    if (!c) return;
    ysf_stop(c);
    delete c;
}

int ysf_start(YsfCore* c, const char* host, int port) {
    if (!c || !host || !*host) return -1;
    if (c->running) return -1;
    if (c->callsign.empty()) return -2;
    c->packets = 0;
    c->frames = 0;
    {
        std::lock_guard<std::mutex> lk(c->m);
        c->source.clear();
        c->message.clear();
        c->status = "connecting";
    }
    c->running = true;
    std::string h = host;
    c->worker = std::thread([c, h, port] { c->workerMain(h, port); });
    return 0;
}

void ysf_stop(YsfCore* c) {
    if (!c) return;
    c->running = false;
    if (c->worker.joinable()) c->worker.join();
}

void ysf_set_muted(YsfCore* c, int muted) {
    if (c) c->muted = muted != 0;
}

int ysf_is_running(YsfCore* c) { return c && c->running ? 1 : 0; }
int ysf_get_packets(YsfCore* c) { return c ? c->packets.load() : 0; }
int ysf_get_frames(YsfCore* c) { return c ? c->frames.load() : 0; }

static void copyOut(const std::string& s, char* buf, int n) {
    if (!buf || n <= 0) return;
    std::snprintf(buf, size_t(n), "%s", s.c_str());
}

void ysf_get_status(YsfCore* c, char* buf, int n) {
    if (!c) { copyOut("", buf, n); return; }
    std::lock_guard<std::mutex> lk(c->m);
    copyOut(c->status, buf, n);
}

void ysf_get_source(YsfCore* c, char* buf, int n) {
    if (!c) { copyOut("", buf, n); return; }
    std::lock_guard<std::mutex> lk(c->m);
    copyOut(c->source, buf, n);
}

void ysf_get_message(YsfCore* c, char* buf, int n) {
    if (!c) { copyOut("", buf, n); return; }
    std::lock_guard<std::mutex> lk(c->m);
    copyOut(c->message, buf, n);
}

}  // extern "C"
