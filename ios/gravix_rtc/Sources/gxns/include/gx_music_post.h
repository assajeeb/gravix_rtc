/* Copyright (c) 2024-2026 Gravity Compile. MIT License; see LICENSE. */
/* gx_music_post: room music added to the capture stream AFTER noise
 * suppression and the voice effect (iOS, gravix_rtc 0.12.0). Plain C so it is
 * unit-tested on the host (test/native/gx_music_post_test.c).
 *
 * Threads:
 *  - producer (the decoder feeder): gxmp_space / gxmp_write / gxmp_set_eof
 *  - capture (WebRTC APM post-processing): gxmp_process, never allocates/locks
 *  - monitor (the output render callback): gxmp_monitor_read
 *  - control: everything else; parameters are atomics, read once per buffer.
 *
 * All audio is mono float at the capture rate, int16 scale (+-32768), the
 * RTCAudioBuffer layout.
 *
 * out = clip(voice * mic_gain + delay(music) * music_gain * duck * env)
 *  - delay: the music waits for the voice's NS + effect latency (set from
 *    gx_ns / gx_fx status) so listeners hear both aligned.
 *  - duck: with ducking on, the music gain follows duck_level while the voice
 *    (after the effect, before mic_gain) is above the threshold; ~30 ms
 *    attack, ~400 ms release (the Android MusicMixKernel constants).
 *  - env: a 20 ms linear fade for pause / resume / stop; consumption stops
 *    only once a pause has faded to 0, so the position holds exactly. */
#ifndef GX_MUSIC_POST_H
#define GX_MUSIC_POST_H
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

typedef struct gxmp gxmp;

/* capacity_frames: ring size (e.g. 1 s at 48 kHz); max_delay_frames: the
 * largest NS + effect delay accepted (e.g. 8192). NULL on allocation failure. */
gxmp *gxmp_new(int32_t capacity_frames, int32_t max_delay_frames);
void gxmp_free(gxmp *m);

/* ---- producer ---- */
/* Frames the producer may write now. */
int32_t gxmp_space(const gxmp *m);
/* Copies up to n frames; returns how many were written. */
int32_t gxmp_write(gxmp *m, const float *src, int32_t n);
/* No more input until the next flush (end of file, not looping). */
void gxmp_set_eof(gxmp *m, int32_t on);

/* ---- control ---- */
/* Drops everything buffered (seek / new track): the capture and monitor
 * readers skip to the current write position at their next call, the delay
 * line is cleared, the consumed count restarts at 0 and eof / drained clear. */
void gxmp_flush(gxmp *m);
void gxmp_set_music_gain(gxmp *m, float g); /* 0..2 */
void gxmp_set_mic_gain(gxmp *m, float g);   /* 0..2 */
void gxmp_set_ducking(gxmp *m, int32_t on, float level);
/* 1 = play, 0 = pause (fade out, then hold). */
void gxmp_set_running(gxmp *m, int32_t on);
/* 1 = the session is live (mixing); 0 = the voice passes untouched. */
void gxmp_set_active(gxmp *m, int32_t on);
void gxmp_set_delay(gxmp *m, int32_t frames);
/* Frames consumed by the capture thread since the last flush. */
int64_t gxmp_consumed(const gxmp *m);
/* gxmp_now_ns() of the last capture read that consumed music (0 = none). */
uint64_t gxmp_last_consume_ns(const gxmp *m);
/* The eof was reached and every buffered frame has been consumed. */
int32_t gxmp_drained(const gxmp *m);
/* A pause request has faded to silence (consumption has stopped). */
int32_t gxmp_paused_silent(const gxmp *m);
/* The session is live (gxmp_set_active). */
int32_t gxmp_active(const gxmp *m);
/* Monotonic clock used by gxmp_last_consume_ns (ns). */
uint64_t gxmp_now_ns(void);
/* Last buffer's voice RMS (after the effect, before mic gain) and duck. */
float gxmp_last_voice_rms(const gxmp *m);
float gxmp_duck(const gxmp *m);

/* ---- capture thread ---- */
/* Mixes into voice[0..frames) in place; rate sizes the time constants.
 * Returns the music frames consumed (0 while inactive / paused / empty). */
int32_t gxmp_process(gxmp *m, float *voice, int32_t frames, int32_t rate);

/* ---- monitor thread ---- */
/* The host's monitor: up to n frames at or ahead of the capture position,
 * music gain * env applied (not ducked); silence where nothing is buffered.
 * Always fills n frames. */
void gxmp_monitor_read(gxmp *m, float *dst, int32_t n);

#ifdef __cplusplus
}
#endif
#endif
