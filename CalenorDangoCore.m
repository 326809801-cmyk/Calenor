// CalenorDangoCore.m — 共享渲染基础层实现（逐段对应原版 Kotlin，见头文件映射）
#import "CalenorDangoCore.h"
#import <time.h>
#import <sys/time.h>
#import <sys/utsname.h>
#import <stdlib.h>
#import <math.h>
#import <objc/runtime.h>
#import <UIKit/UIKit.h>

// ---------------------------------------------------------------- Color / 常量
const DgColor DgColorTransparent = {0,0,0,0};
const DgColor DgColorBlack = {0,0,0,1};
const DgShadow DgShadowNone = {{0,0,0,1},0,0,0,false};

NSString *const DgFontRegular  = @"Inter-Regular-cut.ttf";
NSString *const DgFontMedium   = @"Inter-Medium-cut.ttf";
NSString *const DgFontSemibold = @"Inter-SemiBold-cut.ttf";
NSString *const DgFontDisplay  = @"InterDisplay-Bold-cut.ttf";

// Theme.kt:21-34 语义色。【用户覆盖 A2·浅色强制】v1.7.5 源码无 light 分支（全仓 grep 核实）；
// 按用户指令取项目 CalenorTheme 浅色分支 Token 原值（CalenorTheme.m:94-99），不重新调色：
// labelColor #1B1D22 / secondary white.08 α.56 / tertiary α.36 / cardFill white α.55 / hairline white α.12。
// RED/ACCENT/GREEN/TRACK/SwitchOff/IconDisabled 为语义控制色，浅色分支无对应 Token，保留源码原值。
const DgColor DgTextPrimary   = {0.106f,0.114f,0.133f,1};      // CalenorTheme.labelColor 原值
const DgColor DgTextSecondary = {0.08f,0.08f,0.08f,0.78f};    // 与 Theme 同步：玻璃上仍可读
const DgColor DgTextTertiary  = {0.08f,0.08f,0.08f,0.56f};
const DgColor DgSwitchOff     = {0.47f,0.47f,0.50f,0.36f};
const DgColor DgTrackColor    = {0.47f,0.47f,0.50f,0.30f};
const DgColor DgCard          = {1,1,1,0.55f};                // cardFillColor 原值
const DgColor DgCardHover     = {1,1,1,0.55f};                // 浅色分支无独立 hover Token，取 cardFillColor 原值（登记）
const DgColor DgHairline      = {1,1,1,0.12f};                // hairlineColor 原值
const DgColor DgSeparator     = {1,1,1,0.12f};                // hairlineColor 原值
const DgColor DgIconDisabled  = {0.38f,0.38f,0.42f,1};
// Ui.kt:18 RED；Theme.kt:25-26 ACCENT/GREEN（hex 解析在 +initialize 等价处用函数）
const DgColor DgRed    = {1.0f, 0x37/255.0f, 0x5F/255.0f, 1};
const DgColor DgAccent = {0x0A/255.0f, 0x84/255.0f, 1.0f, 1};
const DgColor DgGreen  = {0x30/255.0f, 0xD1/255.0f, 0x58/255.0f, 1};

// Theme.kt:37-73 玻璃预设（数值逐项照搬）
const DgGlassStyle DgGlassWindow = {
    20, {0.10f,0.10f,0.13f,0.0f}, 0.30f, 1.45f, 0.85f, 22, 26, 0.30f, 1, // -43 R15：窗 tint wash α0.18→0；radius 30→20 单源
    {{0,0,0,0.30f},36,0,-10,false}, {0.957f,0.965f,0.980f,0.0f}
};
const DgGlassStyle DgGlassSidebar = {
    20, {1,1,1,0.05f}, 0.36f, 1.4f, 0.55f, 16, 18, 0.25f, 0.9f, // -42 R13 P1-6：radius 22→20 单源
    {{0,0,0,0.18f},18,0,-4,false}, {0.957f,0.965f,0.980f,0.88f}
};
const DgGlassStyle DgGlassSelection = {
    12, {1,1,1,0.13f}, 0.48f, 1.5f, 0.2f, 10, 12, 0.35f, 1.1f,
    {{0,0,0,1},0,0,0,false}, {0.957f,0.965f,0.980f,0.88f}
};
DgGlassStyle DgGlassDefault(void) {
    DgGlassStyle g = {0, {1,1,1,0.05f}, 0.35f, 1.35f, 0.6f, 14, 16, 0.25f, 1, DgShadowNone, {0.957f,0.965f,0.980f,0.88f}};
    return g;
}

DgColor DgColorHex(NSString *hex) {
    NSString *clean = [[hex stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]]
                       stringByReplacingOccurrencesOfString:@"#" withString:@""];
    if ([clean hasPrefix:@"0x"]) clean = [clean substringFromIndex:2];
    unsigned int v = 0; [[NSScanner scannerWithString:clean] scanHexInt:&v];
    if (clean.length == 6) return DgC(((v>>16)&255)/255.0f, ((v>>8)&255)/255.0f, (v&255)/255.0f, 1);
    if (clean.length == 8) return DgC(((v>>16)&255)/255.0f, ((v>>8)&255)/255.0f, (v&255)/255.0f, ((v>>24)&255)/255.0f);
    return DgColorBlack;
}
DgColor DgColorMix(DgColor a, DgColor b, CGFloat t) { // Spring.kt:51-54 mixColor
    CGFloat k = MIN(1, MAX(0, t));
    return DgC(a.r+(b.r-a.r)*k, a.g+(b.g-a.g)*k, a.b+(b.b-a.b)*k, a.a+(b.a-a.a)*k);
}

// ---------------------------------------------------------------- Layout.kt
BOOL DgContainsInt(CGRect b, int x, int y) { // Layout.kt:14-19
    return x >= b.origin.x && x < b.origin.x + b.size.width && y >= b.origin.y && y < b.origin.y + b.size.height;
}
CGRect DgExpand(CGRect b, CGFloat ex, CGFloat ey) { // Layout.kt:21-28
    return DgB(b.origin.x-ex, b.origin.y-ey, b.size.width+ex*2, b.size.height+ey*2);
}
CGRect DgIntersect(CGRect a, CGRect b) { // Layout.kt:30-42
    CGFloat l = MAX(a.origin.x, b.origin.x), t = MAX(a.origin.y, b.origin.y);
    CGFloat r = MIN(DgRight(a), DgRight(b)), bo = MIN(DgBottom(a), DgBottom(b));
    return DgB(l, t, MAX(0, r-l), MAX(0, bo-t));
}
CGRect DgScaled(CGRect b, CGFloat k) { // Spring.kt:57-58
    return DgB(b.origin.x + b.size.width*(1-k)/2, b.origin.y + b.size.height*(1-k)/2, b.size.width*k, b.size.height*k);
}

// ---------------------------------------------------------------- 时钟 / Spring.kt
int64_t DgNowNanos(void) { return (int64_t)clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }
int64_t DgNowMillis(void) { struct timeval tv; gettimeofday(&tv, NULL); return (int64_t)tv.tv_sec*1000 + tv.tv_usec/1000; }

DgSpring DgSpringMake(CGFloat k, CGFloat d, CGFloat initial) { DgSpring s = {k,d,initial,0,0}; return s; }
int DgSpringActiveCount = 0; // -35 B16：每帧 prepare 前清零；未 settles 的弹簧步进计数（idle 停帧判据之一）
void DgSpringActiveCountReset(void) { DgSpringActiveCount = 0; } // -42 R13 E1：prepare 入口清零（配套 E2 网格保活）
// -42 R13：CJK run / 分层路径计数（自检 glyph_hit_count；路径口径，非逐字 glyph）
NSUInteger DgCjkRunAppended = 0, DgCjkRunDrawn = 0;
NSUInteger DgGlyphLatinSeg = 0, DgGlyphCjkSeg = 0, DgGlyphFallbackSeg = 0, DgCtNullCount = 0;
CGFloat DgFontScale = 1.0f;
CGFloat DgContentScale = 1.0f;
void DgSpringStep(DgSpring *s, CGFloat target, CGFloat dt) { // Spring.kt:18-30
    if (s->x == target && s->v == 0) return; // -35 B16：已 settles 弹簧零开销跳过
    DgSpringActiveCount++;
    while (dt > 0) {
        CGFloat h = MIN(dt, 1.0f/240.0f);
        s->v += ((target - s->x) * s->k - s->v * s->d) * h;
        s->x += s->v * h;
        dt -= h;
    }
    if (fabs(target - s->x) < 0.0005f && fabs(s->v) < 0.001f) { s->x = target; s->v = 0; }
}
CGFloat DgSpringTick(DgSpring *s, CGFloat target) { // Spring.kt:36-47
    int64_t now = DgNowNanos();
    CGFloat dt = (now - s->lastNanos) / 1e9f;
    if (s->lastNanos == 0 || dt > 0.25f) { s->x = target; s->v = 0; }
    else DgSpringStep(s, target, dt);
    s->lastNanos = now;
    return s->x;
}

// ---------------------------------------------------------------- 字体（Inter-cut 懒注册）
static NSMutableDictionary<NSString *, NSString *> *sFontPSNames; // 文件名 → PostScript 名
static NSMutableDictionary<NSString *, NSValue *> *sFontCache;    // "file|size" → CTFontRef
static BOOL sFontsTried = NO;
static NSString *DgFontDir(void) { return @"/Library/MobileSubstrate/DynamicLibraries/CalenorFonts"; }

void DgEnsureFontsRegistered(void) {
    if (sFontsTried) return;
    sFontsTried = YES;
    sFontPSNames = [NSMutableDictionary dictionary];
    sFontCache = [NSMutableDictionary dictionary];
    NSArray *files = @[@"Inter-Regular-cut.ttf", @"Inter-Medium-cut.ttf", @"Inter-SemiBold-cut.ttf", @"InterDisplay-Bold-cut.ttf"];
    for (NSString *f in files) {
        NSURL *url = [NSURL fileURLWithPath:[DgFontDir() stringByAppendingPathComponent:f]];
        if (![[NSFileManager defaultManager] fileExistsAtPath:url.path]) continue;
        // 【B7 隔离】不再 CTFontManagerRegisterFontsForURL（进程级全局注册会污染旧路径字体环境）；
        // 改为按文件描述符私有创建 CTFont，零全局副作用。
        NSArray *descs = CFBridgingRelease(CTFontManagerCreateFontDescriptorsFromURL((__bridge CFURLRef)url));
        if (descs.count) sFontPSNames[f] = descs[0]; // 存 CTFontDescriptor（未注册字体不能按 PS 名创建）
    }
}
// -36 R1：CTLine 缓存命中计数（extern 观察量；Core 每 256 次访问记录命中率）
NSUInteger DgLineCacheHit = 0;
NSUInteger DgLineCacheMiss = 0;

// P0 第四轮：自有位图 CJK/emoji 光栅化观察量（自检只读，不参与绘制决策）
NSUInteger DgCjkCacheHit = 0;
NSUInteger DgCjkCacheMiss = 0;
volatile int DgCjkDrawThreadIsMain = 1;   // 最近一次 CJK 绘制入口是否在主线程
CGFloat DgTextDrawUsSum = 0;             // CJK 合成累计 µs
NSUInteger DgTextDrawFrames = 0;        // 累计 CJK run 合成帧次
static NSUInteger sCjkMissWindowBase = 0;
static int64_t sCjkMissWindowStart = 0;
// 最近 1s 窗口内的光栅 miss 数（静态面板稳定后应≈0；miss 高=缓存键不稳，修键）
NSUInteger DgCjkCacheMissLastSecond(void) {
    int64_t now = DgNowMillis();
    if (sCjkMissWindowStart == 0 || now - sCjkMissWindowStart > 1000) {
        sCjkMissWindowStart = now;
        sCjkMissWindowBase = DgCjkCacheMiss;
        return 0;
    }
    return DgCjkCacheMiss - sCjkMissWindowBase;
}

