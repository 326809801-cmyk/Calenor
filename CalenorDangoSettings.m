// CalenorDangoSettings.m — DangoMusic v1.7.5（tag 93286a4）SettingsPage.kt 1:1 命令式等价转译
// 源：scratch/DangoMusic-175/common/ui/src/main/kotlin/me/sorihiko/dango/musicui/SettingsPage.kt（877 行）
// 红线：逐行等价；布局/行结构/文案/开关动画 100% 照源码；写死数值原封不动；保留全部 push/pop 与裁剪。
// 绑定：有 Calenor 后端的绑既有键；无后端的用 CalenorConfig 泛型 dango_ 键，差异点见 audit/映射-设置页.md。
#import "CalenorDangoInternal.h"
#import "CalenorConfig.h"
#import "CalenorIslandHUD.h"
#import "CalenorUISfx.h"
#import <math.h>
#import <ctype.h>
#import <objc/runtime.h>

NS_ASSUME_NONNULL_BEGIN

// ---------------------------------------------------------------- 源码枚举（SettingsPage.kt:37 Ctl）
typedef NS_ENUM(NSInteger, DgCtl) {
    DgCtlToggle, DgCtlSlider, DgCtlKey, DgCtlLanguage, DgCtlColor, DgCtlFont, DgCtlChoice, DgCtlAction,
};

typedef NS_ENUM(NSInteger, DgFmt) {
    DgFmtDefault, DgFmtPercent, DgFmtDeg, DgFmtMs, DgFmtSecs1,
};

// 源码模块值类型（module/values：BooleanValue / IntValue / FloatValue / ColorValue / TextValue）
typedef NS_ENUM(NSInteger, DgValKind) {
    DgValBool, DgValInt, DgValFloat, DgValColor, DgValText,
};

@interface DgVal : NSObject
@property (nonatomic) DgValKind kind;
@property (nonatomic, copy) NSString *ident;
@property (nonatomic, copy, nullable) NSString *configKey;
@property (nonatomic) int minRange, maxRange, decimals, defInt, defColor;
@property (nonatomic) CGFloat defFloat;
@property (nonatomic) CGFloat fMin, fMax;
@property (nonatomic, copy) NSString *defText;
@property (nonatomic, copy, nullable) id _Nullable (^getBridge)(void);
@property (nonatomic, copy, nullable) void (^setBridge)(id);
+ (instancetype)boolWithKey:(nullable NSString *)cfg def:(BOOL)def;
+ (instancetype)intWithKey:(nullable NSString *)cfg min:(int)min max:(int)max def:(int)def;
+ (instancetype)floatWithKey:(nullable NSString *)cfg min:(CGFloat)min max:(CGFloat)max decimals:(int)dec def:(CGFloat)def;
+ (instancetype)colorWithKey:(nullable NSString *)cfg def:(int)def;
+ (instancetype)textWithKey:(nullable NSString *)cfg def:(NSString *)def;
- (BOOL)getBool;  - (void)setBool:(BOOL)b;
- (int)getInt;    - (void)setInt:(int)i;
- (CGFloat)getFloat; - (void)setFloat:(CGFloat)f;
- (int)getColor;  - (void)setColor:(int)c; - (void)resetColor;
- (NSString *)getText; - (void)setText:(NSString *)s;
- (void)reset;
- (CGFloat)normalize;
- (NSString *)hexString;
@end

@interface DgFontChoice : NSObject
@property (nonatomic, strong) DgVal *font;
@property (nonatomic, strong) DgVal *smooth;
@end

@class DgModule;

@interface DgRow : NSObject
@property (nonatomic, copy) NSString *label;
@property (nonatomic, copy) NSString *desc;
@property (nonatomic, copy) NSString *ident;
@property (nonatomic, strong) id value;
@property (nonatomic) DgCtl ctl;
@property (nonatomic, weak) DgVal *dep;
@property (nonatomic) DgFmt fmt;
@property (nonatomic) CGFloat scale;
@property (nonatomic) NSInteger rowId;
@property (nonatomic, copy, nullable) void (^action)(void);
@end

@interface DgGroup : NSObject
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *sub;
@property (nonatomic, strong) DgModule *owner;
@property (nonatomic) BOOL toggle;
@property (nonatomic, strong) NSArray<DgRow *> *rows;
@end

@interface DgModule : NSObject
@property (nonatomic, copy) NSString *ident;
@property (nonatomic) BOOL constantOn;   // 源码 Module.enabled 在运行态恒开（歌词/播放模块）
@property (nonatomic) BOOL isIsland;       // 灵动岛模块 ↔ CalenorIslandHUD
@property (nonatomic, copy, nullable) NSString *cardConfigKey; // 歌曲卡片模块开关（无后端，泛型持久化）
- (BOOL)enabled;
- (void)setEnabled:(BOOL)e;
@end

@interface DgSettingsSpringBox : NSObject
@property (nonatomic) DgSpring s;
@end

// ---------------------------------------------------------------- 私有辅助
static CGFloat DgClamp01(CGFloat v) { return MIN(1, MAX(0, v)); }
static int DgFloorMod(int a, int n) { int r = a % n; if (r < 0) r += n; return r; }

// ColorValue.parse（ColorValue.kt:33-44）："#RRGGBB" / "RRGGBB" / "#RGB"，不对返回 -1
static int DgParseHex(NSString *text) {
    NSString *t = [[text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]]
                   stringByReplacingOccurrencesOfString:@"#" withString:@""];
    if (t.length == 3) {
        NSMutableString *d = [NSMutableString string];
        for (NSUInteger i = 0; i < 3; i++) { [d appendFormat:@"%c%c", [t characterAtIndex:i], [t characterAtIndex:i]]; }
        t = d;
    }
    if (t.length != 6) return -1;
    NSScanner *sc = [NSScanner scannerWithString:t];
    unsigned int v;
    if (![sc scanHexInt:&v] || !sc.isAtEnd) return -1;
    return (int)(v & 0xFFFFFF);
}

// Keys.name（platform/Keys.kt）：LWJGL2 键名；iOS 无键盘路径不可达，表按源码常见项等价保留
static NSString *DgKeyName(int key) {
    if (key >= -100 && key <= -1) return [NSString stringWithFormat:@"Mouse %d", key + 101];
    NSDictionary *special = @{
        @1: @"ESCAPE", @14: @"BACK", @15: @"TAB", @28: @"RETURN", @29: @"LCONTROL",
        @39: @"SEMICOLON", @40: @"APOSTROPHE", @41: @"GRAVE", @42: @"LSHIFT", @43: @"BACKSLASH",
        @51: @"COMMA", @52: @"PERIOD", @53: @"SLASH", @54: @"RSHIFT", @55: @"MULTIPLY",
        @56: @"LMENU", @57: @"SPACE", @58: @"CAPITAL", @211: @"DELETE", @203: @"LEFT",
        @205: @"RIGHT", @207: @"END", @209: @"NEXT", @199: @"HOME", @201: @"PRIOR",
        @156: @"NUMPADENTER", @210: @"INSERT", @200: @"UP", @208: @"DOWN", @12: @"MINUS",
        @13: @"EQUALS", @26: @"LBRACKET", @27: @"RBRACKET",
    };
    if (special[@(key)]) return special[@(key)];
    if (key >= 2 && key <= 11) { return [NSString stringWithFormat:@"%d", key - 1]; }
    NSString *qwerty = @"QWERTYUIOP";
    if (key >= 16 && key <= 25) return [NSString stringWithFormat:@"%c", [qwerty characterAtIndex:key - 16]];
    NSString *asdf = @"ASDFGHJKL";
    if (key >= 30 && key <= 38) return [NSString stringWithFormat:@"%c", [asdf characterAtIndex:key - 30]];
    NSString *zxcv = @"ZXCVBNM";
    if (key >= 44 && key <= 49) return [NSString stringWithFormat:@"%c", [zxcv characterAtIndex:key - 44]];
    return nil;
}

@implementation DgVal
+ (CalenorConfig *)cfg { return [CalenorConfig shared]; }

+ (instancetype)boolWithKey:(nullable NSString *)cfg def:(BOOL)def {
    DgVal *v = [self new]; v.kind = DgValBool; v.configKey = cfg; v.defInt = def ? 1 : 0; return v;
}
+ (instancetype)intWithKey:(nullable NSString *)cfg min:(int)min max:(int)max def:(int)def {
    DgVal *v = [self new]; v.kind = DgValInt; v.configKey = cfg; v.minRange = min; v.maxRange = max; v.defInt = def; return v;
}
+ (instancetype)floatWithKey:(nullable NSString *)cfg min:(CGFloat)min max:(CGFloat)max decimals:(int)dec def:(CGFloat)def {
    DgVal *v = [self new]; v.kind = DgValFloat; v.configKey = cfg; v.minRange = (int)min; v.maxRange = (int)max;
    v.decimals = dec; v.defFloat = def; return v;
}
+ (instancetype)colorWithKey:(nullable NSString *)cfg def:(int)def {
    DgVal *v = [self new]; v.kind = DgValColor; v.configKey = cfg; v.defColor = def & 0xFFFFFF; return v;
}
+ (instancetype)textWithKey:(nullable NSString *)cfg def:(NSString *)def {
    DgVal *v = [self new]; v.kind = DgValText; v.configKey = cfg; v.defText = def; return v;
}

