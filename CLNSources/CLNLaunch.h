#import <UIKit/UIKit.h>
#import "CLNLaunchAPI.h"

NS_ASSUME_NONNULL_BEGIN

@interface CLNLaunchWindow : UIWindow
@end

@interface CLNLaunchPresenter : NSObject

+ (instancetype)shared;
- (void)show;
- (void)setProgress:(double)progress;
- (void)dismiss;
- (void)dismissWithReason:(NSString *)reason;

@end

NS_ASSUME_NONNULL_END
