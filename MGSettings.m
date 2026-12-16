#import "MGSettings.h"
#import <math.h>

// R20 聚焦范围：清晰区半径单位为“半屏高=0.5”，上限放宽到近整屏；边缘过渡默认硬一档。
static const double MGFocusRadiusMin = 0.01;
static const double MGFocusRadiusMax = 0.60;
static const double MGFocusRadiusDefault = 0.15; // P0：默认清晰区收小到 0.15，避免吃掉方向拖影
static const double MGFocusFeatherMin = 0.01;
static const double MGFocusFeatherMax = 0.30;
static const double MGFocusFeatherDefault = 0.06;
static const double MGFocusIntensityMin = 0.0;
static const double MGFocusIntensityMax = 1.0;
static const double MGFocusIntensityDefault = 0.35;

static double MGSanitizeFocusDouble(double value, double lo, double hi, double fallback) {
    if (!isfinite(value)) return fallback;
    if (value < lo) return lo;
    if (value > hi) return hi;
    return value;
}

static NSString *const MGDefaultsKeyMasterEnabled = @"motionglass.masterEnabled";
static NSString *const MGDefaultsKeyIntensity = @"motionglass.intensity";
static NSString *const MGDefaultsKeyFocusEnabled = @"motionglass.focus";
static NSString *const MGDefaultsKeyFocusRadius = @"motionglass.focus_radius";
static NSString *const MGDefaultsKeyFocusFeather = @"motionglass.focus_feather";
static NSString *const MGDefaultsKeyFocusIntensity = @"motionglass.focus_intensity";
static NSString *const MGDefaultsKeySensitivity = @"motionglass.sensitivity";
static NSString *const MGDefaultsKeyPermanentlyDisabled = @"motionglass.permanentlyDisabled";
static NSString *const MGDefaultsKeyInitialVisualTestCompleted = @"motionglass.initialVisualTestCompleted";
static NSString *const MGDefaultsKeyBallPositionX = @"motionglass.ballPositionX";
static NSString *const MGDefaultsKeyBallPositionY = @"motionglass.ballPositionY";

@implementation MGSettings {
    NSUserDefaults *_defaults;
    BOOL _masterEnabled;
    double _intensity;
    BOOL _focusEnabled;
    double _focusRadius;
    double _focusFeather;
    double _focusIntensity;
    double _sensitivity;
    BOOL _permanentlyDisabled;
    BOOL _initialVisualTestCompleted;
    CGPoint _ballPositionRatio;
}

+ (instancetype)sharedSettings {
    static MGSettings *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[MGSettings alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _defaults = [NSUserDefaults standardUserDefaults];
        [_defaults registerDefaults:@{
            MGDefaultsKeyMasterEnabled: @NO,
            MGDefaultsKeyIntensity: @0.5,
            MGDefaultsKeyFocusEnabled: @NO,
            MGDefaultsKeyFocusRadius: @(MGFocusRadiusDefault),
            MGDefaultsKeyFocusFeather: @(MGFocusFeatherDefault),
            MGDefaultsKeyFocusIntensity: @(MGFocusIntensityDefault),
            MGDefaultsKeySensitivity: @0.5,
            MGDefaultsKeyPermanentlyDisabled: @NO,
            MGDefaultsKeyInitialVisualTestCompleted: @NO,
            MGDefaultsKeyBallPositionX: @0.94,
            MGDefaultsKeyBallPositionY: @0.45
        }];
        _masterEnabled = [_defaults boolForKey:MGDefaultsKeyMasterEnabled];
        _intensity = MGSanitizeFocusDouble([_defaults doubleForKey:MGDefaultsKeyIntensity], 0.0, 1.0, 0.5);
        _focusEnabled = [_defaults boolForKey:MGDefaultsKeyFocusEnabled];
        _focusRadius = MGSanitizeFocusDouble([_defaults doubleForKey:MGDefaultsKeyFocusRadius],
                                              MGFocusRadiusMin, MGFocusRadiusMax, MGFocusRadiusDefault);
        _focusFeather = MGSanitizeFocusDouble([_defaults doubleForKey:MGDefaultsKeyFocusFeather],
                                              MGFocusFeatherMin, MGFocusFeatherMax, MGFocusFeatherDefault);
        _focusIntensity = MGSanitizeFocusDouble([_defaults doubleForKey:MGDefaultsKeyFocusIntensity],
                                                MGFocusIntensityMin, MGFocusIntensityMax, MGFocusIntensityDefault);
        _sensitivity = MGSanitizeFocusDouble([_defaults doubleForKey:MGDefaultsKeySensitivity], 0.0, 1.0, 0.5);
        _permanentlyDisabled = NO; // -43 R17：不接受旧悬浮球永久禁用态；Calenor 设置是唯一开关入口
        _initialVisualTestCompleted = YES; // -43 R17：并入后不跑初始视觉测试，避免未开启时自动 GPU pass
        CGPoint loadedRatio = CGPointMake(0.94, 0.45);
        _ballPositionRatio = CGPointMake(MIN(MAX(loadedRatio.x, 0.0), 1.0),
                                         MIN(MAX(loadedRatio.y, 0.0), 1.0));
    }
    return self;
}

