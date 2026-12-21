// CalenorTheme.h — v1.2.0-ui-preview 设计 Token 与浅白液态玻璃材质中心。
// 单例；档位/强调色持久化在 CalenorConfig 泛型键（ui_glass_level / ui_accent_idx），不改 CalenorConfig 接口。
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, CalenorGlassLevel) {
    CalenorGlassLevelOff = 0,      // 关闭：轻量半透明浅色纯色（禁止死白不透明）
    CalenorGlassLevelLight = 1,    // 轻透
    CalenorGlassLevelStandard = 2, // 标准（默认）
    CalenorGlassLevelClear = 3     // 通透
};

// R26 E2（用户定稿两档）：毛玻璃质感档位。与旧 glassLevel 并存——
// glassLevel 是 v1.8.0 前的四档历史键（现仅作迁移来源），glassTier 才是当前 UI 暴露的两档。
// 配置键 ui_glass_tier；越界钳制回 0（更通透，默认档）。
typedef NS_ENUM(NSInteger, CalenorGlassTier) {
    CalenorGlassTierClear = 0, // 更通透：最薄最清（默认）
    CalenorGlassTierFrost = 1, // 更磨砂：厚奶雾
};

// R10 音乐面板材质。仅 iPad 横屏的 Sidebar 使用更透一档的蒙版；手机与其他调用方保持原标准材质。
typedef NS_ENUM(NSInteger, CalenorThemeMaterial) {
    CalenorThemeMaterialStandard = 0, // 控制台/音乐窗口：iPad 使用窗口 veil Token
    CalenorThemeMaterialSidebar  = 1, // 音乐侧栏：iPad 使用更透一档的侧栏 veil Token
    CalenorThemeMaterialSelection = 2, // 【-34 双层】内层选中胶囊：veil 更实一档，与外卡拉开透明度差
    CalenorThemeMaterialBar = 3, // -38 V2：底栏纯模糊 veil 0
    // R27 G1：设置白色区块（控制台卡片 / 侧栏设置块 / 搜索栏 / 账号底）。
    // 必须走真实磨砂而不是 frost veil 浅色填充；玻璃关闭时仍保留 G2 描边 + 高光圈，不退回纯白实心块。
    CalenorThemeMaterialSettingsBlock = 4
};

@interface CalenorTheme : NSObject
+ (nullable UIView *)veilViewInPanel:(UIView *)panel; // -37 J3：按 tag 0x6102 取 veil（与内部 refreshChrome 同源）

+ (instancetype)shared;

