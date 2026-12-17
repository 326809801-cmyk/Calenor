// CalenorPlayerEngine.h — M3 播放包：AVPlayer 全状态机 + AVAudioSession 混音/中断
// 红线：播放地址只走 /song/url/v1（经 CalenorNemApi），标准音质，免费可播即播；
//   无版权/需付费曲目如实提示，绝不做付费绕过、解灰、第三方转发。
// 后台限制（诚实说明）：dylib 寄生于游戏进程，宿主 app 没有 audio 后台模式，
//   游戏退入后台后系统会挂起进程，播放将随之中断——这是 iOS 机制限制，不做虚假承诺。
// 性能：进度回调节流 1Hz；不播时完全释放 AVPlayer。
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface CalenorPlayerEngine : NSObject

+ (instancetype)shared;

// 用一组曲目启动播放。tracks 元素为网易云 track 字典（含 id/name/ar/al/dt/fee），
// queueTitle 为来源名（歌单名/「搜索」/榜单名），写入状态源供 UI 展示。
// B19 本地曲目：字典可带 `localPath`（沙盒内音频文件绝对路径）；存在该键时走
// AVAudioPlayer 本地播放，进度/时长/暂停/seek/失败原因仍写入同一 PlaybackStore 语义。
- (void)playQueue:(NSArray<NSDictionary *> *)tracks startIndex:(NSInteger)index queueTitle:(nullable NSString *)queueTitle;
// R47：漫游持续供曲方（CalenorRoamQueue）专用起播入口：语义同 playQueue，但标记队列归属漫游，
// 不会反向停掉漫游供曲；普通 playQueue 起播外部队列时会自动退出持续漫游，避免旧预取污染普通队列。
- (void)playRoamQueue:(NSArray<NSDictionary *> *)tracks startIndex:(NSInteger)index queueTitle:(nullable NSString *)queueTitle;
- (void)replayCurrentTrack; // v1.9.4：按当前 music_quality 档位重载当前曲（尽量保留播放进度）

// R32 持续供曲：只读队列观测（索引/曲目数/当前队列快照）。索引唯一入口仍是 next/previous/playQueue。
@property (nonatomic, readonly) NSInteger currentIndex;
@property (nonatomic, readonly) NSInteger queueCount;
@property (nonatomic, copy, readonly) NSArray<NSDictionary *> *currentQueue;

// 只追加到队尾：不动 index、不动当前曲、不重载播放器。换批供曲必须走这里，禁止再调 playQueue 重置索引。
// 返回是否真的追加了曲目（空数组/全被过滤返回 NO）。
- (BOOL)appendTracks:(NSArray<NSDictionary *> *)tracks;

// 循环队列开关。默认 YES（保持旧「列表循环」语义）；持续漫游设 NO。
// loopQueue==NO 时：next 到队尾不回绕到第 0 首；previous 到头停在第 0 首。
@property (nonatomic, assign) BOOL loopQueue;

// loopQueue==NO 且 next 走到队尾时，在主线程回调（不改 index、不 stop）。
// 供曲方追加新曲目后再调 next；回调未注册或追加后队列仍无新增，则引擎就地暂停，index 停在最后一首。
@property (nonatomic, copy, nullable) void (^queueStarvedHandler)(void);

- (void)togglePlayPause;
- (void)next;
- (void)previous;
- (void)seekTo:(NSTimeInterval)seconds;
- (void)stopAndRelease;    // 完全停止并释放 AVPlayer（关闭面板/紧急禁用）

@property (nonatomic, readonly) BOOL hasQueue;

/// 渲染侧低频直读：当前音频时间（秒）。CMTimeGetSeconds 为纯内存读，无播放器时返回 0
- (NSTimeInterval)currentPlaybackTime;

// v1.9.19：独立音量（0~1），内部使用平衡曲线，绝不触碰系统/设备音量
@property (nonatomic, assign) CGFloat musicVolume;
// 拖动滑杆期间的实时增益（不写 UserDefaults，避免每 tick 主线程同步落盘抢占）；抬手后调 persistMusicVolume 落盘
- (void)applyMusicVolumeLive:(CGFloat)v;
// R68：拖动音量时限频（约 40Hz），force=YES 强制落地最终值；避免逐 tick 写 AVPlayer.volume 触发音频管线抖动
- (void)applyMusicVolumeLiveThrottled:(CGFloat)v force:(BOOL)force;
- (void)persistMusicVolume;
- (void)reloadAudioEffects; // [新增-AUDIO] 声音预设/空间声学配置热更新

// R27 J2：变速 / 音调联动。设置页拖动后由 CalenorDangoBar DgTuneUpdate 调入（落盘后立刻推给引擎）。
// speed 两条播放路径都生效：远程走 AVPlayer.rate、本地走 AVAudioPlayer.rate（先 enableRate = YES）。
// linked=YES → .varispeed（音调跟着速度）；linked=NO → .timeDomain（变速不变调）。
// 已知做不到：独立半音移调（semitones≠0 且 linked=NO）AVPlayer 不支持，需换 AVAudioEngine，是独立工程。
- (void)applySoundTuningSpeed:(CGFloat)speed pitchFollowsSpeed:(BOOL)linked;
// 起播/切歌后重放当前档位（AVPlayer 的 play 会把 rate 复位成 1.0，必须补一次）。
- (void)reapplySoundTuning;

@end

NS_ASSUME_NONNULL_END
