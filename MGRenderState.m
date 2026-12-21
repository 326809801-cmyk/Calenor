#import "MGRenderState.h"
#import "MGSettings.h"
#import <stdatomic.h>
#import <os/lock.h>
#import <math.h>
#import <QuartzCore/QuartzCore.h>

NSString *const MGRenderStateStatusDidChangeNotification = @"MGRenderStateStatusDidChange";

static double MGSanitizeFocusValue(double value, double lo, double hi, double fallback) {
    if (!isfinite(value)) return fallback;
    if (value < lo) return lo;
    if (value > hi) return hi;
    return value;
}

// 发布量消毒：NaN/Inf/越界一律回安全值，避免 shader 收到非有限系数产生 NaN 扩散（白雾/花屏来源之一）。
static double MGSanitize01(double value) {
    if (!isfinite(value)) return 0.0;
    if (value < 0.0) return 0.0;
    if (value > 1.0) return 1.0;
    return value;
}

static double MGSanitizeFinite(double value, double fallback) {
    return isfinite(value) ? value : fallback;
}

static _Atomic double gPublishedIntensity = 0.0;
static _Atomic double gPublishedDirectionX = 0.0;
static _Atomic double gPublishedDirectionY = 0.0;
static _Atomic BOOL gPublishedFocusEnabled = NO;
static _Atomic double gPublishedFocusRadius = 0.22;
static _Atomic double gPublishedFocusFeather = 0.045;
static _Atomic double gPublishedFocusIntensity = 0.35;
static _Atomic double gPublishedTestPhase = -1.0;
static _Atomic double gPublishedDeltaYaw = 0.0;
static _Atomic double gPublishedDeltaPitch = 0.0;
static _Atomic double gPublishedFocalX = 1.0;
static _Atomic double gPublishedFocalY = 1.0;
static _Atomic double gPublishedAspect = 1.0;
static _Atomic double gPublishedDtNorm = 1.0;
static _Atomic double gPublishedVelocityMaxPx = 0.0;
static _Atomic double gPublishedFlowRotX = 0.0;
static _Atomic double gPublishedFlowRotY = 0.0;
static _Atomic double gPublishedFlowTrX = 0.0;
static _Atomic double gPublishedFlowTrY = 0.0;
static _Atomic BOOL gAccumReady = NO;
static _Atomic BOOL gPublishedCameraDriven = NO;
static _Atomic BOOL gEncoderDispatched = NO;
static _Atomic int gEncoderDispatchedCount = 0;
static _Atomic BOOL gHookInstalled = NO;
static _Atomic int gPresentSeenCount = 0;
static _Atomic int gHeartbeatSeenCount = 0;
static _Atomic double gLastHeartbeatTime = 0.0;
static _Atomic BOOL gTouchRotationSeen = NO;
static _Atomic BOOL gCopySourceSeen = NO;
static _Atomic int gQualityDivisor = 4;
static _Atomic BOOL gBlurPerformanceMode = NO;
static _Atomic int gBlurSampleCount = 0;
static _Atomic BOOL gRenderActive = NO;
static _Atomic BOOL gRenderBypassed = NO;
static _Atomic(void *) gTargetLayer = NULL;
// 重构模糊取证状态（全部 atomic，无锁；心跳热路径只写计数，不做分配/字符串/线程跳转）。
static _Atomic int gTriggerSource = 0;
static _Atomic double gPublishedAngularSpeed = 0.0;
static _Atomic double gPublishedShutterPx = 0.0;
static _Atomic int gIdleFramesSkipped = 0;
static _Atomic BOOL gPerfBypass = NO;
static _Atomic BOOL gNeighborMaxSeen = NO;
static _Atomic int gUiTouchRejectedCount = 0;
static _Atomic int gEntryFramebuffer = 0;
static _Atomic int gCompositeFramebuffer = 0;
static _Atomic BOOL gCompositeTargetNonDefault = NO;
static _Atomic int gMetalPresentReachedCount = 0;
static _Atomic int gMetalLayerMismatchCount = 0;

