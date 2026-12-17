#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 循环播放视频（可带声，音量由 volume 控制）。等比放大铺满，纵向按 anchorY 对齐（0 = 顶部对齐，人物头部永远不被裁）。
/// 画面只在 layoutSubviews 里算一次，播放过程中不做任何逐帧计算。
@interface CLNVideoView : UIView

@property (nonatomic) CGFloat anchorY;
@property (nonatomic) BOOL muted;
@property (nonatomic) CGFloat volume;   // 0~1，起播时从这里淡入
/// R49：视频页全屏模糊背景（4:3 屏上 16:9 画面上下留边时用它铺满，不再出现黑边）。
/// 设置后立即用于画面未就绪/播放器异常时的兜底；正常播放时由同播放器第二 AVPlayerLayer 实时模糊填满。
@property (nonatomic, strong, nullable) UIImage *backdropImage;

/// 播放失败的原因（每降一级兜底会回调一次），用于屏幕提示与日志
@property (nonatomic, copy, nullable) void (^onFailure)(NSString *message);

/// 取 startAt 那一帧（加载页的失焦底图用），并把播放器预热到这一帧，之后 play 立刻出画面
- (void)prepareWithURL:(NSURL *)url
               startAt:(NSTimeInterval)seconds
            completion:(void (^_Nullable)(UIImage *_Nullable image))completion;

- (void)play;
- (void)stop;
- (void)fadeOutAndStop:(NSTimeInterval)duration;

@end

NS_ASSUME_NONNULL_END
