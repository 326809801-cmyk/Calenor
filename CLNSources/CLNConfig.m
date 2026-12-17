#import "CLNConfig.h"

/// NSUserDefaults 覆盖键前缀：写入 `CLNConfig_<属性名>` 即可覆盖默认值。
static NSString *const CLNConfigPrefPrefix = @"CLNConfig_";

@implementation CLNConfig

+ (instancetype)shared {
    static CLNConfig *instance;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ instance = [[CLNConfig alloc] init]; });
    return instance;
}

#pragma mark - 取值辅助（NSUserDefaults 覆盖）

- (double)clnDoubleForKey:(NSString *)key default:(double)def {
    NSNumber *n = [NSUserDefaults.standardUserDefaults objectForKey:key];
    if (![n isKindOfClass:[NSNumber class]]) { return def; }
    return n.doubleValue;
}

- (BOOL)clnBoolForKey:(NSString *)key default:(BOOL)def {
    NSNumber *n = [NSUserDefaults.standardUserDefaults objectForKey:key];
    if (![n isKindOfClass:[NSNumber class]]) { return def; }
    return n.boolValue;
}

- (NSTimeInterval)clnIntervalForKey:(NSString *)key default:(NSTimeInterval)def {
    return (NSTimeInterval)[self clnDoubleForKey:key default:def];
}

- (CGFloat)clnFloatForKey:(NSString *)key default:(CGFloat)def {
    return (CGFloat)[self clnDoubleForKey:key default:def];
}

- (instancetype)init {
    if ((self = [super init])) {
        _wordmark = @"Calenor";
        _launchTitle = @"启动游戏";
        _welcomeText = @"欢迎您使用 CALENOR";

        _videoResource = @"calenor_launch";
        _videoExtension = @"mov";
        _videoStartTime = 2.5;
        _wordmarkFontFile = @"CalenorSerif-Black.ttf";
        _labelFontFile = @"CalenorLabel-SemiBold.otf";

        _videoAnchorY = 0.5;
        _videoIsMuted = NO;
        _videoVolume = 0.40;   // R73：启动视频背景音量固定 40，全部一致、不可调
        _videoFallbackTapDelay = 6.0;
#ifdef CLN_DISABLE_SYSTEM_GLASS
        _useSystemGlass = NO;   // 兜底版：只用自绘玻璃
#else
        _useSystemGlass = YES;
#endif

        // R49：左上角标改回“精致小标”——旧值按屏高 10.4% 算在 iPad 上是 92pt，视觉像一张大标题贴在黑边上。
        // R71：左上角字标再大一点点（0.104→0.114），并增强液态玻璃质感
        _wordmarkFontRatio = 0.114;
        _wordmarkFontMin = 28;
        _wordmarkFontMax = 136;
        _wordmarkLeftRatio = 0.032;
        _wordmarkTopRatio = 0.038;

        // R71：启动游戏胶囊 + 齿轮整体再大 0.2cm（~10pt），齿轮位置再右移 0.2cm
        _capsuleHeightRatio = 0.108;
        _capsuleHeightMin = 54;
        _capsuleHeightMax = 60;
        _capsulePaddingRatio = 0.90;
        _capsuleCornerRatio = 0.33; // R60：比 R57 再方一点（0.40→0.33），仍保持圆润连续圆角
        _capsuleLeftRatio = 0.042;
        _capsuleBottomRatio = 0.044;
        _capsuleTitleSize = 16; // R71：随胶囊放大 0.2cm，字号 14→16
        _capsuleTitleTracking = 2.6;
        _capsuleHaloEnabled = YES;

        _welcomeCenterXRatio = 0.50;
        _welcomeCenterYRatio = 0.753;
        _welcomeFontRatio = 0.036;
        _welcomeFontMin = 13;
        _welcomeFontMax = 26;
        _welcomeAlpha = 0.55;
        _welcomeFadeIn = 0.6;
        _welcomeHold = 2.8;
        _welcomeFadeOut = 0.8;

        _loadMinDuration = 1.0;
        _loadMaxDuration = 2.4;   // 阶段 1 总时长以 clnStage1Duration 为准，此键保留兼容
        _loadingWordmarkFontRatio = 0.185;
        _loadingWordmarkFontMax = 240;
        _loadingWordmarkCenterYRatio = 0.46;
        _loadingBarWidthRatio = 0.52;
        _loadingBarHeight = 8;
        _loadingBarCenterYRatio = 0.62;

        _focusPullDuration = 0.7;
        _wordmarkFlyDuration = 0.68;   // 阶段 2：字标飞角标 620ms，cubic-bezier(0.333,1,0.667,1)
        _capsuleMorphDuration = 0.44;   // 阶段 2：细线收拢变胶囊 0.50s，一条 CA 关键帧
        _welcomeDelay = 0.50;
        _revealExpandDuration = 1.18;    // R71：铺开动画 +0.54s（0.64→1.18），更有仪式感但不冗长
        _revealHold = 0.04;
        _revealFadeDuration = 0.24;
        _revealCollapseDuration = 0.34; // R57：-0.02s

        // —— R32 触控保险 / 超时强拆 ——
        _launchWindowTimeoutSeconds = 20.0;
        _fallbackTapOnWindow = YES;
        _transitionOverlap = 0.15;

        // —— R32 失焦段呼吸浮动 ——
        _loadBreathEnabled = YES;
        _loadBreathPeriod = 3.4;            // 周期 ≥3s
        _loadBreathScaleAmplitude = 0.014;
        _loadBreathAlphaAmplitude = 0.04;

        // —— R32 对焦交叉淡化 ——
        _focusCrossfadeDuration = 0.5;

        // —— R32 铺开扫光 ——
        _revealSweepEnabled = YES;
        _revealSweepDuration = 0.46;         // R57：扫光更快更有动感（原 0.58）
        _revealSweepPeakAlpha = 0.18;       // R57：峰值略抬，仍克制（≤0.18）
        _revealSweepDelay = 0.04;

        // —— R32C 阶段机硬超时 / 诊断 / 后台模糊 ——
        _clnPhaseHardTimeoutExtra = 1.0;        // loadMaxDuration + 1.0s 无条件推进
        _clnPresenterWatchdogExtra = 2.0;       // presenter 看门狗 loadMaxDuration + 2.0s
        _clnDiagnosticOverlayEnabled = NO;
        _clnDropFrameInterval = 1.5 / 60.0;    // >1.5 帧间隔记一次掉帧
        _clnBlurCacheEnabled = YES;
        _clnFullscreenFallbackControl = YES;

        // —— R32C 动效时间轴 ——
        _clnStage1Duration = 3.1;               // R71：加载总时长缩短 1.5s（4.6→3.1），横条约 2.48s 走完
        _clnGlowBloomDuration = 0.8;
        _clnGlowBloomPeak = 0.18;
        _clnLineGrowDuration = 0.48;
        _clnWordmarkGrowDuration = 0.66;
        _clnBarAppearDelay = 0.50;
        _clnBarAccelerateEnd = 0.58;
        _clnStage1SettleScale = 0.985;
        _clnStage1SettleDuration = 0.12;
        _clnCharStagger = 0.032;
        _clnPressDuration = 0.10;
        _clnPressScale = 0.94;
        _clnRippleDuration = 0.9;
        _clnRipplePeakAlpha = 0.34;
        _clnGlassExpandDuration = 0.68;
        _clnFlashDuration = 0.5;
        _clnFlashBrightness = 0.07;
        _clnWhooshDuration = 0.4;
        _clnWhooshVolume = 0.25;

        _revealCollapseToLine = YES;
        _wordmarkSheenEnabled = YES;
        _staggeredTextEnabled = YES;
        _progressHeadEnabled = YES;
        _focusBloomEnabled = YES;

        [self applyUserDefaultsOverrides];
    }
    return self;
}

