// ============================================================
// QuickChatPanel.h
// 快捷发言 · 面板区块
// 输入框（玻璃白）+「添加快捷」按钮 + 当前话术提示行；挂进任意容器即可用。
// ============================================================
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface QuickChatPanel : UIView

/// 生成区块视图（内部自动连数据层，挂进任意容器即可用）
+ (instancetype)sectionView;

/// 建议整体高度（内容自适应）
- (CGFloat)preferredHeight;

@end

NS_ASSUME_NONNULL_END
