
// CalenorLyricManager.h — 逻辑控制层
//
// 时间 → 当前句入场、上一句离场、呼吸相位。渲染层不参与行切换。
// 不做：任何渲染、任何 GPU 资源、任何 UI。
//
#import <Foundation/Foundation.h>
#import "CalenorWorldLyricsModel.h"

NS_ASSUME_NONNULL_BEGIN

/// 每帧产出的状态（纯 POD，跨层传递不产生对象）
typedef struct {
    float appear;     // 当前句入场 0..1（easeOutCubic）
    float prevFade;   // 上一句离场 1..0（easeSine 反向）
    float breath;     // 连续的 0..1 呼吸相位
} CalenorLyricFrameState;

@interface CalenorLyricManager : NSObject

@property (nonatomic, readonly) CalenorWorldLyricsModel *model;

/// 入场/离场时长（秒），由配置注入，不写死
@property (nonatomic, assign) double enterDuration;
@property (nonatomic, assign) double exitDuration;

/// 呼吸周期（秒）；0 = 关闭
@property (nonatomic, assign) double breathPeriod;

- (instancetype)initWithCapacity:(NSUInteger)capacity;

/// 换句入口（低频）：文本 + 当前 host time
- (void)pushText:(nullable NSString *)text atHostTime:(double)now;

/// 每帧调用（高频）：返回本帧状态并推进内部相位
- (CalenorLyricFrameState)tickAtHostTime:(double)now;

/// 停播/跳转：清空两句（不要把旧曲目带入新状态）
- (void)stop;

@end

NS_ASSUME_NONNULL_END

