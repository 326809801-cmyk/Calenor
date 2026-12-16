#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 把日志同时写到文件和控制台。文件首选 /var/mobile/Documents/CalenorLogs/CalenorLaunch.log，
/// 写不进去依次退到 /var/mobile/Library/Logs/CalenorLaunch.log 与 App tmp 目录；
/// 文件有行数上限（R32：2000 行），超出自动只留尾部，不会无界增长。排查闪退/吞触控时把这个文件发回来即可。
void CLNLog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);

/// 日志文件路径（给外面提示用）
NSString *CLNLogPath(void);

/// 触控命中诊断：记录点击坐标与命中视图类名（nil 表示穿透到下层）。
/// stage 为调用路径（胶囊热区 / 窗口兜底 tap / 加载页 等）。
void CLNLogHit(NSString *stage, CGPoint point, UIView *_Nullable hitView);

/// 跑一段可能抛异常的代码：出了异常只记日志，不让它把游戏带崩
/// 返回 NO 表示这段代码抛了异常
BOOL CLNSafeRun(NSString *stage, dispatch_block_t block);

/// 最近一次 CLNSafeRun 抓到的异常（没有则为 nil）
NSString * _Nullable CLNLastError(void);

NS_ASSUME_NONNULL_END
