// CalenorDiag.h — R150 面板诊断日志工具（不依赖电脑/文件管理器，面板内直接看日志）。
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

NSString *CalenorDiagDocumentsPath(void);
/// 统一诊断日志（Documents/CalenorDiag.log；>300KB 自动重写）
NSString *CalenorDiagPath(void);
void CalenorDiagLog(NSString *module, NSString *format, ...) NS_FORMAT_FUNCTION(2, 3);

/// 已知日志文件路径（存在才返回；含 CalenorDiag.log / CalenorESP.log / CalenorLaunch.log / calenor_playback.log）
NSArray<NSString *> *CalenorDiagExistingLogPaths(void);
/// 合并读取各日志尾部（每文件最多 maxBytes 字节），供面板直接展示/复制
NSString *CalenorDiagCombinedLog(NSUInteger maxBytes);
/// 清除单个日志文件（只允许清已知日志路径或沙盒内日志）
BOOL CalenorDiagClearPath(NSString *path);
/// 清除全部已知日志
BOOL CalenorDiagClearAll(void);

NS_ASSUME_NONNULL_END