// 背景玻璃总开关（ui_glass_on），沿用已有配置和旧键迁移。
@property (nonatomic, assign) BOOL glassEnabled;
// 液态玻璃样式（ui_liquid_glass_on，默认 YES）。iOS 26+ 使用 UIGlassEffect，
// 较早系统使用系统模糊与静态高光。关闭此项时使用常规毛玻璃。
@property (nonatomic, assign) BOOL liquidGlassEnabled;
// 面板自定义背景是否生效（开开关且图在）：设置区块据此转更透的玻璃卡（白底 8%~14% 蒙版），
// 仅 UI 观感标记，不落盘；由 MenuPanel/ConsoleUI 在背景状态变化时同步。
@property (nonatomic, assign) BOOL customBackgroundActive;
// -43 R16：毛玻璃 FX 建销取证（当前池化只增不销；destroy 恒 0 为架构事实，非漏统计）
@property (nonatomic, readonly) NSUInteger glassFxCreateCount;
@property (nonatomic, readonly) NSUInteger glassFxDestroyCount;
// R20 性能审计取证（标量，热路径零分配）：
// glassActiveCount = 当前由本类登记在册、未被销毁的 UIVisualEffectView 数（音乐面板打开时用于核对层数上限）
// glassRefreshCount = applyGlassToPanel:/refreshChromeForPanel: 真正执行了层写入的累计次数
// glassRefreshSkippedCount = 上述调用因“面板签名未变”而早退的累计次数
// glassRefreshLastSecond = 最近 1 秒窗口内真正执行的 refresh 次数（静止时应为 0）
@property (nonatomic, readonly) NSInteger glassActiveCount;
@property (nonatomic, readonly) NSInteger glassRefreshCount;
@property (nonatomic, readonly) NSInteger glassRefreshSkippedCount;
@property (nonatomic, readonly) NSInteger glassRefreshLastSecond;
// R20-P0：玻璃未通过健康校验（未入窗/bounds 为零/fx 未挂载/effect 缺失）而留待重试的累计次数。
@property (nonatomic, readonly) NSInteger glassRetryCount;
// R20-P0 第五轮：当前真正挂载入窗（含有效 bounds + 系统模糊 fx）的面板数；与 glassActiveCount 对照可判断“登记了但没挂上”。
@property (nonatomic, readonly) NSInteger glassMountedCount;
// P0 第五轮后续：重试退避——当前处于退避窗口的面板数；已退避到封顶档（2s）未成功的面板数。
@property (nonatomic, readonly) NSInteger glassRetryBackoffActive;
@property (nonatomic, readonly) NSInteger glassRetryGiveupCount;
// 玻璃档位（旧键，v1.8.0 起仅作迁移来源，不再暴露 UI）
@property (nonatomic, assign) CalenorGlassLevel glassLevel;
// R26 E2：毛玻璃质感两档（更通透 / 更磨砂）。写 ui_glass_tier，越界钳制回更通透（默认档）。
// 档位参与玻璃签名，切档后 applyGlassToPanel: 不再早退。
@property (nonatomic, assign) CalenorGlassTier glassTier;
// R26 E2：两档显示名（@[@"更通透", @"更磨砂"]），供设置页段控件使用。
+ (NSArray<NSString *> *)glassTierNames;
// 强调色索引 0..5，写入即持久化。
@property (nonatomic, assign) NSInteger accentIndex;
// 玻璃强度 0~1（默认 1.0=档位默认蒙版；调小更透），持久化 ui_glass_strength。
@property (nonatomic, assign) CGFloat glassStrength;
// 控制台页面转场开关（读 ui_transition_on，默认 YES；性能模式强制关，不落盘覆盖用户选择）。
@property (nonatomic, assign) BOOL transitionEnabled;
// R10 音乐动画开关（读 ui_music_animation_on，默认 YES；性能模式强制关，不落盘覆盖用户选择）。
// 界面组页面切换必须用 musicPageTransitionDuration：为 0 时直接提交最终状态，不能进入 UIView/CoreAnimation 动画路径。
@property (nonatomic, assign) BOOL musicAnimationsEnabled;

#pragma mark - 颜色 Token（浅白玻璃上的深色文字体系）
+ (UIColor *)labelColor;          // 主文字（近黑）
+ (UIColor *)secondaryLabelColor; // 次要文字
+ (UIColor *)tertiaryLabelColor;  // 辅助/占位文字
+ (UIColor *)cardFillColor;       // 内容卡片（比面板更实的浅白，保证正文对比）
+ (UIColor *)hairlineColor;       // 分隔线/细描边
+ (UIColor *)panelFallbackColor;  // 玻璃关闭档面板底色（非死白）
+ (UIColor *)dangerColor;         // 危险操作（禁用插件）

#pragma mark - 强调色（6 预设，克制不堆色；含用户点名的紫色）
- (UIColor *)accentColor;     // 当前强调色
- (UIColor *)accentSoftColor; // 强调色浅底（导航选中/芯片）
- (BOOL)prefersGlassSelectionHighlight; // 液态玻璃开启时：选中态用高亮半透明，不压蓝/红色
+ (NSArray<UIColor *> *)accentPalette;
+ (NSArray<NSString *> *)accentNames;
// A：高亮白（蛋白光）外发光。柔光档默认；强光档为备选强度。常量可调，不随每帧重算。
+ (UIColor *)accentGlowColor;
+ (UIColor *)accentGlowColorBright;
+ (CGFloat)accentGlowRadius;
+ (CGFloat)accentGlowRadiusBright;
// 给强调色实心控件（开关打开态/主按钮）加一圈低 alpha 白晕；strong=YES 走强光档。
+ (void)applyAccentGlowToView:(UIView *)view strong:(BOOL)strong;

