// CalenorPlayerEngine.m — 实现见头文件注释
#import "CalenorPlayerEngine.h"
#import "CalenorPerfLog.h" // r6v2：分段性能上报
#import "CalenorNemApi.h"
#import "CalenorPlaybackStore.h"
#import "CalenorAudioDSP.h"
#import "CalenorConfig.h"
#import <AVFoundation/AVFoundation.h>
#import <MediaToolbox/MediaToolbox.h>
#import <QuartzCore/QuartzCore.h> // r6：CACurrentMediaTime（歌词自愈看门狗时基）

// —— [修复-AUDIO] 同一 Tap 完成 DSP + RMS；实时线程不分配内存、不读 ObjC 配置 ——
#import <stdatomic.h>
_Atomic float g_yxAudioEnergy = 0.0f;

typedef struct {
    CalenorAudioDSPState *dsp;
    float **channelPtrs;
    float **scratch;
    UInt32 channels;
    CMItemCount maxFrames;
    AudioStreamBasicDescription format;
    BOOL formatValid;
    UInt32 tapSkip;
    float env;
} CalenorXTapStorage;

static _Atomic int32_t g_yxPreset = 0, g_yxSpatial = 0, g_yxEnvironment = 0;
static _Atomic float g_yxSpatialStrength = 0.55f;

// A2：当前 item 的 status KVO 上下文标识（仅挂当前 item，切歌即移除）
static char CalenorPlayerStatusKVOContext;

void CalenorProbeSetAudioEnvironment(int env, float strength) {
    if (env < 0 || env > 3) env = 0;
    atomic_store_explicit(&g_yxEnvironment, (int32_t)env, memory_order_relaxed);
    atomic_store_explicit(&g_yxSpatial, env != 0 ? 1 : 0, memory_order_relaxed);
    atomic_store_explicit(&g_yxSpatialStrength, fmaxf(0.0f, fminf(1.0f, strength)), memory_order_relaxed);
}

// B19：AVAudioPlayer 本地格式白名单。FLAC 不在白名单内，播放前给中性提示，不在此处崩溃。
static BOOL CalenorLocalPathHasExtension(NSString *path, NSSet<NSString *> *exts) {
    if (![path isKindOfClass:[NSString class]] || path.length == 0) return NO;
    return [exts containsObject:path.pathExtension.lowercaseString];
}
static NSSet<NSString *> *CalenorLocalSupportedExtensions(void) {
    static NSSet *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [NSSet setWithObjects:@"mp3", @"m4a", @"wav", @"aac", nil]; });
    return s;
}
static BOOL CalenorLocalPathIsFlac(NSString *path) {
    return CalenorLocalPathHasExtension(path, [NSSet setWithObject:@"flac"]);
}
static BOOL CalenorLocalPathIsSupported(NSString *path) {
    return CalenorLocalPathHasExtension(path, CalenorLocalSupportedExtensions());
}
static inline CGFloat CalenorBalancedMusicGain(CGFloat value);

static void CalenorXTapInit(MTAudioProcessingTapRef tap, void *clientInfo, void **tapStorageOut) {
    *tapStorageOut = clientInfo;
}
static void CalenorXTapReleaseProcessing(CalenorXTapStorage *s) {
    if (!s) return;
    CalenorAudioDSPDestroy(s->dsp);
    s->dsp = NULL;
    if (s->scratch) {
        for (UInt32 c = 0; c < s->channels; c++) free(s->scratch[c]);
        free(s->scratch);
        s->scratch = NULL;
    }
    free(s->channelPtrs);
    s->channelPtrs = NULL;
    s->channels = 0;
    s->maxFrames = 0;
    s->formatValid = NO;
}

static void CalenorXTapFinalize(MTAudioProcessingTapRef tap) {
    CalenorXTapStorage *s = (CalenorXTapStorage *)MTAudioProcessingTapGetStorage(tap);
    if (!s) return;
    CalenorXTapReleaseProcessing(s); // [修复-AUDIO] Prepare/Unprepare/Finalize 均不泄漏
    free(s);
}

static void CalenorXTapUnprepare(MTAudioProcessingTapRef tap) {
    CalenorXTapReleaseProcessing((CalenorXTapStorage *)MTAudioProcessingTapGetStorage(tap));
}

static void CalenorXTapPrepare(MTAudioProcessingTapRef tap, CMItemCount maxFrames,
                          const AudioStreamBasicDescription *processingFormat) {
    CalenorXTapStorage *s = (CalenorXTapStorage *)MTAudioProcessingTapGetStorage(tap);
    if (!s || !processingFormat) return;
    CalenorXTapReleaseProcessing(s); // 防御重复 Prepare：先释放上一组格式资源
    s->format = *processingFormat;
    s->channels = processingFormat->mChannelsPerFrame;
    s->maxFrames = MAX((CMItemCount)1024, maxFrames);
    s->formatValid = (processingFormat->mFormatID == kAudioFormatLinearPCM &&
                      (processingFormat->mFormatFlags & kAudioFormatFlagIsFloat) != 0 &&
                      s->channels > 0 && s->channels <= 8);
    if (!s->formatValid) { s->channels = 0; return; } // 非浮点 PCM 原样直通，禁止错误 reinterpret
    s->channelPtrs = (float **)calloc(s->channels, sizeof(float *));
    s->scratch = (float **)calloc(s->channels, sizeof(float *));
    if (!s->channelPtrs || !s->scratch) return;
    for (UInt32 c = 0; c < s->channels; c++) {
        s->scratch[c] = (float *)calloc((size_t)s->maxFrames, sizeof(float));
        if (!s->scratch[c]) return;
    }
    s->dsp = CalenorAudioDSPCreate(processingFormat->mSampleRate, s->channels);
    CalenorAudioDSPConfigure(s->dsp, (CalenorSoundPreset)atomic_load(&g_yxPreset), atomic_load(&g_yxSpatial),
                        (CalenorSpatialEnvironment)atomic_load(&g_yxEnvironment), atomic_load(&g_yxSpatialStrength));
}

