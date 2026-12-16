// FHFloatWindow.m —— 可拖拽头像悬浮球 + 玻璃面板（开关 / 范围滑杆 / 快捷档）
#import "FHFloatWindow.h"
#import "FHCommon.h"
#import "AvatarData.h"
#include <math.h>

// ------------------------------------------------------------------ 工具

static CGFloat FHScale(void) {
    // iPad 用更大的尺寸
    static CGFloat s = 0;
    if (s == 0) {
        BOOL pad = (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad);
        s = pad ? 1.25 : 1.0;
    }
    return s;
}

static UIColor *FHAccent(void) {
    return [UIColor colorWithRed:0.42 green:0.80 blue:0.98 alpha:1.0];
}

static UIFont *FHFont(CGFloat size, UIFontWeight w) {
    return [UIFont systemFontOfSize:size * FHScale() weight:w];
}

// ------------------------------------------------------------------ 透传容器

@interface FHPassView : UIView
@end

@implementation FHPassView
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *v = [super hitTest:point withEvent:event];
    return (v == self) ? nil : v;   // 空白处把触摸还给游戏
}
@end

// ------------------------------------------------------------------ 悬浮球

@interface FHFloatButton : UIView
@property (nonatomic, strong) UIImageView *avatar;
@property (nonatomic, strong) CAShapeLayer *ring;
- (void)setActive:(BOOL)active;
@end

@implementation FHFloatButton

- (instancetype)initWithSize:(CGFloat)size {
    if ((self = [super initWithFrame:CGRectMake(0, 0, size, size)])) {
        self.backgroundColor = UIColor.clearColor;
        self.layer.shadowColor = UIColor.blackColor.CGColor;
        self.layer.shadowOpacity = 0.35;
        self.layer.shadowRadius = 10;
        self.layer.shadowOffset = CGSizeMake(0, 4);

        _avatar = [[UIImageView alloc] initWithFrame:self.bounds];
        _avatar.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _avatar.contentMode = UIViewContentModeScaleAspectFill;
        _avatar.layer.cornerRadius = size / 2.0;
        _avatar.layer.masksToBounds = YES;
        _avatar.image = [UIImage imageWithData:[NSData dataWithBytes:kAvatarPNG length:kAvatarPNGSize]];
        [self addSubview:_avatar];

        _ring = [CAShapeLayer layer];
        _ring.frame = self.bounds;
        _ring.path = [UIBezierPath bezierPathWithOvalInRect:CGRectInset(self.bounds, 1.5, 1.5)].CGPath;
        _ring.fillColor = UIColor.clearColor.CGColor;
        _ring.lineWidth = 3.0;
        _ring.strokeColor = FHAccent().CGColor;
        [self.layer addSublayer:_ring];
    }
    return self;
}

- (void)setActive:(BOOL)active {
    self.ring.strokeColor = (active ? FHAccent() : [UIColor colorWithWhite:0.75 alpha:0.9]).CGColor;
}

@end

// ------------------------------------------------------------------ 面板

@interface FHPanelView : UIView
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UISwitch *toggle;
@property (nonatomic, strong) UILabel *valueLabel;
@property (nonatomic, strong) UISlider *slider;
@property (nonatomic, strong) NSMutableArray<UIButton *> *chips;
@property (nonatomic, copy) void (^onChange)(void);
- (void)refreshStatus;
- (void)refreshValue;
- (void)refreshChips;
@end

@implementation FHPanelView

- (CGFloat)chipHeight { return 30 * FHScale(); }

