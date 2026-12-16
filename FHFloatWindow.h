// FHFloatWindow.h —— 悬浮窗入口（兼容声明头）
// [归档说明] 旧悬浮窗实现 FHFloatWindow.m 已移出编译清单，归档至 deprecated_src/；
// 链接期由 FHStatusStub.m 提供空实现（no-op 桩）。本头仅保留原型声明供 FHCommon.m 引用，勿在此新增实现依赖。
#import <UIKit/UIKit.h>

// 在主线程创建/显示悬浮窗（当前为 no-op 桩）
void FHFloatWindowShow(void);

// 状态文字更新（当前为 no-op 桩，可在任意线程调用）
void FHFloatWindowRefreshStatus(void);
