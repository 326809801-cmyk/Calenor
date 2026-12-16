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

#pragma mark - 生命周期

- (void)setEnabled:(BOOL)on {
    if (on == self.isEnabled) { if (on) [self reloadAppearance]; return; }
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
        [self refreshLinesAnimated:NO];
        if (_suppressedByMenu) [self detachFromHost];
    } else {
        [self teardown];
    }
}

- (void)disableAll { [self teardown]; }

- (void)teardown {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [self detachFromHost]; // r7：从共享承载窗摘除；空载时承载窗自动 hidden
    _box = nil; _prevLabel = nil; _curLabel = nil; _nextLabel = nil;
    _lastLyricIndex = -2;
    _lastPrev = nil; _lastCur = nil; _lastNext = nil;
    [_attrCache removeAllObjects];
    _suppressedByMenu = NO;
    // [审查修复] 拆卸时一并清掉游戏优先档标记；否则下次 setEnabled:YES 会绕过该档直接重新挂载。
    _gamePriority = NO;
}

- (void)buildWindow {
    // r7：复用共享承载窗，不再为 2D 歌词单独创建全屏 UIWindow。
    CGRect b = CalenorScreenBounds(nil);
    _lastLayoutBounds = b; // [修复-LYR] 记录本次实际用于 XYZ 换算的屏幕尺寸
    _box = [[UIView alloc] initWithFrame:b];
    _box.userInteractionEnabled = NO;
    _box.layer.actions = @{@"transform": [NSNull null], @"position": [NSNull null], @"bounds": [NSNull null]};

    // 三行错落：上句偏左小字 / 当前句居中大字全亮 / 下句偏右小字（上下句仅隐约可见）
    _prevLabel  = [self lineLabel:12.0 alpha:0.45 weight:UIFontWeightRegular];
    _curLabel   = [self lineLabel:18.0 alpha:1.00 weight:UIFontWeightSemibold];
    _nextLabel  = [self lineLabel:12.0 alpha:0.32 weight:UIFontWeightRegular];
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
    // 唯一字体入口 = CalenorFontManager；回退只走系统字重，不再写死可能不存在的 PostScript 名。
    l.font = pick ?: [UIFont systemFontOfSize:size weight:UIFontWeightThin];
    l.textColor = [UIColor colorWithWhite:1 alpha:alpha];
    l.backgroundColor = UIColor.clearColor;
    l.numberOfLines = 1;
    l.lineBreakMode = NSLineBreakByTruncatingTail;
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
    CGRect b = CalenorScreenBounds(nil);
    _lastLayoutBounds = b; // [修复-LYR] 记录本次实际用于 XYZ 换算的屏幕尺寸
    UIEdgeInsets sa = UIEdgeInsetsZero;
    if (@available(iOS 11.0, *)) sa = self.lyrWindow.safeAreaInsets;
    _lastSa = sa; // [修复-LYR] 同步实际布局安全区

    CGFloat xOff  = [[CalenorConfig shared] floatForKey:@"lyr2_x" default:0.0];     // X 轴（屏宽比例 -0.5~0.5）
    CGFloat vpos  = [[CalenorConfig shared] floatForKey:@"lyr2_y" default:0.62];    // Y 轴（屏高比例 0=顶）
    CGFloat scale = [[CalenorConfig shared] floatForKey:@"lyr2_scale" default:1.0];  // Z 轴（大小）

    CGFloat bw = MIN(b.size.width * 0.72, 720.0);
    CGFloat bh = 116.0;
    // 锚点：X 轴按屏宽比例平移；Y 轴 = 屏高 × 比例（0=屏幕顶）
    CGFloat cx = b.size.width / 2.0 + xOff * b.size.width;
    CGFloat cy = MAX(sa.top + bh / 2.0 + 8.0, MIN(b.size.height - sa.bottom - bh / 2.0 - 8.0,
                                                   b.size.height * vpos));
    _box.frame = CGRectMake(cx - bw / 2.0, cy - bh / 2.0, bw, bh);
    _box.layer.transform = CATransform3DMakeScale(scale, scale, 1.0);

    // 行内布局（错落：±18pt 横向偏移 + 大小差）
    CGFloat lx = 18.0, lw = bw - 36.0;
    _prevLabel.frame  = CGRectMake(lx - 18.0, 6.0,  lw + 18.0, 18.0);
    _curLabel.frame   = CGRectMake(0,          34.0, bw,        30.0);
    _nextLabel.frame  = CGRectMake(lx,         72.0,  lw + 18.0, 18.0);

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
    // 兜底：盒体已建但承载窗意外丢失（场景切换/承载窗释放）且未被面板抑制时，重新挂回共享承载层。
    if (_box && _box.window == nil && !_suppressedByMenu) [self attachToHost];
    [self refreshLinesAnimated:YES];
}

