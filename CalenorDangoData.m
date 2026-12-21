// CalenorDangoData.m — 数据/播放桥接层实现
// 对应原版：musicui/Library.kt · core/music/MusicPlayer.kt · NeteaseApi.kt · music/CoverCache.kt
// 桥接原则：UI 侧状态机/缓存/过期/去重逻辑按源码语义实现；网络与播放底层复用项目既有 NemApi/PlayerEngine。
#import "CalenorDangoData.h"
#import "CalenorDangoCore.h"
#import "CalenorNemApi.h"
#import "CalenorMusicAuth.h"
#import "CalenorPlayerEngine.h"
#import "CalenorPlaybackStore.h"
#import "CalenorConfig.h"
#import "CalenorPerfLog.h" // R32：面板自采样打点
#import <ImageIO/ImageIO.h>
#import <objc/runtime.h>
#import <stdatomic.h>

@interface DgAccount (Avatar)
- (void)setAvatarUrlFromPlaylists:(NSArray *)list;
@end

const long long DgFMID = -163002; // NeteaseApi.kt:313
const long long DgRecentID = -163004; // 【A6/D-NAV】最近播放伪歌单：本地 NSUserDefaults music_recent_v1（与旧工作台同键同格式）
const long long DgRoamID   = -163005; // 【A6/D-NAV】私人漫游伪歌单：NemApi privateRoam（需登录）
const long long DgLocalID  = -163006; // 【B19】本地音乐伪歌单：Documents/音乐导入

// R34：数据层异步完成后主动通知宿主标脏唤醒（复用既有封面通知通道）。
static void DgNotifyUiDirty(void) {
    void (^post)(void) = ^{ [[NSNotificationCenter defaultCenter] postNotificationName:@"CalenorDangoCoverCacheDidChange" object:nil]; };
    if ([NSThread isMainThread]) post(); else dispatch_async(dispatch_get_main_queue(), post);
}

static NSSet<NSString *> *DgLocalVisibleExtensions(void) {
    static NSSet *s; static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [NSSet setWithObjects:@"mp3", @"m4a", @"wav", @"aac", @"flac", @"mp4", @"caf", @"aiff", @"aif", nil];
    });
    return s;
}

static NSArray<NSURL *> *DgLocalAudioFileURLs(void) {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSString *dir = [docs stringByAppendingPathComponent:@"音乐导入"];
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm fileExistsAtPath:dir]) { [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL]; }
    NSArray<NSString *> *names = [fm contentsOfDirectoryAtPath:dir error:NULL] ?: @[];
    NSMutableArray<NSURL *> *out = [NSMutableArray array];
    for (NSString *name in names) {
        NSString *full = [dir stringByAppendingPathComponent:name];
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:full isDirectory:&isDir] || isDir) continue;
        NSString *ext = full.pathExtension.lowercaseString;
        if ([DgLocalVisibleExtensions() containsObject:ext]) [out addObject:[NSURL fileURLWithPath:full]];
    }
    return out;
}

// ---------------------------------------------------------------- DgTrack
@implementation DgTrack
- (NSString *)key {
    if (self.isLocal) return [NSString stringWithFormat:@"local:%lld", self.tid];
    return [NSString stringWithFormat:@"netease:%lld", self.tid];
}

+ (NSArray<NSString *> *)supportedLocalExtensions { return @[@"mp3", @"m4a", @"wav", @"aac"]; }

+ (instancetype)localTrackWithFileURL:(NSURL *)fileURL {
    if (![fileURL isFileURL]) return nil;
    NSString *path = fileURL.path;
    if (path.length == 0) return nil;
    NSString *ext = path.pathExtension.lowercaseString;
    BOOL supported = [[DgTrack supportedLocalExtensions] containsObject:ext];
    DgTrack *t = [DgTrack new];
    NSUInteger hash = path.hash;
    t.tid = (long long)(hash & 0x7FFFFFFFFFFFFFFF);
    t.name = [fileURL.lastPathComponent stringByDeletingPathExtension];
    t.artists = @[@"本地音乐"];
    t.durationMs = 0; // 本地时长由 AVAudioPlayer 准备后经 PlaybackStore 暴露
    t.coverUrl = @"";
    t.isLocal = YES;
    t.localPath = path;
    t.formatSupported = supported;
    t.badgeText = supported ? @"本地" : @"暂不支持";
    t.raw = @{
        @"id": @(t.tid),
        @"name": t.name,
        @"ar": @[ @{ @"name": @"本地音乐" } ],
        @"al": @{ @"name": @"" },
        @"dt": @(0),
        @"localPath": path,
        @"formatSupported": @(supported),
    };
    return t;
}

static NSString *DgHttpsURL(NSString *u) {
    if (![u isKindOfClass:[NSString class]] || u.length == 0) return @"";
    if ([u hasPrefix:@"http://"]) return [@"https://" stringByAppendingString:[u substringFromIndex:7]];
    return u;
}

+ (instancetype)fromSongDict:(NSDictionary *)d {
    if (![d isKindOfClass:[NSDictionary class]]) return nil;
    DgTrack *t = [DgTrack new];
    t.tid = [d[@"id"] longLongValue];
    // R113：/song/detail 旧结构用 artists/album/duration，v3/playlist 用 ar/al/dt；两套都吃，
    // 修复“封面空白、歌手空白、时长 0:00”的根因（不是列表布局问题）。
    NSString *nm = [d[@"name"] isKindOfClass:[NSString class]] ? d[@"name"] : ([d[@"title"] isKindOfClass:[NSString class]] ? d[@"title"] : @"");
    t.name = nm;
    NSMutableArray *artists = [NSMutableArray array];
    id arRaw = [d[@"ar"] isKindOfClass:[NSArray class]] ? d[@"ar"] : ([d[@"artists"] isKindOfClass:[NSArray class]] ? d[@"artists"] : @[]);
    for (id ar in arRaw) {
        if ([ar isKindOfClass:[NSDictionary class]] && [ar[@"name"] isKindOfClass:[NSString class]]) [artists addObject:ar[@"name"]];
        else if ([ar isKindOfClass:[NSString class]]) [artists addObject:ar];
    }
    t.artists = artists;
    id dtRaw = d[@"dt"] ?: d[@"duration"];
    t.durationMs = [dtRaw respondsToSelector:@selector(longLongValue)] ? [dtRaw longLongValue] : 0;
    NSDictionary *al = [d[@"al"] isKindOfClass:[NSDictionary class]] ? d[@"al"] : ([d[@"album"] isKindOfClass:[NSDictionary class]] ? d[@"album"] : @{});
    NSString *coverUrl = [al[@"picUrl"] isKindOfClass:[NSString class]] ? al[@"picUrl"] : @"";
    if (coverUrl.length == 0) coverUrl = [d[@"coverImgUrl"] isKindOfClass:[NSString class]] ? d[@"coverImgUrl"] : @"";
    if (coverUrl.length == 0) coverUrl = [d[@"picUrl"] isKindOfClass:[NSString class]] ? d[@"picUrl"] : @"";
    t.coverUrl = DgHttpsURL(coverUrl);
    t.raw = d;
    return t;
}
@end

// ---------------------------------------------------------------- DgPlaylist
@implementation DgPlaylist
+ (instancetype)fromDict:(NSDictionary *)d {
    if (![d isKindOfClass:[NSDictionary class]]) return nil;
    DgPlaylist *p = [DgPlaylist new];
    p.pid = [d[@"id"] longLongValue];
    p.name = [d[@"name"] isKindOfClass:[NSString class]] ? d[@"name"] : @"";
    p.trackCount = [d[@"trackCount"] integerValue];
    NSString *cover = [d[@"coverImgUrl"] isKindOfClass:[NSString class]] ? d[@"coverImgUrl"] :
                      ([d[@"picUrl"] isKindOfClass:[NSString class]] ? d[@"picUrl"] : @"");
    p.coverUrl = DgHttpsURL(cover);
    NSDictionary *creator = [d[@"creator"] isKindOfClass:[NSDictionary class]] ? d[@"creator"] : @{};
    long long uid = [creator[@"userId"] longLongValue];
    p.owned = (uid > 0 && uid == [CalenorMusicAuth shared].accountId);
    return p;
}
@end

@implementation DgArtist @end
@implementation DgArtistRef @end

// ---------------------------------------------------------------- DgScreenState（Library.kt:30-47）
@implementation DgScreenState
+ (instancetype)shared { static DgScreenState *s; static dispatch_once_t o; dispatch_once(&o, ^{ s = [DgScreenState new]; }); return s; }
- (instancetype)init {
    if (self = [super init]) {
        _page = DgPageHOME; _settingsTab = 0; _settingsBack = DgPageHOME;
        _coverView = NO; _lastQuery = @""; _trail = [NSMutableArray array];
    }
    return self;
}
- (void)pushTrail { // MusicScreen.kt:160-164
    NSMutableDictionary *snap = [NSMutableDictionary dictionary];
    snap[@"page"] = @(self.page);
    snap[@"opened"] = self.opened ?: (id)[NSNull null];
    snap[@"hasBack"] = @(self.hasBackPage);
    snap[@"backPage"] = @(self.backPage);
    snap[@"artist"] = self.artist ?: (id)[NSNull null];
    snap[@"lastQuery"] = self.lastQuery;
    [self.trail addObject:snap];
    while (self.trail.count > 20) [self.trail removeObjectAtIndex:0];
}
- (NSDictionary *)popTrail {
    NSDictionary *s = self.trail.lastObject;
    if (s) [self.trail removeLastObject];
    return s;
}
@end