- (BOOL)getBool {
    if (self.getBridge) return [self.getBridge() boolValue];
    BOOL def = self.defInt != 0;
    if (!self.configKey) return def;
    return [[DgVal cfg] boolForKey:self.configKey default:def];
}
- (void)setBool:(BOOL)b {
    if (self.setBridge) { self.setBridge(@(b)); return; }
    if (self.configKey) [[DgVal cfg] setBool:b forKey:self.configKey];
}
- (int)getInt {
    if (self.getBridge) return [self.getBridge() intValue];
    int def = self.defInt;
    if (!self.configKey) return def;
    return (int)[[DgVal cfg] integerForKey:self.configKey default:def];
}
- (void)setInt:(int)i {
    int cl = MIN(self.maxRange, MAX(self.minRange, i));
    if (self.setBridge) { self.setBridge(@(cl)); return; }
    if (self.configKey) [[DgVal cfg] setInteger:cl forKey:self.configKey];
}
- (CGFloat)getFloat {
    if (self.getBridge) return [self.getBridge() doubleValue];
    if (!self.configKey) return self.defFloat;
    return [[DgVal cfg] floatForKey:self.configKey default:self.defFloat];
}
- (void)setFloat:(CGFloat)f {
    if (isnan(f)) return; // FloatValue.setValue：NaN 不要（FloatValue.kt:17）
    CGFloat cl = MIN(self.maxRange, MAX(self.minRange, f));
    if (self.decimals > 0) {
        CGFloat scale = pow(10.0, self.decimals);
        cl = round(cl * scale) / scale;
    }
    if (self.setBridge) { self.setBridge(@(cl)); return; }
    if (self.configKey) [[DgVal cfg] setFloat:cl forKey:self.configKey];
}
- (int)getColor {
    if (self.getBridge) return [self.getBridge() intValue];
    if (!self.configKey) return self.defColor;
    NSString *s = [[DgVal cfg] objectForKey:self.configKey default:nil];
    int c = s ? DgParseHex(s) : -1;
    return c < 0 ? self.defColor : c;
}
- (void)setColor:(int)c {
    c = c & 0xFFFFFF;
    if (self.setBridge) { self.setBridge(@(c)); return; }
    if (self.configKey) [[DgVal cfg] setObject:[self hexString] forKey:self.configKey];
}
- (void)resetColor { [self setColor:self.defColor]; }
- (NSString *)getText {
    if (self.getBridge) return self.getBridge();
    if (!self.configKey) return self.defText;
    return [[DgVal cfg] objectForKey:self.configKey default:self.defText] ?: self.defText;
}
- (void)setText:(NSString *)s {
    if (self.setBridge) { self.setBridge(s); return; }
    if (self.configKey) [[DgVal cfg] setObject:s forKey:self.configKey];
}
- (void)reset {
    switch (self.kind) {
        case DgValBool: [self setBool:self.defInt != 0]; break;
        case DgValInt: [self setInt:self.defInt]; break;
        case DgValFloat: [self setFloat:self.defFloat]; break;
        case DgValColor: [self resetColor]; break;
        case DgValText: [self setText:self.defText ?: @""]; break;
    }
}
- (CGFloat)normalize { // IntValue.normalize / FloatValue.normalize（:191-195）
    CGFloat lo, hi;
    if (self.kind == DgValFloat) { lo = self.fMin; hi = self.fMax; }
    else { lo = self.minRange; hi = self.maxRange; }
    CGFloat value = (self.kind == DgValFloat) ? [self getFloat] : [self getInt];
    if (hi - lo <= 0) return 0;
    return DgClamp01((value - lo) / (hi - lo));
}
- (NSString *)hexString { return [NSString stringWithFormat:@"#%06X", [self getColor]]; }
@end

@implementation DgFontChoice @end
@implementation DgRow @end
@implementation DgGroup @end
@implementation DgSettingsSpringBox @end

@implementation DgModule
- (BOOL)enabled {
    if (self.isIsland) return [CalenorIslandHUD shared].isEnabled;
    if (self.cardConfigKey) return [[CalenorConfig shared] boolForKey:self.cardConfigKey default:NO];
    return self.constantOn;
}
- (void)setEnabled:(BOOL)e {
    if (self.isIsland) { [[CalenorIslandHUD shared] setEnabled:e]; return; }
    if (self.cardConfigKey) { [[CalenorConfig shared] setBool:e forKey:self.cardConfigKey]; return; }
}
@end

// ---------------------------------------------------------------- DgSettingsPage
@interface DgSettingsPage () {
    CGRect _pickerBars[3];
}
@property (nonatomic, weak) DgScreen *screen;
@property (nonatomic, strong) DgUi *ui;
@property (nonatomic, strong) NSArray<NSArray<DgGroup *> *> *tabs;
@property (nonatomic, strong) NSMutableDictionary<NSString *, DgVal *> *valByIdent;

@property (nonatomic) CGFloat target;
@property (nonatomic) CGFloat pos;
@property (nonatomic) CGFloat maxScroll;
@property (nonatomic, strong, nullable) DgVal *dragValue;
@property (nonatomic) CGRect dragTrack;
@property (nonatomic, strong, nullable) DgRow *editRow;
@property (nonatomic, copy) NSString *editText;
@property (nonatomic) CGRect editRect;
@property (nonatomic, strong) NSMutableArray<NSString *> *keyButtonKeys;
@property (nonatomic, strong) NSMutableArray<DgHit *> *keyResetHits;

@property (nonatomic, strong, nullable) DgVal *picker;
@property (nonatomic) CGRect pickerAnchor;
@property (nonatomic) CGFloat pickH, pickS, pickV;
@property (nonatomic) int pickerDrag;
@property (nonatomic, strong) NSMutableArray<NSString *> *pickerHitKeys;
@property (nonatomic) BOOL hexEditing;
@property (nonatomic, copy) NSString *hexText;
@property (nonatomic) int64_t copiedAt;

@property (nonatomic) DgSpring tabPill;
@property (nonatomic) DgSpring tabFade;
@property (nonatomic) int tabFrom;
@property (nonatomic) CGFloat tabFromPos;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, DgSettingsSpringBox *> *rowFade;
@property (nonatomic, strong) NSMutableDictionary<NSString *, DgSettingsSpringBox *> *langPill;

@property (nonatomic, strong) DgModule *lyricsModule;
@property (nonatomic, strong) DgModule *playerModule;
@property (nonatomic, strong) DgModule *cardModule;
@property (nonatomic, strong) DgModule *islandModule;
@property (nonatomic, strong) DgVal *checkUpdatesVal;
@end

@implementation DgSettingsPage
@synthesize area = _area;

// [MAP] SettingsPage.kt:34 SettingsPage(screen, module)
- (instancetype)initWithScreen:(DgScreen *)screen {
    if (self = [super init]) {
        _screen = screen;
        _ui = screen.ui;
        _editText = @"";
        _hexText = @"";
        _tabFrom = -1;
        _valByIdent = [NSMutableDictionary dictionary];
        _keyButtonKeys = [NSMutableArray array];
        _keyResetHits = [NSMutableArray array];
        _pickerHitKeys = [NSMutableArray array];
        _rowFade = [NSMutableDictionary dictionary];
        _langPill = [NSMutableDictionary dictionary];
        _tabPill = DgSpringMake(300, 23, (CGFloat)[DgScreenState shared].settingsTab); // :107
        _tabFade = DgSpringMake(210, 24, 1);                                          // :108
        _area = CGRectZero;
        [self buildSettings];
    }
    return self;
}

- (BOOL)editing { return _editRow != nil || _hexEditing; } // :83

// ---------------------------------------------------------------- 值与分组构造（:205 buildSettings）
- (DgVal *)makeBool:(NSString *)ident cfg:(nullable NSString *)cfg def:(BOOL)def {
    DgVal *v = [DgVal boolWithKey:cfg def:def]; v.ident = ident;
    _valByIdent[ident] = v; return v;
}
- (DgVal *)makeInt:(NSString *)ident cfg:(nullable NSString *)cfg min:(int)min max:(int)max def:(int)def {
    DgVal *v = [DgVal intWithKey:cfg min:min max:max def:def]; v.ident = ident;
    _valByIdent[ident] = v; return v;
}
- (DgVal *)makeFloat:(NSString *)ident cfg:(nullable NSString *)cfg min:(CGFloat)min max:(CGFloat)max dec:(int)dec def:(CGFloat)def {
    DgVal *v = [DgVal floatWithKey:cfg min:min max:max decimals:dec def:def]; v.ident = ident;
    v.fMin = min; v.fMax = max;
    _valByIdent[ident] = v; return v;
}
- (DgVal *)makeColor:(NSString *)ident cfg:(NSString *)cfg def:(int)def {
    DgVal *v = [DgVal colorWithKey:cfg def:def]; v.ident = ident;
    _valByIdent[ident] = v; return v;
}
- (DgVal *)makeText:(NSString *)ident cfg:(NSString *)cfg def:(NSString *)def {
    DgVal *v = [DgVal textWithKey:cfg def:def]; v.ident = ident;
    _valByIdent[ident] = v; return v;
}

- (DgRow *)row:(NSString *)label desc:(NSString *)desc ident:(NSString *)ident value:(id)v
            ctl:(DgCtl)ctl dep:(nullable DgVal *)dep fmt:(DgFmt)fmt scale:(CGFloat)scale {
    static NSInteger counter = 0;
    DgRow *r = [DgRow new];
    r.label = label; r.desc = desc; r.ident = ident; r.value = v;
    r.ctl = ctl; r.dep = dep; r.fmt = fmt; r.scale = scale;
    r.rowId = ++counter;
    return r;
}

