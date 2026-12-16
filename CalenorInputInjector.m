// CalenorInputInjector.m — [修复-AC] iOS 26 BackBoard 优先，旧系统 IOHIDSystem 回退
#import "CalenorInputInjector.h"
#import <dlfcn.h>
#import <mach/mach_time.h>
#import <math.h>
#import <objc/message.h>

// [修复-AC] LP64 上 IOHIDFloat 是 double。旧版误声明 float，直接破坏 ARM64 浮点参数 ABI。
typedef double CalenorIOHIDFloat;
typedef struct __IOHIDEvent *CalenorIOHIDEventRef;
typedef struct __IOHIDEventSystemClient *CalenorIOHIDEventSystemClientRef;

typedef CalenorIOHIDEventRef (*CalenorCreateFingerFn)(CFAllocatorRef, uint64_t, uint32_t, uint32_t, uint32_t,
                                            CalenorIOHIDFloat, CalenorIOHIDFloat, CalenorIOHIDFloat, CalenorIOHIDFloat, CalenorIOHIDFloat,
                                            Boolean, Boolean, CFOptionFlags);
typedef CalenorIOHIDEventRef (*CalenorCreateHandFn)(CFAllocatorRef, uint64_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t,
                                          CalenorIOHIDFloat, CalenorIOHIDFloat, CalenorIOHIDFloat, CalenorIOHIDFloat, CalenorIOHIDFloat,
                                          Boolean, Boolean, CFOptionFlags);
typedef void (*CalenorAppendEventFn)(CalenorIOHIDEventRef, CalenorIOHIDEventRef, CFOptionFlags);
typedef void (*CalenorSetIntegerFn)(CalenorIOHIDEventRef, uint32_t, CFIndex); // [修复-AC] LP64 与 IOHIDEvent 声明一致
typedef void (*CalenorSetFloatFn)(CalenorIOHIDEventRef, uint32_t, CalenorIOHIDFloat);
typedef void (*CalenorSetSenderFn)(CalenorIOHIDEventRef, uint64_t);
typedef void (*CalenorBKSDigitizerInfoFn)(CalenorIOHIDEventRef, uint32_t, Boolean, Boolean, CFStringRef, CFTimeInterval, float);
typedef CalenorIOHIDEventSystemClientRef (*CalenorCreateClientFn)(CFAllocatorRef);
typedef void (*CalenorDispatchClientFn)(CalenorIOHIDEventSystemClientRef, CalenorIOHIDEventRef);
typedef void (*CalenorScheduleClientFn)(CalenorIOHIDEventSystemClientRef, CFRunLoopRef, CFStringRef);

static CalenorCreateFingerFn yxCreateFinger;
static CalenorCreateHandFn yxCreateHand;
static CalenorAppendEventFn yxAppendEvent;
static CalenorSetIntegerFn yxSetInteger;
static CalenorSetFloatFn yxSetFloat;
static CalenorSetSenderFn yxSetSender;
static CalenorBKSDigitizerInfoFn yxBKSSetInfo;
static CalenorCreateClientFn yxCreateClient;
static CalenorDispatchClientFn yxDispatchClient;
static CalenorScheduleClientFn yxScheduleClient;
static CalenorIOHIDEventSystemClientRef yxClient;
static BOOL yxLoadAttempted;
static BOOL yxBKSReady;
static BOOL yxLegacyReady;
static NSString *yxLoadError = @"尚未加载";

// [修复-AC] 正确字段值：Digitizer 基址 0xB0000，IsDisplayIntegrated 为第 0x19 项。
static const uint32_t kCalenorFieldMajorRadius = 0x000B0014u;
static const uint32_t kCalenorFieldMinorRadius = 0x000B0015u;
static const uint32_t kCalenorFieldDisplayIntegrated = 0x000B0019u;
static const uint64_t kCalenorSenderID = 0x0000000123456789ull;

@interface CalenorInputInjector ()
@property (nonatomic, copy, readwrite) NSString *backendName;
@property (nonatomic, copy, readwrite) NSString *lastError;
@property (nonatomic, assign, readwrite) NSUInteger submittedEventCount;
@end

@implementation CalenorInputInjector

+ (instancetype)shared {
    static CalenorInputInjector *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [CalenorInputInjector new]; });
    return s;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _backendName = @"未初始化";
        _lastError = @"尚未触发";
    }
    return self;
}

