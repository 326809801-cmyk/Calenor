// CalenorOverlay.m
#import "CalenorMod.h"
#import "CalenorOverlay.h"
#import "CalenorConfig.h" // v1.2.0 全屏特效中心读取/持久化 fx_* 配置
#import "CalenorTheme.h"   // v1.9.0：CalenorHUDDoneWindow 完成按钮配色
#import "CalenorLayerHost.h"
#import "CalenorTouchDiag.h"

UIWindowScene *CalenorActiveWindowScene(void) {
    if (@available(iOS 13.0, *)) {
        if (![[UIApplication sharedApplication] respondsToSelector:@selector(connectedScenes)]) return nil;
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if ([scene isKindOfClass:[UIWindowScene class]] &&
                scene.activationState == UISceneActivationStateForegroundActive) {
                return (UIWindowScene *)scene;
            }
        }
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if ([scene isKindOfClass:[UIWindowScene class]]) return (UIWindowScene *)scene;
        }
    }
    return nil;
}

// v1.9.2.1 触控修复：iOS 26 给每个 UIWindow 挂系统级 _UIPassthroughGateGestureRecognizer
// （用户 v1.8.0 真机诊断已证实，其 delaysBegan/cancelsTouches 会延迟甚至吞掉穿透窗上的点击，
//  是多指断触、快速连点失效的主要嫌疑）。插件全部窗口都自管 hitTest 穿透，该手势纯属多余层——禁用并移除。
void CalenorNeuterWindowGates(UIWindow *window) {
    if (!window) return;
    for (UIGestureRecognizer *g in [window.gestureRecognizers copy]) {
        NSString *cn = NSStringFromClass([g class]);
        if ([cn rangeOfString:@"Gate"].location != NSNotFound ||
            [cn rangeOfString:@"Passthrough"].location != NSNotFound) {
            g.delaysTouchesBegan = NO;
            g.delaysTouchesEnded = NO;
            g.cancelsTouchesInView = NO;
            @try { [window removeGestureRecognizer:g]; } @catch (__unused NSException *e) {}
        }
    }
}

CGRect CalenorScreenBounds(UIWindow *window) {
    // R10/N1: 横屏/分屏优先使用窗口自身或 scene 坐标空间 bounds；固定 screen.bounds 在窗口窄化时会产生陈旧宽高。
    if (window && window.bounds.size.width > 1.0 && window.bounds.size.height > 1.0) {
        return window.bounds;
    }
    if (@available(iOS 13.0, *)) {
        UIWindowScene *scene = window.windowScene ?: CalenorActiveWindowScene();
        if (scene) {
            if ([scene respondsToSelector:@selector(coordinateSpace)]) {
                id<UICoordinateSpace> cs = [scene valueForKey:@"coordinateSpace"];
                if (cs && cs.bounds.size.width > 1.0 && cs.bounds.size.height > 1.0) return cs.bounds;
            }
            return scene.screen.bounds;
        }
    }
    return [UIScreen mainScreen].bounds;
}

CGRect CalenorHUDVisibleBounds(UIView *referenceView) {
    UIWindow *window = referenceView.window;
    UIWindowScene *scene = nil;
    CGRect bounds = CGRectZero;
    if (@available(iOS 13.0, *)) {
        scene = window.windowScene ?: CalenorActiveWindowScene();
        if (scene) {
            if ([scene respondsToSelector:@selector(coordinateSpace)]) {
                id<UICoordinateSpace> cs = [scene valueForKey:@"coordinateSpace"];
                if (cs && cs.bounds.size.width > 1.0 && cs.bounds.size.height > 1.0) bounds = cs.bounds;
            }
            if (bounds.size.width <= 1.0 || bounds.size.height <= 1.0) bounds = scene.screen.bounds;
        }
    }
    if (bounds.size.width <= 1.0 || bounds.size.height <= 1.0) bounds = [UIScreen mainScreen].bounds;
    UIEdgeInsets safe = UIEdgeInsetsZero;
    if (@available(iOS 11.0, *)) {
        UIWindow *key = nil;
        if (@available(iOS 13.0, *)) {
            if (scene) {
                for (UIWindow *w in scene.windows) {
                    if (!w || w.hidden) continue;
                    if (w.isKeyWindow) { key = w; break; }
                    if (!key && w.bounds.size.width >= bounds.size.width - 2.0 &&
                        w.bounds.size.height >= bounds.size.height - 2.0) key = w;
                }
                CGFloat sb = scene.statusBarManager.statusBarFrame.size.height;
                if (sb > 1.0 && sb < 90.0) safe.top = MAX(safe.top, sb);
            }
        }
        if (key) {
            UIEdgeInsets ks = key.safeAreaInsets;
            safe.left = MAX(safe.left, ks.left);
            safe.right = MAX(safe.right, ks.right);
            safe.bottom = MAX(safe.bottom, ks.bottom);
            safe.top = MAX(safe.top, ks.top);
        }
    }
    safe.top = MAX(safe.top, 8.0);
    safe.left = MAX(safe.left, 8.0);
    safe.right = MAX(safe.right, 8.0);
    safe.bottom = MAX(safe.bottom, 8.0);
    return UIEdgeInsetsInsetRect(bounds, safe);
}

// v1.1.1-hotfix：插件窗统一识别。CalenorOverlayWindow 体系覆盖菜单/FPS/CPS 等；FloatingBallWindow 定义在
// Calenor.m 且直接继承 UIWindow，这里用类名字符串识别，避免 CalenorOverlay 反向 import Calenor。
BOOL CalenorIsPluginWindow(UIWindow *window) {
    if (![window isKindOfClass:[UIWindow class]]) return NO;
    if ([window isKindOfClass:[CalenorOverlayWindow class]]) return YES;
    if ([window isKindOfClass:[CalenorLayerHostWindow class]]) return YES;
    NSString *cn = NSStringFromClass([window class]);
    if ([cn isEqualToString:CLN_RUNTIME_CLASS(FloatingBallWindow)]) return YES;
    // R154：雾团/隐身显形/启动页/灵动岛/欢迎窗/黑胶窗/飘雪窗等新窗口统一按插件前缀识别，
    // 避免 mainAppWindow / 灵动岛宿主查找把插件特效窗误当成游戏主窗。
    if ([cn hasPrefix:CLN_PRIVATE_CLASS_PREFIX] || [cn hasPrefix:@"CLN"] || [cn hasPrefix:CLN_PRIVATE_BALL_PREFIX]) return YES;
    return NO;
}

