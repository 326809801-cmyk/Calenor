
// Owns the mutually exclusive 2D/3D modes and feeds 3D from playback snapshots.
#import "CalenorLyricMode.h"
#import "CalenorConfig.h"
#import "CalenorChatLyrics.h"
#import "CalenorWorldLyrics.h"
#import "CalenorPlaybackStore.h"
#import <math.h>

static NSString *const kLyricModeKey = @"lyric_mode";
NSNotificationName const CalenorLyricModeDidChangeNotification = @"CalenorLyricModeDidChange";

@implementation CalenorLyricMode {
    CalenorLyricModeValue _mode;
    BOOL _restored;
    BOOL _suppressedByMenu;
    BOOL _gamePriority;
    long long _lastTrack;
    NSInteger _lastIndex;
    NSString *_lastLine;
    double _lastSongTime;
    double _lastHostTime;
}

+ (instancetype)shared {
    static CalenorLyricMode *instance;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ instance = [CalenorLyricMode new]; });
    return instance;
}

+ (void)load {
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserverForName:UIApplicationDidFinishLaunchingNotification
        object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [[CalenorLyricMode shared] restoreAtLaunch];
        });
    }];
    // R46 兜底一路：App 进入活跃态后 1.1s 若仍未恢复则补一次（覆盖启动通知丢失 / 预热后才激活等情况；
    // 预热态不在进程尚未激活时误建歌词窗；restoreAtLaunch 内 _restored 幂等，正常启动由主路径先完成）。
    [center addObserverForName:UIApplicationDidBecomeActiveNotification
        object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [[CalenorLyricMode shared] restoreAtLaunch];
        });
    }];
    // R46 兜底二路：dylib 若晚于 didFinishLaunching 且 App 已处于活跃态时加载，2.5s 后仍未恢复则补一次。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        UIApplication *app = [UIApplication sharedApplication];
        if (app && app.applicationState == UIApplicationStateActive) [[CalenorLyricMode shared] restoreAtLaunch];
    });
}

- (CalenorLyricModeValue)mode { return _mode; }

- (void)restoreAtLaunch {
    if (_restored) return;
    _restored = YES;
    CalenorConfig *cfg = [CalenorConfig shared];
    id stored = [cfg objectForKey:kLyricModeKey default:nil];
    if (!stored) {
        if ([cfg boolForKey:@"lyr_on" default:NO] || [cfg boolForKey:@"wl_on" default:NO]) _mode = CalenorLyricMode3D;
        else if ([cfg boolForKey:@"lyr2_on" default:NO]) _mode = CalenorLyricMode2D;
        for (NSString *key in @[@"lyr_on", @"lyr2_on", @"wl_on"]) [cfg setBool:NO forKey:key];
    } else {
        NSInteger value = [cfg integerForKey:kLyricModeKey default:CalenorLyricModeOff];
        _mode = MAX(CalenorLyricModeOff, MIN(CalenorLyricMode3D, value));
    }
    if (![stored isEqual:@(_mode)]) {
        [cfg setInteger:_mode forKey:kLyricModeKey];
        [cfg saveNow];
    }
    [self applyMode];
    [NSNotificationCenter.defaultCenter postNotificationName:CalenorLyricModeDidChangeNotification object:self];
}

- (void)setMode:(CalenorLyricModeValue)mode {
    if (mode < CalenorLyricModeOff || mode > CalenorLyricMode3D) return;
    if (_restored && _mode == mode) {
        // R46：再次点选当前模式 = 幂等重应用一次（宿主窗丢失/抑制态异常/切歌竞态导致歌词不回显时的手动自愈入口；
        // 旧实现直接 return，用户只能切走再切回来）。
        [self applyMode];
        return;
    }
    _restored = YES;
    _mode = mode;
    CalenorConfig *cfg = [CalenorConfig shared];
    [cfg setInteger:mode forKey:kLyricModeKey];
    [cfg saveNow];
    [self applyMode];
    [NSNotificationCenter.defaultCenter postNotificationName:CalenorLyricModeDidChangeNotification object:self];
}

