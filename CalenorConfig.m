// CalenorConfig.m
#import "CalenorMod.h"

// ===== plist 键名（集中管理，避免散落字符串拼写错误）=====
static NSString *const kCalenorPluginDisabled = @"plugin_disabled";
static NSString *const kCalenorPerfMode       = @"perf_mode";
static NSString *const kCalenorLogEnabled     = @"log_enabled";
static NSString *const kCalenorGlassTierKey    = @"ui_glass_tier"; // R32：毛玻璃两档 0=更通透 / 1=更磨砂，默认 0（最通透）

static NSString *const kCalenorFpsEnabled     = @"fps_enabled";
static NSString *const kCalenorFpsX           = @"fps_x";
static NSString *const kCalenorFpsY           = @"fps_y";
static NSString *const kCalenorFpsScale      = @"fps_scale";
static NSString *const kCalenorFpsHz         = @"fps_refresh_hz";

static NSString *const kCalenorCpsEnabled     = @"cps_enabled";
static NSString *const kCalenorCpsX           = @"cps_x";
static NSString *const kCalenorCpsY           = @"cps_y";
static NSString *const kCalenorCpsScale      = @"cps_scale";
static NSString *const kCalenorCpsColorMode  = @"cps_color_mode";

static NSString *const kCalenorMusicX         = @"music_x";
static NSString *const kCalenorMusicY         = @"music_y";

// v1.1.0 主面板 UI 偏好
static NSString *const kCalenorMenuGlassOn    = @"menu_glass_on";
static NSString *const kCalenorMenuSnowOn     = @"menu_snow_on";
static NSString *const kCalenorMenuXRatio     = @"menu_x_ratio";
static NSString *const kCalenorMenuYRatio     = @"menu_y_ratio";
static NSString *const kCalenorMenuWRatio     = @"menu_w_ratio";
static NSString *const kCalenorMenuHRatio     = @"menu_h_ratio";

// v1.2.0 全屏视觉美化（独立于面板自身毛玻璃；关闭即销毁）
static NSString *const kCalenorFxSnowOn       = @"fx_snow_on";
static NSString *const kCalenorFxBlurOn       = @"fx_blur_on";
static NSString *const kCalenorWorldLyricsScale   = @"wl_scale";
static NSString *const kCalenorWorldLyricsYaw     = @"wl_yaw";
static NSString *const kCalenorWorldLyricsColor   = @"wl_color";
static NSString *const kCalenorWorldLyricsGlow    = @"wl_glow";
static NSString *const kCalenorWorldLyricsEnter     = @"wl_enter";
static NSString *const kCalenorWorldLyricsExit      = @"wl_exit";
static NSString *const kCalenorWorldLyricsBreath    = @"wl_breath";
static NSString *const kCalenorWorldLyricsFadeNear  = @"wl_fade_near";
static NSString *const kCalenorWorldLyricsFadeFar   = @"wl_fade_far";
// r24：真 3D 世界歌词——显示位置/离人距离/大小/跟随速度/视角灵敏度（全部 wl_ 前缀）
static NSString *const kCalenorWorldLyricsOffX      = @"wl_off_x";
static NSString *const kCalenorWorldLyricsOffY      = @"wl_off_y";
static NSString *const kCalenorWorldLyricsBaseDist  = @"wl_base_dist";
static NSString *const kCalenorWorldLyricsBlockHeight = @"wl_block_height";
static NSString *const kCalenorWorldLyricsFollow    = @"wl_follow";
static NSString *const kCalenorWorldLyricsRandomSpawn = @"wl_random_spawn";
static NSString *const kCalenorWorldLyricsCameraLocked = @"wl_camera_locked";
static NSString *const kCalenorWorldLyricsRandomRange = @"wl_random_range";
static NSString *const kCalenorWorldLyricsBreathOn  = @"wl_breath_on";
static NSString *const kCalenorFxSnowHex      = @"fx_snow_hex";
// v1.2.0 CPS 触屏攻击/放置热区（NSStringFromCGRect 序列化的归一化矩形；宽<=0 为未校准）
static NSString *const kCalenorCpsLeftZone    = @"cps_left_zone";
static NSString *const kCalenorCpsRightZone   = @"cps_right_zone";
// v1.2.0 面板布局一次性迁移版本号
static NSString *const kCalenorMenuLayoutVer  = @"menu_layout_ver";

