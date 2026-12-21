#import "CLNGlassTextView.h"
#import "CalenorPerfLog.h"
#import "CLNGlassBridge.h"
#import <CoreImage/CoreImage.h>
#import <math.h>
#import <stdlib.h>
#import <string.h>

static CIContext *CLNGlassCIContext(void) {
    static CIContext *context;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ context = [CIContext contextWithOptions:nil]; });
    return context;
}

static const CGFloat CLNShadowPadding = 24;
// R107：用户「字标字体稍微宽一点点」——水平拉伸 4%，蒙版/受光/投影同一绘制口径，避免裁边/错位。
static const CGFloat CLNWordmarkWidthScale = 1.04;

// R88：轻量可分离盒式模糊（滑窗 O(N)，只在布局时跑一次，不进渲染循环）。
static void CLNBoxPassH(const float *src, float *dst, size_t w, size_t h, int k) {
    float win = (float)(2 * k + 1);
    for (size_t y = 0; y < h; y++) {
        const float *row = src + y * w;
        float *out = dst + y * w;
        float sum = 0.0f;
        for (int j = -k; j <= k; j++) {
            long xx = j < 0 ? 0 : (j >= (long)w ? (long)w - 1 : j);
            sum += row[xx];
        }
        for (size_t x = 0; x < w; x++) {
            out[x] = sum / win;
            long sub = (long)x - k;
            if (sub < 0) sub = 0;
            long add = (long)x + k + 1;
            if (add >= (long)w) add = (long)w - 1;
            sum += row[add] - row[sub];
        }
    }
}

static void CLNBoxPassV(const float *src, float *dst, size_t w, size_t h, int k) {
    float win = (float)(2 * k + 1);
    for (size_t x = 0; x < w; x++) {
        float sum = 0.0f;
        for (int j = -k; j <= k; j++) {
            long yy = j < 0 ? 0 : (j >= (long)h ? (long)h - 1 : j);
            sum += src[(size_t)yy * w + x];
        }
        for (size_t y = 0; y < h; y++) {
            dst[y * w + x] = sum / win;
            long sub = (long)y - k;
            if (sub < 0) sub = 0;
            long add = (long)y + k + 1;
            if (add >= (long)h) add = (long)h - 1;
            sum += src[(size_t)add * w + x] - src[(size_t)sub * w + x];
        }
    }
}

// 两轮盒式模糊近似高斯；sigma 为预览调参口径的等效半径。
static void CLNBlurMask(const float *src, float *dst, float *tmp,
                        size_t w, size_t h, float sigma) {
    int k = (int)lroundf(sigma * 1.15f);
    if (k < 1) k = 1;
    if (k > 20) k = 20;
    CLNBoxPassH(src, tmp, w, h, k);
    CLNBoxPassV(tmp, dst, w, h, k);
    CLNBoxPassH(dst, tmp, w, h, k);
    CLNBoxPassV(tmp, dst, w, h, k);
}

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
    return CGSizeMake(ceil(rect.size.width * CLNWordmarkWidthScale), ceil(rect.size.height));
}

#pragma mark - 生命周期

