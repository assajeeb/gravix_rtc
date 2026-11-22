/* Copyright (c) 2024-2026 Gravity Compile. MIT License; see LICENSE. */
#include "gx_ns.h"

#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#include "gx_ns_timer.h"
#include "rnnoise.h"
#include "speex_resampler.h"

#define NB_RATES 6
#define GX_PI 3.14159265358979323846
#define GX_NS_TALK_WIN 100  /* talk detector: 1 s of post-NS block levels */
#define GX_NS_TALK_WARM 200 /* the first 2 s (RNNoise's output on noise still rising) ... */
#define GX_NS_TALK_WIN0 30  /* ... compare with the last 300 ms only */
static const int k_rates[NB_RATES] = {8000, 16000, 24000, 32000, 44100, 48000};

#define SRC_DRY 0
#define SRC_RNN 1
#define SRC_EXT 2

#define DELAY_FADE 240          /* 5 ms at 48 kHz */
#define DELAY_FORCE_BLOCKS 200  /* change the delay after 2 s even if never quiet */
#define RESAMPLE_SLACK 8        /* samples of FIFO headroom against resampler jitter */

/* ---------- small ring FIFO ---------- */
typedef struct {
  float *buf;
  int cap, r, count;
} fifo;

static int fifo_alloc(fifo *f, int cap) {
  f->buf = (float *)calloc((size_t)cap, sizeof(float));
  f->cap = cap;
  f->r = f->count = 0;
  return f->buf ? 0 : -1;
}
static void fifo_clear(fifo *f) { f->r = f->count = 0; }
static int fifo_push(fifo *f, const float *x, int n) {
  int i, w;
  if (n > f->cap - f->count) n = f->cap - f->count; /* never happens with our sizing */
  w = f->r + f->count;
  for (i = 0; i < n; i++) f->buf[(w + i) % f->cap] = x ? x[i] : 0.f;
  f->count += n;
  return n;
}
static int fifo_pop(fifo *f, float *x, int n) {
  int i;
  if (n > f->count) n = f->count;
  for (i = 0; i < n; i++) x[i] = f->buf[(f->r + i) % f->cap];
  f->r = (f->r + n) % f->cap;
  f->count -= n;
  return n;
}

/* ---------- delay line (48 kHz, block-wise) ---------- */
typedef struct {
  float *buf;
  int cap, w; /* w = next write position */
} delay_line;

static int dl_alloc(delay_line *d, int cap) {
  d->buf = (float *)calloc((size_t)cap, sizeof(float));
  d->cap = cap;
  d->w = 0;
  return d->buf ? 0 : -1;
}
static void dl_clear(delay_line *d) {
  memset(d->buf, 0, sizeof(float) * (size_t)d->cap);
  d->w = 0;
}
static void dl_write(delay_line *d, const float *x, int n) {
  int i;
  for (i = 0; i < n; i++) d->buf[(d->w + i) % d->cap] = x[i];
  d->w = (d->w + n) % d->cap;
}
/* The n samples written last, delayed by `delay` samples. */
static void dl_read(const delay_line *d, float *out, int n, int delay) {
  int i, start = d->w - n - delay;
  while (start < 0) start += d->cap;
  for (i = 0; i < n; i++) out[i] = d->buf[(start + i) % d->cap];
}

/* ---------- per-rate resamplers (pre-allocated) ---------- */
/* auto music detector (2026-11-20) */
#define GX_MU_N 1024      /* FFT size at 48 kHz (21 ms window, 10 ms hop) */
#define GX_MU_K0 4        /* analysed bins: ~190 Hz ... */
#define GX_MU_K1 110      /* ... ~5.2 kHz (46.9 Hz per bin) */
#define GX_MU_WIN 300     /* decision window: 3 s of blocks */
#define GX_MU_PEAKWIN 20  /* dip test: under the max of the last 200 ms ... */
#ifndef GX_MU_DIP_DB
#define GX_MU_DIP_DB 15.f /* ... by this much (speech pauses between words) */
#endif
#ifndef GX_MU_HOLD
#define GX_MU_HOLD 15     /* a spectral peak held 150 ms is a note */
#endif
#ifndef GX_MU_PROM_DB
#define GX_MU_PROM_DB 5.f /* peak prominence over its neighbourhood (8 missed dense mixes) */
#endif
#ifndef GX_MU_ENTER_DIP
#define GX_MU_ENTER_DIP 0.04f
#endif
#ifndef GX_MU_ENTER_TONAL
#define GX_MU_ENTER_TONAL 0.5f
#endif
#ifndef GX_MU_ENTER_ONSETS
#define GX_MU_ENTER_ONSETS 20
#endif
#ifndef GX_MU_STAY_DIP
#define GX_MU_STAY_DIP 0.12f
#endif
#ifndef GX_MU_STAY_TONAL
#define GX_MU_STAY_TONAL 0.12f
#endif
#ifndef GX_MU_STAY_ONSETS
#define GX_MU_STAY_ONSETS 10
#endif
#define GX_MU_ENTER_RUN 30   /* the enter test holds 300 ms (on top of the 3 s window) */
#define GX_MU_LEAVE_RUN 1500 /* the stay test fails for 15 s (0.11.4: was 3 s; gapped songs dropped out mid-song) */
#define GX_MU_RAMP 30        /* 300 ms fades */

typedef struct {
  int rate, block; /* block = samples per 10 ms at this rate */
  SpeexResamplerState *up, *down;
  int up_lat, down_lat; /* in samples at `rate` */
} rate_ctx;

struct gx_ns {
  gx_ns_config cfg;

  /* control (any thread) */
  _Atomic int req_engine, req_bypass, req_agc, req_agc_order, req_p95_budget, req_pregain;
  _Atomic float req_atten_db;
  _Atomic uint32_t req_reset, req_stats_reset;
  _Atomic(gx_ns_external_engine *) ext_ptr;
  gx_ns_external_engine ext_slots[2];
  int ext_slot_next;
  _Atomic uint32_t ext_gen;
  _Atomic uint32_t blocks;

  /* status published for readers */
  _Atomic int pub_active, pub_xfade, pub_reason, pub_rate, pub_latency;
  _Atomic float pub_vad, pub_gain_db, pub_pregain_db;
  _Atomic float pub_pg_applied_db, pub_agc_applied_db, pub_pause_att_db;
  atomic_int pub_talk;

  /* stream (audio thread only) */
  rate_ctx rates[NB_RATES];
  rate_ctx *rc;
  int need_reprime;
  int prefill;
  fifo in48, out_r;
  float *scratch_in48, *scratch_out_r;
  int scratch48_cap, scratch_r_cap;

  /* engines */
  DenoiseState *rnn;
  int rnn_running;
  float vad;
  uint32_t reset_seen, stats_reset_seen, ext_gen_seen;
  int ext_failed;
  int ext_slow;      /* rolling p95 over budget: studio demoted until the next attach */
  uint16_t ext_us[GX_NS_EXT_P95_WINDOW_MAX], ext_sel[GX_NS_EXT_P95_WINDOW_MAX];
  int ext_us_n, ext_us_w, ext_us_since;
  _Atomic uint32_t pub_ext_p95, pub_ext_slow, pub_ext_suppress;
  int ext_suppress;  /* output speech collapsed vs input: studio demoted until the next attach */
  int sup_run;       /* consecutive speech blocks with the collapse */
  float sup_in, sup_out; /* speech-gated power EMAs of the engine's input / output ([-1,1] scale) */
  float sup_rnn;         /* ... and of RNNoise's (its shadow) output on the same blocks */
  int reset_pending;
  int ext_preroll;

  /* delay compensation */
  int L;        /* output alignment latency at 48 kHz */
  delay_line dl_dry, dl_rnn, dl_ext;
  int quiet_wait;
  int delay_fade_in; /* samples left of the 5 ms fade-in after a delay change */

  /* crossfade */
  int cur, next, xf_pos, xf_len;
  int fade_in_pos; /* reset/rate fade-in progress, == xf_len when idle */
  gx_ns_reason reason;

  /* AGC + limiter */
  int have_level;
  float level_db, gain_db, prev_gain_lin;
  float nf_db; /* energy VAD noise floor */
  int nf_have; /* the floor starts at the first non-silent block's level */
  /* Talk detector + pause gate (DTX, 2026-10-21). "Talk" is judged on what the
   * NS leaves (post-NS level, pre-gain taken out, before our AGC) against its
   * minimum over the last second: speech dips between syllables, what RNNoise
   * leaves of noise does not. RNNoise's VAD alone calls swelling traffic
   * noise speech (~100% of blocks), and a slow noise floor follows the swells
   * too late. Out of talk (after a hangover) the pre-gain and AGC boosts ramp
   * to unity (values held), so neither lifts the noise over Opus' DTX
   * threshold; talk opens the gate at once. */
  float post_hist[GX_NS_TALK_WIN]; /* post-NS block levels, ring */
  int post_pos;
  float in_hist[3]; /* the last input block levels (the NS output lags them) */
  float exp_lvl_db, exp_prev_lin; /* pause expander: output level EMA, last gain */
  int exp_quiet;  /* blocks since the last talk block (the expander waits for a real pause) */
  int pnf_have;     /* blocks with signal seen, up to GX_NS_TALK_WARM */
  int talk_now;     /* this / the last block was talk */
  int talk_hang;    /* blocks of hangover left */
  /* Sustained talk (singer report 2026-11-20): a held sung note (or a legato
   * phrase) never rises 15 dB over its own 1 s minimum, so it used to stop
   * counting as talk after ~1 s and the pause expander cut it by 15 dB. Talk
   * that is going on stays talk while it holds near the level it started at
   * and well over the level of the last real pause. */
  float talk_lvl_db;  /* post-NS level of talk onsets (EMA over rise-detected talk blocks) */
  float quiet_db;     /* post-NS level of the last pause (EMA over pause blocks) */
  float in_quiet_db;  /* input level of the last pause (an NS that erased loud input is no pause) */
  int quiet_have;     /* a pause has been seen (quiet_db is valid) */
  int sus_run;        /* blocks of sustained talk since the last rise-detected one */
  float lvl_jit_db;   /* EMA of the block-to-block change of the post-NS level: a voice
                       * (shimmer, vibrato) moves, a mains buzz / a fan's hum is flat */
  float prev_post_db;
  float pg_applied_db; /* pre-gain actually applied to the last block */
  float gate;
  float lim_env, lim_rel, lim_ceil;

  /* pre-gain (before NS) */
  int pg_have;
  float pg_level_db, pg_gain_db, pg_prev_lin;

  /* block buffers */
  float blk[GX_NS_BLOCK], b_rnn[GX_NS_BLOCK], b_ext[GX_NS_BLOCK], b_tmp[GX_NS_BLOCK];
  float s_dry[GX_NS_BLOCK], s_rnn[GX_NS_BLOCK], s_ext[GX_NS_BLOCK];