static NSString *const kCalenorBallSaved      = @"ball_saved";
static NSString *const kCalenorBallX          = @"ball_x";
static NSString *const kCalenorBallY          = @"ball_y";

// 旧版本悬浮球位置键（Calenor.m 原实现使用 standardUserDefaults）
static NSString *const kLegacyFBX        = @"FB_X";
static NSString *const kLegacyFBY        = @"FB_Y";

@interface CalenorConfig ()
@property (nonatomic, copy, readwrite) NSString *configDir;
@property (nonatomic, copy, readwrite) NSString *plistPath;
@property (nonatomic, copy, readwrite) NSString *documentsDir;
@property (nonatomic, strong) NSMutableDictionary *store;
@property (nonatomic, assign) NSUInteger saveToken;
@property (nonatomic, assign, readwrite) NSUInteger configVersion;
@end

@implementation CalenorConfig

+ (instancetype)shared {
    static CalenorConfig *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ inst = [[CalenorConfig alloc] init]; });
    return inst;
}

+ (NSString *)logsDirectory {
    static NSString *dir = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // Files「我的 iPhone」根目录（/var/mobile/Documents）下的 CalenorLogs；目录不存在则创建。
        dir = @"/var/mobile/Documents/CalenorLogs";
        [[NSFileManager defaultManager] createDirectoryAtPath:dir
                                  withIntermediateDirectories:YES
                                                   attributes:nil error:nil];
    });
    return dir;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        NSArray *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
        NSString *docDir = docs.firstObject ?: NSTemporaryDirectory();
        _documentsDir = [docDir copy];
        _configDir = [docDir stringByAppendingPathComponent:@"YiXiang_Tools"];
        _plistPath = [_configDir stringByAppendingPathComponent:@"config.plist"];
        [[NSFileManager defaultManager] createDirectoryAtPath:_configDir
                                  withIntermediateDirectories:YES
                                                   attributes:nil error:nil];
        _store = [NSMutableDictionary dictionary];
        NSData *data = [NSData dataWithContentsOfFile:_plistPath];
        if (data) {
            id obj = [NSPropertyListSerialization propertyListWithData:data
                                                               options:NSPropertyListMutableContainersAndLeaves
                                                                format:NULL error:nil];
            if ([obj isKindOfClass:[NSDictionary class]]) {
                [_store addEntriesFromDictionary:obj];
            }
        }
    }
    return self;
}

#pragma mark - 通用读写

- (id)objectForKey:(NSString *)key default:(id)def {
    id v = [_store objectForKey:key];
    if (v == nil || v == (id)kCFNull) return def;
    return v;
}
- (BOOL)boolForKey:(NSString *)key default:(BOOL)def {
    id v = [self objectForKey:key default:nil];
    return [v respondsToSelector:@selector(boolValue)] ? [v boolValue] : def;
}
- (CGFloat)floatForKey:(NSString *)key default:(CGFloat)def {
    id v = [self objectForKey:key default:nil];
    return [v respondsToSelector:@selector(doubleValue)] ? (CGFloat)[v doubleValue] : def;
}
- (NSInteger)integerForKey:(NSString *)key default:(NSInteger)def {
    id v = [self objectForKey:key default:nil];
    return [v respondsToSelector:@selector(integerValue)] ? [v integerValue] : def;
}
- (void)setObject:(id)value forKey:(NSString *)key {
    if (!key) return;
    if (value == nil) [_store removeObjectForKey:key];
    else [_store setObject:value forKey:key];
    _configVersion += 1; // v1.9.1：任何写入都 bump，热路径缓存据此判脏
    [self scheduleSave];
}
- (void)setBool:(BOOL)value forKey:(NSString *)key { [self setObject:@(value) forKey:key]; }
- (void)setFloat:(CGFloat)value forKey:(NSString *)key { [self setObject:@((double)value) forKey:key]; }
- (void)setInteger:(NSInteger)value forKey:(NSString *)key { [self setObject:@(value) forKey:key]; }