- (instancetype)init {
    if ((self = [super initWithFrame:CGRectZero])) {
        CGFloat pad = 18 * FHScale();
        CGFloat radius = 22 * FHScale();

        UIVisualEffectView *blur =
            [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
        blur.translatesAutoresizingMaskIntoConstraints = NO;
        blur.layer.cornerRadius = radius;
        blur.layer.masksToBounds = YES;
        [self addSubview:blur];
        [NSLayoutConstraint activateConstraints:@[
            [blur.topAnchor constraintEqualToAnchor:self.topAnchor],
            [blur.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
            [blur.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
            [blur.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        ]];

        UIView *tint = [[UIView alloc] initWithFrame:CGRectZero];
        tint.translatesAutoresizingMaskIntoConstraints = NO;
        tint.backgroundColor = [UIColor colorWithWhite:0.05 alpha:0.35];
        [blur.contentView addSubview:tint];
        [NSLayoutConstraint activateConstraints:@[
            [tint.topAnchor constraintEqualToAnchor:blur.contentView.topAnchor],
            [tint.bottomAnchor constraintEqualToAnchor:blur.contentView.bottomAnchor],
            [tint.leadingAnchor constraintEqualToAnchor:blur.contentView.leadingAnchor],
            [tint.trailingAnchor constraintEqualToAnchor:blur.contentView.trailingAnchor],
        ]];

        // ---- 头部
        UIImageView *head = [[UIImageView alloc] initWithImage:
            [UIImage imageWithData:[NSData dataWithBytes:kAvatarPNG length:kAvatarPNGSize]]];
        head.translatesAutoresizingMaskIntoConstraints = NO;
        head.contentMode = UIViewContentModeScaleAspectFill;
        head.layer.cornerRadius = 15 * FHScale();
        head.layer.masksToBounds = YES;

        UILabel *title = [[UILabel alloc] initWithFrame:CGRectZero];
        title.translatesAutoresizingMaskIntoConstraints = NO;
        title.text = @"鱼钩碰撞放大";
        title.textColor = UIColor.whiteColor;
        title.font = FHFont(17, UIFontWeightSemibold);

        _statusLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        _statusLabel.translatesAutoresizingMaskIntoConstraints = NO;
        _statusLabel.text = FHStatusText();
        _statusLabel.textColor = [UIColor colorWithWhite:0.78 alpha:1.0];
        _statusLabel.font = FHFont(12, UIFontWeightRegular);
        _statusLabel.numberOfLines = 2;

        UIStackView *headStack = [[UIStackView alloc] initWithArrangedSubviews:@[title, _statusLabel]];
        headStack.translatesAutoresizingMaskIntoConstraints = NO;
        headStack.axis = UILayoutConstraintAxisVertical;
        headStack.spacing = 3 * FHScale();

        UIStackView *header = [[UIStackView alloc] initWithArrangedSubviews:@[head, headStack]];
        header.translatesAutoresizingMaskIntoConstraints = NO;
        header.axis = UILayoutConstraintAxisHorizontal;
        header.spacing = 10 * FHScale();
        header.alignment = UIStackViewAlignmentCenter;

        // ---- 开关行
        UILabel *enLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        enLabel.translatesAutoresizingMaskIntoConstraints = NO;
        enLabel.text = @"启用放大";
        enLabel.textColor = UIColor.whiteColor;
        enLabel.font = FHFont(15, UIFontWeightMedium);

        _toggle = [[UISwitch alloc] initWithFrame:CGRectZero];
        _toggle.translatesAutoresizingMaskIntoConstraints = NO;
        _toggle.onTintColor = FHAccent();
        _toggle.on = FHEnabled();
        [_toggle addTarget:self action:@selector(onToggle:) forControlEvents:UIControlEventValueChanged];

        UIStackView *toggleRow = [[UIStackView alloc] initWithArrangedSubviews:@[enLabel, _toggle]];
        toggleRow.translatesAutoresizingMaskIntoConstraints = NO;
        toggleRow.axis = UILayoutConstraintAxisHorizontal;
        toggleRow.distribution = UIStackViewDistributionEqualSpacing;
        toggleRow.alignment = UIStackViewAlignmentCenter;

        // ---- 范围行
        UILabel *rangeLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        rangeLabel.translatesAutoresizingMaskIntoConstraints = NO;
        rangeLabel.text = @"碰撞范围";
        rangeLabel.textColor = UIColor.whiteColor;
        rangeLabel.font = FHFont(15, UIFontWeightMedium);

        _valueLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        _valueLabel.translatesAutoresizingMaskIntoConstraints = NO;
        _valueLabel.textColor = FHAccent();
        _valueLabel.font = FHFont(15, UIFontWeightSemibold);
        _valueLabel.textAlignment = NSTextAlignmentRight;

        UIStackView *rangeRow = [[UIStackView alloc] initWithArrangedSubviews:@[rangeLabel, _valueLabel]];
        rangeRow.translatesAutoresizingMaskIntoConstraints = NO;
        rangeRow.axis = UILayoutConstraintAxisHorizontal;
        rangeRow.distribution = UIStackViewDistributionEqualSpacing;
        rangeRow.alignment = UIStackViewAlignmentCenter;

        _slider = [[UISlider alloc] initWithFrame:CGRectZero];
        _slider.translatesAutoresizingMaskIntoConstraints = NO;
        _slider.minimumValue = FH_MIN_RANGE;
        _slider.maximumValue = FH_MAX_RANGE;
        _slider.value = FHRange();
        _slider.minimumTrackTintColor = FHAccent();
        _slider.maximumTrackTintColor = [UIColor colorWithWhite:1.0 alpha:0.25];
        [_slider addTarget:self action:@selector(onSlider:) forControlEvents:UIControlEventValueChanged];

        // ---- 快捷档
        _chips = [NSMutableArray array];
        NSArray<NSNumber *> *presets = @[@0.3, @0.5, @1.0, @1.5, @2.0];
        UIStackView *chipRow = [[UIStackView alloc] initWithFrame:CGRectZero];
        chipRow.translatesAutoresizingMaskIntoConstraints = NO;
        chipRow.axis = UILayoutConstraintAxisHorizontal;
        chipRow.distribution = UIStackViewDistributionFillEqually;
        chipRow.spacing = 8 * FHScale();
        for (NSNumber *n in presets) {
            UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
            b.translatesAutoresizingMaskIntoConstraints = NO;
            [b setTitle:[NSString stringWithFormat:@"%.1f", n.floatValue] forState:UIControlStateNormal];
            b.titleLabel.font = FHFont(13, UIFontWeightMedium);
            b.layer.cornerRadius = 15 * FHScale();
            b.layer.masksToBounds = YES;
            b.tag = (NSInteger)(n.floatValue * 100);
            [b addTarget:self action:@selector(onChip:) forControlEvents:UIControlEventTouchUpInside];
            [b.heightAnchor constraintEqualToConstant:[self chipHeight]].active = YES;
            [_chips addObject:b];
            [chipRow addArrangedSubview:b];
        }

        UILabel *note = [[UILabel alloc] initWithFrame:CGRectZero];
        note.translatesAutoresizingMaskIntoConstraints = NO;
        note.text = @"单位：格 · 0.3 为原版 · 贴图与线长不变 · 仅本地与好友联机";
        note.textColor = [UIColor colorWithWhite:0.7 alpha:1.0];
        note.font = FHFont(11, UIFontWeightRegular);
        note.numberOfLines = 2;

        UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:
            @[header, toggleRow, rangeRow, _slider, chipRow, note]];
        stack.translatesAutoresizingMaskIntoConstraints = NO;
        stack.axis = UILayoutConstraintAxisVertical;
        stack.spacing = 14 * FHScale();
        stack.alignment = UIStackViewAlignmentFill;
        [blur.contentView addSubview:stack];

        [NSLayoutConstraint activateConstraints:@[
            [head.widthAnchor constraintEqualToConstant:30 * FHScale()],
            [head.heightAnchor constraintEqualToConstant:30 * FHScale()],
            [stack.topAnchor constraintEqualToAnchor:blur.contentView.topAnchor constant:pad],
            [stack.bottomAnchor constraintEqualToAnchor:blur.contentView.bottomAnchor constant:-pad],
            [stack.leadingAnchor constraintEqualToAnchor:blur.contentView.leadingAnchor constant:pad],
            [stack.trailingAnchor constraintEqualToAnchor:blur.contentView.trailingAnchor constant:-pad],
        ]];

        [self refreshChips];
        [self refreshValue];
    }
    return self;
}

- (void)refreshValue {
    self.valueLabel.text = [NSString stringWithFormat:@"%.2f 格", FHRange()];
}

- (void)refreshChips {
    NSInteger cur = (NSInteger)lroundf(FHRange() * 100);
    for (UIButton *b in self.chips) {
        BOOL on = (b.tag == cur);
        b.backgroundColor = on ? FHAccent() : [UIColor colorWithWhite:1.0 alpha:0.14];
        [b setTitleColor:(on ? [UIColor colorWithWhite:0.08 alpha:1.0] : UIColor.whiteColor)
                forState:UIControlStateNormal];
    }
}

- (void)onToggle:(UISwitch *)s {
    FHSetEnabled(s.isOn);
    if (self.onChange) self.onChange();
}

- (void)onSlider:(UISlider *)s {
    FHSetRange(s.value);
    [self refreshValue];
    [self refreshChips];
    if (self.onChange) self.onChange();
}

- (void)onChip:(UIButton *)b {
    float v = (float)b.tag / 100.0f;
    FHSetRange(v);
    self.slider.value = v;
    [self refreshValue];
    [self refreshChips];
    if (self.onChange) self.onChange();
}

- (void)refreshStatus {
    self.statusLabel.text = FHStatusText();
}

@end

// ------------------------------------------------------------------ 控制器

@interface FHOverlayVC : UIViewController
- (void)refreshButtonState;
@end

@implementation FHOverlayVC {
    FHFloatButton *_button;
    FHPanelView *_panel;
    BOOL _panelOpen;
    CGPoint _panStart;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view = [[FHPassView alloc] initWithFrame:UIScreen.mainScreen.bounds];
    self.view.backgroundColor = UIColor.clearColor;

    CGFloat size = 60 * FHScale();
    _button = [[FHFloatButton alloc] initWithSize:size];
    [self.view addSubview:_button];

    _panel = [[FHPanelView alloc] init];
    _panel.hidden = YES;
    _panel.alpha = 0;
    [self.view addSubview:_panel];

    __weak FHOverlayVC *weakSelf = self;
    _panel.onChange = ^{ [weakSelf refreshButtonState]; };

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onTap)];
    [_button addGestureRecognizer:tap];
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPan:)];
    [_button addGestureRecognizer:pan];

    [self placeButtonDefault];
    [self refreshButtonState];
}