  /* auto music (2026-11-20): detector on the input block before the pre-gain */
  _Atomic int req_auto_music;
  _Atomic uint32_t req_mu_reset;
  uint32_t mu_reset_seen;
  _Atomic float req_makeup_db;
  float mk_lin, mk_db; /* bypass makeup gain applied to the last block */
  /* singer level normaliser (0.11.4), audio thread; requests below */
  _Atomic float req_sl_target, req_sl_max, req_sl_rise;
  float sl_level_db, sl_gain_db;
  int sl_have, sl_loud; /* sl_loud: consecutive blocks 10 dB over the estimate */
  int sl_quiet;         /* 0.11.5: blocks in a row with nothing over the floor (pause guard) */
  int sl_act;           /* 0.11.5: blocks in a row with signal */
  float sl_duck_db;     /* 0.11.5: part of sl_gain_db taken off in a pause */
  /* level meters (0.11.4): ~1 s windows, published as dBFS */
  double lm_pre_acc, lm_post_acc;
  float lm_pre_pk, lm_post_pk;
  int lm_n;
  _Atomic float pub_pre_rms, pub_pre_pk, pub_post_rms, pub_post_pk, pub_mk_db, pub_sl_gain, pub_sl_level;
  atomic_int pub_music;
  _Atomic float pub_mu_dbg[7];
  float mu_buf[GX_MU_N];             /* the last GX_MU_N input samples */
  float mu_hann[GX_MU_N], mu_re[GX_MU_N], mu_im[GX_MU_N];
  float mu_twr[GX_MU_N / 2], mu_twi[GX_MU_N / 2];
  uint16_t mu_rev[GX_MU_N];
  float mu_db[GX_MU_K1 + 4];         /* power spectrum (dB) up to the last analysed bin + 3 */
  uint8_t mu_cnt[GX_MU_K1 + 1];      /* blocks a spectral peak has held (+-1 bin) */
  uint8_t mu_cnt2[GX_MU_K1 + 1];
  uint8_t mu_fl[GX_MU_WIN];          /* per block: bit0 dip, bit1 tonal */
  uint8_t mu_on[GX_MU_WIN];          /* per block: note onsets */
  int mu_pos, mu_fill, mu_sdip, mu_ston, mu_sons;
  float mu_lv[GX_MU_PEAKWIN];        /* block levels for the dip test */
  int mu_lpos;
  int mu_state, mu_run;              /* detected; blocks the enter / leave test has held */
  float mu_m;                        /* relax amount, ramps 0..1 over GX_MU_RAMP blocks */
  float mu_lvl_db;                   /* music level (EMA of block levels while detected) */
  int mu_have_lvl;

  gx_timer timer;
  _Atomic uint32_t underflows, ext_errors, switches;
};

typedef struct gx_ns gx_ns;

static float db_to_lin(float db) { return powf(10.f, db / 20.f); }

static float block_rms_db(const float *x, int n) {
  double acc = 0;
  int i;
  for (i = 0; i < n; i++) acc += (double)x[i] * x[i];
  acc /= n;
  if (acc < 1e-3) return -120.f;
  return (float)(10.0 * log10(acc / (32768.0 * 32768.0)));
}

void gx_ns_default_config(gx_ns_config *c) {
  memset(c, 0, sizeof(*c));
  c->max_frame_samples = 2048;
  c->crossfade_ms = 20;
  c->resampler_quality = 5;
  c->initial_engine = GX_NS_ENGINE_RNNOISE;
  c->agc_enabled = 1;
  c->agc_order = GX_NS_DEFAULT_AGC_ORDER;
  c->agc_target_dbfs = (float)GX_NS_DEFAULT_AGC_TARGET_DBFS;
  c->agc_max_gain_db = (float)GX_NS_DEFAULT_AGC_MAX_GAIN_DB;
  c->agc_min_gain_db = -10.f;
  c->limiter_dbfs = -1.f;
  c->watchdog_us = 8000;
  c->max_external_latency = 960;
  c->ext_atten_lim_db = (float)GX_NS_DEFAULT_ATTEN_LIM_DB;
  c->ext_p95_budget_us = GX_NS_DEFAULT_EXT_P95_BUDGET_US;
  c->ext_p95_window = GX_NS_DEFAULT_EXT_P95_WINDOW;
  c->pregain_enabled = 1;
  c->pregain_target_dbfs = (float)GX_NS_DEFAULT_PREGAIN_TARGET_DBFS;
  c->pregain_max_db = (float)GX_NS_DEFAULT_PREGAIN_MAX_DB;
}

float gx_ns_pregain_for_level(float speech_dbfs) {
  float g = (float)GX_NS_DEFAULT_PREGAIN_TARGET_DBFS - speech_dbfs;
  if (g > (float)GX_NS_DEFAULT_PREGAIN_MAX_DB) g = (float)GX_NS_DEFAULT_PREGAIN_MAX_DB;
  return g < 0.f ? 0.f : g;
}

const char *gx_ns_engine_name(gx_ns_engine e) {
  switch (e) {
    case GX_NS_ENGINE_RNNOISE: return "rnnoise";
    case GX_NS_ENGINE_DFN3: return "dfn3";
    default: return "off";
  }
}

const char *gx_ns_reason_name(gx_ns_reason r) {
  switch (r) {
    case GX_NS_REASON_BYPASS: return "music_bypass";
    case GX_NS_REASON_NO_EXTERNAL: return "studio_unavailable";
    case GX_NS_REASON_EXT_ERROR: return "studio_error";
    case GX_NS_REASON_DELAY_PENDING: return "delay_pending";
    case GX_NS_REASON_EXT_SLOW: return "studio_slow";
    case GX_NS_REASON_EXT_SUPPRESS: return "studio_suppress";
    default: return "ok";
  }
}

static gx_ns_engine src_engine(int src) {
  return src == SRC_RNN ? GX_NS_ENGINE_RNNOISE : src == SRC_EXT ? GX_NS_ENGINE_DFN3 : GX_NS_ENGINE_OFF;
}

void gx_ns_destroy(gx_ns *st) {
  int i;
  if (!st) return;
  for (i = 0; i < NB_RATES; i++) {
    if (st->rates[i].up) gx_resampler_destroy(st->rates[i].up);
    if (st->rates[i].down) gx_resampler_destroy(st->rates[i].down);
  }
  if (st->rnn) rnnoise_destroy(st->rnn);
  free(st->in48.buf);
  free(st->out_r.buf);
  free(st->scratch_in48);
  free(st->scratch_out_r);
  free(st->dl_dry.buf);
  free(st->dl_rnn.buf);
  free(st->dl_ext.buf);
  free(st);
}


/* ---------- auto music detector (2026-11-20) ----------
 * Music played into the mic (field case: a guest's song from a speaker)
 * looked like noise to the chain: RNNoise erased the gaps between notes, the
 * pause gate dropped the boosts and the expander cut the rest (dips of
 * 15-25 dB every few seconds). Speech pauses between words, noise is
 * stationary; music is continuous AND holds tonal peaks that change (notes).
 * Per block on the input (before the pre-gain, so relaxing the chain never
 * changes what the detector sees):
 *   dip    : the level falls GX_MU_DIP_DB under the max of the last 200 ms
 *   tonal  : >= 2 spectral peaks (190 Hz - 5.2 kHz) held >= 150 ms
 *   onsets : peaks that just reached 150 ms (a new note)
 * Over 3 s: enter when dips are rare, most blocks tonal and notes keep
 * starting; leave when that fails for 3 s (looser thresholds). */
static void mu_reset(gx_ns *st) {
  int i;
  for (i = 0; i < GX_MU_PEAKWIN; i++) st->mu_lv[i] = -200.f; /* no level yet: no dips */
  memset(st->mu_cnt, 0, sizeof(st->mu_cnt));
  memset(st->mu_fl, 0, sizeof(st->mu_fl));
  memset(st->mu_on, 0, sizeof(st->mu_on));
  st->mu_pos = st->mu_fill = st->mu_sdip = st->mu_ston = st->mu_sons = 0;
  st->mu_state = st->mu_run = 0;
}

static void mu_init(gx_ns *st) {
  int i, j, bits = 0;
  while ((1 << bits) < GX_MU_N) bits++;
  for (i = 0; i < GX_MU_N; i++) {
    int r = 0;
    for (j = 0; j < bits; j++) if (i & (1 << j)) r |= 1 << (bits - 1 - j);
    st->mu_rev[i] = (uint16_t)r;
    st->mu_hann[i] = (float)(0.5 - 0.5 * cos(2.0 * GX_PI * i / GX_MU_N));
  }
  mu_reset(st);
  for (i = 0; i < GX_MU_N / 2; i++) {
    st->mu_twr[i] = (float)cos(-2.0 * GX_PI * i / GX_MU_N);
    st->mu_twi[i] = (float)sin(-2.0 * GX_PI * i / GX_MU_N);
  }
}


/* in-place radix-2 complex FFT of mu_re/mu_im (GX_MU_N points) */
static void mu_fft(gx_ns *st) {
  int i, len, k;
  float *re = st->mu_re, *im = st->mu_im;
  for (i = 0; i < GX_MU_N; i++) {
    int r = st->mu_rev[i];
    if (r > i) { float t = re[i]; re[i] = re[r]; re[r] = t; t = im[i]; im[i] = im[r]; im[r] = t; }
  }
  for (len = 2; len <= GX_MU_N; len <<= 1) {
    int half = len >> 1, step = GX_MU_N / len;
    for (i = 0; i < GX_MU_N; i += len) {
      for (k = 0; k < half; k++) {
        float wr = st->mu_twr[k * step], wi = st->mu_twi[k * step];
        int a = i + k, b = a + half;
        float xr = re[b] * wr - im[b] * wi, xi = re[b] * wi + im[b] * wr;
        re[b] = re[a] - xr; im[b] = im[a] - xi;
        re[a] += xr; im[a] += xi;
      }
    }
  }
}

