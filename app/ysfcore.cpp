// YSF receive engine behind a C API: socket, jitter buffer, AMBE+2 decode and
// CoreAudio playback on a worker thread. All the shared machinery lives in
// engine.{h,cpp}; this file is the app-facing wrapper.

#include "ysfcore.h"

#include "engine.h"

#include <sys/select.h>
#include <sys/socket.h>
#include <unistd.h>

#include <cstdio>

#include <atomic>
#include <cctype>
#include <cstring>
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
    std::atomic<int> delay{3};
    std::atomic<int> dgid{-1};

    eng::Ring ring{8000 * 3};
    eng::AudioOut audio;
    eng::Decoder decoder;

    std::mutex m;
    std::string status = "idle";
    std::string source;
    std::string message;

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
        // Only frames 0 (destination) and 1 (source) carry a callsign in the
        // DCH; other frames use that area for voice and decode to noise.
        if (info.fn <= 1 && info.dch[0]) {
            std::string who(info.dch, strnlen(info.dch, 10));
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
        if (packets == 0) setStatus("listening");
        ++packets;
        emit(out, sizeof out / sizeof out[0]);
        frames += eng::kBlocks;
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

void ysf_set_delay(YsfCore* c, int datagrams) {
    if (!c) return;
    if (datagrams < 0) datagrams = 0;
    if (datagrams > 20) datagrams = 20;
    c->delay = datagrams;
}

int ysf_is_running(YsfCore* c) { return c && c->running ? 1 : 0; }
int ysf_get_packets(YsfCore* c) { return c ? c->packets.load() : 0; }
int ysf_get_frames(YsfCore* c) { return c ? c->frames.load() : 0; }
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
