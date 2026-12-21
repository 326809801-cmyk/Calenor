// CalenorFog.m — R143 雾团/体积物实现（自绘 billboard，整窗触摸穿透，关闭即停）。
#import "CalenorFog.h"
#import "CalenorOverlay.h"
#import "CalenorConfig.h"
#import "CalenorGameCamera.h"
#import <QuartzCore/QuartzCore.h>
#include <math.h>
#include <string.h>

static NSString *const kFogOnKey = @"fog_on";
static NSString *const kFogColorKey = @"fog_color";
static NSString *const kFogOpacityKey = @"fog_opacity";
static NSString *const kFogQualityKey = @"fog_quality";

#pragma mark - 穿透窗

@interface CalenorFogWindow : UIWindow
@end
@implementation CalenorFogWindow
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        CalenorNeuterWindowGates(self);
    }
    return self;
}
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    (void)point; (void)event;
    return nil; // 整窗穿透：不拦任何游戏/面板触摸
}
@end

#pragma mark - 柔边团雾贴图（颜色缓存，纯渐变叠出不规则圆滚滚形状）

static NSCache *CalenorFogSpriteCache(void) {
    static NSCache *cache = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [[NSCache alloc] init]; cache.countLimit = 16; });
    return cache;
}

static UIImage *CalenorFogSprite(UIColor *color, NSInteger variant) {
    if (!color) color = UIColor.whiteColor;
    NSString *key = [NSString stringWithFormat:@"%@-%ld", color.description, (long)variant];
    UIImage *cached = [CalenorFogSpriteCache() objectForKey:key];
    if (cached) return cached;
    CGFloat r = 1, g = 1, b = 1, a = 1;
    if (![color getRed:&r green:&g blue:&b alpha:&a]) { r = g = b = 1; a = 1; }
    const CGFloat side = 256.0;
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.opaque = NO;
    fmt.scale = 1.0;
    UIGraphicsImageRenderer *ren = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(side, side) format:fmt];
    UIImage *img = [ren imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        CGContextRef c = ctx.CGContext;
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        CGFloat comps[12] = {
            r, g, b, 0.95f,
            r, g, b, 0.52f,
            r, g, b, 0.0f
        };
        CGFloat locs[3] = { 0.0f, 0.50f, 1.0f };
        CGGradientRef grad = CGGradientCreateWithColorComponents(cs, comps, locs, 3);
        // 每个变体用 3~4 个错位径向团叠成不规则云团；平铺后仍是柔边圆滚滚的团雾。
        static const CGFloat cx[3][4] = {
            { 0.46f, 0.60f, 0.52f, 0.38f },
            { 0.42f, 0.58f, 0.50f, 0.62f },
            { 0.50f, 0.44f, 0.58f, 0.50f }
        };
        static const CGFloat cy[3][4] = {
            { 0.50f, 0.46f, 0.58f, 0.54f },
            { 0.56f, 0.50f, 0.44f, 0.52f },
            { 0.48f, 0.52f, 0.54f, 0.60f }
        };
        static const CGFloat rr[3][4] = {
            { 0.36f, 0.34f, 0.32f, 0.26f },
            { 0.34f, 0.38f, 0.30f, 0.24f },
            { 0.32f, 0.34f, 0.36f, 0.28f }
        };
        NSInteger v = ((variant % 3) + 3) % 3;
        for (NSInteger i = 0; i < 4; i++) {
            CGPoint center = CGPointMake(cx[v][i] * side, cy[v][i] * side);
            CGFloat radius = rr[v][i] * side;
            CGContextSaveGState(c);
            CGContextTranslateCTM(c, center.x, center.y);
            CGContextScaleCTM(c, 1.0, 0.86); // 略扁，像贴地飘的雾
            CGContextDrawRadialGradient(c, grad, CGPointZero, 0.0, CGPointZero, radius,
                                        kCGGradientDrawsAfterEndLocation);
            CGContextRestoreGState(c);
        }
        CGGradientRelease(grad);
        CGColorSpaceRelease(cs);
    }];
    if (img) [CalenorFogSpriteCache() setObject:img forKey:key];
    return img;
}

#pragma mark - 雾团