/* One input block (48 kHz, before the pre-gain); updates mu_state. */
static void mu_block(gx_ns *st, const float *x, float lvl_db) {
  int i, k, stable = 0, onsets = 0, dip, tonal, p;
  float mx = -200.f, fmax = -200.f;
  memmove(st->mu_buf, st->mu_buf + GX_NS_BLOCK, sizeof(float) * (GX_MU_N - GX_NS_BLOCK));
  memcpy(st->mu_buf + GX_MU_N - GX_NS_BLOCK, x, sizeof(float) * GX_NS_BLOCK);
  for (i = 0; i < GX_MU_N; i++) { st->mu_re[i] = st->mu_buf[i] * st->mu_hann[i]; st->mu_im[i] = 0.f; }
  mu_fft(st);
  for (k = 0; k <= GX_MU_K1 + 3; k++) {
    float pw = st->mu_re[k] * st->mu_re[k] + st->mu_im[k] * st->mu_im[k];
    st->mu_db[k] = 10.f * log10f(pw + 1e-3f);
    if (k >= GX_MU_K0 && st->mu_db[k] > fmax) fmax = st->mu_db[k];
  }
  /* held peaks: a bin that is a prominent local max carries the longest hold
   * of itself and its neighbours (a note may wander by a bin: vibrato) */
  for (k = GX_MU_K0; k <= GX_MU_K1; k++) {
    float d = st->mu_db[k], nb = 0.f;
    int peak = 0;
    if (k >= GX_MU_K0 && d > st->mu_db[k - 1] && d >= st->mu_db[k + 1] && d > fmax - 50.f && lvl_db > -65.f) {
      for (i = 2; i <= 3; i++) nb += st->mu_db[k - i] + st->mu_db[k + i];
      peak = d - nb * 0.25f >= GX_MU_PROM_DB;
    }
    if (peak) {
      /* the same bin grows the hold; a neighbour's hold is carried without
       * growing (vibrato wanders back and forth, a gliding voice keeps moving) */
      int own = st->mu_cnt[k] ? st->mu_cnt[k] + 1 : 1, c = own;
      if (k > GX_MU_K0 && st->mu_cnt[k - 1] > c) c = st->mu_cnt[k - 1];
      if (k < GX_MU_K1 && st->mu_cnt[k + 1] > c) c = st->mu_cnt[k + 1];
      if (c > 250) c = 250;
      st->mu_cnt2[k] = (uint8_t)c;
      if (c >= GX_MU_HOLD) stable++;
      if (own == GX_MU_HOLD && c == own) onsets++; /* a note reached the hold in its own bin (not a hop) */
    } else {
      st->mu_cnt2[k] = 0;
    }
  }
  memcpy(st->mu_cnt + GX_MU_K0, st->mu_cnt2 + GX_MU_K0, (size_t)(GX_MU_K1 - GX_MU_K0 + 1));
  /* dip: under the max of the last 200 ms */
  for (i = 0; i < GX_MU_PEAKWIN; i++) if (st->mu_lv[i] > mx) mx = st->mu_lv[i];
  st->mu_lv[st->mu_lpos] = lvl_db;
  st->mu_lpos = (st->mu_lpos + 1) % GX_MU_PEAKWIN;
  dip = lvl_db < mx - GX_MU_DIP_DB || lvl_db < -65.f;
  tonal = stable >= 2;
  /* 3 s window sums */
  p = st->mu_pos;
  if (st->mu_fill == GX_MU_WIN) {
    st->mu_sdip -= st->mu_fl[p] & 1;
    st->mu_ston -= (st->mu_fl[p] >> 1) & 1;
    st->mu_sons -= st->mu_on[p];
  } else {
    st->mu_fill++;
  }
  st->mu_fl[p] = (uint8_t)(dip | (tonal << 1));
  st->mu_on[p] = (uint8_t)(onsets > 255 ? 255 : onsets);
  st->mu_sdip += dip; st->mu_ston += tonal; st->mu_sons += st->mu_on[p];
  st->mu_pos = (p + 1) % GX_MU_WIN;
  if (st->mu_fill == GX_MU_WIN) {
    float fd = (float)st->mu_sdip / GX_MU_WIN, ft = (float)st->mu_ston / GX_MU_WIN;
    if (!st->mu_state) {
      int ok = fd <= GX_MU_ENTER_DIP && ft >= GX_MU_ENTER_TONAL && st->mu_sons >= GX_MU_ENTER_ONSETS;
      st->mu_run = ok ? st->mu_run + 1 : 0;
      if (st->mu_run >= GX_MU_ENTER_RUN) { st->mu_state = 1; st->mu_run = 0; }
    } else {
      int ok = fd <= GX_MU_STAY_DIP && ft >= GX_MU_STAY_TONAL && st->mu_sons >= GX_MU_STAY_ONSETS;
      st->mu_run = ok ? 0 : st->mu_run + 1;
      if (st->mu_run >= GX_MU_LEAVE_RUN) { st->mu_state = 0; st->mu_run = 0; }
    }
    atomic_store_explicit(&st->pub_mu_dbg[0], fd, memory_order_relaxed);
    atomic_store_explicit(&st->pub_mu_dbg[1], ft, memory_order_relaxed);
    atomic_store_explicit(&st->pub_mu_dbg[2], (float)st->mu_sons, memory_order_relaxed);
  }
  atomic_store_explicit(&st->pub_mu_dbg[3], (float)stable, memory_order_relaxed);
  atomic_store_explicit(&st->pub_mu_dbg[4], (float)st->mu_state, memory_order_relaxed);
}

gx_ns *gx_ns_create(const gx_ns_config *cfg) {
  gx_ns *st;
  int i, err = 0, maxf, dl_cap;
  st = (gx_ns *)calloc(1, sizeof(*st));
  if (!st) return NULL;
  if (cfg) st->cfg = *cfg; else gx_ns_default_config(&st->cfg);
  if (st->cfg.max_frame_samples < 64) st->cfg.max_frame_samples = 64;
  if (st->cfg.crossfade_ms < 1) st->cfg.crossfade_ms = 1;
  if (st->cfg.max_external_latency < GX_NS_RNNOISE_LATENCY) st->cfg.max_external_latency = GX_NS_RNNOISE_LATENCY;
  maxf = st->cfg.max_frame_samples;

  for (i = 0; i < NB_RATES; i++) {
    rate_ctx *r = &st->rates[i];
    r->rate = k_rates[i];
    r->block = k_rates[i] / 100;
    if (r->rate != GX_NS_ENGINE_RATE) {
      r->up = gx_resampler_init(1, (spx_uint32_t)r->rate, GX_NS_ENGINE_RATE, st->cfg.resampler_quality, &err);
      r->down = gx_resampler_init(1, GX_NS_ENGINE_RATE, (spx_uint32_t)r->rate, st->cfg.resampler_quality, &err);
      if (!r->up || !r->down) goto fail;
      gx_resampler_reset_mem(r->up);
      gx_resampler_reset_mem(r->down);
      r->up_lat = gx_resampler_get_input_latency(r->up);
      r->down_lat = gx_resampler_get_output_latency(r->down);
    }
  }
  /* 48 kHz side: one call can bring maxf * 6 samples (8 kHz input) + a block. */
  st->scratch48_cap = maxf * 6 + 2 * GX_NS_BLOCK + 64;
  st->scratch_r_cap = maxf + 2 * GX_NS_BLOCK + 64;
  if (fifo_alloc(&st->in48, st->scratch48_cap) || fifo_alloc(&st->out_r, 2 * st->scratch_r_cap)) goto fail;
  st->scratch_in48 = (float *)calloc((size_t)st->scratch48_cap, sizeof(float));
  st->scratch_out_r = (float *)calloc((size_t)st->scratch_r_cap, sizeof(float));
  if (!st->scratch_in48 || !st->scratch_out_r) goto fail;
  dl_cap = st->cfg.max_external_latency + 3 * GX_NS_BLOCK; /* + RNNoise priming history */
  if (dl_alloc(&st->dl_dry, dl_cap) || dl_alloc(&st->dl_rnn, dl_cap) || dl_alloc(&st->dl_ext, dl_cap)) goto fail;

  st->rnn = rnnoise_create(NULL);
  if (!st->rnn) goto fail;
  /* Warm-up: RNNoise allocates its FFT tables lazily on the first frame. */
  memset(st->blk, 0, sizeof(st->blk));
  rnnoise_process_frame(st->rnn, st->b_tmp, st->blk);
  rnnoise_reset(st->rnn);
  (void)gx_timer_now_ns(); /* Apple: fills the timebase outside the audio thread */

  mu_init(st);
  atomic_init(&st->req_auto_music, st->cfg.auto_music ? 1 : 0);
  atomic_init(&st->pub_music, 0);
  atomic_init(&st->req_mu_reset, 0);
  atomic_init(&st->req_makeup_db, 0.f);
  atomic_init(&st->req_sl_target, (float)GX_NS_SINGER_TARGET_DBFS);
  atomic_init(&st->req_sl_max, 0.f);
  atomic_init(&st->req_sl_rise, (float)GX_NS_SINGER_RISE_DB_S / 100.f);
  st->sl_level_db = -120.f;
  atomic_init(&st->pub_pre_rms, -120.f); atomic_init(&st->pub_pre_pk, -120.f);
  atomic_init(&st->pub_post_rms, -120.f); atomic_init(&st->pub_post_pk, -120.f);
  atomic_init(&st->pub_mk_db, 0.f); atomic_init(&st->pub_sl_gain, 0.f); atomic_init(&st->pub_sl_level, -120.f);
  st->mk_lin = 1.f;
  for (i = 0; i < 7; i++) atomic_init(&st->pub_mu_dbg[i], 0.f);

  gx_timer_init(&st->timer, (uint32_t)st->cfg.watchdog_us);
  atomic_init(&st->req_engine, (int)st->cfg.initial_engine);
  atomic_init(&st->req_bypass, 0);
  atomic_init(&st->req_agc, st->cfg.agc_enabled ? 1 : 0);
  atomic_init(&st->req_agc_order, (int)st->cfg.agc_order);
  atomic_init(&st->req_reset, 0);
  atomic_init(&st->req_stats_reset, 0);
  atomic_init(&st->ext_ptr, NULL);
  atomic_init(&st->ext_gen, 0);
  atomic_init(&st->blocks, 0);
  atomic_init(&st->underflows, 0);
  atomic_init(&st->ext_errors, 0);
  atomic_init(&st->switches, 0);
  atomic_init(&st->pub_rate, 0);
  atomic_init(&st->pub_latency, 0);
  atomic_init(&st->pub_vad, 0.f);
  atomic_init(&st->pub_gain_db, 0.f);
  atomic_init(&st->pub_pregain_db, 0.f);
  atomic_init(&st->pub_pg_applied_db, 0.f);
  atomic_init(&st->pub_agc_applied_db, 0.f);
  atomic_init(&st->pub_pause_att_db, 0.f);
  atomic_init(&st->pub_talk, 0);
  atomic_init(&st->req_pregain, st->cfg.pregain_enabled ? 1 : 0);
  atomic_init(&st->pub_ext_suppress, 0);
  st->pg_prev_lin = 1.f;

  st->xf_len = st->cfg.crossfade_ms * GX_NS_ENGINE_RATE / 1000;
  st->L = GX_NS_RNNOISE_LATENCY;
  st->cur = st->next = (st->cfg.initial_engine == GX_NS_ENGINE_OFF) ? SRC_DRY : SRC_RNN;
  st->xf_pos = 0;
  st->fade_in_pos = st->xf_len; /* first stream start does its own fade-in only on reset */
  st->rc = NULL;
  st->need_reprime = 1;
  st->prev_gain_lin = 1.f;
  st->exp_prev_lin = 1.f;
  st->exp_lvl_db = -100.f;
  st->nf_db = -60.f;
  st->lim_ceil = 32768.f * db_to_lin(st->cfg.limiter_dbfs);
  st->lim_rel = expf(-1.f / (0.05f * GX_NS_ENGINE_RATE));
  atomic_init(&st->pub_active, st->cur);
  atomic_init(&st->pub_xfade, 0);
  atomic_init(&st->pub_reason, 0);
  if (st->cfg.ext_p95_window < 20) st->cfg.ext_p95_window = 20;
  if (st->cfg.ext_p95_window > GX_NS_EXT_P95_WINDOW_MAX) st->cfg.ext_p95_window = GX_NS_EXT_P95_WINDOW_MAX;
  atomic_init(&st->req_atten_db, st->cfg.ext_atten_lim_db > 0.f ? st->cfg.ext_atten_lim_db : 0.f);
  atomic_init(&st->req_p95_budget, st->cfg.ext_p95_budget_us > 0 ? st->cfg.ext_p95_budget_us : 0);
  atomic_init(&st->pub_ext_p95, 0);
  atomic_init(&st->pub_ext_slow, 0);
  return st;
fail:
  gx_ns_destroy(st);
  return NULL;
}

