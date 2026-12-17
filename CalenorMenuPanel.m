// CalenorMenuPanel.m — v1.2.0-ui-preview 主控制台：window/卡片生命周期保持不变（show/dismiss/拖动/关闭归还 keyWindow），
// 内容层整体替换为 CalenorConsoleUI（左侧窄导航 + 同一容器五页淡入位移切换）；面板材质由 CalenorTheme 液态玻璃四档驱动。
// 红线：不新增常驻全屏交互 window；唯一 makeKeyAndVisible 仍在本类 show；dismiss 归还宿主 keyWindow 逻辑不回退；
// 不碰注入/Filter/Hook 入口；FPS/CPS 采集逻辑不在本轮修改。
#import "CalenorMod.h"
#import "CalenorOverlay.h"
#import "CalenorMenuPanel.h"
#import "CalenorFPSHUD.h"
#import "CalenorCPSHUD.h"
#import "CalenorTheme.h"
#import "CalenorConsoleUI.h"
#import "CalenorWorldLyrics.h" // r24：完全禁用时停真 3D 歌词
#import "CalenorChatLyrics.h" // v1.9.4：2D 聊天栏歌词（面板抑制/禁用与 3D 同步）
#import "CalenorLyricMode.h" // r21：歌词模式单选
#import "CalenorPerfLog.h"
#import "CalenorPlayerEngine.h"  // v1.6.0：完全禁用时停播放释放会话
#import "CalenorIslandHUD.h"     // v1.8.0：面板打开期间抑制灵动岛
#import "CalenorUISfx.h"         // r6：面板开合音效
#import "CalenorPerfLog.h"       // r7：面板开合耗时进入性能日志（验证 HANG 改善）
#import <QuartzCore/QuartzCore.h>
#import <PhotosUI/PhotosUI.h> // v1.9.0：自定义面板背景（相册选图）
#import <ImageIO/ImageIO.h>
#import "CalenorPanelBackdropBlur.h" // R27 追加1：面板背后全局背景轻模糊（快照方案，默认关）

@class CalenorMenuPanel;
@interface CalenorMenuPanel (R10Geometry)
- (void)onWindowGeometryChanged:(id)sender;
@end

// 透明布局探针：窗口 bounds 变化（旋转/分屏/安全区）时异步重排一次，不接收触摸。
@interface CalenorMenuGeometryProbe : UIView
@property (nonatomic, weak) CalenorMenuPanel *panel;
@end
@implementation CalenorMenuGeometryProbe
- (void)layoutSubviews {
    [super layoutSubviews];
    [self.panel onWindowGeometryChanged:self];
}
@end

// 以下类/函数定义在 Calenor.m（同一 dylib），本编译单元补声明即可链接。
@interface FloatingBallWindow : UIWindow
+ (instancetype)shared;
- (void)show;
- (void)hide;
@end
@interface CalenorToastView : UIView
+ (void)showToast:(NSString *)message isError:(BOOL)isError;
@end
UIWindow *mainAppWindow(void); // Calenor.m 全局函数，菜单关闭后把 keyWindow 还给游戏（只调用，不改其实现）
// F5：硬件优先手机判定（Core.m 实现，同一 dylib）；仅手机 frame 缩放门控调用，不引整套 Internal.h。
extern BOOL DgIsPhone(void);

#define kCalenorMenuWindowLevel ((UIWindowLevel)(UIWindowLevelAlert + 30.0))
#define kCalenorMenuTitleH 48.0
#define kCalenorMusicDragStripH 26.0
// 标题栏文案仍待 MainAgent 确认；集中常量，确认后只改此处。
static NSString *const kCalenorMusicTitleText = @"Calenor 音乐"; // -37 J12/G2 D-TITLE-ZH（品牌保留）

@interface CalenorMenuPanel () <UIGestureRecognizerDelegate, PHPickerViewControllerDelegate>
@property (nonatomic, strong) CalenorOverlayWindow *window;
@property (nonatomic, strong) UIButton *dimButton;

@property (nonatomic, strong) UIView *card;
@property (nonatomic, strong) UIView *titleBar;
@property (nonatomic, strong) UILabel *panelTitle;  // v1.8.0：标题字（音乐模式切「欢迎来到 Lumen」）
@property (nonatomic, strong) UIButton *closeButton; // v1.8.0：音乐模式隐藏，改由返回键退出
@property (nonatomic, strong) UIButton *backButton;  // v1.8.0：音乐模式右上角返回控制台
@property (nonatomic, strong) CalenorSnowView *snowView;
// R27 追加1：面板背后背景轻模糊的静态承载层（静态 UIImageView，非 UIVisualEffectView，零每帧模糊开销）
@property (nonatomic, strong) UIImageView *backdropBlurView;
@property (nonatomic, assign) BOOL backdropStaticPanel;
@property (nonatomic, assign) BOOL hiddenForVinyl; // R85 // R52：背景模糊开启时面板本体用静态材质（不再实时模糊/不糊面板后面）
@property (nonatomic, strong) UIView *musicResizeHandle; // R10：iPad 横屏音乐窗右下角缩放手柄
@property (nonatomic, strong) UIView *musicFloatingBackContainer; // R10：左下角悬浮返回键容器
@property (nonatomic, strong) UIButton *musicFloatingBackButton;
@property (nonatomic, assign) CGRect musicResizeStartFrame;
@property (nonatomic, assign) CGRect lastWindowGeometry;

@property (nonatomic, assign) CGFloat cardWidth;
@property (nonatomic, assign) CGFloat cardHeight;
@property (nonatomic, assign) CGPoint cardDragStartCenter;
@property (nonatomic, assign) BOOL musicMode; // v2：音乐页大面板模式（进入音乐页跳转放大，退出还原）
@property (nonatomic, assign) BOOL frameApplied; // r7：是否已应用过一次完整 frame（首次必须走完整重排）
// r16：视觉参数指纹。玻璃开关/自定义背景开关/卡片尺寸圆角都没变时，重复 show 不再重挂材质与重读背景文件
//（旧实现每次打开都要重走一遍 applyGlassToPanel（含 3 次 viewWithTag 全树查找 + 多次 layer 属性写入）
//  + 一次 attributesOfItemAtPath（stat 系统调用））。
@property (nonatomic, assign) BOOL visualsApplied;
@property (nonatomic, assign) BOOL visGlass;
@property (nonatomic, assign) BOOL visBgOn;
@property (nonatomic, assign) CGSize visSize;
@property (nonatomic, assign) CGFloat visRadius;
@property (nonatomic, assign) NSUInteger visConfigVersion;
@property (nonatomic, assign) NSUInteger backgroundLoadGeneration;
@property (nonatomic, copy) NSString *backgroundImageSignature;
@property (nonatomic, copy) NSString *backgroundLoadingSignature;
- (void)updateBackdropBlurMask;
- (void)applyBackdropStaticPanel;
@end

static const NSInteger kCalenorPanelBgTag   = 0x6199;
static const NSInteger kCalenorPanelBgScrim = 0x619A;

@implementation CalenorMenuPanel

+ (instancetype)shared {
    static CalenorMenuPanel *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[CalenorMenuPanel alloc] init];
    });
    return inst;
}

#pragma mark - 显示 / 关闭生命周期（与 v1.1.x 一致，不回退）

+ (void)warmUpIfNeeded {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [CalenorMenuPanel warmUpIfNeeded]; });
        return;
    }
    CalenorMenuPanel *p = [CalenorMenuPanel shared];
    if (p.window) return;
    [p ensureWindow];
    [p ensureCardWithBounds:CalenorScreenBounds(nil)];
    p.window.hidden = YES;
    [p.window.rootViewController.view layoutIfNeeded];
}

