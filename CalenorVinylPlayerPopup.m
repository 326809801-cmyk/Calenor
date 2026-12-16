// CalenorVinylPlayerPopup.m — v1.9.3 黑胶唱片播放整页（网易云播放页布局复刻）
// 面板尺寸：iPad 横屏与音乐工作台/HUD 设置共用 CalenorTheme 音乐 frame；手机保持原规则。
// 布局：
//   顶栏：← 回退（回音乐面板）+ 模式 chip（队列来源，点击进私人漫游设置页）
//   宽屏：左黑胶区（唱片+唱针+中心封面旋转+旋转开关）｜右歌词区（专辑信息+逐行歌词当前行高亮自动滚动）
//   窄屏：竖向堆叠（唱片→歌词）
//   底栏：歌名+VIP+歌手｜进度滑杆+时间｜上一首/播放/下一首｜音质｜音量
// 导航链：音乐面板 → 黑胶页 → 私人漫游设置（右上角←返回黑胶）。
// 统一视觉：毛玻璃（CalenorTheme applyGlassToPanel）+ 自定义背景（panel_bg.jpg + panel_bg_on）。
// 性能红线：关窗即停观察者；进度只由播放状态源驱动；旋转仅在播放态变化时启停；
// 歌词标签仅换歌重建、换行只重着色两行+滚动一次；不 makeKey；窗建即清 iOS26 系统穿越手势。
#import "CalenorVinylPlayerPopup.h"
#import "CalenorPerfLog.h" // r6v2：分段性能上报
#import "CalenorPlaybackStore.h"
#import "CalenorPlayerEngine.h"
#import "CalenorTheme.h"
#import "CalenorConfig.h"
#import "CalenorOverlay.h"
#import "CalenorMusicWorkbench.h" // 漫游模式引擎（roamCoreModes/roamSceneModes/roamModeDesc/launchRoamMode）
#import "CalenorMusicAuth.h"       // hasSession（漫游设置登录门槛）
#import "CalenorMenuPanel.h"       // isShowing/show/setMusicMode（回退链）
#import "CalenorConsoleUI.h"       // switchToPage（回退落到音乐页）
#import <MediaPlayer/MediaPlayer.h>
#import <ImageIO/ImageIO.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <math.h>

static BOOL CalenorLyricLinesEqual(NSArray *a, NSArray *b) {
    if (a == b) return YES;
    if (!a || !b || a.count != b.count) return NO;
    id af = a.firstObject, bf = b.firstObject;
    id al = a.lastObject, bl = b.lastObject;
    NSString *ak = [NSString stringWithFormat:@"%@|%@", af[@"t"] ?: @"", af[@"s"] ?: @""];
    NSString *bk = [NSString stringWithFormat:@"%@|%@", bf[@"t"] ?: @"", bf[@"s"] ?: @""];
    NSString *ak2 = [NSString stringWithFormat:@"%@|%@", al[@"t"] ?: @"", al[@"s"] ?: @""];
    NSString *bk2 = [NSString stringWithFormat:@"%@|%@", bl[@"t"] ?: @"", bl[@"s"] ?: @""];
    return [ak isEqualToString:bk] && [ak2 isEqualToString:bk2];
}

static NSURLSession *CalenorVinylCoverSession(void) {
    static NSURLSession *session = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.timeoutIntervalForRequest = 15.0;
        cfg.timeoutIntervalForResource = 20.0;
        cfg.URLCache = nil;
        session = [NSURLSession sessionWithConfiguration:cfg];
    });
    return session;
}

static dispatch_queue_t CalenorVinylCoverDecodeQueue(void) {
    static dispatch_queue_t queue = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ queue = dispatch_queue_create("com.calenor.vinyl.cover.decode", DISPATCH_QUEUE_SERIAL); });
    return queue;
}

static UIImage *CalenorVinylDecodeThumbnail(NSData *data, CGFloat pointSize) {
    if (!data.length) return nil;
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!source) return [UIImage imageWithData:data];
    size_t pixel = (size_t)MAX(32.0, pointSize * 2.0);
    NSDictionary *options = @{
        (id)kCGImageSourceCreateThumbnailFromImageIfAbsent: (id)kCFBooleanTrue,
        (id)kCGImageSourceCreateThumbnailFromImageAlways: (id)kCFBooleanTrue,
        (id)kCGImageSourceShouldCacheImmediately: (id)kCFBooleanTrue,
        (id)kCGImageSourceThumbnailMaxPixelSize: @(pixel)
    };
    CGImageRef cg = CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)options);
    UIImage *image = cg ? [UIImage imageWithCGImage:cg scale:2.0 orientation:UIImageOrientationUp] : [UIImage imageWithData:data];
    if (cg) CFRelease(cg);
    CFRelease(source);
    return image;
}

// 弹窗窗级：主面板(2030)/球(2050)/面板飘雪(2060)之上、系统弹层之下
#define kCalenorVinylWindowLevel ((UIWindowLevel)(UIWindowLevelAlert + 150.0))
#define kCalenorVinylBgTag 0x6199 // r14：改独立 tag（0x6103 与主题顶部高光冲突，会被误删）

@interface CalenorToastView : UIView
+ (void)showToast:(NSString *)message isError:(BOOL)isError;
@end

// v1.9.4：音质档位扩展为 5 档（标准/极高/无损/Hi-Res/母带全景声）。
// 地址由服务端按账号权益下发：无权益档位服务端自动降档或拒绝（如实提示），不做任何越权。
static NSArray<NSString *> *CalenorVinylQualityKeys(void) {
    return @[@"standard", @"exhigh", @"lossless", @"hires", @"jymaster"];
}
static NSArray<NSString *> *CalenorVinylQualityNames(void) {
    return @[@"标准", @"极高", @"无损", @"Hi-Res", @"母带全景声"];
}
static NSString *CalenorVinylQualityFromConfig(void) {
    NSString *q = [[CalenorConfig shared] objectForKey:@"music_quality" default:@"standard"];
    return [CalenorVinylQualityKeys() containsObject:q] ? q : @"standard";
}

// 整窗穿透，仅页面卡片区域接收触摸，其余透传给下层（面板/游戏）
@interface CalenorVinylWindow : UIWindow
@property (nonatomic, weak) UIView *hitTarget;
@end
@implementation CalenorVinylWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *t = self.hitTarget;
    if (t && !t.hidden && t.alpha > 0.01 && t.superview == self.rootViewController.view) {
        CGPoint p = [self convertPoint:point toView:t];
        if ([t pointInside:p withEvent:event]) return [super hitTest:point withEvent:event];
    }
    return nil;
}
@end

@interface CalenorVinylPlayerPopup () <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong, nullable) CalenorVinylWindow *window;
@property (nonatomic, strong, nullable) UIView *card;
// 顶栏
@property (nonatomic, strong, nullable) UIButton *backBtn;
@property (nonatomic, strong, nullable) UIButton *chipBtn;
// 左区（唱片）
@property (nonatomic, strong, nullable) UIView *leftPane;
@property (nonatomic, strong, nullable) UIView *discBox;
@property (nonatomic, strong, nullable) UIImageView *coverImg;
@property (nonatomic, strong, nullable) UIView *tonearm;
@property (nonatomic, strong, nullable) UIButton *spinBtn;
@property (nonatomic, assign) CGFloat lastDiscD;
// 右区（信息+歌词）
@property (nonatomic, strong, nullable) UIView *rightPane;
@property (nonatomic, strong, nullable) UILabel *infoLabel;
@property (nonatomic, strong, nullable) UIScrollView *lyricScroll;
@property (nonatomic, copy) NSArray<UILabel *> *lyricLabels;
// 底栏
@property (nonatomic, strong, nullable) UILabel *titleLabel;
@property (nonatomic, strong, nullable) UILabel *vipTag;
@property (nonatomic, strong, nullable) UILabel *artistLabel;
@property (nonatomic, strong, nullable) UISlider *progress;
@property (nonatomic, strong, nullable) UILabel *timeCur;
@property (nonatomic, strong, nullable) UILabel *timeTot;
@property (nonatomic, strong, nullable) UIButton *prevBtn;
@property (nonatomic, strong, nullable) UIButton *playBtn;
@property (nonatomic, strong, nullable) UIButton *nextBtn;
@property (nonatomic, strong, nullable) UIButton *lyricBtn;
@property (nonatomic, assign) BOOL lyricHidden;
@property (nonatomic, strong, nullable) UIButton *qualityBtn;
@property (nonatomic, strong, nullable) UIButton *soundBtn;
// [新增-AUDIO] 独立音质/音效面板（默认隐藏，避免主播放页堆满控件）
@property (nonatomic, strong, nullable) UIView *soundPanel;
@property (nonatomic, strong, nullable) UIScrollView *soundScroll;
@property (nonatomic, strong, nullable) UILabel *streamInfoLabel;
@property (nonatomic, strong, nullable) UISegmentedControl *presetControl;
@property (nonatomic, strong, nullable) UISwitch *spatialSwitch;
@property (nonatomic, strong, nullable) UISegmentedControl *environmentControl;
@property (nonatomic, strong, nullable) UISlider *spatialStrengthSlider;
@property (nonatomic, strong, nullable) UILabel *spatialStrengthLabel;
// v1.9.12：自定义音乐音量条（只调 Calenor 音乐，绝不碰系统音量）——原 MPVolumeView 是系统音量控件
@property (nonatomic, strong, nullable) UIImageView *volIcon;
@property (nonatomic, strong, nullable) UISlider *volSlider;
// v1.9.12：全量刷新脏检查缓存
@property (nonatomic, assign) long long lastRTrackId;
@property (nonatomic, assign) NSInteger lastRState;
@property (nonatomic, assign) NSInteger lastRIndex;
@property (nonatomic, strong, nullable) NSArray *lastRLines;
@property (nonatomic, copy, nullable) NSString *lastRCover;
@property (nonatomic, assign) NSTimeInterval lastRTime;
// 私人漫游设置子页
@property (nonatomic, strong, nullable) UIView *roamPage;
@property (nonatomic, strong, nullable) UIScrollView *roamScroll;
@property (nonatomic, strong, nullable) UILabel *roamTitleLabel;
// R32B：漫游接口探测结果面板
@property (nonatomic, copy) NSArray<NSDictionary *> *roamProbeRows;
@property (nonatomic, strong, nullable) UITableView *roamProbeTable;
@property (nonatomic, strong, nullable) UIView *roamProbeOverlay;
// 状态（进度由 CalenorPlaybackStore 的 0.25s 通知驱动，不再重复轮询）
@property (nonatomic, assign) BOOL seeking;
// r7：可见状态锁 + 在途封面任务（关闭弹窗即取消并释放，杜绝后台下载与解码残留）
@property (nonatomic, assign) BOOL visible;
@property (nonatomic, strong, nullable) NSURLSessionDataTask *coverTask;
@property (nonatomic, copy, nullable) NSString *loadedCoverURL;
@property (nonatomic, assign) NSUInteger coverGeneration;
@property (nonatomic, assign) long long lastLyricTrackId;
@property (nonatomic, assign) NSInteger lastLyricIndex;
@property (nonatomic, copy, nullable) NSArray *lastLyricLines;
// [r8-perf] 以下为纯本地微调缓存，不改变任何显示结果，只消除重复重建/重复赋值
@property (nonatomic, strong, nullable) NSMutableArray<UILabel *> *lyricPool; // 歌词标签池（复用，不再整批销毁重建）
@property (nonatomic, assign) BOOL tonearmPoseValid;                          // 唱针姿态是否已落地
@property (nonatomic, assign) BOOL tonearmPlaying;                            // 上次落地时的播放态
@property (nonatomic, assign) NSInteger lastCurSec;                           // 进度文本已显示的整秒（秒级去重）
@property (nonatomic, assign) NSInteger lastTotSec;                           // 总时长文本已显示的整秒
@property (nonatomic, copy, nullable) NSString *lastInfoAlbum;                // 底栏信息行上次的专辑
@property (nonatomic, copy, nullable) NSString *lastInfoArtist;               // 底栏信息行上次的歌手
// [r12-perf] 通知合并：PlaybackStore 每 0.25s 推一次（4Hz），旧实现每次都在通知回调里同步跑完
// 整条 refreshAll（含滑块赋值/歌词滚动动画/布局），同一帧里叠加多次；改为"挂起一次、下个 runloop 合并执行"。
@property (nonatomic, assign) BOOL refreshPending;
// r16：进度条上限（总时长）缓存。UISlider 的 maximumValue 每次赋值都会让滑块内部重新算
// 可用轨道长度/thumb 位置并触发一次布局；旧实现 refreshAll 里无条件赋值，播放中每次换行都白做一次。
@property (nonatomic, assign) float lastRDuration;
@end

