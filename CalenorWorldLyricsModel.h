
// CalenorWorldLyricsModel.h — 数据层
//
// 职责：只保存“当前句 / 上一句”的文本与时间戳，并提供分句池（复用不重建）。
// 不做：进度匹配（在 CalenorLyricManager）、不碰 GPU、不算矩阵、不读配置。

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 池化分句单元：字段就地覆盖，永不销毁重建（避免每句 alloc NSString 数组）
@interface CalenorWorldLyricsLine : NSObject
@property (nonatomic, copy, nullable) NSString *text;
@property (nonatomic, assign) double t0;          // 进入时刻（host time）
@property (nonatomic, assign) NSUInteger slot;    // 池内槽位（审计用）
@end

@interface CalenorWorldLyricsModel : NSObject

/// capacity：池上限（≥2）。固定分配，运行期不再扩容（禁令 2：不许无上限创建）
- (instancetype)initWithCapacity:(NSUInteger)capacity NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

@property (nonatomic, readonly) NSUInteger capacity;
@property (nonatomic, readonly, nullable) CalenorWorldLyricsLine *currentLine;
@property (nonatomic, readonly, nullable) CalenorWorldLyricsLine *previousLine;

/// 写入新句：旧 current 轮换为 previous（同文本则原样返回，零成本早退）。
/// 只在“换句”这一刻调用（由 lyric 漏斗触发），绝不每帧调用。
- (void)pushText:(nullable NSString *)text atHostTime:(double)now;
- (void)pushTimedText121:(NSString *)text atHostTime:(double)now;

/// 清空上一句（离场结束、或停止播放时调用）
- (void)clearPrevious;

/// 清空全部（换歌/暂停复位）
- (void)reset;

@end

NS_ASSUME_NONNULL_END

