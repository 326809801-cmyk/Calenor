#import <Foundation/Foundation.h>

// 相机-only 触发：触摸链路不再产生任何视角速度/方向，仅做 UI 触摸拒绝计数取证。
// 插件窗口/面板滚动、左半屏摇杆、按钮与自定义控件拖动一律不进入速度场。
void MGTouchMotionSourceInstall(void);
void MGTouchMotionSourceUninstall(void);
// 被拒绝（判定为 UI/摇杆/面板，不得驱动模糊）的触摸移动累计次数。
int MGTouchMotionUiTouchRejectedCount(void);