@implementation CalenorVinylPlayerPopup

+ (instancetype)shared {
    static CalenorVinylPlayerPopup *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[CalenorVinylPlayerPopup alloc] init]; });
    return s;
}

- (BOOL)isShowing { return _visible && _window && !_window.hidden; }

- (NSString *)layoutMode {
    if (!_card) return @"none";
    return (_card.bounds.size.width >= 700.0 && _card.bounds.size.height >= 430.0) ? @"wide" : @"narrow";
}

- (NSInteger)lyricLinesVisible { return (NSInteger)_lyricLabels.count; }

#pragma mark - 构建窗与页面

- (void)ensureWindow {
    if (_window) return;
    CGRect b = CalenorScreenBounds(nil);
    UIWindowScene *scene = CalenorActiveWindowScene();
    if (scene) _window = [[CalenorVinylWindow alloc] initWithWindowScene:scene];
    else       _window = [[CalenorVinylWindow alloc] initWithFrame:b];
    _window.frame = b;
    _window.windowLevel = kCalenorVinylWindowLevel;
    _window.backgroundColor = [UIColor clearColor];
    CalenorNeuterWindowGates(_window); // v1.9.2.1 触控修复：清 iOS26 系统穿越手势，杜绝弹窗开着时游戏/面板触摸被吞
    UIViewController *vc = [UIViewController new];
    vc.view.backgroundColor = [UIColor clearColor];
    _window.rootViewController = vc;
    [self buildPageInBounds:b];
}

// R10：黑胶页与音乐工作台/HUD 设置共用唯一 frame API；手机继续走原 pageFrame 规则。
- (CGRect)pageFrameInBounds:(CGRect)b {
    if ([UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad && b.size.width > b.size.height) {
        return [CalenorMenuPanel homeCardFrameForBounds:b]; // -37 J1：黑胶页与音乐工作台同控制台卡片 frame
    }
    UIEdgeInsets sa = UIEdgeInsetsZero;
    if (@available(iOS 11.0, *)) { sa = _window.safeAreaInsets; }
    const CGFloat pad = 10.0;
    CGRect avail = UIEdgeInsetsInsetRect(b, UIEdgeInsetsMake(MAX(sa.top, pad),
                                                              MAX(sa.left, pad),
                                                              MAX(sa.bottom, pad),
                                                              MAX(sa.right, pad)));
    CGFloat mw = MIN(avail.size.width * 0.96, 1340.0);
    CGFloat mh = MIN(avail.size.height * 0.92, 1000.0);
    mw = MIN(mw, avail.size.width);
    mh = MIN(mh, avail.size.height);
    return CGRectMake(CGRectGetMidX(avail) - mw / 2.0, CGRectGetMidY(avail) - mh / 2.0, mw, mh);
}

- (void)buildPageInBounds:(CGRect)b {
    CGRect f = [self pageFrameInBounds:b];
    BOOL r10 = [UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad && b.size.width > b.size.height;
    CGFloat radius = r10 ? [CalenorMenuPanel homeCardRadiusForBounds:b] : 16.0; // -37 J2
    UIView *card = [[UIView alloc] initWithFrame:f];
    card.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin |
                            UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin;
    card.layer.cornerRadius = radius;
    card.layer.masksToBounds = YES; // r20-fix：子视图（唱针/唱片光环/封面）在圆角处会溢出卡片 → “穿模”直接来源于此
    if ([card.layer respondsToSelector:@selector(setCornerCurve:)]) card.layer.cornerCurve = kCACornerCurveContinuous;
    [[CalenorTheme shared] applyGlassToPanel:card]; // 毛玻璃（统一开关）
    [self applyCustomBackgroundTo:card];        // 自定义背景（panel_bg_on）
    [_window.rootViewController.view addSubview:card];
    _card = card;
    _window.hitTarget = card;

    // 点击卡片外关闭（保留旧习惯；主出口为 ← 回退）
    UITapGestureRecognizer *outside = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(outsideTapped:)];
    [_window.rootViewController.view addGestureRecognizer:outside];

    // —— 顶栏 ——
    _backBtn = [UIButton buttonWithType:UIButtonTypeCustom];
    _backBtn.frame = CGRectMake(12, 8, 34, 30);
    _backBtn.layer.cornerRadius = 11;
    _backBtn.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.06];
    _backBtn.tintColor = CalenorTheme.labelColor;
    [_backBtn setImage:[UIImage systemImageNamed:@"chevron.left"] forState:UIControlStateNormal];
    _backBtn.imageEdgeInsets = UIEdgeInsetsMake(0, -4, 0, 0);
    [_backBtn addTarget:self action:@selector(backTapped) forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:_backBtn];

    _chipBtn = [UIButton buttonWithType:UIButtonTypeCustom];
    _chipBtn.layer.cornerRadius = 11;
    if ([_chipBtn.layer respondsToSelector:@selector(setCornerCurve:)]) _chipBtn.layer.cornerCurve = kCACornerCurveContinuous;
    _chipBtn.backgroundColor = [[CalenorTheme shared] accentSoftColor];
    _chipBtn.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    [_chipBtn setTitleColor:[[CalenorTheme shared] accentColor] forState:UIControlStateNormal];
    [_chipBtn setTitle:@"正在播放" forState:UIControlStateNormal];
    [_chipBtn addTarget:self action:@selector(chipTapped) forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:_chipBtn];

    // —— 左区：黑胶唱片 ——
    _leftPane = [[UIView alloc] initWithFrame:CGRectZero];
    _leftPane.userInteractionEnabled = YES;
    [card addSubview:_leftPane];

    _discBox = [[UIView alloc] initWithFrame:CGRectZero];
    _discBox.userInteractionEnabled = NO;
    _discBox.backgroundColor = [UIColor colorWithWhite:0.10 alpha:0.97]; // 唱片黑
    _discBox.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.18].CGColor;
    _discBox.layer.borderWidth = 1.0;
    [_leftPane addSubview:_discBox];

    _coverImg = [[UIImageView alloc] initWithFrame:CGRectZero];
    _coverImg.contentMode = UIViewContentModeScaleAspectFill;
    _coverImg.clipsToBounds = YES;
    _coverImg.backgroundColor = [[CalenorTheme shared] accentSoftColor];
    _coverImg.image = [UIImage systemImageNamed:@"music.note"];
    _coverImg.tintColor = CalenorTheme.tertiaryLabelColor;
    [_discBox addSubview:_coverImg];

    // 唱针（支点圆 + 针臂，播放搭上唱片/暂停抬起）
    _tonearm = [[UIView alloc] initWithFrame:CGRectZero];
    _tonearmPoseValid = NO; // [r8-perf] 新唱针视图：姿态缓存作废，首次刷新必落地
    _tonearm.userInteractionEnabled = NO;
    UIView *hub = [[UIView alloc] initWithFrame:CGRectZero];
    hub.backgroundColor = [UIColor colorWithWhite:0.85 alpha:0.9];
    hub.layer.cornerRadius = 9.0;
    hub.tag = 0x6201;
    [_tonearm addSubview:hub];
    UIView *stick = [[UIView alloc] initWithFrame:CGRectZero];
    stick.backgroundColor = [UIColor colorWithWhite:0.80 alpha:0.85];
    stick.layer.cornerRadius = 2.5;
    stick.tag = 0x6202;
    [_tonearm addSubview:stick];
    [_leftPane addSubview:_tonearm];

    _spinBtn = [UIButton buttonWithType:UIButtonTypeCustom];
    _spinBtn.layer.cornerRadius = 13;
    _spinBtn.backgroundColor = [UIColor colorWithWhite:1 alpha:0.14];
    _spinBtn.titleLabel.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightSemibold];
    [_spinBtn setTitleColor:CalenorTheme.labelColor forState:UIControlStateNormal];
    [self refreshSpinTitle];
    [_spinBtn addTarget:self action:@selector(spinToggled) forControlEvents:UIControlEventTouchUpInside];
    [_leftPane addSubview:_spinBtn];

    // —— 右区：专辑信息 + 歌词 ——
    _rightPane = [[UIView alloc] initWithFrame:CGRectZero];
    [card addSubview:_rightPane];

    _infoLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _infoLabel.font = [UIFont systemFontOfSize:12];
    _infoLabel.textColor = CalenorTheme.secondaryLabelColor;
    _infoLabel.text = @" ";
    [_rightPane addSubview:_infoLabel];

    _lyricScroll = [[UIScrollView alloc] initWithFrame:CGRectZero];
    _lyricScroll.showsVerticalScrollIndicator = NO;
    _lyricScroll.backgroundColor = UIColor.clearColor;
    [_rightPane addSubview:_lyricScroll];

    // —— 底栏 ——
    _titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    _titleLabel.textColor = CalenorTheme.labelColor;
    _titleLabel.text = @"未在播放";
    [card addSubview:_titleLabel];

    _vipTag = [[UILabel alloc] initWithFrame:CGRectZero];
    _vipTag.text = @"VIP";
    _vipTag.font = [UIFont systemFontOfSize:9 weight:UIFontWeightBold];
    _vipTag.textColor = UIColor.whiteColor;
    _vipTag.textAlignment = NSTextAlignmentCenter;
    _vipTag.backgroundColor = [UIColor colorWithRed:0.85 green:0.45 blue:0.10 alpha:1.0];
    _vipTag.layer.cornerRadius = 4.0;
    _vipTag.layer.masksToBounds = YES;
    _vipTag.hidden = YES;
    [card addSubview:_vipTag];

    _artistLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _artistLabel.font = [UIFont systemFontOfSize:12];
    _artistLabel.textColor = CalenorTheme.secondaryLabelColor;
    _artistLabel.text = @" ";
    [card addSubview:_artistLabel];

    _progress = [[UISlider alloc] initWithFrame:CGRectZero];
    _progress.minimumTrackTintColor = [[CalenorTheme shared] accentColor];
    _progress.maximumTrackTintColor = [UIColor colorWithWhite:0 alpha:0.12];
    [_progress addTarget:self action:@selector(seekBegan) forControlEvents:UIControlEventTouchDown];
    [_progress addTarget:self action:@selector(seekChanged:) forControlEvents:UIControlEventValueChanged];
    [_progress addTarget:self action:@selector(seekEnded:)
        forControlEvents:(UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel)];
    [card addSubview:_progress];
    _timeCur = [[UILabel alloc] initWithFrame:CGRectZero];
    _timeTot = [[UILabel alloc] initWithFrame:CGRectZero];
    _lastCurSec = NSIntegerMin; // [r8-perf] 哨兵值：首次刷新必写文本
    _lastTotSec = NSIntegerMin;
    for (UILabel *t in @[_timeCur, _timeTot]) {
        t.font = [UIFont monospacedDigitSystemFontOfSize:10 weight:UIFontWeightRegular];
        t.textColor = CalenorTheme.tertiaryLabelColor;
        [card addSubview:t];
    }
    _timeCur.text = @"0:00"; _timeTot.text = @"0:00";

    _prevBtn = [self ctlButton:@"backward.fill" action:@selector(prevTapped)];
    _playBtn = [self ctlButton:@"play.fill" action:@selector(playPauseTapped)];
    _playBtn.layer.cornerRadius = 16.0;
    _nextBtn = [self ctlButton:@"forward.fill" action:@selector(nextTapped)];
    // C3 台账：中间组含「切换歌词」键（显示/隐藏本页右列歌词），保留播放/暂停与切歌核心。
    _lyricBtn = [self ctlButton:@"quote.bubble" action:@selector(lyricToggleTapped)];
    _lyricBtn.hidden = YES;

    _qualityBtn = [UIButton buttonWithType:UIButtonTypeCustom];
    _qualityBtn.layer.cornerRadius = 11;
    _qualityBtn.backgroundColor = [UIColor colorWithWhite:1 alpha:0.14];
    _qualityBtn.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    [_qualityBtn setTitleColor:[[CalenorTheme shared] accentColor] forState:UIControlStateNormal];
    [self refreshQualityTitle];
    [_qualityBtn addTarget:self action:@selector(qualityTapped) forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:_qualityBtn];

    _soundBtn = [UIButton buttonWithType:UIButtonTypeCustom]; // [新增-AUDIO] 真实 DSP 入口
    _soundBtn.layer.cornerRadius = 11;
    _soundBtn.backgroundColor = [UIColor colorWithWhite:1 alpha:0.14];
    _soundBtn.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    [_soundBtn setTitle:@"音效" forState:UIControlStateNormal];
    [_soundBtn setTitleColor:[[CalenorTheme shared] accentColor] forState:UIControlStateNormal];
    [_soundBtn addTarget:self action:@selector(soundTapped) forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:_soundBtn];

    // v1.9.12：音量条 = 扬声器图标 + 滑杆，只写 AVPlayer.volume（音乐独立音量）
    _volIcon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"speaker.fill"]];
    _volIcon.tintColor = [UIColor colorWithWhite:1 alpha:0.55];
    _volIcon.contentMode = UIViewContentModeScaleAspectFit;
    [card addSubview:_volIcon];

    _volSlider = [[UISlider alloc] init];
    _volSlider.minimumTrackTintColor = [[CalenorTheme shared] accentColor];
    _volSlider.maximumTrackTintColor = [UIColor colorWithWhite:1 alpha:0.16];
    _volSlider.minimumValue = 0.0;
    _volSlider.maximumValue = 1.0;
    _volSlider.value = [[CalenorPlayerEngine shared] musicVolume];
    [_volSlider addTarget:self action:@selector(volChanged:) forControlEvents:UIControlEventValueChanged];
    [card addSubview:_volSlider];

    [self layoutPage];
}

