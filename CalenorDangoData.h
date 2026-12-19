// CalenorDangoData.h — DangoMusic 1:1 转译 · 数据/播放桥接层
// 原版对应：musicui/Library.kt（Library/ScreenState/Page）· core/music/MusicPlayer.kt · NeteaseApi.kt
//          · NeteaseTrack.kt / NeteasePlaylist.kt / SourceArtists.kt · music/CoverCache.kt
// 桥接事实：Calenor 仅有网易云音源（CalenorNemApi/CalenorMusicAuth/CalenorPlayerEngine/CalenorPlaybackStore）。
// 多音源/QQ/酷狗/云盘/一起听(Firebase)/系统媒体接管 等原版能力在 Calenor 无后端 → 差异点登记，见交付映射表。
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// ---------------------------------------------------------------- 数据模型
@interface DgTrack : NSObject   // NeteaseTrack（NeteaseTrack.kt:7-17）
@property (nonatomic) long long tid;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSArray<NSString *> *artists;
@property (nonatomic) int64_t durationMs;
@property (nonatomic, copy) NSString *coverUrl;
@property (nonatomic, copy, readonly) NSString *key;   // "netease:<id>"（源码 key 语义）
@property (nonatomic, copy) NSDictionary *raw;         // 引擎用原始字典（id/name/ar/al/dt/fee）
// B19：本地沙盒曲目。badgeText 是中性小标（如“本地”/“暂不支持”），不再使用红色告警语义；
// 颜色渲染仍由 UI 分区决定，数据层只提供可消费的中性标记。
@property (nonatomic, assign) BOOL isLocal;
@property (nonatomic, copy, nullable) NSString *localPath;
@property (nonatomic, copy, nullable) NSString *badgeText;
@property (nonatomic, assign) BOOL formatSupported;
+ (instancetype)fromSongDict:(NSDictionary *)d;
+ (instancetype)localTrackWithFileURL:(NSURL *)fileURL;
+ (NSArray<NSString *> *)supportedLocalExtensions;
@end

@interface DgPlaylist : NSObject // NeteasePlaylist（NeteaseApi.kt:15-22）
@property (nonatomic) long long pid;
@property (nonatomic, copy) NSString *name;
@property (nonatomic) NSInteger trackCount;
@property (nonatomic, copy) NSString *coverUrl;
@property (nonatomic) BOOL owned;
+ (instancetype)fromDict:(NSDictionary *)d;
@end

@interface DgArtist : NSObject   // SourceArtist（SourceArtists.kt:7-19）
@property (nonatomic, copy) NSString *aid;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *picUrl;
@property (nonatomic, copy) NSArray<NSString *> *alias;
@property (nonatomic, copy) NSString *brief;
@property (nonatomic) NSInteger songCount, albumCount;
@property (nonatomic, copy) NSArray<DgTrack *> *hotSongs;
@end

typedef NS_ENUM(NSInteger, DgPage) { // Library.kt:18 enum Page（v1.7.5）
    DgPageHOME, DgPageCHARTS, DgPagePLAYLIST, DgPageSEARCH, DgPageQUEUE, DgPagePARTY, DgPageSETTINGS, DgPageARTIST,
    DgPageOWNED, DgPageCOLLECTED, // 用户显式覆盖项①：侧栏「账号歌单/收藏歌单」入口对应页（非源码 Page，登记偏离）
    DgPageROAM // R51：私人漫游模式选择页（按 R26 源码 UI：3 核心模式 + 17 场景纯文字网格）

};
typedef NS_ENUM(NSInteger, DgPlayState) { // MusicPlayer.kt:19 State
    DgStateSTOPPED, DgStateLOADING, DgStatePLAYING, DgStatePAUSED, DgStateERROR
};

@interface DgArtistRef : NSObject // ArtistPage.kt:26 ArtistRef
@property (nonatomic, copy) NSString *aid;   // "" = 只有名字
@property (nonatomic, copy) NSString *name;
@end

// ---------------------------------------------------------------- ScreenState（Library.kt:30-47，跨开关保留）
@interface DgScreenState : NSObject
+ (instancetype)shared;
@property (nonatomic) DgPage page;
@property (nonatomic) NSInteger settingsTab;
@property (nonatomic) DgPage settingsBack;
@property (nonatomic) BOOL hasBackPage; @property (nonatomic) DgPage backPage;
@property (nonatomic, strong, nullable) DgPlaylist *opened;
@property (nonatomic) BOOL coverView;
@property (nonatomic, copy) NSString *lastQuery;
@property (nonatomic, strong, nullable) DgArtistRef *artist;
@property (nonatomic, strong) NSMutableArray *trail; // PageSnapshot 字典数组（page/opened/backPage/hasBack/artist/lastQuery）
- (void)pushTrail;      // MusicScreen.pushTrail（最多 20 层）
- (nullable NSDictionary *)popTrail;
@end

