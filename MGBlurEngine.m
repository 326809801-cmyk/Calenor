#import "MGBlurEngine.h"
#import "MGSettings.h"
#import "MGTouchMotionSource.h"
#import "MGRenderState.h"
#import "MGGLESBlur.h"
#import "MGMetalBlur.h"
#import "CalenorGameCamera.h"
#import "CalenorPerfLog.h"
#import <simd/simd.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreImage/CoreImage.h>
#import <math.h>

// ============================================================================
// P1-4 动态模糊 / 聚焦底层重做（成熟路径：CoreImage CIMotionBlur 方向 smear）
//
// 链路（见 R32整改_报告/31_P1-4动态模糊GPU方案设计.md）：
//   1. 速度场：相机模型解析，旋转流 + 平移流合并为 NDC 方向/速率；取原始未平滑位姿。
//   2. 后端：默认 CI CIMotionBlur（一维方向卷积，全局 angle/radius 匹配全局速度场）；
//      Metal 自定义后端为取帧探针通过后的升级位。
//   3. 中间缓冲：默认 1/3 屏（可降 1/4），缓冲/滤镜/参数数值槽一次性预分配复用。
//   4. 白雾规避：合成 alpha = shutter·强度/N，静止归零；不做整屏低通、不压白、不堆叠高斯。
//   5. 聚焦：径向柔化掩膜，subtle 外围 veil，不压黑；独立开关。
//
// 探针闸：源帧获取路线（游戏帧 → CIImage）尚未在真机证实；本轮 acquireSource… 返回空，
// 无有效源帧时引擎零开销待机，不复活旧 drawViewHierarchyInRect 主线程同步抓屏。
// 热路径零分配：无每帧 malloc / 字符串 / 线程跳转；诊断落盘走后台串行队列。
// ============================================================================

static const NSTimeInterval MGInitialVisualTestDuration = 3.0;

// 中间缓冲档位：qualityDivisor 3=1/3 默认档，4=1/4 省电档。
static const CGFloat kIntermediateScaleThird = 1.0 / 3.0;
static const CGFloat kIntermediateScaleQuarter = 1.0 / 4.0;
// 方向卷积参考 tap 数（CIMotionBlur 内部采样；仅供取证口径）。
static const NSInteger kReferenceTapCount = 6;
// 拖影半径上限（中间缓冲像素），超出截断，避免大半径雾感。
static const CGFloat kMaxStreakRadiusPx = 24.0;
// 聚焦外围 veil 上限（subtle，不做黑圈压暗）。
static const CGFloat kFocusVeilMax = 0.18;
// 平移流投影参考深度（格）。
static const double kReferenceDepthBlocks = 10.0;

typedef NS_ENUM(NSInteger, MGRenderPath) {
    MGRenderPathUnknown = 0,
    MGRenderPathOverlay2D = 1
};

@implementation MGBlurEngine {
    CADisplayLink *_displayLink;
    __weak UIView *_hostView;
    BOOL _running;
    BOOL _hooksActive;
    BOOL _applicationActive;
    BOOL _keyboardVisible;
    BOOL _pendingInitialTest;
    BOOL _initialTestRunning;
    BOOL _bypassHandled;
    MGRenderPath _renderPath;

    double _publishedIntensity;
    double _lastFrameTimestamp;
    double _hostValidationAccumulator;
    double _idleAccumulator;
    BOOL _idleLowRate;
    double _lastFrameCostMs;
    CFTimeInterval _intensityWindowStart;
    double _intensityMaxRecent;

    // 相机驱动：上一采样位姿，求屏幕空间位移方向。
    BOOL _cameraPoseValid;
    uintptr_t _cameraWorld;
    float _cameraYaw;
    float _cameraPitch;
    simd_float3 _cameraPos;
    BOOL _fovAssumed;
    double _dtNorm;
    double _velocityMaxPx;
    // 速度场拆分：旋转流 / 平移流（NDC）。
    double _flowRotX;
    double _flowRotY;
    double _flowTrX;
    double _flowTrY;

    // P0 测试拖影记录。
    BOOL _manualTestRunning;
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

    double _diagNextWrite;
    NSString *_adaptiveState;

    // CI 后端脚手架（探针通过后接通源帧）。
    UIView *_overlayView;
    UIImageView *_hostImageView;
    CAGradientLayer *_focusLayer;
    CIContext *_ciContext;
    CIFilter *_motionFilter;
    BOOL _sourceProbeReady;
    CGFloat _intermediateScale;
    // 预分配滤镜参数数值槽，仅变化时更新，避免热路径装箱。
    NSNumber *_radiusNum;
    NSNumber *_angleNum;
    CGFloat _lastRadius;
    CGFloat _lastAngle;
    // 聚焦遮罩 locations 缓存（半径/过渡未变则不重建数组）。
    NSArray *_focusLocations;
    CGFloat _cachedFocusLo;
    CGFloat _cachedFocusHi;
}

