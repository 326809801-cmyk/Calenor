// CalenorNeteaseLoginView.m — R26 F1/F2：「网易云」账号页
// 已登录 → 真实账号信息 + 退出登录；未登录 → 拉起官方扫码登录页。
// 全部走 CalenorMusicAuth 的真实接口，不另造登录逻辑；不打印、不落盘任何凭证。
#import "CalenorNeteaseLoginView.h"
#import "CalenorMusicAuth.h"
#import "CalenorTheme.h"
#import "CalenorUISfx.h"

#pragma mark - 版式常量（iPad 横屏为主，手机自适应）

static const CGFloat kNlCardMaxW      = 560.0;   // 账号卡最大宽
static const CGFloat kNlCardMaxH      = 372.0;   // 账号卡最大高
static const CGFloat kNlCardMinW      = 320.0;
static const CGFloat kNlCardMinH      = 300.0;
static const CGFloat kNlPad           = 24.0;    // 卡片内边距
static const CGFloat kNlAvatar        = 72.0;    // 头像直径
static const CGFloat kNlTitleSize     = 19.0;
static const CGFloat kNlSubSize       = 12.0;
static const CGFloat kNlNameSize      = 20.0;
static const CGFloat kNlMetaSize      = 12.5;
static const CGFloat kNlBtnH          = 46.0;
static const CGFloat kNlBtnRadius     = 14.0;    // 「有点带方」的胶囊：明显不是全胶囊
static const CGFloat kNlBadgeH        = 22.0;
static const CGFloat kNlBadgeRadius   = 8.0;
static const CGFloat kNlGap           = 16.0;

@interface CalenorNeteaseLoginView ()
@property (nonatomic, copy, nullable) void (^onClose)(void);
@property (nonatomic, copy, nullable) CalenorNeteaseLoginStateChanged stateChanged;

@property (nonatomic, strong) UIView   *card;
@property (nonatomic, strong) UILabel  *titleLabel;
@property (nonatomic, strong) UILabel  *subLabel;
@property (nonatomic, strong) UIButton *closeBtn;

@property (nonatomic, strong) UIView   *avatarWrap;   // 圆形头像底
@property (nonatomic, strong) UILabel  *avatarGlyph;  // 昵称首字
@property (nonatomic, strong) UILabel  *nameLabel;
@property (nonatomic, strong) UILabel  *metaLabel;
@property (nonatomic, strong) UILabel  *badgeLabel;   // 会员/未登录 徽标
@property (nonatomic, strong) UIView   *badgeWrap;

@property (nonatomic, strong) UIButton *primaryBtn;   // 扫码登录 / 退出登录
@property (nonatomic, strong) UILabel  *statusLabel;  // 底部状态行

@property (nonatomic, strong) UIActivityIndicatorView *spinner;
@property (nonatomic, assign) BOOL busy;
@end

@implementation CalenorNeteaseLoginView

#pragma mark - 构造

- (instancetype)initWithFrame:(CGRect)frame
                      onClose:(nullable void (^)(void))onClose
                 stateChanged:(nullable CalenorNeteaseLoginStateChanged)stateChanged {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    _onClose = [onClose copy];
    _stateChanged = [stateChanged copy];
    self.backgroundColor = [UIColor clearColor];
    self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

    [self buildCard];
    [self applyStateAnimated:NO];
    return self;
}

+ (instancetype)presentInView:(UIView *)container
                      onClose:(nullable void (^)(void))onClose
                 stateChanged:(nullable CalenorNeteaseLoginStateChanged)stateChanged {
    if (!container) return nil;
    CalenorNeteaseLoginView *v = [[CalenorNeteaseLoginView alloc] initWithFrame:container.bounds
                                                                        onClose:onClose
                                                                   stateChanged:stateChanged];
    v.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    v.alpha = 0.0;
    [container addSubview:v];
    [UIView animateWithDuration:0.22 animations:^{ v.alpha = 1.0; }];
    return v;
}

#pragma mark - 搭骨架（只建一次，状态变化只改内容）

