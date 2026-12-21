// CalenorVANRedirect.m — R153 客户端切换的路径重定向实现（GOT 重绑 + 路径映射）。
#import "CalenorVANRedirect.h"
#import "CalenorDiag.h"
#import <dirent.h>
#import <dlfcn.h>
#import <fcntl.h>
#import <mach/mach.h>
#import <mach/mach_vm.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <stdarg.h>
#import <stdatomic.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <sys/stat.h>
#import <unistd.h>

static const char *const kVanillaNeedle = "data/resource_packs/vanilla_netease";

static _Atomic(char *) gOverlayDir = NULL;

// 真实函数指针（dlsym 取得，绝不被自己的 GOT 重绑影响）
static FILE *(*gRealFopen)(const char *, const char *) = NULL;
static int (*gRealOpen)(const char *, int, ...) = NULL;
static int (*gRealOpenat)(int, const char *, int, ...) = NULL;
static int (*gRealStat)(const char *, struct stat *) = NULL;
static int (*gRealLstat)(const char *, struct stat *) = NULL;
static int (*gRealAccess)(const char *, int) = NULL;
static DIR *(*gRealOpendir)(const char *) = NULL;

static int (*gRealOpenNoCancel)(const char *, int, ...) = NULL;
static int (*gRealStatInode)(const char *, struct stat *) = NULL;
static int (*gRealLstatInode)(const char *, struct stat *) = NULL;
static int gPatchedFopen = 0, gPatchedOpen = 0, gPatchedOpenat = 0;
static int gPatchedStat = 0, gPatchedLstat = 0, gPatchedAccess = 0, gPatchedOpendir = 0;
static int gInstallDone = 0;

