// CalenorPerfLog.m — r6 性能日志 v2 实现。全部为纯性能指标：
//   汇总：FPS（10s 窗口）· 掉帧数（>50ms 帧间隔）· 主线程 hang 次数（>100ms）
//         sendEvent 旁路 n/P95/最大/超2ms重事件数 · 连点合成提交 n/avg/max
//         播放状态推送 次/10s · 内存驻留与增量 · 特效开关快照（雪/毛玻璃/面板雪/性能模式/歌词/连点器/玻璃档）
//   事件：慢段（>1ms 模块段，同名 1s 去重）· HANG 独立行（附特效快照）
// 数据来源全部本进程内（CADisplayLink 帧回调 + task_vm_info + 各模块耗时上报），零游戏内 Hook、零诊断落盘。
#import "CalenorPerfLog.h"
#import "CalenorMod.h"
#import "CalenorConfig.h"
#import "CalenorTouchDiag.h"
#import "CalenorTheme.h"
#import "CalenorOverlay.h" // r7：win= 统计需要识别插件窗
#import <QuartzCore/QuartzCore.h>
#import <mach/mach.h>
#import <mach/mach_time.h>
#import <mach/thread_status.h>
#import <dlfcn.h>
#import <stdatomic.h>
#import <fcntl.h>   // r12：日志落盘改常驻 fd（O_APPEND），不再每行 open/seek/write/close
#import <unistd.h>
#import <string.h>
#import <stdio.h>
#import <math.h>
#import <os/signpost.h>

@interface CalenorPerfLog ()
- (void)enqueueLine:(NSString *)line;
- (void)enqueueBlock:(NSString *(^)(void))block;
- (struct CalenorFxRaw)fxRaw;
- (void)fillHangScopes:(void *)rawVoid;
- (void)panelPerfTick;
- (void)panelPerfStop;
- (void)panelPerfSnapshotToFile;
@end

// r15：性能日志开关的进程级快照。recordSendEventCost: 挂在 sendEvent 旁路，
// 是全插件调用频次最高的一处（每一次触摸事件都会走），未开启时也在做
// ObjC 消息派发 + dispatch_once + 属性读取。改成一个静态 BOOL 直接读内存，
// 未开启路径降到"一条 load + 比较 + ret"，且不再触碰单例。
static BOOL gCalenorPerfLogOn = NO;

// R32 判决性对照实验：诊断总闸快照（配置键 `panel_diag_all_off`，默认 NO）。
// 只在面板打开/挂接时由 +refreshDiagSnapshot 刷一次；热路径各入口只读此静态 BOOL。
// 为 YES：子系统计时/触摸阶段/计数原子加/环形入环/看门狗/落盘全部早退，不建定时器、不拼字符串。
static BOOL gDiagAllOff = NO;

// r8.1 L1/L2：固定 ring，避免热路径或刷新窗分配对象。
enum { CalenorPerfModuleCount = 11, CalenorPerfRingCount = 64, CalenorPerfActiveCount = 8 };
struct CalenorScopeStat { int count; double sumMs; double maxMs; double ring[CalenorPerfRingCount]; int ringIdx; };
struct CalenorScopeActive { BOOL active; uint64_t machTs; const char *name; CalenorPerfModule module; };
typedef struct { struct CalenorScopeStat stats[CalenorPerfModuleCount]; } CalenorScopeSnapshot;
struct CalenorFxRaw { int snow, blur, menuSnow, perf, lyr2, lyr3, clicker, glass; };
struct CalenorHangRaw { double gapMs; int scopeCount; int module[CalenorPerfActiveCount]; const char *name[CalenorPerfActiveCount]; struct CalenorFxRaw fx; };
static struct CalenorScopeStat gScopeStats[CalenorPerfModuleCount];
static struct CalenorScopeActive gActiveScopes[CalenorPerfActiveCount];
static volatile atomic_int gCacheHit, gCacheMiss, gCacheEvict, gImageDecodes, gPoolDrains, gLayerWrites;
static volatile atomic_int gShadowWrites, gRasterWrites, gDisplayLinkTicks;
static volatile atomic_llong gImageDecodeBytes;
static volatile atomic_llong gFlushCount; // 修复轮：10s 窗口落盘次数累计（持续运算取证）
static double gLoggerSumMs, gLoggerMaxMs;
static int gLoggerCount;

// ===== R32 面板性能自采样：预分配标量账本 + 固定深度栈，热路径零分配 =====
struct CalenorPanelPerfStat { int count; uint64_t sumUs; uint64_t maxUs; };
static struct CalenorPanelPerfStat gPanelStats[CalenorPanelPerfTagCount];   // 当前 1s 窗口
static struct CalenorPanelPerfStat gPanelAccStats[CalenorPanelPerfTagCount]; // 本次会话累计（跨窗口，stop 前不清）
static CFAbsoluteTime gPanelSessionStart = 0.0;
struct CalenorPanelPerfActive { BOOL active; CalenorPanelPerfTag tag; uint64_t machTs; };
static struct CalenorPanelPerfActive gPanelActive[8];
static BOOL gPanelOn = NO;
static NSTimer *gPanelIdleTimer = nil;   // 停滚 0.5s 自动关（单次）
static NSTimer *gPanelTickTimer = nil;    // 1s 滚动窗口快照（重复）
static CFAbsoluteTime gPanelWindowStart = 0.0;

// ===== R32 PanelPerf4：常开环形事件流水（预分配、写满覆盖最旧、热路径零分配）=====
// 每个事件 = tag + mach 时间戳 + enter/exit/activity 类型；不依赖滚动/点击触发，记录开关默认开。
enum { CalenorPanelRingCap = 4096 };   // R107：2048→4096（每格 4 段打点后约 20 帧；快照栈 64KB）
struct CalenorPanelEvent { uint64_t machTs; int32_t tag; int8_t kind; }; // kind:0=enter 1=exit 2=activity
static struct CalenorPanelEvent gPanelRing[CalenorPanelRingCap];
static uint64_t gPanelRingHead = 0;      // 下一个写入槽位（单调递增，取模落环）
static int gPanelRingCount = 0;          // 环内有效事件数（≤ Cap）
static BOOL gPanelRecordOn = YES;        // 记录开关（config `panel_perf_record_on`，默认开）
static BOOL gPanelRecordLoaded = NO;

// ===== P0-3 主线程心跳看门狗（独立线程只读主线程计数器，不写任何游戏/UI 状态）=====
// 主线程：runloop observer 每迭代调 CalenorPerfHeartbeatBeat() 原子自增；
// 看门狗：串行线程每 10ms 轮询，计数停滞 ≥50ms 记一次真死停。所有台账预分配标量，零堆分配。
enum { CalenorPanelStallCap = 8, CalenorWatchPollUs = 10000 };
static const double CalenorWatchStallMs = 50.0;
static volatile atomic_uint gWatchHeartbeat;
static dispatch_source_t gWatchTimer = NULL;
struct CalenorPanelStall { uint64_t startMach; uint64_t endMach; int32_t beforeTag; int32_t afterTag; int8_t beforeKind; int8_t afterKind; uint64_t pc; uint64_t lr; uint64_t fp; uint64_t sp; };
static struct CalenorPanelStall gStalls[CalenorPanelStallCap];
static int gStallCount = 0;
// 看门狗会话状态（仅看门狗线程访问，无锁）
static uint32_t gWatchLastHb = 0;
static BOOL gWatchStalled = NO;
static uint64_t gWatchStallStart = 0;
static uint64_t gWatchOnsetHead = 0;
static int32_t gWatchBeforeTag = -1;
static int32_t gWatchBeforeKind = -1;
static uint64_t gWatchPc = 0, gWatchLr = 0, gWatchFp = 0, gWatchSp = 0;
static CFRunLoopObserverRef gWatchObserver = NULL;
static mach_port_t gMainThreadPort = MACH_PORT_NULL; // 首拍心跳时在主线程记录，供看门狗读寄存器

// ===== DeepDiag：子系统预算 / 帧直方图 / 触摸链路 / 滚动专项 / 通用计数（全部预分配标量）=====
struct CalenorSubsysStat { int count; uint64_t sumUs; uint64_t maxUs; };
static struct CalenorSubsysStat gSubsys[CalenorPerfSubsysCount];
static uint64_t gSubsysActive[CalenorPerfSubsysCount]; // 0=未在段内
enum { CalenorFrameBuckets = 5 };
static uint64_t gFrameBuckets[CalenorFrameBuckets];    // <8.3 / 8.3~16.6 / 16.6~33 / 33~100 / >100ms
static uint64_t gFrameTotal = 0;
// R34 交互→首帧重绘黑匣子状态（固定环形，热路径零分配）
enum { CalenorUiTraceCap = 32 };
struct CalenorUiTrace {
    char name[40];
    uint64_t actionMach;
    uint64_t paintMach;
    double latencyMs;
    int linkPaused;
    int sigChanged;
    int forced;
    int painted;
};
static struct CalenorUiTrace gUiTrace[CalenorUiTraceCap];
static int gUiTraceCount = 0;
static uint64_t gUiTraceHead = 0;
// 最近动作上下文：固定 8 条环形结构体，热路径只 snprintf/写标量，不分配对象。
// name 存「页面/选项 key」（如 homepage/settings.xxx），与 gUiTrace 同序推进。
enum { CalenorUiRecentCap = 8 };
struct CalenorUiRecentCtx {
    char name[96];
    uint64_t actionMach;
    double latencyMs;
    uint8_t sigChanged;
    uint8_t linkPaused;
    uint8_t forced;
    uint8_t painted;
};
static struct CalenorUiRecentCtx gUiRecentCtx[CalenorUiRecentCap];
static int gUiRecentCount = 0;
static uint64_t gUiRecentHead = 0;
static uint64_t gUiActionCount = 0;
static uint64_t gUiMissSigCount = 0;
static uint64_t gUiForcedCount = 0;
static uint64_t gUiPaintedCount = 0;
static uint64_t gUiSlowCount = 0;
static double gUiLatSumMs = 0.0;
static double gUiLatMaxMs = 0.0;
struct CalenorDrawPassStat { int count; double sumMs; double maxMs; int over16; int over33; };
static struct CalenorDrawPassStat gDrawPassStat[2];
// R107：音量拖动会话统计（预分配标量，热路径零分配）
static struct {
    int sessions; int active; int frames;
    double frameSumMs; double frameMaxMs;
    int audioWrites; double audioSumMs; double audioMaxMs;
    float lastUiVol; float lastEngVol;
} gVolDrag;

static uint64_t gTouchStageTs[7];                       // 触摸链路各阶段 mach 时间戳（0=未到）
static volatile atomic_int gScrollNew, gScrollReuse;
static volatile atomic_llong gScrollMaxFrameUs;
static volatile atomic_int gCountFishhook, gCountOutline;
static volatile atomic_int gCountGlassCooldown, gCountGlassGiveup, gCountGlassHealthFail;

// ===== R66：玻璃深度账单 / 面板区域开销 / 面板内帧率 =====
enum {
    CalenorGlassMatCount = 8,
    CalenorGlassTopCount = 12,
    CalenorAreaTopCount = 12
};
struct CalenorGlassPhaseStat { uint64_t count; double sumMs; double maxMs; };
static struct CalenorGlassPhaseStat gGlassPhase[CalenorGlassPhaseCount][CalenorGlassMatCount];
struct CalenorGlassSurfaceStat { uint64_t count; double areaPt2; uint64_t layers; };
static struct CalenorGlassSurfaceStat gGlassSurface[CalenorGlassMatCount][3];
struct CalenorGlassTop { double ms; int phase; int mat; int kind; float w; float h; };
static struct CalenorGlassTop gGlassTop[CalenorGlassTopCount];
static int gGlassTopCount = 0;
static uint64_t gGlassApplyTotal = 0;
static uint64_t gGlassNativeCount = 0, gGlassBlurCount = 0, gGlassOffCount = 0;
struct CalenorAreaStat { uint64_t count; double sumMs; double maxMs; };
static struct CalenorAreaStat gAreaStat[CalenorPerfAreaCount];
struct CalenorAreaTop { double ms; int area; char label[40]; };
static struct CalenorAreaTop gAreaTop[CalenorAreaTopCount];
static int gAreaTopCount = 0;
static int gPanelOpenDepth = 0;
static uint64_t gPanelOpens = 0;
static double gPanelOpenSec = 0.0;
static double gPanelOpenStart = 0.0;
static uint64_t gPanelFramesWindow = 0, gPanelDropsWindow = 0;
static double gPanelFrameSumWindow = 0.0, gPanelFrameMaxWindow = 0.0;

static BOOL gRingDirty = NO;                            // 环形流水自上次落盘后是否有新事件
static dispatch_source_t gLiveFlushTimer = NULL;

static const char *CalenorPanelPerfTagName(CalenorPanelPerfTag tag) {
    static const char *names[CalenorPanelPerfTagCount] = {
        "cellBuild",       "glassApply",     "glassHealthy",   "glassSignature",
        "chromeRefresh",   "shadowSignature", "reloadData",     "layoutIfNeeded",
        "coverDecode",     "coverDerive",    "rowRender",      "gridCell",
        "clickRoute",      "pageSwitch",
        "switchTotal",     "pageBuild",    "frameDone",
        "routeResolve",    "routeAction",  "pagePrepare",
        "frameLayout",     "frameCommit",
        "gridCoverFetch",  "gridCoverDraw", "gridTextWrap",   "gridPlaceholder",
        "pageCacheHit",    "pageCacheMiss", "hostShowForce",  "volumeDrag"
    };
    return names[(tag >= 0 && tag < CalenorPanelPerfTagCount) ? (int)tag : 0];
}

static const char *CalenorPerfSubsysName(CalenorPerfSubsys subsys) {
    static const char *names[CalenorPerfSubsysCount] = {
        "glass", "outline", "hook", "blur", "hud", "sampler"
    };
    return names[(subsys >= 0 && subsys < CalenorPerfSubsysCount) ? (int)subsys : 0];
}

static uint64_t CalenorPerfMachUs(uint64_t start, uint64_t end) {
    static mach_timebase_info_data_t tb;
    if (tb.denom == 0) mach_timebase_info(&tb);
    return (uint64_t)((double)(end - start) * (double)tb.numer / (double)tb.denom / 1000.0);
}

static uint64_t CalenorPerfNowMach(void) { return mach_absolute_time(); }
static NSString *CalenorPerfStamp(void); // 前向声明：看门狗/实时落盘早于其定义处使用
static double CalenorPerfMachMs(uint64_t start, uint64_t end) {
    static mach_timebase_info_data_t tb;
    if (tb.denom == 0) mach_timebase_info(&tb);
    return (double)(end - start) * (double)tb.numer / (double)tb.denom / 1.0e6;
}

// r16：给 C 热路径用的访问器（一条 load + ret，无消息派发）
__attribute__((visibility("hidden"))) BOOL CalenorPerfLogIsOn(void) { return gCalenorPerfLogOn; }

// 修复轮：自检读取——日志链路是否开启 / 累计落盘窗口次数
BOOL CalenorPerfLogActive(void) { return gCalenorPerfLogOn; }
NSUInteger CalenorPerfLogFlushCount(void) { return (NSUInteger)atomic_load(&gFlushCount); }

static const char *CalenorPerfModuleName(CalenorPerfModule module) {
    static const char *names[CalenorPerfModuleCount] = {
        "panel", "lyr2", "hud", "island", "glass", "cover", "cache", "input", "rotation", "push", "kvo"
    };
    return names[(module >= 0 && module < CalenorPerfModuleCount) ? (int)module : 0];
}

