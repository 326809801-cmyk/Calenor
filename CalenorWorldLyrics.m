// Whole-line typesetting + two reusable 3D planes; only their transform/alpha change per frame.
#import "CalenorWorldLyrics.h"
#import "CalenorWLTextView.h"
#import "CalenorLyricManager.h"
#import "CalenorConfig.h"
#import "CalenorFontManager.h"
#import "CalenorGameCamera.h"
#import "CalenorLayerHost.h"
#import "CalenorPerfLog.h"
#import "CLNAurora.h"
#import <math.h>
#include <string.h>

static float clampSetting(CGFloat value, float lo, float hi, float fallback) {
    return isfinite(value) ? fmaxf(lo, fminf(hi, (float)value)) : fallback;
}
static const NSInteger CalenorWLMissFrameLimit = 3;
static const NSInteger CalenorWLIdentityConfirmLimit = 2;
// R109：随机六槽（左侧 0-2：左上/左中/左下；右侧 3-5：右上/右中/右下）由 arc4random 真正随机选取。

static UIImage *CalenorWLFXGlowImage(void) {
    static UIImage *image;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const CGFloat side = 128.0;
        UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(side, side)];
        image = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
            CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
            CGFloat locations[2] = {0.0, 1.0};
            CGFloat components[8] = {1.0, 1.0, 1.0, 0.55, 1.0, 1.0, 1.0, 0.0};
            CGGradientRef gradient = CGGradientCreateWithColorComponents(space, components, locations, 2);
            CGContextDrawRadialGradient(context.CGContext, gradient,
                                        CGPointMake(side / 2.0, side / 2.0), 8.0,
                                        CGPointMake(side / 2.0, side / 2.0), side / 2.0,
                                        kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation);
            CGGradientRelease(gradient);
            CGColorSpaceRelease(space);
        }];
    });
    return image;
}

enum { CalenorWLSlotCount = 2 };

@implementation CalenorWorldLyrics {
    BOOL _enabled;
    BOOL _suppressedByMenu;
    BOOL _reduceMotion;
    CalenorLyricManager *_manager;
    CADisplayLink *_link;
    UIView *_canvas;
    UIView *_planes[CalenorWLSlotCount];
    CalenorWLTextView *_labels[CalenorWLSlotCount];
    NSString *_laidOutText[CalenorWLSlotCount];
    CalenorWLPlane _placement[CalenorWLSlotCount];
    CalenorWorldLyricsLine *_placedLine[CalenorWLSlotCount]; // R98：每句只在首次出现时按当前准星锚定一次
    CGSize _lastViewport;
    CGFloat _layoutWidth;
    UIFont *_font;
    UIColor *_tint;
    NSInteger _palette;
    BOOL _glow;
    float _offX, _offY, _distance, _blockHeight, _follow, _tilt, _fadeNear, _fadeFar;
    int _idleStableFrames;
    float _randomRange;
    uintptr_t _world, _client, _pendingWorld, _pendingClient;
    NSInteger _cameraMissFrames, _identityConfirmFrames;
    double _lastFrameTime;
    CalenorWLCamera _lastCamera;
    BOOL _hasCamera, _renderDirty, _performanceMode;
    BOOL _settling[CalenorWLSlotCount];
    BOOL _cameraChanged;
    BOOL _frameDirty;
    BOOL _motionActive[CalenorWLSlotCount];
    BOOL _randomSpawn;
    NSInteger _slot[CalenorWLSlotCount], _side[CalenorWLSlotCount], _lastSide, _lastSlot;
    NSUInteger _sideRun;
    uint32_t _spawnSample[CalenorWLSlotCount];
    simd_float3 _offset[CalenorWLSlotCount];
    float _baseUnits[CalenorWLSlotCount], _projectionX[CalenorWLSlotCount], _projectionY[CalenorWLSlotCount];
    BOOL _sizeDirty[CalenorWLSlotCount];
    BOOL _fxGlowOn, _fxBounceOn, _fxBurstOn;
    BOOL _idleLowFps;
    UIView *_fxContainer[CalenorWLSlotCount];
    UIImageView *_fxGlow[CalenorWLSlotCount];
    CAEmitterLayer *_fxEmitter[CalenorWLSlotCount];
    CLNAurora *_aurora;
    CLNAurora *_auroraFollow; // 当前句在屏位置变化时的连续跟随拖尾（轻量 lean 档）
    CalenorWLPlane _trailOrigin;
    CGPoint _lastCurrentPoint;
    CGPoint _followTrailFrom;
    double _followTrailStart;
    BOOL _repeatTimed121, _wantTrail, _wantFx, _trailEnabled, _paused121, _trailSynthetic;
    BOOL _hasLastCurrentPoint, _followTrailActive;
    float _trailHue, _trailIntensity, _trailAlpha, _trailLength;
    int _trailStars;
    NSUInteger _burstGeneration[2];
}

+ (instancetype)shared {
    static CalenorWorldLyrics *instance;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ instance = [CalenorWorldLyrics new]; });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) _manager = [[CalenorLyricManager alloc] initWithCapacity:CalenorWLSlotCount];
    return self;
}

- (BOOL)isEnabled { return _enabled; }