#pragma mark - 尺寸/动效 Token
// R32C P2：字号层级（页面标题 / 分区标题 / 行标题 / 说明）单源，避免各页散落魔法数。
+ (UIFont *)fontPageTitle;    // 20 Semibold：页面主标题
+ (UIFont *)fontSectionTitle; // 12 Semibold：分区小标题（次级色）
+ (UIFont *)fontRowTitle;     // 14 Medium：开关/滑杆行标题
+ (UIFont *)fontCaption;      // 11 Regular：副文案/说明
+ (CGFloat)radiusCard;        // 页面内容卡片圆角
+ (CGFloat)radiusControl;     // 小控件圆角
+ (CGFloat)radiusMusicWindow; // R10 音乐窗口圆角 30（窗口拥有方设置 layer.cornerRadius）
+ (CGFloat)radiusMusicSidebar;// R10 音乐侧栏圆角 22（界面组设置 layer.cornerRadius）
+ (NSTimeInterval)transitionDuration; // 控制台页面容器转场时长
+ (NSTimeInterval)musicPageTransitionDuration; // 音乐页面淡入+横滑时长；0=完全跳过动画代码路径
+ (NSTimeInterval)musicWindowOpenDuration;    // 音乐窗口只淡入时长；0=直接显示，禁止缩放

// 已确认默认留白 10pt；默认宽高比例仍为临时 Token，等待 MainAgent 确认。用户已保存 frame 始终优先。
// 集中保留以便 MainAgent 确认后一次调整，不在业务代码散落魔法数。
+ (CGFloat)musicWindowDefaultInset;      // 已确认 10pt
+ (CGFloat)musicWindowDefaultWidthRatio;  // 当前临时值 1.0
+ (CGFloat)musicWindowDefaultHeightRatio; // 当前临时值 1.0
// iPad 横屏玻璃蒙版透明度；精确数值待真机/用户确认，手机仍走原 0.86。
+ (CGFloat)musicWindowVeilAlpha;
+ (CGFloat)musicWindowBackdropVeilAlpha; // -38 V2
+ (CGFloat)musicBarVeilAlpha; // -38 V2 // A13 后 .75
+ (CGFloat)musicSidebarVeilAlpha;// A13 后 .58；-34 双层后 .50
+ (CGFloat)musicSelectionVeilAlpha; // 【-34 双层】内选中胶囊 .80
// 控制台 iPad 横屏内容遮罩：仅用于阻断游戏 HUD 文字穿模，不改变手机分支。
+ (CGFloat)consoleContentScrimAlpha; // 当前 .94，可随真机观感调整

