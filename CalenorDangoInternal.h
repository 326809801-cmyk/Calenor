// CalenorDangoInternal.h — DangoMusic v1.7.5（tag 93286a4）1:1 转译 · 模块间接口契约（探针分区公共边界）
// 每个类对应原版一个 Kotlin 类；方法签名与源码函数一一对应（映射表登记，行号一律 v1.7.5）。
// v1.7.5 无 AddPanel/QualityPanel（1.7.6 才新增）→ 本契约不含。
// 事件身份：源码用 bounds 引用相等（===）判断点击归属；本实现用 DgHit.key 字符串等价：
//   sidebar.search / sidebar.menu.chip / sidebar.menu.row / sidebar.menu.body / tracks.filter /
//   party.code / party.proxy（MusicScreen.mouseClicked:553-559 的分支按 key 比较）。
#import "CalenorDangoCore.h"
#import "CalenorDangoData.h"

NS_ASSUME_NONNULL_BEGIN

@class DgSidebar, DgTracks, DgGrid, DgArtistPage, DgSettingsPage, DgLoginDialog, DgPartyPage, DgBar;
@class DgTunePanel, DgEqPanel;

/// 实际离屏墨迹像素，不用“绘制调用数”冒充中文可见。
NSInteger DgCJKRasterSelfTestInkPixels(void);

/// 手机端分流判定：非 iPad 即手机（全项目主流口径，参照 ConsoleUI.m:71/77、Workbench.m:393/1026）。
/// 仅手机端布局/可见性分支调用；iPad 既有几何/绘制/滚动路径逐字不变。
BOOL DgIsPhone(void);
/// B1：手机端内容等比放大系数（手机 1.05，iPad 1.0）；只读纯函数，无每帧分配。
CGFloat DgPhoneLayoutScale(void);
/// P0 设备分类取证：utsname.machine 原值、raw idiom 名、判定依据（machine/idiom/simulator 回退）。
NSString *DgUtsnameMachine(void);
NSString *DgRawIdiomName(void);
NSString *DgDeviceClassReason(void);

// ---------------------------------------------------------------- MusicScreen（music/MusicScreen.kt）
@interface DgScreen : NSObject
@property (nonatomic, strong, readonly) DgUi *ui;
@property (nonatomic, strong, readonly) DgSidebar *sidebar;
@property (nonatomic, strong, readonly) DgTracks *tracks;
@property (nonatomic, strong, readonly) DgLoginDialog *login;
@property (nonatomic, strong, readonly) DgGrid *grid;
@property (nonatomic, strong, readonly) DgArtistPage *artistPage;
@property (nonatomic, strong, readonly) DgPartyPage *party;
@property (nonatomic, strong, readonly) DgSettingsPage *settings;
@property (nonatomic, strong, readonly) DgBar *bar;
@property (nonatomic, copy, nullable) void (^closeScreen)(void); // 平台层关闭回调
@property (nonatomic, readonly) BOOL textInputActive; // 源码为计算属性（get() = 各焦点标志或）

