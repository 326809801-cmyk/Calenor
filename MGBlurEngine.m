#import "MGBlurEngine.h"
#import "MGSettings.h"
#import "MGTouchMotionSource.h"
#import "MGRenderState.h"
#import "MGGLESBlur.h"
#import "MGMetalBlur.h"
#import "CalenorGameCamera.h"
#import "CalenorConfig.h"
#import "CalenorOverlay.h"
#import "CalenorPerfLog.h"
#import <simd/simd.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <math.h>

// ============================================================================
// 动态模糊 / 聚焦重做（R47：相机旋转驱动 · 独立穿透窗合成 · 零抓屏/零 CI/零游戏层级侵入）
//
// 旧链路（R32E）开启即闪退的排查结论（详见交付说明）：
//   1. MGTouchMotionSourceInstall 用 method_setImplementation 直接替换
//      -[UIApplication sendEvent:]，与 CalenorCPSHUD / CalenorTouchDiag 的同入口 Hook
//      不可组合：叠加/卸载顺序异常会形成 C→B→C 无限递归（栈溢出），且发生在开开关
//      那一下的触摸事件之后；新引擎不再依赖触摸，彻底移除该 swizzle。
//   2. 旧 display link 每帧经 CalenorGameCameraCopyRawFrame 走游戏对象链（裸函数指针
//      调用），无失败退避；世界切换/未适配版本时持续高频触碰游戏内存。
//   3. 旧实现把 overlay 直接 addSubview 到游戏渲染视图的 superview（全插件唯一侵入游戏
//      UIKit 层级的模块），并把未持有的 CALayer 裸指针写入全局状态；overlay 生命周期
//      缺少主线程/重复挂载/空指针保护；旧 CI 源帧探针恒 NULL，整条 CI 路径是死代码。
//
// 新设计（一条主链路，不引入额外状态机）：
//   相机位姿差 (Δyaw, Δpitch) → 屏幕空间方向/角速度 → 角速度归一化驱动的双层合成：
//     ① 独立全屏穿透窗（CalenorOverlayWindow，touchThrough=YES，层级 Normal+100）：
//        位于游戏之上、所有插件 HUD/面板之下，完全不触碰游戏视图层级，不拦截触摸；
//     ② 窗内 UIVisualEffectView 实时背景模糊（GPU 合成器直接模糊下层游戏画面，无需抓屏）；
//     ③ 窗内预渲染低分辨率方向拖影纹理层（沿相机旋转方向旋转、随速度淡入淡出）；
//     ④ 可选径向聚焦蒙版：中心清晰区透明，外围模糊/拖影（focusEnabled/focusRadius/
//        focusFeather/focusIntensity 语义不变）。
//   静止时：无相机角速度且无聚焦 → 整窗 hidden，零图层写入、零背景模糊合成，display link
//   降到 30Hz 仅做相机采样；旋转时恢复原生刷新率。测试期间不读游戏相机，保证必出效果。
//   全程主线程 UIKit/CoreAnimation；无 CIContext/CIFilter、无 GL/Metal hook、无抓屏、
//   无未持有裸指针、无每帧堆分配；相机读取失败自动冷却退避，场景/窗口不可用即安全 no-op。
// ============================================================================

static const NSTimeInterval MGInitialVisualTestDuration = 3.0;

// 相机角速度 → 模糊强度归一：5 rad/s（约 286°/s 的快速甩视角）即满强度。
static const double kFullAngularSpeed = 5.0;
// 低于该角速度视为静止，不触发拖影（避免手抖/噪声常亮）。
static const double kMinAngularSpeed = 0.05;
// 强度包络：起坡快（~40ms）、回落平缓（~110ms），避免一帧脉冲与拖尾突然消失。
static const double kAttackRate = 26.0;
static const double kReleaseRate = 9.0;
// 合成上限：背景模糊最高 0.55 / 聚焦最高 0.60；拖影纹理最高 0.48。均非实色蒙版，不压白。
// R67：紧急停用覆盖层“动态模糊”——UIVisualEffectView 全屏模糊会造成白雾/马赛克观感 + 全屏合成卡顿，
// 且无法做到世界模糊/HUD 清晰；真正的动态模糊必须走游戏渲染管线后处理（半分辨率方向模糊 + 合成），
// 在管线方案落地前先彻底停用覆盖层，零白雾、零额外合成/全屏模糊开销。
static const BOOL kMGOverlayRetired = NO; // R73：改用纯 CABackdropLayer 高斯模糊（无材质白雾/tint）重新启用
static const double kMotionMaxBlurAlpha = 0.92;   // R52：真模糊（深色系高斯），不再用低 alpha 叠加出“白雾”
static const double kFocusMaxBlurAlpha = 0.90;
static const double kMotionMaxStreakAlpha = 0.0;  // R52：白色拖影层已移除（它才是白雾/假动态模糊的来源）
// 低于该 alpha 认为完全静止，overlay/窗口直接隐藏。
static const double kOverlayEpsilon = 0.008;
// 静止多久后把 display link 降到 kIdleFPS（仍保留相机采样用于检测转动起手）。
static const NSTimeInterval kIdleDelay = 0.8;
static const NSInteger kIdleFPS = 30;
static const NSInteger kIdleFPSUnavailable = 10;
// 窗口/场景校验周期（旋转后同步全屏 bounds；scene 丢失时拆除重建）。
static const NSTimeInterval kOverlayValidateInterval = 0.5;
static const NSTimeInterval kDiagInterval = 5.0;
// 相机读取失败退避：未适配/未进世界/读取失败时不再每帧触碰游戏对象链。
static const double kCameraCooldownNoWorld = 0.5;
static const double kCameraCooldownFailure = 0.75;
static const double kCameraCooldownUnsupported = 5.0;
// 拖影纹理边长（低分辨率，放大后天然柔化；只生成一次）。
static const CGFloat kStreakTextureSide = 384.0;

static CGRect MGFiniteRect(CGRect rect, CGRect fallback) {
    if (!isfinite(rect.origin.x) || !isfinite(rect.origin.y) ||
        !isfinite(rect.size.width) || !isfinite(rect.size.height) ||
        rect.size.width < 1.0 || rect.size.height < 1.0 ||
        rect.size.width > 20000.0 || rect.size.height > 20000.0) {
        return fallback;
    }
    return rect;
}

// R73：纯背景高斯模糊层——不使用 UIBlurEffect/材质（白雾、马赛克、HUD 被乳白盖住都来自材质 tint），
// 直接对背后内容做 gaussianBlur；半径随动态模糊/聚焦强度可调，聚焦仍由径向蒙版挖中心。
@interface MGBlurBackdropView : UIView
@end
@implementation MGBlurBackdropView
+ (Class)layerClass {
    Class c = NSClassFromString(@"CABackdropLayer");
    return c ?: [CALayer class];
}
@end

@implementation MGBlurEngine {
    CADisplayLink *_displayLink;

    // 独立穿透窗 + 合成层（全部在主线程创建/销毁；仅挂载期间持有）。
    CalenorOverlayWindow *_overlayWindow;
    UIView *_overlayView;
    UIView *_blurView;
    CALayer *_streakLayer;
    CAGradientLayer *_focusMaskLayer;
    UIImage *_streakImage;
    BOOL _windowHidden;
    BOOL _maskApplied;
    __weak UIView *_maskHostView;
    double _smoothedBlurRadius;
    double _lastAppliedBlurRadius;
    double _lastAppliedMotionRadius;
    double _lastMotionAngle;
    double _smoothedTrial;
    BOOL _overlayHidden;
    BOOL _blurHidden;
    BOOL _streakHidden;

    BOOL _running;
    BOOL _hooksActive;
    BOOL _glesActive;
    BOOL _applicationActive;
    BOOL _keyboardVisible;
    BOOL _bypassHandled;

    double _publishedIntensity;
    double _peakIntensity;
    double _lastFrameTimestamp;
    double _windowValidationAccumulator;
    double _idleAccumulator;
    BOOL _idleLowRate;
    double _lastFrameCostMs;
    CFTimeInterval _intensityWindowStart;
    double _intensityMaxRecent;
    double _dtNorm;
    double _velocityMaxPx;

    // 相机旋转检测：上一采样位姿。
    BOOL _cameraPoseValid;
    uintptr_t _cameraWorld;
    float _cameraYaw;
    float _cameraPitch;
    simd_float3 _cameraPos;
    BOOL _fovAssumed;
    double _streakAngle;
    BOOL _streakAngleValid;
    CFTimeInterval _cameraCooldownUntil;

    // overlay 布局 / 参数脏缓存（热路径不重建 NSArray / NSNumber）。
    CGSize _layoutSize;
    CGFloat _cachedMaskLo;
    CGFloat _cachedMaskHi;
    BOOL _maskLocationsValid;
    BOOL _blurAlphaValid;
    CGFloat _lastBlurAlpha;

    // 3 秒视觉测试（手动触发，不改用户设置）。
    BOOL _manualTestRunning;
    BOOL _testOverlaySeen;
    NSString *_testState;
    NSString *_testError;
    CFTimeInterval _testStartTime;
    CFTimeInterval _testDeadline;
    int _testPresentStart;
    int _testEncoderStart;
    int _testPresentDelta;
    int _testEncoderDelta;
    double _testIntensityMax;
    double _testFrameCostMsMax;

    CFTimeInterval _diagNextWrite;
    NSString *_adaptiveState;
}