/* ---------- control ---------- */
void gx_ns_set_engine(gx_ns *st, gx_ns_engine e) { atomic_store(&st->req_engine, (int)e); }
void gx_ns_set_bypass(gx_ns *st, int b) { atomic_store(&st->req_bypass, b ? 1 : 0); }
void gx_ns_set_agc(gx_ns *st, int on) { atomic_store(&st->req_agc, on ? 1 : 0); }
void gx_ns_set_agc_order(gx_ns *st, gx_ns_agc_order o) { atomic_store(&st->req_agc_order, (int)o); }
void gx_ns_request_reset(gx_ns *st) { atomic_fetch_add(&st->req_reset, 1); }
void gx_ns_set_atten_limit(gx_ns *st, float db) { atomic_store(&st->req_atten_db, db > 0.f ? db : 0.f); }
void gx_ns_set_ext_p95_budget(gx_ns *st, int us) { atomic_store(&st->req_p95_budget, us > 0 ? us : 0); }
void gx_ns_reset_stats(gx_ns *st) { atomic_fetch_add(&st->req_stats_reset, 1); }
void gx_ns_set_pregain(gx_ns *st, int on) { atomic_store(&st->req_pregain, on ? 1 : 0); }
void gx_ns_set_auto_music(gx_ns *st, int on) { atomic_store(&st->req_auto_music, on ? 1 : 0); }
void gx_ns_reset_music(gx_ns *st) { atomic_fetch_add(&st->req_mu_reset, 1); }
void gx_ns_set_bypass_makeup(gx_ns *st, float db) {
  atomic_store(&st->req_makeup_db, db < 0.f ? 0.f : db > (float)GX_NS_MAKEUP_MAX_DB ? (float)GX_NS_MAKEUP_MAX_DB : db);
}
void gx_ns_set_singer_level(gx_ns *st, float target_dbfs, float max_db, float rise_db_per_s) {
  if (!(target_dbfs <= 0.f) || target_dbfs < -60.f) target_dbfs = (float)GX_NS_SINGER_TARGET_DBFS;
  if (!(max_db > 0.f)) max_db = 0.f;
  if (max_db > (float)GX_NS_MAKEUP_MAX_DB) max_db = (float)GX_NS_MAKEUP_MAX_DB;
  if (!(rise_db_per_s > 0.f)) rise_db_per_s = (float)GX_NS_SINGER_RISE_DB_S;
  if (rise_db_per_s > 30.f) rise_db_per_s = 30.f;
  atomic_store(&st->req_sl_target, target_dbfs);
  atomic_store(&st->req_sl_rise, rise_db_per_s / 100.f); /* per 10 ms block */
  atomic_store(&st->req_sl_max, max_db);
}
void gx_ns_get_music_debug(gx_ns *st, float out[7]) {
  int i;
  for (i = 0; i < 7; i++) out[i] = atomic_load_explicit(&st->pub_mu_dbg[i], memory_order_relaxed);
}
uint32_t gx_ns_blocks_processed(gx_ns *st) { return atomic_load(&st->blocks); }

int gx_ns_set_external_engine(gx_ns *st, const gx_ns_external_engine *eng) {
  gx_ns_external_engine *slot = NULL;
  if (eng) {
    if (!eng->process || eng->latency_samples < 0 || eng->latency_samples > st->cfg.max_external_latency) return -1;
    slot = &st->ext_slots[st->ext_slot_next];
    st->ext_slot_next ^= 1;
    *slot = *eng;
  }
  atomic_store(&st->ext_ptr, slot);
  atomic_fetch_add(&st->ext_gen, 1);
  return 0;
}

static rate_ctx *find_rate(gx_ns *st, int rate) {
  int i;
  for (i = 0; i < NB_RATES; i++)
    if (st->rates[i].rate == rate) return &st->rates[i];
  return NULL;
}

static int latency_for(gx_ns *st, const rate_ctx *r, int prefill) {
  if (r->rate == GX_NS_ENGINE_RATE) return prefill + st->L;
  return prefill + r->up_lat + r->down_lat + (int)((long)st->L * r->rate / GX_NS_ENGINE_RATE);
}

int gx_ns_latency_samples(gx_ns *st, int sample_rate) {
  rate_ctx *r = find_rate(st, sample_rate);
  if (!r) return -1;
  if (st->rc == r && !st->need_reprime) return latency_for(st, r, st->prefill);
  return latency_for(st, r, r->rate == GX_NS_ENGINE_RATE ? 0 : r->block + RESAMPLE_SLACK);
}

/* ---------- stream reset (no allocation) ---------- */
static void stream_reset(gx_ns *st, rate_ctx *r, int n, const gx_ns_external_engine *ext) {
  st->rc = r;
  atomic_fetch_add_explicit(&st->req_mu_reset, 1, memory_order_relaxed); /* auto music starts over */
  fifo_clear(&st->in48);
  fifo_clear(&st->out_r);
  if (r->up) {
    gx_resampler_reset_mem(r->up);
    gx_resampler_reset_mem(r->down);
    st->prefill = r->block + RESAMPLE_SLACK;
  } else {
    st->prefill = (n % GX_NS_BLOCK == 0) ? 0 : GX_NS_BLOCK;
  }
  fifo_push(&st->out_r, NULL, st->prefill);
  dl_clear(&st->dl_dry);
  dl_clear(&st->dl_rnn);
  dl_clear(&st->dl_ext);
  rnnoise_reset(st->rnn);
  if (ext && ext->reset) ext->reset(ext->user);
  if (st->cur != st->next) { st->cur = st->next; st->xf_pos = 0; }
  st->fade_in_pos = 0; /* buffered audio was dropped: 20 ms fade-in from silence */
  st->lim_env = 0.f;
  st->need_reprime = 0;
  atomic_store_explicit(&st->pub_rate, r->rate, memory_order_relaxed);
  atomic_store_explicit(&st->pub_latency, latency_for(st, r, st->prefill), memory_order_relaxed);
}

/* ---------- AGC ---------- */
#define GX_NS_TALK_OVER_DB 15.f /* post-NS level over its 1 s minimum that counts as talk */
#define GX_NS_TALK_MIN_DB (-80.f) /* ... and over this absolute level (gain taken out; as low as the pre-gain
                                   * floor: a -66 dBFS phone mic must still count as talk, review 2026-10-21) */
#define GX_NS_TALK_KEEP_DB 8.f  /* ... and the NS kept most of it (noise loses more) */
#ifndef GX_NS_TALK_RECENT
#define GX_NS_TALK_RECENT 60 /* within 600 ms of talk, a talk test passes with the lower VAD */
#endif
#ifndef GX_NS_TALK_RISE_DB
#define GX_NS_TALK_RISE_DB 20.f /* a rise this far over the input floor: a word start, the lower VAD will do
                                 * (RNNoise's VAD lags at word starts; device 2026-10-21: 6-12 dB onset dips) */
#endif
#ifndef GX_NS_TALK_VAD_HOLD
#define GX_NS_TALK_VAD_HOLD 0.5f /* ... (hysteresis: talk going on needs less) */
#endif
#ifndef GX_NS_TALK_VAD
#define GX_NS_TALK_VAD 0.9f     /* ... and RNNoise is sure it is voice (2026-10-21 fan room:
                                 * sounds RNNoise is unsure of opened the gate 43% of the time) */
#endif
#ifndef GX_NS_SUS_OVER_DB
#define GX_NS_SUS_OVER_DB 10.f /* sustained talk: this far over the last pause ... */
#endif
#ifndef GX_NS_SUS_DROP_DB
#define GX_NS_SUS_DROP_DB 15.f /* ... and within this of the onset level ... */
#endif
#ifndef GX_NS_SUS_JITTER_DB
#define GX_NS_SUS_JITTER_DB 0.1f /* ... and its level moves (mean block-to-block change; a held
                                  * vowel: 0.3-1 dB, a 100 Hz buzz: ~0.02 dB, test_sustain) ... */
#endif
#ifndef GX_NS_SUS_MAX
#define GX_NS_SUS_MAX 1500 /* ... for at most 15 s without a new onset (a steady noise that starts
                            * while someone talks cannot hold the gate open for longer) */
#endif
#define GX_NS_PAUSE_TARGET_DB (-56.f) /* pause expander: what the NS leaves of loud noise ... */
#define GX_NS_PAUSE_MAX_ATT_DB 15.f   /* ... is pulled down to here, by at most this */
#ifndef GX_NS_EXP_RISE
#define GX_NS_EXP_RISE 0.03f /* ... its level estimate rises slowly (~0.3 s), falls fast */
#endif
#ifndef GX_NS_EXP_WAIT
#define GX_NS_EXP_WAIT 40 /* ... after this many blocks without talk (400 ms), over 100 ms */
#endif
#define GX_NS_PAUSE_HANG 10     /* 100 ms of no talk before the gate closes ... */
#define GX_NS_PAUSE_RAMP 0.1f   /* ... then 100 ms to unity (a word's next syllable reopens it at once) */

/* A boost scaled by the pause gate; an attenuation always applies. */
static float gated_db(const gx_ns *st, float db) { return db > 0.f ? db * st->gate : db; }

/* Auto music: a boost held open (not gated) but capped at `cap`, blended in by
 * the relax amount. mu_m == 0 is exactly gated_db. */
static float music_db(const gx_ns *st, float db, float cap) {
  float g = gated_db(st, db), h;
  if (st->mu_m <= 0.f) return g;
  h = db > 0.f ? (db < cap ? db : cap) : db;
  return g + st->mu_m * (h - g);
}

/* Auto music: the boost room left before the music passes GX_NS_MUSIC_MAX_DBFS. */
static float music_cap(const gx_ns *st, float already_db) {
  float c = (float)GX_NS_MUSIC_MAX_DBFS - (st->mu_lvl_db + already_db);
  return c > 0.f ? c : 0.f;
}

static float energy_vad(gx_ns *st, float rms_db) {
  if (!st->nf_have) {
    if (rms_db < -90.f) return 0.f; /* digital silence (a mic starting up) is no floor */
    st->nf_db = rms_db; st->nf_have = 1;
  }
  if (rms_db < st->nf_db) st->nf_db = 0.5f * st->nf_db + 0.5f * rms_db;
  else st->nf_db += 0.02f; /* 2 dB/s upward drift */
  if (st->nf_db < -90.f) st->nf_db = -90.f;
  return (rms_db > st->nf_db + 10.f && rms_db > -60.f) ? 1.f : 0.f;
}

/* Auto music (0.11.4): may the gains learn on this block? Only on the music
 * itself: the stay test passing (not counting down the leave hold) and the
 * block near the music level (not a pause or the room after the song). */
static int mu_learn_ok(const gx_ns *st, float rms_db) {
  return st->mu_state && st->mu_run < 50 && st->mu_have_lvl && rms_db > st->mu_lvl_db - 10.f;
}

/* Measures x (pre-gain) and applies the smoothed gain in place. */
static void agc_block(gx_ns *st, float *x, float vad, int gated) {
  int i;
  float rms_db = block_rms_db(x, GX_NS_BLOCK), g_lin, step;
  if (st->mu_m > 0.f) {
    /* auto music (0.11.4): learns slowly on the music, boost-only (<= 1 dB/s
     * up, never down); the applied boost stays capped (music_cap) */
    if (rms_db > -65.f && mu_learn_ok(st, rms_db)) {
      float want;
      if (!st->have_level) { st->level_db = rms_db; st->have_level = 1; }
      else st->level_db += 0.01f * (rms_db - st->level_db);
      want = st->cfg.agc_target_dbfs - st->level_db;
      if (want > st->cfg.agc_max_gain_db) want = st->cfg.agc_max_gain_db;
      if (want > st->gain_db) st->gain_db = want - st->gain_db < 0.01f ? want : st->gain_db + 0.01f;
    }
  } else if (vad >= 0.5f && rms_db > -65.f) {
    if (!st->have_level) { st->level_db = rms_db; st->have_level = 1; }
    else st->level_db += 0.05f * (rms_db - st->level_db);
    {
      float want = st->cfg.agc_target_dbfs - st->level_db;
      if (want > st->cfg.agc_max_gain_db) want = st->cfg.agc_max_gain_db;
      if (want < st->cfg.agc_min_gain_db) want = st->cfg.agc_min_gain_db;
      if (want > st->gain_db) { step = 0.1f; st->gain_db = (want - st->gain_db < step) ? want : st->gain_db + step; }  /* 10 dB/s up */
      else { step = 0.2f; st->gain_db = (st->gain_db - want < step) ? want : st->gain_db - step; } /* 20 dB/s down */
    }
  }
  g_lin = db_to_lin(gated ? music_db(st, st->gain_db, music_cap(st, st->pg_applied_db)) : st->gain_db);
  for (i = 0; i < GX_NS_BLOCK; i++) {
    float a = (float)(i + 1) / GX_NS_BLOCK;
    x[i] *= st->prev_gain_lin + (g_lin - st->prev_gain_lin) * a;
  }
  st->prev_gain_lin = g_lin;
}

