#pragma once
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import "CalenorEasing.h"
#include <math.h>
// Imported in exactly one implementation. Unit-length ribbon: 256pt between anchors.
// R121 trail rework: fixed preallocated 8 ribbon strokes + 32 star dust + 2 head rings + comet head.
// Zero per-frame layer/object allocation; normal mode uses all, performance mode uses a lean subset.
#define kCLNAuroraMaxLines 8
#define kCLNAuroraMaxDust 28

static const CGFloat kCLNAuroraLineWidths[8] = { 8.6, 4.9, 2.5, 1.55, 1.05, 0.8, 0.62, 0.5 };
static const CGFloat kCLNAuroraLineAlphas[8] = { 0.16, 0.42, 0.94, 0.58, 0.36, 0.28, 0.22, 0.16 };
static const CGFloat kCLNAuroraLineArcs[8]   = { -17.0, -10.0, -23.0, 9.0, 15.0, -27.0, 5.0, 21.0 };

@interface CLNAurora : CALayer
- (void)beginAt:(double)t tint:(CGFloat)hue density:(int)n lean:(BOOL)lean;
- (void)sample:(double)t start:(CGPoint)a end:(CGPoint)b strength:(CGFloat)s alpha:(CGFloat)alpha length:(CGFloat)length;
@end

@implementation CLNAurora {
    CAShapeLayer *_lines[kCLNAuroraMaxLines];
    CALayer *_dust[kCLNAuroraMaxDust];
    CAShapeLayer *_rings[2];
    CALayer *_head;
    int _lineCount;
    int _count;
    int _ringCount;
    int _leanDust;
    double _epoch;
    BOOL _lean;
}

- (instancetype)init {
    if ((self = [super init])) {
        self.hidden = YES;
        self.anchorPoint = CGPointMake(0, .5);
        self.bounds = CGRectMake(0, 0, 256, 64);
        for (int i = 0; i < kCLNAuroraMaxLines; i++) {
            CAShapeLayer *l = [CAShapeLayer layer];
            _lines[i] = l;
            l.frame = self.bounds;
            l.lineCap = kCALineCapRound;
            l.fillColor = nil;
            l.lineWidth = kCLNAuroraLineWidths[i];
            UIBezierPath *p = [UIBezierPath bezierPath];
            [p moveToPoint:CGPointMake(0, 32)];
            CGFloat arc = kCLNAuroraLineArcs[i];
            [p addCurveToPoint:CGPointMake(256, 32)
                 controlPoint1:CGPointMake(82, 32 + arc)
                 controlPoint2:CGPointMake(174, 32 + arc * .52)];
            l.path = p.CGPath;
            [self addSublayer:l];
        }
        for (int i = 0; i < kCLNAuroraMaxDust; i++) {
            CALayer *star = [CALayer layer];
            _dust[i] = star;
            CGFloat d = (i % 6 == 0) ? 3.1 : ((i % 3 == 0) ? 2.15 : 1.4);
            star.bounds = CGRectMake(0, 0, d, d);
            star.cornerRadius = d * .5;
            [self addSublayer:star];
        }
        CGFloat ringSides[2] = { 21.0, 34.0 };
        for (int i = 0; i < 2; i++) {
            CAShapeLayer *ring = [CAShapeLayer layer];
            _rings[i] = ring;
            ring.bounds = CGRectMake(0, 0, ringSides[i], ringSides[i]);
            ring.path = [UIBezierPath bezierPathWithOvalInRect:CGRectInset(ring.bounds, 1.2, 1.2)].CGPath;
            ring.fillColor = nil;
            ring.lineWidth = (i == 0 ? 1.25 : 0.85);
            [self addSublayer:ring];
        }
        _head = [CALayer layer];
        _head.bounds = CGRectMake(0, 0, 11, 11);
        _head.cornerRadius = 5.5;
        _head.backgroundColor = UIColor.whiteColor.CGColor;
        [self addSublayer:_head];
    }
    return self;
}

- (void)beginAt:(double)t tint:(CGFloat)hue density:(int)n lean:(BOOL)lean {
    _epoch = t;
    _lean = lean;
    int density = MIN(28, MAX(0, n));
    _lineCount = lean ? 4 : kCLNAuroraMaxLines;
    _leanDust = lean ? MIN(10, density > 0 ? 3 + density / 2 : 0) : 0;
    _count = lean ? _leanDust : MIN(28, density);
    _ringCount = lean ? 0 : 2;

    UIColor *ice = [UIColor colorWithHue:hue saturation:.38 brightness:1 alpha:1];
    UIColor *pearl = [UIColor colorWithHue:fmod(hue + .07, 1) saturation:.12 brightness:1 alpha:1];
    UIColor *violet = [UIColor colorWithHue:fmod(hue + .14, 1) saturation:.30 brightness:1 alpha:1];
    UIColor *lineColors[kCLNAuroraMaxLines] = {
        violet, ice, UIColor.whiteColor, pearl, ice, violet, pearl, ice
    };
    for (int i = 0; i < kCLNAuroraMaxLines; i++) {
        _lines[i].hidden = (i >= _lineCount);
        _lines[i].strokeColor = lineColors[i].CGColor;
        _lines[i].lineWidth = kCLNAuroraLineWidths[i];
        _lines[i].opacity = (float)kCLNAuroraLineAlphas[i];
    }
    for (int i = 0; i < kCLNAuroraMaxDust; i++) {
        _dust[i].hidden = (i >= _count);
        UIColor *c = (i % 4 == 0) ? ice : ((i % 5 == 0) ? UIColor.whiteColor : pearl);
        _dust[i].backgroundColor = c.CGColor;
    }
    for (int i = 0; i < 2; i++) {
        _rings[i].hidden = (i >= _ringCount);
        _rings[i].strokeColor = (i == 0 ? ice : pearl).CGColor;
    }
    _head.hidden = lean;
    _head.backgroundColor = UIColor.whiteColor.CGColor;
    self.hidden = NO;
}

