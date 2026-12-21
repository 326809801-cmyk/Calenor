// ============================================================
// QuickChatOverlay.mm
// 快捷发言 · 悬浮承载层实现（锻锤）
// 穿透原理：容器 hitTest 逐个问子视图，谁命中给谁，都没有就返回 nil
// → 触摸穿透到游戏本体。这是「不碰原版任何行为」的根基（§1.2）。
// ============================================================
#import "QuickChatOverlay.h"
#import <math.h>

// A4：同场景优先可见前台宿主；菜单/面板/插件窗（包括旧 keyWindow）一律不作为宿主。
static BOOL qc_isPluginWindow(UIWindow *w) {
    if (!w) return YES;
    NSString *cn = NSStringFromClass([w class]) ?: @"";
    NSArray<NSString *> *bad = @[@"Calenor", @"CLN", @"QuickChat", @"FloatingBall", @"MenuPanel", @"LaunchWindow", @"OverlayWindow"];
    for (NSString *k in bad) if ([cn rangeOfString:k].location != NSNotFound) return YES;
    UIViewController *vc = w.rootViewController;
    if (vc) {
        NSString *vn = NSStringFromClass([vc class]) ?: @"";
        for (NSString *k in bad) if ([vn rangeOfString:k].location != NSNotFound) return YES;
    }
    if (w.windowLevel >= UIWindowLevelAlert) return YES; // 插件面板/HUD 窗一般在 Alert 以上
    return NO;
}

static UIWindowScene *qc_preferredScene(void) {
    UIWindowScene *fallback = nil;
    for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
        if (![s isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *ws = (UIWindowScene *)s;
        if (!fallback) fallback = ws;
        if (ws.activationState == UISceneActivationStateForegroundActive) return ws;
    }
    return fallback;
}

static UIWindow *qc_gameHostWindow(void) {
    if (![NSThread isMainThread]) return nil;
    UIWindow *best = nil;
    CGFloat bestArea = 0.0;
    for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
        if (![s isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *ws = (UIWindowScene *)s;
        if (ws.activationState != UISceneActivationStateForegroundActive) continue;
        for (UIWindow *win in ws.windows) {
            if (!win || win.hidden || win.alpha <= 0.01 || !win.rootViewController) continue;
            if (win.bounds.size.width < 16.0 || win.bounds.size.height < 16.0) continue;
            if (qc_isPluginWindow(win)) continue;
            CGFloat area = win.bounds.size.width * win.bounds.size.height;
            if (!best || area > bestArea + 1.0 ||
                (fabs(area - bestArea) <= 1.0 && win.isKeyWindow && !best.isKeyWindow)) {
                best = win;
                bestArea = area;
            }
        }
    }
    return best;
}

#pragma mark - 全屏穿透容器

@interface QCOverlayPassView : UIView
@end
@implementation QCOverlayPassView
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    // 从上往下找：后添加（bringSubviewToFront）的控件优先命中，避免被下层透明视图挡死。
    for (UIView *sub in [self.subviews reverseObjectEnumerator]) {
        if (sub.hidden || sub.alpha <= 0.01) continue;
        if (!sub.userInteractionEnabled && sub.gestureRecognizers.count == 0) continue;
        CGPoint p = [self convertPoint:point toView:sub];
        UIView *hit = [sub hitTest:p withEvent:event];
        if (hit) return hit;
    }
    return nil;   // 没命中任何子视图 → 穿透给下面的游戏
}
@end

#pragma mark - Overlay

@interface QuickChatOverlay ()
@property (nonatomic, strong, nullable) UIWindow      *ownWindow;
@property (nonatomic, weak,   nullable) UIWindow      *hostWindow;
@property (nonatomic, strong)           QCOverlayPassView *container;
@property (nonatomic, strong, nullable) UIView            *toast;
@property (nonatomic, assign)           BOOL              attached;
- (void)syncContainerFrame;
- (void)environmentDidChange:(nullable NSNotification *)note;
@end

@implementation QuickChatOverlay

+ (instancetype)shared {
    static QuickChatOverlay *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[self alloc] init]; });
    return s;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _container = [[QCOverlayPassView alloc] initWithFrame:[UIScreen mainScreen].bounds];
        _container.backgroundColor = UIColor.clearColor;
        // R51：必须保持 translatesAutoresizingMaskIntoConstraints=YES！
        // 旧 R47 把它和 addSubviewTopmost 里的 view 都设成 NO 却没有任何 constraints，
        // 结果悬浮按钮/「完成设置」/toast 全被 Auto Layout 压成 0 尺寸：添加后看不见按钮、点不动、toast 也不显示。
        _container.translatesAutoresizingMaskIntoConstraints = YES;
        _container.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        [nc addObserver:self selector:@selector(environmentDidChange:)
                   name:UIApplicationDidBecomeActiveNotification object:nil];
        [nc addObserver:self selector:@selector(environmentDidChange:)
                   name:UIWindowSceneDidActivateNotification object:nil];
        [nc addObserver:self selector:@selector(environmentDidChange:)
                   name:UIDeviceOrientationDidChangeNotification object:nil];
    }
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)environmentDidChange:(nullable NSNotification *)note {
    (void)note;
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self environmentDidChange:nil]; });
        return;
    }
    [self attachToWindow:nil];
    [self syncContainerFrame];
}