void CalenorPerfScopeEnter(CalenorPerfModule module, const char *name) {
    if (gDiagAllOff || !gCalenorPerfLogOn || !name) return;
    for (int i = 0; i < CalenorPerfActiveCount; ++i) {
        if (!gActiveScopes[i].active) {
            gActiveScopes[i].active = YES;
            gActiveScopes[i].machTs = CalenorPerfNowMach();
            gActiveScopes[i].name = name;
            gActiveScopes[i].module = module;
            break;
        }
    }
}

void CalenorPerfScopeExit(CalenorPerfModule module, const char *name) {
    if (gDiagAllOff || !gCalenorPerfLogOn || !name) return;
    uint64_t end = CalenorPerfNowMach();
    for (int i = CalenorPerfActiveCount - 1; i >= 0; --i) {
        if (gActiveScopes[i].active && gActiveScopes[i].module == module && gActiveScopes[i].name == name) {
            gActiveScopes[i].active = NO;
            double ms = CalenorPerfMachMs(gActiveScopes[i].machTs, end);
            struct CalenorScopeStat *s = &gScopeStats[(int)module];
            s->count++;
            s->sumMs += ms;
            if (ms > s->maxMs) s->maxMs = ms;
            s->ring[s->ringIdx % CalenorPerfRingCount] = ms;
            s->ringIdx++;
            break;
        }
    }
}

void CalenorPerfRecordCacheEvent(BOOL hit, const char *source) {
    (void)source; // r8.1 预留按来源拆分；当前先汇总 hit/miss，避免热路径字符串分配。
    if (gDiagAllOff || !gCalenorPerfLogOn) return;
    if (hit) atomic_fetch_add(&gCacheHit, 1); else atomic_fetch_add(&gCacheMiss, 1);
}

void CalenorPerfRecordImageDecodeBytes(double bytes) {
    if (gDiagAllOff || !gCalenorPerfLogOn || bytes <= 0) return;
    long long addBytes = llround(bytes);
    atomic_fetch_add(&gImageDecodes, 1);
    atomic_fetch_add(&gImageDecodeBytes, addBytes);
}

void CalenorPerfRecordPoolDrain(void) { if (!gDiagAllOff && gCalenorPerfLogOn) atomic_fetch_add(&gPoolDrains, 1); }
void CalenorPerfRecordLayerWrite(const char *name) { (void)name; if (!gDiagAllOff && gCalenorPerfLogOn) atomic_fetch_add(&gLayerWrites, 1); }
void CalenorPerfRecordShadow(const char *name) { (void)name; if (!gDiagAllOff && gCalenorPerfLogOn) atomic_fetch_add(&gShadowWrites, 1); }
void CalenorPerfRecordRasterize(const char *name) { (void)name; if (!gDiagAllOff && gCalenorPerfLogOn) atomic_fetch_add(&gRasterWrites, 1); }
void CalenorPerfRecordDisplayLink(const char *name) { (void)name; if (!gDiagAllOff && gCalenorPerfLogOn) atomic_fetch_add(&gDisplayLinkTicks, 1); }
void CalenorPerfRecordCacheEviction(void) { if (!gDiagAllOff && gCalenorPerfLogOn) atomic_fetch_add(&gCacheEvict, 1); }
void CalenorPerfNoteEnvironment(const char *state, const char *sourceStatus) {
    if (gDiagAllOff || !gCalenorPerfLogOn) return;
    NSString *line = [NSString stringWithFormat:@"ENV state=%s source=%s", state ?: "unknown", sourceStatus ?: "unverified"];
    [[CalenorPerfLog shared] enqueueLine:line];
}

// ===== R32 面板自采样 C 桩：关闭时只读静态 BOOL 早退，不碰账本/栈/计时器 =====

// PanelPerf4：环形流水写入（零分配；记录关时早退）。与旧账本 gPanelOn 解耦，常开。
static void panelRingPush(int tag, int kind) {
    if (gDiagAllOff || !gPanelRecordOn) return;
    uint64_t head = gPanelRingHead;
    struct CalenorPanelEvent *e = &gPanelRing[head % (uint64_t)CalenorPanelRingCap];
    e->machTs = CalenorPerfNowMach();
    e->tag = tag;
    e->kind = (int8_t)kind;
    gPanelRingHead = head + 1;
    if (gPanelRingCount < CalenorPanelRingCap) gPanelRingCount++;
    gRingDirty = YES;
}

// 环内事件按时间旧→新拷出（快照时刻调用，不进热路径）。返回拷出条数。
static int panelRingSnapshot(struct CalenorPanelEvent *out, int cap) {
    int n = MIN(gPanelRingCount, cap);
    if (n <= 0) return 0;
    uint64_t oldest = gPanelRingHead - (uint64_t)gPanelRingCount;
    for (int i = 0; i < n; ++i) out[i] = gPanelRing[(oldest + (uint64_t)i) % (uint64_t)CalenorPanelRingCap];
    return n;
}

// ---- P0-3 心跳看门狗实现（看门狗线程只读主线程计数器与环形流水，不写任何游戏/UI 状态）----

void CalenorPerfHeartbeatBeat(void) {
    if (gDiagAllOff || !gPanelRecordOn) return; // 关记录：静态 BOOL 读 + ret，零原子操作之外的开销
    if (gMainThreadPort == MACH_PORT_NULL) gMainThreadPort = mach_thread_self(); // 主线程首拍留存端口
    atomic_fetch_add_explicit(&gWatchHeartbeat, 1, memory_order_relaxed);
}

static const struct CalenorPanelEvent *panelRingLatestEvent(void) {
    if (gPanelRingCount == 0) return NULL;
    return &gPanelRing[(gPanelRingHead - 1) % (uint64_t)CalenorPanelRingCap];
}

static NSString *panelEventLabel(const struct CalenorPanelEvent *e);
static NSString *panelStallLabel(int32_t tag, int32_t kind);

// 读主线程寄存器：瞬时 suspend → get_state → 无条件 resume（finally 语义）；失败不残留挂起。
static void watchCaptureRegs(uint64_t *pc, uint64_t *lr, uint64_t *fp, uint64_t *sp) {
    *pc = *lr = *fp = *sp = 0;
    if (gMainThreadPort == MACH_PORT_NULL) return;
    arm_thread_state64_t state;
    mach_msg_type_number_t cnt = ARM_THREAD_STATE64_COUNT;
    thread_suspend(gMainThreadPort);
    kern_return_t kr = thread_get_state(gMainThreadPort, ARM_THREAD_STATE64, (thread_state_t)&state, &cnt);
    thread_resume(gMainThreadPort);
    if (kr != KERN_SUCCESS) return;
    *pc = (uint64_t)__darwin_arm_thread_state64_get_pc(state);
    *lr = (uint64_t)__darwin_arm_thread_state64_get_lr(state);
    *fp = (uint64_t)__darwin_arm_thread_state64_get_fp(state);
    *sp = (uint64_t)__darwin_arm_thread_state64_get_sp(state);
}

static NSString *watchSymAddr(uint64_t addr) {
    if (addr == 0) return @"-";
    Dl_info info;
    memset(&info, 0, sizeof(info));
    if (dladdr((void *)(uintptr_t)addr, &info)) {
        // R34：没有符号名时也输出所在镜像 + 镜像内偏移，避免日志只剩裸地址/<redacted>。
        NSString *mod = info.dli_fname ? [[NSString stringWithUTF8String:info.dli_fname] lastPathComponent] : @"?";
        uintptr_t off = info.dli_fbase ? (uintptr_t)addr - (uintptr_t)info.dli_fbase : 0;
        if (info.dli_sname)
            return [NSString stringWithFormat:@"0x%llx %@+%s(off=0x%lx)", (unsigned long long)addr, mod, info.dli_sname, (unsigned long)off];
        return [NSString stringWithFormat:@"0x%llx %@+0x%lx", (unsigned long long)addr, mod, (unsigned long)off];
    }
    return [NSString stringWithFormat:@"0x%llx", (unsigned long long)addr];
}

// 死停分栏：PC/LR 落在 runloop/锁等待符号 → 等待类；其余按计算类（如 _platform_memcmp）。
// 只做符号名前缀/子串匹配，不分配对象；无符号地址一律归计算类。
static BOOL stallIsWaiting(uint64_t pc, uint64_t lr) {
    static const char *kWaitSyms[] = {
        "mach_msg2_trap", "mach_msg2_internal", "mach_msg", "kevent", "kevent_id",
        "__psynch", "semaphore", "pthread_", "wait4", "select", "poll", "__workq"
    };
    const char *names[2] = { NULL, NULL };
    Dl_info ip, il;
    if (dladdr((void *)(uintptr_t)pc, &ip) && ip.dli_sname) names[0] = ip.dli_sname;
    if (dladdr((void *)(uintptr_t)lr, &il) && il.dli_sname) names[1] = il.dli_sname;
    for (int s = 0; s < 2; ++s) {
        if (!names[s]) continue;
        for (size_t k = 0; k < sizeof(kWaitSyms) / sizeof(kWaitSyms[0]); ++k) {
            if (strstr(names[s], kWaitSyms[k])) return YES;
        }
    }
    return NO;
}

// 死停分栏渲染：按已排好序的下标数组输出一档（等待/计算），各取 Top5。
static void panelAppendStallSection(NSMutableString *out, const int *idx, int c, NSString *title) {
    [out appendFormat:@"%@\n", title];
    if (c <= 0) { [out appendString:@"  （无）\n"]; return; }
    for (int k = 0; k < MIN(c, 5); ++k) {
        const struct CalenorPanelStall *st = &gStalls[idx[k]];
        double ms = CalenorPerfMachMs(st->startMach, st->endMach);
        [out appendFormat:@"  %d. 停滞 %7.1f ms　[%@] → [%@]\n", k + 1, ms,
            panelStallLabel(st->beforeTag, st->beforeKind), panelStallLabel(st->afterTag, st->afterKind)];
        if (st->pc != 0) [out appendFormat:@"        PC %@\n        LR %@\n",
            watchSymAddr(st->pc), watchSymAddr(st->lr)];
    }
}

static void watchRecordStall(uint64_t start, uint64_t end,
                             int32_t beforeTag, int32_t afterTag,
                             int8_t beforeKind, int8_t afterKind,
                             uint64_t pc, uint64_t lr, uint64_t fp, uint64_t sp) {
    // 固定 Top8 槽位：满员时替换时长最短一条（纯标量比较，无堆分配）。
    int slot;
    if (gStallCount < CalenorPanelStallCap) {
        slot = gStallCount++;
    } else {
        slot = 0;
        double minMs = CalenorPerfMachMs(gStalls[0].startMach, gStalls[0].endMach);
        for (int i = 1; i < CalenorPanelStallCap; ++i) {
            double m = CalenorPerfMachMs(gStalls[i].startMach, gStalls[i].endMach);
            if (m < minMs) { minMs = m; slot = i; }
        }
    }
    gStalls[slot].startMach = start;
    gStalls[slot].endMach = end;
    gStalls[slot].beforeTag = beforeTag;
    gStalls[slot].afterTag = afterTag;
    gStalls[slot].beforeKind = beforeKind;
    gStalls[slot].afterKind = afterKind;
    gStalls[slot].pc = pc; gStalls[slot].lr = lr; gStalls[slot].fp = fp; gStalls[slot].sp = sp;
}

// ≥300ms 死停自动落盘：时长 + PC/LR/FP/SP 符号化 + 停滞前后最近 200 事件；用户零操作。
static void watchWriteStallReport(const struct CalenorPanelStall *st) {
    NSString *dir = [CalenorConfig logsDirectory];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL];
    NSString *p = [dir stringByAppendingPathComponent:
        [NSString stringWithFormat:@"calenor_stall_%0.f.txt", [[NSDate date] timeIntervalSince1970]]];
    struct CalenorPanelEvent ev[200];
    int n = panelRingSnapshot(ev, 200);
    NSMutableString *out = [NSMutableString stringWithCapacity:2048];
    [out appendFormat:@"主线程死停报告（看门狗自动生成） %@\n", CalenorPerfStamp()];
    [out appendFormat:@"停滞时长：%.1f ms\n", CalenorPerfMachMs(st->startMach, st->endMach)];
    [out appendFormat:@"PC %@\nLR %@\nFP %@\nSP %@\n",
        watchSymAddr(st->pc), watchSymAddr(st->lr), watchSymAddr(st->fp), watchSymAddr(st->sp)];
    [out appendFormat:@"死停前 [%@]  恢复后 [%@]\n\n",
        panelStallLabel(st->beforeTag, st->beforeKind), panelStallLabel(st->afterTag, st->afterKind)];
    [out appendString:@"— 停滞前后事件（最近 200）—\n"];
    uint64_t base = n > 0 ? ev[0].machTs : 0;
    for (int i = 0; i < n; ++i)
        [out appendFormat:@"%9.1f ms  %@\n", CalenorPerfMachMs(base, ev[i].machTs), panelEventLabel(&ev[i])];
    [out writeToFile:p atomically:YES encoding:NSUTF8StringEncoding error:NULL];
}

static void watchPoll(void) {
    if (gDiagAllOff || !gPanelRecordOn) return;
    uint32_t hb = atomic_load_explicit(&gWatchHeartbeat, memory_order_relaxed);
    uint64_t now = CalenorPerfNowMach();
    if (hb == gWatchLastHb) {
        if (!gWatchStalled) {
            // 候选停滞起点：到阈值是否成立留待恢复时按总时长判定，中途不重复落盘。
            gWatchStallStart = now;
            gWatchOnsetHead = gPanelRingHead;
            const struct CalenorPanelEvent *last = panelRingLatestEvent();
            gWatchBeforeTag = last ? last->tag : -1;
            gWatchBeforeKind = last ? last->kind : -1;
            watchCaptureRegs(&gWatchPc, &gWatchLr, &gWatchFp, &gWatchSp);
            gWatchStalled = YES;
        }
    } else {
        if (gWatchStalled) {
            double dur = CalenorPerfMachMs(gWatchStallStart, now);
            if (dur >= CalenorWatchStallMs) {
                // 恢复后第一条新打点：从停滞起点对应的环位向后找首个新事件。
                int32_t afterTag = -1, afterKind = -1;
                for (uint64_t h = gWatchOnsetHead; h < gPanelRingHead; ++h) {
                    const struct CalenorPanelEvent *e = &gPanelRing[h % (uint64_t)CalenorPanelRingCap];
                    afterTag = e->tag; afterKind = e->kind;
                    break;
                }
                struct CalenorPanelStall st;
                st.startMach = gWatchStallStart; st.endMach = now;
                st.beforeTag = gWatchBeforeTag; st.afterTag = afterTag;
                st.beforeKind = (int8_t)gWatchBeforeKind; st.afterKind = (int8_t)afterKind;
                st.pc = gWatchPc; st.lr = gWatchLr; st.fp = gWatchFp; st.sp = gWatchSp;
                watchRecordStall(st.startMach, st.endMach, st.beforeTag, st.afterTag,
                                 st.beforeKind, st.afterKind, st.pc, st.lr, st.fp, st.sp);
                if (dur >= 300.0) watchWriteStallReport(&st); // 重大死停自动落盘，冻死强杀前留证
            }
            gWatchStalled = NO;
            gWatchStallStart = 0;
            gWatchBeforeTag = -1;
            gWatchBeforeKind = -1;
            gWatchPc = gWatchLr = gWatchFp = gWatchSp = 0;
        }
        gWatchLastHb = hb;
    }
}