@interface CalenorFogPuff : NSObject
@property (nonatomic, strong) CALayer *layer;
@property (nonatomic, assign) CGPoint pos;
@property (nonatomic, assign) CGVector vel;
@property (nonatomic, assign) CGFloat size;
@property (nonatomic, assign) CGFloat squash;
@property (nonatomic, assign) CGFloat alpha;
@property (nonatomic, assign) CGFloat phase;
@property (nonatomic, assign) CGFloat swayAmp;
@property (nonatomic, assign) CGFloat swaySpeed;
@property (nonatomic, assign) BOOL high;
@end
@implementation CalenorFogPuff
@end

@interface CalenorFogView : UIView
- (void)configureWithColorHex:(NSString *)hex opacity:(CGFloat)opacity quality:(NSInteger)quality;
- (void)startLink;
- (void)stopLink;
- (BOOL)linkActive;
- (void)setPausedForPerf:(BOOL)paused;
@end

@interface CalenorFogView ()
- (void)rebuildPuffs;
- (void)updateCameraFollow;
- (CGFloat)rnd;
- (void)tick:(CADisplayLink *)link;
@end

@implementation CalenorFogView {
    NSMutableArray<CalenorFogPuff *> *_puffs;
    CADisplayLink *_link;
    CFTimeInterval _lastT;
    NSInteger _camTick;
    BOOL _hasCam;
    float _lastCam[3];
    BOOL _perfPaused;
    NSString *_colorHex;
    CGFloat _opacity;
    NSInteger _quality;
    CGSize _laidSize;
    uint32_t _seed;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.backgroundColor = UIColor.clearColor;
        self.userInteractionEnabled = NO;
        self.opaque = NO;
        _puffs = [NSMutableArray array];
        _colorHex = @"FFFFFF";
        _opacity = 0.45;
        _quality = 1;
        _seed = 0x9E3779B9u;
        self.layer.allowsGroupOpacity = YES;
    }
    return self;
}

- (void)dealloc {
    [_link invalidate];
    _link = nil;
}

- (CGFloat)rnd {
    _seed = _seed * 1664525u + 1013904223u;
    return (CGFloat)((_seed >> 8) & 0xFFFF) / 65535.0f;
}

- (void)configureWithColorHex:(NSString *)hex opacity:(CGFloat)opacity quality:(NSInteger)quality {
    _colorHex = (hex.length == 6) ? hex : @"FFFFFF";
    _opacity = MIN(MAX(opacity, 0.08), 0.95);
    _quality = MAX(0, MIN(2, quality));
    [self rebuildPuffs];
}

- (void)rebuildPuffs {
    for (CalenorFogPuff *p in _puffs) { [p.layer removeFromSuperlayer]; }
    [_puffs removeAllObjects];
    CGSize sz = self.bounds.size;
    if (sz.width < 10.0 || sz.height < 10.0) return;
    _laidSize = sz;
    UIColor *color = CalenorColorFromHex(_colorHex);
    NSInteger count = 8 + 4 * _quality; // 低 8 / 中 12 / 高 16
    NSInteger highCount = MAX(1, count / 5); // 少量高空雾（4~6 格高度观感：画面上部小团、更淡）
    CGFloat base = MIN(sz.width, sz.height);
    for (NSInteger i = 0; i < count; i++) {
        CalenorFogPuff *p = [CalenorFogPuff new];
        BOOL high = (i < highCount);
        p.high = high;
        p.size = high ? (base * (0.26 + [self rnd] * 0.18)) : (base * (0.54 + [self rnd] * 0.44));
        p.squash = high ? (0.74 + [self rnd] * 0.16) : (0.52 + [self rnd] * 0.30);
        p.alpha = _opacity * (high ? 0.46 : 1.0) * (0.72 + [self rnd] * 0.38);
        CGFloat dir = [self rnd] < 0.5 ? -1.0 : 1.0;
        p.vel = CGVectorMake(dir * (high ? (4.0 + [self rnd] * 6.0) : (9.0 + [self rnd] * 15.0)),
                             ([self rnd] - 0.5) * 3.0);
        p.phase = [self rnd] * 6.2831853f;
        p.swayAmp = 1.5 + [self rnd] * 4.0;
        p.swaySpeed = 0.35 + [self rnd] * 0.55;
        p.pos = CGPointMake(-0.08 * sz.width + [self rnd] * 1.16 * sz.width,
                            high ? (0.10 * sz.height + [self rnd] * 0.30 * sz.height)
                                 : (0.46 * sz.height + [self rnd] * 0.62 * sz.height));
        CALayer *layer = [CALayer layer];
        layer.bounds = CGRectMake(0, 0, p.size, p.size);
        layer.contents = (__bridge id)CalenorFogSprite(color, i % 3).CGImage;
        layer.contentsGravity = kCAGravityResizeAspect;
        layer.opacity = (float)p.alpha; // R153：建团即给初始透明度，不等第一帧 tick 也可见
        layer.position = p.pos;
        layer.affineTransform = CGAffineTransformMakeScale(1.0, p.squash);
        layer.allowsGroupOpacity = YES;
        [self.layer addSublayer:layer];
        p.layer = layer;
        [_puffs addObject:p];
    }
    _camTick = 0;
    _hasCam = NO;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGSize sz = self.bounds.size;
    if (sz.width < 10.0 || sz.height < 10.0) return;
    if (fabs(sz.width - _laidSize.width) > 2.0 || fabs(sz.height - _laidSize.height) > 2.0) {
        [self rebuildPuffs];
    }
}

