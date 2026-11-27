/* Copyright (c) 2024-2026 Gravity Compile. MIT License; see LICENSE. */
/* Host tests for the iOS post-effect music mix (gx_music_post). Run: ios/tests/run.sh */
#include <math.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "gx_music_post.h"

#define SR 48000
#define F 480 /* 10 ms */

static int failures = 0;
#define CHECK(cond, ...)                                     \
  do {                                                       \
    if (!(cond)) {                                           \
      failures++;                                            \
      fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__);   \
      fprintf(stderr, __VA_ARGS__);                          \
      fprintf(stderr, "\n");                                 \
    }                                                        \
  } while (0)

static void fill(float *b, int n, float v) { for (int i = 0; i < n; i++) b[i] = v; }

static void write_const(gxmp *m, float v, int n) {
  float *b = malloc(sizeof(float) * n);
  fill(b, n, v);
  int got = gxmp_write(m, b, n);
  CHECK(got == n, "write %d of %d", got, n);
  free(b);
}

/* inactive: the voice passes untouched, nothing consumed */
static void test_inactive_passthrough(void) {
  gxmp *m = gxmp_new(SR, 8192);
  write_const(m, 1000, F * 4);
  float v[F]; fill(v, F, 123);
  CHECK(gxmp_process(m, v, F, SR) == 0, "consumed while inactive");
  for (int i = 0; i < F; i++) CHECK(v[i] == 123, "voice changed at %d: %f", i, v[i]);
  CHECK(gxmp_consumed(m) == 0, "consumed count");
  gxmp_free(m);
}

/* active: music is added after a 20 ms fade-in; consumed counts frames */
static void test_mix_and_fade_in(void) {
  gxmp *m = gxmp_new(SR, 8192);
  gxmp_set_active(m, 1);
  write_const(m, 1000, F * 10);
  float v[F];
  for (int b = 0; b < 5; b++) { fill(v, F, 0); gxmp_process(m, v, F, SR); }
  CHECK(fabsf(v[F - 1] - 1000) < 1, "after fade-in: %f", v[F - 1]);
  CHECK(gxmp_consumed(m) == F * 5, "consumed %lld", (long long)gxmp_consumed(m));
  CHECK(gxmp_last_consume_ns(m) > 0, "no consume time");
  gxmp_free(m);
}

/* mic gain applies to the voice only; music gain to the music only */
static void test_gains(void) {
  gxmp *m = gxmp_new(SR, 8192);
  gxmp_set_active(m, 1);
  gxmp_set_mic_gain(m, 0.5f);
  gxmp_set_music_gain(m, 0.25f);
  write_const(m, 1000, F * 20);
  float v[F];
  for (int b = 0; b < 10; b++) { fill(v, F, 200); gxmp_process(m, v, F, SR); }
  /* 200 * 0.5 + 1000 * 0.25 = 350 */
  CHECK(fabsf(v[F - 1] - 350) < 1, "mixed %f", v[F - 1]);
  gxmp_free(m);
}

/* the delay line holds the music back by the NS + effect latency */
static void test_delay(void) {
  gxmp *m = gxmp_new(SR, 8192);
  gxmp_set_active(m, 1);
  gxmp_set_delay(m, 960); /* 20 ms = 2 buffers */
  /* a ramp so the delay is visible */
  float src[F * 20];
  for (int i = 0; i < F * 20; i++) src[i] = (float)i;
  CHECK(gxmp_write(m, src, F * 20) == F * 20, "write");
  float v[F];
  int b;
  for (b = 0; b < 8; b++) { fill(v, F, 0); gxmp_process(m, v, F, SR); }
  /* last sample written to the line = 8*F-1; out = that minus 960 */
  float want = (float)(8 * F - 1 - 960);
  CHECK(fabsf(v[F - 1] - want) < 1, "delayed %f want %f", v[F - 1], want);
  gxmp_free(m);
}

