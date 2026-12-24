// CalenorCPSHUD.m
// 可行性边界（诚实标注）：
//  - 外接鼠标/触控板：通过 UIEvent.buttonMask 可靠区分主键(左)/副键(右)。
//  - 纯手指触屏：iOS 触摸无“左右键”语义，MVP 把所有 touch Began 计入左桶；
//    网易触屏“攻击/放置”虚拟键的精细区分需实机视图层级或 CPS 示例图后再做（TODO），此处不编造。
//  - 云端无法运行 iOS，hook 兼容性与真实开销需设备端开“性能日志”验收。
#import "CalenorMod.h"
#import "CalenorOverlay.h"
#import "CalenorCPSHUD.h"
#import "CalenorTheme.h"
#import "CalenorPerfLog.h"
#import "CalenorTouchDiag.h"     // r6：sendEvent 旁路耗时上报性能日志
#import "CalenorAutoClicker.h"   // A4：检测浮标编辑结束恢复连点器 HUD 编辑隐藏
#import "CalenorAttackParticles.h" // R175：攻击粒子触发
#import "CalenorKillTrigger.h" // R175：击杀特效真实触发
#import <objc/runtime.h>
#import <QuartzCore/QuartzCore.h>

// v1.1.1-hotfix 曾有“CPS 触屏热区两步校准器”；v1.8.0 按用户思路整体替换为「检测浮标」：
// 两个浮标（攻击=左键 / 放置=右键）拖到游戏内虚拟键上覆盖，触点落入浮标区域即计数；
// 浮标窗平时完全穿透（hitTest 恒 nil），检测在 sendEvent 旁路按屏幕几何判定，不依赖触摸送达。

#define kCalenorCPSWindowLevel ((UIWindowLevel)(UIWindowLevelStatusBar + 79.0))
#define Calenor_CPS_RING 160                 // 每侧固定环形槽（160*8*2≈2.5KB），1 秒内点击数远小于此
#define Calenor_CPS_WINDOW_SECONDS 1.0

#pragma mark - v1.8.0 检测浮标：配置读写（位置/大小归一化持久化，跨分辨率恢复）

// 默认位置（归一化，右下区域）：probe0=攻击（左键），probe1=放置（右键）。用户拖动后以落盘值为准。
static CGRect CalenorCPSProbeDefaultRect(NSInteger idx) {
    if (idx == 0) return CGRectMake(0.58, 0.52, 0.13, 0.21); // 攻击
    return CGRectMake(0.78, 0.52, 0.12, 0.21);                // 放置
}
static NSString *CalenorCPSProbeKey(NSInteger idx, NSString *suffix) {
    static NSString *keys[2][4];
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        const char *suffixes[4] = {"x", "y", "w", "h"};
        for (int i = 0; i < 2; i++) {
            for (int col = 0; col < 4; col++) {
                keys[i][col] = [NSString stringWithFormat:@"cps_p%d%s", i, suffixes[col]];
            }
        }
    });
    int col = 0;
    if ([suffix isEqualToString:@"y"]) col = 1;
    else if ([suffix isEqualToString:@"w"]) col = 2;
    else if ([suffix isEqualToString:@"h"]) col = 3;
    return keys[idx == 1 ? 1 : 0][col];
}

static NSString *CalenorCPSIntString(NSInteger value) {
    static NSString *cache[31];
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        for (NSInteger i = 0; i < 31; i++) cache[i] = [NSString stringWithFormat:@"%ld", (long)i];
    });
    if (value >= 0 && value <= 30) return cache[value];
    return [NSString stringWithFormat:@"%ld", (long)value];
}

static NSDictionary<NSString *, id> *CalenorCPSNullLayerActions(void) {
    static NSDictionary<NSString *, id> *actions;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        actions = @{
            @"position": [NSNull null],
            @"bounds": [NSNull null],
            @"opacity": [NSNull null],
            @"transform": [NSNull null],
        };
    });
    return actions;
}
// 归一化配置 → 屏幕坐标矩形
static CGRect CalenorCPSProbeRect(NSInteger idx, CGRect screen) {
    CalenorConfig *c = [CalenorConfig shared];
    CGRect d = CalenorCPSProbeDefaultRect(idx);
    CGFloat x = [c floatForKey:CalenorCPSProbeKey(idx, @"x") default:CGRectGetMinX(d)];
    CGFloat y = [c floatForKey:CalenorCPSProbeKey(idx, @"y") default:CGRectGetMinY(d)];
    CGFloat w = [c floatForKey:CalenorCPSProbeKey(idx, @"w") default:CGRectGetWidth(d)];
    CGFloat h = [c floatForKey:CalenorCPSProbeKey(idx, @"h") default:CGRectGetHeight(d)];
    // v1.9.0：浮标固定正方形（禁止拉伸成长方形）——取历史 w/h 较大边为边长，
    // 夹在 64pt ~ 320pt 且不超过屏幕宽/高的 42%；位置夹回屏幕内。
    CGFloat side = MAX(w * screen.size.width, h * screen.size.height);
    side = MAX(64.0, MIN(320.0, side));
    side = MAX(64.0, MIN(side, MIN(0.42 * screen.size.width, 0.42 * screen.size.height)));
    CGFloat px = x * screen.size.width;
    CGFloat py = y * screen.size.height;
    px = MAX(0.0, MIN(screen.size.width - side, px));
    py = MAX(0.0, MIN(screen.size.height - side, py));
    return CGRectMake(px, py, side, side);
}
// 屏幕坐标矩形 → 归一化并落盘
static void CalenorCPSProbeSaveRect(NSInteger idx, CGRect r, CGRect screen) {
    if (screen.size.width <= 1.0 || screen.size.height <= 1.0) return;
    CalenorConfig *c = [CalenorConfig shared];
    [c setFloat:(r.origin.x / screen.size.width) forKey:CalenorCPSProbeKey(idx, @"x")];
    [c setFloat:(r.origin.y / screen.size.height) forKey:CalenorCPSProbeKey(idx, @"y")];
    [c setFloat:(r.size.width / screen.size.width) forKey:CalenorCPSProbeKey(idx, @"w")];
    [c setFloat:(r.size.height / screen.size.height) forKey:CalenorCPSProbeKey(idx, @"h")];
    [c saveNow];
}

#pragma mark - 采集器（环形缓冲 + sendEvent 旁路）

@interface CalenorCPSMonitor : NSObject
+ (instancetype)shared;
- (void)start;  // 安装 hook（仅一次）并置 active
- (void)stop;   // active=NO（保留 hook 桩透传，不做有竞态的卸载）
- (void)installHookIfNeeded; // v1.6.0-lyrics3d：供歌词拖动观测复用（幂等）
- (NSInteger)recentLeftCount;
- (NSInteger)recentRightCount;
- (void)yx_handleEvent:(UIEvent *)event;
- (void)yx_recordSendCost:(NSTimeInterval)cost;
- (void)yx_flushPerfLog;
@end

