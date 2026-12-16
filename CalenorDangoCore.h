// CalenorDangoCore.h — DangoMusic 1:1 等价转译 · 共享渲染基础层
// 对应原版源码（commit 3358e18bc7b8a2f70f91cf4a0802b1346f84243f，version.properties=1.7.6）：
//   ui/Layout.kt（LayoutBounds）· ui/RenderContext.kt（RenderContext/ShapeStyle/GlassStyle/FontStyle/ShadowStyle）
//   ui/Theme.kt（颜色/字体/玻璃预设/drawText）· gfx/Gfx.kt（GuiCanvas 约定）
//   musicui/Ui.kt（Ui 绘制工具/每帧状态/点击区域）· musicui/Spring.kt（弹簧/mixColor/scaled）
//   font/MixedText.kt（中英混排）· i18n/I18n.kt + lang/zh_cn.tsv（多语言）
// 语言事实：原版为 Kotlin 即时模式 UI（非 Java Screen/widget 体系），本层按等价即时绘制映射到 CoreGraphics。
// 红线：所有常量/坐标/时序/分支与源码一致；仅液态玻璃底层实现替换为项目自有毛玻璃（见 DgContext.drawGlass）。
#import <UIKit/UIKit.h>
#import <CoreText/CoreText.h>

NS_ASSUME_NONNULL_BEGIN

// ---------------------------------------------------------------- Color（utils/Color.kt）
typedef struct { CGFloat r, g, b, a; } DgColor;
static inline DgColor DgC(CGFloat r, CGFloat g, CGFloat b, CGFloat a) { DgColor c = {r,g,b,a}; return c; }
DgColor DgColorHex(NSString *hex);              // Color.fromHex（#RRGGBB / #AARRGGBB）
DgColor DgColorMix(DgColor a, DgColor b, CGFloat t); // Spring.kt mixColor（t 先钳制 0..1）
static inline DgColor DgColorA(DgColor c, CGFloat a) { c.a = a; return c; }
static inline UIColor *DgUIColor(DgColor c) { return [UIColor colorWithRed:c.r green:c.g blue:c.b alpha:c.a]; }
extern const DgColor DgColorTransparent;        // Color.TRANSPARENT
extern const DgColor DgColorBlack;              // Color.BLACK

// ---------------------------------------------------------------- LayoutBounds（ui/Layout.kt）
// 逻辑坐标，y 向下；直接用 CGRect 承载（x/y/width/height 语义一致）。
static inline CGFloat DgRight(CGRect b) { return b.origin.x + b.size.width; }
static inline CGFloat DgBottom(CGRect b) { return b.origin.y + b.size.height; }
BOOL DgContainsInt(CGRect b, int x, int y);     // contains(x1:Int,y1:Int)：>=x && <x+w
CGRect DgExpand(CGRect b, CGFloat ex, CGFloat ey);   // expand
CGRect DgIntersect(CGRect a, CGRect b);         // intersect（宽高钳制 >=0）
CGRect DgScaled(CGRect b, CGFloat k);           // Spring.kt LayoutBounds.scaled（中心缩放）
static inline CGRect DgB(CGFloat x, CGFloat y, CGFloat w, CGFloat h) { return CGRectMake(x,y,w,h); }

// ---------------------------------------------------------------- 样式（ui/RenderContext.kt）
typedef struct {
    DgColor color; CGFloat size; CGFloat ox, oy; BOOL outside;
} DgShadow;   // ShadowStyle
static inline DgShadow DgShadowMake(DgColor c, CGFloat s, CGFloat ox, CGFloat oy) { DgShadow r = {c,s,ox,oy,false}; return r; }
extern const DgShadow DgShadowNone;

typedef struct {
    DgColor fill; CGFloat radius; CGFloat borderWidth; DgColor border; DgShadow shadow;
} DgShapeStyle; // ShapeStyle
static inline DgShapeStyle DgShape(DgColor fill, CGFloat radius) { DgShapeStyle s = {fill, radius, 0, {0,0,0,0}, {0}}; s.border = DgColorTransparent; s.shadow = DgShadowNone; return s; }
static inline DgShapeStyle DgShapeBorder(DgColor fill, CGFloat radius, CGFloat bw, DgColor bc) { DgShapeStyle s = DgShape(fill, radius); s.borderWidth = bw; s.border = bc; return s; }

