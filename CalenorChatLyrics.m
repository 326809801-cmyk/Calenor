// CalenorChatLyrics.m — 2D 聊天栏式歌词引擎（实现见头文件注释）
// 设计要点：
//   1. 三行错落：上句 12pt 半透明 偏左-18 / 当前句 18pt 粗体居中(+可选辉光) / 下句 12pt 半透明 偏右+18
//   2. 锚点：容器中心 = (屏宽/2 + lyr2_x, 屏高 × lyr2_y)，整体 CATransform3D 缩放 lyr2_scale
//   3. 事件驱动：CalenorPlaybackStoreDidChangeNotification 是唯一刷新源；换行才动一次 UIView 动画
//   4. 无任何定时器：播放中空闲帧 CPU 开销为 0，不与游戏渲染抢资源（这是本方案不卡的根本原因）
#import "CalenorChatLyrics.h"
#import "CalenorPerfLog.h" // r6v2：分段性能上报
#import "CalenorPlaybackStore.h"
#import "CalenorConfig.h"
#import "CalenorFontManager.h" // r6：歌词字体选择（2D 三行标签当前字体）
#import "CalenorTheme.h"
#import "CalenorOverlay.h"
#import "CalenorLayerHost.h" // r7：与 3D 歌词共用同层承载窗（合并 lyr 渲染层）
#import <QuartzCore/QuartzCore.h>
#import <math.h>

// 上下句最终不透明度（r46：改由 label.alpha 单独承担，不再与 textColor 的 alpha 双重相乘）。
static const CGFloat kCalenorChatSideAlpha = 0.45;
static const CGFloat kCalenorChatCurAlpha = 1.0;

// 配置值可能是旧版本/脏值（越界、NaN）：统一钳制，避免容器被算到屏外或缩成 0。
static CGFloat CalenorChatClampFinite(CGFloat value, CGFloat lo, CGFloat hi, CGFloat fallback) {
    if (!isfinite(value)) return fallback;
    return MIN(hi, MAX(lo, value));
}

@interface CalenorChatLyricsManager ()
// r7：不再自建全屏窗——视图挂在 CalenorLayerHost 的共享穿透窗上（与 3D 歌词同层合并）。
@property (nonatomic, strong, nullable) UIView *box;      // 三行容器（缩放锚点）
@property (nonatomic, strong, nullable) UILabel *prevLabel;
@property (nonatomic, strong, nullable) UILabel *curLabel;
@property (nonatomic, assign) UIEdgeInsets lastSa;
@property (nonatomic, assign) CGRect lastLayoutBounds; // [修复-LYR] 独立于系统 window.frame 的布局尺寸缓存
@property (nonatomic, strong, nullable) UILabel *nextLabel;
@property (nonatomic, assign) NSInteger lastLyricIndex;
@property (nonatomic, copy, nullable) NSString *lastPrev;  // 文本脏检查（同文本跳过，免 relayout）
@property (nonatomic, copy, nullable) NSString *lastCur;
@property (nonatomic, copy, nullable) NSString *lastNext;
@property (nonatomic, strong) NSCache *attrCache;
@property (nonatomic, assign) BOOL suppressedByMenu;
@property (nonatomic, assign) BOOL gamePriority;
// R46：动画代次。每次刷新/重建/拆窗递增；旧动画 completion 若代次不匹配直接丢弃，
// 避免 0.22s 淡出期间同文本推送/拆窗重建后旧 completion 把新状态覆盖回旧文本或 alpha=0。
@property (nonatomic, assign) NSUInteger transitionGeneration;
@end

@implementation CalenorChatLyricsManager

+ (instancetype)shared {
    static CalenorChatLyricsManager *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[CalenorChatLyricsManager alloc] init]; });
    return s;
}

- (BOOL)isEnabled { return _box != nil; }