// v1.9.12：只调音乐独立音量（AVPlayer.volume），系统/设备音量不参与
- (void)volChanged:(UISlider *)sl {
    [[CalenorPlayerEngine shared] setMusicVolume:sl.value]; // [修复-UI] 拖动中连续试听，内部平衡曲线实时生效
    NSString *symbol = sl.value <= 0.001 ? @"speaker.slash.fill" : (sl.value < 0.45 ? @"speaker.wave.1.fill" : @"speaker.wave.2.fill");
    _volIcon.image = [UIImage systemImageNamed:symbol];
}

// [重构-VINYL] 网易云式宽屏双栏 + 手机纵向布局；顶部只保留导航与音质/音效入口。
- (void)layoutPage {
    if (!_card) return;
    CGFloat W = _card.bounds.size.width, H = _card.bounds.size.height;
    BOOL wide = (W >= 700.0 && H >= 430.0);
    CGFloat topH = 58.0;
    CGFloat botH = wide ? 148.0 : 118.0;

    _backBtn.frame = CGRectMake(12, 12, 42, 34);
    _qualityBtn.frame = CGRectMake(W - 224, 14, 102, 30);
    _soundBtn.frame = CGRectMake(W - 114, 14, 94, 30);
    _chipBtn.frame = CGRectMake(62, 15, MAX(80.0, W - 306.0), 28);
    if (!wide) {
        // C1：手机端顶部模式条上压、字号变小；音质/音效 pill 同步收窄。
        _backBtn.frame = CGRectMake(12, 10, 38, 30);
        _chipBtn.frame = CGRectMake(58, 11, MAX(76.0, W - 58 - 210.0), 26);
        _chipBtn.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
        _qualityBtn.frame = CGRectMake(W - 206, 12, 96, 26);
        _soundBtn.frame = CGRectMake(W - 104, 12, 92, 26);
    }

    CGFloat cy = topH, ch = MAX(120.0, H - topH - botH);
    CGFloat D;
    BOOL padVinyl = ([UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad);
    if (wide) {
        CGFloat leftW = MIN(MAX(W * 0.44, 300.0), 520.0);
        _leftPane.frame = CGRectMake(0, cy, leftW, ch);
        CGFloat available = MIN(leftW * 0.82, ch * 0.72);
        D = padVinyl ? MAX(120.0, MIN(240.0, available)) : MIN(available, 140.0);
        _discBox.frame = CGRectMake((leftW - D) / 2.0, (ch - D) / 2.0 - 8.0, D, D);
        _spinBtn.frame = CGRectMake((leftW - 132.0) / 2.0, ch - 36.0, 132.0, 28.0);
        _rightPane.frame = CGRectMake(leftW, cy, W - leftW - 20.0, ch);
    } else {
        // C1–C7/F4 手机端：唱片左偏中、贴近左缘并微放大；歌词在唱片右侧（三句）；底栏左音量/中切换+暂停/右进度。
        // 注意：discBox/spinBtn/tonearm 都是 _leftPane 子视图，frame 坐标必须相对 leftPane（原点 y=cy），
        // 旧版误用绝对 discY，相对原点再叠一次 cy，把唱片与旋转键压进底栏、与音量滑条穿模。
        CGFloat padX = 18.0;
        const CGFloat spinH = 24.0, spinGap = 6.0;
        D = MIN(MIN(W * 0.40, ch * 0.66), 172.0);
        D = MAX(80.0, MIN(D, ch - spinH - spinGap - 8.0)); // 给旋转键留位，整组不越出中间区、不进底栏
        CGFloat discRelY = MAX(0.0, (ch - D - spinH - spinGap) / 2.0);
        _leftPane.frame = CGRectMake(0, cy, W, ch);
        _discBox.frame = CGRectMake(padX, discRelY, D, D);
        _spinBtn.frame = CGRectMake(padX + (D - 124.0) / 2.0, discRelY + D + spinGap, 124.0, spinH);
        CGFloat rx = padX + D + 14.0;
        _rightPane.frame = CGRectMake(rx, cy, W - rx - padX, ch);
    }
    _discBox.layer.cornerRadius = D / 2.0;
    CGFloat coverD = D * 0.38;
    _coverImg.frame = CGRectMake((D - coverD) / 2.0, (D - coverD) / 2.0, coverD, coverD);
    _coverImg.layer.cornerRadius = 10.0;

    if (fabs(D - _lastDiscD) > 0.5) {
        _lastDiscD = D;
        for (CALayer *l in [_discBox.layer.sublayers copy]) {
            if ([l isKindOfClass:[CAShapeLayer class]]) [l removeFromSuperlayer];
        }
        for (NSInteger i = 0; i < 6; i++) {
            CGFloat rr = D / 2.0 - 10.0 - (CGFloat)i * (D * 0.045);
            if (rr <= D * 0.26) break;
            CAShapeLayer *ring = [CAShapeLayer layer];
            ring.path = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(D / 2.0 - rr, D / 2.0 - rr, rr * 2.0, rr * 2.0)].CGPath;
            ring.strokeColor = [UIColor colorWithWhite:1 alpha:0.065 + 0.012 * i].CGColor;
            ring.fillColor = UIColor.clearColor.CGColor;
            ring.lineWidth = 0.8;
            [_discBox.layer addSublayer:ring];
        }
    }

    CGFloat tw = 26.0, th = D * 0.62;
    // r20-fix：窄屏（手机）把唱针起点钳到 pane 内，避免压住标题/返回键造成“穿模”观感
    CGFloat armY = CGRectGetMinY(_discBox.frame) - D * 0.08;
    if (!wide) armY = MAX(2.0, armY);
    _tonearm.frame = CGRectMake(CGRectGetMaxX(_discBox.frame) - D * 0.10, armY, tw, th);
    [_tonearm viewWithTag:0x6201].frame = CGRectMake(0, 0, 18, 18);
    [_tonearm viewWithTag:0x6202].frame = CGRectMake(11, 12, 5, th - 12.0);
    [self applyTonearmPoseAnimated:NO];

    if (wide) {
        _infoLabel.frame = CGRectMake(22, 10, _rightPane.bounds.size.width - 44, 20);
        _lyricScroll.frame = CGRectMake(0, 36, _rightPane.bounds.size.width,
                                        MAX(40.0, _rightPane.bounds.size.height - 36.0));
    } else {
        // 手机端右侧栏：标题/歌手占顶部，信息行次之，歌词三句区占剩余高度。
        _infoLabel.frame = CGRectMake(0, 48, _rightPane.bounds.size.width, 16);
        _lyricScroll.frame = CGRectMake(0, 68, _rightPane.bounds.size.width,
                                        MAX(40.0, _rightPane.bounds.size.height - 68.0));
    }

    CGFloat by = H - botH;
    _volIcon.hidden = NO;
    _volSlider.hidden = NO;
    if (wide) {
        _titleLabel.frame = CGRectMake(22, by + 4, W - 44, 23);
        _artistLabel.frame = CGRectMake(22, by + 29, W - 44, 18);
        _vipTag.frame = CGRectMake(W - 58, by + 8, 34, 16);
        _progress.frame = CGRectMake(68, by + 52, W - 136, 26);
        _timeCur.frame = CGRectMake(18, by + 58, 48, 15);
        _timeTot.frame = CGRectMake(W - 66, by + 58, 48, 15);
        _prevBtn.frame = CGRectMake(W / 2.0 - 100, by + 82, 44, 40);
        _playBtn.frame = CGRectMake(W / 2.0 - 26, by + 78, 52, 46);
        _nextBtn.frame = CGRectMake(W / 2.0 + 56, by + 82, 44, 40);
        _lyricBtn.hidden = YES; // 宽屏/平板中间组维持原三键，不新增入口
        _volIcon.frame = CGRectMake(22, by + 94, 17, 17);
        _volSlider.frame = CGRectMake(46, by + 86, MIN(190.0, W * 0.22), 32);
    } else {
        // C5：标题/歌手落右侧栏顶部（唱片右侧）。底栏三列：左音量 / 中切换歌词+切歌+暂停 / 右进度。
        CGFloat rx = 18.0 + D + 14.0;
        CGFloat rw = W - rx - 18.0;
        _titleLabel.frame = CGRectMake(rx, cy + 6.0, rw, 22);
        _artistLabel.frame = CGRectMake(rx, cy + 30.0, rw, 16);
        _vipTag.frame = CGRectMake(rx + rw - 34.0, cy + 8.0, 34, 16);

        // 中间组四键居中：切换歌词 / 上一首 / 播放暂停 / 下一首；键宽 40、播放 50、间距 10。
        _lyricBtn.hidden = NO;
        CGFloat cx = W / 2.0;
        _lyricBtn.frame = CGRectMake(cx - 100.0, by + 34.0, 40, 40);
        _prevBtn.frame = CGRectMake(cx - 50.0, by + 34.0, 40, 40);
        _playBtn.frame = CGRectMake(cx - 10.0, by + 30.0, 50, 46);
        _nextBtn.frame = CGRectMake(cx + 50.0, by + 34.0, 40, 40);

        _volIcon.frame = CGRectMake(16.0, by + 42.0, 17, 17);
        _volSlider.frame = CGRectMake(38.0, by + 34.0, 74.0, 30);

        _progress.frame = CGRectMake(W - 142.0, by + 42.0, 118.0, 26);
        _timeCur.frame = CGRectMake(W - 142.0, by + 20.0, 44, 14);
        _timeTot.frame = CGRectMake(W - 94.0, by + 20.0, 44, 14);
    }
    if (_soundPanel && !_soundPanel.hidden) {
        CGFloat pw = MIN(380.0, W - 24.0);
        _soundPanel.frame = CGRectMake(W - pw - 12, 54, pw, H - 66);
        [self layoutSoundPanel];
    }

    if (_lyricLabels.count > 0) {
        CalenorPlaybackStore *store = [CalenorPlaybackStore shared];
        _lastLyricTrackId = store.trackId;
        _lastLyricLines = [store.lyricLines copy];
        _lastLyricIndex = -1;
        [self rebuildLyricLines:store.lyricLines];
        [self highlightLyricIndex:store.lyricIndex];
        _lastLyricIndex = store.lyricIndex;
    }
}