typedef struct {
    CGFloat radius; DgColor tint; CGFloat maxLuma, saturation, frost, refraction, bevel, dispersion, highlight;
    DgShadow shadow; DgColor fallback;
} DgGlassStyle; // GlassStyle（默认值见 RenderContext.kt:33-51）
DgGlassStyle DgGlassDefault(void);

typedef struct {
    DgColor color; CGFloat size;
} DgShadowlessText; // 占位避免误用

// FontStyle.font 用文件名常量（与源码一致，Theme.kt:12-15）
extern NSString *const DgFontRegular;   // "Inter-Regular-cut.ttf"
extern NSString *const DgFontMedium;    // "Inter-Medium-cut.ttf"
extern NSString *const DgFontSemibold;  // "Inter-SemiBold-cut.ttf"
extern NSString *const DgFontDisplay;   // "InterDisplay-Bold-cut.ttf"
typedef struct { NSString *__unsafe_unretained font; DgColor color; CGFloat size; } DgFontStyle;

// ---------------------------------------------------------------- Theme（ui/Theme.kt:21-73）
extern const DgColor DgTextPrimary;     // (1,1,1,0.96)
extern const DgColor DgTextSecondary;   // (0.92,0.92,0.96,0.62)
extern const DgColor DgTextTertiary;    // (0.92,0.92,0.96,0.38)
extern const DgColor DgAccent;          // #0A84FF
extern const DgColor DgGreen;           // #30D158
extern const DgColor DgSwitchOff;       // (0.47,0.47,0.50,0.36)
extern const DgColor DgTrackColor;      // (0.47,0.47,0.50,0.30)（Theme.TRACK；避免与 DgTrack 类同名）
extern const DgColor DgCard;            // (1,1,1,0.055)
extern const DgColor DgCardHover;       // (1,1,1,0.085)
extern const DgColor DgSeparator;       // (1,1,1,0.07)
extern const DgColor DgHairline;        // Theme.kt HAIRLINE (1,1,1,0.08)（v1.7.5）
extern const DgColor DgIconDisabled;    // (0.38,0.38,0.42,1)
extern const DgColor DgRed;             // musicui/Ui.kt:18 RED = #FF375F
extern const DgGlassStyle DgGlassWindow;    // Theme.GLASS_WINDOW（Theme.kt:37-48）
extern const DgGlassStyle DgGlassSidebar;   // Theme.GLASS_SIDEBAR（Theme.kt:50-61）
extern const DgGlassStyle DgGlassSelection; // Theme.GLASS_SELECTION（Theme.kt:63-73）
CGFloat DgThemeTextWidth(NSString *text, CGFloat size, NSString *font); // Theme.textWidth
// R25 修④：画字与量字统一字体入口。UILabel 覆盖层（CalenorDangoScreen syncTextLabelsForPass）
// 与 DgMixedText 的宽度测量都必须走这两个函数，保证「量出来的宽」== 「画出来的宽」。
UIFont *DgLabelFont(NSString *fontName, CGFloat size);
CGFloat DgLabelWidth(NSString *s, NSString *fontName, CGFloat size);
// Theme.drawText：以 centerY 为视觉中线（大写字高 0.727 居中），内部转基线调 ctx.drawText
void DgThemeDrawText(id ctx, NSString *text, CGFloat x, CGFloat centerY, CGFloat size, NSString *font, DgColor color);

// ---------------------------------------------------------------- Spring（musicui/Spring.kt）
typedef struct {
    CGFloat k, d, x, v;
    int64_t lastNanos;
} DgSpring;
DgSpring DgSpringMake(CGFloat k, CGFloat d, CGFloat initial);
void DgSpringStep(DgSpring *s, CGFloat target, CGFloat frameDtSeconds); // step（1/240s 子步）
CGFloat DgSpringTick(DgSpring *s, CGFloat target);                      // tick（自记时；>0.25s 直接到位）
int64_t DgNowNanos(void);   // System.nanoTime 等价（单调时钟）
int64_t DgNowMillis(void);  // System.currentTimeMillis 等价（墙钟）

