// CalenorOverlay.h — 悬浮窗基础设施：不透抢焦点的 UIWindow、HUD 长按拖动/双指缩放、标题栏拖动、CPS 查表色。
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// 当前前台 active windowScene（iOS13+，多 scene 下绑定用）。
UIWindowScene *_Nullable CalenorActiveWindowScene(void);
// v1.9.2.1 触控修复：清除 iOS26 系统挂在窗口上的穿越手势（插件窗自管穿透，该手势纯属多余层）
void CalenorNeuterWindowGates(UIWindow *window);
// 取屏幕 bounds（优先 window.scene.screen，回退 mainScreen）。
CGRect CalenorScreenBounds(UIWindow *_Nullable window);
// A5：HUD/悬浮控件可见区（前台 scene 坐标空间 + 安全区/状态栏，四边至少 8pt）；用于旋转后 clamp。
CGRect CalenorHUDVisibleBounds(UIView *_Nullable referenceView);
// v1.1.1-hotfix：统一识别“本插件自己的 window”（CalenorOverlayWindow 体系 + Calenor.m 的 FloatingBallWindow）。
// 用途：①mainAppWindow 找游戏主窗时排除插件窗，修复菜单关闭后 keyWindow 被误还给“即将隐藏的菜单自身”，
// 进而导致游戏登录界面输入/焦点异常；②CPS 统计时过滤点在本插件悬浮窗/面板上的触摸，避免误计。
BOOL CalenorIsPluginWindow(UIWindow *_Nullable window);
// 统一深色圆角面板（纯色无模糊；masksToBounds 仅用于裁剪，不与 layer.shadow 同用）。
UIView *CalenorCreatePanelView(CGRect frame, CGFloat radius);

#pragma mark - 悬浮 Window

@interface CalenorOverlayWindow : UIWindow
// frame 即窗口矩形：HUD/音乐窗用小矩形（窗外触摸系统自然透传给游戏）；菜单可用全屏。
// v1.9.0 断触修复：touchThrough=YES 的窗整窗触摸穿透（hitTest 恒 nil），多指游戏触摸零拦截；
// FPS/CPS 主 HUD 平时置 YES，编辑会话期间由管理器临时关回 NO 恢复拖动/缩放。默认 NO 不改变既有行为。
@property (nonatomic, assign) BOOL touchThrough;
+ (instancetype)overlayWithFrame:(CGRect)frame level:(UIWindowLevel)level;
- (void)show;  // 仅 hidden=NO，不 makeKey，避免抢走游戏键盘/焦点
- (void)hide;  // hidden=YES
// 给标题栏等“把手”加即时单指拖动（区别于 HUD 的长按 1s 拖动）；松手回调用于防抖存盘。
- (void)yx_addDragHandle:(UIView *)handle onEnded:(void (^_Nullable)(CGPoint center))onEnded;
@end

// v1.9.0 HUD 编辑会话「完成」按钮小窗（132×36 顶部居中；仅编辑期间存在，默认隐藏）。
@interface CalenorHUDDoneWindow : CalenorOverlayWindow
+ (instancetype)shared;
- (void)presentTitle:(NSString *)title onDone:(void (^)(void))onDone;
- (void)dismissDone;
@end

// r6 HUD 编辑路由窗：编辑会话期间的全屏触摸层（Alert+120，完成窗 +130 之下）。
// 手指落在屏幕任意位置都能拖动/双指缩放——拖的是「距离触摸起点最近的 HUD」，
// 解决小 HUD 窗难按住、边框透明看不到、编辑模式"不能拖不能缩"的问题。
// HUD 窗自身保持 touchThrough=YES，会话结束时拆除本窗、零常驻。
@interface CalenorHUDRouterWindow : CalenorOverlayWindow
+ (instancetype)shared;
- (void)beginSessionWithTargets:(NSArray<UIWindow *> *)targets; // 候选 HUD 窗（FPS/CPS）
- (void)endSession;
// R20：编辑会话自检快照（drag_ok/pinch_ok/in_targets/session_window_level/target_count）。
+ (NSDictionary<NSString *, id> *)hudEditSnapshot;
@end

#pragma mark - HUD 可拖动/缩放内容视图（FPS/CPS 用）