static void watchArm(void) {
    if (gWatchTimer || gDiagAllOff || !gPanelRecordOn) return;
    gWatchTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                         dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0));
    dispatch_source_set_timer(gWatchTimer,
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)CalenorWatchPollUs * 1000),
        (uint64_t)CalenorWatchPollUs * 1000, (uint64_t)CalenorWatchPollUs * 500);
    dispatch_source_set_event_handler(gWatchTimer, ^{ watchPoll(); });
    dispatch_resume(gWatchTimer);
}

static void watchDisarm(void) {
    if (gWatchTimer) { dispatch_source_cancel(gWatchTimer); gWatchTimer = NULL; }
    gWatchStalled = NO; gWatchStallStart = 0; gWatchBeforeTag = -1; gWatchBeforeKind = -1;
    gWatchPc = gWatchLr = gWatchFp = gWatchSp = 0;
}

// ---- DeepDiag：子系统预算 / 帧直方图 / 触摸链路 / 滚动专项 / 通用计数（关记录静态 BOOL 早退）----

void CalenorPerfSubsysBegin(CalenorPerfSubsys subsys) {
    if (gDiagAllOff || !gPanelRecordOn || subsys < 0 || subsys >= CalenorPerfSubsysCount) return;
    gSubsysActive[subsys] = CalenorPerfNowMach();
}

void CalenorPerfSubsysEnd(CalenorPerfSubsys subsys) {
    if (gDiagAllOff || !gPanelRecordOn || subsys < 0 || subsys >= CalenorPerfSubsysCount) return;
    uint64_t start = gSubsysActive[subsys];
    if (start == 0) return;
    gSubsysActive[subsys] = 0;
    uint64_t us = CalenorPerfMachUs(start, CalenorPerfNowMach());
    gSubsys[subsys].count++;
    gSubsys[subsys].sumUs += us;
    if (us > gSubsys[subsys].maxUs) gSubsys[subsys].maxUs = us;
}

void CalenorPerfFrameMs(double ms) {
    if (gDiagAllOff || !gPanelRecordOn) return;
    int b = (ms < 8.3) ? 0 : (ms < 16.6) ? 1 : (ms < 33.0) ? 2 : (ms < 100.0) ? 3 : 4;
    gFrameBuckets[b]++;
    gFrameTotal++;
    if (gPanelOpenDepth > 0) {
        gPanelFramesWindow++;
        gPanelFrameSumWindow += ms;
        if (ms > gPanelFrameMaxWindow) gPanelFrameMaxWindow = ms;
        if (ms > 16.6) gPanelDropsWindow++;
    }
}

void CalenorPerfUiAction(const char *name, int linkPaused, int sigChanged) {
    if (gDiagAllOff || !gPanelRecordOn) return;
    const char *safeName = name ? name : "tap";
    struct CalenorUiTrace *e = &gUiTrace[gUiTraceHead % (uint64_t)CalenorUiTraceCap];
    memset(e, 0, sizeof(*e));
    snprintf(e->name, sizeof(e->name), "%s", safeName);
    e->actionMach = CalenorPerfNowMach();
    e->linkPaused = linkPaused ? 1 : 0;
    e->sigChanged = sigChanged ? 1 : 0;
    e->latencyMs = -1.0;
    gUiTraceHead++;
    if (gUiTraceCount < CalenorUiTraceCap) gUiTraceCount++;
    // 最近动作上下文：固定 8 槽环形写入，页面/选项 key 完整保留到 96 字节，零 ObjC 分配。
    struct CalenorUiRecentCtx *rc = &gUiRecentCtx[gUiRecentHead % (uint64_t)CalenorUiRecentCap];
    memset(rc, 0, sizeof(*rc));
    snprintf(rc->name, sizeof(rc->name), "%s", safeName);
    rc->actionMach = e->actionMach;
    rc->latencyMs = -1.0;
    rc->sigChanged = (uint8_t)e->sigChanged;
    rc->linkPaused = (uint8_t)e->linkPaused;
    gUiRecentHead++;
    if (gUiRecentCount < CalenorUiRecentCap) gUiRecentCount++;
    gUiActionCount++;
    if (!sigChanged) gUiMissSigCount++;
}

void CalenorPerfUiPaintNow(int forced) {
    if (gDiagAllOff || !gPanelRecordOn) return;
    uint64_t now = CalenorPerfNowMach();
    for (int k = 0; k < MIN(gUiTraceCount, CalenorUiTraceCap); k++) {
        int idx = (int)((gUiTraceHead - 1 - (uint64_t)k + (uint64_t)(CalenorUiTraceCap * 2)) % (uint64_t)CalenorUiTraceCap);
        struct CalenorUiTrace *e = &gUiTrace[idx];
        if (e->painted) continue;
        if (CalenorPerfMachMs(e->actionMach, now) > 2000.0) break;
        double ms = CalenorPerfMachMs(e->actionMach, now);
        e->painted = 1;
        e->paintMach = now;
        e->latencyMs = ms;
        // R34：forced 语义 = 旧签名没变、靠旧逻辑本来不会重绘（漏刷）；已由调用方按 sigChanged 计算。
        (void)forced;
        e->forced = e->sigChanged ? 0 : 1;
        if (e->forced) gUiForcedCount++;
        gUiPaintedCount++;
        gUiLatSumMs += ms;
        if (ms > gUiLatMaxMs) gUiLatMaxMs = ms;
        if (ms > 100.0) gUiSlowCount++;
        // 同步「最近动作上下文」同序号槽位（两环均在 UiAction 同序推进，按动作序号对齐）
        uint64_t seq = gUiTraceHead - 1 - (uint64_t)k;
        if (gUiRecentCount > 0) {
            struct CalenorUiRecentCtx *rc = &gUiRecentCtx[seq % (uint64_t)CalenorUiRecentCap];
            if (rc->actionMach == e->actionMach) {
                rc->painted = 1;
                rc->forced = (uint8_t)e->forced;
                rc->sigChanged = (uint8_t)e->sigChanged;
                rc->latencyMs = ms;
            }
        }
        break;
    }
}

void CalenorPerfVolumeDragBegin(void) {
    if (gDiagAllOff) return;
    if (!gVolDrag.active) { gVolDrag.active = 1; gVolDrag.sessions++; }
    gVolDrag.frames = 0; gVolDrag.frameSumMs = 0.0; gVolDrag.frameMaxMs = 0.0;
    gVolDrag.audioWrites = 0; gVolDrag.audioSumMs = 0.0; gVolDrag.audioMaxMs = 0.0;
}
void CalenorPerfVolumeDragEnd(void) {
    if (gDiagAllOff) return;
    gVolDrag.active = 0;
}
void CalenorPerfVolumeDragFrame(double frameMs, float uiVol, float engVol) {
    if (gDiagAllOff || !gVolDrag.active) return;
    if (!isfinite(frameMs) || frameMs < 0.0) frameMs = 0.0;
    gVolDrag.frames++;
    gVolDrag.frameSumMs += frameMs;
    if (frameMs > gVolDrag.frameMaxMs) gVolDrag.frameMaxMs = frameMs;
    gVolDrag.lastUiVol = uiVol; gVolDrag.lastEngVol = engVol;
}
void CalenorPerfVolumeAudioWrite(double ms) {
    if (gDiagAllOff) return;
    if (!isfinite(ms) || ms < 0.0) ms = 0.0;
    gVolDrag.audioWrites++;
    gVolDrag.audioSumMs += ms;
    if (ms > gVolDrag.audioMaxMs) gVolDrag.audioMaxMs = ms;
}
void CalenorPerfDrawPass(int pass, double ms) {
    if (gDiagAllOff || !gPanelRecordOn || pass < 1 || pass > 2) return;
    struct CalenorDrawPassStat *st = &gDrawPassStat[pass - 1];
    st->count++;
    st->sumMs += ms;
    if (ms > st->maxMs) st->maxMs = ms;
    if (ms > 16.6) st->over16++;
    if (ms > 33.0) st->over33++;
}

void CalenorPerfTouchStage(int stage) {
    if (gDiagAllOff || !gPanelRecordOn || stage < 0 || stage >= 7) return;
    gTouchStageTs[stage] = CalenorPerfNowMach();
}

void CalenorPerfScrollCellNew(void) { if (!gDiagAllOff && gPanelRecordOn) atomic_fetch_add(&gScrollNew, 1); }
void CalenorPerfScrollCellReuse(void) { if (!gDiagAllOff && gPanelRecordOn) atomic_fetch_add(&gScrollReuse, 1); }

void CalenorPerfScrollFrameMs(double ms) {
    if (gDiagAllOff || !gPanelRecordOn) return;
    long long us = (long long)(ms * 1000.0);
    for (;;) {
        long long cur = atomic_load(&gScrollMaxFrameUs);
        if (us <= cur || atomic_compare_exchange_strong(&gScrollMaxFrameUs, &cur, us)) break;
    }
}

void CalenorPerfNoteFishhook(void) { if (!gDiagAllOff && gPanelRecordOn) atomic_fetch_add(&gCountFishhook, 1); }
void CalenorPerfNoteOutline(void) { if (!gDiagAllOff && gPanelRecordOn) atomic_fetch_add(&gCountOutline, 1); }
void CalenorPerfNoteGlassCooldown(void) { if (!gDiagAllOff && gPanelRecordOn) atomic_fetch_add(&gCountGlassCooldown, 1); }
void CalenorPerfNoteGlassGiveup(void) { if (!gDiagAllOff && gPanelRecordOn) atomic_fetch_add(&gCountGlassGiveup, 1); }
void CalenorPerfNoteGlassHealthFail(void) { if (!gDiagAllOff && gPanelRecordOn) atomic_fetch_add(&gCountGlassHealthFail, 1); }

// ---- R66 深度账单实现（主线程写、主线程读快照；关闭/全关时 early-return） ----
static const char *CalenorGlassPhaseName(int ph) {
    static const char *n[CalenorGlassPhaseCount] = {
        "signature", "effectLookup", "effectAssign", "layers", "chrome",
        "liquidFinish", "health", "offPath", "dangoSync", "launchCreate"
    };
    return (ph >= 0 && ph < CalenorGlassPhaseCount) ? n[ph] : "?";
}
static const char *CalenorGlassMatName(int m) {
    static const char *n[CalenorGlassMatCount] = {
        "Standard", "Sidebar", "Selection", "Bar", "SettingsBlock", "DangoSlot", "Launch", "Other"
    };
    return (m >= 0 && m < CalenorGlassMatCount) ? n[m] : "Other";
}
static const char *CalenorGlassKindName(int k) {
    return k == CalenorGlassNative ? "nativeClear" : (k == CalenorGlassBlurFallback ? "blurFallback" : "off");
}
static const char *CalenorAreaName(int a) {
    static const char *n[CalenorPerfAreaCount] = {
        "consolePage", "consoleChrome", "consoleSync", "menuShow", "menuCard", "menuVisual",
        "musicShow", "musicTab", "dangoGlassSync", "hudOverlay", "launchReveal",
        "charts.buildPage", "charts.textLayout", "coverDecode.all", "charts.glass", "grid.text", "UIKit.draw"
    };
    return (a >= 0 && a < CalenorPerfAreaCount) ? n[a] : "?";
}
void CalenorPerfGlassRecord(int phase, int material, int kind, double ms, double w, double h) {
    if (gDiagAllOff) return;
    if (!gPanelRecordOn && !gCalenorPerfLogOn) return;
    if (ms < 0 || !isfinite(ms)) ms = 0;
    if (phase < 0 || phase >= CalenorGlassPhaseCount) phase = 0;
    if (material < 0 || material >= CalenorGlassMatCount) material = CalenorGlassMatCount - 1;
    if (kind < 0 || kind > 2) kind = 2;
    struct CalenorGlassPhaseStat *st = &gGlassPhase[phase][material];
    st->count++;
    st->sumMs += ms;
    if (ms > st->maxMs) st->maxMs = ms;
    if (phase == CalenorGlassPhaseEffectAssign) gGlassApplyTotal++;
    // 保留最慢的 12 条事件（同相/同材质/同尺寸聚合感不需要，直接列最慢）
    if (gGlassTopCount < CalenorGlassTopCount || ms > gGlassTop[gGlassTopCount - 1].ms) {
        int pos = (gGlassTopCount < CalenorGlassTopCount) ? gGlassTopCount++ : (CalenorGlassTopCount - 1);
        gGlassTop[pos] = (struct CalenorGlassTop){ ms, phase, material, kind, (float)w, (float)h };
        while (pos > 0 && gGlassTop[pos].ms > gGlassTop[pos - 1].ms) {
            struct CalenorGlassTop tmp = gGlassTop[pos]; gGlassTop[pos] = gGlassTop[pos - 1]; gGlassTop[pos - 1] = tmp;
            pos--;
        }
    }
}
void CalenorPerfGlassSurface(int material, int kind, double areaPt2, int layers) {
    if (gDiagAllOff) return;
    if (!gPanelRecordOn && !gCalenorPerfLogOn) return;
    if (material < 0 || material >= CalenorGlassMatCount) material = CalenorGlassMatCount - 1;
    if (kind < 0 || kind > 2) kind = 2;
    if (!(areaPt2 > 0) || !isfinite(areaPt2)) areaPt2 = 0;
    if (layers < 0) layers = 0;
    struct CalenorGlassSurfaceStat *ss = &gGlassSurface[material][kind];
    ss->count++; ss->areaPt2 += areaPt2; ss->layers += (uint64_t)layers;
    if (kind == CalenorGlassNative) gGlassNativeCount++;
    else if (kind == CalenorGlassBlurFallback) gGlassBlurCount++;
    else gGlassOffCount++;
}
static os_log_t CalenorPerfSignpostLog(void) {
    static os_log_t log; static dispatch_once_t once;
    dispatch_once(&once, ^{ log = os_log_create("calenor.perf", "page"); });
    return log;
}
void CalenorPerfAreaRecord(int area, const char *label, double ms) {
    if (gDiagAllOff) return;
    os_signpost_event_emit(CalenorPerfSignpostLog(), OS_SIGNPOST_ID_EXCLUSIVE, "area",
                           "area=%{public}d label=%{public}s ms=%.2f", area, label ? label : "?", ms);
    if (!gPanelRecordOn && !gCalenorPerfLogOn) return;
    if (ms < 0 || !isfinite(ms)) ms = 0;
    if (area < 0 || area >= CalenorPerfAreaCount) area = CalenorPerfAreaCount - 1;
    struct CalenorAreaStat *st = &gAreaStat[area];
    st->count++; st->sumMs += ms;
    if (ms > st->maxMs) st->maxMs = ms;
    if (gAreaTopCount < CalenorAreaTopCount || ms > gAreaTop[gAreaTopCount - 1].ms) {
        int pos = (gAreaTopCount < CalenorAreaTopCount) ? gAreaTopCount++ : (CalenorAreaTopCount - 1);
        struct CalenorAreaTop e; e.ms = ms; e.area = area;
        snprintf(e.label, sizeof(e.label), "%s", label ? label : "?");
        gAreaTop[pos] = e;
        while (pos > 0 && gAreaTop[pos].ms > gAreaTop[pos - 1].ms) {
            struct CalenorAreaTop tmp = gAreaTop[pos]; gAreaTop[pos] = gAreaTop[pos - 1]; gAreaTop[pos - 1] = tmp;
            pos--;
        }
    }
}
void CalenorPerfPanelVisible(int area, BOOL visible) {
    (void)area;
    if (gDiagAllOff) return;
    if (visible) {
        if (gPanelOpenDepth == 0) { gPanelOpenStart = CACurrentMediaTime(); gPanelOpens++; }
        gPanelOpenDepth++;
    } else {
        if (gPanelOpenDepth > 0) gPanelOpenDepth--;
        if (gPanelOpenDepth == 0 && gPanelOpenStart > 0.0) {
            gPanelOpenSec += CACurrentMediaTime() - gPanelOpenStart;
            gPanelOpenStart = 0.0;
        }
    }
}

