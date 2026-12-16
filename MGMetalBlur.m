#import "MGMetalBlur.h"
#import "MGRenderState.h"

// ============================================================================
// P0-4 动态模糊 / 聚焦底层重做 —— Metal 路径退役桩
//
// 旧实现：swizzle `presentDrawable:` / `presentDrawable:afterMinimumDuration:`
// / `nextDrawable:`，在命令缓冲里插入 compute + render 管线做重建模糊。
// 取证结论：present 时序不支持、drawable 格式失配、图层失配计数累积，链路
// 零渲染。重做后动态模糊改走引擎层 UIKit 2D 反馈叠加（方案 B），聚焦走纯 2D
// 径向暗化遮罩（方案 C）；本模块不再 hook Metal 命令缓冲，安装恒返回 NO、
// 卸载为空。状态仍经既有合规通道 MGRenderStateSetStatus 上报。
// ============================================================================

BOOL MGMetalBlurInstall(void) {
    // 不拦截 presentDrawable:；Metal 重建管线整体退役。
    return NO;
}

void MGMetalBlurUninstall(void) {
    // 旧桩未持有 MTL device / queue / 方法替换，无需还原。
}
