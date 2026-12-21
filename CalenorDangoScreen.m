// CalenorDangoScreen.m — MusicScreen.kt 1:1 等价转译 + iOS 宿主层（锻锤·平台适配）
// [MAP] MusicScreen.kt:42-656（外壳：开关/每帧准备/窗口拖拽/导航/事件分发）
// 宿主分层等价：源码 render() 的 recaptureBackdrop（Gfx.kt:95）把已画内容截成播放栏玻璃背景；
// iOS 用「内容层 + 播放栏玻璃层 + 播放栏层」三层固定叠放等价实现该时序（玻璃恒在内容之上、播放栏文字之下）。
#import "CalenorDangoInternal.h"
#import "CalenorIslandHUD.h" // R26：侧栏「主题/调色板」切玻璃时同步刷新灵动岛
#import "CalenorVinylPlayerPopup.h"
#import "CalenorMusicWorkbench.h" // R51：R26 私人漫游模式页（核心/场景列表与起播）
#import <CoreImage/CoreImage.h>
#import "CalenorDangoScreen.h"
#import "CalenorDangoCore.h"
#import "CalenorDangoData.h"
#import "CalenorTheme.h"
#import "CalenorUISfx.h" // -43 R15：Dango 导航/点按/开关/成功音效收口
#import "CalenorPlaybackStore.h"
#import "CalenorPlayerEngine.h" // -35 B16 心跳/脏帧签名
#import "CalenorMusicAuth.h" // R34：账号登录态进内容签名
#import "CalenorMenuPanel.h" // -35 A27① 玻璃轮换刷新
#import "CalenorConsoleUI.h" // -35 B11 遮罩同步
#import "CalenorDangoSelfCheck.h" // -36 自检门禁
#import "CalenorConfig.h"
#import "CalenorPerfLog.h"
#import "MGSettings.h"
#import <stdio.h>

@interface CalenorToastView : UIView // 前向声明（实现见 Calenor.m）
+ (void)showToast:(NSString *)message isError:(BOOL)isError;
@end
#import "MGBlurEngine.h"

extern BOOL DgGlassBackendEnabled; // CalenorDangoCore.m

// [MAP] MusicScreen.kt:650-655 常量（原封不动）
static const CGFloat MIN_WIN_W = 880;
static const CGFloat MIN_WIN_H = 480;
static const CGFloat EDGE_GRAB = 6;
static const CGFloat MOVE_STRIP = 22;

// 性能日志用页面 key（纯 C 字符串，不分配 ObjC 对象）：日志里直接看当前所在页。
static const char *DgPagePerfKey(DgPage page) {
    switch (page) {
        case DgPageHOME: return "home";
        case DgPageCHARTS: return "charts";
        case DgPagePLAYLIST: return "playlist";
        case DgPageSEARCH: return "search";
        case DgPageQUEUE: return "queue";
        case DgPagePARTY: return "party";
        case DgPageSETTINGS: return "settings";
        case DgPageARTIST: return "artist";
        case DgPageOWNED: return "owned";
        case DgPageCOLLECTED: return "collected";
        case DgPageROAM: return "roam";
    }
    return "unknown";
}

typedef NS_ENUM(NSInteger, DgGrab) { // [MAP] MusicScreen.kt:324 enum Grab
    DgGrabNone = -1, DgGrabMOVE, DgGrabLEFT, DgGrabRIGHT, DgGrabTOP, DgGrabBOTTOM,
    DgGrabTOP_LEFT, DgGrabTOP_RIGHT, DgGrabBOTTOM_LEFT, DgGrabBOTTOM_RIGHT
};

@interface DgScreen ()
- (void)drawRoamPage:(CGRect)area;
- (void)roamModeChosen:(NSString *)mode;
@property (nonatomic, strong) DgUi *ui;
@property (nonatomic, strong) DgSidebar *sidebar;
@property (nonatomic, strong) DgTracks *tracks;
@property (nonatomic, strong) DgLoginDialog *login;
@property (nonatomic, strong) DgGrid *grid;
@property (nonatomic, strong) DgArtistPage *artistPage;
@property (nonatomic, strong) DgPartyPage *party;
@property (nonatomic, strong) DgSettingsPage *settings;
@property (nonatomic, strong) DgBar *bar;
@property (nonatomic) int64_t openedAt, closingAt;
@property (nonatomic) CGFloat closingAlpha;
@property (nonatomic) BOOL closed;
@property (nonatomic) int64_t lastNanos;
@property (nonatomic, copy) NSString *pageKey;
@property (nonatomic, readwrite) CGRect winRect;
@property (nonatomic) CGFloat pageFadeAlpha; // -35 A30 0.12s 淡入
@property (nonatomic) int64_t pageFadeStart;
@property (nonatomic) NSInteger lastPageSeen;
@property (nonatomic) DgGrab grab;
@property (nonatomic) CGRect grabStart;
@property (nonatomic) int grabX, grabY;
@property (nonatomic) CGRect dragWin; @property (nonatomic) BOOL hasDragWin;
@property (nonatomic) int64_t lastMoveClick;
@property (nonatomic, readwrite) CGRect barRect;
// R25 修「底栏按钮点不动 / 点了会切歌」：上一遍 pass2 登记的底栏命中段（按钮 + blocker）快照。
// 宿主在「只跑 pass1 的帧」清表后用它重新前置，保证底栏命中不会随内容区重绘而消失。
@property (nonatomic, strong, nullable) NSArray<DgHit *> *barHitsSnapshot;
// -42 R13：返回键命中裁决取证（back_hit）；只读快照供 SelfCheck
@property (nonatomic) CGRect backHitBox;
@property (nonatomic) BOOL backHitSampled, backHitBoxInside, backHitActionNonNull, backHitInvoked;
@property (nonatomic, copy) NSString *backHitWinnerKey;
@property (nonatomic, copy) NSString *lastHitKey; // R34 诊断：最近一次点击命中的 key
@property (nonatomic) NSInteger backHitWinnerIndex;
@property (nonatomic) CGFloat backHitMx, backHitMy;
@property (nonatomic) DgSpring edgeGlow; // [MAP] MusicScreen.kt:440 Spring(300,26)
@property (nonatomic) BOOL menuBackdropReady;
// R20-P5：返回键 SF Symbol 位图缓存（按 tint/尺寸/scale 失效；每帧只 drawImage）
@property (nonatomic, strong) UIImage *backGlyph;
@property (nonatomic) CGFloat backGlyphSize, backGlyphScale, backGlyphR, backGlyphG, backGlyphB;
// R20-P2：内容页签名标量缓存（替代每帧拼 pageKey 串）
@property (nonatomic) NSInteger lastContentPage;
@property (nonatomic) long long lastContentPid;
@property (nonatomic, copy) NSString *lastContentQuery, *lastContentArtistAid, *lastContentArtistName;
@property (nonatomic) NSInteger cachedSubPage, cachedSubCount;
@property (nonatomic, copy) NSString *cachedSubText;
// P0 手机布局实际执行取证（readwrite 私有；Internal.h 暴露 readonly 给 SelfCheck）
@property (nonatomic, readwrite) BOOL phoneLayoutActive;
@property (nonatomic, readwrite) BOOL frameScaleApplied;
@property (nonatomic, readwrite) NSUInteger phoneLayoutApplyCount;
@property (nonatomic, copy, readwrite) NSString *phoneLayoutLastPage;
@property (nonatomic, copy, readwrite) NSString *phoneLayoutLastReason;
@end

@implementation DgScreen
- (instancetype)init {
    if (self = [super init]) {
        _ui = [DgUi new];
        _sidebar = [[DgSidebar alloc] initWithScreen:self];
        _tracks = [[DgTracks alloc] initWithScreen:self];
        _login = [[DgLoginDialog alloc] initWithScreen:self];
        _grid = [[DgGrid alloc] initWithScreen:self];
        _artistPage = [[DgArtistPage alloc] initWithScreen:self];
        _party = [[DgPartyPage alloc] initWithScreen:self];
        _settings = [[DgSettingsPage alloc] initWithScreen:self];
        _bar = [[DgBar alloc] initWithScreen:self];
        _pageKey = @"";
        _grab = DgGrabNone;
        _edgeGlow = DgSpringMake(300, 26, 0);
        _menuBackdropReady = YES; // 控制台在面板下方提供背景（差异点 D-BG：源码无世界时填纯色，此处宿主恒有背景）
        _closingAlpha = 1;
    }
    return self;
}

// P0：由真实手机布局绘制/布局路径调用置位；applyCount 仅在布局签名帧递增（不每帧爆炸）。
- (void)notePhoneLayoutActive:(NSString *)reason {
    self.phoneLayoutActive = YES;
    self.phoneLayoutLastReason = reason ?: @"";
    self.phoneLayoutLastPage = [NSString stringWithFormat:@"%ld", (long)[DgScreenState shared].page];
}
- (void)incPhoneLayoutApply { self.phoneLayoutApplyCount++; }

// [MAP] MusicScreen.kt:73-84 opened()
- (void)opened {
    if (self.closingAt != 0) return;
    self.closed = NO;
    self.openedAt = DgNowMillis();
    [[DgLibrary shared] ensureSource];
    [[DgAccount shared] refreshProfile];
    if ([DgLibrary shared].playlists.count == 0) [[DgLibrary shared] reloadPlaylists];
    else if ([DgLibrary shared].stale) [[DgLibrary shared] softRefresh];
    [[DgLibrary shared] loadRecommend];
}

// [MAP] MusicScreen.kt:86-94 close()
- (void)close {
    if (self.closingAt != 0 || self.closed) return;
    int64_t now = DgNowMillis();
    self.closingAlpha = [self opacity:now];
    self.closingAt = now;
    [self.settings commitEdit];
    [self.settings stopDrag];
    [self.tracks scrollbarUp];
}

// [MAP] MusicScreen.kt:96-100 opacity()
- (CGFloat)opacity:(int64_t)now {
    if (self.closingAt == 0) return MIN(1, MAX(0, (now - self.openedAt) / 180.0f));
    return self.closingAlpha * (1 - MIN(1, MAX(0, (now - self.closingAt) / 180.0f)));
}

// ---------------------------------------------------------------- 导航
// [MAP] MusicScreen.kt:104-114 selectSource（单音源：无切换，仅刷新；差异点 D-SRC）
- (void)selectSource {
    [[DgAccount shared] refreshProfile];
    self.sidebar.searchText = @"";
    self.sidebar.searchFocused = NO;
    [DgScreenState shared].lastQuery = @"";
    [DgScreenState shared].opened = nil;
    [[DgLibrary shared] ensureSource];
    [self go:DgPageHOME];
}

// [MAP] MusicScreen.kt:116-130 go()
- (void)go:(DgPage)p {
    [CalenorUISfx play:CalenorSfxPage]; // A.1 N1：中央页面切换收口
    [self.tracks clearFilter];
    [DgScreenState shared].page = p;
    [DgScreenState shared].hasBackPage = NO;
    [[DgScreenState shared].trail removeAllObjects];
    [DgScreenState shared].artist = nil;
    [self.tracks resetScroll];
    [self.grid resetScroll];
    switch (p) {
        case DgPageHOME: [[DgLibrary shared] refreshRecommend]; break; // R110：切回推荐主页自动刷新
        case DgPageCHARTS: [[DgLibrary shared] loadCharts]; break;
        case DgPageQUEUE: if ([DgScreenState shared].coverView) [self.tracks focusCurrentInCoverflow]; break;
        default: break;
    }
    if (p == DgPageROAM) {
        // 私人漫游模式页：返回键回音乐主页（与 R26 侧栏入口语义一致）。
        [DgScreenState shared].hasBackPage = YES;
        [DgScreenState shared].backPage = DgPageHOME;
    }
}

// [MAP] MusicScreen.kt:132-157 goBack()
- (void)goBack {
    [CalenorUISfx play:CalenorSfxPage]; // A.1 N4：返回上一页（站内导航）
    DgScreenState *s = [DgScreenState shared];
    if (s.page == DgPageSETTINGS) { s.page = s.settingsBack; return; }
    if (s.hasBackPage) { s.page = s.backPage; s.hasBackPage = NO; return; }
    NSDictionary *snap = [s popTrail];
    if (!snap) { if (s.page == DgPageARTIST) [self go:DgPageHOME]; return; }
    DgPlaylist *snapOpened = snap[@"opened"] == [NSNull null] ? nil : snap[@"opened"];
    if (s.opened.pid != snapOpened.pid) [self.tracks clearFilter];
    s.page = [snap[@"page"] integerValue];
    s.opened = snapOpened;
    s.hasBackPage = [snap[@"hasBack"] boolValue];
    s.backPage = [snap[@"backPage"] integerValue];
    s.artist = snap[@"artist"] == [NSNull null] ? nil : snap[@"artist"];
    s.lastQuery = snap[@"lastQuery"];
    [self.tracks resetScroll];
    [self.grid resetScroll];
}

// [MAP] MusicScreen.kt:167-180 openArtist()
- (void)openArtist:(DgArtistRef *)ref {
    DgScreenState *s = [DgScreenState shared];
    DgArtistRef *cur = s.artist;
    if (s.page == DgPageARTIST && cur &&
        ((ref.aid.length && [cur.aid isEqualToString:ref.aid]) || (!ref.aid.length && [cur.name isEqualToString:ref.name]))) return;
    if (s.page == DgPageSETTINGS) s.page = s.settingsBack;
    [CalenorUISfx play:CalenorSfxPage]; // A.1 N3：打开歌手页
    [s pushTrail];
    [self.tracks clearFilter];
    s.page = DgPageARTIST;
    s.artist = ref;
    s.hasBackPage = NO;
    [self.tracks resetScroll];
    [self.grid resetScroll];
}

// [MAP] MusicScreen.kt:182-184 goBackOrHome()
- (void)goBackOrHome {
    DgScreenState *s = [DgScreenState shared];
    if (s.hasBackPage) [self goBack];
    else if (self.closeScreen) { [CalenorUISfx play:CalenorSfxClose]; self.closeScreen(); } // A.1 N5：关面板 Close；回退随 N4
    else [self go:DgPageHOME];
}

// [MAP] MusicScreen.kt:186-197 openPlaylist()（v1.7.5）
- (void)openPlaylist:(DgPlaylist *)p from:(NSNumber *)fromPage {
    // R51：任何入口点到「私人漫游」伪歌单（侧栏/搜索/历史等）都进 R26 模式选择页，而不是普通曲目列表。
    if (p != nil && p.pid == DgRoamID) {
        [self go:DgPageROAM];
        return;
    }
    CalenorPanelPerfScopeEnter(CalenorPanelPerfTagSwitchTotal);
    CalenorPanelPerfScopeEnter(CalenorPanelPerfTagPageSwitch);
    [CalenorUISfx play:CalenorSfxPage]; // A.1 N2：打开歌单详情
    BOOL fromArtist = fromPage && fromPage.integerValue == DgPageARTIST;
    if (fromArtist) [[DgScreenState shared] pushTrail];
    if ([DgScreenState shared].opened.pid != p.pid) [self.tracks clearFilter];
    [DgScreenState shared].opened = p;
    [DgScreenState shared].page = DgPagePLAYLIST;
    if (fromArtist) { [DgScreenState shared].hasBackPage = NO; }
    else if (fromPage) { [DgScreenState shared].hasBackPage = YES; [DgScreenState shared].backPage = fromPage.integerValue; }
    else { [DgScreenState shared].hasBackPage = NO; }
    [self.tracks resetScroll];
    [self.tracks resetCoverflow];
    [[DgLibrary shared] loadTracks:p.pid refresh:NO]; // :196（v1.7.5 无 refresh 参数）
    CalenorPanelPerfScopeExit(CalenorPanelPerfTagPageSwitch);
    CalenorPanelPerfScopeExit(CalenorPanelPerfTagSwitchTotal);
}

// 【用户覆盖项①】账号歌单/收藏歌单页：侧栏入口进入；页面复用源码 GridPage.draw（零改动），
// 仅条目按 owned 过滤、标题为用户指定中文标签。登记为用户授权偏离（非源码 Page）。
- (void)openPlaylistLibrary:(BOOL)owned {
    CalenorPanelPerfActivityBegin();
    CalenorPanelPerfScopeEnter(CalenorPanelPerfTagSwitchTotal);
    DgScreenState *s = [DgScreenState shared];
    s.page = owned ? DgPageOWNED : DgPageCOLLECTED;
    s.hasBackPage = NO;
    [self.tracks resetScroll];
    [self.grid resetScroll];
    [[DgLibrary shared] reloadPlaylists];
    CalenorPanelPerfScopeExit(CalenorPanelPerfTagSwitchTotal);
}

// [MAP] MusicScreen.kt:199-210 doSearch()（v1.7.5）
- (void)doSearch {
    NSString *q = [self.sidebar.searchText stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!q.length) return;
    self.sidebar.searchFocused = NO;
    [self.tracks clearFilter];
    DgScreenState *s = [DgScreenState shared];
    if (s.page != DgPageSEARCH) { s.hasBackPage = YES; s.backPage = s.page; }
    s.page = DgPageSEARCH;
    [self.tracks resetScroll];
    [self.tracks resetCoverflow];
    s.lastQuery = q;
    [[DgLibrary shared] search:q];
}

// [MAP] MusicScreen.kt:212-223 toggleSettings()（v1.7.5）
- (void)toggleSettings {
    // -35 A25：侧栏设置不再路由翻译版 SettingsPage（用户假设：宿主无该跳转目标→闪退，7/10 仍标假设）；
    // 改独立入口→现有 Calenor 音乐 HUD 设置（旧路径证明可用）；无桥接时优雅降级不裸跳。
    if (self.onOpenHudSettings) { self.onOpenHudSettings(); return; }
    NSLog(@"[Calenor][A25] HUD settings bridge missing; fallback to panel settings with guard");
    [self openPanelSettings];
}
// -35 A25：HUD「音乐面板设置」行入口；路由前置校验+优雅降级（宿主/目标 nil 或承载失败→不跳转、回退 HUD、记日志）
- (void)openPanelSettings {
    // R52：Dango 翻译版 SettingsPage 的歌词/音乐控件没有接到真实歌词/面板实现（点了不生效）。
    // 统一改走已验证可用的 HUD 设置（CalenorLyricSettingsView + 灵动岛行），不再打开那套死控件。
    if (self.onOpenHudSettings) { self.onOpenHudSettings(); return; }
    DgScreenState *s = [DgScreenState shared];
    if (!s || !self.settings || !self.ui || !self.hostView || !self.hostView.window) {
        NSLog(@"[Calenor][A25] panel-settings route precheck failed (state=%d settings=%d ui=%d host=%d window=%d page=%ld); degrade to HUD",
              s != nil, self.settings != nil, self.ui != nil, self.hostView != nil, self.hostView.window != nil, (long)(s ? s.page : -1));
        if (self.onOpenHudSettings) self.onOpenHudSettings();
        return;
    }
    [self.settings commitEdit];
    [self blurTextFields];
    self.settings.bindingKey = nil;
    s.settingsBack = s.page; s.page = DgPageSETTINGS; [self.settings resetScroll];
}
- (void)toggleSettingsLegacy {
    [self.settings commitEdit];
    [self blurTextFields];
    self.settings.bindingKey = nil;
    DgScreenState *s = [DgScreenState shared];
    if (s.page == DgPageSETTINGS) s.page = s.settingsBack;
    else { s.settingsBack = s.page; s.page = DgPageSETTINGS; [self.settings resetScroll]; }
}

// [MAP] MusicScreen.kt:225-229 toggleCoverView()（v1.7.5）
- (void)toggleCoverView {
    [DgScreenState shared].coverView = ![DgScreenState shared].coverView;
    if ([DgScreenState shared].coverView) [self.tracks focusCurrentInCoverflow];
}

// [MAP] MusicScreen.kt:231-236 blurTextFields()（v1.7.5）
- (void)blurTextFields {
    self.sidebar.searchFocused = NO;
    self.tracks.filterFocused = NO;
    self.party.codeFocused = NO;
    [self.party commitProxy];
}

- (BOOL)textInputActive { // [MAP] MusicScreen.kt:59-60
    return self.sidebar.searchFocused || self.tracks.filterFocused || self.party.codeFocused || self.party.proxyFocused || self.settings.editing;
}

static int DgCmpDouble(const void *a, const void *b) { // -43 R20：会话帧间隔排序比较器
    double x = *(const double *)a, y = *(const double *)b;
    return (x > y) - (x < y);
}
// ---------------------------------------------------------------- 每帧准备 + 两个绘制 pass
// [MAP] MusicScreen.kt:242-286 render() 的每帧准备段（v1.7.5；宿主 CADisplayLink 调用）
// -35 A27③：视图点→逻辑点（内容缩放逆变换，仅窗口内）
static CGPoint DgViewToLogical(CGPoint p, DgScreen *sc) {
    CGFloat lx = p.x / sc.ui.scale, ly = p.y / sc.ui.scale;
    CGFloat cs = DgContentScale;
    CGRect w = sc.winRect;
    if (cs != 1.0f && cs > 0 && lx >= w.origin.x && lx <= DgRight(w) && ly >= w.origin.y && ly <= DgBottom(w)) {
        lx = w.origin.x + (lx - w.origin.x) / cs;
        ly = w.origin.y + (ly - w.origin.y) / cs;
    }
    return CGPointMake(lx, ly);
}
- (CGFloat)prepareFrameWithViewSize:(CGSize)size mouse:(CGPoint)mousePt {
    if (self.closed) return 0;
    // -35 A30：页切换 0.12s 淡入
    NSInteger pg = [DgScreenState shared].page;
    if (pg != self.lastPageSeen) { self.lastPageSeen = pg; self.pageFadeStart = DgNowMillis(); }
    self.pageFadeAlpha = MIN(1.0f, (CGFloat)(DgNowMillis() - self.pageFadeStart) / 120.0f);
    CGFloat alpha = [self opacity:DgNowMillis()];
    if (self.closingAt != 0 && alpha <= 0) {
        self.closed = YES;
        if (self.closeScreen) self.closeScreen();
        return 0;
    }
    CGFloat scale = MAX(0.5f, MIN(size.width / 1280.0f, size.height / 800.0f)); // :251
    self.ui.scale = scale;
    self.ui.lw = size.width / scale;
    self.ui.lh = size.height / scale;
    CGPoint lp = DgViewToLogical(mousePt, self); // -35 A27③ 逆变换
    self.ui.mx = (int)lp.x;
    self.ui.my = (int)lp.y;
    int64_t now = DgNowNanos();
    self.ui.frameDt = self.lastNanos == 0 ? 16 : MIN(50, (now - self.lastNanos) / 1e6f); // :274
    self.lastNanos = now;
    // R34：弹簧活跃计数改到 frameTick 末尾（active 判定之后）清零，避免上一帧 draw 期内
    // tick 的 sidebar/bar/rowFade/progress 弹簧在 active 求值前被清掉导致动画只跑一帧。
    [self.grid tick];
    [self.tracks tick];
    [self.artistPage tick];
    [self.settings tick];
    // R25 修②：命中表与文字规格不再在这里清空。
    // 原因：内容区（pass1）与底栏（pass2）各自独立重绘（:1257 / :1280），而两者共用同一张命中表和同一个文字池。
    // 帧初清空后，只要某一遍没重绘，那一遍的命中/文字就会整帧丢失：底栏一重绘，内容区文字被底栏文字覆盖并隐藏
    // （池外独立标签如 "Loading..." / 诊断条不受影响 → 表现为「只有中文消失、英文不消失」）。
    // 现在改为：哪个绘制区域真正重绘，就在 drawPass 里只清空并只同步自己那一套。
    [self.settings beginFrame];
    [self.ui.mt clear];
    [self.tracks beginFrame];
    [[DgCovers shared] upload];
    [self.login uploadQr];
    return alpha;
}

// [MAP] MusicScreen.kt:258-298 pass1：背景覆盖 + pushScale/pushOpacity + 暗化 + drawWindow + flush + recapture（v1.7.5）
- (void)renderPass1:(DgContext *)ctx alpha:(CGFloat)alpha viewSize:(CGSize)size clip:(CGRect)clipLogical {
    if (!self.menuBackdropReady) { // :260-270（无背景时先覆盖上一帧）
        [ctx drawShape:DgB(0, 0, size.width, size.height) style:DgShape(DgC(0.075f, 0.085f, 0.11f, 1), 0)];
    }
    [ctx pushScaleX:self.ui.scale Y:self.ui.scale];
    // -36 R4：rect 级脏区裁剪（逻辑坐标；CGRectNull=全幅）
    BOOL clipped = !CGRectIsNull(clipLogical);
    if (clipped) [ctx scissor:clipLogical];
    [ctx pushOpacity:alpha];
    // -35 B12：源码桌面模态全屏 0.22 黑 dim 移除（iOS 宿主有真背景）；veil 之下再压黑=灰蒙观感代码级根因；登记 D-BG 更新
    [self drawWindow:alpha];
    [ctx popOpacity];
    [ctx popTransform];
    // -36 R4：cs==1 时 clip 延续到文本 flush（文本光栅也裁）；cs!=1 变换不匹配→全幅
    BOOL clipText = clipped && (DgContentScale == 1.0f);
    if (!clipText) [ctx noScissor];
    self.ui.mt.cs = DgContentScale; self.ui.mt.org = self.winRect.origin; // -35 A27③ 文本同变换
    [self.ui.mt flush:ctx scale:self.ui.scale]; // :297（recaptureBackdrop :298 由宿主玻璃分层等价）
    if (clipText) [ctx noScissor];
}

// [MAP] MusicScreen.kt:299-314 pass2：drawBar + flush + login（v1.7.5）
- (void)renderPass2:(DgContext *)ctx alpha:(CGFloat)alpha {
    [ctx pushScaleX:self.ui.scale Y:self.ui.scale];
    [ctx pushOpacity:alpha];
    [ctx pushTranslateX:self.winRect.origin.x Y:self.winRect.origin.y]; // -35 A27③
    [ctx pushScaleX:DgContentScale Y:DgContentScale];
    [ctx pushTranslateX:-self.winRect.origin.x Y:-self.winRect.origin.y];
    [self drawBar];
    [self drawFloatingBar];
    [ctx popTransform]; [ctx popTransform]; [ctx popTransform];
    [ctx popOpacity];
    [ctx popTransform];
    [ctx noScissor];
    self.ui.mt.cs = DgContentScale; self.ui.mt.org = self.winRect.origin;
    [self.ui.mt flush:ctx scale:self.ui.scale];
    if (self.login.visible) {
        self.ui.mt.cs = 1.0f; // 登录对话框不随内容缩放
        [ctx pushScaleX:self.ui.scale Y:self.ui.scale];
        [ctx pushOpacity:alpha];
        [self.login draw];
        [ctx popOpacity];
        [ctx popTransform];
        [self.ui.mt flush:ctx scale:self.ui.scale];
    }
}

// ---------------------------------------------------------------- 窗口位置和大小
// [MAP] MusicScreen.kt:336 defaultWin()（v1.7.5）
- (CGRect)defaultWin { return DgB(26, 20, self.ui.lw - 52, self.ui.lh - 40); }

