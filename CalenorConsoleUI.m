// CalenorConsoleUI.m — 五页：首页 / 辅助功能 / 视觉美化 / 音乐 / 关于。
// 接线原则：只接真实存在的能力（CalenorFPSHUD/CalenorCPSHUD/CalenorConfig/CalenorVisualFXCenter/CalenorMenuPanel 暴露口），
// 不做“动了 UI 不动真机”的假开关；音乐页按用户要求为纯占位（网页假数据不搬进 OC）。
#import "CalenorConsoleUI.h"
#import "CalenorMenuPanel.h"
#import "CalenorTheme.h"
#import "CalenorVinylPlayerPopup.h"
#import "CalenorMod.h"
#import "CalenorConfig.h"
#import "CalenorOverlay.h"
#import "CalenorFPSHUD.h"
#import "CalenorCPSHUD.h"
#import "CalenorAutoClicker.h" // R115：恢复连点器，CPS 最低 0
#import "CalenorIslandHUD.h"
#import "CalenorMusicAuth.h" // M1：网易云账号登录会话
#import "CalenorMusicWorkbench.h" // M2-M4：音乐工作台（左导航+内容+底部播放条，结构按示例图）
#import "CalenorNemApi.h" // R32C：接口失败取证（全量体检内展示漫游等接口报错）
#import "CalenorLyricSettingsView.h" // -35 A25：旧 HUD 设置承载（证明可用路径）
#import "CalenorDangoScreen.h" // Dango 1:1：iPad 横屏全屏音乐面板宿主
#import "CalenorWorldLyrics.h" // r24：游戏优先档暂停歌词渲染（真 3D）
#import "CalenorChatLyrics.h" // v1.9.4：2D 聊天栏歌词（游戏优先档暂停）
#import "CalenorLyricMode.h" // r21：歌词模式单选
#import "CalenorUISfx.h"      // r6：UI 音效（开关/按钮/翻页）
#import "CalenorFontManager.h" // r6：歌词字体选择（音乐 HUD 设置）
#import "CalenorPerfLog.h"    // r6：性能运行日志开关
#import "CalenorResourceInjectorView.h" // R108：视觉美化页内嵌资源注入器（同面板/同圆角/玻璃同步）
#import "MGSettings.h"         // -43 R17：MotionGlass 并入辅助功能页
#import "MGBlurEngine.h"
#import "CalenorSelectionOutline.h" // R20：方块选中轮廓（运行时纹理拦截；固定配置键）
#import "CalenorBuildInfo.h"    // R20 P0：页头短 build UUID（运行时读取，不写死）
#import "CalenorCrashDump.h"      // R32：崩溃日志双写 + 插件内崩溃日志页
#import <objc/runtime.h> // r6：性能日志浮层窗口关联引用
#import "FHCommon.h"           // R31：鱼钩 FHP3Radius / FHSetP3Radius / FH_MAX_RANGE（半径调节保留；诊断/日志卡已按 U-8 整块移除）
#import "FHGameHook.h"
#import "QuickChatPanel.h"     // R31：快捷发言面板区块（输入框+列表，挂进辅助功能页）
#import "CalenorKillFX.h"
#import "CalenorAttackParticles.h"
#import "CalenorKillTrigger.h"
#import "MGGLESBlur.h"
#import "CalenorVolumeFog.h"        // R143/R154：体积雾（视觉页；R155 GLES 帧后处理 + 旧贴图兜底）
#import "CalenorInvisESP.h"   // R143：隐身显形框 + 语音（辅助功能）
#import "CalenorDiag.h"       // R150：面板诊断日志
#import <OpenGLES/ES3/gl.h>
#import <OpenGLES/EAGL.h>
#import <mach/mach.h>
#import <mach/task_info.h>
#import <mach-o/dyld.h>
#import <unistd.h>
#import "CalenorClientVAN.h"  // R152：诊断页自检/恢复默认客户端

// CalenorToastView 实现在 Calenor.m（同一 dylib），补声明即可链接。
@interface CalenorToastView : UIView
+ (void)showToast:(NSString *)message isError:(BOOL)isError;
@end

// R10 界面组可选实现的接线口；未实现时安全跳过，不触碰工作台结构。
@interface CalenorMusicWorkbench (R10Integration)
- (void)refreshThemeAppearance;
- (void)setMusicAnimationsEnabled:(BOOL)enabled;
@end
// 定义在 Calenor.m（同一 dylib），补声明即可链接（v1.9.0 隐藏悬浮球）
@interface FloatingBallWindow : UIWindow
+ (instancetype)shared;
- (void)show;
- (void)hide;
@end

// P1：关于页首帧重排——构建期容器 bounds 为 0/旧值时行宽按 fallback 展开；真实 bounds 到达后一次性重建，早退不每帧重排。
@interface CalenorAboutPageScroll : UIScrollView
@property (nonatomic, weak) id aboutOwner;
@property (nonatomic, assign) CGFloat builtWidth;
@property (nonatomic, assign) BOOL aboutDidReflow;
@end
@implementation CalenorAboutPageScroll
- (void)layoutSubviews {
    [super layoutSubviews];
    if (_aboutDidReflow) return;
    CGFloat w = self.bounds.size.width;
    if (w < 240.0 || w <= _builtWidth + 1.0) return;
    _aboutDidReflow = YES;
    if ([_aboutOwner respondsToSelector:@selector(rebuildCurrentPageAnimated:)]) {
        [_aboutOwner performSelector:@selector(rebuildCurrentPageAnimated:) withObject:nil];
    }
}
@end

static const NSInteger kCalenorNavTagBase = 0x6200;
static char kCalenorControlActionKey; // R107：记录控件 action 名，页缓存复用时按最新状态刷新
static char kCalenorPageCfgVersionKey; // R107：缓存页构建时的 configVersion

@implementation CalenorConsoleUI {
    __weak UIView *_card;
    CGFloat _contentTop;
    UIView *_navBar;
    UIView *_contentWrap;   // 同一内容容器（页面在此内淡入+轻位移切换）
    UIView *_chromeWrap;    // R25 修②：内容整体容器（遮罩实际挂在它上面，不是 _contentWrap）
    UIView *_currentPage;
    NSInteger _currentIndex;
    BOOL _navWide;          // 宽卡片：导航栏宽档；窄卡片：窄档
    BOOL _navCompact;       // A5：卡片宽 <600pt 使用顶部横向紧凑切换，不塞左侧栏
    NSMutableArray<UIButton *> *_navButtons;
    __weak UIScrollView *_keyboardScrollView; // A5：当前被键盘遮挡的页面滚动视图
    CGFloat _keyboardBaseBottomInset;
    BOOL _keyboardInsetActive;
    CGFloat _lastChromeWidth;
    NSUInteger _lastBuiltConfigVersion; // r7：当前页面树对应的配置版本（同版本不重建）
    NSMutableDictionary<NSNumber *, UIView *> *_pageCache; // R91：按配置版本缓存非音乐页，切回秒开
    NSUInteger _pageCacheVersion;
    NSUInteger _pageCacheVisualSig; // R110：页缓存只在玻璃/外观签名变化时失效
    __weak CalenorMusicWorkbench *_musicWorkbench; // R10：材质/性能开关变化时只刷新现有音乐页，不重建整棵树
    NSString *_assistFilterText; // U-9：辅助功能页搜索关键字（空=全部显示）
    CalenorResourceInjectorView *_resInjectorView; // R108：资源注入器子页（挂在 _contentWrap 内，复用外卡尺寸/圆角/玻璃）
}

- (instancetype)init {
    self = [super init];
    if (self) {
        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        [nc addObserver:self selector:@selector(calKeyboardWillChangeFrame:)
                   name:UIKeyboardWillChangeFrameNotification object:nil];
        [nc addObserver:self selector:@selector(calKeyboardWillHide:)
                   name:UIKeyboardWillHideNotification object:nil];
    }
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

+ (instancetype)shared {
    static CalenorConsoleUI *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[CalenorConsoleUI alloc] init];
        inst->_pageCache = [NSMutableDictionary dictionary];
    });
    return inst;
}

#pragma mark - A5 键盘遮挡（按实际交集调整当前列表 inset，收起恢复）

- (UIView *)calFirstResponderIn:(UIView *)view {
    if (!view) return nil;
    if (view.isFirstResponder) return view;
    for (UIView *sub in view.subviews) {
        UIView *found = [self calFirstResponderIn:sub];
        if (found) return found;
    }
    return nil;
}

- (UIScrollView *)calOuterScrollInPage:(UIView *)view {
    if (!view) return nil;
    if ([view isKindOfClass:[UIScrollView class]]) return (UIScrollView *)view;
    for (UIView *sub in view.subviews) {
        UIScrollView *found = [self calOuterScrollInPage:sub];
        if (found) return found;
    }
    return nil;
}

- (UIScrollView *)calKeyboardTargetScrollView {
    if (!_currentPage) return nil;
    UIView *first = [self calFirstResponderIn:_currentPage];
    for (UIView *v = first; v && v != _currentPage; v = v.superview) {
        if ([v isKindOfClass:[UIScrollView class]]) return (UIScrollView *)v;
    }
    return [self calOuterScrollInPage:_currentPage];
}

- (void)calRestoreKeyboardInset {
    if (_keyboardInsetActive && _keyboardScrollView) {
        UIScrollView *sv = _keyboardScrollView;
        UIEdgeInsets in = sv.contentInset;
        in.bottom = _keyboardBaseBottomInset;
        sv.contentInset = in;
        sv.scrollIndicatorInsets = in;
    }
    _keyboardScrollView = nil;
    _keyboardInsetActive = NO;
    _keyboardBaseBottomInset = 0.0;
}

- (void)calApplyKeyboardScreenFrame:(CGRect)kbScreen {
    UIScrollView *sv = [self calKeyboardTargetScrollView];
    if (!sv || !_contentWrap) {
        [self calRestoreKeyboardInset];
        return;
    }
    if (_keyboardScrollView != sv) {
        [self calRestoreKeyboardInset];
        _keyboardScrollView = sv;
        _keyboardBaseBottomInset = sv.contentInset.bottom;
        _keyboardInsetActive = YES;
    }
    UIWindow *win = _contentWrap.window;
    CGRect kbInWindow = kbScreen;
    if (win) kbInWindow = CGRectOffset(kbScreen, -win.frame.origin.x, -win.frame.origin.y);
    CGRect kbInContent = [_contentWrap convertRect:kbInWindow fromView:nil];
    CGRect inter = CGRectIntersection(_contentWrap.bounds, kbInContent);
    CGFloat overlap = CGRectIsNull(inter) || CGRectIsEmpty(inter) ? 0.0 : inter.size.height;
    if (!isfinite(overlap) || overlap < 1.0) overlap = 0.0;
    UIEdgeInsets in = sv.contentInset;
    in.bottom = _keyboardBaseBottomInset + overlap;
    if (fabs(sv.contentInset.bottom - in.bottom) > 0.5 || fabs(sv.contentInset.left) > 0.01) {
        sv.contentInset = in;
        sv.scrollIndicatorInsets = in;
    }
    UIView *first = [self calFirstResponderIn:_currentPage];
    if (first && overlap > 0.0) {
        CGRect fieldRect = [first convertRect:first.bounds toView:sv];
        fieldRect.size.height += 12.0;
        [sv scrollRectToVisible:fieldRect animated:NO];
    }
}

- (void)calKeyboardWillChangeFrame:(NSNotification *)note {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self calKeyboardWillChangeFrame:note]; });
        return;
    }
    NSValue *value = note.userInfo[UIKeyboardFrameEndUserInfoKey];
    CGRect kb = [value isKindOfClass:[NSValue class]] ? [value CGRectValue] : CGRectZero;
    [self calApplyKeyboardScreenFrame:kb];
}

- (void)calKeyboardWillHide:(NSNotification *)note {
    (void)note;
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self calKeyboardWillHide:nil]; });
        return;
    }
    [self calRestoreKeyboardInset];
}

#pragma mark - 构建骨架