- (void)buildSettings {
    // —— 歌词模块（LyricsModule.kt:67-177，v1.7.5 无 cockpit / customGlow / glowColor / danceSpinSpeed）
    DgVal *worldMode = [self makeBool:@"worldMode" cfg:@"dango_world_mode" def:YES];
    DgVal *lyScale   = [self makeFloat:@"scale" cfg:@"dango_lyric_scale" min:0.5f max:3.0f dec:1 def:1.0f];
    DgVal *smooth    = [self makeBool:@"smoothFont" cfg:@"dango_smooth_font" def:NO];
    DgVal *lyFont    = [self makeText:@"lyricFont" cfg:@"dango_lyric_font" def:@""];
    DgFontChoice *fontChoice = [DgFontChoice new]; fontChoice.font = lyFont; fontChoice.smooth = smooth;
    DgVal *lyricColors = [self makeInt:@"lyricColors" cfg:@"dango_lyric_colors" min:0 max:3 def:0];
    DgVal *textColor  = [self makeColor:@"textColor" cfg:@"dango_text_color" def:0xF7E1D7];
    DgVal *rainbowSpeed = [self makeFloat:@"rainbowSpeed" cfg:@"dango_rainbow_speed" min:0.05f max:1.0f dec:2 def:0.25f];
    DgVal *splitLines = [self makeBool:@"splitLines" cfg:@"dango_split_lines" def:YES];

    DgVal *distance   = [self makeFloat:@"distance" cfg:@"dango_distance" min:3.0f max:40.0f dec:1 def:10.0f];
    DgVal *facePlayer = [self makeBool:@"facePlayer" cfg:@"dango_face_player" def:YES];
    DgVal *keepAway   = [self makeBool:@"keepAway" cfg:@"dango_keep_away" def:YES];
    DgVal *stayOnScreen = [self makeBool:@"stayOnScreen" cfg:@"dango_stay_on_screen" def:NO];
    DgVal *aboveGround  = [self makeBool:@"aboveGround" cfg:@"dango_above_ground" def:NO];
    DgVal *spread     = [self makeFloat:@"spread" cfg:@"dango_spread" min:0.0f max:60.0f dec:0 def:30.0f];

    DgVal *translation = [self makeBool:@"translation" cfg:@"dango_translation" def:NO];
    DgVal *translationColor = [self makeColor:@"translationColor" cfg:@"dango_translation_color" def:0x803D66];
    DgVal *translationAnimation = [self makeBool:@"translationAnimation" cfg:@"dango_translation_animation" def:YES];
    DgVal *translationWiggle = [self makeBool:@"translationWiggle" cfg:@"dango_translation_wiggle" def:YES];

    DgVal *glow       = [self makeBool:@"glow" cfg:@"dango_glow" def:YES];
    DgVal *glowNightOnly = [self makeBool:@"glowNightOnly" cfg:@"dango_glow_night_only" def:NO];
    DgVal *glowStrength = [self makeFloat:@"glowStrength" cfg:@"dango_glow_strength" min:0.0f max:3.0f dec:2 def:0.3f];
    DgVal *glowRadius = [self makeFloat:@"glowRadius" cfg:@"dango_glow_radius" min:0.0f max:1.0f dec:2 def:0.5f];

    DgVal *wiggle     = [self makeBool:@"wiggle" cfg:@"dango_wiggle" def:YES];
    DgVal *wiggleFps  = [self makeInt:@"wiggleFps" cfg:@"dango_wiggle_fps" min:4 max:24 def:8];
    DgVal *wiggleAmount = [self makeFloat:@"wiggleAmount" cfg:@"dango_wiggle_amount" min:0.0f max:2.0f dec:2 def:0.8f];
    DgVal *textFlash  = [self makeBool:@"textFlash" cfg:@"dango_text_flash" def:NO];
    DgVal *wordPop    = [self makeBool:@"wordPop" cfg:@"dango_word_pop" def:YES];
    DgVal *flashSize  = [self makeFloat:@"flashSize" cfg:@"dango_flash_size" min:0.5f max:2.0f dec:2 def:1.0f];

    DgVal *dance      = [self makeBool:@"dance" cfg:@"dango_dance" def:NO];
    DgVal *danceAuto  = [self makeBool:@"danceAuto" cfg:@"dango_dance_auto" def:NO];
    DgVal *danceTap   = [self makeBool:@"danceTap" cfg:@"dango_dance_tap" def:NO];
    DgVal *danceSpin  = [self makeBool:@"danceSpin" cfg:@"dango_dance_spin" def:NO];
    DgVal *danceAmount = [self makeFloat:@"danceAmount" cfg:@"dango_dance_amount" min:0.2f max:2.0f dec:1 def:1.3f];
    DgVal *danceOffset = [self makeInt:@"danceOffset" cfg:@"dango_dance_offset" min:-300 max:300 def:0];

    DgVal *nowPlaying = [self makeBool:@"nowPlaying" cfg:@"dango_now_playing" def:NO];
    DgVal *showCover  = [self makeBool:@"showCover" cfg:@"dango_show_cover" def:YES];

    // —— 播放模块（NeteaseMusicModule.kt:39-142，v1.7.5 无 audioQuality）
    DgVal *volume = [self makeFloat:@"volume" cfg:nil min:0.0f max:1.0f dec:2 def:0.2f];
    __weak typeof(self) weakSelf = self; (void)weakSelf;
    volume.getBridge = ^id { return @([DgPlayer shared].volume); }; // 音量 ↔ DgPlayer.volume（MusicPlayer.volume）
    volume.setBridge = ^(id x) { [DgPlayer shared].volume = MIN(1, MAX(0, [x doubleValue])); };
    volume.fMin = 0; volume.fMax = 1;

    DgVal *normalize  = [self makeBool:@"normalize" cfg:@"dango_normalize" def:YES];
    DgVal *audioOutput = [self makeInt:@"audioOutput" cfg:@"dango_audio_output" min:0 max:2 def:0];
    DgVal *language    = [self makeInt:@"language" cfg:@"dango_language" min:-1 max:1 def:-1];

    DgVal *envAudio  = [self makeBool:@"envAudio" cfg:@"dango_env_audio" def:YES];
    DgVal *envRain   = [self makeBool:@"envRain" cfg:@"dango_env_rain" def:YES];
    DgVal *envStrength = [self makeFloat:@"envStrength" cfg:@"dango_env_strength" min:0.0f max:1.0f dec:2 def:1.0f];
    DgVal *envRays   = [self makeBool:@"envRays" cfg:@"dango_env_rays" def:NO];

    DgVal *openKey   = [self makeInt:@"openKey" cfg:@"dango_key_open" min:-100 max:255 def:50]; // Keys.M
    DgVal *keyPause = [self makeInt:@"keyPause" cfg:@"dango_key_pause" min:-100 max:255 def:0];
    DgVal *keyPrev  = [self makeInt:@"keyPrev" cfg:@"dango_key_prev" min:-100 max:255 def:0];
    DgVal *keyNext  = [self makeInt:@"keyNext" cfg:@"dango_key_next" min:-100 max:255 def:0];
    DgVal *keyVolUp = [self makeInt:@"keyVolUp" cfg:@"dango_key_vol_up" min:-100 max:255 def:0];
    DgVal *keyVolDown = [self makeInt:@"keyVolDown" cfg:@"dango_key_vol_down" min:-100 max:255 def:0];
    DgVal *keyLyrics = [self makeInt:@"keyLyrics" cfg:@"dango_key_lyrics" min:-100 max:255 def:0];

    _checkUpdatesVal = [self makeBool:@"checkUpdates" cfg:@"dango_check_updates" def:YES];

    // —— 歌曲卡片模块（SongCardModule.kt:38-48；enabledByDefault=false）
    DgVal *cardScale = [self makeFloat:@"cardScale" cfg:@"dango_card_scale" min:0.6f max:2.0f dec:1 def:1.0f];
    DgVal *cardShowPaused = [self makeBool:@"cardShowPaused" cfg:@"dango_card_show_paused" def:NO];
    DgVal *cardPosX = [self makeFloat:@"posX" cfg:@"dango_card_pos_x" min:0.0f max:1.0f dec:3 def:0.01f];
    DgVal *cardPosY = [self makeFloat:@"posY" cfg:@"dango_card_pos_y" min:0.0f max:1.0f dec:3 def:0.05f];

    // —— 灵动岛模块（DynamicIslandModule.kt:45-58）
    DgVal *islandGlass = [self makeBool:@"glass" cfg:@"dango_island_glass" def:YES];
    DgVal *showMusic  = [self makeBool:@"showMusic" cfg:@"dango_island_show_music" def:YES];
    DgVal *songNotify = [self makeBool:@"songNotify" cfg:@"dango_island_song_notify" def:YES];
    DgVal *islandScale = [self makeFloat:@"islandScale" cfg:@"dango_island_scale" min:0.6f max:1.6f dec:2 def:1.0f];
    DgVal *notifyTime = [self makeFloat:@"notifyTime" cfg:@"dango_island_notify_time" min:1.0f max:8.0f dec:1 def:3.5f];

    // 依赖链（:233-240、:261）：上游任何一个关着都算关（v1.7.5 为单层，:615）
    NSDictionary *depMap = @{
        @"distance": @"worldMode", @"facePlayer": @"worldMode", @"keepAway": @"worldMode",
        @"stayOnScreen": @"worldMode", @"aboveGround": @"worldMode", @"spread": @"worldMode",
        @"glowNightOnly": @"glow", @"glowStrength": @"glow", @"glowRadius": @"glow",
        @"wiggleFps": @"wiggle", @"wiggleAmount": @"wiggle",
        @"flashSize": @"textFlash",
        @"danceAuto": @"dance", @"danceTap": @"dance", @"danceSpin": @"dance",
        @"danceAmount": @"dance", @"danceOffset": @"dance",
        @"translationColor": @"translation", @"translationAnimation": @"translation",
        @"translationWiggle": @"translation",
        @"envRain": @"envAudio", @"envStrength": @"envAudio", @"envRays": @"envAudio",
    };

    _lyricsModule = [DgModule new]; _lyricsModule.constantOn = YES;
    _playerModule = [DgModule new]; _playerModule.constantOn = YES;
    _cardModule = [DgModule new]; _cardModule.cardConfigKey = @"dango_card_enabled";
    _islandModule = [DgModule new]; _islandModule.isIsland = YES;

    DgRow *(^rowOf)(DgVal *, NSString *, NSString *, DgCtl, DgFmt, CGFloat) =
        ^(DgVal *v, NSString *label, NSString *desc, DgCtl ctl, DgFmt fmt, CGFloat scale) {
            DgVal *dep = nil;
            NSString *up = depMap[v.ident];
            if (up) dep = self.valByIdent[up];
            return [self row:label desc:desc ident:v.ident value:v ctl:ctl dep:dep fmt:fmt scale:scale];
        };

    NSArray<DgRow *> *appearance = @[
        rowOf(worldMode, @"3D lyrics", @"Show lyrics floating in the world", DgCtlToggle, DgFmtDefault, 1),
        rowOf(lyScale, @"Scale", @"Lyrics size", DgCtlSlider, DgFmtDefault, 1),
        [self row:@"Lyric font" desc:@"Pixel font, smooth font, or a .ttf / .otf font from config/dangomusic/fonts"
            ident:@"lyricFont" value:fontChoice ctl:DgCtlFont dep:nil fmt:DgFmtDefault scale:1],
        rowOf(lyricColors, @"Lyric colors", @"Where the lyric and translation colors come from", DgCtlChoice, DgFmtDefault, 1),
        rowOf(textColor, @"Custom lyric color", @"Used when Lyric colors is set to Custom color", DgCtlColor, DgFmtDefault, 1),
        rowOf(rainbowSpeed, @"Rainbow speed", @"How fast the rainbow flows across the lyrics", DgCtlSlider, DgFmtDefault, 1),
        rowOf(splitLines, @"Split lines", @"Split two lines written as one (NetEase often does this) so they appear separately", DgCtlToggle, DgFmtDefault, 1),
    ];
    NSArray<DgRow *> *position = @[
        rowOf(distance, @"Distance", @"How far away 3D lyrics appear (blocks)", DgCtlSlider, DgFmtDefault, 1),
        rowOf(facePlayer, @"Face player", @"Lyrics keep turning to face you", DgCtlToggle, DgFmtDefault, 1),
        rowOf(keepAway, @"Keep away", @"Lyrics back off when you walk or sprint into them", DgCtlToggle, DgFmtDefault, 1),
        rowOf(stayOnScreen, @"Stay on screen", @"Lyrics glide back into view when you turn away, so they never leave the screen", DgCtlToggle, DgFmtDefault, 1),
        rowOf(aboveGround, @"Above ground", @"Lyrics never appear below your eyes, so they don't sink into the ground", DgCtlToggle, DgFmtDefault, 1),
        rowOf(spread, @"Spread", @"How far left or right each line can appear (degrees)", DgCtlSlider, DgFmtDeg, 1),
    ];
    NSArray<DgRow *> *translationGroup = @[
        rowOf(translation, @"Translation", @"Show the translation under each lyric line when the song has one", DgCtlToggle, DgFmtDefault, 1),
        rowOf(translationColor, @"Custom translation color", @"Used when Lyric colors is set to Custom color", DgCtlColor, DgFmtDefault, 1),
        rowOf(translationAnimation, @"Translation animation", @"The translation appears character by character like the lyrics", DgCtlToggle, DgFmtDefault, 1),
        rowOf(translationWiggle, @"Translation wiggle", @"The translation wiggles like the lyrics (uses the Wiggle speed and amount)", DgCtlToggle, DgFmtDefault, 1),
    ];
    NSArray<DgRow *> *glowGroup = @[
        rowOf(glow, @"Glow", @"Deep Glow style: white-hot core, wide soft halo", DgCtlToggle, DgFmtDefault, 1),
        rowOf(glowNightOnly, @"Night glow only", @"Turn glow off in daylight and back on when it gets dark", DgCtlToggle, DgFmtDefault, 1),
        rowOf(glowStrength, @"Glow strength", @"Glow brightness", DgCtlSlider, DgFmtDefault, 1),
        rowOf(glowRadius, @"Glow radius", @"Halo spread: higher is wider and softer", DgCtlSlider, DgFmtPercent, 100),
    ];
    NSArray<DgRow *> *motion = @[
        rowOf(wiggle, @"Wiggle", @"Low-fps jitter on every letter, like hand-drawn animation", DgCtlToggle, DgFmtDefault, 1),
        rowOf(wiggleFps, @"Wiggle fps", @"Jitter frame rate: lower feels more hand-drawn", DgCtlSlider, DgFmtDefault, 1),
        rowOf(wiggleAmount, @"Wiggle amount", @"Jitter strength", DgCtlSlider, DgFmtDefault, 1),
        rowOf(textFlash, @"Text flash", @"Words slam onto the screen one by one, synced to the beat", DgCtlToggle, DgFmtDefault, 1),
        rowOf(wordPop, @"Word pop", @"Words pop in one by one as they are sung", DgCtlToggle, DgFmtDefault, 1),
        rowOf(flashSize, @"Flash size", @"Text flash size", DgCtlSlider, DgFmtDefault, 1),
    ];
    NSArray<DgRow *> *danceGroup = @[
        rowOf(dance, @"Mob dance", @"Every creature in the world squashes and stretches on the beat of the song", DgCtlToggle, DgFmtDefault, 1),
        rowOf(danceAuto, @"Auto BPM", @"Work out the song's BPM from its drum beats", DgCtlToggle, DgFmtDefault, 1),
        rowOf(danceTap, @"Tap BPM", @"Left-click 16 times on the beat to set the BPM yourself; counting starts with your first click (recommended, most accurate)", DgCtlToggle, DgFmtDefault, 1),
        rowOf(danceSpin, @"Spin", @"Creatures also spin around steadily", DgCtlToggle, DgFmtDefault, 1),
        rowOf(danceAmount, @"Bounce amount", @"How much creatures squash and stretch", DgCtlSlider, DgFmtDefault, 1),
        rowOf(danceOffset, @"Beat offset", @"Move the bounce earlier or later if it doesn't land on the beat", DgCtlSlider, DgFmtMs, 1),
    ];
    NSArray<DgRow *> *songInfo = @[
        rowOf(nowPlaying, @"Top-left song info", @"Show the current song in the top left", DgCtlToggle, DgFmtDefault, 1),
        rowOf(showCover, @"Show cover", @"Show the album cover in the top left", DgCtlToggle, DgFmtDefault, 1),
    ];

    NSArray<DgRow *> *playerGroup = @[
        rowOf(volume, @"Volume", @"Playback volume", DgCtlSlider, DgFmtPercent, 100),
        rowOf(normalize, @"Volume normalization", @"Keep songs at a similar loudness", DgCtlToggle, DgFmtDefault, 1),
        rowOf(audioOutput, @"Audio output", @"Where the music plays through", DgCtlChoice, DgFmtDefault, 1),
        rowOf(language, @"Language", @"Choose the player interface language", DgCtlLanguage, DgFmtDefault, 1),
    ];
    NSArray<DgRow *> *environment = @[
        rowOf(envAudio, @"Environment audio", @"Echo follows the room you are in (size and materials), muffled underwater", DgCtlToggle, DgFmtDefault, 1),
        rowOf(envRain, @"Rain", @"A little quieter in rain and thunder", DgCtlToggle, DgFmtDefault, 1),
        rowOf(envStrength, @"Environment audio strength", @"How strong the environment effects are", DgCtlSlider, DgFmtPercent, 1),
        rowOf(envRays, @"Show sound rays", @"Debug: draw the rays used to measure the room, and its numbers", DgCtlToggle, DgFmtDefault, 1),
    ];
    NSArray<DgRow *> *hotkeys = @[
        rowOf(openKey, @"Open key", @"Key that opens the player", DgCtlKey, DgFmtDefault, 1),
        rowOf(keyPause, @"Play / Pause", @"Hotkey to play or pause", DgCtlKey, DgFmtDefault, 1),
        rowOf(keyPrev, @"Previous", @"Hotkey for the previous song", DgCtlKey, DgFmtDefault, 1),
        rowOf(keyNext, @"Next", @"Hotkey for the next song", DgCtlKey, DgFmtDefault, 1),
        rowOf(keyVolUp, @"Volume up", @"Hotkey to raise the volume by 5%", DgCtlKey, DgFmtDefault, 1),
        rowOf(keyVolDown, @"Volume down", @"Hotkey to lower the volume by 5%", DgCtlKey, DgFmtDefault, 1),
        rowOf(keyLyrics, @"Toggle lyrics", @"Hotkey to turn lyrics on or off", DgCtlKey, DgFmtDefault, 1),
    ];
    NSArray<DgRow *> *cardGroup = @[
        rowOf(cardScale, @"Scale", @"Card size", DgCtlSlider, DgFmtDefault, 1),
        rowOf(cardShowPaused, @"Show when paused", @"Keep the card visible while paused", DgCtlToggle, DgFmtDefault, 1),
        rowOf(cardPosX, @"Pos X", @"Horizontal position (or drag it with chat open)", DgCtlSlider, DgFmtPercent, 100),
        rowOf(cardPosY, @"Pos Y", @"Vertical position (or drag it with chat open)", DgCtlSlider, DgFmtPercent, 100),
    ];
    NSArray<DgRow *> *islandGroup = @[
        rowOf(islandGlass, @"Liquid glass", @"Liquid glass background; off is a solid black pill", DgCtlToggle, DgFmtDefault, 1),
        rowOf(showMusic, @"Show now playing", @"Show what the built-in player is playing", DgCtlToggle, DgFmtDefault, 1),
        rowOf(songNotify, @"Song notify", @"Expand to show the song on track change or pause", DgCtlToggle, DgFmtDefault, 1),
        rowOf(islandScale, @"Scale", @"Island size", DgCtlSlider, DgFmtDefault, 1),
        rowOf(notifyTime, @"Notify time", @"How long song notifications stay (seconds)", DgCtlSlider, DgFmtSecs1, 1),
    ];
    NSArray<DgRow *> *updates = @[
        rowOf(_checkUpdatesVal, @"Check for updates", @"Look for a newer release on GitHub once per launch and remind you", DgCtlToggle, DgFmtDefault, 1),
    ];

    DgGroup *(^group)(NSString *, NSString *, DgModule *, BOOL, NSArray<DgRow *> *) =
        ^(NSString *title, NSString *sub, DgModule *owner, BOOL toggle, NSArray<DgRow *> *rows) {
            DgGroup *g = [DgGroup new]; g.title = title; g.sub = sub; g.owner = owner; g.toggle = toggle; g.rows = rows; return g;
        };

    // 【D-NAV】用户裁决第 3 项：头部入口收进设置页。源码 v1.7.5 无此组；4 行复用 drawRow 行几何/字号/分组样式。
    __weak typeof(self) weakTools = self;
    NSArray<DgRow *> *tools = @[
        [self row:DgI18nText(@"筛选当前列表") desc:@"" ident:@"tool.filter" value:[NSNull null] ctl:DgCtlAction dep:nil fmt:DgFmtDefault scale:1],
        [self row:DgI18nText(@"定位当前歌曲") desc:@"" ident:@"tool.locate" value:[NSNull null] ctl:DgCtlAction dep:nil fmt:DgFmtDefault scale:1],
        [self row:DgI18nText(@"列表视图") desc:@"" ident:@"tool.list" value:[NSNull null] ctl:DgCtlAction dep:nil fmt:DgFmtDefault scale:1],
        [self row:DgI18nText(@"封面墙") desc:@"" ident:@"tool.covers" value:[NSNull null] ctl:DgCtlAction dep:nil fmt:DgFmtDefault scale:1],
        [self row:DgI18nText(@"诊断浮层") desc:@"截图取证：glyph/cols/glass/back/perf/scroll/motion" ident:@"tool.diag" value:[NSNull null] ctl:DgCtlAction dep:nil fmt:DgFmtDefault scale:1],
    ];
    tools[0].action = ^{
        DgScreenState *state = DgScreenState.shared;
        if (!state.opened) { // 无目标歌单：提示，不抢占筛选焦点
            [[DgLibrary shared] showStatus:DgI18nText(@"先打开一个歌单")];
            return;
        }
        if (state.page != DgPagePLAYLIST) [weakTools.screen go:DgPagePLAYLIST];
        weakTools.screen.tracks.filterFocused = YES;
    };
    tools[1].action = ^{ [weakTools.screen.tracks locateCurrent]; };
    tools[2].action = ^{
        if (DgScreenState.shared.coverView) [weakTools.screen toggleCoverView];
    };
    tools[3].action = ^{
        if (!DgScreenState.shared.coverView) [weakTools.screen toggleCoverView];
    };
    tools[4].action = ^{
        CalenorConfig *cfg = [CalenorConfig shared];
        [cfg setBool:![cfg boolForKey:@"dango_show_diagnostics" default:NO] forKey:@"dango_show_diagnostics"];
    };

    NSArray<DgGroup *> *lyricsTab = @[
        group(@"Appearance", @"Font and colors", _lyricsModule, NO, appearance),
        group(@"Position", @"Where the lyrics float", _lyricsModule, NO, position),
        group(@"Translation", @"Under each line", _lyricsModule, NO, translationGroup),
        group(@"Glow", @"Deep Glow", _lyricsModule, NO, glowGroup),
        group(@"Motion", @"Animation", _lyricsModule, NO, motion),
        group(@"Dance", @"Mobs on the beat", _lyricsModule, NO, danceGroup),
        group(@"列表工具", @"", _lyricsModule, NO, tools),
    ];
    NSArray<DgGroup *> *musicTab = @[
        group(@"Player", @"Playback", _playerModule, NO, playerGroup),
        group(@"Environment audio", @"Sound around you", _playerModule, NO, environment),
        group(@"Hotkeys", @"Click, then press a key · Backspace clears", _playerModule, NO, hotkeys),
        group(@"Song card", @"Overlay", _cardModule, YES, cardGroup),
        group(@"Song info", @"Top left, classic style", _lyricsModule, NO, songInfo),
        group(@"Dynamic Island", @"Overlay", _islandModule, YES, islandGroup),
        group(@"Updates", @"GitHub releases", _playerModule, NO, updates),
    ];
    _tabs = @[lyricsTab, musicTab];
}

