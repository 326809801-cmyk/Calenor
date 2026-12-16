//
//  CalenorSplash.m
//  启动过场页
//
//  零第三方依赖、零网络请求、退场后不留常驻线程或定时器。
//  纯 UIKit，不插入宿主 Metal 渲染循环，不 hook 任何反作弊或完整性校验函数。
//

#import "CalenorSplash.h"

#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/message.h>
#import <dlfcn.h>

#if __has_include("CalenorAssets.h")
#import "CalenorAssets.h"
#define CALENOR_HAS_EMBEDDED_ASSETS 1
#endif

#pragma mark - 可调参数（改这里即可，不用动逻辑）

/// windowLevel 取值：高于 UIWindowLevelAlert（2000），低于系统级弹窗
/// 合并编译修复：UIWindowLevelAlert 为 extern 常量（非编译期常量），不能作 static const 初值；改宏，取值不变。
#define kCalenorWindowLevel (UIWindowLevelAlert + 100.0)

/// 玻璃能不能折射"另一个 window"的内容，苹果没有明确说明——
/// UIVisualEffectView 文档只说"许多效果需要托管它的窗口提供支持"。
/// 如果真机上玻璃后面是空的、不是透的，把这里改成 YES：
/// 不再自建 window，而是把过场页挂到宿主 window 最上层，玻璃采样同一个窗口的内容。
static const BOOL kCalenorAttachToHostWindow = NO;

/// 字标：宽度 = 屏宽 × 比例，夹在 [min, max]
static const CGFloat kCalenorLogoWidthRatio = 0.21;
static const CGFloat kCalenorLogoWidthMin   = 150.0;
static const CGFloat kCalenorLogoWidthMax   = 300.0;
static const CGFloat kCalenorLogoInsetPad   = 48.0;   // 距安全区左/上
static const CGFloat kCalenorLogoInsetPhone = 24.0;

/// 胶囊：宽度 = 屏宽 × 比例，夹在 [min, max]；圆角 = 高 / 2（真胶囊）
/// iPad 横屏 1366pt → 519×92pt；iPhone 竖屏 390pt → 260×68pt
static const CGFloat kCalenorCapsuleWidthRatio = 0.38;
static const CGFloat kCalenorCapsuleWidthMin   = 260.0;
static const CGFloat kCalenorCapsuleWidthMax   = 540.0;
static const CGFloat kCalenorCapsuleHeightPad   = 92.0;
static const CGFloat kCalenorCapsuleHeightPhone = 68.0;
static const CGFloat kCalenorCapsuleBottomPad   = 40.0;
static const CGFloat kCalenorCapsuleBottomPhone = 56.0;
static const CGFloat kCalenorCapsuleTitlePad    = 26.0;
static const CGFloat kCalenorCapsuleTitlePhone  = 20.0;
static const CGFloat kCalenorCapsuleKern        = 2.5;   // 标题字距（pt）

/// 欢迎语
static const CGFloat kCalenorWelcomeFontPad   = 20.0;
static const CGFloat kCalenorWelcomeFontPhone = 14.0;
static const CGFloat kCalenorWelcomeGap       = 34.0;   // 距胶囊顶边
static const CGFloat kCalenorWelcomeKern      = 1.6;
static const CGFloat kCalenorWelcomeAlpha     = 0.80;

/// 玻璃：YES = Clear（高透，适合浮在游戏启动画面上）；NO = Regular（会模糊背景，偏磨砂）
static const BOOL kCalenorGlassUseClearStyle = YES;
/// 玻璃下方可选的暗化层。Clear 玻璃在很亮的画面上文字会难读，苹果建议叠约 35% 的暗层。
/// 这里默认 0（保持最透），需要时可调成 0.15~0.35。
static const CGFloat kCalenorGlassDimAlpha = 0.0;

/// 进度条：轨道 + 填充
static const CGFloat kCalenorHairlineHeight     = 3.0;
static const CGFloat kCalenorHairlineInset      = 30.0;
static const CGFloat kCalenorHairlineTrackAlpha = 0.16;
static const CGFloat kCalenorHairlineFillAlpha  = 0.95;

/// 节奏（秒）
static const NSTimeInterval kCalenorEnterDelay      = 0.05;
static const NSTimeInterval kCalenorEnterDuration   = 0.55;
static const NSTimeInterval kCalenorProgressDelay   = 0.30;
static const NSTimeInterval kCalenorProgressDuration = 2.00;
static const NSTimeInterval kCalenorProgressHold    = 0.12;   // 走满后停一下再转场
static const NSTimeInterval kCalenorBarFadeOut      = 0.40;   // 进度条淡出
static const NSTimeInterval kCalenorTitleInDelay    = 0.10;   // 标题接在淡出之后
static const NSTimeInterval kCalenorTitleInDur      = 0.50;
static const NSTimeInterval kCalenorWelcomeInDelay  = 0.15;
static const NSTimeInterval kCalenorWelcomeInDur    = 0.45;
static const NSTimeInterval kCalenorWelcomeLifetime = 2.80;   // 从入场起算，2.8 秒时淡出
static const NSTimeInterval kCalenorWelcomeOutDur   = 0.50;
static const NSTimeInterval kCalenorPressDuration   = 0.16;   // 点击时的按压反馈
static const NSTimeInterval kCalenorDismissDuration = 0.50;