static volatile BOOL g_yxCPSActive = NO;
// v1.6.1 触控根因优化：sendEvent 桩位于系统每个触摸事件的必经路径上，
// 这里每多一次 ObjC 消息（类方法调用/dispatch_once 单例查询）都会累计为“跟手性”损耗，
// 表现为玩家感知的触控延迟、长按/连点偶发断触。优化原则：热路径退化为纯 C + volatile BOOL 读取。
static volatile BOOL g_yxDragObsActive = NO;   // 观察者空置时整段广播零开销（仅 1 次 BOOL 读）
static void (^g_yxDragObserver)(CGPoint) = nil; // v1.6.0-lyrics3d：3D 歌词拖动观察者（下沉到文件头供 C 路径直读）
// -41 R12：卡A began 观察者（与拖动观察者同级、同样 C 级下沉 + volatile active 守卫；热路径只多一次 BOOL 读）。
static volatile BOOL g_yxBeganObsActive = NO;
static void (^g_yxBeganObserver)(CGPoint, NSTimeInterval) = nil;
static CalenorCPSMonitor *g_yxMonCache = nil;        // v1.6.1：单例指针缓存，避免每事件 dispatch_once + 3 次 msgSend
typedef void (*CalenorSendEventFn)(id, SEL, UIEvent *);
static CalenorSendEventFn g_yxOrigSendEvent = NULL;

// r7：触摸热路径配置缓存。
// 旧实现每根手指每次 touchBegan 都要：2× CGRectFromString 解析（cpsLeftZone/cpsRightZone 是
// 字符串序列化的）、8 次 NSString stringWithFormat 拼 key、8 次 NSUserDefaults/字典查表。
// 这些全在系统触摸分发路径上，是“多指 PVP 断触/跟手性差”的软件侧放大器。
// 现按 configVersion 失效（写配置必 bump），单次 touchBegan 只剩整数比较 + CGRectContainsPoint。
// [r7-build-fix] CGRectZero/CGSizeZero 是复合字面量，clang11 不认作静态初值；改用零初始化（语义完全相同）。
static CGRect g_yxProbeRect0;
static CGRect g_yxProbeRect1;
static CGRect g_yxCachedLeftZone;
static CGRect g_yxCachedRightZone;
static CGSize g_yxCachedScreenSize;
static NSUInteger g_yxTouchCfgVer = NSUIntegerMax;
static BOOL g_yxCachedProbeMode = YES;

static void CalenorRefreshTouchConfigCache(void) {
    CalenorConfig *cfg = [CalenorConfig shared];
    CGRect pb = CalenorScreenBounds(nil);
    g_yxProbeRect0 = CalenorCPSProbeRect(0, pb);
    g_yxProbeRect1 = CalenorCPSProbeRect(1, pb);
    g_yxCachedLeftZone = cfg.cpsLeftZone;
    g_yxCachedRightZone = cfg.cpsRightZone;
    g_yxCachedScreenSize = pb.size;
    g_yxCachedProbeMode = [cfg boolForKey:@"cps_probe_on" default:YES];
    g_yxTouchCfgVer = cfg.configVersion;
}

// v1.6.1：广播下沉为 C 函数（原 +yx_broadcastDragIfNeeded 逻辑原样迁移，类方法保留并委托至此）
// r16（不跟手）：旧实现在 3D 歌词开启期间对"每一个" sendEvent 都跑一遍 [event allTouches]
//（NSSet 构造/枚举 + 每根手指 2 次坐标换算）。非触摸事件（按键/远程/悬停）也白白走一遍。
// 现改为：先判 type（一次整数读，零分配），再按 120Hz 上限节流 —— 视差本来就是按帧消费的，
// 高于刷新率的重复位移对观感无贡献，只会把成本压进系统触摸分发路径。
static void CalenorBroadcastDrag(UIEvent *event) {
    void (^obs)(CGPoint) = g_yxDragObserver;
    if (!obs || !event) return;
    if (event.type != UIEventTypeTouches) return;
    static CFTimeInterval sLastBroadcast = 0.0;
    CFTimeInterval now = CACurrentMediaTime();
    if (now - sLastBroadcast < 0.0075) return; // ≈120Hz 上限
    sLastBroadcast = now;
    @try {
        for (UITouch *t in [event allTouches]) {
            if (t.phase != UITouchPhaseMoved) continue;
            CGPoint p0 = [t locationInView:nil];
            CGPoint p1 = [t previousLocationInView:nil];
            obs(CGPointMake(p0.x - p1.x, p0.y - p1.y));
        }
    } @catch (__unused NSException *e) { /* 观测异常绝不影响游戏事件下发 */ }
}

// -41 R12：首个 began 广播（被动、不拦截）；过滤插件自身窗口（悬浮球/面板/CPS/图层宿主，CalenorIsPluginWindow 口径）；
// 仅在观察者活跃时枚举 allTouches；@try 容错，观察者异常绝不影响游戏事件下发。
static void CalenorBroadcastBegan(UIEvent *event) {
    void (^obs)(CGPoint, NSTimeInterval) = g_yxBeganObserver;
    if (!obs || !event) return;
    if (event.type != UIEventTypeTouches) return;
    @try {
        for (UITouch *t in [event allTouches]) {
            if (t.phase != UITouchPhaseBegan) continue;
            UIWindow *touchWindow = t.window;
            if (!touchWindow) touchWindow = t.view.window;
            if (CalenorIsPluginWindow(touchWindow)) continue;
            obs([t locationInView:nil], CACurrentMediaTime());
            break; // 首个 began 即回调，多指不重复
        }
    } @catch (__unused NSException *e) { /* 观测异常绝不影响游戏事件下发 */ }
}

static void CalenorModSendEvent(id self, SEL _cmd, UIEvent *event) {
    // r17：触控诊断取样点。只在诊断开启时取时间戳（关闭时仅多一条 C 函数调用 + BOOL 读）。
    // arriveTs = 进入桩的时刻（此时系统已完成事件排队），afterOrig = 游戏原实现返回的时刻。
    // 二者之差 = 游戏自身处理耗时；其余部分 = 本插件在触摸链路上的开销。
    BOOL diag = CalenorTouchDiagIsOn();
    double arriveTs = 0.0, afterOrigTs = 0.0;
    if (diag) arriveTs = CACurrentMediaTime();
    BOOL active = g_yxCPSActive;
    // r16：measure 旧实现走 CalenorLogEnabled() = 单例(dispatch_once) + 配置字典读，每个触摸事件一次。
    // 改为读性能日志的 C 级 BOOL 快照（一条 load）。
    BOOL measure = active && CalenorPerfLogIsOn();
    // [修复-TOUCH] 游戏原始事件永远先下发。旧版先遍历 UITouch/读配置/驱动歌词，再进原实现，
    // 多指高频事件下会把插件工作直接塞进系统触摸分发关键路径。
    if (g_yxOrigSendEvent) g_yxOrigSendEvent(self, _cmd, event);
    if (diag) afterOrigTs = CACurrentMediaTime();
    CFTimeInterval t0 = measure ? CACurrentMediaTime() : 0.0;
    if (measure) CalenorPerfScopeEnter(CalenorPerfModuleInput, "sendEvent.plugin");

    // 原实现返回后仅做被动统计；任何异常都不能变成“游戏没收到事件”。
    CalenorCPSMonitor *mon = nil; // r16：本函数内复用，避免再走一次单例查询
    if (active && event) {
        mon = g_yxMonCache ? g_yxMonCache : (g_yxMonCache = [CalenorCPSMonitor shared]);
        if (mon) {
            @try { [mon yx_handleEvent:event]; }
            @catch (__unused NSException *e) {}
        }
    }
    if (event && g_yxDragObsActive) {
        @try { CalenorBroadcastDrag(event); } @catch (__unused NSException *e) {}
    }
    if (event && g_yxBeganObsActive) {
        @try { CalenorBroadcastBegan(event); } @catch (__unused NSException *e) {}
    }
    if (measure && mon) [mon yx_recordSendCost:CACurrentMediaTime() - t0];
    if (measure) CalenorPerfScopeExit(CalenorPerfModuleInput, "sendEvent.plugin");
    if (diag) CalenorTouchDiagNoteEvent(event, arriveTs, afterOrigTs);
}