// -42 R13 R1：PingFang 有序兜底描述符链（Medium → Regular → HK/TC → 系统 CJK family）；任一可建出非 NULL CTFont 即用
static CTFontDescriptorRef DgPingDescriptor(CGFloat size) {
    NSArray<NSString *> *names = @[@"PingFangSC-Medium", @"PingFangSC-Regular", @"PingFangHK-Medium", @"PingFangTC-Medium"];
    for (NSString *nm in names) {
        CTFontDescriptorRef d = CTFontDescriptorCreateWithNameAndSize((__bridge CFStringRef)nm, size);
        if (d) {
            CTFontRef t = CTFontCreateWithFontDescriptor(d, size, NULL);
            if (t) { CFRelease(t); return d; }
            CFRelease(d);
        }
    }
    NSDictionary *fam = @{ (__bridge id)kCTFontFamilyNameAttribute: @"PingFang SC", (__bridge id)kCTFontSizeAttribute: @(size) };
    CTFontDescriptorRef d = CTFontDescriptorCreateWithAttributes((__bridge CFDictionaryRef)fam);
    if (d) { CTFontRef t = CTFontCreateWithFontDescriptor(d, size, NULL); if (t) { CFRelease(t); return d; } CFRelease(d); }
    return CTFontDescriptorCreateWithNameAndSize(CFSTR(".AppleSystemUIFont"), size);
}
static CTFontDescriptorRef DgCopyPingMediumDesc(CGFloat size) { return DgPingDescriptor(size); }

// -36 R1：descriptor 附加 PingFang SC Medium cascade list；Inter 主字体观感不变，缺字沿 cascade 回退
static CTFontDescriptorRef DgDescriptorWithCascade(CTFontDescriptorRef base, CGFloat size) {
    CTFontDescriptorRef ping = DgCopyPingMediumDesc(size);
    NSDictionary *attr = @{ (__bridge id)kCTFontCascadeListAttribute: [NSArray arrayWithObjects:(__bridge id)ping, nil] };
    CTFontDescriptorRef out = CTFontDescriptorCreateCopyWithAttributes(base, (__bridge CFDictionaryRef)attr);
    CFRelease(ping);
    return out;
}

CTFontRef DgLatinFont(NSString *fontFile, CGFloat size) {
    DgEnsureFontsRegistered();
    NSString *key = [NSString stringWithFormat:@"%@|%.2f", fontFile, size];
    NSValue *v = sFontCache[key];
    if (v) return (CTFontRef)v.pointerValue;
    CTFontRef font = NULL;
    id desc = sFontPSNames[fontFile];
    if (desc) {
        CTFontDescriptorRef withCascade = DgDescriptorWithCascade((__bridge CTFontDescriptorRef)desc, size);
        font = CTFontCreateWithFontDescriptor(withCascade, size, NULL);
        CFRelease(withCascade);
    }
    if (!font) { // 【用户覆盖 A8】Inter 缺失回退统一 PingFang SC；R1：回退字体同样带 cascade
        CTFontDescriptorRef fb = CTFontDescriptorCreateWithNameAndSize(CFSTR("PingFangSC-Regular"), size);
        CTFontDescriptorRef fb2 = DgDescriptorWithCascade(fb, size);
        font = CTFontCreateWithFontDescriptor(fb2, size, NULL);
        CFRelease(fb2);
        CFRelease(fb);
    }
    if (font) sFontCache[key] = [NSValue valueWithPointer:font]; // 缓存持有，进程级不释放
    return font;
}
static NSCache *sCjkFontCache = nil; // -42 R13 E6：CJK UIFont 缓存（size|bold），消除逐 run 新建字体对象
UIFont *DgCjkFont(CGFloat size, BOOL bold) { // 【用户覆盖 A8 + -35 B15】统一 PingFang SC Medium 单权重（R1 不改 Medium 口径）
    (void)bold;
    if (!isfinite(size) || size <= 0) size = 16.0; // P0 防御：非法字号不得传入字体解析
    if (!sCjkFontCache) { sCjkFontCache = [[NSCache alloc] init]; sCjkFontCache.countLimit = 64; }
    NSString *key = [NSString stringWithFormat:@"%.2f|%d", size, bold ? 1 : 0];
    UIFont *cached = [sCjkFontCache objectForKey:key];
    if (cached) return cached;
    UIFont *f = [UIFont fontWithName:@"PingFangSC-Medium" size:size] ?: [UIFont systemFontOfSize:size weight:UIFontWeightMedium];
    if (f) [sCjkFontCache setObject:f forKey:key];
    return f;
}
// -35 B16：CTFont/CTLine 进程级缓存（禁逐帧建字体/量字）；键=字体名|字号 / 字体指针|文本
static NSMutableDictionary<NSString *, NSValue *> *sCTFontCache = nil;
static NSMutableDictionary<NSString *, NSValue *> *sCTLineCache = nil;
static NSMutableDictionary<NSString *, NSValue *> *sFallbackFontCache = nil;
// -37 J6：分批 FIFO 淘汰 + CFRelease（修全清泄漏与 thrash）；order 数组记录插入序
static NSMutableArray<NSString *> *sCTFontOrder = nil, *sCTLineOrder = nil, *sFallbackOrder = nil;
static void DgEvictCF(NSMutableDictionary<NSString *, NSValue *> *cache, NSMutableArray<NSString *> *order, NSUInteger cap, NSUInteger batch) {
    if (cache.count <= cap) return;
    NSUInteger n = MIN(batch, order.count);
    for (NSUInteger i = 0; i < n; i++) {
        NSString *k = order[i];
        NSValue *v = cache[k];
        if (v) CFRelease((CFTypeRef)v.pointerValue);
        [cache removeObjectForKey:k];
    }
    [order removeObjectsInRange:NSMakeRange(0, n)];
}
// -37 J6/L1：coverage 按 (fontPtr,string) memo，命中路径不再付 CTFontGetGlyphsForCharacters
static NSMutableDictionary<NSString *, NSMutableSet<NSString *> *> *sCoverYes = nil, *sCoverNo = nil;
static NSUInteger sCoverEntries = 0;
static BOOL DgStringCoversFont(CTFontRef f, NSString *s); // -37 J6 前向声明
static BOOL DgCoveredMemo(CTFontRef f, NSString *s) {
    if (!sCoverYes) { sCoverYes = [NSMutableDictionary dictionary]; sCoverNo = [NSMutableDictionary dictionary]; }
    NSString *fk = [NSString stringWithFormat:@"%p", (void *)f];
    NSMutableSet *yes = sCoverYes[fk], *no = sCoverNo[fk];
    if (yes && [yes containsObject:s]) return YES;
    if (no && [no containsObject:s]) return NO;
    BOOL ok = DgStringCoversFont(f, s);
    if (sCoverEntries > 8192) { [sCoverYes removeAllObjects]; [sCoverNo removeAllObjects]; sCoverEntries = 0; yes = nil; no = nil; }
    if (ok) { if (!yes) { yes = [NSMutableSet set]; sCoverYes[fk] = yes; } [yes addObject:s]; }
    else { if (!no) { no = [NSMutableSet set]; sCoverNo[fk] = no; } [no addObject:s]; }
    sCoverEntries++;
    return ok;
}
// -42 R13 R2：经 UIFont.fontDescriptor 建 CTFont（绕开私有 PS 名二次解析）；旧按名路径作第二兜底
static CTFontRef DgCachedCTFont(UIFont *f, CGFloat size) {
    if (!f) return NULL;
    if (!sCTFontCache) sCTFontCache = [NSMutableDictionary dictionary];
    NSString *attrKey = [f.fontDescriptor.fontAttributes description] ?: f.fontName;
    NSString *key = [NSString stringWithFormat:@"%@|%.2f", attrKey, size];
    NSValue *v = sCTFontCache[key];
    if (v) return (CTFontRef)v.pointerValue;
    CTFontRef ct = CTFontCreateWithFontDescriptor((__bridge CTFontDescriptorRef)f.fontDescriptor, size, NULL);
    if (!ct) ct = CTFontCreateWithName((__bridge CFStringRef)f.fontName, size, NULL);
    if (ct) {
        if (!sCTFontOrder) sCTFontOrder = [NSMutableArray array];
        DgEvictCF(sCTFontCache, sCTFontOrder, 1024, 256); // -37 J6
        sCTFontCache[key] = [NSValue valueWithPointer:ct];
        [sCTFontOrder addObject:key];
    }
    return ct;
}

// -36 R1：抽样字形覆盖；全串 ≤64 字全检，>64 均匀抽 64；任一 glyph=0 返回 NO
static BOOL DgStringCoversFont(CTFontRef f, NSString *s) {
    NSUInteger n = s.length;
    if (!f || n == 0) return NO;
    NSUInteger check = MIN(n, 64);
    UniChar chars[64];
    CGGlyph glyphs[64];
    for (NSUInteger i = 0; i < check; i++) {
        NSUInteger idx = (n <= 64) ? i : (NSUInteger)((double)i * (n - 1) / 63.0);
        chars[i] = [s characterAtIndex:idx];
    }
    if (!CTFontGetGlyphsForCharacters(f, chars, glyphs, check)) return NO;
    for (NSUInteger i = 0; i < check; i++) if (glyphs[i] == 0) return NO;
    return YES;
}

// -36 R1：误路由到 latin 路径、主字体缺字形时，用带 cascade 的 PingFang Medium 字体建 line
static CTFontRef DgCascadeFallbackFont(CTFontRef f) {
    if (!f) return NULL;
    CGFloat size = CTFontGetSize(f);
    NSString *key = [NSString stringWithFormat:@"fb|%.2f", size];
    if (!sFallbackFontCache) sFallbackFontCache = [NSMutableDictionary dictionary];
    NSValue *v = sFallbackFontCache[key];
    if (v) return (CTFontRef)v.pointerValue;
    CTFontDescriptorRef base = CTFontCopyFontDescriptor(f);
    CTFontDescriptorRef ping = DgCopyPingMediumDesc(size);
    NSDictionary *attr = @{ (__bridge id)kCTFontCascadeListAttribute: [NSArray arrayWithObjects:(__bridge id)ping, nil] };
    CTFontDescriptorRef desc = base ? CTFontDescriptorCreateCopyWithAttributes(base, (__bridge CFDictionaryRef)attr) : ping;
    CTFontRef out = CTFontCreateWithFontDescriptor(desc, size, NULL);
    if (out) {
        // -42 R13 R3：产出后复验 CJK 覆盖；不覆盖则丢弃 Inter 主 face，直接返回 PingFang/system CTFont（不把汉字喂给 Inter-only face）
        NSString *cjkSample = @"你我音乐播放列表设置返回搜索收藏最近本地排行榜";
        if (!DgStringCoversFont(out, cjkSample)) {
            CTFontDescriptorRef pfDesc = DgPingDescriptor(size);
            CTFontRef pf = CTFontCreateWithFontDescriptor(pfDesc, size, NULL);
            CFRelease(pfDesc);
            if (pf) { CFRelease(out); out = pf; }
        }
        if (!sFallbackOrder) sFallbackOrder = [NSMutableArray array];
        DgEvictCF(sFallbackFontCache, sFallbackOrder, 64, 16); // -37 J6：补上限
        sFallbackFontCache[key] = [NSValue valueWithPointer:out];
        [sFallbackOrder addObject:key];
    }
    if (base) CFRelease(base);
    if (desc != ping) CFRelease(desc);
    CFRelease(ping);
    return out;
}

