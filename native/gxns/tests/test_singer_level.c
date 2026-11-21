/* Singer level normaliser (0.11.4, gx_ns_set_singer_level) on the bypass:
 * a quiet singer is lifted toward the target, at most max, rising <= the set
 * rate and only on voiced blocks; a hot input is untouched; a quieter echo
 * does not pull the gain up; a sudden loud note is limited, never clipped;
 * off (max 0) and no bypass are bit-identical to the plain chain. */
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "gx_ns.h"
#include "test_util.h"

#define F 480
#define SR 48000

static struct gx_ns *mk_bypass(float max_db) {
  gx_ns_config c;
  struct gx_ns *st;
  gx_ns_default_config(&c);
  c.initial_engine = GX_NS_ENGINE_RNNOISE;
  st = gx_ns_create(&c);
  gx_ns_set_bypass(st, 1);
  if (max_db > 0.f) gx_ns_set_singer_level(st, -18.f, max_db, 3.f);
  return st;
}

/* speech-like singing at `dbfs` (active blocks) over a -70 dBFS room floor */
static void gen_singer(float *x, int n, double dbfs, unsigned seed) {
  float *nz = malloc(sizeof(float) * (size_t)n);
  int i;
  gen_speechlike(x, n, SR, dbfs);
  gen_noise(nz, n, 32768.0 * pow(10, -70 / 20.0) * 1.7, seed);
  for (i = 0; i < n; i++) x[i] += nz[i];
  free(nz);
}

static double peak_dbfs(const float *x, int n) {
  double p = 0; int i;
  for (i = 0; i < n; i++) if (fabsf(x[i]) > p) p = fabsf(x[i]);
  return 20 * log10(p / 32768.0 + 1e-12);
}

static float singer_gain(struct gx_ns *st) {
  gx_ns_status s;
  gx_ns_get_status(st, &s);
  return s.singer_gain_db;
}

