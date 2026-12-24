// CalenorKillFXOverlay.h — R165：UIKit 2D 投影后备（用于 RenderDragon/Metal 下 GLES presentFramebuffer 钩子不触发的环境）
// 只做本地屏幕叠加；不读写游戏内存（相机沿用现有 CalenorGameCameraCopyRawFrame）。
#import <Foundation/Foundation.h>
#ifdef __cplusplus
extern "C" {
#endif
void CalenorKillFXOverlayPlay(int style, float wx, float wy, float wz, float duration, float r, float g, float b);
void CalenorKillFXOverlayStop(void);
BOOL CalenorKillFXOverlayActive(void);
#ifdef __cplusplus
}
#endif