#pragma mark - 只读诊断属性（保持旧 API 兼容，SelfCheck/控制台照常读取）

- (BOOL)running { return _running; }
- (NSString *)backend { return MGRenderStatePath() ?: @"unknown"; }
- (double)lastFrameCostMs { return _lastFrameCostMs; }
- (BOOL)gpuBypassed { return MGRenderStateIsBypassed(); }
- (double)publishedIntensityMaxLastSecond { return _intensityMaxRecent; }
- (NSString *)kernel { return _glesActive ? @"gles_halfpool_dir_focus" : @"ca_motion_trail"; }
- (NSString *)mixSource { return _glesActive ? @"gles_halfpool_single_composite" : @"backdrop_blur+streak"; }
- (double)compositeMaxAlpha { return kMotionMaxBlurAlpha; }
- (NSString *)fovSource { return _fovAssumed ? @"assumed" : @"game"; }
- (double)dtNorm { return _dtNorm; }
- (double)velocityMaxPxLast { return _velocityMaxPx; }
- (BOOL)cameraDrivenLast { return MGRenderStateCameraDriven(); }
- (double)lastDeltaYaw { return MGRenderStateDeltaYaw(); }
- (double)lastDeltaPitch { return MGRenderStateDeltaPitch(); }
- (BOOL)encoderDispatched { return MGRenderStateEncoderDispatched(); }
- (BOOL)hookInstalled { return MGRenderStateHookInstalled(); }
- (int)presentSeenCount { return MGRenderStatePresentSeenCount(); }
- (NSUInteger)heartbeatSeenCount { return (NSUInteger)MGRenderStateHeartbeatSeenCount(); }
- (BOOL)renderHeartbeatActive { return MGRenderStateHeartbeatActive(); }
- (BOOL)touchRotationSeen { return NO; }
- (BOOL)grainEnabled { return NO; }
- (double)intensityAtNormalSwipe { return _peakIntensity; }
- (BOOL)copySourceSeen { return NO; }
- (int)qualityDivisor { return MGRenderStateQualityDivisor(); }
- (double)frameCostBudgetMs { return 1.5; }
- (NSString *)adaptiveState { return _adaptiveState ?: @"static"; }
- (double)publishedIntensity { return _publishedIntensity; }
- (NSString *)triggerSource {
    int s = MGRenderStateTriggerSource();
    return s == 1 ? @"camera" : @"none";
}
- (double)cameraDelta { return hypot(MGRenderStateDeltaYaw(), MGRenderStateDeltaPitch()); }
- (double)angularSpeedLast { return MGRenderStateAngularSpeedLast(); }
- (double)shutterPxLast { return MGRenderStateShutterPxLast(); }
- (int)idleFramesSkipped { return MGRenderStateIdleFramesSkipped(); }
- (BOOL)perfBypass { return MGRenderStatePerfBypass(); }
- (BOOL)neighborMaxSeen { return NO; }
- (int)tileSize { return 0; /* 新管线无 tile/neighbor-max 中间纹理 */ }
- (int)sampleCount {
    if (!_glesActive) return 2;
    int count = MGRenderStateBlurSampleCount();
    return count > 0 ? count : 7;
}
- (int)uiTouchRejectedCount { return 0; }
- (int)entryFramebuffer { return _glesActive ? MGRenderStateEntryFramebuffer() : 0; }
- (int)compositeFramebuffer { return _glesActive ? MGRenderStateCompositeFramebuffer() : 0; }
- (BOOL)compositeTargetNonDefault { return _glesActive ? MGRenderStateCompositeTargetNonDefault() : NO; }
- (int)metalLayerMismatchCount { return 0; }
- (BOOL)outputVisibleSuspect { return NO; }
- (NSString *)visualTestState { return _testState ?: @"idle"; }
- (NSString *)visualTestError { return _testError ?: @""; }
- (int)visualTestPresentDelta { return _testPresentDelta; }
- (int)visualTestEncoderDelta { return _testEncoderDelta; }
- (double)visualTestIntensityMax { return _testIntensityMax; }
- (double)visualTestFrameCostMsMax { return _testFrameCostMsMax; }
- (NSString *)cameraStatusText { return CalenorGameCameraStatusText(); }

#pragma mark - 生命周期

+ (instancetype)sharedEngine {
    static MGBlurEngine *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[MGBlurEngine alloc] init];
    });
    return instance;
}

- (void)start {
    if (kMGOverlayRetired) {
        MGRenderStateSetStatus(@"动态模糊：覆盖层方案已停用，待渲染管线后处理（无白雾/零开销）");
        return;
    }
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self start]; });
        return;
    }
    if (_running) {
        // 幂等：例如内存告警关闭后 _running 仍为 YES、hooks 已拆；再次 start 时按当前开关恢复。
        [self applyMasterState];
        [self wakeDisplayLink];
        return;
    }
    // L3/L4：性能模式不再直接关闭模糊/聚焦，而是在渲染线程降低分辨率与采样数。
    _running = YES;
    _bypassHandled = NO;
    _applicationActive = [UIApplication sharedApplication].applicationState == UIApplicationStateActive;
    _keyboardVisible = NO;
    _publishedIntensity = 0.0;
    _peakIntensity = 0.0;
    _intensityMaxRecent = 0.0;
    _intensityWindowStart = 0.0;
    _diagNextWrite = 0.0;
    _adaptiveState = @"static";
    _testDeadline = 0.0;
    _manualTestRunning = NO;
    _testState = @"idle";
    _testError = nil;
    [[NSUserDefaults standardUserDefaults] setBool:NO forKey:@"mg_pass_crash_guard"];
    [self registerNotifications];
    [self applyMasterState];
}

- (void)shutdown {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self shutdown]; });
        return;
    }
    if (!_running && !_hooksActive && !_displayLink && !_overlayWindow && !_overlayView) return;
    _running = NO;
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [self deactivateHooks];
    _cameraPoseValid = NO;
    _testDeadline = 0.0;
    _manualTestRunning = NO;
    _testState = @"idle";
    _testError = nil;
}

- (void)refresh {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self refresh]; });
        return;
    }
    if (!_running) return;
    BOOL perf = [CalenorConfig shared].perfMode;
    MGRenderStateSetBlurPerformanceMode(perf);
    MGRenderStateSetBlurSampleCount(perf ? 5 : 7);
    MGRenderStateSetQualityDivisor(perf ? 4 : 2);
    [self applyMasterState];
    if (_glesActive && _hooksActive) {
        MGGLESBlurSetActive([MGSettings sharedSettings].masterEnabled ? YES : NO);
    }
    [self wakeDisplayLink];
}

- (BOOL)runVisualTestWithDuration:(NSTimeInterval)duration {
    if (![NSThread isMainThread]) return NO;
    if (!_running || !_hooksActive) return NO;
    if (_manualTestRunning || _testDeadline > 0.0) return NO;
    if (!isfinite(duration) || duration <= 0.0) duration = MGInitialVisualTestDuration;
    if (duration > 10.0) duration = 10.0;
    _manualTestRunning = YES;
    _testOverlaySeen = NO;
    _testStartTime = CACurrentMediaTime();
    _testDeadline = _testStartTime + duration;
    _testPresentStart = MGRenderStatePresentSeenCount();
    _testEncoderStart = MGRenderStateEncoderCount();
    _testPresentDelta = 0;
    _testEncoderDelta = 0;
    _testIntensityMax = 0.0;
    _testFrameCostMsMax = 0.0;
    _testError = nil;
    _testState = @"running";
    [self applyOverlayWindowLevel];
    [self wakeDisplayLink];
    return YES;
}

- (void)dealloc {
    [_displayLink invalidate];
    _displayLink = nil;
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    if ([NSThread isMainThread]) [self removeOverlay];
}

