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

/// R155：体积雾共用同一个 presentFramebuffer 钩子（禁止对同一方法二次 method_setImplementation）。
/// 体积雾停止后调用：若动态模糊也没在用，则请求下一帧卸载钩子并还原 IMP（幂等）。
void MGGLESBlurReleaseHookIfIdle(void);
/// R165：渲染后端诊断（EAGLView/presentFramebuffer 是否存在、钩子调用次数、窗口里是否有 MTKView/CAMetalLayer）。主线程调用。
NSString *MGGLESBlurRenderBackendReport(void);
/// R165：presentFramebuffer 钩子被调用总次数；0 说明游戏没走 EAGLView（很可能是 RenderDragon/Metal）。
NSUInteger MGGLESBlurPresentHookCalls(void);
/// R267：清空渲染后端诊断计数（钩子调用/上次 FBO 等）。
void MGGLESBlurResetDiagnostics(void);
