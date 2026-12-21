// CalenorResourceInjectorView.m — 视觉美化页内嵌「资源注入器」子页。
// 视觉约定：根视图透明（透出 Calenor 外卡液态玻璃/毛玻璃），所有区块用 applySettingsBlockStyle；
// 尺寸跟随 _contentWrap，圆角由外层卡片裁剪；不含作者信息/说明小字。
#import "CalenorResourceInjectorView.h"
#import "CalenorResourceInjector.h"
#import "CalenorTheme.h"
#import "CalenorUISfx.h"
#import <ImageIO/ImageIO.h>
@interface CalenorResourceInjector (RISnapshot121)
- (void)riSync121:(NSArray<NSDictionary<NSString *,id> *> *)packs;
@end
static dispatch_queue_t RIWork121(void) {
    static dispatch_queue_t q; static dispatch_once_t once;
    dispatch_once(&once,^{q=dispatch_queue_create("calenor.pack.work",DISPATCH_QUEUE_SERIAL);});return q;
}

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
    NSDictionary<NSString *, UIImage *> *_icons121;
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
    BOOL glassSel = [[CalenorTheme shared] prefersGlassSelectionHighlight];
    _tabs.selectedSegmentTintColor = glassSel ? [UIColor colorWithWhite:1.0 alpha:0.22]
                                              : [[CalenorTheme shared].accentColor colorWithAlphaComponent:0.78];
    _tabs.tintColor = CalenorTheme.secondaryLabelColor;
    _tabs.layer.cornerRadius = 10.0;
    if ([_tabs.layer respondsToSelector:@selector(setCornerCurve:)]) _tabs.layer.cornerCurve = kCACornerCurveContinuous;
    _tabs.layer.masksToBounds = YES;
    [CalenorTheme applySettingsBlockStyle:_tabs];
    UIFont *tabFont = [UIFont systemFontOfSize:12.5 weight:UIFontWeightMedium];
    [_tabs setTitleTextAttributes:@{NSForegroundColorAttributeName: CalenorTheme.secondaryLabelColor,
                                    NSFontAttributeName: tabFont}
                         forState:UIControlStateNormal];
    [_tabs setTitleTextAttributes:@{NSForegroundColorAttributeName: glassSel ? CalenorTheme.labelColor : UIColor.whiteColor,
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
    // A1：安全区内排版；标题行 48、返回/刷新 44×44、分段 44，横向页边距 14，禁止按钮伸出安全区。
    UIEdgeInsets safe = self.safeAreaInsets;
    CGFloat safeL = MAX(0.0, safe.left);
    CGFloat safeR = MAX(0.0, safe.right);
    CGFloat safeB = MAX(0.0, safe.bottom);
    CGFloat contentW = MAX(1.0, w - safeL - safeR);
    CGFloat pageInset = 14.0;
    CGFloat touchSize = 44.0;
    CGFloat titleRowH = 48.0;
    BOOL standalone = (self.onClose == nil);
    _backButton.hidden = standalone;
    _backButton.frame = CGRectMake(safeL + pageInset, 2.0, 104.0, touchSize);
    _titleLabel.textAlignment = standalone ? NSTextAlignmentLeft : NSTextAlignmentCenter;
    _titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    _titleLabel.adjustsFontSizeToFitWidth = YES;
    _titleLabel.minimumScaleFactor = 0.76;
    CGFloat rightReserve = pageInset + touchSize + 6.0;
    if (standalone) {
        CGFloat titleW = MAX(1.0, contentW - pageInset - 4.0 - rightReserve);
        _titleLabel.frame = CGRectMake(safeL + pageInset + 4.0, 2.0, titleW, touchSize);
    } else {
        CGFloat leftReserve = pageInset + 104.0 + 6.0;
        CGFloat titleW = MAX(1.0, contentW - leftReserve - rightReserve);
        _titleLabel.frame = CGRectMake(safeL + leftReserve, 2.0, titleW, touchSize);
    }
    _refreshButton.frame = CGRectMake(w - safeR - pageInset - touchSize, 2.0, touchSize, touchSize);
    _spinner.center = CGPointMake(CGRectGetMidX(_refreshButton.frame), CGRectGetMidY(_refreshButton.frame));
    _tabs.frame = CGRectMake(safeL + pageInset, titleRowH, MAX(1.0, contentW - pageInset * 2.0), touchSize);
    CGFloat scrollY = titleRowH + touchSize + 8.0;
    _scroll.frame = CGRectMake(safeL, scrollY, contentW, MAX(1.0, h - scrollY - safeB));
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
    _scroll.userInteractionEnabled=!busy; _refreshButton.hidden=busy;
    _tabs.enabled = !busy;
    _refreshButton.enabled = !busy;
    if (busy) [_spinner startAnimating]; else [_spinner stopAnimating];
}

- (void)reloadData {
    if(_busy)return;
    [self setBusy:YES];
    __weak typeof(self) weak=self;
    dispatch_async(RIWork121(), ^{ @autoreleasepool {
        CalenorResourceInjector *e=CalenorResourceInjector.shared;
        NSArray *packs=[e scanResourcePacks]; [e riSync121:packs];
        NSArray *plugins=[e scanPluginNames], *skins=[e scanSkins], *candidates=[e resourcePackCandidates];
        NSMutableDictionary *icons=[NSMutableDictionary dictionary];
        for(NSDictionary *p in packs) @autoreleasepool {
            NSString *path=p[@"iconPath"]; if(!path.length)continue;
            CGImageSourceRef src=CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path],NULL);
            if(!src)continue;
            NSDictionary *opts=@{(id)kCGImageSourceCreateThumbnailFromImageAlways:@YES,(id)kCGImageSourceShouldCacheImmediately:@YES,(id)kCGImageSourceThumbnailMaxPixelSize:@132,(id)kCGImageSourceCreateThumbnailWithTransform:@YES};
            CGImageRef image=CGImageSourceCreateThumbnailAtIndex(src,0,(__bridge CFDictionaryRef)opts);
            if(image){icons[p[@"path"]]=[UIImage imageWithCGImage:image]; CGImageRelease(image);} CFRelease(src);
        }
        dispatch_async(dispatch_get_main_queue(),^{
            __strong typeof(weak) owner=weak; if(!owner)return;
            owner->_packs=packs; owner->_icons121=icons; owner->_plugins=plugins; owner->_skins=skins;
            owner->_rNames=e.resourceQueueNames; owner->_rPaths=e.resourceQueuePaths;
            owner->_pNames=e.pluginQueueNames; owner->_pPaths=e.pluginQueuePaths; owner->_candidates=candidates;
            [owner setBusy:NO]; [owner rebuildContent];
        });
    }});
}