- (void)opened;                       // MusicScreen.opened()
// render() 每帧准备 + 两个绘制 pass（宿主分层等价 recaptureBackdrop，见 CalenorDangoScreen.m 头注）
- (CGFloat)prepareFrameWithViewSize:(CGSize)size mouse:(CGPoint)mousePt;
- (void)renderPass1:(DgContext *)ctx alpha:(CGFloat)alpha viewSize:(CGSize)size clip:(CGRect)clipLogical; // -36 R4 rect 级脏区（CGRectNull=全幅）
- (void)renderPass2:(DgContext *)ctx alpha:(CGFloat)alpha;
- (BOOL)pressDragStart:(int)mx my:(int)my;
- (void)go:(DgPage)p;                 // go
- (void)goBack;                       // goBack
- (void)goBackOrHome;                 // goBackOrHome
- (void)openArtist:(DgArtistRef *)ref;// openArtist
- (void)openPlaylist:(DgPlaylist *)p from:(NSNumber * _Nullable)fromPage; // openPlaylist（from=nil）
- (void)openPlaylistLibrary:(BOOL)owned; // 用户覆盖项①：账号歌单/收藏歌单页（GridPage 复用，登记偏离）
@property (nonatomic, copy, nullable) CGRect (^frameProvider)(void); // 用户覆盖项②：窗口 frame 与控制台卡片同源（视图点坐标）
@property (nonatomic, copy, nullable) CGRect (^cardFrameProvider)(void); // -36 R2 双保险：provider 失效时直读卡片 frame
@property (nonatomic, readonly) CGRect winRect; // -36 自检读取（逻辑坐标）
@property (nonatomic, readonly) CGRect barRect; // -36 自检读取
// P0 手机布局实际执行取证：active 由真实绘制/布局路径置位；applyCount 签名帧单调递增。
@property (nonatomic, readonly) BOOL phoneLayoutActive;
@property (nonatomic, readonly) CGFloat headerCollapse; // B8：下滑折叠系数 0..1，只读供侧栏搜索联动
@property (nonatomic, readonly) BOOL frameScaleApplied;
@property (nonatomic, readonly) NSUInteger phoneLayoutApplyCount;
@property (nonatomic, copy, readonly) NSString *phoneLayoutLastPage;
@property (nonatomic, copy, readonly) NSString *phoneLayoutLastReason;
@property (nonatomic, copy, nullable) CGFloat (^cornerRadiusProvider)(void); // 用户覆盖 A3：窗口圆角与控制台卡片同值（点）
@property (nonatomic, weak, nullable) UIView *hostView; // -35 A25 护栏：路由前置校验用宿主视图
@property (nonatomic, copy, nullable) void (^onOpenHudSettings)(void); // -35 A25：侧栏设置→现有 HUD 设置（旧路径，证明可用）
- (void)openPanelSettings; // -35 A25：HUD「音乐面板设置」行→翻译版设置页（隔离跳转+前置校验+优雅降级）
- (void)doSearch;                     // doSearch
- (void)toggleSettings;               // toggleSettings
- (void)toggleCoverView;              // toggleCoverView
- (void)blurTextFields;               // blurTextFields
- (void)selectSource;                 // selectSource（单音源：仅刷新，差异点登记）
// 事件（mouseClicked/mouseDragged/mouseReleased/scroll 的触控映射由宿主调用）
- (void)mouseClicked:(int)button;
- (void)mouseDragged;
- (void)mouseReleased;
- (void)scrollWheel:(int)wheel atX:(int)x y:(int)y;
- (void)close;
@end

// ---------------------------------------------------------------- Sidebar（musicui/Sidebar.kt）
@interface DgSidebar : NSObject
@property (nonatomic, readonly) CGRect settingsRect, quickRect, accountRect; // -38 V4 自检 footer_vs_bar_overlap
- (instancetype)initWithScreen:(DgScreen *)screen;
@property (nonatomic, copy) NSString *searchText;
@property (nonatomic) BOOL searchFocused;
@property (nonatomic, readonly) CGRect searchRect;
@property (nonatomic, readonly) CGRect listArea;
@property (nonatomic) BOOL menuOpen;
- (BOOL)isMenuHitKey:(nullable NSString *)key; // isMenuHit（menuRects 引用集合 → key 前缀 sidebar.menu）
- (void)scrollBy:(int)rows;
- (void)draw:(CGRect)side;
- (void)appendSearchText:(NSString *)text;   // keyTyped 字符输入等价（宿主输入法桥接；上限 80）
- (void)backspaceSearch;
- (void)clearSearch;
@end

// ---------------------------------------------------------------- PlayerBar 面板（musicui/TunePanel/EqPanel/AddPanel/QualityPanel.kt）
@interface DgTunePanel : NSObject
- (instancetype)initWithUi:(DgUi *)ui;
@property (nonatomic) BOOL open;
@property (nonatomic, copy, nullable) void (^onOpen)(void);
@property (nonatomic, readonly) CGRect panelRect;
@property (nonatomic, readonly) BOOL dragging;
- (void)drawButton:(CGRect)b cy:(CGFloat)cy;
- (void)drawPanel:(CGRect)bar;
- (BOOL)mouseDown:(int)mx my:(int)my;
- (void)mouseDrag:(int)mx;
- (void)mouseUp;
@end

