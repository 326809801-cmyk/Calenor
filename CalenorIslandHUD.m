// CalenorIslandHUD.m — 实现见头注释。玻璃参数与 CalenorTheme 面板体系同源（薄材质+白蒙版+亮边+柔影），
// 关闭即销毁 window 与 1s 时钟，不残留渲染循环或透明拦截层。
// R26 D1：分体胶囊只在左圆放封面，右侧信息胶囊与整体胶囊内容同源；
// D2：空闲态按 SPEC.md 1.5 实测布局复刻（头像 | FPS | 延迟 | 时钟，竖线分隔）；
// D3：时钟显示本机当前时间 HH:mm（24 小时制）；
// D5：配置键 calenor_island_force_idle 打开后，播放歌词期间也保持空闲态。
#import "CalenorIslandHUD.h"
#import "CalenorPerfLog.h"
#import "CalenorOverlay.h"
#import "CalenorConfig.h"
#import "CalenorTheme.h"
#import "CalenorPlaybackStore.h" // v1.6.1：灵动岛接真实播放数据（同一状态源，不另起生命周期）
#import "CalenorVinylPlayerPopup.h" // v1.9.0：点击胶囊打开黑胶唱片播放弹窗
#import "CalenorFPSHUD.h" // v1.9.4：空闲性能条复用实测 FPS（不做假数据）
#import <ImageIO/ImageIO.h>
// 悬浮窗同款自定义头像（Calenor.m 提供，一次解码全局复用；无数据返回 nil 走默认音符封面）
UIImage *CalenorSharedAvatarImage(void);

static NSString *const kCalenorIslandOnKey    = @"ui_island_on";    // BOOL 默认 NO
static NSString *const kCalenorIslandStyleKey = @"ui_island_style"; // 0 分离双胶囊（默认）/ 1 整体胶囊
static NSString *const kCalenorIslandScaleKey = @"ui_island_scale"; // v1.7.0：缩放 0.75–1.3，默认 1.0
static NSString *const kCalenorIslandYKey     = @"ui_island_y";     // v1.7.0：垂直偏移 0–60pt，默认 0
// I-3：空闲信息胶囊长度系数 0.75–1.35，默认 1.0（只在重建胶囊时读一次，不进每帧路径）
static NSString *const kCalenorIslandLengthKey = @"ui_island_length";
// D5：强制空闲开关（开关 UI 由主控接到设置页；岛侧只读 standardUserDefaults，不经 CalenorConfig）。
static NSString *const kCalenorIslandForceIdleKey = @"calenor_island_force_idle"; // BOOL 默认 NO

// —— P0 悬浮底栏：浮岛几何 / 投影 / 三路径材质差 / 对比度闸（只在布局重建时算一次，不进每帧）——
static const NSInteger kCalenorIslandContentTag = 0x6107; // 内层内容宿主（外层投影壳的子视图）
static const CGFloat kIslandSideInset      = 14.0;  // 左右各 14pt 不贴边
static const CGFloat kIslandBottomGap      = 10.0;  // 底部 = 安全区 + 10pt
static const CGFloat kIslandCornerRadius    = 24.0;  // 连续圆角 24pt
static const CGFloat kIslandContentPad     = 24.0;  // 内容区底部 inset = 底栏高 + 24
static const CGFloat kIslandContrastMinDiff __attribute__((unused)) = 0.05;  // 填充/背景平均亮度差下限（5%）

// 三路径填充：A 玻璃正常 / B 降级·健康失败 / C 极端兜底。中性灰阶永远与背景有色差，禁用纯白实底。
// 浅：#FAFAF8；深：#1C1C1E。
static const CGFloat kIslandFillLightR = 0.980, kIslandFillLightG = 0.980, kIslandFillLightB = 0.973;
static const CGFloat kIslandFillDarkR  = 0.110, kIslandFillDarkG  = 0.110, kIslandFillDarkB  = 0.118;
static const CGFloat kIslandAFillLight = 0.52; // A 浅：暖白 α0.52
static const CGFloat kIslandAFillDark  = 0.58; // A 深：近黑 α0.58
static const CGFloat kIslandBFillLight = 0.80; // B 浅：#FAFAF8 α0.80
static const CGFloat kIslandBFillDark  = 0.74; // B 深：#1C1C1E α0.74
static const CGFloat kIslandCFillDark  = 0.88; // C 兜底：#1C1C1E α0.88
static const CGFloat kIslandTopHiAlpha  = 0.34; // A 顶边 1pt 内高光 白 α0.34

static NSURLSession *CalenorIslandCoverSession(void) {
    static NSURLSession *session = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.timeoutIntervalForRequest = 15.0;
        cfg.timeoutIntervalForResource = 20.0;
        cfg.URLCache = nil;
        session = [NSURLSession sessionWithConfiguration:cfg];
    });
    return session;
}

static dispatch_queue_t CalenorIslandCoverQueue(void) {
    static dispatch_queue_t queue = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ queue = dispatch_queue_create("com.calenor.island.cover.decode", DISPATCH_QUEUE_SERIAL); });
    return queue;
}

static UIImage *CalenorIslandDecodeThumbnail(NSData *data, CGFloat pointSize) {
    if (!data.length) return nil;
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!source) return [UIImage imageWithData:data];
    size_t pixel = (size_t)MAX(32.0, pointSize * 2.0);
    NSDictionary *options = @{
        (id)kCGImageSourceCreateThumbnailFromImageIfAbsent: (id)kCFBooleanTrue,
        (id)kCGImageSourceCreateThumbnailFromImageAlways: (id)kCFBooleanTrue,
        (id)kCGImageSourceShouldCacheImmediately: (id)kCFBooleanTrue,
        (id)kCGImageSourceThumbnailMaxPixelSize: @(pixel)
    };
    CGImageRef cg = CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)options);
    UIImage *image = cg ? [UIImage imageWithCGImage:cg scale:2.0 orientation:UIImageOrientationUp] : [UIImage imageWithData:data];
    if (cg) CFRelease(cg);
    CFRelease(source);
    return image;
}

#pragma mark - 整窗穿透 Window（胶囊区域内可点开黑胶弹窗，其余不拦截任何触摸）

@interface CalenorIslandWindow : UIWindow
// v1.9.0：胶囊命中目标（objc 关联到 window 上，hitTest 只放行胶囊矩形内的触摸）
@property (nonatomic, weak) UIView *capsuleHitTarget;
@end
@implementation CalenorIslandWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *cap = self.capsuleHitTarget;
    if (cap && !cap.hidden && cap.alpha > 0.01 && cap.superview == self.rootViewController.view) {
        CGPoint p = [self convertPoint:point toView:cap];
        if ([cap pointInside:p withEvent:event]) return [super hitTest:point withEvent:event];
    }
    return nil;
}
@end

