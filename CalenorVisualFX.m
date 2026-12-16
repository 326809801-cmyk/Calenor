// CalenorVisualFX.m — 实现 CalenorOverlay.h 已声明但未实现的 v1.2.0 全屏视觉美化中心。
// 两个全屏 window 均为整窗穿透（hitTest 返 nil）、只 setHidden、绝不 makeKey；
// 关闭即 invalidate 渲染循环并销毁 window，不残留透明拦截层或后台循环。
#import "CalenorOverlay.h"
#import "CalenorPerfLog.h" // r6v2：分段性能上报
#import "CalenorConfig.h"

#pragma mark - 颜色解析（CalenorOverlay.h 已声明）

UIColor *CalenorColorFromHex(NSString *hex) {
    if (![hex isKindOfClass:[NSString class]]) return UIColor.whiteColor;
    NSString *s = [hex stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([s hasPrefix:@"#"]) s = [s substringFromIndex:1];
    if (s.length != 6) return UIColor.whiteColor;
    unsigned int v = 0;
    if (![[NSScanner scannerWithString:s] scanHexInt:&v]) return UIColor.whiteColor;
    return [UIColor colorWithRed:((v >> 16) & 0xFF) / 255.0
                           green:((v >> 8) & 0xFF) / 255.0
                            blue:(v & 0xFF) / 255.0 alpha:1.0];
}

#pragma mark - 整窗穿透 Window

@interface CalenorPassThroughWindow : UIWindow
@end
@implementation CalenorPassThroughWindow
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) CalenorNeuterWindowGates(self); // v1.9.2.1：清系统穿越手势
    return self;
}
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
#pragma unused(point, event)
    return nil; // 任何触摸都不命中，全部穿透给下层（游戏/面板）
}
@end

#pragma mark - 柔光粒子：单颗粒

@interface CalenorSoftParticle : NSObject
@property (nonatomic, strong) CALayer *layer;
@property (nonatomic, assign) CGFloat baseX;
@property (nonatomic, assign) CGFloat y;
@property (nonatomic, assign) CGFloat speed;   // pt/s（已含景深）
@property (nonatomic, assign) CGFloat amp;     // 左右摆动幅度
@property (nonatomic, assign) CGFloat freq;    // 摆动频率
@property (nonatomic, assign) CGFloat phase;   // 摆动相位
@property (nonatomic, assign) CGFloat z;       // 景深 0.3~1.0
@property (nonatomic, assign) CGFloat drift;   // v1.9.1 风向横漂 pt/s
@property (nonatomic, assign) NSInteger tier;  // v1.9.1 景深档 0远1中2近
@end
@implementation CalenorSoftParticle
@end

#pragma mark - 柔光飘雪视图（CADisplayLink 30fps 驱动，关闭即停）

// r7：雪片贴图进程级缓存（颜色 × 发光 × 景深 → 64×64 渐变图）。
// 旧实现每次面板开/关、每次换色都重渲染 3 张渐变图（UIGraphicsImageRenderer + CGGradient），
// 快速开关面板时形成周期性 CPU 尖峰与内存抖动；参数固定后贴图完全一致，缓存命中零重绘。
static NSCache *CalenorSnowSpriteCache(void) {
    static NSCache *cache = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cache = [[NSCache alloc] init];
        cache.countLimit = 24; // 3 档 × 最多 8 种颜色组合
    });
    return cache;
}

@interface CalenorSoftSnowView : UIView
- (instancetype)initWithFrame:(CGRect)frame
                        color:(UIColor *)color
                        count:(NSInteger)count
                   directionUp:(BOOL)up
                       sizeMul:(CGFloat)sizeMul   // fx_snow_size 0.5~1.5
                      speedMul:(CGFloat)speedMul  // fx_snow_speed 0.5~1.6
                       glowMul:(CGFloat)glowMul;  // fx_snow_glow 0.4~1.6
- (void)start;
- (void)stop;
- (void)updateColor:(UIColor *)color;
- (BOOL)linkActive;
@end