- (BOOL)r10ConsoleLandscape {
    return [UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad
        && _card.bounds.size.width > _card.bounds.size.height;
}

- (BOOL)r10ConsoleReadability {
    // 截图可能是竖屏照片：可读性遮罩与底部 inset 覆盖所有 iPad 方向；音乐 UI 仍只改横屏。
    return [UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad;
}

- (void)buildInCard:(UIView *)card contentTop:(CGFloat)top {
    _card = card;
    _contentTop = top;
    _currentIndex = 0;
    _navBar = nil;
    _contentWrap = nil;
    _chromeWrap = nil;
    _currentPage = nil;
    [_resInjectorView removeFromSuperview];
    _resInjectorView = nil;
    [_pageCache removeAllObjects];
    _pageCacheVisualSig = 0;
    [self rebuildChromeAnimated:NO];
}

- (void)relayoutForCard:(UIView *)card contentTop:(CGFloat)top {
    if (card != _card || !card) return;
    _contentTop = top;
    [self rebuildChromeAnimated:NO];
}

- (NSUInteger)currentVisualSignature {
    CalenorTheme *t = [CalenorTheme shared];
    CalenorConfig *cfg = [CalenorConfig shared];
    NSUInteger h = 1469598103934665603ULL;
    #define CALENOR_MIX_SIG(v) do { h ^= (NSUInteger)(v); h *= 1099511628211ULL; } while (0)
    CALENOR_MIX_SIG(t.glassEnabled ? 1 : 0);
    CALENOR_MIX_SIG(t.liquidGlassEnabled ? 1 : 0);
    CALENOR_MIX_SIG((NSInteger)t.glassTier);
    CALENOR_MIX_SIG((NSInteger)llround(t.glassStrength * 100.0));
    CALENOR_MIX_SIG((NSInteger)t.accentIndex);
    CALENOR_MIX_SIG([cfg boolForKey:@"panel_bg_on" default:NO] ? 1 : 0);
    // 转场/轮廓开关只影响运行态或开关自身：由控件 onChange 原地更新，不再触发整页重建（轮廓色块选中态仍在签名内）。
    CALENOR_MIX_SIG([cfg integerForKey:@"outline_color_index" default:0]);
    NSString *snowHex = [cfg objectForKey:@"fx_snow_color" default:@"FFFFFF"];
    CALENOR_MIX_SIG([snowHex isKindOfClass:[NSString class]] ? (NSUInteger)snowHex.hash : 0);
    #undef CALENOR_MIX_SIG
    return h;
}

- (void)syncFromConfig {
    CFAbsoluteTime __areaT0 = CACurrentMediaTime();
    if (!_card) return;
    // r7：只有配置真的变过才重建当前页。
    // 旧实现每次面板 show 都无条件整页重建（音乐页 = 上千个控件的视图树），
    // 快速开关面板时等于反复构建/销毁整棵页面树 → 主线程 HANG 117ms 的直接来源。
    NSUInteger ver = [CalenorConfig shared].configVersion;
    if (ver == _lastBuiltConfigVersion && _currentPage && _currentPage.superview) return;
    NSUInteger visSig = [self currentVisualSignature];
    // R110：玻璃/外观签名没变时只原地刷新控件值（不重建整页）；只有外观/玻璃变化才重建并清缓存。
    if (_currentPage && _currentPage.superview && visSig == _pageCacheVisualSig) {
        if (_currentIndex == 3) [self refreshMusicWorkbenchR10];
        else [self refreshCachedPageControls:_currentPage];
        objc_setAssociatedObject(_currentPage, &kCalenorPageCfgVersionKey, @(ver), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (_pageCache[@(_currentIndex)] == _currentPage) _pageCacheVersion = ver;
        _lastBuiltConfigVersion = ver;
        CalenorPerfAreaRecord(CalenorPerfAreaConsoleSync, "syncRefresh", (CACurrentMediaTime() - __areaT0) * 1000.0);
        return;
    }
    [self rebuildCurrentPageAnimated:NO];

    CalenorPerfAreaRecord(CalenorPerfAreaConsoleSync, "syncFromConfig", (CACurrentMediaTime() - __areaT0) * 1000.0);
}

- (void)rebuildChromeAnimated:(BOOL)animated {
    CFAbsoluteTime __areaT0 = CACurrentMediaTime();
#pragma unused(animated)
    if (!_card) return;
    // R108：chrome 重排会摘掉旧 _contentWrap，先把资源注入器子页收掉并恢复页面可见，避免隐藏态残留。
    if (_resInjectorView) {
        [_resInjectorView removeFromSuperview];
        _resInjectorView = nil;
    }
    if (_currentPage) _currentPage.hidden = NO;
    // r7：页面视图在 chrome 重建中存活（先摘下再挂回新容器），只重建导航壳。
    // 旧实现把 _currentPage 置空 → 每次 applyCardFrame/relayout 都整页重建。
    UIView *keptPage = _currentPage;
    CGFloat W = _card.bounds.size.width;
    CGFloat H = _card.bounds.size.height;
    // A5：卡片宽度变化（旋转/分屏/紧凑切换）时缓存页旧 frame 不再适用；清缓存并按新宽度重建当前页。
    BOOL widthChanged = (_lastChromeWidth > 1.0 && fabs(W - _lastChromeWidth) > 0.5);
    if (widthChanged) {
        [_pageCache removeAllObjects];
        keptPage = nil;
    }
    _lastChromeWidth = W;
    [self calRestoreKeyboardInset];
    [keptPage removeFromSuperview];
    [_navBar removeFromSuperview];
    [_contentWrap removeFromSuperview];
    [_chromeWrap removeFromSuperview]; // R25 修②：旧壳容器一并摘除，避免两层面板叠在一起
    _currentPage = nil;
    // R123：按用户要求恢复左侧图标导航（不再用顶部紧凑横条）；手机左导航收窄到约 56pt。
    _navWide = (W >= 700.0);
    _navCompact = NO;
    CGFloat navW = _navWide ? MAX(180.0, MIN(200.0, W * 0.18)) : MAX(56.0, MIN(100.0, W * 0.13));

    // v1.8.0 音乐页独立整页：隐藏控制台导航，工作台占满面板全宽（音乐页内部有自己的左导航）
    BOOL musicPage = (_currentIndex == 3);
    BOOL compactNavVisible = (_navCompact && !musicPage);
    CGFloat compactNavH = compactNavVisible ? 50.0 : 0.0;

    // 内容整体容器（裁底部圆角；顶部与标题栏相接为直角）
    UIView *wrap = [[UIView alloc] initWithFrame:CGRectMake(0, _contentTop, W, H - _contentTop)];
    wrap.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    wrap.clipsToBounds = YES;
    // iPad 横屏控制台内容区加浅色遮罩，阻止游戏 HUD 文字透过玻璃干扰阅读；音乐页保持透明材质。
    // -35 B11：灰带根因=该遮罩与玻璃开关无关恒 α0.94；玻璃 ON 时改 clear（透光由 _card 玻璃承担），OFF 保留可读性遮罩
    // R23 修复「自定义背景只有顶部一小条」：遮罩本来是为了玻璃关掉时的可读性，
    // 但它不透明（α≈0.94）会把铺在卡片上的自定义背景图整块盖住，只剩标题栏露一条。
    // 自定义背景开启时遮罩必须让路（图片自带的 scrim 已经保证可读性），玻璃开时也照旧走 clear。
    // R25 修②：遮罩必须挂在 wrap 上并被 refreshWrapScrim 复用同一只视图；
    // 原实现把 wrap 当局部变量，refreshWrapScrim 却去刷 _contentWrap（它的子视图）→ 永远刷不到。
    wrap.backgroundColor = [self wrapScrimColor];
    _chromeWrap = wrap;
    wrap.layer.cornerRadius = _card.layer.cornerRadius;
    if ([wrap.layer respondsToSelector:@selector(setCornerCurve:)]) wrap.layer.cornerCurve = kCACornerCurveContinuous;
    if (@available(iOS 11.0, *)) {
        wrap.layer.maskedCorners = kCALayerMinXMaxYCorner | kCALayerMaxXMaxYCorner;
    }
    [_card addSubview:wrap];

    if (compactNavVisible) {
        UIScrollView *strip = [[UIScrollView alloc] initWithFrame:CGRectMake(0, 0, W, compactNavH)];
        strip.showsHorizontalScrollIndicator = NO;
        strip.showsVerticalScrollIndicator = NO;
        strip.alwaysBounceHorizontal = YES;
        strip.backgroundColor = [CalenorTheme.lightFrostFill colorWithAlphaComponent:0.05];
        strip.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        _navBar = strip;
        _navBar.hidden = NO;
    } else {
        _navBar = [[UIView alloc] initWithFrame:CGRectMake(0, 0, musicPage ? 0.0 : navW, wrap.bounds.size.height)];
        _navBar.autoresizingMask = UIViewAutoresizingFlexibleHeight;
        _navBar.hidden = musicPage; // v1.8.0：音乐页无控制台导航，防双导航/穿模
        // 导航层只比右侧内容区稍差一点点通透感：极浅磨砂（5%），去掉色块感；内容区保持 clear。
        _navBar.backgroundColor = [CalenorTheme.lightFrostFill colorWithAlphaComponent:0.05];
    }
    [wrap addSubview:_navBar];
    [self buildNavItems];

    UIView *sep = compactNavVisible
        ? [[UIView alloc] initWithFrame:CGRectMake(0, compactNavH - 0.5, W, 0.5)]
        : [[UIView alloc] initWithFrame:CGRectMake(navW - 1.0, 12, 1.0, wrap.bounds.size.height - 24)];
    sep.backgroundColor = CalenorTheme.hairlineColor;
    sep.userInteractionEnabled = NO;
    sep.autoresizingMask = compactNavVisible ? UIViewAutoresizingFlexibleWidth : UIViewAutoresizingFlexibleHeight;
    // 紧凑导航时 _navBar 是可横向滚动的 UIScrollView，分隔线必须固定在 wrap 上，不能随 tab 滚走。
    if (compactNavVisible) [wrap addSubview:sep];
    else [_navBar addSubview:sep];

    CGFloat cw = compactNavVisible ? 0.0 : (musicPage ? 0.0 : navW); // 音乐/紧凑模式内容起点 x=0，占满整卡
    CGFloat contentY = compactNavVisible ? compactNavH : 0.0;
    _contentWrap = [[UIView alloc] initWithFrame:CGRectMake(cw, contentY, W - cw, wrap.bounds.size.height - contentY)];
    _contentWrap.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [wrap addSubview:_contentWrap];
    [self applyTextAlpha]; // r14：恢复“文字/控件浓度”（自定义背景下可调，默认 100%）

    // 挂到卡片（确保位于飘雪层之上）：wrap 是最后 addSubview，天然在雪层之上。
    if (keptPage) {
        // 复用上一棵页面树：autoresizing 跟随新容器尺寸，零重建
        keptPage.frame = _contentWrap.bounds;
        [_contentWrap addSubview:keptPage];
        _currentPage = keptPage;
    } else {
        [self rebuildCurrentPageAnimated:NO];
    }
    CalenorPerfAreaRecord(CalenorPerfAreaConsoleChrome, "chrome", (CACurrentMediaTime() - __areaT0) * 1000.0);
}

#pragma mark - 导航

- (NSArray<NSString *> *)navTitles { return @[@"首页", @"辅助功能", @"视觉", @"音乐", @"资源注入", @"诊断", @"关于"]; }
- (NSArray<NSString *> *)navIcons  { return @[@"house", @"slider.horizontal.3", @"paintbrush", @"music.note", @"shippingbox", @"doc.text.magnifyingglass", @"info.circle"]; }

- (void)buildNavItems {
    if (!_navButtons) _navButtons = [NSMutableArray array];
    for (UIButton *b in _navButtons) [b removeFromSuperview];
    CGFloat navW = _navBar.bounds.size.width;
    NSArray<NSString *> *titles = [self navTitles];
    NSArray<NSString *> *icons = [self navIcons];
    if (_navCompact && !_navBar.hidden) {
        // A5：<600pt 顶部横向紧凑切换（可横向滚动），不占用左侧栏宽度。
        CGFloat x = 10.0;
        UIFont *tabFont = [UIFont systemFontOfSize:13.5 weight:UIFontWeightMedium];
        for (NSInteger i = 0; i < (NSInteger)titles.count; i++) {
            UIButton *b = (i < (NSInteger)_navButtons.count) ? _navButtons[(NSUInteger)i] : nil;
            UIImage *img = [UIImage systemImageNamed:icons[(NSUInteger)i]];
            if (!b) {
                b = [UIButton buttonWithType:UIButtonTypeCustom];
                b.layer.cornerRadius = 12.0;
                if ([b.layer respondsToSelector:@selector(setCornerCurve:)]) b.layer.cornerCurve = kCACornerCurveContinuous;
                b.layer.masksToBounds = YES;
                b.layer.borderWidth = 0.5;
                [b addTarget:self action:@selector(navTapped:) forControlEvents:UIControlEventTouchUpInside];
                UIImageView *iv = [[UIImageView alloc] initWithImage:img];
                iv.contentMode = UIViewContentModeScaleAspectFit;
                iv.tag = 1;
                [b addSubview:iv];
                [_navButtons addObject:b];
            }
            b.tag = kCalenorNavTagBase + i;
            b.layer.cornerRadius = 12.0;
            CGSize ts = [titles[(NSUInteger)i] sizeWithAttributes:@{NSFontAttributeName: tabFont}];
            CGFloat bw = MIN(MAX(ceil(ts.width) + 48.0, 64.0), 120.0);
            b.frame = CGRectMake(x, 3.0, bw, 44.0);
            UIImageView *iv = (UIImageView *)[b viewWithTag:1];
            iv.image = img;
            iv.frame = CGRectMake(10.0, 14.0, 16.0, 16.0);
            UILabel *lb = (UILabel *)[b viewWithTag:2];
            if (!lb) {
                lb = [[UILabel alloc] init];
                lb.tag = 2;
                lb.lineBreakMode = NSLineBreakByTruncatingTail;
                [b addSubview:lb];
            }
            lb.font = tabFont;
            lb.text = titles[(NSUInteger)i];
            lb.textAlignment = NSTextAlignmentLeft;
            lb.hidden = NO;
            lb.frame = CGRectMake(30.0, 12.0, MAX(10.0, bw - 36.0), 20.0);
            [_navBar addSubview:b];
            x += bw + 6.0;
        }
        if ([_navBar isKindOfClass:[UIScrollView class]]) {
            UIScrollView *strip = (UIScrollView *)_navBar;
            strip.contentSize = CGSizeMake(MAX(navW, x - 6.0 + 10.0), _navBar.bounds.size.height);
        }
        [self updateNavSelection];
        return;
    }
    // 原版导航：图标 + 文字 + 圆角胶囊；未选胶囊用更薄的磨砂（比旧版更通透），选中强调柔底 + 细描边。
    CGFloat itemH = _navWide ? 44.0 : 40.0;
    CGFloat itemGap = _navWide ? 10.0 : 8.0;
    CGFloat xPad = 10.0;
    CGFloat y = 14.0;
    for (NSInteger i = 0; i < (NSInteger)titles.count; i++) {
        UIButton *b = (i < (NSInteger)_navButtons.count) ? _navButtons[(NSUInteger)i] : nil;
        UIImage *img = [UIImage systemImageNamed:icons[(NSUInteger)i]];
        if (!b) {
            b = [UIButton buttonWithType:UIButtonTypeCustom];
            b.layer.cornerRadius = CalenorTheme.radiusControl;
            if ([b.layer respondsToSelector:@selector(setCornerCurve:)]) b.layer.cornerCurve = kCACornerCurveContinuous;
            b.layer.masksToBounds = YES;
            b.layer.borderWidth = 0.5;
            [b addTarget:self action:@selector(navTapped:) forControlEvents:UIControlEventTouchUpInside];
            UIImageView *iv = [[UIImageView alloc] initWithImage:img];
            iv.contentMode = UIViewContentModeScaleAspectFit;
            iv.tag = 1;
            [b addSubview:iv];
            [_navButtons addObject:b];
        }
        b.tag = kCalenorNavTagBase + i;
        b.frame = CGRectMake(xPad, y, navW - xPad * 2.0, itemH);
        UIImageView *iv = (UIImageView *)[b viewWithTag:1];
        iv.image = img;
        UILabel *lb = (UILabel *)[b viewWithTag:2];
        if (_navWide) {
            iv.frame = CGRectMake(14, (itemH - 18) / 2.0, 18, 18);
            if (!lb) {
                lb = [[UILabel alloc] initWithFrame:CGRectMake(42, (itemH - 20) / 2.0, navW - xPad * 2.0 - 48, 20)];
                lb.tag = 2;
                [b addSubview:lb];
            }
            lb.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightMedium];
            lb.lineBreakMode = NSLineBreakByTruncatingTail;
            lb.textAlignment = NSTextAlignmentLeft;
            lb.frame = CGRectMake(42, (itemH - 20) / 2.0, MAX(10.0, navW - xPad * 2.0 - 48), 20);
            lb.text = titles[(NSUInteger)i];
            lb.hidden = NO;
        } else {
            iv.frame = CGRectMake((navW - xPad * 2.0 - 20) / 2.0, (itemH - 20) / 2.0, 20, 20);
            if (lb) lb.hidden = YES;
        }
        [_navBar addSubview:b];
        y += itemH + itemGap;
    }
    [self updateNavSelection];
}

- (void)updateNavSelection {
    UIColor *accent = [[CalenorTheme shared] accentColor];
    for (UIView *v in _navBar.subviews) {
        if (![v isKindOfClass:[UIButton class]]) continue;
        if (v.tag < kCalenorNavTagBase || v.tag >= kCalenorNavTagBase + 100) continue;
        BOOL on = (v.tag - kCalenorNavTagBase == _currentIndex);
        BOOL glassSel = [[CalenorTheme shared] prefersGlassSelectionHighlight];
        if (on) {
            v.backgroundColor = glassSel ? [UIColor colorWithWhite:1.0 alpha:0.22] : [[CalenorTheme shared] accentSoftColor];
            v.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:glassSel ? 0.20 : 0.12].CGColor;
        } else {
            // 未选胶囊：更薄的浅磨砂，去掉色块感。
            v.backgroundColor = [CalenorTheme.lightFrostFill colorWithAlphaComponent:CalenorTheme.lightFrostVeilAlpha * 0.5];
            v.layer.borderColor = CalenorTheme.hairlineColor.CGColor;
        }
        UIImageView *iv = (UIImageView *)[v viewWithTag:1];
        UILabel *lb = (UILabel *)[v viewWithTag:2];
        UIColor *onColor = glassSel ? CalenorTheme.labelColor : accent;
        iv.tintColor = on ? onColor : CalenorTheme.secondaryLabelColor;
        lb.textColor = on ? onColor : CalenorTheme.secondaryLabelColor;
        if (on && _navCompact && [_navBar isKindOfClass:[UIScrollView class]]) {
            UIScrollView *strip = (UIScrollView *)_navBar;
            CGRect tabRect = CGRectInset(v.frame, -10.0, 0.0);
            [strip scrollRectToVisible:tabRect animated:NO];
        }
    }
}

- (void)navTapped:(UIButton *)sender {
    NSInteger idx = sender.tag - kCalenorNavTagBase;
    if (idx == _currentIndex && _currentPage) return;
    [self switchToPage:idx];
}

#pragma mark - 页面切换（同一容器，淡入+轻位移；销毁重建保证与配置一致）

- (void)switchToPage:(NSInteger)idx {
    [self calRestoreKeyboardInset];
    // R108：切页先关闭资源注入器子页并恢复原页面显示。
    [self closeResourceInjectorPage];
    // -42 R13 P0-2：离开音乐页/切页先清 HUD 设置残层（白斑根因之一），取证 cleared_on_exit
    if (s_hudOverlay) { s_ovClearedOnExit = YES; [self closeMusicHudSettings]; }
    // R20 P0 第六轮：切页兜底回收 HUD 编辑会话，防止会话未正常结束时连点按钮被永久隐藏。
    if (s_hudEditActive) [self endHudEditSession];
    BOOL switchingShell121 = (_currentIndex == 3) != (idx == 3);
    _currentIndex = idx;
    [self updateNavSelection];
    [CalenorUISfx play:CalenorSfxPage]; // r6：翻页音效（轻琶音）
    CalenorTheme *theme = [CalenorTheme shared];
    BOOL r10PageTransition = [UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad
                             && _card.bounds.size.width > _card.bounds.size.height;
    // 仅 iPad 横屏接入音乐/性能动画开关；手机与其他方向保持原版恒定 YES 路径。
    BOOL animateWindow = r10PageTransition ? (idx == 3 ? theme.musicAnimationsEnabled : theme.transitionEnabled) : YES;
    [CalenorMenuPanel setMusicMode:(idx == 3) animated:animateWindow];
    // 音乐页边界切换只走 MenuPanel.applyCardFrame 内的 chrome 刷新，不再事后重复 refresh（原实现重复 2–3 次）。
    // 仅 iPad 横屏强制校正导航壳；手机保持原有切换路径。
    if (r10PageTransition && switchingShell121) [self rebuildChromeAnimated:NO];
    BOOL animatePage = r10PageTransition ? (idx == 3 ? theme.musicAnimationsEnabled : theme.transitionEnabled) : YES;
    [self rebuildCurrentPageAnimated:animatePage];
}

- (void)refreshMusicWorkbenchR10 {
    CalenorMusicWorkbench *wb = _musicWorkbench;
    if (!wb) return;
    if ([wb respondsToSelector:@selector(setMusicAnimationsEnabled:)]) {
        [wb setMusicAnimationsEnabled:[CalenorTheme shared].musicAnimationsEnabled];
    }
    if ([wb respondsToSelector:@selector(refreshThemeAppearance)]) [wb refreshThemeAppearance];
}


// R85：主页控制台/设置页注释小字清理（与工作台同一口径：小号 tertiary 说明文字隐藏清空）。
static void CalenorConsoleStripAnnotationLabels(UIView *root) {
    if (!root) return;
    if ([root isKindOfClass:[UILabel class]]) {
        UILabel *l = (UILabel *)root;
        CGFloat ps = l.font.pointSize;
        if (ps > 8.0 && ps <= 11.2 && l.text.length > 0) {
            CGFloat r=0,g=0,b=0,a=0,tr=0,tg=0,tb=0,ta=0;
            UIColor *ter = CalenorTheme.tertiaryLabelColor;
            if ([l.textColor getRed:&r green:&g blue:&b alpha:&a] && [ter getRed:&tr green:&tg blue:&tb alpha:&ta] &&
                fabs(r-tr)<0.08 && fabs(g-tg)<0.08 && fabs(b-tb)<0.08) {
                l.hidden = YES; l.text = @"";
            }
        }
        return;
    }
    for (UIView *v in [root.subviews copy]) CalenorConsoleStripAnnotationLabels(v);
}

- (void)rebuildCurrentPageAnimated:(BOOL)animated {
    CFAbsoluteTime __areaT0 = CACurrentMediaTime();
    if (!_contentWrap) return;
    [self closeResourceInjectorPage];
    NSUInteger curCfgVer = [CalenorConfig shared].configVersion;
    _lastBuiltConfigVersion = curCfgVer; // r7：记录本次构建对应的配置版本
    // R110：页缓存不再因 configVersion 变化整体清空；仅玻璃/外观签名变化才失效（避免旧卡片玻璃停留旧材质）。
    NSUInteger visSig = [self currentVisualSignature];
    if (_pageCacheVisualSig != visSig) {
        [_pageCache removeAllObjects];
        _pageCacheVisualSig = visSig;
    }
    UIView *old = _currentPage;
    // R25 需求2：切页/返回前先把旧页可能挂在 window 上的全屏音乐面板立刻撤下，
    // 不等锚点 dealloc（原来要等 0.3s 动画 completion）→ 消除「卡一下 + 两层内容穿模」。
    if ([old isKindOfClass:[CalenorDangoPageAnchor class]]) {
        [(CalenorDangoPageAnchor *)old teardownForPageTransition];
    }
    if (s_hudOverlay) { [self closeMusicHudSettings]; } // R25：HUD 设置浮层同样不能残留到下一页
    // R91：非音乐页按配置版本缓存复用（音乐页含 Dango 锚点仍重建）；切回旧页不再重建整棵控件树。
    BOOL cacheable = (_currentIndex != 3);
    UIView *next = cacheable ? _pageCache[@(_currentIndex)] : nil;
    // R108 关键修复：缓存命中的若是当前页自己，必须先摘出缓存强制重建；
    // 否则新页先 addSubview、收尾又被 old removeFromSuperview 移除，整页会消失只剩外卡玻璃（R107 发白根因）。
    if (next && next == old) {
        [_pageCache removeObjectForKey:@(_currentIndex)];
        next = nil;
    }
    if (next) {
        CalenorPanelPerfScopeEnter(CalenorPanelPerfTagPageCacheHit);
        [next removeFromSuperview];
        next.hidden = NO;
        next.alpha = 1.0;
        next.transform = CGAffineTransformIdentity;
        next.userInteractionEnabled = YES;
        next.frame = _contentWrap.bounds;
        NSNumber *builtVer = objc_getAssociatedObject(next, &kCalenorPageCfgVersionKey);
        if (!builtVer || builtVer.unsignedIntegerValue != curCfgVer) {
            [self refreshCachedPageControls:next];
            objc_setAssociatedObject(next, &kCalenorPageCfgVersionKey, @(curCfgVer), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        [next setNeedsLayout];
        [next layoutIfNeeded];
        [_contentWrap addSubview:next];
        CalenorPanelPerfScopeExit(CalenorPanelPerfTagPageCacheHit);
    } else {
        CalenorPanelPerfScopeEnter(CalenorPanelPerfTagPageCacheMiss);
        next = [self buildPage:_currentIndex];
        next.frame = _contentWrap.bounds;
        next.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        // R10/N1: 10×10 创建后必须在真实 bounds 上显式布一次，避免 nav/content 保留旧宽度。
        [next setNeedsLayout];
        [next layoutIfNeeded];
        [_contentWrap addSubview:next];
        if (cacheable) {
            objc_setAssociatedObject(next, &kCalenorPageCfgVersionKey, @(curCfgVer), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            _pageCache[@(_currentIndex)] = next;
        }
        CalenorConsoleStripAnnotationLabels(_contentWrap);
        CalenorPanelPerfScopeExit(CalenorPanelPerfTagPageCacheMiss);
    }
    _pageCacheVersion = curCfgVer;
    _currentPage = next;
    if (_currentIndex == 1 && _assistFilterText.length > 0 && [next isKindOfClass:[UIScrollView class]]) {
        [self applyAssistFilter:(UIScrollView *)next];
    }
    if (animated) {
        NSTimeInterval dur = CalenorTheme.transitionDuration;
        // R25：进入动画前把 next 的 alpha/transform 显式复位。
        // 原实现只写 next.alpha=0 / transform=translate(0,10)，若上一次动画被打断（页面树被
        // rebuildChromeAnimated: 摘下再挂回），next 可能带着残留 transform 叠加位移。
        next.alpha = 0.0;
        next.transform = CGAffineTransformMakeTranslation(0, 10);
        old.userInteractionEnabled = NO;
        old.hidden = YES; // R25：旧页立刻隐藏，不再与新页同时可见（消除穿模）
        [UIView animateWithDuration:dur delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
            next.alpha = 1.0;
            next.transform = CGAffineTransformIdentity;
        } completion:^(__unused BOOL finished) {
            // R25：无论动画是否被打断都清干净旧页，避免残留 alpha/transform 叠加
            old.alpha = 1.0; old.transform = CGAffineTransformIdentity;
            [old removeFromSuperview];
        }];
    } else {
        old.alpha = 1.0; old.transform = CGAffineTransformIdentity;
        [old removeFromSuperview];
    }

    CalenorPerfAreaRecord(CalenorPerfAreaConsolePage, "rebuildPage", (CACurrentMediaTime() - __areaT0) * 1000.0);
}

// R107：缓存页原地刷新（按控件记录的 action 名读取最新运行态，不重建控件树/玻璃层）。
- (BOOL)currentSwitchValueForAction:(SEL)action current:(BOOL)cur {
    NSString *n = NSStringFromSelector(action);
    CalenorConfig *cfg = [CalenorConfig shared];
    if ([n isEqualToString:@"fpsToggled:"]) return [CalenorFPSHUDManager shared].isEnabled;
    if ([n isEqualToString:@"cpsToggled:"]) return [CalenorCPSHUDManager shared].isEnabled;
    if ([n isEqualToString:@"cpsColorToggled:"]) return cfg.cpsColorMode == 1;
    if ([n isEqualToString:@"cpsProbeToggled:"]) return [cfg boolForKey:@"cps_probe_on" default:NO];
    if ([n isEqualToString:@"outlineEnabledToggled:"]) return [cfg boolForKey:@"outline_enabled" default:YES];
    if ([n isEqualToString:@"outline3DToggled:"]) return [cfg boolForKey:@"outline_display_3d" default:[cfg boolForKey:@"outline_mode_3d" default:NO]];
    if ([n isEqualToString:@"motionBlurToggled:"]) return [MGSettings sharedSettings].masterEnabled;
    if ([n isEqualToString:@"motionFocusToggled:"]) return [MGSettings sharedSettings].focusEnabled;
    if ([n isEqualToString:@"musicAnimationToggled:"]) return [CalenorTheme shared].musicAnimationsEnabled;
    if ([n isEqualToString:@"uiSfxToggled:"]) return [cfg boolForKey:@"ui_sfx_on" default:YES];
    if ([n isEqualToString:@"perfLogToggled:"]) return [CalenorPerfLog isEnabled];
    if ([n isEqualToString:@"perfToggled:"]) return cfg.perfMode;
    if ([n isEqualToString:@"hideBallToggled:"]) return [cfg boolForKey:@"fb_hidden" default:NO];
    if ([n isEqualToString:@"frostedGlassToggled:"]) return [CalenorTheme shared].glassEnabled;
    if ([n isEqualToString:@"liquidGlassToggled:"]) return [CalenorTheme shared].liquidGlassEnabled;
    if ([n isEqualToString:@"panelSnowToggled:"]) return cfg.menuSnowOn;
    if ([n isEqualToString:@"transitionToggled:"]) return [cfg boolForKey:@"ui_transition_on" default:YES];
    if ([n isEqualToString:@"panelBgToggled:"]) return [cfg boolForKey:@"panel_bg_on" default:NO];
    if ([n isEqualToString:@"fxSnowToggled:"]) return cfg.fxSnowOn;
    if ([n isEqualToString:@"fhMasterToggled:"]) return FHEnabled();
    if ([n isEqualToString:@"fhF0BoxToggled:"]) return FHF0BoxEnabled();
    if ([n isEqualToString:@"fhHomingToggled:"]) return FHHomingEnabled();
    if ([n isEqualToString:@"acMasterToggled:"]) return [CalenorAutoClicker shared].masterEnabled;
    if ([n isEqualToString:@"acTempHideToggled:"]) return [CalenorAutoClicker shared].temporarilyHidden;
    if ([n isEqualToString:@"killFXToggled:"]) return [cfg boolForKey:@"killfx_on" default:NO];
    if ([n isEqualToString:@"killFXSoundToggled:"]) return [cfg boolForKey:@"killfx_sound" default:YES];
    if ([n isEqualToString:@"fogVolToggled:"]) return [cfg boolForKey:@"fog_vol_on" default:NO];
    if ([n isEqualToString:@"invisESPToggled:"]) return [cfg boolForKey:@"invis_esp_on" default:NO];
    if ([n isEqualToString:@"invisVoiceToggled:"]) return [cfg boolForKey:@"invis_voice_on" default:YES];
    if ([n isEqualToString:@"invisDebugToggled:"]) return [cfg boolForKey:@"invis_esp_debug_all" default:NO];
    return cur;
}
- (float)currentSliderValueForAction:(SEL)action current:(float)cur {
    NSString *n = NSStringFromSelector(action);
    CalenorConfig *cfg = [CalenorConfig shared];
    if ([n isEqualToString:@"outlineBorderChanged:"]) return [cfg floatForKey:@"outline_border_percent" default:0.08f];
    if ([n isEqualToString:@"fhF0WChanged:"]) return FHGetF0BoxW();
    if ([n isEqualToString:@"fhF0HChanged:"]) return FHGetF0BoxH();
    if ([n isEqualToString:@"probeAlphaChanged:"]) return [cfg floatForKey:@"cps_probe_alpha" default:0.55f];
    if ([n isEqualToString:@"motionIntensityChanged:"]) return (float)[MGSettings sharedSettings].intensity;
    if ([n isEqualToString:@"motionFocusIntensityChanged:"]) return (float)[MGSettings sharedSettings].focusIntensity;
    if ([n isEqualToString:@"motionFocusRadiusChanged:"]) return (float)[MGSettings sharedSettings].focusRadius;
    if ([n isEqualToString:@"motionFocusFeatherChanged:"]) return (float)[MGSettings sharedSettings].focusFeather;
    if ([n isEqualToString:@"bgScrimChanged:"]) return [cfg floatForKey:@"panel_bg_scrim" default:0.42f];
    if ([n isEqualToString:@"bgTextAlphaChanged:"]) return [cfg floatForKey:@"panel_text_alpha" default:1.0f];
    if ([n isEqualToString:@"fxSnowDensityChanged:"]) return [cfg floatForKey:@"fx_snow_density" default:39.0f];
    if ([n isEqualToString:@"fxSnowSizeChanged:"]) return [cfg floatForKey:@"fx_snow_size" default:1.0f];
    if ([n isEqualToString:@"fxSnowSpeedChanged:"]) return [cfg floatForKey:@"fx_snow_speed" default:1.0f];
    if ([n isEqualToString:@"fxSnowGlowChanged:"]) return [cfg floatForKey:@"fx_snow_glow" default:1.6f];
    if ([n isEqualToString:@"invisBoxScaleChanged:"]) return [cfg floatForKey:@"invis_box_scale" default:1.6f];
    return cur;
}
- (NSString *)formattedSliderValueForAction:(SEL)action value:(float)v {
    NSString *n = NSStringFromSelector(action);
    if ([n isEqualToString:@"outlineBorderChanged:"]) return [NSString stringWithFormat:@"%.0f%%", v * 100.0f];
    if ([n isEqualToString:@"fhF0WChanged:"] || [n isEqualToString:@"fhF0HChanged:"]) return [NSString stringWithFormat:@"%.1f", v];
    if ([n isEqualToString:@"probeAlphaChanged:"]) return (v <= 0.001f) ? @"隐形" : [NSString stringWithFormat:@"%.0f%%", v * 100.0f];
    if ([n isEqualToString:@"fxSnowDensityChanged:"]) return [NSString stringWithFormat:@"%ld 颗", (long)lroundf(v)];
    if ([n isEqualToString:@"fxSnowSpeedChanged:"]) return [NSString stringWithFormat:@"%.1f×", v];
    if ([n isEqualToString:@"bgScrimChanged:"] || [n isEqualToString:@"bgTextAlphaChanged:"]) return [NSString stringWithFormat:@"%d%%", (int)lroundf(v * 100.0f)];
    if ([n isEqualToString:@"invisBoxScaleChanged:"]) return [NSString stringWithFormat:@"%.1f×", v];
    if ([n hasPrefix:@"motion"] || [n isEqualToString:@"fxSnowSizeChanged:"] || [n isEqualToString:@"fxSnowGlowChanged:"])
        return [NSString stringWithFormat:@"%.0f%%", v * 100.0f];
    return nil;
}
- (void)refreshCachedPageControls:(UIView *)root {
    if (!root) return;
    for (UIView *v in [root.subviews copy]) [self refreshCachedPageControls:v];
    if ([root isKindOfClass:[UISwitch class]]) {
        UISwitch *sw = (UISwitch *)root;
        BOOL val = sw.isOn;
        NSString *act = objc_getAssociatedObject(sw, &kCalenorControlActionKey);
        if (act.length) val = [self currentSwitchValueForAction:NSSelectorFromString(act) current:sw.isOn];
        switch (sw.tag) {
            case 0x6400: val = [CalenorFPSHUDManager shared].isEnabled; break;
            case 0x6401: val = [CalenorCPSHUDManager shared].isEnabled; break;
            case 0x6402: val = [CalenorTheme shared].glassEnabled; break;
            case 0x6403: val = [CalenorConfig shared].fxSnowOn; break;
            case 0x6F20: val = FHEnabled(); break;
            case 0x6F23: val = FHF0BoxEnabled(); break;
            case 0x6F24: val = FHHomingEnabled(); break;
            default: break;
        }
        if (sw.isOn != val) sw.on = val;
    } else if ([root isKindOfClass:[UISlider class]]) {
        UISlider *sl = (UISlider *)root;
        NSString *act = objc_getAssociatedObject(sl, &kCalenorControlActionKey);
        if (act.length) {
            SEL a = NSSelectorFromString(act);
            float val = [self currentSliderValueForAction:a current:sl.value];
            if (fabsf(sl.value - val) > 0.0005f) sl.value = val;
            UILabel *lab = [self valueLabelForSlider:sl];
            if (lab) { NSString *txt = [self formattedSliderValueForAction:a value:val]; if (txt) lab.text = txt; }
        }
    }
}

- (UIView *)buildPage:(NSInteger)idx {
    switch (idx) {
        case 0: return [self buildHomePage];
        case 1: return [self buildAssistPage];
        case 2: return [self buildBeautyPage];
        case 3: return [self buildMusicPage];
        case 4: return [self buildResourceInjectorPage];
        case 5: return [self buildDiagPage];
        case 6: return [self buildAboutPage];
        default: return [self buildHomePage];
    }
}

#pragma mark - 行/卡片工厂

- (UIScrollView *)newPageScroll {
    UIScrollView *sv = [[UIScrollView alloc] initWithFrame:_contentWrap.bounds];
    sv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    sv.showsVerticalScrollIndicator = NO;
    sv.alwaysBounceVertical = YES;
    if ([self r10ConsoleReadability]) {
        // 底部 HUD 编辑/恢复按钮必须能滚离屏幕底边，避免贴边、越界或被游戏 HUD 遮挡。
        // R32E：内容从悬浮底栏下方穿过（浮岛观感来源），底部至少留出底栏高 + 24。
        CGFloat islandInset = [CalenorIslandHUD recommendedContentBottomInset];
        sv.contentInset = UIEdgeInsetsMake(0.0, 0.0, MAX(32.0, islandInset), 0.0);
        if (@available(iOS 11.0, *)) sv.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    }
    return sv;
}

- (void)sectionTitle:(NSString *)text in:(UIScrollView *)sv y:(CGFloat *)y width:(CGFloat)w {
    BOOL r10 = [self r10ConsoleLandscape];
    CGFloat x = r10 ? 14.0 : 16.0;
    UILabel *lb = [[UILabel alloc] initWithFrame:CGRectMake(x, *y, w - x - (r10 ? 14.0 : 16.0), 20)];
    lb.text = text;
    lb.font = [CalenorTheme fontSectionTitle]; // R32C P2：字号层级单源
    lb.textColor = CalenorTheme.secondaryLabelColor;
    if (r10) {
        lb.shadowColor = [UIColor colorWithWhite:1.0 alpha:0.5];
        lb.shadowOffset = CGSizeMake(0, 0.5);
    }
    [sv addSubview:lb];
    *y += r10 ? 36.0 : 32.0; // iPad 横屏分区标题与卡片留出更明确的呼吸间距
}

#pragma mark - U-9 辅助页搜索过滤（构建期分组，无热路径循环）

static char kCalenorAssistSectionKwKey;

- (NSString *)assistFilterTrimmed {
    return [(_assistFilterText ?: @"") stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]].lowercaseString;
}

// 分区标题注册：标题标签 tag 0x7100，关键字挂关联对象；分区内卡片由 card.tag 0x7101 标记。
- (void)assistTagSection:(UIScrollView *)sv keywords:(NSString *)kw {
    UILabel *t = (UILabel *)sv.subviews.lastObject;
    if ([t isKindOfClass:[UILabel class]]) {
        t.tag = 0x7100;
        objc_setAssociatedObject(t, &kCalenorAssistSectionKwKey, kw, OBJC_ASSOCIATION_COPY_NONATOMIC);
    }
}

- (BOOL)assistKeyword:(NSString *)kw contains:(NSString *)f {
    if (f.length == 0) return YES;
    return [kw.lowercaseString containsString:f];
}

// 按关键字过滤分区：不匹配的标题/整块卡片隐藏；可见分区在搜索栏下方紧凑重排。
- (void)applyAssistFilter:(UIScrollView *)sv {
    NSString *f = [self assistFilterTrimmed];
    NSMutableArray<NSMutableArray<UIView *> *> *groups = [NSMutableArray array];
    NSMutableArray<UIView *> *cur = nil;
    for (UIView *v in sv.subviews) {
        if (v.tag == 0x7100) {
            cur = [NSMutableArray arrayWithObject:v];
            [groups addObject:cur];
        } else if (v.tag == 0x7101 && cur) {
            [cur addObject:v];
        }
    }
    CGFloat cursor = 54.0; // 搜索栏（y14 + h40）下方
    for (NSMutableArray *g in groups) {
        UIView *title = g.firstObject;
        NSString *kw = objc_getAssociatedObject(title, &kCalenorAssistSectionKwKey) ?: @"";
        BOOL match = (f.length == 0) || [self assistKeyword:kw contains:f] || [kw rangeOfString:@"连点器"].location != NSNotFound; // R124：连点器分区永不被搜索过滤藏掉
        for (UIView *v in g) v.hidden = !match;
        if (!match) continue;
        CGRect tf = title.frame;
        title.frame = CGRectMake(tf.origin.x, cursor, tf.size.width, tf.size.height);
        cursor += 36.0;
        for (NSUInteger i = 1; i < g.count; i++) {
            UIView *card = g[i];
            CGRect cf = card.frame;
            card.frame = CGRectMake(cf.origin.x, cursor, cf.size.width, cf.size.height);
            cursor += cf.size.height + 16.0;
        }
    }
    sv.contentSize = CGSizeMake(sv.bounds.size.width, cursor + 16.0);
}

- (void)assistSearchChanged:(UITextField *)tf {
    _assistFilterText = tf.text ?: @"";
    // 原地过滤而不是整页重建：保留搜索框第一响应者与当前滚动/键盘 inset，输入不再掉键盘。
    if ([_currentPage isKindOfClass:[UIScrollView class]]) {
        UIScrollView *sv = (UIScrollView *)_currentPage;
        [self applyAssistFilter:sv];
        CGFloat maxY = MAX(0.0, sv.contentSize.height - sv.bounds.size.height + sv.contentInset.bottom);
        if (sv.contentOffset.y > maxY) sv.contentOffset = CGPointMake(0.0, maxY);
    } else {
        [self rebuildCurrentPageAnimated:NO];
    }
}

- (UIView *)cardIn:(UIScrollView *)sv y:(CGFloat *)y width:(CGFloat)w height:(CGFloat)h {
    UIView *c = [[UIView alloc] initWithFrame:CGRectMake(14, *y, w - 28, h)];
    c.backgroundColor = CalenorTheme.cardFillColor;
    c.layer.cornerRadius = CalenorTheme.radiusCard;
    c.layer.borderWidth = 1.0;
    c.layer.borderColor = CalenorTheme.hairlineColor.CGColor;
    if ([c.layer respondsToSelector:@selector(setCornerCurve:)]) c.layer.cornerCurve = kCACornerCurveContinuous;
    c.layer.masksToBounds = YES;
    // R27 G1（用户最满意、优先级最高）：控制台所有设置白色区块统一改毛玻璃。
    // cardIn: 是控制台五页所有设置卡片的唯一工厂 —— 在这里接入 = 一次覆盖全部，不漏任何一块。
    // 主题侧 G2 描边（淡白 0.8pt）+ 高光圈、G3 专用磨砂度（介于两档之间）都在 applySettingsBlockStyle: 内完成；
    // 玻璃总开关关闭时走 applyGlassToPanel: 的 off 分支，同样保留 G2 描边 + 高光圈，不退回纯白实心块。
    [CalenorTheme applySettingsBlockStyle:c];
    [sv addSubview:c];
    *y += h + (w >= 700.0 ? 16.0 : 14.0); // R123：恢复原版卡片间距
    return c;
}

- (UISwitch *)switchRowIn:(UIView *)card y:(CGFloat)y title:(NSString *)title subtitle:(NSString *)sub on:(BOOL)on action:(SEL)action {
    sub = nil; // R129：全插件去除注释小字——开关副文案一律不绘制
    CGFloat w = card.bounds.size.width;
    UISwitch *sw = [[UISwitch alloc] init];
    [sw sizeToFit];
    CGFloat controlWidth = CGRectGetWidth(sw.bounds);
    BOOL iPadRow = [UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad
                   && w >= 700.0 && card.bounds.size.width > card.bounds.size.height;
    // iPad 横屏整行排版：标签与开关按行高垂直居中，不再误用手机双列宽度。
    BOOL landscapeSplit = !iPadRow && w >= 560.0 && sub.length == 0 && title.length <= 12;
    CGFloat colW = (w - 12.0) / 2.0;
    CGFloat colX = (landscapeSplit && fabs(y - 56.0) < 1.0) ? colW + 12.0 : 0.0;
    CGFloat labelW = (landscapeSplit ? colW : w) - controlWidth - 44.0;
    CGFloat rowH = iPadRow ? 52.0 : 48.0;
    if (!iPadRow) {
        UIView *rowCapsule = [[UIView alloc] initWithFrame:CGRectMake(14.0 + colX, y,
                                                                       landscapeSplit ? colW : w - 28.0,
                                                                       rowH - 6.0)];
        rowCapsule.backgroundColor = UIColor.clearColor;
        rowCapsule.layer.borderWidth = 0.5;
        rowCapsule.layer.borderColor = CalenorTheme.hairlineColor.CGColor;
        rowCapsule.layer.cornerRadius = 11.0;
        if ([rowCapsule.layer respondsToSelector:@selector(setCornerCurve:)]) rowCapsule.layer.cornerCurve = kCACornerCurveContinuous;
        [card addSubview:rowCapsule];
    }
    // U-5：单行开关标题在行内垂直居中，不沉底、不贴顶；带副文案的行保持上标题下次级。
    CGFloat labelY = iPadRow ? (sub.length ? y + 4.0 : y + (rowH - 22.0) / 2.0)
                             : y + (sub.length ? 6.0 : (rowH - 20.0) / 2.0);
    UILabel *lb = [[UILabel alloc] initWithFrame:CGRectMake(14 + colX, labelY, labelW, iPadRow ? 22.0 : 20)];
    lb.text = title;
    lb.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    lb.textColor = CalenorTheme.labelColor;
    lb.shadowColor = [UIColor colorWithWhite:1.0 alpha:0.45];
    lb.shadowOffset = CGSizeMake(0, 0.5);
    [card addSubview:lb];
    if (sub.length) {
        UILabel *sl = [[UILabel alloc] initWithFrame:CGRectMake(14 + colX, iPadRow ? y + 28.0 : y + 26, labelW, 14)];
        sl.text = sub;
        sl.font = [UIFont systemFontOfSize:12];
        sl.textColor = CalenorTheme.tertiaryLabelColor;
        if (iPadRow) {
            sl.shadowColor = [UIColor colorWithWhite:1.0 alpha:0.4];
            sl.shadowOffset = CGSizeMake(0, 0.5);
        }
        [card addSubview:sl];
    }
    CGFloat rowRight = colX + (landscapeSplit ? colW : w);
    sw.center = CGPointMake(rowRight - 20.0 - controlWidth / 2.0, y + rowH / 2.0);
    sw.onTintColor = [[CalenorTheme shared] accentColor];
    sw.on = on;
    if (action) objc_setAssociatedObject(sw, &kCalenorControlActionKey, NSStringFromSelector(action), OBJC_ASSOCIATION_COPY_NONATOMIC);
    [sw addTarget:self action:action forControlEvents:UIControlEventValueChanged];
    [sw addTarget:self action:@selector(yx_switchSfx:) forControlEvents:UIControlEventValueChanged];
    [card addSubview:sw];
    if (iPadRow) {
        UIView *divider = [[UIView alloc] initWithFrame:CGRectMake(14.0, y + rowH - 0.5, w - 28.0, 0.5)];
        divider.backgroundColor = CalenorTheme.hairlineColor;
        [card addSubview:divider];
    }
    return sw;
}

- (void)yx_switchSfx:(UISwitch *)sw { CalenorPanelPerfActivityBegin(); [CalenorUISfx play:(sw.isOn ? CalenorSfxOn : CalenorSfxOff)]; }

- (UISlider *)sliderRowIn:(UIView *)card y:(CGFloat)y title:(NSString *)title
                 valueText:(NSString *)vt min:(float)minV max:(float)maxV value:(float)v action:(SEL)action {
    CGFloat w = card.bounds.size.width;
    UILabel *lb = [[UILabel alloc] initWithFrame:CGRectMake(14, y, w - 100, 20)];
    lb.text = title;
    lb.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    lb.textColor = CalenorTheme.labelColor;
    lb.shadowColor = [UIColor colorWithWhite:1.0 alpha:0.45]; // v3 同 switchRow：暗底可读
    lb.shadowOffset = CGSizeMake(0, 0.5);
    [card addSubview:lb];
    UILabel *val = [[UILabel alloc] initWithFrame:CGRectMake(w - 14 - 64, y, 64, 20)];
    val.text = vt;
    val.textAlignment = NSTextAlignmentRight;
    val.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightMedium];
    val.textColor = CalenorTheme.secondaryLabelColor;
    val.tag = 0x6301;
    [card addSubview:val];
    UISlider *sl = [[UISlider alloc] initWithFrame:CGRectMake(14, y + 24, w - 28, 28)];
    sl.minimumValue = minV;
    sl.maximumValue = maxV;
    sl.value = v;
    sl.minimumTrackTintColor = [[CalenorTheme shared] accentColor];
    if (action) objc_setAssociatedObject(sl, &kCalenorControlActionKey, NSStringFromSelector(action), OBJC_ASSOCIATION_COPY_NONATOMIC);
    [sl addTarget:self action:action forControlEvents:UIControlEventValueChanged];
    [sl addTarget:self action:@selector(sliderTouchEnded:)
        forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside];
    [card addSubview:sl];
    return sl;
}

// 滑杆松手统一出口：滑动过程中各 changed 只写配置，松手才应用到真实 HUD/粒子，避免高频重建。
- (void)sliderTouchEnded:(UISlider *)sl {
    switch (sl.tag) {
        // v1.9.0：0x6501（FPS 大小）/0x6503（刷新率）滑杆已删；0x6504/0x6505/0x6506 实时生效
        case 0x6601: // 粒子密度
        case 0x6603: // 粒子大小
        case 0x6604: // 飘落速度
        case 0x6605: // 柔光强度
            [[CalenorVisualFXCenter shared] reloadSnowAppearance]; break;
        case 0x6A20: // 选中轮廓边框百分比：松手落盘并通知核心模块
            [[CalenorConfig shared] saveNow];
            CalenorSelectionOutlineNotifyConfigChanged();
            break;
        case 0x6610: // 遮罩深度：松手统一落盘并重刷玻璃/黑胶背景
            [[CalenorConfig shared] saveNow];
            [CalenorMenuPanel reloadGlassAppearance];
            [[CalenorVinylPlayerPopup shared] reloadBackground];
            break;
        case 0x6611: // 文字/控件浓度
            [[CalenorConfig shared] saveNow];
            break;
        default: break;
    }
}

// v1.9.7 修复：滑杆数值标签全局共用 tag 0x6301，viewWithTag 永远命中卡片里第一个标签
// （症状：拖"粒子大小"，动的却是"粒子密度"那行的数字）。改为按几何就近匹配本行标签。
- (UILabel *)valueLabelForSlider:(UISlider *)sl {
    UIView *card = sl.superview;
    if (!card) return nil;
    CGFloat targetY = sl.frame.origin.y - 24.0;
    UILabel *best = nil;
    CGFloat bestD = CGFLOAT_MAX;
    for (UIView *v in card.subviews) {
        if (v.tag == 0x6301 && [v isKindOfClass:[UILabel class]]) {
            CGFloat d = ABS(v.frame.origin.y - targetY);
            if (d < bestD) { bestD = d; best = (UILabel *)v; }
        }
    }
    return best;
}

- (UIButton *)buttonRowIn:(UIView *)card y:(CGFloat)y title:(NSString *)title destructive:(BOOL)destructive secondary:(BOOL)secondary action:(SEL)action {
    CGFloat w = card.bounds.size.width;
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    b.frame = CGRectMake(12, y, w - 24, 44);
    b.layer.cornerRadius = CalenorTheme.radiusControl;
    if ([b.layer respondsToSelector:@selector(setCornerCurve:)]) b.layer.cornerCurve = kCACornerCurveContinuous;
    b.layer.masksToBounds = YES;
    b.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    if ([[CalenorTheme shared] prefersGlassSelectionHighlight]) {
        b.backgroundColor = UIColor.clearColor;
        b.layer.borderWidth = 0.0;
        [b setTitleColor:CalenorTheme.labelColor forState:UIControlStateNormal];
        [[CalenorTheme shared] applyGlassToPanel:b material:CalenorThemeMaterialSettingsBlock];
    } else if (destructive) {
        b.backgroundColor = [[CalenorTheme dangerColor] colorWithAlphaComponent:0.12];
        [b setTitleColor:[CalenorTheme dangerColor] forState:UIControlStateNormal];
    } else if (secondary) {
        b.backgroundColor = UIColor.clearColor;
        b.layer.borderWidth = 1.0;
        b.layer.borderColor = CalenorTheme.hairlineColor.CGColor;
        [b setTitleColor:CalenorTheme.secondaryLabelColor forState:UIControlStateNormal];
    } else {
        b.backgroundColor = [[CalenorTheme shared] accentSoftColor];
        [b setTitleColor:[[CalenorTheme shared] accentColor] forState:UIControlStateNormal];
    }
    [b setTitle:title forState:UIControlStateNormal];
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [b addTarget:self action:@selector(yx_buttonSfx) forControlEvents:UIControlEventTouchUpInside]; // [r6] 点按音效
    [card addSubview:b];
    return b;
}

- (void)yx_buttonSfx { CalenorPanelPerfActivityBegin(); [CalenorUISfx play:CalenorSfxClick]; }

- (UISegmentedControl *)segmentRowIn:(UIView *)card y:(CGFloat)y items:(NSArray<NSString *> *)items
                            selected:(NSInteger)selected action:(SEL)action {
    CGFloat w = card.bounds.size.width;
    UISegmentedControl *seg = [[UISegmentedControl alloc] initWithItems:items];
    seg.frame = CGRectMake(12, y, MAX(1.0, w - 24), 34);
    seg.selectedSegmentIndex = selected;
    BOOL glassSel = [[CalenorTheme shared] prefersGlassSelectionHighlight];
    if (@available(iOS 13.0, *)) {
        seg.selectedSegmentTintColor = glassSel ? [UIColor colorWithWhite:1.0 alpha:0.22] : [[CalenorTheme shared] accentColor];
    }
    if (glassSel) {
        [seg setTitleTextAttributes:@{NSForegroundColorAttributeName: CalenorTheme.labelColor} forState:UIControlStateSelected];
    }
    [seg addTarget:self action:action forControlEvents:UIControlEventValueChanged];
    [card addSubview:seg];
    return seg;
}

#pragma mark - 文案池（v1.9.10：用户精选 82 句 · 中/日/英三语 · 每次打开随机抽一句）

// R81：主页控制台文案随机优化——最近 12 条持久化避重；不放回随机直到本轮用尽，绝不连续重复。
- (NSString *)nextConsoleQuote {
    NSArray<NSString *> *pool = [self quotePool];
    if (pool.count == 0) return @"";
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    NSArray *saved = [ud arrayForKey:@"console_quote_recent12"];
    NSMutableArray<NSNumber *> *recent = [NSMutableArray array];
    for (id v in (saved ?: @[])) {
        if (![v isKindOfClass:[NSNumber class]]) continue;
        NSInteger idx = [v integerValue];
        if (idx >= 0 && idx < (NSInteger)pool.count) [recent addObject:@(idx)];
    }
    while (recent.count > 12) [recent removeObjectAtIndex:0];
    NSMutableSet<NSNumber *> *recentSet = [NSMutableSet setWithArray:recent];
    NSMutableArray<NSNumber *> *candidates = [NSMutableArray array];
    for (NSUInteger i = 0; i < pool.count; i++) {
        if (![recentSet containsObject:@(i)]) [candidates addObject:@(i)];
    }
    if (candidates.count == 0) { // 整池都轮过了：重置避重窗口重新来
        [recent removeAllObjects];
        for (NSUInteger i = 0; i < pool.count; i++) [candidates addObject:@(i)];
    }
    NSNumber *pick = candidates[arc4random_uniform((uint32_t)candidates.count)];
    [recent addObject:pick];
    while (recent.count > 12) [recent removeObjectAtIndex:0];
    [ud setObject:[recent copy] forKey:@"console_quote_recent12"];
    return pool[pick.integerValue];
}

- (NSArray<NSString *> *)quotePool {
    return @[
        // —— 中文 · 忧郁深情（56）——
        @"承诺淡如清水",
        @"抬头看同一片天空就当我们见面了",
        @"即使你留给我的只有背影 我也甘之如饴",
        @"我爱人方式贫瘠 看着你 是我唯一方式",
        @"我这颗心 对你来说也无所谓吗",
        @"我只想 一生一世一双人",
        @"我在一万颗星星中找到了你",
        @"我欲等你 何惧一两个春秋",
        @"许你一世无忧 愿你一世平安",
        @"你总说我是唯一的星 但宇宙中的星太多",
        @"我缺乏一点到此为止的勇气",
        @"于是 这一生缓慢铺陈",
        @"你我之间 只剩我执念",
        @"誓言是一场有时差的雨",
        @"时间 淡忘一切",
        @"我知这世界本如露水短暂 然而然而",
        @"下一个晴天还要多久",
        @"有一天 我不再把离别当失去",
        @"人这辈子可以天真的时候实在太短",
        @"顺顺利利^ - ^",
        @"我总是试图寻找一个可以依靠的肩膀 却忘了陪伴都是阶段性的",
        @"其实我还有很多话想说 但是我忍住了 我知道 有些话说了只会让自己更无助",
        @"我好像丢失了什么 但是又好像从未拥有过",
        @"细腻的心脏总在雨天沉寂 所以你总是在等待着雨停",
        @"今天 明天 后天 有什么区别",
        @"同一片天空 为什么好久不见",
        @"我对你有了依赖性 而你对我没了新鲜感",
        @"【地球online】☆☆☆☆☆退游了 根本没有人攻略我 一直都在攻击我",
        @"再一次听到你的名字我还是会愣几秒",
        @"抓住幸福比忍耐痛苦更需要勇气",
        @"拥有你 我从未后悔",
        @"泪水是无言的序章",
        @"眼泪是腐蚀心的硫酸",
        @"眼角的泪痣洇出水色的雨季",
        @"为你 我愿意等一个世纪的雪",
        @"你的出现是降临于世的 DAWN",
        @"我们是两片裂痕吻合的玻璃碎片",
        @"酸涩的幻想 像雨滴一样砸进我的眼睛",
        @"思念未停 你是我未寄出的第十一封信",
        @"能永远纠缠在一起吗 头发 命运 我和你",
        @"生命像忧郁的古钟 一旦生锈就发出刺耳的悲鸣",
        @"你说长痛不如短痛 我说短痛如鲠在喉 长痛细水长流",
        @"时间会让酸涩的浆果变得愈发甜腻",
        @"当第一片雪浸入我的骨髓 我才开始感受到你手心的温度",
        @"我本想等雨停后再去找你 哪知这场雨连绵不绝",
        @"幸福就像雨点 落不到每片树叶",
        @"可惜我不是你的only one",
        @"疼痛就像绵绵的梅雨 温润不过是平铺腐朽的一切前奏",
        @"他们说十指连心 我终于分清 你松开我的那一刻 痛的是哪里",
        @"我的人生是一个巨大的溃烂的伤口 需要不停掐伤口旁的肉缓解疼痛 于是我痛 哪哪都痛",
        @"名为你的一场雨 淋的我一病不起",
        @"生锈的感情又逢下雨天",
        @"为何痛苦如影随形",
        @"我的城市不常下雪 记忆却堆满冷的感觉",
        @"因为幸福总是一阵一阵的 我开始讨厌任何人对我好",
        @"隔着屏幕流泪的时候 你的城市也在下雨吗",
        // —— 日文 · 忧郁（13）——
        @"苦い涙は幸福の前奏である",
        @"時間は鎮静剤を混ぜた偽の解薬だ",
        @"愛は天の時地の利の迷信である",
        @"月明かりだけが 僕の沈黙を照らしている",
        @"桜の花びらが舞うたび 君の欠片を思い出す",
        @"終わらない雨の中で 傘を捨てた",
        @"君の声が遠ざかる 世界が少しずつ冷える",
        @"思い出は硝子の破片 拾うたび手が滲む",
        @"季節は巡るのに 僕だけが止まったまま",
        @"夜の底で 星に名前を呼んでも届かない",
        @"さよならは言わずに 花だけを残した",
        @"心の傷跡に 毎晩雨が降る",
        @"君がいた夏は 今も色褪せない夢",
        // —— 英文 · 忧郁（13）——
        @"It's like I've lost something but it's like I never had it",
        @"Tears the cause of pain",
        @"Don't leave me",
        @"Some flowers bloom only for the rain",
        @"I kept your name in a place where silence lives",
        @"We were a song that ended before the chorus",
        @"Grief is just love with nowhere to go",
        @"The stars are old light pretending to be alive",
        @"I miss the person I was before the storm",
        @"Every goodbye wears the face of someone I loved",
        @"The moon is just a scar in the night sky",
        @"I loved you in a language you never learned",
        @"Some winters happen inside a person",
    ];
}

#pragma mark - ① 首页#pragma mark - ① 首页（默认落地；做减法：状态+常用开关+验收提示）

- (UIView *)buildHomePage {
    UIScrollView *sv = [self newPageScroll];
    CGFloat w = sv.bounds.size.width;
    CGFloat y = 14.0;

    // v1.9.7：左上角 Calenor 品牌字标（衬线英文字体）。R20 P0：右上角版本芯片已删，详细版本号仅关于页一处。
    UILabel *brand = [[UILabel alloc] initWithFrame:CGRectMake(16, y + 1, 120, 22)];
    brand.font = [UIFont fontWithName:@"Didot" size:17.0]
              ?: [UIFont fontWithName:@"AvenirNext-DemiBold" size:15.0]
              ?: [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    brand.text = @"Calenor";
    brand.textColor = CalenorTheme.labelColor;
    brand.shadowColor = [UIColor colorWithWhite:1.0 alpha:0.45];
    brand.shadowOffset = CGSizeMake(0, 0.5);
    [sv addSubview:brand];
    y += 30;

    // v1.9.4 文案卡（置顶）：50 句忧郁 + 5 句欢迎入池，每次打开随机抽一句。
    // 高度按同字体同宽度实测（boundingRect）动态计算，杜绝文字穿出卡片；字号舒适不缩成蚊子腿。
    NSString *quote = [self nextConsoleQuote];
    // v1.9.7：按用户要求恢复 v1.9.5 原版文案卡（左布局 / 原字号 / 原卡片，无小题）
    CGFloat qPadX = 16.0, qPadY = 12.0;
    CGFloat qFontSz = (w >= 700.0) ? 16.0 : 14.0; // 宽屏（iPad）稍大，其余舒适档
    UIFont *qFont = [UIFont fontWithName:@"Songti SC" size:qFontSz] ?: [UIFont systemFontOfSize:qFontSz];
    CGFloat qTextW = (w - 28.0) - qPadX * 2.0; // cardIn 已左右各内缩 14
    CGRect qFit = [quote boundingRectWithSize:CGSizeMake(qTextW, CGFLOAT_MAX)
                                      options:NSStringDrawingUsesLineFragmentOrigin
                                   attributes:@{NSFontAttributeName: qFont} context:nil];
    CGFloat qTextH = MAX(20.0, ceil(qFit.size.height));
    UIView *note = [self cardIn:sv y:&y width:w height:qTextH + qPadY * 2.0];
    UILabel *nt = [[UILabel alloc] initWithFrame:CGRectMake(qPadX, qPadY, qTextW, qTextH)];
    nt.numberOfLines = 0;
    nt.font = qFont;
    nt.textColor = CalenorTheme.secondaryLabelColor;
    nt.text = quote;
    [note addSubview:nt];

    // R123：恢复原版手机布局：状态芯片 3 枚横排、常用开关 2×2 网格。
    CalenorConfig *cfg = [CalenorConfig shared];
    BOOL fpsOn = [CalenorFPSHUDManager shared].isEnabled;
    BOOL cpsOn = [CalenorCPSHUDManager shared].isEnabled;
    NSArray<NSString *> *chipNames = @[@"悬浮球", @"FPS", @"CPS"];
    NSArray<NSNumber *> *chipOn = @[@(YES), @(fpsOn), @(cpsOn)];
    CGFloat gap = 8.0;
    CGFloat chipW = MAX(1.0, (w - 28.0 - gap * 2.0) / 3.0);
    for (NSInteger i = 0; i < 3; i++) {
        CGRect chipFrame = CGRectMake(14.0 + i * (chipW + gap), y, chipW, 44.0);
        UIView *c = [[UIView alloc] initWithFrame:chipFrame];
        c.layer.cornerRadius = CalenorTheme.radiusControl;
        if ([c.layer respondsToSelector:@selector(setCornerCurve:)]) c.layer.cornerCurve = kCACornerCurveContinuous;
        c.layer.masksToBounds = YES;
        // U-2：状态芯片与其它设置区块同步——玻璃磨砂底 + 高光轮廓描边（走设置块材质路径）。
        [CalenorTheme applySettingsBlockStyle:c];
        [sv addSubview:c];
        UIView *dot = [[UIView alloc] initWithFrame:CGRectMake(12, (44 - 7) / 2.0, 7, 7)];
        dot.layer.cornerRadius = 3.5;
        dot.backgroundColor = chipOn[(NSUInteger)i].boolValue
            ? [UIColor colorWithRed:0.20 green:0.72 blue:0.42 alpha:1.0]
            : [UIColor colorWithWhite:0.08 alpha:0.25];
        [c addSubview:dot];
        UILabel *lb = [[UILabel alloc] initWithFrame:CGRectMake(25, (44 - 16) / 2.0, MAX(1.0, chipW - 37), 16)];
        lb.text = [NSString stringWithFormat:@"%@ · %@", chipNames[(NSUInteger)i],
                   chipOn[(NSUInteger)i].boolValue ? @"开" : @"关"];
        lb.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
        lb.textColor = CalenorTheme.secondaryLabelColor;
        lb.adjustsFontSizeToFitWidth = YES;
        [c addSubview:lb];
    }
    y += 54.0;

    // 常用快捷开关：恢复 2×2 网格。
    [self sectionTitle:@"常用开关" in:sv y:&y width:w];
    NSArray<NSString *> *qkTitles = @[@"帧率显示", @"CPS 显示", @"背景玻璃", @"全屏飘雪"];
    NSArray<NSNumber *> *qkOn = @[@(fpsOn), @(cpsOn),
                                  @([CalenorTheme shared].glassEnabled),
                                  @(cfg.fxSnowOn)];
    CGFloat qkGap = 8.0;
    CGFloat qkW = MAX(1.0, (w - 28.0 - qkGap) / 2.0);
    for (NSInteger i = 0; i < 4; i++) {
        CGRect cellFrame = CGRectMake(14.0 + (i % 2) * (qkW + qkGap), y + (i / 2) * (48.0 + qkGap), qkW, 48.0);
        UIView *cell = [[UIView alloc] initWithFrame:cellFrame];
        cell.layer.cornerRadius = CalenorTheme.radiusControl;
        if ([cell.layer respondsToSelector:@selector(setCornerCurve:)]) cell.layer.cornerCurve = kCACornerCurveContinuous;
        cell.layer.masksToBounds = YES;
        // U-2：常用开关格子与其它设置区块同步——玻璃磨砂底 + 一圈高光轮廓描边。
        [CalenorTheme applySettingsBlockStyle:cell];
        [sv addSubview:cell];
        UILabel *lb = [[UILabel alloc] initWithFrame:CGRectMake(12, (48 - 20) / 2.0, MAX(1.0, qkW - 70), 20)];
        lb.text = qkTitles[(NSUInteger)i];
        lb.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightMedium];
        lb.textColor = CalenorTheme.labelColor;
        lb.lineBreakMode = NSLineBreakByTruncatingTail;
        [cell addSubview:lb];
        UISwitch *sw = [[UISwitch alloc] init];
        sw.center = CGPointMake(qkW - 12 - 25.5, 24);
        sw.transform = CGAffineTransformMakeScale(0.82, 0.82);
        sw.onTintColor = [[CalenorTheme shared] accentColor];
        sw.on = qkOn[(NSUInteger)i].boolValue;
        sw.tag = 0x6400 + i;
        [sw addTarget:self action:@selector(homeQuickToggled:) forControlEvents:UIControlEventValueChanged];
        [sw addTarget:self action:@selector(yx_switchSfx:) forControlEvents:UIControlEventValueChanged];
        [cell addSubview:sw];
    }
    y += (2.0 * (48.0 + qkGap) + 4.0);

    sv.contentSize = CGSizeMake(w, y + 20);
    return sv;
}

- (void)homeQuickToggled:(UISwitch *)sw {
    NSInteger kind = sw.tag - 0x6400;
    switch (kind) {
        case 0: [[CalenorFPSHUDManager shared] setEnabled:sw.isOn]; break;
        case 1: [[CalenorCPSHUDManager shared] setEnabled:sw.isOn]; break;
        case 2: {
            // v1.8.0 统一「毛玻璃」开关：面板 + 灵动岛 + 折射玻璃联动，固定质感不可调
            if (sw.isOn) [self exitPerfModeIfNeededForGlass];
            [CalenorTheme shared].glassEnabled = sw.isOn;
            [CalenorMenuPanel reloadGlassAppearance];
            [[CalenorIslandHUD shared] reloadAppearance];
            [[CalenorVinylPlayerPopup shared] reloadGlassAppearance];
            [self refreshMusicWorkbenchR10];
            // R25 修②：首页快捷开关这条路径原来根本不调 refreshWrapScrim，
            // 只有「视觉美化」页的 frostedGlassToggled: 才调 → 首页拨开关时遮罩不刷新，
            // 玻璃开/关都残留上一状态的 α0.94 遮罩（面板玻璃被盖住、只剩顶部一条）。
            [self refreshWrapScrim];
            [self syncFromConfig];
            break;
        }
        case 3: [[CalenorVisualFXCenter shared] setSnowEnabled:sw.isOn]; break;
        default: break;
    }
}

#pragma mark - ② 辅助功能（v1.9.0 重排：显示 / CPS 检测浮标 / 触控悬浮控件 / HUD 位置 / 悬浮球 / 高级）

- (UIView *)buildAssistPage {
    UIScrollView *sv = [self newPageScroll];
    CGFloat w = sv.bounds.size.width;
    CGFloat y = 14.0;
    CalenorConfig *cfg = [CalenorConfig shared];
    // R27 追加2：搬过来的方块选中轮廓区块原本用视觉美化页的 r10Beauty（= r10ConsoleLandscape）做 iPad 横屏分支，
    // 这里补一个同口径局部变量，保证几何与搬迁前逐像素一致。
    BOOL r10Beauty = [self r10ConsoleLandscape];

    // U-9①：辅助页搜索栏——按功能名关键字过滤分区；空关键字时整页展开。
    UITextField *assistSearch = [[UITextField alloc] initWithFrame:CGRectMake(14, y, w - 28, 40)];
    assistSearch.tag = 0x7199;
    assistSearch.placeholder = @"搜索功能…";
    assistSearch.font = [UIFont systemFontOfSize:14];
    assistSearch.textColor = CalenorTheme.labelColor;
    assistSearch.textAlignment = NSTextAlignmentCenter;
    assistSearch.layer.cornerRadius = CalenorTheme.radiusControl;
    if ([assistSearch.layer respondsToSelector:@selector(setCornerCurve:)]) assistSearch.layer.cornerCurve = kCACornerCurveContinuous;
    // 与其它设置区块同一套玻璃质感（含描边 / 高光），不再单独铺浅白实心底。
    [CalenorTheme applySettingsBlockStyle:assistSearch];
    // 左侧小图标（放大镜）；占位为纯中文，无英文标签。
    UIView *searchLv = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 30, 40)];
    UIImageView *searchIv = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"magnifyingglass"]];
    searchIv.contentMode = UIViewContentModeScaleAspectFit;
    searchIv.tintColor = CalenorTheme.secondaryLabelColor;
    searchIv.frame = CGRectMake(10, 11, 18, 18);
    [searchLv addSubview:searchIv];
    assistSearch.leftView = searchLv;
    assistSearch.leftViewMode = UITextFieldViewModeAlways;
    assistSearch.returnKeyType = UIReturnKeyDone;
    assistSearch.autocorrectionType = UITextAutocorrectionTypeNo;
    assistSearch.text = _assistFilterText ?: @"";
    [assistSearch addTarget:self action:@selector(assistSearchChanged:) forControlEvents:UIControlEventEditingChanged];
    [sv addSubview:assistSearch];
    y += 54.0;

    [self sectionTitle:@"显示" in:sv y:&y width:w];
    [self assistTagSection:sv keywords:@"帧率 FPS CPS 纯白 显示 屏幕"];
    CGFloat assistRowH = ([UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad) ? 52.0 : 48.0;
    BOOL r10AssistLayout = [self r10ConsoleLandscape];
    // R164：CPS 显示 + CPS 纯白 + CPS 检测浮标合并为一个区块（浮标参数紧跟在 CPS 开关下面）。
    // R167：浮标区最后一行“恢复浮标默认”按钮底在 probeY+168+44；旧高度少算约 40pt，导致按钮溢出卡片、
    // 与下一分区“隐身显形”粘在一起。这里按最后控件底部 + 18pt 余量重算。
    CGFloat mergedCardH = (assistRowH + 8.0) * 3.0 + 6.0 + 168.0 + 44.0 + 18.0;
    UIView *c1 = [self cardIn:sv y:&y width:w height:mergedCardH];
    c1.tag = 0x7101;
    [self switchRowIn:c1 y:8 title:@"帧率显示 FPS" subtitle:nil on:[CalenorFPSHUDManager shared].isEnabled
               action:@selector(fpsToggled:)];
    [self switchRowIn:c1 y:assistRowH + 8.0 title:@"CPS 显示" subtitle:nil on:[CalenorCPSHUDManager shared].isEnabled
               action:@selector(cpsToggled:)];
    [self switchRowIn:c1 y:2.0 * (assistRowH + 8.0) title:@"CPS 纯白模式" subtitle:@"关闭为炫彩变色（原默认）"
                     on:(cfg.cpsColorMode == 1) action:@selector(cpsColorToggled:)];
    CGFloat probeY = 3.0 * (assistRowH + 8.0) + 6.0;
    [self switchRowIn:c1 y:probeY title:@"浮标检测" subtitle:@"开启后主 CPS 数字按浮标区域统计"
                     on:[cfg boolForKey:@"cps_probe_on" default:YES] action:@selector(cpsProbeToggled:)];
    CGFloat pa = [cfg floatForKey:@"cps_probe_alpha" default:0.85];
    if (pa < 0.0 || pa > 1.0) pa = 0.85;
    UISlider *paSlider = [self sliderRowIn:c1 y:probeY + 52.0 title:@"浮标不透明度"
        valueText:(pa <= 0.001 ? @"隐形" : [NSString stringWithFormat:@"%.0f%%", pa * 100])
              min:0.0 max:1.0 value:pa action:@selector(probeAlphaChanged:)];
    paSlider.tag = 0x6504;
    CGFloat probeDividerY = probeY + 104.0;
    UIView *probeDivider = [[UIView alloc] initWithFrame:CGRectMake(14.0, probeDividerY, w - 28.0, 1.0)];
    probeDivider.backgroundColor = CalenorTheme.hairlineColor;
    [c1 addSubview:probeDivider];
    [self buttonRowIn:c1 y:probeY + 116.0 title:@"调整浮标位置与大小（拖动 · 双指缩放）" destructive:NO secondary:NO
               action:@selector(probeAdjustTapped)];
    [self buttonRowIn:c1 y:probeY + 168.0 title:@"恢复浮标默认" destructive:NO secondary:YES action:@selector(probeResetTapped)];

    // R165：隐身显形独立区块（放辅助功能；不再和选中轮廓/鱼钩增强挤在一起）
    y += 8.0;
    [self sectionTitle:@"隐身显形" in:sv y:&y width:w];
    [self assistTagSection:sv keywords:@"隐身 显形 框 语音 玩家 调试"];
    UIView *invisCard = [self cardIn:sv y:&y width:w height:226.0];
    invisCard.tag = 0x7104;
    [self switchRowIn:invisCard y:6 title:@"隐身显形框"
        subtitle:nil
              on:[cfg boolForKey:@"invis_esp_on" default:NO] action:@selector(invisESPToggled:)];
    CGFloat invisScale = [cfg floatForKey:@"invis_box_scale" default:1.6f];
    if (invisScale < 1.3f || invisScale > 2.3f) invisScale = 1.6f;
    UISlider *invisScaleSl = [self sliderRowIn:invisCard y:58.0 title:@"框大小"
        valueText:[NSString stringWithFormat:@"%.1f×", invisScale]
            min:1.3f max:2.3f value:(float)invisScale action:@selector(invisBoxScaleChanged:)];
    invisScaleSl.tag = 0x6D00;
    [self switchRowIn:invisCard y:116.0 title:@"隐身语音"
        subtitle:nil
              on:[cfg boolForKey:@"invis_voice_on" default:YES] action:@selector(invisVoiceToggled:)];
    [self switchRowIn:invisCard y:172.0 title:@"显形全部玩家（调试）"
        subtitle:nil
              on:[cfg boolForKey:@"invis_esp_debug_all" default:NO] action:@selector(invisDebugToggled:)];

    y += 10.0;
    [self sectionTitle:@"选中轮廓" in:sv y:&y width:w];
    [self assistTagSection:sv keywords:@"轮廓 选中 方块 线框 颜色 边框 HEX"];

    // R27 追加2：方块选中轮廓整块从「视觉美化」页搬到「辅助功能」页，放在「显示」分区之后。
    // 理由：它本质是给选中方块加高亮描边，属于可读性辅助；且「显示」分区就在它上面，语义连贯。
    // 整块搬迁：控件、配置键、落盘逻辑、通知链一条不少，只是换页；视觉美化页不留任何残影/空白占位。
    // —— 方块选中轮廓（R20 P0 起源；R27 追加2 已整块从「视觉美化」页搬到本「辅助功能」页；GLES program 级旁路）——
    UIView *g5 = [self cardIn:sv y:&y width:w height:r10Beauty ? 212.0 : 204.0]; // R164：加 2D/3D 模式开关
    g5.tag = 0x7101;
    [self switchRowIn:g5 y:8 title:@"选中轮廓" subtitle:nil
                   on:[cfg boolForKey:@"outline_enabled" default:YES]
               action:@selector(outlineEnabledToggled:)];
    [self switchRowIn:g5 y:52.0 title:@"3D 透视框（关=2D 可见棱）" subtitle:nil
                   on:[cfg boolForKey:@"outline_display_3d" default:[cfg boolForKey:@"outline_mode_3d" default:NO]]
               action:@selector(outline3DToggled:)];

    NSArray<NSString *> *outlineHexes = @[@"3CE6E6", @"57E6D8", @"B79CFF", @"FFFFFF", @"1A1A1A"];
    NSInteger outlineIdx = [cfg integerForKey:@"outline_color_index" default:0];
    UILabel *obLb = [[UILabel alloc] initWithFrame:CGRectMake(14, r10Beauty ? 108.0 : 102.0, 120, 20)];
    obLb.text = @"轮廓颜色";
    obLb.font = [UIFont systemFontOfSize:14.5 weight:UIFontWeightMedium];
    obLb.textColor = CalenorTheme.labelColor;
    [g5 addSubview:obLb];
    CGFloat oDotD = 26.0, oGap = 12.0;
    CGFloat oDotX = g5.bounds.size.width - 14.0 - (oDotD * outlineHexes.count + oGap * (outlineHexes.count - 1));
    for (NSUInteger i = 0; i < outlineHexes.count; i++) {
        UIButton *dot = [UIButton buttonWithType:UIButtonTypeCustom];
        dot.frame = CGRectMake(oDotX + i * (oDotD + oGap), r10Beauty ? 106.0 : 100.0, oDotD, oDotD);
        dot.layer.cornerRadius = oDotD / 2.0;
        dot.backgroundColor = CalenorColorFromHex(outlineHexes[i]);
        BOOL oSel = (outlineIdx == (NSInteger)i);
        BOOL oGlass = [[CalenorTheme shared] prefersGlassSelectionHighlight];
        // 五颗轮廓色块统一描边色；白色块在玻璃模式下用深色外圈保证选中圈可见。
        BOOL isWhiteSwatch = [outlineHexes[i].uppercaseString isEqualToString:@"FFFFFF"];
        dot.layer.borderWidth = oSel ? (oGlass ? 2.5 : 2.0) : (oGlass ? 1.0 : 0.5);
        if (oGlass) {
            if (isWhiteSwatch) dot.layer.borderColor = [UIColor colorWithWhite:0.0 alpha:(oSel ? 0.65 : 0.25)].CGColor;
            else dot.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:(oSel ? 0.95 : 0.45)].CGColor;
        } else {
            dot.layer.borderColor = (oSel ? [[CalenorTheme shared] accentColor].CGColor
                                         : [UIColor colorWithWhite:0.08 alpha:0.15].CGColor);
        }
        dot.accessibilityLabel = [NSString stringWithFormat:@"轮廓颜色 %@", outlineHexes[i]];
        dot.accessibilityTraits = oSel ? (UIAccessibilityTraitButton | UIAccessibilityTraitSelected) : UIAccessibilityTraitButton;
        dot.tag = 0x6A00 + (NSInteger)i;
        [dot addTarget:self action:@selector(outlineColorTapped:) forControlEvents:UIControlEventTouchUpInside];
        [g5 addSubview:dot];
    }
    UITextField *hexField = [[UITextField alloc] initWithFrame:CGRectMake(14, r10Beauty ? 146.0 : 138.0, g5.bounds.size.width - 28, 30)];
    hexField.tag = 0x6A10;
    hexField.placeholder = @"自定义 HEX（6 位 RGB）";
    hexField.font = [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightRegular];
    hexField.textColor = CalenorTheme.labelColor;
    hexField.attributedPlaceholder = [[NSAttributedString alloc] initWithString:@"自定义 HEX（6 位 RGB）"
        attributes:@{NSForegroundColorAttributeName: CalenorTheme.tertiaryLabelColor}];
    hexField.borderStyle = UITextBorderStyleNone;
    hexField.backgroundColor = UIColor.clearColor;
    hexField.layer.cornerRadius = 10.0;
    hexField.layer.masksToBounds = YES;
    hexField.leftView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 10, 30)];
    hexField.leftViewMode = UITextFieldViewModeAlways;
    if ([[CalenorTheme shared] glassEnabled]) {
        // 与快速发言/其他输入框一致的液态玻璃，不再用系统白底圆角框
        [[CalenorTheme shared] applyGlassToPanel:hexField material:CalenorThemeMaterialSettingsBlock];
    } else {
        hexField.backgroundColor = [UIColor colorWithWhite:1 alpha:0.25];
    }
    hexField.autocapitalizationType = UITextAutocapitalizationTypeAllCharacters;
    hexField.keyboardType = UIKeyboardTypeASCIICapable;
    NSString *curHex = [cfg objectForKey:@"outline_color_hex" default:@"3CE6E6"];
    if ([curHex isKindOfClass:[NSString class]] && [curHex.uppercaseString isEqualToString:@"E8FBF9"]) curHex = @"3CE6E6";
    hexField.text = ([curHex isKindOfClass:[NSString class]] && curHex.length == 6) ? [curHex uppercaseString] : @"3CE6E6";
    [hexField addTarget:self action:@selector(outlineHexDidEnd:)
        forControlEvents:UIControlEventEditingDidEnd | UIControlEventEditingDidEndOnExit];
    [g5 addSubview:hexField];


    // U-8③：轮廓状态（只读）诊断卡整块删除——状态/路由/片元签名/绘制次数等只读长文本不再展示；
    // 上方 g5 保留启用开关、颜色、HEX 与边框粗细调节，链路通知不变。

    // ===== R34 鱼钩增强：总开关/半径、碰撞箱、追踪吸附拆成三张清晰独立卡片 =====
    [self sectionTitle:@"鱼钩增强" in:sv y:&y width:w];
    [self assistTagSection:sv keywords:@"鱼钩 钩子 判定 半径 碰撞箱 吸附 增强 追踪"];

    // 1) 总开关 + 判定半径
    UIView *hookMasterCard = [self cardIn:sv y:&y width:w height:124.0];
    hookMasterCard.tag = 0x7101;
    CGFloat hmW = hookMasterCard.bounds.size.width;
    UILabel *hMasterTitle = [[UILabel alloc] initWithFrame:CGRectMake(14, 13, hmW - 120, 20)];
    hMasterTitle.text = @"启用鱼钩增强";
    hMasterTitle.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    hMasterTitle.textColor = CalenorTheme.labelColor;
    [hookMasterCard addSubview:hMasterTitle];
    UISwitch *p3Master = [[UISwitch alloc] init];
    p3Master.tag = 0x6F20;
    p3Master.onTintColor = [[CalenorTheme shared] accentColor];
    p3Master.on = FHEnabled();
    p3Master.center = CGPointMake(hmW - 14.0 - 25.5, 23.0);
    [p3Master addTarget:self action:@selector(fhMasterToggled:) forControlEvents:UIControlEventValueChanged];
    [p3Master addTarget:self action:@selector(yx_switchSfx:) forControlEvents:UIControlEventValueChanged];
    [hookMasterCard addSubview:p3Master];
    UIView *hmDivider = [[UIView alloc] initWithFrame:CGRectMake(14, 50, hmW - 28, 0.5)];
    hmDivider.backgroundColor = CalenorTheme.hairlineColor;
    [hookMasterCard addSubview:hmDivider];
    UILabel *p3Title = [[UILabel alloc] initWithFrame:CGRectMake(14, 62, hmW - 180.0, 20)];
    p3Title.text = @"判定半径";
    p3Title.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    p3Title.textColor = CalenorTheme.labelColor;
    [hookMasterCard addSubview:p3Title];
    UILabel *p3Value = [[UILabel alloc] initWithFrame:CGRectMake(hmW - 14.0 - 166.0, 62, 166.0, 20)];
    p3Value.tag = 0x6F11;
    p3Value.textAlignment = NSTextAlignmentRight;
    p3Value.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightMedium];
    p3Value.textColor = CalenorTheme.secondaryLabelColor;
    [hookMasterCard addSubview:p3Value];
    UIStepper *p3Stepper = [[UIStepper alloc] initWithFrame:CGRectMake(14, 86, 110, 30)];
    p3Stepper.tag = 0x6F10;
    p3Stepper.minimumValue = 0.0;
    p3Stepper.maximumValue = FH_MAX_RANGE;
    p3Stepper.stepValue = 0.1;
    p3Stepper.continuous = YES;
    p3Stepper.value = FHP3Radius();
    [p3Stepper addTarget:self action:@selector(p3RadiusChanged:) forControlEvents:UIControlEventValueChanged];
    [hookMasterCard addSubview:p3Stepper];

    // 2) 碰撞箱增强（独立卡片）
    UIView *f0BoxCard = [self cardIn:sv y:&y width:w height:182.0];
    f0BoxCard.tag = 0x7101;
    CGFloat fbW = f0BoxCard.bounds.size.width;
    UILabel *f0BoxTitle = [[UILabel alloc] initWithFrame:CGRectMake(14, 13, fbW - 120, 20)];
    f0BoxTitle.text = @"碰撞箱增强";
    f0BoxTitle.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    f0BoxTitle.textColor = CalenorTheme.labelColor;
    [f0BoxCard addSubview:f0BoxTitle];
    UISwitch *f0BoxSw = [[UISwitch alloc] init];
    f0BoxSw.tag = 0x6F23;
    f0BoxSw.onTintColor = [[CalenorTheme shared] accentColor];
    f0BoxSw.on = FHF0BoxEnabled();
    f0BoxSw.center = CGPointMake(fbW - 14.0 - 25.5, 23.0);
    [f0BoxSw addTarget:self action:@selector(fhF0BoxToggled:) forControlEvents:UIControlEventValueChanged];
    [f0BoxSw addTarget:self action:@selector(yx_switchSfx:) forControlEvents:UIControlEventValueChanged];
    [f0BoxCard addSubview:f0BoxSw];
    UIView *fbDivider = [[UIView alloc] initWithFrame:CGRectMake(14, 50, fbW - 28, 0.5)];
    fbDivider.backgroundColor = CalenorTheme.hairlineColor;
    [f0BoxCard addSubview:fbDivider];
    UISlider *f0WSl = [self sliderRowIn:f0BoxCard y:56.0 title:@"宽度（X/Z）"
                             valueText:[NSString stringWithFormat:@"%.1f", FHGetF0BoxW()]
                             min:FH_F0_W_MIN max:FH_F0_W_MAX value:FHGetF0BoxW()
                             action:@selector(fhF0WChanged:)];
    f0WSl.tag = 0x6F21;
    UISlider *f0HSl = [self sliderRowIn:f0BoxCard y:116.0 title:@"高度（Y）"
                             valueText:[NSString stringWithFormat:@"%.1f", FHGetF0BoxH()]
                             min:FH_F0_H_MIN max:FH_F0_H_MAX value:FHGetF0BoxH()
                             action:@selector(fhF0HChanged:)];
    f0HSl.tag = 0x6F22;

    // 3) 追踪吸附（独立卡片）
    UIView *homingCard = [self cardIn:sv y:&y width:w height:58.0];
    homingCard.tag = 0x7101;
    CGFloat hcW = homingCard.bounds.size.width;
    UILabel *homingTitle = [[UILabel alloc] initWithFrame:CGRectMake(14, 18, hcW - 120, 20)];
    homingTitle.text = @"追踪吸附";
    homingTitle.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    homingTitle.textColor = CalenorTheme.labelColor;
    [homingCard addSubview:homingTitle];
    UISwitch *homingSw = [[UISwitch alloc] init];
    homingSw.tag = 0x6F24;
    homingSw.onTintColor = [[CalenorTheme shared] accentColor];
    homingSw.on = FHHomingEnabled();
    homingSw.center = CGPointMake(hcW - 14.0 - 25.5, 28.0);
    [homingSw addTarget:self action:@selector(fhHomingToggled:) forControlEvents:UIControlEventValueChanged];
    [homingSw addTarget:self action:@selector(yx_switchSfx:) forControlEvents:UIControlEventValueChanged];
    [homingCard addSubview:homingSw];
    [self p3RefreshRadiusLabel:homingCard];
    UIView *ftCard=[self cardIn:sv y:&y width:w height:170];
    ftCard.tag=0x7101;
    for(int i=0;i<2;i++) {
        float v=FHTuneValue(i);
        UISlider *slider=[self sliderRowIn:ftCard y:4+i*60 title:i?@"追踪力度":@"每步上限"
            valueText:[NSString stringWithFormat:@"%.2f",v] min:i?.15:.25 max:i?1:5 value:v action:@selector(fhTune121:)];
        slider.tag=0x6F30+i;
    }
    UIButton *report=[UIButton buttonWithType:UIButtonTypeSystem];
    report.frame=CGRectMake(10,122,MAX(44,ftCard.bounds.size.width-20),44);
    [report setTitle:@"查看本次判定" forState:UIControlStateNormal];
    [report addTarget:self action:@selector(fhRead121:) forControlEvents:UIControlEventTouchUpInside];
    [ftCard addSubview:report];

    // ===== R31 快捷发言 =====
    [self sectionTitle:@"快捷发言" in:sv y:&y width:w];
    [self assistTagSection:sv keywords:@"快捷 发言 聊天 消息 输入"];
    QuickChatPanel *qcPanel = [QuickChatPanel sectionView];
    UIView *qcCard = [self cardIn:sv y:&y width:w height:274.0]; // 固定 4 行容量，列表内部滚动，避免动态增删裁切
    qcCard.tag = 0x7101;
    qcPanel.translatesAutoresizingMaskIntoConstraints = NO;
    [qcCard addSubview:qcPanel];
    [NSLayoutConstraint activateConstraints:@[
        [qcPanel.leadingAnchor constraintEqualToAnchor:qcCard.leadingAnchor constant:14],
        [qcPanel.trailingAnchor constraintEqualToAnchor:qcCard.trailingAnchor constant:-14],
        [qcPanel.topAnchor constraintEqualToAnchor:qcCard.topAnchor constant:4],
        [qcPanel.bottomAnchor constraintEqualToAnchor:qcCard.bottomAnchor constant:-4],
    ]];

    // U-8①：鱼钩日志（只读）整块删除——路径/探针汇总/200 行尾部 + 刷新按钮均不再展示；
    // 核心写日志链路（FHLog）保留在 hook 层，本控制台不挂任何日志只读视图。

    // R115：连点器（CPS 0~28，0=只长按不点击）
    [self sectionTitle:@"连点器" in:sv y:&y width:w];
    [self assistTagSection:sv keywords:@"连点器 自动点击 虚拟按钮 CPS 抖动"];
    NSArray<NSDictionary *> *acList = [[CalenorAutoClicker shared] buttonSummaries];
    NSInteger acN = (NSInteger)acList.count;
    CGFloat acRowH = 132.0;
    UIView *acCard = [self cardIn:sv y:&y width:w height:(152.0 + acN * acRowH)];
    acCard.tag = 0x7101;
    UISwitch *acMaster = [self switchRowIn:acCard y:8 title:@"启用连点器" subtitle:nil
                                        on:[[CalenorAutoClicker shared] masterEnabled] action:@selector(acMasterToggled:)];
    acMaster.onTintColor = [[CalenorTheme shared] accentColor];
    [self buttonRowIn:acCard y:56 title:(acN >= 10 ? @"添加连点按钮（已达 10 个上限）" : @"添加连点按钮")
           destructive:NO secondary:NO action:@selector(acAddTapped)];
    [self switchRowIn:acCard y:104 title:@"打开背包/设置时隐藏按钮"
                   subtitle:nil on:[[CalenorAutoClicker shared] temporarilyHidden] action:@selector(acTempHideToggled:)];
    CGFloat acY = 152.0;
    for (NSInteger i = 0; i < acN; i++) {
        NSDictionary *d = acList[i];
        NSInteger cps = [d[@"cps"] integerValue];
        CGFloat jit = [d[@"jitter"] floatValue];
        UILabel *nm = [[UILabel alloc] initWithFrame:CGRectMake(14, acY, 120, 18)];
        nm.text = [NSString stringWithFormat:@"按钮 %ld", (long)(i + 1)];
        nm.font = [UIFont systemFontOfSize:14.5 weight:UIFontWeightMedium];
        nm.textColor = CalenorTheme.labelColor;
        [acCard addSubview:nm];
        UIButton *eb = [UIButton buttonWithType:UIButtonTypeCustom];
        eb.frame = CGRectMake(acCard.bounds.size.width - 152.0, acY - 3.0, 68.0, 26.0);
        eb.tag = 0x6900 + i;
        eb.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
        [eb setTitle:@"编辑" forState:UIControlStateNormal];
        eb.backgroundColor = [[CalenorTheme shared] accentSoftColor];
        [eb setTitleColor:[[CalenorTheme shared] accentColor] forState:UIControlStateNormal];
        eb.layer.cornerRadius = 8.0;
        if ([eb.layer respondsToSelector:@selector(setCornerCurve:)]) eb.layer.cornerCurve = kCACornerCurveContinuous;
        [eb addTarget:self action:@selector(acEditTapped:) forControlEvents:UIControlEventTouchUpInside];
        [acCard addSubview:eb];
        UIButton *db = [UIButton buttonWithType:UIButtonTypeCustom];
        db.frame = CGRectMake(acCard.bounds.size.width - 78.0, acY - 3.0, 68.0, 26.0);
        db.tag = 0x6900 + i;
        db.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
        [db setTitle:@"删除" forState:UIControlStateNormal];
        db.backgroundColor = [[CalenorTheme dangerColor] colorWithAlphaComponent:0.12];
        [db setTitleColor:[CalenorTheme dangerColor] forState:UIControlStateNormal];
        db.layer.cornerRadius = 8.0;
        if ([db.layer respondsToSelector:@selector(setCornerCurve:)]) db.layer.cornerCurve = kCACornerCurveContinuous;
        [db addTarget:self action:@selector(acDeleteTapped:) forControlEvents:UIControlEventTouchUpInside];
        [acCard addSubview:db];
        UILabel *t1 = [[UILabel alloc] initWithFrame:CGRectMake(14, acY + 28.0, acCard.bounds.size.width - 90.0, 18)];
        t1.text = @"点击速度";
        t1.font = [UIFont systemFontOfSize:13.5];
        t1.textColor = CalenorTheme.secondaryLabelColor;
        [acCard addSubview:t1];
        UILabel *v1 = [[UILabel alloc] initWithFrame:CGRectMake(acCard.bounds.size.width - 78.0, acY + 28.0, 64.0, 18)];
        v1.tag = 0x6B00 + i;
        v1.text = [NSString stringWithFormat:@"%ld CPS", (long)cps];
        v1.textAlignment = NSTextAlignmentRight;
        v1.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightMedium];
        v1.textColor = CalenorTheme.secondaryLabelColor;
        [acCard addSubview:v1];
        UISlider *s1 = [[UISlider alloc] initWithFrame:CGRectMake(14, acY + 48.0, acCard.bounds.size.width - 28.0, 28.0)];
        s1.tag = 0x6700 + i;
        s1.minimumValue = 0.0; s1.maximumValue = 28.0; s1.value = (float)cps; // R115：最低 0
        [s1 addTarget:self action:@selector(acCpsChanged:) forControlEvents:UIControlEventValueChanged];
        [acCard addSubview:s1];
        UILabel *t2 = [[UILabel alloc] initWithFrame:CGRectMake(14, acY + 80.0, acCard.bounds.size.width - 90.0, 18)];
        t2.text = @"节奏抖动";
        t2.font = [UIFont systemFontOfSize:13.5];
        t2.textColor = CalenorTheme.secondaryLabelColor;
        [acCard addSubview:t2];
        UILabel *v2 = [[UILabel alloc] initWithFrame:CGRectMake(acCard.bounds.size.width - 78.0, acY + 80.0, 64.0, 18)];
        v2.tag = 0x6C00 + i;
        v2.text = (jit <= 0.5) ? @"关闭" : [NSString stringWithFormat:@"±%.0f%%", jit];
        v2.textAlignment = NSTextAlignmentRight;
        v2.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightMedium];
        v2.textColor = CalenorTheme.secondaryLabelColor;
        [acCard addSubview:v2];
        UISlider *s2 = [[UISlider alloc] initWithFrame:CGRectMake(14, acY + 100.0, acCard.bounds.size.width - 28.0, 28.0)];
        s2.tag = 0x6800 + i;
        s2.minimumValue = 0.0; s2.maximumValue = 15.0; s2.value = (float)jit;
        [s2 addTarget:self action:@selector(acJitterChanged:) forControlEvents:UIControlEventValueChanged];
        [acCard addSubview:s2];
        acY += acRowH;
    }

    [self sectionTitle:@"HUD 大小与位置" in:sv y:&y width:w];
    [self assistTagSection:sv keywords:@"HUD 位置 拖动 缩放 编辑 悬浮"];
    // v1.9.0 断触修复：HUD 平时整窗穿透不挡游戏触摸；拖动/缩放改在编辑模式进行（下方按钮进入）
    UIView *c2 = [self cardIn:sv y:&y width:w height:r10AssistLayout ? 120.0 : (44 + 44 + 16)];
    c2.tag = 0x7101;
    [self buttonRowIn:c2 y:r10AssistLayout ? 12.0 : 8 title:@"进入 HUD 编辑模式（拖动 · 双指缩放）" destructive:NO secondary:NO
               action:@selector(hudAdjustTapped)];
    [self buttonRowIn:c2 y:r10AssistLayout ? 64.0 : 56 title:@"恢复 HUD 默认位置" destructive:NO secondary:YES action:@selector(resetHUDPosition)];

    // v1.9.0：原「一次性实验」替换为【隐藏悬浮球】——开启立即隐藏，大退游戏重启后自动恢复
    [self sectionTitle:@"悬浮球" in:sv y:&y width:w];
    [self assistTagSection:sv keywords:@"悬浮球 隐藏 小球"];
    UIView *c3 = [self cardIn:sv y:&y width:w height:60];
    c3.tag = 0x7101;
    [self switchRowIn:c3 y:6 title:@"隐藏悬浮球" subtitle:@"开启后立刻隐藏，大退游戏重启后恢复"
                     on:[[CalenorConfig shared] boolForKey:@"fb_hidden" default:NO] action:@selector(hideBallToggled:)];
    [self sectionTitle:@"高级" in:sv y:&y width:w];
    [self assistTagSection:sv keywords:@"性能 模式 音效 动画 高级 开关"];
    // v1.9.0：FPS 刷新频率滑杆与触控诊断按钮移除；FPS 固定 1Hz 稳定显示
    BOOL r10Assist = [self r10ConsoleLandscape];
    UIView *c4 = [self cardIn:sv y:&y width:w height:r10Assist ? 248.0 : (60 + 60 + 60)];
    c4.tag = 0x7101;
    [self switchRowIn:c4 y:8 title:@"性能模式（游戏优先）" subtitle:@"停飘雪 · 暂停歌词渲染 · 灵动岛静态 · 关转场"
                     on:cfg.perfMode action:@selector(perfToggled:)];
    // r6：界面音效总开关（默认开；性能模式自动静音）
    [self switchRowIn:c4 y:68 title:@"界面音效" subtitle:@"面板开合 · 开关拨动 · 选项点按 · 翻页"
                     on:[cfg boolForKey:@"ui_sfx_on" default:YES] action:@selector(uiSfxToggled:)];
    // r6：性能运行日志（纯性能数据：帧率/掉帧/主线程卡顿/内存；默认关，开启期间每10秒写一行）
    [self switchRowIn:c4 y:128 title:@"性能运行日志" subtitle:@"纯性能开销数据 · Documents/yx_perf.log"
                     on:[CalenorPerfLog isEnabled] action:@selector(perfLogToggled:)];
    if (r10Assist) {
        UISwitch *musicAnimationSwitch = [self switchRowIn:c4 y:188 title:@"音乐动画"
            subtitle:@"页面淡入横滑 · 窗口淡入；性能模式自动关闭"
                on:[CalenorTheme shared].musicAnimationsEnabled action:@selector(musicAnimationToggled:)];
        musicAnimationSwitch.enabled = !cfg.perfMode;
    }
    // r6：插件内直接查看日志（免翻沙盒）：浮层展示最近 24KB，支持刷新/清空
    [self sectionTitle:@"性能日志" in:sv y:&y width:w];
    [self assistTagSection:sv keywords:@"性能 日志 帧率 掉帧 卡顿 内存 记录"];
    UIView *c5 = [self cardIn:sv y:&y width:w height:52];
    c5.tag = 0x7101;
    [self buttonRowIn:c5 y:6 title:@"查看性能日志" destructive:NO secondary:NO action:@selector(perfLogViewTapped)];

    // R32 B：崩溃取证——插件内直接读最近一次崩溃记录（信号 + backtrace），免翻沙盒；另附 preopen 标记。
    [self sectionTitle:@"崩溃取证" in:sv y:&y width:w];
    [self assistTagSection:sv keywords:@"崩溃 闪退 信号 backtrace 栈 preopen 设置 打不开"];
    UIView *c6 = [self cardIn:sv y:&y width:w height:52];
    c6.tag = 0x7101;
    [self buttonRowIn:c6 y:6 title:@"查看崩溃日志（闪退记录）" destructive:NO secondary:NO action:@selector(crashLogViewTapped)];
    UIView *c7 = [self cardIn:sv y:&y width:w height:52];
    c7.tag = 0x7101;
    [self buttonRowIn:c7 y:6 title:@"查看设置页打开标记（preopen）" destructive:NO secondary:YES action:@selector(preopenLogViewTapped)];

    // R32 面板性能自采集：滚动/点击/切页自动采 1s 窗口，这里只读 Top10 账本落盘文本。
    UIView *c8 = [self cardIn:sv y:&y width:w height:52];
    c8.tag = 0x7101;
    [self buttonRowIn:c8 y:6 title:@"查看面板性能（Top10 耗时）" destructive:NO secondary:NO action:@selector(panelPerfViewTapped)];

    [self applyAssistFilter:sv];
    return sv;
}

