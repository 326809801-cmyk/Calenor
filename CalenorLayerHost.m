// CalenorLayerHost.m — r7 共享透明承载窗实现（lyr2 / lyr3 同层合并）
#import "CalenorLayerHost.h"
#import "CalenorOverlay.h"

// [r7-build-fix] UIWindowLevelStatusBar 是 extern 常量而非编译期常量，不能用于 static 初值；
// 改为内联函数在运行时求值，数值与原来完全一致。
static inline UIWindowLevel CalenorLayerHostWindowLevel(void) {
    return (UIWindowLevel)(UIWindowLevelStatusBar + 15.0);
}

NSNotificationName const CalenorLayerHostDidLayoutNotification = @"CalenorLayerHostDidLayout";

// 承载窗根控制器：根视图完成布局（旋转/分屏/场景尺寸变化）时广播，让 2D 歌词无需等播放状态推送即可重排。
@interface CalenorLayerHostRootViewController : UIViewController
@end
@implementation CalenorLayerHostRootViewController
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [NSNotificationCenter.defaultCenter postNotificationName:CalenorLayerHostDidLayoutNotification object:nil];
}
@end

@implementation CalenorLayerHostWindow
- (instancetype)init {
    self = [super init];
    if (self) CalenorNeuterWindowGates(self); // 与两套歌词窗一致：清 iOS26 系统穿越手势
    return self;
}
- (instancetype)initWithWindowScene:(UIWindowScene *)windowScene {
    self = [super initWithWindowScene:windowScene];
    if (self) CalenorNeuterWindowGates(self);
    return self;
}
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
#pragma unused(point, event)
    return nil; // 整窗穿透：歌词层永不拦截游戏触摸
}
@end

@interface CalenorLayerHost ()
@property (nonatomic, strong, nullable) CalenorLayerHostWindow *window;
@property (nonatomic, assign) NSInteger rebindAttempts;
@property (nonatomic, assign) BOOL rebindScheduled;
@end

@implementation CalenorLayerHost

+ (instancetype)shared {
    static CalenorLayerHost *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [[CalenorLayerHost alloc] init];
        NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
        // 内存警告：空载时彻底释放承载窗，回收图层树与 CALayer 容器
        [center addObserver:s selector:@selector(onMemoryWarning)
                        name:UIApplicationDidReceiveMemoryWarningNotification object:nil];
        // R46：启动早期 scene 未就绪时承载窗会先成为「无 scene 孤儿窗」；scene 连接/激活或 App 回前台后
        // 必须补绑并把已挂载的歌词窗重新上屏，否则 2D 歌词整窗不上屏且不会自愈（3D 因启动晚通常不受影响）。
        [center addObserver:s selector:@selector(onSceneOrAppBecameActive:)
                        name:UIApplicationDidBecomeActiveNotification object:nil];
        if (@available(iOS 13.0, *)) {
            [center addObserver:s selector:@selector(onSceneOrAppBecameActive:)
                            name:UISceneDidActivateNotification object:nil];
        }
    });
    return s;
}

// 把承载窗绑定到当前活跃 UIWindowScene 并按 scene 坐标空间校正 frame；scene 暂不可用时保持现状，等通知/重试自愈。
- (void)bindWindowToActiveScene {
    if (!_window) return;
    UIWindowScene *scene = CalenorActiveWindowScene();
    if (@available(iOS 13.0, *)) {
        if (scene && _window.windowScene != scene) {
            _window.windowScene = scene;
        } else if (!_window.windowScene) {
            UIWindowScene *late = CalenorActiveWindowScene();
            if (late) _window.windowScene = late;
        }
        if (scene && _window.windowScene == scene) {
            CGRect sb = scene.coordinateSpace.bounds;
            if (sb.size.width > 1.0 && sb.size.height > 1.0 && !CGRectEqualToRect(_window.frame, sb)) {
                _window.frame = sb;
            }
            _rebindAttempts = 0;
        }
    }
}

- (void)onSceneOrAppBecameActive:(__unused NSNotification *)note {
    __weak typeof(self) wself = self;
    void (^apply)(void) = ^{
        CalenorLayerHost *strong = wself;
        if (!strong || !strong.window) return;
        [strong bindWindowToActiveScene];
        if (strong.hasAttachedViews) strong.window.hidden = NO; // 已挂视图但窗口曾隐藏/换 scene：重新上屏
    };
    if ([NSThread isMainThread]) apply();
    else dispatch_async(dispatch_get_main_queue(), apply);
}

