// CalenorResourceInjectorView.m — 视觉美化页内嵌「资源注入器」子页。
// 视觉约定：根视图透明（透出 Calenor 外卡液态玻璃/毛玻璃），所有区块用 applySettingsBlockStyle；
// 尺寸跟随 _contentWrap，圆角由外层卡片裁剪；不含作者信息/说明小字。
#import "CalenorResourceInjectorView.h"
#import "CalenorResourceInjector.h"
#import "CalenorTheme.h"
#import "CalenorUISfx.h"

// CalenorToastView 实现在 Calenor.m（同一 dylib），补声明即可链接。
@interface CalenorToastView : UIView
+ (void)showToast:(NSString *)message isError:(BOOL)isError;
@end

typedef NS_ENUM(NSInteger, RIBtnStyle) {
    RIBtnStylePrimary = 0,
    RIBtnStyleSecondary = 1,
    RIBtnStyleDanger = 2,
};

static BOOL RIDirExists(NSString *path) {
    BOOL isDir = NO;
    return path.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:path isDirectory:&isDir] && isDir;
}

@interface CalenorResourceInjectorView ()
- (void)buildChrome;
- (void)reloadData;
- (void)reloadAll;
- (void)setBusy:(BOOL)busy;
- (void)rebuildContent;
- (UILabel *)riLabel:(NSString *)text size:(CGFloat)size weight:(UIFontWeight)weight color:(UIColor *)color;
- (UIButton *)riButton:(NSString *)title style:(RIBtnStyle)style frame:(CGRect)frame handler:(void (^)(void))handler;
- (UIView *)riCardIn:(UIView *)parent x:(CGFloat)x y:(CGFloat)y width:(CGFloat)w height:(CGFloat)h;
- (void)riAddSeparatorTo:(UIView *)card x:(CGFloat)x y:(CGFloat)y width:(CGFloat)w;
- (void)riAddRowWithIcon:(nullable UIImage *)image symbol:(nullable NSString *)symbol name:(NSString *)name sub:(nullable NSString *)sub toCard:(UIView *)card y:(CGFloat)y width:(CGFloat)cw trailingView:(UIView *)trailing;
- (UIView *)riTrailingAddedLabelWithWidth:(CGFloat)w;
- (CGFloat)riCardWidthForContentWidth:(CGFloat)w;
- (void)buildResourceTabWithWidth:(CGFloat)w y:(CGFloat *)yPtr;
- (void)buildResourceQueueTabWithWidth:(CGFloat)w y:(CGFloat *)yPtr;
- (void)buildPluginTabWithWidth:(CGFloat)w y:(CGFloat *)yPtr;
- (void)buildPluginUnifiedTabWithWidth:(CGFloat)w y:(CGFloat *)yPtr;
- (void)buildMCPInjectActionsWithWidth:(CGFloat)w y:(CGFloat *)yPtr;
- (void)buildMCPInjectTabWithWidth:(CGFloat)w y:(CGFloat *)yPtr;
- (void)buildSkinTabWithWidth:(CGFloat)w y:(CGFloat *)yPtr;
- (void)runResultAction:(NSDictionary<NSString *, id> *(^)(void))work;
- (UIViewController *)riTopViewController;
- (void)confirmTitle:(NSString *)title message:(NSString *)message actionTitle:(NSString *)actionTitle handler:(void (^)(void))handler;
- (void)presentSkinSlotsForPath:(NSString *)skinPath isZip:(BOOL)isZip sourceButton:(nullable UIButton *)sourceButton;
@end

@implementation CalenorResourceInjectorView {
    UIButton *_backButton;
    UILabel *_titleLabel;
    UIButton *_refreshButton;
    UIActivityIndicatorView *_spinner;
    UISegmentedControl *_tabs;
    UIScrollView *_scroll;
    UIView *_contentView;

    NSInteger _tab;
    BOOL _busy;
    BOOL _rebuilding;
    CGFloat _builtWidth;

    NSArray<NSDictionary<NSString *, id> *> *_packs;
    NSArray<NSString *> *_plugins;
    NSArray<NSDictionary<NSString *, id> *> *_skins;
    NSArray<NSString *> *_rNames;
    NSArray<NSString *> *_rPaths;
    NSArray<NSString *> *_pNames;
    NSArray<NSString *> *_pPaths;
    NSArray<NSString *> *_candidates;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = UIColor.clearColor;
        self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _tab = 0;
        [self buildChrome];
        [self reloadData];
    }
    return self;
}

#pragma mark - 顶部栏 / 分段

