// FHDiag.m —— 鱼钩诊断（只读，零系统调用）
//
// 【修复-VMAPI】本文件已彻底移除 vm_region_64 / vm_protect / mach_task_self。
//
// 依据（两份崩溃日志实证）：
//   · 2026-12-09 01:16  FishingHook.dylib    → FHMakeWritable → vm_region_64 崩
//   · 2026-12-09 01:38  Calenor-FH-诊断版v2  → FHDiagAddrSafe → vm_region_64 崩
//   两次 pc=0x2585ed658 / lr=0x2585ed64c / far=0x0 完全相同，
//   而调用者、调用时机（dyld 初始化期 vs 游戏运行 21 秒后）都不同。
//   ⇒ 结论：vm_region_64 在本进程内本身就是坏的，谁调都崩，与调用时机无关。
//
// 因此本模块只用「读 Mach-O load command」+「纯算术」拿全部所需信息：
//   · 段区间   ← segment_command_64 的 vmaddr/vmsize（纯内存读）
//   · 可写性   ← segment_command_64 的 maxprot 字段（纯内存读）
//   · 是否越界 ← 算术比较
// 全程不发起任何系统调用。

#import "FHDiag.h"
#import "FHCommon.h"
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <string.h>

static const uintptr_t kDiagVtableVA = 0x10ef0a6e0;   // FishingHook vtable
static const uintptr_t kDiagCatchVA  = 0x106fb55bc;   // 钩取判定函数

static NSString *gDiagReport = nil;

// ---------------------------------------------------------------- 工具（零系统调用）

static int FHDiagFindMainIndex(void) {
    uint32_t n = _dyld_image_count();
    for (uint32_t i = 0; i < n; i++) {
        const char *name = _dyld_get_image_name(i);
        if (!name) continue;
        size_t len = strlen(name);
        if (len >= 11 && strcmp(name + len - 11, "minecraftpe") == 0) return (int)i;
    }
    return -1;
}

// 读指定段的运行时区间与 maxprot。纯内存读，无系统调用。
static bool FHDiagSegInfo(const struct mach_header_64 *mh, intptr_t slide,
                          const char *segname,
                          uintptr_t *lo, uintptr_t *hi, int *maxprot) {
    if (!mh) return false;
    const uint8_t *p = (const uint8_t *)mh + sizeof(struct mach_header_64);
    for (uint32_t i = 0; i < mh->ncmds; i++) {
        const struct load_command *lc = (const struct load_command *)p;
        if (lc->cmdsize == 0) return false;              // 防死循环
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)p;
            if (strncmp(seg->segname, segname, 16) == 0) {
                *lo = (uintptr_t)seg->vmaddr + (uintptr_t)slide;
                *hi = *lo + (uintptr_t)seg->vmsize;
                if (maxprot) *maxprot = (int)seg->maxprot;
                return true;
            }
        }
        p += lc->cmdsize;
    }
    return false;
}

// 纯算术：addr 是否落在 [lo, hi)
static bool FHDiagInRange(uintptr_t addr, uintptr_t lo, uintptr_t hi) {
    return addr >= lo && addr < hi;
}

static NSString *FHDiagProtText(int maxprot) {
    NSMutableString *s = [NSMutableString string];
    [s appendString:(maxprot & VM_PROT_READ)    ? @"R" : @"-"];
    [s appendString:(maxprot & VM_PROT_WRITE)   ? @"W" : @"-"];
    [s appendString:(maxprot & VM_PROT_EXECUTE) ? @"X" : @"-"];
    return s;
}

// ---------------------------------------------------------------- 主流程