/// 文字
static NSString *const kCalenorTitleText   = @"启动游戏";
static NSString *const kCalenorWelcomeText = @"欢迎您使用 Calenor";

#pragma mark - 资源

static NSBundle *CalenorResourceBundle(void) {
    static NSBundle *bundle = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Dl_info info;
        if (dladdr((const void *)&CalenorResourceBundle, &info) == 0 || info.dli_fname == NULL) {
            return;
        }
        NSString *dylibPath = [NSString stringWithUTF8String:info.dli_fname];
        NSString *dir = [dylibPath stringByDeletingLastPathComponent];
        if (dir.length == 0) {
            return;
        }
        NSString *bundlePath = [dir stringByAppendingPathComponent:@"CalenorSplash.bundle"];
        bundle = [NSBundle bundleWithPath:bundlePath];
    });
    return bundle;
}

static UIImage *CalenorLoadImageNamed(NSString *name) {
#ifdef CALENOR_HAS_EMBEDDED_ASSETS
    if ([name isEqualToString:@"calenor_logo"]) {
        NSData *data = [NSData dataWithBytes:CalenorLogoPNG length:CalenorLogoPNGLength];
        // 按 @3x 解释，像素尺寸 1535×345 → 点尺寸约 512×115，缩到 150~300pt 时仍然锐利
        UIImage *embedded = [UIImage imageWithData:data scale:3.0];
        if (embedded != nil) {
            return embedded;
        }
    }
#endif
    UIImage *image = [UIImage imageNamed:name inBundle:CalenorResourceBundle() compatibleWithTraitCollection:nil];
    if (image != nil) {
        return image;
    }
    return [UIImage imageNamed:name];
}

#pragma mark - 液态玻璃

/// iOS 26 原生 UIGlassEffect。走运行时查找，不在编译期依赖 iOS 26 SDK 符号，
/// 这样用旧 SDK 交叉编译出来的 dylib 在 iOS 26 上照样能拿到玻璃；
/// 拿不到（系统低于 26，或 selector 名与预期不符）就返回 nil，由调用方降级。
/// UIGlassEffectStyle：0 = Regular，1 = Clear（Clear 才是"很透"的那个）。
///
/// 关键：不要给玻璃设 tintColor / backgroundColor / alpha。
/// 苹果明确要求玻璃靠"调制光的弯曲"来 materialize，实色填充和 alpha 淡入都会把它变成白雾。
static UIVisualEffect *CalenorMakeGlassEffect(BOOL clearStyle) {
    Class glassClass = NSClassFromString(@"UIGlassEffect");
    if (glassClass == nil) {
        return nil;
    }
    SEL factory = NSSelectorFromString(@"effectWithStyle:");
    if (![glassClass respondsToSelector:factory]) {
        return nil;
    }
    NSInteger style = clearStyle ? 1 : 0;
    UIVisualEffect *(*send)(id, SEL, NSInteger) = (UIVisualEffect *(*)(id, SEL, NSInteger))objc_msgSend;
    UIVisualEffect *effect = send(glassClass, factory, style);
    if (effect == nil) {
        return nil;
    }

    // 只开交互（按下时玻璃会自己弹一下、提亮），不设 tintColor
    SEL setInteractive = NSSelectorFromString(@"setInteractive:");
    if ([effect respondsToSelector:setInteractive]) {
        void (*sendBool)(id, SEL, BOOL) = (void (*)(id, SEL, BOOL))objc_msgSend;
        sendBool(effect, setInteractive, YES);
    }
    return effect;
}

/// 胶囊圆角。layer.cornerRadius 在所有版本上都生效；
/// iOS 26 上再尝试用系统原生的 cornerConfiguration（.capsule()），
/// 让玻璃按系统自己的胶囊几何渲染边缘高光。运行时查找，取不到就只保留 layer 圆角。
static void CalenorApplyCapsuleCorners(UIView *view, CGFloat height) {
    view.layer.cornerRadius = height * 0.5;
    view.layer.cornerCurve = kCACornerCurveContinuous;
    view.layer.masksToBounds = YES;

    SEL setConfiguration = NSSelectorFromString(@"setCornerConfiguration:");
    Class configurationClass = NSClassFromString(@"UICornerConfiguration");
    if (![view respondsToSelector:setConfiguration] || configurationClass == nil) {
        return;
    }

    id configuration = nil;
    SEL capsule = NSSelectorFromString(@"capsule");
    SEL capsuleWithMaximum = NSSelectorFromString(@"capsuleWithMaximumRadius:");
    if ([configurationClass respondsToSelector:capsule]) {
        configuration = ((id (*)(id, SEL))objc_msgSend)(configurationClass, capsule);
    } else if ([configurationClass respondsToSelector:capsuleWithMaximum]) {
        configuration = ((id (*)(id, SEL, id))objc_msgSend)(configurationClass, capsuleWithMaximum, nil);
    }
    if (configuration == nil) {
        return;
    }
    ((void (*)(id, SEL, id))objc_msgSend)(view, setConfiguration, configuration);
}