+ (void)show {
    dispatch_async(dispatch_get_main_queue(), ^{
        CalenorMenuPanel *p = [CalenorMenuPanel shared];
        // r7 状态锁：面板已在屏时重复 show 直接短路。
        // 旧实现每次 show 都会整页重建（见 CalenorConsoleUI），快速开关/连点悬浮球时
        // 会把“显示中”的面板反复拆掉重建，是主线程 HANG 的第二个入口。
        if ([CalenorMenuPanel isShowing]) return;
        CFTimeInterval yxShowT0 = CACurrentMediaTime(); // r7
        CalenorPerfPanelVisible(CalenorPerfAreaMenuShow, YES);
        CalenorPerfScopeEnter(CalenorPerfModulePanel, "menuPanel.show");
        [CalenorUISfx play:CalenorSfxOpen]; // r6：面板开合音效（开关关闭/性能模式时内部静默）
        // R27 追加1：面板背后背景轻模糊。开关默认关，关掉时这一句内部直接 return（零开销）。
        // [P9] 快照必须在 ensureWindow/makeKeyAndVisible「之前」截 —— 此刻屏幕上只有游戏画面，没有面板。
        [CalenorPanelBackdropBlur captureFromHostWindow:mainAppWindow()
                                            completion:^(UIImage * _Nullable img, NSUInteger gen) {
            [CalenorMenuPanel applyBackdropBlurImage:img generation:gen];
        }];
        [p ensureWindow];
        CGRect b = CalenorScreenBounds(p.window);
        p.window.frame = b;
        p.window.rootViewController.view.frame = b;
        p.dimButton.frame = b;
        [CalenorPerfLog markSlow:"MenuPanel.show.frame" from:yxShowT0]; // r16：分段归因，24~38ms 到底落在哪一段
        CFTimeInterval yxCardT0 = CACurrentMediaTime();
        [p ensureCardWithBounds:b];    // 首次构建卡片与内容层
        [p applyTitleBarMode];         // v1.8.0：重开面板时按当前模式恢复标题/返回/关闭/遮罩状态
        [p resetInvalidPanelRatios];   // 先清理异常旧比例，再计算目标 frame
        [p applyCardFrameIfChanged:b]; // r7：frame 真变化才重排（safeArea 首次可能为 zero，显示时再校正一次）
        [CalenorPerfLog markSlow:"MenuPanel.show.card" from:yxCardT0];
        CFTimeInterval yxVisT0 = CACurrentMediaTime();
        [p restorePanelVisualsIfNeeded]; // r16：视觉指纹未变则整段跳过
        [CalenorPerfLog markSlow:"MenuPanel.show.visual" from:yxVisT0];
        // [修复-GLASS] 动态系统材质无需 makeKey 前截屏。
        // v1.8.0：面板打开期间抑制 3D 歌词与灵动岛（隐藏窗+停渲染），防透过玻璃穿模
        [[CalenorChatLyricsManager shared] setSuppressedByMenu:YES]; // v1.9.4：2D 歌词同面板抑制
        [[CalenorIslandHUD shared] setSuppressedByMenu:YES];
        [[CalenorLyricMode shared] setSuppressedByMenu:YES]; // r21：当前活动歌词统一抑制
        // v1.9.0 面板飘雪：偏好开 → 面板出现即全屏雪（含面板上方）；面板关闭即停（见 dismiss）
        if ([[CalenorConfig shared] menuSnowOn]) [[CalenorVisualFXCenter shared] setMenuSnowRunning:YES];
        CFTimeInterval yxKeyT0 = CACurrentMediaTime();
        [p.window makeKeyAndVisible];  // 模态菜单需要可靠 UIControl；关闭后把 key 还给游戏
        CalenorMenuPanelSetDangoSuspended(p.window, NO);
        // makeKey 后窗口 bounds 可能才完成旋转/分屏提交；再做一次最终钳制，杜绝负原点上屏。
        CGRect visibleBounds = CalenorScreenBounds(p.window);
        p.lastWindowGeometry = visibleBounds;
        CGRect finalFrame = [p clampedCardFrame:p.card.frame];
        if (!CGRectEqualToRect(finalFrame, p.card.frame)) [p applyCardFrame:finalFrame];
        if (p.musicMode && [p r10MusicLandscapeForBounds:visibleBounds]) CalenorThemeAnimateMusicWindowOpen(p.card);
        CalenorNeuterWindowGates(p.window); // v1.9.2.1：makeKey 后系统可能补挂穿越手势，再清一次
        [CalenorPerfLog markSlow:"MenuPanel.show.commit" from:yxKeyT0]; // r16：上屏 + 系统手势清理
        [CalenorPerfLog markSlow:"MenuPanel.show" from:yxShowT0]; // r7：>1ms 记入性能日志
        CalenorPerfAreaRecord(CalenorPerfAreaMenuShow, "menuShow", (CACurrentMediaTime() - yxShowT0) * 1000.0);
        CalenorPerfScopeExit(CalenorPerfModulePanel, "menuPanel.show");
        // r16：整页重建（音乐页上千控件）从"上屏关键路径"挪到上屏后的下一轮 runloop。
        // 面板复用、旧页仍在卡片里，用户看到的只是配置态晚一帧刷新；换来打开瞬间不再叠加一次页面重建。
        // 配置未变时 syncFromConfig 内部按 configVersion 直接 return，代价为一次读。
        dispatch_async(dispatch_get_main_queue(), ^{
            CFTimeInterval yxPageT0 = CACurrentMediaTime();
            [[CalenorConsoleUI shared] syncFromConfig];
            [CalenorPerfLog markSlow:"MenuPanel.show.page" from:yxPageT0];
        });
    });
}


// R68：面板窗隐藏/显示时同步暂停/恢复挂在窗上的 Dango 音乐视图，避免关面板后 displayLink/心跳继续跑。
static void CalenorMenuPanelSetDangoSuspended(UIWindow *win, BOOL suspended) {
    if (!win) return;
    SEL sel = NSSelectorFromString(suspended ? @"suspendForPanelHidden" : @"resumeForPanelShown");
    for (UIView *v in win.subviews) {
        if ([NSStringFromClass(v.class) containsString:@"Dango"] && [v respondsToSelector:sel]) {
            IMP imp = [v methodForSelector:sel];
            if (imp) { ((void (*)(id, SEL))imp)(v, sel); }
        }
    }
}

+ (BOOL)hideForVinylPage {
    CalenorMenuPanel *p = [CalenorMenuPanel shared];
    if (!p.window || p.window.hidden) return NO;
    p.hiddenForVinyl = YES;
    CalenorMenuPanelSetDangoSuspended(p.window, YES);
    p.window.hidden = YES;
    return YES;
}

+ (void)restoreAfterVinylPage {
    CalenorMenuPanel *p = [CalenorMenuPanel shared];
    if (!p.hiddenForVinyl) return;
    p.hiddenForVinyl = NO;
    if (p.window) {
        p.window.hidden = NO;
        CalenorMenuPanelSetDangoSuspended(p.window, NO);
    }
}

+ (BOOL)isShowing {
    CalenorMenuPanel *p = [CalenorMenuPanel shared];
    return (p.window != nil && !p.window.hidden);
}

+ (void)dismiss {
    dispatch_async(dispatch_get_main_queue(), ^{
        CalenorMenuPanel *p = [CalenorMenuPanel shared];
        // r7 状态锁：未显示时重复 dismiss 不重跑关闭视觉代码（避免多余的窗口/keyWindow 抖动）。
        // R32D 修正：前置隐藏（场景切换、岛被硬闸收起、程序化 setHidden）会让 isShowing 变 NO，
        // 此时旧逻辑直接 return 会把"解除屏蔽"整段一起跳过 → 岛/歌词/连点器永久停在 suppressed。
        // 故短路分支必须仍然执行只做状态复位的那部分收尾。
        if (![CalenorMenuPanel isShowing]) {
            CalenorPerfPanelVisible(CalenorPerfAreaMenuShow, NO);
            [[CalenorChatLyricsManager shared] setSuppressedByMenu:NO];
            [[CalenorIslandHUD shared] setSuppressedByMenu:NO];
            [[CalenorLyricMode shared] setSuppressedByMenu:NO];
            [[CalenorVisualFXCenter shared] setMenuSnowRunning:NO];
            return;
        }
        CFTimeInterval yxDismissT0 = CACurrentMediaTime(); // r7
        CalenorPerfScopeEnter(CalenorPerfModulePanel, "menuPanel.dismiss");
        [CalenorUISfx play:CalenorSfxClose]; // r6：面板关闭音效
        // 面板关闭：第一关键帧先隐藏窗口并结束编辑；管理器恢复/焦点归还移到下一轮 main runloop。
        // R27 追加1：面板关闭 → generation 自增作废在途任务，并立刻把模糊底图从视图层级摘除释放。
        // 关闭后不允许后台还挂着模糊任务；摘除后背景自动恢复为游戏原始画面。
        [CalenorPanelBackdropBlur invalidate];
        [CalenorMenuPanel removeBackdropBlurView];
        [p applySnow:NO];
        [[CalenorFPSHUDManager shared] endEditing];
        [[CalenorCPSHUDManager shared] endEditing];
        [p.window setHidden:YES];
        CalenorMenuPanelSetDangoSuspended(p.window, YES);
        CalenorPerfPanelVisible(CalenorPerfAreaMenuShow, NO);
        CalenorPerfAreaRecord(CalenorPerfAreaMenuShow, "menuDismiss", (CACurrentMediaTime() - yxDismissT0) * 1000.0);
        CalenorPerfScopeExit(CalenorPerfModulePanel, "menuPanel.dismiss");
        [CalenorPerfLog markSlow:"MenuPanel.dismiss.hide" from:yxDismissT0];
        dispatch_async(dispatch_get_main_queue(), ^{
            CFTimeInterval restoreT0 = CACurrentMediaTime();
            [[CalenorChatLyricsManager shared] setSuppressedByMenu:NO];
            [[CalenorIslandHUD shared] setSuppressedByMenu:NO];
            [[CalenorLyricMode shared] setSuppressedByMenu:NO];
            [[CalenorVisualFXCenter shared] setMenuSnowRunning:NO];
            UIWindow *host = mainAppWindow();
            if (!host) {
                for (UIScene *sc in [UIApplication sharedApplication].connectedScenes) {
                    if (![sc isKindOfClass:[UIWindowScene class]]) continue;
                    for (UIWindow *w in ((UIWindowScene *)sc).windows) {
                        if (!CalenorIsPluginWindow(w) && !w.hidden && w.rootViewController) { host = w; break; }
                    }
                    if (host) break;
                }
            }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            if (host && host != UIApplication.sharedApplication.keyWindow) {
#pragma clang diagnostic pop
                [host makeKeyWindow];
            }
            [CalenorPerfLog markSlow:"MenuPanel.dismiss.restore" from:restoreT0];
        });
    });
}

