// CalenorNemApi.h — M2 网络层：weapi 请求封装（超时/退避/去抖/并发控制）
// 红线：端内直连 music.163.com，零自建服务器；凭证只从 CalenorMusicAuth 取，禁日志。
// 协议失效（加密链路被拒/接口结构变化）→ 统一错误域提示「协议需要更新」，不得用第三方转发掩盖。
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

extern NSString *const CalenorNemApiErrorDomain;

typedef NS_ENUM(NSInteger, CalenorNemApiError) {
    CalenorNemApiErrorCryptoUnavailable = 1,   // 签名自检未过
    CalenorNemApiErrorNetwork,                 // 网络层失败（已重试一次仍失败）
    CalenorNemApiErrorProtocol,                // 协议需要更新（结构变化/code 异常）
    CalenorNemApiErrorNotLoggedIn,             // 需要登录的接口但无会话
    CalenorNemApiErrorInFlight,                // R27 J3：同一请求已在飞，被去重丢弃（调用方必须据此释放互斥锁）
};

// 所有回调统一回主线程。result 为接口 data 字段（已剥外层 code），error 见上枚举。
typedef void (^CalenorNemApiCompletion)(id _Nullable result, NSError *_Nullable error);

@interface CalenorNemApi : NSObject

+ (instancetype)shared;

// 签名链路自检（首次调用接口前内部也会自动跑一次；失败则后续 weapi 全部短路报 CryptoUnavailable）
+ (BOOL)cryptoSelfTestPassed;

// 推荐歌单（无需登录）→ NSArray（playlist 字典：id/name/picUrl/playCount）
- (void)recommendPlaylists:(CalenorNemApiCompletion)completion;

// 排行榜列表（无需登录）→ NSArray（{id/name/coverImgUrl}）
- (void)topLists:(CalenorNemApiCompletion)completion;

// 搜索歌曲（无需登录）→ NSDictionary（result.songs 数组：id/name/ar/al/dt/fee）
- (void)searchSongs:(NSString *)keywords page:(NSInteger)page completion:(CalenorNemApiCompletion)completion;

// 账号歌单（需登录）→ NSArray
- (void)userPlaylists:(CalenorNemApiCompletion)completion;

// R10：加入我喜欢的音乐 / 加入指定歌单（均需登录，端内直连官方 weapi）。
- (void)likeSong:(long long)songId completion:(CalenorNemApiCompletion)completion;
// Dango 1:1 转译新增（仅增量，不改旧接口行为）：红心可取消（like=NO）；我喜欢列表（/song/like/list → ids 数组）。
- (void)likeSong:(long long)songId like:(BOOL)like completion:(CalenorNemApiCompletion)completion;
- (void)likedSongIds:(CalenorNemApiCompletion)completion;
- (void)addSongToPlaylist:(long long)playlistId songId:(long long)songId completion:(CalenorNemApiCompletion)completion;

// 歌单详情与曲目（无需登录）→ NSDictionary（playlist：name/coverImgUrl/creator/tracks…）
- (void)playlistDetail:(long long)playlistId completion:(CalenorNemApiCompletion)completion;
// R107：歌曲详情（歌单 /playlist/track/all 404 回退用）
- (void)songDetailIds:(NSArray<NSNumber *> *)ids completion:(CalenorNemApiCompletion)completion;

// P0-2：歌单全量曲目（/playlist/track/all 分页续载到 count 为止）→ NSArray（song 结构，可直接进队列）。
// 详情接口 tracks 仅返回首屏子集（约 10 条），全量列表与播放队列必须走本接口分页拉取。
- (void)playlistAllTracks:(long long)playlistId completion:(CalenorNemApiCompletion)completion;

// R32P1：带参考总数的分页续载。referenceTotal 优先取 trackIds.count / trackCount；
// 终止只认「空页 / 重复页 / 达到参考总数 / 3000 首硬上限 / 页数上限」，不拿响应里的 count 字段做条数比较。
- (void)playlistAllTracks:(long long)playlistId referenceTotal:(NSInteger)referenceTotal completion:(CalenorNemApiCompletion)completion;

// R32P1：歌单五数对账落盘（/var/mobile/Documents/CalenorLogs/calenor_playlist_audit.log），一行一条。
+ (void)playlistAuditNote:(NSString *)line;

// R32B：漫游 38 项接口探测落盘（/var/mobile/Documents/CalenorLogs/calenor_roam_probe.log），一行一条。
+ (void)roamProbeNote:(NSString *)line;

// 歌曲播放地址（M3 用）：标准音质优先，只返回可播放（code 200 且 url 非空）项；
// 无版权/需付费的曲目保持原样带回（上层置灰提示），绝不做付费绕过。
- (void)songURLs:(NSArray<NSNumber *> *)songIds completion:(CalenorNemApiCompletion)completion;

// 热搜（无需登录）→ NSArray（{searchWord/content}）
- (void)hotSearch:(CalenorNemApiCompletion)completion;

// v1.9.0：搜索歌单（无需登录，type=1000）→ NSArray（playlist 字典）。
// 场景漫游按关键词匹配官方歌单用；搜索失败自动降级旧端点。
- (void)searchPlaylists:(NSString *)keywords page:(NSInteger)page completion:(CalenorNemApiCompletion)completion;

