#import <Foundation/Foundation.h>

/// 安装 -[EAGLView presentFramebuffer] 钩子；只解析类/方法，不创建 GL 资源。
BOOL MGGLESBlurInstall(void);
/// 请求卸载：下一次渲染线程进入 presentFramebuffer 时释放 GL 并还原 IMP（幂等）。
void MGGLESBlurUninstall(void);
BOOL MGGLESBlurIsInstalled(void);
BOOL MGGLESBlurIsActive(void);
BOOL MGGLESBlurIsBypassed(void);
/// 主开关（后台/关闭/暂停时设 NO，钩子只透传不跑 GL；性能模式仍为 YES，由质量档降采样）。
void MGGLESBlurSetActive(BOOL active);
/// 内存告警：下一次渲染线程进入时释放全部 GL 资源（之后按需重建）。
void MGGLESBlurRequestReleaseResources(void);
/// 兼容旧调用：新版只用当前帧（无历史环），无需清历史；保留符号。
void MGGLESBlurResetHistory(void);
