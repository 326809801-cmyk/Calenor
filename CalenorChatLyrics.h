// CalenorChatLyrics.h — 2D 聊天栏式歌词引擎（v1.9.4 新增，与 3D 歌词并行的显示方案）
//
// 【定位】屏幕正中间、准心下方、物品栏上方一点（Y 位置可在设置里调）；
//         只显示上句/当前句/下句共三行，高低错落（上下句小、偏移 ±18pt，当前句大居中）。
// 【性能】纯事件驱动：无 CADisplayLink、无 NSTimer、无物理循环——
//         仅在歌词换行（CalenorPlaybackStore 通知）时刷新一次标签，空闲时零 CPU、零 CA 提交。
// 【穿透】hitTest 恒 nil 的完全穿透窗，不挡游戏触摸；建窗即清 iOS26 系统穿越手势。
// 【设置键】lyr2_on / lyr2_x（X 偏移 pt）/ lyr2_y（Y 位置·屏高比例）/ lyr2_scale（Z 缩放）/ lyr2_glow
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface CalenorChatLyricsManager : NSObject
+ (instancetype)shared;
- (void)setEnabled:(BOOL)on;   // 开=建窗+订阅通知；关=全停释放
- (BOOL)isEnabled;
- (void)reloadAppearance;      // X/Y/Z/辉光设置变化即时生效
- (void)disableAll;
- (void)setSuppressedByMenu:(BOOL)suppressed; // 主面板打开时隐藏，关闭恢复
- (void)setGamePriority:(BOOL)on;             // 游戏优先档：不建窗/隐藏，关闭恢复
@end

NS_ASSUME_NONNULL_END
