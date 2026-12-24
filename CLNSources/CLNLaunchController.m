// CLNLaunchController.m — R143 启动页重写
// 旧加载条 / 旧胶囊 morph / 字标飞行 / 旧 reveal 链全部移除。
// 页面结构：视频页（背景视频 + 左上小字标 + 左下「启动游戏」胶囊 + 右侧设置齿轮）
//   → 点启动游戏：全屏毛玻璃铺满 → 竖向毛玻璃扫描自左向右 → 液态玻璃项目名标出现
//   → 毛玻璃缓慢消散 → 音乐淡出带回声余韵 → 确定性退场（固定时间线 + 幂等 finish）。
// 设置面板合并：启动视频（内置三段 + 本地视频/声音 + 恢复默认）与「切换客户端」（.van 导入/列表/删除/选中/完成）。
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
#import "CalenorUISfx.h"
#import <AVFoundation/AVFoundation.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <objc/runtime.h>

typedef NS_ENUM(NSInteger, CLNPhase) {
    CLNPhaseVideo,
    CLNPhaseRevealing,
    CLNPhaseFinished
};

typedef NS_ENUM(NSInteger, CLNPickerMode) {
    CLNPickerNone = 0,
    CLNPickerVideo,
    CLNPickerAudio,
    CLNPickerVAN
};

typedef struct {
    CGRect capsule;
    CGFloat capsuleRadius;
    CGRect mediaSettings;
    CGFloat mediaSettingsRadius;
    CGRect wordmarkBig;
    CGRect wordmarkSmall;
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

static CGPathRef CLNCreateCirclePath(CGPoint center, CGFloat radius) {
    UIBezierPath *p = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(center.x - radius, center.y - radius, radius * 2.0, radius * 2.0)];
    return CGPathCreateCopy(p.CGPath);
}

@interface CLNLaunchController () <UIDocumentPickerDelegate, UIScrollViewDelegate>
@property (nonatomic, readwrite) BOOL isFinished;
- (void)buildHierarchy;
- (void)buildButtonSkin;
- (void)layoutButtonSkin;
- (void)buildRevealOverlay;
- (void)applyFrames;
- (void)enterVideoPage;
- (void)enterVideoPageUnsafe;
- (void)prepareVideo;
- (void)noteProblem:(NSString *)message;
- (UIFont *)wordmarkFontOfSize:(CGFloat)size;
- (UIFont *)titleFont;
- (NSAttributedString *)titleAttributedText;
- (void)computeFramesForSize:(CGSize)size;
- (void)startCustomAudioIfNeeded;
- (void)fadeOutCustomAudioAndStop:(NSTimeInterval)duration;
- (void)stopCustomAudio;
- (void)mediaSettingsTapped;
- (void)videoTabTapped:(UIButton *)sender;
- (void)clientTabTapped:(UIButton *)sender;
- (void)updateTabStyles;
- (void)showMediaPanel;
- (void)closeMediaPanel;
- (void)destroyMediaPanelImmediately;
- (void)animateMediaPanelIn;
- (void)refreshMediaStatus;
- (void)reloadClientList;
- (void)clientRowTapped:(UIButton *)sender;
- (void)autoApplyClientID:(NSString *)rid;
- (void)clientDeleteTapped:(UIButton *)sender;
- (void)clientImportTapped;
- (void)clientHelpTapped;
- (void)clientDoneTapped;
- (void)videoDoneTapped;
- (void)pickVideo:(UIButton *)sender;
- (void)pickAudio:(UIButton *)sender;
- (void)resetMedia:(UIButton *)sender;
- (void)presentPickerForMode:(CLNPickerMode)mode;
- (void)hidePickerWindow;
- (void)restoreGameKeyWindowExcluding:(UIWindow *)excluded;
- (void)mediaPageChanged:(UIPageControl *)pc;
- (void)carouselDidSettle;
- (void)selectBuiltinChoice:(NSInteger)choice announce:(BOOL)announce;
- (void)loadThumbForChoice:(NSInteger)choice imageView:(UIImageView *)iv;
- (void)applyCarouselSelection;
- (void)updateCarouselSelectionVisual;
- (void)showToastText:(NSString *)text error:(BOOL)error;
- (void)capsuleTouchDown;
- (void)capsuleTouchUp;
- (void)setPressed:(BOOL)pressed;
- (void)capsuleTapped;
- (void)capsuleTappedUnsafe;
@end

static NSString *const kCLNMediaVideoPathKey = @"calenor_launch_custom_video";
static NSString *const kCLNMediaAudioPathKey = @"calenor_launch_custom_audio";
static NSString *const kCLNMediaVideoNameKey = @"calenor_launch_custom_video_name";
static NSString *const kCLNMediaAudioNameKey = @"calenor_launch_custom_audio_name";
static NSString *const kCLNMediaVideoChoiceKey = @"calenor_launch_video_choice"; // 1..3=内置高清视频; 0=旧默认
static NSString *const kCLNVANOriginalID = @"__original__";

@implementation CLNLaunchController {
    CLNConfig *_cfg;
    CLNFrames _frames;
    CLNPhase _phase;
    CGSize _laidOutSize;
    BOOL _didStart;
    NSString *_wordmarkFontName;
    NSString *_labelFontName;
    UIImage *_snapshot;

    CLNVideoView *_videoView;
    CLNGlassView *_capsule;
    UILabel *_titleLabel;
    CLNGlassTextView *_wordmarkBig;
    CLNGlassTextView *_wordmarkSmall;
    UIImpactFeedbackGenerator *_lightHaptic;
    UIImpactFeedbackGenerator *_softHaptic;
    NSInteger _teardownToken;

    // 启动页悬浮表面（沿用旧 R57 胶囊悬浮液态表面）
    UIView *_buttonSkin;
    CAGradientLayer *_skinTintLayer;
    CAGradientLayer *_skinTopHiLayer;
    CAGradientLayer *_skinBottomShadeLayer;
    CAGradientLayer *_skinRimGradient;
    CAShapeLayer *_skinRimShape;
    CLNGlassView *_mediaSettingsButton;
    UIImageView *_mediaGearIcon;

    // R143 新退场：全屏毛玻璃 + 竖向扫描带 + 液态玻璃字标
    UIVisualEffectView *_revealFrostView;
    UIView *_revealFrostTint;
    CAShapeLayer *_revealFrostMask;
    UIView *_revealScanView;
    UIVisualEffectView *_revealScanBlur;
    CAGradientLayer *_revealScanEdge;
    CAShapeLayer *_revealScanMask;
    NSString *_exitReason;

    // 设置面板
    UIView *_mediaPanel;
    UIControl *_mediaDim;
    CLNGlassView *_mediaCard;
    UIView *_mediaTabHost;
    UIButton *_tabVideoButton;
    UIButton *_tabClientButton;
    UIView *_videoTabView;
    UIView *_clientTabView;
    UIScrollView *_mediaScrollView;
    UIPageControl *_mediaPageControl;
    NSMutableDictionary<NSNumber *, UIImage *> *_mediaThumbCache;
    CGFloat _mediaPageW;
    UIScrollView *_clientScrollView;
    NSMutableArray<UIView *> *_clientRows;
    UIButton *_clientImportButton;
    UIButton *_clientDoneButton;
    UILabel *_clientStatusLabel;
    NSString *_selectedClientID;
    BOOL _clientBusy;
    BOOL _mediaPanelClosing;

    // 提示
    UILabel *_mediaToastLabel;
    NSInteger _toastToken;

    // 音频
    AVAudioPlayer *_customAudioPlayer;
    AVAudioEngine *_audioEngine;
    AVAudioPlayerNode *_audioPlayerNode;
    AVAudioUnitReverb *_audioReverb;
    AVAudioFile *_audioFile;
    NSString *_customVideoPath;
    NSString *_customAudioPath;

    // 文件选择器
    UIWindow *_pickerWindow;
    CLNPickerMode _pickerMode;

    // 启动页期间隐藏悬浮球
    BOOL _floatingBallHiddenByLaunch;
    BOOL _floatingBallWasVisible;
}