- (void)scheduleSave {
    _saveToken += 1;
    NSUInteger token = _saveToken;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf && token == strongSelf.saveToken) [strongSelf saveNow];
    });
}

- (void)saveNow {
    _saveToken += 1; // 使尚未触发的防抖 block 失效
    NSError *err = nil;
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:_store
                                                                format:NSPropertyListXMLFormat_v1_0
                                                               options:0 error:&err];
    if (!data || ![data writeToFile:_plistPath options:NSDataWritingAtomic error:&err]) {
        NSLog(@"[CalenorMod] 配置写入失败: %@", err.localizedDescription ?: @"unknown");
    }
}

#pragma mark - 全局开关

- (BOOL)pluginDisabled { return [self boolForKey:kCalenorPluginDisabled default:NO]; }
- (void)setPluginDisabled:(BOOL)v { [self setBool:v forKey:kCalenorPluginDisabled]; }

- (BOOL)perfMode { return [self boolForKey:kCalenorPerfMode default:NO]; }
- (void)setPerfMode:(BOOL)v { [self setBool:v forKey:kCalenorPerfMode]; }

- (BOOL)logEnabled { return [self boolForKey:kCalenorLogEnabled default:NO]; }
- (void)setLogEnabled:(BOOL)v { [self setBool:v forKey:kCalenorLogEnabled]; }

#pragma mark - R26 毛玻璃两档

- (NSInteger)glassTier {
    NSInteger v = [self integerForKey:kCalenorGlassTierKey default:0];
    return (v < 0 || v > 1) ? 0 : v; // 越界/脏值（含已废弃的第三档 2）回默认「最通透」
}
- (void)setGlassTier:(NSInteger)v {
    if (v < 0 || v > 1) v = 0;
    [self setInteger:v forKey:kCalenorGlassTierKey];
}

#pragma mark - FPS

- (BOOL)fpsEnabled { return [self boolForKey:kCalenorFpsEnabled default:NO]; }
- (void)setFpsEnabled:(BOOL)v { [self setBool:v forKey:kCalenorFpsEnabled]; }

- (CGFloat)fpsX { return [self floatForKey:kCalenorFpsX default:-1.0]; }
- (void)setFpsX:(CGFloat)v { [self setFloat:v forKey:kCalenorFpsX]; }
- (CGFloat)fpsY { return [self floatForKey:kCalenorFpsY default:-1.0]; }
- (void)setFpsY:(CGFloat)v { [self setFloat:v forKey:kCalenorFpsY]; }

- (CGFloat)fpsScale { return [self floatForKey:kCalenorFpsScale default:1.0]; }
- (void)setFpsScale:(CGFloat)v { [self setFloat:MAX(0.8, MIN(2.2, v)) forKey:kCalenorFpsScale]; }

- (CGFloat)fpsRefreshHz { return [self floatForKey:kCalenorFpsHz default:1.0]; }
- (void)setFpsRefreshHz:(CGFloat)v { [self setFloat:MAX(0.5, MIN(2.0, v)) forKey:kCalenorFpsHz]; }

#pragma mark - CPS

- (BOOL)cpsEnabled { return [self boolForKey:kCalenorCpsEnabled default:NO]; }
- (void)setCpsEnabled:(BOOL)v { [self setBool:v forKey:kCalenorCpsEnabled]; }

- (CGFloat)cpsX { return [self floatForKey:kCalenorCpsX default:-1.0]; }
- (void)setCpsX:(CGFloat)v { [self setFloat:v forKey:kCalenorCpsX]; }
- (CGFloat)cpsY { return [self floatForKey:kCalenorCpsY default:-1.0]; }
- (void)setCpsY:(CGFloat)v { [self setFloat:v forKey:kCalenorCpsY]; }

