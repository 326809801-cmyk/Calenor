#import "CLNVideoView.h"
#import <AVFoundation/AVFoundation.h>

@interface CLNVideoView ()
@property (nonatomic, strong) NSURL *url;
@property (nonatomic) NSTimeInterval startAt;
@property (nonatomic, strong) UIImage *posterImage;
@property (nonatomic, strong) AVPlayerItem *item;
@property (nonatomic, strong) UIImageView *posterView;
@property (nonatomic) BOOL wantsPlaying;
@property (nonatomic) NSInteger stage;      // 0 looper / 1 普通播放器 / 2 静态首帧
@property (nonatomic) BOOL observed;
@property (nonatomic) NSInteger watchdogToken;
@property (nonatomic) NSInteger softRetries;
@property (nonatomic, strong) NSTimer *volumeTimer;
@end

@implementation CLNVideoView {
    AVQueuePlayer *_player;
    AVPlayerLayer *_playerLayer;
    AVPlayerLayer *_backdropLayer;        // R49：同播放器第二层，AspectFill 铺满全屏做模糊底
    UIImageView *_backdropImageView;      // 首帧/占位兜底（双保险：第二层不渲染也不黑边）
    UIVisualEffectView *_backdropBlurView;
    UIView *_backdropDimView;
    BOOL _backdropObserved;
    CGSize _videoSize;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.userInteractionEnabled = NO;
        self.backgroundColor = UIColor.clearColor;
        self.clipsToBounds = YES;
        _player = [[AVQueuePlayer alloc] init];
        _player.muted = NO;
        _player.volume = 1.0;
        _player.automaticallyWaitsToMinimizeStalling = NO;
        _player.actionAtItemEnd = AVPlayerActionAtItemEndNone;

        // R49：全屏模糊底（16:9 视频在 4:3 iPad 上 aspect-fit 后上下留边 → 用同帧画面放大铺满 + 高斯模糊填底，
        // 不再露出黑边；前景仍是完整居中、不裁切的清晰画面）。
        _backdropImageView = [[UIImageView alloc] initWithFrame:self.bounds];
        _backdropImageView.contentMode = UIViewContentModeScaleAspectFill;
        _backdropImageView.clipsToBounds = YES;
        _backdropImageView.userInteractionEnabled = NO;
        _backdropImageView.backgroundColor = UIColor.blackColor;
        [self addSubview:_backdropImageView];

        _backdropLayer = [AVPlayerLayer playerLayerWithPlayer:_player];
        _backdropLayer.videoGravity = AVLayerVideoGravityResizeAspectFill;
        _backdropLayer.frame = self.bounds;
        _backdropLayer.opacity = 0.0; // 首帧就绪前先露 poste r/兜底模糊底，避免第二层短暂黑帧盖住底图
        [self.layer addSublayer:_backdropLayer];
        [_backdropLayer addObserver:self forKeyPath:@"readyForDisplay" options:NSKeyValueObservingOptionNew context:NULL];
        _backdropObserved = YES;

        UIBlurEffect *be = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark];
        _backdropBlurView = [[UIVisualEffectView alloc] initWithEffect:be];
        _backdropBlurView.frame = self.bounds;
        _backdropBlurView.userInteractionEnabled = NO;
        _backdropBlurView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [self addSubview:_backdropBlurView];

        _backdropDimView = [[UIView alloc] initWithFrame:self.bounds];
        _backdropDimView.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.16];
        _backdropDimView.userInteractionEnabled = NO;
        _backdropDimView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [self addSubview:_backdropDimView];

        // R58：前景改为 AspectFill 铺满整屏（按“不能留黑边”最高优先级；4:3 视频在 4:3 iPad 上几乎 1:1 铺满）。
        _playerLayer = [AVPlayerLayer playerLayerWithPlayer:_player];
        _playerLayer.videoGravity = AVLayerVideoGravityResizeAspectFill;
        [self.layer addSublayer:_playerLayer];

        [NSNotificationCenter.defaultCenter addObserver:self
                                               selector:@selector(itemFailed:)
                                                   name:AVPlayerItemFailedToPlayToEndTimeNotification
                                                 object:nil];
        [NSNotificationCenter.defaultCenter addObserver:self
                                               selector:@selector(itemEnded:)
                                                   name:AVPlayerItemDidPlayToEndTimeNotification
                                                 object:nil];
    }
    return self;
}

- (void)dealloc {
    [_volumeTimer invalidate];
    [NSNotificationCenter.defaultCenter removeObserver:self];
    if (_backdropObserved) { @try { [_backdropLayer removeObserver:self forKeyPath:@"readyForDisplay"]; } @catch (__unused NSException *e) {} _backdropObserved = NO; }
    if (_observed && _item) { [_item removeObserver:self forKeyPath:@"status"]; }
    // 兜底：dealloc 前再停一次并清空管线，防止解码线程挂在残留 item 上
    [_player pause];
    [_player replaceCurrentItemWithPlayerItem:nil];
    [_player removeAllItems];
}