// [MAP] SettingsPage.kt:116 tick
- (void)tick {
    _pos = [_ui approach:_pos target:_target timeMs:70];
    if (_dragValue != nil) { [self applyDrag]; } // 鼠标按住状态由宿主 stopDrag 桥接（差异点）
    if (_pickerDrag != 0) { [self dragPicker]; }
}

// [MAP] SettingsPage.kt:127 beginFrame
- (void)beginFrame {
    // R34：命中键数组不能在 prepare 清空（按压跨帧时 mouseClicked 的 onClickElsewhere 会误判点击外部而关闭 picker）；
    // 改为在 draw: 注册本遍命中前清空，保证数组始终对应最近一次上屏命中表。
}

// [MAP] SettingsPage.kt:133 resetScroll
- (void)resetScroll { _target = 0; _pos = 0; }

// [MAP] SettingsPage.kt:138 scroll
- (void)scroll:(int)wheel {
    // ctrlDown 在 iOS 触屏不可用 → 倍率恒 1（差异点；源码 :139 的 4f 倍率未桥接）
    CGFloat step = (wheel > 0) ? -60 : 60;
    _target = MIN(_maxScroll, MAX(0, _target + step));
}
- (void)dragByPoints:(CGFloat)delta {
    CGFloat next = MIN(_maxScroll, MAX(0, _pos - delta));
    _pos = next;
    _target = MIN(_maxScroll, MAX(0, _target - delta));
}

