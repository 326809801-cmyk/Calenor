// HookEngine.m —— 不依赖 CydiaSubstrate 的自实现 hook（arm64 / iOS）
//  - 虚表槽位补丁：只写数据页
//  - inline hook：指令重定位 + 跳板（跳板池放在本 dylib 的 __TEXT 段内，运行时临时改可写）
#import "HookEngine.h"

#include <mach/mach.h>
#include <mach/vm_map.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <libkern/OSCacheControl.h>
#include <pthread.h>
#include <string.h>
#include <stdlib.h>

// ---------------------------------------------------------------- 内存权限

static const size_t kFHPageSize = 0x4000;   // arm64 iOS 16K 页

bool FHMakeWritable(void *addr, size_t len, int *oldProt) {
    uintptr_t start = (uintptr_t)addr & ~(kFHPageSize - 1);
    uintptr_t end   = ((uintptr_t)addr + len + kFHPageSize - 1) & ~(kFHPageSize - 1);
    vm_address_t region = (vm_address_t)start;
    vm_size_t vmsize = 0;
    vm_region_basic_info_data_64_t info;
    mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t port = mach_task_self();
    kern_return_t kr = vm_region_64(port, &region, &vmsize, VM_REGION_BASIC_INFO_64,
                                    (vm_region_info_t)&info, &count, NULL);
    if (kr != KERN_SUCCESS) return false;
    if (oldProt) *oldProt = info.protection;
    // VM_PROT_COPY：写时复制，避免影响共享映射
    kr = vm_protect(port, (vm_address_t)start, (vm_size_t)(end - start), FALSE,
                    info.protection | VM_PROT_WRITE | VM_PROT_COPY);
    return kr == KERN_SUCCESS;
}

void FHRestoreProtection(void *addr, size_t len, int oldProt) {
    uintptr_t start = (uintptr_t)addr & ~(kFHPageSize - 1);
    uintptr_t end   = ((uintptr_t)addr + len + kFHPageSize - 1) & ~(kFHPageSize - 1);
    vm_protect(mach_task_self(), (vm_address_t)start, (vm_size_t)(end - start), FALSE,
               oldProt ? oldProt : (VM_PROT_READ | VM_PROT_EXECUTE));
}

// ---------------------------------------------------------------- 虚表补丁

bool FHVTablePatchInstall(void *vtableAddr, int slot, void *replacement, void **origOut) {
    if (!vtableAddr || !replacement) return false;
    void **slotAddr = (void **)((char *)vtableAddr + (size_t)slot * sizeof(void *));
    int oldProt = 0;
    if (!FHMakeWritable(slotAddr, sizeof(void *), &oldProt)) return false;
    void *orig = *slotAddr;
    *slotAddr = replacement;
    FHRestoreProtection(slotAddr, sizeof(void *), oldProt);
    if (origOut) *origOut = orig;
    return true;
}

bool FHVTablePatchRemove(FHVTablePatch *p) {
    if (!p || !p->slot || !p->original) return false;
    int oldProt = 0;
    if (!FHMakeWritable(p->slot, sizeof(void *), &oldProt)) return false;
    *p->slot = p->original;
    FHRestoreProtection(p->slot, sizeof(void *), oldProt);
    return true;
}

// ---------------------------------------------------------------- 运行时定位

// 找主程序镜像下标；找不到返回 -1。
// 【修复-DIAG】原实现兜底 `return 0`，会把 dylib 自己当成主程序，
// 导致 slide 完全错误、后续解引用野指针必崩。改为显式失败。
static int FHFindMainImageIndex(void) {
    uint32_t n = _dyld_image_count();
    for (uint32_t i = 0; i < n; i++) {
        const char *name = _dyld_get_image_name(i);
        if (!name) continue;
        // 主程序：可执行文件名 minecraftpe
        size_t len = strlen(name);
        if (len >= 11 && strcmp(name + len - 11, "minecraftpe") == 0) return (int)i;
    }
    return -1;   // 显式失败，不再兜底
}