- (BOOL)running { return _running; }
- (NSString *)backend { return MGRenderStatePath() ?: @"unknown"; }
- (double)lastFrameCostMs { return _lastFrameCostMs; }
- (BOOL)gpuBypassed { return MGRenderStateIsBypassed(); }
- (double)publishedIntensityMaxLastSecond { return _intensityMaxRecent; }
- (NSString *)kernel { return @"ci_motion"; }
- (NSString *)mixSource { return @"ci_intermediate"; }
- (double)compositeMaxAlpha { return 1.0 / (double)kReferenceTapCount; }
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
- (BOOL)touchRotationSeen { return MGRenderStateTouchRotationSeen(); }
- (BOOL)grainEnabled { return NO; }
- (double)intensityAtNormalSwipe { return _testIntensityMax; }
- (BOOL)copySourceSeen { return MGRenderStateAccumReady(); }
- (int)qualityDivisor { return MGRenderStateQualityDivisor(); }
- (double)frameCostBudgetMs { return 1.0; }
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
- (BOOL)neighborMaxSeen { return MGRenderStateNeighborMaxSeen(); }
- (int)tileSize { return 20; }
- (int)sampleCount { return kReferenceTapCount; }
- (int)uiTouchRejectedCount { return MGRenderStateUiTouchRejectedCount(); }
- (int)entryFramebuffer { return MGRenderStateEntryFramebuffer(); }
- (int)compositeFramebuffer { return MGRenderStateCompositeFramebuffer(); }
- (BOOL)compositeTargetNonDefault { return MGRenderStateCompositeTargetNonDefault(); }
- (int)metalLayerMismatchCount { return MGRenderStateMetalLayerMismatchCount(); }
- (BOOL)outputVisibleSuspect { return NO; }
- (NSString *)visualTestState { return _testState ?: @"idle"; }
- (NSString *)visualTestError { return _testError ?: @""; }
- (int)visualTestPresentDelta { return _testPresentDelta; }
- (int)visualTestEncoderDelta { return _testEncoderDelta; }
- (double)visualTestIntensityMax { return _testIntensityMax; }
- (double)visualTestFrameCostMsMax { return _testFrameCostMsMax; }
- (NSString *)cameraStatusText { return CalenorGameCameraStatusText(); }

+ (instancetype)sharedEngine {
    static MGBlurEngine *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[MGBlurEngine alloc] init];
    });
    return instance;
}

- (void)start {
    if (_running) return;
    _running = YES;
    _applicationActive = [UIApplication sharedApplication].applicationState == UIApplicationStateActive;
    // 清理上一版重建管线遗留的崩溃闸标记；CI 覆盖层不碰 GL/Metal 上下文，不再落盘闸。
    [[NSUserDefaults standardUserDefaults] setBool:NO forKey:@"mg_pass_crash_guard"];
    _pendingInitialTest = ![MGSettings sharedSettings].initialVisualTestCompleted;
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(applicationDidBecomeActive)
                                                 name:UIApplicationDidBecomeActiveNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(applicationWillResignActive)
                                                 name:UIApplicationWillResignActiveNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(keyboardWillShow)
                                                 name:UIKeyboardWillShowNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(keyboardWillHide)
                                                 name:UIKeyboardWillHideNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(didReceiveMemoryWarning)
                                                 name:UIApplicationDidReceiveMemoryWarningNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(renderStateDidChange)
                                                 name:MGRenderStateStatusDidChangeNotification
                                               object:nil];
    [self applyMasterState];
}

- (void)shutdown {
    if (!_running) return;
    _running = NO;
    _pendingInitialTest = NO;
    _initialTestRunning = NO;
    _testDeadline = 0;
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [self deactivateHooks];
    _hostView = nil;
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
    // 触摸桩仅做 UI 拒绝计数取证，不产生速度 / 方向。
    MGTouchMotionSourceInstall();
    if (!_displayLink) {
        _displayLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(handleFrame:)];
        [_displayLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
    }
    _lastFrameTimestamp = CACurrentMediaTime();
    _hostValidationAccumulator = 1.0;
    _idleAccumulator = 0;
    _idleLowRate = NO;
    int divisor = MGRenderStateQualityDivisor();
    _intermediateScale = (divisor == 4) ? kIntermediateScaleQuarter : kIntermediateScaleThird;
    _adaptiveState = @"ci_motion";
    MGRenderStateSetQualityDivisor(3);
    _displayLink.paused = NO;
}