// 环形流水 5s 增量落盘：仅在有新事件时写；旧文件轮转 .prev，冻死被强杀前最后 5s 事件仍在磁盘。
static void liveFlush(void) {
    if (gDiagAllOff || !gPanelRecordOn || !gRingDirty) return;
    struct CalenorPanelEvent ev[CalenorPanelRingCap];
    int n = panelRingSnapshot(ev, CalenorPanelRingCap);
    NSMutableString *out = [NSMutableString stringWithCapacity:2048];
    [out appendFormat:@"面板事件流水（实时增量） %@\n事件数：%d\n", CalenorPerfStamp(), n];
    uint64_t base = n > 0 ? ev[0].machTs : 0;
    for (int i = 0; i < n; ++i)
        [out appendFormat:@"%9.1f ms  %@\n", CalenorPerfMachMs(base, ev[i].machTs), panelEventLabel(&ev[i])];
    NSString *dir = [CalenorConfig logsDirectory];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL];
    NSString *live = [dir stringByAppendingPathComponent:@"calenor_panel_perf_live.txt"];
    NSString *prev = [live stringByAppendingString:@".prev"];
    NSFileManager *fm = [NSFileManager defaultManager];
    if ([fm fileExistsAtPath:live]) {
        [fm removeItemAtPath:prev error:NULL];
        [fm copyItemAtPath:live toPath:prev error:NULL];
    }
    [out writeToFile:live atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    gRingDirty = NO;
}

static void liveFlushArm(void) {
    if (gLiveFlushTimer || gDiagAllOff || !gPanelRecordOn) return;
    gLiveFlushTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                             dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0));
    dispatch_source_set_timer(gLiveFlushTimer, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC),
                              5 * NSEC_PER_SEC, NSEC_PER_SEC);
    dispatch_source_set_event_handler(gLiveFlushTimer, ^{ liveFlush(); });
    dispatch_resume(gLiveFlushTimer);
}

// 相邻打点事件的时间差（停顿间隙）。纯函数：ev 已按时间排序；结果按间隙降序，取前 outCap 条。
struct CalenorPanelGap { int aIdx; int bIdx; double ms; };
static int panelRingGaps(const struct CalenorPanelEvent *ev, int n, struct CalenorPanelGap *out, int outCap) {
    if (n < 2) return 0;
    int m = n - 1;
    struct CalenorPanelGap all[m];
    for (int i = 0; i < m; ++i) {
        all[i].aIdx = i; all[i].bIdx = i + 1;
        all[i].ms = CalenorPerfMachMs(ev[i].machTs, ev[i + 1].machTs);
    }
    // 降序选择前 outCap（m 不大，简单选择排序）
    for (int k = 0; k < MIN(m, outCap); ++k) {
        int best = k;
        for (int j = k + 1; j < m; ++j) if (all[j].ms > all[best].ms) best = j;
        if (best != k) { struct CalenorPanelGap t = all[k]; all[k] = all[best]; all[best] = t; }
        out[k] = all[k];
    }
    return MIN(m, outCap);
}

static NSString *panelEventLabel(const struct CalenorPanelEvent *e) {
    const char *name = (e->tag < 0) ? "click" : CalenorPanelPerfTagName((CalenorPanelPerfTag)e->tag);
    NSString *mark = (e->kind == 0) ? @"→" : (e->kind == 1) ? @"←" : @"•";
    return [NSString stringWithFormat:@"%s%@", name, mark];
}

// 死停台账条目标签（纯快照时刻调用，不进热路径）
static NSString *panelStallLabel(int32_t tag, int32_t kind) {
    if (tag < 0) return @"（无打点）";
    const char *name = CalenorPanelPerfTagName((CalenorPanelPerfTag)tag);
    NSString *mark = (kind == 0) ? @"→" : (kind == 1) ? @"←" : @"•";
    return [NSString stringWithFormat:@"%s%@", name, mark];
}

void CalenorPanelPerfScopeEnter(CalenorPanelPerfTag tag) {
    panelRingPush((int)tag, 0); // 环形流水与旧账本解耦：常开先入环，旧账本仍按 gPanelOn 闸门
    if (!gPanelOn || tag < 0 || tag >= CalenorPanelPerfTagCount) return;
    for (int i = 0; i < 8; ++i) {
        if (!gPanelActive[i].active) {
            gPanelActive[i].active = YES;
            gPanelActive[i].tag = tag;
            gPanelActive[i].machTs = CalenorPerfNowMach();
            return;
        }
    }
}

void CalenorPanelPerfScopeExit(CalenorPanelPerfTag tag) {
    panelRingPush((int)tag, 1);
    if (!gPanelOn) return;
    uint64_t end = CalenorPerfNowMach();
    for (int i = 7; i >= 0; --i) {
        if (gPanelActive[i].active && gPanelActive[i].tag == tag) {
            gPanelActive[i].active = NO;
            struct CalenorPanelPerfStat *s = &gPanelStats[(int)tag];
            uint64_t us = CalenorPerfMachUs(gPanelActive[i].machTs, end);
            s->count++;
            s->sumUs += us;
            if (us > s->maxUs) s->maxUs = us;
            struct CalenorPanelPerfStat *a = &gPanelAccStats[(int)tag];
            a->count++;                      // 会话累计：每出栈 3 条标量运算，热路径仍是零分配
            a->sumUs += us;
            if (us > a->maxUs) a->maxUs = us;
            return;
        }
    }
}

static void CalenorPanelPerfArmIdle(void) {
    [gPanelIdleTimer invalidate];
    gPanelIdleTimer = [NSTimer scheduledTimerWithTimeInterval:0.5
                                                       target:[CalenorPerfLog shared]
                                                     selector:@selector(panelPerfStop)
                                                     userInfo:nil repeats:NO];
}

void CalenorPanelPerfActivityBegin(void) {
    if (gDiagAllOff) return; // 判决对照：诊断总闸关时不拉起自采样窗口/定时器
    panelRingPush(-1, 2); // PanelPerf4：点击/活动标记入环形流水
    if (!gPanelOn) {
        memset(gPanelStats, 0, sizeof(gPanelStats));
        memset(gPanelAccStats, 0, sizeof(gPanelAccStats));   // 新会话：会话累计归零
        for (int i = 0; i < 8; ++i) gPanelActive[i].active = NO;
        gPanelWindowStart = CFAbsoluteTimeGetCurrent();
        gPanelSessionStart = gPanelWindowStart;
        gPanelOn = YES;
        gPanelTickTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                            target:[CalenorPerfLog shared]
                                                          selector:@selector(panelPerfTick)
                                                          userInfo:nil repeats:YES];
    }
    CalenorPanelPerfArmIdle();
}

void CalenorPanelPerfActivityEnd(void) {
    if (!gPanelOn) return;
    CalenorPanelPerfArmIdle(); // 停滚/抬手后 0.5s 自动停；活动中重复 begin 只顺延闲时
}

static int CalenorPerfDoubleCmp(const void *a, const void *b) {    double x = *(const double *)a, y = *(const double *)b;
    return (x > y) - (x < y);
}

static double CalenorPerfP95(const struct CalenorScopeStat *s) {
    if (s->count <= 0) return 0;
    double vals[CalenorPerfRingCount];
    int n = MIN(s->count, CalenorPerfRingCount);
    for (int i = 0; i < n; ++i) vals[i] = s->ring[i % CalenorPerfRingCount];
    qsort(vals, (size_t)n, sizeof(double), CalenorPerfDoubleCmp);
    return vals[MIN(n - 1, (int)(n * 95 / 100))];
}

@interface CalenorPerfLog ()
@property (nonatomic, strong, nullable) CADisplayLink *link;
@property (nonatomic, strong, nullable) NSTimer *flushTimer;
@property (nonatomic, assign) CFTimeInterval lastFrameTs;
@property (nonatomic, assign) NSInteger framesInWindow;
@property (nonatomic, assign) NSInteger droppedFrames;      // 单窗口 >50ms 帧间隔数
@property (nonatomic, assign) NSInteger hangCount;           // 单窗口 >100ms 主线程 hang 次数
@property (nonatomic, assign) CFTimeInterval maxFrameGap;    // 单窗口最长帧间隔
// sendEvent 旁路耗时分桶（秒）
@property (nonatomic, assign) NSInteger sendN;
@property (nonatomic, assign) NSInteger sendB0; // <0.5ms
@property (nonatomic, assign) NSInteger sendB1; // 0.5~2ms
@property (nonatomic, assign) NSInteger sendB2; // 2~8ms
@property (nonatomic, assign) NSInteger sendB3; // >8ms（重事件）
@property (nonatomic, assign) double sendMax;
@property (nonatomic, assign) double sendSum;
// 连点合成提交
@property (nonatomic, assign) NSInteger clickN;
@property (nonatomic, assign) double clickSum;
@property (nonatomic, assign) double clickMax;
// 播放状态推送
@property (nonatomic, assign) NSInteger pushN;
// 内存增量
@property (nonatomic, assign) double lastFootprintMB;
// 慢段同名去重；主线程只保存静态 C 字符串指针，字符串格式化推迟到 logger 队列。
@property (nonatomic, assign) const char *lastSlowNamePtr;
@property (nonatomic, assign) CFTimeInterval lastSlowAt;
// r12：稳态掉帧捕捉（旧实现只统计"10s 平均 fps"与">50ms 帧间隔"，120→80 这种持续性掉帧
// 每帧只有 12.5ms，既不构成 50ms 掉帧、也拉不动 10s 平均，所以日志里完全看不见）
@property (nonatomic, assign) CFTimeInterval secStartTs;   // 当前 1 秒桶起点
@property (nonatomic, assign) NSInteger secFrames;         // 当前 1 秒桶帧数
@property (nonatomic, assign) double minSecFPS;            // 本窗口内最低瞬时 fps（1 秒桶）
@property (nonatomic, assign) NSInteger lowFpsSeconds;     // 本窗口内低于名义帧率 75% 的秒数
@property (nonatomic, assign) NSInteger nominalFPS;        // 名义刷新率（ProMotion=120）
@property (nonatomic, assign) CFRunLoopObserverRef hangObserver;
@property (nonatomic, assign) uint64_t lastRunloopMach;
@property (nonatomic, assign) BOOL hangObserverAdded;
@property (nonatomic, assign) BOOL autoDegraded;           // r12：自适应降级只做一次，避免反复开关
// r16/r9：事件行（SLOW/HANG/TOUCH/SCOPE）只在主线程快照原始值，行构造在 logger 队列完成。
// 旧实现每来一行就 open 判定 + write() 一次系统调用，而慢段恰恰出现在主线程最紧的时刻。
@property (nonatomic, strong, nullable) NSMutableArray *pendingLines;
@property (nonatomic, strong, nullable) dispatch_queue_t loggerQueue;
@end

@implementation CalenorPerfLog

+ (instancetype)shared {
    static CalenorPerfLog *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [[CalenorPerfLog alloc] init];
        // P0-3：主线程 runloop observer 每迭代递增心跳（handler 内静态 BOOL 早退）；
        // 观察者常驻，看门狗线程按记录开关启停。观察者只碰原子计数器，不写游戏/UI 状态。
        [self panelPerfRecordOn]; // 先落配置快照，供 watchArm 判断
        gWatchObserver = CFRunLoopObserverCreateWithHandler(kCFAllocatorDefault,
            kCFRunLoopAfterWaiting | kCFRunLoopBeforeWaiting, true, INT_MIN,
            ^(CFRunLoopObserverRef o, CFRunLoopActivity a) { (void)o; (void)a; CalenorPerfHeartbeatBeat(); });
        CFRunLoopAddObserver(CFRunLoopGetMain(), gWatchObserver, kCFRunLoopCommonModes);
        watchArm();
        liveFlushArm();
    });
    return s;
}

+ (void)setEnabled:(BOOL)on {
    CalenorPerfLog *s = [self shared];
    if (on && !s.link) {
        s.lastFrameTs = 0; s.framesInWindow = 0; s.droppedFrames = 0; s.hangCount = 0; s.maxFrameGap = 0;
        s.sendN = 0; s.sendB0 = 0; s.sendB1 = 0; s.sendB2 = 0; s.sendB3 = 0; s.sendMax = 0; s.sendSum = 0;
        s.clickN = 0; s.clickSum = 0; s.clickMax = 0; s.pushN = 0;
        s.minSecFPS = 0.0; s.lowFpsSeconds = 0; s.secFrames = 0; s.secStartTs = 0;
        s.nominalFPS = 0;
        s.lastFootprintMB = [s residentMemoryMB];
        s.link = [CADisplayLink displayLinkWithTarget:s selector:@selector(onPerfFrame:)];
        [s.link addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
        gCalenorPerfLogOn = YES; // r15：置位必须在 link 建好之后，避免半初始化状态被热路径看到
        [s installRunloopHangObserverIfNeeded];
        s.flushTimer = [NSTimer timerWithTimeInterval:10.0 target:s selector:@selector(flushWindow:) userInfo:nil repeats:YES];
        [[NSRunLoop mainRunLoop] addTimer:s.flushTimer forMode:NSRunLoopCommonModes];
        [s appendLine:@"perf log v3 start（10s 汇总 + scope/HANG/TOUCH 归因事件行）"];
        // r17：日志与触控诊断同生共死 —— 用户只开一个开关，就能拿到“延迟/断流/断触”的归因数字
        CalenorTouchDiagSetEnabled(YES);
    } else if (!on && s.link) {
        gCalenorPerfLogOn = NO; // r15：先落旗再 flush/teardown，热路径立即停止累加
        [s flushWindow:nil];
        [s uninstallRunloopHangObserver];
        [s.link invalidate]; s.link = nil;
        [s.flushTimer invalidate]; s.flushTimer = nil;
        [s appendLine:@"perf log stop"];
        CalenorTouchDiagSetEnabled(NO); // r17：先停诊断，避免关日志后仍留桩在触摸链路上
        [self resetLogFileHandle]; // r12：先复位 fd，再删文件，避免写进已 unlink 的 inode
        NSString *p = [self logFilePath];
        [[NSFileManager defaultManager] removeItemAtPath:p error:NULL];
        [[@"" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:p atomically:YES];
    }
}

+ (BOOL)isEnabled { return gCalenorPerfLogOn; } // r15：读静态旗，不再走单例

+ (NSString *)logFilePath {
    static NSString *p = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        p = [docs stringByAppendingPathComponent:@"yx_perf.log"];
    });
    return p;
}

