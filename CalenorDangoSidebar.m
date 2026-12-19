// CalenorDangoSidebar.m — DangoMusic v1.7.5（tag 93286a4）1:1 等价转译 · musicui/Sidebar.kt（505 行）
// 红线：纯逐行等价转译；坐标/尺寸/颜色/偏移/时序照源码照搬；命令式逐帧绘制；
// 每个转译函数/关键段上方标注 [MAP] Sidebar.kt:<函数名>:<起止行>（行号一律 v1.7.5）。
// 本轮规格：A9 导航集（两个中文分区共 10 个入口，取代源码 Home/Charts/Now Playing/Party 与歌单列表行）；
// A11 pt 锚定几何（draw 处 逻辑值 = pt / ui.scale，证据 px=pt×2，参考帧 2732×2048 @2x）；
// A15 品牌标文案 "Calenor" 替换源码 "DANGO MUSIC"。偏离条目见 src/audit/映射-侧栏.md。
#import "CalenorDangoInternal.h"
#import "CalenorTheme.h"

// Keys.kt: 键码常量（与 LWJGL2 一致）；iOS 无硬件键盘，保留用于不可达的私有 keyTyped 等价路径
static const int DG_KEY_ESCAPE      = 1;
static const int DG_KEY_BACK        = 14;
static const int DG_KEY_RETURN      = 28;
static const int DG_KEY_NUMPADENTER = 156;
static const int DG_KEY_V           = 47;
static const int DG_KEY_A           = 30;

// A27：侧栏快捷四动作通知（Internal.h 不可新增方法，折中为 NSNotification；宿主接线由父分区落）。
// object = @(0..3)：0=调色板(主题) 1=AA(字体) 2=方框箭头(缩放/布局) 3=循环箭头(刷新)。
NSString *const CalenorDangoSidebarQuickActionNotification = @"CalenorDangoSidebarQuickActionNotification";

// ---------------------------------------------------------------- 私有等价小函数
// [MAP] Sidebar.kt:277-278 mix(a: Color, b: Color, t: Float)
// Sidebar 私有 mix，逐通道 lerp，t 不钳制（注意：与 Core 层 Spring.kt mixColor 先钳制 t 的
// DgColorMix 不同，这里必须保持源码未钳制语义）
static DgColor DgSidebarMix(DgColor a, DgColor b, CGFloat t) {
    return DgC(a.r + (b.r - a.r) * t,
               a.g + (b.g - a.g) * t,
               a.b + (b.b - a.b) * t,
               a.a + (b.a - a.a) * t);
}

// [MAP] Sidebar.kt:358 lerp(a: Float, b: Float, t: Float)
static CGFloat DgSidebarLerp(CGFloat a, CGFloat b, CGFloat t) { return a + (b - a) * t; }

// [MAP] Sidebar.kt:60-71 MENU_GLASS：音源菜单液态玻璃（比侧栏更暗、更磨砂）；字段逐项照搬源码
static DgGlassStyle DgSidebarMenuGlass(void) {
    DgGlassStyle g = DgGlassDefault();
    g.radius = 14.0f;
    g.tint = DgC(0.05f, 0.05f, 0.07f, 0.55f);
    g.maxLuma = 0.22f;
    g.saturation = 1.4f;
    g.frost = 0.9f;
    g.refraction = 12.0f;
    g.bevel = 12.0f;
    g.dispersion = 0.3f;
    g.highlight = 1.1f;
    g.shadow = DgShadowMake(DgC(0.0f, 0.0f, 0.0f, 0.30f), 18.0f, 0.0f, -4.0f);
    return g;
}

@interface DgSidebar ()
@property (nonatomic) CGRect settingsRect, quickRect, accountRect; // -38 V4 自检
// [MAP] Sidebar.kt:34-55 搜索框 / 歌单滚动 / 选中块 / 菜单弹簧等私有状态（字段名与源码一一对应）
@property (nonatomic, weak) DgScreen *screen;
@property (nonatomic, weak) DgUi *ui;
// 头文件 readonly → 类扩展内 readwrite 私有 setter（对应源码 searchRect/listArea 的 private set）
@property (nonatomic, assign) CGRect searchRect;
@property (nonatomic, assign) CGRect listArea;
@property (nonatomic, assign) int scroll;
@property (nonatomic, assign) CGFloat scrollPos;
@property (nonatomic, copy)   NSString *selKey;
@property (nonatomic, assign) BOOL hasSelTarget;
@property (nonatomic, assign) CGRect selTarget;
@property (nonatomic, copy)   NSString *pillKey;
@property (nonatomic, assign) CGFloat pillTop;
@property (nonatomic, assign) CGFloat pillBot;
@property (nonatomic, assign) CGFloat pillAlpha;
@property (nonatomic, assign) CGFloat pillFromTop;
@property (nonatomic, assign) CGFloat pillFromBot;
@property (nonatomic, assign) int64_t pillAt;
@property (nonatomic, assign) BOOL pillDown;
@property (nonatomic, assign) DgSpring searchFocus;
@property (nonatomic, assign) DgSpring searchPress;
@property (nonatomic, assign) DgSpring settingsOn;
@property (nonatomic, assign) DgSpring settingsPress;
// A27：快捷四图标按压弹簧（照源码 settingsPress 模式：Spring(420,13)，点按 v -= 7，step(0, dt)）
@property (nonatomic, assign) DgSpring quickPress0;
@property (nonatomic, assign) DgSpring quickPress1;
@property (nonatomic, assign) DgSpring quickPress2;
@property (nonatomic, assign) DgSpring quickPress3;
@property (nonatomic, assign) CGRect chipRect;
// [MAP] Sidebar.kt:76 menuRects（源码为 LayoutBounds 引用相等集合）→ 等价为菜单命中 key 前缀集合；
// isMenuHit 等价物 isMenuHitKey: 按前缀 sidebar.menu 判断（见 Internal.h:63 注释）
@property (nonatomic, strong) NSMutableArray<NSString *> *menuKeys;
@property (nonatomic, assign) CGFloat sw;
@property (nonatomic, assign) CGFloat vw;
@property (nonatomic, assign) CGFloat sh;
@property (nonatomic, assign) CGFloat vh;
@property (nonatomic, assign) int64_t frameNanos;
@end

@implementation DgSidebar

// [MAP] Sidebar.kt:30-95 构造与字段初始化（Spring(k, d) 初始值 0f，与 Spring.kt:13 一致）
- (instancetype)initWithScreen:(DgScreen *)screen {
    if (self = [super init]) {
        _screen = screen;
        _ui = screen.ui;
        _searchText = @"";
        _selKey = @"";
        _pillKey = @"";
        _searchFocus = DgSpringMake(260.0f, 17.0f, 0.0f);
        _searchPress = DgSpringMake(420.0f, 13.0f, 0.0f);
        _settingsOn = DgSpringMake(240.0f, 24.0f, 0.0f);
        _settingsPress = DgSpringMake(420.0f, 13.0f, 0.0f);
        _quickPress0 = DgSpringMake(420.0f, 13.0f, 0.0f);
        _quickPress1 = DgSpringMake(420.0f, 13.0f, 0.0f);
        _quickPress2 = DgSpringMake(420.0f, 13.0f, 0.0f);
        _quickPress3 = DgSpringMake(420.0f, 13.0f, 0.0f);
        _menuKeys = [NSMutableArray array];
    }
    return self;
}

// [MAP] Sidebar.kt:97 menuVisible：菜单正在显示（展开中、展开着或正在收起）
- (BOOL)menuVisible {
    return self.menuOpen || self.sw > 0.004f || self.sh > 0.004f;
}

// [MAP] Sidebar.kt:78 isMenuHit(b: LayoutBounds): Boolean：bounds 引用相等 → key 前缀 sidebar.menu
- (BOOL)isMenuHitKey:(nullable NSString *)key {
    return key != nil && [key hasPrefix:@"sidebar.menu"];
}

// [MAP] Sidebar.kt:99-101 scrollBy(rows: Int)
- (void)scrollBy:(int)rows {
    self.scroll += rows;
}

#pragma mark - A11 pt 锚定换算（D-SCALE）

// 源码坐标为设计逻辑单位；A11 实测以 pt 锚定（px=pt×2，参考帧 2732×2048 @2x）。
// 换算式按本轮规格：逻辑值 = pt / ui.scale（scale 见 Core.h:154，min(w/1280,h/800) 钳制 ≥0.5）。
- (CGFloat)dgScale {
    CGFloat s = self.ui.scale;
    return s > 0.0f ? s : 1.0f;
}
- (CGFloat)dgPt:(CGFloat)pt { return pt / self.dgScale; }
// -43 R14：侧栏宽 214→210pt 微缩小一点；宿主 sideW 由父分区同步【待真机复核对齐】
// R21 手机端：卡片宽 156pt（配合 Screen 侧栏 160pt）；iPad 维持 210pt。
// R25 需求4：iPad 改为按实测比例——卡片宽 = 面板宽 × 17.1%
// （/tmp/ref2.png 实测：面板 74..2647px=2574px，卡片 95..520px；用户拍板 440/2573=17.1%）。
// 改成比例后窗口缩放/不同 iPad 尺寸下侧栏比例恒定，不再随固定 pt 漂移。
- (CGFloat)dgCardW {
    if (DgIsPhone()) return [self dgPt:156.0f];
    CGRect w = self.screen.winRect;
    if (w.size.width > 1.0f) return w.size.width * 0.171f;
    return [self dgPt:210.0f]; // 首帧 winRect 尚未赋值时的兜底
}