UIView *CalenorCreatePanelView(CGRect frame, CGFloat radius) {
    UIView *panel = [[UIView alloc] initWithFrame:frame];
    panel.backgroundColor = CalenorPanelBackgroundColor();
    panel.layer.cornerRadius = radius;
    // v1.1.0：iOS13+ 连续曲率圆角（接近原生 App 观感）；运行时判断，旧系统回退默认圆形曲率。
    if ([panel.layer respondsToSelector:@selector(setCornerCurve:)]) {
        panel.layer.cornerCurve = kCACornerCurveContinuous;
    }
    panel.layer.borderWidth = 0.5;
    panel.layer.borderColor = CalenorPanelBorderColor().CGColor;
    // 仅用于把列表/子视图裁剪进圆角；本面板不设置 layer.shadow，避免 masksToBounds+shadow 离屏渲染。
    panel.layer.masksToBounds = YES;
    return panel;
}

#pragma mark - 标题栏拖动助手（gesture 的 target 对该对象为弱引用，需由 window 强持有）

@interface CalenorWindowDragger : NSObject <UIGestureRecognizerDelegate>
@property (nonatomic, weak) UIWindow *window;
@property (nonatomic, weak) UIView *handle;
@property (nonatomic, assign) CGPoint startCenter;
@property (nonatomic, copy, nullable) void (^onEnded)(CGPoint center);
- (instancetype)initWithWindow:(UIWindow *)window handle:(UIView *)handle onEnded:(void (^_Nullable)(CGPoint))onEnded;
@end

@implementation CalenorWindowDragger

- (instancetype)initWithWindow:(UIWindow *)window handle:(UIView *)handle onEnded:(void (^)(CGPoint))onEnded {
    self = [super init];
    if (self) {
        _window = window;
        _handle = handle;
        _onEnded = [onEnded copy];
        handle.userInteractionEnabled = YES;
        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPan:)];
        pan.maximumNumberOfTouches = 1;
        pan.delegate = self;
        pan.delaysTouchesBegan = NO;
        pan.delaysTouchesEnded = NO;
        pan.cancelsTouchesInView = NO;
        [handle addGestureRecognizer:pan];
    }
    return self;
}

- (void)onPan:(UIPanGestureRecognizer *)gesture {
    UIWindow *window = self.window;
    if (!window) return;
    if (gesture.state == UIGestureRecognizerStateBegan) {
        _startCenter = window.center;
    } else if (gesture.state == UIGestureRecognizerStateChanged) {
        CGPoint t = [gesture translationInView:window];
        CGPoint c = CGPointMake(_startCenter.x + t.x, _startCenter.y + t.y);
        UIView *ref = window.rootViewController.view ?: self.handle;
        CGRect b = CalenorHUDVisibleBounds(ref);
        CGFloat hw = window.bounds.size.width / 2.0;
        CGFloat hh = window.bounds.size.height / 2.0;
        CGFloat minX = CGRectGetMinX(b) + hw, maxX = CGRectGetMaxX(b) - hw;
        CGFloat minY = CGRectGetMinY(b) + hh, maxY = CGRectGetMaxY(b) - hh;
        if (minX > maxX) minX = maxX = CGRectGetMidX(b);
        if (minY > maxY) minY = maxY = CGRectGetMidY(b);
        c.x = MAX(minX, MIN(maxX, c.x));
        c.y = MAX(minY, MIN(maxY, c.y));
        window.center = c;
    } else if (gesture.state == UIGestureRecognizerStateEnded ||
               gesture.state == UIGestureRecognizerStateCancelled) {
        if (self.onEnded) self.onEnded(window.center);
    }
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gesture
shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    return NO;
}

@end

// v1.9.0 HUD 编辑会话「完成」按钮小窗（小矩形常驻可交互；避免为放按钮把 HUD 窗全屏化）
@interface CalenorHUDDoneWindow ()
@property (nonatomic, copy, nullable) void (^onDone)(void);
@end
@implementation CalenorHUDDoneWindow
+ (instancetype)shared {
    static CalenorHUDDoneWindow *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[CalenorHUDDoneWindow alloc] init]; });
    return s;
}
- (instancetype)init {
    self = [super initWithFrame:CGRectMake(0, 0, 132, 36)];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        UIViewController *vc = [UIViewController new];
        vc.view.backgroundColor = [UIColor clearColor];
        self.rootViewController = vc;
        self.hidden = YES;
    }
    return self;
}
- (void)presentTitle:(NSString *)title onDone:(void (^)(void))onDone {
    _onDone = [onDone copy];
    CGRect b = CalenorScreenBounds(nil);
    CGFloat top = 12.0;
    UIWindowScene *scene = self.windowScene ?: CalenorActiveWindowScene();
    if (@available(iOS 13.0, *)) {
        CGFloat sb = scene.statusBarManager.statusBarFrame.size.height;
        if (sb > 1) top = sb + 6.0;
    }
    UIFont *btnFont = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    CGSize titleSize = [title sizeWithAttributes:@{NSFontAttributeName: btnFont}];
    CGFloat pillW = MAX(132.0, ceil(titleSize.width + 32.0));
    self.frame = CGRectMake((b.size.width - pillW) / 2.0, top, pillW, 36);
    UIView *host = self.rootViewController.view;
    for (UIView *v in [host.subviews copy]) [v removeFromSuperview];
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
    btn.frame = host.bounds;
    btn.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    btn.backgroundColor = [[CalenorTheme shared] accentColor];
    btn.layer.cornerRadius = 18.0;
    btn.layer.borderWidth = 0.5;
    btn.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.22].CGColor;
    if ([btn.layer respondsToSelector:@selector(setCornerCurve:)]) btn.layer.cornerCurve = kCACornerCurveContinuous;
    btn.layer.masksToBounds = YES;
    btn.titleLabel.font = btnFont;
    [btn setTitle:title forState:UIControlStateNormal];
    [btn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    [btn addTarget:self action:@selector(doneTapped) forControlEvents:UIControlEventTouchUpInside];
    [host addSubview:btn];
    if (self.windowScene == nil) self.windowScene = CalenorActiveWindowScene();
    self.windowLevel = UIWindowLevelAlert + 130.0; // 面板(2030)/雪(2060)之上，黑胶弹窗(2150)之下
    [self show];
}
- (void)doneTapped {
    // v1.9.16 修复：原实现先 dismissDone（内部把 _onDone 清空）再判断执行 → 回调永远不跑，
    // 导致 HUD 编辑后边框不消失/位置不存盘/依然可拖。先取出回调再收窗。
    void (^cb)(void) = _onDone;
    [self dismissDone];
    if (cb) cb();
}
- (void)dismissDone {
    _onDone = nil;
    [self hide];
}
@end

