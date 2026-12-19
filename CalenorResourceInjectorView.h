// CalenorResourceInjectorView.h — 视觉美化页内嵌「资源注入器」子页。
// 直接放在 Calenor 面板 _contentWrap 里复用外卡尺寸/圆角/玻璃，不建 window、不自绘面板背景、不含作者信息。
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface CalenorResourceInjectorView : UIView

@property (nonatomic, copy, nullable) void (^onClose)(void);

- (void)reloadAll;

@end

NS_ASSUME_NONNULL_END
