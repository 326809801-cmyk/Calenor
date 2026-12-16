#import "CalenorCrashDump.h"
#import "MGRenderState.h"
#import "CalenorConfig.h"
#import <Foundation/Foundation.h>

#import <signal.h>
#import <execinfo.h>
#import <dlfcn.h>
#import <unistd.h>
#import <fcntl.h>
#import <string.h>
#import <stdlib.h>
#import <time.h>
#import <limits.h>
#import <pthread.h>

// ---------------------------------------------------------------------------
// P0 崩溃落盘取证（诊断手段，不是修复）
// - 未捕获异常 handler：保存旧 handler，落盘后继续调用旧 handler。
// - 崩溃信号（SEGV/SBUS/ABRT/ILL/FPE）：保存旧 sigaction，落盘后 chain 旧 handler；
//   旧为默认/忽略时恢复默认并 re-raise，保留系统终止行为。
// - handler 内只做只读查找 + open/write 等 async-signal-safe 操作；不碰 ObjC 容器、
//   不分配堆对象（异常 handler 内读取 NSException 名/原因属既有惯例，单独隔离）。
// 落盘：Documents/calenor_crash_last.txt；上一份保留为 calenor_crash_prev.txt。
// ---------------------------------------------------------------------------

static char sLastPath[PATH_MAX];
static char sPrevPath[PATH_MAX];
// R32：双写第二落点——Files「我的 iPhone」根目录 CalenorLogs（/var/mobile/Documents/CalenorLogs）。
static char sLastPathLogs[PATH_MAX];
static char sPrevPathLogs[PATH_MAX];

static NSUncaughtExceptionHandler *sOldExceptionHandler = NULL;

static const int kCrashSignals[] = { SIGSEGV, SIGBUS, SIGABRT, SIGILL, SIGFPE };
#define CAL_CRASH_SIG_COUNT (sizeof(kCrashSignals) / sizeof(kCrashSignals[0]))
static struct sigaction sOldSigAction[CAL_CRASH_SIG_COUNT];

static const char *CalenorSignalName(int sig) {
    switch (sig) {
        case SIGSEGV: return "SIGSEGV";
        case SIGBUS:  return "SIGBUS";
        case SIGABRT: return "SIGABRT";
        case SIGILL:  return "SIGILL";
        case SIGFPE:  return "SIGFPE";
        default:      return "SIG?";
    }
}

// --- 最小 async-signal-safe 输出辅助（手写 hex/十进制，不用 snprintf/NSString） ---
static void cd_write(int fd, const char *s) {
    if (fd < 0 || !s) return;
    size_t n = strlen(s);
    while (n > 0) {
        ssize_t w = write(fd, s, n);
        if (w <= 0) break;
        s += (size_t)w; n -= (size_t)w;
    }
}

static void cd_write_hex(int fd, uintptr_t v) {
    char tmp[32]; int t = 0;
    if (v == 0) { cd_write(fd, "0"); return; }
    while (v > 0) { tmp[t++] = "0123456789abcdef"[v & 15]; v >>= 4; }
    while (t > 0) { char c = tmp[--t]; write(fd, &c, 1); }
}

static void cd_write_int(int fd, long long v) {
    if (v < 0) { cd_write(fd, "-"); v = -v; }
    char tmp[24]; int t = 0;
    if (v == 0) { cd_write(fd, "0"); return; }
    while (v > 0) { tmp[t++] = "0123456789"[v % 10]; v /= 10; }
    while (t > 0) { char c = tmp[--t]; write(fd, &c, 1); }
}

static void cd_dump_frames(int fd) {
    void *frames[64];
    int n = backtrace(frames, 64);
    cd_write(fd, "backtrace frames="); cd_write_int(fd, n); cd_write(fd, "\n");
    for (int i = 0; i < n; i++) {
        Dl_info info;
        memset(&info, 0, sizeof(info));
        int ok = dladdr(frames[i], &info);
        cd_write(fd, "  #"); cd_write_int(fd, i);
        cd_write(fd, " 0x"); cd_write_hex(fd, (uintptr_t)frames[i]);
        if (ok) {
            const char *mod = info.dli_fname ? info.dli_fname : "(?)";
            const char *sym = info.dli_sname ? info.dli_sname : "(none)";
            // 模块内偏移 = 帧地址 - 镜像基址（dl_fbase），配合未 strip 符号/UUID 对栈。
            uintptr_t off = info.dli_fbase ? (uintptr_t)frames[i] - (uintptr_t)info.dli_fbase : 0;
            cd_write(fd, " mod="); cd_write(fd, mod);
            cd_write(fd, " sym="); cd_write(fd, sym);
            cd_write(fd, " off=0x"); cd_write_hex(fd, off);
        }
        cd_write(fd, "\n");
    }
}

