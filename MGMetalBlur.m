#import "MGMetalBlur.h"
#import "MGRenderState.h"
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>

// ============================================================================
// P0-4 动态模糊 / 聚焦 —— L3/L4 审计后的 Metal 通道阻塞说明
//
// 取证结论（R121 源码 + 目标 3.10.10 arm64 IPA 静态检查）：
//   1. 旧实现 swizzle `presentDrawable:` / `presentDrawable:afterMinimumDuration:` /
//      `nextDrawable:`，在命令缓冲里插入 compute + render 管线。结果：present 时序
//      不支持、drawable 格式失配、图层失配计数累积，链路零渲染（见本文件原注释）。
//   2. 当前工程没有可验证的 Metal 帧输入/输出契约：无法在目标渲染引擎编码最终
//      render pass 前排他拿到“已完成游戏绘制的 drawable texture”，也无法保证
//      command buffer 尚未 commit、drawable 非 framebufferOnly 且格式可采样。
//      再次套 presentDrawable/nextDrawable 钩子只会重复同一失败路线。
//   3. 实际可用后处理通道是 GLES `-[EAGLView presentFramebuffer]`（入口 FBO 可读写，
//      GLES3 非 MSAA），已由 MGGLESBlur 以“半分辨率池 + 7/5 采样单次合成”落地；
//      Metal 暂不安装任何钩子，也不创建纹理/命令缓冲，避免假生效与额外内存。
//
// 若后续目标版本提供可验证的 Metal 渲染契约（例如引擎暴露最终 render pass 或
// 可排他替换的 drawable 包装接口），再在本文件按半分辨率纹理池 + 5–9 采样单次
// 合成实现；在此之前 Install 恒返回 NO，并只上报可理解的阻塞原因。
// ============================================================================

static BOOL MGMetalProbeViewHasMetalLayer(UIView *view, Class metalLayerClass) {
    if (!view || !metalLayerClass) return NO;
    if (view.layer && [view.layer isKindOfClass:metalLayerClass]) return YES;
    for (UIView *sub in view.subviews) {
        if (MGMetalProbeViewHasMetalLayer(sub, metalLayerClass)) return YES;
    }
    return NO;
}

static BOOL MGMetalProbeWindowHasMetalLayer(UIWindow *window) {
    if (!window) return NO;
    Class metalLayerClass = NSClassFromString(@"CAMetalLayer");
    if (!metalLayerClass) return NO;
    if (window.layer && [window.layer isKindOfClass:metalLayerClass]) return YES;
    return MGMetalProbeViewHasMetalLayer(window.rootViewController.view ?: window, metalLayerClass);
}

BOOL MGMetalBlurInstall(void) {
    if (![NSThread isMainThread]) return NO;
    BOOL sawMetal = NO;
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (MGMetalProbeWindowHasMetalLayer(window)) { sawMetal = YES; break; }
        }
        if (sawMetal) break;
    }
    if (sawMetal) {
        NSLog(@"[Calenor][MG] Metal path blocked: CAMetalLayer present but no verified frame input/output contract; not repeating presentDrawable hook");
        MGRenderStateSetStatus(@"Metal 模糊阻塞：检测到 Metal 图层，但缺少可验证的帧输入/输出注入契约（不重复 presentDrawable 钩子）");
    } else {
        NSLog(@"[Calenor][MG] Metal path blocked: no CAMetalLayer found; using GLES/overlay channel");
        MGRenderStateSetStatus(@"Metal 模糊阻塞：未检测到可用 CAMetalLayer，实际通道走 GLES/覆盖层");
    }
    return NO;
}

void MGMetalBlurUninstall(void) {
    // 从未安装任何 Metal 钩子或持有纹理/队列，无需还原。
}
