// CalenorAutoClicker.m — v1.9.5 腱鞘炎健康辅助连点器实现
// 架构（[修复-AC] 拖动稳定性与多指穿透）：
//   CalenorClickerWindow（仅按钮存在时创建；不 makeKey；按钮外 hitTest=nil）
//     └ CalenorClickerCanvas
//         └ CalenorClickerButtonView ×N（≤10：常态长按触发 / 编辑态拖动+双指缩放）
//   CalenorClickerEditBarWindow（编辑态小窗：不透明度滑杆 + 完成；仅编辑期间显示）
// 不向游戏 UIWindow 插入画布，不修改游戏视图层级；关闭即拆窗、无常驻轮询。
// 红线：画布不拦截按钮外真实触摸；不 makeKey；热路径不写逐点击日志。
#import "CalenorAutoClicker.h"
#import "CalenorPerfLog.h" // r6v2：分段性能上报
#import "CalenorInputInjector.h" // [修复-AC] 统一的真实 HID 注入边界
#import "CalenorMod.h"
#import "CalenorOverlay.h"
#import "CalenorConfig.h"
#import "CalenorTheme.h"
#import "CalenorMenuPanel.h"
#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>

#define kCalenorClickerWindowLevel ((UIWindowLevel)(UIWindowLevelStatusBar + 84.0)) // 仅按钮存在时创建的穿透窗
#define kCalenorClickerBarLevel    ((UIWindowLevel)(UIWindowLevelStatusBar + 90.0)) // 编辑条在按钮之上
#define kCalenorClickerMaxButtons  10
#define kCalenorClickerMinSize     44.0
#define kCalenorClickerMaxSize     220.0
static volatile BOOL sCalenorHidPass = NO; // 合成触摸投递期间，画布 hitTest 放行
static volatile uint64_t sCalenorGateGen = 0; // [修复-r3] 穿透门代次：每次合成点击提交前 +1，用于守卫延迟关闭
// [修复-r4] 会话期间：除活动按钮外，画布不再截获任何新触摸——
// 另一手指滑视野时，起点落在任何非活动按钮上也直达游戏窗口；活动按钮仍放行以便恢复跟踪/停止。
static volatile BOOL sCalenorSessionActive = NO;
// r7：穿透门改为“时间戳关闭”。旧实现每次合成点击都 dispatch_after(8ms) 一个主队列块，
// 28 CPS 时每秒 24~28 个块挤在主线程运行循环里，与触摸事件、渲染提交抢同一个队列；
// 现在由帧回调按时间戳统一关门（帧源与发拍同源，不再额外排队）。
static CFTimeInterval sCalenorGateCloseAt = 0.0;
static uint64_t sCalenorGateGenAtClose = 0;
// R20 P0 第六轮：自检计数（只统计，不改任何触发/注入逻辑）。
static NSUInteger sACButtonTouchReceived = 0;          // 按钮视图收到的真实 began 数
static NSMutableArray<NSNumber *> *sACCommitTimes = nil; // 最近 1 秒内注入提交时刻（媒体时间）
// R20 第八轮：逐链路断点取证。state: 0=空闲 1=按住会话中 2=跟踪丢失；
// failReason: 0=正常 1=总开关关 2=无游戏窗/画布隐藏/被抑制 3=HID 提交失败 4=无活动按钮/定时器未跑 5=配置无按钮。
static NSInteger sACState = 0;
static NSInteger sACFailReason = 0;
// R20 第九轮：逐环运行时计数（只统计，不改触发/注入节奏）。
static NSUInteger sACFrameCallbacks = 0;   // 本会话 link 帧回调次数
static NSUInteger sACBlockedByDown = 0;     // 网格已到期但上一击合成按下尚未抬起而被跳过的帧数
static NSUInteger sACRealCancelled = 0;     // 登记真实手指被系统取消/手势取消次数
static NSUInteger sACSyntheticLifts = 0;     // 合成抬起实际提交次数
static NSUInteger sACMissedGrid = 0;        // 帧回调时网格已逾期但本帧未发拍的次数（迟到追赶外）

#define kCalenorClickerMinAlpha    0.012 // hitTest 门槛 0.01 之上：视觉上完全隐形但保留触发

static NSString *const kCalenorACButtonsKey = @"ac_buttons"; // NSArray<NSDictionary>

// 同 dylib 内 Calenor.m 的符号，补声明即可链接
extern UIWindow *mainAppWindow(void);
@interface CalenorToastView : UIView
+ (void)showToast:(NSString *)message isError:(BOOL)isError;
@end

// [r6] 快速点按穿透：按钮视图在管理器实现之前需要调用，前置声明。
@class CalenorClickerButtonView;
@interface CalenorAutoClicker (TapThrough)
- (void)synthesizeTapAtButton:(CalenorClickerButtonView *)b;
@end

// v1.9.19-r4 售卖版清理：连点器诊断与逐步落盘日志整体移除，
// 沙盒不再产生任何连点器痕迹文件。CalenorACTrace 保留为空宏，调用点无需逐个改写。
#define CalenorACTrace(...) do { } while (0)

#pragma mark - 真实触摸重放（v1.9.10：KVC 软字段，全部 @try 守卫；旧 HID ivar 扫描为闪退根因，已整段删除）

#pragma mark - 按钮视图

@interface CalenorClickerButtonView : UIView <UIGestureRecognizerDelegate>
@property (nonatomic, assign) NSInteger idx;        // 1 起的序号（展示与编辑对位）
@property (nonatomic, assign) CGFloat nx, ny;       // 中心点归一化坐标（0~1，跨分辨率/旋转可恢复）
@property (nonatomic, assign) CGFloat sizePt;       // 正方形边长（pt）
@property (nonatomic, assign) CGFloat displayAlpha; // 用户设定透明度 0~1（0=隐形仍可触发）
- (void)applySizeWithin:(CGSize)boundsSize;
@property (nonatomic, assign) NSInteger cps;        // 2~28
@property (nonatomic, assign) CGFloat jitter;       // 0~0.15（0=机械均匀）
@property (nonatomic, assign) BOOL editing;
@property (nonatomic, assign) BOOL pressing;
@property (nonatomic, assign) CGFloat pinchStartSize;
@property (nonatomic, strong) UIImageView *icon;
@property (nonatomic, strong) UILongPressGestureRecognizer *hold;
// [修复-AC] 长按只保留 UIKit 手势状态；不再捕获/改写真实 UITouch 与 UIEvent。
@property (nonatomic, strong) UITapGestureRecognizer *tap; // [r6] 快速点按穿透手势
@property (nonatomic, strong) UIPanGestureRecognizer *pan;
@property (nonatomic, strong) UIPinchGestureRecognizer *pinch;
@property (nonatomic, copy, nullable) void (^onHoldChanged)(CalenorClickerButtonView *b, BOOL holding);
@property (nonatomic, copy, nullable) void (^onEditEnded)(CalenorClickerButtonView *b);
// [修复-AC] 跟踪发起长按的“真实手指”。合成触摸若因竞态落回按钮，不得终止会话。
@property (nonatomic, weak, nullable) UITouch *holdingTouch;
// R20 P0 第六轮：真实手指显式登记标志。仅登记指结束才停会话；多指按下不替换登记指；未登记触摸一律 return。
@property (nonatomic, assign) BOOL realTouchRegistered;
// [修复-r3] 跟踪丢失模式：真实手指被系统取消（合成事件副作用）时会话继续，
// 用户重新按下按钮即重新跟踪；引擎侧 30 秒无跟踪自动停止防失控。
@property (nonatomic, assign) BOOL lostTracking;
@end