- (void)registerNotifications {
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserver:self selector:@selector(applicationDidBecomeActive:)
               name:UIApplicationDidBecomeActiveNotification object:nil];
    [nc addObserver:self selector:@selector(applicationWillResignActive:)
               name:UIApplicationWillResignActiveNotification object:nil];
    [nc addObserver:self selector:@selector(keyboardWillShow:)
               name:UIKeyboardWillShowNotification object:nil];
    [nc addObserver:self selector:@selector(keyboardWillHide:)
               name:UIKeyboardWillHideNotification object:nil];
    [nc addObserver:self selector:@selector(didReceiveMemoryWarning:)
               name:UIApplicationDidReceiveMemoryWarningNotification object:nil];
    [nc addObserver:self selector:@selector(renderStateDidChange:)
               name:MGRenderStateStatusDidChangeNotification object:nil];
}

- (void)applyMasterState {
    if (!_running) return;
    if ([MGSettings sharedSettings].masterEnabled) {
        [self activateHooks];
    } else {
        [self deactivateHooks];
    }
}

- (void)activateHooks {
    if (_hooksActive) return;
    _hooksActive = YES;
    BOOL perf = [CalenorConfig shared].perfMode;
    MGRenderStateSetBlurPerformanceMode(perf);
    MGRenderStateSetBlurSampleCount(perf ? 5 : 7);
    MGRenderStateSetQualityDivisor(perf ? 4 : 2);
    MGRenderStateSetPerfBypass(NO);
    MGRenderStateSetNeighborMaxSeen(NO);
    // L3/L4：先探测 Metal 通道并记录阻塞原因（无已验证帧输入/输出契约，恒不安装钩子/不建纹理）；
    // 再走当前已验证的 GLES presentFramebuffer 通道，失败才回退覆盖层。
    (void)MGMetalBlurInstall();
    BOOL gles = MGGLESBlurInstall();
    _glesActive = gles;
    if (gles) {
        MGGLESBlurSetActive(YES);
        [self removeOverlay];
        MGRenderStateSetHookInstalled(YES);
        MGRenderStateSetPath(@"gles_postprocess");
        MGRenderStateSetStatus(@"动态模糊就绪：GLES 半分辨率池 + 单次合成（7 采样 / 性能 5 采样）");
        MGRenderStateSetAccumReady(YES);
        MGRenderStateSetTargetLayer(NULL);
        MGRenderStateSetEncoderDispatched(NO);
        MGRenderStateSetCameraDriven(NO);
        MGRenderStateSetTriggerSource(0);
        MGRenderStateSetAngularSpeed(0.0);
        MGRenderStateSetShutterPx(0.0);
        MGRenderStateSetUiTouchRejectedCount(0);
        MGRenderStatePublish(0.0, 0.0, 0.0, -1.0);
        MGRenderStatePublishRotation(0.0, 0.0, 1.0, 1.0, 1.0, 1.0, 0.0);
        MGRenderStateSetVelocityFlow(0.0, 0.0, 0.0, 0.0);
    } else {
        // 触摸链路不再参与速度场：MGTouchMotionSource 已改为空实现（旧 sendEvent swizzle 会死递归）。
        MGTouchMotionSourceInstall();
        MGRenderStateSetQualityDivisor(4);
        MGRenderStateSetAccumReady(NO);
        MGRenderStateSetTargetLayer(NULL);
        MGRenderStateSetHookInstalled(NO);
        MGRenderStateSetEncoderDispatched(NO);
        MGRenderStateSetCameraDriven(NO);
        MGRenderStateSetTriggerSource(0);
        MGRenderStateSetAngularSpeed(0.0);
        MGRenderStateSetShutterPx(0.0);
        MGRenderStateSetUiTouchRejectedCount(0);
        MGRenderStatePublish(0.0, 0.0, 0.0, -1.0);
        MGRenderStatePublishRotation(0.0, 0.0, 1.0, 1.0, 1.0, 1.0, 0.0);
        MGRenderStateSetVelocityFlow(0.0, 0.0, 0.0, 0.0);
    }
    if (!_displayLink) {
        _displayLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(handleFrame:)];
        if (_displayLink) {
            [_displayLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
        }
    }
    _lastFrameTimestamp = CACurrentMediaTime();
    _windowValidationAccumulator = 1.0;
    _idleAccumulator = 0.0;
    _idleLowRate = NO;
    _cameraPoseValid = NO;
    _cameraCooldownUntil = 0.0;
    _streakAngleValid = NO;
    _streakAngle = 0.0;
    _adaptiveState = @"static";
    if (_displayLink) {
        _displayLink.preferredFramesPerSecond = 0;
        _displayLink.paused = !_applicationActive;
    }
}

- (void)deactivateHooks {
    if (!_hooksActive && !_overlayWindow && !_overlayView && !_displayLink) return;
    _hooksActive = NO;
    _glesActive = NO;
    MGGLESBlurSetActive(NO);
    MGTouchMotionSourceUninstall();
    MGGLESBlurUninstall();
    MGMetalBlurUninstall();
    [self collapseImmediately];
    [self removeOverlay];
    [_displayLink invalidate];
    _displayLink = nil;
    MGRenderStateSetTargetLayer(NULL);
    // R155：动态模糊停用后，若体积雾仍在共用 presentFramebuffer 钩子，钩子并未卸载。
    MGRenderStateSetHookInstalled(NO);
    MGRenderStateSetEncoderDispatched(NO);
    MGRenderStateSetQualityDivisor(4);
    MGRenderStateSetBlurPerformanceMode(NO);
    MGRenderStateSetBlurSampleCount(0);
    MGRenderStateSetAccumReady(NO);
    MGRenderStatePublish(0.0, 0.0, 0.0, -1.0);
    MGRenderStatePublishRotation(0.0, 0.0, 1.0, 1.0, 1.0, 1.0, 0.0);
    MGRenderStateSetVelocityFlow(0.0, 0.0, 0.0, 0.0);
    MGRenderStateSetTriggerSource(0);
    MGRenderStateSetCameraDriven(NO);
    MGRenderStateSetAngularSpeed(0.0);
    MGRenderStateSetShutterPx(0.0);
    MGRenderStateSetUiTouchRejectedCount(0);
    _cameraPoseValid = NO;
    _cameraCooldownUntil = 0.0;
    _publishedIntensity = 0.0;
    _adaptiveState = @"static";
}

- (void)wakeDisplayLink {
    if (!_applicationActive || _keyboardVisible) return;
    _idleAccumulator = 0.0;
    _idleLowRate = NO;
    _cameraPoseValid = NO;
    if (!_displayLink) return;
    _displayLink.preferredFramesPerSecond = 0;
    if (_displayLink.paused) {
        _lastFrameTimestamp = CACurrentMediaTime();
        _windowValidationAccumulator = 1.0;
        _displayLink.paused = NO;
    }
}

- (void)collapseImmediately {
    _publishedIntensity = 0.0;
    _cameraPoseValid = NO;
    _streakAngleValid = NO;
    [self cancelManualVisualTest];
    [self hideOverlay];
    MGRenderStatePublish(0.0, 0.0, 0.0, -1.0);
    MGRenderStatePublishRotation(0.0, 0.0, 1.0, 1.0, 1.0, 1.0, 0.0);
    MGRenderStateSetVelocityFlow(0.0, 0.0, 0.0, 0.0);
    MGRenderStateSetTriggerSource(0);
    MGRenderStateSetCameraDriven(NO);
    MGRenderStateSetEncoderDispatched(NO);
    MGRenderStateSetAngularSpeed(0.0);
    MGRenderStateSetShutterPx(0.0);
    _adaptiveState = @"static";
}

#pragma mark - 通知（全部主线程回调）

- (void)applicationDidBecomeActive:(NSNotification *)note {
    (void)note;
    _applicationActive = YES;
    // 回前台时清掉可能错过的键盘隐藏态，避免 _keyboardVisible 卡在 YES 导致永不恢复。
    _keyboardVisible = NO;
    if (_glesActive && _hooksActive) MGGLESBlurSetActive(YES);
    [self wakeDisplayLink];
}

- (void)applicationWillResignActive:(NSNotification *)note {
    (void)note;
    _applicationActive = NO;
    if (_glesActive) MGGLESBlurSetActive(NO);
    [self collapseImmediately];
    if (_displayLink) _displayLink.paused = YES;
}

- (void)keyboardWillShow:(NSNotification *)note {
    (void)note;
    _keyboardVisible = YES;
    if (_glesActive) MGGLESBlurSetActive(NO);
    [self collapseImmediately];
    if (_displayLink) _displayLink.paused = YES;
}

- (void)keyboardWillHide:(NSNotification *)note {
    (void)note;
    _keyboardVisible = NO;
    if (_glesActive && _hooksActive) MGGLESBlurSetActive(YES);
    [self wakeDisplayLink];
}

