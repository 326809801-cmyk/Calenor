#import "CalenorLyricSettingsView.h"
#import "CalenorChatLyrics.h"
#import "CalenorConfig.h"
#import "CalenorFontManager.h"
#import "CalenorLyricMode.h"
#import "CalenorTheme.h"
#import "CalenorWLTextView.h"
#import "CalenorWorldLyrics.h"
#import "CalenorGameCamera.h"
#import <math.h>

static UILabel *settingsLabel(NSString *text, CGFloat size, UIFontWeight weight, UIColor *color) {
    UILabel *label = [UILabel new];
    label.text = text;
    label.font = [UIFontMetrics.defaultMetrics scaledFontForFont:[UIFont systemFontOfSize:size weight:weight]];
    label.adjustsFontForContentSizeCategory = YES;
    label.textColor = color;
    label.numberOfLines = 0;
    label.lineBreakMode = NSLineBreakByWordWrapping;
    return label;
}

static UIStackView *column(CGFloat spacing) {
    UIStackView *stack = [UIStackView new];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = spacing;
    return stack;
}

static UIStackView *card(void) {
    UIStackView *stack = column(8);
    stack.layoutMarginsRelativeArrangement = YES;
    stack.directionalLayoutMargins = NSDirectionalEdgeInsetsMake(12, 16, 12, 16);
    stack.layer.cornerRadius = 12;
    stack.layer.cornerCurve = kCACornerCurveContinuous;
    // 紧凑、干净的平面分组卡：实色浅底 + 发丝描边；不堆渐变/高光/玻璃特效。
    // R43：设置分组卡统一走全插件液态玻璃材质（与主页控制台设置块同一套 applySettingsBlockStyle），
    // 不再用半透明白实心块，避免“别处玻璃、这里白块”的割裂感。
    [CalenorTheme applySettingsBlockStyle:stack];
    // R30 项19：卡片必须把 fx / veil / 顶部高光圈 / 行内装饰全部裁进自身圆角路径。
    // 主题层挂的顶部高光 `kCalenorTagGlassTopHi` 是矩形子视图，建壳时 bounds 仍为 .zero，
    // 其 frame 宽 = W − cornerRadius 会算出负值并停在卡片左缘（详见报告根因）；卡片自身
    // 不裁剪时，矩形端角会穿出圆角弧外，在卡片左缘 / 顶部露白线头。masksToBounds=YES 后
    // 所有直接子视图/子层被裁到 bounds + 连续圆角构成的圆角矩形路径内，而不是把线调细/调淡。
    stack.clipsToBounds = YES;
    return stack;
}

static CGFloat finiteClamp(CGFloat value, CGFloat lo, CGFloat hi, CGFloat fallback) {
    return isfinite(value) ? MIN(hi, MAX(lo, value)) : fallback;
}

static UIImage *lyricSwatch(NSInteger palette) {
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(14, 14)];
    UIImage *image = [renderer imageWithActions:^(__unused UIGraphicsImageRendererContext *context) {
        UIBezierPath *dot = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(1, 1, 12, 12)];
        [CalenorWLTextColor(palette) setFill];
        [[UIColor colorWithWhite:.15 alpha:.25] setStroke];
        [dot fill];
        [dot stroke];
    }];
    return [image imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
}

@interface CalenorLyricPreview : UIView
- (void)applyAppearanceForMode:(CalenorLyricModeValue)mode;
@end

@implementation CalenorLyricPreview {
    UILabel *_kicker;
    UILabel *_modeBadge;
    UILabel *_echo;
    UIView *_stage;
    UIView *_plane;
    CalenorWLTextView *_sample;
    CalenorLyricModeValue _mode;
}

+ (Class)layerClass { return CAGradientLayer.class; }

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.clipsToBounds = YES;
    self.isAccessibilityElement = YES;
    self.accessibilityLabel = @"歌词效果预览：让声音穿过夜色";
    self.layer.cornerRadius = 16;
    self.layer.cornerCurve = kCACornerCurveContinuous;
    CAGradientLayer *gradient = (CAGradientLayer *)self.layer;
    gradient.colors = @[(id)[UIColor colorWithRed:.07 green:.10 blue:.18 alpha:1].CGColor,
                        (id)[UIColor colorWithRed:.20 green:.16 blue:.37 alpha:1].CGColor,
                        (id)[UIColor colorWithRed:.07 green:.20 blue:.27 alpha:1].CGColor];
    gradient.locations = @[@0, @0.58, @1];
    gradient.startPoint = CGPointMake(0, 0);
    gradient.endPoint = CGPointMake(1, 1);
    _kicker = settingsLabel(@"歌词预览", 12, UIFontWeightSemibold, UIColor.whiteColor);
    _kicker.numberOfLines = 1;
    _modeBadge = settingsLabel(@"", 11, UIFontWeightMedium, [UIColor colorWithWhite:1 alpha:0.82]);
    _modeBadge.numberOfLines = 1;
    _modeBadge.textAlignment = NSTextAlignmentRight;
    _echo = settingsLabel(@"风把旋律留在远方", 12, UIFontWeightMedium, [UIColor colorWithWhite:1 alpha:0.55]);
    _echo.textAlignment = NSTextAlignmentCenter;
    _echo.numberOfLines = 1;
    _stage = [UIView new];
    _plane = [UIView new];
    _sample = [CalenorWLTextView new];
    [_plane addSubview:_sample];
    [_stage addSubview:_plane];
    [self addSubview:_stage];
    [self addSubview:_kicker];
    [self addSubview:_modeBadge];
    [self addSubview:_echo];
    return self;
}