- (void)onPerfFrame:(CADisplayLink *)link {
    CalenorPerfRecordDisplayLink("perf");
    CFTimeInterval now = link.timestamp;
    if (_nominalFPS <= 0) {
        // 名义刷新率：ProMotion 设备 120，其余 60。用 [UIScreen maximumFramesPerSecond] 取，不写死。
        _nominalFPS = (NSInteger)MAX(60.0, (double)[UIScreen mainScreen].maximumFramesPerSecond);
    }
    if (_secStartTs <= 0.0) { _secStartTs = now; _secFrames = 0; }
    _secFrames += 1;
    CFTimeInterval secLen = now - _secStartTs;
    if (secLen >= 1.0) {
        // r12：1 秒桶瞬时 fps —— 这是"120→100→80"这类持续性掉帧唯一的可观测口径
        double inst = (double)_secFrames / secLen;
        if (_minSecFPS <= 0.0 || inst < _minSecFPS) _minSecFPS = inst;
        if (inst < (double)_nominalFPS * 0.75) _lowFpsSeconds += 1;
        _secStartTs = now;
        _secFrames = 0;
    }
    if (_lastFrameTs > 0) {
        CFTimeInterval gap = now - _lastFrameTs;
        if (gap > _maxFrameGap) _maxFrameGap = gap;
        if (gap > 0.050) _droppedFrames += 1; // 50ms 以上记一次明显掉帧
        if (gap > 0.100) { // 主线程 HANG 独立事件行；主线程只快照原始值，队列内格式化
            _hangCount += 1;
            struct CalenorHangRaw raw;
            memset(&raw, 0, sizeof(raw));
            raw.gapMs = gap * 1000.0;
            raw.fx = [self fxRaw];
            [self fillHangScopes:&raw];
            NSData *rawData = [NSData dataWithBytes:&raw length:sizeof(raw)];
            [self enqueueBlock:^NSString *{
                const struct CalenorHangRaw *r = rawData.bytes;
                NSString *scopes = @"game/system";
                if (r->scopeCount > 0) {
                    NSMutableString *list = [NSMutableString string];
                    for (int i = 0; i < r->scopeCount; ++i) {
                        if (list.length) [list appendString:@","];
                        [list appendFormat:@"%s:%s", CalenorPerfModuleName((CalenorPerfModule)r->module[i]), r->name[i] ?: "?"];
                    }
                    scopes = list;
                }
                return [NSString stringWithFormat:@"HANG %.0fms fx snow=%d blur=%d menuSnow=%d perf=%d lyr2=%d lyr3=%d clicker=%d glass=%d scope=%@",
                        r->gapMs, r->fx.snow, r->fx.blur, r->fx.menuSnow, r->fx.perf, r->fx.lyr2, r->fx.lyr3, r->fx.clicker, r->fx.glass, scopes];
            }];
        }
    }
    _lastFrameTs = now;
    _framesInWindow += 1;
}

- (void)installRunloopHangObserverIfNeeded {
    if (_hangObserverAdded) return;
    __weak typeof(self) weakSelf = self;
    _hangObserver = CFRunLoopObserverCreateWithHandler(kCFAllocatorDefault,
        kCFRunLoopBeforeWaiting | kCFRunLoopAfterWaiting, true, 0,
        ^(CFRunLoopObserverRef observer, CFRunLoopActivity activity) {
            CalenorPerfLog *ss = weakSelf;
            if (!ss || !gCalenorPerfLogOn) return;
            uint64_t now = CalenorPerfNowMach();
            if (activity == kCFRunLoopAfterWaiting) {
                ss.lastRunloopMach = now;
            } else if (activity == kCFRunLoopBeforeWaiting && ss.lastRunloopMach != 0) {
                double gap = CalenorPerfMachMs(ss.lastRunloopMach, now);
                if (gap > 50.0) [ss recordRunloopGap:gap];
                ss.lastRunloopMach = 0;
            }
        });
    CFRunLoopAddObserver(CFRunLoopGetMain(), _hangObserver, kCFRunLoopCommonModes);
    _hangObserverAdded = YES;
}

- (void)uninstallRunloopHangObserver {
    if (_hangObserver) {
        CFRunLoopRemoveObserver(CFRunLoopGetMain(), _hangObserver, kCFRunLoopCommonModes);
        CFRelease(_hangObserver);
        _hangObserver = NULL;
    }
    _hangObserverAdded = NO;
}

- (void)recordRunloopGap:(double)gapMs {
    struct CalenorHangRaw raw;
    memset(&raw, 0, sizeof(raw));
    raw.gapMs = gapMs;
    [self fillHangScopes:&raw];
    NSData *rawData = [NSData dataWithBytes:&raw length:sizeof(raw)];
    [self enqueueBlock:^NSString *{
        const struct CalenorHangRaw *r = rawData.bytes;
        NSString *scopes = @"game/system";
        if (r->scopeCount > 0) {
            NSMutableString *list = [NSMutableString string];
            for (int i = 0; i < r->scopeCount; ++i) {
                if (list.length) [list appendString:@","];
                [list appendFormat:@"%s:%s", CalenorPerfModuleName((CalenorPerfModule)r->module[i]), r->name[i] ?: "?"];
            }
            scopes = list;
        }
        return [NSString stringWithFormat:@"HANG %.0fms RL scope=%@", r->gapMs, scopes];
    }];
}

- (void)flushWindow:(NSTimer *)t {
    if (t && t != _flushTimer) return;
    atomic_fetch_add(&gFlushCount, 1);
    uint64_t flushStart = CalenorPerfNowMach();
    double windowSec = 10.0;
    double fps = _framesInWindow / windowSec;
    double minFps = _minSecFPS > 0.0 ? _minSecFPS : fps;
    double mem = [self residentMemoryMB];
    double memDelta = _lastFootprintMB > 0 ? mem - _lastFootprintMB : 0;
    _lastFootprintMB = mem;

    double sendP95 = 0;
    if (_sendN > 0) {
        // 粗略 P95：从分桶累计近似（桶界 0.5/2/8ms）
        NSInteger idx95 = (NSInteger)(_sendN * 95 / 100) + 1;
        NSInteger acc = _sendB0;
        if (idx95 <= acc) sendP95 = 0.3;
        else if (idx95 <= acc + _sendB1) sendP95 = 1.2;
        else if (idx95 <= acc + _sendB1 + _sendB2) sendP95 = 4.5;
        else sendP95 = 12.0;
    }

    // r7：新增 win=（当前可见的插件窗数量）。用于验证“面板关闭后是否还有常驻透明层
    // 参与合成”——这是常驻负载与多指断触的关键判据之一。
    NSInteger visiblePluginWindows = 0;
    // r16：把可见插件窗的层级清单打进汇总行（win= 只有数量，看不出是哪些窗在占合成与 hit-test）
    NSMutableString *winList = [NSMutableString string];
    UIWindowScene *scene = CalenorActiveWindowScene();
    for (UIWindow *w in scene.windows) {
        if (!w.hidden && CalenorIsPluginWindow(w)) {
            visiblePluginWindows += 1;
            if (winList.length) [winList appendString:@","];
            [winList appendFormat:@"%ld", (long)w.windowLevel];
        }
    }

    NSString *fxSnapshot = [self.class fxSnapshot];
    NSString *winLevelList = winList.length ? [winList copy] : @"-";
    [self enqueueBlock:^NSString *{
        return [NSString stringWithFormat:
            @"PERF 10s: fps=%.1f minFPS=%.0f low=%ld/%ld drop=%ld hang=%ld maxGap=%.0fms | send n=%ld p95~%.1fms max=%.2fms >2ms=%ld | click n=%ld avg=%.2fms max=%.2fms | push=%ld/10s | mem=%.0fMB(%+.1f) | win=%ld (lv:%@) | fx%@",
            fps, minFps, (long)_lowFpsSeconds, (long)_nominalFPS,
            (long)_droppedFrames, (long)_hangCount, _maxFrameGap * 1000.0,
            (long)_sendN, sendP95, _sendMax * 1000.0, (long)_sendB2 + _sendB3,
            (long)_clickN, _clickN ? _clickSum / _clickN * 1000.0 : 0, _clickMax * 1000.0,
            (long)_pushN, mem, memDelta, (long)visiblePluginWindows,
            winLevelList, fxSnapshot];
    }];

    // R66：面板/玻璃运行账单（10s 窗口 + 累计），把“面板带来的开销”与游戏帧率放同一份运行日志
    {
        double pAvg = gPanelFramesWindow > 0 ? gPanelFrameSumWindow / (double)gPanelFramesWindow : 0.0;
        double pDropPct = gPanelFramesWindow > 0 ? gPanelDropsWindow * 100.0 / (double)gPanelFramesWindow : 0.0;
        double pOpen = gPanelOpenSec + ((gPanelOpenDepth > 0 && gPanelOpenStart > 0.0) ? (CACurrentMediaTime() - gPanelOpenStart) : 0.0);
        double ef = 0, ea = 0, ly = 0, ch = 0, fi = 0, he = 0, dg = 0, la = 0, of = 0, sg = 0;
        for (int m = 0; m < CalenorGlassMatCount; m++) {
            ef += gGlassPhase[CalenorGlassPhaseEffectLookup][m].sumMs;
            ea += gGlassPhase[CalenorGlassPhaseEffectAssign][m].sumMs;
            ly += gGlassPhase[CalenorGlassPhaseLayers][m].sumMs;
            ch += gGlassPhase[CalenorGlassPhaseChrome][m].sumMs;
            fi += gGlassPhase[CalenorGlassPhaseLiquidFinish][m].sumMs;
            he += gGlassPhase[CalenorGlassPhaseHealth][m].sumMs;
            dg += gGlassPhase[CalenorGlassPhaseDangoSync][m].sumMs;
            la += gGlassPhase[CalenorGlassPhaseLaunchCreate][m].sumMs;
            of += gGlassPhase[CalenorGlassPhaseOffPath][m].sumMs;
            sg += gGlassPhase[CalenorGlassPhaseSignature][m].sumMs;
        }
        double nativeArea = 0, blurArea = 0;
        for (int m = 0; m < CalenorGlassMatCount; m++) {
            nativeArea += gGlassSurface[m][CalenorGlassNative].areaPt2;
            blurArea += gGlassSurface[m][CalenorGlassBlurFallback].areaPt2;
        }
        double areaVal[CalenorPerfAreaCount];
        for (int a = 0; a < CalenorPerfAreaCount; a++) areaVal[a] = gAreaStat[a].sumMs;
        NSString *panelLine = [NSString stringWithFormat:
            @"PANEL 10s: open=%d opens=%llu openSec=%.1f | panelFrames=%llu avg=%.1fms max=%.1fms drop16.6=%.1f%% | glass apply=%llu native=%llu blur=%llu off=%llu | nativeArea=%.2fMPx blurArea=%.2fMPx | area(ms) consolePage=%.1f chrome=%.1f sync=%.1f menuShow=%.1f menuCard=%.1f menuVisual=%.1f musicShow=%.1f musicTab=%.1f dangoSync=%.1f hud=%.1f launch=%.1f",
            gPanelOpenDepth, (unsigned long long)gPanelOpens, pOpen,
            (unsigned long long)gPanelFramesWindow, pAvg, gPanelFrameMaxWindow, pDropPct,
            (unsigned long long)gGlassApplyTotal, (unsigned long long)gGlassNativeCount,
            (unsigned long long)gGlassBlurCount, (unsigned long long)gGlassOffCount,
            nativeArea / 1e6, blurArea / 1e6,
            areaVal[CalenorPerfAreaConsolePage], areaVal[CalenorPerfAreaConsoleChrome],
            areaVal[CalenorPerfAreaConsoleSync], areaVal[CalenorPerfAreaMenuShow],
            areaVal[CalenorPerfAreaMenuCard], areaVal[CalenorPerfAreaMenuVisual],
            areaVal[CalenorPerfAreaMusicShow], areaVal[CalenorPerfAreaMusicTab],
            areaVal[CalenorPerfAreaDangoGlassSync], areaVal[CalenorPerfAreaHUDOverlay],
            areaVal[CalenorPerfAreaLaunchReveal]];
        NSString *glassLine = [NSString stringWithFormat:
            @"GLASS total: sig=%.1f effectLookup=%.1f assign=%.1f layers=%.1f chrome=%.1f liquidFinish=%.1f health=%.1f offPath=%.1f dangoSync=%.1f launchCreate=%.1f ms",
            sg, ef, ea, ly, ch, fi, he, of, dg, la];
        [self enqueueBlock:^NSString *{ return panelLine; }];
        [self enqueueBlock:^NSString *{ return glassLine; }];
        gPanelFramesWindow = 0; gPanelDropsWindow = 0; gPanelFrameSumWindow = 0; gPanelFrameMaxWindow = 0;
    }

    // r17/r9 L6：触控原始快照主线程取出并复位；TOUCH 行在专用队列格式化。
    CalenorTouchSnapshot touchSnap;
    CalenorTouchDiagSnapshotAndReset(&touchSnap, sizeof(touchSnap));
    NSData *touchData = [NSData dataWithBytes:&touchSnap length:sizeof(touchSnap)];
    [self enqueueBlock:^NSString *{
        return CalenorTouchDiagFormatReport(touchData.bytes);
    }];

    // r8.1/r9 L6：scope ring/p95 原始快照主线程复制；SCOPE 行在专用队列格式化。
    CalenorScopeSnapshot scopeSnap;
    memcpy(&scopeSnap, gScopeStats, sizeof(scopeSnap));
    NSData *scopeData = [NSData dataWithBytes:&scopeSnap length:sizeof(scopeSnap)];
    [self enqueueBlock:^NSString *{
        const CalenorScopeSnapshot *snap = scopeData.bytes;
        NSMutableString *scopeLine = [NSMutableString stringWithString:@"SCOPE"];
        BOOL hasScope = NO;
        for (int m = 0; m < CalenorPerfModuleCount; ++m) {
            const struct CalenorScopeStat *s = &snap->stats[m];
            if (s->count <= 0) continue;
            hasScope = YES;
            [scopeLine appendFormat:@" | %s n=%d avg=%.2fms p95=%.2fms max=%.2fms",
                CalenorPerfModuleName((CalenorPerfModule)m), s->count,
                s->sumMs / s->count, CalenorPerfP95(s), s->maxMs];
        }
        if (!hasScope) [scopeLine appendString:@" -"];
        return scopeLine;
    }];

    // r8.1 L4/L5/L6：缓存/churn、图层/GPU 代理计数、logger 自身开销；本窗快照后清零。
    long cacheHit = atomic_exchange(&gCacheHit, 0);
    long cacheMiss = atomic_exchange(&gCacheMiss, 0);
    long cacheEvict = atomic_exchange(&gCacheEvict, 0);
    long imageDecodes = atomic_exchange(&gImageDecodes, 0);
    long long imageBytes = atomic_exchange(&gImageDecodeBytes, 0);
    long poolDrains = atomic_exchange(&gPoolDrains, 0);
    long layerWrites = atomic_exchange(&gLayerWrites, 0);
    long shadowWrites = atomic_exchange(&gShadowWrites, 0);
    long rasterWrites = atomic_exchange(&gRasterWrites, 0);
    long displayLinkTicks = atomic_exchange(&gDisplayLinkTicks, 0);
    double loggerAvg = gLoggerCount > 0 ? gLoggerSumMs / gLoggerCount : 0;
    double loggerMax = gLoggerMaxMs;
    [self enqueueBlock:^NSString *{
        return [NSString stringWithFormat:
            @"LEDGER cache hit=%ld miss=%ld evict=%ld decode n=%ld bytes=%.1fKB pool=%ld layer=%ld shadow=%ld raster=%ld dl=%ld logger avg=%.3fms max=%.3fms",
            cacheHit, cacheMiss, cacheEvict, imageDecodes, (double)imageBytes / 1024.0,
            poolDrains, layerWrites, shadowWrites, rasterWrites, displayLinkTicks, loggerAvg, loggerMax];
    }];
    gLoggerSumMs = 0; gLoggerMaxMs = 0; gLoggerCount = 0;
    memset(gScopeStats, 0, sizeof(gScopeStats));

    // r12 自适应降级：连续 2 秒低于名义帧率 75%（120Hz 下即 <90fps）且全屏毛玻璃开着，
    // 主动关掉那一层全屏 UIBlurEffect（全篇最贵的常驻合成项），只做一次，允许用户手动开回。
    if (!_autoDegraded && _lowFpsSeconds >= 2 && [CalenorConfig shared].fxBlurOn) {
        _autoDegraded = YES;
        [[CalenorVisualFXCenter shared] setBlurEnabled:NO];
        [self enqueueLine:[NSString stringWithFormat:
            @"AUTO 低帧 minFPS=%.0f low=%ld/%ld → 已关闭全屏毛玻璃（设置→视觉美化 可手动开回）",
            minFps, (long)_lowFpsSeconds, (long)_nominalFPS]];
    }

    _framesInWindow = 0; _droppedFrames = 0; _hangCount = 0; _maxFrameGap = 0;
    _sendN = 0; _sendB0 = 0; _sendB1 = 0; _sendB2 = 0; _sendB3 = 0; _sendMax = 0; _sendSum = 0;
    _clickN = 0; _clickSum = 0; _clickMax = 0; _pushN = 0;
    _minSecFPS = 0.0; _lowFpsSeconds = 0; _secFrames = 0; _secStartTs = 0;
    [self writePendingBatch]; // r16：本窗口（汇总 + 慢段 + HANG）一次性 write，热路径零 IO
    double loggerMs = CalenorPerfMachMs(flushStart, CalenorPerfNowMach());
    gLoggerSumMs += loggerMs;
    if (loggerMs > gLoggerMaxMs) gLoggerMaxMs = loggerMs;
    gLoggerCount += 1;
}

