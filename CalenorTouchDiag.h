// CalenorTouchDiag.h — r17 触控诊断（仅 C 接口，符号 hidden，不进导出表，ABI 不变）
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

// 全模块符号 hidden：导出表与 r16 保持逐项一致（ABI 不变）
#define TD_HIDDEN __attribute__((visibility("hidden")))

#ifdef __cplusplus
extern "C" {
#endif

#define CALENOR_TD_BUCKETS 40
typedef struct {
    unsigned int ev, tev, began, moved, ended, cancelled;
    unsigned int cancelRecognizer, cancelSystem;
    unsigned int hitTestCalled, hitIntercept, maxFingers;
    unsigned int latBuckets[CALENOR_TD_BUCKETS];
    double latSum, latMax, gameSum, gameMax, plugSum, plugMax, gapMax;
    unsigned int latOver8, latOver16, gapOver50;
    int hasData;
} CalenorTouchSnapshot;

/// 开关（跟随“性能日志”开关自动启停；关闭时热路径只多一条 static BOOL 读）
TD_HIDDEN void CalenorTouchDiagSetEnabled(BOOL on);
TD_HIDDEN BOOL CalenorTouchDiagIsOn(void);

/// 每个 UIApplication sendEvent: 调用一次（主线程）。arriveTs 进入桩时刻，afterOrigTs 原实现返回时刻。
TD_HIDDEN void CalenorTouchDiagNoteEvent(UIEvent *event, double arriveTs, double afterOrigTs);
TD_HIDDEN void CalenorTouchDiagNoteHitTest(BOOL intercepted);

/// r9 L6：主线程只取原始快照并复位；行格式化交给 PerfLog 专用串行队列。
TD_HIDDEN void CalenorTouchDiagSnapshotAndReset(void *outSnapshot, size_t size);
TD_HIDDEN NSString *CalenorTouchDiagFormatReport(const CalenorTouchSnapshot *snapshot);

/// 只复位窗口统计
TD_HIDDEN void CalenorTouchDiagResetWindow(void);

#ifdef __cplusplus
}
#endif

// 无 C 导出需求时也不参与导出：实现文件里用 visibility hidden 也可以；此处保持纯 C 声明即可。
