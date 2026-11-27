/* Copyright (c) 2024-2026 Gravity Compile. MIT License; see LICENSE. */
/* See include/gx_music_post.h. */
#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include "include/gx_music_post.h"

#define GXMP_DUCK_THRESHOLD_RMS 700.0f /* int16 scale, as Android MusicMixKernel */
#define GXMP_MAX_LEAD_MS 100           /* monitor ahead of capture, at most */

struct gxmp {
  /* float bits, relaxed atomics: the monitor may read a slot the producer is
   * refilling; it detects that and drops the block (see gxmp_monitor_read). */
  _Atomic uint32_t *ring;
  int32_t cap;
  _Atomic int64_t w;  /* producer */
  _Atomic int64_t rc; /* capture */
  _Atomic int64_t rm; /* monitor */

  /* flush: control (on the producer thread) bumps gen and stores the write
   * position; each reader re-bases at its next call and acks the gen. */
  _Atomic int32_t gen;
  _Atomic int64_t flush_pos;
  _Atomic int32_t cap_gen; /* capture's acked gen */
  int32_t mon_gen;         /* monitor thread only */

  _Atomic int32_t eof;
  _Atomic int32_t drained;
  _Atomic int64_t consumed;
  _Atomic uint64_t last_ns;

  /* parameters (float bits) */
  _Atomic uint32_t music_gain_bits;
  _Atomic uint32_t mic_gain_bits;
  _Atomic uint32_t duck_level_bits;
  _Atomic int32_t ducking;
  _Atomic int32_t running;
  _Atomic int32_t active;
  _Atomic int32_t delay_target;

  /* capture-thread state */
  float *dl;
  int32_t dl_mask;
  int64_t dl_w;
  int32_t delay;       /* in use */
  int64_t dl_fade;     /* samples since the delay line was cleared, minus delay */
  float env;           /* 0..1 */
  float duck;          /* duck_level..1 */
  float gain_prev;     /* music gain * duck at the end of the last buffer */
  _Atomic uint32_t env_bits;     /* env snapshot for the monitor */
  _Atomic uint32_t voice_rms_bits;
  _Atomic uint32_t duck_bits;
  _Atomic int32_t paused_silent;
  _Atomic int32_t cap_rate; /* the capture rate seen last (monitor lead) */
};

static inline uint32_t f2u(float f) { uint32_t u; memcpy(&u, &f, 4); return u; }
static inline float u2f(uint32_t u) { float f; memcpy(&f, &u, 4); return f; }
static inline float clampf(float v, float lo, float hi) { return v < lo ? lo : (v > hi ? hi : v); }

uint64_t gxmp_now_ns(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}

gxmp *gxmp_new(int32_t capacity_frames, int32_t max_delay_frames) {
  if (capacity_frames < 256 || max_delay_frames < 0) return NULL;
  gxmp *m = (gxmp *)calloc(1, sizeof(gxmp));
  if (!m) return NULL;
  m->ring = (_Atomic uint32_t *)calloc((size_t)capacity_frames, sizeof(uint32_t));
  int32_t L = 1;
  while (L < max_delay_frames + 4096) L <<= 1;
  m->dl = (float *)calloc((size_t)L, sizeof(float));
  if (!m->ring || !m->dl) { free((void *)m->ring); free(m->dl); free(m); return NULL; }
  m->cap = capacity_frames;
  m->dl_mask = L - 1;
  atomic_init(&m->w, 0); atomic_init(&m->rc, 0); atomic_init(&m->rm, 0);
  atomic_init(&m->gen, 0); atomic_init(&m->flush_pos, 0); atomic_init(&m->cap_gen, 0);
  atomic_init(&m->eof, 0); atomic_init(&m->drained, 0); atomic_init(&m->consumed, 0);
  atomic_init(&m->last_ns, 0);
  atomic_init(&m->music_gain_bits, f2u(1.0f));
  atomic_init(&m->mic_gain_bits, f2u(1.0f));
  atomic_init(&m->duck_level_bits, f2u(0.35f));
  atomic_init(&m->ducking, 0); atomic_init(&m->running, 1); atomic_init(&m->active, 0);
  atomic_init(&m->delay_target, 0);
  atomic_init(&m->env_bits, f2u(0.0f)); atomic_init(&m->voice_rms_bits, f2u(0.0f));
  atomic_init(&m->duck_bits, f2u(1.0f)); atomic_init(&m->paused_silent, 0);
  atomic_init(&m->cap_rate, 0);
  m->env = 0.0f; m->duck = 1.0f; m->gain_prev = 1.0f;
  m->dl_fade = 0;
  return m;
}

