// CalenorVANRedirect.m — R154 客户端切换的路径重定向实现（GOT 重绑 + 路径映射）。
#import "CalenorVANRedirect.h"
#import "CalenorDiag.h"
#import "CalenorConfig.h"
#include <errno.h>
#import <dirent.h>
#import <dlfcn.h>
#import <fcntl.h>
#import <mach/mach.h>
#import <mach/vm_map.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <stdarg.h>
#import <stdatomic.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <sys/stat.h>
#import <unistd.h>

// R154：同时覆盖 `data/resource_packs/vanilla_netease`（App 包内）与
// `Library/games/com.netease/resource_packs/vanilla_netease`（沙盒）两种路径形式。
static const char *const kVanillaNeedle = "resource_packs/vanilla_netease";

static _Atomic(char *) gOverlayDir = NULL;

// 真实函数指针（dlsym 取得，绝不被自己的 GOT 重绑影响）
static FILE *(*gRealFopen)(const char *, const char *) = NULL;
static FILE *(*gRealFreopen)(const char *, const char *, FILE *) = NULL;
static int (*gRealOpen)(const char *, int, ...) = NULL;
static int (*gRealOpenat)(int, const char *, int, ...) = NULL;
static int (*gRealOpenDprotected)(const char *, int, int, int, ...) = NULL;
static int (*gRealStat)(const char *, struct stat *) = NULL;
static int (*gRealLstat)(const char *, struct stat *) = NULL;
static int (*gRealAccess)(const char *, int) = NULL;
static int (*gRealFaccessat)(int, const char *, int, int) = NULL;
static DIR *(*gRealOpendir)(const char *) = NULL;

static int (*gRealOpenNoCancel)(const char *, int, ...) = NULL;
static int (*gRealStatInode)(const char *, struct stat *) = NULL;
static int (*gRealLstatInode)(const char *, struct stat *) = NULL;
static int gPatchedFopen = 0, gPatchedOpen = 0, gPatchedOpenat = 0;
static int gPatchedStat = 0, gPatchedLstat = 0, gPatchedAccess = 0, gPatchedOpendir = 0;
static int gPatchedFreopen = 0, gPatchedFaccessat = 0, gPatchedOpenDprotected = 0;
static int gInstallDone = 0;
static _Atomic uint32_t gOverlayReadHits = 0;   // 真实经包装函数成功读到 overlay 的次数（证明游戏是否真的走重定向）
static _Atomic uint32_t gOverlayMapAttempts = 0;
static _Atomic uint32_t gAuthSlotsSkipped = 0;
static _Atomic uint32_t gSignedSlotsSkipped = 0;
static _Atomic uint32_t gImagesPatched = 0;
static _Atomic int gHitLogBudget = 8;

static void CLNNoteOverlayHit(const char *kind, const char *orig, const char *mapped) {
    uint32_t n = atomic_fetch_add_explicit(&gOverlayReadHits, 1, memory_order_relaxed) + 1;
    if (atomic_fetch_sub_explicit(&gHitLogBudget, 1, memory_order_relaxed) > 0) {
        CalenorDiagLog(@"VAN", @"read-hit #%u %s orig=%s -> overlay=%s", n, kind ? kind : "?", orig ? orig : "?", mapped ? mapped : "?");
    }
}

static void CLNNoteOverlayAttempt(void) {
    atomic_fetch_add_explicit(&gOverlayMapAttempts, 1, memory_order_relaxed);
}

/// 命中 `resource_packs/vanilla_netease` 则返回 malloc 出来的 overlay 路径（调用者 free）；否则 NULL。
static char *CLNMapAllocWithOverlay(const char *path, const char *ov) {
    if (!path || !*path) return NULL;
    if (!ov || !*ov) return NULL;
    const char *hit = strstr(path, kVanillaNeedle);
    if (!hit) return NULL;
    // 组件边界校验：避免把 `xxxresource_packs/...` 或 `vanilla_netease_extra/...` 误判成目标包
    if (hit != path && hit[-1] != '/' && hit[-1] != '\\') return NULL;
    const char *rest = hit + strlen(kVanillaNeedle);
    if (*rest != '\0' && *rest != '/' && *rest != '\\') return NULL;
    if (*rest == '/' || *rest == '\\') rest++;
    if (strstr(rest, "..")) return NULL;
    CLNNoteOverlayAttempt();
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
    const char *ov = atomic_load_explicit(&gOverlayDir, memory_order_acquire);
    return CLNMapAllocWithOverlay(path, ov);
}