/* Pre-gain: boost-only speech-level normaliser ahead of every engine. Level
 * tracking on speech blocks only (previous block's RNNoise VAD + an energy check
 * against the noise floor), fast attack (louder speech pulls the gain down at
 * once) / slow release (gain rises at <= 15 dB/s); held in pauses, so noise is
 * never pumped up. The first speech block sets the gain directly (a quiet
 * phone mic must reach DFN3 at a usable level from the first words). Soft
 * limiter (tanh knee above -6 dBFS) after the gain. `on` = 0 ramps to unity. */
static void pregain_block(gx_ns *st, float *x, float rms_db, int on) {
  int i;
  float g_lin;
  if (!on) {
    st->pg_gain_db = 0.f;
  } else {
    /* learns on talk (post-NS detector, last block) that RNNoise also calls voice */
    int speech = st->talk_now && st->vad >= 0.5f && rms_db > -80.f && st->mu_m <= 0.f;
    if (st->mu_m > 0.f) {
      if (st->pg_have && rms_db > -80.f && mu_learn_ok(st, rms_db)) {
        /* auto music (0.11.4): slow boost-only learning on the music (<= 1 dB/s
         * up, never down; the applied boost stays capped by music_cap) */
        float want;
        st->pg_level_db += 0.01f * (rms_db - st->pg_level_db);
        want = st->cfg.pregain_target_dbfs - st->pg_level_db;
        if (want > st->cfg.pregain_max_db) want = st->cfg.pregain_max_db;
        if (want > st->pg_gain_db) st->pg_gain_db = want - st->pg_gain_db < 0.01f ? want : st->pg_gain_db + 0.01f;
      }
    } else if (speech) {
      float want;
      int first = !st->pg_have;
      if (first) { st->pg_level_db = rms_db; st->pg_have = 1; }
      else if (rms_db > st->pg_level_db) st->pg_level_db += 0.3f * (rms_db - st->pg_level_db);  /* attack */
      else st->pg_level_db += 0.02f * (rms_db - st->pg_level_db);                              /* release */
      want = st->cfg.pregain_target_dbfs - st->pg_level_db;
      if (want > st->cfg.pregain_max_db) want = st->cfg.pregain_max_db;
      if (want < 0.f) want = 0.f;
      if (first) st->pg_gain_db = want; /* first speech: settle at once (ramped over the block) */
      else if (want < st->pg_gain_db) st->pg_gain_db = (st->pg_gain_db - want < 1.f) ? want : st->pg_gain_db - 1.f; /* <= 100 dB/s down */
      else st->pg_gain_db = (want - st->pg_gain_db < 0.15f) ? want : st->pg_gain_db + 0.15f;                       /* <= 15 dB/s up */
    }
  }
  st->pg_applied_db = music_db(st, st->pg_gain_db, music_cap(st, 0.f));
  g_lin = db_to_lin(st->pg_applied_db);
  if (g_lin == 1.f && st->pg_prev_lin == 1.f) return;
  {
    const float T = 16384.f, C = 32000.f; /* knee -6 dBFS, ceiling ~-0.2 dBFS */
    for (i = 0; i < GX_NS_BLOCK; i++) {
      float a = (float)(i + 1) / GX_NS_BLOCK, y = x[i] * (st->pg_prev_lin + (g_lin - st->pg_prev_lin) * a), m = fabsf(y);
      if (m > T) y = (y > 0.f ? 1.f : -1.f) * (T + (C - T) * tanhf((m - T) / (C - T)));
      x[i] = y;
    }
  }
  st->pg_prev_lin = g_lin;
}

/* Studio guard: speech-gated power EMAs of the engine's input and output; a
 * collapse (output >= GX_NS_EXT_SUPPRESS_DB under input) over
 * GX_NS_EXT_SUPPRESS_BLOCKS consecutive speech blocks demotes the engine. */
static void ext_suppress_check(gx_ns *st, const float *in, const float *out, const float *rnn, float vad) {
  double pi = 0, po = 0, pr = 0;
  int i;
  float ratio_db, vs_rnn_db;
  if (vad < 0.5f || st->ext_suppress) return;
  for (i = 0; i < GX_NS_BLOCK; i++) {
    pi += (double)in[i] * in[i]; po += (double)out[i] * out[i];
    pr += (double)rnn[i] * rnn[i] * (1.0 / (32768.0 * 32768.0)); /* RNNoise runs on the int16 scale */
  }
  pi /= GX_NS_BLOCK; po /= GX_NS_BLOCK; pr /= GX_NS_BLOCK;
  if (pi < 1e-9) return; /* below -90 dBFS: nothing to judge */
  st->sup_in += 0.05f * ((float)pi - st->sup_in);
  st->sup_out += 0.05f * ((float)po - st->sup_out);
  st->sup_rnn += 0.05f * ((float)pr - st->sup_rnn);
  ratio_db = 10.f * log10f((st->sup_out + 1e-12f) / (st->sup_in + 1e-12f));
  /* 2026-10-21 iPhone quiet mic: DFN3 took ~19 dB off the speech, just short of
   * the 20 dB vs-input test, for up to 57 s, while RNNoise (its shadow, same
   * blocks) kept it. Far below RNNoise on speech = DFN3 erases it. */
  vs_rnn_db = 10.f * log10f((st->sup_out + 1e-12f) / (st->sup_rnn + 1e-12f));
  if (ratio_db < -(float)GX_NS_EXT_SUPPRESS_DB || vs_rnn_db < -(float)GX_NS_EXT_VS_RNN_DB) st->sup_run++;
  else st->sup_run = 0;
  if (st->sup_run >= GX_NS_EXT_SUPPRESS_BLOCKS) {
    st->ext_suppress = 1;
    atomic_store_explicit(&st->pub_ext_suppress, 1, memory_order_relaxed);
  }
}

static void limiter_block(gx_ns *st, float *x) {
  int i;
  for (i = 0; i < GX_NS_BLOCK; i++) {
    float a = fabsf(x[i]);
    float decayed = st->lim_env * st->lim_rel;
    st->lim_env = a > decayed ? a : decayed; /* env >= |x|, so |x| * ceil / env <= ceil */
    if (st->lim_env > st->lim_ceil) x[i] *= st->lim_ceil / st->lim_env;
    if (x[i] > 32767.f) x[i] = 32767.f;
    else if (x[i] < -32768.f) x[i] = -32768.f;
  }
}

/* k-th smallest of a[0..n) (quickselect, in place, no allocation). */
static uint16_t select_kth(uint16_t *a, int n, int k) {
  int lo = 0, hi = n - 1;
  while (lo < hi) {
    uint16_t piv = a[(lo + hi) / 2], t;
    int i = lo, j = hi;
    while (i <= j) {
      while (a[i] < piv) i++;
      while (a[j] > piv) j--;
      if (i <= j) { t = a[i]; a[i] = a[j]; a[j] = t; i++; j--; }
    }
    if (k <= j) hi = j; else if (k >= i) lo = i; else return a[k];
  }
  return a[k];
}

/* Studio frame time -> rolling p95 over the window; every 25 blocks once full. */
static void ext_time_add(gx_ns *st, uint64_t ns) {
  int win = st->cfg.ext_p95_window;
  uint32_t us = (uint32_t)(ns / 1000u), budget;
  st->ext_us[st->ext_us_w] = (uint16_t)(us > 65535u ? 65535u : us);
  st->ext_us_w = (st->ext_us_w + 1) % win;
  if (st->ext_us_n < win) st->ext_us_n++;
  if (++st->ext_us_since < 25 || st->ext_us_n < win) return;
  st->ext_us_since = 0;
  memcpy(st->ext_sel, st->ext_us, sizeof(uint16_t) * (size_t)win);
  us = select_kth(st->ext_sel, win, (int)((win * 95 + 99) / 100) - 1);
  atomic_store_explicit(&st->pub_ext_p95, us, memory_order_relaxed);
  budget = (uint32_t)atomic_load_explicit(&st->req_p95_budget, memory_order_relaxed);
  if (budget && us > budget && !st->ext_slow) {
    st->ext_slow = 1;
    atomic_store_explicit(&st->pub_ext_slow, 1, memory_order_relaxed);
  }
}