#pragma mark - Overlay Window

@interface CalenorOverlayWindow ()
@property (nonatomic, strong) NSMutableArray<CalenorWindowDragger *> *yx_draggers;
@end

@implementation CalenorOverlayWindow

+ (instancetype)overlayWithFrame:(CGRect)frame level:(UIWindowLevel)level {
    CalenorOverlayWindow *window = nil;
    UIWindowScene *scene = CalenorActiveWindowScene();
    if (scene) {
        window = [[CalenorOverlayWindow alloc] initWithWindowScene:scene];
    } else {
        window = [[CalenorOverlayWindow alloc] initWithFrame:frame];
    }
    window.frame = frame;
    window.windowLevel = level;
    window.backgroundColor = [UIColor clearColor];
    window.userInteractionEnabled = YES;
    // v1.2.0：window 层也放行多指触摸。事件分发从 UIWindow 开始，仅子 HUD 视图开 multipleTouchEnabled
    // 在部分系统版本上不足以稳定识别双指；此处统一开启以修复 FPS/CPS 双指缩放难触发/偶发失效，对单指无副作用。
    window.multipleTouchEnabled = YES;
    // 显式清空 rootVC 视图背景，避免 iOS13+ 默认不透明背景形成黑块。
    UIViewController *rootVC = [UIViewController new];
    rootVC.view.backgroundColor = [UIColor clearColor];
    window.rootViewController = rootVC;
    window.yx_draggers = [NSMutableArray array];
    CalenorNeuterWindowGates(window); // v1.9.2.1：清系统穿越手势
    return window;
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    // v1.9.0 断触修复：touchThrough=YES 的窗（FPS/CPS 主 HUD）整窗穿透——多指游戏触摸零拦截；
    // 编辑会话期间由管理器把 touchThrough 关回 NO，恢复拖动/缩放手势。
    if (self.touchThrough) return nil;
    UIView *hit = [super hitTest:point withEvent:event];
    // r8.1 T1-R1：clearColor 的空 rootVC.view 不构成可交互目标；只保留真实 handle/HUD 子视图命中。
    if (hit == self.rootViewController.view) hit = nil;
    CalenorTouchDiagNoteHitTest(hit != nil);
    return hit;
}

- (void)show { self.hidden = NO; }
- (void)hide { self.hidden = YES; }

- (void)yx_addDragHandle:(UIView *)handle onEnded:(void (^)(CGPoint))onEnded {
    if (!handle) return;
    CalenorWindowDragger *dragger = [[CalenorWindowDragger alloc] initWithWindow:self handle:handle onEnded:onEnded];
    [self.yx_draggers addObject:dragger];
}

@end

#pragma mark - r6 HUD 编辑路由窗（屏幕任意位置拖动/双指缩放）

@interface CalenorHUDRouterWindow () <UIGestureRecognizerDelegate>
@property (nonatomic, copy, nullable) NSArray<UIWindow *> *targets;
@property (nonatomic, weak, nullable) UIWindow *activeTarget; // 本手势操作的目标 HUD（最近者）
@property (nonatomic, strong, nullable) UIPanGestureRecognizer *pan;
@property (nonatomic, strong, nullable) UIPinchGestureRecognizer *pinch;
@property (nonatomic, assign) CGPoint panStart;
@property (nonatomic, assign) CGPoint targetStartCenter;
@property (nonatomic, assign) CGFloat pinchStartScale;
@end

@implementation CalenorHUDRouterWindow {
    CGPoint pinchMidStart;
    CGPoint pinchTargetStartCenter;
}

// R20 HUD 编辑自检：会话内成功拖动/捏合后置 1；退出编辑后保留最近一次结果，beginSession 复位。
static BOOL gHudEditDragOk = NO;
static BOOL gHudEditPinchOk = NO;
static NSUInteger gHudEditTouchReceived = 0; // -43 R20 P0-5：本路由窗收到的 began 触点数（真机判定 0/非 0）
// R20 第八轮：编辑会话手势状态环 + 最近一次命中 trace（类名+层级/穿透），一次回报即可定位断点。
#define kHudEditRingCap 16
static NSUInteger gHudEditGestureRing[kHudEditRingCap];
static NSUInteger gHudEditGestureRingN = 0;
static NSString *gHudEditLastTrace = @"";

static void HudEditRecordGestureState(UIGestureRecognizerState st) {
    if (gHudEditGestureRingN < kHudEditRingCap) {
        gHudEditGestureRing[gHudEditGestureRingN++] = (NSUInteger)st;
    } else {
        for (NSUInteger i = 0; i < kHudEditRingCap - 1; i++) gHudEditGestureRing[i] = gHudEditGestureRing[i + 1];
        gHudEditGestureRing[kHudEditRingCap - 1] = (NSUInteger)st;
    }
}

+ (instancetype)shared {
    static CalenorHUDRouterWindow *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[CalenorHUDRouterWindow alloc] initRouter]; });
    return s;
}

