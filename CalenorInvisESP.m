// CalenorInvisESP.m — R143 隐身显形框 + 中文女声语音（运行时只读扫描 + 2D 投影绘制）。
#import "CalenorInvisESP.h"
#import "CalenorOverlay.h"
#import "CalenorConfig.h"
#import "CalenorGameCamera.h"
#import <AVFoundation/AVFoundation.h>
#import <simd/simd.h>
#import <mach/mach.h>
#import <QuartzCore/QuartzCore.h>
#include <math.h>
#include <string.h>

static NSString *const kESPOnKey = @"invis_esp_on";
static NSString *const kESPBoxScaleKey = @"invis_box_scale";
static NSString *const kESPVoiceKey = @"invis_voice_on";
static NSString *const kESPDebugAllKey = @"invis_esp_debug_all";

#pragma mark - 只读内存辅助

static BOOL ESPReadBytes(uint64_t addr, void *out, size_t size) {
    if (!addr || !out || size == 0) return NO;
    vm_size_t copied = 0;
    kern_return_t kr = vm_read_overwrite(mach_task_self(), (vm_address_t)addr, (vm_size_t)size,
                                         (vm_address_t)out, &copied);
    return kr == KERN_SUCCESS && copied == size;
}

static uint64_t ESPReadU64(uint64_t addr) {
    if (addr < 0x1000ULL || (addr & 7ULL) != 0) return 0;
    uint64_t v = 0;
    if (!ESPReadBytes(addr, &v, sizeof(v))) return 0;
    return v;
}

static int ESPReadU8(uint64_t addr) {
    if (!addr) return -1;
    uint8_t v = 0;
    if (!ESPReadBytes(addr, &v, 1)) return -1;
    return (int)v;
}