- (instancetype)initWithText:(NSString *)text font:(UIFont *)font {
    CFAbsoluteTime __clnTxtT0 = CACurrentMediaTime();
    if ((self = [super initWithFrame:CGRectZero])) {
        _text = [text copy];
        _font = font;

        // R88：对齐 iOS 26 锁屏时间的“清透液态玻璃字”——底材改 Clear 档原生玻璃，
        // 不再用 Regular 磨砂把字内部糊成一块灰白板；通透度与折射交给系统玻璃，
        // 自绘层只负责玻璃的受光棱边/镜面高光/色散与投影（见 rebuildOverlayWithScale:）。
        UIVisualEffect *systemGlass = CLNMakeSystemGlassEffectInteractive(YES, NO);
        _usesSystemGlass = systemGlass != nil;
        UIVisualEffect *effect = systemGlass ?: [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialLight];

        self.userInteractionEnabled = NO;

        // 字形蒙版放在父容器上：玻璃只出现在字形内部，不出现矩形玻璃板。
        _maskLayer = [CALayer layer];
        _contentView = [[UIView alloc] initWithFrame:self.bounds];
        _contentView.userInteractionEnabled = NO;
        _contentView.layer.mask = _maskLayer;
        [self addSubview:_contentView];

        _effectView = [[UIVisualEffectView alloc] initWithEffect:effect];
        // R110：真通透——系统 Clear 玻璃不再满不透明度盖住背景；保留 55% 折射，叠回细棱边高光读字。
        _effectView.alpha = _usesSystemGlass ? 0.60 : 0.28; // R124：系统 Clear 玻璃占比略提，靠低白底显通透
        _effectView.frame = _contentView.bounds;
        _effectView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _effectView.userInteractionEnabled = NO;
        [_contentView addSubview:_effectView];

        _tintView = [[UIView alloc] initWithFrame:_contentView.bounds];
        // 只留极薄一层白，保证亮背景上还能读出字形；不再大面积泛白压掉背景。
        // R102：跟启动胶囊同一口径——几乎不垫白（0.02），只让 Clear 玻璃本体和字形高光出效果。
        // 修复“字标变黑”：保留一层极薄暖白字腹底（0.10），背景过暗/玻璃未出图时字形仍可读，
        // 不再是“几乎全透 + 黑投影”在暗底上显黑。
        _tintView.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.03]; // R124：只留极薄暖白字腹底（0.10→0.03），不再发白/发闷
        _tintView.hidden = NO;
        _tintView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _tintView.userInteractionEnabled = NO;
        [_contentView addSubview:_tintView];

        // 受光层：按字形距离场算出左上棱边高光、右下内阴影、冷粉棱彩与镜面扫光带。
        _overlayView = [[UIImageView alloc] initWithFrame:_contentView.bounds];
        _overlayView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _overlayView.userInteractionEnabled = NO;
        _overlayView.alpha = 0.45; // R124：棱边高光收敛，保持清透
        _overlayView.hidden = NO;
        [_contentView addSubview:_overlayView];

        // 一道从左扫到右的斜向高光（进入画面时掠过一次）
        _sheenLayer = [CAGradientLayer layer];
        _sheenLayer.colors = @[
            (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.72].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor
        ];
        _sheenLayer.locations = @[@0, @0.5, @1];
        _sheenLayer.startPoint = CGPointMake(0, 0.15);
        _sheenLayer.endPoint = CGPointMake(1, 0.85);
        _sheenLayer.opacity = 0;
        _sheenLayer.hidden = YES; // R104：扫光层也隐藏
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
    if (_sheenLayer.hidden) return; // R104：纯 Clear 玻璃模式不扫白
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
        CGContextRef cg = context.CGContext;
        CGContextSaveGState(cg);
        CGContextScaleCTM(cg, CLNWordmarkWidthScale, 1.0);
        [self.text drawAtPoint:CGPointMake(-self->_inkOrigin.x / CLNWordmarkWidthScale, -self->_inkOrigin.y)
                withAttributes:@{ NSFontAttributeName: self.font,
                                  NSForegroundColorAttributeName: UIColor.whiteColor }];
        CGContextRestoreGState(cg);
    }];
    _maskLayer.contentsScale = scale;
    _maskLayer.contents = (__bridge id)image.CGImage;
}