#pragma mark - 生命周期

- (instancetype)init {
    if ((self = [super init])) {
        _cfg = [CLNConfig shared];
        _phase = CLNPhaseVideo;
        _lightHaptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        _softHaptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleSoft];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    CLNLog(@"controller viewDidLoad 开始（R143 启动页）");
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
    [[NSUserDefaults standardUserDefaults] setBool:YES forKey:@"calenor_launch_active"];
    [[CalenorIslandHUD shared] setSuppressedByMenu:YES];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if (_laidOutSize.width <= 0) { [self.view layoutIfNeeded]; }
    if (_didStart) { return; }
    _didStart = YES;
    [self enterVideoPage];
    // 启动页存续期间补几次幂等隐藏悬浮球（退场后 token 作废，不会误隐藏回到游戏后的球）。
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

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    if (_buttonSkin && !_buttonSkin.hidden) [self layoutButtonSkin];
    CGSize size = self.view.bounds.size;
    if (size.width <= 0 || size.height <= 0) { return; }
    if (CGSizeEqualToSize(size, _laidOutSize)) { return; }
    _laidOutSize = size;
    CLNSafeRun(@"layout", ^{
        [self computeFramesForSize:size];
        [self applyFrames];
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
    _videoView.volume = 0.40;
    [self.view addSubview:_videoView];

    _wordmarkSmall = [[CLNGlassTextView alloc] initWithText:@"" font:[UIFont systemFontOfSize:12]];
    _wordmarkSmall.alpha = 0;
    [self.view addSubview:_wordmarkSmall];

    _capsule = [[CLNGlassView alloc] initWithFrame:CGRectZero];
    _capsule.userInteractionEnabled = YES;
    [self buildButtonSkin];
    _titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _titleLabel.textAlignment = NSTextAlignmentCenter;
    _titleLabel.userInteractionEnabled = NO;
    _titleLabel.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _titleLabel.font = [self titleFont];
    _titleLabel.attributedText = [self titleAttributedText];
    _titleLabel.shadowColor = [UIColor colorWithRed:0.30 green:0.34 blue:0.66 alpha:0.52];
    _titleLabel.shadowOffset = CGSizeMake(0, 1);
    _titleLabel.alpha = 1.0;
    [_capsule addSubview:_titleLabel];
    [_capsule addTarget:self action:@selector(capsuleTouchDown) forControlEvents:UIControlEventTouchDown | UIControlEventTouchDragEnter];
    [_capsule addTarget:self action:@selector(capsuleTouchUp) forControlEvents:UIControlEventTouchUpOutside | UIControlEventTouchCancel | UIControlEventTouchDragExit];
    [_capsule addTarget:self action:@selector(capsuleTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:_capsule];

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

    [self buildRevealOverlay];

    _wordmarkBig = [[CLNGlassTextView alloc] initWithText:@"" font:[UIFont systemFontOfSize:12]];
    _wordmarkBig.hidden = YES;
    _wordmarkBig.alpha = 0.0;
    [self.view addSubview:_wordmarkBig];
}

- (void)buildRevealOverlay {
    // 全屏浅透毛玻璃（只做淡入淡出，不逐帧重算）
    // R153：全屏毛玻璃稍带一点磨砂（ThinMaterialLight），并用圆形蒙版做慢慢向外扩散
    UIBlurEffect *frostEffect = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemThinMaterialLight];
    _revealFrostView = [[UIVisualEffectView alloc] initWithEffect:frostEffect];
    _revealFrostView.frame = self.view.bounds;
    _revealFrostView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _revealFrostView.userInteractionEnabled = NO;
    _revealFrostView.hidden = YES;
    _revealFrostView.alpha = 0.0;
    _revealFrostView.overrideUserInterfaceStyle = UIUserInterfaceStyleLight;
    _revealFrostTint = [[UIView alloc] initWithFrame:_revealFrostView.contentView.bounds];
    _revealFrostTint.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _revealFrostTint.userInteractionEnabled = NO;
    _revealFrostTint.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.02];
    [_revealFrostView.contentView addSubview:_revealFrostTint];
    _revealFrostMask = [CAShapeLayer layer];
    _revealFrostMask.fillColor = UIColor.blackColor.CGColor;
    _revealFrostView.layer.mask = _revealFrostMask;
    [self.view addSubview:_revealFrostView];

    // 竖向毛玻璃扫描带：更厚的磨砂 + 中间亮两侧虚的柔光边
    _revealScanView = [[UIView alloc] initWithFrame:CGRectZero];
    _revealScanView.userInteractionEnabled = NO;
    _revealScanView.hidden = YES;
    _revealScanView.alpha = 0.0;
    _revealScanView.clipsToBounds = YES;
    _revealScanView.backgroundColor = UIColor.clearColor;

    _revealScanBlur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemThinMaterialLight]];
    _revealScanBlur.userInteractionEnabled = NO;
    _revealScanBlur.overrideUserInterfaceStyle = UIUserInterfaceStyleLight;
    _revealScanBlur.alpha = 0.48; // R153：稍带一点点磨砂，但仍保持很通透
    [_revealScanView addSubview:_revealScanBlur];

    _revealScanEdge = [CAGradientLayer layer];
    _revealScanEdge.startPoint = CGPointMake(0.0, 0.5);
    _revealScanEdge.endPoint = CGPointMake(1.0, 0.5);
    _revealScanEdge.colors = @[
        (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:0.12].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:0.30].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:0.12].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor
    ];
    _revealScanEdge.locations = @[@0.0, @0.30, @0.50, @0.70, @1.0];
    [_revealScanView.layer addSublayer:_revealScanEdge];
    // R151：轻微弯曲的竖向扫描带——用 CAShapeLayer 蒙版把整条带裁成略弯的细长玻璃带
    _revealScanMask = [CAShapeLayer layer];
    _revealScanMask.fillColor = UIColor.blackColor.CGColor;
    _revealScanView.layer.mask = _revealScanMask;
    [self.view addSubview:_revealScanView];
}

#pragma mark - R57 启动胶囊悬浮液态表面

// 只用静态 CALayer 叠出“浮在画面之上”的液态层次（零逐帧开销）。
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

    [_capsule insertSubview:_buttonSkin aboveSubview:_capsule.contentView];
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
            __strong typeof(weakSelf) self = weakSelf;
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
                __strong typeof(weakSelf) self2 = weakSelf;
                if (!self2) { return; }
                self2->_snapshot = image;
                CLNLog(@"首帧%@", image ? [NSString stringWithFormat:@"就绪 %@", NSStringFromCGSize(image.size)] : @"取不到");
                if (!image) { [self2 noteProblem:@"视频首帧取不到"]; }
                if (image) {
                    // R149：只把首帧交给 CLNVideoView 内部做底层兜底；不再在外面盖一层静态首帧图
                    // （R143 重写时把这层图淡入到视频上方且从不淡出，导致画面永远停在第一帧、声音却还在播）
                    self2->_videoView.backdropImage = image;
                }
                if (self2->_phase == CLNPhaseVideo) { [self2->_videoView play]; }
                if (self2->_laidOutSize.width <= 0) { [self2.view setNeedsLayout]; }
            }];
        });
    });
}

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

    BOOL phone = ([UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPhone) || MIN(width, height) < 500.0;
    CGFloat capHeight = phone ? MIN(MAX(0.075 * height, 44.0), 46.0)
                              : MIN(MAX(_cfg.capsuleHeightRatio * height, _cfg.capsuleHeightMin), _cfg.capsuleHeightMax);
    UIFont *titleFont = [self titleFont];
    CGFloat titleWidth = [_cfg.launchTitle sizeWithAttributes:@{ NSFontAttributeName: titleFont }].width
        + _cfg.capsuleTitleTracking * MAX(0, (NSInteger)_cfg.launchTitle.length - 1);
    CGFloat capWidth = titleWidth + capHeight * _cfg.capsulePaddingRatio * 2;
    CGFloat capX = MAX((phone ? 0.05 : _cfg.capsuleLeftRatio) * width, safe.left + (phone ? 12.0 : 6.0));
    CGFloat capGap = safe.bottom + (phone ? 18.0 : _cfg.capsuleBottomRatio * height);
    CGFloat capY = height - capGap - capHeight;
    _frames.capsule = CGRectMake(capX, MAX(capY, safe.top + 8.0), capWidth, capHeight);
    _frames.capsuleRadius = capHeight * _cfg.capsuleCornerRatio;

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

    CGFloat bigFontSize = MIN(_cfg.loadingWordmarkFontRatio * height, MIN(_cfg.loadingWordmarkFontMax, 208.0));
    UIFont *bigFont = [self wordmarkFontOfSize:bigFontSize];
    CGSize bigSize = [CLNGlassTextView inkSizeForText:_cfg.wordmark font:bigFont];
    _frames.wordmarkBig = CGRectMake((width - bigSize.width) * 0.5,
                                     _cfg.loadingWordmarkCenterYRatio * height - bigSize.height * 0.5,
                                     bigSize.width, bigSize.height);
    _frames.wordmarkBigFontSize = bigFontSize;
    _frames.wordmarkSmallFontSize = smallFontSize;
}