#pragma mark - 源码私有辅助（嵌套函数 section / nav 的等价物）

// [MAP] Sidebar.kt:159-162 section(label: String)：分组小标题；y 通过指针回写（源码为闭包捕获局部变量）
// A11：分区标签字号 11pt（pt/scale 换算）；标签文案为 A9 中文分区名（D-NAV，不经 I18n）
- (void)dgSection:(NSString *)label x:(CGFloat)x yRef:(CGFloat *)yRef {
    CGFloat size = [self dgPt:11.0f];
    // B15：分区标签为 CJK，权重统一 Medium（源码 160 行为 Semibold；latin 字重仍按源码，见映射表 B15）
    [self.ui text:label x:x + 2.0f y:*yRef size:size color:DgTextTertiary font:DgFontMedium];
    *yRef += 16.0f; // 源码 section 行高 16f 照保留（Sidebar.kt:161）
}

// [MAP] Sidebar.kt:164-176 nav(glyph: String, label: String, active: Boolean, redIcon: Boolean, action)
// 导航行；newKey/newTarget 为选中块输出。
// explicitKey 非空时作为选中块 key（A9 伪歌单行对应源码 219 行 "pl:${id}" 语义）；为空时等价源码
// 167 行 "nav:$glyph"。A11：行高 35pt、标签 17pt；行宽取 A23 卡片宽 dgCardW。
- (void)dgNavTargetKey:(nullable NSString *)explicitKey glyph:(NSString *)glyph label:(NSString *)label
                 active:(BOOL)active redIcon:(BOOL)redIcon side:(CGRect)side yRef:(CGFloat *)yRef
                newKey:(NSString **)newKey newTarget:(CGRect *)newTarget action:(void(^)(void))action {
    DgUi *ui = self.ui;
    CGFloat cardW = [self dgCardW];
    CGFloat rowH = [self dgPt:35.0f];
    CGFloat labelSize = [self dgPt:15.0f]; // -43 R15：侧栏导航 17→15pt（实测低置信，微微）
    CGRect row = DgB(side.origin.x + 6.0f, *yRef, cardW - 12.0f, rowH);
    if (active) {
        *newKey = explicitKey ? explicitKey : [@"nav:" stringByAppendingString:glyph];
        *newTarget = row;
    } else if ([ui hover:row]) {
        [ui card:row color:DgCardHover radius:9.0f]; // 源码 170 行圆角 9f 照保留
    }
    if (DgIsPhone()) {
        // R21 B2：手机端导航删图标、只留文字，标签左对齐；行高/命中盒不变。
        [ui text:label x:row.origin.x + 12.0f cy:row.origin.y + rowH / 2.0f size:labelSize
           color:active ? DgTextPrimary : DgTextSecondary font:DgFontMedium];
    } else {
        // R25 需求2：菜单项一律不画图标。
        // 病根：原实现用 [ui icon:glyph ...] 把 ▤ ☰ ♫ ✈ ◉ ≡ ♥ ↻ ◫ ☁ 这些 Unicode 符号交给
        // UILabel 覆盖层以 SF Pro 绘制，SF Pro 没有这些字形 → 渲染成 "=" "→" "*" 之类怪符号
        // （/tmp/vid/hi_01.png 实测）。目标图 /tmp/ref2.png 里菜单项本来就只有文字。
        // 文字起始 x 保持 row.origin.x + 34（与目标图实测 180px 完全一致），只删图标绘制那一行。
        [ui text:label x:row.origin.x + 34.0f cy:row.origin.y + rowH / 2.0f size:labelSize
           color:active ? DgTextPrimary : DgTextSecondary font:DgFontMedium];
    }
    [ui addHit:row key:nil action:action];
    *yRef += rowH + [self dgPt:2.0f]; // 源码 175 行 y += 32f = 行高 30 + 间隙 2；间隙 2pt 保留
}

// [B14] 设置胶囊齿轮：Inter-cut / PingFang 缺 ⚙ 字形，不得走 ui.icon；CGContext 矢量自绘
// （圆环 + 8 齿 + 中心毂），线宽 1.2pt（pt/scale 锚定）。坐标为逻辑像素，随 ctx 现有变换。
- (void)dgDrawGear:(CGContextRef)cg cx:(CGFloat)gx cy:(CGFloat)gy size:(CGFloat)gearD lineWidth:(CGFloat)lw color:(DgColor)c {
    if (!cg) return;
    CGContextSaveGState(cg);
    CGContextSetStrokeColorWithColor(cg, DgUIColor(c).CGColor);
    CGContextSetFillColorWithColor(cg, DgUIColor(c).CGColor);
    CGContextSetLineCap(cg, kCGLineCapRound);
    CGContextSetLineJoin(cg, kCGLineJoinRound);
    CGFloat R = gearD / 2.0f;
    CGFloat bodyR = R * 0.72f;
    CGContextSetLineWidth(cg, lw);
    CGContextAddEllipseInRect(cg, DgB(gx - bodyR, gy - bodyR, bodyR * 2.0f, bodyR * 2.0f));
    CGContextStrokePath(cg);
    CGContextSetLineWidth(cg, R * 0.26f); // 齿厚就近图标笔画比例；径向 8 齿
    for (int i = 0; i < 8; i++) {
        double a = i * M_PI / 4.0;
        CGFloat ca = (CGFloat)cos(a), sa = (CGFloat)sin(a);
        CGContextMoveToPoint(cg, gx + ca * (bodyR - R * 0.12f), gy + sa * (bodyR - R * 0.12f));
        CGContextAddLineToPoint(cg, gx + ca * R, gy + sa * R);
    }
    CGContextStrokePath(cg);
    CGContextSetLineWidth(cg, lw);
    CGFloat hubR = R * 0.28f;
    CGContextAddEllipseInRect(cg, DgB(gx - hubR, gy - hubR, hubR * 2.0f, hubR * 2.0f));
    CGContextStrokePath(cg);
    CGContextRestoreGState(cg);
}

// [A27] 快捷四图标行：源码取证 ClassicNavigateBar.java:1476-1533（v2.7.0 / v2.7.1，THEME / FONT /
// SCALE / REFRESH 四颗）。侧栏内四槽等分、间距 8pt、图标 16pt、命中 24pt；玻璃底极淡（现有 ui.card +
// 低 alpha，不新增描边）。hit 不自行实现功能：发 NSNotification，object=@(0..3)，宿主接线由父分区落。
- (void)dgDrawQuickActions:(CGRect)side settingsY:(CGFloat)settingsY {
    DgUi *ui = self.ui;
    DgContext *ctx = ui.ctx;
    CGFloat cardW = [self dgCardW];
    CGFloat gap = [self dgPt:8.0f];
    // UI-5 仿网易云左下角：四图标外框增大到 38pt、图标 24pt；四槽等分、图标在槽内水平/垂直居中
    // （命中盒与图标圆心都取 slotW/hitD 中线），线宽随图标加粗一档。
    CGFloat hitD = [self dgPt:38.0f];
    CGFloat iconD = [self dgPt:24.0f];
    CGFloat innerX = side.origin.x + 6.0f;
    CGFloat innerW = cardW - 12.0f;
    CGFloat slotW = (innerW - 3.0f * gap) / 4.0f;
    CGFloat rowY = settingsY - hitD - gap;
    CGFloat lw = [self dgPt:1.6f];
    CGFloat slotR = [self dgPt:13.0f];
    // B1：图标配色就近参考图——0 调色板浅蓝 / 1 AA 紫 / 2 主题蓝 / 3 刷新青绿。
    DgColor baseColors[4] = {
        DgC(0.36f, 0.75f, 0.98f, 1.0f),
        DgC(0.66f, 0.42f, 0.90f, 1.0f),
        DgC(0.22f, 0.52f, 0.98f, 1.0f),
        DgC(0.22f, 0.80f, 0.62f, 1.0f)
    };

    for (NSInteger i = 0; i < 4; i++) {
        DgSpring qp;
        switch (i) {
            case 0: qp = self.quickPress0; break;
            case 1: qp = self.quickPress1; break;
            case 2: qp = self.quickPress2; break;
            default: qp = self.quickPress3; break;
        }
        // R27 S3：按压反馈明确化——缩放地板 0.88（1 - 0.12），回弹走既有弹簧 step(0,dt) 动画，
        // 不是点一下突然跳变；按压高亮 = 淡填充 + 高亮描边（描边用 G2 定稿线宽 0.8pt）。
        CGFloat press = MIN(1.0f, fabs(qp.x));
        CGFloat k = 1.0f - 0.12f * press;
        CGRect hit = DgB(innerX + i * (slotW + gap) + (slotW - hitD) / 2.0f, rowY, hitD, hitD);
        CGRect b = DgScaled(hit, k);
        if (press > 0.02f) {
            [ui card:b color:DgColorA(DgCardHover, 0.20f * press) radius:slotR];
            DgColor hl = DgC(1.0f, 1.0f, 1.0f, 0.55f * press);
            [ctx drawShape:b style:DgShapeBorder(DgColorTransparent, slotR, [self dgPt:0.8f], hl)];
        }
        CGFloat cx = CGRectGetMidX(b);
        CGFloat cy = CGRectGetMidY(b);
        DgColor iconColor = DgSidebarMix(baseColors[i], DgTextPrimary, press * 0.45f);
        [self dgDrawQuickIcon:i ctx:ctx cx:cx cy:cy size:iconD * k lineWidth:lw color:iconColor];

        __weak typeof(self) wself = self;
        NSInteger idx = i;
        [ui addHit:hit key:nil action:^{
            __strong typeof(wself) self = wself; if (!self) return;
            switch (idx) { // 对照源码 272 行 settingsPress.v -= 7f
                case 0: { DgSpring q = self.quickPress0; q.v -= 7.0f; self.quickPress0 = q; break; }
                case 1: { DgSpring q = self.quickPress1; q.v -= 7.0f; self.quickPress1 = q; break; }
                case 2: { DgSpring q = self.quickPress2; q.v -= 7.0f; self.quickPress2 = q; break; }
                default: { DgSpring q = self.quickPress3; q.v -= 7.0f; self.quickPress3 = q; break; }
            }
            [[NSNotificationCenter defaultCenter] postNotificationName:CalenorDangoSidebarQuickActionNotification
                                                                object:@(idx)];
        }];
    }
}