- (void)didReceiveMemoryWarning:(NSNotification *)note {
    (void)note;
    // 释放纹理/背景模糊窗，关闭功能并保留安全状态；不在此处做任何重活。
    [self collapseImmediately];
    [self removeOverlay];
    [MGSettings sharedSettings].masterEnabled = NO;
    [self applyMasterState];
}

- (void)renderStateDidChange:(NSNotification *)note {
    (void)note;
    if (!_running) return;
    if (MGRenderStateIsBypassed() && !_bypassHandled) {
        _bypassHandled = YES;
        [MGSettings sharedSettings].masterEnabled = NO;
        [self applyMasterState];
    }
}

#pragma mark - 每帧主循环

- (void)handleFrame:(CADisplayLink *)link {
    CalenorPerfSubsysBegin(CalenorPerfSubsysBlur);
    CFAbsoluteTime frameStart = CFAbsoluteTimeGetCurrent();
    if (!_running || !_hooksActive || !link) {
        CalenorPerfSubsysEnd(CalenorPerfSubsysBlur);
        return;
    }
    BOOL perfModeNow = [CalenorConfig shared].perfMode;
    MGRenderStateSetBlurPerformanceMode(perfModeNow);
    MGRenderStateSetBlurSampleCount(perfModeNow ? 5 : 7);
    MGRenderStateSetQualityDivisor(perfModeNow ? 4 : 2);
    MGRenderStateSetPerfBypass(NO);
    // R89：GLES 路径若连续失败触发 bypass，则卸载钩子并回退到覆盖层（单后端，不双开）。
    if (_glesActive && MGGLESBlurIsBypassed()) {
        _glesActive = NO;
        MGGLESBlurSetActive(NO);
        MGGLESBlurUninstall();
        MGRenderStateSetHookInstalled(NO);
        MGRenderStateSetPath(@"ca_motion_trail");
        MGRenderStateSetStatus(@"GLES 后处理失败，回退覆盖层");
    }
    BOOL glesMode = _glesActive;
    if (kMGOverlayRetired) { // R67：整条覆盖层模糊/聚焦路径停用，零合成、零白雾
        [self hideOverlay];
        MGRenderStatePublish(0.0, 0.0, 0.0, -1.0);
        MGRenderStateSetStatus(@"动态模糊：覆盖层方案已停用，待渲染管线后处理（无白雾/零开销）");
        CalenorPerfSubsysEnd(CalenorPerfSubsysBlur);
        return;
    }
    double dt = link.timestamp - _lastFrameTimestamp;
    _lastFrameTimestamp = link.timestamp;
    if (!isfinite(dt) || dt <= 0.0 || dt > 0.5) dt = 1.0 / 60.0;

    _windowValidationAccumulator += dt;
    if (_windowValidationAccumulator >= kOverlayValidateInterval) {
        _windowValidationAccumulator = 0.0;
        [self validateOverlayWindow];
    }

    MGSettings *settings = [MGSettings sharedSettings];
    CGRect bounds = [self currentOverlayBounds];
    BOOL boundsValid = isfinite(bounds.size.width) && isfinite(bounds.size.height) &&
                       bounds.size.width >= 2.0 && bounds.size.height >= 2.0;
    BOOL active = !kMGOverlayRetired && boundsValid && _applicationActive && !_keyboardVisible && settings.masterEnabled;
    if (!active) _cameraPoseValid = NO;

    // ---- 3 秒视觉测试状态推进 ----
    BOOL testing = (_testDeadline > 0.0);
    double testPhase = -1.0;
    if (testing) {
        CFTimeInterval now = CACurrentMediaTime();
        if (now >= _testDeadline) {
            _testDeadline = 0.0;
            testing = NO;
            [self completeManualVisualTest];
        } else {
            double span = _testDeadline - _testStartTime;
            if (!isfinite(span) || span <= 0.0) span = MGInitialVisualTestDuration;
            testPhase = (now - _testStartTime) / span;
            if (testPhase < 0.0) testPhase = 0.0;
            if (testPhase > 1.0) testPhase = 1.0;
        }
    }

    // ---- 相机旋转 → 屏幕方向 / 角速度 ----
    double target = 0.0;
    double motionAngle = _streakAngleValid ? _streakAngle : 0.0;
    double dYaw = 0.0, dPitch = 0.0, focalX = 1.0, focalY = 1.0;
    double angularSpeed = 0.0;
    double shutterPx = 0.0;
    double velPx = 0.0;
    double flowX = 0.0, flowY = 0.0;
    BOOL cameraDriven = NO;
    int triggerSource = 0;
    CGFloat viewW = boundsValid ? bounds.size.width : 0.0;
    CGFloat viewH = boundsValid ? bounds.size.height : 0.0;
    double aspect = (viewH > 1.0 && viewW > 1.0) ? (double)(viewW / viewH) : 1.0;
    if (!isfinite(aspect) || aspect <= 0.05) aspect = 1.0;
    double halfH = viewH > 1.0 ? (double)viewH * 0.5 : 540.0;

    if (active) {
        if (testing) {
            // 测试：不依赖游戏相机；强度拉满并缓慢左右扫动方向，方便肉眼确认拖影与方向响应。
            triggerSource = 1;
            target = 1.0;
            double elapsed = CACurrentMediaTime() - _testStartTime;
            motionAngle = 0.55 * sin(elapsed * 2.4);
        } else if (settings.masterEnabled) {
            double angle = motionAngle;
            if ([self sampleCameraMotionWithDT:dt aspect:aspect angle:&angle angularSpeed:&angularSpeed
                                           dYaw:&dYaw dPitch:&dPitch focalX:&focalX focalY:&focalY
                                           flowX:&flowX flowY:&flowY]) {
                cameraDriven = YES;
                triggerSource = 1;
                motionAngle = angle;
                double norm = angularSpeed / kFullAngularSpeed;
                if (norm < 0.0) norm = 0.0;
                if (norm > 1.0) norm = 1.0;
                target = norm * settings.intensity;
                shutterPx = angularSpeed / 12.0;
                if (shutterPx > 1.0) shutterPx = 1.0;
                double px = hypot((double)dYaw * focalX * aspect, (double)dPitch * focalY) * halfH;
                if (isfinite(px) && px > 0.0) velPx = px < 2000.0 ? px : 2000.0;
            }
        }
    }

    // ---- 强度包络（起坡快、回落平缓；阈值以下归零，静止零工作）----
    double response = target > _publishedIntensity ? kAttackRate : kReleaseRate;
    _publishedIntensity += (target - _publishedIntensity) * (1.0 - exp(-response * dt));
    if (!isfinite(_publishedIntensity) || _publishedIntensity < 0.0) _publishedIntensity = 0.0;
    if (target <= 0.0 && _publishedIntensity < 0.004) _publishedIntensity = 0.0;
    if (_publishedIntensity > _peakIntensity) _peakIntensity = _publishedIntensity;

    // R89：发布给 GLES 钩子的方向（已转成屏幕运动方向；测试相位由钩子用 testPhase 自算）。
    double pubDirX = 0.0, pubDirY = 0.0;
    if (testing) {
        MGRenderStatePublish(1.0, 0.0, 0.0, testPhase);
    } else {
        if (_publishedIntensity > 0.0001) {
            double mag = hypot(flowX, flowY);
            if (mag > 1e-6) {
                pubDirX = -flowX / mag;
                pubDirY = -flowY / mag;
            } else {
                double rx = dYaw * focalX * aspect;
                double ry = dPitch * focalY;
                double m2 = hypot(rx, ry);
                if (m2 > 1e-6) {
                    pubDirX = -rx / m2;
                    pubDirY = -ry / m2;
                }
            }
        }
        MGRenderStatePublish(_publishedIntensity, pubDirX, pubDirY, -1.0);
    }

    double dtNorm = fmax(0.0, fmin(dt, 0.05)) / (1.0 / 60.0);
    _dtNorm = dtNorm;
    _velocityMaxPx = velPx;
    if (!glesMode) MGRenderStateSetEncoderDispatched(NO);
    MGRenderStateSetCameraDriven(cameraDriven);
    if (kMGOverlayRetired) {
        [self hideOverlay];
        MGRenderStatePublish(0.0, 0.0, 0.0, -1.0);
        MGRenderStateSetStatus(@"动态模糊：覆盖层方案已停用，待渲染管线后处理（无白雾/零开销）");
        return;
    }
    MGRenderStatePublishRotation(dYaw, dPitch, focalX, focalY, aspect, dtNorm, velPx);
    MGRenderStateSetVelocityFlow(flowX, flowY, 0.0, 0.0);
    MGRenderStateSetTriggerSource(triggerSource);
    MGRenderStateSetAngularSpeed(angularSpeed);
    MGRenderStateSetShutterPx(shutterPx);
    MGRenderStateSetUiTouchRejectedCount(0);

    CFTimeInterval intensityNow = CACurrentMediaTime();
    if (_intensityWindowStart <= 0.0 || intensityNow - _intensityWindowStart > 1.0) {
        _intensityWindowStart = intensityNow;
        _intensityMaxRecent = _publishedIntensity;
    } else if (_publishedIntensity > _intensityMaxRecent) {
        _intensityMaxRecent = _publishedIntensity;
    }

    // ---- 合成层参数 ----
    double motionBlurAlpha = _publishedIntensity * kMotionMaxBlurAlpha;
    if (motionBlurAlpha > kMotionMaxBlurAlpha) motionBlurAlpha = kMotionMaxBlurAlpha;
    double focusBlurAlpha = 0.0;
    if (settings.focusEnabled) {
        double fi = settings.focusIntensity;
        if (!isfinite(fi)) fi = 0.0;
        fi = fmax(0.0, fmin(1.0, fi));
        focusBlurAlpha = fi * kFocusMaxBlurAlpha;
    }
    double blurAlpha = motionBlurAlpha > focusBlurAlpha ? motionBlurAlpha : focusBlurAlpha;
    if (!isfinite(motionAngle)) motionAngle = 0.0;
    (void)motionAngle;
    (void)kMotionMaxStreakAlpha;
    BOOL wantOverlay = active && (blurAlpha >= kOverlayEpsilon);

    BOOL overlayShown = NO;
    BOOL overlayReady = NO;
    if (glesMode) {
        // GLES 后处理在游戏 presentFramebuffer 内完成；这里只负责相机采样/参数发布/测试判定。
        overlayReady = YES;
        if (testing) {
            int presNow = MGRenderStatePresentSeenCount();
            if (presNow > _testPresentStart) {
                _testOverlaySeen = YES;
                overlayShown = YES;
            }
        }
    } else if (active) {
        if ([self ensureOverlayWindow]) {
            overlayReady = YES;
            [self layoutOverlayIfNeeded];
            if (wantOverlay) {
                _lastMotionAngle = motionAngle;
                [self updateFocusMaskForView:_overlayView settings:settings];
                [self updateBackdropBlurWithSettings:settings];
                [self applyOverlayBlurAlpha:blurAlpha];
                if (_overlayHidden) {
                    _overlayView.hidden = NO;
                    _overlayHidden = NO;
                }
                if (_windowHidden && _overlayWindow) {
                    _overlayWindow.hidden = NO;
                    _windowHidden = NO;
                }
                overlayShown = YES;
                MGRenderStateMarkHeartbeat();
                MGRenderStateSetEncoderDispatched(YES);
            } else {
                [self hideOverlay];
            }
        }
    } else {
        [self hideOverlay];
    }

    // ---- 诊断状态标签（仅状态变化时写指针）----
    NSString *adaptive = @"static";
    if (!boundsValid || (active && !overlayReady)) adaptive = @"unavailable";
    else if (testing) adaptive = @"test";
    else if (_publishedIntensity > 0.02) adaptive = perfModeNow ? @"motion-perf" : @"motion";
    else if (focusBlurAlpha > 0.01) adaptive = perfModeNow ? @"focus-perf" : @"focus";
    if (_adaptiveState == nil || ![_adaptiveState isEqualToString:adaptive]) _adaptiveState = adaptive;

    // ---- 静止跳过：合成层隐藏时不写图层，link 降频；旋转/测试时恢复原生刷新率 ----
    // 仅聚焦开启且静止时：窗保持显示（外围模糊），但相机采样可降到 30Hz 省电。
    BOOL keepAwake = active && overlayReady && (testing || target > 0.001 || _publishedIntensity > 0.001);
    if (keepAwake) {
        _idleAccumulator = 0.0;
        if (_idleLowRate || link.preferredFramesPerSecond != 0) {
            _idleLowRate = NO;
            link.preferredFramesPerSecond = 0;
        }
    } else {
        MGRenderStateMarkIdleFrameSkipped();
        _idleAccumulator += dt;
        NSInteger desired = (_cameraCooldownUntil > intensityNow) ? kIdleFPSUnavailable : kIdleFPS;
        if (!_idleLowRate) {
            if (_idleAccumulator >= kIdleDelay) {
                _idleLowRate = YES;
                _idleAccumulator = 0.0;
                if (link.preferredFramesPerSecond != desired) link.preferredFramesPerSecond = desired;
            }
        } else if (link.preferredFramesPerSecond != desired) {
            link.preferredFramesPerSecond = desired;
        }
    }

    if (_applicationActive && CACurrentMediaTime() >= _diagNextWrite) {
        _diagNextWrite = CACurrentMediaTime() + kDiagInterval;
        [self writeRuntimeDiag];
    }

    _lastFrameCostMs = (CFAbsoluteTimeGetCurrent() - frameStart) * 1000.0;
    if (testing && _manualTestRunning) {
        if (_publishedIntensity > _testIntensityMax) _testIntensityMax = _publishedIntensity;
        if (_lastFrameCostMs > _testFrameCostMsMax) _testFrameCostMsMax = _lastFrameCostMs;
        if (overlayShown) _testOverlaySeen = YES;
    }
    CalenorPerfSubsysEnd(CalenorPerfSubsysBlur);
}