void FHDiagRun(void) {
    NSMutableString *r = [NSMutableString string];
    [r appendString:@"【本诊断零系统调用】\n"];

    // ---- 1. 主程序定位 ----
    int idx = FHDiagFindMainIndex();
    if (idx < 0) {
        [r appendString:@"① 主程序：未找到 minecraftpe\n"];
        gDiagReport = [r copy];
        NSLog(@"[FHDiag] %@", gDiagReport);
        return;
    }
    const struct mach_header_64 *mh =
        (const struct mach_header_64 *)_dyld_get_image_header((uint32_t)idx);
    intptr_t slide = _dyld_get_image_vmaddr_slide((uint32_t)idx);
    [r appendFormat:@"① idx=%d slide=0x%llx\n", idx, (long long)slide];

    // ---- 2. __TEXT 区间与 maxprot（纯内存读） ----
    uintptr_t tlo = 0, thi = 0;
    int tmax = 0;
    if (!FHDiagSegInfo(mh, slide, "__TEXT", &tlo, &thi, &tmax)) {
        [r appendString:@"② 读 __TEXT 段失败\n"];
        gDiagReport = [r copy];
        NSLog(@"[FHDiag] %@", gDiagReport);
        return;
    }
    [r appendFormat:@"② __TEXT 0x%llx–0x%llx\n", (long long)tlo, (long long)thi];
    [r appendFormat:@"   maxprot=%@ (0x%x)\n", FHDiagProtText(tmax), tmax];

    // ---- 3. 目标地址是否在区间内（纯算术，不解引用） ----
    // vtable 在 __DATA_CONST（静态区间 [0x10EA04000, 0x10F334000)）；判定函数在 __TEXT
    uintptr_t clo = 0, chi = 0;
    if (!FHDiagSegInfo(mh, slide, "__DATA_CONST", &clo, &chi, NULL)) {
        [r appendString:@"③ 读 __DATA_CONST 段失败\n"];
        gDiagReport = [r copy];
        NSLog(@"[FHDiag] %@", gDiagReport);
        return;
    }
    uintptr_t vtable  = kDiagVtableVA + (uintptr_t)slide;
    uintptr_t catchFn = kDiagCatchVA  + (uintptr_t)slide;
    BOOL vIn = FHDiagInRange(vtable,  clo, chi);
    BOOL cIn = FHDiagInRange(catchFn, tlo, thi);
    [r appendFormat:@"③ vtable 0x%llx（对 __DATA_CONST 0x%llx–0x%llx）：%@\n",
        (long long)vtable, (long long)clo, (long long)chi, vIn ? @"在区间内" : @"越界"];
    [r appendFormat:@"   判定函数 0x%llx（对 __TEXT 0x%llx–0x%llx）：%@\n",
        (long long)catchFn, (long long)tlo, (long long)thi, cIn ? @"在区间内" : @"越界"];

    if (!vIn || !cIn) {
        [r appendString:@"   → 版本与 IPA 不一致，需重算偏移\n"];
        gDiagReport = [r copy];
        NSLog(@"[FHDiag] %@", gDiagReport);
        return;
    }

    // ---- 4. 确认落区间后才读 8 字节，且不当指针用 ----
    // 下界一并校验：vtable-8 必须仍在 __DATA_CONST 区间内，避免读段首越界。
    if (vtable >= clo + sizeof(void *)) {
        uintptr_t typeinfo = *(uintptr_t *)(vtable - sizeof(void *));
        [r appendFormat:@"④ vtable[-1]=0x%llx（仅显示）\n", (long long)typeinfo];
    } else {
        [r appendString:@"④ vtable[-1] 越出段下界，跳过读取\n"];
    }

    // ---- 5. 可写性：读 maxprot 字段，不调 vm_protect ----
    BOOL canWrite = (tmax & VM_PROT_WRITE) != 0;
    [r appendFormat:@"⑤ 代码页：%@\n",
                    canWrite ? @"maxprot 有 W → 理论可写"
                             : @"maxprot 无 W → inline hook 不可行"];

    // ---- 6. 对照组：数据段 maxprot ----
    uintptr_t dlo = 0, dhi = 0;
    int dmax = 0;
    if (FHDiagSegInfo(mh, slide, "__DATA", &dlo, &dhi, &dmax)) {
        [r appendFormat:@"⑥ __DATA maxprot=%@（对照）\n", FHDiagProtText(dmax)];
    } else if (FHDiagSegInfo(mh, slide, "__DATA_CONST", &dlo, &dhi, &dmax)) {
        [r appendFormat:@"⑥ __DATA_CONST maxprot=%@（对照）\n", FHDiagProtText(dmax)];
    }

    [r appendString:@"⑦ 已规避 vm_region_64（实测必崩）\n"];

    gDiagReport = [r copy];
    NSLog(@"[FHDiag] ==== 诊断报告 ====\n%@", gDiagReport);
}

NSString *FHDiagCached(void) {
    return gDiagReport ?: @"诊断未运行";
}