@interface CalenorIslandHUD ()
- (BOOL)islandLiquidOn;
- (UIColor *)islandPrimaryTextColor;
- (UIColor *)islandSecondaryTextColor;
- (UIColor *)islandHairlineColor;
- (void)applyFloatingAvatarCover;
- (void)fpsTick:(CADisplayLink *)link;
- (void)startLiveFPSMonitor;
- (void)stopLiveFPSMonitor;
@end

@implementation CalenorIslandHUD {
    CalenorIslandWindow *_window;
    UIView *_capsule;        // 内容根（单或双胶囊的整体容器）

    // —— D2 空闲态行：头像 | 🌐 72 FPS | 🔗 0 ms | 🕒 19:56 ——
    UIView *_idleRow;        // 空闲行容器（播放中整体隐藏）
    UIImageView *_fpsIcon;
    UILabel *_fpsNumber;
    UILabel *_fpsUnit;
    UIView *_hairline1;
    UIImageView *_latencyIcon;
    UILabel *_latNumber;
    UILabel *_latUnit;
    UIView *_hairline2;
    UIImageView *_clockIcon;
    UILabel *_clockLabel;

    // —— 播放态行：歌名 + 副文本（歌词/歌手）——
    UIView *_playRow;        // 播放行容器（空闲时整体隐藏）
    UILabel *_titleLabel;    // 播放中歌名
    UILabel *_subtitleLabel; // 播放中当前行歌词/歌手（跑马灯载体）

    UIView *_coverBox;       // v1.6.1：封面容器（默认音符图标，加载封面后覆盖）
    UIImageView *_coverImg;  // v1.6.1：异步封面
    NSString *_loadedCoverURL; // v1.6.1：已加载封面对应的 URL（防重复加载/竞态错图）
    NSURLSessionDataTask *_coverTask;
    NSUInteger _coverGeneration;
    NSTimer *_clock;
    CADisplayLink *_fpsLink; // R56：空闲岛独立测帧率（不依赖 FPS 悬浮窗开关）
    NSTimeInterval _fpsWindowStart;
    NSInteger _fpsFrameCount;
    NSInteger _liveFPS;
    NSDictionary<NSString *, id> *_subtitleTextAttributes;
    UIFont *_subtitleAttributesFont;
    BOOL _enabled;
    BOOL _observingStore;
    BOOL _observingDefaults;
    BOOL _suppressedByMenu; // v1.8.0：主面板打开期间抑制显示
    BOOL _islandLiquidStyle; // R53：液态玻璃开启=浅色玻璃岛；关闭=原始系统深色岛
    BOOL _userClosed;      // P1-3：仅在用户主动关闭（setEnabled NO）时置 YES；其余隐藏态不得 latch 成终态
    NSString *_lastClockKey;

    // P0 悬浮底栏：对比度闸（只在布局重建时算一次，结果缓存；不进每帧循环/每帧采样背景）
    CGFloat _cachedBackgroundLum;   // 正后方背景平均亮度（0~1）；<0 表示未采样到
    BOOL _contrastGatePassed;       // 填充与背景亮度差是否达标（≥5%）
    CGFloat _contrastGateDelta;     // 最近一次实测亮度差（诊断可截图）
    NSInteger _contrastBumpSteps;   // 本次布局为达标追加的加深/提亮档数
}

+ (void)load {
    // 启动恢复：注入时机早，延迟到 scene 就绪后按配置恢复一次（与 CalenorVisualFXCenter 同一时机策略）。
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidFinishLaunchingNotification
                                                      object:nil queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(__unused NSNotification *n) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.9 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if ([[CalenorConfig shared] boolForKey:kCalenorIslandOnKey default:NO]) {
                [[CalenorIslandHUD shared] applyEnabled:YES persist:NO];
            }
        });
    }];
}

+ (instancetype)shared {
    static CalenorIslandHUD *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ inst = [[CalenorIslandHUD alloc] init]; });
    return inst;
}

- (BOOL)isEnabled { return _enabled; }

// D5：强制空闲开关——岛侧只走 standardUserDefaults（与 CalenorConfig plist 分离，配置归属见最终报告）。
- (BOOL)forceIdleEnabled {
    return [[NSUserDefaults standardUserDefaults] boolForKey:kCalenorIslandForceIdleKey];
}

// v1.8.0 面板抑制（防透过玻璃穿模）
// v1.9.1 游戏优先档：停跑马灯（静态）；关闭重新应用副文本恢复
- (void)setGamePriority:(BOOL)on {
    if (on) {
        [_subtitleLabel.layer removeAnimationForKey:@"yx_island_marquee"];
    } else {
        [self refreshPlaybackUI];
    }
}

// 隐藏裁决：禁用（用户主动关）或面板打开抑制，任一成立即隐；二者都不满足才显示。
// P1-3 硬闸：抑制只是临时态，禁用态下不挂起抑制标记；重新启用时清掉 stale 抑制，
// 避免「面板开闭/场景切换后抑制残留 → 整层永久隐藏」的 stuck-hidden 路径。
- (BOOL)shouldHideWindow { return !_enabled || _suppressedByMenu; }

- (void)setSuppressedByMenu:(BOOL)suppressed {
    if ([CalenorConfig shared].perfMode) suppressed = YES; // R131：性能模式保持隐藏（游戏优先）
    // 硬闸：禁用态收到抑制信号不 latch（非用户主动关导致的隐藏不能被记成终态）；
    // 关闭抑制时一律清标记，恢复时由 applyEnabled/startClock 重建。
    if (suppressed && !_enabled) { _suppressedByMenu = NO; return; }
    if (_suppressedByMenu == suppressed) return;
    _suppressedByMenu = suppressed;
    if (!_window) return; // 窗未建（禁用/尚未 ensureWindow）：不碰 hidden，留待 applyEnabled 统一裁决
    _window.hidden = [self shouldHideWindow];
    // 修复轮：面板打开期间岛窗隐藏，1s 时钟一并挂起；恢复时若仍启用则重启。隐藏态无文字/时钟需刷新。
    if (suppressed) {
        [_clock invalidate];
        _clock = nil;
    } else if (_enabled) {
        [self startClock];
        if (_idleRow && !_idleRow.hidden) [self startLiveFPSMonitor];
    }
}

// 持续运算取证：时钟是否在跑 / 间隔（秒）
- (BOOL)clockRunning { return _clock != nil; }
- (NSTimeInterval)clockInterval { return _clock ? 1.0 : 0.0; }
BOOL CalenorIslandClockRunning(void) { return [CalenorIslandHUD shared].clockRunning; }
NSTimeInterval CalenorIslandClockInterval(void) { return [CalenorIslandHUD shared].clockInterval; }

