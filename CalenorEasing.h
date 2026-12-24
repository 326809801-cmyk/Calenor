// CalenorEasing.h — 缓动与矩阵插值（无状态工具层，可被 Calenor 其它特效复用）
#import <Foundation/Foundation.h>
#import <simd/simd.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT float CalenorEaseOutCubic(float t);
FOUNDATION_EXPORT float CalenorEaseSine(float t);
FOUNDATION_EXPORT simd_float4x4 CalenorLerpMatrix(simd_float4x4 a, simd_float4x4 b, float t);

NS_ASSUME_NONNULL_END
