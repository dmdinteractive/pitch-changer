// Voice Swap signal processing. Everything here runs on the real-time audio thread:
// no allocation, no locks. Parameters arrive through relaxed atomics.
#include "voiceswap.h"
#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#define SH_SIZE 65536
#define SH_MASK (SH_SIZE - 1)
#define BLOCK 512   // internal processing block (longer callbacks are split)

static inline float ldf(_Atomic float *p) { return atomic_load_explicit(p, memory_order_relaxed); }
static inline int ldi(_Atomic int *p) { return atomic_load_explicit(p, memory_order_relaxed); }
static inline void stf(_Atomic float *p, float v) { atomic_store_explicit(p, v, memory_order_relaxed); }
static inline void sti(_Atomic int *p, int v) { atomic_store_explicit(p, v, memory_order_relaxed); }

// ---------------------------------------------------------------------------
// Pitch shifter: delay line with two read heads moving at the pitch ratio.
// Every half-grain a new head starts at the spot whose waveform best matches
// the current head (SOLA-style search), then crossfades in. Accurate pitch,
// no comb-filter "phasiness", typically 5-15 ms of added delay.
// ---------------------------------------------------------------------------
typedef struct {
    float buf[SH_SIZE];
    int w, t, L, M, S;
    double ratio, wet, cur, prev, sr;
} shifter;

static void shifter_init(shifter *s, double sr) {
    memset(s, 0, sizeof *s);
    s->sr = sr; s->ratio = 1; s->cur = s->prev = 2;
    s->M = (int)lround(0.010 * sr);   // match length
    s->S = (int)lround(0.012 * sr);   // search span (one period of an ~80 Hz voice)
    s->L = (int)lround(0.020 * sr);
}

static inline float shifter_read(const shifter *s, double d) {
    if (d < 0) d = 0;
    double pos = s->w - 1 - d;
    int i = (int)floor(pos);
    float f = (float)(pos - i);
    float a = s->buf[i & SH_MASK], b = s->buf[(i + 1) & SH_MASK];
    return a + (b - a) * f;
}

static double shifter_pick(const shifter *s) {
    double r = s->ratio;
    int base = (int)lround((r > 1 ? (r - 1) * 2 * s->L : 0) + 2);   // stays behind the write head for the grain's life
    int ref = s->w - 1 - (int)lround(s->cur);
    double best = -1e30; int bestJ = 0;
    for (int j = 0; j < s->S; j++) {
        int c0 = s->w - 1 - base - j;
        float xy = 0, yy = 1e-9f;
        for (int k = 0; k < s->M; k += 2) {
            float y = s->buf[(c0 - k) & SH_MASK];
            xy += s->buf[(ref - k) & SH_MASK] * y;
            yy += y * y;
        }
        double sc = xy / sqrt(yy);
        if (sc > best) { best = sc; bestJ = j; }
    }
    return base + bestJ + (s->cur - lround(s->cur));
}

static void shifter_process(shifter *s, const float *in, float *out, int n, float semitones, float grain_ms) {
    double target = pow(2.0, semitones / 12.0);
    double wetTarget = fabsf(semitones) < 0.02f ? 0 : 1;   // exact zero: clean bypass, no added delay
    int L = (int)lround(grain_ms / 2000.0 * s->sr);
    if (L < 32) L = 32; if (L > 8192) L = 8192;
    s->L = L;
    const double smooth = 1 - exp(-1 / (0.007 * s->sr));
    for (int k = 0; k < n; k++) {
        float x = in[k];
        s->buf[s->w] = x; s->w = (s->w + 1) & SH_MASK;
        s->ratio += (target - s->ratio) * smooth;
        s->wet += (wetTarget - s->wet) * smooth;
        if (s->t >= L) { s->t = 0; s->prev = s->cur; s->cur = shifter_pick(s); }
        float sn = sinf(0.5f * (float)M_PI * s->t / L), g = sn * sn;
        float y = shifter_read(s, s->cur) * g + shifter_read(s, s->prev) * (1 - g);
        double step = 1 - s->ratio;
        s->cur += step; s->prev += step; s->t++;
        out[k] = x + (y - x) * (float)s->wet;
    }
}