// ---------------------------------------------------------------- DgLibrary（Library.kt 桥接）
@interface DgLibrary ()
@property (nonatomic, copy) NSArray<DgPlaylist *> *playlists;
@property (nonatomic) BOOL playlistsLoading;
@property (nonatomic, copy) NSString *statusText;
@property (nonatomic) int64_t statusExpiresNanos;
@property (nonatomic, copy, nullable) NSArray<DgPlaylist *> *recommend;
@property (nonatomic) BOOL recommendLoading;
@property (nonatomic) NSUInteger recommendGeneration;
@property (nonatomic, copy, nullable) NSArray<DgPlaylist *> *charts;
@property (nonatomic) BOOL chartsLoading;
@property (nonatomic, copy, nullable) NSArray<DgTrack *> *searchResults;
@property (nonatomic, copy, nullable) NSArray<NSDictionary *> *searchArtists;
@property (nonatomic, copy, nullable) NSArray<NSDictionary *> *searchPlaylists;
@property (nonatomic) BOOL searching;
@property (nonatomic, copy) NSString *searchError;
@property (nonatomic) int64_t lastLoadAt;
@property (nonatomic) NSInteger searchSerial;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSArray<DgTrack *> *> *tracksCache;
@property (nonatomic, strong) NSMutableSet<NSNumber *> *tracksLoading;
@property (nonatomic, strong) NSMutableSet<NSNumber *> *tracksFailed;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSArray<NSNumber *> *> *progress;
@property (nonatomic) BOOL liking;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *likedState;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *likedCheckAt;
@property (nonatomic, copy, nullable) NSArray<DgPlaylist *> *addTargets;
@property (nonatomic) BOOL addTargetsLoading;
@property (nonatomic) BOOL adding;
@property (nonatomic, strong) NSMutableDictionary<NSString *, DgArtist *> *artists;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSArray<DgPlaylist *> *> *artistAlbumLists;
@property (nonatomic, strong) NSMutableSet<NSString *> *artistLoading;
@property (nonatomic, strong) NSMutableSet<NSString *> *artistFailedIds;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *artistIds;
@property (nonatomic, strong) NSMutableSet<NSString *> *artistResolving;
@end

@implementation DgLibrary
+ (instancetype)shared { static DgLibrary *s; static dispatch_once_t o; dispatch_once(&o, ^{ s = [DgLibrary new]; }); return s; }
- (instancetype)init {
    if (self = [super init]) {
        _playlists = @[]; _statusText = @""; _searchError = @"";
        _tracksCache = [NSMutableDictionary dictionary]; _tracksLoading = [NSMutableSet set];
        _tracksFailed = [NSMutableSet set]; _progress = [NSMutableDictionary dictionary];
        _likedState = [NSMutableDictionary dictionary]; _likedCheckAt = [NSMutableDictionary dictionary];
        _artists = [NSMutableDictionary dictionary]; _artistAlbumLists = [NSMutableDictionary dictionary];
        _artistLoading = [NSMutableSet set]; _artistFailedIds = [NSMutableSet set];
        _artistIds = [NSMutableDictionary dictionary]; _artistResolving = [NSMutableSet set];
    }
    return self;
}
- (NSString *)status { // Library.kt:59-63（期限一起发布）
    if (self.statusExpiresNanos != 0 && DgNowNanos() - self.statusExpiresNanos >= 0) return @"";
    return self.statusText;
}
- (BOOL)stale { return DgNowMillis() - self.lastLoadAt > 5*60000; } // Library.kt:86

- (void)ensureSource {} // 单音源（差异点：多音源切换无后端）
// 【A6/D-NAV】导航桥接助手
- (DgPlaylist *)recentPlaylist {
    DgPlaylist *p = [DgPlaylist new];
    p.pid = DgRecentID; p.name = @"最近播放"; p.owned = YES;
    id v = [[NSUserDefaults standardUserDefaults] objectForKey:@"music_recent_v1"];
    p.trackCount = [v isKindOfClass:[NSArray class]] ? (NSInteger)[v count] : 0;
    return p;
}
- (DgPlaylist *)fmPlaylist {
    DgPlaylist *p = [DgPlaylist new];
    p.pid = DgFMID; p.name = @"私人FM"; p.owned = YES;
    return p;
}
- (DgPlaylist *)roamPlaylist {
    DgPlaylist *p = [DgPlaylist new];
    p.pid = DgRoamID; p.name = @"私人漫游"; p.owned = YES;
    return p;
}
- (DgPlaylist *)localPlaylist {
    DgPlaylist *p = [DgPlaylist new];
    p.pid = DgLocalID; p.name = @"本地音乐"; p.owned = YES;
    p.trackCount = (NSInteger)DgLocalAudioFileURLs().count;
    return p;
}
// showStatus: 沿用既有实现（状态栏常驻至被替换，源码 Library.showStatus 语义；D-NAV 无后端提示同路）

- (void)reloadPlaylists { // Library.kt:101-117
    if (self.playlistsLoading) return;
    self.playlistsLoading = YES;
    self.lastLoadAt = DgNowMillis();
    if (![CalenorMusicAuth shared].hasSession) {
        self.playlists = @[]; self.playlistsLoading = NO; self.statusText = @"";
        return;
    }
    __weak typeof(self) wself = self;
    [[CalenorNemApi shared] userPlaylists:^(id result, NSError *error) {
        typeof(self) self = wself; if (!self) return;
        NSMutableArray *out = [NSMutableArray array];
        if (!error && [result isKindOfClass:[NSArray class]]) {
            for (NSDictionary *d in result) {
                DgPlaylist *p = [DgPlaylist fromDict:d];
                if (p) [out addObject:p];
            }
        }
        self.playlists = out;
        self.playlistsLoading = NO;
        if (!error && [result isKindOfClass:[NSArray class]]) [[DgAccount shared] setAvatarUrlFromPlaylists:result];
        self.statusText = error ? DgI18nText(@"Source unavailable. Please retry.") :
            (out.count == 0 ? @"没有读到歌单（检查网络或登录）" : @"");
        self.statusExpiresNanos = 0;
    }];
}
- (void)loadRecommend { // Library.kt:118-127
    if (self.recommend != nil || self.recommendLoading) return;
    [self refreshRecommend];
}
- (void)refreshRecommend { // R110：可重复刷新（切回主页/换一批）；旧请求仍在飞时丢弃重复触发
    if (self.recommendLoading) return;
    self.recommendLoading = YES;
    DgNotifyUiDirty();
    __weak typeof(self) wself = self;
    [[CalenorNemApi shared] recommendPlaylists:^(id result, NSError *error) {
        typeof(self) self = wself; if (!self) return;
        NSMutableArray *out = [NSMutableArray array];
        if (!error && [result isKindOfClass:[NSArray class]]) {
            for (NSDictionary *d in result) { DgPlaylist *p = [DgPlaylist fromDict:d]; if (p) [out addObject:p]; }
        }
        self.recommend = error ? nil : out;
        self.recommendLoading = NO;
        self.recommendGeneration++;
        // -43 R14：可见前两屏封面在数据到达时即发起请求，打破"暂停期无绘制帧→不 fetch→不唤醒"循环
        // R47：预取系数与封面网格实际绘制一致（0.08f），避免预取 0.1 变体后网格 0.08 仍 miss 再派生一份。
        if (!error) { NSUInteger n = MIN(out.count, 18); for (NSUInteger i = 0; i < n; i++) [DgCovers.shared playlistRounded:out[i] factor:0.08f]; }
        if (error) { self.statusText = DgI18nText(@"Source unavailable. Please retry."); self.statusExpiresNanos = 0; }
        DgNotifyUiDirty();
    }];
}
- (void)loadCharts { // Library.kt:128-137
    if (self.charts != nil || self.chartsLoading) return;
    self.chartsLoading = YES;
    __weak typeof(self) wself = self;
    [[CalenorNemApi shared] topLists:^(id result, NSError *error) {
        typeof(self) self = wself; if (!self) return;
        NSMutableArray *out = [NSMutableArray array];
        if (!error && [result isKindOfClass:[NSArray class]]) {
            for (NSDictionary *d in result) { DgPlaylist *p = [DgPlaylist fromDict:d]; if (p) [out addObject:p]; }
        }
        self.charts = error ? nil : out;
        self.chartsLoading = NO;
        if (!error) { NSUInteger n = MIN(out.count, 12); for (NSUInteger i = 0; i < n; i++) [DgCovers.shared playlistRounded:out[i] factor:0.08f]; }
        if (error) { self.statusText = DgI18nText(@"Source unavailable. Please retry."); self.statusExpiresNanos = 0; }
    }];
}
- (NSArray<DgTrack *> *)tracks:(long long)pid { return self.tracksCache[@(pid)]; }
- (BOOL)loadingTracks:(long long)pid { return [self.tracksLoading containsObject:@(pid)]; }
- (NSArray<NSNumber *> *)trackProgress:(long long)pid { return self.progress[@(pid)]; }