// [MAP] SettingsPage.kt:142 stopDrag
- (void)stopDrag { _dragValue = nil; _pickerDrag = 0; }

// [MAP] SettingsPage.kt:148 numberText
- (NSString *)numberText:(DgRow *)r {
    DgVal *v = r.value;
    if (v.kind == DgValInt) return [NSString stringWithFormat:@"%ld", (long)lroundf([v getInt] * r.scale)];
    if (v.kind == DgValFloat) {
        CGFloat x = [v getFloat] * r.scale;
        if (r.scale != 1 || v.decimals == 0) return [NSString stringWithFormat:@"%ld", (long)lroundf(x)];
        return [NSString stringWithFormat:[NSString stringWithFormat:@"%%.%df", v.decimals], x];
    }
    return @"";
}

// [MAP] SettingsPage.kt:157 startEdit
- (void)startEdit:(DgRow *)r {
    if (_editRow == r) return;
    [self commitEdit];
    _editRow = r;
    _editText = [self numberText:r];
    [_screen blurTextFields];
    _bindingKey = nil;
}

// [MAP] SettingsPage.kt:167 commitEdit
- (void)commitEdit {
    DgRow *r = _editRow;
    if (!r) return;
    _editRow = nil;
    NSString *nstr = [[_editText stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]]
                      stringByReplacingOccurrencesOfString:@"," withString:@"."];
    double n = [nstr doubleValue];
    if ([nstr length] == 0 || isnan(n)) return;
    DgVal *v = r.value;
    if (v.kind == DgValInt) [v setInt:(int)lroundf((CGFloat)n / r.scale)];
    else if (v.kind == DgValFloat) [v setFloat:(CGFloat)n / r.scale];
}

// [MAP] SettingsPage.kt:178 onClickElsewhere
- (void)onClickElsewhere:(nullable DgHit *)hit {
    if (_picker != nil && (hit == nil || ![_pickerHitKeys containsObject:hit.key ?: @""])) [self closePicker];
    if (_bindingKey != nil && (hit == nil || ![_keyButtonKeys containsObject:hit.key ?: @""])) _bindingKey = nil;
    if (_editRow != nil && (hit == nil || ![hit.key isEqualToString:@"dango:edit"])) [self commitEdit];
}

// [MAP] SettingsPage.kt:197 fmtValue / :203 percent
- (NSString *)fmtRow:(DgRow *)r {
    DgVal *v = r.value;
    switch (r.fmt) {
        case DgFmtPercent: return [NSString stringWithFormat:@"%ld%%", (long)lroundf([v getFloat] * 100)];
        case DgFmtDeg: return [NSString stringWithFormat:@"%ld°", (long)lroundf([v getFloat])];
        case DgFmtMs: return [NSString stringWithFormat:@"%ld ms", (long)[v getInt]];
        case DgFmtSecs1: return [NSString stringWithFormat:@"%.1f s", [v getFloat]];
        default:
            if (v.kind == DgValInt) return [NSString stringWithFormat:@"%ld", (long)[v getInt]];
            return [NSString stringWithFormat:[NSString stringWithFormat:@"%%.%df", v.decimals], [v getFloat]];
    }
}

// ---------------------------------------------------------------- 取色器（:346 rgb / :348 hsv / :367 setPick）
static DgColor DgRgbColor(int c) {
    return DgC(((c >> 16) & 255) / 255.0, ((c >> 8) & 255) / 255.0, (c & 255) / 255.0, 1);
}

- (int)hsvWithH:(CGFloat)h s:(CGFloat)s v:(CGFloat)v {
    CGFloat hh = fmod(fmod(h, 360) + 360, 360) / 60.0;
    int i = (int)hh;
    CGFloat f = hh - i;
    CGFloat p = v * (1 - s), q = v * (1 - s * f), t = v * (1 - s * (1 - f));
    CGFloat r, g, b;
    switch (i) {
        case 0: r = v; g = t; b = p; break;
        case 1: r = q; g = v; b = p; break;
        case 2: r = p; g = v; b = t; break;
        case 3: r = p; g = q; b = v; break;
        case 4: r = t; g = p; b = v; break;
        default: r = v; g = p; b = q; break;
    }
    return ((int)lroundf(r * 255) << 16) | ((int)lroundf(g * 255) << 8) | (int)lroundf(b * 255);
}

- (void)setPick:(int)c {
    CGFloat r = ((c >> 16) & 255) / 255.0, g = ((c >> 8) & 255) / 255.0, b = (c & 255) / 255.0;
    CGFloat mx = MAX(r, MAX(g, b)), mn = MIN(r, MIN(g, b)), d = mx - mn;
    _pickV = mx;
    _pickS = (mx <= 0) ? 0 : d / mx;
    if (d > 0) {
        if (mx == r) _pickH = 60 * fmod((g - b) / d, 6);
        else if (mx == g) _pickH = 60 * ((b - r) / d + 2);
        else _pickH = 60 * ((r - g) / d + 4);
        if (_pickH < 0) _pickH += 360;
    }
}

// [MAP] SettingsPage.kt:386 openPicker
- (void)openPicker:(DgVal *)v {
    [self commitEdit];
    _bindingKey = nil;
    _picker = v;
    _hexEditing = NO;
    [self setPick:[v getColor]];
}

// [MAP] SettingsPage.kt:394 closePicker
- (void)closePicker {
    if (_hexEditing) [self applyHex];
    _picker = nil;
    _pickerDrag = 0;
    _hexEditing = NO;
}

// [MAP] SettingsPage.kt:401 applyHex
- (void)applyHex {
    _hexEditing = NO;
    DgVal *v = _picker; if (!v) return;
    int c = DgParseHex(_hexText);
    if (c < 0) return;
    [v setColor:c];
    [self setPick:c];
}

// [MAP] SettingsPage.kt:409 dragPicker
- (void)dragPicker {
    DgVal *v = _picker; if (!v) return;
    CGRect bar = _pickerBars[_pickerDrag - 1];
    if (bar.size.width <= 0) return;
    CGFloat p = DgClamp01((_ui.mx - bar.origin.x) / bar.size.width);
    switch (_pickerDrag) {
        case 1: _pickH = p * 360; break;
        case 2: _pickS = p; break;
        case 3: _pickV = p; break;
    }
    [v setColor:[self hsvWithH:_pickH s:_pickS v:_pickV]];
}

// ---------------------------------------------------------------- 布局（:518 layout / :531 layoutHeight）
- (NSArray<NSArray *> *)layout:(NSArray<DgGroup *> *)groups view:(CGRect)view {
    int cols = view.size.width >= 560 ? 2 : 1;
    NSMutableArray<NSNumber *> *colY = [NSMutableArray array];
    for (int i = 0; i < cols; i++) [colY addObject:@0];
    NSMutableArray<NSArray *> *out = [NSMutableArray array];
    for (DgGroup *g in groups) {
        // B2b：手机端设置行紧凑一档（40→36pt），组间留白 14→10；iPad 原值逐字不变。
        CGFloat rowH = DgIsPhone() ? 36.0f : 40.0f;
        CGFloat h = 36 + g.rows.count * rowH + 6; // rowH :514，headH=36 :515
        int c = 0;
        for (int i = 1; i < cols; i++) {
            if (colY[i].doubleValue < colY[c].doubleValue - 0.5) c = i;
        }
        CGFloat y = colY[c].doubleValue;
        colY[c] = @(y + h + (DgIsPhone() ? 10.0f : 14.0f)); // gap :513
        [out addObject:@[@(c), @(y), @(h)]];
    }
    return out;
}

- (CGFloat)layoutHeight:(NSArray<DgGroup *> *)groups view:(CGRect)view {
    NSArray<NSArray *> *placed = [self layout:groups view:view];
    CGFloat maxEnd = 0;
    for (NSArray *p in placed) {
        CGFloat end = [p[1] doubleValue] + [p[2] doubleValue] + 14;
        if (end > maxEnd) maxEnd = end;
    }
    return MAX(0, maxEnd - 14);
}

// [MAP] SettingsPage.kt:535 drawTab
- (void)drawTab:(NSArray<DgGroup *> *)groups view:(CGRect)view scroll:(CGFloat)scroll animate:(BOOL)animate {
    int cols = view.size.width >= 560 ? 2 : 1;
    CGFloat colW = (view.size.width - 12 - 14 * (cols - 1)) / cols;
    NSArray<NSArray *> *placed = [self layout:groups view:view];
    [groups enumerateObjectsUsingBlock:^(DgGroup *g, NSUInteger gi, BOOL *stop) {
        NSArray *p = placed[gi];
        int c = [p[0] intValue];
        CGFloat gy = [p[1] doubleValue], gh = [p[2] doubleValue];
        CGRect b = DgB(view.origin.x + c * (colW + 14), view.origin.y + gy - scroll, colW, gh);
        if (DgBottom(b) < view.origin.y || b.origin.y > DgBottom(view)) return;
        if (animate) {
            [_ui itemAnim:(int)gi block:^{ [self drawGroup:b group:g clip:view]; }];
        } else {
            [self drawGroup:b group:g clip:view];
        }
    }];
}

