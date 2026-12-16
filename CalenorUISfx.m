// CalenorUISfx.m — R23：4 个「碎裂清脆」音（tap / toggle / page / panel），INCBIN 内嵌，AVAudioPlayer 复用池。
// 碎裂感来源：3–4 个错开 3–9ms 的 2.6k–5.2k 高频"玻璃片" + 极短带通毛刺 + 200–300Hz 低频体感；
// 每声 2ms 淡入、指数尾音，RMS 统一拉到 −15~−16dBFS，峰值 ≤0.90FS，无削波。
#import "CalenorUISfx.h"
#import "CalenorConfig.h"
#define INCBIN_SILENCE_BITCODE_WARNING
#import "incbin.h"
#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

INCBIN(sfxTap, "Calenor_resources/CalenorSfx/ui_tap.wav");
INCBIN(sfxToggle, "Calenor_resources/CalenorSfx/ui_toggle.wav");
INCBIN(sfxPage, "Calenor_resources/CalenorSfx/ui_page.wav");
INCBIN(sfxPanel, "Calenor_resources/CalenorSfx/ui_panel.wav");
// R25：播放/暂停（低频咚）与上一首/下一首（更轻更快）。
// 资源由 gen_sfx.py 按本文件头注释的同一配方合成（单声道/16bit/44100Hz，RMS -15.5 / -18.5 dBFS，峰值 < 0.90FS，无削波）。
INCBIN(sfxPlay, "Calenor_resources/CalenorSfx/ui_play.wav");
INCBIN(sfxTrack, "Calenor_resources/CalenorSfx/ui_track.wav");

@interface CalenorUISfx ()
@property (nonatomic, strong, nullable) NSArray *players; // 6 个
@property (nonatomic, assign) BOOL bootstrapped;
@property (nonatomic, assign) NSInteger lastIdx;
@property (nonatomic, assign) NSTimeInterval lastPlayedAt;
@property (nonatomic, assign) NSTimeInterval lastAnyAt;
@end

static IMP gCalenorOrigSendAction = NULL;

@implementation CalenorUISfx

+ (instancetype)shared {
    static CalenorUISfx *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[CalenorUISfx alloc] init]; });
    return s;
}

+ (void)play:(CalenorSfxKind)kind { [[self shared] playKind:kind]; }

+ (NSTimeInterval)now { return [NSProcessInfo processInfo].systemUptime; }

+ (void)playClickIfSilentSince:(NSTimeInterval)mark {
    CalenorUISfx *s = [self shared];
    if (s.lastAnyAt > mark) return; // 动作内部已发过声（开关/翻页/面板），不再叠一层点击
    [s playKind:CalenorSfxClick];
}

#pragma mark - 全局兜底：UIControl 点按补声

+ (void)installGlobalTapHook {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class cls = [UIControl class];
        SEL sel = @selector(sendAction:to:forEvent:);
        Method m = class_getInstanceMethod(cls, sel);
        if (!m) return;
        gCalenorOrigSendAction = method_getImplementation(m);
        IMP newImp = imp_implementationWithBlock(^(UIControl *control, SEL action, id target, UIEvent *event) {
            BOOL (*orig)(id, SEL, SEL, id, UIEvent *) = (void *)gCalenorOrigSendAction;
            BOOL result = orig(control, @selector(sendAction:to:forEvent:), action, target, event);
            @try {
                if (!event || event.type != UIEventTypeTouches) return result;
                UITouch *touch = event.allTouches.anyObject;
                if (!touch || touch.phase != UITouchPhaseEnded) return result;
                UIWindow *w = control.window;
                if (!w || w.hidden || w.alpha < 0.05) return result;
                // 只接管插件自己的高层级窗（悬浮球 Alert+50、控制台 Alert+150），不碰宿主游戏 UI
                if (w.windowLevel < UIWindowLevelAlert - 1.0) return result;
                if (!control.isEnabled) return result;
                // 滑条：拖动已有 Slider 音，松手不再补点击，免得一声动作两响
                if ([control isKindOfClass:[UISlider class]]) return result;
                [CalenorUISfx playClickIfSilentSince:[CalenorUISfx now] - 0.05];
            } @catch (__unused NSException *e) {
            }
            return result;
        });
        class_replaceMethod(cls, sel, newImp, method_getTypeEncoding(m));
    });
}

#pragma mark - 索引映射（6 个音覆盖全部事件）

- (NSInteger)kindIndexForKind:(CalenorSfxKind)kind {
    switch (kind) {
        case CalenorSfxOpen:    return 3; // panel
        case CalenorSfxClose:   return 3; // panel（同一材料，开/关都响）
        case CalenorSfxOn:      return 1; // toggle
        case CalenorSfxOff:     return 1; // toggle
        case CalenorSfxClick:   return 0; // tap
        case CalenorSfxPage:    return 2; // page
        case CalenorSfxSlider:  return 0; // tap（极短，拖动不吵）
        case CalenorSfxSuccess: return 2; // page（成功用亮一档的翻页音）
        case CalenorSfxTrack:   return 4; // R25：track（更轻更快）
        case CalenorSfxPlay:    return 5; // R25：play（带低频咚）
    }
    return -1;
}

- (void)playKind:(CalenorSfxKind)kind {
    if ([[CalenorConfig shared] boolForKey:@"ui_sfx_on" default:YES] == NO) return;
    if ([[CalenorConfig shared] perfMode]) return;
    NSInteger k = [self kindIndexForKind:kind];
    if (k < 0) return;
    NSTimeInterval now = [CalenorUISfx now];
    // 同一声在 40ms 内被多条链路各调一次时，只保留第一声
    if (k == self.lastIdx && now - self.lastPlayedAt < 0.04) return;
    self.lastIdx = k;
    self.lastPlayedAt = now;
    self.lastAnyAt = now;

    if (!self.players) [self bootstrapPlayers];
    if (k >= (NSInteger)self.players.count) return;
    AVAudioPlayer *p = self.players[(NSUInteger)k];
    if (![p isKindOfClass:[AVAudioPlayer class]]) return;
    [p setCurrentTime:0];
    [p play];
}

- (AVAudioPlayer *)playerFromData:(const void *)bytes length:(unsigned int)length {
    if (!bytes || length == 0) return nil;
    NSData *data = [NSData dataWithBytesNoCopy:(void *)bytes length:length freeWhenDone:NO];
    return [[AVAudioPlayer alloc] initWithData:data error:NULL];
}

- (void)bootstrapPlayers {
    if (self.bootstrapped) return;
    self.bootstrapped = YES;

    NSMutableArray *arr = [NSMutableArray arrayWithCapacity:6];
    const void *bytes[6] = { gsfxTapData, gsfxToggleData, gsfxPageData, gsfxPanelData, gsfxTrackData, gsfxPlayData };
    const unsigned int sizes[6] = { gsfxTapSize, gsfxToggleSize, gsfxPageSize, gsfxPanelSize, gsfxTrackSize, gsfxPlaySize };
    for (NSInteger i = 0; i < 6; i++) {
        AVAudioPlayer *p = [self playerFromData:bytes[i] length:sizes[i]];
        p.volume = 0.68; // R23：音效已等响归一（-15~-16dBFS），0.62→0.68 让"清脆"更明确
        p.numberOfLoops = 0;
        [arr addObject:p ?: [NSNull null]];
    }
    self.players = arr;
}

@end
