// CalenorFPSHUD.m
// 性能口径说明（不夸大）：CADisplayLink 与屏幕刷新同频回调，回调体仅做计数与时间比较（O(1)、零分配），
// UILabel 按配置频率（默认 1Hz）且仅在整数/色档变化时更新；setEnabled:NO 立即 invalidate，回调彻底停止。
// 该 FPS 反映主 runloop/显示链回调帧率，是否等同 Metal GPU 真实渲染帧时间需实机对比（云端无法运行 iOS）。
#import "CalenorMod.h"
#import "CalenorOverlay.h"
#import "CalenorFPSHUD.h"
#import "CalenorPerfLog.h"
#import <QuartzCore/QuartzCore.h>

// UIWindowLevelStatusBar 是运行时 extern 常量，用宏在使用处展开为表达式（不能做 static 编译期初值）。
#define kCalenorFPSWindowLevel ((UIWindowLevel)(UIWindowLevelStatusBar + 80.0))

@interface CalenorFPSHUDManager ()
@property (nonatomic, strong, nullable) CalenorOverlayWindow *window;
@property (nonatomic, strong, nullable) CalenorDraggableHUDView *container;
@property (nonatomic, strong, nullable) UILabel *label;
@property (nonatomic, strong, nullable) CADisplayLink *link;
@property (nonatomic, strong, nullable) NSTimer *watchdog; // v2：displayLink 偶发停走时的兜底刷新（0.5s CommonModes）
@property (nonatomic, assign) BOOL enabled;
@property (nonatomic, assign) NSUInteger frameCount;
@property (nonatomic, assign) CFTimeInterval lastSampleTime;
@property (nonatomic, assign) CGFloat sampleInterval;
@property (nonatomic, assign) NSInteger lastShownInt;
@property (nonatomic, assign, readwrite) NSInteger lastFPS; // v1.9.4：readonly→readwrite 重声明
@property (nonatomic, assign) NSInteger lastLevel;
@end

static UIColor *CalenorFPSLevelColor(NSInteger level) {
    static UIColor *colors[3];
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        colors[2] = [UIColor colorWithRed:0.45 green:0.95 blue:0.55 alpha:1.0];
        colors[1] = [UIColor colorWithRed:1.0 green:0.85 blue:0.30 alpha:1.0];
        colors[0] = [UIColor colorWithRed:1.0 green:0.45 blue:0.40 alpha:1.0];
    });
    if (level < 0) level = 0;
    if (level > 2) level = 2;
    return colors[level];
}

static NSDictionary<NSString *, id> *CalenorFPSNullLayerActions(void) {
    static NSDictionary<NSString *, id> *actions;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        actions = @{
            @"position": [NSNull null],
            @"bounds": [NSNull null],
            @"opacity": [NSNull null],
            @"transform": [NSNull null],
        };
    });
    return actions;
}

@implementation CalenorFPSHUDManager

+ (instancetype)shared {
    static CalenorFPSHUDManager *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ inst = [[CalenorFPSHUDManager alloc] init]; });
    return inst;
}
- (instancetype)init { // v1.9.4：lastFPS 哨兵 -1（未测过），灵动岛空闲条据此显示 "--"
    self = [super init];
    if (self) { _lastFPS = -1; }
    return self;
}

- (CGFloat)currentSampleInterval {
    // v1.9.0（#14 性能模式反馈）：移除 FPS 刷新频率调节能力，固定 1Hz 文案刷新——
    // 帧计数口径不变（displayLink 全频计数），只保证 FPS 稳定正常显示，不再受刷新率设置影响。
    return 1.0;
}

- (void)ensureWindow {
    if (_window) return;
    CGRect initFrame = CGRectMake(0, 0, 96, 30);
    _window = [CalenorOverlayWindow overlayWithFrame:initFrame level:kCalenorFPSWindowLevel];
    // v1.9.15：默认完全穿透（用户实测：HUD 挡视野滑动、压住背包物品）——位置调整走设置页
    // 「进入 HUD 编辑模式」会话（startEditing 临时收触摸），平时触摸零拦截。
    _window.touchThrough = YES;

    _container = [[CalenorDraggableHUDView alloc] initWithFrame:_window.rootViewController.view.bounds
                                                   minScale:0.8 maxScale:2.2];
    _container.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _container.onMoveEnded = ^(CGPoint windowCenter) {
        CalenorConfig *c = [CalenorConfig shared];
        c.fpsX = windowCenter.x;   // 松手才写盘（内部防抖）
        c.fpsY = windowCenter.y;
        CalenorLog(@"FPS 位置已保存: %.1f,%.1f", windowCenter.x, windowCenter.y);
    };
    _container.onScaleEnded = ^(CGFloat scale) {
        [CalenorConfig shared].fpsScale = scale;
    };
    [_window.rootViewController.view addSubview:_container];

    _label = [[UILabel alloc] initWithFrame:CGRectInset(_container.bounds, 9, 4)];
    _label.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _label.backgroundColor = [UIColor clearColor]; // FPS 背景完全透明
    _label.opaque = NO;
    _label.numberOfLines = 1;
    _label.textAlignment = NSTextAlignmentCenter;
    _label.font = [UIFont monospacedSystemFontOfSize:17 weight:UIFontWeightSemibold]; // 等宽数字防抖动；v2 用户反馈"有点小"：15→17
    // v1.9.0（#7 帧率数字渲染失败只显小数点）：允许超宽自动缩字号，数字必定完整显示
    _label.adjustsFontSizeToFitWidth = YES;
    _label.minimumScaleFactor = 0.55;
    _label.textColor = [UIColor whiteColor];
    _label.shadowColor = [UIColor colorWithWhite:0 alpha:0.65]; // 文本阴影（非 layer.shadow，不触发离屏）
    _label.shadowOffset = CGSizeMake(0, 1);
    _label.text = @"FPS: --";
    [_container addSubview:_label];
    _container.layer.actions = CalenorFPSNullLayerActions();
    _label.layer.actions = CalenorFPSNullLayerActions();

    [self resizeToFit];
}