// A7：2D 歌词彩色辉光已移除（取证只读访问器，恒 0）。
BOOL CalenorChatLyricsGlowEnabled(void) { return NO; }
// r7：视图当前所在窗口（共享承载窗）；未挂载时为 nil
- (UIWindow *)lyrWindow { return _box.window; }
- (void)attachToHost {
    if (!_box) return;
    [[CalenorLayerHost shared] attachView:_box];
    [self reloadAppearance];
}
- (void)detachFromHost {
    if (!_box) return;
    [[CalenorLayerHost shared] detachView:_box];
}
// 宿主窗是否真的可见：nil / hidden / 启动早期的无 scene 孤儿窗都视为未上屏。
// 注：仅当系统已有 UIWindowScene（scene 应用）时，无 scene 的窗口才算孤儿；旧式无 scene 窗口不误判。
- (BOOL)isAttachedToVisibleHost {
    UIWindow *host = _box.window;
    if (!host || host.hidden) return NO;
    if (@available(iOS 13.0, *)) {
        if (host.windowScene == nil && UIApplication.sharedApplication.connectedScenes.count > 0) return NO;
    }
    return YES;
}
// 幂等同步挂载态：面板抑制→摘除；未抑制但宿主丢失/隐藏/孤儿→重新挂载；否则原地重排。
// （旧实现在 _box 已存在但宿主窗丢失时只 reloadAppearance，永远不会重新上屏。）
- (void)syncHostAttachment {
    if (!_box) return;
    if (_suppressedByMenu) {
        if (_box.window != nil) [self detachFromHost];
        return;
    }
    if ([self isAttachedToVisibleHost]) [self reloadAppearance];
    else [self attachToHost];
}

#pragma mark - 生命周期

- (void)setEnabled:(BOOL)on {
    if (on == self.isEnabled) {
        if (on) [self syncHostAttachment]; // 幂等自愈（宿主窗被释放/隐藏/尚未绑定 scene 时重新上屏）
        return;
    }
    if (on) {
        // R30 项 04（R1）：原来 perfMode 会把 2D 直接标成 gamePriority 并早退，导致 2D 歌词整窗不建、
        // 完全不显示（3D 不受此门影响，所以症状是不对称的「只有 2D 没有」）。
        // 2D 无常驻渲染循环，性能模式下保留标签与当前行的开销可忽略，不再整窗早退。
        CalenorLog(@"[CalenorLyric2D] setEnabled on=%d perfMode=%d gamePriority=%d suppressedByMenu=%d",
              on, [CalenorConfig shared].perfMode, _gamePriority, _suppressedByMenu);
        [self buildWindow];
        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(onStore:)
                                                     name:CalenorPlaybackStoreDidChangeNotification object:nil];
        // r14：字号/字体变化也要立即重排（旧实现只订阅播放状态，选字体后画面纹丝不动）
        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(onLyricFontChanged:)
                                                     name:CalenorLyricFontDidChangeNotification object:nil];
        // R46：scene 激活/App 回前台/承载窗根视图布局变化时主动校正宿主绑定与布局
        // （旋转、分屏、scene 切换、承载窗晚绑后无需等下一次播放推送；暂停时旋转也能自愈）。
        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(onHostMayHaveChanged:)
                                                     name:UIApplicationDidBecomeActiveNotification object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(onHostDidLayout:)
                                                     name:CalenorLayerHostDidLayoutNotification object:nil];
        if (@available(iOS 13.0, *)) {
            [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(onHostMayHaveChanged:)
                                                         name:UISceneDidActivateNotification object:nil];
        }
        [self refreshLinesAnimated:NO];
        if (_suppressedByMenu) [self detachFromHost];
    } else {
        [self teardown];
    }
}

- (void)disableAll { [self teardown]; }