// ---------------------------------------------------------------- 玻璃槽（drawGlass 记录，宿主层用项目毛玻璃实现）
@interface DgGlassSlot : NSObject
@property (nonatomic) CGRect bounds;      // 已换算到视图坐标（点）
@property (nonatomic) DgGlassStyle style;
@property (nonatomic) CGFloat opacity;
@property (nonatomic) NSInteger materialTag; // -43 R15：身份按槽类型，不靠半径（0 Standard/1 Sidebar/2 Selection/3 Bar）
@end

// ---------------------------------------------------------------- RenderContext（ui/RenderContext.kt + gfx/Gfx.kt GuiCanvas）
@interface DgContext : NSObject
@property (nonatomic, weak) id owner; // P0 第五轮：回连 DgUi，供文字规格收集
@property (nonatomic, readonly) CGContextRef cg;
@property (nonatomic, readonly) NSMutableArray<DgGlassSlot *> *glassSlots; // 本 pass 登记的玻璃（按绘制顺序）
- (void)beginWithCG:(CGContextRef)cg;   // begin(captureBackdrop:)：保存状态
- (void)end;                            // end()：恢复状态
- (void)resetGlassSlots;
- (void)drawShape:(CGRect)b style:(DgShapeStyle)s;
- (void)drawText:(NSString *)text x:(CGFloat)x y:(CGFloat)y style:(DgFontStyle)st; // y=基线
- (void)drawImage:(CGRect)b image:(nullable UIImage *)img;
- (void)drawGlass:(CGRect)b style:(DgGlassStyle)g; // 登记玻璃槽；玻璃关闭时画 fallback+tint
- (void)drawGlass:(CGRect)b style:(DgGlassStyle)g material:(NSInteger)tag; // -43 R15：显式材质身份，解耦半径判据
extern int DgSpringActiveCount; // -35 B16
extern CGFloat DgFontScale;   // -35 A27② 界面字号档位 0.9/1.0/1.1
extern CGFloat DgContentScale;// -35 A27③ 面板内容缩放档位（窗口 frame 不变）
- (void)drawChevronCx:(CGFloat)cx cy:(CGFloat)cy size:(CGFloat)size angle:(CGFloat)angle color:(DgColor)color; // Theme.drawChevron（v1.7.5）
- (void)pushOpacity:(CGFloat)v;
- (void)popOpacity;
- (CGFloat)getOpacity;
- (void)pushTranslateX:(CGFloat)x Y:(CGFloat)y;
- (void)pushScaleX:(CGFloat)x Y:(CGFloat)y;
- (void)pushRotate:(CGFloat)degrees;     // pushRotate(angle,0,0,1)：绕 z 轴
- (void)popTransform;
- (void)scissor:(CGRect)b;               // 逻辑坐标矩形裁剪（Ui.beginClip 已换算）
- (void)noScissor;
- (void)pushClip:(CGRect)b;              // RenderContext.pushClip（v1.7.5 接口，可嵌套）
- (void)popClip;                         // RenderContext.popClip
@property (nonatomic, readonly) CGAffineTransform currentTransform; // 逻辑→视图
@end