// ---------------------------------------------------------------------------
// Noise gate: opens in 2 ms, holds 200 ms after speech, fades out over ~150 ms.
// ---------------------------------------------------------------------------
typedef struct { double env, g; int hold, holdN; double envA, att, rel; } gate;

static void gate_init(gate *g, double sr) {
    memset(g, 0, sizeof *g);
    g->g = 1;
    g->envA = 1 - exp(-1 / (0.02 * sr));
    g->att = 1 - exp(-1 / (0.002 * sr));
    g->rel = 1 - exp(-1 / (0.15 * sr));
    g->holdN = (int)(0.2 * sr);
}

static void gate_process(gate *g, float *x, int n, float thr_db) {
    int off = thr_db <= -99;
    double open = pow(10, thr_db / 10), close = pow(10, (thr_db - 4) / 10);   // power, 4 dB hysteresis
    for (int k = 0; k < n; k++) {
        g->env += ((double)x[k] * x[k] - g->env) * g->envA;
        double target;
        if (off || g->env > open) { target = 1; g->hold = g->holdN; }
        else if (g->hold > 0) { target = 1; g->hold--; }
        else target = (g->env > close && g->g > 0.5) ? 1 : 0;
        g->g += (target - g->g) * (target > g->g ? g->att : g->rel);
        x[k] *= (float)g->g;
    }
}

// 2nd-order high-pass (rumble filter), transposed direct form II.
typedef struct { float b0, b1, b2, a1, a2, z1, z2; } biquad;

static void hp_init(biquad *q, double sr, double fc) {
    double w = 2 * M_PI * fc / sr, c = cos(w), al = sin(w) / (2 * 0.70710678);
    double a0 = 1 + al;
    q->b0 = (float)((1 + c) / 2 / a0); q->b1 = (float)(-(1 + c) / a0); q->b2 = q->b0;
    q->a1 = (float)(-2 * c / a0); q->a2 = (float)((1 - al) / a0);
    q->z1 = q->z2 = 0;
}

static inline float bq(biquad *q, float x) {
    float y = q->b0 * x + q->z1;
    q->z1 = q->b1 * x - q->a1 * y + q->z2;
    q->z2 = q->b2 * x - q->a2 * y;
    return y;
}

// Gentle limiter so a shout can't clip harshly in someone's ears.
static inline float soft(float x) {
    float a = fabsf(x);
    if (a < 0.6f) return x;
    float y = 0.6f + 0.35f * tanhf((a - 0.6f) / 0.35f);   // never above 0.95, so boosted shouts can't clip
    return x < 0 ? -y : y;
}

// ---------------------------------------------------------------------------
// Feedback guard: moves every frequency up by a few hertz (a frequency shifter, as used against
// howl in PA systems). Headset mics hear their own ear cups; without this, sound going round
// mic -> headphones -> mic at natural pitch can build into a screech. With it, each trip round the
// loop lands a few hertz higher, so nothing can build up at one pitch. Speech sounds unchanged.
// Hilbert pair from two allpass chains (Olli Niemitalo's coefficients), then single-sideband mix.
typedef struct { double x1[4], x2[4], y1[4], y2[4]; } apchain;

static const double AP_A[4] = { 0.6923878, 0.9360654322959, 0.9882295226860, 0.9987488452737 };
static const double AP_B[4] = { 0.4021921162426, 0.8561710882420, 0.9722909545651, 0.9952884791278 };

static inline double apchain_run(apchain *c, const double *coef, double x) {
    for (int i = 0; i < 4; i++) {
        double a2 = coef[i] * coef[i];
        double y = a2 * (x + c->y2[i]) - c->x2[i];
        c->x2[i] = c->x1[i]; c->x1[i] = x;
        c->y2[i] = c->y1[i]; c->y1[i] = y;
        x = y;
    }
    return x;
}

typedef struct { apchain a, b; double adelay, phase; } fshift;