- (void)loadTracks:(long long)pid refresh:(BOOL)refresh { // Library.kt:139-157
    NSNumber *key = @(pid);
    if ((!refresh && self.tracksCache[key] && ![self.tracksFailed containsObject:key]) || [self.tracksLoading containsObject:key]) return;
    [self.tracksFailed removeObject:key];
    [self.tracksLoading addObject:key];
    __weak typeof(self) wself = self;
    void (^done)(NSArray<DgTrack *> *, NSError *) = ^(NSArray<DgTrack *> *list, NSError *error) {
        typeof(self) self = wself; if (!self) return;
        [self.progress removeObjectForKey:key];
        if (list) {
            NSArray *old = self.tracksCache[key];
            self.tracksCache[key] = list;
            if (old) [[DgPlayer shared] growQueueFrom:old to:list]; // replaceTracks（Library.kt:169-173）
        } else if (!self.tracksCache[key]) {
            self.tracksCache[key] = @[];
        }
        [self.tracksLoading removeObject:key];
        if (error) { [self.tracksFailed addObject:key]; self.statusText = DgI18nText(@"Source unavailable. Please retry."); self.statusExpiresNanos = 0; }
        DgNotifyUiDirty();
    };
    if (pid == DgRecentID) { // 【A6】最近播放：读旧工作台同键存储，条目格式 {id,name,ar,al,dt,pt} 与 fromSongDict 兼容
        id v = [[NSUserDefaults standardUserDefaults] objectForKey:@"music_recent_v1"];
        NSMutableArray *out = [NSMutableArray array];
        if ([v isKindOfClass:[NSArray class]])
            for (NSDictionary *d in (NSArray *)v) { DgTrack *t = [DgTrack fromSongDict:d]; if (t) [out addObject:t]; }
        // B8 兜底：旧条目未落盘封面 URL。本轮已加载进 tracksCache / 搜索结果里的同 tid 曲目，
        // 用其 coverUrl 回填，避免旧最近播放封面永久停在 Empty 占位（真正 URL 仍来自音源曲目，不加假占位图）。
        NSMutableDictionary<NSNumber *, NSString *> *coverByTid = [NSMutableDictionary dictionary];
        for (NSArray *arr in self.tracksCache.allValues) {
            for (DgTrack *ct in arr) {
                if (ct.tid > 0 && ct.coverUrl.length) coverByTid[@(ct.tid)] = ct.coverUrl;
            }
        }
        for (DgTrack *ct in self.searchResults) {
            if (ct.tid > 0 && ct.coverUrl.length) coverByTid[@(ct.tid)] = ct.coverUrl;
        }
        for (DgTrack *t in out) {
            if (t.coverUrl.length == 0) {
                NSString *u = coverByTid[@(t.tid)];
                if (u.length) t.coverUrl = u;
            }
        }
        done(out, nil);
        return;
    }
    if (pid == DgLocalID) { // 【B19】本地音乐：沙盒 Documents/音乐导入，不请求网络音源
        NSMutableArray<DgTrack *> *out = [NSMutableArray array];
        for (NSURL *url in DgLocalAudioFileURLs()) {
            DgTrack *t = [DgTrack localTrackWithFileURL:url];
            if (t) [out addObject:t];
        }
        done(out, nil);
        return;
    }
    if (pid == DgRoamID) { // 【A6】私人漫游：拍平歌曲字典数组
        // R32：持续供曲队列 active 时，直接用引擎当前队列展示（只追加、索引以引擎为准）；
        // 否则保留旧的 privateRoam 一次性拉取。
        CalenorRoamQueue *roam = [CalenorRoamQueue shared];
        if (roam.active) {
            NSArray<NSDictionary *> *raw = [[CalenorPlayerEngine shared] currentQueue];
            NSMutableArray<DgTrack *> *out = [NSMutableArray array];
            for (NSDictionary *d in raw) { DgTrack *t = [DgTrack fromSongDict:d]; if (t) [out addObject:t]; }
            done(out, nil);
            return;
        }
        [[CalenorNemApi shared] privateRoam:^(id result, NSError *error) {
            NSMutableArray *out = [NSMutableArray array];
            if (!error && [result isKindOfClass:[NSArray class]])
                for (NSDictionary *d in result) { DgTrack *t = [DgTrack fromSongDict:d]; if (t) [out addObject:t]; }
            done(error ? nil : out, error);
        }];
        return;
    }
    if (pid == DgFMID) {
        [[CalenorNemApi shared] personalFM:^(id result, NSError *error) {
            NSMutableArray *out = [NSMutableArray array];
            if (!error && [result isKindOfClass:[NSArray class]])
                for (NSDictionary *d in result) { DgTrack *t = [DgTrack fromSongDict:d]; if (t) [out addObject:t]; }
            done(error ? nil : out, error);
        }];
        return;
    }
    // P0-2：详情接口 tracks 只给首屏子集（约 10 条），全量列表/播放队列必须走分页续载；
    // 全量端点异常时才回退详情首屏（保留旧行为，不静默伪装成全量）。
    [[CalenorNemApi shared] playlistAllTracks:pid completion:^(id result, NSError *error) {
        if (error || ![result isKindOfClass:[NSArray class]]) {
            [[CalenorNemApi shared] playlistDetail:pid completion:^(id r2, NSError *e2) {
                if (e2 || ![r2 isKindOfClass:[NSDictionary class]]) { done(nil, e2 ?: error); return; }
                NSArray *fall = [r2[@"tracks"] isKindOfClass:[NSArray class]] ? r2[@"tracks"] : @[];
                NSMutableArray *out = [NSMutableArray array];
                for (NSDictionary *d in fall) { DgTrack *t = [DgTrack fromSongDict:d]; if (t) [out addObject:t]; }
                [CalenorNemApi playlistAuditNote:[NSString stringWithFormat:@"dango pid=%lld ③fetched=0 ④data=%ld fallback=detailTracks",
                    pid, (long)out.count]];
                done(out, nil);
            }];
            return;
        }
        NSMutableArray *out = [NSMutableArray array];
        for (NSDictionary *d in result) { DgTrack *t = [DgTrack fromSongDict:d]; if (t) [out addObject:t]; }
        [CalenorNemApi playlistAuditNote:[NSString stringWithFormat:@"dango pid=%lld ③fetched=%ld ④data=%ld",
            pid, (long)[result count], (long)out.count]];
        done(out, nil);
    }];
}
- (void)invalidateTracks:(NSArray<NSNumber *> *)ids { // Library.kt:162-166
    NSNumber *opened = [DgScreenState shared].opened ? @([DgScreenState shared].opened.pid) : nil;
    for (NSNumber *pid in ids) if (![pid isEqual:opened]) [self.tracksCache removeObjectForKey:pid];
    if (opened && [ids containsObject:opened]) [self loadTracks:opened.longLongValue refresh:YES];
}
- (void)search:(NSString *)q { // Library.kt:178-200；聚合搜索：歌曲/歌手/歌单三路并发，serial 丢弃过期回调
    NSInteger serial = ++self.searchSerial;
    self.searching = YES;
    self.searchResults = nil;
    self.searchArtists = nil;
    self.searchPlaylists = nil;
    self.searchError = @"";
    __weak typeof(self) wself = self;
    __block NSInteger pending = 3;
    __block BOOL anySuccess = NO;
    __block BOOL songFailed = NO;
    void (^finishPart)(void) = ^{
        typeof(self) self = wself; if (!self) return;
        if (serial != self.searchSerial) return;
        if (pending > 0) pending--;
        if (pending > 0) return;
        self.searching = NO;
        BOOL hasAny = self.searchResults.count > 0 || self.searchArtists.count > 0 || self.searchPlaylists.count > 0;
        self.searchError = (!anySuccess || (songFailed && !hasAny)) ? DgI18nText(@"Source unavailable. Please retry.") : @"";
    };
    [[CalenorNemApi shared] searchSongs:q page:0 completion:^(id result, NSError *error) {
        typeof(self) self = wself; if (!self || serial != self.searchSerial) return;
        NSMutableArray<DgTrack *> *out = [NSMutableArray array];
        NSArray *songs = nil;
        // R34：searchSongs 已在 keyPath=songs 解开并回调 NSArray；旧代码只认 NSDictionary → 搜索结果永远为空。
        if ([result isKindOfClass:[NSArray class]]) songs = (NSArray *)result;
        else if ([result isKindOfClass:[NSDictionary class]]) songs = [result[@"songs"] isKindOfClass:[NSArray class]] ? result[@"songs"] : nil;
        if (!error && songs) for (NSDictionary *d in songs) { DgTrack *t = [DgTrack fromSongDict:d]; if (t) [out addObject:t]; }
        self.searchResults = error ? @[] : out;
        if (error) songFailed = YES; else anySuccess = YES;
        finishPart();
        DgNotifyUiDirty();
    }];
    [[CalenorNemApi shared] searchArtists:q page:0 completion:^(id result, NSError *error) {
        typeof(self) self = wself; if (!self || serial != self.searchSerial) return;
        NSArray *raw = nil;
        if ([result isKindOfClass:[NSArray class]]) raw = (NSArray *)result;
        else if ([result isKindOfClass:[NSDictionary class]]) {
            id v = ((NSDictionary *)result)[@"artists"];
            if ([v isKindOfClass:[NSArray class]]) raw = (NSArray *)v;
        }
        NSMutableArray<NSDictionary *> *out = [NSMutableArray array];
        if (!error && raw) {
            for (id item in raw) {
                if ([item isKindOfClass:[NSDictionary class]]) [out addObject:(NSDictionary *)item];
            }
        }
        self.searchArtists = error ? @[] : out;
        if (!error) anySuccess = YES;
        finishPart();
        DgNotifyUiDirty();
    }];
    [[CalenorNemApi shared] searchPlaylists:q page:0 completion:^(id result, NSError *error) {
        typeof(self) self = wself; if (!self || serial != self.searchSerial) return;
        NSArray *raw = nil;
        if ([result isKindOfClass:[NSArray class]]) raw = (NSArray *)result;
        else if ([result isKindOfClass:[NSDictionary class]]) {
            id v = ((NSDictionary *)result)[@"playlists"];
            if ([v isKindOfClass:[NSArray class]]) raw = (NSArray *)v;
        }
        NSMutableArray<NSDictionary *> *out = [NSMutableArray array];
        if (!error && raw) {
            for (id item in raw) {
                if ([item isKindOfClass:[NSDictionary class]]) [out addObject:(NSDictionary *)item];
            }
        }
        self.searchPlaylists = error ? @[] : out;
        if (!error) anySuccess = YES;
        finishPart();
        DgNotifyUiDirty();
    }];
}
- (void)softRefresh { // Library.kt:201-213
    self.lastLoadAt = DgNowMillis();
    [self reloadPlaylists];
    NSArray *ids = self.tracksCache.allKeys;
    for (NSNumber *pid in ids) [self loadTracks:pid.longLongValue refresh:YES];
}
- (void)refreshAll { // Library.kt:214-226
    self.searchSerial++;
    self.playlists = @[]; self.playlistsLoading = NO;
    [self.tracksCache removeAllObjects]; [self.tracksLoading removeAllObjects]; [self.tracksFailed removeAllObjects]; [self.progress removeAllObjects];
    self.recommend = nil; self.recommendLoading = NO;
    self.charts = nil; self.chartsLoading = NO;
    self.searchResults = nil; self.searchArtists = nil; self.searchPlaylists = nil;
    self.searching = NO; self.searchError = @"";
    self.statusText = @""; self.statusExpiresNanos = 0;
    [[DgCovers shared] clearImageCache]; // -43 R14：刷新失效旧封面，防止同 pid 复用
    [self reloadPlaylists];
    [self loadRecommend];
    if ([DgScreenState shared].page == DgPageCHARTS) [self loadCharts];
}
- (void)showStatus:(NSString *)message { self.statusText = message; self.statusExpiresNanos = 0; }
- (void)showTemporaryStatus:(NSString *)message durationMs:(int64_t)ms { // Library.kt:230-232
    self.statusText = message;
    self.statusExpiresNanos = DgNowNanos() + MIN((int64_t)60000, MAX((int64_t)0, ms)) * 1000000;
}
- (BOOL)isLiked:(DgTrack *)t { return [self.likedState[t.key] boolValue]; } // Library.kt:242
- (void)ensureLiked:(DgTrack *)t { // Library.kt:244-251（30 秒去重）
    int64_t now = DgNowMillis();
    NSNumber *at = self.likedCheckAt[t.key];
    if (at && now - at.longLongValue < 30000) return;
    self.likedCheckAt[t.key] = @(now);
    if (![CalenorMusicAuth shared].hasSession) return;
    __weak typeof(self) wself = self;
    [[CalenorNemApi shared] likedSongIds:^(id result, NSError *error) {
        typeof(self) self = wself; if (!self || error) return;
        NSArray *ids = [result isKindOfClass:[NSArray class]] ? result : nil;
        if (!ids) return;
        // R27 J4 根因①：这里原来无条件 `self.likedState[t.key] = @(found)`。
        // toggleLike: 是「先切界面、失败切回」的乐观更新；只要点赞请求还在飞（self.liking == YES），
        // 这份服务端快照读的就是**点赞之前**的旧状态，回调一到就把刚写进去的红心覆盖回空心 ——
        // 用户看到的正是「点赞动画播完最后没变成红心」。
        // 修法：点赞在途时不让旧快照覆盖乐观态；等 toggleLike 的成功/回滚回调自己落最终态。
        if (self.liking) return;
        BOOL found = NO;
        for (id v in ids) if ([v longLongValue] == t.tid) { found = YES; break; }
        self.likedState[t.key] = @(found);
    }];
}
- (void)toggleLike:(DgTrack *)t { // Library.kt:254-274（先切界面，失败切回）
    if (self.liking || ![CalenorMusicAuth shared].hasSession) return;
    self.liking = YES;
    BOOL like = ![self isLiked:t];
    self.likedState[t.key] = @(like);
    self.likedCheckAt[t.key] = @(DgNowMillis());
    __weak typeof(self) wself = self;
    [[CalenorNemApi shared] likeSong:t.tid like:like completion:^(id result, NSError *error) {
        typeof(self) self = wself; if (!self) return;
        if (error) {
            self.likedState[t.key] = @(!like);
            self.statusText = like ? @"Could not add to Liked songs. Please retry." : @"Could not remove from Liked songs. Please retry.";
            self.statusExpiresNanos = 0;
        } else {
            NSMutableArray *owned = [NSMutableArray array];
            for (DgPlaylist *p in self.playlists) if (p.owned) [owned addObject:@(p.pid)];
            [self invalidateTracks:owned];
        }
        self.liking = NO;
        // R27 J4 根因②：原来点赞成功/回滚后没有任何通知，黑胶页没有底栏那种逐帧重绘循环，
        // 状态被回写后没有重绘触发，最终态永远写不回按钮。这里补一条广播，
        // 订阅方（黑胶页点赞键 / 底栏红心）收到后按 isLiked: 重画一次即可。
        [[NSNotificationCenter defaultCenter] postNotificationName:@"CalenorLikedStateDidChange"
                                                            object:nil
                                                          userInfo:@{ @"key": t.key ?: @"" }];
    }];
}
- (void)loadAddTargets { // Library.kt:288-303
    if (self.addTargetsLoading) return;
    self.addTargetsLoading = YES;
    __weak typeof(self) wself = self;
    [[CalenorNemApi shared] userPlaylists:^(id result, NSError *error) {
        typeof(self) self = wself; if (!self) return;
        NSMutableArray *out = [NSMutableArray array];
        if (!error && [result isKindOfClass:[NSArray class]]) {
            for (NSDictionary *d in result) {
                DgPlaylist *p = [DgPlaylist fromDict:d];
                if (p && p.owned) [out addObject:p];
            }
        }
        self.addTargets = out;
        if (error && !self.addTargets) self.addTargets = @[];
        // R27 B7：原来这里复用了播放音源的报错文案「音乐来源暂时不可用」，但这条路径是「拉自建歌单列表」，
        // 与音源无关 —— 用户看到红字却不知道是哪一步失败。改用歌单/登录语义（lang 表已有现成条目）。
        if (error) {
            NSString *msg = (error.code == CalenorNemApiErrorNotLoggedIn)
                ? DgI18nText(@"Log in to NetEase Cloud Music first.")
                : DgI18nText(@"No playlists found (check your connection or login)");
            [self showTemporaryStatus:msg durationMs:4000];
            NSLog(@"[CalenorB7] loadAddTargets failed code=%ld msg=%@", (long)error.code, error.localizedDescription);
        }
        self.addTargetsLoading = NO;
    }];
}
- (void)addToPlaylist:(DgPlaylist *)p track:(DgTrack *)t { // Library.kt:306-320
    [self addToPlaylist:p track:t completion:nil];
}