@interface CalenorCPSMonitor () {
    NSTimeInterval _leftRing[Calenor_CPS_RING];
    NSTimeInterval _rightRing[Calenor_CPS_RING];
    NSUInteger _leftCursor;
    NSUInteger _rightCursor;
    // 性能测量（仅日志）
    uint64_t _perfEvents;
    NSTimeInterval _perfSum;
    NSTimeInterval _perfMax;
}
@property (nonatomic, assign) BOOL active;
@property (nonatomic, assign) BOOL hookInstalled;
@property (nonatomic, assign) BOOL calibrating; // v1.1.1-hotfix：触屏热区两步校准期间暂停采集，校准点按不计入 CPS
@end

@implementation CalenorCPSMonitor

+ (instancetype)shared {
    static CalenorCPSMonitor *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ inst = [[CalenorCPSMonitor alloc] init]; });
    return inst;
}

static void CalenorUninstallTouchTapIfUnused(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ CalenorUninstallTouchTapIfUnused(); });
        return;
    }
    if (g_yxCPSActive || g_yxDragObsActive || g_yxBeganObsActive || CalenorTouchDiagIsOn()) return; // r17：诊断在跑时不得拆桩；-41 R12：began 观察者在跑同样保留桩
    Method method = class_getInstanceMethod([UIApplication class], @selector(sendEvent:));
    if (!method || method_getImplementation(method) != (IMP)CalenorModSendEvent) return;
    // 只恢复“当前 IMP 仍是本插件”的情形，绝不覆盖其他模块后装的 Hook。
    if (g_yxOrigSendEvent) method_setImplementation(method, (IMP)g_yxOrigSendEvent);
    g_yxOrigSendEvent = NULL;
    [CalenorCPSMonitor shared].hookInstalled = NO;
    CalenorLog(@"[修复-TOUCH] CPS/3D 拖动均关闭，已恢复游戏原始 sendEvent");
}

- (void)setActive:(BOOL)active {
    _active = active;
    g_yxCPSActive = active; // C 桩读全局 volatile，热路径避免 ObjC 消息
}

- (void)start {
    [self installHookIfNeeded];
    g_yxMonCache = self; // v1.6.1：C 桩热路径直接用缓存指针
    self.active = YES;
}

- (void)stop {
    self.active = NO;
    CalenorUninstallTouchTapIfUnused(); // [修复-TOUCH] 不是只关统计；无其他观察者时退出全局触控链
}

- (void)installHookIfNeeded {
    if (_hookInstalled) return;
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self installHookIfNeeded]; });
        return;
    }
    Class cls = [UIApplication class];
    SEL sel = @selector(sendEvent:);
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) {
        NSLog(@"[CalenorMod] sendEvent: 方法缺失，CPS 采集不可用");
        return;
    }
    if (method_getImplementation(m) == (IMP)CalenorModSendEvent) {
        // r16：IMP 已是本插件但 orig 指针为空 → 桩会直接不转发，游戏将收不到任何触摸。
        // 正常流程不会出现（卸载时必先把 IMP 还原再清空 orig），这里只在异常态留痕，便于排查"点了没反应"。
        if (!g_yxOrigSendEvent) {
            CalenorLog(@"[修复-TOUCH] 异常：sendEvent 桩在装但原实现指针为空，可能吞事件");
        }
        self.hookInstalled = YES;
        return;
    }
    g_yxOrigSendEvent = (CalenorSendEventFn)method_getImplementation(m);
    method_setImplementation(m, (IMP)CalenorModSendEvent);
    self.hookInstalled = YES;
    CalenorLog(@"sendEvent 旁路采集已安装（仅 CPS/3D 拖动需要时）");
}

- (void)recordLeft {
    _leftRing[_leftCursor % Calenor_CPS_RING] = CACurrentMediaTime();
    _leftCursor += 1;
    CalenorAttackParticlesBurst(0.0f, 0.0f, 0.0f); // R175：攻击点击触发攻击粒子（受 particle_on 控制）
    CalenorKillTriggerNoteAttack(); // R175：记录攻击时间戳，开启击杀归属检测窗
}
- (void)recordRight {
    _rightRing[_rightCursor % Calenor_CPS_RING] = CACurrentMediaTime();
    _rightCursor += 1;
}

- (NSInteger)countRing:(const NSTimeInterval *)ring now:(NSTimeInterval)now {
    NSInteger n = 0;
    for (NSUInteger i = 0; i < Calenor_CPS_RING; i++) { // 固定容量遍历，无分配；5Hz 下开销可忽略
        NSTimeInterval ts = ring[i];
        if (ts > 0.0001 && (now - ts) <= Calenor_CPS_WINDOW_SECONDS) n++;
    }
    return n;
}
- (NSInteger)recentLeftCount { return [self countRing:_leftRing now:CACurrentMediaTime()]; }
- (NSInteger)recentRightCount { return [self countRing:_rightRing now:CACurrentMediaTime()]; }

- (void)yx_handleEvent:(UIEvent *)event {
    // v1.1.1-hotfix：校准进行中完全不采集（校准窗点按本身也属插件窗，这里再做一层双保险）。
    if (_calibrating) return;
    if (event.type != UIEventTypeTouches) return;
    NSSet<UITouch *> *touches = event.allTouches;
    if (touches.count == 0) return;
    UIEventButtonMask mask = event.buttonMask; // iOS13.4+；纯手指触摸为 0
    // r7：热路径配置只做版本比对；配置变更（版本号变化）才重新解析一次。
    CalenorConfig *cfg = [CalenorConfig shared];
    if (g_yxTouchCfgVer != cfg.configVersion) CalenorRefreshTouchConfigCache();
    CGRect leftZone = g_yxCachedLeftZone;
    CGRect rightZone = g_yxCachedRightZone;
    // 左右热区都有效才进入“触屏精确模式”，否则回退兼容模式。
    BOOL hasZones = (leftZone.size.width > 0.0 && rightZone.size.width > 0.0);

    for (UITouch *touch in touches) {
        if (touch.phase != UITouchPhaseBegan) continue; // 只在按下沿计一次，拖动/抬起不计数

        // 1) 过滤本插件自有窗口（球/控制台/FPS/CPS/校准窗等）：点我们自己的 UI 不计入游戏 CPS。
        UIWindow *touchWindow = touch.window;
        if (!touchWindow && [touch.view isKindOfClass:[UIView class]]) touchWindow = touch.view.window;
        if (CalenorIsPluginWindow(touchWindow)) continue;

        // 2) 边界双保险：坐标异常或落在该 window  bounds 外的触摸不统计（iOS 正常不会送入窗外 touch，纯防御）。
        CGPoint loc = [touch locationInView:touchWindow];
        CGRect wb = touchWindow.bounds;
        if (wb.size.width <= 1.0 || wb.size.height <= 1.0 || !CGRectContainsPoint(wb, loc)) continue;

        // 3) 外接鼠标/触控板：buttonMask 可可靠区分主键(左/攻击)与副键(右/放置)。
        if ((mask & UIEventButtonMaskSecondary) == UIEventButtonMaskSecondary) {
            [self recordRight];
            continue;
        }
        if ((mask & UIEventButtonMaskPrimary) == UIEventButtonMaskPrimary) {
            [self recordLeft];
            continue;
        }
        if (mask != 0) continue; // 中键等其他按键本轮不统计，避免旧逻辑把它们误计入左桶

        // 4) 纯手指触屏：v1.8.0 默认「检测浮标」——触点落入浮标屏幕区域即计数（浮标可拖到攻击/放置键上）。
        if (g_yxCachedProbeMode) {
            if (g_yxCachedScreenSize.width > 1.0 && g_yxCachedScreenSize.height > 1.0) {
                // 浮标矩形为屏幕坐标；触点 loc 为触点所在 window 坐标（游戏主窗全屏≈屏幕坐标），直接比对
                if (CGRectContainsPoint(g_yxProbeRect0, loc)) { [self recordLeft]; }
                else if (CGRectContainsPoint(g_yxProbeRect1, loc)) { [self recordRight]; }
            }
            continue; // 浮标区域之外（背包/聊天/其他 UI）不计
        }
        // 5) 兼容路径：浮标模式关闭时回退旧热区/严格逻辑
        if (hasZones) {
            CGPoint normalized = CGPointMake(loc.x / wb.size.width, loc.y / wb.size.height);
            if (CGRectContainsPoint(leftZone, normalized)) {
                [self recordLeft];
            } else if (CGRectContainsPoint(rightZone, normalized)) {
                [self recordRight];
            }
            // 两区之外（背包/聊天/其他游戏 UI）一律不计，满足“只统计有效攻击/放置点击”。
        } else {
            // 未校准：严格模式（默认）不计数；宽松模式保留旧行为（全屏手指按下暂计左桶）。
            if ([[CalenorConfig shared] boolForKey:@"cps_strict" default:YES]) continue;
            [self recordLeft];
        }
    }
}

