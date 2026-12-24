// CalenorDangoBar.m — DangoMusic v1.7.5（tag 93286a4）源码级 1:1 等价转译（命令式逐帧绘制）
// 对应源码分区（基线 v1.7.5）：
//   musicui/PlayerBar.kt(356) · TunePanel.kt(225) · EqPanel.kt(254)
// 红线：不合并循环 / 不提取源码不存在的公共函数 / 不改调用顺序 / 不简化分支；写死数值原封不动；
//       保留全部 push/pop 与裁剪；每段标注 `// [MAP] <文件>:<函数>:<行号>`（行号为 v1.7.5）。
// 桥接：MusicPlayer.* → DgPlayer.shared；Library.* → DgLibrary.shared；CoverCache.trackRounded → DgCovers.shared；
//       NeteaseApi.isLiked → DgLibrary.isLiked；screen.goBackOrHome/go → DgScreen；
//       一起听成员失败提示无后端 → 数据恒空（差异点登记）。
#import "CalenorDangoInternal.h"
#import "CalenorConfig.h"
#import "CalenorUISfx.h"
#import "CalenorVinylPlayerPopup.h" // C6：点底栏封面 → 黑胶唱片页
#import "CalenorOverlay.h"          // R26 C7：歌单选择器要找宿主窗口（CalenorActiveWindowScene）
#import "CalenorMusicAuth.h"       // R26 C7：收藏/点赞必须真写网易云账号，先判登录态
#import "CalenorPlayerEngine.h"    // R27 J2：变速变调必须真正落到播放引擎（原来只存配置，从未接引擎）
#import "CalenorPerfLog.h"          // R107：volumeDrag 会话打点
#import <math.h>

NS_ASSUME_NONNULL_BEGIN

// ================================================================================================
// [MAP] core/music/SoundTuning.kt:17-175 · Equalizer.kt:18-154（v1.7.5）
// 音频后端缺失差异点：CalenorAudioDSP.h 仅有预设/空间环境，无变速变调 / 10 段 EQ 能力；
// SoundTuning / Equalizer 数值按源码结构原样保存在 CalenorConfig 泛型键 dango_sound_tuning，
// UI 结构 / 动画 / 数值范围与源码一致；实际音频处理未接入引擎（见 audit/映射-播放栏.md 差异点 D1-D4）。
// ================================================================================================

static const NSInteger DgEqBands = 10;
static const CGFloat DgMinSpeed = 0.5f;
static const CGFloat DgMaxSpeed = 2.0f;
static const CGFloat DgMaxSemitones = 12.0f;
static const CGFloat DgMaxGain = 12.0f;

// 【-36 R3】底栏封面 nil 三态占位（与 Tracks.m 同规则；Loading 静止细环、Failed 中性 10pt Medium）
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
    }
    // -37 J10：Ready 但图被 NSCache 驱逐 / Empty 空 url → 中立底卡（源码 Ui.kt:114 null→TRACK 底卡），不再画 Loading 环
}

static CGFloat DgClampSpeed(CGFloat v) { // SoundTuning.kt:46 clampSpeed
    v = MIN(DgMaxSpeed, MAX(DgMinSpeed, v));
    return lroundf(v * 20.0f) / 20.0f;
}
static CGFloat DgClampSemitones(CGFloat v) { // SoundTuning.kt:47 clampSemitones
    v = MIN(DgMaxSemitones, MAX(-DgMaxSemitones, v));
    return lroundf(v);
}
static CGFloat DgClampGain(CGFloat v) { // SoundTuning.kt:49 clampGain
    v = MIN(DgMaxGain, MAX(-DgMaxGain, v));
    return lroundf(v * 2.0f) / 2.0f;
}

// [MAP] SoundTuning.kt:23-35 Setting
@interface DgTuneSetting : NSObject {
@public
    CGFloat _speed; CGFloat _semitones; BOOL _linked; BOOL _eqOn;
    float _eq[10];
}
- (instancetype)initWithSpeed:(CGFloat)s speedIn:(CGFloat)se linked:(BOOL)li eqOn:(BOOL)on eq:(nullable const float *)eq;
- (BOOL)isDefault;   // SoundTuning.kt:28
- (BOOL)eqActive;    // SoundTuning.kt:30
- (DgTuneSetting *)withSpeed:(nullable NSNumber *)sp semitones:(nullable NSNumber *)se linked:(nullable NSNumber *)li
                         eqOn:(nullable NSNumber *)on eq:(nullable NSArray<NSNumber *> *)eq;
- (NSDictionary *)toDict;
- (NSArray<NSNumber *> *)eqArray;
- (const float *)rawEq;
@end

@implementation DgTuneSetting
- (instancetype)initWithSpeed:(CGFloat)s speedIn:(CGFloat)se linked:(BOOL)li eqOn:(BOOL)on eq:(nullable const float *)eq {
    if (self = [super init]) {
        _speed = DgClampSpeed(s); _semitones = DgClampSemitones(se); _linked = li; _eqOn = on;
        for (int i = 0; i < DgEqBands; i++) _eq[i] = DgClampGain(eq ? eq[i] : 0.0f);
    }
    return self;
}
- (BOOL)isDefault { return fabs(_speed - 1.0f) < 0.001f && (_linked || fabs(_semitones) < 0.001f); }
- (BOOL)eqActive {
    if (!_eqOn) return NO;
    for (int i = 0; i < DgEqBands; i++) if (fabs(_eq[i]) > 0.01f) return YES;
    return NO;
}
- (DgTuneSetting *)withSpeed:(nullable NSNumber *)sp semitones:(nullable NSNumber *)se linked:(nullable NSNumber *)li eqOn:(nullable NSNumber *)on eq:(nullable NSArray<NSNumber *> *)eq {
    float newEq[10];
    if (eq) {
        for (int i = 0; i < DgEqBands; i++) {
            newEq[i] = (i < (NSInteger)eq.count && [eq[i] isKindOfClass:[NSNumber class]]) ? ((NSNumber *)eq[i]).floatValue : 0.0f;
        }
    } else {
        for (int i = 0; i < DgEqBands; i++) newEq[i] = _eq[i];
    }
    return [[DgTuneSetting alloc] initWithSpeed:sp ? sp.floatValue : _speed
                                        speedIn:se ? se.floatValue : _semitones
                                         linked:li ? li.boolValue : _linked
                                          eqOn:on ? on.boolValue : _eqOn
                                              eq:newEq];
}
- (const float *)rawEq { return _eq; }
- (NSArray<NSNumber *> *)eqArray {
    NSMutableArray *e = [NSMutableArray array];
    for (int i = 0; i < DgEqBands; i++) [e addObject:@(_eq[i])];
    return e;
}
- (NSDictionary *)toDict {
    return @{ @"speed": @(_speed), @"semitones": @(_semitones), @"linked": @(_linked),
              @"eqOn": @(_eqOn), @"eq": [self eqArray] };
}
@end

static DgTuneSetting *DgSettingParse(NSDictionary *d) {
    if (![d isKindOfClass:[NSDictionary class]]) return [[DgTuneSetting alloc] initWithSpeed:1 speedIn:0 linked:NO eqOn:NO eq:NULL];
    NSArray *e = d[@"eq"];
    float eq[10] = {0};
    for (int i = 0; i < DgEqBands; i++) {
        if (i < (NSInteger)e.count && [e[i] isKindOfClass:[NSNumber class]]) eq[i] = DgClampGain(((NSNumber *)e[i]).floatValue);
    }
    return [[DgTuneSetting alloc] initWithSpeed:[d[@"speed"] isKindOfClass:[NSNumber class]] ? [d[@"speed"] floatValue] : 1
                                        speedIn:[d[@"semitones"] isKindOfClass:[NSNumber class]] ? [d[@"semitones"] floatValue] : 0
                                         linked:[d[@"linked"] isKindOfClass:[NSNumber class]] ? [d[@"linked"] boolValue] : NO
                                          eqOn:[d[@"eqOn"] isKindOfClass:[NSNumber class]] ? [d[@"eqOn"] boolValue] : NO
                                              eq:eq];
}

// [MAP] SoundTuning.kt:51-90 get/isRemembered/update/setRemembered（持久化落到 CalenorConfig 泛型键）
static DgTuneSetting *gTuneGlobal;
static NSMutableDictionary<NSString *, NSDictionary *> *gTuneTracks;
static BOOL gTuneLoaded;

static void DgTuneLoad(void) {
    if (gTuneLoaded) return;
    gTuneLoaded = YES;
    gTuneTracks = [NSMutableDictionary dictionary];
    NSDictionary *root = [[CalenorConfig shared] objectForKey:@"dango_sound_tuning" default:nil];
    if (![root isKindOfClass:[NSDictionary class]]) { gTuneGlobal = [[DgTuneSetting alloc] initWithSpeed:1 speedIn:0 linked:NO eqOn:NO eq:NULL]; return; }
    gTuneGlobal = DgSettingParse(root[@"global"]);
    NSDictionary *t = root[@"tracks"];
    if ([t isKindOfClass:[NSDictionary class]]) {
        for (NSString *k in t) if ([t[k] isKindOfClass:[NSDictionary class]]) gTuneTracks[k] = t[k];
    }
}
static void DgTuneSave(void) {
    NSMutableDictionary *tracks = [NSMutableDictionary dictionary];
    for (NSString *k in gTuneTracks) tracks[k] = gTuneTracks[k];
    [[CalenorConfig shared] setObject:@{ @"global": [gTuneGlobal toDict], @"tracks": tracks } forKey:@"dango_sound_tuning"];
}
static DgTuneSetting *DgTuneGet(NSString *key) { // SoundTuning.kt:59 get
    DgTuneLoad();
    if (key) { NSDictionary *d = gTuneTracks[key]; if (d) return DgSettingParse(d); }
    return gTuneGlobal;
}
static BOOL DgTuneRemembered(NSString *key) { // SoundTuning.kt:65 isRemembered
    DgTuneLoad();
    return key != nil && gTuneTracks[key] != nil;
}
static void DgTuneUpdate(NSString *key, DgTuneSetting *s) { // SoundTuning.kt:71 update
    DgTuneLoad();
    BOOL own = NO;
    if (key && gTuneTracks[key]) { [gTuneTracks removeObjectForKey:key]; gTuneTracks[key] = [s toDict]; own = YES; }
    if (!own) gTuneGlobal = s;
    DgTuneSave();
    // R27 J2：落盘之后立刻推给播放引擎 —— 这是「变速/音调完全没作用」的最后一环。
    // 原来这里只写 CalenorConfig，引擎从不知道数值变了。
    // 口径：speed 两条播放路径都生效；linked=YES 走 .varispeed（音调跟着速度）；
    //       linked=NO 走 .timeDomain（变速不变调）。独立半音移调 AVPlayer 不支持，见引擎侧注释。
    [[CalenorPlayerEngine shared] applySoundTuningSpeed:s->_speed pitchFollowsSpeed:s->_linked];
}
static void DgTuneSetRemembered(NSString *key, BOOL on) { // SoundTuning.kt:81 setRemembered
    DgTuneLoad();
    if (on) {
        if (!gTuneTracks[key]) gTuneTracks[key] = [gTuneGlobal toDict];
        while (gTuneTracks.count > 2000) [gTuneTracks removeObjectForKey:gTuneTracks.keyEnumerator.nextObject];
    } else {
        [gTuneTracks removeObjectForKey:key];
    }
    DgTuneSave();
}
static BOOL DgTuneSpeedLocked(void) { return NO; } // SoundTuning.kt:57 speedLocked：无一起听后端 → 恒 NO（差异点 D4）
static CGFloat DgLinkedSemitones(CGFloat speed) { // SoundTuning.kt:100 linkedSemitones
    return (CGFloat)(12.0 * log2((double)speed));
}

