#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 玻璃字：字本身就是一块玻璃——透过字看到的是模糊后的背景，
/// 左上缘一道锐利高光、右下缘一道弱高光，高光外再晕一圈很淡的泛光，没有任何描边。
/// 做法和 iOS 26 锁屏时间一致：用字形做遮罩，里面放一块玻璃。
@interface CLNGlassTextView : UIView

- (instancetype)initWithText:(NSString *)text font:(UIFont *)font;

/// 字的外框尺寸，调用方按它给这个视图定 frame
+ (CGSize)inkSizeForText:(NSString *)text font:(UIFont *)font;

- (void)setText:(NSString *)text font:(UIFont *)font;

/// 高光扫过一次
- (void)playSheen;

@end

NS_ASSUME_NONNULL_END