// ---------------------------------------------------------------- Library（Library.kt:50-387 桥接）
@interface DgLibrary : NSObject
+ (instancetype)shared;
@property (nonatomic, copy, readonly) NSArray<DgPlaylist *> *playlists;
@property (nonatomic, readonly) BOOL playlistsLoading;
@property (nonatomic, copy, readonly, nullable) NSString *status; // 过期自动清空（Library.kt:59-63）
@property (nonatomic, copy, readonly, nullable) NSArray<DgPlaylist *> *recommend;
@property (nonatomic, readonly) BOOL recommendLoading;
@property (nonatomic, readonly) NSUInteger recommendGeneration; // R110：推荐列表刷新版本（内容签名/唤醒用）
@property (nonatomic, copy, readonly, nullable) NSArray<DgPlaylist *> *charts;
@property (nonatomic, readonly) BOOL chartsLoading;
@property (nonatomic, copy, readonly, nullable) NSArray<DgTrack *> *searchResults;
@property (nonatomic, copy, readonly, nullable) NSArray<NSDictionary *> *searchArtists;   // 搜索页聚合：歌手结果原字典（name/id/picUrl…）
@property (nonatomic, copy, readonly, nullable) NSArray<NSDictionary *> *searchPlaylists; // 搜索页聚合：歌单结果原字典（id/name/coverImgUrl…）
@property (nonatomic, readonly) BOOL searching;
@property (nonatomic, copy, readonly) NSString *searchError;
@property (nonatomic, readonly) BOOL stale;
@property (nonatomic, readonly) BOOL liking;
@property (nonatomic, copy, readonly, nullable) NSArray<DgPlaylist *> *addTargets;
@property (nonatomic, readonly) BOOL addTargetsLoading;
@property (nonatomic, readonly) BOOL adding;

- (void)ensureSource;
// 【A6/D-NAV】旧工作台导航桥接：伪歌单与状态提示
- (DgPlaylist *)recentPlaylist; // 最近播放（pid=DgRecentID，trackCount=本地条数）
- (DgPlaylist *)fmPlaylist;     // 私人FM（pid=DgFMID）
- (DgPlaylist *)roamPlaylist;   // 私人漫游（pid=DgRoamID）
- (DgPlaylist *)localPlaylist;   // B19：本地音乐伪歌单（pid=DgLocalID）
- (void)reloadPlaylists;
- (void)loadRecommend;
- (void)refreshRecommend; // R110：强制刷新推荐歌单（切回主页/点换一批调用）
- (void)loadCharts;
- (void)loadTracks:(long long)pid refresh:(BOOL)refresh;
- (nullable NSArray<DgTrack *> *)tracks:(long long)pid;
- (BOOL)loadingTracks:(long long)pid;
- (nullable NSArray<NSNumber *> *)trackProgress:(long long)pid; // [已拿到, 总数]
- (void)invalidateTracks:(NSArray<NSNumber *> *)ids;
- (void)search:(NSString *)q;
- (void)softRefresh;
- (void)refreshAll;
- (void)showStatus:(NSString *)message;
- (void)showTemporaryStatus:(NSString *)message durationMs:(int64_t)ms;
- (BOOL)isLiked:(DgTrack *)t;
- (void)ensureLiked:(DgTrack *)t;
- (void)toggleLike:(DgTrack *)t;
- (void)loadAddTargets;
- (void)addToPlaylist:(DgPlaylist *)p track:(DgTrack *)t;
// R26 C7 定稿：收藏必须真写进网易云账号。带回调版本 —— 只有服务端真的写成功才回调 ok=YES，
// 调用方（底栏 ☆）据此才把图标变红变大，不能点一下就假装收藏成功。
// 未登录时直接回调 NO（不静默吞掉），由调用方提示去登录。
- (void)addToPlaylist:(DgPlaylist *)p track:(DgTrack *)t completion:(nullable void (^)(BOOL ok))completion;
// 歌手（Library.kt:322-384；后端=NemApi searchArtists/artistSongs）
- (nullable DgArtist *)artist:(NSString *)aid;
- (nullable NSArray<DgPlaylist *> *)artistAlbums:(NSString *)aid;
- (BOOL)artistFailed:(NSString *)aid;
- (void)loadArtist:(NSString *)aid;
- (nullable NSString *)artistIdFor:(NSString *)name; // nil=解析中 ""=没找到
- (void)retryArtist:(NSString *)name id:(nullable NSString *)aid;
@end

