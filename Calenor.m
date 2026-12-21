#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import "CalenorMod.h"
#import "CalenorOverlay.h"
#import "CalenorMenuPanel.h"
#import "CalenorFPSHUD.h"
#import "CalenorCPSHUD.h"
#import "CalenorTheme.h"          // v1.7.0：液态玻璃收尾层
#import "CalenorPlaybackStore.h"  // v1.7.0：悬浮球播放时显示音乐封面
#import "CalenorClientVAN.h"
#import "CalenorConfig.h"
#import "CalenorUISfx.h"
#import "CalenorWorldLyrics.h"
#import "CalenorLyricMode.h" // r21：歌词模式单选
#import "CalenorEnvironmentProbe.h"
#import "CalenorDangoWelcome.h"
#import "CalenorDangoSelfCheck.h" // -40 R11：面板无关启动探针，登录界面也能落版本/欢迎窗取证
#import "CalenorCrashDump.h" // P0：链式异常/崩溃信号落盘取证（不吞崩溃、保留旧 handler）
#import "CalenorBuildInfo.h" // P0：运行时读取当前已加载 dylib 的 LC_UUID，区分旧包/新包
#import "MGSettings.h"
#import "MGBlurEngine.h"
#import "CalenorSelectionOutline.h" // R30 项 21：轮廓钩子必须在游戏编译/链接世界 program 之前就位
#import "QuickChatManager.h" // R31：快捷发言悬浮按钮（安装幂等，主线程）
// v1.1.1-hotfix：音乐播放悬浮窗 CalenorMusicPanel 应用户要求整体移出编译（右侧悬浮窗关不掉且已废弃）；
// 源码保留在 work/dylib_plugin/deprecated_src/ 可恢复，后续在线音乐重构时再重做，故此处不再 import。

#define INCBIN_SILENCE_BITCODE_WARNING 1
#include "incbin.h"

// ================== 辅助函数 ==================
@class FloatingBallWindow;

static BOOL CalenorMainWindowValid(UIWindow *window) {
    if (!window || CalenorIsPluginWindow(window) || window.hidden || !window.rootViewController) return NO;
    if (@available(iOS 13.0, *)) {
        UIWindowScene *scene = window.windowScene;
        if (scene && scene.activationState != UISceneActivationStateForegroundActive) return NO;
    }
    return YES;
}

UIWindow* mainAppWindow(void) {
    UIWindow *foundWindow = nil;
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (scene.activationState == UISceneActivationStateForegroundActive && [scene isKindOfClass:[UIWindowScene class]]) {
                UIWindowScene *windowScene = (UIWindowScene *)scene;
                for (UIWindow *window in windowScene.windows) {
                    // v1.1.1-hotfix：必须排除“全部插件窗”。旧代码只排除 FloatingBallWindow，
                    // 菜单 dismiss 瞬间菜单窗仍是 keyWindow，会被当成游戏主窗返回，随后对已 hidden 的菜单窗
                    // makeKeyWindow，key 未真正归还游戏，可能造成登录界面输入框/按钮焦点与触摸路由异常。
                    if (window.isKeyWindow && CalenorMainWindowValid(window)) {
                        foundWindow = window;
                        break;
                    }
                }
                if (foundWindow) break;
            }
        }
    }
    if (!foundWindow) {
        for (UIWindow *window in [UIApplication sharedApplication].windows) {
            // 兜底不要求 isKeyWindow（菜单刚 resign 游戏 key 时游戏窗可能暂不是 key），只取前台可见、有 rootVC 的非插件窗。
            if (CalenorMainWindowValid(window)) {
                foundWindow = window;
                break;
            }
        }
    }
    return foundWindow;
}

CGFloat statusBarHeight(void) {
    if (@available(iOS 13.0, *)) {
        UIWindowScene *windowScene = (UIWindowScene *)mainAppWindow().windowScene;
        return windowScene.statusBarManager.statusBarFrame.size.height;
    }
    return 20.0;
}

// ================== 图片嵌入 ==================
INCBIN(yxFloatIcon, "Calenor_textures/Calenor-FloatingBall.png");

UIImage* yx_imageFromIncbin(const void* data, size_t len) {
    NSData *d = [NSData dataWithBytes:data length:len];
    return [UIImage imageWithData:d];
}