@implementation CalenorSoftSnowView {
    NSMutableArray<CalenorSoftParticle *> *_particles;
    __strong CalenorSoftParticle **_particleRefs;
    NSUInteger _particleCount;
    CADisplayLink *_link;
    CGImageRef _sprites[3]; // v1.9.1 0远1中2近 三档柔雪贴图
    UIColor *_color;
    BOOL _up;
    CGFloat _sizeMul;
    CGFloat _speedMul;
    CGFloat _glowMul;
    CFTimeInterval _lastT;
}

+ (CGImageRef)makeSpriteWithColor:(UIColor *)color glowMul:(CGFloat)glowMul tier:(NSInteger)tier {
    // r7：先查缓存——同一颜色/发光/景深组合只渲染一次。
    CGFloat cr = 0, cg = 0, cb = 0, ca = 0;
    [color getRed:&cr green:&cg blue:&cb alpha:&ca];
    NSString *cacheKey = [NSString stringWithFormat:@"%.3f-%.3f-%.3f-%.3f-%.2f-%ld",
                          cr, cg, cb, ca, glowMul, (long)tier];
    UIImage *cached = [CalenorSnowSpriteCache() objectForKey:cacheKey];
    if (cached.CGImage) return CGImageRetain(cached.CGImage);
    // R32 P1-3：轻量 alpha 渐变雪片，64×64 单张贴图、进程级 NSCache 命中零重绘，单发射器粒子复用，
    // 不引入大图/逐帧重绘。造型 = 外层柔晕 + 六辐细雪芒 + 三段柔核；辐条只在缓存栅格化阶段画一次。
    // tier 0远(核小/淡/糊) 1中 2近(核略大/略清晰)。
    const CGFloat S = 64.0;
    CGFloat coreA = (tier == 0) ? 0.42 : (tier == 1) ? 0.54 : 0.64;
    CGFloat coreR = (tier == 0) ? 0.15 : (tier == 1) ? 0.19 : 0.23;
    CGFloat spokeLen = (tier == 0) ? 0.26 : (tier == 1) ? 0.29 : 0.32;
    CGFloat spokeA = MIN(coreA * 0.55, 0.40);
    CGFloat glowA = MIN(0.16 * glowMul, 0.40);
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(S, S)];
    UIImage *img = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        CGContextRef c = ctx.CGContext;
        CGPoint center = CGPointMake(S / 2.0, S / 2.0);
        CGFloat r = 0, g = 0, b = 0, a = 0;
        [color getRed:&r green:&g blue:&b alpha:&a];
        CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
        // 外层柔晕：大范围羽化、低透明度
        NSArray *outerColors = @[
            (__bridge id)[UIColor colorWithRed:r green:g blue:b alpha:glowA].CGColor,
            (__bridge id)[UIColor colorWithRed:r green:g blue:b alpha:0.0].CGColor];
        CGGradientRef outer = CGGradientCreateWithColors(space, (__bridge CFArrayRef)outerColors, NULL);
        CGContextDrawRadialGradient(c, outer, center, S * 0.10, center, S * 0.5, 0);
        CGGradientRelease(outer);
        // 六辐细雪芒：六条 60° 辐线，圆头细描边，低 alpha，缓存期一次性栅格化（方向表预计算，免三角运算）
        static const CGFloat spokes[6][2] = {
            {1.0, 0.0}, {0.5, 0.8660254}, {-0.5, 0.8660254},
            {-1.0, 0.0}, {-0.5, -0.8660254}, {0.5, -0.8660254}
        };
        CGContextSaveGState(c);
        CGContextSetStrokeColorWithColor(c, [UIColor colorWithRed:r green:g blue:b alpha:spokeA].CGColor);
        CGContextSetLineWidth(c, 1.2);
        CGContextSetLineCap(c, kCGLineCapRound);
        CGFloat L = S * spokeLen;
        for (NSInteger i = 0; i < 6; i++) {
            CGPoint p = CGPointMake(center.x + L * spokes[i][0], center.y + L * spokes[i][1]);
            CGContextMoveToPoint(c, center.x, center.y);
            CGContextAddLineToPoint(c, p.x, p.y);
        }
        CGContextStrokePath(c);
        CGContextRestoreGState(c);
        // 内层柔核：三段渐变（中心略亮→中段→透明），无硬边
        NSArray *innerColors = @[
            (__bridge id)[UIColor colorWithRed:r green:g blue:b alpha:coreA].CGColor,
            (__bridge id)[UIColor colorWithRed:r green:g blue:b alpha:coreA * 0.35].CGColor,
            (__bridge id)[UIColor colorWithRed:r green:g blue:b alpha:0.0].CGColor];
        CGGradientRef inner = CGGradientCreateWithColors(space, (__bridge CFArrayRef)innerColors, NULL);
        CGContextDrawRadialGradient(c, inner, center, 0.0, center, S * coreR * 2.0, 0);
        CGGradientRelease(inner);
        CGColorSpaceRelease(space);
    }];
    [CalenorSnowSpriteCache() setObject:img forKey:cacheKey];
    return CGImageRetain(img.CGImage);
}

