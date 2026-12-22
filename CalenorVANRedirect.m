// CalenorVANRedirect.m — R154 客户端切换：文件读取路径重定向（不搬游戏目录、不动 App 包）。
//
// 与 R153 的区别：
//  1) 槽位定位：不再靠“GOT 槽值 == dlsym 地址”去猜，而是解析主程序 Mach-O 的
//     LC_DYLD_CHAINED_FIXUPS 导入绑定表，直接把绑定到 _fopen/_open/_open_dprotected_np/_openat/
//     _stat/_lstat/_statfs/_access/_faccessat/_opendir/___opendir2 的 GOT 槽找出来。
//     即使其它插件（如 IPA 自带 libYuChen_Encryption / libYuChenLuncher）先用 fishhook 改过槽值，
//     也照样能找到并接管。旧“按值扫描”保留为无 chained fixups 时的备选。
//  2) 链式接管：改写前记下槽里原来的函数地址（prevImpl），包装函数先做路径映射，再调用 prevImpl；
//     不绕过先前安装的 Hook（保持其它插件行为，谁先装都不会形成环）。
//  3) 覆盖范围：补上 3.10.10 主程序实际导入但 R153 漏掉的路径类接口（open_dprotected_np / statfs /
//     faccessat / ___opendir2），避免“半客户端”混合读取。
//  4) 自动降级：核心槽（fopen/open 之一 + opendir/__opendir2 之一）没找到时拒绝开启 overlay，
//     保持默认客户端，绝不半残拦截；诊断里能直接看到每个符号的槽数。
//  5) 安全性：只改写指针值等于导入表绑定目标的 GOT 槽；跳过 __auth_got（PAC 签名槽）；按段恢复页权限。
//     arm64 主程序（3.10.10）的 __DATA_CONST,__got 为 DYLD_CHAINED_PTR_64_OFFSET（非 PAC，步长 4）。
#import "CalenorVANRedirect.h"
#import "CalenorDiag.h"
#import <dirent.h>
#import <dlfcn.h>
#import <fcntl.h>
#import <mach/mach.h>
#import <mach/vm_map.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <stdarg.h>
#import <stdatomic.h>
#import <stdint.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <sys/mount.h>
#import <sys/stat.h>
#import <unistd.h>

#ifndef LC_DYLD_CHAINED_FIXUPS
#define LC_DYLD_CHAINED_FIXUPS 0x80000034
#endif

static const char *const kVanillaNeedle = "data/resource_packs/vanilla_netease";

static _Atomic(char *) gOverlayDir = NULL;
static int gInstallDone = 0;
static int gCoreOK = 0;

typedef enum {
    CLNHookFopen = 0,
    CLNHookOpen,
    CLNHookOpenDP,
    CLNHookOpenat,
    CLNHookStat,
    CLNHookLstat,
    CLNHookStatfs,
    CLNHookAccess,
    CLNHookFaccessat,
    CLNHookOpendir,
    CLNHookOpendir2,
    CLNHookCount
} CLNHookKind;

typedef struct {
    const char *display;
    const char *fallbackA;
    const char *fallbackB;
    uintptr_t wrapper;
    uintptr_t fallback;   // dlsym 得到的最初函数地址（无 prevImpl 时兜底）
    uintptr_t prevImpl;   // 改写槽位前槽里原来的地址（可能是别的插件 Hook）
    int slotsFound;
    int slotsPatched;
    int preHooked;
    int mixedPrev;
} CLNHookDesc;

static CLNHookDesc gHooks[CLNHookCount];

static uintptr_t CLNStripPointer(uintptr_t p) {
    return p & 0x0000FFFFFFFFFFFFULL;
}

/// 命中 vanilla_netease 前缀则返回 malloc 出来的 overlay 路径（调用者 free）；否则 NULL。
static char *CLNMapAllocWithOverlay(const char *path, const char *ov) {
    if (!path || !*path) return NULL;
    if (!ov || !*ov) return NULL;
    const char *hit = strstr(path, kVanillaNeedle);
    if (!hit) return NULL;
    const char *rest = hit + strlen(kVanillaNeedle);
    if (*rest == '/' || *rest == '\\') rest++;
    if (strstr(rest, "..")) return NULL;
    size_t olen = strlen(ov), rlen = strlen(rest);
    char *out = (char *)malloc(olen + 1 + rlen + 1);
    if (!out) return NULL;
    memcpy(out, ov, olen);
    if (rlen == 0) {
        out[olen] = '\0';
    } else {
        out[olen] = '/';
        memcpy(out + olen + 1, rest, rlen + 1);
    }
    return out;
}