#pragma mark - 相机旋转检测（只读游戏相机位姿；失败自动退避）

- (BOOL)sampleCameraMotionWithDT:(double)dt aspect:(double)aspect
                           angle:(double *)outAngle angularSpeed:(double *)outAngularSpeed
                            dYaw:(double *)outYaw dPitch:(double *)outPitch
                          focalX:(double *)outFocalX focalY:(double *)outFocalY
                           flowX:(double *)outFlowX flowY:(double *)outFlowY {
    if (outAngle) *outAngle = _streakAngleValid ? _streakAngle : 0.0;
    if (outAngularSpeed) *outAngularSpeed = 0.0;
    if (outYaw) *outYaw = 0.0;
    if (outPitch) *outPitch = 0.0;
    if (outFocalX) *outFocalX = 1.0;
    if (outFocalY) *outFocalY = 1.0;
    if (outFlowX) *outFlowX = 0.0;
    if (outFlowY) *outFlowY = 0.0;
    if (!isfinite(dt) || dt <= 0.0 || dt > 0.25) { _cameraPoseValid = NO; return NO; }
    CFTimeInterval now = CACurrentMediaTime();
    if (_cameraCooldownUntil > now) return NO;

    CalenorWLCamera camera = {0};
    CalenorGameCameraFrame frame = {0};
    CalenorGameCameraStatus status = CalenorGameCameraCopyRawFrame(&camera, &frame);
    if (status != CalenorGameCameraReady || frame.world == 0 || frame.player == 0) {
        _cameraPoseValid = NO;
        _cameraWorld = 0;
        [self noteCameraStatus:status now:now];
        return NO;
    }
    if (!CalenorWLIsValidCamera(camera)) {
        _cameraPoseValid = NO;
        _cameraCooldownUntil = now + 0.25;
        return NO;
    }

    simd_quatf q = simd_quaternion(camera.cameraToWorld);
    simd_float3 pos = camera.cameraToWorld.columns[3].xyz;
    simd_float3 fwd = simd_act(q, (simd_float3){0.0f, 0.0f, -1.0f});
    float yaw = atan2f(-fwd.x, fwd.z);
    float pitch = asinf(fmaxf(-1.0f, fminf(1.0f, fwd.y)));
    if (!isfinite(yaw) || !isfinite(pitch) || !isfinite(pos.x) || !isfinite(pos.y) || !isfinite(pos.z) ||
        !isfinite(fwd.x) || !isfinite(fwd.y) || !isfinite(fwd.z)) {
        _cameraPoseValid = NO;
        _cameraCooldownUntil = now + 0.25;
        return NO;
    }
    BOOL focalGame = isfinite(camera.projection.columns[0].x) && camera.projection.columns[0].x > 0.3f &&
                     isfinite(camera.projection.columns[1].y) && camera.projection.columns[1].y > 0.3f;
    _fovAssumed = !focalGame;
    float focalX = focalGame ? camera.projection.columns[0].x : 1.0f;
    float focalY = focalGame ? camera.projection.columns[1].y : 1.0f;
    if (outFocalX) *outFocalX = (double)focalX;
    if (outFocalY) *outFocalY = (double)focalY;

    if (!_cameraPoseValid || frame.world != _cameraWorld) {
        _cameraPoseValid = YES;
        _cameraWorld = frame.world;
        _cameraYaw = yaw;
        _cameraPitch = pitch;
        _cameraPos = pos;
        return NO;
    }

    float dYaw = yaw - _cameraYaw;
    while (dYaw > (float)M_PI) dYaw -= (float)(2.0 * M_PI);
    while (dYaw < -(float)M_PI) dYaw += (float)(2.0 * M_PI);
    float dPitch = pitch - _cameraPitch;
    simd_float3 deltaPos = pos - _cameraPos;
    _cameraYaw = yaw;
    _cameraPitch = pitch;
    _cameraPos = pos;

    // 传送/切世界/瞬移/单帧跳变：直接丢弃本帧，避免整屏爆闪拖影。
    if (fabsf(dYaw) > 1.5f || fabsf(dPitch) > 1.5f || simd_length(deltaPos) > 16.0f) return NO;

    double angular = hypot((double)dYaw, (double)dPitch) / dt;
    if (!isfinite(angular) || angular < kMinAngularSpeed) {
        if (outYaw) *outYaw = (double)dYaw;
        if (outPitch) *outPitch = (double)dPitch;
        return NO;
    }
    if (angular > 30.0) angular = 30.0;

    // 屏幕空间方向：yaw 主要产生水平位移（按宽高比放大），pitch 产生垂直位移。
    double dx = (double)dYaw * (double)focalX * aspect;
    double dy = (double)dPitch * (double)focalY;
    double mag = hypot(dx, dy);
    if (!isfinite(mag) || mag < 1e-7) return NO;
    if (outAngle) *outAngle = atan2(dy, dx);
    if (outAngularSpeed) *outAngularSpeed = angular;
    if (outYaw) *outYaw = (double)dYaw;
    if (outPitch) *outPitch = (double)dPitch;
    if (outFlowX) *outFlowX = dx;
    if (outFlowY) *outFlowY = dy;
    return YES;
}

