#import "MGGLESBlur.h"
#import "MGRenderState.h"

// ============================================================================
// P0-4 动态模糊 / 聚焦底层重做 —— GLES 路径退役桩
//
// 旧实现：method swizzle `presentRenderbuffer:` + drawElements 心跳，把可读源帧
// 拷回插件 GL 纹理，再跑 velocity / tilemax / neighbor / gather / composite
// 一串离屏 pass。取证结论：上下文失配、合成落在非默认离屏 FBO、拷回源帧白/空，
// 链路零渲染（见 SelfCheck 取证字段 entry/composite FBO、copy_source_seen）。
//
// 重做后动态模糊走引擎层 UIKit 2D 反馈叠加（方案 B：上一帧快照半透明 + 小位移），
// 聚焦走纯 2D 径向暗化遮罩（方案 C：中心清晰 + 边缘 veil）。不再跨 GL/Metal
// 上下文取帧，本模块不再 swizzle 任何 GL 入口，安装恒返回 NO、卸载为空。
// 状态仍经既有合规通道 MGRenderStateSetStatus 上报。
// ============================================================================

BOOL MGGLESBlurInstall(void) {
    // 不拦截 presentRenderbuffer:；GLES 重建管线整体退役。
    return NO;
}

void MGGLESBlurUninstall(void) {
    // 旧桩未持有任何 GL 资源 / 方法替换，无需还原。
}
