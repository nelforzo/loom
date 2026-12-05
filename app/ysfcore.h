// Minimal C interface to the YSF receive engine, so the SwiftUI menu-bar app
// can drive it without C++ interop.
#ifndef YSF_CORE_H
#define YSF_CORE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct YsfCore YsfCore;

YsfCore* ysf_create(const char* callsign);
void     ysf_destroy(YsfCore*);
int      ysf_start(YsfCore*, const char* host, int port);
void     ysf_stop(YsfCore*);
void     ysf_set_muted(YsfCore*, int muted);
void     ysf_set_delay(YsfCore*, int datagrams);
/* Experimental: ask the reflector to put this session in a DG-ID room. */
void     ysf_set_room(YsfCore*, int dgid);
int      ysf_get_room(YsfCore*);
/* Linear output gain (1.0 = decoder level). */
void     ysf_set_gain(YsfCore*, float gain);
float    ysf_get_gain(YsfCore*);

int      ysf_is_running(YsfCore*);
int      ysf_get_packets(YsfCore*);
int      ysf_get_frames(YsfCore*);
/* Count of detected transmissions (callsign changes and gaps). */
int      ysf_get_overs(YsfCore*);

/* Tap decoded 8 kHz PCM for subtitles. */
void     ysf_set_subtitle_capture(YsfCore*, int enabled);
int      ysf_read_subtitle_pcm(YsfCore*, int16_t* out, int max);
int      ysf_get_dgid(YsfCore*);
/* Copy a NUL-terminated snapshot into buf; never returns NULL. */
void     ysf_get_status(YsfCore*, char* buf, int n);
void     ysf_get_source(YsfCore*, char* buf, int n);
void     ysf_get_message(YsfCore*, char* buf, int n);

#ifdef __cplusplus
}
#endif

#endif
