// r26: five bundled fonts are embedded and lazily registered; optional system faces have named substitutes.
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSNotificationName const CalenorLyricFontDidChangeNotification;

@interface CalenorFontManager : NSObject
+ (instancetype)shared;

// 可选字体显示名（设置页列表用）与内部字体名一一对应。
+ (NSArray<NSString *> *)displayNames;      // 系统默认 / 宋体 / 楷体 / 行楷 / 圆体 / 快乐体 / 方圆体 / 大楷 / 黄油体 / 文艺体
+ (BOOL)isKnownDisplayName:(NSString *)display; // R164：显示名是否在可选清单内（防脏值/旧值）
+ (NSString *)internalNameForDisplay:(NSString *)display;

// 当前歌词字体的 UIFont（display 传配置值；空/失败回退系统字体）。
- (nullable UIFont *)fontForDisplay:(NSString *)display size:(CGFloat)size;
// Whether the selected style or its explicitly named substitute resolves to a real font.
- (BOOL)isDisplayAvailable:(NSString *)display;
/// The actual style resolved; missing optional system styles use a named bundled substitute.
- (NSString *)resolvedDisplayNameForDisplay:(NSString *)display;
- (NSString *)currentDisplayName;                     // 配置持久化（lyric_font）
- (void)setCurrentDisplayName:(NSString *)display;   // 写配置 + 预热解析 + 发 CalenorLyricFontDidChangeNotification（userInfo: display / changed）
@end

NS_ASSUME_NONNULL_END