/// 设备端标定日志：Documents/CalenorESP.log（>256KB 自动重写；只在「显形全部玩家（调试）」开启时写）
static void ESPDiagLog(NSString *line) {
    if (!line.length) return;
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (!docs.length) return;
    NSString *path = [docs stringByAppendingPathComponent:@"CalenorESP.log"];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSDictionary *attrs = [fm attributesOfItemAtPath:path error:nil];
    if ([attrs[NSFileSize] unsignedLongLongValue] > 256 * 1024) [fm removeItemAtPath:path error:nil];
    NSData *data = [[line stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
    if (![fm fileExistsAtPath:path]) {
        [fm createFileAtPath:path contents:data attributes:nil];
    } else {
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
        if (fh) { [fh seekToEndOfFile]; [fh writeData:data]; [fh closeFile]; }
    }
}

static BOOL ESPReadCString(uint64_t addr, char *dst, size_t cap) {
    if (!dst || cap == 0) return NO;
    dst[0] = '\0';
    if (addr < 0x1000ULL) return NO;
    size_t maxLen = cap - 1;
    if (maxLen > 56) maxLen = 56;
    size_t off = 0;
    while (off < maxLen) {
        char chunk[8] = {0};
        size_t want = (maxLen - off) < 8 ? (maxLen - off) : 8;
        if (!ESPReadBytes(addr + off, chunk, want)) break;
        for (size_t i = 0; i < want; i++) {
            if (chunk[i] == '\0') { dst[off + i] = '\0'; return YES; }
            dst[off + i] = chunk[i];
        }
        off += want;
    }
    dst[off] = '\0';
    return off > 0;
}

/// RTTI 类名：obj → vptr → typeinfo(vptr-8) → namePtr(typeinfo+8) → C 字符串。
/// 与 FHGameHook 已验证的解码口径一致；vptr 必须落在主程序镜像的数据区，避免误读野指针。
static NSString *ESPClassName(uint64_t obj, uint64_t base) {
    if (!obj || (obj & 7ULL) != 0) return nil;
    uint64_t vptr = ESPReadU64(obj);
    if (!vptr) return nil;
    if (vptr < base + 0xC000000ULL || vptr >= base + 0x120000000ULL) return nil;
    uint64_t tiRaw = ESPReadU64(vptr - 8ULL);
    if (!tiRaw || (tiRaw >> 63)) return nil;
    uint64_t ti = 0x100000000ULL + (tiRaw & 0xFFFFFFFFFFFFULL);
    uint64_t nameRaw = ESPReadU64(ti + 8ULL);
    if (!nameRaw || (nameRaw >> 63)) return nil;
    uint64_t namePtr = 0x100000000ULL + (nameRaw & 0xFFFFFFFFFFFFULL);
    char buf[56];
    if (!ESPReadCString(namePtr, buf, sizeof(buf)) || buf[0] == '\0') return nil;
    return [NSString stringWithUTF8String:buf];
}

static BOOL ESPIsPlayerClassName(NSString *cn) {
    if (!cn.length) return NO;
    if ([cn containsString:@"LocalPlayer"]) return NO;
    return [cn hasSuffix:@"Player"] || [cn containsString:@"Player"];
}

static BOOL ESPReadAABB(uint64_t entity, float center[3], float half[3]) {
    uint64_t boxp = ESPReadU64(entity + 0x290ULL);
    if (!boxp) return NO;
    float b[6] = {0, 0, 0, 0, 0, 0};
    if (!ESPReadBytes(boxp, b, sizeof(b))) return NO;
    for (int i = 0; i < 6; i++) {
        if (!isfinite(b[i])) return NO;
    }
    for (int i = 0; i < 3; i++) {
        if (b[i] > b[i + 3]) return NO;
        float size = b[i + 3] - b[i];
        if (!(size >= 0.0f) || size > 16.0f) return NO;
        center[i] = 0.5f * (b[i] + b[i + 3]);
        half[i] = 0.5f * size;
    }
    return YES;
}

/// 名字发现（启发式，未真机验证）：在 Player 对象前 0x600 字节里找指向 2~16 位可打印 ASCII 名字串的指针。
static NSString *ESPFindPlayerName(uint64_t entity, uint64_t base) {
    char best[24] = {0};
    for (uint64_t off = 0x80; off < 0x600; off += 8) {
        uint64_t p = ESPReadU64(entity + off);
        if (p < 0x100000000ULL || p >= 0x00007FFFFFFFFFFFULL) continue;
        if (p >= base && p < base + 0x160000000ULL) continue;
        char buf[24] = {0};
        if (!ESPReadCString(p, buf, sizeof(buf))) continue;
        size_t len = strlen(buf);
        if (len < 2 || len > 16) continue;
        BOOL ok = YES;
        for (size_t i = 0; i < len; i++) {
            char c = buf[i];
            BOOL alnum = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_';
            if (!alnum) { ok = NO; break; }
        }
        if (ok) { memcpy(best, buf, sizeof(best)); best[sizeof(best) - 1] = '\0'; break; }
    }
    return best[0] ? [NSString stringWithUTF8String:best] : nil;
}

/// 隐身 / 旁观判定占位（待真机标定）：目前没有经真机验证的隐藏标志偏移，保守返回 NO，
/// 避免把普通玩家误标成隐身。真机联调期用 invis_esp_debug_all 走通全链路。
static BOOL ESPIsHiddenTarget(__unused uint64_t entity, __unused uint64_t base) {
    return NO;
}

#pragma mark - 穿透窗与绘制视图

@interface CalenorESPWindow : UIWindow
@end
@implementation CalenorESPWindow
- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeMainWindow { return NO; }
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    (void)point; (void)event;
    return nil; // 整窗穿透
}
@end

@interface CalenorESPDrawBox : NSObject
@property (nonatomic, assign) CGRect rect;
@property (nonatomic, assign) BOOL bright;
@end
@implementation CalenorESPDrawBox
@end

@interface CalenorInvisESPView : UIView
- (void)setBoxes:(NSArray<CalenorESPDrawBox *> *)boxes;
@end

@implementation CalenorInvisESPView {
    NSArray<CalenorESPDrawBox *> *_boxes;
}
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.backgroundColor = UIColor.clearColor;
        self.userInteractionEnabled = NO;
        self.opaque = NO;
        self.contentMode = UIViewContentModeRedraw;
    }
    return self;
}
- (void)setBoxes:(NSArray<CalenorESPDrawBox *> *)boxes {
    if (_boxes == boxes) return;
    _boxes = boxes;
    [self setNeedsDisplay];
}
- (void)drawRect:(CGRect)rect {
    (void)rect;
    if (_boxes.count == 0) return;
    for (CalenorESPDrawBox *box in _boxes) {
        CGRect r = box.rect;
        if (r.size.width < 4.0 || r.size.height < 4.0) continue;
        CGFloat arm = MIN(MIN(r.size.width * 0.30, r.size.height * 0.30), 22.0);
        if (arm < 3.0) arm = 3.0;
        UIBezierPath *p = [UIBezierPath bezierPath];
        // 左上
        [p moveToPoint:CGPointMake(CGRectGetMinX(r), CGRectGetMinY(r) + arm)];
        [p addLineToPoint:CGPointMake(CGRectGetMinX(r), CGRectGetMinY(r))];
        [p addLineToPoint:CGPointMake(CGRectGetMinX(r) + arm, CGRectGetMinY(r))];
        // 右上
        [p moveToPoint:CGPointMake(CGRectGetMaxX(r) - arm, CGRectGetMinY(r))];
        [p addLineToPoint:CGPointMake(CGRectGetMaxX(r), CGRectGetMinY(r))];
        [p addLineToPoint:CGPointMake(CGRectGetMaxX(r), CGRectGetMinY(r) + arm)];
        // 右下
        [p moveToPoint:CGPointMake(CGRectGetMaxX(r), CGRectGetMaxY(r) - arm)];
        [p addLineToPoint:CGPointMake(CGRectGetMaxX(r), CGRectGetMaxY(r))];
        [p addLineToPoint:CGPointMake(CGRectGetMaxX(r) - arm, CGRectGetMaxY(r))];
        // 左下
        [p moveToPoint:CGPointMake(CGRectGetMinX(r) + arm, CGRectGetMaxY(r))];
        [p addLineToPoint:CGPointMake(CGRectGetMinX(r), CGRectGetMaxY(r))];
        [p addLineToPoint:CGPointMake(CGRectGetMinX(r), CGRectGetMaxY(r) - arm)];
        p.lineWidth = box.bright ? 3.4 : 2.5;
        p.lineCapStyle = kCGLineCapRound;
        p.lineJoinStyle = kCGLineJoinRound;
        [[UIColor colorWithWhite:1.0 alpha:box.bright ? 1.0 : 0.90] setStroke];
        [p stroke];

        // 中央红色「！」
        CGFloat fs = MIN(MAX(r.size.height * 0.42, 15.0), 48.0);
        UIFont *f = [UIFont systemFontOfSize:fs weight:UIFontWeightHeavy];
        NSDictionary *attrs = @{
            NSFontAttributeName: f,
            NSForegroundColorAttributeName: [UIColor colorWithRed:1.0 green:0.15 blue:0.13 alpha:1.0]
        };
        CGSize ts = [@"!" sizeWithAttributes:attrs];
        CGRect tr = CGRectMake(CGRectGetMidX(r) - ts.width * 0.5,
                               CGRectGetMidY(r) - ts.height * 0.5,
                               ts.width, ts.height);
        [@"!" drawInRect:tr withAttributes:attrs];
    }
}
@end