- (instancetype)initRouter {
    CGRect b = CalenorScreenBounds(nil);
    UIWindowScene *scene = CalenorActiveWindowScene();
    if (scene) {
        self = [super initWithWindowScene:scene];
    } else {
        self = [super initWithFrame:b];
    }
    if (!self) return nil;
    self.frame = b;
    self.windowLevel = UIWindowLevelAlert + 120.0; // 完成窗(+130)之下，HUD/面板/连点按钮之上
    self.backgroundColor = [UIColor clearColor];
    self.userInteractionEnabled = YES;
    self.multipleTouchEnabled = YES;
    UIViewController *rootVC = [UIViewController new];
    rootVC.view.backgroundColor = [UIColor clearColor];
    rootVC.view.userInteractionEnabled = YES; // R20 第八轮：显式开启，避免根视图默认态导致手势无命中载体
    self.rootViewController = rootVC;
    CalenorNeuterWindowGates(self);
    self.hidden = YES;

    _pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onRouterPan:)];
    _pan.delegate = self;
    _pan.maximumNumberOfTouches = 1; // 双指留给捏合
    _pan.delaysTouchesBegan = NO;
    _pan.delaysTouchesEnded = NO;
    _pan.cancelsTouchesInView = NO;
    [self addGestureRecognizer:_pan];
    _pinch = [[UIPinchGestureRecognizer alloc] initWithTarget:self action:@selector(onRouterPinch:)];
    _pinch.delegate = self;
    // UIPinchGestureRecognizer 固有双指识别，不暴露 min/maxNumberOfTouches；单指不会触发捏合。
    _pinch.delaysTouchesBegan = NO;
    _pinch.delaysTouchesEnded = NO;
    _pinch.cancelsTouchesInView = NO;
    [self addGestureRecognizer:_pinch];
    return self;
}

// R20 P0 第六轮：命中范围收窄到 targets 内 HUD 小矩形。点在某 HUD frame 内才返回 host，
// 其余位置一律 nil 穿透——游戏/连点按钮/完成键不被整窗吞触点。上一轮“任意点返回 host”
// 全屏吞层导致完成键被吞、会话永不结束、连点按钮永久隐藏，本轮撤销。
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.hidden || !self.userInteractionEnabled || self.touchThrough) return nil;
    if (!CGRectContainsPoint(self.bounds, point)) return nil;
    for (UIWindow *w in self.targets) {
        if (!w || w.hidden || !w.windowScene) continue;
        if (CGRectContainsPoint(w.frame, point)) {
            gHudEditLastTrace = [NSString stringWithFormat:@"hit:%@ lvl=%.0f", NSStringFromClass([w class]), w.windowLevel];
            CalenorTouchDiagNoteHitTest(YES);
            return self.rootViewController.view ?: self;
        }
    }
    gHudEditLastTrace = @"pass:outside-target-rect";
    return nil; // HUD 矩形之外：穿透给下层窗/游戏
}

// -43 R20 P0-5：window 级触点计数。began 进到本窗即计数；=0 说明事件未到本窗（查层级/过滤/level），
// >0 而手势不动则查手势配置/目标。主线程单一事件源，无需锁。
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    for (UITouch *t in touches) {
        if (t.phase == UITouchPhaseBegan) gHudEditTouchReceived += 1;
    }
    gHudEditLastTrace = [NSString stringWithFormat:@"began:%@ lvl=%.0f", NSStringFromClass([self class]), self.windowLevel];
    [super touchesBegan:touches withEvent:event];
}

- (void)beginSessionWithTargets:(NSArray<UIWindow *> *)targets {
    self.targets = [targets copy];
    self.activeTarget = nil;
    gHudEditDragOk = NO;   // 新会话重新取证；退出编辑后保留上次结果由快照读取时决定
    gHudEditPinchOk = NO;
    gHudEditTouchReceived = 0;
    gHudEditGestureRingN = 0;
    gHudEditLastTrace = @"";
    self.frame = CalenorScreenBounds(self);
    [self show];
}

- (void)endSession {
    self.targets = nil;
    self.activeTarget = nil;
    [self hide];
}

// R20 自检快照：drag_ok/pinch_ok 为本次会话最近一次拖动/捏合是否成功；
// in_targets=1 表示会话进行中且候选目标非空；session_window_level 取路由窗层级（-1=未在会话）。
+ (NSDictionary<NSString *, id> *)hudEditSnapshot {
    CalenorHUDRouterWindow *r = [self shared];
    BOOL inSession = (r != nil && !r.hidden && r.targets.count > 0);
    NSMutableString *seq = [NSMutableString string];
    for (NSUInteger i = 0; i < gHudEditGestureRingN; i++) {
        switch (gHudEditGestureRing[i]) {
            case 1: [seq appendString:@"B"]; break; // Began
            case 2: [seq appendString:@"C"]; break; // Changed
            case 3: [seq appendString:@"E"]; break; // Ended
            case 4: [seq appendString:@"X"]; break; // Cancelled
            case 5: [seq appendString:@"F"]; break; // Failed
            default: [seq appendString:@"P"]; break;
        }
    }
    return @{
        @"hud_edit_drag_ok": @(gHudEditDragOk ? 1 : 0),
        @"hud_edit_pinch_ok": @(gHudEditPinchOk ? 1 : 0),
        @"hud_edit_in_targets": @(inSession ? 1 : 0),
        @"hud_edit_session_window_level": inSession ? @(r.windowLevel) : @(-1),
        @"hud_edit_target_count": @(r.targets.count),
        @"hud_edit_touch_received": @(gHudEditTouchReceived),
        @"hud_edit_gesture_state_seq": [seq copy],
        @"hud_edit_touch_trace_last": gHudEditLastTrace ?: @"",
        @"router_hit_scope": @"target_rects",
    };
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    // 单指拖动与双指捏合并存：捏合负责缩放，单指负责位移，互不排队。
    return YES;
}

- (UIWindow *)pickTargetNear:(CGPoint)screenPoint {
    UIWindow *best = nil;
    CGFloat bestDist = CGFLOAT_MAX;
    for (UIWindow *w in self.targets) {
        if (!w || w.hidden || !w.windowScene) continue;
        CGPoint c = w.center;
        CGFloat d = hypot(c.x - screenPoint.x, c.y - screenPoint.y);
        if (d < bestDist) { bestDist = d; best = w; }
    }
    return best;
}

- (void)onRouterPan:(UIPanGestureRecognizer *)g {
    HudEditRecordGestureState(g.state);
    CGPoint loc = [g locationInView:nil]; // 屏幕坐标
    if (g.state == UIGestureRecognizerStateBegan) {
        self.activeTarget = [self pickTargetNear:loc];
        if (!self.activeTarget) return;
        self.panStart = loc;
        self.targetStartCenter = self.activeTarget.center;
        return;
    }
    UIWindow *t = self.activeTarget;
    if (!t) return;
    if (g.state == UIGestureRecognizerStateChanged) {
        CGPoint c = self.targetStartCenter;
        c.x += (loc.x - self.panStart.x);
        c.y += (loc.y - self.panStart.y);
        t.center = c;
        gHudEditDragOk = YES; // R20 自检：编辑会话内拖动已生效
    } else if (g.state == UIGestureRecognizerStateEnded || g.state == UIGestureRecognizerStateCancelled) {
        [[self class] persistPositionOfTarget:t];
        self.activeTarget = nil;
    }
}

