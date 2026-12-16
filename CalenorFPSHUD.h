// CalenorFPSHUD.h — 局内 FPS 透明悬浮窗（背景全透明，1Hz 文案刷新，关闭即停 CADisplayLink）。
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface CalenorFPSHUDManager : NSObject
+ (instancetype)shared;
- (void)setEnabled:(BOOL)enabled;  // 用户开关 / 启动恢复（会持久化到配置）
- (BOOL)isEnabled;
- (void)refreshFromConfig;        // 频率/缩放/高性能模式变更后应用
- (void)hideAll;                  // 完全禁用：停刷新并隐藏，但保留用户 fps_enabled 偏好
- (void)startEditing;             // v1.9.0：HUD 编辑会话（平时整窗穿透，编辑期可拖动/缩放）
- (void)endEditing;               // 结束编辑会话，回到穿透
- (void)applyPositionOnEnable;   // r6：「恢复 HUD 默认位置」开关需要：按配置/默认布局立即重摆位置
- (UIWindow *)editSessionWindow; // r6：HUD 编辑路由窗用——返回本管理器主窗（用于最近目标判定）
@property (nonatomic, assign, readonly) NSInteger lastFPS; // v1.9.4：最近一次实测帧率（未测过=-1；灵动岛空闲条复用）
@end

NS_ASSUME_NONNULL_END