// 照片位于玻璃下方，供系统材质采样。
- (void)positionCustomBackgroundIn:(UIView *)host {
    UIView *background = nil;
    UIView *glass = nil;
    for (UIView *view in host.subviews) {
        if (view.tag == kCalenorVinylBgTag) background = view;
        if (view.tag == 0x6101) glass = view;
    }
    if (!background) return;
    if (glass) [host insertSubview:background belowSubview:glass];
    else [host sendSubviewToBack:background];
}

- (void)applyCustomBackgroundTo:(UIView *)host {
    for (UIView *view in host.subviews) {
        if (view.tag == kCalenorVinylBgTag) [view removeFromSuperview];
    }
    NSString *bgPath = [[[CalenorConfig shared] configDir] stringByAppendingPathComponent:@"panel_bg.jpg"];
    BOOL bgOn = [[CalenorConfig shared] boolForKey:@"panel_bg_on" default:NO];
    if (!bgOn || ![[NSFileManager defaultManager] fileExistsAtPath:bgPath]) return;
    UIImageView *bgImg = [[UIImageView alloc] initWithFrame:host.bounds];
    bgImg.tag = kCalenorVinylBgTag;
    bgImg.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    bgImg.contentMode = UIViewContentModeScaleAspectFill;
    bgImg.layer.cornerRadius = host.layer.cornerRadius;
    bgImg.layer.masksToBounds = YES;
    bgImg.image = [UIImage imageWithContentsOfFile:bgPath];
    UIView *scrim = [[UIView alloc] initWithFrame:bgImg.bounds];
    scrim.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    // r14：遮罩深度与主面板共用 panel_bg_scrim（默认 0.42），自定义背景上保证文字可读
    CGFloat scrimA = [[CalenorConfig shared] floatForKey:@"panel_bg_scrim" default:0.42];
    scrimA = MAX(0.0, MIN(0.85, scrimA));
    scrim.backgroundColor = [UIColor colorWithWhite:0 alpha:scrimA];
    [bgImg addSubview:scrim];
    [host insertSubview:bgImg atIndex:0];
    [self positionCustomBackgroundIn:host];
}

- (void)reloadGlassAppearance {
    CalenorTheme *theme = [CalenorTheme shared];
    [theme applyGlassToPanel:_card];
    [theme applyGlassToPanel:_roamPage];
    [theme applyGlassToPanel:_soundPanel];
    [self positionCustomBackgroundIn:_card];
    [self positionCustomBackgroundIn:_roamPage];
}

// v1.9.10：面板背景开关变化时同步刷新黑胶页（旧实现只在建页时铺一次，关掉开关后残留）
- (void)reloadBackground {
    if (!_card) return;
    [self applyCustomBackgroundTo:_card];
    // r14：私人漫游二级页（_roamPage）也同步刷新，避免“主卡有图、子页没图”的不同步
    if (_roamPage && _roamPage.superview) [self applyCustomBackgroundTo:_roamPage];
}

- (UIButton *)ctlButton:(NSString *)symbol action:(SEL)action {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    b.layer.cornerRadius = 14.0;
    if ([b.layer respondsToSelector:@selector(setCornerCurve:)]) b.layer.cornerCurve = kCACornerCurveContinuous;
    b.backgroundColor = [[CalenorTheme shared] accentSoftColor];
    b.tintColor = [[CalenorTheme shared] accentColor];
    [b setImage:[UIImage systemImageNamed:symbol] forState:UIControlStateNormal];
    if ([b respondsToSelector:@selector(setPreferredSymbolConfiguration:forImageInState:)]) {
        UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:24.0
                                                                                                     weight:UIImageSymbolWeightRegular];
        [b setPreferredSymbolConfiguration:cfg forImageInState:UIControlStateNormal];
    }
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [_card addSubview:b];
    return b;
}

- (void)refreshSpinTitle {
    BOOL on = [[CalenorConfig shared] boolForKey:@"vinyl_spin_on" default:YES];
    [_spinBtn setTitle:(on ? @"旋转黑胶：开" : @"旋转黑胶：关") forState:UIControlStateNormal];
}

- (void)refreshQualityTitle {
    NSUInteger idx = [CalenorVinylQualityKeys() indexOfObject:CalenorVinylQualityFromConfig()];
    if (idx == NSNotFound) idx = 0;
    [_qualityBtn setTitle:[NSString stringWithFormat:@"音质 · %@", CalenorVinylQualityNames()[idx]]
                 forState:UIControlStateNormal];
}

#pragma mark - 音质与真实音效面板

- (UILabel *)soundRowLabel:(NSString *)text frame:(CGRect)frame {
    UILabel *l = [[UILabel alloc] initWithFrame:frame];
    l.text = text;
    l.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    l.textColor = CalenorTheme.secondaryLabelColor;
    [_soundScroll addSubview:l];
    return l;
}

- (void)buildSoundPanel {
    if (_soundPanel) return;
    _soundPanel = [[UIView alloc] initWithFrame:CGRectZero];
    _soundPanel.layer.cornerRadius = 20;
    _soundPanel.layer.masksToBounds = YES;
    [[CalenorTheme shared] applyGlassToPanel:_soundPanel];
    [_card addSubview:_soundPanel];

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(18, 12, 180, 28)];
    title.text = @"音质与声音效果";
    title.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    title.textColor = CalenorTheme.labelColor;
    [_soundPanel addSubview:title];
    UIButton *close = [UIButton buttonWithType:UIButtonTypeCustom];
    close.frame = CGRectMake(_soundPanel.bounds.size.width - 48, 8, 40, 36);
    close.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
    [close setImage:[UIImage systemImageNamed:@"xmark"] forState:UIControlStateNormal];
    close.tintColor = CalenorTheme.secondaryLabelColor;
    [close addTarget:self action:@selector(hideSoundPanel) forControlEvents:UIControlEventTouchUpInside];
    [_soundPanel addSubview:close];

    _soundScroll = [[UIScrollView alloc] initWithFrame:CGRectZero];
    [_soundPanel addSubview:_soundScroll];
    _streamInfoLabel = [self soundRowLabel:@"" frame:CGRectMake(18, 4, 330, 34)];
    _streamInfoLabel.numberOfLines = 2;
    [self soundRowLabel:@"流介质音质（由账号与曲目权益决定）" frame:CGRectMake(18, 52, 330, 20)];
    for (NSInteger i = 0; i < 5; i++) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
        b.tag = 700 + i;
        b.layer.cornerRadius = 10;
        b.titleLabel.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightMedium];
        [b setTitle:CalenorVinylQualityNames()[(NSUInteger)i] forState:UIControlStateNormal];
        [b setTitleColor:CalenorTheme.labelColor forState:UIControlStateNormal];
        [b addTarget:self action:@selector(qualitySelected:) forControlEvents:UIControlEventTouchUpInside];
        [_soundScroll addSubview:b];
    }

    [self soundRowLabel:@"声音预设（本地真实 DSP）" frame:CGRectMake(18, 154, 330, 20)];
    _presetControl = [[UISegmentedControl alloc] initWithItems:@[@"原声", @"清澈人声", @"360°环绕"]];
    _presetControl.tag = 710;
    [_presetControl addTarget:self action:@selector(soundPresetChanged:) forControlEvents:UIControlEventValueChanged];
    [_soundScroll addSubview:_presetControl];

    UILabel *spatial = [self soundRowLabel:@"空间声学（洞穴混响 / 水下低通）" frame:CGRectMake(18, 228, 280, 24)];
    spatial.textColor = CalenorTheme.labelColor;
    _spatialSwitch = [[UISwitch alloc] init];
    _spatialSwitch.tag = 711;
    [_spatialSwitch addTarget:self action:@selector(spatialSwitchChanged:) forControlEvents:UIControlEventValueChanged];
    [_soundScroll addSubview:_spatialSwitch];

    _environmentControl = [[UISegmentedControl alloc] initWithItems:@[@"普通", @"洞穴", @"水下"]];
    _environmentControl.tag = 712;
    [_environmentControl addTarget:self action:@selector(environmentChanged:) forControlEvents:UIControlEventValueChanged];
    [_soundScroll addSubview:_environmentControl];

    _spatialStrengthLabel = [self soundRowLabel:@"" frame:CGRectMake(18, 318, 330, 20)];
    _spatialStrengthSlider = [[UISlider alloc] initWithFrame:CGRectZero];
    _spatialStrengthSlider.minimumValue = 0.0;
    _spatialStrengthSlider.maximumValue = 1.0;
    _spatialStrengthSlider.minimumTrackTintColor = [[CalenorTheme shared] accentColor];
    [_spatialStrengthSlider addTarget:self action:@selector(spatialStrengthChanged:) forControlEvents:UIControlEventValueChanged];
    [_spatialStrengthSlider addTarget:self action:@selector(spatialStrengthEnded:) forControlEvents:(UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel)];
    [_soundScroll addSubview:_spatialStrengthSlider];
    UILabel *note = [self soundRowLabel:@"音效与空间处理不提升源文件码率；360°为立体声环绕，非头部追踪。\n空间效果默认关闭，强度变化即时试听，松手保存。" frame:CGRectMake(18, 382, 330, 44)];
    note.numberOfLines = 2;
    note.font = [UIFont systemFontOfSize:10.5];
    _soundScroll.contentSize = CGSizeMake(0, 438);

    CalenorConfig *cfg = [CalenorConfig shared];
    _presetControl.selectedSegmentIndex = [cfg integerForKey:@"music_sound_preset" default:0];
    _spatialSwitch.on = [cfg boolForKey:@"music_spatial_on" default:NO];
    _environmentControl.selectedSegmentIndex = [cfg integerForKey:@"music_spatial_env" default:0];
    _spatialStrengthSlider.value = [cfg floatForKey:@"music_spatial_strength" default:0.55];
    [self refreshStreamInfo];
    [self spatialStrengthChanged:_spatialStrengthSlider];
}