static char *CLNMapAlloc(const char *path) {
    return CLNMapAllocWithOverlay(path, atomic_load_explicit(&gOverlayDir, memory_order_acquire));
}

NSString *CalenorVANRedirectMapPath(NSString *path, NSString *overlayDir) {
    if (![path isKindOfClass:NSString.class] || !path.length) return nil;
    if (![overlayDir isKindOfClass:NSString.class] || !overlayDir.length) return nil;
    // R154：按参数里的 overlayDir 映射（R153 误用了全局 overlay，导致自检 6 项映射在默认客户端时必失败）。
    const char *mapped = CLNMapAllocWithOverlay(path.UTF8String, overlayDir.UTF8String);
    if (!mapped) return nil;
    NSString *out = [NSString stringWithUTF8String:mapped];
    free((void *)mapped);
    return out;
}

#pragma mark - 包装函数（先查 overlay，失败/缺失回退原函数；原函数 = 链上的 prevImpl）

static uintptr_t CLNPrevForKind(int kind) {
    if (kind < 0 || kind >= CLNHookCount) return 0;
    return gHooks[kind].prevImpl ? gHooks[kind].prevImpl : gHooks[kind].fallback;
}

static FILE *CLNWrapFopen(const char *path, const char *mode) {
    FILE *(*fn)(const char *, const char *) = (FILE *(*)(const char *, const char *))CLNPrevForKind(CLNHookFopen);
    if (!fn) return NULL;
    if (path && mode) {
        char *mapped = CLNMapAlloc(path);
        if (mapped) {
            FILE *f = fn(mapped, mode);
            free(mapped);
            if (f) return f;
        }
    }
    return fn(path, mode);
}

static int CLNWrapOpen(const char *path, int flags, ...) {
    mode_t mode = 0;
    if (flags & O_CREAT) {
        va_list ap;
        va_start(ap, flags);
        mode = (mode_t)va_arg(ap, int);
        va_end(ap);
    }
    int (*fn)(const char *, int, ...) = (int (*)(const char *, int, ...))CLNPrevForKind(CLNHookOpen);
    if (!fn) return -1;
    if (path) {
        char *mapped = CLNMapAlloc(path);
        if (mapped) {
            int fd = fn(mapped, flags, mode);
            free(mapped);
            if (fd >= 0) return fd;
        }
    }
    return fn(path, flags, mode);
}

static int CLNWrapOpenDP(const char *path, int flags, int dclass, int dpflags, ...) {
    mode_t mode = 0;
    if (flags & O_CREAT) {
        va_list ap;
        va_start(ap, dpflags);
        mode = (mode_t)va_arg(ap, int);
        va_end(ap);
    }
    int (*fn)(const char *, int, int, int, ...) = (int (*)(const char *, int, int, int, ...))CLNPrevForKind(CLNHookOpenDP);
    if (!fn) return -1;
    if (path) {
        char *mapped = CLNMapAlloc(path);
        if (mapped) {
            int fd = fn(mapped, flags, dclass, dpflags, mode);
            free(mapped);
            if (fd >= 0) return fd;
        }
    }
    return fn(path, flags, dclass, dpflags, mode);
}

static int CLNWrapOpenat(int dirfd, const char *path, int flags, ...) {
    mode_t mode = 0;
    if (flags & O_CREAT) {
        va_list ap;
        va_start(ap, flags);
        mode = (mode_t)va_arg(ap, int);
        va_end(ap);
    }
    int (*fn)(int, const char *, int, ...) = (int (*)(int, const char *, int, ...))CLNPrevForKind(CLNHookOpenat);
    if (!fn) return -1;
    if (path && path[0] == '/') { // 只有绝对路径能直接安全替换；相对路径带 dirfd 交给原函数
        char *mapped = CLNMapAlloc(path);
        if (mapped) {
            int fd = fn(dirfd, mapped, flags, mode);
            free(mapped);
            if (fd >= 0) return fd;
        }
    }
    return fn(dirfd, path, flags, mode);
}