// R26 C7 定稿：真写网易云账号。链路：CalenorNemApi addSongToPlaylist:pid songId: → POST /playlist/tracks
// （op=add, needLogin:YES，见 CalenorNemApi.m:369-380）。未登录直接失败回调，不静默。
- (void)addToPlaylist:(DgPlaylist *)p track:(DgTrack *)t completion:(void (^)(BOOL ok))completion {
    if (p == nil || t == nil || p.pid <= 0 || t.tid <= 0) { if (completion) completion(NO); return; }
    if (![CalenorMusicAuth shared].hasSession) {
        [self showTemporaryStatus:DgI18nText(@"Log in to NetEase Cloud Music first.") durationMs:3200];
        if (completion) completion(NO);
        return;
    }
    // R27 J3：原来这里是 `if (self.adding) { completion(NO); return; }` —— 上一次收藏还在飞时，
    // 第二次点击会被直接判成失败并弹「音乐来源暂时不可用」，用户看到的就是「收藏失败」。
    // 改成：上一次还在飞时明确提示「正在处理」，而不是含糊的失败；真正的失败才报失败。
    if (self.adding) {
        [self showTemporaryStatus:@"上一次收藏还在处理中，请稍候" durationMs:2200];
        if (completion) completion(NO);
        return;
    }
    self.adding = YES;
    __weak typeof(self) wself = self;
    [[CalenorNemApi shared] addSongToPlaylist:p.pid songId:t.tid completion:^(id result, NSError *error) {
        typeof(self) self = wself;
        BOOL ok = (error == nil);
        if (self) {
            // R27 J3：失败文案按错误码分档，不再一律「音乐来源暂时不可用」（那会让用户无法判断到底哪一步失败）。
            // 错误码定义见 CalenorNemApi.h:10-15。
            if (error) {
                NSString *msg;
                if (error.code == CalenorNemApiErrorNotLoggedIn) {
                    msg = DgI18nText(@"Log in to NetEase Cloud Music first.");
                } else if (error.code == CalenorNemApiErrorNetwork) {
                    msg = DgI18nText(@"NetEase Cloud Music did not respond. Please retry.");
                } else if (error.code == CalenorNemApiErrorInFlight) {
                    msg = @"上一次收藏还在处理中，请稍候";
                } else if (error.code == CalenorNemApiErrorCryptoUnavailable) {
                    msg = @"签名模块自检未通过，无法收藏";
                } else {
                    msg = DgI18nText(@"NetEase Cloud Music could not add the song. Please retry.");
                }
                [self showTemporaryStatus:msg durationMs:3600];
                NSLog(@"[CalenorJ3] addToPlaylist failed pid=%lld tid=%lld code=%ld msg=%@",
                      (long long)p.pid, (long long)t.tid, (long)error.code, error.localizedDescription);
            } else {
                [self showTemporaryStatus:DgI18nFormat(@"Added to %s", p.name) durationMs:3000];
                [self invalidateTracks:@[@(p.pid)]];
            }
            self.adding = NO; // R27 J3：任何路径都必须释放锁（含 CalenorNemApiErrorInFlight 这条新增回调）
        }
        if (completion) completion(ok); // 服务端真写成功才回调 YES
    }];
}
// 歌手（Library.kt:322-384 桥接；后端 NemApi searchArtists/artistSongs）
- (DgArtist *)artist:(NSString *)aid { return self.artists[aid]; }
- (NSArray<DgPlaylist *> *)artistAlbums:(NSString *)aid { return self.artistAlbumLists[aid]; }
- (BOOL)artistFailed:(NSString *)aid { return [self.artistFailedIds containsObject:aid]; }
- (void)loadArtist:(NSString *)aid {
    if (self.artists[aid] || [self.artistFailedIds containsObject:aid] || [self.artistLoading containsObject:aid]) return;
    [self.artistLoading addObject:aid];
    __weak typeof(self) wself = self;
    [[CalenorNemApi shared] artistSongs:aid.longLongValue limit:50 offset:0 completion:^(id result, NSError *error) {
        typeof(self) self = wself; if (!self) return;
        [self.artistLoading removeObject:aid];
        if (error || ![result isKindOfClass:[NSArray class]]) { [self.artistFailedIds addObject:aid]; DgNotifyUiDirty(); return; }
        DgArtist *a = [DgArtist new];
        a.aid = aid; a.hotSongs = @[];
        NSMutableArray *songs = [NSMutableArray array];
        for (NSDictionary *d in (NSArray *)result) { DgTrack *t = [DgTrack fromSongDict:d]; if (t) [songs addObject:t]; }
        a.hotSongs = songs;
        a.songCount = songs.count;
        self.artists[aid] = a;
        self.artistAlbumLists[aid] = @[]; // 专辑列表接口未接入（差异点登记）
        DgNotifyUiDirty();
    }];
}
- (NSString *)artistIdFor:(NSString *)name {
    NSString *cached = self.artistIds[name];
    if (cached) return cached;
    if ([self.artistResolving containsObject:name]) return nil;
    [self.artistResolving addObject:name];
    __weak typeof(self) wself = self;
    [[CalenorNemApi shared] searchArtists:name page:0 completion:^(id result, NSError *error) {
        typeof(self) self = wself; if (!self) return;
        [self.artistResolving removeObject:name];
        NSString *found = @"";
        if (!error && [result isKindOfClass:[NSArray class]]) {
            for (NSDictionary *d in (NSArray *)result) {
                if ([d isKindOfClass:[NSDictionary class]] && [d[@"name"] isKindOfClass:[NSString class]] &&
                    [d[@"name"] isEqualToString:name]) { found = [NSString stringWithFormat:@"%lld", [d[@"id"] longLongValue]]; break; }
            }
        }
        self.artistIds[name] = found;
        DgNotifyUiDirty();
    }];
    return nil;
}
- (void)retryArtist:(NSString *)name id:(NSString *)aid {
    if (!aid.length) [self.artistIds removeObjectForKey:name];
    else [self.artistFailedIds removeObject:aid];
}
@end