static void CalenorXTapProcess(MTAudioProcessingTapRef tap, CMItemCount numberFrames,
                          MTAudioProcessingTapFlags flags, AudioBufferList *bufferListInOut,
                          CMItemCount *numberFramesOut, MTAudioProcessingTapFlags *flagsOut) {
    (void)flags;
    OSStatus st = MTAudioProcessingTapGetSourceAudio(tap, numberFrames, bufferListInOut,
                                                     flagsOut, NULL, numberFramesOut);
    if (st != noErr || bufferListInOut->mNumberBuffers == 0 || numberFrames <= 0) return;
    CalenorXTapStorage *s = (CalenorXTapStorage *)MTAudioProcessingTapGetStorage(tap);
    if (!s || !s->formatValid || !s->channelPtrs || numberFrames > s->maxFrames) return;

    UInt32 channels = s->channels;
    BOOL nonInterleaved = (s->format.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
    BOOL canProcess = YES;
    if (nonInterleaved) {
        if (bufferListInOut->mNumberBuffers < channels) return;
        for (UInt32 c = 0; c < channels; c++) {
            AudioBuffer *b = &bufferListInOut->mBuffers[c];
            if (!b->mData || b->mNumberChannels != 1 || b->mDataByteSize < numberFrames * sizeof(float)) { canProcess = NO; break; }
            s->channelPtrs[c] = (float *)b->mData;
        }
    } else {
        AudioBuffer *b = &bufferListInOut->mBuffers[0];
        if (!s->scratch || !b->mData || b->mNumberChannels != channels ||
            b->mDataByteSize < numberFrames * channels * sizeof(float)) return;
        float *src = (float *)b->mData;
        for (UInt32 c = 0; c < channels; c++) {
            if (!s->scratch[c]) return;
            s->channelPtrs[c] = s->scratch[c];
            for (CMItemCount i = 0; i < numberFrames; i++) s->scratch[c][i] = src[i * channels + c];
        }
    }
    if (!canProcess) return;

    // [修复-AUDIO] 仅音频线程访问 DSP；主线程只发布原子配置，避免销毁竞争。
    CalenorAudioDSPConfigure(s->dsp, (CalenorSoundPreset)atomic_load_explicit(&g_yxPreset, memory_order_relaxed),
                        atomic_load_explicit(&g_yxSpatial, memory_order_relaxed),
                        (CalenorSpatialEnvironment)atomic_load_explicit(&g_yxEnvironment, memory_order_relaxed),
                        atomic_load_explicit(&g_yxSpatialStrength, memory_order_relaxed));
    CalenorAudioDSPProcess(s->dsp, s->channelPtrs, (size_t)numberFrames);
    if (!nonInterleaved) {
        float *dst = (float *)bufferListInOut->mBuffers[0].mData;
        for (CMItemCount i = 0; i < numberFrames; i++)
            for (UInt32 c = 0; c < channels; c++) dst[i * channels + c] = s->channelPtrs[c][i];
    }

    // RMS 每 3 个缓冲测一次；按真实声道布局计算，不再把多声道字节数误当单声道样本数。
    if (++s->tapSkip % 3 != 0) return;
    double sum = 0.0;
    UInt64 count = (UInt64)numberFrames * channels;
    for (UInt32 c = 0; c < channels; c++) {
        const float *samples = s->channelPtrs[c];
        for (CMItemCount i = 0; i < numberFrames; i++) sum += (double)samples[i] * samples[i];
    }
    float rms = count ? (float)sqrt(sum / (double)count) : 0.0f;
    s->env = s->env * 0.88f + rms * 0.12f;
    atomic_store_explicit(&g_yxAudioEnergy, MIN(1.0f, s->env * 2.2f), memory_order_relaxed);
}


@interface CalenorPlayerEngine () <AVAudioPlayerDelegate>
@property (nonatomic, strong, nullable) AVPlayer *player;
// B19：本地文件曲目走 AVAudioPlayer；与远程 AVPlayer 互斥，同一时刻只激活一路。
@property (nonatomic, strong, nullable) AVAudioPlayer *localPlayer;
@property (nonatomic, assign) BOOL localMode;
@property (nonatomic, assign) CGFloat musicVol; // 0~1，仅本播放器生效
@property (nonatomic, strong) dispatch_queue_t volumeQueue; // R107：音量写入串行后台队列（主线程不再同步写 AVPlayer.volume）
@property (nonatomic, assign) CFTimeInterval lastVolumeWriteTs; // 仅 volumeQueue 访问
@property (nonatomic, strong, nullable) id timeObserver;
@property (nonatomic, copy) NSArray<NSDictionary *> *queue;
@property (nonatomic) NSInteger index;
// loopQueue / queueStarvedHandler 已在头文件声明为 readwrite，此处不再在延展里重复声明（自动合成）。
@property (nonatomic, copy, nullable) NSString *queueTitle;
@property (nonatomic, copy, nullable) NSDictionary *currentTrack;
@property (nonatomic, assign) NSTimeInterval pendingSeek; // v1.9.4：重载当前曲后的恢复进度（<=0 无效）
@property (nonatomic, copy, nullable) NSArray<NSDictionary *> *lyricLines; // {@"t":秒, @"s":行} 升序
@property (nonatomic) NSInteger lyricCursor; // 当前行下标（线性推进，1Hz 足够）
// r6 歌词自愈看门狗：AVPlayer 周期回调走主队列，游戏拥塞时会被成批延迟/跳空
//（真机现象：歌词停住/错乱，动一下设置面板又恢复）。1Hz 看门狗兜底重推一次状态。
@property (nonatomic, assign) CFTimeInterval lastPushAt;
@property (nonatomic, strong, nullable) NSTimer *watchdogTimer;
@property (nonatomic) BOOL sessionConfigured;
@property (nonatomic, assign) CFTimeInterval lastAutoNextAt; // r23：自动下一首幂等闸
@property (nonatomic, copy, nullable) NSString *streamLevel;
@property (nonatomic) long long streamBitrate;
@property (nonatomic, copy, nullable) NSString *streamFormat;
// B18：本地 AVAudioPlayer 准备与 LRC 解析放到串行后台队列；主线程只保留状态赋值/UI 推送。
@property (nonatomic, strong, nullable) dispatch_queue_t workQueue;
// R27 J2：变速 / 音调联动。当前值（0.5~2.0）与是否音调跟速度；tuneLoaded 标记冷启动是否已回读配置。
@property (nonatomic, assign) CGFloat tuneSpeed;
@property (nonatomic, assign) BOOL tunePitchFollows;
@property (nonatomic, assign) BOOL tuneLoaded;
// A2：起播意图标志。loadCurrent / togglePlayPause 起播路径置 YES；
// pauseInternal / stopAndRelease / onItemDidEnd 结束路径置 NO。
// item 达到 ReadyToPlay 后据此判断是否需要补 play，避免裸用 rate>0 在缓冲期误判。
@property (nonatomic, assign) BOOL wantsPlay;
// A4：loadCurrent 幂等闸。Loading 期间重复点播直接忽略，避免并发重复 fetch 与双重起播。
@property (nonatomic, assign) BOOL loading;
// R47：切歌代际。每次 loadCurrent 递增；在飞 songURLs / 本地准备回调只认自己的代际，
// 允许「加载中再次切歌」由新请求接管，解决旧回调落地后把上一首重新播一遍（切歌反复同歌）。
@property (nonatomic, assign) NSUInteger loadGeneration;
// R47：当前队列是否由 CalenorRoamQueue 起播（外部 playQueue 需先停漫游；漫游内部追歌不动队列归属）。
@property (nonatomic, assign) BOOL roamQueueOwned;
// R47：提前结束重载护栏（同一首最多重载 2 次）。异常时长/异常流反复触发「提前结束」时，
// 旧逻辑会一直重载同一首并从断点重播，表现为「反复播放同一首歌」。
@property (nonatomic, assign) NSInteger earlyEndRetries;
- (void)fetchLyricFor:(long long)sid retry:(BOOL)retry;
- (void)pushNowState;
- (NSString *)localPathOfTrack:(NSDictionary *)track;
- (void)startLocalTrackWithPath:(NSString *)path generation:(NSUInteger)generation;
- (void)startQueue:(NSArray<NSDictionary *> *)tracks startIndex:(NSInteger)index queueTitle:(nullable NSString *)queueTitle;
- (BOOL)tracksBelongToCurrentRoamQueue:(NSArray<NSDictionary *> *)tracks;
- (BOOL)atNonLoopQueueEnd;
@end

// LRC 解析：[mm:ss.xx] 行，一行可多时间戳；返回按时间升序的 {@"t", @"s"} 数组。
static NSArray<NSDictionary *> *CalenorXParseLRC(NSString *lrc) {
    if (![lrc isKindOfClass:[NSString class]] || lrc.length == 0) return nil;
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *line in [lrc componentsSeparatedByString:@"\n"]) {
        NSMutableArray *stamps = [NSMutableArray array];
        NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"\\[(\\d+):(\\d+(?:\\.\\d+)?)\\]"
                                                                            options:0 error:NULL];
        NSString *text = [re stringByReplacingMatchesInString:line options:0
                                                        range:NSMakeRange(0, line.length)
                                                 withTemplate:@""];
        [re enumerateMatchesInString:line options:0 range:NSMakeRange(0, line.length)
                          usingBlock:^(NSTextCheckingResult *m, NSMatchingFlags f, BOOL *stop) {
            if (m.numberOfRanges < 3) return;
            double mm = [[line substringWithRange:[m rangeAtIndex:1]] doubleValue];
            double ss = [[line substringWithRange:[m rangeAtIndex:2]] doubleValue];
            [stamps addObject:@(mm * 60.0 + ss)];
        }];
        text = [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (text.length == 0) continue;
        for (NSNumber *t in stamps) [out addObject:@{@"t": t, @"s": text}];
    }
    [out sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"t"] compare:b[@"t"]];
    }];
    return out.count ? out : nil;
}

static void CalenorPlaybackLog(NSString *fmt, ...) {
    static dispatch_queue_t q; static dispatch_once_t once; dispatch_once(&once, ^{ q = dispatch_queue_create("com.yxtools.playback.log", DISPATCH_QUEUE_SERIAL); });
    va_list ap; va_start(ap, fmt); NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap]; va_end(ap);
    NSLog(@"[CalenorPlayback] %@", msg);
    dispatch_async(q, ^{
        @try {
            NSString *dir = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
            if (!dir.length) return;
            NSString *path = [dir stringByAppendingPathComponent:@"calenor_playback.log"];
            NSDateFormatter *df = [NSDateFormatter new]; df.dateFormat = @"MM-dd HH:mm:ss.SSS";
            NSString *line = [NSString stringWithFormat:@"%@ %@\n", [df stringFromDate:[NSDate date]], msg];
            NSFileManager *fm = [NSFileManager defaultManager];
            if (![fm fileExistsAtPath:path]) [line writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
            else { NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path]; [fh seekToEndOfFile]; [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]]; [fh closeFile]; }
        } @catch (__unused NSException *e) {}
    });
}

@implementation CalenorPlayerEngine

+ (instancetype)shared {
    static CalenorPlayerEngine *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [[CalenorPlayerEngine alloc] init];
        s.index = -1;
        s.loopQueue = YES; // 旧「列表循环」默认；持续漫游由供曲方置 NO
        s.tuneSpeed = 1.0; // 关键：ObjC 零初始化默认是 0，曾导致起播后 rate 被写成 0 而“无声播放”
        s.tunePitchFollows = NO;
        s.workQueue = dispatch_queue_create("com.yxtools.player-engine", DISPATCH_QUEUE_SERIAL);
        s.volumeQueue = dispatch_queue_create("com.yxtools.player-volume", DISPATCH_QUEUE_SERIAL);
        // R107：启动读回用户上次音量（0 合法）；首次无存档才落 0.40。不再每次启动强制覆盖成 0.40。
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        if ([ud objectForKey:@"yx_music_vol"]) {
            CGFloat saved = (CGFloat)[ud floatForKey:@"yx_music_vol"];
            s.musicVol = MAX(0.0, MIN(1.0, saved));
        } else {
            s.musicVol = 0.40;
            [ud setFloat:0.40f forKey:@"yx_music_vol"];
        }
        // 电话/闹钟等中断：暂停；结束后不自动恢复（游戏场景避免突兀出声）
        [[NSNotificationCenter defaultCenter] addObserver:s
                                                 selector:@selector(onInterruption:)
                                                     name:AVAudioSessionInterruptionNotification object:nil];
    });
    return s;
}

- (BOOL)hasQueue { return self.queue.count > 0; }