// [MAP] SettingsPage.kt:293 draw
- (void)draw:(CGRect)page {
    [_pickerHitKeys removeAllObjects];
    [_keyButtonKeys removeAllObjects];
    [_keyResetHits removeAllObjects];
    [_ui headerAnim:^{
        [_ui text:DgI18nText(@"Settings") x:page.origin.x y:page.origin.y size:22 color:DgTextPrimary font:DgFontDisplay];
        [_ui text:DgI18nText(@"Changes apply instantly and are saved automatically") x:page.origin.x y:page.origin.y + 30 size:11 color:DgTextSecondary font:DgFontSemibold];
        [self drawTabs:page];
    }];

    CGFloat top = page.origin.y + 54;
    // UpdateChecker.available：iOS 无更新检查后端，恒 nil（差异点：:302 版本提醒条不显示）
    BOOL checkOn = [_checkUpdatesVal getBool];
    (void)checkOn;
    CGRect view = DgB(page.origin.x, top, page.size.width, DgBottom(page) - top);
    _area = view;

    NSInteger tab = MIN((NSInteger)_tabs.count - 1, MAX(0, [DgScreenState shared].settingsTab));
    CGFloat contentH = [self layoutHeight:_tabs[tab] view:view];
    _maxScroll = MAX(0, contentH + _ui.bottomInset - view.size.height);
    _target = MIN(_maxScroll, MAX(0, _target));
    _pos = MIN(_maxScroll, MAX(0, _pos));

    CGFloat t = DgSpringTick(&_tabFade, 1);
    int from = _tabFrom;
    [_ui beginClip:view];
    if (from >= 0 && from != tab && t < 0.999f) {
        CGFloat dir = (tab > from) ? 1 : -1;
        CGFloat out = DgClamp01(1 - t * 1.6);
        if (out > 0.01f) {
            NSUInteger keep = _ui.hits.count;
            [_ui shiftedDx:-dir * 36 * DgClamp01(t) dy:0 alpha:out block:^{
                [self drawTab:_tabs[from] view:view scroll:_tabFromPos animate:NO];
            }];
            while (_ui.hits.count > keep) [_ui.hits removeLastObject];
        }
        [_ui shiftedDx:dir * 36 * (1 - t) dy:0 alpha:DgClamp01(t) block:^{
            [self drawTab:_tabs[tab] view:view scroll:_pos animate:NO];
        }];
    } else {
        _tabFrom = -1;
        [self drawTab:_tabs[tab] view:view scroll:_pos animate:YES];
    }
    [_ui endClip];

    if (_maxScroll > 0 && contentH > 0) {
        CGFloat th = MAX(30, view.size.height * view.size.height / contentH);
        CGFloat ty = view.origin.y + (view.size.height - th) * (_pos / _maxScroll);
        [_ui.ctx drawShape:DgB(DgRight(view) - 4, ty, 4, th) style:DgShape(DgC(1, 1, 1, 0.30), 2)];
    }
    [self drawPicker:view];
}

// [MAP] SettingsPage.kt:548 drawUpdate（后端缺失，draw 调用点恒不进入；函数体按源码时序保留）
- (void)drawUpdate:(CGRect)b version:(NSString *)version download:(NSString *)download {
    [_ui card:b color:DgColorA(DgRed, 0.16) radius:12];
    NSString *label = [DgI18nText(@"New version available: ") stringByAppendingString:version];
    [_ui text:label x:b.origin.x + 14 y:b.origin.y + 9 size:12 color:DgTextPrimary font:DgFontSemibold];
    NSString *current = @""; // UpdateChecker.currentVersion：后端缺失（差异点）
    if (current.length > 0) [_ui text:[DgI18nText(@"You have ") stringByAppendingString:current] x:b.origin.x + 14 y:b.origin.y + 25 size:10 color:DgTextSecondary];
    BOOL copied = (DgNowMillis() - _copiedAt) < 1500;
    NSString *text = copied ? DgI18nText(@"Copied") : DgI18nText(@"Copy download link");
    CGFloat w = [_ui width:text size:12 font:DgFontSemibold] + 30;
    [_ui pill:DgB(DgRight(b) - w - 8, b.origin.y + 6, w, 28) fill:DgC(1, 1, 1, 0.14) label:text glyph:nil action:^{
        // 剪贴板后端缺失：仅记录复制时间（差异点；源码 :558 写 platform.clipboard）
        _copiedAt = DgNowMillis();
    }];
}

// [MAP] SettingsPage.kt:564 drawTabs
- (void)drawTabs:(CGRect)page {
    NSArray<NSString *> *names = @[DgI18nText(@"Lyrics"), DgI18nText(@"Music & HUD")];
    CGFloat tabW = 104;
    CGRect bar = DgB(DgRight(page) - tabW * names.count - 8, page.origin.y + 2, tabW * names.count + 8, 32);
    [_ui card:bar color:DgCard radius:11]; // 【玻璃替换点】源码此处为 CARD 纯色卡；R10 玻璃槽登记走 DgContext.drawGlass
    CGFloat p = DgSpringTick(&_tabPill, (CGFloat)[DgScreenState shared].settingsTab);
    [names enumerateObjectsUsingBlock:^(NSString *n, NSUInteger i, BOOL *stop) {
        CGRect b = DgB(bar.origin.x + 4 + i * tabW, bar.origin.y + 4, tabW, 24);
        if ((int)i != [DgScreenState shared].settingsTab && [_ui hover:b]) [_ui card:b color:DgCardHover radius:8];
    }];
    CGFloat stretch = MIN(18, fabs(_tabPill.v) * 6);
    CGFloat clamped = (p < -0.06) ? -0.06 : (p > (CGFloat)names.count - 0.94 ? (CGFloat)names.count - 0.94 : p);
    CGFloat px = bar.origin.x + 4 + clamped * tabW - (_tabPill.v > 0 ? stretch : 0);
    [_ui.ctx drawShape:DgB(px, bar.origin.y + 4, tabW + stretch, 24) style:DgShape(DgRed, 8)];

    [names enumerateObjectsUsingBlock:^(NSString *n, NSUInteger i, BOOL *stop) {
        CGRect b = DgB(bar.origin.x + 4 + i * tabW, bar.origin.y + 4, tabW, 24);
        CGFloat on = DgClamp01(1 - fabs(p - (CGFloat)i));
        [_ui text:n cx:b.origin.x + b.size.width / 2.0f cy:b.origin.y + 12.0f size:12
            color:DgColorMix(DgTextSecondary, DgTextPrimary, on) font:DgFontSemibold];
        [_ui addHit:b key:[NSString stringWithFormat:@"settings.tab.%ld", (long)i] action:^{
            if ([DgScreenState shared].settingsTab != (int)i) {
                [self commitEdit];
                self->_tabFrom = [DgScreenState shared].settingsTab;
                self->_tabFromPos = self->_pos;
                self->_tabFade.x = 0; self->_tabFade.v = 0;
                [DgScreenState shared].settingsTab = (int)i;
                [self resetScroll];
                self->_bindingKey = nil;
            }
        }];
    }];
}

// [MAP] SettingsPage.kt:598 drawGroup
- (void)drawGroup:(CGRect)b group:(DgGroup *)g clip:(CGRect)clip {
    DgContext *ctx = _ui.ctx;
    [ctx drawShape:b style:DgShape(DgC(1, 1, 1, 0.05), 14)]; // 【玻璃替换点】分组半透明纯色底；R10 玻璃槽由宿主 DgGlassSlot 承接
    CGFloat x = b.origin.x + 14;
    CGFloat iw = b.size.width - 28;
    NSString *title = DgI18nText(g.title);
    [_ui text:title x:x y:b.origin.y + 13 size:13 color:DgTextPrimary font:DgFontSemibold];
    [_ui text:DgI18nText(g.sub) x:x + [_ui width:title size:13 font:DgFontSemibold] + 8 y:b.origin.y + 14.5 size:10 color:DgTextTertiary];

    if (g.toggle) {
        DgModule *m = g.owner;
        [_ui toggleSwitch:DgB(DgRight(b) - 14 - 34, b.origin.y + 9, 34, 20) on:m.enabled clip:clip key:m action:^{ m.enabled = !m.enabled; }];
    }

    CGFloat y = b.origin.y + 36;
    BOOL moduleOff = !g.owner.enabled;
    for (DgRow *r in g.rows) {
        [ctx drawShape:DgB(x, y, iw, 1) style:DgShape(DgC(1, 1, 1, 0.06), 1)];
        BOOL depOn = r.dep == nil || [r.dep getBool];
        BOOL dim = moduleOff || !depOn;
        CGFloat target = dim ? 0.4 : 1;
        NSNumber *rid = @(r.rowId);
        DgSettingsSpringBox *box = _rowFade[rid];
        if (!box) { box = [DgSettingsSpringBox new]; box.s = DgSpringMake(170, 26, target); _rowFade[rid] = box; }
        DgSpring tmpSpring = box.s; DgSpringTick(&tmpSpring, target); box.s = tmpSpring;
        CGFloat alpha = DgClamp01(box.s.x);
        alpha = MIN(1, MAX(0.4, alpha));
        BOOL faded = alpha < 0.999f;
        if (faded) [ctx pushOpacity:alpha];
        CGFloat rowH = DgIsPhone() ? 36.0f : 40.0f; // B2b：手机紧凑行高
        [self drawRow:DgB(x, y, iw, rowH) row:r clip:clip];
        if (faded) [ctx popOpacity];
        y += rowH;
    }
}

