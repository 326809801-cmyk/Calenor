// CalenorAudioDSP.m — [新增-AUDIO] 清澈人声 / 360°立体声环绕 / 洞穴混响 / 水下低通
// 无 ObjC 对象、无音频线程锁、无每次回调内存分配；全部效果关闭时零逐样本 DSP。
#include "CalenorAudioDSP.h"
#include <stdatomic.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif
#define Calenor_MAX_CHANNELS 8
#define Calenor_COMBS 4
#define Calenor_ALLPASS 2

typedef struct {
    double b0, b1, b2, a1, a2;
    double z1[Calenor_MAX_CHANNELS], z2[Calenor_MAX_CHANNELS];
} CalenorBiquad;

struct CalenorAudioDSPState {
    double sampleRate;
    uint32_t channels;
    _Atomic int32_t requestedPreset;
    _Atomic int32_t requestedSpatial;
    _Atomic int32_t requestedEnvironment;
    _Atomic float requestedStrength;
    int32_t appliedPreset;
    int32_t appliedSpatial;
    int32_t appliedEnvironment;
    float appliedStrength;
    float fadeGain;
    CalenorBiquad highPass;
    CalenorBiquad presence;
    CalenorBiquad lowPass;
    float *comb[Calenor_COMBS][2];
    size_t combLen[Calenor_COMBS];
    size_t combIndex[Calenor_COMBS][2]; // [修复-AUDIO] 左右声道各自的时间位置
    float combLP[Calenor_COMBS][2];
    float *allpass[Calenor_ALLPASS][2];
    size_t allpassLen[Calenor_ALLPASS];
    size_t allpassIndex[Calenor_ALLPASS][2];
    float *early[2];
    size_t earlyLen;
    size_t earlyIndex;
};

static void CalenorBiquadReset(CalenorBiquad *f) {
    memset(f->z1, 0, sizeof(f->z1));
    memset(f->z2, 0, sizeof(f->z2));
}

static void CalenorBiquadHighPass(CalenorBiquad *f, double sr, double freq, double q) {
    double w = 2.0 * M_PI * freq / sr, cs = cos(w), sn = sin(w), alpha = sn / (2.0 * q);
    double a0 = 1.0 + alpha;
    f->b0 = (1.0 + cs) * 0.5 / a0; f->b1 = -(1.0 + cs) / a0; f->b2 = f->b0;
    f->a1 = -2.0 * cs / a0; f->a2 = (1.0 - alpha) / a0;
    CalenorBiquadReset(f);
}

static void CalenorBiquadPeak(CalenorBiquad *f, double sr, double freq, double q, double gainDB) {
    double A = pow(10.0, gainDB / 40.0), w = 2.0 * M_PI * freq / sr;
    double cs = cos(w), sn = sin(w), alpha = sn / (2.0 * q), a0 = 1.0 + alpha / A;
    f->b0 = (1.0 + alpha * A) / a0; f->b1 = (-2.0 * cs) / a0; f->b2 = (1.0 - alpha * A) / a0;
    f->a1 = f->b1; f->a2 = (1.0 - alpha / A) / a0;
    CalenorBiquadReset(f);
}

static void CalenorBiquadLowPass(CalenorBiquad *f, double sr, double freq, double q) {
    double w = 2.0 * M_PI * freq / sr, cs = cos(w), sn = sin(w), alpha = sn / (2.0 * q);
    double a0 = 1.0 + alpha;
    f->b0 = (1.0 - cs) * 0.5 / a0; f->b1 = (1.0 - cs) / a0; f->b2 = f->b0;
    f->a1 = -2.0 * cs / a0; f->a2 = (1.0 - alpha) / a0;
    CalenorBiquadReset(f);
}

static inline float CalenorBiquadRun(CalenorBiquad *f, uint32_t c, float input) {
    double x = input;
    double y = f->b0 * x + f->z1[c];
    f->z1[c] = f->b1 * x - f->a1 * y + f->z2[c] + 1e-20;
    f->z2[c] = f->b2 * x - f->a2 * y;
    return (float)y;
}

static float *CalenorFloatBuffer(size_t count) {
    return (float *)calloc(count, sizeof(float));
}

