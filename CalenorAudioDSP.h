// CalenorAudioDSP.h — [新增-AUDIO] 低开销本地音频处理（纯 C，可在音频实时线程调用）
#ifndef CalenorAudioDSP_h
#define CalenorAudioDSP_h
#include <stddef.h>
#include <stdint.h>

typedef enum {
    CalenorSoundPresetOriginal = 0,
    CalenorSoundPresetClearVoice = 1,
    CalenorSoundPresetSurround360 = 2,
} CalenorSoundPreset;

typedef enum {
    CalenorSpatialEnvironmentDry = 0,
    CalenorSpatialEnvironmentCave = 1,
    CalenorSpatialEnvironmentUnderwater = 2,
    CalenorSpatialEnvironmentMixed = 3,
} CalenorSpatialEnvironment;

typedef struct CalenorAudioDSPState CalenorAudioDSPState;

CalenorAudioDSPState *CalenorAudioDSPCreate(double sampleRate, uint32_t channels);
void CalenorAudioDSPDestroy(CalenorAudioDSPState *state);
// 主线程写配置；仅写标量，音频线程在下一 buffer 一次性读取并更新滤波器。
void CalenorAudioDSPConfigure(CalenorAudioDSPState *state, CalenorSoundPreset preset,
                         int spatialEnabled, CalenorSpatialEnvironment environment, float strength);
// nonInterleaved[c] 为每通道 float PCM。全原声且空间关闭时直接返回，不进入样本循环。
void CalenorAudioDSPProcess(CalenorAudioDSPState *state, float **nonInterleaved, size_t frameCount);

#endif