// ---------------------------------------------------------------- MixedText（font/MixedText.kt）
@interface DgMixedText : NSObject
@property (nonatomic) CGFloat cs;  // -35 A27③ 内容缩放（flush 内围绕 org 应用）
@property (nonatomic) CGPoint org;
@property (nonatomic) CGRect clip;       // clip（hasClip 标记空）
@property (nonatomic) BOOL hasClip;
@property (nonatomic) CGFloat shiftX, shiftY;
- (void)clear;
- (CGFloat)width:(NSString *)s size:(CGFloat)size font:(NSString *)font;
// 文字定位口径（R30 项13 根因修复）：y/cy 一律为「视觉中线」。
// 旧版在 mt 内部叠加 size*0.39f、调用点又手减 size*0.39f，且中间夹着 size*=DgFontScale，
// 双 0.39 叠加且内外缩放口径不同。现收敛为唯一口径：中线由本层一次性换算（DgThemeDrawText 0.727/2），
// 调用点不再出现任何 0.39 居中系数。
- (void)text:(DgContext *)ctx s:(NSString *)s x:(CGFloat)x cy:(CGFloat)cy size:(CGFloat)size color:(DgColor)color font:(NSString *)font;
// 双向居中：水平中心 cx 由本层按实测宽度定位（宽度走既有 width: 缓存，零每帧新分配）。
- (void)textCentered:(DgContext *)ctx s:(NSString *)s cx:(CGFloat)cx cy:(CGFloat)cy size:(CGFloat)size color:(DgColor)color font:(NSString *)font;
- (void)icon:(DgContext *)ctx s:(NSString *)s cx:(CGFloat)cx cy:(CGFloat)cy size:(CGFloat)size color:(DgColor)color;
- (NSString *)trim:(NSString *)s maxW:(CGFloat)maxW size:(CGFloat)size font:(NSString *)font;
- (NSArray<NSString *> *)wrap2:(NSString *)s maxW:(CGFloat)maxW size:(CGFloat)size font:(NSString *)font;
- (void)flush:(DgContext *)ctx scale:(CGFloat)k;
@end

// R20-P2：模型项自带的测量缓存（trim/wrap2 结果随模型项释放失效；键=字段标签|宽度档|字号档，不每帧拼字符串）
NSString *DgCachedTrimTag(id model, NSUInteger tag, NSString *s, CGFloat maxW, CGFloat size, NSString *font, DgMixedText *mt);
NSArray<NSString *> *DgCachedWrap2Tag(id model, NSUInteger tag, NSString *s, CGFloat maxW, CGFloat size, NSString *font, DgMixedText *mt);

// ---------------------------------------------------------------- Hit（musicui/Ui.kt:21 typealias Hit）
@interface DgHit : NSObject
@property (nonatomic) CGRect bounds;
@property (nonatomic, copy, nullable) void (^action)(void);
@property (nonatomic, copy, nullable) NSString *key; // 引用身份等价物（源码用 === 比较 bounds 对象）
+ (nonnull instancetype)dequeueHit; // R20-P1：对象池复用，避免每帧新建 DgHit
@end

// R20-P1：累计出池命中对象数（自检按两次快照差值得每帧增量；重置点在宿主帧边界，不在本类）
extern NSUInteger DgHitsCreatedTotal;

// P0 第五轮：文字规格收集（即时 CG 文字路径退出后，文字由 UILabel 覆盖层呈现；绘制期只收集规格，零 CG 文字绘制）
@interface DgTextSpec : NSObject
@property (nonatomic) CGRect logical;        // 逻辑坐标（origin.y 为基线参考点，size.height 为字号）
@property (nonatomic, copy) NSString *text;
@property (nonatomic, copy) NSString *fontName;
@property (nonatomic) DgColor color;
@property (nonatomic) CGFloat opacity;       // 收集时 ctx 透明度（UILabel 覆盖层须同步乘回）
@property (nonatomic) NSTextAlignment align;
@property (nonatomic) CGRect clip;           // UI-7：收集时所在裁剪区；CGRectIsNull=无裁剪
@end

// ---------------------------------------------------------------- Ui（musicui/Ui.kt）
@interface DgUi : NSObject
@property (nonatomic, strong) DgContext *ctx;
@property (nonatomic) BOOL hoverEnabled; // 【B3】触控设备 NO（禁悬停高亮/类光标圆环）；指针设备 YES。默认 YES
@property (nonatomic) CGFloat scale;     // min(w/1280,h/800) 钳制 >=0.5（MusicScreen.render:252）
@property (nonatomic) CGFloat lw, lh;
@property (nonatomic) int mx, my;
@property (nonatomic) CGFloat frameDt;   // ms
@property (nonatomic) int64_t pageAt;    // ms
@property (nonatomic, strong) NSMutableArray<DgHit *> *hits;
@property (nonatomic, readonly) NSUInteger hitsCreatedTotal; // R20-P1：累计出池 DgHit 数
@property (nonatomic, strong) DgMixedText *mt;
@property (nonatomic) CGRect occluder; @property (nonatomic) BOOL hasOccluder;
@property (nonatomic) CGRect popup;    @property (nonatomic) BOOL hasPopup;
@property (nonatomic) CGFloat bottomInset;