/* ---------- one 10 ms block at 48 kHz, in place ---------- */
static void process_block(gx_ns *st, float *blk) {
  const float *srcs[3];
  gx_ns_external_engine *ext;
  uint32_t g;
  int req, bypass, agc_on, agc_order, desired, i, want_L, run_rnn, run_ext, pg_on;
  float vad = 0.f, in_rms_db;

  /* control snapshot */
  req = atomic_load_explicit(&st->req_engine, memory_order_relaxed);
  bypass = atomic_load_explicit(&st->req_bypass, memory_order_relaxed);
  agc_on = atomic_load_explicit(&st->req_agc, memory_order_relaxed);
  agc_order = atomic_load_explicit(&st->req_agc_order, memory_order_relaxed);
  ext = atomic_load_explicit(&st->ext_ptr, memory_order_acquire);
  g = atomic_load_explicit(&st->ext_gen, memory_order_relaxed);
  if (g != st->ext_gen_seen) {
    st->ext_gen_seen = g; st->ext_failed = 0; st->ext_preroll = -1;
    st->ext_slow = 0; st->ext_us_n = st->ext_us_w = st->ext_us_since = 0; /* fresh engine, fresh window */
    atomic_store_explicit(&st->pub_ext_slow, 0, memory_order_relaxed);
    atomic_store_explicit(&st->pub_ext_p95, 0, memory_order_relaxed);
    st->ext_suppress = 0; st->sup_run = 0; st->sup_in = st->sup_out = st->sup_rnn = 0.f;
    atomic_store_explicit(&st->pub_ext_suppress, 0, memory_order_relaxed);
  }
  g = atomic_load_explicit(&st->req_reset, memory_order_relaxed);
  if (g != st->reset_seen) { st->reset_seen = g; st->reset_pending = 1; }
  /* Engine vanished under us (detached without switching away first): hard cut to RNNoise. */
  if (!ext && (st->cur == SRC_EXT || st->next == SRC_EXT)) {
    if (st->cur == SRC_EXT) st->cur = SRC_RNN;
    if (st->next == SRC_EXT) st->next = st->cur;
    st->xf_pos = 0;
  }

  /* delay compensation target */
  want_L = GX_NS_RNNOISE_LATENCY;
  if (ext && ext->latency_samples > want_L) want_L = ext->latency_samples;

  /* desired source */
  st->reason = GX_NS_REASON_OK;
  if (st->reset_pending) desired = SRC_DRY; /* fade out the old engine state first */
  else if (bypass) { desired = SRC_DRY; st->reason = GX_NS_REASON_BYPASS; }
  else if (req == GX_NS_ENGINE_OFF) desired = SRC_DRY;
  else if (req == GX_NS_ENGINE_DFN3) {
    if (!ext) { desired = SRC_RNN; st->reason = GX_NS_REASON_NO_EXTERNAL; }
    else if (st->ext_failed) { desired = SRC_RNN; st->reason = GX_NS_REASON_EXT_ERROR; }
    else if (st->ext_slow) { desired = SRC_RNN; st->reason = GX_NS_REASON_EXT_SLOW; }
    else if (st->ext_suppress) { desired = SRC_RNN; st->reason = GX_NS_REASON_EXT_SUPPRESS; }
    else if (st->L != want_L) { desired = SRC_RNN; st->reason = GX_NS_REASON_DELAY_PENDING; }
    else {
      if (st->ext_preroll < 0) /* fill its delay line + let it settle before it is heard */
        st->ext_preroll = 2 + (st->L - ext->latency_samples + GX_NS_BLOCK - 1) / GX_NS_BLOCK;
      desired = st->ext_preroll > 0 ? st->next : SRC_EXT; /* keep what plays during the pre-roll */
    }
  } else desired = SRC_RNN;

  if (st->cur == st->next) {
    if (desired != st->cur) { st->next = desired; st->xf_pos = 0; }
  } else if (desired == st->cur) { /* reverse a running fade */
    int t = st->cur; st->cur = st->next; st->next = t;
    st->xf_pos = st->xf_len - st->xf_pos;
  }

  /* Music bypass takes the WHOLE chain out (NS and our AGC; owner 2026-10-21):
   * the gain ramps back to unity like "AGC off" and returns after the bypass.
   * The peak limiter (-1 dBFS) stays: it only touches near-full-scale peaks.
   * Engine "off" (the SDK's off and kill switch) does the same, like pre-gain:
   * WebRTC's own AGC is back on there and two AGCs must never stack. */
  if (bypass || req == GX_NS_ENGINE_OFF) agc_on = 0;

  /* pre-gain (all engines), then the probe-only AGC before NS */
  in_rms_db = block_rms_db(blk, GX_NS_BLOCK);
  for (i = 0; i < GX_NS_BLOCK; i++) {
    float a = fabsf(blk[i]);
    st->lm_pre_acc += (double)blk[i] * blk[i];
    if (a > st->lm_pre_pk) st->lm_pre_pk = a;
  }
  /* auto music: a new capture stream (gx_ns_reset_music / route reset / rate
   * change) starts from scratch, not relaxed */
  g = atomic_load_explicit(&st->req_mu_reset, memory_order_relaxed);
  if (g != st->mu_reset_seen || st->reset_pending) {
    st->mu_reset_seen = g;
    if (st->reset_pending) { st->sl_have = 0; st->sl_level_db = -120.f; st->sl_gain_db = 0.f; st->sl_loud = 0; st->sl_quiet = 0; st->sl_act = 0; st->sl_duck_db = 0.f; } /* a new route: its own level */
    mu_reset(st);
    st->mu_m = 0.f;
    st->mu_have_lvl = 0;
  }
  /* auto music: judged on the input (before the pre-gain); rests while the
   * music bypass or engine off already take the chain out */
  if (atomic_load_explicit(&st->req_auto_music, memory_order_relaxed) && !bypass && req != GX_NS_ENGINE_OFF) {
    mu_block(st, blk, in_rms_db);
  } else if (st->mu_fill || st->mu_state) {
    mu_reset(st);
  }
  atomic_store_explicit(&st->pub_music, st->mu_state, memory_order_relaxed);
  if (st->mu_state) {
    if (in_rms_db > -60.f) {
      if (!st->mu_have_lvl) {
        /* seed from the loudest block of the last 200 ms, never a quiet instant
         * (a low seed would let the held boosts lift the music for ~1 s) */
        int q;
        float mx = in_rms_db;
        for (q = 0; q < GX_MU_PEAKWIN; q++) if (st->mu_lv[q] > mx) mx = st->mu_lv[q];
        st->mu_lvl_db = mx;
        st->mu_have_lvl = 1;
      }
      else if (st->mu_run < 50 && in_rms_db > st->mu_lvl_db - 15.f)
        st->mu_lvl_db += 0.01f * (in_rms_db - st->mu_lvl_db); /* ~1 s; 0.11.4: not from pauses / the room after the song */
    }
    st->mu_m = st->mu_m + 1.f / GX_MU_RAMP < 1.f ? st->mu_m + 1.f / GX_MU_RAMP : 1.f;
  } else {
    st->mu_m = st->mu_m - 1.f / GX_MU_RAMP > 0.f ? st->mu_m - 1.f / GX_MU_RAMP : 0.f;
    if (st->mu_m <= 0.f) st->mu_have_lvl = 0;
  }
  atomic_store_explicit(&st->pub_mu_dbg[5], st->mu_m, memory_order_relaxed);
  atomic_store_explicit(&st->pub_mu_dbg[6], st->mu_lvl_db, memory_order_relaxed);
  pg_on = atomic_load_explicit(&st->req_pregain, memory_order_relaxed) && !bypass && req != GX_NS_ENGINE_OFF;
  pregain_block(st, blk, in_rms_db, pg_on);

  if (agc_on && agc_order == GX_NS_AGC_BEFORE_NS) agc_block(st, blk, st->talk_now ? st->vad : 0.f, 0); /* probe-only order: not gated */

  dl_write(&st->dl_dry, blk, GX_NS_BLOCK);

  /* RNNoise: whenever audible, fading, wanted, or as the shadow of DFN3. */
  run_rnn = st->cur == SRC_RNN || st->next == SRC_RNN || desired == SRC_RNN || st->cur == SRC_EXT || st->next == SRC_EXT;
  if (run_rnn) {
    if (!st->rnn_running) {
      /* (Re)start from a clean state, primed with the two previous input
       * blocks so the overlap-add memory is filled: without it the first two
       * output blocks have a seam that clicks in the crossfade. */
      rnnoise_reset(st->rnn);
      dl_read(&st->dl_dry, st->b_tmp, GX_NS_BLOCK, 2 * GX_NS_BLOCK);
      rnnoise_process_frame(st->rnn, st->b_rnn, st->b_tmp);
      dl_read(&st->dl_dry, st->b_tmp, GX_NS_BLOCK, GX_NS_BLOCK);
      rnnoise_process_frame(st->rnn, st->b_rnn, st->b_tmp);
      st->rnn_running = 1;
    }
    vad = rnnoise_process_frame(st->rnn, st->b_rnn, blk);
    dl_write(&st->dl_rnn, st->b_rnn, GX_NS_BLOCK);
  } else {
    st->rnn_running = 0;
    vad = energy_vad(st, in_rms_db);
    dl_write(&st->dl_rnn, blk, GX_NS_BLOCK); /* keeps the line time-aligned; never audible */
  }
  if (run_rnn) (void)energy_vad(st, in_rms_db); /* keep the noise floor tracking */

  /* External engine ([-1, 1] scale). */
  run_ext = ext && !st->ext_failed && (st->cur == SRC_EXT || st->next == SRC_EXT || (st->ext_preroll > 0 && !st->ext_slow && !st->ext_suppress));
  if (run_ext) {
    const float k = 1.f / 32768.f;
    uint64_t te;
    int rc;
    for (i = 0; i < GX_NS_BLOCK; i++) st->b_tmp[i] = blk[i] * k;
    te = gx_timer_now_ns();
    rc = ext->process(ext->user, st->b_ext, st->b_tmp, GX_NS_BLOCK);
    ext_time_add(st, gx_timer_now_ns() - te);
    if (rc != 0) {
      st->ext_failed = 1;
      atomic_fetch_add_explicit(&st->ext_errors, 1, memory_order_relaxed);
      if (st->cur == SRC_EXT) st->cur = SRC_RNN;
      if (st->next == SRC_EXT) st->next = st->cur;
      st->xf_pos = 0;
      dl_write(&st->dl_ext, blk, GX_NS_BLOCK);
    } else {
      ext_suppress_check(st, st->b_tmp, st->b_ext, st->b_rnn, vad);
      for (i = 0; i < GX_NS_BLOCK; i++) st->b_ext[i] *= 32768.f;
      dl_write(&st->dl_ext, st->b_ext, GX_NS_BLOCK);
    }
    if (st->ext_preroll > 0) st->ext_preroll--;
  } else {
    dl_write(&st->dl_ext, blk, GX_NS_BLOCK);
    st->ext_preroll = -1; /* not running: its delay line is stale, pre-roll again before use */
  }

  /* aligned sources */
  dl_read(&st->dl_dry, st->s_dry, GX_NS_BLOCK, st->L);
  dl_read(&st->dl_rnn, st->s_rnn, GX_NS_BLOCK, st->L - GX_NS_RNNOISE_LATENCY);
  dl_read(&st->dl_ext, st->s_ext, GX_NS_BLOCK, ext ? st->L - ext->latency_samples : 0);
  /* Studio attenuation limit: mix back the delay-aligned dry signal (equals
   * DeepFilterNet's spectral atten_lim mix: STFT/ISTFT are linear). */
  {
    float lim = atomic_load_explicit(&st->req_atten_db, memory_order_relaxed);
    if (ext && lim > 0.f) {
      const float gd = db_to_lin(-lim), ge = 1.f - gd;
      for (i = 0; i < GX_NS_BLOCK; i++) st->s_ext[i] = ge * st->s_ext[i] + gd * st->s_dry[i];
    }
  }
  srcs[SRC_DRY] = st->s_dry;
  srcs[SRC_RNN] = st->s_rnn;
  srcs[SRC_EXT] = st->s_ext;

  /* complementary linear crossfade */
  if (st->cur == st->next) {
    memcpy(blk, srcs[st->cur], sizeof(float) * GX_NS_BLOCK);
  } else {
    const float *a = srcs[st->cur], *b = srcs[st->next];
    for (i = 0; i < GX_NS_BLOCK; i++) {
      float w = st->xf_pos >= st->xf_len ? 1.f : (float)st->xf_pos / (float)st->xf_len;
      blk[i] = a[i] + (b[i] - a[i]) * w;
      if (st->xf_pos < st->xf_len) st->xf_pos++;
    }
    if (st->xf_pos >= st->xf_len) {
      st->cur = st->next;
      st->xf_pos = 0;
      atomic_fetch_add_explicit(&st->switches, 1, memory_order_relaxed);
    }
  }

  /* Auto music: the NS keeps at least GX_NS_MUSIC_FLOOR_DB of the input
   * (dry mix, same alignment: L does not change) */
  if (st->mu_m > 0.f && !(st->cur == SRC_DRY && st->next == SRC_DRY)) {
    const float g = st->mu_m * db_to_lin(-(float)GX_NS_MUSIC_FLOOR_DB);
    for (i = 0; i < GX_NS_BLOCK; i++) blk[i] += g * (st->s_dry[i] - blk[i]);
  }

  /* Route change: the old engine has faded out to dry (continuous signal);
   * reset it now, it fades back in from the next block. ~40 ms in total. */
  if (st->reset_pending && st->cur == SRC_DRY && st->next == SRC_DRY) {
    st->rnn_running = 0; /* restarts primed on the next block */
    if (ext && ext->reset) ext->reset(ext->user);
    st->reset_pending = 0;
  }

  /* talk detector + pause gate on what the NS left (pre-gain taken out). With
   * DFN3 audible it judges the louder of DFN3 and RNNoise's shadow (same
   * alignment): DFN3 erases speech under ~-45 dBFS, so judged on its own output
   * a quiet mic never counted as talk and the pre-gain that would lift it to
   * DFN3 never learnt (iPhone 2026-10-21: up to 57 s of erased speech). Both
   * suppress noise, so the louder one stays low on noise. */
  {
    float post_db = block_rms_db(blk, GX_NS_BLOCK);
    if (run_rnn) {
      float rnn_db = block_rms_db(st->s_rnn, GX_NS_BLOCK);
      if (rnn_db > post_db) post_db = rnn_db;
    }
    post_db -= st->pg_applied_db;
    float mn = 1e9f;
    int k;
    if (post_db < -100.f) post_db = -100.f;
    {
      int w = st->pnf_have < GX_NS_TALK_WARM ? GX_NS_TALK_WIN0 : GX_NS_TALK_WIN;
      for (k = 1; k <= w; k++) {
        float v = st->post_hist[(st->post_pos + GX_NS_TALK_WIN - k) % GX_NS_TALK_WIN];
        if (v < mn) mn = v;
      }
    }
    {
      float in_ref = in_rms_db;
      for (k = 0; k < 3; k++) if (st->in_hist[k] > in_ref) in_ref = st->in_hist[k];
      st->in_hist[st->post_pos % 3] = in_rms_db;
      int was_talk = st->talk_now || st->talk_hang > 0;
      {
        float d = fabsf(post_db - st->prev_post_db);
        st->lvl_jit_db += 0.05f * ((d > 6.f ? 6.f : d) - st->lvl_jit_db);
        st->prev_post_db = post_db;
      }
      int rise = st->pnf_have >= GX_NS_TALK_WIN0 && post_db > mn + GX_NS_TALK_OVER_DB;
      /* talk going on (this block or the hangover) that holds: near its onset
       * level and well over the last pause, at the NS output and at the input
       * (a held note, a legato line). The input check: when RNNoise erased a
       * loud input (a note over a mains buzz) the "pause" it left is no pause,
       * and the buzz coming back must not ride on it (pre-gain + AGC lifted it
       * 26 dB in the first cut of this, test_sustain) */
      int sustain = !rise && was_talk && st->quiet_have && st->sus_run < GX_NS_SUS_MAX &&
                    post_db > st->quiet_db + GX_NS_SUS_OVER_DB && in_rms_db > st->in_quiet_db + GX_NS_SUS_OVER_DB &&
                    post_db > st->talk_lvl_db - GX_NS_SUS_DROP_DB && st->lvl_jit_db > GX_NS_SUS_JITTER_DB;
      st->talk_now = (rise || sustain) && post_db > GX_NS_TALK_MIN_DB &&
                     post_db > in_ref - GX_NS_TALK_KEEP_DB &&
                     vad >= ((st->exp_quiet < GX_NS_TALK_RECENT || in_rms_db > st->nf_db + GX_NS_TALK_RISE_DB)
                                 ? GX_NS_TALK_VAD_HOLD : GX_NS_TALK_VAD);
      if (st->talk_now && rise) {
        st->talk_lvl_db = st->sus_run || !was_talk ? post_db : st->talk_lvl_db + 0.1f * (post_db - st->talk_lvl_db);
        st->sus_run = 0;
      } else if (st->talk_now) {
        st->sus_run++;
      } else if (!was_talk) {
        /* a pause block (also the warm-up): the level the next talk must stand out from */
        if (!st->quiet_have) { st->quiet_db = post_db; st->in_quiet_db = in_rms_db; st->quiet_have = 1; }
        else {
          st->quiet_db += 0.05f * (post_db - st->quiet_db);
          st->in_quiet_db += 0.05f * (in_rms_db - st->in_quiet_db);
        }
      }
    }
    st->post_hist[st->post_pos] = post_db;
    st->post_pos = (st->post_pos + 1) % GX_NS_TALK_WIN;
    if (st->pnf_have < GX_NS_TALK_WARM && in_rms_db > -90.f) st->pnf_have++; /* the mic's digital silence (start-up) does not count */
    st->exp_quiet = st->talk_now ? 0 : (st->exp_quiet < 1000 ? st->exp_quiet + 1 : 1000);
    if (st->talk_now) {
      st->talk_hang = GX_NS_PAUSE_HANG;
      st->gate = 1.f;
    } else if (st->talk_hang > 0) {
      st->talk_hang--;
    } else {
      st->gate = st->gate > GX_NS_PAUSE_RAMP ? st->gate - GX_NS_PAUSE_RAMP : 0.f;
    }
  }

  if (agc_on && agc_order == GX_NS_AGC_AFTER_NS) agc_block(st, blk, st->talk_now ? vad : 0.f, 1);
  else if (!agc_on) {
    /* keep the gain neutral and smooth when AGC goes off */
    st->gain_db = 0.f;
    if (st->prev_gain_lin != 1.f) {
      for (i = 0; i < GX_NS_BLOCK; i++) blk[i] *= st->prev_gain_lin + (1.f - st->prev_gain_lin) * (float)(i + 1) / GX_NS_BLOCK;
      st->prev_gain_lin = 1.f;
    }
  }

  /* Pause expander (DTX), part of our AGC stage (runs with it: off, the kill
   * switch, music bypass and webrtcBeforeNs leave the level alone): in pauses
   * (gate closed) what the NS leaves of loud noise is pulled down to
   * GX_NS_PAUSE_TARGET_DB, so Opus' DTX engages; talk reopens at once. Quiet
   * rooms are left alone (nothing over the target). */
  {
    float lvl = block_rms_db(blk, GX_NS_BLOCK), att = 0.f, g_lin;
    /* slow to rise (a word's onset must not pull itself down), quick to fall */
    st->exp_lvl_db += (lvl > st->exp_lvl_db ? GX_NS_EXP_RISE : 0.1f) * (lvl - st->exp_lvl_db);
    if (agc_on) {
      att = st->exp_lvl_db - GX_NS_PAUSE_TARGET_DB;
      if (att > GX_NS_PAUSE_MAX_ATT_DB) att = GX_NS_PAUSE_MAX_ATT_DB;
      if (att < 0.f) att = 0.f;
      att *= 1.f - st->gate;
      att *= 1.f - st->mu_m; /* auto music: off */
      /* only in a real pause: never on a word's first syllable after a short gap */
      if (st->exp_quiet < GX_NS_EXP_WAIT) att = 0.f;
      else if (st->exp_quiet < GX_NS_EXP_WAIT + 10) att *= (float)(st->exp_quiet - GX_NS_EXP_WAIT) / 10.f;
    }
    atomic_store_explicit(&st->pub_pause_att_db, att, memory_order_relaxed);
    g_lin = db_to_lin(-att);
    if (g_lin != 1.f || st->exp_prev_lin != 1.f) {
      for (i = 0; i < GX_NS_BLOCK; i++) blk[i] *= st->exp_prev_lin + (g_lin - st->exp_prev_lin) * (float)(i + 1) / GX_NS_BLOCK;
      st->exp_prev_lin = g_lin;
    }
  }

  /* reset / rate-change fade-in from silence */
  if (st->fade_in_pos < st->xf_len) {
    for (i = 0; i < GX_NS_BLOCK; i++) {
      float w = st->fade_in_pos >= st->xf_len ? 1.f : (float)st->fade_in_pos / (float)st->xf_len;
      blk[i] *= w;
      if (st->fade_in_pos < st->xf_len) st->fade_in_pos++;
    }
  }

  /* delay-change fade-in (second half of a delay change) */
  if (st->delay_fade_in > 0) {
    for (i = 0; i < DELAY_FADE; i++) blk[i] *= (float)i / DELAY_FADE;
    st->delay_fade_in = 0;
  }

  /* apply a pending delay change in a quiet block, never while fading */
  if (st->L == want_L) {
    st->quiet_wait = 0;
  } else if (st->cur == st->next && st->cur != SRC_EXT) {
    st->quiet_wait++;
    if ((vad < 0.3f && in_rms_db < -40.f) || st->quiet_wait >= DELAY_FORCE_BLOCKS) {
      for (i = 0; i < DELAY_FADE; i++) blk[GX_NS_BLOCK - DELAY_FADE + i] *= 1.f - (float)(i + 1) / DELAY_FADE;
      st->L = want_L;
      st->quiet_wait = 0;
      st->delay_fade_in = 1;
      if (st->rc)
        atomic_store_explicit(&st->pub_latency, latency_for(st, st->rc, st->prefill), memory_order_relaxed);
    }
  }

  /* singer level normaliser (0.11.4, see gx_ns_set_singer_level) + the fixed
   * bypass makeup: <= 1.5 dB per block toward the sum, ramped inside the block */
  {
    float sl_max = bypass ? atomic_load_explicit(&st->req_sl_max, memory_order_relaxed) : 0.f;
    float want, g_lin;
    int sl_release = 0;
    if (bypass && sl_max > 0.f) {
      /* voiced: over the noise floor, and not far under the sung level (a
       * quieter echo / room sound must not pull the estimate down) */
      int active = in_rms_db > st->nf_db + 10.f && in_rms_db > -65.f;
      int voiced = active && (!st->sl_have || in_rms_db > st->sl_level_db - 12.f);
      /* pause guard (0.11.5): only a real pause (nothing over the noise floor;
       * soft singing under the estimate is not one) for GX_NS_SINGER_PAUSE_MS
       * eases the level boost out (the room / hiss under the singer is not
       * raised by up to 24 dB), never under the fixed makeup, so the output is
       * never quieter than the input. The held sl_gain_db is back at once
       * after 2 blocks (20 ms) of singing; other signal (a room burst, a soft
       * line) brings it back gradually after 3 blocks, so short room bursts in
       * a pause do not pump it. */
      if (active) {
        st->sl_quiet = 0;
        if (st->sl_act < 1000) st->sl_act++;
        if (st->sl_duck_db > 0.f) {
          if (voiced && st->sl_act >= 2) { st->sl_duck_db = 0.f; sl_release = 1; }
          else if (st->sl_act >= 3) st->sl_duck_db = st->sl_duck_db > 1.5f ? st->sl_duck_db - 1.5f : 0.f;
        }
      } else {
        st->sl_act = 0;
        if (st->sl_quiet < GX_NS_SINGER_PAUSE_MS / 10) st->sl_quiet++;
        else if (st->sl_duck_db < st->sl_gain_db)
          st->sl_duck_db = st->sl_gain_db - st->sl_duck_db > (float)GX_NS_SINGER_PAUSE_FALL_DB_S / 100.f
                               ? st->sl_duck_db + (float)GX_NS_SINGER_PAUSE_FALL_DB_S / 100.f
                               : st->sl_gain_db;
      }
      if (voiced) {
        float t, w;
        if (!st->sl_have) { st->sl_level_db = in_rms_db; st->sl_have = 1; }
        else {
          /* ~2 s average (dB); 10 dB louder for 0.5 s: ~0.2 s (a short bump or
           * clap must not lift the estimate out of reach of the singing) */
          st->sl_loud = in_rms_db > st->sl_level_db + 10.f ? st->sl_loud + 1 : st->sl_loud > 0 ? st->sl_loud - 1 : 0; /* net loud blocks */
          st->sl_level_db += (st->sl_loud >= 50 ? 0.05f : 0.005f) * (in_rms_db - st->sl_level_db);
        }
        t = atomic_load_explicit(&st->req_sl_target, memory_order_relaxed);
        w = t - st->sl_level_db;
        if (w > sl_max) w = sl_max;
        if (w < 0.f) w = 0.f;
        if (w > st->sl_gain_db) {
          float r = atomic_load_explicit(&st->req_sl_rise, memory_order_relaxed);
          st->sl_gain_db = w - st->sl_gain_db > r ? st->sl_gain_db + r : w;
        } else {
          st->sl_gain_db = st->sl_gain_db - w > 1.f ? st->sl_gain_db - 1.f : w;
        }
      } else if (st->sl_gain_db > sl_max) {
        st->sl_gain_db = sl_max; /* the cap was lowered */
      }
      if (st->sl_duck_db > st->sl_gain_db) st->sl_duck_db = st->sl_gain_db;
    } else {
      st->sl_quiet = 0;
      st->sl_act = 0;
      st->sl_duck_db = st->sl_duck_db > 1.f ? st->sl_duck_db - 1.f : 0.f;
      if (st->sl_gain_db > 0.f)
        st->sl_gain_db = st->sl_gain_db > 1.f ? st->sl_gain_db - 1.f : 0.f; /* off: fades in 10 ms steps */
      if (st->sl_duck_db > st->sl_gain_db) st->sl_duck_db = st->sl_gain_db;
    }
    want = (bypass ? atomic_load_explicit(&st->req_makeup_db, memory_order_relaxed) : 0.f) + st->sl_gain_db - st->sl_duck_db;
    if (want > (float)GX_NS_MAKEUP_MAX_DB) want = (float)GX_NS_MAKEUP_MAX_DB;
    if (sl_release && st->mk_db < want) st->mk_db = want; /* back within this 10 ms block (ramped) */
    else if (st->mk_db < want) st->mk_db = want - st->mk_db > 1.5f ? st->mk_db + 1.5f : want;
    else if (st->mk_db > want) st->mk_db = st->mk_db - want > 1.5f ? st->mk_db - 1.5f : want;
    g_lin = st->mk_db == 0.f ? 1.f : db_to_lin(st->mk_db);
    if (g_lin != 1.f || st->mk_lin != 1.f)
      for (i = 0; i < GX_NS_BLOCK; i++) blk[i] *= st->mk_lin + (g_lin - st->mk_lin) * (float)(i + 1) / GX_NS_BLOCK;
    st->mk_lin = g_lin;
  }

  limiter_block(st, blk);

  /* level meters: ~1 s windows */
  for (i = 0; i < GX_NS_BLOCK; i++) {
    float a = fabsf(blk[i]);
    st->lm_post_acc += (double)blk[i] * blk[i];
    if (a > st->lm_post_pk) st->lm_post_pk = a;
  }
  if (++st->lm_n >= 100) {
    const double fs2 = 32768.0 * 32768.0, n = 100.0 * GX_NS_BLOCK;
    atomic_store_explicit(&st->pub_pre_rms, st->lm_pre_acc / n < 1e-3 ? -120.f : (float)(10.0 * log10(st->lm_pre_acc / n / fs2)), memory_order_relaxed);
    atomic_store_explicit(&st->pub_post_rms, st->lm_post_acc / n < 1e-3 ? -120.f : (float)(10.0 * log10(st->lm_post_acc / n / fs2)), memory_order_relaxed);
    atomic_store_explicit(&st->pub_pre_pk, st->lm_pre_pk < 0.03f ? -120.f : 20.f * log10f(st->lm_pre_pk / 32768.f), memory_order_relaxed);
    atomic_store_explicit(&st->pub_post_pk, st->lm_post_pk < 0.03f ? -120.f : 20.f * log10f(st->lm_post_pk / 32768.f), memory_order_relaxed);
    st->lm_pre_acc = st->lm_post_acc = 0.0;
    st->lm_pre_pk = st->lm_post_pk = 0.f;
    st->lm_n = 0;
  }
  atomic_store_explicit(&st->pub_mk_db, st->mk_db, memory_order_relaxed);
  atomic_store_explicit(&st->pub_sl_gain, st->sl_gain_db, memory_order_relaxed);
  atomic_store_explicit(&st->pub_sl_level, st->sl_have ? st->sl_level_db : -120.f, memory_order_relaxed);

  st->vad = vad;
  atomic_store_explicit(&st->pub_vad, vad, memory_order_relaxed);
  atomic_store_explicit(&st->pub_gain_db, st->gain_db, memory_order_relaxed);
  atomic_store_explicit(&st->pub_pregain_db, st->pg_gain_db, memory_order_relaxed);
  atomic_store_explicit(&st->pub_pg_applied_db, st->pg_applied_db, memory_order_relaxed);
  atomic_store_explicit(&st->pub_agc_applied_db, !agc_on ? 0.f : agc_order == GX_NS_AGC_AFTER_NS ? music_db(st, st->gain_db, music_cap(st, st->pg_applied_db)) : st->gain_db, memory_order_relaxed);
  atomic_store_explicit(&st->pub_talk, st->talk_now || st->talk_hang > 0, memory_order_relaxed);
  atomic_store_explicit(&st->pub_active, st->cur, memory_order_relaxed);
  atomic_store_explicit(&st->pub_xfade, st->cur != st->next, memory_order_relaxed);
  atomic_store_explicit(&st->pub_reason, (int)st->reason, memory_order_relaxed);
  atomic_fetch_add_explicit(&st->blocks, 1, memory_order_release);
}

