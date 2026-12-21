#import "CLNLaunchController.h"
#import "CalenorPerfLog.h"
#import "CalenorIslandHUD.h"
#import "CalenorConfig.h"
#import "CLNConfig.h"
#import "CLNGlassView.h"
#import "CLNGlassTextView.h"
#import "CLNVideoView.h"
#import "CLNResources.h"
#import "CLNGlassBridge.h"
#import "CLNLog.h"
#import "CalenorClientVAN.h"
#import <AVFoundation/AVFoundation.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

typedef NS_ENUM(NSInteger, CLNPhase) {
    CLNPhaseLoading,
    CLNPhaseVideo,
    CLNPhaseRevealing,
    CLNPhaseFinished
};

typedef struct {
    CGRect bar;
    CGFloat barRadius;
    CGRect capsule;
    CGFloat capsuleRadius;
    CGRect mediaSettings;         // R57：启动游戏右侧设置按钮（约 0.9cm 间距，同胶囊高度）
    CGFloat mediaSettingsRadius;
    CGRect wordmarkBig;
    CGRect wordmarkSmall;
    CGFloat wordmarkScale;
    CGPoint welcomeCenter;
    CGFloat wordmarkBigFontSize;
    CGFloat wordmarkSmallFontSize;
} CLNFrames;

// R49：启动页展示期间隐藏插件悬浮球（右上角头像），保持启动画面干净；退场/失败时恢复。
// 用运行时查找避免 CLN 源文件直接依赖 Calenor.m 里的私有类声明。
static id CLNFloatingBallInstance(void) {
    Class cls = NSClassFromString(@"FloatingBallWindow");
    if (!cls || ![cls respondsToSelector:NSSelectorFromString(@"shared")]) return nil;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
    id ball = [cls performSelector:NSSelectorFromString(@"shared")];
#pragma clang diagnostic pop
    return ball;
}

static BOOL CLNFloatingBallIsVisible(void) {
    id ball = CLNFloatingBallInstance();
    if (!ball || ![ball respondsToSelector:NSSelectorFromString(@"isHidden")]) return NO;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
    BOOL hidden = [(UIWindow *)ball isHidden];
#pragma clang diagnostic pop
    return !hidden;
}

static void CLNSetFloatingBallHidden(BOOL hidden) {
    id ball = CLNFloatingBallInstance();
    if (!ball) return;
    SEL sel = NSSelectorFromString(hidden ? @"hide" : @"show");
    if (![ball respondsToSelector:sel]) return;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
    [ball performSelector:sel];
#pragma clang diagnostic pop
}

@interface CLNLaunchController () <UIDocumentPickerDelegate, UIScrollViewDelegate>
@property (nonatomic, readwrite) BOOL isFinished;
- (void)buildButtonSkin;
- (void)layoutButtonSkin;
- (void)mediaSettingsTapped;
- (void)startCustomAudioIfNeeded;
- (void)stopCustomAudio;
- (void)showMediaPanel;
- (void)closeMediaPanel;
- (void)refreshMediaStatus;
- (void)pickVideo:(UIButton *)sender;
- (void)pickAudio:(UIButton *)sender;
- (void)resetMedia:(UIButton *)sender;
- (void)presentMediaPickerAudio:(BOOL)audio;
- (void)hidePickerWindow;
- (void)restoreGameKeyWindowExcluding:(UIWindow *)excluded;
- (void)mediaPageChanged:(UIPageControl *)pc;
- (void)carouselDidSettle;
- (void)selectBuiltinChoice:(NSInteger)choice announce:(BOOL)announce;
- (void)loadThumbForChoice:(NSInteger)choice imageView:(UIImageView *)iv;
- (void)applyCarouselSelection;
- (void)updateCarouselSelectionVisual;
- (void)destroyMediaPanelImmediately;
- (void)animateMediaPanelIn;
- (void)mediaDoneTapped;
- (void)showMediaAppliedToast;
@end

static NSString *const kCLNMediaVideoPathKey = @"calenor_launch_custom_video";
static NSString *const kCLNMediaAudioPathKey = @"calenor_launch_custom_audio";
static NSString *const kCLNMediaVideoNameKey = @"calenor_launch_custom_video_name";
static NSString *const kCLNMediaAudioNameKey = @"calenor_launch_custom_audio_name";
static NSString *const kCLNMediaVideoChoiceKey = @"calenor_launch_video_choice"; // 1..3=内置高清视频; 0=旧默认

@implementation CLNLaunchController {
    CLNConfig *_cfg;
    CLNFrames _frames;
    CLNPhase _phase;
    CGSize _laidOutSize;
    BOOL _didStart;
    BOOL _minElapsed;
    BOOL _forced;
    BOOL _hasRealProgress;
    double _realProgress;
    BOOL _backdropsReady;
    BOOL _haloStarted;
    NSString *_wordmarkFontName;
    NSString *_labelFontName;
    UIImage *_snapshot;

    CLNVideoView *_videoView;
    UIImageView *_backdropView;
    UIImageView *_midBlurView;            // R32：对焦中段模糊层，三段细粒度交叉淡化
    UIImageView *_focusView;
    UIView *_bloomView;
    CAGradientLayer *_haloLayer;
    CLNGlassView *_capsule;
    UIView *_fillView;
    UIView *_headView;
    UILabel *_titleLabel;
    UILabel *_welcomeLabel;
    UILabel *_noteLabel;
    CLNGlassTextView *_wordmarkBig;
    CLNGlassTextView *_wordmarkSmall;        // R40：左上角标恢复液态玻璃字（随系统/磨砂双路）
    UIView *_sweepView;                   // R32：铺开后全屏淡白扫光
    UIImpactFeedbackGenerator *_lightHaptic;
    UIImpactFeedbackGenerator *_softHaptic;

    BOOL _fallbackArmed;                 // 视频页超时兜底：任意点击放行
    BOOL _breathingStarted;               // 加载段呼吸动画是否已挂
    NSInteger _teardownToken;             // 退场后作废所有挂起的 dispatch_after 闭包

    // —— R32C：阶段机时间驱动 / 诊断浮层 / 后台模糊缓存 ——
    BOOL _phaseClockStarted;              // 阶段时钟是否已幂等启动（只跑一次）
    UIControl *_fallbackControl;           // 全屏透明兜底控件（胶囊之下，第二通道）
    UILabel *_diagLabel;                  // 左上角单屏诊断浮层
    NSString *_exitReason;                // none/按钮/兜底/超时
    NSString *_lastHitClass;              // 最近命中视图类名，无则 -
    CADisplayLink *_dropLink;             // 飞出+morph 段掉帧探针
    NSTimeInterval _lastFrameTime;
    NSInteger _dropFrames;
    BOOL _dropCounting;

    UIImage *_cachedBackdrop;
    UIImage *_cachedMid;
    UIImage *_cachedFocus;
    CGSize _cachedBlurSize;

    UIView *_glowBloom;                   // 阶段 1 中央柔光绽放
    UIView *_rippleView;                  // 阶段 3 触点涟漪
    UIView *_flashView;                   // 阶段 3 全屏 flash
    UIView *_assemblyLine;                // 阶段 1 字标组装：1px 细线（R56 已废弃，不再创建/显示）
    UIView *_barHaloView;                 // R56：加载条外层柔光泛光
    UIVisualEffectView *_revealFrostView; // R64：点击启动游戏后铺开全屏的可见毛玻璃层
    UIView *_revealFrostTint;
    BOOL _revealFrostUsesSystemGlass;     // R88：铺开毛玻璃优先 iOS 26 Clear 液态玻璃，低版本才退回薄模糊
    CGPoint _revealOriginCenter;          // 点击瞬间胶囊/按钮的屏幕中心（铺开必须从这里开始）
    CALayer *_expandRing1;               // R71：铺开时的液态玻璃波前环（两道错开）
    CALayer *_expandRing2;
    BOOL _mediaPanelClosing;             // R74：弹窗收合动画中防重入
    UILabel *_mediaToastLabel;           // R79：完成选择后 2.8s 提示
    UIView *_buttonSkin;                  // R57：启动胶囊悬浮液态表面（取样粉蓝染色+顶部羽化高光+底部内阴影+迎光描边）
    CAGradientLayer *_skinTintLayer;
    CAGradientLayer *_skinTopHiLayer;
    CAGradientLayer *_skinBottomShadeLayer;
    CAGradientLayer *_skinRimGradient;
    CAShapeLayer *_skinRimShape;
    CLNGlassView *_mediaSettingsButton;   // R57：启动游戏右侧「启动画面/声音」设置按钮（液态玻璃）
    CLNGlassView *_clientVANButton;
    UIImageView *_clientVANIcon;
    UIImageView *_mediaGearIcon;
    UIView *_mediaPanel;                  // R57：设置浮层
    UILabel *_mediaStatusLabel;
    AVAudioPlayer *_customAudioPlayer;
    NSString *_customVideoPath;
    NSString *_customAudioPath;
    UIWindow *_pickerWindow; // R61：文档选择器专用 key window（启动窗本身 canBecomeKey=NO）
    UIScrollView *_mediaScrollView;
    UIPageControl *_mediaPageControl;
    UIView *_mediaCard;
    NSMutableDictionary<NSNumber *, UIImage *> *_mediaThumbCache;
    CGFloat _mediaPageW;
    BOOL _pickingAudio;
    CALayer *_assemblyMask;               // 阶段 1 字标组装：上推露出 mask
    UIView *_dustHost;                    // R40：加载段漂浮微光粒子容器
    NSMutableArray<CALayer *> *_dustLayers;
    BOOL _loadingAtmosphereStarted;
    CAGradientLayer *_exitBloomLayer;     // R41：启动瞬间从按钮扩散的柔光
    BOOL _floatingBallHiddenByLaunch;     // R49：启动页隐藏悬浮球标记，退场时只恢复自己隐藏过的
    BOOL _floatingBallWasVisible;         // R49：隐藏前它是否可见（尊重用户 fb_hidden=YES，不误恢复）
}

#pragma mark - 生命周期

- (instancetype)init {
    if ((self = [super init])) {
        _cfg = [CLNConfig shared];
        _phase = CLNPhaseLoading;
        _lightHaptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        _softHaptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleSoft];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    CLNLog(@"controller viewDidLoad 开始");
    self.view.backgroundColor = UIColor.blackColor;
    CLNSystemGlassEnabled = _cfg.useSystemGlass;
    CLNLog(@"系统液态玻璃开关：%@", _cfg.useSystemGlass ? @"开" : @"关（自绘）");
    BOOL ok = CLNSafeRun(@"viewDidLoad", ^{
        self->_wordmarkFontName = CLNRegisterFont(self->_cfg.wordmarkFontFile);
        self->_labelFontName = CLNRegisterFont(self->_cfg.labelFontFile);
        CLNLog(@"字体 %@ / %@", self->_wordmarkFontName, self->_labelFontName);
        [self buildHierarchy];
        [self prepareVideo];
    });
    if (!ok) {
        CLNLog(@"viewDidLoad 失败");
        [self failWithMessage:CLNLastError() ?: @"启动页搭建失败"];
    }
    CLNLog(@"controller viewDidLoad 结束");
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    if (!_floatingBallHiddenByLaunch) {
        if (CLNFloatingBallIsVisible()) { _floatingBallWasVisible = YES; }
        CLNSetFloatingBallHidden(YES);
        _floatingBallHiddenByLaunch = YES;
    }
    // R56：启动页期间隐藏灵动岛 + 标记启动中（阻止悬浮球启动补显），避免加载页上同时挂着悬浮头像/岛，画面更干净。
    [[NSUserDefaults standardUserDefaults] setBool:YES forKey:@"calenor_launch_active"];
    [[CalenorIslandHUD shared] setSuppressedByMenu:YES];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if (_laidOutSize.width <= 0) { [self.view layoutIfNeeded]; }
    // 阶段时钟从首次布局/动画真正开始时计时，避免首次布局卡顿吃掉 1.8s 动画时长造成“每次不一样”。
    [self beginPhaseClock];
    if (_didStart) { return; }
    _didStart = YES;

    // 进度条：关键帧 0→accelerateEnd 线性、accelerateEnd→1 加速；一次动画走完，不做逐帧计算
    if (_cfg.progressHeadEnabled) {
        [UIView animateWithDuration:0.25 delay:_cfg.clnBarAppearDelay options:UIViewAnimationOptionCurveEaseOut animations:^{
            self->_headView.alpha = 1;
        } completion:nil];
    }
    [self animateProgressBar];
    [self startStage1Bloom];
    [self startStage1Assembly];

    [self startLoadingBreath];
    [self startLoadingAtmosphere];

    // R49：悬浮球在启动页后的 0.5s 才会被启动器 show，单次 viewWillAppear 隐藏会被它重新盖上来；
    // 启动页存续期间补几次幂等隐藏（退场后 token 作废，不会误隐藏回到游戏后的球）。
    NSInteger hideToken = _teardownToken;
    __weak typeof(self) hideWeak = self;
    for (NSNumber *d in @[@0.6, @1.4, @2.6]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(d.doubleValue * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            __strong typeof(hideWeak) self2 = hideWeak;
            if (!self2 || hideToken != self2->_teardownToken || self2->_phase == CLNPhaseFinished) { return; }
            if (CLNFloatingBallIsVisible()) { self2->_floatingBallWasVisible = YES; }
            if (!self2->_floatingBallHiddenByLaunch) { self2->_floatingBallHiddenByLaunch = YES; }
            CLNSetFloatingBallHidden(YES);
        });
    }
}

/// 阶段 1 字标组装：0.60s 先铺一条 1px 细线（宽 0→字标宽，easeOutQuint 420ms），
/// 再从细线向上长出字标（mask 上推，easeOutCubic 520ms）。两段 beginTime 错开，不用 completion 串联。
- (void)startStage1Assembly {
    CGRect big = _frames.wordmarkBig;
    if (big.size.width <= 0 || big.size.height <= 0) { return; }
    NSTimeInterval t0 = _cfg.clnBarAppearDelay;
    NSTimeInterval growDur = MAX(_cfg.clnWordmarkGrowDuration, 0.05);
    NSTimeInterval now = CACurrentMediaTime();

    // R56：删除字标中间那条“1px 细线”——它停留在字标中间像一根无意义的白杠；字标直接软边上推出现。
    // 字标从下向上长出：软边蒙版自下而上推开（上缘 32% 羽化），比硬切更丝滑、更有仪式感
    _wordmarkBig.hidden = NO;
    CAGradientLayer *mask = [CAGradientLayer layer];
    mask.frame = big;
    mask.startPoint = CGPointMake(0.5, 0.0);
    mask.endPoint = CGPointMake(0.5, 1.0);
    mask.colors = @[
        (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:1.0].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:1.0].CGColor
    ];
    mask.locations = @[@0, @0.34, @1];
    _assemblyMask = mask;
    _wordmarkBig.layer.mask = mask;
    mask.frame = CGRectOffset(big, 0, big.size.height);   // 初始模型：移到视图下方
    CABasicAnimation *maskUp = [CABasicAnimation animationWithKeyPath:@"position.y"];
    maskUp.fromValue = @(big.size.height * 1.5);
    maskUp.toValue = @(big.size.height * 0.5);
    maskUp.duration = growDur;
    maskUp.beginTime = now + t0;
    maskUp.fillMode = kCAFillModeBackwards;
    // easeOutQuint (0.22, 1, 0.36, 1)：长尾缓停，像舞台幕布缓缓升起
    maskUp.timingFunction = [CAMediaTimingFunction functionWithControlPoints:0.22 :1.0 :0.36 :1.0];

    // 最终值显式落定，去掉 mask，不依赖动画保持态；动画必须放在带 completion 的同一事务内。
    NSInteger token = _teardownToken;
    __weak typeof(self) weakSelf = self;
    [CATransaction begin];
    [CATransaction setCompletionBlock:^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || token != self->_teardownToken) { return; }
        mask.frame = big;
        self->_wordmarkBig.layer.mask = nil;
        self->_assemblyMask = nil;
    }];
    [mask addAnimation:maskUp forKey:@"clnGrowUp"];
    [CATransaction commit];
}

/// 阶段 1：中央柔光绽放，半径 0→满幅、透明度 0→峰值，easeOutCubic。
- (void)startStage1Bloom {
    if (!_glowBloom) { return; }
    _glowBloom.alpha = 0;
    _glowBloom.transform = CGAffineTransformMakeScale(0.2, 0.2);
    [UIView animateWithDuration:_cfg.clnGlowBloomDuration delay:0
         options:UIViewAnimationOptionCurveEaseOut animations:^{
        self->_glowBloom.alpha = 1;
        self->_glowBloom.transform = CGAffineTransformIdentity;
    } completion:nil];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    if (_buttonSkin && !_buttonSkin.hidden) [self layoutButtonSkin];
    // 阶段时钟只在 viewDidAppear 首次布局完成后启动；这里不再提前计时。
    CGSize size = self.view.bounds.size;
    if (size.width <= 0 || size.height <= 0) { return; }
    if (CGSizeEqualToSize(size, _laidOutSize)) { return; }
    _laidOutSize = size;
    CLNSafeRun(@"layout", ^{
        [self computeFramesForSize:size];
        [self refreshBackdropsAsync];
        [self applyFrames];
        [self layoutClientVANButton];
    });
}

