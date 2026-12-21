// CalenorFog.h — R143 雾团/体积物（辅助功能）：运行时自绘 billboard 团雾。
// 归辅助功能；打开秒生效、关闭秒消失；跟随玩家移动刷新（相机位移视差 + 补位）；
// 地面不规则圆滚滚团雾 + 少量高空雾；颜色/透明度/质量档可调；性能模式自动暂停。
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface CalenorFogCenter : NSObject
+ (instancetype)shared;

/// 当前是否开启（读取配置键 fog_on）
- (BOOL)isEnabled;
/// 即时开关：开=建立穿透窗并立刻淡入；关=立刻淡出并停止渲染循环（不常驻）
- (void)setEnabled:(BOOL)on;
/// 颜色 / 透明度 / 质量档改变后调用（配置键 fog_color / fog_opacity / fog_quality）
- (void)reloadAppearance;
/// 性能模式切换后调用：开启性能模式时立即停渲染并隐藏；关闭后按 fog_on 恢复
- (void)applyPerfMode;
/// 渲染循环是否在跑（自检/取证用）
- (BOOL)linkActive;
/// 面板诊断：开关/窗口/视图/团数/链接/性能模式状态
- (NSString *)statusReport;
@end

NS_ASSUME_NONNULL_END
