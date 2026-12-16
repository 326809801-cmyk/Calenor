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
    FHLogReset(@"=== Calenor-FH v6-R31-FH-QC（R30 UI + 鱼钩 + 快捷发言 三合一；F0 宽相盒放大 + sret 透传 + BlockSource 类守卫）===\n"
               @"判定正主=窄相垫 d9–d12（.5844–.586C 装载 / .5AD8·.5AE0·.5AF0·.5AF8 唯一四处消费）\n"
               @"窄相垫：候选实体 vtable+0x158 thunk，仅返回地址==.5914（判定站点）才改写 d9–d12，其余纯尾调用原函数\n"
               @"鱼钩：F0 宽相盒 ±1.0 按 (1+R) 放大（R 上限 10.0）；hook 透传 x8(sret)；类守卫只认 BlockSource\n"
               @"R=0 = 一字不写 = 与原版逐位一致；不写实体字段、不碰 __TEXT\n");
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