- (NSInteger)currentIndex { return self.index; }
- (NSInteger)queueCount { return (NSInteger)self.queue.count; }
- (NSArray<NSDictionary *> *)currentQueue { return [self.queue copy]; }

// 只追加：不改 index、不改当前曲、不重载播放器；追加后仅刷新计数快照，供 UI 展示队列长度。
- (BOOL)appendTracks:(NSArray<NSDictionary *> *)tracks {
    if (![tracks isKindOfClass:[NSArray class]] || tracks.count == 0) return NO;
    NSMutableArray<NSDictionary *> *merged = [NSMutableArray arrayWithArray:self.queue];
    for (id t in tracks) {
        if ([t isKindOfClass:[NSDictionary class]]) [merged addObject:t];
    }
    if (merged.count == self.queue.count) return NO;
    self.queue = [merged copy];
    [self pushNowState]; // trackCount 更新；当前曲/索引不动
    return YES;
}

- (NSTimeInterval)currentPlaybackTime {
    if (self.localMode && self.localPlayer) return self.localPlayer.currentTime;
    if (!self.player) return 0.0;
    return CMTimeGetSeconds(self.player.currentTime);
}

#pragma mark - 音频会话（与游戏音效混音，不打断游戏）

- (void)ensureAudioSession {
    // v1.8.0 修复真机无声：游戏（MC）随时可能重设进程级音频会话（如 Ambient/SoloAmbient，
    // 会受静音键影响或独占混音），"仅配置一次"会被游戏覆盖 → 每次起播重新断言。
    // Playback+MixWithOthers：不受静音键影响，且不掐断游戏 BGM/音效。
    // v1.9.12d 回退 12b 的"会话跳过"优化：真机证实游戏会只停用会话而不改类别，
    // 类别比对漏检 → 音乐无声。出声优先级最高，回到 v1.8.0 起播必断言的已验证行为。
    AVAudioSession *se = [AVAudioSession sharedInstance];
    // r7：类别与选项已是目标值时不再重复 setCategory。
    // setCategory 会触发系统重配混音管线（数十毫秒级），切歌热路径上重复调用是可感知的卡顿源。
    NSError *catErr = nil;
    if (![se.category isEqualToString:AVAudioSessionCategoryPlayback] ||
        (se.categoryOptions & AVAudioSessionCategoryOptionMixWithOthers) == 0) {
        if (![se setCategory:AVAudioSessionCategoryPlayback
                  withOptions:AVAudioSessionCategoryOptionMixWithOthers error:&catErr]) {
            NSLog(@"[CalenorPlayer] AVAudioSession setCategory failed: %@", catErr.localizedDescription ?: @"unknown");
        }
    }
    NSError *actErr = nil;
    if (![se setActive:YES error:&actErr]) { // 每次起播仍断言：游戏可能只停用会话而不改类别
        NSLog(@"[CalenorPlayer] AVAudioSession setActive failed: %@", actErr.localizedDescription ?: @"unknown");
        CalenorPlaybackLog(@"AVAudioSession setActive failed: %@", actErr.localizedDescription ?: @"unknown");
    }
    _sessionConfigured = YES;
}

- (void)onInterruption:(NSNotification *)n {
    NSNumber *type = n.userInfo[AVAudioSessionInterruptionTypeKey];
    if ([type unsignedIntegerValue] == AVAudioSessionInterruptionTypeBegan) {
        [self pauseInternal];
    }
    // Ended 不自动恢复：用户自己点播放，避免游戏过程中突然出声
}

#pragma mark - 状态源写入（唯一出口）

- (void)pushState:(CalenorPlaybackState)state error:(NSString *)error {
    [CalenorPerfLog noteEnginePush]; // r6v2：推送频率计数（上游风暴检测）
    CalenorPerfScopeEnter(CalenorPerfModulePush, "engine.pushState");
    NSDictionary *t = self.currentTrack;
    NSString *artists = @"";
    id ar = t[@"ar"] ?: t[@"artists"];
    if ([ar isKindOfClass:[NSArray class]]) {
        NSMutableArray *names = [NSMutableArray array];
        for (id a in (NSArray *)ar) {
            if ([a isKindOfClass:[NSDictionary class]] && [a[@"name"] isKindOfClass:[NSString class]]) {
                [names addObject:a[@"name"]];
            }
        }
        artists = [names componentsJoinedByString:@"/"];
    }
    NSString *album = @"";
    NSString *cover = nil;
    id al = t[@"al"] ?: t[@"album"];
    if ([al isKindOfClass:[NSDictionary class]]) {
        album = [al[@"name"] isKindOfClass:[NSString class]] ? al[@"name"] : @"";
        NSString *pic = [al[@"picUrl"] isKindOfClass:[NSString class]] ? al[@"picUrl"] : nil;
        cover = pic.length ? [pic stringByAppendingString:@"?param=300y300"] : nil;
    }
    NSTimeInterval dur = 0;
    if (self.localMode && self.localPlayer && isfinite(self.localPlayer.duration) && self.localPlayer.duration > 0.0) {
        dur = self.localPlayer.duration; // B19：本地时长由 AVAudioPlayer 上报，进度语义不变
    } else if ([t[@"dt"] respondsToSelector:@selector(doubleValue)]) {
        dur = [t[@"dt"] doubleValue] / 1000.0;
    } else if ([t[@"duration"] respondsToSelector:@selector(doubleValue)]) {
        dur = [t[@"duration"] doubleValue] / 1000.0;
    }
    long long fee = [t[@"fee"] respondsToSelector:@selector(longLongValue)] ? [t[@"fee"] longLongValue] : 0;

    NSTimeInterval now = 0.0;
    if (self.localMode && self.localPlayer) now = self.localPlayer.currentTime;
    else if (self.player) now = CMTimeGetSeconds(self.player.currentTime);
    NSString *lyric = [self lyricAtTime:now];

    [[CalenorPlaybackStore shared] engineUpdate:@{
        @"trackId": @([t[@"id"] respondsToSelector:@selector(longLongValue)] ? [t[@"id"] longLongValue] : 0),
        @"title": [t[@"name"] isKindOfClass:[NSString class]] ? t[@"name"] : @"",
        @"artist": artists, @"album": album,
        @"coverURL": cover ?: [NSNull null],
        @"needsVip": @(fee == 1 || fee == 4),
        @"state": @(state),
        @"currentTime": @(now),
        @"duration": @(dur),
        @"currentLyric": lyric ?: [NSNull null],
        @"lyricLines": self.lyricLines ?: @[],
        @"lyricIndex": @(lyric ? self.lyricCursor : -1),
        @"lastError": error ?: [NSNull null],
        @"trackIndex": @(self.index), @"trackCount": @(self.queue.count),
        @"queueTitle": self.queueTitle ?: [NSNull null],
        @"streamLevel": self.streamLevel ?: [NSNull null],
        @"streamBitrate": @(self.streamBitrate),
        @"streamFormat": self.streamFormat ?: [NSNull null],
    }];
    CalenorPerfScopeExit(CalenorPerfModulePush, "engine.pushState");
    self.lastPushAt = CACurrentMediaTime(); // r6：看门狗时基——最近一次成功推送
}

// r6 歌词自愈看门狗：播放期间每秒检查一次，若 AVPlayer 的周期回调被游戏拥塞延迟超过 1.5 秒，
// 主动重推一次状态（重读 player.currentTime 即时值，游标自校正）。
// 播放停止即停表，零常驻开销；CommonModes 保证面板滚动/交互期间不冻结（与 CPS HUD 定时器同款策略）。
- (void)startLyricWatchdogIfNeeded {
    if (_watchdogTimer) return;
    __weak typeof(self) wself = self;
    _watchdogTimer = [NSTimer timerWithTimeInterval:1.0 target:wself selector:@selector(onLyricWatchdog:) userInfo:nil repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:_watchdogTimer forMode:NSRunLoopCommonModes];
}

- (void)onLyricWatchdog:(NSTimer *)t {
    if (t != _watchdogTimer) return;
    BOOL active = self.localMode ? (self.localPlayer && self.localPlayer.playing)
                                 : (self.player && self.player.rate > 0.0);
    if (!active) return; // 未在播：无需自愈
    if (CACurrentMediaTime() - self.lastPushAt < 1.5) return; // 周期回调健康
    [self pushState:CalenorPlaybackStatePlaying error:nil]; // 重读即时 currentTime，歌词/进度一次校正
}

- (void)stopLyricWatchdog {
    [_watchdogTimer invalidate];
    _watchdogTimer = nil;
}

// 1Hz 回调下游标推进：顺序播放 O(1) 摊销；seek 后重置游标由 seekTo 负责。
- (NSString *)lyricAtTime:(NSTimeInterval)t {
    if (self.lyricLines.count == 0) return nil;
    if (self.lyricCursor < 0) self.lyricCursor = 0;
    while (self.lyricCursor + 1 < (NSInteger)self.lyricLines.count &&
           [self.lyricLines[self.lyricCursor + 1][@"t"] doubleValue] <= t) self.lyricCursor++;
    while (self.lyricCursor > 0 && [self.lyricLines[self.lyricCursor][@"t"] doubleValue] > t) self.lyricCursor--;
    if ([self.lyricLines[self.lyricCursor][@"t"] doubleValue] > t) return nil; // 前奏期
    return self.lyricLines[self.lyricCursor][@"s"];
}

- (void)fetchLyricFor:(long long)sid {
    [self fetchLyricFor:sid retry:NO];
}

