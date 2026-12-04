// Shared receive engine: AMBE+2 decoding, sequence jitter buffer, audio ring
// and the CoreAudio output queue. Used by both the menu-bar app (ysfcore.cpp)
// and the CLI (tools/ysf_rx.cpp) so there is one implementation.
#ifndef ENGINE_H
#define ENGINE_H

#include <cstdint>
#include <functional>
#include <memory>
#include <mutex>
#include <vector>

namespace eng {

constexpr int kFrameSamples = 160;
constexpr int kBlocks = 5;
constexpr int kPayload = 120;

// Decodes one 120-byte YSF V/D payload (five 20 ms AMBE+2 frames).
class Decoder {
public:
    Decoder();
    ~Decoder();
    Decoder(const Decoder&) = delete;
    Decoder& operator=(const Decoder&) = delete;

    struct Info {
        uint8_t fi = 0, dt = 0, fn = 0, dgid = 0;
        char dch[11] = {};
    };

    // Returns false when the payload does not decode; out is then untouched.
    bool decode(const uint8_t payload[kPayload], int16_t out[kBlocks * kFrameSamples]);
    const Info& lastInfo() const;

private:
    struct Impl;
    std::unique_ptr<Impl> impl_;
};

// Orders datagrams by their 8-bit sequence with a fixed look-ahead, filling
// gaps with silence. `deliver` gets one payload, `silence` one 20 ms frame.
class Jitter {
public:
    using Deliver = std::function<void(const uint8_t*)>;
    using Silence = std::function<void()>;

    explicit Jitter(int delay = 3) : delay_(uint8_t(delay)) {}

    void push(uint8_t seq, const uint8_t* payload, const Deliver& deliver, const Silence& silence);
    void flush(const Deliver& deliver, const Silence& silence);
    size_t pending() const { return pending_.size(); }

private:
    uint8_t delay_;
    uint8_t highest_ = 0, next_ = 0, start_ = 0;
    bool started_ = false;
    std::vector<std::pair<uint8_t, std::vector<uint8_t>>> pending_;
};

// Single-producer/single-consumer ring; drops the oldest audio on overflow.
class Ring {
public:
    explicit Ring(size_t samples) : buf_(samples, 0) {}
    void push(const int16_t* p, size_t n);
    size_t pop(int16_t* p, size_t n);

private:
    std::vector<int16_t> buf_;
    size_t head_ = 0, tail_ = 0;
    std::mutex m_;
};

// CoreAudio output at 8 kHz mono; the queue converts to the device rate.
class AudioOut {
public:
    AudioOut();
    ~AudioOut();
    bool start(Ring* ring);
    void stop(bool drain = false);
    bool running() const { return aq_ != nullptr; }

private:
    void* aq_ = nullptr;
};

int  openUdp(const char* host, int port);
bool sendYsflp(int fd, const char* callsign, size_t len);

}  // namespace eng

#endif