// v1.9.4：悬浮球同款自定义头像（灵动岛空闲性能条复用；INCBIN 尺寸是本编译单元宏，故由此处代取）
UIImage *CalenorSharedAvatarImage(void) {
    static UIImage *img = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ img = yx_imageFromIncbin(gyxFloatIconData, gyxFloatIconSize); });
    return img;
}

// ================== Toast & HUD ==================
@interface CalenorToastView : UIView
+ (void)showToast:(NSString *)message isError:(BOOL)isError;
@end
@implementation CalenorToastView
+ (void)showToast:(NSString *)message isError:(BOOL)isError {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *keyWindow = mainAppWindow();
        UILabel *label = [[UILabel alloc] init];
        label.text = message;
        label.textColor = [UIColor whiteColor];
        label.backgroundColor = isError ? [UIColor colorWithRed:0.9 green:0.2 blue:0.2 alpha:0.9] : [UIColor colorWithWhite:0.2 alpha:0.9];
        label.font = [UIFont systemFontOfSize:14];
        label.textAlignment = NSTextAlignmentCenter;
        label.numberOfLines = 0;
        label.layer.cornerRadius = 8;
        label.clipsToBounds = YES;
        [label sizeToFit];
        CGFloat width = MIN(label.frame.size.width + 20, keyWindow.bounds.size.width - 40);
        label.frame = CGRectMake(0, 0, width, label.frame.size.height + 12);
        label.center = CGPointMake(keyWindow.bounds.size.width - 20 - width/2, keyWindow.bounds.size.height - 80);
        label.alpha = 0;
        [keyWindow addSubview:label];
        [UIView animateWithDuration:0.2 animations:^{ label.alpha = 1; } completion:^(BOOL finished) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [UIView animateWithDuration:0.2 animations:^{ label.alpha = 0; } completion:^(BOOL finished) { [label removeFromSuperview]; }];
            });
        }];
    });
}
@end

// ================== 悬浮球窗口 ==================
@interface FloatingBallView : UIView
@property (nonatomic, strong) UIImageView *iconView;
@end
@implementation FloatingBallView {
    UIImage *_avatarImage; // 用户自定义头像（唯一球面内容；v1.8.0 起不再同步音乐封面）
}
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor colorWithWhite:0.1 alpha:0.7];
        self.layer.cornerRadius = 11; // v1.8.0：球再缩至 44pt（用户要求更小），圆角同步 13→11
        self.clipsToBounds = YES;
        _avatarImage = yx_imageFromIncbin(gyxFloatIconData, gyxFloatIconSize);
        self.iconView = [[UIImageView alloc] initWithImage:_avatarImage];
        // 魔改：自定义悬浮球头像为正方形资源，铺满 54x54 圆角球（AspectFill 兜底、源为正方不变形）；
        // 保留 FloatingBallView 深色底作为图片万一解码失败时的兜底，cornerRadius+clipsToBounds 负责圆角裁剪。
        self.iconView.contentMode = UIViewContentModeScaleAspectFill;
        self.iconView.frame = self.bounds;
        self.iconView.clipsToBounds = YES;
        [self addSubview:self.iconView];
        // v1.7.0：液态玻璃收尾层（顶部高光+亮边+内阴影，静态 CALayer 零每帧开销）
        CalenorThemeApplyLiquidFinish(self, 11.0);
        // v1.8.0（用户拍板）：不再订阅播放状态同步封面，球面恒为头像——图标稳定、省一次网络加载。
    }
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    self.iconView.frame = self.bounds; // 魔改：头像铺满球
    CalenorThemeApplyLiquidFinish(self, 11.0); // bounds 变化后收尾层路径跟随
}
@end

// v1.0.4：App/Scene 激活通知补触发（C 函数定义在文件尾启动区），让球在夜辰外层启动器等早期界面也能尽快尝试显示
static void CalenorBootPoke(void);

@interface FloatingBallWindow : UIWindow
@property (nonatomic, strong) FloatingBallView *ballView;
- (void)show;
- (void)hide;
- (void)yx_clampBallToVisibleArea;
+ (void)yx_installBootObservers;
+ (void)yx_removeBootObservers;
+ (void)yx_bootPokeNote;
@end