// ---------------------------------------------------------------- DgPlayer（MusicPlayer.kt 桥接）
@interface DgPlayer ()
@property (nonatomic, copy) NSArray<DgTrack *> *queueMirror;
@property (nonatomic) BOOL radioActive;
@property (nonatomic) int64_t skipNoticeAt;
@end

@implementation DgPlayer
+ (instancetype)shared { static DgPlayer *s; static dispatch_once_t o; dispatch_once(&o, ^{ s = [DgPlayer new]; }); return s; }
- (instancetype)init {
    if (self = [super init]) {
        _queueMirror = @[];
        _shuffle = [[CalenorConfig shared] boolForKey:@"dango_shuffle" default:NO];
        _repeatOne = [[CalenorConfig shared] boolForKey:@"dango_repeat_one" default:NO];
    }
    return self;
}
- (void)setShuffle:(BOOL)shuffle { _shuffle = shuffle; [[CalenorConfig shared] setBool:shuffle forKey:@"dango_shuffle"]; }
- (void)setRepeatOne:(BOOL)repeatOne { _repeatOne = repeatOne; [[CalenorConfig shared] setBool:repeatOne forKey:@"dango_repeat_one"]; }
- (DgTrack *)current {
    CalenorPlaybackStore *s = [CalenorPlaybackStore shared];
    NSInteger i = s.trackIndex;
    if (i < 0 || i >= (NSInteger)self.queueMirror.count) return nil;
    DgTrack *t = self.queueMirror[i];
    [self recordRecentIfNeeded:t]; // 【A6】与旧工作台共享最近播放存储
    return t;
}
// 【A6】最近播放记录：格式/去重/上限 50 与 CalenorMusicWorkbench recordRecent 完全一致（同键 music_recent_v1）
- (void)recordRecentIfNeeded:(DgTrack *)t {
    static long long sLastRecentTid = 0;
    if (!t || t.tid <= 0 || t.tid == sLastRecentTid) return;
    if (t.isLocal) return; // B19：本地曲目不写入网络最近播放；recent 条目需保留 localPath 才能本地重播
    if (self.state != DgStatePLAYING) return; // 旧语义：仅播放中记录
    sLastRecentTid = t.tid;
    // B8：落盘最近播放条目时保留封面 URL（al.picUrl + 顶层 coverImgUrl）；
    // 根因：旧实现只存 al.name、丢弃 picUrl，重建 recent DgTrack 时 coverUrl 恒空 → 缓存判定 Empty、不发起下载。
    NSString *coverUrl = t.coverUrl ?: @"";
    NSDictionary *item = @{@"id": @(t.tid), @"name": t.name ?: @"",
                           @"ar": @[@{@"name": t.artists.firstObject ?: @""}],
                           @"al": @{@"name": @"", @"picUrl": coverUrl},
                           @"coverImgUrl": coverUrl,
                           @"dt": @(t.durationMs),
                           @"pt": @([[NSDate date] timeIntervalSince1970])};
    id v = [[NSUserDefaults standardUserDefaults] objectForKey:@"music_recent_v1"];
    NSMutableArray *arr = [v isKindOfClass:[NSArray class]] ? [v mutableCopy] : [NSMutableArray array];
    [arr filterUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSDictionary *x, NSDictionary *b) {
        return [x isKindOfClass:[NSDictionary class]] && [x[@"id"] longLongValue] != t.tid;
    }]];
    [arr insertObject:item atIndex:0];
    if (arr.count > 50) [arr removeObjectsInRange:NSMakeRange(50, arr.count - 50)];
    [[NSUserDefaults standardUserDefaults] setObject:arr forKey:@"music_recent_v1"];
}
- (DgTrack *)shownTrack { return self.current; } // external 恒 NO（MusicPlayer.kt:129）
- (BOOL)external { return NO; }
- (DgPlayState)state {
    switch ([CalenorPlaybackStore shared].state) {
        case CalenorPlaybackStateIdle: return DgStateSTOPPED;
        case CalenorPlaybackStateLoading: return DgStateLOADING;
        case CalenorPlaybackStatePlaying: return DgStatePLAYING;
        case CalenorPlaybackStatePaused: return DgStatePAUSED;
        case CalenorPlaybackStateFailed: return DgStateERROR;
    }
    return DgStateSTOPPED;
}
- (DgPlayState)shownState { return self.state; }
- (int64_t)positionMs { return (int64_t)([[CalenorPlayerEngine shared] currentPlaybackTime] * 1000); }
- (int64_t)shownPositionMs { return self.positionMs; }
- (int64_t)durationMs {
    NSTimeInterval d = [CalenorPlaybackStore shared].duration;
    if (d > 0) return (int64_t)(d*1000);
    DgTrack *t = self.current;
    return t ? t.durationMs : 0;
}
- (int64_t)shownDurationMs { return self.durationMs; }
- (NSString *)message {
    CalenorPlaybackStore *s = [CalenorPlaybackStore shared];
    return s.state == CalenorPlaybackStateFailed ? (s.lastError ?: @"") : @"";
}
- (NSArray<DgTrack *> *)queue { return self.queueMirror; }
- (int64_t)blockedNotice { return 0; } // 无一起听后端
- (int64_t)skipNotice { return self.skipNoticeAt; }
- (CGFloat)volume { return [CalenorPlayerEngine shared].musicVolume; } // R107：引擎目标值主线程同步更新，UI 当帧跟手
- (void)setVolume:(CGFloat)v { [CalenorPlayerEngine shared].musicVolume = MIN(1, MAX(0, v)); } // 离散提交（设置页等）：实时落盘
- (void)setVolumeLive:(CGFloat)v {
    v = MIN(1, MAX(0, v));
    [[CalenorPlayerEngine shared] applyMusicVolumeLiveThrottled:v force:NO];
}
- (void)persistVolume {
    // R107：抬手强制把最终值写入播放器并落盘（引擎内部串行队列保序，最终值一定最后写）
    [[CalenorPlayerEngine shared] persistMusicVolume];
}

- (void)playQueue:(NSArray<DgTrack *> *)tracks startIndex:(NSInteger)index radio:(BOOL)radio { // MusicPlayer.kt:153
    if (!tracks.count) return;
    self.queueMirror = tracks;
    self.radioActive = radio;
    NSMutableArray *raw = [NSMutableArray array];
    for (DgTrack *t in tracks) [raw addObject:t.raw ?: @{}];
    NSString *title = [DgScreenState shared].opened.name ?: DgI18nText(@"Now Playing");
    [[CalenorPlayerEngine shared] playQueue:raw startIndex:MIN(MAX(0,index), (NSInteger)tracks.count-1) queueTitle:title];
}
- (void)playIndex:(NSInteger)i { // MusicPlayer.kt:171
    if (i < 0 || i >= (NSInteger)self.queueMirror.count) return;
    NSMutableArray *raw = [NSMutableArray array];
    for (DgTrack *t in self.queueMirror) [raw addObject:t.raw ?: @{}];
    [[CalenorPlayerEngine shared] playQueue:raw startIndex:i queueTitle:[CalenorPlaybackStore shared].queueTitle];
}
- (void)togglePause { [[CalenorPlayerEngine shared] togglePlayPause]; }
- (void)next { // MusicPlayer.kt:299（模式分支在桥接层；引擎原生仅列表循环 → 差异点登记）
    if (!self.queueMirror.count) return;
    if (self.repeatOne) { [[CalenorPlayerEngine shared] replayCurrentTrack]; return; }
    if (self.shuffle) { [self playIndex:arc4random_uniform((uint32_t)self.queueMirror.count)]; return; }
    [[CalenorPlayerEngine shared] next];
}
- (void)prev { // MusicPlayer.kt:314
    if (!self.queueMirror.count) return;
    if (self.shuffle) { [self playIndex:arc4random_uniform((uint32_t)self.queueMirror.count)]; return; }
    [[CalenorPlayerEngine shared] previous];
}
- (void)seek:(int64_t)ms { [[CalenorPlayerEngine shared] seekTo:ms/1000.0]; }
- (void)growQueueFrom:(NSArray<DgTrack *> *)from to:(NSArray<DgTrack *> *)to { // MusicPlayer.kt:221（UI 镜像更新；引擎队列热替换受限 → 差异点）
    if (self.queueMirror.count == from.count) {
        BOOL same = YES;
        for (NSUInteger i = 0; i < from.count; i++) if (![self.queueMirror[i].key isEqualToString:from[i].key]) { same = NO; break; }
        if (same) self.queueMirror = to;
    }
}
- (NSString *)cyclePlayMode { // NeteaseMusicModule.kt:195-206（逐分支照搬）
    NSString *next;
    if (self.shuffle) next = @"Play in order";
    else if (self.repeatOne) next = @"Shuffle";
    else next = @"Repeat one";
    self.shuffle = [next isEqualToString:@"Shuffle"];
    self.repeatOne = [next isEqualToString:@"Repeat one"];
    return next;
}
@end