@implementation CalenorClickerButtonView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.multipleTouchEnabled = YES; // R20 第八轮：同按钮多指事件可送达，第二指不顶掉登记指
    self.layer.cornerRadius = 12.0;
    if ([self.layer respondsToSelector:@selector(setCornerCurve:)]) self.layer.cornerCurve = kCACornerCurveContinuous;
    self.layer.borderWidth = 1.5;
    self.backgroundColor = [UIColor colorWithWhite:0.06 alpha:0.42];

    // R20 第九轮：图标换为指向上方的手形（hand.point.up.fill，SF Symbols 1 / iOS 13 起可用），
    // 与控制台其他单色填充 SF Symbol 风格一致；icon 边长=按钮 0.46，在 44~220pt 档位等比缩放不穿模。
    _icon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"hand.point.up.fill"]];
    _icon.tintColor = [UIColor colorWithWhite:1.0 alpha:0.85];
    _icon.contentMode = UIViewContentModeScaleAspectFit;
    _icon.userInteractionEnabled = NO;
    [self addSubview:_icon];

    _hold = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(onHold:)];
    _hold.minimumPressDuration = 0.10; // r10：0.40→0.10 秒（用户要求一按即连点，约 0.1s 触发）
    _hold.allowableMovement = 42.0;     // r6：位移容差 42pt（按住时手指小幅挪动不丢）
    _hold.delegate = self;
    [self addGestureRecognizer:_hold];

    // [r6] 快速点按穿透：短点按钮（<0.1s 未成会话）把这一次点按转投给游戏——
    // 背包/设置等游戏界面压在按钮位置时也能正常拿物品/点按钮，按钮不再"挡操作"。
    _tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onQuickTap:)];
    _tap.delegate = self;
    [_tap requireGestureRecognizerToFail:_hold]; // 长按成会话则点按失效，二者互斥
    [self addGestureRecognizer:_tap];

    _pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPan:)];
    _pan.enabled = NO;
    _pan.delegate = self;
    [self addGestureRecognizer:_pan];

    _pinch = [[UIPinchGestureRecognizer alloc] initWithTarget:self action:@selector(onPinch:)];
    _pinch.enabled = NO;
    _pinch.delegate = self;
    [self addGestureRecognizer:_pinch];
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat s = self.bounds.size.width;
    CGFloat is = s * 0.46; // r4：删掉底部 CPS 徽标后图标略放大居中（纯视觉，无文字）
    _icon.frame = CGRectMake((s - is) / 2.0, (s - is) / 2.0, is, is);
}

- (void)refreshVisual {
    CGFloat a = _editing ? MAX(0.28, _displayAlpha) : MAX(kCalenorClickerMinAlpha, _displayAlpha);
    self.alpha = a;
    self.layer.borderColor = (_pressing || _editing)
        ? [[CalenorTheme shared] accentColor].CGColor
        : [UIColor colorWithWhite:1.0 alpha:0.35].CGColor;
    self.layer.borderWidth = (_editing || _pressing) ? 2.5 : 1.5;
    // r4 售卖版清理：不再显示"%ld/s"小字徽标与"编辑中"文字。
}

- (void)setEditing:(BOOL)editing {
    _editing = editing;
    _hold.enabled = !editing;
    _tap.enabled = !editing;   // [r6] 编辑态禁用点按穿透（编辑手势优先）
    _pan.enabled = editing;
    _pinch.enabled = editing;
    [self refreshVisual];
}

// [r6] 快速点按穿透：未成长按的短点 → 转投一次真实点按给游戏（背包/设置界面按钮不再挡操作）。
- (void)onQuickTap:(UITapGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateEnded) return;
    if (_pressing || _editing) return; // 会话进行中/编辑态不转投
    [[CalenorAutoClicker shared] synthesizeTapAtButton:self];
}

- (void)applySizeWithin:(CGSize)boundsSize {
    self.frame = CGRectMake(0, 0, _sizePt, _sizePt);
    self.center = CGPointMake(_nx * boundsSize.width, _ny * boundsSize.height);
}

#pragma mark 手势（常态长按连点 / 编辑态拖动缩放）

// [修复-AC] 由 UILongPressGestureRecognizer 计时（r10：0.10s）；结束/取消/触摸丢失统一走同一出口。
- (void)finishHoldForInterruptedTouch {
    _holdingTouch = nil; // 会话结束即解除手指登记，下次触摸重新登记
    _realTouchRegistered = NO;
    _lostTracking = NO;
    if (!_pressing) return;
    _pressing = NO;
    [self refreshVisual];
    if (_onHoldChanged) _onHoldChanged(self, NO);
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    for (UITouch *t in touches) { if (t.phase == UITouchPhaseBegan) sACButtonTouchReceived += 1; }
    UITouch *first = touches.anyObject;
    if (first) {
        if (_pressing && _lostTracking) {
            // [修复-r3] 会话存活期间的重新按下：重新登记手指并解除跟踪丢失，无需再等 0.3 秒。
            _holdingTouch = first;
            _realTouchRegistered = YES;
            _lostTracking = NO;
            CalenorACTrace(@"re-track touch");
        } else if (!_holdingTouch && !_realTouchRegistered) {
            _holdingTouch = first; // 登记真实手指；已登记后多指按下不替换登记指
            _realTouchRegistered = YES;
        }
    }
    [super touchesBegan:touches withEvent:event];
}

// [修复-AC] 只有“发起长按的那根真实手指”抬起才停止连点。
// 旧版对任何触摸结束都终止会话：合成抬起事件一旦因 sCalenorHidPass 复位竞态落回按钮，
// 会话立即死亡（真机日志：23 次长按仅 51 次提交，每次会话 1–2 击即停）。
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesEnded:touches withEvent:event];
    // R20 P0 第六轮：未登记 / 非登记指的结束一律 return，不终止会话；登记指 nil 边缘不 finishHold。
    if (!_realTouchRegistered || !_holdingTouch) return;
    if (![touches containsObject:_holdingTouch]) return; // [修复-AC] 非发起长按手指不终止会话
    _holdingTouch = nil;
    _realTouchRegistered = NO;
    [self finishHoldForInterruptedTouch]; // 松手立即停止，不等下一轮 tick
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesCancelled:touches withEvent:event];
    if (!_realTouchRegistered || !_holdingTouch) return;
    if (![touches containsObject:_holdingTouch]) {
        return; // 非登记指取消不影响会话
    }
    sACRealCancelled++;
    // 持续按住必须 fail-safe：真实会话被取消立即补抬起；普通连点保留断跟踪兼容。
    if ([[CalenorAutoClicker shared] sustainMode]) {
        [self finishHoldForInterruptedTouch];
        return;
    }
    // [修复-r3] 真机证据：会话常在第一击提交后真实手指被系统取消。
    // 单人离线场景下取消不再终止会话：进入跟踪丢失模式继续连点，重新按下即恢复跟踪。
    _lostTracking = YES;
    _holdingTouch = nil; // 已取消的 UITouch 不会再有任何后续事件
    _realTouchRegistered = NO;
}

// [修复-AC] 手势只接收已登记的真实手指；合成触摸落在按钮上时不得干扰长按手势状态。
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
    if (_editing) return YES;
    if (!_holdingTouch) return YES;
    return (touch == _holdingTouch);
}

- (void)onHold:(UILongPressGestureRecognizer *)g {
    if (g.state == UIGestureRecognizerStateBegan) {
        if (_editing || _pressing) return;
        _pressing = YES;
        [self refreshVisual];
        if (_onHoldChanged) _onHoldChanged(self, YES);
    } else if (g.state == UIGestureRecognizerStateEnded) {
        [self finishHoldForInterruptedTouch]; // 正常松手：立即停止
    } else if (g.state == UIGestureRecognizerStateCancelled ||
               g.state == UIGestureRecognizerStateFailed) {
        // [修复-r3] 手势被取消/失败与触摸取消同源（合成事件副作用为主）；
        // 单人离线场景会话继续，进入跟踪丢失模式，由引擎 30 秒防失控兜底。
        // 存活计数在 touchesCancelled 路径统一完成，此处不重复计数。
        if (_pressing) {
            sACRealCancelled++;
            if ([[CalenorAutoClicker shared] sustainMode]) {
                [self finishHoldForInterruptedTouch];
                return;
            }
            _lostTracking = YES;
            _holdingTouch = nil;
            _realTouchRegistered = NO;
            CalenorACTrace(@"gesture cancel survived (session continues)");
        }
    }
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (!self.window) [self finishHoldForInterruptedTouch]; // 切场景/拆窗不残留连点状态
}

