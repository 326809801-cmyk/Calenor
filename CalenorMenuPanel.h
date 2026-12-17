// CalenorMenuPanel.h — 主控制台面板：window/卡片生命周期（点球打开/关闭归还 keyWindow）+ v1.2.0 五页内容层。
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface CalenorMenuPanel : NSObject
+ (void)show;
+ (void)warmUpIfNeeded;
+ (void)dismiss;
+ (BOOL)isShowing; // v1.9.3：黑胶页回退链判断面板是否在屏（供 CalenorVinylPlayerPopup）
+ (BOOL)hideForVinylPage;       // R85：打开黑胶整页时隐藏上一级主面板，避免两层液态玻璃透视叠内容
+ (void)restoreAfterVinylPage;  // R85：黑胶页返回/关闭时恢复主面板原页面

// 供 CalenorConsoleUI 调用的类方法包装（避免新内容层触碰面板私有成员）：
+ (void)setPanelSnowEnabled:(BOOL)on; // v1.9.0：面板飘雪=全屏含面板上方柔光雪（独立于全屏飘雪）
+ (void)reloadGlassAppearance;        // 按 CalenorTheme 当前档位重刷面板液态玻璃
+ (void)disableAllPlugin;             // 完全禁用插件（紧急关闭）
+ (void)setMusicMode:(BOOL)on animated:(BOOL)animated;
+ (CGRect)currentCardFrame; // -37 F5
+ (CGRect)homeCardFrameForBounds:(CGRect)b; // -37 F5
+ (CGFloat)homeCardRadiusForBounds:(CGRect)b; // -37 J2 // 音乐页进入/退出：面板跳转放大为大范围布局 / 还原
+ (void)presentPhotoPicker;           // v1.9.0：相册选图设为面板背景（iOS14+ PHPicker）
+ (void)removeBackdropBlurView;       // R27 追加1：立刻摘除面板背后的静态模糊底图（开关关闭 / 面板关闭时用）
+ (void)recaptureBackdropBlurIfShowing; // R27 追加1：面板正开着时按新档位立即重截模糊底图
@end

NS_ASSUME_NONNULL_END