- (CGRect)safeRect {
    CGRect r = self.view.bounds;
    UIEdgeInsets ins = self.view.safeAreaInsets;
    return CGRectMake(ins.left, ins.top, r.size.width - ins.left - ins.right, r.size.height - ins.top - ins.bottom);
}

- (void)placeButtonDefault {
    CGRect safe = [self safeRect];
    CGFloat margin = 16 * FHScale();
    _button.frame = CGRectMake(CGRectGetMaxX(safe) - _button.bounds.size.width - margin,
                               CGRectGetMidY(safe) - _button.bounds.size.height / 2.0,
                               _button.bounds.size.width, _button.bounds.size.height);
}

- (void)refreshButtonState {
    [_button setActive:FHEnabled()];
    [_panel refreshStatus];
}

- (void)onTap {
    _panelOpen = !_panelOpen;
    if (_panelOpen) {
        CGFloat width = MIN(320 * FHScale(), CGRectGetWidth([self safeRect]) - 24);
        _panel.translatesAutoresizingMaskIntoConstraints = YES;
        _panel.frame = CGRectMake(0, 0, width, 10);
        CGSize fit = [_panel systemLayoutSizeFittingSize:CGSizeMake(width, 0)
                           withHorizontalFittingPriority:UILayoutPriorityRequired
                                verticalFittingPriority:UILayoutPriorityFittingSizeLevel];
        _panel.frame = CGRectMake(0, 0, width, MAX(fit.height, 60));
        [self layoutPanel];
        _panel.hidden = NO;
        [UIView animateWithDuration:0.18 animations:^{
            self->_panel.alpha = 1;
            self->_panel.transform = CGAffineTransformIdentity;
        }];
    } else {
        [UIView animateWithDuration:0.15 animations:^{
            self->_panel.alpha = 0;
        } completion:^(BOOL ok) { self->_panel.hidden = YES; }];
    }
    [self refreshButtonState];
}

