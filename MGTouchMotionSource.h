#import <Foundation/Foundation.h>

// 相机-only 触发（R47 重做）：动态模糊只读游戏相机位姿，触摸链路不产生速度/方向。
// 旧实现曾 swizzle -[UIApplication sendEvent:] 统计 UI 触摸，与 CPSHUD/TouchDiag 的
// 同入口 Hook 冲突可导致栈溢出闪退；现已移除该全局 Hook，本模块为空实现（API 兼容）。
void MGTouchMotionSourceInstall(void);
void MGTouchMotionSourceUninstall(void);
int MGTouchMotionUiTouchRejectedCount(void);