// [MAP] MusicScreen.kt:339-342 savedWin()（v1.7.5）
// 【用户覆盖项②】窗口 frame 与控制台卡片同源：frameProvider 存在时直接取控制台卡片 frame
//（视图点坐标→逻辑坐标），不采用源码 x26/y20/屏宽-52×屏高-40 几何；最小/钳制沿用控制台规则
//（卡片 frame 已由控制台钳制，fitWin 仅作屏幕安全钳制）。源码路径保留为无 provider 时回退。
- (CGRect)savedWin {
    if (self.frameProvider) {
        CGRect vf = self.frameProvider();
        CGFloat sc = self.ui.scale > 0 ? self.ui.scale : 1;
        // -36 R2：provider 返回 Zero/异常→记日志+强制回退直读卡片 frame（双保险）
        // -37 J20：NaN/Inf/Null 帧钳制（R-05 附注：<=0 挡不住 NaN）
        if (!isfinite(vf.origin.x) || !isfinite(vf.origin.y) || !isfinite(vf.size.width) || !isfinite(vf.size.height)
            || CGRectIsNull(vf) || CGRectIsInfinite(vf)) {
            NSLog(@"[Calenor][R2] frameProvider non-finite/null; force fallback");
            vf = self.cardFrameProvider ? self.cardFrameProvider() : CGRectZero;
        }
        if (vf.size.width <= 0 || vf.size.height <= 0) {
            if (self.cardFrameProvider) {
                CGRect cf = self.cardFrameProvider();
                if (cf.size.width > 0 && cf.size.height > 0) {
                    NSLog(@"[Calenor][R2] frameProvider zero; fallback cardFrameProvider ok (%.1fx%.1f)", cf.size.width, cf.size.height);
                    vf = cf;
                } else {
                    NSLog(@"[Calenor][R2] frameProvider AND cardFrameProvider zero; defaultWin fallback");
                }
            } else {
                NSLog(@"[Calenor][R2] frameProvider zero; no cardFrameProvider; defaultWin fallback");
            }
        }
        if (vf.size.width > 0 && vf.size.height > 0) {
            // 【覆盖 A3 修复】-32 近满屏根因：fitWin 的源码最小窗 880×480（逻辑像素）把卡片 frame 强行放大。
            // 最小/钳制沿用控制台规则（卡片 frame 已由控制台钳制），此处仅屏幕安全钳制，不做最小窗放大。
            CGFloat w = MIN(vf.size.width / sc, self.ui.lw);
            CGFloat h = MIN(vf.size.height / sc, self.ui.lh);
            CGFloat x = MIN(MAX(vf.origin.x / sc, 0), self.ui.lw - w);
            CGFloat y = MIN(MAX(vf.origin.y / sc, 0), self.ui.lh - h);
            // F5：宿主卡片 frame 已由 MenuPanel phoneScaleMenuFrame 放大，provider 链路这里只做安全钳制，
            // 不再二次 ×1.05（同一条链路只乘一次）。取证位覆盖 MenuPanel 真实放大路径。
            if (DgIsPhone()) self.frameScaleApplied = YES;
            return DgB(x, y, w, h);
        }
    }
    NSArray *f = [[CalenorConfig shared] objectForKey:@"dango_window_frame" default:nil];
    if (![f isKindOfClass:[NSArray class]] || f.count != 4) return [self phoneScaleFrame:[self defaultWin]];
    return [self phoneScaleFrame:[self fitWin:DgB([f[0] floatValue]*self.ui.lw, [f[1] floatValue]*self.ui.lh, [f[2] floatValue]*self.ui.lw, [f[3] floatValue]*self.ui.lh)]];
}
// [MAP] MusicScreen.kt:344-349 fitWin()（v1.7.5）
- (CGRect)fitWin:(CGRect)b {
    CGFloat w = MIN(MAX(b.size.width, MIN(MIN_WIN_W, self.ui.lw)), self.ui.lw);
    CGFloat h = MIN(MAX(b.size.height, MIN(MIN_WIN_H, self.ui.lh)), self.ui.lh);
    CGFloat x = MIN(MAX(b.origin.x, 0), self.ui.lw - w);
    CGFloat y = MIN(MAX(b.origin.y, 0), self.ui.lh - h);
    return DgB(x, y, w, h);
}

// R21 B1-frame：手机端面板 frame 围绕中心同比 ×1.05（与行内放大同源 1.05 口径），
// 钳制在屏幕安全区内（0..lw / 0..lh），不越界、不穿模；中心锚定避免单边漂移。
// 平板分支原样返回，frame 代码路径逐字不变。frameScaleApplied 仅 Dango 侧取证，不写共享 SelfCheck。
- (CGRect)phoneScaleFrame:(CGRect)r {
    if (!DgIsPhone() || r.size.width <= 0 || r.size.height <= 0) return r;
    const CGFloat k = 1.05f;
    CGFloat w = MIN(r.size.width * k, self.ui.lw);
    CGFloat h = MIN(r.size.height * k, self.ui.lh);
    CGFloat cx = r.origin.x + r.size.width * 0.5f;
    CGFloat cy = r.origin.y + r.size.height * 0.5f;
    CGFloat x = MIN(MAX(cx - w * 0.5f, 0.0f), self.ui.lw - w);
    CGFloat y = MIN(MAX(cy - h * 0.5f, 0.0f), self.ui.lh - h);
    self.frameScaleApplied = YES;
    return DgB(x, y, w, h);
}
// [MAP] MusicScreen.kt:351-376 grabAt()（v1.7.5）
- (DgGrab)grabAt:(int)mx my:(int)my {
    CGRect w = self.winRect;
    if (w.size.width <= 0) return DgGrabNone;
    CGFloat e = EDGE_GRAB;
    BOOL inX = mx >= w.origin.x - e && mx <= DgRight(w) + e;
    BOOL inY = my >= w.origin.y - e && my <= DgBottom(w) + e;
    if (!inX || !inY) return DgGrabNone;
    BOOL left = mx <= w.origin.x + e, right = mx >= DgRight(w) - e;
    BOOL top = my <= w.origin.y + e, bottom = my >= DgBottom(w) - e;
    if (top && left) return DgGrabTOP_LEFT;
    if (top && right) return DgGrabTOP_RIGHT;
    if (bottom && left) return DgGrabBOTTOM_LEFT;
    if (bottom && right) return DgGrabBOTTOM_RIGHT;
    if (left) return DgGrabLEFT;
    if (right) return DgGrabRIGHT;
    if (top) return DgGrabTOP;
    if (bottom) return DgGrabBOTTOM;
    if (my <= w.origin.y + MOVE_STRIP && mx >= w.origin.x + 10 + 224) return DgGrabMOVE; // :372
    return DgGrabNone;
}
// [MAP] MusicScreen.kt:378-396 beginWindowDrag()（v1.7.5；覆盖项②下宿主不路由，源码保留）
- (BOOL)beginWindowDrag:(int)mx my:(int)my {
    DgGrab g = [self grabAt:mx my:my];
    if (g == DgGrabNone) return NO;
    if (g == DgGrabMOVE) {
        int64_t now = DgNowMillis();
        if (now - self.lastMoveClick < 350) { // 双击顶部空白恢复默认
            self.lastMoveClick = 0;
            [[CalenorConfig shared] setObject:nil forKey:@"dango_window_frame"];
            return YES;
        }
        self.lastMoveClick = now;
    }
    self.grab = g;
    self.grabStart = self.winRect;
    self.grabX = mx; self.grabY = my;
    self.dragWin = self.winRect; self.hasDragWin = YES;
    return YES;
}
// [MAP] MusicScreen.kt:398-420 dragWindow()（v1.7.5）
- (void)dragWindow:(int)mx my:(int)my {
    DgGrab g = self.grab;
    if (g == DgGrabNone) return;
    CGRect s = self.grabStart;
    CGFloat dx = mx - self.grabX, dy = my - self.grabY;
    CGFloat x1 = s.origin.x, y1 = s.origin.y, x2 = DgRight(s), y2 = DgBottom(s);
    if (g == DgGrabMOVE) {
        x1 += dx; x2 += dx; y1 += dy; y2 += dy;
        CGFloat w = s.size.width, h = s.size.height;
        CGFloat x = MIN(MAX(x1, 0), self.ui.lw - w);
        CGFloat y = MIN(MAX(y1, 0), self.ui.lh - h);
        self.dragWin = DgB(x, y, w, h); self.hasDragWin = YES;
        return;
    }
    CGFloat minW = MIN(MIN_WIN_W, self.ui.lw), minH = MIN(MIN_WIN_H, self.ui.lh);
    if (g == DgGrabLEFT || g == DgGrabTOP_LEFT || g == DgGrabBOTTOM_LEFT) x1 = MIN(MAX(s.origin.x + dx, 0), x2 - minW);
    if (g == DgGrabRIGHT || g == DgGrabTOP_RIGHT || g == DgGrabBOTTOM_RIGHT) x2 = MIN(MAX(DgRight(s) + dx, x1 + minW), self.ui.lw);
    if (g == DgGrabTOP || g == DgGrabTOP_LEFT || g == DgGrabTOP_RIGHT) y1 = MIN(MAX(s.origin.y + dy, 0), y2 - minH);
    if (g == DgGrabBOTTOM || g == DgGrabBOTTOM_LEFT || g == DgGrabBOTTOM_RIGHT) y2 = MIN(MAX(DgBottom(s) + dy, y1 + minH), self.ui.lh);
    self.dragWin = DgB(x1, y1, x2 - x1, y2 - y1); self.hasDragWin = YES;
}
// [MAP] MusicScreen.kt:422-430 endWindowDrag()（v1.7.5）
- (void)endWindowDrag {
    if (self.grab != DgGrabNone && self.hasDragWin && self.ui.lw > 0 && self.ui.lh > 0) {
        CGRect w = self.dragWin;
        [[CalenorConfig shared] setObject:@[@(w.origin.x/self.ui.lw), @(w.origin.y/self.ui.lh), @(w.size.width/self.ui.lw), @(w.size.height/self.ui.lh)] forKey:@"dango_window_frame"];
    }
    self.grab = DgGrabNone;
    self.hasDragWin = NO;
}
// [MAP] MusicScreen.kt:432-439 drawWindowHints()（v1.7.5）
- (void)drawWindowHints {
    CGRect w = self.winRect;
    // 【用户覆盖项②】窗口拖拽/缩放由控制台卡片承担 → 边缘提示不显示（登记偏离）
    DgGrab hover = self.frameProvider ? DgGrabNone : (self.grab != DgGrabNone ? self.grab : [self grabAt:self.ui.mx my:self.ui.my]);
    DgSpring glow = self.edgeGlow;
    CGFloat k = MIN(1, MAX(0, DgSpringTick(&glow, (hover != DgGrabNone && hover != DgGrabMOVE) ? 1 : 0)));
    self.edgeGlow = glow;
    if (k > 0.01f) [self.ui.ctx drawShape:w style:DgShapeBorder(DgColorTransparent, DgGlassWindow.radius, 1.5f, DgC(1, 1, 1, 0.35f*k))];
}
// [MAP] MusicScreen.kt:441-469 drawWindow()（v1.7.5；常量 pad=10/sideW=224/barH=88 等原封不动）
- (void)drawWindow:(CGFloat)alpha {
    CGRect base = self.hasDragWin ? self.dragWin : [self savedWin];
    self.winRect = base;
    CGRect win = DgB(base.origin.x, base.origin.y + (1 - alpha)*12, base.size.width, base.size.height);
    DgGlassStyle ws = DgGlassWindow;
    if (self.cornerRadiusProvider) { // 【覆盖 A3】窗口圆角与控制台卡片同值
        CGFloat r = self.cornerRadiusProvider();
        if (r > 0 && self.ui.scale > 0) ws.radius = r / self.ui.scale;
    }
    // 控制台托管时外层直接复用 _card 的系统玻璃；Dango 不再叠一扇同尺寸白窗。
    if (!self.frameProvider) [self.ui.ctx drawGlass:win style:ws];
    // -35 A27③ 内容缩放档位（窗口 frame/玻璃不变）+ -35 A30 页切换 0.12s 淡入（取代源码交叉淡入，登记覆盖）
    [self.ui.ctx pushTranslateX:win.origin.x Y:win.origin.y];
    [self.ui.ctx pushScaleX:DgContentScale Y:DgContentScale];
    [self.ui.ctx pushTranslateX:-win.origin.x Y:-win.origin.y];
    [self.ui.ctx pushOpacity:self.pageFadeAlpha];

    CGFloat pad = 10;
    // R21 手机端布局重排：仅 DgIsPhone() 分支调整侧栏宽/底栏高；iPad 分支常量逐字不变。
    // R25 需求4：iPad 侧栏改按实测比例 —— 卡片宽 = 面板宽 × 17.1%（/tmp/ref2.png：440/2573）。
    // 与 CalenorDangoSidebar dgCardW 同源；side 比卡片宽 4pt（沿用原 214/210 的 4pt 让位）。
    BOOL phone = DgIsPhone();
    CGFloat sideW = (phone ? 160.0f : (win.size.width * 0.171f + 4.0f)) / self.ui.scale; // 手机 160pt（B2 收窄）
    CGFloat barH = (phone ? 58.0f : 84.0f) / self.ui.scale;   // iPad 84pt 原值；手机 58pt（B4 悬浮底栏矮一档）
    CGRect side = DgB(win.origin.x + pad, win.origin.y + pad, sideW, win.size.height - pad*2);
    CGFloat mainX = DgRight(side) + pad + 8;
    CGFloat mainW = DgRight(win) - pad - 8 - mainX;
    // 【A22 确认页→-39 W2】底栏离底抬 20pt（原 12）；圆角 25 由 Bar 侧落
    // -38 V1/D-BAR-SPAN：左缘=mainX+2（源码 MusicScreen.kt:454-455，仅内容区不压侧栏）；
    // 右缘=win.right-16pt（用户确认值保留）；A22 全窗内缩 16 作废（用户本轮否决+源码+参考图）。抬 20（-39 W2）/高 84 保留。
    CGFloat barX = mainX + 2;
    CGFloat barW = (DgRight(win) - 16 / self.ui.scale) - barX;
    CGRect barRect = DgB(barX, DgBottom(win) - 20 / self.ui.scale - barH, barW, barH); // -39 W2/D-BAR-LIFT：抬 12→20pt（Main 推定，用户可否决）
    CGRect content = DgB(mainX, win.origin.y + pad + 14, mainW, DgBottom(win) - pad - (win.origin.y + pad + 14));

    CGRect pr = self.bar.popupRect;
    self.ui.hasPopup = pr.size.width > 0; self.ui.popup = pr;
    [self.sidebar draw:side];
    self.ui.hasOccluder = YES; self.ui.occluder = barRect;
    // F3：手机端内容底部预留悬浮播放层高度（46pt）+10pt 余量，首屏末行封面/歌曲可滚动完整露出，
    // 不被底部悬浮层裁切；iPad 口径不变。（推翻此前“手机 bottomInset=10”的旧结论，按新截图证据最小修正。）
    CGFloat phoneBottomReserve = (46.0f + 10.0f) / (self.ui.scale > 0.0f ? self.ui.scale : 1.0f);
    self.ui.bottomInset = DgIsPhone() ? phoneBottomReserve : (DgBottom(content) - barRect.origin.y + 10);
    if (phone) [self notePhoneLayoutActive:@"drawWindow:geometry"]; // P0：真实绘制路径置位
    [self drawContent:content];
    self.ui.hasOccluder = NO;
    self.ui.hasPopup = NO;
    self.barRect = barRect;
    [self.ui.ctx popOpacity]; // -35 A30
    [self.ui.ctx popTransform]; [self.ui.ctx popTransform]; [self.ui.ctx popTransform]; // -35 A27③
}
// [MAP] MusicScreen.kt:471-480 drawBar()（v1.7.5；点击区域重排原样）
- (void)drawBar {
    // R21 B4：手机端关闭固定贴底栏（不再绘制、不再插入最宽 blocker）；悬浮覆盖层见 drawFloatingBar。iPad 分支原样。
    if (DgIsPhone()) { [self drawWindowHints]; return; }
    NSUInteger before = self.ui.hits.count;
    [self.bar draw:self.barRect];
    NSUInteger after = self.ui.hits.count;
    self.barHitsSnapshot = nil;
    if (after > before) {
        // R20-P5：仅一次子数组提取；命中对象池化 blocker；插入到队首，避免整表 mutableCopy/重排
        NSArray *barHits = [self.ui.hits subarrayWithRange:NSMakeRange(before, after - before)];
        [self.ui.hits removeObjectsInRange:NSMakeRange(before, after - before)];
        DgHit *blocker = [DgHit dequeueHit]; blocker.bounds = self.barRect; blocker.action = nil;
        [self.ui.hits insertObjects:barHits atIndexes:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(0, barHits.count)]];
        [self.ui.hits insertObject:blocker atIndex:barHits.count];
        // R25 修「底栏按钮点不动 / 点了会切歌」：把这一段（底栏按钮 + blocker）快照下来。
        // contentView 与 barView 是两个独立 UIView，UIKit 一帧里完全可能只调 contentView.drawRect
        // 而不调 barView.drawRect（底栏签名未变，例如进度秒数没跳）。而 pass1 开头会整表清空 ui.hits，
        // 于是那一帧里底栏命中全部消失 → 点底栏落到 first-match = 底下的列表行 → 触发切歌。
        // 宿主 drawPass:1 在清表后用这份快照重新前置，命中表从此不依赖「同一帧必须跑 pass2」。
        self.barHitsSnapshot = [self.ui.hits subarrayWithRange:NSMakeRange(0, barHits.count + 1)];
    }
    [self drawWindowHints];
}

// R21 B5/B6：手机端独立悬浮播放覆盖层（静态、不随滚动联动）。
// 锚定内容顶部封面带；只对自身元素矩形做命中，不注册为最宽 blocker；不改滚动承载/零重绘门控。iPad 不进入本方法。
- (void)drawFloatingBar {
    if (!DgIsPhone()) return;
    [self notePhoneLayoutActive:@"drawFloatingBar"]; // P0：真实悬浮层绘制路径置位
    DgUi *ui = self.ui;
    CGFloat s = self.ui.scale > 0 ? self.ui.scale : 1.0f;
    CGRect win = self.winRect;
    CGFloat pad = 12.0f / s;
    // B5：悬浮条水平范围收到主内容封面带（剔除侧栏宽），高度按半封面口径取 56pt；圆角同面板 20pt。
    CGFloat sideW = 160.0f / s;
    CGFloat bandX = win.origin.x + pad + sideW + pad + 8.0f / s;
    CGFloat bandW = DgRight(win) - pad - 8.0f / s - bandX;
    CGFloat bh = 56.0f / s;
    CGRect bar = DgB(bandX, win.origin.y + pad + 8.0f / s, bandW, bh);
    [ui card:bar color:DgCard radius:20.0f / s];

    DgTrack *t = DgPlayer.shared.shownTrack;
    // 左：当前封面 + 歌名（可截断）
    CGFloat avD = 34.0f / s;
    CGRect av = DgB(bar.origin.x + 8.0f / s, bar.origin.y + (bh - avD) / 2.0f, avD, avD);
    UIImage *cover = [DgCovers.shared trackRounded:t factor:0.15f];
    if (cover) [ui drawCover:av tex:cover radius:6.0f / s];
    CGFloat titleX = DgRight(av) + 10.0f / s;
    CGFloat titleW = bar.size.width * 0.36f;
    NSString *title = t.name ?: @"";
    [ui text:[ui trim:title maxW:titleW size:14.0f / s font:DgFontSemibold]
           x:titleX y:bar.origin.y + bh / 2.0f - 7.0f / s size:14.0f / s
        color:DgTextPrimary font:DgFontSemibold];

    // 中：上一首 / 播放暂停 / 下一首
    CGFloat cy = bar.origin.y + bh / 2.0f;
    CGFloat btn = 30.0f / s;
    CGRect prev = DgB(bar.origin.x + bar.size.width * 0.5f - btn * 1.5f, cy - btn / 2.0f, btn, btn);
    CGRect play = DgB(bar.origin.x + bar.size.width * 0.5f - btn / 2.0f, cy - btn / 2.0f, btn, btn);
    CGRect next = DgB(bar.origin.x + bar.size.width * 0.5f + btn * 0.5f, cy - btn / 2.0f, btn, btn);
    [ui icon:@"◀" cx:prev.origin.x + btn / 2.0f cy:cy size:13.0f / s color:DgTextSecondary];
    BOOL playing = (DgPlayer.shared.state == DgStatePLAYING);
    [ui icon:(playing ? @"⏸" : @"▶") cx:play.origin.x + btn / 2.0f cy:cy size:15.0f / s color:DgTextPrimary];
    [ui icon:@"▶▶" cx:next.origin.x + btn / 2.0f cy:cy size:13.0f / s color:DgTextSecondary];

    // B6：右侧受控小图标（队列 / 单曲循环 / 收藏），命中盒 28pt、图标 13pt，克制不穿模。
    CGFloat rBtn = 28.0f / s;
    CGFloat rGap = 4.0f / s;
    CGRect like = DgB(DgRight(bar) - rBtn - 8.0f / s, cy - rBtn / 2.0f, rBtn, rBtn);
    CGRect repeat = DgB(like.origin.x - rBtn - rGap, cy - rBtn / 2.0f, rBtn, rBtn);
    CGRect queue = DgB(repeat.origin.x - rBtn - rGap, cy - rBtn / 2.0f, rBtn, rBtn);
    [ui icon:@"♥" cx:like.origin.x + rBtn / 2.0f cy:cy size:14.0f / s color:DgRed];
    BOOL repeatOn = DgPlayer.shared.repeatOne;
    [ui icon:@"↻" cx:repeat.origin.x + rBtn / 2.0f cy:cy size:13.0f / s
      color:repeatOn ? DgTextPrimary : DgTextSecondary];
    [ui icon:@"≡" cx:queue.origin.x + rBtn / 2.0f cy:cy size:13.0f / s color:DgTextSecondary];

    // 元素级命中；覆盖层其余区域不注册 blocker，触点穿透到下层既有裁决。
    [ui addHit:prev key:nil action:^{ [DgPlayer.shared prev]; }];
    [ui addHit:play key:nil action:^{ [DgPlayer.shared togglePause]; }];
    [ui addHit:next key:nil action:^{ [DgPlayer.shared next]; }];
    [ui addHit:like key:nil action:^{ if (t) [DgLibrary.shared toggleLike:t]; }];
    [ui addHit:repeat key:nil action:^{ DgPlayer.shared.repeatOne = !DgPlayer.shared.repeatOne; }];
    [ui addHit:queue key:nil action:^{ [self go:DgPageQUEUE]; }];
}

- (UIImage *)backGlyphImageForPointSize:(CGFloat)pt color:(UIColor *)color {
    if (!color || !isfinite(pt) || pt <= 0) return nil;
    CGFloat r = 0, g = 0, b = 0, a = 1;
    [color getRed:&r green:&g blue:&b alpha:&a];
    CGFloat ds = [UIScreen mainScreen].scale;
    // R47：修缓存永不命中（原代码只读 backGlyphR/G/B 从不回写 → 每帧重建 UIGraphicsImageRenderer，
    // 连续落在 gridCell/frame 路径的 UIKitCore 位图分配）。现在渲染后回写 r/g/b，稳定帧零位图分配。
    if (self.backGlyph && self.backGlyphSize == pt && self.backGlyphScale == ds
        && fabs(self.backGlyphR - r) < 1e-3 && fabs(self.backGlyphG - g) < 1e-3 && fabs(self.backGlyphB - b) < 1e-3) {
        return self.backGlyph;
    }
    // pt 为逻辑单位（18pt / ui.scale）；换算到视图点后 × 屏幕 scale 渲染，避免原先 pt*ds 再乘 fmt.scale=ds 的 ds² 超采样。
    CGFloat uiSc = self.ui.scale > 0.05 ? self.ui.scale : 1.0;
    CGFloat viewPt = pt * uiSc;
    if (!isfinite(viewPt) || viewPt <= 0 || viewPt > 128.0) viewPt = 18.0;
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:viewPt weight:UIImageSymbolWeightMedium];
    UIImage *sym = [UIImage systemImageNamed:@"chevron.left" withConfiguration:cfg];
    if (!sym) return nil;
    CGSize logical = CGSizeMake(viewPt, viewPt);
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = ds; fmt.opaque = NO;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:logical format:fmt];
    UIImage *img = [renderer imageWithActions:^(UIGraphicsImageRendererContext *rc) {
        UIImage *tinted = [sym imageWithTintColor:color];
        [tinted drawInRect:CGRectMake(0, 0, viewPt, viewPt)];
    }];
    if (!img || !img.CGImage) return nil;
    self.backGlyph = img; self.backGlyphSize = pt; self.backGlyphScale = ds;
    self.backGlyphR = r; self.backGlyphG = g; self.backGlyphB = b;
    return img;
}
// R20-P2：网格副标题按 页+条目数 缓存；label/format 仅在缓存未命中时参与拼装
- (NSString *)cachedSubForPage:(DgPage)page count:(NSUInteger)count label:(NSString *)label format:(NSString *(^)(NSString *, NSUInteger))format {
    if ((NSInteger)page == self.cachedSubPage && (NSInteger)count == self.cachedSubCount && self.cachedSubText) return self.cachedSubText;
    NSString *sub = format ? format(label, count) : label;
    self.cachedSubPage = (NSInteger)page; self.cachedSubCount = (NSInteger)count; self.cachedSubText = sub;
    return sub;
}
// R51：R26 私人漫游模式选择页（Dango 原生绘制）——标题/副标题/3 核心模式卡/17 场景纯文字网格/说明。
// 点任一模式调用 CalenorMusicWorkbench launchRoamMode（与黑胶页/旧工作台共用同一套 R47 API 优化链），
// 成功后按 R26 行为直接弹黑胶唱片页。
- (void)drawRoamPage:(CGRect)area {
    DgUi *ui = self.ui;
    CGFloat x0 = area.origin.x;
    CGFloat W = area.size.width;
    if (W < 120.0) return;
    CGFloat top = area.origin.y + 4.0;
    CGFloat bottom = DgBottom(area) - ui.bottomInset - 8.0;

    NSString *cur = [[CalenorConfig shared] objectForKey:@"roam_mode" default:@"默认模式"];
    BOOL logged = [CalenorMusicAuth shared].hasSession;
    __weak typeof(self) weakSelf = self;

    [ui headerAnim:^{
        [ui text:@"私人漫游" x:x0 cy:top + 12.0 size:20 color:DgTextPrimary font:DgFontDisplay];
        [ui text:[NSString stringWithFormat:@"当前：%@ · 点模式即播并跳转黑胶", cur]
                x:x0 cy:top + 38.0 size:11 color:DgTextSecondary font:DgFontSemibold];
    }];

    if (!logged) {
        NSString *hint = @"私人漫游需要登录：点左下角头像登录";
        [ui text:hint x:x0 cy:top + 92.0 size:13 color:DgTextSecondary font:DgFontMedium];
        return;
    }

    // R92：私人漫游同步液态玻璃与全局强调色（DgRed），不再用单独一套扁平卡片和蓝色。
    DgContext *ctx = ui.ctx;
    DgColor accent = DgRed;
    CGFloat y = top + 64.0;
    NSArray<NSString *> *cores = [CalenorMusicWorkbench roamCoreModes];
    for (NSString *mode in cores) {
        if (y + 58.0 > bottom) break;
        CGRect card = DgB(x0, y, W, 58.0);
        BOOL active = [cur isEqualToString:mode];
        BOOL hov = [ui hover:card];
        DgGlassStyle cardGlass = DgGlassDefault();
        cardGlass.radius = 14.0;
        [ctx drawGlass:card style:cardGlass material:CalenorThemeMaterialSettingsBlock];
        if (hov && !active) {
            [ctx drawShape:card style:DgShape(DgColorA(DgCardHover, 0.45f), 14.0)];
        }
        if (active) {
            // R123：开了液态玻璃后选中态与收藏歌单当前曲一致，用半透明高亮玻璃，不再红色块+红描边（默认高亮柔和不过亮）。
            if (DgGlassBackendEnabled) {
                DgGlassStyle selGlass = DgGlassSelection;
                selGlass.radius = 14.0;
                [ctx drawGlass:card style:selGlass material:2];
            } else {
                [ctx drawShape:card style:DgShape(DgColorA(accent, 0.10f), 14.0)];
                [ctx drawShape:card style:DgShapeBorder(DgColorTransparent, 14.0, 1.2, DgColorA(accent, 0.60f))];
            }
        }
        [ui text:mode x:x0 + 16.0 cy:y + 20.0 size:15 color:(active ? accent : DgTextPrimary) font:DgFontSemibold];
        [ui text:[CalenorMusicWorkbench roamModeDesc:mode] x:x0 + 16.0 cy:y + 40.0 size:11 color:DgTextSecondary font:DgFontRegular];
        NSString *m = mode;
        [ui addHit:card key:nil action:^{ [weakSelf roamModeChosen:m]; }];
        y += 66.0;
    }

    y += 4.0;
    if (y + 16.0 <= bottom) {
        [ui text:@"场景模式" x:x0 cy:y + 8.0 size:12 color:DgTextSecondary font:DgFontSemibold];
    }
    y += 26.0;
    NSArray<NSString *> *scenes = [CalenorMusicWorkbench roamSceneModes];
    CGFloat pad = 12.0;
    CGFloat chipW = (W - pad * 4.0) / 5.0;
    CGFloat chipH = 46.0;
    for (NSUInteger i = 0; i < scenes.count; i++) {
        NSUInteger row = i / 5, col = i % 5;
        CGFloat cy0 = y + (chipH + pad) * row;
        if (cy0 + chipH > bottom) break;
        CGRect chip = DgB(x0 + (chipW + pad) * col, cy0, chipW, chipH);
        BOOL active = [cur isEqualToString:scenes[i]];
        BOOL hov = [ui hover:chip];
        DgGlassStyle chipGlass = DgGlassDefault();
        chipGlass.radius = 12.0;
        [ctx drawGlass:chip style:chipGlass material:CalenorThemeMaterialSettingsBlock];
        if (hov && !active) {
            [ctx drawShape:chip style:DgShape(DgColorA(DgCardHover, 0.40f), 12.0)];
        }
        if (active) {
            if (DgGlassBackendEnabled) {
                DgGlassStyle selChip = DgGlassSelection;
                selChip.radius = 12.0;
                [ctx drawGlass:chip style:selChip material:2];
            } else {
                [ctx drawShape:chip style:DgShape(DgColorA(accent, 0.10f), 12.0)];
                [ctx drawShape:chip style:DgShapeBorder(DgColorTransparent, 12.0, 1.1, DgColorA(accent, 0.55f))];
            }
        }
        NSString *title = scenes[i];
        [ui text:title cx:chip.origin.x + chip.size.width * 0.5f cy:chip.origin.y + chip.size.height * 0.5f
                size:13 color:(active ? accent : DgTextPrimary) font:DgFontMedium];
        [ui addHit:chip key:nil action:^{ [weakSelf roamModeChosen:title]; }];
    }
    NSUInteger rows = (scenes.count + 4) / 5;
    y += rows * (chipH + pad) + 6.0;
    (void)y; // R92：底部注释小字不再绘制
}