- (CGFloat)cpsScale { return [self floatForKey:kCalenorCpsScale default:1.0]; }
- (void)setCpsScale:(CGFloat)v { [self setFloat:MAX(0.7, MIN(2.2, v)) forKey:kCalenorCpsScale]; }

- (NSInteger)cpsColorMode { return [self integerForKey:kCalenorCpsColorMode default:0]; }
- (void)setCpsColorMode:(NSInteger)v { [self setInteger:v forKey:kCalenorCpsColorMode]; }

#pragma mark - 音乐窗

- (CGFloat)musicX { return [self floatForKey:kCalenorMusicX default:-1.0]; }
- (void)setMusicX:(CGFloat)v { [self setFloat:v forKey:kCalenorMusicX]; }
- (CGFloat)musicY { return [self floatForKey:kCalenorMusicY default:-1.0]; }
- (void)setMusicY:(CGFloat)v { [self setFloat:v forKey:kCalenorMusicY]; }

#pragma mark - 主面板 UI 偏好（v1.1.0）

- (BOOL)menuGlassOn { return [self boolForKey:kCalenorMenuGlassOn default:NO]; }
- (void)setMenuGlassOn:(BOOL)v { [self setBool:v forKey:kCalenorMenuGlassOn]; }

- (BOOL)menuSnowOn { return [self boolForKey:kCalenorMenuSnowOn default:YES]; } // v1.9.0 默认开（雪随面板起停）
- (void)setMenuSnowOn:(BOOL)v { [self setBool:v forKey:kCalenorMenuSnowOn]; }

- (CGFloat)menuXRatio { return [self floatForKey:kCalenorMenuXRatio default:-1.0]; }
- (void)setMenuXRatio:(CGFloat)v { [self setFloat:v forKey:kCalenorMenuXRatio]; }
- (CGFloat)menuYRatio { return [self floatForKey:kCalenorMenuYRatio default:-1.0]; }
- (void)setMenuYRatio:(CGFloat)v { [self setFloat:v forKey:kCalenorMenuYRatio]; }

- (CGFloat)menuWRatio { return [self floatForKey:kCalenorMenuWRatio default:-1.0]; }
- (void)setMenuWRatio:(CGFloat)v { [self setFloat:v forKey:kCalenorMenuWRatio]; }
- (CGFloat)menuHRatio { return [self floatForKey:kCalenorMenuHRatio default:-1.0]; }
- (void)setMenuHRatio:(CGFloat)v { [self setFloat:v forKey:kCalenorMenuHRatio]; }

#pragma mark - v1.2.0 全屏视觉美化

- (BOOL)fxSnowOn { return [self boolForKey:kCalenorFxSnowOn default:NO]; }
- (void)setFxSnowOn:(BOOL)v { [self setBool:v forKey:kCalenorFxSnowOn]; }

#pragma mark - 3D 歌词

- (CGFloat)worldLyricsScale { return [self floatForKey:kCalenorWorldLyricsScale default:0.24]; }
- (void)setWorldLyricsScale:(CGFloat)v { [self setFloat:v forKey:kCalenorWorldLyricsScale]; }

- (CGFloat)worldLyricsYaw { return [self floatForKey:kCalenorWorldLyricsYaw default:0.0]; }
- (void)setWorldLyricsYaw:(CGFloat)v { [self setFloat:v forKey:kCalenorWorldLyricsYaw]; }

- (NSInteger)worldLyricsColor { return [self integerForKey:kCalenorWorldLyricsColor default:0]; }
- (void)setWorldLyricsColor:(NSInteger)v { [self setInteger:v forKey:kCalenorWorldLyricsColor]; }
- (BOOL)worldLyricsGlow { return [self boolForKey:kCalenorWorldLyricsGlow default:NO]; }
- (void)setWorldLyricsGlow:(BOOL)v { [self setBool:v forKey:kCalenorWorldLyricsGlow]; }

- (CGFloat)worldLyricsEnter { return [self floatForKey:kCalenorWorldLyricsEnter default:0.42]; }
- (void)setWorldLyricsEnter:(CGFloat)v { [self setFloat:v forKey:kCalenorWorldLyricsEnter]; }