- (void)layoutSoundPanel {
    if (!_soundScroll) return;
    CGFloat W = _soundPanel.bounds.size.width;
    _soundScroll.frame = CGRectMake(0, 48, W, MAX(80.0, _soundPanel.bounds.size.height - 48));
    _soundScroll.contentSize = CGSizeMake(W, 438);
    for (UIView *v in _soundScroll.subviews) {
        if ([v isKindOfClass:[UILabel class]] && v.frame.size.width > 300) {
            CGRect f = v.frame; f.size.width = W - 36; v.frame = f;
        }
    }
    CGFloat gap = 8.0, bw = (W - 36.0 - gap * 2.0) / 3.0;
    for (NSInteger i = 0; i < 5; i++) {
        UIButton *b = [_soundScroll viewWithTag:700 + i];
        NSInteger row = i / 3, col = i % 3;
        b.frame = CGRectMake(18 + col * (bw + gap), 80 + row * 34, bw, 28);
        BOOL selected = (i == (NSInteger)[CalenorVinylQualityKeys() indexOfObject:CalenorVinylQualityFromConfig()]);
        b.backgroundColor = selected ? [[CalenorTheme shared] accentSoftColor] : [UIColor colorWithWhite:0 alpha:0.06];
    }
    _presetControl.frame = CGRectMake(18, 180, W - 36, 32);
    _spatialSwitch.frame = CGRectMake(W - 66, 224, 48, 28);
    _environmentControl.frame = CGRectMake(18, 270, W - 36, 32);
    _spatialStrengthSlider.frame = CGRectMake(18, 340, W - 36, 30);
}

- (void)showSoundPanel {
    [self buildSoundPanel];
    _soundPanel.hidden = NO;
    [_card bringSubviewToFront:_soundPanel];
    CGFloat W = _card.bounds.size.width, H = _card.bounds.size.height;
    CGFloat pw = MIN(380.0, W - 24.0);
    _soundPanel.frame = CGRectMake(W - pw - 12, 54, pw, H - 66);
    [[CalenorTheme shared] applyGlassToPanel:_soundPanel];
    [self layoutSoundPanel];
    [self refreshStreamInfo];
    _soundPanel.alpha = 0;
    [UIView animateWithDuration:0.18 animations:^{ self->_soundPanel.alpha = 1.0; }];
}

- (void)hideSoundPanel {
    [UIView animateWithDuration:0.15 animations:^{ self->_soundPanel.alpha = 0; }
                     completion:^(__unused BOOL finished) { self->_soundPanel.hidden = YES; }];
}

- (void)soundTapped { [self showSoundPanel]; }

- (void)qualitySelected:(UIButton *)b {
    NSInteger idx = b.tag - 700;
    if (idx < 0 || idx >= (NSInteger)CalenorVinylQualityKeys().count) return;
    [[CalenorConfig shared] setObject:CalenorVinylQualityKeys()[(NSUInteger)idx] forKey:@"music_quality"];
    [[CalenorConfig shared] saveNow];
    [self refreshQualityTitle];
    [self layoutSoundPanel];
    [CalenorToastView showToast:[NSString stringWithFormat:@"正在以「%@」重新请求当前曲", CalenorVinylQualityNames()[(NSUInteger)idx]] isError:NO];
    [[CalenorPlayerEngine shared] replayCurrentTrack];
}

- (void)soundPresetChanged:(UISegmentedControl *)c {
    [[CalenorConfig shared] setInteger:c.selectedSegmentIndex forKey:@"music_sound_preset"];
    [[CalenorConfig shared] saveNow];
    [[CalenorPlayerEngine shared] reloadAudioEffects];
}

- (void)spatialSwitchChanged:(UISwitch *)sw {
    [[CalenorConfig shared] setBool:sw.isOn forKey:@"music_spatial_on"];
    [[CalenorConfig shared] saveNow];
    [[CalenorPlayerEngine shared] reloadAudioEffects];
}

- (void)environmentChanged:(UISegmentedControl *)c {
    [[CalenorConfig shared] setInteger:c.selectedSegmentIndex forKey:@"music_spatial_env"];
    [[CalenorConfig shared] setBool:YES forKey:@"music_spatial_on"];
    _spatialSwitch.on = YES;
    [[CalenorConfig shared] saveNow];
    [[CalenorPlayerEngine shared] reloadAudioEffects];
}

- (void)spatialStrengthChanged:(UISlider *)sl {
    _spatialStrengthLabel.text = [NSString stringWithFormat:@"空间效果强度 · %d%%", (int)lround(sl.value * 100.0)];
    [[CalenorConfig shared] setFloat:sl.value forKey:@"music_spatial_strength"];
    [[CalenorPlayerEngine shared] reloadAudioEffects];
}
- (void)spatialStrengthEnded:(__unused UISlider *)sl { [[CalenorConfig shared] saveNow]; }

- (void)refreshStreamInfo {
    CalenorPlaybackStore *s = [CalenorPlaybackStore shared];
    NSString *level = s.streamLevel.length ? s.streamLevel : @"等待播放";
    NSString *format = s.streamFormat.length ? [s.streamFormat uppercaseString] : @"--";
    _streamInfoLabel.text = s.streamBitrate > 0
        ? [NSString stringWithFormat:@"实际流：%@ · %@ · %lld kbps", level, format, s.streamBitrate / 1000]
        : [NSString stringWithFormat:@"实际流：%@ · %@", level, format];
}

#pragma mark - 显示 / 关闭

- (void)show {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_visible) return; // r7 状态锁：重复 show 不再重复刷新/重建
        self->_visible = YES;
        [self ensureWindow];
        [self reloadGlassAppearance];
        [self reloadBackground];
        [self hideRoamPageInstant];
        [self refreshAll];
        [self applySpinAnimationIfNeeded];
        self.window.hidden = NO; // 只 setHidden，绝不 makeKey
        [[NSNotificationCenter defaultCenter] removeObserver:self name:CalenorPlaybackStoreDidChangeNotification object:nil]; // v1.9.12：防重复注册
        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(onStoreChanged:)
                                                     name:CalenorPlaybackStoreDidChangeNotification object:nil];
        BOOL r10 = [UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad
                   && self.window.bounds.size.width > self.window.bounds.size.height;
        if (r10) {
            // 每次打开都从同一持久化 frame 恢复，确保音乐窗移动/缩放后黑胶页大小完全一致。
            self.card.frame = [self pageFrameInBounds:self.window.bounds];
            self.card.transform = CGAffineTransformIdentity;
            [[CalenorTheme shared] refreshChromeForPanel:self.card];
            [self layoutPage];
            CalenorThemeAnimateMusicWindowOpen(self.card); // 只淡入；动画关时直接显示
        } else {
            self.card.alpha = 0.0;
            self.card.transform = CGAffineTransformMakeScale(0.96, 0.96);
            [UIView animateWithDuration:0.22 animations:^{
                self.card.alpha = 1.0;
                self.card.transform = CGAffineTransformIdentity;
            }];
        }
    });
}

- (void)dismiss {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self->_visible) return; // r7 状态锁：重复 dismiss 短路
        self->_visible = NO;         // 立刻停止一切刷新（含 0.16s 关闭动画期间）
        [self.coverTask cancel];     // r7：在途封面下载立即取消
        self.coverTask = nil;
        [[NSNotificationCenter defaultCenter] removeObserver:self name:CalenorPlaybackStoreDidChangeNotification object:nil];
        [self.discBox.layer removeAnimationForKey:@"yx_vinyl_spin"];
        self.soundPanel.hidden = YES; // [修复-UI] 关闭黑胶页同时退出音效编辑层
        BOOL r10 = [UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad
                   && self.window.bounds.size.width > self.window.bounds.size.height;
        void (^finishDismiss)(void) = ^{
            self.window.hidden = YES;
            [self hideRoamPageInstant];
            // r7：关闭即释放封面位图与歌词标签（长期运行内存回收；下次 show 按需重建）
            self->_coverImg.image = nil;
            self->_loadedCoverURL = nil;
            self->_lyricLabels = nil;
            [self->_lyricScroll.subviews makeObjectsPerformSelector:@selector(removeFromSuperview)];
            self->_lyricPool = nil; // [r8-perf] 池随弹窗一起释放，不额外占内存
            self->_tonearmPoseValid = NO;
            self->_lastCurSec = NSIntegerMin; // [r8-perf] 下次打开强制重写
            self->_lastTotSec = NSIntegerMin;
            self->_lastInfoAlbum = nil;
            self->_lastInfoArtist = nil;
            self->_lastLyricTrackId = 0;
            self->_lastLyricLines = nil;
            // R34：清空 refreshAll 脏检查缓存，避免暂停中重开弹窗命中早退 → 封面/歌词空白。
            self->_lastRTrackId = -1;
            self->_lastRState = -1;
            self->_lastRIndex = -1;
            self->_lastRLines = nil;
            self->_lastRCover = nil;
            self->_lastRTime = -1.0;
            self->_lastRDuration = 0.0;
        };
        if (r10 && ![CalenorTheme shared].musicAnimationsEnabled) {
            finishDismiss(); // 音乐动画关闭：完全跳过窗口关闭动画路径
            return;
        }
        [UIView animateWithDuration:0.16 animations:^{
            self.card.alpha = 0.0;
        } completion:^(__unused BOOL f) {
            finishDismiss();
        }];
    });
}

- (void)outsideTapped:(UITapGestureRecognizer *)g {
    CGPoint p = [g locationInView:_window.rootViewController.view];
    if (!CGRectContainsPoint(_card.frame, p)) [self dismiss];
}