- (void)startLink {
    if (_link) return;
    _lastT = 0;
    _link = [CADisplayLink displayLinkWithTarget:self selector:@selector(tick:)];
    if (@available(iOS 15.0, *)) {
        _link.preferredFrameRateRange = CAFrameRateRangeMake(12.0, 24.0, 18.0);
    } else {
        _link.preferredFramesPerSecond = 18;
    }
    [_link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}

- (void)stopLink {
    [_link invalidate];
    _link = nil;
    _lastT = 0;
}

- (BOOL)linkActive { return _link != nil; }

- (void)setPausedForPerf:(BOOL)paused {
    if (_perfPaused == paused) return;
    _perfPaused = paused;
    self.hidden = paused;
    if (!paused) _lastT = 0;
}

- (void)updateCameraFollow {
    _camTick++;
    if ((_camTick % 8) != 0) return;
    CalenorWLCamera cam;
    CalenorGameCameraFrame fr;
    memset(&cam, 0, sizeof(cam));
    memset(&fr, 0, sizeof(fr));
    if (CalenorGameCameraCopyFrame(&cam, &fr) != CalenorGameCameraReady) { _hasCam = NO; return; }
    if (_hasCam) {
        float dx = fr.origin[0] - _lastCam[0];
        float dz = fr.origin[2] - _lastCam[2];
        float d = sqrtf(dx * dx + dz * dz);
        if (d > 0.02f && d < 16.0f) {
            CGFloat sx = -(CGFloat)dx * 16.0;
            CGFloat sy = -(CGFloat)dz * 2.0;
            sx = MIN(MAX(sx, -140.0), 140.0);
            sy = MIN(MAX(sy, -24.0), 24.0);
            CGSize sz = self.bounds.size;
            for (CalenorFogPuff *p in _puffs) {
                CGPoint pos = p.pos;
                pos.x += sx;
                pos.y += sy;
                CGFloat half = p.size * 0.5;
                if (pos.x + half < 0.0) pos.x = sz.width + half * 0.7;
                else if (pos.x - half > sz.width) pos.x = -half * 0.7;
                if (pos.y + half * 0.5 < 0.0) pos.y = sz.height * 0.90;
                else if (pos.y - half * 0.5 > sz.height) pos.y = sz.height * 0.54;
                p.pos = pos;
            }
        }
    }
    memcpy(_lastCam, fr.origin, sizeof(_lastCam));
    _hasCam = YES;
}

- (void)tick:(CADisplayLink *)link {
    if ([CalenorConfig shared].perfMode) {
        [self setPausedForPerf:YES];
        _lastT = 0;
        return;
    }
    if (_perfPaused) { [self setPausedForPerf:NO]; }
    CFTimeInterval now = link.timestamp;
    if (_lastT <= 0.0) _lastT = now;
    CGFloat dt = (CGFloat)(now - _lastT);
    if (dt < 0.0) dt = 0.0;
    if (dt > 0.12) dt = 0.12;
    _lastT = now;
    [self updateCameraFollow];
    CGSize sz = self.bounds.size;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    for (CalenorFogPuff *p in _puffs) {
        CGPoint pos = p.pos;
        pos.x += p.vel.dx * dt;
        pos.y += (p.vel.dy + sinf((float)(now * p.swaySpeed + p.phase)) * p.swayAmp) * dt;
        CGFloat half = p.size * 0.5;
        if (pos.x - half > sz.width + half * 0.5) pos.x = -half * 0.8;
        else if (pos.x + half < -half * 0.5) pos.x = sz.width + half * 0.8;
        if (pos.y - half * 0.4 > sz.height + half * 0.5) pos.y = p.high ? 0.10 * sz.height : 0.46 * sz.height;
        else if (pos.y + half * 0.4 < -half * 0.5) pos.y = p.high ? 0.38 * sz.height : 1.02 * sz.height;
        p.pos = pos;
        p.layer.position = pos;
        CGFloat flick = 0.80 + 0.20 * sinf((float)(now * 0.55 + p.phase * 1.7));
        p.layer.opacity = (float)(p.alpha * flick);
    }
    [CATransaction commit];
}

@end

#pragma mark - 中心管理

@interface CalenorFogCenter ()
- (void)restoreFromConfigIfNeeded;
- (void)ensureWindowAndView;
- (void)applyCurrentAppearance;
@end

@interface CalenorFogView ()
- (NSString *)debugSummary;
@end
@implementation CalenorFogView (DebugSummary)
- (NSString *)debugSummary {
    return [NSString stringWithFormat:@"view[%dx%d 团=%lu 链接=%d 隐藏=%d alpha=%.2f]", (int)self.bounds.size.width, (int)self.bounds.size.height, (unsigned long)_puffs.count, _link ? 1 : 0, self.hidden ? 1 : 0, self.alpha];
}
@end

@implementation CalenorFogCenter {
    CalenorFogWindow *_window;
    CalenorFogView *_view;
    BOOL _restored;
    NSInteger _retryCount;
}

+ (void)load {
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidFinishLaunchingNotification
                                                      object:nil queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(__unused NSNotification *n) {
        [[CalenorFogCenter shared] restoreFromConfigIfNeeded];
    }];
    if (@available(iOS 13.0, *)) {
        [[NSNotificationCenter defaultCenter] addObserverForName:UISceneDidActivateNotification
                                                          object:nil queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(__unused NSNotification *n) {
            [[CalenorFogCenter shared] restoreFromConfigIfNeeded];
        }];
    }
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidReceiveMemoryWarningNotification
                                                      object:nil queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(__unused NSNotification *n) {
        [CalenorFogSpriteCache() removeAllObjects];
    }];
}