- (void)setEnabled:(BOOL)enabled {
    if (_enabled == enabled) return;
    _enabled = enabled;
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    if (!enabled) {
        [center removeObserver:self];
        [self stopRendering];
        [_manager stop];
        _aurora=nil; _auroraFollow=nil; _paused121=NO; _world=_client=0; [self forgetPlacement121];
        for (NSUInteger i = 0; i < CalenorWLSlotCount; i++) {
            [_fxGlow[i] removeFromSuperview]; _fxGlow[i] = nil;
            [_fxContainer[i] removeFromSuperview]; _fxContainer[i] = nil;
            [_fxEmitter[i] removeFromSuperlayer]; _fxEmitter[i] = nil;
            _labels[i] = nil; _planes[i] = nil;
        }
        [self invalidateText];
        _canvas = nil;
        _font = nil;
        _tint = nil;
        _lastViewport = CGSizeZero;
        return;
    }
    [self reloadFromConfig];
    [center addObserver:self selector:@selector(fontChanged:) name:CalenorLyricFontDidChangeNotification object:nil];
    [center addObserver:self selector:@selector(motionChanged:) name:UIAccessibilityReduceMotionStatusDidChangeNotification object:nil];
    [center addObserver:self selector:@selector(becameActive:) name:UIApplicationDidBecomeActiveNotification object:nil];
    [center addObserver:self selector:@selector(resignedActive:) name:UIApplicationWillResignActiveNotification object:nil];
    [center addObserver:self selector:@selector(becameActive:) name:UISceneDidActivateNotification object:nil];
    [center addObserver:self selector:@selector(resignedActive:) name:UISceneWillDeactivateNotification object:nil];
}

- (void)reloadFromConfig {
    if (!_enabled) return;
    CalenorConfig *cfg = [CalenorConfig shared];
    _performanceMode = cfg.perfMode;
    _renderDirty = YES;
    _sizeDirty[0] = _sizeDirty[1] = YES;
    float x = clampSetting(cfg.worldLyricsOffX, -6, 6, 0);
    float y = clampSetting(cfg.worldLyricsOffY, -6, 6, 0.0f);
    float distance = clampSetting(cfg.worldLyricsBaseDist, 2, 20, 5);
    float tilt = clampSetting(cfg.worldLyricsYaw, -1.05f, 1.05f, 0);
    float randomRange = clampSetting(cfg.worldLyricsRandomRange, 0, 1, 0.5f);
    if (x != _offX || y != _offY || distance != _distance || tilt != _tilt || randomRange != _randomRange) {
        // Deliberate configuration changes apply even to a pinned line (follow == 0).
        _placement[0].placed = _placement[1].placed = NO;
        _offX = x; _offY = y; _distance = distance; _tilt = tilt; _randomRange = randomRange;
    }
    _blockHeight = clampSetting(cfg.worldLyricsBlockHeight, 0.35f, 2.20f, 0.60f); // R84：3D 极限大小 1.0→2.2
    // R109：固定世界锁定——忽略旧配置里残留的 wl_follow（r26 默认 0.35 会让歌词跟镜头转）。
    // 每句新歌词只在刷新那一帧按当前准星锚定，唱完前不再跟随镜头移动/旋转。
    _follow = 0.0f;
    BOOL randomNow = cfg.worldLyricsRandomSpawn;
    if (randomNow != _randomSpawn) {
        _randomSpawn = randomNow;
        _sideRun = 0;
        _lastSide = 0;
        _lastSlot = -1;
        if(randomNow && _manager.model.currentLine) {
            NSUInteger idx=_manager.model.currentLine.slot;
            _slot[idx]=_lastSlot=(NSInteger)arc4random_uniform(6);
            _side[idx]=_lastSide=_lastSlot<3?-1:1; _sideRun=1;
            _spawnSample[idx]=arc4random();
        }
        _placement[0].placed = _placement[1].placed = NO;
        _sizeDirty[0] = _sizeDirty[1] = YES;
        _renderDirty = YES;
    }
    _fadeNear = fmaxf(_distance + 1, clampSetting(cfg.worldLyricsFadeNear, 1, 60, 6));
    _fadeFar = fmaxf(_fadeNear + 1, clampSetting(cfg.worldLyricsFadeFar, 2, 100, 14));
    _manager.enterDuration = clampSetting(cfg.worldLyricsEnter, 0.05f, 1.5f, 0.42f);
    _manager.exitDuration = clampSetting(cfg.worldLyricsExit, 0.05f, 1.5f, 0.30f);
    _reduceMotion = UIAccessibilityIsReduceMotionEnabled();
    _fxGlowOn = [cfg boolForKey:@"wl_fx_glow" default:YES] && !_performanceMode;
    _fxBounceOn = [cfg boolForKey:@"wl_fx_bounce" default:YES] && !_reduceMotion && !_performanceMode;
    _fxBurstOn = [cfg boolForKey:@"wl_fx_burst" default:NO] && !_performanceMode && !_reduceMotion;
    BOOL oldTrailEnabled=_trailEnabled; float oldHue=_trailHue, oldPower=_trailIntensity, oldAlpha=_trailAlpha, oldLength=_trailLength; int oldStars=_trailStars;
    _trailEnabled=[cfg boolForKey:@"wl_trail121" default:YES] && !_reduceMotion;
    _trailHue=clampSetting([cfg floatForKey:@"wl_trailHue" default:.56],0,1,.56);
    _trailIntensity=clampSetting([cfg floatForKey:@"wl_trailPower" default:1],.25,1.5,1);
    _trailAlpha=clampSetting([cfg floatForKey:@"wl_trailAlpha" default:.92],.1,1,.92);
    _trailLength=clampSetting([cfg floatForKey:@"wl_trailLength" default:.72],.15,1,.72);
    _trailStars=(int)clampSetting([cfg floatForKey:@"wl_trailStars" default:24],0,28,24);
    if(!_trailEnabled){[self hideTrails121];}
    else {
        BOOL trailChanged=(oldTrailEnabled!=_trailEnabled || fabsf(oldHue-_trailHue)>.001f || fabsf(oldPower-_trailIntensity)>.001f ||
                           fabsf(oldAlpha-_trailAlpha)>.001f || fabsf(oldLength-_trailLength)>.001f || oldStars!=_trailStars);
        // 参数变化本身不再凭空生成拖尾；若它导致歌词在屏位置变化，下一帧跟随拖尾会自然跟过来。
        if(trailChanged && _link && _manager.model.currentLine) _renderDirty=YES;
    }
    _manager.breathPeriod = cfg.worldLyricsBreathOn && !_reduceMotion && !_performanceMode
        ? clampSetting(cfg.worldLyricsBreath, 0, 12, 3.6f) : 0;
    if (_link) _link.preferredFramesPerSecond = _performanceMode ? 30 : 60;
    BOOL glow = cfg.worldLyricsGlow && !_performanceMode;
    if (_palette != cfg.worldLyricsColor || _glow != glow || !_tint) {
        _palette = cfg.worldLyricsColor;
        _glow = glow;
        _tint = CalenorWLTextColor(_palette);
        [self invalidateText];
    }
    for (NSUInteger i = 0; i < CalenorWLSlotCount; i++) [self applyFxConfigForSlot:i];
}