- (void)onPan:(UIPanGestureRecognizer *)g {
    if (!_editing) return;
    CGPoint t = [g translationInView:self.superview];
    [g setTranslation:CGPointZero inView:self.superview];
    CGPoint c = CGPointMake(self.center.x + t.x, self.center.y + t.y);
    CGRect sb = self.superview.bounds;
    CGFloat h = self.bounds.size.width / 2.0;
    c.x = MAX(h + 2.0, MIN(sb.size.width - h - 2.0, c.x));
    c.y = MAX(h + 2.0, MIN(sb.size.height - h - 2.0, c.y));
    self.center = c;
    if (sb.size.width > 1.0 && sb.size.height > 1.0) {
        _nx = c.x / sb.size.width;
        _ny = c.y / sb.size.height;
    }
    if (g.state == UIGestureRecognizerStateEnded && _onEditEnded) _onEditEnded(self);
}

- (void)onPinch:(UIPinchGestureRecognizer *)g {
    if (!_editing) return;
    if (g.state == UIGestureRecognizerStateBegan) {
        _pan.enabled = NO; // 捏合期间冻结拖动，避免单指位移带偏
        _pinchStartSize = _sizePt;
    }
    CGFloat ns = _pinchStartSize * g.scale;
    ns = MAX(kCalenorClickerMinSize, MIN(kCalenorClickerMaxSize, ns));
    _sizePt = ns;
    [self applySizeWithin:CGSizeMake(self.superview.bounds.size.width, self.superview.bounds.size.height)];
    if (g.state == UIGestureRecognizerStateEnded || g.state == UIGestureRecognizerStateCancelled) {
        _pan.enabled = YES;
        if (_onEditEnded) _onEditEnded(self);
    }
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g
shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)o { return YES; }

- (NSDictionary *)configDict {
    return @{ @"x": @(_nx), @"y": @(_ny), @"s": @(_sizePt),
              @"a": @(_displayAlpha), @"cps": @(_cps), @"jit": @(_jitter) };
}

@end

#pragma mark - 画布（按钮容器：归一化摆位 + 触摸门）

@interface CalenorClickerCanvas : UIView
@property (nonatomic, assign) NSInteger editIdx; // >0 时只放行该序号按钮（编辑会话）
@property (nonatomic, assign) NSInteger sessionButtonIdx; // [修复-r4] 连点会话期间：只放行活动按钮（0 无会话）
@end

@implementation CalenorClickerCanvas

- (void)layoutSubviews {
    [super layoutSubviews];
    CGSize b = self.bounds.size;
    for (UIView *v in self.subviews) {
        if ([v isKindOfClass:[CalenorClickerButtonView class]]) [(CalenorClickerButtonView *)v applySizeWithin:b];
    }
}

// 触摸门：只有落在（当前允许的）按钮矩形内的触摸才交给系统，其余全部穿透给游戏（绝不整窗拦截）
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (sCalenorHidPass) return nil; // v1.9.13：HID 注入窗口期——注入的"真手指"穿透画布直达游戏按键
    for (NSInteger i = (NSInteger)self.subviews.count - 1; i >= 0; i--) {
        CalenorClickerButtonView *v = self.subviews[i];
        if (![v isKindOfClass:[CalenorClickerButtonView class]]) continue;
        if (v.hidden) continue;
        if (_editIdx > 0 && v.idx != _editIdx) continue;
        // [修复-r4] 连点会话期间：非活动按钮不再截获触摸——按住按钮 A 连点的同时，
        // 另一手指落在按钮 B 上也能直接滑视野/操作游戏，不会把点击喂给 B。
        if (sCalenorSessionActive && _sessionButtonIdx > 0 && v.idx != _sessionButtonIdx) continue;
        if (CGRectContainsPoint(v.frame, point)) return [super hitTest:point withEvent:event];
    }
    return nil;
}

@end

#pragma mark - 按需穿透窗（[修复-AC] 不修改游戏窗口视图层级）

@interface CalenorClickerWindow : CalenorOverlayWindow
@property (nonatomic, weak) UIView *canvas;
@end

@implementation CalenorClickerWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *canvas = self.canvas;
    if (canvas && !canvas.hidden && canvas.alpha > 0.01) {
        UIView *hit = [canvas hitTest:[self convertPoint:point toView:canvas] withEvent:event];
        if (hit) return hit; // 只有按钮矩形接收触摸，其余返回 nil 交给游戏。
    }
    return nil;
}
@end

#pragma mark - 编辑条（不透明度滑杆 + 完成；仅编辑期间存在）

@interface CalenorClickerEditBarWindow : CalenorOverlayWindow
@property (nonatomic, strong) UISlider *alphaSlider;
@property (nonatomic, strong) UILabel *alphaVal;
@property (nonatomic, strong) UISlider *sizeSlider;
@property (nonatomic, strong) UILabel *sizeVal;
@property (nonatomic, copy, nullable) void (^onAlpha)(CGFloat a);
@property (nonatomic, copy, nullable) void (^onSize)(CGFloat s);
@property (nonatomic, copy, nullable) void (^onDone)(void);
- (void)setupContents;
- (void)setAlphaValue:(CGFloat)a;
- (void)setSizeValue:(CGFloat)s;
@end

@implementation CalenorClickerEditBarWindow

- (void)setupContents {
    if (self.alphaSlider) return;
    UIView *root = self.rootViewController.view;
    CGRect b = root.bounds;
    UIView *panel = CalenorCreatePanelView(CGRectInset(b, 2.0, 2.0), 16.0);
    panel.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [root addSubview:panel];
    if ([[CalenorTheme shared] glassEnabled]) CalenorThemeApplyLiquidFinish(panel, 16.0);

    UILabel *t = [[UILabel alloc] initWithFrame:CGRectMake(16.0, 10.0, 96.0, 18.0)];
    t.text = @"不透明度";
    t.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightMedium];
    t.textColor = CalenorTheme.labelColor;
    [panel addSubview:t];

    _alphaVal = [[UILabel alloc] initWithFrame:CGRectMake(b.size.width - 84.0, 10.0, 64.0, 18.0)];
    _alphaVal.textAlignment = NSTextAlignmentRight;
    _alphaVal.font = [UIFont monospacedSystemFontOfSize:12.0 weight:UIFontWeightMedium];
    _alphaVal.textColor = CalenorTheme.secondaryLabelColor;
    _alphaVal.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
    [panel addSubview:_alphaVal];

    _alphaSlider = [[UISlider alloc] initWithFrame:CGRectMake(16.0, 30.0, b.size.width - 104.0, 28.0)];
    _alphaSlider.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleRightMargin;
    _alphaSlider.minimumValue = 0.0;
    _alphaSlider.maximumValue = 1.0;
    [_alphaSlider addTarget:self action:@selector(alphaChanged:) forControlEvents:UIControlEventValueChanged];
    [panel addSubview:_alphaSlider];

    // v1.9.7：补"按钮大小"滑杆——原实现只能双指缩放，真机上找不到入口
    UILabel *t2 = [[UILabel alloc] initWithFrame:CGRectMake(16.0, 64.0, 96.0, 18.0)];
    t2.text = @"按钮大小";
    t2.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightMedium];
    t2.textColor = CalenorTheme.labelColor;
    [panel addSubview:t2];

    _sizeVal = [[UILabel alloc] initWithFrame:CGRectMake(b.size.width - 84.0, 64.0, 64.0, 18.0)];
    _sizeVal.textAlignment = NSTextAlignmentRight;
    _sizeVal.font = [UIFont monospacedSystemFontOfSize:12.0 weight:UIFontWeightMedium];
    _sizeVal.textColor = CalenorTheme.secondaryLabelColor;
    _sizeVal.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
    [panel addSubview:_sizeVal];

    _sizeSlider = [[UISlider alloc] initWithFrame:CGRectMake(16.0, 86.0, b.size.width - 104.0, 28.0)];
    _sizeSlider.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleRightMargin;
    _sizeSlider.minimumValue = 44.0;
    _sizeSlider.maximumValue = 220.0;
    [_sizeSlider addTarget:self action:@selector(sizeChanged:) forControlEvents:UIControlEventValueChanged];
    [panel addSubview:_sizeSlider];

    UIButton *done = [UIButton buttonWithType:UIButtonTypeCustom];
    done.frame = CGRectMake(b.size.width - 74.0, 20.0, 58.0, 36.0);
    done.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
    done.titleLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold];
    [done setTitle:@"完成" forState:UIControlStateNormal];
    done.backgroundColor = [[CalenorTheme shared] accentSoftColor];
    [done setTitleColor:[[CalenorTheme shared] accentColor] forState:UIControlStateNormal];
    done.layer.cornerRadius = 10.0;
    if ([done.layer respondsToSelector:@selector(setCornerCurve:)]) done.layer.cornerCurve = kCACornerCurveContinuous;
    [done addTarget:self action:@selector(doneTapped) forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:done];
}