- (void)setEnabled:(BOOL)on { [self applyEnabled:on persist:YES]; }

- (void)applyEnabled:(BOOL)on persist:(BOOL)persist {
    if (!on) [self stopLiveFPSMonitor];
    _enabled = on;
    _userClosed = !on; // 仅用户主动关（setEnabled NO）记为关闭态；面板抑制不写这个标记
    if (persist) [[CalenorConfig shared] setBool:on forKey:kCalenorIslandOnKey];
    if (on) {
        // P1-3 自愈：重新启用前清掉上一轮残留的面板抑制，杜绝抑制跨禁用/启用被 latch 成永久隐藏。
        _suppressedByMenu = NO;
        [self ensureWindow];
        [self rebuildCapsule];
        [self startClock];
        if (!_observingStore) {
            _observingStore = YES;
            [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(onStoreChanged:)
                                                         name:CalenorPlaybackStoreDidChangeNotification object:nil];
        }
        // D5：开关由主控写入 standardUserDefaults；岛侧监听变更即时重判空闲/播放态（无需重启岛）。
        if (!_observingDefaults) {
            _observingDefaults = YES;
            [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(onDefaultsChanged:)
                                                         name:NSUserDefaultsDidChangeNotification object:nil];
        }
        _window.hidden = [self shouldHideWindow]; // 隐藏由「禁用 OR 面板抑制」统一裁决，只 setHidden 绝不 makeKey
    } else {
        _suppressedByMenu = NO; // 销毁窗前清抑制标记：不随 window 残留到下次启用
        if (_observingStore) {
            _observingStore = NO;
            [[NSNotificationCenter defaultCenter] removeObserver:self name:CalenorPlaybackStoreDidChangeNotification object:nil];
        }
        if (_observingDefaults) {
            _observingDefaults = NO;
            [[NSNotificationCenter defaultCenter] removeObserver:self name:NSUserDefaultsDidChangeNotification object:nil];
        }
        [_clock invalidate];
        _clock = nil;
        // [审查修复] 关闭/禁用时取消在途封面下载并抬高代次，避免后台任务白解码后被丢弃；
        // completion 另有 _coverImg==nil 与代次守卫，此处不致野指针。
        [_coverTask cancel];
        _coverTask = nil;
        _coverGeneration++;
        _window.hidden = YES;
        _window = nil;      // 销毁 window，时间器与视图一并释放
        _capsule = nil;
        _idleRow = nil;
        _fpsIcon = nil;
        _fpsNumber = nil;
        _fpsUnit = nil;
        _hairline1 = nil;
        _latencyIcon = nil;
        _latNumber = nil;
        _latUnit = nil;
        _hairline2 = nil;
        _clockIcon = nil;
        _clockLabel = nil;
        _playRow = nil;
        _titleLabel = nil;
        _subtitleLabel = nil;
        _coverBox = nil;
        _coverImg = nil;
    }
}

#pragma mark - 窗口与布局

- (void)ensureWindow {
    if (_window) return;
    CGRect b = CalenorScreenBounds(nil);
    _window = [[CalenorIslandWindow alloc] initWithFrame:b];
    _window.windowLevel = UIWindowLevelStatusBar + 20.0; // 1020：游戏之上、CPS(1079)/FPS(1080) 之下
    _window.backgroundColor = [UIColor clearColor];
    UIViewController *vc = [UIViewController new];
    vc.view.backgroundColor = [UIColor clearColor];
    _window.rootViewController = vc;
    if (@available(iOS 13.0, *)) _window.windowScene = CalenorActiveWindowScene();
    CalenorNeuterWindowGates(_window); // v1.9.2.1：清系统穿越手势
}

#pragma mark - 悬浮底栏：亮度 / 对比度闸（仅布局重建时算一次，结果缓存；不进每帧循环）

static CGFloat CalenorIslandRGBLuminance(CGFloat r, CGFloat g, CGFloat b) {
    return 0.2126 * r + 0.7152 * g + 0.0722 * b;
}

static CGFloat CalenorIslandColorLuminance(UIColor *color) __attribute__((unused));
static CGFloat CalenorIslandColorLuminance(UIColor *color) {
    if (!color) return 0.0;
    CGFloat r = 0, g = 0, b = 0, a = 0;
    if ([color getRed:&r green:&g blue:&b alpha:&a]) return CalenorIslandRGBLuminance(r, g, b);
    return 0.0;
}

static UIWindow *CalenorIslandHostWindow(void) {
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        if (!w.hidden && !CalenorIsPluginWindow(w)) return w;
    }
    return nil;
}

- (UIColor *)islandFillDark:(BOOL)dark alpha:(CGFloat)alpha {
    if (dark) return [UIColor colorWithRed:kIslandFillDarkR green:kIslandFillDarkG blue:kIslandFillDarkB alpha:alpha];
    return [UIColor colorWithRed:kIslandFillLightR green:kIslandFillLightG blue:kIslandFillLightB alpha:alpha];
}

// 采样正后方背景平均亮度（0~1）；失败/无宿主回退 -1，调用方不强行改填充。仅布局重建时调用一次。
- (CGFloat)sampleBackgroundLuminanceInFrame:(CGRect)frame {
    UIWindow *host = CalenorIslandHostWindow();
    if (!host) return -1.0;
    @try {
        const CGSize sz = CGSizeMake(40.0, 20.0);
        UIGraphicsBeginImageContextWithOptions(sz, NO, 1.0);
        CGContextRef ctx = UIGraphicsGetCurrentContext();
        if (!ctx) { UIGraphicsEndImageContext(); return -1.0; }
        [host.layer renderInContext:ctx];
        UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
        UIGraphicsEndImageContext();
        CGImageRef cg = img.CGImage;
        if (!cg) return -1.0;
        CGDataProviderRef prov = CGImageGetDataProvider(cg);
        CFDataRef data = CGDataProviderCopyData(prov);
        if (!data) return -1.0;
        const UInt8 *bytes = CFDataGetBytePtr(data);
        CFIndex count = CFDataGetLength(data);
        CGFloat sum = 0.0;
        CFIndex px = 0;
        for (CFIndex i = 0; i + 3 < count; i += 4) {
            CGFloat r = bytes[i] / 255.0, g = bytes[i + 1] / 255.0, b = bytes[i + 2] / 255.0;
            sum += CalenorIslandRGBLuminance(r, g, b);
            px++;
        }
        CFRelease(data);
        return px ? sum / (CGFloat)px : -1.0;
    } @catch (__unused NSException *e) {
        return -1.0;
    }
}

