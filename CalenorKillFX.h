// CalenorKillFX.h — R161 PvP 击杀特效（仅本地玩家最后一击击杀其他玩家时触发）
// 三种样式：0=蓝色星爆、1=钻石剑天降、2=原版闪电（纯白+雷声）；总开关默认关。
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

#ifdef __cplusplus
extern "C" {
#endif

/// 渲染线程：当前是否有激活的击杀特效（无副作用，可在 presentFramebuffer 钩子入口安全调用）
BOOL CalenorKillFXShouldRender(void);
/// 渲染线程：在 presentFramebuffer 钩子内、当前 EAGL 上下文下绘制；不活动时直接返回。
void CalenorKillFXRender(int entryFBO, int vx, int vy, int w, int h);
/// 主线程：配置变化后刷新缓存；总开关关闭会立即停止当前特效。
void CalenorKillFXRefreshConfig(void);
/// 主线程：由击杀归属检测调用，在死亡位置触发当前样式（受 killfx_on 开关控制）。
void CalenorKillFXTrigger(float x, float y, float z);
/// 主线程：视觉页“预览击杀特效”测试按钮用（不受 killfx_on 关闭影响，仅本地测试）。
BOOL CalenorKillFXTest(void);
/// 主线程：停止当前特效并释放显示链接。
void CalenorKillFXStop(void);
/// 诊断状态行。
NSString *CalenorKillFXStatusReport(void);
/// R167：清空击杀特效诊断计数（触发/渲染/GL 状态）。
void CalenorKillFXResetDiagnostics(void);

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END