- (void)sizeChanged:(UISlider *)sl {
    _sizeVal.text = [NSString stringWithFormat:@"%.0f pt", sl.value];
    if (self.onSize) self.onSize(sl.value);
}

- (void)alphaChanged:(UISlider *)sl {
    _alphaVal.text = [NSString stringWithFormat:@"%ld%%", (long)(sl.value * 100)];
    if (self.onAlpha) self.onAlpha(sl.value);
}

- (void)doneTapped {
    if (self.onDone) self.onDone();
}

- (void)setAlphaValue:(CGFloat)a {
    _alphaSlider.value = a;
    _alphaVal.text = [NSString stringWithFormat:@"%.0f%%", a * 100.0];
}

- (void)setSizeValue:(CGFloat)s {
    _sizeSlider.value = s;
    _sizeVal.text = [NSString stringWithFormat:@"%.0f pt", s];
}

@end

#pragma mark - 管理器

@interface CalenorAutoClicker ()
@property (nonatomic, strong, nullable) CalenorClickerWindow *window; // [修复-AC] 按需穿透窗，关闭即销毁
@property (nonatomic, strong, nullable) CalenorClickerCanvas *canvas;
@property (nonatomic, strong, nullable) CalenorClickerEditBarWindow *editBar;
@property (nonatomic, strong) NSMutableArray<CalenorClickerButtonView *> *buttons;
@property (nonatomic, assign) NSInteger editIdx;   // 当前编辑按钮序号（1 起；0 无）
@property (nonatomic, assign) BOOL suppressed;
@property (nonatomic, assign) BOOL keyboardCovered; // [r6] 输入键盘弹出期间自动隐藏
// [r6] CPS 帧同步调度：NSTimer 链（主线程拥塞即顺延、~12CPS 天花板）改为 CADisplayLink 帧驱动。
@property (nonatomic, strong, nullable) CADisplayLink *link;
@property (nonatomic, assign) CFTimeInterval nextDueTime;   // 下一拍到时时刻（绝对网格 + 逐拍抖动）
@property (nonatomic, assign) CFTimeInterval synthDownTime; // 本击按下时刻（帧边界抬起判定）
@property (nonatomic, weak, nullable) CalenorClickerButtonView *activeButton;
@property (nonatomic, assign) CFTimeInterval pressStart;
@property (nonatomic, assign) BOOL restWarned;
@property (nonatomic, assign) CFTimeInterval gridAnchor; // [修复-r4] 绝对时间网格锚点：间隔不随负载累积漂移
@property (nonatomic, assign) NSInteger gridTicks;        // [修复-r4] 网格上已发出的拍数（决定下一拍理论时刻）
@property (nonatomic, copy, nullable) NSString *dayStr;
@property (nonatomic, assign) NSInteger dayCount;
// [修复-AC] 单一主线程状态机：旧 timer/异步抬起不得跨会话提交。
@property (nonatomic, assign) NSUInteger pressGeneration;
@property (nonatomic, assign) BOOL sustainSession;
@property (nonatomic, assign) BOOL syntheticDown;
@property (nonatomic, assign) uint32_t syntheticIdentifier;
@property (nonatomic, assign) CGPoint syntheticAbsolutePoint;
@property (nonatomic, assign) CGPoint syntheticNormalizedPoint;
@property (nonatomic, weak, nullable) UIWindow *syntheticGameWindow;
// [修复-r4] 临时隐藏（背包/游戏设置等全屏界面用）：窗退出触摸路由，配置保留。
@property (nonatomic, assign) BOOL temporarilyHidden;
@end

@implementation CalenorAutoClicker

+ (NSDictionary *)selfCheckSnapshot {
    CFTimeInterval now = CACurrentMediaTime();
    NSUInteger commits = 0;
    if (sACCommitTimes) {
        while (sACCommitTimes.count > 0 && now - [sACCommitTimes.firstObject doubleValue] > 1.0) {
            [sACCommitTimes removeObjectAtIndex:0];
        }
        commits = sACCommitTimes.count;
    }
    return @{
        @"autoclicker_button_touch_received": @(sACButtonTouchReceived),
        @"autoclicker_inject_commits_last_second": @(commits),
        @"autoclicker_sustain_state": @(sACState),
        @"autoclicker_inject_fail_reason": @(sACFailReason),
        @"autoclicker_inject_backend": [[CalenorInputInjector shared] backendName] ?: @"",
        @"autoclicker_inject_error": [[CalenorInputInjector shared] lastError] ?: @"",
        @"autoclicker_inject_events": @([[CalenorInputInjector shared] submittedEventCount]),
        @"autoclicker_link_frames": @(sACFrameCallbacks),
        @"autoclicker_blocked_by_down": @(sACBlockedByDown),
        @"autoclicker_real_cancel": @(sACRealCancelled),
        @"autoclicker_synthetic_lifts": @(sACSyntheticLifts),
        @"autoclicker_missed_grid": @(sACMissedGrid),
    };
}

+ (void)load {
    // 启动恢复：有已存按钮则延迟重建（等游戏主窗/scene 就绪，与视角缩放按键同款策略）
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if ([self savedButtonDicts].count > 0 && [[CalenorConfig shared] boolForKey:@"ac_enabled" default:YES]) {
            CalenorAutoClicker *m = [CalenorAutoClicker shared];
            [m ensureWindow];
            if (m->_canvas && m->_canvas.window) [m rebuildButtonsFromConfig];
            [m refreshWindowHidden];
        }
    });
}

+ (instancetype)shared {
    static CalenorAutoClicker *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[CalenorAutoClicker alloc] init]; });
    return s;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _buttons = [NSMutableArray array];
        // [修复-AC] 退后台/失去活动状态立即收尾，杜绝后台幽灵点击。
        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        [nc addObserver:self selector:@selector(stopPressIfNeeded) name:UIApplicationWillResignActiveNotification object:nil];
        [nc addObserver:self selector:@selector(stopPressIfNeeded) name:UIApplicationDidEnterBackgroundNotification object:nil];
        [nc addObserver:self selector:@selector(applicationDidBecomeActive) name:UIApplicationDidBecomeActiveNotification object:nil];
        [nc addObserver:self selector:@selector(hostWindowDidChange:) name:UIWindowDidBecomeKeyNotification object:nil];
        // [r6] 聊天/输入键盘弹起自动隐藏按钮（防挡输入、防误触），收起键盘自动恢复。
        [nc addObserver:self selector:@selector(yx_keyboardWillShow:) name:UIKeyboardWillShowNotification object:nil];
        [nc addObserver:self selector:@selector(yx_keyboardWillHide:) name:UIKeyboardWillHideNotification object:nil];
    }
    return self;
}

- (void)yx_keyboardWillShow:(NSNotification *)n {
    [self stopPressIfNeeded];
    _keyboardCovered = YES;
    [self refreshWindowHidden];
}

- (void)yx_keyboardWillHide:(NSNotification *)n {
    _keyboardCovered = NO;
    [self refreshWindowHidden];
}

#pragma mark 配置读写

+ (NSArray<NSDictionary *> *)savedButtonDicts {
    id v = [[CalenorConfig shared] objectForKey:kCalenorACButtonsKey default:nil];
    if (![v isKindOfClass:[NSArray class]]) return @[];
    NSMutableArray *out = [NSMutableArray array];
    for (id d in (NSArray *)v) {
        if (![d isKindOfClass:[NSDictionary class]]) continue;
        if (out.count >= kCalenorClickerMaxButtons) break;
        [out addObject:d];
    }
    return out;
}

