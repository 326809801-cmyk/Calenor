#import <Foundation/Foundation.h>

@interface MGBlurEngine : NSObject

+ (instancetype)sharedEngine;
- (void)start;
- (void)shutdown;
- (void)refresh;
- (BOOL)runVisualTestWithDuration:(NSTimeInterval)duration;

// -43 R17：Calenor SelfCheck/诊断屏只读取证；不代表 GPU 耗时已被独立测量。
@property (nonatomic, readonly) BOOL running;
@property (nonatomic, readonly) NSString *backend;
@property (nonatomic, readonly) double lastFrameCostMs;
// R20-P0 第三轮：模糊链路自检取证（路径 / bypass 锁死 / 近 1 秒最大发布强度）。
@property (nonatomic, readonly) BOOL gpuBypassed;
@property (nonatomic, readonly) double publishedIntensityMaxLastSecond;
@property (nonatomic, readonly) NSString *kernel;
// P0 第五轮后续：变量分离取证——采样源（仅当前帧）与合成混合上限。
@property (nonatomic, readonly) NSString *mixSource;
@property (nonatomic, readonly) double compositeMaxAlpha;
// P0 第六轮重投影：FOV 来源(game/assumed)、帧时间归一系数、钳制前最大像素流速估算。
@property (nonatomic, readonly) NSString *fovSource;
@property (nonatomic, readonly) double dtNorm;
@property (nonatomic, readonly) double velocityMaxPxLast;
// A1 链路取证：本帧是否相机驱动 / 末帧 yaw-pitch 增量 / GPU pass 是否真正派发 / 相机 hook 状态。
@property (nonatomic, readonly) BOOL cameraDrivenLast;
@property (nonatomic, readonly) double lastDeltaYaw;
@property (nonatomic, readonly) double lastDeltaPitch;
@property (nonatomic, readonly) BOOL encoderDispatched;
@property (nonatomic, readonly) NSString *cameraStatusText;
// P0 钩子链路取证：当前后端 present 钩子是否真实安装成功；原 present 回调实际到达计数。
@property (nonatomic, readonly) BOOL hookInstalled;
@property (nonatomic, readonly) int presentSeenCount;
// P0 捕获根治：渲染线程心跳计数 / 近 0.5s 是否仍有心跳 / 右半屏触摸视角旋转 latch。
@property (nonatomic, readonly) NSUInteger heartbeatSeenCount;
@property (nonatomic, readonly) BOOL renderHeartbeatActive;
@property (nonatomic, readonly) BOOL touchRotationSeen;
// R3：运动区颗粒抖动是否启用；3s 测试/正常滑动期间记录到的峰值强度；拷回源帧是否非白非空。
@property (nonatomic, readonly) BOOL grainEnabled;
@property (nonatomic, readonly) double intensityAtNormalSwipe;
@property (nonatomic, readonly) BOOL copySourceSeen;
// 性能自适应：当前采样 divisor（3=1/3 高质量，4=1/4 省性能）、帧成本预算 ms、自适应状态机标签。
@property (nonatomic, readonly) int qualityDivisor;
@property (nonatomic, readonly) double frameCostBudgetMs;
@property (nonatomic, readonly) NSString *adaptiveState;
// 重构模糊 reconstruction12：实时发布强度 / 触发源 / 角速度 / 快门像素 / 静止跳过帧 / 性能旁路 / NeighborMax latch。
@property (nonatomic, readonly) double publishedIntensity;
@property (nonatomic, readonly) NSString *triggerSource; // camera / none
@property (nonatomic, readonly) double cameraDelta;
@property (nonatomic, readonly) double angularSpeedLast;
@property (nonatomic, readonly) double shutterPxLast;
@property (nonatomic, readonly) int idleFramesSkipped;
@property (nonatomic, readonly) BOOL perfBypass;
@property (nonatomic, readonly) BOOL neighborMaxSeen;
@property (nonatomic, readonly) int tileSize;
@property (nonatomic, readonly) int sampleCount;
@property (nonatomic, readonly) int uiTouchRejectedCount;
// 合成目标断点取证：GLES 入口/合成 FBO、非默认目标标记、Metal 图层失配计数、可见性嫌疑判定。
@property (nonatomic, readonly) int entryFramebuffer;
@property (nonatomic, readonly) int compositeFramebuffer;
@property (nonatomic, readonly) BOOL compositeTargetNonDefault;
@property (nonatomic, readonly) int metalLayerMismatchCount;
@property (nonatomic, readonly) BOOL outputVisibleSuspect;
// P0 测试拖影闭环诊断：最近一次 3 秒测试的状态/错误与测试期间增量（非测试前累计值）。
@property (nonatomic, readonly) NSString *visualTestState;
@property (nonatomic, readonly) NSString *visualTestError;
@property (nonatomic, readonly) int visualTestPresentDelta;
@property (nonatomic, readonly) int visualTestEncoderDelta;
@property (nonatomic, readonly) double visualTestIntensityMax;
@property (nonatomic, readonly) double visualTestFrameCostMsMax;

@end