static CTLineRef DgCachedLine(NSString *s, CTFontRef f) {
    if (!s.length || !f) return NULL;
    if (!sCTLineCache) sCTLineCache = [NSMutableDictionary dictionary];
    BOOL covered = DgCoveredMemo(f, s); // -37 J6/L1：memo 先行，命中免字形检查
    CTFontRef lineFont = covered ? f : (DgCascadeFallbackFont(f) ?: f);
    if (!covered) DgGlyphFallbackSeg++; // -42 R13：走 cascade/回退字体的段计数（自检口径）
    NSString *key = [NSString stringWithFormat:@"%p|%@|%@", (void *)lineFont, s, covered ? @"base" : @"fb"];
    NSValue *v = sCTLineCache[key];
    if (v) {
        DgLineCacheHit++;
        return (CTLineRef)v.pointerValue;
    }
    DgLineCacheMiss++;
    NSAttributedString *as = [[NSAttributedString alloc] initWithString:s attributes:@{(__bridge id)kCTFontAttributeName: (__bridge id)lineFont}];
    CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)as);
    if (line) {
        if (!sCTLineOrder) sCTLineOrder = [NSMutableArray array];
        DgEvictCF(sCTLineCache, sCTLineOrder, 4096, 512); // -37 J6/L2：上限上调+分批淘汰+CFRelease
        sCTLineCache[key] = [NSValue valueWithPointer:line];
        [sCTLineOrder addObject:key];
    }
    NSUInteger total = DgLineCacheHit + DgLineCacheMiss;
    if (total > 0 && total % 256 == 0) {
        NSLog(@"[CalenorCore] CTLine cache hit=%lu miss=%lu hitRate=%.3f",
              (unsigned long)DgLineCacheHit, (unsigned long)DgLineCacheMiss,
              (double)DgLineCacheHit / (double)total);
    }
    return line;
}

// -36 R1：自检——20 个常用中文字对通用路径字体及其 cascade 链的字形命中率 0..1
CGFloat DgGlyphCoverageCJK(void) {
    NSString *sample = @"你我音乐播放列表设置返回搜索收藏最近本地"; // -36 门禁口径：抽样 20 常用字（33 字清单截断登记）
    CTFontRef f = DgLatinFont(DgFontRegular, 16);
    if (!f || sample.length == 0) return 0;
    NSMutableArray<NSValue *> *fonts = [NSMutableArray arrayWithObject:[NSValue valueWithPointer:f]];
    CFTypeRef cascade = CTFontCopyAttribute(f, kCTFontCascadeListAttribute);
    if (cascade) {
        CFArrayRef arr = (CFArrayRef)cascade;
        for (CFIndex i = 0; i < CFArrayGetCount(arr); i++) {
            CTFontDescriptorRef d = (CTFontDescriptorRef)CFArrayGetValueAtIndex(arr, i);
            CTFontRef cf = CTFontCreateWithFontDescriptor(d, 16, NULL);
            if (cf) { [fonts addObject:[NSValue valueWithPointer:cf]]; CFRelease(cf); }
        }
        CFRelease(cascade);
    }
    NSUInteger covered = 0;
    for (NSUInteger i = 0; i < sample.length; i++) {
        UniChar ch = [sample characterAtIndex:i];
        BOOL ok = NO;
        for (NSValue *fv in fonts) {
            CTFontRef cf = (CTFontRef)fv.pointerValue;
            CGGlyph g = 0;
            if (CTFontGetGlyphsForCharacters(cf, &ch, &g, 1) && g != 0) { ok = YES; break; }
        }
        if (ok) covered++;
    }
    return (CGFloat)covered / (CGFloat)sample.length;
}

// R107：后台预排版会与主线程同时访问标签字体/CTLine 缓存 → 统一加锁，避免 NSMutableDictionary 并发崩溃。
static NSLock *DgLabelCacheLock(void) {
    static NSLock *lock; static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });
    return lock;
}
// ---------------------------------------------------------------- R25 修④：画字与量字统一字体
// 病根：文字由 UILabel 覆盖层绘制（syncTextLabelsForPass），字体写死 [UIFont systemFontOfSize:weight:]；
// 而宽度测量走 DgLatinFont（私有 Inter CTFont）+ DgCjkFont（PingFangSC-Medium）。两套字体宽度不同，
// 于是「量出来的宽」≠「画出来的宽」：设置胶囊的齿轮+文字组不居中、网易云胶囊宽度算错、
// 截断/换行/居中全部偏移（/tmp/broken_footer.png 实测）。
// 修法：把字体决策收敛成唯一入口 DgLabelFont，画与量都调它。
static NSCache<NSString *, UIFont *> *sLabelFontCache = nil;
UIFont *DgLabelFont(NSString *fontName, CGFloat size) {
    if (!isfinite(size) || size <= 0) size = 16.0; // P0 防御：非法字号不得进字体解析
    NSLock *lk = DgLabelCacheLock();
    [lk lock];
    if (!sLabelFontCache) { sLabelFontCache = [NSCache new]; sLabelFontCache.countLimit = 192; }
    BOOL bold = [fontName containsString:@"Semibold"] || [fontName containsString:@"Display"];
    BOOL medium = [fontName containsString:@"Medium"];
    NSString *key = [NSString stringWithFormat:@"%d%d|%.2f", bold ? 1 : 0, medium ? 1 : 0, size];
    UIFont *f = [sLabelFontCache objectForKey:key];
    if (!f) {
        UIFontWeight w = bold ? UIFontWeightSemibold : (medium ? UIFontWeightMedium : UIFontWeightRegular);
        f = [UIFont systemFontOfSize:size weight:w];
        if (f) [sLabelFontCache setObject:f forKey:key];
    }
    [lk unlock];
    return f;
}

// 标签字体专属 CTFont / CTLine 缓存（不走 DgCachedLine 的 coverage 替换：系统字体自带 cascade，
// CTLine 自己会做 CJK 回退，和 UILabel 的排版引擎完全同源）。
static NSMutableDictionary<NSString *, NSValue *> *sLabelCTCache = nil, *sLabelLineCache = nil;
static NSMutableArray<NSString *> *sLabelCTOrder = nil, *sLabelLineOrder = nil;
static CTFontRef DgLabelCTFont(UIFont *f, CGFloat size) {
    if (!f) return NULL;
    NSLock *lk = DgLabelCacheLock();
    [lk lock];
    if (!sLabelCTCache) { sLabelCTCache = [NSMutableDictionary dictionary]; sLabelCTOrder = [NSMutableArray array]; }
    NSString *key = [NSString stringWithFormat:@"%@|%.2f", f.fontName, size];
    NSValue *v = sLabelCTCache[key];
    if (v) { CTFontRef hit = (CTFontRef)v.pointerValue; [lk unlock]; return hit; }
    CTFontRef ct = CTFontCreateWithFontDescriptor((__bridge CTFontDescriptorRef)f.fontDescriptor, size, NULL);
    if (!ct) ct = CTFontCreateWithName((__bridge CFStringRef)f.fontName, size, NULL);
    if (ct) {
        DgEvictCF(sLabelCTCache, sLabelCTOrder, 512, 128);
        sLabelCTCache[key] = [NSValue valueWithPointer:ct];
        [sLabelCTOrder addObject:key];
    }
    [lk unlock];
    return ct;
}
static CTLineRef DgLabelLine(NSString *s, CTFontRef ct) {
    if (!s.length || !ct) return NULL;
    NSLock *lk = DgLabelCacheLock();
    [lk lock];
    if (!sLabelLineCache) { sLabelLineCache = [NSMutableDictionary dictionary]; sLabelLineOrder = [NSMutableArray array]; }
    NSString *key = [NSString stringWithFormat:@"%p|%@", (void *)ct, s];
    NSValue *v = sLabelLineCache[key];
    if (v) { CTLineRef hit = (CTLineRef)v.pointerValue; [lk unlock]; return hit; }
    NSAttributedString *as = [[NSAttributedString alloc] initWithString:s
                                                            attributes:@{(__bridge id)kCTFontAttributeName: (__bridge id)ct}];
    CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)as);
    if (line) {
        DgEvictCF(sLabelLineCache, sLabelLineOrder, 4096, 512);
        sLabelLineCache[key] = [NSValue valueWithPointer:line];
        [sLabelLineOrder addObject:key];
    }
    [lk unlock];
    return line;
}
// 画/量统一宽度：与 UILabel 同字体、同排版引擎
CGFloat DgLabelWidth(NSString *s, NSString *fontName, CGFloat size) {
    if (!s.length) return 0;
    UIFont *f = DgLabelFont(fontName, size);
    if (!f) return 0;
    CTFontRef ct = DgLabelCTFont(f, size);
    CTLineRef line = ct ? DgLabelLine(s, ct) : NULL;
    if (line) return CTLineGetTypographicBounds(line, NULL, NULL, NULL);
    return [s sizeWithAttributes:@{NSFontAttributeName: f}].width;
}

// Latin 宽度（Theme.textWidth → gfx.uiTextWidth 等价：advance 宽）
// R25 修④：改走 DgLabelWidth，与 UILabel 覆盖层同字体（原来是私有 Inter CTFont）。
static CGFloat DgLatinWidth(NSString *s, CGFloat size, NSString *fontFile) {
    if (!s.length) return 0;
    return DgLabelWidth(s, fontFile, size);
}
CGFloat DgThemeTextWidth(NSString *text, CGFloat size, NSString *font) { return DgLatinWidth(text, size, font); }

// 在 y-down 上下文里按基线画一行 Latin（RenderContext.drawText 等价）
static void DgDrawLatinLine(DgContext *ctx, NSString *s, CGFloat x, CGFloat baseline, CTFontRef f, DgColor color) {
    if (!s.length || !f) return;
    CGContextRef cg = ctx.cg;
    DgColor c = color; c.a *= ctx.getOpacity;
    CTLineRef line = DgCachedLine(s, f); // -35 B16：缓存无色 CTLine，颜色走上下文 fill（禁逐帧建 attrs/line）
    if (!line) return;
    CGContextSaveGState(cg);
    CGContextSetFillColorWithColor(cg, DgUIColor(c).CGColor);
    CGContextSetTextMatrix(cg, CGAffineTransformMake(1, 0, 0, -1, 0, 0));
    CGContextSetTextPosition(cg, x, baseline);
    CTLineDraw(line, cg);
    CGContextRestoreGState(cg);
}

// 视觉中线 centerY → 基线：按字体真实 ascent/descent 换算，不再用 size*0.727 魔法数。
// y-down 下：行盒顶 = 基线 - ascent，行盒底 = 基线 + descent；
// 中线 = 基线 - (ascent - descent)/2  ⇒  基线 = 中线 + (ascent - descent)/2。
static CGFloat DgBaselineFromCenter(CGFloat centerY, CGFloat size, NSString *font) {
    UIFont *f = DgLabelFont(font, size);
    CGFloat ascent = f.ascender;
    CGFloat descent = -f.descender;
    if (!isfinite(ascent) || ascent <= 0) ascent = size * 0.8f;
    if (!isfinite(descent) || descent <= 0) descent = size * 0.2f;
    return centerY + (ascent - descent) * 0.5f;
}

// Theme.kt:81-96 drawText（centerY → 基线，走真实字体度量）
void DgThemeDrawText(id ctx, NSString *text, CGFloat x, CGFloat centerY, CGFloat size, NSString *font, DgColor color) {
    DgContext *c = (DgContext *)ctx;
    DgFontStyle st = {font, color, size};
    [c drawText:text x:x y:DgBaselineFromCenter(centerY, size, font) style:st];
}

// ---------------------------------------------------------------- DgContext
BOOL DgGlassBackendEnabled = YES; // 宿主每帧从 CalenorTheme.glassEnabled 同步（ui_glass_on）

@interface DgContext () {
    CGAffineTransform _txStack[16]; // R20-P3：标量变换栈（替代 NSValue 装箱数组）
    CGFloat _opStack[16];           // R20-P3：标量透明度栈（替代 NSNumber 装箱数组）
}
@property (nonatomic) CGAffineTransform cur;
@property (nonatomic) BOOL clipped;
@end