- (void)resizeToFit {
    if (!_label || !_window) return;
    CGSize fit = [_label sizeThatFits:CGSizeMake(240, 44)];
    // v1.9.0（#11 双指缩放难触发）：窗体加透明留白（横向 +36 / 纵向 +28，内容居中），
    // 提供更大双指触控面积；window 背景透明，矩形外触摸仍透传给游戏。
    CGFloat w = MAX(ceil(fit.width) + 14.0, 88.0) + 36.0;
    CGFloat h = MAX(ceil(fit.height) + 8.0, 36.0) + 28.0;
    _window.bounds = CGRectMake(0, 0, w, h); // 改 bounds 以 center 为锚，不会横向跳位
    _container.frame = _window.rootViewController.view.bounds;
    _label.frame = CGRectInset(_container.bounds, 18, 14);
}

- (void)applyScale {
    CGFloat s = [CalenorConfig shared].fpsScale;
    _container.currentScale = s;
    _container.transform = CGAffineTransformMakeScale(s, s);
}

- (void)applyPositionOnEnable {
    CalenorConfig *cfg = [CalenorConfig shared];
    if (cfg.fpsX >= 0 && cfg.fpsY >= 0) {
        _window.center = CGPointMake(cfg.fpsX, cfg.fpsY);
        return;
    }
    CGRect b = CalenorScreenBounds(_window);
    CGFloat topInset = 18.0;
    if (@available(iOS 13.0, *)) {
        CGFloat sb = _window.windowScene.statusBarManager.statusBarFrame.size.height;
        if (sb > 1) topInset = sb + 6.0;
    }
    _window.center = CGPointMake(b.size.width / 2.0, topInset + _window.bounds.size.height / 2.0);
}

- (void)setEnabled:(BOOL)enabled {
    if (_enabled == enabled) {
        if (enabled) [self refreshFromConfig];
        return;
    }
    _enabled = enabled;
    CalenorConfig *cfg = [CalenorConfig shared];
    cfg.fpsEnabled = enabled; // 单一数据源，持久化

    if (enabled) {
        [self ensureWindow];
        [self applyScale];
        [self resizeToFit];
        [self applyPositionOnEnable];
        _sampleInterval = [self currentSampleInterval];
        _frameCount = 0;
        _lastSampleTime = 0;
        _lastShownInt = -1;
        _lastLevel = -1;
        [_window show];
        if (!_link) {
            // 不设置 preferredFramesPerSecond：否则会把回调帧率限低，导致 FPS 统计失真。
            _link = [CADisplayLink displayLinkWithTarget:self selector:@selector(onFrame:)];
            // v1.2.0 准确性修复：改用 NSRunLoopCommonModes。旧 NSDefaultRunLoopMode 在触摸追踪/滚动
            // （UITrackingRunLoopMode）期间会暂停 displayLink 回调，使采样窗内 frameCount 偏少、读数瞬时偏低；
            // CommonModes 让帧回调在触摸/滚动时也准时。统计口径仍是 frameCount/elapsed，不修改公式、不造数。
            [_link addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
        }
        _link.paused = NO;
        if (!_watchdog) {
            // v2 修复"FPS 有时候刷新不出来"：displayLink 在场景重建/系统态切换下偶发停走且无回调可感知，
            // 用 0.5s 看门狗兜底——距上次采样超过采样间隔即按累计帧数强制出数；displayLink 正常时本分支不会抢先。
            _watchdog = [NSTimer timerWithTimeInterval:0.5 target:self
                                              selector:@selector(onWatchdog) userInfo:nil repeats:YES];
            [[NSRunLoop mainRunLoop] addTimer:_watchdog forMode:NSRunLoopCommonModes];
        }
        CalenorLog(@"FPS HUD 开启，采样间隔 %.2fs，缩放 %.2f", _sampleInterval, cfg.fpsScale);
    } else {
        [_link invalidate];
        _link = nil;                 // 关闭即彻底停止 vsync 回调（零空转）
        [_watchdog invalidate];
        _watchdog = nil;
        [_window hide];
        CalenorLog(@"FPS HUD 关闭");
    }
}

- (BOOL)isEnabled { return _enabled; }

- (UIWindow *)editSessionWindow { return _window; } // r6：路由窗目标判定用

// v1.9.0 HUD 编辑会话（设置页入口）：窗临时接收触摸（即时拖动/双指缩放），endEditing 后回到穿透。
// 「完成」按钮由控制台统一 present（一次结束 FPS/CPS 双会话），见 CalenorConsoleUI hudAdjustTapped。
- (void)startEditing {
    if (!_enabled || !_window) return;
    _window.touchThrough = NO;
    _container.adjustEnabled = YES; // [修复-HUD] 编辑态由统一入口完整开启
    _container.immediateDrag = YES;
    _container.layer.borderWidth = 1.0;
    _container.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.45].CGColor;
}
- (void)endEditing {
    if (!_window) return;
    [_container finishEditingSession]; // [修复-HUD] 取消活动手势并清框，禁止残留
    _window.touchThrough = YES;
}