#pragma mark - 导航链（音乐面板 → 黑胶页 → 私人漫游设置）

// ← 回退：回音乐面板（面板在屏则只关弹窗；从灵动岛直达时补开面板并落到音乐页）
- (void)backTapped {
    BOOL panelShowing = [CalenorMenuPanel isShowing];
    [self dismiss];
    if (!panelShowing) {
        [CalenorMenuPanel setMusicMode:YES animated:NO];
        [CalenorMenuPanel show];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [[CalenorConsoleUI shared] switchToPage:3]; // 3=音乐页（面板 show 异步构建完成后再切）
        });
    }
}

// 顶部模式 chip → 私人漫游设置页（覆盖在黑胶页之上，右上角 ← 返回黑胶）
- (void)chipTapped {
    self.soundPanel.hidden = YES;
    if (![CalenorMusicAuth shared].hasSession) {
        [CalenorToastView showToast:@"私人漫游需要登录：音乐面板左下角头像登录" isError:YES];
        return;
    }
    [self showRoamPage];
}

- (void)showRoamPage {
    if (!_roamPage) [self buildRoamPage];
    _roamPage.hidden = NO;
    _roamPage.frame = _card.bounds;
    [[CalenorTheme shared] applyGlassToPanel:_roamPage];
    [self layoutRoamContent];
    _roamPage.transform = CGAffineTransformMakeTranslation(_card.bounds.size.width, 0);
    BOOL r10 = [UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad
               && _window.bounds.size.width > _window.bounds.size.height;
    NSTimeInterval duration = r10 ? CalenorTheme.musicPageTransitionDuration : 0.24;
    if (duration <= 0.0) { _roamPage.transform = CGAffineTransformIdentity; return; }
    [UIView animateWithDuration:duration animations:^{
        _roamPage.transform = CGAffineTransformIdentity;
    }];
}

- (void)roamBackTapped {
    BOOL r10 = [UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad
               && _window.bounds.size.width > _window.bounds.size.height;
    NSTimeInterval duration = r10 ? CalenorTheme.musicPageTransitionDuration : 0.20;
    if (duration <= 0.0) { [self hideRoamPageInstant]; return; }
    [UIView animateWithDuration:duration animations:^{
        _roamPage.transform = CGAffineTransformMakeTranslation(_card.bounds.size.width, 0);
    } completion:^(__unused BOOL f) {
        [self hideRoamPageInstant];
    }];
}

- (void)hideRoamPageInstant {
    _roamPage.transform = CGAffineTransformIdentity;
    _roamPage.hidden = YES;
}

#pragma mark - 私人漫游设置子页

- (void)buildRoamPage {
    UIView *page = [[UIView alloc] initWithFrame:_card.bounds];
    page.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    page.layer.cornerRadius = _card.layer.cornerRadius;
    if ([page.layer respondsToSelector:@selector(setCornerCurve:)]) page.layer.cornerCurve = kCACornerCurveContinuous;
    page.clipsToBounds = YES;
    [[CalenorTheme shared] applyGlassToPanel:page]; // 统一毛玻璃
    [self applyCustomBackgroundTo:page];        // 统一自定义背景
    page.hidden = YES;
    [_card addSubview:page];
    _roamPage = page;

    // 顶栏：标题居左 + 右上角回退（用户指定的返回位）
    NSString *cur = [[CalenorConfig shared] objectForKey:@"roam_mode" default:@"默认模式"];
    UILabel *t = [[UILabel alloc] initWithFrame:CGRectMake(18, 12, 220, 24)];
    t.text = [NSString stringWithFormat:@"私人漫游 · %@ ⌃", cur];
    t.font = [UIFont systemFontOfSize:17 weight:UIFontWeightBold];
    t.textColor = CalenorTheme.labelColor;
    [page addSubview:t];
    self.roamTitleLabel = t;

    UIButton *back = [UIButton buttonWithType:UIButtonTypeCustom];
    back.frame = CGRectMake(page.bounds.size.width - 46, 8, 34, 30);
    back.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
    back.layer.cornerRadius = 9;
    back.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.06];
    back.tintColor = CalenorTheme.labelColor;
    [back setImage:[UIImage systemImageNamed:@"chevron.right"] forState:UIControlStateNormal];
    back.imageEdgeInsets = UIEdgeInsetsMake(0, 4, 0, 0);
    [back addTarget:self action:@selector(roamBackTapped) forControlEvents:UIControlEventTouchUpInside];
    [page addSubview:back];

    _roamScroll = [[UIScrollView alloc] initWithFrame:CGRectZero];
    _roamScroll.showsVerticalScrollIndicator = NO;
    [page addSubview:_roamScroll];
    [self buildRoamContent];
}

- (void)buildRoamContent {
    for (UIView *v in [_roamScroll.subviews copy]) [v removeFromSuperview];
    CGFloat W = _roamPage.bounds.size.width;
    if (W < 10) W = _card.bounds.size.width;
    NSString *cur = [[CalenorConfig shared] objectForKey:@"roam_mode" default:@"默认模式"];
    if (self.roamTitleLabel) self.roamTitleLabel.text = [NSString stringWithFormat:@"私人漫游 · %@ ⌃", cur];

    CGFloat y = 12.0;
    NSArray *cores = [CalenorMusicWorkbench roamCoreModes];
    for (NSString *mode in cores) {
        UIButton *card = [UIButton buttonWithType:UIButtonTypeCustom];
        card.frame = CGRectMake(18, y, W - 36, 58);
        card.layer.cornerRadius = 14;
        if ([card.layer respondsToSelector:@selector(setCornerCurve:)]) card.layer.cornerCurve = kCACornerCurveContinuous;
        BOOL active = [cur isEqualToString:mode];
        card.layer.masksToBounds = YES;
        [CalenorTheme applySettingsBlockStyle:card];
        card.backgroundColor = active ? [[[CalenorTheme shared] accentColor] colorWithAlphaComponent:0.18] : UIColor.clearColor;
        card.layer.borderColor = (active ? [[CalenorTheme shared] accentColor] : [UIColor colorWithWhite:1.0 alpha:0.16]).CGColor;
        card.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
        card.contentEdgeInsets = UIEdgeInsetsMake(0, 16, 0, 12);
        NSString *title = [NSString stringWithFormat:@"%@\n%@", mode, [CalenorMusicWorkbench roamModeDesc:mode]];
        NSMutableAttributedString *attr = [[NSMutableAttributedString alloc]
            initWithString:title attributes:@{
                NSFontAttributeName: [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold],
                NSForegroundColorAttributeName: CalenorTheme.labelColor }];
        [attr addAttributes:@{
                NSFontAttributeName: [UIFont systemFontOfSize:11 weight:UIFontWeightRegular],
                NSForegroundColorAttributeName: CalenorTheme.secondaryLabelColor }
                      range:NSMakeRange(mode.length + 1, [CalenorMusicWorkbench roamModeDesc:mode].length)];
        [card setAttributedTitle:attr forState:UIControlStateNormal];
        card.titleLabel.numberOfLines = 2;
        card.titleLabel.lineBreakMode = NSLineBreakByWordWrapping;
        objc_setAssociatedObject(card, "yx_vinyl_roam_mode", mode, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [card addTarget:self action:@selector(roamModeTapped:) forControlEvents:UIControlEventTouchUpInside];
        [_roamScroll addSubview:card];
        y += 66.0;
    }

    UILabel *sec = [[UILabel alloc] initWithFrame:CGRectMake(18, y + 4, W - 36, 16)];
    sec.text = @"场景模式";
    sec.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    sec.textColor = CalenorTheme.secondaryLabelColor;
    [_roamScroll addSubview:sec];
    y += 26.0;

    NSArray *scenes = [CalenorMusicWorkbench roamSceneModes];
    CGFloat pad = 10.0, chipW = (W - 36 - pad * 4) / 5.0, chipH = 56.0;
    for (NSUInteger i = 0; i < scenes.count; i++) {
        NSUInteger row = i / 5, col = i % 5;
        BOOL active = [cur isEqualToString:scenes[i]];
        UIButton *chip = [CalenorMusicWorkbench roamSceneChipWithMode:scenes[i]
                                                               frame:CGRectMake(18 + (chipW + pad) * col, y + (chipH + pad) * row, chipW, chipH)
                                                              active:active];
        objc_setAssociatedObject(chip, "yx_vinyl_roam_mode", scenes[i], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [chip addTarget:self action:@selector(roamModeTapped:) forControlEvents:UIControlEventTouchUpInside];
        [_roamScroll addSubview:chip];
    }
    y += ((scenes.count + 4) / 5) * (chipH + pad) + 8.0;

    UILabel *note = [[UILabel alloc] initWithFrame:CGRectMake(18, y, W - 36, 30)];
    note.text = @"点任意模式即以此重新起播并回到黑胶页；场景按关键词匹配官方歌单。";
    note.font = [UIFont systemFontOfSize:10.5];
    note.textColor = CalenorTheme.tertiaryLabelColor;
    note.numberOfLines = 2;
    [_roamScroll addSubview:note];
    y += 40.0;

    UIButton *probeBtn = [UIButton buttonWithType:UIButtonTypeCustom];
    probeBtn.frame = CGRectMake(18, y, W - 36, 32);
    probeBtn.layer.cornerRadius = 10;
    probeBtn.layer.masksToBounds = YES;
    [CalenorTheme applySettingsBlockStyle:probeBtn];
    probeBtn.backgroundColor = UIColor.clearColor;
    probeBtn.titleLabel.font = [UIFont systemFontOfSize:11 weight:UIFontWeightMedium];
    [probeBtn setTitle:@"接口探测（38 项）" forState:UIControlStateNormal];
    [probeBtn setTitleColor:CalenorTheme.secondaryLabelColor forState:UIControlStateNormal];
    [probeBtn addTarget:self action:@selector(roamProbeTapped) forControlEvents:UIControlEventTouchUpInside];
    [_roamScroll addSubview:probeBtn];
    y += 42.0;
    _roamScroll.contentSize = CGSizeMake(W, y);
}

- (void)layoutRoamContent {
    _roamScroll.frame = CGRectMake(0, 46, _roamPage.bounds.size.width,
                                   _roamPage.bounds.size.height - 46);
    [self buildRoamContent]; // 内容按当前宽度重建（chip 网格依赖宽度）
}

// 点模式 = 以该模式重新起播 → 返回黑胶页刷新
- (void)roamModeTapped:(UIButton *)sender {
    NSString *mode = objc_getAssociatedObject(sender, "yx_vinyl_roam_mode");
    if (![mode isKindOfClass:[NSString class]] || mode.length == 0) return;
    [CalenorToastView showToast:[NSString stringWithFormat:@"正在切换：%@", mode] isError:NO];
    __weak typeof(self) wself = self;
    [CalenorMusicWorkbench launchRoamMode:mode completion:^(BOOL ok) {
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(wself) self = wself;
            if (!self) return;
            [self roamBackTapped];
            if (ok) [self refreshAll];
            else [CalenorToastView showToast:@"漫游启动失败，稍后再试" isError:YES];
        });
    }];
}

#pragma mark - 漫游接口探测

- (void)roamProbeTapped {
    [CalenorToastView showToast:@"开始探测 38 项，约需 12 秒…" isError:NO];
    __weak typeof(self) wself = self;
    [CalenorMusicWorkbench runRoamProbe:^(NSArray<NSDictionary *> *rows) {
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(wself) self = wself;
            if (!self) return;
            self.roamProbeRows = rows;
            [self showRoamProbeOverlay];
        });
    }];
}