@implementation FloatingBallWindow {
    CGPoint touchStart;
    CGPoint originalCenter;
}
static FloatingBallWindow *sharedWindow = nil;

+ (void)load {
    // L0：dyld 载入本镜像、初始化 ObjC 类时回调（早于 main）。此处不碰 UIApplication/UIScreen，避免早期调用风险。
}

+ (instancetype)shared {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // v1.0.4 对照同机实测可显示插件(AR)与本项目 CalenorCreateOverlayWindow 的一致做法：
        // 优先 initWithWindowScene:（iOS13+ 与 scene 生命周期正确关联），取不到 scene 再用屏幕 bounds 走 frame 兜底。
        UIWindowScene *yxBallScene = CalenorActiveWindowScene();
        if (yxBallScene != nil) {
            sharedWindow = [[FloatingBallWindow alloc] initWithWindowScene:yxBallScene];
        } else {
            sharedWindow = [[FloatingBallWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
        }
        // v1.9.2.1 触控修复：球窗由“全屏透明容器窗”改为 68x68 小窗（44pt 球 + 四周 12pt 热区）。
        // 游戏触摸不再经过一整块全屏穿透层，iOS26 系统穿越手势（多指断触/点击延迟主要嫌疑）不再介入球外区域。
        sharedWindow.frame = CGRectMake(0, 0, 44.0 + 24.0, 44.0 + 24.0);
        // 第一批修复：球层级提到 Alert 之上（原 StatusBar+100≈1100 低于 Alert≈2000，可能被客户端高层级窗盖住）
        sharedWindow.windowLevel = UIWindowLevelAlert + 50;
        sharedWindow.backgroundColor = [UIColor clearColor];
        sharedWindow.opaque = NO;
        sharedWindow.userInteractionEnabled = YES;
        if (yxBallScene && sharedWindow.windowScene == nil) sharedWindow.windowScene = yxBallScene;
        // iOS13+ 独立 UIWindow 设置 rootViewController 后由 rootVC.view 全屏承载并参与旋转布局；旧球窗缺 rootVC 是不上屏高概率原因之一。
        UIViewController *yxBallRootVC = [[UIViewController alloc] init];
        yxBallRootVC.view.backgroundColor = [UIColor clearColor];
        yxBallRootVC.view.opaque = NO;
        yxBallRootVC.view.userInteractionEnabled = YES;
        sharedWindow.rootViewController = yxBallRootVC;
        NSLog(@"[CalenorBoot] FloatingBallWindow 已创建 frame=%@ level=%.0f scene=%@ rootVC=%@ connectedScenes=%lu",
              NSStringFromCGRect(sharedWindow.frame), sharedWindow.windowLevel,
              sharedWindow.windowScene ? @"bound" : @"nil(待bootstrap补绑)",
              NSStringFromClass([yxBallRootVC class]),
              (unsigned long)[UIApplication sharedApplication].connectedScenes.count);
        // 球固定 44x44（v1.8.0 缩小 54→44）；v1.9.2.1 起窗缩小为 68x68，球钉在窗内 (12,12)，拖动=移动整个小窗。
        FloatingBallView *ball = [[FloatingBallView alloc] initWithFrame:CGRectMake(12, 12, 44, 44)];
        sharedWindow.ballView = ball;
        [yxBallRootVC.view addSubview:ball];
        ball.autoresizingMask = UIViewAutoresizingNone;
        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:sharedWindow action:@selector(handlePan:)];
        [ball addGestureRecognizer:pan];
        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:sharedWindow action:@selector(handleTap)];
        [ball addGestureRecognizer:tap];
        [[NSNotificationCenter defaultCenter] addObserver:sharedWindow
                                                 selector:@selector(yx_clampBallToVisibleArea)
                                                     name:UIDeviceOrientationDidChangeNotification object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:sharedWindow
                                                 selector:@selector(yx_clampBallToVisibleArea)
                                                     name:UISceneDidActivateNotification object:nil];
        // 球位置统一走 Config（plist 单一来源；旧 FB_X/FB_Y 仅由 Config 一次性回退读取，此处不再直写旧键）。
        CGPoint savedPos = [[CalenorConfig shared] ballPosition];
        CGRect visible = CalenorHUDVisibleBounds(yxBallRootVC.view);
        CGFloat hw = sharedWindow.frame.size.width / 2.0, hh = sharedWindow.frame.size.height / 2.0;
        if (savedPos.x > 1.0 || savedPos.y > 1.0) {
            sharedWindow.center = CGPointMake(MAX(CGRectGetMinX(visible) + hw, MIN(CGRectGetMaxX(visible) - hw, savedPos.x)),
                                              MAX(CGRectGetMinY(visible) + hh, MIN(CGRectGetMaxY(visible) - hh, savedPos.y)));
        } else {
            sharedWindow.center = CGPointMake(CGRectGetMinX(visible) + hw + 4.0, CGRectGetMinY(visible) + 120.0 + hh);
        }
        [sharedWindow yx_clampBallToVisibleArea];
    });
    return sharedWindow;
}

