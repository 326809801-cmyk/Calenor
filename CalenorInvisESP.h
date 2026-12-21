// CalenorInvisESP.h — R143 隐身显形（视觉）
// 目标：只给「隐身 / 旁观观战」玩家画白色四角框 + 中央红色「！」，穿墙完整显示，
// 框比玩家大 2~3 圈（默认 1.6× 可调）；35 格内中文女声语音（8 秒冷却）；不加名字/血条/距离。
//
// 实现状态（未真机验证，如实标注）：
//  · 实体列表发现：运行时扫描 Level 对象及其指向的 ActorManager / WorldPlayerListTracker 对象，
//    用 RTTI 类名（Player / ServerPlayer / RemotePlayer，排除 LocalPlayer）校验；找不到就自动降级。
//  · 玩家 AABB：沿用已验证的 Actor+0x290 → 6 float（与 FHGameHook 同版本同偏移）。
//  · 3D→2D：CalenorGameCameraCopyFrame（已验证链）+ 相机投影矩阵。
//  · 隐身/旁观判定：尚无真机标定的标志位；默认保守返回 NO（不会误标普通玩家）。
//    真机联调时可把 NSUserDefaults `invis_esp_debug_all` 设为 YES，走通「发现→投影→画框→语音」全链路；
//    标定出隐身标志后再替换 CalenorESPIsHiddenTarget()。
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface CalenorInvisESPCenter : NSObject
+ (instancetype)shared;

/// 当前是否开启（配置键 invis_esp_on）
- (BOOL)isEnabled;
/// 即时开关：开=建立穿透窗并开始刷新；关=立刻停止并隐藏（不常驻）
- (void)setEnabled:(BOOL)on;
/// 框大小 / 语音开关变化后调用
- (void)reloadAppearance;
/// 性能模式切换后调用：开启时立即停渲染/停语音并隐藏；关闭后按 invis_esp_on 恢复
- (void)applyPerfMode;
/// 自检/取证：最近一次扫描与相机状态
- (NSString *)statusReport;
/// 面板诊断：状态 + 当前目标列表与候选标志字节（供面板直接查看/标定隐身判定）
- (NSString *)diagnosticReport;
/// 渲染循环是否在跑
- (BOOL)linkActive;
@end

NS_ASSUME_NONNULL_END