NSString *CalenorVANRedirectMapPath(NSString *path, NSString *overlayDir) {
    if (![path isKindOfClass:NSString.class] || !path.length) return nil;
    if (![overlayDir isKindOfClass:NSString.class] || !overlayDir.length) return nil;
    const char *mapped = CLNMapAllocWithOverlay(path.UTF8String, overlayDir.UTF8String);
    if (!mapped) return nil;
    NSString *out = [NSString stringWithUTF8String:mapped];
    free((void *)mapped);
    return out;
}

// R171：完全替换模式。客户端激活（overlay 非空）时，所有落到 vanilla_netease 的读取
// 只允许读选中客户端目录；缺文件直接 ENOENT，绝不回落到原版包，避免“天空/方块换了、其他还是旧的”混装。
static BOOL CLNVanIsolationEnabled(void) {
    return [[CalenorConfig shared] boolForKey:@"van_isolate_vanilla" default:YES];
}
static BOOL CLNPathIsVanilla(const char *path) {
    if (!path || !*path) return NO;
    const char *hit = strstr(path, kVanillaNeedle);
    if (!hit) return NO;
    if (hit != path && hit[-1] != '/' && hit[-1] != '\\') return NO;
    const char *rest = hit + strlen(kVanillaNeedle);
    if (*rest != '\0' && *rest != '/' && *rest != '\\') return NO;
    return YES;
}
static BOOL CLNShouldBlockFallback(const char *path) {
    if (!CLNVanIsolationEnabled()) return NO;
    const char *ov = atomic_load_explicit(&gOverlayDir, memory_order_acquire);
    if (!ov || !*ov) return NO;
    return CLNPathIsVanilla(path);
}
// 相对 openat 的 dirfd 路径 → 绝对路径；失败返回 NULL。
static char *CLNDirfdFullPath(int dirfd, const char *path) {
    if (!path || !*path) return NULL;
    if (path[0] == '/') return strdup(path);
    char base[1024]; base[0] = '\0';
    if (fcntl(dirfd, F_GETPATH, base) != 0 || !base[0]) return NULL;
    size_t bl = strlen(base), pl = strlen(path);
    char *out = (char *)malloc(bl + 1 + pl + 1);
    if (!out) return NULL;
    memcpy(out, base, bl); out[bl] = '/'; memcpy(out + bl + 1, path, pl + 1);
    return out;
}

#pragma mark - 文件 API 包装

static FILE *CLNWrapFopen(const char *path, const char *mode) {
    if (!gRealFopen) return NULL;
    if (path && mode) {
        char *mapped = CLNMapAlloc(path);
        if (mapped) {
            FILE *f = gRealFopen(mapped, mode);
            if (f) CLNNoteOverlayHit("fopen", path, mapped);
            free(mapped);
            if (f) return f;
            if (CLNShouldBlockFallback(path)) { errno = ENOENT; return NULL; }
        }
    }
    if (CLNShouldBlockFallback(path)) { errno = ENOENT; return NULL; }
    return gRealFopen(path, mode);
}

/// freopen 会先关闭传入的 stream，所以必须先用真实 stat/access 确认 overlay 文件存在，
/// 否则失败后无法安全回退原路径。
static BOOL CLNOverlayFileExists(const char *mapped) {
    if (!mapped || !*mapped) return NO;
    struct stat st;
    if (gRealStat && gRealStat(mapped, &st) == 0) return YES;
    if (gRealAccess && gRealAccess(mapped, F_OK) == 0) return YES;
    return NO;
}

static FILE *CLNWrapFreopen(const char *path, const char *mode, FILE *stream) {
    if (!gRealFreopen) return NULL;
    if (path && mode) {
        char *mapped = CLNMapAlloc(path);
        if (mapped) {
            if (CLNOverlayFileExists(mapped)) {
                FILE *f = gRealFreopen(mapped, mode, stream);
                if (f) CLNNoteOverlayHit("freopen", path, mapped);
                free(mapped);
                return f;
            }
            free(mapped);
            if (CLNShouldBlockFallback(path)) { errno = ENOENT; return NULL; }
        }
    }
    if (CLNShouldBlockFallback(path)) { errno = ENOENT; return NULL; }
    return gRealFreopen(path, mode, stream);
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
            if (fd >= 0) CLNNoteOverlayHit("open", path, mapped);
            free(mapped);
            if (fd >= 0) return fd;
            if (CLNShouldBlockFallback(path)) { errno = ENOENT; return -1; }
        }
    }
    if (CLNShouldBlockFallback(path)) { errno = ENOENT; return -1; }
    return gRealOpen(path, flags, mode);
}