- (void)buildChrome {
    _backButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_backButton setTitle:@"‹ 视觉美化" forState:UIControlStateNormal];
    [_backButton setTitleColor:[CalenorTheme shared].accentColor forState:UIControlStateNormal];
    _backButton.titleLabel.font = [UIFont systemFontOfSize:14.5 weight:UIFontWeightSemibold];
    _backButton.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    _backButton.accessibilityLabel = @"返回视觉美化";
    __weak typeof(self) wself = self;
    [_backButton addAction:[UIAction actionWithHandler:^(__unused UIAction *a) {
        __strong typeof(wself) s = wself;
        if (!s) return;
        [CalenorUISfx play:CalenorSfxPage];
        if (s.onClose) s.onClose();
    }] forControlEvents:UIControlEventTouchUpInside];
    [self addSubview:_backButton];

    _titleLabel = [[UILabel alloc] init];
    _titleLabel.text = @"资源注入器";
    _titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    _titleLabel.textColor = CalenorTheme.labelColor;
    _titleLabel.textAlignment = NSTextAlignmentCenter;
    [self addSubview:_titleLabel];

    _refreshButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_refreshButton setImage:[UIImage systemImageNamed:@"arrow.clockwise"] forState:UIControlStateNormal];
    _refreshButton.tintColor = [CalenorTheme shared].accentColor;
    _refreshButton.accessibilityLabel = @"刷新列表";
    [_refreshButton addAction:[UIAction actionWithHandler:^(__unused UIAction *a) {
        __strong typeof(wself) s = wself;
        if (!s || s->_busy) return;
        [s reloadAll];
        [CalenorToastView showToast:@"列表已刷新" isError:NO];
    }] forControlEvents:UIControlEventTouchUpInside];
    [self addSubview:_refreshButton];

    _spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    _spinner.color = [CalenorTheme shared].accentColor;
    _spinner.hidesWhenStopped = YES;
    [self addSubview:_spinner];

    _tabs = [[UISegmentedControl alloc] initWithItems:@[@"资源包", @"插件", @"皮肤"]];
    _tabs.selectedSegmentIndex = 0;
    // R112：三段顶栏同步液态玻璃（复用设置卡同款 UIGlassEffect 玻璃底层；去掉系统灰底）
    _tabs.backgroundColor = UIColor.clearColor;
    [_tabs setBackgroundImage:[UIImage new] forState:UIControlStateNormal barMetrics:UIBarMetricsDefault];
    [_tabs setBackgroundImage:[UIImage new] forState:UIControlStateSelected barMetrics:UIBarMetricsDefault];
    [_tabs setBackgroundImage:[UIImage new] forState:UIControlStateHighlighted barMetrics:UIBarMetricsDefault];
    _tabs.selectedSegmentTintColor = [[CalenorTheme shared].accentColor colorWithAlphaComponent:0.78];
    _tabs.tintColor = CalenorTheme.secondaryLabelColor;
    _tabs.layer.cornerRadius = 10.0;
    if ([_tabs.layer respondsToSelector:@selector(setCornerCurve:)]) _tabs.layer.cornerCurve = kCACornerCurveContinuous;
    _tabs.layer.masksToBounds = YES;
    [CalenorTheme applySettingsBlockStyle:_tabs];
    UIFont *tabFont = [UIFont systemFontOfSize:12.5 weight:UIFontWeightMedium];
    [_tabs setTitleTextAttributes:@{NSForegroundColorAttributeName: CalenorTheme.secondaryLabelColor,
                                    NSFontAttributeName: tabFont}
                         forState:UIControlStateNormal];
    [_tabs setTitleTextAttributes:@{NSForegroundColorAttributeName: UIColor.whiteColor,
                                    NSFontAttributeName: tabFont}
                         forState:UIControlStateSelected];
    [_tabs addAction:[UIAction actionWithHandler:^(UIAction *a) {
        __strong typeof(wself) s = wself;
        if (!s) return;
        UISegmentedControl *seg = (UISegmentedControl *)a.sender;
        s->_tab = MAX(0, MIN(2, seg.selectedSegmentIndex));
        [CalenorUISfx play:CalenorSfxClick];
        [s rebuildContent];
    }] forControlEvents:UIControlEventValueChanged];
    [self addSubview:_tabs];

    _scroll = [[UIScrollView alloc] init];
    _scroll.showsVerticalScrollIndicator = YES;
    _scroll.alwaysBounceVertical = YES;
    _scroll.backgroundColor = UIColor.clearColor;
    if (@available(iOS 11.0, *)) _scroll.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    [self addSubview:_scroll];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;
    if (w <= 1 || h <= 1) return;
    BOOL standalone = (self.onClose == nil);
    _backButton.hidden = standalone;
    _backButton.frame = CGRectMake(16, 4, 104, 40);
    _titleLabel.textAlignment = standalone ? NSTextAlignmentLeft : NSTextAlignmentCenter;
    _titleLabel.frame = standalone ? CGRectMake(18, 4, 220, 40) : CGRectMake(MAX(124, w / 2.0 - 70), 4, 140, 40);
    _titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    _refreshButton.frame = CGRectMake(w - 50, 6, 38, 36);
    _spinner.center = CGPointMake(w - 34, 24);
    _tabs.frame = CGRectMake(14, 46, w - 28, 32);
    _scroll.frame = CGRectMake(0, 84, w, MAX(1, h - 84));
    if (fabs(_scroll.bounds.size.width - _builtWidth) > 0.5 && _scroll.bounds.size.width > 1) {
        _builtWidth = _scroll.bounds.size.width;
        if (!_rebuilding) {
            _rebuilding = YES;
            __weak typeof(self) wself = self;
            dispatch_async(dispatch_get_main_queue(), ^{
                __strong typeof(wself) s = wself;
                if (!s) return;
                s->_rebuilding = NO;
                [s rebuildContent];
            });
        }
    }
}

- (void)setBusy:(BOOL)busy {
    _busy = busy;
    _tabs.enabled = !busy;
    _refreshButton.enabled = !busy;
    if (busy) [_spinner startAnimating]; else [_spinner stopAnimating];
}

- (void)reloadData {
    CalenorResourceInjector *e = [CalenorResourceInjector shared];
    [e syncResourceQueueWithScannedPacks]; // R117：MCPacks 里所有资源包自动进入优先级列表
    _packs = [e scanResourcePacks];
    _plugins = [e scanPluginNames];
    _skins = [e scanSkins];
    _rNames = [e resourceQueueNames];
    _rPaths = [e resourceQueuePaths];
    _pNames = [e pluginQueueNames];
    _pPaths = [e pluginQueuePaths];
    _candidates = [e resourcePackCandidates];
}

- (void)reloadAll {
    [self reloadData];
    [self rebuildContent];
}

#pragma mark - 基础控件工厂

- (UILabel *)riLabel:(NSString *)text size:(CGFloat)size weight:(UIFontWeight)weight color:(UIColor *)color {
    UILabel *l = [[UILabel alloc] init];
    l.text = text;
    l.font = [UIFont systemFontOfSize:size weight:weight];
    l.textColor = color;
    l.numberOfLines = 1;
    l.lineBreakMode = NSLineBreakByTruncatingTail;
    return l;
}

