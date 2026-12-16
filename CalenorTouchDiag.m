// CalenorTouchDiag.m — r17 触控诊断（把“不跟手/断触”变成可量化、可归因的数字）
//
// 为什么要有它：用户反馈“明显不跟手”，但性能日志只有帧率/内存/慢段，**没有一条是关于触摸本身的**。
// 于是只能靠猜（改 hook、减窗口、删特效），改完也不知道对不对。本模块把触摸链路拆成四个可判定的量：
//
//   ① 到达延迟 lat = CACurrentMediaTime() - event.timestamp
//      （event.timestamp 是触摸在系统侧发生时刻，同一 mach 时钟；差值 = 系统到本进程的排队时间）
//      → 高 = 主线程被占满（UI 重建/渲染/HANG），跟手指的是**延迟**而不是帧率
//   ② 游戏处理耗时 game = 原 IMP 返回到桩进入之后那段（即我们调用 g_yxOrigSendEvent 的耗时）
//      → 高 = 游戏自己慢（或其它 tweak 插件慢），与本插件无关，这个量能直接甩锅/自证
//   ③ 插件自身耗时 plug = 本桩内除原 IMP 外的全部工作
//      → 高 = 我们自己拖慢了触摸，属于必须优化项
//   ④ 事件流断流 gap = 相邻两个触摸事件的最大间隔，以及 began/moved/ended/cancelled 计数
//      → began 多、moved 少 = 触摸被取消（手势/窗口抢）；gap 大而 fps 正常 = 系统级断触
//
// 设计红线：默认关闭，只有开“性能日志”时才启用；关闭时热路径只多一条 static BOOL 读。
// 计数全在主线程（sendEvent 只在主线程），无需锁；不使用 ObjC 消息、不分配对象（仅报告时拼串）。

#import "CalenorTouchDiag.h"
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <string.h>

// CPSHUD 提供的钩子管理（C 级，避免跨文件 ObjC 依赖）
extern void CalenorTouchHookEnsure(void);
extern BOOL CalenorTouchHookIsInstalled(void);

#define kTD_BUCKETS 40   // 0..39ms，1ms 一桶；>=40ms 归入最后一桶

static BOOL gTDOn = NO;

static struct {
    // 窗口内计数
    unsigned int ev;        // sendEvent 次数
    unsigned int tev;       // 触摸类事件次数
    unsigned int began, moved, ended, cancelled;
    unsigned int cancelRecognizer, cancelSystem;
    unsigned int hitTestCalled, hitIntercept;
    unsigned int maxFingers;
    // 延迟直方图（ms）
    unsigned int latBuckets[kTD_BUCKETS];
    double latSum, latMax;
    unsigned int latOver8, latOver16;
    // 游戏 / 插件耗时（ms）
    double gameSum, gameMax;
    double plugSum, plugMax;
    // 断流
    double lastTouchTs;
    double gapMax;
    unsigned int gapOver50;
} s;

// 复位窗口统计
TD_HIDDEN void CalenorTouchDiagResetWindow(void) {
    memset(&s, 0, sizeof(s));
}

TD_HIDDEN void CalenorTouchDiagSetEnabled(BOOL on) {
    gTDOn = on;
    if (on) {
        CalenorTouchHookEnsure();   // 诊断必须挂上 sendEvent 旁路才拿得到数据（CPS 关闭时也要装）
        CalenorTouchDiagResetWindow();
    } else {
        CalenorTouchDiagResetWindow();
        // 关闭后由 CPSHUD 的“无观察者则卸载”逻辑决定是否恢复原 IMP（不在本模块强拆，
        // 否则会把正在用的 CPS/3D 拖动一起打断）
    }
}

TD_HIDDEN BOOL CalenorTouchDiagIsOn(void) { return gTDOn; }

TD_HIDDEN void CalenorTouchDiagNoteHitTest(BOOL intercepted) {
    if (!gTDOn) return;
    s.hitTestCalled += 1;
    if (intercepted) s.hitIntercept += 1;
}

// 每个 sendEvent 调用一次。arriveTs: 进入桩的时刻；afterOrigTs: 原实现返回时刻；now 由内部取。
TD_HIDDEN void CalenorTouchDiagNoteEvent(UIEvent *event, double arriveTs, double afterOrigTs) {
    if (!gTDOn || !event) return;
    double now = CACurrentMediaTime();
    s.ev += 1;

    // ② 游戏处理耗时（原 IMP）
    double gameMs = (afterOrigTs - arriveTs) * 1000.0;
    if (gameMs < 0) gameMs = 0;
    s.gameSum += gameMs;
    if (gameMs > s.gameMax) s.gameMax = gameMs;

    // ③ 插件自身耗时（本桩其余部分）
    double plugMs = (now - afterOrigTs) * 1000.0;
    if (plugMs < 0) plugMs = 0;
    s.plugSum += plugMs;
    if (plugMs > s.plugMax) s.plugMax = plugMs;

    if (event.type != UIEventTypeTouches) return;
    s.tev += 1;

    // ① 到达延迟
    double latMs = (arriveTs - event.timestamp) * 1000.0;
    if (latMs < 0) latMs = 0;   // 时钟域异常时钳位，不污染统计
    s.latSum += latMs;
    if (latMs > s.latMax) s.latMax = latMs;
    if (latMs > 8.0) s.latOver8 += 1;
    if (latMs > 16.0) s.latOver16 += 1;
    unsigned int b = (unsigned int)latMs;
    if (b >= kTD_BUCKETS) b = kTD_BUCKETS - 1;
    s.latBuckets[b] += 1;

    // ④ 断流 + 各阶段计数
    double ts = event.timestamp;
    if (s.lastTouchTs > 0) {
        double gap = (ts - s.lastTouchTs) * 1000.0;
        if (gap > s.gapMax) s.gapMax = gap;
        if (gap > 50.0) s.gapOver50 += 1;
    }
    s.lastTouchTs = ts;

    @try {
        unsigned int fingers = 0;
        for (UITouch *t in [event allTouches]) {
            fingers += 1;
            switch (t.phase) {
                case UITouchPhaseBegan:   s.began += 1; break;
                case UITouchPhaseMoved:   s.moved += 1; break;
                case UITouchPhaseEnded:   s.ended += 1; break;
                case UITouchPhaseCancelled:
                    s.cancelled += 1;
                    if (t.gestureRecognizers.count > 0) s.cancelRecognizer += 1; else s.cancelSystem += 1;
                    break;
                default: break;
            }
        }
        if (fingers > s.maxFingers) s.maxFingers = fingers;
    } @catch (__unused NSException *e) { /* 观测绝不影响触摸下发 */ }
}