- (BOOL)masterEnabled {
    return _masterEnabled;
}

- (void)setMasterEnabled:(BOOL)masterEnabled {
    _masterEnabled = masterEnabled;
    [_defaults setBool:masterEnabled forKey:MGDefaultsKeyMasterEnabled];
    [_defaults synchronize];
}

- (double)intensity {
    return _intensity;
}

- (void)setIntensity:(double)intensity {
    _intensity = MGSanitizeFocusDouble(intensity, 0.0, 1.0, 0.5);
    [_defaults setDouble:_intensity forKey:MGDefaultsKeyIntensity];
}

- (BOOL)focusEnabled { return _focusEnabled; }
- (void)setFocusEnabled:(BOOL)value {
    _focusEnabled = value;
    [_defaults setBool:value forKey:MGDefaultsKeyFocusEnabled];
}
- (double)focusRadius { return _focusRadius; }
- (void)setFocusRadius:(double)value {
    _focusRadius = MGSanitizeFocusDouble(value, MGFocusRadiusMin, MGFocusRadiusMax, MGFocusRadiusDefault);
    [_defaults setDouble:_focusRadius forKey:MGDefaultsKeyFocusRadius];
}
- (double)focusFeather { return _focusFeather; }
- (void)setFocusFeather:(double)value {
    _focusFeather = MGSanitizeFocusDouble(value, MGFocusFeatherMin, MGFocusFeatherMax, MGFocusFeatherDefault);
    [_defaults setDouble:_focusFeather forKey:MGDefaultsKeyFocusFeather];
}
- (double)focusIntensity { return _focusIntensity; }
- (void)setFocusIntensity:(double)value {
    _focusIntensity = MGSanitizeFocusDouble(value, MGFocusIntensityMin, MGFocusIntensityMax, MGFocusIntensityDefault);
    [_defaults setDouble:_focusIntensity forKey:MGDefaultsKeyFocusIntensity];
}

- (double)sensitivity {
    return _sensitivity;
}

- (void)setSensitivity:(double)sensitivity {
    _sensitivity = MGSanitizeFocusDouble(sensitivity, 0.0, 1.0, 0.5);
    [_defaults setDouble:_sensitivity forKey:MGDefaultsKeySensitivity];
}

- (BOOL)permanentlyDisabled {
    return _permanentlyDisabled;
}

- (void)setPermanentlyDisabled:(BOOL)permanentlyDisabled {
    _permanentlyDisabled = permanentlyDisabled;
    [_defaults setBool:permanentlyDisabled forKey:MGDefaultsKeyPermanentlyDisabled];
    [_defaults synchronize];
}

- (BOOL)initialVisualTestCompleted {
    return _initialVisualTestCompleted;
}

- (void)setInitialVisualTestCompleted:(BOOL)initialVisualTestCompleted {
    _initialVisualTestCompleted = initialVisualTestCompleted;
    [_defaults setBool:initialVisualTestCompleted forKey:MGDefaultsKeyInitialVisualTestCompleted];
}

- (CGPoint)ballPositionRatio {
    return _ballPositionRatio;
}

- (void)setBallPositionRatio:(CGPoint)ballPositionRatio {
    _ballPositionRatio = CGPointMake(MIN(MAX(ballPositionRatio.x, 0.0), 1.0),
                                     MIN(MAX(ballPositionRatio.y, 0.0), 1.0));
    [_defaults setDouble:_ballPositionRatio.x forKey:MGDefaultsKeyBallPositionX];
    [_defaults setDouble:_ballPositionRatio.y forKey:MGDefaultsKeyBallPositionY];
}

@end