bool FHMainImageFound(void) {
    return FHFindMainImageIndex() >= 0;
}

uintptr_t FHMainImageBase(void) {
    int idx = FHFindMainImageIndex();
    if (idx < 0) return 0;
    const struct mach_header *mh = _dyld_get_image_header((uint32_t)idx);
    return (uintptr_t)mh;
}

intptr_t FHMainImageSlide(void) {
    int idx = FHFindMainImageIndex();
    if (idx < 0) return 0;
    return _dyld_get_image_vmaddr_slide((uint32_t)idx);
}

const char *FHTypeInfoName(void *typeinfo) {
    if (!typeinfo) return NULL;
    // Itanium ABI：__class_type_info { vptr; const char *__name; }
    const char *name = *(const char **)((char *)typeinfo + sizeof(void *));
    return name;
}

// ---------------------------------------------------------------- inline hook

#define FH_HOOK_INSN_COUNT   4                     // 搬走前 4 条指令（16 字节）
#define FH_HOOK_SLOT_SIZE    256                   // 每个跳板预留
#define FH_HOOK_POOL_SIZE    (FH_HOOK_SLOT_SIZE * 32)

// 跳板池。
// 【修复-LOAD】原实现用 __attribute__((section("__TEXT,__fhhook"))) 把它塞进 __TEXT，
// 这是 Calenor-R30 与本包在「加载期」唯一的段级差异（8192 字节），
// 而实测崩溃发生在 0.6~0.8 秒的加载期。改为普通静态数组，落进 __DATA/__bss。
// 附带好处：普通静态数组默认可写，跳板不再需要 vm_protect。
static uint8_t gHookPool[FH_HOOK_POOL_SIZE] __attribute__((aligned(16)));
static size_t gHookPoolUsed = 0;
static pthread_mutex_t gHookLock = PTHREAD_MUTEX_INITIALIZER;

typedef struct {
    uint32_t *buf;
    size_t    used;      // 已写字节
    size_t    cap;       // 容量字节
} FHAsm;

static bool fhEmit(FHAsm *a, uint32_t insn) {
    if (a->used + 4 > a->cap) return false;
    a->buf[a->used / 4] = insn;
    a->used += 4;
    return true;
}

static bool fhEmit64(FHAsm *a, uint64_t v) {
    if (a->used + 8 > a->cap) return false;
    memcpy((uint8_t *)a->buf + a->used, &v, 8);
    a->used += 8;
    return true;
}

// mov xd, #imm64（最多 4 条 movz/movk）
static bool fhEmitMovImm64(FHAsm *a, int rd, uint64_t v) {
    bool ok = fhEmit(a, 0xD2800000u | ((uint32_t)(v & 0xFFFF) << 5) | (uint32_t)rd);          // movz
    for (int shift = 16; shift < 64; shift += 16) {
        uint16_t part = (uint16_t)((v >> shift) & 0xFFFF);
        if (!part) continue;
        ok = ok && fhEmit(a, 0xF2800000u | ((uint32_t)part << 5) | ((uint32_t)shift << 21) | (uint32_t)rd); // movk
    }
    return ok;
}

// 绝对跳转：ldr x16, #8 ; br x16 ; .quad target   （link=true 时用 blr）
static bool fhEmitAbsJump(FHAsm *a, void *target, bool link, int scratch) {
    uint32_t ldr = 0x58000040u | (uint32_t)scratch;      // ldr xS, #8  (imm19=2)
    uint32_t br  = (link ? 0xD63F0000u : 0xD61F0000u) | ((uint32_t)scratch << 5);
    return fhEmit(a, ldr) && fhEmit(a, br) && fhEmit64(a, (uint64_t)(uintptr_t)target);
}

static int64_t fhSignExtend(uint64_t v, int bits) {
    uint64_t m = 1ull << (bits - 1);
    return (int64_t)((v ^ m) - m);
}

