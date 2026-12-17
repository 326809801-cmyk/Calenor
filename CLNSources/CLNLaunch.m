#import "CLNLaunch.h"
#import "CLNLaunchController.h"
#import "CLNConfig.h"
#import "CLNLog.h"
#import <UIKit/UIKit.h>

@implementation CLNLaunchWindow

- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeMainWindow { return NO; }

/// 根因 A：窗口存活期 hitTest 永不返回 nil。
/// UIKit 规则：窗口 hitTest 返回 nil ⇒ 该窗口不参与本次触摸派发，挂在窗口上的手势识别器
/// 也收不到任何 touch——窗口级兜底 tap 在最需要它的状态下结构上永远不可能触发。
/// 启动页全屏覆盖，不需要穿透到游戏；退场后窗口被移除，游戏自然接管。
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    UIViewController *vc = self.rootViewController;
    BOOL shouldHandle = YES;
    if ([vc respondsToSelector:@selector(clnShouldHandleTouchAtPoint:)]) {
        CGPoint p = [vc.view convertPoint:point fromView:self];
        shouldHandle = [(id)vc clnShouldHandleTouchAtPoint:p];
    }
    if (!hit) {
        hit = vc.view ?: self;
    }
    CLNLogHit(shouldHandle ? @"窗口命中" : @"窗口区域外", point, hit);
    return hit;
}

@end

@interface CLNLaunchPresenter () <UIGestureRecognizerDelegate>
@property (nonatomic, strong, nullable) CLNLaunchWindow *window;
@property (nonatomic, weak, nullable) CLNLaunchController *controller;
@property (nonatomic, strong, nullable) id sceneObserver;
@property (nonatomic, strong, nullable) id sceneActivateObserver;
@property (nonatomic, strong, nullable) id sceneDisconnectObserver;
@property (nonatomic, strong, nullable) NSTimer *timeoutTimer;
@property (nonatomic, strong, nullable) NSTimer *phaseWatchdog;
@property (nonatomic, strong, nullable) UITapGestureRecognizer *windowTap;
@property (nonatomic) BOOL isDismissing;
@property (nonatomic) BOOL suspended;   // 已拆过窗口：阻止后台轮询/场景通知把窗口重新挂回来
@property (nonatomic) NSInteger sceneAttempts;
@end

@implementation CLNLaunchPresenter

+ (instancetype)shared {
    static CLNLaunchPresenter *instance;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ instance = [[CLNLaunchPresenter alloc] init]; });
    return instance;
}

- (void)show {
    // 已拆窗后拒绝重建：避免场景切换/外部再次调用把无人销毁的新窗口挂回栈上。
    if (self.suspended) {
        CLNLog(@"show 拒绝：suspended=YES（已拆窗，不再重建）");
        return;
    }
    if (self.window || self.isDismissing) { return; }
    self.sceneAttempts = 0;
    CLNLog(@"show 开始，场景数 %lu，系统 %@", (unsigned long)UIApplication.sharedApplication.connectedScenes.count,
           UIDevice.currentDevice.systemVersion);

    UIWindowScene *scene = [self activeScene];
    if (scene) {
        [self presentInScene:scene];
    } else {
        [self waitForScene];
    }
}

- (void)setProgress:(double)progress {
    CLNLaunchController *controller = self.controller;
    if (!controller) { return; }
    CLNSafeRun(@"setProgress", ^{ [controller setProgress:progress]; });
}

#pragma mark - 统一退场（幂等，所有出口收口到这里）

- (void)dismiss {
    [self dismissWithReason:@"外部 dismiss"];
}

- (void)dismissWithReason:(NSString *)reason {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self dismissOnMain:reason ?: @"未标注路径"];
    });
}

- (void)dismissOnMain:(NSString *)reason {
    CLNLaunchWindow *window = self.window;
    if (!window) {
        CLNLog(@"dismiss 忽略：无窗口（路径：%@）", reason);
        return;
    }
    CLNLog(@"dismiss 开始，路径：%@", reason);
    // 淡出动画期间就先断交互，alpha=0 的窗口默认仍会收触控，不能留着吞游戏事件
    window.userInteractionEnabled = NO;

    CLNLaunchController *controller = self.controller;
    if (!controller || controller.isFinished) {
        [self tearDownWindow:window reason:reason];
        return;
    }
    __weak typeof(self) weakSelf = self;
    [UIView animateWithDuration:0.25 animations:^{
        window.alpha = 0;
    } completion:^(BOOL finished) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) { return; }
        CLNSafeRun(@"controller.finish", ^{ [controller finish]; });
        [self tearDownWindow:window reason:[NSString stringWithFormat:@"%@（淡出完成）", reason]];
    }];
}