#pragma mark - 目标模型

@interface CalenorESPTarget : NSObject
@property (nonatomic, assign) uint64_t entity;
@property (nonatomic, assign) simd_float3 center;
@property (nonatomic, assign) simd_float3 half;
@property (nonatomic, copy, nullable) NSString *name;
@property (nonatomic, copy, nullable) NSString *className;
@property (nonatomic, assign) BOOL hidden;
@property (nonatomic, assign) CFTimeInterval lastSpoken;
@end
@implementation CalenorESPTarget
@end

#pragma mark - 中心管理

@interface CalenorInvisESPCenter ()
- (void)restoreFromConfigIfNeeded;
- (void)ensureWindowAndView;
- (void)startLink;
- (void)stopLink;
- (void)suspendForBackground;
- (void)resumeFromForeground;
- (void)scanEntitiesWithWorld:(uint64_t)world player:(uint64_t)player base:(uint64_t)base;
- (void)maybeSpeakForTargets:(NSArray<CalenorESPTarget *> *)speakable origin:(float *)origin;
- (void)tick:(CADisplayLink *)link;
@end

@implementation CalenorInvisESPCenter {
    CalenorESPWindow *_window;
    CalenorInvisESPView *_view;
    CADisplayLink *_link;
    CFTimeInterval _lastT;
    CFTimeInterval _lastScan;
    BOOL _perfPaused;
    BOOL _restored;
    NSInteger _retryCount;
    NSMutableArray<CalenorESPTarget *> *_targets;
    uint64_t _lastWorld;
    uint64_t _lastPlayer;
    CFTimeInterval _lastVoiceAt;
    AVSpeechSynthesizer *_synth;
    NSUInteger _scanCount;
    NSUInteger _lastDiscovered;
    NSUInteger _lastHidden;
    NSString *_lastStatus;
    CFTimeInterval _lastDiagAt;
}

+ (void)load {
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidFinishLaunchingNotification
                                                      object:nil queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(__unused NSNotification *n) {
        [[CalenorInvisESPCenter shared] restoreFromConfigIfNeeded];
    }];
    if (@available(iOS 13.0, *)) {
        [[NSNotificationCenter defaultCenter] addObserverForName:UISceneDidActivateNotification
                                                          object:nil queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(__unused NSNotification *n) {
            [[CalenorInvisESPCenter shared] restoreFromConfigIfNeeded];
        }];
    }
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidEnterBackgroundNotification
                                                      object:nil queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(__unused NSNotification *n) {
        [[CalenorInvisESPCenter shared] suspendForBackground];
    }];
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationWillEnterForegroundNotification
                                                      object:nil queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(__unused NSNotification *n) {
        [[CalenorInvisESPCenter shared] resumeFromForeground];
    }];
}

