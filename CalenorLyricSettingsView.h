#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Installs the same responsive settings content in the compact and split settings layouts.
@interface CalenorLyricSettingsView : UIView
// -35 A25：非 nil 时显示「音乐面板设置」行（翻译版设置页隔离入口）
@property (nonatomic, copy, nullable) void (^onOpenMusicPanelSettings)(void);
- (void)installInScrollView:(UIScrollView *)scrollView;
// P0-1 第二轮：离层并解掉本视图挂到旧滚动视图的约束；宿主 clearContent / 模式切换前调用，
// 避免旧约束随已移除的滚动视图悬空残留，再被新一代同属性约束激活而冲突。
- (void)detachFromSuperview;
// R32 跷跷板自检：混合定位（既有激活约束又被手写 frame 定位）的视图清单，纯 AL 页应恒为空。
- (NSArray<NSString *> *)layoutMixedViews;
@end

NS_ASSUME_NONNULL_END