static int CLNWrapOpenat(int dirfd, const char *path, int flags, ...) {
    mode_t mode = 0;
    va_list ap;
    va_start(ap, flags);
    if (flags & O_CREAT) mode = (mode_t)va_arg(ap, int);
    va_end(ap);
    if (!gRealOpenat) return -1;
    if (path) {
        char *full = CLNDirfdFullPath(dirfd, path);
        char *mapped = full ? CLNMapAlloc(full) : NULL;
        if (mapped) {
            int fd = gRealOpenat(dirfd, mapped, flags, mode);
            if (fd >= 0) CLNNoteOverlayHit("openat", full, mapped);
            free(mapped); free(full);
            if (fd >= 0) return fd;
            if (CLNShouldBlockFallback(path)) { errno = ENOENT; return -1; }
        } else {
            BOOL block = full ? CLNShouldBlockFallback(full) : (path[0] == '/' && CLNShouldBlockFallback(path));
            if (full) free(full);
            if (block) { errno = ENOENT; return -1; }
        }
    }
    return gRealOpenat(dirfd, path, flags, mode);
}

static int CLNWrapOpenDprotected(const char *path, int flags, int pclass, int dpflags, ...) {
    mode_t mode = 0;
    va_list ap;
    va_start(ap, dpflags);
    if (flags & O_CREAT) mode = (mode_t)va_arg(ap, int);
    va_end(ap);
    if (!gRealOpenDprotected) return -1;
    if (path) {
        char *mapped = CLNMapAlloc(path);
        if (mapped) {
            int fd = gRealOpenDprotected(mapped, flags, pclass, dpflags, mode);
            if (fd >= 0) CLNNoteOverlayHit("open_dprotected", path, mapped);
            free(mapped);
            if (fd >= 0) return fd;
            if (CLNShouldBlockFallback(path)) { errno = ENOENT; return -1; }
        }
    }
    if (CLNShouldBlockFallback(path)) { errno = ENOENT; return -1; }
    return gRealOpenDprotected(path, flags, pclass, dpflags, mode);
}

static int CLNWrapStat(const char *path, struct stat *buf) {
    if (!gRealStat) return -1;
    if (path) {
        char *mapped = CLNMapAlloc(path);
        if (mapped) {
            int r = gRealStat(mapped, buf);
            if (r == 0) CLNNoteOverlayHit("stat", path, mapped);
            free(mapped);
            if (r == 0) return 0;
            if (CLNShouldBlockFallback(path)) { errno = ENOENT; return -1; }
        }
    }
    if (CLNShouldBlockFallback(path)) { errno = ENOENT; return -1; }
    return gRealStat(path, buf);
}

static int CLNWrapLstat(const char *path, struct stat *buf) {
    if (!gRealLstat) return -1;
    if (path) {
        char *mapped = CLNMapAlloc(path);
        if (mapped) {
            int r = gRealLstat(mapped, buf);
            if (r == 0) CLNNoteOverlayHit("lstat", path, mapped);
            free(mapped);
            if (r == 0) return 0;
            if (CLNShouldBlockFallback(path)) { errno = ENOENT; return -1; }
        }
    }
    if (CLNShouldBlockFallback(path)) { errno = ENOENT; return -1; }
    return gRealLstat(path, buf);
}

static int CLNWrapAccess(const char *path, int mode) {
    if (!gRealAccess) return -1;
    if (path) {
        char *mapped = CLNMapAlloc(path);
        if (mapped) {
            int r = gRealAccess(mapped, mode);
            if (r == 0) CLNNoteOverlayHit("access", path, mapped);
            free(mapped);
            if (r == 0) return 0;
            if (CLNShouldBlockFallback(path)) { errno = ENOENT; return -1; }
        }
    }
    if (CLNShouldBlockFallback(path)) { errno = ENOENT; return -1; }
    return gRealAccess(path, mode);
}

