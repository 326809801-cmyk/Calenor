// FHCommon.h —— 全局设置与状态（UI 层与 hook 层共用）
#pragma once
#import <Foundation/Foundation.h>

// 目标碰撞边长（单位：格 / block）。0 表示不放大（保持原版）。
extern float FHRange(void);
extern void  FHSetRange(float v);

// 功能总开关
extern BOOL  FHEnabled(void);
extern void  FHSetEnabled(BOOL v);

// P3 slot89 寄存器路线半径 R（格）。0 = 关（纯透传原版 ±0.3）；>0 夹紧 0.3~2.0
extern float FHP3Radius(void);
extern void  FHSetP3Radius(float v);

// hook 状态文字（给悬浮窗显示）
extern NSString *FHStatusText(void);
extern void      FHSetStatusText(NSString *s);

// 设置读写（NSUserDefaults，键带 fh_ 前缀）
extern void FHLoadSettings(void);
extern void FHSaveSettings(void);

// 默认值
// 0.3 = 游戏原版窄相外扩；默认放大到 1 格
#define FH_DEFAULT_RANGE 1.0f
#define FH_MIN_RANGE     0.3f
#define FH_MAX_RANGE     4.0f    // R85：止损上限 10→4 格（大 pad 会失效/穿体；用户要求最大范围 4 格）
#define FH_VANILLA_RANGE 0.3f
// 热修：ON 状态下半径缺失/为 0 时的新默认值（要原版请关总开关；ON+0 不再合法）
#define FH_DEFAULT_RADIUS 4.0f

// 旧单半径 R 区间常量（历史遗留，现已由下面的 W/H 双参数取代；保留以兼容外部引用，不再接入新链路）。
#define FH_F0_BOX_MIN     1.0f
#define FH_F0_BOX_MAX     4.0f
#define FH_F0_BOX_DEFAULT 2.0f

// F0 宽相搜索盒：宽（X/Z 半宽）+ 高（Y 半高）两个独立参数（格/block）。
// 盒心不动，三轴半边长取「原半边长」与「宽/高」的较大值；默认近身走位难躲档位。
#define FH_F0_W_MIN       0.5f
#define FH_F0_W_MAX       4.0f
#define FH_F0_W_DEFAULT   3.0f
#define FH_F0_H_MIN       0.5f
#define FH_F0_H_MAX       4.0f
#define FH_F0_H_DEFAULT   2.0f
// 穿体扫掠膨胀上限（各轴，格/tick）：查询盒按钩子本 tick 位移膨胀，超出截断；热路径零分配。
#define FH_F0_SWEEP_MAX   4.0f

// F0 宽相盒宽/高读取与写入（滑杆联动；内部按上述区间夹紧，落 fh_f0_box_w / fh_f0_box_h）。
extern float FHGetF0BoxW(void);
extern void  FHSetF0BoxW(float v);
extern float FHGetF0BoxH(void);
extern void  FHSetF0BoxH(float v);

// ── 双开关（运行时分层，互不干扰）──────────────────────────────
// 开关A「碰撞箱增强」= F0 宽高盒（key fh_f0_box_enabled，默认开）。
// 开关B「追踪吸附」= homing 暴力追击（key fh_homing_enabled，R110 默认开）；F-19 位置 snap 为其末选路线 c。
extern BOOL  FHF0BoxEnabled(void);
extern void  FHSetF0BoxEnabled(BOOL v);
extern BOOL  FHHomingEnabled(void);
extern void  FHSetHomingEnabled(BOOL v);