+ (instancetype)shared {
    static CalenorInvisESPCenter *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[CalenorInvisESPCenter alloc] init];
        inst->_targets = [NSMutableArray array];
        inst->_synth = [[AVSpeechSynthesizer alloc] init];
        inst->_lastStatus = @"未开始";
    });
    return inst;
}

- (void)restoreFromConfigIfNeeded {
    if (_restored) return;
    UIWindowScene *scene = CalenorActiveWindowScene();
    if (!scene) {
        if (_retryCount < 15) {
            _retryCount++;
            __weak typeof(self) weakSelf = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ [weakSelf restoreFromConfigIfNeeded]; });
        }
        return;
    }
    _restored = YES;
    if ([[CalenorConfig shared] boolForKey:kESPOnKey default:NO]) {
        [self setEnabled:YES];
    }
}

- (BOOL)isEnabled {
    return [[CalenorConfig shared] boolForKey:kESPOnKey default:NO];
}

- (void)ensureWindowAndView {
    if (!_window) {
        CGRect b = CalenorScreenBounds(nil);
        _window = [[CalenorESPWindow alloc] initWithFrame:b];
        _window.windowLevel = UIWindowLevelAlert + 88.0; // 雾团(86)之上、飘雪(90)之下
        _window.backgroundColor = UIColor.clearColor;
        UIViewController *vc = [UIViewController new];
        vc.view.backgroundColor = UIColor.clearColor;
        vc.view.userInteractionEnabled = NO;
        _window.rootViewController = vc;
        if (@available(iOS 13.0, *)) { _window.windowScene = CalenorActiveWindowScene(); }
    }
    if (!_view) {
        _view = [[CalenorInvisESPView alloc] initWithFrame:_window.rootViewController.view.bounds];
        _view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [_window.rootViewController.view addSubview:_view];
    }
}

- (void)setEnabled:(BOOL)on {
    CalenorConfig *cfg = [CalenorConfig shared];
    [cfg setBool:on forKey:kESPOnKey];
    [cfg saveNow];
    if (on) {
        [self ensureWindowAndView];
        if (cfg.perfMode) {
            _perfPaused = YES;
            _window.hidden = YES;
            [self stopLink];
            return;
        }
        _window.hidden = NO;
        _view.hidden = NO;
        _lastScan = 0;
        _perfPaused = NO;
        [self startLink];
    } else {
        [self stopLink];
        [_view setBoxes:@[]];
        _window.hidden = YES;
        [_targets removeAllObjects];
        if (_synth.isSpeaking) [_synth stopSpeakingAtBoundary:AVSpeechBoundaryImmediate];
    }
}