- (void)teardown {
    _transitionGeneration++; // 作废在途换行动画：旧 completion 不得再写新标签/覆盖 alpha
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [self detachFromHost]; // r7：从共享承载窗摘除；空载时承载窗自动 hidden
    [_prevLabel.layer removeAllAnimations]; // 消息 nil 安全；清掉在途隐式动画
    [_curLabel.layer removeAllAnimations];
    [_nextLabel.layer removeAllAnimations];
    _box = nil; _prevLabel = nil; _curLabel = nil; _nextLabel = nil;
    _lastLyricIndex = -2;
    _lastPrev = nil; _lastCur = nil; _lastNext = nil;
    _lastLayoutBounds = CGRectZero;
    _lastSa = UIEdgeInsetsZero;
    [_attrCache removeAllObjects];
    _suppressedByMenu = NO;
    // [审查修复] 拆卸时一并清掉游戏优先档标记；否则下次 setEnabled:YES 会绕过该档直接重新挂载。
    _gamePriority = NO;
}

- (void)buildWindow {
    _transitionGeneration++;
    // r7：复用共享承载窗，不再为 2D 歌词单独创建全屏 UIWindow。
    CGRect b = CalenorScreenBounds(nil);
    _lastLayoutBounds = b; // [修复-LYR] 记录本次实际用于 XYZ 换算的屏幕尺寸
    _box = [[UIView alloc] initWithFrame:b];
    _box.hidden = YES; // 由 refreshLinesAnimated 按是否有内容决定；避免首帧闪现旧内容
    _box.userInteractionEnabled = NO;
    _box.layer.actions = @{@"transform": [NSNull null], @"position": [NSNull null], @"bounds": [NSNull null]};

    // 三行错落：上句偏左小字 / 当前句居中大字全亮 / 下句偏右小字（上下句仅隐约可见）
    _prevLabel  = [self lineLabel:12.0 alpha:kCalenorChatSideAlpha weight:UIFontWeightRegular];
    _curLabel   = [self lineLabel:18.0 alpha:kCalenorChatCurAlpha weight:UIFontWeightSemibold];
    _nextLabel  = [self lineLabel:12.0 alpha:kCalenorChatSideAlpha weight:UIFontWeightRegular];
    _prevLabel.textAlignment  = NSTextAlignmentCenter;
    _curLabel.textAlignment   = NSTextAlignmentCenter;
    _nextLabel.textAlignment  = NSTextAlignmentCenter;
    [_box addSubview:_prevLabel];
    [_box addSubview:_curLabel];
    [_box addSubview:_nextLabel];
    _lastLyricIndex = -2;
    _lastPrev = nil; _lastCur = nil; _lastNext = nil;
    [_attrCache removeAllObjects];
    if (!_suppressedByMenu) [self attachToHost];
    else [self reloadAppearance];
}

- (UILabel *)lineLabel:(CGFloat)size alpha:(CGFloat)alpha weight:(UIFontWeight)weight {
    UILabel *l = [[UILabel alloc] init];
    // r6：优先当前选定歌词字体（未选/注册失败回退系统字体链）
    UIFont *pick = [[CalenorFontManager shared] fontForDisplay:[[CalenorFontManager shared] currentDisplayName] size:size];
    // 唯一字体入口 = CalenorFontManager；回退使用调用方要求的字重（旧实现误写成 UIFontWeightThin，
    // 导致「系统默认」时当前句失去 Semibold、上下句也偏离 Regular）。
    l.font = pick ?: [UIFont systemFontOfSize:size weight:weight];
    // 透明度统一由 label.alpha 承担（旧实现 textColor alpha × label.alpha 双重相乘，
    // 换行淡入后上下句实际只剩 0.45×0.32≈0.14，几乎看不见）。
    l.textColor = [UIColor colorWithWhite:1 alpha:1.0];
    l.alpha = alpha;
    l.backgroundColor = UIColor.clearColor;
    l.numberOfLines = 1;
    l.lineBreakMode = NSLineBreakByTruncatingTail;
    l.adjustsFontSizeToFitWidth = YES;
    l.minimumScaleFactor = 0.62; // R84：长句/大字号/高字体优先缩放到放下，不再直接截断
    l.clipsToBounds = NO;
    l.layer.actions = @{@"opacity": [NSNull null], @"transform": [NSNull null],
                        @"position": [NSNull null], @"bounds": [NSNull null]};
    // A7：不再使用任何颜色阴影/辉光（旧实现用主题 accent 紫做 shadow，在亮背景上呈紫色柔光）。
    // 可读性改由当前行中性深色描边承担（见 setCurText:），标签自身不挂 shadow。
    l.layer.shadowColor = nil;
    l.layer.shadowOffset = CGSizeZero;
    l.layer.shadowRadius = 0.0;
    l.layer.shadowOpacity = 0.0;
    return l;
}