- (void)roamModeChosen:(NSString *)mode {
    if (mode.length == 0) return;
    if (![CalenorMusicAuth shared].hasSession) {
        [CalenorToastView showToast:@"私人漫游需要登录：点左下角头像登录" isError:YES];
        return;
    }
    [CalenorToastView showToast:[NSString stringWithFormat:@"%@ · 准备中…", mode] isError:NO];
    __weak typeof(self) weakSelf = self;
    [CalenorMusicWorkbench launchRoamMode:mode completion:^(BOOL ok) {
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) return;
            if (ok) {
                [CalenorToastView showToast:[NSString stringWithFormat:@"私人漫游·%@ 已开始", mode] isError:NO];
                [[CalenorVinylPlayerPopup shared] show];
            } else {
                [CalenorToastView showToast:[NSString stringWithFormat:@"%@启动失败，换个模式或稍后再试", mode] isError:YES];
            }
        });
    }];
}

// [MAP] MusicScreen.kt:482-520 drawContent()（v1.7.5）
- (void)drawContent:(CGRect)area {
    NSString *foot = DgI18nMessage([DgLibrary shared].status);
    DgUi *ui = self.ui;
    if (foot.length) [ui text:[ui trim:foot maxW:area.size.width size:10 font:DgFontSemibold] x:area.origin.x y:DgBottom(area) - ui.bottomInset - 13 size:10 color:DgRed font:DgFontSemibold];
    CGRect body = DgB(area.origin.x, area.origin.y, area.size.width, area.size.height - (foot.length ? 18 : 4));
    self.grid.area = CGRectZero;
    self.tracks.area = CGRectZero;
    self.settings.area = CGRectZero;
    self.artistPage.area = CGRectZero;

    DgScreenState *s = [DgScreenState shared];
    // R20-P2：页签名用标量/字符串比较，仅在变化时才拼 pageKey 串并触发 onPageChanged
    NSString *aid = s.artist.aid ?: @"";
    NSString *aname = s.artist.name ?: @"";
    NSString *query = s.lastQuery ?: @"";
    BOOL pageChanged = (s.page != self.lastContentPage || s.opened.pid != self.lastContentPid
        || ![query isEqualToString:self.lastContentQuery]
        || ![aid isEqualToString:self.lastContentArtistAid]
        || ![aname isEqualToString:self.lastContentArtistName]);
    if (pageChanged) {
        self.lastContentPage = s.page;
        self.lastContentPid = s.opened.pid;
        self.lastContentQuery = query;
        self.lastContentArtistAid = aid;
        self.lastContentArtistName = aname;
        self.pageKey = [NSString stringWithFormat:@"%ld|%lld|%@|%@|%@|%@", (long)s.page, s.opened.pid, query, @"netease", aid, aname];
        ui.pageAt = DgNowMillis();
        [self.tracks onPageChanged];
    }
    switch (s.page) {
        case DgPageHOME: {
            NSArray<DgPlaylist *> *rec = [DgLibrary shared].recommend;
            NSArray<DgPlaylist *> *items = (!rec || rec.count == 0) ? [DgLibrary shared].playlists : rec;
            NSString *label = (!rec || rec.count == 0) ? DgI18nText(@"Your playlists") : DgI18nText(@"Recommended playlists");
            NSString *sub = [self cachedSubForPage:DgPageHOME count:items.count label:label format:^(NSString *l, NSUInteger n) {
                return [NSString stringWithFormat:@"%@ · %lu", l, (unsigned long)n];
            }];
            // B3：侧栏头部已显示品牌标 "Calenor"；手机端正文区不再重复画主页标题，避免双标题。iPad 原值不变。
            NSString *homeTitle = DgIsPhone() ? @"" : DgI18nText(@"Welcome to Calenor");
            [self.grid draw:body title:homeTitle sub:sub items:items loading:([DgLibrary shared].recommendLoading && items.count == 0)];
            // R110：主页右上角“换一批”刷新入口（不显示说明小字）
            {
                CGFloat bsw = 1.0f / ui.scale;
                CGRect rb = DgB(CGRectGetMaxX(body) - 76.0f * bsw, body.origin.y + 2.0f * bsw, 70.0f * bsw, 30.0f * bsw);
                [ui text:@"换一批" x:rb.origin.x + 8.0f * bsw cy:CGRectGetMidY(rb) size:13.0f * bsw
                     color:DgColorA(DgTextPrimary, [ui hover:rb] ? 1.0f : 0.72f) font:DgFontSemibold];
                [ui addHit:rb key:nil action:^{
                    [CalenorUISfx play:CalenorSfxPage];
                    [[DgLibrary shared] refreshRecommend];
                }];
            }
            break;
        }
        case DgPageCHARTS: {
            CFTimeInterval chartBegin121=CACurrentMediaTime();
            NSArray<DgPlaylist *> *c = [DgLibrary shared].charts ?: @[];
            [self.grid draw:body title:DgI18nText(@"Charts") sub:DgI18nFormat(@"%d charts", (int)c.count) items:c loading:[DgLibrary shared].chartsLoading];
            CalenorPerfAreaRecord(CalenorPerfAreaChartsBuild,"grid.build",(CACurrentMediaTime()-chartBegin121)*1000);
            break;
        }
        case DgPagePARTY: {
            [ui itemAnim:0 block:^{ [self.party draw:DgB(body.origin.x, body.origin.y, body.size.width, body.size.height - ui.bottomInset)]; }];
            break;
        }
        case DgPageSETTINGS: [self.settings draw:body]; break;
        case DgPageARTIST: [self.artistPage draw:body]; break;
        case DgPageROAM: [self drawRoamPage:body]; break; // R51：R26 私人漫游模式页
        // 【用户覆盖项①】账号歌单/收藏歌单：复用源码 GridPage.draw（:509 同构调用），条目按 owned 过滤
        case DgPageOWNED:
        case DgPageCOLLECTED: {
            BOOL owned = (s.page == DgPageOWNED);
            NSMutableArray<DgPlaylist *> *items = [NSMutableArray array];
            for (DgPlaylist *p in [DgLibrary shared].playlists) if (p.owned == owned) [items addObject:p];
            NSString *sub = [self cachedSubForPage:s.page count:items.count label:(owned ? @"账号歌单" : @"收藏歌单") format:^(NSString *l, NSUInteger n) {
                return [NSString stringWithFormat:@"%lu 个歌单", (unsigned long)n];
            }];
            [self.grid draw:body title:(owned ? @"账号歌单" : @"收藏歌单")
                        sub:sub
                      items:items loading:([DgLibrary shared].playlistsLoading && items.count == 0)];
            break;
        }
        default: [self.tracks draw:body]; break;
    }
    // 【覆盖 A10/A16 + -35 B9】常驻返回：右上角单图标，与工作台同源 chevron.left SF Symbol；
    // 无胶囊、无文字；44pt 命中盒与 host.back 裁决不变。R20-P5：符号渲染一次缓存为位图，按 tint/尺寸/scale 失效，每帧只 drawImage。
    CGFloat bs = 1.0f / self.ui.scale;
    CGFloat bcx = DgRight(area) - 18 * bs, bcy = area.origin.y + 18 * bs;
    // R27 R2（用户定稿）：返回按钮统一成 < / > 且「稍微小一点点」→ 字形 20pt → 18pt。
    // 命中盒仍是 44pt（下面 hb），只缩字形不缩可点区域，点击手感不变。
    CGFloat gsize = 18.0f * bs;
    UIColor *backTint = [CalenorTheme shared].accentColor ?: [UIColor labelColor];
    UIImage *backGlyph = [self backGlyphImageForPointSize:gsize color:backTint];
    [ui.ctx drawImage:DgB(bcx - gsize / 2.0f, bcy - gsize / 2.0f, gsize, gsize) image:backGlyph];
    CGRect hb = DgB(bcx - 22 * bs, bcy - 22 * bs, 44 * bs, 44 * bs);
    self.backHitBox = hb;
    [ui addHit:hb key:@"host.back" action:^{ [self goBackOrHome]; }];
    // R21 B13：手机端刷新按钮移到返回键左侧（等大 44pt 命中盒）；iPad 不加，host.back 裁决顺序不变。
    if (DgIsPhone()) {
        CGRect rb = DgB(bcx - 44.0f * bs, bcy - 22.0f * bs, 44.0f * bs, 44.0f * bs);
        [ui icon:@"↻" cx:rb.origin.x + 22.0f * bs cy:bcy size:16.0f * bs color:DgTextSecondary];
        [ui addHit:rb key:@"dango.refresh" action:^{
            [CalenorUISfx play:CalenorSfxClick];
            [[DgLibrary shared] refreshAll];
        }];
    }
}

// ---------------------------------------------------------------- 事件
// [MAP] MusicScreen.kt:524-561 mouseClicked()（v1.7.5；键盘/热键路径 iOS 不可达 → 差异点 D-KEY；身份比较用 key）
- (void)mouseClicked:(int)mouseButton {
    if (self.closingAt != 0 || self.closed) return;
    CalenorPanelPerfActivityBegin(); // R32：点击拉起自采样窗口
    CalenorPanelPerfScopeEnter(CalenorPanelPerfTagClickRoute);
    int mx = self.ui.mx, my = self.ui.my;
    self.lastHitKey = mouseButton == 0 ? @"tap" : @"back";
    // R107：所有早退路径都必须配对 Exit，否则 clickRoute 作用域槽位泄漏、后续分段账本失真。
    if (self.login.visible) { [self.login mouseClicked:mx my:my button:mouseButton]; CalenorPanelPerfScopeExit(CalenorPanelPerfTagClickRoute); return; }
    if (mouseButton == 0 && !self.frameProvider && [self beginWindowDrag:mx my:my]) { CalenorPanelPerfScopeExit(CalenorPanelPerfTagClickRoute); return; } // :532（覆盖项②：窗口拖拽由控制台承担）
    if (mouseButton == 0 && [self.settings resetKeyAt:mx my:my]) { CalenorPanelPerfScopeExit(CalenorPanelPerfTagClickRoute); return; }
    if ([self.settings bindMouse:mouseButton]) { CalenorPanelPerfScopeExit(CalenorPanelPerfTagClickRoute); return; }
    if (mouseButton == 1 || mouseButton == 3) { [self goBack]; CalenorPanelPerfScopeExit(CalenorPanelPerfTagClickRoute); return; } // 右键/侧键返回（宿主双指轻点等价）
    if (mouseButton != 0) { CalenorPanelPerfScopeExit(CalenorPanelPerfTagClickRoute); return; }
    if ([self.bar mouseDown:mx my:my]) { CalenorPanelPerfScopeExit(CalenorPanelPerfTagClickRoute); return; }
    if ([self.tracks scrollbarDown:mx my:my]) { CalenorPanelPerfScopeExit(CalenorPanelPerfTagClickRoute); return; }
    // -42 R13 A2：收集全部命中后按优先级裁决 host.back > blocker(barRect 空 action) > 其余 first-match；
    // blocker 底栏遮挡语义保留（barRect 内仍 blocker/底栏优先，防穿透）；不再 first-match break。
    // R21 音效收口：命中表是自绘 UI 的唯一入口，这里给"动作内部没发声"的命中统一补一声 Click。
    //
    // R25 修「底栏按钮看得见但点不动」：
    // 原优先级是 host.back > blockerHit > firstHit，而 blocker 的矩形就是整个 barRect（包住所有底栏按钮），
    // 于是点底栏任何位置都被 blocker 抢先 → blocker.action 为 nil → 什么都不发生，暂停/上一首/下一首全部失效。
    // 修法：真实命中（firstHit，底栏按钮排在命中表最前，天然压过列表行）优先于 blocker；
    // blocker 只在「底栏空白处、没有任何真实命中」时生效，用来吞掉点击、防止穿透到下面的歌曲行。
    NSTimeInterval sfxMark = [CalenorUISfx now];
    DgHit *hit = nil, *backHit = nil, *blockerHit = nil, *firstHit = nil;
    NSUInteger winnerIdx = NSNotFound, backIdx = NSNotFound, blockerIdx = NSNotFound, firstIdx = NSNotFound;
    CalenorPanelPerfScopeEnter(CalenorPanelPerfTagRouteResolve); // P0-3：命中表裁决段
    CalenorPerfTouchStage(1); // DeepDiag：命中裁决阶段
    for (NSUInteger i = 0; i < self.ui.hits.count; i++) {
        DgHit *h = self.ui.hits[i];
        if (!DgContainsInt(h.bounds, mx, my)) continue;
        if ([h.key isEqualToString:@"host.back"]) { if (!backHit) { backHit = h; backIdx = i; } continue; }
        if (!h.action && CGRectEqualToRect(h.bounds, self.barRect)) { if (!blockerHit) { blockerHit = h; blockerIdx = i; } continue; }
        if (!firstHit) { firstHit = h; firstIdx = i; } // 第一个真实命中（底栏按钮在表首，压过列表行）
    }
    if (backHit) { hit = backHit; winnerIdx = backIdx; }
    else if (firstHit) { hit = firstHit; winnerIdx = firstIdx; }      // 真实命中优先：底栏按钮不再被 blocker 吞掉
    else if (blockerHit) { hit = blockerHit; winnerIdx = blockerIdx; } // 底栏空白处：吞掉点击，不穿透到列表
    else { hit = nil; winnerIdx = NSNotFound; }
    CalenorPanelPerfScopeExit(CalenorPanelPerfTagRouteResolve);
    // back_hit 取证快照（裁决后回填；首页返回 action_invoked=YES 但无跳转属预期，见 goBackOrHome）
    CalenorPanelPerfScopeEnter(CalenorPanelPerfTagPagePrepare); // P0-3：页面状态/焦点/过滤准备段
    self.backHitSampled = YES;
    self.backHitBoxInside = DgContainsInt(self.backHitBox, mx, my);
    self.backHitWinnerKey = hit.key ?: @"";
    self.backHitWinnerIndex = (NSInteger)winnerIdx;
    self.backHitActionNonNull = (hit.action != nil);
    self.backHitMx = mx; self.backHitMy = my;
    [self.settings onClickElsewhere:hit];
    if (!hit || ![hit.key isEqualToString:@"sidebar.search"]) self.sidebar.searchFocused = NO;
    if (!hit || ![self.sidebar isMenuHitKey:hit.key]) self.sidebar.menuOpen = NO;
    if (!hit || ![hit.key isEqualToString:@"tracks.filter"]) self.tracks.filterFocused = NO;
    if (!hit || ![hit.key isEqualToString:@"party.code"]) self.party.codeFocused = NO;
    if (!hit || ![hit.key isEqualToString:@"party.proxy"]) [self.party commitProxy];
    CalenorPanelPerfScopeExit(CalenorPanelPerfTagPagePrepare);
    CalenorPanelPerfScopeEnter(CalenorPanelPerfTagRouteAction); // P0-3：命中动作闭包执行段
    CalenorPerfTouchStage(2); // DeepDiag：路由动作阶段
    CFAbsoluteTime __actT0 = CACurrentMediaTime(); // R107：点击动作耗时定位（慢动作直接落一行，带页面/命中 key）
    if (hit.action) { hit.action(); self.backHitInvoked = YES; } else { self.backHitInvoked = NO; }
    double __actMs = (CACurrentMediaTime() - __actT0) * 1000.0;
    self.lastHitKey = hit.key.length ? hit.key : (hit.action ? @"tap" : @"blank");
    if (__actMs >= 20.0) {
        NSLog(@"[Calenor][R107] clickAction page=%s key=%s ms=%.1f",
              DgPagePerfKey(DgScreenState.shared.page), self.lastHitKey.UTF8String ?: "tap", __actMs);
    }
    CalenorPanelPerfScopeExit(CalenorPanelPerfTagRouteAction);
    CalenorPanelPerfScopeExit(CalenorPanelPerfTagClickRoute);
    if (hit) [CalenorUISfx playClickIfSilentSince:sfxMark]; // R21：动作里没发声的命中补 Click（重复点按也各有声）
}
// [MAP] MusicScreen.kt:564-575 mouseDragged()
- (void)mouseDragged {
    if (self.closingAt != 0 || self.closed) return;
    if (self.grab != DgGrabNone) { [self dragWindow:self.ui.mx my:self.ui.my]; return; }
    if (self.tracks.sbDragging) { [self.tracks scrollbarDrag:self.ui.my]; return; }
    if (!self.login.visible) [self.bar mouseDrag:self.ui.mx my:self.ui.my];
}
// [MAP] MusicScreen.kt:577-583 mouseReleased()
- (void)mouseReleased {
    [self endWindowDrag];
    [self.bar mouseUp];
    [self.tracks scrollbarUp];
    [self.settings stopDrag];
}
// [MAP] MusicScreen.kt:586-600 scroll()（v1.7.5；ctrlDown 恒 NO；触控滚动由宿主换算 wheel）
- (void)scrollWheel:(int)wheel atX:(int)x y:(int)y {
    if (self.closingAt != 0 || self.closed) return;
    if (wheel == 0 || self.login.visible) return;
    CalenorPanelPerfActivityBegin(); // R32 面板自采样：滚轮滚动拉起 1s 窗口
    int lx = x, ly = y; // 宿主已换算逻辑坐标
    int step = (wheel > 0 ? -3 : 3);
    if (DgContainsInt(self.settings.area, lx, ly)) { [self.settings scroll:wheel]; return; }
    if (DgContainsInt(self.sidebar.listArea, lx, ly)) { [self.sidebar scrollBy:step]; return; }
    if (DgContainsInt(self.grid.area, lx, ly)) { [self.grid scroll:wheel]; return; }
    if (DgContainsInt(self.artistPage.area, lx, ly)) { [self.artistPage scroll:wheel]; return; }
    if (DgContainsInt(self.tracks.area, lx, ly)) { [self.tracks scroll:wheel rows:step]; return; }
}
// 触控按下即启动的拖动路径（windowDrag/bar.mouseDown/scrollbarDown），宿主在移动阈值处调用
- (BOOL)pressDragStart:(int)mx my:(int)my {
    if (!self.frameProvider && [self beginWindowDrag:mx my:my]) return YES; // 覆盖项②：窗口拖拽由控制台承担
    if ([self.bar mouseDown:mx my:my]) return YES;
    if ([self.tracks scrollbarDown:mx my:my]) return YES;
    return NO;
}
@end

// ================================================================ 宿主视图（锻锤·iOS 适配）
// 分层：glassHostA（pass1 玻璃）< contentView（pass1 绘制）< glassHostB（pass2 玻璃）< barView（pass2 绘制）
// 玻璃底层 = 项目自有毛玻璃 CalenorTheme applyGlassToPanel:（ui_glass_on）；tint/圆角/层级/时序按源码槽参数保留。
// P0 第六轮：原生行/单元视图（复用池；封面 UIImageView + 标题/副标题 UILabel；高亮走 UIView 背景，零 CG）
@interface DgNativeCell : UIView
@property (nonatomic, strong) UIImageView *cover;
@property (nonatomic, strong) UILabel *title;
@property (nonatomic, strong) UILabel *subtitle;
@property (nonatomic, copy, nullable) void (^onTap)(void);
- (void)setHighlighted:(BOOL)h;
@end
@implementation DgNativeCell
- (instancetype)initWithFrame:(CGRect)frame {
    if (self = [super initWithFrame:frame]) {
        self.backgroundColor = [UIColor clearColor];
        self.userInteractionEnabled = YES;
        _cover = [[UIImageView alloc] init];
        _cover.contentMode = UIViewContentModeScaleAspectFill;
        _cover.clipsToBounds = YES;
        _title = [[UILabel alloc] init];
        _title.font = DgLabelFont(DgFontRegular, 14.0);
        _title.textColor = [UIColor whiteColor];
        _title.numberOfLines = 1;
        _subtitle = [[UILabel alloc] init];
        _subtitle.font = DgLabelFont(DgFontRegular, 11.0);
        _subtitle.textColor = [UIColor colorWithWhite:1.0 alpha:0.6];
        _subtitle.numberOfLines = 1;
        [self addSubview:_cover]; [self addSubview:_title]; [self addSubview:_subtitle];
        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(cellTap)];
        [self addGestureRecognizer:tap];
    }
    return self;
}
- (void)cellTap { if (self.onTap) self.onTap(); }
- (void)setHighlighted:(BOOL)h {
    self.backgroundColor = h ? [UIColor colorWithWhite:1.0 alpha:0.12] : [UIColor clearColor];
}
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event { CalenorPerfTouchStage(0); [self setHighlighted:YES]; [super touchesBegan:touches withEvent:event]; }
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event { [self setHighlighted:NO]; [super touchesEnded:touches withEvent:event]; }
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event { [self setHighlighted:NO]; [super touchesCancelled:touches withEvent:event]; }
@end

@interface CalenorDangoContentView : UIView
@property (nonatomic, weak) CalenorDangoMusicView *host;
@property (nonatomic) NSInteger pass;
@end

@class DgGlassPanelView;
@interface CalenorDangoMusicView () <UIScrollViewDelegate> {
    double _scrollRing[256]; // -43 R20：滚动会话帧间隔环形缓冲（标量，无每帧对象分配）
}
- (void)drawPass:(NSInteger)pass context:(CGContextRef)cg;
- (void)recordDrawPass:(NSInteger)pass us:(double)us; // -43 R20：单 pass µs 耗时记录
@property (nonatomic, strong, readwrite) DgScreen *screen;
@property (nonatomic, strong) UIView *glassHostA;
@property (nonatomic, strong, readwrite) UIView *bgView;      // -37 F2：窗口背景静态层（封面模糊+外 veil），位于 glassHostA 之下
@property (nonatomic, copy) NSString *bgKey; // -37 F3：背景缓存键（cover|尺寸）
@property (nonatomic, strong) CalenorDangoContentView *contentView;
@property (nonatomic, strong) UIView *glassHostB;
@property (nonatomic, strong) CalenorDangoContentView *barView;
// P0 第五轮：文字 UILabel 覆盖层（chrome 文字挂宿主；行/网格文字后续随原生行视图进 scrollView）
// R25 修「底栏透明穿模」：文字层必须按 pass 拆成两层，且 pass1 那层必须夹在 contentView 与
// glassHostB 之间。病根：原来 pass1（列表）与 pass2（底栏）的文字标签全都加进同一个 _textLayer，
// 而 _textLayer 挂在最顶上（高于 glassHostB 的底栏玻璃与 barView）→ 列表行文字直接画在底栏背景之上，
// 表现为「底栏是透明的、列表内容透上来」（实机照片 /tmp/photo_ok.png：紫华的寂静/半沙漠/Last Day 压在底栏上）。
@property (nonatomic, strong) UIView *textLayer;    // pass1（内容区）文字层，位于 glassHostB 之下
@property (nonatomic, strong) UIView *textLayerB;   // pass2（底栏）文字层，位于 barView 之上
@property (nonatomic, strong) NSMutableArray<UILabel *> *textLabelPool;
// R30-A：文字槽位 diff 键改 uint64 标量（NSNumber 包裹），不在每帧 draw 链路拼 5 字段 NSString。
@property (nonatomic, strong) NSMutableArray<NSNumber *> *textLabelHash;
// R25 修②：底栏（pass2）专用文字池，与内容区（pass1）互不覆盖
@property (nonatomic, strong) NSMutableArray<UILabel *> *textLabelPoolB;
@property (nonatomic, strong) NSMutableArray<NSNumber *> *textLabelHashB;
@property (nonatomic) NSInteger labelNonemptyCountB;
@property (nonatomic) NSInteger labelVisibleCountB;
@property (nonatomic) NSUInteger hitsAfterPass1; // R25 修②：pass1 结束时的命中数，pass2 只保留这一段
                                               // R25 修隐患：初值 NSUIntegerMax = 「边界未知」，见 drawPass:
// P0 第六轮：原生内容容器（挂进真 proxyScroll）+ 复用单元池 + 布局遍命中快照
@property (nonatomic, strong) UIView *nativeContent;
@property (nonatomic, strong) NSMutableArray<DgNativeCell *> *cellPool;
@property (nonatomic, copy) NSArray<DgHit *> *cachedHits;
@property (nonatomic, copy) NSString *layoutKey;
@property (nonatomic, strong) UILabel *statusLabel; // 空/加载/错态静态覆盖层（状态变化才更新）
// R21 B8：头部随滚动折叠系数（0=完整，1=折叠）。仅写原生覆盖层 alpha，不触发 contentView CG 重绘。
@property (nonatomic) CGFloat headerCollapse, lastHeaderCollapse;
@property (nonatomic, strong) CADisplayLink *link;
@property (nonatomic) CGPoint lastTouch;
@property (nonatomic) CGSize lastLayoutSize; // R34：bounds 变化强制置脏重绘
@property (nonatomic) CGPoint touchStart;
@property (nonatomic) CGPoint lastScrollPoint; // 【B2】逐次 delta 基准
@property (nonatomic) CGFloat scrollV;         // 【-34 SCROLL】手指速度 pt/ms（指数平滑）
@property (nonatomic) NSTimeInterval lastScrollTime;
@property (nonatomic, strong, readwrite) NSMutableArray *glassPoolA;
@property (nonatomic, strong, readwrite) NSMutableArray *glassPoolB;
@property (nonatomic) double perfPrep, perfPass1, perfPass2; // 【B4/B8】帧预算埋点（ms 累计）
@property (nonatomic) NSInteger perfFrames;
@property (nonatomic) NSInteger perfFramesPrep, perfFramesPass1; // -37 J9：三阶段独立分母
@property (nonatomic) long long hbTrackId; @property (nonatomic) NSUInteger hbDecode; // -37 J8
// -43 R14：idle 唤醒缺口取证——推荐/榜单计数与加载翻转、变体封面就绪计数
@property (nonatomic) NSUInteger hbVariantReady; @property (nonatomic) NSInteger hbRecCount, hbChartCount;
@property (nonatomic) BOOL hbRecLoad, hbChartLoad;
@property (nonatomic) BOOL touching, moved, dragMode, twoFinger;
@property (nonatomic) CGFloat scrollAccum;
@property (nonatomic, strong) UITextField *inputField;
@property (nonatomic) NSInteger inputTarget; // 0=无 1=搜索 2=筛选
@property (nonatomic) CGFloat lastAlpha;
// -43 R16：代理 ScrollView 与卡顿取证
@property (nonatomic, strong) UIScrollView *proxyScroll;
@property (nonatomic, assign) CGFloat proxyContentOffsetY;
@property (nonatomic) NSTimeInterval lastFrameTime;
@property (nonatomic) NSInteger droppedFrames;
@property (nonatomic) NSInteger dirtyFullFrames, dirtyPartialFrames;
@property (nonatomic) NSInteger idlePauseEnters, idlePauseExits;
@property (nonatomic) BOOL wasPaused;
@property (nonatomic) NSTimeInterval lastFrameTickMs;
@property (nonatomic, strong) UILabel *diagnosticLabel;
// -43 R20：滚动会话取证（标量累加；非滚动期零开销、不新增每帧对象分配）
@property (nonatomic) BOOL scrollSessionActive;
@property (nonatomic) NSInteger scrollFrames;
@property (nonatomic) NSInteger scrollDropped;
@property (nonatomic) NSUInteger scrollRingCount;
@property (nonatomic) NSUInteger scrollRingHead;
@property (nonatomic) CGFloat scrollMainThreadMaxMs;
@property (nonatomic) CGFloat scrollPrepSumMs;
@property (nonatomic) CGFloat scrollPass1SumMs;
@property (nonatomic) CGFloat scrollPass2SumMs;
@property (nonatomic) NSUInteger scrollCoverDeriveBase;
// P0 第五轮：滚动会话内 offset 变化触发的 CG 重绘次数（目标稳态应为 0；现行即时路径仍 >0，作真机对比 _console 的证据）
@property (nonatomic) NSInteger scrollRedrawPerOffsetChange;
// P0 第五轮：文字覆盖层运行时取证——绑定非空字符串数 / 实际可见数（window!=nil、alpha>0、未隐藏、落在宿主框内）
@property (nonatomic) NSInteger labelNonemptyCount;
@property (nonatomic) NSInteger labelVisibleCount;
// -43 R20：双 pass 绘制耗时（µs；last/max/mean）
@property (nonatomic) CGFloat drawPass1UsLast, drawPass1UsMax, drawPass1UsSum;
@property (nonatomic) CGFloat drawPass2UsLast, drawPass2UsMax, drawPass2UsSum;
@property (nonatomic) NSInteger drawPass1Frames, drawPass2Frames;
@property (nonatomic) CGFloat drawGlassUsLast; // P0 第四轮：syncGlass 段 µs（last）
@property (nonatomic) BOOL diagCachedEnabled;
// R20-P5：背景层标量签名缓存（避免每帧拼 bgKey 串/重复写 layer 属性）
@property (nonatomic) long long bgTrackId;
@property (nonatomic) CGFloat bgWinW, bgWinH, bgVeil, bgLastDs, bgLastRadius, bgLastContentsScale;
@property (nonatomic) NSUInteger bgUrlHash;
@property (nonatomic) CGRect bgLastFrame;
@end

@implementation CalenorDangoContentView
- (void)drawRect:(CGRect)rect {
    CalenorDangoMusicView *host = self.host;
    if (!host) return;
    NSTimeInterval t0 = CACurrentMediaTime(); // -43 R20：µs 级单 pass 绘制耗时取证
    [host drawPass:self.pass context:UIGraphicsGetCurrentContext()];
    double us = (CACurrentMediaTime() - t0) * 1000000.0;
    CalenorPerfAreaRecord(CalenorPerfAreaUIKitDraw,"drawRect.inclusive",us*.001);
    [host recordDrawPass:self.pass us:us];
}
@end

// 【B1/A2/B4/B8】玻璃面板视图：池化复用 + 圆角传递到内层模糊 + 按变化写入（不每帧重建/重设背景色）。
// A2 浅色：移除翻译层深色 veil（-32 深色观感来源），底层=项目浅白毛玻璃原值，tint 保留源码原值。
@interface DgGlassPanelView : UIView
@property (nonatomic) CGFloat lastRadius;
@property (nonatomic) uint32_t lastTintKey;
@property (nonatomic) uint32_t lastShadowKey;
@property (nonatomic) BOOL lastGlassOn;
@property (nonatomic) NSInteger lastMaterial;
@property (nonatomic) uint64_t lastAppearanceHash;
@end
@implementation DgGlassPanelView @end

// R32 判决性对照：延迟探针方块。仅 panel_static_shell + panel_latency_probe 同时开启时挂入。
// 拖动时把「触摸事件时刻 → 手势回调内画面位移」的差值打到方块上一行小字：≤50ms 显示 OK，>50ms 显示数值。
// 标签只在拖动变化时写一次，不进帧循环；除拖动回调外零常驻开销。
@interface CalenorLatencyProbeView : UIView
@end
@implementation CalenorLatencyProbeView {
    CALayer *_box;
    CATextLayer *_label;
    CGPoint _dragStart;
    CGPoint _viewStart;
    NSTimeInterval _touchTs;
}
- (instancetype)initWithFrame:(CGRect)frame {
    if (self = [super initWithFrame:frame]) {
        self.backgroundColor = [UIColor clearColor];
        _box = [CALayer layer];
        _box.frame = self.bounds;
        _box.backgroundColor = [UIColor colorWithRed:0.30 green:0.55 blue:1.00 alpha:0.90].CGColor;
        _box.cornerRadius = 10.0;
        [self.layer addSublayer:_box];
        _label = [CATextLayer layer];
        _label.fontSize = 11.0;
        _label.foregroundColor = [UIColor whiteColor].CGColor;
        _label.alignmentMode = kCAAlignmentCenter;
        _label.frame = CGRectMake(0.0, self.bounds.size.height - 20.0, self.bounds.size.width, 16.0);
        [self.layer addSublayer:_label];
        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(pan:)];
        pan.cancelsTouchesInView = NO; // 保留 touchesMoved 以取触摸时间戳
        [self addGestureRecognizer:pan];
    }
    return self;
}
- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    UITouch *t = touches.anyObject;
    if (t) _touchTs = t.timestamp;
}
- (void)pan:(UIPanGestureRecognizer *)g {
    UIView *host = self.superview;
    CGPoint loc = [g locationInView:host];
    if (g.state == UIGestureRecognizerStateBegan) {
        _dragStart = loc;
        _viewStart = self.frame.origin;
    } else if (g.state == UIGestureRecognizerStateChanged && host) {
        CGRect f = self.frame;
        f.origin = CGPointMake(_viewStart.x + (loc.x - _dragStart.x),
                               _viewStart.y + (loc.y - _dragStart.y));
        f.origin.x = MAX(0.0, MIN(host.bounds.size.width - f.size.width, f.origin.x));
        f.origin.y = MAX(0.0, MIN(host.bounds.size.height - f.size.height, f.origin.y));
        self.frame = f;
        if (_touchTs > 0.0) {
            double lagMs = (CACurrentMediaTime() - _touchTs) * 1000.0;
            _label.string = (lagMs <= 50.0) ? @"OK ≤50ms" : [NSString stringWithFormat:@"%.0f ms", lagMs];
        }
    } else if (g.state == UIGestureRecognizerStateEnded || g.state == UIGestureRecognizerStateCancelled) {
        _touchTs = 0.0;
    }
}
@end

extern NSString *const CalenorDangoSidebarQuickActionNotification; // -35 A27（Sidebar.m 定义）

@interface CalenorDangoMusicView ()
@property (nonatomic) uint64_t lastSigC, lastSigB, lastHoverSig;
@property (nonatomic) NSUInteger lastTextNeedC, lastTextNeedB;
@property (nonatomic) CGRect lastDirtyRect;
@property (nonatomic) NSInteger lastHoverRow;
@property (nonatomic) uint64_t lastSlotHashA, lastSlotHashB;
@property (nonatomic) BOOL lastSyncGlassOn;   // R25 修：已废弃，保留兼容；实际按宿主分槽（lastSyncGlassOnA/B）
@property (nonatomic) BOOL lastSyncGlassOnA, lastSyncGlassOnB; // R25：每个玻璃宿主各自的「上次同步时的开关态」
@property (nonatomic) CGFloat settledAlpha;
@property (nonatomic) NSTimer *hbTimer;
@property (nonatomic) BOOL hbGlass, hbPlaying;
@property (nonatomic) BOOL panelSuspended; // R68：面板窗口隐藏时停机（零后台重绘）
@property (nonatomic) BOOL textPoolGrowing; // R73：文字池分帧扩容中（保持帧循环到补齐）
@property (nonatomic) NSUInteger hbConfigVersion;
@property (nonatomic) NSTimeInterval hbTime;
@property (nonatomic) CGRect hbFrame;
@property (nonatomic) NSInteger hbPage;
// R32 判决性对照实验：面板打开/挂接时读一次配置进布尔快照，热路径只读这两个 BOOL，不每帧碰配置字典。
@property (nonatomic) BOOL expStaticShell;   // 配置键 panel_static_shell：内容层换一次性静态层，绕过画布全量重栅链
@property (nonatomic) BOOL expLatencyProbe;  // 配置键 panel_latency_probe：随静态壳出现的可拖延迟探针方块
@property (nonatomic, strong) UIView *latencyProbe;
@end

@implementation CalenorDangoMusicView {
    double _frameRing[120];      // 帧间隔标量环形缓冲（替代每帧 NSNumber 的 NSMutableArray）
    NSUInteger _frameRingCount;
    NSUInteger _frameRingHead;
}
- (instancetype)initWithFrame:(CGRect)frame {
    if (self = [super initWithFrame:frame]) {
        self.backgroundColor = [UIColor clearColor];
        self.opaque = NO;
        _screen = [DgScreen new];
        [self readExperimentSnapshot]; // R32 对照实验开关：开面板读一次，之后热路径只判 BOOL
        [CalenorPerfLog refreshDiagSnapshot];
        _glassHostA = [[UIView alloc] initWithFrame:self.bounds];
        _glassHostA.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _glassHostA.userInteractionEnabled = NO;
        // R25 修「玻璃时灵时不灵/闪退」：玻璃宿主从未设置 clipsToBounds。
        // 玻璃面板带材质阴影（clipsToBounds=NO），宿主不裁时阴影/模糊会溢出到窗口外，
        // 切后台回来窗口尺寸变化时还会出现「上一层玻璃残影」。宿主边界=整窗，裁剪不会切掉任何有效内容。
        _glassHostA.clipsToBounds = YES;
        _contentView = [[CalenorDangoContentView alloc] initWithFrame:self.bounds];
        _contentView.host = self; _contentView.pass = 1;
        _contentView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _contentView.backgroundColor = [UIColor clearColor]; _contentView.opaque = NO; _contentView.userInteractionEnabled = NO;
        _glassHostB = [[UIView alloc] initWithFrame:self.bounds];
        _glassHostB.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _glassHostB.userInteractionEnabled = NO;
        _glassHostB.clipsToBounds = YES; // R25：同 glassHostA，宿主必须裁剪
        _barView = [[CalenorDangoContentView alloc] initWithFrame:self.bounds];
        _barView.host = self; _barView.pass = 2;
        _barView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _barView.backgroundColor = [UIColor clearColor]; _barView.opaque = NO; _barView.userInteractionEnabled = NO;
        [self addSubview:_glassHostA];
        // -37 F2（D-GLASS-LAYER）：背景 veil/封面模糊 必须在玻璃之下作为被模糊 backdrop；
        // 旧实现把窗 veil 0.75 叠在模糊之上（A13 加层）→ 整幅灰白平板、毛玻璃永不可见。数值红线不动，只改层序。
        _bgView = [[UIView alloc] initWithFrame:self.bounds];
        _bgView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _bgView.userInteractionEnabled = NO;
        _bgView.backgroundColor = [UIColor clearColor];
        _bgView.clipsToBounds = YES;
        _bgView.layer.contentsGravity = kCAGravityResizeAspectFill;
        [_glassHostA insertSubview:_bgView atIndex:0];
        [self addSubview:_contentView];
        // P0 第五轮：文字覆盖层置于所有 CG chrome 之上；不截触摸（手势/命中仍走宿主既有链路）。
        // R25 修穿模：pass1 文字层插在 contentView 之后、glassHostB 之前 —— 底栏玻璃与底栏画布
        // 必须盖住内容区文字，否则列表行文字会浮在底栏上（/tmp/photo_ok.png 实测）。
        _textLayer = [[UIView alloc] initWithFrame:self.bounds];
        _textLayer.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _textLayer.userInteractionEnabled = NO;
        _textLayer.backgroundColor = [UIColor clearColor];
        [self addSubview:_textLayer];
        [self addSubview:_glassHostB];
        [self addSubview:_barView];
        // R25 修穿模：pass2（底栏）文字层挂在 barView 之上，保证底栏自己的时间/歌名不被内容区压住。
        _textLayerB = [[UIView alloc] initWithFrame:self.bounds];
        _textLayerB.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _textLayerB.userInteractionEnabled = NO;
        _textLayerB.backgroundColor = [UIColor clearColor];
        [self addSubview:_textLayerB];
        _textLabelPool = [NSMutableArray array];
        _textLabelHash = [NSMutableArray array];
        _textLabelPoolB = [NSMutableArray array]; // R25 修②
        _textLabelHashB = [NSMutableArray array];
        // -43 R16：隐形代理 UIScrollView——惯性/回弹/内容尺寸由系统提供；tap 命中仍走 MusicView 既有链路。
        // 共存限制：代理手势挂在 host 上，scrollView 自身 userInteractionEnabled=NO，避免遮住 Canvas hit 表。
        _proxyScroll = [[UIScrollView alloc] initWithFrame:self.bounds];
        _proxyScroll.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _proxyScroll.showsVerticalScrollIndicator = NO;
        _proxyScroll.alwaysBounceVertical = YES;
        _proxyScroll.bounces = YES;
        _proxyScroll.delegate = self;
        _proxyScroll.userInteractionEnabled = NO;
        // R32 延迟审计：代理滚动的 pan GR 默认 delaysTouchesBegan=YES，会把 touchesBegan 压后等滚动识别；
        // 面板点击/命中走宿主既有 touches 链路，不需要这份延迟 → 关掉，按下即派发（低风险，不改滚动惯性）。
        _proxyScroll.delaysContentTouches = NO;
        _proxyScroll.panGestureRecognizer.delaysTouchesBegan = NO;
        if (@available(iOS 11.0, *)) _proxyScroll.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
        [self addSubview:_proxyScroll];
        [self addGestureRecognizer:_proxyScroll.panGestureRecognizer];
        // P0 第六轮：原生内容容器挂进真 proxyScroll，随系统滚动平移；视觉由原生单元承担，命中仍走宿主既有裁决。
        _nativeContent = [[UIView alloc] initWithFrame:self.bounds];
        _nativeContent.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _nativeContent.userInteractionEnabled = NO;
        [_proxyScroll addSubview:_nativeContent];
        _cellPool = [NSMutableArray array];
        _statusLabel = [[UILabel alloc] init];
        _statusLabel.font = DgLabelFont(DgFontRegular, 12.0);
        _statusLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.6];
        _statusLabel.numberOfLines = 0;
        _statusLabel.textAlignment = NSTextAlignmentCenter;
        _statusLabel.userInteractionEnabled = NO;
        [_nativeContent addSubview:_statusLabel];
        _frameRingCount = 0;
        _frameRingHead = 0;

        _diagnosticLabel = [[UILabel alloc] initWithFrame:CGRectMake(12.0, 8.0, self.bounds.size.width - 24.0, 38.0)];
        _diagnosticLabel.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleTopMargin;
        _diagnosticLabel.userInteractionEnabled = NO;
        _diagnosticLabel.numberOfLines = 2;
        _diagnosticLabel.font = DgLabelFont(DgFontMedium, 10.0);
        _diagnosticLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.92];
        _diagnosticLabel.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.34];
        _diagnosticLabel.layer.cornerRadius = 6.0;
        _diagnosticLabel.clipsToBounds = YES;
        _diagnosticLabel.hidden = YES;
        [self addSubview:_diagnosticLabel];
        _inputField = [[UITextField alloc] initWithFrame:CGRectMake(0, 0, 1, 1)];
        _inputField.alpha = 0.01;
        _inputField.autocorrectionType = UITextAutocorrectionTypeNo;
        _inputField.autocapitalizationType = UITextAutocapitalizationTypeNone;
        _inputField.returnKeyType = UIReturnKeySearch;
        [_inputField addTarget:self action:@selector(inputChanged) forControlEvents:UIControlEventEditingChanged];
        [_inputField addTarget:self action:@selector(inputReturn) forControlEvents:UIControlEventEditingDidEndOnExit];
        [self addSubview:_inputField];
        __weak typeof(self) wself = self;
        _screen.closeScreen = ^{
            typeof(self) self = wself; if (!self) return;
            if (self.onClose) self.onClose();
        };
        _lastTouch = CGPointMake(-1, -1);
        _glassPoolA = [NSMutableArray array];
        _glassPoolB = [NSMutableArray array];
        // R25 修隐患：命中边界初值置「未知」，首帧只跑 pass2 时不裁剪命中表（见 drawPass:）
        _hitsAfterPass1 = NSUIntegerMax;
        // R25 修：玻璃宿主的「上次同步开关态」必须按宿主分开记，初值取反保证首帧必同步一次
        _lastSyncGlassOnA = !DgGlassBackendEnabled;
        _lastSyncGlassOnB = !DgGlassBackendEnabled;
        _screen.ui.hoverEnabled = NO; // 【B3】触控设备禁悬停高亮（D-HOVER）；仅指针悬停时临时启用
        UIHoverGestureRecognizer *hg = [[UIHoverGestureRecognizer alloc] initWithTarget:self action:@selector(pointerHover:)];
        [self addGestureRecognizer:hg];
        // -35 A27/B16：快捷动作通知 + 2Hz 心跳
        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(quickAction:) name:CalenorDangoSidebarQuickActionNotification object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(coverCacheDidChange) name:@"CalenorDangoCoverCacheDidChange" object:nil];
        _hbTimer = [NSTimer timerWithTimeInterval:0.5 target:self selector:@selector(heartbeat) userInfo:nil repeats:YES];
        [[NSRunLoop mainRunLoop] addTimer:_hbTimer forMode:NSRunLoopCommonModes];
        // R32 判决性对照：静态壳模式下绕过画布链（contentView/barView/文字层/原生容器摘离），
        // 只挂一次性静态层；窗口/玻璃宿主/代理滚动容器/手势全部保留。
        if (self.expStaticShell) [self installStaticShell];
    }
    return self;
}

// R32 对照实验：配置只读一次进快照（init + 复用挂接时各一次，均不在帧循环内）。
- (void)readExperimentSnapshot {
    CalenorConfig *cfg = [CalenorConfig shared];
    _expStaticShell = [cfg boolForKey:@"panel_static_shell" default:NO];
    _expLatencyProbe = [cfg boolForKey:@"panel_latency_probe" default:NO];
}