- (UIButton *)riButton:(NSString *)title style:(RIBtnStyle)style frame:(CGRect)frame handler:(void (^)(void))handler {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    b.frame = frame;
    b.layer.cornerRadius = MIN(10.0, frame.size.height / 2.0);
    if ([b.layer respondsToSelector:@selector(setCornerCurve:)]) b.layer.cornerCurve = kCACornerCurveContinuous;
    b.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    b.titleLabel.adjustsFontSizeToFitWidth = YES;
    b.titleLabel.minimumScaleFactor = 0.78;
    if (style == RIBtnStylePrimary) {
        b.backgroundColor = [[CalenorTheme shared] accentSoftColor];
        [b setTitleColor:[[CalenorTheme shared] accentColor] forState:UIControlStateNormal];
    } else if (style == RIBtnStyleDanger) {
        b.backgroundColor = [[CalenorTheme dangerColor] colorWithAlphaComponent:0.12];
        [b setTitleColor:[CalenorTheme dangerColor] forState:UIControlStateNormal];
    } else {
        b.backgroundColor = UIColor.clearColor;
        b.layer.borderWidth = 1.0;
        b.layer.borderColor = CalenorTheme.hairlineColor.CGColor;
        [b setTitleColor:CalenorTheme.secondaryLabelColor forState:UIControlStateNormal];
    }
    [b setTitle:title forState:UIControlStateNormal];
    __weak typeof(self) wself = self;
    [b addAction:[UIAction actionWithHandler:^(__unused UIAction *a) {
        __strong typeof(wself) s = wself;
        if (!s || s->_busy) return;
        [CalenorUISfx play:CalenorSfxClick];
        if (handler) handler();
    }] forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (UIView *)riCardIn:(UIView *)parent x:(CGFloat)x y:(CGFloat)y width:(CGFloat)w height:(CGFloat)h {
    UIView *c = [[UIView alloc] initWithFrame:CGRectMake(x, y, w, h)];
    c.backgroundColor = CalenorTheme.cardFillColor;
    c.layer.cornerRadius = CalenorTheme.radiusCard;
    c.layer.borderWidth = 1.0;
    c.layer.borderColor = CalenorTheme.hairlineColor.CGColor;
    if ([c.layer respondsToSelector:@selector(setCornerCurve:)]) c.layer.cornerCurve = kCACornerCurveContinuous;
    c.layer.masksToBounds = YES;
    [CalenorTheme applySettingsBlockStyle:c];
    [parent addSubview:c];
    return c;
}

- (void)riAddSeparatorTo:(UIView *)card x:(CGFloat)x y:(CGFloat)y width:(CGFloat)w {
    UIView *sep = [[UIView alloc] initWithFrame:CGRectMake(x, y, w, 0.5)];
    sep.backgroundColor = CalenorTheme.hairlineColor;
    sep.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [card addSubview:sep];
}

- (void)riAddRowWithIcon:(nullable UIImage *)image symbol:(nullable NSString *)symbol
                    name:(NSString *)name sub:(nullable NSString *)sub
                  toCard:(UIView *)card y:(CGFloat)y width:(CGFloat)cw
             trailingView:(UIView *)trailing {
    UIImageView *iv = [[UIImageView alloc] initWithFrame:CGRectMake(14, y + 8, 36, 36)];
    iv.contentMode = UIViewContentModeScaleAspectFill;
    iv.clipsToBounds = YES;
    iv.layer.cornerRadius = 8.0;
    if ([iv.layer respondsToSelector:@selector(setCornerCurve:)]) iv.layer.cornerCurve = kCACornerCurveContinuous;
    if (image) {
        iv.image = image;
    } else {
        iv.contentMode = UIViewContentModeCenter;
        iv.image = [UIImage systemImageNamed:symbol ?: @"shippingbox.fill"];
        iv.tintColor = [[CalenorTheme shared] accentColor];
        iv.backgroundColor = [[CalenorTheme shared] accentSoftColor];
    }
    [card addSubview:iv];
    CGFloat trailingW = trailing.bounds.size.width;
    CGFloat textX = 60.0;
    CGFloat textW = MAX(40.0, cw - textX - 14.0 - trailingW - 10.0);
    UILabel *nameL = [self riLabel:name size:14 weight:UIFontWeightMedium color:CalenorTheme.labelColor];
    nameL.frame = CGRectMake(textX, y + 14, textW, 22);
    [card addSubview:nameL];
    (void)sub; // R110：不显示小字说明
    trailing.frame = CGRectMake(cw - 14.0 - trailingW, y + (52.0 - trailing.bounds.size.height) / 2.0,
                                trailingW, trailing.bounds.size.height);
    [card addSubview:trailing];
}

- (UIView *)riTrailingAddedLabelWithWidth:(CGFloat)w {
    UILabel *l = [self riLabel:@"已加入" size:12 weight:UIFontWeightMedium color:CalenorTheme.tertiaryLabelColor];
    l.textAlignment = NSTextAlignmentCenter;
    l.frame = CGRectMake(0, 0, w, 32);
    return l;
}

#pragma mark - 内容重建

- (void)rebuildContent {
    if (!_scroll) return;
    CGFloat w = _scroll.bounds.size.width;
    if (w <= 1) w = self.bounds.size.width;
    if (w <= 1) return;
    [_contentView removeFromSuperview];
    _contentView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, w, 1)];
    _contentView.backgroundColor = UIColor.clearColor;
    [_scroll addSubview:_contentView];
    CGFloat y = 12.0;
    switch (_tab) {
        case 0: [self buildResourceTabWithWidth:w y:&y]; break;
        case 1: [self buildPluginUnifiedTabWithWidth:w y:&y]; break;
        default: [self buildSkinTabWithWidth:w y:&y]; break;
    }
    _contentView.frame = CGRectMake(0, 0, w, y + 24.0);
    _scroll.contentSize = CGSizeMake(w, y + 24.0);
    _scroll.contentOffset = CGPointMake(0, 0);
}

- (CGFloat)riCardWidthForContentWidth:(CGFloat)w { return w - 28.0; }

#pragma mark 资源包 / 注入队列