@interface DgEqPanel : NSObject
- (instancetype)initWithUi:(DgUi *)ui;
@property (nonatomic) BOOL open;
@property (nonatomic, copy, nullable) void (^onOpen)(void);
@property (nonatomic, readonly) CGRect panelRect;
@property (nonatomic, readonly) BOOL dragging;
- (void)drawButton:(CGRect)b cy:(CGFloat)cy;
- (void)drawPanel:(CGRect)bar;
- (BOOL)mouseDown:(int)mx my:(int)my;
- (void)mouseDrag:(int)my;
- (void)mouseUp;
@end

// ---------------------------------------------------------------- PlayerBar（musicui/PlayerBar.kt，v1.7.5：右侧独立 ↻/⇄ + 音量，无 +/音质面板）
@interface DgBar : NSObject
- (instancetype)initWithScreen:(DgScreen *)screen;
@property (nonatomic, strong, readonly) DgTunePanel *tune;
@property (nonatomic, strong, readonly) DgEqPanel *eq;
@property (nonatomic, readonly) CGRect popupRect;
- (void)draw:(CGRect)bar;
- (BOOL)mouseDown:(int)mx my:(int)my;
- (void)mouseDrag:(int)mx my:(int)my;
- (void)mouseUp;
- (BOOL)isAdjusting;
- (BOOL)isVolumeDragging;
@end

// ---------------------------------------------------------------- TracksPage（musicui/TracksPage.kt）
@interface DgTracks : NSObject
- (instancetype)initWithScreen:(DgScreen *)screen;
@property (nonatomic) CGRect area;
@property (nonatomic, copy) NSString *filterText;
@property (nonatomic) BOOL filterFocused;
@property (nonatomic, readonly) CGRect filterRect;
@property (nonatomic, readonly) BOOL sbDragging;
@property (nonatomic, readonly) NSInteger listRows;
- (void)tick;
- (void)beginFrame;
- (void)onPageChanged;
- (void)resetScroll;
- (void)resetCoverflow;
- (void)scroll:(int)wheel rows:(int)rows;
- (void)dragByRows:(CGFloat)d;              // 【-34 SCROLL】拖拽 1:1 跟手
- (void)endDragWithVelocity:(CGFloat)vRowsPerMs; // 【-34 SCROLL】抬手 fling 减速+行吸附
- (void)setListOffsetY:(CGFloat)y rowHeight:(CGFloat)rh; // -43 R16：代理 ScrollView 回写列表位置
- (CGFloat)listMaxScrollRows; // -43 R16：代理 contentSize 上界（行）
- (CGFloat)listRowHeight;     // -43 R16：代理 offset→行高口径
- (void)clearFilter;
- (NSArray *)currentTracks; // @[标题, NSArray<DgTrack*>* 或 NSNull]
- (void)focusCurrentInCoverflow;
- (void)draw:(CGRect)page;
- (void)drawList:(CGRect)area all:(NSArray<DgTrack *> *)all;
- (BOOL)scrollbarDown:(int)mx my:(int)my;
- (void)scrollbarDrag:(int)y;
- (void)scrollbarUp;
- (void)appendFilterText:(NSString *)text; // filterKeyTyped 字符输入等价（上限 60）
- (void)backspaceFilter;
- (void)clearFilterText;
- (void)locateCurrent; // 【A16】设置页「定位当前歌曲」入口调用（实现原为私有，补声明）
@property (nonatomic, readonly) BOOL animating; // -35 B16 idle 判据
@property (nonatomic, readonly) CGFloat scrollPos; // -35 B16 脏帧签名
@end