// [A27] 四槽矢量自绘（禁字体字形；idx=1 的 "AA" 为规格允许的 latin 字标）。
// 用户定稿顺序：0=调色板 1=AA 2=主题 3=刷新（原 idx2「分享」换成「主题」）。
- (void)dgDrawQuickIcon:(NSInteger)idx ctx:(DgContext *)ctx cx:(CGFloat)cx cy:(CGFloat)cy
                   size:(CGFloat)size lineWidth:(CGFloat)lw color:(DgColor)c {
    CGContextRef cg = ctx.cg;
    if (!cg) return;
    CGFloat R = size / 2.0f;

    if (idx == 1) {
        // R27 S2：AA 字标与其余三枚线条图标视觉重量对齐：字号 0.66、Semibold。
        // R30 项15：走双向居中原语，水平/垂直中线一次定位（旧版手减 0.39、手算 w/2 双口径）。
        CGFloat aaSize = size * 0.66f;
        [self.ui text:@"AA" cx:cx cy:cy size:aaSize color:c font:DgFontSemibold];
        return;
    }

    CGContextSaveGState(cg);
    CGContextSetStrokeColorWithColor(cg, DgUIColor(c).CGColor);
    CGContextSetFillColorWithColor(cg, DgUIColor(c).CGColor);
    CGContextSetLineCap(cg, kCGLineCapRound);
    CGContextSetLineJoin(cg, kCGLineJoinRound);

    if (idx == 0) { // 调色板：圆环 + 三点（R27 S2：环 0.76R、点 0.115R，线宽与其余图标一致）
        CGContextSetLineWidth(cg, lw);
        CGContextAddEllipseInRect(cg, DgB(cx - R * 0.76f, cy - R * 0.76f, R * 1.52f, R * 1.52f));
        CGContextStrokePath(cg);
        for (int d = 0; d < 3; d++) {
            double a = d * 2.1 - M_PI / 2.0;
            CGFloat dx = cx + (CGFloat)cos(a) * R * 0.42f;
            CGFloat dy = cy + (CGFloat)sin(a) * R * 0.42f;
            CGContextAddEllipseInRect(cg, DgB(dx - R * 0.115f, dy - R * 0.115f, R * 0.23f, R * 0.23f));
            CGContextFillPath(cg);
        }
    } else if (idx == 2) { // 主题：圆环 + 右半实心（外观/明暗对比；用户定稿替换原「分享」图标）
        CGFloat r = R * 0.76f;
        CGContextSetLineWidth(cg, lw);
        CGContextAddEllipseInRect(cg, DgB(cx - r, cy - r, r * 2.0f, r * 2.0f));
        CGContextStrokePath(cg);
        // 右半圆实心：从正上方顺时针到正下方
        CGContextMoveToPoint(cg, cx, cy - r);
        CGContextAddArc(cg, cx, cy, r, -M_PI / 2.0, M_PI / 2.0, NO);
        CGContextClosePath(cg);
        CGContextFillPath(cg);
    } else { // 循环箭头：缺口圆弧 + 箭头头（R27 S2：箭头头 0.22R，与环比例干净利落）
        // R30 项15：环半径与调色板/主题统一为 0.76R（原 0.74R，四枚图标外廓不一致）。
        CGFloat r = R * 0.76f;
        CGContextSetLineWidth(cg, lw);
        CGContextAddArc(cg, cx, cy, r, M_PI * 0.25f, M_PI * 1.75f, NO);
        CGContextStrokePath(cg);
        double ea = M_PI * 1.75;
        CGFloat ex = cx + (CGFloat)cos(ea) * r;
        CGFloat ey = cy + (CGFloat)sin(ea) * r;
        CGContextMoveToPoint(cg, ex - R * 0.22f, ey - R * 0.02f);
        CGContextAddLineToPoint(cg, ex, ey);
        CGContextAddLineToPoint(cg, ex + R * 0.02f, ey - R * 0.22f);
        CGContextStrokePath(cg);
    }
    CGContextRestoreGState(cg);
}

// [MAP] Sidebar.kt:280-281 loggedIn(source: MusicSource): Boolean
// 平台差异：Calenor 仅网易云音源 → 恒等价 NeteaseApi.loggedIn；NativeAccounts.get(source) != null 分支不可达
- (BOOL)dgLoggedIn {
    return [DgAccount shared].loggedIn;
}

#pragma mark - 主绘制