/// 阶段机时钟：幂等，只在 viewWillAppear / viewDidAppear / 挂窗后三处尝试启动一次。
/// 三档硬超时：min 最短停留 → max 阶段 1 总时长 → max+extra 无条件推进视频页。
- (void)beginPhaseClock {
    if (_phaseClockStarted) { return; }
    if (self.view.window == nil && self.view.superview == nil) { return; }
    _phaseClockStarted = YES;

    // R64：之前 min 取 loadMinDuration=1.0s，且没有真实进度上报 → 加载页 1 秒就进视频页，
    // 横条 4 秒动画被腰斩，看起来“一下就跳进来/时长没变长”。现在最短停留=阶段 1 总时长，
    // 让整条从左到右的填充完整播完（clnStage1Duration 4.6s → 横条动画约 3.98s，比旧 3.6s 配置长 1s）。
    NSTimeInterval min = MAX(_cfg.loadMinDuration, _cfg.clnStage1Duration);
    NSTimeInterval max = MAX(_cfg.clnStage1Duration, min);
    NSTimeInterval hard = max + MAX(_cfg.clnPhaseHardTimeoutExtra, 0.0);
    NSInteger token = _teardownToken;
    __weak typeof(self) weakSelf = self;

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(min * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || token != self->_teardownToken) { return; }
        self->_minElapsed = YES;
        [self tryFinishLoading];
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(max * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || token != self->_teardownToken) { return; }
        self->_forced = YES;
        [self tryFinishLoading];
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(hard * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || token != self->_teardownToken) { return; }
        [self forceEnterVideoPhase];
    });
}

- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskAll; }
- (BOOL)shouldAutorotate { return YES; }
- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }

#pragma mark - 搭建

- (void)buildHierarchy {
    _videoView = [[CLNVideoView alloc] initWithFrame:self.view.bounds];
    _videoView.anchorY = _cfg.videoAnchorY;
    _videoView.muted = _cfg.videoIsMuted;
    _videoView.volume = 0.40; // R73：背景视频音量固定 40
    [self.view addSubview:_videoView];

    _backdropView = [[UIImageView alloc] initWithFrame:self.view.bounds];
    _backdropView.contentMode = UIViewContentModeScaleAspectFill;
    _backdropView.userInteractionEnabled = NO;
    _backdropView.backgroundColor = UIColor.blackColor;
    [self.view addSubview:_backdropView];

    _midBlurView = [[UIImageView alloc] initWithFrame:self.view.bounds];
    _midBlurView.contentMode = UIViewContentModeScaleAspectFill;
    _midBlurView.userInteractionEnabled = NO;
    _midBlurView.alpha = 0;
    [self.view addSubview:_midBlurView];

    _focusView = [[UIImageView alloc] initWithFrame:self.view.bounds];
    _focusView.contentMode = UIViewContentModeScaleAspectFill;
    _focusView.userInteractionEnabled = NO;
    _focusView.alpha = 0;
    [self.view addSubview:_focusView];

    _bloomView = [[UIView alloc] initWithFrame:self.view.bounds];
    _bloomView.backgroundColor = _cfg.clnWarmWhite;
    _bloomView.alpha = 0;
    _bloomView.userInteractionEnabled = NO;
    [self.view addSubview:_bloomView];

    // 阶段 1：中央柔光绽放（径向渐变，先放大再淡入，easeOutCubic）
    _glowBloom = [[UIView alloc] initWithFrame:self.view.bounds];
    _glowBloom.userInteractionEnabled = NO;
    _glowBloom.backgroundColor = UIColor.clearColor;
    CAGradientLayer *glow = [CAGradientLayer layer];
    glow.type = kCAGradientLayerRadial;
    glow.startPoint = CGPointMake(0.5, 0.5);
    glow.endPoint = CGPointMake(1, 1);
    glow.colors = @[
        (id)[_cfg.clnWarmWhite colorWithAlphaComponent:_cfg.clnGlowBloomPeak].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor
    ];
    glow.frame = _glowBloom.bounds;
    [_glowBloom.layer addSublayer:glow];
    [self.view addSubview:_glowBloom];

    _haloLayer = [CAGradientLayer layer];
    _haloLayer.hidden = YES;
    _haloLayer.type = kCAGradientLayerRadial;
    _haloLayer.startPoint = CGPointMake(0.5, 0.5);
    _haloLayer.endPoint = CGPointMake(1, 1);
    _haloLayer.colors = @[
        (id)[UIColor colorWithWhite:1.0 alpha:0.14].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor
    ];
    [self.view.layer addSublayer:_haloLayer];

    // R56：加载条外层柔光（暖粉白泛光，跟随胶囊尺寸；只做静态阴影+轻微呼吸，无逐帧模糊/无新增大图层）。
    _barHaloView = [[UIView alloc] initWithFrame:CGRectZero];
    _barHaloView.backgroundColor = [_cfg.clnWarmWhite colorWithAlphaComponent:0.26];
    _barHaloView.userInteractionEnabled = NO;
    _barHaloView.hidden = YES;
    _barHaloView.layer.cornerCurve = kCACornerCurveContinuous;
    _barHaloView.layer.shadowColor = [UIColor colorWithRed:1.0 green:0.88 blue:0.96 alpha:1.0].CGColor;
    _barHaloView.layer.shadowOpacity = 0.85;
    _barHaloView.layer.shadowRadius = 20.0;
    _barHaloView.layer.shadowOffset = CGSizeZero;
    [self.view addSubview:_barHaloView];

    _capsule = [[CLNGlassView alloc] initWithFrame:CGRectZero];
    _capsule.userInteractionEnabled = NO;

    _fillView = [[UIView alloc] initWithFrame:CGRectZero];
    _fillView.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.86];
    _fillView.layer.cornerCurve = kCACornerCurveContinuous;
    _fillView.userInteractionEnabled = NO;
    [_capsule.contentView addSubview:_fillView];
    [self buildButtonSkin]; // R57：在标题之上/玻璃之上叠悬浮液态表面

    _titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _titleLabel.textAlignment = NSTextAlignmentCenter;
    _titleLabel.userInteractionEnabled = NO;
    _titleLabel.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _titleLabel.font = [self titleFont];
    _titleLabel.attributedText = [self titleAttributedText];
    // R57：浅蓝白同色系字 + 极淡蓝粉柔光，不用纯白硬字/纯黑硬阴影
    _titleLabel.shadowColor = [UIColor colorWithRed:0.30 green:0.34 blue:0.66 alpha:0.52];
    _titleLabel.shadowOffset = CGSizeMake(0, 1);
    _titleLabel.alpha = 0;
    [_capsule addSubview:_titleLabel];

    // 进度条前沿的发光小头：放在胶囊上而不是玻璃里，这样光晕不会被细条裁掉
    _headView = [[UIView alloc] initWithFrame:CGRectZero];
    _headView.backgroundColor = UIColor.whiteColor;
    _headView.layer.cornerRadius = 5;
    _headView.layer.shadowColor = [UIColor colorWithRed:1.0 green:0.90 blue:0.97 alpha:1.0].CGColor;
    _headView.layer.shadowOpacity = 1.0;
    _headView.layer.shadowRadius = 11;
    _headView.layer.shadowOffset = CGSizeZero;
    _headView.alpha = 0;
    _headView.userInteractionEnabled = NO;
    [_capsule addSubview:_headView];

    [_capsule addTarget:self action:@selector(capsuleTouchDown) forControlEvents:UIControlEventTouchDown | UIControlEventTouchDragEnter];
    [_capsule addTarget:self action:@selector(capsuleTouchUp) forControlEvents:UIControlEventTouchUpOutside | UIControlEventTouchCancel | UIControlEventTouchDragExit];
    [_capsule addTarget:self action:@selector(capsuleTapped) forControlEvents:UIControlEventTouchUpInside];

    // 全屏透明兜底控件：挂在胶囊之下，作为窗口手势之外的第二通道；守卫在 fallbackTapped 内。
    if (_cfg.clnFullscreenFallbackControl) {
        _fallbackControl = [[UIControl alloc] initWithFrame:self.view.bounds];
        _fallbackControl.backgroundColor = UIColor.clearColor;
        _fallbackControl.userInteractionEnabled = NO; // R73：全屏兜底控件不接管触摸，仅胶囊按钮启动
        [_fallbackControl addTarget:self action:@selector(fallbackControlTapped) forControlEvents:UIControlEventTouchUpInside];
        [self.view addSubview:_fallbackControl];
    }
    [self.view addSubview:_capsule];

    // R57：启动游戏右侧液态玻璃设置按钮（实心齿轮，clear+interactive 原生玻璃 + 悬浮阴影）。
    _mediaSettingsButton = [[CLNGlassView alloc] initWithFrame:CGRectZero];
    _mediaSettingsButton.tintAlpha = 0.0;
    _mediaSettingsButton.hidden = YES;
    _mediaSettingsButton.alpha = 0.0;
    _mediaSettingsButton.userInteractionEnabled = YES;
    [_mediaSettingsButton addTarget:self action:@selector(mediaSettingsTapped) forControlEvents:UIControlEventTouchUpInside];
    UIImage *gearImg = [UIImage systemImageNamed:@"gearshape.fill"] ?: [UIImage systemImageNamed:@"gearshape"];
    _mediaGearIcon = [[UIImageView alloc] initWithImage:gearImg];
    _mediaGearIcon.tintColor = [UIColor colorWithRed:0.95 green:0.96 blue:1.0 alpha:0.96];
    _mediaGearIcon.contentMode = UIViewContentModeScaleAspectFit;
    _mediaGearIcon.userInteractionEnabled = NO;
    [_mediaSettingsButton addSubview:_mediaGearIcon];
    [self.view addSubview:_mediaSettingsButton];
    // R139：启动页客户端 VAN 切换入口（液态玻璃）
    _clientVANButton = [[CLNGlassView alloc] initWithFrame:CGRectZero];
    _clientVANButton.tintAlpha = 0.0;
    _clientVANButton.hidden = YES;
    _clientVANButton.alpha = 0.0;
    _clientVANButton.userInteractionEnabled = YES;
    [_clientVANButton addTarget:self action:@selector(clientVANTapped) forControlEvents:UIControlEventTouchUpInside];
    UIImage *vanImg = [UIImage systemImageNamed:@"shippingbox.fill"] ?: [UIImage systemImageNamed:@"square.stack.3d.up.fill"];
    _clientVANIcon = [[UIImageView alloc] initWithImage:vanImg];
    _clientVANIcon.tintColor = [UIColor colorWithRed:0.95 green:0.96 blue:1.0 alpha:0.96];
    _clientVANIcon.contentMode = UIViewContentModeScaleAspectFit;
    _clientVANIcon.userInteractionEnabled = NO;
    [_clientVANButton addSubview:_clientVANIcon];
    [self.view addSubview:_clientVANButton];

    // R88：点击启动游戏后铺开的那层“毛玻璃”改成真正通透的液态玻璃：
    // iOS 26 用 Clear 档原生玻璃（只折射/提亮，不把背景糊没）；低版本退回极薄模糊 + 低透明度。
    // 之前 SystemUltraThinMaterialLight 以 0.72 不透明度盖满全屏，背景几乎被糊掉，用户明确否决。
    // 铺开毛玻璃层固定使用系统薄模糊（而非依赖 UIGlassEffect 动态材质）：
    // 全屏动画期间 UIGlassEffect 在部分设备/首次 materialize 时可能不出图，导致“没有毛玻璃铺开”；
    // UIBlurEffect 稳定可见，胶囊本体仍保留 UIGlassEffect 液态玻璃。
    _revealFrostUsesSystemGlass = NO;
    UIVisualEffect *revealEffect = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialLight];
    _revealFrostView = [[UIVisualEffectView alloc] initWithEffect:revealEffect];
    _revealFrostView.frame = self.view.bounds;
    _revealFrostView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _revealFrostView.userInteractionEnabled = NO;
    _revealFrostView.hidden = YES;
    _revealFrostView.alpha = 0.0;
    _revealFrostView.overrideUserInterfaceStyle = UIUserInterfaceStyleLight; // R124：统一浅色通透
    _revealFrostTint = [[UIView alloc] initWithFrame:_revealFrostView.contentView.bounds];
    _revealFrostTint.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _revealFrostTint.userInteractionEnabled = NO;
    _revealFrostTint.backgroundColor = UIColor.clearColor; // R110：去掉白/粉蒙版，统一最通透
    [_revealFrostView.contentView addSubview:_revealFrostTint];
    [self.view insertSubview:_revealFrostView belowSubview:_capsule];

    // R32：兜底 tap 已上移到窗口级（见 CLNLaunchPresenter），控制器视图不再挂手势。

    _wordmarkBig = [[CLNGlassTextView alloc] initWithText:@"" font:[UIFont systemFontOfSize:12]];
    _wordmarkSmall = [[CLNGlassTextView alloc] initWithText:@"" font:[UIFont systemFontOfSize:12]];
    _wordmarkSmall.alpha = 0;
    [self.view addSubview:_wordmarkSmall];
    [self.view addSubview:_wordmarkBig];

    _welcomeLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _welcomeLabel.text = _cfg.welcomeText;
    _welcomeLabel.textAlignment = NSTextAlignmentCenter;
    _welcomeLabel.userInteractionEnabled = NO;
    _welcomeLabel.textColor = [_cfg.clnWarmWhite colorWithAlphaComponent:_cfg.welcomeAlpha];
    _welcomeLabel.shadowColor = [UIColor colorWithWhite:0.0 alpha:0.5];
    _welcomeLabel.shadowOffset = CGSizeMake(0, 1);
    _welcomeLabel.alpha = 0;
    [self.view addSubview:_welcomeLabel];

    // R39：左上角代码状诊断小字已移除；调试信息只写日志，不再上屏。
}

#pragma mark - R57 启动胶囊悬浮液态表面

// 只用静态 CALayer 叠出“浮在画面之上”的液态层次（零逐帧开销）：
// ① 底层蓝紫环境色落地影在 CLNGlassView.shadowLayer；② 系统 UIGlassEffect(clear, interactive) 真折射；
// ③ 取景粉蓝染色；④ 顶部羽化高光（与插画右上主光同向）；⑤ 底部蓝紫内阴影；⑥ 迎光侧亮/背光侧淡的细描边。
- (void)buildButtonSkin {
    if (_buttonSkin || !_capsule) return;
    _buttonSkin = [[UIView alloc] initWithFrame:CGRectZero];
    _buttonSkin.userInteractionEnabled = NO;
    _buttonSkin.backgroundColor = UIColor.clearColor;
    _buttonSkin.layer.cornerCurve = kCACornerCurveContinuous;
    _buttonSkin.layer.masksToBounds = YES;
    _buttonSkin.hidden = YES;

    _skinTintLayer = [CAGradientLayer layer];
    _skinTintLayer.startPoint = CGPointMake(0.92, 0.0);
    _skinTintLayer.endPoint = CGPointMake(0.08, 1.0);
    _skinTintLayer.colors = @[
        (id)[UIColor colorWithRed:1.0 green:0.90 blue:0.95 alpha:0.085].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:0.012].CGColor,
        (id)[UIColor colorWithRed:0.64 green:0.74 blue:1.0 alpha:0.095].CGColor
    ];
    _skinTintLayer.locations = @[@0.0, @0.48, @1.0];
    [_buttonSkin.layer addSublayer:_skinTintLayer];

    _skinTopHiLayer = [CAGradientLayer layer];
    _skinTopHiLayer.startPoint = CGPointMake(0.86, 0.0);
    _skinTopHiLayer.endPoint = CGPointMake(0.14, 1.0);
    _skinTopHiLayer.colors = @[
        (id)[UIColor colorWithRed:1.0 green:0.94 blue:0.97 alpha:0.46].CGColor,
        (id)[UIColor colorWithRed:1.0 green:0.92 blue:0.96 alpha:0.06].CGColor,
        (id)[UIColor clearColor].CGColor
    ];
    _skinTopHiLayer.locations = @[@0.0, @0.26, @0.64];
    [_buttonSkin.layer addSublayer:_skinTopHiLayer];

    _skinBottomShadeLayer = [CAGradientLayer layer];
    _skinBottomShadeLayer.startPoint = CGPointMake(0.5, 0.0);
    _skinBottomShadeLayer.endPoint = CGPointMake(0.5, 1.0);
    _skinBottomShadeLayer.colors = @[
        (id)[UIColor clearColor].CGColor,
        (id)[UIColor clearColor].CGColor,
        (id)[UIColor colorWithRed:0.23 green:0.27 blue:0.58 alpha:0.22].CGColor
    ];
    _skinBottomShadeLayer.locations = @[@0.0, @0.68, @1.0];
    [_buttonSkin.layer addSublayer:_skinBottomShadeLayer];

    _skinRimShape = [CAShapeLayer layer];
    _skinRimShape.fillColor = nil;
    _skinRimShape.strokeColor = UIColor.whiteColor.CGColor;
    _skinRimShape.lineWidth = 1.1;
    _skinRimGradient = [CAGradientLayer layer];
    _skinRimGradient.startPoint = CGPointMake(1.0, 0.0);
    _skinRimGradient.endPoint = CGPointMake(0.0, 1.0);
    _skinRimGradient.colors = @[
        (id)[UIColor colorWithRed:1.0 green:0.95 blue:0.98 alpha:0.72].CGColor,
        (id)[UIColor colorWithRed:1.0 green:0.94 blue:0.98 alpha:0.14].CGColor,
        (id)[UIColor colorWithRed:0.62 green:0.74 blue:1.0 alpha:0.22].CGColor
    ];
    _skinRimGradient.locations = @[@0.0, @0.48, @1.0];
    _skinRimGradient.mask = _skinRimShape;
    [_buttonSkin.layer addSublayer:_skinRimGradient];

    [_capsule insertSubview:_buttonSkin aboveSubview:_fillView];
}