/// 命中 vanilla_netease 前缀则返回 malloc 出来的 overlay 路径（调用者 free）；否则 NULL。
static char *CLNMapAlloc(const char *path) {
    if (!path || !*path) return NULL;
    const char *ov = atomic_load_explicit(&gOverlayDir, memory_order_acquire);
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

NSString *CalenorVANRedirectMapPath(NSString *path, NSString *overlayDir) {
    if (![path isKindOfClass:NSString.class] || !path.length) return nil;
    if (![overlayDir isKindOfClass:NSString.class] || !overlayDir.length) return nil;
    const char *mapped = CLNMapAlloc(path.UTF8String);
    if (!mapped) return nil;
    NSString *out = [NSString stringWithUTF8String:mapped];
    free((void *)mapped);
    return out;
}

#pragma mark - 文件 API 包装

static FILE *CLNWrapFopen(const char *path, const char *mode) {
    if (!gRealFopen) return NULL;
    if (path && mode) {
        char *mapped = CLNMapAlloc(path);
        if (mapped) {
            FILE *f = gRealFopen(mapped, mode);
            free(mapped);
            if (f) return f;
        }
    }
    return gRealFopen(path, mode);
}

static int CLNWrapOpen(const char *path, int flags, ...) {
    mode_t mode = 0;
    va_list ap;
    va_start(ap, flags);
    if (flags & O_CREAT) mode = (mode_t)va_arg(ap, int);
    va_end(ap);
    if (!gRealOpen) return -1;
    if (path) {
        char *mapped = CLNMapAlloc(path);
        if (mapped) {
            int fd = gRealOpen(mapped, flags, mode);
            free(mapped);
            if (fd >= 0) return fd;
        }
    }
    return gRealOpen(path, flags, mode);
}

static int CLNWrapOpenat(int dirfd, const char *path, int flags, ...) {
    mode_t mode = 0;
    va_list ap;
    va_start(ap, flags);
    if (flags & O_CREAT) mode = (mode_t)va_arg(ap, int);
    va_end(ap);
    if (!gRealOpenat) return -1;
    if (path && path[0] == '/') { // 只有绝对路径能直接安全替换；相对路径带 dirfd 交给原函数
        char *mapped = CLNMapAlloc(path);
        if (mapped) {
            int fd = gRealOpenat(dirfd, mapped, flags, mode);
            free(mapped);
            if (fd >= 0) return fd;
        }
    }
    return gRealOpenat(dirfd, path, flags, mode);
}

static int CLNWrapStat(const char *path, struct stat *buf) {
    if (!gRealStat) return -1;
    if (path) {
        char *mapped = CLNMapAlloc(path);
        if (mapped) {
            int r = gRealStat(mapped, buf);
            free(mapped);
            if (r == 0) return 0;
        }
    }
    return gRealStat(path, buf);
}

static int CLNWrapLstat(const char *path, struct stat *buf) {
    if (!gRealLstat) return -1;
    if (path) {
        char *mapped = CLNMapAlloc(path);
        if (mapped) {
            int r = gRealLstat(mapped, buf);
            free(mapped);
            if (r == 0) return 0;
        }
    }
    return gRealLstat(path, buf);
}

static int CLNWrapAccess(const char *path, int mode) {
    if (!gRealAccess) return -1;
    if (path) {
        char *mapped = CLNMapAlloc(path);
        if (mapped) {
            int r = gRealAccess(mapped, mode);
            free(mapped);
            if (r == 0) return 0;
        }
    }
    return gRealAccess(path, mode);
}

static DIR *CLNWrapOpendir(const char *path) {
    if (!gRealOpendir) return NULL;
    if (path) {
        char *mapped = CLNMapAlloc(path);
        if (mapped) {
            DIR *d = gRealOpendir(mapped);
            free(mapped);
            if (d) return d;
        }
    }
    return gRealOpendir(path);
}

#pragma mark - GOT 重绑

static uintptr_t CLNStripPointer(uintptr_t p) {
    return p & 0x0000FFFFFFFFFFFFULL;
}

/// 在一段 GOT 区域里把所有等于 oldAddr 的槽改成 newAddr；返回改写个数。
static int CLNPatchSlots(uintptr_t start, uintptr_t end, uintptr_t oldAddr, uintptr_t newAddr) {
    if (!start || end <= start || (end - start) < sizeof(uintptr_t)) return 0;
    int patched = 0;
    uintptr_t pageSize = (uintptr_t)getpagesize();
    uintptr_t oldS = CLNStripPointer(oldAddr);
    if (!oldS) return 0;
    for (uintptr_t slot = (start + 7) & ~(uintptr_t)7; slot + sizeof(uintptr_t) <= end; slot += sizeof(uintptr_t)) {
        uintptr_t *p = (uintptr_t *)slot;
        uintptr_t cur = *p;
        if (CLNStripPointer(cur) != oldS) continue;
        if (cur == newAddr) continue;
        uintptr_t page = slot & ~(pageSize - 1);
        kern_return_t kr = vm_protect(mach_task_self(), (vm_address_t)page, (vm_size_t)pageSize, FALSE,
                                      VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
        if (kr != KERN_SUCCESS) continue;
        *p = newAddr;
        __builtin___clear_cache((char *)p, (char *)p + sizeof(uintptr_t));
        patched++;
        vm_protect(mach_task_self(), (vm_address_t)page, (vm_size_t)pageSize, FALSE, VM_PROT_READ);
    }
    return patched;
}

int CalenorVANRedirectInstall(void) {
    if (gInstallDone) {
        return gPatchedFopen + gPatchedOpen + gPatchedOpenat + gPatchedStat + gPatchedLstat + gPatchedAccess + gPatchedOpendir;
    }
    gInstallDone = 1;

    gRealFopen = (FILE *(*)(const char *, const char *))dlsym(RTLD_DEFAULT, "fopen");
    gRealOpen = (int (*)(const char *, int, ...))dlsym(RTLD_DEFAULT, "open");
    gRealOpenat = (int (*)(int, const char *, int, ...))dlsym(RTLD_DEFAULT, "openat");
    gRealStat = (int (*)(const char *, struct stat *))dlsym(RTLD_DEFAULT, "stat");
    gRealLstat = (int (*)(const char *, struct stat *))dlsym(RTLD_DEFAULT, "lstat");
    gRealAccess = (int (*)(const char *, int))dlsym(RTLD_DEFAULT, "access");
    gRealOpendir = (DIR *(*)(const char *))dlsym(RTLD_DEFAULT, "opendir");
    gRealOpenNoCancel = (int (*)(const char *, int, ...))dlsym(RTLD_DEFAULT, "open$NOCANCEL");
    gRealStatInode = (int (*)(const char *, struct stat *))dlsym(RTLD_DEFAULT, "stat$INODE64");
    gRealLstatInode = (int (*)(const char *, struct stat *))dlsym(RTLD_DEFAULT, "lstat$INODE64");

    const struct mach_header_64 *hdr = (const struct mach_header_64 *)_dyld_get_image_header(0);
    if (!hdr || hdr->magic != MH_MAGIC_64) {
        CalenorDiagLog(@"VAN", @"redirect: 主程序 Mach-O 头无效，重定向不安装（保持原版）");
        return 0;
    }
    const uint8_t *cmds = (const uint8_t *)(hdr + 1);
    const uint8_t *end = cmds + hdr->sizeofcmds;
    uintptr_t textVMAddr = 0;
    for (uint32_t i = 0; i < hdr->ncmds; i++) {
        if (cmds + sizeof(struct load_command) > end) break;
        const struct load_command *lc = (const struct load_command *)cmds;
        if (lc->cmdsize < sizeof(struct load_command) || cmds + lc->cmdsize > end) break;
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
            if (strncmp(seg->segname, SEG_TEXT, sizeof(seg->segname)) == 0) textVMAddr = (uintptr_t)seg->vmaddr;
        }
        cmds += lc->cmdsize;
    }
    if (!textVMAddr) {
        CalenorDiagLog(@"VAN", @"redirect: 未找到 __TEXT vmaddr，重定向不安装");
        return 0;
    }
    uintptr_t slide = (uintptr_t)hdr - textVMAddr;
    int total = 0;
    cmds = (const uint8_t *)(hdr + 1);
    for (uint32_t i = 0; i < hdr->ncmds; i++) {
        if (cmds + sizeof(struct load_command) > end) break;
        const struct load_command *lc = (const struct load_command *)cmds;
        if (lc->cmdsize < sizeof(struct load_command) || cmds + lc->cmdsize > end) break;
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
            if (strncmp(seg->segname, "__DATA_CONST", sizeof(seg->segname)) != 0 &&
                strncmp(seg->segname, "__DATA", sizeof(seg->segname)) != 0) {
                cmds += lc->cmdsize;
                continue;
            }
            const uint8_t *sects = cmds + sizeof(struct segment_command_64);
            for (uint32_t s = 0; s < seg->nsects; s++) {
                const struct section_64 *sec = (const struct section_64 *)(sects + (size_t)s * sizeof(struct section_64));
                if (!strstr(sec->sectname, "got") && !strstr(sec->sectname, "la_symbol_ptr") && !strstr(sec->sectname, "nl_symbol_ptr")) continue;
                uintptr_t start = (uintptr_t)(sec->addr + slide);
                uintptr_t stop = start + (uintptr_t)sec->size;
                if (gRealFopen) {
                    gPatchedFopen += CLNPatchSlots(start, stop, (uintptr_t)gRealFopen, (uintptr_t)&CLNWrapFopen);
                }
                if (gRealOpen) {
                    gPatchedOpen += CLNPatchSlots(start, stop, (uintptr_t)gRealOpen, (uintptr_t)&CLNWrapOpen);
                }
                if (gRealOpenNoCancel && gRealOpenNoCancel != gRealOpen) {
                    gPatchedOpen += CLNPatchSlots(start, stop, (uintptr_t)gRealOpenNoCancel, (uintptr_t)&CLNWrapOpen);
                }
                if (gRealOpenat) {
                    gPatchedOpenat += CLNPatchSlots(start, stop, (uintptr_t)gRealOpenat, (uintptr_t)&CLNWrapOpenat);
                }
                if (gRealStat) {
                    gPatchedStat += CLNPatchSlots(start, stop, (uintptr_t)gRealStat, (uintptr_t)&CLNWrapStat);
                }
                if (gRealStatInode && gRealStatInode != gRealStat) {
                    gPatchedStat += CLNPatchSlots(start, stop, (uintptr_t)gRealStatInode, (uintptr_t)&CLNWrapStat);
                }
                if (gRealLstat) {
                    gPatchedLstat += CLNPatchSlots(start, stop, (uintptr_t)gRealLstat, (uintptr_t)&CLNWrapLstat);
                }
                if (gRealLstatInode && gRealLstatInode != gRealLstat) {
                    gPatchedLstat += CLNPatchSlots(start, stop, (uintptr_t)gRealLstatInode, (uintptr_t)&CLNWrapLstat);
                }
                if (gRealAccess) {
                    gPatchedAccess += CLNPatchSlots(start, stop, (uintptr_t)gRealAccess, (uintptr_t)&CLNWrapAccess);
                }
                if (gRealOpendir) {
                    gPatchedOpendir += CLNPatchSlots(start, stop, (uintptr_t)gRealOpendir, (uintptr_t)&CLNWrapOpendir);
                }
            }
        }
        cmds += lc->cmdsize;
    }
    total = gPatchedFopen + gPatchedOpen + gPatchedOpenat + gPatchedStat + gPatchedLstat + gPatchedAccess + gPatchedOpendir;
    CalenorDiagLog(@"VAN", @"redirect install: fopen=%d open=%d openat=%d stat=%d lstat=%d access=%d opendir=%d total=%d",
                   gPatchedFopen, gPatchedOpen, gPatchedOpenat, gPatchedStat, gPatchedLstat, gPatchedAccess, gPatchedOpendir, total);
    return total;
}