static int CLNWrapFaccessat(int dirfd, const char *path, int mode, int flags) {
    if (!gRealFaccessat) return -1;
    if (path) {
        char *full = CLNDirfdFullPath(dirfd, path);
        char *mapped = full ? CLNMapAlloc(full) : NULL;
        if (mapped) {
            int r = gRealFaccessat(dirfd, mapped, mode, flags);
            if (r == 0) CLNNoteOverlayHit("faccessat", full, mapped);
            free(mapped); free(full);
            if (r == 0) return 0;
            if (CLNShouldBlockFallback(path)) { errno = ENOENT; return -1; }
        } else {
            BOOL block = full ? CLNShouldBlockFallback(full) : (path[0] == '/' && CLNShouldBlockFallback(path));
            if (full) free(full);
            if (block) { errno = ENOENT; return -1; }
        }
    }
    return gRealFaccessat(dirfd, path, mode, flags);
}

static DIR *CLNWrapOpendir(const char *path) {
    if (!gRealOpendir) return NULL;
    if (path) {
        char *mapped = CLNMapAlloc(path);
        if (mapped) {
            DIR *d = gRealOpendir(mapped);
            if (d) CLNNoteOverlayHit("opendir", path, mapped);
            free(mapped);
            if (d) return d;
            if (CLNShouldBlockFallback(path)) { errno = ENOENT; return NULL; }
        }
    }
    if (CLNShouldBlockFallback(path)) { errno = ENOENT; return NULL; }
    return gRealOpendir(path);
}

#pragma mark - GOT 重绑