- (void)layoutButtonSkin {
    if (!_buttonSkin || !_capsule) return;
    CGRect b = _capsule.bounds;
    if (b.size.width < 2.0 || b.size.height < 2.0) return;
    CGFloat r = MIN(_capsule.cornerRadius, b.size.height * 0.5);
    _buttonSkin.frame = b;
    _buttonSkin.layer.cornerRadius = r;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _skinTintLayer.frame = b;
    _skinTopHiLayer.frame = b;
    _skinBottomShadeLayer.frame = b;
    _skinRimGradient.frame = b;
    _skinRimShape.frame = b;
    _skinRimShape.path = [UIBezierPath bezierPathWithRoundedRect:CGRectInset(b, 0.55, 0.55)
                                                   cornerRadius:MAX(0.0, r - 0.55)].CGPath;
    [CATransaction commit];
}

- (void)prepareVideo {
    // R71：内置 launch_01/02/03 统一从内嵌段落到 App 缓存目录后再播（沙箱可读）；
    // 资源解析/落盘全部放后台，不在主线程同步写 36MB 视频。
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    NSString *customVideo = [ud stringForKey:kCLNMediaVideoPathKey];
    NSString *customAudio = [ud stringForKey:kCLNMediaAudioPathKey];
    BOOL videoOK = customVideo.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:customVideo];
    BOOL audioOK = customAudio.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:customAudio];
    _customVideoPath = videoOK ? customVideo : nil;
    _customAudioPath = audioOK ? customAudio : nil;
    _videoView.muted = audioOK ? YES : _cfg.videoIsMuted;
    NSInteger videoChoice = 1;
    id storedChoice = [ud objectForKey:kCLNMediaVideoChoiceKey];
    if (storedChoice != nil) videoChoice = [storedChoice integerValue];
    if (videoChoice < 0 || videoChoice > 3) videoChoice = 1;
    NSString *builtinName = (videoChoice >= 1 && videoChoice <= 3)
        ? [NSString stringWithFormat:@"launch_%02ld", (long)videoChoice] : nil;
    NSString *resource = _cfg.videoResource;
    NSString *extension = _cfg.videoExtension;
    NSTimeInterval startAt = _cfg.videoStartTime;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSURL *url = nil;
        NSString *error = nil;
        BOOL useBuiltin = NO;
        if (videoOK) {
            url = [NSURL fileURLWithPath:customVideo];
        } else if (builtinName) {
            url = CLNVideoFileURL(builtinName, @"mp4");
            useBuiltin = (url != nil);
            if (!url) error = CLNLastResourceError();
        }
        if (!url) {
            url = CLNVideoFileURL(resource, extension);
            if (!url) error = CLNLastResourceError();
        }
        BOOL useCustomStart = (videoOK || useBuiltin);
        NSTimeInterval effectiveStart = useCustomStart ? 0.0 : startAt;
        dispatch_async(dispatch_get_main_queue(), ^{
            typeof(self) self = weakSelf;
            if (!self) { return; }
            CLNLog(@"视频资源 %@", url.lastPathComponent ?: error ?: @"(找不到)");
            if (!url) {
                [self noteProblem:error ?: @"视频文件读不到"];
                return;
            }
            self->_videoView.onFailure = ^(NSString *message) {
                CLNLog(@"视频：%@", message);
                [weakSelf noteProblem:message];
            };
            [self->_videoView prepareWithURL:url startAt:effectiveStart completion:^(UIImage *image) {
                __strong typeof(weakSelf) self = weakSelf;
                if (!self) { return; }
                self->_snapshot = image;
                CLNLog(@"首帧%@", image ? [NSString stringWithFormat:@"就绪 %@", NSStringFromCGSize(image.size)] : @"取不到");
                if (!image) { [self noteProblem:@"视频首帧取不到"]; }
                if (image) { self->_videoView.backdropImage = image; }
                if (self->_phase == CLNPhaseVideo) { [self->_videoView play]; }
                if (self->_laidOutSize.width <= 0) {
                    [self.view setNeedsLayout];
                } else {
                    [self refreshBackdropsAsync];
                }
            }];
        });
    });
}

/// R39：播放器降级/取帧问题只写日志，不再在画面上显示“方案一失败”等调试文字。
/// 降级由 CLNVideoView 静默完成：播放器 → 首帧静态图，画面始终有内容。
- (void)noteProblem:(NSString *)message {
    if (message.length == 0) { return; }
    CLNLog(@"启动页媒体提示（不上屏）：%@", message);
}

#pragma mark - 字体与文案

- (UIFont *)wordmarkFontOfSize:(CGFloat)size {
    UIFont *font = _wordmarkFontName ? [UIFont fontWithName:_wordmarkFontName size:size] : nil;
    if (font) { return font; }
    UIFont *base = [UIFont systemFontOfSize:size weight:UIFontWeightBlack];
    UIFontDescriptor *descriptor = [base.fontDescriptor fontDescriptorWithDesign:UIFontDescriptorSystemDesignSerif];
    if (descriptor) { return [UIFont fontWithDescriptor:descriptor size:size]; }
    return [UIFont systemFontOfSize:size weight:UIFontWeightHeavy];
}

- (UIFont *)titleFont {
    UIFont *font = _labelFontName ? [UIFont fontWithName:_labelFontName size:_cfg.capsuleTitleSize] : nil;
    return font ?: [UIFont systemFontOfSize:_cfg.capsuleTitleSize weight:UIFontWeightRegular];
}

- (NSAttributedString *)titleAttributedText {
    return [[NSAttributedString alloc] initWithString:_cfg.launchTitle attributes:@{
        NSFontAttributeName: [self titleFont],
        NSKernAttributeName: @(_cfg.capsuleTitleTracking),
        NSForegroundColorAttributeName: [UIColor colorWithRed:0.95 green:0.96 blue:1.0 alpha:0.97]
    }];
}

#pragma mark - 布局

- (void)computeFramesForSize:(CGSize)size {
    UIEdgeInsets safe = self.view.safeAreaInsets;
    CGFloat width = size.width;
    CGFloat height = size.height;

    CGFloat barWidth = _cfg.loadingBarWidthRatio * width;
    CGFloat barHeight = MAX(4, _cfg.loadingBarHeight);
    _frames.bar = CGRectMake((width - barWidth) * 0.5,
                             _cfg.loadingBarCenterYRatio * height - barHeight * 0.5,
                             barWidth, barHeight);
    _frames.barRadius = barHeight * 0.5;

    // R50：平板/手机自适应尺寸——手机按短边取字号、按钮保持 44pt 可点、边距尊重安全区。
    BOOL phone = ([UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPhone) || MIN(width, height) < 500.0;
    CGFloat capHeight = phone ? MIN(MAX(0.075 * height, 44.0), 46.0)
                              : MIN(MAX(_cfg.capsuleHeightRatio * height, _cfg.capsuleHeightMin), _cfg.capsuleHeightMax);
    // 宽度跟着文字走：文字宽 + 两侧留白
    UIFont *titleFont = [self titleFont];
    CGFloat titleWidth = [_cfg.launchTitle sizeWithAttributes:@{ NSFontAttributeName: titleFont }].width
        + _cfg.capsuleTitleTracking * MAX(0, (NSInteger)_cfg.launchTitle.length - 1);
    CGFloat capWidth = titleWidth + capHeight * _cfg.capsulePaddingRatio * 2;
    // R39：启动按钮更靠左下；胶囊更小更精致。手机左右/底部留出安全区。
    CGFloat capX = MAX((phone ? 0.05 : _cfg.capsuleLeftRatio) * width, safe.left + (phone ? 12.0 : 6.0));
    CGFloat capGap = safe.bottom + (phone ? 18.0 : _cfg.capsuleBottomRatio * height);
    CGFloat capY = height - capGap - capHeight;
    _frames.capsule = CGRectMake(capX, MAX(capY, safe.top + 8.0), capWidth, capHeight);
    _frames.capsuleRadius = capHeight * _cfg.capsuleCornerRatio;
    // R71：齿轮再右移 0.2cm（24→34pt），并与启动游戏胶囊一起整体放大 0.2cm
    CGFloat gearGap = 34.0;
    _frames.mediaSettings = CGRectMake(CGRectGetMaxX(_frames.capsule) + gearGap,
                                       _frames.capsule.origin.y, capHeight, capHeight);
    _frames.mediaSettingsRadius = capHeight * 0.40;

    CGFloat smallFontSize = phone ? MIN(MAX(MIN(width, height) * 0.058, 19.0), 28.0)
                                  : MIN(MAX(_cfg.wordmarkFontRatio * height, _cfg.wordmarkFontMin), _cfg.wordmarkFontMax);
    UIFont *smallFont = [self wordmarkFontOfSize:smallFontSize];
    CGSize smallSize = [CLNGlassTextView inkSizeForText:_cfg.wordmark font:smallFont];
    CGFloat wmLeft = MAX((phone ? 0.045 : _cfg.wordmarkLeftRatio) * width, safe.left + (phone ? 12.0 : 4.0));
    CGFloat wmTop = MAX(phone ? 0.0 : _cfg.wordmarkTopRatio * height, safe.top + (phone ? 10.0 : 4.0));
    _frames.wordmarkSmall = CGRectMake(wmLeft, wmTop, smallSize.width, smallSize.height);

    CGFloat bigFontSize = MIN(_cfg.loadingWordmarkFontRatio * height, _cfg.loadingWordmarkFontMax);
    UIFont *bigFont = [self wordmarkFontOfSize:bigFontSize];
    CGSize bigSize = [CLNGlassTextView inkSizeForText:_cfg.wordmark font:bigFont];
    _frames.wordmarkBig = CGRectMake((width - bigSize.width) * 0.5,
                                     _cfg.loadingWordmarkCenterYRatio * height - bigSize.height * 0.5,
                                     bigSize.width, bigSize.height);

    _frames.wordmarkScale = smallFontSize / bigFontSize;
    _frames.wordmarkBigFontSize = bigFontSize;
    _frames.wordmarkSmallFontSize = smallFontSize;

    _frames.welcomeCenter = CGPointMake(_cfg.welcomeCenterXRatio * width, _cfg.welcomeCenterYRatio * height);
}

/// 失焦底图：三段模糊全部丢到后台队列算，主线程只赋值 + 一次 0.2s 交叉淡入；
/// 按尺寸缓存，尺寸没变直接命中缓存零开销。模糊档位：重模糊 → 中段 → 轻模糊。
- (void)refreshBackdropsAsync {
    if (!_snapshot) { return; }
    CGSize size = self.view.bounds.size;
    if (size.width <= 0 || size.height <= 0) { return; }

    if (_cfg.clnBlurCacheEnabled && CGSizeEqualToSize(size, _cachedBlurSize)
        && _cachedBackdrop && _cachedMid && _cachedFocus) {
        _backdropView.image = _cachedBackdrop;
        _midBlurView.image = _cachedMid;
        _focusView.image = _cachedFocus;
        [self fadeInBackdropIfNeeded];
        _backdropsReady = YES;
        return;
    }

    UIImage *snap = _snapshot;
    CGSize s = size;
    CGFloat anchor = _cfg.videoAnchorY;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        UIImage *b = CLNBlurredBackdrop(snap, s, anchor, 0.020, -0.10, 1.06);
        UIImage *m = CLNBlurredBackdrop(snap, s, anchor, 0.0145, -0.05, 1.03);
        UIImage *f = CLNBlurredBackdrop(snap, s, anchor, 0.010, 0, 1);
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) { return; }
            self->_cachedBlurSize = s;
            self->_cachedBackdrop = b;
            self->_cachedMid = m;
            self->_cachedFocus = f;
            self->_backdropView.image = b;
            self->_midBlurView.image = m;
            self->_focusView.image = f;
            [self fadeInBackdropIfNeeded];
            self->_backdropsReady = YES;
        });
    });
}

- (void)fadeInBackdropIfNeeded {
    if (_phase == CLNPhaseLoading && !_backdropsReady) {
        _backdropView.alpha = 0;
        [UIView animateWithDuration:0.2 animations:^{
            self->_backdropView.alpha = 1;
        }];
    }
}

- (void)applyFrames {
    CLNFrames frames = _frames;
    CGFloat height = CGRectGetHeight(self.view.bounds);

    // 视频层跟着视图尺寸走，旋转或窗口变化后不会留下一块旧尺寸的黑边
    _videoView.frame = self.view.bounds;

    [_wordmarkBig setText:_cfg.wordmark font:[self wordmarkFontOfSize:frames.wordmarkBigFontSize]];
    [_wordmarkSmall setText:_cfg.wordmark font:[self wordmarkFontOfSize:frames.wordmarkSmallFontSize]];
    _wordmarkSmall.frame = frames.wordmarkSmall;
    [_wordmarkSmall setNeedsLayout];
    [_wordmarkSmall layoutIfNeeded]; // R135：小角标进游戏前同步完成字形/玻璃蒙版，避免左侧卡半截

    CGFloat welcomeSize = MIN(MAX(_cfg.welcomeFontRatio * height, _cfg.welcomeFontMin), _cfg.welcomeFontMax);
    _welcomeLabel.font = [UIFont systemFontOfSize:welcomeSize weight:UIFontWeightRegular];
    [_welcomeLabel sizeToFit];
    _welcomeLabel.center = frames.welcomeCenter;

    _haloLayer.frame = CGRectInset(frames.capsule, -36, -36);
    _bloomView.frame = self.view.bounds;

    CGFloat headSize = MAX(8, frames.bar.size.height * 1.7);
    _headView.frame = CGRectMake(CGRectGetMaxX(_fillView.frame) - headSize * 0.5,
                                 (frames.bar.size.height - headSize) * 0.5,
                                 headSize, headSize);
    _headView.layer.cornerRadius = headSize * 0.5;

    switch (_phase) {
        case CLNPhaseLoading: {
            _assemblyLine.hidden = NO;
            _assemblyLine.alpha = 1;
            _headView.hidden = NO;
            _wordmarkBig.hidden = NO;
            _wordmarkBig.transform = CGAffineTransformIdentity;
            _wordmarkBig.frame = frames.wordmarkBig;
            _wordmarkSmall.alpha = 0;
            [_capsule setBackdropSuppressed:NO]; // R124：加载页恢复玻璃本体
            _capsule.alpha = 1.0;
            _capsule.transform = CGAffineTransformIdentity;
            _capsule.frame = frames.bar;
            _capsule.cornerRadius = frames.barRadius;
            _revealFrostView.hidden = YES;
            _revealFrostView.alpha = 0.0;
            _revealFrostView.transform = CGAffineTransformIdentity;
            _buttonSkin.hidden = YES;
            _mediaSettingsButton.hidden = YES;
            _clientVANButton.hidden = YES;
            _barHaloView.hidden = NO;
            _barHaloView.alpha = 1.0;
            _barHaloView.frame = CGRectInset(frames.bar, -2.0, -2.0);
            _barHaloView.layer.cornerRadius = frames.barRadius;
            _barHaloView.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:_barHaloView.bounds cornerRadius:frames.barRadius].CGPath;
            CGRect fill = _fillView.frame;
            _fillView.frame = CGRectMake(0, 0, fill.size.width, frames.bar.size.height);
            _fillView.layer.cornerRadius = frames.barRadius;
            _midBlurView.alpha = 0;
            _focusView.alpha = 0;
            _titleLabel.alpha = 0;
            _titleLabel.frame = _capsule.bounds;   // 必须在胶囊拿到最终尺寸之后再定
            break;
        }
        case CLNPhaseRevealing:
        case CLNPhaseFinished: {
            // 展开/收场动画正在跑，这里绝对不能碰 capsule 的 frame、transform、cornerRadius：
            // 任何一次 layout 都会把动画打断或直接弹回胶囊尺寸。
            _wordmarkBig.hidden = YES;
            _assemblyLine.hidden = YES;
            break;
        }
        case CLNPhaseVideo: {
            _wordmarkBig.hidden = YES;
            _assemblyLine.hidden = YES;
            _headView.hidden = YES;
            _wordmarkSmall.alpha = 1;
            _barHaloView.hidden = YES;
            _revealFrostView.hidden = YES;
            _revealFrostView.alpha = 0.0;
            _revealFrostView.transform = CGAffineTransformIdentity;
            [_capsule setBackdropSuppressed:NO]; // R124：视频页恢复胶囊玻璃
            _capsule.alpha = 1.0;
            _capsule.transform = CGAffineTransformIdentity;
            _capsule.frame = frames.capsule;
            _capsule.cornerRadius = frames.capsuleRadius;
            _capsule.tintAlpha = 0.0;
            _buttonSkin.hidden = NO;
            _buttonSkin.alpha = 1.0;
            [self layoutButtonSkin];
            _titleLabel.alpha = 1;
            _titleLabel.frame = _capsule.bounds;
            _mediaSettingsButton.hidden = NO;
            _mediaSettingsButton.alpha = 1.0;
            _mediaSettingsButton.frame = frames.mediaSettings;
            _mediaSettingsButton.cornerRadius = frames.mediaSettingsRadius;
            {
                CGFloat gi = _mediaSettingsButton.bounds.size.height * 0.27;
                _mediaGearIcon.frame = CGRectInset(_mediaSettingsButton.bounds, gi, gi);
            }
            _mediaSettingsButton.userInteractionEnabled = YES;
            _clientVANButton.hidden = NO;
            _clientVANButton.alpha = 1.0;
            [self layoutClientVANButton];
            // 进入视频页即开交互：不依赖 morph 动画 completion（根因 C）
            _capsule.userInteractionEnabled = YES;
            break;
        }
    }
}