- (void)noteCameraStatus:(CalenorGameCameraStatus)status now:(CFTimeInterval)now {
    switch (status) {
        case CalenorGameCameraUnsupportedImage:
        case CalenorGameCameraInvalidCode:
            _cameraCooldownUntil = now + kCameraCooldownUnsupported;
            break;
        case CalenorGameCameraNoWorld:
            _cameraCooldownUntil = now + kCameraCooldownNoWorld;
            break;
        case CalenorGameCameraReadFailed:
        case CalenorGameCameraInvalidFrame:
            _cameraCooldownUntil = now + kCameraCooldownFailure;
            break;
        case CalenorGameCameraReady:
        default:
            break;
    }
}

#pragma mark - 穿透窗与合成层（仅主线程；不触碰游戏视图层级）

- (CGRect)currentOverlayBounds {
    if (_overlayWindow && _overlayWindow.bounds.size.width >= 2.0 && _overlayWindow.bounds.size.height >= 2.0) {
        return _overlayWindow.bounds;
    }
    CGRect screen = MGFiniteRect(CalenorScreenBounds(nil), CGRectZero);
    return screen;
}

- (void)syncOverlayWindowBounds {
    if (!_overlayWindow) return;
    CGRect screen = MGFiniteRect(CalenorScreenBounds(nil), CGRectZero);
    if (screen.size.width >= 2.0 && screen.size.height >= 2.0 &&
        !CGSizeEqualToSize(_overlayWindow.bounds.size, screen.size)) {
        _overlayWindow.frame = screen;
    }
    UIViewController *rootVC = _overlayWindow.rootViewController;
    UIView *rootView = rootVC.view;
    if (rootView && !CGRectEqualToRect(rootView.frame, _overlayWindow.bounds)) {
        rootView.frame = _overlayWindow.bounds;
    }
}

- (void)validateOverlayWindow {
    if (![NSThread isMainThread]) return;
    if (!_overlayWindow) return;
    UIWindowScene *scene = CalenorActiveWindowScene();
    if (!scene || _overlayWindow.windowScene != scene) {
        [self removeOverlay];
        return;
    }
    [self syncOverlayWindowBounds];
    [self layoutOverlayIfNeeded];
}

// 日常层级 Normal+100：游戏之上、所有插件 HUD/菜单（StatusBar+10 起）之下。
// 仅手动 3 秒视觉测试期间临时抬到菜单窗（Alert+30）之上、快捷发言/悬浮球之下，
// 让用户在设置面板打开时也能直接看到拖影预览；测试结束立即降回。
- (void)applyOverlayWindowLevel {
    if (!_overlayWindow) return;
    BOOL testing = (_testDeadline > 0.0);
    UIWindowLevel want = testing ? (UIWindowLevel)(UIWindowLevelAlert + 31.0)
                                 : (UIWindowLevel)(UIWindowLevelNormal + 100.0);
    if (_overlayWindow.windowLevel != want) _overlayWindow.windowLevel = want;
}

- (BOOL)ensureOverlayWindow {
    if (_glesActive) return NO; // R89：GLES 后处理在游戏 FBO 内完成，绝不叠覆盖层
    if (kMGOverlayRetired) return NO; // R67：覆盖层方案退役，不再创建全屏模糊窗
    if (![NSThread isMainThread]) return NO;
    if (_overlayWindow) {
        [self applyOverlayWindowLevel];
        return _overlayView != nil;
    }
    UIWindowScene *scene = CalenorActiveWindowScene();
    if (!scene) return NO;
    CGRect bounds = MGFiniteRect(CalenorScreenBounds(nil), CGRectZero);
    if (bounds.size.width < 2.0 || bounds.size.height < 2.0) return NO;

    // 独立全屏穿透窗：位于游戏之上、所有插件 HUD/面板之下（Normal+100 < StatusBar+10 系列）。
    CalenorOverlayWindow *window = [CalenorOverlayWindow overlayWithFrame:bounds
                                                                    level:(UIWindowLevel)(UIWindowLevelNormal + 100.0)];
    window.touchThrough = YES;   // hitTest 恒 nil：所有触摸透传给游戏，零拦截
    window.backgroundColor = UIColor.clearColor;
    window.hidden = YES;         // 静止时整窗隐藏，零合成开销
    UIViewController *rootVC = window.rootViewController;
    UIView *rootView = rootVC.view;
    if (!rootView) return NO;
    rootView.backgroundColor = UIColor.clearColor;
    rootView.userInteractionEnabled = NO;
    rootView.frame = window.bounds;

    UIView *overlay = [[UIView alloc] initWithFrame:rootView.bounds];
    overlay.userInteractionEnabled = NO;
    overlay.backgroundColor = UIColor.clearColor;
    overlay.opaque = NO;
    overlay.clipsToBounds = YES;
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    overlay.hidden = YES;

    UIView *blur = nil;
    if (NSClassFromString(@"CABackdropLayer")) {
        MGBlurBackdropView *bv = [[MGBlurBackdropView alloc] initWithFrame:overlay.bounds];
        bv.backgroundColor = UIColor.clearColor;
        bv.opaque = NO;
        bv.userInteractionEnabled = NO;
        bv.alpha = 0.0;
        bv.hidden = YES;
        blur = bv;
    } else {
        UIVisualEffectView *ev = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
        ev.userInteractionEnabled = NO;
        ev.alpha = 0.0;
        ev.hidden = YES;
        blur = ev;
    }
    blur.frame = overlay.bounds;
    blur.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [overlay addSubview:blur];

    CALayer *streakLayer = nil; // R52：不再使用白色拖影层（避免白雾与假动态模糊）

    CAGradientLayer *mask = [CAGradientLayer layer];
    mask.type = kCAGradientLayerRadial;
    mask.startPoint = CGPointMake(0.5, 0.5);
    mask.endPoint = CGPointMake(0.5, 1.0);
    mask.colors = @[(id)UIColor.clearColor.CGColor, (id)[UIColor colorWithWhite:0.0 alpha:1.0].CGColor];
    mask.locations = @[@0.0, @1.0];
    mask.actions = @{@"locations": [NSNull null], @"bounds": [NSNull null], @"position": [NSNull null]};

    _overlayWindow = window;
    _overlayView = overlay;
    _blurView = blur;
    _streakLayer = streakLayer;
    _focusMaskLayer = mask;
    _windowHidden = YES;
    _maskApplied = NO;
    _maskLocationsValid = NO;
    _blurAlphaValid = NO;
    _lastBlurAlpha = 0.0;
    _overlayHidden = YES;
    _blurHidden = YES;
    _streakHidden = YES;
    _layoutSize = CGSizeZero;

    [rootView addSubview:overlay];
    [self applyOverlayWindowLevel];
    [self layoutOverlayIfNeeded];
    MGRenderStateSetHookInstalled(YES);
    MGRenderStateSetPath(@"ca_motion_trail");
    MGRenderStateSetStatus(@"相机方向拖影就绪");
    return YES;
}