static _Atomic int gRenderStage = 0;
// 诊断字符串跨线程读写（主线程写、后台/自检读）：统一用短临界区保护，避免 ARC 非原子
// strong 指针并发读写造成的悬垂/过度释放。仅诊断路径使用，不在渲染热路径上。
static os_unfair_lock gStringStateLock = OS_UNFAIR_LOCK_INIT;
static NSString *gRenderPath = @"";
static NSString *gRenderStatus = @"";

void MGRenderStatePublish(double intensity, double directionX, double directionY, double testPhase) {
    double safeIntensity = MGSanitize01(intensity);
    double safeDirX = MGSanitizeFinite(directionX, 0.0);
    double safeDirY = MGSanitizeFinite(directionY, 0.0);
    double dirMag = sqrt(safeDirX * safeDirX + safeDirY * safeDirY);
    if (dirMag > 1.0) {
        safeDirX /= dirMag;
        safeDirY /= dirMag;
    }
    double safePhase = MGSanitizeFinite(testPhase, -1.0);
    atomic_store_explicit(&gPublishedIntensity, safeIntensity, memory_order_relaxed);
    atomic_store_explicit(&gPublishedDirectionX, safeDirX, memory_order_relaxed);
    atomic_store_explicit(&gPublishedDirectionY, safeDirY, memory_order_relaxed);
    atomic_store_explicit(&gPublishedTestPhase, safePhase, memory_order_relaxed);
    MGSettings *settings = [MGSettings sharedSettings];
    // shader 侧防御：半径/过渡为 0、负数或 NaN 时回退安全值，避免 smoothstep 边缘退化。
    double safeRadius = MGSanitizeFocusValue(settings.focusRadius, 0.01, 0.60, 0.15);
    double safeFeather = MGSanitizeFocusValue(settings.focusFeather, 0.01, 0.30, 0.045);
    atomic_store_explicit(&gPublishedFocusEnabled, settings.focusEnabled, memory_order_relaxed);
    atomic_store_explicit(&gPublishedFocusRadius, safeRadius, memory_order_relaxed);
    atomic_store_explicit(&gPublishedFocusFeather, safeFeather, memory_order_relaxed);
    double safeFocusIntensity = MGSanitize01(settings.focusIntensity);
    atomic_store_explicit(&gPublishedFocusIntensity, safeFocusIntensity, memory_order_relaxed);
    atomic_store_explicit(&gRenderActive,
        (intensity > 0.001 || testPhase >= 0.0 || (settings.focusEnabled && safeFocusIntensity > 0.001)),
        memory_order_release);
}

BOOL MGRenderStateIsActive(void) {
    return atomic_load_explicit(&gRenderActive, memory_order_acquire);
}

double MGRenderStateIntensity(void) {
    return atomic_load_explicit(&gPublishedIntensity, memory_order_relaxed);
}

double MGRenderStateDirectionX(void) {
    return atomic_load_explicit(&gPublishedDirectionX, memory_order_relaxed);
}

double MGRenderStateDirectionY(void) {
    return atomic_load_explicit(&gPublishedDirectionY, memory_order_relaxed);
}

void MGRenderStatePublishRotation(double deltaYaw, double deltaPitch, double focalX, double focalY,
                                  double aspect, double dtNorm, double velocityMaxPx) {
    atomic_store_explicit(&gPublishedDeltaYaw, MGSanitizeFinite(deltaYaw, 0.0), memory_order_relaxed);
    atomic_store_explicit(&gPublishedDeltaPitch, MGSanitizeFinite(deltaPitch, 0.0), memory_order_relaxed);
    atomic_store_explicit(&gPublishedFocalX, focalX > 1e-3 && isfinite(focalX) ? focalX : 1.0, memory_order_relaxed);
    atomic_store_explicit(&gPublishedFocalY, focalY > 1e-3 && isfinite(focalY) ? focalY : 1.0, memory_order_relaxed);
    atomic_store_explicit(&gPublishedAspect, aspect > 1e-3 && isfinite(aspect) ? aspect : 1.0, memory_order_relaxed);
    atomic_store_explicit(&gPublishedDtNorm, dtNorm > 0.0 && isfinite(dtNorm) ? dtNorm : 1.0, memory_order_relaxed);
    atomic_store_explicit(&gPublishedVelocityMaxPx, velocityMaxPx >= 0.0 && isfinite(velocityMaxPx) ? velocityMaxPx : 0.0, memory_order_relaxed);
}