#pragma mark - r6 性能日志查看浮层（打开读一次 + 手动刷新，零轮询）

- (void)perfLogViewTapped {
    // 已有浮层：仅重新加载并显示（不重复建窗）
    UIWindow *existing = objc_getAssociatedObject([CalenorConsoleUI class], "yx_perf_log_window");
    if (existing) {
        void (^reload)() = objc_getAssociatedObject(existing, "yx_perf_reload");
        if (reload) reload();
        existing.hidden = NO;
        return;
    }
    // 浮层窗：Alert+150（高于一切插件窗），不 makeKey（不抢游戏焦点），关闭仅隐藏复用。
    UIWindowScene *scene = CalenorActiveWindowScene();
    if (!scene) { [CalenorToastView showToast:@"当前无法弹出浮层" isError:YES]; return; }
    UIWindow *win = [[UIWindow alloc] initWithWindowScene:scene];
    win.windowLevel = UIWindowLevelAlert + 150.0;
    win.frame = CalenorScreenBounds(win);
    win.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
    win.rootViewController = [UIViewController new];
    win.rootViewController.view.backgroundColor = [UIColor clearColor];
    win.userInteractionEnabled = YES;

    UIView *panel = [[UIView alloc] initWithFrame:CGRectMake(16, 60, win.frame.size.width - 32, win.frame.size.height - 120)];
    panel.backgroundColor = [UIColor colorWithWhite:0.10 alpha:0.96];
    panel.layer.cornerRadius = 14;
    panel.layer.masksToBounds = YES;
    [win.rootViewController.view addSubview:panel];

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(16, 12, panel.bounds.size.width - 32, 20)];
    title.text = @"性能日志（最近 24KB · 10 秒一行）";
    title.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    title.textColor = CalenorTheme.labelColor;
    [panel addSubview:title];

    UITextView *tv = [[UITextView alloc] initWithFrame:CGRectMake(12, 40, panel.bounds.size.width - 24, panel.bounds.size.height - 40 - 54)];
    tv.editable = NO;
    tv.font = [UIFont fontWithName:@"Menlo" size:10.5] ?: [UIFont monospacedSystemFontOfSize:10.5 weight:UIFontWeightRegular];
    tv.textColor = [UIColor colorWithWhite:0.92 alpha:1.0];
    tv.backgroundColor = [UIColor colorWithWhite:0 alpha:0.25];
    tv.layer.cornerRadius = 8;
    tv.layer.masksToBounds = YES;
    tv.autocorrectionType = UITextAutocorrectionTypeNo;
    [panel addSubview:tv];

    UIView *bar = [[UIView alloc] initWithFrame:CGRectMake(12, panel.bounds.size.height - 46, panel.bounds.size.width - 24, 38)];
    [panel addSubview:bar];
    __weak UITextView *wtv = tv;
    CGFloat bw = (bar.bounds.size.width - 16) / 3.0;
    void (^loadLog)() = ^{
        // 尾读：只取最近 24KB，超长日志不拖主线程
        NSString *path = [CalenorPerfLog logFilePath];
        NSFileManager *fm = [NSFileManager defaultManager];
        NSDictionary *attr = [fm attributesOfItemAtPath:path error:NULL];
        if (!attr) { wtv.text = @"（暂无日志：先打开上方「性能运行日志」开关，游戏中跑 10 秒以上）"; return; }
        unsigned long long size = [attr fileSize];
        NSFileHandle *fh = [NSFileHandle fileHandleForReadingAtPath:path];
        if (!fh) { wtv.text = @"（日志读取失败）"; return; }
        unsigned long long tail = MIN((unsigned long long)24 * 1024, size);
        [fh seekToFileOffset:size - tail];
        NSData *d = [fh readDataToEndOfFile];
        [fh closeFile];
        NSString *s = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] ?: @"";
        if (tail < size) s = [NSString stringWithFormat:@"…（前面还有 %llu KB 未显示）\n%@", (unsigned long long)((size - tail) / 1024), s];
        wtv.text = s;
    };
    loadLog();
    NSArray *defs = @[ @[@"刷新", @"refresh"], @[@"清空日志", @"clear"], @[@"关闭", @"close"] ];
    for (NSUInteger i = 0; i < defs.count; i++) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
        b.frame = CGRectMake(4 + i * (bw + 4), 2, bw, 34);
        b.layer.cornerRadius = 9;
        BOOL danger = [defs[i][0] isEqualToString:@"清空日志"];
        b.backgroundColor = danger ? [[CalenorTheme dangerColor] colorWithAlphaComponent:0.16] : [[CalenorTheme shared] accentSoftColor];
        [b setTitleColor:danger ? [CalenorTheme dangerColor] : [[CalenorTheme shared] accentColor] forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
        [b setTitle:defs[i][0] forState:UIControlStateNormal];
        if ([defs[i][1] isEqualToString:@"refresh"]) {
            [b addTarget:self action:@selector(yx_perfLogRefresh) forControlEvents:UIControlEventTouchUpInside];
        } else if ([defs[i][1] isEqualToString:@"clear"]) {
            [b addTarget:self action:@selector(yx_perfLogClear) forControlEvents:UIControlEventTouchUpInside];
        } else {
            [b addTarget:self action:@selector(yx_perfLogClose) forControlEvents:UIControlEventTouchUpInside];
        }
        [b addTarget:self action:@selector(yx_buttonSfx) forControlEvents:UIControlEventTouchUpInside];
        [bar addSubview:b];
    }
    objc_setAssociatedObject(win, "yx_perf_reload", loadLog, OBJC_ASSOCIATION_COPY_NONATOMIC);
    [win setHidden:NO]; // 不 makeKey：不抢游戏键盘/焦点
    // 记住窗口引用，关闭时隐藏（窗口保留复用，同面板策略）
    objc_setAssociatedObject([CalenorConsoleUI class], "yx_perf_log_window", win, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

- (void)yx_perfLogRefresh {
    UIWindow *win = objc_getAssociatedObject([CalenorConsoleUI class], "yx_perf_log_window");
    void (^reload)() = objc_getAssociatedObject(win, "yx_perf_reload");
    if (reload) reload();
}

- (void)yx_perfLogClear {
    NSString *path = [CalenorPerfLog logFilePath];
    [CalenorPerfLog resetLogFileHandle]; // r12：先复位常驻写句柄，再删文件
    [[NSFileManager defaultManager] removeItemAtPath:path error:NULL];
    [CalenorToastView showToast:@"性能日志已清空" isError:NO];
    [self yx_perfLogRefresh];
}

- (void)yx_perfLogClose {
    UIWindow *win = objc_getAssociatedObject([CalenorConsoleUI class], "yx_perf_log_window");
    win.hidden = YES; // 隐藏复用，不销毁（面板同款策略）
}

// R32 B：崩溃日志 / preopen 标记浮层（复用同一窗，刷新块可换）。
- (void)openLogWindowWithTitle:(NSString *)title reload:(NSString *(^)(void))reload {
    UIWindowScene *scene = CalenorActiveWindowScene();
    if (!scene) { [CalenorToastView showToast:@"当前无法弹出浮层" isError:YES]; return; }
    UIWindow *win = [[UIWindow alloc] initWithWindowScene:scene];
    win.windowLevel = UIWindowLevelAlert + 150.0;
    win.frame = CalenorScreenBounds(win);
    win.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
    win.rootViewController = [UIViewController new];
    win.rootViewController.view.backgroundColor = [UIColor clearColor];
    win.userInteractionEnabled = YES;

    UIView *panel = [[UIView alloc] initWithFrame:CGRectMake(16, 60, win.frame.size.width - 32, win.frame.size.height - 120)];
    panel.backgroundColor = [UIColor colorWithWhite:0.10 alpha:0.96];
    panel.layer.cornerRadius = 14;
    panel.layer.masksToBounds = YES;
    [win.rootViewController.view addSubview:panel];

    UILabel *titleLabel = [[UILabel alloc] initWithFrame:CGRectMake(16, 12, panel.bounds.size.width - 32, 20)];
    titleLabel.text = title;
    titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    titleLabel.textColor = CalenorTheme.labelColor;
    [panel addSubview:titleLabel];

    UITextView *tv = [[UITextView alloc] initWithFrame:CGRectMake(12, 40, panel.bounds.size.width - 24, panel.bounds.size.height - 40 - 54)];
    tv.editable = NO;
    tv.font = [UIFont fontWithName:@"Menlo" size:10.5] ?: [UIFont monospacedSystemFontOfSize:10.5 weight:UIFontWeightRegular];
    tv.textColor = [UIColor colorWithWhite:0.92 alpha:1.0];
    tv.backgroundColor = [UIColor colorWithWhite:0 alpha:0.25];
    tv.layer.cornerRadius = 8;
    tv.layer.masksToBounds = YES;
    tv.autocorrectionType = UITextAutocorrectionTypeNo;
    [panel addSubview:tv];

    __weak UITextView *wtv = tv;
    void (^load)() = ^{
        NSString *s = reload ? reload() : @"";
        wtv.text = s.length ? s : @"（暂无记录）";
    };
    load();

    UIView *bar = [[UIView alloc] initWithFrame:CGRectMake(12, panel.bounds.size.height - 46, panel.bounds.size.width - 24, 38)];
    [panel addSubview:bar];
    CGFloat bw = (bar.bounds.size.width - 8) / 2.0;
    UIButton *refresh = [UIButton buttonWithType:UIButtonTypeCustom];
    refresh.frame = CGRectMake(0, 2, bw, 34);
    refresh.layer.cornerRadius = 9;
    refresh.backgroundColor = [[CalenorTheme shared] accentSoftColor];
    [refresh setTitleColor:[[CalenorTheme shared] accentColor] forState:UIControlStateNormal];
    refresh.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    [refresh setTitle:@"刷新" forState:UIControlStateNormal];
    [refresh addTarget:self action:@selector(crashLogRefresh) forControlEvents:UIControlEventTouchUpInside];
    [bar addSubview:refresh];
    UIButton *close = [UIButton buttonWithType:UIButtonTypeCustom];
    close.frame = CGRectMake(bw + 8, 2, bw, 34);
    close.layer.cornerRadius = 9;
    close.backgroundColor = [[CalenorTheme shared] accentSoftColor];
    [close setTitleColor:[[CalenorTheme shared] accentColor] forState:UIControlStateNormal];
    close.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    [close setTitle:@"关闭" forState:UIControlStateNormal];
    [close addTarget:self action:@selector(crashLogClose) forControlEvents:UIControlEventTouchUpInside];
    [bar addSubview:close];

    objc_setAssociatedObject(win, "calenor_log_reload", load, OBJC_ASSOCIATION_COPY_NONATOMIC);
    objc_setAssociatedObject([CalenorConsoleUI class], "calenor_log_window", win, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [win setHidden:NO];
}

- (void)crashLogViewTapped {
    [self openLogWindowWithTitle:@"崩溃日志（最近一次闪退 · 信号 + backtrace）" reload:^NSString * {
        NSString *s = CalenorCrashDumpLatestText();
        return s.length ? s : @"（暂无崩溃记录：若刚闪退，重开游戏后再打开本页查看）";
    }];
}

- (void)preopenLogViewTapped {
    [self openLogWindowWithTitle:@"设置页打开标记（preopen · 时间戳 + 对象指针）" reload:^NSString * {
        NSString *path = [[CalenorConfig logsDirectory] stringByAppendingPathComponent:@"calenor_preopen.txt"];
        NSData *d = [NSData dataWithContentsOfFile:path];
        NSString *s = d.length ? [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] : nil;
        return s.length ? s : @"（暂无 preopen 标记：设置页尚未被成功打开过）";
    }];
}

- (void)crashLogRefresh {
    UIWindow *win = objc_getAssociatedObject([CalenorConsoleUI class], "calenor_log_window");
    void (^reload)() = objc_getAssociatedObject(win, "calenor_log_reload");
    if (reload) reload();
}

- (void)crashLogClose {
    UIWindow *win = objc_getAssociatedObject([CalenorConsoleUI class], "calenor_log_window");
    win.hidden = YES;
}

#pragma mark - R32 面板性能 Top10 浮层（打开读一次 + 手动刷新，零轮询）

- (void)panelPerfViewTapped {
    UIWindow *existing = objc_getAssociatedObject([CalenorConsoleUI class], "calenor_panel_perf_window");
    if (existing) {
        void (^reload)() = objc_getAssociatedObject(existing, "calenor_panel_perf_reload");
        if (reload) reload();
        existing.hidden = NO;
        return;
    }
    UIWindowScene *scene = CalenorActiveWindowScene();
    if (!scene) { [CalenorToastView showToast:@"当前无法弹出浮层" isError:YES]; return; }
    UIWindow *win = [[UIWindow alloc] initWithWindowScene:scene];
    win.windowLevel = UIWindowLevelAlert + 150.0;
    win.frame = CalenorScreenBounds(win);
    win.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
    win.rootViewController = [UIViewController new];
    win.rootViewController.view.backgroundColor = [UIColor clearColor];
    win.userInteractionEnabled = YES;

    UIView *panel = [[UIView alloc] initWithFrame:CGRectMake(16, 60, win.frame.size.width - 32, win.frame.size.height - 120)];
    panel.backgroundColor = [UIColor colorWithWhite:0.10 alpha:0.96];
    panel.layer.cornerRadius = 14;
    panel.layer.masksToBounds = YES;
    [win.rootViewController.view addSubview:panel];

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(16, 12, panel.bounds.size.width - 32, 20)];
    title.text = @"面板性能 · 停顿间隙 + 事件流水（常开环形采样）";
    title.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    title.textColor = CalenorTheme.labelColor;
    [panel addSubview:title];

    // PanelPerf4：记录开关（默认开，落 config panel_perf_record_on）
    UISwitch *recSwitch = [[UISwitch alloc] initWithFrame:CGRectMake(16, 36, 51, 31)];
    recSwitch.on = [CalenorPerfLog panelPerfRecordOn];
    [recSwitch addTarget:self action:@selector(panelPerfRecordChanged:) forControlEvents:UIControlEventValueChanged];
    [panel addSubview:recSwitch];

    UILabel *recLabel = [[UILabel alloc] initWithFrame:CGRectMake(76, 40, 150, 22)];
    recLabel.text = @"记录打点";
    recLabel.font = [UIFont systemFontOfSize:13];
    recLabel.textColor = CalenorTheme.labelColor;
    [panel addSubview:recLabel];

    UIButton *mark = [UIButton buttonWithType:UIButtonTypeCustom];
    mark.frame = CGRectMake(panel.bounds.size.width - 176, 36, 160, 31);
    mark.backgroundColor = [[CalenorTheme shared] accentSoftColor];
    [mark setTitleColor:[[CalenorTheme shared] accentColor] forState:UIControlStateNormal];
    mark.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    [mark setTitle:@"标记最近卡顿" forState:UIControlStateNormal];
    [mark addTarget:self action:@selector(panelPerfMarkTapped) forControlEvents:UIControlEventTouchUpInside];
    [mark addTarget:self action:@selector(yx_buttonSfx) forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:mark];

    UITextView *tv = [[UITextView alloc] initWithFrame:CGRectMake(12, 74, panel.bounds.size.width - 24, panel.bounds.size.height - 74 - 54)];
    tv.editable = NO;
    tv.font = [UIFont fontWithName:@"Menlo" size:10.5] ?: [UIFont monospacedSystemFontOfSize:10.5 weight:UIFontWeightRegular];
    tv.textColor = [UIColor colorWithWhite:0.92 alpha:1.0];
    tv.backgroundColor = [UIColor colorWithWhite:0 alpha:0.25];
    tv.layer.cornerRadius = 8;
    tv.layer.masksToBounds = YES;
    tv.autocorrectionType = UITextAutocorrectionTypeNo;
    [panel addSubview:tv];

    UIView *bar = [[UIView alloc] initWithFrame:CGRectMake(12, panel.bounds.size.height - 46, panel.bounds.size.width - 24, 38)];
    [panel addSubview:bar];
    __weak UITextView *wtv = tv;
    void (^loadReport)() = ^{
        wtv.text = [CalenorPerfLog panelPerfReportText];
    };
    void (^loadHealth)() = ^{
        wtv.text = [[[CalenorPerfLog panelPerfReportText]
            stringByAppendingString:[CalenorPerfLog panelPerfHealthReport]]
            stringByAppendingString:[CalenorNemApi failureReportText]]; // R32C：接口失败取证（漫游等接口报错可自查）
    };
    loadReport();

    CGFloat fourthW = (bar.bounds.size.width - 12) / 4.0;
    UIButton *refresh = [UIButton buttonWithType:UIButtonTypeCustom];
    refresh.frame = CGRectMake(4, 2, fourthW, 34);
    refresh.backgroundColor = [[CalenorTheme shared] accentSoftColor];
    [refresh setTitleColor:[[CalenorTheme shared] accentColor] forState:UIControlStateNormal];
    refresh.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    [refresh setTitle:@"刷新" forState:UIControlStateNormal];
    [refresh addTarget:self action:@selector(panelPerfRefresh) forControlEvents:UIControlEventTouchUpInside];
    [refresh addTarget:self action:@selector(yx_buttonSfx) forControlEvents:UIControlEventTouchUpInside];
    [bar addSubview:refresh];

    UIButton *health = [UIButton buttonWithType:UIButtonTypeCustom];
    health.frame = CGRectMake(4 + fourthW + 4, 2, fourthW, 34);
    health.backgroundColor = [[CalenorTheme shared] accentSoftColor];
    [health setTitleColor:[[CalenorTheme shared] accentColor] forState:UIControlStateNormal];
    health.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    [health setTitle:@"全量体检" forState:UIControlStateNormal];
    [health addTarget:self action:@selector(panelPerfHealthTapped) forControlEvents:UIControlEventTouchUpInside];
    [health addTarget:self action:@selector(yx_buttonSfx) forControlEvents:UIControlEventTouchUpInside];
    [bar addSubview:health];

    UIButton *clear = [UIButton buttonWithType:UIButtonTypeCustom];
    clear.frame = CGRectMake(4 + 2 * (fourthW + 4), 2, fourthW, 34);
    clear.backgroundColor = [[CalenorTheme shared] accentSoftColor];
    [clear setTitleColor:CalenorTheme.dangerColor forState:UIControlStateNormal];
    clear.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    [clear setTitle:@"清空记录" forState:UIControlStateNormal];
    [clear addTarget:self action:@selector(panelPerfClearTapped) forControlEvents:UIControlEventTouchUpInside];
    [clear addTarget:self action:@selector(yx_buttonSfx) forControlEvents:UIControlEventTouchUpInside];
    [bar addSubview:clear];

    UIButton *close = [UIButton buttonWithType:UIButtonTypeCustom];
    close.frame = CGRectMake(4 + 3 * (fourthW + 4), 2, fourthW, 34);
    close.backgroundColor = [[CalenorTheme shared] accentSoftColor];
    [close setTitleColor:[[CalenorTheme shared] accentColor] forState:UIControlStateNormal];
    close.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    [close setTitle:@"关闭" forState:UIControlStateNormal];
    [close addTarget:self action:@selector(panelPerfClose) forControlEvents:UIControlEventTouchUpInside];
    [close addTarget:self action:@selector(yx_buttonSfx) forControlEvents:UIControlEventTouchUpInside];
    [bar addSubview:close];

    objc_setAssociatedObject(win, "calenor_panel_perf_reload", loadReport, OBJC_ASSOCIATION_COPY_NONATOMIC);
    objc_setAssociatedObject(win, "calenor_panel_perf_health", loadHealth, OBJC_ASSOCIATION_COPY_NONATOMIC);
    [win setHidden:NO];
    objc_setAssociatedObject([CalenorConsoleUI class], "calenor_panel_perf_window", win, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

- (void)panelPerfRefresh {
    UIWindow *win = objc_getAssociatedObject([CalenorConsoleUI class], "calenor_panel_perf_window");
    void (^reload)() = objc_getAssociatedObject(win, "calenor_panel_perf_reload");
    if (reload) reload();
}

- (void)panelPerfHealthTapped {
    UIWindow *win = objc_getAssociatedObject([CalenorConsoleUI class], "calenor_panel_perf_window");
    void (^loadHealth)() = objc_getAssociatedObject(win, "calenor_panel_perf_health");
    if (loadHealth) loadHealth();
}

- (void)panelPerfClose {
    UIWindow *win = objc_getAssociatedObject([CalenorConsoleUI class], "calenor_panel_perf_window");
    win.hidden = YES;
}

- (void)panelPerfRecordChanged:(UISwitch *)sw {
    [CalenorPerfLog setPanelPerfRecordOn:sw.isOn];
}

- (void)panelPerfMarkTapped {
    [CalenorPerfLog panelPerfMarkRecentStall];
    UIWindow *win = objc_getAssociatedObject([CalenorConsoleUI class], "calenor_panel_perf_window");
    void (^reload)() = objc_getAssociatedObject(win, "calenor_panel_perf_reload");
    if (reload) reload();
    [CalenorToastView showToast:@"已标记最近 3 秒卡顿段" isError:NO];
}

- (void)panelPerfClearTapped {
    UIWindow *win = objc_getAssociatedObject([CalenorConsoleUI class], "calenor_panel_perf_window");
    UIViewController *presenter = win.rootViewController;
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"清空面板诊断记录？"
                                                                message:@"将清掉内存环形缓冲、账本/直方图/死停记录，并删除 CalenorLogs 下相关落盘文件；记录开关保留。"
                                                         preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"确认清空" style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction *a) {
        [CalenorPerfLog clearAllRecords];
        [CalenorNemApi clearFailureLog]; // R32C：接口失败取证一并清空（含落盘文件）
        void (^reload)() = objc_getAssociatedObject(win, "calenor_panel_perf_reload");
        if (reload) reload();
        [CalenorToastView showToast:@"诊断记录已清空" isError:NO];
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    if (presenter) [presenter presentViewController:ac animated:YES completion:nil];
}

- (void)logHUDVisibility:(NSString *)kind switch:(UISwitch *)sw editWindow:(UIWindow *)window enabled:(BOOL)enabled {
    UIView *hit = [sw hitTest:CGPointMake(CGRectGetMidX(sw.bounds), CGRectGetMidY(sw.bounds)) withEvent:nil];
    NSLog(@"[CalenorHUD-Diag] %@ enabled=%@ switchFrame=%@ hit=%@ window=%@ hidden=%@ alpha=%.2f level=%.1f frame=%@ interaction=%@",
          kind, @(enabled), NSStringFromCGRect(sw.frame), NSStringFromClass(hit.class),
          NSStringFromClass(window.class), @(window.hidden), window.alpha, window.windowLevel,
          NSStringFromCGRect(window.frame), @(window.userInteractionEnabled));
}

#pragma mark - 连点器（R115 恢复 + CPS 最低 0）

- (void)acAddTapped { [[CalenorAutoClicker shared] addButtonAndEnterEditMode]; }
- (void)acMasterToggled:(UISwitch *)sw {
    [[CalenorAutoClicker shared] setMasterEnabled:sw.isOn];
    // 开关自身状态已变，不需要整页重建（旧实现会重建 QuickChat/连点器整张辅助页并丢滚动位置）。
}
- (void)acTempHideToggled:(UISwitch *)sw {
    [[CalenorAutoClicker shared] setTemporarilyHidden:sw.isOn];
}
- (void)acEditTapped:(UIButton *)b {
    [[CalenorAutoClicker shared] editButtonAtIndex:(b.tag - 0x6900)];
}
- (void)acDeleteTapped:(UIButton *)b {
    [[CalenorAutoClicker shared] removeButtonAtIndex:(b.tag - 0x6900)];
    CGFloat keepY = 0.0;
    if ([_currentPage isKindOfClass:[UIScrollView class]]) keepY = ((UIScrollView *)_currentPage).contentOffset.y;
    [self rebuildCurrentPageAnimated:NO];
    if ([_currentPage isKindOfClass:[UIScrollView class]]) {
        UIScrollView *sv = (UIScrollView *)_currentPage;
        CGFloat maxY = MAX(0.0, sv.contentSize.height - sv.bounds.size.height);
        sv.contentOffset = CGPointMake(0.0, MIN(keepY, maxY));
    }
}
- (void)acCpsChanged:(UISlider *)sl {
    NSInteger idx = sl.tag - 0x6700;
    NSInteger cps = (NSInteger)llround(sl.value);
    [[CalenorAutoClicker shared] updateCpsAtIndex:idx cps:cps];
    UILabel *val = (UILabel *)[sl.superview viewWithTag:(0x6B00 + idx)];
    if ([val isKindOfClass:[UILabel class]]) val.text = [NSString stringWithFormat:@"%ld CPS", (long)cps];
}
- (void)acJitterChanged:(UISlider *)sl {
    NSInteger idx = sl.tag - 0x6800;
    CGFloat pct = sl.value;
    [[CalenorAutoClicker shared] updateJitterAtIndex:idx jitterPercent:pct];
    UILabel *val = (UILabel *)[sl.superview viewWithTag:(0x6C00 + idx)];
    if ([val isKindOfClass:[UILabel class]])
        val.text = (pct <= 0.5) ? @"关闭" : [NSString stringWithFormat:@"±%.0f%%", pct];
}

- (void)fpsToggled:(UISwitch *)sw {
    [[CalenorFPSHUDManager shared] setEnabled:sw.isOn];
    [self logHUDVisibility:@"FPS" switch:sw editWindow:[CalenorFPSHUDManager shared].editSessionWindow enabled:sw.isOn];
}
- (void)cpsToggled:(UISwitch *)sw {
    [[CalenorCPSHUDManager shared] setEnabled:sw.isOn];
    [self logHUDVisibility:@"CPS" switch:sw editWindow:[CalenorCPSHUDManager shared].editSessionWindow enabled:sw.isOn];
}
- (void)cpsColorToggled:(UISwitch *)sw {
    [CalenorConfig shared].cpsColorMode = sw.isOn ? 1 : 0;
    [[CalenorCPSHUDManager shared] refreshFromConfig];
}
// v1.8.0 检测浮标
- (void)cpsProbeToggled:(UISwitch *)sw {
    [[CalenorConfig shared] setBool:sw.isOn forKey:@"cps_probe_on"];
    [[CalenorCPSHUDManager shared] refreshProbesFromConfig];
    [[CalenorCPSHUDManager shared] refreshFromConfig];
}
- (void)probeAlphaChanged:(UISlider *)sl {
    [[CalenorConfig shared] setFloat:sl.value forKey:@"cps_probe_alpha"];
    UILabel *val = (UILabel *)[self valueLabelForSlider:sl];
    val.text = (sl.value <= 0.001) ? @"隐形" : [NSString stringWithFormat:@"%.0f%%", sl.value * 100];
    [[CalenorCPSHUDManager shared] refreshProbesFromConfig];
}
#pragma mark - R162 真 3D 体积雾（视觉）

- (void)fogVolToggled:(UISwitch *)sw {
    [[CalenorConfig shared] setBool:sw.isOn forKey:@"fog_vol_on"];
    [[CalenorConfig shared] saveNow];
    CalenorVolumeFogReload();
    [CalenorUISfx play:(sw.isOn ? CalenorSfxOn : CalenorSfxOff)];
}
- (void)fogVolQualityChanged:(UISegmentedControl *)seg {
    NSInteger s = seg.selectedSegmentIndex;
    if (s < 0 || s > 2) s = 1;
    [[CalenorConfig shared] setInteger:s forKey:@"fog_vol_quality"];
    [[CalenorConfig shared] saveNow];
    CalenorVolumeFogReload();
    [CalenorUISfx play:CalenorSfxClick];
}

#pragma mark - R161 击杀特效（视觉）

- (void)killFXToggled:(UISwitch *)sw {
    [[CalenorConfig shared] setBool:sw.isOn forKey:@"killfx_on"];
    [[CalenorConfig shared] saveNow];
    CalenorKillFXRefreshConfig();
    [CalenorUISfx play:(sw.isOn ? CalenorSfxOn : CalenorSfxOff)];
}
- (void)killFXStyleChanged:(UISegmentedControl *)seg {
    NSInteger s = seg.selectedSegmentIndex;
    if (s < 0 || s > 2) s = 2;
    [[CalenorConfig shared] setInteger:s forKey:@"killfx_style"];
    [[CalenorConfig shared] saveNow];
    CalenorKillFXRefreshConfig();
    [CalenorUISfx play:CalenorSfxClick];
}
- (void)killFXSoundToggled:(UISwitch *)sw {
    [[CalenorConfig shared] setBool:sw.isOn forKey:@"killfx_sound"];
    [[CalenorConfig shared] saveNow];
    CalenorKillFXRefreshConfig();
    [CalenorUISfx play:(sw.isOn ? CalenorSfxOn : CalenorSfxOff)];
}
- (void)refreshKillFXSwatches:(UIView *)card {
    NSString *cur = [[CalenorConfig shared] objectForKey:@"killfx_color" default:@"auto"];
    if (![cur isKindOfClass:NSString.class] || cur.length == 0) cur = @"auto";
    cur = cur.uppercaseString;
    NSArray<NSString *> *hexes = @[@"FFFFFF", @"8FE8FF", @"FFC85A", @"C18CFF", @"FF6B6B"];
    UIButton *autoBtn = (UIButton *)[card viewWithTag:0x6E00];
    if ([autoBtn isKindOfClass:UIButton.class]) {
        BOOL sel = [cur isEqualToString:@"AUTO"];
        autoBtn.layer.borderWidth = sel ? 2.0 : 0.6;
        autoBtn.layer.borderColor = (sel ? [[CalenorTheme shared] accentColor] : [UIColor colorWithWhite:0.08 alpha:0.18]).CGColor;
    }
    for (NSInteger i = 0; i < (NSInteger)hexes.count; i++) {
        UIButton *dot = (UIButton *)[card viewWithTag:0x6E01 + i];
        if (![dot isKindOfClass:UIButton.class]) continue;
        BOOL sel = [cur isEqualToString:hexes[(NSUInteger)i]];
        dot.layer.borderWidth = sel ? 2.0 : 0.5;
        dot.layer.borderColor = sel ? [[CalenorTheme shared] accentColor].CGColor : [UIColor colorWithWhite:0.08 alpha:0.15].CGColor;
    }
}
- (void)killFXColorTapped:(UIButton *)btn {
    NSArray<NSString *> *hexes = @[@"FFFFFF", @"8FE8FF", @"FFC85A", @"C18CFF", @"FF6B6B"];
    NSString *val = @"auto";
    if (btn.tag == 0x6E00) val = @"auto";
    else {
        NSInteger i = btn.tag - 0x6E01;
        if (i < 0 || i >= (NSInteger)hexes.count) return;
        val = hexes[(NSUInteger)i];
    }
    [[CalenorConfig shared] setObject:val forKey:@"killfx_color"];
    [[CalenorConfig shared] saveNow];
    CalenorKillFXRefreshConfig();
    [self refreshKillFXSwatches:btn.superview];
    [CalenorUISfx play:CalenorSfxClick];
}
- (void)killFXTestTapped {
    CalenorKillFXRefreshConfig();
    BOOL ok = CalenorKillFXTest();
    if (!ok) {
        [CalenorToastView showToast:@"进入世界后再预览击杀特效" isError:YES];
    }
}

#pragma mark - R175 攻击粒子（视觉）

- (void)particleToggled:(UISwitch *)sw {
    [[CalenorConfig shared] setBool:sw.isOn forKey:@"particle_on"];
    [[CalenorConfig shared] saveNow];
    CalenorAttackParticlesRefreshConfig();
    [CalenorUISfx play:(sw.isOn ? CalenorSfxOn : CalenorSfxOff)];
}
- (void)particleStyleChanged:(UISegmentedControl *)seg {
    NSInteger s = seg.selectedSegmentIndex;
    if (s < 0 || s > 1) s = 0;
    [[CalenorConfig shared] setInteger:s forKey:@"particle_style"];
    [[CalenorConfig shared] saveNow];
    CalenorAttackParticlesRefreshConfig();
    [CalenorUISfx play:CalenorSfxClick];
}
- (void)particleCountChanged:(UISlider *)sl {
    NSInteger c = (NSInteger)llround(sl.value);
    if (c < 20) c = 20;
    if (c > 200) c = 200;
    [[CalenorConfig shared] setInteger:c forKey:@"particle_count"];
    UILabel *val = [self valueLabelForSlider:sl];
    if ([val isKindOfClass:UILabel.class]) val.text = [NSString stringWithFormat:@"%ld", (long)c];
    CalenorAttackParticlesRefreshConfig();
}
- (void)particleSizeChanged:(UISlider *)sl {
    [[CalenorConfig shared] setFloat:sl.value forKey:@"particle_size"];
    UILabel *val = [self valueLabelForSlider:sl];
    if ([val isKindOfClass:UILabel.class]) val.text = [NSString stringWithFormat:@"%.1f×", sl.value];
    CalenorAttackParticlesRefreshConfig();
}
- (void)particleModeChanged:(UISegmentedControl *)seg {
    NSInteger s = seg.selectedSegmentIndex;
    if (s < 0 || s > 3) s = 0;
    [[CalenorConfig shared] setInteger:s forKey:@"particle_mode"];
    [[CalenorConfig shared] saveNow];
    CalenorAttackParticlesRefreshConfig();
    [CalenorUISfx play:CalenorSfxClick];
}
- (void)particleDurationChanged:(UISlider *)sl {
    [[CalenorConfig shared] setFloat:sl.value forKey:@"particle_duration"];
    UILabel *val = [self valueLabelForSlider:sl];
    if ([val isKindOfClass:UILabel.class]) val.text = [NSString stringWithFormat:@"%.1fs", sl.value];
    CalenorAttackParticlesRefreshConfig();
}
- (void)particleGlowToggled:(UISwitch *)sw {
    [[CalenorConfig shared] setBool:sw.isOn forKey:@"particle_glow"];
    [[CalenorConfig shared] saveNow];
    CalenorAttackParticlesRefreshConfig();
    [CalenorUISfx play:(sw.isOn ? CalenorSfxOn : CalenorSfxOff)];
}
- (void)particleFollowToggled:(UISwitch *)sw {
    [[CalenorConfig shared] setBool:sw.isOn forKey:@"particle_follow"];
    [[CalenorConfig shared] saveNow];
    CalenorAttackParticlesRefreshConfig();
    [CalenorUISfx play:(sw.isOn ? CalenorSfxOn : CalenorSfxOff)];
}

#pragma mark - R165 隐身显形（辅助功能）

- (void)invisESPToggled:(UISwitch *)sw {
    [[CalenorInvisESPCenter shared] setEnabled:sw.isOn];
    [CalenorUISfx play:(sw.isOn ? CalenorSfxOn : CalenorSfxOff)];
}
- (void)invisBoxScaleChanged:(UISlider *)sl {
    [[CalenorConfig shared] setFloat:sl.value forKey:@"invis_box_scale"];
    [[CalenorConfig shared] saveNow];
    UILabel *val = [self valueLabelForSlider:sl];
    if (val) val.text = [NSString stringWithFormat:@"%.1f×", sl.value];
    [[CalenorInvisESPCenter shared] reloadAppearance];
}
- (void)invisVoiceToggled:(UISwitch *)sw {
    [[CalenorConfig shared] setBool:sw.isOn forKey:@"invis_voice_on"];
    [[CalenorConfig shared] saveNow];
    [[CalenorInvisESPCenter shared] reloadAppearance];
    [CalenorUISfx play:(sw.isOn ? CalenorSfxOn : CalenorSfxOff)];
}
- (void)invisDebugToggled:(UISwitch *)sw {
    [[CalenorConfig shared] setBool:sw.isOn forKey:@"invis_esp_debug_all"];
    [[CalenorConfig shared] saveNow];
    [[CalenorInvisESPCenter shared] reloadAppearance];
    [CalenorUISfx play:(sw.isOn ? CalenorSfxOn : CalenorSfxOff)];
    if (sw.isOn) {
        NSString *report = [[CalenorInvisESPCenter shared] statusReport];
        [CalenorToastView showToast:[@"调试全显已开 " stringByAppendingString:report] isError:NO];
        NSLog(@"[CalenorESP] debug_all ON %@", report);
    }
}

- (void)motionBlurToggled:(UISwitch *)sw {
    MGSettings *settings = [MGSettings sharedSettings];
    MGBlurEngine *engine = [MGBlurEngine sharedEngine];
    BOOL on = sw.isOn;
    // L3/L4：性能模式不再禁用动态模糊/聚焦，只由渲染层降低采样数与分辨率。
    settings.masterEnabled = on;
    for (UIView *subview in sw.superview.subviews) {
        if ([subview isKindOfClass:[UISlider class]]) ((UISlider *)subview).enabled = on;
        if ([subview isKindOfClass:[UISwitch class]] && subview != sw) ((UISwitch *)subview).enabled = on;
    }
    if (on) {
        [engine start];
        [engine refresh];
    } else {
        [engine shutdown];
    }
}
- (void)motionIntensityChanged:(UISlider *)sl {
    MGSettings *settings = [MGSettings sharedSettings];
    settings.intensity = sl.value;
    UILabel *val = (UILabel *)[self valueLabelForSlider:sl];
    val.text = [NSString stringWithFormat:@"%.0f%%", sl.value * 100.0];
    [[MGBlurEngine sharedEngine] refresh];
}
- (void)motionFocusToggled:(UISwitch *)sw {
    [MGSettings sharedSettings].focusEnabled = sw.isOn;
    // 聚焦开关联动：仅外围强度/半径/过渡滑杆随开关启停；上方「动态模糊强度」滑杆归 master 开关管。
    for (UIView *subview in sw.superview.subviews) {
        if ([subview isKindOfClass:[UISlider class]] && subview.frame.origin.y >= 170.0) {
            ((UISlider *)subview).enabled = sw.isOn;
        }
    }
    [[MGBlurEngine sharedEngine] refresh];
}
- (void)motionFocusIntensityChanged:(UISlider *)sl {
    [MGSettings sharedSettings].focusIntensity = sl.value;
    UILabel *val = (UILabel *)[self valueLabelForSlider:sl];
    val.text = [NSString stringWithFormat:@"%.0f%%", sl.value * 100.0];
    [[MGBlurEngine sharedEngine] refresh];
}
- (void)motionFocusRadiusChanged:(UISlider *)sl {
    [MGSettings sharedSettings].focusRadius = sl.value;
    UILabel *val = (UILabel *)[self valueLabelForSlider:sl];
    val.text = [NSString stringWithFormat:@"%.0f%%", sl.value * 100.0];
    [[MGBlurEngine sharedEngine] refresh]; // R61：静止/测试态调清晰区半径也立即生效
}
- (void)motionFocusFeatherChanged:(UISlider *)sl {
    [MGSettings sharedSettings].focusFeather = sl.value;
    UILabel *val = (UILabel *)[self valueLabelForSlider:sl];
    val.text = [NSString stringWithFormat:@"%.0f%%", sl.value * 100.0];
    [[MGBlurEngine sharedEngine] refresh];
}
- (void)motionVisualTestTapped:(UIButton *)button {
    MGSettings *settings = [MGSettings sharedSettings];
    MGBlurEngine *engine = [MGBlurEngine sharedEngine];
    // 仅 master 开；测试不自动开 master、不改用户强度配置、不常驻（性能模式按降采样质量档运行）。
    if (!settings.masterEnabled) return;
    if ([engine.visualTestState isEqualToString:@"running"]) return;
    if (![engine runVisualTestWithDuration:3.0]) return;
    button.enabled = NO;
    [button setTitle:@"测试中…" forState:UIControlStateNormal];
    __weak UIButton *weakButton = button;
    // 一次性收尾：3 秒后恢复按钮状态，无常驻定时器轮询。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong UIButton *btn = weakButton;
        if (!btn) return;
        btn.enabled = [MGSettings sharedSettings].masterEnabled;
        [btn setTitle:@"测试拖影（3 秒）" forState:UIControlStateNormal];
    });
}
- (void)probeAdjustTapped {
    [[CalenorAutoClicker shared] setHUDEditingHidden:YES];
    [CalenorMenuPanel dismiss];
    [[CalenorCPSHUDManager shared] startProbeEditing];
    [CalenorToastView showToast:@"浮标调整：拖动移动 · 双指缩放大小 · 点「完成」结束" isError:NO];
}
- (void)probeResetTapped {
    [[CalenorCPSHUDManager shared] resetProbesToDefault];
    [[CalenorCPSHUDManager shared] refreshProbesFromConfig];
    [CalenorToastView showToast:@"浮标已恢复默认位置与大小" isError:NO];
}

// R20 P0 第六轮：HUD 编辑会话活动标志，供切页/其它退出分支兜底回收，避免连点按钮永久隐藏。
static BOOL s_hudEditActive = NO;

// 会话统一回收：路由 endSession + 两个 HUD endEditing + 连点按钮还原。任何退出分支都走这里。
- (void)endHudEditSession {
    [[CalenorAutoClicker shared] setHUDEditingHidden:NO];
    [[CalenorAutoClicker shared] recoverVisibilityIfNeeded];
    s_hudEditActive = NO;
    [[CalenorHUDRouterWindow shared] endSession];
    [[CalenorFPSHUDManager shared] endEditing];
    [[CalenorCPSHUDManager shared] endEditing];
}

// v1.9.0 视角缩放动作
- (void)hudAdjustTapped {
    [[CalenorAutoClicker shared] setHUDEditingHidden:YES];
    [CalenorMenuPanel dismiss];
    BOOL any = NO;
    if ([CalenorFPSHUDManager shared].isEnabled) { [[CalenorFPSHUDManager shared] startEditing]; any = YES; }
    if ([CalenorCPSHUDManager shared].isEnabled) { [[CalenorCPSHUDManager shared] startEditing]; any = YES; }
    if (!any) {
        [[CalenorAutoClicker shared] setHUDEditingHidden:NO];
        [CalenorToastView showToast:@"请先在上方开启 FPS 或 CPS 显示" isError:YES];
        return;
    }
    // [r6] 路由窗：按住目标 HUD 矩形拖动/双指缩放（拖离触摸点最近的 HUD）；命中范围仅限 HUD 小矩形。
    NSMutableArray<UIWindow *> *targets = [NSMutableArray array];
    if ([CalenorFPSHUDManager shared].editSessionWindow) [targets addObject:[CalenorFPSHUDManager shared].editSessionWindow];
    if ([CalenorCPSHUDManager shared].editSessionWindow) [targets addObject:[CalenorCPSHUDManager shared].editSessionWindow];
    [[CalenorHUDRouterWindow shared] beginSessionWithTargets:targets];
    s_hudEditActive = YES;
    [[CalenorHUDDoneWindow shared] presentTitle:@"完成 HUD 调整" onDone:^{
        [self endHudEditSession];
    }];
    [CalenorToastView showToast:@"屏幕任意位置拖动移动 · 双指缩放大小 · 点「完成」结束" isError:NO];
}

- (void)disableAllTapped { [CalenorMenuPanel disableAllPlugin]; }

#pragma mark - r6：修复三个"点了没反应"的幽灵开关（r4 只有入口没有实现）

// 恢复 HUD 默认位置与大小：位置置 <0（=默认布局），缩放置 1.0，立即应用。
- (void)resetHUDPosition {
    CalenorConfig *cfg = [CalenorConfig shared];
    cfg.fpsX = -1;  cfg.fpsY = -1;  cfg.fpsScale = 1.0;
    cfg.cpsX = -1;  cfg.cpsY = -1;  cfg.cpsScale = 1.0;
    [cfg saveNow];
    [[CalenorFPSHUDManager shared] applyPositionOnEnable];
    [[CalenorCPSHUDManager shared] applyPositionOnEnable];
    [[CalenorFPSHUDManager shared] refreshFromConfig];
    [[CalenorCPSHUDManager shared] refreshFromConfig];
    [[CalenorCPSHUDManager shared] resetProbesToDefault];
    [[CalenorCPSHUDManager shared] refreshProbesFromConfig];
    [CalenorToastView showToast:@"HUD 已恢复默认位置与大小" isError:NO];
}

// 隐藏悬浮球：立即隐藏并持久化（大退游戏重启后仍保持隐藏状态）。
- (void)hideBallToggled:(UISwitch *)sw {
    [[CalenorConfig shared] setBool:sw.isOn forKey:@"fb_hidden"];
    [[CalenorConfig shared] saveNow];
    if (sw.isOn) {
        [[FloatingBallWindow shared] hide];
        [CalenorToastView showToast:@"悬浮球已隐藏（重启后保持，关闭本开关即可恢复）" isError:NO];
    } else {
        [[FloatingBallWindow shared] show];
        [CalenorToastView showToast:@"悬浮球已恢复" isError:NO];
    }
}

// 性能模式（游戏优先）：写配置并即时应用——雪/毛玻璃停合成、歌词/灵动岛静态、黑胶停转。
- (void)perfToggled:(UISwitch *)sw {
    CalenorConfig *cfg = [CalenorConfig shared];
    cfg.perfMode = sw.isOn;
    [cfg saveNow];
    [[CalenorInvisESPCenter shared] applyPerfMode];
    if (sw.isOn) {
        // R131：游戏优先——插件视觉一律让路：停动态模糊/聚焦、关玻璃层、停飘雪/歌词/灵动岛动态、关动画音效。
        [[MGBlurEngine sharedEngine] shutdown];
        [[CalenorIslandHUD shared] setSuppressedByMenu:YES];
        [[CalenorVisualFXCenter shared] setGamePriority:YES];
        [[CalenorLyricMode shared] setGamePriority:YES];
    } else {
        [[CalenorIslandHUD shared] setSuppressedByMenu:NO];
        [[CalenorVisualFXCenter shared] setGamePriority:NO];
        [[CalenorLyricMode shared] setGamePriority:NO];
        if ([MGSettings sharedSettings].masterEnabled) {
            [[MGBlurEngine sharedEngine] start];
            [[MGBlurEngine sharedEngine] refresh];
        }
    }
    [self refreshMusicWorkbenchR10];
    [self syncFromConfig];
    [CalenorToastView showToast:sw.isOn ? @"性能模式已开启：仅游戏画面优先，插件特效全部让路" : @"性能模式已关闭" isError:NO];
}

// R164：性能和玻璃互斥时，用户打开玻璃/液态玻璃 → 自动退出性能模式，并把开关状态写回，避免“打开就弹回”。
- (BOOL)exitPerfModeIfNeededForGlass {
    CalenorConfig *cfg = [CalenorConfig shared];
    if (!cfg.perfMode) return NO;
    cfg.perfMode = NO;
    [cfg saveNow];
    CalenorVolumeFogReload();
    if ([MGSettings sharedSettings].masterEnabled) {
        [[MGBlurEngine sharedEngine] start];
        [[MGBlurEngine sharedEngine] refresh];
    }
    [[CalenorIslandHUD shared] setSuppressedByMenu:NO];
    [[CalenorVisualFXCenter shared] setGamePriority:NO];
    [[CalenorLyricMode shared] setGamePriority:NO];
    [self refreshMusicWorkbenchR10];
    return YES;
}

// R10：仅 iPad 横屏辅助功能暴露。关闭只落盘用户偏好，性能模式运行时强制关闭。
- (void)musicAnimationToggled:(UISwitch *)sw {
    [CalenorTheme shared].musicAnimationsEnabled = sw.isOn;
    [[CalenorConfig shared] saveNow];
    [self refreshMusicWorkbenchR10];
}

// r6：界面音效总开关。
- (void)uiSfxToggled:(UISwitch *)sw {
    [[CalenorConfig shared] setBool:sw.isOn forKey:@"ui_sfx_on"];
    [[CalenorConfig shared] saveNow];
}


// r6：性能运行日志开关（纯性能数据，默认关）。
- (void)perfLogToggled:(UISwitch *)sw {
    [CalenorPerfLog setEnabled:sw.isOn];
    [CalenorToastView showToast:sw.isOn ? @"性能日志已开启（10 秒采样一次）" : @"性能日志已停止" isError:NO];
}

#pragma mark - ③ 视觉（液态玻璃四档 / 面板氛围 / 全屏穿透效果 / 动态模糊 / 强调色）

- (UIView *)buildBeautyPage {
    UIScrollView *sv = [self newPageScroll];
    CGFloat w = sv.bounds.size.width;
    CGFloat y = 14.0;
    CalenorConfig *cfg = [CalenorConfig shared];
    CalenorTheme *theme = [CalenorTheme shared];
    BOOL r10Beauty = [self r10ConsoleLandscape];

    // R20 P0：页头短 build UUID（运行时取 CalenorBuildInfoUUID 前 4 位，不写死），下张截图直接判新旧包。
    const char *uuidC = CalenorBuildInfoUUID();
    NSString *uuidRaw = [NSString stringWithUTF8String:(uuidC ?: "")];
    NSString *shortTag = uuidRaw.length >= 4 ? [uuidRaw substringToIndex:4].uppercaseString : @"----";
    UILabel *buildTag = [[UILabel alloc] initWithFrame:CGRectMake(16, y, w - 32, 20)];
    buildTag.text = [NSString stringWithFormat:@"R20·%@", shortTag];
    buildTag.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightMedium];
    buildTag.textAlignment = NSTextAlignmentRight;
    buildTag.textColor = CalenorTheme.secondaryLabelColor;
    [sv addSubview:buildTag];
    y += 26.0;


    // R167：体积雾 / 击杀特效用各自分区标题隔开，避免两块玻璃卡片糊成一块。
    [self sectionTitle:@"特效 · 体积雾" in:sv y:&y width:w];

    UIView *vfogCard = [self cardIn:sv y:&y width:w height:140.0];
    vfogCard.tag = 0x7103;
    [self switchRowIn:vfogCard y:6 title:@"体积雾（真 3D）" subtitle:nil
                   on:[cfg boolForKey:@"fog_vol_on" default:NO]
               action:@selector(fogVolToggled:)];
    UILabel *vfogQLb = [[UILabel alloc] initWithFrame:CGRectMake(14, 58, vfogCard.bounds.size.width - 28, 18)];
    vfogQLb.text = @"雾的画质（低省电 / 中 / 高）";
    vfogQLb.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightMedium];
    vfogQLb.textColor = CalenorTheme.secondaryLabelColor;
    [vfogCard addSubview:vfogQLb];
    NSInteger vfogQ = [cfg integerForKey:@"fog_vol_quality" default:1];
    if (vfogQ < 0 || vfogQ > 2) vfogQ = 1;
    [self segmentRowIn:vfogCard y:82.0 items:@[@"低", @"中", @"高"] selected:vfogQ
               action:@selector(fogVolQualityChanged:)];

    y += 8.0;
    [self sectionTitle:@"特效 · 击杀特效" in:sv y:&y width:w];

    // R167：击杀特效卡重排——每行带标签、颜色行独立、预览按钮完整落在卡片内（旧卡高度 220 会裁掉按钮并压住下一分区）。
    UIView *killfxCard = [self cardIn:sv y:&y width:w height:318.0];
    killfxCard.tag = 0x7102;
    [self switchRowIn:killfxCard y:6 title:@"击杀特效" subtitle:nil
                   on:[cfg boolForKey:@"killfx_on" default:NO] action:@selector(killFXToggled:)];
    UILabel *kfxStyleLb = [[UILabel alloc] initWithFrame:CGRectMake(14, 58, killfxCard.bounds.size.width - 28, 18)];
    kfxStyleLb.text = @"样式";
    kfxStyleLb.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightMedium];
    kfxStyleLb.textColor = CalenorTheme.secondaryLabelColor;
    [killfxCard addSubview:kfxStyleLb];
    NSInteger kfxStyle = [cfg integerForKey:@"killfx_style" default:0];
    if (kfxStyle < 0 || kfxStyle > 2) kfxStyle = 0;
    [self segmentRowIn:killfxCard y:80.0 items:@[@"蓝色星爆", @"钻石剑", @"白色闪电"] selected:kfxStyle action:@selector(killFXStyleChanged:)];
    [self switchRowIn:killfxCard y:124.0 title:@"雷声" subtitle:nil
                   on:[cfg boolForKey:@"killfx_sound" default:YES] action:@selector(killFXSoundToggled:)];
    NSArray<NSString *> *kfxHexes = @[@"FFFFFF", @"8FE8FF", @"FFC85A", @"C18CFF", @"FF6B6B"];
    NSString *kfxCur = [cfg objectForKey:@"killfx_color" default:@"auto"];
    if (![kfxCur isKindOfClass:NSString.class] || kfxCur.length == 0) kfxCur = @"auto";
    kfxCur = kfxCur.uppercaseString;
    UILabel *kfxColorLb = [[UILabel alloc] initWithFrame:CGRectMake(14, 180, killfxCard.bounds.size.width - 28, 18)];
    kfxColorLb.text = @"特效颜色";
    kfxColorLb.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightMedium];
    kfxColorLb.textColor = CalenorTheme.secondaryLabelColor;
    [killfxCard addSubview:kfxColorLb];
    UIButton *kfxAuto = [UIButton buttonWithType:UIButtonTypeCustom];
    kfxAuto.frame = CGRectMake(14, 204, 62, 30);
    kfxAuto.layer.cornerRadius = 15.0;
    kfxAuto.layer.cornerCurve = kCACornerCurveContinuous;
    kfxAuto.layer.borderWidth = ([kfxCur isEqualToString:@"AUTO"]) ? 2.0 : 0.6;
    kfxAuto.layer.borderColor = (([kfxCur isEqualToString:@"AUTO"]) ? [[CalenorTheme shared] accentColor] : [UIColor colorWithWhite:0.08 alpha:0.18]).CGColor;
    kfxAuto.backgroundColor = [UIColor colorWithWhite:0.5 alpha:0.14];
    kfxAuto.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    [kfxAuto setTitle:@"自动" forState:UIControlStateNormal];
    [kfxAuto setTitleColor:CalenorTheme.labelColor forState:UIControlStateNormal];
    kfxAuto.tag = 0x6E00;
    kfxAuto.accessibilityLabel = @"击杀特效颜色 自动";
    [kfxAuto addTarget:self action:@selector(killFXColorTapped:) forControlEvents:UIControlEventTouchUpInside];
    [killfxCard addSubview:kfxAuto];
    for (NSUInteger i = 0; i < kfxHexes.count; i++) {
        UIButton *dot = [UIButton buttonWithType:UIButtonTypeCustom];
        dot.frame = CGRectMake(84.0 + i * 36.0, 207, 24.0, 24.0);
        dot.layer.cornerRadius = 12.0;
        dot.backgroundColor = CalenorColorFromHex(kfxHexes[i]);
        BOOL sel = [kfxCur isEqualToString:kfxHexes[i]];
        dot.layer.borderWidth = sel ? 2.0 : 0.5;
        dot.layer.borderColor = sel ? [[CalenorTheme shared] accentColor].CGColor : [UIColor colorWithWhite:0.08 alpha:0.15].CGColor;
        dot.tag = 0x6E01 + (NSInteger)i;
        dot.accessibilityLabel = [NSString stringWithFormat:@"击杀特效颜色 %@", kfxHexes[i]];
        [dot addTarget:self action:@selector(killFXColorTapped:) forControlEvents:UIControlEventTouchUpInside];
        [killfxCard addSubview:dot];
    }
    UIButton *kfxPreview = [self buttonRowIn:killfxCard y:252.0 title:@"预览" destructive:NO secondary:YES action:@selector(killFXTestTapped)];
    kfxPreview.contentHorizontalAlignment = UIControlContentHorizontalAlignmentCenter;

    // R175：攻击粒子特效卡（独立开关，默认关）
    y += 8.0;
    [self sectionTitle:@"特效 · 攻击粒子" in:sv y:&y width:w];
    UIView *apCard = [self cardIn:sv y:&y width:w height:462.0];
    apCard.tag = 0x7105;
    [self switchRowIn:apCard y:6 title:@"攻击粒子" subtitle:@"攻击点击时在面前飘出雪花/心形"
                   on:[cfg boolForKey:@"particle_on" default:NO] action:@selector(particleToggled:)];
    UILabel *apStyleLb = [[UILabel alloc] initWithFrame:CGRectMake(14, 58, apCard.bounds.size.width - 28, 18)];
    apStyleLb.text = @"样式";
    apStyleLb.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightMedium];
    apStyleLb.textColor = CalenorTheme.secondaryLabelColor;
    [apCard addSubview:apStyleLb];
    NSInteger apStyle = [cfg integerForKey:@"particle_style" default:0];
    if (apStyle < 0 || apStyle > 1) apStyle = 0;
    [self segmentRowIn:apCard y:80.0 items:@[@"雪花", @"心形"] selected:apStyle action:@selector(particleStyleChanged:)];
    NSInteger apCount = [cfg integerForKey:@"particle_count" default:60];
    if (apCount < 20) apCount = 20;
    if (apCount > 200) apCount = 200;
    UISlider *apCountSl = [self sliderRowIn:apCard y:120.0 title:@"数量"
        valueText:[NSString stringWithFormat:@"%ld", (long)apCount]
              min:20.0f max:200.0f value:(float)apCount action:@selector(particleCountChanged:)];
    apCountSl.tag = 0x6F10;
    CGFloat apSize = [cfg floatForKey:@"particle_size" default:1.0];
    if (apSize < 0.5) apSize = 0.5;
    if (apSize > 2.5) apSize = 2.5;
    UISlider *apSizeSl = [self sliderRowIn:apCard y:176.0 title:@"大小"
        valueText:[NSString stringWithFormat:@"%.1f×", apSize]
              min:0.5f max:2.5f value:(float)apSize action:@selector(particleSizeChanged:)];
    apSizeSl.tag = 0x6F11;
    UILabel *apModeLb = [[UILabel alloc] initWithFrame:CGRectMake(14, 232, apCard.bounds.size.width - 28, 18)];
    apModeLb.text = @"粒子模式";
    apModeLb.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightMedium];
    apModeLb.textColor = CalenorTheme.secondaryLabelColor;
    [apCard addSubview:apModeLb];
    NSInteger apMode = [cfg integerForKey:@"particle_mode" default:0];
    if (apMode < 0 || apMode > 3) apMode = 0;
    [self segmentRowIn:apCard y:254.0 items:@[@"下落", @"飘散", @"上升", @"旋转"] selected:apMode action:@selector(particleModeChanged:)];
    CGFloat apDur = [cfg floatForKey:@"particle_duration" default:1.2];
    if (apDur < 0.4) apDur = 0.4;
    if (apDur > 3.0) apDur = 3.0;
    UISlider *apDurSl = [self sliderRowIn:apCard y:294.0 title:@"持续时间"
        valueText:[NSString stringWithFormat:@"%.1fs", apDur]
              min:0.4f max:3.0f value:(float)apDur action:@selector(particleDurationChanged:)];
    apDurSl.tag = 0x6F12;
    [self switchRowIn:apCard y:350.0 title:@"辉光" subtitle:nil
                   on:[cfg boolForKey:@"particle_glow" default:YES] action:@selector(particleGlowToggled:)];
    [self switchRowIn:apCard y:402.0 title:@"跟随玩家" subtitle:nil
                   on:[cfg boolForKey:@"particle_follow" default:YES] action:@selector(particleFollowToggled:)];

    [self sectionTitle:@"玻璃背景" in:sv y:&y width:w];
    UIView *g1 = [self cardIn:sv y:&y width:w height:120];
    [self switchRowIn:g1 y:6 title:@"背景玻璃" subtitle:@"面板与悬浮层的背景材质"
                     on:theme.glassEnabled action:@selector(frostedGlassToggled:)];
    UISwitch *liquidSwitch = [self switchRowIn:g1 y:64 title:@"液态玻璃"
                    subtitle:@"折射高光 · 通透亮边"
                          on:theme.liquidGlassEnabled action:@selector(liquidGlassToggled:)];
    liquidSwitch.accessibilityIdentifier = @"calenor.liquidGlass";

    // R26 E2（用户定稿）：毛玻璃两档「更通透 / 更磨砂」。主题侧参数表见 CalenorTheme.m tierParamsForTier:，
    // 档位键 ui_glass_tier（CalenorConfig.m），默认 0=更通透（最通透档）。
    // 排版：紧跟「毛玻璃」总开关下方，独立卡片；关闭总开关时档位仍可预选，开启后按选中档生效。
    UIView *g1b = [self cardIn:sv y:&y width:w height:92];
    UILabel *tierT = [[UILabel alloc] initWithFrame:CGRectMake(14, 10, w - 56, 20)];
    tierT.text = @"玻璃质感";
    tierT.font = [UIFont systemFontOfSize:14.5 weight:UIFontWeightMedium];
    tierT.textColor = CalenorTheme.labelColor;
    [g1b addSubview:tierT];
    UILabel *tierS = [[UILabel alloc] initWithFrame:CGRectMake(14, 30, w - 56, 16)];
    tierS.text = @"更通透：最薄最清（默认）· 更磨砂：厚奶雾";
    tierS.font = [UIFont systemFontOfSize:10.5];
    tierS.textColor = CalenorTheme.tertiaryLabelColor;
    tierS.adjustsFontSizeToFitWidth = YES;
    tierS.minimumScaleFactor = 0.85;
    [g1b addSubview:tierS];
    [self segmentRowIn:g1b y:52 items:[CalenorTheme glassTierNames]
              selected:(NSInteger)theme.glassTier
                action:@selector(glassTierChanged:)];

    [self sectionTitle:@"面板氛围" in:sv y:&y width:w];
    UIView *g2 = [self cardIn:sv y:&y width:w height:r10Beauty ? 120.0 : (48 * 2 + 8)];
    [self switchRowIn:g2 y:r10Beauty ? 8.0 : 4 title:@"面板飘雪" subtitle:@"全屏（含面板上方）柔光雪 · 与全屏飘雪独立"
                     on:cfg.menuSnowOn action:@selector(panelSnowToggled:)];
    [self switchRowIn:g2 y:r10Beauty ? 64.0 : 52 title:@"页面转场动画" subtitle:@"关闭可进一步降低合成开销"
                     on:[cfg boolForKey:@"ui_transition_on" default:YES] action:@selector(transitionToggled:)];

    // v1.9.0 自定义面板背景：相册选图（PHPicker），玻璃之上内容之下
    [self sectionTitle:@"自定义背景" in:sv y:&y width:w];
    UIView *g2b = [self cardIn:sv y:&y width:w height:r10Beauty ? 236.0 : 212];
    [self switchRowIn:g2b y:6 title:@"面板自定义背景" subtitle:@"相册选图 · 关闭毛玻璃后可使用 · 轻遮罩保可读"
                     on:[cfg boolForKey:@"panel_bg_on" default:NO] action:@selector(panelBgToggled:)];
    [self buttonRowIn:g2b y:r10Beauty ? 64.0 : 56 title:@"从相册选择背景" destructive:NO secondary:NO action:@selector(panelBgPickTapped)];
    // r14：自定义背景上文字可读性两档可调（遮罩深度 / 文字浓度），实时生效，主面板与黑胶页共用
    CGFloat scrimV = [cfg floatForKey:@"panel_bg_scrim" default:0.42];
    UISlider *scrimSl = [self sliderRowIn:g2b y:r10Beauty ? 112.0 : 104 title:@"背景遮罩深度"
                                 valueText:[NSString stringWithFormat:@"%d%%", (int)lround(scrimV * 100)]
                                       min:0.0 max:0.85 value:scrimV action:@selector(bgScrimChanged:)];
    scrimSl.tag = 0x6610;
    CGFloat textV = [cfg floatForKey:@"panel_text_alpha" default:1.0];
    UISlider *textSl = [self sliderRowIn:g2b y:r10Beauty ? 164.0 : 156 title:@"文字/控件浓度"
                                valueText:[NSString stringWithFormat:@"%d%%", (int)lround(textV * 100)]
                                      min:0.55 max:1.0 value:textV action:@selector(bgTextAlphaChanged:)];
    textSl.tag = 0x6611;

    [self sectionTitle:@"全屏美化 · 插件粒子（触摸穿透）" in:sv y:&y width:w];
    UIView *g3 = [self cardIn:sv y:&y width:w height:r10Beauty ? 456.0 : (48 + 48 + 64 + 64 + 64 + 64 + 64 + 24)];
    [self switchRowIn:g3 y:r10Beauty ? 8.0 : 4 title:@"全屏飘雪" subtitle:@"柔光粒子 · 覆盖游戏画面 · 穿透"
                     on:cfg.fxSnowOn action:@selector(fxSnowToggled:)];
    // 雪花颜色色板
    NSArray<NSString *> *snowHexes = @[@"FFFFFF", @"CFEBFF", @"FFE7C2", @"D8F5E3", @"FFD6E4"];
    UILabel *snowLb = [[UILabel alloc] initWithFrame:CGRectMake(14, r10Beauty ? 64.0 : 56, 120, 20)];
    snowLb.text = @"雪花颜色";
    snowLb.font = [UIFont systemFontOfSize:14.5 weight:UIFontWeightMedium];
    snowLb.textColor = CalenorTheme.labelColor;
    [g3 addSubview:snowLb];
    CGFloat dotD = 26.0, dotGap = 12.0;
    CGFloat dotX = g3.bounds.size.width - 14 - (dotD * snowHexes.count + dotGap * (snowHexes.count - 1));
    for (NSUInteger i = 0; i < snowHexes.count; i++) {
        UIButton *dot = [UIButton buttonWithType:UIButtonTypeCustom];
        dot.frame = CGRectMake(dotX + i * (dotD + dotGap), r10Beauty ? 62.0 : 54, dotD, dotD);
        dot.layer.cornerRadius = dotD / 2.0;
        dot.backgroundColor = CalenorColorFromHex(snowHexes[i]);
        dot.layer.borderWidth = [cfg.fxSnowHex.uppercaseString hasSuffix:snowHexes[i]] ? 2.0 : 0.5;
        dot.layer.borderColor = [cfg.fxSnowHex.uppercaseString hasSuffix:snowHexes[i]]
            ? [[CalenorTheme shared] accentColor].CGColor
            : [UIColor colorWithWhite:0.08 alpha:0.15].CGColor;
        dot.tag = 0x6600 + (NSInteger)i;
        [dot addTarget:self action:@selector(fxSnowColorTapped:) forControlEvents:UIControlEventTouchUpInside];
        [g3 addSubview:dot];
    }
    // 方向 + 密度 + 大小/速度/发光
    [self segmentRowIn:g3 y:r10Beauty ? 100.0 : 92 items:@[@"下落 · 飘雪", @"上飘 · 浮尘"]
              selected:[cfg boolForKey:@"fx_snow_dirup" default:NO] ? 1 : 0
                action:@selector(fxSnowDirChanged:)];
    CGFloat density = [cfg floatForKey:@"fx_snow_density" default:39.0];
    if (density < 6.0 || density > 80.0) density = 39.0; // R32 P1-2：默认 45%（≈39 颗）
    UISlider *denSlider = [self sliderRowIn:g3 y:r10Beauty ? 144.0 : 136 title:@"粒子密度"
        valueText:[NSString stringWithFormat:@"%ld 颗", (long)density]
              min:6 max:80 value:density action:@selector(fxSnowDensityChanged:)];
    denSlider.tag = 0x6601;
    CGFloat pSize = [cfg floatForKey:@"fx_snow_size" default:1.0];
    if (pSize < 0.5 || pSize > 1.5) pSize = 1.0; // R32：默认 100%（粒径 10~16pt）
    UISlider *sizeSlider = [self sliderRowIn:g3 y:r10Beauty ? 208.0 : 200 title:@"粒子大小"
        valueText:[NSString stringWithFormat:@"%.0f%%", pSize * 100]
              min:0.5 max:1.5 value:pSize action:@selector(fxSnowSizeChanged:)];
    sizeSlider.tag = 0x6603;
    CGFloat pSpeed = [cfg floatForKey:@"fx_snow_speed" default:1.0];
    if (pSpeed < 0.5 || pSpeed > 1.6) pSpeed = 1.0;
    UISlider *speedSlider = [self sliderRowIn:g3 y:r10Beauty ? 272.0 : 264 title:@"飘落速度"
        valueText:[NSString stringWithFormat:@"%.1f×", pSpeed]
              min:0.5 max:1.6 value:pSpeed action:@selector(fxSnowSpeedChanged:)];
    speedSlider.tag = 0x6604;
    CGFloat pGlow = [cfg floatForKey:@"fx_snow_glow" default:1.6];
    if (pGlow < 0.4 || pGlow > 1.6) pGlow = 1.6; // v1.9.10 用户默认 160%
    UISlider *glowSlider = [self sliderRowIn:g3 y:r10Beauty ? 336.0 : 328 title:@"柔光强度"
        valueText:[NSString stringWithFormat:@"%.0f%%", pGlow * 100]
              min:0.4 max:1.6 value:pGlow action:@selector(fxSnowGlowChanged:)];
    glowSlider.tag = 0x6605;

    // R143：动态模糊整块从辅助功能迁到视觉页（保留配置键与逻辑，辅助功能原区块已删除）。
    [self sectionTitle:@"动态模糊" in:sv y:&y width:w];
    MGSettings *mgSettings = [MGSettings sharedSettings];
    UIView *g3m = [self cardIn:sv y:&y width:w height:392.0];
    [self switchRowIn:g3m y:8 title:@"动态模糊"
        subtitle:nil
              on:mgSettings.masterEnabled action:@selector(motionBlurToggled:)];
    double mgIntensity = MIN(MAX(mgSettings.intensity, 0.0), 1.0);
    UISlider *motionSlider = [self sliderRowIn:g3m y:64.0 title:@"动态模糊强度"
        valueText:[NSString stringWithFormat:@"%.0f%%", mgIntensity * 100.0]
            min:0.0 max:1.0 value:(float)mgIntensity action:@selector(motionIntensityChanged:)];
    motionSlider.enabled = mgSettings.masterEnabled;
    UISwitch *focusSwitch = [self switchRowIn:g3m y:122 title:@"聚焦"
        subtitle:nil
              on:mgSettings.focusEnabled action:@selector(motionFocusToggled:)];
    focusSwitch.enabled = mgSettings.masterEnabled;
    double mgFocusIntensity = MIN(MAX(mgSettings.focusIntensity, 0.0), 1.0);
    UISlider *focusIntensitySlider = [self sliderRowIn:g3m y:174.0 title:@"聚焦强度"
        valueText:[NSString stringWithFormat:@"%.0f%%", mgFocusIntensity * 100.0]
            min:0.0 max:1.0 value:(float)mgFocusIntensity action:@selector(motionFocusIntensityChanged:)];
    focusIntensitySlider.enabled = mgSettings.masterEnabled && mgSettings.focusEnabled;
    UISlider *focusRadiusSlider = [self sliderRowIn:g3m y:226.0 title:@"清晰区半径"
        valueText:[NSString stringWithFormat:@"%.0f%%", mgSettings.focusRadius * 100.0]
            min:0.01 max:0.60 value:(float)mgSettings.focusRadius action:@selector(motionFocusRadiusChanged:)];
    UISlider *focusFeatherSlider = [self sliderRowIn:g3m y:278.0 title:@"清晰区边缘过渡"
        valueText:[NSString stringWithFormat:@"%.0f%%", mgSettings.focusFeather * 100.0]
            min:0.01 max:0.30 value:(float)mgSettings.focusFeather action:@selector(motionFocusFeatherChanged:)];
    focusRadiusSlider.enabled = mgSettings.masterEnabled && mgSettings.focusEnabled;
    focusFeatherSlider.enabled = mgSettings.masterEnabled && mgSettings.focusEnabled;


    [self sectionTitle:@"强调色" in:sv y:&y width:w];
    UIView *g4 = [self cardIn:sv y:&y width:w height:44 + 8];
    NSArray<UIColor *> *palette = CalenorTheme.accentPalette;
    CGFloat aD = 30.0, aGap = 14.0;
    CGFloat totalW = aD * palette.count + aGap * (palette.count - 1);
    CGFloat ax = (g4.bounds.size.width - totalW) / 2.0;
    for (NSUInteger i = 0; i < palette.count; i++) {
        UIButton *dot = [UIButton buttonWithType:UIButtonTypeCustom];
        dot.frame = CGRectMake(ax + i * (aD + aGap), 11, aD, aD);
        dot.layer.cornerRadius = aD / 2.0;
        dot.backgroundColor = palette[i];
        dot.tag = 0x6700 + (NSInteger)i;
        BOOL sel = (theme.accentIndex == (NSInteger)i);
        dot.layer.borderWidth = sel ? 3.0 : 0.0;
        dot.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.9].CGColor;
        [dot addTarget:self action:@selector(accentTapped:) forControlEvents:UIControlEventTouchUpInside];
        [g4 addSubview:dot];
    }

    sv.contentSize = CGSizeMake(w, y + 20);
    return sv;
}