// ---------------------------------------------------------------- DgAccount
@implementation DgAccount
+ (instancetype)shared { static DgAccount *s; static dispatch_once_t o; dispatch_once(&o, ^{ s = [DgAccount new]; }); return s; }
- (BOOL)loggedIn { return [CalenorMusicAuth shared].hasSession; }
- (NSString *)nickname { return [CalenorMusicAuth shared].nickname ?: @""; }
- (NSString *)userId { return [NSString stringWithFormat:@"%lld", [CalenorMusicAuth shared].accountId]; }
- (NSString *)avatarUrl { return objc_getAssociatedObject(self, @selector(avatarUrl)) ?: @""; }
- (void)setAvatarUrlFromPlaylists:(NSArray *)list {
    long long uid = [CalenorMusicAuth shared].accountId;
    for (NSDictionary *d in list) {
        if (![d isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *creator = [d[@"creator"] isKindOfClass:[NSDictionary class]] ? d[@"creator"] : @{};
        if ([creator[@"userId"] longLongValue] == uid && [creator[@"avatarUrl"] isKindOfClass:[NSString class]]) {
            objc_setAssociatedObject(self, @selector(avatarUrl), creator[@"avatarUrl"], OBJC_ASSOCIATION_COPY_NONATOMIC);
            return;
        }
    }
}
- (void)logout { [[CalenorMusicAuth shared] logout]; }
- (void)refreshProfile { [[CalenorMusicAuth shared] refreshAccountInfo:^(BOOL ok) {}]; }
- (void)openLoginFromView:(UIView *)view {
    [[CalenorMusicAuth shared] presentLoginOnWindow:view.window completion:^(BOOL success) {
        if (!success) return;
        // R34：登录后先刷新账号信息（accountId 等），再刷新歌单/喜欢。
        [[CalenorMusicAuth shared] refreshAccountInfo:^(BOOL ok) { (void)ok; [[DgLibrary shared] refreshAll]; }];
    }];
}
@end

// ---------------------------------------------------------------- DgCovers（CoverCache.kt 桥接）
@interface DgCovers ()
@property (nonatomic, strong) NSCache *cache;       // key → UIImage（圆角成品）
@property (nonatomic, strong) NSMutableSet<NSString *> *requested;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *failedAt;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *coverState;
@property (atomic, copy) NSDictionary<NSString *, NSNumber *> *stateSnapshot; // -43 R16：主线程只读快照；R107 改 atomic，跨线程读写安全
@property (nonatomic, strong) NSMutableSet<NSString *> *retriedKeys;
@property (nonatomic, strong) dispatch_queue_t stateQueue;
// -37 J10：master 裸图层（CoverCache.sources 口径）+ 同身份变体登记 + plain 级 fetch 去重
@property (nonatomic, strong) NSCache *sources;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSMutableArray<NSDictionary *> *> *pending;
@property (nonatomic, strong) NSMutableSet<NSString *> *fetchingPlain;
@property (nonatomic, strong) NSLock *stateLock; // R20-P4：共享状态容器短临界区锁（替代主线程 dispatch_sync 排队）
@end

// R107：封面就绪通知合并（16ms 内的多次变更只发一次），避免 30 张封面到达触发 30 次整页重绘。
static void DgCoversNotifyChange(void) {
    static _Atomic int pending = 0;
    if (atomic_exchange(&pending, 1)) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(16 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        atomic_store(&pending, 0);
        [[NSNotificationCenter defaultCenter] postNotificationName:@"CalenorDangoCoverCacheDidChange" object:nil];
    });
}

@implementation DgCovers {
    _Atomic uint32_t _cacheGeneration;
    _Atomic NSUInteger _fetchAttempt;
    _Atomic NSUInteger _fetchOK;
    _Atomic NSUInteger _fetchFail;
    _Atomic NSUInteger _decodeOK;
    _Atomic NSUInteger _decodeFail;
    _Atomic NSUInteger _cacheHit;
    _Atomic NSUInteger _cacheMiss;
    _Atomic NSUInteger _retryCount;
    _Atomic NSUInteger _sourceHit; // -37 J10：master 复用计数
    _Atomic NSUInteger _variantReady; // -43 R14：变体封面就绪计数（idle 签名/心跳取证）
    _Atomic NSUInteger _deriveMainCount; // -43 R16：主线程派生次数取证
    _Atomic NSUInteger _deriveMainUs;    // -43 R16：主线程派生累计微秒取证
}

+ (instancetype)shared { static DgCovers *s; static dispatch_once_t o; dispatch_once(&o, ^{ s = [DgCovers new]; }); return s; }
- (instancetype)init {
    if (self = [super init]) {
        // R47：按像素字节计成本并设总量上限，防止 200 成品 + 400 master 在内存压力下顶到 200MB+，
        // 触发 CA 回收 backing store → 滚动帧重新 bzero 全屏位图（bzero/CGBitmapFillBytes 停顿来源之一）。
        _cache = [NSCache new]; _cache.countLimit = 200; _cache.totalCostLimit = 24 * 1024 * 1024;
        _requested = [NSMutableSet set];
        _failedAt = [NSMutableDictionary dictionary];
        _coverState = [NSMutableDictionary dictionary];
        _retriedKeys = [NSMutableSet set];
        _stateQueue = dispatch_queue_create("com.yxtools.cover-state", DISPATCH_QUEUE_SERIAL);
        _sources = [NSCache new]; _sources.countLimit = 400; _sources.totalCostLimit = 32 * 1024 * 1024; // -37 J10（源码 MAX_SOURCES=400）；R47 加字节上限
        _pending = [NSMutableDictionary dictionary];
        _fetchingPlain = [NSMutableSet set];
        _stateLock = [NSLock new];
    }
    return self;
}
- (void)upload {} // GL 贴图上传在 iOS 无对应（图片直接可画）；保留调用点时序

- (NSUInteger)fetchAttempt { return atomic_load(&_fetchAttempt); }
- (NSUInteger)fetchOK { return atomic_load(&_fetchOK); }
- (NSUInteger)fetchFail { return atomic_load(&_fetchFail); }
- (NSUInteger)decodeOK { return atomic_load(&_decodeOK); }
- (NSUInteger)decodeFail { return atomic_load(&_decodeFail); }
- (NSUInteger)cacheHit { return atomic_load(&_cacheHit); }
- (NSUInteger)cacheMiss { return atomic_load(&_cacheMiss); }
- (NSUInteger)retryCount { return atomic_load(&_retryCount); }
- (NSUInteger)sourceHit { return atomic_load(&_sourceHit); } // -37 J10
- (NSUInteger)variantReadyCount { return atomic_load(&_variantReady); }
- (NSUInteger)coverDeriveMainCount { return atomic_load(&g_deriveMainCount); }
- (NSUInteger)coverDeriveMainUs { return atomic_load(&g_deriveMainUs); }
- (NSUInteger)coverDecodeCount { return atomic_load(&_decodeOK) + atomic_load(&_decodeFail); }
- (void)publishStateSnapshot {
    // 崩溃日志（iPad13,8 / iOS 26.5.2）：com.yxtools.cover-state 队列在 __NSFrozenDictionaryM dealloc
    // 触发 malloc "pointer being freed was not allocated"。根因：本方法在 stateQueue 上拷贝
    // self.coverState 时未持 stateLock，而主线程 cachedOrFetch: 在 stateLock 下并发写同一 NSMutableDictionary；
    // 拷出损坏的不可变字典 → 释放时崩。这里与所有写路径共用同一把锁取快照，再原子发布。
    [self.stateLock lock];
    NSDictionary *snap = [self.coverState copy];
    [self.stateLock unlock];
    self.stateSnapshot = snap;
}
// -43 R14：刷新库时清空成品圆角图与 master 裸图层，避免同 pid 旧封面按 p|pid|factor 复用；封面状态随加载重建
- (void)clearImageCache {
    atomic_fetch_add(&_cacheGeneration, 1); // 让清缓存前发出的网络/解码回调全部失效
    [self.cache removeAllObjects];
    [self.sources removeAllObjects];
    dispatch_async(self.stateQueue, ^{
        [self.stateLock lock];
        [self.pending removeAllObjects];
        [self.fetchingPlain removeAllObjects];
        [self.coverState removeAllObjects];
        [self.requested removeAllObjects];
        [self.failedAt removeAllObjects];
        [self.retriedKeys removeAllObjects];
        [self.stateLock unlock];
        [self publishStateSnapshot];
    });
}

- (DgCoverState)stateForKey:(NSString *)key {
    if (![key isKindOfClass:[NSString class]] || key.length == 0) return DgCoverStateLoading;
    // -43 R16：主线程只读不可变快照，不再 dispatch_sync 排队 stateQueue
    NSNumber *state = self.stateSnapshot[key];
    return state ? (DgCoverState)state.integerValue : DgCoverStateLoading;
}

// R47：NSCache 成本 = 实际像素字节数（用于 totalCostLimit 内存封顶；拿不到 CGImage 时按 0）。
static NSUInteger DgImageByteCost(UIImage *img) {
    CGImageRef cg = img.CGImage;
    if (!cg) return 0;
    size_t w = CGImageGetWidth(cg), h = CGImageGetHeight(cg);
    if (w == 0 || h == 0 || w > 8192 || h > 8192) return 0;
    return (NSUInteger)(CGImageGetBytesPerRow(cg)*h);
}

static NSString *DgCoverURL(NSString *base, int px) {
    if (!base.length) return @"";
    NSString *sep = [base containsString:@"?"] ? @"&" : @"?";
    return [NSString stringWithFormat:@"%@%@param=%dy%d", base, sep, px, px];
}

- (void)markCoverReadyForKey:(NSString *)key {
    atomic_fetch_add(&_variantReady, 1);
    dispatch_async(self.stateQueue, ^{
        [self.stateLock lock];
        [self.requested removeObject:key];
        [self.failedAt removeObjectForKey:key];
        self.coverState[key] = @(DgCoverStateReady);
        [self.stateLock unlock];
        [self publishStateSnapshot];
    });
}

// -37 J10：plain 身份键（剥离系数字段）；同身份只下载/解码一次，变体本地派生
static NSString *DgPlainKey(NSString *key) {
    if ([key hasPrefix:@"t|"] || [key hasPrefix:@"p|"] || [key hasPrefix:@"L|t|"] || [key hasPrefix:@"L|p|"] || [key hasPrefix:@"r|"]) {
        NSRange r = [key rangeOfString:@"|" options:NSBackwardsSearch];
        if (r.location != NSNotFound) return [key substringToIndex:r.location];
    }
    return key;
}
static _Atomic NSUInteger g_deriveMainCount = 0;
static _Atomic NSUInteger g_deriveMainUs = 0;
static UIImage *DgDeriveRounded(UIImage *raw, CGFloat factor) {
    if (!raw) return nil;
    if (factor <= 0) return raw;
    // R47：封面派生严禁同步跑在主线程。UIGraphicsImageRenderer 会分配/清零位图（bzero/CGBitmapFillBytes），
    // 落在 gridCell 绘制帧内就是 150~215ms 级死停。两个正常调用点都在后台队列；误入主线程时返回 raw（不圆角）
    // 让画面先出，不在绘制帧内分配大位图。
    if ([NSThread isMainThread]) {
        return raw;
    }
    CalenorPanelPerfScopeEnter(CalenorPanelPerfTagCoverDerive);
    UIImage *out = nil;
    @autoreleasepool {
        CGImageRef cg = raw.CGImage;
        size_t pw = cg ? CGImageGetWidth(cg) : 0;
        size_t ph = cg ? CGImageGetHeight(cg) : 0;
        CGFloat rawMaxPx = (CGFloat)MAX(pw, ph);
        // R47：按显示用途预生成缩略尺寸，避免 640px 大图每帧被 CGContextDrawImage 降到 100~330px：
        //   factor<=0.12（网格/封面墙，最大约 164pt）：目标 384px；0.15~0.2（列表/底栏小图）：256px；
        //   其余（头像等小圆图）：192px。源图更小时保持原像素（不放大）。
        CGFloat targetMaxPx = (factor <= 0.12f) ? (CGFloat)384 : (factor <= 0.2f ? (CGFloat)256 : (CGFloat)192);
        CGFloat k = (rawMaxPx > targetMaxPx && rawMaxPx > 0) ? (targetMaxPx / rawMaxPx) : 1.0f;
        CGFloat rawScale = raw.scale > 0 ? raw.scale : 2.0f;
        CGFloat side = MIN(raw.size.width, raw.size.height);
        CGFloat r = side * factor;
        CGRect rect = CGRectMake(0, 0, raw.size.width, raw.size.height);
        UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat preferredFormat];
        fmt.scale = rawScale * k;
        fmt.opaque = NO;
        out = [[[UIGraphicsImageRenderer alloc] initWithSize:rect.size format:fmt] imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
            [[UIBezierPath bezierPathWithRoundedRect:rect cornerRadius:r] addClip];
            [raw drawInRect:rect];
        }];
    }
    CalenorPanelPerfScopeExit(CalenorPanelPerfTagCoverDerive);
    return out;
}
+ (NSString *)trackKey:(DgTrack *)t factor:(CGFloat)f { return [NSString stringWithFormat:@"t|%@|%.2f", t.key, f]; }
+ (NSString *)playlistKey:(DgPlaylist *)pl factor:(CGFloat)f { return [NSString stringWithFormat:@"p|%lld|%.2f", pl.pid, f]; }
+ (NSString *)roundedKey:(NSString *)ident factor:(CGFloat)f { return [NSString stringWithFormat:@"r|%@|%.2f", ident, f]; }

