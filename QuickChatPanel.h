// ============================================================
// QuickChatPanel.h
// 快捷发言 · 面板区块
// 输入框 +「添加发言」按钮 + 已保存话术列表（选中 / 删除，内部滚动）。
// ============================================================
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface QuickChatPanel : UIView

/// 生成区块视图（内部自动连数据层，挂进任意容器即可用）
+ (instancetype)sectionView;

/// 建议整体高度（内容自适应；与设置卡片 274pt 固定高度匹配）
- (CGFloat)preferredHeight;

@end

NS_ASSUME_NONNULL_END