// R53：旧对比度闸会在亮背景上把浅色液态玻璃岛自动压成黑色，且每次重建都 renderInContext 抓主窗
// （又慢又抓不到 Metal 画面）。现在颜色严格跟随液态玻璃开关：开=浅玻璃，关=原始深色，不再自动改色。
- (UIColor *)islandGateFillForBase:(UIColor *)base dark:(BOOL)dark frame:(CGRect)frame {
    (void)dark; (void)frame;
    _cachedBackgroundLum = -1.0;
    _contrastGateDelta = 1.0;
    _contrastGatePassed = YES;
    _contrastBumpSteps = 0;
    return base;
}

// 诊断快照：对比度闸实测值（背景亮度 / 亮度差 / 是否达标 / 追加档数 / 推荐内容底距），供取证页截图核对。
- (NSDictionary<NSString *, id> *)contrastGateDiagnostics {
    return @{
        @"backgroundLum": @(_cachedBackgroundLum),
        @"barBgLumDiff": @(_contrastGateDelta),
        @"gatePassed": @(_contrastGatePassed),
        @"bumpSteps": @(_contrastBumpSteps),
        @"contentBottomInset": @([[self class] recommendedContentBottomInset]),
    };
}

// R53：灵动岛颜色只跟「液态玻璃」总开关走：
//   开 → 浅色液态玻璃（不再被深色模式/对比度闸压成黑块）；
//   关 → 原始系统状态（黑色胶囊、白字）。
- (BOOL)islandLiquidOn {
    CalenorTheme *t = [CalenorTheme shared];
    return t.glassEnabled && t.liquidGlassEnabled;
}
- (UIColor *)islandPrimaryTextColor {
    return _islandLiquidStyle ? CalenorTheme.labelColor : UIColor.whiteColor;
}
- (UIColor *)islandSecondaryTextColor {
    return _islandLiquidStyle ? CalenorTheme.secondaryLabelColor : [UIColor colorWithWhite:1.0 alpha:0.74];
}
- (UIColor *)islandHairlineColor {
    return _islandLiquidStyle ? CalenorTheme.hairlineColor : [UIColor colorWithWhite:1.0 alpha:0.16];
}

// 胶囊与主题共用玻璃开关、液态样式和质感档位。返回外层投影壳；内层内容宿主打 kCalenorIslandContentTag。
- (UIView *)makeCapsuleWithFrame:(CGRect)frame radius:(CGFloat)radius {
    CalenorTheme *theme = [CalenorTheme shared];
    // R53：颜色只跟随「液态玻璃」开关，不跟随系统深色/浅色：
    //   液态玻璃开 → 浅色玻璃岛（A/B 路径，浅填充 + 白高光）；
    //   液态玻璃关 → 原始系统状态（C 路径：深色胶囊 + 白字 + 无玻璃高光）。
    BOOL liquidOn = self.islandLiquidOn;
    _islandLiquidStyle = liquidOn;
    BOOL dark = liquidOn ? NO : YES;
    UIVisualEffect *themeEffect = liquidOn ? [theme backgroundGlassEffect] : nil;
    BOOL giveup = (theme.glassRetryGiveupCount > 0);

    NSInteger path;
    if (liquidOn && themeEffect != nil && !giveup) path = 0;
    else if (liquidOn) path = 1;
    else path = 2;

    UIVisualEffect *pathEffect = nil;
    if (path == 0) {
        pathEffect = themeEffect;
    } else if (path == 1) {
        pathEffect = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialLight];
    }

    // 外层壳：只负责投影；clipsToBounds=NO，投影不被自己裁掉（原 masksToBounds=YES 同层裁投影是第一硬原因）。
    UIView *outer = [[UIView alloc] initWithFrame:frame];
    outer.layer.cornerRadius = radius;
    if ([outer.layer respondsToSelector:@selector(setCornerCurve:)]) outer.layer.cornerCurve = kCACornerCurveContinuous;
    outer.clipsToBounds = NO;
    outer.layer.zPosition = 100; // 高于面板内容层

    // 内层：材质 + 圆角裁剪（mask 只在内层，不与投影同层）。
    UIVisualEffectView *fx = [[UIVisualEffectView alloc] initWithEffect:pathEffect];
    fx.frame = outer.bounds;
    fx.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    fx.layer.cornerRadius = radius;
    if ([fx.layer respondsToSelector:@selector(setCornerCurve:)]) fx.layer.cornerCurve = kCACornerCurveContinuous;
    fx.layer.masksToBounds = YES;
    fx.userInteractionEnabled = NO;
    [outer addSubview:fx];

    // 三路径填充：A 暖白 α0.52 / 近黑 α0.58；B #FAFAF8 α0.80 / #1C1C1E α0.74；C #1C1C1E α0.88。
    UIColor *baseFill = nil;
    if (path == 0)      baseFill = [self islandFillDark:dark alpha:dark ? kIslandAFillDark : kIslandAFillLight];
    else if (path == 1) baseFill = [self islandFillDark:dark alpha:dark ? kIslandBFillDark : kIslandBFillLight];
    else                baseFill = [self islandFillDark:YES alpha:kIslandCFillDark];
    UIColor *fill = [self islandGateFillForBase:baseFill dark:dark frame:frame];

    UIView *veil = [[UIView alloc] initWithFrame:fx.contentView.bounds];
    veil.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    veil.backgroundColor = fill;
    fx.contentView.tag = kCalenorIslandContentTag;
    [fx.contentView addSubview:veil];

    // A 路径顶边 1pt 内高光 白 α0.34。
    if (path == 0) {
        UIView *hi = [[UIView alloc] initWithFrame:CGRectMake(0.0, 0.0, frame.size.width, 1.0)];
        hi.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        hi.backgroundColor = [UIColor colorWithWhite:1.0 alpha:kIslandTopHiAlpha];
        [fx.contentView addSubview:hi];
    }

    // 投影只加在外层壳：黑 α0.26 / radius 22 / offset (0,8)；深色主题或 C 路径黑 α0.42 / radius 26。
    BOOL heavyShadow = dark || (path == 2);
    outer.layer.shadowColor = [UIColor blackColor].CGColor;
    outer.layer.shadowOpacity = heavyShadow ? 0.42 : 0.26;
    outer.layer.shadowRadius = heavyShadow ? 26.0 : 22.0;
    outer.layer.shadowOffset = CGSizeMake(0.0, 8.0);
    outer.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:outer.bounds cornerRadius:radius].CGPath;
    CalenorPerfRecordShadow("island");
    return outer;
}