#pragma mark - R27 追加1：面板背后背景轻模糊（快照方案）

// 主线程唯一要做的活：把后台算好的静态模糊图作为 UIImageView 垫到面板最底层。
// [P7] 整屏铺满，不设 cornerRadius / masksToBounds —— 大图上那样会触发离屏渲染 pass。
// [P8] frame/bounds 变更全部包在 CATransaction setDisableActions:YES 里；淡入只用一次 0.2s
//      CABasicAnimation（opacity），不做任何逐帧改 frame。
// 供 CalenorConsoleUI 调用的类方法包装（避免新内容层触碰面板私有成员）。
+ (void)removeBackdropBlurView {
    [[CalenorMenuPanel shared] removeBackdropBlurViewImpl];
}

// 档位/开关在面板打开期间变化后：若面板正显示，重新截一次快照（旧缓存已 purge），
// 避免“下次打开面板才生效”导致的轻/中档看起来没区别。
// 防护：主线程守卫 + 延迟下一 runloop（避开控件事件回调期的布局重入）+ 宿主窗 nil 校验 + @try 兜底。
+ (void)recaptureBackdropBlurIfShowing {
    if (![CalenorMenuPanel isShowing]) return;
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self recaptureBackdropBlurIfShowing]; });
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *host = mainAppWindow();
        if (!host || ![CalenorMenuPanel isShowing]) return;
        @try {
            [CalenorPanelBackdropBlur captureFromHostWindow:host completion:^(UIImage *img, NSUInteger gen) {
                if (img) [CalenorMenuPanel applyBackdropBlurImage:img generation:gen];
            }];
        } @catch (NSException *e) {
            NSLog(@"[Calenor][blur] recapture guarded: %@", e);
        }
    });
}

+ (void)applyBackdropBlurImage:(UIImage *)img generation:(NSUInteger)gen {
    if (!img) return;
    CalenorMenuPanel *p = [CalenorMenuPanel shared];
    if (!p || !p.window) return;
    UIView *container = p.window.rootViewController.view;
    if (!container) return;

    UIImageView *iv = p.backdropBlurView;
    if (!iv) {
        iv = [[UIImageView alloc] initWithFrame:container.bounds];
        iv.userInteractionEnabled = NO;               // 绝不抢面板/遮罩的触摸
        iv.contentMode = UIViewContentModeScaleToFill; // 1/4 位图由 GPU 双线性放大，零 CPU 成本
        iv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        // [P7] 明确不设 cornerRadius / masksToBounds
        p.backdropBlurView = iv;
    }

    [CATransaction begin];
    [CATransaction setDisableActions:YES]; // [P8] 禁用隐式动画
    iv.image = img;
    iv.frame = container.bounds;
    if (iv.superview != container) {
        [container insertSubview:iv atIndex:0]; // 垫在 dimButton / 卡片 / 飘雪的最下面
    }
    iv.layer.opacity = 1.0; // 最终态一次写死
    [CATransaction commit];
    // R52：只模糊“面板以外”的留白区域；面板内部挖空，面板本体改静态材质（不再实时模糊，
    // 也不再把面板后面的画面糊掉）——既符合观感，又省掉整屏实时模糊/原生玻璃的双重 GPU 开销。
    [p updateBackdropBlurMask];
    [p applyBackdropStaticPanel];

    // [P8] 淡入只用一次 0.2s CABasicAnimation，播完就是最终态（presentation 之外 layer.opacity 已是 1）
    CABasicAnimation *fade = [CABasicAnimation animationWithKeyPath:@"opacity"];
    fade.fromValue = @0.0;
    fade.toValue = @1.0;
    fade.duration = 0.2;
    fade.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
    fade.removedOnCompletion = YES;
    [iv.layer addAnimation:fade forKey:@"r27_backdrop_fade"];
}

// 面板关闭立刻摘除并释放；关闭后背景自动恢复成游戏原始画面。
// 内部实例实现；对外只暴露下面那个类方法包装（CalenorConsoleUI 不碰面板私有成员）。
- (void)removeBackdropBlurViewImpl {
    UIImageView *iv = _backdropBlurView;
    if (!iv) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES]; // [P8]
    [iv.layer removeAllAnimations];
    iv.layer.mask = nil;
    [iv removeFromSuperview];
    iv.image = nil;
    [CATransaction commit];
    _backdropBlurView = nil;
    if (_backdropStaticPanel) {
        _backdropStaticPanel = NO;
        if (_card) [[CalenorTheme shared] applyGlassToPanel:_card]; // 关掉背景模糊后恢复面板玻璃
    }
}

// R52：背景模糊只保留“卡片矩形之外”的可见区域（even-odd 挖空卡片）；卡片拖动/缩放/旋转后同步更新。
- (void)updateBackdropBlurMask {
    UIImageView *iv = _backdropBlurView;
    if (!iv || !iv.superview || !_card) return;
    UIView *container = iv.superview;
    CGRect cardRect = [_card convertRect:_card.bounds toView:container];
    CAShapeLayer *mask = (CAShapeLayer *)iv.layer.mask;
    if (![mask isKindOfClass:[CAShapeLayer class]]) {
        mask = [CAShapeLayer layer];
        iv.layer.mask = mask;
    }
    UIBezierPath *path = [UIBezierPath bezierPathWithRect:iv.bounds];
    if (!CGRectIsEmpty(cardRect)) {
        UIBezierPath *hole = [UIBezierPath bezierPathWithRoundedRect:cardRect
                                                       cornerRadius:_card.layer.cornerRadius];
        [path appendPath:hole];
        path.usesEvenOddFillRule = YES;
    }
    mask.frame = iv.bounds;
    mask.fillRule = kCAFillRuleEvenOdd;
    mask.path = path.CGPath;
}

// R52：背景模糊开启时面板本体改用静态材质——自定义背景时清掉玻璃只显示原图（更亮、不模糊）；
// 普通背景用静态 frost 填充；关闭时恢复玻璃。省掉面板实时模糊，帧率不再砍半。
- (void)applyBackdropStaticPanel {
    if (!_card) return;
    CalenorTheme *theme = [CalenorTheme shared];
    _backdropStaticPanel = YES;
    if (theme.customBackgroundActive) {
        UIVisualEffectView *fx = (UIVisualEffectView *)[_card viewWithTag:0x6101];
        if (fx) { fx.effect = nil; [fx removeFromSuperview]; }
        _card.backgroundColor = UIColor.clearColor;
        UIView *bg = [_card viewWithTag:kCalenorPanelBgTag];
        if (bg) {
            bg.hidden = NO;
            UIView *scrim = [bg viewWithTag:kCalenorPanelBgScrim];
            if (scrim) {
                CGFloat raw = [[CalenorConfig shared] floatForKey:@"panel_bg_scrim" default:0.42];
                raw = MAX(0.0, MIN(0.85, raw));
                // R52：用户反馈自定义背景偏暗——有效遮罩按 0.55 折算并封顶 0.46（80% 滑杆≈44% 遮罩）。
                scrim.backgroundColor = [UIColor colorWithWhite:0.0 alpha:MIN(0.46, raw * 0.55)];
            }
        }
    } else {
        [theme applyVeilToPanel:_card material:CalenorThemeMaterialStandard];
    }
}

- (void)ensureWindow {
    if (_window) return;
    CGRect b = CalenorScreenBounds(nil);
    _window = [CalenorOverlayWindow overlayWithFrame:b level:kCalenorMenuWindowLevel];
    _window.rootViewController.view.backgroundColor = [UIColor clearColor];

    _dimButton = [UIButton buttonWithType:UIButtonTypeCustom];
    _dimButton.frame = b;
    // v4 再降（0.20→0.10）：参考图面板外几乎不压暗，遮罩只保留一点聚焦感
    _dimButton.backgroundColor = [UIColor colorWithWhite:0 alpha:0.10];
    [_dimButton addTarget:self action:@selector(closeTapped) forControlEvents:UIControlEventTouchUpInside];
    [_window.rootViewController.view addSubview:_dimButton];

    CalenorMenuGeometryProbe *probe = [[CalenorMenuGeometryProbe alloc] initWithFrame:_window.rootViewController.view.bounds];
    probe.panel = self;
    probe.userInteractionEnabled = NO;
    probe.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [_window.rootViewController.view addSubview:probe];
    _lastWindowGeometry = _window.rootViewController.view.bounds;
}