// Theme.drawChevron（Theme.kt:98-118，v1.7.5）：细 chevron，angle 顺时针；全部 push/pop 照搬
void DgDrawChevron(DgContext *ctx, CGFloat cx, CGFloat cy, CGFloat size, CGFloat angle, DgColor color) {
    CGFloat thickness = size * 0.22f;
    CGFloat length = size * 0.62f;
    [ctx pushTranslateX:cx Y:cy];
    [ctx pushRotate:angle];
    [ctx pushTranslateX:length * 0.35f Y:0];
    for (int dir = -1; dir <= 1; dir += 2) {
        [ctx pushRotate:45.0f * dir];
        [ctx drawShape:DgB(-length + thickness / 2, -thickness / 2, length, thickness)
                 style:DgShape(color, thickness / 2)];
        [ctx popTransform];
    }
    [ctx popTransform];
    [ctx popTransform];
    [ctx popTransform];
}

@implementation DgGlassSlot @end // 纯数据槽（bounds/style/opacity），宿主每帧同步为毛玻璃 UIView

@implementation DgContext { NSInteger _pushClipDepth; NSInteger _txDepth; NSInteger _opDepth; }
- (instancetype)init { if (self = [super init]) { _glassSlots = [NSMutableArray array]; } return self; }
- (void)beginWithCG:(CGContextRef)cg {
    _cg = cg;
    CGContextSaveGState(cg);
    self.cur = CGAffineTransformIdentity;
    _txDepth = 0; _opDepth = 0; _opStack[_opDepth++] = 1.0;
    self.clipped = NO;
    CGContextSetAllowsAntialiasing(cg, true);
    CGContextSetShouldSmoothFonts(cg, true);
}
- (void)end { if (_cg) CGContextRestoreGState(_cg); _cg = NULL; }
- (void)resetGlassSlots { [self.glassSlots removeAllObjects]; }
- (CGFloat)getOpacity { return _opDepth > 0 ? _opStack[_opDepth - 1] : 1.0; }
- (void)pushOpacity:(CGFloat)v { if (_opDepth < 16) _opStack[_opDepth++] = self.getOpacity * v; }
- (void)popOpacity { if (_opDepth > 1) _opDepth--; }
- (void)pushTx:(CGAffineTransform)t {
    if (_txDepth < 16) _txStack[_txDepth++] = self.cur;
    self.cur = CGAffineTransformConcat(self.cur, t);
    CGContextConcatCTM(self.cg, t);
}
- (void)pushTranslateX:(CGFloat)x Y:(CGFloat)y { [self pushTx:CGAffineTransformMakeTranslation(x, y)]; }
- (void)pushScaleX:(CGFloat)x Y:(CGFloat)y { [self pushTx:CGAffineTransformMakeScale(x, y)]; }
- (void)pushRotate:(CGFloat)degrees { [self pushTx:CGAffineTransformMakeRotation(degrees * M_PI / 180.0)]; }
- (void)popTransform {
    if (_txDepth <= 0) return;
    CGAffineTransform prev = _txStack[--_txDepth];
    CGContextConcatCTM(self.cg, CGAffineTransformInvert(self.cur));
    CGContextConcatCTM(self.cg, prev);
    self.cur = prev;
}
- (CGAffineTransform)currentTransform { return self.cur; }
- (void)scissor:(CGRect)b {
    if (self.clipped) { CGContextRestoreGState(self.cg); self.clipped = NO; }
    CGContextSaveGState(self.cg);
    CGContextClipToRect(self.cg, b);
    self.clipped = YES;
}
- (void)noScissor { if (self.clipped) { CGContextRestoreGState(self.cg); self.clipped = NO; } }
- (void)pushClip:(CGRect)b { // RenderContext.pushClip（v1.7.5）：嵌套裁剪，独立于 scissor 的单层标记
    if (self.cg) { CGContextSaveGState(self.cg); CGContextClipToRect(self.cg, b); _pushClipDepth++; }
}
- (void)popClip { if (self.cg && _pushClipDepth > 0) { CGContextRestoreGState(self.cg); _pushClipDepth--; } }

static void DgAddRoundRect(CGContextRef cg, CGRect b, CGFloat radius) {
    CGFloat r = MIN(radius, MIN(b.size.width, b.size.height) / 2);
    if (r <= 0.01f) { CGContextAddRect(cg, b); return; }
    CGPathRef p = CGPathCreateWithRoundedRect(b, r, r, NULL);
    CGContextAddPath(cg, p);
    CGPathRelease(p);
}
- (void)drawShape:(CGRect)b style:(DgShapeStyle)s {
    if (b.size.width <= 0 || b.size.height <= 0) return;
    CGContextRef cg = self.cg;
    CGFloat op = self.getOpacity;
    // 阴影（ShadowStyle；源码 GL y 向上，这里 y 向下 → oy 取反）
    BOOL hasShadow = s.shadow.size > 0 && s.shadow.color.a > 0;
    if (hasShadow) {
        CGContextSaveGState(cg);
        DgColor sc = s.shadow.color; sc.a *= op;
        CGContextSetShadowWithColor(cg, CGSizeMake(s.shadow.ox, -s.shadow.oy), s.shadow.size, DgUIColor(sc).CGColor);
        if (s.shadow.outside) { // 只画在形状外面：先把形状内部从裁剪里挖掉
            CGContextAddRect(cg, CGRectInfinite);
            DgAddRoundRect(cg, b, s.radius);
            CGContextEOClip(cg);
        }
    }
    if (s.fill.a > 0) {
        DgColor f = s.fill; f.a *= op;
        CGContextSetFillColorWithColor(cg, DgUIColor(f).CGColor);
        CGContextBeginPath(cg);
        DgAddRoundRect(cg, b, s.radius);
        CGContextFillPath(cg);
    }
    if (hasShadow) CGContextRestoreGState(cg);
    if (s.borderWidth > 0 && s.border.a > 0) {
        DgColor bc = s.border; bc.a *= op;
        CGContextSetStrokeColorWithColor(cg, DgUIColor(bc).CGColor);
        CGContextSetLineWidth(cg, s.borderWidth);
        CGRect inset = CGRectInset(b, s.borderWidth/2, s.borderWidth/2);
        CGContextBeginPath(cg);
        DgAddRoundRect(cg, inset, MAX(0, s.radius - s.borderWidth/2));
        CGContextStrokePath(cg);
    }
}
- (void)drawText:(NSString *)text x:(CGFloat)x y:(CGFloat)y style:(DgFontStyle)st {
    // P0 第五轮：不再走 CG 拉丁文字绘制；只收集 UILabel 规格，帧末由宿主同步覆盖层。
    CGRect logical = DgB(x, y, 0, st.size);
    [self.owner collectTextSpec:logical text:text font:st.font color:st.color];
}
- (void)drawImage:(CGRect)b alpha:(CGFloat)alpha image:(UIImage *)img {
    if (!img || b.size.width <= 0 || b.size.height <= 0) return;
    CGContextRef cg = self.cg;
    CGContextSaveGState(cg);
    CGContextSetAlpha(cg, MAX(0.0, MIN(1.0, alpha)));
    CGContextTranslateCTM(cg, b.origin.x, b.origin.y + b.size.height);
    CGContextScaleCTM(cg, 1, -1);
    CGContextDrawImage(cg, DgB(0, 0, b.size.width, b.size.height), img.CGImage);
    CGContextRestoreGState(cg);
}
- (void)drawImage:(CGRect)b image:(UIImage *)img {
    [self drawImage:b alpha:self.getOpacity image:img];
}
- (void)drawChevronCx:(CGFloat)cx cy:(CGFloat)cy size:(CGFloat)size angle:(CGFloat)angle color:(DgColor)color {
    DgDrawChevron(self, cx, cy, size, angle, color);
}
- (void)drawGlass:(CGRect)b style:(DgGlassStyle)g {
    // 【待替换毛玻璃】原版液态玻璃：登记玻璃槽，宿主用项目自有毛玻璃（CalenorTheme applyGlassToPanel / ui_glass_on）
    // 实现底层模糊；层级/时序/圆角/tint/alpha/遮罩由槽参数原样保留。
    if (b.size.width <= 0 || b.size.height <= 0) return;
    // R25 修①：玻璃槽在后端关闭时也必须登记。
    // 病根：-43 R15 删掉 CG 兜底矩形时，把「登记槽」这一步一起删了（关闭态直接 return）。
    // 宿主 syncGlass 因此拿到 0 个槽 → 侧栏内嵌卡片与悬浮底栏整块消失（/tmp/vid/hi_01.png 实测）。
    // 关闭态的实底/描边/阴影本来就由宿主承担：CalenorTheme applyGlassToPanel 的 CalenorGlassLevelOff 分支
    // （CalenorTheme.m:400-422，侧栏 α0.78 / 底栏 α0.86 + 0.5pt 描边 + 材质阴影），本层不再自绘任何兜底。
    // 结论：不是「改成不透明」糊弄，而是把被误删的槽登记补回来，让宿主既有的关闭档材质重新生效。
    DgGlassSlot *slot = [DgGlassSlot new];
    slot.bounds = CGRectApplyAffineTransform(b, self.cur);
    slot.style = g;
    slot.opacity = self.getOpacity;
    slot.materialTag = 0;
    [self.glassSlots addObject:slot];
}
- (void)drawGlass:(CGRect)b style:(DgGlassStyle)g material:(NSInteger)tag {
    [self drawGlass:b style:g];
    self.glassSlots.lastObject.materialTag = tag;
}
@end

// ---------------------------------------------------------------- DgMixedText（font/MixedText.kt）
typedef struct { NSString *__unsafe_unretained s; CGFloat x, y, size; DgColor color; BOOL bold; CGRect clip; BOOL hasClip; BOOL centered; } DgCjkRun;

@interface DgMixedText ()
@property (nonatomic) NSMutableArray<NSValue *> *runs;      // DgCjkRun boxed
@property (nonatomic) NSMutableArray<NSString *> *runStrings; // 持有字符串
@property (nonatomic) NSMutableDictionary<NSString *, NSNumber *> *widthCache;
@end

static inline BOOL DgIsLatin(unichar c) { return c >= 32 && c <= 126; } // MixedText.kt:25
// R25 修④：字重判定收敛到 DgLabelFont（原 DgFontBold 已无调用点，删除以免 -Wunused-function 报错）

// ---------------------------------------------------------------- P0 第四轮：自有位图 CJK/emoji 光栅化
// 三代路径死穴：初代 CTLine 画进游戏上下文（flip/clip 不可控→无墨迹）；
// R20 UIKit renderer（线程约定不可控 + 曾漏翻转）。本代改为：CoreText 画进我们自己的
// CGBitmapContext（y-up、预乘 alpha、DeviceRGB、屏幕 scale），产出正立 CGImage；
// 合成只走已验证的 drawImage: 翻转约定（见 DgContext drawImage:alpha:image:）。
// 缓存键 = (string, size, bold, scale, rgb)，alpha 不入键；栅格化用 alpha=1，
// run.a × opacity × ctx.opacity 在合成期经 CGContextSetAlpha 只乘一次。

@interface DgCJKGlyphBox : NSObject
@property (nonatomic, strong) UIImage *image;
@property (nonatomic) CGFloat ascent; // pt，基线到顶
@end
@implementation DgCJKGlyphBox
@end

static NSCache<NSString *, DgCJKGlyphBox *> *DgCJKImageCache(void) {
    static NSCache<NSString *, DgCJKGlyphBox *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [NSCache new];
        cache.countLimit = 768;
        cache.totalCostLimit = 32 * 1024 * 1024;
    });
    return cache;
}

static CTFontRef DgEmojiFont(CGFloat size) {
    static NSCache *emojiFontCache = nil;
    if (!emojiFontCache) { emojiFontCache = [[NSCache alloc] init]; emojiFontCache.countLimit = 16; }
    NSNumber *k = @(size);
    CTFontRef cached = (__bridge CTFontRef)[emojiFontCache objectForKey:k];
    if (cached) return cached;
    CTFontRef f = CTFontCreateWithName(CFSTR("AppleColorEmoji"), size, NULL);
    if (f) [emojiFontCache setObject:(__bridge id)f forKey:k];
    return f;
}