// [MAP] Equalizer.kt:29-43 peakDb / autoPreampDb（RBJ 峰值滤波器频响，UI 前级显示用，数值等价移植）
typedef struct { double b0, b1, b2, a1, a2; } DgEqCoef;
static BOOL DgEqDesign(double f0, double gainDb, double rate, DgEqCoef *c) {
    if (fabs(gainDb) < 0.01 || f0 >= rate * 0.45) return NO;
    double a = pow(10.0, gainDb / 40.0);
    double w0 = 2.0 * M_PI * f0 / rate;
    double alpha = sin(w0) / (2.0 * 1.41);
    double cw = cos(w0);
    double a0 = 1.0 + alpha / a;
    c->b0 = (1.0 + alpha * a) / a0; c->b1 = -2.0 * cw / a0; c->b2 = (1.0 - alpha * a) / a0;
    c->a1 = -2.0 * cw / a0; c->a2 = (1.0 - alpha / a) / a0;
    return YES;
}
static double DgEqMagDb(DgEqCoef c, double f, double rate) {
    double w = 2.0 * M_PI * f / rate;
    double c1 = cos(w), s1 = sin(w), c2 = cos(2*w), s2 = sin(2*w);
    double nr = c.b0 + c.b1*c1 + c.b2*c2, ni = -(c.b1*s1 + c.b2*s2);
    double dr = 1.0 + c.a1*c1 + c.a2*c2, di = -(c.a1*s1 + c.a2*s2);
    return 10.0 * log10((nr*nr + ni*ni) / (dr*dr + di*di));
}
static float DgAutoPreampDb(const float *gains) { // Equalizer.kt:43 autoPreampDb
    static const double freq[10] = {32,64,125,250,500,1000,2000,4000,8000,16000};
    DgEqCoef coefs[10]; BOOL has[10];
    for (int i = 0; i < 10; i++) has[i] = DgEqDesign(freq[i], gains[i], 48000, &coefs[i]);
    double peak = 0.0;
    for (int i = 0; i < 96; i++) {
        double f = 20.0 * pow(1000.0, i / 95.0);
        double db = 0.0;
        for (int b = 0; b < 10; b++) if (has[b]) db += DgEqMagDb(coefs[b], f, 48000);
        if (db > peak) peak = db;
    }
    return (float)(-peak);
}

// [MAP] Equalizer.kt:135-153 EqPresets.ALL / matching
typedef struct { const char *name; const float g[10]; } DgPreset;
static const DgPreset gPresets[11] = {
    { "Flat",          { 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 } },
    { "Bass Boost",    { 6, 5, 4, 2, 0, 0, 0, 0, 0, 0 } },
    { "Bass Destroyer",{ 12, 12, 10, 7, 3, 0, -2, -4, -4, -5 } },
    { "Treble Boost",  { 0, 0, 0, 0, 0, 0, 2, 4, 5, 6 } },
    { "Vocal",         { -2, -1, 0, 2, 4, 4, 3, 1, 0, -1 } },
    { "Rock",          { 4, 3, 1, 0, -1, 0, 2, 3, 4, 4 } },
    { "Electronic",    { 5, 4, 2, 0, -1, 0, 1, 3, 4, 5 } },
    { "Classical",     { 0, 0, 0, 0, 0, 0, -2, -3, -3, -4 } },
    { "Loudness",      { 5, 4, 1, 0, -1, 0, -1, 0, 3, 4 } },
    { "V-Shape",       { 5, 3, 1, -1, -3, -3, -1, 1, 3, 5 } },
    { "Night",         { -3, -2, 0, 2, 3, 3, 2, 0, -2, -4 } },
};
static NSInteger DgPresetMatching(const float *eq) {
    for (int p = 0; p < 11; p++) {
        BOOL ok = YES;
        for (int i = 0; i < 10; i++) if (fabs(gPresets[p].g[i] - eq[i]) >= 0.01f) { ok = NO; break; }
        if (ok) return p;
    }
    return -1;
}
static NSString *DgEqLabel(NSInteger i) { // Equalizer.kt:22 LABELS
    static NSString *labels[10] = { @"32", @"64", @"125", @"250", @"500", @"1K", @"2K", @"4K", @"8K", @"16K" };
    return labels[i];
}

// [MAP] PlayerBar.kt:41-45 Anim（悬停 / 按压 / 选中三弹簧）
@interface DgAnim : NSObject {
@public
    DgSpring hover, press, on;
}
@end
@implementation DgAnim
- (instancetype)init {
    if (self = [super init]) {
        hover = DgSpringMake(300, 26, 0); press = DgSpringMake(420, 13, 0); on = DgSpringMake(240, 24, 0);
    }
    return self;
}
@end

// 玻璃样式（[MAP] PlayerBar.kt:353 BAR_GLASS / TunePanel.kt:224 PANEL_GLASS / EqPanel.kt:254 EQ_GLASS）
// 【玻璃替换点】：Theme.GLASS_SIDEBAR.copy(...) 的液态玻璃底层由 DgContext.drawGlass 统一路由到项目毛玻璃。
static DgGlassStyle DgGlassCopy(DgGlassStyle g, CGFloat radius, DgColor shadowColor, CGFloat shadowBlur, CGFloat oy) {
    g.radius = radius;
    g.shadow = DgShadowMake(shadowColor, shadowBlur, 0, oy);
    return g;
}

// ================================================================================================
// [MAP] TunePanel.kt:21-222（v1.7.5）
// ================================================================================================
@interface DgTunePanel () {
    DgUi *_ui;
    DgSpring _openAnim, _hoverA, _pressA, _onA;
    CGRect _panelRect, _buttonRect, _speedRect, _pitchRect;
    int _drag; // 0=NONE 1=SPEED 2=PITCH（TunePanel.kt:38 Drag）
}
@end

@implementation DgTunePanel
@synthesize open = _open, onOpen = _onOpen, panelRect = _panelRect;

- (instancetype)initWithUi:(DgUi *)ui {
    if (self = [super init]) {
        _ui = ui;
        _openAnim = DgSpringMake(320, 26, 0); _hoverA = DgSpringMake(300, 26, 0);
        _pressA = DgSpringMake(420, 13, 0); _onA = DgSpringMake(240, 24, 0);
        _drag = 0;
    }
    return self;
}
- (BOOL)dragging { return _drag != 0; } // TunePanel.kt:199

// [MAP] TunePanel.kt:42-43 key / available
- (NSString *)tuneKey {
    DgPlayer *pl = DgPlayer.shared;
    if (pl.external) return nil;
    return pl.current ? pl.current.key : nil;
}
- (BOOL)available { return !DgPlayer.shared.external; }

// [MAP] TunePanel.kt:45-70 drawButton
- (void)drawButton:(CGRect)b cy:(CGFloat)cy {
    _buttonRect = b;
    BOOL enabled = self.available;
    if (!enabled) self.open = NO;
    DgTuneSetting *s = DgTuneGet([self tuneKey]);
    CGFloat o = DgSpringTick(&_onA, (enabled && !s.isDefault) ? 1 : 0); o = MIN(1, MAX(0, o));
    CGFloat h = DgSpringTick(&_hoverA, (enabled && ([_ui hover:b] || self.open)) ? 1 : 0); h = MIN(1, MAX(0, h));
    CGFloat k = 1 + DgSpringTick(&_pressA, 0) * 0.14f;
    DgColor base = DgColorMix(DgC(1, 1, 1, 0.07f), DgCardHover, h);
    [_ui card:DgScaled(b, k) color:DgColorMix(base, DgColorA(DgRed, 0.85f), o) radius:9 * k];
    // 图标：三道横线，上面的圆钮错开（像调音台的推子）
    DgColor c = enabled ? DgTextPrimary : DgIconDisabled;
    CGFloat cx = b.origin.x + b.size.width / 2;
    CGFloat lw = 14 * k;
    CGFloat f[3] = {0.30f, 0.70f, 0.45f};
    for (int i = 0; i < 3; i++) {
        CGFloat y = cy + (i - 1) * 4.5f * k; // TunePanel.kt:60
        [_ui card:DgB(cx - lw / 2, y - 0.7f, lw, 1.4f) color:c radius:0.7f]; // :61
        CGFloat kx = cx - lw / 2 + lw * f[i];
        [_ui.ctx drawShape:DgB(kx - 2*k, y - 2*k, 4*k, 4*k) style:DgShape(c, 2*k)]; // :63
    }
    if (enabled) {
        __weak typeof(self) weakSelf = self;
        [_ui addHit:b key:nil action:^{
            typeof(self) strong = weakSelf;
            strong->_pressA.v -= 7;
            strong.open = !strong.open;
            if (strong.open && strong.onOpen) strong.onOpen();
        }];
    }
}

