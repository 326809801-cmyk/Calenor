
#import <UIKit/UIKit.h>
#import "CalenorWLGeometry.h"

NS_ASSUME_NONNULL_BEGIN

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
- (BOOL)linkActive;
- (NSInteger)currentFps;
@end

NS_ASSUME_NONNULL_END