#pragma mark 记录点（关闭时 early-return；开启时仅整数/浮点累计）

- (void)recordSendEventCost:(NSTimeInterval)seconds {
    if (!gCalenorPerfLogOn) return; // r15：热路径快判
    _sendN += 1;
    double ms = seconds * 1000.0;
    if (ms < 0.5) _sendB0 += 1;
    else if (ms < 2.0) _sendB1 += 1;
    else if (ms < 8.0) _sendB2 += 1;
    else _sendB3 += 1;
    if (ms > _sendMax) _sendMax = seconds;
    _sendSum += seconds;
}

- (void)recordClickSubmitCost:(NSTimeInterval)seconds {
    if (!gCalenorPerfLogOn) return;
    _clickN += 1;
    _clickSum += seconds;
    if (seconds > _clickMax) _clickMax = seconds;
}

- (void)recordSlowSegment:(const char *)name ms:(double)ms {
    if (!gCalenorPerfLogOn || !name) return;
    CFTimeInterval now = CACurrentMediaTime();
    if (_lastSlowNamePtr == name && now - _lastSlowAt < 1.0) return; // 同段 1s 去重；主线程只比较静态指针
    _lastSlowNamePtr = name;
    _lastSlowAt = now;
    [self enqueueBlock:^NSString *{
        return [NSString stringWithFormat:@"SLOW %.2fms %@", ms, [NSString stringWithUTF8String:name]];
    }];
}

+ (void)markSlow:(const char *)name from:(CFTimeInterval)t0 {
    if (!gCalenorPerfLogOn) return;
    double ms = (CACurrentMediaTime() - t0) * 1000.0;
    if (ms > 1.0) [[self shared] recordSlowSegment:name ms:ms];
}

+ (void)noteEnginePush {
    if (!gCalenorPerfLogOn) return;
    [self shared].pushN += 1;
}

- (struct CalenorFxRaw)fxRaw {
    CalenorConfig *cfg = [CalenorConfig shared];
    struct CalenorFxRaw raw = {
        cfg.fxSnowOn ? 1 : 0, cfg.fxBlurOn ? 1 : 0, cfg.menuSnowOn ? 1 : 0,
        cfg.perfMode ? 1 : 0,
        [cfg boolForKey:@"lyr2_on" default:NO] ? 1 : 0,
        [cfg boolForKey:@"lyr3_on" default:NO] ? 1 : 0,
        [[cfg objectForKey:@"ac_buttons" default:nil] isKindOfClass:[NSArray class]] &&
        [(NSArray *)[cfg objectForKey:@"ac_buttons" default:nil] count] > 0 &&
        [cfg boolForKey:@"ac_enabled" default:YES] ? 1 : 0,
        (int)[CalenorTheme shared].glassLevel
    };
    return raw;
}

- (void)fillHangScopes:(void *)rawVoid {
    struct CalenorHangRaw *raw = rawVoid;
    if (!raw) return;
    for (int i = 0; i < CalenorPerfActiveCount; ++i) {
        if (!gActiveScopes[i].active) continue;
        if (raw->scopeCount < CalenorPerfActiveCount) {
            raw->module[raw->scopeCount] = (int)gActiveScopes[i].module;
            raw->name[raw->scopeCount] = gActiveScopes[i].name;
            raw->scopeCount += 1;
        }
    }
}

// 特效开关快照：卡顿行/汇总行直接带出"当时开着什么"，卡顿与特效因果一眼可见
+ (NSString *)fxSnapshot {
    CalenorConfig *cfg = [CalenorConfig shared];
    return [NSString stringWithFormat:@" snow=%d blur=%d menuSnow=%d perf=%d lyr2=%d lyr3=%d clicker=%d glass=%ld",
        cfg.fxSnowOn ? 1 : 0, cfg.fxBlurOn ? 1 : 0, cfg.menuSnowOn ? 1 : 0,
        cfg.perfMode ? 1 : 0,
        [cfg boolForKey:@"lyr2_on" default:NO] ? 1 : 0,
        [cfg boolForKey:@"lyr3_on" default:NO] ? 1 : 0,
        [[cfg objectForKey:@"ac_buttons" default:nil] isKindOfClass:[NSArray class]] &&
        [(NSArray *)[cfg objectForKey:@"ac_buttons" default:nil] count] > 0 &&
        [cfg boolForKey:@"ac_enabled" default:YES] ? 1 : 0,
        (long)[CalenorTheme shared].glassLevel];
}

- (void)cache:(NSCache *)cache willEvictObject:(id)obj {
    (void)cache; (void)obj;
    CalenorPerfRecordCacheEviction();
}

- (double)residentMemoryMB {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) != KERN_SUCCESS) return 0.0;
    return (double)info.phys_footprint / (1024.0 * 1024.0);
}

// r12：常驻 fd。旧实现每行都 fileHandleForWritingAtPath: → seekToEndOfFile → writeData → closeFile，
// 一次写日志 = 打开文件 + 定位 + 写 + 关闭 4 步系统调用；改为进程内 O_APPEND fd，一次 write()。
static int gPerfLogFd = -1;

// r7：时间戳格式器进程内复用（每行都新建 NSDateFormatter + 加载 locale 是白开销）
static NSString *CalenorPerfStamp(void) {
    static NSDateFormatter *stampFormatter = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        stampFormatter = [[NSDateFormatter alloc] init];
        stampFormatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        stampFormatter.dateFormat = @"HH:mm:ss";
    });
    return [stampFormatter stringFromDate:[NSDate date]];
}

- (void)writeRaw:(NSString *)text {
    if (text.length == 0) return;
    if (gPerfLogFd < 0) {
        NSString *p = [self.class logFilePath];
        const char *cpath = [p fileSystemRepresentation];
        if (cpath) gPerfLogFd = open(cpath, O_WRONLY | O_CREAT | O_APPEND, 0644);
        if (gPerfLogFd < 0) return; // 打不开就丢弃，绝不回退成"整文件重写"（旧行为）
    }
    const char *bytes = [text UTF8String];
    if (bytes) {
        ssize_t n = write(gPerfLogFd, bytes, strlen(bytes));
        (void)n;
    }
}

// 控制行（start/stop）走这里：立即落盘，用户关日志后取文件不会缺尾行
- (void)appendLine:(NSString *)line {
    [self writeRaw:[NSString stringWithFormat:@"[%@] %@\n", CalenorPerfStamp(), line]];
}

- (dispatch_queue_t)loggerQueue {
    if (!_loggerQueue) {
        _loggerQueue = dispatch_queue_create("com.calenor.perflog.flush", DISPATCH_QUEUE_SERIAL);
    }
    return _loggerQueue;
}

// 事件行/汇总行走这里：主线程只入队原始行；时间戳格式化、字符串拼接与 write 均落到专用串行队列。
- (void)enqueueLine:(NSString *)line {
    if (!line) return;
    if (!_pendingLines) _pendingLines = [NSMutableArray arrayWithCapacity:16];
    [_pendingLines addObject:[line copy]];
    if (_pendingLines.count > 256) [self writePendingBatch];
}

- (void)enqueueBlock:(NSString *(^)(void))block {
    if (!block) return;
    if (!_pendingLines) _pendingLines = [NSMutableArray arrayWithCapacity:16];
    [_pendingLines addObject:[block copy]];
    if (_pendingLines.count > 256) [self writePendingBatch];
}

- (void)writePendingBatch {
    if (_pendingLines.count == 0) return;
    NSArray *batch = [_pendingLines copy];
    [_pendingLines removeAllObjects];
    dispatch_async(self.loggerQueue, ^{
        NSMutableString *out = [NSMutableString stringWithCapacity:batch.count * 128];
        for (id item in batch) {
            NSString *line;
            if ([item isKindOfClass:NSClassFromString(@"NSBlock")]) {
                NSString *(^formatter)(void) = item;
                line = formatter();
            } else {
                line = item;
            }
            if (line) [out appendFormat:@"[%@] %@\n", CalenorPerfStamp(), line];
        }
        [self writeRaw:out];
    });
}

// r12：清空/关闭日志时同步复位 fd，否则会继续写进已被 unlink 的旧 inode（界面上看起来还是空文件）
+ (void)resetLogFileHandle {
    if (gPerfLogFd >= 0) {
        close(gPerfLogFd);
        gPerfLogFd = -1;
    }
}

// ===== R32 面板自采样：快照 / 落盘 / 读取 =====
+ (NSString *)panelPerfFilePath {
    return [[CalenorConfig logsDirectory] stringByAppendingPathComponent:@"calenor_panel_perf.txt"];
}

+ (BOOL)panelPerfRecordOn {
    if (!gPanelRecordLoaded) {
        gPanelRecordOn = [[CalenorConfig shared] boolForKey:@"panel_perf_record_on" default:YES];
        gPanelRecordLoaded = YES;
    }
    return gPanelRecordOn;
}

// R32 判决性对照：面板打开/挂接时调一次；读配置进静态快照，之后热路径只判 gDiagAllOff。
+ (void)refreshDiagSnapshot {
    gDiagAllOff = [[CalenorConfig shared] boolForKey:@"panel_diag_all_off" default:NO];
}

+ (void)setPanelPerfRecordOn:(BOOL)on {
    gPanelRecordOn = on;
    gPanelRecordLoaded = YES;
    [[CalenorConfig shared] setBool:on forKey:@"panel_perf_record_on"];
    if (!on) { // 关记录：清环形流水与死停台账，避免旧事件混入下一段
        gPanelRingHead = 0; gPanelRingCount = 0;
        gStallCount = 0;
        watchDisarm();
    } else {
        watchArm();
    }
}

// 事件流水时间线追加（相对首事件的毫秒偏移；快照/标记时刻调用，不进热路径）
static void panelAppendTimeline(NSMutableString *out, const struct CalenorPanelEvent *ev, int n) {
    if (n <= 0) { [out appendString:@"（无事件）\n"]; return; }
    uint64_t base = ev[0].machTs;
    for (int i = 0; i < n; ++i) {
        double rel = CalenorPerfMachMs(base, ev[i].machTs);
        [out appendFormat:@"%9.1f ms  %@\n", rel, panelEventLabel(&ev[i])];
    }
}

// 停顿间隙 Top-N 追加（卡在 A 与 B 之间）
static void panelAppendGaps(NSMutableString *out, const struct CalenorPanelEvent *ev, int n, int top) {
    struct CalenorPanelGap gaps[8];
    int g = panelRingGaps(ev, n, gaps, top);
    if (g <= 0) { [out appendString:@"（事件不足，无法计算间隙）\n"]; return; }
    for (int k = 0; k < g; ++k) {
        NSString *a = panelEventLabel(&ev[gaps[k].aIdx]);
        NSString *b = panelEventLabel(&ev[gaps[k].bIdx]);
        [out appendFormat:@"%d. 间隔 %7.1f ms　[%@] → [%@]\n", k + 1, gaps[k].ms, a, b];
    }
}

// 最近一次标记段文件内容（按修改时间取最新；无则 nil）
+ (NSString *)latestMarkSegmentContent {
    NSString *dir = [CalenorConfig logsDirectory];
    NSArray<NSString *> *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:NULL] ?: @[];
    NSString *pick = nil;
    NSDate *pickDate = nil;
    for (NSString *f in files) {
        if (![f hasPrefix:@"calenor_panel_perf_mark_"]) continue;
        NSString *p = [dir stringByAppendingPathComponent:f];
        NSDictionary *attr = [[NSFileManager defaultManager] attributesOfItemAtPath:p error:NULL];
        NSDate *d = attr[NSFileModificationDate];
        if (!pickDate || (d && [d laterDate:pickDate] == d)) { pick = p; pickDate = d; }
    }
    if (!pick) return nil;
    return [NSString stringWithContentsOfFile:pick encoding:NSUTF8StringEncoding error:NULL];
}

+ (void)panelPerfMarkRecentStall {
    struct CalenorPanelEvent ev[CalenorPanelRingCap];
    int n = panelRingSnapshot(ev, CalenorPanelRingCap);
    uint64_t now = CalenorPerfNowMach();
    // 只保留最近 3 秒，原地紧凑拷出（落盘时刻处理，热路径不参与，不额外分配栈数组）
    int m = 0;
    for (int i = 0; i < n; ++i) {
        if (CalenorPerfMachMs(ev[i].machTs, now) <= 3000.0) ev[m++] = ev[i];
    }

    NSMutableString *out = [NSMutableString stringWithCapacity:1024];
    [out appendFormat:@"卡顿标记段 · 最近 3 秒（%@）\n", CalenorPerfStamp()];
    [out appendFormat:@"事件数：%d（环形缓冲总条数 %d）\n", m, n];
    [out appendString:@"— 最大停顿间隙 Top5 —\n"];
    panelAppendGaps(out, ev, m, 5);
    [out appendString:@"\n— 事件流水（旧→新）—\n"];
    panelAppendTimeline(out, ev, m);

    NSString *dir = [CalenorConfig logsDirectory];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL];
    NSString *name = [NSString stringWithFormat:@"calenor_panel_perf_mark_%0.f.txt", [[NSDate date] timeIntervalSince1970]];
    [out writeToFile:[dir stringByAppendingPathComponent:name] atomically:YES encoding:NSUTF8StringEncoding error:NULL];
}