// ---------------------------------------------------------------- MusicPlayer 桥接（MusicPlayer.kt）
@interface DgPlayer : NSObject
+ (instancetype)shared;
@property (nonatomic, readonly, nullable) DgTrack *current;
@property (nonatomic, readonly, nullable) DgTrack *shownTrack;   // external 恒 NO（无系统媒体接管）→ =current
@property (nonatomic, readonly) DgPlayState state;
@property (nonatomic, readonly) DgPlayState shownState;
@property (nonatomic, readonly) int64_t positionMs;
@property (nonatomic, readonly) int64_t shownPositionMs;
@property (nonatomic, readonly) int64_t durationMs;
@property (nonatomic, readonly) int64_t shownDurationMs;
@property (nonatomic, readonly) BOOL external;                  // 恒 NO
@property (nonatomic, copy, readonly) NSString *message;        // 失败/提示（PlaybackStore.lastError）
@property (nonatomic, copy, readonly) NSArray<DgTrack *> *queue;
@property (nonatomic, readonly) BOOL radioActive;               // 私人FM 续歌
@property (nonatomic) CGFloat volume;                           // 0..1（引擎 musicVolume）
- (void)setVolumeLive:(CGFloat)v;                               // 拖动中：只调增益不写盘
- (void)persistVolume;                                          // 拖动结束后落盘
@property (nonatomic) BOOL shuffle;                             // 桥接层实现（差异点：引擎原生仅列表循环）
@property (nonatomic) BOOL repeatOne;
@property (nonatomic, readonly) int64_t blockedNotice;          // 恒 0（无一起听）
@property (nonatomic, readonly) int64_t skipNotice;
- (void)playQueue:(NSArray<DgTrack *> *)tracks startIndex:(NSInteger)index radio:(BOOL)radio;
- (void)playIndex:(NSInteger)i;
- (void)togglePause;
- (void)next;
- (void)prev;
- (void)seek:(int64_t)ms;
- (void)growQueueFrom:(NSArray<DgTrack *> *)from to:(NSArray<DgTrack *> *)to;
- (NSString *)cyclePlayMode;   // module.cyclePlayMode 等价：顺序→随机→单曲循环，返回提示文案 key
@end

// ---------------------------------------------------------------- 账号（NeteaseApi.loggedIn/... → CalenorMusicAuth）
@interface DgAccount : NSObject
+ (instancetype)shared;
@property (nonatomic, readonly) BOOL loggedIn;
@property (nonatomic, copy, readonly) NSString *nickname;
@property (nonatomic, copy, readonly) NSString *avatarUrl;
@property (nonatomic, copy, readonly) NSString *userId;
- (void)logout;
- (void)refreshProfile;
- (void)openLoginFromView:(UIView *)view; // LoginDialog 等价入口（差异点：项目既有登录承接页）
@end

// ---------------------------------------------------------------- CoverCache（music/CoverCache.kt 桥接）
// 圆角系数语义与源码一致：radius = 边长 * factor；异步下载 + 缓存，未就绪返回 nil（画占位）。
typedef NS_ENUM(NSInteger, DgCoverState) { DgCoverStateLoading = 0, DgCoverStateReady, DgCoverStateFailed, DgCoverStateEmpty }; // -37 J10 Empty=空 url 中立底卡
@interface DgCovers : NSObject
+ (instancetype)shared;
- (nullable UIImage *)get:(NSString *)key url:(NSString *)url;                 // 原图（头像等）
- (nullable UIImage *)trackRounded:(DgTrack *)t factor:(CGFloat)f;            // 小图
- (nullable UIImage *)trackRoundedLarge:(DgTrack *)t factor:(CGFloat)f;       // 高清 512
- (nullable UIImage *)playlistRounded:(DgPlaylist *)p factor:(CGFloat)f;
- (nullable UIImage *)playlistRoundedLarge:(DgPlaylist *)p factor:(CGFloat)f;
- (void)upload; // 源码为 GL 贴图上传；本实现图片直接可画，空操作（保留调用时序）
// -36 R3：封面状态与全链路统计（自检门禁 cover_fetch_stats 数据源）
- (DgCoverState)stateForKey:(NSString *)key;
+ (NSString *)trackKey:(DgTrack *)t factor:(CGFloat)f;      // -37 J10：key 构造收口（调用点禁手拼）
+ (NSString *)playlistKey:(DgPlaylist *)pl factor:(CGFloat)f;
+ (NSString *)roundedKey:(NSString *)ident factor:(CGFloat)f;
- (UIImage *)roundedIdentity:(NSString *)ident url:(NSString *)url factor:(CGFloat)f;
- (NSUInteger)sourceHit; // -37 J10 master 复用计数
@property (nonatomic, readonly) NSUInteger fetchAttempt, fetchOK, fetchFail, decodeOK, decodeFail, cacheHit, cacheMiss, retryCount;
// -43 R14：变体就绪计数（idle 签名/心跳取证）；清空成品与 master 裸图层缓存（refresh 失效旧封面）
@property (nonatomic, readonly) NSUInteger variantReadyCount;
// -43 R16：主线程封面派生取证（R15/R16 派生移后台；预期 0）
@property (nonatomic, readonly) NSUInteger coverDeriveMainCount;
@property (nonatomic, readonly) NSUInteger coverDeriveMainUs;
// R20-P4：解码总计数（decodeOK+decodeFail），供自检 `cover_decode_count` 接线
@property (nonatomic, readonly) NSUInteger coverDecodeCount;
- (void)clearImageCache;
@end

// 常量
extern const long long DgFMID; // NeteaseApi.FM_ID = -163002（NeteaseApi.kt:313）
extern const long long DgRecentID; // 【A6】最近播放伪歌单 -163004
extern const long long DgRoamID;   // 【A6】私人漫游伪歌单 -163005
extern const long long DgLocalID;  // 【B19】本地音乐伪歌单 -163006

NS_ASSUME_NONNULL_END