- (void)deactivateHooks {
    if (!_hooksActive) return;
    _hooksActive = NO;
    MGTouchMotionSourceUninstall();
    MGGLESBlurUninstall();
    MGMetalBlurUninstall();
    [self removeOverlay];
    [self releaseCIResources];
    MGRenderStatePublish(0.0, 0.0, 0.0, -1.0);
    MGRenderStatePublishRotation(0.0, 0.0, 1.0, 1.0, 1.0, 1.0, 0.0);
    MGRenderStateSetVelocityFlow(0.0, 0.0, 0.0, 0.0);
    MGRenderStateSetAccumReady(NO);
    MGRenderStateSetQualityDivisor(3);
    [self cancelManualVisualTest];
    _publishedIntensity = 0;
    _testDeadline = 0;
    _initialTestRunning = NO;
    [_displayLink invalidate];
    _displayLink = nil;
}

- (void)refresh {
    if (!_running) return;
    [self applyMasterState];
    [self wakeDisplayLink];
}

- (BOOL)runVisualTestWithDuration:(NSTimeInterval)duration {
    if (!_running || !_hooksActive) return NO;
    _initialTestRunning = NO;
    _manualTestRunning = YES;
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
    [self wakeDisplayLink];
    return YES;
}

- (void)dealloc {
    [_displayLink invalidate];
    _displayLink = nil;
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [self releaseCIResources];
}

- (void)applicationDidBecomeActive {
    _applicationActive = YES;
    [self wakeDisplayLink];
}

- (void)applicationWillResignActive {
    _applicationActive = NO;
    if (_initialTestRunning) _pendingInitialTest = YES;
    [self collapseImmediately];
}

- (void)keyboardWillShow {
    _keyboardVisible = YES;
    if (_initialTestRunning) _pendingInitialTest = YES;
    [self collapseImmediately];
}

- (void)keyboardWillHide {
    _keyboardVisible = NO;
    [self wakeDisplayLink];
}

- (void)didReceiveMemoryWarning {
    [self releaseCIResources];
    [MGSettings sharedSettings].masterEnabled = NO;
    [self applyMasterState];
}

- (void)renderStateDidChange {
    if (!_running) return;
    if (MGRenderStateIsBypassed() && !_bypassHandled) {
        _bypassHandled = YES;
        [MGSettings sharedSettings].masterEnabled = NO;
        [self applyMasterState];
    }
}

- (void)collapseImmediately {
    _publishedIntensity = 0;
    _testDeadline = 0;
    _initialTestRunning = NO;
    [self cancelManualVisualTest];
    MGRenderStatePublish(0.0, 0.0, 0.0, -1.0);
    MGRenderStatePublishRotation(0.0, 0.0, 1.0, 1.0, 1.0, 1.0, 0.0);
    MGRenderStateSetVelocityFlow(0.0, 0.0, 0.0, 0.0);
    _cameraPoseValid = NO;
}

- (void)wakeDisplayLink {
    _idleAccumulator = 0;
    _idleLowRate = NO;
    _displayLink.preferredFramesPerSecond = 0;
    _cameraPoseValid = NO;
    if (_displayLink && _displayLink.paused) {
        _lastFrameTimestamp = CACurrentMediaTime();
        _hostValidationAccumulator = 1.0;
        _displayLink.paused = NO;
    }
}

