#include "engine.h"

#include "ysf_dn.h"

#include <mbevocoder/mbevocoder.h>

#include <AudioToolbox/AudioToolbox.h>

#include <arpa/inet.h>
#include <netdb.h>
#include <sys/socket.h>
#include <unistd.h>

#include <algorithm>
#include <cstdio>
#include <cstring>

namespace eng {

// --------------------------------------------------------------------------
// Decoder
// --------------------------------------------------------------------------
struct Decoder::Impl {
    mbe_parms cur{}, prev{}, prevEnh{};
    Info info;
    Impl() { mbe_initMbeParms(&cur, &prev, &prevEnh); }
};

Decoder::Decoder() : impl_(new Impl) {}
Decoder::~Decoder() = default;

bool Decoder::decode(const uint8_t payload[kPayload],
                     int16_t out[kBlocks * kFrameSamples]) {
    ysfdn::Payload p;
    if (!ysfdn::decode(payload, p)) return false;
    impl_->info.fi = p.fi;
    impl_->info.dt = p.dt;
    impl_->info.fn = p.fn;
    impl_->info.dgid = p.dgid;
    std::memcpy(impl_->info.dch, p.dch, 10);
    impl_->info.dch[10] = 0;
    for (int b = 0; b < kBlocks; ++b) {
        char d[49];
        for (int i = 0; i < 49; ++i) d[i] = char(p.ambe[b][i]);
        mbe_process_result r{};
        mbe_processAmbe2450Data(out + b * kFrameSamples, &r, d, &impl_->cur, &impl_->prev,
                                &impl_->prevEnh);
    }
    return true;
}

const Decoder::Info& Decoder::lastInfo() const { return impl_->info; }

// --------------------------------------------------------------------------
// Jitter
// --------------------------------------------------------------------------
void Jitter::push(uint8_t seq, const uint8_t* payload, const Deliver& deliver,
                  const Silence& silence) {
    if (!started_) {
        started_ = true;
        highest_ = start_ = seq;
        next_ = uint8_t(seq - delay_);  // pre-roll slots are skipped, not silenced
    } else {
        int8_t d = int8_t(seq - highest_);
        if (d > 0)
            highest_ = seq;
        else if (d < -64)
            return;  // late by more than half the sequence space
    }
    if (int8_t(seq - next_) < 0) return;  // already emitted

    bool known = false;
    for (auto& p : pending_) known = known || p.first == seq;
    if (!known) pending_.emplace_back(seq, std::vector<uint8_t>(payload, payload + kPayload));

    const uint8_t target = uint8_t(highest_ - delay_);
    while (int8_t(target - next_) >= 0) {
        auto it = pending_.end();
        for (auto i = pending_.begin(); i != pending_.end(); ++i)
            if (i->first == next_) {
                it = i;
                break;
            }
        if (it != pending_.end()) {
            deliver(it->second.data());
            pending_.erase(it);
        } else if (int8_t(next_ - start_) >= 0) {
            for (int i = 0; i < kBlocks; ++i) silence();
        }
        ++next_;
    }
}

void Jitter::flush(const Deliver& deliver, const Silence&) {
    std::sort(pending_.begin(), pending_.end(),
              [](const auto& a, const auto& b) { return int8_t(a.first - b.first) < 0; });
    for (auto& p : pending_) {
        if (int8_t(p.first - next_) < 0) continue;
        deliver(p.second.data());
    }
    pending_.clear();
}

// --------------------------------------------------------------------------
// Ring
// --------------------------------------------------------------------------
void Ring::push(const int16_t* p, size_t n) {
    std::lock_guard<std::mutex> lk(m_);
    for (size_t i = 0; i < n; ++i) {
        buf_[head_] = p[i];
        head_ = (head_ + 1) % buf_.size();
        if (head_ == tail_) tail_ = (tail_ + 1) % buf_.size();  // overwrite oldest
    }
}

size_t Ring::pop(int16_t* p, size_t n) {
    std::lock_guard<std::mutex> lk(m_);
    size_t i = 0;
    while (i < n && tail_ != head_) {
        p[i++] = buf_[tail_];
        tail_ = (tail_ + 1) % buf_.size();
    }
    return i;
}

// --------------------------------------------------------------------------
// AudioOut
// --------------------------------------------------------------------------
namespace {
void aqCallback(void* ud, AudioQueueRef q, AudioQueueBufferRef b) {
    auto* ring = static_cast<Ring*>(ud);
    auto* out = static_cast<int16_t*>(b->mAudioData);
    const size_t want = b->mAudioDataBytesCapacity / sizeof(int16_t);
    size_t got = ring->pop(out, want);
    if (got < want) std::memset(out + got, 0, (want - got) * sizeof(int16_t));
    b->mAudioDataByteSize = UInt32(want * sizeof(int16_t));
    AudioQueueEnqueueBuffer(q, b, 0, nullptr);
}
}  // namespace

AudioOut::AudioOut() = default;

AudioOut::~AudioOut() { stop(); }

bool AudioOut::start(Ring* ring) {
    if (aq_) return true;
    AudioStreamBasicDescription fmt{};
    fmt.mSampleRate = 8000;
    fmt.mFormatID = kAudioFormatLinearPCM;
    fmt.mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
    fmt.mChannelsPerFrame = 1;
    fmt.mBitsPerChannel = 16;
    fmt.mBytesPerFrame = 2;
    fmt.mBytesPerPacket = 2;
    fmt.mFramesPerPacket = 1;

    AudioQueueRef q = nullptr;
    if (AudioQueueNewOutput(&fmt, aqCallback, ring, nullptr, nullptr, 0, &q) != noErr) return false;
    for (int i = 0; i < 2; ++i) {
        AudioQueueBufferRef b = nullptr;
        AudioQueueAllocateBuffer(q, 640 * 2, &b);
        std::memset(b->mAudioData, 0, b->mAudioDataBytesCapacity);
        b->mAudioDataByteSize = b->mAudioDataBytesCapacity;
        AudioQueueEnqueueBuffer(q, b, 0, nullptr);
    }
    if (AudioQueueStart(q, nullptr) != noErr) {
        AudioQueueDispose(q, true);
        return false;
    }
    aq_ = q;
    return true;
}

void AudioOut::stop(bool drain) {
    if (!aq_) return;
    auto* q = static_cast<AudioQueueRef>(aq_);
    AudioQueueStop(q, drain ? true : false);
    AudioQueueDispose(q, true);
    aq_ = nullptr;
}

// --------------------------------------------------------------------------
// Sockets
// --------------------------------------------------------------------------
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

bool sendYsflp(int fd, const char* callsign, size_t len) {
    uint8_t out[14];
    std::memcpy(out, "YSFP", 4);
    std::memset(out + 4, ' ', 10);
    std::memcpy(out + 4, callsign, std::min<size_t>(10, len));
    return ::send(fd, out, sizeof out, 0) == ssize_t(sizeof out);
}

}  // namespace eng
