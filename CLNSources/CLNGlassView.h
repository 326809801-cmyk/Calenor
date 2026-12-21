#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 液态玻璃容器。加载条的细条、启动胶囊、点击后铺开的整屏玻璃，都是同一个 CLNGlassView，
/// 所以整页只有“一块玻璃”在变形。
///
/// iOS 26+ 用系统 UIGlassEffect（clear 档，最透的那档）；低版本自绘玻璃兜底。
/// 玻璃本体保持通透，靠三样东西让它像一块有厚度的玻璃而不是一块灰板：
/// 内部上亮下暗的提亮、边缘由窄到宽的三层泛光、上亮下暗的细高光。
@interface CLNGlassView : UIControl

/// 圆角半径。连续曲率，和 iOS 原生控件一致
@property (nonatomic) CGFloat cornerRadius;
/// 再压一层极淡的罩色，0 = 最透
@property (nonatomic) CGFloat tintAlpha;
/// 玻璃的磨砂强度 0~1（只影响低版本的自绘玻璃）
@property (nonatomic) CGFloat glassStrength;

@property (nonatomic, readonly) UIView *contentView;

/// 变形动画前后调用。begin 会藏掉边缘细节层，避免动画中每帧重建路径。
- (void)beginMorph;
- (void)endMorph;

/// 把"看起来只有 visualSize 那么大"的玻璃瞬间换成 fullBounds + 反向缩放，
/// 之后动画只动 transform，系统玻璃就不会每帧重新模糊。返回设好的初始 transform。
- (CGAffineTransform)adoptFullBounds:(CGRect)fullBounds
                       keepingVisual:(CGSize)visualSize
                       visualRadius:(CGFloat)visualRadius;
/// R124：全屏铺开时只保留一层可见毛玻璃；隐藏本视图的玻璃底/高光，退场细线前再恢复。
- (void)setBackdropSuppressed:(BOOL)suppressed;

@end

NS_ASSUME_NONNULL_END