- (void)onRouterPinch:(UIPinchGestureRecognizer *)g {
    HudEditRecordGestureState(g.state);
    if (g.state == UIGestureRecognizerStateBegan) {
        self.activeTarget = [self pickTargetNear:[g locationInView:nil]];
        if (!self.activeTarget) return;
        pinchMidStart = [g locationInView:nil];
        pinchTargetStartCenter = self.activeTarget.center;
        // 手势起点取当前配置缩放，changed 事件统一按 start*scale 计算（不逐帧连乘）
        self.pinchStartScale = [self.class currentScaleOfTarget:self.activeTarget];
        return;
    }
    UIWindow *t = self.activeTarget;
    if (!t) return;
    if (g.state == UIGestureRecognizerStateChanged) {
        [self.class setScale:self.pinchStartScale * g.scale forTarget:t];
        gHudEditPinchOk = YES; // R20 自检：编辑会话内捏合已生效
        // 双指缩放时 HUD 中心跟随双指中点位移（观感自然）
        CGPoint mid = [g locationInView:nil];
        CGPoint c = pinchTargetStartCenter;
        c.x += (mid.x - pinchMidStart.x);
        c.y += (mid.y - pinchMidStart.y);
        t.center = c;
    } else if (g.state == UIGestureRecognizerStateEnded || g.state == UIGestureRecognizerStateCancelled) {
        CGPoint mid = [g locationInView:nil];
        CGPoint c = pinchTargetStartCenter;
        c.x += (mid.x - pinchMidStart.x);
        c.y += (mid.y - pinchMidStart.y);
        t.center = c;
        [[self class] persistPositionOfTarget:t];
        [self.class setScale:self.pinchStartScale * g.scale forTarget:t];
        self.activeTarget = nil;
    }
}

// 位置持久化：按窗口身份写回 FPS/CPS 配置（窗口对象用哈希区分——两 HUD 均由 shared 管理器持有）
+ (void)persistPositionOfTarget:(UIWindow *)t {
    if (!t) return;
    CalenorConfig *cfg = [CalenorConfig shared];
    NSString *key = [self configKeyForTarget:t];
    if (!key) return;
    CGPoint c = t.center;
    if ([key isEqualToString:@"fps"]) { cfg.fpsX = c.x; cfg.fpsY = c.y; }
    else if ([key isEqualToString:@"cps"]) { cfg.cpsX = c.x; cfg.cpsY = c.y; }
    [cfg saveNow];
}

+ (CGFloat)currentScaleOfTarget:(UIWindow *)t {
    NSString *key = [self configKeyForTarget:t];
    CalenorConfig *cfg = [CalenorConfig shared];
    if ([key isEqualToString:@"fps"]) return cfg.fpsScale;
    if ([key isEqualToString:@"cps"]) return cfg.cpsScale;
    return 1.0;
}

+ (void)setScale:(CGFloat)s forTarget:(UIWindow *)t {
    NSString *key = [self configKeyForTarget:t];
    if (!key) return;
    CalenorConfig *cfg = [CalenorConfig shared];
    if ([key isEqualToString:@"fps"]) {
        cfg.fpsScale = s; // setter 自带 0.8~2.2 钳制
        [[NSClassFromString(CLN_RUNTIME_CLASS(CalenorFPSHUDManager)) performSelector:@selector(shared)] performSelector:@selector(refreshFromConfig)];
    } else if ([key isEqualToString:@"cps"]) {
        cfg.cpsScale = s; // 0.7~2.2 钳制
        [[NSClassFromString(CLN_RUNTIME_CLASS(CalenorCPSHUDManager)) performSelector:@selector(shared)] performSelector:@selector(refreshFromConfig)];
    }
}

+ (nullable NSString *)configKeyForTarget:(UIWindow *)t {
    // FPS 管理器与 CPS 管理器各持一窗；通过查询管理器 shared 的窗口指针比对身份。
    id fpsMgr = [NSClassFromString(CLN_RUNTIME_CLASS(CalenorFPSHUDManager)) performSelector:@selector(shared)];
    id cpsMgr = [NSClassFromString(CLN_RUNTIME_CLASS(CalenorCPSHUDManager)) performSelector:@selector(shared)];
    UIWindow *fw = ([fpsMgr respondsToSelector:@selector(editSessionWindow)]) ? [fpsMgr performSelector:@selector(editSessionWindow)] : nil;
    UIWindow *cw = ([cpsMgr respondsToSelector:@selector(editSessionWindow)]) ? [cpsMgr performSelector:@selector(editSessionWindow)] : nil;
    if (fw == t) return @"fps";
    if (cw == t) return @"cps";
    return nil;
}

@end

#pragma mark - HUD 可拖动/缩放视图

@interface CalenorDraggableHUDView ()
@property (nonatomic, assign) CGFloat minScale;
@property (nonatomic, assign) CGFloat maxScale;
@property (nonatomic, assign) CGFloat pinchStartScale;
@property (nonatomic, assign) CGPoint dragStartCenter;
@property (nonatomic, assign) CGPoint dragStartPoint;
@property (nonatomic, assign) BOOL editing;
@property (nonatomic, strong, nullable) UIPanGestureRecognizer *immediatePan;
@end

@implementation CalenorDraggableHUDView

- (instancetype)initWithFrame:(CGRect)frame {
    return [self initWithFrame:frame minScale:0.7 maxScale:2.2];
}

