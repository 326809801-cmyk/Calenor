// ============================================================
// QuickChatButton.mm
// 快捷发言 · 悬浮胶囊按钮实现
// 常态点按发送；编辑态仅拖拽定位，点按不触发发送。
// 视觉数值全部来自 QuickChatDefines.h。
// ============================================================
#import "QuickChatButton.h"
#import "QuickChatDefines.h"
#import "QuickChatItem.h"

@implementation QuickChatButton {
    UIPanGestureRecognizer *_pan;
    BOOL _didDrag;          // R64：本次触摸发生过拖动 → 抬手不发送
    BOOL _suppressTap;      // 拖动结束后极短窗口内屏蔽误触发送
}

#pragma mark - 生命周期

+ (instancetype)buttonWithItem:(QuickChatItem *)item
                   displayText:(NSString *)displayText {
    CGSize s = [self sizeForDisplayText:displayText];
    QuickChatButton *b = [self buttonWithType:UIButtonTypeCustom];
    if (!b) return nil;
    b.frame = CGRectMake(0, 0, s.width, s.height);
    [b commonInit];
    b->_itemId = item.itemId;
    b->_displayText = [displayText copy];
    b.center = CGPointMake(item.x, item.y);
    [b setTitle:displayText forState:UIControlStateNormal];
    return b;
}

- (void)commonInit {
    _qcState = QCButtonStatePlaced;

    self.backgroundColor       = QCButtonBackgroundColor();
    self.layer.cornerRadius    = 10.0; // R46：长方形圆角按钮，不做成大胶囊
    self.layer.masksToBounds   = NO;
    self.layer.shadowColor     = UIColor.blackColor.CGColor;
    self.layer.shadowRadius    = QCShadowRadius;
    self.layer.shadowOpacity   = QCShadowOpacity;
    self.layer.shadowOffset    = QCShadowOffset;
    self.alpha                 = QCAlphaNormal;
    self.titleLabel.font       = [UIFont systemFontOfSize:QCButtonFontSize
                                                   weight:UIFontWeightMedium];
    self.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    self.contentEdgeInsets     = UIEdgeInsetsMake(0, 14, 0, 14);
    [self setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];

    // R64：做成真正的悬浮窗按钮——常态就能直接按住拖动到任意位置（无需长按/完成设置），
    // 点按仍直接发送；拖动松手即持久化位置。长按编辑仍保留作为可选入口。
    _pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)];
    _pan.enabled = YES;
    _pan.maximumNumberOfTouches = 1;
    _pan.cancelsTouchesInView = YES;
    _pan.delaysTouchesBegan = NO;
    [self addGestureRecognizer:_pan];

    [self addTarget:self action:@selector(handleTap)
   forControlEvents:UIControlEventTouchUpInside];
    // R51：常态长按 0.5s 进入定位编辑（否则无法拖动）；点按仍是直接发送。
    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(handleLongPress:)];
    lp.minimumPressDuration = QCLongPressDuration;
    lp.allowableMovement = 14.0;
    [self addGestureRecognizer:lp];
}

- (void)handleLongPress:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;
    if (_qcState != QCButtonStatePlaced) return;
    if (self.onBeginEdit) self.onBeginEdit(self);
    else [self enterEditMode];
}

#pragma mark - 尺寸

+ (CGSize)sizeForDisplayText:(NSString *)text {
    UIFont *font = [UIFont systemFontOfSize:QCButtonFontSize weight:UIFontWeightMedium];
    CGFloat textW = [(text ?: @"") sizeWithAttributes:@{NSFontAttributeName: font}].width;
    CGFloat screenW = [UIScreen mainScreen].bounds.size.width;
    CGFloat w = ceil(textW) + 34.0;
    w = MAX(w, 108.0); // “快捷发言”四字长方形按钮：不要太长/太小
    w = MIN(w, floor(screenW * QCMaxWidthRatio));
    return CGSizeMake(w, QCButtonH);
}

// 可视高 36pt，触控区扩到 44pt。
- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    CGRect area = self.bounds;
    CGFloat grow = (QCMinTouch - area.size.height) / 2.0;
    if (grow > 0) area = UIEdgeInsetsInsetRect(area, UIEdgeInsetsMake(-grow, 0, -grow, 0));
    return CGRectContainsPoint(area, point);
}

#pragma mark - 状态切换

- (void)enterEditMode {
    _qcState = QCButtonStateEditing;
    _pan.enabled = YES;
    [UIView animateWithDuration:0.15 animations:^{
        self.alpha = QCAlphaEditing;
        self.transform = CGAffineTransformMakeScale(QCScaleEditing, QCScaleEditing);
    }];
}