double MGRenderStateDeltaYaw(void) { return atomic_load_explicit(&gPublishedDeltaYaw, memory_order_relaxed); }
double MGRenderStateDeltaPitch(void) { return atomic_load_explicit(&gPublishedDeltaPitch, memory_order_relaxed); }
double MGRenderStateFocalX(void) { return atomic_load_explicit(&gPublishedFocalX, memory_order_relaxed); }
double MGRenderStateFocalY(void) { return atomic_load_explicit(&gPublishedFocalY, memory_order_relaxed); }
double MGRenderStateAspect(void) { return atomic_load_explicit(&gPublishedAspect, memory_order_relaxed); }
double MGRenderStateDtNorm(void) { return atomic_load_explicit(&gPublishedDtNorm, memory_order_relaxed); }
double MGRenderStateVelocityMaxPx(void) { return atomic_load_explicit(&gPublishedVelocityMaxPx, memory_order_relaxed); }

void MGRenderStateSetVelocityFlow(double rotX, double rotY, double trX, double trY) {
    atomic_store_explicit(&gPublishedFlowRotX, MGSanitizeFinite(rotX, 0.0), memory_order_relaxed);
    atomic_store_explicit(&gPublishedFlowRotY, MGSanitizeFinite(rotY, 0.0), memory_order_relaxed);
    atomic_store_explicit(&gPublishedFlowTrX, MGSanitizeFinite(trX, 0.0), memory_order_relaxed);
    atomic_store_explicit(&gPublishedFlowTrY, MGSanitizeFinite(trY, 0.0), memory_order_relaxed);
}
double MGRenderStateFlowRotX(void) { return atomic_load_explicit(&gPublishedFlowRotX, memory_order_relaxed); }
double MGRenderStateFlowRotY(void) { return atomic_load_explicit(&gPublishedFlowRotY, memory_order_relaxed); }
double MGRenderStateFlowTrX(void) { return atomic_load_explicit(&gPublishedFlowTrX, memory_order_relaxed); }
double MGRenderStateFlowTrY(void) { return atomic_load_explicit(&gPublishedFlowTrY, memory_order_relaxed); }
void MGRenderStateSetAccumReady(BOOL ready) { atomic_store_explicit(&gAccumReady, ready, memory_order_release); }
BOOL MGRenderStateAccumReady(void) { return atomic_load_explicit(&gAccumReady, memory_order_acquire); }

void MGRenderStateSetCameraDriven(BOOL driven) {
    atomic_store_explicit(&gPublishedCameraDriven, driven, memory_order_relaxed);
}

BOOL MGRenderStateCameraDriven(void) { return atomic_load_explicit(&gPublishedCameraDriven, memory_order_relaxed); }

void MGRenderStateSetEncoderDispatched(BOOL dispatched) {
    atomic_store_explicit(&gEncoderDispatched, dispatched, memory_order_release);
    if (dispatched) atomic_fetch_add_explicit(&gEncoderDispatchedCount, 1, memory_order_relaxed);
}

BOOL MGRenderStateEncoderDispatched(void) { return atomic_load_explicit(&gEncoderDispatched, memory_order_acquire); }

int MGRenderStateEncoderCount(void) { return atomic_load_explicit(&gEncoderDispatchedCount, memory_order_relaxed); }

void MGRenderStateSetHookInstalled(BOOL installed) {
    atomic_store_explicit(&gHookInstalled, installed, memory_order_release);
}

BOOL MGRenderStateHookInstalled(void) { return atomic_load_explicit(&gHookInstalled, memory_order_acquire); }

void MGRenderStateMarkPresentSeen(void) {
    atomic_fetch_add_explicit(&gPresentSeenCount, 1, memory_order_relaxed);
}

int MGRenderStatePresentSeenCount(void) { return atomic_load_explicit(&gPresentSeenCount, memory_order_relaxed); }

void MGRenderStateMarkHeartbeat(void) {
    atomic_fetch_add_explicit(&gHeartbeatSeenCount, 1, memory_order_relaxed);
    atomic_store_explicit(&gLastHeartbeatTime, CACurrentMediaTime(), memory_order_release);
}

