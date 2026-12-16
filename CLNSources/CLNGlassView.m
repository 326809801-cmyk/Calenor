#import "CLNGlassView.h"
#import "CLNGlassBridge.h"

@interface CLNGlassView ()
@property (nonatomic, readwrite, strong) UIView *contentView;
@end

@implementation CLNGlassView {
    UIVisualEffectView *_effectView;
    UIView *_tintView;
    CAGradientLayer *_liftLayer;
    CAGradientLayer *_glintLayer;
    NSArray<CAShapeLayer *> *_glowLayers;
    CAGradientLayer *_rimGradientLayer;
    CAShapeLayer *_rimShapeLayer;
    CALayer *_shadowLayer;
    BOOL _usesSystemGlass;
    BOOL _morphing;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        UIVisualEffect *systemGlass = CLNMakeSystemGlassEffect(YES);
        _usesSystemGlass = systemGlass != nil;
        UIVisualEffect *effect = systemGlass ?: [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialLight];

        _contentView = [[UIView alloc] initWithFrame:self.bounds];
        _contentView.clipsToBounds = YES;
        _contentView.layer.cornerCurve = kCACornerCurveContinuous;
        _contentView.userInteractionEnabled = NO;
        [self addSubview:_contentView];

        _effectView = [[UIVisualEffectView alloc] initWithEffect:effect];
        _effectView.frame = _contentView.bounds;
        _effectView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        // 内部模糊/特效层一律不接收触控：只有最外层 capsule（UIControl）可交互
        _effectView.userInteractionEnabled = NO;
        // 低版本的自绘玻璃把模糊调淡，贴近系统 clear 档的通透感
        _effectView.alpha = _usesSystemGlass ? 1.0 : 0.42;
        [_contentView addSubview:_effectView];

        _tintView = [[UIView alloc] initWithFrame:_contentView.bounds];
        _tintView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _tintView.userInteractionEnabled = NO;
        // 系统玻璃自带色阶和厚度，再罩一层白就会把它压成灰板
        _tintView.hidden = _usesSystemGlass;
        [_contentView addSubview:_tintView];

        // 内部提亮：顶部亮、往下淡、底部再回一点
        _liftLayer = [CAGradientLayer layer];
        _liftLayer.colors = @[
            (id)[UIColor colorWithWhite:1.0 alpha:0.10].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.02].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.05].CGColor
        ];
        _liftLayer.locations = @[@0, @0.6, @1];
        _liftLayer.startPoint = CGPointMake(0.5, 0);
        _liftLayer.endPoint = CGPointMake(0.5, 1);
        [_contentView.layer addSublayer:_liftLayer];

        // 左上角一点柔和的反光
        _glintLayer = [CAGradientLayer layer];
        _glintLayer.type = kCAGradientLayerRadial;
        _glintLayer.colors = @[
            (id)[UIColor colorWithWhite:1.0 alpha:0.10].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor
        ];
        [_contentView.layer addSublayer:_glintLayer];

        // 泛光：三条由窄到宽的细线叠在一起，边缘最亮、往里渐淡
        NSMutableArray *glows = [NSMutableArray array];
        NSArray *widths = @[@2, @5, @10];
        NSArray *alphas = @[@0.16, @0.10, @0.06];
        for (NSUInteger i = 0; i < widths.count; i++) {
            CAShapeLayer *layer = [CAShapeLayer layer];
            layer.fillColor = nil;
            layer.lineWidth = [widths[i] doubleValue];
            layer.strokeColor = [UIColor colorWithWhite:1.0 alpha:[alphas[i] doubleValue]].CGColor;
            [_contentView.layer addSublayer:layer];
            [glows addObject:layer];
        }
        _glowLayers = glows;

        // 高光：一条很细的线，上亮、中间几乎消失、下缘再亮一点
        _rimShapeLayer = [CAShapeLayer layer];
        _rimShapeLayer.fillColor = nil;
        _rimShapeLayer.strokeColor = UIColor.whiteColor.CGColor;
        _rimShapeLayer.lineWidth = 1.0;

        _rimGradientLayer = [CAGradientLayer layer];
        _rimGradientLayer.colors = @[
            (id)[UIColor colorWithWhite:1.0 alpha:0.78].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.05].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.30].CGColor
        ];
        _rimGradientLayer.locations = @[@0, @0.5, @1];
        _rimGradientLayer.startPoint = CGPointMake(0.5, 0);
        _rimGradientLayer.endPoint = CGPointMake(0.5, 1);
        _rimGradientLayer.mask = _rimShapeLayer;
        [_contentView.layer addSublayer:_rimGradientLayer];

        _shadowLayer = [CALayer layer];
        // 只用它投影：底色必须透明，否则黑色会透过玻璃显出来
        _shadowLayer.backgroundColor = UIColor.clearColor.CGColor;
        _shadowLayer.shadowColor = UIColor.blackColor.CGColor;
        _shadowLayer.shadowOpacity = 0.30;
        _shadowLayer.shadowRadius = 16;
        _shadowLayer.shadowOffset = CGSizeMake(0, 7);
        [self.layer insertSublayer:_shadowLayer atIndex:0];
    }
    return self;
}

/// 命中区外扩 16pt：视觉胶囊不大，手指容易按偏；外扩热区保证「差不多点到」就能触发。
/// 外扩只放大命中范围，不改变视觉边框。
- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    if ([super pointInside:point withEvent:event]) { return YES; }
    CGRect expanded = CGRectInset(self.bounds, -16.0, -16.0);
    return CGRectContainsPoint(expanded, point);
}

