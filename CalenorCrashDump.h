#ifndef CalenorCrashDump_h
#define CalenorCrashDump_h

@class NSString;

// P0 取证（只采集落盘，不吞崩溃）：
// 安装链式未捕获异常 handler 与崩溃信号 handler，把 backtrace 落盘到 Documents。
// 旧 handler 先保存、落盘后继续 chain；崩溃默认行为（终止进程）保留。
void CalenorCrashDumpInstall(void);

// 最近一次落盘文件的 C 路径（供自检判断存在性/时间戳；文件不存在也返回路径）。
const char *CalenorCrashDumpLastPathC(void);

// 读取最近一次崩溃记录全文（信号/异常名 + backtrace）；无记录时返回空串。
// 读取顺序：CalenorLogs 目录优先，回退宿主 Documents；供插件内「崩溃日志」页直接展示。
NSString *CalenorCrashDumpLatestText(void);

#endif