- (void)mutateButtons:(void (^)(NSMutableArray *arr))block persistNow:(BOOL)now {
    NSMutableArray *arr = [[self.class savedButtonDicts] mutableCopy];
    if (!arr) arr = [NSMutableArray array];
    block(arr);
    if (arr.count > kCalenorClickerMaxButtons) arr = [arr subarrayWithRange:NSMakeRange(0, kCalenorClickerMaxButtons)].mutableCopy;
    [[CalenorConfig shared] setObject:arr forKey:kCalenorACButtonsKey];
    if (now) [[CalenorConfig shared] saveNow];
}

#pragma mark 窗口与按钮视图

- (void)ensureWindow {
    // [修复-AC] 拖动闪退回归：不再向游戏 UIWindow 直接插入私有画布。
    // 独立窗只在按钮存在时出现，不 makeKey、不轮询；按钮外 hitTest 恒 nil，关闭即销毁。
    if (_window && _canvas && _canvas.window) { _window.hidden = NO; return; }
    UIWindowScene *scene = CalenorActiveWindowScene();
    if (scene) _window = [[CalenorClickerWindow alloc] initWithWindowScene:scene];
    if (!_window) _window = [[CalenorClickerWindow alloc] initWithFrame:CalenorScreenBounds(nil)];
    _window.frame = CalenorScreenBounds(_window);
    _window.windowLevel = kCalenorClickerWindowLevel;
    _window.backgroundColor = UIColor.clearColor;
    if (!_window.rootViewController) _window.rootViewController = [UIViewController new];
    _window.rootViewController.view.backgroundColor = UIColor.clearColor;
    if (!_canvas) {
        _canvas = [[CalenorClickerCanvas alloc] initWithFrame:_window.bounds];
        _canvas.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    }
    _canvas.frame = _window.bounds;
    [_window.rootViewController.view addSubview:_canvas];
    _window.canvas = _canvas; // 必须在画布创建后赋值，否则窗口 hitTest 永远返回 nil。
    CalenorNeuterWindowGates(_window);
    [_window setHidden:NO];
    _canvas.hidden = NO;
    CalenorACTrace(@"canvas in isolated pass-through window");
}

- (void)hostWindowDidChange:(__unused NSNotification *)note {
    [self applicationDidBecomeActive];
}

- (void)applicationDidBecomeActive {
    if (_suppressed || [self.class savedButtonDicts].count == 0 || ![self masterEnabled]) return;
    [self ensureWindow];
    if (_buttons.count == 0 && _canvas.window) [self rebuildButtonsFromConfig];
    [self refreshWindowHidden];
}

- (void)rebuildButtonsFromConfig {
    for (UIView *v in _canvas.subviews) [v removeFromSuperview];
    [_buttons removeAllObjects];
    NSArray *dicts = [self.class savedButtonDicts];
    for (NSInteger i = 0; i < (NSInteger)dicts.count; i++) {
        NSDictionary *d = dicts[i];
        CalenorClickerButtonView *b = [[CalenorClickerButtonView alloc] initWithFrame:CGRectZero];
        b.idx = i + 1;
        b.nx = [d[@"x"] doubleValue]; b.ny = [d[@"y"] doubleValue];
        if (b.nx <= 0.001 && b.ny <= 0.001) { b.nx = 0.5; b.ny = 0.7; }
        b.sizePt = [d[@"s"] doubleValue];
        if (b.sizePt < kCalenorClickerMinSize) b.sizePt = 72.0;
        if (b.sizePt > kCalenorClickerMaxSize) b.sizePt = 120.0;
        b.displayAlpha = [d[@"a"] doubleValue];
        b.cps = [d[@"cps"] integerValue];
        b.jitter = [d[@"jit"] doubleValue];
        __weak typeof(self) wself = self;
        b.onHoldChanged = ^(CalenorClickerButtonView *bb, BOOL holding) { [wself holdChanged:bb holding:holding]; };
        b.onEditEnded = ^(CalenorClickerButtonView *bb) { [wself persistEditingButton:bb]; };
        [_canvas addSubview:b];
        [_buttons addObject:b];
        [b applySizeWithin:_canvas.bounds.size];
        [b refreshVisual];
    }
    CalenorACTrace([NSString stringWithFormat:@"buttons=%ld", (long)_buttons.count]);
}

- (void)refreshWindowHidden {
    // [修复-r4] _temporarilyHidden：HUD/探针编辑会话或用户手动临时隐藏期间，窗退出触摸路由。
    // 连点按钮窗(1084)在 CPS HUD(1079)/FPS HUD(1080)/探针窗(1080)之上，
    // 不隐藏时落在按钮区域内的 HUD 拖动/探针拖动会被按钮吞掉——这就是“HUD 位置调不了”的根因。
    BOOL hidden = (_suppressed || _temporarilyHidden || _keyboardCovered || _buttons.count == 0);
    _canvas.hidden = hidden;
    _window.hidden = hidden; // [修复-AC] 面板打开或无按钮时，整个插件窗退出触摸路由。
}

- (void)setSuppressedByMenu:(BOOL)on {
    _suppressed = on;
    if (on) {
        [self stopPressIfNeeded];
        if (_editIdx > 0) [self finishEditing]; // 面板打开时干净退出编辑会话
    }
    [self refreshWindowHidden];
}

// [修复-r4] 临时隐藏（背包/游戏设置等全屏界面，或 HUD 编辑会话共用）：
// 与总开关不同——配置与按钮全保留，再次调用即恢复。
- (void)setTemporarilyHidden:(BOOL)on {
    if (on) [self stopPressIfNeeded];
    _temporarilyHidden = on;
    [self refreshWindowHidden];
}

- (void)disableAll {
    [self stopPressIfNeeded];
    if (_editIdx > 0) [self finishEditing];
    _suppressed = NO;
    _window.hidden = YES; // 只隐藏插件自己的穿透窗，绝不触碰游戏主窗。
    _window.canvas = nil;
    [_canvas removeFromSuperview];
    _canvas = nil;
    _window = nil;
    // [修复-PERF] 无常驻 rehost timer 可清理。
}

#pragma mark 编辑会话

- (void)addButtonAndEnterEditMode {
    // v1.9.6：上限按持久化配置判断（窗口未建时 _buttons 为空，旧判断漏判超限）
    if ((NSInteger)[self.class savedButtonDicts].count >= kCalenorClickerMaxButtons) {
        [CalenorToastView showToast:[NSString stringWithFormat:@"最多 %ld 个连点按钮 请先删除不用的", (long)kCalenorClickerMaxButtons] isError:YES];
        return;
    }
    [self stopPressIfNeeded];
    CalenorACTrace(@"add");
    [self mutateButtons:^(NSMutableArray *arr) {
        [arr addObject:@{ @"x": @0.5, @"y": @0.70, @"s": @72.0, @"a": @0.85, @"cps": @12, @"jit": @0.12 }];
    } persistNow:YES];
    [self ensureWindow];
    [self rebuildButtonsFromConfig];
    [self refreshWindowHidden];
    [CalenorMenuPanel dismiss]; // 生成控件后自动收起设置面板，直接进入控件编辑模式
    [self beginEditingButton:_buttons.lastObject];
}

- (void)editButtonAtIndex:(NSInteger)i {
    if (i < 0 || i >= (NSInteger)_buttons.count) return;
    [self stopPressIfNeeded];
    [CalenorMenuPanel dismiss];
    [self beginEditingButton:_buttons[i]];
}