- (void)buildCard {
    CGRect b = self.bounds;
    CGFloat w = MAX(kNlCardMinW, MIN(kNlCardMaxW, b.size.width  - kNlPad * 2.0));
    CGFloat h = MAX(kNlCardMinH, MIN(kNlCardMaxH, b.size.height - kNlPad * 2.0));

    UIView *card = [[UIView alloc] initWithFrame:CGRectMake((b.size.width - w) / 2.0,
                                                            (b.size.height - h) / 2.0, w, h)];
    card.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin |
                            UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin;
    card.layer.cornerRadius = CalenorTheme.radiusCard;
    if ([card.layer respondsToSelector:@selector(setCornerCurve:)]) card.layer.cornerCurve = kCACornerCurveContinuous;
    card.layer.masksToBounds = NO;
    [[CalenorTheme shared] applyGlassToPanel:card material:CalenorThemeMaterialStandard];
    [self addSubview:card];
    self.card = card;

    // —— 标题区 ——
    UILabel *t = [[UILabel alloc] initWithFrame:CGRectZero];
    t.text = @"网易云";
    t.font = [UIFont systemFontOfSize:kNlTitleSize weight:UIFontWeightSemibold];
    t.textColor = CalenorTheme.labelColor;
    [card addSubview:t];
    self.titleLabel = t;

    UILabel *s = [[UILabel alloc] initWithFrame:CGRectZero];
    s.text = @"官方接口 · 凭证仅存本机钥匙串";
    s.font = [UIFont systemFontOfSize:kNlSubSize];
    s.textColor = CalenorTheme.secondaryLabelColor;
    [card addSubview:s];
    self.subLabel = s;

    UIButton *close = [UIButton buttonWithType:UIButtonTypeCustom];
    close.frame = CGRectZero;
    close.layer.cornerRadius = 10.0;
    close.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.06];
    [close setTitle:@"✕" forState:UIControlStateNormal];
    [close setTitleColor:[UIColor colorWithWhite:0.08 alpha:0.56] forState:UIControlStateNormal];
    close.titleLabel.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightMedium];
    [close addTarget:self action:@selector(closeTapped) forControlEvents:UIControlEventTouchUpInside];
    close.hidden = (self.onClose == nil);
    [card addSubview:close];
    self.closeBtn = close;

    // —— 身份区：头像 + 昵称 + 徽标 + meta ——
    UIView *aw = [[UIView alloc] initWithFrame:CGRectZero];
    aw.layer.cornerRadius = kNlAvatar / 2.0;
    aw.layer.masksToBounds = YES;
    aw.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.05];
    aw.layer.borderWidth = 0.5;
    aw.layer.borderColor = [CalenorTheme hairlineColor].CGColor;
    [card addSubview:aw];
    self.avatarWrap = aw;

    UILabel *ag = [[UILabel alloc] initWithFrame:aw.bounds];
    ag.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    ag.textAlignment = NSTextAlignmentCenter;
    ag.font = [UIFont systemFontOfSize:kNlAvatar * 0.42 weight:UIFontWeightSemibold];
    ag.textColor = CalenorTheme.secondaryLabelColor;
    [aw addSubview:ag];
    self.avatarGlyph = ag;

    UILabel *nm = [[UILabel alloc] initWithFrame:CGRectZero];
    nm.font = [UIFont systemFontOfSize:kNlNameSize weight:UIFontWeightSemibold];
    nm.textColor = CalenorTheme.labelColor;
    nm.lineBreakMode = NSLineBreakByTruncatingTail;
    [card addSubview:nm];
    self.nameLabel = nm;

    UIView *bw = [[UIView alloc] initWithFrame:CGRectZero];
    bw.layer.cornerRadius = kNlBadgeRadius;
    bw.layer.masksToBounds = YES;
    bw.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.06];
    [card addSubview:bw];
    self.badgeWrap = bw;

    UILabel *bl = [[UILabel alloc] initWithFrame:bw.bounds];
    bl.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    bl.textAlignment = NSTextAlignmentCenter;
    bl.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightMedium];
    bl.textColor = CalenorTheme.secondaryLabelColor;
    [bw addSubview:bl];
    self.badgeLabel = bl;

    UILabel *mt = [[UILabel alloc] initWithFrame:CGRectZero];
    mt.font = [UIFont systemFontOfSize:kNlMetaSize];
    mt.textColor = CalenorTheme.secondaryLabelColor;
    mt.lineBreakMode = NSLineBreakByTruncatingTail;
    [card addSubview:mt];
    self.metaLabel = mt;

    // —— 主按钮 ——
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
    btn.frame = CGRectZero;
    btn.layer.cornerRadius = kNlBtnRadius;
    if ([btn.layer respondsToSelector:@selector(setCornerCurve:)]) btn.layer.cornerCurve = kCACornerCurveContinuous;
    btn.titleLabel.font = [UIFont systemFontOfSize:15.5 weight:UIFontWeightSemibold];
    btn.adjustsImageWhenHighlighted = NO;
    [btn addTarget:self action:@selector(primaryTapped) forControlEvents:UIControlEventTouchUpInside];
    [btn addTarget:self action:@selector(primaryDown) forControlEvents:UIControlEventTouchDown];
    [btn addTarget:self action:@selector(primaryUp) forControlEvents:UIControlEventTouchUpOutside];
    [btn addTarget:self action:@selector(primaryUp) forControlEvents:UIControlEventTouchCancel];
    [card addSubview:btn];
    self.primaryBtn = btn;

    // —— 状态行 + 转圈 ——
    UILabel *st = [[UILabel alloc] initWithFrame:CGRectZero];
    st.font = [UIFont systemFontOfSize:11.5];
    st.textColor = CalenorTheme.tertiaryLabelColor;
    st.textAlignment = NSTextAlignmentCenter;
    st.numberOfLines = 2;
    [card addSubview:st];
    self.statusLabel = st;

    UIActivityIndicatorView *sp =
        [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    sp.hidesWhenStopped = YES;
    [card addSubview:sp];
    self.spinner = sp;

    [self layoutCard];
}

