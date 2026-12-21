#import <Foundation/Foundation.h>

extern NSString *const MGRenderStateStatusDidChangeNotification;

void MGRenderStatePublish(double intensity, double directionX, double directionY, double testPhase);
// P0 第六轮：重投影逐像素 velocity——delta 旋转（yaw/pitch rad）+ 投影焦距 + 帧时间归一 + 钳制前峰值流速。
void MGRenderStatePublishRotation(double deltaYaw, double deltaPitch, double focalX, double focalY,
                                  double aspect, double dtNorm, double velocityMaxPx);
// P1-2 速度场拆分：旋转流 / 平移流（NDC），累积器就绪标志。
void MGRenderStateSetVelocityFlow(double rotX, double rotY, double trX, double trY);
double MGRenderStateFlowRotX(void);
double MGRenderStateFlowRotY(void);
double MGRenderStateFlowTrX(void);
double MGRenderStateFlowTrY(void);
void MGRenderStateSetAccumReady(BOOL ready);
BOOL MGRenderStateAccumReady(void);
BOOL MGRenderStateIsActive(void);
double MGRenderStateIntensity(void);
double MGRenderStateDirectionX(void);
double MGRenderStateDirectionY(void);
double MGRenderStateDeltaYaw(void);
double MGRenderStateDeltaPitch(void);
double MGRenderStateFocalX(void);
double MGRenderStateFocalY(void);
double MGRenderStateAspect(void);
double MGRenderStateDtNorm(void);
double MGRenderStateVelocityMaxPx(void);
void MGRenderStateSetCameraDriven(BOOL driven);
BOOL MGRenderStateCameraDriven(void);
void MGRenderStateSetEncoderDispatched(BOOL dispatched);
BOOL MGRenderStateEncoderDispatched(void);
int MGRenderStateEncoderCount(void);
// P0 钩子链路取证：当前后端 present 钩子是否真实安装成功；原 present 回调实际到达计数。
void MGRenderStateSetHookInstalled(BOOL installed);
BOOL MGRenderStateHookInstalled(void);
void MGRenderStateMarkPresentSeen(void);
int MGRenderStatePresentSeenCount(void);
// P0 捕获根治：渲染线程每帧心跳（GL C 符号 interpose / Metal present 兜底）与触摸视角旋转 latch。
void MGRenderStateMarkHeartbeat(void);
int MGRenderStateHeartbeatSeenCount(void);
BOOL MGRenderStateHeartbeatActive(void);
void MGRenderStateSetTouchRotationSeen(BOOL seen);
BOOL MGRenderStateTouchRotationSeen(void);
void MGRenderStateSetCapturePath(NSString *path);
NSString *MGRenderStateCapturePath(void);
// R3 白雾取证：拷回的源帧是否为非白/非空真实帧（均值/方差阈值判定后置位 latch）。
void MGRenderStateSetCopySourceSeen(BOOL seen);
BOOL MGRenderStateCopySourceSeen(void);
BOOL MGRenderStateFocusEnabled(void);
double MGRenderStateFocusRadius(void);
double MGRenderStateFocusFeather(void);
// 聚焦-only 外围模糊强度（独立于动态模糊强度）；0..1，NaN/越界回退安全值。
void MGRenderStateSetFocusIntensity(double intensity);
double MGRenderStateFocusIntensity(void);
double MGRenderStateTestPhase(void);
void MGRenderStateSetQualityDivisor(int divisor);
int MGRenderStateQualityDivisor(void);
// L3/L4：性能模式只降低模糊/聚焦的采样数与处理分辨率，不关闭效果。
// normal = 半分辨率 + 7 采样；performance = 1/4 分辨率 + 5 采样。
void MGRenderStateSetBlurPerformanceMode(BOOL performanceMode);
BOOL MGRenderStateBlurPerformanceMode(void);
void MGRenderStateSetBlurSampleCount(int count);
int MGRenderStateBlurSampleCount(void);

// 重构模糊（reconstruction12）取证/状态：触发源、角速度、快门像素、静止跳过帧、性能旁路、NeighborMax latch。
void MGRenderStateSetTriggerSource(int source); // 0=none 1=camera（触摸兜底已删除）
int MGRenderStateTriggerSource(void);
void MGRenderStateSetAngularSpeed(double radPerSec);
double MGRenderStateAngularSpeedLast(void);
void MGRenderStateSetShutterPx(double px);
double MGRenderStateShutterPxLast(void);
void MGRenderStateMarkIdleFrameSkipped(void);
int MGRenderStateIdleFramesSkipped(void);
void MGRenderStateSetPerfBypass(BOOL bypassed);
BOOL MGRenderStatePerfBypass(void);
void MGRenderStateSetNeighborMaxSeen(BOOL seen);
BOOL MGRenderStateNeighborMaxSeen(void);
// UI 触摸拒绝计数：插件窗/摇杆/自定义控件拖动被拒绝进入速度场的累计次数。
void MGRenderStateSetUiTouchRejectedCount(int count);
int MGRenderStateUiTouchRejectedCount(void);
// 合成目标取证：GLES 入口/合成 FBO 名；Metal present 到达与图层失配计数。
void MGRenderStateSetEntryFramebuffer(int name);
int MGRenderStateEntryFramebuffer(void);
void MGRenderStateSetCompositeFramebuffer(int name);
int MGRenderStateCompositeFramebuffer(void);
void MGRenderStateSetCompositeTargetNonDefault(BOOL nonDefault);
BOOL MGRenderStateCompositeTargetNonDefault(void);
void MGRenderStateMarkMetalPresentReached(void);
int MGRenderStateMetalPresentReachedCount(void);
void MGRenderStateMarkMetalLayerMismatch(void);
int MGRenderStateMetalLayerMismatchCount(void);

void MGRenderStateSetBypassed(BOOL bypassed);
BOOL MGRenderStateIsBypassed(void);

void MGRenderStateSetTargetLayer(void *layer);
void *MGRenderStateTargetLayer(void);

// R24 崩溃取证：GPU pass 阶段面包屑（固定编码；崩溃 dump 会带上最后一次阶段）。
// 只用 atomic int + 静态字符串，信号 handler 里可直接 write，不做分配/锁/ObjC。
typedef enum {
    MGRenderStageNone = 0,
    MGRenderStageGLInit = 1,
    MGRenderStageGLSave = 2,
    MGRenderStageGLSource = 3,
    MGRenderStageGLBlit = 4,
    MGRenderStageGLVelocity = 5,
    MGRenderStageGLTile = 6,
    MGRenderStageGLNeighbor = 7,
    MGRenderStageGLGather = 8,
    MGRenderStageGLComposite = 9,
    MGRenderStageGLRestore = 10,
    MGRenderStageMetalPrep = 20,
    MGRenderStageMetalBlit = 21,
    MGRenderStageMetalVelocity = 22,
    MGRenderStageMetalTile = 23,
    MGRenderStageMetalNeighbor = 24,
    MGRenderStageMetalGather = 25,
} MGRenderStage;
void MGRenderStateSetStage(int stage);
int MGRenderStateStage(void);
const char *MGRenderStateStageTag(void); // 静态字面量，signal-safe
void MGRenderStateSetPath(NSString *path);
NSString *MGRenderStatePath(void);
void MGRenderStateSetStatus(NSString *status);
NSString *MGRenderStateStatus(void);