- (void)yx_recordSendCost:(NSTimeInterval)cost {
    _perfEvents += 1;
    _perfSum += cost;
    if (cost > _perfMax) _perfMax = cost;
    // r16：单例指针缓存，测量开启时不再每事件一次 dispatch_once + msgSend
    static CalenorPerfLog *sPerfLog = nil;
    if (!sPerfLog) sPerfLog = [CalenorPerfLog shared];
    if (sPerfLog) [sPerfLog recordSendEventCost:cost];
}

- (void)yx_flushPerfLog {
    if (!CalenorLogEnabled()) return;
    if (_perfEvents == 0) { CalenorLog(@"[CPS] 近5s 无 sendEvent 事件"); return; }
    CalenorLog(@"[CPS] sendEvent 旁路: 事件=%llu 平均=%.3fms 最大=%.3fms；左CPS=%ld 右CPS=%ld",
          (unsigned long long)_perfEvents,
          (_perfSum / (NSTimeInterval)_perfEvents) * 1000.0,
          _perfMax * 1000.0,
          (long)[self recentLeftCount], (long)[self recentRightCount]);
    _perfEvents = 0; _perfSum = 0; _perfMax = 0;
}

@end

#pragma mark - v1.8.0 检测浮标：窗口（平时穿透）与视图（角色 + 实时计数）

// 浮标窗：平时 hitTest 恒 nil（完全穿透，不挡游戏触摸）；仅调整模式接收触摸（拖动/缩放/完成按钮）。
@interface CalenorCPSProbeWindow : CalenorOverlayWindow
@property (nonatomic, assign) BOOL editing;
@end
@implementation CalenorCPSProbeWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (!self.editing) return nil;
    return [super hitTest:point withEvent:event];
}
@end

// 浮标视图：角色名 + 实时 CPS 数字；调整模式下加虚线边框提示“可拖动/缩放”。
@interface CalenorCPSProbeView : UIView
@property (nonatomic, assign) NSInteger probeIndex;
@property (nonatomic, strong) UILabel *roleLabel;
@property (nonatomic, strong) UILabel *countLabel;
@property (nonatomic, assign) BOOL editing;
@end
@implementation CalenorCPSProbeView
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.userInteractionEnabled = YES;
        _roleLabel = [[UILabel alloc] initWithFrame:CGRectMake(0, 6, self.bounds.size.width, 14)];
        _roleLabel.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleBottomMargin;
        _roleLabel.textAlignment = NSTextAlignmentCenter;
        _roleLabel.font = [UIFont systemFontOfSize:10.5 weight:UIFontWeightSemibold];
        _roleLabel.textColor = [[CalenorTheme shared] accentColor];
        [self addSubview:_roleLabel];
        _countLabel = [[UILabel alloc] initWithFrame:CGRectMake(0, 20, self.bounds.size.width, 26)];
        _countLabel.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleTopMargin;
        _countLabel.textAlignment = NSTextAlignmentCenter;
        _countLabel.font = [UIFont monospacedSystemFontOfSize:17 weight:UIFontWeightBold];
        _countLabel.textColor = [CalenorTheme labelColor];
        [self addSubview:_countLabel];
    }
    return self;
}
- (void)setEditing:(BOOL)editing {
    _editing = editing;
    self.layer.borderColor = editing
        ? [[CalenorTheme shared].accentColor CGColor]
        : [[[CalenorTheme shared] accentColor] colorWithAlphaComponent:0.85].CGColor;
    self.layer.borderWidth = editing ? 2.0 : 1.2;
    // 调整模式附加小提示（tag 0x711）
    if (editing) {
        if (![self viewWithTag:0x711]) {
            UILabel *tip = [[UILabel alloc] initWithFrame:CGRectMake(0, self.bounds.size.height - 14, self.bounds.size.width, 12)];
            tip.tag = 0x711;
            tip.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleTopMargin;
            tip.text = @"拖动 · 双指缩放";
            tip.textAlignment = NSTextAlignmentCenter;
            tip.font = [UIFont systemFontOfSize:8.5];
            tip.textColor = [UIColor colorWithWhite:0 alpha:0.45];
            [self addSubview:tip];
        }
    } else {
        [[self viewWithTag:0x711] removeFromSuperview];
    }
}
@end

#pragma mark - HUD 管理器（透明横条 + 低频刷新）

@interface CalenorCPSHUDManager () <UIGestureRecognizerDelegate>
@property (nonatomic, strong, nullable) CalenorOverlayWindow *window;
@property (nonatomic, strong, nullable) CalenorDraggableHUDView *container;
// v1.1.1-hotfix：按需求删除 CPS 左右两侧的 L/R 字母，仅保留纯数字；原 tagL/tagR 属性已移除。
@property (nonatomic, strong, nullable) UILabel *leftLabel;
@property (nonatomic, strong, nullable) UILabel *sepLabel; // 旧字符分隔符（已弃用，保留属性避免改头文件）
@property (nonatomic, strong, nullable) UIView *sepBar;     // r14：实心竖线（粗细/透明度可精确控制）
@property (nonatomic, strong, nullable) UILabel *rightLabel;
@property (nonatomic, strong, nullable) NSTimer *timer;
@property (nonatomic, assign) BOOL enabled;
@property (nonatomic, assign) CGFloat smoothL;
@property (nonatomic, assign) CGFloat smoothR;
@property (nonatomic, assign) NSInteger lastIdxL;
@property (nonatomic, assign) NSInteger lastIdxR;
@property (nonatomic, assign) NSInteger lastColorMode;
@property (nonatomic, copy, nullable) NSString *lastTextL;
@property (nonatomic, copy, nullable) NSString *lastTextR;
@property (nonatomic, assign) NSInteger lastShownLeft;
@property (nonatomic, assign) NSInteger lastShownRight;
@property (nonatomic, assign) NSInteger lastShownProbeLeft;
@property (nonatomic, assign) NSInteger lastShownProbeRight;
@property (nonatomic, strong, nullable) UIColor *cachedColorL;
@property (nonatomic, strong, nullable) UIColor *cachedColorR;
@property (nonatomic, assign) NSInteger cachedColorKeyL;
@property (nonatomic, assign) NSInteger cachedColorKeyR;
@property (nonatomic, assign) NSUInteger tickCount;
// v1.8.0 检测浮标
@property (nonatomic, strong, nullable) CalenorCPSProbeWindow *probeWindow;
@property (nonatomic, strong, nullable) CalenorCPSProbeView *probeA; // 攻击（左键）
@property (nonatomic, strong, nullable) CalenorCPSProbeView *probeB; // 放置（右键）
@property (nonatomic, strong, nullable) UIButton *probeDoneButton;
@property (nonatomic, assign) BOOL probeEditing;
@end