- (void)applyFrames {
    CLNFrames frames = _frames;
    _videoView.frame = self.view.bounds;

    [_wordmarkBig setText:_cfg.wordmark font:[self wordmarkFontOfSize:frames.wordmarkBigFontSize]];
    [_wordmarkSmall setText:_cfg.wordmark font:[self wordmarkFontOfSize:frames.wordmarkSmallFontSize]];
    _wordmarkSmall.frame = frames.wordmarkSmall;
    [_wordmarkSmall setNeedsLayout];
    [_wordmarkSmall layoutIfNeeded];

    if (_phase == CLNPhaseVideo) {
        _wordmarkBig.hidden = YES;
        _wordmarkBig.alpha = 0.0;
        _wordmarkBig.transform = CGAffineTransformIdentity;
        _wordmarkBig.frame = frames.wordmarkBig;
        _wordmarkBig.center = CGPointMake(CGRectGetMidX(self.view.bounds), _wordmarkBig.center.y);

        _wordmarkSmall.hidden = NO;
        _wordmarkSmall.alpha = 1.0;

        _capsule.hidden = NO;
        _capsule.alpha = 1.0;
        _capsule.transform = CGAffineTransformIdentity;
        _capsule.frame = frames.capsule;
        _capsule.cornerRadius = frames.capsuleRadius;
        _capsule.userInteractionEnabled = YES;
        _titleLabel.alpha = 1.0;
        _titleLabel.frame = _capsule.bounds;
        _buttonSkin.hidden = NO;
        _buttonSkin.alpha = 1.0;
        [self layoutButtonSkin];

        _mediaSettingsButton.hidden = NO;
        _mediaSettingsButton.alpha = 1.0;
        _mediaSettingsButton.frame = frames.mediaSettings;
        _mediaSettingsButton.cornerRadius = frames.mediaSettingsRadius;
        CGFloat gi = _mediaSettingsButton.bounds.size.height * 0.27;
        _mediaGearIcon.frame = CGRectInset(_mediaSettingsButton.bounds, gi, gi);
        _mediaSettingsButton.userInteractionEnabled = YES;

        _revealFrostView.frame = self.view.bounds;
        _revealFrostView.hidden = YES;
        _revealFrostView.alpha = 0.0;
        _revealScanView.hidden = YES;
        _revealScanView.alpha = 0.0;
    }
}

#pragma mark - 进入视频页

- (void)enterVideoPage {
    CLNSafeRun(@"enterVideoPage", ^{ [self enterVideoPageUnsafe]; });
}

- (void)enterVideoPageUnsafe {
    if (_phase == CLNPhaseFinished || _phase == CLNPhaseRevealing) { return; }
    if (_laidOutSize.width <= 0) { [self.view layoutIfNeeded]; }
    CLNLog(@"进入视频页（R143 直接呈现视频页，无旧加载动画）");
    _phase = CLNPhaseVideo;
    [self applyFrames];
    [self startCustomAudioIfNeeded];
    [_videoView play];
}

#pragma mark - 点击启动（R143 固定时间线）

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
    CGFloat scale = pressed ? 0.97 : 1.0;
    [UIView animateWithDuration:0.14 delay:0
         options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionCurveEaseOut animations:^{
        self->_capsule.transform = CGAffineTransformMakeScale(scale, scale);
    } completion:nil];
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
    CLNLog(@"点击启动游戏（R158：毛玻璃铺满→玻璃字标→缓慢消散；竖向扫描已删除）");
    _exitReason = @"按钮";
    // R153：毛玻璃从「启动游戏」按钮所在位置慢慢向外扩散铺满全屏
    CGPoint frostOrigin = CGPointMake(CGRectGetMidX(_capsule.frame), CGRectGetMidY(_capsule.frame));
    if (!isfinite(frostOrigin.x) || !isfinite(frostOrigin.y)) frostOrigin = CGPointMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds));
    _phase = CLNPhaseRevealing;
    _capsule.userInteractionEnabled = NO;
    [_softHaptic impactOccurred];
    [CalenorUISfx play:CalenorSfxClick];
    [self destroyMediaPanelImmediately];
    _buttonSkin.hidden = YES;
    _capsule.hidden = YES;
    _mediaSettingsButton.hidden = YES;
    _mediaSettingsButton.userInteractionEnabled = NO;
    _wordmarkSmall.hidden = YES;
    _wordmarkSmall.alpha = 0.0;
    [_videoView fadeOutAndStop:0.6];
    [self fadeOutCustomAudioAndStop:1.0];

    CGRect bounds = self.view.bounds;
    CGFloat W = bounds.size.width;
    CGFloat H = bounds.size.height;
    _revealFrostView.frame = bounds;
    _revealFrostView.transform = CGAffineTransformIdentity;
    _revealFrostView.hidden = NO;
    _revealFrostView.alpha = 0.0;
    _revealFrostMask.frame = bounds;
    {
        // R158：从按钮位置扩散到最远角，0.95→0.78s（稍微缩短铺满时间）
        CGFloat maxR = 0.0;
        CGFloat dx0 = fabs(frostOrigin.x - 0.0), dx1 = fabs(bounds.size.width - frostOrigin.x);
        CGFloat dy0 = fabs(frostOrigin.y - 0.0), dy1 = fabs(bounds.size.height - frostOrigin.y);
        maxR = MAX(MAX(hypot(dx0, dy0), hypot(dx0, dy1)), MAX(hypot(dx1, dy0), hypot(dx1, dy1))) + 40.0;
        CGPathRef fromPath = CLNCreateCirclePath(frostOrigin, 14.0);
        CGPathRef toPath = CLNCreateCirclePath(frostOrigin, maxR);
        _revealFrostMask.path = toPath;
        CABasicAnimation *expand = [CABasicAnimation animationWithKeyPath:@"path"];
        expand.fromValue = (__bridge id)fromPath;
        expand.toValue = (__bridge id)toPath;
        expand.duration = 0.88; // R164：铺满动画比 R158 稍长一点（0.78→0.88）
        expand.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
        expand.fillMode = kCAFillModeBackwards;
        [_revealFrostMask addAnimation:expand forKey:@"revealFrostExpand"];
        CGPathRelease(fromPath);
        CGPathRelease(toPath);
    }

    // R158：按兄弟要求删除竖向白色扫描带；只保留毛玻璃从按钮圆圈铺满 + 字标。
    _revealScanView.hidden = YES;
    _revealScanView.alpha = 0.0;

    _wordmarkBig.hidden = NO;
    _wordmarkBig.alpha = 0.0;
    _wordmarkBig.layer.mask = nil;
    _wordmarkBig.transform = CGAffineTransformMakeScale(0.94, 0.94);
    [_wordmarkBig setText:_cfg.wordmark font:[self wordmarkFontOfSize:_frames.wordmarkBigFontSize]];
    _wordmarkBig.frame = _frames.wordmarkBig;
    _wordmarkBig.center = CGPointMake(CGRectGetMidX(bounds), _wordmarkBig.center.y);
    [_wordmarkBig setNeedsLayout];
    [_wordmarkBig layoutIfNeeded];
    [_wordmarkBig.layer displayIfNeeded];

    NSInteger token = _teardownToken;
    __weak typeof(self) weakSelf = self;
    void (^guard)(void (^)(CLNLaunchController *)) = ^(void (^block)(CLNLaunchController *)) {
        __strong typeof(weakSelf) c = weakSelf;
        if (!c || token != c->_teardownToken || c->_phase != CLNPhaseRevealing) { return; }
        block(c);
    };

    // R158：毛玻璃从按钮位置圆形扩散 0.78s 铺满全屏（透明度 0.55，带一点点磨砂但整体通透）
    [UIView animateWithDuration:0.22 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
        __strong typeof(weakSelf) c = weakSelf;
        if (!c) { return; }
        c->_revealFrostView.alpha = 0.55;
    } completion:nil];

    // R158：竖向扫描带动画已删除。

    // R158：名标 0.82s 出现（0.34s），整体比原来短约 0.6s
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.92 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        guard(^(CLNLaunchController *c) {
            [UIView animateWithDuration:0.34 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
                c->_wordmarkBig.alpha = 1.0;
                c->_wordmarkBig.transform = CGAffineTransformIdentity;
            } completion:nil];
        });
    });

    // R158：名标高光 1.08s
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.18 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        guard(^(CLNLaunchController *c) {
            if (c->_cfg.wordmarkSheenEnabled) { [c->_wordmarkBig playSheen]; }
        });
    });

    // R158：整屏毛玻璃 1.32s 开始消散（0.86s，2.18 结束）
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.42 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        guard(^(CLNLaunchController *c) {
            [UIView animateWithDuration:0.86 delay:0 options:UIViewAnimationOptionCurveEaseInOut animations:^{
                c->_revealFrostView.alpha = 0.0;
            } completion:^(__unused BOOL finished) {
                c->_revealFrostView.hidden = YES;
            }];
        });
    });

    // R158：名标 1.38s 淡出（0.72s，2.10 结束）
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.48 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        guard(^(CLNLaunchController *c) {
            [UIView animateWithDuration:0.72 delay:0 options:UIViewAnimationOptionCurveEaseIn animations:^{
                c->_wordmarkBig.alpha = 0.0;
            } completion:nil];
        });
    });

    // R158：确定性 finish 2.30s（全部动画 2.18 前结束）
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.40 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        guard(^(CLNLaunchController *c) {
            c->_wordmarkBig.hidden = YES;
            [c finish];
        });
    });

    // 双保险：2.95s 再强制 finish（幂等）
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.95 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) c = weakSelf;
        if (!c || token != c->_teardownToken) { return; }
        if (c->_phase == CLNPhaseRevealing) {
            CLNLog(@"R153 退场兜底 finish");
            [c finish];
        }
    });
}