/* ducking: the music drops to the duck level while the voice is loud */
static void test_ducking(void) {
  gxmp *m = gxmp_new(SR, 8192);
  gxmp_set_active(m, 1);
  gxmp_set_ducking(m, 1, 0.3f);
  write_const(m, 1000, F * 60);
  float v[F];
  for (int b = 0; b < 20; b++) { fill(v, F, 3000); gxmp_process(m, v, F, SR); }
  CHECK(fabsf(gxmp_duck(m) - 0.3f) < 0.01f, "duck %f", gxmp_duck(m));
  CHECK(fabsf(v[F - 1] - (3000 + 300)) < 2, "ducked mix %f", v[F - 1]);
  /* quiet: releases back toward 1 over ~400 ms */
  for (int b = 0; b < 50; b++) { fill(v, F, 0); gxmp_process(m, v, F, SR); }
  CHECK(gxmp_duck(m) > 0.99f, "released %f", gxmp_duck(m));
  gxmp_free(m);
}

/* pause: fades out, then consumption stops and the position holds */
static void test_pause_holds(void) {
  gxmp *m = gxmp_new(SR, 8192);
  gxmp_set_active(m, 1);
  write_const(m, 1000, F * 40);
  float v[F];
  for (int b = 0; b < 5; b++) { fill(v, F, 0); gxmp_process(m, v, F, SR); }
  gxmp_set_running(m, 0);
  for (int b = 0; b < 5; b++) { fill(v, F, 0); gxmp_process(m, v, F, SR); }
  CHECK(gxmp_paused_silent(m), "not paused after the fade");
  int64_t c = gxmp_consumed(m);
  for (int b = 0; b < 5; b++) { fill(v, F, 7); gxmp_process(m, v, F, SR); }
  CHECK(gxmp_consumed(m) == c, "consumed while paused");
  CHECK(v[0] == 7 && v[F - 1] == 7, "paused output not voice-only: %f", v[0]);
  gxmp_set_running(m, 1);
  fill(v, F, 0); gxmp_process(m, v, F, SR);
  CHECK(gxmp_consumed(m) == c + F, "resume did not consume");
  gxmp_free(m);
}

/* flush (seek): consumed restarts at 0 at once, readers re-base */
static void test_flush(void) {
  gxmp *m = gxmp_new(SR, 8192);
  gxmp_set_active(m, 1);
  write_const(m, 1000, F * 10);
  float v[F];
  for (int b = 0; b < 3; b++) { fill(v, F, 0); gxmp_process(m, v, F, SR); }
  gxmp_flush(m);
  CHECK(gxmp_consumed(m) == 0, "consumed after flush before capture %lld", (long long)gxmp_consumed(m));
  write_const(m, -500, F * 10);
  for (int b = 0; b < 5; b++) { fill(v, F, 0); gxmp_process(m, v, F, SR); }
  CHECK(gxmp_consumed(m) == F * 5, "consumed after seek %lld", (long long)gxmp_consumed(m));
  CHECK(fabsf(v[F - 1] + 500) < 1, "old track leaked: %f", v[F - 1]);
  gxmp_free(m);
}

/* eof: drained only once every buffered frame was consumed */
static void test_eof_drained(void) {
  gxmp *m = gxmp_new(SR, 8192);
  gxmp_set_active(m, 1);
  write_const(m, 1000, F * 2 + 100);
  gxmp_set_eof(m, 1);
  float v[F];
  fill(v, F, 0); gxmp_process(m, v, F, SR);
  fill(v, F, 0); gxmp_process(m, v, F, SR);
  CHECK(!gxmp_drained(m), "drained early");
  fill(v, F, 0); gxmp_process(m, v, F, SR);
  CHECK(gxmp_drained(m), "not drained");
  gxmp_free(m);
}

/* the producer never overwrites unconsumed frames */
static void test_space(void) {
  gxmp *m = gxmp_new(4800, 8192);
  gxmp_set_active(m, 1);
  CHECK(gxmp_space(m) == 4800, "space %d", gxmp_space(m));
  write_const(m, 1, 4800);
  float one = 1;
  CHECK(gxmp_write(m, &one, 1) == 0, "overwrote");
  float v[F]; fill(v, F, 0); gxmp_process(m, v, F, SR);
  CHECK(gxmp_space(m) == F, "space after read %d", gxmp_space(m));
  gxmp_free(m);
}