#pragma mark - R150 诊断 / 日志页（面板内直接看日志，无需电脑）

- (CGFloat)diagTextHeight:(NSString *)text width:(CGFloat)w {
    UIFont *font = [UIFont monospacedSystemFontOfSize:10.5 weight:UIFontWeightRegular];
    CGRect r = [text boundingRectWithSize:CGSizeMake(MAX(60.0, w - 52.0), CGFLOAT_MAX)
                                  options:NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingUsesFontLeading
                               attributes:@{ NSFontAttributeName: font }
                                  context:nil];
    return MAX(24.0, ceil(r.size.height) + 8.0);
}

- (void)addDiagLabel:(NSString *)text in:(UIView *)card y:(CGFloat)y {
    CGFloat w = CGRectGetWidth(card.bounds) - 24.0;
    CGFloat h = MAX(20.0, CGRectGetHeight(card.bounds) - y - 8.0);
    UILabel *lb = [[UILabel alloc] initWithFrame:CGRectMake(12.0, y, w, h)];
    lb.numberOfLines = 0;
    lb.lineBreakMode = NSLineBreakByCharWrapping;
    lb.font = [UIFont monospacedSystemFontOfSize:10.5 weight:UIFontWeightRegular];
    lb.textColor = CalenorTheme.labelColor;
    lb.text = text ?: @"";
    lb.userInteractionEnabled = NO;
    [card addSubview:lb];
}