static int CLNPatchSlots(uintptr_t start, uintptr_t end, uintptr_t oldAddr, uintptr_t newAddr,
                         vm_prot_t restoreProt, BOOL isAuthSection) {
    if (!start || end <= start || (end - start) < sizeof(uintptr_t)) return 0;
    if (isAuthSection) {
        // arm64e 的 __auth_got / __AUTH 段槽位带 PAC 签名，直接写入未签名函数指针会在调用时认证失败闪退。
        atomic_fetch_add_explicit(&gAuthSlotsSkipped, 1, memory_order_relaxed);
        return 0;
    }
    int patched = 0;
    uintptr_t pageSize = (uintptr_t)getpagesize();
    if (!oldAddr) return 0;
    for (uintptr_t slot = (start + 7) & ~(uintptr_t)7; slot + sizeof(uintptr_t) <= end; slot += sizeof(uintptr_t)) {
        uintptr_t *p = (uintptr_t *)slot;
        uintptr_t cur = *p;
        // 只替换精确相等的未签名指针；带 PAC 高位的槽跳过，避免写坏签名。
        if (cur != oldAddr) {
            if ((cur >> 47) != 0 && (cur >> 47) != 0x1FFFF) {
                atomic_fetch_add_explicit(&gSignedSlotsSkipped, 1, memory_order_relaxed);
            }
            continue;
        }
        uintptr_t page = slot & ~(pageSize - 1);
        kern_return_t kr = vm_protect(mach_task_self(), (vm_address_t)page, (vm_size_t)pageSize, FALSE,
                                      VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
        if (kr != KERN_SUCCESS) continue;
        *p = newAddr;
        patched++;
        vm_protect(mach_task_self(), (vm_address_t)page, (vm_size_t)pageSize, FALSE, restoreProt);
    }
    return patched;
}

static BOOL CLNImageIsAppOwned(const char *name) {
    if (!name || !*name) return NO;
    if (strncmp(name, "/usr/lib/", 9) == 0 || strncmp(name, "/System/", 8) == 0 ||
        strncmp(name, "/private/preboot/", 17) == 0 || strncmp(name, "/Developer/", 11) == 0) return NO;
    return YES;
}

static int CLNTotalSlots(void) {
    return gPatchedFopen + gPatchedOpen + gPatchedOpenat + gPatchedStat + gPatchedLstat +
           gPatchedAccess + gPatchedOpendir + gPatchedFreopen + gPatchedFaccessat + gPatchedOpenDprotected;
}

int CalenorVANRedirectSlotCount(void) {
    return gInstallDone ? CLNTotalSlots() : 0;
}

int CalenorVANRedirectInstall(void) {
    if (gInstallDone) {
        return CLNTotalSlots();
    }

    gRealFopen = (FILE *(*)(const char *, const char *))dlsym(RTLD_DEFAULT, "fopen");
    gRealFreopen = (FILE *(*)(const char *, const char *, FILE *))dlsym(RTLD_DEFAULT, "freopen");
    gRealOpen = (int (*)(const char *, int, ...))dlsym(RTLD_DEFAULT, "open");
    gRealOpenat = (int (*)(int, const char *, int, ...))dlsym(RTLD_DEFAULT, "openat");
    gRealOpenDprotected = (int (*)(const char *, int, int, int, ...))dlsym(RTLD_DEFAULT, "open_dprotected_np");
    gRealStat = (int (*)(const char *, struct stat *))dlsym(RTLD_DEFAULT, "stat");
    gRealLstat = (int (*)(const char *, struct stat *))dlsym(RTLD_DEFAULT, "lstat");
    gRealAccess = (int (*)(const char *, int))dlsym(RTLD_DEFAULT, "access");
    gRealFaccessat = (int (*)(int, const char *, int, int))dlsym(RTLD_DEFAULT, "faccessat");
    gRealOpendir = (DIR *(*)(const char *))dlsym(RTLD_DEFAULT, "opendir");
    gRealOpenNoCancel = (int (*)(const char *, int, ...))dlsym(RTLD_DEFAULT, "open$NOCANCEL");
    gRealStatInode = (int (*)(const char *, struct stat *))dlsym(RTLD_DEFAULT, "stat$INODE64");
    gRealLstatInode = (int (*)(const char *, struct stat *))dlsym(RTLD_DEFAULT, "lstat$INODE64");

    uint32_t imageCount = _dyld_image_count();
    Dl_info selfInfo;
    const void *selfHeader = NULL;
    if (dladdr((void *)&CalenorVANRedirectInstall, &selfInfo)) selfHeader = selfInfo.dli_fbase;
    for (uint32_t ii = 0; ii < imageCount; ii++) {
        const struct mach_header_64 *hdr = (const struct mach_header_64 *)_dyld_get_image_header(ii);
        if (!hdr || hdr->magic != MH_MAGIC_64) continue;
        if (selfHeader && (const void *)hdr == selfHeader) continue; // 自己的 GOT 绝不能改，否则包装函数递归
        const char *imgName = _dyld_get_image_name(ii);
        if (!CLNImageIsAppOwned(imgName)) continue; // 系统共享缓存/系统库不碰（避免改坏系统页/PAC）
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
        if (!textVMAddr) continue;
        uintptr_t slide = (uintptr_t)hdr - textVMAddr;
        BOOL patchedThisImage = NO;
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
                BOOL segAuth = strstr(seg->segname, "AUTH") != NULL;
                vm_prot_t restoreProt = VM_PROT_READ;
                if (!segAuth && (seg->initprot & VM_PROT_WRITE) != 0) restoreProt |= VM_PROT_WRITE;
                const uint8_t *sects = cmds + sizeof(struct segment_command_64);
                for (uint32_t s = 0; s < seg->nsects; s++) {
                    const struct section_64 *sec = (const struct section_64 *)(sects + (size_t)s * sizeof(struct section_64));
                    BOOL nameGot = strstr(sec->sectname, "got") != NULL || strstr(sec->sectname, "la_symbol_ptr") != NULL ||
                                   strstr(sec->sectname, "nl_symbol_ptr") != NULL;
                    if (!nameGot) continue;
                    BOOL secAuth = segAuth || strstr(sec->sectname, "auth") != NULL;
                    uintptr_t start = (uintptr_t)(sec->addr + slide);
                    uintptr_t stop = start + (uintptr_t)sec->size;
                    int before = CLNTotalSlots();
#define CLN_PATCH(field, real, wrap) do { if (real) { (field) += CLNPatchSlots(start, stop, (uintptr_t)(real), (uintptr_t)(wrap), restoreProt, secAuth); } } while (0)
                    CLN_PATCH(gPatchedFopen, gRealFopen, &CLNWrapFopen);
                    CLN_PATCH(gPatchedFreopen, gRealFreopen, &CLNWrapFreopen);
                    CLN_PATCH(gPatchedOpen, gRealOpen, &CLNWrapOpen);
                    if (gRealOpenNoCancel && gRealOpenNoCancel != gRealOpen) {
                        gPatchedOpen += CLNPatchSlots(start, stop, (uintptr_t)gRealOpenNoCancel, (uintptr_t)&CLNWrapOpen, restoreProt, secAuth);
                    }
                    CLN_PATCH(gPatchedOpenat, gRealOpenat, &CLNWrapOpenat);
                    CLN_PATCH(gPatchedOpenDprotected, gRealOpenDprotected, &CLNWrapOpenDprotected);
                    CLN_PATCH(gPatchedStat, gRealStat, &CLNWrapStat);
                    if (gRealStatInode && gRealStatInode != gRealStat) {
                        gPatchedStat += CLNPatchSlots(start, stop, (uintptr_t)gRealStatInode, (uintptr_t)&CLNWrapStat, restoreProt, secAuth);
                    }
                    CLN_PATCH(gPatchedLstat, gRealLstat, &CLNWrapLstat);
                    if (gRealLstatInode && gRealLstatInode != gRealLstat) {
                        gPatchedLstat += CLNPatchSlots(start, stop, (uintptr_t)gRealLstatInode, (uintptr_t)&CLNWrapLstat, restoreProt, secAuth);
                    }
                    CLN_PATCH(gPatchedAccess, gRealAccess, &CLNWrapAccess);
                    CLN_PATCH(gPatchedFaccessat, gRealFaccessat, &CLNWrapFaccessat);
                    CLN_PATCH(gPatchedOpendir, gRealOpendir, &CLNWrapOpendir);
#undef CLN_PATCH
                    if (CLNTotalSlots() > before) patchedThisImage = YES;
                }
            }
            cmds += lc->cmdsize;
        }
        if (patchedThisImage) atomic_fetch_add_explicit(&gImagesPatched, 1, memory_order_relaxed);
    }
    gInstallDone = 1;
    CalenorDiagLog(@"VAN", @"redirect install: fopen=%d freopen=%d open=%d openat=%d open_dprotected=%d stat=%d lstat=%d access=%d faccessat=%d opendir=%d total=%d",
                   gPatchedFopen, gPatchedFreopen, gPatchedOpen, gPatchedOpenat, gPatchedOpenDprotected,
                   gPatchedStat, gPatchedLstat, gPatchedAccess, gPatchedFaccessat, gPatchedOpendir, CLNTotalSlots());
    return CLNTotalSlots();
}