#pragma mark - 布局与设置生效（X / Y / Z）

- (void)reloadAppearance {
    if (!_box) return;
    UIWindow *host = self.lyrWindow;
    CGRect b = CalenorScreenBounds(host);
    // 宿主/场景尚未就绪时不要写入 0 尺寸（旧实现把 _box.frame 钉在 0×0，直到下一次通知才可能恢复）。
    if (!isfinite(b.size.width) || !isfinite(b.size.height) || b.size.width < 2.0 || b.size.height < 2.0) return;
    _lastLayoutBounds = b; // [修复-LYR] 记录本次实际用于 XYZ 换算的屏幕尺寸
    UIEdgeInsets sa = UIEdgeInsetsZero;
    if (@available(iOS 11.0, *)) sa = host.safeAreaInsets;
    if (!isfinite(sa.top) || !isfinite(sa.bottom) || !isfinite(sa.left) || !isfinite(sa.right)) sa = UIEdgeInsetsZero;
    _lastSa = sa; // [修复-LYR] 同步实际布局安全区

    CalenorConfig *cfg = [CalenorConfig shared];
    // 滑块范围与设置预览一致；对旧配置/脏值做 finite + 区间钳制（否则 x 越界/scale<=0 会让整盒不可见）。
    CGFloat xOff  = CalenorChatClampFinite([cfg floatForKey:@"lyr2_x" default:0.0], -0.5, 0.5, 0.0);   // X 轴（屏宽比例）
    CGFloat vpos  = CalenorChatClampFinite([cfg floatForKey:@"lyr2_y" default:0.62], 0.0, 1.0, 0.62);  // Y 轴（屏高比例 0=顶）
    CGFloat scale = CalenorChatClampFinite([cfg floatForKey:@"lyr2_scale" default:1.0], 0.5, 3.2, 1.0); // R84：2D 极限大小放宽到 3.2× // Z 轴（大小）

    CGFloat bw = MAX(1.0, MIN(b.size.width * 0.72, 720.0));
    CGFloat bh = 116.0;
    // 锚点：X 轴按屏宽比例平移；Y 轴 = 屏高 × 比例（0=屏幕顶）
    CGFloat cx = b.size.width / 2.0 + xOff * b.size.width;
    CGFloat loY = sa.top + bh / 2.0 + 8.0;
    CGFloat hiY = b.size.height - sa.bottom - bh / 2.0 - 8.0;
    CGFloat cy = loY <= hiY
        ? CalenorChatClampFinite(b.size.height * vpos, loY, hiY, (loY + hiY) / 2.0)
        : b.size.height / 2.0;

    // [R46 修复] 用 bounds + center 定位，不再写 _box.frame：
    // UIView.frame 在 layer.transform 非 identity 时语义未定义，旧实现每次拖位置/大小滑杆或旋转重排时
    // 会在已缩放容器上写 frame，导致容器中心/尺寸算歪甚至落到屏外（2D 调节异常/消失的主因之一）。
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _box.bounds = CGRectMake(0, 0, bw, bh);
    _box.center = CGPointMake(cx, cy);
    _box.layer.transform = CATransform3DMakeScale(scale, scale, 1.0);

    // 行内布局（错落：±18pt 横向偏移 + 大小差）
    CGFloat lx = 18.0, lw = MAX(0.0, bw - 36.0);
    _prevLabel.frame  = CGRectMake(lx - 18.0, 6.0,  lw + 18.0, 18.0);
    _curLabel.frame   = CGRectMake(0,          34.0, bw,        30.0);
    _nextLabel.frame  = CGRectMake(lx,         72.0,  lw + 18.0, 18.0);
    [CATransaction commit];

    // A7：2D 歌词不再挂主题色阴影/辉光（旧 accent 紫柔光）；可读性由当前行中性深色描边承担（见 setCurText:）。
    _curLabel.layer.shadowOpacity = 0.0;
    _curLabel.layer.shadowColor = nil;
    _curLabel.layer.shadowRadius = 0.0;
    _curLabel.layer.shadowPath = nil;
    CalenorPerfRecordShadow("lyr2");

    [self refreshLinesAnimated:NO];
}