static void fshift_process(fshift *f, float *buf, int n, double hz, double sr) {
    const double dp = 2 * M_PI * hz / sr;
    for (int k = 0; k < n; k++) {
        // Chain A, one sample late, is 90 degrees behind chain B across the whole voice range.
        double i = f->adelay; f->adelay = apchain_run(&f->a, AP_A, buf[k]);
        double q = apchain_run(&f->b, AP_B, buf[k]);
        buf[k] = (float)(i * cos(f->phase) + q * sin(f->phase));   // upward shift
        f->phase += dp; if (f->phase > 2 * M_PI) f->phase -= 2 * M_PI;
    }
}

// ---------------------------------------------------------------------------
// Howl brake: if someone's headphones screech anyway, turn them down until it stops.
// A howl is loud and smooth like a pure tone (peak only ~1.4x its average); voices, even a long
// sung note, are buzzy (peaks 2-4x). After 300 ms of loud smooth sound the headphones drop 6 dB
// (again if it keeps going, down to -24 dB). They come back up slowly, stopping 3 dB below where
// the howl started; that cap eases off over a few minutes.
typedef struct {
    double sum2, peak; int n, howl_windows;
    float target, smooth, ceiling; int hold;
} brake;

static void brake_init(brake *b) { memset(b, 0, sizeof *b); b->target = b->smooth = b->ceiling = 1; }

/// Looks at one sample of what a person hears (before the brake). Call once per sample.
static inline void brake_watch(brake *b, float v, double sr) {
    b->sum2 += (double)v * v;
    double a = fabs(v); if (a > b->peak) b->peak = a;
    if (++b->n < (int)(0.02 * sr)) return;            // 20 ms windows
    double rms = sqrt(b->sum2 / b->n);
    int smooth_tone = rms > 0.1 && b->peak < 1.75 * rms;
    b->howl_windows = smooth_tone ? b->howl_windows + 1 : 0;
    if (b->howl_windows >= 15) {                      // 300 ms of howl
        b->ceiling = b->target * 0.7079f;             // never come back within 3 dB of this level
        b->target = fmaxf(0.0631f, b->target * 0.5f); // -6 dB, at most -24 dB in all
        b->hold = (int)(2.0 * sr / b->n);             // stay down 2 s before recovering
        b->howl_windows = 0;
    } else if (b->hold > 0) {
        b->hold--;
    } else {
        b->target = fminf(b->ceiling, b->target * 1.00231f);  // +1 dB per second
    }
    b->ceiling = fminf(1, b->ceiling * 1.0000384f);   // cap eases off by 1 dB per minute
    if (b->target > b->ceiling) b->target = b->ceiling;
    b->sum2 = 0; b->peak = 0; b->n = 0;
}

// ---------------------------------------------------------------------------
struct vs_engine {
    double sr;
    _Atomic int mic[2], outL[2], outR[2];
    _Atomic int solo, both, rumble, brake_on;
    _Atomic float semis[2], self_level, other_level, trim[2], boost[2], gate_db, grain_ms, guard_hz;
    _Atomic int beep_req[2];
    _Atomic float meter_db[2], out_peak[2], brake_db[2];
    _Atomic int gate_open[2];

    // audio-thread state
    shifter sh[2];
    gate gt[2];
    biquad hp[2];
    fshift fs[2];
    brake br[2];
    float clean[2][BLOCK], shifted[2][BLOCK], mix[2][BLOCK];
    float trimS[2], boostS[2], selfS, otherS;
    double meter_ms[2], peak[2];
    int beep_left[2];
    double beep_phase[2];
};

vs_engine *vs_create(double sr) {
    vs_engine *e = calloc(1, sizeof *e);
    if (!e) return NULL;
    e->sr = sr;
    for (int v = 0; v < 2; v++) {
        shifter_init(&e->sh[v], sr);
        gate_init(&e->gt[v], sr);
        hp_init(&e->hp[v], sr, 100);
        sti(&e->mic[v], -1); sti(&e->outL[v], -1); sti(&e->outR[v], -1);
        stf(&e->trim[v], 1); e->trimS[v] = 1;
        stf(&e->boost[v], 1); e->boostS[v] = 1;
        brake_init(&e->br[v]);
        stf(&e->meter_db[v], -120);
    }
    sti(&e->both, 1); sti(&e->rumble, 1); sti(&e->brake_on, 1);
    stf(&e->self_level, 0.8f); stf(&e->other_level, 1);
    e->selfS = 0.8f; e->otherS = 1;
    stf(&e->gate_db, -100); stf(&e->grain_ms, 40); stf(&e->guard_hz, 0);
    return e;
}