- (void)beginEditingButton:(CalenorClickerButtonView *)b {
    if (!b) return;
    CalenorACTrace([NSString stringWithFormat:@"edit begin idx=%ld", (long)b.idx]);
    _editIdx = b.idx;
    _canvas.editIdx = b.idx;
    for (CalenorClickerButtonView *v in _buttons) v.editing = (v == b);
    UIWindowScene *scene = CalenorActiveWindowScene();
    if (!_editBar) {
        // v1.9.7：先定 frame 再铺内容——原实现 setupContents 时 root.bounds 为零，
        // 滑杆/完成按钮全部零尺寸（这就是"进编辑找不到完成按钮和滑杆"的根因）
        // v1.9.12：无前台 scene 时（iOS 13+ 无 scene 的 UIWindow 不显示）延迟重试，
        // 修复"进编辑模式顶部调节条不出现"
        if (!scene) {
            __weak typeof(self) wself = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                __strong typeof(wself) sself = wself;
                if (sself && sself->_editIdx == b.idx) [sself beginEditingButton:b];
            });
            return;
        }
        // R20 第九轮：面板收窄到 300pt；位置改用屏幕/scene 边界（旧实现把窗口自身 320×124
        // 的 bounds 当屏幕边界，center 算到左上角，与状态栏/游戏 HUD 重叠）。
        CGFloat barW = MIN(300.0, CalenorScreenBounds(nil).size.width - 24.0);
        _editBar = [[CalenorClickerEditBarWindow alloc] initWithWindowScene:scene];
        _editBar.frame = CGRectMake(0, 0, barW, 116.0);
        _editBar.windowLevel = kCalenorClickerBarLevel;
        _editBar.backgroundColor = [UIColor clearColor];
        _editBar.userInteractionEnabled = YES;
        _editBar.rootViewController = [UIViewController new];
        _editBar.rootViewController.view.frame = _editBar.bounds;
        _editBar.rootViewController.view.backgroundColor = [UIColor clearColor];
        CalenorNeuterWindowGates(_editBar);
        [_editBar setupContents];
        __weak typeof(self) wself = self;
        _editBar.onDone = ^{ [wself finishEditing]; };
        _editBar.onAlpha = ^(CGFloat a) { [wself editingAlphaChanged:a]; };
        _editBar.onSize = ^(CGFloat s) { [wself editingSizeChanged:s]; };
    }
    [_editBar setAlphaValue:b.displayAlpha];
    [_editBar setSizeValue:b.sizePt];
    // 居中于屏幕上方、状态栏之下；不再取窗口自身 bounds（那是面板尺寸，不是屏幕边界）。
    CGRect sb = CalenorScreenBounds(nil);
    CGFloat topInset = 56.0;
    if (@available(iOS 13.0, *)) {
        UIWindowScene *sc = _editBar.windowScene ?: scene;
        CGFloat sbH = sc.statusBarManager.statusBarFrame.size.height;
        if (sbH > 1.0) topInset = sbH + 12.0;
    }
    _editBar.center = CGPointMake(sb.size.width / 2.0, topInset + _editBar.bounds.size.height / 2.0);
    [_editBar show];
}

- (void)editingAlphaChanged:(CGFloat)a {
    CalenorClickerButtonView *b = [self editingButton];
    if (!b) return;
    b.displayAlpha = a;
    [b refreshVisual];
    [_editBar setAlphaValue:a];
}

- (void)editingSizeChanged:(CGFloat)sv {
    CalenorClickerButtonView *b = [self editingButton];
    if (!b) return;
    b.sizePt = MIN(220.0, MAX(44.0, sv));
    [b applySizeWithin:CGSizeMake(b.superview.bounds.size.width, b.superview.bounds.size.height)];
    [self persistButtonsDebounced];
}

- (CalenorClickerButtonView *)editingButton {
    for (CalenorClickerButtonView *v in _buttons) if (v.idx == _editIdx) return v;
    return nil;
}

- (void)finishEditing {
    CalenorClickerButtonView *b = [self editingButton];
    if (b) b.editing = NO;
    _editIdx = 0;
    _canvas.editIdx = 0;
    [_editBar hide];
    [self persistButtonsNow];
    CalenorACTrace(@"edit done");
    [CalenorToastView showToast:@"连点按钮已保存 拖到目标位置长按即可连点" isError:NO];
}

- (void)persistEditingButton:(__unused CalenorClickerButtonView *)b {
    [self persistButtonsDebounced]; // 拖动/缩放结束时落盘（防抖）
}

- (void)persistButtonsNow {
    NSMutableArray *arr = [NSMutableArray array];
    for (CalenorClickerButtonView *v in _buttons) [arr addObject:[v configDict]];
    [[CalenorConfig shared] setObject:arr forKey:kCalenorACButtonsKey];
    [[CalenorConfig shared] saveNow];
}

- (void)persistButtonsDebounced {
    NSMutableArray *arr = [NSMutableArray array];
    for (CalenorClickerButtonView *v in _buttons) [arr addObject:[v configDict]];
    [[CalenorConfig shared] setObject:arr forKey:kCalenorACButtonsKey]; // scheduleSave 0.5s 防抖
}

#pragma mark 增删与参数（UI 驱动）

- (NSInteger)buttonCount { return (NSInteger)[self.class savedButtonDicts].count; }

- (NSArray<NSDictionary *> *)buttonSummaries {
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *d in [self.class savedButtonDicts]) {
        [out addObject:@{ @"idx": @([out count] + 1),
                          @"cps": @([d[@"cps"] integerValue]),
                          @"jitter": @([d[@"jit"] doubleValue] * 100.0) }];
    }
    return out;
}

- (void)removeButtonAtIndex:(NSInteger)i {
    if (i < 0 || i >= (NSInteger)[self.class savedButtonDicts].count) return;
    if (_buttons.count == (NSInteger)[self.class savedButtonDicts].count) {
        CalenorClickerButtonView *b = _buttons[i];
        if (b == _activeButton) [self stopPressIfNeeded];
        if (b.idx == _editIdx) {
            _editIdx = 0; _canvas.editIdx = 0; [_editBar hide];
        }
        [b removeFromSuperview];
        [_buttons removeObjectAtIndex:i];
        for (NSInteger k = 0; k < (NSInteger)_buttons.count; k++) _buttons[k].idx = k + 1;
        _canvas.editIdx = _editIdx;
    } else {
        [self rebuildButtonsFromConfig]; // 状态不同步（理论上不发生）：整表重建防御
    }
    [self mutateButtons:^(NSMutableArray *arr) {
        if (i < (NSInteger)arr.count) [arr removeObjectAtIndex:i];
    } persistNow:YES];
    [self refreshWindowHidden];
}

- (void)updateCpsAtIndex:(NSInteger)i cps:(NSInteger)cps {
    cps = MAX(2, MIN(28, cps));
    [self mutateButtons:^(NSMutableArray *arr) {
        if (i >= 0 && i < (NSInteger)arr.count) {
            NSMutableDictionary *d = [(NSDictionary *)arr[i] mutableCopy];
            d[@"cps"] = @(cps);
            arr[i] = d;
        }
    } persistNow:NO];
    if (i >= 0 && i < (NSInteger)_buttons.count) {
        _buttons[i].cps = cps;
        [_buttons[i] refreshVisual];
    }
}

- (void)updateJitterAtIndex:(NSInteger)i jitterPercent:(CGFloat)pct {
    CGFloat j = MAX(0.0, MIN(0.15, pct / 100.0));
    [self mutateButtons:^(NSMutableArray *arr) {
        if (i >= 0 && i < (NSInteger)arr.count) {
            NSMutableDictionary *d = [(NSDictionary *)arr[i] mutableCopy];
            d[@"jit"] = @(j);
            arr[i] = d;
        }
    } persistNow:NO];
    if (i >= 0 && i < (NSInteger)_buttons.count) _buttons[i].jitter = j;
}

#pragma mark 连点引擎（长按起 松手停；抖动随机间隔；零轮询）

- (void)holdChanged:(CalenorClickerButtonView *)b holding:(BOOL)holding {
    if (holding) {
        if (_activeButton && _activeButton != b) return; // 同一时刻仅一个连点会话
        if (![self masterEnabled]) { sACFailReason = 1; sACState = 0; return; } // 总开关关：不落会话
        [self stopPressIfNeeded];
        _pressGeneration += 1;
        _activeButton = b;
        _sustainSession = self.sustainMode;
        _pressStart = CACurrentMediaTime();
        _restWarned = NO;
        sACFailReason = 0;
        sACState = 1;
        sACFrameCallbacks = 0; sACBlockedByDown = 0; sACRealCancelled = 0;
        sACSyntheticLifts = 0; sACMissedGrid = 0;
        // [修复-r4] 会话开始：画布进入“只放行活动按钮”模式（另一手指可滑视野），
        // 网格锚点=本击时刻（首击立即发出，从第 1 拍起算）。
        sCalenorSessionActive = YES;
        _canvas.sessionButtonIdx = b.idx;
        _gridAnchor = _pressStart;
        _gridTicks = 0; // 首击即将发出（fireClick 内 +1）
        _nextDueTime = _pressStart + (1.0 / (double)MAX(2, b.cps));
        [self fireClickForButton:b]; // r10：0.10 秒长按成立后立即打第一击
        [self startDisplayLinkIfNeeded];
    } else {
        if (_activeButton != b) return;
        [self stopPressIfNeeded];
    }
}

