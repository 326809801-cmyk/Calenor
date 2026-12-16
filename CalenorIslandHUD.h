// CalenorIslandHUD.h — 灵动岛 HUD（液态玻璃预览骨架）。
// 空闲态：头像 | FPS | 延迟 | 当前时间 HH:mm；播放态：歌名 + 当前行歌词/歌手。
// 设置项归属音乐页「音乐 HUD 设置」（ui_island_on / ui_island_style），样式：0 分离双胶囊 / 1 整体胶囊。
// D5 强制空闲开关配置键 calenor_island_force_idle（BOOL，默认 NO），由设置页写入 standardUserDefaults。
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface CalenorIslandHUD : NSObject
+ (instancetype)shared;
- (void)setEnabled:(BOOL)on;  // 持久化 ui_island_on；整窗穿透、只 setHidden、绝不 makeKey
- (BOOL)isEnabled;
- (void)reloadAppearance;     // 样式/强调色变更后重建内容
- (void)setSuppressedByMenu:(BOOL)suppressed; // v1.8.0：主面板打开时隐藏岛窗，关闭面板恢复（防透过玻璃穿模）
- (void)setGamePriority:(BOOL)on; // v1.9.1 游戏优先档：副文本静态（停跑马灯），关闭恢复
- (NSDictionary<NSString *, id> *)contrastGateDiagnostics; // P0：对比度闸实测诊断快照
+ (CGFloat)recommendedContentBottomInset; // P0：推荐内容区底部 inset = 底栏高 + 24
@end

NS_ASSUME_NONNULL_END