static BOOL DgIsEmojiCodepoint(NSString *s, NSUInteger i) {
    unichar c = [s characterAtIndex:i];
    if (c >= 0x2600 && c <= 0x27BF) return YES;   // 杂项符号/装饰符
    if (c == 0xFE0F) return YES;                   // 彩色变体选择符
    if (c >= 0xD83C && c <= 0xD83E) return YES;    // emoji 平面高代理
    return NO;
}

static DgCJKGlyphBox *DgCJKRaster(NSString *s, CGFloat size, BOOL bold, DgColor color) {
    if (!s.length || !isfinite(size) || size <= 0) return nil;
    CGFloat scale = MAX(1.0, (CGFloat)UIScreen.mainScreen.scale);
    // 键不含 alpha：淡入淡出不触发重栅
    NSString *key = [NSString stringWithFormat:@"%@|%.2f|%d|%.2f|%.3f|%.3f|%.3f",
                     s, size, bold ? 1 : 0, scale, color.r, color.g, color.b];
    DgCJKGlyphBox *cached = [DgCJKImageCache() objectForKey:key];
    if (cached) { DgCjkCacheHit++; return cached; }
    DgCjkCacheMiss++;

    UIFont *uf = DgCjkFont(size, bold);
    CTFontRef ct = DgCachedCTFont(uf, size);
    if (!ct) return nil;
    UIColor *rgb = DgUIColor(DgC(color.r, color.g, color.b, 1.0)); // 栅格化 alpha=1
    NSAttributedString *as = [[NSAttributedString alloc] initWithString:s attributes:@{
        (__bridge id)kCTFontAttributeName: (__bridge id)ct,
        (__bridge id)kCTForegroundColorAttributeName: (__bridge id)rgb.CGColor,
    }];
    CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)as);
    if (!line) return nil;

    CGFloat ascent = 0, descent = 0, leading = 0;
    double advance = CTLineGetTypographicBounds(line, &ascent, &descent, &leading);
    if (!isfinite(advance) || advance <= 0) advance = (double)size * 0.5 * s.length;
    if (!isfinite(ascent) || ascent < 0) ascent = size * 0.8;
    if (!isfinite(descent) || descent < 0) descent = size * 0.2;
    CGFloat lineH = ascent + descent;
    const CGFloat padPt = 2.0;
    size_t wpx = (size_t)ceil((advance + padPt * 2.0) * scale);
    size_t hpx = (size_t)ceil((lineH + padPt * 2.0) * scale);
    if (wpx == 0 || hpx == 0 || wpx > 4096 || hpx > 4096) { CFRelease(line); return nil; }

    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    void *bytes = calloc(1, wpx * hpx * 4);
    CGContextRef bc = CGBitmapContextCreate(bytes, wpx, hpx, 8, wpx * 4, space,
                                            kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(space);
    if (!bc) { free(bytes); CFRelease(line); return nil; }

    CGContextSetShouldAntialias(bc, true);
    CGContextSetTextMatrix(bc, CGAffineTransformMakeScale(scale, scale));
    // y-up 位图：基线放在 padPt + descent（下降部在基线下方，留 pad 边距）
    CGContextSetTextPosition(bc, padPt, padPt + descent);
    CTLineDraw(line, bc);

    // emoji 分层兜底：主字体 cascade 不含 AppleColorEmoji 时，逐字符用彩色 emoji 字体叠画
    CTFontRef emojiCt = DgEmojiFont(size);
    if (emojiCt) {
        for (NSUInteger i = 0; i < s.length; i++) {
            if (!DgIsEmojiCodepoint(s, i)) continue;
            NSString *ch = [s substringWithRange:NSMakeRange(i, 1)];
            NSAttributedString *ea = [[NSAttributedString alloc] initWithString:ch attributes:@{
                (__bridge id)kCTFontAttributeName: (__bridge id)emojiCt }];
            CTLineRef el = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)ea);
            if (el) {
                double xOff = CTLineGetOffsetForStringIndex(line, i, NULL);
                CGContextSetTextPosition(bc, padPt + xOff, padPt + descent);
                CTLineDraw(el, bc);
                CFRelease(el);
            }
        }
    }

    CGImageRef cg = CGBitmapContextCreateImage(bc);
    CGContextRelease(bc);
    free(bytes);
    CFRelease(line);
    if (!cg) return nil;

    UIImage *img = [UIImage imageWithCGImage:cg scale:scale orientation:UIImageOrientationUp];
    CGImageRelease(cg);
    if (!img) return nil;

    DgCJKGlyphBox *box = [DgCJKGlyphBox new];
    box.image = img;
    box.ascent = ascent;
    [DgCJKImageCache() setObject:box forKey:key cost:wpx * hpx * 4];
    return box;
}

__attribute__((unused)) // P0 第五轮：自有位图光栅代码保留备查；Dango 文字路径已改 UILabel 规格收集，不再调用本函数
static void DgDrawCJKRun(DgContext *ctx, NSString *s, CGFloat size, BOOL bold,
                         DgColor color, CGFloat dx, CGFloat baseline, CGFloat opacity, BOOL centered) {
    DgCjkDrawThreadIsMain = [NSThread isMainThread] ? 1 : 0;
    CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
    DgCJKGlyphBox *g = DgCJKRaster(s, size, bold, color);
    if (!g || !g.image || g.image.size.width <= 1.0 || g.image.size.height <= 1.0) {
        CTFontRef fallback = DgCachedCTFont(DgCjkFont(size, bold), size);
        if (fallback) DgDrawLatinLine(ctx, s, dx, baseline, fallback, color);
        return;
    }
    CGFloat w = g.image.size.width, h = g.image.size.height;
    CGRect rect;
    if (centered) {
        rect = CGRectMake(dx - w * 0.5, baseline - h * 0.5, w, h);
    } else {
        rect = CGRectMake(dx, baseline - g.ascent - 2.0, w, h);
    }
    // alpha 只乘一次：run.a × 传入 opacity × 上下文栈 opacity
    CGFloat alpha = color.a * opacity * ctx.getOpacity;
    [ctx drawImage:rect alpha:alpha image:g.image];
    DgTextDrawUsSum += (CGFloat)((CFAbsoluteTimeGetCurrent() - t0) * 1000000.0);
    DgTextDrawFrames++;
}

