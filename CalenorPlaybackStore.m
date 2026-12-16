// CalenorPlaybackStore.m — 实现见头文件注释
#import "CalenorPlaybackStore.h"
#import "CalenorPerfLog.h"

NSNotificationName const CalenorPlaybackStoreDidChangeNotification = @"CalenorPlaybackStoreDidChangeNotification";

@interface CalenorPlaybackStore ()
// r7：推送合并——主线程拥塞时多条快照排队，旧实现每条都发一次通知（4Hz 风暴放大），
// 现在只保留最新快照，一次 runloop 只广播一次（状态源语义即“最新值”，无损）。
@property (nonatomic, copy, nullable) NSDictionary *pendingSnap;
@property (nonatomic, assign) BOOL flushScheduled;
@property (nonatomic) long long trackId;
@property (nonatomic, copy, nullable) NSString *title;
@property (nonatomic, copy, nullable) NSString *artist;
@property (nonatomic, copy, nullable) NSString *album;
@property (nonatomic, copy, nullable) NSString *coverURL;
@property (nonatomic) BOOL needsVip;
@property (nonatomic) CalenorPlaybackState state;
@property (nonatomic) NSTimeInterval currentTime;
@property (nonatomic) NSTimeInterval duration;
@property (nonatomic, copy, nullable) NSString *currentLyric;
@property (nonatomic, copy) NSArray<NSDictionary *> *lyricLines;
@property (nonatomic) NSInteger lyricIndex;
@property (nonatomic, copy, nullable) NSString *lastError;
@property (nonatomic) NSInteger trackIndex;
@property (nonatomic) NSInteger trackCount;
@property (nonatomic, copy, nullable) NSString *queueTitle;
@property (nonatomic, copy, nullable) NSString *streamLevel;
@property (nonatomic) long long streamBitrate;
@property (nonatomic, copy, nullable) NSString *streamFormat;
@end

@implementation CalenorPlaybackStore

+ (instancetype)shared {
    static CalenorPlaybackStore *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [[CalenorPlaybackStore alloc] init];
        s.lyricLines = @[];
        s.lyricIndex = -1;
    });
    return s;
}

// 快照整体提交：一次赋值一次广播，避免 UI 收到中间态。
- (void)engineUpdate:(NSDictionary *)snap {
    if (![snap isKindOfClass:[NSDictionary class]]) return;
    @synchronized (self) {
        self.pendingSnap = snap;      // r7：只保留最新一条
        if (self.flushScheduled) return;
        self.flushScheduled = YES;
    }
    dispatch_async(dispatch_get_main_queue(), ^{ [self flushPendingSnapshot]; });
}

- (void)flushPendingSnapshot {
    NSDictionary *snap = nil;
    @synchronized (self) {
        snap = self.pendingSnap;
        self.pendingSnap = nil;
        self.flushScheduled = NO;
    }
    if (!snap) return;
    CalenorPerfScopeEnter(CalenorPerfModuleKVO, "store.flushSnapshot");
    {
        id v;
        if ((v = snap[@"trackId"])) self.trackId = [v longLongValue];
        if ((v = snap[@"title"])) self.title = [v isKindOfClass:[NSString class]] ? v : nil;
        if ((v = snap[@"artist"])) self.artist = [v isKindOfClass:[NSString class]] ? v : nil;
        if ((v = snap[@"album"])) self.album = [v isKindOfClass:[NSString class]] ? v : nil;
        if ((v = snap[@"coverURL"])) self.coverURL = [v isKindOfClass:[NSString class]] ? v : nil;
        if ((v = snap[@"needsVip"])) self.needsVip = [v boolValue];
        if ((v = snap[@"state"])) self.state = (CalenorPlaybackState)[v integerValue];
        if ((v = snap[@"currentTime"])) self.currentTime = [v doubleValue];
        if ((v = snap[@"duration"])) self.duration = [v doubleValue];
        if ((v = snap[@"currentLyric"])) self.currentLyric = [v isKindOfClass:[NSString class]] ? v : nil;
        if ((v = snap[@"lyricLines"])) self.lyricLines = [v isKindOfClass:[NSArray class]] ? v : @[];
        if ((v = snap[@"lyricIndex"])) self.lyricIndex = [v integerValue];
        if ((v = snap[@"lastError"])) self.lastError = [v isKindOfClass:[NSString class]] ? v : nil;
        if ((v = snap[@"trackIndex"])) self.trackIndex = [v integerValue];
        if ((v = snap[@"trackCount"])) self.trackCount = [v integerValue];
        if ((v = snap[@"queueTitle"])) self.queueTitle = [v isKindOfClass:[NSString class]] ? v : nil;
        if ((v = snap[@"streamLevel"])) self.streamLevel = [v isKindOfClass:[NSString class]] ? v : nil;
        if ((v = snap[@"streamBitrate"])) self.streamBitrate = [v longLongValue];
        if ((v = snap[@"streamFormat"])) self.streamFormat = [v isKindOfClass:[NSString class]] ? v : nil;
        [[NSNotificationCenter defaultCenter] postNotificationName:CalenorPlaybackStoreDidChangeNotification object:self];
    }
    CalenorPerfScopeExit(CalenorPerfModuleKVO, "store.flushSnapshot");
}

@end