- (instancetype)initWithFrame:(CGRect)frame
                        color:(UIColor *)color
                        count:(NSInteger)count
                   directionUp:(BOOL)up
                       sizeMul:(CGFloat)sizeMul
                      speedMul:(CGFloat)speedMul
                       glowMul:(CGFloat)glowMul {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.userInteractionEnabled = NO;
    self.backgroundColor = [UIColor clearColor];
    _color = color;
    _up = up;
    _sizeMul = sizeMul;
    _speedMul = speedMul;
    _glowMul = glowMul;
    _particles = [NSMutableArray array];
    if (count < 6) count = 6;
    if (count > 80) count = 80;
    for (NSInteger t = 0; t < 3; t++) _sprites[t] = [CalenorSoftSnowView makeSpriteWithColor:color glowMul:glowMul tier:t];
    for (NSInteger i = 0; i < count; i++) {
        [_particles addObject:[self makeParticleRandomY:YES]];
    }
    _particleCount = _particles.count;
    _particleRefs = (__strong CalenorSoftParticle **)calloc(_particleCount, sizeof(CalenorSoftParticle *));
    for (NSUInteger i = 0; i < _particleCount; i++) _particleRefs[i] = _particles[i];
    return self;
}

- (CalenorSoftParticle *)makeParticleRandomY:(BOOL)randomY {
    CGFloat w = self.bounds.size.width, h = self.bounds.size.height;
    CalenorSoftParticle *p = [[CalenorSoftParticle alloc] init];
    p.z = 0.3 + ((CGFloat)arc4random_uniform(700) / 1000.0); // 0.3~1.0 景深
    NSInteger tier = (p.z < 0.50) ? 0 : (p.z < 0.75) ? 1 : 2;
    p.tier = tier;
    p.baseX = (CGFloat)arc4random_uniform((uint32_t)MAX(w, 1));
    p.y = randomY ? (CGFloat)arc4random_uniform((uint32_t)MAX(h, 1))
                  : (_up ? h + 20.0 : -20.0);
    // v1.9.1：分层提速（近 60~90 / 中 35~55 / 远 18~30 pt/s，整体比旧版快）
    CGFloat rnd = (CGFloat)arc4random_uniform(100) / 100.0;
    CGFloat baseSpeed = (tier == 0) ? (18.0 + 12.0 * rnd) : (tier == 1) ? (35.0 + 20.0 * rnd) : (60.0 + 30.0 * rnd);
    p.speed = baseSpeed * _speedMul;
    p.amp = 4.0 + 10.0 * p.z;
    p.freq = 0.20 + 0.6 * p.z;
    p.phase = ((CGFloat)arc4random_uniform(628) / 100.0);
    p.drift = ((CGFloat)arc4random_uniform(120) / 10.0 - 6.0); // -6~+6 pt/s 风向横漂
    // R32 P1-2：雪片尺寸统一 10~16pt 随机（中位 13pt），不再按景深分层差大小；
    // 平板按面积封顶：粒径 ≤15pt，手机 ≤16pt。
    BOOL pad = ([UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad);
    CGFloat sizeLo = 10.0, sizeHi = pad ? 15.0 : 16.0;
    CGFloat baseSize = sizeLo + (sizeHi - sizeLo) * rnd;
    CGFloat size = baseSize * _sizeMul;
    CGFloat op = (tier == 0) ? (0.12 + 0.10 * rnd) : (tier == 1) ? (0.25 + 0.13 * rnd) : (0.40 + 0.15 * rnd);
    p.layer = [CALayer layer];
    p.layer.bounds = CGRectMake(0, 0, size, size);
    p.layer.contents = (__bridge id)_sprites[tier];
    p.layer.opacity = op;                       // v1.9.1 透明度封顶 0.55，远片极淡，杜绝晃眼
    p.layer.actions = @{@"position": [NSNull null]};
    [self.layer addSublayer:p.layer];
    return p;
}

- (void)start {
    if (_link) return;
    if ([CalenorConfig shared].perfMode) return; // v1.9.1 游戏优先档：雪窗静态/隐藏，零渲染循环
    _link = [CADisplayLink displayLinkWithTarget:self selector:@selector(tick:)];
    // 性能模式降到 20fps（默认 30fps 已足够氛围）；关闭开关时整个 view 销毁，无后台循环。
    if (@available(iOS 10.0, *)) _link.preferredFramesPerSecond = [CalenorConfig shared].perfMode ? 20 : 30;
    [_link addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
    _lastT = CACurrentMediaTime();
}

- (void)stop {
    [_link invalidate];
    _link = nil;
}

- (BOOL)linkActive { return _link != nil; }

- (void)tick:(CADisplayLink *)link {
#pragma unused(link)
    CalenorPerfRecordDisplayLink("snow");
    CFTimeInterval now = CACurrentMediaTime();
    CFTimeInterval perfT0 = now; // r6v2：雪粒子每帧耗时（>1ms 记入性能日志）
    CGFloat dt = (CGFloat)(now - _lastT);
    _lastT = now;
    if (dt <= 0 || dt > 0.5) dt = 1.0 / 30.0;
    CGFloat w = self.bounds.size.width, h = self.bounds.size.height;
    // E1：视图隐藏/透明/尚未布局（零尺寸）时跳过整轮粒子位移与事务提交，
    // 仅刷新时基，避免隐藏雪窗空转粒子循环；可见时行为完全不变。
    if (w < 1.0 || h < 1.0 || self.hidden || self.alpha <= 0.01) {
        [CalenorPerfLog markSlow:"VisualFX.snowTick" from:perfT0];
        return;
    }
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    for (NSUInteger i = 0; i < _particleCount; i++) {
        CalenorSoftParticle *p = _particleRefs[i];
        p.y += (_up ? -p.speed : p.speed) * dt;
        if ((!_up && p.y > h + 24.0) || (_up && p.y < -24.0)) {
            // 出界回收：水平重随机，保持稀疏
            p.y = _up ? h + 20.0 : -20.0;
            p.baseX = (CGFloat)arc4random_uniform((uint32_t)MAX(w, 1));
        }
        p.baseX += p.drift * dt; // v1.9.1 风向横漂，路径不重样
        if (p.baseX < -20.0) p.baseX = w + 20.0; else if (p.baseX > w + 20.0) p.baseX = -20.0;
        CGFloat x = p.baseX + sin(now * p.freq + p.phase) * p.amp;
        p.layer.position = CGPointMake(x, p.y);
    }
    [CATransaction commit];
    [CalenorPerfLog markSlow:"VisualFX.snowTick" from:perfT0];
}

- (void)updateColor:(UIColor *)color {
    if (!color) return;
    _color = color;
    for (NSInteger t = 0; t < 3; t++) { if (_sprites[t]) { CGImageRelease(_sprites[t]); _sprites[t] = NULL; } }
    for (NSInteger t = 0; t < 3; t++) _sprites[t] = [CalenorSoftSnowView makeSpriteWithColor:color glowMul:_glowMul tier:t];
    for (CalenorSoftParticle *p in _particles) {
        p.layer.contents = (__bridge id)_sprites[p.tier];
    }
}

- (void)dealloc {
    [self stop];
    for (NSUInteger i = 0; i < _particleCount; i++) _particleRefs[i] = nil;
    free(_particleRefs);
    _particleRefs = NULL;
    for (NSInteger t = 0; t < 3; t++) { if (_sprites[t]) { CGImageRelease(_sprites[t]); _sprites[t] = NULL; } }
}

@end

#pragma mark - 全屏美化中心（CalenorOverlay.h 已声明）

static NSString *const kCalenorFxDensityKey = @"fx_snow_density"; // float 6~80，R32 P1-2 默认 45%（≈39 颗）
static NSString *const kCalenorFxDirUpKey   = @"fx_snow_dirup";   // BOOL 默认 NO（下落=飘雪，YES=上飘浮尘）

@interface CalenorVisualFXCenter ()
- (BOOL)snowLinkActive;
- (BOOL)menuSnowLinkActive;
@end

@implementation CalenorVisualFXCenter {
    CalenorPassThroughWindow *_snowWindow;
    CalenorSoftSnowView *_snowView;
    CalenorPassThroughWindow *_blurWindow;
    CalenorPassThroughWindow *_menuSnowWindow; // v1.9.0：面板飘雪（全屏含面板上方的独立雪窗，与全屏飘雪互不干扰）
    CalenorSoftSnowView *_menuSnowView;
    BOOL _restored;
    NSInteger _retryCount;
    BOOL _gamePriority;        // v1.9.1 游戏优先档
    BOOL _menuSnowWasRunning;  // v1.9.1 挂起前面板雪是否在跑
}

+ (void)load {
    // 注入时机早于 App 启动完成：监听启动完成与 scene 激活，触发一次按配置恢复（不改 Calenor.m 启动链）。
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidFinishLaunchingNotification
                                                      object:nil queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(__unused NSNotification *n) {
        [[CalenorVisualFXCenter shared] restoreFromConfigIfNeeded];
    }];
    if (@available(iOS 13.0, *)) {
        [[NSNotificationCenter defaultCenter] addObserverForName:UISceneDidActivateNotification
                                                          object:nil queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(__unused NSNotification *n) {
            [[CalenorVisualFXCenter shared] restoreFromConfigIfNeeded];
        }];
    }
    // r7：退后台停雪（合成器与显示链彻底停摆，避免回前台首帧 dt 追帧），回前台按配置恢复。
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidEnterBackgroundNotification
                                                      object:nil queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(__unused NSNotification *n) {
        [[CalenorVisualFXCenter shared] suspendForBackground];
    }];
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationWillEnterForegroundNotification
                                                      object:nil queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(__unused NSNotification *n) {
        [[CalenorVisualFXCenter shared] resumeFromBackground];
    }];
    // r7：内存警告——回收贴图缓存与空载雪窗（长期运行内存回收的兜底路径）。
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidReceiveMemoryWarningNotification
                                                      object:nil queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(__unused NSNotification *n) {
        [CalenorSnowSpriteCache() removeAllObjects];
        [[CalenorVisualFXCenter shared] releaseIdleWindows];
    }];
}