- (void)yx_clampBallToVisibleArea {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self yx_clampBallToVisibleArea]; });
        return;
    }
    __weak typeof(self) wself = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.08 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(wself) s = wself;
        if (!s || !s.ballView) return;
        UIView *ref = s.rootViewController.view ?: s;
        CGRect visible = CalenorHUDVisibleBounds(ref);
        CGFloat hw = s.frame.size.width / 2.0, hh = s.frame.size.height / 2.0;
        CGFloat minX = CGRectGetMinX(visible) + hw, maxX = CGRectGetMaxX(visible) - hw;
        CGFloat minY = CGRectGetMinY(visible) + hh, maxY = CGRectGetMaxY(visible) - hh;
        if (minX > maxX) minX = maxX = CGRectGetMidX(visible);
        if (minY > maxY) minY = maxY = CGRectGetMidY(visible);
        CGPoint c = s.center;
        c.x = MAX(minX, MIN(maxX, c.x));
        c.y = MAX(minY, MIN(maxY, c.y));
        if (!CGPointEqualToPoint(c, s.center)) {
            s.center = c;
            [[CalenorConfig shared] setBallPosition:c];
        }
    });
}

- (void)show {
    if (self.windowScene == nil) {
        UIWindowScene *s = CalenorActiveWindowScene();
        if (s) self.windowScene = s; // 显示前最后一次判空补绑，不改原有显示策略
    }
    // v1.0.4 显示前兜底：确保 rootVC 与球的承载视图存在，并把全屏容器 bounds 同步到当前 screen（应对启动早期 bounds 未稳定）
    if (self.rootViewController == nil) {
        UIViewController *rvc = [[UIViewController alloc] init];
        rvc.view.backgroundColor = [UIColor clearColor];
        self.rootViewController = rvc;
    }
    UIView *container = self.rootViewController.view ?: self;
    if (self.ballView && self.ballView.superview != container) {
        [container addSubview:self.ballView];
    }
    // v1.9.2.1：小窗保持 68x68 不再铺满全屏；按存档位置摆放并夹回屏幕内
    if (!CGRectEqualToRect(self.frame, CGRectMake(0, 0, 68, 68))) {
        self.frame = CGRectMake(0, 0, 68, 68);
    }
    CGPoint savedPos = [[CalenorConfig shared] ballPosition];
    if (savedPos.x > 1.0 || savedPos.y > 1.0) {
        self.center = savedPos;
    }
    [self yx_clampBallToVisibleArea];
    CalenorNeuterWindowGates(self); // v1.9.2.1：清系统穿越手势
    self.hidden = NO; // 与对照样本一致：仅 hidden=NO 上屏，不调用 makeKeyAndVisible，避免抢占游戏键盘/触摸路由
}
- (void)hide { self.hidden = YES; }

// v1.0.4 通知驱动补触发：App 变活跃 / Scene 激活时若启动未完成就补一次 bootstrap；首次成功后由启动器统一移除监听。
+ (void)yx_installBootObservers {
    static BOOL installed = NO;
    if (installed) return;
    installed = YES;
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserver:self selector:@selector(yx_bootPokeNote) name:UIApplicationDidBecomeActiveNotification object:nil];
    [nc addObserver:self selector:@selector(yx_bootPokeNote) name:UISceneDidActivateNotification object:nil];
}
+ (void)yx_removeBootObservers {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}
+ (void)yx_bootPokeNote {
    CalenorBootPoke();
}