// 判断一条指令是否"用到"某个寄存器（保守：rd/rn/rm/rt 位置任一命中即算）
static bool fhInsnUsesReg(uint32_t insn, int reg) {
    int fields[4] = { (int)(insn & 0x1F), (int)((insn >> 5) & 0x1F),
                      (int)((insn >> 10) & 0x1F), (int)((insn >> 16) & 0x1F) };
    for (int i = 0; i < 4; i++) if (fields[i] == reg) return true;
    return false;
}

// 把 pc 处的 4 条指令重定位进跳板
static bool fhRelocate(uint32_t *src, uint32_t *dst, size_t dstCap, int scratch) {
    FHAsm a = { dst, 0, dstCap };
    for (int i = 0; i < FH_HOOK_INSN_COUNT; i++) {
        uint32_t insn = src[i];
        uint64_t pc = (uint64_t)(uintptr_t)(src + i);

        // ADRP
        if ((insn & 0x9F000000u) == 0x90000000u) {
            int rd = (int)(insn & 0x1F);
            uint64_t immlo = (insn >> 29) & 3;
            uint64_t immhi = (insn >> 5) & 0x7FFFF;
            int64_t imm = fhSignExtend((immhi << 2) | immlo, 21);
            uint64_t page = (pc & ~0xFFFull) + ((uint64_t)imm << 12);
            if (!fhEmitMovImm64(&a, rd, page)) return false;
            continue;
        }
        // ADR
        if ((insn & 0x9F000000u) == 0x10000000u) {
            int rd = (int)(insn & 0x1F);
            uint64_t immlo = (insn >> 29) & 3;
            uint64_t immhi = (insn >> 5) & 0x7FFFF;
            int64_t imm = fhSignExtend((immhi << 2) | immlo, 21);
            if (!fhEmitMovImm64(&a, rd, pc + (uint64_t)imm)) return false;
            continue;
        }
        // LDR literal（32/64 位整数）
        if ((insn & 0x3B000000u) == 0x18000000u) {
            uint32_t opc = insn & 0xFF000000u;
            if (opc != 0x18000000u && opc != 0x58000000u) return false;  // 其他变体不搬，放弃
            int rt = (int)(insn & 0x1F);
            bool is64 = ((insn >> 30) & 1) != 0;
            int64_t off = fhSignExtend((insn >> 5) & 0x7FFFF, 19) * 4;
            uint64_t target = pc + (uint64_t)off;
            int s = (rt == scratch) ? (scratch == 16 ? 17 : 16) : scratch;
            if (!fhEmitMovImm64(&a, s, target)) return false;
            // ldr xt, [xs]
            uint32_t ldr = (is64 ? 0xF9400000u : 0xB9400000u) | ((uint32_t)s << 5) | (uint32_t)rt;
            if (!fhEmit(&a, ldr)) return false;
            continue;
        }
        // B / BL
        if ((insn & 0xFC000000u) == 0x14000000u || (insn & 0xFC000000u) == 0x94000000u) {
            bool link = ((insn & 0xFC000000u) == 0x94000000u);
            int64_t off = fhSignExtend(insn & 0x03FFFFFFu, 26) * 4;
            if (!fhEmitAbsJump(&a, (void *)(pc + (uint64_t)off), link, scratch)) return false;
            continue;
        }
        // B.cond
        if ((insn & 0xFF000010u) == 0x54000000u) {
            int cond = (int)(insn & 0xF);
            int64_t off = fhSignExtend((insn >> 5) & 0x7FFFF, 19) * 4;
            // 条件取反，跳过后面 16 字节的绝对跳转
            uint32_t inv = (insn & 0xFF000000u) | ((uint32_t)4u << 5) | (uint32_t)(cond ^ 1);
            if (!fhEmit(&a, inv)) return false;
            if (!fhEmitAbsJump(&a, (void *)(pc + (uint64_t)off), false, scratch)) return false;
            continue;
        }
        // CBZ / CBNZ
        if ((insn & 0x7E000000u) == 0x34000000u) {
            bool nonZero = ((insn >> 24) & 1) != 0;
            int64_t off = fhSignExtend((insn >> 5) & 0x7FFFF, 19) * 4;
            uint32_t inv = (insn & 0xFF000000u & ~0x01000000u)
                         | ((uint32_t)(nonZero ? 0 : 1) << 24) | ((uint32_t)4u << 5);
            if (!fhEmit(&a, inv)) return false;
            if (!fhEmitAbsJump(&a, (void *)(pc + (uint64_t)off), false, scratch)) return false;
            continue;
        }
        // TBZ / TBNZ
        if ((insn & 0x7E000000u) == 0x36000000u) {
            bool nonZero = ((insn >> 24) & 1) != 0;
            int64_t off = fhSignExtend((insn >> 5) & 0x3FFF, 14) * 4;
            uint32_t inv = (insn & 0xFF000000u & ~0x01000000u)
                         | ((uint32_t)(nonZero ? 0 : 1) << 24) | ((uint32_t)4u << 5);
            if (!fhEmit(&a, inv)) return false;
            if (!fhEmitAbsJump(&a, (void *)(pc + (uint64_t)off), false, scratch)) return false;
            continue;
        }
        // 其余：原样拷贝
        if (!fhEmit(&a, insn)) return false;
    }
    // 跳回原函数 +16
    if (!fhEmitAbsJump(&a, (void *)(src + FH_HOOK_INSN_COUNT), false, scratch)) return false;
    return true;
}