#pragma mark - 液态玻璃应用（重复调用安全：内部按 tag 复用/替换层）
// 独立胶囊与面板共用材质选择，背景总开关关闭时返回 nil。
- (nullable UIVisualEffect *)backgroundGlassEffect;
// 在 panel 最底层装/换 UIVisualEffectView+白蒙版+亮边+顶部细高光；Off 档移除并回退浅色纯色。
- (void)applyGlassToPanel:(UIView *)panel;
// R10：按材质应用系统毛玻璃；Off 档统一移除 UIVisualEffectView/蒙版/高光，回退 panelFallbackColor。
// 可重复调用；Sidebar 仅 iPad 横屏降低 veil alpha，手机自动按 Standard，保持手机分支不变。
- (void)applyGlassToPanel:(UIView *)panel material:(CalenorThemeMaterial)material;
// R26 E2：批量失效——清掉所有已登记面板的玻璃签名/已验证标记/阴影签名，
// 让下一次 applyGlassToPanel: 无条件重应用（切档、切开关后调用）。
- (void)invalidateAllGlassPanels;
// R107：单面板显式失效（宿主重新显示时强制补一次玻璃 apply，避免旧签名早退漏刷）。
- (void)invalidateGlassForPanel:(UIView *)panel;
// R107：空闲预热共享 Clear 玻璃材质，把首次 UIGlassEffect materialize 成本移出首次开面板。
- (void)prewarmNativeGlassIfNeeded;
// R27 G1（用户最满意、优先级最高）：控制台五页所有设置白色区块统一改毛玻璃。
// cardIn:width:height: 是控制台所有设置卡片的唯一工厂，在那里接入本方法即一次覆盖全部、不漏任何一块。
// 内部走 CalenorThemeMaterialSettingsBlock：G2 描边（淡白 0.8pt）+ 高光圈 + G3 专用磨砂度（介于两档之间）；
// 玻璃总开关关闭时同样保留 G2 描边 + 高光圈，不退回纯白实心块。
+ (void)applySettingsBlockStyle:(UIView *)view;
// R20：非必要层替代方案——不建 UIVisualEffectView，浅 frost 半透明填充 + 描边（零实时模糊采样）。
- (void)applyVeilToPanel:(UIView *)panel material:(CalenorThemeMaterial)material;
// R55：标记音乐面板左侧导航栏的「设置」/搜索胶囊：保持原生液态玻璃，仅比导航玻璃微实一点点（+0.045 veil）。
- (void)markDangoSidebarCapsule:(UIView *)panel;
- (void)markGlassNoRim:(UIView *)panel; // R123：小型液态玻璃按钮不画外描边/顶高光
- (BOOL)glassNoRimForPanel:(UIView *)panel;
// R20-P0：面板当前玻璃是否已健康挂载；未验证时由 layout/入窗时机调用 retryGlassIfNeeded: 兜底重试。
// R32：retry 入口带冷却（最小间隔）+ 收敛终止（连续失败达上限进 giveup 终态，显式失效才复位）；
// applyGlassToPanel: 另带同一帧去重标量门禁。
- (BOOL)glassNeedsRetry:(UIView *)panel;
- (void)retryGlassIfNeeded:(UIView *)panel;
// R20 light frost：供欢迎卡等次级表面复用的通透浅填充与 alpha（欢迎卡 veil 自行控制 ≤0.30）。
+ (UIColor *)lightFrostFill;
+ (CGFloat)lightFrostVeilAlpha;

#pragma mark - R10 音乐窗口/页面状态（iPad 横屏；配置键 ui_music_window_x/y/w/h、ui_music_last_page）
// 窗口拥有方在音乐模式目标 frame 计算处调用；返回四周 10pt 留白的 frame，正常横屏最小 880×480，
// 极端分屏按可用面积钳制；尺寸恢复按比例适配分屏。非 iPad 横屏原样返回 bounds。
+ (CGRect)musicWindowFrameForBounds:(CGRect)bounds;
// 在拖动/缩放真正提交后调用；只保存比例，不在布局/转场期间写盘。
+ (void)rememberMusicWindowFrame:(CGRect)frame forBounds:(CGRect)bounds;
// 当前音乐页面由界面组写入/恢复；空串表示未设置。仅 iPad 横屏音乐窗口读写。
@property (nonatomic, copy) NSString *musicLastPage;
// panel frame 变化后刷新阴影路径与背景层（轻量，可随布局调用）。
- (void)refreshChromeForPanel:(UIView *)panel;

@end

// v1.7.0：CSS 式液态玻璃「收尾层」（苹果 Liquid Glass 视觉要素的 CALayer 近似）：
//   顶部斜向高光 + 0.5pt 亮边（specular）+ 底部内阴影 + 强度联动。
// 供灵动岛/悬浮球/回退路径面板等「无法使用 Metal 折射」或「持续显示」的表面复用；
// 静态 CALayer，零每帧开销。重复调用安全（内部按 tag 清旧建新）。
void CalenorThemeApplyLiquidFinish(UIView *view, CGFloat radius);
// R10 音乐窗口专用打开动画：只改 alpha，绝不写 transform；时长为 0 时直接返回，无动画/计时器。
void CalenorThemeAnimateMusicWindowOpen(UIView *view);
// 移除收尾层（玻璃开关关到毛玻璃时用）
void CalenorThemeRemoveLiquidFinish(UIView *view);

NS_ASSUME_NONNULL_END