/// 降级：iOS 26 以下用系统材质近似，保留边缘高光与轻微提亮，避免变成一块灰板。
static UIVisualEffect *CalenorMakeFallbackEffect(void) {
    return [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterial];
}

static void CalenorApplyGlassFallbackChrome(UIView *host) {
    // 只在降级路径上补一层极淡的高光边，模拟玻璃边缘；iOS 26 原生路径不叠加任何自绘内容。
    host.layer.borderWidth = 0.5;
    host.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.32].CGColor;
}

#pragma mark - 尺寸

static inline CGFloat CalenorClamp(CGFloat value, CGFloat minValue, CGFloat maxValue) {
    if (value < minValue) { return minValue; }
    if (value > maxValue) { return maxValue; }
    return value;
}

/// 用长边判断设备类型，避免旋转时尺寸跳变。
static inline BOOL CalenorIsPadLayout(CGSize size) {
    return MAX(size.width, size.height) >= 700.0;
}

#pragma mark - 过场页控制器

@interface CalenorSplashViewController : UIViewController

@property (nonatomic, copy, nullable) void (^onReady)(void);
@property (nonatomic, copy, nullable) void (^onTap)(void);

- (void)runDismissAnimationWithCompletion:(void (^)(void))completion;
- (void)cancelPendingWork;

@end

@implementation CalenorSplashViewController {
    UIImageView *_logoView;
    UILabel *_welcomeLabel;
    UIView *_dimView;
    UIVisualEffectView *_glassView;
    UILabel *_titleLabel;
    UIView *_hairlineTrackView;
    UIView *_hairlineView;

    NSLayoutConstraint *_logoWidthConstraint;
    NSLayoutConstraint *_logoLeadingConstraint;
    NSLayoutConstraint *_logoTopConstraint;
    NSLayoutConstraint *_capsuleWidthConstraint;
    NSLayoutConstraint *_capsuleHeightConstraint;
    NSLayoutConstraint *_capsuleBottomConstraint;
    NSLayoutConstraint *_hairlineWidthConstraint;

    UITapGestureRecognizer *_tapRecognizer;
    UIVisualEffect *_glassEffect;

    BOOL _ready;
    NSUInteger _generation;
    CGSize _appliedSize;
    BOOL _appliedPad;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor clearColor];
    self.view.userInteractionEnabled = YES;

    [self buildLogo];
    [self buildGlass];
    [self buildWelcome];

    _tapRecognizer = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleTap:)];
    _tapRecognizer.enabled = NO;
    [_glassView addGestureRecognizer:_tapRecognizer];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self applyMetrics];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self runEnterSequence];
}

#pragma mark - 搭建

- (void)buildLogo {
    UIImage *logo = CalenorLoadImageNamed(@"calenor_logo");
    if (logo == nil) {
        return;
    }
    _logoView = [[UIImageView alloc] initWithImage:logo];
    _logoView.translatesAutoresizingMaskIntoConstraints = NO;
    _logoView.contentMode = UIViewContentModeScaleAspectFit;
    _logoView.alpha = 0.0;
    _logoView.transform = CGAffineTransformMakeTranslation(0.0, -10.0);
    [self.view addSubview:_logoView];

    _logoWidthConstraint = [_logoView.widthAnchor constraintEqualToConstant:kCalenorLogoWidthMin];
    _logoLeadingConstraint = [_logoView.leadingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor
                                                                    constant:kCalenorLogoInsetPad];
    _logoTopConstraint = [_logoView.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor
                                                            constant:kCalenorLogoInsetPad];
    // 高度由宽高比推出，避免和图片固有尺寸打架
    CGFloat aspect = logo.size.height / MAX(logo.size.width, 1.0);
    NSLayoutConstraint *aspectConstraint = [_logoView.heightAnchor constraintEqualToAnchor:_logoView.widthAnchor
                                                                               multiplier:aspect];
    [NSLayoutConstraint activateConstraints:@[
        _logoLeadingConstraint,
        _logoTopConstraint,
        _logoWidthConstraint,
        aspectConstraint,
    ]];
}