static void process_chunk(gx_ns *st, float *x, int n) {
  rate_ctx *r = st->rc;
  int got;
  if (!r->up) {
    fifo_push(&st->in48, x, n);
  } else {
    spx_uint32_t in_len = (spx_uint32_t)n, out_len = (spx_uint32_t)st->scratch48_cap;
    gx_resampler_process_float(r->up, 0, x, &in_len, st->scratch_in48, &out_len);
    fifo_push(&st->in48, st->scratch_in48, (int)out_len);
  }
  while (st->in48.count >= GX_NS_BLOCK) {
    fifo_pop(&st->in48, st->blk, GX_NS_BLOCK);
    process_block(st, st->blk);
    if (!r->up) {
      fifo_push(&st->out_r, st->blk, GX_NS_BLOCK);
    } else {
      spx_uint32_t in_len = GX_NS_BLOCK, out_len = (spx_uint32_t)st->scratch_r_cap;
      gx_resampler_process_float(r->down, 0, st->blk, &in_len, st->scratch_out_r, &out_len);
      fifo_push(&st->out_r, st->scratch_out_r, (int)out_len);
    }
  }
  got = fifo_pop(&st->out_r, x, n);
  if (got < n) {
    memset(x + got, 0, sizeof(float) * (size_t)(n - got));
    atomic_fetch_add_explicit(&st->underflows, 1, memory_order_relaxed);
    st->need_reprime = 1; /* next call re-primes with a larger prefill and fades in */
  }
}