NSInteger DgCJKRasterSelfTestInkPixels(void) {
    // 自有位图不依赖 UIKit 线程约定，任意线程可跑；样本含 CJK + emoji + ASCII。
    DgCJKGlyphBox *g = DgCJKRaster(@"中文🎵Aa", 22.0, NO, DgColorBlack);
    CGImageRef cgImage = g.image.CGImage;
    if (!cgImage) return 0;
    size_t width = CGImageGetWidth(cgImage), height = CGImageGetHeight(cgImage);
    if (!width || !height || width * height > 1000000) return 0;
    uint8_t *pixels = calloc(width * height, 4);
    if (!pixels) return 0;
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(pixels, width, height, 8, width * 4, space,
                                                 kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    if (context) CGContextDrawImage(context, CGRectMake(0, 0, width, height), cgImage);
    NSInteger ink = 0;
    if (context) {
        for (size_t i = 0; i < width * height; i++) if (pixels[i * 4 + 3] > 16) ink++;
    }
    if (context) CGContextRelease(context);
    if (space) CGColorSpaceRelease(space);
    free(pixels);
    return ink;
}

@implementation DgMixedText
- (instancetype)init { if (self = [super init]) { _runs = [NSMutableArray array]; _runStrings = [NSMutableArray array]; _widthCache = [NSMutableDictionary dictionary]; } return self; }
- (void)clear { [self.runs removeAllObjects]; [self.runStrings removeAllObjects]; self.hasClip = NO; self.shiftX = 0; self.shiftY = 0; } // MixedText.kt:41-46

- (void)segments:(NSString *)s block:(void(^)(NSString *seg, BOOL latin))f { // MixedText.kt:48-57
    NSUInteger i = 0, n = s.length;
    while (i < n) {
        BOOL latin = DgIsLatin([s characterAtIndex:i]);
        NSUInteger j = i + 1;
        while (j < n && DgIsLatin([s characterAtIndex:j]) == latin) j++;
        f([s substringWithRange:NSMakeRange(i, j-i)], latin);
        i = j;
    }
}
- (CGFloat)cjkWidth:(NSString *)seg size:(CGFloat)size font:(NSString *)fontName {
    // R25 修④：与 UILabel 覆盖层同字体（原来固定 PingFangSC-Medium，与实际绘制的 systemFont 不一致）
    NSString *key = [NSString stringWithFormat:@"C|%@|%.2f|%@", seg, size, fontName ?: @""];
    NSNumber *cached = self.widthCache[key];
    if (cached) return cached.doubleValue;
    CGFloat w = DgLabelWidth(seg, fontName, size);
    self.widthCache[key] = @(w);
    if (self.widthCache.count > 16000) { // -37 J6：分批淘汰（NSString 值无 CF 释放需求）
        NSArray *ks = [self.widthCache.allKeys subarrayWithRange:NSMakeRange(0, MIN(4000, self.widthCache.count))];
        [self.widthCache removeObjectsForKeys:ks];
    }
    return w;
}
- (CGFloat)width:(NSString *)s size:(CGFloat)size font:(NSString *)font { // MixedText.kt:59-65
    size *= DgFontScale; // -35 A27②
    __block CGFloat w = 0;
    [self segments:s block:^(NSString *seg, BOOL latin) {
        w += latin ? DgLatinWidth(seg, size, font) : [self cjkWidth:seg size:size*0.96f font:font];
    }];
    return w;
}
- (void)text:(DgContext *)ctx s:(NSString *)s x:(CGFloat)x cy:(CGFloat)cy size:(CGFloat)size color:(DgColor)color font:(NSString *)font { // MixedText.kt:67-81
    if (!s.length) return;
    size *= DgFontScale; // -35 A27②
    // R30 项13：cy 即视觉中线；本层不再叠加 size*0.39f（旧版内部 +0.39 与调用点手减 0.39 双口径叠加，
    // 且中间夹着字号缩放，缩放档 ≠1 时两侧 0.39 不抵消）。中线→参考点的唯一换算在 DgThemeDrawText。
    __block CGFloat pen = x;
    [self segments:s block:^(NSString *seg, BOOL latin) {
        // R25 修②：中文与拉丁改为完全同一条收集口径——同一坐标公式、同一字体名、同一收集时机、
        // 同样叠加 shiftX/shiftY。原先中文走 runs/flush 延迟收集、强制 DgFontSemibold/Regular、
        // 且只有中文叠加 shiftX/shiftY（:1094），导致「只有中文错位 / 字重不同 / 动画时中英分开」。
        if (latin) {
            DgGlyphLatinSeg++; // -42 R13：路径口径分层计数（自检 glyph_hit_count）
            DgThemeDrawText(ctx, seg, pen + self.shiftX, cy + self.shiftY, size, font, color);
            pen += DgLatinWidth(seg, size, font);
        } else {
            DgGlyphCjkSeg++;
            DgCjkRunAppended++; DgCjkRunDrawn++;
            // 保留 0.96 字号系数：这是 PingFang 与 Inter 的字面高度补偿，width: 测量口径同样是 0.96（:801）。
            CGFloat cs = size * 0.96f;
            DgThemeDrawText(ctx, seg, pen + self.shiftX, cy + self.shiftY, cs, font, color);
            pen += [self cjkWidth:seg size:cs font:font];
        }
    }];
}
- (void)textCentered:(DgContext *)ctx s:(NSString *)s cx:(CGFloat)cx cy:(CGFloat)cy size:(CGFloat)size color:(DgColor)color font:(NSString *)font {
    // 双向居中：宽度走既有 width: 缓存（命中表，不每帧拼字符串/新建测量对象）；水平定位唯一口径在此。
    CGFloat w = [self width:s size:size font:font];
    [self text:ctx s:s x:cx - w / 2.0f cy:cy size:size color:color font:font];
}
- (void)icon:(DgContext *)ctx s:(NSString *)s cx:(CGFloat)cx cy:(CGFloat)cy size:(CGFloat)size color:(DgColor)color { // MixedText.kt:84-87
    // R20-P5：与文本 run 同口径——收集期不预乘 opacity，透明度由 DgDrawCJKRun 的 CGContextSetAlpha 统一乘一次（修图标双乘偏淡）
    DgColor c = color;
    DgCjkRun run = {s, cx + self.shiftX, cy + self.shiftY, size, c, NO, self.clip, self.hasClip, YES};
    [self.runStrings addObject:s];
    [self.runs addObject:[NSValue valueWithBytes:&run objCType:@encode(DgCjkRun)]];
    DgCjkRunAppended++; // -42 R13：图标符号 run 也计入 appended（与 drawn 对照）
}
// R38：Grid 首屏/新行标题换行与省略号原来对每个前缀反复建 CTLine（O(n²) 字体排版），
// 探针抓到 gridCell 主线程 200~390ms CoreGraphics/CoreFoundation 停顿。纯中文或纯拉丁串改用
// 一次 CTLine + CTLineGetOffsetForStringIndex 做前缀宽度二分；中英混合串退化为 O(log n) 次测量。
- (CTLineRef)pureLineFor:(NSString *)s size:(CGFloat)size font:(NSString *)font {
    if (!s.length) return NULL;
    BOOL first = DgIsLatin([s characterAtIndex:0]);
    for (NSUInteger i = 1; i < s.length; i++) {
        if (DgIsLatin([s characterAtIndex:i]) != first) return NULL;
    }
    CGFloat eff = first ? size : size * 0.96f;
    UIFont *f = DgLabelFont(font, eff);
    CTFontRef ct = DgLabelCTFont(f, eff);
    return ct ? DgLabelLine(s, ct) : NULL;
}
- (CGFloat)prefixWidth:(NSUInteger)k line:(CTLineRef)line s:(NSString *)s size:(CGFloat)size font:(NSString *)font {
    if (line) return (CGFloat)CTLineGetOffsetForStringIndex(line, (CFIndex)k, NULL);
    return [self width:[s substringToIndex:k] size:size font:font];
}
- (NSString *)trim:(NSString *)s maxW:(CGFloat)maxW size:(CGFloat)size font:(NSString *)font { // MixedText.kt:89-94
    if ([self width:s size:size font:font] <= maxW) return s;
    CTLineRef line = [self pureLineFor:s size:size font:font];
    CGFloat dots = [self width:@"..." size:size font:font];
    NSUInteger lo = 0, hi = s.length;
    while (lo < hi) {
        NSUInteger mid = (lo + hi + 1) / 2;
        CGFloat w = [self prefixWidth:mid line:line s:s size:size font:font] + dots;
        if (w <= maxW) lo = mid; else hi = mid - 1;
    }
    return [[s substringToIndex:lo] stringByAppendingString:@"..."];
}
- (NSArray<NSString *> *)wrap2:(NSString *)s maxW:(CGFloat)maxW size:(CGFloat)size font:(NSString *)font { // MixedText.kt:97-106
    if ([self width:s size:size font:font] <= maxW) return @[s];
    CTLineRef line = [self pureLineFor:s size:size font:font];
    NSUInteger lo = 1, hi = MAX(1, s.length - 1);
    while (lo < hi) {
        NSUInteger mid = (lo + hi + 1) / 2;
        CGFloat w = [self prefixWidth:mid line:line s:s size:size font:font];
        if (w <= maxW) lo = mid; else hi = mid - 1;
    }
    NSUInteger end = lo;
    NSRange sp = [s rangeOfString:@" " options:NSBackwardsSearch range:NSMakeRange(0, end)];
    if (sp.location != NSNotFound && (NSInteger)sp.location > (NSInteger)end/2) end = sp.location;
    NSString *first = [[s substringToIndex:end] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    // trimEnd/trimStart 分别只去尾/头；等价实现：
    NSString *rest = [s substringFromIndex:end];
    while ([rest hasPrefix:@" "]) rest = [rest substringFromIndex:1];
    if (!rest.length) return @[first];
    return @[first, [self trim:rest maxW:maxW size:size font:font]];
}
- (void)flush:(DgContext *)ctx scale:(CGFloat)k { // MixedText.kt:109-113 + gfx.drawCjkRuns 等价
    if (!self.runs.count) return;
    [ctx pushScaleX:k Y:k];
    if (self.cs != 1.0f && self.cs > 0) { // -35 A27③：文本与绘制同变换（围绕窗口原点）
        [ctx pushTranslateX:self.org.x Y:self.org.y];
        [ctx pushScaleX:self.cs Y:self.cs];
        [ctx pushTranslateX:-self.org.x Y:-self.org.y];
    }
    for (NSValue *v in self.runs) {
        DgCjkRun run; [v getValue:&run];
        NSString *s = run.s;
        if (run.hasClip) [ctx scissor:run.clip];
        DgCjkRunDrawn++;
        // P0 第五轮：收集 UILabel 规格；不再走自有位图/CG 文字光栅化。
        [ctx.owner collectTextSpec:DgB(run.x, run.y, 0, run.size) text:s
                                font:(run.bold ? DgFontSemibold : DgFontRegular) color:run.color];
        if (run.hasClip) [ctx noScissor];
    }
    if (self.cs != 1.0f && self.cs > 0) { [ctx popTransform]; [ctx popTransform]; [ctx popTransform]; }
    [ctx popTransform];
    [self.runs removeAllObjects];
    [self.runStrings removeAllObjects];
}
@end

// ---------------------------------------------------------------- R20-P2：模型项自带的文案测量缓存
static void *DgTextCacheAssocKey = &DgTextCacheAssocKey;
static NSMutableDictionary *DgTextCacheDict(id model) {
    if (!model) return nil;
    NSMutableDictionary *d = objc_getAssociatedObject(model, DgTextCacheAssocKey);
    if (!d) {
        d = [NSMutableDictionary dictionary];
        objc_setAssociatedObject(model, DgTextCacheAssocKey, d, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return d;
}
static NSNumber *DgTextCacheKey(NSUInteger tag, CGFloat maxW, CGFloat size, BOOL wrap) {
    NSUInteger wb = (NSUInteger)(maxW / 16.0f);
    NSUInteger sb = (NSUInteger)(size * 100.0f);
    NSUInteger h = (tag & 0xFFFF) | (wb << 16) | (sb << 32);
    if (wrap) h |= (1ULL << 63);
    return @(h);
}
NSString *DgCachedTrimTag(id model, NSUInteger tag, NSString *s, CGFloat maxW, CGFloat size, NSString *font, DgMixedText *mt) {
    if (!s.length) return s;
    if (!isfinite(maxW) || maxW <= 0 || !isfinite(size) || size <= 0) // P0 防御：非法测量值绕过缓存直算
        return [mt trim:s maxW:maxW size:size font:font];
    NSMutableDictionary *d = DgTextCacheDict(model);
    NSNumber *k = DgTextCacheKey(tag, maxW, size, NO);
    NSString *cached = d[k];
    if (cached) return cached;
    NSString *out = [mt trim:s maxW:maxW size:size font:font];
    d[k] = out;
    return out;
}
// R107：跨模型全局 wrap 缓存 + 后台预排版（key=tag|width|size|font|text）。
// 主线程首次 miss 时不再做 CoreText 排版（gridCell 首次 200ms 的嫌疑人），直接返回空占位并投后台；
// 后台用独立 DgMixedText 排版（字体缓存已加锁），完成后落全局缓存并通过封面变更通知唤醒下一帧。
static NSCache<NSString *, NSArray<NSString *> *> *DgGlobalWrapCache(void) {
    static NSCache *cache; static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSCache new]; cache.countLimit = 2048; });
    return cache;
}
static NSMutableSet<NSString *> *DgWrapPending(void) {
    static NSMutableSet *set; static dispatch_once_t once;
    dispatch_once(&once, ^{ set = [NSMutableSet set]; });
    return set;
}
static NSString *DgGlobalWrapKey(NSUInteger tag, NSString *s, CGFloat maxW, CGFloat size, NSString *font) {
    return [NSString stringWithFormat:@"%lu|%.1f|%.2f|%@|%@", (unsigned long)tag, maxW, size, font ?: @"", s ?: @""];
}
static void DgScheduleWrapPrewarm(NSUInteger tag, NSString *s, CGFloat maxW, CGFloat size, NSString *font) {
    if (!s.length || !isfinite(maxW) || maxW <= 0 || !isfinite(size) || size <= 0) return;
    NSString *gk = DgGlobalWrapKey(tag, s, maxW, size, font);
    NSMutableSet *pending = DgWrapPending();
    @synchronized (pending) {
        if ([pending containsObject:gk]) return;
        [pending addObject:gk];
    }
    NSString *ss = [s copy]; NSString *ff = [font copy];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            DgMixedText *calc = [DgMixedText new];
            NSArray<NSString *> *out = [calc wrap2:ss maxW:maxW size:size font:ff] ?: @[ss];
            [DgGlobalWrapCache() setObject:out forKey:gk];
            @synchronized (pending) { [pending removeObject:gk]; }
            dispatch_async(dispatch_get_main_queue(), ^{
                [[NSNotificationCenter defaultCenter] postNotificationName:@"CalenorDangoCoverCacheDidChange" object:nil];
            });
        }
    });
}
NSArray<NSString *> *DgCachedWrap2Tag(id model, NSUInteger tag, NSString *s, CGFloat maxW, CGFloat size, NSString *font, DgMixedText *mt) {
    if (!s.length) return @[s];
    if (!isfinite(maxW) || maxW <= 0 || !isfinite(size) || size <= 0) // P0 防御：同上
        return [mt wrap2:s maxW:maxW size:size font:font];
    NSMutableDictionary *d = DgTextCacheDict(model);
    NSNumber *k = DgTextCacheKey(tag, maxW, size, YES);
    NSArray *cached = d[k];
    if (cached) return cached;
    NSString *gk = DgGlobalWrapKey(tag, s, maxW, size, font);
    NSArray *global = [DgGlobalWrapCache() objectForKey:gk];
    if (global) { d[k] = global; return global; }
    if (![NSThread isMainThread]) {
        DgMixedText *calc = [DgMixedText new];
        NSArray *out = [calc wrap2:s maxW:maxW size:size font:font];
        [DgGlobalWrapCache() setObject:out forKey:gk];
        return out;
    }
    // 主线程首次 miss：投后台预排版，本帧留空占位，下一帧缓存命中再出字（不阻塞 gridCell）。
    DgScheduleWrapPrewarm(tag, s, maxW, size, font);
    return @[];
}

// ---------------------------------------------------------------- DgHit / DgUi
NSUInteger DgHitsCreatedTotal = 0;

// R25 修③：对象池已删除。
// 原实现在 -dealloc 里把 self 塞回池（"死而复生"）——这是 Objective-C/ARC 明确禁止的用法：
// dealloc 返回后运行时仍会释放这块内存，池里留下的就是一个已释放的地址；下一次 dequeueHit 取出来
// 往里写 bounds/key/action 就是写已释放内存 → 随机崩溃（点一下面板就闪退的头号嫌疑）。
// 现在改为普通创建/释放：命中对象数量级很小（每帧几十个），ARC 释放成本可忽略，正确性优先。
@implementation DgHit
+ (nonnull instancetype)dequeueHit {
    DgHit *h = [[self alloc] init];
    DgHitsCreatedTotal++;
    return h;
}
@end

@interface DgSpringBox : NSObject
@property (nonatomic) DgSpring s;
@end
@implementation DgSpringBox @end