- (void)layoutOverlayIfNeeded {
    if (!_overlayView || !_overlayWindow) return;
    UIView *rootView = _overlayWindow.rootViewController.view;
    if (rootView && !CGRectEqualToRect(rootView.frame, _overlayWindow.bounds)) {
        rootView.frame = _overlayWindow.bounds;
    }
    CGRect bounds = _overlayWindow.bounds;
    CGSize size = bounds.size;
    if (size.width < 2.0 || size.height < 2.0) return;
    if (CGRectEqualToRect(_overlayView.frame, bounds) && CGSizeEqualToSize(_layoutSize, size)) return;

    _overlayView.frame = bounds;
    _layoutSize = size;
    CGFloat w = size.width, h = size.height;
    _blurView.frame = CGRectMake(0.0, 0.0, w, h);
    CGFloat diag = hypot(w, h);
    if (!isfinite(diag) || diag < 1.0) diag = 1.0;
    // 子层 actions 已置 NSNull，直接写属性不会触发隐式动画，热路径无需 CATransaction。
    _streakLayer.bounds = CGRectMake(0.0, 0.0, diag, diag);
    _streakLayer.position = CGPointMake(w * 0.5, h * 0.5);
    _focusMaskLayer.frame = CGRectMake((w - diag) * 0.5, (h - diag) * 0.5, diag, diag);
    _streakAngleValid = NO;
    _maskLocationsValid = NO;
}

#pragma mark - 拖影纹理（一次性预渲染）

- (void)ensureStreakImageIfNeeded {
    if (_streakImage) return;
    const CGFloat side = kStreakTextureSide;
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(side, side), NO, 1.0);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) {
        UIGraphicsEndImageContext();
        return;
    }
    CGContextClearRect(ctx, CGRectMake(0.0, 0.0, side, side));
    [self drawStreaksInContext:ctx side:side];
    UIImage *image = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    _streakImage = image;
}

// 水平拖影纹理：透明底 + 多条软边白色细长条（确定性 LCG，无随机依赖）。
// 纹理只有 384px，铺满对角线后放大 4~6 倍并由线性过滤柔化，得到低开销方向拖影。
- (void)drawStreaksInContext:(CGContextRef)ctx side:(CGFloat)side {
    if (!ctx) return;
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    if (!space) return;
    CGFloat comps[12] = {1.0, 1.0, 1.0, 0.0,  1.0, 1.0, 1.0, 1.0,  1.0, 1.0, 1.0, 0.0};
    CGFloat locs[3] = {0.0, 0.42, 1.0};
    CGGradientRef grad = CGGradientCreateWithColorComponents(space, comps, locs, 3);
    CGColorSpaceRelease(space);
    if (!grad) return;

    uint32_t seed = 0x9E3779B9u;
    const int count = 46;
    for (int i = 0; i < count; i++) {
        seed = seed * 1664525u + 1013904223u;
        CGFloat y = ((CGFloat)((seed >> 8) & 0xFFFFu) / 65535.0) * side;
        seed = seed * 1664525u + 1013904223u;
        CGFloat len = side * (0.28 + 0.72 * ((CGFloat)((seed >> 8) & 0xFFFFu) / 65535.0));
        seed = seed * 1664525u + 1013904223u;
        CGFloat thickness = 1.5 + 4.0 * ((CGFloat)((seed >> 8) & 0xFFFFu) / 65535.0);
        seed = seed * 1664525u + 1013904223u;
        CGFloat alpha = 0.07 + 0.17 * ((CGFloat)((seed >> 8) & 0xFFFFu) / 65535.0);
        if (i < 6) {
            thickness = 2.0 + 2.0 * ((CGFloat)((seed >> 8) & 0xFFu) / 255.0);
            alpha = 0.26 + 0.10 * ((CGFloat)((seed >> 16) & 0xFFu) / 255.0);
        }
        seed = seed * 1664525u + 1013904223u;
        CGFloat x0 = ((CGFloat)((seed >> 8) & 0xFFFFu) / 65535.0) * (side - len);
        if (x0 < 0.0) x0 = 0.0;
        CGRect band = CGRectMake(x0, y - thickness * 0.5, len, thickness);
        CGContextSaveGState(ctx);
        CGContextSetAlpha(ctx, alpha);
        CGContextClipToRect(ctx, band);
        CGContextDrawLinearGradient(ctx, grad, CGPointMake(x0, y), CGPointMake(x0 + len, y), 0);
        CGContextRestoreGState(ctx);
    }
    CGGradientRelease(grad);
}

#pragma mark - 合成层更新

// 聚焦蒙版：中心透明（清晰）→ 外围不透明（模糊/拖影可见）。半径单位=半屏高归一，
// 蒙版层为覆盖全屏的正方形（边长=对角线），梯度半径恒为对角线一半，保证圆形清晰区。
- (void)updateFocusMaskForView:(UIView *)overlay settings:(MGSettings *)settings {
    if (!_focusMaskLayer || !overlay) return;
    // R59：严格按“聚焦”开关语义：
    //   聚焦关闭 → 不加蒙版，整屏都是模糊（动态模糊全屏生效）；
    //   聚焦打开 → 才启用中心清晰区蒙版，「清晰区半径 / 边缘过渡 / 聚焦强度」滑杆此时可调。
    UIView *maskHost = overlay;
    if (_blurView && [NSStringFromClass(_blurView.layer.class) containsString:@"Backdrop"]) maskHost = _blurView;
    if (!settings.focusEnabled) {
        if (_maskApplied || overlay.layer.mask != nil || _maskHostView.layer.mask != nil) {
            overlay.layer.mask = nil;
            _maskHostView.layer.mask = nil;
            _maskHostView = nil;
            _maskApplied = NO;
            _maskLocationsValid = NO;
        }
        return;
    }
    CGFloat w = _layoutSize.width, h = _layoutSize.height;
    CGFloat diag = hypot(w, h);
    if (!isfinite(diag) || diag < 1.0) diag = 1.0;
    double radius = fmax(0.01, fmin(0.60, settings.focusRadius));
    double feather = fmax(0.01, fmin(0.30, settings.focusFeather));
    // 清晰半径(px) = radius * 半屏高(h/2)；蒙版梯度半径(px) = diag/2 → 归一位置 = radius*h/diag。
    double rN = radius * (double)h / (double)diag;
    double fN = feather * (double)h / (double)diag;
    double lo = fmax(0.0, rN - fN);
    double hi = fmin(1.0, rN + fN);
    if (hi < lo + 0.01) hi = fmin(1.0, lo + 0.01);
    if (hi < lo) lo = fmax(0.0, hi - 0.01);
    BOOL locationsChanged = !_maskLocationsValid ||
        fabs(lo - (double)_cachedMaskLo) > 1e-4 || fabs(hi - (double)_cachedMaskHi) > 1e-4;
    if (!_maskApplied || _maskHostView != maskHost) {
        // R79：CABackdropLayer 不遵守祖先 mask，必须把径向蒙版直接挂在背景模糊层上；
        // 否则聚焦打开 = 全屏铺满模糊（用户实机症状）。
        overlay.layer.mask = nil;
        _maskHostView.layer.mask = nil;
        maskHost.layer.mask = _focusMaskLayer;
        _maskHostView = maskHost;
        _maskApplied = YES;
    }
    if (locationsChanged) {
        _focusMaskLayer.locations = @[@(lo), @(hi)];
        _cachedMaskLo = (CGFloat)lo;
        _cachedMaskHi = (CGFloat)hi;
        _maskLocationsValid = YES;
    }
}

