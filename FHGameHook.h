// FHGameHook.h —— 路线 B：替换 FishingHook vtable 槽位 91
#pragma once
#import <Foundation/Foundation.h>

// 安装 hook（幂等；内部全量校验，失败即「不生效」并写日志，绝不崩）
void FHGameHookInstall(void);

// 设置变更后重新读取开关/范围（不重新安装）
void FHGameHookRefresh(void);

// 当前状态一行文字（给 UI 卡片）
NSString *FHCompactReport(void);
float FHTuneValue(int index);
void FHChangeTune(int index, float value);
NSString *FHGameHookStatus(void);

// 是否已成功安装
BOOL FHGameHookInstalled(void);

// 探针只读统计汇总（纯读自有静态变量，给 UI 日志查看卡；不写游戏内存、不调 VM API）
NSString *FHGameHookProbeSummary(void);