int MGRenderStateHeartbeatSeenCount(void) { return atomic_load_explicit(&gHeartbeatSeenCount, memory_order_relaxed); }

BOOL MGRenderStateHeartbeatActive(void) {
    double last = atomic_load_explicit(&gLastHeartbeatTime, memory_order_acquire);
    if (last <= 0.0) return NO;
    return (CACurrentMediaTime() - last) <= 0.5;
}

void MGRenderStateSetTouchRotationSeen(BOOL seen) {
    if (seen) atomic_store_explicit(&gTouchRotationSeen, YES, memory_order_release);
}

BOOL MGRenderStateTouchRotationSeen(void) { return atomic_load_explicit(&gTouchRotationSeen, memory_order_acquire); }

void MGRenderStateSetCopySourceSeen(BOOL seen) {
    if (seen) atomic_store_explicit(&gCopySourceSeen, YES, memory_order_release);
}

BOOL MGRenderStateCopySourceSeen(void) { return atomic_load_explicit(&gCopySourceSeen, memory_order_acquire); }

// 捕获路径：热路径用 atomic 标签去重，仅在标签变化时更新字符串；心跳钩子每帧数千次调用不得分配/跳转线程。
static _Atomic int gCapturePathTag = 0;
static NSString *gCapturePath = @"";
static int MGCapturePathTagForString(NSString *path) {
    if ([path isEqualToString:@"gles_heartbeat"]) return 1;
    if ([path isEqualToString:@"gles_present"]) return 2;
    if ([path isEqualToString:@"metal_present"]) return 3;
    return 0;
}
void MGRenderStateSetCapturePath(NSString *path) {
    int tag = MGCapturePathTagForString(path);
    int old = atomic_load_explicit(&gCapturePathTag, memory_order_relaxed);
    if (tag == old) return;
    atomic_store_explicit(&gCapturePathTag, tag, memory_order_relaxed);
    if ([NSThread isMainThread]) {
        NSString *copy = path ?: @"";
        os_unfair_lock_lock(&gStringStateLock);
        gCapturePath = copy;
        os_unfair_lock_unlock(&gStringStateLock);
    } else {
        NSString *copy = [path copy];
        dispatch_async(dispatch_get_main_queue(), ^{
            os_unfair_lock_lock(&gStringStateLock);
            gCapturePath = copy ?: @"";
            os_unfair_lock_unlock(&gStringStateLock);
        });
    }
}

NSString *MGRenderStateCapturePath(void) {
    os_unfair_lock_lock(&gStringStateLock);
    NSString *path = gCapturePath;
    os_unfair_lock_unlock(&gStringStateLock);
    return [path copy];
}

BOOL MGRenderStateFocusEnabled(void) {
    return atomic_load_explicit(&gPublishedFocusEnabled, memory_order_relaxed);
}

double MGRenderStateFocusRadius(void) {
    return atomic_load_explicit(&gPublishedFocusRadius, memory_order_relaxed);
}

double MGRenderStateFocusFeather(void) {
    return atomic_load_explicit(&gPublishedFocusFeather, memory_order_relaxed);
}

void MGRenderStateSetFocusIntensity(double intensity) {
    atomic_store_explicit(&gPublishedFocusIntensity, MGSanitize01(intensity), memory_order_relaxed);
}

double MGRenderStateFocusIntensity(void) {
    return atomic_load_explicit(&gPublishedFocusIntensity, memory_order_relaxed);
}

double MGRenderStateTestPhase(void) {
    return atomic_load_explicit(&gPublishedTestPhase, memory_order_relaxed);
}

void MGRenderStateSetQualityDivisor(int divisor) {
    // L3/L4：1–8 分辨率除数；2=半分辨率，4=性能模式 1/4 分辨率。
    if (divisor < 1) divisor = 1;
    if (divisor > 8) divisor = 8;
    atomic_store_explicit(&gQualityDivisor, divisor, memory_order_release);
}

int MGRenderStateQualityDivisor(void) {
    return atomic_load_explicit(&gQualityDivisor, memory_order_acquire);
}