- (void)setBackdropImage:(UIImage *)backdropImage {
    _backdropImage = backdropImage;
    if (backdropImage) _backdropImageView.image = backdropImage;
}

- (void)setMuted:(BOOL)muted {
    _muted = muted;
    _player.muted = muted;
}

- (void)setVolume:(CGFloat)volume {
    _volume = volume;
    _player.volume = volume;
}

/// 音频会话：Ambient + MixWithOthers。只跟游戏 FMOD / 主插件音乐混音，不独占、不打断，
/// 且受静音键控制。不调用 setActive:，收场也不回滚类别——进程级会话由游戏/主插件持有，
/// 避免我们收场时把别人的音频掐掉。
- (void)ensureAmbientSession {
    AVAudioSession *se = [AVAudioSession sharedInstance];
    if (![se.category isEqualToString:AVAudioSessionCategoryAmbient] ||
        (se.categoryOptions & AVAudioSessionCategoryOptionMixWithOthers) == 0) {
        [se setCategory:AVAudioSessionCategoryAmbient
              withOptions:AVAudioSessionCategoryOptionMixWithOthers error:NULL];
    }
}

#pragma mark - 准备

- (void)prepareWithURL:(NSURL *)url
               startAt:(NSTimeInterval)seconds
            completion:(void (^)(UIImage *_Nullable))completion {
    self.url = url;
    self.startAt = seconds;
    if (!url) { if (completion) { completion(nil); } return; }

    __weak typeof(self) weakSelf = self;
    // R82：之前先把 4K 首帧 grabFrameAt 同步取完才建播放器，导致横条走完后音乐迟到。
    // 现在立刻建播放器预载（后台同时取首帧做 poster/兜底），加载条结束即可出声。
    dispatch_async(dispatch_get_main_queue(), ^{
        typeof(self) self = weakSelf;
        if (!self) return;
        [self startPlaybackWithStage:1];
    });
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        UIImage *image = [weakSelf grabFrameAt:seconds exact:YES] ?: [weakSelf grabFrameAt:seconds exact:NO];
        dispatch_async(dispatch_get_main_queue(), ^{
            typeof(self) self = weakSelf;
            if (!self) { if (completion) { completion(nil); } return; }
            self.posterImage = image;
            if (image) {
                self->_videoSize = image.size;
                self->_backdropImageView.image = image;
                [self setNeedsLayout];
            }
            if (completion) { completion(image); }
        });
    });
}

- (UIImage *)grabFrameAt:(NSTimeInterval)seconds exact:(BOOL)exact {
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:self.url options:nil];
    AVAssetImageGenerator *generator = [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
    generator.appliesPreferredTrackTransform = YES;
    // 精确取帧偶尔会失败（HEVC + moov 在文件尾部），退一步允许邻近帧
    generator.requestedTimeToleranceBefore = exact ? kCMTimeZero : kCMTimePositiveInfinity;
    generator.requestedTimeToleranceAfter = exact ? kCMTimeZero : kCMTimePositiveInfinity;
    NSError *error = nil;
    CGImageRef cgImage = [generator copyCGImageAtTime:CMTimeMakeWithSeconds(seconds, 600)
                                           actualTime:NULL
                                                error:&error];
    if (!cgImage) { return nil; }
    UIImage *image = [UIImage imageWithCGImage:cgImage];
    CGImageRelease(cgImage);
    return image;
}

#pragma mark - 播放与兜底

- (void)play {
    self.wantsPlaying = YES;
    [self ensureAmbientSession];
    if (self.item) {
        [_player play];
        // R82：不再用 1.6s 长淡入（用户感知为“横条走完音乐延迟出来”）。40% 音量直接起播，
        // 仅 0.18s 极短软起音避免爆音。
        if (!self.muted && self.volume > 0) {
            _player.volume = self.volume * 0.6f;
            [self fadeVolumeTo:self.volume duration:0.18];
        }
    }
    if (self.stage < 2) { [self scheduleWatchdog]; }
}

- (void)fadeVolumeTo:(CGFloat)target duration:(NSTimeInterval)duration {
    [self.volumeTimer invalidate];
    CGFloat startVol = _player.volume;
    if (startVol <= 0.001f || startVol > target) startVol = 0.0f;
    const NSInteger steps = 6;
    __block NSInteger step = 0;
    __weak typeof(self) weakSelf = self;
    self.volumeTimer = [NSTimer scheduledTimerWithTimeInterval:duration / (NSTimeInterval)steps
                                                       repeats:YES
                                                         block:^(NSTimer *timer) {
        typeof(self) self = weakSelf;
        if (!self) { [timer invalidate]; return; }
        step += 1;
        CGFloat frac = (CGFloat)step / (CGFloat)steps;
        self->_player.volume = startVol + (target - startVol) * frac;
        if (step >= (NSInteger)steps) { [timer invalidate]; }
    }];
}

