
// CalenorLyricMode.h — 歌词模式单选控制器（r21；r24 删除 2.5D，收敛为三模式）
// 三模式互斥：关闭 / 2D 聊天栏 / 3D 世界空间。
// 歌词引擎的生命周期统一由本控制器拥有，任意时刻只有一套持有窗口与定时器。
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSNotificationName const CalenorLyricModeDidChangeNotification;

typedef NS_ENUM(NSInteger, CalenorLyricModeValue) {
    CalenorLyricModeOff = 0,
    CalenorLyricMode2D  = 1,
    // r24：2.5D（旧值 2）已整体移除，3D 上移为 2；旧持久值 2/3 均迁移为 2
    CalenorLyricMode3D  = 2,
};

@interface CalenorLyricMode : NSObject

+ (instancetype)shared;

/// 当前模式（写入即持久化并即时切换）
@property (nonatomic, assign) CalenorLyricModeValue mode;

/// 启动恢复（内部含旧键迁移）
- (void)restoreAtLaunch;

/// 面板抑制 / 性能模式：转发给当前活动引擎
- (void)setSuppressedByMenu:(BOOL)suppressed;
- (void)setGamePriority:(BOOL)on;

@end

NS_ASSUME_NONNULL_END