// v1.9.7：歌词到达立即推送——原实现干等下一个 1Hz 节拍，节拍丢失/延迟时
// 2D/3D 歌词与灵动岛会一直停在歌名占位（真机复现：拉一下 2D 歌词设置才恢复）。
// 另：解析为空（偶发接口抖动）1.5s 后静默重试一次，重试仍失败保持歌名占位。
- (void)fetchLyricFor:(long long)sid retry:(BOOL)retry {
    __weak typeof(self) wself = self;
    [[CalenorNemApi shared] lyric:sid completion:^(id result, NSError *error) {
        __strong typeof(wself) self = wself;
        if (!self) return;
        long long nowId = [self.currentTrack[@"id"] respondsToSelector:@selector(longLongValue)]
                          ? [self.currentTrack[@"id"] longLongValue] : 0;
        if (nowId != sid) return; // 切歌竞态丢弃
        id lrc = [result isKindOfClass:[NSDictionary class]] ? result[@"lrc"] : nil;
        NSString *lrcText = [lrc isKindOfClass:[NSDictionary class]] ? lrc[@"lyric"] : nil;
        // B18：LRC 文本解析挪到后台串行队列；主线程回包只做竞态检查、状态赋值与推送。
        CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
        dispatch_async(self.workQueue, ^{
            NSArray<NSDictionary *> *lines = CalenorXParseLRC(lrcText);
            NSTimeInterval ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0;
            dispatch_async(dispatch_get_main_queue(), ^{
                __strong typeof(wself) s2 = wself;
                if (!s2) return;
                long long curId = [s2.currentTrack[@"id"] respondsToSelector:@selector(longLongValue)]
                                  ? [s2.currentTrack[@"id"] longLongValue] : 0;
                if (curId != sid) return; // 后台解析期间已切歌：丢弃
                NSLog(@"[CalenorB18] LRC parse=%.2fms budget=16.7ms", ms);
                s2.lyricLines = lines;
                s2.lyricCursor = 0;
                [s2 pushNowState];
                if (lines.count == 0 && !retry) {
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                                   dispatch_get_main_queue(), ^{
                        __strong typeof(wself) s3 = wself;
                        if (!s3) return;
                        long long retryId = [s3.currentTrack[@"id"] respondsToSelector:@selector(longLongValue)]
                                            ? [s3.currentTrack[@"id"] longLongValue] : 0;
                        if (retryId == sid) [s3 fetchLyricFor:sid retry:YES];
                    });
                }
            });
        });
    }];
}

- (void)pushNowState {
    CalenorPlaybackState st = CalenorPlaybackStateIdle;
    if (self.localMode) {
        st = (self.localPlayer && self.localPlayer.playing) ? CalenorPlaybackStatePlaying : CalenorPlaybackStatePaused;
    } else if (self.player) {
        // A2：与 1Hz 观察者同一口径——以起播意图为准，缓冲期 rate==0 不再误判为 Paused
        st = self.wantsPlay ? CalenorPlaybackStatePlaying : CalenorPlaybackStatePaused;
    }
    [self pushState:st error:nil];
}

- (NSString *)localPathOfTrack:(NSDictionary *)track {
    if (![track isKindOfClass:[NSDictionary class]]) return nil;
    id p = track[@"localPath"];
    if (![p isKindOfClass:[NSString class]] || [p length] == 0) return nil;
    return p;
}

// B19：本地文件播放。准备/解码在后台队列；主线程只做 AVAudioPlayer 挂载、播放与状态推送。
- (void)startLocalTrackWithPath:(NSString *)path generation:(NSUInteger)generation {
    [self detachCurrentItemForReuse];
    self.localMode = NO;
    if (self.localPlayer) {
        [self.localPlayer stop];
        self.localPlayer.delegate = nil;
        self.localPlayer = nil;
    }
    [self ensureAudioSession];

    NSURL *fileURL = [NSURL fileURLWithPath:path];
    if (![[NSFileManager defaultManager] fileExistsAtPath:path]) {
        self.loading = NO; // A4：本地加载失败释放幂等闸
        [self pushState:CalenorPlaybackStateFailed error:@"本地文件不存在，或已被移动到其他位置"];
        return;
    }
    if (CalenorLocalPathIsFlac(path)) {
        self.loading = NO; // A4：本地加载失败释放幂等闸
        [self pushState:CalenorPlaybackStateFailed error:@"该音频格式暂不支持（FLAC），已跳过本地播放"];
        return;
    }
    if (!CalenorLocalPathIsSupported(path)) {
        self.loading = NO; // A4：本地加载失败释放幂等闸
        [self pushState:CalenorPlaybackStateFailed error:@"该音频格式暂不支持（当前仅支持 MP3 / M4A / WAV / AAC）"];
        return;
    }

    NSString *trackPath = [path copy];
    __weak typeof(self) wself = self;
    CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
    dispatch_async(self.workQueue, ^{
        NSError *prepareError = nil;
        AVAudioPlayer *player = [[AVAudioPlayer alloc] initWithContentsOfURL:fileURL error:&prepareError];
        BOOL prepared = player ? [player prepareToPlay] : NO;
        NSTimeInterval ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0;
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(wself) self = wself;
            if (!self) return;
            if (generation != self.loadGeneration) return; // R47：已被更新一次切歌取代，丢弃旧准备结果
            if (![[self localPathOfTrack:self.currentTrack] isEqualToString:trackPath]) return; // 切歌竞态丢弃
            NSLog(@"[CalenorB18] local AVAudioPlayer prepare=%.2fms budget=16.7ms supported=%d", ms, prepared);
            if (!player || !prepared) {
                self.loading = NO; // A4：本地解码失败释放幂等闸
                NSString *reason = prepareError.localizedDescription.length ? prepareError.localizedDescription : @"格式暂不支持";
                [self pushState:CalenorPlaybackStateFailed error:[NSString stringWithFormat:@"本地音频无法解码：%@", reason]];
                return;
            }
            player.delegate = self;
            player.volume = CalenorBalancedMusicGain(self.musicVol);
            self.localPlayer = player;
            self.localMode = YES;
            self.loading = NO; // A4：本地起播完成释放幂等闸
            [player play];
            [self reapplySoundTuning]; // R27 J2：新建 AVAudioPlayer 的 rate 恒为 1.0，起播后补回档位
            [self pushState:CalenorPlaybackStatePlaying error:nil];
            [self startLyricWatchdogIfNeeded];
            if (self.pendingSeek > 0.5) {
                player.currentTime = self.pendingSeek;
                self.pendingSeek = 0.0;
            }
            // 本地曲目没有网络歌词：不再请求 lyric/songURLs。
        });
    });
}

#pragma mark - 队列播放

// R47：判断即将起播的曲目是否全部来自当前漫游队列（Dango 漫游歌单页点歌/切歌）。
// 是 → 保留持续漫游供曲，不打断；否 → 视为外部队列，自动退出持续漫游，避免 roam 预取污染普通队列。
- (BOOL)tracksBelongToCurrentRoamQueue:(NSArray<NSDictionary *> *)tracks {
    if (![tracks isKindOfClass:[NSArray class]] || tracks.count == 0 || self.queue.count == 0) return NO;
    NSMutableSet<NSNumber *> *curIds = [NSMutableSet setWithCapacity:self.queue.count];
    for (id t in self.queue) {
        if (![t isKindOfClass:[NSDictionary class]]) continue;
        id sid = ((NSDictionary *)t)[@"id"];
        if ([sid respondsToSelector:@selector(longLongValue)]) [curIds addObject:@([sid longLongValue])];
    }
    if (curIds.count == 0) return NO;
    for (id t in tracks) {
        if (![t isKindOfClass:[NSDictionary class]]) return NO;
        id sid = ((NSDictionary *)t)[@"id"];
        if (![sid respondsToSelector:@selector(longLongValue)]) return NO;
        if (![curIds containsObject:@([sid longLongValue])]) return NO;
    }
    return YES;
}

- (void)startQueue:(NSArray<NSDictionary *> *)tracks startIndex:(NSInteger)index queueTitle:(NSString *)queueTitle {
    self.queue = tracks;
    self.queueTitle = queueTitle;
    self.index = MAX(0, MIN(index, (NSInteger)tracks.count - 1));
    self.earlyEndRetries = 0;
    [self loadCurrent];
}

- (void)playQueue:(NSArray<NSDictionary *> *)tracks startIndex:(NSInteger)index queueTitle:(NSString *)queueTitle {
    // R107：切歌/切队列不再覆盖用户音量（全局记住当前音量）
    if (![tracks isKindOfClass:[NSArray class]] || tracks.count == 0) return;
    CalenorRoamQueue *roam = [CalenorRoamQueue shared];
    if (roam.active) {
        // 仅当队列标题仍属漫游且曲目全部来自当前漫游队列（Dango 漫游歌单页点歌/切歌）才保留持续供曲。
        BOOL roamTitle = [queueTitle isKindOfClass:[NSString class]] && [queueTitle rangeOfString:@"私人漫游"].location != NSNotFound;
        if (roamTitle && [self tracksBelongToCurrentRoamQueue:tracks]) {
            self.roamQueueOwned = YES;
        } else {
            self.roamQueueOwned = NO;
            [roam stop]; // 外部队列起播：退出持续漫游（同时恢复 loopQueue=YES）
        }
    } else {
        self.roamQueueOwned = NO;
    }
    [self startQueue:tracks startIndex:index queueTitle:queueTitle];
}