- (void)presentInScene:(UIWindowScene *)scene {
    CLNLog(@"presentInScene，状态 %ld", (long)scene.activationState);
    __weak typeof(self) weakSelf = self;
    CLNSafeRun(@"presentInScene", ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) { return; }
        // 竞态兜底：若残留旧窗口，先彻底拆掉再建新的，避免同场景挂两个启动窗
        if (self.window) { [self tearDownWindow:self.window reason:@"建新窗前清理残留"]; }

        CLNLaunchController *controller = [[CLNLaunchController alloc] init];
        CLNLog(@"controller 已创建，view 尺寸 %@", NSStringFromCGSize(controller.view.bounds.size));
        controller.onFinish = ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) { return; }
            [self dismissWithReason:@"控制器完成回调"];
        };

        CLNLaunchWindow *window = [[CLNLaunchWindow alloc] initWithWindowScene:scene];
        window.windowLevel = UIWindowLevelNormal + 199;   // 普通窗口之上、系统弹窗之下
        window.backgroundColor = UIColor.clearColor;
        window.rootViewController = controller;
        window.hidden = NO;
        self.window = window;
        self.controller = controller;
        CLNLog(@"窗口已显示，level %.0f，尺寸 %@", window.windowLevel, NSStringFromCGRect(window.bounds));

        [self attachWindowLevelFallbackTap:window];
        [self armHardTimeout];
        [self armPhaseWatchdog];
        [self observeSceneLifecycle];
        CLNLog(@"窗口计数 win=%ld", (long)[self countLaunchWindows]);
    });

    if (!self.window) {
        CLNLog(@"!! 窗口创建失败，放弃本次启动页");
    }
}

/// presenter 看门狗：挂窗后 loadMaxDuration + clnPresenterWatchdogExtra 仍未进视频页，
/// 调 forceEnterVideoPhase 无条件推进（控制器内部幂等）。
- (void)armPhaseWatchdog {
    [self.phaseWatchdog invalidate];
    NSTimeInterval max = MAX([CLNConfig shared].clnStage1Duration, 0.0);
    NSTimeInterval delay = max + MAX([CLNConfig shared].clnPresenterWatchdogExtra, 0.0);
    __weak typeof(self) weakSelf = self;
    self.phaseWatchdog = [NSTimer scheduledTimerWithTimeInterval:delay repeats:NO block:^(NSTimer *timer) {
        (void)timer;
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || !self.window) { return; }
        CLNLaunchController *controller = self.controller;
        if (controller && !controller.isFinished && ![controller isInVideoPhase]) {
            CLNLog(@"阶段看门狗：仍未进视频页，调 forceEnterVideoPhase");
            CLNSafeRun(@"forceEnterVideoPhase", ^{ [controller forceEnterVideoPhase]; });
        }
    }];
}

- (NSInteger)countLaunchWindows {
    NSInteger n = 0;
    for (UIWindow *w in UIApplication.sharedApplication.windows) {
        if ([NSStringFromClass([w class]) isEqualToString:@"CLNLaunchWindow"]) { n++; }
    }
    return n;
}

/// 窗口级兜底 tap：直接挂在 UIWindow 上，不做区域限制；
/// cancelsTouchesInView=NO / delaysTouchesBegan=NO，手势只做放行判定，不抢触控链。
- (void)attachWindowLevelFallbackTap:(CLNLaunchWindow *)window {
    if (![CLNConfig shared].fallbackTapOnWindow) { return; }
    self.windowTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(windowFallbackTapped:)];
    self.windowTap.cancelsTouchesInView = NO;
    self.windowTap.delaysTouchesBegan = NO;
    self.windowTap.delegate = self;
    [window addGestureRecognizer:self.windowTap];
}

- (void)windowFallbackTapped:(UITapGestureRecognizer *)gesture {
    CLNLaunchController *controller = self.controller;
    if (!controller) { return; }
    CGPoint point = [gesture locationInView:self.window];
    CLNLogHit(@"窗口兜底tap", point, gesture.view);
    [controller handleFallbackTap];
}