+ (instancetype)shared {
    static CalenorVisualFXCenter *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ inst = [[CalenorVisualFXCenter alloc] init]; });
    return inst;
}

- (void)restoreFromConfigIfNeeded {
    if (_restored) return;
    UIWindowScene *scene = CalenorActiveWindowScene();
    if (!scene) {
        if (_retryCount < 15) { // scene 未就绪：短时重试，不死等
            _retryCount++;
            __weak typeof(self) weakSelf = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ [weakSelf restoreFromConfigIfNeeded]; });
        }
        return;
    }
    _restored = YES;
    CalenorConfig *cfg = [CalenorConfig shared];
    // v1.9.2.1 触控修复：游戏优先档启动时不建全屏雪/毛玻璃窗——窗栈最小化，游戏触摸零穿透层
    if (cfg.perfMode) { _gamePriority = YES; return; }
    if (cfg.fxSnowOn) [self setSnowEnabled:YES];
    // v1.9.0：面板飘雪不再启动时常驻恢复——雪随面板 show/dismiss 起停（面板关=雪停，无常驻窗）
}

#pragma mark - 全屏飘雪（柔光粒子）

- (void)setSnowEnabled:(BOOL)on {
    [CalenorConfig shared].fxSnowOn = on;
    if (on) {
        if (!_snowWindow) [self ensureSnowWindow];
        if (!_snowView) {
            [self rebuildSnowView];
        } else if (_snowView.superview == nil) {
            // r7 休眠唤醒：粒子层与贴图全部保留，只恢复挂载与显示链，零重建。
            [_snowWindow.rootViewController.view addSubview:_snowView];
            [_snowView start];
        }
        _snowWindow.hidden = _gamePriority; // v1.9.1 游戏优先档保持隐藏（零合成）
    } else {
        [self hibernateSnowView]; // r7：停渲染链 + 摘出视图；窗与粒子池保留待复用
        _snowWindow.hidden = YES;
    }
}