- (void)showRoamProbeOverlay {
    if (!_roamProbeOverlay) {
        UIView *ov = [[UIView alloc] initWithFrame:_roamPage.bounds];
        ov.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        ov.backgroundColor = [UIColor colorWithWhite:0.94 alpha:0.97];
        UITableView *tv = [[UITableView alloc] initWithFrame:CGRectMake(8, 40, ov.bounds.size.width - 16, ov.bounds.size.height - 48)
                                                        style:UITableViewStylePlain];
        tv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        tv.dataSource = self;
        tv.delegate = self;
        tv.rowHeight = 66.0;
        tv.backgroundColor = [UIColor clearColor];
        [ov addSubview:tv];
        UIButton *close = [UIButton buttonWithType:UIButtonTypeCustom];
        close.frame = CGRectMake(ov.bounds.size.width - 44, 6, 34, 28);
        close.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
        close.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
        [close setTitle:@"关闭" forState:UIControlStateNormal];
        [close setTitleColor:CalenorTheme.labelColor forState:UIControlStateNormal];
        [close addTarget:self action:@selector(roamProbeCloseTapped) forControlEvents:UIControlEventTouchUpInside];
        [ov addSubview:close];
        [_roamPage addSubview:ov];
        self.roamProbeOverlay = ov;
        self.roamProbeTable = tv;
    }
    [self.roamProbeTable reloadData];
}

- (void)roamProbeCloseTapped {
    [self.roamProbeOverlay removeFromSuperview];
    self.roamProbeOverlay = nil;
    self.roamProbeTable = nil;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return self.roamProbeRows.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *cellId = @"CalenorRoamProbeCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:cellId];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:cellId];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.backgroundColor = [UIColor clearColor];
    }
    NSDictionary *row = (indexPath.row < (NSInteger)self.roamProbeRows.count) ? self.roamProbeRows[indexPath.row] : nil;
    if (row) {
        cell.textLabel.text = [NSString stringWithFormat:@"%@ #%@ %@ · %@ 首",
            row[@"verdict"], row[@"index"], row[@"name"], row[@"count"]];
        cell.textLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
        cell.textLabel.textColor = CalenorTheme.labelColor;
        NSString *detail = [NSString stringWithFormat:@"%@ | %@\n%@", row[@"url"], row[@"params"], row[@"titles"]];
        cell.detailTextLabel.text = detail;
        cell.detailTextLabel.font = [UIFont systemFontOfSize:10];
        cell.detailTextLabel.textColor = CalenorTheme.secondaryLabelColor;
        cell.detailTextLabel.numberOfLines = 2;
    }
    return cell;
}

#pragma mark - 动作

- (void)prevTapped { [[CalenorPlayerEngine shared] previous]; }
- (void)nextTapped { [[CalenorPlayerEngine shared] next]; }
- (void)playPauseTapped { [[CalenorPlayerEngine shared] togglePlayPause]; }
// C3：切换歌词键 —— 显示/隐藏本页右列歌词区（仅本页视图状态，不改世界歌词引擎、不持久化）。
- (void)lyricToggleTapped {
    self.lyricHidden = !self.lyricHidden;
    _lyricScroll.hidden = self.lyricHidden;
    NSString *sym = self.lyricHidden ? @"quote.bubble.slash" : @"quote.bubble";
    UIImage *ic = [UIImage systemImageNamed:sym];
    ic.accessibilityIdentifier = sym;
    [_lyricBtn setImage:ic forState:UIControlStateNormal];
}
- (void)seekBegan { _seeking = YES; }
- (void)seekChanged:(UISlider *)sl {
    _timeCur.text = [self fmtTime:sl.value];
    _timeTot.text = [self fmtTime:[CalenorPlaybackStore shared].duration];
}
- (void)seekEnded:(UISlider *)sl {
    _seeking = NO;
    [[CalenorPlayerEngine shared] seekTo:sl.value];
}
- (void)spinToggled {
    BOOL on = ![[CalenorConfig shared] boolForKey:@"vinyl_spin_on" default:YES];
    [[CalenorConfig shared] setBool:on forKey:@"vinyl_spin_on"];
    [[CalenorConfig shared] saveNow];
    [self refreshSpinTitle];
    [self applySpinAnimationIfNeeded];
}
- (void)qualityTapped { [self showSoundPanel]; } // [修复-UI] 不再只能循环盲切，直接选择目标档位

#pragma mark - 刷新（仅状态源通知驱动；重活按 trackId/lyricIndex 去重）

- (void)onStoreChanged:(__unused NSNotification *)n {
    if (!_visible) return;
    // [r12-perf] 合并到下一个 main runloop：4Hz 推送里同一轮 runloop 只做一次全量刷新。
    // 语义不变（仍在主线程、仍读同一份 store 快照），只是把"同帧重复刷新"压成一次。
    if (_refreshPending) return;
    _refreshPending = YES;
    __weak typeof(self) wself = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        __strong typeof(wself) sself = wself;
        if (!sself) return;
        sself->_refreshPending = NO;
        if (sself->_visible) [sself refreshAll];
    });
}

- (void)refreshAll {
    CFTimeInterval t0 = CACurrentMediaTime(); // r6v2：全量刷新耗时（>1ms 记入性能日志）
    if (!_card) return;
    CalenorPlaybackStore *s = [CalenorPlaybackStore shared];
    if (_soundPanel && !_soundPanel.hidden) [self refreshStreamInfo];
    // [修复-PERF] 纯时间步进直接只更新进度；不再叠加第二个 0.5s 定时器。
    if (s.trackId == _lastRTrackId && s.state == _lastRState && s.lyricIndex == _lastRIndex &&
        s.lyricLines == _lastRLines && [s.coverURL isEqualToString:_lastRCover ?: @""] &&
        fabs(s.currentTime - _lastRTime) < 0.45) {
        if (!_seeking) {
            _progress.value = (float)s.currentTime;
            [self updateTimeTextCur:s.currentTime tot:s.duration updateTot:NO]; // [r8-perf] 秒级去重，不再每次都格式化+赋值
        }
        return;
    }
    _lastRTrackId = s.trackId; _lastRState = s.state; _lastRIndex = s.lyricIndex;
    _lastRLines = s.lyricLines; _lastRCover = [s.coverURL copy]; _lastRTime = s.currentTime;

    // 顶栏模式 chip：队列来源（私人漫游 · 场景 / 歌单名）
    NSString *chip = (s.queueTitle.length > 0) ? s.queueTitle : @"正在播放";
    if (!([_chipBtn titleForState:UIControlStateNormal] ?: @"").length ||
        ![([_chipBtn titleForState:UIControlStateNormal] ?: @"") isEqualToString:chip]) {
        [_chipBtn setTitle:chip forState:UIControlStateNormal];
    }

    // 底栏文字（同值守卫，免每 0.5s 重排）
    if (![_titleLabel.text isEqualToString:(s.title.length ? s.title : @"未在播放")]) {
        _titleLabel.text = s.title.length ? s.title : @"未在播放";
    }
    NSString *artist = s.artist.length ? s.artist : @" ";
    if (![_artistLabel.text isEqualToString:artist]) _artistLabel.text = artist;
    BOOL vip = s.needsVip;
    if (_vipTag.hidden == vip) _vipTag.hidden = !vip;
    // [r8-perf] 信息行按（专辑, 歌手）分量守卫：两者都没变就整段跳过字符串拼接与比对。
    // 原实现每次全量刷新都拼两次 stringWithFormat 再比，播放中每次换歌词都会白拼一遍。
    BOOL albumSame = [(s.album ?: @"") isEqualToString:(_lastInfoAlbum ?: @"")];
    BOOL artistSame = [(s.artist ?: @"") isEqualToString:(_lastInfoArtist ?: @"")];
    if (!albumSame || !artistSame || !_infoLabel.text.length) {
        _lastInfoAlbum = [s.album copy];
        _lastInfoArtist = [s.artist copy];
        NSString *info = [NSString stringWithFormat:@"%@ · %@",
                          (s.album.length ? [NSString stringWithFormat:@"《%@》", s.album] : @"本地队列"),
                          (s.artist.length ? s.artist : @"")];
        _infoLabel.text = info;
    }

    NSString *sym = (s.state == CalenorPlaybackStatePlaying) ? @"pause.fill" : @"play.fill";
    if (![(_playBtn.currentImage.accessibilityIdentifier ?: @"") isEqualToString:sym]) { // v1.9.12：同态不重建系统图标
        UIImage *ic = [UIImage systemImageNamed:sym];
        ic.accessibilityIdentifier = sym;
        [_playBtn setImage:ic forState:UIControlStateNormal];
    }
    if (!_seeking) {
        // r16：总时长没变就不写 maximumValue（见 lastRDuration 注释）；value 仍每次跟随
        float dur = MAX(1.0f, (float)s.duration);
        if (dur != _lastRDuration) { _lastRDuration = dur; _progress.maximumValue = dur; }
        _progress.value = (float)s.currentTime;
        [self updateTimeTextCur:s.currentTime tot:s.duration updateTot:YES]; // [r8-perf] 秒级去重
    }

    // 歌词：换歌才重建标签；换行只重着色+滚动
    CFTimeInterval tLyric0 = CACurrentMediaTime(); // r16：歌词段单独归因（整条 refreshAll 的 4~7ms 到底在哪）
    BOOL lyricChanged = (s.trackId != _lastLyricTrackId) || !CalenorLyricLinesEqual(s.lyricLines, _lastLyricLines);
    if (lyricChanged) {
        _lastLyricTrackId = s.trackId;
        _lastLyricIndex = -1;
        _lastLyricLines = [s.lyricLines copy];
        [self rebuildLyricLines:s.lyricLines];
    }
    if (s.lyricIndex != _lastLyricIndex) {
        [self highlightLyricIndex:s.lyricIndex];
        _lastLyricIndex = s.lyricIndex;
    }
    [CalenorPerfLog markSlow:"Vinyl.lyric" from:tLyric0];

    // 封面（URL 代际守卫；失败不标记已加载，允许下次刷新/复用有限重试）
    if (s.coverURL.length) {
        if (![_loadedCoverURL isEqualToString:s.coverURL]) {
            _coverGeneration++;
            NSUInteger gen = _coverGeneration;
            NSString *url = [s.coverURL copy];
            [_coverTask cancel];
            NSURL *u = [NSURL URLWithString:url];
            if (u) {
                NSURLRequest *request = [NSURLRequest requestWithURL:u cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:15.0];
                NSURLSessionDataTask *task = [CalenorVinylCoverSession() dataTaskWithRequest:request
                    completionHandler:^(NSData *d, __unused NSURLResponse *r, NSError *e) {
                    if (e || !d) {
                        dispatch_async(dispatch_get_main_queue(), ^{
                            if (!self->_visible || gen != self->_coverGeneration) return;
                            self->_loadedCoverURL = nil;
                            self->_coverImg.image = [UIImage systemImageNamed:@"exclamationmark.triangle"];
                            self->_coverImg.backgroundColor = [UIColor colorWithWhite:0.92 alpha:0.55];
                            self->_coverImg.tintColor = CalenorTheme.secondaryLabelColor;
                        });
                        return;
                    }
                    dispatch_async(CalenorVinylCoverDecodeQueue(), ^{
                        UIImage *img = CalenorVinylDecodeThumbnail(d, 120.0);
                        dispatch_async(dispatch_get_main_queue(), ^{
                            if (!self->_visible || gen != self->_coverGeneration) return;
                            if (!img) {
                                self->_loadedCoverURL = nil;
                                self->_coverImg.image = [UIImage systemImageNamed:@"exclamationmark.triangle"];
                                return;
                            }
                            if ([[CalenorPlaybackStore shared].coverURL isEqualToString:url]) {
                                self->_loadedCoverURL = url;
                                self->_coverImg.image = img;
                                self->_coverImg.backgroundColor = [[CalenorTheme shared] accentSoftColor];
                            }
                        });
                    });
                }];
                _coverTask = task;
                [task resume];
            }
        }
    } else {
        _coverImg.image = [UIImage systemImageNamed:@"music.note"];
        _loadedCoverURL = nil;
    }

    // 唱片旋转 + 唱针姿态跟随播放态
    [self applySpinAnimationIfNeeded];
    [self applyTonearmPoseAnimated:YES];
    [CalenorPerfLog markSlow:"VinylPlayer.refreshAll" from:t0];
}