#pragma mark - 响应式居中布局（与 v1.1.x 同一套比例/拖动恢复逻辑）

// 连续曲率圆角半径：面板短边 4%~6%，夹在 14~28pt（iPad≈22~28，iPhone≈14~18）。
- (CGFloat)cardRadiusForShortSide:(CGFloat)shortSide {
    // v4 对照表自查：28pt 比参考图（≈18~20pt）偏大，封顶降到 20
    return MAX(14.0, MIN(20.0, shortSide * 0.05));
}

- (BOOL)r10MusicLandscapeForBounds:(CGRect)b {
    return [UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad && b.size.width > b.size.height;
}

- (CGFloat)currentTitleBarHeight {
    return (_musicMode && [self r10MusicLandscapeForBounds:_window.bounds]) ? kCalenorMusicDragStripH : kCalenorMenuTitleH;
}

- (CGRect)cardFrameForBounds:(CGRect)b {
    UIEdgeInsets sa = UIEdgeInsetsZero;
    if (@available(iOS 11.0, *)) { sa = _window.safeAreaInsets; }
    BOOL phone = ([UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPhone);
    const CGFloat pad = phone ? 7.0 : 12.0; // r20：手机屏小，边距收紧，面板吃满可用区
    CGRect avail = UIEdgeInsetsInsetRect(b, UIEdgeInsetsMake(MAX(sa.top, pad),
                                                              MAX(sa.left, pad),
                                                              MAX(sa.bottom, pad),
                                                              MAX(sa.right, pad)));
    BOOL isPad = ([UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad);
    // v1.9.3 尺寸统一（用户拍板）：控制台卡片与音乐整页/黑胶播放页全尺寸统一，
    // 比例族对齐 musicFrameForBounds（0.96×0.92，上限 1340×1000）；用户自定义比例仍可覆盖。
    CGFloat wr = phone ? 0.90 : 0.92, hr = phone ? 0.88 : 0.92, capW = 1340.0, capH = 1000.0;

    CalenorConfig *cfg = [CalenorConfig shared];
    CGFloat savedW = cfg.menuWRatio, savedH = cfg.menuHRatio;
    // v1.9.3 存量旧默认值迁移：历史四组默认（0.80×0.66 / 0.88×0.80 / 0.92×0.76 / 0.90×0.86）
    // 必为旧默认而非自定义，全部升级到统一新默认；其余自定义值继续生效。
    NSArray<NSNumber *> *legacyW = @[@0.80, @0.88, @0.92, @0.90];
    NSArray<NSNumber *> *legacyH = @[@0.66, @0.80, @0.76, @0.86];
    for (NSUInteger li = 0; li < legacyW.count; li++) {
        if (fabs(savedW - legacyW[li].doubleValue) < 0.005 &&
            fabs(savedH - legacyH[li].doubleValue) < 0.005) {
            savedW = wr; savedH = hr;
            cfg.menuWRatio = wr; cfg.menuHRatio = hr;
            break;
        }
    }
    (void)isPad;
    // r20：手机上“已保存的旧统一默认 0.96×0.92”会把新默认顶掉 → 一次性迁移到手机满屏尺寸，否则等于没改。
    if (phone && fabs(savedW - 0.96) < 0.02 && fabs(savedH - 0.92) < 0.02) {
        cfg.menuWRatio = 0.90; cfg.menuHRatio = 0.88;
        savedW = 0.90; savedH = 0.88;
        [cfg saveNow];
    }
    if (savedW >= 0.40 && savedW <= 0.99) wr = savedW;
    if (savedH >= 0.30 && savedH <= 0.96) hr = savedH;

    CGFloat cw = MIN(avail.size.width * wr, capW);
    CGFloat ch = MIN(avail.size.height * hr, capH);
    cw = MAX(280.0, cw); ch = MAX(300.0, ch);          // 可用性下限
    cw = MIN(cw, avail.size.width); ch = MIN(ch, avail.size.height); // 再夹回可用区，绝不越界

    // 水平居中、垂直居中偏上（可用区 47%）；若有已保存拖动位置则按屏幕比例恢复。
    CGPoint center = CGPointMake(CGRectGetMidX(avail), avail.origin.y + avail.size.height * 0.47);
    if (cfg.menuXRatio > 0.05 && cfg.menuXRatio < 0.95 &&
        cfg.menuYRatio > 0.05 && cfg.menuYRatio < 0.95 &&
        b.size.width > 1.0 && b.size.height > 1.0) {
        center = CGPointMake(cfg.menuXRatio * b.size.width, cfg.menuYRatio * b.size.height);
    }
    CGFloat hwc = cw / 2.0, hhc = ch / 2.0;
    center.x = MAX(avail.origin.x + hwc, MIN(avail.origin.x + avail.size.width - hwc, center.x));
    center.y = MAX(avail.origin.y + hhc, MIN(avail.origin.y + avail.size.height - hhc, center.y));

    // 首次把采用的默认比例落盘（仅当之前未保存），满足“尺寸比例保存/恢复”；边缘拖拽改尺寸留 TODO。
    if (cfg.menuWRatio <= 0.0) cfg.menuWRatio = wr;
    if (cfg.menuHRatio <= 0.0) cfg.menuHRatio = hr;

    return [self phoneScaleMenuFrame:CGRectMake(center.x - hwc, center.y - hhc, cw, ch)];
}

// F5：手机端宿主卡片 frame 围绕中心同比 ×1.05，再钳制到窗口视图安全区内；平板原样返回。
// 单源收口：cardFrameForBounds/musicFrameForBounds/applyMusicMode/geometry/show 各链最终都经过此放大。
// 中心锚定避免单边漂移；宽高不超视图、原点不越左/上边界。DangoScreen provider 侧不再二次放大。
- (CGRect)phoneScaleMenuFrame:(CGRect)f {
    if (!DgIsPhone() || f.size.width <= 1.0 || f.size.height <= 1.0) return f;
    CGRect vb = _window.rootViewController.view.bounds;
    if (vb.size.width <= 1.0 || vb.size.height <= 1.0) return f;
    const CGFloat k = 1.05f;
    CGFloat w = MIN(f.size.width * k, vb.size.width);
    CGFloat h = MIN(f.size.height * k, vb.size.height);
    CGFloat cx = f.origin.x + f.size.width * 0.5f;
    CGFloat cy = f.origin.y + f.size.height * 0.5f;
    CGFloat x = MIN(MAX(cx - w * 0.5f, 0.0f), vb.size.width - w);
    CGFloat y = MIN(MAX(cy - h * 0.5f, 0.0f), vb.size.height - h);
    return CGRectMake(x, y, w, h);
}

- (void)ensureCardWithBounds:(CGRect)b {
    if (_card) return;
    CGRect f = [self cardFrameForBounds:b];
    _cardWidth = f.size.width;
    _cardHeight = f.size.height;
    CGFloat radius = [self cardRadiusForShortSide:MIN(f.size.width, f.size.height)];
    _card = [[UIView alloc] initWithFrame:f];
    _card.backgroundColor = [UIColor clearColor]; // 背景由 CalenorTheme 液态玻璃层负责
    _card.layer.cornerRadius = radius;
    if ([_card.layer respondsToSelector:@selector(setCornerCurve:)]) _card.layer.cornerCurve = kCACornerCurveContinuous;
    _card.layer.masksToBounds = NO; // 允许 CalenorTheme 的 shadowPath 可见；材质层/内容容器各自裁剪圆角
    _card.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin
                           | UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin;
    [_window.rootViewController.view addSubview:_card];

    [[CalenorTheme shared] applyGlassToPanel:_card];           // 液态玻璃最底层（tag 0x6101）
    [self buildTitleBar];                                  // 顶部标题栏/音乐拖动手势区
    [[CalenorConsoleUI shared] buildInCard:_card contentTop:[self currentTitleBarHeight]]; // 五页内容层
    [self buildMusicFloatingBackButton];                   // R10：左下角悬浮返回键
    [self buildMusicResizeHandle];                         // 最后添加，避免被内容层盖住
}

- (void)applyCardFrameForBounds:(CGRect)b {
    if (!_card) return;
    [self applyCardFrame:([self r10MusicLandscapeForBounds:b] && _musicMode)
        ? [self musicFrameForBounds:b] : [self cardFrameForBounds:b]];
}

// r7：frame 未变化时不再重排 chrome/页面（旧实现每次 show 都无条件 relayout）
- (void)applyCardFrameIfChanged:(CGRect)b {
    if (!_card) return;
    CGRect target = ([self r10MusicLandscapeForBounds:b] && _musicMode)
        ? [self musicFrameForBounds:b] : [self cardFrameForBounds:b];
    if (_frameApplied && CGRectEqualToRect(_card.frame, target)) {
        // 尺寸没变：只同步标题栏与页面容器的 contentTop（旋转/分屏等场景由系统 autoresizing 兜底）
        return;
    }
    [self applyCardFrame:target];
}

- (CGRect)clampedCardFrame:(CGRect)f {
    // 截图文件本身可能是竖屏照片，因此所有 iPad 方向都钳制；音乐 UI 规则仍只在横屏启用。
    if ([UIDevice currentDevice].userInterfaceIdiom != UIUserInterfaceIdiomPad) return f;
    // 所有 show/旋转/分屏/退出音乐模式路径最终都经过这里，禁止卡片以负原点或超宽尺寸上屏。
    CGRect vb = _window.rootViewController.view.bounds;
    if (vb.size.width <= 1.0 || vb.size.height <= 1.0) return f;
    f.size.width = MIN(vb.size.width, MAX(1.0, f.size.width));
    f.size.height = MIN(vb.size.height, MAX(1.0, f.size.height));
    f.origin.x = MAX(0.0, MIN(vb.size.width - f.size.width, f.origin.x));
    f.origin.y = MAX(0.0, MIN(vb.size.height - f.size.height, f.origin.y));
    return f;
}

- (void)resetInvalidPanelRatios {
    CalenorConfig *cfg = [CalenorConfig shared];
    BOOL dirty = NO;
    NSArray<NSDictionary *> *specs = @[
        @{@"key": @"menuXRatio", @"fallback": @0.5},
        @{@"key": @"menuYRatio", @"fallback": @0.5},
        @{@"key": @"menuWRatio", @"fallback": @0.92},
        @{@"key": @"menuHRatio", @"fallback": @0.92}
    ];
    for (NSDictionary *spec in specs) {
        NSString *key = spec[@"key"];
        CGFloat value = [cfg floatForKey:key default:[spec[@"fallback"] floatValue]];
        if (!isfinite(value) || value < 0.0 || value > 1.0) {
            [cfg setFloat:[spec[@"fallback"] floatValue] forKey:key];
            dirty = YES;
        }
    }
    if (dirty) [cfg saveNow];
}

- (void)onWindowGeometryChanged:(id)sender {
    if (!_window || !_window.rootViewController) return;
    CGRect newBounds = _window.rootViewController.view.bounds;
    if (CGRectEqualToRect(newBounds, _lastWindowGeometry)) return;
    _lastWindowGeometry = newBounds;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self->_window) return;
        CGRect b = CalenorScreenBounds(self->_window);
        self->_window.frame = b;
        self->_window.rootViewController.view.frame = b;
        self->_dimButton.frame = b;
        [self resetInvalidPanelRatios];
        [self applyCardFrameForBounds:b];
        CalenorPanelPerfScopeEnter(CalenorPanelPerfTagLayoutIfNeeded);
        [self->_card layoutIfNeeded];
        CalenorPanelPerfScopeExit(CalenorPanelPerfTagLayoutIfNeeded);
        // R20-P0：横竖屏/分屏/首开布局完成后，若玻璃未健康挂载则兜底重试（健康时 Theme 内部早退）。
        [[CalenorTheme shared] retryGlassIfNeeded:self->_card];
    });
}

