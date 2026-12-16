// ============================================================
// QuickChatItem.mm
// 快捷发言 · 数据模型实现（锻锤）
// ============================================================
#import "QuickChatItem.h"

@implementation QuickChatItem

+ (instancetype)itemWithText:(NSString *)text {
    QuickChatItem *item = [[self alloc] init];
    if (!item) return nil;
    item->_itemId = [[NSUUID UUID] UUIDString];
    item->_text = text ?: @"";
    item.x = 0.0;
    item.y = 0.0;
    return item;
}

+ (nullable instancetype)itemWithDictionary:(NSDictionary *)dict {
    if (![dict isKindOfClass:[NSDictionary class]]) return nil;

    id textObj = dict[@"text"];
    id xObj = dict[@"x"];
    id yObj = dict[@"y"];
    id idObj = dict[@"id"];

    // 边界 3.3-4：空文本不允许；类型不对直接丢弃该条，不让脏数据崩溃
    if (![textObj isKindOfClass:[NSString class]] || [(NSString *)textObj length] == 0) return nil;
    if (![xObj isKindOfClass:[NSNumber class]] || ![yObj isKindOfClass:[NSNumber class]]) return nil;

    QuickChatItem *item = [[self alloc] init];
    if (!item) return nil;
    if ([idObj isKindOfClass:[NSString class]] && [(NSString *)idObj length] > 0) {
        item->_itemId = idObj;
    } else {
        item->_itemId = [[NSUUID UUID] UUIDString];
    }
    item->_text = textObj;
    item.x = [(NSNumber *)xObj doubleValue];
    item.y = [(NSNumber *)yObj doubleValue];
    return item;
}

- (NSDictionary *)dictionaryValue {
    return @{
        @"id"   : self.itemId ?: @"",
        @"text" : self.text ?: @"",
        @"x"    : @(self.x),
        @"y"    : @(self.y),
    };
}

- (void)setTextForEdit:(NSString *)text {
    _text = [text copy] ?: @"";
}

@end