+ (instancetype)shared {
    static CalenorFogCenter *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ inst = [[CalenorFogCenter alloc] init]; });
    return inst;
}

- (void)restoreFromConfigIfNeeded {
    if (_restored) return;
    UIWindowScene *scene = CalenorActiveWindowScene();
    if (!scene) {
        if (_retryCount < 15) {
            _retryCount++;
            __weak typeof(self) weakSelf = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ [weakSelf restoreFromConfigIfNeeded]; });
        }
        return;
    }
    _restored = YES;
    if ([[CalenorConfig shared] boolForKey:kFogOnKey default:NO]) {
        [self setEnabled:YES];
    }
}

- (BOOL)isEnabled {
    return [[CalenorConfig shared] boolForKey:kFogOnKey default:NO];
}

- (void)ensureWindowAndView {
    if (!_window) {
        CGRect b = CalenorScreenBounds(nil);
        if (b.size.width < 2.0 || b.size.height < 2.0) b = UIScreen.mainScreen.bounds;
        _window = [[CalenorFogWindow alloc] initWithFrame:b];
        _window.windowLevel = UIWindowLevelAlert + 86.0; // 游戏之上、飘雪(2040)之下、面板之下
        _window.backgroundColor = UIColor.clearColor;
        UIViewController *vc = [UIViewController new];
        vc.view.backgroundColor = UIColor.clearColor;
        vc.view.userInteractionEnabled = NO;
        _window.rootViewController = vc;
        if (@available(iOS 13.0, *)) {
            UIWindowScene *scene = CalenorActiveWindowScene();
            if (scene) _window.windowScene = scene;
        }
    }
    if (@available(iOS 13.0, *)) {
        if (_window.windowScene == nil) {
            UIWindowScene *scene = CalenorActiveWindowScene();
            if (scene) _window.windowScene = scene;
        }
    }
    if (!_view) {
        CGRect vb = _window.rootViewController.view.bounds;
        if (vb.size.width < 2.0 || vb.size.height < 2.0) vb = _window.bounds;
        _view = [[CalenorFogView alloc] initWithFrame:vb];
        _view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [_window.rootViewController.view addSubview:_view];
    }
    if (_window.bounds.size.width < 2.0 || _window.bounds.size.height < 2.0) {
        _window.frame = CalenorScreenBounds(nil);
    }
    if (_window.rootViewController.view.bounds.size.width > 2.0) {
        _view.frame = _window.rootViewController.view.bounds;
    }
}