+ (NSString *)panelPerfSelfTestReport {
    // 纯内存构造 4 个单调事件，验证间隙排序：最大间隙应落在第 1→2 条之间。
    struct CalenorPanelEvent ev[4];
    uint64_t b = 1000000;
    ev[0] = (struct CalenorPanelEvent){b,       7, 0};
    ev[1] = (struct CalenorPanelEvent){b + 2000, 7, 1};
    ev[2] = (struct CalenorPanelEvent){b + 90000, 3, 0};
    ev[3] = (struct CalenorPanelEvent){b + 92000, 3, 1};
    struct CalenorPanelGap gaps[3];
    int g = panelRingGaps(ev, 4, gaps, 3);
    BOOL ok = (g == 3 && gaps[0].aIdx == 1 && gaps[0].bIdx == 2);
    return ok ? @"通过" : @"失败";
}

// 最近动作上下文：固定 8 条环形结构体，快照时刻格式化为一行（不参与热路径动态分配）
static void panelAppendRecentActionContext(NSMutableString *out) {
    [out appendString:@"最近动作上下文："];
    if (gUiRecentCount == 0) {
        [out appendString:@"（无）\n"];
        return;
    }
    uint64_t oldest = gUiRecentHead - (uint64_t)gUiRecentCount;
    for (uint64_t i = oldest; i < gUiRecentHead; ++i) {
        const struct CalenorUiRecentCtx *rc = &gUiRecentCtx[i % (uint64_t)CalenorUiRecentCap];
        if (i > oldest) [out appendString:@"；"];
        [out appendFormat:@"[%s] 漏签名=%@ 强制补帧=%@ 耗时=%.1fms",
            rc->name,
            rc->sigChanged ? @"否" : @"是",
            rc->forced ? @"是" : @"否",
            rc->painted ? rc->latencyMs : -1.0];
    }
    [out appendString:@"\n"];
}

+ (NSString *)panelPerfReportText {
    NSMutableString *out = [NSMutableString stringWithCapacity:2048];
    [out appendFormat:@"面板性能 · 停顿间隙 + 事件流水（%@）\n", CalenorPerfStamp()];
    [out appendFormat:@"记录开关：%@　包内自查：%@\n",
        [self panelPerfRecordOn] ? @"开" : @"关", [self panelPerfSelfTestReport]];
    [out appendString:@"用法：滑 / 点几下 → 感到卡时按「标记最近卡顿」→ 回本页刷新看间隙 Top5 与最近流水\n"];
    [out appendString:@"------------------------------------------------------------\n"];

    // R34：交互→首帧重绘（最直接暴露“点了卡住/漏刷”）与真实 drawRect 绘制遍耗时
    [out appendString:@"— 交互→首帧重绘（R34，抓 点了没反应/一帧帧卡）—\n"];
    if (gUiActionCount == 0) {
        [out appendString:@"  （无交互记录）\n"];
    } else {
        uint64_t oldest = gUiTraceHead - (uint64_t)gUiTraceCount;
        int shown = 0;
        for (int i = (int)oldest; i < (int)gUiTraceHead; i++) {
            const struct CalenorUiTrace *e = &gUiTrace[i % CalenorUiTraceCap];
            if (i < (int)gUiTraceHead - 16) continue;
            shown++;
            [out appendFormat:@"  %d. [%s] 延迟=%.1fms %@ 旧签名%@ 点前%@%@\n",
                shown, e->name,
                e->painted ? e->latencyMs : -1.0,
                e->painted ? (e->latencyMs > 100.0 ? @"⚠慢" : @"OK") : @"❌未重绘",
                e->sigChanged ? @"有变" : @"未变(必漏刷)",
                e->linkPaused ? @"暂停" : @"运行",
                e->forced ? @" 已强制补帧" : @""];
        }
        [out appendFormat:@"  统计：动作 %llu 次 · 已绘制 %llu 次 · 漏签名 %llu 次 · 旧签名会漏刷 %llu 次 · >100ms %llu 次 · 平均 %.1fms · 最大 %.1fms\n",
            (unsigned long long)gUiActionCount, (unsigned long long)gUiPaintedCount,
            (unsigned long long)gUiMissSigCount, (unsigned long long)gUiForcedCount,
            (unsigned long long)gUiSlowCount,
            gUiPaintedCount ? gUiLatSumMs / (double)gUiPaintedCount : 0.0, gUiLatMaxMs];
    }
    panelAppendRecentActionContext(out);
    // R107：音量拖动会话取证（UI 值/引擎值/帧耗/音频写入耗时）
    if (gVolDrag.sessions > 0) {
        [out appendFormat:@"音量拖动会话：%d 次（当前%@）· 帧 %d · 均帧 %.2fms · 最大帧 %.2fms · 音频写入 %d 次 avg %.2fms max %.2fms · 末次 UI=%.2f 引擎=%.2f\n",
            gVolDrag.sessions, gVolDrag.active ? @"进行中" : @"结束",
            gVolDrag.frames,
            gVolDrag.frames ? gVolDrag.frameSumMs / (double)gVolDrag.frames : 0.0, gVolDrag.frameMaxMs,
            gVolDrag.audioWrites,
            gVolDrag.audioWrites ? gVolDrag.audioSumMs / (double)gVolDrag.audioWrites : 0.0, gVolDrag.audioMaxMs,
            gVolDrag.lastUiVol, gVolDrag.lastEngVol];
    }
    [out appendString:@"\n— 真实绘制遍耗时（drawRect 内，补帧直方图盲区）—\n"];
    for (int p = 0; p < 2; p++) {
        const struct CalenorDrawPassStat *st = &gDrawPassStat[p];
        if (st->count == 0) {
            [out appendFormat:@"  pass%d：无记录\n", p + 1];
        } else {
            [out appendFormat:@"  pass%d：n=%d avg=%.2fms max=%.2fms >16.6ms=%d >33ms=%d\n",
                p + 1, st->count, st->sumMs / (double)st->count, st->maxMs, st->over16, st->over33];
        }
    }
    [out appendString:@"\n"];

    struct CalenorPanelEvent ev[CalenorPanelRingCap];
    int n = panelRingSnapshot(ev, CalenorPanelRingCap);

    [out appendString:@"— 最大停顿间隙 Top5（卡在 A 与 B 之间）—\n"];
    panelAppendGaps(out, ev, n, 5);
    [out appendString:@"\n"];

    // P0-3：真死停 Top5（看门狗线程取证；区分主线程真卡死与用户未操作空档）
    // 死停分栏：等待类（runloop/锁等待符号）与计算类（实际占用，如 _platform_memcmp）分开列，避免把等待误读为卡顿。
    [out appendString:@"— 真死停 Top5（心跳停滞 ≥50ms）—\n"];
    if (gStallCount <= 0) {
        [out appendString:@"（无死停记录）\n"];
    } else {
        int waitIdx[CalenorPanelStallCap], calcIdx[CalenorPanelStallCap];
        int nw = 0, nc = 0;
        for (int i = 0; i < gStallCount; ++i) {
            if (stallIsWaiting(gStalls[i].pc, gStalls[i].lr)) waitIdx[nw++] = i;
            else calcIdx[nc++] = i;
        }
        // 各自按时长降序（≤8 条，插入排序，零堆分配）
        for (int k = 1; k < nw; ++k) { int v = waitIdx[k], j = k - 1;
            while (j >= 0 && CalenorPerfMachMs(gStalls[waitIdx[j]].startMach, gStalls[waitIdx[j]].endMach) <
                             CalenorPerfMachMs(gStalls[v].startMach, gStalls[v].endMach)) { waitIdx[j+1] = waitIdx[j]; --j; }
            waitIdx[j+1] = v; }
        for (int k = 1; k < nc; ++k) { int v = calcIdx[k], j = k - 1;
            while (j >= 0 && CalenorPerfMachMs(gStalls[calcIdx[j]].startMach, gStalls[calcIdx[j]].endMach) <
                             CalenorPerfMachMs(gStalls[v].startMach, gStalls[v].endMach)) { calcIdx[j+1] = calcIdx[j]; --j; }
            calcIdx[j+1] = v; }
        panelAppendStallSection(out, waitIdx, nw, @"◆ 等待类（runloop / 锁等待，非计算卡顿）");
        panelAppendStallSection(out, calcIdx, nc, @"◆ 计算类（实际占用 CPU，需优先排查）");
    }
    [out appendString:@"\n"];

    // DeepDiag：帧时长直方图 + 卡帧占比
    [out appendString:@"— Dango 活跃回调间隔（含等待，非屏幕实际呈现）—\n"];
    if (gFrameTotal == 0) {
        [out appendString:@"（无帧采样）\n"];
    } else {
        static const char *fb[CalenorFrameBuckets] = {"<8.3ms", "8.3~16.6", "16.6~33", "33~100", ">100"};
        for (int b = 0; b < CalenorFrameBuckets; ++b) {
            double pct = gFrameBuckets[b] * 100.0 / (double)gFrameTotal;
            [out appendFormat:@"  %-10s %4llu 帧  %5.1f%%\n", fb[b],
                (unsigned long long)gFrameBuckets[b], pct];
        }
        uint64_t bad = gFrameBuckets[2] + gFrameBuckets[3] + gFrameBuckets[4];
        [out appendFormat:@"  ≥16.6 ms 占比：%.1f%%（%llu/%llu）\n", bad * 100.0 / (double)gFrameTotal,
            (unsigned long long)bad, (unsigned long long)gFrameTotal];
    }
    [out appendString:@"\n"];

    // DeepDiag：子系统预算表（avg/max，1s 聚合口径）
    [out appendString:@"— 子系统预算（次数 / avg µs / max µs）—\n"];
    for (int s = 0; s < CalenorPerfSubsysCount; ++s) {
        double avgUs = gSubsys[s].count ? (double)gSubsys[s].sumUs / (double)gSubsys[s].count : 0.0;
        [out appendFormat:@"  %-9s n=%-4d avg=%7.1f max=%7llu\n", CalenorPerfSubsysName((CalenorPerfSubsys)s),
            gSubsys[s].count, avgUs, (unsigned long long)gSubsys[s].maxUs];
    }
    [out appendString:@"\n"];

    // DeepDiag：触摸全链路阶段耗时
    [out appendString:@"— 触摸链路阶段（ms，相对 began）—\n"];
    if (gTouchStageTs[0] == 0) {
        [out appendString:@"（无完整触摸链路）\n"];
    } else {
        static const char *ts[7] = {"began", "hitTest", "route", "rebuild", "layout", "draw", "commit"};
        for (int i = 0; i < 7; ++i) {
            if (gTouchStageTs[i] == 0) { [out appendFormat:@"  %-9s 未到达\n", ts[i]]; continue; }
            [out appendFormat:@"  %-9s %8.2f\n", ts[i], CalenorPerfMachMs(gTouchStageTs[0], gTouchStageTs[i])];
        }
    }
    [out appendString:@"\n"];

    // DeepDiag：滚动专项
    [out appendString:@"— 滚动专项 —\n"];
    {
        int nw = atomic_load(&gScrollNew), ru = atomic_load(&gScrollReuse);
        int total = nw + ru;
        double reuseRate = total ? ru * 100.0 / (double)total : 0.0;
        double maxFrame = (double)atomic_load(&gScrollMaxFrameUs) / 1000.0;
        [out appendFormat:@"  新建 cell=%d  复用 cell=%d  复用率=%.1f%%  滚动期最大单帧=%.2fms\n",
            nw, ru, reuseRate, maxFrame];
    }
    [out appendString:@"\n"];

    // DeepDiag：玻璃收敛 + 鱼钩/轮廓计数
    [out appendString:@"— 玻璃专项 / 判定计数 —\n"];
    {
        CalenorTheme *theme = [CalenorTheme shared];
        [out appendFormat:@"  玻璃 apply=%ld 签名早退=%ld 健康失败=%ld giveup=%ld 在册=%ld 挂载=%ld\n",
            (long)theme.glassRefreshCount, (long)theme.glassRefreshSkippedCount,
            (long)theme.glassRetryCount, (long)theme.glassRetryGiveupCount,
            (long)theme.glassActiveCount, (long)theme.glassMountedCount];
        [out appendFormat:@"  冷却命中=%d  鱼钩判定=%d  轮廓绘制=%d\n",
            atomic_load(&gCountGlassCooldown), atomic_load(&gCountFishhook), atomic_load(&gCountOutline)];
    }
    [out appendString:@"\n"];

    // R66：液态玻璃深度账单——慢在哪个阶段、哪类材质、原生折射面积多大
    [out appendString:@"— 液态玻璃深度账单（相 × 材质 / 原生折射面积）—\n"];
    {
        double sig = 0, lookup = 0, assign = 0, layers = 0, chrome = 0, finish = 0, health = 0, offp = 0, dango = 0, launch = 0;
        for (int m = 0; m < CalenorGlassMatCount; m++) {
            sig += gGlassPhase[CalenorGlassPhaseSignature][m].sumMs;
            lookup += gGlassPhase[CalenorGlassPhaseEffectLookup][m].sumMs;
            assign += gGlassPhase[CalenorGlassPhaseEffectAssign][m].sumMs;
            layers += gGlassPhase[CalenorGlassPhaseLayers][m].sumMs;
            chrome += gGlassPhase[CalenorGlassPhaseChrome][m].sumMs;
            finish += gGlassPhase[CalenorGlassPhaseLiquidFinish][m].sumMs;
            health += gGlassPhase[CalenorGlassPhaseHealth][m].sumMs;
            offp += gGlassPhase[CalenorGlassPhaseOffPath][m].sumMs;
            dango += gGlassPhase[CalenorGlassPhaseDangoSync][m].sumMs;
            launch += gGlassPhase[CalenorGlassPhaseLaunchCreate][m].sumMs;
        }
        [out appendFormat:@"  原生Clear=%llu 回退Blur=%llu 关闭=%llu | 阶段合计(ms)：sig=%.1f lookup=%.1f assign=%.1f layers=%.1f chrome=%.1f finish=%.1f health=%.1f off=%.1f dango=%.1f launch=%.1f\n",
            (unsigned long long)gGlassNativeCount, (unsigned long long)gGlassBlurCount,
            (unsigned long long)gGlassOffCount, sig, lookup, assign, layers, chrome, finish, health, offp, dango, launch];
        [out appendString:@"  按材质（次数 / 累计ms / 平均ms / maxms / 面积pt² / 层数）：\n"];
        for (int m = 0; m < CalenorGlassMatCount; m++) {
            uint64_t cnt = 0, layersSum = 0; double sum = 0, mx = 0, area = 0;
            for (int ph = 0; ph < CalenorGlassPhaseCount; ph++) {
                cnt += gGlassPhase[ph][m].count;
                sum += gGlassPhase[ph][m].sumMs;
                if (gGlassPhase[ph][m].maxMs > mx) mx = gGlassPhase[ph][m].maxMs;
            }
            for (int k = 0; k < 3; k++) { area += gGlassSurface[m][k].areaPt2; layersSum += gGlassSurface[m][k].layers; }
            if (cnt == 0 && area <= 0) continue;
            [out appendFormat:@"    %-14s n=%-5llu total=%8.2fms avg=%6.2fms max=%7.2fms area=%9.0fpt² layers=%llu\n",
                CalenorGlassMatName(m), (unsigned long long)cnt, sum, cnt ? sum / (double)cnt : 0.0, mx,
                area, (unsigned long long)layersSum];
        }
        [out appendString:@"  按阶段（总计 / 最慢材质）：\n"];
        for (int ph = 0; ph < CalenorGlassPhaseCount; ph++) {
            uint64_t cnt = 0; double sum = 0, mx = 0; int worstM = 0;
            for (int m = 0; m < CalenorGlassMatCount; m++) {
                cnt += gGlassPhase[ph][m].count;
                sum += gGlassPhase[ph][m].sumMs;
                if (gGlassPhase[ph][m].sumMs > mx) { mx = gGlassPhase[ph][m].sumMs; worstM = m; }
            }
            if (cnt == 0) continue;
            [out appendFormat:@"    %-13s n=%-5llu total=%8.2fms avg=%6.2fms worst=%s(%.2fms)\n",
                CalenorGlassPhaseName(ph), (unsigned long long)cnt, sum, sum / (double)cnt,
                CalenorGlassMatName(worstM), mx];
        }
        double nArea = 0, bArea = 0;
        for (int m = 0; m < CalenorGlassMatCount; m++) { nArea += gGlassSurface[m][0].areaPt2; bArea += gGlassSurface[m][1].areaPt2; }
        [out appendFormat:@"  折射面积：原生=%.0fpt²(约%.2fMPx) 回退=%.0fpt²(约%.2fMPx)；原生面积越大 GPU 合成越重\n",
            nArea, nArea / 1e6, bArea, bArea / 1e6];
        [out appendString:@"  最慢玻璃事件 Top12：\n"];
        for (int i = 0; i < gGlassTopCount; i++) {
            struct CalenorGlassTop *e = &gGlassTop[i];
            [out appendFormat:@"    %d. %8.2fms  %-13s %-14s %-11s size=%.0fx%.0f\n",
                i + 1, e->ms, CalenorGlassPhaseName(e->phase), CalenorGlassMatName(e->mat),
                CalenorGlassKindName(e->kind), e->w, e->h];
        }
    }
    [out appendString:@"\n"];

    // R66：面板/控制台/主页区域构建开销（不只音乐面板）
    [out appendString:@"— 面板/控制台/主页开销（按区域 + 最慢事件）—\n"];
    {
        for (int a = 0; a < CalenorPerfAreaCount; a++) {
            struct CalenorAreaStat *st = &gAreaStat[a];
            if (st->count == 0) continue;
            [out appendFormat:@"  %-15s n=%-5llu total=%8.2fms avg=%7.2fms max=%7.2fms\n",
                CalenorAreaName(a), (unsigned long long)st->count, st->sumMs,
                st->sumMs / (double)st->count, st->maxMs];
        }
        if (gAreaTopCount == 0) {
            [out appendString:@"  （无区域事件）\n"];
        } else {
            [out appendString:@"  最慢面板事件 Top12：\n"];
            for (int i = 0; i < gAreaTopCount; i++) {
                struct CalenorAreaTop *e = &gAreaTop[i];
                [out appendFormat:@"    %d. %8.2fms  %-15s %s\n", i + 1, e->ms, CalenorAreaName(e->area), e->label];
            }
        }
    }
    [out appendString:@"\n"];

    [out appendString:@"— 最近事件流水（旧→新，最多 60 条）—\n"];
    if (n <= 0) {
        [out appendString:@"（暂无事件：若记录为开仍为空，说明桩未覆盖到当前操作路径）\n"];
    } else {
        int start = MAX(0, n - 60);
        struct CalenorPanelEvent recent[60];
        int rc = 0;
        for (int i = start; i < n; ++i) recent[rc++] = ev[i];
        panelAppendTimeline(out, recent, rc);
    }
    [out appendString:@"\n"];

    NSString *ledger = [NSString stringWithContentsOfFile:[self panelPerfFilePath]
                                                  encoding:NSUTF8StringEncoding error:NULL];
    if (ledger.length > 0) {
        [out appendString:@"— 热点账本 Top10（1s 窗口累计）—\n"];
        [out appendString:ledger];
        [out appendString:@"\n"];
    }

    NSString *mark = [self latestMarkSegmentContent];
    if (mark.length > 0) {
        [out appendString:@"— 最近一次「标记最近卡顿」独立段 —\n"];
        [out appendString:mark];
    }
    return out;
}