- (void)buildResourceTabWithWidth:(CGFloat)w y:(CGFloat *)yPtr {
    CGFloat cw = [self riCardWidthForContentWidth:w];
    CalenorResourceInjector *e = [CalenorResourceInjector shared];
    NSString *target = [e detectedResourcePackDir];

    // 目标材质包
    UIView *status = [self riCardIn:_contentView x:14 y:*yPtr width:cw height:56];
    UILabel *t = [self riLabel:@"目标材质包" size:14 weight:UIFontWeightSemibold color:CalenorTheme.labelColor];
    t.frame = CGRectMake(14, 8, cw - 28, 20);
    [status addSubview:t];
    UILabel *pathL = [self riLabel:target.length ? target.lastPathComponent : @"未找到游戏材质包目录" size:13 weight:UIFontWeightMedium
                             color:target.length ? CalenorTheme.secondaryLabelColor : [CalenorTheme dangerColor]];
    pathL.lineBreakMode = NSLineBreakByTruncatingMiddle;
    CGFloat pathW = cw - 28.0 - (_candidates.count > 1 ? 66.0 : 0.0);
    pathL.frame = CGRectMake(14, 29, pathW, 20);
    [status addSubview:pathL];
    if (_candidates.count > 1) {
        __weak typeof(self) wself = self;
        UIButton *switchBtn = [self riButton:@"切换" style:RIBtnStyleSecondary frame:CGRectMake(cw - 14 - 60, 13, 60, 30) handler:^{
            __strong typeof(wself) s = wself;
            if (!s) return;
            NSString *next = [[CalenorResourceInjector shared] cyclePreferredResourcePackDir];
            if (!next.length) return;
            [s reloadAll];
            [CalenorToastView showToast:[NSString stringWithFormat:@"已切换目标：%@", next.lastPathComponent] isError:NO];
        }];
        [status addSubview:switchBtn];
    }
    *yPtr += 56.0 + 12.0;

    // 优先级标题（越靠上优先级越高）
    {
        UILabel *h = [self riLabel:@"注入优先级" size:14 weight:UIFontWeightSemibold color:CalenorTheme.labelColor];
        h.frame = CGRectMake(16, *yPtr, 120, 20);
        [_contentView addSubview:h];
        UILabel *hint = [self riLabel:@"越靠上优先级越高" size:12 weight:UIFontWeightRegular color:CalenorTheme.tertiaryLabelColor];
        hint.textAlignment = NSTextAlignmentRight;
        hint.frame = CGRectMake(14.0 + cw - 176.0, *yPtr, 176, 20);
        [_contentView addSubview:hint];
        *yPtr += 28.0;
    }

    // 资源包优先级列表（自动包含 MCPacks 全部包；显示封面 + 名称 + 上下调整）
    NSInteger rows = (NSInteger)_rPaths.count;
    CGFloat rowH = 68.0;
    CGFloat listH = rows > 0 ? (10.0 + rows * rowH) : 70.0;
    UIView *list = [self riCardIn:_contentView x:14 y:*yPtr width:cw height:listH];
    if (rows == 0) {
        UILabel *empty = [self riLabel:@"Documents/MCPacks 里还没有资源包" size:13 weight:UIFontWeightMedium color:CalenorTheme.secondaryLabelColor];
        empty.textAlignment = NSTextAlignmentCenter;
        empty.frame = CGRectMake(10, 0, cw - 20, listH);
        [list addSubview:empty];
    } else {
        for (NSInteger j = 0; j < rows; j++) {
            // 队列数组 0=最低 → 末位=最高；UI 顶部=最高
            NSInteger qi = rows - 1 - j;
            NSString *path = qi < (NSInteger)_rPaths.count ? _rPaths[(NSUInteger)qi] : @"";
            NSString *name = qi < (NSInteger)_rNames.count ? _rNames[(NSUInteger)qi] : path.lastPathComponent;
            NSDictionary *packInfo = nil;
            for (NSDictionary *p in _packs) if ([p[@"path"] isEqual:path]) { packInfo = p; break; }
            NSString *iconPath = [packInfo[@"iconPath"] isKindOfClass:[NSString class]] ? packInfo[@"iconPath"] : [e coverIconPathForPackPath:path];
            UIImage *icon = iconPath.length ? [UIImage imageWithContentsOfFile:iconPath] : nil;

            CGFloat y = 5.0 + j * rowH;
            UIImageView *iv = [[UIImageView alloc] initWithFrame:CGRectMake(14, y + 11, 44, 44)];
            iv.contentMode = icon ? UIViewContentModeScaleAspectFill : UIViewContentModeCenter;
            iv.clipsToBounds = YES;
            iv.layer.cornerRadius = 11.0;
            if ([iv.layer respondsToSelector:@selector(setCornerCurve:)]) iv.layer.cornerCurve = kCACornerCurveContinuous;
            if (icon) {
                iv.image = icon;
            } else {
                iv.image = [UIImage systemImageNamed:@"shippingbox.fill"];
                iv.tintColor = [[CalenorTheme shared] accentColor];
                iv.backgroundColor = [[CalenorTheme shared] accentSoftColor];
            }
            [list addSubview:iv];

            CGFloat btnArea = 84.0;
            UILabel *nameL = [self riLabel:name size:14.5 weight:UIFontWeightSemibold color:CalenorTheme.labelColor];
            nameL.lineBreakMode = NSLineBreakByTruncatingMiddle;
            nameL.frame = CGRectMake(70.0, y + 10.0, MAX(60.0, cw - 70.0 - btnArea - 8.0), 24.0);
            [list addSubview:nameL];

            NSString *priText = [NSString stringWithFormat:@"优先级 %ld", (long)(j + 1)];
            if (j == 0) priText = [priText stringByAppendingString:@" · 最高"];
            else if (j == rows - 1) priText = [priText stringByAppendingString:@" · 最低"];
            UILabel *priL = [self riLabel:priText size:12.5 weight:UIFontWeightMedium color:CalenorTheme.secondaryLabelColor];
            priL.frame = CGRectMake(70.0, y + 36.0, MAX(60.0, cw - 70.0 - btnArea - 8.0), 18.0);
            [list addSubview:priL];

            __weak typeof(self) wself = self;
            UIButton *up = [UIButton buttonWithType:UIButtonTypeSystem];
            up.frame = CGRectMake(cw - 78.0, y + 17.0, 32.0, 34.0);
            [up setImage:[UIImage systemImageNamed:@"chevron.up"] forState:UIControlStateNormal];
            up.tintColor = j == 0 ? CalenorTheme.tertiaryLabelColor : [[CalenorTheme shared] accentColor];
            up.backgroundColor = j == 0 ? UIColor.clearColor : [[CalenorTheme shared] accentSoftColor];
            up.layer.cornerRadius = 9.0;
            up.enabled = (j != 0);
            up.accessibilityLabel = @"提高优先级";
            [up addAction:[UIAction actionWithHandler:^(__unused UIAction *a) {
                __strong typeof(wself) s = wself;
                if (!s) return;
                [CalenorUISfx play:CalenorSfxClick];
                [[CalenorResourceInjector shared] moveResourceQueueItemFromIndex:qi toIndex:qi + 1];
                [s reloadAll];
            }] forControlEvents:UIControlEventTouchUpInside];
            [list addSubview:up];

            UIButton *down = [UIButton buttonWithType:UIButtonTypeSystem];
            down.frame = CGRectMake(cw - 42.0, y + 17.0, 32.0, 34.0);
            [down setImage:[UIImage systemImageNamed:@"chevron.down"] forState:UIControlStateNormal];
            down.tintColor = (j == rows - 1) ? CalenorTheme.tertiaryLabelColor : [[CalenorTheme shared] accentColor];
            down.backgroundColor = (j == rows - 1) ? UIColor.clearColor : [[CalenorTheme shared] accentSoftColor];
            down.layer.cornerRadius = 9.0;
            down.enabled = (j != rows - 1);
            down.accessibilityLabel = @"降低优先级";
            [down addAction:[UIAction actionWithHandler:^(__unused UIAction *a) {
                __strong typeof(wself) s = wself;
                if (!s) return;
                [CalenorUISfx play:CalenorSfxClick];
                [[CalenorResourceInjector shared] moveResourceQueueItemFromIndex:qi toIndex:qi - 1];
                [s reloadAll];
            }] forControlEvents:UIControlEventTouchUpInside];
            [list addSubview:down];

            if (j < rows - 1) [self riAddSeparatorTo:list x:70.0 y:5.0 + (j + 1) * rowH - 0.5 width:cw - 84.0];
        }
    }
    *yPtr += listH + 12.0;

    // 一键注入（全部资源包自动整合）+ 撤销 / 全部还原 / 原版恢复 / 清理缓存
    UIView *actions = [self riCardIn:_contentView x:14 y:*yPtr width:cw height:150];
    __weak typeof(self) wself = self;
    UIButton *inject = [self riButton:@"开始注入" style:RIBtnStylePrimary frame:CGRectMake(14, 10, cw - 28, 42) handler:^{
        __strong typeof(wself) s = wself;
        if (!s) return;
        [s runResultAction:^NSDictionary<NSString *, id> *{ return [[CalenorResourceInjector shared] injectResourceQueue]; }];
    }];
    inject.titleLabel.font = [UIFont systemFontOfSize:15.5 weight:UIFontWeightSemibold];
    [actions addSubview:inject];
    CGFloat gap = 8.0;
    CGFloat bw = (cw - 28.0 - gap) / 2.0;
    UIButton *undo = [self riButton:@"撤销上次" style:RIBtnStyleSecondary frame:CGRectMake(14, 60, bw, 34) handler:^{
        __strong typeof(wself) s = wself;
        if (!s) return;
        [s runResultAction:^NSDictionary<NSString *, id> *{ return [[CalenorResourceInjector shared] undoLastResourceInjection]; }];
    }];
    UIButton *restoreAll = [self riButton:@"全部还原" style:RIBtnStyleSecondary frame:CGRectMake(14 + bw + gap, 60, bw, 34) handler:^{
        __strong typeof(wself) s = wself;
        if (!s) return;
        [s confirmTitle:@"全部还原" message:@"会把所有注入和清理缓存的备份恢复回原始状态（含以前旧备份），确定？" actionTitle:@"全部还原" handler:^{
            __strong typeof(wself) s2 = wself;
            if (!s2) return;
            [s2 runResultAction:^NSDictionary<NSString *, id> *{ return [[CalenorResourceInjector shared] restoreAllInjections]; }];
        }];
    }];
    UIButton *vanillaRestore = [self riButton:@"恢复原版资源" style:RIBtnStyleDanger frame:CGRectMake(14, 102, bw, 34) handler:^{
        __strong typeof(wself) s = wself;
        if (!s) return;
        [s confirmTitle:@"恢复原版资源" message:@"会用游戏内置原版 UI/贴图覆盖当前基础材质包（清掉注入修改），不删游戏数据/键位，确定？" actionTitle:@"恢复原版" handler:^{
            __strong typeof(wself) s2 = wself;
            if (!s2) return;
            [s2 runResultAction:^NSDictionary<NSString *, id> *{ return [[CalenorResourceInjector shared] restoreOriginalVanillaResources]; }];
        }];
    }];
    UIButton *clean = [self riButton:@"清理游戏缓存" style:RIBtnStyleSecondary frame:CGRectMake(14 + bw + gap, 102, bw, 34) handler:^{
        __strong typeof(wself) s = wself;
        if (!s) return;
        [s confirmTitle:@"清理游戏缓存" message:@"会把匹配到的缓存文件移到备份目录（可用“全部还原”恢复），确定继续？" actionTitle:@"清理" handler:^{
            __strong typeof(wself) s2 = wself;
            if (!s2) return;
            [s2 runResultAction:^NSDictionary<NSString *, id> *{ return [[CalenorResourceInjector shared] cleanGameCache]; }];
        }];
    }];
    [actions addSubview:undo];
    [actions addSubview:restoreAll];
    [actions addSubview:vanillaRestore];
    [actions addSubview:clean];
    *yPtr += 150.0 + 12.0;
}