int main(void) {
  const int n = SR * 30;
  float *x = malloc(sizeof(float) * (size_t)n), *y = malloc(sizeof(float) * (size_t)n), *ref = malloc(sizeof(float) * (size_t)n);
  int i;

  /* 1. a quiet singer (-30 dBFS) lands at the target (-18) after the rise */
  {
    struct gx_ns *st = mk_bypass(18.f);
    int lat;
    gen_singer(ref, n, -30, 1);
    memcpy(x, ref, sizeof(float) * (size_t)n);
    run_frames(st, x, SR, F, SR); /* 1 s */
    CHECK(singer_gain(st) <= 3.3f, "rise <= 3 dB/s (gain %.2f dB after 1 s)", singer_gain(st));
    run_frames(st, x + SR, n - SR, F, SR);
    lat = gx_ns_latency_samples(st, SR);
    {
      double out = active_rms_db(x + SR * 15 + lat, ref + SR * 15, SR * 14, SR / 100);
      CHECK(fabs(out - -18.0) < 1.5, "quiet singer -30 -> target -18 (got %.1f dBFS)", out);
      CHECK(fabs(singer_gain(st) - 12.f) < 1.5f, "gain about +12 dB (got %.2f)", singer_gain(st));
    }
    {
      gx_ns_status s;
      gx_ns_get_status(st, &s);
      CHECK(s.post_rms_db > s.pre_rms_db + 9.f, "meters: post %.1f over pre %.1f", s.post_rms_db, s.pre_rms_db);
      CHECK(s.singer_level_db < -27.f && s.singer_level_db > -33.f, "level estimate %.1f", s.singer_level_db);
      CHECK(s.post_peak_db <= -0.9f, "post peak %.2f dBFS", s.post_peak_db);
    }
    gx_ns_destroy(st);
  }

  /* 2. a very quiet singer (-42) is lifted by max only (+18) */
  {
    struct gx_ns *st = mk_bypass(18.f);
    gen_singer(ref, n, -42, 2);
    memcpy(x, ref, sizeof(float) * (size_t)n);
    run_frames(st, x, n, F, SR);
    CHECK(fabs(singer_gain(st) - 18.f) < 0.01f, "capped at max 18 (got %.2f)", singer_gain(st));
    gx_ns_destroy(st);
  }

  /* 3. a hot line input (-12 dBFS sound card) is bit-identical to the plain bypass */
  {
    struct gx_ns *a = mk_bypass(18.f), *b = mk_bypass(0.f);
    int diff = 0;
    gen_singer(x, n, -12, 3);
    memcpy(y, x, sizeof(float) * (size_t)n);
    run_frames(a, x, n, F, SR);
    run_frames(b, y, n, F, SR);
    for (i = 0; i < n; i++) if (x[i] != y[i]) diff++;
    CHECK(diff == 0, "hot input untouched (%d samples differ)", diff);
    CHECK(singer_gain(a) == 0.f, "no gain on a hot input (%.2f)", singer_gain(a));
    gx_ns_destroy(a); gx_ns_destroy(b);
  }

  /* 4. far-end echo 18 dB under the singer, 20 s, singer silent: no climb */
  {
    struct gx_ns *st = mk_bypass(18.f);
    float g0, g1;
    gen_singer(x, n, -30, 4);
    run_frames(st, x, SR * 10, F, SR);
    g0 = singer_gain(st);
    gen_singer(x, n, -48, 5);
    run_frames(st, x, SR * 20, F, SR);
    g1 = singer_gain(st);
    CHECK(g1 <= g0 + 0.5f, "echo does not pull the gain up (%.2f -> %.2f dB)", g0, g1);
    gx_ns_destroy(st);
  }

  /* 5. quiet -> loud jump: limited at -1 dBFS, gain falls at once */
  {
    struct gx_ns *st = mk_bypass(18.f);
    float g;
    gen_singer(x, n, -38, 6);
    run_frames(st, x, SR * 10, F, SR);
    gen_singer(x, n, -6, 7);
    run_frames(st, x, SR * 3, F, SR);
    CHECK(peak_dbfs(x, SR * 3) <= -0.99, "loud jump limited (peak %.2f dBFS)", peak_dbfs(x, SR * 3));
    g = singer_gain(st);
    CHECK(g < 0.5f, "gain gone after the jump (%.2f)", g);
    gx_ns_destroy(st);
  }

  /* 5b. review 0.11.4: a 300 ms bump at -8 dBFS must not lock the estimate
   * high (the quiet singer keeps its boost) */
  {
    struct gx_ns *st = mk_bypass(0.f);
    gx_ns_set_singer_level(st, -16.f, 24.f, 3.f);
    gen_singer(x, n, -39, 12);
    gen_singer(y, SR, -8, 13);
    memcpy(x + SR * 5, y, sizeof(float) * (size_t)(SR * 3 / 10));
    run_frames(st, x, SR * 20, F, SR);
    CHECK(singer_gain(st) > 20.f, "boost back after a short bump (%.2f dB)", singer_gain(st));
    gx_ns_destroy(st);
  }

  /* 5c. a route reset clears the gain */
  {
    struct gx_ns *st = mk_bypass(18.f);
    gen_singer(x, n, -38, 14);
    run_frames(st, x, SR * 10, F, SR);
    gx_ns_request_reset(st);
    run_frames(st, x, F * 2, F, SR);
    CHECK(singer_gain(st) < 0.1f, "reset clears the singer gain (%.2f)", singer_gain(st));
    gx_ns_destroy(st);
  }

  /* 6. off (max 0) and no bypass: bit-identical; switching off fades the gain out */
  {
    struct gx_ns *a = mk_bypass(0.f), *b, *c = mk_bypass(18.f), *d;
    gx_ns_config cf;
    int diff = 0;
    gx_ns_default_config(&cf);
    cf.initial_engine = GX_NS_ENGINE_RNNOISE;
    b = gx_ns_create(&cf);
    gx_ns_set_bypass(b, 1);
    gen_singer(x, n, -35, 8);
    memcpy(y, x, sizeof(float) * (size_t)n);
    run_frames(a, x, n, F, SR);
    run_frames(b, y, n, F, SR);
    for (i = 0; i < n; i++) if (x[i] != y[i]) diff++;
    CHECK(diff == 0, "max 0 = plain bypass (%d differ)", diff);
    /* no bypass: the normaliser never runs */
    d = gx_ns_create(&cf);
    gx_ns_set_singer_level(d, -18.f, 18.f, 3.f);
    gen_singer(x, n, -35, 9);
    memcpy(y, x, sizeof(float) * (size_t)n);
    {
      struct gx_ns *e = gx_ns_create(&cf);
      run_frames(d, x, n, F, SR);
      run_frames(e, y, n, F, SR);
      diff = 0;
      for (i = 0; i < n; i++) if (x[i] != y[i]) diff++;
      CHECK(diff == 0, "no bypass: chain untouched (%d differ)", diff);
      gx_ns_destroy(e);
    }
    gen_singer(x, n, -35, 10);
    run_frames(c, x, SR * 15, F, SR);
    CHECK(singer_gain(c) > 10.f, "gain built (%.2f)", singer_gain(c));
    gx_ns_set_singer_level(c, -18.f, 0.f, 3.f);
    run_frames(c, x, SR / 2, F, SR);
    CHECK(singer_gain(c) == 0.f, "off fades out in < 0.5 s (%.2f)", singer_gain(c));
    gx_ns_destroy(a); gx_ns_destroy(b); gx_ns_destroy(c); gx_ns_destroy(d);
  }

  free(x); free(y); free(ref);
  return TEST_DONE();
}