void *CalenorVANRedirectTestFopen(const char *path, const char *mode) {
    return (void *)CLNWrapFopen(path, mode);
}

void *CalenorVANRedirectTestFopenWithOverlay(const char *path, const char *mode, const char *_Nullable overlayDir) {
    if (!gRealFopen) gRealFopen = (FILE *(*)(const char *, const char *))dlsym(RTLD_DEFAULT, "fopen"); // R167：稳定模式下钩子未装也要能自检
    if (!gRealFopen) return NULL;
    if (path && mode && overlayDir && *overlayDir) {
        char *mapped = CLNMapAllocWithOverlay(path, overlayDir);
        if (mapped) {
            FILE *f = gRealFopen(mapped, mode);
            free(mapped);
            if (f) return f;
        }
    }
    return gRealFopen(path, mode);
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
    [s appendFormat:@"redirect: installed=%d 槽[fopen=%d freopen=%d open=%d openat=%d open_dprotected=%d stat=%d lstat=%d access=%d faccessat=%d opendir=%d]\n",
     gInstallDone ? 1 : 0, gPatchedFopen, gPatchedFreopen, gPatchedOpen, gPatchedOpenat, gPatchedOpenDprotected,
     gPatchedStat, gPatchedLstat, gPatchedAccess, gPatchedFaccessat, gPatchedOpendir];
    [s appendFormat:@"overlay=%@\n", (ov && *ov) ? [NSString stringWithUTF8String:ov] : @"(关闭/默认客户端)"];
    [s appendFormat:@"真实读取命中=%u 映射尝试=%u 命中镜像=%u auth跳过=%u 签名槽跳过=%u\n",
     atomic_load_explicit(&gOverlayReadHits, memory_order_relaxed),
     atomic_load_explicit(&gOverlayMapAttempts, memory_order_relaxed),
     atomic_load_explicit(&gImagesPatched, memory_order_relaxed),
     atomic_load_explicit(&gAuthSlotsSkipped, memory_order_relaxed),
     atomic_load_explicit(&gSignedSlotsSkipped, memory_order_relaxed)];
    return s;
}