void vs_destroy(vs_engine *e) { free(e); }

void vs_set_routing(vs_engine *e, int ma, int mb, int al, int ar, int bl, int br) {
    sti(&e->mic[0], ma); sti(&e->mic[1], mb);
    sti(&e->outL[0], al); sti(&e->outR[0], ar);
    sti(&e->outL[1], bl); sti(&e->outR[1], br);
}
void vs_set_mode(vs_engine *e, int solo, int both) { sti(&e->solo, solo); sti(&e->both, both); }
void vs_set_semitones(vs_engine *e, int who, float st) { stf(&e->semis[who & 1], st); }
void vs_set_boost(vs_engine *e, int who, float gain) {
    if (who >= 0 && who < 2) stf(&e->boost[who], gain < 0 ? 0 : gain > 8 ? 8 : gain);
}

void vs_set_levels(vs_engine *e, float self, float other, float ta, float tb) {
    stf(&e->self_level, self); stf(&e->other_level, other); stf(&e->trim[0], ta); stf(&e->trim[1], tb);
}
void vs_set_noise(vs_engine *e, int rumble, float gate_db) { sti(&e->rumble, rumble); stf(&e->gate_db, gate_db); }
void vs_set_grain(vs_engine *e, float ms) { stf(&e->grain_ms, ms); }
void vs_set_howl_brake(vs_engine *e, int on) { sti(&e->brake_on, on); }
float vs_howl_brake_db(vs_engine *e, int who) { return ldf(&e->brake_db[who & 1]); }
void vs_set_feedback_guard(vs_engine *e, float hz) { stf(&e->guard_hz, hz < 0 ? 0 : hz > 30 ? 30 : hz); }
void vs_beep(vs_engine *e, int who) { sti(&e->beep_req[who & 1], 1); }
float vs_meter_db(vs_engine *e, int who) { return ldf(&e->meter_db[who & 1]); }
int vs_gate_open(vs_engine *e, int who) { return ldi(&e->gate_open[who & 1]); }
float vs_output_peak(vs_engine *e, int who) { return ldf(&e->out_peak[who & 1]); }