/// 超时强拆：从窗口挂上开始计时，超过配置秒数无条件拆窗，保证任何分支都不会永久卡住。
- (void)armHardTimeout {
    [self.timeoutTimer invalidate];
    NSTimeInterval seconds = [CLNConfig shared].launchWindowTimeoutSeconds;
    __weak typeof(self) weakSelf = self;
    self.timeoutTimer = [NSTimer scheduledTimerWithTimeInterval:seconds repeats:NO block:^(NSTimer *timer) {
        (void)timer;
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || !self.window) { return; }
        CLNLog(@"!! 超时强拆：窗口已挂 %.1fs 仍未退场", seconds);
        [self tearDownWindow:self.window reason:@"超时强拆"];
    }];
}

/// 场景生命周期监听：记录场景连接/断开/重建事件；已拆窗（suspended）后不再重建。
- (void)observeSceneLifecycle {
    if (self.sceneDisconnectObserver && self.sceneActivateObserver) { return; }
    __weak typeof(self) weakSelf = self;
    self.sceneDisconnectObserver = [NSNotificationCenter.defaultCenter
        addObserverForName:UISceneDidDisconnectNotification
                    object:nil
                     queue:NSOperationQueue.mainQueue
                usingBlock:^(NSNotification *note) {
        (void)note;
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) { return; }
        CLNLog(@"场景断开通知（suspended=%@, window=%@）", self.suspended ? @"YES" : @"NO", self.window ? @"有" : @"nil");
    }];
    self.sceneActivateObserver = [NSNotificationCenter.defaultCenter
        addObserverForName:UISceneDidActivateNotification
                    object:nil
                     queue:NSOperationQueue.mainQueue
                usingBlock:^(NSNotification *note) {
        (void)note;
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) { return; }
        if (self.suspended) {
            CLNLog(@"场景重新激活：suspended=YES，拒绝重建启动窗");
        }
    }];
}

/// 幂等拆窗：所有出口（按钮回调 / 兜底手势 / 超时 / 外部 dismiss / 场景清理）都走这里。
- (void)tearDownWindow:(UIWindow *)window reason:(NSString *)reason {
    if (!window) { return; }
    CLNLog(@"tearDown 开始：%@，superview=%@ hidden=%@ rootVC=%@", reason,
           window.superview ? @"有" : @"nil",
           window.hidden ? @"YES" : @"NO",
           window.rootViewController ? NSStringFromClass([window.rootViewController class]) : @"nil");

    [self.timeoutTimer invalidate];
    self.timeoutTimer = nil;
    [self.phaseWatchdog invalidate];
    self.phaseWatchdog = nil;
    if (self.windowTap) {
        [window removeGestureRecognizer:self.windowTap];
        self.windowTap = nil;
    }
    if (self.sceneObserver) {
        [NSNotificationCenter.defaultCenter removeObserver:self.sceneObserver];
        self.sceneObserver = nil;
    }
    if (self.sceneActivateObserver) {
        [NSNotificationCenter.defaultCenter removeObserver:self.sceneActivateObserver];
        self.sceneActivateObserver = nil;
    }
    if (self.sceneDisconnectObserver) {
        [NSNotificationCenter.defaultCenter removeObserver:self.sceneDisconnectObserver];
        self.sceneDisconnectObserver = nil;
    }

    // 拆控制器：停播放器/定时器/动画/兜底手势，释放解码管线（幂等，可重复调）
    CLNLaunchController *controller = self.controller;
    if (controller) {
        CLNSafeRun(@"prepareTeardown", ^{ [controller clnPrepareTeardown]; });
    }

    // 四步全做：断交互、隐藏、rootVC 置空、移出层级，不留悬挂窗口
    window.userInteractionEnabled = NO;
    window.hidden = YES;
    window.rootViewController = nil;
    [window removeFromSuperview];

    if (self.window == window) { self.window = nil; }
    self.controller = nil;
    self.isDismissing = NO;
    self.suspended = YES;
    CLNLog(@"tearDown 完成：superview=%@ hidden=%@", window.superview ? @"有" : @"nil", window.hidden ? @"YES" : @"NO");
}