// R47：漫游供曲方专用起播入口（不走上面的外部退出逻辑，避免自己停掉自己）。
- (void)playRoamQueue:(NSArray<NSDictionary *> *)tracks startIndex:(NSInteger)index queueTitle:(NSString *)queueTitle {
    // R107：漫游起播同样保持用户音量
    if (![tracks isKindOfClass:[NSArray class]] || tracks.count == 0) return;
    self.roamQueueOwned = YES;
    [self startQueue:tracks startIndex:index queueTitle:queueTitle];
}

// v1.9.4：音质档位切换后立即重载当前曲。loadCurrent 会重拉 song/enhance/player/url/v1
// （level=当前 music_quality），成功起播后按 pendingSeek 恢复进度。
- (void)replayCurrentTrack {
    if (self.currentTrack == nil || self.queue.count == 0) return;
    CalenorPlaybackStore *st = [CalenorPlaybackStore shared];
    NSTimeInterval pos = 0.0;
    if (st.state == CalenorPlaybackStatePlaying || st.state == CalenorPlaybackStatePaused) {
        pos = st.currentTime;
    }
    self.pendingSeek = (pos > 0.5) ? pos : 0.0;
    self.earlyEndRetries = 0;
    [self loadCurrent];
}

- (void)loadCurrent {
    if (self.index < 0 || self.index >= (NSInteger)self.queue.count) return;
    // R47：不再因 loading==YES 直接 return（旧实现加载中切歌会丢掉新索引，旧曲回调落地后把上一首再播一遍）。
    // 改为递增代际：新请求接管 loading；旧 songURLs/本地准备回调按代际 + trackId 双重校验后丢弃。
    self.loadGeneration++;
    NSUInteger gen = self.loadGeneration;
    self.loading = YES;       // A4：进入即置位，回调成功/失败/起播后释放
    self.wantsPlay = YES;     // A2：起播路径，置起播意图
    self.currentTrack = self.queue[self.index];
    self.streamLevel = nil; // [新增-AUDIO] 避免新曲显示上一首的实际码率
    self.streamBitrate = 0;
    self.streamFormat = nil;
    self.lyricLines = nil; // 清空上一首歌词，避免新曲未加载时错配
    self.lyricCursor = 0;
    // r7：切歌只替换 item，不销毁/重建 AVPlayer、周期观察者与音频管线。
    // 旧实现每首歌 new 一个 AVPlayer → 渲染与音频图反复拆建，是“切歌后掉到 80fps 且回不去”的主要嫌疑。
    [self detachCurrentItemForReuse];
    [self pushState:CalenorPlaybackStateLoading error:nil];

    CalenorPlaybackLog(@"loadCurrent idx=%ld sid=%@ name=%@ local=%@", (long)self.index, self.currentTrack[@"id"] ?: @"?", self.currentTrack[@"name"] ?: @"?", [self localPathOfTrack:self.currentTrack].length ? @"YES" : @"NO");
    NSString *localPath = [self localPathOfTrack:self.currentTrack];
    if (localPath.length) {
        [self startLocalTrackWithPath:localPath generation:gen];
        return;
    }

    long long sid = [self.currentTrack[@"id"] respondsToSelector:@selector(longLongValue)]
                    ? [self.currentTrack[@"id"] longLongValue] : 0;
    if (sid <= 0) {
        self.loading = NO; // A4：无效曲目释放幂等闸
        [self pushState:CalenorPlaybackStateFailed error:@"曲目信息无效"];
        return;
    }

    __weak typeof(self) wself = self;
    [[CalenorNemApi shared] songURLs:@[@(sid)] completion:^(id result, NSError *error) {
        __strong typeof(wself) self = wself;
        if (!self || self.currentTrack == nil) return;
        if (gen != self.loadGeneration) return; // R47：已被更新一次切歌取代，丢弃旧结果（不碰 loading / 播放器）
        // 切歌竞态防护：回调到达时已不是同一首 → 丢弃
        long long nowId = [self.currentTrack[@"id"] respondsToSelector:@selector(longLongValue)]
                          ? [self.currentTrack[@"id"] longLongValue] : 0;
        if (nowId != sid) return;
        if (error) {
            self.loading = NO; // A4：fetch 失败释放幂等闸
            CalenorPlaybackLog(@"songURLs error sid=%lld: %@", sid, error.localizedDescription);
            [self pushState:CalenorPlaybackStateFailed error:error.localizedDescription];
            return;
        }
        // B18：songURLs 结果字段抽取挪到后台串行队列；回主线程后只做状态赋值与起播。
        dispatch_async(self.workQueue, ^{
            NSString *url = nil;
            NSString *level = nil, *format = nil;
            long long bitrate = 0;
            long long code = -1;
            if ([result isKindOfClass:[NSArray class]]) {
                for (id item in (NSArray *)result) {
                    if (![item isKindOfClass:[NSDictionary class]]) continue;
                    if ([item[@"id"] respondsToSelector:@selector(longLongValue)] &&
                        [item[@"id"] longLongValue] == sid) {
                        code = [item[@"code"] respondsToSelector:@selector(longLongValue)] ? [item[@"code"] longLongValue] : -1;
                        url = [item[@"url"] isKindOfClass:[NSString class]] ? item[@"url"] : nil;
                        level = [item[@"level"] isKindOfClass:[NSString class]] ? item[@"level"] : nil;
                        format = [item[@"type"] isKindOfClass:[NSString class]] ? item[@"type"] : nil;
                        bitrate = [item[@"br"] respondsToSelector:@selector(longLongValue)] ? [item[@"br"] longLongValue] : 0;
                        break;
                    }
                }
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                __strong typeof(wself) s2 = wself;
                if (!s2 || s2.currentTrack == nil) return;
                if (gen != s2.loadGeneration) return; // R47：后台抽取期间已被更新一次切歌取代
                long long retryId = [s2.currentTrack[@"id"] respondsToSelector:@selector(longLongValue)]
                                    ? [s2.currentTrack[@"id"] longLongValue] : 0;
                if (retryId != sid) return; // 后台抽取期间已切歌：丢弃
                if (code == 200 && url.length) {
                    CalenorPlaybackLog(@"songURLs ok sid=%lld code=%lld level=%@ type=%@ br=%lld host=%@", sid, code, level ?: @"?", format ?: @"?", bitrate, [NSURL URLWithString:url].host ?: @"?");
                    s2.streamLevel = level;
                    s2.streamBitrate = bitrate;
                    s2.streamFormat = format;
                    [s2 startPlayerWithURL:url]; // A4：起播完成后在 startPlayerWithURL 内释放幂等闸
                } else {
                    s2.loading = NO; // A4：无版权/需付费释放幂等闸
                    CalenorPlaybackLog(@"songURLs fail sid=%lld code=%lld urlLen=%lu", sid, code, (unsigned long)url.length);
                    // 无版权/需付费：如实提示（带服务端 code 便于排查），绝不绕过
                    [s2 pushState:CalenorPlaybackStateFailed
                            error:[NSString stringWithFormat:@"该曲目暂不可播（无版权或需会员，code %lld），已如实标注", code]];
                }
            });
        });
    }];
}

// [修复-AUDIO] 0~100% 用户音量映射到更平缓的增益，100% 保留游戏音效余量。
static inline CGFloat CalenorBalancedMusicGain(CGFloat value) {
    value = MAX(0.0, MIN(1.0, value));
    return (CGFloat)pow(value, 1.35) * 0.72;
}

// R107：音量重构——主线程只更新目标值（UI 立即跟手），AVPlayer/AVAudioPlayer.volume 写入
// 全部丢到串行后台队列并按 ~20Hz 合并；松手 force 强制落最终值并写 NSUserDefaults。
// 旧实现主线程 40Hz 直接写 player.volume，且拖事件被限频丢弃时 UI 读回旧值 → 拖动卡顿/回弹。
- (void)enqueueAudioVolumeWrite:(CGFloat)v force:(BOOL)force {
    v = MAX(0.0, MIN(1.0, v));
    CGFloat gain = CalenorBalancedMusicGain(v);
    AVPlayer *remote = self.player;
    AVAudioPlayer *local = self.localPlayer;
    dispatch_queue_t q = self.volumeQueue;
    __weak typeof(self) wself = self;
    dispatch_async(q, ^{
        __strong typeof(wself) self = wself;
        if (!self) return;
        CFTimeInterval now = CACurrentMediaTime();
        if (!force && now - self.lastVolumeWriteTs < 0.05) return; // 约 20Hz 上限
        self.lastVolumeWriteTs = now;
        CFTimeInterval t0 = CACurrentMediaTime();
        if (remote && fabs(remote.volume - gain) > 0.002) remote.volume = gain;
        if (local && fabs(local.volume - gain) > 0.002) local.volume = gain;
        CalenorPerfVolumeAudioWrite((CACurrentMediaTime() - t0) * 1000.0);
    });
}
- (void)applyMusicVolumeLiveThrottled:(CGFloat)v force:(BOOL)force {
    v = MAX(0.0, MIN(1.0, v));
    // 目标值在主线程同步更新：任何 getter/UI 当帧就能读到最新值（跟手、不回弹）。
    self.musicVol = v;
    [self enqueueAudioVolumeWrite:v force:force];
}
- (void)applyMusicVolumeLive:(CGFloat)v {
    v = MAX(0.0, MIN(1.0, v));
    self.musicVol = v;
    [self enqueueAudioVolumeWrite:v force:YES];
}
- (void)persistMusicVolume {
    CGFloat v = MAX(0.0, MIN(1.0, self.musicVol));
    [self enqueueAudioVolumeWrite:v force:YES]; // 确保最后一小段音量真正落到播放器
    [[NSUserDefaults standardUserDefaults] setFloat:(float)v forKey:@"yx_music_vol"];
}
- (void)setMusicVolume:(CGFloat)v {
    [self applyMusicVolumeLive:v];
    [self persistMusicVolume];
}
- (CGFloat)musicVolume {
    // R99：0 是合法音量（拖到最左=静音）；R107：主线程同步目标值，拖动零滞后。
    return MAX(0.0, MIN(1.0, self.musicVol));
}