@interface CalenorDraggableHUDView : UIView <UIGestureRecognizerDelegate>
@property (nonatomic, assign) CGFloat currentScale;
@property (nonatomic, copy, nullable) void (^onMoveEnded)(CGPoint windowCenter);
@property (nonatomic, copy, nullable) void (^onScaleEnded)(CGFloat scale);
@property (nonatomic, copy, nullable) void (^onEditState)(BOOL editing);
@property (nonatomic, assign) BOOL immediateDrag; // v1.9.0：编辑会话即时拖动（不必长按 1 秒）
@property (nonatomic, assign) BOOL adjustEnabled; // 仅编辑会话允许拖动/捏合
- (void)finishEditingSession; // [修复-HUD] 强制取消活动手势、清边框、退出编辑态
- (void)clampWindowToVisibleArea; // A5：把 HUD 窗体中心钳回当前可见安全区
- (instancetype)initWithFrame:(CGRect)frame; // 默认缩放范围 0.7~2.2
- (instancetype)initWithFrame:(CGRect)frame minScale:(CGFloat)minScale maxScale:(CGFloat)maxScale NS_DESIGNATED_INITIALIZER;
- (nullable instancetype)initWithCoder:(NSCoder *)coder NS_UNAVAILABLE;
@end

#pragma mark - CPS 炫彩预计算表（48 色 HSV，避免每帧 HSV 运算）

@interface CalenorCPSColorTable : NSObject
+ (NSUInteger)indexForCPS:(CGFloat)cps; // cps/8 映射到 0..47
+ (UIColor *)colorForIndex:(NSUInteger)idx;
+ (UIColor *)colorForCPS:(CGFloat)cps;
@end

#pragma mark - 面板内轻量飘雪（仅主面板可见且开关开时运行；关闭即 invalidate，不全局常驻）

@interface CalenorSnowView : UIView
@property (nonatomic, assign) NSUInteger flakeCount; // 默认 28，内部夹到 0..40
- (void)start;  // 创建（仅一次）雪花层并以约 30fps 启动渲染循环；重复调用安全
- (void)stop;   // 立即 invalidate 渲染循环并注销前后台监听（CALayer 保留，无每帧开销）
- (void)relayout; // 父面板尺寸变化后重布雪花横向位置
@end

#pragma mark - v1.2.0 全屏视觉美化中心（全屏飘雪 + 全屏白色毛玻璃）
// 与 v1.1.0 挂在面板 card 内的 CalenorSnowView 不同：这里是独立 UIWindow，效果覆盖游戏画面；
// 两个 window 均重写 hitTest 整窗穿透（不拦任何游戏/面板触摸），且只 setHidden、绝不 makeKey，
// 严格保留 v1.0.4 以来“不抢 keyWindow、scene 绑定、全屏透明容器”的悬浮窗稳定底线。

// 十六进制颜色解析（兼容 "RRGGBB" 与 "#RRGGBB"；非法/空值回退白色，保证雪花始终可见）。
UIColor *CalenorColorFromHex(NSString *_Nullable hex);

@interface CalenorVisualFXCenter : NSObject
+ (instancetype)shared;

// App 启动/scene 首次就绪后按已存开关恢复；内部一次性标记 + scene 为空时短时重试，避免改 Calenor.m 启动链。
- (void)restoreFromConfigIfNeeded;

- (void)setSnowEnabled:(BOOL)on;      // 即时开关；NO 立即 invalidate 显示链路并移除 window（关闭后零常驻开销）
- (void)setBlurEnabled:(BOOL)on;      // 即时开关；NO 移除 UIVisualEffectView/window，停止合成
- (void)setSnowColorHex:(NSString *)hex; // 雪已开启时热更新颜色（仅重建一份共享柔边纹理并赋给现有 layer）
- (void)reloadSnowAppearance;            // v1.2.0-ui-preview：密度/方向变更后按新参数重建（仅雪已开启时生效）

// v1.9.0 面板飘雪：全屏（含打开的面板上方）柔光雪，独立于全屏飘雪的另一套开关。
// setMenuSnowEnabled: 写偏好（默认开）；setMenuSnowRunning: 雪随面板 show/dismiss 实际起停（面板关=雪停，无常驻雪窗）。
// 颜色/密度与全屏飘雪共用设置。
- (void)setMenuSnowEnabled:(BOOL)on;
- (void)setMenuSnowRunning:(BOOL)on;
// v1.9.1 游戏优先档：一键停全屏+面板飘雪（零合成），关闭按配置恢复
- (void)setGamePriority:(BOOL)on;

@end

NS_ASSUME_NONNULL_END
