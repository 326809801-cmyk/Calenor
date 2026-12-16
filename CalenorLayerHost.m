// CalenorLayerHost.m — r7 共享透明承载窗实现（lyr2 / lyr3 同层合并）
#import "CalenorLayerHost.h"
#import "CalenorOverlay.h"

// [r7-build-fix] UIWindowLevelStatusBar 是 extern 常量而非编译期常量，不能用于 static 初值；
// 改为内联函数在运行时求值，数值与原来完全一致。
static inline UIWindowLevel CalenorLayerHostWindowLevel(void) {
    return (UIWindowLevel)(UIWindowLevelStatusBar + 15.0);
}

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
@end

@implementation CalenorLayerHost

+ (instancetype)shared {
    static CalenorLayerHost *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [[CalenorLayerHost alloc] init];
        // 内存警告：空载时彻底释放承载窗，回收图层树与 CALayer 容器
        [[NSNotificationCenter defaultCenter] addObserver:s selector:@selector(onMemoryWarning)
                                                     name:UIApplicationDidReceiveMemoryWarningNotification object:nil];
    });
    return s;
}

- (CalenorLayerHostWindow *)ensureWindow {
    UIWindowScene *scene = CalenorActiveWindowScene();
    if (_window) {
        if (scene && _window.windowScene != scene) {
            _window.windowScene = scene;
            _window.frame = scene.coordinateSpace.bounds;
        }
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
    if (scene) _window.frame = scene.coordinateSpace.bounds;
    _window.windowLevel = CalenorLayerHostWindowLevel();
    _window.backgroundColor = [UIColor clearColor];
    _window.opaque = NO;
    UIViewController *vc = [UIViewController new];
    vc.view.backgroundColor = [UIColor clearColor];
    vc.view.opaque = NO;
    _window.rootViewController = vc;
    _window.hidden = YES;
    return _window;
}

- (void)attachView:(UIView *)view {
    if (!view) return;
    UIView *root = [self ensureWindow].rootViewController.view;
    if (view.superview == root) {
        [root bringSubviewToFront:view]; // 幂等：重复 attach 只保证在最上层
    } else {
        [view removeFromSuperview];
        view.frame = root.bounds;
        view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [root addSubview:view]; // 后挂载者在上，与旧实现“后建的窗在上”一致
    }
    _window.hidden = NO; // 只 setHidden，绝不 makeKey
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
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)onMemoryWarning {
    [self releaseIfEmpty];
}

@end