- (void)ensureSnowWindow {
    if (_snowWindow) return;
    CGRect b = CalenorScreenBounds(nil);
    _snowWindow = [[CalenorPassThroughWindow alloc] initWithFrame:b];
    _snowWindow.windowLevel = UIWindowLevelAlert + 90.0; // 所有悬浮窗最上层（注释规格）
    _snowWindow.backgroundColor = [UIColor clearColor];
    UIViewController *vc = [UIViewController new];
    vc.view.backgroundColor = [UIColor clearColor];
    _snowWindow.rootViewController = vc;
    if (@available(iOS 13.0, *)) {
        _snowWindow.windowScene = CalenorActiveWindowScene();
    }
}

- (void)hibernateSnowView {
    [_snowView stop];
    [_snowView removeFromSuperview];
}

- (void)rebuildSnowView {
    [_snowView stop];
    [_snowView removeFromSuperview];
    CalenorConfig *cfg = [CalenorConfig shared];
    // R32 P1-2：雪量默认 45%（区间 6~80 线性映射 ≈39 颗）。
    CGFloat density = [cfg floatForKey:kCalenorFxDensityKey default:39.0];
    if (density < 6.0) density = 6.0;
    if (density > 80.0) density = 80.0;
    BOOL up = [cfg boolForKey:kCalenorFxDirUpKey default:NO];
    CGFloat sizeMul = [cfg floatForKey:@"fx_snow_size" default:1.0]; // R32：默认 100%（粒径 10~16pt）
    sizeMul = MAX(0.5, MIN(1.5, sizeMul));
    CGFloat speedMul = [cfg floatForKey:@"fx_snow_speed" default:1.0];
    speedMul = MAX(0.5, MIN(1.6, speedMul));
    CGFloat glowMul = [cfg floatForKey:@"fx_snow_glow" default:1.6]; // v1.9.10 默认 160%
    glowMul = MAX(0.4, MIN(1.6, glowMul));
    CGRect b = _snowWindow.rootViewController.view.bounds;
    _snowView = [[CalenorSoftSnowView alloc] initWithFrame:b
                                              color:CalenorColorFromHex(cfg.fxSnowHex)
                                              count:(NSInteger)density
                                         directionUp:up
                                             sizeMul:sizeMul
                                            speedMul:speedMul
                                             glowMul:glowMul];
    _snowView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [_snowWindow.rootViewController.view addSubview:_snowView];
    [_snowView start];
}