static int CLNWrapStat(const char *path, struct stat *buf) {
    int (*fn)(const char *, struct stat *) = (int (*)(const char *, struct stat *))CLNPrevForKind(CLNHookStat);
    if (!fn) return -1;
    if (path) {
        char *mapped = CLNMapAlloc(path);
        if (mapped) {
            int r = fn(mapped, buf);
            free(mapped);
            if (r == 0) return 0;
        }
    }
    return fn(path, buf);
}

static int CLNWrapLstat(const char *path, struct stat *buf) {
    int (*fn)(const char *, struct stat *) = (int (*)(const char *, struct stat *))CLNPrevForKind(CLNHookLstat);
    if (!fn) return -1;
    if (path) {
        char *mapped = CLNMapAlloc(path);
        if (mapped) {
            int r = fn(mapped, buf);
            free(mapped);
            if (r == 0) return 0;
        }
    }
    return fn(path, buf);
}

static int CLNWrapStatfs(const char *path, struct statfs *buf) {
    int (*fn)(const char *, struct statfs *) = (int (*)(const char *, struct statfs *))CLNPrevForKind(CLNHookStatfs);
    if (!fn) return -1;
    if (path) {
        char *mapped = CLNMapAlloc(path);
        if (mapped) {
            int r = fn(mapped, buf);
            free(mapped);
            if (r == 0) return 0;
        }
    }
    return fn(path, buf);
}

static int CLNWrapAccess(const char *path, int mode) {
    int (*fn)(const char *, int) = (int (*)(const char *, int))CLNPrevForKind(CLNHookAccess);
    if (!fn) return -1;
    if (path) {
        char *mapped = CLNMapAlloc(path);
        if (mapped) {
            int r = fn(mapped, mode);
            free(mapped);
            if (r == 0) return 0;
        }
    }
    return fn(path, mode);
}

static int CLNWrapFaccessat(int dirfd, const char *path, int mode, int flags) {
    int (*fn)(int, const char *, int, int) = (int (*)(int, const char *, int, int))CLNPrevForKind(CLNHookFaccessat);
    if (!fn) return -1;
    if (path && path[0] == '/') {
        char *mapped = CLNMapAlloc(path);
        if (mapped) {
            int r = fn(dirfd, mapped, mode, flags);
            free(mapped);
            if (r == 0) return 0;
        }
    }
    return fn(dirfd, path, mode, flags);
}

static DIR *CLNWrapOpendir(const char *path) {
    DIR *(*fn)(const char *) = (DIR *(*)(const char *))CLNPrevForKind(CLNHookOpendir);
    if (!fn) return NULL;
    if (path) {
        char *mapped = CLNMapAlloc(path);
        if (mapped) {
            DIR *d = fn(mapped);
            free(mapped);
            if (d) return d;
        }
    }
    return fn(path);
}

static DIR *CLNWrapOpendir2(const char *path, int flags) {
    DIR *(*fn)(const char *, int) = (DIR *(*)(const char *, int))CLNPrevForKind(CLNHookOpendir2);
    if (!fn) return NULL;
    if (path) {
        char *mapped = CLNMapAlloc(path);
        if (mapped) {
            DIR *d = fn(mapped, flags);
            free(mapped);
            if (d) return d;
        }
    }
    return fn(path, flags);
}

#pragma mark - 槽位改写