- (void)applyCardFrame:(CGRect)f {
    CFAbsoluteTime __areaT0 = CACurrentMediaTime();
    f = [self clampedCardFrame:f];
    _frameApplied = YES; // r7
    _card.frame = f;
    _cardWidth = f.size.width;
    _cardHeight = f.size.height;
    // -37 J2：圆角与帧同源=控制台外卡 cardRadiusForShortSide（iPad 典型 20）；
    // 登记偏离：Main -37 字面 radiusCard(16) 为内容卡 Token，与控制台外卡实测口径不符，按用户覆盖②语义裁决。
    CGFloat radius = [self cardRadiusForShortSide:MIN(f.size.width, f.size.height)];
    _card.layer.cornerRadius = radius;
    [self layoutMusicResizeHandle];
    [self layoutMusicFloatingBackButton];
    CGFloat titleH = [self currentTitleBarHeight];
    _titleBar.frame = CGRectMake(0, 0, f.size.width, titleH);
    _snowView.frame = _card.bounds;
    _snowView.layer.cornerRadius = radius;
    [[CalenorTheme shared] refreshChromeForPanel:_card]; // 材质层/高光/阴影路径随 frame 刷新
    // r14：frame/圆角变化后重挂一次自定义背景（尺寸与圆角跟随，避免切换音乐模式后图被裁错位置）
    [self applyBackgroundVisual];
    [self updateBackdropBlurMask]; // R52：卡片位置/尺寸变化后同步挖空区域
    [self stampVisuals]; // r16：同步视觉指纹，避免下次 show 因尺寸变化再白重挂一遍
    [[CalenorConsoleUI shared] relayoutForCard:_card contentTop:[self currentTitleBarHeight]];
    [self applyTitleBarMode];

    CalenorPerfAreaRecord(CalenorPerfAreaMenuCard, "applyCardFrame", (CACurrentMediaTime() - __areaT0) * 1000.0);
}

// R10：音乐工作台、黑胶页、HUD 设置页共用此唯一 frame 源；手机仍走原控制台规则。
- (CGRect)musicFrameForBounds:(CGRect)b {
    // -37 J1（审查登记册 R-01/L5-1）：r10 一律控制台卡片 frame，单一收口覆盖 applyMusicMode/geometry/show 三链；
    // 手机/竖屏直通 cardFrame 不变。Theme 放大窗（margin10/ratio1.0/min880×480）在 r10 不再被任何出口选用。
    return [self cardFrameForBounds:b];
}

#pragma mark - 顶部标题栏（v1.8.0：标题 + 关闭；音乐模式切换为返回按钮 + 「欢迎来到 Lumen」小字；保留单指拖动整张卡片）

- (void)buildTitleBar {
    CGFloat W = _cardWidth;
    _titleBar = [[UIView alloc] initWithFrame:CGRectMake(0, 0, W, kCalenorMenuTitleH)];
    _titleBar.backgroundColor = [UIColor clearColor]; // 透出毛玻璃
    _titleBar.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleBottomMargin;
    [_card addSubview:_titleBar];

    UIView *sep = [[UIView alloc] initWithFrame:CGRectMake(0, kCalenorMenuTitleH - 0.5, W, 0.5)];
    sep.tag = 0x6A11;
    sep.backgroundColor = CalenorTheme.hairlineColor;
    sep.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [_titleBar addSubview:sep];

    _panelTitle = [[UILabel alloc] initWithFrame:CGRectMake(18, 0, 220, kCalenorMenuTitleH)];
    _panelTitle.text = @"Calenor"; // 产品显示名（v1.9.0 用户口径 Lumen→Calenor；内部代号仍 Calenor_*，不改工程标识）
    _panelTitle.textColor = CalenorTheme.labelColor;
    _panelTitle.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    [_titleBar addSubview:_panelTitle];

    _closeButton = [UIButton buttonWithType:UIButtonTypeCustom];
    _closeButton.frame = CGRectMake(W - 44, (kCalenorMenuTitleH - 30) / 2.0, 30, 30);
    _closeButton.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
    _closeButton.layer.cornerRadius = 9;
    if ([_closeButton.layer respondsToSelector:@selector(setCornerCurve:)]) _closeButton.layer.cornerCurve = kCACornerCurveContinuous;
    _closeButton.layer.masksToBounds = YES;
    _closeButton.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.06];
    [_closeButton setTitle:@"✕" forState:UIControlStateNormal];
    _closeButton.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    [_closeButton setTitleColor:CalenorTheme.secondaryLabelColor forState:UIControlStateNormal];
    [_closeButton addTarget:self action:@selector(closeTapped) forControlEvents:UIControlEventTouchUpInside];
    [_titleBar addSubview:_closeButton];

    // v1.8.0 音乐模式返回键：位于原关闭按钮位置、稍小一号；点击回控制台首页（面板不关闭）
    // R27 R1/R2（用户定稿）：返回栏全局统一 —— 与音乐面板返回（CalenorDangoScreen.m:815-823）同一套：
    // chevron.left SF Symbol + accentColor + 无胶囊/无底色 + 字形 18pt。
    // 原来是 28×28 圆角方块 + 文字「‹」+ 灰底，三处返回三种样子。
    _backButton = [UIButton buttonWithType:UIButtonTypeCustom];
    _backButton.frame = CGRectMake(W - 46, (kCalenorMenuTitleH - 36) / 2.0, 36, 36);
    _backButton.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
    _backButton.backgroundColor = [UIColor clearColor]; // 无胶囊：与音乐面板返回一致
    _backButton.accessibilityLabel = @"返回";
    if (@available(iOS 13.0, *)) {
        UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:18.0
                                                                                         weight:UIImageSymbolWeightSemibold];
        [_backButton setImage:[UIImage systemImageNamed:@"chevron.left" withConfiguration:cfg]
                     forState:UIControlStateNormal];
    } else {
        [_backButton setTitle:@"‹" forState:UIControlStateNormal];
        _backButton.titleLabel.font = [UIFont systemFontOfSize:18 weight:UIFontWeightSemibold];
    }
    _backButton.tintColor = [[CalenorTheme shared] accentColor];
    [_backButton setTitleColor:[[CalenorTheme shared] accentColor] forState:UIControlStateNormal];
    [_backButton addTarget:self action:@selector(backToConsoleTapped) forControlEvents:UIControlEventTouchUpInside];
    _backButton.hidden = YES; // 默认（控制台模式）隐藏
    [_titleBar addSubview:_backButton];

    // 标题栏空白区域单指拖动整张卡片；delegate 保证触摸落在按钮(UIControl)上时不启动拖动，避免吞掉 ✕ 点击。
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onCardPan:)];
    pan.maximumNumberOfTouches = 1;
    pan.delegate = self;
    [_titleBar addGestureRecognizer:pan];
}