CalenorAudioDSPState *CalenorAudioDSPCreate(double sampleRate, uint32_t channels) {
    if (sampleRate < 8000.0 || sampleRate > 192000.0 || channels == 0 || channels > Calenor_MAX_CHANNELS) return NULL;
    CalenorAudioDSPState *s = (CalenorAudioDSPState *)calloc(1, sizeof(*s));
    if (!s) return NULL;
    s->sampleRate = sampleRate;
    s->channels = channels;
    const double combMS[Calenor_COMBS] = {29.7, 37.1, 41.1, 43.7};
    const double apMS[Calenor_ALLPASS] = {5.0, 1.7};
    for (int i = 0; i < Calenor_COMBS; i++) {
        s->combLen[i] = (size_t)(sampleRate * combMS[i] / 1000.0) + 1;
        for (int c = 0; c < 2; c++) {
            s->comb[i][c] = CalenorFloatBuffer(s->combLen[i]);
            if (!s->comb[i][c]) { CalenorAudioDSPDestroy(s); return NULL; }
        }
    }
    for (int i = 0; i < Calenor_ALLPASS; i++) {
        s->allpassLen[i] = (size_t)(sampleRate * apMS[i] / 1000.0) + 1;
        for (int c = 0; c < 2; c++) {
            s->allpass[i][c] = CalenorFloatBuffer(s->allpassLen[i]);
            if (!s->allpass[i][c]) { CalenorAudioDSPDestroy(s); return NULL; }
        }
    }
    s->earlyLen = (size_t)(sampleRate * 0.025) + 1;
    for (int c = 0; c < 2; c++) {
        s->early[c] = CalenorFloatBuffer(s->earlyLen);
        if (!s->early[c]) { CalenorAudioDSPDestroy(s); return NULL; }
    }
    CalenorBiquadHighPass(&s->highPass, sampleRate, 85.0, 0.72);
    CalenorBiquadPeak(&s->presence, sampleRate, 2800.0, 0.85, 2.8);
    CalenorBiquadLowPass(&s->lowPass, sampleRate, 1250.0, 0.70);
    return s;
}

void CalenorAudioDSPDestroy(CalenorAudioDSPState *s) {
    if (!s) return;
    for (int i = 0; i < Calenor_COMBS; i++) { free(s->comb[i][0]); free(s->comb[i][1]); }
    for (int i = 0; i < Calenor_ALLPASS; i++) { free(s->allpass[i][0]); free(s->allpass[i][1]); }
    free(s->early[0]); free(s->early[1]);
    free(s);
}

void CalenorAudioDSPConfigure(CalenorAudioDSPState *s, CalenorSoundPreset preset,
                         int spatialEnabled, CalenorSpatialEnvironment environment, float strength) {
    if (!s) return;
    if (preset < CalenorSoundPresetOriginal || preset > CalenorSoundPresetSurround360) preset = CalenorSoundPresetOriginal;
    if (environment < CalenorSpatialEnvironmentDry || environment > CalenorSpatialEnvironmentMixed) environment = CalenorSpatialEnvironmentDry;
    atomic_store_explicit(&s->requestedPreset, preset, memory_order_relaxed);
    atomic_store_explicit(&s->requestedSpatial, !!spatialEnabled, memory_order_relaxed);
    atomic_store_explicit(&s->requestedEnvironment, environment, memory_order_relaxed);
    atomic_store_explicit(&s->requestedStrength, fmaxf(0.0f, fminf(1.0f, strength)), memory_order_release);
}

static inline float CalenorReverb(CalenorAudioDSPState *s, int c, float input, float feedback) {
    float wet = 0.0f;
    for (int i = 0; i < Calenor_COMBS; i++) {
        size_t idx = s->combIndex[i][c];
        float out = s->comb[i][c][idx];
        s->combLP[i][c] = out * 0.72f + s->combLP[i][c] * 0.28f;
        s->comb[i][c][idx] = input + s->combLP[i][c] * feedback;
        s->combIndex[i][c] = (idx + 1 == s->combLen[i]) ? 0 : idx + 1;
        wet += out * 0.25f;
    }
    for (int i = 0; i < Calenor_ALLPASS; i++) {
        size_t idx = s->allpassIndex[i][c];
        float buffered = s->allpass[i][c][idx];
        float out = -wet + buffered;
        s->allpass[i][c][idx] = wet + buffered * 0.5f;
        s->allpassIndex[i][c] = (idx + 1 == s->allpassLen[i]) ? 0 : idx + 1;
        wet = out;
    }
    return wet;
}

