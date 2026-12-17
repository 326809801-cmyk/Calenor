// FHEntry.m —— 鱼钩范围插件入口（并入 Calenor 载体）
//
// 【加载期安全策略】
//   加载期唯一动作：排队一个 6 秒后的延时任务。
//   不碰游戏内存、不调任何 VM API、不做任何 hook、不读任何指针。
//   真正的安装全部在延时回调里做，且每一步都带校验与护栏。
//
// 【为什么敢放回 constructor】
//   v1 的 constructor 从未被证实是崩溃原因（当时的崩溃来自同包另一个
//   独立 dylib 的 constructor 直接装 hook）。v2/v3 移除 constructor 是
//   排查手段，不是结论。本文件把 constructor 的动作收缩到「只排队」，
//   风险面与一个普通 +load 相当。

#import "FHCommon.h"
#import "FHGameHook.h"
#import "FHDiag.h"
#import "FHLog.h"
#import <Foundation/Foundation.h>

// 真正执行安装（幂等；FHGameHookInstall 内部会自检是否已装）
static void FHBootInstall(void) {
    FHLoadSettings();
    FHLogReset(@"=== Calenor-FH v6-R47-FH-QC（真实位置/速度追踪吸附 + 碰撞箱增强有效化）===\n"
               @"碰撞箱：F0 BlockSource+0xF0 宽相查询盒 + 窄相 d9–d12 分轴垫（W→X/Z、H→Y，两处 thunk 同值；仅本地寄存器，不写实体字段）\n"
               @"追踪吸附：真实位置 P=*(hook+0x288) 的 P+0 与速度 P+0x18；每 tick ≤1.5 格、停 0.35 格、8 格内、写后读回/回滚/熔断\n"
               @"纠正旧锚点：+0x6F4/6F8/6FC 是调参字段不是位置；+0x71C 是计时器不是飞行态；FishingHook 谓词槽在 +0x2E0 不是 +0xD60\n"
               @"类身份守卫：FishingHook vtable/typeinfo + BlockSource vtable 双重校验；锚点不符一律跳过不写，不碰 __TEXT\n");
    FHLog(@"Documents 日志已就绪：%@", FHLogPath() ?: @"(取不到 Documents)");
    FHGameHookInstall();
}

// 加载期只排队，不做任何实际工作。
__attribute__((constructor))
static void FHBootCtor(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(6.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        FHBootInstall();
    });
}

// 辅助功能页按需调用（幂等）
void FHBootLazy(void) {
    FHLoadSettings();
    FHDiagRun();
    if (!FHGameHookInstalled()) {
        FHGameHookInstall();
    }
}