- (void)reloadAudioEffects {
    CalenorConfig *cfg = [CalenorConfig shared];
    atomic_store_explicit(&g_yxPreset, (int32_t)[cfg integerForKey:@"music_sound_preset" default:0], memory_order_relaxed);
    atomic_store_explicit(&g_yxSpatial, [cfg boolForKey:@"music_spatial_on" default:NO] ? 1 : 0, memory_order_relaxed);
    atomic_store_explicit(&g_yxEnvironment, (int32_t)[cfg integerForKey:@"music_spatial_env" default:0], memory_order_relaxed);
    atomic_store_explicit(&g_yxSpatialStrength,
                          (float)MAX(0.0, MIN(1.0, [cfg floatForKey:@"music_spatial_strength" default:0.55])),
                          memory_order_relaxed);
}

#pragma mark - R27 J2：变速 / 音调联动

// 已知做不到（如实说明，不做假实现）：独立半音移调（semitones≠0 且 linked=NO）AVPlayer 不支持。
// AVPlayer 只有「音调跟速度」(.varispeed) 和「变速不变调」(.timeDomain) 两条路；
// 要真做独立移调必须换 AVAudioEngine + AVAudioUnitTimePitch 重接整条音频管线，是独立工程。
// 因此 UI 上「音调」滑杆在 linked=NO 时仍可拖，但不产生实际移调效果。

// 冷启动从 CalenorConfig 回读全局档（只读一次；之后以 DgTuneUpdate 推来的值为准）。
- (void)loadSoundTuningFromConfigIfNeeded {
    if (self.tuneLoaded) return;
    // 先落安全默认 1.0：配置键缺失/配置未初始化时不能再把 tuneSpeed 留在 0。
    self.tuneSpeed = 1.0;
    self.tunePitchFollows = NO;
    self.tuneLoaded = YES;
    id root = [[CalenorConfig shared] objectForKey:@"dango_sound_tuning" default:nil];
    if (![root isKindOfClass:[NSDictionary class]]) return;
    id g = ((NSDictionary *)root)[@"global"];
    if (![g isKindOfClass:[NSDictionary class]]) return;
    id sp = ((NSDictionary *)g)[@"speed"];
    id li = ((NSDictionary *)g)[@"linked"];
    CGFloat speed = [sp isKindOfClass:[NSNumber class]] ? (CGFloat)[sp doubleValue] : 1.0;
    BOOL linked = [li isKindOfClass:[NSNumber class]] ? [li boolValue] : NO;
    if (!isfinite(speed) || speed <= 0.0) speed = 1.0;
    self.tuneSpeed = MIN(2.0, MAX(0.5, speed)); // 与 CalenorDangoBar DgClampSpeed 同区间
    self.tunePitchFollows = linked;
}

// R27 J2：把当前变速/音调档位真正落到两条播放路径上。
// 必须在每次起播之后重放——AVPlayer 的 play 会把 rate 复位成 1.0，AVAudioPlayer 新建时 rate 也是 1.0。
- (void)reapplySoundTuning {
    [self loadSoundTuningFromConfigIfNeeded];
    CGFloat speed = self.tuneSpeed;
    // 防御脏配置/未初始化：rate 只能落在 0.5–2.0，绝不允许 0（0 会让 AVPlayer/AVAudioPlayer 静音停住）。
    if (!isfinite(speed) || speed <= 0.0) {
        speed = 1.0;
        self.tuneSpeed = 1.0;
    }
    speed = MIN(2.0, MAX(0.5, speed));
    self.tuneSpeed = speed;
    // 远程路径：AVPlayer.rate。
    // 只在「正在播放」时写 rate——AVPlayer 语义下，暂停态写 rate 会立刻起播（不是保存待用）。
    if (self.player) {
        AVPlayerItem *item = self.player.currentItem;
        if (item) {
            item.audioTimePitchAlgorithm = self.tunePitchFollows ? AVAudioTimePitchAlgorithmVarispeed
                                                                 : AVAudioTimePitchAlgorithmTimeDomain;
        }
        if (self.player.rate > 0.0) self.player.rate = (float)speed;
    }
    // 本地路径：AVAudioPlayer.rate。必须先 enableRate = YES，否则 rate 被忽略、恒为 1.0。
    if (self.localPlayer) {
        self.localPlayer.enableRate = YES;
        if (self.localPlayer.isPlaying) self.localPlayer.rate = (float)speed;
    }
}

// R27 J2：设置页拖动/开关后由 CalenorDangoBar DgTuneUpdate 调入（落盘之后立刻推给引擎）。
- (void)applySoundTuningSpeed:(CGFloat)speed pitchFollowsSpeed:(BOOL)linked {
    if (!isfinite(speed) || speed <= 0.0) speed = 1.0;
    self.tuneSpeed = MIN(2.0, MAX(0.5, speed));
    self.tunePitchFollows = linked;
    self.tuneLoaded = YES; // 用户已显式设置，不再需要回读配置
    [self reapplySoundTuning];
}

- (void)startPlayerWithURL:(NSString *)urlString {
    // v1.8.0：部分 CDN 链接仍是 http://，宿主 App 的 ATS 可能拦截明文媒体加载导致无声 → 升级 https。
    if ([urlString hasPrefix:@"http://"]) {
        NSString *up = [@"https://" stringByAppendingString:[urlString substringFromIndex:7]];
        urlString = up;
    }
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url) {
        self.loading = NO; // A4：地址无效释放幂等闸
        [self pushState:CalenorPlaybackStateFailed error:@"播放地址无效"];
        return;
    }
    CalenorPlaybackLog(@"startPlayer host=%@ path=%@", url.host ?: @"?", url.path ?: @"?");
    [self ensureAudioSession]; // 每次起播重新断言（游戏可能覆盖音频会话类别）
    AVPlayerItem *item = [AVPlayerItem playerItemWithURL:url];
    // r6：先清上一曲的 item 结束监听（旧实现逐曲累积注册，长会话泄漏成百条目）
    [[NSNotificationCenter defaultCenter] removeObserver:self name:AVPlayerItemDidPlayToEndTimeNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(onItemDidEnd:)
                                                 name:AVPlayerItemDidPlayToEndTimeNotification object:item];
    // A2：仅挂当前 item 的 status KVO 与失败通知；切歌在 detachCurrentItemForReuse 中移除，绝不残留。
    [item addObserver:self forKeyPath:@"status" options:NSKeyValueObservingOptionNew
               context:&CalenorPlayerStatusKVOContext];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(onItemFailed:)
                                                 name:AVPlayerItemFailedToPlayToEndTimeNotification object:item];
    // r7：播放器只创建一次，后续切歌用 replaceCurrentItem 复用整条渲染/音频管线。
    if (!self.player) {
        self.player = [AVPlayer playerWithPlayerItem:item];
    } else {
        [self.player replaceCurrentItemWithPlayerItem:item];
    }
    self.player.volume = CalenorBalancedMusicGain(self.musicVol); // [修复-AUDIO] 换歌保持平衡曲线
    self.wantsPlay = YES; // A2：起播意图（loadCurrent 已置位，此处兜底）
    // r8.1 P5①：进度回调固定 1Hz；0.1s 一拍会在激活态每 100ms 构造完整快照并触发 UI 刷新。
    __weak typeof(self) wself = self;
    if (!self.timeObserver) // r7：周期观察者只挂一次（旧实现每曲各挂一个，累积到同一 player 上）
    self.timeObserver = [self.player addPeriodicTimeObserverForInterval:CMTimeMake(1, 1)
                                                                  queue:dispatch_get_main_queue()
                                                             usingBlock:^(CMTime t) {
        __strong typeof(wself) self = wself;
        if (!self) return;
        // A2：以起播意图为准——缓冲期 item 未 ready、rate==0 时不再裸用 rate>0 误推 Paused
        CalenorPlaybackState st = self.wantsPlay ? CalenorPlaybackStatePlaying : CalenorPlaybackStatePaused;
        [self pushState:st error:nil];
    }];
    [self.player play];
    [self reapplySoundTuning]; // R27 J2：play 会把 rate 复位成 1.0，起播后立刻补回档位
    self.loading = NO; // A4：起播完成释放幂等闸
    [self pushState:CalenorPlaybackStatePlaying error:nil];
    [self startLyricWatchdogIfNeeded]; // r6：起播挂歌词自愈看门狗（幂等；暂停/停止时停表）
    if (self.pendingSeek > 0.5) { // v1.9.4：音质切换重载后恢复进度
        CMTime seekT = CMTimeMakeWithSeconds(self.pendingSeek, 600);
        [self.player seekToTime:seekT toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero
                  completionHandler:^(__unused BOOL fin) {}]; // API nonnull：空 block 占位
        self.pendingSeek = 0.0;
    }
    long long sid = [self.currentTrack[@"id"] respondsToSelector:@selector(longLongValue)]
                    ? [self.currentTrack[@"id"] longLongValue] : 0;
    [self fetchLyricFor:sid]; // 歌词失败静默降级，不影响播放
    [self attachAudioTapAsyncToItem:item]; // A5 音频联动：异步挂 tap（同步取轨会卡主线程，见方法注释）
}