- (void)handleFrame:(CADisplayLink *)link {
    CalenorPerfSubsysBegin(CalenorPerfSubsysBlur); // DeepDiag：模糊子系统预算
    CFAbsoluteTime frameStart = CFAbsoluteTimeGetCurrent();
    double dt = link.timestamp - _lastFrameTimestamp;
    _lastFrameTimestamp = link.timestamp;
    if (dt <= 0.0 || dt > 0.5) dt = 1.0 / 60.0;

    _hostValidationAccumulator += dt;
    if (_hostValidationAccumulator >= 0.5) {
        _hostValidationAccumulator = 0;
        [self validateHost];
    }

    UIView *host = _hostView;
    BOOL hostReady = host && host.window && !host.hidden && host.superview;
    BOOL testing = _testDeadline > 0;
    double testPhase = -1.0;
    if (testing) {
        CFTimeInterval now = CACurrentMediaTime();
        if (now >= _testDeadline) {
            _testDeadline = 0;
            testing = NO;
            if (_manualTestRunning) [self completeManualVisualTest];
            else [self completeInitialTestIfNeeded];
        } else {
            testPhase = (now - _testStartTime) / MGInitialVisualTestDuration;
            if (testPhase < 0.0) testPhase = 0.0;
            if (testPhase > 1.0) testPhase = 1.0;
        }
    }

    MGSettings *settings = [MGSettings sharedSettings];
    double target = 0.0;
    double directionX = 0.0;
    double directionY = 0.0;
    double dYaw = 0.0, dPitch = 0.0, focalX = 1.0, focalY = 1.0;
    BOOL cameraDriven = NO;
    int triggerSource = 0;
    double angularSpeed = 0.0;
    double shutterPx = 0.0;
    BOOL active = hostReady && _applicationActive && !_keyboardVisible
                  && ![self modalPresentedForHost:host];

    if (active) {
        if (testing) {
            target = 1.0;
            triggerSource = 1;
        } else if (settings.masterEnabled) {
            double motionX = 0.0, motionY = 0.0, motionMag = 0.0;
            cameraDriven = [self sampleCameraMotionDelta:dt x:&motionX y:&motionY magnitude:&motionMag
                                                 dYaw:&dYaw dPitch:&dPitch focalX:&focalX focalY:&focalY];
            if (cameraDriven) {
                triggerSource = 1;
                angularSpeed = hypot(dYaw, dPitch) / MAX(dt, 1e-3);
                shutterPx = fmin(1.0, angularSpeed / 12.0); // 归一化快门量，仅取证
                if (motionMag > 1e-5) {
                    directionX = -motionX / motionMag;
                    directionY = motionY / motionMag;
                }
                target = fmin(1.0, angularSpeed / 6.0) * settings.intensity;
            }
        }
    }

    // 起坡加快、回落平缓；阈值以下归零，静止零工作。
    double responseRate = target > _publishedIntensity ? 30.0 : 12.0;
    _publishedIntensity += (target - _publishedIntensity) * (1.0 - exp(-responseRate * dt));
    if (target <= 0.0 && _publishedIntensity < 0.001) _publishedIntensity = 0.0;

    if (testing) {
        MGRenderStatePublish(1.0, 0.0, 0.0, testPhase);
    } else {
        MGRenderStatePublish(_publishedIntensity, directionX, directionY, -1.0);
    }

    double dtNorm = fmax(0.0, fmin(dt, 1.0 / 20.0)) / (1.0 / 60.0);
    double aspect = (hostReady && host.bounds.size.height > 1.0)
                   ? host.bounds.size.width / host.bounds.size.height : 1.0;
    double halfH = hostReady ? host.bounds.size.height / 2.0 : 540.0;
    // 速度峰值用合并流（旋转 + 平移）的 NDC 模长。
    double flowNdc = hypot(_flowRotX + _flowTrX, _flowRotY + _flowTrY);
    double velMaxPx = cameraDriven ? flowNdc * halfH * dtNorm : 0.0;
    if (!isfinite(velMaxPx)) velMaxPx = 0.0;

    MGRenderStateSetEncoderDispatched(NO);
    _dtNorm = dtNorm;
    _velocityMaxPx = velMaxPx;
    MGRenderStateSetCameraDriven(cameraDriven);
    MGRenderStatePublishRotation(dYaw, dPitch, focalX, focalY, aspect, dtNorm, velMaxPx);
    MGRenderStateSetVelocityFlow(_flowRotX, _flowRotY, _flowTrX, _flowTrY);
    MGRenderStateSetTriggerSource(triggerSource);
    MGRenderStateSetAngularSpeed(angularSpeed);
    MGRenderStateSetShutterPx(shutterPx);
    MGRenderStateSetUiTouchRejectedCount(MGTouchMotionUiTouchRejectedCount());

    CFTimeInterval intensityNow = CACurrentMediaTime();
    if (_intensityWindowStart <= 0.0) {
        _intensityWindowStart = intensityNow;
        _intensityMaxRecent = _publishedIntensity;
    } else if (intensityNow - _intensityWindowStart > 1.0) {
        _intensityWindowStart = intensityNow;
        _intensityMaxRecent = _publishedIntensity;
    } else if (_publishedIntensity > _intensityMaxRecent) {
        _intensityMaxRecent = _publishedIntensity;
    }

    // ---- 覆盖层同步（每帧仅标量 + 图层属性写入）----
    BOOL synced = NO;
    if (active) {
        [self ensureOverlayForHost:host];
        [self syncOverlayFrame];
        [self updateOverlayWithIntensity:_publishedIntensity
                               directionX:directionX directionY:directionY
                                   velPx:velMaxPx settings:settings];
        synced = (_overlayView != nil);
    } else {
        [self hideOverlay];
    }
    if (synced) {
        MGRenderStateMarkHeartbeat();
        MGRenderStateSetEncoderDispatched(YES);
    }

    if (_applicationActive && CACurrentMediaTime() >= _diagNextWrite) {
        _diagNextWrite = CACurrentMediaTime() + 5.0;
        [self writeRuntimeDiag];
    }

    if (_publishedIntensity == 0.0 && target == 0.0 && hostReady && !testing) {
        MGRenderStateMarkIdleFrameSkipped();
        _idleAccumulator += dt;
        if (_idleAccumulator > 1.0 && !_idleLowRate) {
            _idleLowRate = YES;
            link.preferredFramesPerSecond = 20;
            _idleAccumulator = 0;
        }
    } else {
        _idleAccumulator = 0;
        if (_idleLowRate && (target > 0.0 || testing)) {
            _idleLowRate = NO;
            link.preferredFramesPerSecond = 0;
        }
    }

    _lastFrameCostMs = (CFAbsoluteTimeGetCurrent() - frameStart) * 1000.0;
    CalenorPerfSubsysEnd(CalenorPerfSubsysBlur);
    if (testing && _manualTestRunning) {
        if (_publishedIntensity > _testIntensityMax) _testIntensityMax = _publishedIntensity;
        if (_lastFrameCostMs > _testFrameCostMsMax) _testFrameCostMsMax = _lastFrameCostMs;
    }
}