#pragma mark - 加载页

- (void)setProgress:(double)progress {
    double value = MIN(MAX(progress, 0), 1);
    _realProgress = value;
    _hasRealProgress = YES;
    if (_phase != CLNPhaseLoading) { return; }
    [UIView animateWithDuration:0.2 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
        CGRect fill = self->_fillView.frame;
        fill.size.width = self->_frames.bar.size.width * value;
        self->_fillView.frame = fill;
        self->_headView.center = CGPointMake(fill.size.width, self->_headView.center.y);
    } completion:nil];
    if (value >= 1) { [self tryFinishLoading]; }
}

- (void)tryFinishLoading {
    if (_phase != CLNPhaseLoading) { return; }
    if (!_minElapsed && !_forced) { return; }
    if (_hasRealProgress && _realProgress < 1 && !_forced) { return; }
    [self enterVideoPage];
}

- (void)forceEnterVideoPhase {
    if (_phase != CLNPhaseLoading) { return; }
    CLNLog(@"阶段机硬超时：绕过进度/最短停留，无条件推进视频页");
    _forced = YES;
    [self enterVideoPage];
}

- (BOOL)isInVideoPhase { return _phase == CLNPhaseVideo; }

/// 进度条默认动画：0→split 线性、split→1 加速；两段串行，不做逐帧计算。
- (void)animateProgressBar {
    CGFloat barWidth = _frames.bar.size.width;
    if (barWidth <= 0) { return; }
    [_fillView.layer removeAllAnimations];
    [_headView.layer removeAllAnimations];
    // R40：显式从 0 起步；之前 fillView 初始 frame 是 0 宽且可能被布局/外部进度干扰，肉眼像“条不动”。
    CGRect startFill = _fillView.frame;
    startFill.origin = CGPointZero;
    startFill.size = CGSizeMake(0.0, _frames.bar.size.height);
    _fillView.frame = startFill;
    _headView.center = CGPointMake(0.0, _frames.bar.size.height * 0.5);
    _headView.alpha = 0.0;
    _headView.hidden = NO;

    CGFloat split = MAX(0.1, MIN(0.9, _cfg.clnBarAccelerateEnd));
    NSTimeInterval appear = MAX(_cfg.clnBarAppearDelay, 0.05);
    NSTimeInterval total = MAX(_cfg.clnStage1Duration - appear - 0.12, 0.4);
    NSTimeInterval t1 = total * split;
    NSTimeInterval t2 = total * (1 - split);
    __weak typeof(self) weakSelf = self;
    void (^place)(CGFloat) = ^(CGFloat w) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) { return; }
        CGRect fill = self->_fillView.frame;
        fill.size.width = w;
        self->_fillView.frame = fill;
        self->_headView.center = CGPointMake(w, self->_frames.bar.size.height * 0.5);
    };
    [UIView animateWithDuration:0.28 delay:appear options:UIViewAnimationOptionCurveEaseOut animations:^{
        self->_headView.alpha = 1.0;
    } completion:nil];
    [UIView animateWithDuration:t1 delay:appear options:UIViewAnimationOptionCurveLinear animations:^{
        place(split * barWidth);
    } completion:^(BOOL finished) {
        [UIView animateWithDuration:t2 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
            place(barWidth);
        } completion:nil];
    }];
}

/// R40：加载段氛围——背景缓慢推近、漂浮微光尘埃、字标高光扫过，让首屏不再是一张死图。
- (void)startLoadingAtmosphere {
    if (_loadingAtmosphereStarted) { return; }
    _loadingAtmosphereStarted = YES;

    // 1) 模糊底图缓慢推近（Ken Burns），给加载页一点呼吸和纵深
    if (_backdropView) {
        _backdropView.transform = CGAffineTransformIdentity;
        [UIView animateWithDuration:5.2 delay:0 options:UIViewAnimationOptionCurveEaseInOut | UIViewAnimationOptionAllowUserInteraction animations:^{
            self->_backdropView.transform = CGAffineTransformMakeScale(1.075, 1.075);
        } completion:nil];
    }

    // 2) 漂浮微光粒子：14 枚小光点从下往上缓慢飘，带轻微横向摆动与呼吸淡入淡出
    if (!_dustHost) {
        _dustHost = [[UIView alloc] initWithFrame:self.view.bounds];
        _dustHost.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _dustHost.userInteractionEnabled = NO;
        _dustHost.backgroundColor = UIColor.clearColor;
        UIView *below = _wordmarkSmall ?: _wordmarkBig;
        if (below && below.superview) { [below.superview insertSubview:_dustHost belowSubview:below]; }
        else { [self.view addSubview:_dustHost]; }
        _dustLayers = [NSMutableArray array];
        uint32_t seed = 0x51A7u;
        for (NSInteger i = 0; i < 14; i++) {
            seed = seed * 1664525u + 1013904223u;
            CGFloat rx = (CGFloat)((seed >> 8) & 0xFFFF) / 65535.0f;
            seed = seed * 1664525u + 1013904223u;
            CGFloat ry = (CGFloat)((seed >> 8) & 0xFFFF) / 65535.0f;
            seed = seed * 1664525u + 1013904223u;
            CGFloat rs = (CGFloat)((seed >> 8) & 0xFFFF) / 65535.0f;
            CGFloat size = 2.0 + rs * 4.0;
            CALayer *dot = [CALayer layer];
            dot.bounds = CGRectMake(0, 0, size, size);
            dot.cornerRadius = size * 0.5;
            dot.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.55].CGColor;
            dot.shadowColor = [UIColor colorWithWhite:1.0 alpha:0.8].CGColor;
            dot.shadowOpacity = 0.9;
            dot.shadowRadius = size * 1.4;
            dot.shadowOffset = CGSizeZero;
            dot.opacity = 0.0;
            CGPoint start = CGPointMake(rx * _dustHost.bounds.size.width,
                                        _dustHost.bounds.size.height * (0.42 + ry * 0.55));
            dot.position = start;
            [_dustHost.layer addSublayer:dot];
            [_dustLayers addObject:dot];

            CFTimeInterval now = CACurrentMediaTime();
            CFTimeInterval dur = 4.2 + rs * 3.2;
            CFTimeInterval delay = (CGFloat)i * 0.23 + rx * 0.8;
            CABasicAnimation *rise = [CABasicAnimation animationWithKeyPath:@"position.y"];
            rise.fromValue = @(start.y);
            rise.toValue = @(start.y - 70.0 - ry * 130.0);
            rise.duration = dur;
            rise.beginTime = now + delay;
            rise.fillMode = kCAFillModeBackwards;
            rise.repeatCount = HUGE_VALF;
            rise.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionLinear];

            CABasicAnimation *sway = [CABasicAnimation animationWithKeyPath:@"position.x"];
            sway.fromValue = @(start.x);
            sway.toValue = @(start.x + ((i % 2 == 0) ? 1.0 : -1.0) * (8.0 + rx * 18.0));
            sway.duration = dur * 0.55;
            sway.beginTime = now + delay;
            sway.fillMode = kCAFillModeBackwards;
            sway.autoreverses = YES;
            sway.repeatCount = HUGE_VALF;
            sway.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];

            CAAnimationGroup *grp = [CAAnimationGroup animation];
            grp.animations = @[rise, sway];
            grp.duration = dur;
            grp.beginTime = now + delay;
            grp.fillMode = kCAFillModeBackwards;
            grp.repeatCount = HUGE_VALF;
            [dot addAnimation:grp forKey:@"clnDust"];

            CABasicAnimation *fade = [CABasicAnimation animationWithKeyPath:@"opacity"];
            fade.fromValue = @0.0;
            fade.toValue = @(0.22 + rs * 0.45);
            fade.duration = dur * 0.28;
            fade.beginTime = now + delay;
            fade.fillMode = kCAFillModeBackwards;
            fade.autoreverses = YES;
            fade.repeatCount = HUGE_VALF;
            fade.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
            [dot addAnimation:fade forKey:@"clnDustFade"];
        }
    }

    // 3) 大字标长出后扫一道液态高光（不抢字标组装）
    NSInteger token = _teardownToken;
    NSTimeInterval sheenAt = _cfg.clnBarAppearDelay + _cfg.clnLineGrowDuration + _cfg.clnWordmarkGrowDuration + 0.12;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(sheenAt * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || token != self->_teardownToken || self->_phase != CLNPhaseLoading) { return; }
        [self->_wordmarkBig playSheen];
    });
}

#pragma mark - 进入视频页：画面对焦，字标飞向左上角，细条收成胶囊

- (void)enterVideoPage {
    CLNSafeRun(@"enterVideoPage", ^{ [self enterVideoPageUnsafe]; });
}

- (void)enterVideoPageUnsafe {
    CLNLog(@"进入视频页");
    if (_laidOutSize.width <= 0) { [self.view layoutIfNeeded]; }
    _phase = CLNPhaseVideo;
    _barHaloView.hidden = YES;
    self.view.transform = CGAffineTransformIdentity;
    // R40：加载段那条 1px 细线只属于加载页；进入视频页必须收掉，否则会横在画面中央。
    if (_assemblyLine && !_assemblyLine.hidden) {
        UIView *line = _assemblyLine;
        [UIView animateWithDuration:0.22 animations:^{ line.alpha = 0; } completion:^(BOOL finished) {
            line.hidden = YES;
            line.alpha = 1;
        }];
    }
    _headView.hidden = YES;
    if (_dustHost && !_dustHost.hidden) {
        UIView *dust = _dustHost;
        [UIView animateWithDuration:0.35 animations:^{ dust.alpha = 0; } completion:^(BOOL finished) {
            dust.hidden = YES;
            dust.alpha = 1;
        }];
    }
    // 根因 C：进入视频页立刻开胶囊交互，不等 morph 动画 completion；applyFrames Video 分支再补一次。
    _capsule.userInteractionEnabled = YES;
    _mediaSettingsButton.hidden = NO;
    _mediaSettingsButton.alpha = 1.0;
    _mediaSettingsButton.frame = _frames.mediaSettings;
    _mediaSettingsButton.cornerRadius = _frames.mediaSettingsRadius;
    {
                CGFloat gi = _mediaSettingsButton.bounds.size.height * 0.27;
                _mediaGearIcon.frame = CGRectInset(_mediaSettingsButton.bounds, gi, gi);
            }
    _mediaSettingsButton.userInteractionEnabled = YES;
    _clientVANButton.hidden = NO;
    _clientVANButton.alpha = 1.0;
    [self layoutClientVANButton];
    [self startCustomAudioIfNeeded];
    [self refreshDiag];
    [self startDropProbe];

    // R49：把加载页的失焦底图交给视频层做全屏模糊底兜底；随后淡出外层 backdrop，
    // 视频页由 CLNVideoView 内部“同播放器全屏模糊底 + 居中清晰前景”接管，4:3 屏不再出现黑边。
    if (_backdropView.image) { _videoView.backdropImage = _backdropView.image; }
    [_videoView play];
    [self armFallbackTap];
    // R73：不再武装任意位置兜底点击——只有点「启动游戏」胶囊按钮才进入游戏。
    _fallbackArmed = NO;

    [self stopLoadingBreath];

    NSTimeInterval half = _cfg.focusPullDuration * 0.5;
    NSTimeInterval crossfade = MAX(_cfg.focusCrossfadeDuration, 0.2);
    __weak typeof(self) weakSelf = self;
    // 画面从略微放大收回到原尺寸，像镜头合焦，比单纯淡入淡出自然
    self->_videoView.transform = CGAffineTransformMakeScale(1.06, 1.06);
    [UIView animateWithDuration:_cfg.focusPullDuration delay:0
         usingSpringWithDamping:0.9 initialSpringVelocity:0.2
                        options:UIViewAnimationOptionAllowUserInteraction animations:^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) { return; }
        self->_videoView.transform = CGAffineTransformIdentity;
        self->_backdropView.alpha = 0;
    } completion:nil];

    // 中段模糊层：0 → 1 → 0，多关键帧细粒度插值（easeOutCubic）
    _midBlurView.alpha = 0;
    [self fadeLayer:_midBlurView.layer
           opacities:@[@0, @1, @0]
            keyTimes:@[@0, @0.45, @1]
            duration:crossfade];
    // 清楚层：先快后慢淡入，再收回，避免一跳到位
    _focusView.alpha = 0;
    [self fadeLayer:_focusView.layer
           opacities:@[@0, @1, @0]
            keyTimes:@[@0, @0.40, @1]
            duration:crossfade];

    [UIView animateWithDuration:0.18 animations:^{
        self->_headView.alpha = 0;
    }];

    if (_cfg.focusBloomEnabled) {
        // 对焦的那一下整屏轻微提亮再回落
        [UIView animateWithDuration:half delay:0 options:UIViewAnimationOptionCurveEaseIn animations:^{
            self->_bloomView.alpha = 0.07;
        } completion:^(BOOL finished) {
            [UIView animateWithDuration:half * 1.5 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
                self->_bloomView.alpha = 0;
            } completion:nil];
        }];
    }

    [self flyWordmark];
    [self morphCapsule];
    [self showWelcomeAfter:_cfg.welcomeDelay];
}

- (void)flyWordmark {
    CGRect to = _frames.wordmarkSmall;
    CGFloat scale = _frames.wordmarkScale;
    CALayer *layer = _wordmarkBig.layer;

    // 离场飞行前摘掉加载段呼吸动画，避免与 transform 飞行叠加冲突
    [layer removeAllAnimations];

    CGPoint fromPos = layer.position;
    CGPoint toPos = CGPointMake(CGRectGetMidX(to), CGRectGetMidY(to));

    // 纯 CA：position + transform.scale 一条动画组走完；不碰 frame/约束、不 layoutIfNeeded。
    CABasicAnimation *pos = [CABasicAnimation animationWithKeyPath:@"position"];
    pos.fromValue = [NSValue valueWithCGPoint:fromPos];
    pos.toValue = [NSValue valueWithCGPoint:toPos];
    CABasicAnimation *sc = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
    sc.fromValue = @1.0;
    sc.toValue = @(scale);

    CAAnimationGroup *group = [CAAnimationGroup animation];
    group.animations = @[pos, sc];
    group.duration = _cfg.wordmarkFlyDuration;
    group.fillMode = kCAFillModeForwards;
    group.removedOnCompletion = NO;
    // R39：easeOutQuint（(0.16,1,0.3,1)）——起飞更快、收尾更柔，像被轻轻安放到位
    group.timingFunction = [CAMediaTimingFunction functionWithControlPoints:0.16 :1.0 :0.30 :1.0];

    __weak typeof(self) weakSelf = self;
    [CATransaction begin];
    [CATransaction setCompletionBlock:^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) { return; }
        layer.position = toPos;
        layer.transform = CATransform3DMakeScale(scale, scale, 1);
        self->_wordmarkBig.hidden = YES;
        [self->_wordmarkSmall setNeedsLayout];
        [self->_wordmarkSmall layoutIfNeeded];
        [self->_wordmarkSmall.layer displayIfNeeded];
        self->_wordmarkSmall.alpha = 1;
        if (self->_cfg.wordmarkSheenEnabled) { [self->_wordmarkSmall playSheen]; }
    }];
    [layer addAnimation:group forKey:@"clnFly"];
    [CATransaction commit];
}