- (instancetype)initWithFrame:(CGRect)frame minScale:(CGFloat)minScale maxScale:(CGFloat)maxScale {
    self = [super initWithFrame:frame];
    if (self) {
        _minScale = minScale;
        _maxScale = maxScale;
        _currentScale = 1.0;
        _adjustEnabled = YES; // v1.9.12：默认 YES（FPS/CPS 旧行为不变）；视角缩放键显式关
        self.backgroundColor = [UIColor clearColor];
        self.userInteractionEnabled = YES;
        self.multipleTouchEnabled = YES;

        UILongPressGestureRecognizer *longPress =
            [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(onLongPress:)];
        // v1.2.0：长按触发由 2.0s 缩短为 1.0s（用户要求）；保留 12pt 容差，普通点按不会误进拖动。
        longPress.minimumPressDuration = 0.5; // v1.9.8：一碰即计时 按住半秒即可拖动
        longPress.allowableMovement = 12.0;
        longPress.delaysTouchesBegan = NO;
        longPress.delaysTouchesEnded = NO;
        longPress.cancelsTouchesInView = NO;
        [self addGestureRecognizer:longPress];

        UIPinchGestureRecognizer *pinch =
            [[UIPinchGestureRecognizer alloc] initWithTarget:self action:@selector(onPinch:)];
        pinch.delegate = self;
        // v1.2.0：触摸不延迟下发、捏合不取消视图既有触摸，提升双指缩放跟手度与识别成功率。
        pinch.delaysTouchesBegan = NO;
        pinch.delaysTouchesEnded = NO;
        pinch.cancelsTouchesInView = NO;
        [self addGestureRecognizer:pinch];
        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        [nc addObserver:self selector:@selector(hudEnvironmentDidChange:)
                   name:UIDeviceOrientationDidChangeNotification object:nil];
        [nc addObserver:self selector:@selector(hudEnvironmentDidChange:)
                   name:UIApplicationDidBecomeActiveNotification object:nil];
        [nc addObserver:self selector:@selector(hudEnvironmentDidChange:)
                   name:UISceneDidActivateNotification object:nil];
    }
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (self.window) [self clampWindowToVisibleArea];
}

- (void)hudEnvironmentDidChange:(NSNotification *)note {
    (void)note;
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self hudEnvironmentDidChange:nil]; });
        return;
    }
    __weak typeof(self) wself = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.08 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(wself) s = wself;
        if (!s || !s.window) return;
        CGPoint before = s.window.center;
        [s clampWindowToVisibleArea];
        if (!CGPointEqualToPoint(before, s.window.center) && s.onMoveEnded) s.onMoveEnded(s.window.center);
    });
}

- (CGSize)hudScaledHalfExtent {
    UIWindow *window = self.window;
    if (!window) return CGSizeZero;
    CGFloat sx = fabs(self.transform.a);
    CGFloat sy = fabs(self.transform.d);
    if (!isfinite(sx) || sx < 0.01) sx = 1.0;
    if (!isfinite(sy) || sy < 0.01) sy = 1.0;
    return CGSizeMake(window.bounds.size.width * sx / 2.0, window.bounds.size.height * sy / 2.0);
}

- (void)clampWindowToVisibleArea {
    UIWindow *window = self.window;
    if (!window) return;
    CGRect visible = CalenorHUDVisibleBounds(self);
    CGSize half = [self hudScaledHalfExtent];
    CGFloat hw = half.width;
    CGFloat hh = half.height;
    CGFloat minX = CGRectGetMinX(visible) + hw;
    CGFloat maxX = CGRectGetMaxX(visible) - hw;
    CGFloat minY = CGRectGetMinY(visible) + hh;
    CGFloat maxY = CGRectGetMaxY(visible) - hh;
    if (minX > maxX) minX = maxX = CGRectGetMidX(visible);
    if (minY > maxY) minY = maxY = CGRectGetMidY(visible);
    CGPoint c = window.center;
    c.x = MAX(minX, MIN(maxX, c.x));
    c.y = MAX(minY, MIN(maxY, c.y));
    if (!CGPointEqualToPoint(c, window.center)) window.center = c;
}

// v1.9.12：平时禁用长按拖动/捏合（视角缩放键按住=开镜，绝不允许误触拖动）；
// 仅编辑会话开启。默认 YES，FPS/CPS 行为不变。
- (void)setAdjustEnabled:(BOOL)on {
    _adjustEnabled = on;
    for (UIGestureRecognizer *g in self.gestureRecognizers) {
        if ([g isKindOfClass:[UILongPressGestureRecognizer class]] ||
            [g isKindOfClass:[UIPinchGestureRecognizer class]]) {
            g.enabled = on;
        }
    }
    if (_immediatePan) _immediatePan.enabled = on;
}

- (void)finishEditingSession {
    // [修复-HUD] 旧逻辑只关 immediateDrag，活动中的长按/捏合手势仍会继续回调并再次画出边框。
    // setAdjustEnabled:NO 会禁用全部相关 recognizer，从而强制进入 Cancelled，再统一清状态。
    self.adjustEnabled = NO;
    _editing = NO;
    _immediateDrag = NO;
    self.layer.borderWidth = 0.0;
    self.layer.borderColor = NULL;
    if (self.onEditState) self.onEditState(NO);
}

- (void)onLongPress:(UILongPressGestureRecognizer *)gesture {
    UIWindow *window = self.window;
    if (!window || !_adjustEnabled) return;
    if (gesture.state == UIGestureRecognizerStateBegan) {
        _editing = YES;
        _dragStartCenter = window.center;
        _dragStartPoint = [gesture locationInView:window];
        self.layer.borderWidth = 1.0; // 编辑态轻提示，仅边框，无阴影/离屏
        self.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.45].CGColor;
        if (self.onEditState) self.onEditState(YES);
    } else if (gesture.state == UIGestureRecognizerStateChanged) {
        CGPoint p = [gesture locationInView:window];
        CGFloat dx = p.x - _dragStartPoint.x;
        CGFloat dy = p.y - _dragStartPoint.y;
        CGPoint c = CGPointMake(_dragStartCenter.x + dx, _dragStartCenter.y + dy);
        CGRect b = CalenorHUDVisibleBounds(self);
        CGSize half = [self hudScaledHalfExtent];
        CGFloat hw = half.width;
        CGFloat hh = half.height;
        CGFloat minX = CGRectGetMinX(b) + hw, maxX = CGRectGetMaxX(b) - hw;
        CGFloat minY = CGRectGetMinY(b) + hh, maxY = CGRectGetMaxY(b) - hh;
        if (minX > maxX) minX = maxX = CGRectGetMidX(b);
        if (minY > maxY) minY = maxY = CGRectGetMidY(b);
        c.x = MAX(minX, MIN(maxX, c.x));
        c.y = MAX(minY, MIN(maxY, c.y));
        window.center = c;
    } else { // Ended / Cancelled / Failed
        if (_editing) {
            _editing = NO;
            self.layer.borderWidth = 0.0;
            if (self.onMoveEnded) self.onMoveEnded(window.center); // 松手才存盘（防抖）
            if (self.onEditState) self.onEditState(NO);
        }
    }
}

