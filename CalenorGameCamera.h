#import <Foundation/Foundation.h>
#import "CalenorWLGeometry.h"
#include "CalenorGameCameraCore.h"

NS_ASSUME_NONNULL_BEGIN
FOUNDATION_EXPORT NSNotificationName const CalenorGameCameraStatusDidChangeNotification;
// -41 R12：最近状态变化环形快照（容量 16，旧→新顺序）；记录 status 枚举/文本、wall 时间戳、world/client 是否非 0。
// 主线程写、主线程读快照，无锁；供 SelfCheck v6 与 boot 探针做加载期时序取证（路线2 裁决依据）。
NSArray<NSDictionary *> *CalenorGameCameraStatusSequenceSnapshot(void);
// Samples the actual game chain during the lyric display callback. Main-thread-only.
CalenorGameCameraStatus CalenorGameCameraCopyCamera(CalenorWLCamera *camera,
                                                  uintptr_t *world, uintptr_t *client);
// 世界锁定对象专用：防撕裂后原始相机（不做指数平滑），follow=0 / placed 投影走这条。
CalenorGameCameraStatus CalenorGameCameraCopyRawCamera(CalenorWLCamera *camera,
                                                        uintptr_t *world, uintptr_t *client);
// 完整只读快照：包含已校验链上的 primaryPlayer；不新增游戏偏移。
CalenorGameCameraStatus CalenorGameCameraCopyFrame(CalenorWLCamera *camera,
                                                  CalenorGameCameraFrame *frame);
// P1-2 动态模糊速度场专用：完整帧校验 + 原始（未平滑）相机位姿，避免 10ms 指数平滑给
// 速度场引入滞后；frame 输出与 CopyFrame 一致，camera 输出取防撕裂后的原始相机。
CalenorGameCameraStatus CalenorGameCameraCopyRawFrame(CalenorWLCamera *camera,
                                                      CalenorGameCameraFrame *frame);
CalenorGameCameraStatus CalenorGameCameraLastStatus(void);
uintptr_t CalenorGameCameraImageBase(void);
NSString *CalenorGameCameraStatusText(void);

#if defined(CALENOR_GAME_CAMERA_TESTING)
// Compiled only into the simulator test host; production always uses mach_task_self.
void CalenorGameCameraInstallTestIO(CalenorGameCameraIO io, uintptr_t imageBase,
                                  const uint8_t *uuid);
#endif
NS_ASSUME_NONNULL_END