- (void)layoutPanel {
    CGRect safe = [self safeRect];
    CGFloat gap = 12 * FHScale();
    CGSize ps = _panel.bounds.size;
    CGFloat x = CGRectGetMidX(_button.frame) - ps.width / 2.0;
    x = MAX(CGRectGetMinX(safe) + 8, MIN(x, CGRectGetMaxX(safe) - ps.width - 8));
    CGFloat y = CGRectGetMinY(_button.frame) - gap - ps.height;
    if (y < CGRectGetMinY(safe) + 8) {
        y = CGRectGetMaxY(_button.frame) + gap;
    }
    y = MIN(y, CGRectGetMaxY(safe) - ps.height - 8);
    _panel.frame = CGRectMake(x, y, ps.width, ps.height);
}

- (void)onPan:(UIPanGestureRecognizer *)g {
    UIView *v = _button;
    if (g.state == UIGestureRecognizerStateBegan) {
        _panStart = v.center;
    }
    CGPoint t = [g translationInView:self.view];
    CGRect safe = [self safeRect];
    CGFloat hw = v.bounds.size.width / 2.0, hh = v.bounds.size.height / 2.0;
    CGFloat cx = _panStart.x + t.x, cy = _panStart.y + t.y;
    cx = MAX(CGRectGetMinX(safe) + hw, MIN(cx, CGRectGetMaxX(safe) - hw));
    cy = MAX(CGRectGetMinY(safe) + hh, MIN(cy, CGRectGetMaxY(safe) - hh));
    v.center = CGPointMake(cx, cy);
    if (_panelOpen) [self layoutPanel];

    if (g.state == UIGestureRecognizerStateEnded || g.state == UIGestureRecognizerStateCancelled) {
        // 吸边
        CGFloat target = (cx < CGRectGetMidX(safe)) ? CGRectGetMinX(safe) + hw + 4 : CGRectGetMaxX(safe) - hw - 4;
        [UIView animateWithDuration:0.2 delay:0 usingSpringWithDamping:0.8 initialSpringVelocity:0.4 options:0 animations:^{
            v.center = CGPointMake(target, cy);
        } completion:^(BOOL ok) {
            if (self->_panelOpen) [self layoutPanel];
        }];
    }
}

