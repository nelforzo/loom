# Subtitles: archived implementation notes

Status: **removed from the app** (2026-12-06) to keep StringsX lean. This file
is a reference for re-adding live captions later. Nothing here is built or
loaded by the current app.

---

## 1. What it did

While connected to a YSF reflector, an optional **Subtitles (English)** menu
item decoded the received voice locally and displayed a short live caption in a
click-through strip just below the menu bar. Recognized text was also attached
to the corresponding Last Heard log row, with a full-text viewer.

No audio or text left the machine.

## 2. Architecture

```
YSF AMBE+2 decoder
      │ 8 kHz s16 PCM
      ▼
PCM tap + level matching          (app/ysfcore.cpp)
      │ bounded queue
      ▼
C++ ASR engine                    (app/subtitles_asr.cpp)
      │ 8 kHz → sherpa-onnx (internal resample to 16 kHz)
      ▼
sherpa-onnx streaming recognizer  (Kroko English model)
      │ partial text
      ▼
Subtitle panel ticker / Last Heard (app/Subtitles.swift, app/Data.swift)
```

### Model

- **Kroko English streaming Zipformer**, from
  `csukuangfj/sherpa-onnx-streaming-zipformer-en-kroko-2025-08-06`
  (community model, CC-BY-SA; see `Banafo/Kroko-ASR`).
- About **71 MB**: `encoder.onnx`, `decoder.onnx`, `joiner.onnx`, `tokens.txt`.
- Installed under
  `~/Library/Application Support/StringsX/models/sherpa-onnx-streaming-en/`.
- It was chosen over the previous multilingual model after comparing both on
  the same 135 s US-ECR recording. Kroko was more coherent and added
  punctuation:

  > “after that, so you sort of have to target a middle ground and I think if
  > you can do that, then you're probably set because audio seems to be a fairly
  > objective thing. All right, well, seven three and things for the feedback.”

  The multilingual model on the same audio produced an all-caps, unpunctuated
  and less accurate variant. The older English Zipformer and a 20M model were
  worse still.

## 3. Files that existed

| File | Purpose |
|---|---|
| `app/Subtitles.swift` | `SubtitlePanel` (NSPanel) + `TickerView` |
| `app/subtitles_asr.{h,cpp}` | C API around sherpa-onnx, worker thread, PCM queue |
| `tools/fetch_subtitle_model.sh` | downloaded the Kroko model |
| `Makefile` | fetched/linked sherpa-onnx, copied dylibs, `subtitles-model` target |
| `app/bridge.h` | imported `subtitles_asr.h` into Swift |
| `app/main.swift` | menu toggle, model loading, PCM pump, panel lifecycle |
| `app/Session.swift` | `setSubtitleCapture` / `readSubtitlePCM` on `Session` |
| `app/ysfcore.{h,cpp}` | PCM tap and queue |
| `app/Directory.swift` | `subtitle` on `HeardEntry`, update helper |
| `app/Data.swift` | Subtitle column, View button, full-text window |
| `app/Settings.swift` | `subtitlesEnabled` preference |

## 4. PCM tap

`YsfCore::onPayload()` already had the decoded 5 × 160 samples. With capture
enabled it made a level-adjusted copy (the AMBE decoder is calibrated to the
AMBE-3000R and is quiet):

```cpp
if (subCapture) {
    // ~8x boost, capped, never attenuating
    float peak = max(abs(sample));
    float g = peak > 0 ? min(8.0f, 16000.0f / peak) : 1.0f;
    // push 8 kHz s16 into a bounded deque (10 s)
}
```

The queue was drained by the Swift side every 100 ms through
`ysf_read_subtitle_pcm()`. Playback gain was deliberately not used: changing
the speaker volume should not change recognition.

## 5. ASR engine

`subtitles_asr.cpp` held a `SherpaOnnxOnlineRecognizer` and one
`SherpaOnnxOnlineStream`, plus a worker thread and a bounded PCM deque.

```c
SubtitleAsr* subtitle_asr_create(const char* model_dir, int threads);
void subtitle_asr_push(SubtitleAsr*, const int16_t* pcm, int n);
void subtitle_asr_reset(SubtitleAsr*);
int  subtitle_asr_get_text(SubtitleAsr*, char* buf, int n);
```