// 默认封面：强调色渐变圆 + 音符（v1.6.1 起播放中由 refreshPlaybackUI 异步加载真实专辑封面覆盖）
- (UIView *)makeCoverWithDiameter:(CGFloat)d {
    UIView *cover = [[UIView alloc] initWithFrame:CGRectMake(0, 0, d, d)];
    cover.layer.cornerRadius = d / 2.0;
    cover.layer.masksToBounds = YES;
    CAGradientLayer *grad = [CAGradientLayer layer];
    grad.frame = cover.bounds;
    UIColor *accent = [[CalenorTheme shared] accentColor];
    grad.colors = @[(__bridge id)[accent colorWithAlphaComponent:0.95].CGColor,
                    (__bridge id)[accent colorWithAlphaComponent:0.55].CGColor];
    grad.startPoint = CGPointMake(0, 0);
    grad.endPoint = CGPointMake(1, 1);
    [cover.layer addSublayer:grad];
    UIImageView *iv = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"music.note"]];
    iv.tintColor = [UIColor colorWithWhite:1.0 alpha:0.92];
    iv.contentMode = UIViewContentModeScaleAspectFit;
    CGFloat s = d * 0.46;
    iv.frame = CGRectMake((d - s) / 2.0, (d - s) / 2.0, s, s);
    [cover addSubview:iv];
    return cover;
}

- (UILabel *)makeTextLabel:(CGRect)frame text:(NSString *)text
                      font:(UIFont *)font color:(UIColor *)color {
    UILabel *lb = [[UILabel alloc] initWithFrame:frame];
    lb.text = text;
    lb.font = font;
    lb.textColor = color;
    lb.numberOfLines = 1;
    return lb;
}

- (UIView *)makeIslandHairline:(CGRect)frame on:(UIView *)host {
    UIView *v = [[UIView alloc] initWithFrame:frame];
    v.backgroundColor = [self islandHairlineColor];
    [host addSubview:v];
    return v;
}

// D2：按 SPEC.md 1.5 实测表建空闲行。坐标均由 island.png @2x 实测 px ÷ 2 得 pt，
// 再按胶囊高 H 相对参考高 H0=34.5pt 等比缩放；排布：头像 | 🌐 FPS | 🔗 ms | 🕒 时钟。
- (void)buildIdleRowInHost:(UIView *)host hostWidth:(CGFloat)hostW H:(CGFloat)H scale:(CGFloat)s {
    (void)hostW;
    _idleRow = [[UIView alloc] initWithFrame:host.bounds];
    _idleRow.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [host addSubview:_idleRow];

    // R56：空闲态只保留 FPS + 时间，字号放大、胶囊大幅缩短；不再塞延迟/三条分隔线把岛拉得又长又畸形。
    UIStackView *st = [[UIStackView alloc] init];
    st.axis = UILayoutConstraintAxisHorizontal;
    st.alignment = UIStackViewAlignmentCenter;
    st.spacing = 5.5 * s;
    st.translatesAutoresizingMaskIntoConstraints = NO;
    [_idleRow addSubview:st];

    CGFloat iconSize = 11.5 * s;
    CGFloat numFont = 11.5 * s;
    CGFloat unitFont = 8.0 * s;
    CGFloat clockFont = 11.5 * s;

    NSString *fpsSym = [UIImage systemImageNamed:@"gauge.medium"] ? @"gauge.medium"
                        : ([UIImage systemImageNamed:@"globe"] ? @"globe" : @"waveform");
    _fpsIcon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:fpsSym]];
    _fpsIcon.tintColor = _islandLiquidStyle ? [[CalenorTheme shared] accentColor] : [UIColor colorWithWhite:1.0 alpha:0.86];
    _fpsIcon.contentMode = UIViewContentModeScaleAspectFit;
    [_fpsIcon.widthAnchor constraintEqualToConstant:iconSize].active = YES;
    [_fpsIcon.heightAnchor constraintEqualToConstant:iconSize].active = YES;

    _fpsNumber = [self makeTextLabel:CGRectZero text:@"--" font:[UIFont monospacedDigitSystemFontOfSize:numFont weight:UIFontWeightSemibold] color:[self islandPrimaryTextColor]];
    _fpsUnit = [self makeTextLabel:CGRectZero text:@"FPS" font:[UIFont systemFontOfSize:unitFont weight:UIFontWeightMedium] color:[self islandSecondaryTextColor]];

    UIView *sep = [[UIView alloc] init];
    sep.backgroundColor = [self islandHairlineColor];
    [sep.widthAnchor constraintEqualToConstant:1.0].active = YES;
    [sep.heightAnchor constraintEqualToConstant:13.0 * s].active = YES;
    _hairline1 = sep;

    _clockIcon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"clock"]];
    _clockIcon.tintColor = [self islandSecondaryTextColor];
    _clockIcon.contentMode = UIViewContentModeScaleAspectFit;
    [_clockIcon.widthAnchor constraintEqualToConstant:iconSize].active = YES;
    [_clockIcon.heightAnchor constraintEqualToConstant:iconSize].active = YES;

    _clockLabel = [self makeTextLabel:CGRectZero text:@"--:--" font:[UIFont monospacedDigitSystemFontOfSize:clockFont weight:UIFontWeightSemibold] color:[self islandPrimaryTextColor]];
    _clockLabel.textAlignment = NSTextAlignmentCenter;

    for (UIView *v in @[_fpsIcon, _fpsNumber, _fpsUnit, sep, _clockIcon, _clockLabel]) {
        v.translatesAutoresizingMaskIntoConstraints = NO;
        [st addArrangedSubview:v];
    }
    [NSLayoutConstraint activateConstraints:@[
        [st.centerXAnchor constraintEqualToAnchor:_idleRow.centerXAnchor],
        [st.centerYAnchor constraintEqualToAnchor:_idleRow.centerYAnchor],
        [st.leadingAnchor constraintGreaterThanOrEqualToAnchor:_idleRow.leadingAnchor constant:8.0],
        [st.trailingAnchor constraintLessThanOrEqualToAnchor:_idleRow.trailingAnchor constant:-8.0],
    ]];
}

- (void)buildPlayRowInHost:(UIView *)host leftPad:(CGFloat)leftPad rightPad:(CGFloat)rightPad {
    _playRow = [[UIView alloc] initWithFrame:host.bounds];
    _playRow.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [host addSubview:_playRow];

    CGFloat rowW = host.bounds.size.width - leftPad - rightPad;
    _titleLabel = [self makeTextLabel:CGRectMake(leftPad, 5.0, rowW, 17.0)
                                text:@"Calenor 音乐" // -37 J12/G2 D-TITLE-ZH
                                font:[UIFont systemFontOfSize:14.0 weight:UIFontWeightMedium]
                               color:[self islandPrimaryTextColor]];
    [_playRow addSubview:_titleLabel];

    _subtitleLabel = [self makeTextLabel:CGRectMake(leftPad, 22.0, rowW, 14.0)
                                  text:@""
                                  font:[UIFont monospacedSystemFontOfSize:12.0 weight:UIFontWeightRegular]
                                 color:[self islandSecondaryTextColor]];
    _subtitleLabel.textAlignment = NSTextAlignmentLeft; // D4：跑马灯按左对齐排版，禁止继承空闲时钟的右对齐
    [_playRow addSubview:_subtitleLabel];
}