/// 把 NSUserDefaults 里写过的键覆盖到默认值；未写过的键保持默认。
/// 键名规则：`CLNConfig_` + 属性名（与头文件注释一致）。
- (void)applyUserDefaultsOverrides {
    NSString *(^key)(NSString *) = ^NSString *(NSString *name) {
        return [CLNConfigPrefPrefix stringByAppendingString:name];
    };

    _videoFallbackTapDelay = [self clnIntervalForKey:key(@"videoFallbackTapDelay") default:_videoFallbackTapDelay];
    _launchWindowTimeoutSeconds = [self clnIntervalForKey:key(@"launchWindowTimeoutSeconds") default:_launchWindowTimeoutSeconds];
    _fallbackTapOnWindow = [self clnBoolForKey:key(@"fallbackTapOnWindow") default:_fallbackTapOnWindow];
    _transitionOverlap = [self clnIntervalForKey:key(@"transitionOverlap") default:_transitionOverlap];

    _loadBreathEnabled = [self clnBoolForKey:key(@"loadBreathEnabled") default:_loadBreathEnabled];
    _loadBreathPeriod = [self clnIntervalForKey:key(@"loadBreathPeriod") default:_loadBreathPeriod];
    _loadBreathScaleAmplitude = [self clnFloatForKey:key(@"loadBreathScaleAmplitude") default:_loadBreathScaleAmplitude];
    _loadBreathAlphaAmplitude = [self clnFloatForKey:key(@"loadBreathAlphaAmplitude") default:_loadBreathAlphaAmplitude];

    _focusCrossfadeDuration = [self clnIntervalForKey:key(@"focusCrossfadeDuration") default:_focusCrossfadeDuration];

    _revealExpandDuration = [self clnIntervalForKey:key(@"revealExpandDuration") default:_revealExpandDuration];
    _revealHold = [self clnIntervalForKey:key(@"revealHold") default:_revealHold];
    _revealFadeDuration = [self clnIntervalForKey:key(@"revealFadeDuration") default:_revealFadeDuration];
    _revealCollapseDuration = [self clnIntervalForKey:key(@"revealCollapseDuration") default:_revealCollapseDuration];
    _revealSweepEnabled = [self clnBoolForKey:key(@"revealSweepEnabled") default:_revealSweepEnabled];
    _revealSweepDuration = [self clnIntervalForKey:key(@"revealSweepDuration") default:_revealSweepDuration];
    _revealSweepPeakAlpha = [self clnFloatForKey:key(@"revealSweepPeakAlpha") default:_revealSweepPeakAlpha];
    _revealSweepDelay = [self clnIntervalForKey:key(@"revealSweepDelay") default:_revealSweepDelay];

    // R32C 阶段机 / 诊断 / 后台模糊覆盖
    _clnPhaseHardTimeoutExtra = [self clnIntervalForKey:key(@"clnPhaseHardTimeoutExtra") default:_clnPhaseHardTimeoutExtra];
    _clnPresenterWatchdogExtra = [self clnIntervalForKey:key(@"clnPresenterWatchdogExtra") default:_clnPresenterWatchdogExtra];
    _clnDiagnosticOverlayEnabled = [self clnBoolForKey:key(@"clnDiagnosticOverlayEnabled") default:_clnDiagnosticOverlayEnabled];
    _clnDropFrameInterval = [self clnDoubleForKey:key(@"clnDropFrameInterval") default:_clnDropFrameInterval];
    _clnBlurCacheEnabled = [self clnBoolForKey:key(@"clnBlurCacheEnabled") default:_clnBlurCacheEnabled];
    _clnFullscreenFallbackControl = [self clnBoolForKey:key(@"clnFullscreenFallbackControl") default:_clnFullscreenFallbackControl];

    _clnStage1Duration = [self clnIntervalForKey:key(@"clnStage1Duration") default:_clnStage1Duration];
    _clnGlowBloomDuration = [self clnIntervalForKey:key(@"clnGlowBloomDuration") default:_clnGlowBloomDuration];
    _clnGlowBloomPeak = [self clnFloatForKey:key(@"clnGlowBloomPeak") default:_clnGlowBloomPeak];
    _clnLineGrowDuration = [self clnIntervalForKey:key(@"clnLineGrowDuration") default:_clnLineGrowDuration];
    _clnWordmarkGrowDuration = [self clnIntervalForKey:key(@"clnWordmarkGrowDuration") default:_clnWordmarkGrowDuration];
    _clnBarAppearDelay = [self clnIntervalForKey:key(@"clnBarAppearDelay") default:_clnBarAppearDelay];
    _clnBarAccelerateEnd = [self clnFloatForKey:key(@"clnBarAccelerateEnd") default:_clnBarAccelerateEnd];
    _clnStage1SettleScale = [self clnFloatForKey:key(@"clnStage1SettleScale") default:_clnStage1SettleScale];
    _clnStage1SettleDuration = [self clnIntervalForKey:key(@"clnStage1SettleDuration") default:_clnStage1SettleDuration];
    _clnCharStagger = [self clnIntervalForKey:key(@"clnCharStagger") default:_clnCharStagger];
    _clnPressDuration = [self clnIntervalForKey:key(@"clnPressDuration") default:_clnPressDuration];
    _clnPressScale = [self clnFloatForKey:key(@"clnPressScale") default:_clnPressScale];
    _clnRippleDuration = [self clnIntervalForKey:key(@"clnRippleDuration") default:_clnRippleDuration];
    _clnRipplePeakAlpha = [self clnFloatForKey:key(@"clnRipplePeakAlpha") default:_clnRipplePeakAlpha];
    _clnGlassExpandDuration = [self clnIntervalForKey:key(@"clnGlassExpandDuration") default:_clnGlassExpandDuration];
    _clnFlashDuration = [self clnIntervalForKey:key(@"clnFlashDuration") default:_clnFlashDuration];
    _clnFlashBrightness = [self clnFloatForKey:key(@"clnFlashBrightness") default:_clnFlashBrightness];
    _clnWhooshDuration = [self clnIntervalForKey:key(@"clnWhooshDuration") default:_clnWhooshDuration];
    _clnWhooshVolume = [self clnFloatForKey:key(@"clnWhooshVolume") default:_clnWhooshVolume];

    // 兜底：周期/时长必须为正，峰值透明度钳制在 0~0.18
    if (_loadBreathPeriod < 1.0) { _loadBreathPeriod = 3.4; }
    if (_launchWindowTimeoutSeconds < 5.0) { _launchWindowTimeoutSeconds = 20.0; }
    if (_revealSweepPeakAlpha < 0.0) { _revealSweepPeakAlpha = 0.0; }
    if (_revealSweepPeakAlpha > 0.18) { _revealSweepPeakAlpha = 0.18; }
    if (_clnStage1Duration < 2.0) { _clnStage1Duration = 3.1; }
    if (_clnStage1Duration > 5.0) { _clnStage1Duration = 5.0; }
    if (_clnDropFrameInterval <= 0.0) { _clnDropFrameInterval = 1.5 / 60.0; }
}

/// 暖白 #FDFCF8：界面白字/高光统一走这里，禁止纯白 #FFFFFF。
- (UIColor *)clnWarmWhite {
    return [UIColor colorWithRed:0.992 green:0.988 blue:0.973 alpha:1.0];
}

@end
