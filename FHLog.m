// FHLog.m —— 落盘日志实现
#import "FHLog.h"
#import <stdio.h>
#import <string.h>

static NSString *gFHLogPath = nil;
static dispatch_queue_t gFHLogQueue = nil;
static dispatch_once_t gFHLogOnce;

static void FHLogInit(void) {
    dispatch_once(&gFHLogOnce, ^{
        gFHLogQueue = dispatch_queue_create("com.calenor.fhlog", DISPATCH_QUEUE_SERIAL);
        NSArray *paths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,
                                                             NSUserDomainMask, YES);
        if (paths.count == 0) { gFHLogPath = nil; return; }
        NSString *docs = paths[0];
        if (docs.length == 0) { gFHLogPath = nil; return; }
        gFHLogPath = [docs stringByAppendingPathComponent:@"FH_RouteC.log"];
    });
}

NSString *FHLogPath(void) {
    FHLogInit();
    return gFHLogPath;
}

NSArray<NSString *> *FHLogReadTail(NSInteger maxLines) {
    FHLogInit();
    NSMutableArray<NSString *> *result = [NSMutableArray array];
    if (gFHLogPath == nil || maxLines <= 0) return result;

    // 与写侧同一串行队列，避免读到交错写入；只读 fopen("r")，无 mach/vm 调用、不写文件
    dispatch_sync(gFHLogQueue, ^{
        FILE *fp = fopen(gFHLogPath.fileSystemRepresentation, "r");
        if (fp == NULL) return;
        NSMutableArray *all = [NSMutableArray array];
        char buf[1024];
        while (fgets(buf, sizeof(buf), fp) != NULL) {
            NSString *line = [NSString stringWithUTF8String:buf];
            if (line == nil) continue;
            line = [line stringByTrimmingCharactersInSet:[NSCharacterSet newlineCharacterSet]];
            if (line.length > 0) [all addObject:line];
        }
        fclose(fp);

        NSInteger count = (NSInteger)all.count;
        NSInteger from = count - maxLines;
        if (from < 0) from = 0;
        for (NSInteger i = from; i < count; i++) {
            [result addObject:all[i]];
        }
    });
    return result;
}

void FHLogReset(NSString *header) {
    FHLogInit();
    if (gFHLogPath == nil) return;
    NSString *h = header ?: @"";
    dispatch_sync(gFHLogQueue, ^{
        NSError *err = nil;
        [h writeToFile:gFHLogPath atomically:YES encoding:NSUTF8StringEncoding error:&err];
        if (err) { /* 写失败静默 */ }
    });
}

void FHLog(NSString *fmt, ...) {
    FHLogInit();
    if (gFHLogPath == nil) return;

    va_list ap;
    va_start(ap, fmt);
    NSString *line = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    if (line == nil) return;

    // NSDateFormatter 非线程安全：时间戳格式化与落盘一并放到串行队列内完成，
    // 避免多个线程同时在调用方线程上触碰同一个静态 formatter。
    NSString *lineCopy = line;
    dispatch_async(gFHLogQueue, ^{
        static NSDateFormatter *df = nil;
        static dispatch_once_t dfOnce;
        dispatch_once(&dfOnce, ^{
            df = [[NSDateFormatter alloc] init];
            df.dateFormat = @"HH:mm:ss.SSS";
        });
        NSString *ts = [df stringFromDate:[NSDate date]];
        NSString *out = [NSString stringWithFormat:@"[%@] %@\n", ts, lineCopy];
        const char *c = out.UTF8String;
        if (c == NULL) return;
        FILE *fp = fopen(gFHLogPath.fileSystemRepresentation, "a");
        if (fp == NULL) return;
        fputs(c, fp);
        fflush(fp);
        fclose(fp);
    });
}
