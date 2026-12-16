#import <Foundation/Foundation.h>

#ifdef __cplusplus
extern "C" {
#endif

/// 显示启动页（一般放在 application:didFinishLaunching 之后调用）
void CLNLaunchShow(void);

/// 强制关闭启动页
void CLNLaunchDismiss(void);

/// 喂真实加载进度（0~1）。到 1 且已满最短停留时间，加载页就结束
void CLNLaunchSetProgress(double progress);

/// 等价于进度到 1
void CLNLaunchNotifyReady(void);

#ifdef __cplusplus
}
#endif