// [MAP] TunePanel.kt:72-145 drawPanel
- (void)drawPanel:(CGRect)bar {
    CGFloat a = DgSpringTick(&_openAnim, self.open ? 1 : 0); a = MIN(1, MAX(0, a));
    if (a < 0.01f) { _panelRect = CGRectZero; return; }
    DgContext *ctx = _ui.ctx;
    NSString *key = [self tuneKey];
    DgTuneSetting *s = DgTuneGet(key);
    BOOL locked = DgTuneSpeedLocked();
    CGFloat w = 268, h = 276;
    CGFloat right = MIN(DgRight(bar) - 6, _buttonRect.origin.x + _buttonRect.size.width / 2 + w / 2);
    CGRect p = DgB(right - w, bar.origin.y - 10 - h + (1 - a) * 10, w, h);
    _panelRect = p;
    [ctx pushOpacity:a];
    // 【玻璃替换点】TunePanel.kt:88 drawGlass(p, PANEL_GLASS)
    [ctx drawGlass:p style:DgGlassCopy(DgGlassSidebar, 22, DgC(0, 0, 0, 0.22f), 20, -4)];
    CGFloat x0 = p.origin.x + 18, x1 = DgRight(p) - 18;

    // 标题 + 恢复默认（:93-102）
    [_ui text:DgI18nText(@"Sound tuning") x:x0 y:p.origin.y + 16 size:14 color:DgTextPrimary font:DgFontSemibold];
    [_ui text:DgI18nText(@"Speed · Pitch") x:x0 y:p.origin.y + 35 size:10 color:DgTextSecondary font:DgFontSemibold];
    if (!s.isDefault) {
        NSString *label = DgI18nText(@"Reset");
        CGFloat rw = [_ui width:label size:11 font:DgFontSemibold] + 20;
        CGRect rb = DgB(x1 - rw, p.origin.y + 16, rw, 24);
        [_ui card:rb color:[_ui hover:rb] ? DgCardHover : DgCard radius:12];
        [_ui text:label x:rb.origin.x + 10 cy:rb.origin.y + 12 size:11 color:DgTextPrimary font:DgFontSemibold];
        [_ui addHit:rb key:nil action:^{ DgTuneUpdate(key, [s withSpeed:@1 semitones:@0 linked:nil eqOn:nil eq:nil]); }];
    }

    // 速度（:105-111）
    CGFloat y = p.origin.y + 64;
    [_ui text:DgI18nText(@"Speed") x:x0 y:y size:11.5 color:DgTextSecondary font:DgFontSemibold];
    NSString *speedLabel = locked ? DgI18nText(@"Fixed at 1x in Listen Together") : [self fmtSpeed:s->_speed];
    [_ui text:speedLabel x:x1 - [_ui width:speedLabel size:11.5 font:DgFontSemibold] y:y size:11.5 color:DgTextPrimary font:DgFontSemibold];
    _speedRect = DgB(x0, y + 26, x1 - x0, 4);
    CGFloat speedF = locked ? [self frac:1] : [self frac:s->_speed];
    [self slider:_speedRect f:speedF zero:[self frac:1] enabled:!locked dragging:_drag == 1];

    // 音调（:114-121）
    y += 54;
    [_ui text:DgI18nText(@"Pitch") x:x0 y:y size:11.5 color:DgTextSecondary font:DgFontSemibold];
    CGFloat semis = s->_linked ? DgLinkedSemitones(locked ? 1 : s->_speed) : s->_semitones;
    NSString *pitchLabel = [self fmtSemitones:semis fractional:s->_linked];
    if (s->_linked) pitchLabel = [pitchLabel stringByAppendingString:[NSString stringWithFormat:@" · %@", DgI18nText(@"auto")]];
    [_ui text:pitchLabel x:x1 - [_ui width:pitchLabel size:11.5 font:DgFontSemibold] y:y size:11.5
       color:s->_linked ? DgTextSecondary : DgTextPrimary font:DgFontSemibold];
    _pitchRect = DgB(x0, y + 26, x1 - x0, 4);
    CGFloat pitchF = (semis + DgMaxSemitones) / (2 * DgMaxSemitones); pitchF = MIN(1, MAX(0, pitchF));
    [self slider:_pitchRect f:pitchF zero:0.5 enabled:!s->_linked dragging:_drag == 2];

    // 音调跟着速度（:124-128）
    y += 56;
    [_ui text:DgI18nText(@"Pitch follows speed") x:x0 cy:y + 10 size:12 color:DgTextPrimary font:DgFontSemibold];
    [_ui toggleSwitch:DgB(x1 - 36, y, 36, 20) on:s->_linked clip:p key:@"tune.linked" action:^{
        DgTuneUpdate(key, [s withSpeed:nil semitones:nil linked:@(!s->_linked) eqOn:nil eq:nil]);
    }];

    // 按歌记住（:131-140）
    y += 34;
    BOOL canRemember = key != nil;
    BOOL remembered = DgTuneRemembered(key);
    [_ui text:DgI18nText(@"Remember for this song") x:x0 cy:y + 10 size:12
       color:canRemember ? DgTextPrimary : DgTextTertiary font:DgFontSemibold];
    [_ui text:[_ui trim:DgI18nText(@"Use this EQ, speed and pitch next time this song plays") maxW:x1 - x0 - 46 size:9.5 font:DgFontSemibold]
           x:x0 y:y + 23 size:9.5 color:DgTextTertiary font:DgFontSemibold];
    if (canRemember) {
        [_ui toggleSwitch:DgB(x1 - 36, y, 36, 20) on:remembered clip:p key:@"tune.remember" action:^{
            DgTuneSetRemembered(key, !remembered);
        }];
    } else {
        [_ui card:DgB(x1 - 36, y, 36, 20) color:DgSwitchOff radius:10];
    }

    // 面板空白处挡住点击（:143）
    [_ui addHit:p key:nil action:^{}];
    [ctx popOpacity];
}

// [MAP] TunePanel.kt:148-160 slider
- (void)slider:(CGRect)r f:(CGFloat)f zero:(CGFloat)zero enabled:(BOOL)enabled dragging:(BOOL)dragging {
    DgContext *ctx = _ui.ctx;
    [_ui card:r color:DgTrackColor radius:2];
    DgColor color = enabled ? DgRed : DgTextTertiary;
    CGFloat a = r.origin.x + r.size.width * MIN(f, zero);
    CGFloat b = r.origin.x + r.size.width * MAX(f, zero);
    if (b - a > 0.5f) [_ui card:DgB(a, r.origin.y, b - a, r.size.height) color:color radius:2];
    [_ui card:DgB(r.origin.x + r.size.width * zero - 0.75f, r.origin.y + r.size.height + 4, 1.5f, 5) color:DgTextTertiary radius:0.75f];
    CGFloat kx = r.origin.x + r.size.width * f;
    CGFloat ks = dragging ? 14 : (enabled && [_ui hover:DgExpand(r, 4, 8)]) ? 12 : 10;
    [ctx drawShape:DgB(kx - ks/2, r.origin.y + r.size.height/2 - ks/2, ks, ks)
             style:DgShape(enabled ? DgTextPrimary : DgTextSecondary, ks/2)];
}

// [MAP] TunePanel.kt:162 frac
- (CGFloat)frac:(CGFloat)speed { return (speed - DgMinSpeed) / (DgMaxSpeed - DgMinSpeed); }
// [MAP] TunePanel.kt:164-167 fmtSpeed
- (NSString *)fmtSpeed:(CGFloat)v {
    NSInteger r = lroundf(v * 100);
    if (r % 100 == 0) return [NSString stringWithFormat:@"%ldx", (long)(r / 100)];
    if (r % 10 == 0) return [NSString stringWithFormat:@"%.1fx", v];
    return [NSString stringWithFormat:@"%.2fx", v];
}
// [MAP] TunePanel.kt:169-173 fmtSemitones
- (NSString *)fmtSemitones:(CGFloat)v fractional:(BOOL)fractional {
    if (fabs(v) < 0.05f) return @"0";
    NSString *t = fractional ? [NSString stringWithFormat:@"%.1f", v] : [NSString stringWithFormat:@"%ld", (long)lroundf(v)];
    return v > 0 ? [NSString stringWithFormat:@"+%@", t] : t;
}

// [MAP] TunePanel.kt:178-197 mouseDown
- (BOOL)mouseDown:(int)mx my:(int)my {
    if (!self.open) return NO;
    if (DgContainsInt(_panelRect, mx, my)) {
        DgTuneSetting *s = DgTuneGet([self tuneKey]);
        if (!DgTuneSpeedLocked() && DgContainsInt(DgExpand(_speedRect, 6, 9), mx, my)) {
            _drag = 1; [CalenorUISfx play:CalenorSfxSlider]; [self mouseDrag:mx]; return YES;
        }
        if (!s->_linked && DgContainsInt(DgExpand(_pitchRect, 6, 9), mx, my)) {
            _drag = 2; [CalenorUISfx play:CalenorSfxSlider]; [self mouseDrag:mx]; return YES;
        }
        return NO;
    }
    if (DgContainsInt(_buttonRect, mx, my)) return NO;
    self.open = NO;
    return YES;
}

// [MAP] TunePanel.kt:201-217 mouseDrag
- (void)mouseDrag:(int)mx {
    NSString *key = [self tuneKey];
    DgTuneSetting *s = DgTuneGet(key);
    if (_drag == 1) {
        CGFloat f = (mx - _speedRect.origin.x) / _speedRect.size.width; f = MIN(1, MAX(0, f));
        CGFloat v = DgClampSpeed(DgMinSpeed + f * (DgMaxSpeed - DgMinSpeed));
        if (v != s->_speed) DgTuneUpdate(key, [s withSpeed:@(v) semitones:nil linked:nil eqOn:nil eq:nil]);
    } else if (_drag == 2) {
        CGFloat f = (mx - _pitchRect.origin.x) / _pitchRect.size.width; f = MIN(1, MAX(0, f));
        CGFloat v = DgClampSemitones(-DgMaxSemitones + f * 2 * DgMaxSemitones);
        if (v != s->_semitones) DgTuneUpdate(key, [s withSpeed:nil semitones:@(v) linked:nil eqOn:nil eq:nil]);
    }
}

// [MAP] TunePanel.kt:219-221 mouseUp
- (void)mouseUp { _drag = 0; }
@end

