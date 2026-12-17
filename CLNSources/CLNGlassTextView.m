#import "CLNGlassTextView.h"
#import "CalenorPerfLog.h"
#import "CLNGlassBridge.h"
#import <CoreImage/CoreImage.h>

static CIContext *CLNGlassCIContext(void) {
    static CIContext *context;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ context = [CIContext contextWithOptions:nil]; });
    return context;
}

static const CGFloat CLNShadowPadding = 24;

@interface CLNGlassTextView ()
@property (nonatomic, copy) NSString *text;
@property (nonatomic, strong) UIFont *font;
@end

@implementation CLNGlassTextView {
    UIView *_contentView;
    UIVisualEffectView *_effectView;
    UIView *_tintView;
    UIImageView *_overlayView;
    CAGradientLayer *_sheenLayer;
    CALayer *_maskLayer;
    CALayer *_decorMaskLayer;
    CALayer *_shadowLayer;
    BOOL _usesSystemGlass;
    CGPoint _inkOrigin;
    CGRect _renderedBounds;
    CGFloat _renderedScale;
}

#pragma mark - 尺寸

+ (CGRect)inkRectForText:(NSString *)text font:(UIFont *)font {
    return [text boundingRectWithSize:CGSizeMake(CGFLOAT_MAX, CGFLOAT_MAX)
                              options:NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingUsesFontLeading
                           attributes:@{ NSFontAttributeName: font }
                              context:nil];
}

+ (CGSize)inkSizeForText:(NSString *)text font:(UIFont *)font {
    CGRect rect = [self inkRectForText:text font:font];
    return CGSizeMake(ceil(rect.size.width), ceil(rect.size.height));
}

#pragma mark - 生命周期

- (instancetype)initWithText:(NSString *)text font:(UIFont *)font {
    CFAbsoluteTime __clnTxtT0 = CACurrentMediaTime();
    if ((self = [super initWithFrame:CGRectZero])) {
        _text = [text copy];
        _font = font;

        // R71：字标改用 Regular 档原生液态玻璃（更有玻璃体/折射与高光，Clear 在字形蒙版里太透太平），
        // 再叠更强的镜面高光/棱彩边/内阴影，解决左上角标“没有液态感”。
        UIVisualEffect *systemGlass = CLNMakeSystemGlassEffectInteractive(NO, YES);
        _usesSystemGlass = systemGlass != nil;
        UIVisualEffect *effect = systemGlass ?: [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialLight];

        self.userInteractionEnabled = NO;

        // R76：根因修复——之前把 UIGlassEffect 放在「被字形蒙版的父视图」里，系统 backdrop 采样被祖先蒙版截断，
        // 字标只剩平面灰字（怎么接 API 都没液态感）。现在把 _effectView 直接挂到未蒙版的 self 上，
        // 只对 _effectView.layer 本身做字形蒙版；高光/染色/阴影层另用 _decorMaskLayer，保证原生折射真正生效。
        _maskLayer = [CALayer layer];
        _decorMaskLayer = [CALayer layer];
        _contentView = [[UIView alloc] initWithFrame:self.bounds];
        _contentView.userInteractionEnabled = NO;
        _contentView.layer.mask = _decorMaskLayer;
        [self addSubview:_contentView];

        _effectView = [[UIVisualEffectView alloc] initWithEffect:effect];
        _effectView.alpha = _usesSystemGlass ? 1.0 : 0.42;
        _effectView.frame = self.bounds;
        _effectView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _effectView.userInteractionEnabled = NO;
        _effectView.layer.mask = _maskLayer;
        [self addSubview:_effectView];
        [self bringSubviewToFront:_contentView];

        _tintView = [[UIView alloc] initWithFrame:_contentView.bounds];
        _tintView.backgroundColor = [UIColor colorWithWhite:1.0 alpha:_usesSystemGlass ? 0.085 : 0.10];
        _tintView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _tintView.userInteractionEnabled = NO;
        [_contentView addSubview:_tintView];

        // 高光 / 泛光 / 厚度：只在尺寸变化时烘焙一次
        _overlayView = [[UIImageView alloc] initWithFrame:_contentView.bounds];
        _overlayView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _overlayView.userInteractionEnabled = NO;
        // 系统玻璃自带高光，叠加的收一半
        _overlayView.alpha = _usesSystemGlass ? 0.74 : 1.0; // R71：强化镜面边/棱彩/厚度，让液态字标有真实玻璃体
        [_contentView addSubview:_overlayView];

        // 一道从左扫到右的斜向高光
        _sheenLayer = [CAGradientLayer layer];
        _sheenLayer.colors = @[
            (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.6].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor
        ];
        _sheenLayer.locations = @[@0, @0.5, @1];
        _sheenLayer.startPoint = CGPointMake(0, 0.15);
        _sheenLayer.endPoint = CGPointMake(1, 0.85);
        _sheenLayer.opacity = 0;
        [_contentView.layer addSublayer:_sheenLayer];

        _shadowLayer = [CALayer layer];
        [self.layer insertSublayer:_shadowLayer atIndex:0];

        _inkOrigin = [[self class] inkRectForText:_text font:_font].origin;
    }
    CalenorPerfGlassRecord(CalenorGlassPhaseLaunchCreate, 6, CalenorGlassNative, (CACurrentMediaTime() - __clnTxtT0) * 1000.0, 0, 0);
    return self;
}