- (void)fontChanged:(__unused NSNotification *)notification {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self fontChanged:nil]; });
        return;
    }
    if (!_enabled) return;
    _font = nil;
    [self invalidateText];
    // 字体加载失败后的重试成功/用户在面板内改字体：若当前有歌词但渲染链意外停着，顺手拉起（已运行则内部早退）。
    [self startRenderingIfNeeded];
}

- (void)motionChanged:(__unused NSNotification *)notification { [self reloadFromConfig]; }

- (void)invalidateText {
    _renderDirty = YES;
    for (NSUInteger i = 0; i < CalenorWLSlotCount; i++) _laidOutText[i] = nil;
    // 字体/颜色/布局变化若导致在屏位置移动，由下一帧位置跟随拖尾自动触发；位置不变则不生造拖尾。
}

- (void)applyFxConfigForSlot:(NSUInteger)slot {
    UIView *plane = _planes[slot];
    CalenorWLTextView *label = _labels[slot];
    if (!plane || !label) return;

    if (_fxGlowOn) {
        if (!_fxGlow[slot]) {
            _fxGlow[slot] = [[UIImageView alloc] initWithImage:CalenorWLFXGlowImage()];
            _fxGlow[slot].contentMode = UIViewContentModeScaleToFill;
            _fxGlow[slot].userInteractionEnabled = NO;
            _fxGlow[slot].accessibilityElementsHidden = YES;
        }
        if (_fxGlow[slot].superview != plane) {
            [_fxGlow[slot] removeFromSuperview];
            [plane insertSubview:_fxGlow[slot] atIndex:0];
        }
        _fxGlow[slot].frame = plane.bounds;
    } else if (_fxGlow[slot]) {
        [_fxGlow[slot] removeFromSuperview];
        _fxGlow[slot] = nil;
    }

    if (_fxBounceOn) {
        if (!_fxContainer[slot]) {
            _fxContainer[slot] = [UIView new];
            _fxContainer[slot].userInteractionEnabled = NO;
        }
        if (_fxContainer[slot].superview != plane) {
            [_fxContainer[slot] removeFromSuperview];
            [plane addSubview:_fxContainer[slot]];
        }
        if (label.superview != _fxContainer[slot]) [_fxContainer[slot] addSubview:label];
        _fxContainer[slot].frame = plane.bounds;
        label.frame = _fxContainer[slot].bounds;
    } else {
        if (_fxContainer[slot]) {
            [_fxContainer[slot] removeFromSuperview];
            _fxContainer[slot] = nil;
        }
        if (label.superview != plane) [plane addSubview:label];
        label.frame = plane.bounds;
    }

    if (_fxBurstOn) {
        if (!_fxEmitter[slot]) {
            CAEmitterLayer *emitter = [CAEmitterLayer layer];
            emitter.emitterShape = kCAEmitterLayerCircle;
            emitter.renderMode = kCAEmitterLayerAdditive;
            emitter.emitterPosition = CGPointMake(plane.bounds.size.width / 2.0, plane.bounds.size.height / 2.0);
            emitter.emitterSize = plane.bounds.size;
            CAEmitterCell *cell = [CAEmitterCell emitterCell];
            cell.contents = (id)CalenorWLFXGlowImage().CGImage;
            cell.birthRate = 1.0;
            cell.lifetime = 0.55;
            // L-4：微粒更细、带方向感——沿水平两侧散射，速度略高、颗粒更小、生命周期更短。
            cell.velocity = 26.0;
            cell.velocityRange = 14.0;
            cell.emissionLongitude = 0.0;              // 基准方向 +X；配合 range 向两侧展开
            cell.emissionRange = M_PI * 0.55;
            cell.scale = 0.07;
            cell.scaleRange = 0.04;
            cell.scaleSpeed = -0.05;
            cell.alphaSpeed = -1.0 / 0.55;
            cell.color = [UIColor whiteColor].CGColor;
            emitter.emitterCells = @[cell];
            _fxEmitter[slot] = emitter;
        }
        if (_fxEmitter[slot].superlayer != plane.layer) {
            [_fxEmitter[slot] removeFromSuperlayer];
            [plane.layer addSublayer:_fxEmitter[slot]];
        }
        _fxEmitter[slot].birthRate = 0.0;
    } else if (_fxEmitter[slot]) {
        [_fxEmitter[slot] removeFromSuperlayer];
        _fxEmitter[slot] = nil;
    }
}