// [MAP] SettingsPage.kt:626 drawRow
- (void)drawRow:(CGRect)b row:(DgRow *)r clip:(CGRect)clip {
    CGFloat ctlW;
    switch (r.ctl) {
        case DgCtlToggle: ctlW = 34; break;
        case DgCtlSlider: ctlW = 166; break;
        case DgCtlKey: ctlW = 130; break;
        case DgCtlLanguage: ctlW = 142; break;
        case DgCtlColor: ctlW = 92; break;
        case DgCtlFont: ctlW = 166; break;
        case DgCtlChoice: ctlW = 144; break;
        case DgCtlAction: ctlW = 64; break;
    }
    CGFloat textW = b.size.width - ctlW - 14;
    [_ui text:[_ui trim:DgI18nText(r.label) maxW:textW size:12 font:DgFontMedium] x:b.origin.x y:b.origin.y + 8 size:12 color:DgTextPrimary font:DgFontMedium];
    if (r.desc.length > 0) [_ui text:[_ui trim:DgI18nText(r.desc) maxW:textW size:9.5] x:b.origin.x y:b.origin.y + 24 size:9.5 color:DgTextTertiary];
    CGFloat cy = b.origin.y + b.size.height / 2;
    CGFloat cx = DgRight(b) - ctlW;

    switch (r.ctl) {
        case DgCtlToggle: {
            DgVal *v = r.value;
            [_ui toggleSwitch:DgB(cx, cy - 10, 34, 20) on:[v getBool] clip:clip key:v action:^{ [v setBool:![v getBool]]; }];
            break;
        }
        case DgCtlSlider: [self drawSlider:b row:r clip:clip cx:cx cy:cy]; break;
        case DgCtlKey: [self drawKeyButton:r.value clip:clip cx:cx cy:cy]; break;
        case DgCtlColor: {
            DgVal *v = r.value;
            BOOL open = _picker == v;
            CGRect box = DgB(cx - 4, cy - 13, 96, 26);
            if (open || [_ui hover:box]) [_ui card:box color:DgCardHover radius:7];
            [_ui.ctx drawShape:DgB(cx, cy - 9, 18, 18) style:DgShapeBorder(DgRgbColor([v getColor]), 6, 1, DgC(1, 1, 1, 0.35))];
            [_ui text:[v hexString] x:cx + 26 cy:cy size:11 color:open ? DgTextPrimary : DgTextSecondary font:DgFontSemibold];
            if (open) _pickerAnchor = b;
            CGRect hit = DgIntersect(box, clip);
            [_pickerHitKeys addObject:r.ident];
            [_ui addHit:hit key:r.ident action:^{
                if (self->_picker == v) [self closePicker]; else [self openPicker:v];
            }];
            break;
        }
        case DgCtlFont: [self drawFontPicker:r.value clip:clip cx:cx cy:cy]; break;
        case DgCtlChoice: {
            DgVal *v = r.value;
            NSArray<NSString *> *labels = [self choiceLabels:r.ident];
            int idx = MIN((int)labels.count - 1, MAX(0, [v getInt] - v.minRange));
            [self stepper:clip cx:cx cy:cy label:DgI18nText(labels[idx]) enabled:labels.count > 1 step:^(int delta) {
                [v setInt:v.minRange + DgFloorMod([v getInt] - v.minRange + delta, (int)labels.count)];
            }];
            break;
        }
        case DgCtlLanguage: {
            DgVal *v = r.value;
            CGFloat sel0 = MAX(0, [v getInt]);
            DgSettingsSpringBox *box = _langPill[v.ident];
            if (!box) { box = [DgSettingsSpringBox new]; box.s = DgSpringMake(320, 24, sel0); _langPill[v.ident] = box; }
            DgSpring tmpSpring = box.s; DgSpringTick(&tmpSpring, sel0); box.s = tmpSpring;
            CGFloat sel = box.s.x;
            for (int i = 0; i < 2; i++) {
                CGRect button = DgB(cx + i * 74, cy - 12, 68, 24);
                [_ui card:button color:([_ui hover:button] && [v getInt] != i) ? DgCardHover : DgCard radius:7];
            }
            if ([v getInt] >= 0) [_ui card:DgB(cx + sel * 74, cy - 12, 68, 24) color:DgRed radius:7];
            NSArray<NSString *> *labels = @[@"English", @"中文"];
            [labels enumerateObjectsUsingBlock:^(NSString *label, NSUInteger i, BOOL *stop) {
                CGRect button = DgB(cx + i * 74, cy - 12, 68, 24);
                [_ui text:label cx:button.origin.x + button.size.width / 2.0f cy:cy
                         size:11 color:DgTextPrimary font:DgFontMedium];
                [_ui addHit:DgIntersect(button, clip) key:[NSString stringWithFormat:@"settings.lang.%@", v.ident] action:^{
                    [v setInt:(int)i];
                    // module.applyLanguage()：iOS 无语言热切换后端（差异点；值已写入 dango_language）
                }];
            }];
            break;
        }
        case DgCtlAction: {
            CGRect box = DgB(cx, cy - 10, ctlW, 20);
            [_ui card:box color:[_ui hover:box] ? DgCardHover : DgCard radius:7];
            [_ui.ctx drawChevronCx:cx + ctlW / 2 cy:cy size:10 angle:0 color:DgTextSecondary];
            [_ui addHit:DgIntersect(box, clip) key:r.ident action:r.action];
            break;
        }
    }
}

// choiceLabels（:49-52，v1.7.5 仅 lyricColors / audioOutput）
- (NSArray<NSString *> *)choiceLabels:(NSString *)field {
    static NSDictionary *map;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        map = @{
            @"lyricColors": @[@"Custom color", @"Cover color", @"Cover gradient", @"Rainbow"],
            @"audioOutput": @[@"Auto", @"Java Sound", @"Game audio (OpenAL)"],
        };
    });
    return map[field] ?: @[];
}

// [MAP] SettingsPage.kt:692 stepper
- (void)stepper:(CGRect)clip cx:(CGFloat)cx cy:(CGFloat)cy label:(NSString *)label enabled:(BOOL)enabled step:(void(^)(int))step {
    CGRect prev = DgB(cx, cy - 11, 22, 22);
    CGRect next = DgB(cx + 122, cy - 11, 22, 22);
    NSArray *btns = @[
        @[ [NSValue valueWithCGRect:prev], @"◀", @(-1) ],
        @[ [NSValue valueWithCGRect:next], @"▶", @(1) ],
    ];
    for (NSArray *t in btns) {
        CGRect button = [t[0] CGRectValue];
        NSString *glyph = t[1];
        int delta = [t[2] intValue];
        [_ui card:button color:[_ui hover:button] ? DgCardHover : DgCard radius:6];
        [_ui icon:glyph cx:button.origin.x + 11 cy:cy size:8 color:enabled ? DgTextPrimary : DgTextTertiary];
        [_ui addHit:DgIntersect(button, clip) key:nil action:^{ step(delta); }];
    }
    NSString *shown = [_ui trim:label maxW:94 size:11 font:DgFontMedium];
    [_ui text:shown cx:cx + 72.0f cy:cy size:11 color:DgTextPrimary font:DgFontMedium];
}

// [MAP] SettingsPage.kt:708 drawFontPicker
- (void)drawFontPicker:(DgFontChoice *)choice clip:(CGRect)clip cx:(CGFloat)cx cy:(CGFloat)cy {
    NSArray<NSString *> *files = @[]; // LyricFonts.list()：iOS 无 fonts 目录扫描后端（差异点）
    int index;
    if (![choice.smooth getBool]) index = 0;
    else if ([choice.font getText].length == 0 || ![files containsObject:[choice.font getText]]) index = 1;
    else index = 2 + (int)[files indexOfObject:[choice.font getText]];
    NSString *name;
    if (index == 0) name = DgI18nText(@"Pixel font");
    else if (index == 1) name = DgI18nText(@"Smooth font");
    else name = files[index - 2];

    [self stepper:clip cx:cx + 22 cy:cy label:name enabled:YES step:^(int delta) {
        int next = DgFloorMod(index + delta, (int)files.count + 2);
        if ([choice.smooth getBool] != (next != 0)) [choice.smooth setBool:![choice.smooth getBool]];
        [choice.font setText:next >= 2 ? files[next - 2] : @""];
    }];

    CGRect folder = DgB(cx, cy - 11, 18, 22);
    DgColor tint = [_ui hover:folder] ? DgTextPrimary : DgTextSecondary;
    [_ui card:DgB(folder.origin.x + 2, cy - 5, 6, 3) color:tint radius:1];
    [_ui card:DgB(folder.origin.x + 2, cy - 3, 14, 9) color:tint radius:2];
    [_ui addHit:DgIntersect(folder, clip) key:nil action:^{
        // LyricFonts.openFolder() 不可用；提示栏告知字体目录（等价 Library.showStatus，:735）
        NSString *folderPath = [[CalenorConfig shared].configDir stringByAppendingPathComponent:@"fonts"];
        [[DgLibrary shared] showStatus:[NSString stringWithFormat:@"%@%@%@",
            DgI18nText(@"Fonts folder: "), folderPath, DgI18nText(@" (put .ttf / .otf files here)")]];
    }];
}

// [MAP] SettingsPage.kt:739 drawSlider
- (void)drawSlider:(CGRect)b row:(DgRow *)r clip:(CGRect)clip cx:(CGFloat)cx cy:(CGFloat)cy {
    DgContext *ctx = _ui.ctx;
    CGRect track = DgB(cx + 2, cy - 2, 108, 4);
    DgVal *v = r.value;
    CGFloat p;
    if (v.kind == DgValInt || v.kind == DgValFloat) {
        CGFloat min, max;
        if (v.kind == DgValInt) { min = v.minRange; max = v.maxRange; p = ([v getInt] - min) / (max - min); }
        else { min = v.fMin; max = v.fMax; p = ([v getFloat] - min) / (max - min); }
        p = DgClamp01(p);
    } else p = 0;
    BOOL active = _dragValue == v;
    if (active) _dragTrack = track;
    [ctx drawShape:track style:DgShape(DgTrackColor, 2)];
    [ctx drawShape:DgB(track.origin.x, track.origin.y, track.size.width * p, track.size.height) style:DgShape(DgRed, 2)];
    CGFloat k = (active || [_ui hover:DgExpand(track, 6, 10)]) ? 14 : 11;
    [ctx drawShape:DgB(track.origin.x + track.size.width * p - k / 2, cy - k / 2, k, k) style:DgShape(DgC(1, 1, 1, 1), k / 2)];

    CGRect vb = DgB(DgRight(b) - 46, cy - 10, 46, 20);
    if (_editRow == r) {
        _editRect = vb;
        [_ui card:vb color:DgCardHover radius:6];
        [ctx drawShape:vb style:DgShapeBorder(DgColorTransparent, 6, 1, DgRed)];
        NSString *caret = DgCaretVisible() ? @"|" : @"";
        NSString *et = [_editText stringByAppendingString:caret];
        [_ui text:et x:DgRight(vb) - 6 - [_ui width:et size:11 font:DgFontSemibold] cy:cy size:11 color:DgTextPrimary font:DgFontSemibold];
    } else {
        NSString *s = [self fmtRow:r];
        CGFloat sw = [_ui width:s size:11 font:DgFontSemibold];
        BOOL hot = [_ui hover:vb];
        if (hot) [_ui card:DgB(DgRight(b) - sw - 6, cy - 10, sw + 6, 20) color:DgCardHover radius:6];
        [_ui text:s x:DgRight(b) - sw - (hot ? 3 : 0) cy:cy size:11
            color:active ? DgRed : (hot ? DgTextPrimary : DgTextSecondary) font:DgFontSemibold];
    }
    [_ui addHit:DgIntersect(vb, clip) key:@"dango:edit" action:^{ [self startEdit:r]; }];
    [_ui addHit:DgIntersect(DgExpand(track, 8, 12), clip) key:nil action:^{
        [CalenorUISfx play:CalenorSfxSlider]; // -43 R16：滑条手势开始一次音效，拖动过程不重复
        self->_dragValue = v;
        self->_dragTrack = track;
        [self applyDrag];
    }];
}