#pragma mark - 版式（外框尺寸变化时重算）

- (void)layoutSubviews {
    [super layoutSubviews];
    [self layoutCard];
}

- (void)layoutCard {
    UIView *card = self.card;
    if (!card) return;
    CGRect b = self.bounds;
    CGFloat w = MAX(kNlCardMinW, MIN(kNlCardMaxW, b.size.width  - kNlPad * 2.0));
    CGFloat h = MAX(kNlCardMinH, MIN(kNlCardMaxH, b.size.height - kNlPad * 2.0));
    card.frame = CGRectMake((b.size.width - w) / 2.0, (b.size.height - h) / 2.0, w, h);

    CGFloat pad = kNlPad;
    CGFloat innerW = w - pad * 2.0;

    // 标题区
    CGFloat y = pad;
    CGFloat closeW = self.closeBtn.hidden ? 0.0 : 36.0;
    self.titleLabel.frame = CGRectMake(pad, y, innerW - closeW - 12.0, 24.0);
    y += 24.0 + 4.0;
    self.subLabel.frame = CGRectMake(pad, y, innerW - closeW - 12.0, 16.0);
    self.closeBtn.frame = CGRectMake(w - pad - 36.0, pad - 4.0, 36.0, 36.0);

    // 身份区
    CGFloat idTop = pad + 24.0 + 4.0 + 16.0 + kNlGap + 8.0;
    self.avatarWrap.frame = CGRectMake(pad, idTop, kNlAvatar, kNlAvatar);

    CGFloat tx = pad + kNlAvatar + kNlGap;
    CGFloat tw = MAX(60.0, w - pad - tx);
    CGFloat ty = idTop + 4.0;
    self.nameLabel.frame = CGRectMake(tx, ty, tw, 26.0);
    ty += 26.0 + 6.0;

    // 徽标宽度按文字量；meta 行在其下
    CGSize badgeSize = [self.badgeLabel sizeThatFits:CGSizeMake(tw, kNlBadgeH)];
    CGFloat badgeW = MAX(52.0, badgeSize.width + 20.0);
    self.badgeWrap.frame = CGRectMake(tx, ty, badgeW, kNlBadgeH);
    self.badgeLabel.frame = self.badgeWrap.bounds;
    ty += kNlBadgeH + 6.0;
    self.metaLabel.frame = CGRectMake(tx, ty, tw, 18.0);

    // 主按钮贴底
    CGFloat btnW = MIN(innerW, 320.0);
    CGFloat btnX = (w - btnW) / 2.0;
    CGFloat statusH = 34.0;
    CGFloat btnY = h - pad - statusH - 8.0 - kNlBtnH;
    self.primaryBtn.frame = CGRectMake(btnX, btnY, btnW, kNlBtnH);
    self.statusLabel.frame = CGRectMake(pad, h - pad - statusH, innerW, statusH);
    self.spinner.center = CGPointMake(CGRectGetMaxX(self.primaryBtn.frame) - 24.0,
                                      CGRectGetMidY(self.primaryBtn.frame));
}

#pragma mark - 状态渲染

- (void)reload {
    [self applyStateAnimated:YES];
}