- (void)exitEditModeToCenter:(CGPoint)center {
    _qcState = QCButtonStatePlaced;
    _pan.enabled = YES; // R64：常态也允许直接拖动
    [UIView animateWithDuration:0.15 animations:^{
        self.alpha = QCAlphaNormal;
        self.transform = CGAffineTransformIdentity;
        self.center = center;
    }];
}

- (void)applyDisplayText:(NSString *)displayText {
    _displayText = [displayText copy];
    CGSize s = [QuickChatButton sizeForDisplayText:displayText];
    CGPoint c = self.center;
    self.bounds = CGRectMake(0, 0, s.width, s.height);
    // R46：固定「快捷发言」长方形圆角按钮（10pt），不再做成长胶囊
    self.layer.cornerRadius = 10.0;
    self.center = c;
    [self setTitle:displayText forState:UIControlStateNormal];
}

#pragma mark - 手势/事件

- (void)handlePan:(UIPanGestureRecognizer *)g {
    // R64：常态/编辑态都可拖；拖动时放大提亮，松手回位并持久化。
    if (_qcState != QCButtonStatePlaced && _qcState != QCButtonStateEditing) return;
    switch (g.state) {
        case UIGestureRecognizerStateBegan: {
            _didDrag = YES;
            [UIView animateWithDuration:0.12 animations:^{
                self.alpha = QCAlphaEditing;
                self.transform = CGAffineTransformMakeScale(QCScaleEditing, QCScaleEditing);
            }];
            break;
        }
        case UIGestureRecognizerStateChanged: {
            CGPoint t = [g translationInView:self.superview];
            [g setTranslation:CGPointZero inView:self.superview];
            CGPoint c = self.center;
            c.x += t.x; c.y += t.y;
            self.center = [self clampedCenter:c];
            break;
        }
        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled: {
            [UIView animateWithDuration:0.15 animations:^{
                self.alpha = (_qcState == QCButtonStateEditing) ? QCAlphaEditing : QCAlphaNormal;
                self.transform = (_qcState == QCButtonStateEditing)
                    ? CGAffineTransformMakeScale(QCScaleEditing, QCScaleEditing) : CGAffineTransformIdentity;
            }];
            if (self.onDrop) self.onDrop(self, self.center);
            _suppressTap = YES;
            __weak typeof(self) ws = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.18 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                __strong typeof(ws) strong = ws;
                if (!strong) return;
                strong->_suppressTap = NO;
                strong->_didDrag = NO;
            });
            break;
        }
        default: break;
    }
}

- (void)handleTap {
    // 编辑态/刚拖动完不发送（避免定位过程中误发）；常态点按直接发送。
    if (_qcState != QCButtonStatePlaced || _didDrag || _suppressTap) return;

    [UIView animateWithDuration:QCDurPress animations:^{
        self.transform = CGAffineTransformMakeScale(QCScalePressed, QCScalePressed);
    } completion:^(BOOL finished) {
        if (finished) {
            [UIView animateWithDuration:QCDurRebound
                                  delay:0.0
                 usingSpringWithDamping:0.55
                  initialSpringVelocity:2.0
                                options:UIViewAnimationOptionBeginFromCurrentState
                             animations:^{ self.transform = CGAffineTransformIdentity; }
                             completion:nil];
        }
    }];
    if (self.onTap) self.onTap(self);
}

#pragma mark - 越界钳制

- (CGPoint)clampedCenter:(CGPoint)c {
    UIView *sv = self.superview;
    if (!sv) return c;
    UIEdgeInsets sa = sv.safeAreaInsets;
    CGRect b = sv.bounds;
    CGFloat hw = self.bounds.size.width  / 2.0;
    CGFloat hh = self.bounds.size.height / 2.0;
    CGFloat minX = sa.left  + QCScreenMargin + hw;
    CGFloat maxX = b.size.width - sa.right - QCScreenMargin - hw;
    CGFloat minY = sa.top   + QCScreenMargin + hh;
    CGFloat maxY = b.size.height - sa.bottom - QCScreenMargin - hh;
    if (minX > maxX) { minX = maxX = b.size.width / 2.0; }
    if (minY > maxY) { minY = maxY = b.size.height / 2.0; }
    c.x = MIN(MAX(c.x, minX), maxX);
    c.y = MIN(MAX(c.y, minY), maxY);
    return c;
}

- (CGPoint)clampedCenterPublic:(CGPoint)c {
    return [self clampedCenter:c];
}

- (void)dealloc {
    self.onTap = nil;
    self.onDrop = nil;
    self.onBeginEdit = nil;
}

@end