#pragma mark - 刷新（唯一驱动源：状态通知；换行才动画）

- (void)onStore:(__unused NSNotification *)n {
    [self relayoutIfMetricsChanged]; // v1.9.12c：进游戏/大退后度量才就绪 → 位置自愈
    // 兜底：盒体已建但承载窗丢失/隐藏/尚未绑定 scene（孤儿窗），且未被面板抑制时，重新挂回共享承载层。
    if (_box && !_suppressedByMenu && ![self isAttachedToVisibleHost]) [self attachToHost];
    [self refreshLinesAnimated:YES];
}

// v1.9.12c 位置自愈：建窗时（启动 1.1s 恢复）scene/屏向/安全区常未就绪，frame 被锁死在旧值；
// 每次状态推送做廉价比对（窗口 bounds + 安全区），变化才 reloadAppearance，一次纠正后不再动。
- (void)relayoutIfMetricsChanged {
    if (!_box) return;
    UIWindow *host = self.lyrWindow;
    CGRect nb = CalenorScreenBounds(host);
    if (!isfinite(nb.size.width) || !isfinite(nb.size.height) || nb.size.width < 2.0 || nb.size.height < 2.0) return;
    UIEdgeInsets sa = UIEdgeInsetsZero;
    if (@available(iOS 11.0, *)) sa = host.safeAreaInsets;
    if (UIEdgeInsetsEqualToEdgeInsets(sa, _lastSa) && CGRectEqualToRect(_lastLayoutBounds, nb)) return;
    [self reloadAppearance];
}

// 把三个标签收敛到最终可见态（清除在途动画，alpha/transform 归位）。
// 任何静态刷新/字体刷新/拆窗重建都调用它，保证不会因为动画被中断而停留在 alpha=0。
- (void)resetLabelPresentation {
    [_prevLabel.layer removeAllAnimations];
    [_curLabel.layer removeAllAnimations];
    [_nextLabel.layer removeAllAnimations];
    _prevLabel.alpha = kCalenorChatSideAlpha;
    _nextLabel.alpha = kCalenorChatSideAlpha;
    _curLabel.alpha = kCalenorChatCurAlpha;
    _curLabel.transform = CGAffineTransformIdentity;
}

- (void)applyLabelsPrev:(NSString *)prev cur:(NSString *)cur next:(NSString *)next {
    [self resetLabelPresentation];
    _prevLabel.text = prev ?: @"";
    _nextLabel.text = next ?: @"";
    [self setCurText:cur ?: @""];
}