// [MAP] Sidebar.kt:103-251 draw(side: LayoutBounds)
- (void)draw:(CGRect)side {
    DgContext *ctx = self.ui.ctx;
    DgScreenState *state = [DgScreenState shared];
    DgPage page = state.page;
    DgPlaylist *opened = state.opened;

    CGFloat cardW = [self dgCardW];

    // 【玻璃替换点 1/3】Sidebar.kt:106 ctx.drawGlass(side, Theme.GLASS_SIDEBAR)
    // A11：侧栏卡圆角；A23：卡片宽 214pt；双层质感之外层侧栏玻璃（DgGlassSidebar），禁描边（A11/A14）
    // R27 S10：外层导航卡与手机端内层嵌套面板共用同一个圆角常量 sideCorner（单源，不许两处各写一个）。
    CGFloat sideCorner = [self dgPt:20.0f];
    DgGlassStyle sideGlass = DgGlassSidebar;
    sideGlass.radius = sideCorner;
    // UI-4 侧栏通透：降磨砂 frost、压低兜底罩染 veil alpha、提亮 maxLuma、减淡白色 tint，
    // 让底图/背板能透过来；文字仍走既有 cy 垂直居中路径，未改动行高与命中盒。
    sideGlass.frost = 0.38f;
    sideGlass.maxLuma = 0.44f;
    sideGlass.tint = DgC(1.0f, 1.0f, 1.0f, 0.03f);
    sideGlass.fallback.a = 0.72f;
    CGRect sideCard = DgB(side.origin.x, side.origin.y, cardW, side.size.height);
    [ctx drawGlass:sideCard style:sideGlass material:1];

    // R21 B2：手机端在导航卡外再套一层 CG 描边/极淡填充面板，形成两层面板嵌套层次。
    // 仅复用既有颜色/圆角/描边形状能力，不新增材质、不调用新玻璃槽、不改 Theme.m；iPad 不进入。
    if (DgIsPhone()) {
        CGFloat nestGap = [self dgPt:5.0f];          // 外层与内层间隙 5pt
        CGFloat nestR = sideCorner;                  // R27 S10：与外层同一圆角常量
        CGRect outer = DgB(side.origin.x - nestGap, side.origin.y - nestGap,
                           cardW + nestGap * 2.0f, side.size.height + nestGap * 2.0f);
        [ctx drawShape:outer style:DgShape(DgColorA(DgCard, 0.25f), nestR)];
        [ctx drawShape:outer style:DgShapeBorder(DgColorTransparent, nestR, [self dgPt:1.25f],
                                                 DgColorA(DgTextTertiary, 0.35f))];
    }

    [self dgDrawSelectionPill:side];

    NSString *newKey = @"";
    BOOL hasNewTarget = NO;
    CGRect newTarget = CGRectZero;

    CGFloat x = side.origin.x + 12.0f;
    CGFloat iw = cardW - 24.0f;
    // F3/B7：手机端搜索胶囊再上移一档（顶部留白 12→8pt）；iPad 原值不变。
    CGFloat y = side.origin.y + (DgIsPhone() ? 8.0f : 12.0f);

    [self.menuKeys removeAllObjects];

    int64_t now = DgNowNanos();
    // [MAP] Sidebar.kt:116 dt：首帧 0.016s，之后钳制 0..0.05s（照源码，不重算）
    CGFloat dt = (self.frameNanos == 0L) ? 0.016f : MIN(0.05f, MAX(0.0f, (now - self.frameNanos) / 1e9f));
    self.frameNanos = now;

    [self dgStepMenu:dt];

    DgSpring sf = self.searchFocus; DgSpringStep(&sf, self.searchFocused ? 1.0f : 0.0f, dt); self.searchFocus = sf;
    DgSpring sp = self.searchPress; DgSpringStep(&sp, 0.0f, dt); self.searchPress = sp;
    DgSpring so = self.settingsOn; DgSpringStep(&so, page == DgPageSETTINGS ? 1.0f : 0.0f, dt); self.settingsOn = so;
    DgSpring sp2 = self.settingsPress; DgSpringStep(&sp2, 0.0f, dt); self.settingsPress = sp2;
    // [MAP 对照 Sidebar.kt:122 settingsPress.step(0,dt)] A27 四个快捷按压弹簧同模式 step(0, dt)
    DgSpring qp0 = self.quickPress0; DgSpringStep(&qp0, 0.0f, dt); self.quickPress0 = qp0;
    DgSpring qp1 = self.quickPress1; DgSpringStep(&qp1, 0.0f, dt); self.quickPress1 = qp1;
    DgSpring qp2 = self.quickPress2; DgSpringStep(&qp2, 0.0f, dt); self.quickPress2 = qp2;
    DgSpring qp3 = self.quickPress3; DgSpringStep(&qp3, 0.0f, dt); self.quickPress3 = qp3;

    BOOL hasMenuNow = [self menuVisible];
    CGRect menuNow = hasMenuNow ? [self dgMenuRect:side] : CGRectZero;

    // [MAP] Sidebar.kt:126-157 搜索框：放大镜 + 输入（点击区域固定，动画只改画出来的样子）
    // A11：搜索胶囊高 32pt、圆角 16pt、字号 14pt；聚焦鼓起 grow 动画与时序照源码 129-134 不变
    // R21 B7：手机端搜索胶囊收矮一档（32→28pt）、字号 14→13pt，露出更多封面；iPad 原值不变。
    CGFloat searchH = [self dgPt:DgIsPhone() ? 26.0f : 32.0f];
    CGFloat searchR = [self dgPt:16.0f];
    CGFloat searchFont = [self dgPt:DgIsPhone() ? 13.0f : 14.0f];
    // B8：搜索栏纳入下滑折叠链路——与头部标签同一 0..1 系数，只改 alpha/位移，不触发重排/新建对象。
    CGFloat collapse = self.screen.headerCollapse;
    CGFloat sy = y - collapse * 8.0f / self.dgScale;
    CGFloat searchAlpha = 1.0f - collapse;
    self.searchRect = DgB(x, y, iw, searchH);
    CGFloat f = self.searchFocus.x;
    CGFloat fc = MIN(1.0f, MAX(0.0f, f));
    CGFloat grow = f * 2.0f + self.searchPress.x * 3.0f;
    CGRect box = DgB(x - grow, sy - grow * 0.5f, iw + grow * 2.0f, searchH + grow);
    CGFloat br = searchR + grow * 0.5f;
    [ctx pushOpacity:searchAlpha];

    if (fc > 0.01f) {
        [ctx drawShape:DgExpand(box, 3.0f * fc, 3.0f * fc)
                 style:DgShape(DgColorA(DgRed, 0.12f * fc), br + 3.0f * fc)];
    }
    // R27 G1/S9：搜索栏改成 G1 设置块材质玻璃槽（毛玻璃 frost + 淡白描边 + 高光圈，宿主 material 4 落），
    // 不再用纯白/纯灰即时实心填充；槽边界随 grow 动画每帧重登记（与既有选中胶囊同路径）。
    DgGlassStyle searchBlock = DgGlassDefault();
    searchBlock.radius = br;
    [ctx drawGlass:box style:searchBlock material:CalenorThemeMaterialSettingsBlock];
    if (fc > 0.01f) {
        [ctx drawShape:box
                 style:DgShapeBorder(DgColorTransparent, br, 1.0f + 0.4f * fc, DgColorA(DgRed, DgRed.a * fc))];
    }
    DgColor glass = DgSidebarMix(DgTextSecondary, DgRed, fc);
    CGFloat my = sy - grow * 0.5f + (searchH + grow) / 2.0f;
    // R30 项14：文字垂直居中于胶囊中线 my；居中换算只在渲染层原语内做（旧版手减 searchFont*0.39，
    // 与内部叠加系数口径不一 → 文字贴胶囊底边）。
    [ctx drawShape:DgB(x + 11.0f, my - 6.0f, 9.0f, 9.0f)
             style:DgShapeBorder(DgColorTransparent, 4.5f, 1.4f, glass)];
    [ctx drawShape:DgB(x + 18.5f, my + 2.0f, 4.5f, 1.6f)
             style:DgShape(glass, 0.8f)];

    NSString *caret = (self.searchFocused && DgCaretVisible()) ? @"|" : @"";
    CGFloat maxW = DgRight(self.searchRect) - 10.0f - (x + 30.0f);

    if (self.searchText.length == 0) {
        CGFloat fade = MIN(1.0f, MAX(0.0f, 1.0f - fc * 1.3f));
        if (fade > 0.01f) {
            NSString *ph = DgI18nText(@"Search songs...");
            // R27 S9：省略号统一三个点（把 i18n 回退里的单字符 … 规范化为 ASCII 三点，保留中文文案）。
            ph = [ph stringByReplacingOccurrencesOfString:@"…" withString:@"..."];
            [self.ui text:[self.ui trim:ph maxW:maxW - 12.0f * fc size:searchFont]
                        x:x + 30.0f + 12.0f * fc cy:my size:searchFont
                     color:DgColorA(DgTextTertiary, DgTextTertiary.a * fade)];
        }
        if (caret.length > 0) {
            [self.ui text:caret x:x + 30.0f cy:my size:searchFont color:DgTextPrimary];
        }
    } else {
        NSMutableString *visible = [NSMutableString stringWithString:[self.searchText stringByAppendingString:caret]];
        while (visible.length > 1 && [self.ui width:visible size:searchFont] > maxW) {
            // [MAP] Sidebar.kt:150 太长时显示末尾（substring(1) 逐字去头）
            [visible deleteCharactersInRange:NSMakeRange(0, 1)];
        }
        [self.ui text:visible x:x + 30.0f cy:my size:searchFont color:DgTextPrimary];
    }
    [ctx popOpacity];

    {
        __weak typeof(self) wself = self;
        // [MAP] Sidebar.kt:153-156 ui.hits += searchRect to {...}（命中区域 = searchRect，与源码一致）
        [self.ui addHit:self.searchRect key:@"sidebar.search" action:^{
            __strong typeof(wself) self = wself; if (!self) return;
            if (!self.searchFocused) { DgSpring sp = self.searchPress; sp.v -= 6.0f; self.searchPress = sp; }
            self.searchFocused = YES;
        }];
    }
    y += 42.0f; // [MAP] Sidebar.kt:157 y += 42f（源码间距照保留）

    // [MAP] Sidebar.kt:178 section("DANGO MUSIC") —— 源码此处为原始字符串，未经 I18n
    // A15：品牌标文案替换源码 "DANGO MUSIC"；A11：字号 14pt；B15：latin 字重 InterDisplay-Bold。
    // R27 S8：主页品牌标定稿 "CALENOR MUSIC"（全大写、无中文）；分区标题「发现音乐 / 我的音乐」保持不变。
    [self.ui text:@"CALENOR MUSIC" x:x + 2.0f y:y size:[self dgPt:14.0f] color:DgTextTertiary font:DgFontDisplay];
    y += 16.0f;

    // ========================================================================
    // [MAP] Sidebar.kt:179-194 源码导航段（Home / DISCOVER·Charts·Now Playing·Party /
    // CloudDrives.entry / MY PLAYLISTS 分区与歌单列表）—— 被 A9 用户显式导航集整体取代；
    // 映射表第 3 节登记被替换源码行段、入口/动作映射、D-NAV 无后端入口与选中态规则。
    // ========================================================================

    // ---- R30 项18：删除「发现音乐」分区小标题（原 dgSection:@"发现音乐" 绘制整行移除）。
    // 保留源码 section 的 16pt 行高递进，避免下方导航行整体上窜、与「我的音乐」分区节奏不一致。
    y += 16.0f;

    // ⓪推荐歌单 → go:DgPageHOME（R110：用户要求主页推荐歌单成为显式导航项；切换回来会刷新）
    {
        __weak typeof(self) wself = self;
        [self dgNavTargetKey:nil glyph:@"★" label:@"推荐歌单" active:page == DgPageHOME redIcon:NO
                        side:side yRef:&y newKey:&newKey newTarget:&newTarget action:^{
            __strong typeof(wself) self = wself; if (!self) return;
            [self.screen go:DgPageHOME];
        }];
    }
    // ①排行榜 → go:DgPageCHARTS（就近源码 181 行 Charts nav 语义与图标 ▤）
    {
        __weak typeof(self) wself = self;
        [self dgNavTargetKey:nil glyph:@"▤" label:@"排行榜" active:page == DgPageCHARTS redIcon:NO
                        side:side yRef:&y newKey:&newKey newTarget:&newTarget action:^{
            __strong typeof(wself) self = wself; if (!self) return;
            [self.screen go:DgPageCHARTS];
        }];
    }
    // ②主页热搜 → go:DgPageSEARCH（源码无对应 nav；图标 ☰ 为就近选择，登记映射表）
    {
        __weak typeof(self) wself = self;
        [self dgNavTargetKey:nil glyph:@"☰" label:@"主页热搜" active:page == DgPageSEARCH redIcon:NO
                        side:side yRef:&y newKey:&newKey newTarget:&newTarget action:^{
            __strong typeof(wself) self = wself; if (!self) return;
            [self.screen go:DgPageSEARCH];
        }];
    }
    // ③私人FM → openPlaylist:fmPlaylist from:nil；选中：page==PLAYLIST 且 opened.pid==DgFMID
    BOOL onFm = (page == DgPagePLAYLIST && opened != nil && opened.pid == DgFMID);
    {
        __weak typeof(self) wself = self;
        NSString *key = [NSString stringWithFormat:@"pl:%lld", DgFMID];
        [self dgNavTargetKey:key glyph:@"♫" label:@"私人FM" active:onFm redIcon:NO
                        side:side yRef:&y newKey:&newKey newTarget:&newTarget action:^{
            __strong typeof(wself) self = wself; if (!self) return;
            DgPlaylist *pl = [DgLibrary shared].fmPlaylist;
            if (pl) [self.screen openPlaylist:pl from:nil];
        }];
    }
    // ④私人漫游 → R51：打开 R26 同款“模式选择页”（3 核心模式 + 17 场景），不再打开普通歌单列表。
    BOOL onRoam = (page == DgPageROAM);
    {
        __weak typeof(self) wself = self;
        [self dgNavTargetKey:@"roam:modes" glyph:@"✈" label:@"私人漫游" active:onRoam redIcon:NO
                        side:side yRef:&y newKey:&newKey newTarget:&newTarget action:^{
            __strong typeof(wself) self = wself; if (!self) return;
            [self.screen go:DgPageROAM];
        }];
    }
    // ⑤播客 → 无后端：showStatus（D-NAV）；无选中态
    {
        __weak typeof(self) wself = self;
        [self dgNavTargetKey:nil glyph:@"◉" label:@"播客" active:NO redIcon:NO
                        side:side yRef:&y newKey:&newKey newTarget:&newTarget action:^{
            __strong typeof(wself) self = wself; if (!self) return;
            [[DgLibrary shared] showStatus:@"播客：暂无后端支持（D-NAV）"];
        }];
    }

    y += 4.0f; // [MAP] Sidebar.kt:193 y += 4f（源码两个分区之间的间距照保留）

    // ---- A9 分区「我的音乐」----
    [self dgSection:@"我的音乐" x:x yRef:&y];

    // ⑥账号歌单 → openPlaylistLibrary:YES；选中：page==DgPageOWNED（覆盖项①语义保留，见映射表）
    {
        __weak typeof(self) wself = self;
        [self dgNavTargetKey:nil glyph:@"≡" label:@"账号歌单" active:page == DgPageOWNED redIcon:NO
                        side:side yRef:&y newKey:&newKey newTarget:&newTarget action:^{
            __strong typeof(wself) self = wself; if (!self) return;
            [self.screen openPlaylistLibrary:YES];
        }];
    }
    // ⑦收藏歌单 → openPlaylistLibrary:NO；选中：page==DgPageCOLLECTED
    {
        __weak typeof(self) wself = self;
        [self dgNavTargetKey:nil glyph:@"♥" label:@"收藏歌单" active:page == DgPageCOLLECTED redIcon:NO
                        side:side yRef:&y newKey:&newKey newTarget:&newTarget action:^{
            __strong typeof(wself) self = wself; if (!self) return;
            [self.screen openPlaylistLibrary:NO];
        }];
    }
    // ⑧最近播放 → openPlaylist:recentPlaylist from:nil；选中：opened.pid==DgRecentID
    BOOL onRecent = (page == DgPagePLAYLIST && opened != nil && opened.pid == DgRecentID);
    {
        __weak typeof(self) wself = self;
        NSString *key = [NSString stringWithFormat:@"pl:%lld", DgRecentID];
        [self dgNavTargetKey:key glyph:@"↻" label:@"最近播放" active:onRecent redIcon:NO
                        side:side yRef:&y newKey:&newKey newTarget:&newTarget action:^{
            __strong typeof(wself) self = wself; if (!self) return;
            DgPlaylist *pl = [DgLibrary shared].recentPlaylist;
            if (pl) [self.screen openPlaylist:pl from:nil];
        }];
    }
    // ⑨本地 → 无后端：showStatus（D-NAV）
    {
        __weak typeof(self) wself = self;
        [self dgNavTargetKey:nil glyph:@"◫" label:@"本地"
                        active:(page == DgPagePLAYLIST && opened != nil && opened.pid == DgLocalID) redIcon:NO
                        side:side yRef:&y newKey:&newKey newTarget:&newTarget action:^{
            __strong typeof(wself) self = wself; if (!self) return;
            // -37 J11/G1：本地入口接线（B19-7 登记后首次实施）；与 FM/漫游同 openPlaylist:from: 机制
            DgPlaylist *pl = [[DgLibrary shared] localPlaylist];
            if (pl) [self.screen openPlaylist:pl from:nil];
        }];
    }
    // ⑩云盘 → 无后端：showStatus（D-NAV；源码 188-192 CloudDrives.entry nav 整段省略，见 D3）
    {
        __weak typeof(self) wself = self;
        [self dgNavTargetKey:nil glyph:@"☁" label:@"云盘" active:NO redIcon:NO
                        side:side yRef:&y newKey:&newKey newTarget:&newTarget action:^{
            __strong typeof(wself) self = wself; if (!self) return;
            [[DgLibrary shared] showStatus:@"云盘：暂无后端支持（D-NAV）"];
        }];
    }

    // [MAP] Sidebar.kt:197-199 列表几何保留：listArea 接口（Internal.h readonly）仍按源码公式赋值；
    // A9 后列表区只有上述固定导航行，不逐行滚动渲染；scroll/scrollPos 状态与 scrollBy: 接口保留对照。
    CGFloat rowH = 30.0f;
    // -38 V4/D-FOOTER-AVOID：footer 栈动态读 barRect 避让（悬浮底栏为源码外覆盖）；
    // 栈自底向上：设置胶囊 35 → gap8 → 快捷行 24 → gap8 → 账号行 40；listArea 扣到栈顶。
    CGFloat barTop = self.screen.barRect.size.height > 0 ? self.screen.barRect.origin.y : (DgBottom(side) - 96.0f);
    // R27 S7：footer 栈统一走 pt 锚定（dgPt）。原实现栈高/间隙用源码原始单位（35/24/40/8/4），
    // 而各元素可见高度走 dgPt 换算，scale≠1 时 band 中线与卡片中线错开（根因见最终报告 §S7）。
    // R27 S1：快捷行 band 与四图标外框同高 30pt；R27 S4：账号行与快捷行间隙 8→4pt（账号行上移）。
    CGFloat footerGapBar = [self dgPt:4.0f];
    CGFloat settingsH   = [self dgPt:35.0f];
    CGFloat quickH       = [self dgPt:38.0f]; // UI-5：快捷行随图标外框 30→38pt 加高
    CGFloat accountH     = [self dgPt:40.0f];
    CGFloat rowGap       = [self dgPt:6.0f];  // UI-5：设置/快捷行间隙 8→6pt，收紧紧凑排版
    CGFloat accountGap  = [self dgPt:2.0f];   // UI-5：账号行上移，与快捷行间隙 4→2pt
    CGFloat settingsY = barTop - footerGapBar - settingsH;
    CGFloat quickY    = settingsY - rowGap - quickH;
    CGFloat accountY  = quickY - accountGap - accountH;
    self.listArea = DgB(side.origin.x + 6.0f, y, cardW - 12.0f, accountY - accountGap - y);
    self.settingsRect = DgB(side.origin.x + 6.0f, settingsY, cardW - 12.0f, settingsH);
    self.quickRect = DgB(side.origin.x + 6.0f, quickY, cardW - 12.0f, quickH);
    self.accountRect = DgB(side.origin.x + 6.0f, accountY, cardW - 12.0f, accountH);
    int rows = MAX(1, (int)(self.listArea.size.height / rowH));
    self.scroll = MIN(self.scroll, MAX(0, 0 - rows)); // 对应源码 202 行 list.size=0 的上界钳制
    if (self.scroll < 0) self.scroll = 0;
    self.scrollPos = [self.ui easeScroll:self.scrollPos target:self.scroll snapRows:rows * 3];

    // [MAP] Sidebar.kt:242-243 设置按钮（被音源菜单盖住时不画）；v1.7.5 drawSettingsButton 多 page 参数
    // R27 S7：设置块高复用 footer 栈的 settingsH（同一 pt 锚定值），不再另声明一份。
    // -38 V4：settingsY 已由 footer 栈动态计算（barRect 避让），不再锚 side.bottom
    if (!hasMenuNow || menuNow.origin.y > settingsY + settingsH) {
        // A27：快捷四图标行位于设置胶囊上方；菜单盖住设置时一并不画（对照源码 243 行设置按钮可见性）
        [self dgDrawQuickActions:side settingsY:settingsY];
        // R27 S7：按钮块 frame 与 settingsRect 同一内边距（x=side.x+6、宽 cardW-12），不再左右各缩 6pt。
        [self dgDrawSettingsButtonX:(side.origin.x + 6.0f) iw:(cardW - 12.0f) by:settingsY page:page];
    }

    [self dgDrawAccount:side y:accountY]; // -38 V4 重锚

    if (hasMenuNow) {
        [self dgDrawSourceMenu:side menu:[self dgMenuRect:side]];
    }

    // [MAP] Sidebar.kt:249-250 下一帧选中块往这里动
    self.selKey = newKey;
    self.hasSelTarget = hasNewTarget;
    self.selTarget = newTarget;
}