/// 阶段 3 角标收束：小角标缩成一点 + 淡出，400ms；锚点居中，结束显式 hidden=YES，避免跳回。
- (void)shrinkCornerMark {
    UIView *v = _wordmarkSmall;
    if (!v || v.hidden || v.alpha <= 0.01) { return; }
    CALayer *layer = v.layer;
    layer.anchorPoint = CGPointMake(0.5, 0.5);

    CABasicAnimation *sc = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
    sc.fromValue = @1.0;
    sc.toValue = @0.05;
    CABasicAnimation *op = [CABasicAnimation animationWithKeyPath:@"opacity"];
    op.fromValue = @(v.alpha);
    op.toValue = @0;

    CAAnimationGroup *group = [CAAnimationGroup animation];
    group.animations = @[sc, op];
    group.duration = 0.32;
    group.fillMode = kCAFillModeForwards;
    group.removedOnCompletion = NO;
    group.timingFunction = [CAMediaTimingFunction functionWithControlPoints:0.22 :1.0 :0.36 :1.0];

    [CATransaction begin];
    [CATransaction setCompletionBlock:^{
        layer.transform = CATransform3DMakeScale(0.05, 0.05, 1);
        v.alpha = 0;
        v.hidden = YES;
    }];
    [layer addAnimation:group forKey:@"clnCornerShrink"];
    [CATransaction commit];
}

- (void)morphCapsule {
    CGRect to = _frames.capsule;
    // R40：文字先按最终胶囊槽位摆好（此前仍沿用加载细条 7pt 的 frame，sizeToFit 后跑到胶囊外/被挤没，
    // 表现就是“按钮里没有启动游戏四个字”）。动画期间关掉 autoresizing，避免随 bounds 缩放跑位。
    _titleLabel.frame = CGRectMake(0, 0, to.size.width, to.size.height);
    if (_cfg.staggeredTextEnabled) {
        [self revealCharactersInLabel:_titleLabel
                                 text:_cfg.launchTitle
                           attributes:@{ NSKernAttributeName: @(_cfg.capsuleTitleTracking) }
                                 step:_cfg.clnCharStagger
                                 fade:0.3
                                delay:0.22];
        _titleLabel.autoresizingMask = UIViewAutoresizingNone;
    }
    __weak typeof(self) weakSelf = self;
    [_capsule setBackdropSuppressed:NO]; // R124：视频页按钮恢复玻璃
    _capsule.alpha = 1.0;
    // 细条收拢变胶囊：bounds / center / cornerRadius 一次连续插值，easeOut 无回弹；藏掉边缘细节层。
    [_capsule beginMorph];
    _capsule.tintAlpha = 0.0;
    _buttonSkin.hidden = YES;
    _barHaloView.hidden = YES;
    [UIView animateWithDuration:_cfg.capsuleMorphDuration delay:0.05
         options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionCurveEaseOut animations:^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) { return; }
        self->_capsule.bounds = CGRectMake(0, 0, to.size.width, to.size.height);
        self->_capsule.center = CGPointMake(CGRectGetMidX(to), CGRectGetMidY(to));
        self->_capsule.cornerRadius = self->_frames.capsuleRadius;
        self->_fillView.alpha = 0;
        self->_titleLabel.alpha = 1;
    } completion:^(BOOL finished) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) { return; }
        [self->_capsule endMorph];
        self->_titleLabel.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        self->_titleLabel.frame = self->_capsule.bounds;
        self->_titleLabel.alpha = 1;
        // R57：胶囊成型后液态表面淡入（不弹跳；只做透明度+高光就位）
        self->_buttonSkin.hidden = NO;
        self->_buttonSkin.alpha = 0.0;
        [self layoutButtonSkin];
        [UIView animateWithDuration:0.18 delay:0.0 options:UIViewAnimationOptionCurveEaseOut animations:^{
            self->_buttonSkin.alpha = 1.0;
        } completion:nil];
        [self->_lightHaptic prepare];
        [self->_softHaptic prepare];
        [self startHalo];
    }];
}

- (void)showWelcomeAfter:(NSTimeInterval)delay {
    NSDictionary *attributes = @{
        NSFontAttributeName: _welcomeLabel.font ?: [UIFont systemFontOfSize:14],
        NSForegroundColorAttributeName: [UIColor colorWithWhite:1.0 alpha:_cfg.welcomeAlpha]
    };
    __weak typeof(self) weakSelf = self;
    if (_cfg.staggeredTextEnabled) {
        // 逐字浮现：字自己带透明度，标签整体保持不透明
        _welcomeLabel.alpha = 1;
        NSTimeInterval step = 0.05;
        NSTimeInterval fade = 0.3;
        NSTimeInterval total = delay + step * (NSTimeInterval)_cfg.welcomeText.length + fade;
        [self revealCharactersInLabel:_welcomeLabel text:_cfg.welcomeText attributes:attributes
                                 step:step fade:fade delay:delay];
        [UIView animateWithDuration:_cfg.welcomeFadeOut delay:total + _cfg.welcomeHold
                            options:UIViewAnimationOptionCurveEaseIn animations:^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) { return; }
            self->_welcomeLabel.alpha = 0;
        } completion:nil];
    } else {
        [UIView animateWithDuration:_cfg.welcomeFadeIn delay:delay options:UIViewAnimationOptionCurveEaseOut animations:^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) { return; }
            self->_welcomeLabel.alpha = 1;   // 透明度已经在文字颜色里
        } completion:^(BOOL finished) {
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) { return; }
            [UIView animateWithDuration:self->_cfg.welcomeFadeOut delay:self->_cfg.welcomeHold
                                options:UIViewAnimationOptionCurveEaseIn animations:^{
                self->_welcomeLabel.alpha = 0;
            } completion:nil];
        }];
    }
}

/// 逐字浮现（遮罩扫光实现）：完整 attributed string 只建一次，加一道黑→白→黑软边渐变遮罩，
/// 一次 CABasicAnimation 把白边从左扫到右；零 dispatch_after、零 attributed string 重建。
/// 方法签名保留，调用点不改。step 折算为扫描速度（错开节奏），fade 为扫光软边时长。
- (void)revealCharactersInLabel:(UILabel *)label
                           text:(NSString *)text
                     attributes:(NSDictionary<NSAttributedStringKey, id> *)attributes
                           step:(NSTimeInterval)step
                           fade:(NSTimeInterval)fade
                          delay:(NSTimeInterval)delay {
    NSUInteger count = text.length;
    if (count == 0) { return; }

    NSMutableDictionary *base = [NSMutableDictionary dictionaryWithDictionary:@{
        NSFontAttributeName: label.font ?: [UIFont systemFontOfSize:14],
        NSForegroundColorAttributeName: label.textColor ?: [_cfg.clnWarmWhite colorWithAlphaComponent:0.98]
    }];
    if (attributes) { [base addEntriesFromDictionary:attributes]; }
    // R39：保存布局给的槽位；sizeToFit 后按槽位中心重新摆放，避免文字缩到胶囊左上角甚至跑出可视区。
    CGRect slot = label.frame;
    label.attributedText = [[NSAttributedString alloc] initWithString:text attributes:base];
    [label sizeToFit];
    if (slot.size.width > 1.0 && slot.size.height > 1.0) {
        label.center = CGPointMake(CGRectGetMidX(slot), CGRectGetMidY(slot));
    }
    CGRect bounds = label.bounds;
    if (bounds.size.width <= 0 || bounds.size.height <= 0) { return; }

    // 软边遮罩：黑(透明)→白(不透明)→黑，白边宽约 40%
    CAGradientLayer *mask = [CAGradientLayer layer];
    mask.frame = bounds;
    mask.startPoint = CGPointMake(0, 0.5);
    mask.endPoint = CGPointMake(1, 0.5);
    mask.colors = @[
        (id)UIColor.blackColor.CGColor,
        (id)UIColor.whiteColor.CGColor,
        (id)UIColor.blackColor.CGColor
    ];
    mask.locations = @[@0, @0.5, @1];
    label.layer.mask = mask;

    CGFloat width = bounds.size.width;
    CGFloat band = 0.4;
    // 总时长：错开节奏 × 字数 + 软边淡入；与原观感一致
    NSTimeInterval duration = MAX(fade + step * (NSTimeInterval)count, 0.25);

    CABasicAnimation *sweep = [CABasicAnimation animationWithKeyPath:@"transform.translation.x"];
    sweep.fromValue = @(-width * band);
    sweep.toValue = @(width * band);
    sweep.duration = duration;
    sweep.beginTime = CACurrentMediaTime() + delay;
    sweep.fillMode = kCAFillModeBackwards;
    sweep.timingFunction = [CAMediaTimingFunction functionWithControlPoints:0.333 :1.0 :0.68 :1.0];

    [CATransaction begin];
    [CATransaction setCompletionBlock:^{
        label.layer.mask = nil;
    }];
    [mask addAnimation:sweep forKey:@"clnTextSweep"];
    [CATransaction commit];
}

- (void)startHalo {
    if (!_cfg.capsuleHaloEnabled || _haloStarted) { return; }
    _haloStarted = YES;
    _haloLayer.hidden = NO;
    _haloLayer.opacity = 0.5;
    CABasicAnimation *animation = [CABasicAnimation animationWithKeyPath:@"opacity"];
    animation.fromValue = @0.45;
    animation.toValue = @1.0;
    animation.duration = 3.2;
    animation.autoreverses = YES;
    animation.repeatCount = HUGE_VALF;
    animation.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    [_haloLayer addAnimation:animation forKey:@"breathing"];
}

#pragma mark - R32 加载段呼吸 / 对焦插值

/// 加载失焦段：大字标轻微呼吸浮动。标量振幅 + CA 重复动画，热路径不分配对象。
- (void)startLoadingBreath {
    if (_breathingStarted || !_cfg.loadBreathEnabled || !_wordmarkBig) { return; }
    _breathingStarted = YES;
    CALayer *layer = _wordmarkBig.layer;
    NSTimeInterval period = MAX(_cfg.loadBreathPeriod, 3.0);
    CGFloat scaleAmp = MAX(_cfg.loadBreathScaleAmplitude, 0.0);
    CGFloat alphaAmp = MIN(MAX(_cfg.loadBreathAlphaAmplitude, 0.0), 0.1);

    CABasicAnimation *scale = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
    scale.fromValue = @(1.0 - scaleAmp);
    scale.toValue = @(1.0 + scaleAmp);
    scale.duration = period;
    scale.autoreverses = YES;
    scale.repeatCount = HUGE_VALF;
    scale.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    [layer addAnimation:scale forKey:@"clnBreathScale"];

    CABasicAnimation *alpha = [CABasicAnimation animationWithKeyPath:@"opacity"];
    alpha.fromValue = @(1.0 - alphaAmp);
    alpha.toValue = @1.0;
    alpha.duration = period;
    alpha.autoreverses = YES;
    alpha.repeatCount = HUGE_VALF;
    alpha.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    [layer addAnimation:alpha forKey:@"clnBreathAlpha"];
}

- (void)stopLoadingBreath {
    if (!_breathingStarted) { return; }
    _breathingStarted = NO;
    [_wordmarkBig.layer removeAnimationForKey:@"clnBreathScale"];
    [_wordmarkBig.layer removeAnimationForKey:@"clnBreathAlpha"];
}

/// 先快后慢（easeOutCubic）多关键帧透明度插值：values/keyTimes 为标量数组，不在每帧分配对象。
- (void)fadeLayer:(CALayer *)layer
          opacities:(NSArray<NSNumber *> *)opacities
           keyTimes:(NSArray<NSNumber *> *)keyTimes
           duration:(NSTimeInterval)duration {
    CAKeyframeAnimation *anim = [CAKeyframeAnimation animationWithKeyPath:@"opacity"];
    anim.values = opacities;
    anim.keyTimes = keyTimes;
    anim.duration = duration;
    anim.fillMode = kCAFillModeForwards;
    // easeOutCubic 控制点：(0.33, 1, 0.68, 1)，先快后慢
    anim.timingFunction = [CAMediaTimingFunction functionWithControlPoints:0.33 :1.0 :0.68 :1.0];
    [layer addAnimation:anim forKey:@"clnFocusOpacity"];
}

#pragma mark - 诊断浮层 / 掉帧探针

- (void)refreshDiag {
    if (!_diagLabel) { return; }
    NSInteger win = [self clnLaunchWindowCount];
    NSString *ph = [NSString stringWithFormat:@"%ld", (long)_phase];
    NSString *cap = _capsule.userInteractionEnabled ? @"1" : @"0";
    NSString *hit = _lastHitClass ?: @"-";
    NSString *exit = _exitReason ?: @"none";
    _diagLabel.text = [NSString stringWithFormat:@"ph=%@ cap=%@ win=%ld hit=%@ exit=%@ drop=%ld",
                       ph, cap, (long)win, hit, exit, (long)_dropFrames];
}

- (NSInteger)clnLaunchWindowCount {
    NSInteger n = 0;
    for (UIWindow *w in UIApplication.sharedApplication.windows) {
        if ([NSStringFromClass([w class]) isEqualToString:@"CLNLaunchWindow"]) { n++; }
    }
    return n;
}

- (void)startDropProbe {
    if (!_cfg.clnDiagnosticOverlayEnabled || _dropLink) { return; }
    _dropCounting = YES;
    _dropFrames = 0;
    _lastFrameTime = 0;
    _dropLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(dropFrameTick:)];
    [_dropLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    NSTimeInterval total = _cfg.wordmarkFlyDuration + _cfg.capsuleMorphDuration + 0.3;
    NSInteger token = _teardownToken;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(total * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || token != self->_teardownToken) { return; }
        [self stopDropProbe];
    });
}

- (void)dropFrameTick:(CADisplayLink *)link {
    NSTimeInterval t = link.timestamp;
    if (_lastFrameTime > 0) {
        NSTimeInterval gap = t - _lastFrameTime;
        if (gap > _cfg.clnDropFrameInterval) {
            _dropFrames += 1;
            [self refreshDiag];
        }
    }
    _lastFrameTime = t;
}

- (void)stopDropProbe {
    _dropCounting = NO;
    [_dropLink invalidate];
    _dropLink = nil;
    [self refreshDiag];
}

#pragma mark - 点击启动

- (void)capsuleTouchDown {
    if (_phase != CLNPhaseVideo) { return; }
    [_lightHaptic impactOccurred];
    [self setPressed:YES];
}

- (void)capsuleTouchUp {
    if (_phase != CLNPhaseVideo) { return; }
    [self setPressed:NO];
}

- (void)setPressed:(BOOL)pressed {
    // 按压态只缩视觉 transform；命中区由 pointInside 外扩 16pt 保住，缩放不缩小热区。
    CGFloat scale = pressed ? _cfg.clnPressScale : 1.0;
    [UIView animateWithDuration:_cfg.clnPressDuration delay:0
         options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionCurveEaseOut animations:^{
        self->_capsule.transform = CGAffineTransformMakeScale(scale, scale);
    } completion:nil];
}

#pragma mark - 兜底放行与命中判定

/// 视频页停留超阈值后，把兜底手势打开：此时点屏幕任意位置都算「启动游戏」，
/// 保证胶囊万一没点中也绝不会卡死在启动页。
- (void)armFallbackTap {
    _fallbackArmed = NO;
    NSInteger token = ++_teardownToken;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(_cfg.videoFallbackTapDelay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        typeof(self) self = weakSelf;
        if (!self || token != self->_teardownToken) { return; }
        if (self->_phase != CLNPhaseVideo) { return; }
        self->_fallbackArmed = YES;
        CLNLog(@"兜底已武装：任意位置点击放行（%.1fs）", self->_cfg.videoFallbackTapDelay);
    });
}

- (void)fallbackTapped {
    // R73：彻底关闭任意点屏幕启动（只有胶囊按钮 capsuleTapped 是唯一入口）。
    return;
    if (_mediaPanel != nil || _pickerWindow != nil) { return; }
    if (_phase != CLNPhaseVideo || !_fallbackArmed) { return; }
    _exitReason = @"兜底";
    [self refreshDiag];
    [self capsuleTapped];
}

/// 全屏兜底控件第二通道：记录命中类名，守卫仍走 fallbackTapped（相位/兜底武装）。
- (void)fallbackControlTapped {
    _lastHitClass = NSStringFromClass([UIControl class]);
    [self refreshDiag];
    [self fallbackTapped];
}

/// 窗口级兜底 tap 入口（presenter 调用）：相位/兜底守卫在 fallbackTapped 内。
- (void)handleFallbackTap {
    [self fallbackTapped];
}

/// 窗口命中判定：只在视频页、且点中胶囊外扩热区（或兜底已解除拦截）时收触控；
/// 其余位置返回 NO，窗口 hitTest 返回 nil，触控穿透到下层游戏窗口。
- (BOOL)clnShouldHandleTouchAtPoint:(CGPoint)point {
    if (_phase != CLNPhaseVideo) { return NO; }
    if (_fallbackArmed) { return YES; }
    CGRect hot = CGRectInset(_capsule.frame, -16.0, -16.0);
    BOOL inside = CGRectContainsPoint(hot, point);
    return inside;
}

#pragma mark - R57 启动视频/声音设置（齿轮按钮 + 液态玻璃面板）

- (void)startCustomAudioIfNeeded {
    [self stopCustomAudio];
    if (_customAudioPath.length == 0) return;
    NSURL *u = [NSURL fileURLWithPath:_customAudioPath];
    NSError *err = nil;
    AVAudioPlayer *pl = [[AVAudioPlayer alloc] initWithContentsOfURL:u error:&err];
    if (!pl) { CLNLog(@"自定义启动声音失败：%@", err.localizedDescription); return; }
    pl.volume = 0.40f; // R73：自定义启动声音同样固定 40，不可调
    pl.numberOfLoops = 0;
    if ([pl prepareToPlay]) { _customAudioPlayer = pl; [pl play]; }
}

