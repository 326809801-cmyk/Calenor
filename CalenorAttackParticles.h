// CalenorAttackParticles.h — R175 攻击粒子特效（雪花/心形；本地攻击点击触发；独立开关默认关）
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

#ifdef __cplusplus
extern "C" {
#endif

/// 渲染线程：当前是否有激活的攻击粒子（无副作用）
BOOL CalenorAttackParticlesShouldRender(void);
/// 渲染线程：在 presentFramebuffer 钩子内、当前 EAGL 上下文下绘制；不活动直接返回
void CalenorAttackParticlesRender(int entryFBO, int vx, int vy, int w, int h);
/// 主线程：配置变化后刷新缓存；总开关关闭立即停止
void CalenorAttackParticlesRefreshConfig(void);
/// 主线程：触发一次攻击粒子（x/y/z<=0 时自动取相机前方；受 particle_on 控制）
void CalenorAttackParticlesBurst(float x, float y, float z);
/// 主线程：停止当前粒子并释放显示链接
void CalenorAttackParticlesStop(void);
/// 诊断状态行
NSString *CalenorAttackParticlesStatusReport(void);
/// 清空诊断计数
void CalenorAttackParticlesResetDiagnostics(void);

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END