- (CGFloat)worldLyricsExit { return [self floatForKey:kCalenorWorldLyricsExit default:0.30]; }
- (void)setWorldLyricsExit:(CGFloat)v { [self setFloat:v forKey:kCalenorWorldLyricsExit]; }

- (CGFloat)worldLyricsBreath { return [self floatForKey:kCalenorWorldLyricsBreath default:3.6]; }
- (void)setWorldLyricsBreath:(CGFloat)v { [self setFloat:v forKey:kCalenorWorldLyricsBreath]; }

- (CGFloat)worldLyricsFadeNear { return [self floatForKey:kCalenorWorldLyricsFadeNear default:6.0]; }
- (void)setWorldLyricsFadeNear:(CGFloat)v { [self setFloat:v forKey:kCalenorWorldLyricsFadeNear]; }

- (CGFloat)worldLyricsFadeFar { return [self floatForKey:kCalenorWorldLyricsFadeFar default:14.0]; }
- (CGFloat)worldLyricsOffX { return [self floatForKey:kCalenorWorldLyricsOffX default:0.0]; }
- (void)setWorldLyricsOffX:(CGFloat)v { [self setFloat:v forKey:kCalenorWorldLyricsOffX]; }
- (CGFloat)worldLyricsOffY { return [self floatForKey:kCalenorWorldLyricsOffY default:0.0]; } // R109：默认正对准星（旧版默认 0.55 会偏上）
- (void)setWorldLyricsOffY:(CGFloat)v { [self setFloat:v forKey:kCalenorWorldLyricsOffY]; }
- (CGFloat)worldLyricsBaseDist { return [self floatForKey:kCalenorWorldLyricsBaseDist default:5.0]; }
- (void)setWorldLyricsBaseDist:(CGFloat)v { [self setFloat:v forKey:kCalenorWorldLyricsBaseDist]; }
- (CGFloat)worldLyricsBlockHeight { return [self floatForKey:kCalenorWorldLyricsBlockHeight default:0.60]; }
- (void)setWorldLyricsBlockHeight:(CGFloat)v { [self setFloat:v forKey:kCalenorWorldLyricsBlockHeight]; }
- (CGFloat)worldLyricsFollow { return [self floatForKey:kCalenorWorldLyricsFollow default:0.0]; }
- (void)setWorldLyricsFollow:(CGFloat)v { [self setFloat:v forKey:kCalenorWorldLyricsFollow]; }
- (BOOL)worldLyricsRandomSpawn { return [self boolForKey:kCalenorWorldLyricsRandomSpawn default:YES]; }
- (void)setWorldLyricsRandomSpawn:(BOOL)v { [self setBool:v forKey:kCalenorWorldLyricsRandomSpawn]; }
- (BOOL)worldLyricsCameraLocked { return [self boolForKey:kCalenorWorldLyricsCameraLocked default:NO]; }
- (void)setWorldLyricsCameraLocked:(BOOL)v { [self setBool:v forKey:kCalenorWorldLyricsCameraLocked]; }
- (CGFloat)worldLyricsRandomRange { return [self floatForKey:kCalenorWorldLyricsRandomRange default:0.78]; }
- (void)setWorldLyricsRandomRange:(CGFloat)v { [self setFloat:v forKey:kCalenorWorldLyricsRandomRange]; }
- (BOOL)worldLyricsBreathOn { return [self boolForKey:kCalenorWorldLyricsBreathOn default:YES]; }
- (void)setWorldLyricsBreathOn:(BOOL)v { [self setBool:v forKey:kCalenorWorldLyricsBreathOn]; }
- (void)setWorldLyricsFadeFar:(CGFloat)v { [self setFloat:v forKey:kCalenorWorldLyricsFadeFar]; }