// R32 判决性对照：静态壳。注意不是把内容 alpha 置 0（那仍会走重绘链）；而是摘离全部画布视图，
// 挂一个画一次、永不换 contents 的纯色 CALayer + 一行一次性 CATextLayer 说明。
- (void)installStaticShell {
    // 摘离画布直绘链（保留实例防悬空引用，不再参与绘制/命中）。
    [self.contentView removeFromSuperview];
    [self.barView removeFromSuperview];
    [self.textLayer removeFromSuperview];
    [self.textLayerB removeFromSuperview];
    [self.nativeContent removeFromSuperview];

    CALayer *shell = [CALayer layer];
    shell.frame = self.bounds;
    shell.backgroundColor = [UIColor colorWithRed:0.12 green:0.12 blue:0.15 alpha:1.0].CGColor;
    shell.masksToBounds = YES;
    [self.layer insertSublayer:shell atIndex:0];

    CATextLayer *note = [CATextLayer layer];
    note.string = @"Static shell probe — render chain bypassed";
    note.fontSize = 14.0;
    note.foregroundColor = [UIColor colorWithWhite:0.85 alpha:1.0].CGColor;
    note.alignmentMode = kCAAlignmentCenter;
    note.frame = CGRectMake(24.0, 24.0, self.bounds.size.width - 48.0, 22.0);
    note.contentsGravity = kCAGravityCenter;
    [shell addSublayer:note];

    if (self.expLatencyProbe) {
        CalenorLatencyProbeView *probe = [[CalenorLatencyProbeView alloc] initWithFrame:CGRectMake(64.0, 120.0, 64.0, 64.0)];
        probe.autoresizingMask = UIViewAutoresizingFlexibleRightMargin | UIViewAutoresizingFlexibleBottomMargin;
        [self addSubview:probe];
        self.latencyProbe = probe;
    }
}
- (void)coverCacheDidChange {
    if (self.expStaticShell) return; // 静态壳无画布视图，封面通知不触任何重绘
    if ([self nativeScrollActive]) {
        [self refreshNativeCovers]; // 已迁移页：封面局部刷新，不重跑布局遍/不整幅 CG 重绘
    }
    // R34：统一标脏后由 frameTick 在 prepare 之后重绘，避免用上一帧 ui/lastDirtyRect 先画一帧。
    self.lastSigC = 0; self.lastSigB = 0; self.lastHoverSig = 0;
    [self wake];
}
- (void)pointerHover:(UIHoverGestureRecognizer *)g { // 【B3】鼠标/指针悬停才启用 hover 高亮
    self.screen.ui.hoverEnabled = (g.state == UIGestureRecognizerStateBegan || g.state == UIGestureRecognizerStateChanged);
    [self wake]; // -35 B16
}
- (void)dealloc { [_link invalidate]; [_hbTimer invalidate]; [[NSNotificationCenter defaultCenter] removeObserver:self]; }
- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (self.window) [self readExperimentSnapshot]; // 复用视图重新挂接时刷新一次快照
    if (self.expStaticShell) {
        // 静态壳：不启帧循环、不跑玻璃兜底；画布链已在 installStaticShell 摘离。
        if (self.link) { [self.link invalidate]; self.link = nil; }
        return;
    }
    if (self.window) [self retryGlassPending]; // P0 第六轮：入窗后一次性兜底重试未挂载玻璃
    if (self.window && !self.link) {
        [self.screen opened];
        self.link = [CADisplayLink displayLinkWithTarget:self selector:@selector(frameTick)];
        [self.link addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
        self.link.paused = NO; // -35 B16
    } else if (!self.window && self.link) {
        [self.link invalidate]; self.link = nil;
    }
    // R34：复用视图 teardown 时 hbTimer 被销毁，重新入窗必须重建，否则封面/异步数据/进度永不唤醒。
    if (self.window && !self.hbTimer) {
        self.hbTimer = [NSTimer timerWithTimeInterval:0.5 target:self selector:@selector(heartbeat) userInfo:nil repeats:YES];
        [[NSRunLoop mainRunLoop] addTimer:self.hbTimer forMode:NSRunLoopCommonModes];
    } else if (!self.window && self.hbTimer) {
        [self.hbTimer invalidate]; self.hbTimer = nil;
    }
}
- (void)frameTick {
    if (self.hidden || self.panelSuspended) { self.link.paused = YES; return; }
    if (self.expStaticShell) { self.link.paused = YES; return; } // 静态壳：帧循环空转也立即停住
    CalenorPanelPerfScopeEnter(CalenorPanelPerfTagFrameDone); // R32 PanelPerf3：单帧 tick 完成耗时（仅采样窗口内）
    CalenorPerfSubsysBegin(CalenorPerfSubsysSampler); // DeepDiag：采样自身计入 sampler 子系统
    // -43 R16：帧间隔环形采样与主线程帧墙钟取证
    NSTimeInterval frameNow = CACurrentMediaTime();
    NSTimeInterval interval = 0.0;
    if (self.lastFrameTime > 0) {
        interval = frameNow - self.lastFrameTime;
        if (_frameRingCount < 120) _frameRingCount++;
        _frameRing[_frameRingHead] = interval * 1000.0;
        _frameRingHead = (_frameRingHead + 1) % 120;
        if (interval > 1.5 * (1.0 / 60.0)) self.droppedFrames++;
    }
    self.lastFrameTime = frameNow;
    // -43 R20：滚动会话边沿——tracking 否→是开始并清零；tracking/dragging/decelerating 全结束后冻结保留为上一次滚动
    BOOL proxyActive = self.proxyScroll.tracking || self.proxyScroll.dragging || self.proxyScroll.isDecelerating;
    if (!self.scrollSessionActive && proxyActive) [self beginScrollSession];
    self.scrollSessionActive = proxyActive;
    // 【B5/B7 隔离】玻璃门控只在变化时写（-32 每帧覆写 DgGlassBackendEnabled，疑污染旧路径门控）
    BOOL ge = [CalenorTheme shared].glassEnabled;
    if (DgGlassBackendEnabled != ge) DgGlassBackendEnabled = ge;
    CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
    CalenorPanelPerfScopeEnter(CalenorPanelPerfTagFrameLayout); // P0-3：帧布局段（prepareFrame+输入同步+代理滚动）
    CalenorPerfTouchStage(4); // DeepDiag：帧布局阶段
    CGFloat alpha = [self.screen prepareFrameWithViewSize:self.bounds.size mouse:self.lastTouch];
    self.lastAlpha = alpha;
    self.alpha = alpha > 0 ? 1 : 0; // 整体淡入淡出由 pass 内 pushOpacity 承担；closed 后隐藏
    [self syncInput];
    [self updateProxyScrollContent];
    CalenorPanelPerfScopeExit(CalenorPanelPerfTagFrameLayout);
    CGFloat prepMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0;
    self.perfPrep += prepMs;
    self.perfFramesPrep++; // -37 J9
    if (self.scrollSessionActive) { // -43 R20：会话内标量累加（无对象分配）
        self.scrollFrames++;
        if (interval > 1.5 * (1.0 / 60.0)) self.scrollDropped++;
        [self pushScrollInterval:interval * 1000.0];
        self.scrollPrepSumMs += prepMs;
    }
    // -35 B16：双区域脏帧签名（content/bar 两视图）+ idle 停帧；签名不变且无活动→跳过重绘并 pause displayLink
    uint64_t sc = [self contentSig], sb = [self barSig], hv = [self hoverSig];
    // M-3 嫌疑①：静态按住（self.touching）不再强制 active 全幅重绘——按压反馈由 DgSpringActiveCount 弹簧计数
    // 承担；只有真正拖动（moved/dragMode）或代理滚动在跑才保持 active。避免手指静止期间每帧 setNeedsDisplay 全幅。
    BOOL pageIntroAnim = (self.screen.ui.pageAt > 0 && (DgNowMillis() - self.screen.ui.pageAt) < 900);
    BOOL active = DgSpringActiveCount > 0 || self.screen.tracks.animating || self.screen.grid.animating
        || (self.moved || self.dragMode) || proxyActive
        || self.textPoolGrowing || self.screen.textInputActive || (alpha > 0.001 && alpha < 0.999)
        || self.screen.pageFadeAlpha < 0.999 || pageIntroAnim; // R34：header/item 入场最长 870ms，不能 120ms 就停帧
    // M-3 根因③：hbPlaying（播放进度变化）不再作为内容区全屏重绘的 active 条件——
    // 进度刷新已由 barSig 的 currentTime 量化签名（chB，仅重绘底栏）覆盖；
    // 旧实现让播放期间 active 恒真，每帧 setNeedsDisplay 整壳，正文内容 0.25s 内并无变化，属纯浪费。
    // 心跳 wake() 仍在进度变化时唤醒一帧，bar 签名变化走底栏局部重绘，下一帧即回 idle 停帧。
    BOOL chC = (sc != self.lastSigC), chB = (sb != self.lastSigB), chH = (hv != self.lastHoverSig);
    // P0 第六轮：已迁移页——布局签名变化才重跑一次布局遍并重建原生单元；offset 平移只走原生内容，不触发 content CG 重绘
    BOOL migrated = [self nativeScrollActive];
    // R30-A：7 字段布局签名（layoutSignature: page|pid|query|aid|name|w|h）只在「已迁移」原生路径下才需要比较。
    // 旧写法在 migrated==NO（R28 画布+触控拖拽的现行路径）下仍每帧 stringWithFormat 拼串并 isEqualToString，
    // 属纯浪费的每帧堆分配；签名构造下沉到 migrated 分支内，行为对两路径均不变。
    if (migrated) {
        NSString *sig = [self layoutSignature];
        if (![sig isEqualToString:self.layoutKey]) {
            self.layoutKey = sig;
            if (DgIsPhone()) [self.screen incPhoneLayoutApply]; // P0：布局签名帧单调计数（非每帧爆炸）
            [self.contentView setNeedsDisplay]; // 变化帧允许一遍 live 布局遍，供命中/几何注册；下一帧起走原生
        } else {
            [self rebuildNativeCells];
        }
    }
    BOOL offsetRepaint = migrated && proxyActive; // 已迁移页 offset 驱动的 CG 整壳重绘关闭
    // R43：底栏音量/进度/音效滑杆拖动时只重绘底栏；不再因为 moved/active 触发整页内容重绘
    // （之前拖音量每帧连歌单封面一起重绘 → 滑块一帧一帧、卡顿）。同时强制底栏每帧重绘，滑块跟手丝滑。
    BOOL barAdjust = [self.screen.bar isAdjusting];
    CalenorPanelPerfScopeEnter(CalenorPanelPerfTagFrameCommit); // P0-3：帧提交段（脏区失效+内容/底栏重绘+背景层）
    // -36 R4：rect 级脏区——滚动/活动=内容全幅；仅 hover=新旧行带 union；其余不重绘
    if ((chC || (active && !barAdjust)) && !offsetRepaint) {
        self.dirtyFullFrames++;
        self.lastDirtyRect = self.bounds;
        [self.contentView setNeedsDisplay];
        if (self.scrollSessionActive) self.scrollRedrawPerOffsetChange++; // P0 第五轮：offset 会话内 CG 重绘取证
    } else if (chH) {
        CGFloat rh = 41.0 / self.screen.ui.scale; // R27 T3/T4：行距 39→41pt，与 Tracks.m listRowHeight 同源
        CGRect area = self.screen.tracks.area;
        NSInteger newRow = (rh > 0 && area.size.height > 0) ? (NSInteger)((self.screen.ui.my - area.origin.y) / rh) : -1;
        CGRect b1 = [self hoverBand:self.lastHoverRow], b2 = [self hoverBand:newRow];
        CGRect u = CGRectIsNull(b1) ? b2 : (CGRectIsNull(b2) ? b1 : CGRectUnion(b1, b2));
        if (!CGRectIsNull(u) && !CGRectIsEmpty(u)) {
            self.dirtyPartialFrames++;
            self.lastDirtyRect = u;
            [self.contentView setNeedsDisplayInRect:u];
        } else {
            self.dirtyFullFrames++;
            self.lastDirtyRect = self.bounds;
            [self.contentView setNeedsDisplay];
        }
        self.lastHoverRow = newRow;
    }
    // -43 R20：底栏仅在签名变化（播放进度/弹窗/悬停/弹簧）时重绘；滚动期间底栏内容不变，不再跟随 active 整幅重绘
    if (chB || barAdjust) {
        [self.barView setNeedsDisplay];
        if (self.scrollSessionActive) self.scrollRedrawPerOffsetChange++; // 整壳口径：底栏 CG 失效也计入 offset 重绘
    }
    self.lastSigC = sc; self.lastSigB = sb; self.lastHoverSig = hv;
    [self updateBgLayer:self.screen.winRect]; // -37 J4：F2 背景静态层接线（中断事故补调用点）
    CalenorPanelPerfScopeExit(CalenorPanelPerfTagFrameCommit);
    CalenorPerfTouchStage(6); // DeepDiag：帧提交阶段
    // 埋点沿用既有 [DangoPerf] 120 帧均值（prepare/pass1/pass2，对照 16.7ms 预算；不宣称真机达标）
    BOOL wasPaused = self.link.paused;
    if (!active && !chC && !chB && !chH && alpha == self.settledAlpha) self.link.paused = YES; // idle 停帧
    if (!wasPaused && self.link.paused) self.idlePauseEnters++;
    else if (wasPaused && !self.link.paused) self.idlePauseExits++;
    self.wasPaused = self.link.paused;
    self.settledAlpha = alpha;
    // R34：active/pause 判定完成后清零；紧接着 UIKit drawRect 中的弹簧步进会把计数带回下一帧。
    DgSpringActiveCountReset();
    self.lastFrameTickMs = (CACurrentMediaTime() - frameNow) * 1000.0;
    if (self.scrollSessionActive) self.scrollMainThreadMaxMs = MAX(self.scrollMainThreadMaxMs, self.lastFrameTickMs);
    if (interval>0 && isfinite(interval)) CalenorPerfFrameMs(interval*1000.0);
    if (self.link.paused) self.lastFrameTime=0;
    if (self.scrollSessionActive) CalenorPerfScrollFrameMs(self.lastFrameTickMs); // DeepDiag：滚动期最大单帧
    if ([self.screen.bar isVolumeDragging]) { // R107：音量拖动会话逐帧取证
        CalenorPerfVolumeDragFrame(self.lastFrameTickMs, (float)DgPlayer.shared.volume,
                                   (float)[CalenorPlayerEngine shared].musicVolume);
    }
    CalenorPanelPerfScopeExit(CalenorPanelPerfTagFrameDone);
    CalenorPerfSubsysEnd(CalenorPerfSubsysSampler); // DeepDiag：采样自身段收口
    [self updateDiagnosticLabel];
}
// -43 R20：滚动会话启停与环形缓冲/µs 绘制记录（私有助手；标量累加，无每帧对象分配）
- (void)beginScrollSession {
    self.scrollFrames = 0;
    self.scrollDropped = 0;
    self.scrollRingCount = 0;
    self.scrollRingHead = 0;
    self.scrollMainThreadMaxMs = 0;
    self.scrollPrepSumMs = 0;
    self.scrollPass1SumMs = 0;
    self.scrollPass2SumMs = 0;
    self.scrollRedrawPerOffsetChange = 0;
    self.scrollCoverDeriveBase = [DgCovers shared].coverDeriveMainCount;
}
- (void)pushScrollInterval:(double)ms {
    if (self.scrollRingCount < 256) self.scrollRingCount++;
    _scrollRing[self.scrollRingHead] = ms;
    self.scrollRingHead = (self.scrollRingHead + 1) % 256;
}
- (CGFloat)scrollIntervalPercentile:(CGFloat)q {
    NSUInteger n = self.scrollRingCount;
    if (n == 0) return 0.0;
    double buf[256];
    for (NSUInteger i = 0; i < n; i++) buf[i] = _scrollRing[(self.scrollRingHead - n + i + 256) % 256];
    qsort(buf, n, sizeof(double), DgCmpDouble);
    NSUInteger idx = MIN(n - 1, (NSUInteger)(q * (CGFloat)(n - 1)));
    return (CGFloat)buf[idx];
}
- (CGFloat)scrollIntervalMax {
    CGFloat m = 0.0;
    for (NSUInteger i = 0; i < self.scrollRingCount; i++) m = MAX(m, (CGFloat)_scrollRing[i]);
    return m;
}
- (void)recordDrawPass:(NSInteger)pass us:(double)us {
    CalenorPerfDrawPass((int)pass, us / 1000.0);
    if (pass == 1) {
        self.drawPass1UsLast = (CGFloat)us;
        self.drawPass1UsMax = MAX(self.drawPass1UsMax, (CGFloat)us);
        self.drawPass1UsSum += (CGFloat)us;
        self.drawPass1Frames++;
        if (self.scrollSessionActive) self.scrollPass1SumMs += (CGFloat)us / 1000.0;
    } else {
        self.drawPass2UsLast = (CGFloat)us;
        self.drawPass2UsMax = MAX(self.drawPass2UsMax, (CGFloat)us);
        self.drawPass2UsSum += (CGFloat)us;
        self.drawPass2Frames++;
        if (self.scrollSessionActive) self.scrollPass2SumMs += (CGFloat)us / 1000.0;
    }
}
// P0 第五轮：文字规格 → UILabel 覆盖层池化同步（帧间 diff；不变的标签不重建/不更新）
// R25 修②：按绘制区域分池。内容区（pass1）与底栏（pass2）各自独立重绘，共用一个池时
// 只重绘底栏会把内容区文字整片覆盖/隐藏（池外独立标签不受影响 → 「只有中文消失、英文不消失」）。
- (void)syncTextLabelsForPass:(NSInteger)pass {
    BOOL bar = (pass == 2);
    NSArray<DgTextSpec *> *specs = bar ? self.screen.ui.textSpecsB : self.screen.ui.textSpecs;
    NSMutableArray<UILabel *> *pool = bar ? self.textLabelPoolB : self.textLabelPool;
    NSMutableArray<NSNumber *> *hashes = bar ? self.textLabelHashB : self.textLabelHash;
    NSUInteger need = specs.count;
    UIView *layer = bar ? self.textLayerB : self.textLayer; // R25 修穿模：两层文字层分开挂
    // R73：切换榜单/网格时 UILabel 池一次性膨胀会集中分配 layer backing（日志 gridCell 291ms malloc + 267ms
    // CGBitmapFillBytes 急停）。现在每帧最多新建 8 个，分帧补齐；文字逐帧出现，不再单帧冻结数百毫秒。
    NSUInteger newThisFrame = 0;
    while (pool.count < need && newThisFrame < 16) { // R111：首屏每帧最多新建 16 个，进一步压低单帧 label backing 峰值
        UILabel *lb = [[UILabel alloc] initWithFrame:CGRectZero];
        lb.backgroundColor = [UIColor clearColor];
        lb.userInteractionEnabled = NO;
        // R27 T2：显式单行 + 尾部省略号，不再依赖 UILabel 默认值；文字槽位固定，杜绝长串折出第二行压出块底。
        lb.numberOfLines = 1;
        lb.lineBreakMode = NSLineBreakByTruncatingTail;
        [layer addSubview:lb];
        [pool addObject:lb];
        [hashes addObject:@(0)];
        newThisFrame++;
    }
    self.textPoolGrowing = (pool.count < need);
    if (self.textPoolGrowing) {
        // 本帧先画已就绪的标签；下一轮 main 继续补齐（强制唤醒 idle 的 link）
        __weak typeof(self) ws = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(ws) s2 = ws;
            if (!s2 || !s2.textPoolGrowing) return;
            if (bar) s2.lastSigB = 0; else s2.lastSigC = 0;
            if (s2.link.paused && !s2.hidden && !s2.panelSuspended) s2.link.paused = NO;
        });
    }
    NSInteger nonempty = 0, visible = 0;
    CGRect hostBounds = self.bounds;
    // R111：文本内容变化时一次 sizeToFit 很贵（CoreGraphics）；把内容更新也分帧（每帧最多 12 个），
    // 避免切排行榜/歌单时一帧内几十上百个 UILabel 同时排版造成 190–232ms 死停。
    NSUInteger updatedThisFrame = 0;
    BOOL deferredText = NO;
    const NSUInteger kTextUpdateBudget = self.scrollSessionActive ? 5 : 12;
    CFAbsoluteTime textBudgetStart = CACurrentMediaTime();
    NSUInteger oldNeed = bar ? self.lastTextNeedB : self.lastTextNeedC;
    if (need < oldNeed) {
        NSUInteger hideEnd = MIN(oldNeed, pool.count);
        for (NSUInteger i = need; i < hideEnd; i++) pool[i].hidden = YES;
    }
    if (bar) self.lastTextNeedB = need; else self.lastTextNeedC = need;
    for (NSUInteger i = 0; i < pool.count && i < need; i++) {
        UILabel *lb = pool[i];
        DgTextSpec *sp = specs[i];
        // R47：把“内容键”和“位置更新”拆开。滚动期每帧只有坐标变、文本/字体不变：
        // 内容键不变时不再 lb.text= / 重建 UIFont / sizeToFit，只移动 frame；减少滚动 pass1 峰值与 UILabel 重排。
        // 内容键 = 文本 + 字体名 + 颜色 RGBA + 逻辑字号；视口/缩放/位置变化只影响 frame（viewRectFromLogical 实时算）。
        uint64_t h = 1469598103934665603ULL;
        h = [self mix:h v:sp.text.hash];
        h = [self mix:h v:sp.fontName.hash];
        h = [self mix:h v:[self bits:sp.color.r]]; h = [self mix:h v:[self bits:sp.color.g]];
        h = [self mix:h v:[self bits:sp.color.b]]; h = [self mix:h v:[self bits:sp.color.a]];
        h = [self mix:h v:[self bits:sp.logical.size.width]];
        h = [self mix:h v:[self bits:sp.logical.size.height]];
        h = [self mix:h v:[self bits:self.screen.ui.scale]];
        h = [self mix:h v:[self bits:DgFontScale]]; h = [self mix:h v:[self bits:DgContentScale]];
        NSNumber *prev = hashes[i];
        uint64_t prevH = prev ? prev.unsignedLongLongValue : 0;
        BOOL contentChanged = (prevH != h);
        CGFloat alphaTarget = MAX(0.0, MIN(1.0, sp.opacity));
        if (contentChanged) {
            BOOL timeBudgetOut = (updatedThisFrame > 0 && CACurrentMediaTime() - textBudgetStart > 0.003);
            if (updatedThisFrame >= kTextUpdateBudget || timeBudgetOut) {
                lb.hidden = YES; // 本帧先隐藏旧文字，下一帧继续排版（避免显示上一页残留文字）
                deferredText = YES;
                continue;
            }
            updatedThisFrame++;
            lb.text = sp.text;
            lb.textColor = DgUIColor(sp.color);
            lb.alpha = alphaTarget;
            // R25 修④：字体改走唯一入口 DgLabelFont（与 DgMixedText 的宽度测量同一套），
            // 原来这里写死 [UIFont systemFontOfSize:weight:]、而测量走私有 Inter CTFont，
            // 两套字体宽度不同 → 设置胶囊齿轮+文字不居中、网易云胶囊宽度算错、截断/换行偏移。
            CGFloat pt = MAX(1.0, sp.logical.size.height * self.screen.ui.scale);
            lb.font = DgLabelFont(sp.fontName, pt);
            // 基线 → 标签行盒：顶 = 基线 - ascent，高 = ascent + descent；按字体真实度量比例换算，
            // 不再用 size*0.35 / size*1.25 魔法数（中文/拉丁同一套 ascent/descent）。
            UIFont *lf = lb.font;
            CGFloat lh = sp.logical.size.height;
            CGFloat ascR = (lf.ascender > 0 && lf.pointSize > 0) ? lf.ascender / lf.pointSize : 0.8;
            CGFloat descR = (lf.descender < 0 && lf.pointSize > 0) ? -lf.descender / lf.pointSize : 0.2;
            // R116 回滚 R114 的“去 sizeToFit”：DgTextSpec.logical.size.width 恒为 0（只存字号），
            // 用它设 frame 会把所有标签压成 1pt，导致音乐面板文字全部消失。恢复 sizeToFit。
            CGRect lr = DgB(sp.logical.origin.x, sp.logical.origin.y - lh * ascR,
                            sp.logical.size.width, lh * (ascR + descR));
            // Cache only UIKit-measured dimensions. Width in the spec is not a measured width.
            static NSCache<NSArray *,NSValue *> *labelSizes121;
            static dispatch_once_t labelSizesOnce;
            dispatch_once(&labelSizesOnce, ^{ labelSizes121=[NSCache new]; labelSizes121.countLimit=1200; });
            NSArray *metricKey=@[sp.text ?: @"",lf.fontDescriptor,@(lf.pointSize),@(lb.contentScaleFactor)];
            NSValue *known=[labelSizes121 objectForKey:metricKey];
            CGRect layout=[self viewRectFromLogical:lr];
            if (known && known.CGSizeValue.width>0 && known.CGSizeValue.height>0) {
                layout.size=known.CGSizeValue; lb.frame=layout;
            } else {
                lb.frame=layout; [lb sizeToFit];
                CGSize actual=lb.bounds.size;
                if (actual.width>0 && actual.height>0 && sp.text.length<512)
                    [labelSizes121 setObject:[NSValue valueWithCGSize:actual] forKey:metricKey];
            }
            hashes[i] = @(h);
        } else {
            if (fabs(lb.alpha - alphaTarget) > 0.002f) lb.alpha = alphaTarget;
            // 内容未变：仅按当前视口/偏移更新位置（保留 sizeToFit 后的宽高，避免重复排版/测量）。
            UIFont *lf = lb.font;
            CGFloat lh = sp.logical.size.height;
            CGFloat ascR = (lf.ascender > 0 && lf.pointSize > 0) ? lf.ascender / lf.pointSize : 0.8;
            CGFloat descR = (lf.descender < 0 && lf.pointSize > 0) ? -lf.descender / lf.pointSize : 0.2;
            CGRect lr = DgB(sp.logical.origin.x, sp.logical.origin.y - lh * ascR, 0, lh * (ascR + descR));
            CGRect vf = [self viewRectFromLogical:lr];
            if (fabs(lb.frame.origin.x - vf.origin.x) > 0.05f || fabs(lb.frame.origin.y - vf.origin.y) > 0.05f) {
                CGRect f = lb.frame;
                f.origin.x = vf.origin.x; f.origin.y = vf.origin.y;
                lb.frame = f;
            }
        }
        // UI-7 穿模修正：列表/网格 body 裁剪区外的覆盖层标签（滚出可视区的行文字）同步隐藏，
        // 不再浮在表头/底栏之上；clip 为 CGRectNull 时不参与裁剪。
        BOOL clippedOut = NO;
        if (!CGRectIsNull(sp.clip)) {
            CGRect vclip = [self viewRectFromLogical:sp.clip];
            clippedOut = !CGRectIntersectsRect(lb.frame, vclip);
        }
        lb.hidden = clippedOut;
        if (!clippedOut && lb.text.length > 0) {
            nonempty++;
            BOOL inWindow = lb.window != nil;
            BOOL alphaOk = lb.alpha > 0.01;
            BOOL inBounds = CGRectIntersectsRect(lb.frame, hostBounds);
            if (inWindow && alphaOk && inBounds) visible++;
        }
    }
    if (deferredText) {
        __weak typeof(self) ws = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(ws) s2 = ws;
            if (!s2) return;
            if (bar) s2.lastSigB = 0; else s2.lastSigC = 0;
            if (s2.link.paused && !s2.hidden && !s2.panelSuspended) s2.link.paused = NO;
        });
    }
    if (bar) { self.labelNonemptyCountB = nonempty; self.labelVisibleCountB = visible; }
    else { self.labelNonemptyCount = nonempty; self.labelVisibleCount = visible; }
}
// -35 B16：脏帧签名（数值混合，禁每帧堆分配）
- (uint64_t)mix:(uint64_t)h v:(uint64_t)v { return h ^ (v + 0x9e3779b97f4a7c15ULL + (h << 6) + (h >> 2)); }
- (uint64_t)bits:(CGFloat)d { uint64_t u; memcpy(&u, &d, 8); return u; }
- (uint64_t)contentSig {
    DgScreenState *s = [DgScreenState shared];
    uint64_t h = 1469598103934665603ULL;
    h = [self mix:h v:(uint64_t)s.page];
    h = [self mix:h v:(uint64_t)(s.opened.pid)];
    // R51：当前漫游模式变化时刷新高亮（点模式后立即重绘，不等播放状态推送）
    id roamModeObj = [[CalenorConfig shared] objectForKey:@"roam_mode" default:@"默认模式"];
    uint64_t roamModeHash = [roamModeObj isKindOfClass:[NSString class]] ? (uint64_t)[(NSString *)roamModeObj hash] : 0;
    h = [self mix:h v:roamModeHash];
    h = [self mix:h v:(uint64_t)(s.lastQuery ? s.lastQuery.hash : 0)];
    h = [self mix:h v:(uint64_t)(s.artist.aid ? s.artist.aid.hash : (s.artist.name ? s.artist.name.hash : 0))];
    h = [self mix:h v:(uint64_t)s.hasBackPage];
    h = [self mix:h v:(uint64_t)s.backPage];
    h = [self mix:h v:[self bits:self.screen.tracks.scrollPos]];
    h = [self mix:h v:[self bits:self.lastAlpha]];
    h = [self mix:h v:(uint64_t)DgSpringActiveCount];
    h = [self mix:h v:(uint64_t)s.coverView];
    h = [self mix:h v:(uint64_t)(self.screen.tracks.filterText ? self.screen.tracks.filterText.hash : 0)];
    h = [self mix:h v:(uint64_t)self.screen.tracks.filterFocused];
    h = [self mix:h v:(uint64_t)self.screen.tracks.listRows];
    h = [self mix:h v:(uint64_t)(self.screen.sidebar.searchText ? self.screen.sidebar.searchText.hash : 0)];
    h = [self mix:h v:(uint64_t)self.screen.sidebar.searchFocused];
    h = [self mix:h v:(uint64_t)self.screen.sidebar.menuOpen];
    h = [self mix:h v:(uint64_t)self.screen.login.visible];
    h = [self mix:h v:(uint64_t)self.screen.party.codeFocused];
    h = [self mix:h v:(uint64_t)self.screen.party.proxyFocused];
    h = [self mix:h v:(uint64_t)self.screen.tracks.listRows];
    h = [self mix:h v:[self bits:self.screen.grid.gridPos]]; // -42 R13 E2：网格 _pos/_target 入内容签名，收尾期间签名变化不被 idle 停帧
    h = [self mix:h v:[self bits:self.screen.grid.gridTarget]];
    h = [self mix:h v:[self bits:DgContentScale]];
    h = [self mix:h v:[self bits:DgFontScale]];
    // -43 R14：推荐/榜单计数、加载翻转、变体就绪计数入内容签名（打破暂停↔不请求循环）
    DgLibrary *lib = [DgLibrary shared];
    h = [self mix:h v:(uint64_t)lib.playlists.count];
    h = [self mix:h v:(uint64_t)lib.playlistsLoading];
    h = [self mix:h v:(uint64_t)lib.recommend.count];
    h = [self mix:h v:(uint64_t)lib.recommendGeneration]; // R110：刷新后同数量也能触发重绘
    h = [self mix:h v:(uint64_t)lib.charts.count];
    h = [self mix:h v:(uint64_t)lib.recommendLoading];
    h = [self mix:h v:(uint64_t)lib.chartsLoading];
    h = [self mix:h v:(uint64_t)(lib.searchResults ? lib.searchResults.count : 0)];
    h = [self mix:h v:(uint64_t)(lib.searchArtists ? lib.searchArtists.count : 0)];
    h = [self mix:h v:(uint64_t)(lib.searchPlaylists ? lib.searchPlaylists.count : 0)];
    h = [self mix:h v:(uint64_t)lib.searching];
    h = [self mix:h v:(uint64_t)(lib.searchError ? lib.searchError.hash : 0)];
    h = [self mix:h v:(uint64_t)(lib.status ? lib.status.hash : 0)];
    h = [self mix:h v:(uint64_t)lib.liking];
    h = [self mix:h v:(uint64_t)lib.adding];
    h = [self mix:h v:(uint64_t)(lib.addTargets ? lib.addTargets.count : 0)];
    h = [self mix:h v:(uint64_t)lib.addTargetsLoading];
    // R34：歌单曲目异步加载 / 歌手页解析与加载必须进签名（listRows 只是视口行数）
    long long openedPid = s.opened.pid;
    if (openedPid != 0) {
        NSArray *openedTracks = [lib tracks:openedPid];
        NSArray *openedProgress = [lib trackProgress:openedPid];
        h = [self mix:h v:(uint64_t)(openedTracks ? openedTracks.count : 0)];
        h = [self mix:h v:(uint64_t)[lib loadingTracks:openedPid]];
        h = [self mix:h v:(uint64_t)(openedProgress ? openedProgress.count : 0)];
    }
    if (s.artist.aid.length) {
        DgArtist *ar = [lib artist:s.artist.aid];
        NSArray *albums = [lib artistAlbums:s.artist.aid];
        h = [self mix:h v:(uint64_t)(ar ? 1 : 0)];
        h = [self mix:h v:(uint64_t)(ar ? ar.hotSongs.count : 0)];
        h = [self mix:h v:(uint64_t)(albums ? albums.count : 0)];
        h = [self mix:h v:(uint64_t)[lib artistFailed:s.artist.aid]];
    }
    h = [self mix:h v:(uint64_t)[DgCovers shared].variantReadyCount];
    h = [self mix:h v:(uint64_t)[DgCovers shared].decodeOK];
    h = [self mix:h v:(uint64_t)[DgCovers shared].fetchFail];
    h = [self mix:h v:(uint64_t)[DgCovers shared].decodeFail];
    // 列表/播放器当前播放状态（列表正在播放高亮、底栏按钮）也影响内容区
    CalenorPlaybackStore *pb = [CalenorPlaybackStore shared];
    h = [self mix:h v:(uint64_t)pb.trackId];
    h = [self mix:h v:(uint64_t)pb.state];
    DgPlayer *dp = [DgPlayer shared];
    h = [self mix:h v:(uint64_t)(dp.queue ? dp.queue.count : 0)];
    h = [self mix:h v:(uint64_t)dp.shuffle];
    h = [self mix:h v:(uint64_t)dp.repeatOne];
    h = [self mix:h v:(uint64_t)(dp.message ? dp.message.hash : 0)];
    h = [self mix:h v:(uint64_t)([DgAccount shared].avatarUrl ? [DgAccount shared].avatarUrl.hash : 0)];
    // 窗口/视口变化（拖动/缩放/旋转）也必须视为内容变化
    CGRect wr = self.screen.winRect;
    h = [self mix:h v:[self bits:wr.origin.x]]; h = [self mix:h v:[self bits:wr.origin.y]];
    h = [self mix:h v:[self bits:wr.size.width]]; h = [self mix:h v:[self bits:wr.size.height]];
    h = [self mix:h v:[self bits:self.bounds.size.width]]; h = [self mix:h v:[self bits:self.bounds.size.height]];
    return h;
}
- (uint64_t)hoverSig {
    uint64_t h = 1469598103934665603ULL;
    h = [self mix:h v:(uint64_t)self.screen.ui.mx];
    h = [self mix:h v:(uint64_t)self.screen.ui.my];
    return h;
}
// -36 R4：hover 行带→视图 rect（含内容缩放正变换）
- (CGRect)viewRectFromLogical:(CGRect)r {
    CGFloat sc = self.screen.ui.scale, cs = DgContentScale;
    CGRect w = self.screen.winRect;
    CGFloat x = w.origin.x + (r.origin.x - w.origin.x) * cs;
    CGFloat y = w.origin.y + (r.origin.y - w.origin.y) * cs;
    return CGRectMake(x * sc, y * sc, r.size.width * cs * sc, r.size.height * cs * sc);
}
- (CGRect)hoverBand:(NSInteger)row {
    CGRect area = self.screen.tracks.area;
    CGFloat rh = 41.0 / self.screen.ui.scale; // R27 T3/T4：行距 39→41pt，与 Tracks.m listRowHeight 同源
    if (area.size.height <= 0 || row < 0) return CGRectNull;
    CGFloat y = area.origin.y + row * rh;
    if (y > DgBottom(area)) return CGRectNull;
    return [self viewRectFromLogical:DgB(area.origin.x, y, area.size.width, MIN(rh, DgBottom(area) - y))];
}
- (uint64_t)barSig {
    uint64_t h = 1469598103934665603ULL;
    h = [self mix:h v:(uint64_t)(int64_t)([CalenorPlaybackStore shared].currentTime * 4)];
    CGRect pr = self.screen.bar.popupRect;
    h = [self mix:h v:[self bits:pr.origin.x]]; h = [self mix:h v:[self bits:pr.origin.y]];
    h = [self mix:h v:[self bits:pr.size.width]]; h = [self mix:h v:[self bits:pr.size.height]];
    h = [self mix:h v:(uint64_t)self.screen.ui.mx]; h = [self mix:h v:(uint64_t)self.screen.ui.my];
    h = [self mix:h v:(uint64_t)DgSpringActiveCount];
    CalenorPlaybackStore *pb = [CalenorPlaybackStore shared];
    DgPlayer *dp = [DgPlayer shared];
    h = [self mix:h v:(uint64_t)pb.trackId];
    h = [self mix:h v:(uint64_t)pb.state];
    h = [self mix:h v:(uint64_t)(pb.title ? pb.title.hash : 0)];
    h = [self mix:h v:(uint64_t)(pb.artist ? pb.artist.hash : 0)];
    h = [self mix:h v:(uint64_t)(pb.coverURL ? pb.coverURL.hash : 0)];
    h = [self mix:h v:(uint64_t)(int64_t)(pb.duration * 4)];
    h = [self mix:h v:(uint64_t)(pb.lastError ? pb.lastError.hash : 0)];
    h = [self mix:h v:[self bits:(double)dp.volume]]; // R43：不再量化到 1%，滑块逐像素连续重绘
    h = [self mix:h v:(uint64_t)[self.screen.bar isAdjusting]];
    h = [self mix:h v:(uint64_t)dp.shuffle];
    h = [self mix:h v:(uint64_t)dp.repeatOne];
    h = [self mix:h v:(uint64_t)(dp.queue ? dp.queue.count : 0)];
    h = [self mix:h v:(uint64_t)self.screen.lastPageSeen];
    h = [self mix:h v:(uint64_t)self.screen.login.visible];
    CGRect br = self.screen.barRect;
    h = [self mix:h v:[self bits:br.origin.x]]; h = [self mix:h v:[self bits:br.origin.y]];
    h = [self mix:h v:[self bits:br.size.width]]; h = [self mix:h v:[self bits:br.size.height]];
    return h;
}
- (void)openPanelSettings { [self.screen openPanelSettings]; } // -35 A25 公开入口
// -36 自检：perf 均值快照（ms；不足 120 帧按当前累计/帧数）
- (BOOL)proxyListPage:(DgPage)page {
    return page == DgPagePLAYLIST || page == DgPageSEARCH || page == DgPageQUEUE;
}
- (BOOL)proxyGridPage:(DgPage)page {
    return page == DgPageHOME || page == DgPageCHARTS || page == DgPageOWNED || page == DgPageCOLLECTED;
}
- (BOOL)nativeScrollActive {
    // R25 修②：原生单元（proxyScroll + DgNativeCell）这条半成品路径整条停用，回到画布 + 触控拖拽的成熟路径。
    // 停用原因（两处硬伤，均已在代码中核实）：
    //   ① 命中表在 prepare（:352）每帧清空，而 rebuildNativeCells（:1487）每帧读它 → 永远读到空表
    //      → 单元全部隐藏（:1563）、命中表被回写成空（:1496-1497）→ 内容出不来 + 点不中 + 滚动时画布不重绘（:1255）= 画面冻结。
    //   ② 即便命中表非空，cell.frame = hit.bounds（:1518）用的是逻辑坐标，而 nativeContent 处在视图点坐标系
    //      （无缩放变换）→ 单元位置/尺寸整体错位；单元内部又把点除以 s 换回逻辑（:1526-1532），两套坐标混用。
    // 恢复条件：先做「绘制遍末尾快照命中表」+「cell.frame 走 viewRectFromLogical:」两处修正，再把本开关打开。
    // 停用后行为：列表/网格/关于页回到画布整帧重绘 + touchesMoved→dragByRows: 的成熟滚动链路（:2127-2162），
    // 代价是滚动时每帧重绘（比原生路径慢），但内容、点击、滚动三者都恢复正确。
    return NO;
    // 保留原判定，供恢复时直接启用：
    // DgPage page = [DgScreenState shared].page;
    // return page == DgPageARTIST || [self proxyListPage:page] || [self proxyGridPage:page];
}
// P0 第六轮：布局签名（页/歌单/查询/歌手/尺寸），变化才重跑布局遍
- (NSString *)layoutSignature {
    DgScreenState *s = [DgScreenState shared];
    CGSize b = self.bounds.size;
    return [NSString stringWithFormat:@"%ld|%lld|%@|%@|%@|%.1f|%.1f",
            (long)s.page, s.opened.pid, s.lastQuery ?: @"", s.artist.aid ?: @"", s.artist.name ?: @"", b.width, b.height];
}
// 已迁移页模型条目（列表曲目 / 网格歌单）；关于页段落不走单元池
- (NSArray *)nativeModelItems {
    DgPage page = [DgScreenState shared].page;
    DgLibrary *lib = [DgLibrary shared];
    if ([self proxyListPage:page]) {
        NSArray *ct = self.screen.tracks.currentTracks;
        if (ct.count >= 2 && [ct[1] isKindOfClass:[NSArray class]]) return ct[1];
        return @[];
    }
    if ([self proxyGridPage:page]) {
        if (page == DgPageHOME) { NSArray *r = lib.recommend; return (!r || r.count == 0) ? lib.playlists : r; }
        if (page == DgPageCHARTS) return lib.charts ?: @[];
        BOOL owned = (page == DgPageOWNED);
        NSMutableArray *out = [NSMutableArray array];
        for (DgPlaylist *p in lib.playlists) if (p.owned == owned) [out addObject:p];
        return out;
    }
    return @[];
}
// 布局遍：快照现有绘制代码注册的命中矩形/动作（几何同源），重建原生单元池；命中表回写 ui.hits 供既有裁决
- (void)rebuildNativeCells {
    CalenorPerfTouchStage(3); // DeepDiag：单元重建阶段
    NSArray<DgHit *> *live = [self.screen.ui.hits copy];
    NSMutableArray<DgHit *> *cap = [NSMutableArray array];
    for (DgHit *h in live) {
        DgHit *c = [DgHit dequeueHit];
        c.bounds = h.bounds; c.key = h.key; c.action = h.action;
        [cap addObject:c];
    }
    self.cachedHits = cap;
    // 回写命中表：既有 mouseClicked 裁决（host.back > blocker > first-match）原样复用
    [self.screen.ui.hits removeAllObjects];
    [self.screen.ui.hits addObjectsFromArray:cap];

    NSArray *items = [self nativeModelItems];
    DgPage page = [DgScreenState shared].page;
    BOOL list = [self proxyListPage:page];
    CGFloat s = self.screen.ui.scale > 0 ? self.screen.ui.scale : 1.0;
    NSUInteger hitIdx = 0;
    NSUInteger cellIdx = 0;
    for (NSUInteger i = 0; i < items.count; i++) {
        while (hitIdx < cap.count && cap[hitIdx].action == nil) hitIdx++;
        if (hitIdx >= cap.count) break;
        DgHit *hit = cap[hitIdx++];
        DgNativeCell *cell;
        if (cellIdx < self.cellPool.count) cell = self.cellPool[cellIdx];
        else {
            cell = [[DgNativeCell alloc] initWithFrame:hit.bounds];
            [self.nativeContent addSubview:cell];
            [self.cellPool addObject:cell];
        }
        cellIdx++;
        cell.hidden = NO;
        cell.frame = hit.bounds;
        cell.onTap = hit.action;
        if (list) {
            DgTrack *t = (DgTrack *)items[i];
            cell.title.text = t.name ?: @"";
            cell.subtitle.text = [t.artists componentsJoinedByString:@" / "];
            cell.cover.image = [DgCovers.shared trackRounded:t factor:0.15f];
            CGFloat k = DgPhoneLayoutScale(); // B1：手机端行内封面/字号/行高 ×1.05；列宽不变
            CGRect cover = CGRectMake(4.0 / s, 4.0 / s, 34.0 * k / s, 34.0 * k / s);
            cell.cover.frame = cover;
            CGFloat labelGap = DgIsPhone() ? 16.0 / s : 12.0 / s; // R21 A6：手机端封面→歌名间距加宽，避免粘连
            cell.title.font = DgLabelFont(DgFontRegular, 14.0 * k);
            cell.subtitle.font = DgLabelFont(DgFontRegular, 11.0 * k);
            cell.title.frame = CGRectMake(CGRectGetMaxX(cover) + labelGap, 4.0 / s, hit.bounds.size.width - CGRectGetMaxX(cover) - labelGap - 4.0 / s, 18.0 * k / s);
            cell.subtitle.frame = CGRectMake(CGRectGetMaxX(cover) + labelGap, 21.0 * k / s, hit.bounds.size.width - CGRectGetMaxX(cover) - labelGap - 4.0 / s, 14.0 / s);
        } else {
            DgPlaylist *p = (DgPlaylist *)items[i];
            cell.title.text = p.name ?: @"";
            cell.subtitle.text = @"";
            cell.cover.image = [DgCovers.shared playlistRounded:p factor:0.08f];
            cell.cover.frame = CGRectMake(0, 0, hit.bounds.size.width, hit.bounds.size.width);
            cell.title.frame = CGRectMake(2.0, hit.bounds.size.width + 8.0 / self.screen.ui.scale, hit.bounds.size.width - 4.0, 15.0);
        }
    }
    // 关于页 ARTIST：头像 UIImageView + 名称/简介多行 UILabel，几何取 artistPage.area（空则回退 winRect），同一份代码口径
    if (page == DgPageARTIST) {
        DgArtistRef *ref = [DgScreenState shared].artist;
        DgArtist *info = (ref.aid.length > 0) ? [DgLibrary.shared artist:ref.aid] : nil;
        DgNativeCell *cell;
        if (self.cellPool.count > 0) cell = self.cellPool[0];
        else { cell = [[DgNativeCell alloc] init]; [self.nativeContent addSubview:cell]; [self.cellPool addObject:cell]; }
        cell.hidden = NO; cell.onTap = nil;
        CGRect area = self.screen.artistPage.area;
        if (CGRectIsEmpty(area)) area = self.screen.winRect;
        CGRect vf = [self viewRectFromLogical:area];
        cell.frame = vf;
        cell.cover.image = (info && info.picUrl.length > 0) ? [DgCovers.shared roundedIdentity:info.aid url:info.picUrl factor:0.5f] : nil;
        cell.title.text = info.name ?: (ref.name ?: @"");
        cell.subtitle.text = info.brief ?: @"";
        cell.subtitle.numberOfLines = 0;
        cell.cover.frame = CGRectMake(0.0, 0.0, 56.0 * s, 56.0 * s);
        cell.title.frame = CGRectMake(66.0 * s, 0.0, vf.size.width - 66.0 * s, 20.0 * s);
        cell.subtitle.frame = CGRectMake(0.0, 66.0 * s, vf.size.width, MAX(0.0, vf.size.height - 66.0 * s));
        cellIdx = 1;
    }
    for (NSUInteger k = cellIdx; k < self.cellPool.count; k++) self.cellPool[k].hidden = YES;
    // 空/加载/错态：静态 UILabel 覆盖层，仅布局变化帧更新，不随 offset 重绘
    NSString *status = [DgLibrary shared].status;
    if (!status.length) {
        if (items.count == 0) {
            if ([self proxyListPage:page] && [DgLibrary shared].searching) status = @"Loading...";
            else status = @"No results";
        }
    }
    if (status.length) {
        self.statusLabel.hidden = NO;
        self.statusLabel.text = status;
        CGRect sa = CGRectIsEmpty(self.screen.artistPage.area) ? self.screen.winRect : self.screen.artistPage.area;
        CGRect sv = [self viewRectFromLogical:DgB(sa.origin.x + 12.0 / s, sa.origin.y + 12.0 / s, sa.size.width - 24.0 / s, 60.0 / s)];
        self.statusLabel.frame = sv;
    } else {
        self.statusLabel.hidden = YES;
    }
}
// 封面局部刷新：只更新可见单元封面，不重跑布局遍（行数未变）
- (void)refreshNativeCovers {
    NSArray *items = [self nativeModelItems];
    DgPage page = [DgScreenState shared].page;
    BOOL list = [self proxyListPage:page];
    for (NSUInteger i = 0; i < MIN(items.count, self.cellPool.count); i++) {
        DgNativeCell *cell = self.cellPool[i];
        if (cell.hidden) continue;
        if (list) { DgTrack *t = (DgTrack *)items[i]; cell.cover.image = [DgCovers.shared trackRounded:t factor:0.15f]; }
        else { DgPlaylist *p = (DgPlaylist *)items[i]; cell.cover.image = [DgCovers.shared playlistRounded:p factor:0.08f]; }
    }
}
- (void)updateProxyScrollContent {
    if (!self.proxyScroll) return;
    DgScreenState *state = [DgScreenState shared];
    CGSize bound = self.bounds.size;
    DgPage page = state.page;
    BOOL nativeEnabled = [self nativeScrollActive];
    if (self.proxyScroll.panGestureRecognizer.enabled != nativeEnabled) {
        self.proxyScroll.panGestureRecognizer.enabled = nativeEnabled;
    }
    // 原生滚动路径停用期（nativeScrollActive=NO）：proxyScroll/nativeContent 只作占位，
    // 每帧回写 contentSize / contentOffset / nativeContent.frame 只会触发无用的视图布局遍，属纯浪费；
    // 直接把代理尺寸归位后返回，正文列表走画布 + 触控拖拽成熟路径（见 nativeScrollActive 停用说明）。
    if (!nativeEnabled) {
        // R47：native 停用期 proxyScroll 仅作占位；contentSize 不变时不再每帧回写（避免无谓布局遍）。
        if (!CGSizeEqualToSize(self.proxyScroll.contentSize, bound)) self.proxyScroll.contentSize = bound;
        return;
    }
    // -43 R20 L2 单位对齐：代理 offset/contentSize 为视图点；area/滚动状态为逻辑单位，点 = 逻辑 × ui.scale
    CGFloat s = self.screen.ui.scale > 0 ? self.screen.ui.scale : 1.0;
    CGFloat areaHPt = bound.height, maxYPt = 0.0, currentYPt = 0.0;
    if (page == DgPageARTIST) {
        areaHPt = self.screen.artistPage.area.size.height * s;
        maxYPt = self.screen.artistPage.aboutMaxScroll * s;
        currentYPt = self.screen.artistPage.aboutPos * s;
    } else if ([self proxyListPage:page]) {
        CGFloat rhPt = self.screen.tracks.listRowHeight * s;
        areaHPt = self.screen.tracks.area.size.height * s;
        maxYPt = self.screen.tracks.listMaxScrollRows * rhPt;
        currentYPt = self.screen.tracks.scrollPos * rhPt;
    } else if ([self proxyGridPage:page]) {
        areaHPt = self.screen.grid.area.size.height * s;
        maxYPt = self.screen.grid.gridMaxScroll * s;
        currentYPt = self.screen.grid.gridPos * s;
    } else {
        self.proxyScroll.contentSize = bound;
        self.proxyScroll.contentOffset = CGPointZero;
        return;
    }
    self.proxyScroll.contentSize = CGSizeMake(bound.width, MAX(bound.height, areaHPt + maxYPt));
    self.nativeContent.frame = CGRectMake(0.0, 0.0, self.proxyScroll.contentSize.width, self.proxyScroll.contentSize.height);
    // -43 R20 L1：拖拽/减速/回弹期间不用钳制后的状态反向回写 offset——否则顶部下拉/底部拉出的回弹每帧被抵消；
    // 仅在代理空闲（翻页、外部跳转、滚动条定位等）时把状态同步回代理。
    BOOL proxyActive = self.proxyScroll.tracking || self.proxyScroll.dragging || self.proxyScroll.isDecelerating;
    if (!proxyActive && fabs(self.proxyScroll.contentOffset.y - currentYPt) > 1.0) {
        [self.proxyScroll setContentOffset:CGPointMake(0.0, currentYPt) animated:NO];
    }
}
- (void)scrollViewDidScroll:(UIScrollView *)scrollView {
    if (scrollView != self.proxyScroll) return;
    self.proxyContentOffsetY = scrollView.contentOffset.y;
    CGFloat s = self.screen.ui.scale > 0 ? self.screen.ui.scale : 1.0; // -43 R20：点→逻辑单位换算
    DgPage page = [DgScreenState shared].page;
    if (page == DgPageARTIST) {
        [self.screen.artistPage setAboutOffsetY:scrollView.contentOffset.y / s];
    } else if ([self proxyListPage:page]) {
        CGFloat rhPt = self.screen.tracks.listRowHeight * s;
        [self.screen.tracks setListOffsetY:scrollView.contentOffset.y rowHeight:rhPt];
    } else if ([self proxyGridPage:page]) {
        [self.screen.grid setGridOffsetY:scrollView.contentOffset.y / s];
    }
    [self applyHeaderCollapse]; // R21 B8：offset 链路驱动头部原生标签折叠（零 CG 重绘）
    [self wake];
}