@implementation CalenorCPSHUDManager

+ (instancetype)shared {
    static CalenorCPSHUDManager *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ inst = [[CalenorCPSHUDManager alloc] init]; });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(yx_orientationDidChange)
                                                     name:UIDeviceOrientationDidChangeNotification object:nil];
    }
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)yx_orientationDidChange {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self yx_orientationDidChange]; });
        return;
    }
    __weak typeof(self) wself = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.08 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(wself) s = wself;
        if (!s) return;
        // 浮标本来就用归一化配置保存：无论是否在编辑态，旋转后都按新可见区重排并 clamp 在屏内。
        if (s->_probeEditing) {
            CGRect b = CalenorScreenBounds(nil);
            if (s->_probeWindow) {
                s->_probeWindow.frame = b;
                s->_probeWindow.rootViewController.view.frame = b;
            }
            if (s->_probeA) s->_probeA.frame = CalenorCPSProbeRect(0, b);
            if (s->_probeB) s->_probeB.frame = CalenorCPSProbeRect(1, b);
            if (s->_probeDoneButton) {
                s->_probeDoneButton.frame = CGRectMake((b.size.width - 132.0) / 2.0, MAX(12.0, b.size.height * 0.06), 132, 36);
            }
        } else if (s->_probeWindow) {
            CGRect b = CalenorScreenBounds(nil);
            s->_probeWindow.frame = b;
            s->_probeWindow.rootViewController.view.frame = b;
            if (s->_probeA) s->_probeA.frame = CalenorCPSProbeRect(0, b);
            if (s->_probeB) s->_probeB.frame = CalenorCPSProbeRect(1, b);
        }
    });
}

// v1.6.0-lyrics3d：拖动观测（3D 歌词惯性阻尼数据源；g_yxDragObserver 已下沉到文件头供 C 热路径直读）

+ (void)yx_ensureTouchTapInstalled {
    @try {
        CalenorCPSMonitor *mon = [CalenorCPSMonitor shared];
        g_yxMonCache = mon; // v1.6.1：缓存单例指针，C 桩热路径不再每事件查询
        [mon installHookIfNeeded];
    }
    @catch (__unused NSException *e) { /* 安装失败则歌词无拖动视差，其余功能不受影响 */ }
}

+ (void)yx_setDragObserver:(void (^)(CGPoint))observer {
    if (observer) [self yx_ensureTouchTapInstalled];
    g_yxDragObserver = [observer copy];
    g_yxDragObsActive = (g_yxDragObserver != nil);
    if (!observer) CalenorUninstallTouchTapIfUnused();
}

// -41 R12：began 观察者置位/清空（照 g_yxDragObserver 先例：置位走 CalenorTouchHookEnsure 幂等安装；清空纳入拆卸守卫）。
+ (void)yx_setBeganObserver:(void (^)(CGPoint, NSTimeInterval))observer {
    if (observer) [self yx_ensureTouchTapInstalled];
    g_yxBeganObserver = [observer copy];
    g_yxBeganObsActive = (g_yxBeganObserver != nil);
    if (!observer) CalenorUninstallTouchTapIfUnused();
}

// 供 C 桩（CalenorModSendEvent）调用：旁路广播 Moved 位移，绝不拦截事件
// v1.6.1：逻辑迁移至文件头 C 函数 CalenorBroadcastDrag（热路径直接调 C，不走类方法）；本方法保留并委托
+ (void)yx_broadcastDragIfNeeded:(UIEvent *)event {
    CalenorBroadcastDrag(event);
}

- (UILabel *)makeLabelWithFrame:(CGRect)frame font:(UIFont *)font color:(UIColor *)color align:(NSTextAlignment)align {
    UILabel *label = [[UILabel alloc] initWithFrame:frame];
    label.backgroundColor = [UIColor clearColor]; // CPS 背景完全透明
    label.opaque = NO;
    label.numberOfLines = 1;
    label.font = font;
    label.textColor = color;
    label.textAlignment = align;
    label.adjustsFontSizeToFitWidth = YES;
    label.minimumScaleFactor = 0.7;
    label.shadowColor = [UIColor colorWithWhite:0 alpha:0.65]; // 文本轻投影保可读，非 layer.shadow
    label.shadowOffset = CGSizeMake(0, 1);
    return label;
}

- (void)ensureWindow {
    if (_window) return;
    // v1.9.0：窗体加大透明留白（124×34 → 168×74，内容居中）——双指缩放不再因热区太小而难以触发；
    // 多出的留白不显示任何内容，仅提供手势触控面积。
    CGFloat W = 168.0, H = 74.0;
    _window = [CalenorOverlayWindow overlayWithFrame:CGRectMake(0, 0, W, H) level:kCalenorCPSWindowLevel];
    // v1.9.15：默认完全穿透（同 FPS——透明留白压住背包物品会断触）；编辑走 startEditing 会话
    _window.touchThrough = YES;

    _container = [[CalenorDraggableHUDView alloc] initWithFrame:_window.rootViewController.view.bounds
                                                   minScale:0.7 maxScale:2.2];
    _container.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    __weak typeof(self) weakSelf = self;
    _container.onMoveEnded = ^(CGPoint c) {
        CalenorConfig *cfg = [CalenorConfig shared];
        cfg.cpsX = c.x; // 松手存盘
        cfg.cpsY = c.y;
    };
    _container.onScaleEnded = ^(CGFloat s) {
        [CalenorConfig shared].cpsScale = s;
        [weakSelf applyScale];
    };
    [_window.rootViewController.view addSubview:_container];

    UIFont *numFont = [UIFont monospacedSystemFontOfSize:20 weight:UIFontWeightBold]; // v2 用户反馈"有点小"：18→20
    UIColor *numInitColor = [CalenorCPSColorTable colorForIndex:0];

    // 内容簇（左右数字+分隔线）在 74pt 高的窗里垂直居中（原 34pt 布局整体 +20/+22）
    CGFloat cy = (H - 34.0) / 2.0, cx = 22.0;
    _leftLabel  = [self makeLabelWithFrame:CGRectMake(cx + 10, cy, 46, 34) font:numFont color:numInitColor align:NSTextAlignmentRight];
    // r14：分隔线由「│」字符（粗细随字体、约1.2pt、alpha 0.35）改为实心 1.8×20pt UIView：
    // 粗细只由 frame 决定，不随字体/缩放变；alpha 0.50（比旧版略清楚一档）。
    _sepBar = [[UIView alloc] initWithFrame:CGRectMake(cx + 60.6, cy + 7.0, 1.8, 20.0)];
    _sepBar.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.50];
    _sepBar.userInteractionEnabled = NO;
    _rightLabel = [self makeLabelWithFrame:CGRectMake(cx + 67, cy, 47, 34) font:numFont color:numInitColor align:NSTextAlignmentLeft];
    [_container addSubview:_leftLabel];
    [_container addSubview:_sepBar];
    [_container addSubview:_rightLabel];
    // v1.9.0：初始值显示整数 0（不是 0.0，等首个 tick 才有真实数）
    _leftLabel.text = @"0";
    _rightLabel.text = @"0";
    _lastTextL = @"0";
    _lastTextR = @"0";

    _lastIdxL = _lastIdxR = 0;
    _lastColorMode = -1;
    _lastShownLeft = _lastShownRight = NSIntegerMin;
    _lastShownProbeLeft = _lastShownProbeRight = NSIntegerMin;
    _cachedColorKeyL = _cachedColorKeyR = -1;
    _cachedColorL = _cachedColorR = nil;
    _container.layer.actions = CalenorCPSNullLayerActions();
    _leftLabel.layer.actions = CalenorCPSNullLayerActions();
    _rightLabel.layer.actions = CalenorCPSNullLayerActions();
}