- (void)startLink {
    if (_link) return;
    _lastT = 0;
    _link = [CADisplayLink displayLinkWithTarget:self selector:@selector(tick:)];
    if (@available(iOS 15.0, *)) {
        _link.preferredFrameRateRange = CAFrameRateRangeMake(10.0, 20.0, 15.0);
    } else {
        _link.preferredFramesPerSecond = 15;
    }
    [_link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}

- (void)stopLink {
    [_link invalidate];
    _link = nil;
    _lastT = 0;
}

- (void)suspendForBackground {
    [self stopLink];
}
- (void)resumeFromForeground {
    if ([self isEnabled] && !_perfPaused && _window && !_window.hidden) [self startLink];
}

- (void)applyPerfMode {
    CalenorConfig *cfg = [CalenorConfig shared];
    if (cfg.perfMode) {
        _perfPaused = YES;
        [self stopLink];
        [_view setBoxes:@[]];
        _window.hidden = YES;
        if (_synth.isSpeaking) [_synth stopSpeakingAtBoundary:AVSpeechBoundaryImmediate];
    } else if ([self isEnabled]) {
        [self ensureWindowAndView];
        _perfPaused = NO;
        _window.hidden = NO;
        _view.hidden = NO;
        _lastScan = 0;
        [self startLink];
    }
}

- (void)reloadAppearance {
    // 框大小/语音开关在每帧/触发时读取配置，无需重建；这里只刷新一次显示。
    [_view setNeedsDisplay];
}

- (BOOL)linkActive { return _link != nil; }

- (NSString *)statusReport {
    CalenorConfig *cfg = [CalenorConfig shared];
    return [NSString stringWithFormat:@"ESP[运行=%@ 扫描=%lu 发现=%@ 隐藏=%@ 调试全显=%@ 状态=%@]",
            _link ? @"是" : @"否", (unsigned long)_scanCount,
            _lastDiscovered ? [NSString stringWithFormat:@"%lu", (unsigned long)_lastDiscovered] : @"0",
            _lastHidden ? [NSString stringWithFormat:@"%lu", (unsigned long)_lastHidden] : @"0",
            [cfg boolForKey:kESPDebugAllKey default:NO] ? @"开" : @"关",
            _lastStatus ?: @"-"];
}

- (NSString *)diagnosticReport {
    NSMutableString *s = [NSMutableString string];
    [s appendFormat:@"%@\n", [self statusReport]];
    [s appendFormat:@"世界=%llx 玩家=%llx 相机=%s 目标数=%lu\n",
     _lastWorld, _lastPlayer, (_lastWorld ? "已就绪" : "未就绪"), (unsigned long)_targets.count];
    NSUInteger n = 0;
    for (CalenorESPTarget *t in _targets) {
        if (n++ >= 8) {
            [s appendFormat:@"  …还有 %lu 个未显示\n", (unsigned long)(_targets.count - 8)];
            break;
        }
        int b1cd = ESPReadU8(t.entity + 0x1cdULL), b1ce = ESPReadU8(t.entity + 0x1ceULL);
        int b2e1 = ESPReadU8(t.entity + 0x2e1ULL), b2e4 = ESPReadU8(t.entity + 0x2e4ULL);
        int b1988 = ESPReadU8(t.entity + 0x1988ULL), b1989 = ESPReadU8(t.entity + 0x1989ULL);
        int b1a3e = ESPReadU8(t.entity + 0x1a3eULL), b1a3f = ESPReadU8(t.entity + 0x1a3fULL);
        int b1984 = ESPReadU8(t.entity + 0x1984ULL), b1492 = ESPReadU8(t.entity + 0x1492ULL);
        [s appendFormat:@"  %@|%@ 隐=%d 位置(%.1f,%.1f,%.1f) 字节[1cd:%d 1ce:%d 2e1:%d 2e4:%d 1988:%d 1989:%d 1a3e:%d 1a3f:%d 1984:%d 1492:%d]\n",
         t.className ?: @"-", t.name ?: @"-", t.hidden ? 1 : 0,
         t.center.x, t.center.y, t.center.z,
         b1cd, b1ce, b2e1, b2e4, b1988, b1989, b1a3e, b1a3f, b1984, b1492];
    }
    if (_targets.count == 0) [s appendString:@"  (暂无目标：等待世界/相机就绪，或先开启「显形全部玩家（调试）」)\n"];
    return s;
}

#pragma mark 扫描与投影

- (void)scanEntitiesWithWorld:(uint64_t)world player:(uint64_t)player base:(uint64_t)base {
    _scanCount++;
    NSMutableDictionary<NSNumber *, NSString *> *found = [NSMutableDictionary dictionary];
    uint64_t holderVts[5] = {
        base + 0xef5d180ULL,   // ActorManager
        base + 0xef5eed0ULL,   // ActorManagerProxy
        base + 0xef5ecf0ULL,   // ClientActorManagerProxy
        base + 0xee90208ULL,   // ServerActorManagerProxy
        base + 0xebf0e18ULL    // World::WorldPlayerListTracker
    };
    NSMutableArray<NSNumber *> *holders = [NSMutableArray array];
    NSMutableSet<NSNumber *> *holderSeen = [NSMutableSet set];
    void (^addHolder)(uint64_t) = ^(uint64_t p) {
        if (!p || [holderSeen containsObject:@(p)] || holders.count >= 16) return;
        [holderSeen addObject:@(p)];
        [holders addObject:@(p)];
    };
    if (world) {
        addHolder(world);
        NSMutableArray<NSNumber *> *l1Objs = [NSMutableArray array];
        // 一级：Level 字段窗里直接指向已知 ActorManager / PlayerListTracker vtable 对象的指针；
        // 其余堆指针先收进 l1Objs，供二级下钻（Dimension / Region / 子管理器等）。
        for (uint64_t off = 0; off < 0xA00; off += 8) {
            uint64_t p = ESPReadU64(world + off);
            if (p < 0x100000000ULL || p >= 0x00007FFFFFFFFFFFULL) continue;
            uint64_t vt = ESPReadU64(p);
            if (!vt) continue;
            BOOL isHolder = NO;
            for (int i = 0; i < 5; i++) {
                if (vt == holderVts[i]) { addHolder(p); isHolder = YES; break; }
            }
            if (!isHolder && l1Objs.count < 32) [l1Objs addObject:@(p)];
        }
        // 二级：对 Level 字段里的对象再解一层（前 0x120 字节）找持有者
        for (NSNumber *on in l1Objs) {
            uint64_t obj = on.unsignedLongLongValue;
            for (uint64_t off = 0; off < 0x120; off += 8) {
                uint64_t p = ESPReadU64(obj + off);
                if (p < 0x100000000ULL || p >= 0x00007FFFFFFFFFFFULL) continue;
                uint64_t vt = ESPReadU64(p);
                if (!vt) continue;
                for (int i = 0; i < 5; i++) {
                    if (vt == holderVts[i]) { addHolder(p); break; }
                }
            }
        }
    }
    for (NSNumber *hn in holders) {
        uint64_t h = hn.unsignedLongLongValue;
        uint64_t maxOff = (h == world) ? 0xA00 : 0x320;
        for (uint64_t off = 0; off < maxOff; off += 8) {
            uint64_t p = ESPReadU64(h + off);
            if (p < 0x100000000ULL || p >= 0x00007FFFFFFFFFFFULL) continue;
            NSString *cn = ESPClassName(p, base);
            if (ESPIsPlayerClassName(cn)) { found[@(p)] = cn; }
            // 兼容 std::vector<Actor*> 三元组 {begin, end, cap}
            uint64_t e = ESPReadU64(h + off + 8);
            uint64_t cap = ESPReadU64(h + off + 16);
            if (e > p && ((e - p) % 8) == 0 && (e - p) <= 0x1000 && cap >= e && cap < 0x00007FFFFFFFFFFFULL) {
                NSUInteger n = (NSUInteger)((e - p) / 8);
                for (NSUInteger i = 0; i < n && i < 256; i++) {
                    uint64_t ep = ESPReadU64(p + (uint64_t)i * 8);
                    if (ep < 0x100000000ULL || ep >= 0x00007FFFFFFFFFFFULL) continue;
                    NSString *ecn = ESPClassName(ep, base);
                    if (ESPIsPlayerClassName(ecn)) { found[@(ep)] = ecn; }
                }
            }
        }
    }
    // 合并：保留上次已发现对象的名字/冷却，再刷新几何与隐身判定
    NSMutableArray<CalenorESPTarget *> *next = [NSMutableArray array];
    NSUInteger hiddenCount = 0;
    for (NSNumber *key in found) {
        uint64_t ent = key.unsignedLongLongValue;
        if (ent == player) continue;
        float center[3], half[3];
        if (!ESPReadAABB(ent, center, half)) continue;
        if (half[0] <= 0.001f && half[1] <= 0.001f && half[2] <= 0.001f) continue;
        CalenorESPTarget *t = nil;
        for (CalenorESPTarget *old in _targets) {
            if (old.entity == ent) { t = old; break; }
        }
        if (!t) {
            t = [CalenorESPTarget new];
            t.entity = ent;
        }
        NSString *ecn = [found objectForKey:key];
        if (ecn.length) t.className = ecn;
        if (half[0] < 0.2f) half[0] = 1.7f; // 有些实体盒可能只给位置：保底玩家宽度
        if (half[1] < 0.6f) half[1] = 0.9f;
        if (half[2] < 0.2f) half[2] = 1.7f;
        t.center = simd_make_float3(center[0], center[1], center[2]);
        t.half = simd_make_float3(half[0], half[1], half[2]);
        if (!t.name) t.name = ESPFindPlayerName(ent, base);
        t.hidden = ESPIsHiddenTarget(ent, base);
        if (t.hidden) hiddenCount++;
        [next addObject:t];
    }
    _targets = next;
    _lastDiscovered = found.count;
    _lastHidden = hiddenCount;
    _lastStatus = [NSString stringWithFormat:@"世界=%llx 持有者=%lu 发现=%lu",
                   (unsigned long long)world, (unsigned long)holders.count, (unsigned long)found.count];
    // 设备端标定日志（仅调试全显开启时写）：记录发现实体与候选标志字节，供后续标定隐身/旁观判定
    if ([[CalenorConfig shared] boolForKey:kESPDebugAllKey default:NO]) {
        CFTimeInterval now = CACurrentMediaTime();
        if (now - _lastDiagAt >= 2.0) {
            _lastDiagAt = now;
            NSMutableString *line = [NSMutableString stringWithFormat:@"[CalenorESP] t=%.1f %@ 持有者=%lu",
                                     [[NSDate date] timeIntervalSince1970], _lastStatus, (unsigned long)holders.count];
            NSUInteger n = 0;
            for (CalenorESPTarget *t in next) {
                if (n++ >= 12) break;
                int b1cd = ESPReadU8(t.entity + 0x1cdULL);
                int b1ce = ESPReadU8(t.entity + 0x1ceULL);
                int b2e1 = ESPReadU8(t.entity + 0x2e1ULL);
                int b2e4 = ESPReadU8(t.entity + 0x2e4ULL);
                int b1988 = ESPReadU8(t.entity + 0x1988ULL);
                int b1989 = ESPReadU8(t.entity + 0x1989ULL);
                int b1a3e = ESPReadU8(t.entity + 0x1a3eULL);
                int b1a3f = ESPReadU8(t.entity + 0x1a3fULL);
                int b1984 = ESPReadU8(t.entity + 0x1984ULL);
                int b1492 = ESPReadU8(t.entity + 0x1492ULL);
                [line appendFormat:@"\n  ent=0x%llx cls=%@ name=%@ c=(%.1f,%.1f,%.1f) h=(%.1f,%.1f,%.1f) bytes[1cd:%d 1ce:%d 2e1:%d 2e4:%d 1988:%d 1989:%d 1a3e:%d 1a3f:%d 1984:%d 1492:%d]",
                 (unsigned long long)t.entity, t.className ?: @"-", t.name ?: @"-",
                 t.center.x, t.center.y, t.center.z, t.half.x, t.half.y, t.half.z,
                 b1cd, b1ce, b2e1, b2e4, b1988, b1989, b1a3e, b1a3f, b1984, b1492];
            }
            ESPDiagLog(line);
            NSLog(@"%@", line);
        }
    }
}

static BOOL ESPProjectPoint(const CalenorWLCamera *camera, simd_float3 p, CGSize viewport, CGPoint *out) {
    if (!camera || !out) return NO;
    simd_float4x4 pose = camera->cameraToWorld;
    simd_float3 eye = pose.columns[3].xyz;
    simd_float3 d = p - eye;
    float cx = simd_dot(pose.columns[0].xyz, d);
    float cy = simd_dot(pose.columns[1].xyz, d);
    float cz = simd_dot(pose.columns[2].xyz, d);
    simd_float4 clip = simd_mul(camera->projection, simd_make_float4(cx, cy, cz, 1.0f));
    if (!(clip.w > 0.001f) || !isfinite(clip.x) || !isfinite(clip.y) || !isfinite(clip.w)) return NO;
    float nx = clip.x / clip.w;
    float ny = clip.y / clip.w;
    out->x = (1.0 + nx) * 0.5 * viewport.width;
    out->y = (1.0 - ny) * 0.5 * viewport.height;
    return YES;
}

#pragma mark 语音

static AVSpeechSynthesisVoice *ESPBestChineseVoice(void) {
    AVSpeechSynthesisVoice *best = nil;
    NSInteger bestScore = -1;
    for (AVSpeechSynthesisVoice *v in [AVSpeechSynthesisVoice speechVoices]) {
        if (![v.language hasPrefix:@"zh-CN"] && ![v.language hasPrefix:@"zh_CN"]) continue;
        NSInteger score = 0;
        if (v.quality == AVSpeechSynthesisVoiceQualityEnhanced) score += 4;
        if (@available(iOS 16.0, *)) {
            if (v.quality == AVSpeechSynthesisVoiceQualityPremium) score += 6;
        }
        if (@available(iOS 13.0, *)) {
            if (v.gender == AVSpeechSynthesisVoiceGenderFemale) score += 3;
        }
        if (score > bestScore) { bestScore = score; best = v; }
    }
    return best ?: [AVSpeechSynthesisVoice voiceWithLanguage:@"zh-CN"];
}

- (void)maybeSpeakForTargets:(NSArray<CalenorESPTarget *> *)speakable origin:(float[3])origin {
    CalenorConfig *cfg = [CalenorConfig shared];
    if (![cfg boolForKey:kESPVoiceKey default:YES]) return;
    CFTimeInterval now = CACurrentMediaTime();
    if (now - _lastVoiceAt < 8.0) return;
    CalenorESPTarget *pick = nil;
    float bestD2 = 35.0f * 35.0f;
    for (CalenorESPTarget *t in speakable) {
        if (now - t.lastSpoken < 8.0) continue;
        float dx = t.center.x - origin[0], dy = t.center.y - origin[1], dz = t.center.z - origin[2];
        float d2 = dx * dx + dy * dy + dz * dz;
        if (d2 <= bestD2) { bestD2 = d2; pick = t; }
    }
    if (!pick) return;
    pick.lastSpoken = now;
    _lastVoiceAt = now;
    NSString *nm = pick.name.length ? pick.name : @"玩家";
    NSString *text = [NSString stringWithFormat:@"附近隐身，%@，喵。", nm];
    AVSpeechUtterance *u = [AVSpeechUtterance speechUtteranceWithString:text];
    u.voice = ESPBestChineseVoice();
    u.pitchMultiplier = 1.45f;              // 高音调
    u.rate = AVSpeechUtteranceDefaultSpeechRate * 0.86f; // 稍慢
    u.volume = 0.9f;
    [_synth speakUtterance:u];
    NSLog(@"[CalenorESP] voice: %@", text);
}

#pragma mark 每帧刷新

- (void)tick:(CADisplayLink *)link {
    CalenorConfig *cfg = [CalenorConfig shared];
    if (cfg.perfMode) { [self applyPerfMode]; return; }
    CFTimeInterval now = link.timestamp;
    if (_lastT <= 0.0) _lastT = now;
    CGFloat dt = (CGFloat)(now - _lastT);
    _lastT = now;
    (void)dt;

    CalenorWLCamera camera;
    CalenorGameCameraFrame frame;
    memset(&camera, 0, sizeof(camera));
    memset(&frame, 0, sizeof(frame));
    if (CalenorGameCameraCopyFrame(&camera, &frame) != CalenorGameCameraReady) {
        _lastStatus = @"等待相机就绪";
        [_view setBoxes:@[]];
        return;
    }
    uint64_t base = (uint64_t)CalenorGameCameraImageBase();
    if (!base) { _lastStatus = @"主程序基址未知"; [_view setBoxes:@[]]; return; }
    BOOL worldChanged = (frame.world != _lastWorld || frame.player != _lastPlayer);
    if (worldChanged) {
        [_targets removeAllObjects];
        _lastWorld = frame.world;
        _lastPlayer = frame.player;
        _lastScan = 0;
    }
    if (now - _lastScan >= 0.5 || _targets.count == 0) {
        _lastScan = now;
        [self scanEntitiesWithWorld:frame.world player:frame.player base:base];
        if (_scanCount <= 3 || (_scanCount % 20) == 0) {
            NSLog(@"[CalenorESP] %@", [self statusReport]);
        }
    }

    BOOL debugAll = [cfg boolForKey:kESPDebugAllKey default:NO];
    CGFloat boxScale = [cfg floatForKey:kESPBoxScaleKey default:1.6f];
    boxScale = MIN(MAX(boxScale, 1.0), 3.0);
    CGSize vp = _view.bounds.size;
    if (vp.width < 10.0 || vp.height < 10.0) {
        vp = CalenorScreenBounds(nil).size;
    }
    NSMutableArray<CalenorESPDrawBox *> *boxes = [NSMutableArray array];
    NSMutableArray<CalenorESPTarget *> *speakable = [NSMutableArray array];
    for (CalenorESPTarget *t in _targets) {
        float c[3], h[3];
        ESPReadAABB(t.entity, c, h); // 每帧刷新位置
        if (h[0] < 0.2f) h[0] = 1.7f;
        if (h[1] < 0.6f) h[1] = 0.9f;
        if (h[2] < 0.2f) h[2] = 1.7f;
        t.center = simd_make_float3(c[0], c[1], c[2]);
        t.half = simd_make_float3(h[0], h[1], h[2]);
        BOOL show = t.hidden || debugAll;
        if (!show) continue;
        float ex = h[0] * (float)boxScale, ey = h[1] * (float)boxScale, ez = h[2] * (float)boxScale;
        CGFloat minX = CGFLOAT_MAX, minY = CGFLOAT_MAX, maxX = -CGFLOAT_MAX, maxY = -CGFLOAT_MAX;
        BOOL ok = YES;
        for (int i = 0; i < 8 && ok; i++) {
            simd_float3 p = simd_make_float3(c[0] + ((i & 1) ? ex : -ex),
                                             c[1] + ((i & 2) ? ey : -ey),
                                             c[2] + ((i & 4) ? ez : -ez));
            CGPoint sp;
            if (!ESPProjectPoint(&camera, p, vp, &sp)) { ok = NO; break; }
            minX = MIN(minX, sp.x); maxX = MAX(maxX, sp.x);
            minY = MIN(minY, sp.y); maxY = MAX(maxY, sp.y);
        }
        if (!ok) continue;
        CGRect r = CGRectMake(minX, minY, maxX - minX, maxY - minY);
        CGRect bounds = CGRectMake(0, 0, vp.width, vp.height);
        r = CGRectIntersection(r, CGRectInset(bounds, -6.0, -6.0));
        if (CGRectIsNull(r) || CGRectIsEmpty(r)) continue;
        if (r.size.width < 6.0 || r.size.height < 6.0) continue;
        CalenorESPDrawBox *b = [CalenorESPDrawBox new];
        b.rect = r;
        b.bright = YES; // 2D 投影层始终穿透墙体显示；穿墙更亮（待真机补“是否被遮挡”判定）
        [boxes addObject:b];
        [speakable addObject:t];
    }
    [_view setBoxes:boxes];
    if (_synth && speakable.count > 0 && !_synth.isSpeaking) {
        [self maybeSpeakForTargets:speakable origin:frame.origin];
    }
}

@end