// R21 B8：下滑自动隐藏/压缩头部。阈值 24pt（逻辑），线性缓动；仅当折叠系数变化 >0.02 才写原生标签 alpha，
// 不每帧写视图、不新建对象、不改滚动承载/签名门控。被折叠的是池化头部标题/副标题 UILabel；
// 行/网格封面为原生单元，已随 proxyContent 自然滚出视口。
- (void)applyHeaderCollapse {
    if (!DgIsPhone()) { self.headerCollapse = 0; self.lastHeaderCollapse = 0; return; }
    DgPage page = [DgScreenState shared].page;
    CGFloat offPt = 0.0;
    if ([self proxyListPage:page]) {
        offPt = self.screen.tracks.scrollPos * self.screen.tracks.listRowHeight * self.screen.ui.scale;
    } else if ([self proxyGridPage:page]) {
        offPt = self.screen.grid.gridPos * self.screen.ui.scale;
    } else {
        offPt = self.screen.artistPage.aboutPos * self.screen.ui.scale;
    }
    const CGFloat kThresholdPt = 24.0f; // 下滑 24pt 起开始折叠；超过即全淡出头部文字
    CGFloat factor = MIN(1.0f, MAX(0.0f, offPt / kThresholdPt));
    self.headerCollapse = factor;
    if (fabs(factor - self.lastHeaderCollapse) < 0.02f) return; // 签名早退：系数未跨过死区不写视图
    self.lastHeaderCollapse = factor;
    CGFloat a = 1.0f - factor;
    for (NSUInteger i = 0; i < MIN(2, self.textLabelPool.count); i++) {
        UILabel *lb = self.textLabelPool[i];
        if (!lb.hidden) lb.alpha = a;
    }
}
- (CGFloat)intervalPercentile:(CGFloat)q {
    NSUInteger n = _frameRingCount;
    if (n == 0) return 0.0;
    double buf[120];
    for (NSUInteger i = 0; i < n; i++) buf[i] = _frameRing[(_frameRingHead - n + i + 120) % 120];
    qsort(buf, n, sizeof(double), DgCmpDouble);
    NSUInteger idx = MIN(n - 1, (NSUInteger)(q * (CGFloat)(n - 1)));
    return (CGFloat)buf[idx];
}
- (CGFloat)intervalMax {
    CGFloat max = 0.0;
    for (NSUInteger i = 0; i < _frameRingCount; i++) max = MAX(max, (CGFloat)_frameRing[i]);
    return max;
}
- (void)updateDiagnosticLabel {
    // -43 R20：开关走心跳缓存的 BOOL，静止期不每帧读配置字典；hidden 仅在状态翻转时写入
    BOOL show = self.diagCachedEnabled;
    if (self.diagnosticLabel.hidden == show) self.diagnosticLabel.hidden = !show;
    if (!show) return;
    NSDictionary *rep = [CalenorDangoSelfCheck currentReport];
    NSDictionary *perf = self.perfSnapshot;
    NSDictionary *glyph = rep[@"glyph_hit_count"];
    NSDictionary *grid = rep[@"home_rows_real_vs_fit"];
    NSDictionary *glass = rep[@"glass_runtime"];
    NSDictionary *back = rep[@"back_hit"];
    NSDictionary *motion = rep[@"motion_blur"];
    MGSettings *settings = [MGSettings sharedSettings];
    MGBlurEngine *engine = [MGBlurEngine sharedEngine];
    NSInteger glyphHit = [glyph[@"line_cache_hit"] integerValue];
    NSInteger cols = [grid[@"cols"] integerValue];
    BOOL glassOn = [glass[@"ui_glass_on_resolved"] boolValue];
    BOOL backHit = [back[@"action_invoked"] boolValue];
    double mean = [perf[@"mean_ms"] doubleValue];
    double p50 = [perf[@"frame_interval_p50_ms"] doubleValue];
    double p95 = [perf[@"frame_interval_p95_ms"] doubleValue];
    NSString *scroll = perf[@"scroll_backend"] ?: @"manual";
    BOOL motionOn = motion ? [motion[@"on"] boolValue] : settings.masterEnabled;
    double intensity = motion ? [motion[@"intensity"] doubleValue] : settings.intensity;
    NSString *backend = motion ? (motion[@"backend"] ?: @"unknown") : (engine.backend ?: @"unknown");
    double motionCost = motion ? [motion[@"frame_cost_ms"] doubleValue] : engine.lastFrameCostMs;
    // -43 R20：上一次滚动会话小段（帧/丢帧/p95/prep/pass1/pass2）
    NSInteger sFrames = [perf[@"scroll_frames"] integerValue];
    NSInteger sDrop = [perf[@"scroll_dropped"] integerValue];
    double sp95 = [perf[@"scroll_interval_p95_ms"] doubleValue];
    double spre = [perf[@"scroll_prepare_ms"] doubleValue];
    double sp1 = [perf[@"scroll_pass1_ms"] doubleValue];
    double sp2 = [perf[@"scroll_pass2_ms"] doubleValue];
    NSString *scrollSeg = [NSString stringWithFormat:@" scroll drop=%ld/%ld p95=%.1fms prep=%.1f p1=%.1f p2=%.1f",
                           (long)sDrop, (long)sFrames, sp95, spre, sp1, sp2];
    self.diagnosticLabel.text = [NSString stringWithFormat:@"glyph=%ld cols=%ld glass=%@ back=%@ perf=%.1f/%.1f/%.1fms scroll=%@ motion=%@ %.0f%% %@ %.1fms%@",
                                 (long)glyphHit, (long)cols, glassOn ? @"on" : @"off", backHit ? @"hit" : @"miss",
                                 mean, p50, p95, scroll, motionOn ? @"on" : @"off", intensity * 100.0, backend, motionCost, scrollSeg];
}
- (NSDictionary *)perfSnapshot {
    // -37 J9：三阶段独立分母；预算按屏幕刷新率折算（120Hz=8.33ms）
    CGFloat np = self.perfFramesPrep > 0 ? self.perfFramesPrep : 1;
    CGFloat n1 = self.perfFramesPass1 > 0 ? self.perfFramesPass1 : 1;
    CGFloat n2 = self.perfFrames > 0 ? self.perfFrames : 1;
    CGFloat fps = [UIScreen mainScreen].maximumFramesPerSecond;
    CGFloat p = self.perfPrep / np, p1 = self.perfPass1 / n1, p2 = self.perfPass2 / n2;
    return @{ @"prepare": @(p), @"pass1": @(p1), @"pass2": @(p2), @"mean_ms": @((p + p1 + p2) / 3.0),
              @"frames": @(self.perfFrames), @"frames_prep": @(self.perfFramesPrep), @"frames_pass1": @(self.perfFramesPass1),
              @"budget": @(fps > 0 ? 1000.0 / fps : 16.7), @"spring_active_current": @(DgSpringActiveCount),
              // -43 R16：卡顿/重绘/休眠/代理滚动/封面主线程派生/毛玻璃 FX 建销取证
              @"frame_interval_p50_ms": @([self intervalPercentile:0.50]),
              @"frame_interval_p95_ms": @([self intervalPercentile:0.95]),
              @"frame_interval_max_ms": @([self intervalMax]),
              @"dropped_frames": @(self.droppedFrames),
              @"dirty_full_frames": @(self.dirtyFullFrames),
              @"dirty_partial_frames": @(self.dirtyPartialFrames),
              @"idle_pause_enter": @(self.idlePauseEnters),
              @"idle_pause_exit": @(self.idlePauseExits),
              @"main_thread_block_ms": @(self.lastFrameTickMs),
              @"proxy_content_offset_y": @(self.proxyContentOffsetY),
              @"cover_derive_main_count": @([DgCovers shared].coverDeriveMainCount),
              @"cover_derive_main_us": @([DgCovers shared].coverDeriveMainUs),
              @"glass_fx_create": @([CalenorTheme shared].glassFxCreateCount),
              @"glass_fx_destroy": @([CalenorTheme shared].glassFxDestroyCount),
              // -43 R20：滚动会话取证（上一次滚动会话；非滚动期保留冻结值）
              @"scroll_frames": @(self.scrollFrames),
              @"scroll_dropped": @(self.scrollDropped),
              @"scroll_interval_p50_ms": @([self scrollIntervalPercentile:0.50]),
              @"scroll_interval_p95_ms": @([self scrollIntervalPercentile:0.95]),
              @"scroll_interval_max_ms": @([self scrollIntervalMax]),
              @"scroll_main_thread_max_ms": @(self.scrollMainThreadMaxMs),
              @"scroll_prepare_ms": @(self.scrollFrames > 0 ? self.scrollPrepSumMs / self.scrollFrames : 0.0),
              @"scroll_pass1_ms": @(self.scrollFrames > 0 ? self.scrollPass1SumMs / self.scrollFrames : 0.0),
              @"scroll_pass2_ms": @(self.scrollFrames > 0 ? self.scrollPass2SumMs / self.scrollFrames : 0.0),
              @"scroll_cover_derive_main_count": @([DgCovers shared].coverDeriveMainCount - self.scrollCoverDeriveBase),
              // -43 R20：双 pass µs 级绘制耗时（last/max/mean）
              @"draw_pass1_us_last": @(self.drawPass1UsLast),
              @"draw_pass1_us_max": @(self.drawPass1UsMax),
              @"draw_pass1_us_mean": @(self.drawPass1Frames > 0 ? self.drawPass1UsSum / self.drawPass1Frames : 0.0),
              @"draw_pass2_us_last": @(self.drawPass2UsLast),
              @"draw_pass2_us_max": @(self.drawPass2UsMax),
              @"draw_pass2_us_mean": @(self.drawPass2Frames > 0 ? self.drawPass2UsSum / self.drawPass2Frames : 0.0),
              // P0 第四轮：分段耗时（total/layout/text/glass）+ CJK 光栅缓存与线程取证
              @"draw_pass_total_us_mean": @((self.drawPass1UsSum + self.drawPass2UsSum) / (CGFloat)MAX(1, self.drawPass1Frames + self.drawPass2Frames)),
              @"draw_pass_layout_us_mean": @(self.perfFramesPrep > 0 ? self.perfPrep / self.perfFramesPrep * 1000.0 : 0.0),
              @"draw_pass_text_us_mean": @(DgTextDrawFrames > 0 ? DgTextDrawUsSum / DgTextDrawFrames : 0.0),
              @"draw_pass_glass_us_last": @(self.drawGlassUsLast),
              @"cjk_cache_miss_last_second": @(DgCjkCacheMissLastSecond()),
              @"cjk_draw_thread_is_main": @(DgCjkDrawThreadIsMain),
              // -43 R20：封面解码计数（复用 DgCovers 既有 decodeOK/decodeFail，不新增计数器）
              @"cover_decode_count": @([DgCovers shared].decodeOK + [DgCovers shared].decodeFail),
              @"cover_decode_fail_count": @([DgCovers shared].decodeFail),
              // P0 第五轮：滚动/文字实现口径取证（实现迁移状态如实上报；未真机验证前不宣称达标）
              @"dango_scroll_impl": self.proxyScroll ? @"native_uiscrollview" : @"manual",
              @"dango_text_impl": @"uilabel",
              @"dango_label_nonempty_count": @(self.labelNonemptyCount + self.labelNonemptyCountB),
              @"dango_label_visible_count": @(self.labelVisibleCount + self.labelVisibleCountB),
              @"scroll_redraw_per_offset_change": @(self.scrollRedrawPerOffsetChange),
              @"scroll_backend": self.proxyScroll ? @"proxy_uiscrollview" : @"manual" };
}
// -43 R20：自检 scroll_perf 子字典（仅滚动/绘制耗时相关键，供 SelfCheck 输出）
- (NSDictionary *)scrollPerfSnapshot {
    NSDictionary *all = [self perfSnapshot];
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    for (NSString *k in all) {
        if ([k hasPrefix:@"scroll_"] || [k hasPrefix:@"draw_pass"] || [k hasPrefix:@"cover_decode"] || [k hasPrefix:@"cjk_"] || [k hasPrefix:@"dango_"]) out[k] = all[k];
    }
    return out;
}
- (void)wake { if (!self.hidden && !self.panelSuspended && self.link.paused) { self.lastFrameTime=0; self.link.paused=NO; } }