static int CLNPatchSlot(uintptr_t slot, int kind, BOOL dataConst) {
    if (!slot || kind < 0 || kind >= CLNHookCount) return 0;
    uintptr_t *p = (uintptr_t *)slot;
    uintptr_t cur = *p;
    uintptr_t wrap = gHooks[kind].wrapper;
    if (CLNStripPointer(cur) == CLNStripPointer(wrap)) return 0;
    uintptr_t old = CLNStripPointer(cur);
    if (old) {
        if (!gHooks[kind].prevImpl) {
            gHooks[kind].prevImpl = old;
        } else if (CLNStripPointer(gHooks[kind].prevImpl) != old) {
            gHooks[kind].mixedPrev++;
        }
        if (gHooks[kind].fallback && old != CLNStripPointer(gHooks[kind].fallback)) {
            gHooks[kind].preHooked++;
        }
    }
    uintptr_t pageSize = (uintptr_t)getpagesize();
    uintptr_t page = slot & ~(pageSize - 1);
    vm_prot_t restore = dataConst ? VM_PROT_READ : (VM_PROT_READ | VM_PROT_WRITE);
    kern_return_t kr = vm_protect(mach_task_self(), (vm_address_t)page, (vm_size_t)pageSize, FALSE,
                                  VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
    if (kr != KERN_SUCCESS) return 0;
    *p = wrap;
    vm_protect(mach_task_self(), (vm_address_t)page, (vm_size_t)pageSize, FALSE, restore);
    gHooks[kind].slotsPatched++;
    return 1;
}

#pragma mark - Mach-O 导入表（LC_DYLD_CHAINED_FIXUPS）解析

typedef struct {
    char name[16];
    uint64_t vmaddr;
    uint64_t vmsize;
    uint32_t initprot;
} CLNSegInfo;

#define CLN_MAX_SEGS 32

typedef struct {
    uint32_t fixups_version;
    uint32_t starts_offset;
    uint32_t imports_offset;
    uint32_t symbols_offset;
    uint32_t imports_count;
    uint32_t imports_format;
    uint32_t symbols_format;
} CLNChainedHeader;

typedef struct {
    uint32_t size;
    uint16_t page_size;
    uint16_t pointer_format;
    uint64_t segment_offset;
    uint32_t max_valid_pointer;
    uint16_t page_count;
} CLNStartsInSegment;

static int CLNKindForImport(const char *sym) {
    if (!sym) return -1;
    if (!strcmp(sym, "_fopen") || !strcmp(sym, "_fopen$DARWIN_EXTSN")) return CLNHookFopen;
    if (!strcmp(sym, "_open") || !strcmp(sym, "_open$NOCANCEL")) return CLNHookOpen;
    if (!strcmp(sym, "_open_dprotected_np")) return CLNHookOpenDP;
    if (!strcmp(sym, "_openat")) return CLNHookOpenat;
    if (!strcmp(sym, "_stat") || !strcmp(sym, "_stat$INODE64") || !strcmp(sym, "_stat64")) return CLNHookStat;
    if (!strcmp(sym, "_lstat") || !strcmp(sym, "_lstat$INODE64")) return CLNHookLstat;
    if (!strcmp(sym, "_statfs") || !strcmp(sym, "_statfs$INODE64")) return CLNHookStatfs;
    if (!strcmp(sym, "_access")) return CLNHookAccess;
    if (!strcmp(sym, "_faccessat")) return CLNHookFaccessat;
    if (!strcmp(sym, "_opendir")) return CLNHookOpendir;
    if (!strcmp(sym, "___opendir2")) return CLNHookOpendir2;
    return -1;
}

static int CLNParseSegments(const struct mach_header_64 *hdr, CLNSegInfo *out, int maxOut) {
    int n = 0;
    const uint8_t *cmds = (const uint8_t *)(hdr + 1);
    const uint8_t *end = cmds + hdr->sizeofcmds;
    for (uint32_t i = 0; i < hdr->ncmds && cmds + sizeof(struct load_command) <= end; i++) {
        const struct load_command *lc = (const struct load_command *)cmds;
        if (lc->cmdsize < sizeof(struct load_command) || cmds + lc->cmdsize > end) break;
        if (lc->cmd == LC_SEGMENT_64 && n < maxOut) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
            CLNSegInfo *s = &out[n++];
            memset(s, 0, sizeof(*s));
            size_t nl = strnlen(seg->segname, sizeof(seg->segname));
            if (nl > sizeof(s->name) - 1) nl = sizeof(s->name) - 1;
            memcpy(s->name, seg->segname, nl);
            s->vmaddr = seg->vmaddr;
            s->vmsize = seg->vmsize;
            s->initprot = seg->initprot;
        }
        cmds += lc->cmdsize;
    }
    return n;
}