void *CalenorVANRedirectTestFopen(const char *path, const char *mode) {
    return (void *)CLNWrapFopen(path, mode);
}

void CalenorVANRedirectSetOverlay(const char *_Nullable dir) {
    char *copy = NULL;
    if (dir && *dir) copy = strdup(dir);
    // 旧串故意不释放：切客户端是低频动作，避免与正在读路径的线程产生 use-after-free
    (void)atomic_exchange_explicit(&gOverlayDir, copy, memory_order_acq_rel);
    CalenorDiagLog(@"VAN", @"redirect overlay → %@", (copy && *copy) ? [NSString stringWithUTF8String:copy] : @"(关闭/默认客户端)");
}

const char *_Nullable CalenorVANRedirectOverlay(void) {
    return atomic_load_explicit(&gOverlayDir, memory_order_acquire);
}

NSString *CalenorVANRedirectReport(void) {
    const char *ov = CalenorVANRedirectOverlay();
    NSMutableString *s = [NSMutableString string];
    [s appendFormat:@"redirect: installed=%d 槽[fopen=%d open=%d openat=%d stat=%d lstat=%d access=%d opendir=%d]\n",
     gInstallDone ? 1 : 0, gPatchedFopen, gPatchedOpen, gPatchedOpenat, gPatchedStat, gPatchedLstat, gPatchedAccess, gPatchedOpendir];
    [s appendFormat:@"overlay=%@\n", (ov && *ov) ? [NSString stringWithUTF8String:ov] : @"(关闭/默认客户端)"];
    return s;
}
