#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 全局开关：诊断版可以整体关掉系统液态玻璃，只用自绘玻璃
extern BOOL CLNSystemGlassEnabled;

/// iOS 26+ 返回系统 UIGlassEffect（clear = 最透的那档）；低版本或系统里没有这个类时返回 nil。
/// 用运行时查找，所以不管用哪个 SDK 编译都能跑。
UIVisualEffect * _Nullable CLNMakeSystemGlassEffect(BOOL clear);
/// R57：clear=最透档；interactive=触摸液态反馈（悬浮胶囊/面板用）
UIVisualEffect * _Nullable CLNMakeSystemGlassEffectInteractive(BOOL clear, BOOL interactive);

/// iOS 26+ 的 UIGlassContainerEffect；拿不到返回 nil
UIVisualEffect * _Nullable CLNGlassContainerEffect(void);

/// 本 dylib 的路径（用 dladdr 找，不写死安装路径）。找不到时返回 NULL
const char * _Nullable CLNDylibPath(void);

NS_ASSUME_NONNULL_END
