// FHLog.h —— 落盘日志（App 沙盒 Documents/FH_RouteB.log）
#pragma once
#import <Foundation/Foundation.h>

// 追加一行（自动带时间戳），失败静默
void FHLog(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);

// 取日志完整路径（拿不到返回 nil）
NSString *FHLogPath(void);

// 只读读取日志最后 maxLines 行（在写侧同一串行队列上执行；不写文件、不调 VM API）
NSArray<NSString *> *FHLogReadTail(NSInteger maxLines);

// 启动时清空旧日志，写入文件头
void FHLogReset(NSString *header);