/// 走一遍 chained fixups 链，把绑定到目标导入符号的 GOT 槽逐个改写（返回改写成功的槽数）。
static int CLNScanChainedFixups(const struct mach_header_64 *hdr, const CLNSegInfo *segs, int segCount) {
    const uint8_t *cmds = (const uint8_t *)(hdr + 1);
    const uint8_t *end = cmds + hdr->sizeofcmds;
    const uint8_t *fixLC = NULL;
    for (uint32_t i = 0; i < hdr->ncmds && cmds + sizeof(struct load_command) <= end; i++) {
        const struct load_command *lc = (const struct load_command *)cmds;
        if (lc->cmdsize < sizeof(struct load_command) || cmds + lc->cmdsize > end) break;
        if (lc->cmd == LC_DYLD_CHAINED_FIXUPS) { fixLC = cmds; break; }
        cmds += lc->cmdsize;
    }
    if (!fixLC) return 0;
    uint32_t dataoff = 0, datasize = 0;
    memcpy(&dataoff, fixLC + 8, sizeof(dataoff));
    memcpy(&datasize, fixLC + 12, sizeof(datasize));
    if (datasize < sizeof(CLNChainedHeader)) return 0;

    const uint8_t *base = (const uint8_t *)hdr + dataoff;
    const uint8_t *limit = base + datasize;
    CLNChainedHeader fh;
    memcpy(&fh, base, sizeof(fh));
    if (fh.fixups_version != 0 || fh.symbols_format != 0) return 0; // zlib 压缩符号表不处理，走备选扫描
    if (fh.imports_format < 1 || fh.imports_format > 3) return 0;
    uint32_t impSize = (fh.imports_format == 3) ? 16 : (fh.imports_format == 2 ? 8 : 4);
    if ((uint64_t)fh.imports_offset + (uint64_t)fh.imports_count * impSize > (uint64_t)datasize) return 0;
    if (fh.symbols_offset >= datasize || (uint64_t)fh.starts_offset + 4 > (uint64_t)datasize) return 0;

    int *kinds = (int *)malloc(sizeof(int) * (fh.imports_count ? fh.imports_count : 1));
    if (!kinds) return 0;
    for (uint32_t i = 0; i < fh.imports_count; i++) kinds[i] = -1;
    const uint8_t *imp = base + fh.imports_offset;
    const uint8_t *sym = base + fh.symbols_offset;
    size_t symRoom = (size_t)(limit - sym);
    for (uint32_t i = 0; i < fh.imports_count; i++) {
        uint32_t nameOff = 0;
        if (fh.imports_format == 3) {
            uint64_t w = 0;
            memcpy(&w, imp + (size_t)i * 16, sizeof(w));
            nameOff = (uint32_t)(w >> 32);
        } else {
            uint32_t w = 0;
            memcpy(&w, imp + (size_t)i * impSize, sizeof(w));
            nameOff = (w >> 9) & 0x3FFFFF;
        }
        if (nameOff >= symRoom) continue;
        const char *nm = (const char *)(sym + nameOff);
        size_t room = symRoom - nameOff;
        size_t len = strnlen(nm, room);
        if (len == 0 || len >= room) continue; // 没有 NUL 结尾，跳过
        int k = CLNKindForImport(nm);
        if (k >= 0) kinds[i] = k;
    }

    const uint8_t *starts = base + fh.starts_offset;
    uint32_t segCountF = 0;
    memcpy(&segCountF, starts, sizeof(segCountF));
    if (segCountF > (uint32_t)segCount || 4 + (uint64_t)segCountF * 4 > (uint64_t)(limit - starts)) {
        free(kinds);
        return 0;
    }
    int patched = 0;
    for (uint32_t si = 0; si < segCountF; si++) {
        uint32_t so = 0;
        memcpy(&so, starts + 4 + (size_t)si * 4, sizeof(so));
        if (so == 0) continue;
        if ((uint64_t)so + 22 > (uint64_t)(limit - starts)) continue;
        const uint8_t *sis = starts + so;
        CLNStartsInSegment sh;
        memcpy(&sh, sis, 22);
        if (sh.page_size == 0 || sh.page_count == 0) continue;
        if ((uint64_t)so + 22 + (uint64_t)sh.page_count * 2 > (uint64_t)(limit - starts)) continue;
        if (sh.pointer_format != 2 && sh.pointer_format != 6) continue; // 只处理 64 / 64_OFFSET（非 PAC 槽）
        const uint8_t *pages = sis + 22;
        uint64_t segBase = (uint64_t)(uintptr_t)hdr + sh.segment_offset;
        BOOL isDataConst = (si < (uint32_t)segCount && strncmp(segs[si].name, "__DATA_CONST", 12) == 0);
        for (uint16_t pi = 0; pi < sh.page_count; pi++) {
            uint16_t ps = 0;
            memcpy(&ps, pages + (size_t)pi * 2, sizeof(ps));
            if (ps == 0xFFFF || ps >= sh.page_size) continue;
            uint32_t off = ps;
            int guard = 0;
            while (off + 8 <= sh.page_size && guard++ < 200000) {
                uintptr_t slotAddr = (uintptr_t)(segBase + (uint64_t)pi * sh.page_size + off);
                uint64_t val = 0;
                memcpy(&val, (const void *)slotAddr, sizeof(val));
                int bind = (int)((val >> 63) & 1);
                uint32_t nxt = (uint32_t)((val >> 51) & 0xFFF);
                if (bind) {
                    uint32_t ord = (uint32_t)(val & 0xFFFFFF);
                    if (ord < fh.imports_count && kinds[ord] >= 0) {
                        int k = kinds[ord];
                        gHooks[k].slotsFound++;
                        if (CLNPatchSlot(slotAddr, k, isDataConst)) patched++;
                    }
                }
                if (nxt == 0) break;
                uint32_t step = nxt * 4;
                if (step == 0) break;
                off += step;
            }
        }
    }
    free(kinds);
    return patched;
}