// v1.9.12c 位置自愈：建窗时（启动 1.1s 恢复）scene/屏向/安全区常未就绪，frame 被锁死在旧值；
// 每次状态推送做廉价比对（窗口 frame + 安全区），变化才 reloadAppearance，一次纠正后不再动。
- (void)relayoutIfMetricsChanged {
    if (!_box) return;
    CGRect nb = CalenorScreenBounds(nil);
    UIEdgeInsets sa = UIEdgeInsetsZero;
    if (@available(iOS 11.0, *)) sa = self.lyrWindow.safeAreaInsets;
    if (CGRectEqualToRect(_lastLayoutBounds, nb) && UIEdgeInsetsEqualToEdgeInsets(sa, _lastSa)) return;
    _lastLayoutBounds = nb;
    _lastSa = sa;
    [self reloadAppearance];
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
    if (!hasContent) { _lastLyricIndex = -2; _lastPrev = _lastCur = _lastNext = nil; return; }

    BOOL sameText = [_lastPrev isEqualToString:prev] && [_lastCur isEqualToString:cur] && [_lastNext isEqualToString:next];
    if (!animated || s.lyricIndex == _lastLyricIndex || sameText) {
        // 静态刷新（设置变化/初次/同文本高频通知）：只写变化的文本，零动画
        if (![_lastPrev isEqualToString:prev]) { _prevLabel.text = prev; _lastPrev = [prev copy]; }
        if (![_lastNext isEqualToString:next]) { _nextLabel.text = next; _lastNext = [next copy]; }
        if (![_lastCur isEqualToString:cur])   { [self setCurText:cur]; _lastCur = [cur copy]; }
        _lastLyricIndex = s.lyricIndex;
        return;
    }
    _lastLyricIndex = s.lyricIndex;
    _lastPrev = [prev copy]; _lastCur = [cur copy]; _lastNext = [next copy];

    // 换行动效：上下句淡切（回到隐约可见），当前句自下 6pt 浮入（一次 UIView 动画，之后完全静止）
    CGFloat faint = 0.45; // v1.9.12c：上下句略提亮（0.32→0.45）
    [UIView animateWithDuration:0.22 animations:^{
        self.prevLabel.alpha = 0.0;
        self.nextLabel.alpha = 0.0;
    } completion:^(__unused BOOL f1) {
        self.prevLabel.text = prev;
        self.nextLabel.text = next;
        [UIView animateWithDuration:0.28 animations:^{
            self.prevLabel.alpha = faint;
            self.nextLabel.alpha = faint;
        }];
    }];
    [UIView animateWithDuration:0.22 animations:^{
        self.curLabel.alpha = 0.0;
        self.curLabel.transform = CGAffineTransformMakeTranslation(0, 6);
    } completion:^(__unused BOOL f2) {
        [self setCurText:cur];
        [UIView animateWithDuration:0.32 animations:^{
            self.curLabel.alpha = 1.0;
            self.curLabel.transform = CGAffineTransformIdentity;
        }];
    }];
}

// r14：字体选择变化 → 三个标签按当前字号重新取字体，当前行富文本重建
- (void)onLyricFontChanged:(__unused NSNotification *)n {
    if (!_box) return;
    [_attrCache removeAllObjects];
    [self applyLyricFont];
}