static double TDPercentile(const CalenorTouchSnapshot *snap, unsigned int total, double pct) {
    if (total == 0) return 0.0;
    unsigned int target = (unsigned int)((double)total * pct);
    if (target < 1) target = 1;
    unsigned int acc = 0;
    for (unsigned int i = 0; i < kTD_BUCKETS; i++) {
        acc += snap->latBuckets[i];
        if (acc >= target) return (double)i + 0.5;
    }
    return (double)kTD_BUCKETS;
}

TD_HIDDEN void CalenorTouchDiagSnapshotAndReset(void *outSnapshot, size_t size) {
    if (!gTDOn || !outSnapshot || size < sizeof(CalenorTouchSnapshot)) {
        CalenorTouchDiagResetWindow();
        if (outSnapshot && size >= sizeof(CalenorTouchSnapshot)) memset(outSnapshot, 0, sizeof(CalenorTouchSnapshot));
        return;
    }
    CalenorTouchSnapshot *out = outSnapshot;
    memset(out, 0, sizeof(*out));
    out->ev = s.ev; out->tev = s.tev; out->began = s.began; out->moved = s.moved;
    out->ended = s.ended; out->cancelled = s.cancelled; out->cancelRecognizer = s.cancelRecognizer;
    out->cancelSystem = s.cancelSystem; out->hitTestCalled = s.hitTestCalled; out->hitIntercept = s.hitIntercept;
    out->maxFingers = s.maxFingers;
    memcpy(out->latBuckets, s.latBuckets, sizeof(out->latBuckets));
    out->latSum = s.latSum; out->latMax = s.latMax; out->gameSum = s.gameSum; out->gameMax = s.gameMax;
    out->plugSum = s.plugSum; out->plugMax = s.plugMax; out->gapMax = s.gapMax;
    out->latOver8 = s.latOver8; out->latOver16 = s.latOver16; out->gapOver50 = s.gapOver50;
    out->hasData = s.tev > 0;
    CalenorTouchDiagResetWindow();
}

TD_HIDDEN NSString *CalenorTouchDiagFormatReport(const CalenorTouchSnapshot *snap) {
    if (!snap || !snap->hasData) return nil;
    double p50 = TDPercentile(snap, snap->tev, 0.50);
    double p95 = TDPercentile(snap, snap->tev, 0.95);
    double latAvg = snap->latSum / (double)snap->tev;
    double gameAvg = snap->ev > 0 ? snap->gameSum / (double)snap->ev : 0;
    double plugAvg = snap->ev > 0 ? snap->plugSum / (double)snap->ev : 0;

    NSString *verdict;
    if (snap->plugMax > 2.0 || plugAvg > 0.6) {
        verdict = @"插件自身拖慢（plug 高）";
    } else if (snap->hitIntercept > 0) {
        verdict = @"悬浮层 hitTest 命中（intercept>0，核编辑态/HUD 区域）";
    } else if (snap->gameMax > 16.0 || gameAvg > 4.0) {
        verdict = @"游戏/其它tweak处理慢（game 高）";
    } else if (p95 > 8.0 || snap->latOver16 > 0) {
        verdict = @"主线程被占满（lat 高，去查 SLOW/HANG scope）";
    } else if (snap->gapOver50 > 0) {
        verdict = @"事件流断流（系统层/断触）";
    } else if (snap->began > 0 && snap->moved < snap->began * 3) {
        verdict = @"moved 偏少，触摸可能被取消或未持续送达";
    } else if (snap->cancelled > 0) {
        verdict = @"存在 cancelled，有手势/窗口在抢触摸";
    } else {
        verdict = @"本窗口正常";
    }

    return [NSString stringWithFormat:
        @"TOUCH 10s: ev=%u tev=%u b=%u m=%u e=%u c=%u cR=%u cS=%u hit=%u intercept=%u f=%u | lat avg=%.1f p50=%.1f p95=%.1f max=%.1f >8=%u >16=%u | game avg=%.2f max=%.2f | plug avg=%.2f max=%.2f | gap max=%.0f >50=%u || %@",
        snap->ev, snap->tev, snap->began, snap->moved, snap->ended, snap->cancelled, snap->cancelRecognizer, snap->cancelSystem,
        snap->hitTestCalled, snap->hitIntercept, snap->maxFingers,
        latAvg, p50, p95, snap->latMax, snap->latOver8, snap->latOver16,
        gameAvg, snap->gameMax, plugAvg, snap->plugMax,
        snap->gapMax, snap->gapOver50, verdict];
}