#pragma mark - 音频（自定义启动声音：AVAudioEngine + 混响余韵，失败回退 AVAudioPlayer）

- (void)startCustomAudioIfNeeded {
    [self stopCustomAudio];
    if (_customAudioPath.length == 0) return;
    NSURL *u = [NSURL fileURLWithPath:_customAudioPath];
    NSError *err = nil;
    AVAudioFile *file = [[AVAudioFile alloc] initForReading:u error:&err];
    if (file) {
        AVAudioEngine *engine = [[AVAudioEngine alloc] init];
        AVAudioPlayerNode *node = [[AVAudioPlayerNode alloc] init];
        AVAudioUnitReverb *reverb = [[AVAudioUnitReverb alloc] init];
        [reverb loadFactoryPreset:AVAudioUnitReverbPresetMediumHall];
        reverb.wetDryMix = 20.0f;
        [engine attachNode:node];
        [engine attachNode:reverb];
        AVAudioFormat *fmt = file.processingFormat;
        [engine connect:node to:reverb format:fmt];
        [engine connect:reverb to:engine.mainMixerNode format:fmt];
        engine.mainMixerNode.outputVolume = 0.40f;
        NSError *startErr = nil;
        if ([engine startAndReturnError:&startErr]) {
            [node scheduleFile:file atTime:nil completionHandler:^{}];
            [node play];
            _audioEngine = engine;
            _audioPlayerNode = node;
            _audioReverb = reverb;
            _audioFile = file;
            CLNLog(@"自定义启动声音已开始（混响引擎，带余韵）");
            return;
        }
        CLNLog(@"启动声音混响引擎不可用，回退 AVAudioPlayer：%@", startErr.localizedDescription);
        [engine stop];
    }
    AVAudioPlayer *pl = [[AVAudioPlayer alloc] initWithContentsOfURL:u error:&err];
    if (!pl) { CLNLog(@"自定义启动声音失败：%@", err.localizedDescription); return; }
    pl.volume = 0.40f;
    pl.numberOfLoops = 0;
    if ([pl prepareToPlay]) {
        _customAudioPlayer = pl;
        [pl play];
        CLNLog(@"自定义启动声音已开始（AVAudioPlayer 回退）");
    }
}

/// 淡出 + 回声余韵：主音量渐隐后提高混响湿声、保留一小段低音量尾音再停。
- (void)fadeOutCustomAudioAndStop:(NSTimeInterval)duration {
    AVAudioEngine *engine = _audioEngine;
    AVAudioPlayerNode *node = _audioPlayerNode;
    AVAudioUnitReverb *reverb = _audioReverb;
    AVAudioPlayer *pl = _customAudioPlayer;
    _audioEngine = nil;
    _audioPlayerNode = nil;
    _audioReverb = nil;
    _audioFile = nil;
    _customAudioPlayer = nil;
    NSTimeInterval dur = MAX(duration, 0.15);
    if (engine && node) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            const int steps = 24;
            for (int i = 1; i <= steps; i++) {
                float t = (float)i / (float)steps;
                float v = 0.40f * (1.0f - t) * (1.0f - t);
                dispatch_async(dispatch_get_main_queue(), ^{ engine.mainMixerNode.outputVolume = v; });
                [NSThread sleepForTimeInterval:dur / (double)steps];
            }
            // 余韵：干声已收，抬高混响湿声留一小段回声尾音
            dispatch_async(dispatch_get_main_queue(), ^{
                reverb.wetDryMix = 100.0f;
                engine.mainMixerNode.outputVolume = 0.16f;
            });
            [NSThread sleepForTimeInterval:0.42];
            dispatch_async(dispatch_get_main_queue(), ^{
                [node stop];
                [engine stop];
            });
        });
        return;
    }
    if (!pl) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        const int steps = 16;
        float v0 = pl.volume;
        for (int i = 1; i <= steps; i++) {
            pl.volume = v0 * (1.0f - (float)i / (float)steps);
            [NSThread sleepForTimeInterval:dur / (double)steps];
        }
        // 回声余韵：两拍递减低音量尾音
        pl.volume = v0 * 0.12f;
        [NSThread sleepForTimeInterval:0.16];
        pl.volume = v0 * 0.05f;
        [NSThread sleepForTimeInterval:0.16];
        [pl stop];
    });
}

- (void)stopCustomAudio {
    if (_audioPlayerNode) { [_audioPlayerNode stop]; }
    if (_audioEngine) { [_audioEngine stop]; }
    _audioPlayerNode = nil;
    _audioEngine = nil;
    _audioReverb = nil;
    _audioFile = nil;
    [_customAudioPlayer stop];
    _customAudioPlayer = nil;
}

#pragma mark - 设置入口（齿轮）

- (void)mediaSettingsTapped {
    if (_phase != CLNPhaseVideo || _mediaPanel) return;
    [CalenorUISfx play:CalenorSfxOpen];
    [self showMediaPanel];
}

- (NSInteger)storedVideoChoice {
    NSInteger choice = 1;
    id stored = [NSUserDefaults.standardUserDefaults objectForKey:kCLNMediaVideoChoiceKey];
    if (stored != nil) choice = [stored integerValue];
    if (choice < 0 || choice > 3) choice = 1;
    return choice;
}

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