- (void)fadeOutCustomAudioAndStop:(NSTimeInterval)duration {
    AVAudioPlayer *pl = _customAudioPlayer;
    if (!pl) return;
    _customAudioPlayer = nil;
    CGFloat v0 = pl.volume;
    __weak typeof(self) ws = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        const int steps = 16;
        for (int i = 1; i <= steps; i++) {
            pl.volume = v0 * (1.0f - (float)i / (float)steps);
            [NSThread sleepForTimeInterval:duration / (double)steps];
        }
        [pl stop];
        (void)ws;
    });
}

- (void)stopCustomAudio {
    [_customAudioPlayer stop];
    _customAudioPlayer = nil;
}

- (void)layoutClientVANButton {
    if (!_clientVANButton) return;
    CGRect f = _mediaSettingsButton.frame;
    if (f.size.height <= 0) return;
    _clientVANButton.frame = CGRectMake(CGRectGetMaxX(f) + 14.0, f.origin.y, f.size.height, f.size.height);
    _clientVANButton.cornerRadius = _frames.mediaSettingsRadius;
    CGFloat gi = _clientVANButton.bounds.size.height * 0.27;
    _clientVANIcon.frame = CGRectInset(_clientVANButton.bounds, gi, gi);
}
- (void)clientVANTapped {
    CalenorClientVANViewController *vc = [CalenorClientVANViewController new];
    vc.modalPresentationStyle = UIModalPresentationOverFullScreen;
    vc.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    [self presentViewController:vc animated:YES completion:nil];
}
- (void)mediaSettingsTapped {
    if (_phase != CLNPhaseVideo || _mediaPanel) return;
    [self showMediaPanel];
}

- (NSInteger)storedVideoChoice {
    NSInteger choice = 1;
    id stored = [NSUserDefaults.standardUserDefaults objectForKey:kCLNMediaVideoChoiceKey];
    if (stored != nil) choice = [stored integerValue];
    if (choice < 0 || choice > 3) choice = 1;
    return choice;
}

// R71：按用户要求不再显示任何注释小字（副标题/滑动提示/参数说明/状态行全删）；
// 选择结果只靠封面高亮描边 + 页码点表达。
- (void)refreshMediaStatus {
    [self updateCarouselSelectionVisual];
}

- (void)updateCarouselSelectionVisual {
    if (!_mediaScrollView) return;
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    NSString *vp = [ud stringForKey:kCLNMediaVideoPathKey];
    BOOL custom = vp.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:vp];
    NSInteger sel = custom ? -1 : [self storedVideoChoice] - 1;
    for (NSInteger i = 0; i < 3; i++) {
        UIImageView *iv = (UIImageView *)[_mediaScrollView viewWithTag:7200 + i];
        if (![iv isKindOfClass:[UIImageView class]]) continue;
        BOOL on = (i == sel);
        if (iv.layer.borderWidth != (on ? 3.0 : 0.0)) {
            [CATransaction begin];
            [CATransaction setAnimationDuration:0.22];
            [CATransaction setAnimationTimingFunction:[CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut]];
            iv.layer.borderWidth = on ? 3.0 : 0.0;
            iv.layer.borderColor = on ? [UIColor colorWithWhite:1.0 alpha:0.95].CGColor : UIColor.clearColor.CGColor;
            [CATransaction commit];
        }
        if (on) {
            iv.transform = CGAffineTransformMakeScale(1.035, 1.035);
            [UIView animateWithDuration:0.42 delay:0 usingSpringWithDamping:0.72 initialSpringVelocity:0.5 options:UIViewAnimationOptionAllowUserInteraction animations:^{
                iv.transform = CGAffineTransformIdentity;
            } completion:nil];
        }
    }
}

- (void)applyCarouselSelection {
    if (!_mediaScrollView || _mediaPageW <= 0) return;
    NSInteger page = (NSInteger)llround(_mediaScrollView.contentOffset.x / _mediaPageW);
    page = MAX(0, MIN(2, page));
    if (_mediaPageControl) _mediaPageControl.currentPage = page;
    [self selectBuiltinChoice:page + 1 announce:YES];
}

- (void)selectBuiltinChoice:(NSInteger)choice announce:(BOOL)announce {
    (void)announce;
    if (choice < 1 || choice > 3) choice = 1;
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    NSString *old = [ud stringForKey:kCLNMediaVideoPathKey];
    if (old.length) [[NSFileManager defaultManager] removeItemAtPath:old error:NULL];
    [ud removeObjectForKey:kCLNMediaVideoPathKey];
    [ud removeObjectForKey:kCLNMediaVideoNameKey];
    [ud setInteger:choice forKey:kCLNMediaVideoChoiceKey];
    [ud synchronize];
    [self updateCarouselSelectionVisual];
}

- (void)mediaPageChanged:(UIPageControl *)pc {
    if (!_mediaScrollView || _mediaPageW <= 0) return;
    CGPoint off = CGPointMake(pc.currentPage * _mediaPageW, 0);
    [_mediaScrollView setContentOffset:off animated:YES];
    [self selectBuiltinChoice:pc.currentPage + 1 announce:YES];
}

- (void)carouselDidSettle {
    [self applyCarouselSelection];
}

- (void)scrollViewDidScroll:(UIScrollView *)scrollView {
    if (scrollView != _mediaScrollView || _mediaPageW <= 0) return;
    NSInteger page = (NSInteger)llround(scrollView.contentOffset.x / _mediaPageW);
    page = MAX(0, MIN(2, page));
    if (_mediaPageControl && _mediaPageControl.currentPage != page) _mediaPageControl.currentPage = page;
}

- (void)scrollViewDidEndDecelerating:(UIScrollView *)scrollView {
    if (scrollView == _mediaScrollView) [self carouselDidSettle];
}

- (void)scrollViewDidEndDragging:(UIScrollView *)scrollView willDecelerate:(BOOL)decelerate {
    if (scrollView == _mediaScrollView && !decelerate) [self carouselDidSettle];
}

// R71：封面预览优先用内嵌的编译期首帧 JPG（CLNResourceData → __prev1/2/3 段），解码即得、永不空白；
// 取不到才回退 AVAssetImageGenerator（强持有 generator 直到回调，防止提前释放导致永远不出图）。
- (void)loadThumbForChoice:(NSInteger)choice imageView:(UIImageView *)iv {
    if (!iv || choice < 1 || choice > 3) return;
    NSNumber *key = @(choice);
    if (!_mediaThumbCache) _mediaThumbCache = [NSMutableDictionary dictionary];
    UIImage *cached = _mediaThumbCache[key];
    if (cached) { iv.image = cached; return; }
    NSData *previewData = CLNResourceData([NSString stringWithFormat:@"launch_%02ld_preview", (long)choice], @"jpg");
    if (previewData.length > 0) {
        UIImage *img = [UIImage imageWithData:previewData];
        if (img) {
            _mediaThumbCache[key] = img;
            iv.image = img;
            return;
        }
    }
    static NSMutableSet *sThumbGenerators = nil;
    if (!sThumbGenerators) sThumbGenerators = [NSMutableSet set];
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            NSURL *url = CLNVideoFileURL([NSString stringWithFormat:@"launch_%02ld", (long)choice], @"mp4");
            if (!url) return;
            AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
            AVAssetImageGenerator *gen = [[AVAssetImageGenerator alloc] initWithAsset:asset];
            gen.appliesPreferredTrackTransform = YES;
            gen.maximumSize = CGSizeMake(960.0, 960.0);
            gen.requestedTimeToleranceBefore = CMTimeMakeWithSeconds(0.5, 600);
            gen.requestedTimeToleranceAfter = CMTimeMakeWithSeconds(0.5, 600);
            dispatch_async(dispatch_get_main_queue(), ^{ [sThumbGenerators addObject:gen]; });
            CMTime t = CMTimeMakeWithSeconds(1.0, 600);
            void (^deliver)(CGImageRef) = ^(CGImageRef image) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [sThumbGenerators removeObject:gen];
                    if (!image) return;
                    UIImage *ui = [UIImage imageWithCGImage:image];
                    __strong typeof(weakSelf) self2 = weakSelf;
                    if (!self2 || !self2->_mediaPanel) return;
                    self2->_mediaThumbCache[key] = ui;
                    iv.image = ui;
                });
            };
            if (@available(iOS 16.0, *)) {
                [gen generateCGImageAsynchronouslyForTime:t completionHandler:^(CGImageRef image, CMTime actualTime, NSError *error) {
                    (void)actualTime; (void)error;
                    deliver(image);
                }];
            } else {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
                CGImageRef img = [gen copyCGImageAtTime:t actualTime:NULL error:NULL];
#pragma clang diagnostic pop
                deliver(img);
                if (img) CGImageRelease(img);
            }
        }
    });
}

- (void)showMediaPanel {
    if (_mediaPanel) return;
    UIView *panel = [[UIView alloc] initWithFrame:self.view.bounds];
    panel.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    panel.backgroundColor = UIColor.clearColor;
    panel.userInteractionEnabled = YES;

    UIControl *dim = [[UIControl alloc] initWithFrame:panel.bounds];
    dim.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    dim.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.10];
    [dim addTarget:self action:@selector(closeMediaPanel) forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:dim];

    CGFloat W = MIN(540.0, CGRectGetWidth(panel.bounds) - 40.0);
    CGFloat H = 432.0;
    CGRect cardRect = CGRectMake((CGRectGetWidth(panel.bounds) - W) * 0.5,
                                 (CGRectGetHeight(panel.bounds) - H) * 0.5 + 4.0, W, H);
    CLNGlassView *card = [[CLNGlassView alloc] initWithFrame:cardRect];
    card.tintAlpha = 0.0;
    card.userInteractionEnabled = YES;
    card.cornerRadius = 28.0;
    card.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin | UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin;
    _mediaCard = card;

    // 极薄冷纱只托白字，不压暗封面
    UIView *veil = [[UIView alloc] initWithFrame:card.bounds];
    veil.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    veil.userInteractionEnabled = NO;
    veil.backgroundColor = [UIColor colorWithRed:0.10 green:0.12 blue:0.22 alpha:0.08];
    veil.layer.cornerRadius = 28.0;
    veil.layer.cornerCurve = kCACornerCurveContinuous;
    veil.layer.masksToBounds = YES;
    [card addSubview:veil];

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(24, 20, W - 48, 26)];
    title.text = @"启动画面与声音";
    title.font = [UIFont systemFontOfSize:20 weight:UIFontWeightSemibold];
    title.textColor = [UIColor colorWithWhite:1.0 alpha:0.97];
    [card addSubview:title];

    // 纯封面横向轮播：左右滑动即选；唯一文字只有标题与按钮
    CGFloat carX = 20.0, carY = 58.0, carW = W - 40.0, carH = 214.0;
    UIScrollView *sv = [[UIScrollView alloc] initWithFrame:CGRectMake(carX, carY, carW, carH)];
    sv.pagingEnabled = YES;
    sv.showsHorizontalScrollIndicator = NO;
    sv.showsVerticalScrollIndicator = NO;
    sv.alwaysBounceHorizontal = YES;
    sv.decelerationRate = UIScrollViewDecelerationRateFast;
    sv.clipsToBounds = YES;
    sv.layer.cornerRadius = 18.0;
    sv.layer.cornerCurve = kCACornerCurveContinuous;
    sv.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.18];
    sv.delegate = self;
    _mediaScrollView = sv;
    _mediaPageW = carW;
    _mediaThumbCache = [NSMutableDictionary dictionary];

    for (NSInteger i = 0; i < 3; i++) {
        UIView *page = [[UIView alloc] initWithFrame:CGRectMake(i * carW, 0, carW, carH)];
        page.backgroundColor = UIColor.clearColor;
        UIImageView *iv = [[UIImageView alloc] initWithFrame:page.bounds];
        iv.tag = 7200 + i;
        iv.contentMode = UIViewContentModeScaleAspectFill;
        iv.clipsToBounds = YES;
        iv.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
        iv.layer.cornerRadius = 18.0;
        iv.layer.cornerCurve = kCACornerCurveContinuous;
        [page addSubview:iv];
        [sv addSubview:page];
        [self loadThumbForChoice:i + 1 imageView:iv];
    }
    sv.contentSize = CGSizeMake(carW * 3.0, carH);
    [card addSubview:sv];

    UIPageControl *pc = [[UIPageControl alloc] initWithFrame:CGRectMake(carX, carY + carH + 2.0, carW, 20.0)];
    pc.numberOfPages = 3;
    pc.currentPageIndicatorTintColor = [UIColor colorWithWhite:1.0 alpha:0.95];
    pc.pageIndicatorTintColor = [UIColor colorWithWhite:1.0 alpha:0.32];
    pc.currentPage = [self storedVideoChoice] - 1;
    [pc addTarget:self action:@selector(mediaPageChanged:) forControlEvents:UIControlEventValueChanged];
    _mediaPageControl = pc;
    [card addSubview:pc];

    _mediaStatusLabel = nil;

    NSArray<NSString *> *titles = @[@"选择本地视频", @"选择本地声音", @"恢复默认", @"完成"];
    NSArray<NSString *> *sels = @[@"pickVideo:", @"pickAudio:", @"resetMedia:", @"mediaDoneTapped"];
    CGFloat bw = (W - 48.0 - 10.0) * 0.5;
    for (NSInteger i = 0; i < titles.count; i++) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
        NSInteger row = i / 2, col = i % 2;
        b.frame = CGRectMake(24 + col * (bw + 10.0), 310.0 + row * 50.0, bw, 42.0);
        b.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        b.layer.cornerRadius = 12.0;
        b.layer.cornerCurve = kCACornerCurveContinuous;
        BOOL primary = (i == 3);
        b.backgroundColor = primary ? [UIColor colorWithRed:0.66 green:0.76 blue:1.0 alpha:0.40]
                                    : [UIColor colorWithWhite:1.0 alpha:(i == 2 ? 0.10 : 0.15)];
        b.layer.borderWidth = primary ? 1.0 : 0.7;
        b.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:(primary ? 0.70 : 0.26)].CGColor;
        [b setTitle:titles[i] forState:UIControlStateNormal];
        [b setTitleColor:[UIColor colorWithWhite:1.0 alpha:0.96] forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont systemFontOfSize:14.0 weight:(primary ? UIFontWeightSemibold : UIFontWeightMedium)];
        [b addTarget:self action:NSSelectorFromString(sels[i]) forControlEvents:UIControlEventTouchUpInside];
        [card addSubview:b];
    }

    [panel addSubview:card];
    [self.view addSubview:panel];
    _mediaPanel = panel;
    [self refreshMediaStatus];
    CGFloat initX = MAX(0, MIN(2, [self storedVideoChoice] - 1)) * carW;
    sv.contentOffset = CGPointMake(initX, 0);
    [self animateMediaPanelIn];
}

// R79：点「完成」→ 收合弹窗 + 浮现小字「大退重新进入后生效」，寿命 2.8 秒后淡出。
- (void)mediaDoneTapped {
    [self closeMediaPanel];
    [self showMediaAppliedToast];
}

- (void)showMediaAppliedToast {
    [_mediaToastLabel removeFromSuperview];
    _mediaToastLabel = nil;
    NSString *text = @"大退重新进入后生效";
    UIFont *font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightMedium];
    CGSize ts = [text sizeWithAttributes:@{ NSFontAttributeName: font }];
    CGFloat w = ts.width + 34.0, h = 34.0;
    UILabel *lb = [[UILabel alloc] initWithFrame:CGRectMake((self.view.bounds.size.width - w) * 0.5,
                                                            self.view.bounds.size.height * 0.72, w, h)];
    lb.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin;
    lb.text = text;
    lb.font = font;
    lb.textAlignment = NSTextAlignmentCenter;
    lb.textColor = [UIColor colorWithWhite:1.0 alpha:0.96];
    lb.backgroundColor = [UIColor colorWithRed:0.10 green:0.12 blue:0.20 alpha:0.62];
    lb.layer.cornerRadius = h * 0.5;
    lb.layer.cornerCurve = kCACornerCurveContinuous;
    lb.layer.masksToBounds = YES;
    lb.layer.borderWidth = 0.8;
    lb.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.28].CGColor;
    lb.alpha = 0.0;
    lb.transform = CGAffineTransformMakeScale(0.90, 0.90);
    [self.view addSubview:lb];
    _mediaToastLabel = lb;
    [UIView animateWithDuration:0.16 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
        lb.alpha = 1.0;
        lb.transform = CGAffineTransformIdentity;
    } completion:nil];
    __weak typeof(self) ws = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(ws) s2 = ws;
        if (!s2 || s2->_mediaToastLabel != lb) return;
        [UIView animateWithDuration:0.26 animations:^{ lb.alpha = 0.0; } completion:^(__unused BOOL done) {
            [lb removeFromSuperview];
            if (s2->_mediaToastLabel == lb) s2->_mediaToastLabel = nil;
        }];
    });
}