- (void)text:(NSString *)s x:(CGFloat)x y:(CGFloat)y size:(CGFloat)size color:(DgColor)color font:(NSString *)font;
- (void)text:(NSString *)s x:(CGFloat)x y:(CGFloat)y size:(CGFloat)size color:(DgColor)color; // font=REGULAR
// R30 项13：以点为中心画字原语。cy=视觉中线（唯一居中口径，调用点禁止再写 0.39/0.5 居中系数）。
//   text:x:cy:  左对齐 x，垂直居中于 cy；
//   text:cx:cy: 水平居中于 cx、垂直居中于 cy（宽度由本层实测定位）。
- (void)text:(NSString *)s x:(CGFloat)x cy:(CGFloat)cy size:(CGFloat)size color:(DgColor)color font:(NSString *)font;
- (void)text:(NSString *)s cx:(CGFloat)cx cy:(CGFloat)cy size:(CGFloat)size color:(DgColor)color font:(NSString *)font;
- (void)text:(NSString *)s x:(CGFloat)x cy:(CGFloat)cy size:(CGFloat)size color:(DgColor)color; // font=REGULAR
- (void)text:(NSString *)s cx:(CGFloat)cx cy:(CGFloat)cy size:(CGFloat)size color:(DgColor)color; // font=REGULAR
- (void)icon:(NSString *)s cx:(CGFloat)cx cy:(CGFloat)cy size:(CGFloat)size color:(DgColor)color;
- (void)tri:(int)dir cx:(CGFloat)cx cy:(CGFloat)cy h:(CGFloat)h w:(CGFloat)w color:(DgColor)color; // 【-34 B-GLYPH】矢量三角（◀▶ 缺字形修复）
- (CGFloat)width:(NSString *)s size:(CGFloat)size font:(NSString *)font;
- (CGFloat)width:(NSString *)s size:(CGFloat)size;
- (NSString *)trim:(NSString *)s maxW:(CGFloat)maxW size:(CGFloat)size font:(NSString *)font;
- (NSString *)trim:(NSString *)s maxW:(CGFloat)maxW size:(CGFloat)size;
- (NSArray<NSString *> *)wrap2:(NSString *)s maxW:(CGFloat)maxW size:(CGFloat)size font:(NSString *)font;
- (void)beginClip:(CGRect)b;
- (void)endClip;
- (BOOL)hover:(CGRect)b;
- (CGFloat)snap:(CGFloat)v;
- (CGFloat)snapLength:(CGFloat)v minPx:(CGFloat)minPx;
- (void)crispLineX1:(CGFloat)x1 y1:(CGFloat)y1 x2:(CGFloat)x2 y2:(CGFloat)y2 thick:(CGFloat)thick color:(DgColor)color;
- (void)card:(CGRect)b color:(DgColor)color radius:(CGFloat)radius;
- (void)card:(CGRect)b color:(DgColor)color; // radius=10
- (void)drawCover:(CGRect)b tex:(nullable UIImage *)tex radius:(CGFloat)radius;
- (void)drawCover:(CGRect)b tex:(nullable UIImage *)tex; // radius=8
- (void)pill:(CGRect)b fill:(DgColor)fill label:(NSString *)label glyph:(nullable NSString *)glyph action:(void(^)(void))action;
- (void)progressBar:(CGRect)b fraction:(CGFloat)fraction hasFraction:(BOOL)has; // fraction=nil → has=NO
- (void)toggleSwitch:(CGRect)b on:(BOOL)on clip:(CGRect)clip key:(id)key action:(void(^)(void))action;
- (CGFloat)easeOut:(CGFloat)t;
- (CGFloat)approach:(CGFloat)pos target:(CGFloat)target timeMs:(CGFloat)timeMs;
- (CGFloat)easeScroll:(CGFloat)pos target:(int)target snapRows:(int)snapRows;
- (CGFloat)pageProgress:(CGFloat)delayMs durMs:(CGFloat)durMs;
- (void)shiftedDx:(CGFloat)dx dy:(CGFloat)dy alpha:(CGFloat)alpha block:(void(^)(void))block;
- (void)headerAnim:(void(^)(void))block;
- (void)itemAnim:(int)i block:(void(^)(void))block;
- (void)addHit:(CGRect)b key:(nullable NSString *)key action:(nullable void(^)(void))action;
// P0 第五轮：文字规格收集（绘制期零 CG 文字绘制；宿主帧末 diff 并同步 UILabel 覆盖层）
- (void)collectTextSpec:(CGRect)logical text:(NSString *)text font:(NSString *)font color:(DgColor)color;
@property (nonatomic, strong) NSMutableArray<DgTextSpec *> *textSpecs;
// R25 修②：内容区（pass1）与底栏（pass2）各自独立重绘，必须各用一套文字规格，
// 否则只重绘底栏时内容区文字会被底栏文字覆盖/隐藏（表现为「只有中文消失」）。textPass 决定当前写入哪一套。
@property (nonatomic, strong) NSMutableArray<DgTextSpec *> *textSpecsB;
@property (nonatomic) NSInteger textPass; // 1=内容区 2=底栏
@end

