// YSF receive engine behind a C API: socket, jitter buffer, AMBE+2 decode and
// CoreAudio playback on a worker thread. All the shared machinery lives in
// engine.{h,cpp}; this file is the app-facing wrapper.

#include "ysfcore.h"

#include "engine.h"
#include "ysf_dn.h"

#include <sys/select.h>
#include <sys/socket.h>
#include <unistd.h>

#include <cstdio>

#include <algorithm>
#include <atomic>
#include <cctype>
#include <chrono>
#include <cstring>
#include <deque>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

struct YsfCore {
    std::string callsign;
    std::thread worker;
    std::atomic<bool> running{false};
    std::atomic<bool> muted{false};
    std::atomic<int> packets{0};
    std::atomic<int> frames{0};
    std::atomic<int> overs{0};
    std::atomic<bool> subCapture{false};
    std::mutex subMutex;
    std::deque<int16_t> subPcm;
    std::atomic<int> delay{3};
    std::atomic<int> dgid{-1};
    std::atomic<int> pendingRoom{-1};
    std::atomic<int> room{-1};
    std::atomic<float> gain{12.0f};
    uint8_t txSeq = 0;

    eng::Ring ring{8000 * 3};
    eng::AudioOut audio;
    eng::Decoder decoder;

    std::mutex m;
    std::string status = "idle";
    std::string source;
    std::string message;

    // Worker-thread only: detect a new transmission (an "over"). Reflectors
    // send no explicit start frame, so a callsign change or a >2 s gap in
    // payloads marks one. The count only advances when the source is known.
    std::chrono::steady_clock::time_point lastPayload;
    bool havePayload = false;
    bool pendingOver = true;
    std::string overSource;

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

    void silence() {
        static const int16_t zero[eng::kFrameSamples] = {};
        emit(zero, eng::kFrameSamples);
    }

    void onPayload(const uint8_t* payload) {
        int16_t out[eng::kBlocks * eng::kFrameSamples];
        if (!decoder.decode(payload, out)) {
            for (int i = 0; i < eng::kBlocks; ++i) silence();
            return;
        }
        const auto& info = decoder.lastInfo();
        dgid = info.dgid;

        if (subCapture) {
            constexpr size_t kSamples = eng::kBlocks * eng::kFrameSamples;
            float peak = 0.0f;
            for (size_t i = 0; i < kSamples; ++i)
                peak = std::max(peak, std::fabs(float(out[i])));
            // The decoder is calibrated to the AMBE-3000R and is quiet. Give
            // the ASR a consistent level without touching playback gain.
            const float g = peak > 0.0f ? std::min(8.0f, 16000.0f / peak) : 1.0f;
            int16_t sub[kSamples];
            for (size_t i = 0; i < kSamples; ++i) {
                float v = float(out[i]) * g;
                sub[i] = int16_t(std::max(-32768.0f, std::min(32767.0f, v)));
            }
            std::lock_guard<std::mutex> lk(subMutex);
            for (size_t i = 0; i < kSamples; ++i) subPcm.push_back(sub[i]);
            const size_t cap = 8000 * 10;  // 10 s backlog
            if (subPcm.size() > cap)
                subPcm.erase(subPcm.begin(), subPcm.begin() + long(subPcm.size() - cap));
        }

        const auto now = std::chrono::steady_clock::now();
        if (!havePayload || now - lastPayload > std::chrono::seconds(2))
            pendingOver = true;
        havePayload = true;
        lastPayload = now;

        // Only frames 0 (destination) and 1 (source) carry a callsign in the
        // DCH; other frames use that area for voice and decode to noise. In
        // mode 2 frame 1 is the source; never take the destination slot for it.
        const bool sourceFrame = (info.dt == 2) ? (info.fn == 1) : (info.fn <= 1);
        if (sourceFrame && info.dch[0]) {
            std::string who(info.dch, strnlen(info.dch, 10));
            while (!who.empty() && who.back() == ' ') who.pop_back();
            bool looksLikeCall = who.size() >= 3;
            for (char ch : who)
                looksLikeCall = looksLikeCall &&
                                (std::isalnum(static_cast<unsigned char>(ch)) || ch == '/');
            if (looksLikeCall) {
                {
                    std::lock_guard<std::mutex> lk(m);
                    source = who;
                }
                if (pendingOver || who != overSource) {
                    pendingOver = false;
                    overSource = who;
                    ++overs;
                }
            }
        }
        if (packets == 0) setStatus("listening");
        ++packets;
        const float g = gain.load();
        if (g != 1.0f) {
            // Soft-knee limiter: linear up to 80% FS, then tanh compression, so
            // a loud station at high gain distorts gently instead of clipping.
            constexpr float kFull = 32767.0f;
            constexpr float kKnee = 0.8f * kFull;
            const size_t n = sizeof out / sizeof out[0];
            for (size_t i = 0; i < n; ++i) {
                float v = out[i] * g;
                float a = std::fabs(v);
                if (a > kKnee) {
                    float over = (a - kKnee) / (kFull - kKnee);
                    a = kKnee + (kFull - kKnee) * std::tanh(over);
                    v = v < 0.0f ? -a : a;
                }
                out[i] = int16_t(v);
            }
        }
        emit(out, sizeof out / sizeof out[0]);
        frames += eng::kBlocks;
    }