- (void)syncContainerFrame {
    if (self.hostWindow) {
        if (!CGRectEqualToRect(self.container.frame, self.hostWindow.bounds)) {
            self.container.frame = self.hostWindow.bounds;
        }
        return;
    }
    if (self.ownWindow) {
        UIWindowScene *scene = self.ownWindow.windowScene;
        CGRect b = scene ? scene.coordinateSpace.bounds : [UIScreen mainScreen].bounds;
        if (!CGRectEqualToRect(self.ownWindow.frame, b)) {
            self.ownWindow.frame = b;
            self.ownWindow.rootViewController.view.frame = b;
        }
        if (!CGRectEqualToRect(self.container.frame, self.ownWindow.bounds)) {
            self.container.frame = self.ownWindow.bounds;
        }
    }
}

- (void)attachToWindow:(nullable UIWindow *)hostWindow {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self attachToWindow:hostWindow]; });
        return;
    }
    UIWindow *target = hostWindow;
    // 不信任任何菜单/面板/隐藏窗作为宿主（包括旧 keyWindow）；无效时回落到同场景前台可见游戏窗。
    if (target && (qc_isPluginWindow(target) || target.hidden || target.alpha <= 0.01 || !target.rootViewController)) target = nil;
    if (target.windowScene && target.windowScene.activationState != UISceneActivationStateForegroundActive) target = nil;
    if (!target) target = qc_gameHostWindow();

    if (self.attached && target && target == self.hostWindow && self.container.superview == target) {
        [self syncContainerFrame];
        [target bringSubviewToFront:self.container];
        return;
    }
    if (self.attached && target == nil && self.ownWindow && self.container.superview == self.ownWindow) {
        UIWindowScene *preferred = qc_preferredScene();
        if (!preferred || self.ownWindow.windowScene == preferred || !self.ownWindow.windowScene) {
            [self syncContainerFrame];
            return;
        }
    }

    // 迁移：从旧宿主/旧窗摘除，再挂到新目标（避免旧宿主是面板窗，关闭面板时一起隐藏）
    [self.container removeFromSuperview];
    if (self.ownWindow != nil) {
        self.ownWindow.hidden = YES;
        self.ownWindow.rootViewController = nil;
        self.ownWindow = nil;
    }
    self.hostWindow = nil;

    if (target != nil) {
        self.hostWindow = target;
        self.container.frame = target.bounds;
        self.container.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [target addSubview:self.container];
        [target bringSubviewToFront:self.container];
    } else {
        UIWindowScene *scene = qc_preferredScene();
        UIWindow *w = nil;
        if (scene != nil) {
            w = [[UIWindow alloc] initWithWindowScene:scene];
            w.frame = scene.coordinateSpace.bounds;
        } else {
            w = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
        }
        w.windowLevel = UIWindowLevelAlert + 45.0;
        w.backgroundColor = UIColor.clearColor;
        UIViewController *vc = [[UIViewController alloc] init];
        vc.view = self.container;
        w.rootViewController = vc;
        self.container.frame = w.bounds;
        self.container.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        w.hidden = NO;
        self.ownWindow = w;
    }
    self.attached = YES;
    NSLog(@"[QuickChat] 悬浮层已挂载：%@", self.hostWindow ? @"前台游戏主窗" : @"自建window");
}

- (void)addSubviewTopmost:(UIView *)view {
    if (!view || view.superview == self.container) return;
    // R51：保持 autoresizing/手动 frame 定位，不再设 translates=NO（否则无约束 → 0 尺寸不可见不可点）。
    view.translatesAutoresizingMaskIntoConstraints = YES;
    [self.container addSubview:view];
    [self.container bringSubviewToFront:view];
}

- (void)removeView:(UIView *)view {
    [view removeFromSuperview];
}

- (UIViewController *)presentingViewController {
    // A4：只从当前宿主/自建窗或同场景前台游戏窗取 VC，绝不回退到可能属于菜单面板的 keyWindow。
    UIWindow *w = self.hostWindow ?: qc_gameHostWindow() ?: self.ownWindow;
    UIViewController *vc = w.rootViewController;
    if (!vc) return nil;
    while (vc.presentedViewController != nil &&
           !vc.presentedViewController.isBeingDismissed) {
        vc = vc.presentedViewController;
    }
    return vc;
}

#pragma mark - 轻提示（§3.3-6）

- (void)showToast:(NSString *)text {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.toast removeFromSuperview];
        self.toast = nil;

        UILabel *label = [[UILabel alloc] init];
        label.text = text;
        label.font = [UIFont systemFontOfSize:13.0];
        label.textColor = UIColor.whiteColor;
        label.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.75];
        label.textAlignment = NSTextAlignmentCenter;
        label.layer.cornerRadius = 16.0;
        label.layer.masksToBounds = YES;
        label.userInteractionEnabled = NO;   // 穿透，不打断操作

        CGFloat textW = [text sizeWithAttributes:
            @{NSFontAttributeName: label.font}].width;
        CGFloat w = MIN(textW + 28.0, self.container.bounds.size.width * 0.8);
        CGFloat h = 32.0;
        UIEdgeInsets sa = self.container.safeAreaInsets;
        CGFloat y = sa.top + 10.0;
        if (self.container.bounds.size.width <= 0) return;
        label.frame = CGRectMake((self.container.bounds.size.width - w) / 2.0,
                                 y, w, h);
        label.alpha = 0.0;
        [self addSubviewTopmost:label];
        self.toast = label;

        [UIView animateWithDuration:0.15 animations:^{ label.alpha = 1.0; }];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.6 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [UIView animateWithDuration:0.25 animations:^{ label.alpha = 0.0; }
                completion:^(BOOL finished) { [label removeFromSuperview]; }];
        });
    });
}

@end