void gxmp_free(gxmp *m) {
  if (!m) return;
  free((void *)m->ring); free(m->dl); free(m);
}

/* ---- producer ---- */

/* The capture position the producer must not overwrite past. */
static int64_t capture_floor(const gxmp *m) {
  int32_t g = atomic_load_explicit(&((gxmp *)m)->gen, memory_order_acquire);
  if (atomic_load_explicit(&((gxmp *)m)->cap_gen, memory_order_acquire) != g)
    return atomic_load_explicit(&((gxmp *)m)->flush_pos, memory_order_acquire);
  return atomic_load_explicit(&((gxmp *)m)->rc, memory_order_acquire);
}

int32_t gxmp_space(const gxmp *m) {
  int64_t w = atomic_load_explicit(&((gxmp *)m)->w, memory_order_relaxed);
  int64_t used = w - capture_floor(m);
  if (used < 0) used = 0;
  int64_t s = (int64_t)m->cap - used;
  return s < 0 ? 0 : (int32_t)s;
}

int32_t gxmp_write(gxmp *m, const float *src, int32_t n) {
  int32_t s = gxmp_space(m);
  if (n > s) n = s;
  if (n <= 0) return 0;
  int64_t w = atomic_load_explicit(&m->w, memory_order_relaxed);
  for (int32_t i = 0; i < n; i++)
    atomic_store_explicit(&m->ring[(w + i) % m->cap], f2u(src[i]), memory_order_relaxed);
  atomic_store_explicit(&m->w, w + n, memory_order_release);
  return n;
}

void gxmp_set_eof(gxmp *m, int32_t on) { atomic_store_explicit(&m->eof, on ? 1 : 0, memory_order_release); }

/* ---- control ---- */

void gxmp_flush(gxmp *m) {
  atomic_store_explicit(&m->eof, 0, memory_order_release);
  atomic_store_explicit(&m->drained, 0, memory_order_release);
  atomic_store_explicit(&m->flush_pos, atomic_load_explicit(&m->w, memory_order_acquire), memory_order_release);
  atomic_fetch_add_explicit(&m->gen, 1, memory_order_acq_rel);
}

void gxmp_set_music_gain(gxmp *m, float g) { atomic_store(&m->music_gain_bits, f2u(clampf(g, 0.0f, 2.0f))); }
void gxmp_set_mic_gain(gxmp *m, float g) { atomic_store(&m->mic_gain_bits, f2u(clampf(g, 0.0f, 2.0f))); }
void gxmp_set_ducking(gxmp *m, int32_t on, float level) {
  atomic_store(&m->duck_level_bits, f2u(clampf(level, 0.0f, 1.0f)));
  atomic_store(&m->ducking, on ? 1 : 0);
}
void gxmp_set_running(gxmp *m, int32_t on) { atomic_store(&m->running, on ? 1 : 0); }
void gxmp_set_active(gxmp *m, int32_t on) { atomic_store(&m->active, on ? 1 : 0); }
void gxmp_set_delay(gxmp *m, int32_t frames) {
  int32_t maxd = m->dl_mask + 1 - 4096;
  atomic_store(&m->delay_target, frames < 0 ? 0 : (frames > maxd ? maxd : frames));
}

int64_t gxmp_consumed(const gxmp *m) {
  gxmp *mm = (gxmp *)m;
  if (atomic_load_explicit(&mm->cap_gen, memory_order_acquire) != atomic_load_explicit(&mm->gen, memory_order_acquire))
    return 0; /* a flush the capture thread has not seen yet */
  return atomic_load_explicit(&mm->consumed, memory_order_acquire);
}
uint64_t gxmp_last_consume_ns(const gxmp *m) { return atomic_load(&((gxmp *)m)->last_ns); }
int32_t gxmp_active(const gxmp *m) { return atomic_load(&((gxmp *)m)->active); }
int32_t gxmp_drained(const gxmp *m) { return atomic_load(&((gxmp *)m)->drained); }
int32_t gxmp_paused_silent(const gxmp *m) { return atomic_load(&((gxmp *)m)->paused_silent); }
float gxmp_last_voice_rms(const gxmp *m) { return u2f(atomic_load(&((gxmp *)m)->voice_rms_bits)); }
float gxmp_duck(const gxmp *m) { return u2f(atomic_load(&((gxmp *)m)->duck_bits)); }