- (void)refreshFromConfig {
    if (!_enabled) return;
    _sampleInterval = [self currentSampleInterval];
    [self applyScale];
}

- (void)hideAll {
    [self endEditing]; // [修复-HUD] 所有强制退出路径都清活动手势/边框
    // 完全禁用：不写 fps_enabled，保留用户偏好，便于解除禁用后恢复。
    if (_link) { [_link invalidate]; _link = nil; }
    [_watchdog invalidate];
    _watchdog = nil;
    [_window hide];
    _enabled = NO;
}

#pragma mark - 帧回调（热路径：保持极简、零分配）

- (void)onFrame:(CADisplayLink *)link {
    CalenorPerfScopeEnter(CalenorPerfModuleHUD, "fpsHUD.frame");
    CalenorPerfRecordDisplayLink("fps");
    _frameCount += 1;
    CFTimeInterval now = link.timestamp;
    if (_lastSampleTime <= 0) { _lastSampleTime = now; CalenorPerfScopeExit(CalenorPerfModuleHUD, "fpsHUD.frame"); return; }
    CFTimeInterval elapsed = now - _lastSampleTime;
    if (elapsed >= _sampleInterval && elapsed > 0) {
        CGFloat fps = (CGFloat)_frameCount / (CGFloat)elapsed;
        _frameCount = 0;
        _lastSampleTime = now;
        [self renderFPS:fps];
    }
    CalenorPerfScopeExit(CalenorPerfModuleHUD, "fpsHUD.frame");
}

// v2 看门狗：CADisplayLink.timestamp 与 CACurrentMediaTime 同一时基，可直接比较。
// displayLink 正常时 onFrame 到点就出数并重置 _lastSampleTime，本方法恒不满足条件（零成本空转判断）；
// displayLink 停走时兜底按累计帧数出数，数字不再卡死。
- (void)onWatchdog {
    if (_lastSampleTime <= 0) return;
    CFTimeInterval now = CACurrentMediaTime();
    CFTimeInterval elapsed = now - _lastSampleTime;
    if (elapsed >= (CFTimeInterval)_sampleInterval && elapsed > 0) {
        CGFloat fps = (CGFloat)_frameCount / (CGFloat)elapsed;
        _frameCount = 0;
        _lastSampleTime = now;
        [self renderFPS:fps];
    }
}

- (void)renderFPS:(CGFloat)fps {
    NSInteger value = (NSInteger)llround(fps);
    self.lastFPS = value; // v1.9.4：最近实测值公开（灵动岛空闲条 1Hz 读取，无额外开销）
    NSInteger level = (fps >= 50.0) ? 2 : ((fps >= 30.0) ? 1 : 0); // 1Hz 刷新时才算色档，非每帧
    BOOL textChanged = (value != _lastShownInt);
    BOOL colorChanged = (level != _lastLevel);
    if (!textChanged && !colorChanged) return; // 数值/色档不变：不重建字符串、不重绘

    if (textChanged) {
        CGPoint keepCenter = _window.center;
        _label.text = [NSString stringWithFormat:@"FPS: %ld", (long)value]; // 仅变化时创建
        _lastShownInt = value;
        [self resizeToFit];
        _window.center = keepCenter; // 位数变化时保持中心点
    }
    if (colorChanged) {
        _label.textColor = CalenorFPSLevelColor(level);
        _lastLevel = level;
    }
}

@end