- (void)refreshFx:(NSUInteger)slot {
    if (!_canvas) [self ensureCanvas];
    [self applyFxConfigForSlot:slot];
    UIView *plane = _planes[slot];
    if (!plane) return;

    if (_fxGlow[slot]) {
        _fxGlow[slot].layer.opacity = 0.18;
        CAKeyframeAnimation *pulse = [CAKeyframeAnimation animationWithKeyPath:@"opacity"];
        pulse.values = @[@0.0, @0.30, @0.18];
        pulse.duration = 0.30;
        pulse.removedOnCompletion = YES;
        pulse.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
        [_fxGlow[slot].layer addAnimation:pulse forKey:@"calenor.fx.glow-pulse"];
    }

    if (_fxContainer[slot]) {
        // L-5：弹跳改快速回弹——先急冲到 1.08，再快速回落过冲至 0.96，最后回到 1.0；
        // 分段缓动：前两段 easeOut（冲/弹回），末段 easeIn 收口，不再用整条 easeInEaseOut 的匀速感。
        CAKeyframeAnimation *bounce = [CAKeyframeAnimation animationWithKeyPath:@"transform.scale"];
        bounce.values = @[@1.0, @1.08, @0.96, @1.0];
        bounce.keyTimes = @[@0.0, @0.28, @0.62, @1.0];
        bounce.duration = 0.34;
        bounce.removedOnCompletion = YES;
        bounce.timingFunctions = @[
            [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut],
            [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut],
            [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseIn]];
        [_fxContainer[slot].layer addAnimation:bounce forKey:@"calenor.fx.bounce"];
    }

    if (_fxEmitter[slot]) {
        NSUInteger gen=++_burstGeneration[slot];
        _fxEmitter[slot].beginTime=[_fxEmitter[slot].superlayer convertTime:CACurrentMediaTime() fromLayer:nil];
        _fxEmitter[slot].birthRate = 12.0;
        __weak CalenorWorldLyrics *weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.55 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            CalenorWorldLyrics *strongSelf = weakSelf;
            if (strongSelf && gen==strongSelf->_burstGeneration[slot]) strongSelf->_fxEmitter[slot].birthRate = 0.0;
        });
    }
}

- (void)becameActive:(__unused NSNotification *)notification { [self startRenderingIfNeeded]; }

- (void)resignedActive:(NSNotification *)notification {
    if ([notification.object isKindOfClass:[UIScene class]] && _canvas.window.windowScene != notification.object) return;
    [self stopRendering];
}

- (void)setSuppressedByMenu:(BOOL)suppressed {
    _suppressedByMenu = suppressed;
    if (suppressed) {
        // 幂等：即使标志重复置 YES，确保渲染链已停/画布已摘（面板打开期间零合成）。
        if (_link || _canvas.superview) [self stopRendering];
    } else {
        // R46：解除抑制时不因“标志未变化”提前 return，确保关闭面板后 3D 渲染链必定重新拉起（已运行则内部早退）。
        [self startRenderingIfNeeded];
    }
}

- (void)repeatTimedLine121 {
    NSString *s=_manager.model.currentLine.text;
    if (!s.length) return;
    _repeatTimed121=YES; [self updateLine:s resetTransition:NO]; _repeatTimed121=NO;
    // 位置没变就不凭空加拖尾；同句刷新若换位，位置跟随拖尾会在下一帧触发。
}
- (void)hideTrails121 {
    _wantTrail=NO; _trailSynthetic=NO;
    _aurora.hidden=YES; _auroraFollow.hidden=YES;
    _followTrailActive=NO; _hasLastCurrentPoint=NO;
}

- (void)cancelFx121 {
    _aurora.hidden=YES; _auroraFollow.hidden=YES; _wantFx=_wantTrail=NO; _trailSynthetic=NO;
    _followTrailActive=NO; _hasLastCurrentPoint=NO;
    for(NSUInteger i=0;i<2;i++) {
        ++_burstGeneration[i]; [_fxEmitter[i] removeFromSuperlayer]; _fxEmitter[i]=nil;
        [_fxContainer[i].layer removeAnimationForKey:@"calenor.fx.bounce"];
        [_fxGlow[i].layer removeAnimationForKey:@"calenor.fx.glow-pulse"];
    }
}
- (void)forgetPlacement121 {
    [self cancelFx121];
    _pendingWorld=_pendingClient=0;
    _identityConfirmFrames=_cameraMissFrames=0;
    _placement[0].placed=_placement[1].placed=NO;
    _placedLine[0]=_placedLine[1]=nil;
    _lastSlot=-1; _sideRun=0; _lastSide=0;
}
- (void)setPlaybackPaused121:(BOOL)paused {
    if (_paused121==paused) return;
    _paused121=paused;
    if(paused) [self stopRendering]; else [self startRenderingIfNeeded];
}

