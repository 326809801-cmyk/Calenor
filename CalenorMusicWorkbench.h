// CalenorMusicWorkbench.h — 音乐工作台：示例图结构复刻（左导航 + 内容区 + 底部播放条）
// 数据链路：CalenorNemApi（内容）→ CalenorPlayerEngine（播放）→ CalenorPlaybackStore（状态源）→ 本视图（订阅刷新）。
// 示例图没有的页面按网易云音乐平板端结构补全；电台/FM 等未接入功能如实占位，不伪装可用。
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface CalenorMusicWorkbench : UIView
- (instancetype)initWithFrame:(CGRect)frame NS_DESIGNATED_INITIALIZER;
- (instancetype)initWithCoder:(NSCoder *)coder NS_UNAVAILABLE;
// v1.7.0：右上角「←」回退按钮回调（退回控制台首页），由 CalenorConsoleUI 注入
@property (nonatomic, copy, nullable) void (^onBackToConsole)(void);
/// 作为控制台同尺寸 HUD 设置页呈现时，符号返回通过此回调恢复 Dango 音乐画布。
@property (nonatomic, copy, nullable) void (^onDismissHudSettings)(void);
- (void)presentHudSettings;

// v1.9.0 私人漫游模式引擎（漫游页与黑胶弹窗顶部漫游选项共用）：
//  默认模式=智能漫游列表 / 熟悉模式=我喜欢的音乐 / 探索模式=官方推荐歌单随机 /
//  场景模式（伤感/运动/助眠…14 个）=按关键词匹配官方歌单。
+ (NSArray<NSString *> *)roamCoreModes;
+ (NSArray<NSString *> *)roamSceneModes;
/// 与 roamSceneModes 一一对应的 SF Symbol 名（只读缓存，不在滚动/重绘里新建）。
+ (NSArray<NSString *> *)roamSceneIcons;
/// 带 NEW 角标的场景名集合。
+ (NSSet<NSString *> *)roamSceneNewBadges;
+ (NSString *)roamModeDesc:(NSString *)mode;
/// 「选项 → 请求」单源：点击起播与接口探测都走这里，禁止两处各写一套。
/// 返回 @{@"path": …, @"params": …}；场景具体端点/参数值待报告 42 映射表细化。
+ (NSDictionary *)roamRequestForMode:(NSString *)mode;
/// 场景网格单元格（图标 + 文字 + NEW 角标），Workbench 页与黑胶弹窗共用同一套构造。
+ (UIButton *)roamSceneChipWithMode:(NSString *)mode frame:(CGRect)frame active:(BOOL)active;
/// 漫游接口全项探测：3 模式 + 35 场景逐项真实请求（300ms 间隔），回主线程返回结果行数组。
/// 行字段：index/name/url/params/http/code/count/titles/verdict/signature。
+ (void)runRoamProbe:(void (^)(NSArray<NSDictionary *> *))done;
+ (void)launchRoamMode:(NSString *)mode completion:(void (^)(BOOL ok))done;
@end

NS_ASSUME_NONNULL_END