// 封面预览优先用内嵌的编译期首帧 JPG（解码即得、永不空白）；取不到回退 AVAssetImageGenerator。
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

#pragma mark - 设置面板（启动视频 / 切换客户端）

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
    _mediaDim = dim;
    [panel addSubview:dim];

    CGFloat W = MIN(560.0, CGRectGetWidth(panel.bounds) - 32.0);
    CGFloat H = MIN(520.0, CGRectGetHeight(panel.bounds) - 24.0);
    H = MAX(H, 320.0);
    CGRect cardRect = CGRectMake((CGRectGetWidth(panel.bounds) - W) * 0.5,
                                 (CGRectGetHeight(panel.bounds) - H) * 0.5 + 2.0, W, H);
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
    veil.backgroundColor = [UIColor colorWithRed:0.10 green:0.12 blue:0.22 alpha:0.16];
    veil.layer.cornerRadius = 28.0;
    veil.layer.cornerCurve = kCACornerCurveContinuous;
    veil.layer.masksToBounds = YES;
    [card addSubview:veil];

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(22, 16, W - 44, 26)];
    title.text = @"启动画面与声音";
    title.font = [UIFont systemFontOfSize:19 weight:UIFontWeightSemibold];
    title.textColor = [UIColor colorWithWhite:1.0 alpha:0.97];
    [card addSubview:title];

    // 两个选项：启动视频 / 切换客户端（液态玻璃分段）
    CGFloat tabY = 50.0, tabH = 36.0;
    CGFloat tabW = (W - 44.0 - 8.0) * 0.5;
    NSArray<NSString *> *tabTitles = @[@"启动视频", @"切换客户端"];
    NSArray<NSString *> *tabSels = @[@"videoTabTapped:", @"clientTabTapped:"];
    for (NSInteger i = 0; i < 2; i++) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
        b.frame = CGRectMake(22.0 + i * (tabW + 8.0), tabY, tabW, tabH);
        b.layer.cornerRadius = 12.0;
        b.layer.cornerCurve = kCACornerCurveContinuous;
        b.layer.borderWidth = 0.8;
        [b setTitle:tabTitles[i] forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightSemibold];
        [b addTarget:self action:NSSelectorFromString(tabSels[i]) forControlEvents:UIControlEventTouchUpInside];
        [card addSubview:b];
        if (i == 0) _tabVideoButton = b; else _tabClientButton = b;
    }

    CGFloat hostY = tabY + tabH + 10.0;
    CGFloat hostH = H - hostY - 14.0;
    _mediaTabHost = [[UIView alloc] initWithFrame:CGRectMake(0.0, hostY, W, hostH)];
    _mediaTabHost.backgroundColor = UIColor.clearColor;
    _mediaTabHost.clipsToBounds = YES;
    [card addSubview:_mediaTabHost];

    // —— 启动视频页 ——
    UIView *videoTab = [[UIView alloc] initWithFrame:_mediaTabHost.bounds];
    videoTab.backgroundColor = UIColor.clearColor;
    _videoTabView = videoTab;
    CGFloat carX = 20.0, carY = 4.0, carW = W - 40.0;
    CGFloat btnH = 38.0, btnGap = 8.0;
    CGFloat carH = MAX(104.0, hostH - carY - 4.0 - 20.0 - 10.0 - (btnH * 2.0 + btnGap) - 8.0);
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
    [videoTab addSubview:sv];

    UIPageControl *pc = [[UIPageControl alloc] initWithFrame:CGRectMake(carX, carY + carH + 2.0, carW, 18.0)];
    pc.numberOfPages = 3;
    pc.currentPageIndicatorTintColor = [UIColor colorWithWhite:1.0 alpha:0.95];
    pc.pageIndicatorTintColor = [UIColor colorWithWhite:1.0 alpha:0.32];
    pc.currentPage = [self storedVideoChoice] - 1;
    [pc addTarget:self action:@selector(mediaPageChanged:) forControlEvents:UIControlEventValueChanged];
    _mediaPageControl = pc;
    [videoTab addSubview:pc];

    NSArray<NSString *> *titles = @[@"选择本地视频", @"选择本地声音", @"恢复默认", @"完成"];
    NSArray<NSString *> *sels = @[@"pickVideo:", @"pickAudio:", @"resetMedia:", @"videoDoneTapped"];
    CGFloat bw = (W - 48.0 - 10.0) * 0.5;
    CGFloat btnBaseY = hostH - (btnH * 2.0 + btnGap);
    for (NSInteger i = 0; i < titles.count; i++) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
        NSInteger row = i / 2, col = i % 2;
        b.frame = CGRectMake(24.0 + col * (bw + 10.0), btnBaseY + row * (btnH + btnGap), bw, btnH);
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
        [videoTab addSubview:b];
    }
    [_mediaTabHost addSubview:videoTab];

    // —— 切换客户端页 ——
    UIView *clientTab = [[UIView alloc] initWithFrame:_mediaTabHost.bounds];
    clientTab.backgroundColor = UIColor.clearColor;
    clientTab.hidden = YES;
    _clientTabView = clientTab;

    UIButton *imp = [UIButton buttonWithType:UIButtonTypeCustom];
    imp.frame = CGRectMake(20.0, 0.0, W - 40.0 - 84.0 - 8.0, 44.0); // R171：右侧留出“使用说明”按钮
    imp.layer.cornerRadius = 13.0;
    imp.layer.cornerCurve = kCACornerCurveContinuous;
    imp.backgroundColor = [UIColor colorWithRed:0.66 green:0.76 blue:1.0 alpha:0.38];
    imp.layer.borderWidth = 0.9;
    imp.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.62].CGColor;
    [imp setTitle:@"点击导入客户端" forState:UIControlStateNormal];
    [imp setTitleColor:[UIColor colorWithWhite:1.0 alpha:0.97] forState:UIControlStateNormal];
    imp.titleLabel.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightSemibold];
    [imp addTarget:self action:@selector(clientImportTapped) forControlEvents:UIControlEventTouchUpInside];
    [clientTab addSubview:imp];
    _clientImportButton = imp;

    // R171：切换客户端使用说明入口
    UIButton *helpBtn = [UIButton buttonWithType:UIButtonTypeCustom];
    helpBtn.frame = CGRectMake(W - 20.0 - 84.0, 0.0, 84.0, 44.0);
    helpBtn.layer.cornerRadius = 13.0;
    helpBtn.layer.cornerCurve = kCACornerCurveContinuous;
    helpBtn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.16];
    helpBtn.layer.borderWidth = 0.8;
    helpBtn.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.45].CGColor;
    [helpBtn setTitle:@"使用说明" forState:UIControlStateNormal];
    [helpBtn setTitleColor:[UIColor colorWithWhite:1.0 alpha:0.95] forState:UIControlStateNormal];
    helpBtn.titleLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightMedium];
    [helpBtn addTarget:self action:@selector(clientHelpTapped) forControlEvents:UIControlEventTouchUpInside];
    [clientTab addSubview:helpBtn];

    UIButton *done = [UIButton buttonWithType:UIButtonTypeCustom];
    done.frame = CGRectMake(W - 20.0 - 112.0, hostH - 44.0, 112.0, 40.0);
    done.layer.cornerRadius = 12.0;
    done.layer.cornerCurve = kCACornerCurveContinuous;
    done.backgroundColor = [UIColor colorWithRed:0.66 green:0.76 blue:1.0 alpha:0.40];
    done.layer.borderWidth = 1.0;
    done.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.70].CGColor;
    [done setTitle:@"完成" forState:UIControlStateNormal];
    [done setTitleColor:[UIColor colorWithWhite:1.0 alpha:0.96] forState:UIControlStateNormal];
    done.titleLabel.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightSemibold];
    [done addTarget:self action:@selector(clientDoneTapped) forControlEvents:UIControlEventTouchUpInside];
    [clientTab addSubview:done];
    _clientDoneButton = done;

    // R160：导入/切换结果常驻显示在底部，不再只靠 2.6 秒 toast（用户看不清“为什么没导入进去”）。
    UILabel *statusLb = [[UILabel alloc] initWithFrame:CGRectMake(20.0, hostH - 46.0, MAX(80.0, W - 40.0 - 112.0 - 12.0), 44.0)];
    statusLb.numberOfLines = 2;
    statusLb.lineBreakMode = NSLineBreakByTruncatingTail;
    statusLb.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightMedium];
    statusLb.textColor = [UIColor colorWithWhite:1.0 alpha:0.82];
    statusLb.text = @"";
    [clientTab addSubview:statusLb];
    _clientStatusLabel = statusLb;

    CGFloat listY = 52.0;
    CGFloat listH = MAX(80.0, hostH - listY - 54.0);
    _clientScrollView = [[UIScrollView alloc] initWithFrame:CGRectMake(12.0, listY, W - 24.0, listH)];
    _clientScrollView.showsVerticalScrollIndicator = NO;
    _clientScrollView.alwaysBounceVertical = YES;
    _clientScrollView.backgroundColor = UIColor.clearColor;
    [clientTab addSubview:_clientScrollView];
    [_mediaTabHost addSubview:clientTab];

    _selectedClientID = nil;
    [self reloadClientList];

    [panel addSubview:card];
    [self.view addSubview:panel];
    _mediaPanel = panel;
    _mediaPanelClosing = NO;
    [self refreshMediaStatus];
    CGFloat initX = MAX(0, MIN(2, [self storedVideoChoice] - 1)) * _mediaPageW;
    sv.contentOffset = CGPointMake(initX, 0);
    [self updateTabStyles];
    [self animateMediaPanelIn];
}