// r13：搜索歌手（无需登录，type=100）→ NSArray（artist 字典：id/name/picUrl/alias/musicCount/albumSize）。
- (void)searchArtists:(NSString *)keywords page:(NSInteger)page completion:(CalenorNemApiCompletion)completion;

// r13：歌手歌曲（无需登录）→ NSArray（song 结构，可直接进播放队列）。
// 走 /v1/artist/songs（order=time 按时间），cloudsearch 不可用时降级 GET /api/v1/artist/songs。
- (void)artistSongs:(long long)artistId limit:(NSInteger)limit offset:(NSInteger)offset completion:(CalenorNemApiCompletion)completion;

// 歌词（M4 用）→ NSDictionary（lrc.lyric 为 LRC 文本；无歌词时字段为空）
- (void)lyric:(long long)songId completion:(CalenorNemApiCompletion)completion;

// v1.6.0：私人FM（需登录）→ NSArray（song 结构，可直接进播放队列）
- (void)personalFM:(CalenorNemApiCompletion)completion;

// v1.6.0：私人漫游（需登录）：以每日推荐首曲为种子走智能漫游列表 → NSArray（song 结构）。
// 种子获取失败/接口结构变化时返回 Protocol 错误「协议需要更新」，不静默伪装。
- (void)privateRoam:(CalenorNemApiCompletion)completion;

// R32 持续供曲：批次取歌（区别于一次性 privateRoam）。走 /playmode/intelligence/list，
// songId=游标（当前/队列尾曲目）、startMusicId=起始种子、playlistId=pid、count=100；
// 接口本身无 exclude 参数，客户端按 exclude 过滤并在批内按 id 去重。
// 失败/回空/去重后无新曲兜底顺序：fallbackSongs（若传，通常是已缓存的每日推荐）→ 每日推荐 →
// pid 歌单全量前 100 首；仍空回空数组，由供曲方决定重试或停链。仅异常路径写 TraceStep。
- (void)roamBatchWithSeedPlaylistId:(long long)pid seedSongId:(long long)seed
                     excludeSongIds:(nullable NSSet<NSNumber *> *)exclude
                         completion:(CalenorNemApiCompletion)completion;

// R47：带「游标 + 起始种子」的批次取歌（持续漫游的正确续批语义）。
// cursorSongId 传当前/已入队最后一首（songId），startSongId 传首次解析出的种子（startMusicId）；
// fallbackSongs 可传 resolveRoamContext 已取回的每日推荐，避免失败时重复请求。
- (void)roamBatchWithPlaylistId:(long long)pid
                   cursorSongId:(long long)cursor
                    startSongId:(long long)start
                  fallbackSongs:(nullable NSArray *)fallbackSongs
                 excludeSongIds:(nullable NSSet<NSNumber *> *)exclude
                     completion:(CalenorNemApiCompletion)completion;

// R32C：失败取证（最近 16 条异常：path / http 状态 / 业务 code / 响应体前 200 字，已脱敏）。
// 供「面板性能页 → 全量体检」直接读；落盘 /var/mobile/Documents/CalenorLogs/calenor_nemapi_fail.log。
+ (NSString *)failureReportText;
+ (void)clearFailureLog;

// v1.6.0：推荐电台·播客（无需登录）→ NSArray（{id/name/picUrl/rcmdText}）
- (void)recommendRadios:(CalenorNemApiCompletion)completion;

// v1.6.0：电台节目列表（无需登录）→ NSArray（映射为 song 结构的 mainSong，可直接播放）
- (void)radioPrograms:(long long)radioId completion:(CalenorNemApiCompletion)completion;

@end

// R32/R47 私人漫游持续供曲队列：只追加、不洗牌、不重排；剩余 ≤3 首后台预取；队尾断供经引擎 starved 回调补给。
// R47：首批整批（最多 100 首）一次入队，对齐 R26「一次起播整份漫游列表」行为；后续批只追加；
// 游标 songId 随批次滚动、startMusicId 保持起始种子；旧会话回调按 token 作废，切模式不串台/不重置重播。
// 所有引擎调用回主线程（postWeapi 契约已在主线程回调）；热路径零分配，去重集合仅在换批时读写。
@interface CalenorRoamQueue : NSObject

+ (instancetype)shared;

// 启动持续漫游：解析 pid/seed → 首批整批进引擎队列 → 置非循环、注册断供回调 → 开始预取补给。
- (void)startWithMode:(NSString *)mode;
- (void)startWithMode:(NSString *)mode completion:(nullable void (^)(BOOL ok))done;

// 切歌单/关面板/用户普通播放时调用：解绑 handler、清去重集合与活动态，恢复引擎默认列表循环；
// 同时递增会话 token，使在飞请求与重试定时器全部作废。
- (void)stop;

@property (nonatomic, readonly) BOOL active;
@property (nonatomic, readonly) NSInteger fedCount;          // 已追加进队列的曲目数
@property (nonatomic, readonly) NSInteger batchCount;        // 已成功取到的批次数
@property (nonatomic, readonly) NSInteger dupSkippedCount;   // 去重跳过的曲目数
@property (nonatomic, copy, readonly, nullable) NSString *statusText; // 形如「持续供曲中 · 已供 23 首」，非 active 为 nil

@end

NS_ASSUME_NONNULL_END