- (void)applyScale {
    CGFloat s = [CalenorConfig shared].cpsScale;
    _container.currentScale = s;
    _container.transform = CGAffineTransformMakeScale(s, s);
}

- (void)applyPositionOnEnable {
    CalenorConfig *cfg = [CalenorConfig shared];
    if (cfg.cpsX >= 0 && cfg.cpsY >= 0) {
        _window.center = CGPointMake(cfg.cpsX, cfg.cpsY);
        [_container clampWindowToVisibleArea];
        return;
    }
    CGRect b = CalenorHUDVisibleBounds(_container);
    _window.center = CGPointMake(CGRectGetMidX(b), CGRectGetMinY(b) + 44.0 + _window.bounds.size.height / 2.0);
    [_container clampWindowToVisibleArea];
}

- (void)setEnabled:(BOOL)enabled {
    if (_enabled == enabled) return;
    _enabled = enabled;
    CalenorConfig *cfg = [CalenorConfig shared];
    cfg.cpsEnabled = enabled;

    if (enabled) {
        [self ensureWindow];
        [self applyScale];
        [self applyPositionOnEnable];
        [[CalenorCPSMonitor shared] start];
        [_window show];
        if (!_timer) {
            // 5Hz 低频刷新；非每帧。仅 CPS 开启期间运行，关闭即 invalidate。
            // v1.1.1-hotfix：显式加入 NSRunLoopCommonModes。旧 scheduledTimer 默认 NSDefaultRunLoopMode，
            // 手指拖动/滚动追踪进入 UITrackingRunLoopMode 时会暂停 CPS 数字刷新，观感像“计数不准/卡住”；
            // 真正的点击采集在 sendEvent 旁路 hook，不受该 timer mode 影响。
            _timer = [NSTimer timerWithTimeInterval:0.2 target:self
                                           selector:@selector(onTick) userInfo:nil repeats:YES];
            [[NSRunLoop mainRunLoop] addTimer:_timer forMode:NSRunLoopCommonModes];
        }
        _timer.fireDate = [NSDate date];
        [self refreshProbesFromConfig]; // v1.8.0：CPS 开启时同步亮出浮标（若浮标模式开）
        CalenorLog(@"CPS HUD 开启，缩放 %.2f，颜色模式 %ld", cfg.cpsScale, (long)cfg.cpsColorMode);
    } else {
        [[CalenorCPSMonitor shared] stop];
        [_timer invalidate];
        _timer = nil;
        [_window hide];
        [self teardownProbeWindow]; // v1.8.0：浮标随 CPS 一起隐藏释放
        CalenorLog(@"CPS HUD 关闭");
    }
}

- (BOOL)isEnabled { return _enabled; }

- (UIWindow *)editSessionWindow { return _window; } // r6：路由窗目标判定用

// v1.9.0 主 HUD 编辑会话（设置页入口；与浮标调整 startProbeEditing 相互独立）
- (void)startEditing {
    if (!_enabled || !_window) return;
    _window.touchThrough = NO;
    _container.adjustEnabled = YES; // [修复-HUD] 编辑态由统一入口完整开启
    _container.immediateDrag = YES;
    _container.layer.borderWidth = 1.0;
    _container.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.45].CGColor;
}
- (void)endEditing {
    if (!_window) return;
    [_container finishEditingSession]; // [修复-HUD] 取消活动手势并清框，禁止残留
    _window.touchThrough = YES;
}

- (void)refreshFromConfig {
    if (!_enabled) return;
    [self applyScale];
    _lastColorMode = -1; // 强制下一 tick 重算颜色模式
    _cachedColorKeyL = _cachedColorKeyR = -1;
    _cachedColorL = _cachedColorR = nil;
    _lastTextL = nil;    // 文本缓存失效：严格/校准状态变化后立即重渲染（"--" ↔ 数字）
    _lastTextR = nil;
}

- (void)hideAll {
    [self endEditing]; // [修复-HUD] 所有强制退出路径都清活动手势/边框
    [[CalenorCPSMonitor shared] stop];
    [_timer invalidate];
    _timer = nil;
    [_window hide];
    [self teardownProbeWindow]; // v1.8.0：完全禁用时浮标一并收起
    _enabled = NO; // 不写 cps_enabled，保留用户偏好
}

#pragma mark - v1.8.0 检测浮标（窗口/视图/调整模式；替代旧两步校准）

- (void)ensureProbeWindow {
    if (_probeWindow) return;
    CGRect b = CalenorScreenBounds(nil);
    // 直接构造子类（overlayWithFrame 返回基类实例），scene 绑定与 overlayWithFrame 同策略
    UIWindowScene *scene = CalenorActiveWindowScene();
    if (scene) _probeWindow = [[CalenorCPSProbeWindow alloc] initWithWindowScene:scene];
    else       _probeWindow = [[CalenorCPSProbeWindow alloc] initWithFrame:b];
    _probeWindow.frame = b;
    _probeWindow.windowLevel = kCalenorCPSWindowLevel + 1.0; // 主 CPS HUD 之上、菜单面板之下
    _probeWindow.backgroundColor = [UIColor clearColor];
    _probeWindow.userInteractionEnabled = YES;
    _probeWindow.multipleTouchEnabled = YES; // 双指缩放浮标
    _probeWindow.rootViewController = [UIViewController new];
    _probeWindow.rootViewController.view.backgroundColor = [UIColor clearColor];
    CalenorNeuterWindowGates(_probeWindow); // v1.9.2.1：清系统穿越手势
}

- (CalenorCPSProbeView *)makeProbeView:(NSInteger)idx role:(NSString *)role {
    CGRect b = CalenorScreenBounds(nil);
    CalenorCPSProbeView *p = [[CalenorCPSProbeView alloc] initWithFrame:CalenorCPSProbeRect(idx, b)];
    p.probeIndex = idx;
    p.backgroundColor = [[CalenorTheme shared] accentSoftColor];
    p.layer.cornerRadius = 14;
    if ([p.layer respondsToSelector:@selector(setCornerCurve:)]) p.layer.cornerCurve = kCACornerCurveContinuous;
    p.layer.masksToBounds = YES;
    p.layer.borderWidth = 1.2;
    p.layer.borderColor = [[[CalenorTheme shared] accentColor] colorWithAlphaComponent:0.85].CGColor;
    p.roleLabel.text = role;
    p.countLabel.text = @"0";
    p.multipleTouchEnabled = YES; // 双指缩放需要
    // 拖动（v1.9.0：与缩放手势并行识别——双指一拖一缩不再互相吞）
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(probePanned:)];
    pan.delegate = self;
    [p addGestureRecognizer:pan];
    // 双指缩放（等比改 w/h，保持中心）
    UIPinchGestureRecognizer *pin = [[UIPinchGestureRecognizer alloc] initWithTarget:self action:@selector(probePinched:)];
    pin.delegate = self;
    [p addGestureRecognizer:pin];
    return p;
}

