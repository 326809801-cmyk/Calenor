// ============================================================
// QuickChatItem.h
// 快捷发言 · 数据模型（锻锤）
// 持久化格式见任务书 §3.4：{ "id", "text", "x", "y" }
// 注意：x/y 存的是按钮中心点的屏幕 pt 坐标（假设，见《问题盘点清单》#5）
// ============================================================
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface QuickChatItem : NSObject

@property (nonatomic, copy, readonly) NSString *itemId;
@property (nonatomic, copy, readonly) NSString *text;
@property (nonatomic, assign) CGFloat x;
@property (nonatomic, assign) CGFloat y;

/// 新建：id 自动生成 uuid，位置默认 (0,0)，由拖拽落位决定
+ (instancetype)itemWithText:(NSString *)text;

/// 从持久化字典恢复；字段非法（空文本 / 缺数字）返回 nil —— 脏数据不进内存
+ (nullable instancetype)itemWithDictionary:(NSDictionary *)dict;

/// 序列化为 §3.4 格式
- (NSDictionary *)dictionaryValue;

/// 编辑文本专用（manager 内部使用）
- (void)setTextForEdit:(NSString *)text;

@end

NS_ASSUME_NONNULL_END