- (void)refreshLinesAnimated:(BOOL)animated {
    if (!_box) return;
    CalenorPlaybackStore *s = [CalenorPlaybackStore shared];
    // R30 项 04 取证埋点：一次性区分「窗没建 / 窗没上屏 / 数据没推」三道门。
    // 只在进入时打一行，不进热路径循环；真机回传这行即可定位。
    // [审查修复] 该刷新由播放状态推送驱动（最高约 1Hz），原无条件 NSLog 每拍拼串+系统调用；
    // 改走自门控 CalenorLog，未开日志时早退零开销。
    if (CalenorLogEnabled())
        CalenorLog(@"[CalenorLyric2D] refresh box=%d boxHidden=%d win=%d winHidden=%d state=%ld idx=%ld lines=%lu titleLen=%lu",
              _box != nil, _box.hidden, _box.window != nil, _box.window.hidden,
              (long)s.state, (long)s.lyricIndex, (unsigned long)s.lyricLines.count, (unsigned long)s.title.length);
    NSString *prev = @"", *cur = @"", *next = @"";
    BOOL hasContent = NO;

    if (s.state != CalenorPlaybackStateIdle && s.lyricIndex >= 0 &&
        (NSUInteger)s.lyricIndex < s.lyricLines.count) {
        hasContent = YES;
        NSInteger i = s.lyricIndex;
        prev = (i > 0 && [s.lyricLines[i - 1][@"s"] isKindOfClass:[NSString class]]) ? s.lyricLines[i - 1][@"s"] : @"";
        cur  = ([s.lyricLines[i][@"s"] isKindOfClass:[NSString class]]) ? s.lyricLines[i][@"s"] : @"";
        next = (i + 1 < (NSInteger)s.lyricLines.count && [s.lyricLines[i + 1][@"s"] isKindOfClass:[NSString class]])
               ? s.lyricLines[i + 1][@"s"] : @"";
    } else if (s.state != CalenorPlaybackStateIdle && s.title.length) {
        hasContent = YES; // 有播放无歌词：曲名占位
        cur = s.title;
    }

    _box.hidden = !hasContent;
    if (!hasContent) {
        _transitionGeneration++; // 作废在途换行动画
        _lastLyricIndex = -2;
        _lastPrev = _lastCur = _lastNext = nil;
        [self resetLabelPresentation];
        return;
    }

    BOOL sameText = [_lastPrev isEqualToString:prev] && [_lastCur isEqualToString:cur] && [_lastNext isEqualToString:next];
    BOOL hadContent = (_lastPrev != nil || _lastCur != nil || _lastNext != nil);
    // [R46 修复] 仅真正换行（且此前已有内容）才做淡出淡入；同文本/同 index/从隐藏态恢复/设置变化一律走静态刷新。
    // 旧实现在 0.22s 淡出期间先改 _last*，后续同文本推送走 static 分支提前 return，completion 被拆窗/重建
    // 丢弃或旧 completion 覆盖新状态时，curLabel.alpha 会停在 0（2D 偶发不显示的主因）。
    BOOL shouldAnimate = animated && hadContent && [self isAttachedToVisibleHost] &&
                         s.lyricIndex != _lastLyricIndex && !sameText;
    if (!shouldAnimate) {
        _transitionGeneration++; // 作废旧动画；静态路径立即写入最终文本与最终 alpha/transform（自愈）
        _lastLyricIndex = s.lyricIndex;
        _lastPrev = [prev copy]; _lastCur = [cur copy]; _lastNext = [next copy];
        [self applyLabelsPrev:prev cur:cur next:next];
        return;
    }
    _lastLyricIndex = s.lyricIndex;
    _lastPrev = [prev copy]; _lastCur = [cur copy]; _lastNext = [next copy];
    NSUInteger gen = ++_transitionGeneration;
    __weak CalenorChatLyricsManager *weakSelf = self;

    // 换行动效：上下句淡切（回到隐约可见），当前句自下 6pt 浮入（一次 UIView 动画，之后完全静止）。
    // 代次 gen 保证：期间任何刷新/重建/拆窗都会使本动画 completion 失效，不会覆盖新状态；
    // 即使系统吞掉 completion，最迟下一次 1Hz 状态推送的静态刷新也会把 alpha/transform 归位。
    [UIView animateWithDuration:0.22 delay:0
                        options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                     animations:^{
        CalenorChatLyricsManager *strong = weakSelf;
        if (!strong) return;
        strong.prevLabel.alpha = 0.0;
        strong.nextLabel.alpha = 0.0;
        strong.curLabel.alpha = 0.0;
        strong.curLabel.transform = CGAffineTransformMakeTranslation(0, 6);
    } completion:^(__unused BOOL finished) {
        CalenorChatLyricsManager *strong = weakSelf;
        if (!strong || !strong.box || strong.transitionGeneration != gen) return;
        strong.prevLabel.text = prev;
        strong.nextLabel.text = next;
        [strong setCurText:cur];
        [UIView animateWithDuration:0.30 delay:0
                            options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                         animations:^{
            if (!strong.box || strong.transitionGeneration != gen) return;
            strong.prevLabel.alpha = kCalenorChatSideAlpha;
            strong.nextLabel.alpha = kCalenorChatSideAlpha;
            strong.curLabel.alpha = kCalenorChatCurAlpha;
            strong.curLabel.transform = CGAffineTransformIdentity;
        } completion:^(__unused BOOL done) {
            CalenorChatLyricsManager *settled = weakSelf;
            if (!settled || !settled.box || settled.transitionGeneration != gen) return;
            // 即便动画被系统提前截断，也强制落到最终可见态。
            settled.prevLabel.alpha = kCalenorChatSideAlpha;
            settled.nextLabel.alpha = kCalenorChatSideAlpha;
            settled.curLabel.alpha = kCalenorChatCurAlpha;
            settled.curLabel.transform = CGAffineTransformIdentity;
        }];
    }];
}