- (void)updateLine:(NSString *)line resetTransition:(BOOL)reset {
    if (!_enabled) return;
    if (!line.length) {
        [_manager stop];
        [self forgetPlacement121];
        [self stopRendering];
        return;
    }
    CalenorWorldLyricsLine *old = _manager.model.currentLine;
    CalenorWLPlane oldTrailPlane = (CalenorWLPlane){0};
    BOOL oldTrailValid = NO;
    if (old && _trailEnabled && _hasCamera && old.slot < CalenorWLSlotCount &&
        !_planes[old.slot].hidden && _placement[old.slot].placed) {
        oldTrailPlane = _placement[old.slot];
        oldTrailValid = YES;
    }
    if (reset) {
        [_manager stop];
        [self forgetPlacement121];
        for (NSUInteger i = 0; i < CalenorWLSlotCount; i++) _planes[i].hidden = YES;
    }
    // Pathological lyrics must not make text shaping unbounded. Never cut an emoji/combining sequence in half.
    if (line.length > 320) {
        NSRange first = [line rangeOfComposedCharacterSequencesForRange:NSMakeRange(0, 320)];
        line = [[line substringWithRange:first] stringByAppendingString:@"…"];
    }
    if (_repeatTimed121) [_manager.model pushTimedText121:line atHostTime:CACurrentMediaTime()];
    else [_manager pushText:line atHostTime:CACurrentMediaTime()];
    CalenorWorldLyricsLine *current = _manager.model.currentLine;
    if (reset || current != old) {
        _wantTrail=NO; _trailSynthetic=NO; _aurora.hidden=YES;
        _auroraFollow.hidden=YES; _followTrailActive=NO; _hasLastCurrentPoint=NO;
        if(_trailEnabled && old && oldTrailValid) {
            // 只有旧歌词位置有效时才从旧位置拉出拖尾；首句无旧位置不凭空造拖尾。
            _trailOrigin=oldTrailPlane; _wantTrail=YES;
        }
        if(_manager.model.previousLine && !_placement[_manager.model.previousLine.slot].placed) [_manager.model clearPrevious];
        _placement[current.slot].placed = NO;
        _placedLine[current.slot] = nil;
        if (_randomSpawn) {
            // 真正随机六槽：不连续撞同一槽；同侧最多连续两句，第三句强制换另一侧。
            NSInteger slotIndex = (NSInteger)arc4random_uniform(6);
            if (slotIndex == _lastSlot) slotIndex = (slotIndex + 1 + (NSInteger)arc4random_uniform(5)) % 6;
            NSInteger side = slotIndex < 3 ? -1 : 1;
            if (_sideRun >= 2 && side == _lastSide) {
                NSInteger base = (_lastSide < 0) ? 3 : 0;
                slotIndex = base + (NSInteger)arc4random_uniform(3);
                side = -side;
            }
            _slot[current.slot] = slotIndex;
            _side[current.slot] = side;
            _lastSlot = slotIndex;
            _sideRun = (side == _lastSide) ? _sideRun + 1 : 1;
            _lastSide = side;
            _spawnSample[current.slot] = arc4random();
        } else {
            _slot[current.slot] = 0;
            _side[current.slot] = 0;
            _spawnSample[current.slot] = 0;
            _lastSlot = -1;
            _sideRun = 0;
            _lastSide = 0;
        }
        _sizeDirty[current.slot] = YES;
        _renderDirty = YES;
        // Put the incoming line in front even when reusing the lower-numbered slot.
        if (_planes[current.slot]) [_canvas bringSubviewToFront:_planes[current.slot]];
        // 仅在真正换句（或强制复位）时重播入场特效；同句重复上报不再触发 pulse/bounce/burst。
        _wantFx=YES;
        if (_link) _link.preferredFramesPerSecond=_performanceMode?30:60;
        _renderDirty=YES;
    }
    // 同句刷新但位置未变：无拖尾；位置变化由 showLine 的位置跟随拖尾负责。
    [self startRenderingIfNeeded];
}

- (void)ensureCanvas {
    if (_canvas) return;
    _canvas = [UIView new];
    _canvas.opaque = NO;
    _canvas.userInteractionEnabled = NO;
    _canvas.accessibilityElementsHidden = YES;
    _canvas.clipsToBounds = YES;
    _canvas.accessibilityIdentifier = @"calenor.world-lyrics.canvas";
    for (NSUInteger i = 0; i < CalenorWLSlotCount; i++) {
        _planes[i] = [UIView new];
        _planes[i].hidden = YES;
        _planes[i].userInteractionEnabled = NO;
        // Parity with the 2D lyric box: never let an implicit CALayer action interpolate
        // transform/position/bounds/opacity. Per-frame writes already run inside a
        // disable-actions transaction; this maps the same guard onto the layer itself so a
        // write outside that transaction cannot animate the projected plane.
        _planes[i].layer.actions = @{ @"transform": [NSNull null], @"position": [NSNull null],
                                      @"bounds": [NSNull null], @"opacity": [NSNull null] };
        _planes[i].accessibilityIdentifier = i == 0 ? @"calenor.world-lyrics.plane-0" : @"calenor.world-lyrics.plane-1";
        [_canvas addSubview:_planes[i]];
        _labels[i] = [CalenorWLTextView new];
        [_planes[i] addSubview:_labels[i]];
        [self applyFxConfigForSlot:i];
    }
}