- (void)buildResourceQueueTabWithWidth:(CGFloat)w y:(CGFloat *)yPtr {
    CGFloat cw = [self riCardWidthForContentWidth:w];
    NSInteger rows = (NSInteger)_rNames.count;
    UIView *info = [self riCardIn:_contentView x:14 y:*yPtr width:cw height:40];
    UILabel *t = [self riLabel:[NSString stringWithFormat:@"资源包队列 · %ld 项", (long)rows] size:14 weight:UIFontWeightSemibold color:CalenorTheme.labelColor];
    t.frame = CGRectMake(14, 9, cw - 28, 22);
    [info addSubview:t];
    *yPtr += 40.0 + 12.0;

    CGFloat listH = rows > 0 ? (10.0 + rows * 46.0) : 60.0;
    UIView *list = [self riCardIn:_contentView x:14 y:*yPtr width:cw height:listH];
    if (rows == 0) {
        UILabel *empty = [self riLabel:@"队列为空，去「资源包」里点 + 加入" size:12.5 weight:UIFontWeightRegular color:CalenorTheme.secondaryLabelColor];
        empty.textAlignment = NSTextAlignmentCenter;
        empty.frame = CGRectMake(10, 0, cw - 20, listH);
        [list addSubview:empty];
    } else {
        for (NSInteger i = 0; i < rows; i++) {
            NSString *name = _rNames[(NSUInteger)i];
            UILabel *l = [self riLabel:[NSString stringWithFormat:@"%ld. %@", (long)i + 1, name] size:13.5 weight:UIFontWeightMedium color:CalenorTheme.labelColor];
            l.frame = CGRectMake(14, 10.0 + i * 46.0 + 10.0, cw - 14 - 14 - 66, 20);
            l.lineBreakMode = NSLineBreakByTruncatingMiddle;
            [list addSubview:l];
            __weak typeof(self) wself = self;
            UIButton *rm = [self riButton:@"移除" style:RIBtnStyleDanger frame:CGRectMake(cw - 14 - 60, 10.0 + i * 46.0 + 7.0, 60, 30) handler:^{
                __strong typeof(wself) s = wself;
                if (!s) return;
                [[CalenorResourceInjector shared] removeResourcePackFromQueueAtIndex:(NSUInteger)i];
                [s reloadAll];
            }];
            [list addSubview:rm];
            if (i < rows - 1) [self riAddSeparatorTo:list x:14 y:10.0 + (i + 1) * 46.0 - 0.5 width:cw - 28.0];
        }
    }
    *yPtr += listH + 12.0;

    UIView *actions = [self riCardIn:_contentView x:14 y:*yPtr width:cw height:54];
    CGFloat bw = (cw - 28.0 - 8.0) / 2.0;
    __weak typeof(self) wself = self;
    UIButton *clear = [self riButton:@"清空队列" style:RIBtnStyleDanger frame:CGRectMake(14, 9, bw, 36) handler:^{
        __strong typeof(wself) s = wself;
        if (!s) return;
        [[CalenorResourceInjector shared] clearResourceQueue];
        [s reloadAll];
        [CalenorToastView showToast:@"资源包队列已清空" isError:NO];
    }];
    UIButton *inject = [self riButton:@"开始注入" style:RIBtnStylePrimary frame:CGRectMake(14 + bw + 8.0, 9, bw, 36) handler:^{
        __strong typeof(wself) s = wself;
        if (!s) return;
        [s runResultAction:^NSDictionary<NSString *, id> *{ return [[CalenorResourceInjector shared] injectResourceQueue]; }];
    }];
    [actions addSubview:clear];
    [actions addSubview:inject];
    *yPtr += 54.0 + 12.0;
}