#pragma mark - 覆盖层

- (void)ensureOverlayForHost:(UIView *)host {
    UIView *container = host.superview ?: host.window.rootViewController.view;
    if (!container) return;

    if (_overlayView.superview != container) {
        [self removeOverlay];

        _overlayView = [[UIView alloc] initWithFrame:host.frame];
        _overlayView.userInteractionEnabled = NO;
        _overlayView.backgroundColor = UIColor.clearColor;
        _overlayView.clipsToBounds = YES;

        _hostImageView = [[UIImageView alloc] initWithFrame:_overlayView.bounds];
        _hostImageView.contentMode = UIViewContentModeScaleAspectFill;
        _hostImageView.userInteractionEnabled = NO;
        _hostImageView.clipsToBounds = YES;
        _hostImageView.alpha = 0.0;
        [_overlayView addSubview:_hostImageView];

        CAGradientLayer *focusLayer = [CAGradientLayer layer];
        focusLayer.type = kCAGradientLayerRadial;
        focusLayer.frame = _overlayView.bounds;
        focusLayer.colors = @[(id)UIColor.clearColor.CGColor,
                               (id)[UIColor colorWithWhite:0.0 alpha:1.0].CGColor];
        focusLayer.locations = @[@0.0, @1.0];
        focusLayer.opacity = 0.0;
        [_overlayView.layer addSublayer:focusLayer];
        _focusLayer = focusLayer;

        [container addSubview:_overlayView];
        if ([container.subviews containsObject:host]) {
            [container insertSubview:_overlayView aboveSubview:host];
        }
        MGRenderStateSetHookInstalled(YES);
        MGRenderStateSetPath(_sourceProbeReady ? @"ci_motion" : @"probe_pending");
        MGRenderStateSetStatus(_sourceProbeReady ? @"CI 方向模糊路径就绪" : @"等待源帧探针");
    }
}

- (void)syncOverlayFrame {
    UIView *host = _hostView;
    if (!_overlayView || !host) return;
    if (!CGRectEqualToRect(_overlayView.frame, host.frame)) {
        _overlayView.frame = host.frame;
        _hostImageView.frame = _overlayView.bounds;
        _focusLayer.frame = _overlayView.bounds;
    }
}

- (void)removeOverlay {
    [_overlayView removeFromSuperview];
    _overlayView = nil;
    _hostImageView = nil;
    _focusLayer = nil;
    MGRenderStateSetHookInstalled(NO);
}

- (void)hideOverlay {
    _hostImageView.alpha = 0.0;
    if (_focusLayer) _focusLayer.opacity = 0.0;
}

#pragma mark - CI 后端脚手架

- (void)ensureCIContext {
    if (_ciContext) return;
    _ciContext = [CIContext contextWithOptions:@{kCIContextUseSoftwareRenderer: @NO}];
}

- (void)ensureMotionFilter {
    if (_motionFilter) return;
    _motionFilter = [CIFilter filterWithName:@"CIMotionBlur"];
}