// 歌词标签重建：仅在换歌/宽度变化时发生（一次 N 个 label，之后零分配）
- (void)rebuildLyricLines:(NSArray<NSDictionary *> *)lines {
    // [r8-perf] 标签池化：原实现先 removeFromSuperview 全部再 alloc 全部，
    // 换歌那一下要销毁+新建 N 个 UILabel（N 通常 40~120），触发 N 次图层分配、
    // 一次整块内容重排与合成提交 —— 日志里换歌瞬间的长帧/HANG 主要来自这里。
    // 现改为：池子够用就完全不新建视图，只改 text/frame/font/color，多余的直接隐藏留池。
    CGFloat lw = _lyricScroll.bounds.size.width - 36.0;
    if (lw < 60.0) lw = 60.0;
    if (!_lyricPool) _lyricPool = [NSMutableArray array];
    BOOL wide = (_card.bounds.size.width >= 700.0 && _card.bounds.size.height >= 430.0);
    CGFloat availH = _lyricScroll.bounds.size.height;
    CalenorPlaybackStore *store = [CalenorPlaybackStore shared];
    NSInteger count = (NSInteger)lines.count;
    NSInteger lo = 0, hi = -1;
    if (count > 0) {
        NSInteger idx = store.lyricIndex;
        if (wide) { lo = MAX(0, idx - 2); hi = MIN(count - 1, idx + 5); }
        else      { lo = MAX(0, idx - 1); hi = MIN(count - 1, idx + 1); } // C6：手机端只显示上/当前/下三句
    }
    NSUInteger need = count > 0 ? (NSUInteger)MAX(0, hi - lo + 1) : 1;
    while (_lyricPool.count < need) {
        UILabel *l = [[UILabel alloc] initWithFrame:CGRectZero];
        l.textAlignment = NSTextAlignmentLeft;
        l.lineBreakMode = NSLineBreakByTruncatingTail;
        l.hidden = YES;
        [_lyricScroll addSubview:l];
        [_lyricPool addObject:l];
    }
    NSMutableArray<UILabel *> *labels = [NSMutableArray arrayWithCapacity:need];
    // F4：窄屏右列三句（或占位）在歌词区内垂直居中；宽屏维持顶部对齐，逐字不变。
    CGFloat rowH = wide ? 26.0 : 28.0;
    CGFloat blockH = count > 0 ? (CGFloat)(hi - lo + 1) * rowH : 20.0;
    CGFloat y = wide ? 20.0 : MAX(8.0, (availH - blockH) / 2.0);
    NSUInteger used = 0;
    if (count == 0) {
        UILabel *l = _lyricPool[0];
        // F4：占位标签固定在右列歌词区（_lyricScroll 属 _rightPane），左对齐、垂直居中；
        // 不复用任何居中约束，避免落入整屏中部。
        l.frame = CGRectMake(18, y, lw, 20);
        l.textAlignment = NSTextAlignmentLeft;
        l.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
        l.textColor = CalenorTheme.labelColor;
        l.text = store.currentLyric.length ? store.currentLyric : @"暂无歌词";
        l.tag = 700;
        l.hidden = NO;
        [labels addObject:l];
        used = 1;
        y += 30.0;
    } else {
        for (NSInteger global = lo; global <= hi; global++) {
            UILabel *l = _lyricPool[used];
            l.frame = CGRectMake(18, y, lw, rowH);
            l.font = [UIFont systemFontOfSize:wide ? 14.0 : 12.5 weight:UIFontWeightRegular];
            l.textColor = CalenorTheme.secondaryLabelColor;
            l.alpha = wide ? 1.0 : 0.45; // C6：手机端上下句低透明更小，当前行在 highlight 提至全亮
            l.textAlignment = NSTextAlignmentLeft;
            l.lineBreakMode = NSLineBreakByTruncatingTail;
            l.text = [lines[(NSUInteger)global][@"s"] isKindOfClass:[NSString class]] ? lines[(NSUInteger)global][@"s"] : @"";
            l.tag = 700 + (NSInteger)global;
            l.hidden = NO;
            [labels addObject:l];
            used++;
            y += rowH;
        }
    }
    for (NSUInteger i = used; i < _lyricPool.count; i++) _lyricPool[i].hidden = YES;
    _lyricLabels = labels;
    _lyricScroll.contentSize = CGSizeMake(_lyricScroll.bounds.size.width, y + 20.0);
}

// 当前行高亮 + 自动滚动（只恢复上一行、更新当前行；不遍历整首歌词）
- (void)highlightLyricIndex:(NSInteger)idx {
    if (!_lyricLabels.count) return;
    NSInteger previous = _lastLyricIndex;
    UILabel *old = nil, *current = nil;
    for (UILabel *l in _lyricLabels) {
        NSInteger lineNo = l.tag - 700;
        if (lineNo == previous) old = l;
        if (lineNo == idx) current = l;
    }
    BOOL wide = (_card.bounds.size.width >= 700.0 && _card.bounds.size.height >= 430.0);
    if (old && previous != idx) {
        old.textColor = CalenorTheme.secondaryLabelColor;
        old.font = [UIFont systemFontOfSize:wide ? 14.5 : 12.5 weight:UIFontWeightRegular];
        old.alpha = wide ? 1.0 : 0.45;
    }
    if (!current) return;
    current.textColor = [[CalenorTheme shared] accentColor];
    current.alpha = 1.0;
    current.font = [UIFont systemFontOfSize:wide ? 16.0 : 14.5 weight:UIFontWeightSemibold];
    CGFloat target = current.frame.origin.y - (_lyricScroll.bounds.size.height - current.frame.size.height) / 2.0;
    target = MAX(0, MIN(target, MAX(0, _lyricScroll.contentSize.height - _lyricScroll.bounds.size.height)));
    [_lyricScroll setContentOffset:CGPointMake(0, target) animated:YES];
}

- (void)applySpinAnimationIfNeeded {
    // [r6] 性能模式（游戏优先）黑胶停转：零合成开销；关闭性能模式后按配置恢复旋转。
    BOOL shouldSpin = [[CalenorConfig shared] boolForKey:@"vinyl_spin_on" default:YES] &&
                      [CalenorPlaybackStore shared].state == CalenorPlaybackStatePlaying &&
                      ![[CalenorConfig shared] perfMode];
    BOOL hasAnimation = ([self.discBox.layer animationForKey:@"yx_vinyl_spin"] != nil);
    if (shouldSpin == hasAnimation) return; // [修复-PERF] 不再每次刷新重置旋转相位
    CalenorPerfScopeEnter(CalenorPerfModuleRotation, "vinyl.applySpin");
    if (!shouldSpin) {
        [self.discBox.layer removeAnimationForKey:@"yx_vinyl_spin"];
        CalenorPerfScopeExit(CalenorPerfModuleRotation, "vinyl.applySpin");
        return;
    }
    CABasicAnimation *spin = [CABasicAnimation animationWithKeyPath:@"transform.rotation.z"];
    spin.fromValue = @0.0;
    spin.toValue = @(2.0 * M_PI);
    spin.duration = 22.0;
    spin.repeatCount = HUGE_VALF;
    [self.discBox.layer addAnimation:spin forKey:@"yx_vinyl_spin"];
    CalenorPerfScopeExit(CalenorPerfModuleRotation, "vinyl.applySpin");
}

// 唱针姿态：播放=搭上唱片；暂停=抬起（一次性 UIView 动画，零常驻开销）
- (void)applyTonearmPoseAnimated:(BOOL)animated {
    UIView *stick = [_tonearm viewWithTag:0x6202];
    if (!stick) return;
    BOOL playing = ([CalenorPlaybackStore shared].state == CalenorPlaybackStatePlaying);
    // [r8-perf] 姿态没变直接返回。原实现每次 refreshAll 都重放一条 0.35s 的 UIView 动画，
    // 播放中每换一行歌词就会新建一条 CA 动画并触发一层合成 —— 这是持续掉帧的隐性来源。
    if (_tonearmPoseValid && _tonearmPlaying == playing) return;
    _tonearmPoseValid = YES;
    _tonearmPlaying = playing;
    CGFloat angle = playing ? 0.30 : -0.16;
    CGAffineTransform t = CGAffineTransformMakeRotation(angle);
    if (animated) {
        [UIView animateWithDuration:0.35 animations:^{ stick.transform = t; }];
    } else {
        stick.transform = t;
    }
}

// [r8-perf] 进度/时长文本秒级去重：整秒没变就不格式化、也不给 UILabel 赋值。
// 原实现每次播放状态通知（0.25s 一条）都要 fmtTime 分配两个 NSString 并 setText，播放中约 8 次/秒的白活。
- (void)updateTimeTextCur:(NSTimeInterval)cur tot:(NSTimeInterval)tot updateTot:(BOOL)updateTot {
    NSInteger cs = (NSInteger)cur;
    if (cs != _lastCurSec) {
        _lastCurSec = cs;
        NSString *t = [self fmtTime:cur];
        if (![_timeCur.text isEqualToString:t]) _timeCur.text = t;
    }
    if (!updateTot) return;
    NSInteger ts = (NSInteger)tot;
    if (ts != _lastTotSec) {
        _lastTotSec = ts;
        NSString *t = [self fmtTime:tot];
        if (![_timeTot.text isEqualToString:t]) _timeTot.text = t;
    }
}

- (NSString *)fmtTime:(NSTimeInterval)t {
    if (t <= 0 || t != t) return @"0:00";
    int s = (int)t;
    return [NSString stringWithFormat:@"%d:%02d", s / 60, s % 60];
}

@end