/// 备选：没有 chained fixups（或导入名没命中）时，按 dlsym 原始地址值扫描 __got/__la_symbol_ptr 等节。
static void CLNScanSectionsValueMatch(const struct mach_header_64 *hdr, uintptr_t slide) {
    const uint8_t *cmds = (const uint8_t *)(hdr + 1);
    const uint8_t *end = cmds + hdr->sizeofcmds;
    for (uint32_t i = 0; i < hdr->ncmds && cmds + sizeof(struct load_command) <= end; i++) {
        const struct load_command *lc = (const struct load_command *)cmds;
        if (lc->cmdsize < sizeof(struct load_command) || cmds + lc->cmdsize > end) break;
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
            BOOL isDataConst = (strncmp(seg->segname, "__DATA_CONST", 12) == 0);
            BOOL isData = (strcmp(seg->segname, "__DATA") == 0);
            if (isDataConst || isData) {
                const uint8_t *sects = cmds + sizeof(struct segment_command_64);
                for (uint32_t s = 0; s < seg->nsects; s++) {
                    const struct section_64 *sec = (const struct section_64 *)(sects + (size_t)s * sizeof(struct section_64));
                    char sn[17];
                    memcpy(sn, sec->sectname, 16);
                    sn[16] = '\0';
                    if (strstr(sn, "auth_got")) continue; // PAC 签名槽不动
                    if (!strstr(sn, "got") && !strstr(sn, "la_symbol_ptr") && !strstr(sn, "nl_symbol_ptr")) continue;
                    uintptr_t start = (uintptr_t)(sec->addr + slide);
                    uintptr_t stop = start + (uintptr_t)sec->size;
                    for (int k = 0; k < CLNHookCount; k++) {
                        if (gHooks[k].slotsFound > 0 || !gHooks[k].fallback) continue;
                        for (uintptr_t slot = (start + 7) & ~(uintptr_t)7; slot + sizeof(uintptr_t) <= stop; slot += sizeof(uintptr_t)) {
                            uintptr_t cur = *(const uintptr_t *)slot;
                            if (CLNStripPointer(cur) != CLNStripPointer(gHooks[k].fallback)) continue;
                            gHooks[k].slotsFound++;
                            (void)CLNPatchSlot(slot, k, isDataConst);
                        }
                    }
                }
            }
        }
        cmds += lc->cmdsize;
    }
}

#pragma mark - 安装 / 状态

