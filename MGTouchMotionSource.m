#import "MGTouchMotionSource.h"
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <stdatomic.h>
#import <math.h>

typedef void (*MGSendEventFunction)(id, SEL, UIEvent *);

static MGSendEventFunction gOriginalSendEvent = NULL;
static _Atomic BOOL gMotionSourceActive = NO;
static _Atomic int gUiTouchRejectedCount = 0;

static void MGSendEventStub(id self, SEL command, UIEvent *event) {
    // 先无条件转发原实现：本桩只做观察计数，不拦截/过滤事件下发链。
    if (gOriginalSendEvent) gOriginalSendEvent(self, command, event);
    if (!atomic_load_explicit(&gMotionSourceActive, memory_order_relaxed) || !event || event.type != UIEventTypeTouches) return;
    @try {
        for (UITouch *touch in event.allTouches) {
            if (!touch || touch.phase != UITouchPhaseMoved) continue;
            UIWindow *ownerWindow = touch.window;
            // 插件自身窗口/面板承载窗均为 statusBar 以上高 level（HUD/面板/歌词/欢迎窗），
            // 其上触摸与面板滚动判定为 UI 操作，拒绝进入模糊速度场。
            BOOL pluginSurface = ownerWindow && ownerWindow.windowLevel > UIWindowLevelStatusBar;
            UIView *referenceView = touch.view ?: touch.window;
            if (!referenceView) {
                if (pluginSurface) atomic_fetch_add_explicit(&gUiTouchRejectedCount, 1, memory_order_relaxed);
                continue;
            }
            CGRect refBounds = referenceView.bounds;
            if (!isfinite(refBounds.size.width) || refBounds.size.width <= 1.0) continue;
            // 左半屏为摇杆/平移区；右半屏游戏视角拖动也只由相机矩阵判定，触摸本身不喂速度。
            CGPoint current = [touch locationInView:referenceView];
            if (!isfinite(current.x) || !isfinite(current.y)) continue;
            double halfWidth = refBounds.size.width * 0.5;
            BOOL joystickZone = halfWidth > 1.0 && current.x < halfWidth;
            if (pluginSurface || joystickZone) {
                atomic_fetch_add_explicit(&gUiTouchRejectedCount, 1, memory_order_relaxed);
            }
        }
    } @catch (__unused NSException *exception) {
    }
}

void MGTouchMotionSourceInstall(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            MGTouchMotionSourceInstall();
        });
        return;
    }
    Method method = class_getInstanceMethod([UIApplication class], @selector(sendEvent:));
    if (!method) return;
    IMP currentImplementation = method_getImplementation(method);
    if (currentImplementation == (IMP)MGSendEventStub) {
        atomic_store_explicit(&gMotionSourceActive, YES, memory_order_release);
        return;
    }
    if (!currentImplementation) return;
    gOriginalSendEvent = (MGSendEventFunction)currentImplementation;
    method_setImplementation(method, (IMP)MGSendEventStub);
    atomic_store_explicit(&gMotionSourceActive, YES, memory_order_release);
}

void MGTouchMotionSourceUninstall(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            MGTouchMotionSourceUninstall();
        });
        return;
    }
    atomic_store_explicit(&gMotionSourceActive, NO, memory_order_release);
    atomic_store_explicit(&gUiTouchRejectedCount, 0, memory_order_relaxed);
    Method method = class_getInstanceMethod([UIApplication class], @selector(sendEvent:));
    if (!method || method_getImplementation(method) != (IMP)MGSendEventStub) return;
    if (gOriginalSendEvent) method_setImplementation(method, (IMP)gOriginalSendEvent);
    gOriginalSendEvent = NULL;
}

int MGTouchMotionUiTouchRejectedCount(void) {
    return atomic_load_explicit(&gUiTouchRejectedCount, memory_order_relaxed);
}