- (void)buildMusicFloatingBackButton {
    UIView *container = [[UIView alloc] initWithFrame:CGRectZero];
    // R27 R1/R3：改成裸 chevron 后不再有圆形胶囊，容器的圆角/投影一并去掉
    //（否则会留下一圈没有底可投的孤立影子）。frame 与命中盒不变。
    container.autoresizingMask = UIViewAutoresizingFlexibleRightMargin | UIViewAutoresizingFlexibleTopMargin;
    [_card addSubview:container];

    // R27 R1/R3（用户定稿）：这颗左下角圆形「↖」改成和音乐面板返回一模一样 ——
    // chevron.left SF Symbol + accentColor + 无胶囊/无底色 + 字形 18pt。
    // 原来是 54pt 玻璃圆 + arrow.left + labelColor，是三处返回里最不一样的一颗。
    // 命中盒保持 48pt（比 44pt 略大，位置在左下角、离内容远，误触风险低），只换外观不换可点区域。
    UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
    button.frame = CGRectMake(3, 3, 48, 48);
    button.backgroundColor = [UIColor clearColor]; // 无胶囊
    button.accessibilityLabel = @"返回控制台";
    if (@available(iOS 13.0, *)) {
        UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:18.0
                                                                                         weight:UIImageSymbolWeightSemibold];
        [button setImage:[UIImage systemImageNamed:@"chevron.left" withConfiguration:cfg]
                forState:UIControlStateNormal];
    } else {
        [button setTitle:@"‹" forState:UIControlStateNormal];
        button.titleLabel.font = [UIFont systemFontOfSize:18 weight:UIFontWeightSemibold];
    }
    button.tintColor = [[CalenorTheme shared] accentColor];
    [button setTitleColor:[[CalenorTheme shared] accentColor] forState:UIControlStateNormal];
    [button addTarget:self action:@selector(backToConsoleTapped) forControlEvents:UIControlEventTouchUpInside];
    [container addSubview:button];
    [[CalenorTheme shared] applyGlassToPanel:button material:CalenorThemeMaterialStandard];
    _musicFloatingBackContainer = container;
    _musicFloatingBackButton = button;
    [self layoutMusicFloatingBackButton];
}

- (void)layoutMusicFloatingBackButton {
    if (!_musicFloatingBackContainer) return;
    BOOL visible = _musicMode && [self r10MusicLandscapeForBounds:_card.frame];
    _musicFloatingBackContainer.hidden = !visible;
    _musicFloatingBackContainer.frame = CGRectMake(14.0, _card.bounds.size.height - 68.0, 54.0, 54.0);
}

- (void)buildMusicResizeHandle {
    UIView *handle = [[UIView alloc] initWithFrame:CGRectZero];
    handle.tag = 0x6A10;
    handle.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.72];
    handle.layer.borderWidth = 0.5;
    handle.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.9].CGColor;
    handle.layer.cornerRadius = 9.0;
    handle.layer.shadowColor = [UIColor blackColor].CGColor;
    handle.layer.shadowOpacity = 0.12;
    handle.layer.shadowRadius = 4.0;
    handle.layer.shadowOffset = CGSizeMake(0, 1.0);
    handle.accessibilityLabel = @"调整音乐窗口大小";
    UILabel *glyph = [[UILabel alloc] initWithFrame:handle.bounds];
    glyph.tag = 1;
    glyph.text = @"↘";
    glyph.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    glyph.textAlignment = NSTextAlignmentCenter;
    glyph.textColor = CalenorTheme.secondaryLabelColor;
    glyph.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [handle addSubview:glyph];
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onMusicResize:)];
    pan.maximumNumberOfTouches = 1;
    pan.delegate = self;
    [handle addGestureRecognizer:pan];
    [_card addSubview:handle];
    _musicResizeHandle = handle;
    [self layoutMusicResizeHandle];
}

- (void)layoutMusicResizeHandle {
    if (!_musicResizeHandle) return;
    BOOL visible = _musicMode && [self r10MusicLandscapeForBounds:_card.frame];
    _musicResizeHandle.hidden = !visible;
    _musicResizeHandle.frame = CGRectMake(_card.bounds.size.width - 38.0, _card.bounds.size.height - 38.0, 28.0, 28.0);
}

// v1.8.0 标题栏随音乐模式切换：控制台=Lumen+✕；音乐页=「欢迎来到 Lumen」小字+返回键（关闭键隐藏）
- (void)applyTitleBarMode {
    if (!_titleBar) return;
    BOOL music = _musicMode;
    BOOL r10MusicTitle = music && [self r10MusicLandscapeForBounds:_card.frame];
    CGFloat titleH = [self currentTitleBarHeight];
    _titleBar.frame = CGRectMake(0, 0, _card.bounds.size.width, titleH);
    _panelTitle.text = r10MusicTitle ? kCalenorMusicTitleText : (music ? @"Welcome to Calenor" : @"Calenor");
    _panelTitle.hidden = r10MusicTitle; // 仅 iPad 横屏音乐模式隐藏；手机/iPad 竖屏保持原标题可见
    _panelTitle.font = [UIFont systemFontOfSize:music ? 13.0 : 16.0
                                               weight:music ? UIFontWeightMedium : UIFontWeightSemibold];
    _panelTitle.textColor = music ? CalenorTheme.secondaryLabelColor : CalenorTheme.labelColor;
    UIView *sep = [_titleBar viewWithTag:0x6A11];
    sep.hidden = r10MusicTitle; // 音乐模式只保留 26pt 不可见拖动区，不留可见空白条/分隔线
    _closeButton.hidden = music;
    _backButton.hidden = r10MusicTitle ? YES : !music;
    _dimButton.enabled = !music; // 音乐页禁止点面板外关闭（用户要求：只能返回键退出）
    [self layoutMusicResizeHandle];
    [self layoutMusicFloatingBackButton];
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
    // 按钮/开关等控件区域不启动卡片拖动，保证 ✕ 等点击可靠（规避旧音乐窗 pan 取消 touchUpInside 的问题）。
    if ([touch.view isKindOfClass:[UIControl class]]) return NO;
    return YES;
}

- (void)onCardPan:(UIPanGestureRecognizer *)g {
    if (!_card || !_window.rootViewController.view) return;
    UIView *container = _window.rootViewController.view;
    CGSize bs = container.bounds.size;
    if (g.state == UIGestureRecognizerStateBegan) {
        _cardDragStartCenter = _card.center;
    } else if (g.state == UIGestureRecognizerStateChanged) {
        CGPoint t = [g translationInView:container];
        CGPoint c = CGPointMake(_cardDragStartCenter.x + t.x, _cardDragStartCenter.y + t.y);
        CGFloat hw = _card.bounds.size.width / 2.0, hh = _card.bounds.size.height / 2.0;
        c.x = MAX(hw + 4.0, MIN(bs.width - hw - 4.0, c.x));
        c.y = MAX(hh + 4.0, MIN(bs.height - hh - 4.0, c.y));
        _card.center = c;
    } else if (g.state == UIGestureRecognizerStateEnded || g.state == UIGestureRecognizerStateCancelled) {
        if (_musicMode) {
            if ([self r10MusicLandscapeForBounds:container.bounds]) {
                [CalenorTheme rememberMusicWindowFrame:_card.frame forBounds:container.bounds];
            }
            return;
        }
        if (bs.width > 1.0 && bs.height > 1.0) {
            CalenorConfig *cfg = [CalenorConfig shared];
            cfg.menuXRatio = _card.center.x / bs.width;
            cfg.menuYRatio = _card.center.y / bs.height;
            [cfg saveNow]; // 松手立即落盘，重启恢复位置
        }
    }
}