/* the monitor plays the music at the capture position, not ducked */
static void test_monitor(void) {
  gxmp *m = gxmp_new(SR, 8192);
  gxmp_set_active(m, 1);
  gxmp_set_ducking(m, 1, 0.2f);
  float src[F * 20];
  for (int i = 0; i < F * 20; i++) src[i] = (float)(i % 1000);
  gxmp_write(m, src, F * 20);
  float v[F], mon[F];
  for (int b = 0; b < 4; b++) { fill(v, F, 5000); gxmp_process(m, v, F, SR); }
  gxmp_monitor_read(m, mon, F);
  /* starts at the capture position (4F), full music gain (env 1) */
  CHECK(fabsf(mon[0] - (float)((4 * F) % 1000)) < 1, "monitor start %f", mon[0]);
  /* inactive: silence */
  gxmp_set_active(m, 0);
  gxmp_monitor_read(m, mon, F);
  CHECK(mon[0] == 0 && mon[F - 1] == 0, "monitor not silent when inactive");
  gxmp_free(m);
}

/* clipping */
static void test_clip(void) {
  gxmp *m = gxmp_new(SR, 8192);
  gxmp_set_active(m, 1);
  write_const(m, 30000, F * 10);
  float v[F];
  for (int b = 0; b < 5; b++) { fill(v, F, 30000); gxmp_process(m, v, F, SR); }
  CHECK(v[F - 1] <= 32767 && v[F - 1] >= 32766, "clip %f", v[F - 1]);
  gxmp_free(m);
}

/* threads: producer + capture + monitor concurrently, no lost / duplicated
 * frames on the capture side (run under ThreadSanitizer by run.sh) */
typedef struct { gxmp *m; int frames; volatile int stop; } stress;
static void *producer(void *p) {
  stress *s = (stress *)p;
  float buf[256];
  int next = 0;
  while (next < s->frames) {
    int n = 256; if (next + n > s->frames) n = s->frames - next;
    for (int i = 0; i < n; i++) buf[i] = (float)((next + i) % 20000);
    int got = gxmp_write(s->m, buf, n);
    next += got;
  }
  gxmp_set_eof(s->m, 1);
  return NULL;
}
static void *monitor(void *p) {
  stress *s = (stress *)p;
  float buf[512];
  while (!s->stop) gxmp_monitor_read(s->m, buf, 512);
  return NULL;
}
static void test_stress(void) {
  gxmp *m = gxmp_new(9600, 8192);
  gxmp_set_active(m, 1);
  stress s = {m, SR * 5, 0};
  pthread_t tp, tm;
  pthread_create(&tp, NULL, producer, &s);
  pthread_create(&tm, NULL, monitor, &s);
  float v[F];
  int64_t total = 0;
  int guard = 0;
  while (!gxmp_drained(m) && guard++ < 1000000) {
    fill(v, F, 0);
    total += gxmp_process(m, v, F, SR);
  }
  s.stop = 1;
  pthread_join(tp, NULL);
  pthread_join(tm, NULL);
  CHECK(total == SR * 5, "consumed %lld of %d", (long long)total, SR * 5);
  CHECK(gxmp_consumed(m) == SR * 5, "count %lld", (long long)gxmp_consumed(m));
  gxmp_free(m);
}

int main(void) {
  test_inactive_passthrough();
  test_mix_and_fade_in();
  test_gains();
  test_delay();
  test_ducking();
  test_pause_holds();
  test_flush();
  test_eof_drained();
  test_space();
  test_monitor();
  test_clip();
  test_stress();
  if (failures) { fprintf(stderr, "%d failure(s)\n", failures); return 1; }
  printf("gx_music_post: all tests passed\n");
  return 0;
}