void MGRenderStateSetBlurPerformanceMode(BOOL performanceMode) {
    atomic_store_explicit(&gBlurPerformanceMode, performanceMode ? YES : NO, memory_order_release);
}

BOOL MGRenderStateBlurPerformanceMode(void) {
    return atomic_load_explicit(&gBlurPerformanceMode, memory_order_acquire);
}

void MGRenderStateSetBlurSampleCount(int count) {
    if (count < 0) count = 0;
    if (count > 9) count = 9;
    atomic_store_explicit(&gBlurSampleCount, count, memory_order_release);
}

int MGRenderStateBlurSampleCount(void) {
    return atomic_load_explicit(&gBlurSampleCount, memory_order_acquire);
}

void MGRenderStateSetTriggerSource(int source) {
    atomic_store_explicit(&gTriggerSource, source, memory_order_relaxed);
}
int MGRenderStateTriggerSource(void) {
    return atomic_load_explicit(&gTriggerSource, memory_order_relaxed);
}
void MGRenderStateSetAngularSpeed(double radPerSec) {
    if (isfinite(radPerSec) && radPerSec >= 0.0)
        atomic_store_explicit(&gPublishedAngularSpeed, radPerSec, memory_order_relaxed);
}
double MGRenderStateAngularSpeedLast(void) {
    return atomic_load_explicit(&gPublishedAngularSpeed, memory_order_relaxed);
}
void MGRenderStateSetShutterPx(double px) {
    if (isfinite(px) && px >= 0.0)
        atomic_store_explicit(&gPublishedShutterPx, px, memory_order_relaxed);
}
double MGRenderStateShutterPxLast(void) {
    return atomic_load_explicit(&gPublishedShutterPx, memory_order_relaxed);
}
void MGRenderStateMarkIdleFrameSkipped(void) {
    atomic_fetch_add_explicit(&gIdleFramesSkipped, 1, memory_order_relaxed);
}
int MGRenderStateIdleFramesSkipped(void) {
    return atomic_load_explicit(&gIdleFramesSkipped, memory_order_relaxed);
}
void MGRenderStateSetPerfBypass(BOOL bypassed) {
    atomic_store_explicit(&gPerfBypass, bypassed, memory_order_release);
}
BOOL MGRenderStatePerfBypass(void) {
    return atomic_load_explicit(&gPerfBypass, memory_order_acquire);
}
void MGRenderStateSetNeighborMaxSeen(BOOL seen) {
    if (seen) atomic_store_explicit(&gNeighborMaxSeen, YES, memory_order_release);
}
BOOL MGRenderStateNeighborMaxSeen(void) {
    return atomic_load_explicit(&gNeighborMaxSeen, memory_order_acquire);
}
void MGRenderStateSetUiTouchRejectedCount(int count) {
    atomic_store_explicit(&gUiTouchRejectedCount, count, memory_order_relaxed);
}
int MGRenderStateUiTouchRejectedCount(void) {
    return atomic_load_explicit(&gUiTouchRejectedCount, memory_order_relaxed);
}
void MGRenderStateSetEntryFramebuffer(int name) {
    atomic_store_explicit(&gEntryFramebuffer, name, memory_order_relaxed);
}
int MGRenderStateEntryFramebuffer(void) {
    return atomic_load_explicit(&gEntryFramebuffer, memory_order_relaxed);
}
void MGRenderStateSetCompositeFramebuffer(int name) {
    atomic_store_explicit(&gCompositeFramebuffer, name, memory_order_relaxed);
}
int MGRenderStateCompositeFramebuffer(void) {
    return atomic_load_explicit(&gCompositeFramebuffer, memory_order_relaxed);
}
void MGRenderStateSetCompositeTargetNonDefault(BOOL nonDefault) {
    atomic_store_explicit(&gCompositeTargetNonDefault, nonDefault, memory_order_release);
}
BOOL MGRenderStateCompositeTargetNonDefault(void) {
    return atomic_load_explicit(&gCompositeTargetNonDefault, memory_order_acquire);
}
void MGRenderStateMarkMetalPresentReached(void) {
    atomic_fetch_add_explicit(&gMetalPresentReachedCount, 1, memory_order_relaxed);
}
int MGRenderStateMetalPresentReachedCount(void) {
    return atomic_load_explicit(&gMetalPresentReachedCount, memory_order_relaxed);
}
void MGRenderStateMarkMetalLayerMismatch(void) {
    atomic_fetch_add_explicit(&gMetalLayerMismatchCount, 1, memory_order_relaxed);
}
int MGRenderStateMetalLayerMismatchCount(void) {
    return atomic_load_explicit(&gMetalLayerMismatchCount, memory_order_relaxed);
}