bool FHInlineHook(void *target, void *replacement, void **origOut) {
    if (!target || !replacement) return false;
    uint32_t *src = (uint32_t *)target;

    pthread_mutex_lock(&gHookLock);

    if (gHookPoolUsed + FH_HOOK_SLOT_SIZE > FH_HOOK_POOL_SIZE) {
        pthread_mutex_unlock(&gHookLock);
        return false;
    }
    uint32_t *tramp = (uint32_t *)(gHookPool + gHookPoolUsed);

    // 选一个没被前 4 条指令用到的临时寄存器
    int scratch = 16;
    bool uses16 = false, uses17 = false;
    for (int i = 0; i < FH_HOOK_INSN_COUNT; i++) {
        if (fhInsnUsesReg(src[i], 16)) uses16 = true;
        if (fhInsnUsesReg(src[i], 17)) uses17 = true;
    }
    if (uses16 && uses17) { pthread_mutex_unlock(&gHookLock); return false; }
    if (uses16) scratch = 17;

    // 写跳板
    int oldProt = 0;
    if (!FHMakeWritable(tramp, FH_HOOK_SLOT_SIZE, &oldProt)) {
        pthread_mutex_unlock(&gHookLock);
        return false;
    }
    memset(tramp, 0, FH_HOOK_SLOT_SIZE);
    bool ok = fhRelocate(src, tramp, FH_HOOK_SLOT_SIZE - 16, scratch);
    FHRestoreProtection(tramp, FH_HOOK_SLOT_SIZE, oldProt);
    if (!ok) {
        pthread_mutex_unlock(&gHookLock);
        return false;
    }
    sys_icache_invalidate(tramp, FH_HOOK_SLOT_SIZE);

    // 写目标入口：ldr xS, #8 ; br xS ; .quad replacement
    uint32_t patch[4];
    patch[0] = 0x58000040u | (uint32_t)scratch;
    patch[1] = 0xD61F0000u | ((uint32_t)scratch << 5);
    uint64_t rep = (uint64_t)(uintptr_t)replacement;
    memcpy(&patch[2], &rep, 8);

    if (!FHMakeWritable(src, sizeof(patch), &oldProt)) {
        pthread_mutex_unlock(&gHookLock);
        return false;
    }
    memcpy(src, patch, sizeof(patch));
    FHRestoreProtection(src, sizeof(patch), oldProt);
    sys_icache_invalidate(src, sizeof(patch));

    gHookPoolUsed += FH_HOOK_SLOT_SIZE;
    pthread_mutex_unlock(&gHookLock);

    if (origOut) *origOut = (void *)tramp;
    return true;
}