// R68：关闭面板后零后台开销——暂停帧循环与心跳；下次打开立即恢复。
- (void)suspendForPanelHidden {
    self.panelSuspended = YES;
    self.link.paused = YES;
    [self.hbTimer invalidate];
    self.hbTimer = nil;
    [self.inputField resignFirstResponder];
}
- (void)resumeForPanelShown {
    if (!self.panelSuspended) return;
    self.panelSuspended = NO;
    if (!self.hidden) {
        if (!self.hbTimer) {
            self.hbTimer = [NSTimer timerWithTimeInterval:0.5 target:self selector:@selector(heartbeat) userInfo:nil repeats:YES];
            [[NSRunLoop mainRunLoop] addTimer:self.hbTimer forMode:NSRunLoopCommonModes];
        }
        self.lastFrameTime = 0;
        // R107：宿主重新显示时强制清玻璃签名/槽位哈希，下一帧 syncGlass 完整补挂（修 host_back 漏刷）
        CalenorPanelPerfScopeEnter(CalenorPanelPerfTagHostShowForce);
        [[CalenorTheme shared] invalidateAllGlassPanels];
        self.lastSlotHashA = 0; self.lastSlotHashB = 0;
        self.lastSyncGlassOnA = !DgGlassBackendEnabled; self.lastSyncGlassOnB = !DgGlassBackendEnabled;
        self.lastSigC = 0; self.lastSigB = 0; self.lastHoverSig = 0;
        CalenorPanelPerfScopeExit(CalenorPanelPerfTagHostShowForce);
        [self wake];
    }
}
// R25 需求2：转场前停机。顺序很重要——先停 displayLink（否则下一帧还会 syncGlass / syncTextLabels），
// 再隐藏（隐藏本身也会 pause link），最后把两个玻璃宿主清空，避免残留的 UIVisualEffectView
// 在窗口上继续参与合成造成「卡一下」。
- (void)prepareForTeardown {
    [self.link invalidate]; self.link = nil;
    [self.hbTimer invalidate]; self.hbTimer = nil;
    [self.inputField resignFirstResponder];
    self.hidden = YES;
    self.alpha = 1.0; self.transform = CGAffineTransformIdentity; // R25：残留 transform/alpha 一律复位
    for (DgGlassPanelView *v in self.glassPoolA) { v.hidden = YES; [v removeFromSuperview]; }
    for (DgGlassPanelView *v in self.glassPoolB) { v.hidden = YES; [v removeFromSuperview]; }
    [self.glassPoolA removeAllObjects]; [self.glassPoolB removeAllObjects];
    // R34：复用视图复位全部瞬时状态；玻璃池清空后哈希必须同步失效，否则复用后 syncGlass 早退不建池。
    self.moved = NO; self.dragMode = NO; self.twoFinger = NO; self.touching = NO;
    self.inputTarget = 0; self.lastTouch = CGPointMake(-1, -1);
    self.lastSigC = 0; self.lastSigB = 0; self.lastHoverSig = 0; self.lastHoverRow = -1;
    self.lastSlotHashA = 0; self.lastSlotHashB = 0;
    self.lastSyncGlassOnA = !DgGlassBackendEnabled; self.lastSyncGlassOnB = !DgGlassBackendEnabled;
    self.settledAlpha = -1.0;
    [self.screen.ui.hits removeAllObjects];
}
- (void)setHidden:(BOOL)hidden {
    BOOL wasHidden = self.hidden;
    [super setHidden:hidden];
    if (hidden) {
        self.link.paused = YES;
        [self.inputField resignFirstResponder];
    } else {
        self.lastFrameTime = 0;
        if (wasHidden) { // R107：复用/重新显示强制补帧与玻璃重挂
            CalenorPanelPerfScopeEnter(CalenorPanelPerfTagHostShowForce);
            self.lastSlotHashA = 0; self.lastSlotHashB = 0;
            self.lastSyncGlassOnA = !DgGlassBackendEnabled; self.lastSyncGlassOnB = !DgGlassBackendEnabled;
            self.lastSigC = 0; self.lastSigB = 0; self.lastHoverSig = 0;
            CalenorPanelPerfScopeExit(CalenorPanelPerfTagHostShowForce);
        }
        [self wake];
    }
}
// -35 B16：2Hz 心跳——外部状态（玻璃开关/播放进度/卡片 frame/页）变化时唤醒停帧的 link
- (void)heartbeat {
    if (self.expStaticShell) return; // 静态壳：心跳/唤醒/玻璃快照全部不跑
    if (self.hidden || self.panelSuspended) return;
    CalenorConfig *config = [CalenorConfig shared];
    self.diagCachedEnabled = [config boolForKey:@"dango_show_diagnostics" default:NO]; // -43 R20：2Hz 刷新诊断开关缓存，避免 frameTick 每帧读配置
    NSUInteger configVersion = config.configVersion;
    BOOL appearanceChanged = configVersion != self.hbConfigVersion;
    if (appearanceChanged) {
        self.hbConfigVersion = configVersion;
        self.lastSigC = 0;
        self.lastSigB = 0;
    }
    BOOL ge = [CalenorTheme shared].glassEnabled;
    NSTimeInterval ct = [CalenorPlaybackStore shared].currentTime;
    CGRect cf = self.screen.frameProvider ? self.screen.frameProvider() : CGRectZero;
    NSInteger pg = [DgScreenState shared].page;
    self.hbPlaying = (ct != self.hbTime);
    // -37 J8：唤醒面补 trackId 与封面解码完成（idle 期封面到达/切歌不再漏唤醒）
    long long tid = [CalenorPlaybackStore shared].trackId;
    NSUInteger dec = [DgCovers shared].decodeOK;
    // -43 R14：推荐/榜单计数、加载翻转、变体就绪计数并入心跳唤醒面
    DgLibrary *lib = [DgLibrary shared];
    NSInteger rc = (NSInteger)lib.recommend.count, cc = (NSInteger)lib.charts.count;
    BOOL rl = lib.recommendLoading, cl = lib.chartsLoading;
    NSUInteger vr = [DgCovers shared].variantReadyCount;
    BOOL sigDirty = ([self contentSig] != self.lastSigC) || ([self barSig] != self.lastSigB);
    BOOL frameChanged = !CGRectEqualToRect(cf, self.hbFrame);
    if (frameChanged) { self.lastSigC = 0; self.lastSigB = 0; self.lastHoverSig = 0; }
    if (appearanceChanged || ge != self.hbGlass || self.hbPlaying || frameChanged || pg != self.hbPage
        || tid != self.hbTrackId || dec != self.hbDecode
        || vr != self.hbVariantReady || rc != self.hbRecCount || cc != self.hbChartCount
        || rl != self.hbRecLoad || cl != self.hbChartLoad || sigDirty) {
        self.hbGlass = ge; self.hbTime = ct; self.hbFrame = cf; self.hbPage = pg;
        self.hbTrackId = tid; self.hbDecode = dec;
        self.hbVariantReady = vr; self.hbRecCount = rc; self.hbChartCount = cc;
        self.hbRecLoad = rl; self.hbChartLoad = cl;
        [self wake];
    }
}
// -35 A27：侧栏快捷四图标通知接线（①主题轮换降级登记 ②字号档 ③内容缩放档 ④刷新库）
- (void)quickAction:(NSNotification *)n {
    NSInteger idx = [n.object integerValue];
    [self wake];
    if (idx == 0) {
        // R26 定稿：0=调色板 → 毛玻璃质感两档循环（更通透 ↔ 更磨砂）。
        // 原 idx0 的「玻璃总开关」按用户定稿挪到 idx2「主题」，这里改管档位，避免两颗按钮做同一件事。
        CalenorTheme *t = [CalenorTheme shared];
        CalenorGlassTier next = (t.glassTier == CalenorGlassTierClear) ? CalenorGlassTierFrost : CalenorGlassTierClear;
        t.glassTier = next;
        [CalenorUISfx play:CalenorSfxClick];
        [CalenorToastView showToast:(next == CalenorGlassTierClear ? @"玻璃质感：更通透" : @"玻璃质感：更磨砂") isError:NO];
        [[CalenorConfig shared] saveNow];
        [[CalenorTheme shared] invalidateAllGlassPanels]; // 清签名缓存，强制已挂载面板按新档重应用
        [CalenorMenuPanel reloadGlassAppearance];
        [[CalenorIslandHUD shared] reloadAppearance];
        [[CalenorVinylPlayerPopup shared] reloadGlassAppearance];
        [[CalenorConsoleUI shared] refreshWrapScrim]; // -35 B11 同步
    } else if (idx == 1) {
        [CalenorUISfx play:CalenorSfxClick]; // A.3：字号切换点按
        DgFontScale = (DgFontScale < 0.95f) ? 1.0f : (DgFontScale < 1.05f ? 1.1f : 0.9f);
        [CalenorToastView showToast:[NSString stringWithFormat:@"界面字号 %.1f×", DgFontScale] isError:NO];
    } else if (idx == 2) {
        // R26 定稿：2=主题 → 循环切换「浅色主题（毛玻璃开）→ 关掉毛玻璃 → 再点一下又打开毛玻璃」。
        // 用户原话：「分享」换成「主题」，点一下循环切换 —— 浅色主题 → 关掉毛玻璃 → 再点一下又打开毛玻璃。
        // 宿主 CalenorTheme 仅浅色 Token（-33 A2 全仓核实无 dark 分支），所以「主题」= 浅色 + 玻璃开/关两态循环。
        CalenorTheme *t = [CalenorTheme shared];
        if (!t.glassEnabled) {
            t.glassEnabled = YES;
            [CalenorUISfx play:CalenorSfxOn];
            [CalenorToastView showToast:@"主题：浅色主题（毛玻璃已打开）" isError:NO];
        } else {
            t.glassEnabled = NO;
            [CalenorUISfx play:CalenorSfxOff];
            [CalenorToastView showToast:@"主题：已关掉毛玻璃" isError:NO];
        }
        [[CalenorConfig shared] saveNow];
        [CalenorMenuPanel reloadGlassAppearance];
        [[CalenorIslandHUD shared] reloadAppearance];
        [[CalenorVinylPlayerPopup shared] reloadGlassAppearance];
        [[CalenorConsoleUI shared] refreshWrapScrim]; // -35 B11 同步
    } else if (idx == 3) {
        [CalenorUISfx play:CalenorSfxClick]; // A.3：刷新点按
        // -43 R14：④ 由 reloadPlaylists（推荐/榜单早退 guard 永不刷新）改 refreshAll；refreshAll 内部清空封面缓存
        [[DgLibrary shared] refreshAll];
        [CalenorToastView showToast:@"音乐库与封面已刷新" isError:NO];
    }
    self.lastSigC = 0; self.lastSigB = 0; // 强制下一帧双区域重绘
}
- (void)drawPass:(NSInteger)pass context:(CGContextRef)cg {
    if (pass == 1) CalenorPerfUiPaintNow(1); // R34：补记 交互动作 → 首帧真正绘制 延迟（仅消费一次，避免 pass2 错配）
    CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
    DgContext *ctx = self.screen.ui.ctx;
    // R25 修②：谁重绘谁清空自己那一套，不牵连另一遍。
    //   文字规格：pass1 → textSpecs，pass2 → textSpecsB（各自独立池，见 syncTextLabelsForPass:）
    //   命中表：pass1 整表清空；pass2 只丢弃上一帧 pass2 追加的那一段，保留 pass1 的命中
    self.screen.ui.textPass = (pass == 1) ? 1 : 2;
    if (pass == 1) {
        [self.screen.ui.textSpecs removeAllObjects];
        [self.screen.ui.hits removeAllObjects];
    } else {
        [self.screen.ui.textSpecsB removeAllObjects];
        // R25 修「底栏按钮点不动 / 点了会切歌」：
        // pass2 开头先摘掉上一遍由 pass1 重新前置的底栏命中段，本遍重新登记时就不会重复累积。
        // 这取代了原来基于 hitsAfterPass1 的「尾部裁剪」——那个边界在「只跑 pass2 的帧」里会越界/错位，
        // 是「整个面板点不中」的隐患来源（首帧只跑 pass2 时边界为 0，会把整张命中表清空）。
        NSUInteger seg = self.screen.barHitsSnapshot.count;
        NSUInteger n = self.screen.ui.hits.count;
        if (seg > 0 && n >= seg) [self.screen.ui.hits removeObjectsInRange:NSMakeRange(0, seg)];
    }
    [ctx beginWithCG:cg];
    [ctx resetGlassSlots];
    if (pass == 1) {
        // -36 R4：视图脏 rect→逻辑 clip（含内容缩放逆变换）
        CGRect clip = CGRectNull;
        if (!CGRectEqualToRect(self.lastDirtyRect, self.bounds) && !CGRectIsEmpty(self.lastDirtyRect)) {
            CGFloat sc = self.screen.ui.scale, cs = DgContentScale;
            CGRect w = self.screen.winRect;
            CGFloat x = self.lastDirtyRect.origin.x / sc, y = self.lastDirtyRect.origin.y / sc;
            CGFloat ww = self.lastDirtyRect.size.width / sc, hh = self.lastDirtyRect.size.height / sc;
            if (cs != 1 && cs > 0) { x = w.origin.x + (x - w.origin.x) / cs; y = w.origin.y + (y - w.origin.y) / cs; ww /= cs; hh /= cs; }
            clip = DgB(x, y, ww, hh);
        }
        [self.screen renderPass1:ctx alpha:self.lastAlpha viewSize:self.bounds.size clip:clip];
        // R25 修「底栏按钮点不动 / 点了会切歌」：
        // contentView 与 barView 是两个独立 UIView，UIKit 一帧里完全可能只调 contentView.drawRect
        // 而不调 barView.drawRect（底栏签名未变，例如进度秒数没跳）。
        // pass1 开头整表清空了 ui.hits → 这一帧底栏按钮与 blocker 全部消失 →
        // 之后点底栏位置，裁决落到 first-match = 底下的列表行 → 「切到另一首歌」。
        // 修法：pass1 渲染完把上一遍 pass2 登记的底栏命中段重新前置，命中表不再依赖「同一帧必须跑 pass2」。
        NSArray<DgHit *> *barSeg = self.screen.barHitsSnapshot;
        if (barSeg.count) {
            [self.screen.ui.hits insertObjects:barSeg
                                    atIndexes:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(0, barSeg.count)]];
        }
    }
    else {
        [self.screen renderPass2:ctx alpha:self.lastAlpha];
        // -35 B9：D-CLOSE 角上白点移除（用户显式）；关闭面板由控制台音乐开关承担
    }
    [ctx end];
    if (pass == 1) self.hitsAfterPass1 = self.screen.ui.hits.count; // R25 修②：记录 pass1 命中边界
    BOOL charts121 = DgScreenState.shared.page==DgPageCHARTS && pass==1;
    CFTimeInterval tx121=CACurrentMediaTime();
    [self syncTextLabelsForPass:pass];
    CFTimeInterval glass121=CACurrentMediaTime();
    CalenorPerfAreaRecord(charts121?CalenorPerfAreaChartsText:CalenorPerfAreaGridText,"labels",(glass121-tx121)*1000);
    [self syncGlass:(pass == 1 ? self.glassHostA : self.glassHostB) slots:ctx.glassSlots];
    self.drawGlassUsLast=(CGFloat)((CACurrentMediaTime()-glass121)*1e6);
    if(charts121) CalenorPerfAreaRecord(CalenorPerfAreaChartsGlass,"slots",self.drawGlassUsLast*.001);
    // 【B4/B8 帧预算埋点】每 120 帧输出均值（prepare/pass1/pass2 含 syncGlass）；真机帧率未验证，仅埋点
    double ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0;
    if (pass == 1) { self.perfPass1 += ms; self.perfFramesPass1++; } // -37 J9
    else {
        self.perfPass2 += ms;
        if (++self.perfFrames >= 120) {
            NSLog(@"[DangoPerf] 120帧均值 prepare=%.2fms pass1=%.2fms pass2=%.2fms 合计=%.2fms（60fps 预算 16.7ms）",
                  self.perfPrep / 120.0, self.perfPass1 / 120.0, self.perfPass2 / 120.0,
                  (self.perfPrep + self.perfPass1 + self.perfPass2) / 120.0);
            self.perfPrep = self.perfPass1 = self.perfPass2 = 0; self.perfFrames = 0;
        }
    }
}
// -37 J4/J5：窗口背景=封面模糊+外 veil(0.75 红线值)，画在 glassHostA 之下、frame 跟随 win 并裁窗圆角；
// 键含 trackId|尺寸|displayScale|veilAlpha|coverURL；串行渲染队列+代际复查防陈旧封面覆盖；@2x 口径对齐 Data.m:781 先例
- (void)updateBgLayer:(CGRect)win {
    CGFloat scale = self.screen.ui.scale;
    CGFloat ds = [UIScreen mainScreen].scale;
    CGRect winPt = CGRectMake(win.origin.x*scale, win.origin.y*scale, win.size.width*scale, win.size.height*scale);
    if (winPt.size.width < 4 || winPt.size.height < 4) return;
    CGFloat radiusPt = self.screen.cornerRadiusProvider ? self.screen.cornerRadiusProvider() : 16.0;
    // R20-P5：frame/圆角/contentsScale 按旧值比较后写入，未变化不提交 layer
    if (!CGRectEqualToRect(self.bgLastFrame, winPt)) { self.bgView.frame = winPt; self.bgLastFrame = winPt; }
    if (self.bgLastRadius != radiusPt) { self.bgView.layer.cornerRadius = radiusPt; self.bgLastRadius = radiusPt; }
    if (self.bgLastContentsScale != ds) { self.bgView.layer.contentsScale = ds; self.bgLastContentsScale = ds; }
    CalenorPlaybackStore *st = [CalenorPlaybackStore shared];
    NSString *url = st.coverURL ?: @"";
    NSUInteger urlHash = (NSUInteger)[url hash];
    CGFloat veil = [CalenorTheme musicWindowBackdropVeilAlpha];
    // R20-P5：背景签名先比标量；未变化直接返回，不拼 key 串、不投递离屏渲染
    BOOL same = (st.trackId == self.bgTrackId && self.bgWinW == winPt.size.width && self.bgWinH == winPt.size.height
                 && self.bgVeil == veil && self.bgUrlHash == urlHash && self.bgLastDs == ds);
    if (same) return;
    self.bgTrackId = st.trackId; self.bgWinW = winPt.size.width; self.bgWinH = winPt.size.height;
    self.bgVeil = veil; self.bgUrlHash = urlHash; self.bgLastDs = ds;
    NSString *key = [NSString stringWithFormat:@"%lld|%.0fx%.0f|%.2f|%.2f|%lu",
                     st.trackId, winPt.size.width, winPt.size.height, ds, veil, (unsigned long)urlHash];
    self.bgKey = key;
    // Renderer 使用点尺寸，scale 单独指定；旧写法会把像素尺寸再乘 scale，造成 ds² 倍离屏开销。
    CGSize sz = winPt.size;
    BOOL hosted = self.screen.frameProvider != nil;
    UIView *bg = self.bgView;
    NSString *gen = key;
    __weak typeof(self) ws = self;
    static dispatch_queue_t rq; static dispatch_once_t oq;
    dispatch_once(&oq, ^{ rq = dispatch_queue_create("com.yxtools.bgrender", DISPATCH_QUEUE_SERIAL); });
    dispatch_async(rq, ^{
        UIImage *cover = url.length ? [[DgCovers shared] get:[NSString stringWithFormat:@"bg|%lld", st.trackId] url:url] : nil;
        CIImage *ci = cover ? [[CIImage alloc] initWithImage:cover] : nil;
        UIImage *blurred = nil;
        if (ci) {
            // M-3 嫌疑②：高斯模糊先把封面缩到半分辨率再跑 30pt 模糊（离屏像素量降到 1/4），
            // 成图在下方渲染器里 aspect-fill 回全幅；转场/进场动画期间签名不变，不会每帧重算（见上方 same 早退）。
            CGFloat bgDs = 0.5f;
            ci = [ci imageByApplyingTransform:CGAffineTransformMakeScale(bgDs, bgDs)];
            CIFilter *f = [CIFilter filterWithName:@"CIGaussianBlur"];
            [f setValue:ci forKey:kCIInputImageKey];
            [f setValue:@(30.0) forKey:kCIInputRadiusKey];
            CIImage *out = f.outputImage;
            static CIContext *cictx = nil;
            static dispatch_once_t once;
            dispatch_once(&once, ^{ cictx = [CIContext contextWithOptions:@{kCIContextUseSoftwareRenderer: @NO}]; });
            CGImageRef cg = [cictx createCGImage:out fromRect:ci.extent];
            if (cg) { blurred = [UIImage imageWithCGImage:cg]; CGImageRelease(cg); }
        }
        // R47：背景层本身已做 30pt 高斯模糊 + 低 alpha veil，无需按全屏原生像素栅格化：
        // 旧实现 iPad 上 1024×768pt × scale2 = 2048×1536×4 ≈ 12.6MB 单次位图分配（bzero/CGBitmapFillBytes 峰值）。
        // 降到屏幕 scale 的一半（最小 1.0，iPhone 3x→1.5x，iPad 2x→1.0x），像素量降 4x，观感在模糊后无可辨差异。
        CGFloat bgRenderScale = MIN(ds, 2.0) * 0.5;
        if (bgRenderScale < 1.0) bgRenderScale = 1.0;
        UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
        fmt.scale = bgRenderScale;
        fmt.opaque = NO;
        UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithSize:sz format:fmt];
        UIImage *img = [r imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
            if (blurred) {
                CGFloat k = MAX(sz.width/blurred.size.width, sz.height/blurred.size.height);
                CGSize dsz = CGSizeMake(blurred.size.width*k, blurred.size.height*k);
                [blurred drawInRect:CGRectMake((sz.width-dsz.width)/2, (sz.height-dsz.height)/2, dsz.width, dsz.height)];
            }
            CGFloat veil = hosted ? (blurred ? 0.05 : 0.02) : [CalenorTheme musicWindowBackdropVeilAlpha];
            [[UIColor colorWithRed:0.97 green:0.975 blue:0.985 alpha:veil] setFill];
            UIRectFill(CGRectMake(0, 0, sz.width, sz.height));
        }];
        dispatch_async(dispatch_get_main_queue(), ^{
            typeof(self) ss = ws;
            if (ss && [gen isEqualToString:ss.bgKey]) bg.layer.contents = (id)img.CGImage; // 代际复查：旧代际丢弃
        });
    });
}
- (NSArray<NSString *> *)debugLayerOrder {
    NSMutableArray *a = [NSMutableArray array];
    for (UIView *v in self.subviews) [a addObject:NSStringFromClass([v class])];
    NSMutableArray *b = [NSMutableArray array];
    for (UIView *v in self.glassHostA.subviews) [b addObject:NSStringFromClass([v class])];
    return @[[a copy], [b copy]];
}
// 玻璃槽 → 项目毛玻璃视图（重复调用安全；tint/圆角/阴影按源码参数）
- (void)syncGlass:(UIView *)host slots:(NSArray<DgGlassSlot *> *)slots {
    CFAbsoluteTime __areaT0 = CACurrentMediaTime();
    CGFloat scale = self.screen.ui.scale;
    if (!host) return; // R25：宿主为空直接返回（原实现会在 host.subviews 上崩溃）
    if (host.window == nil) return; // 未入窗时不写 last* 缓存，待 didMoveToWindow/layoutSubviews 重试时完整 apply
    // R25 修「玻璃槽数量没有上限」：单遍正常只有 3~10 个槽；一旦某遍出现异常多的槽，
    // 下面 while(pool.count < slots.count) 会无上限新建 UIVisualEffectView → 内存暴涨 → 大退。
    // 硬上限 24：超出部分本帧不登记（只是少一层玻璃，不会崩）。
    static const NSUInteger kMaxGlassSlotsPerHost = 24;
    if (slots.count > kMaxGlassSlotsPerHost) {
        NSLog(@"[Calenor][Glass] 槽数异常 %lu > %lu，本帧截断", (unsigned long)slots.count,
              (unsigned long)kMaxGlassSlotsPerHost);
        slots = [slots subarrayWithRange:NSMakeRange(0, kMaxGlassSlotsPerHost)];
    }
    // -36 R4：槽签名不变且玻璃门控不变→整段跳过（滚动期禁玻璃槽重建/重应用）
    uint64_t hh = 1469598103934665603ULL ^ (uint64_t)slots.count;
    for (DgGlassSlot *s in slots) {
        hh = [self mix:hh v:[self bits:s.opacity]]; // R34：淡入/淡出/调音面板 alpha 必须进签名，否则早退不更新 alpha
        hh = [self mix:hh v:[self bits:s.bounds.origin.x]];
        hh = [self mix:hh v:[self bits:s.bounds.origin.y]];
        hh = [self mix:hh v:[self bits:s.bounds.size.width]];
        hh = [self mix:hh v:[self bits:s.bounds.size.height]];
        hh = [self mix:hh v:[self bits:s.style.radius]];
        hh = [self mix:hh v:(uint64_t)s.materialTag];
        // -42 R13 E4：opacity 移出玻璃哈希（alpha 仍逐槽 :1112 更新），fade 期 syncGlass 可早退
        // -37 J7：tint/shadow 入哈希（bounds 不变仅 tint/shadow 变时不再误跳过）
        hh = [self mix:hh v:[self bits:s.style.tint.r]]; hh = [self mix:hh v:[self bits:s.style.tint.g]];
        hh = [self mix:hh v:[self bits:s.style.tint.b]]; hh = [self mix:hh v:[self bits:s.style.tint.a]];
        hh = [self mix:hh v:[self bits:s.style.shadow.size]]; hh = [self mix:hh v:[self bits:s.style.shadow.color.a]];
    }
    // 两个宿主和池中面板共用完整外观签名，样式、强度或照片状态变化后重新应用。
    CalenorTheme *theme = [CalenorTheme shared];
    uint64_t appearanceHash = (uint64_t)theme.glassTier;
    appearanceHash = [self mix:appearanceHash v:(uint64_t)theme.liquidGlassEnabled];
    appearanceHash = [self mix:appearanceHash v:[self bits:theme.glassStrength]];
    appearanceHash = [self mix:appearanceHash v:(uint64_t)theme.customBackgroundActive];
    hh = [self mix:hh v:appearanceHash];
    uint64_t *lastH = (host == self.glassHostA) ? &_lastSlotHashA : &_lastSlotHashB;
    NSMutableArray<DgGlassPanelView *> *pool = (host == self.glassHostA) ? self.glassPoolA : self.glassPoolB;
    // R25 修「毛玻璃时灵时不灵」：lastSyncGlassOn 原来是 A/B 两个宿主共用的一只 BOOL。
    // 开关切换后 pass1 先同步 A 并把共用标记写成新值，pass2 再来时
    // 「哈希未变 && 开关态相同」直接早退 → 底栏玻璃永远停在旧状态（要么一直模糊、要么一直实底）。
    // 这就是「时灵时不灵」的代码级根因。改为按宿主各记一份。
    BOOL *lastOn = (host == self.glassHostA) ? &_lastSyncGlassOnA : &_lastSyncGlassOnB;
    // 哈希/门控不变先早退：兜底重试由 didMoveToWindow / layoutSubviews 的 retryGlassPending 与
    // 下方真实挂载面板逐槽 retry 承担，避免每一绘制遍都遍历池并调用 Theme 重试入口。
    if (hh == *lastH && DgGlassBackendEnabled == *lastOn && pool.count >= slots.count) return;
    *lastH = hh; *lastOn = DgGlassBackendEnabled; self.lastSyncGlassOn = DgGlassBackendEnabled;
    CGFloat winR = (host == self.glassHostA && self.screen.cornerRadiusProvider) ? self.screen.cornerRadiusProvider() : -1; // -37 J3 窗槽身份
    BOOL glassOn = DgGlassBackendEnabled;
    // host 未入窗：本轮不 apply，面板留待 didMoveToWindow/layoutSubviews 触发的低开销重试。
    BOOL hostInWindow = host.window != nil;
    // 池化：数量减少只隐藏不销毁（过渡期槽数波动不再反复创建 UIVisualEffectView = B8 卡顿源之一）
    while (pool.count < slots.count) {
        DgGlassPanelView *v = [[DgGlassPanelView alloc] initWithFrame:CGRectZero];
        v.userInteractionEnabled = NO;
        v.backgroundColor = [UIColor clearColor]; // B1：禁默认白底
        v.lastRadius = -1; v.lastTintKey = 0xFFFFFFFF; v.lastShadowKey = 0xFFFFFFFF; v.lastGlassOn = !glassOn;
        v.lastMaterial = NSIntegerMin;
        v.lastAppearanceHash = UINT64_MAX;
        CALayer *tint = [CALayer layer]; tint.name = @"dangoTint"; [v.layer addSublayer:tint];
        [host addSubview:v];
        [pool addObject:v];
    }
    for (NSUInteger i = 0; i < pool.count; i++) {
        DgGlassPanelView *v = pool[i];
        if (i >= slots.count) { v.hidden = YES; continue; }
        DgGlassSlot *slot = slots[i];
        CGRect b = slot.bounds;
        // P0 第六轮：zero/非有限/越界槽跳过本轮登记（frameProvider 失败已在 provider 侧回退 CGRectZero）。
        BOOL validBounds = b.size.width > 1.0 && b.size.height > 1.0 && CGRectContainsRect(self.bounds, b);
        if (!validBounds) { v.hidden = YES; continue; }
        v.hidden = NO;
        if (!CGRectEqualToRect(v.frame, b)) v.frame = b;
        if (v.alpha != slot.opacity) v.alpha = slot.opacity;
        CGFloat radius = slot.style.radius * scale;
        // -43 R15：材质身份按槽 materialTag，不再按 20pt 半径猜窗/侧栏/底栏（半径解耦）
        CalenorThemeMaterial mat = (CalenorThemeMaterial)slot.materialTag;
        // R20 层数最小化：仅侧栏(1)/底栏(3)保留系统实时磨砂；选中胶囊(2)与次级面板(0)改 frost 填充+描边。
        // R27 G1（主控接线，W2 报告待接线项①）：设置区块（materialTag=4）也必须走真实磨砂。
        // 否则侧栏里的「设置块 / 搜索栏 / 账号底」会退化成 frost veil 浅色填充，用户要的是
        // 「打开毛玻璃后所有设置白色区块都变成毛玻璃 + 一圈描边」，不是回到实心块。
        // 性能口径：这些块都是小面积（非全屏），且 applySettingsBlockStyle: 复用现有 fx+veil+topHi+border
        // 四层路径、不额外加层；玻璃总开关关闭时 applyGlassToPanel: 的 off 分支仍保留 G2 描边 + 高光圈。
        BOOL realGlass = (mat == CalenorThemeMaterialSidebar || mat == CalenorThemeMaterialBar
                          || mat == CalenorThemeMaterialSettingsBlock);
        // R26 C1（用户定稿）：底栏（materialTag=3）用 iOS 连续圆角（squircle），与 iPadOS Dock 一致；
        // 其余面板保持正圆角，不改用户没提的观感。内层 fx/tint/veil 子层必须同步 cornerCurve，
        // 否则内层正圆角会在外层 squircle 的角上露出一条未模糊的缝。
        BOOL wantContinuous = (mat == CalenorThemeMaterialBar);
        if (v.lastRadius != radius || v.lastGlassOn != glassOn ||
            v.lastMaterial != (NSInteger)mat || v.lastAppearanceHash != appearanceHash) {
            v.layer.cornerRadius = radius;
            [self dgApplyCornerCurve:v continuous:wantContinuous];
            // B1：圆角必须传递到内层磨砂层（applyGlassToPanel 内部 refreshChrome 同步 fx 圆角），
            // 否则阴影槽 clipsToBounds=NO 时方形模糊漏出白角。玻璃开关变化时同步重应用（B5）。
            if (realGlass) {
                if (hostInWindow) {
                    // R55：音乐面板左侧导航栏的「设置」/搜索胶囊（material 4）与导航液态玻璃同步，
                    // 只比导航微实一点点（+0.045 veil）；仍是原生液态玻璃，不变成毛玻璃。
                    if (mat == CalenorThemeMaterialSettingsBlock) [theme markDangoSidebarCapsule:v];
                    // R47：applyGlassToPanel 内部已完成签名/健康判定与失败退避；去掉紧随其后的
                    // retryGlassIfNeeded（同一面板同帧二次 health 检查，属重复开销）。
                    [theme applyGlassToPanel:v material:mat];
                }
            } else {
                [theme applyVeilToPanel:v material:mat];
            }
            v.layer.cornerRadius = radius;
            v.lastRadius = radius;
            v.lastGlassOn = glassOn;
            v.lastMaterial = (NSInteger)mat;
            v.lastAppearanceHash = appearanceHash;
        }
        DgColor t = slot.style.tint;
        // R25 需求6：左侧双层导航栏与悬浮底栏的玻璃必须比主面板「更深一点」以区分层次。
        // 原实现把这两个材质的 source tint 直接归零（纯模糊），三层玻璃亮度几乎一样、层次读不出来。
        // 改为给侧栏/底栏各叠一层固定深色 tint（不取 source tint，避免各调用点 tint 值不一致而时深时浅）。
        // 关闭档（glassOn=NO）不加：关闭档已由 CalenorTheme 的 panelFallbackColor α0.78/0.86 承担层次。
        if (mat == CalenorThemeMaterialSidebar || mat == CalenorThemeMaterialBar) {
            if (glassOn) t = (mat == CalenorThemeMaterialSidebar) ? DgC(0.05f, 0.06f, 0.09f, 0.035f)
                                                                  : DgC(0.05f, 0.06f, 0.09f, 0.055f);
            else t.a = 0;
        }
        uint32_t tk = ((uint32_t)(t.r*255)<<24) | ((uint32_t)(t.g*255)<<16) | ((uint32_t)(t.b*255)<<8) | (uint32_t)(t.a*255);
        if (v.lastTintKey != tk) {
            for (CALayer *l in v.layer.sublayers) if ([l.name isEqualToString:@"dangoTint"]) {
                l.frame = v.bounds; l.cornerRadius = radius;
                // R27 B1：dangoTint 子层同样必须跟随外层 cornerCurve。
                // 底栏（materialTag=3）外层是 kCACornerCurveContinuous，子层若保持正圆弧，
                // 角上就会有一条 tint 溢出/缺口 —— 与 fx 模糊层是同一个根因（外层 squircle / 内层正圆）。
                l.cornerCurve = v.layer.cornerCurve;
                l.backgroundColor = [UIColor colorWithRed:t.r green:t.g blue:t.b alpha:t.a].CGColor;
            }
            v.lastTintKey = tk;
        } else {
            for (CALayer *l in v.layer.sublayers) if ([l.name isEqualToString:@"dangoTint"] && !CGRectEqualToRect(l.frame, v.bounds)) l.frame = v.bounds;
        }
        // -37 J3：窗槽身份=hostA 且半径≈provider 窗半径；bgView 已上屏才清池内窗 veil（避免两头落空窗口期）；
        // 无条件每 sync 执行（不关在 radius/glassOn 分支）；veil 按 tag 0x6102 取（Theme 同源）。侧栏/选中 veil 不动。
        if (host == self.glassHostA && winR > 0 && fabs(radius - winR) < 0.5 && self.bgView.layer.contents) {
            UIView *veil = [CalenorTheme veilViewInPanel:v];
            if (veil.backgroundColor && CGColorGetAlpha(veil.backgroundColor.CGColor) > 0) veil.backgroundColor = [UIColor clearColor];
        }
        DgShadow sh = slot.style.shadow;
        uint32_t sk = sh.size > 0 ? (((uint32_t)(sh.size*10)<<16) | ((uint32_t)(sh.color.a*255)<<8) | (uint32_t)(fabs(sh.ox)+fabs(sh.oy))) : 0;
        if (v.lastShadowKey != sk) {
            if (sh.size > 0) {
                v.layer.shadowColor = [UIColor colorWithRed:sh.color.r green:sh.color.g blue:sh.color.b alpha:sh.color.a].CGColor;
                v.layer.shadowRadius = sh.size * scale / 2;
                v.layer.shadowOffset = CGSizeMake(sh.ox * scale, -sh.oy * scale);
                v.layer.shadowOpacity = 1;
                v.clipsToBounds = NO; // 阴影需要；圆角由内层 fx/tint 各自 cornerRadius 保证（B1）
            } else { v.layer.shadowOpacity = 0; v.clipsToBounds = YES; }
            v.lastShadowKey = sk;
        }
    }

    CalenorPerfAreaRecord(CalenorPerfAreaDangoGlassSync, "syncGlass", (CACurrentMediaTime() - __areaT0) * 1000.0);
}
// R26 C1：把连续圆角（squircle）标记同步到面板自身与所有带圆角的子层。
// 只改 cornerCurve，不动 cornerRadius / frame / 层级，避免影响 R25 已修好的玻璃槽与阴影。
- (void)dgApplyCornerCurve:(UIView *)v continuous:(BOOL)continuous {
    NSString *curve = continuous ? kCACornerCurveContinuous : kCACornerCurveCircular;
    if ([v.layer.cornerCurve isEqualToString:curve]) return;
    v.layer.cornerCurve = curve;
    for (CALayer *l in v.layer.sublayers) {
        if (l.cornerRadius > 0.0) l.cornerCurve = curve;
    }
}