#pragma mark MCP 插件 / 注入

- (void)buildPluginUnifiedTabWithWidth:(CGFloat)w y:(CGFloat *)yPtr {
    [self buildPluginTabWithWidth:w y:yPtr];
    [self buildMCPInjectActionsWithWidth:w y:yPtr];
}

- (void)buildMCPInjectActionsWithWidth:(CGFloat)w y:(CGFloat *)yPtr {
    CGFloat cw = [self riCardWidthForContentWidth:w];
    UIView *actions = [self riCardIn:_contentView x:14 y:*yPtr width:cw height:98];
    CGFloat gap = 8.0;
    CGFloat bw = (cw - 28.0 - gap) / 2.0;
    __weak typeof(self) wself = self;
    UIButton *clear = [self riButton:@"清空队列" style:RIBtnStyleDanger frame:CGRectMake(14, 9, bw, 36) handler:^{
        __strong typeof(wself) s = wself;
        if (!s) return;
        [[CalenorResourceInjector shared] clearPluginQueue];
        [s reloadAll];
        [CalenorToastView showToast:@"插件队列已清空" isError:NO];
    }];
    UIButton *undo = [self riButton:@"撤销上次注入" style:RIBtnStyleSecondary frame:CGRectMake(14 + bw + gap, 9, bw, 36) handler:^{
        __strong typeof(wself) s = wself;
        if (!s) return;
        [s runResultAction:^NSDictionary<NSString *, id> *{ return [[CalenorResourceInjector shared] undoLastPluginInjection]; }];
    }];
    UIButton *ecBtn = [self riButton:@"注入 EC" style:RIBtnStylePrimary frame:CGRectMake(14, 53, bw, 36) handler:^{
        __strong typeof(wself) s = wself;
        if (!s) return;
        [s runResultAction:^NSDictionary<NSString *, id> *{ return [[CalenorResourceInjector shared] injectPluginQueueToEC]; }];
    }];
    UIButton *bjBtn = [self riButton:@"注入布吉岛" style:RIBtnStylePrimary frame:CGRectMake(14 + bw + gap, 53, bw, 36) handler:^{
        __strong typeof(wself) s = wself;
        if (!s) return;
        [s runResultAction:^NSDictionary<NSString *, id> *{ return [[CalenorResourceInjector shared] injectPluginQueueToBijidao]; }];
    }];
    [actions addSubview:clear]; [actions addSubview:undo]; [actions addSubview:ecBtn]; [actions addSubview:bjBtn];
    *yPtr += 98.0 + 12.0;
}

- (void)buildPluginTabWithWidth:(CGFloat)w y:(CGFloat *)yPtr {
    CGFloat cw = [self riCardWidthForContentWidth:w];
    NSInteger rows = (NSInteger)_plugins.count;
    UIView *info = [self riCardIn:_contentView x:14 y:*yPtr width:cw height:40];
    UILabel *t = [self riLabel:[NSString stringWithFormat:@"MCP 插件 · %ld 个", (long)rows] size:14 weight:UIFontWeightSemibold color:CalenorTheme.labelColor];
    t.frame = CGRectMake(14, 9, cw - 28, 22);
    [info addSubview:t];
    *yPtr += 40.0 + 12.0;

    CGFloat listH = rows > 0 ? (12.0 + rows * 52.0) : 64.0;
    UIView *list = [self riCardIn:_contentView x:14 y:*yPtr width:cw height:listH];
    if (rows == 0) {
        UILabel *empty = [self riLabel:@"Documents/MCP_plugins 里没有插件文件夹" size:12.5 weight:UIFontWeightRegular color:CalenorTheme.secondaryLabelColor];
        empty.textAlignment = NSTextAlignmentCenter;
        empty.frame = CGRectMake(10, 0, cw - 20, listH);
        [list addSubview:empty];
    } else {
        for (NSInteger i = 0; i < rows; i++) {
            NSString *name = _plugins[(NSUInteger)i];
            BOOL queued = [_pNames containsObject:name];
            UIView *trailing = nil;
            if (queued) {
                trailing = [self riTrailingAddedLabelWithWidth:68];
            } else {
                __weak typeof(self) wself = self;
                trailing = [self riButton:@"+ 加入" style:RIBtnStylePrimary frame:CGRectMake(0, 0, 68, 32) handler:^{
                    __strong typeof(wself) s = wself;
                    if (!s) return;
                    NSString *path = [[[CalenorResourceInjector shared] documentsPath] stringByAppendingPathComponent:@"MCP_plugins"];
                    path = [path stringByAppendingPathComponent:name];
                    BOOL added = [[CalenorResourceInjector shared] addPluginToQueue:name path:path];
                    [s reloadAll];
                    [CalenorToastView showToast:added ? @"已加入 MCP 注入队列" : @"已在队列中" isError:NO];
                }];
            }
            [self riAddRowWithIcon:nil symbol:@"puzzlepiece.extension.fill" name:name sub:@"MCP 插件文件夹"
                          toCard:list y:6.0 + i * 52.0 width:cw trailingView:trailing];
            if (i < rows - 1) [self riAddSeparatorTo:list x:60 y:6.0 + (i + 1) * 52.0 - 0.5 width:cw - 74.0];
        }
    }
    *yPtr += listH + 12.0;
}

