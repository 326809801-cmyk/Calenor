
#import "CalenorWLTextView.h"

const CGFloat CalenorWLTextPointSize = 30.0;

UIColor *CalenorWLTextColor(NSInteger palette) {
    switch (palette) {
        case 1: return [UIColor colorWithRed:0.85 green:0.77 blue:1.0 alpha:1.0];
        case 2: return [UIColor colorWithRed:0.60 green:0.95 blue:0.96 alpha:1.0];
        default: return [UIColor colorWithRed:0.98 green:0.98 blue:1.0 alpha:1.0];
    }
}

@interface CalenorWLTextView ()
@property (nonatomic, strong, nullable) NSParagraphStyle *cachedParagraph;
@property (nonatomic, strong, nullable) UIColor *cachedStrokeOff;
@property (nonatomic, strong, nullable) UIColor *cachedStrokeOn;
@property (nonatomic, copy, nullable) NSString *lastLine;
@property (nonatomic, strong, nullable) UIFont *lastFont;
@property (nonatomic, strong, nullable) UIColor *lastColor;
@property (nonatomic, assign) BOOL lastGlow;
@end

@implementation CalenorWLTextView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.opaque = NO;
        self.userInteractionEnabled = NO;
        self.isAccessibilityElement = NO;
        self.numberOfLines = 3;
        self.lineBreakMode = NSLineBreakByTruncatingTail;
        self.textAlignment = NSTextAlignmentCenter;
    }
    return self;
}

- (void)applyLine:(NSString *)line font:(UIFont *)font color:(UIColor *)color glow:(BOOL)glow {
    // 修复轮：同文本/字体/颜色/辉光的重复调用（呼吸动画每帧触发）直接早退，不再每帧重建 NSAttributedString。
    if ([self.lastLine isEqualToString:line] && self.lastFont == font &&
        self.lastColor == color && self.lastGlow == glow) return;
    self.lastLine = [line copy];
    self.lastFont = font;
    self.lastColor = color;
    self.lastGlow = glow;
    // One attributed string lets UIKit shape CJK, ligatures, emoji, and right-to-left runs together.
    if (!self.cachedParagraph) {
        NSMutableParagraphStyle *paragraph = [NSMutableParagraphStyle new];
        paragraph.alignment = NSTextAlignmentCenter;
        paragraph.lineBreakMode = NSLineBreakByTruncatingTail;
        self.cachedParagraph = [paragraph copy];
    }
    self.font = font;
    CGFloat em = font.pointSize > 0 ? font.pointSize : CalenorWLTextPointSize;
    CGFloat strokeWidth = glow ? 0.045f * em : 0.035f * em;
    CGFloat strokeAlpha = glow ? 0.85f : 0.75f;
    if (glow) {
        if (!self.cachedStrokeOn) self.cachedStrokeOn = [UIColor colorWithWhite:0.03 alpha:strokeAlpha];
    } else {
        if (!self.cachedStrokeOff) self.cachedStrokeOff = [UIColor colorWithWhite:0.03 alpha:strokeAlpha];
    }
    UIColor *strokeColor = glow ? self.cachedStrokeOn : self.cachedStrokeOff;
    self.attributedText = [[NSAttributedString alloc] initWithString:line attributes:@{
        NSFontAttributeName: font,
        NSForegroundColorAttributeName: color,
        NSParagraphStyleAttributeName: self.cachedParagraph,
        NSStrokeColorAttributeName: strokeColor,
        NSStrokeWidthAttributeName: @(-strokeWidth),
    }];
    // LH1 L3: optional glow is a stronger text stroke only; no CALayer shadow and no rasterization.
}

- (CGSize)canvasSizeWithMaximumWidth:(CGFloat)width {
    CGSize text = [self sizeThatFits:CGSizeMake(MAX(1, width - 16), CGFLOAT_MAX)];
    // Padding keeps strokes at the edge of a wrapped line from being clipped.
    return CGSizeMake(MIN(width, ceil(text.width) + 16), ceil(text.height) + 8);
}

@end