// P0 第六轮：入窗/布局后对未健康挂载的真实磨砂面板做一次低开销兜底重试（退避门控在 Theme 内）。
- (void)retryGlassPending {
    if (!self.window) return;
    for (DgGlassPanelView *v in self.glassPoolA) {
        NSInteger m = v.lastMaterial;
        if (!v.hidden && (m == (NSInteger)CalenorThemeMaterialSidebar || m == (NSInteger)CalenorThemeMaterialBar || m == (NSInteger)CalenorThemeMaterialSettingsBlock)) {
            [[CalenorTheme shared] retryGlassIfNeeded:v];
        }
    }
    for (DgGlassPanelView *v in self.glassPoolB) {
        NSInteger m = v.lastMaterial;
        if (!v.hidden && (m == (NSInteger)CalenorThemeMaterialSidebar || m == (NSInteger)CalenorThemeMaterialBar || m == (NSInteger)CalenorThemeMaterialSettingsBlock)) {
            [[CalenorTheme shared] retryGlassIfNeeded:v];
        }
    }
}
- (void)layoutSubviews {
    [super layoutSubviews];
    if (self.bounds.size.width > 1 && self.bounds.size.height > 1 &&
        (fabs(self.bounds.size.width - self.lastLayoutSize.width) > 0.5 ||
         fabs(self.bounds.size.height - self.lastLayoutSize.height) > 0.5)) {
        self.lastLayoutSize = self.bounds.size;
        self.lastSigC = 0; self.lastSigB = 0; self.lastHoverSig = 0;
        [self wake];
    } else if (self.lastLayoutSize.width < 0.5) {
        self.lastLayoutSize = self.bounds.size;
    }
    [self retryGlassPending];
}
// ---------------------------------------------------------------- 触控映射（差异点 D-TOUCH）
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    UITouch *t = touches.anyObject;
    CGPoint p = [t locationInView:self];
    self.lastTouch = p; self.touchStart = p;
    self.lastScrollPoint = p; // 【B2】
    [self wake]; // -35 B16
    self.screen.ui.hoverEnabled = NO; // 【B3】触摸即禁悬停
    self.touching = YES; self.moved = NO; self.dragMode = NO;
    self.twoFinger = event.allTouches.count >= 2;
    self.scrollAccum = 0;
    self.scrollV = 0; self.lastScrollTime = t.timestamp; // 【-34 SCROLL】
}
- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    UITouch *t = touches.anyObject;
    CGPoint p = [t locationInView:self];
    self.lastTouch = p;
    if (!self.touching) return;
    // R34：拖动期立即更新逻辑坐标，避免底栏滑块/滚动条/窗口拖拽用上一帧旧坐标滞后一帧。
    CGPoint lpm = DgViewToLogical(p, self.screen);
    self.screen.ui.mx = (int)lpm.x;
    self.screen.ui.my = (int)lpm.y;
    CGFloat dx = p.x - self.touchStart.x, dy = p.y - self.touchStart.y;
    if (!self.moved && dx * dx + dy * dy > 64.0) { // 平方距离比较，避免拖动阈值判定走 sqrt
        self.moved = YES;
        CalenorPanelPerfActivityBegin(); // R32：手指拖动拉起自采样窗口
        CGPoint sp = DgViewToLogical(self.touchStart, self.screen); int sx = (int)sp.x, sy = (int)sp.y;
        self.dragMode = [self nativeScrollActive] ? NO : [self.screen pressDragStart:sx my:sy];
    }
    if (self.moved) {
        if (self.dragMode) {
            [self.screen mouseDragged];
        } else if (!self.twoFinger) {
            // 原生 proxy 页只由 scrollViewDidScroll 写 offset；touches 仅保留点击/拖动命中，
            // 不得再调用 dragOffset/dragByRows 形成第二个滚动状态机。
            if ([self nativeScrollActive]) {
                self.lastScrollPoint = p;
                return;
            }
            // 【B2/-34】逐次 delta（lastScrollPoint 每次更新，杜绝绝对偏移累加→越滚越快）；方向与源码一致。
            CGFloat ddy = p.y - self.lastScrollPoint.y;
            self.lastScrollPoint = p;
            // 【-43 R14】触控命中分发对齐 scrollWheel:685-689：网格/关于页接通 1:1 位移，列表保留原行距跟随。
            CGPoint lp = DgViewToLogical(p, self.screen);
            CGFloat ldy = ddy / self.screen.ui.scale;
            if ([DgScreenState shared].page == DgPageSETTINGS) {
                [self.screen.settings dragByPoints:ldy];
            } else if (CGRectContainsPoint(self.screen.grid.area, lp)) {
                [self.screen.grid dragOffset:ldy];
            } else if (CGRectContainsPoint(self.screen.artistPage.area, lp)) {
                [self.screen.artistPage dragOffset:ldy];
            } else if (DgScreenState.shared.coverView) {
                // 封面墙保持源码滚轮刻度语义（登记：减速曲线仅列表视图）
                self.scrollAccum += ddy;
                while (fabs(self.scrollAccum) >= 30) {
                    int wheel = self.scrollAccum > 0 ? 1 : -1;
                    self.scrollAccum += self.scrollAccum > 0 ? -30 : 30;
                    CGPoint lp2 = DgViewToLogical(p, self.screen); int lx = (int)lp2.x, ly = (int)lp2.y;
                    [self.screen scrollWheel:wheel atX:lx y:ly];
                }
            } else {
                [self.screen.tracks dragByRows:-ddy / 41.0]; // R27 T3/T4：41pt 行距（与 listRowHeight 同源）
            }
        }
    }
}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (!self.touching) return;
    self.touching = NO;
    CalenorPanelPerfActivityEnd(); // R32：抬手 → 0.5s 闲时自动停采
    UITouch *t = touches.anyObject;
    CGPoint p = [t locationInView:self];
    self.lastTouch = p;
    CGPoint ep = DgViewToLogical(p, self.screen);
    self.screen.ui.mx = (int)ep.x;
    self.screen.ui.my = (int)ep.y;
    BOOL wasPaused = self.link.paused;
    uint64_t sigCBefore = [self contentSig];
    uint64_t sigBBefore = [self barSig];
    BOOL wasMoved = self.moved;
    if (wasMoved) {
        if (![self nativeScrollActive]) {
            if (!self.dragMode && !self.twoFinger && !DgScreenState.shared.coverView && DgScreenState.shared.page != DgPageSETTINGS)
                [self.screen.tracks endDragWithVelocity:-self.scrollV / 41.0]; // R27 T3/T4：41pt 行距
            [self.screen mouseDragged];
            [self.screen mouseReleased];
        }
    } else if (self.twoFinger) {
        [self.screen mouseClicked:1]; // 双指轻点 = 右键返回（差异点 D-TOUCH）
        [self.screen mouseReleased];
    } else {
        [self.screen mouseClicked:0];
        [self.screen mouseReleased];
    }
    // R34：点按/选项切换/拖动结束都统一标脏+唤醒，由下一帧 frameTick 在 prepare 之后重绘
    // （不直接 setNeedsDisplay，避免用上一帧 ui/lastDirtyRect 先画一帧）。
    if (!wasMoved) {
        uint64_t sigCAfter = [self contentSig];
        uint64_t sigBAfter = [self barSig];
        BOOL sigChanged = (sigCAfter != sigCBefore) || (sigBAfter != sigBBefore);
        NSString *key = self.screen.lastHitKey.length ? self.screen.lastHitKey : @"tap";
        const char *hitKeyStr = key.UTF8String ?: "tap";
        char actionName[96];
        snprintf(actionName, sizeof(actionName), "%s/%s", DgPagePerfKey(DgScreenState.shared.page), hitKeyStr);
        CalenorPerfUiAction(actionName, wasPaused ? 1 : 0, sigChanged ? 1 : 0);
    }
    // R34：moved/dragMode 必须在抬手时复位，旧实现只在 touchesBegan 清，导致拖动后 active 恒真、
    // 下一次点击又被复位后停帧（“下滑一下加载出来、点一下又卡住”）。
    self.moved = NO;
    self.dragMode = NO;
    self.twoFinger = NO;
    self.lastSigC = 0;
    self.lastSigB = 0;
    self.lastHoverSig = 0;
    [self wake];
    self.lastTouch = CGPointMake(-1, -1); // 抬起后无悬停（触屏无鼠标悬停；差异点 D-HOVER）
}
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    self.touching = NO;
    CalenorPanelPerfActivityEnd(); // R32：取消同样收口闲时计时
    BOOL wasMoved = self.moved;
    BOOL wasDrag = self.dragMode;
    if (wasMoved && !wasDrag && ![self nativeScrollActive] && DgScreenState.shared.page != DgPageSETTINGS) [self.screen.tracks endDragWithVelocity:0];
    [self.screen mouseReleased];
    self.moved = NO; self.dragMode = NO; self.twoFinger = NO;
    self.lastSigC = 0; self.lastSigB = 0; self.lastHoverSig = 0;
    [self wake];
    self.lastTouch = CGPointMake(-1, -1);
}
// ---------------------------------------------------------------- 输入桥接（搜索/筛选）
- (void)syncInput {
    NSInteger target = self.screen.sidebar.searchFocused ? 1 : (self.screen.tracks.filterFocused ? 2 : 0);
    if (target != self.inputTarget) {
        self.inputTarget = target;
        if (target == 0) { [self.inputField resignFirstResponder]; }
        else {
            self.inputField.text = target == 1 ? self.screen.sidebar.searchText : self.screen.tracks.filterText;
            self.inputField.returnKeyType = target == 1 ? UIReturnKeySearch : UIReturnKeyDone;
            [self.inputField becomeFirstResponder];
        }
    }
}
- (void)inputChanged {
    NSString *text = self.inputField.text ?: @"";
    if (self.inputTarget == 1) {
        if (text.length > 80) { text = [text substringToIndex:80]; self.inputField.text = text; } // Sidebar.kt:500 take(80)
        self.screen.sidebar.searchText = text;
    } else if (self.inputTarget == 2) {
        if (text.length > 60) { text = [text substringToIndex:60]; self.inputField.text = text; } // TracksPage.kt:641 take(60)
        self.screen.tracks.filterText = text;
        [self.screen.tracks resetScroll];
        [self.screen.tracks resetCoverflow];
    }
    // R34：输入过滤词长度未变但内容变化时旧签名会漏刷，统一标脏交给下一帧 frameTick 重绘。
    self.lastSigC = 0;
    self.lastSigB = 0;
    [self wake];
}
- (void)inputReturn {
    if (self.inputTarget == 1) [self.screen doSearch];
    else if (self.inputTarget == 2) self.screen.tracks.filterFocused = NO;
    self.lastSigC = 0; self.lastSigB = 0;
    [self wake];
}
@end

// ================================================================ 控制台锚点（入口集成）
@interface CalenorDangoPageAnchor ()
@property (nonatomic, strong, nullable) CalenorDangoMusicView *dangoView;
@end

// M-3 嫌疑③：转场整树销毁重建。旧链路每次回音乐页都 alloc 一棵新 MusicView（内容/玻璃宿主/文字池/
// 代理滚动/单元池/心跳全量重建）。这里保留一个跨锚点复用的视图缓存：teardown 时不销毁、只摘挂入池，
// 下次入口直接复用并重新绑定 provider；缓存仅持一个实例，不叠加内存。
static __strong CalenorDangoMusicView *gReusableMusicView = nil;

@implementation CalenorDangoPageAnchor
- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (self.window && !self.dangoView) {
        CalenorDangoMusicView *v = gReusableMusicView;
        if (v) {
            gReusableMusicView = nil;
            v.frame = self.window.bounds;
            v.hidden = NO; // prepareForTeardown 曾置 hidden=YES，复用需重新唤醒（setHidden:NO 内部 resume link）
        } else {
            v = [[CalenorDangoMusicView alloc] initWithFrame:self.window.bounds];
        }
        v.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        __weak typeof(self) wself = self;
        v.onClose = ^{
            typeof(self) self = wself; if (!self) return;
            if (self.onBackToConsole) self.onBackToConsole();
        };
        self.dangoView = v;
        // 【用户覆盖项② + -35 B13】frame 与卡片同源（含边距）：block 内每次读 anchor.cardView，
        // 安装不依赖赋值时序（-34 在安装时读 cardView，赋值晚于 didMoveToWindow 则 provider 永不安装→边距回退不一致；6/10 待实机）
        __weak CalenorDangoPageAnchor *wa = self;
        __weak CalenorDangoMusicView *wv = v;
        v.screen.hostView = v; // -35 A25 护栏校验用
        v.screen.frameProvider = ^CGRect{
            UIView *card = wa.cardView; CalenorDangoMusicView *hv = wv;
            if (!card || !hv || !card.window || card.window != hv.window) return CGRectZero;
            return [card convertRect:card.bounds toView:hv];
        };
        v.screen.cornerRadiusProvider = ^CGFloat{ // 【覆盖 A3】圆角与控制台卡片同值
            UIView *card = wa.cardView;
            return card ? card.layer.cornerRadius : 0;
        };
        v.screen.cardFrameProvider = ^CGRect{ // -36 R2 双保险
            UIView *card = wa.cardView; CalenorDangoMusicView *hv = wv;
            if (!card || !hv || !card.window || card.window != hv.window) return CGRectZero;
            return [card convertRect:card.bounds toView:hv];
        };
        [CalenorDangoSelfCheck scheduleWithHost:v cardProvider:^UIView *{ return wa.cardView; }]; // -36 门禁
        v.screen.onOpenHudSettings = ^{ // -35 A25：侧栏设置→宿主 HUD 设置
            CalenorDangoPageAnchor *a = wa;
            if (a.onOpenHudSettings) a.onOpenHudSettings();
        };
        [self.window addSubview:v];
    }
}
- (void)dealloc {
    [_dangoView removeFromSuperview];
}
// R25 需求2：控制台切页/返回时立刻撤下全屏音乐面板。
// 病根：dangoView 挂在 window 上（不是锚点的子视图），锚点被移除时它不会跟着走；
// 原来只靠锚点 dealloc 里的 removeFromSuperview 兜底，而 dealloc 要等 0.3s 转场动画的
// completion 才发生 → 这 0.3s 里旧音乐面板（不透明、带实时毛玻璃）压在正在淡入的新页面上，
// 表现为「退回来卡一下 + 两层内容穿模」。
- (void)teardownForPageTransition {
    CalenorDangoMusicView *v = self.dangoView;
    if (!v) return;
    [v prepareForTeardown];
    [v removeFromSuperview];
    gReusableMusicView = v; // M-3 嫌疑③：入复用池，避免转场整树销毁重建；锚点侧 strong 引用随即释放
    self.dangoView = nil;
}
@end