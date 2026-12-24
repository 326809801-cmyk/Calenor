// CalenorEasing.h — 缓动与矩阵插值（无状态工具层，可被 Calenor 其它特效复用）
//
// 规范：全项目动画统一走这里，禁止在业务代码里写“硬切”或自造曲线。
// 性能：纯函数、零分配；单次调用 < 10ns（A 系列小核），可在每帧热路径上安全使用。
#import <Foundation/Foundation.h>
#import <simd/simd.h>

NS_ASSUME_NONNULL_BEGIN

/// 三次缓出：入场/离场主用（起步快、收尾稳，视觉上不“砸”）
FOUNDATION_EXPORT float CalenorEaseOutCubic(float t);

/// 正弦缓动：呼吸/浮动用（首尾导数为 0，天然无跳变）
FOUNDATION_EXPORT float CalenorEaseSine(float t);

/// 矩阵线性插值（逐列插值，够用且比分解四元数便宜；仅用于同构矩阵的过渡）
FOUNDATION_EXPORT simd_float4x4 CalenorLerpMatrix(simd_float4x4 a, simd_float4x4 b, float t);

NS_ASSUME_NONNULL_END