// kind: "exception" / "signal"；detail: 异常名或信号名（C 字符串，handler 内安全）。
static void cd_dump_core(const char *kind, const char *detail) {
    if (!sLastPath[0] && !sLastPathLogs[0]) return;
    // 上一份滚存为 prev（rename(2) 为 async-signal-safe）；两处落点分别滚存。
    if (sLastPath[0]) rename(sLastPath, sPrevPath);
    if (sLastPathLogs[0]) rename(sLastPathLogs, sPrevPathLogs);

    int fd = sLastPath[0] ? open(sLastPath, O_WRONLY | O_CREAT | O_TRUNC, 0644) : -1;
    int fdLogs = sLastPathLogs[0] ? open(sLastPathLogs, O_WRONLY | O_CREAT | O_TRUNC, 0644) : -1;
    if (fd < 0 && fdLogs < 0) return;

    time_t now = time(NULL);
    // 头部（两处各写一份）。
    for (int fdi = 0; fdi < 2; fdi++) {
        int f = fdi == 0 ? fd : fdLogs;
        if (f < 0) continue;
        cd_write(f, "=== Calenor crash dump ===\n");
        cd_write(f, "kind="); cd_write(f, kind ? kind : "?");
        cd_write(f, " detail="); cd_write(f, detail ? detail : "?");
        cd_write(f, " time="); cd_write_int(f, (long long)now);
        cd_write(f, " stage="); cd_write(f, MGRenderStateStageTag());
        cd_write(f, " pid="); cd_write_int(f, (long long)getpid());
        cd_write(f, " tid=0x"); cd_write_hex(f, (uintptr_t)pthread_self());
        cd_write(f, "\n");
        cd_dump_frames(f);
    }

    if (fd >= 0) close(fd);
    if (fdLogs >= 0) close(fdLogs);
}

static void cd_uncaughtHandler(NSException *exception) {
    // 异常 handler 上下文允许有限 ObjC 读取；取不到就落空详情，不再二次抛错。
    const char *name = "";
    const char *reason = "";
    @try {
        name = exception.name.UTF8String ?: "";
        reason = exception.reason.UTF8String ?: "";
    } @catch (__unused NSException *e) { }

    char detail[512];
    snprintf(detail, sizeof(detail), "%s | %s", name, reason);
    cd_dump_core("exception", detail);

    if (sOldExceptionHandler) sOldExceptionHandler(exception);
}

static void cd_signalHandler(int sig, siginfo_t *info, void *ctx) {
    (void)info; (void)ctx;
    cd_dump_core("signal", CalenorSignalName(sig));

    int slot = -1;
    for (int i = 0; i < CAL_CRASH_SIG_COUNT; i++) {
        if (kCrashSignals[i] == sig) { slot = i; break; }
    }
    if (slot >= 0) {
        struct sigaction *old = &sOldSigAction[slot];
        if (old->sa_flags & SA_SIGINFO) {
            if (old->sa_sigaction) old->sa_sigaction(sig, info, ctx);
        } else if (old->sa_handler && old->sa_handler != SIG_DFL && old->sa_handler != SIG_IGN) {
            old->sa_handler(sig);
        } else {
            struct sigaction dfl;
            memset(&dfl, 0, sizeof(dfl));
            dfl.sa_handler = SIG_DFL;
            sigaction(sig, &dfl, NULL);
            raise(sig);
        }
    } else {
        raise(sig);
    }
}

void CalenorCrashDumpInstall(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        if (docs) {
            NSString *last = [docs stringByAppendingPathComponent:@"calenor_crash_last.txt"];
            NSString *prev = [docs stringByAppendingPathComponent:@"calenor_crash_prev.txt"];
            strncpy(sLastPath, last.fileSystemRepresentation, sizeof(sLastPath) - 1);
            strncpy(sPrevPath, prev.fileSystemRepresentation, sizeof(sPrevPath) - 1);
            sLastPath[sizeof(sLastPath) - 1] = '\0';
            sPrevPath[sizeof(sPrevPath) - 1] = '\0';
        }
        // R32 第二落点：CalenorLogs（Files 可见）；目录在 Config logsDirectory 内创建。
        NSString *logsDir = [CalenorConfig logsDirectory];
        NSString *lastLogs = [logsDir stringByAppendingPathComponent:@"calenor_crash_last.txt"];
        NSString *prevLogs = [logsDir stringByAppendingPathComponent:@"calenor_crash_prev.txt"];
        strncpy(sLastPathLogs, lastLogs.fileSystemRepresentation, sizeof(sLastPathLogs) - 1);
        strncpy(sPrevPathLogs, prevLogs.fileSystemRepresentation, sizeof(sPrevPathLogs) - 1);
        sLastPathLogs[sizeof(sLastPathLogs) - 1] = '\0';
        sPrevPathLogs[sizeof(sPrevPathLogs) - 1] = '\0';

        // 链式未捕获异常 handler：先存旧，落盘后调用旧。
        sOldExceptionHandler = NSGetUncaughtExceptionHandler();
        NSSetUncaughtExceptionHandler(&cd_uncaughtHandler);

        // 链式崩溃信号：先存旧 sigaction，落盘后 chain。
        struct sigaction sa;
        memset(&sa, 0, sizeof(sa));
        sa.sa_sigaction = &cd_signalHandler;
        sa.sa_flags = SA_SIGINFO;
        sigemptyset(&sa.sa_mask);
        for (int i = 0; i < CAL_CRASH_SIG_COUNT; i++) {
            sigaction(kCrashSignals[i], NULL, &sOldSigAction[i]);
            sigaction(kCrashSignals[i], &sa, NULL);
        }
    });
}

const char *CalenorCrashDumpLastPathC(void) {
    return sLastPath[0] ? sLastPath : "";
}

NSString *CalenorCrashDumpLatestText(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *candidates = @[
        [CalenorConfig.logsDirectory stringByAppendingPathComponent:@"calenor_crash_last.txt"],
        [NSString stringWithUTF8String:CalenorCrashDumpLastPathC()],
    ];
    for (NSString *path in candidates) {
        if (path.length == 0) continue;
        if (![fm fileExistsAtPath:path]) continue;
        NSData *d = [NSData dataWithContentsOfFile:path];
        if (d.length == 0) continue;
        NSString *s = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
        if (s.length) return s;
    }
    return @"";
}
