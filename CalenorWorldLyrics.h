
#import <UIKit/UIKit.h>
#import "CalenorWLGeometry.h"

NS_ASSUME_NONNULL_BEGIN

/// Main-thread UI façade. Each display callback samples the UUID-checked native game camera
/// using CalenorGameCamera. An absent world/unsupported image hides 3D lyrics.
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