- (void)sample:(double)t start:(CGPoint)a end:(CGPoint)b strength:(CGFloat)s alpha:(CGFloat)alpha length:(CGFloat)length {
    CGFloat dx = b.x - a.x, dy = b.y - a.y, d = hypot(dx, dy);
    float duration = _lean ? 0.30f : 0.62f;
    float u = (float)((t - _epoch) / duration);
    if (!isfinite(u) || u >= 1.0f || u < 0.0f || !isfinite(d) || d < 10.0) {
        self.hidden = YES;
        return;
    }
    self.hidden = NO;
    self.position = a;
    CGFloat yScale = MIN(1.30, d / 168.0);
    self.affineTransform = CGAffineTransformMake(dx / 256.0, dy / 256.0, -dy * yScale / d, dx * yScale / d, 0, 0);
    float head = CalenorEaseOutCubic(u * 1.36f);
    float dissolve = 1.0f - CalenorEaseOutCubic(fmaxf(0.0f, (u - 0.50f) / 0.50f));
    self.opacity = (float)(alpha * dissolve);
    CGFloat invX = 256.0 / MAX(d, 1.0);
    CGFloat invY = 1.0 / MAX(yScale, 0.05);
    for (int i = 0; i < _lineCount; i++) {
        CGFloat lag = (i > 0 ? (CGFloat)(i - 1) * 0.022 : 0.0);
        CGFloat h = MAX(0.0, (CGFloat)head - lag);
        CGFloat len = (CGFloat)length * (0.56 + 0.085 * (CGFloat)(i % 4));
        CGFloat tail = MIN(h, MAX((CGFloat)(u * u), h - len));
        _lines[i].lineWidth = kCLNAuroraLineWidths[i] * (1.0 - 0.32 * u);
        _lines[i].strokeEnd = h;
        _lines[i].strokeStart = tail;
        _lines[i].opacity = (float)MIN(1.0, s * (0.72 + 0.28 * (1.0 - u)) * kCLNAuroraLineAlphas[i] * 1.85);
    }
    for (int i = 0; i < _count; i++) {
        CGFloat f = (CGFloat)(((i * 7 + 3) % 29 + 1)) / 30.0;
        CGFloat age = (CGFloat)head - f;
        if (age <= 0.0) {
            _dust[i].opacity = 0.0f;
            continue;
        }
        CGFloat arc = sinf((float)(f * M_PI)) * ((i % 2 == 0) ? 12.0 : -12.0) + (CGFloat)((i % 3) - 1) * 3.0;
        CGFloat driftX = age * ((i % 2 == 0) ? 34.0 : -18.0);
        CGFloat driftY = age * ((i % 3 == 0) ? 17.0 : -10.0);
        CGFloat twinkle = 0.72 + 0.28 * sinf((float)(t * 21.0 + i * 1.73));
        _dust[i].affineTransform = CGAffineTransformMakeScale(invX, invY);
        _dust[i].position = CGPointMake(256.0 * f + driftX, 32.0 + arc + driftY);
        _dust[i].opacity = (float)(MIN(1.0, s * (1.0 - u) * MIN(1.0, age * 9.0) * twinkle));
    }
    for (int i = 0; i < _ringCount; i++) {
        CGFloat start = (i == 0 ? 0.48 : 0.64);
        CGFloat pulse = MAX(0.0, (CGFloat)head - start) * (i == 0 ? 1.9 : 1.35);
        _rings[i].opacity = (float)MIN(1.0, pulse);
        _rings[i].affineTransform = CGAffineTransformMakeScale((0.42 + (CGFloat)u * (i == 0 ? 1.2 : 1.55)) * invX,
                                                               (0.42 + (CGFloat)u * (i == 0 ? 1.2 : 1.55)) * invY);
        _rings[i].position = CGPointMake(246.0 - (CGFloat)i * 12.0, 32.0 + ((i == 0) ? -4.0 : 6.0));
    }
    if (!_lean) {
        _head.affineTransform = CGAffineTransformMakeScale(invX, invY);
        _head.position = CGPointMake(MIN(250.0, MAX(6.0, 256.0 * (CGFloat)head)), 32.0);
        _head.opacity = (float)(MIN(1.0, s * 0.90 * (1.0 - u * 0.35)));
    }
}
@end
