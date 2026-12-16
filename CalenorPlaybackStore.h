// CalenorPlaybackStore.h — M4 联动包核心：全局唯一播放状态源
// 播放条 / 歌词 / 灵动岛 / 工作台一律只订阅本对象，互不直接通信，杜绝状态分叉。
// 写入方只有 CalenorPlayerEngine；UI 侧只读 + 监听 CalenorPlaybackStoreDidChangeNotification。
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

extern NSNotificationName const CalenorPlaybackStoreDidChangeNotification;

typedef NS_ENUM(NSInteger, CalenorPlaybackState) {
    CalenorPlaybackStateIdle = 0,   // 未加载任何曲目
    CalenorPlaybackStateLoading,    // 正在取地址/缓冲
    CalenorPlaybackStatePlaying,
    CalenorPlaybackStatePaused,
    CalenorPlaybackStateFailed,     // 失败原因见 lastError
};

@interface CalenorPlaybackStore : NSObject

+ (instancetype)shared;

// —— 当前曲目（引擎写入，UI 只读）——
@property (nonatomic, readonly) long long trackId;
@property (nonatomic, copy, readonly, nullable) NSString *title;
@property (nonatomic, copy, readonly, nullable) NSString *artist;
@property (nonatomic, copy, readonly, nullable) NSString *album;
@property (nonatomic, copy, readonly, nullable) NSString *coverURL;   // 封面图 URL（?param=300y300 已拼好）
@property (nonatomic, readonly) BOOL needsVip;                        // 当前曲目付费标记（fee=1/4）

// —— 播放状态 ——
@property (nonatomic, readonly) CalenorPlaybackState state;
@property (nonatomic, readonly) NSTimeInterval currentTime;           // 秒
@property (nonatomic, readonly) NSTimeInterval duration;              // 秒（未知为 0）
@property (nonatomic, copy, readonly, nullable) NSString *currentLyric; // 当前行歌词文本（无歌词/未到时 nil）
// v1.6.0-lyrics3d：3D 歌词上下文（整组 LRC 解析结果 + 当前行下标；无歌词时空数组/-1）
// lines 元素：@{@"t": 行起始秒 NSNumber, @"s": 行文本 NSString}，时间升序。
@property (nonatomic, copy, readonly) NSArray<NSDictionary *> *lyricLines;
@property (nonatomic, readonly) NSInteger lyricIndex;
@property (nonatomic, copy, readonly, nullable) NSString *lastError;  // state=Failed 时的人话原因

// —— 队列 ——
@property (nonatomic, readonly) NSInteger trackIndex;                 // 当前下标（无队列 -1）
@property (nonatomic, readonly) NSInteger trackCount;
@property (nonatomic, copy, readonly, nullable) NSString *queueTitle; // 来源名（歌单名/搜索/榜单）
// [新增-AUDIO] 服务端实际下发的流信息；与本地 DSP 音效严格区分
@property (nonatomic, copy, readonly, nullable) NSString *streamLevel;
@property (nonatomic, readonly) long long streamBitrate;
@property (nonatomic, copy, readonly, nullable) NSString *streamFormat;

// 引擎内部写入接口（UI 勿调）：整体提交一次状态并广播。
- (void)engineUpdate:(NSDictionary *)snapshot;

@end

NS_ASSUME_NONNULL_END