// v1.9.0：浮标手势全部允许同时识别（拖动/缩放互不抢占，手势更灵敏）
- (BOOL)gestureRecognizer:(__unused UIGestureRecognizer *)g
 shouldRecognizeSimultaneouslyWithGestureRecognizer:(__unused UIGestureRecognizer *)other {
    return YES;
}

- (void)refreshProbesFromConfig {
    if (![[CalenorConfig shared] boolForKey:@"cps_probe_on" default:YES] || !_enabled || _probeEditing) {
        if (!_probeEditing) [self teardownProbeWindow];
        return;
    }
    [self ensureProbeWindow];
    CGRect b = CalenorScreenBounds(nil);
    CGFloat alpha = [[CalenorConfig shared] floatForKey:@"cps_probe_alpha" default:0.85];
    if (alpha < 0.0 || alpha > 1.0) alpha = 0.85;
    if (!_probeA) {
        _probeA = [self makeProbeView:0 role:@"攻击"];
        [_probeWindow.rootViewController.view addSubview:_probeA];
        _probeB = [self makeProbeView:1 role:@"放置"];
        [_probeWindow.rootViewController.view addSubview:_probeB];
    }
    _lastShownProbeLeft = _lastShownProbeRight = NSIntegerMin;
    _probeA.frame = CalenorCPSProbeRect(0, b);
    _probeB.frame = CalenorCPSProbeRect(1, b);
    _probeA.layer.cornerRadius = MIN(24.0, _probeA.bounds.size.width * 0.18);
    _probeB.layer.cornerRadius = MIN(24.0, _probeB.bounds.size.width * 0.18);
    _probeA.alpha = alpha;
    _probeB.alpha = alpha;
    // v1.9.0 修复「透明度拉到 0 依旧隐约可见」：alpha≤0.02 直接 hidden（彻底隐藏，无任何合成残留）
    _probeA.hidden = (alpha <= 0.02);
    _probeB.hidden = (alpha <= 0.02);
    _probeA.editing = NO;
    _probeB.editing = NO;
    [_probeWindow show];
}

- (void)teardownProbeWindow {
    BOOL wasEditing = _probeEditing;
    [_probeA removeFromSuperview]; _probeA = nil;
    [_probeB removeFromSuperview]; _probeB = nil;
    [_probeDoneButton removeFromSuperview]; _probeDoneButton = nil;
    if (_probeWindow) { [_probeWindow hide]; _probeWindow = nil; }
    _probeEditing = NO;
    [CalenorCPSMonitor shared].calibrating = NO;
    if (wasEditing) [[CalenorAutoClicker shared] setHUDEditingHidden:NO];
}

// 进入调整：浮标加拖动把手视觉 + 顶部「完成」按钮；期间暂停计数（松手点按不计入 CPS）
- (void)startProbeEditing {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_probeEditing) return;
        self->_probeEditing = YES;
        [CalenorCPSMonitor shared].calibrating = YES;
        [self ensureProbeWindow];
        CGRect b = CalenorScreenBounds(nil);
        if (!self->_probeA) {
            self->_probeA = [self makeProbeView:0 role:@"攻击"];
            [self->_probeWindow.rootViewController.view addSubview:self->_probeA];
            self->_probeB = [self makeProbeView:1 role:@"放置"];
            [self->_probeWindow.rootViewController.view addSubview:self->_probeB];
        }
        self->_probeA.frame = CalenorCPSProbeRect(0, b);
        self->_probeB.frame = CalenorCPSProbeRect(1, b);
        CGFloat alpha = [[CalenorConfig shared] floatForKey:@"cps_probe_alpha" default:0.85];
        if (alpha < 0.0 || alpha > 1.0) alpha = 0.85;
        CGFloat editAlpha = MAX(alpha, 0.25); // 调整期间至少可见，避免“隐形找不到”
        self->_probeA.alpha = editAlpha;
        self->_probeB.alpha = editAlpha;
        self->_probeA.editing = YES;
        self->_probeB.editing = YES;
        self->_probeWindow.editing = YES; // 开始接收触摸（拖动/缩放）
        if (!self->_probeDoneButton) {
            UIButton *done = [UIButton buttonWithType:UIButtonTypeCustom];
            done.frame = CGRectMake((b.size.width - 132) / 2.0, MAX(12.0, b.size.height * 0.06), 132, 36);
            done.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin | UIViewAutoresizingFlexibleBottomMargin;
            done.backgroundColor = [[CalenorTheme shared] accentColor];
            done.layer.cornerRadius = 18;
            if ([done.layer respondsToSelector:@selector(setCornerCurve:)]) done.layer.cornerCurve = kCACornerCurveContinuous;
            done.layer.masksToBounds = YES;
            [done setTitle:@"完成调整" forState:UIControlStateNormal];
            done.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
            [done setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
            [done addTarget:self action:@selector(probeDoneTapped) forControlEvents:UIControlEventTouchUpInside];
            self->_probeDoneButton = done;
        }
        [self->_probeWindow.rootViewController.view addSubview:self->_probeDoneButton];
        [self->_probeWindow show];
    });
}

- (void)probeDoneTapped {
    _probeEditing = NO;
    [CalenorCPSMonitor shared].calibrating = NO;
    [_probeDoneButton removeFromSuperview];
    _probeDoneButton = nil;
    _probeWindow.editing = NO;
    [[CalenorAutoClicker shared] setHUDEditingHidden:NO];
    [self refreshProbesFromConfig];
}

- (void)resetProbesToDefault {
    CalenorConfig *c = [CalenorConfig shared];
    for (NSInteger i = 0; i < 2; i++) {
        for (NSString *s in @[@"x", @"y", @"w", @"h"]) {
            // v1.9.0 修复：旧写法 setFloat:0.0 期待回退默认值，但 CalenorConfig 存过 0.0 后会按
            // 字面量返回 0.0（而非 default），恢复默认实际失效且浮标缩到左上。改为删键回退。
            [c setObject:nil forKey:CalenorCPSProbeKey(i, s)];
        }
    }
    [c saveNow];
    [self refreshProbesFromConfig];
}