- (void)buildMCPInjectTabWithWidth:(CGFloat)w y:(CGFloat *)yPtr {
    CGFloat cw = [self riCardWidthForContentWidth:w];
    CalenorResourceInjector *e = [CalenorResourceInjector shared];
    NSString *ec = [e ecPluginTargetDir];
    BOOL ecOK = RIDirExists(ec);
    UIView *info = [self riCardIn:_contentView x:14 y:*yPtr width:cw height:72];
    UILabel *t = [self riLabel:@"MCP 注入目标" size:14 weight:UIFontWeightSemibold color:CalenorTheme.labelColor];
    t.frame = CGRectMake(14, 9, cw - 28, 20);
    [info addSubview:t];
    UILabel *l1 = [self riLabel:[NSString stringWithFormat:@"EC：%@", ecOK ? ec.lastPathComponent : @"未找到目录"]
                           size:11.5 weight:UIFontWeightRegular color:ecOK ? CalenorTheme.secondaryLabelColor : [CalenorTheme dangerColor]];
    l1.lineBreakMode = NSLineBreakByTruncatingMiddle;
    l1.frame = CGRectMake(14, 31, cw - 28, 16);
    [info addSubview:l1];
    UILabel *l2 = [self riLabel:@"布吉岛：注入时自动查找 HudAddonScript.mcp" size:11.5 weight:UIFontWeightRegular color:CalenorTheme.secondaryLabelColor];
    l2.frame = CGRectMake(14, 49, cw - 28, 16);
    [info addSubview:l2];
    *yPtr += 72.0 + 12.0;

    NSInteger rows = (NSInteger)_pNames.count;
    CGFloat listH = rows > 0 ? (10.0 + rows * 46.0) : 60.0;
    UIView *list = [self riCardIn:_contentView x:14 y:*yPtr width:cw height:listH];
    if (rows == 0) {
        UILabel *empty = [self riLabel:@"队列为空，去「MCP 插件」里点 + 加入" size:12.5 weight:UIFontWeightRegular color:CalenorTheme.secondaryLabelColor];
        empty.textAlignment = NSTextAlignmentCenter;
        empty.frame = CGRectMake(10, 0, cw - 20, listH);
        [list addSubview:empty];
    } else {
        for (NSInteger i = 0; i < rows; i++) {
            NSString *name = _pNames[(NSUInteger)i];
            UILabel *l = [self riLabel:[NSString stringWithFormat:@"%ld. %@", (long)i + 1, name] size:13.5 weight:UIFontWeightMedium color:CalenorTheme.labelColor];
            l.frame = CGRectMake(14, 10.0 + i * 46.0 + 10.0, cw - 14 - 14 - 66, 20);
            l.lineBreakMode = NSLineBreakByTruncatingMiddle;
            [list addSubview:l];
            __weak typeof(self) wself = self;
            UIButton *rm = [self riButton:@"移除" style:RIBtnStyleDanger frame:CGRectMake(cw - 14 - 60, 10.0 + i * 46.0 + 7.0, 60, 30) handler:^{
                __strong typeof(wself) s = wself;
                if (!s) return;
                [[CalenorResourceInjector shared] removePluginFromQueueAtIndex:(NSUInteger)i];
                [s reloadAll];
            }];
            [list addSubview:rm];
            if (i < rows - 1) [self riAddSeparatorTo:list x:14 y:10.0 + (i + 1) * 46.0 - 0.5 width:cw - 28.0];
        }
    }
    *yPtr += listH + 12.0;

    UIView *actions = [self riCardIn:_contentView x:14 y:*yPtr width:cw height:98];
    CGFloat gap = 8.0;
    CGFloat bw = (cw - 28.0 - gap) / 2.0;
    __weak typeof(self) wself = self;
    UIButton *clear = [self riButton:@"清空队列" style:RIBtnStyleDanger frame:CGRectMake(14, 9, bw, 36) handler:^{
        __strong typeof(wself) s = wself;
        if (!s) return;
        [[CalenorResourceInjector shared] clearPluginQueue];
        [s reloadAll];
        [CalenorToastView showToast:@"MCP 插件队列已清空" isError:NO];
    }];
    UIButton *undo = [self riButton:@"撤销上次注入" style:RIBtnStyleSecondary frame:CGRectMake(14 + bw + gap, 9, bw, 36) handler:^{
        __strong typeof(wself) s = wself;
        if (!s) return;
        [s runResultAction:^NSDictionary<NSString *, id> *{ return [[CalenorResourceInjector shared] undoLastPluginInjection]; }];
    }];
    UIButton *ecBtn = [self riButton:@"注入 EC" style:RIBtnStylePrimary frame:CGRectMake(14, 53, bw, 36) handler:^{
        __strong typeof(wself) s = wself;
        if (!s) return;
        [s runResultAction:^NSDictionary<NSString *, id> *{ return [[CalenorResourceInjector shared] injectPluginQueueToEC]; }];
    }];
    UIButton *bjBtn = [self riButton:@"注入布吉岛" style:RIBtnStylePrimary frame:CGRectMake(14 + bw + gap, 53, bw, 36) handler:^{
        __strong typeof(wself) s = wself;
        if (!s) return;
        [s runResultAction:^NSDictionary<NSString *, id> *{ return [[CalenorResourceInjector shared] injectPluginQueueToBijidao]; }];
    }];
    [actions addSubview:clear];
    [actions addSubview:undo];
    [actions addSubview:ecBtn];
    [actions addSubview:bjBtn];
    *yPtr += 98.0 + 12.0;
}