- (UIView *)cal_firstGLViewInView:(UIView *)v depth:(int)d {
    if (!v || d > 16) return nil;
    NSString *cn = NSStringFromClass(v.class);
    if ([cn isEqualToString:@"EAGLView"] || [cn containsString:@"EAGLView"] || [cn containsString:@"GLKView"] || [cn containsString:@"MTKView"]) return v;
    for (UIView *sub in v.subviews) {
        UIView *r = [self cal_firstGLViewInView:sub depth:d + 1];
        if (r) return r;
    }
    return nil;
}

- (NSString *)deepRuntimeDiagnosticText {
    NSMutableString *s = [NSMutableString string];
    NSProcessInfo *pi = NSProcessInfo.processInfo;
    UIDevice *dev = UIDevice.currentDevice;
    NSDictionary *info = NSBundle.mainBundle.infoDictionary ?: @{};
    [s appendFormat:@"进程 pid=%d uid=%d 主线程=%d 处理器=%lu\n", getpid(), getuid(), [NSThread isMainThread] ? 1 : 0,
     (unsigned long)pi.processorCount];
    [s appendFormat:@"系统 %@ %@ 机型=%@\n", dev.systemName, dev.systemVersion, dev.model];
    [s appendFormat:@"宿主 %@ 版本=%@(%@)\n", info[@"CFBundleIdentifier"] ?: @"?", info[@"CFBundleShortVersionString"] ?: @"?", info[@"CFBundleVersion"] ?: @"?"];
    const char *imgName = CalenorBuildInfoImageName() ?: "?";
    [s appendFormat:@"Calenor uuid=%s 镜像=%s slide=0x%llx\n",
     CalenorBuildInfoUUID() ?: "?", imgName, CalenorBuildInfoImageSlide()];
    [s appendFormat:@"已加载镜像=%u 物理内存=%lluMB\n", (unsigned)dyld_image_count(),
     (unsigned long long)(pi.physicalMemory / (1024ull * 1024ull))];
    mach_task_basic_info_data_t ti; mach_msg_type_number_t cnt = MACH_TASK_BASIC_INFO_COUNT;
    if (task_info(mach_task_self(), MACH_TASK_BASIC_INFO, (task_info_t)&ti, &cnt) == KERN_SUCCESS) {
        [s appendFormat:@"驻留内存=%lluMB 峰值=%lluMB\n", (unsigned long long)(ti.resident_size / (1024ull * 1024ull)), (unsigned long long)(ti.resident_size_max / (1024ull * 1024ull))];
    }
    CalenorConfig *cfg2 = [CalenorConfig shared];
    [s appendFormat:@"配置=%@ 存在=%d 插件禁用=%d 性能模式=%d\n", cfg2.plistPath ?: @"?", [[NSFileManager defaultManager] fileExistsAtPath:cfg2.plistPath] ? 1 : 0, cfg2.pluginDisabled ? 1 : 0, cfg2.perfMode ? 1 : 0];
    [s appendFormat:@"MGRenderState 装钩=%d present=%d 心跳=%d 入口FBO=%d 编码器=%d MetalPresent=%d MetalMismatch=%d 路径=%@\n",
     MGRenderStateHookInstalled() ? 1 : 0, MGRenderStatePresentSeenCount(), MGRenderStateHeartbeatSeenCount(),
     MGRenderStateEntryFramebuffer(), MGRenderStateEncoderCount(), MGRenderStateMetalPresentReachedCount(),
     MGRenderStateMetalLayerMismatchCount(), MGRenderStatePath() ?: @"?"];
    [s appendFormat:@"MGRenderState 状态=%@ 阶段=%s 源=%d 旁路=%d\n", MGRenderStateStatus() ?: @"?", (MGRenderStateStageTag() ?: "?"), MGRenderStateTriggerSource(), MGRenderStateIsBypassed() ? 1 : 0];
    // 运行函数探测
    Class eagl = NSClassFromString(@"EAGLView"); Class mtk = NSClassFromString(@"MTKView"); Class eaglCtx = NSClassFromString(@"EAGLContext");
    [s appendFormat:@"类 EAGLView=%d MTKView=%d EAGLContext=%d\n", eagl != Nil ? 1 : 0, mtk != Nil ? 1 : 0, eaglCtx != Nil ? 1 : 0];
    UIView *glView = nil;
    for (UIWindow *win in UIApplication.sharedApplication.windows) { glView = [self cal_firstGLViewInView:win depth:0]; if (glView) break; }
    Class curCtxCls = [EAGLContext currentContext].class;
    [s appendFormat:@"GL视图=%@ 当前上下文=%@\n", glView ? NSStringFromClass(glView.class) : @"(未找到)", curCtxCls ? NSStringFromClass(curCtxCls) : @"(无)"];
    if (glView && [glView respondsToSelector:NSSelectorFromString(@"context")]) {
        id ctx = [glView performSelector:NSSelectorFromString(@"context")];
        if ([ctx isKindOfClass:EAGLContext.class]) {
            EAGLContext *prev = EAGLContext.currentContext;
            if ([EAGLContext setCurrentContext:ctx]) {
                const char *ver = (const char *)glGetString(GL_VERSION);
                const char *ren = (const char *)glGetString(GL_RENDERER);
                GLint vp[4] = {0,0,0,0}; glGetIntegerv(GL_VIEWPORT, vp);
                GLint fbo = 0; glGetIntegerv(GL_FRAMEBUFFER_BINDING, &fbo);
                [s appendFormat:@"GL版本=%s 渲染器=%s 视口=%dx%d 绑定FBO=%d\n", ver ?: "?", ren ?: "?", vp[2], vp[3], fbo];
                if (prev) [EAGLContext setCurrentContext:prev];
            }
        }
    }
    // 日志统计
    NSString *logs = CalenorDiagCombinedLog(200000) ?: @"";
    NSUInteger lines = 0; for (NSUInteger i = 0; i < logs.length; i++) if ([logs characterAtIndex:i] == '\n') lines++;
    [s appendFormat:@"日志字符=%lu 行=%lu\n", (unsigned long)logs.length, (unsigned long)lines];
    NSArray<NSString *> *kws = @[@"[CalenorBoot]", @"[CalenorVAN]", @"[CalenorKillFX]", @"[CalenorVolumeFog]", @"[Calenor]", @"[YuChen]", @"error", @"fail", @"FAILED"];
    for (NSString *kw in kws) {
        NSUInteger n = 0, pos = 0;
        while (pos < logs.length) { NSRange r = [logs rangeOfString:kw options:0 range:NSMakeRange(pos, logs.length - pos)]; if (r.location == NSNotFound) break; n++; pos = r.location + r.length; }
        [s appendFormat:@" %@=%lu", kw, (unsigned long)n];
    }
    [s appendString:@"\n"];
    return s;
}