/// R88：从字形像素生成玻璃受光图（不依赖背景，只叠在字形内部）。
/// 做法：字形 alpha 做高斯模糊得到“厚度场” → 求梯度当假法线 → 左上主光给镜面棱边/泛光，
/// 背光侧给冷色内阴影与粉暖色散；字腹只保留很薄的白蓝渐变 + 一道斜向镜面反光。
- (void)rebuildOverlayWithScale:(CGFloat)scale {
    // 受光层按最多 2× 烘图（3× 屏上由 UIImageView 缩放显示），3× 只留给字形蒙版，避免启动首帧卡顿。
    CGFloat overlayScale = MIN(scale, 2.0);
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = overlayScale;
    format.opaque = NO;
    UIGraphicsImageRenderer *maskRenderer = [[UIGraphicsImageRenderer alloc] initWithSize:self.bounds.size format:format];
    UIImage *maskImage = [maskRenderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        CGContextRef cg = context.CGContext;
        CGContextSaveGState(cg);
        CGContextScaleCTM(cg, CLNWordmarkWidthScale, 1.0);
        [self.text drawAtPoint:CGPointMake(-self->_inkOrigin.x / CLNWordmarkWidthScale, -self->_inkOrigin.y)
                withAttributes:@{ NSFontAttributeName: self.font,
                                  NSForegroundColorAttributeName: UIColor.whiteColor }];
        CGContextRestoreGState(cg);
    }];
    CGImageRef maskCG = maskImage.CGImage;
    if (!maskCG) { _overlayView.image = nil; return; }
    size_t w = CGImageGetWidth(maskCG), h = CGImageGetHeight(maskCG);
    if (w < 2 || h < 2) { _overlayView.image = nil; return; }
    size_t n = w * h;

    uint8_t *glyphRGBA = calloc(n * 4, 1);
    uint8_t *glyphA = calloc(n, 1);
    float *mask = malloc(n * sizeof(float));
    float *blur = malloc(n * sizeof(float));
    float *tmp = malloc(n * sizeof(float));
    uint8_t *outRGBA = calloc(n * 4, 1);
    if (!glyphRGBA || !glyphA || !mask || !blur || !tmp || !outRGBA) {
        free(glyphRGBA); free(glyphA); free(mask); free(blur); free(tmp); free(outRGBA);
        _overlayView.image = nil;
        return;
    }

    // 读出字形 alpha。CGBitmapContext 第 0 行对应图像顶行，和后面受光方向/输出同一坐标系。
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef readCtx = CGBitmapContextCreate(glyphRGBA, w, h, 8, w * 4, space,
                                                 kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    if (readCtx) {
        CGContextSetBlendMode(readCtx, kCGBlendModeCopy);
        CGContextDrawImage(readCtx, CGRectMake(0, 0, (CGFloat)w, (CGFloat)h), maskCG);
        CGContextRelease(readCtx);
    }
    for (size_t i = 0; i < n; i++) {
        glyphA[i] = glyphRGBA[i * 4 + 3];
        mask[i] = glyphA[i] / 255.0f;
    }

    CGFloat fs = MAX(1.0f, (CGFloat)self.font.pointSize);
    float edgeScale = (float)MAX((CGFloat)1.6, fs * 0.028) * (float)overlayScale;
    CLNBlurMask(mask, blur, tmp, w, h, edgeScale * 0.62f);

    const float invW = 1.0f / (float)(w - 1);
    const float invH = 1.0f / (float)(h - 1);
    for (size_t y = 0; y < h; y++) {
        size_t ym = y > 0 ? y - 1 : 0;
        size_t yp = y + 1 < h ? y + 1 : h - 1;
        for (size_t x = 0; x < w; x++) {
            size_t i = y * w + x;
            float m = mask[i];
            if (m <= 0.001f) continue;
            size_t xm = x > 0 ? x - 1 : 0;
            size_t xp = x + 1 < w ? x + 1 : w - 1;
            float gx = (blur[y * w + xp] - blur[y * w + xm]) * 0.5f;
            float gy = (blur[yp * w + x] - blur[ym * w + x]) * 0.5f;
            float len = sqrtf(gx * gx + gy * gy) + 1e-6f;
            float nx = gx / len, ny = gy / len; // 指向字形内部
            float edge = fminf(1.0f, len * edgeScale * 2.2f);
            float u = (float)x * invW, v = (float)y * invH;

            float spec = fmaxf(0.0f, nx * 0.55f + ny * 0.75f);
            float spec2 = fmaxf(0.0f, -(nx * 0.55f + ny * 0.75f));
            float s = u * 0.78f + v * 0.55f;
            float d1 = (s - 0.28f) / 0.055f;
            float d2 = (s - 0.55f) / 0.020f;
            float sheen = 0.14f * expf(-0.5f * d1 * d1) + 0.06f * expf(-0.5f * d2 * d2);
            // R102：删掉字腹奶白填充——旧版 0.16~0.26 白把整个字形垫成一块白板，背景完全透不过去。
            // 现在字腹几乎全清透，只剩棱边白色高光/内阴影/极轻色散来读字，和启动胶囊同档通透。
            float body = 0.10f * (0.55f + 0.45f * m);

            float sr = 0, sg = 0, sb = 0, sa = 0;
            float ar, ag, ab, aa;
            // 字腹：很薄的白蓝底
            ar = 0.90f; ag = 0.96f; ab = 1.0f; aa = body;
            sr += ar * aa; sg += ag * aa; sb += ab * aa; sa += aa;
            // 斜向镜面反光带
            aa = sheen * m;
            sr += aa; sg += aa; sb += aa; sa += aa;
            // 左上主光：锐利镜面棱边 + 泛光
            float hi = powf(spec, 1.1f) * edge;
            aa = fminf(1.0f, hi * 1.15f);
            sr += aa; sg += aa; sb += aa; sa += aa;
            aa = 0.30f * powf(spec, 2.0f) * edge;
            sr += 0.82f * aa; sg += 0.93f * aa; sb += 1.0f * aa; sa += aa;
            // 背光侧：冷色内阴影，压出玻璃厚度
            aa = 0.52f * spec2 * edge;
            sr += 0.04f * aa; sg += 0.07f * aa; sb += 0.14f * aa; sa += aa;
            // 棱彩色散：左上偏青蓝、右下偏粉
            float cool = fmaxf(0.0f, nx * 0.7f + ny * 0.3f) * edge * spec;
            float warm = fmaxf(0.0f, -(nx * 0.7f + ny * 0.3f)) * edge * spec2;
            aa = 0.10f * cool; // R93：大幅收掉青蓝/粉暖色散，避免标颜色发怪
            sr += 0.72f * aa; sg += 0.88f * aa; sb += 1.0f * aa; sa += aa;
            aa = 0.08f * warm;
            sr += 1.0f * aa; sg += 0.78f * aa; sb += 0.88f * aa; sa += aa;

            // 最终由字形遮罩裁边；预乘 RGBA 写入位图。
            float aOut = fminf(1.0f, sa * m);
            if (aOut <= 1e-4f) continue;
            float pr = fminf(aOut, fmaxf(0.0f, sr * m));
            float pg = fminf(aOut, fmaxf(0.0f, sg * m));
            float pb = fminf(aOut, fmaxf(0.0f, sb * m));
            outRGBA[i * 4 + 0] = (uint8_t)lroundf(pr * 255.0f);
            outRGBA[i * 4 + 1] = (uint8_t)lroundf(pg * 255.0f);
            outRGBA[i * 4 + 2] = (uint8_t)lroundf(pb * 255.0f);
            outRGBA[i * 4 + 3] = (uint8_t)lroundf(aOut * 255.0f);
        }
    }

    CGContextRef outCtx = CGBitmapContextCreate(outRGBA, w, h, 8, w * 4, space,
                                                kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    if (outCtx) {
        CGImageRef cg = CGBitmapContextCreateImage(outCtx);
        if (cg) {
            _overlayView.image = [UIImage imageWithCGImage:cg scale:overlayScale orientation:UIImageOrientationUp];
            CGImageRelease(cg);
        }
        CGContextRelease(outCtx);
    }
    CGColorSpaceRelease(space);
    free(glyphRGBA); free(glyphA); free(mask); free(blur); free(tmp); free(outRGBA);
}

- (void)rebuildShadowWithScale:(CGFloat)scale {
    CGFloat pad = CLNShadowPadding;
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = scale;
    format.opaque = NO;
    CGSize size = CGSizeMake(CGRectGetWidth(self.bounds) + pad * 2, CGRectGetHeight(self.bounds) + pad * 2);
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:format];
    UIImage *image = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        CGContextRef cg = context.CGContext;
        CGContextSaveGState(cg);
        CGContextTranslateCTM(cg, pad, 0);
        CGContextScaleCTM(cg, CLNWordmarkWidthScale, 1.0);
        [self.text drawAtPoint:CGPointMake(-self->_inkOrigin.x / CLNWordmarkWidthScale, pad - self->_inkOrigin.y)
                withAttributes:@{ NSFontAttributeName: self.font,
                                  NSForegroundColorAttributeName: UIColor.blackColor }];
        CGContextRestoreGState(cg);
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
    _shadowLayer.opacity = 0.34;
    _shadowLayer.frame = CGRectOffset(CGRectInset(self.bounds, -pad, -pad), 0, 3);
}

@end