// ================================================================================================
// [MAP] EqPanel.kt:23-252（v1.7.5）
// ================================================================================================
@interface DgEqPanel () {
    DgUi *_ui;
    DgSpring _openAnim, _hoverA, _pressA, _onA;
    CGRect _panelRect, _buttonRect;
    CGRect _bandRects[10];
    int _dragBand;
    // [审查修复-G1] 前级 AUTO 值按 10 段 EQ 缓存：避免每次重绘面板都跑 96 频点 × 10 段的频响扫掠（热路径冗余）。
    float _preampCache[DgEqBands];
    float _preampValue;
    BOOL _preampValid;
}
@end

@implementation DgEqPanel
@synthesize open = _open, onOpen = _onOpen, panelRect = _panelRect;

- (instancetype)initWithUi:(DgUi *)ui {
    if (self = [super init]) {
        _ui = ui;
        _openAnim = DgSpringMake(320, 26, 0); _hoverA = DgSpringMake(300, 26, 0);
        _pressA = DgSpringMake(420, 13, 0); _onA = DgSpringMake(240, 24, 0);
        _dragBand = -1;
    }
    return self;
}
- (BOOL)dragging { return _dragBand >= 0; } // EqPanel.kt:230

- (NSString *)tuneKey {
    DgPlayer *pl = DgPlayer.shared;
    if (pl.external) return nil;
    return pl.current ? pl.current.key : nil;
}
- (BOOL)available { return !DgPlayer.shared.external; }

// [MAP] EqPanel.kt:43-66 drawButton
- (void)drawButton:(CGRect)b cy:(CGFloat)cy {
    _buttonRect = b;
    BOOL enabled = self.available;
    if (!enabled) self.open = NO;
    DgTuneSetting *s = DgTuneGet([self tuneKey]);
    CGFloat o = DgSpringTick(&_onA, (enabled && s.eqActive) ? 1 : 0); o = MIN(1, MAX(0, o));
    CGFloat h = DgSpringTick(&_hoverA, (enabled && ([_ui hover:b] || self.open)) ? 1 : 0); h = MIN(1, MAX(0, h));
    CGFloat k = 1 + DgSpringTick(&_pressA, 0) * 0.14f;
    DgColor base = DgColorMix(DgC(1, 1, 1, 0.07f), DgCardHover, h);
    [_ui card:DgScaled(b, k) color:DgColorMix(base, DgColorA(DgRed, 0.85f), o) radius:9 * k];
    // 图标：五根高低不一的竖条（频谱）
    DgColor c = enabled ? DgTextPrimary : DgIconDisabled;
    CGFloat cx = b.origin.x + b.size.width / 2;
    CGFloat hh[5] = {6, 11, 14, 9, 5};
    for (int i = 0; i < 5; i++) {
        CGFloat x = cx + (i - 2) * 3.2f * k; // EqPanel.kt:57
        CGFloat bh = hh[i] * k;
        [_ui card:DgB(x - 0.8f*k, cy - bh/2, 1.6f*k, bh) color:c radius:0.8f*k]; // :59
    }
    if (enabled) {
        __weak typeof(self) weakSelf = self;
        [_ui addHit:b key:nil action:^{
            typeof(self) strong = weakSelf;
            strong->_pressA.v -= 7;
            strong.open = !strong.open;
            if (strong.open && strong.onOpen) strong.onOpen();
        }];
    }
}

// [MAP] EqPanel.kt:68-186 drawPanel
- (void)drawPanel:(CGRect)bar {
    CGFloat a = DgSpringTick(&_openAnim, self.open ? 1 : 0); a = MIN(1, MAX(0, a));
    if (a < 0.01f) { _panelRect = CGRectZero; return; }
    DgContext *ctx = _ui.ctx;
    NSString *key = [self tuneKey];
    DgTuneSetting *s = DgTuneGet(key);
    CGFloat w = 440, inner = w - 36;

    // 预设先排好行（:81-89）
    CGFloat chipH = 24;
    // [审查修复-G4] 预设标签宽度按 scale 缓存：同一布局内不再每帧做 11 次 CTLine 宽度测量。
    static NSMutableArray<NSNumber *> *sChipW = nil;
    static CGFloat sChipWScale = 0;
    if (sChipW == nil || sChipWScale != _ui.scale) {
        sChipW = [NSMutableArray array];
        sChipWScale = _ui.scale;
        for (int p = 0; p < 11; p++) {
            CGFloat cw = [_ui width:DgI18nText([NSString stringWithUTF8String:gPresets[p].name]) size:11 font:DgFontSemibold] + 22;
            [sChipW addObject:@(cw)];
        }
    }
    NSMutableArray<NSNumber *> *chipW = sChipW;
    NSMutableArray<NSMutableArray<NSNumber *> *> *rows = [NSMutableArray array];
    CGFloat rowW = CGFLOAT_MAX;
    for (NSInteger c = 0; c < 11; c++) {
        CGFloat cw = chipW[c].floatValue;
        if (rowW + 6 + cw > inner) { [rows addObject:[NSMutableArray array]]; rowW = -6; }
        [rows.lastObject addObject:@(c)];
        rowW += 6 + cw;
    }
    CGFloat slidersH = 168;
    CGFloat h = 52 + slidersH + 24 + rows.count * (chipH + 6) + 10 + 52;
    CGFloat right = MIN(DgRight(bar) - 6, _buttonRect.origin.x + _buttonRect.size.width / 2 + w / 2);
    CGRect p = DgB(MAX(bar.origin.x + 6, right - w), bar.origin.y - 10 - h + (1 - a) * 10, w, h);
    _panelRect = p;
    [ctx pushOpacity:a];
    // 【玻璃替换点】EqPanel.kt:96 drawGlass(p, EQ_GLASS)
    [ctx drawGlass:p style:DgGlassCopy(DgGlassSidebar, 22, DgC(0, 0, 0, 0.22f), 20, -4)];
    CGFloat x0 = p.origin.x + 18, x1 = DgRight(p) - 18;

    // 标题、重置、总开关（:101-112）
    [_ui text:DgI18nText(@"Equalizer") x:x0 y:p.origin.y + 18 size:14 color:DgTextPrimary font:DgFontSemibold];
    [_ui toggleSwitch:DgB(x1 - 36, p.origin.y + 16, 36, 20) on:s->_eqOn clip:p key:@"eq.on" action:^{
        DgTuneUpdate(key, [s withSpeed:nil semitones:nil linked:nil eqOn:@(!s->_eqOn) eq:nil]);
    }];
    BOOL anyEq = NO;
    for (int i = 0; i < 10; i++) if (fabs(s.eqArray[i].floatValue) > 0.01f) { anyEq = YES; break; }
    if (anyEq) {
        NSString *label = DgI18nText(@"Reset");
        CGFloat rw = [_ui width:label size:11 font:DgFontSemibold] + 20;
        CGRect rb = DgB(x1 - 36 - 10 - rw, p.origin.y + 14, rw, 24);
        [_ui card:rb color:[_ui hover:rb] ? DgCardHover : DgCard radius:12];
        [_ui text:label x:rb.origin.x + 10 cy:rb.origin.y + 12 size:11 color:DgTextPrimary font:DgFontSemibold];
        [_ui addHit:rb key:nil action:^{
            NSMutableArray *zero = [NSMutableArray array];
            for (int i = 0; i < 10; i++) [zero addObject:@0];
            DgTuneUpdate(key, [s withSpeed:nil semitones:nil linked:nil eqOn:nil eq:zero]);
        }];
    }

    // 滑条：前级 + 刻度 + 10 段（:115-144）
    CGFloat top = p.origin.y + 52;
    CGFloat trackTop = top + 18;
    CGFloat trackH = 112;
    CGFloat labelY = trackTop + trackH + 10;
    CGFloat preW = 40, scaleW = 26;
    CGFloat colW = (inner - preW - scaleW) / DgEqBands;
    BOOL on = s->_eqOn;
    // [审查修复-G1] 仅当 10 段增益发生变化时才重算 AUTO 前级；同值帧直接取缓存。
    CGFloat pre = 0;
    if (on) {
        const float *eq = s.rawEq;
        BOOL same = _preampValid;
        if (same) for (int i = 0; i < DgEqBands; i++) if (eq[i] != _preampCache[i]) { same = NO; break; }
        if (!same) {
            _preampValue = DgAutoPreampDb(eq);
            for (int i = 0; i < DgEqBands; i++) _preampCache[i] = eq[i];
            _preampValid = YES;
        }
        pre = _preampValue;
    }
    CGFloat preCx = x0 + preW / 2;
    NSString *autoLabel = @"AUTO";
    CGFloat aw = [_ui width:autoLabel size:9 font:DgFontSemibold] + 10;
    [_ui card:DgB(preCx - aw/2, top - 2, aw, 14) color:DgColorA(DgGreen, 0.18f) radius:4];
    [_ui text:autoLabel x:preCx - aw/2 + 5 cy:top + 5 size:9 color:DgGreen font:DgFontSemibold];
    [self vSlider:preCx top:trackTop h:trackH db:pre enabled:NO hot:NO];
    [self centered:DgI18nText(@"Preamp") cx:preCx y:labelY size:9.5 color:DgTextTertiary];
    [self centered:[self fmtDb:pre] cx:preCx y:labelY + 13 size:9.5 color:DgTextSecondary];
    CGFloat sx = x0 + preW + scaleW / 2;
    [self centered:@"+12" cx:sx y:trackTop - 4 size:9 color:DgTextTertiary];
    [self centered:@"0" cx:sx y:trackTop + trackH/2 - 4 size:9 color:DgTextTertiary];
    [self centered:@"-12" cx:sx y:trackTop + trackH - 4 size:9 color:DgTextTertiary];
    for (int i = 0; i < DgEqBands; i++) {
        CGFloat cx = x0 + preW + scaleW + colW * (i + 0.5f);
        CGFloat g = s.eqArray[i].floatValue;
        [self centered:[self fmtDb:g] cx:cx y:top size:9.5 color:on ? DgTextSecondary : DgTextTertiary];
        _bandRects[i] = DgB(cx - colW/2, trackTop - 6, colW, trackH + 12);
        [self vSlider:cx top:trackTop h:trackH db:g enabled:on hot:(_dragBand == i || [_ui hover:_bandRects[i]])];
        [self centered:DgEqLabel(i) cx:cx y:labelY size:9.5 color:DgTextTertiary];
    }

    // 预设（:147-168）
    CGFloat y = top + slidersH + 4;
    [_ui text:DgI18nText(@"Presets") x:x0 y:y size:11 color:DgTextSecondary font:DgFontSemibold];
    y += 20;
    NSInteger current = on ? DgPresetMatching(s.rawEq) : -1;
    for (NSArray<NSNumber *> *row in rows) {
        CGFloat x = x0;
        for (NSNumber *pc in row) {
            NSInteger p = pc.integerValue;
            CGFloat cw = chipW[p].floatValue;
            CGRect cb = DgB(x, y, cw, chipH);
            BOOL selected = p == current;
            DgColor fill = selected ? DgColorA(DgRed, 0.85f) : ([_ui hover:cb] ? DgCardHover : DgCard);
            [_ui card:cb color:fill radius:8];
            [_ui text:DgI18nText([NSString stringWithUTF8String:gPresets[p].name]) x:x + 11 cy:y + chipH/2 size:11
                color:selected ? DgTextPrimary : DgTextSecondary font:DgFontSemibold];
            [_ui addHit:cb key:nil action:^{
                NSMutableArray *g = [NSMutableArray array];
                for (int i = 0; i < 10; i++) [g addObject:@(gPresets[p].g[i])];
                DgTuneUpdate(key, [s withSpeed:nil semitones:nil linked:nil eqOn:@YES eq:g]);
            }];
            x += cw + 6;
        }
        y += chipH + 6;
    }

    // 按歌记住（:171-182）
    y += 8;
    CGRect row = DgB(x0 - 6, y, inner + 12, 42);
    [_ui card:row color:DgCard radius:12];
    BOOL canRemember = key != nil;
    BOOL remembered = DgTuneRemembered(key);
    [_ui text:DgI18nText(@"Remember for this song") x:x0 + 4 y:y + 9 size:12
        color:canRemember ? DgTextPrimary : DgTextTertiary font:DgFontSemibold];
    [_ui text:DgI18nText(@"Use this EQ, speed and pitch next time this song plays") x:x0 + 4 y:y + 26 size:9.5 color:DgTextTertiary font:DgFontSemibold];
    CGRect sw = DgB(x1 - 36, y + 11, 36, 20);
    if (canRemember) {
        [_ui toggleSwitch:sw on:remembered clip:p key:@"eq.remember" action:^{ DgTuneSetRemembered(key, !remembered); }];
    } else {
        [_ui card:sw color:DgSwitchOff radius:10];
    }

    [_ui addHit:p key:nil action:^{}];
    [ctx popOpacity];
}