// musicui/Ui.kt:23 fmtTime
NSString *DgFmtTime(int64_t ms);
// musicui/Ui.kt:29 caretVisible
BOOL DgCaretVisible(void);

// ---------------------------------------------------------------- I18n（i18n/I18n.kt，语言=CHINESE，表=zh_cn.tsv 原样）
NSString *DgI18nText(NSString *source);
NSUInteger DgI18nMissingCount(void); // -37 J12
NSArray<NSString *> *DgI18nMissingList(void); // -37 J12（截断 200）
// 注意：不加 NS_FORMAT_FUNCTION——本函数接收源码风格 %s 占位符并在运行时转 %@（Java String.format 等价），
// 编译期 NSString 格式检查与之语义不符（Theos -Werror,-Wformat 会把字面量 %s 判为错误）。
NSString *DgI18nFormat(NSString *source, ...);
NSString *DgI18nMessage(NSString *source);

// ---------------------------------------------------------------- 字体注册（Inter-cut 随包安装，懒注册）
void DgEnsureFontsRegistered(void);
CTFontRef _Nullable DgLatinFont(NSString *fontFile, CGFloat size); // Inter CTFont（调用方不释放，缓存持有；R1：descriptor 带 PingFang Medium cascade）
UIFont *DgCjkFont(CGFloat size, BOOL bold);                        // 平滑字体等价：系统 PingFang（差异点登记）

// -36 R1：CTLine 进程缓存命中计数（只读观察量；命中率由 Core 每 256 次访问 NSLog）
extern NSUInteger DgLineCacheHit;
extern NSUInteger DgLineCacheMiss;
// -42 R13：CJK run / 分层路径计数（自检 glyph_hit_count 用；只读观察量，不参与绘制）
extern NSUInteger DgCjkRunAppended;   // 追加进 CJK run 的段数（text:/icon:）
extern NSUInteger DgCjkRunDrawn;       // flush 实际送入绘制的 CJK run 数
extern NSUInteger DgGlyphLatinSeg;     // latin 段计数（路径口径，非逐字 glyph）
extern NSUInteger DgGlyphCjkSeg;       // CJK 段计数（路径口径）
extern NSUInteger DgGlyphFallbackSeg;  // 走 cascade/回退字体的段计数
extern NSUInteger DgCtNullCount;       // CTFont 仍 NULL 的 run 数（R4 兜底后仍失败）
// P0 第四轮：自有位图 CJK 光栅化观察量（自检只读）
extern NSUInteger DgCjkCacheHit;
extern NSUInteger DgCjkCacheMiss;
extern volatile int DgCjkDrawThreadIsMain;
extern CGFloat DgTextDrawUsSum;
extern NSUInteger DgTextDrawFrames;
NSUInteger DgCjkCacheMissLastSecond(void);
// -42 R13 E1：每帧 prepare 入口清零弹簧活跃计数（active 判据配套）
void DgSpringActiveCountReset(void);
// -36 R1：20 个常用中文字对“通用路径字体 + cascade 链”的字形命中率 0..1；自检用，不参与绘制
CGFloat DgGlyphCoverageCJK(void);

NS_ASSUME_NONNULL_END