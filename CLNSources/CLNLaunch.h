#import <UIKit/UIKit.h>
#import "CLNLaunchAPI.h"

NS_ASSUME_NONNULL_BEGIN

/// 启动页窗口：不做 key window，游戏自己的窗口保持 key，输入焦点不受影响
@interface CLNLaunchWindow : UIWindow
@end

/// 负责窗口的创建与销毁。窗口层级在普通窗口之上、系统弹窗之下，
/// 所以游戏启动时弹出的权限框不会被启动页盖住。
@interface CLNLaunchPresenter : NSObject

+ (instancetype)shared;
- (void)show;
- (void)setProgress:(double)progress;
- (void)dismiss;
/// 带路径原因的退场（按钮 / 兜底手势 / 超时 / 外部调用 / suspended），统一收口到幂等拆窗
- (void)dismissWithReason:(NSString *)reason;

@end

NS_ASSUME_NONNULL_END