/* ---- capture thread ---- */

static void clear_delay_line(gxmp *m) {
  memset(m->dl, 0, sizeof(float) * (size_t)(m->dl_mask + 1));
  m->dl_fade = -(int64_t)m->delay;
}

int32_t gxmp_process(gxmp *m, float *voice, int32_t frames, int32_t rate) {
  if (!m || !voice || frames <= 0 || rate <= 0) return 0;
  atomic_store_explicit(&m->cap_rate, rate, memory_order_relaxed);

  /* a flush: re-base at the producer's flush position */
  int32_t g = atomic_load_explicit(&m->gen, memory_order_acquire);
  if (atomic_load_explicit(&m->cap_gen, memory_order_relaxed) != g) {
    atomic_store_explicit(&m->rc, atomic_load_explicit(&m->flush_pos, memory_order_acquire), memory_order_release);
    atomic_store_explicit(&m->consumed, 0, memory_order_release);
    atomic_store_explicit(&m->last_ns, 0, memory_order_release);
    clear_delay_line(m);
    m->env = 0.0f; /* a new track / seek fades in */
    atomic_store_explicit(&m->cap_gen, g, memory_order_release);
  }

  if (!atomic_load_explicit(&m->active, memory_order_acquire)) {
    m->env = 0.0f;
    atomic_store(&m->env_bits, f2u(0.0f));
    return 0;
  }

  /* delay change: clear and fade the line back in (an effect switch) */
  int32_t dt = atomic_load_explicit(&m->delay_target, memory_order_relaxed);
  if (dt != m->delay) {
    m->delay = dt;
    clear_delay_line(m);
  }

  const float mic_gain = u2f(atomic_load(&m->mic_gain_bits));
  const float music_gain = u2f(atomic_load(&m->music_gain_bits));
  const int running = atomic_load(&m->running);
  const float ramp = (float)rate / 50.0f; /* 20 ms */
  const float env_step = 1.0f / (ramp < 1.0f ? 1.0f : ramp);
  const float env_target = running ? 1.0f : 0.0f;

  /* voice RMS after the effect, before mic gain: a muted voice never ducks */
  double acc = 0.0;
  for (int32_t i = 0; i < frames; i++) acc += (double)voice[i] * voice[i];
  const float rms = (float)sqrt(acc / frames);
  atomic_store(&m->voice_rms_bits, f2u(rms));

  const float bps = (float)rate / (float)frames;
  const int ducking = atomic_load(&m->ducking);
  const float duck_level = u2f(atomic_load(&m->duck_level_bits));
  const float duck_target = (ducking && rms > GXMP_DUCK_THRESHOLD_RMS) ? duck_level : 1.0f;
  float attack = 1.0f / (0.03f * bps); if (attack > 1.0f) attack = 1.0f;
  float release = 1.0f / (0.4f * bps); if (release > 1.0f) release = 1.0f;
  if (duck_target < m->duck) { m->duck -= attack; if (m->duck < duck_target) m->duck = duck_target; }
  else { m->duck += release; if (m->duck > duck_target) m->duck = duck_target; }
  atomic_store(&m->duck_bits, f2u(m->duck));

  /* paused and faded: hold everything (position, delay line) */
  if (!running && m->env <= 0.0f) {
    atomic_store(&m->paused_silent, 1);
    for (int32_t i = 0; i < frames; i++) {
      float v = voice[i] * mic_gain;
      voice[i] = clampf(v, -32768.0f, 32767.0f);
    }
    atomic_store(&m->env_bits, f2u(0.0f));
    return 0;
  }
  atomic_store(&m->paused_silent, 0);

  /* read up to `frames` music frames */
  int64_t rc = atomic_load_explicit(&m->rc, memory_order_relaxed);
  int64_t w = atomic_load_explicit(&m->w, memory_order_acquire);
  int64_t avail = w - rc;
  int32_t got = avail < frames ? (int32_t)(avail < 0 ? 0 : avail) : frames;

  const float g0 = m->gain_prev;
  const float g1 = music_gain * m->duck;
  for (int32_t i = 0; i < frames; i++) {
    float in = i < got ? u2f(atomic_load_explicit(&m->ring[(rc + i) % m->cap], memory_order_relaxed)) : 0.0f;
    m->dl[m->dl_w & m->dl_mask] = in;
    float mus = m->dl[(m->dl_w - m->delay) & m->dl_mask];
    m->dl_w++;
    float fade = 1.0f;
    if (m->dl_fade < (int64_t)ramp) {
      fade = m->dl_fade <= 0 ? 0.0f : (float)m->dl_fade / ramp;
      m->dl_fade++;
    }
    if (m->env < env_target) { m->env += env_step; if (m->env > env_target) m->env = env_target; }
    else if (m->env > env_target) { m->env -= env_step; if (m->env < env_target) m->env = env_target; }
    float gi = g0 + (g1 - g0) * ((float)(i + 1) / (float)frames);
    float v = voice[i] * mic_gain + mus * gi * m->env * fade;
    voice[i] = clampf(v, -32768.0f, 32767.0f);
  }
  m->gain_prev = g1;
  atomic_store(&m->env_bits, f2u(m->env));

  if (got > 0) {
    atomic_store_explicit(&m->rc, rc + got, memory_order_release);
    atomic_fetch_add_explicit(&m->consumed, got, memory_order_acq_rel);
    atomic_store_explicit(&m->last_ns, gxmp_now_ns(), memory_order_release);
  }
  if (atomic_load_explicit(&m->eof, memory_order_acquire) && rc + got >= w) {
    atomic_store_explicit(&m->drained, 1, memory_order_release);
  }
  return got;
}