// 供设置页在密度/方向变更后调用：雪开着则按新参数重建，关着只改配置。
- (void)reloadSnowAppearance {
    if (_snowWindow && !_snowWindow.hidden) [self rebuildSnowView];
    if (_menuSnowWindow && !_menuSnowWindow.hidden) [self rebuildMenuSnowView]; // v1.9.0：面板飘雪同步重建
}

- (void)setSnowColorHex:(NSString *)hex {
    [CalenorConfig shared].fxSnowHex = hex;
    if (_snowView) [_snowView updateColor:CalenorColorFromHex(hex)];
    if (_menuSnowView) [_menuSnowView updateColor:CalenorColorFromHex(hex)]; // v1.9.0：面板飘雪同享颜色调节（修复“颜色调节失效”）
}

#pragma mark - v1.9.0 面板飘雪（全屏含面板上方的柔光雪 · 独立于全屏飘雪的另一套开关）
// 语义（用户口径）：开启 = 整个屏幕（含打开的面板上方）持续高质量柔光雪花；
// 关闭 = 面板飘雪彻底关闭（全屏飘雪不受影响，仍是独立开关）。颜色/密度/速度与全屏飘雪共用设置。

// v1.9.0 语义（用户口径）：开关=偏好（默认开）；雪随面板 show/dismiss 起停，面板关=雪停，无常驻雪窗。
- (void)setMenuSnowEnabled:(BOOL)on {
    [CalenorConfig shared].menuSnowOn = on; // 只写偏好；实际雪窗由 setMenuSnowRunning: 随面板起停
}

