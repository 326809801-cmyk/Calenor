#import "CLNGlassView.h"
#import "CalenorPerfLog.h"
#import "CLNGlassBridge.h"

/// R40：双路液态玻璃。
/// · iOS 26+：走系统 UIGlassEffect（clear 档），真实折射/高光；自绘层只补一圈很淡的边光和投影；
/// · 低版本：系统 UltraThin 磨砂模糊 + 极薄染色 + 斜向高光/亮边/投影，模拟“很通透的磨砂玻璃”。
/// 全屏铺开时：系统玻璃保持单次全屏模糊（只动 transform，不逐帧重算）；
/// 低版本改用静态半透明玻璃纱（关闭全屏 UIVisualEffectView），避免全屏实时模糊的高开销。
@interface CLNGlassView ()
@property (nonatomic, readwrite, strong) UIView *contentView;
@end

@implementation CLNGlassView {
    UIVisualEffectView *_effectView;
    UIView *_tintView;
    CAGradientLayer *_fallbackVeil;
    CAGradientLayer *_sheenLayer;
    CAGradientLayer *_glintLayer;
    CAGradientLayer *_rimGradientLayer;
    CAShapeLayer *_rimShapeLayer;
    CALayer *_shadowLayer;
    BOOL _usesSystemGlass;
    BOOL _morphing;
    BOOL _expanded;
    BOOL _backdropSuppressed;
}

- (instancetype)initWithFrame:(CGRect)frame {
    CFAbsoluteTime __clnGlassT0 = CACurrentMediaTime();
    if ((self = [super initWithFrame:frame])) {
        _glassStrength = 1.0;
        _tintAlpha = 0.0; // R57：不压黑罩，透出背景；液态感靠系统玻璃+高光/折射

        UIVisualEffect *systemGlass = CLNSystemGlassEnabled ? CLNMakeSystemGlassEffectInteractive(YES, YES) : nil;
        _usesSystemGlass = systemGlass != nil;
        UIVisualEffect *effect = systemGlass ?: [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialLight]; // R124：低版本兜底也统一浅透，禁止深色厚糊

        _shadowLayer = [CALayer layer];
        _shadowLayer.backgroundColor = UIColor.clearColor.CGColor;
        // R57：大范围蓝紫环境色落地影（非纯黑硬阴影），让胶囊真正“浮”在画面上。
        _shadowLayer.shadowColor = [UIColor colorWithRed:0.29 green:0.33 blue:0.72 alpha:1.0].CGColor;
        _shadowLayer.shadowOpacity = 0.42;
        _shadowLayer.shadowRadius = 24;
        _shadowLayer.shadowOffset = CGSizeMake(0, 11);
        [self.layer addSublayer:_shadowLayer];

        _contentView = [[UIView alloc] initWithFrame:self.bounds];
        _contentView.clipsToBounds = YES;
        _contentView.layer.cornerCurve = kCACornerCurveContinuous;
        _contentView.userInteractionEnabled = NO;
        [self addSubview:_contentView];

        _effectView = [[UIVisualEffectView alloc] initWithEffect:effect];
        _effectView.frame = _contentView.bounds;
        _effectView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _effectView.userInteractionEnabled = NO;
        // 低版本：磨砂调薄一点，保持通透；再叠很薄的染色与高光，而不是一块灰板。
        _effectView.alpha = _usesSystemGlass ? 1.0 : 0.78;
        [_contentView addSubview:_effectView];

        _fallbackVeil = [CAGradientLayer layer];
        _fallbackVeil.startPoint = CGPointMake(0.5, 0.0);
        _fallbackVeil.endPoint = CGPointMake(0.5, 1.0);
        _fallbackVeil.colors = @[
            (id)[UIColor colorWithWhite:1.0 alpha:0.20].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.10].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.05].CGColor
        ];
        _fallbackVeil.hidden = YES;
        [_contentView.layer addSublayer:_fallbackVeil];

        _tintView = [[UIView alloc] initWithFrame:_contentView.bounds];
        _tintView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _tintView.userInteractionEnabled = NO;
        _tintView.backgroundColor = [UIColor colorWithWhite:0.0 alpha:_tintAlpha];
        [_contentView addSubview:_tintView];

        // 左上斜向高光：玻璃表面的柔光
        _sheenLayer = [CAGradientLayer layer];
        _sheenLayer.startPoint = CGPointMake(0.0, 0.0);
        _sheenLayer.endPoint = CGPointMake(0.82, 1.0);
        _sheenLayer.colors = @[
            (id)[UIColor colorWithWhite:1.0 alpha:0.30].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.10].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor
        ];
        _sheenLayer.locations = @[@0, @0.28, @0.62];
        [_contentView.layer addSublayer:_sheenLayer];

        // 左上聚光
        _glintLayer = [CAGradientLayer layer];
        _glintLayer.type = kCAGradientLayerRadial;
        _glintLayer.colors = @[
            (id)[UIColor colorWithWhite:1.0 alpha:0.24].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor
        ];
        [_contentView.layer addSublayer:_glintLayer];

        // 亮边：上亮、中间淡、下缘回亮
        _rimShapeLayer = [CAShapeLayer layer];
        _rimShapeLayer.fillColor = nil;
        _rimShapeLayer.strokeColor = UIColor.whiteColor.CGColor;
        _rimShapeLayer.lineWidth = 1.0;

        _rimGradientLayer = [CAGradientLayer layer];
        _rimGradientLayer.colors = @[
            (id)[UIColor colorWithWhite:1.0 alpha:_usesSystemGlass ? 0.54 : 0.86].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.06].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:_usesSystemGlass ? 0.18 : 0.40].CGColor
        ];
        _rimGradientLayer.locations = @[@0, @0.52, @1];
        _rimGradientLayer.startPoint = CGPointMake(0.5, 0);
        _rimGradientLayer.endPoint = CGPointMake(0.5, 1);
        _rimGradientLayer.mask = _rimShapeLayer;
        [_contentView.layer addSublayer:_rimGradientLayer];
    }
    CalenorPerfGlassRecord(CalenorGlassPhaseLaunchCreate, 6, CLNSystemGlassEnabled ? CalenorGlassNative : CalenorGlassBlurFallback, (CACurrentMediaTime() - __clnGlassT0) * 1000.0, frame.size.width, frame.size.height);
    return self;
}