- (void)onMusicResize:(UIPanGestureRecognizer *)g {
    if (!_musicMode || ![self r10MusicLandscapeForBounds:_card.frame]) return;
    UIView *container = _window.rootViewController.view;
    if (g.state == UIGestureRecognizerStateBegan) {
        _musicResizeStartFrame = _card.frame;
        return;
    }
    if (g.state == UIGestureRecognizerStateChanged) {
        CGPoint t = [g translationInView:container];
        CGFloat maxW = MAX(1.0, container.bounds.size.width - _musicResizeStartFrame.origin.x - 4.0);
        CGFloat maxH = MAX(1.0, container.bounds.size.height - _musicResizeStartFrame.origin.y - 4.0);
        CGFloat minW = MIN(880.0, maxW), minH = MIN(480.0, maxH);
        CGFloat w = MAX(minW, MIN(maxW, _musicResizeStartFrame.size.width + t.x));
        CGFloat h = MAX(minH, MIN(maxH, _musicResizeStartFrame.size.height + t.y));
        CGRect f = _musicResizeStartFrame;
        f.size = CGSizeMake(w, h);
        _card.frame = f;
        _cardWidth = w; _cardHeight = h;
        _titleBar.frame = CGRectMake(0, 0, w, [self currentTitleBarHeight]);
        _snowView.frame = _card.bounds;
        [self layoutMusicResizeHandle];
        [self layoutMusicFloatingBackButton];
        [[CalenorTheme shared] refreshChromeForPanel:_card];
        [[CalenorConsoleUI shared] relayoutForCard:_card contentTop:[self currentTitleBarHeight]];
        return;
    }
    if (g.state == UIGestureRecognizerStateEnded || g.state == UIGestureRecognizerStateCancelled) {
        [self applyCardFrame:_card.frame]; // 收尾重挂背景/阴影路径并同步内容布局
        [CalenorTheme rememberMusicWindowFrame:_card.frame forBounds:container.bounds];
    }
}

#pragma mark - 动态液态玻璃与自定义背景

// r14 根因修复：旧版自定义背景图用 tag 0x6103，与 CalenorTheme 的「顶部1pt高光」tag 完全相同。
// 关毛玻璃时 Theme 执行 [panel viewWithTag:0x6103 removeFromSuperview]，命中的正是背景图 →
// 背景被顺手删掉，表现为“调完就消失 / 一会儿有一会儿没 / 黑胶有控制台没”。改用独立 tag。
- (void)applyBackgroundVisual {
    CFAbsoluteTime __areaT0 = CACurrentMediaTime();
    if (!_card) return;
    NSString *bgPath = [[[CalenorConfig shared] configDir] stringByAppendingPathComponent:@"panel_bg.jpg"];
    BOOL bgOn = [[CalenorConfig shared] boolForKey:@"panel_bg_on" default:NO];
    UIImageView *bgImg = (UIImageView *)[_card viewWithTag:kCalenorPanelBgTag];
    NSDictionary *attributes = bgOn ? [[NSFileManager defaultManager] attributesOfItemAtPath:bgPath error:NULL] : nil;
    BOOL fileOK = [attributes[NSFileSize] unsignedLongLongValue] > 0;
    [CalenorTheme shared].customBackgroundActive = bgOn && fileOK;
    [[CalenorTheme shared] applyGlassToPanel:_card];

    if (bgOn && fileOK) {
        NSDate *mtime = attributes[NSFileModificationDate];
        NSString *signature = [NSString stringWithFormat:@"%.9f|%@|%@", mtime.timeIntervalSinceReferenceDate,
                               attributes[NSFileSize], attributes[NSFileSystemFileNumber]];
        if (!bgImg) {
            bgImg = [[UIImageView alloc] initWithFrame:_card.bounds];
            bgImg.tag = kCalenorPanelBgTag;
            bgImg.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            bgImg.contentMode = UIViewContentModeScaleAspectFill;
            bgImg.layer.cornerRadius = _card.layer.cornerRadius;
            bgImg.layer.masksToBounds = YES;
            UIView *scrim = [[UIView alloc] initWithFrame:bgImg.bounds];
            scrim.tag = kCalenorPanelBgScrim;
            scrim.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            [bgImg addSubview:scrim];
        }
        // 主线程签发 token，后台解码，交付时仅接受最新请求。
        BOOL loaded = bgImg.image && [_backgroundImageSignature isEqualToString:signature];
        if (!loaded && ![_backgroundLoadingSignature isEqualToString:signature]) {
            NSUInteger generation = ++_backgroundLoadGeneration;
            _backgroundLoadingSignature = signature;
            CalenorPerfRecordCacheEvent(NO, "panel-bg");
            __weak typeof(self) weakSelf = self;
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                @autoreleasepool {
                    CalenorPerfRecordPoolDrain();
                    CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:bgPath], NULL);
                    CGImageRef thumbnail = source ? CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)@{
                        (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
                        (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
                        (id)kCGImageSourceShouldCacheImmediately: @YES,
                        (id)kCGImageSourceThumbnailMaxPixelSize: @1600
                    }) : NULL;
                    UIImage *image = thumbnail ? [UIImage imageWithCGImage:thumbnail] : nil;
                    if (thumbnail) {
                        CalenorPerfRecordImageDecodeBytes((double)CGImageGetWidth(thumbnail) * CGImageGetHeight(thumbnail) * 4.0);
                        CGImageRelease(thumbnail);
                    }
                    if (source) CFRelease(source);
                    dispatch_async(dispatch_get_main_queue(), ^{
                        __strong typeof(weakSelf) self = weakSelf;
                        if (!self || generation != self.backgroundLoadGeneration) return;
                        self.backgroundLoadingSignature = nil;
                        if (!image) return;
                        bgImg.image = image;
                        self.backgroundImageSignature = signature;
                    });
                }
            });
        } else if (loaded) {
            CalenorPerfRecordCacheEvent(YES, "panel-bg");
        }
        // R23 z 序修正：背景图放在「毛玻璃之下」而不是之上。
        // 放上面时图是实心的，玻璃被整块盖死 → 用户看到的"毛玻璃"只剩标题栏一条；
        // 放下面时系统 blur 采样的是这张图，得到"自定义背景 + 正常毛玻璃"的磨砂照片效果。
        UIVisualEffectView *glass = (UIVisualEffectView *)[_card viewWithTag:0x6101]; // CalenorTheme 的毛玻璃层 tag
        if (glass && glass.superview == _card) [_card insertSubview:bgImg belowSubview:glass];
        else if (bgImg.superview != _card) [_card insertSubview:bgImg atIndex:0];
        bgImg.frame = _card.bounds;
        bgImg.layer.cornerRadius = _card.layer.cornerRadius;
        // 遮罩深度可调（panel_bg_scrim，0~0.85，默认 0.42）：越大字越清楚
        CGFloat scrimA = [[CalenorConfig shared] floatForKey:@"panel_bg_scrim" default:0.42];
        scrimA = MAX(0.0, MIN(0.85, scrimA));
        // R52：有效遮罩折算 0.55 并封顶 0.46，避免 80% 设置把自定义背景压得几乎全黑。
        scrimA = MIN(0.46, scrimA * 0.55);
        UIView *scrim = [bgImg viewWithTag:kCalenorPanelBgScrim];
        scrim.backgroundColor = [UIColor colorWithWhite:0 alpha:scrimA];
        scrim.frame = bgImg.bounds;
        bgImg.hidden = NO;
    } else {
        ++_backgroundLoadGeneration;
        _backgroundLoadingSignature = nil;
        bgImg.hidden = YES;
    }
    CalenorPerfAreaRecord(CalenorPerfAreaMenuVisual, "applyBackgroundVisual", (CACurrentMediaTime() - __areaT0) * 1000.0);
}

- (void)restorePanelVisuals {
    [self applyBackgroundVisual];
}

// r16：视觉指纹（玻璃开关 / 自定义背景开关 / 卡片尺寸 / 圆角）
- (void)stampVisuals {
    CalenorConfig *cfg = [CalenorConfig shared];
    _visGlass = [[CalenorTheme shared] glassEnabled];
    _visBgOn = [cfg boolForKey:@"panel_bg_on" default:NO];
    _visSize = _card ? _card.bounds.size : CGSizeZero;
    _visRadius = _card ? _card.layer.cornerRadius : 0.0;
    _visConfigVersion = cfg.configVersion;
    _visualsApplied = YES;
}

- (void)restorePanelVisualsIfNeeded {
    if (!_card) return;
    CGSize sz = _card.bounds.size;
    CGFloat r = _card.layer.cornerRadius;
    BOOL glass = [[CalenorTheme shared] glassEnabled];
    BOOL bgOn = [[CalenorConfig shared] boolForKey:@"panel_bg_on" default:NO];
    if (_visualsApplied && glass == _visGlass && bgOn == _visBgOn &&
        _visConfigVersion == [CalenorConfig shared].configVersion &&
        CGSizeEqualToSize(sz, _visSize) && r == _visRadius &&
        ![[CalenorTheme shared] glassNeedsRetry:_card]) {
        return; // 指纹一致且玻璃已健康挂载：材质与背景都还是上次的样子，不再重挂
    }
    [self applyBackgroundVisual];
    [self stampVisuals];
}