- (void)handlePan:(UIPanGestureRecognizer *)gesture {
    // v1.9.2.1：球窗为 68x68 小窗，拖动=移动整窗 center；球在窗内固定 (12,12)。坐标一律屏幕坐标。
    UIView *ref = self.rootViewController.view ?: self;
    CGRect visible = CalenorHUDVisibleBounds(ref);
    CGFloat halfW = self.frame.size.width / 2.0;
    CGFloat halfH = self.frame.size.height / 2.0;
    CGFloat minX = CGRectGetMinX(visible) + halfW, maxX = CGRectGetMaxX(visible) - halfW;
    CGFloat minY = CGRectGetMinY(visible) + halfH, maxY = CGRectGetMaxY(visible) - halfH;
    if (minX > maxX) minX = maxX = CGRectGetMidX(visible);
    if (minY > maxY) minY = maxY = CGRectGetMidY(visible);
    if (gesture.state == UIGestureRecognizerStateBegan) {
        originalCenter = self.center;
    } else if (gesture.state == UIGestureRecognizerStateChanged) {
        CGPoint translation = [gesture translationInView:gesture.view];
        CGPoint newCenter = CGPointMake(originalCenter.x + translation.x, originalCenter.y + translation.y);
        newCenter.x = MAX(minX, MIN(maxX, newCenter.x));
        newCenter.y = MAX(minY, MIN(maxY, newCenter.y));
        self.center = newCenter;
    } else if (gesture.state == UIGestureRecognizerStateEnded || gesture.state == UIGestureRecognizerStateCancelled) {
        CGPoint center = self.center;
        center.x = (center.x < CGRectGetMidX(visible)) ? minX : maxX; // 松手吸附左右边
        center.y = MAX(minY, MIN(maxY, center.y));
        [UIView animateWithDuration:0.2 animations:^{ self.center = center; }];
        [[CalenorConfig shared] setBallPosition:center];
    }
}
- (void)handleTap {
    [UIView animateWithDuration:0.1 animations:^{
        self.ballView.transform = CGAffineTransformMakeScale(0.9, 0.9);
    } completion:^(BOOL finished) {
        [UIView animateWithDuration:0.1 animations:^{
            self.ballView.transform = CGAffineTransformIdentity;
        }];
    }];
    [CalenorUISfx play:CalenorSfxOpen]; // R23：点悬浮球打开面板也要有声
    // 魔改：点悬浮球打开主控制面板。
    // v1.1.3-clean：资源注入器菜单入口，以及本文件内 MainViewController/五大 VC/注入辅助函数与常量，
    // 已应用户“底层代码也删干净”的要求全部物理删除；当前插件仅保留悬浮球、控制台、FPS/CPS 与配置持久化。
    [CalenorMenuPanel show];
}
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    // v1.0.4：球窗是全屏透明容器，只有触摸落在悬浮球热区内才接收，其余一律返回 nil 穿透给下层游戏窗口。
    if (self.hidden || self.alpha <= 0.01 || !self.userInteractionEnabled ||
        self.ballView == nil || self.ballView.hidden || self.ballView.alpha <= 0.01 ||
        self.ballView.window != self) {
        return nil;
    }
    CGRect ballRectInWindow = [self convertRect:self.ballView.bounds fromView:self.ballView];
    CGRect hotRect = CGRectInset(ballRectInWindow, -12.0, -12.0); // 四周外扩 12pt 方便手指点按
    if (CGRectContainsPoint(hotRect, point)) {
        UIView *hit = [super hitTest:point withEvent:event]; // 正常沿 rootVC.view -> ballView/其子视图 命中
        return hit ?: self.ballView;
    }
    return nil;
}
@end