- (UIWindowScene *)activeScene {
    UIWindowScene *fallback = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) { continue; }
        UISceneActivationState state = scene.activationState;
        if (state == UISceneActivationStateForegroundActive) { return (UIWindowScene *)scene; }
        if (!fallback) { fallback = (UIWindowScene *)scene; }
    }
    return fallback;
}

/// 启动阶段场景可能还没连上：先听通知，再按 0.2 秒轮询，3 秒还没有就走老的 AppDelegate 窗口兜底
- (void)waitForScene {
    if (self.sceneObserver) { return; }
    CLNLog(@"当前没有可用场景，等待场景激活");
    __weak typeof(self) weakSelf = self;
    self.sceneObserver = [NSNotificationCenter.defaultCenter
        addObserverForName:UISceneDidActivateNotification
                    object:nil
                     queue:NSOperationQueue.mainQueue
                usingBlock:^(NSNotification *note) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || self.window || self.suspended) { return; }
        CLNLog(@"收到场景激活通知");
        [self attachIfPossible];
    }];
    [self pollForScene];
}

- (void)pollForScene {
    if (self.window || self.isDismissing || self.suspended) { return; }
    UIWindowScene *scene = [self activeScene];
    if (scene) {
        [self attachIfPossible];
        return;
    }
    self.sceneAttempts += 1;
    if (self.sceneAttempts > 15) {
        [self legacyFallback];
        return;
    }
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) self = weakSelf;
        [self pollForScene];
    });
}

- (void)attachIfPossible {
    if (self.window || self.suspended) { return; }
    UIWindowScene *scene = [self activeScene];
    if (scene) {
        if (self.sceneObserver) {
            [NSNotificationCenter.defaultCenter removeObserver:self.sceneObserver];
            self.sceneObserver = nil;
        }
        [self presentInScene:scene];
    }
}

/// 极老的、没有 UIScene 的 App：直接建一个普通 UIWindow
- (void)legacyFallback {
    if (self.window || self.suspended || UIApplication.sharedApplication.connectedScenes.count > 0) { return; }
    CLNLog(@"走无场景兜底");
    __weak typeof(self) weakSelf = self;
    CLNSafeRun(@"legacyFallback", ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) { return; }
        CLNLaunchController *controller = [[CLNLaunchController alloc] init];
        controller.onFinish = ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) { return; }
            [self dismissWithReason:@"兜底窗口完成回调"];
        };
        CLNLaunchWindow *window = [[CLNLaunchWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
        window.windowLevel = UIWindowLevelNormal + 199;
        window.backgroundColor = UIColor.clearColor;
        window.rootViewController = controller;
        window.hidden = NO;
        self.window = window;
        self.controller = controller;
        CLNLog(@"兜底窗口已显示 %@", NSStringFromCGRect(window.bounds));
        [self attachWindowLevelFallbackTap:window];
        [self armHardTimeout];
        [self armPhaseWatchdog];
        [self observeSceneLifecycle];
        CLNLog(@"窗口计数 win=%ld", (long)[self countLaunchWindows]);
    });
}

#pragma mark - UIGestureRecognizerDelegate

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
    // R50：视频页右上角“启动画面”按钮（tag 0x434C4E01）不能被窗口级兜底 tap 抢走——
    // 否则启动页停留超过 6s 后点按钮会直接“放行进入游戏”，弹不出切换菜单。
    UIView *v = touch.view;
    while (v) {
        if (v.tag == 0x434C4E01) return NO;
        v = v.superview;
    }
    // 其余区域一律接收：保证任何视图都吞不掉这个窗口级兜底 tap。
    return YES;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
    shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    return YES;
}

@end

#pragma mark - 给 Objective-C / Logos 调用的 C 接口

void CLNLaunchShow(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        CLNLog(@"CLNLaunchShow");
        CLNSafeRun(@"CLNLaunchShow", ^{ [CLNLaunchPresenter.shared show]; });
    });
}

void CLNLaunchDismiss(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        CLNSafeRun(@"CLNLaunchDismiss", ^{ [CLNLaunchPresenter.shared dismissWithReason:@"CLNLaunchDismiss 外部接口"]; });
    });
}

void CLNLaunchSetProgress(double progress) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [CLNLaunchPresenter.shared setProgress:progress];
    });
}

void CLNLaunchNotifyReady(void) {
    CLNLaunchSetProgress(1.0);
}