- (void)updateTabStyles {
    BOOL client = !_clientTabView.hidden;
    BOOL videoOn = !client;
    if (_tabVideoButton) {
        _tabVideoButton.backgroundColor = videoOn ? [UIColor colorWithRed:0.66 green:0.76 blue:1.0 alpha:0.36]
                                                  : [UIColor colorWithWhite:1.0 alpha:0.10];
        _tabVideoButton.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:(videoOn ? 0.72 : 0.22)].CGColor;
        _tabVideoButton.alpha = videoOn ? 1.0 : 0.78;
    }
    if (_tabClientButton) {
        _tabClientButton.backgroundColor = client ? [UIColor colorWithRed:0.66 green:0.76 blue:1.0 alpha:0.36]
                                                  : [UIColor colorWithWhite:1.0 alpha:0.10];
        _tabClientButton.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:(client ? 0.72 : 0.22)].CGColor;
        _tabClientButton.alpha = client ? 1.0 : 0.78;
    }
}

- (void)videoTabTapped:(UIButton *)sender {
    (void)sender;
    _videoTabView.hidden = NO;
    _clientTabView.hidden = YES;
    [self updateTabStyles];
    [CalenorUISfx play:CalenorSfxPage];
}

- (void)clientTabTapped:(UIButton *)sender {
    (void)sender;
    _videoTabView.hidden = YES;
    _clientTabView.hidden = NO;
    [self updateTabStyles];
    [self reloadClientList];
    [CalenorUISfx play:CalenorSfxPage];
}

#pragma mark 切换客户端列表

- (void)reloadClientList {
    if (!_clientScrollView) return;
    for (UIView *v in _clientRows) { [v removeFromSuperview]; }
    _clientRows = [NSMutableArray array];
    CalenorClientVANManager *m = [CalenorClientVANManager shared];
    NSString *active = m.activeID ?: kCLNVANOriginalID;
    NSString *pending = m.pendingID ?: @"";
    NSArray<NSDictionary *> *rows = [m clientRows];
    BOOL selectionValid = NO;
    if (_selectedClientID.length) {
        for (NSDictionary *r in rows) {
            if ([r[@"id"] isKindOfClass:NSString.class] && [r[@"id"] isEqualToString:_selectedClientID]) { selectionValid = YES; break; }
        }
    }
    if (!selectionValid) {
        _selectedClientID = pending.length ? pending : active;
    }
    CGFloat listW = _clientScrollView.bounds.size.width;
    CGFloat rowH = 52.0, rowGap = 8.0, y = 0.0;
    if (rows.count <= 1) {
        // R160：空列表大入口；点整块空态卡即可选文件导入。
        UIButton *empty = [UIButton buttonWithType:UIButtonTypeCustom];
        empty.frame = CGRectMake(0.0, 0.0, listW, 96.0);
        empty.layer.cornerRadius = 16.0;
        empty.layer.cornerCurve = kCACornerCurveContinuous;
        empty.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.09];
        empty.layer.borderWidth = 1.0;
        empty.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.34].CGColor;
        empty.titleLabel.numberOfLines = 2;
        empty.titleLabel.textAlignment = NSTextAlignmentCenter;
        empty.titleLabel.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightSemibold];
        [empty setTitle:@"还没有导入客户端包\n点击导入客户端（后缀 .jjs，小写）" forState:UIControlStateNormal];
        [empty setTitleColor:[UIColor colorWithWhite:1.0 alpha:0.94] forState:UIControlStateNormal];
        [empty addTarget:self action:@selector(clientImportTapped) forControlEvents:UIControlEventTouchUpInside];
        [_clientScrollView addSubview:empty];
        [_clientRows addObject:empty];
        y = 96.0 + rowGap;
    }
    for (NSDictionary *r in rows) {
        NSString *rid = r[@"id"];
        NSString *rname = r[@"name"];
        BOOL selected = [rid isEqualToString:_selectedClientID];
        BOOL isOriginal = [rid isEqualToString:kCLNVANOriginalID];
        CGRect rowRect = CGRectMake(0.0, y, listW, rowH);
        UIButton *rowBtn = [UIButton buttonWithType:UIButtonTypeCustom];
        rowBtn.frame = isOriginal ? rowRect : CGRectMake(0.0, y, listW - 58.0, rowH);
        rowBtn.layer.cornerRadius = 14.0;
        rowBtn.layer.cornerCurve = kCACornerCurveContinuous;
        rowBtn.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
        rowBtn.contentEdgeInsets = UIEdgeInsetsMake(0, 16, 0, 12);
        [rowBtn setTitle:rname forState:UIControlStateNormal];
        [rowBtn setTitleColor:[UIColor colorWithWhite:1.0 alpha:0.96] forState:UIControlStateNormal];
        rowBtn.titleLabel.font = [UIFont systemFontOfSize:15.0 weight:(selected ? UIFontWeightSemibold : UIFontWeightMedium)];
        rowBtn.backgroundColor = selected ? [UIColor colorWithRed:0.66 green:0.76 blue:1.0 alpha:0.32]
                                          : [UIColor colorWithWhite:1.0 alpha:0.10];
        rowBtn.layer.borderWidth = selected ? 1.5 : 0.7;
        rowBtn.layer.borderColor = selected ? [UIColor colorWithWhite:1.0 alpha:0.86].CGColor
                                            : [UIColor colorWithWhite:1.0 alpha:0.20].CGColor;
        objc_setAssociatedObject(rowBtn, "calenor_van_id", rid, OBJC_ASSOCIATION_COPY_NONATOMIC);
        [rowBtn addTarget:self action:@selector(clientRowTapped:) forControlEvents:UIControlEventTouchUpInside];
        [_clientScrollView addSubview:rowBtn];
        [_clientRows addObject:rowBtn];

        if (!isOriginal) {
            UIButton *del = [UIButton buttonWithType:UIButtonTypeCustom];
            del.frame = CGRectMake(listW - 50.0, y, 50.0, rowH);
            del.layer.cornerRadius = 14.0;
            del.layer.cornerCurve = kCACornerCurveContinuous;
            del.backgroundColor = [UIColor colorWithRed:0.92 green:0.36 blue:0.36 alpha:0.20];
            del.layer.borderWidth = 0.7;
            del.layer.borderColor = [UIColor colorWithRed:1.0 green:0.62 blue:0.62 alpha:0.45].CGColor;
            [del setTitle:@"删除" forState:UIControlStateNormal];
            [del setTitleColor:[UIColor colorWithRed:1.0 green:0.86 blue:0.86 alpha:0.96] forState:UIControlStateNormal];
            del.titleLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightMedium];
            objc_setAssociatedObject(del, "calenor_van_id", rid, OBJC_ASSOCIATION_COPY_NONATOMIC);
            [del addTarget:self action:@selector(clientDeleteTapped:) forControlEvents:UIControlEventTouchUpInside];
            [_clientScrollView addSubview:del];
            [_clientRows addObject:del];
        }
        y += rowH + rowGap;
    }
    _clientScrollView.contentSize = CGSizeMake(listW, MAX(y, _clientScrollView.bounds.size.height));
}