- (void)applyLyricFont {
    UIFont *prev = [[CalenorFontManager shared] fontForDisplay:[[CalenorFontManager shared] currentDisplayName] size:12.0];
    UIFont *cur  = [[CalenorFontManager shared] fontForDisplay:[[CalenorFontManager shared] currentDisplayName] size:18.0];
    UIFont *next = [[CalenorFontManager shared] fontForDisplay:[[CalenorFontManager shared] currentDisplayName] size:12.0];
    _prevLabel.font = prev ?: [UIFont systemFontOfSize:12 weight:UIFontWeightRegular];
    _curLabel.font  = cur  ?: [UIFont systemFontOfSize:18 weight:UIFontWeightSemibold];
    _nextLabel.font = next ?: [UIFont systemFontOfSize:12 weight:UIFontWeightRegular];
    // 当前行是富文本，必须按新字体重建（否则 attributedText 里的旧 NSFont 会覆盖 label.font）
    NSString *t = _curLabel.attributedText.string ?: _curLabel.text ?: @"";
    if (t.length) [self setCurText:t];
    [self reloadAppearance]; // 重新按新字形算三行位置/宽度
}

- (void)setCurText:(NSString *)t {
    CFTimeInterval t0 = CACurrentMediaTime(); // r6v2：换行重排耗时（>1ms 记入性能日志）
    CalenorPerfScopeEnter(CalenorPerfModuleLyrics, "lyr2.setCurText");
    // 当前行白色文字；A7 用中性深色内描边替代旧紫色阴影承担亮背景可读性（不用任何彩色辉光）。
    UIFont *cur = [[CalenorFontManager shared] fontForDisplay:[[CalenorFontManager shared] currentDisplayName] size:18.0];
    if (!cur) cur = [UIFont systemFontOfSize:18 weight:UIFontWeightSemibold];
    NSString *cacheKey = t ?: @"";
    if (!_attrCache) { _attrCache = [[NSCache alloc] init]; _attrCache.countLimit = 32; }
    NSAttributedString *cached = [_attrCache objectForKey:cacheKey];
    if (cached) {
        CalenorPerfRecordCacheEvent(YES, "lyr2.attributed");
    } else {
        CalenorPerfRecordCacheEvent(NO, "lyr2.attributed");
        cached = [[NSMutableAttributedString alloc] initWithString:cacheKey
            attributes:@{ NSFontAttributeName: cur,
                          NSForegroundColorAttributeName: [UIColor colorWithWhite:1 alpha:1.0],
                          NSStrokeColorAttributeName: [UIColor colorWithWhite:0 alpha:0.55],
                          NSStrokeWidthAttributeName: @(-0.6) }];
        [_attrCache setObject:cached forKey:cacheKey];
    }
    _curLabel.attributedText = cached;
    CalenorPerfScopeExit(CalenorPerfModuleLyrics, "lyr2.setCurText");
    [CalenorPerfLog markSlow:"ChatLyrics.setCurText" from:t0];
}

#pragma mark - 面板抑制 / 游戏优先

- (void)setSuppressedByMenu:(BOOL)suppressed {
    if (_suppressedByMenu == suppressed) return;
    _suppressedByMenu = suppressed;
    if (!self.isEnabled) return;
    // 仅面板开关抑制挂载；性能档不再参与 detach（与 setGamePriority 同一口径）。
    if (suppressed) [self detachFromHost];
    else [self attachToHost];
}

- (void)setGamePriority:(BOOL)on {
    _gamePriority = on;
    // R30 决策：2D 是事件驱动、无常驻渲染循环，性能档不再摘窗/Detach。
    // [R32 修复] 旧实现 on=YES 即 detach，且 off=NO 时依赖已废弃的旧键 lyr2_on 重建；
    // 该键在恢复流程里已清除，导致性能档碰过一次后 2D 再也回不来（不显示根因之一）。
    if (!self.isEnabled) return;
    if (_suppressedByMenu) [self detachFromHost];
    else [self attachToHost];
}

- (void)dealloc { [self teardown]; }

@end