- (void)failPlain:(NSString *)plain url:(NSString *)u retried:(BOOL)retried reason:(NSString *)reason gen:(uint32_t)gen {
    dispatch_async(self.stateQueue, ^{
        if (gen != atomic_load(&self->_cacheGeneration)) return;
        NSArray<NSDictionary *> *pend;
        BOOL shouldRetry;
        [self.stateLock lock];
        pend = [self.pending[plain] copy] ?: @[];
        if (pend.count == 0) {
            // 清缓存/刷新库后旧请求的失败回调：pending 已被清空，不能再走 nil key 的无效重试。
            [self.pending removeObjectForKey:plain];
            [self.fetchingPlain removeObject:plain];
            [self.stateLock unlock];
            [self publishStateSnapshot];
            NSLog(@"[Calenor][R3] cover fail ignored (pending drained) plain=%@ url=%@", plain, u);
            return;
        }
        shouldRetry = !retried && ![self.retriedKeys containsObject:plain];
        if (shouldRetry) {
            [self.retriedKeys addObject:plain];
            for (NSDictionary *e in pend) self.coverState[e[@"key"]] = @(DgCoverStateLoading);
        } else {
            for (NSDictionary *e in pend) {
                NSString *k = e[@"key"];
                self.failedAt[k] = @(DgNowMillis());
                [self.requested removeObject:k];
                self.coverState[k] = @(DgCoverStateFailed);
            }
            [self.pending removeObjectForKey:plain];
            [self.fetchingPlain removeObject:plain];
        }
        [self.stateLock unlock];
        NSLog(@"[Calenor][R3] cover fail plain=%@ url=%@ retried=%d shouldRetry=%d reason=%@",
              plain, u, retried, shouldRetry, reason ?: @"unknown");
        if (shouldRetry) {
            [self publishStateSnapshot];
            NSDictionary *first = pend.firstObject;
            dispatch_async(self.stateQueue, ^{
                [self startFetchForKey:first[@"key"] url:u radiusFactor:[first[@"f"] doubleValue] large:[first[@"large"] boolValue] retried:YES];
            });
        } else {
            [self publishStateSnapshot];
        }
    });
}

- (void)decodeCoverData:(NSData *)data key:(NSString *)key url:(NSString *)u
                 status:(NSInteger)status radiusFactor:(CGFloat)factor large:(BOOL)large
                retried:(BOOL)retried px:(int)px gen:(uint32_t)gen {
    NSString *plain = DgPlainKey(key);
    // pending/fetchingPlain 只属于 stateQueue。先在所属队列取得不可变快照，
    // 解码线程此后不再访问这些可变容器。
    dispatch_async(self.stateQueue, ^{
        if (gen != atomic_load(&self->_cacheGeneration)) return;
        [self.stateLock lock];
        NSArray<NSDictionary *> *pend = [self.pending[plain] copy] ?: @[];
        [self.stateLock unlock];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            CFTimeInterval decodeStart121=CACurrentMediaTime();
            UIImage *raw = nil;
            CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
            if (src) {
                // R47：非 large 源图按请求档 320px 解码（原 px*2=640 会把大图多解码一倍，派生/绘制均放大）；
                // large（512 档）保留 2x 上限。与 R30「320px@2x=160pt」口径一致。
                NSDictionary *opts = @{(id)kCGImageSourceCreateThumbnailFromImageIfAbsent: @YES,
                                       (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
                                       (id)kCGImageSourceThumbnailMaxPixelSize: @(large ? px*2 : px),
                                       (id)kCGImageSourceShouldCacheImmediately: @YES};
                CGImageRef cg = CGImageSourceCreateThumbnailAtIndex(src, 0, (__bridge CFDictionaryRef)opts);
                if (cg) {
                    // B5：CGImageSource 不回写 EXIF 方向；按 kCGImagePropertyOrientation 还原 UIImageOrientation，
                    // 否则带旋转元数据的头像/封面被当作 Up 解码 → 画面歪 90°/180°。
                    UIImageOrientation io = UIImageOrientationUp;
                    NSDictionary *props = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(src, 0, NULL));
                    NSNumber *o = props[(id)kCGImagePropertyOrientation];
                    if (o) {
                        switch (o.intValue) {
                            case 2: io = UIImageOrientationUpMirrored; break;
                            case 3: io = UIImageOrientationDown; break;
                            case 4: io = UIImageOrientationDownMirrored; break;
                            case 5: io = UIImageOrientationLeftMirrored; break;
                            case 6: io = UIImageOrientationRight; break;
                            case 7: io = UIImageOrientationRightMirrored; break;
                            case 8: io = UIImageOrientationLeft; break;
                            default: io = UIImageOrientationUp; break;
                        }
                    }
                    raw = [UIImage imageWithCGImage:cg scale:2 orientation:io];
                    CFRelease(cg);
                }
                CFRelease(src);
            }
            if (raw) atomic_fetch_add(&_decodeOK, 1);
            else atomic_fetch_add(&_decodeFail, 1);
            NSMutableDictionary<NSString *, UIImage *> *derived = raw ? [NSMutableDictionary dictionary] : nil;
            for (NSDictionary *e in pend) {
                UIImage *img = DgDeriveRounded(raw, [e[@"f"] doubleValue]);
                if (img) derived[e[@"key"]] = img;
            }
            double decodeMS121=1000*(CACurrentMediaTime()-decodeStart121);
            if (gen != atomic_load(&self->_cacheGeneration)) return;
            dispatch_async(dispatch_get_main_queue(), ^{
                CalenorPerfAreaRecord(CalenorPerfAreaCoverDecode,"decode+derive.all",decodeMS121);
                if (gen != atomic_load(&self->_cacheGeneration)) return;
                if (!raw) {
                    [self failPlain:plain url:u retried:retried reason:@"image decode returned nil" gen:gen];
                    return;
                }
                [self.sources setObject:raw forKey:plain cost:DgImageByteCost(raw)];
                for (NSString *derivedKey in derived) {
                    UIImage *di = derived[derivedKey];
                    if (di) [self.cache setObject:di forKey:derivedKey cost:DgImageByteCost(di)];
                }
                dispatch_async(self.stateQueue, ^{
                    if (gen != atomic_load(&self->_cacheGeneration)) return;
                    [self.stateLock lock];
                    // More variants can arrive while the bitmap is decoded. Release all reservations,
                    // but mark only the variants actually cached as ready. Next redraw derives the rest.
                    for (NSDictionary *e in self.pending[plain]) {
                        NSString *k=e[@"key"];
                        [self.requested removeObject:k]; [self.failedAt removeObjectForKey:k];
                        if (derived[k]) {
                            self.coverState[k]=@(DgCoverStateReady); atomic_fetch_add(&_variantReady,1);
                        } else [self.coverState removeObjectForKey:k];
                    }
                    [self.pending removeObjectForKey:plain];
                    [self.fetchingPlain removeObject:plain];
                    [self.stateLock unlock];
                    [self publishStateSnapshot];
                    dispatch_async(dispatch_get_main_queue(), ^{ DgCoversNotifyChange(); });
                });
                // Notify only after pending / requested have been drained on stateQueue.
            });
        });
    });
}

