// CalenorDangoSelfCheck.h — -36 流程门禁：dylib 内置自检，首开写 json + 日志打印
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface CalenorDangoSelfCheck : NSObject
// 首开（每进程一次）延迟 3s 采集并写盘；cardProvider 供 winRect_vs_cardRect 对照
+ (void)scheduleWithHost:(UIView *)host cardProvider:(UIView * _Nullable (^_Nullable)(void))cardProvider;
+ (nullable NSString *)lastReportPath;
// -40 R11：面板无关的启动轻量探针（延迟 3s 无条件落盘，不依赖音乐视图）
+ (void)scheduleBootProbe;
// -43 R17：屏上诊断页读取最近一次 SelfCheck 快照（无采样时返回空字典）
+ (NSDictionary<NSString *, id> *)currentReport;
@end

NS_ASSUME_NONNULL_END