// [MAP] SettingsPage.kt:778 drawKeyButton
- (void)drawKeyButton:(DgVal *)v clip:(CGRect)clip cx:(CGFloat)cx cy:(CGFloat)cy {
    CGRect kb = DgB(cx, cy - 12, 72, 24);
    BOOL binding = _bindingKey == v;
    [_ui card:kb color:binding ? DgColorA(DgRed, 0.22) : ([_ui hover:kb] ? DgCardHover : DgCard) radius:7];
    if (binding) [_ui.ctx drawShape:kb style:DgShapeBorder(DgColorTransparent, 7, 1, DgRed)];
    NSString *name;
    if (binding) name = DgI18nText(@"Press a key");
    else if ([v getInt] == 0) name = DgI18nText(@"None");
    else {
        NSString *n = DgKeyName([v getInt]);
        name = n ?: [NSString stringWithFormat:@"#%ld", (long)[v getInt]];
    }
    NSString *s = [_ui trim:name maxW:kb.size.width - 10 size:11 font:DgFontSemibold];
    [_ui text:s cx:kb.origin.x + kb.size.width / 2.0f cy:cy size:11
        color:binding ? DgRed : ([v getInt] == 0 ? DgTextTertiary : DgTextPrimary) font:DgFontSemibold];
    CGRect hb = DgIntersect(kb, clip);
    [_keyButtonKeys addObject:v.ident];
    [_ui addHit:hb key:v.ident action:^{ self->_bindingKey = (self->_bindingKey == v) ? nil : v; }];

    CGRect reset = DgB(DgRight(kb) + 6, kb.origin.y, 52, kb.size.height);
    [_ui card:reset color:[_ui hover:reset] ? DgCardHover : DgCard radius:7];
    NSString *label = DgI18nText(@"Reset");
    [_ui text:label cx:reset.origin.x + reset.size.width / 2.0f cy:cy
        size:11 color:DgTextSecondary font:DgFontMedium];
    DgHit *resetHit = [DgHit new];
    resetHit.bounds = DgIntersect(reset, clip);
    resetHit.key = [v.ident stringByAppendingString:@":reset"];
    resetHit.action = ^{
        self->_bindingKey = nil;
        [v reset]; // module.resetKeyBinding(v) 等价：恢复默认键位（:802）
    };
    [_keyResetHits addObject:resetHit];
    [_ui.hits addObject:resetHit];
}

// [MAP] SettingsPage.kt:809 resetKeyAt（接口约定：iOS 无键盘 → 恒 NO；重置经普通点击动作完成）
- (BOOL)resetKeyAt:(int)mx my:(int)my {
    (void)mx; (void)my;
    return NO;
}

// [MAP] SettingsPage.kt:817 applyDrag
- (void)applyDrag {
    DgVal *v = _dragValue; if (!v) return;
    if (_dragTrack.size.width <= 0) return;
    CGFloat p = DgClamp01((_ui.mx - _dragTrack.origin.x) / _dragTrack.size.width);
    if (v.kind == DgValInt) {
        [v setInt:(int)lroundf(v.minRange + p * (v.maxRange - v.minRange))];
    } else if (v.kind == DgValFloat) {
        [v setFloat:v.fMin + p * (v.fMax - v.fMin)];
    }
}

// [MAP] SettingsPage.kt:830 keyTyped
- (BOOL)keyTyped:(unichar)ch keyCode:(int)keyCode {
    if (_hexEditing) {
        if (keyCode == 28 || keyCode == 156) [self applyHex];           // RETURN / NUMPADENTER
        else if (keyCode == 1) _hexEditing = NO;                         // ESCAPE
        else if (keyCode == 14) { if (_hexText.length > 0) _hexText = [_hexText substringToIndex:_hexText.length - 1]; } // BACK
        else if ((ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'f') || (ch >= 'A' && ch <= 'F')) {
            if (_hexText.length < 6) _hexText = [_hexText stringByAppendingString:[NSString stringWithFormat:@"%c", toupper(ch)]];
        }
        // ctrlDown+A 全选清空：iOS 无 Ctrl 组合键（差异点；源码 :837）
        return YES;
    }
    if (_picker != nil && keyCode == 1) { [self closePicker]; return YES; }

    if (_editRow != nil) {
        if (keyCode == 28 || keyCode == 156) [self commitEdit];
        else if (keyCode == 1) _editRow = nil;
        else if (keyCode == 14) { if (_editText.length > 0) _editText = [_editText substringToIndex:_editText.length - 1]; }
        else if ((ch >= '0' && ch <= '9') || ch == '.' || ch == ',' || ch == '-') {
            if (_editText.length < 10) _editText = [_editText stringByAppendingString:[NSString stringWithFormat:@"%c", ch]];
        }
        // ctrlDown+A 全选清空：差异点同上
        return YES;
    }

    DgVal *v = _bindingKey;
    if (!v) return NO;
    if (keyCode == 1) { /* ESCAPE：取消录制，源码 :861 空分支 */ }
    else if ((keyCode == 14 || keyCode == 211) && v.minRange <= 0) [v setInt:0];
    else if (keyCode != 0) [v setInt:keyCode];
    _bindingKey = nil;
    return YES;
}

// [MAP] SettingsPage.kt:869 bindMouse（接口约定：恒 NO）
- (BOOL)bindMouse:(int)button {
    (void)button;
    return NO;
}

// [MAP] SettingsPage.kt:423 drawPicker
- (void)drawPicker:(CGRect)view {
    DgVal *v = _picker; if (!v) return;
    DgContext *ctx = _ui.ctx;
    CGFloat w = 224, h = 178;
    CGFloat px = DgRight(_pickerAnchor) - w;
    CGFloat py = DgBottom(_pickerAnchor) + 2;
    if (py + h > DgBottom(view)) py = _pickerAnchor.origin.y - h - 2;
    px = MIN(DgRight(view) - w - 8, MAX(view.origin.x, px));
    py = MIN(DgBottom(view) - h, MAX(view.origin.y, py));
    CGRect panel = DgB(px, py, w, h);
    [ctx drawShape:panel style:DgShapeBorder(DgC(0.11, 0.11, 0.13, 0.98), 12, 1, DgC(1, 1, 1, 0.14))]; // 【玻璃替换点】取色器面板
    NSMutableArray<DgHit *> *hits = [NSMutableArray array];
    CGFloat x = px + 12, iw = w - 24;
    CGFloat y = py + 12;

    [ctx drawShape:DgB(x, y, 28, 28) style:DgShapeBorder(DgRgbColor([v getColor]), 8, 1, DgC(1, 1, 1, 0.35))];
    CGRect hexBox = DgB(x + 36, y + 2, 86, 24);
    [_ui card:hexBox color:_hexEditing ? DgCardHover : DgCard radius:6];
    if (_hexEditing) [ctx drawShape:hexBox style:DgShapeBorder(DgColorTransparent, 6, 1, DgRed)];
    NSString *hexShown = _hexEditing ? [@"#" stringByAppendingString:_hexText] : [v hexString];
    if (_hexEditing && DgCaretVisible()) hexShown = [hexShown stringByAppendingString:@"|"];
    [_ui text:hexShown x:hexBox.origin.x + 8 cy:hexBox.origin.y + 12.0f size:11 color:DgTextPrimary font:DgFontSemibold];
    DgHit *hexHit = [DgHit new];
    hexHit.bounds = hexBox; hexHit.key = @"picker:hex";
    hexHit.action = ^{ if (!self->_hexEditing) { self->_hexEditing = YES; self->_hexText = [[v hexString] stringByReplacingOccurrencesOfString:@"#" withString:@""]; } };
    [hits addObject:hexHit];

    NSString *reset = DgI18nText(@"Reset");
    CGFloat resetW = [_ui width:reset size:11 font:DgFontMedium] + 16;
    CGRect resetBox = DgB(px + w - 12 - resetW, y + 2, resetW, 24);
    [_ui card:resetBox color:[_ui hover:resetBox] ? DgCardHover : DgCard radius:6];
    [_ui text:reset x:resetBox.origin.x + 8 cy:resetBox.origin.y + 12.0f size:11 color:DgTextSecondary font:DgFontMedium];
    DgHit *resetHit = [DgHit new];
    resetHit.bounds = resetBox; resetHit.key = @"picker:reset";
    resetHit.action = ^{ [v resetColor]; [self setPick:[v getColor]]; self->_hexEditing = NO; };
    [hits addObject:resetHit];
    y += 40;

    int segs[3] = { 36, 20, 20 };
    for (int bi = 0; bi < 3; bi++) {
        CGRect bar = DgB(x, y, iw, 12);
        _pickerBars[bi] = bar;
        int n = segs[bi];
        CGFloat sw = bar.size.width / n;
        for (int k = 0; k < n; k++) {
            CGFloat tt = (k + 0.5) / n;
            int c;
            if (bi == 0) c = [self hsvWithH:tt * 360 s:1 v:1];
            else if (bi == 1) c = [self hsvWithH:_pickH s:tt v:MAX(_pickV, 0.15)];
            else c = [self hsvWithH:_pickH s:_pickS v:tt];
            CGFloat radius = (k == 0 || k == n - 1) ? 6 : 0;
            [ctx drawShape:DgB(bar.origin.x + k * sw, bar.origin.y, sw + 0.6, bar.size.height) style:DgShape(DgRgbColor(c), radius)];
        }
        CGFloat knob = (bi == 0) ? _pickH / 360 : (bi == 1 ? _pickS : _pickV);
        CGFloat kx = bar.origin.x + bar.size.width * DgClamp01(knob);
        [ctx drawShape:DgB(kx - 7, bar.origin.y - 1, 14, 14) style:DgShapeBorder(DgRgbColor([v getColor]), 7, 2, DgC(1, 1, 1, 1))];
        DgHit *barHit = [DgHit new];
        barHit.bounds = DgExpand(bar, 4, 6);
        barHit.key = [NSString stringWithFormat:@"picker:bar%d", bi];
        int dragIdx = bi + 1;
        barHit.action = ^{ self->_pickerDrag = dragIdx; self->_hexEditing = NO; [self dragPicker]; };
        [hits addObject:barHit];
        y += 26;
    }

    y += 4;
    static const int presets[8] = { 0xF7E1D7, 0xFFFFFF, 0xFFB3C8, 0xFF5C8A, 0xFFD27A, 0xA8E6CF, 0x8EC5FF, 0xC5A3FF };
    for (NSUInteger i = 0; i < 8; i++) {
        CGRect sb = DgB(x + i * (iw - 18) / 7, y, 18, 18);
        BOOL sel = [v getColor] == presets[i];
        if (sel) [ctx drawShape:DgExpand(sb, 3, 3) style:DgShapeBorder(DgColorTransparent, 12, 1.5, DgTextPrimary)];
        [ctx drawShape:sb style:DgShapeBorder(DgRgbColor(presets[i]), 9, 1, DgC(1, 1, 1, 0.25))];
        DgHit *pHit = [DgHit new];
        pHit.bounds = DgExpand(sb, 3, 3);
        pHit.key = [NSString stringWithFormat:@"picker:preset%lu", (unsigned long)i];
        pHit.action = ^{ [v setColor:presets[i]]; [self setPick:presets[i]]; self->_hexEditing = NO; };
        [hits addObject:pHit];
    }

    DgHit *panelHit = [DgHit new];
    panelHit.bounds = panel; panelHit.key = @"picker:panel"; panelHit.action = ^{};
    [hits addObject:panelHit];

    for (DgHit *hh in hits) [_pickerHitKeys addObject:hh.key];
    for (NSInteger i = (NSInteger)hits.count - 1; i >= 0; i--) [_ui.hits insertObject:hits[i] atIndex:0];
}

@end

NS_ASSUME_NONNULL_END