- (void)applyCurrentGlass {
    // [修复-GLASS] 开关/强度变化只重建一次 effect，不做截屏、不上传纹理。
    [self applyBackgroundVisual];
    [self stampVisuals];
}

// v1.9.0：面板飘雪语义升级——原卡片内 CalenorSnowView（小窗裁切雪、颜色固定白）整体移除，
// 改由 CalenorVisualFXCenter 的独立全屏雪窗承接（含面板上方），颜色/密度与全屏飘雪共用设置。
- (void)applySnow:(__unused BOOL)on {
    if (_snowView) { // 清掉历史版本可能残留的卡片雪
        [_snowView stop];
        [_snowView removeFromSuperview];
        _snowView = nil;
    }
}

#pragma mark - 供 CalenorConsoleUI 调用的类方法包装

+ (void)setPanelSnowEnabled:(BOOL)on {
    // v1.9.0：面板飘雪 = 全屏（含面板上方）柔光雪，独立于全屏飘雪；关闭即全部停止
    [[CalenorVisualFXCenter shared] setMenuSnowEnabled:on];
}

#pragma mark - v1.9.0 自定义面板背景（相册选图）

+ (void)presentPhotoPicker {
    if (@available(iOS 14.0, *)) {
        [[CalenorMenuPanel shared] presentPhotoPickerInternal];
    } else {
        [CalenorToastView showToast:@"相册选背景需要 iOS 14 及以上系统" isError:YES];
    }
}

- (void)presentPhotoPickerInternal API_AVAILABLE(ios(14.0)) {
    if (!self.window || self.window.hidden) {
        [CalenorToastView showToast:@"请先打开面板再选择背景" isError:YES];
        return;
    }
    PHPickerConfiguration *cfg = [[PHPickerConfiguration alloc] init];
    cfg.filter = [PHPickerFilter imagesFilter];
    cfg.selectionLimit = 1;
    PHPickerViewController *picker = [[PHPickerViewController alloc] initWithConfiguration:cfg];
    picker.delegate = self;
    [self.window.rootViewController presentViewController:picker animated:YES completion:nil];
}

- (void)picker:(PHPickerViewController *)picker didFinishPicking:(NSArray<PHPickerResult *> *)results API_AVAILABLE(ios(14.0)) {
    [picker dismissViewControllerAnimated:YES completion:nil];
    if (results.count == 0) return;
    NSItemProvider *provider = results.firstObject.itemProvider;
    if (![provider canLoadObjectOfClass:[UIImage class]]) {
        [CalenorToastView showToast:@"这张图选不了，换一张试试" isError:YES];
        return;
    }
    __weak typeof(self) weakSelf = self;
    [provider loadObjectOfClass:[UIImage class] completionHandler:^(__kindof id<NSItemProviderReading> obj, __unused NSError *err) {
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            UIImage *img = [obj isKindOfClass:[UIImage class]] ? (UIImage *)obj : nil;
            if (!self || !img) {
                [CalenorToastView showToast:@"图片读取失败，换一张试试" isError:YES];
                return;
            }
            // 降采样到最长边 1600px（大图不做原尺寸落盘，控制内存与解码开销）
            CGSize sz = img.size;
            CGFloat m = MAX(sz.width, sz.height);
            UIImage *out = img;
            if (m > 1600.0) {
                CGFloat k = 1600.0 / m;
                CGSize ds = CGSizeMake(floor(sz.width * k), floor(sz.height * k));
                UIGraphicsBeginImageContextWithOptions(ds, YES, 1.0);
                [img drawInRect:CGRectMake(0, 0, ds.width, ds.height)];
                out = UIGraphicsGetImageFromCurrentImageContext();
                UIGraphicsEndImageContext();
            }
            NSString *path = [[[CalenorConfig shared] configDir] stringByAppendingPathComponent:@"panel_bg.jpg"];
            NSData *jpg = UIImageJPEGRepresentation(out, 0.82);
            if (!jpg || ![jpg writeToFile:path atomically:YES]) {
                [CalenorToastView showToast:@"背景保存失败，请重试" isError:YES];
                return;
            }
            [[CalenorConfig shared] setBool:YES forKey:@"panel_bg_on"];
            [[CalenorConfig shared] saveNow];
            [self applyBackgroundVisual];
            [self stampVisuals]; // r16：换图后同步指纹
            [CalenorToastView showToast:@"面板背景已更新" isError:NO];
        });
    }];
}

+ (void)reloadGlassAppearance {
    [[CalenorMenuPanel shared] applyCurrentGlass];
}

// [r6] liquidGlassUsable 已随液态玻璃整体移除（统一系统毛玻璃）。

+ (void)setMusicMode:(BOOL)on animated:(BOOL)animated {
    [[CalenorMenuPanel shared] applyMusicMode:on animated:animated];
}
// -37 F5 自检：当前卡片 frame / 首页（非音乐模式）目标 frame
+ (CGRect)currentCardFrame {
    // -37 J18：UIKit frame 读取主线程化（自检/任何后台调用安全）
    if ([NSThread isMainThread]) return [CalenorMenuPanel shared]->_card.frame;
    __block CGRect f = CGRectZero;
    dispatch_sync(dispatch_get_main_queue(), ^{ f = [CalenorMenuPanel shared]->_card.frame; });
    return f;
}
+ (CGRect)homeCardFrameForBounds:(CGRect)b { return [[CalenorMenuPanel shared] cardFrameForBounds:b]; }
+ (CGFloat)homeCardRadiusForBounds:(CGRect)b {
    CGRect f = [[CalenorMenuPanel shared] cardFrameForBounds:b];
    return [[CalenorMenuPanel shared] cardRadiusForShortSide:MIN(f.size.width, f.size.height)];
}

// 音乐页进入/退出：iPad 横屏使用统一音乐 frame，打开只淡入；手机保持原缩放转场。
- (void)applyMusicMode:(BOOL)on animated:(BOOL)animated {
    if (!_card) { _musicMode = on; return; }
    if (_musicMode == on) return;
    _musicMode = on;
    CGRect b = CalenorScreenBounds(_window);
    BOOL r10 = [self r10MusicLandscapeForBounds:b];
    // -37 F1（静态实锤）：r10 iPad 横屏 on/off 一律控制台卡片 frame，不再放大到屏-10pt；
    // 否则 frameProvider/cardFrameProvider 读到的都是已放大 _card→双保险无效→满屏。手机/竖屏分支不动。
    CGRect target = (r10 || !on) ? [self cardFrameForBounds:b] : [self musicFrameForBounds:b];
    [self applyCardFrame:target];
    [self applyTitleBarMode]; // v1.8.0：标题/关闭/返回/dimButton 状态随模式切换
    if (r10) {
        if (on) CalenorThemeAnimateMusicWindowOpen(_card); // 只 alpha；关闭时 duration=0 直接返回
        return;
    }
    NSTimeInterval dur = CalenorTheme.transitionDuration;
    if (animated && dur > 0.01) {
        _card.transform = CGAffineTransformMakeScale(0.94, 0.94);
        [UIView animateWithDuration:dur delay:0
                            options:UIViewAnimationOptionCurveEaseOut
                         animations:^{ _card.transform = CGAffineTransformIdentity; }
                         completion:nil];
    }
}

+ (void)disableAllPlugin {
    [[CalenorMenuPanel shared] disableAll];
}

#pragma mark - 动作

- (void)closeTapped { [CalenorMenuPanel dismiss]; }

// v1.8.0 音乐页返回：不关面板，跳回控制台首页（switchToPage:0 内部会退出音乐大面板模式）
- (void)backToConsoleTapped {
    [[CalenorConsoleUI shared] switchToPage:0];
}

- (void)disableAll {
    // 一键紧急关闭：停所有 timer/刷新/hook 记录并隐藏全部窗口；写 plist 使重启 constructor 短路。
    CalenorConfig *cfg = [CalenorConfig shared];
    cfg.pluginDisabled = YES;
    [cfg saveNow];
    [[CalenorFPSHUDManager shared] hideAll];
    [[CalenorCPSHUDManager shared] hideAll];
    [[CalenorWorldLyrics shared] setEnabled:NO]; // r24：真 3D 歌词停渲染释放（A6.5）
    [[CalenorChatLyricsManager shared] disableAll]; // v1.9.4：2D 歌词停订阅释放
    [[CalenorPlayerEngine shared] stopAndRelease];     // 音乐播放停止并归还音频会话
    [[FloatingBallWindow shared] hide];
    [CalenorMenuPanel dismiss];
    [CalenorToastView showToast:@"已完全禁用并隐藏。恢复：App 文档/YiXiang_Tools/config.plist 将 plugin_disabled 改为 NO 后重启 App" isError:NO];
}


@end