- (void)setText:(NSString *)text font:(UIFont *)font {
    if ([text isEqualToString:self.text] && [font isEqual:self.font]) { return; }
    self.text = text;
    self.font = font;
    _inkOrigin = [[self class] inkRectForText:text font:font].origin;
    _renderedBounds = CGRectZero;
    [self setNeedsLayout];
}

#pragma mark - 高光扫过

- (void)playSheen {
    CGFloat width = CGRectGetWidth(self.bounds);
    if (width <= 0) { return; }
    CGFloat band = width * 0.5;
    _sheenLayer.frame = CGRectMake(-band, -CGRectGetHeight(self.bounds) * 0.2,
                                   band, CGRectGetHeight(self.bounds) * 1.4);

    CABasicAnimation *animation = [CABasicAnimation animationWithKeyPath:@"transform.translation.x"];
    animation.fromValue = @0;
    animation.toValue = @(width + band * 2);
    animation.duration = 0.95;
    animation.beginTime = CACurrentMediaTime() + 0.08;
    animation.fillMode = kCAFillModeBackwards;
    animation.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];

    [CATransaction begin];
    [CATransaction setCompletionBlock:^{
        self->_sheenLayer.opacity = 0;
    }];
    _sheenLayer.opacity = 1;
    [_sheenLayer addAnimation:animation forKey:@"sheen"];
    [CATransaction commit];
}

#pragma mark - 布局

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect bounds = self.bounds;
    if (bounds.size.width <= 0 || bounds.size.height <= 0) { return; }
    _contentView.frame = bounds;
    _effectView.frame = bounds;
    _tintView.frame = bounds;
    _overlayView.frame = bounds;
    _maskLayer.frame = bounds;
    _decorMaskLayer.frame = bounds;

    CGFloat scale = self.window.screen.scale ?: UIScreen.mainScreen.scale;
    if (_renderedScale == scale && CGRectEqualToRect(_renderedBounds, bounds)) { return; }
    _renderedScale = scale;
    _renderedBounds = bounds;

    [self rebuildMaskWithScale:scale];
    [self rebuildOverlayWithScale:scale];
    [self rebuildShadowWithScale:scale];
}

- (void)rebuildMaskWithScale:(CGFloat)scale {
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = scale;
    format.opaque = NO;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:self.bounds.size format:format];
    UIImage *image = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        [self.text drawAtPoint:CGPointMake(-self->_inkOrigin.x, -self->_inkOrigin.y)
                withAttributes:@{ NSFontAttributeName: self.font,
                                  NSForegroundColorAttributeName: UIColor.whiteColor }];
    }];
    _maskLayer.contentsScale = scale;
    _maskLayer.contents = (__bridge id)image.CGImage;
    _decorMaskLayer.contentsScale = scale;
    _decorMaskLayer.contents = (__bridge id)image.CGImage;
}

/// 高光边：字减去“挪开一点的字”，剩下的就是朝着那个方向的那条边
- (UIImage *)rimImageWithOffset:(CGPoint)offset
                          color:(UIColor *)color
                         format:(UIGraphicsImageRendererFormat *)format {
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:self.bounds.size format:format];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        NSDictionary *attributes = @{ NSFontAttributeName: self.font, NSForegroundColorAttributeName: color };
        [self.text drawAtPoint:CGPointMake(-self->_inkOrigin.x, -self->_inkOrigin.y) withAttributes:attributes];
        CGContextSetBlendMode(context.CGContext, kCGBlendModeDestinationOut);
        [self.text drawAtPoint:CGPointMake(offset.x - self->_inkOrigin.x, offset.y - self->_inkOrigin.y)
                withAttributes:attributes];
    }];
}