// 启动早期 scene 可能尚未连接/激活：无 scene 的承载窗做有限次短延迟重绑（同时有 scene 通知兜底）。
- (void)scheduleRebindIfSceneMissing {
    if (@available(iOS 13.0, *)) {
        if (_rebindScheduled || !_window || _window.windowScene != nil || !self.hasAttachedViews) return;
    } else {
        return;
    }
    if (_rebindAttempts >= 8) return;
    _rebindScheduled = YES;
    __weak typeof(self) wself = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        CalenorLayerHost *strong = wself;
        if (!strong) return;
        strong.rebindScheduled = NO;
        if (!strong.window || !strong.hasAttachedViews) return;
        strong.rebindAttempts = strong.rebindAttempts + 1;
        [strong bindWindowToActiveScene];
        if (@available(iOS 13.0, *)) {
            if (strong.window.windowScene != nil) {
                strong.window.hidden = NO;
                strong.rebindAttempts = 0;
                return;
            }
        }
        [strong scheduleRebindIfSceneMissing];
    });
}

- (CalenorLayerHostWindow *)ensureWindow {
    UIWindowScene *scene = CalenorActiveWindowScene();
    if (_window) {
        [self bindWindowToActiveScene]; // 已有窗：scene 切换/迟到绑定统一在此自愈
        return _window;
    }
    _window = scene ? [[CalenorLayerHostWindow alloc] initWithWindowScene:scene]
                    : [[CalenorLayerHostWindow alloc] initWithFrame:CalenorScreenBounds(nil)];
    // R30 项 04（R2）：承载窗首挂时补一次显式 scene 归属，与灵动岛 CalenorIslandHUD.m:234-240 对齐。
    // 原来 scene 为空时建的是无 scene 的 frame 窗，且首挂分支不再补绑 → 该窗不参与显示链，
    // 挂在它上面的 2D 歌词容器永远不上屏（3D 走别的承载窗，所以只有 2D 消失）。
    if (@available(iOS 13.0, *)) {
        if (scene) {
            _window.windowScene = scene;
        } else if (!_window.windowScene) {
            UIWindowScene *late = CalenorActiveWindowScene();
            if (late) _window.windowScene = late;
        }
    }
    [self bindWindowToActiveScene];
    _window.windowLevel = CalenorLayerHostWindowLevel();
    _window.backgroundColor = [UIColor clearColor];
    _window.opaque = NO;
    UIViewController *vc = [CalenorLayerHostRootViewController new];
    vc.view.backgroundColor = [UIColor clearColor];
    vc.view.opaque = NO;
    _window.rootViewController = vc;
    _window.hidden = YES;
    return _window;
}

- (void)attachView:(UIView *)view {
    if (!view) return;
    CalenorLayerHostWindow *win = [self ensureWindow];
    UIView *root = win.rootViewController.view;
    if (view.superview == root) {
        [root bringSubviewToFront:view]; // 幂等：重复 attach 只保证在最上层
    } else {
        [view removeFromSuperview];
        view.frame = root.bounds;
        view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [root addSubview:view]; // 后挂载者在上，与旧实现“后建的窗在上”一致
    }
    win.hidden = NO; // 只 setHidden，绝不 makeKey
    [self scheduleRebindIfSceneMissing];
}

- (void)detachView:(UIView *)view {
    if (!view) return;
    [view removeFromSuperview];
    if (_window && _window.rootViewController.view.subviews.count == 0) {
        _window.hidden = YES; // 空载即隐藏：退出合成，零 GPU 占用
    }
}

- (BOOL)hasAttachedViews {
    return _window && _window.rootViewController.view.subviews.count > 0;
}

- (void)releaseIfEmpty {
    if (self.hasAttachedViews) return;
    _window.rootViewController = nil;
    _window.hidden = YES;
    _window = nil;
    _rebindAttempts = 0;
    _rebindScheduled = NO;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)onMemoryWarning {
    [self releaseIfEmpty];
}

@end