// [r6] 帧同步调度：CADisplayLink 每帧回调里按“绝对网格到期 + 上一击已抬起”发拍。
// 根因（用户实测 CPS=12）：NSTimer 由主线程 RunLoop 派发，游戏主线程拥挤时 timer 连环顺延，
// 28 CPS 的 35.7ms 间隔被拉到 80ms+；帧回调与渲染同源，天然不被 RunLoop 拥塞顺延。
- (void)startDisplayLinkIfNeeded {
    if (_link) return;
    _link = [CADisplayLink displayLinkWithTarget:self selector:@selector(onClickerFrame:)];
    [_link addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
}

- (void)onClickerFrame:(CADisplayLink *)link {
    CalenorPerfRecordDisplayLink("auto-clicker");
    if (_pressGeneration == 0 || !_activeButton) { [self stopPressIfNeeded]; return; }
    // R20 第八轮：统一用 CACurrentMediaTime 时钟，避免 displayLink.timestamp 与按下/驻留时刻
    // 跨时钟域比较导致高 CPS 误判驻留超时/提前抬起。
    CFTimeInterval now = CACurrentMediaTime();
    // r7：穿透门按时间戳关闭（替代每击一个 dispatch_after 主队列块）
    if (sCalenorHidPass && sCalenorGateCloseAt > 0.0 && now >= sCalenorGateCloseAt) {
        sCalenorGateCloseAt = 0.0;
        if (sCalenorGateGen == sCalenorGateGenAtClose) sCalenorHidPass = NO; // 期间无新提交才关门
    }
    // LH1 AC: 20ms 按下驻留，给高刷/主线程繁忙时的 MC 虚拟按钮一次 Began 采样余量；
    // 28 CPS 理论间隔约 35.7ms，20ms 后仍保留约 15.7ms 抬起/网格余量。
    if (_syntheticDown && !_sustainSession && now - _synthDownTime >= 0.020) {
        [self endSyntheticTouchImmediately];
    }
    CalenorClickerButtonView *b = _activeButton;
    if (!b || !b.pressing) { [self stopPressIfNeeded]; return; }
    sACFrameCallbacks++;
    sACState = b.lostTracking ? 2 : 1;
    // [修复-r3] 30 秒防失控：跟踪丢失（手指被取消）后无人重新按下时自动停止。
    if (b.lostTracking && now - _pressStart >= 30.0) {
        [self stopPressIfNeeded];
        return;
    }
    // 下一拍：绝对网格到期，且上一击已在本帧抬起（同帧不叠按，防游戏漏采）。
    if (!_sustainSession && now >= _nextDueTime) {
        if (_syntheticDown) {
            // 网格到期但上一击尚未抬起：计入阻塞帧，供真机定位高 CPS 吞拍/断连。
            sACBlockedByDown++;
        } else {
            if (!_restWarned && now - _pressStart >= 3600.0) {
                _restWarned = YES;
                [CalenorToastView showToast:@"已连续连点 60 分钟 建议停下来活动一下手指" isError:NO];
            }
            [self fireClickForButton:b];
            double base = 1.0 / (double)MAX(2, b.cps);
            CFTimeInterval next = _gridAnchor + (double)_gridTicks * base;
            if (b.jitter > 0.001) { // 逐拍抖动：只加在本拍到时时刻上，不累积进网格
                double r = ((double)(arc4random_uniform(2001)) - 1000.0) / 1000.0 * b.jitter;
                next += base * r;
            }
            _nextDueTime = MAX(next, now + 0.004); // 至少 4ms 防同帧连发
        }
    } else if (!_sustainSession && now > _nextDueTime + (1.0 / (double)MAX(2, b.cps))) {
        sACMissedGrid++; // 逾期超过一个周期仍未发拍（忙滞后）
    }
}

- (void)stopPressIfNeeded {
    // [修复-AC] 先使代次失效，再停帧链路；任何旧回调都不能进入下一会话。
    _pressGeneration += 1;
    [_link invalidate];
    _link = nil;
    sCalenorHidPass = NO; // [修复-r3] 会话整体终止：穿透门立即关闭，杂散抬起落回按钮由“非真实手指不计”兜底
    sCalenorGateCloseAt = 0.0; // r7
    // [修复-r4] 会话结束：画布退出“只放行活动按钮”模式（其他按钮恢复可按）。
    sCalenorSessionActive = NO;
    _canvas.sessionButtonIdx = 0;

    CalenorClickerButtonView *b = _activeButton;
    _activeButton = nil;
    _sustainSession = NO;
    sACState = 0;
    if (b) {
        // R20 P0 第六轮：先清真实手指跟踪登记，再补合成抬起——避免旧回调把新会话手指当抬起。
        b.holdingTouch = nil;
        b.realTouchRegistered = NO;
        b.lostTracking = NO;
        b.pressing = NO;
        [b refreshVisual];
    }
    [self endSyntheticTouchImmediately];
}

- (void)endSyntheticTouchImmediately {
    // [修复-AC] 松手时若仍存在合成按下，同步补抬起；绝不等待已被取消的 dispatch_after。
    if (_syntheticDown) {
        UIWindow *game = _syntheticGameWindow;
        if (game) {
            [[CalenorInputInjector shared] submitPhase:CalenorInjectedTouchPhaseEnded
                                    absolutePoint:_syntheticAbsolutePoint
                                  normalizedPoint:_syntheticNormalizedPoint
                                       identifier:_syntheticIdentifier
                                       gameWindow:game];
            sACSyntheticLifts++;
        }
        _syntheticDown = NO;
        _syntheticIdentifier = 0;
    }
    _syntheticGameWindow = nil;
    // [r6] 门关闭：抬起提交后延迟 8ms、带代次守卫——
    // 若期间已有新点击提交（sCalenorGateGen 变化）则不关；若会话已整体终止则立即由
    // stopPressIfNeeded 关门，无需等待。8ms 让会话间隙里按钮尽快恢复可按。
    // r7：只登记关门时刻，真正关门的动作在帧回调里做（零额外主队列块）
    uint64_t gen = sCalenorGateGen;
    if (_activeButton != nil) {
        sCalenorGateGenAtClose = gen;                 // 记录提交代次，帧回调比对
        sCalenorGateCloseAt = CACurrentMediaTime() + 0.008;
    } else {
        sCalenorHidPass = NO;                         // 会话已结束：立即关门
    }
}

#pragma mark 连点事件提交（[修复-AC] 真实 HID + 可取消状态机）

// [修复-r4] CPS 吞拍根因：旧版在 _syntheticDown 未抬起时“宁可跳过一拍”——
// 28 CPS 时抬起定时 24~35ms 与点击间隔 36ms 几乎串联，主线程稍忙即连环跳拍。
// 新策略：点击时刻到达就先把上一击抬起（强制结束合成按下），再发下一击；会话永不因互斥跳拍。
- (void)fireClickForButton:(CalenorClickerButtonView *)b {
    if (_syntheticDown) {
        [self endSyntheticTouchImmediately]; // 强制抬起上一击（同步补抬起，不丢拍不叠加手指）
    }
    UIWindow *game = mainAppWindow();
    if (!game || !_canvas.superview || _canvas.hidden || _suppressed || ![self masterEnabled]) {
        sACFailReason = ![self masterEnabled] ? 1 : 2; // 1=总开关关 2=无游戏窗/画布隐藏/被抑制
        [self stopPressIfNeeded];
        return;
    }
    CGRect sb = CalenorScreenBounds(_window);
    if (game.bounds.size.width < 16.0 || game.bounds.size.height < 16.0 || sb.size.width < 16.0 || sb.size.height < 16.0) {
        sACFailReason = 2;
        return;
    }

    // [修复-AC] convertPoint 必须传自身 bounds 中心；旧版传 b.center（父视图坐标），坐标会随按钮位置再次偏移。
    CGPoint localCenter = CGPointMake(CGRectGetMidX(b.bounds), CGRectGetMidY(b.bounds));
    CGPoint absolute = [b convertPoint:localCenter toView:nil];
    absolute.x = MAX(1.0, MIN(sb.size.width - 1.0, absolute.x));
    absolute.y = MAX(1.0, MIN(sb.size.height - 1.0, absolute.y));
    CGPoint normalized = CGPointMake(absolute.x / sb.size.width, absolute.y / sb.size.height);
    // [修复-AC] 每次按下分配新标识，抬起沿用同一标识；不要复用按钮序号。
    static uint32_t sCalenorNextSyntheticIdentifier = 1000u;
    sCalenorNextSyntheticIdentifier += 1u;
    if (sCalenorNextSyntheticIdentifier == 0u) sCalenorNextSyntheticIdentifier = 1u;
    uint32_t ident = sCalenorNextSyntheticIdentifier;

    // [r6] 穿透门逐击开关：提交前打开，抬起提交后 8ms 带代次守卫关闭。
    // 逐击关闭让会话间隙里按钮恢复可按（点按即停/重新跟踪）；代次守卫保证
    // 关闭瞬间若新点击已提交则不关门；残余竞态由“非真实手指不计”兜底。
    sCalenorHidPass = YES;
    sCalenorGateGen += 1;
    CFTimeInterval submitT0 = CACurrentMediaTime(); // r6v2：连点合成提交耗时（性能日志分位）
    BOOL submitted = [[CalenorInputInjector shared] submitPhase:CalenorInjectedTouchPhaseBegan
                                             absolutePoint:absolute
                                           normalizedPoint:normalized
                                                identifier:ident
                                                gameWindow:game];
    [[CalenorPerfLog shared] recordClickSubmitCost:(CACurrentMediaTime() - submitT0)];
    if (!submitted) {
        sCalenorHidPass = NO;
        sACFailReason = 3; // HID 提交失败（看注入器 backendName/lastError）
        [self stopPressIfNeeded];
        [self yxSynthFailToastOnce];
        return;
    }

    // R20 P0 第六轮：记录一次成功提交，供最近 1 秒提交计数自检（仅取证，不改节奏/相位）。
    if (!sACCommitTimes) sACCommitTimes = [NSMutableArray array];
    CFTimeInterval commitNow = CACurrentMediaTime();
    [sACCommitTimes addObject:@(commitNow)];
    while (sACCommitTimes.count > 0 && commitNow - [sACCommitTimes.firstObject doubleValue] > 1.0) {
        [sACCommitTimes removeObjectAtIndex:0];
    }

    _syntheticDown = YES;
    _syntheticIdentifier = ident;
    _syntheticAbsolutePoint = absolute;
    _syntheticNormalizedPoint = normalized;
    _syntheticGameWindow = game;
    // [修复-r4] 网格拍数推进：本击对应 anchor + n*base；迟到追赶时不重置网格（保持绝对节奏）。
    _gridTicks += 1;
    // [r6] 记录按下时刻；抬起由 CADisplayLink 帧回调在 ≥12ms 的下一帧边界统一提交
    //（替代独立 NSTimer：少一条主线程定时器链，且与发拍同帧源，节奏不再串联漂移）。
    _synthDownTime = CACurrentMediaTime();
}

// [r6] 快速点按穿透实现：把短点按钮的一次"按下→抬起"转投给游戏。
// 用途：背包/游戏设置界面与按钮重叠时，短点=正常点游戏 UI；长按=连点（互不干扰）。
- (void)synthesizeTapAtButton:(CalenorClickerButtonView *)b {
    if (_activeButton || _syntheticDown) return; // 会话进行中不转投
    UIWindow *game = mainAppWindow();
    if (!game || !_canvas.superview || _canvas.hidden || _suppressed || ![self masterEnabled]) return;
    if (_temporarilyHidden) return; // 手动/界面隐藏期间按钮不可见，不转投
    CGRect sb = CalenorScreenBounds(_window);
    if (game.bounds.size.width < 16.0 || game.bounds.size.height < 16.0 || sb.size.width < 16.0 || sb.size.height < 16.0) return;

    CGPoint localCenter = CGPointMake(CGRectGetMidX(b.bounds), CGRectGetMidY(b.bounds));
    CGPoint absolute = [b convertPoint:localCenter toView:nil];
    absolute.x = MAX(1.0, MIN(sb.size.width - 1.0, absolute.x));
    absolute.y = MAX(1.0, MIN(sb.size.height - 1.0, absolute.y));
    CGPoint normalized = CGPointMake(absolute.x / sb.size.width, absolute.y / sb.size.height);

    static uint32_t sCalenorNextTapIdent = 900000u; // 独立号段，不与连点击的 1000+ 冲突
    sCalenorNextTapIdent += 1u;
    if (sCalenorNextTapIdent >= 950000u) sCalenorNextTapIdent = 900001u;
    uint32_t ident = sCalenorNextTapIdent;

    sCalenorHidPass = YES;
    sCalenorGateGen += 1;
    BOOL down = [[CalenorInputInjector shared] submitPhase:CalenorInjectedTouchPhaseBegan
                                          absolutePoint:absolute
                                        normalizedPoint:normalized
                                             identifier:ident
                                             gameWindow:game];
    if (down) {
        [[CalenorInputInjector shared] submitPhase:CalenorInjectedTouchPhaseEnded
                                 absolutePoint:absolute
                               normalizedPoint:normalized
                                    identifier:ident
                                    gameWindow:game];
    }
    uint64_t gen = sCalenorGateGen;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.008 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (sCalenorGateGen == gen && self->_activeButton == nil) sCalenorHidPass = NO;
    });
}

