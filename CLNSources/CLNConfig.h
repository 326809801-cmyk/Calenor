#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 所有可调参数集中在这里，改属性就能微调布局与节奏，不用动其它文件。
///
/// 覆盖方式：写入 NSUserDefaults 标准域，键名 = `CLNConfig_<属性名>`（见 .m 里的 apply 段），
/// 例如 `CLNConfig_revealExpandDuration = 1.2` 即可把铺开时长覆盖为 1.2s。
/// 未写过的键一律走这里的默认值。
@interface CLNConfig : NSObject

+ (instancetype)shared;

// 文案
@property (nonatomic, copy) NSString *wordmark;        // "Calenor"
@property (nonatomic, copy) NSString *launchTitle;     // "启动游戏"
@property (nonatomic, copy) NSString *welcomeText;     // "欢迎您使用 CALENOR"

// 资源（都在 CalenorLaunch.bundle 里）
@property (nonatomic, copy) NSString *videoResource;   // 不带扩展名
@property (nonatomic, copy) NSString *videoExtension;
@property (nonatomic) NSTimeInterval videoStartTime;   // 视频从这一秒起播，加载页底图取同一帧
@property (nonatomic, copy) NSString *wordmarkFontFile;
@property (nonatomic, copy) NSString *labelFontFile;

// 视频
@property (nonatomic) CGFloat videoAnchorY;            // 0 顶部对齐，0.5 居中，1 底部对齐
@property (nonatomic) BOOL videoIsMuted;
@property (nonatomic) CGFloat videoVolume;                 // 0~1，默认 0.55
/// 视频页停留超过该秒数后，任意位置点击都视为「启动游戏」兜底（秒，默认 6.0）
@property (nonatomic) NSTimeInterval videoFallbackTapDelay;
/// 是否使用 iOS 26 的系统液态玻璃；关掉就全部走自绘玻璃
@property (nonatomic) BOOL useSystemGlass;

// 左上角标
@property (nonatomic) CGFloat wordmarkFontRatio;
@property (nonatomic) CGFloat wordmarkFontMin;
@property (nonatomic) CGFloat wordmarkFontMax;
@property (nonatomic) CGFloat wordmarkLeftRatio;
@property (nonatomic) CGFloat wordmarkTopRatio;

// 启动胶囊
@property (nonatomic) CGFloat capsuleHeightRatio;
@property (nonatomic) CGFloat capsuleHeightMin;
@property (nonatomic) CGFloat capsuleHeightMax;
@property (nonatomic) CGFloat capsulePaddingRatio;     // 两侧留白 = 高 × 比例
@property (nonatomic) CGFloat capsuleCornerRatio;      // 圆角 = 高 × 比例
@property (nonatomic) CGFloat capsuleLeftRatio;
@property (nonatomic) CGFloat capsuleBottomRatio;
@property (nonatomic) CGFloat capsuleTitleSize;
@property (nonatomic) CGFloat capsuleTitleTracking;
@property (nonatomic) BOOL capsuleHaloEnabled;

// 欢迎语
@property (nonatomic) CGFloat welcomeCenterXRatio;
@property (nonatomic) CGFloat welcomeCenterYRatio;
@property (nonatomic) CGFloat welcomeFontRatio;
@property (nonatomic) CGFloat welcomeFontMin;
@property (nonatomic) CGFloat welcomeFontMax;
@property (nonatomic) CGFloat welcomeAlpha;
@property (nonatomic) NSTimeInterval welcomeFadeIn;
@property (nonatomic) NSTimeInterval welcomeHold;
@property (nonatomic) NSTimeInterval welcomeFadeOut;

// 加载页
@property (nonatomic) NSTimeInterval loadMinDuration;
@property (nonatomic) NSTimeInterval loadMaxDuration;
@property (nonatomic) CGFloat loadingWordmarkFontRatio;
@property (nonatomic) CGFloat loadingWordmarkFontMax;
@property (nonatomic) CGFloat loadingWordmarkCenterYRatio;
@property (nonatomic) CGFloat loadingBarWidthRatio;
@property (nonatomic) CGFloat loadingBarHeight;
@property (nonatomic) CGFloat loadingBarCenterYRatio;

// 过渡节奏
@property (nonatomic) NSTimeInterval focusPullDuration;
@property (nonatomic) NSTimeInterval wordmarkFlyDuration;
@property (nonatomic) NSTimeInterval capsuleMorphDuration;
@property (nonatomic) NSTimeInterval welcomeDelay;
@property (nonatomic) NSTimeInterval revealExpandDuration;
@property (nonatomic) NSTimeInterval revealHold;
@property (nonatomic) NSTimeInterval revealFadeDuration;
@property (nonatomic) NSTimeInterval revealCollapseDuration;

// —— R32 新增：触控保险 / 超时强拆 ——

/// 窗口从挂上到被强制拆除的最长秒数；任何分支卡住都不会永久停留（默认 20s）
@property (nonatomic) NSTimeInterval launchWindowTimeoutSeconds;
/// 兜底 tap 是否挂在窗口级（YES：手势直接加在 UIWindow 上，cancelsTouchesInView=NO）
@property (nonatomic) BOOL fallbackTapOnWindow;
/// 段落之间的重叠淡入时长（秒），消除硬切换感（0.10~0.20）
@property (nonatomic) NSTimeInterval transitionOverlap;