// [MAP] EqPanel.kt:189-200 vSlider
- (void)vSlider:(CGFloat)cx top:(CGFloat)top h:(CGFloat)h db:(CGFloat)db enabled:(BOOL)enabled hot:(BOOL)hot {
    CGRect track = DgB(cx - 2, top, 4, h);
    [_ui card:track color:DgTrackColor radius:2];
    CGFloat f = (DgMaxGain - MIN(DgMaxGain, MAX(-DgMaxGain, db))) / (2 * DgMaxGain);
    CGFloat ky = top + h * f;
    CGFloat mid = top + h / 2;
    DgColor color = enabled ? DgRed : DgTextTertiary;
    if (fabs(ky - mid) > 0.5f) [_ui card:DgB(track.origin.x, MIN(ky, mid), 4, fabs(ky - mid)) color:color radius:2];
    CGFloat ks = (hot && enabled) ? 13 : 11;
    [_ui.ctx drawShape:DgB(cx - ks/2, ky - ks/2, ks, ks)
                style:DgShape(enabled ? DgTextPrimary : DgTextSecondary, ks/2)];
}

// [MAP] EqPanel.kt:202-204 centered
- (void)centered:(NSString *)s cx:(CGFloat)cx y:(CGFloat)y size:(CGFloat)size color:(DgColor)color {
    // R30 项13：水平/垂直居中交给 DgUi 双向居中原语（宽度实测定位在本层，不再手算 w/2）。
    [_ui text:s cx:cx cy:y size:size color:color font:DgFontSemibold];
}

// [MAP] EqPanel.kt:206-210 fmtDb
- (NSString *)fmtDb:(CGFloat)v {
    if (fabs(v) < 0.05f) return @"0";
    NSString *t = fabs(v - round(v)) < 0.05f ? [NSString stringWithFormat:@"%ld", (long)lroundf(v)] : [NSString stringWithFormat:@"%.1f", v];
    return v > 0 ? [NSString stringWithFormat:@"+%@", t] : t;
}

// [MAP] EqPanel.kt:215-228 mouseDown
- (BOOL)mouseDown:(int)mx my:(int)my {
    if (!self.open) return NO;
    if (DgContainsInt(_panelRect, mx, my)) {
        for (int i = 0; i < DgEqBands; i++) if (DgContainsInt(_bandRects[i], mx, my)) {
            _dragBand = i; [CalenorUISfx play:CalenorSfxSlider]; [self mouseDrag:my]; return YES;
        }
        return NO;
    }
    if (DgContainsInt(_buttonRect, mx, my)) return NO;
    self.open = NO;
    return YES;
}

// [MAP] EqPanel.kt:232-247 mouseDrag
- (void)mouseDrag:(int)my {
    int i = _dragBand;
    if (i < 0) return;
    CGRect r = _bandRects[i];
    CGFloat trackTop = r.origin.y + 6;
    CGFloat trackH = r.size.height - 12;
    CGFloat f = (my - trackTop) / trackH; f = MIN(1, MAX(0, f));
    CGFloat v = DgClampGain(DgMaxGain - f * 2 * DgMaxGain);
    NSString *key = [self tuneKey];
    DgTuneSetting *s = DgTuneGet(key);
    if (v != s.eqArray[i].floatValue || !s->_eqOn) {
        NSMutableArray *g = [s.eqArray mutableCopy];
        g[i] = @(v);
        DgTuneUpdate(key, [s withSpeed:nil semitones:nil linked:nil eqOn:@YES eq:g]);
    }
}

// [MAP] EqPanel.kt:249-251 mouseUp
- (void)mouseUp { _dragBand = -1; }
@end

// ================================================================================================
// [MAP] PlayerBar.kt:21-350（v1.7.5）
// ================================================================================================
static const CGFloat kProgressInset = 72; // PlayerBar.kt:355 PROGRESS_INSET

@interface DgBar () {
    DgScreen *_screen;
    DgUi *_ui;
    DgTunePanel *_tune;
    DgEqPanel *_eq;

    NSString *_lastSubtitle;
    int64_t _subtitleAt, _lastSkipNotice, _lastBlockedNotice;
    NSMutableSet *_failedMembers;
    CGRect _progRect, _volRect, _volHitRect;
    BOOL _seeking;
    BOOL _volDragging;
    CGFloat _seekFraction;

    DgAnim *_prevA, *_playA, *_nextA, *_queueA, *_shuffleA, *_repeatA;
    DgSpring _playMorph, _progKnob;
    // R27 B4：♥ 点赞 / ☆ 收藏按钮已从底栏整块删除（点赞/收藏迁黑胶唱片页，由另一 worker 接线）；
    // 成员 _likeA/_likePopAt/_favA/_favPopAt/_favOn 随按钮一并移除。
}
@end

@implementation DgBar
#pragma mark - R26 C7：☆ 收藏（加入歌单）选择器

// 用系统 actionSheet/alert 承载歌单列表：后端 DgLibrary.loadAddTargets / addToPlaylist:track: 已存在，
// 之前只是没人接 UI。选 alert 样式避免 iPad 上 actionSheet 需要 popover anchor。
- (void)presentAddToPlaylistFor:(DgTrack *)t {
    if (t == nil || t.tid <= 0) {
        [DgLibrary.shared showTemporaryStatus:@"当前没有可收藏的歌曲" durationMs:2500];
        return;
    }
    // R26 C7 定稿：收藏必须真写进网易云账号 → 先判登录态，未登录直接提示去登录，不弹空歌单列表。
    if (![CalenorMusicAuth shared].hasSession) {
        [DgLibrary.shared showTemporaryStatus:@"请先在设置里登录网易云，再收藏歌曲" durationMs:3200];
        return;
    }
    UIViewController *vc = [self dgHostViewController];
    if (!vc) {
        [DgLibrary.shared showTemporaryStatus:@"找不到可用窗口，无法打开歌单列表" durationMs:2500];
        return;
    }
    NSArray<DgPlaylist *> *targets = DgLibrary.shared.addTargets;
    if (targets.count == 0) {
        // 首次点击先拉一次；拉到再弹
        if (DgLibrary.shared.addTargetsLoading) return;
        [DgLibrary.shared loadAddTargets];
        [DgLibrary.shared showTemporaryStatus:@"正在读取你的歌单…" durationMs:2500];
        return;
    }
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"收藏到歌单"
                                                               message:t.name.length ? t.name : nil
                                                        preferredStyle:UIAlertControllerStyleAlert];
    // R27 B4：底栏 ☆ 按钮已删，本选择器与真实写口（POST /playlist/tracks）保留供黑胶唱片页复用。
    // 失败提示由 DgLibrary.addToPlaylist:track:completion: 统一展示；底栏不再写任何按钮 UI 状态。
    for (DgPlaylist *p in targets) {
        NSString *title = p.name.length ? p.name : @"未命名歌单";
        if (p.trackCount > 0) title = [NSString stringWithFormat:@"%@（%ld 首）", title, (long)p.trackCount];
        [ac addAction:[UIAlertAction actionWithTitle:title
                                               style:UIAlertActionStyleDefault
                                             handler:^(UIAlertAction *action) {
                                                 (void)action;
                                                 [DgLibrary.shared addToPlaylist:p track:t completion:^(BOOL ok) {
                                                     (void)ok; // R27：底栏无收藏态 UI；成功/失败反馈由 Data.m 状态条负责
                                                 }];
                                             }]];
    }
    [ac addAction:[UIAlertAction actionWithTitle:@"取消"
                                           style:UIAlertActionStyleCancel
                                         handler:^(UIAlertAction *action) { (void)action; }]];
    [vc presentViewController:ac animated:YES completion:nil];
}