// [修复-AC] 符号按能力分组：新路线缺任一符号即不用，绝不拿错误签名硬调。
- (void)loadIfNeeded {
    if (yxLoadAttempted) return;
    yxLoadAttempted = YES;
    void *io = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY);
    if (!io) io = dlopen("/System/Library/PrivateFrameworks/IOKit.framework/IOKit", RTLD_LAZY);
    void *bks = dlopen("/System/Library/PrivateFrameworks/BackBoardServices.framework/BackBoardServices", RTLD_LAZY);
    if (!io) {
        yxLoadError = @"无法加载 IOKit";
        return;
    }
    yxCreateFinger = (CalenorCreateFingerFn)dlsym(io, "IOHIDEventCreateDigitizerFingerEvent");
    yxCreateHand = (CalenorCreateHandFn)dlsym(io, "IOHIDEventCreateDigitizerEvent");
    yxAppendEvent = (CalenorAppendEventFn)dlsym(io, "IOHIDEventAppendEvent");
    yxSetInteger = (CalenorSetIntegerFn)dlsym(io, "IOHIDEventSetIntegerValue");
    yxSetFloat = (CalenorSetFloatFn)dlsym(io, "IOHIDEventSetFloatValue");
    yxSetSender = (CalenorSetSenderFn)dlsym(io, "IOHIDEventSetSenderID");
    yxCreateClient = (CalenorCreateClientFn)dlsym(io, "IOHIDEventSystemClientCreate");
    yxDispatchClient = (CalenorDispatchClientFn)dlsym(io, "IOHIDEventSystemClientDispatchEvent");
    yxScheduleClient = (CalenorScheduleClientFn)dlsym(io, "IOHIDEventSystemClientScheduleWithRunLoop");
    yxBKSSetInfo = bks ? (CalenorBKSDigitizerInfoFn)dlsym(bks, "BKSHIDEventSetDigitizerInfo") : NULL;

    BOOL eventReady = yxCreateFinger && yxCreateHand && yxAppendEvent && yxSetInteger && yxSetFloat && yxSetSender;
    yxBKSReady = eventReady && yxBKSSetInfo;
    yxLegacyReady = eventReady && yxCreateClient && yxDispatchClient;
    if (!yxBKSReady && !yxLegacyReady) yxLoadError = @"HID 构造函数或派发符号不完整";
    else yxLoadError = @"";
}

// [修复-AC] 手事件 + 子手指事件通过 IOHIDEventAppendEvent 组装；旧版把子事件指针数组直接塞进父构造参数，结构无效。
- (CalenorIOHIDEventRef)newEventWithPhase:(CalenorInjectedTouchPhase)phase
                             point:(CGPoint)point
                        identifier:(uint32_t)identifier
                           legacy:(BOOL)legacy {
    BOOL touching = (phase == CalenorInjectedTouchPhaseBegan);
    uint64_t now = mach_absolute_time();
    // [修复-TOUCH] 与 iOS 26 已公开的调试工具链构造保持一致：range|touch=0x3；
    // 父事件 range=false、touch=touching，避免错误 hand 状态干扰同屏其他真实手指。
    uint32_t fingerMask = 0x3u;
    uint32_t handMask = legacy ? (touching ? 0x23u : 0x7u) : 0x2u;
    double x = point.x;
    double y = point.y;

    CalenorIOHIDEventRef hand = yxCreateHand(kCFAllocatorDefault, now, 3u, 0u, 0u,
                                        handMask, 0u,
                                        legacy ? x : 0.0, legacy ? y : 0.0,
                                        0.0, 0.0, 0.0, false, touching, 0);
    if (!hand) return NULL;
    yxSetInteger(hand, kCalenorFieldDisplayIntegrated, 1);
    yxSetSender(hand, kCalenorSenderID);

    // BKS 使用绝对屏幕点；旧 IOHIDSystem 使用归一化点。两种语义不再混用。
    // [修复-AC] 参数顺序为 identifier, fingerIndex；抬起沿用同 identifier。
    // [修复-r3] fingerIndex 固定 5（小指槽位）：真实按住连点按钮的手指几乎总占槽位 1，
    // 合成手指的 hand 事件结束时，系统会按"手事件未包含的手指将被结束"的规则重置同窗其余手指状态，
    // 真机诊断 13 次会话全部出现"第一击提交后真实手指被取消"——错开槽位避免连带重置。
    CalenorIOHIDEventRef finger = yxCreateFinger(kCFAllocatorDefault, now, identifier, 5u,
                                             fingerMask, x, y, 0.0,
                                             0.0, 0.0,
                                             touching, touching, 0);
    if (!finger) {
        CFRelease(hand);
        return NULL;
    }
    yxSetFloat(finger, kCalenorFieldMajorRadius, 5.0);
    yxSetFloat(finger, kCalenorFieldMinorRadius, 5.0);
    yxAppendEvent(hand, finger, 0);
    CFRelease(finger); // 父事件已持有子事件
    return hand;
}