- (void)resetLyricDisplayPreferences {
    [_store removeObjectsForKeys:@[@"lyr2_x", @"lyr2_y", @"lyr2_scale", @"lyr2_glow",
        kCalenorWorldLyricsOffX, kCalenorWorldLyricsOffY, kCalenorWorldLyricsBaseDist,
        kCalenorWorldLyricsScale, kCalenorWorldLyricsYaw, kCalenorWorldLyricsFollow,
        kCalenorWorldLyricsBlockHeight, kCalenorWorldLyricsRandomSpawn, kCalenorWorldLyricsRandomRange,
        kCalenorWorldLyricsCameraLocked,
        @"wl_cam_sens", kCalenorWorldLyricsColor, kCalenorWorldLyricsGlow,
        kCalenorWorldLyricsEnter, kCalenorWorldLyricsExit, kCalenorWorldLyricsBreath,
        kCalenorWorldLyricsBreathOn, kCalenorWorldLyricsFadeNear, kCalenorWorldLyricsFadeFar]];
    _configVersion++;
    [self saveNow];
}

- (BOOL)fxBlurOn { return [self boolForKey:kCalenorFxBlurOn default:YES]; } // r6：视觉美化默认开（用户要求）
- (void)setFxBlurOn:(BOOL)v { [self setBool:v forKey:kCalenorFxBlurOn]; }

- (NSString *)fxSnowHex {
    NSString *s = [self objectForKey:kCalenorFxSnowHex default:@"FFFFFF"];
    return ([s isKindOfClass:[NSString class]] && s.length > 0) ? s : @"FFFFFF"; // 脏值/空值回退白色
}
- (void)setFxSnowHex:(NSString *)v { [self setObject:(v.length ? v : @"FFFFFF") forKey:kCalenorFxSnowHex]; }

#pragma mark - v1.2.0 CPS 触屏校准热区（归一化矩形字符串）

- (CGRect)cpsLeftZone {
    NSString *s = [self objectForKey:kCalenorCpsLeftZone default:NSStringFromCGRect(CGRectZero)];
    return [s isKindOfClass:[NSString class]] ? CGRectFromString(s) : CGRectZero;
}
- (void)setCpsLeftZone:(CGRect)r { [self setObject:NSStringFromCGRect(r) forKey:kCalenorCpsLeftZone]; }

- (CGRect)cpsRightZone {
    NSString *s = [self objectForKey:kCalenorCpsRightZone default:NSStringFromCGRect(CGRectZero)];
    return [s isKindOfClass:[NSString class]] ? CGRectFromString(s) : CGRectZero;
}
- (void)setCpsRightZone:(CGRect)r { [self setObject:NSStringFromCGRect(r) forKey:kCalenorCpsRightZone]; }

- (NSInteger)menuLayoutVer { return [self integerForKey:kCalenorMenuLayoutVer default:0]; }
- (void)setMenuLayoutVer:(NSInteger)v { [self setInteger:v forKey:kCalenorMenuLayoutVer]; }

#pragma mark - 悬浮球位置（含旧键迁移）

- (CGPoint)ballPosition {
    if ([self boolForKey:kCalenorBallSaved default:NO]) {
        return CGPointMake([self floatForKey:kCalenorBallX default:0],
                           [self floatForKey:kCalenorBallY default:0]);
    }
    CGFloat x = [[NSUserDefaults standardUserDefaults] floatForKey:kLegacyFBX];
    CGFloat y = [[NSUserDefaults standardUserDefaults] floatForKey:kLegacyFBY];
    if (x != 0 || y != 0) return CGPointMake(x, y);
    return CGPointZero;
}
- (void)setBallPosition:(CGPoint)p {
    [self setBool:YES forKey:kCalenorBallSaved];
    [self setFloat:p.x forKey:kCalenorBallX];
    [self setFloat:p.y forKey:kCalenorBallY];
}

@end

#pragma mark - 日志

void CalenorLog(NSString *format, ...) {
    if (![CalenorConfig shared].logEnabled) return;
    va_list args;
    va_start(args, format);
    NSString *msg = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    NSLog(@"[CalenorMod] %@", msg);
}

BOOL CalenorLogEnabled(void) { return [CalenorConfig shared].logEnabled; }
