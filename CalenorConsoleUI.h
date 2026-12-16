// CalenorConsoleUI.h — v1.2.0-ui-preview 主控制台内容层：左侧窄导航 + 同一内容容器五页切换（淡入+轻位移）。
// 由 CalenorMenuPanel 持有并调用；不新建 window，全部视图挂在既有面板卡片内。
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface CalenorConsoleUI : NSObject

+ (instancetype)shared;

// 面板卡片创建后调用：在卡片内 contentTop 以下区域构建导航+内容容器（默认落地首页）。
- (void)buildInCard:(UIView *)card contentTop:(CGFloat)top;
// 卡片尺寸/方向变化后重排（保留当前页，无动画重建布局）。
- (void)relayoutForCard:(UIView *)card contentTop:(CGFloat)top;
// 面板每次显示时调用：按最新配置重建当前页（开关态/滑杆值与 HUD 手势改动保持同步）。
- (void)syncFromConfig;
// v1.8.0 公开：供面板标题栏返回键从音乐整页跳回控制台首页（索引 0=首页）。
- (void)switchToPage:(NSInteger)idx;
- (void)refreshWrapScrim; // -35 B11：玻璃开关变化重算内容遮罩

@end

NS_ASSUME_NONNULL_END