// R46：scene 激活 / App 回前台 / 旋转后宿主窗/布局可能变化；主动同步挂载并重排（成本仅一次缓存命中的文本刷新）。
- (void)onHostMayHaveChanged:(__unused NSNotification *)n {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self onHostMayHaveChanged:nil]; });
        return;
    }
    if (!_box || _suppressedByMenu) return;
    [self syncHostAttachment];
}

// 承载窗根视图布局完成（旋转/分屏/尺寸变化）：仅当 bounds/安全区真的变化才重排，避免无谓刷新。
- (void)onHostDidLayout:(__unused NSNotification *)n {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self onHostDidLayout:nil]; });
        return;
    }
    if (!_box || _suppressedByMenu) return;
    if (![self isAttachedToVisibleHost]) { [self attachToHost]; return; }
    [self relayoutIfMetricsChanged];
}

// r14：字体选择变化 → 三个标签按当前字号重新取字体，当前行富文本重建
- (void)onLyricFontChanged:(__unused NSNotification *)n {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self onLyricFontChanged:nil]; });
        return;
    }
    if (!_box) return;
    [_attrCache removeAllObjects];
    [self applyLyricFont];
}

- (void)applyLyricFont {
    if (!_box) return;
    CalenorFontManager *fonts = [CalenorFontManager shared];
    NSString *display = fonts.currentDisplayName;
    UIFont *prev = [fonts fontForDisplay:display size:12.0];
    UIFont *cur  = [fonts fontForDisplay:display size:18.0];
    UIFont *next = [fonts fontForDisplay:display size:12.0];
    _prevLabel.font = prev ?: [UIFont systemFontOfSize:12 weight:UIFontWeightRegular];
    _curLabel.font  = cur  ?: [UIFont systemFontOfSize:18 weight:UIFontWeightSemibold];
    _nextLabel.font = next ?: [UIFont systemFontOfSize:12 weight:UIFontWeightRegular];
    // 当前行是富文本：不能先按旧文本 setCurText 再等重排（换行动画中读 attributedText 会拿到旧句）。
    // 直接 reloadAppearance → 静态刷新 → 用当前 store 文本 + 新字体重建 attributedText 并校正 alpha/transform。
    [self reloadAppearance];
}