- (void)destroyMediaPanelImmediately {
    _mediaPanelClosing = NO;
    _mediaScrollView.delegate = nil;
    _mediaScrollView = nil;
    _mediaPageControl = nil;
    _mediaCard = nil;
    _mediaThumbCache = nil;
    _mediaStatusLabel = nil;
    [_mediaPanel removeFromSuperview];
    _mediaPanel = nil;
}

- (void)closeMediaPanel {
    if (!_mediaPanel) return;
    // R74：用户点完成/遮罩时走丝滑收合；退场/拆控制器/非视频页直接立刻清理。
    if (_mediaPanelClosing || _phase != CLNPhaseVideo || self.view.window == nil) {
        [self destroyMediaPanelImmediately];
        return;
    }
    _mediaPanelClosing = YES;
    UIView *panel = _mediaPanel;
    UIView *card = _mediaCard;
    UIControl *dim = nil;
    for (UIView *v in panel.subviews) { if ([v isKindOfClass:[UIControl class]]) { dim = (UIControl *)v; break; } }
    [UIView animateWithDuration:0.24 delay:0 options:UIViewAnimationOptionCurveEaseIn | UIViewAnimationOptionBeginFromCurrentState animations:^{
        card.transform = CGAffineTransformMakeScale(0.90, 0.90);
        card.alpha = 0.0;
        dim.alpha = 0.0;
    } completion:^(__unused BOOL finished) {
        [self destroyMediaPanelImmediately];
    }];
}

// R74：液态弹窗入场——玻璃卡片从 0.86 倍带阻尼弹到 1.0（轻微过冲→回落），
// 同时上浮 26pt、淡入、遮罩柔化，轮播/按钮延迟 70ms 错峰跟上，整体 0.52s 丝滑不拖沓。
- (void)animateMediaPanelIn {
    UIView *card = _mediaCard;
    if (!card) return;
    UIControl *dim = nil;
    for (UIView *v in _mediaPanel.subviews) { if ([v isKindOfClass:[UIControl class]]) { dim = (UIControl *)v; break; } }
    dim.alpha = 0.0;
    card.alpha = 0.0;
    card.transform = CGAffineTransformMakeScale(0.86, 0.86);
    card.center = CGPointMake(card.center.x, card.center.y + 26.0);
    UIViewPropertyAnimator *spring = [[UIViewPropertyAnimator alloc] initWithDuration:0.52 dampingRatio:0.74 animations:^{
        card.alpha = 1.0;
        card.transform = CGAffineTransformIdentity;
        card.center = CGPointMake(card.center.x, card.center.y - 26.0);
        dim.alpha = 1.0;
    }];
    [spring startAnimation];
    for (UIView *v in card.subviews) {
        if (v.tag == 7200 || [v isKindOfClass:[UIScrollView class]] || [v isKindOfClass:[UIPageControl class]] || [v isKindOfClass:[UIButton class]]) {
            v.alpha = 0.0;
            v.transform = CGAffineTransformMakeTranslation(0, 10);
            [UIView animateWithDuration:0.32 delay:0.07 options:UIViewAnimationOptionCurveEaseOut animations:^{
                v.alpha = 1.0;
                v.transform = CGAffineTransformIdentity;
            } completion:nil];
        }
    }
}

- (void)pickVideo:(__unused UIButton *)sender {
    [self presentMediaPickerAudio:NO];
}

- (void)pickAudio:(__unused UIButton *)sender {
    [self presentMediaPickerAudio:YES];
}

- (void)restoreGameKeyWindowExcluding:(UIWindow *)excluded {
    // R64：选择器临时窗/启动窗都不是游戏主窗；拆掉后必须把 key 还给游戏窗，否则会触控失灵/进不去。
    for (UIWindow *w in UIApplication.sharedApplication.windows) {
        if (!w || w == excluded || w.hidden || !w.rootViewController) continue;
        NSString *cn = NSStringFromClass(w.class);
        if ([cn isEqualToString:@"CLNLaunchWindow"] || [cn isEqualToString:@"FloatingBallWindow"] ||
            [cn containsString:@"Calenor"]) continue;
        [w makeKeyWindow];
        break;
    }
}

- (void)hidePickerWindow {
    if (!_pickerWindow) return;
    UIWindow *pw = _pickerWindow;
    _pickerWindow = nil;
    pw.hidden = YES;
    pw.rootViewController = nil;
    [self restoreGameKeyWindowExcluding:pw];
}

- (void)presentMediaPickerAudio:(BOOL)audio {
    _pickingAudio = audio;
    UIDocumentPickerViewController *picker = nil;
    if (audio) {
        picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeAudio] asCopy:YES];
    } else {
        picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeMovie] asCopy:YES];
    }
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    // R61：CLNLaunchWindow 是 canBecomeKeyWindow=NO，直接从它 present 文件选择器可能不弹/不回调；
    // 改为创建一个专用于选择器的临时 key window（盖在启动窗之上），选完/取消即摘除。
    UIWindow *hostWin = self.view.window;
    UIWindowScene *scene = hostWin.windowScene;
    if (!scene) {
        for (UIScene *sc in UIApplication.sharedApplication.connectedScenes) {
            if ([sc isKindOfClass:[UIWindowScene class]]) { scene = (UIWindowScene *)sc; break; }
        }
    }
    [self hidePickerWindow];
    UIWindow *pw = scene ? [[UIWindow alloc] initWithWindowScene:scene]
                         : [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    pw.windowLevel = (hostWin ? hostWin.windowLevel : UIWindowLevelAlert) + 20.0;
    pw.backgroundColor = UIColor.clearColor;
    pw.rootViewController = [UIViewController new];
    pw.rootViewController.view.backgroundColor = UIColor.clearColor;
    _pickerWindow = pw;
    pw.hidden = NO;
    [pw makeKeyAndVisible];
    [pw.rootViewController presentViewController:picker animated:YES completion:nil];
    // 启动页 20s 强拆兜底若在选文件期间触发，先把 picker 窗收掉，避免僵尸窗口/卡按住输入。
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(19.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) self2 = weakSelf;
        if (!self2 || self2->_pickerWindow == nil) return;
        [self2 hidePickerWindow];
    });
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    (void)controller;
    NSURL *src = urls.firstObject;
    BOOL audio = _pickingAudio;
    _pickingAudio = NO;
    [self hidePickerWindow];
    if (!src) return;
    NSString *dir = [[CalenorConfig shared] configDir];
    NSString *disp = src.lastPathComponent.length ? src.lastPathComponent : (audio ? @"launch_audio" : @"launch_video");
    NSString *ext = src.pathExtension.length ? src.pathExtension : (audio ? @"m4a" : @"mov");
    NSString *name = audio ? [NSString stringWithFormat:@"launch_custom_audio.%@", ext]
                           : [NSString stringWithFormat:@"launch_custom_video.%@", ext];
    // R61：大文件复制挪后台，避免主线程同步拷贝 4K 视频触发 watchdog；选完先提示“正在保存”。
    if (_mediaStatusLabel) _mediaStatusLabel.text = [NSString stringWithFormat:@"正在保存启动%@…\n%@", audio ? @"声音" : @"视频", disp];
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            BOOL scoped = [src startAccessingSecurityScopedResource];
            NSFileManager *fm = NSFileManager.defaultManager;
            [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL];
            NSURL *dst = [NSURL fileURLWithPath:[dir stringByAppendingPathComponent:name]];
            if ([fm fileExistsAtPath:dst.path]) [fm removeItemAtURL:dst error:NULL];
            NSError *err = nil;
            BOOL ok = [fm copyItemAtURL:src toURL:dst error:&err];
            if (scoped) [src stopAccessingSecurityScopedResource];
            if (ok) {
                NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
                if (audio) {
                    [ud setObject:dst.path forKey:kCLNMediaAudioPathKey];
                    [ud setObject:disp forKey:kCLNMediaAudioNameKey];
                } else {
                    [ud setObject:dst.path forKey:kCLNMediaVideoPathKey];
                    [ud setObject:disp forKey:kCLNMediaVideoNameKey];
                }
                [ud synchronize];
                CLNLog(@"已保存自定义启动%@：%@（原文件复制，不压缩）", audio ? @"声音" : @"视频", dst.path);
            } else {
                CLNLog(@"保存自定义启动媒体失败：%@", err.localizedDescription);
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                __strong typeof(weakSelf) self2 = weakSelf;
                if (!self2) return;
                [self2 refreshMediaStatus];
                if (ok && self2->_mediaStatusLabel) {
                    self2->_mediaStatusLabel.text = [self2->_mediaStatusLabel.text stringByAppendingString:@"\n✓ 已保存，下次启动生效"];
                } else if (!ok && self2->_mediaStatusLabel) {
                    self2->_mediaStatusLabel.text = @"保存失败：文件无法复制，请换一个文件重试";
                }
            });
        }
    });
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
    (void)controller;
    _pickingAudio = NO;
    [self hidePickerWindow];
}

- (void)resetMedia:(__unused UIButton *)sender {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *key in @[kCLNMediaVideoPathKey, kCLNMediaAudioPathKey]) {
        NSString *p = [ud stringForKey:key];
        if (p.length) [fm removeItemAtPath:p error:NULL];
    }
    for (NSString *key in @[kCLNMediaVideoPathKey, kCLNMediaAudioPathKey, kCLNMediaVideoNameKey, kCLNMediaAudioNameKey]) {
        [ud removeObjectForKey:key];
    }
    [ud setInteger:1 forKey:kCLNMediaVideoChoiceKey];
    [ud synchronize];
    [self refreshMediaStatus];
    if (_mediaScrollView && _mediaPageW > 0) {
        [_mediaScrollView setContentOffset:CGPointZero animated:YES];
    }
    if (_mediaPageControl) _mediaPageControl.currentPage = 0;
    [self updateCarouselSelectionVisual];
}

/// 拆窗口前的清理：停播放器、断兜底手势/动画/挂起闭包；不触发 onFinish。
- (void)clnPrepareTeardown {
    [self hidePickerWindow];
    [self stopCustomAudio];
    [self closeMediaPanel];
    _teardownToken += 1;
    _fallbackArmed = NO;
    [self stopDropProbe];
    if (_assemblyMask) { _wordmarkBig.layer.mask = nil; _assemblyMask = nil; }
    for (CALayer *d in _dustLayers) { [d removeAllAnimations]; [d removeFromSuperlayer]; }
    [_dustLayers removeAllObjects];
    [_haloLayer removeAnimationForKey:@"breathing"];
    [_expandRing1 removeFromSuperlayer]; _expandRing1 = nil;
    [_expandRing2 removeFromSuperlayer]; _expandRing2 = nil;
    [_mediaToastLabel removeFromSuperview]; _mediaToastLabel = nil;
    _revealFrostView.hidden = YES;
    _revealFrostView.alpha = 0.0;
    [self stopLoadingBreath];
    [_videoView stop];
    [[NSUserDefaults standardUserDefaults] setBool:NO forKey:@"calenor_launch_active"];
    [[CalenorIslandHUD shared] setSuppressedByMenu:NO];
    if (_floatingBallHiddenByLaunch) {
        _floatingBallHiddenByLaunch = NO;
        if (_floatingBallWasVisible) {
            _floatingBallWasVisible = NO;
            CLNSetFloatingBallHidden(NO);
        }
    }
    // 启动页期间若悬浮球启动补显被拦下，退场时按用户偏好恢复显示
    if (![[CalenorConfig shared] boolForKey:@"fb_hidden" default:NO]) {
        CLNSetFloatingBallHidden(NO);
    }
    [self refreshDiag];
}

// R64：窗口级兜底点击忽略区域——启动游戏右侧设置齿轮 + 已打开的媒体浮窗。
- (BOOL)shouldIgnoreFallbackTapAtPoint:(CGPoint)point {
    return YES; // R73：无任意点兜底
    if (_mediaPanel != nil || _pickerWindow != nil) return YES;
    if (_mediaSettingsButton && !_mediaSettingsButton.hidden) {
        CGRect hot = CGRectInset(_mediaSettingsButton.frame, -12.0, -12.0);
        if (CGRectContainsPoint(hot, point)) return YES;
    }
    return NO;
}

- (void)capsuleTapped {
    CLNSafeRun(@"capsuleTapped", ^{ [self capsuleTappedUnsafe]; });
}

- (void)capsuleTappedUnsafe {
    if (_phase != CLNPhaseVideo) { return; }
    // R141：若还有未应用的客户端选择，点启动游戏时再兜底应用一次（选择时已应用则为 no-op）。
    @try {
        NSDictionary *vr = [[CalenorClientVANManager shared] applyPendingIfNeeded];
        if (vr[@"message"]) CLNLog(@"启动前 VAN 兜底：%@", vr[@"message"]);
    } @catch (__unused NSException *e) {}
    CLNLog(@"点击启动游戏（R136 确定性退场）");
    _exitReason = @"按钮";
    [self refreshDiag];
    _phase = CLNPhaseRevealing;
    _capsule.userInteractionEnabled = NO;
    [self stopDropProbe];
    [_softHaptic impactOccurred];
    [_haloLayer removeAnimationForKey:@"breathing"];
    _buttonSkin.hidden = YES;
    _mediaSettingsButton.hidden = YES;
    _mediaSettingsButton.userInteractionEnabled = NO;
    _clientVANButton.hidden = YES;
    _clientVANButton.userInteractionEnabled = NO;
    _titleLabel.alpha = 0;
    _welcomeLabel.alpha = 0;
    _haloLayer.opacity = 0;
    _wordmarkSmall.hidden = YES;
    _wordmarkSmall.alpha = 0;
    [_videoView fadeOutAndStop:0.55];
    [self fadeOutCustomAudioAndStop:0.55];

    // 全屏浅透毛玻璃：直接用静态全屏，不依赖胶囊 morph / 动画 completion。
    _capsule.hidden = YES;
    _revealFrostView.hidden = NO;
    _revealFrostView.alpha = 0.0;
    _revealFrostView.transform = CGAffineTransformIdentity;
    _revealFrostView.frame = self.view.bounds;
    _revealFrostView.center = CGPointMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds));
    _videoView.transform = CGAffineTransformIdentity;

    // 字标提前同步布局，显示时不再等系统玻璃/字形蒙版异步补图。
    _wordmarkBig.hidden = YES;
    _wordmarkBig.alpha = 0;
    _wordmarkBig.layer.mask = nil;
    _wordmarkBig.transform = CGAffineTransformMakeScale(0.96, 0.96);
    [_wordmarkBig setText:_cfg.wordmark font:[self wordmarkFontOfSize:_frames.wordmarkBigFontSize]];
    _wordmarkBig.frame = _frames.wordmarkBig;
    _wordmarkBig.center = CGPointMake(CGRectGetMidX(self.view.bounds), _wordmarkBig.center.y);
    [_wordmarkBig setNeedsLayout];
    [_wordmarkBig layoutIfNeeded];
    [_wordmarkBig.layer displayIfNeeded];

    NSInteger token = _teardownToken;
    __weak typeof(self) weakSelf = self;
    void (^guard)(void (^)(CLNLaunchController *)) = ^(void (^block)(CLNLaunchController *)) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || token != self->_teardownToken || self->_phase != CLNPhaseRevealing) { return; }
        block(self);
    };
    // t=0.02：毛玻璃铺开（只做淡入+轻微放大，不阻塞后续）
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.02 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        guard(^(CLNLaunchController *c) {
            c->_revealFrostView.alpha = 0.44;
            c->_revealFrostView.transform = CGAffineTransformMakeScale(1.02, 1.02);
            c->_videoView.transform = CGAffineTransformMakeScale(1.05, 1.05);
            [UIView animateWithDuration:0.32 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
                c->_revealFrostView.transform = CGAffineTransformIdentity;
            } completion:nil];
        });
    });
    // t=0.34：中央玻璃字标淡入
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.34 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        guard(^(CLNLaunchController *c) {
            c->_wordmarkBig.hidden = NO;
            c->_wordmarkBig.alpha = 0.0;
            c->_wordmarkBig.transform = CGAffineTransformMakeScale(0.96, 0.96);
            [UIView animateWithDuration:0.26 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
                c->_wordmarkBig.alpha = 1.0;
                c->_wordmarkBig.transform = CGAffineTransformIdentity;
            } completion:nil];
        });
    });
    // t=0.78：字标淡出
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.78 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        guard(^(CLNLaunchController *c) {
            [UIView animateWithDuration:0.24 delay:0 options:UIViewAnimationOptionCurveEaseIn animations:^{
                c->_wordmarkBig.alpha = 0.0;
                c->_revealFrostView.alpha = 0.0;
            } completion:nil];
        });
    });
    // t=1.08：无条件 finish，永远不依赖任何动画 completion。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.08 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        guard(^(CLNLaunchController *c) {
            c->_wordmarkBig.hidden = YES;
            [c finish];
        });
    });
    // 双保险：1.5s 再强制 finish（幂等）。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) self2 = weakSelf;
        if (!self2 || token != self2->_teardownToken) { return; }
        if (self2->_phase == CLNPhaseRevealing) { CLNLog(@"R136 退场兜底 finish"); [self2 finish]; }
    });
}

