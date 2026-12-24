
// CalenorLyricManager.m — 纯逻辑，无渲染依赖
#import "CalenorLyricManager.h"
#import "CalenorEasing.h"
#import <math.h>

@implementation CalenorLyricManager

- (instancetype)initWithCapacity:(NSUInteger)capacity {
    self = [super init];
    if (self) {
        _model = [[CalenorWorldLyricsModel alloc] initWithCapacity:capacity];
        _enterDuration = 0.42;   // 由配置覆盖（CalenorConfig wl_enter）
        _exitDuration = 0.30;    // 由配置覆盖（CalenorConfig wl_exit）
        _breathPeriod = 3.6;     // 由配置覆盖（CalenorConfig wl_breath）
    }
    return self;
}

- (void)pushText:(NSString *)text atHostTime:(double)now {
    [_model pushText:text atHostTime:now];
}

- (void)stop {
    [_model reset];
}

- (CalenorLyricFrameState)tickAtHostTime:(double)now {
    CalenorLyricFrameState s = {0};

    CalenorWorldLyricsLine *cur = _model.currentLine;
    if (cur.text.length) {
        double in = (now - cur.t0) / MAX(0.05, _enterDuration);
        s.appear = CalenorEaseOutCubic((float)in);
    }

    CalenorWorldLyricsLine *prev = _model.previousLine;
    if (prev.text.length) {
        double k = (now - prev.t0) / MAX(0.05, _exitDuration);
        if (k >= 1.0) {
            [_model clearPrevious];     // 离场结束：回收槽位（迟一点清，避免最后一帧闪断）
            s.prevFade = 0.0f;
        } else {
            s.prevFade = 1.0f - CalenorEaseSine((float)k);
        }
    }

    if (_breathPeriod > 0.01) {
        double p = fmod(now, _breathPeriod) / _breathPeriod;
        s.breath = (float)(0.5 - 0.5 * cos(2.0 * M_PI * p));
    }
    return s;
}

@end