- (void)buildGlass {
    // 可选暗化层（默认 alpha 0，不生效）：夹在背景和玻璃之间，压暗玻璃要折射的画面
    _dimView = [[UIView alloc] init];
    _dimView.translatesAutoresizingMaskIntoConstraints = NO;
    _dimView.backgroundColor = [UIColor colorWithWhite:0.0 alpha:kCalenorGlassDimAlpha];
    _dimView.userInteractionEnabled = NO;
    _dimView.alpha = 0.0;
    _dimView.layer.cornerCurve = kCACornerCurveContinuous;
    _dimView.layer.masksToBounds = YES;
    [self.view addSubview:_dimView];

    _glassView = [[UIVisualEffectView alloc] initWithEffect:nil];
    _glassView.translatesAutoresizingMaskIntoConstraints = NO;
    // 不设 backgroundColor、不设 alpha、不设 tintColor：这三样都会把玻璃变成白雾
    _glassView.transform = CGAffineTransformMakeTranslation(0.0, 24.0);
    [self.view addSubview:_glassView];

    _capsuleWidthConstraint = [_glassView.widthAnchor constraintEqualToConstant:kCalenorCapsuleWidthMin];
    _capsuleHeightConstraint = [_glassView.heightAnchor constraintEqualToConstant:kCalenorCapsuleHeightPhone];
    _capsuleBottomConstraint = [_glassView.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor
                                                                      constant:-kCalenorCapsuleBottomPhone];
    [NSLayoutConstraint activateConstraints:@[
        [_glassView.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        _capsuleBottomConstraint,
        _capsuleWidthConstraint,
        _capsuleHeightConstraint,

        [_dimView.centerXAnchor constraintEqualToAnchor:_glassView.centerXAnchor],
        [_dimView.bottomAnchor constraintEqualToAnchor:_glassView.bottomAnchor],
        [_dimView.widthAnchor constraintEqualToAnchor:_glassView.widthAnchor],
        [_dimView.heightAnchor constraintEqualToAnchor:_glassView.heightAnchor],
    ]];

    // 轨道：整条常驻，提示进度条的全长
    _hairlineTrackView = [[UIView alloc] init];
    _hairlineTrackView.translatesAutoresizingMaskIntoConstraints = NO;
    _hairlineTrackView.backgroundColor = [UIColor colorWithWhite:1.0 alpha:kCalenorHairlineTrackAlpha];
    _hairlineTrackView.layer.cornerRadius = kCalenorHairlineHeight * 0.5;
    _hairlineTrackView.layer.masksToBounds = YES;
    _hairlineTrackView.alpha = 0.0;
    [_glassView.contentView addSubview:_hairlineTrackView];

    // 填充：从左向右走
    _hairlineView = [[UIView alloc] init];
    _hairlineView.translatesAutoresizingMaskIntoConstraints = NO;
    _hairlineView.backgroundColor = [UIColor colorWithWhite:1.0 alpha:kCalenorHairlineFillAlpha];
    _hairlineView.layer.cornerRadius = kCalenorHairlineHeight * 0.5;
    _hairlineView.layer.masksToBounds = YES;
    _hairlineView.alpha = 0.0;
    [_glassView.contentView addSubview:_hairlineView];

    _hairlineWidthConstraint = [_hairlineView.widthAnchor constraintEqualToConstant:0.0];
    [NSLayoutConstraint activateConstraints:@[
        [_hairlineTrackView.leadingAnchor constraintEqualToAnchor:_glassView.contentView.leadingAnchor constant:kCalenorHairlineInset],
        [_hairlineTrackView.trailingAnchor constraintEqualToAnchor:_glassView.contentView.trailingAnchor constant:-kCalenorHairlineInset],
        [_hairlineTrackView.centerYAnchor constraintEqualToAnchor:_glassView.contentView.centerYAnchor],
        [_hairlineTrackView.heightAnchor constraintEqualToConstant:kCalenorHairlineHeight],

        [_hairlineView.leadingAnchor constraintEqualToAnchor:_glassView.contentView.leadingAnchor constant:kCalenorHairlineInset],
        [_hairlineView.centerYAnchor constraintEqualToAnchor:_glassView.contentView.centerYAnchor],
        [_hairlineView.heightAnchor constraintEqualToConstant:kCalenorHairlineHeight],
        _hairlineWidthConstraint,
    ]];

    _titleLabel = [[UILabel alloc] init];
    _titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _titleLabel.textAlignment = NSTextAlignmentCenter;
    _titleLabel.textColor = [UIColor whiteColor];
    _titleLabel.alpha = 0.0;
    _titleLabel.transform = CGAffineTransformMakeScale(0.9, 0.9);
    [_glassView.contentView addSubview:_titleLabel];
    [NSLayoutConstraint activateConstraints:@[
        [_titleLabel.centerXAnchor constraintEqualToAnchor:_glassView.contentView.centerXAnchor],
        [_titleLabel.centerYAnchor constraintEqualToAnchor:_glassView.contentView.centerYAnchor],
    ]];
}

- (void)buildWelcome {
    _welcomeLabel = [[UILabel alloc] init];
    _welcomeLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _welcomeLabel.textAlignment = NSTextAlignmentCenter;
    _welcomeLabel.textColor = [UIColor whiteColor];
    _welcomeLabel.alpha = 0.0;
    _welcomeLabel.layer.shadowColor = [UIColor blackColor].CGColor;
    _welcomeLabel.layer.shadowOpacity = 0.35;
    _welcomeLabel.layer.shadowRadius = 8.0;
    _welcomeLabel.layer.shadowOffset = CGSizeMake(0.0, 1.0);
    [self.view addSubview:_welcomeLabel];

    [NSLayoutConstraint activateConstraints:@[
        [_welcomeLabel.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [_welcomeLabel.bottomAnchor constraintEqualToAnchor:_glassView.topAnchor constant:-kCalenorWelcomeGap],
    ]];
}

#pragma mark - 尺寸与排版

- (void)applyMetrics {
    CGSize size = self.view.bounds.size;
    if (size.width <= 0.0 || size.height <= 0.0) {
        return;
    }
    BOOL pad = CalenorIsPadLayout(size);
    // 尺寸没变就不重复计算和重建富文本，避免动画期间反复触发 layout 时白做功
    if (CGSizeEqualToSize(size, _appliedSize) && pad == _appliedPad) {
        return;
    }
    _appliedSize = size;
    _appliedPad = pad;
    CGFloat inset = pad ? kCalenorLogoInsetPad : kCalenorLogoInsetPhone;

    if (_logoView != nil) {
        CGFloat logoWidth = CalenorClamp(size.width * kCalenorLogoWidthRatio,
                                         kCalenorLogoWidthMin, kCalenorLogoWidthMax);
        _logoWidthConstraint.constant = logoWidth;
        _logoLeadingConstraint.constant = inset;
        _logoTopConstraint.constant = inset;
    }

    CGFloat capsuleWidth = CalenorClamp(size.width * kCalenorCapsuleWidthRatio,
                                        kCalenorCapsuleWidthMin, kCalenorCapsuleWidthMax);
    CGFloat capsuleHeight = pad ? kCalenorCapsuleHeightPad : kCalenorCapsuleHeightPhone;
    _capsuleWidthConstraint.constant = capsuleWidth;
    _capsuleHeightConstraint.constant = capsuleHeight;
    _capsuleBottomConstraint.constant = -(pad ? kCalenorCapsuleBottomPad : kCalenorCapsuleBottomPhone);
    CalenorApplyCapsuleCorners(_glassView, capsuleHeight);   // 真胶囊：圆角 = 高 / 2
    _dimView.layer.cornerRadius = capsuleHeight * 0.5;

    CGFloat titleSize = pad ? kCalenorCapsuleTitlePad : kCalenorCapsuleTitlePhone;
    UIFont *titleFont = [UIFont systemFontOfSize:titleSize weight:UIFontWeightMedium];
    _titleLabel.attributedText = [[NSAttributedString alloc] initWithString:kCalenorTitleText
                                                                attributes:@{
        NSFontAttributeName: titleFont,
        NSForegroundColorAttributeName: [UIColor whiteColor],
        NSKernAttributeName: @(kCalenorCapsuleKern),
    }];

    CGFloat welcomeSize = pad ? kCalenorWelcomeFontPad : kCalenorWelcomeFontPhone;
    UIFont *welcomeFont = [UIFont systemFontOfSize:welcomeSize weight:UIFontWeightLight];
    _welcomeLabel.attributedText = [[NSAttributedString alloc] initWithString:kCalenorWelcomeText
                                                                   attributes:@{
        NSFontAttributeName: welcomeFont,
        NSForegroundColorAttributeName: [UIColor whiteColor],
        NSKernAttributeName: @(kCalenorWelcomeKern),
    }];
}

#pragma mark - 动画

- (void)runEnterSequence {
    _generation += 1;
    NSUInteger generation = _generation;

    _glassEffect = CalenorMakeGlassEffect(kCalenorGlassUseClearStyle);
    BOOL usingNativeGlass = (_glassEffect != nil);
    if (!usingNativeGlass) {
        _glassEffect = CalenorMakeFallbackEffect();
    }

    // 1) 胶囊 materialize + 从下方 spring 浮起（响应快、阻尼适中、不过冲）
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kCalenorEnterDelay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (generation != self->_generation) { return; }
        [UIView animateWithDuration:kCalenorEnterDuration
                              delay:0.0
             usingSpringWithDamping:0.82
              initialSpringVelocity:0.0
                            options:UIViewAnimationOptionCurveEaseOut
                         animations:^{
            // 在动画 block 里赋值 effect，系统自动播放 materialize（调制光的弯曲，而不是淡入）
            self->_glassView.effect = self->_glassEffect;
            if (!usingNativeGlass) {
                CalenorApplyGlassFallbackChrome(self->_glassView);
            }
            self->_dimView.alpha = 1.0;
            self->_glassView.transform = CGAffineTransformIdentity;
        } completion:nil];
    });

    // 2) 字标淡入
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((kCalenorEnterDelay + 0.10) * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (generation != self->_generation) { return; }
        [UIView animateWithDuration:0.5
                              delay:0.0
             usingSpringWithDamping:0.9
              initialSpringVelocity:0.0
                            options:UIViewAnimationOptionCurveEaseOut
                         animations:^{
            self->_logoView.alpha = 1.0;
            self->_logoView.transform = CGAffineTransformIdentity;
        } completion:nil];
    });

    // 3) 欢迎语：淡入 → 2.8 秒时淡出
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kCalenorWelcomeInDelay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (generation != self->_generation) { return; }
        [UIView animateWithDuration:kCalenorWelcomeInDur
                              delay:0.0
                            options:UIViewAnimationOptionCurveEaseOut
                         animations:^{
            self->_welcomeLabel.alpha = kCalenorWelcomeAlpha;
        } completion:nil];
    });

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kCalenorWelcomeLifetime * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (generation != self->_generation) { return; }
        [UIView animateWithDuration:kCalenorWelcomeOutDur
                              delay:0.0
                            options:UIViewAnimationOptionCurveEaseInOut
                         animations:^{
            self->_welcomeLabel.alpha = 0.0;
        } completion:nil];
    });

    // 4) 进度条：轨道先显形，填充从左走到右
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kCalenorProgressDelay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (generation != self->_generation) { return; }
        [self.view layoutIfNeeded];
        CGFloat travel = self->_capsuleWidthConstraint.constant - kCalenorHairlineInset * 2.0;
        self->_hairlineWidthConstraint.constant = 0.0;
        [self.view layoutIfNeeded];
        self->_hairlineWidthConstraint.constant = travel;
        [UIView animateWithDuration:kCalenorProgressDuration
                              delay:0.0
                            options:UIViewAnimationOptionCurveEaseInOut
                         animations:^{
            self->_hairlineTrackView.alpha = 1.0;
            self->_hairlineView.alpha = 1.0;
            [self.view layoutIfNeeded];
        } completion:^(BOOL finished) {
            if (generation != self->_generation) { return; }
            [self finishLoading];
        }];
    });
}