- (void)setBackdropSuppressed:(BOOL)suppressed {
    _backdropSuppressed = suppressed;
    [self applyGlassPalette];
    [self setNeedsLayout];
}

- (void)applyGlassPalette {
    if (_backdropSuppressed) {
        _effectView.hidden = YES;
        _fallbackVeil.hidden = YES;
        _tintView.hidden = YES;
        _sheenLayer.hidden = YES;
        _glintLayer.hidden = YES;
        _rimGradientLayer.hidden = YES;
        return;
    }
    _effectView.hidden = NO;
    _tintView.hidden = NO;
    _sheenLayer.hidden = NO;
    _glintLayer.hidden = NO;
    _rimGradientLayer.hidden = NO;
    if (_expanded) {
        if (_usesSystemGlass) {
            // iOS 26 系统玻璃自己铺满全屏；不盖厚白纱，保持清透
            _fallbackVeil.hidden = YES;
            _effectView.alpha = 1.0;
            _sheenLayer.opacity = 0.12f;
            _glintLayer.opacity = 0.12f;
        } else {
            // 低版本：全屏铺开改用静态玻璃纱，关闭全屏实时模糊，避免高开销
            _fallbackVeil.hidden = NO;
            _effectView.alpha = 0.0;
            _sheenLayer.opacity = 0.55f;
            _glintLayer.opacity = 0.55f;
        }
    } else {
        _fallbackVeil.hidden = YES;
        _effectView.alpha = _usesSystemGlass ? 1.0 : (0.55 + 0.35 * MAX(0.0, MIN(1.0, _glassStrength > 0 ? _glassStrength : 1.0)));
        // R60：原生 UIGlassEffect 本身已有折射/高光，自绘 overlays 再压低，避免“贴图感”，保持高纯度通透。
        _sheenLayer.opacity = _usesSystemGlass ? 0.26f : 0.95f;
        _glintLayer.opacity = _usesSystemGlass ? 0.26f : 0.95f;
    }
    _tintView.backgroundColor = [UIColor colorWithWhite:0.0 alpha:_tintAlpha];
}