static void CLNInitDescriptors(void) {
    memset(gHooks, 0, sizeof(gHooks));
    gHooks[CLNHookFopen].display = "fopen";
    gHooks[CLNHookFopen].fallbackA = "fopen";
    gHooks[CLNHookFopen].wrapper = (uintptr_t)&CLNWrapFopen;
    gHooks[CLNHookOpen].display = "open";
    gHooks[CLNHookOpen].fallbackA = "open";
    gHooks[CLNHookOpen].wrapper = (uintptr_t)&CLNWrapOpen;
    gHooks[CLNHookOpenDP].display = "open_dp";
    gHooks[CLNHookOpenDP].fallbackA = "open_dprotected_np";
    gHooks[CLNHookOpenDP].wrapper = (uintptr_t)&CLNWrapOpenDP;
    gHooks[CLNHookOpenat].display = "openat";
    gHooks[CLNHookOpenat].fallbackA = "openat";
    gHooks[CLNHookOpenat].wrapper = (uintptr_t)&CLNWrapOpenat;
    gHooks[CLNHookStat].display = "stat";
    gHooks[CLNHookStat].fallbackA = "stat";
    gHooks[CLNHookStat].fallbackB = "stat$INODE64";
    gHooks[CLNHookStat].wrapper = (uintptr_t)&CLNWrapStat;
    gHooks[CLNHookLstat].display = "lstat";
    gHooks[CLNHookLstat].fallbackA = "lstat";
    gHooks[CLNHookLstat].fallbackB = "lstat$INODE64";
    gHooks[CLNHookLstat].wrapper = (uintptr_t)&CLNWrapLstat;
    gHooks[CLNHookStatfs].display = "statfs";
    gHooks[CLNHookStatfs].fallbackA = "statfs";
    gHooks[CLNHookStatfs].fallbackB = "statfs$INODE64";
    gHooks[CLNHookStatfs].wrapper = (uintptr_t)&CLNWrapStatfs;
    gHooks[CLNHookAccess].display = "access";
    gHooks[CLNHookAccess].fallbackA = "access";
    gHooks[CLNHookAccess].wrapper = (uintptr_t)&CLNWrapAccess;
    gHooks[CLNHookFaccessat].display = "faccessat";
    gHooks[CLNHookFaccessat].fallbackA = "faccessat";
    gHooks[CLNHookFaccessat].wrapper = (uintptr_t)&CLNWrapFaccessat;
    gHooks[CLNHookOpendir].display = "opendir";
    gHooks[CLNHookOpendir].fallbackA = "opendir";
    gHooks[CLNHookOpendir].wrapper = (uintptr_t)&CLNWrapOpendir;
    gHooks[CLNHookOpendir2].display = "opendir2";
    gHooks[CLNHookOpendir2].fallbackA = "__opendir2";
    gHooks[CLNHookOpendir2].wrapper = (uintptr_t)&CLNWrapOpendir2;
    for (int k = 0; k < CLNHookCount; k++) {
        uintptr_t p = 0;
        if (gHooks[k].fallbackA) p = (uintptr_t)dlsym(RTLD_DEFAULT, gHooks[k].fallbackA);
        if (!p && gHooks[k].fallbackB) p = (uintptr_t)dlsym(RTLD_DEFAULT, gHooks[k].fallbackB);
        gHooks[k].fallback = p;
    }
}

static int CLNTotalPatched(void) {
    int total = 0;
    for (int k = 0; k < CLNHookCount; k++) total += gHooks[k].slotsPatched;
    return total;
}