- (void)applyAppearanceForMode:(CalenorLyricModeValue)mode {
    _mode = mode;
    _modeBadge.text = mode == CalenorLyricModeOff ? @"3D 示例" : (mode == CalenorLyricMode2D ? @"2D 聊天栏" : @"3D 空间");
    CalenorConfig *cfg = [CalenorConfig shared];
    CalenorFontManager *fonts = [CalenorFontManager shared];
    UIFont *font = [fonts fontForDisplay:fonts.currentDisplayName size:CalenorWLTextPointSize]
        ?: [UIFont systemFontOfSize:CalenorWLTextPointSize weight:UIFontWeightSemibold];
    UIColor *color = CalenorWLTextColor(mode == CalenorLyricMode2D ? 0 : cfg.worldLyricsColor);
    // 预览与实机口径一致：2D 由 lyr2_glow 调中性描边强度；3D 在性能模式下实机强制关柔光，预览同样关。
    BOOL glow = mode == CalenorLyricMode2D ? [cfg boolForKey:@"lyr2_glow" default:YES]
                                           : (cfg.worldLyricsGlow && !cfg.perfMode);
    [_sample applyLine:@"让声音穿过夜色" font:font color:color glow:glow];
    [self setNeedsLayout];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width, h = self.bounds.size.height;
    if (w <= 1 || h <= 1) return;
    _kicker.frame = CGRectMake(16, 9, w * .42, 23);
    _modeBadge.frame = CGRectMake(w * .45, 9, MAX(1, w * .55 - 16), 23);
    _echo.hidden = h < 115;
    _echo.frame = CGRectMake(14, 44, MAX(1, w - 28), 19);
    _stage.frame = CGRectMake(0, 25, w, MAX(1, h - 29));
    CGSize canvas = [_sample canvasSizeWithMaximumWidth:320];
    CGSize viewport = _stage.bounds.size;
    _plane.bounds = (CGRect){CGPointZero, canvas};
    _plane.layer.position = CGPointZero;
    _sample.frame = _plane.bounds;
    CalenorConfig *cfg = [CalenorConfig shared];
    CATransform3D t = CATransform3DIdentity;
    if (_mode == CalenorLyricMode2D) {
        CGFloat scale = finiteClamp([cfg floatForKey:@"lyr2_scale" default:1], .5, 3.2, 1);
        t.m11 = t.m22 = MIN(w * .88 / MAX(1, canvas.width), scale * .62);
        t.m41 = w * (.5 + finiteClamp([cfg floatForKey:@"lyr2_x" default:0], -.5, .5, 0) * .25);
        t.m42 = viewport.height * (.46 + finiteClamp([cfg floatForKey:@"lyr2_y" default:.62], 0, 1, .62) * .27);
    } else {
        float distance = (float)finiteClamp(cfg.worldLyricsBaseDist, 2, 20, 5);
        float blockHeight = (float)finiteClamp(cfg.worldLyricsBlockHeight, .35, 2.20, .60);
        float x = (float)finiteClamp(cfg.worldLyricsOffX, -6, 6, 0) * .30f;
        float y = (float)finiteClamp(cfg.worldLyricsOffY, -6, 6, 0.0f) * .23f - distance * .095f;
        CalenorWLCamera camera = CalenorWLMakeLocalCamera(0, 0, (float)(w / viewport.height));
        CalenorWLPlane sample = {0};
        CalenorWLPlacePlane(&sample, camera, (simd_float3){x, y, -distance}, -.16f, 1, 0);
        float desiredUnits = blockHeight / (float)MAX(1, canvas.height);
        float units = CalenorWLFitUnits(canvas, desiredUnits, distance, camera);
        if (!CalenorWLProjectPlane(sample, camera, viewport, canvas, units, 0, &t, NULL)) {
            t.m11 = t.m22 = MIN(w * .82 / MAX(1, canvas.width), .62);
            t.m41 = w * .5; t.m42 = viewport.height * .67;
        }
    }
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _plane.layer.transform = t;
    [CATransaction commit];
}

@end

typedef void (^CalenorLyricValueChange)(float value);

@interface CalenorLyricSettingsView ()
// P0-1：本视图挂到滚动视图的约束唯一化缓存；重复 install 前先 deactivate 旧约束，杜绝同一属性重复激活。
@property (nonatomic, strong) NSMutableArray<NSLayoutConstraint *> *installedLayoutConstraints;
@end

