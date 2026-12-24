// CalenorDiag.h — R150 面板诊断日志工具（不依赖电脑/文件管理器，面板内直接看日志）。
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

NSString *CalenorDiagDocumentsPath(void);
NSString *CalenorDiagPath(void);
void CalenorDiagLog(NSString *module, NSString *format, ...) NS_FORMAT_FUNCTION(2, 3);
NSArray<NSString *> *CalenorDiagExistingLogPaths(void);
NSString *CalenorDiagCombinedLog(NSUInteger maxBytes);
BOOL CalenorDiagClearPath(NSString *path);
BOOL CalenorDiagClearAll(void);

NS_ASSUME_NONNULL_END