- (void)probePanned:(UIPanGestureRecognizer *)g {
    CalenorCPSProbeView *p = (CalenorCPSProbeView *)g.view;
    if (g.state == UIGestureRecognizerStateBegan) {
        objc_setAssociatedObject(p, "probe_start", [NSValue valueWithCGRect:p.frame], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } else if (g.state == UIGestureRecognizerStateChanged) {
        CGRect start = [objc_getAssociatedObject(p, "probe_start") CGRectValue];
        CGPoint t = [g translationInView:p.superview];
        p.frame = CGRectOffset(start, t.x, t.y);
    } else if (g.state == UIGestureRecognizerStateEnded || g.state == UIGestureRecognizerStateCancelled) {
        // 夹回屏幕内后归一化落盘
        CGRect b = CalenorScreenBounds(nil);
        CGRect f = p.frame;
        f.origin.x = MAX(-f.size.width * 0.5, MIN(b.size.width - f.size.width * 0.5, f.origin.x));
        f.origin.y = MAX(-f.size.height * 0.5, MIN(b.size.height - f.size.height * 0.5, f.origin.y));
        p.frame = f;
        CalenorCPSProbeSaveRect(p.probeIndex, f, b);
    }
}

- (void)probePinched:(UIPinchGestureRecognizer *)g {
    CalenorCPSProbeView *p = (CalenorCPSProbeView *)g.view;
    if (g.state == UIGestureRecognizerStateBegan) {
        objc_setAssociatedObject(p, "probe_start", [NSValue valueWithCGRect:p.frame], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } else if (g.state == UIGestureRecognizerStateChanged) {
        CGRect start = [objc_getAssociatedObject(p, "probe_start") CGRectValue];
        CGFloat s = MAX(0.5, MIN(3.0, g.scale));
        CGPoint c = CGPointMake(CGRectGetMidX(start), CGRectGetMidY(start));
        // v1.9.0：等比正方形缩放（禁止拉伸成长方形），边长夹 64~320 且不超屏 42%
        CGRect b = CalenorScreenBounds(nil);
        CGFloat side = start.size.width * s;
        side = MAX(64.0, MIN(320.0, side));
        side = MAX(64.0, MIN(side, MIN(0.42 * b.size.width, 0.42 * b.size.height)));
        p.frame = CGRectMake(c.x - side / 2.0, c.y - side / 2.0, side, side);
    } else if (g.state == UIGestureRecognizerStateEnded || g.state == UIGestureRecognizerStateCancelled) {
        CalenorCPSProbeSaveRect(p.probeIndex, p.frame, CalenorScreenBounds(nil));
    }
}

#pragma mark - 5Hz 刷新（仅数值/颜色变化才更新 Label）

- (void)onTick {
    CalenorCPSMonitor *m = [CalenorCPSMonitor shared];
    CalenorConfig *cfg = [CalenorConfig shared];
    BOOL strict = [cfg boolForKey:@"cps_strict" default:YES];
    BOOL hasZones = (cfg.cpsLeftZone.size.width > 0.0 && cfg.cpsRightZone.size.width > 0.0);
    BOOL probeMode = [cfg boolForKey:@"cps_probe_on" default:YES];
    // v1.8.0：浮标模式始终显示实时数值（浮标即热区，拖上键即可计数）；"--" 仅留给未校准的兼容模式
    if (strict && !hasZones && !probeMode) {
        // 严格模式且未校准：不展示会误导的伪数值，显示 "--"（控制台 CPS 组有"校准热区"入口与状态提示）
        if (![_lastTextL isEqualToString:@"--"]) { _leftLabel.text = @"--"; _lastTextL = @"--"; }
        if (![_lastTextR isEqualToString:@"--"]) { _rightLabel.text = @"--"; _lastTextR = @"--"; }
        if (_lastColorMode != -2) {
            _leftLabel.textColor = UIColor.whiteColor;
            _rightLabel.textColor = UIColor.whiteColor;
            _lastColorMode = -2; // 特殊态：离开本分支时强制重算颜色
        }
        return;
    }
    if (_lastColorMode == -2) _lastColorMode = -1; // 从 "--" 态恢复，触发颜色重算
    NSInteger li = [m recentLeftCount];
    NSInteger ri = [m recentRightCount];

    // v1.9.0 修复「数值乱跳/不准」：去掉 EMA 平滑，直接展示 1 秒窗口内的真实整数点击数——
    // 采集本身是 sendEvent 旁路的精确环形缓冲，此前 0.55/0.45 指数平滑才造成显示滞后与乱跳观感。
    if (li != _lastShownLeft) {
        NSString *tl = CalenorCPSIntString(li);
        _leftLabel.text = tl;
        _lastTextL = tl;
        _lastShownLeft = li;
    }
    if (ri != _lastShownRight) {
        NSString *tr = CalenorCPSIntString(ri);
        _rightLabel.text = tr;
        _lastTextR = tr;
        _lastShownRight = ri;
    }

    NSInteger mode = cfg.cpsColorMode;
    if (mode == 1) { // 纯白
        if (_lastColorMode != 1) { _leftLabel.textColor = UIColor.whiteColor; _rightLabel.textColor = UIColor.whiteColor; }
        _cachedColorKeyL = _cachedColorKeyR = -1;
    } else {
        // r14 炫彩重做（5Hz，每拍 O(1) 纯算术，无渐变层/无每帧回调）：
        //  - CPS ≤1：接近白色微青（“普通颜色”），不抢视线；
        //  - CPS 2→8：饱和度 0.20→1.00、色相流速 0.08→0.38 周期/秒（12.5s→2.6s 一圈）同步飙升，
        //    两侧相位错开半圈，高 CPS 呈现高饱和对撞色，观感“爆裂”但不做逐帧粒子。
        CGFloat cl = MAX(0.0, MIN(1.0, ((CGFloat)li - 1.0) / 7.0));
        CGFloat cr = MAX(0.0, MIN(1.0, ((CGFloat)ri - 1.0) / 7.0));
        CFTimeInterval nowT = CACurrentMediaTime();
        CGFloat hl = fmod(0.52 + nowT * (0.08 + 0.30 * cl), 1.0);
        CGFloat hr = fmod(0.52 + nowT * (0.08 + 0.30 * cr) + 0.5 * cr, 1.0);
        if (hl < 0) hl += 1.0;
        if (hr < 0) hr += 1.0;
        NSInteger keyL = ((NSInteger)round(cl * 255.0) << 8) | (NSInteger)round(hl * 255.0);
        NSInteger keyR = ((NSInteger)round(cr * 255.0) << 8) | (NSInteger)round(hr * 255.0);
        if (keyL != _cachedColorKeyL || !_cachedColorL) {
            _cachedColorL = [UIColor colorWithHue:hl
                                        saturation:(0.20 + 0.80 * cl)
                                        brightness:(1.0 - 0.04 * cl) alpha:1.0];
            _cachedColorKeyL = keyL;
        }
        if (keyR != _cachedColorKeyR || !_cachedColorR) {
            _cachedColorR = [UIColor colorWithHue:hr
                                         saturation:(0.20 + 0.80 * cr)
                                         brightness:(1.0 - 0.04 * cr) alpha:1.0];
            _cachedColorKeyR = keyR;
        }
        _leftLabel.textColor = _cachedColorL;
        _rightLabel.textColor = _cachedColorR;
    }
    _lastColorMode = mode;

    _tickCount += 1;
    if (_tickCount % 25 == 0) [m yx_flushPerfLog]; // 每 5s 输出一次 hook 开销（仅日志开时真正打印）

    // v1.8.0：浮标内数字同步（5Hz，与主 HUD 同源；值不变不重绘；v1.9.0 改整数）
    if (_probeA && _probeA.superview && !_probeA.hidden) {
        if (li != _lastShownProbeLeft) {
            _probeA.countLabel.text = CalenorCPSIntString(li);
            _lastShownProbeLeft = li;
        }
    }
    if (_probeB && _probeB.superview && !_probeB.hidden) {
        if (ri != _lastShownProbeRight) {
            _probeB.countLabel.text = CalenorCPSIntString(ri);
            _lastShownProbeRight = ri;
        }
    }
}

@end


#pragma mark - r17 触控诊断用的钩子管理（C 级，诊断模块跨文件调用）

__attribute__((visibility("hidden"))) void CalenorTouchHookEnsure(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ CalenorTouchHookEnsure(); });
        return;
    }
    @try {
        CalenorCPSMonitor *mon = [CalenorCPSMonitor shared];
        g_yxMonCache = mon;
        [mon installHookIfNeeded];
    } @catch (__unused NSException *e) { /* 装不上则诊断无数据，功能本身不受影响 */ }
}

__attribute__((visibility("hidden"))) BOOL CalenorTouchHookIsInstalled(void) {
    return [CalenorCPSMonitor shared].hookInstalled;
}