// DgBar 不是 UIView，不能走 responder 链；改用插件统一的 active scene 找 keyWindow 的 rootViewController。
- (nullable UIViewController *)dgHostViewController {
    UIWindowScene *scene = CalenorActiveWindowScene();
    if (!scene) return nil;
    for (UIWindow *w in scene.windows) {
        if (w.isKeyWindow && w.rootViewController) return w.rootViewController;
    }
    for (UIWindow *w in scene.windows) {
        if (w.rootViewController) return w.rootViewController;
    }
    return nil;
}

@synthesize tune = _tune, eq = _eq;

- (instancetype)initWithScreen:(DgScreen *)screen { // PlayerBar.kt:21
    if (self = [super init]) {
        _screen = screen;
        _ui = screen.ui;
        _tune = [[DgTunePanel alloc] initWithUi:_ui];
        _eq = [[DgEqPanel alloc] initWithUi:_ui];
        __weak typeof(self) weakSelf = self;
        // PlayerBar.kt:24-25 onOpen：同时只开一个面板
        _tune.onOpen = ^{ weakSelf.eq.open = NO; };
        _eq.onOpen = ^{ weakSelf.tune.open = NO; };

        _lastSubtitle = @"";
        _lastSkipNotice = 0; _lastBlockedNotice = 0;
        _failedMembers = [NSMutableSet set];
        _seeking = NO; _seekFraction = 0;

        _prevA = [DgAnim new]; _playA = [DgAnim new]; _nextA = [DgAnim new];
        _queueA = [DgAnim new]; _shuffleA = [DgAnim new]; _repeatA = [DgAnim new];
        _playMorph = DgSpringMake(320, 26, 0);
        _progKnob = DgSpringMake(300, 26, 0);
    }
    return self;
}

// [MAP] PlayerBar.kt:27 popupRect
- (CGRect)popupRect {
    return _eq.panelRect.size.width > 0 ? _eq.panelRect : _tune.panelRect;
}