- (void)startFetchForKey:(NSString *)key url:(NSString *)url radiusFactor:(CGFloat)factor large:(BOOL)large retried:(BOOL)retried {
    // R30 项 03（封面发虚根因）：小图原来只请求 160px（URL param=160y160），而网格封面显示目标约 150pt，
    // @2x 背板需要约 300px —— 160px 源图被上行采样到 300px，封面必然发虚。
    // 提到 320px 后：320px@2x = 160pt，显示 150pt 为轻微下采样，清晰。
    // 这是提高源图分辨率（消除热点本身），不是降采样/缩放凑数/加模糊掩盖。
    // 内存影响：单张 320×320×4 ≈ 410KB（原 160px ≈ 102KB）；_cache.countLimit=200、_sources.countLimit=400 未改，
    // NSCache 在内存压力下会自动逐出，可接受。
    int px = large ? 512 : 320;
    NSString *u = DgCoverURL(url, px);
    atomic_fetch_add(&_fetchAttempt, 1);
    if (retried) atomic_fetch_add(&_retryCount, 1);
    NSLog(@"[Calenor][R3] fetch start key=%@ url=%@ http=-1 bytes=0 decode=pending retried=%d", key, u, retried);
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:u]];
    req.cachePolicy = NSURLRequestUseProtocolCachePolicy;
    req.timeoutInterval = 10.0;
    __weak typeof(self) wself = self;
    uint32_t gen = atomic_load(&_cacheGeneration);
    NSURLSession *session = [NSURLSession sharedSession];
    NSURLSessionDataTask *task = [session dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        __strong typeof(wself) self = wself; if (!self) return;
        if (gen != atomic_load(&self->_cacheGeneration)) return; // 清缓存前发出的旧请求结果丢弃
        NSInteger status = 0;
        if ([response isKindOfClass:[NSHTTPURLResponse class]]) status = ((NSHTTPURLResponse *)response).statusCode;
        BOOL ok = !error && [data isKindOfClass:[NSData class]] && data.length > 0 && status >= 200 && status < 300;
        if (ok) {
            atomic_fetch_add(&_fetchOK, 1);
            NSLog(@"[Calenor][R3] fetch ok key=%@ url=%@ http=%ld bytes=%lu retried=%d",
                  key, u, (long)status, (unsigned long)data.length, retried);
            [self decodeCoverData:data key:key url:u status:status radiusFactor:factor large:large retried:retried px:px gen:gen];
        } else {
            atomic_fetch_add(&_fetchFail, 1);
            [self failPlain:DgPlainKey(key) url:u retried:retried
                     reason:error.localizedDescription ?: [NSString stringWithFormat:@"HTTP %ld", (long)status] gen:gen];
        }
    }];
    [task resume];
}

- (UIImage *)cachedOrFetch:(NSString *)key url:(NSString *)url radiusFactor:(CGFloat)factor large:(BOOL)large {
    if (![key isKindOfClass:[NSString class]] || key.length == 0) return nil;
    UIImage *hit = [self.cache objectForKey:key];
    if (hit) {
        atomic_fetch_add(&_cacheHit, 1);
        // 静止帧命中只返回图片；仅在状态尚未发布时补一次状态写入。
        if (self.stateSnapshot[key].integerValue != DgCoverStateReady) {
            dispatch_async(self.stateQueue, ^{
                // [审查修复-S1] coverState 与主流程共用 stateLock：此前在 stateQueue 上裸写，
                // 与主线程临界区并发访问 NSMutableDictionary，存在并发写崩溃风险。
                [self.stateLock lock];
                BOOL still = self.coverState[key].integerValue != DgCoverStateReady;
                if (still) self.coverState[key] = @(DgCoverStateReady);
                [self.stateLock unlock];
                if (still) [self publishStateSnapshot];
            });
        }
        return hit;
    }
    if (![url isKindOfClass:[NSString class]] || url.length == 0) {
        if (self.stateSnapshot[key].integerValue != DgCoverStateEmpty) {
            dispatch_async(self.stateQueue, ^{
                // [审查修复-S1] 同上：coverState 写入必须持 stateLock。
                [self.stateLock lock];
                BOOL still = self.coverState[key].integerValue != DgCoverStateEmpty;
                if (still) self.coverState[key] = @(DgCoverStateEmpty);
                [self.stateLock unlock];
                if (still) [self publishStateSnapshot];
            });
        }
        return nil;
    }
    NSString *plain = DgPlainKey(key);
    UIImage *master = [self.sources objectForKey:plain];
    if (master) {
        // 同一 master 的同一变体只允许一个在途派生。R20-P4：requested/failedAt 检查与登记改为
        // stateLock 短临界区（不再主线程 dispatch_sync 排队 stateQueue）；去重/失败退避语义不变。
        __block BOOL shouldDerive = NO;
        [self.stateLock lock];
        BOOL already = [self.requested containsObject:key];
        NSNumber *fail = already ? nil : self.failedAt[key];
        BOOL backoff = fail && DgNowMillis() - fail.longLongValue < 8000;
        if (!already && !backoff) {
            [self.requested addObject:key];
            self.coverState[key] = @(DgCoverStateLoading);
            shouldDerive = YES;
        }
        [self.stateLock unlock];
        if (shouldDerive) dispatch_async(self.stateQueue, ^{ [self publishStateSnapshot]; });
        if (!shouldDerive) return nil;
        atomic_fetch_add(&_sourceHit, 1);
        // R47：派生降到 UTILITY 队列，避免和主线程绘制争抢 CPU/QoS（原 USER_INITIATED 与 UI 同级）。
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            UIImage *img = DgDeriveRounded(master, factor);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (img) [self.cache setObject:img forKey:key cost:DgImageByteCost(img)];
                if (img) {
                    [self markCoverReadyForKey:key];
                } else {
                    dispatch_async(self.stateQueue, ^{
                        // [审查修复-S1] requested/failedAt/coverState 均在 stateLock 保护范围内，补临界区。
                        [self.stateLock lock];
                        [self.requested removeObject:key];
                        self.failedAt[key] = @(DgNowMillis());
                        self.coverState[key] = @(DgCoverStateFailed);
                        [self.stateLock unlock];
                        [self publishStateSnapshot];
                    });
                }
                DgCoversNotifyChange();
            });
        });
        return nil;
    }
    // R20-P4：同样改 stateLock 短临界区；pending/fetchingPlain 去重语义不变，失败退避不变。
    __block BOOL proceed = NO;
    [self.stateLock lock];
    BOOL already = [self.requested containsObject:key];
    NSNumber *fail = already ? nil : self.failedAt[key];
    BOOL backoff = fail && DgNowMillis() - fail.longLongValue < 8000;
    if (!already && !backoff) {
        [self.requested addObject:key];
        self.coverState[key] = @(DgCoverStateLoading);
        NSMutableArray *pend = self.pending[plain];
        if (!pend) { pend = [NSMutableArray array]; self.pending[plain] = pend; }
        [pend addObject:@{@"key": key, @"f": @(factor), @"large": @(large)}];
        if (![self.fetchingPlain containsObject:plain]) {
            [self.fetchingPlain addObject:plain];
            atomic_fetch_add(&_cacheMiss, 1);
            proceed = YES;
        }
    }
    [self.stateLock unlock];
    if (proceed) dispatch_async(self.stateQueue, ^{ [self publishStateSnapshot]; });
    if (!proceed) return nil;
    [self startFetchForKey:key url:url radiusFactor:factor large:large retried:NO];
    return nil;
}

- (UIImage *)get:(NSString *)key url:(NSString *)url { return [self cachedOrFetch:key url:url radiusFactor:0 large:NO]; }
- (UIImage *)roundedIdentity:(NSString *)ident url:(NSString *)url factor:(CGFloat)f {
    return [self cachedOrFetch:[DgCovers roundedKey:ident factor:f] url:url radiusFactor:f large:NO];
}
- (UIImage *)trackRounded:(DgTrack *)t factor:(CGFloat)f {
    return [self cachedOrFetch:[DgCovers trackKey:t factor:f] url:t.coverUrl radiusFactor:f large:NO];
}
- (UIImage *)trackRoundedLarge:(DgTrack *)t factor:(CGFloat)f {
    return [self cachedOrFetch:[NSString stringWithFormat:@"L|%@", [DgCovers trackKey:t factor:f]] url:t.coverUrl radiusFactor:f large:YES];
}
- (UIImage *)playlistRounded:(DgPlaylist *)p factor:(CGFloat)f {
    return [self cachedOrFetch:[DgCovers playlistKey:p factor:f] url:p.coverUrl radiusFactor:f large:NO];
}
- (UIImage *)playlistRoundedLarge:(DgPlaylist *)p factor:(CGFloat)f {
    return [self cachedOrFetch:[NSString stringWithFormat:@"L|p|%lld|%.2f", p.pid, f] url:p.coverUrl radiusFactor:f large:YES];
}
@end