// [MAP] Sidebar.kt:253-275 drawSettingsButton(x: Float, iw: Float, by: Float, page: Page)
// v1.7.5 签名比 1.7.6 多 page 参数；函数体不使用 page（与源码一致，参数仅透传对照）
// A7/A11：设置胶囊高 35pt、圆角 10pt、字号 18pt（比导航行 17pt 大一档）；按压缩放 k 弹簧照源码 258-259 不变
- (void)dgDrawSettingsButtonX:(CGFloat)x iw:(CGFloat)iw by:(CGFloat)by page:(DgPage)page {
    DgContext *ctx = self.ui.ctx;
    (void)page;
    CGFloat sbH = [self dgPt:35.0f];
    CGFloat sbR = [self dgPt:10.0f];
    CGFloat settingsSize = [self dgPt:18.0f];
    CGRect sb = DgB(x, by, iw, sbH);
    CGFloat o = MIN(1.0f, MAX(0.0f, self.settingsOn.x));
    CGFloat k = 1.0f + self.settingsPress.x * 0.12f;
    CGRect b = DgB(sb.origin.x + sb.size.width * (1.0f - k) / 2.0f,
                   sb.origin.y + sb.size.height * (1.0f - k) / 2.0f,
                   sb.size.width * k, sb.size.height * k);
    // R27 S7/G1：设置块改走 G1 设置块材质玻璃槽（毛玻璃 frost + 淡白描边 0.8pt + 高光圈，宿主 material 4），
    // 不再是 DgCard 即时实心形状；块 frame 与 settingsRect 同一 x/宽/高（由调用方对齐），齿轮与文字
    // 垂直居中于 b 的中线，不再按原始单位另算一套高度（根因见最终报告 §S7）。
    DgGlassStyle blockGlass = DgGlassDefault();
    blockGlass.radius = sbR * k;
    [ctx drawGlass:b style:blockGlass material:CalenorThemeMaterialSettingsBlock];
    if ([self.ui hover:sb]) {
        [ctx drawShape:b style:DgShape(DgColorA(DgCardHover, 0.6f), sbR * k)];
    }
    if (o > 0.01f) {
        [ctx drawShape:b style:DgShape(DgColorA(DgRed, 0.12f * o), sbR * k)];
        [ctx drawShape:b
                 style:DgShapeBorder(DgColorTransparent, sbR * k, 1.0f, DgColorA(DgRed, 0.6f * o))];
    }
    DgColor sCol = DgSidebarMix(DgTextPrimary, DgRed, o);
    NSString *sLabel = DgI18nText(@"Settings");
    CGFloat size = settingsSize * k;
    // [B14] 齿轮 + 文字作为整体水平居中；R27 S7：齿轮直径/齿距一并 pt 锚定（原 14.0/6.0 原始单位），
    // 与字号同一套单位；垂直居中于胶囊中线 cy。
    CGFloat textW = [self.ui width:sLabel size:size font:DgFontSemibold];
    CGFloat gearD = [self dgPt:14.0f] * k;
    CGFloat gearGap = [self dgPt:6.0f] * k;
    CGFloat groupW = gearD + gearGap + textW;
    CGFloat groupX = b.origin.x + (b.size.width - groupW) / 2.0f;
    CGFloat cy = b.origin.y + b.size.height / 2.0f;
    [self dgDrawGear:ctx.cg cx:groupX + gearD / 2.0f cy:cy size:gearD lineWidth:[self dgPt:1.2f] color:sCol];
    [self.ui text:sLabel x:groupX + gearD + gearGap cy:cy size:size color:sCol font:DgFontSemibold];
    {
        __weak typeof(self) wself = self;
        [self.ui addHit:sb key:nil action:^{
            __strong typeof(wself) self = wself; if (!self) return;
            DgSpring sp = self.settingsPress; sp.v -= 7.0f; self.settingsPress = sp;
            [self.screen toggleSettings];
        }];
    }
}

