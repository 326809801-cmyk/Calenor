#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 资源 bundle 里的文件（找不到返回 nil）
NSURL *_Nullable CLNResourceURL(NSString *name, NSString *extension);

/// 资源数据：先试 bundle 里的文件，读不到就用编译进 dylib 的内嵌副本。
/// 这样即使沙箱不让读 /var/jb 下的文件，字体和视频也一定拿得到。
NSData *_Nullable CLNResourceData(NSString *name, NSString *extension);

/// 给 AVPlayer 用的本地文件 URL。bundle 里的文件能读就直接用，
/// 读不到就把内嵌数据写进 App 自己的缓存目录再返回。
NSURL *_Nullable CLNVideoFileURL(NSString *name, NSString *extension);

/// 最近一次资源读取失败的原因（成功时返回 nil）
NSString *_Nullable CLNLastResourceError(void);

/// 注册 bundle 里的字体，返回 PostScript 名字；同一个文件只注册一次
NSString *_Nullable CLNRegisterFont(NSString *fileName);

/// 把一帧画面按“等比铺满 + anchorY 对齐”摆到目标尺寸上再模糊，
/// 得到和视频显示完全重合的失焦底图
UIImage *_Nullable CLNBlurredBackdrop(UIImage *image,
                                      CGSize targetSize,
                                      CGFloat anchorY,
                                      CGFloat blurRatio,
                                      CGFloat brightness,
                                      CGFloat saturation);

NS_ASSUME_NONNULL_END