@implementation CalenorLyricSettingsView {
    UIStackView *_body;
    UIStackView *_sections;
    UISearchTextField *_search;
    UIStackView *_modeCapsuleRow;
    NSArray<UIButton *> *_modeCapsules;
    UIView *_statusCapsule;
    CalenorLyricPreview *_preview;
    UILabel *_cameraStatus;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.accessibilityIdentifier = @"calenor.lyrics.settings";
    _body = column(10);
    _body.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:_body];
    // R37：铺满右侧内容区宽度，不再居中收窄留大块空白；窄屏时保持最小边距。
    [NSLayoutConstraint activateConstraints:@[
        [_body.topAnchor constraintEqualToAnchor:self.topAnchor constant:2],
        [_body.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-14],
        [_body.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:2],
        [_body.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-2],
    ]];

    UILabel *title = settingsLabel(@"歌词显示", 17, UIFontWeightSemibold, CalenorTheme.labelColor);
    title.accessibilityTraits |= UIAccessibilityTraitHeader;
    [_body addArrangedSubview:title];
    // U-6：模式三枚等宽玻璃胶囊（图标 + 标题）。选中=强调柔底+强调描边，未选=浅磨砂+细描边。
    NSArray<NSString *> *modeTitles = @[@"关闭", @"2D 聊天栏", @"3D 空间"];
    NSArray<NSString *> *modeIcons = @[@"power", @"bubble.left.and.bubble.right", @"cube"];
    NSMutableArray<UIButton *> *capsules = [NSMutableArray array];
    _modeCapsuleRow = [UIStackView new];
    _modeCapsuleRow.distribution = UIStackViewDistributionFillEqually;
    _modeCapsuleRow.spacing = 4;
    (void)modeIcons;
    for (NSInteger i = 0; i < 3; i++) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        b.tag = i;
        [b setTitle:modeTitles[i] forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
        b.layer.cornerRadius = 9;
        b.layer.cornerCurve = kCACornerCurveContinuous;
        b.layer.masksToBounds = YES;
        [b.heightAnchor constraintEqualToConstant:40].active = YES;
        b.accessibilityLabel = modeTitles[i];
        b.accessibilityIdentifier = [NSString stringWithFormat:@"calenor.lyrics.mode.%ld", (long)i];
        [b addTarget:self action:@selector(modeCapsuleTapped:) forControlEvents:UIControlEventTouchUpInside];
        [CalenorTheme applySettingsBlockStyle:b];
        [capsules addObject:b];
        [_modeCapsuleRow addArrangedSubview:b];
    }
    _modeCapsules = [capsules copy];
    [_body addArrangedSubview:_modeCapsuleRow];

    _preview = [CalenorLyricPreview new];
    _preview.translatesAutoresizingMaskIntoConstraints = NO;
    UIView *previewHost = [[UIView alloc] init];
    previewHost.backgroundColor = UIColor.clearColor;
    [previewHost addSubview:_preview];
    [NSLayoutConstraint activateConstraints:@[
        [_preview.topAnchor constraintEqualToAnchor:previewHost.topAnchor],
        [_preview.bottomAnchor constraintEqualToAnchor:previewHost.bottomAnchor],
        [_preview.leadingAnchor constraintEqualToAnchor:previewHost.leadingAnchor],
        [_preview.trailingAnchor constraintEqualToAnchor:previewHost.trailingAnchor],
        [_preview.heightAnchor constraintEqualToConstant:170.0],
    ]];
    [_body addArrangedSubview:previewHost];

    // UISearchTextField 为 iOS16+；更低版本类不存在时 new 返回 nil，这里整体跳过，
    // 避免向 UIStackView addArrangedSubview:nil / 给 nil 锚点加约束造成异常。
    _search = [UISearchTextField new];
    if (_search) {
        _search.placeholder = @"搜索设置";
        _search.accessibilityIdentifier = @"calenor.lyrics.search";
        _search.font = [UIFont systemFontOfSize:14];
        [_search.heightAnchor constraintEqualToConstant:38].active = YES;
        [_search addTarget:self action:@selector(rebuildSections) forControlEvents:UIControlEventEditingChanged];
        _search.backgroundColor = UIColor.clearColor;
        _search.layer.cornerRadius = 10.0;
        _search.layer.cornerCurve = kCACornerCurveContinuous;
        _search.layer.masksToBounds = YES;
        [CalenorTheme applySettingsBlockStyle:_search];
        [_body addArrangedSubview:_search];
    }
    _sections = column(10);
    [_body addArrangedSubview:_sections];

    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(modeChanged:)
        name:CalenorLyricModeDidChangeNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(fontChanged:)
        name:CalenorLyricFontDidChangeNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(cameraChanged:)
        name:CalenorGameCameraStatusDidChangeNotification object:nil];
    [self modeChanged:nil];
    return self;
}

- (void)dealloc { [NSNotificationCenter.defaultCenter removeObserver:self]; }

// P0-1 第二轮：递归解开整棵旧子树拥有的约束（首轮只解一层直接子视图，嵌套行/卡片里
// 更深层后代持有的约束会残留）。约束两端都在待拆子树内时，随子树离层即可释放；这里主动
// deactivate 是兜底，避免旧一代约束未及时解绑就被新一代同属性约束激活。
// R32 跷跷板断根：除视图自有约束外，一并清掉挂在父视图上、引用本节点的约束（首轮只枚举
// view.constraints，父视图持有的同属性约束漏网，重复 rebuild 后两条同属性约束同时激活 →
// NSLayoutConstraint mutuallyExclusiveConstraints SIGABRT）。
- (void)calenorDetachConstraintsInSubtree:(UIView *)view {
    NSMutableArray<NSLayoutConstraint *> *toDeactivate = [NSMutableArray array];
    [self calenorCollectConstraintsInSubtree:view into:toDeactivate];
    if (toDeactivate.count) [NSLayoutConstraint deactivateConstraints:toDeactivate];
}

- (void)calenorCollectConstraintsInSubtree:(UIView *)view into:(NSMutableArray<NSLayoutConstraint *> *)out {
    for (NSLayoutConstraint *c in view.constraints) [out addObject:c];
    UIView *sup = view.superview;
    for (NSLayoutConstraint *c in sup.constraints) {
        if (c.firstItem == view || c.secondItem == view) [out addObject:c];
    }
    for (UIView *sub in view.subviews) [self calenorCollectConstraintsInSubtree:sub into:out];
}

- (void)detachFromSuperview {
    if (self.superview) {
        // 只清挂在旧 superview（滚动视图/其 layout guide）上、引用本视图的约束；
        // 持久内层子树的自有约束不解（视图单例复用，重挂后仍需这些锚点排版）。
        UIView *oldSuper = self.superview;
        NSMutableArray<NSLayoutConstraint *> *superRefs = [NSMutableArray array];
        for (NSLayoutConstraint *c in oldSuper.constraints) {
            if (c.firstItem == self || c.secondItem == self) [superRefs addObject:c];
        }
        if (superRefs.count) [NSLayoutConstraint deactivateConstraints:superRefs];
        [NSLayoutConstraint deactivateConstraints:self.installedLayoutConstraints ?: @[]];
        self.installedLayoutConstraints = nil;
        [self removeFromSuperview];
    }
}

