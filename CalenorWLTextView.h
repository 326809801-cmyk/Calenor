
// The typeset label shared by the projected overlay and the in-menu preview.
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT const CGFloat CalenorWLTextPointSize;
UIColor *CalenorWLTextColor(NSInteger palette);

@interface CalenorWLTextView : UILabel
- (void)applyLine:(NSString *)line font:(UIFont *)font color:(UIColor *)color glow:(BOOL)glow;
- (CGSize)canvasSizeWithMaximumWidth:(CGFloat)width;
@end

NS_ASSUME_NONNULL_END

