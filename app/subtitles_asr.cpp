#include "subtitles_asr.h"

#include "sherpa-onnx/c-api/c-api.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstring>
#include <deque>
#include <fstream>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

struct SubtitleAsr {
    const SherpaOnnxOnlineRecognizer* recognizer = nullptr;
    const SherpaOnnxOnlineStream* stream = nullptr;
    std::string encoderPath, decoderPath, joinerPath, tokensPath;
    std::thread worker;
    std::mutex m;
    std::condition_variable cv;
    std::deque<int16_t> pcm;
    std::atomic<bool> resetRequested{false};
    bool running = true;
    std::string text;

    ~SubtitleAsr() {
        running = false;
        cv.notify_all();
        if (worker.joinable()) worker.join();
        if (stream) SherpaOnnxDestroyOnlineStream(stream);
        if (recognizer) SherpaOnnxDestroyOnlineRecognizer(recognizer);
    }

    void process() {
        std::vector<int16_t> samples;
        std::vector<float> wave;
        while (true) {
            {
                std::unique_lock<std::mutex> lk(m);
                cv.wait(lk, [this] { return !running || resetRequested || !pcm.empty(); });
                if (!running) return;
                if (resetRequested.exchange(false)) {
                    SherpaOnnxOnlineStreamReset(recognizer, stream);
                    continue;
                }
                const size_t want = 1600;  // 0.2 s at 8 kHz
                const size_t take = std::min(want, pcm.size());
                samples.assign(pcm.begin(), pcm.begin() + long(take));
                pcm.erase(pcm.begin(), pcm.begin() + long(take));
            }
            wave.resize(samples.size());
            for (size_t i = 0; i < samples.size(); ++i)
                wave[i] = float(samples[i]) / 32768.0f;

            SherpaOnnxOnlineStreamAcceptWaveform(stream, 8000, wave.data(),
                                                 int32_t(wave.size()));
            while (SherpaOnnxIsOnlineStreamReady(recognizer, stream))
                SherpaOnnxDecodeOnlineStream(recognizer, stream);

            const SherpaOnnxOnlineRecognizerResult* result =
                SherpaOnnxGetOnlineStreamResult(recognizer, stream);
            if (result) {
                std::string current = result->text ? result->text : "";
                {
                    std::lock_guard<std::mutex> lk(m);
                    text = std::move(current);
                }
                SherpaOnnxDestroyOnlineRecognizerResult(result);
            }
            if (SherpaOnnxOnlineStreamIsEndpoint(recognizer, stream))
                SherpaOnnxOnlineStreamReset(recognizer, stream);
        }
    }
};

extern "C" {

SubtitleAsr* subtitle_asr_create(const char* model_dir, int num_threads) {
    if (!model_dir || !*model_dir) return nullptr;
    std::string dir = model_dir;
    auto file = [&](const char* name) { return dir + "/" + name; };
    for (const char* name : {"encoder.onnx", "decoder.onnx", "joiner.onnx", "tokens.txt"}) {
        std::ifstream f(file(name));
        if (!f.good()) return nullptr;
    }

    auto* asr = new SubtitleAsr();
    asr->encoderPath = file("encoder.onnx");
    asr->decoderPath = file("decoder.onnx");
    asr->joinerPath = file("joiner.onnx");
    asr->tokensPath = file("tokens.txt");

    SherpaOnnxOnlineRecognizerConfig config{};
    config.feat_config.sample_rate = 16000;
    config.feat_config.feature_dim = 80;
    config.model_config.transducer.encoder = asr->encoderPath.c_str();
    config.model_config.transducer.decoder = asr->decoderPath.c_str();
    config.model_config.transducer.joiner = asr->joinerPath.c_str();
    config.model_config.tokens = asr->tokensPath.c_str();
    config.model_config.num_threads = num_threads > 0 ? num_threads : 2;
    config.model_config.provider = "cpu";
    config.model_config.debug = 0;
    config.decoding_method = "greedy_search";
    config.max_active_paths = 4;
    config.enable_endpoint = 1;
    config.rule1_min_trailing_silence = 2.4f;
    config.rule2_min_trailing_silence = 1.2f;
    config.rule3_min_utterance_length = 20.0f;

    // The config strings are copied by the recognizer, but the std::string
    // temporaries above live until this call returns.
    const SherpaOnnxOnlineRecognizer* rec = SherpaOnnxCreateOnlineRecognizer(&config);
    if (!rec) { delete asr; return nullptr; }

    const SherpaOnnxOnlineStream* stream = SherpaOnnxCreateOnlineStream(rec);
    if (!stream) {
        SherpaOnnxDestroyOnlineRecognizer(rec);
        delete asr;
        return nullptr;
    }

    asr->recognizer = rec;
    asr->stream = stream;
    asr->worker = std::thread([asr] { asr->process(); });
    return asr;
}

void subtitle_asr_destroy(SubtitleAsr* asr) {
    delete asr;
}

void subtitle_asr_reset(SubtitleAsr* asr) {
    if (!asr) return;
    {
        std::lock_guard<std::mutex> lk(asr->m);
        asr->pcm.clear();
        asr->text.clear();
        asr->resetRequested = true;
    }
    asr->cv.notify_one();
}

void subtitle_asr_push(SubtitleAsr* asr, const int16_t* pcm, int n) {
    if (!asr || !pcm || n <= 0) return;
    {
        std::lock_guard<std::mutex> lk(asr->m);
        asr->pcm.insert(asr->pcm.end(), pcm, pcm + n);
        const size_t cap = 8000 * 10;  // 10 s of backlog
        if (asr->pcm.size() > cap)
            asr->pcm.erase(asr->pcm.begin(), asr->pcm.begin() + long(asr->pcm.size() - cap));
    }
    asr->cv.notify_one();
}

int subtitle_asr_get_text(SubtitleAsr* asr, char* buf, int n) {
    if (!asr || !buf || n <= 0) return 0;
    std::lock_guard<std::mutex> lk(asr->m);
    const int len = int(std::min<size_t>(asr->text.size(), size_t(n - 1)));
    std::memcpy(buf, asr->text.data(), size_t(len));
    buf[len] = '\0';
    return len;
}

}  // extern "C"
