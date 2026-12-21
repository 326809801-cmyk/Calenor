#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 启动页（R143）：视频页（背景视频 + 左上小字标 + 启动游戏胶囊 + 设置齿轮）
/// → 点击启动：全屏毛玻璃铺满 → 竖向毛玻璃扫描 → 液态玻璃名标 → 缓慢消散 → 退场。
@interface CLNLaunchController : UIViewController

/// 流程自己走完时回调，用来移除窗口
@property (nonatomic, copy, nullable) void (^onFinish)(void);
@property (nonatomic, readonly) BOOL isFinished;

/// 外部喂真实进度（0~1）；到 1 且已满最短停留时间就进入视频页
- (void)setProgress:(double)progress;

/// 阶段机硬超时：绕过进度/最短停留等所有条件，无条件从 Loading 推进到视频页（幂等）
- (void)forceEnterVideoPhase;

/// 当前是否已处于视频页（presenter 看门狗判定用）
- (BOOL)isInVideoPhase;

/// 立刻收场（外部调用或流程自然结束）
- (void)finish;

/// 退场前清理：停播放器、断定时器/动画/兜底手势，不触发 onFinish（供 presenter 拆窗口时调用）
- (void)clnPrepareTeardown;

/// 窗口命中判定：点在胶囊热区或兜底已解除拦截时返回 YES，其余位置返回 NO 让触控穿透到下层游戏
- (BOOL)clnShouldHandleTouchAtPoint:(CGPoint)point;

/// 窗口级兜底 tap 入口：相位为视频页且兜底已武装时，等价于点「启动游戏」（幂等）
- (void)handleFallbackTap;

/// 统一退场出口：带原因落日志，幂等；重复调用安全
- (void)exitToGameWithReason:(NSString *)reason;

/// 搭建失败时把原因直接显示在屏幕上（没有文件管理器时，这是唯一能看到的报错）
- (void)failWithMessage:(NSString *)message;

/// R64：兜底点击判定（设置齿轮/媒体浮窗/文件选择器内的点击不得触发启动游戏）
- (BOOL)shouldIgnoreFallbackTapAtPoint:(CGPoint)point;

@end

NS_ASSUME_NONNULL_END
