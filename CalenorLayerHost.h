// CalenorLayerHost.h — r7 共享透明承载窗（lyr2 / lyr3 同层合并）
// 背景：2D 歌词(CalenorChatLyrics) 与 3D 歌词(CalenorWorldLyrics，r24 起) 此前各自创建一个全屏透明 UIWindow，
// 两者 windowLevel 完全相同（UIWindowLevelStatusBar + 15.0）。两个同层全屏窗意味着
// 合成器每帧要多遍历/多提交一棵完整图层树，且多一条 UIWindow 事件路由与系统穿越手势链。
// 本类把同层歌词合并到唯一一个穿透窗内：谁后 attach 谁在上，保持与旧实现
//（后创建的窗在上）一致的叠放语义；两个引擎的视图、动画、坐标与交互完全不变。
// 生命周期：attach 幂等；detach 后窗口保留但 hidden（零合成），收到内存警告或
// 空置超时后彻底释放。绝不 makeKey，hitTest 恒 nil。
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// R46：承载窗根视图完成布局（旋转/分屏/scene 尺寸变化）时在主线程广播，供 2D 歌词在不依赖播放推送的情况下重排。
FOUNDATION_EXPORT NSNotificationName const CalenorLayerHostDidLayoutNotification;

@interface CalenorLayerHostWindow : UIWindow
@end

@interface CalenorLayerHost : NSObject
+ (instancetype)shared;

// 把一个视图挂到共享承载窗（自动显示窗口、置于最上层）。重复 attach 安全。
- (void)attachView:(UIView *)view;
// 从共享窗移除该视图；无视图挂载时窗口隐藏（保留实例，下一次 attach 直接复用）。
- (void)detachView:(UIView *)view;
// 当前是否还有视图挂在共享窗上。
- (BOOL)hasAttachedViews;
// 彻底释放承载窗（仅在无视图挂载时生效；内存警告时调用）。
- (void)releaseIfEmpty;
@end

NS_ASSUME_NONNULL_END
