// CalenorDiag.m — R150 面板诊断日志工具实现。
#import "CalenorDiag.h"
#import "CLNLog.h"

static NSObject *CalenorDiagLock(void) {
    static NSObject *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSObject new]; });
    return lock;
}

NSString *CalenorDiagDocumentsPath(void) {
    return NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?: NSTemporaryDirectory();
}

NSString *CalenorDiagPath(void) {
    return [CalenorDiagDocumentsPath() stringByAppendingPathComponent:@"CalenorDiag.log"];
}

void CalenorDiagLog(NSString *module, NSString *format, ...) {
    if (!format) return;
    va_list args;
    va_start(args, format);
    NSString *msg = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    if (!msg) return;
    NSDateFormatter *fmt = nil;
    @synchronized(CalenorDiagLock()) {
        static NSDateFormatter *df = nil;
        if (!df) {
            df = [[NSDateFormatter alloc] init];
            df.dateFormat = @"MM-dd HH:mm:ss";
        }
        fmt = df;
    }
    NSString *stamp = [fmt stringFromDate:[NSDate date]] ?: @"";
    NSString *line = [NSString stringWithFormat:@"[%@][%@] %@\n", stamp, module ?: @"-", msg];
    @synchronized(CalenorDiagLock()) {
        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *path = CalenorDiagPath();
        NSDictionary *attrs = [fm attributesOfItemAtPath:path error:nil];
        if ([attrs[NSFileSize] unsignedLongLongValue] > 300 * 1024) {
            [fm removeItemAtPath:path error:nil];
        }
        NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
        if (!data) return;
        if (![fm fileExistsAtPath:path]) {
            [fm createFileAtPath:path contents:data attributes:nil];
        } else {
            NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
            if (fh) {
                @try {
                    [fh seekToEndOfFile];
                    [fh writeData:data];
                } @catch (__unused NSException *e) {}
                [fh closeFile];
            }
        }
    }
}

NSArray<NSString *> *CalenorDiagExistingLogPaths(void) {
    NSString *docs = CalenorDiagDocumentsPath();
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    void (^add)(NSString *) = ^(NSString *p) {
        if (!p.length) return;
        if (![NSFileManager.defaultManager fileExistsAtPath:p]) return;
        if (![paths containsObject:p]) [paths addObject:p];
    };
    add([docs stringByAppendingPathComponent:@"CalenorDiag.log"]);
    add([docs stringByAppendingPathComponent:@"CalenorESP.log"]);
    add([docs stringByAppendingPathComponent:@"calenor_playback.log"]);
    add([docs stringByAppendingPathComponent:@"CalenorLogs/CalenorLaunch.log"]);
    // CLNLog 实际落盘位置（可能是 /var/mobile/Documents/CalenorLogs 或 tmp）
    NSString *cln = CLNLogPath();
    if (cln.length) add(cln);
    NSString *tmpLog = [NSTemporaryDirectory() stringByAppendingPathComponent:@"CalenorLaunch.log"];
    add(tmpLog);
    return paths;
}

static NSString *CalenorDiagReadTail(NSString *path, NSUInteger maxBytes) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSDictionary *attrs = [fm attributesOfItemAtPath:path error:nil];
    unsigned long long size = [attrs[NSFileSize] unsignedLongLongValue];
    if (![fm fileExistsAtPath:path]) return nil;
    NSFileHandle *fh = [NSFileHandle fileHandleForReadingAtPath:path];
    if (!fh) return nil;
    NSData *data = nil;
    @try {
        if (size > maxBytes && maxBytes > 0) {
            [fh seekToFileOffset:(unsigned long long)(size - maxBytes)];
            // 丢弃半行：找到第一个换行符
            NSData *tail = [fh readDataToEndOfFile];
            const char *bytes = (const char *)tail.bytes;
            NSUInteger len = tail.length, start = 0;
            while (start < len && bytes[start] != '\n') start++;
            if (start < len) start++;
            data = [tail subdataWithRange:NSMakeRange(start, len - start)];
        } else {
            data = [fh readDataToEndOfFile];
        }
    } @catch (__unused NSException *e) {}
    [fh closeFile];
    if (!data.length) return @"";
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"";
}

NSString *CalenorDiagCombinedLog(NSUInteger maxBytes) {
    NSMutableString *out = [NSMutableString string];
    for (NSString *path in CalenorDiagExistingLogPaths()) {
        NSString *tail = CalenorDiagReadTail(path, maxBytes ?: 4096);
        if (tail == nil) continue;
        NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil];
        unsigned long long size = [attrs[NSFileSize] unsignedLongLongValue];
        [out appendFormat:@"===== %@ (%llu B) =====\n%@\n", path.lastPathComponent, size, tail];
    }
    return out;
}

BOOL CalenorDiagClearPath(NSString *path) {
    if (!path.length) return NO;
    NSString *home = NSHomeDirectory();
    NSString *tmp = NSTemporaryDirectory();
    NSString *rp = path.stringByStandardizingPath;
    BOOL inside = ([rp hasPrefix:[[home stringByStandardizingPath] stringByAppendingString:@"/"]] ||
                   [rp hasPrefix:[[tmp stringByStandardizingPath] stringByAppendingString:@"/"]]);
    if (!inside) return NO;
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm fileExistsAtPath:rp]) return YES;
    return [fm removeItemAtPath:rp error:nil];
}

BOOL CalenorDiagClearAll(void) {
    BOOL ok = YES;
    // 清除前先收集路径（包括尚不存在的已知位置）
    NSMutableArray<NSString *> *paths = [NSMutableArray arrayWithArray:CalenorDiagExistingLogPaths()];
    NSString *docs = CalenorDiagDocumentsPath();
    [paths addObject:[docs stringByAppendingPathComponent:@"CalenorDiag.log"]];
    [paths addObject:[docs stringByAppendingPathComponent:@"CalenorESP.log"]];
    [paths addObject:[docs stringByAppendingPathComponent:@"calenor_playback.log"]];
    [paths addObject:[docs stringByAppendingPathComponent:@"CalenorLogs/CalenorLaunch.log"]];
    NSString *cln = CLNLogPath();
    if (cln.length) [paths addObject:cln];
    for (NSString *p in paths) {
        if (!CalenorDiagClearPath(p)) ok = NO;
    }
    return ok;
}
