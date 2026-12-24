// FHGameHook.h —— 路线 B：替换 FishingHook vtable 槽位 91
#pragma once
#import <Foundation/Foundation.h>

void FHGameHookInstall(void);
void FHGameHookRefresh(void);
NSString *FHCompactReport(void);
float FHTuneValue(int index);
void FHChangeTune(int index, float value);
NSString *FHGameHookStatus(void);
BOOL FHGameHookInstalled(void);
NSString *FHGameHookProbeSummary(void);
