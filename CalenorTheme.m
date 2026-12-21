// CalenorTheme.m — 实现见头注释；所有参数集中在此，禁止业务代码散落魔法数。
#import "CalenorTheme.h"
#import "CLNGlassBridge.h"
#import "CalenorConfig.h"
#import "CalenorPerfLog.h"
#import <objc/runtime.h>
#import <stdatomic.h>

// r7：面板投影路径缓存键（避免每次开合重建 UIBezierPath 与 shadowPath）
static char kCalenorShadowPathKey; // 取地址作为关联对象键（零成本、进程内唯一）
static char kCalenorShadowRadiusKey; // -42 R13：shadowPath 缓存同时记圆角（圆角变化时失效重建）
static char kCalenorPanelMaterialTagKey; // -43 R16：面板阴影/层次按材质身份分档
static char kCalenorAppliedGlassStyleKey; // 每个 UIVisualEffectView 独立记录，避免全局样式状态串面板
static char kCalenorGlassSignatureKey; // R20：面板玻璃签名（尺寸/圆角/材质/开关/veil），未变即早退
static char kCalenorGlassVerifiedKey; // R20-P0：玻璃是否已健康挂载；未验证不缓存签名，允许重试
static char kCalenorGlassPrevOnKey; // R20-P0：上次玻璃开关态，用于 off→on 无条件重建
static char kCalenorShadowSignatureKey; // R20：阴影签名，未变不写 layer
static char kCalenorShadowScalarKey; // R32：阴影标量打包（材质|pad|档位），未变早退，免拼签名串
static char kCalenorGlassRetryLevelKey; // P0：退避档 0..3（封顶 2s）
static char kCalenorGlassRetryNextAtKey; // P0：下次允许重试的时间戳（CFAbsoluteTime）
static char kCalenorGlassLastApplyKey;  // R32 防循环：本面板最近一次真正执行 apply 的时间戳（冷却 + 本帧去重标量门禁）
static char kCalenorGlassGiveupKey;     // R32 防循环：连续重试耗尽后的终态标记（收敛终止；显式失效才复位）
static char kCalenorGlassFailCountKey; // R32 防循环：连续失败次数（与退避档解耦，达上限即 giveup）
static char kCalenorGlassRegisteredKey; // R47：面板已登记进弱引用表（避免每次 apply 线性查重）
static char kCalenorGlassFxTokenKey;    // R47：FX 生命周期令牌（dealloc 自动回收在册计数）
static char kCalenorLiquidFinishSignatureKey;
static char kDangoSettingsCapsuleKey; // R55：音乐面板左侧「设置」/搜索胶囊（与导航液态玻璃同步，只微实一点点）
static char kCalenorGlassNoRimKey; // R123：小型玻璃按钮/胶囊不画外描边/顶高光（用户反馈液态玻璃里再描边丑）

// R47：UIVisualEffectView 池化不销毁导致 glassActiveCount 只增不减（194 在册 / 19 挂载的假象）。
// 给每个 fx 挂一个令牌，fx 真正 dealloc 时原子回减在册计数，统计与真实存活层数一致。
@interface CalenorGlassFxToken : NSObject
@property (nonatomic, copy) void (^onDealloc)(void);
@end
@implementation CalenorGlassFxToken
- (void)dealloc { if (_onDealloc) _onDealloc(); }
@end

// R47：默认走系统毛玻璃 UIBlurEffect（与“毛玻璃”同成本），UIGlassEffect 仅在显式开启 ui_glass_native 时启用。
// 用户诉求：液态玻璃开销要跟毛玻璃一样便宜；静态高光/勾边仍由 refreshChromeForPanel + CalenorThemeApplyLiquidFinish 保留。
static NSString *const kCalenorGlassNativeKey = @"ui_glass_native";

static NSString *const kCalenorGlassLevelKey = @"ui_glass_level";
static NSString *const kCalenorAccentIndexKey = @"ui_accent_idx";
static NSString *const kCalenorGlassStrengthKey = @"ui_glass_strength";
static NSString *const kCalenorGlassOnKey = @"ui_glass_on"; // v1.8.0：统一毛玻璃开关
static NSString *const kCalenorGlassTierKey = @"ui_glass_tier"; // R26 E2：毛玻璃质感两档
static NSString *const kCalenorLiquidGlassOnKey = @"ui_liquid_glass_on";

// 挂在面板上的材质层 tag（避免与旧 CalenorMenuPanel 诊断/关于 tag 0x5960~0x5963 冲突）
static const NSInteger kCalenorTagGlassEffect = 0x6101;
static const NSInteger kCalenorTagGlassVeil   = 0x6102;
static const NSInteger kCalenorTagGlassTopHi  = 0x6103;

// 动态查找让使用 iOS 16 SDK 的 Theos 构建也能在新系统上启用原生玻璃。
@protocol CalenorSystemGlassEffect <NSObject>
+ (UIVisualEffect *)effectWithStyle:(NSInteger)style;
- (void)setInteractive:(BOOL)interactive;
- (void)setTintColor:(UIColor *)color;
@end

static Class<CalenorSystemGlassEffect> CalenorSystemGlassClass(void) {
    // 纯运行时查找：iOS 26 才有 UIGlassEffect；旧系统 NSClassFromString 返回 nil，调用方自然回退 UIBlurEffect。
    // 不用 @available(iOS 26.0, *)：iOS 16.5 SDK 交叉编译会生成 __isOSVersionAtLeast，导致链接期 undefined symbol。
    return NSClassFromString(@"UIGlassEffect");
}

static UIView *CalenorDirectSubview(UIView *view, NSInteger tag) {
    for (UIView *subview in view.subviews) {
        if (subview.tag == tag) return subview;
    }
    return nil;
}

static UIVisualEffectView *CalenorPanelEffectView(UIView *panel) {
    UIView *view = CalenorDirectSubview(panel, kCalenorTagGlassEffect);
    return [view isKindOfClass:UIVisualEffectView.class] ? (UIVisualEffectView *)view : nil;
}

// R26 E2：两档五维参数表（唯一数据源；UI 与玻璃写入都只读这里，不在业务代码散落魔法数）。
//   材质：更通透 = UltraThin（最薄），更磨砂 = Regular（厚奶雾）
//   蒙版倍率：作用在材质 veil alpha 上（越低越透）
//   勾边 / 高光：绝对 alpha（不再随材质变化）
//   阴影倍率：作用在 refreshChromeForPanel: 的 shadowOpacity 上
typedef struct {
    UIBlurEffectStyle style;
    CGFloat veilMul;
    CGFloat borderAlpha;
    CGFloat topHiAlpha;
    CGFloat shadowMul;
} CalenorGlassTierParams;

static CalenorGlassTierParams CalenorTierParamsFor(CalenorGlassTier tier) {
    if (tier == CalenorGlassTierClear) {
        // 更通透：UltraThin 最薄材质 + 薄蒙版 + 弱勾边/高光 + 轻投影（液态玻璃薄边感）
        return (CalenorGlassTierParams){
            UIBlurEffectStyleSystemUltraThinMaterialLight, 0.50, 0.36, 0.10, 0.80
        };
    }
    // 更磨砂：Thin 厚奶雾材质 + 奶雾蒙版 + 强勾边/高光 + 沉投影（厚雾边缘反光）
    return (CalenorGlassTierParams){
        UIBlurEffectStyleSystemThinMaterialLight, 1.25, 0.55, 0.18, 1.05
    };
}

// P1-2：设置块/搜索栏玻璃与主面板同源（Standard veil 基准），仅在档位倍率之上叠 1.12 微磨砂，
// 比主面板厚一点点即可，不再高透；旧值 0.55 把蒙版压到比主面板还薄，是区块“太透”的根因。
static const CGFloat kCalenorSettingsBlockVeilMul = 0.55; // R55：恢复上传版液态玻璃配比（设置块靠原生 UIGlassEffect 出液态感，不靠白雾）
// 自定义背景生效时：设置区块白底降到 8%~14% 白蒙版（取 0.10），照片可透出来，
// 轻磨砂层由系统模糊承担；遮罩深度滑杆只管照片暗化，不进这套蒙版。
static const CGFloat kCalenorSettingsBlockCustomBgVeilAlpha = 0.10;
// R27 G2：设置块描边宽度（淡白 0.8pt）+ 玻璃关闭时保留的高光圈 alpha。
static const CGFloat kCalenorSettingsBlockBorderWidth = 0.8; // R55：上传版设置块描边（液态高光边）
static const CGFloat kCalenorSettingsBlockOffHiAlpha  = 0.18;
// 外圈/区块描边统一纯白（杜绝 accent 青蓝圈）：淡白泛光 α 0.08~0.12，普通层 0.10，设置块 0.12。
static const CGFloat kCalenorBorderAlphaStandard = 0.10;
static const CGFloat kCalenorBorderAlphaBlock   = 0.12; // R55：上传版设置块描边 alpha