@implementation DgTextSpec
@end
@implementation DgUi
- (instancetype)init {
    if (self = [super init]) {
        _ctx = [DgContext new];
        _ctx.owner = self;
        _hits = [NSMutableArray array];
        _mt = [DgMixedText new];
        _textSpecs = [NSMutableArray array];
        _textSpecsB = [NSMutableArray array]; // R25 修②：底栏专用文字规格
        _textPass = 1;
        _scale = 1; _frameDt = 16;
        _hoverEnabled = YES; // 【B3】宿主触控设备置 NO
    }
    return self;
}
- (void)collectTextSpec:(CGRect)logical text:(NSString *)text font:(NSString *)font color:(DgColor)color {
    if (!text.length) return;
    DgTextSpec *sp = [DgTextSpec new];
    sp.logical = logical; sp.text = text; sp.fontName = font ?: DgFontRegular; sp.color = color;
    sp.opacity = self.ctx.getOpacity;
    sp.align = NSTextAlignmentLeft;
    sp.clip = self.mt.hasClip ? self.mt.clip : CGRectNull; // UI-7：随规格带出当前裁剪区，供覆盖层标签同步隐藏
    // R25 修②：按当前绘制区域分流，内容区与底栏互不覆盖
    [(self.textPass == 2 ? self.textSpecsB : self.textSpecs) addObject:sp];
}
- (NSUInteger)hitsCreatedTotal { return DgHitsCreatedTotal; }
- (void)text:(NSString *)s x:(CGFloat)x y:(CGFloat)y size:(CGFloat)size color:(DgColor)color font:(NSString *)font { [self text:s x:x cy:y size:size color:color font:font]; }
- (void)text:(NSString *)s x:(CGFloat)x y:(CGFloat)y size:(CGFloat)size color:(DgColor)color { [self text:s x:x cy:y size:size color:color font:DgFontRegular]; }
// R30 项13：居中原语——cy=视觉中线；居中系数只存在于本层，调用点不再写 0.39/0.5。
- (void)text:(NSString *)s x:(CGFloat)x cy:(CGFloat)cy size:(CGFloat)size color:(DgColor)color font:(NSString *)font { [self.mt text:self.ctx s:s x:x cy:cy size:size color:color font:font]; }
- (void)text:(NSString *)s cx:(CGFloat)cx cy:(CGFloat)cy size:(CGFloat)size color:(DgColor)color font:(NSString *)font { [self.mt textCentered:self.ctx s:s cx:cx cy:cy size:size color:color font:font]; }
- (void)text:(NSString *)s x:(CGFloat)x cy:(CGFloat)cy size:(CGFloat)size color:(DgColor)color { [self text:s x:x cy:cy size:size color:color font:DgFontRegular]; }
- (void)text:(NSString *)s cx:(CGFloat)cx cy:(CGFloat)cy size:(CGFloat)size color:(DgColor)color { [self text:s cx:cx cy:cy size:size color:color font:DgFontRegular]; }
- (void)icon:(NSString *)s cx:(CGFloat)cx cy:(CGFloat)cy size:(CGFloat)size color:(DgColor)color { [self.mt icon:self.ctx s:s cx:cx cy:cy size:size color:color]; }
// 【-34 B-GLYPH】Inter-cut/PingFang 缺 ◀▶ 字形（实机只画竖条）→ 矢量三角还原源码"竖条+三角"形状。
// 微润角 = round join + 同色描边（≈0.09h）；dir +1 右指 / -1 左指；h/w 由调用方按源码尺寸×实测比例传入。
- (void)tri:(int)dir cx:(CGFloat)cx cy:(CGFloat)cy h:(CGFloat)h w:(CGFloat)w color:(DgColor)color {
    DgContext *ctx = self.ctx;
    DgColor c = color; c.a *= ctx.getOpacity;
    CGContextRef cg = ctx.cg;
    CGContextSaveGState(cg);
    CGMutablePathRef p = CGPathCreateMutable();
    CGFloat xb = cx - dir * w / 2, xt = cx + dir * w / 2;
    CGPathMoveToPoint(p, NULL, xb, cy - h / 2);
    CGPathAddLineToPoint(p, NULL, xt, cy);
    CGPathAddLineToPoint(p, NULL, xb, cy + h / 2);
    CGPathCloseSubpath(p);
    CGContextAddPath(cg, p);
    UIColor *uc = DgUIColor(c);
    CGContextSetFillColorWithColor(cg, uc.CGColor);
    CGContextSetStrokeColorWithColor(cg, uc.CGColor);
    CGContextSetLineJoin(cg, kCGLineJoinRound);
    CGContextSetLineWidth(cg, h * 0.18f);
    CGContextDrawPath(cg, kCGPathFillStroke);
    CGPathRelease(p);
    CGContextRestoreGState(cg);
}
- (CGFloat)width:(NSString *)s size:(CGFloat)size font:(NSString *)font { return [self.mt width:s size:size font:font]; }
- (CGFloat)width:(NSString *)s size:(CGFloat)size { return [self width:s size:size font:DgFontRegular]; }
- (NSString *)trim:(NSString *)s maxW:(CGFloat)maxW size:(CGFloat)size font:(NSString *)font { return [self.mt trim:s maxW:maxW size:size font:font]; }
- (NSString *)trim:(NSString *)s maxW:(CGFloat)maxW size:(CGFloat)size { return [self trim:s maxW:maxW size:size font:DgFontRegular]; }
- (NSArray<NSString *> *)wrap2:(NSString *)s maxW:(CGFloat)maxW size:(CGFloat)size font:(NSString *)font { return [self.mt wrap2:s maxW:maxW size:size font:font]; }
- (void)beginClip:(CGRect)b { self.mt.clip = b; self.mt.hasClip = YES; [self.ctx scissor:b]; } // Ui.kt:85-88（scissor 换算在 y-down 上下文中等价）
- (void)endClip { self.mt.hasClip = NO; [self.ctx noScissor]; }
- (BOOL)hover:(CGRect)b { // Ui.kt:108；【B3】触控设备禁用悬停高亮（仅指针启用，宿主设置 hoverEnabled）
    if (!self.hoverEnabled) return NO;
    return DgContainsInt(b, self.mx, self.my) &&
        !(self.hasOccluder && DgContainsInt(self.occluder, self.mx, self.my)) &&
        !(self.hasPopup && DgContainsInt(self.popup, self.mx, self.my));
}
- (CGFloat)snap:(CGFloat)v { CGFloat sc = self.scale > 0 ? self.scale : 1; return roundf(v*sc)/sc; } // Ui.kt:111-114
- (CGFloat)snapLength:(CGFloat)v minPx:(CGFloat)minPx { CGFloat sc = self.scale > 0 ? self.scale : 1; return MAX(minPx, (CGFloat)roundf(v*sc))/sc; } // Ui.kt:117-120
- (void)crispLineX1:(CGFloat)x1 y1:(CGFloat)y1 x2:(CGFloat)x2 y2:(CGFloat)y2 thick:(CGFloat)thick color:(DgColor)color { // Ui.kt:126-139
    CGFloat sc = self.scale > 0 ? self.scale : 1;
    CGFloat px = MAX(1, (CGFloat)roundf(thick*sc));
    CGFloat t = px/sc;
    if (fabs(y1-y2) <= fabs(x1-x2)) {
        CGFloat y = (roundf(y1*sc - px/2) + px/2)/sc;
        CGFloat l = MIN(x1,x2), r = MAX(x1,x2);
        [self card:DgB(l-t/2, y-t/2, r-l+t, t) color:color radius:t/2];
    } else {
        CGFloat x = (roundf(x1*sc - px/2) + px/2)/sc;
        CGFloat top = MIN(y1,y2), bot = MAX(y1,y2);
        [self card:DgB(x-t/2, top-t/2, t, bot-top+t) color:color radius:t/2];
    }
}
- (void)card:(CGRect)b color:(DgColor)color radius:(CGFloat)radius { [self.ctx drawShape:b style:DgShape(color, radius)]; }
- (void)card:(CGRect)b color:(DgColor)color { [self card:b color:color radius:10]; }
- (void)drawCover:(CGRect)b tex:(UIImage *)tex radius:(CGFloat)radius { // Ui.kt:144-146
    // UI-6：封面统一方形槽、完整显示（aspect-fit 居中留边），非方形源不再被拉伸形变或裁切。
    if (!tex) { [self card:b color:DgTrackColor radius:radius]; return; }
    size_t iw = CGImageGetWidth(tex.CGImage);
    size_t ih = CGImageGetHeight(tex.CGImage);
    if (iw == 0 || ih == 0) { [self card:b color:DgTrackColor radius:radius]; return; }
    CGFloat s = MIN(b.size.width / (CGFloat)iw, b.size.height / (CGFloat)ih);
    CGFloat dw = (CGFloat)iw * s, dh = (CGFloat)ih * s;
    CGRect fit = DgB(b.origin.x + (b.size.width - dw) / 2.0f,
                     b.origin.y + (b.size.height - dh) / 2.0f, dw, dh);
    // R47：大图明显降采样时用低插值（CPU 插值成本与源像素成正比），接近 1:1 时保持中等插值；
    // 配合 Data.m 预生成显示尺寸缩略图，同时覆盖旧缓存 / 大图回退场景，避免每帧大 CGImage 重采样卡帧。
    CGContextRef cg = self.ctx.cg;
    if (cg) {
        CGContextSaveGState(cg);
        // R99：小封面统一低插值，避免首次上屏时 CoreGraphics 中插值重采样拖 200ms 级主线程停顿。
        CGContextSetInterpolationQuality(cg, kCGInterpolationLow);
        [self.ctx drawImage:fit image:tex];
        CGContextRestoreGState(cg);
    } else {
        [self.ctx drawImage:fit image:tex];
    }
}
- (void)drawCover:(CGRect)b tex:(UIImage *)tex { [self drawCover:b tex:tex radius:8]; }
- (void)pill:(CGRect)b fill:(DgColor)fill label:(NSString *)label glyph:(NSString *)glyph action:(void(^)(void))action { // Ui.kt:149-159
    DgColor f = [self hover:b] ? DgColorA(fill, fill.a*0.85f) : fill;
    [self.ctx drawShape:b style:DgShape(f, b.size.height/2)];
    CGFloat tw = [self width:label size:12 font:DgFontSemibold] + (glyph ? 18 : 0);
    CGFloat tx = b.origin.x + (b.size.width - tw)/2;
    if (glyph) {
        [self icon:glyph cx:tx+6 cy:b.origin.y+b.size.height/2 size:12 color:DgTextPrimary];
        tx += 18;
    }
    [self text:label x:tx cy:b.origin.y + b.size.height / 2.0f size:12 color:DgTextPrimary font:DgFontSemibold];
    [self addHit:b key:nil action:action];
}
- (void)progressBar:(CGRect)b fraction:(CGFloat)fraction hasFraction:(BOOL)has { // Ui.kt:164-178
    [self.ctx drawShape:b style:DgShape(DgTrackColor, b.size.height/2)];
    if (has) {
        CGFloat w = b.size.width * MIN(1, MAX(0, fraction));
        if (w > 0.5f) [self.ctx drawShape:DgB(b.origin.x, b.origin.y, MAX(b.size.height, w), b.size.height) style:DgShape(DgRed, b.size.height/2)];
        return;
    }
    CGFloat t = (DgNowMillis() % 1400) / 1400.0f;
    CGFloat e = t < 0.5f ? 2*t*t : 1 - (-2*t+2)*(-2*t+2)/2;
    CGFloat seg = b.size.width * 0.35f;
    CGFloat start = -seg + (b.size.width + seg)*e;
    CGFloat l = MAX(0, start), r = MIN(b.size.width, start + seg);
    if (r - l > 0.5f) [self.ctx drawShape:DgB(b.origin.x+l, b.origin.y, r-l, b.size.height) style:DgShape(DgRed, b.size.height/2)];
}
- (void)toggleSwitch:(CGRect)b on:(BOOL)on clip:(CGRect)clip key:(id)key action:(void(^)(void))action { // Ui.kt:156-170（v1.7.5：key 可空，空则无动画）
    CGFloat target = on ? 1 : 0;
    static NSMutableDictionary *sSwitchAnim = nil;
    if (!sSwitchAnim) sSwitchAnim = [NSMutableDictionary dictionary];
    DgSpringBox *box = nil;
    if (key) {
        box = sSwitchAnim[key];
        if (!box) { box = [DgSpringBox new]; box.s = DgSpringMake(380, 24, target); sSwitchAnim[key] = box; }
        DgSpring sp = box.s;
        DgSpringTick(&sp, target);
        box.s = sp;
    }
    CGFloat p = box ? box.s.x : target;      // anim?.tick(target) ?: target
    CGFloat v = box ? box.s.v : 0;           // anim?.v ?: 0
    CGFloat pc = MIN(1, MAX(0, p));
    DgColor off = DgC(1,1,1, [self hover:b] ? 0.24f : 0.16f);
    DgColor fill = DgC(off.r+(DgRed.r-off.r)*pc, off.g+(DgRed.g-off.g)*pc, off.b+(DgRed.b-off.b)*pc, off.a+(DgRed.a-off.a)*pc);
    [self.ctx drawShape:b style:DgShape(fill, b.size.height/2)];
    CGFloat k = b.size.height - 4;
    CGFloat stretch = MIN(6, fabs(v)*0.9f);
    CGFloat travel = b.size.width - 4 - k;
    CGFloat kx = b.origin.x + 2 + travel*MIN(1.08f, MAX(-0.08f, p)) - (v > 0 ? stretch : 0);
    [self.ctx drawShape:DgB(kx, b.origin.y+2, k+stretch, k) style:DgShape(DgC(1,1,1,1), k/2)];
    [self addHit:DgIntersect(DgExpand(b, 4, 4), clip) key:nil action:action];
}
- (CGFloat)easeOut:(CGFloat)t { CGFloat u = 1 - MIN(1, MAX(0, t)); return 1 - u*u*u; } // Ui.kt:206-209
- (CGFloat)approach:(CGFloat)pos target:(CGFloat)target timeMs:(CGFloat)timeMs { // Ui.kt:212
    CGFloat next = pos + (target-pos)*(1 - expf(-self.frameDt/timeMs));
    if (fabs(target - next) > 0.002f) DgSpringActiveCount++; // R34：prepare 阶段的趋近动画也要保活
    return next;
}
- (CGFloat)easeScroll:(CGFloat)pos target:(int)target snapRows:(int)snapRows { // Ui.kt:215-219
    // -42 R13 B-R1：距离超 snapRows 不再直跳目标（异步数组收缩场景会瞬间回跳）；改短时长趋近，位置由趋近跟随
    CGFloat timeMs = (fabs(pos-target) > snapRows) ? 24.0f : 70.0f;
    CGFloat next = [self approach:pos target:target timeMs:timeMs];
    return fabs(next-target) < 0.002f ? target : next;
}
- (CGFloat)pageProgress:(CGFloat)delayMs durMs:(CGFloat)durMs { return [self easeOut:(DgNowMillis() - self.pageAt - delayMs)/durMs]; } // Ui.kt:221-222
- (void)shiftedDx:(CGFloat)dx dy:(CGFloat)dy alpha:(CGFloat)alpha block:(void(^)(void))block { // Ui.kt:224-241
    if (dx == 0 && dy == 0 && alpha >= 1) { block(); return; }
    [self.ctx pushTranslateX:dx Y:dy];
    [self.ctx pushOpacity:alpha];
    self.mt.shiftX += dx; self.mt.shiftY += dy;
    block();
    self.mt.shiftX -= dx; self.mt.shiftY -= dy;
    [self.ctx popOpacity];
    [self.ctx popTransform];
}
- (void)headerAnim:(void(^)(void))block { CGFloat p = [self pageProgress:0 durMs:320]; [self shiftedDx:(1-p)*12 dy:0 alpha:p block:block]; } // Ui.kt:244-247
- (void)itemAnim:(int)i block:(void(^)(void))block { CGFloat p = [self pageProgress:MIN(i,14)*35 durMs:380]; [self shiftedDx:0 dy:(1-p)*18 alpha:p block:block]; } // Ui.kt:250-253
- (void)addHit:(CGRect)b key:(NSString *)key action:(void(^)(void))action {
    DgHit *h = [DgHit dequeueHit]; h.bounds = b; h.key = key; h.action = action;
    [self.hits addObject:h];
}
@end