- (void)yxSynthFailToastOnce {
    static BOOL warned = NO;
    if (warned) return;
    warned = YES;
    CalenorACTrace(@"synth fail");
    [CalenorToastView showToast:@"连点投递在当前系统不可用 已停止 请反馈 iOS 版本" isError:YES];
}

#pragma mark 总开关（v1.9.8：A/B 排查 + 产品功能）

- (BOOL)sustainMode {
    return [[CalenorConfig shared] boolForKey:@"ac_sustain_mode" default:NO];
}
- (void)setSustainMode:(BOOL)on {
    [self stopPressIfNeeded];
    [[CalenorConfig shared] setObject:@(on) forKey:@"ac_sustain_mode"];
    [[CalenorConfig shared] saveNow];
}

- (BOOL)masterEnabled {
    return [[CalenorConfig shared] boolForKey:@"ac_enabled" default:YES];
}

- (void)setMasterEnabled:(BOOL)on {
    [[CalenorConfig shared] setObject:@(on) forKey:@"ac_enabled"];
    [[CalenorConfig shared] saveNow];
    if (on) {
        if ([self.class savedButtonDicts].count > 0) {
            [self ensureWindow];
            [self rebuildButtonsFromConfig];
            [self refreshWindowHidden];
            CalenorACTrace(@"master on");
        }
    } else {
        [self stopPressIfNeeded];
        [_editBar hide];
        _editBar = nil;
        _editIdx = 0;
        for (CalenorClickerButtonView *b in _buttons) b.editing = NO; // 先停活动手势再拆窗
        _window.hidden = YES;
        _window.canvas = nil;
        [_canvas removeFromSuperview];
        _window = nil;
        _canvas = nil; // 只拆插件画布，配置保留
        [_buttons removeAllObjects];
        CalenorACTrace(@"master off");
    }
}

// v1.9.19-r4 售卖版清理：应用内诊断报告（含①~⑥计数、输入后端、trace 回显）整段移除。

- (void)dealloc {
    // 观察者卸载兜底：单例常驻通常不触发，但 dylib 卸载/对象回收路径下避免悬空通知。
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [_link invalidate];
    _link = nil;
}

@end