// R73：按强度更新纯高斯半径（5~22pt），无 tint、无白雾。
- (void)updateBackdropBlurWithSettings:(MGSettings *)settings {
    if (!_blurView) return;
    Class backdropCls = NSClassFromString(@"CABackdropLayer");
    if (!backdropCls || ![_blurView.layer isKindOfClass:backdropCls]) return;
    @try {
        static id gauss = nil, motion = nil;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            Class filterCls = NSClassFromString(@"CAFilter");
            if (filterCls) {
                gauss = [filterCls filterWithName:@"gaussianBlur"];
                motion = [filterCls filterWithName:@"motionBlur"];
            }
        });
        if (!gauss) return;
        double inten = 0.45;
        if (settings.masterEnabled) inten = fmax(0.0, fmin(1.0, settings.intensity));
        if (settings.focusEnabled && settings.focusIntensity > 0.0) {
            double fi = fmax(0.0, fmin(1.0, settings.focusIntensity));
            if (fi > inten) inten = fi;
        }
        // R79：半径低通滤波——拖强度/相机速度突变不再让模糊半径一帧跳变（“跳屏”根因之一）；
        // 且只在半径实际变化 >0.12pt 时重写 filters，静止/微动时零 filter 重建开销。
        double targetRadius = 5.0 + 17.0 * inten;
        if (_smoothedBlurRadius <= 0.0) _smoothedBlurRadius = targetRadius;
        _smoothedBlurRadius += (targetRadius - _smoothedBlurRadius) * 0.16;
        double radius = _smoothedBlurRadius;
        double motionTarget = 0.0;
        if (settings.masterEnabled && _publishedIntensity > 0.02) {
            motionTarget = 3.0 + 8.0 * fmin(1.0, _publishedIntensity); // 轻微方向拖影（3~11pt）
        }
        if ([CalenorConfig shared].perfMode) {
            radius *= 0.72; // 覆盖层兜底路径在性能模式下降低模糊半径，不直接关闭
            motionTarget *= 0.65;
        }
        _smoothedTrial += (motionTarget - _smoothedTrial) * 0.14;
        double motionRadius = _smoothedTrial;
        double angle = _lastMotionAngle;
        BOOL need = fabs(radius - _lastAppliedBlurRadius) > 0.12 || fabs(motionRadius - _lastAppliedMotionRadius) > 0.18 || (_lastAppliedBlurRadius <= 0.0);
        if (need) {
            [gauss setValue:@(radius) forKey:@"inputRadius"];
            NSMutableArray *filters = [NSMutableArray arrayWithObject:gauss];
            if (motion && motionRadius > 0.25) {
                [motion setValue:@(motionRadius) forKey:@"inputRadius"];
                [motion setValue:@(angle) forKey:@"inputAngle"];
                [filters addObject:motion];
            }
            _blurView.layer.filters = filters;
            _lastAppliedBlurRadius = radius;
            _lastAppliedMotionRadius = motionRadius;
        }
        _blurView.layer.opacity = 1.0f;
    } @catch (__unused NSException *e) { }
}

- (void)applyOverlayBlurAlpha:(double)alpha {
    if (!_blurView) return;
    CGFloat a = (CGFloat)fmax(0.0, fmin(1.0, alpha));
    if (a < (CGFloat)kOverlayEpsilon) {
        if (!_blurHidden || _blurView.alpha != 0.0) {
            _blurView.hidden = YES;
            _blurView.alpha = 0.0;
            _blurHidden = YES;
            _blurAlphaValid = NO;
            _lastBlurAlpha = 0.0;
        }
        return;
    }
    if (_blurHidden) {
        _blurView.hidden = NO;
        _blurHidden = NO;
    }
    if (!_blurAlphaValid || fabs((double)a - (double)_lastBlurAlpha) > 0.002) {
        _blurView.alpha = a;
        _lastBlurAlpha = a;
        _blurAlphaValid = YES;
    }
}

- (void)applyOverlayStreaksAlpha:(double)alpha angle:(double)angle {
    if (!_streakLayer) return;
    CGFloat a = (CGFloat)fmax(0.0, fmin(kMotionMaxStreakAlpha, alpha));
    BOOL shouldHide = (a < (CGFloat)kOverlayEpsilon) || (_streakLayer.contents == nil);
    if (shouldHide) {
        if (!_streakHidden || _streakLayer.opacity > 0.0f) {
            _streakLayer.hidden = YES;
            _streakLayer.opacity = 0.0f;
            _streakHidden = YES;
        }
        return;
    }
    if (!isfinite(angle)) angle = 0.0;
    BOOL opacityChanged = fabs((double)_streakLayer.opacity - (double)a) > 0.002;
    BOOL angleChanged = !_streakAngleValid || fabs(angle - _streakAngle) > 0.0015;
    if (!_streakHidden && !opacityChanged && !angleChanged) return;
    if (_streakHidden) {
        _streakLayer.hidden = NO;
        _streakHidden = NO;
    }
    if (opacityChanged) _streakLayer.opacity = (float)a;
    if (angleChanged) {
        _streakLayer.transform = CATransform3DMakeRotation((CGFloat)angle, 0.0, 0.0, 1.0);
        _streakAngle = angle;
        _streakAngleValid = YES;
    }
}

- (void)hideOverlay {
    BOOL windowZero = (_overlayWindow == nil) || _windowHidden;
    BOOL overlayZero = (_overlayView == nil) || _overlayHidden;
    BOOL blurZero = (_blurView == nil) || (_blurView.alpha == 0.0 && _blurHidden);
    BOOL streakZero = (_streakLayer == nil) || (_streakLayer.opacity == 0.0f && _streakHidden);
    if (overlayZero && blurZero && streakZero && windowZero) return;
    if (_overlayView && !_overlayHidden) {
        _overlayView.hidden = YES;
        _overlayHidden = YES;
    }
    if (_blurView && (!_blurHidden || _blurView.alpha != 0.0)) {
        _blurView.hidden = YES;
        _blurView.alpha = 0.0;
        _blurHidden = YES;
        _blurAlphaValid = NO;
        _lastBlurAlpha = 0.0;
    }
    if (_streakLayer && (!_streakHidden || _streakLayer.opacity > 0.0f)) {
        _streakLayer.hidden = YES;
        _streakLayer.opacity = 0.0f;
        _streakHidden = YES;
    }
    if (_overlayWindow && !_windowHidden) {
        _overlayWindow.hidden = YES;
        _windowHidden = YES;
    }
}

- (void)removeOverlay {
    if (![NSThread isMainThread]) return;
    if (_overlayView) {
        _overlayView.layer.mask = nil;
        _overlayView.hidden = YES;
        [_overlayView removeFromSuperview];
    }
    if (_streakLayer) {
        _streakLayer.contents = nil;
        _streakLayer.hidden = YES;
    }
    if (_overlayWindow) {
        _overlayWindow.hidden = YES;
        _overlayWindow = nil;
    }
    _streakLayer = nil;
    _blurView = nil;
    _focusMaskLayer = nil;
    _overlayView = nil;
    _streakImage = nil;
    _windowHidden = YES;
    _maskApplied = NO;
    _maskLocationsValid = NO;
    _blurAlphaValid = NO;
    _lastBlurAlpha = 0.0;
    _overlayHidden = YES;
    _blurHidden = YES;
    _streakHidden = YES;
    _layoutSize = CGSizeZero;
    MGRenderStateSetHookInstalled(NO);
    MGRenderStateSetTargetLayer(NULL);
    MGRenderStateSetEncoderDispatched(NO);
}

#pragma mark - 视觉测试收尾

- (void)completeManualVisualTest {
    _manualTestRunning = NO;
    _testDeadline = 0.0;
    _testPresentDelta = MGRenderStatePresentSeenCount() - _testPresentStart;
    _testEncoderDelta = MGRenderStateEncoderCount() - _testEncoderStart;
    if (_testPresentDelta < 0) _testPresentDelta = 0;
    if (_testEncoderDelta < 0) _testEncoderDelta = 0;
    if (MGRenderStateIsBypassed()) {
        _testState = @"error";
        _testError = @"测试期间路径被 bypass";
    } else if (!_testOverlaySeen) {
        _testState = @"error";
        _testError = @"未找到可叠加的游戏画面";
    } else {
        _testState = @"completed";
        _testError = nil;
    }
}

- (void)cancelManualVisualTest {
    if (!_manualTestRunning) return;
    _manualTestRunning = NO;
    _testDeadline = 0.0;
    _testState = @"idle";
    _testError = nil;
}

#pragma mark - 诊断落盘（仅主线程取快照，后台只做文件 IO，不访问 self）

- (void)writeRuntimeDiag {
    NSString *backend = self.backend ?: @"unknown";
    BOOL hookInstalled = MGRenderStateHookInstalled();
    double intensity = _publishedIntensity;
    BOOL dispatched = MGRenderStateEncoderDispatched();
    BOOL bypassed = MGRenderStateIsBypassed();
    double t = CACurrentMediaTime();
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            NSArray<NSString *> *paths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
            NSString *docs = paths.firstObject;
            if (!docs) return;
            NSString *line = [NSString stringWithFormat:
                @"backend=%@ hook=%d intensity=%.3f dispatched=%d bypassed=%d t=%.0f\n",
                backend, hookInstalled ? 1 : 0, intensity, dispatched ? 1 : 0, bypassed ? 1 : 0, t];
            NSString *file = [docs stringByAppendingPathComponent:@"calenor_mg_status.txt"];
            NSString *prev = [NSString stringWithContentsOfFile:file encoding:NSUTF8StringEncoding error:NULL];
            NSString *content = prev.length ? [prev stringByAppendingString:line] : line;
            if (content.length > 3000) content = [content substringFromIndex:content.length - 3000];
            [content writeToFile:file atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        }
    });
}

@end