#pragma mark 皮肤库

- (void)buildSkinTabWithWidth:(CGFloat)w y:(CGFloat *)yPtr {
    CGFloat cw = [self riCardWidthForContentWidth:w];
    NSInteger rows = (NSInteger)_skins.count;
    UIView *info = [self riCardIn:_contentView x:14 y:*yPtr width:cw height:40];
    UILabel *t = [self riLabel:[NSString stringWithFormat:@"皮肤库 · %ld 个", (long)rows] size:14 weight:UIFontWeightSemibold color:CalenorTheme.labelColor];
    t.frame = CGRectMake(14, 9, cw - 28, 22);
    [info addSubview:t];
    *yPtr += 40.0 + 12.0;

    CGFloat listH = rows > 0 ? (12.0 + rows * 56.0) : 64.0;
    UIView *list = [self riCardIn:_contentView x:14 y:*yPtr width:cw height:listH];
    if (rows == 0) {
        UILabel *empty = [self riLabel:@"Documents/Skin_packs 里没有 .png / .zip 皮肤" size:12.5 weight:UIFontWeightRegular color:CalenorTheme.secondaryLabelColor];
        empty.textAlignment = NSTextAlignmentCenter;
        empty.frame = CGRectMake(10, 0, cw - 20, listH);
        [list addSubview:empty];
    } else {
        for (NSInteger i = 0; i < rows; i++) {
            NSDictionary *skin = _skins[(NSUInteger)i];
            NSString *name = skin[@"name"];
            BOOL isZip = [skin[@"isZip"] boolValue];
            UIImage *preview = nil;
            NSString *previewPath = [skin[@"previewPath"] isKindOfClass:[NSString class]] ? skin[@"previewPath"] : nil;
            if (previewPath.length) preview = [UIImage imageWithContentsOfFile:previewPath];
            __weak typeof(self) wself = self;
            UIButton *btn = [self riButton:@"注入" style:RIBtnStylePrimary frame:CGRectMake(0, 0, 64, 32) handler:^{
                __strong typeof(wself) s = wself;
                if (!s) return;
                NSString *sp = [skin[@"path"] copy];
                [s presentSkinSlotsForPath:sp isZip:isZip sourceButton:nil];
            }];
            NSString *sub = isZip ? @"皮肤包（.zip）" : @"皮肤贴图（.png）";
            [self riAddRowWithIcon:preview symbol:isZip ? @"shippingbox.fill" : @"person.crop.square.fill"
                              name:name sub:sub toCard:list y:6.0 + i * 56.0 width:cw trailingView:btn];
            if (i < rows - 1) [self riAddSeparatorTo:list x:60 y:6.0 + (i + 1) * 56.0 - 0.5 width:cw - 74.0];
        }
    }
    *yPtr += listH + 12.0;
}

#pragma mark - 动作

- (void)runResultAction:(NSDictionary<NSString *, id> *(^)(void))work {
    if (_busy || !work) return;
    [self setBusy:YES];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary<NSString *, id> *res = work();
        NSString *msg = [res[@"message"] isKindOfClass:[NSString class]] ? res[@"message"] : @"";
        BOOL ok = [res[@"ok"] boolValue];
        dispatch_async(dispatch_get_main_queue(), ^{
            [self setBusy:NO];
            if (msg.length) [CalenorToastView showToast:msg isError:!ok];
            if (ok) {
                [CalenorUISfx play:CalenorSfxSuccess]; // R117：注入成功提示音
                UINotificationFeedbackGenerator *fb = [[UINotificationFeedbackGenerator alloc] init];
                [fb notificationOccurred:UINotificationFeedbackTypeSuccess];
            } else {
                [CalenorUISfx play:CalenorSfxOff];
            }
            [self reloadAll];
        });
    });
}

- (UIViewController *)riTopViewController {
    UIViewController *vc = self.window.rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    return vc;
}

- (void)confirmTitle:(NSString *)title message:(NSString *)message actionTitle:(NSString *)actionTitle handler:(void (^)(void))handler {
    UIViewController *top = [self riTopViewController];
    if (!top) return;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) wself = self;
    [alert addAction:[UIAlertAction actionWithTitle:actionTitle style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction *a) {
        __strong typeof(wself) s = wself;
        if (s && handler) handler();
    }]];
    [top presentViewController:alert animated:YES completion:nil];
}

- (void)presentSkinSlotsForPath:(NSString *)skinPath isZip:(BOOL)isZip sourceButton:(nullable UIButton *)sourceButton {
    if (_busy) return;
    CalenorResourceInjector *e = [CalenorResourceInjector shared];
    NSArray<NSDictionary<NSString *, NSString *> *> *slots = [e skinSlots];
    if (slots.count == 0) {
        [CalenorToastView showToast:@"没有找到皮肤记录槽位" isError:YES];
        return;
    }
    UIViewController *top = [self riTopViewController];
    if (!top) return;
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"选择注入槽位" message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) wself = self;
    for (NSDictionary<NSString *, NSString *> *slot in slots) {
        NSString *displayName = slot[@"displayName"] ?: @"未命名槽位";
        NSString *jsonPath = slot[@"jsonPath"];
        [sheet addAction:[UIAlertAction actionWithTitle:displayName style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
            __strong typeof(wself) s = wself;
            if (!s) return;
            NSString *sp = [skinPath copy];
            NSString *jp = [jsonPath copy];
            [s runResultAction:^NSDictionary<NSString *, id> *{
                return [[CalenorResourceInjector shared] injectSkinAtPath:sp isZip:isZip targetRecordPath:jp];
            }];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    UIPopoverPresentationController *pop = sheet.popoverPresentationController;
    if (pop) {
        pop.sourceView = sourceButton ?: self;
        pop.sourceRect = sourceButton ? sourceButton.bounds : CGRectMake(self.bounds.size.width / 2.0, self.bounds.size.height / 2.0, 1, 1);
        pop.permittedArrowDirections = UIPopoverArrowDirectionAny;
    }
    [top presentViewController:sheet animated:YES completion:nil];
}

@end
