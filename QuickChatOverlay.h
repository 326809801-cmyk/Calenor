// ============================================================
// QuickChatOverlay.h
// 快捷发言 · 悬浮承载层（锻锤）
// 全屏穿透容器：只有按钮和菜单吃得到触摸，其余全部透给游戏
// ============================================================
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface QuickChatOverlay : NSObject

+ (instancetype)shared;

/// 挂载悬浮层（幂等，可重复调）。
/// 推荐传 Calenor 现有 overlay window（hostWindow 非空则直接挂上去）；
/// 传 nil 则自建 UIWindow（windowLevel = Alert+50，不抢 key）。
- (void)attachToWindow:(nullable UIWindow *)hostWindow;

/// 把按钮/提示加到最上层
- (void)addSubviewTopmost:(UIView *)view;
- (void)removeView:(UIView *)view;

/// 全屏穿透容器视图（按钮的父视图），也是坐标钳制的参照
@property (nonatomic, readonly) UIView *container;

/// 弹编辑/删除/查看全文菜单用的 VC（带 iPad 兜底）
- (nullable UIViewController *)presentingViewController;

/// 一行轻提示（§3.3-6：不弹窗、不阻塞、自动消失）
- (void)showToast:(NSString *)text;

@end

NS_ASSUME_NONNULL_END