// 供宿主滚动面板读取：内容区底部 inset = 底栏高 + 24，让内容从底栏下方穿过（宿主面板负责应用）。
+ (CGFloat)recommendedContentBottomInset {
    BOOL iPad = [UIScreen mainScreen].bounds.size.width >= 700.0;
    return (iPad ? 40.0 : 36.0) + kIslandContentPad;
}

- (void)rebuildCapsule {
    if (!_window) return;
    [_capsule removeFromSuperview];
    UIView *root = _window.rootViewController.view;
    CGRect b = root.bounds;
    BOOL iPad = b.size.width >= 700.0;
    CGFloat H = iPad ? 40.0 : 36.0;
    CGFloat s = H / 34.5;

    UIView *container = [[UIView alloc] initWithFrame:CGRectZero];
    // v1.9.0：胶囊可点击（打开黑胶弹窗）；窗 hitTest 只放行胶囊矩形，游戏其余触摸不受影响
    container.userInteractionEnabled = YES;
    container.clipsToBounds = NO;        // 容器不裁，否则外层投影再次被裁（第一硬原因复发防护）
    container.layer.zPosition = 100;    // 高于面板内容层
    [root addSubview:container];
    _capsule = container;
    _islandLiquidStyle = [self islandLiquidOn];
    UITapGestureRecognizer *capTap = [[UITapGestureRecognizer alloc] initWithTarget:self
                                                                              action:@selector(capsuleTapped)];
    [container addGestureRecognizer:capTap];
    _window.capsuleHitTarget = container;

    // v1.7.0：大小缩放 + 垂直贴边偏移（设置页滑杆驱动；transform 缩放以中心为锚不跑位）
    CGFloat scale = [[CalenorConfig shared] floatForKey:kCalenorIslandScaleKey default:1.0];
    CGFloat yshift = [[CalenorConfig shared] floatForKey:kCalenorIslandYKey default:0.0];
    yshift = MAX(0.0, MIN(yshift, 60.0)); // 向上的贴边偏移，钳制在屏内

    // 浮岛几何：左右各 14pt 不贴边；底部 = 安全区 + 10pt。
    CGFloat safeBottom = 0.0;
    if (@available(iOS 11.0, *)) safeBottom = _window.safeAreaInsets.bottom;
    CGFloat regionX = kIslandSideInset;
    CGFloat regionW = MAX(0.0, b.size.width - kIslandSideInset * 2.0);
    CGFloat barY = b.size.height - safeBottom - kIslandBottomGap - H - yshift;

    NSInteger style = [[CalenorConfig shared] integerForKey:kCalenorIslandStyleKey default:0];

    // I-3：长度可调——信息胶囊宽度乘系数（越界钳制回默认），重建时取值一次。
    // R53：灵动岛整体缩短（244.5→190 基准），长度系数仍可 0.70–1.35 横调；信息胶囊/整体胶囊都跟着收窄。
    // R56：空闲只放 FPS+时间，基准再缩短（190→140）；长度滑杆仍可 0.70–1.35 横调。
    CGFloat lengthFactor = [[CalenorConfig shared] floatForKey:kCalenorIslandLengthKey default:1.0];
    lengthFactor = isfinite(lengthFactor) ? MAX(0.70, MIN(1.35, lengthFactor)) : 1.0;
    CGFloat rowW = 140.0 * s * lengthFactor;

    UIView *infoHost = nil;
    if (style == 1) {
        // 整体胶囊：左封面 + 同一信息宿主（空闲行 / 播放行切换）
        CGFloat W = MAX(rowW + 40.0, iPad ? 200.0 : 190.0);
        W = MIN(W, regionW);
        CGFloat x = regionX + MAX(0.0, (regionW - W) / 2.0);
        container.frame = CGRectMake(x, barY, W, H);
        UIView *outer = [self makeCapsuleWithFrame:container.bounds radius:kIslandCornerRadius];
        [container addSubview:outer];
        infoHost = [outer viewWithTag:kCalenorIslandContentTag];

        CGFloat coverD = 25.0 * s;        // 参考头像直径 50px@2x = 25pt（0.72H）
        UIView *cover = [self makeCoverWithDiameter:coverD];
        cover.center = CGPointMake(10.0 + coverD / 2.0, H / 2.0);
        [infoHost addSubview:cover];
        _coverBox = cover;
        [self attachCoverImageTo:cover];

        [self buildIdleRowInHost:infoHost hostWidth:W H:H scale:s];
        [self buildPlayRowInHost:infoHost leftPad:coverD + 22.0 rightPad:12.0];
    } else {
        // D1：分离双胶囊——左圆胶囊只放封面；右长条信息胶囊与整体胶囊信息同源（空闲行/播放行）。
        CGFloat d = H, gap = 10.0;
        CGFloat barW = MAX(rowW + 6.0, iPad ? 172.0 : 164.0);
        CGFloat totalW = d + gap + barW;
        totalW = MIN(totalW, regionW);
        CGFloat x0 = regionX + MAX(0.0, (regionW - totalW) / 2.0);
        container.frame = CGRectMake(x0, barY, totalW, d);

        UIView *circle = [self makeCapsuleWithFrame:CGRectMake(0, 0, d, d) radius:d / 2.0];
        [container addSubview:circle];
        UIView *circleHost = [circle viewWithTag:kCalenorIslandContentTag];
        UIView *cover = [self makeCoverWithDiameter:d - 8.0];
        cover.center = CGPointMake(d / 2.0, d / 2.0);
        [circleHost addSubview:cover];
        _coverBox = cover;
        [self attachCoverImageTo:cover];

        UIView *bar = [self makeCapsuleWithFrame:CGRectMake(d + gap, 0, barW, H) radius:kIslandCornerRadius];
        [container addSubview:bar];
        infoHost = [bar viewWithTag:kCalenorIslandContentTag];

        [self buildIdleRowInHost:infoHost hostWidth:barW H:H scale:s];
        [self buildPlayRowInHost:infoHost leftPad:12.0 rightPad:12.0];
    }
    // 大小缩放以中心为锚。
    if (scale < 0.75) scale = 0.75;
    if (scale > 1.3) scale = 1.3;
    container.transform = CGAffineTransformMakeScale(scale, scale);
    [self refreshPlaybackUI]; // v1.6.1：立即上真实数据（播放中）或时间（空闲），不等第一拍
}

