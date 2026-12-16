// ============================================================
// QuickChatManager.h
// 快捷发言 · 数据层 + 协调器
// R32 重做：单槽话术。录入「添加快捷」→ 悬浮胶囊进入拖拽编辑态，
// 屏幕中上方出现「完成设置」；点完成保存位置；常态胶囊点按一次发一次。
// 单向依赖：Manager → (Button, Overlay, Sender)；Panel → Manager
// ============================================================
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "QuickChatSender.h"

NS_ASSUME_NONNULL_BEGIN

@class QuickChatItem;
@class QuickChatButton;

@interface QuickChatManager : NSObject

+ (instancetype)shared;

/// 发送实现，默认 [QuickChatSender defaultSender]，可整体替换
@property (nonatomic, strong) id<QuickChatSending> sender;

/// 安装（幂等，必须主线程）：挂悬浮层 + 恢复单槽胶囊
- (void)installIfNeeded;

/// 可选：指定挂载到 Calenor 现有 overlay window（不调则自建 window）
- (void)attachOverlayToWindow:(nullable UIWindow *)hostWindow;

/// 当前槽位条目（0 或 1 条，只读）
@property (nonatomic, readonly) NSArray<QuickChatItem *> *items;

/// 当前槽位条目（可能为 nil）
@property (nonatomic, readonly, nullable) QuickChatItem *currentItem;

/// 面板层：保存 / 替换单槽话术；成功后胶囊进入拖拽编辑态并出现「完成设置」。
/// 空文本拒绝，失败 *hintOut 给一行提示。
- (BOOL)addItemWithText:(NSString *)text
                 hint:(NSString * _Nullable * _Nullable)hintOut;

/// 常态胶囊点按：直接发送当前槽位话术（无弹窗、无二次确认）
- (void)sendCurrent;

/// 展示名（面板行复用）
- (NSString *)displayNameForItem:(QuickChatItem *)item;

@end

NS_ASSUME_NONNULL_END