// [MAP] PlayerBar.kt:58-228 draw
- (void)draw:(CGRect)bar {
    DgContext *ctx = _ui.ctx;
    [self drawPanel:bar];
    DgTrack *t = DgPlayer.shared.shownTrack;
    // 【A11/A17 裁决 pt 锚定】源码坐标为 1280×800 基准逻辑值，ctx 已 pushScale(scale)；
    // 屏幕 pt 值换算回基准逻辑坐标：值 / ui.scale（与 CalenorDangoScreen.m:435 barH=84/scale 同口径）。
    CGFloat sc = _ui.scale > 0 ? _ui.scale : 1;
    CGFloat coverSize = 56.0 / sc;     // C5：封面略放大（A11 原 52pt → 56pt）；外框尺寸不动
    CGFloat coverRadius = 16.0 / sc;  // C5：软圆角（原 12pt → 16pt；非全圆、非棱角分明）
    CGFloat titleSize = 17.0 / sc;     // A11：歌名 17pt 粗
    CGFloat artistSize = 14.0 / sc;     // A11：歌手 14pt
    CGFloat timeSize = 14.0 / sc;      // A11：时间 14pt
    // 上面一排放封面、按钮和音量（B10：84pt 栏内垂直居中），下面是进度条 + 固定宽时间槽
    CGFloat ry = bar.origin.y + bar.size.height / 2;

    // 左：封面 + 歌名 / 歌手（:66-71；尺寸按 A11 覆盖，y 居中按 B10 取栏高中线）
    CGFloat cs = coverSize;
    CGRect coverBox = DgB(bar.origin.x + kProgressInset, ry - cs / 2, cs, cs);
    // 【-36 R3】底栏封面三态占位；key 与 trackRounded 内部构造一致（Data.m:746）
    UIImage *barTex = t ? [DgCovers.shared trackRounded:t factor:0.27f] : nil;
    NSString *barKey = t ? [DgCovers trackKey:t factor:0.27f] : @""; // -37 J10
    if (barTex) [_ui drawCover:coverBox tex:barTex radius:coverRadius];
    else DgDrawCoverPlaceholder(_ui, coverBox, coverRadius, [DgCovers.shared stateForKey:barKey]);
    [ctx drawShape:coverBox style:DgShapeBorder(DgColorTransparent, coverRadius, 1, DgC(1, 1, 1, 0.10f))];
    // C6：点封面 → 黑胶唱片页（show 幂等：已在屏仅置顶刷新；命中表仍由底栏注册，不碰 Screen 裁决链）
    [_ui addHit:coverBox key:nil action:^{ [[CalenorVinylPlayerPopup shared] show]; }];
    CGFloat infoX = DgRight(coverBox) + 12;

    // 【B10】时间槽：左时间贴封面右侧固定宽，右时间贴栏右内边距；歌名宽度扣除左右时间槽与中央控件占位
    int64_t dur = DgPlayer.shared.shownDurationMs;
    int64_t pos = DgPlayer.shared.shownPositionMs;
    NSString *l = DgFmtTime((_seeking && dur > 0) ? (int64_t)(_seekFraction * dur) : pos);
    NSString *rgt = DgFmtTime(dur);
    CGFloat timeLW = [_ui width:l size:timeSize font:DgFontSemibold];
    CGFloat timeRW = [_ui width:rgt size:timeSize font:DgFontSemibold];
    CGFloat timeSlotW = MAX(timeLW, timeRW) + 6;
    CGFloat titleX = infoX + timeSlotW + 10;
    CGFloat rightTimeX = DgRight(bar) - kProgressInset - timeSlotW;

    // R27 B4：♥ 点赞 / ☆ 收藏按钮已删（迁黑胶页）；标题右侧不再为两颗按钮留 44 宽占位。
    CGFloat leftLimit = bar.origin.x + bar.size.width / 2 - 96; // :74
    CGFloat infoRight = MIN(leftLimit, rightTimeX - 10);
    CGFloat infoW = infoRight - titleX - 8;
    infoW = MIN(220, MAX(40, infoW));
    NSString *title = t.name ?: DgI18nText(@"Not playing");
    NSString *titleTrim = t ? DgCachedTrimTag(t, 0, title, infoW, titleSize, DgFontSemibold, _ui.mt)
                            : [_ui trim:title maxW:infoW size:titleSize font:DgFontSemibold];
    [_ui text:titleTrim x:titleX y:coverBox.origin.y + 12 size:titleSize color:DgTextPrimary font:DgFontSemibold];

    NSString *sub;
    if (!t) { sub = @"-"; }
    else if (!DgPlayer.shared.external && DgPlayer.shared.message.length > 0) { sub = DgI18nMessage(DgPlayer.shared.message); }
    else { sub = [t.artists componentsJoinedByString:@" / "]; }

    // :84-88 一起听：房主没开"允许成员控制"时点了切歌 / 暂停 / 拖进度
    int64_t blockedAt = DgPlayer.shared.blockedNotice;
    if (_lastBlockedNotice != blockedAt) {
        _lastBlockedNotice = blockedAt;
        if (blockedAt != 0) [DgLibrary.shared showTemporaryStatus:DgI18nText(@"The host has turned off member control. You can only follow the host's music.") durationMs:3000];
    }
    int64_t skipAt = DgPlayer.shared.skipNotice;
    if (_lastSkipNotice != skipAt) {
        _lastSkipNotice = skipAt;
        int64_t remaining = 5000000000LL - (DgNowNanos() - skipAt);
        if (skipAt != 0 && remaining > 0) {
            [DgLibrary.shared showTemporaryStatus:DgI18nText(@"This song could not be played. Skipped to the next song.") durationMs:remaining / 1000000];
        }
    }
    // :97-103 一起听成员失败：无后端 → failures 恒空集合（差异点 D2）；R20-P5 去掉每帧空集合/拷贝/差集分配
    _failedMembers = nil;

    if (![sub isEqualToString:_lastSubtitle]) { _lastSubtitle = sub; _subtitleAt = DgNowNanos(); }
    CGFloat overflow = [_ui width:sub size:artistSize] - infoW;
    if (DgPlayer.shared.message.length > 0 && overflow > 0) {
        int64_t seconds = (DgNowNanos() - _subtitleAt);
        CGFloat travel = overflow / 28.0;
        CGFloat phase = (seconds / 1e9);
        phase = fmod(phase, travel * 2 + 3);
        CGFloat offset;
        if (phase < 1.5) offset = 0;
        else if (phase < 1.5 + travel) offset = (phase - 1.5) * 28;
        else if (phase < 3 + travel) offset = overflow;
        else offset = overflow - (phase - 3 - travel) * 28;
        [_ui beginClip:DgB(titleX, coverBox.origin.y + 26, infoW, 20)];
        [_ui text:sub x:titleX - offset y:coverBox.origin.y + 30 size:artistSize color:DgTextSecondary];
        [_ui endClip];
    } else if (t != nil && DgPlayer.shared.message.length == 0) {
        // :121 歌手名可以点，打开歌手页
        DgDrawArtistLinks(_screen, t, titleX, coverBox.origin.y + 30, infoW, artistSize, DgTextSecondary, CGRectZero, NO);
    } else {
        [_ui text:[_ui trim:sub maxW:infoW size:artistSize] x:titleX y:coverBox.origin.y + 30 size:artistSize color:DgTextSecondary];
    }

    // R27 B4：♥/☆ 两颗按钮的绘制、addHit 命中、动画成员与初始化已整块删除；
    // presentAddToPlaylistFor: 与 dgHostViewController 两个方法保留（供黑胶唱片页复用，见文件上方 R26 C7 段）。

    // 中：上一首 / 播放 / 下一首 / 队列（:135-140）
    CGFloat cx = bar.origin.x + bar.size.width / 2;
    CGFloat cy = ry;
    CGRect playB = DgB(cx - 24, cy - 24, 48, 48);
    CGRect prevB = DgB(cx - 62 - 16, cy - 16, 32, 32);
    CGRect nextB = DgB(cx + 62 - 16, cy - 16, 32, 32);
    CGRect queueB = DgB(cx + 112 - 16, cy - 16, 32, 32);
    CGFloat kPrev = [self button:prevB anim:_prevA];
    CGFloat kPlay = [self drawPlayDisc:playB];
    CGFloat kNext = [self button:nextB anim:_nextA];
    CGFloat kQueue = [self button:queueB anim:_queueA];

    // :146-158 播放 ↔ 暂停：两个图标交叉淡入淡出
    CGFloat p = DgSpringTick(&_playMorph, DgPlayer.shared.shownState == DgStatePLAYING ? 1 : 0); p = MIN(1, MAX(0, p));
    if (p > 0.01f) {
        [ctx pushOpacity:p];
        CGFloat bh = 16 * kPlay * (0.55f + 0.45f * p);
        DgColor discGlyph = DgColorA(DgColorBlack, 0.92f); // C2：白钮上的深色图标（原 DgTextPrimary 为近白，白钮上不可见）
        [_ui card:DgB(cx - 6*kPlay, cy - bh/2, 4*kPlay, bh) color:discGlyph radius:1.5f];
        [_ui card:DgB(cx + 2*kPlay, cy - bh/2, 4*kPlay, bh) color:discGlyph radius:1.5f];
        [ctx popOpacity];
    }
    if (p < 0.99f) {
        [ctx pushOpacity:1 - p];
        [_ui tri:1 cx:cx + 1.5*kPlay cy:cy h:18*kPlay*(1 - 0.35*p) w:0.83f*18*kPlay*(1 - 0.35*p) color:DgColorA(DgColorBlack, 0.92f)]; // 【-34 B-GLYPH】实测 play 三角 h≈1.0s/w≈0.83s
        [ctx popOpacity];
    }
    // :160-165 ⏮ = 竖条 + ◀，⏭ = ▶ + 竖条
    CGFloat pc = prevB.origin.x + 14;
    [_ui card:DgB(pc - 6*kPrev, cy - 5.5*kPrev, 2.2*kPrev, 11*kPrev) color:DgTextPrimary radius:1];
    [_ui tri:-1 cx:pc + 2.5*kPrev cy:cy h:0.72f*12*kPrev w:0.62f*12*kPrev color:DgTextPrimary]; // 【-34 B-GLYPH】实测 prev/next 三角 h≈0.72s/w≈0.62s
    CGFloat nc = nextB.origin.x + 14;
    [_ui tri:1 cx:nc - 2.5*kNext cy:cy h:0.72f*12*kNext w:0.62f*12*kNext color:DgTextPrimary];
    [_ui card:DgB(nc + 3.8*kNext, cy - 5.5*kNext, 2.2*kNext, 11*kNext) color:DgTextPrimary radius:1];
    CGFloat q = DgSpringTick(&_queueA->on, DgScreenState.shared.page == DgPageQUEUE ? 1 : 0);
    [_ui icon:@"≡" cx:queueB.origin.x + 14 cy:cy size:14*kQueue color:DgColorMix(DgTextPrimary, DgRed, q)];
    // R25：底栏播放控制专属音效（播放/暂停带低频「咚」，上一首/下一首更轻更快），与普通 Click 区分层次
    [_ui addHit:prevB key:nil action:^{ self->_prevA->press.v -= 7; [CalenorUISfx play:CalenorSfxTrack]; [DgPlayer.shared prev]; }];
    [_ui addHit:playB key:nil action:^{ self->_playA->press.v -= 7; [CalenorUISfx play:CalenorSfxPlay]; [DgPlayer.shared togglePause]; }];
    [_ui addHit:nextB key:nil action:^{ self->_nextA->press.v -= 7; [CalenorUISfx play:CalenorSfxTrack]; [DgPlayer.shared next]; }];
    [_ui addHit:queueB key:nil action:^{
        self->_queueA->press.v -= 7;
        if (DgScreenState.shared.page == DgPageQUEUE) { [self->_screen goBackOrHome]; } else { [self->_screen go:DgPageQUEUE]; }
    }];

    // 进度条（:177-197；B10：进度条夹在左右固定宽时间槽之间，不再横贯封面/控件）
    CGFloat leftTimeRight = infoX + timeSlotW;
    CGFloat progX = leftTimeRight + 10;
    CGFloat progW = MAX(10, rightTimeX - 10 - progX);
    // R122：用户要求进度条位置往下调一点点（底栏进度条 -11 → -8；时间文字保持原位不动）
    _progRect = DgB(progX, DgBottom(bar) - 8, progW, 3);
    CGFloat kn = DgSpringTick(&_progKnob, (_seeking || DgContainsInt(DgExpand(_progRect, 0, 6), _ui.mx, _ui.my)) ? 1 : 0);
    kn = MIN(1.2, MAX(0, kn));
    [_ui text:l x:infoX y:_progRect.origin.y - 17 size:timeSize color:DgColorA(DgTextPrimary, 0.9f) font:DgFontSemibold];
    [_ui text:rgt x:DgRight(bar) - kProgressInset - timeRW y:_progRect.origin.y - 17 size:timeSize color:DgTextTertiary font:DgFontSemibold];
    CGFloat thick = 3 + 2 * MIN(kn, 1);
    CGRect lane = DgB(_progRect.origin.x, _progRect.origin.y + 1.5 - thick/2, _progRect.size.width, thick);
    [_ui card:lane color:DgC(1, 1, 1, 0.08f) radius:thick / 2];
    if (dur > 0) {
        CGFloat f = _seeking ? _seekFraction : (CGFloat)MIN(1.0, MAX(0.0, (double)pos / dur));
        [_ui card:DgB(lane.origin.x, lane.origin.y, MAX(thick, lane.size.width * f), lane.size.height) color:DgRed radius:thick / 2];
        if (kn > 0.01f) {
            CGFloat kx = lane.origin.x + lane.size.width * f;
            CGFloat ks = 12 * kn;
            [ctx drawShape:DgB(kx - ks/2, _progRect.origin.y + 1.5 - ks/2, ks, ks) style:DgShape(DgRed, ks/2)];
        }
    }

    // 右：单曲循环 / 随机 + 音量（:200-225；A24：右侧控制簇整体 ×1.1，命中区与间距比例同步）
    CGFloat vy = ry;
    CGFloat ck = 1.1;
    CGFloat rightEdge = DgRight(bar) - kProgressInset - 14;
    CGFloat rightSpace = rightEdge - (cx + 112 + 28);
    BOOL showToggles = rightSpace >= 310;
    // R27 B5：右簇（EQ/变速/扬声器/音量）左缘与队列（≡）按钮右缘留 12 逻辑点硬间隙；
    // 命中盒与视觉一起让位，右簇任何宽度都不压入中央切歌/队列按钮命中区（R25 命中裁决链不动）。
    CGFloat clusterGap = 12.0f;
    CGFloat clusterMinX = DgRight(queueB) + clusterGap;
    // R27 B5：变速/EQ 工具按钮 32×28 → 36×34（命中与视觉各放大一档，原尺寸偏小）；循环/随机指标不变。
    CGFloat toolBtnW = 36.0f * ck, toolBtnH = 34.0f * ck;
    CGFloat toolFixX = (showToggles ? 192.0f : 112.0f) * ck; // EQ/变速/循环随机 相对音量条左伸偏移（与原 tuneX 口径一致）
    // 音量条可用宽 = 右缘 − 右簇左界 − 工具按钮宽 − 扬声器/间距 46（沿用原 :1114 口径）；
    // 优先压缩音量条宽度守住间隙，音量条下限 40（原 48），拖拽命中仍在。
    CGFloat volW = rightEdge - clusterMinX - toolFixX - toolBtnW - 46.0f;
    volW = MIN(110.0f, MAX(40.0f, volW));
    _volRect = DgB(rightEdge - volW, vy - 2 * ck, volW, 4 * ck);
    // R99：音量条可见只有 4pt 高，手指很难按中。命中区单独放大到约 36pt 高、左右各多 12pt，
    // 和视觉分开；拖出条外也继续跟手到 0/1，不再出现“往左拖不过去”。
    _volHitRect = DgExpand(_volRect, 12 * ck, 14 * ck);
    if (_volHitRect.size.height < 36.0f * ck) {
        CGFloat extra = (36.0f * ck - _volHitRect.size.height) * 0.5f;
        _volHitRect = CGRectInset(_volHitRect, 0, -extra);
    }
    [self speaker:_volRect.origin.x - 22 * ck cy:vy loud:NO scale:ck];
    [self speaker:DgRight(_volRect) + 9 * ck cy:vy loud:YES scale:ck];
    [_ui card:_volRect color:DgTrackColor radius:2];
    [_ui card:DgB(_volRect.origin.x, _volRect.origin.y, MAX(4, _volRect.size.width * DgPlayer.shared.volume), _volRect.size.height) color:DgRed radius:2];
    CGFloat knobX = _volRect.origin.x + _volRect.size.width * DgPlayer.shared.volume;
    CGFloat knobSize = 10 * ck;
    [ctx drawShape:DgB(knobX - knobSize / 2, vy - knobSize / 2, knobSize, knobSize) style:DgShape(DgTextPrimary, knobSize / 2)];

    CGFloat btnW = 32 * ck, btnH = 28 * ck, btnY = vy - btnH / 2;
    CGFloat toolBtnY = vy - toolBtnH / 2; // R27 B5：工具按钮垂直居中随 34 高重算
    if (showToggles) {
        CGRect shB = DgB(_volRect.origin.x - 72 * ck, btnY, btnW, btnH);
        [self toggleButton:shB vy:vy on:DgPlayer.shared.shuffle anim:_shuffleA glyph:@"⇄" action:^{ DgPlayer.shared.shuffle = !DgPlayer.shared.shuffle; }];
        CGRect repeatB = DgB(shB.origin.x - 40 * ck, btnY, btnW, btnH);
        [self toggleButton:repeatB vy:vy on:DgPlayer.shared.repeatOne anim:_repeatA glyph:@"↻" action:^{ DgPlayer.shared.repeatOne = !DgPlayer.shared.repeatOne; }];
    }
    // 变速变调：在随机 / 单曲循环左边；窗口窄、那两个藏起来时紧挨着音量（:222）
    CGFloat tuneX = showToggles ? _volRect.origin.x - 152 * ck : _volRect.origin.x - 72 * ck;
    [_tune drawButton:DgB(tuneX, toolBtnY, toolBtnW, toolBtnH) cy:vy];
    // 均衡器：再往左一个（:225）
    [_eq drawButton:DgB(tuneX - 40 * ck, toolBtnY, toolBtnW, toolBtnH) cy:vy];
    [_tune drawPanel:bar];
    [_eq drawPanel:bar];
}