// R32 跷跷板自检：递归标记「同时存在激活约束 且 未关闭 translatesAutoresizingMaskIntoConstraints
// （即被手写 frame 定位）」的混合视图。纯 AL 页应恒为空；只在 rebuild/自检时调用一次，不进每帧。
- (NSArray<NSString *> *)layoutMixedViews {
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    [self collectMixedViewsIn:self into:out];
    return out;
}

- (void)collectMixedViewsIn:(UIView *)view into:(NSMutableArray<NSString *> *)out {
    if (view.constraints.count > 0 && view.translatesAutoresizingMaskIntoConstraints) {
        NSString *name = view.accessibilityIdentifier ?: NSStringFromClass(view.class);
        [out addObject:name];
    }
    for (UIView *sub in view.subviews) [self collectMixedViewsIn:sub into:out];
}

- (void)installInScrollView:(UIScrollView *)scrollView {
    // P0-1：重复挂接（设置页反复进出/类目切换）前，先解掉上一轮缓存的约束并离层，
    // 避免同一 top/bottom/leading/trailing/width 属性被两套约束同时激活而 abort。
    [self detachFromSuperview];
    self.translatesAutoresizingMaskIntoConstraints = NO;
    scrollView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    [scrollView addSubview:self];
    // A4：内容底部留 28pt 滚动内边距，末行（开关/滑杆/恢复按钮）完整露出、不被宿主底缘或播放条裁切；
    // 已有更大的底部 inset（如 Dango 布局播放条让位 112）保留不覆盖。
    UIEdgeInsets insets = scrollView.contentInset;
    if (insets.bottom < 28.0) insets.bottom = 28.0;
    scrollView.contentInset = insets;
    scrollView.scrollIndicatorInsets = insets;
    UILayoutGuide *guide = scrollView.contentLayoutGuide;
    NSLayoutConstraint *compactPreview = [_preview.heightAnchor
        constraintLessThanOrEqualToAnchor:scrollView.frameLayoutGuide.heightAnchor multiplier:.39];
    compactPreview.priority = UILayoutPriorityRequired - 1;
    NSMutableArray<NSLayoutConstraint *> *c = [NSMutableArray arrayWithArray:@[
        [self.topAnchor constraintEqualToAnchor:guide.topAnchor], [self.bottomAnchor constraintEqualToAnchor:guide.bottomAnchor],
        [self.leadingAnchor constraintEqualToAnchor:guide.leadingAnchor], [self.trailingAnchor constraintEqualToAnchor:guide.trailingAnchor],
        [self.widthAnchor constraintEqualToAnchor:scrollView.frameLayoutGuide.widthAnchor], compactPreview,
    ]];
    [NSLayoutConstraint activateConstraints:c];
    self.installedLayoutConstraints = c;
}

- (void)modeCapsuleTapped:(UIButton *)sender {
    [CalenorLyricMode shared].mode = (CalenorLyricModeValue)sender.tag;
}

- (void)styleModeCapsules {
    CalenorLyricModeValue mode = [CalenorLyricMode shared].mode;
    for (UIButton *b in _modeCapsules) {
        BOOL on = (b.tag == (NSInteger)mode);
        // 选中只给很淡的强调色玻璃染色 + 强调字色，不再铺整块紫色实底
        b.backgroundColor = on ? [[[CalenorTheme shared] accentColor] colorWithAlphaComponent:0.16] : UIColor.clearColor;
        b.layer.borderColor = (on ? [[CalenorTheme shared] accentColor] : [UIColor colorWithWhite:1.0 alpha:0.16]).CGColor;
        [b setTitleColor:on ? [CalenorTheme shared].accentColor : CalenorTheme.labelColor forState:UIControlStateNormal];
        b.tintColor = on ? [CalenorTheme shared].accentColor : CalenorTheme.secondaryLabelColor;
    }
}

- (void)modeChanged:(__unused NSNotification *)notification {
    CalenorLyricModeValue mode = [CalenorLyricMode shared].mode;
    [self styleModeCapsules];
    [_preview applyAppearanceForMode:mode];
    [self rebuildSections];
}

- (void)fontChanged:(__unused NSNotification *)notification {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self fontChanged:nil]; });
        return;
    }
    [_preview applyAppearanceForMode:[CalenorLyricMode shared].mode];
    // R46：字体选择来自 UIMenu action；延后一拍重建分区，避免在菜单回调内拆掉承载菜单的按钮/约束造成重入。
    __weak CalenorLyricSettingsView *weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        CalenorLyricSettingsView *strong = weakSelf;
        if (strong) [strong rebuildSections];
    });
}

- (void)cameraChanged:(__unused NSNotification *)notification {
    // R34：相机状态通知可能来自后台采样线程，UI 更新统一回主线程。
    __weak typeof(self) wself = self;
    void (^apply)(void) = ^{ __strong typeof(wself) self = wself; if (!self || !self->_cameraStatus) return; self->_cameraStatus.text = CalenorGameCameraStatusText(); };
    if ([NSThread isMainThread]) apply(); else dispatch_async(dispatch_get_main_queue(), apply);
}

