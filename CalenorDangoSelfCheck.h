// CalenorDangoSelfCheck.h — -36 流程门禁：dylib 内置自检，首开写 json + 日志打印
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface CalenorDangoSelfCheck : NSObject
+ (void)scheduleWithHost:(UIView *)host cardProvider:(UIView * _Nullable (^_Nullable)(void))cardProvider;
+ (nullable NSString *)lastReportPath;
+ (void)scheduleBootProbe;
+ (NSDictionary<NSString *, id> *)currentReport;
@end

NS_ASSUME_NONNULL_END