    // One YSFD "header" frame carrying the wanted DG-ID. Some reflectors map
    // the session to the room of the last DG-ID they saw from it.
    void announce(int fd, uint8_t want) {
        ysfdn::Payload p{};
        p.fi = 0;   // header frame: no voice
        p.dt = 2;
        p.fn = 0;
        p.ft = 6;
        p.dgid = want;

        uint8_t payload[ysfdn::kPayload];
        ysfdn::encode(p, payload);

        uint8_t d[155];
        std::memset(d, 0, sizeof d);
        std::memcpy(d, "YSFD", 4);
        auto setCall = [](uint8_t* dst, const std::string& call) {
            std::memset(dst, ' ', 10);
            std::memcpy(dst, call.data(), std::min<size_t>(10, call.size()));
        };
        setCall(d + 4, callsign);
        setCall(d + 14, callsign);
        setCall(d + 24, "ALL");
        d[34] = uint8_t((txSeq++ & 0x7f) << 1);
        std::memcpy(d + 35, payload, sizeof payload);
        ::send(fd, d, sizeof d, 0);

        room = want;
        setStatus("listening", "room DG-ID " + std::to_string(want));
    }

    void workerMain(std::string host, int port) {
        if (!audio.start(&ring)) {
            setStatus("error", "cannot open audio output");
            running = false;
            return;
        }
        int fd = eng::openUdp(host.c_str(), port);
        if (fd < 0) {
            setStatus("error", "cannot reach " + host + ":" + std::to_string(port));
            audio.stop();
            running = false;
            return;
        }
        setStatus("connected", host + ":" + std::to_string(port));

        auto ping = [&] { eng::sendYsflp(fd, callsign.data(), callsign.size()); };
        ping();
        {
            int want = pendingRoom.exchange(-1);
            if (want >= 0) announce(fd, uint8_t(want));
        }

        eng::Jitter jitter(delay);
        auto deliver = [this](const uint8_t* p) { onPayload(p); };
        auto silenceFn = [this] { silence(); };

        time_t lastPing = time(nullptr);
        uint8_t buf[2048];
        while (running) {
            fd_set rfds;
            FD_ZERO(&rfds);
            FD_SET(fd, &rfds);
            struct timeval tv{0, 200000};
            if (::select(fd + 1, &rfds, nullptr, nullptr, &tv) > 0) {
                ssize_t n = ::recv(fd, buf, sizeof buf, 0);
                if (n == 155 && std::memcmp(buf, "YSFD", 4) == 0)
                    jitter.push(uint8_t(buf[34] >> 1), buf + 35, deliver, silenceFn);
            }
            {
                int want = pendingRoom.exchange(-1);
                if (want >= 0) announce(fd, uint8_t(want));
            }
            if (time(nullptr) - lastPing >= 5) {
                ping();
                lastPing = time(nullptr);
            }
        }
        jitter.flush(deliver, silenceFn);
        ::close(fd);
        audio.stop(false);
        setStatus("idle", "disconnected");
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
    c->overs = 0;
    {
        std::lock_guard<std::mutex> lk(c->subMutex);
        c->subPcm.clear();
    }
    c->havePayload = false;
    c->pendingOver = true;
    c->overSource.clear();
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

void ysf_set_room(YsfCore* c, int dgid) {
    if (!c) return;
    if (dgid < 0) dgid = -1;
    if (dgid > 126) dgid = 126;
    c->pendingRoom = dgid;
}

int ysf_get_room(YsfCore* c) { return c ? c->room.load() : -1; }

void ysf_set_gain(YsfCore* c, float g) {
    if (!c) return;
    if (g < 0.25f) g = 0.25f;
    if (g > 32.0f) g = 32.0f;
    c->gain = g;
}

float ysf_get_gain(YsfCore* c) { return c ? c->gain.load() : 1.0f; }

void ysf_set_delay(YsfCore* c, int datagrams) {
    if (!c) return;
    if (datagrams < 0) datagrams = 0;
    if (datagrams > 20) datagrams = 20;
    c->delay = datagrams;
}

int ysf_is_running(YsfCore* c) { return c && c->running ? 1 : 0; }
int ysf_get_packets(YsfCore* c) { return c ? c->packets.load() : 0; }
int ysf_get_frames(YsfCore* c) { return c ? c->frames.load() : 0; }
int ysf_get_overs(YsfCore* c) { return c ? c->overs.load() : 0; }

void ysf_set_subtitle_capture(YsfCore* c, int enabled) {
    if (!c) return;
    c->subCapture = enabled != 0;
    if (!enabled) {
        std::lock_guard<std::mutex> lk(c->subMutex);
        c->subPcm.clear();
    }
}

int ysf_read_subtitle_pcm(YsfCore* c, int16_t* out, int max) {
    if (!c || !out || max <= 0) return 0;
    std::lock_guard<std::mutex> lk(c->subMutex);
    int n = 0;
    while (n < max && !c->subPcm.empty()) {
        out[n++] = c->subPcm.front();
        c->subPcm.pop_front();
    }
    return n;
}
int ysf_get_dgid(YsfCore* c) { return c ? c->dgid.load() : -1; }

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
