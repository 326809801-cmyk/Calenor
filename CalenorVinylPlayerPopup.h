// CalenorVinylPlayerPopup.h — v1.9.3 黑胶唱片播放整页（网易云布局 · 面板尺寸统一 · 导航链：音乐面板→黑胶→漫游设置）
// 入口：① 灵动岛胶囊点击 ② 音乐工作台底部播放条封面点击。
// 数据只读 CalenorPlaybackStore / 控制只发 CalenorPlayerEngine，不另起状态源；
// 音质仅 标准/极高 两档（服务端按账号权限下发，不做任何付费绕过）。
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface CalenorVinylPlayerPopup : NSObject
+ (instancetype)shared;
- (void)show;    // 幂等；已在显示则仅置顶刷新
- (void)dismiss; // 关闭即停定时器；窗保留复用
- (BOOL)isShowing;
- (void)reloadGlassAppearance; // 玻璃开关与质感变化时同步主卡和已创建的子页。
- (void)reloadBackground; // v1.9.10：自定义背景开关变化时刷新（修黑胶页关不掉）
- (void)applySpinAnimationIfNeeded; // r6：性能模式切换时黑胶停转/恢复（公开接口）
// 修复轮二：布局取证（wide=平板宽屏双栏 / narrow=手机三句重排）与可见歌词行数
- (NSString *)layoutMode;
- (NSInteger)lyricLinesVisible;

@end

NS_ASSUME_NONNULL_END