static void process_block(vs_engine *e, const float *const *in, int num_in, float *const *out, int num_out, int off, int n) {
    const int solo = ldi(&e->solo), both = ldi(&e->both), rumble = ldi(&e->rumble), brake_on = ldi(&e->brake_on);
    const float gdb = ldf(&e->gate_db), grain = ldf(&e->grain_ms), guard = ldf(&e->guard_hz);
    const float gsm = 1 - expf(-(float)n / (0.02f * (float)e->sr));   // per-block gain smoothing (~20 ms)
    const double decay = exp(-n / (0.3 * e->sr));

    // 1. Each person's mic: trim -> meter -> rumble filter -> noise gate.
    for (int v = 0; v < 2; v++) {
        if (solo && v == 1) { memset(e->clean[1], 0, sizeof(float) * n); continue; }
        int ch = ldi(&e->mic[v]);
        const float *src = (ch >= 0 && ch < num_in && in[ch]) ? in[ch] + off : NULL;
        float t0 = e->trimS[v], t1 = t0 + (ldf(&e->trim[v]) - t0) * gsm;
        double sum = 0;
        float *c = e->clean[v];
        for (int k = 0; k < n; k++) {
            float x = src ? src[k] * (t0 + (t1 - t0) * k / n) : 0;
            sum += (double)x * x;
            c[k] = rumble ? bq(&e->hp[v], x) : x;
        }
        e->trimS[v] = t1;
        gate_process(&e->gt[v], c, n, gdb);
        if (guard > 0) fshift_process(&e->fs[v], c, n, guard, e->sr);
        double ms = sum / n;
        e->meter_ms[v] = ms > e->meter_ms[v] * decay ? ms : e->meter_ms[v] * decay;
        stf(&e->meter_db[v], (float)(10 * log10(e->meter_ms[v] + 1e-12)));
        sti(&e->gate_open[v], e->gt[v].g > 0.5);
    }

    // 2. Pitch shifting. A voice is shifted by the OTHER person's knob (solo: by your own).
    for (int v = 0; v < (solo ? 1 : 2); v++)
        shifter_process(&e->sh[v], e->clean[v], e->shifted[v], n, ldf(&e->semis[solo ? 0 : 1 - v]), grain);

    // 3. What each person hears.
    float s0 = e->selfS, s1 = s0 + (ldf(&e->self_level) - s0) * gsm;
    float o0 = e->otherS, o1 = o0 + (ldf(&e->other_level) - o0) * gsm;
    for (int x = 0; x < 2; x++) {
        float *m = e->mix[x];
        if (solo) {
            if (x == 0) for (int k = 0; k < n; k++) m[k] = e->shifted[0][k] * (s0 + (s1 - s0) * k / n);
            else memset(m, 0, sizeof(float) * n);
        } else {
            const float *self = both ? e->shifted[x] : e->clean[x];
            const float *other = e->shifted[1 - x];
            for (int k = 0; k < n; k++) {
                float fr = (float)k / n;
                m[k] = self[k] * (s0 + (s1 - s0) * fr) + other[k] * (o0 + (o1 - o0) * fr);
            }
        }
        // Howl brake (on the voices only, so the test beep never trips it).
        {
            brake *b = &e->br[x];
            if (!brake_on) { b->target = b->ceiling = 1; b->howl_windows = 0; b->hold = 0; }
            float g0 = b->smooth;
            for (int k = 0; k < n; k++) {
                float g = g0 + (b->target - g0) * (float)k / n;   // ramps to the new target over the block
                m[k] *= g;
                if (brake_on) brake_watch(b, m[k], e->sr);
            }
            b->smooth = b->target;
            stf(&e->brake_db[x], 20 * log10f(b->smooth));
        }
        // Test beep: 0.4 s, 660 Hz for A, 440 Hz for B.
        if (atomic_exchange_explicit(&e->beep_req[x], 0, memory_order_relaxed)) e->beep_left[x] = (int)(0.4 * e->sr);
        if (e->beep_left[x] > 0) {
            double f = x == 0 ? 660 : 440, total = 0.4 * e->sr;
            for (int k = 0; k < n && e->beep_left[x] > 0; k++, e->beep_left[x]--) {
                double pos = total - e->beep_left[x];
                double env = fmin(1, fmin(pos, e->beep_left[x]) / (0.02 * e->sr));
                m[k] += (float)(0.25 * env * sin(e->beep_phase[x]));
                e->beep_phase[x] += 2 * M_PI * f / e->sr;
            }
        }
        float b0 = e->boostS[x], b1 = b0 + (ldf(&e->boost[x]) - b0) * gsm;
        e->boostS[x] = b1;
        double pk = 0;
        for (int k = 0; k < n; k++) {
            m[k] = soft(m[k] * (b0 + (b1 - b0) * k / n));
            float a = fabsf(m[k]); if (a > pk) pk = a;
        }
        e->peak[x] = pk > e->peak[x] * decay ? pk : e->peak[x] * decay;
        stf(&e->out_peak[x], (float)e->peak[x]);
    }
    e->selfS = s1; e->otherS = o1;

    // 4. Route to output channels.
    for (int x = 0; x < 2; x++) {
        int l = ldi(&e->outL[x]), r = ldi(&e->outR[x]);
        if (l >= 0 && l < num_out && out[l]) for (int k = 0; k < n; k++) out[l][off + k] += e->mix[x][k];
        if (r >= 0 && r != l && r < num_out && out[r]) for (int k = 0; k < n; k++) out[r][off + k] += e->mix[x][k];
    }
}

void vs_process(vs_engine *e, const float *const *in, int num_in, float *const *out, int num_out, int frames) {
    for (int c = 0; c < num_out; c++) if (out[c]) memset(out[c], 0, sizeof(float) * frames);
    for (int off = 0; off < frames; off += BLOCK) {
        int n = frames - off < BLOCK ? frames - off : BLOCK;
        process_block(e, in, num_in, out, num_out, off, n);
    }
}