Recognizer configuration:

```c
config.feat_config.sample_rate = 16000;
config.feat_config.feature_dim = 80;
config.model_config.transducer = {encoder, decoder, joiner};
config.model_config.tokens = tokens;
config.model_config.provider = "cpu";
config.model_config.num_threads = 2;
config.decoding_method = "greedy_search";
config.max_active_paths = 4;
config.enable_endpoint = 1;
config.rule1_min_trailing_silence = 2.4f;
config.rule2_min_trailing_silence = 1.2f;
config.rule3_min_utterance_length = 20.0f;
```

The tee fed 8 kHz and let sherpa-onnx resample internally; the C API documents
that `AcceptWaveform()` resamples when the rate differs from the feature rate.
The worker consumed 1600 samples (0.2 s) per iteration, decoded while ready,
stored the latest partial text under a mutex, and reset the stream at endpoint.
`subtitle_asr_reset()` cleared the queue and set a flag so the worker reset the
stream when the speaker changed.

## 6. Panel UI

`SubtitlePanel` was a borderless `NSPanel`:

- `.nonactivatingPanel`, `.floating`/`.statusBar` level, click-through,
  all-spaces, never key.
- **Width = 50% of the screen** (25% margins), height ≈ menu-bar height,
  positioned with `NSScreen.visibleFrame.maxY` so it sat below the menu bar and
  cleared the notch.
- A **fixed 78 pt station label** on the left; a clipped `TickerView` on the
  right.
- `TickerView` measured the text with `intrinsicContentSize`, and if it
  exceeded the available width, scrolled left at ~72 pt/s with a 60 Hz timer.
  When the ASR text was a continuation, the offset was kept; otherwise it reset
  to the start.
- On a different `Session.source`, the ticker was cleared, the station label
  updated, and `subtitle_asr_reset()` was called.
- The panel hid 6 s after the last text change.

## 7. App wiring

- Menu: **Subtitles (English)** after Volume; state stored in
  `Settings.subtitlesEnabled`.
- Enabling checked the model directory, showed “Loading subtitles model…”,
  created the engine on a background queue, then started a 100 ms pump timer.
- The pump read PCM from the session, pushed it to the engine, polled the
  partial text, prefixed the fixed station label, and updated the panel.
- On session start, `setSubtitleCapture(true)` was re-applied; on disable/quit
  the engine was destroyed and capture disabled.
- The `Subtitle` column in Last Heard was updated with the current partial via
  `LastHeardStore.updateLatestSubtitle`, throttled to ~1 s for disk writes and
  0.5 s for table reloads. `flush()` persisted the last partial on quit.
- A per-row **View** button opened a selectable text window with reflector,
  callsign, DG-ID, timestamp and a Copy button.

## 8. Build/linking

- Makefile fetched the sherpa-onnx `osx-arm64-shared-lib` release (v2.0.3) and
  the matching `c-api.h`.
- Swift imports the C API through `app/bridge.h`.
- The app linked `-lsherpa-onnx-c-api`, copied `libsherpa-onnx-c-api.dylib` and
  `libonnxruntime.dylib` into `StringsX.app/Contents/Frameworks`, and used
  `@executable_path/../Frameworks` as the rpath.
- Model download was `make subtitles-model` (~72 MB).

## 9. Removal (2026-12-06)

Removed to reduce app size and dependency surface:

- App bundle dropped from ~35 MB to ~3 MB; no sherpa/onnx dylibs.
- Deleted the ASR/panel files, fetch script, Makefile targets/deps, menu item,
  settings key, PCM tap, Session methods, subtitle log fields/column/viewer.
- Deleted the model directory from Application Support.
- `SUBTITLES.md` (this file) is the only remaining reference.

## 10. Re-adding it

1. Restore the files/edits from git history around commits `dfd0666`–`e801bc6`.
2. Re-add the sherpa-onnx vendor/link rules and the ~72 MB Kroko model fetch.
3. Restore the `subtitles` fields on the last-heard log if the log integration
   is wanted.
4. Keep the level matching; raw AMBE output is too quiet for ASR.
5. Re-test on live English audio, not just clean WAVs.