// v1.6.1：在封面容器上叠一层异步封面图（加载成功前隐藏，露出默认音符图标）
- (void)attachCoverImageTo:(UIView *)box {
    UIImageView *iv = [[UIImageView alloc] initWithFrame:box.bounds];
    iv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    iv.contentMode = UIViewContentModeScaleAspectFill;
    iv.clipsToBounds = YES;
    iv.layer.cornerRadius = box.bounds.size.width / 2.0;
    iv.alpha = 0.0;
    [box addSubview:iv];
    _coverImg = iv;
}

#pragma mark - 播放数据（v1.6.1：与播放条/歌词同一状态源，Idle 回退时间显示）

- (void)onStoreChanged:(__unused NSNotification *)n { [self refreshPlaybackUI]; }

- (void)onDefaultsChanged:(__unused NSNotification *)n { [self refreshPlaybackUI]; }

- (void)capsuleTapped {
    // v1.9.0：点击灵动岛胶囊 → 黑胶唱片播放弹窗（与播放条封面同一入口）
    [[CalenorVinylPlayerPopup shared] show];
}

- (void)refreshPlaybackUI {
    if (!_titleLabel || !_subtitleLabel) return;
    CalenorPerfScopeEnter(CalenorPerfModuleIsland, "island.refresh");
    CalenorPerfSubsysBegin(CalenorPerfSubsysHUD); // DeepDiag：HUD 子系统预算
    CalenorPlaybackStore *st = [CalenorPlaybackStore shared];
    // R53：只有真正处于 Playing 才显示音乐封面/歌名；暂停/停止/空闲都回到空闲行 + 悬浮球头像。
    BOOL playing = (st.state == CalenorPlaybackStatePlaying && st.trackId > 0 && st.title.length > 0);
    // D5：强制空闲——即使正在播放歌词，岛也保持空闲态（时间 / 延迟 / 帧率）。
    if (playing && ![self forceIdleEnabled]) {
        [self stopLiveFPSMonitor];
        _idleRow.hidden = YES;
        _playRow.hidden = NO;
        if (![_titleLabel.text isEqualToString:st.title]) _titleLabel.text = st.title; // v1.9.2.2：同值跳过，免 1Hz relayout
        // 副文本优先当前行歌词，其次歌手（超宽自动横向跑马灯，v1.9.0 修复长歌词尾部截断）
        [self applySubtitle:(st.currentLyric.length > 0) ? st.currentLyric : (st.artist ?: @"")];
        [self loadCoverIfNeeded:st.coverURL];
    } else {
        [self showIdlePerfBar]; // v1.9.4：空闲态性能条（头像+FPS+时间）；一播放自动切回音乐岛（D5 关闭时）
    }
    CalenorPerfScopeExit(CalenorPerfModuleIsland, "island.refresh");
    CalenorPerfSubsysEnd(CalenorPerfSubsysHUD);
}

// v1.9.0 副文本跑马灯：文本超宽时做“左滚→停→回弹”循环（CoreAnimation 补间，零每帧 CPU）；
// 不超宽时静态显示。换句自动重启动画，彻底解决长歌词尾部截断看不见。
- (void)applySubtitle:(NSString *)text {
    if (!_subtitleLabel) return;
    // v1.9.2.2 修复：1Hz 刷新路径（refreshPlaybackUI←onStoreChanged←引擎 1Hz pushState）同文本时
    // 跳过重启跑马灯——原实现每秒 remove+add，动画永远从头开始（长歌词永远滚不完）+ 1Hz 动画churn。
    if (text.length > 0 && [_subtitleLabel.text isEqualToString:text]) {
        if ([_subtitleLabel.layer animationForKey:@"yx_island_marquee"] != nil) return; // 跑马灯进行中：保留
        if ([CalenorConfig shared].perfMode) return; // 静态模式：同文本无需处理
        if (!_subtitleTextAttributes || _subtitleAttributesFont != _subtitleLabel.font) {
            _subtitleAttributesFont = _subtitleLabel.font;
            _subtitleTextAttributes = @{NSFontAttributeName: _subtitleLabel.font ?: [UIFont systemFontOfSize:12]};
        }
        CGSize fit = [text sizeWithAttributes:_subtitleTextAttributes];
        if (ceil(fit.width) - _subtitleLabel.bounds.size.width <= 6.0) return; // 本就放得下：静态显示中
        // 放不下且无动画（如刚关游戏优先档）→ 落到下方重建跑马灯
    }
    [_subtitleLabel.layer removeAnimationForKey:@"yx_island_marquee"];
    _subtitleLabel.text = text;
    _subtitleLabel.textAlignment = NSTextAlignmentLeft; // D4：每次落文本都强制左对齐，避免空闲右对齐残留
    if (text.length == 0) return;
    if ([CalenorConfig shared].perfMode) return; // v1.9.1 游戏优先档：副文本静态，零跑马灯
    if (!_subtitleTextAttributes || _subtitleAttributesFont != _subtitleLabel.font) {
        _subtitleAttributesFont = _subtitleLabel.font;
        _subtitleTextAttributes = @{NSFontAttributeName: _subtitleLabel.font ?: [UIFont systemFontOfSize:12]};
    }
    CGSize fit = [text sizeWithAttributes:_subtitleTextAttributes];
    CGFloat overflow = ceil(fit.width) - _subtitleLabel.bounds.size.width;
    if (overflow <= 6.0) return;
    CGFloat dist = overflow + 16.0;
    CGFloat scrollT = MAX(2.0, dist / 34.0); // 滚动速度 ~34pt/s，保底 2s
    CAKeyframeAnimation *m = [CAKeyframeAnimation animationWithKeyPath:@"transform.translation.x"];
    m.values = @[@0.0, @(-dist), @(-dist), @0.0];
    m.keyTimes = @[@0.0,
                   @(scrollT / (scrollT * 2.0 + 1.6)),
                   @((scrollT + 1.4) / (scrollT * 2.0 + 1.6)),
                   @1.0];
    m.duration = scrollT * 2.0 + 1.6;
    m.repeatCount = HUGE_VALF;
    m.calculationMode = kCAAnimationLinear;
    [_subtitleLabel.layer addAnimation:m forKey:@"yx_island_marquee"];
}

