// ============================================================
// QuickChatButton.h
// 快捷发言 · 悬浮胶囊按钮
// 状态：Placed（常态，点按发送一次）/ Editing（录入后进入拖拽定位，点按不发送）
// ============================================================
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSUInteger, QCButtonState) {
    QCButtonStatePlaced  = 0,  // 常态：点击发送
    QCButtonStateEditing = 1,  // 编辑定位态：拖拽移动，点击不发送
};

@class QuickChatItem;

@interface QuickChatButton : UIButton

@property (nonatomic, readonly, copy)     NSString      *itemId;
@property (nonatomic, readonly, copy)     NSString      *displayText;
@property (nonatomic, readonly)           QCButtonState  qcState;

+ (instancetype)buttonWithItem:(QuickChatItem *)item
                   displayText:(NSString *)displayText;

/// 计算胶囊尺寸：宽度=文本+左右14pt内边距，上限屏宽55%，超出自动尾部省略
+ (CGSize)sizeForDisplayText:(NSString *)text;

/// 进入拖拽编辑态（高亮 + 可拖动）
- (void)enterEditMode;

/// 退出编辑态回到常态（拖拽落位后调用）
- (void)exitEditModeToCenter:(CGPoint)center;

/// 刷新文字与尺寸（中心点不动）
- (void)applyDisplayText:(NSString *)displayText;

/// 对外钳制入口（恢复/旋转时调用）
- (CGPoint)clampedCenterPublic:(CGPoint)center;

// ---- 回调（Manager 挂接）----
@property (nonatomic, copy, nullable) void (^onTap)(QuickChatButton *button);
/// R51：长按悬浮按钮请求进入拖拽定位态（由管理器展示「完成设置」）。
@property (nonatomic, copy, nullable) void (^onBeginEdit)(QuickChatButton *button);
@property (nonatomic, copy, nullable) void (^onDrop)(QuickChatButton *button, CGPoint centerInView);

@end

NS_ASSUME_NONNULL_END