- (void)applyCurrentAppearance {
    if (!_view) return;
    CalenorConfig *cfg = [CalenorConfig shared];
    NSString *hex = [cfg objectForKey:kFogColorKey default:@"FFFFFF"];
    if (![hex isKindOfClass:NSString.class] || hex.length != 6) hex = @"FFFFFF";
    CGFloat op = [cfg floatForKey:kFogOpacityKey default:0.45];
    op = MIN(MAX(op, 0.10), 0.90);
    NSInteger q = [cfg integerForKey:kFogQualityKey default:1];
    [_view configureWithColorHex:hex opacity:op quality:q];
}

- (void)setEnabled:(BOOL)on {
    CalenorConfig *cfg = [CalenorConfig shared];
    [cfg setBool:on forKey:kFogOnKey];
    [cfg saveNow];
    if (on) {
        [self ensureWindowAndView];
        [_window.rootViewController.view setNeedsLayout];
        [_window.rootViewController.view layoutIfNeeded];
        if (_window.rootViewController.view.bounds.size.width > 2.0) _view.frame = _window.rootViewController.view.bounds;
        [self applyCurrentAppearance];
        if (cfg.perfMode) {
            [_view setPausedForPerf:YES];
            _window.hidden = YES;
            [_view stopLink];
            return;
        }
        _window.hidden = NO;
        _view.hidden = NO;
        _view.alpha = 1.0;
        [_view setNeedsLayout];
        [_view layoutIfNeeded];
        [self applyCurrentAppearance];
        [_view startLink];
    } else {
        [_view stopLink];
        CalenorFogView *v = _view;
        CalenorFogWindow *w = _window;
        [UIView animateWithDuration:0.18 delay:0 options:UIViewAnimationOptionCurveEaseIn animations:^{
            v.alpha = 0.0;
        } completion:^(__unused BOOL finished) {
            if (![[CalenorConfig shared] boolForKey:kFogOnKey default:NO]) {
                w.hidden = YES;
                v.alpha = 1.0;
            }
        }];
    }
}

- (void)reloadAppearance {
    [self applyCurrentAppearance];
}

- (void)applyPerfMode {
    CalenorConfig *cfg = [CalenorConfig shared];
    if (cfg.perfMode) {
        [_view setPausedForPerf:YES];
        [_view stopLink];
        _window.hidden = YES;
    } else if ([self isEnabled]) {
        [self ensureWindowAndView];
        [self applyCurrentAppearance];
        _view.hidden = NO;
        _window.hidden = NO;
        [_view setPausedForPerf:NO];
        [_view startLink];
    }
}

- (BOOL)linkActive {
    return [_view linkActive];
}

- (NSString *)statusReport {
    NSString *viewInfo = _view ? [_view debugSummary] : @"(无视图)";
    return [NSString stringWithFormat:@"雾团[开启=%d 窗口=%@ 隐藏=%d 性能模式=%d %@]",
            [self isEnabled] ? 1 : 0, _window ? @"有" : @"无", (_window.hidden || !_window) ? 1 : 0,
            [CalenorConfig shared].perfMode ? 1 : 0, viewInfo];
}

@end