- (void)applyMode {
    CalenorPlaybackStore *store = [CalenorPlaybackStore shared];
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center removeObserver:self name:CalenorPlaybackStoreDidChangeNotification object:store];
    CalenorChatLyricsManager *chat = [CalenorChatLyricsManager shared];
    CalenorWorldLyrics *world = [CalenorWorldLyrics shared];
    [chat setEnabled:NO];
    world.enabled = NO;
    _lastLine = nil;
    CalenorConfig *cfg = [CalenorConfig shared];
    if (_mode == CalenorLyricModeOff || cfg.pluginDisabled) return;
    // R30 项 04（R1）：原来 2D 在 perfMode 下被整窗早退，而 3D 不受影响 ——
    // 这正是「3D 正常、2D 完全不显示」的不对称症状。2D 是事件驱动、没有常驻渲染循环，
    // 性能模式下保留标签与当前行的开销可忽略，不需要整窗摘除。
    // [R32 修复] 此处保留的 2D+gamePriority 早退是同一道锁的残留：只要 _gamePriority 被置过 YES
    // （如性能档开关碰过一次），后续任何 applyMode（恢复/切模式）都会在这里直接 return，
    // 2D 窗永远不会 setEnabled:YES。按 R30 决策删除该早退；面板抑制仍走 suppressedByMenu 路径。
    NSLog(@"[CalenorLyric2D] applyMode mode=%ld gamePriority=%d perfMode=%d suppressedByMenu=%d",
          (long)_mode, _gamePriority, cfg.perfMode, _suppressedByMenu);

    if (_mode == CalenorLyricMode2D) {
        [chat setSuppressedByMenu:_suppressedByMenu];
        [chat setEnabled:YES];
    } else {
        [world setSuppressedByMenu:_suppressedByMenu];
        world.enabled = YES;
        [center addObserver:self selector:@selector(onStore:) name:CalenorPlaybackStoreDidChangeNotification object:store];
        [self applyPlayback:store];
    }
}

- (void)onStore:(NSNotification *)note { [self applyPlayback:note.object]; }

- (void)applyPlayback:(CalenorPlaybackStore *)store {
    CalenorWorldLyrics *world = [CalenorWorldLyrics shared];
    if (!world.isEnabled) return;
    if (store.state==CalenorPlaybackStatePaused && _lastLine && store.trackId==_lastTrack) {
        [world setPlaybackPaused121:YES]; return;
    }
    [world setPlaybackPaused121:NO];
    NSString *line = nil;
    if (store.state == CalenorPlaybackStatePlaying && store.trackId > 0 && store.lyricIndex >= 0) {
        line = [store.currentLyric stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if ([line isEqualToString:@"纯音乐，请欣赏"] || [line isEqualToString:@"纯音乐，请欣赏。"] ||
            [line.lowercaseString isEqualToString:@"instrumental"]) line = nil;
    }
    if (!line.length) {
        if (_lastLine) [world updateLine:nil resetTransition:YES];
        _lastLine = nil;
        return;
    }

    double now = CACurrentMediaTime();
    double elapsed = now - _lastHostTime;
    double songDelta = store.currentTime - _lastSongTime;
    NSInteger index = store.lyricIndex;
    BOOL reset = !_lastLine || store.trackId != _lastTrack || index < _lastIndex || index - _lastIndex > 1 ||
        (isfinite(songDelta) && (songDelta < -0.25 || songDelta > elapsed + 1.0));
    if (_lastLine && store.trackId==_lastTrack && index==_lastIndex && [line isEqualToString:_lastLine]) reset=NO;
    // Adjacent identical text can still represent a new timed lyric.
    if (!reset && _lastLine && index==_lastIndex+1 && [line isEqualToString:_lastLine]) {
        [world repeatTimedLine121]; _lastIndex=index; _lastSongTime=store.currentTime; _lastHostTime=now; return;
    }
    if (reset || index != _lastIndex || ![line isEqualToString:_lastLine]) {
        [world updateLine:line resetTransition:reset];
        _lastLine = [line copy];
        _lastTrack = store.trackId;
        _lastIndex = index;
    }
    _lastSongTime = store.currentTime;
    _lastHostTime = now;
}

- (void)setSuppressedByMenu:(BOOL)suppressed {
    _suppressedByMenu = suppressed;
    if (_mode == CalenorLyricMode2D) [[CalenorChatLyricsManager shared] setSuppressedByMenu:suppressed];
    else if (_mode == CalenorLyricMode3D) [[CalenorWorldLyrics shared] setSuppressedByMenu:suppressed];
}

- (void)setGamePriority:(BOOL)on {
    if (_gamePriority==on && [CalenorWorldLyrics shared].isEnabled && ![CalenorConfig shared].pluginDisabled) return;
    _gamePriority = on;
    if (_mode==CalenorLyricMode3D && [CalenorWorldLyrics shared].isEnabled && ![CalenorConfig shared].pluginDisabled) {
        [[CalenorWorldLyrics shared] reloadFromConfig]; return;
    }
    [self applyMode];
}

@end

