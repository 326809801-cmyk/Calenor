// ============================================================
// QuickChatOverlay.mm
// 快捷发言 · 悬浮承载层实现（锻锤）
// 穿透原理：容器 hitTest 逐个问子视图，谁命中给谁，都没有就返回 nil
// → 触摸穿透到游戏本体。这是「不碰原版任何行为」的根基（§1.2）。
// ============================================================
#import "QuickChatOverlay.h"

// iOS 13+ 场景化取 keyWindow（替代已弃用的 [UIApplication sharedApplication].keyWindow）
static UIWindow *qc_keyWindow(void) {
    for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
        if ([s isKindOfClass:[UIWindowScene class]]) {
            for (UIWindow *win in ((UIWindowScene *)s).windows) {
                if (win.isKeyWindow) return win;
            }
        }
    }
    return nil;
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
    }
    return self;
}

- (void)attachToWindow:(nullable UIWindow *)hostWindow {
    // 修复（小队审查黄项）：原 dispatch_once 会被首个 nil 调用消费，
    // 导致后续 attachOverlayToWindow:宿主window 整体失效。
    // 现在改为幂等挂载：空请求/同宿主 = no-op；换宿主 = 迁移容器（按钮随容器搬家）。
    if (self.attached) {
        if (hostWindow == nil || hostWindow == self.hostWindow) return;
        [self.container removeFromSuperview];
        if (self.ownWindow != nil) {
            self.ownWindow.hidden = YES;
            self.ownWindow.rootViewController = nil;
            self.ownWindow = nil;
        }
    }

    // R90：优先挂到当前游戏 key window（容器空白处 hitTest 返回 nil，触摸继续落到游戏视图），
    // 不再默认自建全屏 UIWindow，彻底避免抢 key window / 压住游戏触控。
    if (hostWindow == nil) {
        UIWindow *key = qc_keyWindow();
        if (key && key.rootViewController && key.rootViewController.view != self.container) hostWindow = key;
    }
    if (hostWindow != nil) {
            self.hostWindow = hostWindow;
            self.container.frame = hostWindow.bounds;
            [hostWindow addSubview:self.container];
        [hostWindow bringSubviewToFront:self.container];
    } else {
            UIWindow *w = nil;
            UIWindowScene *scene = nil;
            if (@available(iOS 13.0, *)) {
                for (UIScene *sc in [UIApplication sharedApplication].connectedScenes) {
                    if ([sc isKindOfClass:[UIWindowScene class]] &&
                        sc.activationState == UISceneActivationStateForegroundActive) {
                        scene = (UIWindowScene *)sc;
                        break;
                    }
                }
            }
            if (scene != nil) {
                w = [[UIWindow alloc] initWithWindowScene:scene];
                w.frame = scene.coordinateSpace.bounds;
            } else {
                w = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
            }
            // R40：修复全屏吞触摸——旧实现 rootVC.view 是普通透明 UIView，而容器只负责子视图穿透；
            // 点到空白处时命中 rootVC.view 本身 → 整个全屏窗口吞掉触摸，悬浮球/控制台/启动页全点不到。
            // 现在把透传容器直接作为 rootVC.view，空白区域 hitTest 返回 nil，事件落到下层窗口。
            // 层级降到 Alert+45：低于悬浮球(+50)/控制台(+150)，不再压住其它插件窗。
            w.windowLevel = UIWindowLevelAlert + 45.0;
            w.backgroundColor = UIColor.clearColor;
            UIViewController *vc = [[UIViewController alloc] init];
            vc.view = self.container;
            w.rootViewController = vc;
            self.container.frame = w.bounds;
            self.container.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            w.hidden = NO;   // 不 makeKey：不抢游戏/面板的键盘焦点
            self.ownWindow = w;
    }
    self.attached = YES;
    NSLog(@"[QuickChat] 悬浮层已挂载：%@", hostWindow ? @"宿主window" : @"自建window");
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
    UIWindow *w = self.hostWindow ?: self.ownWindow;
    UIViewController *vc = w.rootViewController;
    if (vc == nil) {
        w = qc_keyWindow();
        vc = w.rootViewController;
    }
    // 顺着 presented 链找最顶层；正在收起的跳过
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