- (BOOL)submitPhase:(CalenorInjectedTouchPhase)phase
      absolutePoint:(CGPoint)absolutePoint
    normalizedPoint:(CGPoint)normalizedPoint
         identifier:(uint32_t)identifier
         gameWindow:(UIWindow *)gameWindow {
    NSAssert([NSThread isMainThread], @"CalenorInputInjector 必须在主线程串行调用");
    if (!gameWindow) return NO;
    if (!isfinite(absolutePoint.x) || !isfinite(absolutePoint.y) ||
        !isfinite(normalizedPoint.x) || !isfinite(normalizedPoint.y) ||
        normalizedPoint.x < 0.0 || normalizedPoint.x > 1.0 ||
        normalizedPoint.y < 0.0 || normalizedPoint.y > 1.0 || identifier == 0) {
        self.backendName = @"不可用";
        self.lastError = @"合成触摸坐标或标识无效，已拒绝提交";
        return NO;
    }
    [self loadIfNeeded];

    // [修复-AC] iOS 26 优先走游戏窗口 context + UIApplication 原生事件队列。
    if (yxBKSReady) {
        SEL contextSEL = NSSelectorFromString(@"_contextId");
        SEL enqueueSEL = NSSelectorFromString(@"_enqueueHIDEvent:");
        UIApplication *app = UIApplication.sharedApplication;
        BOOL sceneValid = YES;
        if (@available(iOS 13.0, *)) {
            UIWindowScene *scene = gameWindow.windowScene;
            sceneValid = scene != nil && scene.activationState == UISceneActivationStateForegroundActive;
        }
        BOOL targetWindowValid = sceneValid && !gameWindow.hidden && gameWindow.rootViewController != nil;
        if ([gameWindow respondsToSelector:contextSEL] && [app respondsToSelector:enqueueSEL] && targetWindowValid) {
            uint32_t contextID = ((uint32_t (*)(id, SEL))objc_msgSend)(gameWindow, contextSEL);
            if (contextID != 0) {
                CalenorIOHIDEventRef event = [self newEventWithPhase:phase point:absolutePoint identifier:identifier legacy:NO];
                if (event) {
                    yxBKSSetInfo(event, contextID, false, false, NULL, 0.0, 0.0f);
                    ((void (*)(id, SEL, CalenorIOHIDEventRef))objc_msgSend)(app, enqueueSEL, event);
                    CFRelease(event);
                    self.backendName = @"BackBoard · 游戏窗口事件队列";
                    self.lastError = @"";
                    self.submittedEventCount += 1;
                    return YES;
                }
                self.lastError = @"BackBoard 事件构造失败";
                return NO;
            }
        }
        // 私有入口在系统升级后可能消失；仅此时回退，不伪报新路线已提交。
    }

    if (!yxLegacyReady) {
        self.backendName = @"不可用";
        self.lastError = yxLoadError.length ? yxLoadError : @"当前系统无可用 HID 输入入口";
        return NO;
    }
    if (!yxClient) {
        yxClient = yxCreateClient(kCFAllocatorDefault);
        if (yxClient && yxScheduleClient) yxScheduleClient(yxClient, CFRunLoopGetMain(), kCFRunLoopCommonModes);
    }
    if (!yxClient) {
        self.lastError = @"IOHIDEventSystemClientCreate 返回空";
        return NO;
    }
    CalenorIOHIDEventRef event = [self newEventWithPhase:phase point:normalizedPoint identifier:identifier legacy:YES];
    if (!event) {
        self.lastError = @"旧版 HID 事件构造失败";
        return NO;
    }
    yxDispatchClient(yxClient, event);
    CFRelease(event);
    self.backendName = @"IOHIDSystem · 兼容路线";
    self.lastError = @"";
    self.submittedEventCount += 1;
    return YES;
}

@end
