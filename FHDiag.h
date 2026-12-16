// FHDiag.h —— 鱼钩诊断（只读，绝不写内存）
//
// 安全铁律：
//   1) 任何地址在解引用之前，必须先用 vm_region_64 确认它落在已映射区间内；
//   2) 越界一律放弃并报告，绝不解引用；
//   3) vm_protect 只做「申请→立刻还原」，全程不写任何字节。
#pragma once
#import <Foundation/Foundation.h>

// 启动后跑一次，结果缓存
void FHDiagRun(void);

// 按需触发（由辅助功能页调用）：读设置 + 跑诊断。加载期不执行。
void FHBootLazy(void);

// 取缓存的多行报告（未跑过则返回 @"诊断未运行"）
NSString *FHDiagCached(void);