- (void)onPinch:(UIPinchGestureRecognizer *)gesture {
    if (gesture.state == UIGestureRecognizerStateBegan) {
        _pinchStartScale = _currentScale; // 以当前已生效缩放为基准，避免每次捏合都从 1 起跳变
    } else if (gesture.state == UIGestureRecognizerStateChanged) {
        CGFloat gs = gesture.scale;
        if (!isfinite(gs) || gs <= 0.0) return; // 异常值保护，防止 transform 变 0/NaN 导致 HUD 消失
        CGFloat s = MAX(_minScale, MIN(_maxScale, _pinchStartScale * gs));
        _currentScale = s;
        self.transform = CGAffineTransformMakeScale(s, s); // 仅缩放内容视图，window 基础盒不变
    } else if (gesture.state == UIGestureRecognizerStateEnded ||
               gesture.state == UIGestureRecognizerStateCancelled ||
               gesture.state == UIGestureRecognizerStateFailed) {
        // v1.2.0：取消/失败也持久化当前已应用缩放，避免视觉大小与重启恢复值不一致。
        [self clampWindowToVisibleArea];
        if (self.onScaleEnded) self.onScaleEnded(_currentScale); // 松手/收尾才存盘
    }
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gesture
shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    // 允许长按拖动与双指缩放在该 HUD 容器上共存；不影响全局事件统计。
    return YES;
}

// v1.9.0：编辑会话即时拖动——HUD 平时穿透（长按手势收不到触摸），编辑期免 1 秒等待直接拖
- (void)setImmediateDrag:(BOOL)on {
    _immediateDrag = on;
    if (on && !_immediatePan) {
        _immediatePan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onImmediatePan:)];
        _immediatePan.delegate = self; // 与双指缩放并行识别
        _immediatePan.delaysTouchesBegan = NO;
        _immediatePan.delaysTouchesEnded = NO;
        _immediatePan.cancelsTouchesInView = NO;
        [self addGestureRecognizer:_immediatePan];
    }
    _immediatePan.enabled = on;
}

- (void)onImmediatePan:(UIPanGestureRecognizer *)g {
    UIWindow *window = self.window;
    if (!window) return;
    if (g.state == UIGestureRecognizerStateBegan) {
        _editing = YES;
        _dragStartCenter = window.center;
        _dragStartPoint = [g locationInView:window];
    } else if (g.state == UIGestureRecognizerStateChanged) {
        CGPoint p = [g locationInView:window];
        CGPoint c = CGPointMake(_dragStartCenter.x + p.x - _dragStartPoint.x,
                                _dragStartCenter.y + p.y - _dragStartPoint.y);
        CGRect b = CalenorScreenBounds(window);
        CGFloat hw = window.bounds.size.width / 2.0;
        CGFloat hh = window.bounds.size.height / 2.0;
        c.x = MAX(hw, MIN(b.size.width - hw, c.x));
        c.y = MAX(hh + 8.0, MIN(b.size.height - hh, c.y));
        window.center = c;
    } else { // Ended / Cancelled / Failed
        if (_editing) {
            _editing = NO;
            if (self.onMoveEnded) self.onMoveEnded(window.center); // 松手才存盘（防抖）
        }
    }
}

@end

#pragma mark - CPS 颜色表

#define Calenor_CPS_COLOR_COUNT 48

@implementation CalenorCPSColorTable

+ (NSArray<UIColor *> *)table {
    static NSArray<UIColor *> *table = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSMutableArray<UIColor *> *m = [NSMutableArray arrayWithCapacity:Calenor_CPS_COLOR_COUNT];
        for (NSUInteger i = 0; i < Calenor_CPS_COLOR_COUNT; i++) {
            CGFloat r = (CGFloat)i / (CGFloat)(Calenor_CPS_COLOR_COUNT - 1);
            CGFloat hue = 0.55 * (1.0 - r);       // 青(0.55) → 绿(0.33) → 黄(0.16) → 红(0.0)
            CGFloat brightness = 0.72 + 0.28 * r;  // 越快越亮
            [m addObject:[UIColor colorWithHue:hue saturation:0.72 brightness:brightness alpha:1.0]];
        }
        table = [m copy];
    });
    return table;
}

+ (NSUInteger)indexForCPS:(CGFloat)cps {
    CGFloat r = MAX(0.0, MIN(1.0, cps / 8.0)); // 0~8 CPS 映射满量程
    return (NSUInteger)llround(r * (Calenor_CPS_COLOR_COUNT - 1));
}

+ (UIColor *)colorForIndex:(NSUInteger)idx {
    NSArray *t = [self table];
    return t[MIN(idx, t.count - 1)];
}

+ (UIColor *)colorForCPS:(CGFloat)cps {
    return [self colorForIndex:[self indexForCPS:cps]];
}

@end

#pragma mark - 面板内轻量飘雪（v1.1.0）

#define Calenor_SNOW_MAX_FLAKES 40

@interface CalenorSnowView () {
@private
    // 标量参数用定长 C 数组，帧更新只读取、不分配对象。
    CGFloat _bx[Calenor_SNOW_MAX_FLAKES];
    CGFloat _py[Calenor_SNOW_MAX_FLAKES];
    CGFloat _sp[Calenor_SNOW_MAX_FLAKES];
    CGFloat _ph[Calenor_SNOW_MAX_FLAKES];
    CGFloat _am[Calenor_SNOW_MAX_FLAKES];
    CGFloat _fq[Calenor_SNOW_MAX_FLAKES];
    NSUInteger _liveCount;
}
@property (nonatomic, strong) NSMutableArray<CALayer *> *flakeLayers;
@property (nonatomic, strong, nullable) CADisplayLink *link;
@property (nonatomic, assign) CFTimeInterval lastTimestamp;
@property (nonatomic, assign) CGFloat elapsed;
@property (nonatomic, assign) BOOL wantRunning;
@property (nonatomic, assign) BOOL pausedForBackground;
@end

