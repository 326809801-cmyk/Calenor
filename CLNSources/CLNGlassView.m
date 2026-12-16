#import "CLNGlassView.h"

/// R39：轻量自绘液态玻璃。
/// 旧实现每个胶囊/全屏铺开都创建 UIVisualEffectView（系统玻璃 / UIBlurEffect）+ 多层 CAShapeLayer，
/// 在 4K 视频上全屏放大时模糊链路开销很大，而且部分系统版本上系统玻璃会退化成灰白板，不像液态玻璃。
/// 现在只用几层静态 CAGradientLayer / CAShapeLayer：
///   · 烟熏半透明底（上亮下暗）——背景透出来但文字有对比度
///   · 左上斜向高光 + 顶部内反射 + 底部回光
///   · 亮边渐变描边（上亮、中淡、下回亮）+ 柔和投影
/// 全屏铺开时只改 transform 与一组渐变色，不重建路径、不做实时模糊。
@interface CLNGlassView ()
@property (nonatomic, readwrite, strong) UIView *contentView;
@end

@implementation CLNGlassView {
    CAGradientLayer *_baseLayer;
    CAGradientLayer *_sheenLayer;
    CAGradientLayer *_glintLayer;
    CAGradientLayer *_rimGradientLayer;
    CAShapeLayer *_rimShapeLayer;
    CALayer *_shadowLayer;
    UIView *_tintView;
    BOOL _morphing;
    BOOL _expanded;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        _glassStrength = 1.0;
        _tintAlpha = 0.0;

        _shadowLayer = [CALayer layer];
        _shadowLayer.backgroundColor = UIColor.clearColor.CGColor;
        _shadowLayer.shadowColor = UIColor.blackColor.CGColor;
        _shadowLayer.shadowOpacity = 0.34;
        _shadowLayer.shadowRadius = 16;
        _shadowLayer.shadowOffset = CGSizeMake(0, 8);
        [self.layer addSublayer:_shadowLayer];

        _contentView = [[UIView alloc] initWithFrame:self.bounds];
        _contentView.clipsToBounds = YES;
        _contentView.layer.cornerCurve = kCACornerCurveContinuous;
        _contentView.userInteractionEnabled = NO;
        [self addSubview:_contentView];

        _baseLayer = [CAGradientLayer layer];
        _baseLayer.startPoint = CGPointMake(0.5, 0.0);
        _baseLayer.endPoint = CGPointMake(0.5, 1.0);
        _baseLayer.locations = @[@0, @0.48, @1];
        [_contentView.layer addSublayer:_baseLayer];

        _tintView = [[UIView alloc] initWithFrame:_contentView.bounds];
        _tintView.userInteractionEnabled = NO;
        _tintView.backgroundColor = UIColor.clearColor;
        [_contentView addSubview:_tintView];

        // 左上角斜向高光：像玻璃表面的一层柔光
        _sheenLayer = [CAGradientLayer layer];
        _sheenLayer.startPoint = CGPointMake(0.0, 0.0);
        _sheenLayer.endPoint = CGPointMake(0.80, 1.0);
        _sheenLayer.colors = @[
            (id)[UIColor colorWithWhite:1.0 alpha:0.30].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.10].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor
        ];
        _sheenLayer.locations = @[@0, @0.28, @0.62];
        [_contentView.layer addSublayer:_sheenLayer];

        // 左上一点聚光
        _glintLayer = [CAGradientLayer layer];
        _glintLayer.type = kCAGradientLayerRadial;
        _glintLayer.colors = @[
            (id)[UIColor colorWithWhite:1.0 alpha:0.26].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor
        ];
        [_contentView.layer addSublayer:_glintLayer];

        // 亮边：上亮、中间几乎消失、下缘回亮
        _rimShapeLayer = [CAShapeLayer layer];
        _rimShapeLayer.fillColor = nil;
        _rimShapeLayer.strokeColor = UIColor.whiteColor.CGColor;
        _rimShapeLayer.lineWidth = 1.0;

        _rimGradientLayer = [CAGradientLayer layer];
        _rimGradientLayer.colors = @[
            (id)[UIColor colorWithWhite:1.0 alpha:0.86].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.10].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.40].CGColor
        ];
        _rimGradientLayer.locations = @[@0, @0.52, @1];
        _rimGradientLayer.startPoint = CGPointMake(0.5, 0);
        _rimGradientLayer.endPoint = CGPointMake(0.5, 1);
        _rimGradientLayer.mask = _rimShapeLayer;
        [_contentView.layer addSublayer:_rimGradientLayer];

        [self applyGlassPalette];
    }
    return self;
}

- (void)applyGlassPalette {
    CGFloat strength = MAX(0.30, MIN(1.0, _glassStrength > 0 ? _glassStrength : 1.0));
    if (_expanded) {
        // 铺开状态：一层明亮、通透的暖白玻璃纱，不压黑游戏画面
        _baseLayer.colors = @[
            (id)[UIColor colorWithWhite:1.0 alpha:0.34 * strength].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.16 * strength].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.08 * strength].CGColor
        ];
        _sheenLayer.opacity = 0.55f;
        _glintLayer.opacity = 0.65f;
    } else {
        // 胶囊状态：烟熏玻璃，背景透出来，白字清晰
        _baseLayer.colors = @[
            (id)[UIColor colorWithWhite:1.0 alpha:0.22 * strength].CGColor,
            (id)[UIColor colorWithWhite:0.0 alpha:0.18 * strength].CGColor,
            (id)[UIColor colorWithWhite:0.0 alpha:0.34 * strength].CGColor
        ];
        _sheenLayer.opacity = 1.0f;
        _glintLayer.opacity = 1.0f;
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
    _shadowLayer.shadowOpacity = _expanded ? 0 : 0.34;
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
    self.center = CGPointMake(CGRectGetMidX(fullBounds), CGRectGetMidY(fullBounds));
    self.cornerRadius = visualRadius / MAX(scale, 0.0001);
    self.transform = CGAffineTransformMakeScale(sx, sy);
    [self layoutIfNeeded];
    return self.transform;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect bounds = self.bounds;
    _contentView.frame = bounds;
    _shadowLayer.frame = bounds;
    _baseLayer.frame = bounds;
    _tintView.frame = bounds;
    _sheenLayer.frame = bounds;
    _glintLayer.frame = bounds;
    _glintLayer.startPoint = CGPointMake(0.18, 0.10);
    _glintLayer.endPoint = CGPointMake(0.18 + bounds.size.height * 0.62 / MAX(bounds.size.width, 1.0), 0.58);

    CGFloat radius = MIN(self.cornerRadius, CGRectGetHeight(bounds) * 0.5);
    if (!_expanded && !_morphing) {
        _shadowLayer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:bounds cornerRadius:radius].CGPath;
    }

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