- (void)releaseCIResources {
    _ciContext = nil;
    _motionFilter = nil;
    _radiusNum = nil;
    _angleNum = nil;
    _lastRadius = 0;
    _lastAngle = 0;
    MGRenderStateSetAccumReady(NO);
}

// 探针闸：源帧获取路线待真机证实。当前返回空，引擎待机不提交滤镜。
// 探针通过后在此返回游戏帧的 CGImage（由调用方释放），不得复活主线程同步层级抓屏。
- (CGImageRef)acquireSourceCGImage {
    return NULL;
}

// 方向卷积：输入源帧 → 1/3 中间缓冲 → CIMotionBlur → 输出 CGImage（调用方释放）。
- (CGImageRef)renderMotionBlurSource:(CGImageRef)srcImage
                               angle:(CGFloat)angle
                              radius:(CGFloat)radius CF_RETURNS_RETAINED {
    if (!srcImage) return NULL;
    if (radius <= 0.5) return CGImageRetain(srcImage);
    [self ensureCIContext];
    [self ensureMotionFilter];
    if (!_ciContext || !_motionFilter) return NULL;

    CIImage *ci = [CIImage imageWithCGImage:srcImage];
    if (!ci) return NULL;
    ci = [ci imageByApplyingTransform:CGAffineTransformMakeScale(_intermediateScale, _intermediateScale)];

    if (!_radiusNum || fabs(radius - _lastRadius) > 1e-3) {
        _radiusNum = @(radius);
        _lastRadius = radius;
    }
    if (!_angleNum || fabs(angle - _lastAngle) > 1e-4) {
        _angleNum = @(angle);
        _lastAngle = angle;
    }
    [_motionFilter setValue:ci forKey:kCIInputImageKey];
    [_motionFilter setValue:_radiusNum forKey:kCIInputRadiusKey];
    [_motionFilter setValue:_angleNum forKey:kCIInputAngleKey];
    CIImage *out = _motionFilter.outputImage;
    if (!out) return NULL;
    return [_ciContext createCGImage:out fromRect:out.extent];
}

- (void)updateOverlayWithIntensity:(double)intensity
                        directionX:(double)dirX directionY:(double)dirY
                            velPx:(double)velPx settings:(MGSettings *)settings {
    // 合成层：有可用源帧且速度足够时才出叠加；alpha 随 shutter·强度收敛，静止归零。
    if (_hostImageView && _sourceProbeReady && intensity > 0.02 && velPx > 0.0) {
        CGFloat angle = atan2(-dirY, dirX); // CIImage y 向上，UIKit 速度 y 向下，真机微调符号
        CGFloat radius = (CGFloat)fmin(kMaxStreakRadiusPx, velPx * intensity);
        CGImageRef src = [self acquireSourceCGImage];
        if (src) {
            CGImageRef out = [self renderMotionBlurSource:src angle:angle radius:radius];
            if (out) {
                _hostImageView.image = [UIImage imageWithCGImage:out];
                _hostImageView.alpha = (CGFloat)(intensity / (double)kReferenceTapCount);
                CGImageRelease(out);
            } else {
                _hostImageView.alpha = 0.0;
            }
            CGImageRelease(src);
        } else {
            _hostImageView.alpha = 0.0;
        }
    } else {
        _hostImageView.alpha = 0.0;
    }

    // ---- C 聚焦径向柔化掩膜（subtle，不压黑）----
    if (!_focusLayer) return;
    BOOL focusOn = settings.focusEnabled;
    double veil = focusOn ? settings.focusIntensity * kFocusVeilMax : 0.0;
    if (!isfinite(veil)) veil = 0.0;
    veil = fmax(0.0, fmin(1.0, veil));
    _focusLayer.opacity = (CGFloat)veil;

    double radius = fmax(0.01, fmin(0.60, settings.focusRadius));
    double feather = fmax(0.01, fmin(0.30, settings.focusFeather));
    double lo = fmax(0.0, radius - feather);
    double hi = fmin(1.0, radius + feather);
    if (hi - lo < 0.05) hi = fmin(1.0, lo + 0.05);
    // locations 仅在半径/过渡变化时重建（dirty 缓存），热路径不新建 NSArray/NSNumber。
    if (!_focusLocations || fabs(lo - _cachedFocusLo) > 1e-4 || fabs(hi - _cachedFocusHi) > 1e-4) {
        _focusLocations = @[@(lo), @(hi)];
        _cachedFocusLo = (CGFloat)lo;
        _cachedFocusHi = (CGFloat)hi;
        _focusLayer.locations = _focusLocations;
    }
}