- (void)setCurText:(NSString *)t {
    CFTimeInterval t0 = CACurrentMediaTime(); // r6v2：换行重排耗时（>1ms 记入性能日志）
    CalenorPerfScopeEnter(CalenorPerfModuleLyrics, "lyr2.setCurText");
    // 当前行白色文字；A7 用中性深色内描边替代旧紫色阴影承担亮背景可读性（不用任何彩色辉光）。
    // "当前行柔光"(lyr2_glow) 只调节中性描边强度，与设置预览 CalenorWLTextView 的公式保持一致。
    CalenorFontManager *fonts = [CalenorFontManager shared];
    NSString *display = fonts.currentDisplayName;
    UIFont *cur = [fonts fontForDisplay:display size:18.0];
    if (!cur) cur = [UIFont systemFontOfSize:18 weight:UIFontWeightSemibold];
    BOOL glow = [[CalenorConfig shared] boolForKey:@"lyr2_glow" default:YES];
    NSString *txt = t ?: @"";
    // 缓存 key 必须包含字体显示名 + 柔光态：只按文本做 key 时，字体切换若漏清缓存会永远返回旧 NSFont 的富文本。
    NSString *cacheKey = [NSString stringWithFormat:@"%@\n%d\n%@", display, glow ? 1 : 0, txt];
    if (!_attrCache) { _attrCache = [[NSCache alloc] init]; _attrCache.countLimit = 32; }
    NSAttributedString *cached = [_attrCache objectForKey:cacheKey];
    if (cached) {
        CalenorPerfRecordCacheEvent(YES, "lyr2.attributed");
    } else {
        CalenorPerfRecordCacheEvent(NO, "lyr2.attributed");
        // NSStrokeWidthAttributeName 是字号百分比：沿用设置预览（CalenorWLTextView 在 30pt 下）
        // 相对描边口径 4.5% / 3.5%，即数值 1.35 / 1.05；旧实现写死 -0.6（0.6%）几乎不可见且与预览不一致。
        // R84：修正 2D 描边参数——NSStrokeWidth 是字号百分比，原 1.35/1.05 只有 1.35%/1.05%，比预览(4.5%/3.5%)细 3.3 倍，
        // 导致 2D 发光几乎不可见；现在与 3D 预览口径统一。
        CGFloat strokeWidth = glow ? 4.5 : 3.5;
        CGFloat strokeAlpha = glow ? 0.85 : 0.75;
        cached = [[NSMutableAttributedString alloc] initWithString:txt
            attributes:@{ NSFontAttributeName: cur,
                          NSForegroundColorAttributeName: [UIColor colorWithWhite:1 alpha:1.0],
                          NSStrokeColorAttributeName: [UIColor colorWithWhite:0 alpha:strokeAlpha],
                          NSStrokeWidthAttributeName: @(-strokeWidth) }];
        [_attrCache setObject:cached forKey:cacheKey];
    }
    _curLabel.attributedText = cached;
    CalenorPerfScopeExit(CalenorPerfModuleLyrics, "lyr2.setCurText");
    [CalenorPerfLog markSlow:"ChatLyrics.setCurText" from:t0];
}

#pragma mark - 面板抑制 / 游戏优先

- (void)setSuppressedByMenu:(BOOL)suppressed {
    _suppressedByMenu = suppressed;
    if (!self.isEnabled) return;
    // 仅面板开关抑制挂载；性能档不再参与 detach（与 setGamePriority 同一口径）。
    // 重复调用也做幂等自愈：解除抑制时若宿主丢失/隐藏/未绑 scene，必须重新 attach 而不是直接 return。
    if (suppressed) {
        if (_box.window != nil) [self detachFromHost];
    } else if ([self isAttachedToVisibleHost]) {
        [self reloadAppearance];
    } else {
        [self attachToHost];
    }
}

- (void)setGamePriority:(BOOL)on {
    _gamePriority = on;
    // R30 决策：2D 是事件驱动、无常驻渲染循环，性能档不再摘窗/Detach。
    // [R32 修复] 旧实现 on=YES 即 detach，且 off=NO 时依赖已废弃的旧键 lyr2_on 重建；
    // 该键在恢复流程里已清除，导致性能档碰过一次后 2D 再也回不来（不显示根因之一）。
    if (!self.isEnabled) return;
    [self syncHostAttachment];
}

- (void)dealloc { [self teardown]; }

@end