- (void)viewWillTransitionToSize:(CGSize)size withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator {
    [super viewWillTransitionToSize:size withTransitionCoordinator:coordinator];
    [coordinator animateAlongsideTransition:^(id<UIViewControllerTransitionCoordinatorContext> ctx) {
        CGRect safe = [self safeRect];
        CGFloat hw = self->_button.bounds.size.width / 2.0, hh = self->_button.bounds.size.height / 2.0;
        CGFloat cx = self->_button.center.x, cy = self->_button.center.y;
        cx = MAX(CGRectGetMinX(safe) + hw, MIN(cx, CGRectGetMaxX(safe) - hw));
        cy = MAX(CGRectGetMinY(safe) + hh, MIN(cy, CGRectGetMaxY(safe) - hh));
        self->_button.center = CGPointMake(cx, cy);
        if (self->_panelOpen) [self layoutPanel];
    } completion:nil];
}

@end

// ------------------------------------------------------------------ 入口

static UIWindow *gWindow = nil;
static FHOverlayVC *gRoot = nil;

static UIWindowScene *FHCurrentScene(void) {
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
        if ([s isKindOfClass:UIWindowScene.class] &&
            s.activationState != UISceneActivationStateUnattached) {
            return (UIWindowScene *)s;
        }
    }
    return nil;
}

static void FHFloatWindowTryCreate(void) {
    if (gWindow) return;
    UIWindowScene *scene = FHCurrentScene();
    if (!scene) return;

    gRoot = [[FHOverlayVC alloc] init];
    gWindow = [[UIWindow alloc] initWithWindowScene:scene];
    gWindow.windowLevel = UIWindowLevelAlert + 100;
    gWindow.backgroundColor = UIColor.clearColor;
    gWindow.rootViewController = gRoot;
    gWindow.hidden = NO;      // 只显示，不抢游戏窗口的 key 身份
}

void FHFloatWindowShow(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        FHFloatWindowTryCreate();
        if (!gWindow) {
            // 场景还没起来，隔一会儿再试
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ FHFloatWindowShow(); });
        }
    });
}

void FHFloatWindowRefreshStatus(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [gRoot refreshButtonState];
    });
}