// [MAP] PlayerBar.kt:233-238 drawPanel
- (void)drawPanel:(CGRect)bar {
    CGFloat glowW = bar.size.width * 0.6;
    DgShadow glowShadow = DgShadowMake(DgColorA(DgRed, 0.12f), 30, 0, -6);
    DgShapeStyle glow = DgShape(DgColorTransparent, 18);
    glow.shadow = glowShadow;
    [_ui.ctx drawShape:DgB(bar.origin.x + (bar.size.width - glowW) / 2, DgBottom(bar) - 40, glowW, 36) style:glow];
    // 【玻璃替换点】PlayerBar.kt:237 drawGlass(bar, BAR_GLASS)
    // 【A12】底栏只登记玻璃槽（drawGlass → 宿主 syncGlass 毛玻璃），不自绘不透明底；
    //        玻璃关闭时由 Core DgContext.drawGlass 走 g.fallback + g.tint 浅色退化（CalenorDangoCore.m:324-329）。
    // 【A22】圆角 25pt（=面板圆角；取代 -34 轮 42pt 胶囊裁决），pt→基准逻辑：25 / ui.scale。
    //        tint 与面板统一为 DgGlassWindow.tint 原值，替换 BAR_GLASS 自有 tint。
    //        离底抬升 12pt、左右内缩 16pt 由宿主 barRect 承担，本侧按传入 barRect 绘制。
    // R26 C1（用户定稿）：圆角按 iPadOS Dock 实测比例走，配 continuous corner curve（squircle），不用正圆弧。
    // 宿主侧 CalenorDangoScreen.m syncGlass 对 materialTag=3（底栏）同步设 cornerCurve = kCACornerCurveContinuous。
    // R27 B2：棱角稍微往方走一点点 —— 系数 0.39 → 0.35（收一档微调；底栏高宽尺寸不动，用户锁定口径）。
    CGFloat barRadius = bar.size.height * 0.35f;
    DgGlassStyle barGlass = DgGlassCopy(DgGlassSidebar, barRadius, DgC(0, 0, 0, 0.10f), 14, -3);
    barGlass.tint = DgGlassWindow.tint;
    [_ui.ctx drawGlass:bar style:barGlass material:3];
}

// [MAP] PlayerBar.kt:244-258 drawPlayDisc
- (CGFloat)drawPlayDisc:(CGRect)b {
    DgContext *ctx = _ui.ctx;
    CGFloat hover = DgSpringTick(&_playA->hover, [_ui hover:b] ? 1 : 0); hover = MIN(1, MAX(0, hover));
    CGFloat k = 1 + DgSpringTick(&_playA->press, 0) * 0.14f + hover * 0.06f;
    if (DgPlayer.shared.shownState == DgStatePLAYING) {
        double phase = DgNowNanos() / 1e9;
        phase = fmod(phase, 2.8) / 2.8;
        // C3：波纹加强——双环错开、扩散幅度 0.4→0.85、描边 1.5→2.2；颜色由红改为淡白色
        for (int i = 0; i < 2; i++) {
            double p = phase - i * 0.22;
            if (p < 0.0 || p > 0.7) continue;
            CGFloat pf = (CGFloat)(p / 0.7);
            CGRect ring = DgScaled(b, k * (1.0 + 0.85 * pf));
            DgColor rc = DgC(1.0, 1.0, 1.0, 0.55 * (1.0 - pf));
            [ctx drawShape:ring style:DgShapeBorder(DgColorTransparent, ring.size.height / 2, 2.2f, rc)];
        }
    }
    CGRect disc = DgScaled(b, k);
    // C2：播放圆钮由红色实心改为白色实心（钮内图标同步改深色，见 draw: 暂停条/三角）
    [ctx drawShape:disc style:DgShape(DgC(1.0, 1.0, 1.0, 1.0), disc.size.height / 2)];
    return k;
}

// [MAP] PlayerBar.kt:261-269 button
- (CGFloat)button:(CGRect)b anim:(DgAnim *)a {
    CGFloat h = DgSpringTick(&a->hover, [_ui hover:b] ? 1 : 0); h = MIN(1, MAX(0, h));
    CGFloat k = 1 + DgSpringTick(&a->press, 0) * 0.14f + h * 0.04f;
    if (h > 0.01f) {
        CGRect d = DgScaled(b, k);
        DgColor c = DgColorA(DgCardHover, DgCardHover.a * h);
        [_ui.ctx drawShape:d style:DgShape(c, d.size.height / 2)];
    }
    return k;
}

// [MAP] PlayerBar.kt:272-283 toggleButton（随机 / 单曲循环）
- (void)toggleButton:(CGRect)b vy:(CGFloat)vy on:(BOOL)on anim:(DgAnim *)a glyph:(NSString *)glyph action:(void(^)(void))action {
    CGFloat h = DgSpringTick(&a->hover, [_ui hover:b] ? 1 : 0); h = MIN(1, MAX(0, h));
    CGFloat k = 1 + DgSpringTick(&a->press, 0) * 0.14f;
    DgColor base = DgColorMix(DgC(1, 1, 1, 0.07f), DgCardHover, h);
    // C4 根因修复：旧实现把选中态弹簧 `on`(o) 以 DgRed 0.85 透明度混进卡片底色（旧下行 DgColorMix(base, DgColorA(DgRed,0.85), o)）。
    // 点击 ⇄ → shuffle 翻转为 YES → 下一帧 on=YES → o 弹簧到 1 → 卡片背景被染红；状态本身没有卡住（shuffle/repeatOne
    // 由 CalenorConfig 持久化，Data.m:545-546），错误在于着色分支：选中态红色被染到背景卡片上。现底色只走 hover 中性色，选中态不再染红。
    [_ui card:DgScaled(b, k) color:base radius:9 * k];
    CGFloat glyphK = b.size.width / 32.0; // A24：按钮命中区已 ×1.1，图标随按钮宽度同比例
    [_ui icon:glyph cx:b.origin.x + b.size.width / 2 cy:vy size:14 * k * glyphK color:DgTextPrimary];
    [_ui addHit:b key:nil action:^{
        a->press.v -= 7;
        action();
    }];
}

// [MAP] PlayerBar.kt:286-293 speaker（A24：scale=右侧控制簇 ×1.1，几何与命中比例同步）
- (void)speaker:(CGFloat)x cy:(CGFloat)cy loud:(BOOL)loud scale:(CGFloat)k {
    [_ui card:DgB(x, cy - 2.5 * k, 3.5 * k, 5 * k) color:DgTextSecondary radius:1 * k];
    [_ui card:DgB(x + 3 * k, cy - 5 * k, 3.5 * k, 10 * k) color:DgTextSecondary radius:1.2f * k];
    if (loud) {
        [_ui card:DgB(x + 8.5 * k, cy - 2.5 * k, 1.4 * k, 5 * k) color:DgTextSecondary radius:0.7f * k];
        [_ui card:DgB(x + 11.5 * k, cy - 4.5 * k, 1.4 * k, 9 * k) color:DgTextSecondary radius:0.7f * k];
    }
}

// [MAP] PlayerBar.kt:296-311 mouseDown
- (BOOL)isAdjusting {
    return _seeking || _volDragging || [_tune dragging] || [_eq dragging];
}
- (BOOL)isVolumeDragging { return _volDragging; } // R107：宿主逐帧记录 volumeDrag 会话

- (BOOL)mouseDown:(int)mx my:(int)my {
    if ([_tune mouseDown:mx my:my]) return YES;
    if ([_eq mouseDown:mx my:my]) return YES;
    if (DgContainsInt(DgExpand(_progRect, 0, 6), mx, my)) {
        if (DgPlayer.shared.shownDurationMs > 0) {
            _seeking = YES;
            _seekFraction = [self fractionAt:mx];
        }
        return YES;
    }
    if (DgContainsInt(_volHitRect, mx, my)) {
        _volDragging = YES;
        CalenorPerfVolumeDragBegin(); // R107：音量拖动会话开始（帧耗/UI 值/引擎值/音频写入）
        [self setVolumeAt:mx];
        return YES;
    }
    return NO;
}

// [MAP] PlayerBar.kt:314-328 mouseDrag
- (void)mouseDrag:(int)mx my:(int)my {
    if (_tune.dragging) { [_tune mouseDrag:mx]; return; }
    if (_eq.dragging) { [_eq mouseDrag:my]; return; }
    if (_seeking) { _seekFraction = [self fractionAt:mx]; return; }
    if (_volDragging) {
        [self setVolumeAt:mx];
    }
}

// [MAP] PlayerBar.kt:331-338 mouseUp
- (void)mouseUp {
    [_tune mouseUp];
    [_eq mouseUp];
    if (_volDragging) CalenorPerfVolumeDragEnd(); // R107：会话收口
    _volDragging = NO;
    [DgPlayer.shared persistVolume]; // R68：抬手强制应用最终音量并落盘
    if (!_seeking) return;
    _seeking = NO;
    int64_t dur = DgPlayer.shared.shownDurationMs;
    if (dur > 0) [DgPlayer.shared seek:(int64_t)(_seekFraction * dur)];
}

// [MAP] PlayerBar.kt:340-341 fractionAt
- (CGFloat)fractionAt:(int)x {
    if (_progRect.size.width <= 0) return 0;
    CGFloat f = (x - _progRect.origin.x) / _progRect.size.width;
    return MIN(1, MAX(0, f));
}

// [MAP] PlayerBar.kt:343-349 setVolumeAt
- (void)setVolumeAt:(int)x {
    if (_volRect.size.width <= 0) return; // 音量条还没画出来（宽度是 0）时算出来是 NaN
    CalenorPanelPerfScopeEnter(CalenorPanelPerfTagVolumeDrag);
    CGFloat v = (x - _volRect.origin.x) / _volRect.size.width;
    v = MIN(1, MAX(0, v));
    [DgPlayer.shared setVolumeLive:v]; // R107：主线程立即更新目标值；音频写入串行队列限频后台执行
    CalenorPanelPerfScopeExit(CalenorPanelPerfTagVolumeDrag);
}
@end

NS_ASSUME_NONNULL_END