/// 进度走满：停一下 → 进度条向中心收拢并淡出 → "启动游戏"从中心展开 → 胶囊横向呼吸一次。
/// 标题完全出现后才允许点击，避免在文字还没显形时就响应触摸。
- (void)finishLoading {
    // 进度条向中心收拢（transform 的锚点在中心，scaleX→0 就是往中间收）
    [UIView animateWithDuration:kCalenorBarFadeOut
                          delay:kCalenorProgressHold
                        options:UIViewAnimationOptionCurveEaseInOut
                     animations:^{
        self->_hairlineTrackView.alpha = 0.0;
        self->_hairlineView.transform = CGAffineTransformMakeScale(0.0, 1.0);
        self->_hairlineView.alpha = 0.0;
    } completion:^(BOOL finished) {
        self->_hairlineView.transform = CGAffineTransformIdentity;
    }];

    // 标题接在收拢之后，从中心展开
    [UIView animateWithDuration:kCalenorTitleInDur
                          delay:kCalenorProgressHold + kCalenorTitleInDelay
         usingSpringWithDamping:0.86
          initialSpringVelocity:0.0
                        options:UIViewAnimationOptionCurveEaseOut
                     animations:^{
        self->_titleLabel.alpha = 1.0;
        self->_titleLabel.transform = CGAffineTransformIdentity;
    } completion:^(BOOL finished) {
        self->_ready = YES;
        self->_tapRecognizer.enabled = YES;
        if (self.onReady != nil) {
            self.onReady();
        }
    }];

    // 胶囊横向呼吸一次，作为"可以点了"的信号
    [UIView animateWithDuration:0.5
                          delay:kCalenorProgressHold
         usingSpringWithDamping:0.7
          initialSpringVelocity:0.0
                        options:UIViewAnimationOptionCurveEaseOut
                     animations:^{
        self->_glassView.transform = CGAffineTransformMakeScale(1.04, 1.0);
    } completion:^(BOOL finished) {
        [UIView animateWithDuration:0.4
                              delay:0.0
             usingSpringWithDamping:0.85
              initialSpringVelocity:0.0
                            options:UIViewAnimationOptionCurveEaseOut
                         animations:^{
            self->_glassView.transform = CGAffineTransformIdentity;
        } completion:nil];
    }];
}