/// R71：铺开时的液态玻璃波前——两道错开的圆角玻璃环从胶囊位置扩散到全屏，白边+柔光，先强后淡。
- (void)startExpandGlassRings {
    [_expandRing1 removeFromSuperlayer];
    [_expandRing2 removeFromSuperlayer];
    CGRect full = CGRectInset(self.view.bounds, -60.0, -60.0);
    CGPoint startCenter = (_revealOriginCenter.x > 0.0 || _revealOriginCenter.y > 0.0)
        ? _revealOriginCenter : CGPointMake(CGRectGetMidX(_capsule.frame), CGRectGetMidY(_capsule.frame));
    CGPoint endCenter = CGPointMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds));
    CGFloat startScale = MAX(0.05, MIN(0.9, CGRectGetWidth(_capsule.bounds) / MAX(1.0, CGRectGetWidth(full))));
    CGFloat dur = _cfg.revealExpandDuration + 0.16;
    for (NSInteger i = 0; i < 2; i++) {
        CALayer *ring = [CALayer layer];
        ring.frame = full;
        ring.cornerRadius = 32.0;
        ring.cornerCurve = kCACornerCurveContinuous;
        ring.backgroundColor = UIColor.clearColor.CGColor;
        ring.borderColor = [UIColor colorWithWhite:1.0 alpha:(i == 0 ? 0.82 : 0.55)].CGColor;
        ring.borderWidth = (i == 0 ? 2.4 : 1.4);
        ring.shadowColor = [UIColor colorWithRed:0.82 green:0.88 blue:1.0 alpha:1.0].CGColor;
        ring.shadowOpacity = (i == 0 ? 0.65 : 0.35);
        ring.shadowRadius = (i == 0 ? 22.0 : 12.0);
        ring.shadowOffset = CGSizeZero;
        ring.position = startCenter;
        ring.transform = CATransform3DMakeScale(startScale, startScale, 1.0);
        ring.opacity = 0.0;
        [self.view.layer addSublayer:ring];
        if (i == 0) _expandRing1 = ring; else _expandRing2 = ring;

        CFTimeInterval delay = (i == 0 ? 0.04 : 0.18);
        CABasicAnimation *scale = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
        scale.fromValue = @(startScale);
        scale.toValue = @(1.06);
        CABasicAnimation *pos = [CABasicAnimation animationWithKeyPath:@"position"];
        pos.fromValue = [NSValue valueWithCGPoint:startCenter];
        pos.toValue = [NSValue valueWithCGPoint:endCenter];
        CAKeyframeAnimation *fade = [CAKeyframeAnimation animationWithKeyPath:@"opacity"];
        fade.values = @[@0.0, @(i == 0 ? 0.95 : 0.70), @0.0];
        fade.keyTimes = @[@0.0, @(i == 0 ? 0.32 : 0.42), @1.0];
        CAAnimationGroup *grp = [CAAnimationGroup animation];
        grp.animations = @[scale, pos, fade];
        grp.duration = dur;
        grp.beginTime = CACurrentMediaTime() + delay;
        grp.fillMode = kCAFillModeBackwards;
        grp.timingFunction = [CAMediaTimingFunction functionWithControlPoints:0.16 :0.84 :0.28 :1.0];
        [ring addAnimation:grp forKey:@"clnExpandRing"];
    }
}

/// 阶段 3 高潮：中央玻璃字标重现——淡入、轻扫高光、再缓缓放大淡出，像一场小小的开幕。
- (void)runExitWordmarkWithCompletion:(void (^_Nullable)(void))completion {
    if (!_wordmarkBig) { if (completion) { completion(); } return; }
    CALayer *layer = _wordmarkBig.layer;
    [layer removeAllAnimations];
    _wordmarkBig.alpha = 0;
    _wordmarkBig.hidden = NO;
    _wordmarkBig.transform = CGAffineTransformMakeScale(0.94, 0.94); // R93：简化收束开场，不做夸张缩放
    [_wordmarkBig setText:_cfg.wordmark font:[self wordmarkFontOfSize:_frames.wordmarkBigFontSize]];
    _wordmarkBig.frame = _frames.wordmarkBig;
    // R76：退场字标严格居中（按视图中心校正，消除视觉偏心）
    _wordmarkBig.center = CGPointMake(CGRectGetMidX(self.view.bounds), _wordmarkBig.center.y);
    NSInteger token = _teardownToken;
    __weak typeof(self) weakSelf = self;
    [UIView animateWithDuration:0.16 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) { return; }
        self->_wordmarkBig.alpha = 1.0;
        self->_wordmarkBig.transform = CGAffineTransformIdentity;
    } completion:^(BOOL finished) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || token != self->_teardownToken) { return; }
        if (self->_cfg.wordmarkSheenEnabled) { [self->_wordmarkBig playSheen]; }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.10 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self2 = weakSelf;
            if (!self2 || token != self2->_teardownToken) { return; }
            [UIView animateWithDuration:0.14 delay:0 options:UIViewAnimationOptionCurveEaseIn animations:^{
                self2->_wordmarkBig.alpha = 0.0;
                self2->_wordmarkBig.transform = CGAffineTransformMakeScale(1.03, 1.03);
            } completion:^(BOOL done) {
                __strong typeof(weakSelf) self3 = weakSelf;
                if (!self3 || token != self3->_teardownToken) { return; }
                self3->_wordmarkBig.hidden = YES;
                self3->_wordmarkBig.alpha = 1.0;
                self3->_wordmarkBig.transform = CGAffineTransformIdentity;
                if (completion) { completion(); }
            }];
        });
    }];
}

/// 阶段 3：触点涟漪——一圈极淡白环从触点扩散到屏宽 ＋ 按钮位置向外绽放柔光，opacity 0.34→0。
- (void)runRippleAtPoint:(CGPoint)point {
    if (!_rippleView) {
        _rippleView = [[UIView alloc] initWithFrame:self.view.bounds];
        _rippleView.userInteractionEnabled = NO;
        _rippleView.backgroundColor = UIColor.clearColor;
        [self.view addSubview:_rippleView];
    }
    _rippleView.hidden = NO;

    CGRect bounds = self.view.bounds;
    CGFloat maxR = MAX(bounds.size.width, bounds.size.height);
    // 1) 按钮位置的径向柔光：像玻璃被点亮的一瞬
    if (!_exitBloomLayer) {
        _exitBloomLayer = [CAGradientLayer layer];
        _exitBloomLayer.type = kCAGradientLayerRadial;
        _exitBloomLayer.colors = @[
            (id)[_cfg.clnWarmWhite colorWithAlphaComponent:0.58].CGColor,
            (id)[_cfg.clnWarmWhite colorWithAlphaComponent:0.18].CGColor,
            (id)[_cfg.clnWarmWhite colorWithAlphaComponent:0.0].CGColor
        ];
        _exitBloomLayer.locations = @[@0, @0.38, @1];
        [_rippleView.layer addSublayer:_exitBloomLayer];
    }
    _exitBloomLayer.hidden = NO;
    _exitBloomLayer.bounds = CGRectMake(0, 0, maxR * 2.2, maxR * 2.2);
    _exitBloomLayer.position = point;
    _exitBloomLayer.transform = CATransform3DMakeScale(0.04, 0.04, 1);
    _exitBloomLayer.opacity = 0;
    CABasicAnimation *bloomScale = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
    bloomScale.fromValue = @0.04;
    bloomScale.toValue = @1.0;
    CABasicAnimation *bloomFade = [CABasicAnimation animationWithKeyPath:@"opacity"];
    bloomFade.fromValue = @0.0;
    bloomFade.toValue = @1.0;
    bloomFade.duration = 0.35;
    bloomFade.autoreverses = YES;
    bloomFade.fillMode = kCAFillModeForwards;
    bloomFade.removedOnCompletion = NO;
    CAAnimationGroup *bloomGrp = [CAAnimationGroup animation];
    bloomGrp.animations = @[bloomScale, bloomFade];
    bloomGrp.duration = 0.95;
    bloomGrp.fillMode = kCAFillModeForwards;
    bloomGrp.removedOnCompletion = NO;
    bloomGrp.timingFunction = [CAMediaTimingFunction functionWithControlPoints:0.22 :1.0 :0.36 :1.0];
    [_exitBloomLayer addAnimation:bloomGrp forKey:@"clnExitBloom"];

    // 2) 两圈错开的涟漪环：主环亮、次环稍晚更淡，扩散到屏宽
    for (NSInteger k = 0; k < 2; k++) {
        CAShapeLayer *ring = [CAShapeLayer layer];
        ring.fillColor = nil;
        CGFloat peak = _cfg.clnRipplePeakAlpha * (k == 0 ? 1.0 : 0.55);
        ring.strokeColor = [_cfg.clnWarmWhite colorWithAlphaComponent:peak].CGColor;
        ring.lineWidth = (k == 0 ? 2.2 : 1.2);
        UIBezierPath *path = [UIBezierPath bezierPathWithArcCenter:point radius:maxR
                                                       startAngle:0 endAngle:(M_PI * 2) clockwise:YES];
        ring.path = path.CGPath;
        ring.transform = CATransform3DMakeScale(0.02, 0.02, 1);
        [_rippleView.layer addSublayer:ring];

        CABasicAnimation *scale = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
        scale.fromValue = @0.02;
        scale.toValue = @1.0;
        CABasicAnimation *fade = [CABasicAnimation animationWithKeyPath:@"opacity"];
        fade.fromValue = @(peak);
        fade.toValue = @0;

        CAAnimationGroup *group = [CAAnimationGroup animation];
        group.animations = @[scale, fade];
        group.duration = _cfg.clnRippleDuration * (k == 0 ? 1.0 : 1.18);
        group.beginTime = CACurrentMediaTime() + (k == 0 ? 0.0 : 0.10);
        group.fillMode = kCAFillModeBackwards;
        group.removedOnCompletion = NO;
        group.timingFunction = [CAMediaTimingFunction functionWithControlPoints:0.22 :1.0 :0.36 :1.0];

        [CATransaction begin];
        [CATransaction setCompletionBlock:^{ [ring removeFromSuperlayer]; }];
        [ring addAnimation:group forKey:@"clnRipple"];
        [CATransaction commit];
    }
}

/// 阶段 3：全屏 flash——亮度 +clnFlashBrightness，clnFlashDuration 秒内回 0；只一层。
- (void)runFlash {
    if (!_flashView) {
        _flashView = [[UIView alloc] initWithFrame:self.view.bounds];
        _flashView.userInteractionEnabled = NO;
        _flashView.backgroundColor = _cfg.clnWarmWhite;
        _flashView.alpha = 0;
        [self.view addSubview:_flashView];
    }
    _flashView.alpha = _cfg.clnFlashBrightness;
    [UIView animateWithDuration:_cfg.clnFlashDuration delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
        self->_flashView.alpha = 0;
    } completion:nil];
}

/// 铺开后的全屏淡白扫光：单次左→右横扫，峰值透明度受配置钳制（≤0.18）。
/// 仅图层动画，热路径不分配对象。
- (void)runRevealSweepWithCompletion:(void (^_Nullable)(void))completion {
    if (!_cfg.revealSweepEnabled) { if (completion) { completion(); } return; }

    if (!_sweepView) {
        _sweepView = [[UIView alloc] initWithFrame:self.view.bounds];
        _sweepView.userInteractionEnabled = NO;
        _sweepView.backgroundColor = UIColor.clearColor;
        CAGradientLayer *band = [CAGradientLayer layer];
        band.startPoint = CGPointMake(0, 0.5);
        band.endPoint = CGPointMake(1, 0.5);
        CGFloat peak = _cfg.revealSweepPeakAlpha;
        band.colors = @[
            (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:peak].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor
        ];
        band.locations = @[@0, @0.5, @1];
        [_sweepView.layer addSublayer:band];
        [self.view addSubview:_sweepView];
    }

    CGRect bounds = self.view.bounds;
    _sweepView.frame = bounds;
    CAGradientLayer *band = (CAGradientLayer *)_sweepView.layer.sublayers.firstObject;
    CGFloat bandWidth = bounds.size.width * 0.4;
    band.frame = CGRectMake(-bandWidth, 0, bandWidth, bounds.size.height);
    band.opacity = 0;

    CABasicAnimation *move = [CABasicAnimation animationWithKeyPath:@"transform.translation.x"];
    move.fromValue = @0;
    move.toValue = @(bounds.size.width + bandWidth);
    move.duration = MAX(_cfg.revealSweepDuration, 0.3);
    move.beginTime = CACurrentMediaTime() + _cfg.revealSweepDelay;
    move.fillMode = kCAFillModeBackwards;
    // easeOutQuint 控制点 (0.22, 1, 0.36, 1)
    move.timingFunction = [CAMediaTimingFunction functionWithControlPoints:0.22 :1.0 :0.36 :1.0];

    [CATransaction begin];
    [CATransaction setCompletionBlock:^{
        self->_sweepView.hidden = YES;
        if (completion) { completion(); }
    }];
    band.opacity = 1;
    [band addAnimation:move forKey:@"clnSweep"];
    [CATransaction commit];
}

/// 收场：玻璃铺满后，底下的画面换成原生登录页，玻璃再收回成加载条那条细线、拉长、淡出。
/// 整块玻璃从头到尾变形五次：细条 → 胶囊 → 整屏 → 细条 → 消失。
- (void)collapseToLine {
    NSTimeInterval hold = _cfg.revealHold;
    // UIView 默认 opaque，改成透明时必须一起关掉，否则可能渲染成黑屏而不是透出游戏画面
    self.view.opaque = NO;
    self.view.backgroundColor = UIColor.clearColor;

    __weak typeof(self) weakSelf = self;
    [UIView animateWithDuration:0.24 delay:hold options:UIViewAnimationOptionCurveEaseOut animations:^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) { return; }
        self->_videoView.alpha = 0;
        self->_backdropView.alpha = 0;
        self->_revealFrostView.alpha = 0;
        self->_midBlurView.alpha = 0;
        self->_focusView.alpha = 0;
        self->_wordmarkSmall.alpha = 0;
        self->_sweepView.hidden = YES;
    } completion:nil];

    // 收回细线同样只动 transform，不换 bounds
    CGRect bar = _frames.bar;
    CGFloat barScale = MIN(bar.size.height / MAX(CGRectGetHeight(_capsule.bounds), 1.0),
                           bar.size.width / MAX(CGRectGetWidth(_capsule.bounds), 1.0));
    CGPoint barCenter = CGPointMake(CGRectGetMidX(bar), CGRectGetMidY(bar));
    [_capsule setBackdropSuppressed:NO]; // R124：退场细线恢复胶囊玻璃
    _capsule.alpha = 0.0;
    [_capsule beginMorph];
    _capsule.glassStrength = 0.5;
    _capsule.tintAlpha = 0;

    [UIView animateWithDuration:_cfg.revealCollapseDuration delay:hold + 0.10
         usingSpringWithDamping:0.90 initialSpringVelocity:0.45
                        options:UIViewAnimationOptionAllowUserInteraction animations:^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) { return; }
        self->_capsule.alpha = 1.0;
        self->_capsule.transform = CGAffineTransformMakeScale(barScale, barScale);
        self->_capsule.center = barCenter;
        // 细线的视觉圆角是高度的一半，除以 scale 补回来
        self->_capsule.cornerRadius = (bar.size.height * 0.5) / MAX(barScale, 0.0001);
    } completion:^(BOOL finished) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) { return; }
        [UIView animateWithDuration:0.26 delay:0.03 options:UIViewAnimationOptionCurveEaseInOut animations:^{
            self->_capsule.alpha = 0;
            // 拉长 + 横向铺开，像被吸走
            self->_capsule.transform = CGAffineTransformMakeScale(barScale * 1.45, barScale * 0.72);
        } completion:^(BOOL done) {
            [self finish];
        }];
    }];
}

/// 把失败原因显示在屏幕上，停 8 秒再收场，让用户能截图
- (void)failWithMessage:(NSString *)message {
    CLNLog(@"failWithMessage: %@", message);
    for (UIView *sub in self.view.subviews) { [sub removeFromSuperview]; }
    self.view.backgroundColor = [UIColor colorWithWhite:0.08 alpha:1.0];

    UILabel *label = [[UILabel alloc] initWithFrame:self.view.bounds];
    label.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    label.numberOfLines = 0;
    label.textAlignment = NSTextAlignmentCenter;
    label.textColor = [UIColor colorWithRed:1.0 green:0.45 blue:0.4 alpha:1.0];
    label.font = [UIFont monospacedSystemFontOfSize:15 weight:UIFontWeightRegular];
    label.text = [NSString stringWithFormat:@"Calenor 启动页出错\n\n%@", message];
    [self.view addSubview:label];

    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakSelf finish];
    });
}

/// 统一退场出口：带原因落日志，幂等；重复调用安全。
- (void)exitToGameWithReason:(NSString *)reason {
    CLNLog(@"exitToGame：%@", reason ?: @"未标注路径");
    [self finish];
}

- (void)finish {
    if (_phase == CLNPhaseFinished) { return; }
    CLNLog(@"finish");
    _phase = CLNPhaseFinished;
    self.isFinished = YES;
    [self clnPrepareTeardown];
    if (self.onFinish) { self.onFinish(); }
}

@end