void CalenorAudioDSPProcess(CalenorAudioDSPState *s, float **pcm, size_t frames) {
    if (!s || !pcm || frames == 0) return;
    int preset = atomic_load_explicit(&s->requestedPreset, memory_order_relaxed);
    int spatial = atomic_load_explicit(&s->requestedSpatial, memory_order_relaxed);
    int environment = atomic_load_explicit(&s->requestedEnvironment, memory_order_relaxed);
    float strength = atomic_load_explicit(&s->requestedStrength, memory_order_acquire);
    if (!spatial) environment = CalenorSpatialEnvironmentDry;
    if (preset == CalenorSoundPresetOriginal && !spatial) return; // [性能] 仅原声且空间关闭时逐位直出

    if (preset != s->appliedPreset || spatial != s->appliedSpatial ||
        environment != s->appliedEnvironment || fabsf(strength - s->appliedStrength) > 0.001f) {
        if (environment == CalenorSpatialEnvironmentUnderwater || environment == CalenorSpatialEnvironmentMixed)
            CalenorBiquadLowPass(&s->lowPass, s->sampleRate, 900.0 + 650.0 * (1.0 - strength), 0.70);
        s->appliedPreset = preset; s->appliedSpatial = spatial;
        s->appliedEnvironment = environment; s->appliedStrength = strength;
    }

    size_t earlyDelay = (size_t)(s->sampleRate * 0.009);
    float surround = (preset == CalenorSoundPresetSurround360) ? 1.0f : 0.0f;
    float targetFade = (environment == CalenorSpatialEnvironmentDry) ? 0.0f : 1.0f;
    float fadeStep = frames > 0 ? 1.0f / (0.30f * (float)s->sampleRate / (float)frames) : 1.0f;
    if (s->fadeGain < targetFade) s->fadeGain = fminf(targetFade, s->fadeGain + fadeStep);
    else if (s->fadeGain > targetFade) s->fadeGain = fmaxf(targetFade, s->fadeGain - fadeStep);
    float fade = s->fadeGain;
    float caveWet = 0.0f;
    if (environment == CalenorSpatialEnvironmentCave) caveWet = 0.28f * strength;
    else if (environment == CalenorSpatialEnvironmentMixed) caveWet = 0.28f * strength * 0.50f;
    float waterWet = (environment == CalenorSpatialEnvironmentUnderwater) ? 0.12f * strength : 0.0f;
    caveWet *= fade;
    waterWet *= fade;

    for (size_t i = 0; i < frames; i++) {
        for (uint32_t c = 0; c < s->channels; c++) {
            if (!pcm[c]) continue;
            float x = pcm[c][i];
            if (preset == CalenorSoundPresetClearVoice) {
                x = CalenorBiquadRun(&s->highPass, c, x);
                x = CalenorBiquadRun(&s->presence, c, x);
            }
            pcm[c][i] = x;
        }
        if (s->channels < 2 || !pcm[0] || !pcm[1]) continue;
        float l = pcm[0][i], r = pcm[1][i];
        if (surround > 0.0f) {
            float mid = (l + r) * 0.5f;
            float side = (l - r) * 0.5f;
            size_t idx = s->earlyIndex;
            float delayedL = s->early[0][idx];
            float delayedR = s->early[1][idx];
            s->early[0][idx] = side;
            s->early[1][idx] = side;
            float wide = side * 1.36f;
            l = mid + wide + delayedL * 0.16f;
            r = mid - wide - delayedR * 0.16f;
            s->earlyIndex = (idx + 1 >= earlyDelay) ? 0 : idx + 1;
        }
        if (caveWet > 0.0f || waterWet > 0.0f) {
            float feedback = caveWet > 0.0f ? 0.74f : 0.58f;
            float mono = (l + r) * 0.5f;
            float wetL = CalenorReverb(s, 0, mono, feedback);
            float wetR = CalenorReverb(s, 1, mono * 0.97f, feedback);
            float wet = caveWet > 0.0f ? caveWet : waterWet;
            l = l * (1.0f - wet * 0.42f) + wetL * wet;
            r = r * (1.0f - wet * 0.42f) + wetR * wet;
        }
        if ((environment == CalenorSpatialEnvironmentUnderwater || environment == CalenorSpatialEnvironmentMixed) && fade > 0.0f) {
            float lIn = l, rIn = r;
            l = lIn * (1.0f - fade) + CalenorBiquadRun(&s->lowPass, 0, lIn) * fade;
            r = rIn * (1.0f - fade) + CalenorBiquadRun(&s->lowPass, 1, rIn) * fade;
        }
        // [修复-AUDIO] 仅越界时钳制，避免效果叠加后爆音；不在原声路径运行 limiter。
        pcm[0][i] = fmaxf(-1.0f, fminf(1.0f, l));
        pcm[1][i] = fmaxf(-1.0f, fminf(1.0f, r));
    }
}