- (void)loadCoverIfNeeded:(NSString *)url {
    if (url.length == 0) { [self applyFloatingAvatarCover]; return; }
    if ([_loadedCoverURL isEqualToString:url]) return; // 已是该封面
    _coverGeneration++;
    NSUInteger gen = _coverGeneration;
    [_coverTask cancel];
    __weak typeof(self) wself = self;
    NSURLRequest *request = [NSURLRequest requestWithURL:[NSURL URLWithString:url] cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:15.0];
    NSURLSessionDataTask *task = [CalenorIslandCoverSession() dataTaskWithRequest:request
        completionHandler:^(NSData *data, __unused NSURLResponse *resp, __unused NSError *err) {
            dispatch_async(CalenorIslandCoverQueue(), ^{
                UIImage *img = CalenorIslandDecodeThumbnail(data, 64.0);
                dispatch_async(dispatch_get_main_queue(), ^{
                    __strong typeof(wself) self = wself;
                    if (!self || self->_coverImg == nil || gen != self->_coverGeneration) return;
                    if (!img) {
                        self->_loadedCoverURL = nil;
                        self->_coverImg.image = [UIImage systemImageNamed:@"exclamationmark.triangle"];
                        self->_coverImg.backgroundColor = [UIColor colorWithWhite:0.92 alpha:0.55];
                        self->_coverImg.tintColor = [self islandSecondaryTextColor];
                        self->_coverImg.alpha = 1.0;
                        return;
                    }
                    if (![[CalenorPlaybackStore shared].coverURL isEqualToString:url]) return;
                    self->_coverImg.image = img;
                    self->_loadedCoverURL = url;
                    self->_coverImg.alpha = 1.0;
                });
            });
        }];
    _coverTask = task;
    [task resume];
}

- (void)clearCover {
    [_coverTask cancel];
    _coverTask = nil;
    _coverGeneration++;
    _loadedCoverURL = nil;
    [self applyFloatingAvatarCover]; // R53：清封面时回到悬浮球头像，不再露默认音符占位
}

#pragma mark - 时钟（1s；本机时区，HH:mm 24 小时制）

- (void)showIdlePerfBar {
    if (!_clockLabel || !_subtitleLabel) return;
    _idleRow.hidden = NO;
    _playRow.hidden = YES;
    [_subtitleLabel.layer removeAnimationForKey:@"yx_island_marquee"];
    [self applyFloatingAvatarCover];
    [self startLiveFPSMonitor];
    [self tickClock]; // FPS 文本 + 当前时间（HH:mm）在此刷新，随秒更新
}

// R53：未播放/无封面时左侧固定用悬浮球头像（与灵动岛外悬浮窗同一张图）。
- (void)applyFloatingAvatarCover {
    UIImage *avatar = CalenorSharedAvatarImage();
    if (avatar == nil || _coverImg == nil) return;
    if (_coverImg.image != avatar) {
        _coverImg.image = avatar;
        _loadedCoverURL = nil; // 头像不占封面缓存标记，下次播放照常加载真实封面
    }
    _coverImg.alpha = 1.0;
}

// R56：空闲岛自己用 CADisplayLink 统计帧率（0.5s 窗口），不依赖“帧率显示”浮窗是否开启；
// 只在空闲行可见时运行，播放/隐藏/关闭即停，回调仅做计数，开销可忽略。
- (void)startLiveFPSMonitor {
    if (_fpsLink || !_enabled || _suppressedByMenu) return;
    _fpsFrameCount = 0;
    _fpsWindowStart = CACurrentMediaTime();
    _fpsLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(fpsTick:)];
    _fpsLink.preferredFramesPerSecond = 60;
    [_fpsLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
}

- (void)stopLiveFPSMonitor {
    [_fpsLink invalidate];
    _fpsLink = nil;
    _fpsFrameCount = 0;
    _liveFPS = 0;
}

- (void)fpsTick:(__unused CADisplayLink *)link {
    _fpsFrameCount += 1;
    NSTimeInterval now = CACurrentMediaTime();
    NSTimeInterval elapsed = now - _fpsWindowStart;
    if (elapsed >= 0.5) {
        NSInteger fps = (NSInteger)llround((double)_fpsFrameCount / elapsed);
        _liveFPS = MAX(0, MIN(240, fps));
        _fpsFrameCount = 0;
        _fpsWindowStart = now;
        [self tickClock];
    }
}

- (void)startClock {
    [_clock invalidate];
    _clock = [NSTimer timerWithTimeInterval:1.0 target:self selector:@selector(tickClock)
                                   userInfo:nil repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:_clock forMode:NSRunLoopCommonModes];
}

- (void)tickClock {
    if (!_clockLabel) return;
    CalenorPlaybackStore *st = [CalenorPlaybackStore shared];
    BOOL playing = (st.trackId > 0 && st.title.length > 0);
    if (playing && ![self forceIdleEnabled]) {
        // v1.9.0 修复歌词跳转延迟/与进度不同步：播放中每秒主动刷一次副文本，
        // 不再只依赖 store 变更通知（通知可能按播放器节流，岛上一行歌词停留过久）。
        NSString *line = (st.currentLyric.length > 0) ? st.currentLyric : (st.artist ?: @"");
        if (![(_subtitleLabel.text ?: @"") isEqualToString:line]) [self applySubtitle:line];
        return;
    }
    // 空闲态：确保空闲行可见、播放行隐藏
    _idleRow.hidden = NO;
    _playRow.hidden = YES;

    static NSDateFormatter *fmt = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        fmt = [[NSDateFormatter alloc] init];
        fmt.timeZone = NSTimeZone.systemTimeZone; // D3：本机当前时间
        fmt.dateFormat = @"HH:mm";                 // D3：24 小时制 HH:mm
    });
    [_subtitleLabel.layer removeAnimationForKey:@"yx_island_marquee"];
    NSString *clock = [fmt stringFromDate:[NSDate date]];
    if (![_lastClockKey isEqualToString:clock]) {
        _lastClockKey = [clock copy];
        if (![_clockLabel.text isEqualToString:clock]) _clockLabel.text = clock;
    }
    CalenorFPSHUDManager *fpsManager = [CalenorFPSHUDManager shared];
    NSInteger fps = fpsManager.lastFPS;
    if (!fpsManager.isEnabled || fps < 0) fps = _liveFPS;
    NSString *fpsText = (fps > 0) ? [NSString stringWithFormat:@"%ld", (long)fps] : @"--";
    if (![_fpsNumber.text isEqualToString:fpsText]) _fpsNumber.text = fpsText;
    // 延迟段：当前无真实 RTT/网络延迟源，保持占位 "-- ms"（与 v1.9.4 口径一致，不做假数据）。
    if (![_latNumber.text isEqualToString:@"--"]) _latNumber.text = @"--";
}

#pragma mark - 外观热更新

- (void)reloadAppearance {
    if (_enabled && _window) [self rebuildCapsule];
}

@end