int gx_ns_process(gx_ns *st, float *samples, int n, int sample_rate) {
  uint64_t t0 = gx_timer_now_ns();
  rate_ctx *r;
  uint32_t sr;
  if (n <= 0) return 0;
  r = (st->rc && st->rc->rate == sample_rate) ? st->rc : find_rate(st, sample_rate);
  if (!r) return -1;
  sr = atomic_load_explicit(&st->req_stats_reset, memory_order_relaxed);
  if (sr != st->stats_reset_seen) {
    st->stats_reset_seen = sr;
    gx_timer_clear(&st->timer);
    atomic_store_explicit(&st->underflows, 0, memory_order_relaxed);
    atomic_store_explicit(&st->ext_errors, 0, memory_order_relaxed);
    atomic_store_explicit(&st->switches, 0, memory_order_relaxed);
  }
  if (r != st->rc || st->need_reprime) {
    int underflowed = (r == st->rc);
    stream_reset(st, r, n, atomic_load_explicit(&st->ext_ptr, memory_order_acquire));
    if (underflowed && !r->up && st->prefill == 0) {
      /* frame size changed to a non-multiple of 10 ms at 48 kHz */
      fifo_push(&st->out_r, NULL, GX_NS_BLOCK);
      st->prefill = GX_NS_BLOCK;
      atomic_store_explicit(&st->pub_latency, latency_for(st, r, st->prefill), memory_order_relaxed);
    }
  }
  while (n > 0) {
    int c = n < st->cfg.max_frame_samples ? n : st->cfg.max_frame_samples;
    process_chunk(st, samples, c);
    samples += c;
    n -= c;
  }
  gx_timer_add(&st->timer, (uint32_t)((gx_timer_now_ns() - t0) / 1000u));
  return 0;
}

void gx_ns_get_stats(gx_ns *st, gx_ns_stats *o) {
  memset(o, 0, sizeof(*o));
  o->frames = atomic_load_explicit(&st->timer.count, memory_order_relaxed);
  o->p50_us = gx_timer_percentile(&st->timer, 0.50);
  o->p95_us = gx_timer_percentile(&st->timer, 0.95);
  o->p99_us = gx_timer_percentile(&st->timer, 0.99);
  o->max_us = atomic_load_explicit(&st->timer.max_us, memory_order_relaxed);
  o->over_budget = atomic_load_explicit(&st->timer.over, memory_order_relaxed);
  o->consecutive_over = atomic_load_explicit(&st->timer.consecutive, memory_order_relaxed);
  o->underflows = atomic_load_explicit(&st->underflows, memory_order_relaxed);
  o->ext_errors = atomic_load_explicit(&st->ext_errors, memory_order_relaxed);
  o->engine_switches = atomic_load_explicit(&st->switches, memory_order_relaxed);
  o->ext_p95_us = atomic_load_explicit(&st->pub_ext_p95, memory_order_relaxed);
  o->ext_slow = atomic_load_explicit(&st->pub_ext_slow, memory_order_relaxed);
  o->ext_suppress = atomic_load_explicit(&st->pub_ext_suppress, memory_order_relaxed);
}

void gx_ns_get_status(gx_ns *st, gx_ns_status *o) {
  memset(o, 0, sizeof(*o));
  o->requested = (gx_ns_engine)atomic_load(&st->req_engine);
  o->active = src_engine(atomic_load_explicit(&st->pub_active, memory_order_relaxed));
  o->crossfading = atomic_load_explicit(&st->pub_xfade, memory_order_relaxed);
  o->reason = (gx_ns_reason)atomic_load_explicit(&st->pub_reason, memory_order_relaxed);
  o->rate = atomic_load_explicit(&st->pub_rate, memory_order_relaxed);
  o->latency_samples = atomic_load_explicit(&st->pub_latency, memory_order_relaxed);
  o->vad = atomic_load_explicit(&st->pub_vad, memory_order_relaxed);
  o->agc_gain_db = atomic_load_explicit(&st->pub_gain_db, memory_order_relaxed);
  o->pregain_db = atomic_load_explicit(&st->pub_pregain_db, memory_order_relaxed);
  o->pregain_applied_db = atomic_load_explicit(&st->pub_pg_applied_db, memory_order_relaxed);
  o->agc_applied_db = atomic_load_explicit(&st->pub_agc_applied_db, memory_order_relaxed);
  o->pause_att_db = atomic_load_explicit(&st->pub_pause_att_db, memory_order_relaxed);
  o->talk = atomic_load_explicit(&st->pub_talk, memory_order_relaxed);
  o->music_detected = atomic_load_explicit(&st->pub_music, memory_order_relaxed);
  o->pre_rms_db = atomic_load_explicit(&st->pub_pre_rms, memory_order_relaxed);
  o->pre_peak_db = atomic_load_explicit(&st->pub_pre_pk, memory_order_relaxed);
  o->post_rms_db = atomic_load_explicit(&st->pub_post_rms, memory_order_relaxed);
  o->post_peak_db = atomic_load_explicit(&st->pub_post_pk, memory_order_relaxed);
  o->makeup_db = atomic_load_explicit(&st->pub_mk_db, memory_order_relaxed);
  o->singer_gain_db = atomic_load_explicit(&st->pub_sl_gain, memory_order_relaxed);
  o->singer_level_db = atomic_load_explicit(&st->pub_sl_level, memory_order_relaxed);
}
