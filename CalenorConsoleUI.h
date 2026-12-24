// CalenorConsoleUI.h — v1.2.0-ui-preview 主控制台内容层：左侧窄导航 + 同一内容容器五页切换（淡入+轻位移）。
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface CalenorConsoleUI : NSObject

+ (instancetype)shared;

- (void)buildInCard:(UIView *)card contentTop:(CGFloat)top;
- (void)relayoutForCard:(UIView *)card contentTop:(CGFloat)top;
- (void)syncFromConfig;
- (void)switchToPage:(NSInteger)idx;
- (void)refreshWrapScrim;

@end

NS_ASSUME_NONNULL_END