NSString *DgFmtTime(int64_t ms) { // Ui.kt:23-26
    int64_t s = MAX((int64_t)0, ms/1000);
    return [NSString stringWithFormat:@"%lld:%02lld", s/60, s%60];
}
BOOL DgCaretVisible(void) { return (DgNowMillis()/500) % 2 == 0; } // Ui.kt:29

// ---------------------------------------------------------------- I18n（zh_cn.tsv 原样加载）
// 【用户覆盖 A1·中文强制】语言表已内嵌进 dylib（CalenorDangoLangTable.m，逐字节等价校验通过），
// 运行时不再依赖外部文件路径；文件路径仅作冗余回退。缺失键回退英文源串（DgI18nText ?: source）。
extern NSString *const DgEmbeddedZhCN;
static NSDictionary<NSString *, NSString *> *sZhTable;
static NSMutableSet<NSString *> *sI18nReq = nil, *sI18nMiss = nil;
static NSLock *sI18nLock = nil;
static NSMutableDictionary<NSString *, NSString *> *sI18nCache = nil; // R20-P2：静态译文缓存（命中免锁）
static void DgLoadLang(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *content = DgEmbeddedZhCN;
        if (!content.length) {
            NSArray *paths = @[@"/Library/MobileSubstrate/DynamicLibraries/CalenorDangoLang/zh_cn.tsv",
                               [[NSBundle mainBundle].bundlePath stringByAppendingPathComponent:@"CalenorDangoLang/zh_cn.tsv"]];
            for (NSString *p in paths) { content = [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:NULL]; if (content) break; }
        }
        NSMutableDictionary *m = [NSMutableDictionary dictionary];
        for (NSString *line in [content componentsSeparatedByString:@"\n"]) {
            if (!line.length || [line hasPrefix:@"#"]) continue;
            NSRange tab = [line rangeOfString:@"\t"];
            if (tab.location == NSNotFound) continue;
            m[[line substringToIndex:tab.location]] = [line substringFromIndex:tab.location+1];
        }
        sZhTable = [m copy];
        sI18nReq = [NSMutableSet set];
        sI18nMiss = [NSMutableSet set];
        sI18nLock = [NSLock new];
        sI18nCache = [NSMutableDictionary dictionary];
        for (NSString *required in @[@"Home", @"Charts", @"Now Playing", @"Settings", @"Search songs...", @"Recommended playlists"]) {
            if (!sZhTable[required]) NSLog(@"[Calenor][I18n] required key missing: %@", required);
        }
    });
}
NSString *DgI18nText(NSString *source) {
    DgLoadLang();
    if (source.length) {
        NSString *cached = sI18nCache[source];
        if (cached) return cached; // R20-P2：静态译文命中免锁
        [sI18nLock lock];
        NSString *t = sZhTable[source] ?: source;
        sI18nCache[source] = t;
        [sI18nReq addObject:source];
        if (!sZhTable[source]) [sI18nMiss addObject:source];
        [sI18nLock unlock];
        return t;
    }
    return source;
}
NSUInteger DgI18nMissingCount(void) {
    DgLoadLang();
    [sI18nLock lock]; NSUInteger n = sI18nMiss.count; [sI18nLock unlock];
    return n;
}
NSArray<NSString *> *DgI18nMissingList(void) {
    DgLoadLang();
    [sI18nLock lock];
    NSArray *all = sI18nMiss.allObjects ?: @[];
    [sI18nLock unlock];
    return all.count > 200 ? [all subarrayWithRange:NSMakeRange(0, 200)] : all;
}
NSString *DgI18nFormat(NSString *source, ...) {
    va_list args; va_start(args, source);
    NSString *fmt = DgI18nText(source);
    // Java String.format 的 %s ↔ NSString 的 %@（语言表原样保留 %s，仅格式化时适配）
    fmt = [fmt stringByReplacingOccurrencesOfString:@"%s" withString:@"%@"];
    NSString *out = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);
    return out;
}
NSString *DgI18nMessage(NSString *source) { // I18n.kt:33-46
    NSString *stopped = @" · Auto-skip stopped after repeated playback failures.";
    if ([source hasSuffix:stopped]) {
        NSString *base = [source substringToIndex:source.length - stopped.length];
        return [NSString stringWithFormat:@"%@ · %@", DgI18nMessage(base), DgI18nText([stopped substringFromIndex:3])];
    }
    NSString *exact = DgI18nText(source);
    if (![exact isEqualToString:source]) return exact;
    for (NSString *prefix in @[@"加载失败：", @"播放失败："]) {
        if ([source hasPrefix:prefix]) return [DgI18nText(prefix) stringByAppendingString:[source substringFromIndex:prefix.length]];
    }
    // messagePatterns（I18n.kt:49-59）：中文后台消息在 CHINESE 模式下原样返回即可（模板为英文→中文反向）
    return source;
}

// P0 设备分类：优先 uname(2) utsname.machine 硬件前缀（iPhone/iPod=手机，iPad=平板）；
// 仅在硬件名不可得或运行于模拟器时回退 idiom。用于修正第三方底包把手机 idiom 伪装成 Pad；
// 真实 iPad（iPad 前缀）不会误进手机布局。纯只读判定，无每帧堆分配。
NSString *DgUtsnameMachine(void) {
    struct utsname u;
    if (uname(&u) != 0) return @"";
    const char *m = u.machine;
    return m ? [NSString stringWithUTF8String:m] : @"";
}

static BOOL DgRunningSimulator(void) {
    NSDictionary *env = [NSProcessInfo processInfo].environment;
    return env[@"SIMULATOR_DEVICE_NAME"] != nil || env[@"SIMULATOR_ROOT"] != nil;
}

NSString *DgRawIdiomName(void) {
    switch ([UIDevice currentDevice].userInterfaceIdiom) {
        case UIUserInterfaceIdiomPad: return @"Pad";
        case UIUserInterfaceIdiomPhone: return @"Phone";
        case UIUserInterfaceIdiomCarPlay: return @"CarPlay";
        default: return @"Unspecified";
    }
}

NSString *DgDeviceClassReason(void) {
    NSString *m = DgUtsnameMachine();
    if (m.length > 0 && !DgRunningSimulator()) {
        if ([m hasPrefix:@"iPhone"] || [m hasPrefix:@"iPod"]) return @"machine:phone";
        if ([m hasPrefix:@"iPad"]) return @"machine:pad";
        return @"machine:unknown→idiom";
    }
    return DgRunningSimulator() ? @"simulator→idiom" : @"no-machine→idiom";
}

BOOL DgIsPhone(void) {
    NSString *m = DgUtsnameMachine();
    if (m.length > 0 && !DgRunningSimulator()) {
        if ([m hasPrefix:@"iPhone"] || [m hasPrefix:@"iPod"]) return YES;
        if ([m hasPrefix:@"iPad"]) return NO;
    }
    return [UIDevice currentDevice].userInterfaceIdiom != UIUserInterfaceIdiomPad;
}

// B1：手机端内容等比放大 5%（区间 5–8% 取保守下限 1.05，避免穿模/裁切）；iPad 恒 1.0。
// 放大只作用于字号/行内封面/行高这类垂直与图标尺寸；内容宽度与封面列数公式不变，故不产生横向裁切。
CGFloat DgPhoneLayoutScale(void) {
    return DgIsPhone() ? 1.05f : 1.0f;
}