- (void)rebuildOverlayWithScale:(CGFloat)scale {
    CGSize size = self.bounds.size;
    CGRect full = CGRectMake(0, 0, size.width, size.height);
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = scale;
    format.opaque = NO;

    CGFloat edge = MAX(1.5, self.font.pointSize * 0.028);
    UIImage *rimTopLeft = [self rimImageWithOffset:CGPointMake(edge, edge) color:UIColor.whiteColor format:format];
    UIImage *rimBottomRight = [self rimImageWithOffset:CGPointMake(-edge, -edge) color:UIColor.whiteColor format:format];
    UIImage *rimPrism = [self rimImageWithOffset:CGPointMake(edge * 0.55, -edge * 0.65)
                                           color:[UIColor colorWithRed:0.72 green:0.88 blue:1.0 alpha:0.9]
                                          format:format];
    UIImage *rimWarm = [self rimImageWithOffset:CGPointMake(-edge * 0.55, edge * 0.65)
                                          color:[UIColor colorWithRed:1.0 green:0.80 blue:0.90 alpha:0.85]
                                         format:format];
    UIImage *bevel = [self rimImageWithOffset:CGPointMake(-edge * 1.9, -edge * 1.9)
                                        color:[UIColor colorWithWhite:0.0 alpha:0.20]
                                       format:format];

    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:format];
    UIImage *image = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        CGContextRef cg = context.CGContext;

        // 上亮下暗带一点冷/暖折光：顶部白高光、底部微蓝粉，玻璃有体积与厚度
        CGFloat components[12] = { 1, 1, 1, 0.26, 1, 1, 1, 0.03, 0.78, 0.86, 1.0, 0.16 };
        CGFloat locations[3] = { 0, 0.52, 1.0 };
        CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
        CGGradientRef gradient = CGGradientCreateWithColorComponents(space, components, locations, 3);
        CGContextDrawLinearGradient(cg, gradient, CGPointZero, CGPointMake(0, size.height), 0);
        CGGradientRelease(gradient);
        CGColorSpaceRelease(space);

        // 右下内侧压一点暗，显出玻璃的厚度
        CGContextSaveGState(cg);
        CGContextSetShadowWithColor(cg, CGSizeZero, self.font.pointSize * 0.03,
                                    [UIColor colorWithWhite:0.0 alpha:0.42].CGColor);
        [bevel drawInRect:full];
        CGContextRestoreGState(cg);

        // 泛光：把左上那条高光模糊后晕开（更亮，液态玻璃边缘的光晕）
        CGContextSaveGState(cg);
        CGContextSetShadowWithColor(cg, CGSizeZero, self.font.pointSize * 0.065,
                                    [UIColor colorWithWhite:1.0 alpha:0.80].CGColor);
        [rimTopLeft drawInRect:full];
        CGContextRestoreGState(cg);

        // 棱彩折射边：冷蓝 + 暖粉两条错位细边，制造液态玻璃的色散
        [rimPrism drawInRect:full blendMode:kCGBlendModeNormal alpha:0.42];
        [rimWarm drawInRect:full blendMode:kCGBlendModeNormal alpha:0.34];

        // 锐利的高光边：左上强，右下弱
        [rimTopLeft drawInRect:full blendMode:kCGBlendModeNormal alpha:1.0];
        [rimBottomRight drawInRect:full blendMode:kCGBlendModeNormal alpha:0.46];
    }];
    _overlayView.image = image;
}

- (void)rebuildShadowWithScale:(CGFloat)scale {
    CGFloat pad = CLNShadowPadding;
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = scale;
    format.opaque = NO;
    CGSize size = CGSizeMake(CGRectGetWidth(self.bounds) + pad * 2, CGRectGetHeight(self.bounds) + pad * 2);
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:format];
    UIImage *image = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        [self.text drawAtPoint:CGPointMake(pad - self->_inkOrigin.x, pad - self->_inkOrigin.y)
                withAttributes:@{ NSFontAttributeName: self.font,
                                  NSForegroundColorAttributeName: UIColor.blackColor }];
    }];
    if (!image.CGImage) { return; }

    CIImage *input = [CIImage imageWithCGImage:image.CGImage];
    CIImage *blurred = [[input imageByClampingToExtent]
        imageByApplyingFilter:@"CIGaussianBlur"
           withInputParameters:@{ kCIInputRadiusKey: @(7 * scale) }];
    blurred = [blurred imageByCroppingToRect:input.extent];
    CGImageRef output = [CLNGlassCIContext() createCGImage:blurred fromRect:input.extent];
    if (!output) { return; }

    _shadowLayer.contents = (__bridge_transfer id)output;
    _shadowLayer.opacity = 0.44;
    _shadowLayer.frame = CGRectOffset(CGRectInset(self.bounds, -pad, -pad), 0, 3);
}

@end