- (void)startRenderingIfNeeded {
    if (_paused121) return;
    if (_link || !_enabled || _suppressedByMenu || !_manager.model.currentLine ||
        UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
    [self ensureCanvas];
    [[CalenorLayerHost shared] attachView:_canvas];
    _link = [CADisplayLink displayLinkWithTarget:self selector:@selector(renderFrame:)];
    _link.preferredFramesPerSecond = _performanceMode ? 30 : 60;
    [_link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}

- (void)stopRendering {
    [_link invalidate];
    _link = nil;
    for (NSUInteger i = 0; i < CalenorWLSlotCount; i++) _planes[i].hidden = YES;
    _lastFrameTime = 0;
    _hasCamera = NO;
    _renderDirty = YES;
    _settling[0] = _settling[1] = NO;
    [self cancelFx121]; [_manager.model clearPrevious];
    _pendingWorld = _pendingClient = 0;
    _cameraMissFrames = 0;
    _identityConfirmFrames = 0;
    _idleLowFps = NO;
    if (!_manager.model.currentLine) [self forgetPlacement121];
    if (_canvas.superview) [[CalenorLayerHost shared] detachView:_canvas];
}

- (void)prepareLine:(CalenorWorldLyricsLine *)line {
    NSUInteger slot = line.slot;
    NSString *text = line.text;
    if (!text.length || [_laidOutText[slot] isEqualToString:text]) return;
    CalenorWLTextView *label = _labels[slot];
    if (!_font) {
        CalenorFontManager *fonts = [CalenorFontManager shared];
        _font = [fonts fontForDisplay:fonts.currentDisplayName size:CalenorWLTextPointSize]
            ?: [UIFont systemFontOfSize:CalenorWLTextPointSize weight:UIFontWeightSemibold];
    }
    [label applyLine:text font:_font color:_tint glow:_glow];
    CGSize size = [label canvasSizeWithMaximumWidth:_layoutWidth];
    UIView *plane = _planes[slot];
    plane.bounds = (CGRect){CGPointZero, size};
    plane.layer.position = CGPointZero;
    if (_fxGlow[slot]) _fxGlow[slot].frame = plane.bounds;
    if (_fxContainer[slot]) {
        _fxContainer[slot].frame = plane.bounds;
        label.frame = _fxContainer[slot].bounds;
    } else {
        label.frame = plane.bounds;
    }
    if (_fxEmitter[slot]) {
        _fxEmitter[slot].emitterPosition = CGPointMake(size.width / 2.0, size.height / 2.0);
        _fxEmitter[slot].emitterSize = size;
    }
    _laidOutText[slot] = text;
    _sizeDirty[slot] = YES;
}

- (void)showLine:(CalenorWorldLyricsLine *)line camera:(CalenorWLCamera)camera
              dt:(float)dt alpha:(float)alpha lift:(float)lift breath:(float)breath {
    NSUInteger slot = line.slot;
    UIView *plane = _planes[slot];
    [self prepareLine:line];
    // R98：一句歌词只在首次出现这一帧按当前准星方向锚定；唱的过程中世界固定，准星再移也不跟。
    // 下一句（新 line 对象）落到同一槽位时重置 placed，才会在下一句开始时重新锚到新准星方向。
    if (_placedLine[slot] != line) {
        _placedLine[slot] = line;
        _placement[slot].placed = NO;
        _sizeDirty[slot] = YES;
    }
    // LH1 L3: after a placed line has settled and neither camera, layout, viewport, fade,
    // exit, nor breath motion changed, reuse the published transform/opacity and skip
    // projection and layer writes for that frame.
    if (_placement[slot].placed && !_cameraChanged && !_frameDirty && !_sizeDirty[slot] && !_motionActive[slot]) {
        // Keep a culled plane hidden until projection is recomputed.
        return;
    }
    float fx = camera.projection.columns[0].x, fy = camera.projection.columns[1].y;
    if (_sizeDirty[slot] || !_placement[slot].placed || _projectionX[slot]<=0 || _projectionY[slot]<=0) {
        CGFloat textHeight = fmax(1, plane.bounds.size.height);
        float desiredUnits = _blockHeight / (float)textHeight;
        _offset[slot] = CalenorWLSidePlacement(plane.bounds.size, desiredUnits,
            _distance, camera, _offX, _offY, _randomSpawn, _randomRange, _slot[slot],
            _spawnSample[slot], &_baseUnits[slot]);
        _projectionX[slot] = fx; _projectionY[slot] = fy;
        _sizeDirty[slot] = NO;
    }
    if(!_placement[slot].placed) {
        // Reserve space for yaw, animation overshoot and actual safe-area insets.
        UIEdgeInsets inset=_canvas.safeAreaInsets;
        float mx=fmaxf(.38f,.94f-2*fmax(inset.left,inset.right)/_lastViewport.width);
        float my=fmaxf(.34f,.90f-2*fmax(inset.top,inset.bottom)/_lastViewport.height);
        float nx=_offset[slot].x*fx/_distance, ny=_offset[slot].y*fy/_distance;
        nx=fmaxf(-mx*.68f,fminf(mx*.68f,nx)); ny=fmaxf(-my*.66f,fminf(my*.66f,ny));
        _offset[slot].x=nx*_distance/fx; _offset[slot].y=ny*_distance/fy;
        float halfW=plane.bounds.size.width*.55f,halfH=plane.bounds.size.height*.55f;
        float skew=fabsf(sinf(_tilt))*halfW;
        float roomX=(mx-fabsf(nx))*_distance/(fx*halfW*fabsf(cosf(_tilt))+mx*skew);
        float roomY=(my-fabsf(ny))*_distance/(fy*halfH+my*skew);
        _baseUnits[slot]=fminf(_baseUnits[slot],fminf(roomX,roomY));
    }
    _settling[slot] = CalenorWLPlacePlane(&_placement[slot], camera, _offset[slot], _tilt, _follow, dt);
    float units = _baseUnits[slot] * (1 + 0.018f * breath);
    CATransform3D transform;
    float depth = 0;
    // R109：固定世界锁定，投影直接用防撕裂原始相机（无眼位低通/无跟随），
    // 刷新帧按当前准星落位后，句内镜头移动不会带着歌词走。
    BOOL projOK = CalenorWLProjectPlane(_placement[slot], camera, _lastViewport,
                                         plane.bounds.size, units, lift, &transform, &depth);
    // R98：去掉 R95 的“视野外自动重新锚回准星”——它会让没唱完的句子跟着视角刷新；
    // 现在转走就是暂时离开画面，下一句开始才会在新准星方向重新出现。
    if (alpha <= 0.01f || !projOK) {
        plane.hidden = YES;
        if (line == _manager.model.currentLine) [self hideTrails121];
        return;
    }
    alpha *= 1 - fmaxf(0, fminf(1, (depth - _fadeNear) / (_fadeFar - _fadeNear)));
    if (alpha <= 0.01f) { plane.hidden = YES; if (line == _manager.model.currentLine) [self hideTrails121]; return; }
    if(line==_manager.model.currentLine) {
        if(_wantFx){_wantFx=NO; [self refreshFx:slot];}
        BOOL hadMainTrail = (_wantTrail || (_aurora && !_aurora.hidden));
        if(_wantTrail || (_aurora && !_aurora.hidden)) {
            CATransform3D origin; float z=0;
            CGPoint to=CGPointMake(transform.m41,transform.m42);
            CGPoint from=CGPointZero;
            BOOL haveFrom=NO;
            if(!_trailSynthetic){
                BOOL ok=CGRectContainsPoint(_canvas.bounds,to) && CalenorWLProjectPlane(_trailOrigin,camera,_lastViewport,CGSizeMake(1,1),.001f,0,&origin,&z);
                if(ok) { from=CGPointMake(origin.m41,origin.m42); haveFrom=CGRectContainsPoint(_canvas.bounds,from); }
            }
            // 只有旧位置有效时才画换位拖尾；没有旧位置不凭空生成。
            if(haveFrom && CGRectContainsPoint(_canvas.bounds,to)) {
                if(_wantTrail) {
                    if(!_aurora){ _aurora=[CLNAurora layer]; [_canvas.layer insertSublayer:_aurora atIndex:0]; }
                    [_aurora beginAt:_lastFrameTime tint:_trailHue density:_trailStars lean:_performanceMode];
                }
                CGFloat pathLength=hypot(to.x-from.x,to.y-from.y);
                if (pathLength>22) {
                    CGFloat trim=MIN(.19,20/pathLength);
                    CGPoint gap=CGPointMake((to.x-from.x)*trim,(to.y-from.y)*trim);
                    from.x+=gap.x; from.y+=gap.y; to.x-=gap.x; to.y-=gap.y;
                }
                [_aurora sample:_lastFrameTime start:from end:to strength:_trailIntensity alpha:_trailAlpha length:_trailLength];
            } else _aurora.hidden=YES;
            _wantTrail=NO; _trailSynthetic=NO;
        }
        // 每一次在屏位置变化都用轻量跟随拖尾“跟过来”：相机转动/落位/随机位置刷新/参数重排等。
        BOOL mainStillVisible = (_aurora && !_aurora.hidden);
        CGPoint curPt = CGPointMake(transform.m41, transform.m42);
        if (CGRectContainsPoint(_canvas.bounds, curPt)) {
            if (mainStillVisible) {
                _lastCurrentPoint = curPt;
                _hasLastCurrentPoint = YES;
                _followTrailActive = NO;
                _auroraFollow.hidden = YES;
            } else if (_trailEnabled) {
                CGFloat move = _hasLastCurrentPoint ? hypot(curPt.x-_lastCurrentPoint.x, curPt.y-_lastCurrentPoint.y) : 0.0;
                double nowT = _lastFrameTime;
                if (_hasLastCurrentPoint && move > 1.2) {
                    if (!_auroraFollow) {
                        _auroraFollow = [CLNAurora layer];
                        if (_aurora && _aurora.superlayer == _canvas.layer) {
                            [_canvas.layer insertSublayer:_auroraFollow above:_aurora];
                        } else {
                            [_canvas.layer insertSublayer:_auroraFollow atIndex:0];
                        }
                    }
                    if (!_followTrailActive || nowT - _followTrailStart > 0.28) {
                        // 起点固定在本次移动起始点，尾迹随位置变化持续“拉长跟过来”，而不是每帧只剩一小段。
                        _followTrailFrom = _lastCurrentPoint;
                        _followTrailStart = nowT - 0.035;
                        [_auroraFollow beginAt:_followTrailStart tint:_trailHue density:MIN(12, _trailStars) lean:YES];
                        _followTrailActive = YES;
                    }
                    [_auroraFollow sample:nowT start:_followTrailFrom end:curPt strength:_trailIntensity alpha:_trailAlpha length:_trailLength];
                    _lastCurrentPoint = curPt;
                } else if (_followTrailActive) {
                    if (nowT - _followTrailStart > 0.30) {
                        _auroraFollow.hidden = YES;
                        _followTrailActive = NO;
                    } else {
                        [_auroraFollow sample:nowT start:_followTrailFrom end:_lastCurrentPoint strength:_trailIntensity alpha:_trailAlpha length:_trailLength];
                    }
                } else {
                    _lastCurrentPoint = curPt;
                }
                _hasLastCurrentPoint = YES;
            } else {
                _hasLastCurrentPoint = NO;
                _followTrailActive = NO;
                _auroraFollow.hidden = YES;
            }
        } else {
            _hasLastCurrentPoint = NO;
            _followTrailActive = NO;
            _auroraFollow.hidden = YES;
        }
    }
    if (!CATransform3DEqualToTransform(plane.layer.transform, transform)) plane.layer.transform = transform;
    if (fabsf(plane.layer.opacity - alpha) > .0001f) plane.layer.opacity = alpha;
    if (plane.hidden) plane.hidden = NO;
}

- (void)renderFrame:(CADisplayLink *)link {
    CalenorPerfRecordDisplayLink("world-lyrics");
    CGSize viewport = _canvas.bounds.size;
    if (viewport.width < 2 || viewport.height < 2) return;
    double now = CACurrentMediaTime();
    float dt = _lastFrameTime > 0 ? (float)fmin(0.10, now - _lastFrameTime) : (float)link.duration;
    _lastFrameTime = now;
    // 先取模型状态，判定本帧是否还需要抓相机（锁定稳态跳过 vm_read_overwrite + getter 链）。
    CalenorWorldLyricsModel *model = _manager.model;
    CalenorWorldLyricsLine *outgoing = model.previousLine;
    CalenorLyricFrameState frame = [_manager tickAtHostTime:now];
    CalenorWorldLyricsLine *current = model.currentLine;
    outgoing=model.previousLine; // tick may have released the old pool entry
    BOOL hadPrevious = outgoing != nil;

    // R109：始终世界锁定，投影只用防撕裂原始相机（不使用平滑/跟随相机）。
    BOOL skipGrab = NO;
    CalenorWLCamera camera = _lastCamera;
    uintptr_t world = _world, client = _client;
    CalenorGameCameraStatus status = CalenorGameCameraCopyRawCamera(&camera, &world, &client);
    if (status != CalenorGameCameraReady) {
        _renderDirty = YES;
        _cameraMissFrames++;
        _pendingWorld = 0;
        _pendingClient = 0;
        _identityConfirmFrames = 0;
        if (_cameraMissFrames >= CalenorWLMissFrameLimit) {
            [_manager.model clearPrevious];
            [self hideTrails121];
            // Do not re-anchor on transient failures. Only a confirmed identity change invalidates the anchor.
        }
    } else if (!skipGrab && (_world != world || _client != client)) {
        if (_pendingWorld != world || _pendingClient != client) {
            _pendingWorld = world;
            _pendingClient = client;
            _identityConfirmFrames = 1;
        } else {
            _identityConfirmFrames++;
        }
        if (_identityConfirmFrames >= CalenorWLIdentityConfirmLimit) {
            if (_world || _client) { [self cancelFx121]; _placedLine[0]=_placedLine[1]=nil; }
            _renderDirty = YES;
            _placement[0].placed = _placement[1].placed = NO;
            [_manager.model clearPrevious];
            _world = world;
            _client = client;
            _pendingWorld = 0;
            _pendingClient = 0;
            _identityConfirmFrames = 0;
        }
    } else if (!skipGrab) {
        _pendingWorld = 0;
        _pendingClient = 0;
        _identityConfirmFrames = 0;
    }
    if (status==CalenorGameCameraReady) {
        _cameraMissFrames=0;
        if (world!=_world || client!=_client) {
            _planes[0].hidden=_planes[1].hidden=YES;
            [self hideTrails121];
            _hasCamera=NO; _renderDirty=YES; return;
        }
        outgoing=model.previousLine; hadPrevious=outgoing!=nil;
    } else { _aurora.hidden=YES; _wantTrail=NO; }
    if (status != CalenorGameCameraReady) {
        _planes[0].hidden = _planes[1].hidden = YES;
        [self hideTrails121];
        _hasCamera = NO;
        // Await a world at 5 Hz, then restore the active render rate on the first valid sample.
        if (_link.preferredFramesPerSecond != 5) _link.preferredFramesPerSecond = 5;
        return;
    }
    NSInteger fps = _performanceMode ? 30 : 60;
    if (!_idleLowFps && _link.preferredFramesPerSecond != fps) _link.preferredFramesPerSecond = fps;
    // R90：撤掉 R84 的 eye-only 低通；世界锁定（follow=0）严格用原始相机逐帧投影，
    // 不对位置/旋转做任何平滑或预测，避免前行拖尾与转视角跟转。
    BOOL cameraChanged = !_hasCamera || memcmp(&_lastCamera, &camera, sizeof(camera)) != 0;
    _cameraChanged = cameraChanged;
    _lastCamera = camera;
    _hasCamera = YES;
    if (!CGSizeEqualToSize(viewport, _lastViewport)) {
        _lastViewport = viewport;
        _renderDirty = YES;
        CGFloat width = viewport.width >= viewport.height ? 510 : 390;
        if (_layoutWidth != width) { _layoutWidth = width; [self invalidateText]; }
    }
    BOOL settling = (current && _settling[current.slot]) || (outgoing && _settling[outgoing.slot]);
    BOOL animating = hadPrevious || frame.appear < 1 || _manager.breathPeriod > .01 ||
        (_aurora && !_aurora.hidden) || (_auroraFollow && !_auroraFollow.hidden) ||
        (current && _motionActive[current.slot]);
    BOOL idle = !cameraChanged && !_renderDirty && !settling && !animating;
    // R90：恢复 R84 前基线——静止稳态直接降到 5Hz 空轮询；一旦有活动立即回标称 30/60Hz。
    if (idle) {
        if (!_idleLowFps) { _idleLowFps = YES; _link.preferredFramesPerSecond = 30; }
    } else {
        if (_idleLowFps) { _idleLowFps = NO; _link.preferredFramesPerSecond = _performanceMode ? 30 : 60; }
    }
    if (idle) return;
    _frameDirty = _renderDirty;
    if (current && (_motionActive[current.slot] || (_aurora && !_aurora.hidden) || (_auroraFollow && !_auroraFollow.hidden))) _frameDirty=YES;
    _renderDirty = NO;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    // Mark only the unused/culled slots as hidden, leaving a steady line's backing store intact.
    if (outgoing) {
        _motionActive[outgoing.slot] = YES;
        float lift = _reduceMotion ? 0 : 0.15f + 0.18f * (1 - frame.prevFade);
        [self showLine:outgoing camera:camera dt:dt alpha:0.62f * frame.prevFade lift:lift breath:0];
    }
    for (NSUInteger i = 0; i < CalenorWLSlotCount; i++) {
        if ((!outgoing || outgoing.slot != i) && (!current || current.slot != i)) {
            _planes[i].hidden = YES;
            // 闲置槽位清掉遗留的运动活跃标记，否则下一帧 showLine 的静止早退门控会一直被旧值挡住。
            _motionActive[i] = NO;
        }
    }
    if (current) {
        _motionActive[current.slot] = frame.appear < 1.0f || frame.breath > 0.001f;
        float lift = _reduceMotion ? 0 : 0.06f * frame.breath - 0.12f * (1 - frame.appear);
        [self showLine:current camera:camera dt:dt alpha:frame.appear lift:lift breath:frame.breath];
        if(_planes[current.slot].hidden) _aurora.hidden=YES;
    }
    [CATransaction commit];
}

- (nullable NSString *)currentLineText { return _manager.model.currentLine.text; }
- (nullable NSString *)previousLineText { return _manager.model.previousLine.text; }

- (BOOL)linkActive { return _link != nil; }
- (NSInteger)currentFps { return _link ? (NSInteger)_link.preferredFramesPerSecond : 0; }

@end
