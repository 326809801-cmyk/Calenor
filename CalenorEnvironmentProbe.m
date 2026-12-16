// CalenorEnvironmentProbe.m — r9 U6: 运行时只对既有相机链做指纹/状态复用；
// 水/光照候选 getter 的参数、返回语义、vtable/成员偏移未在真机闭环，离线构建不调用。
// 全不通或未验证时回落 DRY，并通过 v3 PerfLog ENV sentinel 标明；不崩、不假效果。
#import "CalenorEnvironmentProbe.h"
#import "CalenorConfig.h"
#import "CalenorPerfLog.h"
#import "CalenorGameCamera.h"
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <mach/mach.h>
#import <math.h>

extern void CalenorProbeSetAudioEnvironment(int env, float strength);

typedef NS_ENUM(int, CalenorProbeState) {
    CalenorProbeStateDry = 0,
    CalenorProbeStateCave = 1,
    CalenorProbeStateUnderwater = 2,
    CalenorProbeStateMixed = 3,
};

static BOOL CalenorProbeSafeRead(uintptr_t address, void *out, size_t size) {
    if (!address || !out || size == 0 || address > UINTPTR_MAX - size) return NO;
    vm_size_t copied = 0;
    return vm_read_overwrite(mach_task_self(), (vm_address_t)address, size,
                             (vm_address_t)out, &copied) == KERN_SUCCESS && copied == size;
}

static BOOL CalenorProbeFingerprintReadable(uintptr_t candidate, uintptr_t base) {
    uint8_t bytes[16] = {0};
    BOOL ok = NO;
    if (base != 0 && candidate <= UINTPTR_MAX - base) ok = CalenorProbeSafeRead(base + candidate, bytes, sizeof(bytes));
    if (!ok && candidate >= 0x10000) ok = CalenorProbeSafeRead(candidate, bytes, sizeof(bytes));
    if (!ok) return NO;
    int nonzero = 0, allOnes = 0;
    for (size_t i = 0; i < sizeof(bytes); ++i) {
        if (bytes[i] != 0) nonzero += 1;
        if (bytes[i] == 0xFF) allOnes += 1;
    }
    return nonzero >= 4 && allOnes < (int)sizeof(bytes);
}

static const NSTimeInterval kCalenorProbeEnterDelay = 0.6;
static const NSTimeInterval kCalenorProbeExitDelay = 1.2;

@interface CalenorEnvironmentProbe ()
@property (nonatomic, strong) NSTimer *timer;
@property (nonatomic, strong) UIWindow *visualWindow;
@property (nonatomic, strong) CAGradientLayer *tintLayer;
@property (nonatomic, assign) CalenorProbeState lastReportedState;
@property (nonatomic, assign) BOOL activeWater;
@property (nonatomic, assign) BOOL activeCave;
@property (nonatomic, assign) double waterSince;
@property (nonatomic, assign) double waterExitSince;
@property (nonatomic, assign) double caveSince;
@property (nonatomic, assign) double caveExitSince;
@property (nonatomic, assign) BOOL started;
// 持续运算取证（修复轮）：轮询计数 / 空转(DRY)计数 / 当前定时器间隔 / 是否处于激活态
@property (nonatomic, assign) NSTimeInterval currentInterval;
@property (nonatomic, assign) NSUInteger pollTicks;
@property (nonatomic, assign) NSUInteger dryTicks;
@property (nonatomic, assign) NSUInteger bgTicks;
@property (nonatomic, assign) int lastAudioEnv;
@property (nonatomic, assign) float lastAudioStrength;
// 只读内存勘察下沉后台串行队列：主线程只消费结论，不做 vm_read / 候选指纹遍历。
@property (nonatomic, strong) dispatch_queue_t probeQueue;
@property (nonatomic, assign) BOOL reading;
@end

// 供自检读取的标量访问器（定义在本文件，SelfCheck 侧 extern 声明）
NSUInteger CalenorProbePollTicks(void) { return [CalenorEnvironmentProbe shared].pollTicks; }
NSUInteger CalenorProbeDryTicks(void) { return [CalenorEnvironmentProbe shared].dryTicks; }
NSUInteger CalenorProbeBgTicks(void) { return [CalenorEnvironmentProbe shared].bgTicks; }
NSTimeInterval CalenorProbeTimerInterval(void) { return [CalenorEnvironmentProbe shared].currentInterval; }
BOOL CalenorProbeActive(void) { CalenorEnvironmentProbe *p = [CalenorEnvironmentProbe shared]; return p.activeWater || p.activeCave; }

@implementation CalenorEnvironmentProbe