@implementation CalenorTheme {
    _Atomic NSUInteger _glassFxCreateCount;
    _Atomic NSInteger _glassActiveCount;
    _Atomic NSInteger _glassRefreshCount;
    _Atomic NSInteger _glassRefreshSkippedCount;
    _Atomic NSInteger _glassRetryFailedCount;
    CFAbsoluteTime _refreshStamps[32]; // R20：最近 1 秒 refresh 时间戳环形槽，热路径零分配
    NSUInteger _refreshStampHead;
    // 弱引用登记面板（非 retain），供 mounted_count 快照核对哪些槽真正挂载入窗。
    NSPointerArray *_glassPanelRefs;
}
- (NSUInteger)glassFxCreateCount { return atomic_load(&_glassFxCreateCount); }
- (NSUInteger)glassFxDestroyCount { return 0; } // 池化面板/FX 不销毁；无可 hook 的 dealloc 建销路径
- (NSInteger)glassActiveCount { return atomic_load(&_glassActiveCount); }
- (NSInteger)glassRefreshCount { return atomic_load(&_glassRefreshCount); }
- (NSInteger)glassRefreshSkippedCount { return atomic_load(&_glassRefreshSkippedCount); }
- (NSInteger)glassRetryCount { return atomic_load(&_glassRetryFailedCount); }
// R47：清理弱引用表中的已释放槽位，避免 194 个历史面板逐项扫描（诊断/计数热路径）。
- (void)compactGlassPanelRefs {
    if (!_glassPanelRefs || _glassPanelRefs.count == 0) return;
    BOOL hasNil = NO;
    for (NSUInteger i = 0; i < _glassPanelRefs.count; i++) {
        if ([_glassPanelRefs pointerAtIndex:i] == NULL) { hasNil = YES; break; }
    }
    if (!hasNil) return;
    NSPointerArray *fresh = [NSPointerArray pointerArrayWithOptions:NSPointerFunctionsWeakMemory | NSPointerFunctionsObjectPersonality];
    for (NSUInteger i = 0; i < _glassPanelRefs.count; i++) {
        void *p = [_glassPanelRefs pointerAtIndex:i];
        if (p) [fresh addPointer:p];
    }
    _glassPanelRefs = fresh;
}
- (void)registerGlassPanel:(UIView *)panel {
    if (!panel) return;
    if (objc_getAssociatedObject(panel, &kCalenorGlassRegisteredKey)) return; // R47：已登记面板 O(1) 早退
    if (!_glassPanelRefs) {
        _glassPanelRefs = [NSPointerArray pointerArrayWithOptions:NSPointerFunctionsWeakMemory | NSPointerFunctionsObjectPersonality];
    } else if (_glassPanelRefs.count > 32) {
        [self compactGlassPanelRefs];
    }
    for (NSUInteger i = 0; i < _glassPanelRefs.count; i++) {
        if ([_glassPanelRefs pointerAtIndex:i] == (__bridge void *)panel) {
            objc_setAssociatedObject(panel, &kCalenorGlassRegisteredKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            return;
        }
    }
    [_glassPanelRefs addPointer:(__bridge void *)panel];
    objc_setAssociatedObject(panel, &kCalenorGlassRegisteredKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
- (NSInteger)glassMountedCount {
    if (!_glassPanelRefs) return 0;
    [self compactGlassPanelRefs];
    NSInteger count = 0;
    for (NSUInteger i = 0; i < _glassPanelRefs.count; i++) {
        UIView *panel = (__bridge UIView *)[_glassPanelRefs pointerAtIndex:i];
        if (!panel) continue;
        UIVisualEffectView *fx = CalenorPanelEffectView(panel);
        if ([self glassIsHealthy:panel on:YES fx:fx]) count++;
    }
    return count;
}

// P0 第五轮后续：退避档级 0..3（仅作计数/展示封顶，v2 重试间隔固定 5s，不再按档级递增）。
static const NSInteger kGlassRetryBackoffMaxLevel = 3;

// R32 防玻璃无限重刷循环：
//   冷却：自动重试入口两次真正 apply 之间的最小间隔（秒）。退避之外再加一道标量门禁，
//         避免 frameTick/drawPass 每遍 repaint 都把重试放出来。
//   本帧去重：同一帧（≤1/60s）内对同一面板的重复 apply 直接跳过（签名/健康仍由既有门禁复核）。
//   收敛终止：连续失败达到上限后进入 giveup 终态，停止自动重试；只有显式失效
//         （invalidateAllGlassPanels / 切档切开关 / 几何失配直接 apply）才复位。
static const NSTimeInterval kGlassApplyCooldownSec    = 0.25;
static const NSTimeInterval kGlassFrameDedupSec       = 1.0 / 60.0;
// P0 v2：连续失败 3 次即进 giveup 终态；失败后 5s 单次复查，不再走指数退避连环重试。
static const NSInteger kGlassMaxConsecutiveRetries   = 3;
static const NSTimeInterval kGlassHealthRecheckSec  = 5.0;
- (NSInteger)retryLevelForPanel:(UIView *)panel {
    NSNumber *level = objc_getAssociatedObject(panel, &kCalenorGlassRetryLevelKey);
    return level ? level.integerValue : 0;
}
- (CFAbsoluteTime)retryNextAtForPanel:(UIView *)panel {
    NSNumber *nextAt = objc_getAssociatedObject(panel, &kCalenorGlassRetryNextAtKey);
    return nextAt ? nextAt.doubleValue : 0.0;
}
- (CFAbsoluteTime)glassLastApplyAtForPanel:(UIView *)panel {
    NSNumber *last = objc_getAssociatedObject(panel, &kCalenorGlassLastApplyKey);
    return last ? last.doubleValue : 0.0;
}
- (BOOL)glassGiveupForPanel:(UIView *)panel {
    NSNumber *giveup = objc_getAssociatedObject(panel, &kCalenorGlassGiveupKey);
    return giveup.boolValue;
}
- (NSInteger)glassFailCountForPanel:(UIView *)panel {
    NSNumber *n = objc_getAssociatedObject(panel, &kCalenorGlassFailCountKey);
    return n ? n.integerValue : 0;
}
- (NSInteger)glassRetryBackoffActive {
    if (!_glassPanelRefs) return 0;
    [self compactGlassPanelRefs];
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    NSInteger count = 0;
    for (NSUInteger i = 0; i < _glassPanelRefs.count; i++) {
        UIView *panel = (__bridge UIView *)[_glassPanelRefs pointerAtIndex:i];
        if (panel && now < [self retryNextAtForPanel:panel]) count++;
    }
    return count;
}
- (NSInteger)glassRetryGiveupCount {
    if (!_glassPanelRefs) return 0;
    [self compactGlassPanelRefs];
    NSInteger count = 0;
    for (NSUInteger i = 0; i < _glassPanelRefs.count; i++) {
        UIView *panel = (__bridge UIView *)[_glassPanelRefs pointerAtIndex:i];
        // R32：以 giveup 终态标记为准；旧档级封顶也算已耗尽重试。
        if (panel && ([self glassGiveupForPanel:panel] || [self retryLevelForPanel:panel] >= kGlassRetryBackoffMaxLevel)) count++;
    }
    return count;
}
- (NSInteger)glassRefreshLastSecond {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    NSInteger count = 0;
    for (NSUInteger i = 0; i < 32; i++) {
        if (_refreshStamps[i] > 0.0 && (now - _refreshStamps[i]) <= 1.0) count++;
    }
    return count;
}
- (void)recordGlassRefresh {
    atomic_fetch_add(&_glassRefreshCount, 1);
    _refreshStamps[_refreshStampHead] = CFAbsoluteTimeGetCurrent();
    _refreshStampHead = (_refreshStampHead + 1) % 32;
}
// -37 J3：veil 身份访问器（槽清零不再靠 contentView.firstObject）
+ (UIView *)veilViewInPanel:(UIView *)panel {
    return CalenorDirectSubview(CalenorPanelEffectView(panel).contentView, kCalenorTagGlassVeil);
}

+ (instancetype)shared {
    static CalenorTheme *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ inst = [[CalenorTheme alloc] init]; });
    return inst;
}

#pragma mark - 持久化档位

- (BOOL)glassEnabled {
    if ([CalenorConfig shared].perfMode) return NO; // R131：性能模式彻底关闭液态玻璃/模糊层，游戏优先
    // 未落盘时按旧键迁移：旧玻璃档≠关闭 且 旧折射开关开 → 默认开（保持用户既有观感）。
    BOOL legacy = (self.glassLevel != CalenorGlassLevelOff) &&
                  [[CalenorConfig shared] boolForKey:@"ui_lg_on" default:YES];
    return [[CalenorConfig shared] boolForKey:kCalenorGlassOnKey default:legacy];
}
- (void)setGlassEnabled:(BOOL)on {
    [[CalenorConfig shared] setBool:on forKey:kCalenorGlassOnKey];
}

- (BOOL)liquidGlassEnabled {
    return [[CalenorConfig shared] boolForKey:kCalenorLiquidGlassOnKey default:YES];
}

- (void)setLiquidGlassEnabled:(BOOL)on {
    [[CalenorConfig shared] setBool:on forKey:kCalenorLiquidGlassOnKey];
}

- (CalenorGlassLevel)glassLevel {
    NSInteger v = [[CalenorConfig shared] integerForKey:kCalenorGlassLevelKey default:CalenorGlassLevelStandard];
    if (v < CalenorGlassLevelOff || v > CalenorGlassLevelClear) v = CalenorGlassLevelStandard;
    return (CalenorGlassLevel)v;
}
- (void)setGlassLevel:(CalenorGlassLevel)glassLevel {
    if (glassLevel < CalenorGlassLevelOff || glassLevel > CalenorGlassLevelClear) return;
    [[CalenorConfig shared] setInteger:glassLevel forKey:kCalenorGlassLevelKey];
}

// R26 E2：两档；越界钳制回 0（最通透），与 CalenorConfig / ConsoleUI 钳制口径一致。
- (CalenorGlassTier)glassTier {
    NSInteger v = [[CalenorConfig shared] integerForKey:kCalenorGlassTierKey default:CalenorGlassTierClear];
    if (v != CalenorGlassTierClear && v != CalenorGlassTierFrost) v = CalenorGlassTierClear;
    return (CalenorGlassTier)v;
}
- (void)setGlassTier:(CalenorGlassTier)glassTier {
    NSInteger v = (glassTier == CalenorGlassTierFrost) ? CalenorGlassTierFrost : CalenorGlassTierClear;
    [[CalenorConfig shared] setInteger:v forKey:kCalenorGlassTierKey];
}
+ (NSArray<NSString *> *)glassTierNames {
    return @[@"更通透", @"更磨砂"];
}

- (NSInteger)accentIndex {
    NSInteger v = [[CalenorConfig shared] integerForKey:kCalenorAccentIndexKey default:0];
    if (v < 0 || v >= (NSInteger)CalenorTheme.accentPalette.count) v = 0;
    return v;
}
- (void)setAccentIndex:(NSInteger)accentIndex {
    if (accentIndex < 0 || accentIndex >= (NSInteger)CalenorTheme.accentPalette.count) return;
    [[CalenorConfig shared] setInteger:accentIndex forKey:kCalenorAccentIndexKey];
}

- (CGFloat)glassStrength {
    CGFloat v = [[CalenorConfig shared] floatForKey:kCalenorGlassStrengthKey default:1.0];
    if (!isfinite(v)) return 1.0;
    return MAX(0.0, MIN(1.0, v));
}
- (void)setGlassStrength:(CGFloat)glassStrength {
    if (!isfinite(glassStrength)) glassStrength = 1.0;
    [[CalenorConfig shared] setFloat:MAX(0.0, MIN(1.0, glassStrength)) forKey:kCalenorGlassStrengthKey];
}

- (BOOL)transitionEnabled {
    // 保持控制台/手机原有页面转场规则；R10 音乐动画使用独立的 musicAnimationsEnabled。
    return [[CalenorConfig shared] boolForKey:@"ui_transition_on" default:YES];
}
- (void)setTransitionEnabled:(BOOL)transitionEnabled {
    [[CalenorConfig shared] setBool:transitionEnabled forKey:@"ui_transition_on"];
}

- (BOOL)musicAnimationsEnabled {
    if ([CalenorConfig shared].perfMode) return NO;
    return [[CalenorConfig shared] boolForKey:@"ui_music_animation_on" default:YES];
}
- (void)setMusicAnimationsEnabled:(BOOL)enabled {
    [[CalenorConfig shared] setBool:enabled forKey:@"ui_music_animation_on"];
}
- (NSString *)musicLastPage {
    return [[CalenorConfig shared] objectForKey:@"ui_music_last_page" default:@""] ?: @"";
}
- (void)setMusicLastPage:(NSString *)musicLastPage {
    [[CalenorConfig shared] setObject:[musicLastPage copy] ?: @"" forKey:@"ui_music_last_page"];
    [[CalenorConfig shared] saveNow]; // 页面提交即落盘，重启后恢复，不依赖 0.5s 防抖窗口
}

#pragma mark - 颜色 Token

+ (UIColor *)labelColor          { return [UIColor colorWithRed:0.086 green:0.094 blue:0.114 alpha:1.0]; } // #16181D 近黑
// U-7 关玻璃可读性：次要/辅助文字在浅实底上也要过对比，不再靠白色微阴影遮羞。
+ (UIColor *)secondaryLabelColor { return [UIColor colorWithWhite:0.16 alpha:0.88]; }
+ (UIColor *)tertiaryLabelColor  { return [UIColor colorWithWhite:0.30 alpha:0.82]; }
+ (UIColor *)cardFillColor       { return [UIColor colorWithWhite:1.0 alpha:0.70]; } // R25：全区块统一浅白实底，文案卡与设置区块同材质
+ (UIColor *)hairlineColor       { return [UIColor colorWithWhite:1.0 alpha:0.16]; } // R25：随白度抬档 0.12→0.16，避免描边被吃掉
+ (UIColor *)panelFallbackColor  { return [UIColor colorWithWhite:1.0 alpha:1.0]; } // 关闭档：白色底（用户拍板墙调色默认白），文字不靠玻璃遮罩
+ (UIColor *)dangerColor         { return [UIColor colorWithRed:0.85 green:0.24 blue:0.24 alpha:1.0]; }

+ (NSArray<UIColor *> *)accentPalette {
    return @[
        [UIColor colorWithRed:0.180 green:0.608 blue:0.902 alpha:1.0], // 青蓝（默认）
        [UIColor colorWithRed:0.192 green:0.722 blue:0.573 alpha:1.0], // 薄荷
        [UIColor colorWithRed:0.949 green:0.600 blue:0.290 alpha:1.0], // 暖阳
        [UIColor colorWithRed:0.910 green:0.416 blue:0.573 alpha:1.0], // 玫瑰
        [UIColor colorWithRed:0.851 green:0.643 blue:0.255 alpha:1.0], // 琥珀
        [UIColor colorWithRed:0.541 green:0.420 blue:0.910 alpha:1.0], // 紫罗兰 #8A6BE8（用户点名要的好看紫色）
        [UIColor colorWithRed:0.992 green:0.988 blue:0.973 alpha:1.0], // 高亮白·蛋白光 #FDFCF8（旧纯白 1.0）
    ];
}
+ (NSArray<NSString *> *)accentNames { return @[@"青蓝", @"薄荷", @"暖阳", @"玫瑰", @"琥珀", @"紫罗兰", @"纯白"]; }

- (UIColor *)accentColor     { return CalenorTheme.accentPalette[(NSUInteger)self.accentIndex]; }
- (UIColor *)accentSoftColor { return [[self accentColor] colorWithAlphaComponent:0.14]; }
- (BOOL)prefersGlassSelectionHighlight { return self.liquidGlassEnabled && self.glassEnabled; }

// A：蛋白光外发光两档可调常量。柔光档（默认）α0.18 / 半径6；强光档（备选）α0.30 / 半径10。
static const CGFloat kCalenorAccentGlowAlphaSoft   = 0.18;
static const CGFloat kCalenorAccentGlowRadiusSoft  = 6.0;
static const CGFloat kCalenorAccentGlowAlphaBright  = 0.30;
static const CGFloat kCalenorAccentGlowRadiusBright = 10.0;

+ (UIColor *)accentGlowColor       { return [UIColor colorWithWhite:1.0 alpha:kCalenorAccentGlowAlphaSoft]; }
+ (UIColor *)accentGlowColorBright { return [UIColor colorWithWhite:1.0 alpha:kCalenorAccentGlowAlphaBright]; }
+ (CGFloat)accentGlowRadius        { return kCalenorAccentGlowRadiusSoft; }
+ (CGFloat)accentGlowRadiusBright  { return kCalenorAccentGlowRadiusBright; }

+ (void)applyAccentGlowToView:(UIView *)view strong:(BOOL)strong {
    if (!view) return;
    view.layer.masksToBounds = NO;
    view.layer.shadowColor = [UIColor whiteColor].CGColor;
    view.layer.shadowOpacity = strong ? (float)kCalenorAccentGlowAlphaBright : (float)kCalenorAccentGlowAlphaSoft;
    view.layer.shadowRadius = strong ? kCalenorAccentGlowRadiusBright : kCalenorAccentGlowRadiusSoft;
    view.layer.shadowOffset = CGSizeZero;
}

#pragma mark - 尺寸/动效 Token

#pragma mark - 尺寸/动效 Token

// R32C P2：字号层级单源（页面标题 20 / 分区标题 12 / 行标题 14 / 说明 11）
+ (UIFont *)fontPageTitle    { return [UIFont systemFontOfSize:20.0 weight:UIFontWeightSemibold]; }
+ (UIFont *)fontSectionTitle { return [UIFont systemFontOfSize:12.0 weight:UIFontWeightSemibold]; }
+ (UIFont *)fontRowTitle     { return [UIFont systemFontOfSize:14.0 weight:UIFontWeightMedium]; }
+ (UIFont *)fontCaption      { return [UIFont systemFontOfSize:11.0 weight:UIFontWeightRegular]; }

+ (CGFloat)radiusCard               { return 16.0; }
+ (CGFloat)radiusControl            { return 12.0; } // R32C P2：11→12，与芯片/行胶囊 12 统一
+ (CGFloat)radiusMusicWindow        { return 20.0; } // -42 R13 P1-6：外轮廓圆角单源 20pt（若用户要 25pt 改此 token 即可）
+ (CGFloat)radiusMusicSidebar       { return 20.0; }
+ (NSTimeInterval)transitionDuration {
    return [CalenorTheme shared].transitionEnabled ? 0.26 : 0.0; // R32C P2：0.24→0.26，与 musicPage 统一节奏
}
+ (NSTimeInterval)musicPageTransitionDuration {
    return [CalenorTheme shared].musicAnimationsEnabled ? 0.26 : 0.0;
}
+ (NSTimeInterval)musicWindowOpenDuration {
    return [CalenorTheme shared].musicAnimationsEnabled ? 0.20 : 0.0;
}
// 已确认默认留白；其余未确认观感继续保留为集中 Token，等待 MainAgent。
+ (CGFloat)musicWindowDefaultInset       { return 10.0; }
+ (CGFloat)musicWindowDefaultWidthRatio  { return 1.0; }
+ (CGFloat)musicWindowDefaultHeightRatio { return 1.0; }
// 临时材质值：保持当前可编译观感，确认后只改此处。
// 【覆盖 A13·更通透】用户显式要求降低 tint alpha/模糊强度，控制台/音乐窗/侧栏/底栏统一生效：
// veil 0.90→0.75（窗/控制台/底栏 Standard）、0.72→0.58（侧栏 Sidebar）；iPad 模糊 Thin→UltraThin（降一档）。
// R20 更通透：veil 白蒙版整体下调一档，磨砂质感仍由系统 UIBlurEffect 承担。
// R20 第九轮 E3：仅 veil/alpha 常量参数级下调（相对 -10%~-17%），材质/层结构/applyGlass/liquid 逻辑未动。
// Selection 选中胶囊承担文字对比，实度不动；Bar/Sidebar 为文字底衬，下调幅度保守取 -10% 左右。
+ (CGFloat)musicWindowVeilAlpha  { return 0.027; } // 控制台卡片 / 音乐窗：中性通透（原 0.032）
+ (CGFloat)musicWindowBackdropVeilAlpha { return 0.020; } // 背景蒙版（原 0.024）
+ (CGFloat)musicBarVeilAlpha { return 0.090; } // 悬浮底栏：独立于侧栏的实度（原 0.100，保守 -10%）
+ (CGFloat)musicSidebarVeilAlpha { return 0.057; } // 左导航：略实于主内容（原 0.064，保守 -11%）
+ (CGFloat)musicSelectionVeilAlpha { return 0.30; } // 选中胶囊保持实度，文字对比度不靠 veil 承担（不动）
// 非必要层（选中胶囊 / chip / 搜索框 / 工作台次级面板）的浅 frost 替代填充；无实时模糊采样。
+ (UIColor *)lightFrostFill { return [UIColor colorWithRed:0.957 green:0.965 blue:0.980 alpha:0.22]; }
+ (CGFloat)lightFrostVeilAlpha { return 0.20; } // 原 0.22，-9%
+ (CGFloat)consoleContentScrimAlpha { return 0.94; }

#pragma mark - R10 音乐窗口状态

+ (BOOL)r10_iPadLandscapeBounds:(CGRect)bounds {
    return [UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad && bounds.size.width > bounds.size.height;
}

+ (CGRect)musicWindowFrameForBounds:(CGRect)bounds {
    if (!bounds.size.width || !bounds.size.height || CGRectIsNull(bounds) || CGRectIsInfinite(bounds)
        || !isfinite(bounds.origin.x) || !isfinite(bounds.origin.y)
        || !isfinite(bounds.size.width) || !isfinite(bounds.size.height)) return bounds;
    // 非 iPad 横屏直接返回调用方 bounds，绝不改变手机/竖屏布局。
    if (![self r10_iPadLandscapeBounds:bounds]) return bounds;
    CalenorConfig *cfg = [CalenorConfig shared];
    CGFloat margin = [self musicWindowDefaultInset];
    CGFloat defaultWR = [self musicWindowDefaultWidthRatio];
    CGFloat defaultHR = [self musicWindowDefaultHeightRatio];
    CGFloat maxW = MAX(1.0, bounds.size.width - margin * 2.0);
    CGFloat maxH = MAX(1.0, bounds.size.height - margin * 2.0);
    CGFloat xr = [cfg floatForKey:@"ui_music_window_x" default:0.5];
    CGFloat yr = [cfg floatForKey:@"ui_music_window_y" default:0.5];
    CGFloat wr = [cfg floatForKey:@"ui_music_window_w" default:defaultWR];
    CGFloat hr = [cfg floatForKey:@"ui_music_window_h" default:defaultHR];
    if (!isfinite(xr)) xr = 0.5;
    if (!isfinite(yr)) yr = 0.5;
    if (!isfinite(wr)) wr = defaultWR;
    if (!isfinite(hr)) hr = defaultHR;
    CGFloat w = MAX(880.0, MIN(maxW, bounds.size.width * wr));
    CGFloat h = MAX(480.0, MIN(maxH, bounds.size.height * hr));
    // 极端分屏下尺寸钳制仍须完整落在可用区域内。
    w = MIN(w, maxW); h = MIN(h, maxH);
    CGFloat cx = MAX(margin + w * 0.5, MIN(bounds.size.width - margin - w * 0.5, bounds.size.width * xr));
    CGFloat cy = MAX(margin + h * 0.5, MIN(bounds.size.height - margin - h * 0.5, bounds.size.height * yr));
    return CGRectMake(cx - w * 0.5, cy - h * 0.5, w, h);
}

+ (void)rememberMusicWindowFrame:(CGRect)frame forBounds:(CGRect)bounds {
    if (![self r10_iPadLandscapeBounds:bounds] || CGRectIsNull(frame) || CGRectIsInfinite(frame)
        || !isfinite(frame.origin.x) || !isfinite(frame.origin.y)
        || !isfinite(frame.size.width) || !isfinite(frame.size.height)
        || frame.size.width <= 0 || frame.size.height <= 0) return;
    CalenorConfig *cfg = [CalenorConfig shared];
    [cfg setFloat:MAX(0.0, MIN(1.0, CGRectGetMidX(frame) / bounds.size.width)) forKey:@"ui_music_window_x"];
    [cfg setFloat:MAX(0.0, MIN(1.0, CGRectGetMidY(frame) / bounds.size.height)) forKey:@"ui_music_window_y"];
    [cfg setFloat:MAX(0.0, MIN(1.0, frame.size.width / bounds.size.width)) forKey:@"ui_music_window_w"];
    [cfg setFloat:MAX(0.0, MIN(1.0, frame.size.height / bounds.size.height)) forKey:@"ui_music_window_h"];
    [cfg saveNow]; // 只在拖动/缩放提交时调用；位置与大小一并原子落盘，供冷启动恢复
}

#pragma mark - 档位参数表（集中管理；iOS material 语义与 CSS 不同，数值按真机观感调）
// veil 为白蒙版 alpha：越低越透。v2 对齐 MuoniumPlayer 参考图：大幅减薄蒙版，让游戏画面真实透出；
// 最终 alpha = 档位基准 × glassStrength（强度滑杆可进一步压低）。
+ (UIBlurEffectStyle)effectStyleForLevel:(CalenorGlassLevel)level {
    switch (level) {
        case CalenorGlassLevelLight:    return UIBlurEffectStyleSystemUltraThinMaterialLight;
        case CalenorGlassLevelStandard: return UIBlurEffectStyleSystemThinMaterialLight; // 完整系统材质，不再所有层级都 UltraThin
        case CalenorGlassLevelClear:    return UIBlurEffectStyleSystemMaterialLight;
        case CalenorGlassLevelOff:      return UIBlurEffectStyleSystemUltraThinMaterialLight; // 不使用
    }
}
+ (CGFloat)veilAlphaForLevel:(CalenorGlassLevel)level {
    // v4 用户指令"再透一点、白色区域全删"：蒙版进一步压到底，通透档归零（裸系统材质）；
    // 暗场景文字可读性由文字白微阴影承担，列入真机确认项。
    switch (level) {
        case CalenorGlassLevelLight:    return 0.05; // E3：原 0.06，-17%
        case CalenorGlassLevelStandard: return 0.0; // v1.9.10 再透一点：蒙版归零
        case CalenorGlassLevelClear:    return 0.0;
        case CalenorGlassLevelOff:      return 0.0;
    }
}

#pragma mark - 液态玻璃应用

- (void)markGlassNoRim:(UIView *)panel {
    if (!panel) return;
    objc_setAssociatedObject(panel, &kCalenorGlassNoRimKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
- (BOOL)glassNoRimForPanel:(UIView *)panel {
    return panel ? [objc_getAssociatedObject(panel, &kCalenorGlassNoRimKey) boolValue] : NO;
}

- (void)applyGlassToPanel:(UIView *)panel {
    [self applyGlassToPanel:panel material:CalenorThemeMaterialStandard];
}

// R55：恢复上传版液态玻璃思路——液态玻璃开启时所有真实玻璃面板（含设置块/搜索栏）都用 iOS 26 原生
// UIGlassEffect 出折射/高光液态感；设置块不再被降级成"白雾毛玻璃"。
// 性能优化（相对上传版）：① 原生 UIGlassEffect 按档位缓存复用（原来每个面板都 new 一个，几十个设置块
// 集中重建时创建/销毁很贵）；② 保留 R47 的健康挂载/同帧去重/退避终止，避免反复重建；③ 仅非原生
// UIBlurEffect 路径叠液态收尾层，原生路径只给非设置面板补一层轻量静态收尾。ui_glass_native=NO 可强制回退。
- (BOOL)useNativeLiquidGlassForMaterial:(CalenorThemeMaterial)material {
    (void)material;
    if (!self.liquidGlassEnabled) return NO;
    if (!CLNSystemGlassEnabled) return NO;
    if (CalenorSystemGlassClass() == Nil) return NO;
    return [[CalenorConfig shared] boolForKey:kCalenorGlassNativeKey default:YES];
}

- (UIVisualEffect *)backgroundGlassEffectForMaterial:(CalenorThemeMaterial)material {
    if (!self.glassEnabled) return nil;
    if (![self useNativeLiquidGlassForMaterial:material]) {
        return [UIBlurEffect effectWithStyle:CalenorTierParamsFor(self.glassTier).style];
    }
    // R61 安全热修：经 CLNGlassBridge（respondsToSelector 全防护）创建 Clear 液态玻璃；
    // 面板共用同一清透 Clear effect，但保持 interactive:NO（风险评审：共享 interactive 实例 +
    // 未防护选择器是设置页闪退/卡顿最大嫌疑）；启动胶囊/齿轮由 CLNGlassView 各自持有 interactive 实例。
    static UIVisualEffect *gPanelClearGlass = nil;
    @synchronized ([CalenorTheme class]) {
        if (gPanelClearGlass == nil) {
            UIVisualEffect *effect = CLNMakeSystemGlassEffectInteractive(YES, NO);
            if (effect == nil) return [UIBlurEffect effectWithStyle:CalenorTierParamsFor(self.glassTier).style];
            gPanelClearGlass = effect;
        }
        return gPanelClearGlass;
    }
}

- (UIVisualEffect *)backgroundGlassEffect {
    return [self backgroundGlassEffectForMaterial:CalenorThemeMaterialStandard];
}

- (CGFloat)veilAlphaForMaterial:(CalenorThemeMaterial)material pad:(BOOL)pad {
    if (!pad) return 0.07; // 手机/竖屏：统一更通透一档（E3：原 0.08，-12.5%）
    switch (material) {
        case CalenorThemeMaterialSidebar: return [CalenorTheme musicSidebarVeilAlpha];
        case CalenorThemeMaterialSelection: return [CalenorTheme musicSelectionVeilAlpha];
        case CalenorThemeMaterialBar: return [CalenorTheme musicBarVeilAlpha];
        case CalenorThemeMaterialStandard: return [CalenorTheme musicWindowVeilAlpha];
        // R55：恢复上传版液态玻璃：设置块以窗口 token 为基准再乘 0.55；液态感来自原生 UIGlassEffect，不靠厚白蒙版。
        case CalenorThemeMaterialSettingsBlock: return [CalenorTheme musicWindowVeilAlpha];
    }
    return [CalenorTheme musicWindowVeilAlpha];
}

- (NSString *)glassSignatureForPanel:(UIView *)panel material:(CalenorThemeMaterial)material
                                    on:(BOOL)on pad:(BOOL)pad veil:(CGFloat)veil {
    CalenorPanelPerfScopeEnter(CalenorPanelPerfTagGlassSignature);
    // R26 E2：档位纳入签名——切档后签名必变，本遍不再早退（否则已挂载面板会停在旧档观感）。
    NSString *sig = [NSString stringWithFormat:@"%@|r%.3f|m%ld|on%d|v%.3f|pad%d|t%ld|s%.3f|bg%d|lg%d",
            NSStringFromCGRect(panel.bounds), panel.layer.cornerRadius,
            (long)material, on ? 1 : 0, veil, pad ? 1 : 0, (long)self.glassTier,
            self.glassStrength, self.customBackgroundActive, self.liquidGlassEnabled];
    CalenorPanelPerfScopeExit(CalenorPanelPerfTagGlassSignature);
    return sig;
}

// R47：面板是否已经挂到父视图/窗口（入挂载链）。apply 阶段对“尚未 addSubview”的面板不再误判健康失败。
- (BOOL)glassPanelAttached:(UIView *)panel {
    return panel != nil && (panel.window != nil || panel.superview != nil);
}

// R47：面板自身是否已经配置好玻璃层（不要求已入窗/已有非零 bounds）。
//   on  : fx 已作为子视图挂在 panel 下且 effect 非空；
//   off : fx 已拆除。
// 这是“配置完成”的判据：构造期（addSubview 之前）apply 应算成功而非健康失败；
// 真正是否“挂载入窗”由 glassIsHealthy 单独严格判定，避免 184 次假失败触发退避/giveup 风暴。
- (BOOL)glassLayersConfiguredForPanel:(UIView *)panel on:(BOOL)on {
    if (!panel) return NO;
    UIVisualEffectView *fx = CalenorPanelEffectView(panel);
    if (!on) return fx == nil;
    return fx != nil && fx.superview == panel && fx.effect != nil;
}

// R20-P0：健康校验——已入窗（或已挂父视图）、bounds 非零；开档还要求 fx 已挂载、effect 存在。
// R47：只做纯判定（不再打 glassHealthy 性能点），调用方仅在 apply 真正复核时记录一次，避免大量 0.0-0.9ms 事件。
- (BOOL)glassIsHealthy:(UIView *)panel on:(BOOL)on fx:(UIVisualEffectView *)fx {
    if (!panel) return NO;
    if (panel.bounds.size.width < 2.0 || panel.bounds.size.height < 2.0) return NO;
    // 已挂父视图即视为在挂载链上；panel.window 走完整祖先链解析（容器尚未入窗时也能先挂后补）。
    if (!panel.window && !panel.superview) return NO;
    if (!on) return YES; // 关闭档无 fx 要求
    if (!fx || fx.superview != panel) return NO;
    // P0 v2 健康降级：iOS 26.5.2 上严格比对 fx.frame/隐藏/私有 effect 类会必败误报。
    // 降级为「有挂载的 effect 即健康」：fx 已挂到 panel 且 effect 非空即算健康，不再逐帧抠几何/私有类状态。
    if (!fx.effect) return NO;
    return YES;
}

- (BOOL)glassNeedsRetry:(UIView *)panel {
    if (!panel) return NO;
    NSNumber *verified = objc_getAssociatedObject(panel, &kCalenorGlassVerifiedKey);
    if (!verified.boolValue) return YES;
    // 浅色填充路径以空签名标记，实际玻璃面板则核对挂载状态。
    if (!objc_getAssociatedObject(panel, &kCalenorGlassSignatureKey)) return NO;
    // R47：未挂载/零尺寸的面板不进入重试（fx 已在 panel 内就位，入窗/布局后由 apply 或 layout 兜底），
    // 避免构造期面板被 layoutSubviews 反复重试放大成健康失败风暴。
    if (![self glassPanelAttached:panel]) return NO;
    if (panel.bounds.size.width < 2.0 || panel.bounds.size.height < 2.0) return NO;
    return ![self glassIsHealthy:panel on:self.glassEnabled fx:CalenorPanelEffectView(panel)];
}

- (void)retryGlassIfNeeded:(UIView *)panel {
    if (!panel) return;
    // R47：不在挂载链上的面板不可能通过健康校验，直接返回（构造期由 apply 自行完成配置）。
    if (![self glassPanelAttached:panel]) return;
    if (![self glassNeedsRetry:panel]) return;
    // R32 收敛终止：连续重试已耗尽的面板进入终态，不再被每遍 repaint 放出；
    // 复位只走显式失效（切档/切开关/几何失配直接 apply/invalidateAllGlassPanels）。
    if ([self glassGiveupForPanel:panel]) { CalenorPerfNoteGlassGiveup(); return; }
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    // 退避窗口内不跑 apply：容器视图不存在时避免每帧重试形成死循环/新开销。
    if (now < [self retryNextAtForPanel:panel]) { CalenorPerfNoteGlassCooldown(); return; }
    // R32 冷却：自动重试入口最小间隔标量门禁，退避之外再压一道，杜绝 0.2~3.4ms 级连环重刷。
    if (now - [self glassLastApplyAtForPanel:panel] < kGlassApplyCooldownSec) { CalenorPerfNoteGlassCooldown(); return; }
    NSNumber *materialNum = objc_getAssociatedObject(panel, &kCalenorPanelMaterialTagKey);
    CalenorThemeMaterial material = materialNum ? (CalenorThemeMaterial)materialNum.integerValue : CalenorThemeMaterialStandard;
    [self applyGlassToPanel:panel material:material];
}

// R47：统一写“配置成功”状态并复位退避/giveup；避免成功分支与失败分支重复 6 次关联对象写入。
- (void)markGlassPanelConfigured:(UIView *)panel sig:(NSString *)sig on:(BOOL)on now:(CFAbsoluteTime)nowApply {
    objc_setAssociatedObject(panel, &kCalenorGlassSignatureKey, sig, OBJC_ASSOCIATION_COPY_NONATOMIC);
    objc_setAssociatedObject(panel, &kCalenorGlassVerifiedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(panel, &kCalenorGlassPrevOnKey, @(on), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(panel, &kCalenorGlassRetryLevelKey, @0, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(panel, &kCalenorGlassRetryNextAtKey, @0.0, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(panel, &kCalenorGlassGiveupKey, @NO, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(panel, &kCalenorGlassFailCountKey, @0, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(panel, &kCalenorGlassLastApplyKey, @(nowApply), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [self recordGlassRefresh];
}

- (void)applyGlassToPanel:(UIView *)panel material:(CalenorThemeMaterial)material {
    CalenorPanelPerfScopeEnter(CalenorPanelPerfTagGlassApply);
    CFAbsoluteTime glassT0 = CACurrentMediaTime();
    const int glassMat = (int)material;
    const double glassW = panel ? panel.bounds.size.width : 0.0;
    const double glassH = panel ? panel.bounds.size.height : 0.0;
    if (!panel) { CalenorPanelPerfScopeExit(CalenorPanelPerfTagGlassApply); return; }
    [self registerGlassPanel:panel];
    // R72：恢复所有设置区块的原生液态玻璃（R68 曾误降级成静态填充，用户明确否决）；
    // 仅音乐面板侧栏的「设置」/搜索胶囊在下方 veil 公式里略微加深一点（markDangoSidebarCapsule）。
    NSNumber *prevMaterial = objc_getAssociatedObject(panel, &kCalenorPanelMaterialTagKey);
    if (!prevMaterial || prevMaterial.integerValue != (NSInteger)material) {
        objc_setAssociatedObject(panel, &kCalenorPanelMaterialTagKey, @(material), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (![panel.layer.cornerCurve isEqualToString:kCACornerCurveContinuous]) {
        panel.layer.cornerCurve = kCACornerCurveContinuous; // -43 R15：20pt 苹果连续圆角语言；底栏弧度不改
    }
    // v1.8.0：统一开关：开=固定标准档毛玻璃，关=无模糊底色。
    BOOL on = self.glassEnabled;
    BOOL pad = ([UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad);
    CGFloat veil = [self veilAlphaForMaterial:material pad:pad];
    NSNumber *prevOn = objc_getAssociatedObject(panel, &kCalenorGlassPrevOnKey);
    BOOL transitioningOn = on && prevOn && !prevOn.boolValue; // off→on：无条件重建、清旧签名
    NSString *lastSig = objc_getAssociatedObject(panel, &kCalenorGlassSignatureKey);
    BOOL verified = [objc_getAssociatedObject(panel, &kCalenorGlassVerifiedKey) boolValue];
    UIVisualEffectView *fx = CalenorPanelEffectView(panel);
    CFAbsoluteTime nowApply = CFAbsoluteTimeGetCurrent();
    BOOL attached = [self glassPanelAttached:panel];
    BOOL readyAttached = attached && panel.bounds.size.width >= 2.0 && panel.bounds.size.height >= 2.0;
    // R47：便宜门禁。已配置面板（包括尚未 addSubview 的构造期面板）在签名未变时直接早退；
    // 只有“已挂载且几何有效”的面板才额外要求 fx 健康（缺层时走修复）；未挂载面板不把健康失败当错误。
    NSString *sig = nil;
    if (verified && lastSig && !transitioningOn) {
        BOOL layersOK = [self glassLayersConfiguredForPanel:panel on:on];
        if (layersOK) {
            if (nowApply - [self glassLastApplyAtForPanel:panel] < kGlassFrameDedupSec) {
                atomic_fetch_add(&_glassRefreshSkippedCount, 1);
                CalenorPerfGlassRecord(CalenorGlassPhaseSignature, glassMat,
                    ([self useNativeLiquidGlassForMaterial:material] ? CalenorGlassNative : CalenorGlassBlurFallback),
                    (CACurrentMediaTime() - glassT0) * 1000.0, glassW, glassH);
                CalenorPanelPerfScopeExit(CalenorPanelPerfTagGlassApply);
                return;
            }
            CFAbsoluteTime sigT = CACurrentMediaTime();
            sig = [self glassSignatureForPanel:panel material:material on:on pad:pad veil:veil];
            CalenorPerfGlassRecord(CalenorGlassPhaseSignature, glassMat,
                ([self useNativeLiquidGlassForMaterial:material] ? CalenorGlassNative : CalenorGlassBlurFallback),
                (CACurrentMediaTime() - sigT) * 1000.0, glassW, glassH);
            if ([lastSig isEqualToString:sig]) {
                CFAbsoluteTime hT = CACurrentMediaTime();
                BOOL healthy = readyAttached ? [self glassIsHealthy:panel on:on fx:fx] : YES;
                CalenorPerfGlassRecord(CalenorGlassPhaseHealth, glassMat,
                    (fx.effect ? CalenorGlassNative : CalenorGlassOff),
                    (CACurrentMediaTime() - hT) * 1000.0, glassW, glassH);
                if (healthy) {
                    atomic_fetch_add(&_glassRefreshSkippedCount, 1);
                    CalenorPanelPerfScopeExit(CalenorPanelPerfTagGlassApply);
                    return;
                }
            }
        }
    }
    if (!sig) {
        CFAbsoluteTime sigT = CACurrentMediaTime();
        sig = [self glassSignatureForPanel:panel material:material on:on pad:pad veil:veil];
        CalenorPerfGlassRecord(CalenorGlassPhaseSignature, glassMat,
            ([self useNativeLiquidGlassForMaterial:material] ? CalenorGlassNative : CalenorGlassBlurFallback),
            (CACurrentMediaTime() - sigT) * 1000.0, glassW, glassH);
    }

    CalenorGlassLevel level = on ? CalenorGlassLevelStandard : CalenorGlassLevelOff;
    if (level == CalenorGlassLevelOff) {
        if (fx) {
            fx.effect = nil; // [修复-GLASS] 先释放系统材质，再拆视图；关闭后无采样/合成计算。
            [fx removeFromSuperview];
            // R47：在册计数由 fx 关联的生命周期令牌在 dealloc 时原子回减，这里不再手动 -1。
        }
        [CalenorDirectSubview(panel, kCalenorTagGlassVeil) removeFromSuperview];
        [CalenorDirectSubview(panel, kCalenorTagGlassTopHi) removeFromSuperview];
        // 关闭档仍有完整材质层级：主内容、导航、选中胶囊和底栏使用不同实度，
        // 不再是整扇窗口透明，也不存在任何 UIVisualEffect 采样。
        // U-7：关玻璃底色近实（0.93+），保证浅底上文字对比，不靠遮罩透光。
        CGFloat offAlpha = 0.97;
        if (material == CalenorThemeMaterialSidebar) offAlpha = 0.92;
        else if (material == CalenorThemeMaterialSelection) offAlpha = 0.85;
        else if (material == CalenorThemeMaterialBar) offAlpha = 0.93;
        else if (material == CalenorThemeMaterialSettingsBlock) offAlpha = 0.94; // R27 G1：仍是浅色实底，但不做死白
        panel.backgroundColor = [CalenorTheme.panelFallbackColor colorWithAlphaComponent:offAlpha];
        BOOL noRimOff = [self glassNoRimForPanel:panel];
        if (material == CalenorThemeMaterialSettingsBlock) {
            // R27 G2（主控补齐）：玻璃关闭时设置块同样保留 G2 描边（淡白 0.8pt）+ 高光圈，
            // 不退回纯白实心块——用户要的是「打开毛玻璃后所有设置白色区块都换掉」，关掉时也不能退回老样子。
            panel.layer.borderWidth = noRimOff ? 0.0 : kCalenorSettingsBlockBorderWidth;
            panel.layer.borderColor = noRimOff ? UIColor.clearColor.CGColor : [UIColor colorWithWhite:1.0 alpha:kCalenorBorderAlphaBlock].CGColor;
            UIView *offHi = CalenorDirectSubview(panel, kCalenorTagGlassTopHi);
            if (!offHi) {
                offHi = [[UIView alloc] initWithFrame:CGRectZero];
                offHi.tag = kCalenorTagGlassTopHi;
                offHi.userInteractionEnabled = NO;
                offHi.autoresizingMask = UIViewAutoresizingFlexibleWidth;
                [panel addSubview:offHi];
            }
            offHi.hidden = noRimOff;
            offHi.backgroundColor = [UIColor colorWithWhite:1.0 alpha:kCalenorSettingsBlockOffHiAlpha];
        } else {
            panel.layer.borderWidth = 0.5;
            panel.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:kCalenorBorderAlphaStandard].CGColor;
        }
        [self refreshChromeForPanel:panel];
        [self markGlassPanelConfigured:panel sig:sig on:NO now:nowApply];
        CalenorPerfGlassRecord(CalenorGlassPhaseOffPath, glassMat, CalenorGlassOff,
            (CACurrentMediaTime() - glassT0) * 1000.0, glassW, glassH);
        CalenorPerfGlassSurface(glassMat, CalenorGlassOff, glassW * glassH,
            (int)(panel.layer.sublayers.count + 1));
        CalenorPanelPerfScopeExit(CalenorPanelPerfTagGlassApply);
        return;
    }

    if (!fx) {
        fx = [[UIVisualEffectView alloc] initWithEffect:nil];
        atomic_fetch_add(&_glassFxCreateCount, 1); // -43 R16：blur RT/FX 新建计数取证
        atomic_fetch_add(&_glassActiveCount, 1);
        // R47：fx dealloc 时自动回减在册计数（含 panel 释放 / removeFromSuperview 两种路径）。
        _Atomic NSInteger *activeCounter = &_glassActiveCount;
        CalenorGlassFxToken *tok = [CalenorGlassFxToken new];
        tok.onDealloc = ^{ atomic_fetch_add(activeCounter, -1); };
        objc_setAssociatedObject(fx, &kCalenorGlassFxTokenKey, tok, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        fx.tag = kCalenorTagGlassEffect;
        fx.userInteractionEnabled = NO; // 纯背景，不拦触摸
        fx.clipsToBounds = YES;
        fx.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        fx.frame = panel.bounds;
        [panel insertSubview:fx atIndex:0];
        UIView *veilView = [[UIView alloc] initWithFrame:fx.contentView.bounds];
        veilView.tag = kCalenorTagGlassVeil;
        veilView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [fx.contentView addSubview:veilView];
    }
    panel.backgroundColor = [UIColor clearColor];
    fx.hidden = NO;
    fx.overrideUserInterfaceStyle = UIUserInterfaceStyleLight;
    CalenorGlassTierParams tp = CalenorTierParamsFor(self.glassTier);
    Class<CalenorSystemGlassEffect> glassClass = [self useNativeLiquidGlassForMaterial:material] ? CalenorSystemGlassClass() : Nil;
    // R57：原生液态玻璃统一走 UIGlassEffectStyleClear = 1（最透档），不再随质感档变 Regular。
    NSInteger nativeStyle = 1;
    NSInteger effectStyle = glassClass ? 10000 + nativeStyle : tp.style;
    NSNumber *appliedStyle = objc_getAssociatedObject(fx, &kCalenorAppliedGlassStyleKey);
    BOOL current = glassClass ? [fx.effect isKindOfClass:glassClass] : [fx.effect isKindOfClass:UIBlurEffect.class];
    const int glassKind = glassClass ? CalenorGlassNative : CalenorGlassBlurFallback;
    if (transitioningOn || !current || !appliedStyle || appliedStyle.integerValue != effectStyle) {
        CFAbsoluteTime effectT = CACurrentMediaTime();
        UIVisualEffect *newEffect = [self backgroundGlassEffectForMaterial:material];
        CalenorPerfGlassRecord(CalenorGlassPhaseEffectLookup, glassMat, glassKind,
            (CACurrentMediaTime() - effectT) * 1000.0, glassW, glassH);
        CFAbsoluteTime assignT = CACurrentMediaTime();
        fx.effect = newEffect;
        CalenorPerfGlassRecord(CalenorGlassPhaseEffectAssign, glassMat, glassKind,
            (CACurrentMediaTime() - assignT) * 1000.0, glassW, glassH);
        objc_setAssociatedObject(fx, &kCalenorAppliedGlassStyleKey, @(effectStyle), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    CFAbsoluteTime layersT = CACurrentMediaTime();
    if (fx.layer.cornerRadius != panel.layer.cornerRadius) fx.layer.cornerRadius = panel.layer.cornerRadius;
    CGFloat veilAlpha = veil;
    // R55：恢复上传版配比（设置块 ×0.55 薄蒙版，靠原生 UIGlassEffect 出液态感）。
    // 兜底：当原生 UIGlassEffect 不可用（回退普通 UIBlurEffect）时，设置块需要可读白底，避免平透看不清。
    if (material == CalenorThemeMaterialSettingsBlock) {
        if (self.customBackgroundActive) {
            veilAlpha = kCalenorSettingsBlockCustomBgVeilAlpha;
        } else if (!glassClass) {
            CGFloat base = (self.glassTier == CalenorGlassTierClear) ? 0.38 : 0.48;
            veilAlpha = base * MAX(0.78, self.glassStrength);
        } else if (objc_getAssociatedObject(panel, &kDangoSettingsCapsuleKey)) {
            // R92：音乐面板左侧「搜索栏」/「设置」胶囊同步导航栏 Sidebar 玻璃口径，只多 0.016 白蒙版
            // 做一点点层次对比；不再乘 SetingsBlock 0.55 后再 +0.09，避免比导航栏白一大截。
            CGFloat navVeil = [CalenorTheme musicSidebarVeilAlpha] * tp.veilMul * self.glassStrength;
            veilAlpha = navVeil + 0.016;
        } else {
            veilAlpha = veilAlpha * tp.veilMul * kCalenorSettingsBlockVeilMul;
            veilAlpha *= self.glassStrength;
        }
    } else {
        veilAlpha *= tp.veilMul;
        veilAlpha *= self.glassStrength;
    }
    UIColor *baseVeil = [UIColor colorWithRed:0.957 green:0.965 blue:0.980 alpha:veilAlpha];
    UIView *veilView = [CalenorTheme veilViewInPanel:panel];
    if (veilView && ![veilView.backgroundColor isEqual:baseVeil]) {
        veilView.backgroundColor = baseVeil;
    }

    // 顶部 1pt 细高光（单层，不堆渐变层）
    UIView *hi = CalenorDirectSubview(panel, kCalenorTagGlassTopHi);
    if (!hi) {
        hi = [[UIView alloc] initWithFrame:CGRectZero];
        hi.tag = kCalenorTagGlassTopHi;
        hi.userInteractionEnabled = NO;
        hi.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        [panel addSubview:hi];
    }
    hi.backgroundColor = [UIColor colorWithWhite:1.0 alpha:tp.topHiAlpha]; // R26 E2：档位高光

    // 勾边：统一纯白低 alpha（杜绝 accent 青蓝圈）；普通层 0.10，设置块 0.12，1pt 级内圈高光。
    BOOL markedCapsule = (material == CalenorThemeMaterialSettingsBlock) &&
                         objc_getAssociatedObject(panel, &kDangoSettingsCapsuleKey) != nil;
    BOOL block = (material == CalenorThemeMaterialSettingsBlock) && !markedCapsule;
    // R101：底栏（Bar）不再叠 Theme 描边/顶高光——系统 UIGlassEffect 自己已有一圈边缘高光，
    // 两层边框在左右两端错开就成了肉眼可见的“双层胶囊”。底栏只保留一层系统玻璃 + 阴影。
    BOOL barNoRim = (material == CalenorThemeMaterialBar);
    BOOL glassNoRim = [self glassNoRimForPanel:panel];
    panel.layer.borderWidth = (barNoRim || glassNoRim) ? 0.0 : (block ? kCalenorSettingsBlockBorderWidth : 0.5);
    panel.layer.borderColor = (barNoRim || glassNoRim) ? UIColor.clearColor.CGColor : [UIColor colorWithWhite:1.0
                                              alpha:(block ? kCalenorBorderAlphaBlock : kCalenorBorderAlphaStandard)].CGColor;
    CalenorPerfGlassRecord(CalenorGlassPhaseLayers, glassMat, glassKind,
        (CACurrentMediaTime() - layersT) * 1000.0, glassW, glassH);

    [self refreshChromeForPanel:panel];

    // R47：配置完成即缓存签名；只有“已挂载且几何有效但层仍不完整”才计入健康失败（真正的异常）。
    CalenorPanelPerfScopeEnter(CalenorPanelPerfTagGlassHealthy);
    CFAbsoluteTime healthT = CACurrentMediaTime();
    BOOL layersOK = [self glassLayersConfiguredForPanel:panel on:on];
    BOOL mountedOK = layersOK && (!readyAttached || [self glassIsHealthy:panel on:on fx:fx]);
    CalenorPerfGlassRecord(CalenorGlassPhaseHealth, glassMat, glassKind,
        (CACurrentMediaTime() - healthT) * 1000.0, glassW, glassH);
    CalenorPanelPerfScopeExit(CalenorPanelPerfTagGlassHealthy);
    if (mountedOK) {
        [self markGlassPanelConfigured:panel sig:sig on:YES now:nowApply];
    } else if (readyAttached) {
        atomic_fetch_add(&_glassRetryFailedCount, 1);
        CalenorPerfNoteGlassHealthFail();
        objc_setAssociatedObject(panel, &kCalenorGlassVerifiedKey, @NO, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(panel, &kCalenorGlassPrevOnKey, @(on), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        // P0 v2：失败后不立即重试、不连环退避；5s 后单次复查，连续失败 3 次进 giveup 终态，
        // 等显式失效（切档/切开关/几何失配直接 apply/invalidate）才复位。
        NSInteger fails = [self glassFailCountForPanel:panel] + 1;
        BOOL giveup = fails >= kGlassMaxConsecutiveRetries;
        CFAbsoluteTime nextAt = nowApply + kGlassHealthRecheckSec;
        objc_setAssociatedObject(panel, &kCalenorGlassRetryLevelKey, @(MIN(kGlassRetryBackoffMaxLevel, [self retryLevelForPanel:panel] + 1)), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(panel, &kCalenorGlassRetryNextAtKey, @(nextAt), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(panel, &kCalenorGlassGiveupKey, @(giveup), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(panel, &kCalenorGlassFailCountKey, @(fails), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(panel, &kCalenorGlassLastApplyKey, @(nowApply), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } else {
        // R47：未挂载/零尺寸（构造期）不算失败：层已配置好，等 addSubview/布局后自然挂载；
        // 不写 verified=YES 也不计 failure，后续显式 apply/retry 会再补齐几何。
        objc_setAssociatedObject(panel, &kCalenorGlassVerifiedKey, @NO, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(panel, &kCalenorGlassPrevOnKey, @(on), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(panel, &kCalenorGlassLastApplyKey, @(nowApply), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    {
        int lc = (int)((fx ? fx.contentView.layer.sublayers.count : 0) + panel.layer.sublayers.count + 1);
        CalenorPerfGlassSurface(glassMat, glassKind, glassW * glassH, lc);
    }
    CalenorPanelPerfScopeExit(CalenorPanelPerfTagGlassApply);
}

// R20：非必要层（选中胶囊 / chip / 次级面板）替代方案——不建 UIVisualEffectView，
// 浅 frost 半透明填充 + 现有描边，零实时模糊采样；观感主体（保留的三层磨砂）不受影响。
- (void)markDangoSidebarCapsule:(UIView *)panel {
    if (!panel) return;
    objc_setAssociatedObject(panel, &kDangoSettingsCapsuleKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

- (void)applyVeilToPanel:(UIView *)panel material:(CalenorThemeMaterial)material {
    if (!panel) return;
    objc_setAssociatedObject(panel, &kCalenorPanelMaterialTagKey, @(material), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    panel.layer.cornerCurve = kCACornerCurveContinuous;
    UIVisualEffectView *oldFx = CalenorPanelEffectView(panel);
    if (oldFx) {
        [oldFx removeFromSuperview];
        // R47：在册计数由 fx 关联令牌 dealloc 回减（removeFromSuperview 后无强引用即释放）。
    }
    [CalenorDirectSubview(panel, kCalenorTagGlassVeil) removeFromSuperview];
    [CalenorDirectSubview(panel, kCalenorTagGlassTopHi) removeFromSuperview];
    // R26 E2：frost 替代层同样吃档位——「更通透」时替代层更薄、「更磨砂」时更实，保持与真实玻璃同向。
    CGFloat frostMul = CalenorTierParamsFor(self.glassTier).veilMul;
    CGFloat frostAlpha = MIN(1.0, [CalenorTheme lightFrostVeilAlpha] * frostMul);
    panel.backgroundColor = [[CalenorTheme lightFrostFill] colorWithAlphaComponent:frostAlpha];
    BOOL markedCapsule = (material == CalenorThemeMaterialSettingsBlock) &&
                         objc_getAssociatedObject(panel, &kDangoSettingsCapsuleKey) != nil;
    BOOL blockBorder = (material == CalenorThemeMaterialSettingsBlock) && !markedCapsule;
    BOOL noRimVeil = [self glassNoRimForPanel:panel];
    panel.layer.borderWidth = (material == CalenorThemeMaterialBar || noRimVeil) ? 0.0 : (blockBorder ? kCalenorSettingsBlockBorderWidth : 0.5);
    panel.layer.borderColor = (material == CalenorThemeMaterialBar || noRimVeil) ? UIColor.clearColor.CGColor : [UIColor colorWithWhite:1.0
                                                 alpha:blockBorder ? kCalenorBorderAlphaBlock : kCalenorBorderAlphaStandard].CGColor;
    objc_setAssociatedObject(panel, &kCalenorGlassSignatureKey, nil, OBJC_ASSOCIATION_COPY_NONATOMIC);
    objc_setAssociatedObject(panel, &kCalenorGlassVerifiedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    // frost 替代层与真实玻璃是两种身份：清退避/giveup/时间戳，避免旧状态压住后续真实玻璃挂载。
    objc_setAssociatedObject(panel, &kCalenorGlassRetryLevelKey, @0, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(panel, &kCalenorGlassRetryNextAtKey, @0.0, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(panel, &kCalenorGlassGiveupKey, @NO, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(panel, &kCalenorGlassFailCountKey, @0, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(panel, &kCalenorGlassLastApplyKey, @0.0, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [self recordGlassRefresh];
    [self refreshChromeForPanel:panel];
}

- (void)refreshChromeForPanel:(UIView *)panel {
    CalenorPanelPerfScopeEnter(CalenorPanelPerfTagChromeRefresh);
    if (!panel) { CalenorPanelPerfScopeExit(CalenorPanelPerfTagChromeRefresh); return; }
    CFAbsoluteTime chromeT0 = CACurrentMediaTime();
    NSNumber *chromeMatNum = objc_getAssociatedObject(panel, &kCalenorPanelMaterialTagKey);
    const int chromeMat = chromeMatNum ? chromeMatNum.intValue : 7;
    UIVisualEffectView *fx = CalenorPanelEffectView(panel);
    // -43 R16：阴影/层次按材质身份分档；不改面板尺寸/圆角。侧栏贴边、底栏悬浮、主面板标准悬浮。
    NSNumber *materialNum = objc_getAssociatedObject(panel, &kCalenorPanelMaterialTagKey);
    CalenorThemeMaterial material = (CalenorThemeMaterial)materialNum.integerValue;
    if (fx) {
        // r7：frame/圆角未变时不写 layer，避免每次面板开合触发一次背景层重排与重新光栅化。
        if (!CGRectEqualToRect(fx.frame, panel.bounds)) fx.frame = panel.bounds;
        if (fx.layer.cornerRadius != panel.layer.cornerRadius) fx.layer.cornerRadius = panel.layer.cornerRadius;
        // R55：非原生回退路径叠静态液态收尾层；原生 UIGlassEffect 面板除设置块外也叠一层轻量静态收尾
        // （上传版非设置面板只有边缘有液态感——静态高光/底阴影很便宜，可补足内部液态观感，零每帧成本）。
        BOOL wantFinish = ([fx.effect isKindOfClass:UIBlurEffect.class]
                           && (material == CalenorThemeMaterialStandard || material == CalenorThemeMaterialSidebar
                               || material == CalenorThemeMaterialBar))
            || (material == CalenorThemeMaterialStandard || material == CalenorThemeMaterialSidebar
                || material == CalenorThemeMaterialBar);
        if (wantFinish) {
            CFAbsoluteTime finishT = CACurrentMediaTime();
            CalenorThemeApplyLiquidFinish(fx.contentView, panel.layer.cornerRadius);
            CalenorPerfGlassRecord(CalenorGlassPhaseLiquidFinish, chromeMat,
                [fx.effect isKindOfClass:UIBlurEffect.class] ? CalenorGlassBlurFallback : CalenorGlassNative,
                (CACurrentMediaTime() - finishT) * 1000.0, panel.bounds.size.width, panel.bounds.size.height);
        } else {
            CalenorThemeRemoveLiquidFinish(fx.contentView);
        }
    }
    UIView *hi = CalenorDirectSubview(panel, kCalenorTagGlassTopHi);
    if (hi) {
        // R101：底栏顶高光也关掉，避免与系统玻璃边缘高光叠成第二条线。
        hi.hidden = (material == CalenorThemeMaterialBar) || [self glassNoRimForPanel:panel];
        CGFloat hiW = MAX(0.0, panel.bounds.size.width - panel.layer.cornerRadius);
        CGFloat hiX = (panel.bounds.size.width > panel.layer.cornerRadius) ? panel.layer.cornerRadius * 0.5 : 0.0;
        CGRect hiFrame = CGRectMake(hiX, 0, hiW, 1.0);
        if (!CGRectEqualToRect(hi.frame, hiFrame)) hi.frame = hiFrame;
    }
    BOOL padShadow = ([UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad);
    CGFloat shadowOpacity = padShadow ? 0.14 : 0.13;
    CGFloat shadowRadius = padShadow ? 16.0 : 18.0;
    CGFloat shadowY = padShadow ? 3.0 : 10.0;
    if (material == CalenorThemeMaterialSidebar) { shadowOpacity = padShadow ? 0.12 : 0.11; shadowRadius = padShadow ? 18.0 : 20.0; shadowY = 0.0; }
    else if (material == CalenorThemeMaterialSelection) { shadowOpacity = padShadow ? 0.10 : 0.09; shadowRadius = 10.0; shadowY = 1.0; }
    else if (material == CalenorThemeMaterialBar) { shadowOpacity = 0.0; shadowRadius = 0.0; shadowY = 0.0; } // R101：去底栏投影，避免外圈像第二层胶囊
    else if (material == CalenorThemeMaterialSettingsBlock) {
        if (objc_getAssociatedObject(panel, &kDangoSettingsCapsuleKey)) {
            shadowOpacity = padShadow ? 0.12 : 0.11; shadowRadius = padShadow ? 18.0 : 20.0; shadowY = 0.0;
        } else {
            shadowOpacity = padShadow ? 0.12 : 0.11; shadowRadius = 12.0; shadowY = 2.0;
        }
    }
    // R26 E2：阴影倍率按档位（更通透 ×0.85 / 更磨砂 ×1.10）——越透的玻璃投影越轻。
    shadowOpacity *= CalenorTierParamsFor(self.glassTier).shadowMul;

    // R32：便宜标量门禁——尺寸/圆角已由 shadowPath 关联缓存，材质|pad|档位打包进 NSNumber；
    // 全部未变直接早退，不再每遍 stringWithFormat + NSStringFromCGRect 拼阴影签名串。
    NSUInteger packed = ((NSUInteger)material << 4) | (padShadow ? 8UL : 0UL) | (NSUInteger)self.glassTier;
    UIBezierPath *cachedPath = objc_getAssociatedObject(panel, &kCalenorShadowPathKey);
    NSNumber *cachedR = objc_getAssociatedObject(panel, &kCalenorShadowRadiusKey);
    NSNumber *cachedScalar = objc_getAssociatedObject(panel, &kCalenorShadowScalarKey);
    CGFloat cr = panel.layer.cornerRadius;
    if (cachedScalar && cachedPath && cachedR &&
        cachedScalar.unsignedIntegerValue == packed &&
        CGRectEqualToRect(cachedPath.bounds, panel.bounds) &&
        fabs(cachedR.doubleValue - cr) <= 0.01) {
        CalenorPanelPerfScopeExit(CalenorPanelPerfTagChromeRefresh);
        return;
    }

    CalenorPanelPerfScopeEnter(CalenorPanelPerfTagShadowSignature);
    NSString *shadowSig = [NSString stringWithFormat:@"%@|r%.3f|m%ld|pad%d|op%.2f|sr%.1f|sy%.1f",
                           NSStringFromCGRect(panel.bounds), panel.layer.cornerRadius,
                           (long)material, padShadow ? 1 : 0, shadowOpacity, shadowRadius, shadowY];
    CalenorPanelPerfScopeExit(CalenorPanelPerfTagShadowSignature);
    NSString *lastShadowSig = objc_getAssociatedObject(panel, &kCalenorShadowSignatureKey);
    if (lastShadowSig && [lastShadowSig isEqualToString:shadowSig]) {
        objc_setAssociatedObject(panel, &kCalenorShadowScalarKey, @(packed), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        CalenorPanelPerfScopeExit(CalenorPanelPerfTagChromeRefresh);
        return; // 阴影签名未变：不写 shadowColor/Opacity/Radius/Offset，也不记 shadow 性能事件。
    }
    panel.layer.shadowColor = [UIColor blackColor].CGColor;
    panel.layer.shadowOpacity = shadowOpacity;
    panel.layer.shadowRadius = shadowRadius;
    panel.layer.shadowOffset = CGSizeMake(0.0, shadowY);
    CalenorPerfRecordShadow("panel");
    objc_setAssociatedObject(panel, &kCalenorShadowSignatureKey, shadowSig, OBJC_ASSOCIATION_COPY_NONATOMIC);
    objc_setAssociatedObject(panel, &kCalenorShadowScalarKey, @(packed), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    // r7：shadowPath 只在尺寸/圆角变化时重建（旧版每次 refreshChrome 都 new 一条 UIBezierPath）。
    if (!cachedPath || !CGRectEqualToRect(cachedPath.bounds, panel.bounds) || !cachedR || fabs(cachedR.doubleValue - cr) > 0.01) {
        UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:panel.bounds cornerRadius:cr];
        panel.layer.shadowPath = path.CGPath;
        objc_setAssociatedObject(panel, &kCalenorShadowPathKey, path, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(panel, &kCalenorShadowRadiusKey, @(cr), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    CalenorPerfGlassRecord(CalenorGlassPhaseChrome, chromeMat,
        (fx && [fx.effect isKindOfClass:UIBlurEffect.class]) ? CalenorGlassBlurFallback : CalenorGlassNative,
        (CACurrentMediaTime() - chromeT0) * 1000.0, panel.bounds.size.width, panel.bounds.size.height);
    CalenorPanelPerfScopeExit(CalenorPanelPerfTagChromeRefresh);
}

// R26 E2：批量失效——切档 / 切总开关后调用。
// 签名里虽然已含档位（切档必然失效），但显式清一遍能覆盖两种漏网情况：
//   1) 面板当前不在窗内，签名还停在旧档；
//   2) 面板走的是 applyVeilToPanel: 的 frost 替代层（那种路径签名恒为 nil，阴影签名却可能是旧的）。
// 只清三个关联键，不动已挂载的 UIVisualEffectView——不产生层增删，无重排开销。
- (void)invalidateGlassForPanel:(UIView *)panel {
    if (!panel) return;
    objc_setAssociatedObject(panel, &kCalenorGlassSignatureKey, nil, OBJC_ASSOCIATION_COPY_NONATOMIC);
    objc_setAssociatedObject(panel, &kCalenorGlassVerifiedKey, @NO, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(panel, &kCalenorShadowSignatureKey, nil, OBJC_ASSOCIATION_COPY_NONATOMIC);
    objc_setAssociatedObject(panel, &kCalenorShadowScalarKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(panel, &kCalenorGlassRetryLevelKey, @0, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(panel, &kCalenorGlassRetryNextAtKey, @0.0, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(panel, &kCalenorGlassGiveupKey, @NO, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(panel, &kCalenorGlassFailCountKey, @0, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(panel, &kCalenorGlassLastApplyKey, @0.0, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

- (void)invalidateAllGlassPanels {
    if (!_glassPanelRefs) return;
    [self compactGlassPanelRefs];
    for (NSUInteger i = 0; i < _glassPanelRefs.count; i++) {
        UIView *panel = (__bridge UIView *)[_glassPanelRefs pointerAtIndex:i];
        if (!panel) continue;
        [self invalidateGlassForPanel:panel];
    }
}

// R107：启动/空闲预热原生 Clear 玻璃（2×2 离屏角、0.01 alpha、0.5s 后移除），
// 把首次 UIGlassEffect 材质生成从「第一次开面板」挪走，压 glassApply 99–551ms 尖峰。
- (void)prewarmNativeGlassIfNeeded {
    static BOOL sPrewarmed = NO;
    if (sPrewarmed) return;
    sPrewarmed = YES;
    if (!self.glassEnabled) return;
    if (![self useNativeLiquidGlassForMaterial:CalenorThemeMaterialStandard]) return;
    __weak typeof(self) wself = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        __strong typeof(wself) self = wself;
        if (!self) return;
        UIWindow *host = nil;
        for (UIWindow *w in UIApplication.sharedApplication.windows) {
            if (w.hidden || w.windowLevel > UIWindowLevelStatusBar) continue;
            if (w.rootViewController) { host = w; break; }
        }
        if (!host) return;
        UIVisualEffect *effect = [self backgroundGlassEffectForMaterial:CalenorThemeMaterialStandard];
        if (!effect) return;
        UIVisualEffectView *dummy = [[UIVisualEffectView alloc] initWithEffect:effect];
        dummy.frame = CGRectMake(-3.0, -3.0, 2.0, 2.0);
        dummy.alpha = 0.01;
        dummy.userInteractionEnabled = NO;
        [host insertSubview:dummy atIndex:0];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [dummy removeFromSuperview];
        });
    });
}

// R27 G1：设置白色区块统一改毛玻璃（控制台五页所有设置卡片 / 歌词设置 / 工作台三处）。
// 复用现有 fx + veil + topHi + border 四层路径，不额外加层——这是性能口径，不能为了「更实」再叠一层。
+ (void)applySettingsBlockStyle:(UIView *)view {
    if (!view) return;
    [[CalenorTheme shared] applyGlassToPanel:view material:CalenorThemeMaterialSettingsBlock];
}

@end

void CalenorThemeAnimateMusicWindowOpen(UIView *view) {
    if (!view) return;
    NSTimeInterval duration = CalenorTheme.musicWindowOpenDuration;
    if (duration <= 0.0) { view.alpha = 1.0; return; }
    view.alpha = 0.0;
    [UIView animateWithDuration:duration delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
        view.alpha = 1.0;
    } completion:nil];
}

#pragma mark - v1.7.0 CSS 式液态玻璃收尾层（静态 CALayer，零每帧开销）

void CalenorThemeRemoveLiquidFinish(UIView *view) {
    if (!view) return;
    // R47：未装过收尾层的面板（绝大多数设置区块）直接返回，避免每次 apply 复制 sublayers 数组扫描。
    if (!objc_getAssociatedObject(view, &kCalenorLiquidFinishSignatureKey)) return;
    for (CALayer *l in [view.layer.sublayers copy]) {
        if (l.name != nil && [l.name isEqualToString:@"yx_liquid_finish"]) [l removeFromSuperlayer];
    }
    objc_setAssociatedObject(view, &kCalenorLiquidFinishSignatureKey, nil, OBJC_ASSOCIATION_COPY_NONATOMIC);
}

void CalenorThemeApplyLiquidFinish(UIView *view, CGFloat radius) {
    if (!view || view.bounds.size.width < 2.0) return;
    if (![CalenorTheme shared].glassEnabled || ![CalenorTheme shared].liquidGlassEnabled) {
        CalenorThemeRemoveLiquidFinish(view);
        return;
    }
    NSString *signature = [NSString stringWithFormat:@"%@|%.3f|%ld", NSStringFromCGRect(view.bounds),
                            radius, (long)[CalenorTheme shared].glassTier];
    if ([objc_getAssociatedObject(view, &kCalenorLiquidFinishSignatureKey) isEqualToString:signature]) return;
    CalenorThemeRemoveLiquidFinish(view);
    // R26 E2：收尾层强度跟档位走——更通透 ×0.85（高光更克制）、更磨砂 ×1.10（奶雾更厚）。
    CGFloat s = CalenorTierParamsFor([CalenorTheme shared].glassTier).shadowMul;
    if (s < 0.15f) s = 0.15f;
    CGRect b = view.bounds;
    UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:b cornerRadius:radius];
    // 1) 顶部斜向高光（CSS 的 inset 白渐变）：左上强右下无
    CAGradientLayer *gloss = [CAGradientLayer layer];
    gloss.name = @"yx_liquid_finish";
    gloss.frame = b;
    gloss.colors = @[(id)[[UIColor colorWithWhite:1.0 alpha:0.20 * s] CGColor],
                     (id)[[UIColor colorWithWhite:1.0 alpha:0.05 * s] CGColor],
                     (id)[[UIColor clearColor] CGColor]];
    gloss.startPoint = CGPointMake(0.08, 0.0);
    gloss.endPoint = CGPointMake(0.92, 1.0);
    gloss.locations = @[@0.0, @0.38, @0.68];
    gloss.mask = [CAShapeLayer layer];
    ((CAShapeLayer *)gloss.mask).path = path.CGPath;
    [view.layer addSublayer:gloss];
    // 2) 底部内阴影（CSS inset 阴影的下半段）：给玻璃「厚度」
    CAGradientLayer *inner = [CAGradientLayer layer];
    inner.name = @"yx_liquid_finish";
    inner.frame = b;
    inner.colors = @[(id)[[UIColor clearColor] CGColor],
                     (id)[[UIColor colorWithWhite:0.0 alpha:0.10 * s] CGColor]];
    inner.locations = @[@0.78, @1.0];
    inner.mask = [CAShapeLayer layer];
    ((CAShapeLayer *)inner.mask).path = path.CGPath;
    [view.layer addSublayer:inner];
    // 3) specular 亮边：0.5pt 白描边 + 顶部 1.5px 加强线（果冻边缘反光）
    CAShapeLayer *edge = [CAShapeLayer layer];
    edge.name = @"yx_liquid_finish";
    edge.path = path.CGPath;
    edge.fillColor = [UIColor clearColor].CGColor;
    edge.strokeColor = [[UIColor colorWithWhite:1.0 alpha:0.32 * s] CGColor];
    edge.lineWidth = 0.8;
    [view.layer addSublayer:edge];
    objc_setAssociatedObject(view, &kCalenorLiquidFinishSignatureKey, signature, OBJC_ASSOCIATION_COPY_NONATOMIC);
}