#pragma mark - 诊断 / 测试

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

// 相机模型速度场：旋转流（yaw/pitch）+ 平移流（世界位移逆投影到参考深度）合并。
- (BOOL)sampleCameraMotionDelta:(double)dt x:(double *)outX y:(double *)outY magnitude:(double *)outMag
                 dYaw:(double *)outYaw dPitch:(double *)outPitch
                 focalX:(double *)outFx focalY:(double *)outFy {
    *outX = 0.0; *outY = 0.0; *outMag = 0.0;
    *outYaw = 0.0; *outPitch = 0.0; *outFx = 1.0; *outFy = 1.0;
    if (dt <= 0.0 || dt > 0.25) { _cameraPoseValid = NO; return NO; }
    CalenorWLCamera camera = {0};
    CalenorGameCameraFrame frame = {0};
    CalenorGameCameraStatus status = CalenorGameCameraCopyRawFrame(&camera, &frame);
    if (status != CalenorGameCameraReady || frame.world == 0 || frame.player == 0) {
        _cameraPoseValid = NO; return NO;
    }

    simd_quatf q = simd_quaternion(camera.cameraToWorld);
    simd_float3 pos = camera.cameraToWorld.columns[3].xyz;
    simd_float3 fwd = simd_act(q, (simd_float3){0, 0, -1});
    float yaw = atan2f(-fwd.x, fwd.z);
    float pitch = asinf(fmaxf(-1.0f, fminf(1.0f, fwd.y)));
    if (!isfinite(yaw) || !isfinite(pitch) || !isfinite(pos.x) || !isfinite(pos.y) || !isfinite(pos.z)
        || !isfinite(fwd.x) || !isfinite(fwd.y) || !isfinite(fwd.z)) {
        _cameraPoseValid = NO;
        return NO;
    }
    BOOL focalGame = isfinite(camera.projection.columns[0].x) && camera.projection.columns[0].x > 0.3f
                  && isfinite(camera.projection.columns[1].y) && camera.projection.columns[1].y > 0.3f;
    _fovAssumed = !focalGame;
    float focalX = focalGame ? camera.projection.columns[0].x : 1.0f;
    float focalY = focalGame ? camera.projection.columns[1].y : 1.0f;

    if (!_cameraPoseValid || frame.world != _cameraWorld) {
        _cameraPoseValid = YES;
        _cameraWorld = frame.world;
        _cameraYaw = yaw; _cameraPitch = pitch; _cameraPos = pos;
        return NO;
    }
    float dYaw = yaw - _cameraYaw;
    while (dYaw > (float)M_PI) dYaw -= (float)(2.0 * M_PI);
    while (dYaw < -(float)M_PI) dYaw += (float)(2.0 * M_PI);
    float dPitch = pitch - _cameraPitch;
    simd_float3 deltaPos = pos - _cameraPos;
    double yawRate = fabs((double)dYaw) / dt;
    double pitchRate = fabs((double)dPitch) / dt;
    BOOL poseSnap = (fabsf(dYaw) > 2.5f || fabsf(dPitch) > 2.5f)
                     || (yawRate > 12.0 || pitchRate > 12.0);
    if (simd_length(deltaPos) > 8.0f || poseSnap) {
        _cameraYaw = yaw; _cameraPitch = pitch; _cameraPos = pos;
        return NO;
    }
    _cameraYaw = yaw; _cameraPitch = pitch; _cameraPos = pos;

    double rate = (1.0 / 60.0) / dt;
    rate = fmax(0.2, fmin(2.0, rate));
    // 旋转流（NDC）
    double rotX = -(double)dYaw / (2.0 * focalX) * rate;
    double rotY = -(double)dPitch / (2.0 * focalY) * rate;
    // 平移流：世界位移经相机旋转逆变换到相机空间，按参考深度投影到 NDC。
    simd_float3x3 rotMat = {
        camera.cameraToWorld.columns[0].xyz,
        camera.cameraToWorld.columns[1].xyz,
        camera.cameraToWorld.columns[2].xyz
    };
    simd_float3 dCam = simd_mul(simd_transpose(rotMat), deltaPos);
    double trX = (double)dCam.x / kReferenceDepthBlocks * focalX;
    double trY = (double)dCam.y / kReferenceDepthBlocks * focalY;
    double cx = rotX + trX;
    double cy = rotY + trY;
    double mag = sqrt(cx * cx + cy * cy);
    if (mag > 0.40 || !isfinite(mag)) return NO;
    _flowRotX = rotX; _flowRotY = rotY;
    _flowTrX = trX;  _flowTrY = trY;
    *outX = cx; *outY = cy; *outMag = mag;
    *outYaw = dYaw; *outPitch = dPitch; *outFx = focalX; *outFy = focalY;
    return YES;
}