// v1.9.1 游戏优先档：一键停所有飘雪（全屏+面板），把合成器还给游戏；关闭按配置恢复
#pragma mark r7 生命周期（前后台 / 内存压力）

- (void)suspendForBackground {
    [_snowView stop];
    [_menuSnowView stop];
}

- (void)resumeFromBackground {
    if (_gamePriority) return;
    if (_snowWindow && !_snowWindow.hidden && _snowView.superview) [_snowView start];
    if (_menuSnowWindow && !_menuSnowWindow.hidden && _menuSnowView.superview) [_menuSnowView start];
}

- (void)releaseIdleWindows {
    // 仅回收“当前未在显示”的雪窗；显示中的窗保持原状，避免打断观感。
    if (_snowWindow.hidden) { [self hibernateSnowView]; _snowView = nil; _snowWindow = nil; }
    if (_menuSnowWindow.hidden) { _menuSnowView = nil; _menuSnowWindow = nil; }
    [CalenorSnowSpriteCache() removeAllObjects];
}

- (void)setGamePriority:(BOOL)on {
    _gamePriority = on;
    if (on) {
        _menuSnowWasRunning = (_menuSnowWindow && !_menuSnowWindow.hidden);
        [_snowView stop]; _snowWindow.hidden = YES;
        [_menuSnowView stop]; _menuSnowWindow.hidden = YES;
    } else {
        if ([CalenorConfig shared].fxSnowOn) [self setSnowEnabled:YES];
        if (_menuSnowWasRunning) [self setMenuSnowRunning:YES];
    }
}

- (void)setMenuSnowRunning:(BOOL)on {
    if (on && _gamePriority) { _menuSnowWasRunning = YES; return; } // v1.9.1 游戏优先档不起雪
    if (on) {
        if (!_menuSnowWindow) {
            CGRect b = CalenorScreenBounds(nil);
            _menuSnowWindow = [[CalenorPassThroughWindow alloc] initWithFrame:b];
            // 窗级：面板(Alert+30=2030)/悬浮球(2050)/全屏飘雪(Alert+90=2040)之上，黑胶弹窗(Alert+150)之下
            _menuSnowWindow.windowLevel = UIWindowLevelAlert + 120.0;
            _menuSnowWindow.backgroundColor = [UIColor clearColor];
            UIViewController *mvc = [UIViewController new];
            mvc.view.backgroundColor = [UIColor clearColor];
            _menuSnowWindow.rootViewController = mvc;
            if (@available(iOS 13.0, *)) {
                _menuSnowWindow.windowScene = CalenorActiveWindowScene();
            }
        }
        if (!_menuSnowView) {
            [self rebuildMenuSnowView];
        } else if (_menuSnowView.superview == nil) {
            // r7 休眠唤醒：面板重开不再重建窗/粒子层/贴图，只恢复挂载与显示链。
            // 旧实现每次开合 destroy→create 全屏窗 + 70 层 + 3 张渐变图，是主线程 HANG 的主要来源。
            [_menuSnowWindow.rootViewController.view addSubview:_menuSnowView];
            [_menuSnowView start];
        }
        _menuSnowWindow.hidden = NO; // 只 setHidden，绝不 makeKey；整窗触摸穿透
    } else {
        [_menuSnowView stop];          // r7：停渲染循环（面板隐藏期间零 GPU 提交）
        [_menuSnowView removeFromSuperview];
        _menuSnowWindow.hidden = YES;  // 窗体保留，空载零合成
    }
}