// [MAP] Sidebar.kt:284-328 drawAccount(side: LayoutBounds)
- (void)dgDrawAccount:(CGRect)side y:(CGFloat)accountY {
    DgUi *ui = self.ui;
    DgContext *ctx = ui.ctx;
    CGFloat cardW = [self dgCardW];
    // R27 S7：账号行高度随 footer 栈统一 pt 锚定。
    CGFloat ubH = [self dgPt:40.0f];
    CGRect ub = DgB(side.origin.x + 6.0f, accountY, cardW - 12.0f, ubH);
    CGFloat ubR = [self dgPt:10.0f];
    // R30 项17：删除账号行名字后面的白色磨砂玻璃块（原 accBlock 玻璃槽整段移除；头像占位与 hover 高亮保留）。

    // B3：头像直径 34pt；R27 S5：圆角取直径 0.28（柔圆角，不再纯直角/整圆），垂直居中于账号行。
    CGFloat avD = [self dgPt:34.0f];
    CGFloat avR = avD * 0.28f;
    CGRect av = DgB(ub.origin.x + 6.0f, ub.origin.y + (ubH - avD) / 2.0f, avD, avD);

    // B3：账号名右侧的「网易云」胶囊删除（入口由设置页另建，见最终报告「待主控接线」）；
    // 名字占满头像右侧剩余宽度，不再被胶囊挤压截断。chipRect 保持 CGRectZero 供菜单几何兜底。
    self.chipRect = CGRectZero;

    CGFloat nameSize = [self dgPt:12.0f];
    // R30 项16：名字垂直居中于账号行中线（旧版按行高算 top 再叠内部 0.39，整体偏下）。
    CGFloat nameCy = ub.origin.y + ubH / 2.0f;
    // R27 S6：品牌紫（紫→粉渐变受限于文字规格只支持单色，见报告「需要用户确认」）；字重加一档 Semibold。
    DgColor nameColor = DgC(0.43f, 0.27f, 0.74f, 1.0f);
    CGFloat textW = DgRight(ub) - 8.0f - (DgRight(av) + 10.0f);

    // R27 S5：头像统一走圆角裁剪（图片路径原先直接 drawImage 出纯直角）；占位色块同圆角。
    CGContextRef cg = ctx.cg;
    CGContextSaveGState(cg);
    CGPathRef avPath = CGPathCreateWithRoundedRect(av, avR, avR, NULL);
    CGContextAddPath(cg, avPath);
    CGContextClip(cg);
    CGPathRelease(avPath);

    if ([self dgLoggedIn]) {
        // [MAP] Sidebar.kt:304-314 已登录：头像 + 昵称
        DgAccount *account = [DgAccount shared];
        NSString *aurl = account.avatarUrl;
        NSString *avatarKey = [NSString stringWithFormat:@"u:%@", account.userId]; // netease 分支
        UIImage *avatar = (aurl.length > 0) ? [DgCovers.shared get:avatarKey url:aurl] : nil;
        [ui drawCover:av tex:avatar radius:avR];

        NSString *who = account.nickname.length > 0 ? account.nickname : DgI18nText(@"Logged in");
        // [MAP] Sidebar.kt:310 badge = native && account.concept ? " · " + I18n.text("Lite") : ""
        // 平台差异：native 恒 NO → badge 恒空（概念版后缀不可达）
        NSString *badge = @"";
        CGFloat badgeW = (badge.length == 0) ? 0.0f : [ui width:badge size:nameSize font:DgFontSemibold];
        NSString *shown = [ui trim:who maxW:textW - badgeW size:nameSize font:DgFontSemibold];
        [ui text:shown x:DgRight(av) + 10.0f cy:nameCy size:nameSize color:nameColor font:DgFontSemibold];
        if (badge.length > 0) {
            [ui text:badge x:DgRight(av) + 10.0f + [ui width:shown size:nameSize font:DgFontSemibold] cy:nameCy
                 size:nameSize color:DgTextSecondary];
        }
    } else {
        // [MAP] Sidebar.kt:317-327 没登录：只有头像 + "登录"这一块是按钮，不是整行
        NSString *label = [ui trim:DgI18nText(@"Log in") maxW:textW size:nameSize font:DgFontSemibold];
        CGFloat chipRight = DgRight(ub);
        CGFloat lbW = MIN(chipRight - 6.0f,
                           DgRight(av) + 10.0f + [ui width:label size:nameSize font:DgFontSemibold] + 10.0f)
                      - (ub.origin.x + 2.0f);
        CGRect lb = DgB(ub.origin.x + 2.0f, ub.origin.y + (ubH - [self dgPt:34.0f]) / 2.0f, lbW, [self dgPt:34.0f]);
        if ([ui hover:lb]) [ui card:lb color:DgColorA(DgCardHover, 0.6f) radius:ubR];
        [ui.ctx drawShape:av style:DgShape(DgTrackColor, avR)];
        [ui icon:@"?" cx:av.origin.x + avD / 2.0f cy:av.origin.y + avD / 2.0f size:[self dgPt:12.0f] color:DgTextSecondary];
        [ui text:label x:DgRight(av) + 10.0f cy:nameCy size:nameSize color:DgRed font:DgFontSemibold];
        {
            __weak typeof(self) wself = self;
            [ui addHit:lb key:nil action:^{
                __strong typeof(wself) self = wself; if (!self) return;
                self.menuOpen = NO;
                [self.screen.login open]; // [MAP] Sidebar.kt:325 screen.login.open()
            }];
        }
    }
    CGContextRestoreGState(cg);

    // R32 C1：构建指纹 8pt 低 alpha 页脚小字（账号行底部），截图即可确认设备实际加载的 dylib。
    CGFloat fpSize = [self dgPt:8.0f];
    CGFloat fpCy = ub.origin.y + ubH - 5.0f;
    [ui text:@"R119·REVIEW" x:ub.origin.x + 6.0f cy:fpCy size:fpSize
        color:DgColorA(DgTextSecondary, 0.5) font:DgFontRegular];
}