// ================== 入口 ==================
// 第一批紧急修复：悬浮球启动器（主线程 + scene 就绪判断 + 有限次延迟重试 + scene 补绑 + HUD 只恢复一次）。
static NSUInteger g_yxBootAttempt = 0;
static BOOL g_yxBootFinished = NO;
static void CalenorDeferredWarmup(NSUInteger tries) {
    BOOL launchVisible = NO;
    for (UIWindow *bw in [UIApplication sharedApplication].windows) {
        if (!bw.hidden && [NSStringFromClass([bw class]) isEqualToString:@"CLNLaunchWindow"]) { launchVisible = YES; break; }
    }
    if (launchVisible && tries < 30) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ CalenorDeferredWarmup(tries + 1); });
        return;
    }
    [CalenorMenuPanel warmUpIfNeeded];
    [[CalenorTheme shared] prewarmNativeGlassIfNeeded];
}
static void CalenorBootstrapTick(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ CalenorBootstrapTick(); });
        return;
    }
    if (g_yxBootFinished) return;
    g_yxBootAttempt++;
    // R61：首次 boot 仅在没有现存启动页窗口时清掉上次崩溃残留的“启动页激活”标记。
    // 旧实现无条件清零：若本次启动页已在屏（viewWillAppear 刚置 YES），会被当成上次残留清掉，
    // 导致启动页上方又弹出悬浮球（观感像“两个动画”/启动页被打断）。
    if (g_yxBootAttempt == 1) {
        BOOL hasLaunchWindow = NO;
        for (UIWindow *bw in [UIApplication sharedApplication].windows) {
            if (!bw.hidden && [NSStringFromClass([bw class]) isEqualToString:@"CLNLaunchWindow"]) {
                hasLaunchWindow = YES;
                break;
            }
        }
        if (!hasLaunchWindow) {
            [[NSUserDefaults standardUserDefaults] setBool:NO forKey:@"calenor_launch_active"];
        }
    }
    FloatingBallWindow *w = [FloatingBallWindow shared];
    UIWindowScene *scene = CalenorActiveWindowScene();
    if (scene && w.windowScene == nil) {
        w.windowScene = scene;
        NSLog(@"[CalenorBoot] 第 %lu 次尝试：补绑 windowScene", (unsigned long)g_yxBootAttempt);
    }
    BOOL ready = (w.windowScene != nil);
    if (ready || g_yxBootAttempt >= 8) {
        // [r6] 尊重"隐藏悬浮球"持久化：启动不弹球（配置由设置页开关写入）。
        // R56：启动页进行中同样不补显悬浮球（启动页自己负责隐藏/退场恢复），避免头像叠在启动画面上。
        if ([[CalenorConfig shared] boolForKey:@"fb_hidden" default:NO]
            || [[NSUserDefaults standardUserDefaults] boolForKey:@"calenor_launch_active"]) {
            [w hide];
        } else {
            [w show];
        }
        g_yxBootFinished = YES;
        [FloatingBallWindow yx_removeBootObservers]; // v1.0.4：首次成功显示后注销激活监听，不做常驻通知
        CalenorConfig *cfg = [CalenorConfig shared];
        if (cfg.fpsEnabled) { [[CalenorFPSHUDManager shared] setEnabled:YES]; NSLog(@"[CalenorBoot] 恢复 FPS HUD"); }
        if (cfg.cpsEnabled) { [[CalenorCPSHUDManager shared] setEnabled:YES]; NSLog(@"[CalenorBoot] 恢复 CPS HUD"); }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            // 启动页还在屏时不要在主线程/GPU 上重建菜单与预热玻璃，避免与加载→视频/铺开动画争用造成卡顿。
            CalenorDeferredWarmup(0);
        });
        NSLog(@"[CalenorBoot] 悬浮球启动完成（%@）attempt=%lu frame=%@ hidden=%d scene=%@ appWindows=%lu",
              ready ? @"scene-ready" : @"scene-nil-fallback",
              (unsigned long)g_yxBootAttempt, NSStringFromCGRect(w.frame), w.hidden,
              w.windowScene ? @"yes" : @"nil",
              (unsigned long)[UIApplication sharedApplication].windows.count);
    } else {
        NSLog(@"[CalenorBoot] windowScene 暂不可用，1s 后重试（%lu/8）connectedScenes=%lu",
              (unsigned long)g_yxBootAttempt,
              (unsigned long)[UIApplication sharedApplication].connectedScenes.count);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ CalenorBootstrapTick(); });
    }
}

