#import "MGTouchMotionSource.h"
#import <Foundation/Foundation.h>

// ============================================================================
// 相机-only 触发：动态模糊重做（R47）后触摸链路完全不参与速度场。
//
// 旧实现用 method_setImplementation 直接替换 -[UIApplication sendEvent:]，与
// CalenorCPSHUD（CalenorModSendEvent）/ CalenorTouchDiag 在同一入口上的 Hook
// 不可组合：
//   - 正常顺序 C→B→orig 可工作，但一旦 B 在 C 之上安装后 C 卸载（或 C 再次安装），
//     g_yxOrigSendEvent 仍指向 C 而 gOriginalSendEvent 又被改回 B，形成
//     C→B→C→B… 无限递归，下一次触摸事件即栈溢出闪退；
//   - 该 swizzle 发生在“打开动态模糊”开关的 touch 事件处理途中，后续任意触摸
//     （包括抬手/关闭面板）都会立刻触发崩溃；
//   - 即使不崩，每次触摸多一轮 allTouches 枚举/坐标换算，拖慢游戏触控。
//
// 新引擎只需要相机旋转量（Δyaw/Δpitch），不需要触摸数据。因此本模块保持空实现：
// Install/Uninstall 幂等无副作用，不触碰任何全局方法表；拒绝计数恒为 0。
// 保留函数符号与头文件声明，避免影响既有调用方/自检字段。
// ============================================================================

void MGTouchMotionSourceInstall(void) {
    // 不再拦截 sendEvent:；触摸与模糊速度场完全解耦。
}

void MGTouchMotionSourceUninstall(void) {
    // 未安装任何 hook，无需还原。
}

int MGTouchMotionUiTouchRejectedCount(void) {
    return 0;
}
