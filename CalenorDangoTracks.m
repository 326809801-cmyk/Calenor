// CalenorDangoTracks.m — DangoMusic v1.7.5（tag 93286a4）1:1 等价转译
// 对应源码（scratch/DangoMusic-175/common/ui/src/main/kotlin/me/sorihiko/dango/）：
//   musicui/TracksPage.kt（685 行）· musicui/GridPage.kt（100 行）
//   musicui/ArtistPage.kt（480 行，含文件内共享函数 drawArtistLinks）
//   music/CoverArt.kt 头像取色相关算法（ArtistPage.accentOf 的像素采样 / HSB 推导）
// 红线：命令式逐帧绘制；循环不合并、不提取源码不存在的公共函数、不改调用顺序；
//       写死坐标/尺寸/颜色/时序照搬源码；全部 push/pop 与裁剪保留。
// [MAP] 段头标注 <源码文件>:<函数>:<v1.7.5 行号>；玻璃调用点标【玻璃替换点】。
#import "CalenorDangoInternal.h"
extern BOOL DgGlassBackendEnabled; // CalenorDangoCore.m
#import "CalenorPerfLog.h" // R32：面板自采样打点
#import <math.h>
#import <stdlib.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

// Coverflow Item 私有载体（源码 TracksPage.kt:575 class Item）
@interface DgCfItem : NSObject { @public int i; CGFloat d; CGRect b; }
@end

// ---------------------------------------------------------------- 工具（源码内联等价物，未提取为页面公共逻辑）
// TracksPage.kt:684-685 SEL_MAX_SLIDE / SEL_ENTRY
static const CGFloat SEL_MAX_SLIDE = 8.0f;
static const CGFloat SEL_ENTRY = 3.0f;

// Spring.kt:51-54 mixColor 等价（桥接层 DgColorMix，见 CalenorDangoCore.m:58）
static inline DgColor DgMix(DgColor a, DgColor b, CGFloat t) { return DgColorMix(a, b, t); }

static inline DgColor DgColorFromRGB(UInt32 rgb) {
    return DgC(((rgb >> 16) & 0xFF) / 255.0f, ((rgb >> 8) & 0xFF) / 255.0f, (rgb & 0xFF) / 255.0f, 1.0f);
}

// CharSequence.isBlank 等价：去掉空白后长度为 0
static inline BOOL DgIsBlank(NSString *s) {
    return [[s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] length] == 0;
}

// 【-36 R3】封面 nil 三态占位：Loading=浅灰底+静止细环矢量（不转、无每帧动画）；
// Failed=灰底+中性 10pt CJK Medium「封面失败」（禁红字）；Ready 由调用方画真图。
static void DgDrawCoverPlaceholder(DgUi *ui, CGRect b, CGFloat radius, DgCoverState state) {
    DgContext *ctx = ui.ctx;
    [ctx drawShape:b style:DgShape(DgTrackColor, radius)];
    if (state == DgCoverStateFailed) {
        NSString *msg = @"封面失败";
        CGFloat sz = 10.0f / ui.scale;
        [ui text:msg cx:CGRectGetMidX(b) cy:CGRectGetMidY(b) size:sz
             color:DgTextSecondary font:DgFontMedium];
    } else if (state == DgCoverStateLoading) {
        CGFloat rr = MIN(b.size.width, b.size.height) * 0.28f;
        CGRect ring = DgB(b.origin.x + b.size.width / 2.0f - rr, b.origin.y + b.size.height / 2.0f - rr, rr * 2.0f, rr * 2.0f);
        [ctx drawShape:ring style:DgShapeBorder(DgColorTransparent, rr, 1.5f / ui.scale, DgTextTertiary)];
    } else if (state == DgCoverStateEmpty) {
        // -43 R14：空 url / 缓存驱逐 → 中性描边方块占位（与 Loading 同尺寸，不画加载环；无图片资源）
        CGFloat pad = MIN(b.size.width, b.size.height) * 0.24f;
        CGRect box = DgB(CGRectGetMidX(b) - pad, CGRectGetMidY(b) - pad, pad * 2.0f, pad * 2.0f);
        [ctx drawShape:box style:DgShapeBorder(DgColorTransparent, MIN(4.0f / ui.scale, pad * 0.3f), 1.2f / ui.scale, DgTextTertiary)];
    }
    // -37 J10：Ready 但图被 NSCache 驱逐 / Empty 空 url → 中立底卡（源码 Ui.kt:114 null→TRACK 底卡），不再画 Loading 环
}

// java.awt.Color.RGBtoHSB 等价（源码 ArtistPage.kt:189 / CoverArt.kt:105 同一算法，公式不改）
static void DgRGBToHSB(int r, int g, int b, CGFloat hsb[3]) {
    CGFloat rf = r / 255.0f, gf = g / 255.0f, bf = b / 255.0f;
    CGFloat cmax = fmax(fmax(rf, gf), bf), cmin = fmin(fmin(rf, gf), bf), delta = cmax - cmin;
    CGFloat h = 0.0f, s = 0.0f, v = cmax;
    if (cmax != 0.0f) s = delta / cmax;
    if (delta != 0.0f) {
        if (cmax == rf) h = fmod((gf - bf) / delta, 6.0f);
        else if (cmax == gf) h = (bf - rf) / delta + 2.0f;
        else h = (rf - gf) / delta + 4.0f;
        h *= 60.0f;
        if (h < 0.0f) h += 360.0f;
    }
    hsb[0] = h / 360.0f; hsb[1] = s; hsb[2] = v;
}

// java.awt.Color.HSBtoRGB 等价（ArtistPage.kt:204 / CoverArt.kt:139 同一算法）
static UInt32 DgHSBToRGB(CGFloat h, CGFloat s, CGFloat v) {
    CGFloat r, g, b;
    if (s == 0.0f) { r = g = b = v; }
    else {
        CGFloat x = h * 6.0f, f = x - floor(x);
        CGFloat p = v * (1.0f - s), q = v * (1.0f - f * s), t = v * (1.0f - (1.0f - f) * s);
        switch ((int)floor(x) % 6) {
            case 0: r = v; g = t; b = p; break;
            case 1: r = q; g = v; b = p; break;
            case 2: r = p; g = v; b = t; break;
            case 3: r = p; g = q; b = v; break;
            case 4: r = t; g = p; b = v; break;
            default: r = v; g = p; b = q; break;
        }
    }
    return ((UInt32)round(r * 255) << 16) | ((UInt32)round(g * 255) << 8) | (UInt32)round(b * 255);
}