- (void)applyStateAnimated:(BOOL)animated {
    CalenorMusicAuth *auth = [CalenorMusicAuth shared];
    BOOL logged = auth.hasSession;

    NSString *nick = auth.nickname.length ? auth.nickname : (logged ? @"网易云用户" : @"未登录");
    self.nameLabel.text = nick;

    // 头像首字：取昵称第一个可见字符；未登录用「云」
    NSString *first = [self firstVisibleGlyphOf:nick] ?: @"云";
    self.avatarGlyph.text = first;

    if (logged) {
        NSInteger vip = auth.vipType;
        if (vip > 0) {
            self.badgeLabel.text = @"会员";
            self.badgeWrap.backgroundColor = [[[CalenorTheme shared] accentColor] colorWithAlphaComponent:0.14];
            self.badgeLabel.textColor = [[CalenorTheme shared] accentColor];
        } else {
            self.badgeLabel.text = @"普通用户";
            self.badgeWrap.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.06];
            self.badgeLabel.textColor = CalenorTheme.secondaryLabelColor;
        }
        self.metaLabel.text = auth.accountId > 0
            ? [NSString stringWithFormat:@"UID %lld", auth.accountId]
            : @"账号信息待验证";
        self.avatarWrap.backgroundColor = [[[CalenorTheme shared] accentColor] colorWithAlphaComponent:0.12];
        self.avatarGlyph.textColor = [[CalenorTheme shared] accentColor];

        [self.primaryBtn setTitle:@"退出登录" forState:UIControlStateNormal];
        [self.primaryBtn setTitleColor:[CalenorTheme dangerColor] forState:UIControlStateNormal];
        self.primaryBtn.backgroundColor = [[CalenorTheme dangerColor] colorWithAlphaComponent:0.10];
        self.primaryBtn.layer.borderWidth = 0.5;
        self.primaryBtn.layer.borderColor = [[CalenorTheme dangerColor] colorWithAlphaComponent:0.28].CGColor;

        self.statusLabel.text = auth.verifiedThisLaunch
            ? @"已在本机验证过登录态"
            : @"已登录 · 点上方按钮可退出";
    } else {
        self.badgeLabel.text = @"未登录";
        self.badgeWrap.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.06];
        self.badgeLabel.textColor = CalenorTheme.tertiaryLabelColor;
        self.metaLabel.text = @"登录后可读取歌单、播放 VIP 歌曲";
        self.avatarWrap.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.05];
        self.avatarGlyph.textColor = CalenorTheme.tertiaryLabelColor;

        [self.primaryBtn setTitle:@"扫码登录" forState:UIControlStateNormal];
        [self.primaryBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        self.primaryBtn.backgroundColor = [[CalenorTheme shared] accentColor];
        self.primaryBtn.layer.borderWidth = 0.0;
        self.primaryBtn.layer.borderColor = [UIColor clearColor].CGColor;

        self.statusLabel.text = @"打开手机网易云音乐 App 扫码";
    }

    [self layoutCard];

    if (animated) {
        // 状态切换用交叉淡入，避免「点一下突然就变了」
        self.card.alpha = 0.55;
        self.card.transform = CGAffineTransformMakeScale(0.985, 0.985);
        [UIView animateWithDuration:0.24
                              delay:0.0
             usingSpringWithDamping:0.92
              initialSpringVelocity:0.2
                            options:UIViewAnimationOptionBeginFromCurrentState
                         animations:^{
                             self.card.alpha = 1.0;
                             self.card.transform = CGAffineTransformIdentity;
                         }
                         completion:nil];
    }
    if (self.stateChanged) self.stateChanged(logged);
}

- (nullable NSString *)firstVisibleGlyphOf:(NSString *)s {
    if (s.length == 0) return nil;
    NSString *trim = [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trim.length == 0) return nil;
    // 取第一个字（emoji 用完整字形簇，避免半个 surrogate）
    NSRange r = [trim rangeOfComposedCharacterSequenceAtIndex:0];
    return [trim substringWithRange:r];
}

#pragma mark - 交互

- (void)closeTapped {
    [CalenorUISfx play:CalenorSfxClose];
    if (self.onClose) self.onClose();
}

- (void)primaryDown {
    if (self.busy) return;
    // 按下回弹：给手感，不改最终颜色
    [UIView animateWithDuration:0.09 animations:^{
        self.primaryBtn.transform = CGAffineTransformMakeScale(0.97, 0.97);
        self.primaryBtn.alpha = 0.86;
    }];
}

