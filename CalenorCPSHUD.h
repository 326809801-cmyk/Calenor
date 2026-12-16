// CalenorCPSHUD.h — 局内 CPS 透明悬浮窗（左/右键独立统计，竖杠分隔，背景全透明）。
// 采集方式：首次开启时旁路替换 UIApplication sendEvent:（仅输入事件，非每帧渲染 hook）；
// 关闭后 hook 桩仅做一次布尔判断即调用原实现，timer 停止、窗口隐藏。
#import <Foundation/Foundation.h>

@class UIEvent;
@class UIWindow; // r6：editSessionWindow 返回类型（仅前置声明，不引 UIKit）

NS_ASSUME_NONNULL_BEGIN

@interface CalenorCPSHUDManager : NSObject
+ (instancetype)shared;

// v1.6.0-lyrics3d：拖动观测（3D 歌词惯性阻尼数据源）。
// 复用既有 sendEvent 旁路桩：CPS 未开时也仅透传原实现，观测期间多一次遍历，开销可忽略；
// 不新增任何全屏触摸层/手势，符合 A2.1「取自插件已有手势数据」与 A6.1。
// delta = 单指本次 Moved 的位移（pt，游戏画面坐标系），回调在主线程事件流内。
// 回调块被强引用；传 nil 移除。同一时间仅一个观察者（歌词引擎独占，足够）。
+ (void)yx_ensureTouchTapInstalled;
+ (void)yx_setDragObserver:(nullable void (^)(CGPoint delta))observer;
+ (void)yx_broadcastDragIfNeeded:(nullable UIEvent *)event; // 内部：供 C 桩调用（声明供编译期可见）
// -41 R12：首个 UITouchPhaseBegan 观察者（卡A 登录点击触发用，复用同一 sendEvent 旁路，不新增 hook 面）。
// location=触点屏幕坐标，timestamp=桩内 CACurrentMediaTime；回调在主线程事件流内、原 IMP 下发之后；
// 回调块强引用，传 nil 移除；不拦截、不改动事件顺序。触点落在本插件窗口上的已在桩内过滤。
+ (void)yx_setBeganObserver:(nullable void (^)(CGPoint location, NSTimeInterval timestamp))observer;

- (void)setEnabled:(BOOL)enabled;
- (BOOL)isEnabled;
- (void)refreshFromConfig; // 缩放/颜色模式变更后应用
- (void)hideAll;           // 完全禁用：停 timer/采集并隐藏，保留用户 cps_enabled 偏好
- (void)startEditing;      // v1.9.0：主 HUD 编辑会话（平时整窗穿透，编辑期可拖动/缩放）
- (void)endEditing;        // 结束编辑会话，回到穿透
- (void)applyPositionOnEnable; // r6：「恢复 HUD 默认位置」开关需要：按配置/默认布局立即重摆位置
- (UIWindow *)editSessionWindow; // r6：HUD 编辑路由窗用——返回本管理器主窗（用于最近目标判定）

// v1.8.0 检测浮标（替代旧两步热区校准）：
// 两个浮标（攻击=左键 / 放置=右键），拖到游戏内对应虚拟键上，触点落入浮标区域即计数；
// 透明度可拉到 0（隐形仍计数）；大小双指缩放；位置/大小归一化持久化。
- (void)refreshProbesFromConfig;   // 开关/透明度/默认恢复后刷新浮标窗
- (void)startProbeEditing;         // 进入浮标调整模式（浮标可拖动/双指缩放，暂停计数）
- (void)resetProbesToDefault;      // 浮标位置/大小恢复默认
@end

NS_ASSUME_NONNULL_END