- (void)fadeOutAndStop:(NSTimeInterval)duration {
    // R80：点启动游戏后先柔和淡出背景声音，再停播放器（不硬切爆音）
    if (!_player || duration <= 0.0) { [self stop]; return; }
    CGFloat startVol = _player.volume;
    if (startVol <= 0.001) { [self stop]; return; }
    [self.volumeTimer invalidate];
    const NSInteger steps = 20;
    __block NSInteger step = 0;
    __weak typeof(self) ws = self;
    self.volumeTimer = [NSTimer scheduledTimerWithTimeInterval:duration / (NSTimeInterval)steps repeats:YES block:^(NSTimer *timer) {
        __strong typeof(ws) s2 = ws; if (!s2) { [timer invalidate]; return; }
        step += 1;
        CGFloat k = 1.0 - MIN(1.0, (CGFloat)step / (CGFloat)steps);
        s2->_player.volume = startVol * k;
        if (step >= steps) { [timer invalidate]; [s2 stop]; }
    }];
}

- (void)stop {
    self.wantsPlaying = NO;
    [self.volumeTimer invalidate];
    self.watchdogToken += 1;
    if (_observed && _item) { [_item removeObserver:self forKeyPath:@"status"]; _observed = NO; }
    // 断开中心通知观察者（退场后残留的 item 失败/播完通知不再回调进来）
    [NSNotificationCenter.defaultCenter removeObserver:self
                                                  name:AVPlayerItemFailedToPlayToEndTimeNotification
                                                object:nil];
    [NSNotificationCenter.defaultCenter removeObserver:self
                                                  name:AVPlayerItemDidPlayToEndTimeNotification
                                                object:nil];
    // 先把音量压到 0 再暂停，避免收场瞬间一声爆音；随后再释放 looper 与队列，
    // 先放 looper 再清队列，反过来会让 looper 的 KVO 在队列变化中途回调。
    _player.volume = 0;
    [_player pause];
    // 三保险之一：先把 currentItem 显式置空，再清队列与 item 引用，确保解码管线彻底松手
    [_player replaceCurrentItemWithPlayerItem:nil];
    [_player removeAllItems];
    self.item = nil;
}

/// 用指定方案起播。0：AVPlayerLooper；1：普通 AVPlayerItem + 通知循环
- (void)startPlaybackWithStage:(NSInteger)stage {
    self.stage = stage;
    self.softRetries = 0;
    if (!self.url) { return; }

    if (_observed && _item) { [_item removeObserver:self forKeyPath:@"status"]; _observed = NO; }
    [_player removeAllItems];

    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:self.url options:nil];
    AVPlayerItem *item = [AVPlayerItem playerItemWithAsset:asset];
    // 短缓冲（约 2s）：启动页背景视频不需要长预滚，降低首帧等待与内存占用
    if ([item respondsToSelector:@selector(setPreferredForwardBufferDuration:)]) {
        item.preferredForwardBufferDuration = 2.0;
    }
    self.item = item;
    [item addObserver:self forKeyPath:@"status" options:NSKeyValueObservingOptionNew context:NULL];
    _observed = YES;
    [_player insertItem:item afterItem:nil];
    self.stage = 1;
    // 精确 seek 要从前一个关键帧解码过来，长 GOP 上要几百毫秒。
    // 给 0.3 秒容差，直接落到最近的关键帧，起播快很多，肉眼看不出差别。
    [_player seekToTime:CMTimeMakeWithSeconds(self.startAt, 600)
        toleranceBefore:CMTimeMakeWithSeconds(0.3, 600)
         toleranceAfter:CMTimeMakeWithSeconds(0.3, 600)];
    if (self.wantsPlaying) { [self ensureAmbientSession]; [_player play]; }
    [self scheduleWatchdog];
}

- (void)scheduleWatchdog {
    [self scheduleWatchdogAfter:2.0];
}

- (void)scheduleWatchdogAfter:(NSTimeInterval)delay {
    self.watchdogToken += 1;
    NSInteger token = self.watchdogToken;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        typeof(self) self = weakSelf;
        if (!self || token != self.watchdogToken || !self.wantsPlaying) { return; }
        if (self.stage >= 2) { return; }

        if (self.item.status == AVPlayerItemStatusReadyToPlay && self->_player.rate > 0) { return; }

        // R39：不再显示“方案一失败”。判据只用于内部决定是否退到首帧静态图：
        //   · 硬失败（文件坏/解码器拒绝）→ 立即静默降级首帧；
        //   · 仍在加载 → 每 1.5s 复查，最多等约 9s（4K 视频首次落盘/解码都更慢），
        //     期间只要 Ready 就自动起播，不再被固定超时误杀。
        BOOL hardFailed = self.item.status == AVPlayerItemStatusFailed || self.item.error != nil;
        if (!hardFailed) {
            if (self.softRetries < 5) {
                self.softRetries += 1;
                [self scheduleWatchdogAfter:1.5];
                return;
            }
            [self reportFailure:@"视频加载超时，退到首帧"];
        } else {
            [self reportFailure:[NSString stringWithFormat:@"播放器失败：%@", self.item.error.localizedDescription ?: @"解码器拒绝"]];
        }
        [self fallbackToPoster];
    });
}

