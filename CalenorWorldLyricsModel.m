
// CalenorWorldLyricsModel.m — 固定池 + 双槽轮换（零运行期扩容）
#import "CalenorWorldLyricsModel.h"

@implementation CalenorWorldLyricsLine
@end

@implementation CalenorWorldLyricsModel {
    NSMutableArray<CalenorWorldLyricsLine *> *_pool;   // 固定长度，运行期只取用不增删
    NSUInteger _curSlot;
    NSUInteger _prevSlot;
}

- (instancetype)initWithCapacity:(NSUInteger)capacity {
    self = [super init];
    if (self) {
        _capacity = MAX((NSUInteger)2, capacity);
        _pool = [NSMutableArray arrayWithCapacity:_capacity];
        for (NSUInteger i = 0; i < _capacity; i++) {
            CalenorWorldLyricsLine *ln = [CalenorWorldLyricsLine new];
            ln.slot = i;
            [_pool addObject:ln];
        }
        _curSlot = NSNotFound;
        _prevSlot = NSNotFound;
    }
    return self;
}

- (CalenorWorldLyricsLine *)currentLine {
    return (_curSlot == NSNotFound) ? nil : _pool[_curSlot];
}

- (CalenorWorldLyricsLine *)previousLine {
    return (_prevSlot == NSNotFound) ? nil : _pool[_prevSlot];
}

- (void)pushText:(NSString *)text atHostTime:(double)now {
    if (text.length == 0) { [self reset]; return; }
    CalenorWorldLyricsLine *cur = self.currentLine;
    if (cur && [cur.text isEqualToString:text]) return;   // 同句：不轮换、不重复烘焙
    [self pushTimedText121:text atHostTime:now];
}
- (void)pushTimedText121:(NSString *)text atHostTime:(double)now {
    if (!text.length) { [self reset]; return; }
    CalenorWorldLyricsLine *cur=self.currentLine;
    if (cur) {
        // 旧 current 变 previous（复用它自己的实例，不新建）
        _prevSlot = _curSlot;
        cur.t0 = now;
    }
    // 下一槽位（环形取用，容量 ≥2 时永远不会占用正在淡出的那一个）
    NSUInteger next = 0;
    for (NSUInteger i = 0; i < _capacity; i++) {
        if (i != _prevSlot) { next = i; break; }
    }
    CalenorWorldLyricsLine *ln = _pool[next];
    ln.text = [text copy];
    ln.t0 = now;
    _curSlot = next;
}

- (void)clearPrevious {
    self.previousLine.text = nil;
    _prevSlot = NSNotFound;
}

- (void)reset {
    for (CalenorWorldLyricsLine *ln in _pool) { ln.text = nil; ln.t0 = 0; }
    _curSlot = NSNotFound;
    _prevSlot = NSNotFound;
}

@end