// v1.9.0 修复「自动切下一首时游戏卡一下」：原实现用同步 [asset tracksWithMediaType:] 取音频轨，
// 自动连播恰在主线程执行 → 等待轨道元数据加载造成可感知卡顿。改为异步加载完成后回主线程挂 tap；
// tap 挂载晚于 play 亦可生效（audioMix 动态应用），失败静默降级为无歌词联动，不影响播放。
- (void)attachAudioTapAsyncToItem:(AVPlayerItem *)item {
    __weak typeof(self) wself = self;
    void (^attach)(AVAssetTrack *) = ^(AVAssetTrack *audioTrack) {
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(wself) self = wself;
            if (!self || !audioTrack || self.player.currentItem != item) return; // 已切歌，丢弃
            @try {
                MTAudioProcessingTapCallbacks cb;
                cb.version = kMTAudioProcessingTapCallbacksVersion_0;
                cb.clientInfo = calloc(1, sizeof(CalenorXTapStorage)); // [修复-AUDIO] Prepare/Finalize 的完整生命周期存储
                cb.init = CalenorXTapInit;
                cb.finalize = CalenorXTapFinalize;
                cb.prepare = CalenorXTapPrepare;
                cb.unprepare = CalenorXTapUnprepare;
                cb.process = CalenorXTapProcess;
                MTAudioProcessingTapRef tap = NULL;
                if (MTAudioProcessingTapCreate(kCFAllocatorDefault, &cb,
                                               kMTAudioProcessingTapCreationFlag_PostEffects, &tap) == noErr && tap) {
                    AVMutableAudioMixInputParameters *params =
                        [AVMutableAudioMixInputParameters audioMixInputParametersWithTrack:audioTrack];
                    params.audioTapProcessor = tap;
                    AVMutableAudioMix *mix = [AVMutableAudioMix audioMix];
                    mix.inputParameters = @[params];
                    item.audioMix = mix;
                    [self reloadAudioEffects]; // [新增-AUDIO] 当前配置同步到实时 DSP
                    CFRelease(tap); // audioMix 已持有
                } else {
                    free(cb.clientInfo); // [修复-AUDIO] 创建失败不泄漏 Tap 存储
                }
            } @catch (__unused NSException *e) { /* tap 挂载失败仅失去联动，不影响播放 */ }
        });
    };
    // 注：iOS15+ 的 loadTracksOfMediaType: 在当前工具链 SDK 未声明，统一走
    // loadValuesAsynchronouslyForKeys（全版本可用，iOS15+ 有弃用警告已压掉；行为等价且不在主线程取轨）。
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    [item.asset loadValuesAsynchronouslyForKeys:@[@"tracks"] completionHandler:^{
        AVAssetTrack *track = nil;
        @try { track = [[item.asset tracksWithMediaType:AVMediaTypeAudio] firstObject]; }
        @catch (__unused NSException *e) {}
        attach(track);
    }];
#pragma clang diagnostic pop
}

- (void)onItemDidEnd:(NSNotification *)n {
    self.wantsPlay = NO; // A2：结束路径清起播意图（后续 next/重载会经 loadCurrent 重新置位）
    AVPlayerItem *item = self.player.currentItem;
    // 分支一：只认当前 item（旧 item 的结束通知直接忽略，不切歌）
    if (n.object != item) {
        NSLog(@"[CalenorPlayer] 结束通知来自旧 item，忽略 index=%ld", (long)self.index);
        return;
    }
    NSTimeInterval dur = CMTimeGetSeconds(item.duration);
    NSTimeInterval pos = CMTimeGetSeconds(self.player.currentTime);
    // 分支二：明显提前结束（离应有结尾还差 1.5s 以上，且已有可恢复进度）→ 重载当前曲并恢复进度。
    // R47：加 pos > 0.5 与同曲最多 2 次重载护栏，避免异常时长/异常流反复触发「提前结束」时
    // 同一首从断点/开头无限重播；超过护栏按正常结束走 next()。
    if (isfinite(dur) && dur > 0.0 && pos > 0.5 && pos + 1.5 < dur && self.earlyEndRetries < 2) {
        self.earlyEndRetries++;
        NSLog(@"[CalenorPlayer] 提前结束，重载当前曲 index=%ld pos=%.2f dur=%.2f retry=%ld",
              (long)self.index, pos, dur, (long)self.earlyEndRetries);
        [self reloadCurrentForEarlyEndAt:pos];
        return;
    }
    // 分支三：2s 幂等闸，重复通知不连跳两首
    if (CACurrentMediaTime() - self.lastAutoNextAt < 2.0) {
        NSLog(@"[CalenorPlayer] 重复结束通知被幂等闸拦截 index=%ld", (long)self.index);
        return;
    }
    self.earlyEndRetries = 0;
    self.lastAutoNextAt = CACurrentMediaTime();
    NSLog(@"[CalenorPlayer] 正常播完，自动下一首 index=%ld pos=%.2f dur=%.2f", (long)self.index, pos, dur);
    [self next];
}

// r23：提前结束 → 重载当前曲并从断点恢复（不经过下一首）
- (void)reloadCurrentForEarlyEndAt:(NSTimeInterval)pos {
    self.pendingSeek = (pos > 0.5) ? pos : 0.0;
    [self loadCurrent];
}

// A2：当前 item status KVO。仅当前 item 回调生效；旧 item 的回调直接忽略。
- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object
                        change:(NSDictionary<NSKeyValueChangeKey,id> *)change context:(void *)context {
    if (context != &CalenorPlayerStatusKVOContext) {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
        return;
    }
    if (![object isKindOfClass:[AVPlayerItem class]]) return;
    AVPlayerItem *item = (AVPlayerItem *)object;
    if (item != self.player.currentItem) return; // 旧 item：已切歌，忽略
    if (![keyPath isEqualToString:@"status"]) return;
    switch (item.status) {
        case AVPlayerItemStatusReadyToPlay:
            // 网络 item 未 ready 时首波 play 不一定生效；ready 后若仍意图播放且 rate==0 → 补 play
            CalenorPlaybackLog(@"item ready rate=%.2f wants=%d dur=%.1f", self.player.rate, self.wantsPlay ? 1 : 0, CMTimeGetSeconds(item.duration));
            if (self.wantsPlay && self.player.rate == 0.0) {
                [self.player play];
                [self reapplySoundTuning]; // R27 J2：补起播后补回变速档位
                [self pushState:CalenorPlaybackStatePlaying error:nil];
            }
            break;
        case AVPlayerItemStatusFailed: {
            self.wantsPlay = NO;
            NSString *msg = item.error.localizedDescription.length ? item.error.localizedDescription : @"音频加载失败";
            CalenorPlaybackLog(@"item failed: %@", msg);
            [self pushState:CalenorPlaybackStateFailed error:msg];
            break;
        }
        case AVPlayerItemStatusUnknown:
        default:
            break;
    }
}

// A2：当前 item 播放失败通知（FailedToPlayToEndTime），旧 item 通知忽略。
- (void)onItemFailed:(NSNotification *)n {
    if (![n.object isKindOfClass:[AVPlayerItem class]]) return;
    AVPlayerItem *item = (AVPlayerItem *)n.object;
    if (item != self.player.currentItem) return;
    self.wantsPlay = NO;
    NSError *err = n.userInfo[AVPlayerItemFailedToPlayToEndTimeErrorKey];
    NSString *msg = err.localizedDescription.length ? err.localizedDescription : @"音频播放失败";
    [self pushState:CalenorPlaybackStateFailed error:msg];
}

// A3：播完后停在结尾再点播放，AVPlayer 不会自动重播；play 前若距结尾 ≤0.3s 先回开头。
- (void)seekToZeroIfAtEnd {
    AVPlayerItem *item = self.player.currentItem;
    if (!item) return;
    NSTimeInterval dur = CMTimeGetSeconds(item.duration);
    NSTimeInterval pos = CMTimeGetSeconds(self.player.currentTime);
    if (isfinite(dur) && dur > 0.0 && pos + 0.3 >= dur) {
        [self.player seekToTime:kCMTimeZero toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero
               completionHandler:^(__unused BOOL fin) {}];
    }
}

// R47：非循环队列（持续漫游）停在最后一首结尾时，点播放应尝试续批/下一首，
// 而不是把最后一首从头再播一遍（旧行为在续批失败/未到时表现为「反复播放同一首歌」）。
- (BOOL)atNonLoopQueueEnd {
    if (self.loopQueue || self.queue.count == 0) return NO;
    if (self.index < (NSInteger)self.queue.count - 1) return NO;
    NSTimeInterval dur = 0.0, pos = 0.0;
    if (self.localMode && self.localPlayer) {
        dur = self.localPlayer.duration;
        pos = self.localPlayer.currentTime;
    } else if (self.player.currentItem) {
        dur = CMTimeGetSeconds(self.player.currentItem.duration);
        pos = CMTimeGetSeconds(self.player.currentTime);
    }
    return isfinite(dur) && dur > 0.0 && pos + 0.3 >= dur;
}