// v1.0.4：激活通知回调（前向声明在 FloatingBallWindow 接口前）。非主线程先切主线程；已完成则确保监听移除。
static void CalenorBootPoke(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ CalenorBootPoke(); });
        return;
    }
    if (g_yxBootFinished) {
        [FloatingBallWindow yx_removeBootObservers];
        return;
    }
    CalenorBootstrapTick();
}

// v1.9.2.1 触控诊断：启动后快照窗口栈 + 清除插件窗系统穿越手势，写入沙盒 Documents/yx_boot_diag.txt
static void CalenorBootTouchDiag(void) {
    @try {
        NSMutableString *log = [NSMutableString string];
        [log appendFormat:@"version=%@ proc=%@ scenes=%lu\n",
         Calenor_MOD_VERSION, [NSProcessInfo processInfo].processName,
         (unsigned long)[UIApplication sharedApplication].connectedScenes.count];
        NSArray *all = [UIApplication sharedApplication].windows;
        for (UIWindow *w in all) {
            NSString *cn = NSStringFromClass([w class]);
            BOOL pluginWin = CalenorIsPluginWindow(w) || [cn hasPrefix:CLN_PRIVATE_CLASS_PREFIX] || [cn hasPrefix:CLN_PRIVATE_BALL_PREFIX];
            if (pluginWin) CalenorNeuterWindowGates(w); // 只清插件窗，绝不动游戏自己的窗
            [log appendFormat:@"W: cls=%@ frame=%@ lvl=%.0f hid=%d alpha=%.2f uie=%d key=%d scene=%d\n",
             cn, NSStringFromCGRect(w.frame), w.windowLevel, w.hidden, w.alpha,
             w.userInteractionEnabled, w.isKeyWindow, w.windowScene != nil];
        }
        NSArray *paths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
        if (paths.count > 0) {
            NSString *p = [paths[0] stringByAppendingPathComponent:@"yx_boot_diag.txt"];
            [log writeToFile:p atomically:YES encoding:NSUTF8StringEncoding error:nil];
        }
        NSLog(@"[CalenorBoot] touch diag: %lu windows", (unsigned long)all.count);
    } @catch (__unused NSException *e) {}
}