- (UIView *)buildDiagPage {
    UIScrollView *sv = [self newPageScroll];
    CGFloat w = sv.bounds.size.width;
    CGFloat y = 14.0;
    CalenorConfig *cfg = [CalenorConfig shared];

    // R167：诊断总览 + 全局操作
    [self sectionTitle:@"诊断总览（全部数据来源：Calenor 诊断缓存 / 运行日志）" in:sv y:&y width:w];
    NSString *overview = [NSString stringWithFormat:@"分区：客户端切换 / 渲染后端 / 3D 体积雾 / 击杀特效 / 隐身显形 / 运行环境 / 运行日志\n快照时间：%@\n版本：R167", [NSDate date]];
    CGFloat hov = [self diagTextHeight:overview width:w];
    UIView *cov = [self cardIn:sv y:&y width:w height:hov + 16.0];
    [self addDiagLabel:overview in:cov y:8];
    UIView *covA = [self cardIn:sv y:&y width:w height:52.0];
    [self buttonRowIn:covA y:4 title:@"刷新全部诊断" destructive:NO secondary:NO action:@selector(diagRefreshTapped)];
    UIView *covB = [self cardIn:sv y:&y width:w height:52.0];
    [self buttonRowIn:covB y:4 title:@"复制全部诊断与日志" destructive:NO secondary:YES action:@selector(diagCopyAllDiagnosticsTapped)];
    UIView *covC = [self cardIn:sv y:&y width:w height:52.0];
    [self buttonRowIn:covC y:4 title:@"清空所有诊断（日志 + 计数）" destructive:YES secondary:NO action:@selector(diagClearAllDiagTapped)];

    // 1) 客户端切换
    [self sectionTitle:@"1 · 客户端切换诊断（来源：CalenorClientVAN / CalenorVANRedirect）" in:sv y:&y width:w];
    NSString *vanReport = [[CalenorClientVANManager shared] diagnosticReport] ?: @"(空)";
    if (vanReport.length > 3600) vanReport = [vanReport substringFromIndex:vanReport.length - 3600];
    CGFloat h1 = [self diagTextHeight:vanReport width:w];
    UIView *c1 = [self cardIn:sv y:&y width:w height:h1 + 16.0];
    [self addDiagLabel:vanReport in:c1 y:8];
    UIView *c1a = [self cardIn:sv y:&y width:w height:52.0];
    [self buttonRowIn:c1a y:4 title:@"运行客户端切换自检" destructive:NO secondary:NO action:@selector(diagRunSelfTestTapped)];
    UIView *c1b = [self cardIn:sv y:&y width:w height:52.0];
    [self buttonRowIn:c1b y:4 title:@"一键恢复默认客户端（修复）" destructive:YES secondary:NO action:@selector(diagForceRestoreTapped)];
    UIView *c1c = [self cardIn:sv y:&y width:w height:52.0];
    [self buttonRowIn:c1c y:4 title:@"清空客户端切换诊断日志" destructive:YES secondary:YES action:@selector(diagClearVanLogTapped)];

    // 2) 渲染后端
    [self sectionTitle:@"2 · 渲染后端诊断（来源：MGGLESBlur / EAGLView / glGetString）" in:sv y:&y width:w];
    NSString *rbText = MGGLESBlurRenderBackendReport() ?: @"(空)";
    CGFloat hrb = [self diagTextHeight:rbText width:w];
    UIView *crb = [self cardIn:sv y:&y width:w height:hrb + 16.0];
    [self addDiagLabel:rbText in:crb y:8];
    UIView *crbA = [self cardIn:sv y:&y width:w height:52.0];
    [self buttonRowIn:crbA y:4 title:@"清空渲染后端诊断计数" destructive:YES secondary:YES action:@selector(diagClearRenderTapped)];

    // 3) 3D 体积雾
    [self sectionTitle:@"3 · 3D 体积雾诊断（来源：CalenorVolumeFog）" in:sv y:&y width:w];
    NSString *vfText = CalenorVolumeFogStatusReport() ?: @"(空)";
    CGFloat hvf = [self diagTextHeight:vfText width:w];
    UIView *cvf = [self cardIn:sv y:&y width:w height:hvf + 16.0];
    [self addDiagLabel:vfText in:cvf y:8];
    UIView *cvfA = [self cardIn:sv y:&y width:w height:52.0];
    [self buttonRowIn:cvfA y:4 title:@"清空体积雾诊断计数" destructive:YES secondary:YES action:@selector(diagClearFogTapped)];

    // 4) 击杀特效
    [self sectionTitle:@"4 · 击杀特效诊断（来源：CalenorKillFX / MGGLESBlur present 钩子）" in:sv y:&y width:w];
    NSString *killfxText = CalenorKillFXStatusReport() ?: @"(空)";
    CGFloat hk = [self diagTextHeight:killfxText width:w];
    UIView *ck = [self cardIn:sv y:&y width:w height:hk + 16.0];
    [self addDiagLabel:killfxText in:ck y:8];
    UIView *ckA = [self cardIn:sv y:&y width:w height:52.0];
    [self buttonRowIn:ckA y:4 title:@"清空击杀特效诊断计数" destructive:YES secondary:YES action:@selector(diagClearKillFXTapped)];

    // 5) 隐身显形
    [self sectionTitle:@"5 · 隐身显形诊断（来源：CalenorInvisESP）" in:sv y:&y width:w];
    NSMutableString *espText = [NSMutableString stringWithFormat:@"调试全显=%d 框大小=%.1f× 隐身语音=%d 帧率循环=%d\n",
        [cfg boolForKey:@"invis_esp_debug_all" default:NO] ? 1 : 0,
        [cfg floatForKey:@"invis_box_scale" default:1.6f],
        [cfg boolForKey:@"invis_voice_on" default:YES] ? 1 : 0,
        [[CalenorInvisESPCenter shared] linkActive] ? 1 : 0];
    [espText appendString:[[CalenorInvisESPCenter shared] diagnosticReport] ?: @"(空)"];
    if (espText.length > 4200) espText = [NSMutableString stringWithString:[espText substringFromIndex:espText.length - 4200]];
    CGFloat h2 = MIN([self diagTextHeight:espText width:w], 620.0);
    UIView *c2 = [self cardIn:sv y:&y width:w height:h2 + 16.0];
    [self addDiagLabel:espText in:c2 y:8];
    UIView *c2a = [self cardIn:sv y:&y width:w height:52.0];
    [self buttonRowIn:c2a y:4 title:@"清除隐身标定日志" destructive:YES secondary:NO action:@selector(diagClearESPLogTapped)];

    // 6) 运行环境 / 运行时函数探测
    [self sectionTitle:@"6 · 运行环境 / 运行时函数探测（来源：进程 / dyld / Mach / OpenGL / MGRenderState）" in:sv y:&y width:w];
    NSString *deep = [self deepRuntimeDiagnosticText] ?: @"(空)";
    CGFloat hd = MIN([self diagTextHeight:deep width:w], 900.0);
    UIView *cdeep = [self cardIn:sv y:&y width:w height:hd + 16.0];
    [self addDiagLabel:deep in:cdeep y:8];
    UIView *cdeepA = [self cardIn:sv y:&y width:w height:52.0];
    [self buttonRowIn:cdeepA y:4 title:@"复制运行环境诊断" destructive:NO secondary:YES action:@selector(diagCopyRuntimeTapped)];

    // 7) 运行日志
    [self sectionTitle:@"7 · 运行日志（来源：Documents/CalenorDiag.log、CalenorESP.log、启动日志合并）" in:sv y:&y width:w];
    NSString *logs = CalenorDiagCombinedLog(6000);
    if (!logs.length) logs = @"(暂无日志)";
    if (logs.length > 6000) logs = [logs substringFromIndex:logs.length - 6000];
    CGFloat h3 = MIN([self diagTextHeight:logs width:w], 560.0);
    UIView *c3 = [self cardIn:sv y:&y width:w height:h3 + 16.0];
    [self addDiagLabel:logs in:c3 y:8];
    UIView *c3a = [self cardIn:sv y:&y width:w height:52.0];
    [self buttonRowIn:c3a y:4 title:@"复制全部日志到剪贴板" destructive:NO secondary:NO action:@selector(diagCopyLogsTapped)];
    UIView *c3b = [self cardIn:sv y:&y width:w height:52.0];
    [self buttonRowIn:c3b y:4 title:@"清除全部日志" destructive:YES secondary:NO action:@selector(diagClearAllLogsTapped)];

    sv.contentSize = CGSizeMake(w, y + 20.0);
    return sv;
}