- (void)handleTap:(UITapGestureRecognizer *)recognizer {
    if (!_ready) {
        return;
    }
    _tapRecognizer.enabled = NO;
    // 按压反馈：先压一下，再退场
    [UIView animateWithDuration:kCalenorPressDuration
                          delay:0.0
         usingSpringWithDamping:0.7
          initialSpringVelocity:0.0
                        options:UIViewAnimationOptionCurveEaseOut
                     animations:^{
        self->_glassView.transform = CGAffineTransformMakeScale(0.96, 0.96);
    } completion:^(BOOL finished) {
        if (self.onTap != nil) {
            self.onTap();
        }
    }];
}

- (void)cancelPendingWork {
    _generation += 1;   // 让所有排队的 dispatch_after 块在执行时自行退出
}

- (void)runDismissAnimationWithCompletion:(void (^)(void))completion {
    [self cancelPendingWork];
    // 退场：胶囊向上升起并 dematerialize，字标与欢迎语跟着上浮淡出。
    // 窗口本身是透明的，所以玻璃溶解后，游戏登录页是"显形"而不是被切走。
    [UIView animateWithDuration:kCalenorDismissDuration
                          delay:0.0
                        options:UIViewAnimationOptionCurveEaseInOut
                     animations:^{
        // 在动画 block 里把 effect 置 nil，系统播放 dematerialize 退场动画
        self->_glassView.effect = nil;
        self->_glassView.transform = CGAffineTransformMakeTranslation(0.0, -16.0);
        self->_dimView.alpha = 0.0;
        self->_logoView.transform = CGAffineTransformMakeTranslation(0.0, -10.0);
        self->_logoView.alpha = 0.0;
        self->_welcomeLabel.transform = CGAffineTransformMakeTranslation(0.0, -10.0);
        self->_welcomeLabel.alpha = 0.0;
    } completion:^(BOOL finished) {
        if (completion != nil) {
            completion();
        }
    }];
}