+ (instancetype)shared {
    static CalenorEnvironmentProbe *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[CalenorEnvironmentProbe alloc] init]; });
    return s;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _probeQueue = dispatch_queue_create("com.calenor.envprobe.read", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

- (void)armTimer:(NSTimeInterval)interval {
    if (self.timer && fabs(self.currentInterval - interval) < 1e-3) return;
    [self.timer invalidate];
    self.timer = [NSTimer scheduledTimerWithTimeInterval:interval target:self selector:@selector(poll) userInfo:nil repeats:YES];
    self.currentInterval = interval;
}

- (void)startIfNeeded {
    if (self.started) return;
    self.started = YES;
    self.lastReportedState = -1;
    self.lastAudioEnv = -1;
    self.currentInterval = 0;
    [self armTimer:1.0]; // 初始按空闲态 1Hz 起；进入激活态后 poll 内自动升到 0.15s
    [self poll];
}

- (void)poll {
    self.pollTicks += 1;
    // 后台早退：App 退到后台时不读相机链/指纹、不更新视觉态；定时器保留，回前台下一拍继续。
    // 安全依据：后台无可视化 UI，环境检测结果对当前帧无作用；状态机字段保留原值，不改变前台检测口径。
    if (UIApplication.sharedApplication.applicationState == UIApplicationStateBackground) {
        self.bgTicks += 1;
        return;
    }
    CalenorConfig *cfg = [CalenorConfig shared];
    BOOL gate = [cfg boolForKey:@"ac_cave_enable" default:YES];
    NSInteger intensity = [cfg integerForKey:@"ac_cave_intensity" default:65];
    float strength = (float)MAX(0.0, MIN(100.0, (CGFloat)intensity)) / 100.0;

    // 上一拍后台勘察尚未回主线程则跳过本拍，避免串行队列积压；内存读取绝不放主线程。
    if (self.reading) return;
    self.reading = YES;
    // R34：相机链是主线程独占状态（防撕裂/合并/状态环均非线程安全），必须在主线程取快照；
    // 只把目标进程内存读取(eye/指纹)下沉到后台队列。
    CalenorWLCamera cameraSnapshot;
    uintptr_t worldSnapshot = 0, clientSnapshot = 0;
    CalenorGameCameraStatus chain = CalenorGameCameraCopyCamera(&cameraSnapshot, &worldSnapshot, &clientSnapshot);
    uintptr_t imageBase = CalenorGameCameraImageBase();
    (void)cameraSnapshot; (void)worldSnapshot;
    dispatch_async(self.probeQueue, ^{
        uintptr_t client = clientSnapshot;
        BOOL chainValid = (chain == CalenorGameCameraReady && client != 0);
        BOOL eyeValid = NO;
        int fingerprintReadable = 0;

        if (chainValid) {
            float eye[3] = {NAN, NAN, NAN};
            if (client <= UINTPTR_MAX - 0x5B8 && CalenorProbeSafeRead(client + 0x5B8, eye, sizeof(eye))) {
                eyeValid = isfinite(eye[0]) && isfinite(eye[1]) && isfinite(eye[2]);
            }
            const uintptr_t candidates[] = {0x103d0018c, 0x103d81b80, 0x103e5b890, 0x10e28ecae};
            for (size_t i = 0; i < sizeof(candidates) / sizeof(candidates[0]); ++i) {
                if (CalenorProbeFingerprintReadable(candidates[i], imageBase)) fingerprintReadable += 1;
            }
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            self.reading = NO;
            [self applyProbeResultWithChainValid:chainValid
                                       eyeValid:eyeValid
                                     fingerprint:fingerprintReadable
                                            gate:gate
                                        strength:strength];
        });
    });
}