// [MAP] Sidebar.kt:331-334 menuTop(side: LayoutBounds): Float
// 菜单高度：音源数 * 行高 + 已登录时的分隔线和"退出登录"；Calenor 音源数恒 1
- (CGFloat)dgMenuTop:(CGRect)side {
    NSUInteger sourceCount = 1; // MusicSource.values() 单音源（差异点）
    CGFloat h = 8.0f + sourceCount * 30.0f + ([self dgLoggedIn] ? 9.0f + 30.0f : 0.0f) + 8.0f;
    return DgBottom(side) - 46.0f - 6.0f - h;
}

// [MAP] Sidebar.kt:337-356 stepMenu(frameDt: Float)：菜单弹簧按 1/240 秒小步走（跳帧稳定）
- (void)dgStepMenu:(CGFloat)frameDt {
    CGFloat dt = frameDt;
    CGFloat target = self.menuOpen ? 1.0f : 0.0f;
    // 弹出：稍软、带一点回弹，纵向比横向更软；收起：更快，不回弹
    CGFloat kw = self.menuOpen ? 320.0f : 560.0f;
    CGFloat dw = self.menuOpen ? 23.0f : 48.0f;
    CGFloat kh = self.menuOpen ? 210.0f : 560.0f;
    CGFloat dh = self.menuOpen ? 16.0f : 48.0f;
    while (dt > 0.0f) {
        CGFloat step = MIN(dt, 1.0f / 240.0f);
        self.vw += ((target - self.sw) * kw - self.vw * dw) * step;
        self.sw += self.vw * step;
        self.vh += ((target - self.sh) * kh - self.vh * dh) * step;
        self.sh += self.vh * step;
        dt -= step;
    }
    if (!self.menuOpen && self.sw < 0.004f && self.sh < 0.004f) {
        self.sw = 0.0f; self.sh = 0.0f; self.vw = 0.0f; self.vh = 0.0f;
    }
}

// [MAP] Sidebar.kt:361-370 menuRect(side: LayoutBounds): LayoutBounds
// 菜单当前大小：从音源按钮（右下角对齐）长到完整菜单，冲过头时往左上多鼓出来一点
- (CGRect)dgMenuRect:(CGRect)side {
    CGFloat top = [self dgMenuTop:side];
    CGFloat cardW = [self dgCardW];
    CGRect full = DgB(side.origin.x + 6.0f, top, cardW - 12.0f,
                      DgBottom(side) - 46.0f - 6.0f - top);
    CGRect c = self.chipRect;
    CGFloat right = DgSidebarLerp(DgRight(c), DgRight(full), MIN(1.0f, MAX(0.0f, self.sw)));
    CGFloat bottom = DgSidebarLerp(DgBottom(c), DgBottom(full), MIN(1.0f, MAX(0.0f, self.sh)));
    CGFloat w = MAX(1.0f, DgSidebarLerp(c.size.width, full.size.width, self.sw));
    CGFloat h = MAX(1.0f, DgSidebarLerp(c.size.height, full.size.height, self.sh));
    return DgB(right - w, bottom - h, w, h);
}

// [MAP] Sidebar.kt:394-398 rowAt(rowY: Float): Pair<LayoutBounds, Float>
// 内容逐行淡入、从下往上浮起；index 通过指针回写（源码为闭包捕获的局部计数）
- (CGRect)dgRowAt:(CGFloat)rowY content:(CGFloat)content full:(CGRect)full
          itemH:(CGFloat)itemH indexRef:(NSInteger *)indexRef alphaOut:(CGFloat *)aOut {
    CGFloat a = MIN(1.0f, MAX(0.0f, content * 1.4f - *indexRef * 0.12f));
    (*indexRef)++;
    *aOut = a;
    return DgB(full.origin.x + 6.0f, rowY + (1.0f - a) * 8.0f, full.size.width - 12.0f, itemH - 2.0f);
}

// [MAP] Sidebar.kt:373-439 drawSourceMenu(side: LayoutBounds, menu: LayoutBounds)
- (void)dgDrawSourceMenu:(CGRect)side menu:(CGRect)menu {
    DgContext *ctx = self.ui.ctx;
    // 平台差异：MusicSource.values() 仅 NETEASE 一项；MusicSources.selected 恒 NETEASE → on 恒 YES
    NSArray<NSString *> *sourceLabels = @[@"NetEase"]; // 原始 label，绘制时再过 I18n.text
    BOOL canLogOut = [self dgLoggedIn];
    CGFloat cardW = [self dgCardW];
    CGRect full = DgB(side.origin.x + 6.0f, [self dgMenuTop:side], cardW - 12.0f, 0.0f);

    // [MAP] Sidebar.kt:381-384 液态玻璃底：圆角、斜面和折射跟着当前大小走，小的时候也不变形
    CGFloat r = MIN(14.0f, menu.size.height / 2.0f);
    CGFloat edge = MIN(12.0f, MIN(menu.size.width, menu.size.height) / 3.0f);
    DgGlassStyle menuGlass = DgSidebarMenuGlass();
    menuGlass.radius = r;
    menuGlass.bevel = edge;
    menuGlass.refraction = edge;
    // 【玻璃替换点 2/3】Sidebar.kt:383 ctx.drawGlass(menu, MENU_GLASS.copy(radius=r, bevel=edge, refraction=edge))
    [ctx drawGlass:menu style:menuGlass];
    [ctx drawShape:menu style:DgShapeBorder(DgColorTransparent, r, 1.0f, DgC(1.0f, 1.0f, 1.0f, 0.10f))];

    // [MAP] Sidebar.kt:387-389 内容在菜单长到一半以后逐行淡入；收起时一起淡出
    CGFloat content = MIN(1.0f, MAX(0.0f, (self.sh - 0.35f) / 0.5f));
    BOOL interactive = self.menuOpen && self.sh > 0.85f;
    if (interactive) [self.menuKeys addObject:@"sidebar.menu.body"];

    NSMutableArray<DgHit *> *hits = [NSMutableArray array];
    [self.ui beginClip:menu];

    CGFloat y = full.origin.y + 8.0f;
    NSInteger index = 0;
    const CGFloat itemH = 30.0f; // [MAP] Sidebar.kt:57 MENU_ITEM_H = 30f

    for (NSUInteger sIdx = 0; sIdx < sourceLabels.count; sIdx++) {
        NSString *sourceLabel = sourceLabels[sIdx];
        CGFloat a = 0.0f;
        CGRect row = [self dgRowAt:y content:content full:full itemH:itemH indexRef:&index alphaOut:&a];
        BOOL on = YES; // 当前音源恒 NETEASE（单音源）
        [ctx pushOpacity:a];
        if (on) {
            [self.ui card:row color:DgColorA(DgRed, 0.20f) radius:8.0f];
        } else if (interactive && [self.ui hover:row]) {
            [self.ui card:row color:DgCardHover radius:8.0f];
        }
        if ([self dgLoggedIn]) {
            [ctx drawShape:DgB(row.origin.x + 10.0f, row.origin.y + row.size.height / 2.0f - 3.0f, 6.0f, 6.0f)
                     style:DgShape(DgGreen, 3.0f)];
        }
        [self.ui text:DgI18nText(sourceLabel) x:row.origin.x + 24.0f y:row.origin.y + 9.0f size:12.0f
               color:on ? DgTextPrimary : DgTextSecondary font:on ? DgFontSemibold : DgFontMedium];
        [ctx popOpacity];

        if (interactive) {
            [self.menuKeys addObject:@"sidebar.menu.row"];
            DgHit *h = [DgHit new];
            h.bounds = row;
            h.key = @"sidebar.menu.row";
            __weak typeof(self) wself = self;
            h.action = ^{
                __strong typeof(wself) self = wself; if (!self) return;
                self.menuOpen = NO;
                [self.screen selectSource]; // [MAP] Sidebar.kt:412 screen.selectSource(s)；单音源仅刷新
            };
            [hits addObject:h];
        }
        y += itemH;
    }

    if (canLogOut) {
        CGFloat a0 = 0.0f;
        CGRect row0 = [self dgRowAt:y + 9.0f content:content full:full itemH:itemH indexRef:&index alphaOut:&a0];
        [ctx pushOpacity:a0];
        [ctx drawShape:DgB(full.origin.x + 12.0f, row0.origin.y - 5.0f, full.size.width - 24.0f, 1.0f)
                 style:DgShape(DgC(1.0f, 1.0f, 1.0f, 0.08f), 0.5f)];
        if (interactive && [self.ui hover:row0]) [self.ui card:row0 color:DgCardHover radius:8.0f];
        [self.ui text:DgI18nText(@"Log out") x:row0.origin.x + 24.0f y:row0.origin.y + 9.0f size:12.0f
               color:DgTextTertiary font:DgFontMedium];
        [ctx popOpacity];

        if (interactive) {
            [self.menuKeys addObject:@"sidebar.menu.row"];
            DgHit *h = [DgHit new];
            h.bounds = row0;
            h.key = @"sidebar.menu.row";
            __weak typeof(self) wself = self;
            h.action = ^{
                __strong typeof(wself) self = wself; if (!self) return;
                self.menuOpen = NO;
                @try {
                    // [MAP] Sidebar.kt:429 NeteaseApi.logout() / NativeAccounts.logout(current)
                    // 平台差异：NativeAccounts.logout 分支不可达；退出登录走 DgAccount.shared.logout
                    [[DgAccount shared] logout];
                    [[DgLibrary shared] refreshAll];
                } @catch (id e) {
                    [[DgLibrary shared] showStatus:DgI18nText(@"Unable to clear the saved login. Please try again.")];
                }
            };
            [hits addObject:h];
        }
    }
    [self.ui endClip];

    // [MAP] Sidebar.kt:437-438 菜单空白处也算菜单：点了不穿透到下面的歌单（点击排在最前面）
    if (interactive) {
        DgHit *body = [DgHit new];
        body.bounds = menu;
        body.key = @"sidebar.menu.body";
        body.action = ^{ /* 源码 to {}：空动作，仅吞掉点击 */ };
        [hits addObject:body];
    }
    if (hits.count > 0) {
        NSIndexSet *idx = [NSIndexSet indexSetWithIndexesInRange:NSMakeRange(0, hits.count)];
        [self.ui.hits insertObjects:hits atIndexes:idx];
    }
}