- (void)clientRowTapped:(UIButton *)sender {
    NSString *rid = objc_getAssociatedObject(sender, "calenor_van_id");
    if (!rid.length) return;
    CalenorClientVANManager *m = [CalenorClientVANManager shared];
    _selectedClientID = rid;
    [CalenorUISfx play:CalenorSfxClick];
    if ([rid isEqualToString:m.activeID]) {
        _clientStatusLabel.text = @"当前已是这个客户端";
        [self reloadClientList];
        return;
    }
    if (_clientBusy) return;
    // R165：点选即自动切换（不再需要“完成”）；后台执行目录交换，完成后刷新列表/状态。
    [self autoApplyClientID:rid];
}

- (void)autoApplyClientID:(NSString *)rid {
    if (_clientBusy || !rid.length) return;
    _clientBusy = YES;
    if (_clientDoneButton) { _clientDoneButton.enabled = NO; _clientDoneButton.alpha = 0.55; }
    CalenorClientVANManager *mgr = [CalenorClientVANManager shared];
    _clientStatusLabel.text = [NSString stringWithFormat:@"正在切换到「%@」…", [mgr displayNameForPackID:rid] ?: rid];
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        CalenorClientVANManager *m = [CalenorClientVANManager shared];
        if ([m.pendingID isEqualToString:rid] || !m.pendingID.length) {
            if ([rid isEqualToString:m.activeID]) [m selectPendingPackID:nil];
            else [m selectPendingPackID:rid];
        }
        NSDictionary *res = [m applyPendingIfNeeded];
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self2 = weakSelf;
            if (!self2) return;
            self2->_clientBusy = NO;
            if (self2->_clientDoneButton) { self2->_clientDoneButton.enabled = YES; self2->_clientDoneButton.alpha = 1.0; }
            BOOL ok = [res[@"ok"] boolValue];
            NSString *msg = [res[@"message"] isKindOfClass:NSString.class] ? res[@"message"] : (ok ? @"客户端已切换" : @"切换失败");
            [CalenorUISfx play:ok ? CalenorSfxSuccess : CalenorSfxOff];
            self2->_clientStatusLabel.text = msg;
            [self2 showToastText:msg error:!ok];
            if (ok) self2->_selectedClientID = nil;
            [self2 reloadClientList];
        });
    });
}

- (void)clientDeleteTapped:(UIButton *)sender {
    NSString *rid = objc_getAssociatedObject(sender, "calenor_van_id");
    if (!rid.length || [rid isEqualToString:kCLNVANOriginalID]) return;
    [CalenorUISfx play:CalenorSfxClick];
    // R148：大包目录递归删除放后台，避免主线程卡顿/看门狗
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary *res = [[CalenorClientVANManager shared] deletePackID:rid];
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self2 = weakSelf;
            if (!self2) return;
            BOOL ok = [res[@"ok"] boolValue];
            NSString *msg = [res[@"message"] isKindOfClass:NSString.class] ? res[@"message"] : (ok ? @"客户端已删除" : @"删除失败");
            [CalenorUISfx play:ok ? CalenorSfxSuccess : CalenorSfxOff];
            [self2 showToastText:msg error:!ok];
            if (ok && [rid isEqualToString:self2->_selectedClientID]) {
                CalenorClientVANManager *m = [CalenorClientVANManager shared];
                self2->_selectedClientID = m.activeID ?: kCLNVANOriginalID;
                [m selectPendingPackID:nil];
            }
            [self2 reloadClientList];
        });
    });
}

- (void)clientImportTapped {
    [CalenorUISfx play:CalenorSfxClick];
    [self presentPickerForMode:CLNPickerVAN];
}

- (void)clientHelpTapped {
    [CalenorUISfx play:CalenorSfxClick];
    NSString *msg =
        @"1. 客户端文件夹先压成 zip，再改名 .jjs（小写）。\n"
        @"2. 点「点击导入客户端」选它。\n"
        @"3. 点列表里的客户端名，自动切换；重启游戏生效。\n"
        @"4. 切回原版：点「默认客户端」，重启。\n"
        @"5. 没生效：诊断 → 客户端切换诊断，把整段复制发我。";
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"客户端切换使用说明"
                                                               message:msg
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)clientDoneTapped {
    if (_clientBusy) return;
    _clientBusy = YES;
    _clientDoneButton.enabled = NO;
    _clientDoneButton.alpha = 0.55;
    [CalenorUISfx play:CalenorSfxClick];
    // R148：把本地选中的客户端落为 pending，再统一应用（完成之前不改持久状态）
    CalenorClientVANManager *mgr = [CalenorClientVANManager shared];
    NSString *target = _selectedClientID.length ? _selectedClientID : mgr.activeID;
    if (!target.length) target = kCLNVANOriginalID;
    if ([target isEqualToString:mgr.activeID]) [mgr selectPendingPackID:nil];
    else [mgr selectPendingPackID:target];
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary *res = [[CalenorClientVANManager shared] applyPendingIfNeeded];
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self2 = weakSelf;
            if (!self2) return;
            self2->_clientBusy = NO;
            self2->_clientDoneButton.enabled = YES;
            self2->_clientDoneButton.alpha = 1.0;
            BOOL ok = [res[@"ok"] boolValue];
            NSString *msg = [res[@"message"] isKindOfClass:NSString.class] ? res[@"message"] : @"";
            if (ok) {
                [CalenorUISfx play:CalenorSfxSuccess];
                self2->_selectedClientID = nil;
                [self2 closeMediaPanel];
                [self2 showToastText:@"客户端已切换" error:NO];
            } else {
                [CalenorUISfx play:CalenorSfxOff];
                NSString *why = msg.length ? msg : @"切换失败";
                self2->_clientStatusLabel.text = why;
                [self2 showToastText:why error:YES];
                [self2 reloadClientList];
            }
        });
    });
}

- (void)videoDoneTapped {
    [CalenorUISfx play:CalenorSfxClick];
    [self closeMediaPanel];
    [self showToastText:@"大退重新进入后生效" error:NO];
}

#pragma mark 弹窗生命周期

- (void)destroyMediaPanelImmediately {
    _mediaPanelClosing = NO;
    _mediaScrollView.delegate = nil;
    _mediaScrollView = nil;
    _mediaPageControl = nil;
    _clientScrollView = nil;
    [_clientRows removeAllObjects];
    _clientRows = nil;
    _clientImportButton = nil;
    _clientDoneButton = nil;
    _clientStatusLabel = nil;
    _mediaThumbCache = nil;
    _tabVideoButton = nil;
    _tabClientButton = nil;
    _videoTabView = nil;
    _clientTabView = nil;
    _mediaTabHost = nil;
    _mediaCard = nil;
    _mediaDim = nil;
    [_mediaPanel removeFromSuperview];
    _mediaPanel = nil;
    _clientBusy = NO;
}

- (void)closeMediaPanel {
    if (!_mediaPanel) return;
    if (_mediaPanelClosing || _phase != CLNPhaseVideo || self.view.window == nil) {
        [self destroyMediaPanelImmediately];
        return;
    }
    _mediaPanelClosing = YES;
    [CalenorUISfx play:CalenorSfxClose];
    UIView *panel = _mediaPanel;
    UIView *card = _mediaCard;
    UIControl *dim = _mediaDim;
    [UIView animateWithDuration:0.24 delay:0 options:UIViewAnimationOptionCurveEaseIn | UIViewAnimationOptionBeginFromCurrentState animations:^{
        card.transform = CGAffineTransformMakeScale(0.90, 0.90);
        card.alpha = 0.0;
        dim.alpha = 0.0;
    } completion:^(__unused BOOL finished) {
        if (self->_mediaPanel == panel) { [self destroyMediaPanelImmediately]; }
    }];
}