static int healthViewDepth(UIView *v) {
    int m = 0;
    for (UIView *s in v.subviews) m = MAX(m, healthViewDepth(s));
    return m + 1;
}

static int healthConstraintCount(UIView *v) {
    int c = (int)v.constraints.count;
    for (UIView *s in v.subviews) c += healthConstraintCount(s);
    return c;
}

+ (NSString *)panelPerfHealthReport {
    NSMutableString *out = [NSMutableString stringWithCapacity:1024];
    [out appendFormat:@"一键体检快照（%@）\n", CalenorPerfStamp()];
    UIWindowScene *scene = CalenorActiveWindowScene();
    NSInteger winCount = 0;
    int depthMax = 0, consTotal = 0;
    for (UIWindow *w in scene.windows) {
        if (!CalenorIsPluginWindow(w)) continue;
        winCount++;
        int d = healthViewDepth(w);
        depthMax = MAX(depthMax, d);
        consTotal += healthConstraintCount(w);
        [out appendFormat:@"  窗 level=%ld hidden=%d interaction=%d 层级深=%d\n",
            (long)w.windowLevel, w.hidden, w.userInteractionEnabled, d];
    }
    if (winCount == 0) [out appendString:@"  （当前无我方插件窗）\n"];
    [out appendFormat:@"  插件窗数=%ld 最大视图层级=%d 约束总数=%d\n", (long)winCount, depthMax, consTotal];
    CalenorTheme *theme = [CalenorTheme shared];
    [out appendFormat:@"  玻璃 在册=%ld 挂载=%ld apply=%ld 早退=%ld 健康失败=%ld giveup=%ld\n",
        (long)theme.glassActiveCount, (long)theme.glassMountedCount, (long)theme.glassRefreshCount,
        (long)theme.glassRefreshSkippedCount, (long)theme.glassRetryCount, (long)theme.glassRetryGiveupCount];
    [out appendFormat:@"  鱼钩判定=%d 轮廓绘制=%d 冷却命中=%d\n",
        atomic_load(&gCountFishhook), atomic_load(&gCountOutline), atomic_load(&gCountGlassCooldown)];
    [out appendFormat:@"  内存驻留=%.1f MB\n", [CalenorPerfLog shared].residentMemoryMB];
    return out;
}

+ (void)clearAllRecords {
    // —— 内存台账清零（不动 gCalenorPerfLogOn / gPanelRecordOn / 看门狗定时器）——
    memset(gScopeStats, 0, sizeof(gScopeStats));
    memset(gActiveScopes, 0, sizeof(gActiveScopes));
    atomic_store(&gCacheHit, 0); atomic_store(&gCacheMiss, 0); atomic_store(&gCacheEvict, 0);
    atomic_store(&gImageDecodes, 0); atomic_store(&gPoolDrains, 0); atomic_store(&gLayerWrites, 0);
    atomic_store(&gShadowWrites, 0); atomic_store(&gRasterWrites, 0); atomic_store(&gDisplayLinkTicks, 0);
    atomic_store(&gImageDecodeBytes, 0); atomic_store(&gFlushCount, 0);
    gLoggerSumMs = 0.0; gLoggerMaxMs = 0.0; gLoggerCount = 0;

    memset(gPanelStats, 0, sizeof(gPanelStats));
    memset(gPanelAccStats, 0, sizeof(gPanelAccStats));
    memset(gPanelActive, 0, sizeof(gPanelActive));
    gPanelSessionStart = 0.0; gPanelWindowStart = 0.0;

    gPanelRingHead = 0; gPanelRingCount = 0; gRingDirty = NO;

    memset(gStalls, 0, sizeof(gStalls)); gStallCount = 0;
    gWatchLastHb = 0; gWatchStalled = NO; gWatchStallStart = 0; gWatchOnsetHead = 0;
    gWatchBeforeTag = -1; gWatchBeforeKind = -1;
    gWatchPc = 0; gWatchLr = 0; gWatchFp = 0; gWatchSp = 0;

    memset(gSubsys, 0, sizeof(gSubsys));
    memset(gSubsysActive, 0, sizeof(gSubsysActive));
    memset(gFrameBuckets, 0, sizeof(gFrameBuckets)); gFrameTotal = 0;
    memset(&gVolDrag, 0, sizeof(gVolDrag));
    memset(gUiTrace, 0, sizeof(gUiTrace));
    gUiTraceCount = 0; gUiTraceHead = 0;
    memset(gUiRecentCtx, 0, sizeof(gUiRecentCtx));
    gUiRecentCount = 0; gUiRecentHead = 0;
    gUiActionCount = gUiMissSigCount = gUiForcedCount = gUiPaintedCount = gUiSlowCount = 0;
    gUiLatSumMs = 0.0; gUiLatMaxMs = 0.0;
    memset(gDrawPassStat, 0, sizeof(gDrawPassStat));
    memset(gTouchStageTs, 0, sizeof(gTouchStageTs));
    atomic_store(&gScrollNew, 0); atomic_store(&gScrollReuse, 0); atomic_store(&gScrollMaxFrameUs, 0);
    atomic_store(&gCountFishhook, 0); atomic_store(&gCountOutline, 0);
    atomic_store(&gCountGlassCooldown, 0); atomic_store(&gCountGlassGiveup, 0); atomic_store(&gCountGlassHealthFail, 0);
    memset(gGlassPhase, 0, sizeof(gGlassPhase));
    memset(gGlassSurface, 0, sizeof(gGlassSurface));
    memset(gGlassTop, 0, sizeof(gGlassTop)); gGlassTopCount = 0;
    gGlassApplyTotal = 0; gGlassNativeCount = gGlassBlurCount = gGlassOffCount = 0;
    memset(gAreaStat, 0, sizeof(gAreaStat));
    memset(gAreaTop, 0, sizeof(gAreaTop)); gAreaTopCount = 0;
    gPanelOpenDepth = 0; gPanelOpens = 0; gPanelOpenSec = 0.0; gPanelOpenStart = 0.0;
    gPanelFramesWindow = 0; gPanelDropsWindow = 0; gPanelFrameSumWindow = 0.0; gPanelFrameMaxWindow = 0.0;

    // —— 落盘文件清理：面板账本 / 实时流水(.prev) / 标记段 / 死停报告 ——
    NSString *dir = [CalenorConfig logsDirectory];
    NSArray<NSString *> *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:NULL] ?: @[];
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *f in files) {
        BOOL match = [f isEqualToString:@"calenor_panel_perf.txt"]
            || [f isEqualToString:@"calenor_panel_perf_live.txt"]
            || [f isEqualToString:@"calenor_panel_perf_live.txt.prev"]
            || [f hasPrefix:@"calenor_panel_perf_mark_"]
            || [f hasPrefix:@"calenor_stall_"];
        if (match) [fm removeItemAtPath:[dir stringByAppendingPathComponent:f] error:NULL];
    }
    [self resetLogFileHandle];
}

// 账本拷出 → 按累计耗时降序取 Top10 的通用追加器（只在快照时刻调用，不在热路径）
static void CalenorPanelPerfAppendTop10(NSMutableString *out, const struct CalenorPanelPerfStat *src, NSString *title) {
    struct CalenorPanelPerfStat snap[CalenorPanelPerfTagCount];
    memcpy(snap, src, sizeof(snap));

    int order[CalenorPanelPerfTagCount];
    int n = 0;
    for (int i = 0; i < CalenorPanelPerfTagCount; ++i) {
        if (snap[i].count > 0) order[n++] = i;
    }
    // 插入排序（14 项以内），按累计耗时降序
    for (int a = 1; a < n; ++a) {
        int key = order[a]; int b = a - 1;
        while (b >= 0 && snap[order[b]].sumUs < snap[key].sumUs) { order[b+1] = order[b]; --b; }
        order[b + 1] = key;
    }

    [out appendFormat:@"%@\n", title];
    [out appendFormat:@"%-3s %-16s %6s %9s %9s %10s\n", "#", "热点", "次数", "avg(us)", "max(us)", "累计(ms)"];
    [out appendString:@"------------------------------------------------------------\n"];
    int top = MIN(n, 10);
    for (int k = 0; k < top; ++k) {
        int i = order[k];
        double avgUs = snap[i].count ? (double)snap[i].sumUs / (double)snap[i].count : 0.0;
        double totalMs = (double)snap[i].sumUs / 1000.0;
        [out appendFormat:@"%-3d %-16s %6d %9.1f %9llu %10.2f\n",
         k + 1, CalenorPanelPerfTagName((CalenorPanelPerfTag)i), snap[i].count,
         avgUs, (unsigned long long)snap[i].maxUs, totalMs];
    }
    [out appendString:@"\n"];
}

- (void)panelPerfSnapshotToFile {
    // 标量账本一次性拷出；排序/字符串格式化/IO 全部在快照时刻，不进热路径。
    int winCount = 0, accCount = 0;
    for (int i = 0; i < CalenorPanelPerfTagCount; ++i) {
        if (gPanelStats[i].count > 0) winCount++;
        if (gPanelAccStats[i].count > 0) accCount++;
    }
    // 空闲尾窗口（抬手后 0.5s 自动停时常见）没有任何采样段：绝不覆盖上一份有效报告。
    if (winCount == 0 && accCount == 0) return;

    CFTimeInterval now = CFAbsoluteTimeGetCurrent();
    NSMutableString *out = [NSMutableString stringWithCapacity:1536];
    [out appendFormat:@"面板性能 · 切换动作专项 Top10（%@）\n", CalenorPerfStamp()];
    [out appendString:@"用法：点选设置项 / 开关 / 切 tab / 切歌各几下 → 回本页点「刷新」看本次采集账本\n"];
    [out appendString:@"------------------------------------------------------------\n"];
    if (winCount > 0) {
        CFTimeInterval dur = gPanelWindowStart > 0 ? now - gPanelWindowStart : 0.0;
        CalenorPanelPerfAppendTop10(out, gPanelStats,
            [NSString stringWithFormat:@"— 本窗口（最近 %.1fs）—", dur]);
    } else {
        [out appendString:@"— 本窗口无采样段（已空闲），下面为本次会话累计 —\n\n"];
    }
    if (accCount > 0) {
        CFTimeInterval sdur = gPanelSessionStart > 0 ? now - gPanelSessionStart : 0.0;
        CalenorPanelPerfAppendTop10(out, gPanelAccStats,
            [NSString stringWithFormat:@"— 本次会话累计（覆盖 %.1fs）—", sdur]);
    }

    NSString *dir = [CalenorConfig logsDirectory];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL];
    [out writeToFile:[self.class panelPerfFilePath] atomically:YES encoding:NSUTF8StringEncoding error:NULL];
}

- (void)panelPerfTick {
    [self panelPerfSnapshotToFile];
    memset(gPanelStats, 0, sizeof(gPanelStats)); // 1s 滚动窗口：快照后清零再计下一窗口
    gPanelWindowStart = CFAbsoluteTimeGetCurrent(); // 窗口时长按本窗口算，不沿用首个窗口起点
}

- (void)panelPerfStop {
    gPanelOn = NO; // 先落旗：后续桩立即早退，不再写账本
    [gPanelTickTimer invalidate]; gPanelTickTimer = nil;
    [gPanelIdleTimer invalidate]; gPanelIdleTimer = nil;
    [self panelPerfSnapshotToFile];   // 空尾窗口内部已拒绝写盘，最近有效报告得以保留
    memset(gPanelStats, 0, sizeof(gPanelStats));
    for (int i = 0; i < 8; ++i) gPanelActive[i].active = NO;
}

@end
