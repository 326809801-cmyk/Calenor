#import "CLNLog.h"

/// 行数上限：超出后只留尾部，避免长期驻留把日志写满。
static const NSUInteger CLNLogMaxLines = 2000;
static const NSUInteger CLNLogTailLines = 1200;

static FILE *gLogFile;
static NSUInteger gLineCount;

static NSString *CLNLogFileName(void) { return @"CalenorLaunch.log"; }

static NSArray<NSString *> *CLNLogDirs(void) {
    return @[
        @"/var/mobile/Documents/CalenorLogs",
        @"/var/mobile/Library/Logs",
        NSTemporaryDirectory() ?: @"/tmp"
    ];
}

static NSString *CLNLogChosenPath(void) {
    static NSString *chosen;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        for (NSString *dir in CLNLogDirs()) {
            NSError *error = nil;
            [NSFileManager.defaultManager createDirectoryAtPath:dir
                                    withIntermediateDirectories:YES
                                                     attributes:nil
                                                          error:&error];
            if (error) { continue; }
            NSString *path = [dir stringByAppendingPathComponent:CLNLogFileName()];
            FILE *probe = fopen(path.fileSystemRepresentation, "a");
            if (probe) { fclose(probe); chosen = path; break; }
        }
    });
    return chosen;
}

static FILE *CLNLogFile(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *path = CLNLogChosenPath();
        if (path) { gLogFile = fopen(path.fileSystemRepresentation, "a"); }
    });
    return gLogFile;
}

NSString *CLNLogPath(void) {
    NSString *chosen = CLNLogChosenPath();
    if (chosen) { return chosen; }
    NSString *dir = CLNLogDirs().firstObject ?: NSTemporaryDirectory();
    return [dir stringByAppendingPathComponent:CLNLogFileName()];
}

/// 超行轮换：读回现有内容，只保留尾部 CLNLogTailLines 行，截断重写。
static void CLNLogRotateIfNeeded(void) {
    if (gLineCount < CLNLogMaxLines) { return; }
    NSString *path = CLNLogChosenPath();
    if (!path) { gLineCount = 0; return; }
    if (gLogFile) { fflush(gLogFile); fclose(gLogFile); gLogFile = NULL; }

    NSString *existing = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
    NSArray<NSString *> *lines = existing ? [existing componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet] : @[];
    if (lines.count > CLNLogTailLines) {
        NSArray<NSString *> *tail = [lines subarrayWithRange:NSMakeRange(lines.count - CLNLogTailLines, CLNLogTailLines)];
        [[tail componentsJoinedByString:@"\n"] writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        gLineCount = CLNLogTailLines;
    } else {
        gLineCount = lines.count;
    }
    gLogFile = fopen(path.fileSystemRepresentation, "a");
}

void CLNLog(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);

    static NSDateFormatter *formatter;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        formatter = [[NSDateFormatter alloc] init];
        formatter.dateFormat = @"HH:mm:ss.SSS";
    });
    NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [formatter stringFromDate:NSDate.date], message];

    FILE *file = CLNLogFile();
    if (file) {
        fputs(line.UTF8String, file);
        fflush(file);
        gLineCount += 1;
        CLNLogRotateIfNeeded();
    }
    NSLog(@"[Calenor] %@", message);
}

void CLNLogHit(NSString *stage, CGPoint point, UIView *_Nullable hitView) {
    NSString *hit = hitView ? NSStringFromClass([hitView class]) : @"nil(穿透)";
    CLNLog(@"HIT [%@] point=(%.0f,%.0f) hit=%@", stage, point.x, point.y, hit);
}

static NSString *gLastError;

NSString *CLNLastError(void) {
    return gLastError;
}

BOOL CLNSafeRun(NSString *stage, dispatch_block_t block) {
    @try {
        block();
        return YES;
    } @catch (NSException *exception) {
        gLastError = [NSString stringWithFormat:@"%@：%@ %@", stage, exception.name, exception.reason];
        CLNLog(@"!! EXCEPTION in %@: %@ — %@\n%@", stage, exception.name, exception.reason,
               [exception.callStackSymbols componentsJoinedByString:@"\n"]);
        return NO;
    }
}