__attribute__((constructor)) static void init() {
    // 第一批修复（可观测性）：constructor 一进来就打点——只要 dylib 被 dyld 加载，控制台就会输出此行（过滤关键字 CalenorBoot）。
    NSLog(@"[CalenorBoot] === dylib constructor 已执行（库已被 dyld 加载）mod=%@ deb=%@ process=%@ mainThread=%d bundleID=%@ ===",
          Calenor_MOD_VERSION, Calenor_DEB_VERSION, [NSProcessInfo processInfo].processName, [NSThread isMainThread],
          [[NSBundle mainBundle] bundleIdentifier] ?: @"(nil)");
    // P0：一次性记录当前实际加载镜像的 UUID/完整路径/位置归类；无自检 UI 时凭此行区分旧包残留。
    NSLog(@"[CalenorBoot] Calenor loaded uuid=%@ image=%@ path=%@ location=%@ slide=0x%llx",
          [NSString stringWithUTF8String:CalenorBuildInfoUUID()],
          [NSString stringWithUTF8String:CalenorBuildInfoImageName()],
          [NSString stringWithUTF8String:CalenorBuildInfoImageFullPath()],
          [NSString stringWithUTF8String:CalenorBuildInfoImageLocation()],
          CalenorBuildInfoImageSlide());
    CalenorCrashDumpInstall(); // P0：尽早挂链式崩溃取证，后续短路/启动链上的崩溃也能落盘
    // R30 项 21（RC-2）：轮廓 GLES 钩子必须早于游戏世界 program 的编译/链接事件挂上。
    // 旧实现只在用户打开辅助功能页 / 3s 自检探针时才惰性 Install，此时候选 program 早已链接完毕，
    // 钩子再也观测不到源码与链接事件 → 签名恒 none、路由恒 unadapted、绘制恒 0 次。
    // Install() 幂等（dispatch_once），只解析符号 + 读配置 + 置位，不触碰渲染，放在 constructor 最安全。
    CalenorSelectionOutlineInstall();
    // v1.1.3-clean：原材质注入器时间锁与全部注入器代码已应用户要求物理删除；constructor 只保留配置读取与悬浮球启动链。
    CalenorConfig *yxConfig = [CalenorConfig shared];
    BOOL yxPlistExists = [[NSFileManager defaultManager] fileExistsAtPath:yxConfig.plistPath];
    NSLog(@"[CalenorBoot] config path=%@ exists=%d disabled=%d fps=%d cps=%d",
          yxConfig.plistPath, yxPlistExists, yxConfig.pluginDisabled, yxConfig.fpsEnabled, yxConfig.cpsEnabled);
    if (yxConfig.pluginDisabled) {
        NSLog(@"[CalenorBoot] plugin_disabled=YES：constructor 短路，不显示悬浮窗/不装 hook/不起刷新。恢复：上面 path 的 plist 改 plugin_disabled=0 后重启 App。");
        return; // 安全模式短路
    }
    // R134：恢复启动时创建资源注入目录——旧版删掉后，新容器/重签/覆盖安装后 MCPacks 等不会自动出现。
    {
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        if (docs.length) {
            for (NSString *sub in @[@"MCPacks", @"MCP_plugins", @"Skin_packs", @"Calenor_Music"]) {
                NSString *dir = [docs stringByAppendingPathComponent:sub];
                if (![fm fileExistsAtPath:dir]) [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
            }
        }
    }

    // R146：先恢复上次中断的客户端切换（journal 回滚/补齐），再应用待切换项（在游戏读取资源包之前）
    {
        NSDictionary *rec = [[CalenorClientVANManager shared] recoverInterruptedSwitch];
        NSLog(@"[CalenorVAN] startup recover: %@ (recovered=%d repaired=%d)",
              rec[@"message"] ?: @"", [rec[@"recovered"] boolValue], [rec[@"repaired"] boolValue]);
    }
    // R139：最早期应用待切换客户端 VAN（在游戏读取资源包之前）
    {
        NSDictionary *vr = [[CalenorClientVANManager shared] applyPendingIfNeeded];
        NSLog(@"[CalenorVAN] startup apply: %@", vr[@"message"] ?: @"");
    }
    // R146：启动 3 秒后后台跑一次客户端切换自检（只动 _selftest 假目录，不碰真实资源）
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSDictionary *st = [[CalenorClientVANManager shared] runSwitchSelfTest];
            NSLog(@"[CalenorVAN] selftest result ok=%d detail=%@", [st[@"ok"] boolValue], st[@"detail"] ?: @"");
        });
    });
    [yxConfig saveNow]; // 首次启动生成 config.plist，便于用户查找与紧急禁用恢复

    // r21：3D 世界歌词不再在 constructor 直接装配。歌词模式（关/2D/2.5D/3D）
    // 由 CalenorLyricMode 在启动后统一单选恢复，保证任意时刻只有一套歌词持有资源。
    // 第一批修复：0.5s 后进入带 scene 就绪重试的启动器（原单次 show 在慢启动/多 scene 下可能不显示）
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [CalenorUISfx installGlobalTapHook]; // R21：UIControl 点按兜底补声（只接管插件高层级窗）
        CalenorBootstrapTick();
        [[CalenorEnvironmentProbe shared] startIfNeeded];
        [[CalenorDangoWelcome shared] install];
        if ([MGSettings sharedSettings].masterEnabled) {
            [[MGBlurEngine sharedEngine] start]; // 恢复用户开关；默认关闭，性能模式走降采样质量档
        }
        [CalenorDangoSelfCheck scheduleBootProbe]; // -40 R11：不依赖音乐面板的启动探针
        [[QuickChatManager shared] installIfNeeded]; // R31：快捷发言悬浮层 + 恢复持久化按钮（主线程，幂等）
    });
    // v1.9.2.1 触控修复：启动 3s 后统一再清一遍插件窗系统穿越手势 + 写窗口栈快照（供触控异常取证）
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        CalenorBootTouchDiag();
    });
    // v1.0.4：再挂“App 变活跃 / Scene 激活”通知尽早补一次显示（通知驱动，首次成功即注销，非常驻轮询）
    [FloatingBallWindow yx_installBootObservers];
}
