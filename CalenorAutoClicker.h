// CalenorAutoClicker.h — v1.9.5 腱鞘炎健康辅助连点器
// 【定位】替代高频重复的手指敲击，预防/缓解腱鞘炎，保护手部；不是竞技作弊连点。
//   - CPS 上限 28（2~28 可调，低于正常人手速峰值），间隔可加 ±0~15% 随机抖动模拟真人节奏；
//   - 触发方式唯一：长按虚拟按钮连点，手指松开立即停止；不做自动连击/定时点击/后台点击；
//   - 虚拟按钮最多 10 个：拖动定位、双指缩放、透明度 0~100%（0 完全隐形但仍可触发）；
//   - 全部参数持久化（plist），重启不丢；连点 60 分钟仅提醒休息不强制关停。
// 【性能】空闲零开销（无定时器无动画常驻）；按住时仅一条 NSTimer 链（≤28 次/秒）；松手/删按钮/关面板立即停表释放。
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface CalenorAutoClicker : NSObject
+ (instancetype)shared;

@property (nonatomic, assign, readonly) NSInteger buttonCount;     // 当前按钮数（0~10）

- (void)addButtonAndEnterEditMode;              // 添加按钮：存默认参数 → 自动收起面板 → 进入编辑模式
- (void)editButtonAtIndex:(NSInteger)idx;       // 已有按钮重新进入编辑（拖动/缩放/透明度）
- (void)removeButtonAtIndex:(NSInteger)idx;     // 独立删除指定按钮
- (void)updateCpsAtIndex:(NSInteger)idx cps:(NSInteger)cps;          // 2~28
- (void)updateJitterAtIndex:(NSInteger)idx jitterPercent:(CGFloat)pct; // 0~15（0=机械均匀）
- (NSArray<NSDictionary *> *)buttonSummaries;   // UI 行展示用：@[@{@"idx":,@“cps”:,@"jitter":}]

@property (nonatomic, assign, readonly) BOOL masterEnabled;          // v1.9.8：连点器总开关（默认开）
@property (nonatomic, assign, readonly) BOOL temporarilyHidden;      // [修复-r4] 当前是否临时隐藏（背包/设置/HUD 编辑）
@property (nonatomic, assign, readonly) BOOL sustainMode;            // NO=连点；YES=持续按住，松手才抬起
- (void)setSustainMode:(BOOL)on;
- (void)setMasterEnabled:(BOOL)on;                // v1.9.8：关=停表+拆窗（配置保留）；开=按配置重建
- (void)setSuppressedByMenu:(BOOL)on;           // 面板打开期间隐藏按钮窗并停表（与歌词/灵动岛同款）
- (void)setTemporarilyHidden:(BOOL)on;          // [修复-r4] 临时隐藏按钮窗（背包/游戏设置/HUD 编辑期间），配置保留，可恢复
- (void)disableAll;                            // 完全禁用：停表+隐藏全部（已存配置保留）

// R20 P0 第六轮：自检快照——按钮真实触摸计数 + 最近 1 秒注入提交数（按住期间 >0）。
+ (NSDictionary *)selfCheckSnapshot;
@end

NS_ASSUME_NONNULL_END