/* ---- monitor thread ---- */

void gxmp_monitor_read(gxmp *m, float *dst, int32_t n) {
  if (!m || !dst || n <= 0) return;
  memset(dst, 0, sizeof(float) * (size_t)n);
  if (!atomic_load(&m->active)) return;
  int32_t g = atomic_load_explicit(&m->gen, memory_order_acquire);
  int64_t rm = atomic_load_explicit(&m->rm, memory_order_relaxed);
  if (m->mon_gen != g) {
    rm = atomic_load_explicit(&m->flush_pos, memory_order_acquire);
    m->mon_gen = g;
  }
  int64_t rc = capture_floor(m);
  int64_t w = atomic_load_explicit(&m->w, memory_order_acquire);
  if (rm < rc) rm = rc; /* never behind what the producer may overwrite */
  if (rm > w) rm = w;
  /* stay close to the capture position: same device clock, so this only
   * re-syncs after start-up or a capture stall */
  int32_t rate = atomic_load_explicit(&m->cap_rate, memory_order_relaxed);
  if (rate > 0 && rm - rc > (int64_t)rate * GXMP_MAX_LEAD_MS / 1000) rm = rc;
  float gain = u2f(atomic_load(&m->music_gain_bits)) * u2f(atomic_load(&m->env_bits));
  if (atomic_load(&m->paused_silent) || gain <= 0.0f) {
    atomic_store_explicit(&m->rm, rm, memory_order_relaxed);
    return;
  }
  int64_t avail = w - rm;
  int32_t take = avail < n ? (int32_t)avail : n;
  for (int32_t i = 0; i < take; i++)
    dst[i] = u2f(atomic_load_explicit(&m->ring[(rm + i) % m->cap], memory_order_relaxed)) * gain;
  /* the producer may have refilled slots behind the capture reader while we
   * copied: anything older than (write - capacity) is not this track's frame */
  atomic_thread_fence(memory_order_acquire);
  int64_t w_after = atomic_load_explicit(&m->w, memory_order_acquire);
  if (w_after - m->cap > rm) memset(dst, 0, sizeof(float) * (size_t)n);
  rm += take;
  atomic_store_explicit(&m->rm, rm, memory_order_relaxed);
}