- (BOOL)matches:(NSString *)keywords {
    NSString *query = [_search.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return !query.length || [keywords localizedCaseInsensitiveContainsString:query];
}

- (void)addGroup:(UIStackView *)group title:(NSString *)title {
    if (!group.arrangedSubviews.count) return;
    UILabel *heading = settingsLabel(title, 12, UIFontWeightSemibold, CalenorTheme.secondaryLabelColor);
    heading.accessibilityTraits |= UIAccessibilityTraitHeader;
    [_sections addArrangedSubview:heading];
    [_sections setCustomSpacing:5 afterView:heading];
    [_sections addArrangedSubview:group];
}

- (UIMenu *)makeFontMenuForCurrent:(NSString *)current {
    CalenorFontManager *fonts = [CalenorFontManager shared];
    NSMutableArray<UIAction *> *items = [NSMutableArray array];
    for (NSString *name in CalenorFontManager.displayNames) {
        BOOL available = [fonts isDisplayAvailable:name];
        NSString *resolved = [fonts resolvedDisplayNameForDisplay:name];
        NSString *label = !available ? [name stringByAppendingString:@"（暂不可用）"]
            : (![resolved isEqualToString:name] ? [NSString stringWithFormat:@"%@（%@替代）", name, resolved] : name);
        UIAction *action = [UIAction actionWithTitle:label image:nil identifier:nil handler:^(__unused UIAction *a) {
            [fonts setCurrentDisplayName:name];
        }];
        action.attributes = available ? 0 : UIMenuElementAttributesDisabled;
        action.state = [name isEqualToString:current] ? UIMenuElementStateOn : UIMenuElementStateOff;
        [items addObject:action];
    }
    return [UIMenu menuWithTitle:@"歌词字体" children:items];
}

- (void)willMoveToWindow:(UIWindow *)newWindow {
    [super willMoveToWindow:newWindow];
    UIButton *picker = (UIButton *)[self viewWithTag:0x4C46];
    if (!picker) return;
    if (newWindow == nil) {
        // 退出设置页/折壳时释放菜单，避免持有旧字体可用性与旧视图；重新挂载时按当前字体重建唯一菜单。
        picker.menu = nil;
        picker.showsMenuAsPrimaryAction = NO;
    } else if (!picker.menu) {
        NSString *current = [CalenorFontManager shared].currentDisplayName;
        picker.menu = [self makeFontMenuForCurrent:current];
        picker.showsMenuAsPrimaryAction = YES;
    }
}

- (UIButton *)fontPicker {
    CalenorFontManager *fonts = [CalenorFontManager shared];
    NSString *current = fonts.currentDisplayName;
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.tag = 0x4C46;
    [button setTitle:[NSString stringWithFormat:@"歌词字体 · %@", current] forState:UIControlStateNormal];
    [button setImage:[UIImage systemImageNamed:@"textformat"] forState:UIControlStateNormal];
    button.imageEdgeInsets = UIEdgeInsetsMake(0, -2, 0, 2);
    button.titleEdgeInsets = UIEdgeInsetsMake(0, 5, 0, -5);
    [button setTitleColor:CalenorTheme.labelColor forState:UIControlStateNormal];
    button.tintColor = [CalenorTheme shared].accentColor;
    button.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeading;
    button.titleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
    button.titleLabel.adjustsFontForContentSizeCategory = YES;
    button.titleLabel.numberOfLines = 0;
    button.titleLabel.lineBreakMode = NSLineBreakByWordWrapping;
    button.accessibilityLabel = @"歌词字体";
    button.accessibilityValue = current;
    [button.heightAnchor constraintGreaterThanOrEqualToConstant:44.0].active = YES;
    button.contentEdgeInsets = UIEdgeInsetsMake(8, 2, 8, 2);
    button.menu = [self makeFontMenuForCurrent:current];
    button.showsMenuAsPrimaryAction = YES;
    return button;
}

- (void)refreshOverlay:(BOOL)world appearance:(BOOL)appearance {
    if (world) [[CalenorWorldLyrics shared] reloadFromConfig];
    else [[CalenorChatLyricsManager shared] reloadAppearance];
    if (appearance) [_preview applyAppearanceForMode:[CalenorLyricMode shared].mode];
    else [_preview setNeedsLayout];
}

- (void)addSlider:(NSString *)title keywords:(NSString *)keywords
           value:(float)value min:(float)minimum max:(float)maximum step:(float)step
          format:(NSString *)format factor:(float)factor world:(BOOL)world enabled:(BOOL)enabled
          change:(CalenorLyricValueChange)change to:(UIStackView *)group {
    if (![self matches:[NSString stringWithFormat:@"%@ %@", title, keywords]]) return;
    UIStackView *row = column(6);
    row.alpha = enabled ? 1 : .45;
    [row.heightAnchor constraintGreaterThanOrEqualToConstant:44.0].active = YES;
    UILabel *name = settingsLabel(title, 13, UIFontWeightRegular, enabled ? CalenorTheme.labelColor : CalenorTheme.secondaryLabelColor);
    name.numberOfLines = 0;
    name.lineBreakMode = NSLineBreakByWordWrapping;
    [name setContentHuggingPriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    [name setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    UILabel *number = settingsLabel(@"", 11.5, UIFontWeightMedium, [CalenorTheme shared].accentColor);
    number.font = [UIFont monospacedDigitSystemFontOfSize:11.5 weight:UIFontWeightMedium];
    number.textAlignment = NSTextAlignmentRight;
    [number setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [number setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    UIStackView *header = [[UIStackView alloc] initWithArrangedSubviews:@[name, number]];
    header.axis = UILayoutConstraintAxisHorizontal;
    header.alignment = UIStackViewAlignmentCenter;
    header.spacing = 8;
    [row addArrangedSubview:header];

    UISlider *slider = [UISlider new];
    slider.enabled = enabled;
    slider.minimumValue = minimum;
    slider.maximumValue = maximum;
    slider.value = (float)finiteClamp(value, minimum, maximum, minimum);
    slider.minimumTrackTintColor = [CalenorTheme shared].accentColor;
    slider.accessibilityLabel = title;
    number.text = [NSString stringWithFormat:format, slider.value * factor];
    slider.accessibilityValue = number.text;
    [slider.heightAnchor constraintGreaterThanOrEqualToConstant:44.0].active = YES;
    __weak CalenorLyricSettingsView *weakSelf = self;
    [slider addAction:[UIAction actionWithHandler:^(UIAction *action) {
        UISlider *sender = (UISlider *)action.sender;
        sender.value = (float)finiteClamp(roundf(sender.value / step) * step, minimum, maximum, minimum);
        number.text = [NSString stringWithFormat:format, sender.value * factor];
        sender.accessibilityValue = number.text;
        change(sender.value);
        [weakSelf refreshOverlay:world appearance:NO];
    }] forControlEvents:UIControlEventValueChanged];
    [slider addAction:[UIAction actionWithHandler:^(__unused UIAction *action) {
        [[CalenorConfig shared] saveNow];
    }] forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];

    // 滑杆独立成行；两侧 ± 按钮走 intrinsicContentSize + contentEdgeInsets，并以 44pt 最小触控区兜底。
    UIStackView *controls = [[UIStackView alloc] initWithArrangedSubviews:@[slider]];
    controls.axis = UILayoutConstraintAxisHorizontal;
    controls.alignment = UIStackViewAlignmentCenter;
    controls.spacing = 8;
    __weak UISlider *weakSlider = slider;
    for (NSInteger direction = -1; direction <= 1; direction += 2) {
        UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
        button.enabled = enabled;
        button.alpha = enabled ? 1 : .5;
        [button setTitle:(direction < 0 ? @"−" : @"+") forState:UIControlStateNormal];
        button.tintColor = [CalenorTheme shared].accentColor;
        button.titleLabel.font = [UIFont systemFontOfSize:18 weight:UIFontWeightSemibold];
        button.titleLabel.adjustsFontForContentSizeCategory = YES;
        button.backgroundColor = [CalenorTheme shared].accentSoftColor;
        button.layer.cornerRadius = 8;
        button.contentEdgeInsets = UIEdgeInsetsMake(10, 10, 10, 10);
        [button setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
        [button setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
        [button setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisVertical];
        [button setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisVertical];
        [button.widthAnchor constraintGreaterThanOrEqualToConstant:44.0].active = YES;
        [button.heightAnchor constraintGreaterThanOrEqualToConstant:44.0].active = YES;
        button.accessibilityLabel = [NSString stringWithFormat:@"%@%@", direction < 0 ? @"减小" : @"增大", title];
        [button addAction:[UIAction actionWithHandler:^(__unused UIAction *action) {
            UISlider *target = weakSlider;
            target.value += step * direction;
            [target sendActionsForControlEvents:UIControlEventValueChanged];
            [[CalenorConfig shared] saveNow];
        }] forControlEvents:UIControlEventTouchUpInside];
        [controls addArrangedSubview:button];
    }
    [row addArrangedSubview:controls];
    [group addArrangedSubview:row];
}

- (void)addToggle:(NSString *)title keywords:(NSString *)keywords on:(BOOL)on world:(BOOL)world
       appearance:(BOOL)appearance change:(CalenorLyricValueChange)change to:(UIStackView *)group {
    if (![self matches:[NSString stringWithFormat:@"%@ %@", title, keywords]]) return;
    UILabel *name = settingsLabel(title, 13, UIFontWeightRegular, CalenorTheme.labelColor);
    name.numberOfLines = 0;
    name.lineBreakMode = NSLineBreakByWordWrapping;
    [name setContentHuggingPriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    [name setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    UISwitch *toggle = [UISwitch new];
    toggle.on = on;
    toggle.onTintColor = [CalenorTheme shared].accentColor;
    toggle.accessibilityLabel = title;
    // 开关保持系统尺寸与固有比例，横纵轴都高 hugging / 高 compression resistance，避免被标题挤压变形。
    [toggle setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [toggle setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [toggle setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisVertical];
    [toggle setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisVertical];
    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[name, toggle]];
    row.alignment = UIStackViewAlignmentCenter;
    row.distribution = UIStackViewDistributionFill;
    row.spacing = 12;
    [row.heightAnchor constraintGreaterThanOrEqualToConstant:44.0].active = YES;
    [group addArrangedSubview:row];
    __weak CalenorLyricSettingsView *weakSelf = self;
    [toggle addAction:[UIAction actionWithHandler:^(UIAction *action) {
        change(((UISwitch *)action.sender).on);
        [[CalenorConfig shared] saveNow];
        [weakSelf refreshOverlay:world appearance:appearance];
    }] forControlEvents:UIControlEventValueChanged];
}

- (void)buildWorldControls {
    CalenorConfig *cfg = [CalenorConfig shared];
    UIStackView *look = card();
    if ([self matches:@"3D 空间 文字颜色 白色 紫色 青色 淡紫 薄荷"]) {
        [look addArrangedSubview:settingsLabel(@"文字颜色", 14, UIFontWeightMedium, CalenorTheme.labelColor)];
        UIStackView *colors = [UIStackView new];
        colors.distribution = UIStackViewDistributionFillEqually;
        colors.spacing = 6;
        NSArray<NSString *> *names = @[@"月白", @"淡紫", @"薄荷"];
        NSInteger palette = cfg.worldLyricsColor >= 0 && cfg.worldLyricsColor < (NSInteger)names.count ? cfg.worldLyricsColor : 0;
        for (NSInteger index = 0; index < (NSInteger)names.count; index++) {
            UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
            button.tag = index;
            [button setImage:lyricSwatch(index) forState:UIControlStateNormal];
            [button setTitle:names[index] forState:UIControlStateNormal];
            [button setTitleColor:CalenorTheme.labelColor forState:UIControlStateNormal];
            button.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
            button.titleEdgeInsets = UIEdgeInsetsMake(0, 3, 0, -3);
            button.layer.cornerRadius = 8;
            button.layer.borderWidth = 1;
            button.accessibilityLabel = names[index];
            [button.heightAnchor constraintGreaterThanOrEqualToConstant:38].active = YES;
            [button addTarget:self action:@selector(colorSelected:) forControlEvents:UIControlEventTouchUpInside];
            [self styleSwatch:button selected:index == palette];
            [colors addArrangedSubview:button];
        }
        [look addArrangedSubview:colors];
    }
    [self addToggle:@"文字柔光" keywords:@"3D 空间 光晕 辉光" on:cfg.worldLyricsGlow world:YES appearance:YES
              change:^(float v) { cfg.worldLyricsGlow = v != 0; } to:look];
    [self addGroup:look title:@"3D · 外观"];

    UIStackView *position = card();
    [self addSlider:@"世界尺寸（格）" keywords:@"3D 空间 方块 格数 字高 尺寸" value:cfg.worldLyricsBlockHeight min:.35 max:2.20 step:.01 format:@"%.2f" factor:1 world:YES enabled:YES
             change:^(float v) { cfg.worldLyricsBlockHeight = v; } to:position];
    [self addSlider:@"投影距离（格）" keywords:@"3D 空间 显示距离 离人距离 远近 方块" value:cfg.worldLyricsBaseDist min:2 max:20 step:.25 format:@"%.2f" factor:1 world:YES enabled:YES
             change:^(float v) { cfg.worldLyricsBaseDist = v; } to:position];
    [self addSlider:@"水平位置（格）" keywords:@"3D 空间 左右 随机 X 轴 方块" value:cfg.worldLyricsOffX min:-6 max:6 step:.05 format:@"%+.2f" factor:1 world:YES enabled:YES
             change:^(float v) { cfg.worldLyricsOffX = v; } to:position];
    [self addSlider:@"垂直位置（格）" keywords:@"3D 空间 上下 Y 轴 方块" value:cfg.worldLyricsOffY min:-6 max:6 step:.05 format:@"%+.2f" factor:1 world:YES enabled:YES
             change:^(float v) { cfg.worldLyricsOffY = v; } to:position];
    [self addGroup:position title:@"3D · 位置与大小"];

    UIStackView *motion = card();
    __weak CalenorLyricSettingsView *weakSelf = self;
    [self addToggle:@"随机位置刷新" keywords:@"3D 空间 随机 换边 散布 准星周围 左上 左中 左下 右上 右中 右下" on:cfg.worldLyricsRandomSpawn world:YES appearance:NO
              change:^(float v) { cfg.worldLyricsRandomSpawn = v != 0; [weakSelf rebuildSections]; } to:motion];
    [self addSlider:@"随机范围" keywords:@"3D 空间 随机 槽位 环半径 散布 范围 换边 幅度" value:cfg.worldLyricsRandomRange min:0 max:1 step:.01 format:@"%.0f%%" factor:100 world:YES enabled:cfg.worldLyricsRandomSpawn
             change:^(float v) { cfg.worldLyricsRandomRange = v; } to:motion];
    [self addToggle:@"呼吸动效" keywords:@"3D 空间 浮动 缩放" on:cfg.worldLyricsBreathOn world:YES appearance:NO
              change:^(float v) { cfg.worldLyricsBreathOn = v != 0; } to:motion];
    [self addToggle:@"柔光底" keywords:@"F 线 歌词 贴图 柔光 脉冲 辉光" on:[cfg boolForKey:@"wl_fx_glow" default:YES] world:YES appearance:NO
              change:^(float v) { [cfg setBool:v != 0 forKey:@"wl_fx_glow"]; } to:motion];
    [self addToggle:@"刷新弹跳" keywords:@"F 线 歌词 刷新 弹跳 关键帧 动画" on:[cfg boolForKey:@"wl_fx_bounce" default:YES] world:YES appearance:NO
              change:^(float v) { [cfg setBool:v != 0 forKey:@"wl_fx_bounce"]; } to:motion];
    [self addToggle:@"刷新微粒" keywords:@"F 线 歌词 粒子 微粒 burst" on:[cfg boolForKey:@"wl_fx_burst" default:NO] world:YES appearance:NO
              change:^(float v) { [cfg setBool:v != 0 forKey:@"wl_fx_burst"]; } to:motion];
    [self addToggle:@"流光拖尾" keywords:@"星屑 位移" on:[cfg boolForKey:@"wl_trail121" default:YES] world:YES appearance:NO
        change:^(float v){ [cfg setBool:v!=0 forKey:@"wl_trail121"]; } to:motion];
    NSArray *names121=@[@"色相",@"亮度",@"透明度",@"长度",@"星屑数量"];
    NSArray *keys121=@[@"wl_trailHue",@"wl_trailPower",@"wl_trailAlpha",@"wl_trailLength",@"wl_trailStars"];
    const float lo121[]={0,.25,.1,.15,0}, hi121[]={1,1.5,1,1,28}, def121[]={.56,1,.92,.72,24};
    for(NSUInteger i=0;i<5;i++) {
        NSString *key=keys121[i];
        [self addSlider:names121[i] keywords:@"3D 拖尾 星屑" value:[cfg floatForKey:key default:def121[i]]
            min:lo121[i] max:hi121[i] step:i==4?1:.01 format:i==4?@"%.0f":@"%.0f%%" factor:i==4?1:100 world:YES enabled:YES
            change:^(float v){ [cfg setFloat:v forKey:key]; } to:motion];
    }
    [self addGroup:motion title:@"3D · 动效"];
}

- (void)buildChatControls {
    CalenorConfig *cfg = [CalenorConfig shared];
    UIStackView *group = card();
    [self addSlider:@"水平位置" keywords:@"2D 聊天栏 左右 X 轴" value:[cfg floatForKey:@"lyr2_x" default:0] min:-.5 max:.5 step:.005 format:@"%.1f%%" factor:100 world:NO enabled:YES
             change:^(float v) { [cfg setFloat:v forKey:@"lyr2_x"]; } to:group];
    [self addSlider:@"垂直位置" keywords:@"2D 聊天栏 上下 Y 轴" value:[cfg floatForKey:@"lyr2_y" default:.62] min:0 max:1 step:.005 format:@"%.1f%%" factor:100 world:NO enabled:YES
             change:^(float v) { [cfg setFloat:v forKey:@"lyr2_y"]; } to:group];
    [self addSlider:@"文字大小" keywords:@"2D 聊天栏 缩放 Z 轴" value:[cfg floatForKey:@"lyr2_scale" default:1] min:.5 max:3.2 step:.005 format:@"%.1f%%" factor:100 world:NO enabled:YES
             change:^(float v) { [cfg setFloat:v forKey:@"lyr2_scale"]; } to:group];
    [self addToggle:@"当前行柔光" keywords:@"2D 聊天栏 辉光" on:[cfg boolForKey:@"lyr2_glow" default:YES] world:NO appearance:YES
              change:^(float v) { [cfg setBool:v != 0 forKey:@"lyr2_glow"]; } to:group];
    [self addGroup:group title:@"2D · 位置与大小"];
}

- (void)styleSwatch:(UIButton *)button selected:(BOOL)selected {
    button.backgroundColor = selected ? [CalenorTheme shared].accentSoftColor : UIColor.clearColor;
    button.layer.borderColor = (selected ? [CalenorTheme shared].accentColor : CalenorTheme.hairlineColor).CGColor;
    button.accessibilityTraits = UIAccessibilityTraitButton | (selected ? UIAccessibilityTraitSelected : 0);
}

- (void)colorSelected:(UIButton *)sender {
    CalenorConfig *cfg = [CalenorConfig shared];
    cfg.worldLyricsColor = sender.tag;
    UIStackView *colors = (UIStackView *)sender.superview;
    for (UIButton *button in colors.arrangedSubviews) [self styleSwatch:button selected:button == sender];
    [cfg saveNow];
    [self refreshOverlay:YES appearance:YES];
}

- (void)openMusicPanelRow { if (self.onOpenMusicPanelSettings) self.onOpenMusicPanelSettings(); }

- (void)rebuildSections {
    if (!_sections) return;
    // P0-1：重建前先解掉旧一代子树拥有的约束，再离层；避免旧约束残留在视图树上与新一代冲突激活。
    // P0-1 第二轮：递归整棵子树解绑，覆盖嵌套行/卡片的深层后代约束（首轮仅一层）。
    for (UIView *view in _sections.arrangedSubviews) {
        [self calenorDetachConstraintsInSubtree:view];
        [view removeFromSuperview];
    }
    // -35 A25：音乐面板设置行（仅宿主提供桥接时显示；承载失败降级=本行不出现，列表工具等仍在翻译版设置页内）
    if (self.onOpenMusicPanelSettings) {
        UIStackView *mc = card();
        UIButton *row = [UIButton buttonWithType:UIButtonTypeSystem];
        row.translatesAutoresizingMaskIntoConstraints = NO;
        [row.heightAnchor constraintGreaterThanOrEqualToConstant:44.0].active = YES;
        [row setTitle:@"音乐面板设置" forState:UIControlStateNormal];
        [row setTitleColor:CalenorTheme.labelColor forState:UIControlStateNormal];
        row.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
        row.contentEdgeInsets = UIEdgeInsetsMake(8, 14, 8, 14);
        row.titleLabel.numberOfLines = 0;
        row.titleLabel.lineBreakMode = NSLineBreakByWordWrapping;
        row.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
        [row addTarget:self action:@selector(openMusicPanelRow) forControlEvents:UIControlEventTouchUpInside];
        [mc addArrangedSubview:row];
        [_sections addArrangedSubview:mc];
    }
    BOOL searching = [_search.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].length > 0;
    if ([self matches:@"歌词字体 字形 排版"]) {
        UIStackView *fonts = card();
        [fonts addArrangedSubview:[self fontPicker]];
        [_sections addArrangedSubview:fonts];
    }
    CalenorLyricModeValue mode = [CalenorLyricMode shared].mode;
    if (mode == CalenorLyricMode3D) [self buildWorldControls];
    if (mode == CalenorLyricMode2D) [self buildChatControls];
    if (!searching) {
        UIStackView *resetCard = card();
        UIButton *reset = [UIButton buttonWithType:UIButtonTypeSystem];
        [reset setTitle:@"恢复显示默认值" forState:UIControlStateNormal];
        reset.tintColor = [CalenorTheme shared].accentColor;
        reset.backgroundColor = UIColor.clearColor;
        reset.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
        reset.titleLabel.numberOfLines = 0;
        reset.titleLabel.lineBreakMode = NSLineBreakByWordWrapping;
        reset.contentHorizontalAlignment = UIControlContentHorizontalAlignmentCenter;
        reset.contentEdgeInsets = UIEdgeInsetsMake(8, 8, 8, 8);
        reset.accessibilityIdentifier = @"calenor.lyrics.reset";
        reset.accessibilityHint = @"恢复排版和外观，保留当前显示模式";
        [reset.heightAnchor constraintGreaterThanOrEqualToConstant:44.0].active = YES;
        [reset addTarget:self action:@selector(resetDisplay) forControlEvents:UIControlEventTouchUpInside];
        [resetCard addArrangedSubview:reset];
        [_sections addArrangedSubview:resetCard];
    } else if (!_sections.arrangedSubviews.count) {
        [_sections addArrangedSubview:settingsLabel(@"没有匹配的设置。试试「位置」或「字体」。", 13,
            UIFontWeightRegular, CalenorTheme.secondaryLabelColor)];
    }
}

- (void)resetDisplay {
    [[CalenorConfig shared] resetLyricDisplayPreferences];
    [[CalenorFontManager shared] setCurrentDisplayName:@"系统默认"];
    [self refreshOverlay:YES appearance:YES];
    [[CalenorChatLyricsManager shared] reloadAppearance];
    UIAccessibilityPostNotification(UIAccessibilityAnnouncementNotification, @"已恢复歌词显示默认值");
}

@end