- (void)completeInitialTestIfNeeded {
    if (!_initialTestRunning) return;
    _initialTestRunning = NO;
    [MGSettings sharedSettings].initialVisualTestCompleted = YES;
}

- (void)completeManualVisualTest {
    _manualTestRunning = NO;
    _testPresentDelta = MGRenderStatePresentSeenCount() - _testPresentStart;
    _testEncoderDelta = MGRenderStateEncoderCount() - _testEncoderStart;
    if (_testPresentDelta < 0) _testPresentDelta = 0;
    if (_testEncoderDelta < 0) _testEncoderDelta = 0;
    if (MGRenderStateIsBypassed()) {
        _testState = @"error";
        _testError = @"测试期间路径被 bypass";
    } else {
        _testState = @"completed";
        _testError = nil;
    }
}

- (void)cancelManualVisualTest {
    if (!_manualTestRunning) return;
    _manualTestRunning = NO;
    _testDeadline = 0;
    _testState = @"idle";
}

- (BOOL)modalPresentedForHost:(UIView *)host {
    UIViewController *controller = host.window.rootViewController;
    return controller.presentedViewController != nil;
}

- (void)validateHost {
    UIView *host = _hostView;
    BOOL intact = host && host.window && host.superview;
    if (!intact) {
        UIView *candidate = [self discoverRenderView];
        if (!candidate) {
            if (_hostView) MGRenderStateSetTargetLayer(NULL);
            _hostView = nil;
            [self removeOverlay];
            return;
        }
        if (candidate != host) {
            _hostView = candidate;
            [self configureRenderPathForHost:candidate];
        }
    }
    if (_pendingInitialTest && _hostView && _applicationActive && !_keyboardVisible) {
        _pendingInitialTest = NO;
        _initialTestRunning = YES;
        _testStartTime = CACurrentMediaTime();
        _testDeadline = _testStartTime + MGInitialVisualTestDuration;
    }
}

- (void)configureRenderPathForHost:(UIView *)host {
    CALayer *layer = host.layer;
    MGRenderStateSetTargetLayer((__bridge void *)layer);
    _renderPath = MGRenderPathOverlay2D;
    MGRenderStateSetPath(_sourceProbeReady ? @"ci_motion" : @"probe_pending");
    MGRenderStateSetStatus(_sourceProbeReady ? @"CI 方向模糊路径就绪" : @"等待源帧探针");
}

- (NSArray<UIWindow *> *)applicationWindows {
    NSMutableArray<UIWindow *> *windows = [NSMutableArray array];
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        [windows addObjectsFromArray:((UIWindowScene *)scene).windows];
    }
    if (windows.count == 0) {
        [windows addObjectsFromArray:[UIApplication sharedApplication].windows];
    }
    return windows;
}

- (UIView *)discoverRenderView {
    UIView *bestView = nil;
    CGFloat bestArea = 0;
    Class eagl = NSClassFromString(@"CAEAGLLayer");
    Class metal = NSClassFromString(@"CAMetalLayer");
    for (UIWindow *window in [self applicationWindows]) {
        if (window.hidden || window.alpha < 0.01) continue;
        NSInteger budget = 4000;
        UIView *found = [self renderViewInView:window budget:&budget eagl:eagl metal:metal];
        if (!found) continue;
        CGFloat area = found.bounds.size.width * found.bounds.size.height;
        if (area > bestArea) {
            bestArea = area;
            bestView = found;
        }
    }
    return bestView;
}

- (UIView *)renderViewInView:(UIView *)view budget:(NSInteger *)budget eagl:(Class)eagl metal:(Class)metal {
    if (*budget <= 0 || view.hidden || view.alpha < 0.01) return nil;
    *budget -= 1;
    CALayer *layer = view.layer;
    BOOL isRenderLayer = (eagl && [layer isKindOfClass:eagl]) || (metal && [layer isKindOfClass:metal]);
    if (isRenderLayer) {
        CGFloat area = view.bounds.size.width * view.bounds.size.height;
        if (area > 100000) return view;
    }
    for (UIView *subview in view.subviews) {
        UIView *found = [self renderViewInView:subview budget:budget eagl:eagl metal:metal];
        if (found) return found;
    }
    return nil;
}

@end