- (void)diagClearESPLogTapped {
    NSString *p = [CalenorDiagDocumentsPath() stringByAppendingPathComponent:@"CalenorESP.log"];
    CalenorDiagClearPath(p);
    [CalenorUISfx play:CalenorSfxSuccess];
    [CalenorToastView showToast:@"已清除隐身标定日志" isError:NO];
    [self rebuildCurrentPageAnimated:NO];
}

- (void)diagRefreshTapped {
    [CalenorUISfx play:CalenorSfxClick];
    [self rebuildCurrentPageAnimated:NO];
}

- (void)diagClearRenderTapped {
    MGGLESBlurResetDiagnostics();
    [CalenorUISfx play:CalenorSfxSuccess];
    [CalenorToastView showToast:@"已清空渲染后端诊断计数" isError:NO];
    [self rebuildCurrentPageAnimated:NO];
}
- (void)diagClearFogTapped {
    CalenorVolumeFogResetDiagnostics();
    [CalenorUISfx play:CalenorSfxSuccess];
    [CalenorToastView showToast:@"已清空体积雾诊断计数" isError:NO];
    [self rebuildCurrentPageAnimated:NO];
}
- (void)diagClearKillFXTapped {
    CalenorKillFXResetDiagnostics();
    CalenorAttackParticlesResetDiagnostics();
    CalenorKillTriggerResetDiagnostics();
    [CalenorUISfx play:CalenorSfxSuccess];
    [CalenorToastView showToast:@"已清空击杀特效诊断计数" isError:NO];
    [self rebuildCurrentPageAnimated:NO];
}
- (void)diagCopyRuntimeTapped {
    [UIPasteboard generalPasteboard].string = [self deepRuntimeDiagnosticText] ?: @"";
    [CalenorUISfx play:CalenorSfxSuccess];
    [CalenorToastView showToast:@"运行环境诊断已复制" isError:NO];
}
- (void)diagCopyAllDiagnosticsTapped {
    NSMutableString *all = [NSMutableString string];
    [all appendString:@"===== 客户端切换诊断 =====\n"];
    [all appendString:[[CalenorClientVANManager shared] diagnosticReport] ?: @""]; [all appendString:@"\n"];
    [all appendString:@"===== 渲染后端诊断 =====\n"]; [all appendString:MGGLESBlurRenderBackendReport() ?: @""]; [all appendString:@"\n"];
    [all appendString:@"===== 3D体积雾 =====\n"]; [all appendString:CalenorVolumeFogStatusReport() ?: @""]; [all appendString:@"\n"];
    [all appendString:@"===== 击杀特效 =====\n"]; [all appendString:CalenorKillFXStatusReport() ?: @""]; [all appendString:@"\n"];
    [all appendString:@"===== 攻击粒子 =====\n"]; [all appendString:CalenorAttackParticlesStatusReport() ?: @""]; [all appendString:@"\n"];
    [all appendString:@"===== 击杀归属触发 =====\n"]; [all appendString:CalenorKillTriggerStatusReport() ?: @""]; [all appendString:@"\n"];
    [all appendString:@"===== 隐身显形 =====\n"]; [all appendString:[[CalenorInvisESPCenter shared] diagnosticReport] ?: @""]; [all appendString:@"\n"];
    [all appendString:@"===== 运行环境 =====\n"]; [all appendString:[self deepRuntimeDiagnosticText] ?: @""]; [all appendString:@"\n"];
    [all appendString:@"===== 日志 =====\n"]; [all appendString:CalenorDiagCombinedLog(200000) ?: @""];
    [UIPasteboard generalPasteboard].string = all;
    [CalenorUISfx play:CalenorSfxSuccess];
    [CalenorToastView showToast:@"全部诊断已复制到剪贴板" isError:NO];
}
- (void)diagClearAllDiagTapped {
    CalenorDiagClearAll();
    NSString *esp = [CalenorDiagDocumentsPath() stringByAppendingPathComponent:@"CalenorESP.log"];
    CalenorDiagClearPath(esp);
    MGGLESBlurResetDiagnostics();
    CalenorVolumeFogResetDiagnostics();
    CalenorKillFXResetDiagnostics();
    [CalenorUISfx play:CalenorSfxSuccess];
    [CalenorToastView showToast:@"已清空所有诊断（日志与计数）" isError:NO];
    [self rebuildCurrentPageAnimated:NO];
}

- (void)diagRunSelfTestTapped {
    [CalenorUISfx play:CalenorSfxClick];
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary *st = [[CalenorClientVANManager shared] runSwitchSelfTest];
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self2 = weakSelf;
            if (!self2) return;
            BOOL ok = [st[@"ok"] boolValue];
            [CalenorUISfx play:ok ? CalenorSfxSuccess : CalenorSfxOff];
            [CalenorToastView showToast:ok ? @"切换自检通过" : @"切换自检失败，请看诊断" isError:!ok];
            [self2 rebuildCurrentPageAnimated:NO];
        });
    });
}

- (void)diagForceRestoreTapped {
    [CalenorUISfx play:CalenorSfxClick];
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary *res = [[CalenorClientVANManager shared] forceRestoreOriginal];
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self2 = weakSelf;
            if (!self2) return;
            BOOL ok = [res[@"ok"] boolValue];
            NSString *msg = [res[@"message"] isKindOfClass:NSString.class] ? res[@"message"] : (ok ? @"已恢复默认客户端" : @"恢复失败");
            [CalenorUISfx play:ok ? CalenorSfxSuccess : CalenorSfxOff];
            [CalenorToastView showToast:msg isError:!ok];
            [self2 rebuildCurrentPageAnimated:NO];
        });
    });
}

- (void)diagClearVanLogTapped {
    NSString *p = [CalenorDiagDocumentsPath() stringByAppendingPathComponent:@"CalenorDiag.log"];
    CalenorDiagClearPath(p);
    [CalenorUISfx play:CalenorSfxSuccess];
    [CalenorToastView showToast:@"已清除客户端诊断日志" isError:NO];
    [self rebuildCurrentPageAnimated:NO];
}


- (void)diagCopyLogsTapped {
    NSString *logs = CalenorDiagCombinedLog(200000);
    if (!logs.length) logs = @"(暂无日志)";
    [UIPasteboard generalPasteboard].string = logs;
    [CalenorUISfx play:CalenorSfxSuccess];
    [CalenorToastView showToast:@"日志已复制到剪贴板" isError:NO];
}

- (void)diagClearAllLogsTapped {
    CalenorDiagClearAll();
    [CalenorUISfx play:CalenorSfxSuccess];
    [CalenorToastView showToast:@"已清除全部日志" isError:NO];
    [self rebuildCurrentPageAnimated:NO];
}

#pragma mark - R110 资源注入器一级页面（左侧导航独立选项，不再藏在视觉美化页内）

- (UIView *)buildResourceInjectorPage {
    UIView *root = [[UIView alloc] initWithFrame:_contentWrap ? _contentWrap.bounds : CGRectZero];
    root.backgroundColor = UIColor.clearColor;
    root.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    CalenorResourceInjectorView *v = [[CalenorResourceInjectorView alloc] initWithFrame:root.bounds];
    v.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    v.onClose = nil; // 一级页面：不显示“返回视觉美化”
    [root addSubview:v];
    [v reloadAll];
    return root;
}

- (void)closeResourceInjectorPage {
    if (_resInjectorView) {
        [_resInjectorView removeFromSuperview];
        _resInjectorView = nil;
    }
    if (_currentPage) _currentPage.hidden = NO;
}

// v1.8.0 唯一玻璃开关：与首页快捷开关同一逻辑，面板+灵动岛同步
// R26 E2：切档。写主题态 + 落盘 + 清主题签名缓存 + 按现有玻璃开关同一套钩子刷新
// （CalenorConsoleUI.m:1598-1605 的 frostedGlassToggled: 顺序，不新增/不删减钩子）。
- (void)glassTierChanged:(UISegmentedControl *)seg {
    NSInteger raw = seg.selectedSegmentIndex;
    if (raw < 0 || raw > 1) raw = 0; // 与 CalenorConfig.m 钳制口径一致（两档，越界回默认「更通透」）
    [CalenorTheme shared].glassTier = (CalenorGlassTier)raw;
    [[CalenorConfig shared] saveNow];
    [[CalenorTheme shared] invalidateAllGlassPanels]; // 清面板签名/已验证标记，强制重应用
    [CalenorMenuPanel reloadGlassAppearance];
    [[CalenorIslandHUD shared] reloadAppearance];
    [[CalenorVinylPlayerPopup shared] reloadGlassAppearance];
    [self refreshMusicWorkbenchR10];
    [self refreshWrapScrim];
    [self syncFromConfig];
}
- (void)frostedGlassToggled:(UISwitch *)sw {
    if (sw.isOn) [self exitPerfModeIfNeededForGlass];
    [CalenorTheme shared].glassEnabled = sw.isOn;
    [[CalenorConfig shared] saveNow];
    [self refreshCachedPageControls:self.view]; // R164：立即把开关显示对齐到刚写的状态
    [CalenorMenuPanel reloadGlassAppearance];
    [[CalenorIslandHUD shared] reloadAppearance];
    [[CalenorVinylPlayerPopup shared] reloadGlassAppearance];
    [self refreshMusicWorkbenchR10];
    [self refreshWrapScrim]; // -35 B11：玻璃开关立即重算内容遮罩
    [self syncFromConfig]; // R114：玻璃开关统一走 syncFromConfig（外观签名变化才重建）
}

- (void)liquidGlassToggled:(UISwitch *)sw {
    CalenorTheme *theme = [CalenorTheme shared];
    if (sw.isOn) [self exitPerfModeIfNeededForGlass];
    theme.liquidGlassEnabled = sw.isOn;
    if (sw.isOn) theme.glassEnabled = YES;
    [[CalenorConfig shared] saveNow];
    [self refreshCachedPageControls:self.view]; // R164：立即对齐缓存页开关
    [theme invalidateAllGlassPanels];
    [CalenorMenuPanel reloadGlassAppearance];
    [[CalenorIslandHUD shared] reloadAppearance];
    [[CalenorVinylPlayerPopup shared] reloadGlassAppearance];
    [self refreshMusicWorkbenchR10];
    [self refreshWrapScrim];
    [self syncFromConfig]; // R114：液态玻璃开关统一走 syncFromConfig
}
- (void)transitionToggled:(UISwitch *)sw {
    [[CalenorConfig shared] setBool:sw.isOn forKey:@"ui_transition_on"];
}
- (void)panelSnowToggled:(UISwitch *)sw {
    // 控制台在面板内：写偏好 + 面板正开着 → 即时起/停雪（面板关闭时由 dismiss 统一停）
    [CalenorMenuPanel setPanelSnowEnabled:sw.isOn];
    [[CalenorVisualFXCenter shared] setMenuSnowRunning:sw.isOn];
}
- (void)fxSnowToggled:(UISwitch *)sw { [[CalenorVisualFXCenter shared] setSnowEnabled:sw.isOn]; }
- (void)panelBgToggled:(UISwitch *)sw {
    [[CalenorConfig shared] setBool:sw.isOn forKey:@"panel_bg_on"];
    [CalenorMenuPanel reloadGlassAppearance]; // applyCurrentGlass → applyBackgroundVisual，开/关立即生效
    [self refreshWrapScrim]; // R23：遮罩同步让路/回填，避免“只有顶部一条图”
    [[CalenorVinylPlayerPopup shared] reloadBackground]; // v1.9.10：黑胶唱片页同步生效（修复关不掉）
}
- (void)panelBgPickTapped { [CalenorMenuPanel presentPhotoPicker]; }

// r14：遮罩深度（0~85%）——越大背景越暗、白字越清楚；主面板与黑胶页同源实时刷新
- (void)bgScrimChanged:(UISlider *)sl {
    CalenorConfig *cfg = [CalenorConfig shared];
    [cfg setFloat:sl.value forKey:@"panel_bg_scrim"];
    UILabel *val = [self valueLabelForSlider:sl];
    if (val) val.text = [NSString stringWithFormat:@"%d%%", (int)lround(sl.value * 100)];
    // 拖动过程不再每 tick 同步落盘/重挂玻璃/解码整张黑胶背景：松手后在 sliderTouchEnded 统一应用。
}