- (void)setCornerRadius:(CGFloat)cornerRadius {
    if (_cornerRadius == cornerRadius) { return; }
    _cornerRadius = cornerRadius;
    // 圆角是 CALayer 属性，直接改由 GPU 裁剪，不重建任何路径。
    self.contentView.layer.cornerRadius = cornerRadius;
    // 变形动画期间不重建 5 条贝塞尔路径（那是 CPU 活，每帧一次就会掉帧），
    // 等动画结束再统一重建一次。
    if (_morphing) { return; }
    [self setNeedsLayout];
}

- (void)setTintAlpha:(CGFloat)tintAlpha {
    _tintAlpha = tintAlpha;
    _tintView.backgroundColor = [UIColor colorWithWhite:0.0 alpha:tintAlpha];
}

- (void)setGlassStrength:(CGFloat)glassStrength {
    _glassStrength = glassStrength;
    _effectView.alpha = _usesSystemGlass ? 1.0 : glassStrength * 0.84;
}

#pragma mark - 变形动画支持

/// 开始变形：藏掉边缘细节层。这些层是 CAShapeLayer，动画中每帧重建路径很不划算，
/// 而且系统玻璃本身在放大过程中会自带高光，藏掉几乎看不出来。
- (void)beginMorph {
    _morphing = YES;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    for (CAShapeLayer *layer in _glowLayers) { layer.opacity = 0; }
    _rimGradientLayer.opacity = 0;
    _shadowLayer.shadowOpacity = 0;
    [CATransaction commit];
}

- (void)endMorph {
    _morphing = NO;
    [self setNeedsLayout];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _shadowLayer.shadowOpacity = 0.30;
    [CATransaction commit];
    [self layoutIfNeeded];
}

/// 把"看起来只有 visualSize 那么大"的玻璃瞬间换成全屏尺寸 + 反向缩放。
/// 关键点：bounds 只在这一次改变，动画全程只动 transform，
/// UIVisualEffectView 就只模糊一次，不再每帧重算。
- (CGAffineTransform)adoptFullBounds:(CGRect)fullBounds
                       keepingVisual:(CGSize)visualSize
                       visualRadius:(CGFloat)visualRadius {
    CGFloat sx = visualSize.width / MAX(fullBounds.size.width, 1.0);
    CGFloat sy = visualSize.height / MAX(fullBounds.size.height, 1.0);
    CGFloat scale = MIN(sx, sy);

    self.transform = CGAffineTransformIdentity;
    self.bounds = CGRectMake(0, 0, fullBounds.size.width, fullBounds.size.height);
    self.center = CGPointMake(CGRectGetMidX(fullBounds), CGRectGetMidY(fullBounds));
    // 补偿缩放：全屏下的圆角要除回 scale，缩放后视觉圆角才等于 visualRadius
    self.cornerRadius = visualRadius / MAX(scale, 0.0001);
    self.transform = CGAffineTransformMakeScale(sx, sy);
    [self layoutIfNeeded];
    return self.transform;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect bounds = self.bounds;
    self.contentView.frame = bounds;
    _shadowLayer.frame = bounds;
    _liftLayer.frame = bounds;
    _glintLayer.frame = bounds;
    _glintLayer.startPoint = CGPointMake(0.16, 0.10);
    _glintLayer.endPoint = CGPointMake(0.16 + bounds.size.height * 0.75 / MAX(bounds.size.width, 1.0),
                                       0.10 + 0.42);

    CGFloat radius = MIN(self.cornerRadius, CGRectGetHeight(bounds) * 0.5);
    _shadowLayer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:bounds cornerRadius:radius].CGPath;

    // 细到一条线的时候（收场最后那一下）不画高光，免得路径退化
    BOOL showEdges = bounds.size.height >= 6 && bounds.size.width >= 6;
    // 系统玻璃自己就有折射和高光，所有自绘装饰层全部关掉，
    // 否则叠上去就变成一块发灰的板子，这就是之前"一点液态感都没有"的原因
    float edgeOpacity = (_usesSystemGlass || !showEdges) ? 0.0f : 1.0f;
    if (_morphing) { edgeOpacity = 0; }
    _rimGradientLayer.opacity = edgeOpacity;
    for (CAShapeLayer *layer in _glowLayers) { layer.opacity = edgeOpacity; }
    _liftLayer.opacity = _usesSystemGlass ? 0 : 1;
    _glintLayer.opacity = _usesSystemGlass ? 0 : 1;
    if (!showEdges) { return; }

    for (CAShapeLayer *layer in _glowLayers) {
        layer.frame = bounds;
        CGFloat inset = layer.lineWidth * 0.5;
        CGRect rect = CGRectInset(bounds, inset, inset);
        layer.path = [UIBezierPath bezierPathWithRoundedRect:rect
                                                cornerRadius:MAX(0, radius - inset)].CGPath;
    }
    CGFloat rimInset = 0.6;
    // mask 层必须有和渐变一样的 bounds，否则遮罩是空的，高光边整条画不出来
    _rimShapeLayer.frame = bounds;
    CGRect rimRect = CGRectInset(bounds, rimInset, rimInset);
    _rimShapeLayer.path = [UIBezierPath bezierPathWithRoundedRect:rimRect
                                                     cornerRadius:MAX(0, radius - rimInset)].CGPath;
    _rimGradientLayer.frame = bounds;
}

@end

