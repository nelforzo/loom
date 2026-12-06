// Small C interface to the sherpa-onnx streaming recognizer. The app feeds
// 8 kHz decoded PCM and polls the latest partial text.
#ifndef SUBTITLES_ASR_H
#define SUBTITLES_ASR_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct SubtitleAsr SubtitleAsr;

/// model_dir must contain encoder.onnx, decoder.onnx, joiner.onnx and
/// tokens.txt. Returns NULL if the model cannot be loaded.
SubtitleAsr* subtitle_asr_create(const char* model_dir, int num_threads);
void subtitle_asr_destroy(SubtitleAsr*);

/// Enqueue 8 kHz mono signed 16-bit PCM. Never blocks on decoding.
void subtitle_asr_push(SubtitleAsr*, const int16_t* pcm, int n);

/// Drop queued audio and clear the recognizer state (new speaker).
void subtitle_asr_reset(SubtitleAsr*);

/// Copy the latest partial text into buf; returns the byte length.
int subtitle_asr_get_text(SubtitleAsr*, char* buf, int n);

#ifdef __cplusplus
}
#endif

#endif
