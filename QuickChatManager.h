// ============================================================
// QuickChatManager.h
// 快捷发言 · 数据层 + 协调器
// R47：支持多条话术（数组持久化）+ 当前选中项；面板可选中/删除；
// 悬浮按钮固定显示「快捷发言」，常态点按直接把当前话术发到游戏聊天栏。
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

/// 安装（幂等，必须主线程）：挂悬浮层 + 恢复持久化话术与悬浮按钮
- (void)installIfNeeded;

/// 可选：指定挂载到 Calenor 现有 overlay window（不调则自建 window）
- (void)attachOverlayToWindow:(nullable UIWindow *)hostWindow;

/// 已保存的全部话术（只读；至少 0 条，可多条）
@property (nonatomic, readonly) NSArray<QuickChatItem *> *items;

/// 当前选中、将由悬浮按钮发送的话术（可能为 nil）
@property (nonatomic, readonly, nullable) QuickChatItem *currentItem;

/// 当前选中下标（无话术时为 0）
@property (nonatomic, readonly) NSInteger currentIndex;

/// 面板层：添加/去重一条话术；成功后选中该条、胶囊进入拖拽编辑态并出现「完成设置」。
/// 空文本拒绝，失败 *hintOut 给一行提示。
- (BOOL)addItemWithText:(NSString *)text
                 hint:(NSString * _Nullable * _Nullable)hintOut;

/// 面板层：选中某条已保存话术作为悬浮按钮的当前发送内容（同步胶囊位置）。
- (void)beginEditingCapsule; // R51：手动进入悬浮按钮位置编辑（长按按钮或面板「调整位置」触发）
- (BOOL)selectItemAtIndex:(NSInteger)index;

/// 面板层：删除某条已保存话术（自动修正当前选中项；删空后隐藏悬浮按钮）。
- (BOOL)deleteItemAtIndex:(NSInteger)index;

/// 常态胶囊点按：直接把当前话术发到游戏聊天栏（无弹窗、无二次确认）
- (void)sendCurrent;

/// 展示名（悬浮按钮固定「快捷发言」；面板行复用）
- (NSString *)displayNameForItem:(QuickChatItem *)item;

@end

NS_ASSUME_NONNULL_END