void MGRenderStateSetBypassed(BOOL bypassed) {
    atomic_store_explicit(&gRenderBypassed, bypassed, memory_order_release);
    if (bypassed) {
        MGRenderStateSetStatus(@"渲染路径异常，模糊已停用");
    }
}

BOOL MGRenderStateIsBypassed(void) {
    return atomic_load_explicit(&gRenderBypassed, memory_order_acquire);
}

void MGRenderStateSetTargetLayer(void *layer) {
    atomic_store_explicit(&gTargetLayer, layer, memory_order_release);
}

void *MGRenderStateTargetLayer(void) {
    return atomic_load_explicit(&gTargetLayer, memory_order_acquire);
}

void MGRenderStateSetStage(int stage) {
    atomic_store_explicit(&gRenderStage, stage, memory_order_relaxed);
}

int MGRenderStateStage(void) {
    return atomic_load_explicit(&gRenderStage, memory_order_relaxed);
}

const char *MGRenderStateStageTag(void) {
    switch (MGRenderStateStage()) {
        case MGRenderStageGLInit: return "gles.init";
        case MGRenderStageGLSave: return "gles.save_state";
        case MGRenderStageGLSource: return "gles.source_lookup";
        case MGRenderStageGLBlit: return "gles.blit_source";
        case MGRenderStageGLVelocity: return "gles.velocity";
        case MGRenderStageGLTile: return "gles.tilemax";
        case MGRenderStageGLNeighbor: return "gles.neighbor";
        case MGRenderStageGLGather: return "gles.gather";
        case MGRenderStageGLComposite: return "gles.composite";
        case MGRenderStageGLRestore: return "gles.restore";
        case MGRenderStageMetalPrep: return "metal.prepare";
        case MGRenderStageMetalBlit: return "metal.blit";
        case MGRenderStageMetalVelocity: return "metal.velocity";
        case MGRenderStageMetalTile: return "metal.tilemax";
        case MGRenderStageMetalNeighbor: return "metal.neighbor";
        case MGRenderStageMetalGather: return "metal.gather";
        default: return "none";
    }
}

void MGRenderStateSetPath(NSString *path) {
    if (![NSThread isMainThread]) {
        NSString *copy = [path copy];
        dispatch_async(dispatch_get_main_queue(), ^{
            MGRenderStateSetPath(copy);
        });
        return;
    }
    NSString *copy = path ?: @"";
    os_unfair_lock_lock(&gStringStateLock);
    gRenderPath = copy;
    os_unfair_lock_unlock(&gStringStateLock);
}

NSString *MGRenderStatePath(void) {
    os_unfair_lock_lock(&gStringStateLock);
    NSString *path = gRenderPath;
    os_unfair_lock_unlock(&gStringStateLock);
    return [path copy];
}

void MGRenderStateSetStatus(NSString *status) {
    if (![NSThread isMainThread]) {
        NSString *copy = [status copy];
        dispatch_async(dispatch_get_main_queue(), ^{
            MGRenderStateSetStatus(copy);
        });
        return;
    }
    NSString *copy = status ?: @"";
    os_unfair_lock_lock(&gStringStateLock);
    gRenderStatus = copy;
    os_unfair_lock_unlock(&gStringStateLock);
    // 锁外发通知：观察者回调里可安全再次读取 MGRenderStateStatus/Path。
    [[NSNotificationCenter defaultCenter] postNotificationName:MGRenderStateStatusDidChangeNotification object:nil];
}

NSString *MGRenderStateStatus(void) {
    os_unfair_lock_lock(&gStringStateLock);
    NSString *status = gRenderStatus;
    os_unfair_lock_unlock(&gStringStateLock);
    return [status copy];
}