- (void)togglePlayPause {
    if (self.localMode && self.localPlayer) {
        if (self.localPlayer.playing) [self pauseInternal];
        else {
            if ([self atNonLoopQueueEnd]) { [self next]; return; }
            [self.localPlayer play];
            [self reapplySoundTuning]; // R27 J2：恢复播放后补回变速档位
            [self pushState:CalenorPlaybackStatePlaying error:nil];
        }
        return;
    }
    // A1：player 存在但 currentItem==nil（detach 后异步拉 URL 间隙，或拉取失败 code!=200）不再静默 [player play] 空操作。
    if (!self.player || !self.player.currentItem) {
        if (self.queue.count > 0 && self.index >= 0) {
            if (self.loading) return; // R47：切歌加载中，等待在飞请求完成，避免重复请求/重复起播
            [self loadCurrent]; // 有队列且索引有效：走恢复/重载路径
        } else if (self.queue.count > 0) {
            [self pushState:CalenorPlaybackStateFailed error:@"曲目索引无效，请重新选择曲目"];
        } else {
            [self pushState:CalenorPlaybackStateIdle error:nil]; // 无队列：回到空闲态，不静默 return
        }
        return;
    }
    if (self.player.rate > 0) {
        [self pauseInternal];
    } else {
        if ([self atNonLoopQueueEnd]) { [self next]; return; }
        [self seekToZeroIfAtEnd]; // A3：停在结尾先回开头，避免重播死路
        self.wantsPlay = YES;     // A2：起播路径置意图
        [self.player play];
        [self reapplySoundTuning]; // R27 J2：play 会把 rate 复位成 1.0，恢复播放后补回档位
        [self pushState:CalenorPlaybackStatePlaying error:nil];
    }
}

- (void)pauseInternal {
    self.wantsPlay = NO; // A2：结束路径清起播意图
    if (self.localMode && self.localPlayer) [self.localPlayer pause];
    [self.player pause];
    [self stopLyricWatchdog]; // r6：暂停停表（下一次起播再挂）
    [self pushState:CalenorPlaybackStatePaused error:nil];
}

- (void)next {
    if (self.queue.count == 0) return;
    self.earlyEndRetries = 0;
    NSInteger count = (NSInteger)self.queue.count;
    if (!self.loopQueue) {
        // 非循环：已是最后一首则不回绕到第 0 首。清起播意图并就地暂停，index 停在最后一首；
        // 主线程回调供曲方追加，追加后由供曲方再调 next。
        if (self.index >= count - 1) {
            self.wantsPlay = NO;
            // R47：作废可能在飞的加载（例如最后一首尚在取 URL 时点到队尾），避免暂停后旧回调又把同一首起播。
            self.loadGeneration++;
            self.loading = NO;
            [self pauseInternal];
            void (^handler)(void) = self.queueStarvedHandler;
            if (handler) dispatch_async(dispatch_get_main_queue(), handler);
            return;
        }
        self.index++;
        [self loadCurrent];
        return;
    }
    self.index = (self.index + 1) % count; // 列表循环（旧默认行为）
    [self loadCurrent];
}

- (void)previous {
    if (self.queue.count == 0) return;
    self.earlyEndRetries = 0;
    // 播放超过 3 秒：回开头；否则真·上一首（主流音乐 App 惯例）
    NSTimeInterval currentPos = [self currentPlaybackTime];
    if (currentPos > 3.0) {
        [self seekTo:0];
        return;
    }
    NSInteger count = (NSInteger)self.queue.count;
    NSInteger newIndex = self.loopQueue
        ? (self.index - 1 + count) % count
        : MAX(0, self.index - 1);
    if (newIndex == self.index) { [self seekTo:0]; return; } // 非循环且已在第 0 首：停在原地
    self.index = newIndex;
    [self loadCurrent];
}

- (void)seekTo:(NSTimeInterval)seconds {
    if (self.localMode && self.localPlayer) {
        self.lyricCursor = 0;
        NSTimeInterval maxDur = self.localPlayer.duration > 0.0 ? self.localPlayer.duration : 0.0;
        self.localPlayer.currentTime = MAX(0.0, MIN(seconds, maxDur));
        return;
    }
    if (!self.player) return;
    self.lyricCursor = 0; // 回退后由 lyricAtTime 重新推进
    [self.player seekToTime:CMTimeMakeWithSeconds(seconds, NSEC_PER_SEC / 1000)];
}

- (void)stopAndRelease {
    // R47：完全停止时一并退出持续漫游（解绑断供回调、清去重集合），并作废在飞切歌回调。
    self.roamQueueOwned = NO;
    [[CalenorRoamQueue shared] stop];
    self.loadGeneration++;
    [self teardownPlayer];
    self.wantsPlay = NO; // A2：结束路径清起播意图
    self.loading = NO;   // A4：释放幂等闸，避免下次点播被卡住
    self.queue = @[];
    self.index = -1;
    self.currentTrack = nil;
    self.queueTitle = nil;
    self.queueStarvedHandler = nil; // 断供回调随释放一并解绑，避免残留供曲方回调
    self.loopQueue = YES;           // 释放后回到旧默认列表循环
    [[CalenorPlaybackStore shared] engineUpdate:@{
        @"state": @(CalenorPlaybackStateIdle), @"trackIndex": @(-1), @"trackCount": @0,
        @"currentTime": @0, @"duration": @0,
    }];
    // R42：绝不能 setActive:NO！AVAudioSession 是进程级共享会话，这里停用会把游戏 FMOD/OpenAL
    // 的声音一起掐断（切漫游/切歌/停止时游戏全部没声，大退才恢复）。只释放播放器，不动会话激活态。
    _sessionConfigured = NO;
}

// r7：切歌复用路径——移除旧 item 的结束监听与音频 tap，播放器本体保留。
- (void)detachCurrentItemForReuse {
    [self stopLyricWatchdog];
    [[NSNotificationCenter defaultCenter] removeObserver:self name:AVPlayerItemDidPlayToEndTimeNotification object:nil];
    AVPlayerItem *old = self.player.currentItem;
    if (old) {
        // A2：移除旧 item 的 status KVO 与失败通知，绝不残留到新 item 上
        @try {
            [old removeObserver:self forKeyPath:@"status" context:&CalenorPlayerStatusKVOContext];
        } @catch (__unused NSException *e) { /* 未注册过则忽略，避免重复移除崩溃 */ }
        [[NSNotificationCenter defaultCenter] removeObserver:self name:AVPlayerItemFailedToPlayToEndTimeNotification object:old];
        old.audioMix = nil; // 明确释放 MTAudioProcessingTap，避免 tap 随旧 item 滞留
        [self.player replaceCurrentItemWithPlayerItem:nil];
    }
    if (self.localPlayer) {
        self.localPlayer.delegate = nil;
        [self.localPlayer stop];
        self.localPlayer = nil;
    }
    self.localMode = NO;
    atomic_store_explicit(&g_yxAudioEnergy, 0.0f, memory_order_relaxed);
}

- (void)teardownPlayer {
    if (self.timeObserver && self.player) {
        [self.player removeTimeObserver:self.timeObserver];
    }
    self.timeObserver = nil;
    [self stopLyricWatchdog]; // r6：停止释放时一并停看门狗
    [[NSNotificationCenter defaultCenter] removeObserver:self name:AVPlayerItemDidPlayToEndTimeNotification object:nil];
    // A2：释放当前 item 的 status KVO 与失败通知，避免残留观察已释放对象
    AVPlayerItem *teardownItem = self.player.currentItem;
    if (teardownItem) {
        @try {
            [teardownItem removeObserver:self forKeyPath:@"status" context:&CalenorPlayerStatusKVOContext];
        } @catch (__unused NSException *e) { /* 未注册过则忽略 */ }
        [[NSNotificationCenter defaultCenter] removeObserver:self name:AVPlayerItemFailedToPlayToEndTimeNotification object:teardownItem];
        teardownItem.audioMix = nil; // r7：释放音频 tap
    }
    [self.player pause];
    self.player = nil;
    if (self.localPlayer) {
        self.localPlayer.delegate = nil;
        [self.localPlayer stop];
        self.localPlayer = nil;
    }
    self.localMode = NO;
    atomic_store_explicit(&g_yxAudioEnergy, 0.0f, memory_order_relaxed); // tap 随 item 销毁，能量归零防残留
}

- (void)audioPlayerDidFinishPlaying:(AVAudioPlayer *)player successfully:(BOOL)flag {
    if (player != self.localPlayer) return;
    // 结束回调可能不在主线程；统一回主线程走现有 next 幂等/队列语义。
    dispatch_async(dispatch_get_main_queue(), ^{ [self next]; });
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

@end

// 持续运算取证（修复轮）：歌词看门狗 / AVPlayer 周期观察器是否在跑
BOOL CalenorEngineWatchdogActive(void) { return [CalenorPlayerEngine shared].watchdogTimer != nil; }
BOOL CalenorEngineObserverActive(void) { return [CalenorPlayerEngine shared].timeObserver != nil; }