- (void)reloadAll {
    [self reloadData];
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
    b.exclusiveTouch = YES;
    b.layer.cornerRadius = MIN(10.0, frame.size.height / 2.0);
    if ([b.layer respondsToSelector:@selector(setCornerCurve:)]) b.layer.cornerCurve = kCACornerCurveContinuous;
    b.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    b.titleLabel.adjustsFontSizeToFitWidth = YES;
    b.titleLabel.minimumScaleFactor = 0.78;
    // 资源页操作按钮：玻璃开启时统一走液态玻璃材质（不再做蓝色填充/透明描边两套风格）；
    // 玻璃关闭/液态玻璃关闭时按旧样式回退，避免“玻璃关但仍白实底/失去危险语义”的四象限分裂。
    BOOL glassOn = [[CalenorTheme shared] glassEnabled];
    BOOL glassMode = [[CalenorTheme shared] prefersGlassSelectionHighlight];
    b.backgroundColor = UIColor.clearColor;
    b.layer.borderWidth = 0.0;
    b.layer.borderColor = nil;
    if (!glassOn) {
        if (style == RIBtnStylePrimary) {
            b.backgroundColor = [[CalenorTheme shared] accentSoftColor];
            [b setTitleColor:[[CalenorTheme shared] accentColor] forState:UIControlStateNormal];
        } else if (style == RIBtnStyleDanger) {
            b.backgroundColor = [[CalenorTheme dangerColor] colorWithAlphaComponent:0.12];
            [b setTitleColor:[CalenorTheme dangerColor] forState:UIControlStateNormal];
        } else {
            b.layer.borderWidth = 1.0;
            b.layer.borderColor = CalenorTheme.hairlineColor.CGColor;
            [b setTitleColor:CalenorTheme.secondaryLabelColor forState:UIControlStateNormal];
        }
    } else {
        [b setTitleColor:(glassMode ? CalenorTheme.labelColor : [[CalenorTheme shared] accentColor]) forState:UIControlStateNormal];
    }
    [b setTitle:title forState:UIControlStateNormal];
    if (glassOn) {
        // R123：资源页小按钮用液态玻璃本体，但不再套外层描边/顶高光（用户反馈玻璃里再加描边丑）。
        [[CalenorTheme shared] markGlassNoRim:b];
        [[CalenorTheme shared] applyGlassToPanel:b material:CalenorThemeMaterialSettingsBlock];
        b.layer.borderWidth = 0.0;
        b.layer.borderColor = UIColor.clearColor.CGColor;
    }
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

- (CGFloat)riCardWidthForContentWidth:(CGFloat)w { return MAX(1.0, w - 28.0); }

#pragma mark 资源包 / 注入队列

- (void)buildResourceTabWithWidth:(CGFloat)w y:(CGFloat *)yPtr {
    CGFloat cw = MAX(1.0, [self riCardWidthForContentWidth:w]);
    CGFloat cardPad = 12.0;
    NSString *target = _candidates.firstObject;

    // 目标材质包：状态卡高度 60，切换按钮 56×44。
    UIView *status = [self riCardIn:_contentView x:14 y:*yPtr width:cw height:60];
    UILabel *t = [self riLabel:@"目标材质包" size:14 weight:UIFontWeightSemibold color:CalenorTheme.labelColor];
    t.frame = CGRectMake(cardPad, 7, MAX(1.0, cw - cardPad * 2.0), 20);
    [status addSubview:t];
    BOOL hasSwitch = (_candidates.count > 1);
    CGFloat switchW = 56.0;
    CGFloat pathRight = cardPad + (hasSwitch ? switchW + 8.0 : 0.0);
    UILabel *pathL = [self riLabel:target.length ? target.lastPathComponent : @"未找到游戏材质包目录"
                              size:13 weight:UIFontWeightMedium
                             color:target.length ? CalenorTheme.secondaryLabelColor : [CalenorTheme dangerColor]];
    pathL.lineBreakMode = NSLineBreakByTruncatingMiddle;
    pathL.frame = CGRectMake(cardPad, 30, MAX(1.0, cw - cardPad - pathRight), 20);
    [status addSubview:pathL];
    if (hasSwitch) {
        __weak typeof(self) wself = self;
        UIButton *switchBtn = [self riButton:@"切换" style:RIBtnStyleSecondary
                                       frame:CGRectMake(cw - cardPad - switchW, 8, switchW, 44)
                                     handler:^{
            __strong typeof(wself) s = wself;
            if (!s || s->_busy) return;
            NSString *next = [[CalenorResourceInjector shared] cyclePreferredResourcePackDir];
            if (!next.length) return;
            [s reloadAll];
            [CalenorToastView showToast:[NSString stringWithFormat:@"已切换目标：%@", next.lastPathComponent] isError:NO];
        }];
        [status addSubview:switchBtn];
    }
    *yPtr += 60.0 + 12.0;

    // 优先级标题（越靠上优先级越高；极窄时隐藏右侧提示，避免与标题重叠）。
    {
        UILabel *h = [self riLabel:@"注入优先级" size:14 weight:UIFontWeightSemibold color:CalenorTheme.labelColor];
        CGFloat hW = MIN(120.0, MAX(1.0, cw * 0.45));
        h.frame = CGRectMake(14, *yPtr, hW, 20);
        [_contentView addSubview:h];
        UILabel *hint = [self riLabel:@"越靠上优先级越高" size:12 weight:UIFontWeightRegular color:CalenorTheme.tertiaryLabelColor];
        hint.textAlignment = NSTextAlignmentRight;
        CGFloat hintW = cw - 14.0 - (14.0 + hW) - 6.0;
        hint.hidden = (hintW < 72.0);
        hint.frame = CGRectMake(cw - 14.0 - MAX(0.0, hintW), *yPtr, MAX(0.0, hintW), 20);
        [_contentView addSubview:hint];
        *yPtr += 28.0;
    }

    // 资源包优先级列表：常规行 64（封面 40、左距 12、文案起点 62、右侧预留 100）；
    // 极窄时改为“内容行 + 操作行”两行展示，避免文本用 MAX(60,…) 硬撑到按钮下方。
    NSInteger rows = (NSInteger)_rPaths.count;
    CGFloat textStart = 62.0;
    CGFloat trailingReserve = 100.0; // 44 + 4 + 44 + 8
    CGFloat textW = cw - textStart - trailingReserve;
    BOOL narrow = (textW < 68.0);
    CGFloat rowH = narrow ? 112.0 : 64.0;
    CGFloat listH = rows > 0 ? (CGFloat)rows * rowH : 64.0;
    UIView *list = [self riCardIn:_contentView x:14 y:*yPtr width:cw height:listH];
    if (rows == 0) {
        UILabel *empty = [self riLabel:@"把资源包放入 MCPacks 后刷新" size:13 weight:UIFontWeightMedium color:CalenorTheme.secondaryLabelColor];
        empty.textAlignment = NSTextAlignmentCenter;
        empty.numberOfLines = narrow ? 2 : 1;
        empty.lineBreakMode = narrow ? NSLineBreakByWordWrapping : NSLineBreakByTruncatingTail;
        empty.frame = CGRectMake(cardPad, 0, MAX(1.0, cw - cardPad * 2.0), listH);
        [list addSubview:empty];
    } else {
        CGFloat coverSide = 40.0;
        CGFloat btnSide = 44.0;
        CGFloat btnGap = 4.0;
        CGFloat tail = 8.0;
        CGFloat downX = cw - tail - btnSide;
        CGFloat upX = downX - btnGap - btnSide;
        CGFloat btnY = narrow ? 66.0 : ((rowH - btnSide) / 2.0);
        for (NSInteger j = 0; j < rows; j++) {
            // 队列数组 0=最低 → 末位=最高；UI 顶部=最高，↑ = qi+1。
            NSInteger qi = rows - 1 - j;
            NSString *path = qi < (NSInteger)_rPaths.count ? _rPaths[(NSUInteger)qi] : @"";
            NSString *name = qi < (NSInteger)_rNames.count ? _rNames[(NSUInteger)qi] : path.lastPathComponent;
            UIImage *icon = _icons121[path];

            CGFloat y = (CGFloat)j * rowH;
            UIImageView *iv = [[UIImageView alloc] initWithFrame:CGRectMake(cardPad, y + (narrow ? 12.0 : (rowH - coverSide) / 2.0), coverSide, coverSide)];
            iv.contentMode = icon ? UIViewContentModeScaleAspectFill : UIViewContentModeCenter;
            iv.clipsToBounds = YES;
            iv.layer.cornerRadius = 10.0;
            if ([iv.layer respondsToSelector:@selector(setCornerCurve:)]) iv.layer.cornerCurve = kCACornerCurveContinuous;
            if (icon) {
                iv.image = icon;
            } else {
                iv.image = [UIImage systemImageNamed:@"shippingbox.fill"];
                iv.tintColor = [[CalenorTheme shared] accentColor];
                iv.backgroundColor = [[CalenorTheme shared] accentSoftColor];
            }
            [list addSubview:iv];

            CGFloat labelW = narrow ? MAX(1.0, cw - textStart - cardPad)
                                    : MAX(1.0, cw - textStart - trailingReserve);
            UILabel *nameL = [self riLabel:name size:14.5 weight:UIFontWeightSemibold color:CalenorTheme.labelColor];
            nameL.lineBreakMode = NSLineBreakByTruncatingMiddle;
            nameL.frame = CGRectMake(textStart, y + 10.0, labelW, 24.0);
            [list addSubview:nameL];

            NSString *priText = [NSString stringWithFormat:@"优先级 %ld", (long)(j + 1)];
            if (j == 0) priText = [priText stringByAppendingString:@" · 最高"];
            else if (j == rows - 1) priText = [priText stringByAppendingString:@" · 最低"];
            UILabel *priL = [self riLabel:priText size:12.5 weight:UIFontWeightMedium color:CalenorTheme.secondaryLabelColor];
            priL.lineBreakMode = NSLineBreakByTruncatingTail;
            priL.frame = CGRectMake(textStart, y + 36.0, labelW, 18.0);
            [list addSubview:priL];

            __weak typeof(self) wself = self;
            UIButton *up = [UIButton buttonWithType:UIButtonTypeSystem];
            up.frame = CGRectMake(upX, y + btnY, btnSide, btnSide);
            [up setImage:[UIImage systemImageNamed:@"chevron.up"] forState:UIControlStateNormal];
            up.tintColor = j == 0 ? CalenorTheme.tertiaryLabelColor : [[CalenorTheme shared] accentColor];
            up.backgroundColor = j == 0 ? UIColor.clearColor : [[CalenorTheme shared] accentSoftColor];
            up.layer.cornerRadius = 10.0;
            if ([up.layer respondsToSelector:@selector(setCornerCurve:)]) up.layer.cornerCurve = kCACornerCurveContinuous;
            up.enabled = (j != 0);
            up.exclusiveTouch = YES;
            up.accessibilityLabel = @"提高优先级";
            [up addAction:[UIAction actionWithHandler:^(__unused UIAction *a) {
                __strong typeof(wself) s = wself;
                if (!s || s->_busy) return;
                if (qi + 1 >= (NSInteger)s->_rPaths.count) return;
                [CalenorUISfx play:CalenorSfxClick];
                CGPoint saved = s->_scroll.contentOffset;
                [[CalenorResourceInjector shared] moveResourceQueueItemFromIndex:qi toIndex:qi + 1];
                s->_rNames = CalenorResourceInjector.shared.resourceQueueNames;
                s->_rPaths = CalenorResourceInjector.shared.resourceQueuePaths;
                [s rebuildContent];
                CGFloat maxY = MAX(0.0, s->_scroll.contentSize.height - s->_scroll.bounds.size.height);
                saved.y = MIN(MAX(0.0, saved.y), maxY);
                s->_scroll.contentOffset = saved;
            }] forControlEvents:UIControlEventTouchUpInside];
            [list addSubview:up];

            UIButton *down = [UIButton buttonWithType:UIButtonTypeSystem];
            down.frame = CGRectMake(downX, y + btnY, btnSide, btnSide);
            [down setImage:[UIImage systemImageNamed:@"chevron.down"] forState:UIControlStateNormal];
            down.tintColor = (j == rows - 1) ? CalenorTheme.tertiaryLabelColor : [[CalenorTheme shared] accentColor];
            down.backgroundColor = (j == rows - 1) ? UIColor.clearColor : [[CalenorTheme shared] accentSoftColor];
            down.layer.cornerRadius = 10.0;
            if ([down.layer respondsToSelector:@selector(setCornerCurve:)]) down.layer.cornerCurve = kCACornerCurveContinuous;
            down.enabled = (j != rows - 1);
            down.exclusiveTouch = YES;
            down.accessibilityLabel = @"降低优先级";
            [down addAction:[UIAction actionWithHandler:^(__unused UIAction *a) {
                __strong typeof(wself) s = wself;
                if (!s || s->_busy) return;
                if (qi <= 0 || qi >= (NSInteger)s->_rPaths.count) return;
                [CalenorUISfx play:CalenorSfxClick];
                CGPoint saved = s->_scroll.contentOffset;
                [[CalenorResourceInjector shared] moveResourceQueueItemFromIndex:qi toIndex:qi - 1];
                s->_rNames = CalenorResourceInjector.shared.resourceQueueNames;
                s->_rPaths = CalenorResourceInjector.shared.resourceQueuePaths;
                [s rebuildContent];
                CGFloat maxY = MAX(0.0, s->_scroll.contentSize.height - s->_scroll.bounds.size.height);
                saved.y = MIN(MAX(0.0, saved.y), maxY);
                s->_scroll.contentOffset = saved;
            }] forControlEvents:UIControlEventTouchUpInside];
            [list addSubview:down];

            if (j < rows - 1) {
                [self riAddSeparatorTo:list x:textStart y:y + rowH - 0.5 width:MAX(1.0, cw - textStart - cardPad)];
            }
        }
    }
    *yPtr += listH + 12.0;

    // 主操作 48；后三项：有效宽 ≥250 双列各 44，否则单列各 44；卡片高度随行数计算。
    CGFloat innerW = MAX(1.0, cw - cardPad * 2.0);
    BOOL singleCol = (innerW < 250.0);
    CGFloat primaryH = 48.0;
    CGFloat gridBtnH = 44.0;
    CGFloat gridGap = 10.0;
    NSInteger gridRows = singleCol ? 4 : 2;
    CGFloat gridH = gridRows * gridBtnH + (gridRows - 1) * gridGap;
    CGFloat actionsH = cardPad + primaryH + gridGap + gridH + cardPad;
    UIView *actions = [self riCardIn:_contentView x:14 y:*yPtr width:cw height:actionsH];
    __weak typeof(self) wself = self;
    UIButton *inject = [self riButton:@"开始注入" style:RIBtnStylePrimary
                                frame:CGRectMake(cardPad, cardPad, innerW, primaryH)
                              handler:^{
        __strong typeof(wself) s = wself;
        if (!s || s->_busy) return;
        if (s->_rPaths.count == 0) {
            [CalenorToastView showToast:@"请先把资源包放入 MCPacks 后刷新" isError:YES];
            return;
        }
        [s runResultAction:^NSDictionary<NSString *, id> *{
            return [[CalenorResourceInjector shared] injectResourceQueue];
        }];
    }];
    inject.titleLabel.font = [UIFont systemFontOfSize:15.5 weight:UIFontWeightSemibold];
    inject.exclusiveTouch = YES;
    [actions addSubview:inject];

    CGFloat gridTop = cardPad + primaryH + gridGap;
    CGFloat bw = singleCol ? innerW : (innerW - gridGap) / 2.0;
    CGFloat x0 = cardPad;
    CGFloat x1 = singleCol ? cardPad : cardPad + bw + gridGap;
    CGFloat y0 = gridTop;
    CGFloat y1 = gridTop + gridBtnH + gridGap;
    CGFloat y2 = y1 + gridBtnH + gridGap;
    CGFloat y3 = y2 + gridBtnH + gridGap;

    UIButton *undo = [self riButton:@"撤销上次" style:RIBtnStyleSecondary
                              frame:CGRectMake(x0, y0, bw, gridBtnH) handler:^{
        __strong typeof(wself) s = wself;
        if (!s || s->_busy) return;
        [s runResultAction:^NSDictionary<NSString *, id> *{
            return [[CalenorResourceInjector shared] undoLastResourceInjection];
        }];
    }];
    UIButton *restoreAll = [self riButton:@"全部还原" style:RIBtnStyleSecondary
                                    frame:CGRectMake(singleCol ? x0 : x1, singleCol ? y1 : y0, bw, gridBtnH)
                                  handler:^{
        __strong typeof(wself) s = wself;
        if (!s || s->_busy) return;
        [s confirmTitle:@"全部还原"
                 message:@"会恢复当前目标及历史目标的所有注入与清理缓存备份（含以前旧备份），确定？"
             actionTitle:@"全部还原" handler:^{
            __strong typeof(wself) s2 = wself;
            if (!s2 || s2->_busy) return;
            [s2 runResultAction:^NSDictionary<NSString *, id> *{
                return [[CalenorResourceInjector shared] restoreAllInjections];
            }];
        }];
    }];
    UIButton *restoreVanilla = [self riButton:@"恢复原版资源" style:RIBtnStyleSecondary
                                        frame:CGRectMake(singleCol ? x0 : x0, singleCol ? y2 : y1, bw, gridBtnH)
                                      handler:^{
        __strong typeof(wself) s = wself;
        if (!s || s->_busy) return;
        [s confirmTitle:@"恢复原版资源"
                 message:@"会用安装包内置原版 vanilla + oreui 覆盖当前目标并清理已知注入新增文件（不删存档/键位），确定？"
             actionTitle:@"恢复原版" handler:^{
            __strong typeof(wself) s2 = wself;
            if (!s2 || s2->_busy) return;
            [s2 runResultAction:^NSDictionary<NSString *, id> *{
                return [[CalenorResourceInjector shared] restoreOriginalVanillaResources];
            }];
        }];
    }];
    UIButton *clean = [self riButton:@"清理游戏缓存" style:RIBtnStyleSecondary
                               frame:CGRectMake(singleCol ? x0 : x1, singleCol ? y3 : y1, bw, gridBtnH) handler:^{
        __strong typeof(wself) s = wself;
        if (!s || s->_busy) return;
        [s confirmTitle:@"清理游戏缓存"
                 message:@"会把匹配到的缓存文件移到备份目录（可用“全部还原”恢复），确定继续？"
             actionTitle:@"清理" handler:^{
            __strong typeof(wself) s2 = wself;
            if (!s2 || s2->_busy) return;
            [s2 runResultAction:^NSDictionary<NSString *, id> *{
                return [[CalenorResourceInjector shared] cleanGameCache];
            }];
        }];
    }];
    undo.exclusiveTouch = YES;
    restoreAll.exclusiveTouch = YES;
    clean.exclusiveTouch = YES;
    [actions addSubview:undo];
    [actions addSubview:restoreAll];
    [actions addSubview:restoreVanilla];
    [actions addSubview:clean];
    *yPtr += actionsH + 12.0;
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
    dispatch_async(RIWork121(), ^{
        NSDictionary<NSString *, id> *res = work();
        NSString *msg = [res[@"message"] isKindOfClass:[NSString class]] ? res[@"message"] : @"";
        BOOL ok = [res[@"ok"] boolValue];
        dispatch_async(dispatch_get_main_queue(), ^{
            [self setBusy:NO];
            NSString *showMsg = msg;
            if (!ok) {
                if (!showMsg.length) showMsg = @"注入失败：未知原因";
                else if ([showMsg rangeOfString:@"失败"].location == NSNotFound) showMsg = [@"注入失败：" stringByAppendingString:showMsg];
            }
            if (showMsg.length) [CalenorToastView showToast:showMsg isError:!ok];
            UINotificationFeedbackGenerator *fb = [[UINotificationFeedbackGenerator alloc] init];
            if (ok) {
                [CalenorUISfx play:CalenorSfxSuccess]; // R117/R129：成功提示音
                [fb notificationOccurred:UINotificationFeedbackTypeSuccess];
            } else {
                [CalenorUISfx play:CalenorSfxOff]; // R129：失败也有明确提示音
                [fb notificationOccurred:UINotificationFeedbackTypeError];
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
