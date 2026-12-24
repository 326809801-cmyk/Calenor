// CalenorVolumeFog.h — R162 真 3D 体积雾（世界格锚定 raymarch + 深度遮挡，独立模块）
//
// 定位：只做本地视觉，不读游戏内存/实体数据、不联网；相机只取现有 CalenorGameCameraCopyRawFrame。
// 结构：
//   · 主线程 60Hz：用原始游戏相机维护玩家周围 15×15 个世界格（每格 8 世界单位）的雾团/雾带，
//     每格密度/高度由“世界格坐标哈希”决定并固定在世界坐标；玩家走动时新格淡入、旧雾随距离淡出。
//   · 渲染线程（presentFramebuffer 钩子，由 MGGLESBlur 统一持有）：读入口 FBO 深度（纹理直采，
//     或 renderbuffer 同帧 blit 到自建深度纹理），按相机姿态/投影重建世界射线，低/中/高 8/12/16 步
//     raymarch 到半分辨率（低档 1/4）离屏 RGBA 纹理，再全屏合成回入口 FBO。
//   · 深度不可用（无深度附件 / blit 失败 / MSAA 深度纹理不支持）→ “仅设计”回退：不绘制、不贴屏、
//     不触碰游戏状态，状态行写明原因；约每 2 秒由主线程放行一次重新探测。
//   · 默认关闭（配置键 fog_vol_on 默认 NO；fog_vol_quality 0/1/2 = 低/中/高，默认 1）。
//     不活动（关闭/暂停/仅设计/没有活跃雾格）时 ShouldRender=NO，钩子零 GL 工作。
//
// 接入（不改本文件即可编译；要真正生效需按报告在 MGGLESBlur.m / Makefile / 视觉页各加一处）：
//   · MGGLESBlur.m 钩子入口：CalenorVolumeFogShouldRender() / NoteValidPath() / Render() / Housekeep()；
//     卸载路径：ReleaseGL()；钩子保留判断：CalenorVolumeFogIsEnabled()。
// 线程约定：除 ShouldRender / NoteValidPath / Render / Housekeep / ReleaseGL 外，其余接口只在主线程调用。
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

#ifdef __cplusplus
extern "C" {
#endif

/// 主线程：读配置（fog_vol_on / fog_vol_quality / 可选 fog_vol_density / fog_vol_color）并按需启动。
/// 返回 NO：配置为关、或 presentFramebuffer 钩子不可用、或 CADisplayLink 创建失败（均不创建 GL 资源）。
BOOL CalenorVolumeFogStart(void);
/// 主线程：停止更新并请求渲染线程下一帧释放 GL 资源（幂等；不销毁任何游戏对象）。
void CalenorVolumeFogStop(void);
/// 主线程：配置变化后调用。fog_vol_on 0→1 自动 Start，1→0 自动 Stop；保持开启时重建/重置并重新探测深度。
void CalenorVolumeFogReload(void);
/// 主线程：前后台/性能模式暂停；暂停时 ShouldRender=NO，零 GL 工作（模块内部也会自动响应前后台与 perf_mode）。
void CalenorVolumeFogSetPaused(BOOL paused);
/// 配置开且模块已启动（含暂停/回退状态）：供 MGGLESBlur 判断是否保留 presentFramebuffer 钩子。
BOOL CalenorVolumeFogIsEnabled(void);
/// 配置开、未暂停、未绕过、未处于仅设计回退（是否还有可绘制路径）。
BOOL CalenorVolumeFogIsActive(void);
BOOL CalenorVolumeFogIsPaused(void);
BOOL CalenorVolumeFogIsBypassed(void);
/// 钩子走过有效 GLES 帧路径的次数（仅在 ShouldRender=YES 时由钩子调用 NoteValidPath 累加）。
NSUInteger CalenorVolumeFogHookTickCount(void);
/// 实际完成离屏 raymarch + 全屏合成的帧数。
NSUInteger CalenorVolumeFogRenderFrameCount(void);
/// 诊断状态行：深度可用 / 渲染帧 / 耗时 us（CPU 提交）/ 步数档位 / 世界格数 等。主线程调用。
NSString *CalenorVolumeFogStatusReport(void);
/// R167：清空体积雾诊断计数（不改变开关/渲染状态）。
void CalenorVolumeFogResetDiagnostics(void);

/// —— 以下供 MGGLESBlur.m 的 presentFramebuffer 钩子调用（渲染线程，当前 EAGL 上下文已 current） ——
/// 当前是否希望执行体积雾；只读原子量、无 GL 调用，可在钩子入口（拿到上下文之前）安全调用。
BOOL CalenorVolumeFogShouldRender(void);
/// 钩子已通过入口 FBO/GLES3 校验且 ShouldRender=YES 时调用一次（看门狗/诊断用）。
void CalenorVolumeFogNoteValidPath(void);
/// 在渲染线程当前上下文内执行：深度解析 → 离屏 raymarch → 全屏合成；内部完整保存/恢复 GL 状态，
/// 任何失败路径都会恢复状态后返回，不抛出、不改游戏对象。
void CalenorVolumeFogRender(int entryFBO, int vx, int vy, int w, int h);
/// 渲染线程、上下文已 current 时调用：释放待释放的 GL 资源（建议放在钩子入口，幂等）。
void CalenorVolumeFogHousekeep(void);
/// 渲染线程、上下文已 current 时调用：立刻释放全部 GL 资源（钩子卸载路径调用；幂等）。
void CalenorVolumeFogReleaseGL(void);

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END