- (void)animateMediaPanelIn {
    UIView *card = _mediaCard;
    if (!card) return;
    UIControl *dim = _mediaDim;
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
    for (UIView *v in _mediaTabHost.subviews) {
        v.alpha = 0.0;
        v.transform = CGAffineTransformMakeTranslation(0, 10);
        [UIView animateWithDuration:0.32 delay:0.07 options:UIViewAnimationOptionCurveEaseOut animations:^{
            v.alpha = 1.0;
            v.transform = CGAffineTransformIdentity;
        } completion:nil];
    }
}

#pragma mark 提示

- (void)showToastText:(NSString *)text error:(BOOL)error {
    if (text.length == 0) return;
    [_mediaToastLabel removeFromSuperview];
    _mediaToastLabel = nil;
    NSInteger token = ++_toastToken;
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
    lb.backgroundColor = error ? [UIColor colorWithRed:0.42 green:0.12 blue:0.14 alpha:0.70]
                               : [UIColor colorWithRed:0.10 green:0.12 blue:0.20 alpha:0.62];
    lb.layer.cornerRadius = h * 0.5;
    lb.layer.cornerCurve = kCACornerCurveContinuous;
    lb.layer.masksToBounds = YES;
    lb.layer.borderWidth = 0.8;
    lb.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.28].CGColor;
    lb.alpha = 0.0;
    lb.transform = CGAffineTransformMakeScale(0.90, 0.90);
    lb.userInteractionEnabled = NO;
    [self.view addSubview:lb];
    _mediaToastLabel = lb;
    [UIView animateWithDuration:0.16 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
        lb.alpha = 1.0;
        lb.transform = CGAffineTransformIdentity;
    } completion:nil];
    __weak typeof(self) ws = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(ws) s2 = ws;
        if (!s2 || s2->_toastToken != token || s2->_mediaToastLabel != lb) return;
        [UIView animateWithDuration:0.26 animations:^{ lb.alpha = 0.0; } completion:^(__unused BOOL done) {
            [lb removeFromSuperview];
            if (s2->_mediaToastLabel == lb) s2->_mediaToastLabel = nil;
        }];
    });
}

#pragma mark - 文件选择

- (void)pickVideo:(__unused UIButton *)sender {
    [CalenorUISfx play:CalenorSfxClick];
    [self presentPickerForMode:CLNPickerVideo];
}

- (void)pickAudio:(__unused UIButton *)sender {
    [CalenorUISfx play:CalenorSfxClick];
    [self presentPickerForMode:CLNPickerAudio];
}

- (void)restoreGameKeyWindowExcluding:(UIWindow *)excluded {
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

- (void)presentPickerForMode:(CLNPickerMode)mode {
    _pickerMode = mode;
    UIDocumentPickerViewController *picker = nil;
    if (mode == CLNPickerAudio) {
        picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeAudio] asCopy:YES];
    } else if (mode == CLNPickerVideo) {
        picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeMovie] asCopy:YES];
    } else {
        picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeData] asCopy:YES];
    }
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    // CLNLaunchWindow canBecomeKeyWindow=NO，直接从它 present 可能不弹/不回调；建临时 key window 承接选择器。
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
    // R170：删除了 19 秒后自动关闭选择器的定时器（用户在文件 App 里找包超过 19 秒会被强制中断）。
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    (void)controller;
    NSURL *src = urls.firstObject;
    CLNPickerMode mode = _pickerMode;
    _pickerMode = CLNPickerNone;
    [self hidePickerWindow];
    if (!src || mode == CLNPickerNone) return;
    if (mode == CLNPickerVAN) {
        _clientStatusLabel.text = [NSString stringWithFormat:@"正在导入 %@ …", src.lastPathComponent ?: @"文件"];
        [self showToastText:@"正在导入…" error:NO];
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSDictionary *res = [[CalenorClientVANManager shared] importArchiveAtURL:src];
            dispatch_async(dispatch_get_main_queue(), ^{
                __strong typeof(weakSelf) self2 = weakSelf;
                if (!self2) return;
                BOOL ok = [res[@"ok"] boolValue];
                NSString *msg = [res[@"message"] isKindOfClass:NSString.class] ? res[@"message"] : (ok ? @"已导入" : @"导入失败");
                [CalenorUISfx play:ok ? CalenorSfxSuccess : CalenorSfxOff];
                self2->_clientStatusLabel.text = msg;
                [self2 showToastText:msg error:!ok];
                if (ok && res[@"id"]) self2->_selectedClientID = res[@"id"];
                [self2 reloadClientList];
            });
        });
        return;
    }
    BOOL audio = (mode == CLNPickerAudio);
    NSString *dir = [[CalenorConfig shared] configDir];
    NSString *ext = src.pathExtension.length ? src.pathExtension : (audio ? @"m4a" : @"mov");
    NSString *name = audio ? [NSString stringWithFormat:@"launch_custom_audio.%@", ext]
                           : [NSString stringWithFormat:@"launch_custom_video.%@", ext];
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
                    [ud setObject:src.lastPathComponent forKey:kCLNMediaAudioNameKey];
                } else {
                    [ud setObject:dst.path forKey:kCLNMediaVideoPathKey];
                    [ud setObject:src.lastPathComponent forKey:kCLNMediaVideoNameKey];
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
                [self2 showToastText:ok ? @"已保存，下次启动生效" : @"保存失败，请换一个文件重试" error:!ok];
            });
        }
    });
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
    (void)controller;
    _pickerMode = CLNPickerNone;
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
    _customVideoPath = nil;
    _customAudioPath = nil;
    [self refreshMediaStatus];
    if (_mediaScrollView && _mediaPageW > 0) {
        [_mediaScrollView setContentOffset:CGPointZero animated:YES];
    }
    if (_mediaPageControl) _mediaPageControl.currentPage = 0;
    [self updateCarouselSelectionVisual];
    [self showToastText:@"已恢复默认" error:NO];
}

#pragma mark - 兜底 / 清理 / 退场

- (BOOL)clnShouldHandleTouchAtPoint:(CGPoint)point {
    if (_phase != CLNPhaseVideo) { return NO; }
    CGRect hot = CGRectInset(_capsule.frame, -16.0, -16.0);
    return CGRectContainsPoint(hot, point);
}

- (void)handleFallbackTap {
    // R73：只有点「启动游戏」胶囊按钮才启动，任意点屏幕不触发。
}

- (BOOL)shouldIgnoreFallbackTapAtPoint:(CGPoint)point {
    (void)point;
    return YES;
}

- (void)clnPrepareTeardown {
    [self hidePickerWindow];
    [self stopCustomAudio];
    [self destroyMediaPanelImmediately];
    _toastToken++;
    [_mediaToastLabel removeFromSuperview];
    _mediaToastLabel = nil;
    _teardownToken += 1;
    _pickerMode = CLNPickerNone;
    _revealFrostView.hidden = YES;
    _revealFrostView.alpha = 0.0;
    _revealScanView.hidden = YES;
    _revealScanView.alpha = 0.0;
    _wordmarkBig.hidden = YES;
    _wordmarkBig.alpha = 0.0;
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
    if (![[CalenorConfig shared] boolForKey:@"fb_hidden" default:NO]) {
        CLNSetFloatingBallHidden(NO);
    }
}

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

#pragma mark - 兼容旧接口

- (void)setProgress:(double)progress {
    (void)progress;
}

- (void)forceEnterVideoPhase {
    if (_phase == CLNPhaseFinished || _phase == CLNPhaseRevealing) { return; }
    if (!_didStart) {
        _didStart = YES;
        [self enterVideoPage];
    }
}

- (BOOL)isInVideoPhase { return _phase == CLNPhaseVideo; }

@end