// ---------------------------------------------------------------- GridPage（musicui/GridPage.kt）
@interface DgGrid : NSObject
@property (nonatomic, readonly) NSInteger gridRealRows, gridFitRows, gridCols; @property (nonatomic, readonly) CGFloat gridCoverW; @property (nonatomic, readonly) BOOL gridNoFill; // -37 J13 自检
// -42 R13：网格自检回声几何 + clamped 标记（P1-7 复核列数/封面尺寸/钳位）
@property (nonatomic, readonly) CGFloat gridAreaWPt, gridGapPt, gridMinCPt, gridMaxCPt;
@property (nonatomic, readonly) BOOL gridClamped;
@property (nonatomic, readonly) BOOL animating; // -42 R13 E2：网格收尾保活
- (CGFloat)gridPos; - (CGFloat)gridTarget; // -42 R13 E2：内容签名入参
- (instancetype)initWithScreen:(DgScreen *)screen;
@property (nonatomic) CGRect area;
- (void)tick;
- (void)resetScroll;
- (void)scroll:(int)wheel;
- (void)dragOffset:(CGFloat)dy; // -43 R14：触控 1:1 位移（逻辑单位），旁路自造 fling 积分
- (void)setGridOffsetY:(CGFloat)y; // -43 R16：代理 ScrollView 回写网格位置
- (CGFloat)gridMaxScroll;         // -43 R16：代理 contentSize 上界（逻辑 pt）
- (void)draw:(CGRect)page title:(NSString *)title sub:(NSString *)sub items:(NSArray<DgPlaylist *> *)items loading:(BOOL)loading;
- (void)drawItems:(CGRect)area items:(NSArray<DgPlaylist *> *)items;
@end

// ---------------------------------------------------------------- ArtistPage（musicui/ArtistPage.kt）
@interface DgArtistPage : NSObject
- (instancetype)initWithScreen:(DgScreen *)screen;
@property (nonatomic) CGRect area;
- (void)tick;
- (void)scroll:(int)wheel;
- (void)dragOffset:(CGFloat)dy; // -43 R14：触控 1:1 位移
- (void)setAboutOffsetY:(CGFloat)y; // -43 R16：代理 ScrollView 回写关于页位置
- (CGFloat)aboutMaxScroll;          // -43 R16：代理 contentSize 上界
- (CGFloat)aboutPos;
- (void)draw:(CGRect)body;
@end

// ---------------------------------------------------------------- SettingsPage（musicui/SettingsPage.kt）
@interface DgSettingsPage : NSObject
- (instancetype)initWithScreen:(DgScreen *)screen;
@property (nonatomic) CGRect area;
@property (nonatomic, readonly) BOOL editing;
@property (nonatomic, strong, nullable) id bindingKey;
- (void)tick;
- (void)beginFrame;
- (void)resetScroll;
- (void)scroll:(int)wheel;
- (void)dragByPoints:(CGFloat)delta; // 手工页唯一滚动写入口；原生 proxy 页不得调用
- (void)draw:(CGRect)body;
- (void)commitEdit;
- (void)stopDrag;
- (BOOL)resetKeyAt:(int)mx my:(int)my;   // 键位绑定：iOS 无键盘 → 恒 NO（差异点）
- (BOOL)bindMouse:(int)button;           // 同上恒 NO
- (BOOL)keyTyped:(unichar)ch keyCode:(int)keyCode; // 数值/颜色编辑输入桥接
- (void)onClickElsewhere:(nullable DgHit *)hit;
@end

// ---------------------------------------------------------------- LoginDialog（musicui/LoginDialog.kt）
@interface DgLoginDialog : NSObject
- (instancetype)initWithScreen:(DgScreen *)screen;
@property (nonatomic, readonly) BOOL visible;
- (void)open;
- (void)draw;
- (void)mouseClicked:(int)mx my:(int)my button:(int)button;
- (void)uploadQr;
@end

// ---------------------------------------------------------------- PartyPage（musicui/PartyPage.kt）
@interface DgPartyPage : NSObject
- (instancetype)initWithScreen:(DgScreen *)screen;
@property (nonatomic) BOOL codeFocused;
@property (nonatomic) BOOL proxyFocused;
@property (nonatomic, readonly) CGRect codeRect;
@property (nonatomic, readonly) CGRect proxyRect;
- (void)commitProxy;
- (void)draw:(CGRect)area;
- (BOOL)keyTyped:(unichar)ch keyCode:(int)keyCode;
@end

// drawArtistLinks（ArtistPage.kt 内共享函数；PlayerBar/TracksPage 调用）
void DgDrawArtistLinks(DgScreen *screen, DgTrack *t, CGFloat x, CGFloat y, CGFloat maxW, CGFloat size, DgColor color, CGRect clip, BOOL hasClip);

NS_ASSUME_NONNULL_END