@implementation CalenorSnowView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        _flakeCount = 28; // 稀疏轻盈默认值，内部再夹到 0...40
        self.backgroundColor = [UIColor clearColor];
        self.userInteractionEnabled = NO; // 纯展示，不拦截面板触摸
        self.clipsToBounds = YES;         // 关键：雪花严格裁剪在主面板范围内，绝不叠加游戏画面
        self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        [nc addObserver:self selector:@selector(yx_snowDidEnterBackground)
                   name:UIApplicationDidEnterBackgroundNotification object:nil];
        [nc addObserver:self selector:@selector(yx_snowWillEnterForeground)
                   name:UIApplicationWillEnterForegroundNotification object:nil];
    }
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [self invalidateLink];
}

- (void)setFlakeCount:(NSUInteger)flakeCount {
    _flakeCount = MIN(flakeCount, Calenor_SNOW_MAX_FLAKES); // 仅在建层前设置生效
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (self.window && _wantRunning && !_link) {
        [self start];
    } else if (!self.window && _link) {
        [self invalidateLink]; // 离窗先停渲染循环省电；重新上窗且仍开启时由 start 恢复
    }
}

- (void)layoutSubviews {
    [super layoutSubviews];
    [self relayout];
}

- (void)relayout {
    CGFloat W = MAX(self.bounds.size.width, 1.0);
    CGFloat H = MAX(self.bounds.size.height, 1.0);
    for (NSUInteger i = 0; i < _liveCount; i++) {
        CGFloat y = MAX(-8.0, MIN(_py[i], H + 8.0));
        _py[i] = y;
        self.flakeLayers[i].position = CGPointMake(_bx[i] * W, y);
    }
}

- (void)buildFlakesIfNeeded {
    if (self.flakeLayers.count > 0) return;
    NSUInteger n = MIN(MAX(self.flakeCount, 0UL), Calenor_SNOW_MAX_FLAKES);
    _liveCount = n;
    self.flakeLayers = [NSMutableArray arrayWithCapacity:n];
    CGFloat W = MAX(self.bounds.size.width, 1.0);
    CGFloat H = MAX(self.bounds.size.height, 1.0);
    for (NSUInteger i = 0; i < n; i++) {
        CGFloat diameter = 3.0 + (CGFloat)arc4random_uniform(41) / 10.0; // 3.0~7.0pt
        CALayer *flake = [CALayer layer];
        flake.bounds = CGRectMake(0, 0, diameter, diameter);
        flake.cornerRadius = diameter / 2.0; // 纯色小圆点，无需每帧绘制
        flake.backgroundColor = [UIColor colorWithWhite:1.0
                                                   alpha:(0.35 + (CGFloat)arc4random_uniform(50) / 100.0)].CGColor; // 0.35~0.84 层次
        // 禁用 position/bounds/opacity 隐式动画，避免 displayLink 高频赋值造成动画叠加。
        flake.actions = @{@"position": [NSNull null], @"bounds": [NSNull null], @"opacity": [NSNull null]};
        _bx[i] = (CGFloat)arc4random_uniform(1000) / 1000.0;
        _py[i] = (CGFloat)arc4random_uniform((uint32_t)MAX((int)H, 1));
        _sp[i] = 28.0 + (CGFloat)arc4random_uniform(33);  // 匀速下落 28~60 pt/s
        _ph[i] = (CGFloat)arc4random_uniform(628) / 100.0;
        _am[i] = 6.0 + (CGFloat)arc4random_uniform(13);   // 正弦横摆振幅 6~18pt
        _fq[i] = 0.6 + (CGFloat)arc4random_uniform(11) / 10.0; // 角频率 0.6~1.6 rad/s
        flake.position = CGPointMake(_bx[i] * W, _py[i]);
        [self.layer addSublayer:flake];
        [self.flakeLayers addObject:flake];
    }
}

- (void)start {
    _wantRunning = YES;
    _pausedForBackground = NO;
    self.hidden = NO;
    if (!self.window || self.bounds.size.width <= 1.0 || self.bounds.size.height <= 1.0) return; // 上窗/布局后 didMoveToWindow 再启动
    [self buildFlakesIfNeeded];
    if (self.link) return;
    _lastTimestamp = 0;
    _elapsed = 0;
    CADisplayLink *dl = [CADisplayLink displayLinkWithTarget:self selector:@selector(onTick:)];
    dl.preferredFramesPerSecond = 30; // 约 30fps，不跑满 60，降低开销
    [dl addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
    self.link = dl;
}

- (void)invalidateLink {
    [_link invalidate];
    _link = nil;
    _lastTimestamp = 0;
}

- (void)stop {
    // 面板关闭/开关关闭：立即停止渲染循环与前后台监听触发的恢复意图；CALayer 保留但无每帧开销。
    _wantRunning = NO;
    _pausedForBackground = NO;
    [self invalidateLink];
}

- (void)yx_snowDidEnterBackground {
    if (self.link) {
        [self invalidateLink]; // 进后台立即停，不空转
        _pausedForBackground = YES;
    }
}

- (void)yx_snowWillEnterForeground {
    // 仅当进后台前在运行、且外部没有 stop（_wantRunning 仍为 YES）、面板仍在窗口上时才恢复。
    if (_pausedForBackground && _wantRunning && self.window && !self.link) {
        _pausedForBackground = NO;
        [self start];
    }
}

- (void)onTick:(CADisplayLink *)link {
    if (self.hidden || !self.window) { [self invalidateLink]; return; }
    CFTimeInterval ts = link.timestamp;
    CGFloat dt = _lastTimestamp > 0 ? (CGFloat)(ts - _lastTimestamp) : (1.0 / 30.0);
    _lastTimestamp = ts;
    if (dt <= 0.0 || dt > 0.05) dt = 1.0 / 30.0; // 卡顿/恢复后不产生大跳变
    _elapsed += dt;
    CGFloat W = self.bounds.size.width;
    CGFloat H = self.bounds.size.height;
    if (W <= 1.0 || H <= 1.0) return;
    for (NSUInteger i = 0; i < _liveCount; i++) {
        _py[i] += _sp[i] * dt;
        if (_py[i] > H + 8.0) { // 落出底部回到顶部，复用同一图层，不新建对象
            _py[i] = -8.0;
            _bx[i] = (CGFloat)arc4random_uniform(1000) / 1000.0;
        }
        CGFloat x = _bx[i] * W + sinf(_elapsed * _fq[i] + _ph[i]) * _am[i];
        x = MAX(-10.0, MIN(W + 10.0, x));
        self.flakeLayers[i].position = CGPointMake(x, _py[i]);
    }
}

@end
