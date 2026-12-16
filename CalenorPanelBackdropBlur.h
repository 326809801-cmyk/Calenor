// CalenorPanelBackdropBlur.h — R27 追加1：面板背后全局背景轻模糊（快照方案，教科书级性能开销控制）。
//
// 【为什么不用实时模糊】
//   全屏 UIVisualEffectView / UIGlassEffect 直接盖在游戏上，会让游戏每一帧都对
//   2732×2048 做一次高斯模糊，必然掉帧。本模块严格禁止该路径。
//
// 【正确路径】
//   面板打开前对宿主游戏窗口做「一次」快照 → 降采样到 1/4 → 后台线程 vImage 三次 box blur
//   （近似高斯）→ 结果作为静态 UIImageView 垫在面板下面，alpha 0.2s 淡入 → 面板关闭立刻摘除。
//   开面板之后每帧开销 = 一张静态贴图的合成（近乎为零），游戏 HUD 的 FPS 数字不会掉。
//
// 【10 条性能手段的落点（均在 .m 内带注释标注 [P1]~[P10]）】
//   P1 先降采样再模糊（1/4 面积 = 16 倍提速，且放大回原尺寸由 GPU 采样，观感无差别）
//   P2 vImage 三次 box blur 近似高斯，不用 CIGaussianBlur（不建 CIContext）
//   P3 全程 DISPATCH_QUEUE_PRIORITY_USER_INITIATED 后台队列，主线程只做「加一个 UIImageView」
//   P4 vImage 缓冲区一次性预分配并复用，运行时零 malloc/free
//   P5 结果 NSCache（屏幕尺寸 + 模糊半径为 key，附源图校验和防陈旧）；内存告警清缓存
//   P6 懒加载即用即弃；generation token 丢弃过期结果，关闭后不留后台任务尾巴
//   P7 承载层不用 cornerRadius + masksToBounds（避免大图离屏 pass）
//   P8 CATransaction 禁用隐式动画包裹所有 frame/bounds 变更；淡入只用一次 0.2s CABasicAnimation
//   P9 快照在面板加进窗口「之前」截，保证快照里只有游戏画面、没有面板本身
//   P10 @try/@catch 异常捕获 + 50ms 超时保护：路径全程异步，不卡面板打开；超时不挂背景图，
//       真结果稍后到达且 generation 仍有效时补上。空/纯色快照（GL/Metal 未被层级快照取到）不上屏、不入缓存。

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface CalenorPanelBackdropBlur : NSObject

/// 配置闸门：ui 开关 panel_backdrop_blur_on（默认 YES，中档）。关掉时整条链路零开销（直接 return）。
+ (BOOL)isEnabled;

/// 当前模糊档位（0=轻 / 1=中），对应 box 半径 3 / 8，核宽 7 / 17。
+ (NSInteger)tier;

/// 面板打开「之前」调用。host = 游戏宿主窗口。
/// 完成回调在主线程。img 为 nil 表示本次放弃（开关关 / 快照失败 / generation 被丢弃）。
/// @param generation 本次快照的 token，回调时若已被 invalidate 则 img 传 nil。
+ (void)captureFromHostWindow:(nullable UIWindow *)host
                      completion:(void (^)(UIImage *_Nullable img, NSUInteger generation))completion;

/// 面板关闭时调用：立刻作废所有在途任务与已交付的视图（generation 自增）。可重复调用。
+ (void)invalidate;

/// 收到 UIApplicationDidReceiveMemoryWarning 时清空缓存。
+ (void)purgeCache;

@end

NS_ASSUME_NONNULL_END
