// ============================================================
// QuickChatPanel.h
// 快捷发言 · 面板区块
// 输入框 +「添加发言」按钮 + 已保存话术列表（选中 / 删除，内部滚动）。
// ============================================================
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface QuickChatPanel : UIView

+ (instancetype)sectionView;
- (CGFloat)preferredHeight;

@end

NS_ASSUME_NONNULL_END