#pragma mark - 控制器行为

- (BOOL)shouldAutorotate {
    return YES;
}

- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    return UIInterfaceOrientationMaskAll;
}

- (UIRectEdge)preferredScreenEdgesDeferringSystemGestures {
    return UIRectEdgeAll;
}

@end

#pragma mark - 管理器

@interface CalenorSplash ()
@property (nonatomic, strong, nullable) UIWindow *window;
@property (nonatomic, strong, nullable) UIView *attachedView;
@property (nonatomic, strong, nullable) CalenorSplashViewController *controller;
@property (nonatomic, assign) BOOL shown;
@property (nonatomic, assign) BOOL finished;
- (void)dismiss;
@end

@implementation CalenorSplash

+ (instancetype)shared {
    static CalenorSplash *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[CalenorSplash alloc] init];
    });
    return instance;
}

- (void)startIfNeeded {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self presentIfPossible];
    });
}

#pragma mark - 展示

- (UIWindowScene *)activeWindowScene {
    NSSet<UIScene *> *scenes = UIApplication.sharedApplication.connectedScenes;
    UIWindowScene *inactive = nil;
    for (UIScene *scene in scenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) {
            continue;
        }
        UIWindowScene *windowScene = (UIWindowScene *)scene;
        if (windowScene.activationState == UISceneActivationStateForegroundActive) {
            return windowScene;
        }
        if (windowScene.activationState == UISceneActivationStateForegroundInactive && inactive == nil) {
            inactive = windowScene;
        }
    }
    return inactive;
}

- (void)presentIfPossible {
    if (self.shown || self.finished) {
        return;
    }

    UIWindowScene *scene = [self activeWindowScene];
    if (scene == nil) {
        // 场景还没就绪：等前台激活再试一次，不起定时器
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleSceneBecameActive:)
                                                     name:UISceneDidActivateNotification
                                                   object:nil];
        return;
    }

    CalenorSplashViewController *controller = [[CalenorSplashViewController alloc] init];
    self.controller = controller;

    __weak CalenorSplash *weakSelf = self;
    controller.onTap = ^{
        [weakSelf dismiss];
    };

    if (kCalenorAttachToHostWindow) {
        UIWindow *host = [self hostWindowInScene:scene];
        if (host == nil) {
            // 宿主 window 还没建好：等它出现再挂
            [[NSNotificationCenter defaultCenter] addObserver:self
                                                     selector:@selector(handleSceneBecameActive:)
                                                         name:UIWindowDidBecomeVisibleNotification
                                                       object:nil];
            return;
        }
        self.shown = YES;
        [self attachControllerViewToWindow:host];
    } else {
        self.shown = YES;
        UIWindow *window = [[UIWindow alloc] initWithWindowScene:scene];
        window.frame = scene.coordinateSpace.bounds;
        window.backgroundColor = [UIColor clearColor];
        window.windowLevel = [self resolvedWindowLevel];
        window.rootViewController = controller;
        // 不调用 makeKeyAndVisible：保持宿主的 key window 不变，避免抢焦点和键盘行为异常
        window.hidden = NO;
        self.window = window;
    }

    [self registerKeepOnTopObservers];
}

/// 宿主 window：同场景里可见、level 最高、且不是我们自己的那个。
- (UIWindow *)hostWindowInScene:(UIWindowScene *)scene {
    UIWindow *best = nil;
    for (UIWindow *window in scene.windows) {
        if (window == self.window || window.hidden) {
            continue;
        }
        if (best == nil || window.windowLevel > best.windowLevel) {
            best = window;
        }
    }
    return best;
}

/// 我们的 windowLevel：不低于默认值，并且始终比场景里已有的任何窗口高 1，
/// 这样即使游戏（或别的插件）自己开了更高 level 的窗口，也盖不过我们。
- (CGFloat)resolvedWindowLevel {
    CGFloat level = kCalenorWindowLevel;
    UIWindowScene *scene = [self activeWindowScene];
    for (UIWindow *window in scene.windows) {
        if (window == self.window) {
            continue;
        }
        if (window.windowLevel + 1.0 > level) {
            level = window.windowLevel + 1.0;
        }
    }
    return level;
}