// 主线程收敛点：只做状态机/视觉/音频下发，不再触碰游戏内存。
- (void)applyProbeResultWithChainValid:(BOOL)chainValid
                               eyeValid:(BOOL)eyeValid
                             fingerprint:(int)fingerprintReadable
                                    gate:(BOOL)gate
                                strength:(float)strength {
    // 候选 getter 的 Actor 参数、返回布尔语义、vtable/成员偏移未在真机闭环；
    // 框架只做只读指纹/眼位合理性检查，未验证前不调用候选函数，水/光照值保持 sentinel。
    BOOL rawWater = NO;
    BOOL rawCave = NO;

    double now = CACurrentMediaTime();
    if (!gate || !chainValid || !eyeValid) {
        rawWater = NO;
        rawCave = NO;
    }

    if (rawWater) {
        if (self.waterSince <= 0) self.waterSince = now;
        if (!self.activeWater && now - self.waterSince >= kCalenorProbeEnterDelay) self.activeWater = YES;
        self.waterExitSince = 0;
    } else {
        if (self.activeWater && self.waterExitSince <= 0) self.waterExitSince = now;
        if (self.activeWater && now - self.waterExitSince >= kCalenorProbeExitDelay) self.activeWater = NO;
        if (!self.activeWater) { self.waterSince = 0; self.waterExitSince = 0; }
    }
    if (rawCave) {
        if (self.caveSince <= 0) self.caveSince = now;
        if (!self.activeCave && now - self.caveSince >= kCalenorProbeEnterDelay) self.activeCave = YES;
        self.caveExitSince = 0;
    } else {
        if (self.activeCave && self.caveExitSince <= 0) self.caveExitSince = now;
        if (self.activeCave && now - self.caveExitSince >= kCalenorProbeExitDelay) self.activeCave = NO;
        if (!self.activeCave) { self.caveSince = 0; self.caveExitSince = 0; }
    }

    CalenorProbeState state = CalenorProbeStateDry;
    float audioStrength = 0.0;
    if (self.activeWater && self.activeCave) {
        state = CalenorProbeStateMixed;
        audioStrength = strength; // DSP 混合态洞穴混响并行衰减 50%；水下低通优先
    } else if (self.activeWater) {
        state = CalenorProbeStateUnderwater;
        audioStrength = 0.70f;
    } else if (self.activeCave) {
        state = CalenorProbeStateCave;
        audioStrength = strength;
    }

    // 空闲(DRY/无激活态)降频到 1Hz；一旦进入水/洞激活态恢复 0.15s 快采。有变化时响应频率不降。
    BOOL activeNow = self.activeWater || self.activeCave;
    [self armTimer:activeNow ? 0.15 : 1.0];
    if (!activeNow) self.dryTicks += 1;

    // 音频环境只在状态/强度变化时下发；稳态 DRY 不再每 150ms 重复写 (0,0)。
    if ((int)state != self.lastAudioEnv || fabsf(audioStrength - self.lastAudioStrength) > 1e-4f) {
        CalenorProbeSetAudioEnvironment((int)state, audioStrength);
        self.lastAudioEnv = (int)state;
        self.lastAudioStrength = audioStrength;
    }
    [self applyVisualState:state];
    [self reportStateIfChanged:state chainValid:chainValid eyeValid:eyeValid fingerprint:fingerprintReadable gate:gate];
}

- (void)reportStateIfChanged:(CalenorProbeState)state chainValid:(BOOL)chainValid eyeValid:(BOOL)eyeValid fingerprint:(int)fingerprint gate:(BOOL)gate {
    const char *stateName = state == CalenorProbeStateUnderwater ? "UNDERWATER" :
                            state == CalenorProbeStateCave ? "CAVE" :
                            state == CalenorProbeStateMixed ? "MIXED" : "DRY";
    if (state == self.lastReportedState && chainValid && eyeValid && gate) return;
    self.lastReportedState = state;

    NSString *reason;
    if (!gate) {
        reason = @"gate=ac_cave_enable:OFF;fallback DRY";
    } else if (!chainValid) {
        reason = @"camera-chain-invalid;fallback DRY";
    } else if (!eyeValid) {
        reason = @"client+0x5B8 eye-origin read/finite-check failed;fallback DRY";
    } else {
        reason = [NSString stringWithFormat:@"chain=ready eye=valid fingerprint=%d/4;water/cave getter args-return-offset UNVERIFIED;fallback DRY;no fake effect", fingerprint];
    }
    CalenorPerfNoteEnvironment(stateName, reason.UTF8String);
}

- (void)ensureVisualWindow {
    if (self.visualWindow) return;
    UIWindow *w = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    w.rootViewController = [[UIViewController alloc] init];
    w.userInteractionEnabled = NO;
    w.windowLevel = UIWindowLevelAlert - 1;
    w.backgroundColor = UIColor.clearColor;
    CAGradientLayer *layer = [CAGradientLayer layer];
    layer.frame = w.bounds;
    layer.colors = @[(id)[UIColor colorWithRed:0.02 green:0.12 blue:0.16 alpha:1].CGColor,
                      (id)[UIColor colorWithRed:0.05 green:0.22 blue:0.24 alpha:0.55].CGColor,
                      (id)[UIColor colorWithRed:0.02 green:0.12 blue:0.16 alpha:1].CGColor];
    layer.opacity = 0.0;
    [w.rootViewController.view.layer addSublayer:layer];
    self.visualWindow = w;
    self.tintLayer = layer;
}

- (void)applyVisualState:(CalenorProbeState)state {
    if (state == CalenorProbeStateDry) {
        self.tintLayer.opacity = 0.0;
        // [审查修复] 回到 DRY 时一并把可视化窗退出触摸/合成层级；旧实现只清透明度，窗仍挂在层级里。
        self.visualWindow.hidden = YES;
        return;
    }
    [self ensureVisualWindow];
    self.visualWindow.hidden = NO;
    CGFloat target = (state == CalenorProbeStateUnderwater || state == CalenorProbeStateMixed) ? 0.16 : 0.08;
    CABasicAnimation *anim = [CABasicAnimation animationWithKeyPath:@"opacity"];
    anim.fromValue = @(self.tintLayer.opacity);
    anim.toValue = @(target);
    anim.duration = 0.30;
    anim.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    [self.tintLayer addAnimation:anim forKey:@"opacityTransition"];
    self.tintLayer.opacity = target;
}

@end