/// 最后一级：不再依赖播放器，用首帧静态图做一个缓慢推拉，画面永远不会是黑的
- (void)fallbackToPoster {
    self.stage = 2;
    [self.volumeTimer invalidate];
    self.watchdogToken += 1;
    if (_observed && _item) { [_item removeObserver:self forKeyPath:@"status"]; _observed = NO; }
    [_player pause];
    [_player removeAllItems];
    self.item = nil;
    if (!self.posterImage) {
        [self reportFailure:@"连首帧都取不到，视频文件读不了"];
        return;
    }
    if (!self.posterView) {
        self.posterView = [[UIImageView alloc] initWithFrame:self.bounds];
        self.posterView.contentMode = UIViewContentModeScaleAspectFill;
        self.posterView.userInteractionEnabled = NO;
        self.posterView.backgroundColor = UIColor.clearColor;
        // R49：静态兜底图必须在模糊底之上，否则会被背景层盖住。
        [self addSubview:self.posterView];
    }
    self.posterView.frame = self.bounds;
    self.posterView.image = self.posterImage;
    if (self.posterImage) self->_backdropImageView.image = self.posterImage;

    CABasicAnimation *zoom = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
    zoom.fromValue = @1.0;
    zoom.toValue = @1.12;
    zoom.duration = 18.0;
    zoom.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    zoom.autoreverses = YES;
    zoom.repeatCount = HUGE_VALF;
    [self.posterView.layer addAnimation:zoom forKey:@"kenburns"];
}

- (void)reportFailure:(NSString *)message {
    // 已 stop 的陈旧 item 回调不再上报，避免退场后还往启动页塞错误提示
    if (!self.wantsPlaying) { return; }
    if (self.onFailure) { self.onFailure(message); }
}

#pragma mark - KVO / 通知

- (void)observeValueForKeyPath:(NSString *)keyPath
                      ofObject:(id)object
                        change:(NSDictionary *)change
                       context:(void *)context {
    if (object == _backdropLayer && [keyPath isEqualToString:@"readyForDisplay"]) {
        BOOL ready = [change[NSKeyValueChangeNewKey] boolValue];
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_backdropLayer.opacity = ready ? 1.0 : 0.0;
        });
        return;
    }
    if (![keyPath isEqualToString:@"status"]) {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
        return;
    }
    AVPlayerItem *item = object;
    if (item.status == AVPlayerItemStatusFailed) {
        [self reportFailure:[NSString stringWithFormat:@"视频项失败：%@",
                             item.error.localizedDescription ?: @"未知错误"]];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.wantsPlaying && self.item == item && self.stage < 2) { [self fallbackToPoster]; }
        });
    } else if (item.status == AVPlayerItemStatusReadyToPlay && self.wantsPlaying) {
        [self ensureAmbientSession];
        [_player play];
        if (!self.muted && self.volume > 0 && !self.volumeTimer) { [self fadeVolumeTo:self.volume duration:1.2]; }
    }
}

- (void)itemFailed:(NSNotification *)note {
    [self reportFailure:[NSString stringWithFormat:@"播放中断：%@",
                         note.userInfo[AVPlayerItemFailedToPlayToEndTimeErrorKey] ?: @"未知"]];
}

- (void)itemEnded:(NSNotification *)note {
    // looper 自己会重放；只有方案 1 需要手动回到开头
    if (self.stage != 1 || note.object != self.item) { return; }
    [_player seekToTime:kCMTimeZero];
    [_player play];
}

#pragma mark - 布局

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect bounds = self.bounds;
    CGSize size = _videoSize;
    _backdropImageView.frame = bounds;
    _backdropLayer.frame = bounds;
    _backdropBlurView.frame = bounds;
    _backdropDimView.frame = bounds;
    if (size.width <= 0 || size.height <= 0) {
        _playerLayer.frame = bounds;
        self.posterView.frame = bounds;
        return;
    }
    // R58：AspectFill 铺满整屏，任何比例都不留黑边（4:3 新视频在 iPad 上几乎满幅；过宽/过窄时居中裁边）。
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _playerLayer.frame = bounds;
    self.posterView.frame = self.bounds;
    [CATransaction commit];
}

@end