- (void)attachControllerViewToWindow:(UIWindow *)host {
    UIView *view = self.controller.view;
    view.translatesAutoresizingMaskIntoConstraints = NO;
    [host addSubview:view];
    [NSLayoutConstraint activateConstraints:@[
        [view.topAnchor constraintEqualToAnchor:host.topAnchor],
        [view.leadingAnchor constraintEqualToAnchor:host.leadingAnchor],
        [view.trailingAnchor constraintEqualToAnchor:host.trailingAnchor],
        [view.bottomAnchor constraintEqualToAnchor:host.bottomAnchor],
    ]];
    [host bringSubviewToFront:view];
    self.attachedView = view;
}

- (void)handleSceneBecameActive:(NSNotification *)notification {
    [[NSNotificationCenter defaultCenter] removeObserver:self
                                                    name:UISceneDidActivateNotification
                                                  object:nil];
    [self presentIfPossible];
}

#pragma mark - 顶住重建

/// 宿主重建 window、或新 window 出现时，把我们的 window 重新抬到最上层。
/// 只在过场页存活期间监听，退场时全部移除。
- (void)registerKeepOnTopObservers {
    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    [center addObserver:self selector:@selector(handleWindowChange:) name:UIWindowDidBecomeVisibleNotification object:nil];
    [center addObserver:self selector:@selector(handleWindowChange:) name:UIWindowDidBecomeKeyNotification object:nil];
    [center addObserver:self selector:@selector(handleWindowChange:) name:UIApplicationDidBecomeActiveNotification object:nil];
    [center addObserver:self selector:@selector(handleWindowChange:) name:UISceneDidActivateNotification object:nil];
}

- (void)handleWindowChange:(NSNotification *)notification {
    if (self.finished) {
        return;
    }

    if (kCalenorAttachToHostWindow) {
        // 挂在宿主 window 上的模式：被移除或宿主换了窗口就重新挂一次
        UIWindowScene *scene = [self activeWindowScene];
        UIWindow *host = (scene != nil) ? [self hostWindowInScene:scene] : nil;
        if (host == nil) {
            return;
        }
        if (self.attachedView == nil) {
            if (self.controller == nil) {
                return;
            }
            [self attachControllerViewToWindow:host];
        } else if (self.attachedView.superview != host) {
            [self.attachedView removeFromSuperview];
            [self attachControllerViewToWindow:host];
        } else {
            [host bringSubviewToFront:self.attachedView];
        }
        return;
    }

    if (self.window == nil) {
        return;
    }
    if (notification.object != nil && notification.object == self.window) {
        return;
    }
    // 每次有窗口变化都重新取"场景里最高 level + 1"：
    // 别的 dylib 可能在我们之后才建窗口，固定值会被它压过去
    CGFloat targetLevel = [self resolvedWindowLevel];
    if (self.window.windowLevel < targetLevel) {
        self.window.windowLevel = targetLevel;
    }
    if (self.window.hidden) {
        self.window.hidden = NO;
    }
    if (self.window.windowScene == nil) {
        // 场景被宿主换掉：重建一次窗口
        [self rebuildWindow];
    }
}

- (void)rebuildWindow {
    UIWindowScene *scene = [self activeWindowScene];
    if (scene == nil || self.controller == nil) {
        return;
    }
    UIWindow *window = [[UIWindow alloc] initWithWindowScene:scene];
    window.frame = scene.coordinateSpace.bounds;
    window.backgroundColor = [UIColor clearColor];
    window.windowLevel = [self resolvedWindowLevel];
    window.rootViewController = self.controller;
    window.hidden = NO;
    self.window = window;
}

#pragma mark - 退场

- (void)dismiss {
    if (self.finished) {
        return;
    }
    if (self.window == nil && self.attachedView == nil) {
        return;
    }
    __weak CalenorSplash *weakSelf = self;
    [self.controller runDismissAnimationWithCompletion:^{
        [weakSelf teardown];
    }];
}

- (void)teardown {
    if (self.finished) {
        return;
    }
    self.finished = YES;
    [[NSNotificationCenter defaultCenter] removeObserver:self];

    [self.controller cancelPendingWork];
    self.controller.onReady = nil;
    self.controller.onTap = nil;

    UIWindow *window = self.window;
    window.hidden = YES;
    window.rootViewController = nil;
    self.window = nil;

    [self.attachedView removeFromSuperview];
    self.attachedView = nil;

    self.controller = nil;
    // 到这里没有任何强引用残留，没有常驻线程，没有定时器，触摸 100% 交还宿主
}

@end

#pragma mark - 注入入口

#if defined(CALENOR_SPLASH_AUTO_START) && CALENOR_SPLASH_AUTO_START
__attribute__((constructor)) static void CalenorSplashBootstrap(void) {
    @autoreleasepool {
        [[CalenorSplash shared] startIfNeeded];
    }
}
#endif