- (void)primaryUp {
    [UIView animateWithDuration:0.16
                          delay:0.0
         usingSpringWithDamping:0.7
          initialSpringVelocity:0.4
                        options:UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
                         self.primaryBtn.transform = CGAffineTransformIdentity;
                         self.primaryBtn.alpha = 1.0;
                     }
                     completion:nil];
}

- (void)setBusy:(BOOL)busy {
    _busy = busy;
    self.primaryBtn.enabled = !busy;
    self.primaryBtn.alpha = busy ? 0.6 : 1.0;
    if (busy) {
        [self.spinner startAnimating];
    } else {
        [self.spinner stopAnimating];
    }
}

- (void)primaryTapped {
    if (self.busy) return;
    CalenorMusicAuth *auth = [CalenorMusicAuth shared];
    if (auth.hasSession) {
        [CalenorUISfx play:CalenorSfxOff];
        [self confirmLogout];
    } else {
        [CalenorUISfx play:CalenorSfxOpen];
        [self startScanLogin];
    }
}

#pragma mark 扫码登录

- (void)startScanLogin {
    UIWindow *win = [self hostWindow];
    if (!win) {
        self.statusLabel.text = @"找不到可用窗口，无法拉起登录页";
        return;
    }
    self.busy = YES;
    self.statusLabel.text = @"正在打开官方登录页…";
    __weak typeof(self) ws = self;
    [[CalenorMusicAuth shared] presentLoginOnWindow:win completion:^(BOOL success) {
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(ws) ss = ws;
            if (!ss) return;
            ss.busy = NO;
            if (success) {
                [CalenorUISfx play:CalenorSfxSuccess];
                ss.statusLabel.text = @"登录成功，正在读取账号信息…";
                [ss refreshAccountThenApply];
            } else {
                ss.statusLabel.text = @"已取消登录";
                [ss applyStateAnimated:YES];
            }
        });
    }];
}

- (void)refreshAccountThenApply {
    self.busy = YES;
    __weak typeof(self) ws = self;
    [[CalenorMusicAuth shared] refreshAccountInfo:^(BOOL ok) {
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(ws) ss = ws;
            if (!ss) return;
            ss.busy = NO;
            ss.statusLabel.text = ok ? @"已登录" : @"登录成功，但暂时读不到账号信息";
            [ss applyStateAnimated:YES];
        });
    }];
}

#pragma mark 退出登录

- (void)confirmLogout {
    UIWindow *win = [self hostWindow];
    if (!win) {
        // 找不到窗口时直接执行，避免「点了没反应」
        [self performLogout];
        return;
    }
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"退出登录"
                                                               message:@"退出后将无法读取歌单与播放 VIP 歌曲。"
                                                        preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) ws = self;
    [ac addAction:[UIAlertAction actionWithTitle:@"取消"
                                           style:UIAlertActionStyleCancel
                                         handler:^(UIAlertAction *action) {
                                             (void)action;
                                             [CalenorUISfx play:CalenorSfxClick];
                                         }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"退出登录"
                                           style:UIAlertActionStyleDestructive
                                         handler:^(UIAlertAction *action) {
                                             (void)action;
                                             [ws performLogout];
                                         }]];
    UIViewController *vc = [self hostViewController];
    if (vc) {
        [vc presentViewController:ac animated:YES completion:nil];
    } else {
        [self performLogout];
    }
}

- (void)performLogout {
    self.busy = YES;
    [[CalenorMusicAuth shared] logout];
    self.busy = NO;
    self.statusLabel.text = @"已退出登录";
    [self applyStateAnimated:YES];
}

#pragma mark - 宿主查找

- (nullable UIWindow *)hostWindow {
    UIView *v = self;
    while (v) {
        if ([v isKindOfClass:[UIWindow class]]) return (UIWindow *)v;
        v = v.superview;
    }
    for (UIWindowScene *sc in [UIApplication sharedApplication].connectedScenes) {
        if (sc.activationState != UISceneActivationStateForegroundActive) continue;
        for (UIWindow *w in sc.windows) {
            if (w.isKeyWindow) return w;
        }
    }
    return nil;
}

- (nullable UIViewController *)hostViewController {
    UIResponder *r = self;
    while (r) {
        if ([r isKindOfClass:[UIViewController class]]) return (UIViewController *)r;
        r = r.nextResponder;
    }
    UIWindow *win = [self hostWindow];
    return win.rootViewController;
}

@end
