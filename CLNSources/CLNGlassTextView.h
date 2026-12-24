#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface CLNGlassTextView : UIView

- (instancetype)initWithText:(NSString *)text font:(UIFont *)font;
+ (CGSize)inkSizeForText:(NSString *)text font:(UIFont *)font;
- (void)setText:(NSString *)text font:(UIFont *)font;
- (void)playSheen;

@end

NS_ASSUME_NONNULL_END