int CalenorVANRedirectInstall(void) {
    if (gInstallDone) return CLNTotalPatched();
    gInstallDone = 1;
    CLNInitDescriptors();

    const struct mach_header_64 *hdr = (const struct mach_header_64 *)_dyld_get_image_header(0);
    if (!hdr || hdr->magic != MH_MAGIC_64) {
        CalenorDiagLog(@"VAN", @"redirect R154: 主程序 Mach-O 头无效，重定向不安装（保持原版）");
        gCoreOK = 0;
        return 0;
    }
    CLNSegInfo segs[CLN_MAX_SEGS];
    int segCount = CLNParseSegments(hdr, segs, CLN_MAX_SEGS);
    uintptr_t textVMAddr = 0;
    for (int i = 0; i < segCount; i++) {
        if (strcmp(segs[i].name, "__TEXT") == 0) { textVMAddr = (uintptr_t)segs[i].vmaddr; break; }
    }
    if (!textVMAddr) {
        CalenorDiagLog(@"VAN", @"redirect R154: 未找到 __TEXT vmaddr，重定向不安装");
        gCoreOK = 0;
        return 0;
    }
    uintptr_t slide = (uintptr_t)hdr - textVMAddr;
    int viaChained = CLNScanChainedFixups(hdr, segs, segCount);
    CLNScanSectionsValueMatch(hdr, slide);

    int fdSlots = gHooks[CLNHookFopen].slotsPatched + gHooks[CLNHookOpen].slotsPatched +
                  gHooks[CLNHookOpenDP].slotsPatched + gHooks[CLNHookOpenat].slotsPatched;
    int dirSlots = gHooks[CLNHookOpendir].slotsPatched + gHooks[CLNHookOpendir2].slotsPatched;
    gCoreOK = (fdSlots > 0 && dirSlots > 0) ? 1 : 0;
    int preHooked = 0, mixed = 0;
    for (int k = 0; k < CLNHookCount; k++) { preHooked += gHooks[k].preHooked; mixed += gHooks[k].mixedPrev; }
    CalenorDiagLog(@"VAN", @"redirect R154 install: chained=%d coreOK=%d 槽[fopen=%d open=%d open_dp=%d openat=%d stat=%d lstat=%d statfs=%d access=%d faccessat=%d opendir=%d opendir2=%d] 链式接管=%d 混合=%d",
                   viaChained, gCoreOK,
                   gHooks[CLNHookFopen].slotsPatched, gHooks[CLNHookOpen].slotsPatched,
                   gHooks[CLNHookOpenDP].slotsPatched, gHooks[CLNHookOpenat].slotsPatched,
                   gHooks[CLNHookStat].slotsPatched, gHooks[CLNHookLstat].slotsPatched,
                   gHooks[CLNHookStatfs].slotsPatched, gHooks[CLNHookAccess].slotsPatched,
                   gHooks[CLNHookFaccessat].slotsPatched, gHooks[CLNHookOpendir].slotsPatched,
                   gHooks[CLNHookOpendir2].slotsPatched, preHooked, mixed);
    return CLNTotalPatched();
}

BOOL CalenorVANRedirectAvailable(void) {
    return (gInstallDone && gCoreOK) ? YES : NO;
}

void *CalenorVANRedirectTestFopen(const char *path, const char *mode) {
    return (void *)CLNWrapFopen(path, mode);
}

void CalenorVANRedirectSetOverlay(const char *_Nullable dir) {
    char *copy = NULL;
    if (dir && *dir) {
        if (!CalenorVANRedirectAvailable()) {
            CalenorDiagLog(@"VAN", @"redirect 未就绪（核心槽不足），拒绝启用 overlay");
        } else {
            copy = strdup(dir);
        }
    }
    // 旧串故意不释放：切客户端是低频动作，避免与正在读路径的线程产生 use-after-free
    (void)atomic_exchange_explicit(&gOverlayDir, copy, memory_order_acq_rel);
    CalenorDiagLog(@"VAN", @"redirect overlay → %@", (copy && *copy) ? [NSString stringWithUTF8String:copy] : @"(关闭/默认客户端)");
}

const char *_Nullable CalenorVANRedirectOverlay(void) {
    return atomic_load_explicit(&gOverlayDir, memory_order_acquire);
}

NSString *CalenorVANRedirectReport(void) {
    const char *ov = CalenorVANRedirectOverlay();
    int preHooked = 0, mixed = 0;
    for (int k = 0; k < CLNHookCount; k++) { preHooked += gHooks[k].preHooked; mixed += gHooks[k].mixedPrev; }
    NSMutableString *s = [NSMutableString string];
    [s appendFormat:@"redirect: R154 installed=%d coreOK=%d 槽[fopen=%d open=%d open_dp=%d openat=%d stat=%d lstat=%d statfs=%d access=%d faccessat=%d opendir=%d opendir2=%d] 链式接管=%d 混合=%d\n",
     gInstallDone ? 1 : 0, gCoreOK,
     gHooks[CLNHookFopen].slotsPatched, gHooks[CLNHookOpen].slotsPatched,
     gHooks[CLNHookOpenDP].slotsPatched, gHooks[CLNHookOpenat].slotsPatched,
     gHooks[CLNHookStat].slotsPatched, gHooks[CLNHookLstat].slotsPatched,
     gHooks[CLNHookStatfs].slotsPatched, gHooks[CLNHookAccess].slotsPatched,
     gHooks[CLNHookFaccessat].slotsPatched, gHooks[CLNHookOpendir].slotsPatched,
     gHooks[CLNHookOpendir2].slotsPatched, preHooked, mixed];
    [s appendFormat:@"overlay=%@\n", (ov && *ov) ? [NSString stringWithUTF8String:ov] : @"(关闭/默认客户端)"];
    return s;
}