// ArtistPage.kt:174-206 accentOf(BufferedImage)：头像代表色采样。
// 桥接差异：源码采样 BufferedImage 直读 ARGB；本实现把 UIImage 光栅化为 RGBA8 后按相同步长（x+=3,y+=3）、
// 相同权重 w = s²v + 0.002、相同 HSB 推导公式取色；premultiplied 颜色先按 alpha 还原（审计表登记）。
static DgColor DgAccentOfImage(UIImage *img) {
    DgColor neutral = DgC(0.92f, 0.92f, 0.96f, 1.0f); // ArtistPage.kt:440 NEUTRAL_ACCENT
    CGImageRef cg = img.CGImage;
    if (!cg) return neutral;
    size_t w = CGImageGetWidth(cg), h = CGImageGetHeight(cg);
    if (w == 0 || h == 0) return neutral;
    CGColorSpaceRef sp = CGColorSpaceCreateDeviceRGB();
    CGContextRef c = CGBitmapContextCreate(NULL, w, h, 8, w, sp,
                                           kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    if (!c) { CGColorSpaceRelease(sp); return neutral; }
    CGContextDrawImage(c, CGRectMake(0, 0, w, h), cg);
    const UInt8 *bytes = CGBitmapContextGetData(c);
    double r = 0.0, g = 0.0, b = 0.0, total = 0.0;
    if (bytes) {
        for (size_t y = 0; y < h; y += 3) {
            for (size_t x = 0; x < w; x += 3) {
                const UInt8 *px = bytes + (y * w + x) * 4;
                CGFloat a = px[3];
                if (a < 128.0f) continue; // ArtistPage.kt:185 (argb ushr 24) >= 128
                CGFloat ar = px[0], ag = px[1], ab = px[2];
                if (a > 0.0f) { // 去预乘（源码 BufferedImage 为 straight alpha）
                    ar = MIN(255.0f, ar * 255.0f / a);
                    ag = MIN(255.0f, ag * 255.0f / a);
                    ab = MIN(255.0f, ab * 255.0f / a);
                }
                CGFloat hsb[3];
                DgRGBToHSB((int)ar, (int)ag, (int)ab, hsb);
                double wt = (double)(hsb[1] * hsb[1] * hsb[2]) + 0.002; // ArtistPage.kt:190
                r += ar * wt; g += ag * wt; b += ab * wt; total += wt;
            }
        }
    }
    CGContextRelease(c);
    CGColorSpaceRelease(sp);
    if (total <= 0.0) return neutral;
    int ar = (int)(r / total), ag = (int)(g / total), ab = (int)(b / total); // ArtistPage.kt:201 toInt 截断
    CGFloat hsb[3];
    DgRGBToHSB(ar, ag, ab, hsb);
    if (hsb[1] < 0.12f) return neutral; // ArtistPage.kt:203 黑白头像 → 淡白
    CGFloat sat = hsb[1] < 0.45f ? 0.45f : (hsb[1] > 0.8f ? 0.8f : hsb[1]);
    UInt32 rgb = DgHSBToRGB(hsb[0], sat, 0.95f);
    return DgColorFromRGB(rgb);
}

// Pair<Int, NeteaseTrack> 桥接：源码列表元素带原始序号（筛选/定位/播放全部都用它）
static NSDictionary *DgTrackPair(NSInteger i, DgTrack *t) { return @{ @"i": @(i), @"t": t }; }
static NSInteger DgPairIndex(NSDictionary *p) { return [p[@"i"] integerValue]; }
static DgTrack *DgPairTrack(NSDictionary *p) { return p[@"t"]; }

// 搜索聚合结果兼容取值（不同端点/版本字段名不一：name/artistName、coverUrl/picUrl 等）
static NSString *DgSearchText(id v) {
    if ([v isKindOfClass:[NSString class]]) return [(NSString *)v length] > 0 ? (NSString *)v : @"";
    if ([v isKindOfClass:[NSNumber class]]) return [(NSNumber *)v stringValue];
    return @"";
}
static NSString *DgSearchName(NSDictionary *d) {
    NSString *s = DgSearchText(d[@"name"]);
    if (s.length == 0) s = DgSearchText(d[@"artistName"]);
    if (s.length == 0) s = DgSearchText(d[@"playlistName"]);
    if (s.length == 0) s = DgSearchText(d[@"title"]);
    if (s.length > 0) return s;
    id sub = d[@"artist"];
    if (![sub isKindOfClass:[NSDictionary class]]) sub = d[@"playlist"];
    if ([sub isKindOfClass:[NSDictionary class]]) return DgSearchName((NSDictionary *)sub);
    return @"";
}
static NSString *DgSearchCover(NSDictionary *d) {
    NSString *s = DgSearchText(d[@"coverUrl"]);
    if (s.length == 0) s = DgSearchText(d[@"picUrl"]);
    if (s.length == 0) s = DgSearchText(d[@"coverImgUrl"]);
    if (s.length == 0) s = DgSearchText(d[@"img1v1Url"]);
    if (s.length == 0) s = DgSearchText(d[@"avatarUrl"]);
    if (s.length > 0) return s;
    id sub = d[@"al"];
    if (![sub isKindOfClass:[NSDictionary class]]) sub = d[@"album"];
    if (![sub isKindOfClass:[NSDictionary class]]) sub = d[@"playlist"];
    if ([sub isKindOfClass:[NSDictionary class]]) {
        NSDictionary *sd = (NSDictionary *)sub;
        s = DgSearchText(sd[@"coverUrl"]);
        if (s.length == 0) s = DgSearchText(sd[@"picUrl"]);
        if (s.length == 0) s = DgSearchText(sd[@"coverImgUrl"]);
    }
    return s;
}
static NSString *DgSearchId(NSDictionary *d) {
    NSString *s = DgSearchText(d[@"id"]);
    if (s.length == 0) s = DgSearchText(d[@"artistId"]);
    if (s.length == 0) s = DgSearchText(d[@"playlistId"]);
    if (s.length == 0) s = DgSearchText(d[@"aid"]);
    if (s.length == 0) s = DgSearchText(d[@"pid"]);
    return s;
}
static NSDictionary *DgSearchPlaylistSource(NSDictionary *d) {
    if (DgSearchId(d).length > 0) return d;
    id sub = d[@"playlist"];
    return [sub isKindOfClass:[NSDictionary class]] ? (NSDictionary *)sub : d;
}

// ================================================================= TracksPage（musicui/TracksPage.kt）
@interface DgTracks () {
    // TracksPage.kt:45-48 列表滚动
    int _scroll;
    CGFloat _listPos;
    // 【-34 SCROLL 覆盖】连续拖拽 + iOS 原生减速（normalDecelerationRate 0.998/ms 等价）；行吸附保留
    BOOL _dragHold;
    BOOL _flingOn;
    CGFloat _flingV; // rows/ms
    // TracksPage.kt:51-55 滚动条
    CGRect _sbTrack;
    int _sbTotal;
    CGFloat _sbGrab;
    // R25 修①：列表总行数的持久副本。_sbTotal 每帧开头被 beginFrame 清零（滚动条语义），
    // 而滚动范围必须在"画完这一帧"之后仍然有效，否则代理滚动区每帧塌成屏幕高 → 一下拉就弹回。
    int _listTotal;
    // TracksPage.kt:58-59 定位闪烁
    NSString *_flashId;
    int64_t _flashAt;
    // TracksPage.kt:62-63 封面墙
    int _cfTarget;
    CGFloat _cfPos;
    // TracksPage.kt:86-90 选中行高亮弹簧
    DgSpring _selPos;
    DgSpring _selPress;
    BOOL _selSnap;
    // TracksPage.kt:121-134 筛选缓存（源码 List 引用相等 ===，桥接用指针比较 + 强引用保活）
    NSArray<DgTrack *> *_filterSrcKeep;
    const void *_filterSrc;
    NSString *_filterCacheKey;
    NSArray<NSDictionary *> *_filterCache;
    // TracksPage.kt:190-198 drawList 嵌入用缓存
    NSArray<DgTrack *> *_embeddedSrcKeep;
    const void *_embeddedSrc;
    NSArray<NSDictionary *> *_embedded;
    // TracksPage.kt:222-225 列表/封面墙切换
    DgSpring _viewPill;
    DgSpring _viewFade;
    BOOL _lastCover;
    NSNumber *_viewFrom;
    // TracksPage.kt:267-268 加载进度条弹簧
    long long _loadKey;
    DgSpring _loadBar;
    // R32：当前播放行命中缓存——避免每帧 indexOfObjectPassingTest 线性扫描整表
    NSString *_curRowKey;
    NSInteger _curRowCache;
    BOOL _curRowCacheValid;
}
@property (nonatomic, weak) DgScreen *screen;
@property (nonatomic, weak) DgUi *ui;
- (CGFloat)drawSearchSections:(CGRect)area;
- (CGFloat)drawSearchSection:(NSArray<NSDictionary *> *)items artist:(BOOL)artist x:(CGFloat)x y:(CGFloat)y width:(CGFloat)width limitY:(CGFloat)limitY;
@end

@implementation DgTracks

- (instancetype)initWithScreen:(DgScreen *)screen {
    self = [super init];
    if (self) {
        _screen = screen;
        _ui = screen.ui;
        _filterText = @"";
        _filterFocused = NO;
        _filterRect = CGRectZero;
        _listRows = 10;
        _listTotal = 0;
        _sbDragging = NO;
        _flashId = @"";
        _flashAt = 0;
        _filterSrc = NULL; _filterSrcKeep = nil; _filterCacheKey = @""; _filterCache = @[];
        _embeddedSrc = NULL; _embeddedSrcKeep = nil; _embedded = @[];
        DgScreenState *st = DgScreenState.shared;
        _lastCover = st.coverView;
        _viewPill = DgSpringMake(300.0f, 23.0f, st.coverView ? 1.0f : 0.0f); // TracksPage.kt:222
        _viewFade = DgSpringMake(210.0f, 24.0f, 1.0f);                    // TracksPage.kt:223
        _viewFrom = nil;
        _selPos = DgSpringMake(320.0f, 26.0f, 0.0f);                        // TracksPage.kt:86
        _selPress = DgSpringMake(420.0f, 13.0f, 0.0f);                    // TracksPage.kt:88
        _selSnap = YES;
        _loadKey = -1;
        _loadBar = DgSpringMake(160.0f, 24.0f, 0.0f);
    }
    return self;
}

// [MAP] musicui/TracksPage.kt:65-67 tracksPage
- (BOOL)tracksPage {
    DgPage p = DgScreenState.shared.page;
    return p == DgPagePLAYLIST || p == DgPageSEARCH || p == DgPageQUEUE;
}

// [MAP] musicui/TracksPage.kt:70-73 tick
- (void)tick {
    _cfPos = [_ui approach:_cfPos target:(CGFloat)_cfTarget timeMs:90.0f];
    if (fabs(_cfTarget - _cfPos) < 0.001f) _cfPos = (CGFloat)_cfTarget;
}

// [MAP] musicui/TracksPage.kt:75-77 beginFrame
- (void)beginFrame {
    // R34：滚动条总行数不能在 prepare 清 0（按压跨帧时 scrollbarDown 会误判无可滚动而失效）；
    // 只在离开列表页/封面墙时才失效，列表页由 draw 内每次重新写入 _sbTotal。
    if (!self.tracksPage && !DgScreenState.shared.coverView) _sbTotal = 0;
}

// [MAP] musicui/TracksPage.kt:80-83 onPageChanged
- (void)onPageChanged {
    _listPos = (CGFloat)_scroll;
    _selSnap = YES;
}

// [MAP] musicui/TracksPage.kt:92-94 resetScroll
- (void)resetScroll { _scroll = 0; }

// [MAP] musicui/TracksPage.kt:96-99 resetCoverflow
- (void)resetCoverflow { _cfTarget = 0; _cfPos = 0.0f; }

// [MAP] musicui/TracksPage.kt:101-103 scroll(wheel, rows)
- (void)scroll:(int)wheel rows:(int)rows {
    if (DgScreenState.shared.coverView) _cfTarget += (wheel > 0) ? -1 : 1;
    else _scroll += rows;
}
// 【-34 SCROLL 覆盖】拖拽 1:1 跟手（rows 增量，方向由宿主映射）；钳制边界；_scroll 同步取整供滚动条/吸附
- (BOOL)animating { return _flingOn || _dragHold; } // -35 B16
- (CGFloat)scrollPos { return _listPos; } // -35 B16
- (void)dragByRows:(CGFloat)d {
    _flingOn = NO; _dragHold = YES;
    CGFloat maxS = [self listMaxScrollRows];
    _listPos = MIN(maxS, MAX(0.0f, _listPos + d));
    _scroll = (int)round(_listPos);
}
- (CGFloat)listRowHeight { return 41.0f / _ui.scale; } // R27 T3/T4：行距 39→41pt（封面间距/歌名间距同步微增），与 drawTrackList:746 同源
- (CGFloat)listMaxScrollRows { return MAX(0.0f, (CGFloat)_listTotal - _listRows); }
- (void)setListOffsetY:(CGFloat)y rowHeight:(CGFloat)rh {
    CGFloat maxS = [self listMaxScrollRows];
    CGFloat rows = rh > 0.0f ? y / rh : 0.0f;
    _flingOn = NO; _dragHold = NO; _flingV = 0.0;
    _listPos = MIN(maxS, MAX(0.0f, rows));
    _scroll = (int)round(_listPos);
}
// 【-34 SCROLL 覆盖】抬手 fling：v0 rows/ms；tick 内 v*=0.998^dt（UIScrollView normalDecelerationRate 等价）；
// 速度低于阈值或触边即结束并取整吸附（保留源码行吸附语义：easeScroll 70ms settles 到整数行）
- (void)endDragWithVelocity:(CGFloat)vRowsPerMs {
    _dragHold = NO;
    _flingV = vRowsPerMs;
    _flingOn = fabs(vRowsPerMs) > 0.0005f;
    if (!_flingOn) _scroll = (int)round(_listPos);
}

// [MAP] musicui/TracksPage.kt:107-116 currentTracks
// 返回 @[ NSString *title, NSArray<DgTrack*> *tracks 或 NSNull ]
- (NSArray *)currentTracks {
    DgScreenState *st = DgScreenState.shared;
    DgLibrary *lib = DgLibrary.shared;
    DgPlayer *player = DgPlayer.shared;
    switch (st.page) {
        case DgPageSEARCH: {
            NSString *title = [NSString stringWithFormat:@"\"%@\"", st.lastQuery ?: @""];
            return @[ title, lib.searchResults ?: [NSNull null] ];
        }
        case DgPageQUEUE:
            return @[ DgI18nText(@"Now Playing"), player.queue ?: @[] ];
        case DgPagePLAYLIST: {
            DgPlaylist *p = st.opened;
            NSString *title = p.name ?: @"";
            NSArray<DgTrack *> *tracks = nil;
            if (p == nil) tracks = nil;
            else if (p.pid == DgFMID && player.radioActive) tracks = player.queue; // 源码 MusicPlayer.radio != null
            else tracks = [lib tracks:p.pid];
            return @[ title, tracks ?: [NSNull null] ];
        }
        default:
            return @[ @"", [NSNull null] ];
    }
}

// [MAP] musicui/TracksPage.kt:118 norm
- (NSString *)norm:(NSString *)s {
    return [[s lowercaseString] stringByReplacingOccurrencesOfString:@" " withString:@""];
}

// [MAP] musicui/TracksPage.kt:121-134 shown
- (NSArray<NSDictionary *> *)shown:(NSArray<DgTrack *> *)all {
    NSString *key = [self norm:self.filterText ?: @""];
    if (all == (__bridge NSArray<DgTrack *> *)_filterSrc && [key isEqualToString:_filterCacheKey]) return _filterCache;
    _filterSrc = (__bridge const void *)all;
    _filterSrcKeep = all;
    _filterCacheKey = key;
    NSMutableArray<NSDictionary *> *out = [NSMutableArray array];
    if (key.length == 0) {
        [all enumerateObjectsUsingBlock:^(DgTrack *t, NSUInteger i, BOOL *stop) {
            [out addObject:DgTrackPair((NSInteger)i, t)];
        }];
    } else {
        [all enumerateObjectsUsingBlock:^(DgTrack *t, NSUInteger i, BOOL *stop) {
            BOOL hit = [[self norm:t.name] containsString:key];
            if (!hit) {
                for (NSString *an in t.artists) { if ([[self norm:an] containsString:key]) { hit = YES; break; } }
            }
            if (hit) [out addObject:DgTrackPair((NSInteger)i, t)];
        }];
    }
    _filterCache = out;
    return out;
}

// [MAP] musicui/TracksPage.kt:136-139 clearFilter
- (void)clearFilter {
    self.filterText = @"";
    self.filterFocused = NO;
}

// 源码 MusicSource 单音源桥接：radio() 仅在 PLAYLIST 且 opened.id == FM_ID 时为真（源码另要求 selected == NETEASE，
// Calenor 仅有网易云音源，该条件恒真 → 差异点登记）。
- (BOOL)fmRadio {
    DgScreenState *st = DgScreenState.shared;
    return st.page == DgPagePLAYLIST && st.opened != nil && st.opened.pid == DgFMID;
}

// [MAP] musicui/TracksPage.kt:142-144 playFrom
- (void)playFrom:(NSArray<DgTrack *> *)all index:(NSInteger)index {
    DgScreenState *st = DgScreenState.shared;
    DgPlayer *player = DgPlayer.shared;
    if (st.page == DgPageQUEUE) { [player playIndex:index]; return; }
    [player playQueue:all startIndex:index radio:[self fmRadio]];
}

// [MAP] musicui/TracksPage.kt:152-169 locateCurrent
- (void)locateCurrent {
    NSArray *cur = self.currentTracks;
    NSArray<DgTrack *> *all = cur[1] == [NSNull null] ? nil : cur[1];
    if (!all) return;
    DgTrack *curTrack = DgPlayer.shared.current;
    if (!curTrack) return;
    NSArray<NSDictionary *> *list = [self shown:all];
    NSInteger idx = [list indexOfObjectPassingTest:^BOOL(NSDictionary *p, NSUInteger i, BOOL *stop) {
        return [DgPairTrack(p).key isEqualToString:curTrack.key];
    }];
    if (idx < 0 && self.filterText.length > 0) { // 被筛选掉了：清掉筛选再找
        [self clearFilter];
        list = [self shown:all];
        idx = [list indexOfObjectPassingTest:^BOOL(NSDictionary *p, NSUInteger i, BOOL *stop) {
            return [DgPairTrack(p).key isEqualToString:curTrack.key];
        }];
    }
    if (idx < 0) return;
    _scroll = (int)MAX(0, idx - (NSInteger)_listRows / 2);
    _cfTarget = (int)idx;
    _cfPos = (CGFloat)idx;
    _flashId = curTrack.key;
    _flashAt = DgNowMillis();
}

// [MAP] musicui/TracksPage.kt:171-174 currentInList
- (BOOL)currentInList {
    DgTrack *curTrack = DgPlayer.shared.current;
    if (!curTrack) return NO;
    NSArray *cur = self.currentTracks;
    NSArray<DgTrack *> *list = cur[1] == [NSNull null] ? nil : cur[1];
    if (!list) return NO;
    for (DgTrack *t in list) if ([t.key isEqualToString:curTrack.key]) return YES;
    return NO;
}

// [MAP] musicui/TracksPage.kt:177-183 focusCurrentInCoverflow
- (void)focusCurrentInCoverflow {
    NSArray *cur = self.currentTracks;
    if (cur[1] == [NSNull null]) return;
    NSArray<NSDictionary *> *tracks = [self shown:cur[1]];
    if (!tracks) return;
    DgTrack *curTrack = DgPlayer.shared.current;
    NSInteger idx = -1;
    if (curTrack) {
        idx = [tracks indexOfObjectPassingTest:^BOOL(NSDictionary *p, NSUInteger i, BOOL *stop) {
            return [DgPairTrack(p).key isEqualToString:curTrack.key];
        }];
    }
    _cfTarget = (idx >= 0) ? (int)idx : 0;
    _cfPos = (CGFloat)_cfTarget;
}

// [MAP] musicui/TracksPage.kt:188-195 drawList
- (void)drawList:(CGRect)area all:(NSArray<DgTrack *> *)all {
    self.area = area;
    if (all != (__bridge NSArray<DgTrack *> *)_embeddedSrc) {
        _embeddedSrc = (__bridge const void *)all;
        _embeddedSrcKeep = all;
        NSMutableArray<NSDictionary *> *out = [NSMutableArray array];
        [all enumerateObjectsUsingBlock:^(DgTrack *t, NSUInteger i, BOOL *stop) { [out addObject:DgTrackPair((NSInteger)i, t)]; }];
        _embedded = out;
    }
    [self drawTrackList:area all:all tracks:_embedded];
}

// [MAP] musicui/TracksPage.kt:200-219 draw(page)
- (void)draw:(CGRect)page {
    NSArray *cur = self.currentTracks;
    NSString *title = cur[0];
    NSArray<DgTrack *> *tracks = cur[1] == [NSNull null] ? nil : cur[1];
    CGFloat y = page.origin.y;
    __block CGFloat headerH = 62.0f;
    [_ui headerAnim:^{ headerH = [self drawHeader:page title:title tracks:tracks]; }];
    // F3/B9：手机端最近播放标题与内容整体上移（6→10pt）；iPad 不变。
    CGFloat bodyTop = y + headerH - (DgIsPhone() ? 10.0f : 0.0f);
    self.area = DgB(page.origin.x, bodyTop, page.size.width, CGRectGetMaxY(page) - bodyTop);
    if (DgScreenState.shared.page == DgPageSEARCH) {
        CGRect baseArea = self.area;
        CGFloat secH = [self drawSearchSections:baseArea];
        if (secH > 0.0f) {
            self.area = DgB(baseArea.origin.x, baseArea.origin.y + secH, baseArea.size.width,
                            MAX(0.0f, baseArea.size.height - secH));
        }
    }
    if (!tracks) return;
    NSArray<NSDictionary *> *list = [self shown:tracks];
    if (list.count == 0 && self.filterText.length > 0) {
        [_ui text:DgI18nFormat(@"No songs match \"%@\"", self.filterText) x:self.area.origin.x + 12.0f y:self.area.origin.y + 20.0f size:12.0f color:DgTextTertiary];
        return;
    }
    // [MAP] TracksPage.kt:212-217 云盘空歌单分支：CloudDrives.id/note 在 Calenor 无后端 → 恒不命中（差异点 D1）
    [self drawViews:self.area tracks:tracks list:list];
}

// 搜索页聚合分区：歌曲列表上方固定显示最多 5 位歌手 / 5 个歌单，行可点击
- (CGFloat)drawSearchSections:(CGRect)area {
    DgLibrary *lib = DgLibrary.shared;
    NSMutableArray<NSDictionary *> *artists = [NSMutableArray array];
    for (id obj in lib.searchArtists) {
        if (artists.count >= 5) break;
        if (![obj isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *d = (NSDictionary *)obj;
        if (DgSearchName(d).length == 0) continue;
        [artists addObject:d];
    }
    NSMutableArray<NSDictionary *> *playlists = [NSMutableArray array];
    for (id obj in lib.searchPlaylists) {
        if (playlists.count >= 5) break;
        if (![obj isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *d = (NSDictionary *)obj;
        NSDictionary *src = DgSearchPlaylistSource(d);
        if (DgSearchName(d).length == 0 && DgSearchName(src).length == 0) continue;
        if (DgSearchId(src).longLongValue <= 0) continue;
        [playlists addObject:d];
    }
    if (artists.count == 0 && playlists.count == 0) return 0.0f;
    CGFloat gap = 16.0f;
    BOOL split = area.size.width >= 360.0f && artists.count > 0 && playlists.count > 0;
    CGFloat colW = split ? (area.size.width - gap) / 2.0f : area.size.width;
    CGFloat limitY = CGRectGetMaxY(area) - _ui.bottomInset;
    CGFloat artH = 0.0f, plH = 0.0f;
    if (artists.count > 0)
        artH = [self drawSearchSection:artists artist:YES x:area.origin.x y:area.origin.y
                                 width:colW limitY:limitY];
    if (playlists.count > 0) {
        CGFloat px = split ? (area.origin.x + colW + gap) : area.origin.x;
        CGFloat py = split ? area.origin.y : (area.origin.y + artH + (artH > 0.0f ? 6.0f : 0.0f));
        plH = [self drawSearchSection:playlists artist:NO x:px y:py
                                width:colW limitY:limitY];
    }
    CGFloat used = split ? MAX(artH, plH) : (artH + (artH > 0.0f && plH > 0.0f ? 6.0f : 0.0f) + plH);
    return MIN(used, area.size.height);
}

- (CGFloat)drawSearchSection:(NSArray<NSDictionary *> *)items artist:(BOOL)artist x:(CGFloat)x y:(CGFloat)y width:(CGFloat)width limitY:(CGFloat)limitY {
    if (items.count == 0) return 0.0f;
    CGFloat titleH = 20.0f;
    CGFloat rowH = 30.0f;
    [_ui text:(artist ? @"歌手" : @"歌单") x:x + 12.0f y:y size:12.0f color:DgTextSecondary font:DgFontSemibold];
    CGFloat rowY = y + titleH;
    NSUInteger drawn = 0;
    for (NSDictionary *d in items) {
        if (rowY + rowH > limitY + 0.5f) break;
        CGRect row = DgB(x + 2.0f, rowY, width - 4.0f, rowH - 2.0f);
        if ([_ui hover:row]) [_ui card:row color:DgCardHover radius:8.0f];
        CGFloat thumb = 22.0f;
        CGRect tb = DgB(row.origin.x + 6.0f, row.origin.y + (row.size.height - thumb) / 2.0f, thumb, thumb);
        CGFloat tx = CGRectGetMaxX(tb) + 8.0f;
        if (artist) {
            NSString *aid = DgSearchId(d);
            NSString *name = DgSearchName(d);
            NSString *ident = [NSString stringWithFormat:@"sa|%@", aid.length > 0 ? aid : name];
            UIImage *img = [DgCovers.shared roundedIdentity:ident url:DgSearchCover(d) factor:0.5f];
            if (img) [_ui drawCover:tb tex:img radius:thumb / 2.0f];
            else [_ui.ctx drawShape:tb style:DgShape(DgTrackColor, thumb / 2.0f)];
            NSString *shown = [_ui trim:name maxW:CGRectGetMaxX(row) - 10.0f - tx size:13.0f font:DgFontMedium];
            [_ui text:shown x:tx cy:CGRectGetMidY(row) size:13.0f color:DgTextPrimary font:DgFontMedium];
            DgArtistRef *ref = [DgArtistRef new];
            ref.aid = aid;
            ref.name = name;
            [_ui addHit:row key:nil action:^{ [self.screen openArtist:ref]; }];
        } else {
            NSDictionary *src = DgSearchPlaylistSource(d);
            long long pid = DgSearchId(src).longLongValue;
            NSString *name = DgSearchName(d);
            if (name.length == 0) name = DgSearchName(src);
            DgPlaylist *p = [DgPlaylist fromDict:src];
            p.pid = pid;
            if (p.name.length == 0) p.name = name;
            if (p.coverUrl.length == 0) p.coverUrl = DgSearchCover(d);
            UIImage *img = [DgCovers.shared playlistRounded:p factor:0.12f];
            if (img) [_ui drawCover:tb tex:img radius:6.0f];
            else [_ui.ctx drawShape:tb style:DgShape(DgTrackColor, 6.0f)];
            NSString *shown = [_ui trim:name maxW:CGRectGetMaxX(row) - 10.0f - tx size:13.0f font:DgFontMedium];
            [_ui text:shown x:tx cy:CGRectGetMidY(row) size:13.0f color:DgTextPrimary font:DgFontMedium];
            [_ui addHit:row key:nil action:^{ [self.screen openPlaylist:p from:@(DgPageSEARCH)]; }];
        }
        drawn++;
        rowY += rowH;
    }
    if (drawn == 0) return 0.0f;
    return titleH + (CGFloat)drawn * rowH + 6.0f;
}

// [MAP] musicui/TracksPage.kt:227-253 drawViews
- (void)drawViews:(CGRect)area tracks:(NSArray<DgTrack *> *)tracks list:(NSArray<NSDictionary *> *)list {
    BOOL cover = DgScreenState.shared.coverView;
    if (cover != _lastCover) {
        _viewFrom = [NSNumber numberWithBool:_lastCover];
        _lastCover = cover;
        _viewFade.x = 0.0f;
        _viewFade.v = 0.0f;
    }
    CGFloat t = DgSpringTick(&_viewFade, 1.0f);
    NSNumber *from = _viewFrom;
    if (from == nil || t >= 0.999f) {
        _viewFrom = nil;
        if (cover) {
            [_ui itemAnim:0 block:^{ [self drawCoverflow:area all:tracks shownList:list]; }];
        } else {
            [self drawTrackList:area all:tracks tracks:list];
        }
        return;
    }
    CGFloat dir = cover ? 1.0f : -1.0f;
    CGFloat out = MIN(1.0f, MAX(0.0f, 1.0f - t * 1.6f));
    if (out > 0.01f) {
        NSUInteger keep = _ui.hits.count;
        BOOL fromCover = [from boolValue];
        [_ui shiftedDx:-dir * 36.0f * MIN(t, 1.0f) dy:0.0f alpha:out block:^{ [self drawView:fromCover area:area tracks:tracks list:list]; }];
        while (_ui.hits.count > keep) [_ui.hits removeLastObject];
    }
    [_ui shiftedDx:dir * 36.0f * (1.0f - t) dy:0.0f alpha:MIN(t, 1.0f) block:^{ [self drawView:cover area:area tracks:tracks list:list]; }];
}

// [MAP] musicui/TracksPage.kt:255-257 drawView
- (void)drawView:(BOOL)cover area:(CGRect)area tracks:(NSArray<DgTrack *> *)tracks list:(NSArray<NSDictionary *> *)list {
    if (cover) [self drawCoverflow:area all:tracks shownList:list];
    else [self drawTrackList:area all:tracks tracks:list];
}

// [MAP] musicui/TracksPage.kt:260-262 partiallyLoaded
- (BOOL)partiallyLoaded {
    DgScreenState *st = DgScreenState.shared;
    if (st.page != DgPagePLAYLIST || !st.opened) return NO;
    return [DgLibrary.shared loadingTracks:st.opened.pid];
}

// [MAP] musicui/TracksPage.kt:264 loadingProgress
- (nullable NSArray<NSNumber *> *)loadingProgress {
    if (!DgScreenState.shared.opened) return nil;
    return [DgLibrary.shared trackProgress:DgScreenState.shared.opened.pid];
}

// [MAP] musicui/TracksPage.kt:271-389 drawHeader（返回标题区高度）
- (CGFloat)drawHeader:(CGRect)page title:(NSString *)title tracks:(nullable NSArray<DgTrack *> *)tracks {
    DgContext *ctx = _ui.ctx;
    DgScreenState *state = DgScreenState.shared;
    DgLibrary *lib = DgLibrary.shared;
    CGFloat x = page.origin.x;
    CGFloat y = page.origin.y;
    CGFloat headerH = 62.0f;

    // 返回（TracksPage.kt:279-285）
    if (state.hasBackPage || state.trail.count > 0) {
        CGRect bb = DgB(x, y + 2.0f, 28.0f, 28.0f);
        [ctx drawShape:bb style:DgShape([_ui hover:bb] ? DgCardHover : DgCard, 14.0f)];
        [_ui tri:-1 cx:bb.origin.x + 13.5f cy:bb.origin.y + 14.0f h:7.2f w:6.2f color:DgTextPrimary]; // 【-34 B-GLYPH】
        [_ui addHit:bb key:nil action:^{ [self.screen goBack]; }];
        x += 40.0f;
    }

    // 歌单封面（TracksPage.kt:288-294）；v1.7.5 用 CoverCache.playlistRounded（非 Large）
    // 【覆盖A11】实测：头部封面 88pt(px≈176)、圆角 18pt(px≈36)；源码 96 / 12
    DgPlaylist *p = state.opened;
    if (state.page == DgPagePLAYLIST && p != nil) {
        CGFloat ptA11 = 1.0f / _ui.scale; // 【A11/D-SCALE】pt 锚定换算；【-34 委托定值】头部封面 88→72pt
        CGRect cv = DgB(x, y, 96.0f * ptA11, 96.0f * ptA11); // R113：头部歌单封面 92→96pt 微调再大一点
        // 【-36 R3】封面 nil 按 stateForKey 三态占位；key 与 playlistRounded 内部构造一致（Data.m:752）
        UIImage *cvTex = [DgCovers.shared playlistRounded:p factor:0.1f];
        if (cvTex) [_ui drawCover:cv tex:cvTex radius:22.0f * ptA11];
        else DgDrawCoverPlaceholder(_ui, cv, 22.0f * ptA11, [DgCovers.shared stateForKey:[DgCovers playlistKey:p factor:0.1f]]);
        x = CGRectGetMaxX(cv) + 18.0f;
        headerH = 136.0f;
    }

    // 标题（TracksPage.kt:296-300）
    NSString *header;
    switch (state.page) {
        case DgPageSEARCH: header = DgI18nFormat(@"Search  \"%@\"", state.lastQuery ?: @""); break;
        case DgPageQUEUE:  header = DgI18nText(@"Now Playing"); break;
        default:            header = title; break;
    }
    CGFloat segW = 132.0f;
    CGFloat titleX = x;

    // 副标题（TracksPage.kt:304-312）
    NSString *sub;
    if (state.page == DgPageSEARCH && lib.searching) {
        sub = DgI18nText(@"Searching...");
    } else if (state.page == DgPageSEARCH && (tracks == nil || tracks.count == 0)) {
        if (lib.searchError.length > 0) sub = [DgI18nText(@"Search failed: ") stringByAppendingString:DgI18nMessage(lib.searchError)];
        else sub = DgI18nText(@"No results");
    } else if (state.page == DgPageQUEUE && (tracks == nil || tracks.count == 0)) {
        sub = DgI18nText(@"Nothing in the queue yet");
    } else if (tracks == nil || [self partiallyLoaded]) {
        NSArray<NSNumber *> *pr = [self loadingProgress];
        if (pr && pr.count > 1 && [pr[1] integerValue] > 0)
            sub = DgI18nFormat(@"Loaded %d of %d songs", (int)[pr[0] integerValue], (int)[pr[1] integerValue]);
        else sub = DgI18nText(@"Loading...");
    } else if (self.filterText.length > 0) {
        sub = DgI18nFormat(@"%d of %d songs", (int)[self shown:tracks].count, (int)tracks.count);
    } else {
        sub = DgI18nFormat(@"%d songs", (int)tracks.count);
    }
    // 【覆盖B15】头部 sub 实测 12pt；源码 11pt（TracksPage.kt:309）；字重沿用源码 Semibold
    [_ui text:sub x:x y:y + 34.0f size:12.0f / _ui.scale color:DgTextSecondary font:DgFontSemibold];

    // 加载进度条（TracksPage.kt:316-329）
    BOOL partial = tracks != nil && [self partiallyLoaded];
    if ((tracks == nil || partial) && state.page != DgPageSEARCH && state.page != DgPageQUEUE) {
        NSArray<NSNumber *> *pr = [self loadingProgress];
        long long key = state.opened ? state.opened.pid : 0LL;
        if (key != _loadKey) {
            _loadKey = key;
            _loadBar = DgSpringMake(160.0f, 24.0f, 0.0f);
        }
        BOOL hasTarget = NO;
        CGFloat target = 0.0f;
        if (pr && pr.count > 1 && [pr[1] integerValue] > 0) {
            target = MIN(1.0f, MAX(0.0f, (CGFloat)[pr[0] doubleValue] / (CGFloat)[pr[1] doubleValue]));
            hasTarget = YES;
        }
        CGFloat shownFraction = hasTarget ? DgSpringTick(&_loadBar, target) : 0.0f;
        CGFloat barX = partial ? x + [_ui width:DgI18nText(@"Play all") size:12.0f font:DgFontSemibold] + 44.0f + 14.0f : x;
        CGFloat barY = partial ? y + ((headerH > 100.0f) ? 64.0f : 52.0f) + 7.0f : y + 54.0f;
        [_ui progressBar:DgB(barX, barY, 180.0f, 4.0f) fraction:shownFraction hasFraction:hasTarget];
    }

    // 播放全部（TracksPage.kt:332-340）
    if (tracks != nil && tracks.count > 0 && state.page != DgPageQUEUE) {
        NSString *label = DgI18nText(@"Play all");
        CGRect pb = DgB(x, y + ((headerH > 100.0f) ? 64.0f : 52.0f) - 6.0f,
                        [_ui width:label size:12.0f font:DgFontSemibold] + 44.0f, 30.0f);
        // R27 J1：根因——按钮底色硬编码 DgRed（#FF375F，源码 Ui.kt:18 RED 常量），不是选中态/状态色/
        // 主题色：hover 分支只把 alpha 降到 0.85，色相始终是红。改为中性卡片底（默认 DgCard / 悬停 DgCardHover），
        // 与列表行悬停（:813）、筛选框（:645）同一套卡片口径；三角与文字仍是 DgTextPrimary，未动主题文件。
        // R123：播放全部小胶囊同步液态玻璃；文字用 cy 垂直居中，修复字号/偏移错位。
        if (DgGlassBackendEnabled) {
            DgGlassStyle playGlass = DgGlassDefault();
            playGlass.radius = 15.0f;
            [ctx drawGlass:pb style:playGlass material:1];
        } else {
            DgColor pill = [_ui hover:pb] ? DgCardHover : DgCard;
            [ctx drawShape:pb style:DgShape(pill, 15.0f)];
        }
        [_ui tri:1 cx:pb.origin.x + 17.0f cy:pb.origin.y + 15.0f h:11.0f w:9.13f color:DgTextPrimary]; // 【-34 B-GLYPH】
        [_ui text:label x:pb.origin.x + 30.0f cy:pb.origin.y + 15.0f size:12.0f color:DgTextPrimary font:DgFontSemibold];
        BOOL radio = [self fmRadio];
        BOOL shuffleStart = DgPlayer.shared.shuffle && !radio;
        [_ui addHit:pb key:nil action:^{
            NSInteger start = shuffleStart ? (NSInteger)arc4random_uniform((uint32_t)tracks.count) : 0;
            [DgPlayer.shared playQueue:tracks startIndex:start radio:radio];
        }];
        if (headerH < 100.0f) headerH = 92.0f;
    }

    // 【覆盖A16】右上胶囊组：列表/封面墙 seg（TracksPage.kt:343-359）、定位按钮（:362-372）、
    // 筛选框（:375-379）整组不再绘制、不再 addHit（入口收进设置页，功能保留）。
    // 功能方法保留：filterText/filterFocused/appendFilterText/clearFilterText/locateCurrent/
    // screen toggleCoverView；filterRect 仍按源码原公式计算（宿主键盘输入路由依赖），只是不画不命中。
    CGFloat segX = CGRectGetMaxX(page) - segW;
    CGFloat rightX = segX - 10.0f;
    if ([self currentInList]) {
        CGFloat lw = [_ui width:DgI18nText(@"Locate") size:11.0f font:DgFontMedium] + 34.0f;
        rightX -= lw + 10.0f;
    }
    if (tracks != nil && state.page != DgPageSEARCH) {
        CGFloat fw = MIN(190.0f, MAX(110.0f, rightX - titleX - 160.0f));
        // -37 J16/G6 推荐A（用户全量放行背书，下轮可否决回退）：聚焦时列表顶浮现输入框（光标/清除钮命中齐全）
        if (_filterFocused) {
            [self drawFilter:rightX y:y fw:fw];
        } else {
            _filterRect = DgB(rightX - fw, y + 4.0f, fw, 26.0f); // 未聚焦仅预留 rect（键盘路由依赖），不画不命中
        }
        rightX = _filterRect.origin.x - 10.0f;
    } else {
        _filterRect = CGRectZero;
    }
    // 【覆盖B15】头部标题实测 20pt（px ink≈40，scale=2）；源码 22pt（TracksPage.kt:300）；字重沿用源码 Display
    [_ui text:[_ui trim:header maxW:rightX - 14.0f - titleX size:20.0f / _ui.scale font:DgFontDisplay]
            x:titleX y:y + 4.0f size:20.0f / _ui.scale color:DgTextPrimary font:DgFontDisplay];

    // [MAP] TracksPage.kt:381-387 云盘备注分支：CloudDrives.note 无后端 → 恒不命中（差异点 D1）
    return headerH;
}

// [MAP] musicui/TracksPage.kt:391-414 drawFilter
- (void)drawFilter:(CGFloat)rightX y:(CGFloat)y fw:(CGFloat)fw {
    DgContext *ctx = _ui.ctx;
    _filterRect = DgB(rightX - fw, y + 4.0f, fw, 26.0f);
    [_ui card:_filterRect color:_filterFocused ? DgCardHover : DgCard radius:13.0f];
    if (_filterFocused) [ctx drawShape:_filterRect style:DgShapeBorder(DgColorTransparent, 13.0f, 1.0f, DgRed)];
    [ctx drawShape:DgB(_filterRect.origin.x + 10.0f, _filterRect.origin.y + 8.0f, 8.0f, 8.0f)
            style:DgShapeBorder(DgColorTransparent, 4.0f, 1.3f, DgTextSecondary)];
    [ctx drawShape:DgB(_filterRect.origin.x + 16.5f, _filterRect.origin.y + 15.0f, 4.0f, 1.5f)
            style:DgShape(DgTextSecondary, 0.75f)];
    NSString *caret = (_filterFocused && DgCaretVisible()) ? @"|" : @"";
    BOOL placeholder = self.filterText.length == 0 && !_filterFocused;
    NSString *shownText = placeholder ? DgI18nText(@"Filter this list...") : [self.filterText stringByAppendingString:caret];
    CGFloat maxW = _filterRect.size.width - 30.0f - (self.filterText.length > 0 ? 18.0f : 0.0f);
    // 【覆盖B15】筛选占位实测 14pt；源码占位/已输入同为 11pt（TracksPage.kt:403）；已输入文本维持源码 11pt
    CGFloat filterSize = placeholder ? 14.0f / _ui.scale : 11.0f;
    while (shownText.length > 1 && [_ui width:shownText size:filterSize] > maxW) shownText = [shownText substringFromIndex:1];
    [_ui text:shownText x:_filterRect.origin.x + 26.0f y:_filterRect.origin.y + 8.0f size:filterSize
       color:placeholder ? DgTextTertiary : DgTextPrimary];
    // 筛选框身份 key = @"tracks.filter"（MusicScreen.mouseClicked 的引用相等 → key 等价）
    [_ui addHit:_filterRect key:@"tracks.filter" action:^{
        self.filterFocused = YES;
        self.screen.sidebar.searchFocused = NO;
    }];
    if (self.filterText.length > 0) {
        CGRect xb = DgB(CGRectGetMaxX(_filterRect) - 22.0f, _filterRect.origin.y + 4.0f, 18.0f, 18.0f);
        if ([_ui hover:xb]) [ctx drawShape:xb style:DgShape(DgCardHover, 9.0f)];
        [_ui icon:@"×" cx:xb.origin.x + 9.0f cy:xb.origin.y + 9.0f size:11.0f color:DgTextSecondary];
        // TracksPage.kt:412 hits.add(0, …)：清除按钮优先于筛选框本身；桥接等价为插入数组首位
        DgHit *h = [DgHit dequeueHit];
        h.bounds = xb; h.key = nil; h.action = ^{ [self clearFilter]; };
        [_ui.hits insertObject:h atIndex:0];
    }
}

// [MAP] musicui/TracksPage.kt:419-425 thumbOf
- (CGRect)thumbOf:(CGRect)track total:(int)total rows:(int)rows {
    CGFloat h = MAX(28.0f, track.size.height * rows / (CGFloat)MAX(1, total));
    int maxScroll = MAX(1, total - rows);
    CGFloat pos = _sbDragging ? (CGFloat)_scroll : _listPos;
    CGFloat y = track.origin.y + (track.size.height - h) * MIN(1.0f, MAX(0.0f, pos / (CGFloat)maxScroll));
    return DgB(track.origin.x, y, track.size.width, h);
}

// [MAP] musicui/TracksPage.kt:431-450 drawScrollbar
- (void)drawScrollbar:(CGRect)track total:(int)total rows:(int)rows {
    _sbTrack = track;
    _sbTotal = total;
    if (total <= rows) { _sbTrack = CGRectZero; return; }
    BOOL hot = _sbDragging || DgContainsInt(DgExpand(track, 8.0f, 0.0f), _ui.mx, _ui.my);
    [_ui.ctx drawShape:track style:DgShape(DgC(1.0f, 1.0f, 1.0f, hot ? 0.10f : 0.05f), track.size.width / 2.0f)];
    CGRect th = [self thumbOf:track total:total rows:rows];
    CGRect thumb = hot ? DgB(th.origin.x - 1.5f, th.origin.y, th.size.width + 3.0f, th.size.height) : th;
    [_ui.ctx drawShape:thumb style:DgShape(_sbDragging ? DgRed : DgC(1.0f, 1.0f, 1.0f, hot ? 0.55f : 0.30f), thumb.size.width / 2.0f)];
    if (_sbDragging) {
        NSString *label = [NSString stringWithFormat:@"%d / %d", _scroll + 1, total];
        CGFloat lw = [_ui width:label size:11.0f font:DgFontSemibold] + 18.0f;
        CGRect lb = DgB(track.origin.x - lw - 10.0f, th.origin.y + th.size.height / 2.0f - 12.0f, lw, 24.0f);
        // 【玻璃替换点】TracksPage.kt:447 drawGlass(GLASS_SELECTION)：滚动条拖动提示标签
        [_ui.ctx drawGlass:lb style:DgGlassSelection material:2];
        [_ui text:label x:lb.origin.x + 9.0f y:lb.origin.y + 7.0f size:11.0f color:DgTextPrimary font:DgFontSemibold];
    }
}

// [MAP] musicui/TracksPage.kt:452-459 scrollbarTo
- (void)scrollbarTo:(int)y {
    CGRect track = _sbTrack;
    int rows = (int)_listRows;
    if (_sbTotal <= rows || track.size.height <= 0.0f) return;
    CGRect th = [self thumbOf:track total:_sbTotal rows:rows];
    CGFloat frac = ((y - _sbGrab) - track.origin.y) / MAX(1.0f, track.size.height - th.size.height);
    _scroll = (int)(MIN(1.0f, MAX(0.0f, frac)) * (_sbTotal - rows));
}

// [MAP] musicui/TracksPage.kt:462-469 scrollbarDown
- (BOOL)scrollbarDown:(int)mx my:(int)my {
    if (DgScreenState.shared.coverView || _sbTotal <= _listRows || _sbTrack.size.height <= 0.0f ||
        !DgContainsInt(DgExpand(_sbTrack, 8.0f, 0.0f), mx, my)) return NO;
    CGRect th = [self thumbOf:_sbTrack total:_sbTotal rows:(int)_listRows];
    _sbGrab = (my >= th.origin.y && my <= CGRectGetMaxY(th)) ? (CGFloat)(my - th.origin.y) : th.size.height / 2.0f;
    _sbDragging = YES;
    [self scrollbarTo:my];
    return YES;
}

// [MAP] musicui/TracksPage.kt:471 scrollbarDrag
- (void)scrollbarDrag:(int)y { [self scrollbarTo:y]; }

// [MAP] musicui/TracksPage.kt:473-475 scrollbarUp
- (void)scrollbarUp { _sbDragging = NO; }

// [MAP] musicui/TracksPage.kt:478-552 drawTrackList
- (void)drawTrackList:(CGRect)list all:(NSArray<DgTrack *> *)all tracks:(NSArray<NSDictionary *> *)tracks {
    CalenorPanelPerfScopeEnter(CalenorPanelPerfTagRowRender);
    DgContext *ctx = _ui.ctx;
    // 表头（481-485）
    [_ui text:@"#" x:list.origin.x + 12.0f y:list.origin.y size:10.0f color:DgTextTertiary font:DgFontSemibold];
    [_ui text:DgI18nText(@"TITLE") x:list.origin.x + 84.0f y:list.origin.y size:10.0f color:DgTextTertiary font:DgFontSemibold];
    CGFloat sbW = 16.0f;
    NSString *timeLabel = DgI18nText(@"TIME");
    [_ui text:timeLabel x:CGRectGetMaxX(list) - sbW - 12.0f - [_ui width:timeLabel size:10.0f font:DgFontSemibold]
            y:list.origin.y size:10.0f color:DgTextTertiary font:DgFontSemibold];
    [ctx drawShape:DgB(list.origin.x, list.origin.y + 16.0f, list.size.width - sbW, 1.0f) style:DgShape(DgSeparator, 0.0f)];
    CGRect body = DgB(list.origin.x, list.origin.y + 22.0f, list.size.width - sbW, list.size.height - 22.0f);

    // 【覆盖A11】实测行距 39pt(px≈78)；R27 T3/T4 行距 39→41pt：封面之间、歌名之间的间距同步微增（行距是两者的共同来源）。
    // 源码 rowH=44（TracksPage.kt:488）。行内几何/滚动/弹簧/时序公式随动。
    CGFloat rowH = 41.0f / _ui.scale; // 【A11/D-SCALE】pt 锚定；R27 行距口径与 listRowHeight 同源
    int rows = MAX(1, (int)((body.size.height - _ui.bottomInset) / rowH));
    int drawnRows = rows + (int)ceil(_ui.bottomInset / rowH) + 1;
    _listRows = rows;
    _listTotal = (int)tracks.count; // R25 修①：持久总行数，供滚动范围跨帧使用
    _scroll = (int)MIN(MAX(0, (int)tracks.count - rows), MAX(0, _scroll));
    if (_flingOn) { // 【-34 SCROLL】减速积分：pos += v*dt；v *= 0.998^dt；触边/低速结束→取整行吸附
        CGFloat dt = _ui.frameDt;
        CGFloat maxS = [self listMaxScrollRows];
        _listPos += _flingV * dt;
        _flingV *= powf(0.998f, dt);
        if (_listPos <= 0.0f || _listPos >= maxS) { _listPos = MIN(maxS, MAX(0.0f, _listPos)); _flingV = 0; }
        if (fabs(_flingV) < 0.0005f) { _flingOn = NO; _scroll = (int)round(_listPos); }
    } else if (_dragHold) {
        // 拖拽中 1:1 跟手，不走弹簧（_listPos 已由 dragByRows 写入）
    } else {
        _listPos = _sbDragging ? (CGFloat)_scroll : [_ui easeScroll:_listPos target:_scroll snapRows:rows * 3];
    }
    [self drawScrollbar:DgB(CGRectGetMaxX(list) - 9.0f, body.origin.y + 2.0f, 5.0f, rows * rowH - 8.0f)
                 total:(int)tracks.count rows:rows];
    CGFloat flash = MIN(1.0f, MAX(0.0f, 1.0f - (CGFloat)(DgNowMillis() - _flashAt) / 1400.0f));
    DgTrack *playing = DgPlayer.shared.current;
    int first = (int)floor(_listPos);
    CGFloat frac = _listPos - first;
    CGRect clipArea = DgB(body.origin.x - 4.0f, body.origin.y - 2.0f, body.size.width + 8.0f, body.size.height + 2.0f);
    [_ui beginClip:clipArea];
    NSInteger curRow = -1;
    if (playing) {
        NSString *pk = playing.key;
        if (_curRowCacheValid && _curRowKey && [_curRowKey isEqualToString:pk] &&
            _curRowCache >= 0 && _curRowCache < (NSInteger)tracks.count) {
            curRow = _curRowCache; // 播放键未变：复用上帧命中行，跳过整表线性扫描
        } else {
            curRow = [tracks indexOfObjectPassingTest:^BOOL(NSDictionary *p, NSUInteger i, BOOL *stop) {
                return [DgPairTrack(p).key isEqualToString:pk];
            }];
            _curRowKey = pk;
            _curRowCache = curRow;
            _curRowCacheValid = YES;
        }
    } else {
        _curRowCacheValid = NO;
    }
    if (curRow >= 0) {
        if (_selSnap) { _selPos.x = (CGFloat)curRow; _selPos.v = 0.0f; _selSnap = NO; }
        CGFloat gap = curRow - _selPos.x;
        if (fabs(gap) > SEL_MAX_SLIDE) {
            _selPos.x = curRow - (gap < 0 ? -SEL_ENTRY : SEL_ENTRY); // Math.signum(gap)
            _selPos.v = 0.0f;
        }
        CGFloat at = DgSpringTick(&_selPos, (CGFloat)curRow);
        CGFloat y = body.origin.y + (at - _listPos) * rowH;
        if (y > body.origin.y - rowH && y < CGRectGetMaxY(body)) {
            CGFloat press = DgSpringTick(&_selPress, 0.0f);
            // R90：列表行不再画歌手小字 → 选中块内容盒只包封面（36pt）+ 上下 2pt 内边距，
            // 并按本行边界 DgIntersect 硬裁，按压放大也绝不越出本行。
            CGFloat b1kBlock = DgPhoneLayoutScale();
            CGFloat coverSizeBlock = 36.0f * b1kBlock / _ui.scale;
            CGFloat pad = 2.0f / _ui.scale;
            CGFloat blockH = coverSizeBlock + 2.0f * pad;
            CGFloat blockY = y + (rowH - blockH) / 2.0f;
            blockY = MAX(y + 1.0f / _ui.scale, MIN(y + rowH - blockH - 1.0f / _ui.scale, blockY));
            CGRect block = DgB(body.origin.x, blockY, body.size.width, blockH);
            CGRect rowBound = DgB(body.origin.x, y + 1.0f / _ui.scale, body.size.width, rowH - 2.0f / _ui.scale);
            CGRect sel = DgIntersect(DgScaled(block, 1.0f + press * 0.02f), rowBound);
            [ctx drawGlass:sel style:DgGlassSelection material:2];
        }
    }
    for (int r = 0; r <= drawnRows; r++) {
        NSInteger vi = first + r;
        if (vi < 0) continue;
        if (vi >= (NSInteger)tracks.count) break;
        NSDictionary *pair = tracks[vi];
        NSInteger i = DgPairIndex(pair);
        DgTrack *t = DgPairTrack(pair);
        [_ui itemAnim:r block:^{
            CGRect row = DgB(body.origin.x, body.origin.y + (r - frac) * rowH, body.size.width, rowH - 4.0f);
            BOOL isCur = playing != nil && [playing.key isEqualToString:t.key];
            if (!isCur && [_ui hover:row]) [_ui card:row color:DgCardHover radius:10.0f];
            if (flash > 0.0f && [t.key isEqualToString:_flashId]) {
                [ctx drawShape:row style:DgShapeBorder(DgColorTransparent, 10.0f, 1.5f, DgColorA(DgRed, flash))];
            }
            if (isCur && DgPlayer.shared.state == DgStatePLAYING) {
                [_ui icon:@"♫" cx:row.origin.x + 18.0f cy:row.origin.y + 20.0f size:12.0f color:DgRed];
            } else {
                [_ui text:[NSString stringWithFormat:@"%ld", (long)i + 1] x:row.origin.x + 12.0f y:row.origin.y + 15.0f size:11.0f color:DgTextTertiary];
            }
            // 【P1-1】列表行内封面 36pt（R27 原 34pt 加大一点点）；圆角 6pt 不变；顶偏移 3pt 与选中块内容盒同口径
            CGFloat thumbX = DgIsPhone() ? 44.0f : 46.0f; // R21 A6：手机端序号→封面间距略收，给歌名留位
            CGFloat b1k = DgPhoneLayoutScale(); // B1：手机端行内封面/字号 ×1.05；列宽不变
            CGRect thumb = DgB(row.origin.x + thumbX, row.origin.y + 3.0f, 36.0f * b1k / _ui.scale, 36.0f * b1k / _ui.scale);
            // 【-36 R3】行内封面三态占位；key 与 trackRounded 内部构造一致（Data.m:746）
            UIImage *thumbTex = [DgCovers.shared trackRounded:t factor:0.15f];
            if (thumbTex) [_ui drawCover:thumb tex:thumbTex radius:6.0f / _ui.scale];
            else DgDrawCoverPlaceholder(_ui, thumb, 6.0f / _ui.scale, [DgCovers.shared stateForKey:[DgCovers trackKey:t factor:0.15f]]);
            CGFloat tx = CGRectGetMaxX(thumb) + (DgIsPhone() ? 16.0f : 12.0f); // R21 A6：手机端封面→歌名间距 12→16pt
            CGFloat durW = 44.0f;
            CGFloat avail = CGRectGetMaxX(row) - durW - 12.0f - tx;
            // R99：恢复歌手名（比之前小一档），歌名也收小到 15pt；两行都限制在 41pt 行高内：
            // 歌名 y+5.5 高约 17pt，歌手 y+22.5 高约 12pt，底边 < 37pt，不压选中块也不越界。
            NSString *artistText = [t.artists componentsJoinedByString:@" / "];
            artistText = DgCachedTrimTag(t, 1, artistText, avail, 10.5f * b1k / _ui.scale, DgFontRegular, _ui.mt);
            // R123：收藏/歌单行歌名往下 1pt，歌手略下移 0.5pt 与歌名贴合（整体仍在 41pt 行高内，不压选中块）。
            [_ui text:DgCachedTrimTag(t, 0, t.name, avail, 15.0f * b1k / _ui.scale, DgFontRegular, _ui.mt) x:tx y:row.origin.y + 6.5f size:15.0f * b1k / _ui.scale color:isCur ? DgRed : DgTextPrimary];
            if (artistText.length) {
                [_ui text:artistText x:tx y:row.origin.y + 23.0f size:10.5f * b1k / _ui.scale color:DgTextSecondary font:DgFontRegular];
            }
            NSString *d = DgFmtTime(t.durationMs);
            [_ui text:d x:CGRectGetMaxX(row) - 12.0f - [_ui width:d size:11.0f font:DgFontMedium] y:row.origin.y + 14.5f size:11.0f
                color:DgTextTertiary font:DgFontMedium];
            [_ui addHit:DgIntersect(row, clipArea) key:nil action:^{
                self->_selPress.v -= 6.0f;
                [self playFrom:all index:i];
            }];
        }];
    }
    [_ui endClip];
    CalenorPanelPerfScopeExit(CalenorPanelPerfTagRowRender);
}

// [MAP] musicui/TracksPage.kt:560-625 drawCoverflow（封面墙：保留源码偏移/缩放/边缘淡出/排序绘制/点击切换）
- (void)drawCoverflow:(CGRect)full all:(NSArray<DgTrack *> *)all shownList:(NSArray<NSDictionary *> *)shownList {
    CGRect area = DgB(full.origin.x, full.origin.y, full.size.width, full.size.height - _ui.bottomInset);
    NSMutableArray<DgTrack *> *tracks = [NSMutableArray array];
    for (NSDictionary *p in shownList) [tracks addObject:DgPairTrack(p)];
    if (tracks.count == 0) return;
    _cfTarget = (int)MIN(tracks.count - 1, MAX(0, _cfTarget));

    // [覆盖A5] 封面整体 ×0.72（TracksPage.kt:567 size=min(height*0.66,240)；blockH=size+66、偏移 0.62/0.30×size、缩放 0.15、edgeFade 等公式全部随 size 自动随动，公式结构不改；可见 ±6、两次排序、点击语义不动）
    CGFloat size = MIN(area.size.height * 0.66f, 240.0f) * 0.72f;
    CGFloat cx = area.origin.x + area.size.width / 2.0f;
    CGFloat blockH = size + 66.0f;
    CGFloat cy = area.origin.y + MAX(8.0f, (area.size.height - blockH) * 0.45f) + size / 2.0f;
    int first = MAX(0, _cfTarget - 6);
    int last = MIN((int)tracks.count - 1, _cfTarget + 6);

    NSMutableArray<DgCfItem *> *items = [NSMutableArray array];
    for (int i = first; i <= last; i++) {
        CGFloat d = i - _cfPos;
        CGFloat ad = fabs(d);
        CGFloat sign = d < 0 ? -1.0f : 1.0f;
        CGFloat offset = (ad < 1.0f) ? ad * size * 0.62f : size * 0.62f + (ad - 1.0f) * size * 0.30f;
        CGFloat scale = 1.0f - MIN(ad, 3.0f) * 0.15f;
        CGFloat s = size * scale;
        CGRect b = DgB(cx + sign * offset - s / 2.0f, cy - s / 2.0f, s, s);
        if (CGRectGetMaxX(b) > area.origin.x && b.origin.x < CGRectGetMaxX(area)) {
            DgCfItem *it = [DgCfItem new]; it->i = i; it->d = d; it->b = b; [items addObject:it];
        }
    }

    CGFloat fadeW = area.size.width * 0.22f;
    CGRect clip = DgB(area.origin.x, area.origin.y - 12.0f, area.size.width, area.size.height + 12.0f);
    [_ui beginClip:clip];
    // 远的先画：按 |d| 降序
    NSArray *backToFront = [items sortedArrayUsingComparator:^NSComparisonResult(DgCfItem *a, DgCfItem *b) {
        CGFloat da = fabs(a->d), db = fabs(b->d);
        return da > db ? NSOrderedAscending : (da < db ? NSOrderedDescending : NSOrderedSame);
    }];
    for (DgCfItem *item in backToFront) {
        CGFloat ad = fabs(item->d);
        CGFloat mid = item->b.origin.x + item->b.size.width / 2.0f;
        CGFloat e = MIN(1.0f, MAX(0.0f, MIN(mid - area.origin.x, CGRectGetMaxX(area) - mid) / fadeW));
        CGFloat fade = e * e * (3.0f - 2.0f * e);
        CGFloat a = MIN(1.0f - MIN(ad, 4.0f) * 0.2f, 1.0f) * fade;
        if (ad > 4.0f) a = 0.15f * fade; // coerceAtLeast(0.15f)
        if (a < 0.01f) continue;
        [_ui.ctx pushOpacity:a];
        // v1.7.5：封面墙一律 trackRounded（无 ad<2.5 用 Large 的分支）
        // 【-36 R3】Coverflow 封面三态占位；key 与 trackRounded 内部构造一致（Data.m:746）
        DgTrack *cfTrack = tracks[item->i];
        UIImage *cfTex = [DgCovers.shared trackRounded:cfTrack factor:0.08f];
        if (cfTex) [_ui drawCover:item->b tex:cfTex radius:12.0f];
        else DgDrawCoverPlaceholder(_ui, item->b, 12.0f, [DgCovers.shared stateForKey:[DgCovers trackKey:cfTrack factor:0.08f]]);
        if (ad > 0.5f) [_ui card:item->b color:DgC(0.0f, 0.0f, 0.0f, MIN(0.45f, ad * 0.18f)) radius:2.0f];
        [_ui.ctx popOpacity];
    }
    [_ui endClip];
    // 近的响应点击：按 |d| 升序
    NSArray *frontToBack = [items sortedArrayUsingComparator:^NSComparisonResult(DgCfItem *a, DgCfItem *b) {
        CGFloat da = fabs(a->d), db = fabs(b->d);
        return da < db ? NSOrderedAscending : (da > db ? NSOrderedDescending : NSOrderedSame);
    }];
    for (DgCfItem *item in frontToBack) {
        CGFloat mid = item->b.origin.x + item->b.size.width / 2.0f;
        CGFloat e = MIN(1.0f, MAX(0.0f, MIN(mid - area.origin.x, CGRectGetMaxX(area) - mid) / fadeW));
        CGFloat fade = e * e * (3.0f - 2.0f * e);
        if (fade < 0.2f) continue;
        int i = item->i;
        [_ui addHit:DgIntersect(item->b, clip) key:nil action:^{
            if (i == self->_cfTarget) [self playFrom:all index:DgPairIndex(shownList[i])];
            else self->_cfTarget = i;
        }];
    }

    DgTrack *t = tracks[_cfTarget];
    BOOL isCur = DgPlayer.shared.current != nil && [DgPlayer.shared.current.key isEqualToString:t.key];
    CGFloat ty = cy + size / 2.0f + 14.0f;
    NSString *name = [_ui trim:t.name maxW:area.size.width - 40.0f size:16.0f font:DgFontSemibold];
    [_ui text:name x:cx - [_ui width:name size:16.0f font:DgFontSemibold] / 2.0f y:ty size:16.0f color:isCur ? DgRed : DgTextPrimary font:DgFontSemibold];
    NSString *artist = [_ui trim:[t.artists componentsJoinedByString:@" / "] maxW:area.size.width - 40.0f size:12.0f];
    [_ui text:artist x:cx - [_ui width:artist size:12.0f] / 2.0f y:ty + 21.0f size:12.0f color:DgTextSecondary];
    NSString *idx = [NSString stringWithFormat:@"%d / %lu", _cfTarget + 1, (unsigned long)tracks.count];
    [_ui text:idx x:cx - [_ui width:idx size:11.0f] / 2.0f y:ty + 38.0f size:11.0f color:DgTextTertiary];
}

// ---------------------------------------------------------------- 键盘（iOS 无硬件键盘：函数实现保留、运行不可达；差异点 D2）
// [MAP] musicui/TracksPage.kt:627-646 filterKeyTyped
- (BOOL)filterKeyTyped:(unichar)ch keyCode:(int)keyCode {
    if (!_filterFocused) return NO;
    BOOL ctrlDown = NO; // 差异点 D2：ctrl 状态无平台桥接，Ctrl+V/Ctrl+A 分支不可达
    // Keys.kt:9/12/14/30/47/156；剪贴板在本分区无桥接
    if (keyCode == 1) { [self clearFilter]; }
    else if (keyCode == 28 || keyCode == 156) { _filterFocused = NO; }
    else if (keyCode == 14) { if (self.filterText.length > 0) self.filterText = [self.filterText substringToIndex:self.filterText.length - 1]; }
    else if (ctrlDown && keyCode == 47) { /* Ctrl+V 粘贴：无剪贴板桥接，不可达 */ }
    else if (ctrlDown && keyCode == 30) { self.filterText = @""; }
    else if (ch != 0xA7 && ch >= ' ' && ch != 0x7F) {
        self.filterText = [[self.filterText stringByAppendingString:[NSString stringWithCharacters:&ch length:1]] substringToIndex:MIN(60, self.filterText.length + 1)];
    }
    [self resetScroll];
    [self resetCoverflow];
    return YES;
}

// [MAP] musicui/TracksPage.kt:649-665 shortcutBefore
- (BOOL)shortcutBefore:(int)keyCode {
    if (![self tracksPage]) return NO;
    BOOL listView = !DgScreenState.shared.coverView;
    BOOL ctrlDown = NO; // 差异点 D2：iOS 无硬件键盘/ctrl 状态桥接，源码 ctrlDown 恒取 NO
    DgScreenState *st = DgScreenState.shared;
    if (st.page != DgPageSEARCH && ctrlDown && keyCode == 33) { _filterFocused = YES; return YES; } // Ctrl+F 筛选
    if (keyCode == 38) { [self locateCurrent]; return YES; }           // Keys.L
    if (listView && keyCode == 199) { _scroll = 0; return YES; }       // HOME
    if (listView && keyCode == 207) { _scroll = INT_MAX / 2; return YES; } // END
    if (listView && keyCode == 201) { _scroll -= (int)_listRows; return YES; } // PRIOR (PgUp)
    if (listView && keyCode == 209) { _scroll += (int)_listRows; return YES; }  // NEXT (PgDn)
    return NO;
}

// [MAP] musicui/TracksPage.kt:668-683 coverflowKey
- (BOOL)coverflowKey:(int)keyCode {
    if (![self tracksPage] || !DgScreenState.shared.coverView) return NO;
    if (keyCode == 205) { _cfTarget++; return YES; }                    // RIGHT
    if (keyCode == 203) { _cfTarget--; return YES; }                    // LEFT
    if (keyCode == 28 || keyCode == 156) {                             // RETURN / NUMPADENTER
        NSArray *cur = self.currentTracks;
        if (cur[1] != [NSNull null]) {
            NSArray<NSDictionary *> *list = [self shown:cur[1]];
            if (_cfTarget >= 0 && _cfTarget < (int)list.count) [self playFrom:cur[1] index:DgPairIndex(list[_cfTarget])];
        }
        return YES;
    }
    return NO;
}

// [MAP] musicui/TracksPage.kt:132-134 筛选输入桥接（上限 60，对应 filterKeyTyped 可达路径）
- (void)appendFilterText:(NSString *)text {
    self.filterText = [[self.filterText stringByAppendingString:text] substringToIndex:MIN(60, self.filterText.length + text.length)];
    [self resetScroll];
    [self resetCoverflow];
}

- (void)backspaceFilter {
    if (self.filterText.length > 0) self.filterText = [self.filterText substringToIndex:self.filterText.length - 1];
    [self resetScroll];
    [self resetCoverflow];
}

- (void)clearFilterText {
    self.filterText = @"";
    [self resetScroll];
    [self resetCoverflow];
}

@end

@implementation DgCfItem @end

// ================================================================= GridPage（musicui/GridPage.kt）
@interface DgGrid () {
// -37 J13 统计（自检 home_rows_real_vs_fit）
    CGFloat _target;
    CGFloat _pos;
    CGFloat _maxScroll;
}
@property (nonatomic) NSInteger gridRealRows, gridFitRows, gridCols; @property (nonatomic) CGFloat gridCoverW; @property (nonatomic) BOOL gridNoFill; // -37 J13
// -42 R13：网格自检回声几何 + animating 保活（E2）；pos/target 供内容签名
@property (nonatomic) CGFloat gridAreaWPt, gridGapPt, gridMinCPt, gridMaxCPt; @property (nonatomic) BOOL gridClamped;
- (BOOL)animating;
- (CGFloat)gridPos; - (CGFloat)gridTarget;
@property (nonatomic, weak) DgScreen *screen;
@property (nonatomic, weak) DgUi *ui;
@end

@implementation DgGrid

- (instancetype)initWithScreen:(DgScreen *)screen {
    self = [super init];
    if (self) { _screen = screen; _ui = screen.ui; _target = 0; _pos = 0; _maxScroll = 0; }
    return self;
}

// [MAP] musicui/GridPage.kt:26-28 tick
- (void)tick { _pos = [_ui approach:_pos target:_target timeMs:70.0f]; }
// -42 R13 E2：网格收尾未并入弹簧计数；暴露 animating 供 Screen active 判据与内容签名保活
- (BOOL)animating { return fabs(_pos - _target) > 0.002f; }
- (CGFloat)gridPos { return _pos; }
- (CGFloat)gridTarget { return _target; }

// [MAP] musicui/GridPage.kt:30-33 resetScroll
- (void)resetScroll { _target = 0; _pos = 0; }

// [MAP] musicui/GridPage.kt:35-37 scroll
- (void)scroll:(int)wheel {
    _target = MIN(_maxScroll, MAX(0.0f, _target + (wheel > 0 ? -120.0f : 120.0f)));
}
// -43 R14：触控 1:1 位移（逻辑单位）；_target/_pos 跟随手指，收尾仍走 tick approach
- (void)dragOffset:(CGFloat)dy {
    _target = MIN(_maxScroll, MAX(0.0f, _target - dy));
    _pos = MIN(_maxScroll, MAX(0.0f, _pos - dy));
}
- (CGFloat)gridMaxScroll { return _maxScroll; }
- (void)setGridOffsetY:(CGFloat)y {
    _target = MIN(_maxScroll, MAX(0.0f, y));
    _pos = MIN(_maxScroll, MAX(0.0f, y));
}

// [MAP] musicui/GridPage.kt:39-47 draw
- (void)draw:(CGRect)page title:(NSString *)title sub:(NSString *)sub items:(NSArray<DgPlaylist *> *)items loading:(BOOL)loading {
    [_ui headerAnim:^{
        // 【覆盖B15】Grid 头部标题 20pt、sub 12pt；源码 22 / 11（GridPage.kt:41-42）
        CGFloat b1k = DgPhoneLayoutScale(); // B1：手机端标题字号 ×1.05；封面列数不变
        [_ui text:title x:page.origin.x y:page.origin.y size:20.0f * b1k / _ui.scale color:DgTextPrimary font:DgFontDisplay];
        [_ui text:loading ? DgI18nText(@"Loading...") : sub x:page.origin.x y:page.origin.y + 30.0f size:12.0f * b1k / _ui.scale
             color:DgTextSecondary font:DgFontSemibold];
        if (loading) [_ui progressBar:DgB(page.origin.x, page.origin.y + 48.0f, 200.0f, 3.0f) fraction:0.0f hasFraction:NO];
    }];
    // F3/B11：手机端网格标题区再上移一档（46→40pt）；iPad 不变。
    CGFloat gridTop = DgIsPhone() ? 40.0f : 54.0f;
    self.area = DgB(page.origin.x, page.origin.y + gridTop, page.size.width, CGRectGetMaxY(page) - (page.origin.y + gridTop));
    // 【覆盖A26】首页墙不再用固定名义边长；n 与 c 按 area.width（已含上游侧栏/padding 扣除）联合求解，见 drawGrid
    [self drawGrid:self.area items:items albumWall:NO];
}

// [MAP] musicui/GridPage.kt:50-53 drawItems（歌手页专辑复用；A21/A26 未 relay 该路径档位，沿用 -34 委托定值 96 逻辑单位）
- (void)drawItems:(CGRect)area items:(NSArray<DgPlaylist *> *)items {
    self.area = area;
    [self drawGrid:area items:items albumWall:YES];
}

// [MAP] musicui/GridPage.kt:55-99 drawGrid
- (void)drawGrid:(CGRect)area items:(NSArray<DgPlaylist *> *)items albumWall:(BOOL)albumWall {
    CGFloat gap = 16.0f; // R99：间距 20→16，歌单封面整体微调大一点（列数变化尽量小）
    int cols;
    CGFloat coverW;
    CGFloat xOff = 0.0f;
    if (albumWall) {
        // 歌手专辑墙：A26 未 relay，保留 -34 委托定值 96 逻辑单位
        cols = MAX(2, (int)((area.size.width + gap) / (96.0f + gap)));
        coverW = (area.size.width - gap * (cols - 1)) / cols;
    } else {
        // R51：封面网格按“从左到右填满整行、放不下再换行”自适应列数（不再固定最多 6 列 / 右缘留白）。
        // 基础列数 n = floor((W+gap)/(minC+gap))，保证每格 ≥ minC 且整行铺满 area.width；
        // 若单格超过 maxC 则继续加列，直到单格落入 [minC,maxC]（极端宽屏也铺满，不靠裁 maxC 留右白）。
        CGFloat minC = 124.0f / _ui.scale; // R110：歌单网格封面整体调大（收藏/账号/推荐共用）
        CGFloat maxC = 188.0f / _ui.scale;
        int nStart = MAX(2, (int)floor((area.size.width + gap) / (minC + gap)));
        cols = nStart;
        coverW = (area.size.width - gap * (cols - 1)) / cols;
        while (coverW > maxC && cols < 12) {
            cols++;
            coverW = (area.size.width - gap * (cols - 1)) / cols;
        }
        // 行数填满内容区：在不破坏横向铺满、且单格不超过 maxC 的前提下，优先选能撑满高度的列数。
        BOOL filled = NO;
        for (int n = cols; n >= 2; n--) {
            CGFloat c = (area.size.width - gap * (n - 1)) / n;
            if (c < minC || c > maxC) continue;
            NSInteger rr = (items.count + n - 1) / n;
            if (rr * (c + 46.0f) >= area.size.height) { cols = n; coverW = c; filled = YES; break; }
        }
        if (!filled) {
            // 条目少/高度大：保持“从第一列铺到最右”的列数；末行不足项数时自然收尾，不推右留左白。
            coverW = (area.size.width - gap * (cols - 1)) / cols;
        }
        self.gridNoFill = !filled;
        xOff = 0.0f;
        self.gridClamped = NO;
        self.gridAreaWPt = area.size.width * _ui.scale;
        self.gridGapPt = gap * _ui.scale;
        self.gridMinCPt = minC * _ui.scale;
        self.gridMaxCPt = maxC * _ui.scale;
    }
    // B7 整改：账号歌单 / 收藏歌单与正常榜单/推荐封面同尺寸档位（[110,164]pt、同列宽求解），
    // 横排填满一行后换行向下排（不再单列单行挤成一排、排不下被裁到屏外看不到）。
    // 上方非 albumWall 分支已按面积求解 cols/coverW 并做换行，这里不再覆盖列数与封面尺寸。
    CGFloat rowH = coverW + 46.0f;
    NSInteger realRows = (items.count + cols - 1) / cols;
    // 【覆盖A21】行数填满内容区：rows=ceil(内容区高/rowH) 垂直填到内容区上缘；末行不足项数照画、超出由 clip 裁剪；
    // 滚动范围仍按真实内容行计算，不产生空白滚动；间距仍源码公式
    NSInteger fitRows = (NSInteger)ceil(area.size.height / rowH);
    NSInteger totalRows = MAX(realRows, fitRows);
    self.gridRealRows = realRows; self.gridFitRows = fitRows; self.gridCols = cols; self.gridCoverW = coverW; // -37 J13 自检
    _maxScroll = MAX(0.0f, realRows * rowH + _ui.bottomInset - area.size.height);
    _target = MIN(_maxScroll, MAX(0.0f, _target));
    _pos = MAX(0.0f, _pos); // -42 R13 B-R2：_maxScroll 收缩时不追钳 _pos（位置由趋近自然跟随新上界），避免当帧回跳

    CGRect clip = DgB(area.origin.x - 6.0f, area.origin.y - 6.0f, area.size.width + 12.0f, area.size.height + 6.0f);
    [_ui beginClip:clip];
    int firstRow = MAX(0, (int)(_pos / rowH));
    int lastRow = MIN((int)totalRows - 1, (int)((_pos + area.size.height) / rowH) + 1);
    DgPage gridFromPage = DgScreenState.shared.page; // R32：页状态循环外取一次，避免每可见 cell 重复读 + 装箱
    for (int r = firstRow; r <= lastRow; r++) {
        for (int c = 0; c < cols; c++) {
            NSInteger i = r * cols + c;
            if (i >= (NSInteger)items.count) break;
            DgPlaylist *p = items[i];
            CGFloat x = area.origin.x + xOff + c * (coverW + gap);
            CGFloat y = area.origin.y + r * rowH - _pos;
            [_ui itemAnim:(r - firstRow) * cols + c block:^{
                CGRect cover = DgB(x, y, coverW, coverW);
                CGRect cell = DgB(x, y, coverW, rowH - 6.0f);
                BOOL hov = [_ui hover:cell] && DgContainsInt(clip, _ui.mx, _ui.my);
                if (hov) {
                    [_ui.ctx drawShape:DgB(x - 5.0f, y - 5.0f, coverW + 10.0f, rowH + 2.0f) style:DgShape(DgCardHover, 14.0f)];
                }
                // v1.7.5：CoverCache.playlistRounded（非 Large）
                // 【-36 R3】Grid 封面三态占位；key 与 playlistRounded 内部构造一致（Data.m:752）
                CalenorPanelPerfScopeEnter(CalenorPanelPerfTagGridCoverFetch);
                UIImage *gridTex = [DgCovers.shared playlistRounded:p factor:0.08f];
                CalenorPanelPerfScopeExit(CalenorPanelPerfTagGridCoverFetch);
                if (gridTex) {
                    CalenorPanelPerfScopeEnter(CalenorPanelPerfTagGridCoverDraw);
                    [_ui drawCover:cover tex:gridTex radius:12.0f];
                    CalenorPanelPerfScopeExit(CalenorPanelPerfTagGridCoverDraw);
                } else {
                    CalenorPanelPerfScopeEnter(CalenorPanelPerfTagGridPlaceholder);
                    DgDrawCoverPlaceholder(_ui, cover, 12.0f, [DgCovers.shared stateForKey:[DgCovers playlistKey:p factor:0.08f]]);
                    CalenorPanelPerfScopeExit(CalenorPanelPerfTagGridPlaceholder);
                }
                if (hov) {
                    CGRect pb = DgB(CGRectGetMaxX(cover) - 40.0f, CGRectGetMaxY(cover) - 40.0f, 30.0f, 30.0f);
                    [_ui.ctx drawShape:pb style:DgShape(DgRed, 15.0f)];
                    [_ui tri:1 cx:pb.origin.x + 16.0f cy:pb.origin.y + 15.0f h:12.0f w:9.96f color:DgTextPrimary]; // 【-34 B-GLYPH】
                }
                CalenorPanelPerfScopeEnter(CalenorPanelPerfTagGridTextWrap);
                NSArray<NSString *> *lines = DgCachedWrap2Tag(p, 0, p.name, coverW - 4.0f, 12.0f, DgFontMedium, _ui.mt);
                CalenorPanelPerfScopeExit(CalenorPanelPerfTagGridTextWrap);
                NSUInteger lineCount = lines.count;
                for (NSUInteger li = 0; li < lineCount; li++) {
                    [_ui text:lines[li] x:x + 2.0f y:CGRectGetMaxY(cover) + 8.0f + li * 15.0f size:12.0f color:DgTextPrimary font:DgFontMedium];
                }
                [_ui addHit:DgIntersect(cell, area) key:nil action:^{ [self.screen openPlaylist:p from:@(gridFromPage)]; }];
            }];
        }
    }
    [_ui endClip];
}

@end

// ================================================================= ArtistPage（musicui/ArtistPage.kt）
@interface DgArtistPage () {
    int _tab;
    NSString *_shownKey;
    DgSpring _tabPill;
    BOOL _pillSnap;
    DgColor _accent;
    NSString *_accentKey;
    DgColor _accentTarget;
    CGFloat _aboutTarget;
    CGFloat _aboutPos;
    CGFloat _aboutMax;
    NSString *_wrapKey;
    NSArray<NSString *> *_wrapped;
    DgSpring _tabFade;
    NSNumber *_fromTab;
}
@property (nonatomic, weak) DgScreen *screen;
@property (nonatomic, weak) DgUi *ui;
@end

@implementation DgArtistPage

- (instancetype)initWithScreen:(DgScreen *)screen {
    self = [super init];
    if (self) {
        _screen = screen; _ui = screen.ui;
        _tab = 0; _shownKey = @"";
        _tabPill = DgSpringMake(300.0f, 23.0f, 0.0f);
        _pillSnap = YES;
        _accent = DgC(0.92f, 0.92f, 0.96f, 1.0f); // ArtistPage.kt:440 NEUTRAL_ACCENT
        _accentKey = @"";
        _accentTarget = _accent;
        _aboutTarget = 0; _aboutPos = 0; _aboutMax = 0;
        _wrapKey = @""; _wrapped = @[];
        _tabFade = DgSpringMake(210.0f, 24.0f, 1.0f);
        _fromTab = nil;
    }
    return self;
}

// [MAP] musicui/ArtistPage.kt:59-63 tick
- (void)tick {
    _aboutPos = [_ui approach:_aboutPos target:_aboutTarget timeMs:70.0f];
    CGFloat k = MIN(1.0f, MAX(0.0f, 1.0f - expf(-_ui.frameDt / 160.0f)));
    _accent = DgMix(_accent, _accentTarget, k);
}

// [MAP] musicui/ArtistPage.kt:65-67 scroll
- (void)scroll:(int)wheel {
    _aboutTarget = MIN(_aboutMax, MAX(0.0f, _aboutTarget + (wheel > 0 ? -60.0f : 60.0f)));
}
// -43 R14：触控 1:1 位移 + 自检回声
- (void)dragOffset:(CGFloat)dy {
    _aboutTarget = MIN(_aboutMax, MAX(0.0f, _aboutTarget - dy));
    _aboutPos = MIN(_aboutMax, MAX(0.0f, _aboutPos - dy));
}
- (CGFloat)aboutMaxScroll { return _aboutMax; }
- (void)setAboutOffsetY:(CGFloat)y {
    _aboutTarget = MIN(_aboutMax, MAX(0.0f, y));
    _aboutPos = MIN(_aboutMax, MAX(0.0f, y));
}
- (CGFloat)aboutPos { return _aboutPos; }

// [MAP] musicui/ArtistPage.kt:69-124 draw
- (void)draw:(CGRect)body {
    self.area = CGRectZero;
    DgArtistRef *ref = DgScreenState.shared.artist;
    if (!ref) return;
    NSString *key = [NSString stringWithFormat:@"%@|%@", ref.aid, ref.name];
    if (![key isEqualToString:_shownKey]) {
        _shownKey = key;
        [self selectTab:0 animate:NO];
        _pillSnap = YES;
    }
    // 歌曲里没带歌手 ID：先按名字找（nil=还在找，""=没找到）
    NSString *artistId = ref.aid.length > 0 ? ref.aid : [DgLibrary.shared artistIdFor:ref.name];
    if (artistId && artistId.length > 0) [DgLibrary.shared loadArtist:artistId];
    DgArtist *info = (artistId && artistId.length > 0) ? [DgLibrary.shared artist:artistId] : nil;
    BOOL failed = [artistId isEqualToString:@""] || (artistId && info == nil && [DgLibrary.shared artistFailed:artistId]);
    [self updateAccent:info];

    BOOL compact = body.size.height < 600.0f;
    CGFloat heroH = compact ? 150.0f : 204.0f;
    CGRect hero = DgB(body.origin.x, body.origin.y, body.size.width, heroH);
    [_ui headerAnim:^{ [self drawHero:hero compact:compact ref:ref artistId:artistId info:info failed:failed]; }];

    NSArray<DgPlaylist *> *albums = info ? [DgLibrary.shared artistAlbums:info.aid] : nil;
    CGFloat dockY = CGRectGetMaxY(hero) + 14.0f;
    [_ui headerAnim:^{ [self drawDock:body y:dockY info:info albums:albums]; }];

    CGRect panel = DgB(body.origin.x, dockY + 44.0f, body.size.width, CGRectGetMaxY(body) - (dockY + 44.0f));
    if (!info || panel.size.height < 40.0f) return;
    [_ui itemAnim:0 block:^{
        [_ui.ctx drawShape:panel style:DgShapeBorder(DgC(1.0f, 1.0f, 1.0f, 0.028f), 22.0f, 1.0f, DgC(1.0f, 1.0f, 1.0f, 0.06f))];
    }];
    CGRect inner = DgB(panel.origin.x + 12.0f, panel.origin.y + 14.0f, panel.size.width - 24.0f, panel.size.height - 14.0f);

    CGFloat t = DgSpringTick(&_tabFade, 1.0f);
    NSNumber *from = _fromTab;
    if (from == nil || t >= 0.999f) {
        _fromTab = nil;
        [self drawTab:_tab info:info albums:albums inner:inner];
        return;
    }
    CGFloat dir = _tab > [from intValue] ? 1.0f : -1.0f;
    CGFloat out = MIN(1.0f, MAX(0.0f, 1.0f - t * 1.6f));
    if (out > 0.01f) {
        NSUInteger keep = _ui.hits.count;
        int fromTab = [from intValue];
        [_ui shiftedDx:-dir * 40.0f * MIN(t, 1.0f) dy:0.0f alpha:out block:^{ [self drawTab:fromTab info:info albums:albums inner:inner]; }];
        while (_ui.hits.count > keep) [_ui.hits removeLastObject];
        self.screen.tracks.area = CGRectZero;
        self.screen.grid.area = CGRectZero;
        self.area = CGRectZero;
    }
    [_ui shiftedDx:dir * 40.0f * (1.0f - t) dy:0.0f alpha:MIN(t, 1.0f) block:^{ [self drawTab:_tab info:info albums:albums inner:inner]; }];
}

// [MAP] musicui/ArtistPage.kt:126-136 drawTab
- (void)drawTab:(int)which info:(DgArtist *)info albums:(nullable NSArray<DgPlaylist *> *)albums inner:(CGRect)inner {
    switch (which) {
        case 0:
            if (info.hotSongs.count == 0) [self note:inner text:DgI18nText(@"No results")];
            else [self.screen.tracks drawList:inner all:info.hotSongs];
            break;
        case 1:
            if (!albums) [self note:inner text:DgI18nText(@"Loading...")];
            else if (albums.count == 0) [self note:inner text:DgI18nText(@"No albums")];
            else [self.screen.grid drawItems:DgB(inner.origin.x + 6.0f, inner.origin.y + 6.0f, inner.size.width - 12.0f, inner.size.height - 6.0f) items:albums];
            break;
        default:
            [self drawAbout:inner text:(info.brief ?: @"")];
            break;
    }
}

// [MAP] musicui/ArtistPage.kt:142-156 selectTab
- (void)selectTab:(int)i animate:(BOOL)animate {
    if (i == _tab) return;
    if (animate) {
        _fromTab = [NSNumber numberWithInt:_tab];
        _tabFade.x = 0.0f;
        _tabFade.v = 0.0f;
    } else {
        _fromTab = nil;
    }
    _tab = i;
    [self.screen.tracks resetScroll];
    [self.screen.grid resetScroll];
    _aboutTarget = 0.0f;
    _aboutPos = 0.0f;
}

// [MAP] musicui/ArtistPage.kt:158-160 note
- (void)note:(CGRect)area text:(NSString *)text {
    [_ui itemAnim:0 block:^{ [_ui text:text x:area.origin.x + 12.0f y:area.origin.y + 8.0f size:12.0f color:DgTextTertiary]; }];
}

// [MAP] musicui/ArtistPage.kt:164-171 updateAccent
- (void)updateAccent:(nullable DgArtist *)info {
    NSString *k = info ? [@"a:" stringByAppendingString:info.aid] : @""; // 源码 "a:${source.key}:${id}"，单音源省略 source.key
    if ([k isEqualToString:_accentKey]) return;
    if (k.length == 0) return;
    UIImage *img = info ? [DgCovers.shared get:info.aid url:(info.picUrl ?: @"")] : nil; // CoverCache.image(k) 桥接
    if (!img) return; // 头像还没下好：下好了再算
    _accentKey = k;
    _accentTarget = DgAccentOfImage(img);
}

// [MAP] musicui/ArtistPage.kt:210-297 drawHero
- (void)drawHero:(CGRect)hero compact:(BOOL)compact ref:(DgArtistRef *)ref artistId:(nullable NSString *)artistId info:(nullable DgArtist *)info failed:(BOOL)failed {
    DgContext *ctx = _ui.ctx;
    DgColor a = _accent;
    // 【玻璃替换点】ArtistPage.kt:214 drawGlass(HERO_GLASS)：歌手大卡片
    DgGlassStyle heroGlass = DgGlassSidebar; // ArtistPage.kt:442-443 HERO_GLASS
    heroGlass.radius = 26.0f;
    heroGlass.frost = 0.7f;
    heroGlass.shadow = DgShadowMake(DgC(0.0f, 0.0f, 0.0f, 0.16f), 22.0f, 0.0f, -5.0f);
    [ctx drawGlass:hero style:heroGlass];

    // 返回（217-220）
    CGRect bb = DgB(hero.origin.x + 14.0f, hero.origin.y + 14.0f, 28.0f, 28.0f);
    [ctx drawShape:bb style:DgShape([_ui hover:bb] ? DgCardHover : DgC(1.0f, 1.0f, 1.0f, 0.07f), 14.0f)];
    [_ui tri:-1 cx:bb.origin.x + 13.5f cy:bb.origin.y + 14.0f h:7.2f w:6.2f color:DgTextPrimary]; // 【-34 B-GLYPH】
    [_ui addHit:bb key:nil action:^{ [self.screen goBack]; }];

    // 头像：后面一团主题色的光，外面一圈细边（223-229）
    CGFloat size = hero.size.height - (compact ? 36.0f : 48.0f);
    CGRect av = DgB(hero.origin.x + 56.0f, hero.origin.y + (hero.size.height - size) / 2.0f, size, size);
    DgShapeStyle halo = DgShape(DgColorTransparent, size / 2.0f);
    halo.shadow = DgShadowMake(DgColorA(a, 0.55f), size * 0.45f, 0.0f, 0.0f);
    [ctx drawShape:DgExpand(av, -size * 0.12f, -size * 0.12f) style:halo];
    // -37 J10：歌手头像恢复源码 ArtistPage.kt:227 的 0.5 烤圆（master 本地派生）
    UIImage *tex = (info && info.picUrl.length > 0) ? [DgCovers.shared roundedIdentity:info.aid url:info.picUrl factor:0.5f] : nil;
    NSString *avatarKey = info ? [DgCovers roundedKey:info.aid factor:0.5f] : @"";
    if (tex) [_ui drawCover:av tex:tex radius:size / 2.0f];
    else DgDrawCoverPlaceholder(_ui, av, size / 2.0f, [DgCovers.shared stateForKey:avatarKey]);
    [ctx drawShape:av style:DgShapeBorder(DgColorTransparent, size / 2.0f, 1.5f, DgC(1.0f, 1.0f, 1.0f, 0.16f))];

    // 右边的数据块（232-236）
    CGFloat statsW = 150.0f;
    BOOL showStats = info != nil && hero.size.width >= 820.0f;
    CGFloat tx = CGRectGetMaxX(av) + 30.0f;
    CGFloat textRight = showStats ? CGRectGetMaxX(hero) - statsW - 36.0f : CGRectGetMaxX(hero) - 24.0f;
    CGFloat maxW = MAX(60.0f, textRight - tx);

    // 标签行（239-242）
    CGFloat cy = hero.origin.y + (compact ? 18.0f : 26.0f);
    CGFloat chipX = tx;
    chipX = [self chip:chipX y:cy glyph:@"♪" label:DgI18nText(@"Artist") fill:DgColorA(a, 0.16f) border:DgColorA(a, 0.35f) limit:textRight];
    NSArray<NSString *> *alias = info.alias;
    if (alias.count > 0) {
        NSUInteger n = MIN(2, alias.count);
        for (NSUInteger k = 0; k < n; k++) {
            chipX = [self chip:chipX y:cy glyph:nil label:alias[k] fill:DgC(1.0f, 1.0f, 1.0f, 0.05f) border:DgC(1.0f, 1.0f, 1.0f, 0.09f) limit:textRight];
        }
    }

    // 名字（245-250）
    CGFloat nameSize = compact ? 30.0f : 40.0f;
    NSString *name = [_ui trim:(info.name.length > 0 ? info.name : ref.name) maxW:maxW size:nameSize font:DgFontDisplay];
    cy += 30.0f;
    [_ui text:name x:tx + 1.0f y:cy + 3.0f size:nameSize color:DgC(0.0f, 0.0f, 0.0f, 0.35f) font:DgFontDisplay];
    [_ui text:name x:tx y:cy size:nameSize color:DgTextPrimary font:DgFontDisplay];
    cy += nameSize + 10.0f;

    if (failed) { // 253-257
        NSString *msg = DgI18nText(@"Could not load this artist. Please retry.");
        [_ui text:[_ui trim:msg maxW:maxW size:11.0f font:DgFontSemibold] x:tx y:cy size:11.0f color:DgRed font:DgFontSemibold];
        CGRect hit = DgB(tx, cy - 3.0f, [_ui width:msg size:11.0f font:DgFontSemibold], 18.0f);
        [_ui addHit:hit key:nil action:^{ [DgLibrary.shared retryArtist:ref.name id:artistId]; }];
    } else if (!info) { // 258-261
        [_ui text:DgI18nText(artistId == nil ? @"Finding artist..." : @"Loading...") x:tx y:cy size:11.0f color:DgTextSecondary font:DgFontSemibold];
        [_ui progressBar:DgB(tx, cy + 20.0f, 180.0f, 3.0f) fraction:0.0f hasFraction:NO];
    } else { // 262-272
        if (!compact && !DgIsBlank(info.brief)) {
            int room = (int)MIN(2, MAX(0, (hero.size.height - 22.0f - 32.0f - 10.0f - cy) / 17.0f));
            NSString *brief = [(info.brief ?: @"") stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
            NSArray<NSString *> *allLines = [_ui wrap2:brief maxW:MIN(maxW, 560.0f) size:12.0f font:DgFontRegular];
            NSArray<NSString *> *lines = [allLines subarrayWithRange:NSMakeRange(0, MIN((NSUInteger)room, allLines.count))];
            [lines enumerateObjectsUsingBlock:^(NSString *line, NSUInteger i, BOOL *stop) {
                [_ui text:line x:tx y:cy + i * 17.0f size:12.0f color:DgTextSecondary];
            }];
        } else if (!showStats) {
            [_ui text:DgI18nFormat(@"%d songs · %d albums", (int)info.songCount, (int)info.albumCount) x:tx y:cy size:11.0f color:DgTextSecondary font:DgFontSemibold];
        }
        [self drawButtons:hero tx:tx info:info];
    }

    // 右侧数据（275-295）
    if (showStats && info != nil) {
        NSArray<NSDictionary *> *stats = @[
            @{ @"v": @(info.songCount),   @"l": DgI18nText(@"Songs") },
            @{ @"v": @(info.albumCount),  @"l": DgI18nText(@"Albums") },
            @{ @"v": @(info.hotSongs.count), @"l": DgI18nText(@"Popular songs") },
        ];
        CGFloat sx = CGRectGetMaxX(hero) - statsW - 20.0f;
        CGFloat gap = 8.0f;
        CGFloat th = (hero.size.height - 36.0f - gap * (stats.count - 1)) / stats.count;
        [stats enumerateObjectsUsingBlock:^(NSDictionary *s, NSUInteger i, BOOL *stop) {
            CGRect tb = DgB(sx, hero.origin.y + 18.0f + i * (th + gap), statsW, th);
            DgShapeStyle stat = DgShape(DgC(1.0f, 1.0f, 1.0f, 0.08f), 14.0f);
            stat.shadow = DgShadowMake(DgC(0.0f, 0.0f, 0.0f, 0.18f), 6.0f, 0.0f, -2.0f);
            stat.shadow.outside = YES;
            [ctx drawShape:tb style:stat];
            NSString *num = [s[@"v"] stringValue];
            CGFloat ny = tb.origin.y + (th - 17.0f) / 2.0f - 1.0f;
            [_ui text:num x:tb.origin.x + 16.0f y:ny size:17.0f color:DgTextPrimary font:DgFontDisplay];
            CGFloat lx = tb.origin.x + 24.0f + [_ui width:num size:17.0f font:DgFontDisplay];
            NSString *caps = [s[@"l"] uppercaseStringWithLocale:[NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"]];
            [_ui text:[_ui trim:caps maxW:CGRectGetMaxX(tb) - lx - 10.0f size:9.5f font:DgFontSemibold] x:lx y:ny + 6.5f size:9.5f color:DgTextTertiary font:DgFontSemibold];
        }];
    }
}

// [MAP] musicui/ArtistPage.kt:300-312 chip
- (CGFloat)chip:(CGFloat)x y:(CGFloat)y glyph:(nullable NSString *)glyph label:(NSString *)label fill:(DgColor)fill border:(DgColor)border limit:(CGFloat)limit {
    CGFloat w = [_ui width:label size:10.0f font:DgFontSemibold] + 20.0f + (glyph ? 14.0f : 0.0f);
    if (x + w > limit) return x;
    CGRect b = DgB(x, y, w, 20.0f);
    [_ui.ctx drawShape:b style:DgShapeBorder(fill, 10.0f, 1.0f, border)];
    CGFloat lx = b.origin.x + 10.0f;
    if (glyph) {
        [_ui icon:glyph cx:lx + 4.0f cy:b.origin.y + 10.0f size:10.0f color:DgTextPrimary];
        lx += 14.0f;
    }
    [_ui text:label x:lx y:b.origin.y + 6.0f size:10.0f color:DgTextPrimary font:DgFontSemibold];
    return CGRectGetMaxX(b) + 6.0f;
}

// [MAP] musicui/ArtistPage.kt:315-329 drawButtons
- (void)drawButtons:(CGRect)hero tx:(CGFloat)tx info:(DgArtist *)info {
    NSArray<DgTrack *> *songs = info.hotSongs;
    if (songs.count == 0) return;
    CGFloat by = CGRectGetMaxY(hero) - 22.0f - 32.0f;
    NSString *play = DgI18nText(@"Play");
    CGRect pb = DgB(tx, by, [_ui width:play size:12.0f font:DgFontSemibold] + 52.0f, 32.0f);
    DgShapeStyle glow = DgShape(DgColorTransparent, 16.0f);
    glow.shadow = DgShadowMake(DgColorA(DgRed, 0.35f), 16.0f, 0.0f, -3.0f);
    [_ui.ctx drawShape:DgExpand(pb, -6.0f, -4.0f) style:glow];
    [_ui pill:pb fill:DgRed label:play glyph:@"▶" action:^{ [DgPlayer.shared playQueue:songs startIndex:0 radio:NO]; }];
    NSString *shuffle = DgI18nText(@"Shuffle");
    CGRect sb = DgB(CGRectGetMaxX(pb) + 10.0f, by, [_ui width:shuffle size:12.0f font:DgFontSemibold] + 52.0f, 32.0f);
    [_ui.ctx drawShape:sb style:DgShapeBorder([_ui hover:sb] ? DgC(1.0f, 1.0f, 1.0f, 0.12f) : DgC(1.0f, 1.0f, 1.0f, 0.07f), 16.0f, 1.0f, DgC(1.0f, 1.0f, 1.0f, 0.09f))];
    [_ui icon:@"⇄" cx:sb.origin.x + 20.0f cy:sb.origin.y + 16.0f size:12.0f color:DgTextPrimary];
    [_ui text:shuffle x:sb.origin.x + 32.0f cy:sb.origin.y + 16.0f size:12.0f color:DgTextPrimary font:DgFontSemibold];
    [_ui addHit:sb key:nil action:^{ [DgPlayer.shared playQueue:songs startIndex:(NSInteger)arc4random_uniform((uint32_t)songs.count) radio:NO]; }];
}

// [MAP] musicui/ArtistPage.kt:334-372 drawDock
- (void)drawDock:(CGRect)page y:(CGFloat)y info:(nullable DgArtist *)info albums:(nullable NSArray<DgPlaylist *> *)albums {
    NSArray<NSDictionary *> *tabs = @[
        @{ @"l": DgI18nText(@"Popular songs"), @"c": info ? @(info.hotSongs.count) : [NSNull null] },
        @{ @"l": DgI18nText(@"Albums"),        @"c": albums ? @(albums.count) : (info ? @(info.albumCount) : [NSNull null]) },
        @{ @"l": DgI18nText(@"About"),        @"c": [NSNull null] },
    ];
    CGFloat tabW = 104.0f;
    for (NSDictionary *tb in tabs) {
        CGFloat w = [_ui width:tb[@"l"] size:12.0f font:DgFontSemibold] + 28.0f;
        if (![tb[@"c"] isEqual:[NSNull null]]) w += [_ui width:[tb[@"c"] stringValue] size:10.0f font:DgFontSemibold] + 6.0f;
        tabW = MAX(tabW, w);
    }
    CGRect bar = DgB(page.origin.x + (page.size.width - tabW * tabs.count - 8.0f) / 2.0f, y, tabW * tabs.count + 8.0f, 32.0f);
    [_ui card:bar color:DgCard radius:11.0f];
    if (_pillSnap) { _tabPill.x = (CGFloat)_tab; _tabPill.v = 0.0f; _pillSnap = NO; }
    CGFloat p = DgSpringTick(&_tabPill, (CGFloat)_tab);
    [tabs enumerateObjectsUsingBlock:^(NSDictionary *tb, NSUInteger i, BOOL *stop) {
        CGRect b = DgB(bar.origin.x + 4.0f + i * tabW, bar.origin.y + 4.0f, tabW, 24.0f);
        if (i != (NSUInteger)_tab && [_ui hover:b]) [_ui card:b color:DgCardHover radius:8.0f];
    }];
    CGFloat stretch = MIN(18.0f, fabs(_tabPill.v) * 6.0f);
    CGFloat px = bar.origin.x + 4.0f + MIN((CGFloat)tabs.count - 0.94f, MAX(-0.06f, p)) * tabW - (_tabPill.v > 0.0f ? stretch : 0.0f);
    [_ui.ctx drawShape:DgB(px, bar.origin.y + 4.0f, tabW + stretch, 24.0f) style:DgShape(DgRed, 8.0f)];
    [tabs enumerateObjectsUsingBlock:^(NSDictionary *tb, NSUInteger i, BOOL *stop) {
        CGRect b = DgB(bar.origin.x + 4.0f + i * tabW, bar.origin.y + 4.0f, tabW, 24.0f);
        CGFloat on = MIN(1.0f, MAX(0.0f, 1.0f - fabs(p - i)));
        DgColor color = DgMix(DgTextSecondary, DgTextPrimary, on);
        CGFloat lw = [_ui width:tb[@"l"] size:12.0f font:DgFontSemibold];
        NSString *ct = [tb[@"c"] isEqual:[NSNull null]] ? nil : [tb[@"c"] stringValue];
        CGFloat cw = ct ? [_ui width:ct size:10.0f font:DgFontSemibold] + 6.0f : 0.0f;
        CGFloat lx = b.origin.x + (b.size.width - lw - cw) / 2.0f;
        [_ui text:tb[@"l"] x:lx cy:b.origin.y + 12.0f size:12.0f color:color font:DgFontSemibold];
        if (ct) {
            DgColor dim = DgColorA(color, color.a * 0.7f);
            [_ui text:ct x:lx + lw + 6.0f cy:b.origin.y + 12.0f size:10.0f color:dim font:DgFontSemibold];
        }
        [_ui addHit:b key:nil action:^{ [self selectTab:(int)i animate:YES]; }];
    }];
}

// [MAP] musicui/ArtistPage.kt:376-402 drawAbout
- (void)drawAbout:(CGRect)content text:(NSString *)text {
    if (DgIsBlank(text)) { [self note:content text:DgI18nText(@"No introduction")]; return; }
    self.area = content;
    CGFloat size = 12.5f;
    CGFloat lineH = 21.0f;
    CGFloat width = MIN(content.size.width - 24.0f, 760.0f);
    NSString *k = [NSString stringWithFormat:@"%lu|%d", (unsigned long)text.hash, (int)width];
    if (![k isEqualToString:_wrapKey]) {
        _wrapKey = k;
        _wrapped = [self wrapText:text maxW:width size:size];
    }
    _aboutMax = MAX(0.0f, _wrapped.count * lineH + _ui.bottomInset + 12.0f - content.size.height);
    _aboutTarget = MIN(_aboutMax, MAX(0.0f, _aboutTarget));
    _aboutPos = MIN(_aboutMax, MAX(0.0f, _aboutPos));
    [_ui beginClip:content];
    int first = MAX(0, (int)(_aboutPos / lineH));
    int last = MIN((int)_wrapped.count - 1, (int)((_aboutPos + content.size.height) / lineH) + 1);
    [_ui itemAnim:0 block:^{
        for (int i = first; i <= last; i++) {
            [_ui text:_wrapped[i] x:content.origin.x + 12.0f y:content.origin.y + 6.0f + i * lineH - _aboutPos size:size color:DgTextSecondary];
        }
    }];
    [_ui endClip];
}

// [MAP] musicui/ArtistPage.kt:405-436 wrap（中文按字、英文尽量空格断行，保留原文换行）
- (NSArray<NSString *> *)wrapText:(NSString *)text maxW:(CGFloat)maxW size:(CGFloat)size {
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    NSString *clean = [text stringByReplacingOccurrencesOfString:@"\r" withString:@""];
    for (NSString *para in [clean componentsSeparatedByString:@"\n"]) {
        if (DgIsBlank(para)) {
            if (out.count > 0 && out.lastObject.length > 0) [out addObject:@""];
            continue;
        }
        NSString *rest = [para stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        while (rest.length > 0) {
            if ([_ui width:rest size:size] <= maxW) { [out addObject:rest]; break; }
            int lo = 1, hi = (int)rest.length;
            while (lo < hi) {
                int mid = (lo + hi + 1) / 2;
                if ([_ui width:[rest substringToIndex:mid] size:size] <= maxW) lo = mid; else hi = mid - 1;
            }
            int cut = lo;
            if (cut < (int)rest.length && [rest characterAtIndex:cut] != ' ' && [rest characterAtIndex:cut - 1] != ' ' &&
                [rest characterAtIndex:cut] < 0x2E80) {
                NSRange spaceRange = [rest rangeOfString:@" " options:NSBackwardsSearch range:NSMakeRange(0, MAX(0, cut - 1))];
                if (spaceRange.location != NSNotFound && spaceRange.location > cut / 2) cut = (int)spaceRange.location + 1;
            }
            [out addObject:[[rest substringToIndex:cut] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]];
            rest = [[rest substringFromIndex:cut] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        }
    }
    return out;
}

@end

// [MAP] musicui/ArtistPage.kt:451-480 drawArtistLinks（文件内共享函数；PlayerBar/TracksPage 调用）
void DgDrawArtistLinks(DgScreen *screen, DgTrack *t, CGFloat x, CGFloat y, CGFloat maxW, CGFloat size, DgColor color, CGRect clip, BOOL hasClip) {
    DgUi *ui = screen.ui;
    NSArray<NSString *> *names = t.artists;
    if (names.count == 0) return;
    // 源码：t.source != MusicSources.selected || !MusicSources.api(t.source).hasArtists → 纯文本。
    // Calenor 仅网易云音源且 hasArtists=true（MusicSources.kt:80），该分支恒不命中（差异点 D3）。
    NSString *sep = @" / ";
    CGFloat sepW = [ui width:sep size:size];
    // R27 T2：歌手名整串先量一次宽；超过一行可用宽度时，整串裁剪成单行省略号一次性画出，
    // 不再逐艺术家排到余量不足就静默丢弃（长歌名→avail 变小→后续艺术家被挤掉/溢出的根因）。
    // 此分支只画文本、不挂艺术家命中链接（与原“余量不足后续艺术家无命中”的降级口径一致）。
    NSString *full = [names componentsJoinedByString:sep];
    if ([ui width:full size:size] > maxW) {
        NSString *shown = [ui trim:full maxW:maxW size:size];
        [ui text:shown x:x y:y size:size color:color];
        return;
    }
    __block CGFloat cx = x;
    [names enumerateObjectsUsingBlock:^(NSString *name, NSUInteger i, BOOL *stop) {
        CGFloat room = x + maxW - cx;
        if (room <= 8.0f) { *stop = YES; return; }
        NSString *shown = [ui trim:name maxW:room size:size];
        CGFloat w = [ui width:shown size:size];
        // R27 T2：命中盒高度固定为字号+2、顶对齐文字槽，不再 y−2 / 高 size+5 随字形浮动压出行底。
        CGRect b = DgB(cx, y, w, size + 2.0f);
        BOOL hov = [ui hover:b] && (!hasClip || DgContainsInt(clip, ui.mx, ui.my));
        [ui text:shown x:cx y:y size:size color:hov ? DgTextPrimary : color];
        // 源码 t.artistIds.getOrNull(i).orEmpty()；DgTrack 桥接模型无 artistIds 字段，从 raw.ar[i].id 等价取（差异点 D3）
        NSString *aid = @"";
        NSArray *ar = [t.raw isKindOfClass:[NSArray class]] ? nil : t.raw[@"ar"];
        if ([ar isKindOfClass:[NSArray class]] && i < [(NSArray *)ar count]) {
            id av = ar[i];
            if ([av isKindOfClass:[NSDictionary class]]) {
                id idv = av[@"id"];
                if ([idv isKindOfClass:[NSString class]]) aid = idv;
                else if ([idv isKindOfClass:[NSNumber class]]) aid = [idv stringValue];
            }
        }
        DgArtistRef *ref = [DgArtistRef new];
        ref.aid = aid; ref.name = name;
        [ui addHit:hasClip ? DgIntersect(b, clip) : b key:nil action:^{ [screen openArtist:ref]; }];
        cx += w;
        if (![shown isEqualToString:name] || i == names.count - 1) { *stop = YES; return; }
        if (x + maxW - cx < sepW + 8.0f) { *stop = YES; return; }
        [ui text:sep x:cx y:y size:size color:color];
        cx += sepW;
    }];
}

NS_ASSUME_NONNULL_END
