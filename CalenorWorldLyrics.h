#import <UIKit/UIKit.h>
#import "CalenorWLGeometry.h"

NS_ASSUME_NONNULL_BEGIN

/// Main-thread UI façade. R154：歌词屏幕/相机空间固定——每句出现时按准星/随机六槽落位一次，
/// 整句期间不随玩家前进、转视角、镜头晃动而移动（本地固定相机投影；游戏相机仅做“是否在世界内”门控）。
/// 换位拖尾只在开启“随机位置刷新”且新旧句屏幕位置真的不同时，从旧位置拉向新位置。
@interface CalenorWorldLyrics : NSObject
+ (instancetype)shared;
@property (nonatomic, getter=isEnabled) BOOL enabled;
- (void)updateLine:(nullable NSString *)line resetTransition:(BOOL)reset;
- (void)setPlaybackPaused121:(BOOL)paused;
- (void)repeatTimedLine121;
- (void)reloadFromConfig;
- (void)setSuppressedByMenu:(BOOL)suppressed;
@property (nonatomic, readonly, nullable) NSString *currentLineText;
@property (nonatomic, readonly, nullable) NSString *previousLineText;
// 持续运算取证（修复轮）：渲染链路是否在跑 / 当前 displayLink 目标帧率
- (BOOL)linkActive;
- (NSInteger)currentFps;
@end

NS_ASSUME_NONNULL_END