// [MAP] Sidebar.kt:442-479 drawSelectionPill(side: LayoutBounds)：侧栏选中块（用上一帧记下的选中行位置）
// A11：选中胶囊高 25pt、圆角 12pt、水平内缩 4pt；垂直位置仍由源码 pillTop/pillBot 果冻动画驱动，
// 胶囊高度固定 25pt、垂直居中于 (pillTop+pillBot)/2；内层选中玻璃 = DgGlassSelection，层次靠透明度差、禁描边。
- (void)dgDrawSelectionPill:(CGRect)side {
    DgContext *ctx = self.ui.ctx;
    int64_t now = DgNowMillis();

    if (self.hasSelTarget) {
        CGRect tgt = self.selTarget;
        if (self.pillAlpha < 0.02f || self.pillKey.length == 0) {
            self.pillTop = tgt.origin.y;
            self.pillBot = DgBottom(tgt);
            self.pillKey = self.selKey;
            self.pillAt = 0L;
        } else if (![self.selKey isEqualToString:self.pillKey]) {
            self.pillFromTop = self.pillTop;
            self.pillFromBot = self.pillBot;
            self.pillDown = tgt.origin.y > self.pillTop;
            self.pillAt = now;
            self.pillKey = self.selKey;
        }
        if (self.pillAt != 0L) {
            CGFloat e = (CGFloat)(now - self.pillAt);
            CGFloat pt = e / (self.pillDown ? 380.0f : 220.0f);
            CGFloat pb = e / (self.pillDown ? 220.0f : 380.0f);
            self.pillTop = self.pillFromTop + (tgt.origin.y - self.pillFromTop) * [self.ui easeOut:pt];
            self.pillBot = self.pillFromBot + (DgBottom(tgt) - self.pillFromBot) * [self.ui easeOut:pb];
            if (pt >= 1.0f && pb >= 1.0f) self.pillAt = 0L;
        } else {
            self.pillTop = tgt.origin.y;
            self.pillBot = DgBottom(tgt);
        }
        self.pillAlpha = MIN(1.0f, self.pillAlpha + self.ui.frameDt / 120.0f);
    } else {
        self.pillAlpha = MAX(0.0f, self.pillAlpha - self.ui.frameDt / 120.0f);
        if (self.pillAlpha <= 0.0f) self.pillKey = @"";
    }

    if (self.pillAlpha > 0.01f && self.pillBot - self.pillTop > 2.0f) {
        [ctx pushOpacity:self.pillAlpha];
        CGFloat pillH = [self dgPt:25.0f];
        CGFloat pillR = [self dgPt:12.0f];
        CGFloat insetX = [self dgPt:4.0f];
        CGFloat cardW = [self dgCardW];
        CGFloat midY = (self.pillTop + self.pillBot) / 2.0f;
        DgGlassStyle selGlass = DgGlassSelection;
        selGlass.radius = pillR;
        // 【玻璃替换点 3/3】Sidebar.kt:476 ui.ctx.drawGlass(..., Theme.GLASS_SELECTION)
        CGRect pill = DgB(side.origin.x + 6.0f + insetX, midY - pillH / 2.0f,
                          cardW - 12.0f - 2.0f * insetX, pillH);
        [ctx drawGlass:pill style:selGlass material:2];
        [ctx popOpacity];
    }
}

#pragma mark - 键盘输入等价（iOS 无硬件键盘；接口见 Internal.h:66-68）

// [MAP] Sidebar.kt:501 Keys.isAllowedChar(typedChar)：c != '§' && c >= ' ' && c != '\u007f'
static BOOL DgSidebarIsAllowedChar(unichar c) {
    return c != 0xA7 && c >= ' ' && c != 0x7F;
}

// [MAP] Sidebar.kt:494 退格：searchText.dropLast(1)
- (void)backspaceSearch {
    if (!self.searchFocused) return; // 等价 keyTyped 中 !searchFocused → return false
    if (self.searchText.length > 0) {
        self.searchText = [self.searchText substringToIndex:self.searchText.length - 1];
    }
}

// [MAP] Sidebar.kt:500 Ctrl+A：searchText = ""（iOS 不可达；对外由 clearSearch 承接清空路径）
- (void)clearSearch {
    if (!self.searchFocused) return;
    self.searchText = @"";
}

// [MAP] Sidebar.kt:501 字符输入：searchText = (searchText + typedChar).take(80)；上限 80 照源码
- (void)appendSearchText:(NSString *)text {
    if (!self.searchFocused) return;
    NSString *s = [self.searchText stringByAppendingString:text];
    if (s.length > 80) s = [s substringToIndex:80]; // take(80)
    self.searchText = s;
}

// [MAP] Sidebar.kt:495-498 Ctrl+V：剪贴板 \r\n → 空格，take(80)
// 平台差异：iOS 无硬件键盘、无 ctrlDown，此分支不可达；函数保留以对应源码分支（UIPasteboard 等价 clipboard）
- (void)pasteSearchClipboardUnreachable {
    if (!self.searchFocused) return;
    NSString *clip = [UIPasteboard generalPasteboard].string ?: @"";
    clip = [[clip stringByReplacingOccurrencesOfString:@"\r\n" withString:@" "]
            stringByReplacingOccurrencesOfString:@"\r" withString:@" "];
    clip = [clip stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
    NSString *s = [self.searchText stringByAppendingString:clip];
    if (s.length > 80) s = [s substringToIndex:80];
    self.searchText = s;
}

// [MAP] Sidebar.kt:482-504 keyTyped(typedChar: Char, keyCode: Int): Boolean
// 平台差异：Internal.h 未暴露此公开方法；iOS 输入经 appendSearchText/backspaceSearch/clearSearch 桥接，
// ESC/回车由宿主触控等价触发 doSearch。私有保留以逐条对照源码分支；Ctrl+V / Ctrl+A 路径不可达。
- (BOOL)keyTyped:(unichar)ch keyCode:(int)keyCode {
    if (self.menuOpen && keyCode == DG_KEY_ESCAPE) {
        self.menuOpen = NO;
        return YES;
    }
    if (!self.searchFocused) return NO;

    if (keyCode == DG_KEY_ESCAPE) {
        self.searchFocused = NO;
    } else if (keyCode == DG_KEY_RETURN || keyCode == DG_KEY_NUMPADENTER) {
        DgSpring sp = self.searchPress; sp.v -= 6.0f; self.searchPress = sp;
        [self.screen doSearch];
    } else if (keyCode == DG_KEY_BACK) {
        [self backspaceSearch];
    } else if (NO && keyCode == DG_KEY_V) { // DangoClient.platform.ctrlDown 在 iOS 恒 NO（不可达）
        [self pasteSearchClipboardUnreachable];
    } else if (NO && keyCode == DG_KEY_A) { // Ctrl+A 不可达
        self.searchText = @"";
    } else if (DgSidebarIsAllowedChar(ch)) {
        [self appendSearchText:[NSString stringWithCharacters:&ch length:1]];
    }
    return YES;
}

@end