// —— R32 新增：加载失焦段呼吸浮动 ——

@property (nonatomic) BOOL loadBreathEnabled;           // 是否给大字标加轻微呼吸/浮动
@property (nonatomic) NSTimeInterval loadBreathPeriod;  // 呼吸周期（秒，≥3s，避免机械抖动）
@property (nonatomic) CGFloat loadBreathScaleAmplitude; // 缩放幅度（相对 1.0，0.012 级）
@property (nonatomic) CGFloat loadBreathAlphaAmplitude;  // 透明度幅度（0.04 级）

// —— R32 新增：对焦变清晰（细粒度交叉淡化）——

@property (nonatomic) NSTimeInterval focusCrossfadeDuration; // 清楚层淡入时长（easeOutCubic 分段插值）

// —— R32 新增：铺开后全屏扫光 ——

@property (nonatomic) BOOL revealSweepEnabled;          // 铺开完成后是否扫一道淡白高光
@property (nonatomic) NSTimeInterval revealSweepDuration; // 扫光单次时长（秒）
@property (nonatomic) CGFloat revealSweepPeakAlpha;     // 扫光峰值透明度（≤0.18）
@property (nonatomic) NSTimeInterval revealSweepDelay;  // 铺开完成后延迟多久起扫

// 仪式感细节（都能单独关）
@property (nonatomic) BOOL revealCollapseToLine;
@property (nonatomic) BOOL wordmarkSheenEnabled;
@property (nonatomic) BOOL staggeredTextEnabled;
@property (nonatomic) BOOL progressHeadEnabled;
@property (nonatomic) BOOL focusBloomEnabled;

// —— R32C 新增：阶段机硬超时 / 诊断 / 后台模糊（cln* 前缀）——

/// 阶段机第三档硬超时 = loadMaxDuration + 此值（秒），到点无条件推进到视频页，绕过进度/最短停留条件
@property (nonatomic) NSTimeInterval clnPhaseHardTimeoutExtra;
/// presenter 看门狗 = loadMaxDuration + 此值（秒）；仍未进视频页则调 forceEnterVideoPhase
@property (nonatomic) NSTimeInterval clnPresenterWatchdogExtra;
/// 左上角单屏诊断浮层开关（默认 YES）
@property (nonatomic) BOOL clnDiagnosticOverlayEnabled;
/// 掉帧判定帧间隔阈值（秒）；相邻两帧间隔 > 此值记一次掉帧（默认 1.5/60）
@property (nonatomic) NSTimeInterval clnDropFrameInterval;
/// 失焦模糊图后台渲染 + 按尺寸缓存（默认 YES）
@property (nonatomic) BOOL clnBlurCacheEnabled;
/// 全屏透明兜底 UIControl 第二通道（默认 YES）
@property (nonatomic) BOOL clnFullscreenFallbackControl;

// —— R32C 动效时间轴（cln 前缀，均可 CLNConfig_<键> 覆盖）——

/// 阶段 1 加载页总时长（2.0~3.0，默认 2.4s）；阶段机 min/max/硬超时都以此为基准
@property (nonatomic) NSTimeInterval clnStage1Duration;
/// 阶段 1 中央柔光绽放：时长 / 峰值透明度
@property (nonatomic) NSTimeInterval clnGlowBloomDuration;
@property (nonatomic) CGFloat clnGlowBloomPeak;
/// 字标组装：细线铺开时长 / 向上长出时长
@property (nonatomic) NSTimeInterval clnLineGrowDuration;
@property (nonatomic) NSTimeInterval clnWordmarkGrowDuration;
/// 进度条延迟入场时刻 / 后段加速起点（0~1 关键帧分割）
@property (nonatomic) NSTimeInterval clnBarAppearDelay;
@property (nonatomic) CGFloat clnBarAccelerateEnd;
/// 阶段 1 末尾整屏微沉：目标缩放 / 时长
@property (nonatomic) CGFloat clnStage1SettleScale;
@property (nonatomic) NSTimeInterval clnStage1SettleDuration;
/// 胶囊文字逐字浮现错开（秒/字，默认 0.045）
@property (nonatomic) NSTimeInterval clnCharStagger;
/// 阶段 3：按压时长 / 按压缩放；涟漪时长 / 峰值透明度；玻璃铺开时长
@property (nonatomic) NSTimeInterval clnPressDuration;
@property (nonatomic) CGFloat clnPressScale;
@property (nonatomic) NSTimeInterval clnRippleDuration;
@property (nonatomic) CGFloat clnRipplePeakAlpha;
@property (nonatomic) NSTimeInterval clnGlassExpandDuration;
/// 阶段 3：全屏 flash 时长 / 提亮幅度；低频 whoosh 时长 / 音量
@property (nonatomic) NSTimeInterval clnFlashDuration;
@property (nonatomic) CGFloat clnFlashBrightness;
@property (nonatomic) NSTimeInterval clnWhooshDuration;
@property (nonatomic) CGFloat clnWhooshVolume;

/// 暖白 #FDFCF8（禁止纯白 #FFFFFF）
@property (nonatomic, readonly) UIColor *clnWarmWhite;

@end

NS_ASSUME_NONNULL_END