- (void)setCornerRadius:(CGFloat)cornerRadius {
    if (fabs(_cornerRadius - cornerRadius) < 0.01) { return; }
    _cornerRadius = cornerRadius;
    _contentView.layer.cornerRadius = cornerRadius;
    if (!_morphing) { [self setNeedsLayout]; }
}

- (void)setTintAlpha:(CGFloat)tintAlpha {
    _tintAlpha = tintAlpha;
    _tintView.backgroundColor = [UIColor colorWithWhite:0.0 alpha:tintAlpha];
}

- (void)setGlassStrength:(CGFloat)glassStrength {
    _glassStrength = glassStrength;
    [self applyGlassPalette];
}

- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    if ([super pointInside:point withEvent:event]) { return YES; }
    CGRect expanded = CGRectInset(self.bounds, -16.0, -16.0);
    return CGRectContainsPoint(expanded, point);
}

- (void)beginMorph {
    _morphing = YES;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _rimGradientLayer.opacity = 0;
    _shadowLayer.shadowOpacity = 0;
    [CATransaction commit];
}

- (void)endMorph {
    _morphing = NO;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _shadowLayer.shadowOpacity = _expanded ? 0 : 0.42;
    _rimGradientLayer.opacity = _expanded ? 0 : 1;
    [CATransaction commit];
    [self setNeedsLayout];
    [self layoutIfNeeded];
}

- (CGAffineTransform)adoptFullBounds:(CGRect)fullBounds
                       keepingVisual:(CGSize)visualSize
                       visualRadius:(CGFloat)visualRadius {
    CGFloat sx = visualSize.width / MAX(fullBounds.size.width, 1.0);
    CGFloat sy = visualSize.height / MAX(fullBounds.size.height, 1.0);
    CGFloat scale = MIN(sx, sy);
    _expanded = YES;
    [self applyGlassPalette];
    self.transform = CGAffineTransformIdentity;
    self.bounds = CGRectMake(0, 0, fullBounds.size.width, fullBounds.size.height);
    // 保留当前 center（按钮位置）：随后 caller 在动画块里把 center 移到屏幕中心，才是从按钮铺开；
    // 旧实现这里直接 center=屏幕中心，导致点击瞬间胶囊瞬移、铺开/波前环都从屏幕中心开始。
    self.cornerRadius = visualRadius / MAX(scale, 0.0001);
    self.transform = CGAffineTransformMakeScale(sx, sy);
    [self layoutIfNeeded];
    return self.transform;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect bounds = self.bounds;
    _contentView.frame = bounds;
    _effectView.frame = bounds;
    _shadowLayer.frame = bounds;
    _tintView.frame = bounds;
    _fallbackVeil.frame = bounds;
    _sheenLayer.frame = bounds;
    _glintLayer.frame = bounds;
    _glintLayer.startPoint = CGPointMake(0.18, 0.10);
    _glintLayer.endPoint = CGPointMake(0.18 + bounds.size.height * 0.62 / MAX(bounds.size.width, 1.0), 0.58);

    CGFloat radius = MIN(self.cornerRadius, CGRectGetHeight(bounds) * 0.5);
    if (!_expanded && !_morphing) {
        _shadowLayer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:bounds cornerRadius:radius].CGPath;
    }

    if (_backdropSuppressed) { _rimGradientLayer.opacity = 0; _rimShapeLayer.path = nil; return; }
    BOOL showEdges = !_expanded && !_morphing && bounds.size.height >= 6 && bounds.size.width >= 6;
    _rimGradientLayer.opacity = showEdges ? 1 : 0;
    if (!showEdges) {
        _rimShapeLayer.path = nil;
        return;
    }
    CGFloat rimInset = 0.6;
    _rimShapeLayer.frame = bounds;
    _rimGradientLayer.frame = bounds;
    CGRect rimRect = CGRectInset(bounds, rimInset, rimInset);
    _rimShapeLayer.path = [UIBezierPath bezierPathWithRoundedRect:rimRect
                                                     cornerRadius:MAX(0, radius - rimInset)].CGPath;
}

@end
