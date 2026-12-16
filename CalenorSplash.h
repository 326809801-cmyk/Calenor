//
//  CalenorSplash.h
//  启动过场页
//
//  对外接口：+shared / -startIfNeeded / -dismiss。
//  .m 内类扩展已私有声明 -dismiss，此处公开同签名方法（Objective-C 允许重复声明，不冲突）。
//  零第三方依赖、纯 UIKit；构造期自动启动由 -DCALENOR_SPLASH_AUTO_START=1 控制。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface CalenorSplash : NSObject

+ (instancetype)shared;

/// 在场景前台就绪后呈现启动过场页；已展示/已退场则直接返回。
- (void)startIfNeeded;

/// 手动退场（含退场动画），结束后无任何常驻线程/定时器/强引用残留。
- (void)dismiss;

@end

NS_ASSUME_NONNULL_END