// r14：文字/控件浓度（55%~100%）——最低 55% 兜底可读，不提供 0（否则等于把界面调没）
- (void)bgTextAlphaChanged:(UISlider *)sl {
    CalenorConfig *cfg = [CalenorConfig shared];
    [cfg setFloat:sl.value forKey:@"panel_text_alpha"];
    UILabel *val = [self valueLabelForSlider:sl];
    if (val) val.text = [NSString stringWithFormat:@"%d%%", (int)lround(sl.value * 100)];
    [self applyTextAlpha];
}

- (void)applyTextAlpha {
    CGFloat a = [[CalenorConfig shared] floatForKey:@"panel_text_alpha" default:1.0];
    a = MAX(0.55, MIN(1.0, a));
    _contentWrap.alpha = a;
}

- (void)fxSnowColorTapped:(UIButton *)dot {
    [CalenorUISfx play:CalenorSfxClick];
    NSArray<NSString *> *snowHexes = @[@"FFFFFF", @"CFEBFF", @"FFE7C2", @"D8F5E3", @"FFD6E4"];
    NSInteger i = dot.tag - 0x6600;
    if (i < 0 || i >= (NSInteger)snowHexes.count) return;
    [[CalenorVisualFXCenter shared] setSnowColorHex:snowHexes[(NSUInteger)i]];
    [self syncFromConfig]; // R114：雪色变化属外观签名，统一走 syncFromConfig
}
- (void)fxSnowDirChanged:(UISegmentedControl *)seg {
    [[CalenorConfig shared] setBool:(seg.selectedSegmentIndex == 1) forKey:@"fx_snow_dirup"];
    [[CalenorVisualFXCenter shared] reloadSnowAppearance];
}
- (void)fxSnowDensityChanged:(UISlider *)sl {
    [[CalenorConfig shared] setFloat:sl.value forKey:@"fx_snow_density"];
    UILabel *val = (UILabel *)[self valueLabelForSlider:sl];
    val.text = [NSString stringWithFormat:@"%ld 颗", (long)sl.value];
    // 松手重建粒子：见 sliderTouchEnded:（tag 0x6601）。
}
- (void)fxSnowSizeChanged:(UISlider *)sl {
    [[CalenorConfig shared] setFloat:sl.value forKey:@"fx_snow_size"];
    UILabel *val = (UILabel *)[self valueLabelForSlider:sl];
    val.text = [NSString stringWithFormat:@"%.0f%%", sl.value * 100];
}
- (void)fxSnowSpeedChanged:(UISlider *)sl {
    [[CalenorConfig shared] setFloat:sl.value forKey:@"fx_snow_speed"];
    UILabel *val = (UILabel *)[self valueLabelForSlider:sl];
    val.text = [NSString stringWithFormat:@"%.1f×", sl.value];
}
- (void)fxSnowGlowChanged:(UISlider *)sl {
    [[CalenorConfig shared] setFloat:sl.value forKey:@"fx_snow_glow"];
    UILabel *val = (UILabel *)[self valueLabelForSlider:sl];
    val.text = [NSString stringWithFormat:@"%.0f%%", sl.value * 100];
}

- (void)accentTapped:(UIButton *)dot {
    [CalenorUISfx play:CalenorSfxClick];
    NSInteger i = dot.tag - 0x6700;
    [CalenorTheme shared].accentIndex = i;
    [self buildNavItems];                 // 导航选中态重着色
    [self syncFromConfig]; // R114：强调色变化统一走 syncFromConfig（外观签名变化才重建）
}

#pragma mark - 方块选中轮廓（运行时纹理拦截；固定配置键，捕获/重传链在 CalenorSelectionOutline）

static NSArray<NSString *> *CalenorOutlineUiPresetHexes(void) {
    // 与 CalenorSelectionOutline 的预设数组保持同一份顺序/色值（旧默认 E8FBF9 由核心读取时迁移）。
    return @[@"3CE6E6", @"57E6D8", @"B79CFF", @"FFFFFF", @"1A1A1A"];
}

- (void)outlineNotifyCore {
    CalenorSelectionOutlineNotifyConfigChanged();
}

- (void)outlineEnabledToggled:(UISwitch *)sw {
    CalenorConfig *cfg = [CalenorConfig shared];
    [cfg setBool:sw.isOn forKey:@"outline_enabled"];
    [cfg saveNow];
    [self outlineNotifyCore];
    [CalenorToastView showToast:sw.isOn ? @"轮廓已启用" : @"轮廓已关闭" isError:NO];
    [self syncFromConfig]; // R114：轮廓开关变化统一走 syncFromConfig
}

- (void)outline3DToggled:(UISwitch *)sw {
    // R164：UI 切 2D/3D 写到 outline_display_3d（核心：关=2D 可见棱、开=3D 12 边透视框）
    CalenorConfig *cfg = [CalenorConfig shared];
    [cfg setBool:sw.isOn forKey:@"outline_display_3d"];
    [cfg saveNow];
    [self outlineNotifyCore];
}

- (void)outlineColorTapped:(UIButton *)dot {
    [CalenorUISfx play:CalenorSfxClick];
    NSArray<NSString *> *hexes = CalenorOutlineUiPresetHexes();
    NSInteger i = dot.tag - 0x6A00;
    if (i < 0 || i >= (NSInteger)hexes.count) return;
    CalenorConfig *cfg = [CalenorConfig shared];
    [cfg setInteger:i forKey:@"outline_color_index"];
    [cfg setObject:hexes[(NSUInteger)i] forKey:@"outline_color_hex"];
    [cfg saveNow];
    [self outlineNotifyCore];
    [self syncFromConfig]; // R114：轮廓颜色变化统一走 syncFromConfig（外观签名变化才重建）
}

- (void)outlineBorderChanged:(UISlider *)sl {
    [[CalenorConfig shared] setFloat:sl.value forKey:@"outline_border_percent"];
    UILabel *val = [self valueLabelForSlider:sl];
    if (val) val.text = [NSString stringWithFormat:@"%.0f%%", sl.value * 100.0];
    // 松手统一落盘 + 通知：见 sliderTouchEnded: case 0x6A20。
}

- (void)outlineHexDidEnd:(UITextField *)tf {
    NSString *raw = [tf.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([raw hasPrefix:@"#"]) raw = [raw substringFromIndex:1];
    NSString *hex = [raw uppercaseString];
    NSPredicate *pred = [NSPredicate predicateWithFormat:@"SELF MATCHES %@", @"^[0-9A-F]{6}$"];
    CalenorConfig *cfg = [CalenorConfig shared];
    if (![pred evaluateWithObject:hex]) {
        // 非法 HEX 不落盘（核心模块回退当前预设色）；文本复位到已存合法值。
        NSString *stored = [cfg objectForKey:@"outline_color_hex" default:@"3CE6E6"];
        tf.text = ([stored isKindOfClass:[NSString class]] && stored.length == 6) ? [stored uppercaseString] : @"3CE6E6";
        return;
    }
    [cfg setObject:hex forKey:@"outline_color_hex"];
    // 自定义 HEX 与预设色块选中态必须同源：匹配预设则选中对应色块，自定义色清掉旧选中圈。
    NSArray<NSString *> *presets = CalenorOutlineUiPresetHexes();
    NSUInteger idx = [presets indexOfObject:hex];
    [cfg setInteger:(idx == NSNotFound ? -1 : (NSInteger)idx) forKey:@"outline_color_index"];
    [cfg saveNow];
    [self outlineNotifyCore];
    [self syncFromConfig];
}

#pragma mark - ④ 音乐（M2-M4 工作台：示例图结构复刻 + 真实数据/播放；HUD 设置在工作台内）

static __weak CalenorDangoPageAnchor *s_musicAnchor = nil; // -35 A25
static __weak UIView *s_hudOverlay = nil; // -35 A25
// 强引用兜底：HUD 浮层在「下一轮 runloop present → 关闭」期间，除容器子视图外再持一份强引用，
// 避免容器被转场/摘挂时浮层被提前释放导致回调触到野对象（信号级坏访问，@try 捕不到）。
static __strong UIView *s_hudOverlayStrong = nil;
// -42 R13 P0-2：设置浮层取证计数（settings_opened / ov_present / ov_cleared_on_exit）
static NSUInteger s_settingsOpenedCount = 0;
static BOOL s_ovPresent = NO;
static BOOL s_ovClearedOnExit = NO;
static NSUInteger s_settingsTapReceived = 0; // -43 R20 P0-5：入口 tap 到达宿主 action 的计数
void CalenorNoteMusicSettingsTap(void) { s_settingsTapReceived += 1; }
NSDictionary *CalenorConsoleUiSettingsSnapshot(void) {
    // -43 R20 P0-5：music_settings_entry_ok = 入口 action 被调用且浮层实际呈现（非残留计数）。
    BOOL entryOk = (s_settingsOpenedCount > 0 && s_ovPresent && s_hudOverlay != nil);
    return @{ @"settings_opened": @(s_settingsOpenedCount), @"ov_present": @(s_ovPresent),
              @"ov_cleared_on_exit": @(s_ovClearedOnExit), @"music_settings_entry_ok": @(entryOk),
              @"music_settings_tap_received": @(s_settingsTapReceived) };
}

// R32 B2：进设置页前追加一行 preopen 标记（CalenorLogs/calenor_preopen.txt），含时间戳 + 关键对象指针/nil。
static void CalenorPreopenWrite(NSString *line) {
    NSString *dir = [CalenorConfig logsDirectory];
    NSString *path = [dir stringByAppendingPathComponent:@"calenor_preopen.txt"];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:path]) [fm createFileAtPath:path contents:nil attributes:nil];
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!fh) return;
    [fh seekToEndOfFile];
    [fh writeData:[[line stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding]];
    [fh closeFile];
}

// -35 A25：侧栏设置→现有 HUD 设置（旧路径 CalenorLyricSettingsView）；卡片内隔离浮层承载，禁裸跳
- (void)openMusicHudSettings {
    CFAbsoluteTime __areaT0 = CACurrentMediaTime();
    CalenorPerfPanelVisible(CalenorPerfAreaHUDOverlay, YES);
    // 复用原工作台的完整 HUD 设置（全局导航＋歌词/灵动岛子导航＋字体/预览），
    // 尺寸严格等于控制台 _card；Dango 暂时隐藏，避免全屏兄弟视图遮挡。
    UIView *host = _card;
    if (!host || !host.window) { NSLog(@"[Calenor][HUD] card host unavailable"); return; }
    [s_hudOverlay removeFromSuperview];
    CalenorDangoMusicView *dango = s_musicAnchor.dangoView;
    if (dango) dango.hidden = YES;

    // -43 R20 P0-5：dangoView 是后挂到同一 window 的兄弟视图，z 序高于 _card（方案.md §1）。
    // 覆盖层若留在 _card 内会被 Dango 自绘层遮住、触点被其命中表吞掉——「设置点了没反应」根因。
    // 改挂 dangoView 所在 window 并置顶；frame 仍严格取卡片矩形，禁止整窗全屏。
    UIView *container = dango.window ?: host.window ?: host;
    if (!container) { NSLog(@"[Calenor][HUD] overlay container unavailable"); if (dango) dango.hidden = NO; return; }
    CGRect overlayRect = [host convertRect:host.bounds toView:container];
    if (CGRectIsEmpty(overlayRect) || overlayRect.size.width < 1.0) overlayRect = host.bounds;

    @try {
        CalenorMusicWorkbench *wb = [[CalenorMusicWorkbench alloc] initWithFrame:overlayRect];
        if (!wb) { if (dango) dango.hidden = NO; return; }
        wb.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        wb.backgroundColor = UIColor.clearColor;
        __weak typeof(self) wself = self;
        wb.onDismissHudSettings = ^{ [wself closeMusicHudSettings]; };
        wb.onBackToConsole = ^{ [wself closeMusicHudSettings]; };
        [container addSubview:wb];
        [container bringSubviewToFront:wb];
        s_hudOverlay = wb;
        s_hudOverlayStrong = wb; // 强引用兜底，关闭时一并释放
        _musicWorkbench = wb;

        // R32 B2：进设置页前落盘 preopen 标记（关键对象指针/nil），闪退即可知死在哪一步之前。
        @try {
            UIView *wbContent = [wb valueForKey:@"_content"];
            UIView *sidebar = [wb valueForKey:@"_sidebarPanel"];
            UIView *chip = [wbContent viewWithTag:0x8802];
            UITextField *search = [wb valueForKey:@"_sidebarSearchField"];
            UIView *settingsBtn = [sidebar viewWithTag:998];
            NSString *pre = [NSString stringWithFormat:
                @"ts=%.0f card=%p cardWin=%p dango=%p container=%p wb=%p sidebar=%p chip=%p search=%p settingsBtn=%p",
                [[NSDate date] timeIntervalSince1970], _card, _card.window, dango, container, wb,
                sidebar, chip, search, settingsBtn];
            CalenorPreopenWrite(pre);
        } @catch (NSException *e) {
            NSLog(@"[Calenor][preopen] guarded: %@", e);
        }

        CalenorNoteMusicSettingsTap();
        s_settingsOpenedCount++;
        s_ovPresent = YES;
        s_ovClearedOnExit = NO;
        // 延迟到下一 runloop 再进入设置页：避开点击事件回调期的布局/视图树重入。
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(wself) strong = wself;
            if (!strong) return;
            @try { [wb presentHudSettings]; } @catch (NSException *e) { NSLog(@"[Calenor][HUD] present guarded: %@", e); }
        });
    } @catch (NSException *e) {
        NSLog(@"[Calenor][HUD] open guarded: %@", e);
        if (dango) dango.hidden = NO;
    }

    CalenorPerfAreaRecord(CalenorPerfAreaHUDOverlay, "openHudSettings", (CACurrentMediaTime() - __areaT0) * 1000.0);
}
- (void)closeMusicHudSettings {
    CFAbsoluteTime __areaT0 = CACurrentMediaTime();
    CalenorPerfPanelVisible(CalenorPerfAreaHUDOverlay, NO);
    [s_hudOverlay removeFromSuperview];
    s_hudOverlay = nil;
    s_hudOverlayStrong = nil;
    s_musicAnchor.dangoView.hidden = NO;
    s_ovPresent = NO;
    s_ovClearedOnExit = YES;

    CalenorPerfAreaRecord(CalenorPerfAreaHUDOverlay, "closeHudSettings", (CACurrentMediaTime() - __areaT0) * 1000.0);
}
// -35 B11：玻璃开关变化时重算 wrap 遮罩（不重建页面）
// R25 修②：刷的对象改成 _chromeWrap（遮罩真正挂载的容器）。
// 病根：原实现刷 _contentWrap（wrap 的子视图、自身永远 clear），真正的 α0.94 遮罩留在 wrap 上没人管，
// 于是「面板建壳时玻璃是关的 → 之后打开毛玻璃」这条路径上遮罩永久留存，
// 把卡片玻璃整块盖住，只剩标题栏露出顶部一条 + 一条硬分界线（用户截图症状）。
- (UIColor *)wrapScrimColor {
    BOOL musicPage = (_currentIndex == 3);
    BOOL bgOn = [self panelCustomBgActive];
    BOOL glassOn = [CalenorTheme shared].glassEnabled;
    if (musicPage) return [UIColor clearColor];      // 音乐页整页透明：毛玻璃由 Dango 自己的玻璃槽承担
    if (bgOn) return [UIColor clearColor];           // 自定义背景自带 scrim，遮罩必须让路
    if (!glassOn && [self r10ConsoleReadability])    // 只有「玻璃关 + iPad」才需要可读性遮罩
        return [CalenorTheme.panelFallbackColor colorWithAlphaComponent:CalenorTheme.consoleContentScrimAlpha];
    return [UIColor clearColor];                     // 玻璃开：整面板透光，不再有硬分界线
}
- (void)refreshWrapScrim {
    UIView *target = _chromeWrap ?: _contentWrap;
    if (!target) return;
    target.backgroundColor = [self wrapScrimColor];
}

// R23：自定义背景是否真的生效（开关开 + 文件在）——遮罩让路的唯一依据
- (BOOL)panelCustomBgActive {
    CalenorConfig *cfg = [CalenorConfig shared];
    if (![cfg boolForKey:@"panel_bg_on" default:NO]) return NO;
    NSString *p = [[cfg configDir] stringByAppendingPathComponent:@"panel_bg.jpg"];
    return [[NSFileManager defaultManager] fileExistsAtPath:p];
}

- (UIView *)buildMusicPage {
    // Dango 1:1 转译（仅 iPad 横屏）：全屏命令式音乐面板，源码 MusicScreen 等价；
    // 手机与 iPad 竖屏保持原工作台分支不变。入口仍为控制台左侧「音乐」。
    BOOL padLandscape = [UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad
        && UIScreen.mainScreen.bounds.size.width > UIScreen.mainScreen.bounds.size.height;
    if (padLandscape) {
        CalenorDangoPageAnchor *anchor = [[CalenorDangoPageAnchor alloc] initWithFrame:CGRectMake(0, 0, 10, 10)];
        anchor.cardView = _card; // 用户覆盖项②：音乐面板窗口 frame 与控制台卡片同源
        __weak typeof(self) wself = self;
        anchor.onBackToConsole = ^{
            __strong typeof(wself) self = wself;
            if (!self) return;
            [self switchToPage:0];
        };
        anchor.onOpenHudSettings = ^{ // -35 A25：侧栏设置独立入口→旧 HUD 设置
            __strong typeof(wself) self = wself;
            if (!self) return;
            [self openMusicHudSettings];
        };
        s_musicAnchor = anchor;
        return anchor;
    }
    // 工作台全量接管：左导航（主页/排行榜/热搜/最近播放/电台·播客/私人FM/私人漫游/账号歌单/收藏歌单）
    // + 内容区（推荐网格/歌单详情/歌曲列表）+ 底部播放条（订阅 CalenorPlaybackStore）。
    // v1.7.0：HUD 设置入口在左下角；右上角「←」经 onBackToConsole 退回本控制台首页。
    __weak typeof(self) wself = self;
    CalenorMusicWorkbench *wb = [[CalenorMusicWorkbench alloc] initWithFrame:CGRectMake(0, 0, 10, 10)];
    _musicWorkbench = wb;
    if ([wb respondsToSelector:@selector(setMusicAnimationsEnabled:)]) {
        [wb setMusicAnimationsEnabled:[CalenorTheme shared].musicAnimationsEnabled];
    }
    wb.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    wb.onBackToConsole = ^{
        __strong typeof(wself) self = wself;
        if (!self) return;
        [self switchToPage:0]; // 退回控制台首页（辅助功能/视觉美化所在处）
    };
    return wb;
}

// 以下登录/灵动岛 action 已由工作台内部接管（accountTapped / islandSwChanged），
// 保留空实现仅为兼容旧 selector 引用，不再被调用。
- (void)islandToggled:(UISwitch *)sw { [[CalenorIslandHUD shared] setEnabled:sw.isOn]; }
- (void)islandStyleChanged:(UISegmentedControl *)seg {
    [[CalenorConfig shared] setInteger:seg.selectedSegmentIndex forKey:@"ui_island_style"];
    [[CalenorIslandHUD shared] reloadAppearance];
}

#pragma mark - M1 登录会话动作

- (void)musicLoginTapped:(UIButton *)btn {
    [[CalenorMusicAuth shared] presentLoginOnWindow:btn.window completion:^(BOOL success) {
        [self rebuildCurrentPageAnimated:YES];
        if (success) {
            // 登录成功：拉真实昵称/会员后再刷一次（凭证失效会显示"未登录"，不假装）
            [[CalenorMusicAuth shared] refreshAccountInfo:^(__unused BOOL ok) {
                [self rebuildCurrentPageAnimated:YES];
            }];
        }
    }];
}

- (void)musicLogoutTapped:(UIButton *)btn {
    [[CalenorMusicAuth shared] logout];
    [self rebuildCurrentPageAnimated:YES];
}

#pragma mark - ⑤ 关于（应用名 / 版本宏 / 作者 / QQ 复制；不编造其他作者信息）

- (UIView *)buildAboutPage {
    // P1：构建期容器 bounds 可能为 0/旧值（面板 10×10 占位先行），行宽先取兜底，
    // 真实 bounds 到达后由 CalenorAboutPageScroll 一次性重建；其余行布局与 R19 一致。
    CalenorAboutPageScroll *sv = [[CalenorAboutPageScroll alloc] initWithFrame:_contentWrap.bounds];
    sv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    sv.showsVerticalScrollIndicator = NO;
    sv.alwaysBounceVertical = YES;
    if ([self r10ConsoleReadability]) {
        // R32E：内容从悬浮底栏下方穿过（浮岛观感来源），底部至少留出底栏高 + 24。
        CGFloat islandInset = [CalenorIslandHUD recommendedContentBottomInset];
        sv.contentInset = UIEdgeInsetsMake(0.0, 0.0, MAX(32.0, islandInset), 0.0);
        if (@available(iOS 11.0, *)) sv.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    }
    sv.aboutOwner = self;
    CGFloat w = sv.bounds.size.width;
    if (w < 1.0) w = _contentWrap.bounds.size.width;
    if (w < 1.0) w = [UIScreen mainScreen].bounds.size.width;
    w = MAX(w, 240.0);
    sv.builtWidth = w;
    CGFloat y = 22.0;
    CGFloat padX = 20.0;
    CGFloat rowH = 36.0;              // ≈ 文字 20pt + 上下各 8pt 留白（系统 cell 视觉密度）
    CGFloat rowGap = 10.0;            // 常规行距
    CGFloat wideGap = rowGap * 1.5;   // 版本块与作者块之间 1.5 倍行距

    // 1. 应用名（字号略大于其它行）；页标题「关于」沿用侧栏 navTitles，与其它页同源
    UILabel *appName = [[UILabel alloc] initWithFrame:CGRectMake(padX, y, w - padX * 2, rowH)];
    appName.text = @"Calenor";
    appName.font = [UIFont systemFontOfSize:18 weight:UIFontWeightSemibold];
    appName.textColor = CalenorTheme.labelColor;
    [sv addSubview:appName];
    y += rowH + rowGap;

    // 2. 版本：本页唯一一处，只读打包版本宏 Calenor_DEB_VERSION（CalenorMod.h），不手写版本串
    UILabel *ver = [[UILabel alloc] initWithFrame:CGRectMake(padX, y, w - padX * 2, rowH)];
    ver.text = Calenor_DEB_VERSION;
    ver.font = [UIFont monospacedSystemFontOfSize:14 weight:UIFontWeightRegular];
    ver.textColor = CalenorTheme.secondaryLabelColor;
    [sv addSubview:ver];
    y += rowH + wideGap;

    // 3. 作者（名字前保留「作者」二字）
    UILabel *author = [[UILabel alloc] initWithFrame:CGRectMake(padX, y, w - padX * 2, rowH)];
    author.text = @"作者 Aetern";
    author.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    author.textColor = CalenorTheme.labelColor;
    [sv addSubview:author];
    y += rowH + rowGap;

    // 4. QQ + 复制按钮（复用既有复制样式与拷贝逻辑；无卡片容器）
    UIView *qqRow = [[UIView alloc] initWithFrame:CGRectMake(padX, y, w - padX * 2, rowH)];
    UILabel *tag = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 34, rowH)];
    tag.text = @"QQ";
    tag.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    tag.textColor = CalenorTheme.secondaryLabelColor;
    [qqRow addSubview:tag];
    UILabel *num = [[UILabel alloc] initWithFrame:CGRectMake(38, 0, qqRow.bounds.size.width - 38 - 76, rowH)];
    num.text = @"3970967636"; // 用户本人 QQ（Aetern）；不添加其他作者/团队/联系方式
    num.font = [UIFont monospacedSystemFontOfSize:15 weight:UIFontWeightSemibold];
    num.textColor = CalenorTheme.labelColor;
    num.userInteractionEnabled = YES;
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(qqTapped:)];
    [num addGestureRecognizer:tap];
    [qqRow addSubview:num];
    UIButton *copy = [UIButton buttonWithType:UIButtonTypeCustom];
    copy.frame = CGRectMake(qqRow.bounds.size.width - 64, (rowH - 30.0) / 2.0, 64, 30);
    copy.backgroundColor = [[CalenorTheme shared] accentSoftColor];
    copy.layer.cornerRadius = 9;
    copy.layer.masksToBounds = YES;
    copy.titleLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
    [copy setTitle:@"复制" forState:UIControlStateNormal];
    [copy setTitleColor:[[CalenorTheme shared] accentColor] forState:UIControlStateNormal];
    [copy addTarget:self action:@selector(copyQQ:) forControlEvents:UIControlEventTouchUpInside];
    [qqRow addSubview:copy];
    [sv addSubview:qqRow];
    y += rowH;

    sv.contentSize = CGSizeMake(w, y + 16);
    return sv;
}

- (void)yx_copyQQ {
    [CalenorUISfx play:CalenorSfxClick];
    static NSString *const kQQ = @"3970967636";
    [UIPasteboard generalPasteboard].string = kQQ;
    [CalenorToastView showToast:[NSString stringWithFormat:@"已复制：%@", kQQ] isError:NO];
}
- (void)qqTapped:(UITapGestureRecognizer *)g {
    if (g.state == UIGestureRecognizerStateEnded) [self yx_copyQQ];
}
- (void)copyQQ:(UIButton *)sender {
    [self yx_copyQQ];
    [sender setTitle:@"已复制" forState:UIControlStateNormal];
    __weak UIButton *weakBtn = sender;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.9 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakBtn setTitle:@"复制" forState:UIControlStateNormal];
    });
}

// ===== R31 鱼钩增强（F-10 总开关 + 半径；诊断/日志只读视图已按 U-8 整块移除）=====
- (void)p3RefreshRadiusLabel:(UIView *)card {
    // R34：控件已拆分到多张卡片，统一从顶层容器按 tag 刷新全部控件。
    UIView *root = card;
    while (root.superview) {
        if ([root.superview isKindOfClass:[UIWindow class]]) break;
        root = root.superview;
    }
    card = root;
    UILabel *valueLabel = (UILabel *)[card viewWithTag:0x6F11];
    UIStepper *stepper = (UIStepper *)[card viewWithTag:0x6F10];
    BOOL enabled = FHEnabled();
    float R = FHP3Radius();
    if (stepper) { stepper.value = R; stepper.enabled = enabled; }
    if (valueLabel) {
        valueLabel.text = (R <= 0.001f) ? @"关（纯透传对照）"
                                        : [NSString stringWithFormat:@"%.1f", R];
        valueLabel.alpha = enabled ? 1.0 : 0.5;
    }
    // 双开关：on 取配置值、enabled 随总开关；开关A=碰撞箱增强、开关B=追踪吸附。
    UISwitch *f0BoxSw = (UISwitch *)[card viewWithTag:0x6F23];
    if (f0BoxSw) { f0BoxSw.on = FHF0BoxEnabled(); f0BoxSw.enabled = enabled; }
    UISwitch *homingSw = (UISwitch *)[card viewWithTag:0x6F24];
    if (homingSw) { homingSw.on = FHHomingEnabled(); homingSw.enabled = enabled; }
    // 宽/高滑杆随总开关同步使能；值从配置回读。
    for (NSNumber *tag in @[@(0x6F21), @(0x6F22)]) {
        UISlider *sl = (UISlider *)[card viewWithTag:tag.unsignedIntegerValue];
        if (sl) {
            sl.enabled = enabled;
            if (tag.unsignedIntegerValue == 0x6F21) sl.value = FHGetF0BoxW();
            else sl.value = FHGetF0BoxH();
        }
    }
    // 双开关状态卡（只读）：分别显示两开关配置态；homing 实际路线探针待真机（a/b 偏移未闭合）。
    UILabel *fhStatusCard = (UILabel *)[card viewWithTag:0x6F25];
    if (fhStatusCard) {
        NSString *boxState = enabled ? (FHF0BoxEnabled() ? @"开" : @"关") : @"—（总开关关）";
        NSString *homingState = enabled ? (FHHomingEnabled() ? @"开" : @"关") : @"—（总开关关）";
        fhStatusCard.text = [NSString stringWithFormat:
            @"碰撞箱增强：%@ · 宽%.1f / 高%.1f\n追踪吸附：%@ · 路线探针待真机",
            boxState, FHGetF0BoxW(), FHGetF0BoxH(), homingState];
        fhStatusCard.alpha = enabled ? 1.0 : 0.5;
    }
}

- (void)fhTune121:(UISlider *)slider {
    int index=slider.tag==0x6F31;
    FHChangeTune(index,slider.value);
    [self valueLabelForSlider:slider].text=[NSString stringWithFormat:@"%.2f",FHTuneValue(index)];
}
- (void)fhRead121:(UIButton *)sender {
    UIViewController *vc=sender.window.rootViewController;
    while(vc.presentedViewController) vc=vc.presentedViewController;
    if (!vc.view.window || vc.isBeingDismissed || [vc isKindOfClass:UIAlertController.class]) return;
    UIAlertController *alert=[UIAlertController alertControllerWithTitle:@"鱼钩 · 只读快照" message:FHCompactReport() preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"完成" style:UIAlertActionStyleCancel handler:nil]];
    [vc presentViewController:alert animated:YES completion:nil];
}

- (void)fhMasterToggled:(UISwitch *)sw {
    FHSetEnabled(sw.isOn); // 内部持久化 fh_hook_enabled + FHGameHookRefresh
    [self p3RefreshRadiusLabel:sw.superview];
}

- (void)p3RadiusChanged:(UIStepper *)stepper {
    if (!FHEnabled()) return; // 总开关 OFF：步进器已禁用，兜底忽略任何残留事件
    float requested = stepper.value;
    if (requested < 0.05f) requested = 0.0f;
    FHSetP3Radius(requested);
    [self p3RefreshRadiusLabel:stepper.superview];
}

- (void)fhF0WChanged:(UISlider *)sl {
    if (!FHEnabled()) { sl.enabled = NO; return; }
    FHSetF0BoxW(sl.value);
    UILabel *val = [self valueLabelForSlider:sl];
    if (val) val.text = [NSString stringWithFormat:@"%.1f", sl.value];
}

- (void)fhF0HChanged:(UISlider *)sl {
    if (!FHEnabled()) { sl.enabled = NO; return; }
    FHSetF0BoxH(sl.value);
    UILabel *val = [self valueLabelForSlider:sl];
    if (val) val.text = [NSString stringWithFormat:@"%.1f", sl.value];
}

- (void)fhF0BoxToggled:(UISwitch *)sw {
    if (!FHEnabled()) { sw.on = FHF0BoxEnabled(); return; } // 总开关 OFF 兜底还原配置态
    FHSetF0BoxEnabled(sw.isOn);
    [self p3RefreshRadiusLabel:sw.superview];
}

- (void)fhHomingToggled:(UISwitch *)sw {
    if (!FHEnabled()) { sw.on = FHHomingEnabled(); return; }
    FHSetHomingEnabled(sw.isOn);
    [self p3RefreshRadiusLabel:sw.superview];
}

@end