- (void)rebuildMenuSnowView {
    [_menuSnowView stop];
    [_menuSnowView removeFromSuperview];
    CalenorConfig *cfg = [CalenorConfig shared];
    // R32 P1-2：雪量默认 45%（区间 6~80 线性映射 ≈39 颗）；面板略加密 ×1.15。
    CGFloat density = [cfg floatForKey:kCalenorFxDensityKey default:39.0];
    BOOL pad = ([UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad);
    CGFloat maxCount = pad ? 50.0 : 80.0; // 平板按面积上限封顶，避免大窗铺满过多粒子
    density = MAX(6.0, MIN(maxCount, density * 1.15));
    BOOL up = [cfg boolForKey:kCalenorFxDirUpKey default:NO];
    CGFloat sizeMul = [cfg floatForKey:@"fx_snow_size" default:1.0]; // R32：默认 100%（粒径 10~16pt）
    sizeMul = MAX(0.5, MIN(1.5, sizeMul));
    CGFloat speedMul = [cfg floatForKey:@"fx_snow_speed" default:1.0];
    speedMul = MAX(0.5, MIN(1.6, speedMul));
    CGFloat glowMul = [cfg floatForKey:@"fx_snow_glow" default:1.6]; // v1.9.10 默认 160%
    glowMul = MAX(0.4, MIN(1.6, glowMul));
    CGRect mb = _menuSnowWindow.rootViewController.view.bounds;
    _menuSnowView = [[CalenorSoftSnowView alloc] initWithFrame:mb
                                                    color:CalenorColorFromHex(cfg.fxSnowHex)
                                                    count:(NSInteger)density
                                               directionUp:up
                                                   sizeMul:sizeMul
                                                  speedMul:speedMul
                                                   glowMul:glowMul];
    _menuSnowView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [_menuSnowWindow.rootViewController.view addSubview:_menuSnowView];
    [_menuSnowView start];
}

#pragma mark - 全屏浅白毛玻璃（游戏之上、插件 HUD 之下）

- (void)setBlurEnabled:(BOOL)on {
    [CalenorConfig shared].fxBlurOn = on;
    if (on) {
        if (!_blurWindow) {
            CalenorPerfScopeEnter(CalenorPerfModuleGlass, "glass.blurSetup");
            CGRect b = CalenorScreenBounds(nil);
            _blurWindow = [[CalenorPassThroughWindow alloc] initWithFrame:b];
            _blurWindow.windowLevel = UIWindowLevelStatusBar + 10.0; // < CPS(1079)/FPS(1080)/面板/球
            _blurWindow.backgroundColor = [UIColor clearColor];
            UIViewController *vc = [UIViewController new];
            vc.view.backgroundColor = [UIColor clearColor];
            _blurWindow.rootViewController = vc;
            if (@available(iOS 13.0, *)) {
                _blurWindow.windowScene = CalenorActiveWindowScene();
            }
            // 单层系统模糊材质 + 轻白蒙版（低配降级方向：单 UIVisualEffectView，无多层嵌套）
            BOOL padBlur = ([UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad);
            UIVisualEffectView *fx = [[UIVisualEffectView alloc]
                initWithEffect:[UIBlurEffect effectWithStyle:padBlur ? UIBlurEffectStyleSystemThinMaterialLight : UIBlurEffectStyleSystemUltraThinMaterialLight]];
            fx.frame = _blurWindow.rootViewController.view.bounds;
            fx.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            fx.userInteractionEnabled = NO;
            [_blurWindow.rootViewController.view addSubview:fx];
            UIView *veil = [[UIView alloc] initWithFrame:fx.contentView.bounds];
            veil.backgroundColor = [UIColor colorWithWhite:1.0 alpha:padBlur ? 0.20 : 0.16]; // R10/N7：iPad 配合面板 base α 上调
            veil.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            [fx.contentView addSubview:veil];
            CalenorPerfScopeExit(CalenorPerfModuleGlass, "glass.blurSetup");
        }
        _blurWindow.hidden = NO;
    } else {
        _blurWindow.hidden = YES;
        _blurWindow = nil; // 移除 effect 视图随 window 一并销毁，停止合成
    }
}

// 持续运算取证（修复轮）：全屏雪 / 面板雪渲染链路是否在跑（nil 视图消息返回 0）
- (BOOL)snowLinkActive { return [_snowView linkActive]; }
- (BOOL)menuSnowLinkActive { return [_menuSnowView linkActive]; }

@end

BOOL CalenorSnowLinkActive(void) { return [[CalenorVisualFXCenter shared] snowLinkActive]; }
BOOL CalenorMenuSnowLinkActive(void) { return [[CalenorVisualFXCenter shared] menuSnowLinkActive]; }
