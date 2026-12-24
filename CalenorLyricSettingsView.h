#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface CalenorLyricSettingsView : UIView
@property (nonatomic, copy, nullable) void (^onOpenMusicPanelSettings)(void);
- (void)installInScrollView:(UIScrollView *)scrollView;
- (void)detachFromSuperview;
- (NSArray<NSString *> *)layoutMixedViews;
@end

NS_ASSUME_NONNULL_END
