// CalenorKillTrigger.h — R175 击杀特效真实触发（本地玩家攻击后的“目标消失”检测，T1 方案）
// 无函数偏移写死：复用已验证的实体列表只读扫描（同 CalenorInvisESP）；攻击点击后 0.85s 窗口内
// 目标玩家从实体列表消失且距离/朝向门控通过 → 调用 CalenorKillFXTrigger(最后坐标 + 1.0)。
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

#ifdef __cplusplus
extern "C" {
#endif

/// 主线程：配置刷新（键 killfx_trigger_real，默认 YES）
void CalenorKillTriggerRefreshConfig(void);
/// 主线程：在 CalenorCPSHUD 攻击区命中时调用，记录一次攻击意图并开启 0.85s 检测窗
void CalenorKillTriggerNoteAttack(void);
/// 主线程：立即停止检测窗并释放显示链接
void CalenorKillTriggerStop(void);
/// 诊断状态行
NSString *CalenorKillTriggerStatusReport(void);
/// 清空诊断计数
void CalenorKillTriggerResetDiagnostics(void);

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END
