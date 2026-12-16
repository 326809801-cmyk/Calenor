// CalenorEasing.m — 纯函数实现（无状态、无全局变量）
#import "CalenorEasing.h"
#import <math.h>

float CalenorEaseOutCubic(float t) {
    if (t <= 0.0f) return 0.0f;
    if (t >= 1.0f) return 1.0f;
    float u = 1.0f - t;
    return 1.0f - u * u * u;
}

float CalenorEaseSine(float t) {
    if (t <= 0.0f) return 0.0f;
    if (t >= 1.0f) return 1.0f;
    return (float)sin((double)t * M_PI_2);
}

simd_float4x4 CalenorLerpMatrix(simd_float4x4 a, simd_float4x4 b, float t) {
    if (t <= 0.0f) return a;
    if (t >= 1.0f) return b;
    simd_float4x4 o;
    for (int i = 0; i < 4; i++) {
        o.columns[i] = a.columns[i] * (1.0f - t) + b.columns[i] * t;
    }
    return o;
}
