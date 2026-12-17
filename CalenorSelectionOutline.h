// CalenorSelectionOutline.h — R86 方块选中轮廓（真实 HitResult + 自绘 AABB 12 边；颜色/粗细可调）。
//
// 架构口径（覆盖 R20–R30 的 GLES program 克隆旁路）：
//   - 不再 hook glShaderSource/glLinkProgram/glUseProgram/glDraw*，不克隆 shader/program，
//     不另画一套 GLES 线框；保留原版白色半透明高亮的原始几何与渲染路径。
//   - R86 主路线（自绘 HUD 覆盖层）：只读游戏真实选中结果
//     Level+0x4B8 → HitResult*（+0x18 type=0 / +0x1C face / +0x20 BlockPos），
//     仅当类型为方块命中时，把该方块 AABB 8 角投影到屏幕，CAShapeLayer 画 12 条描边线段；
//     指向空气/实体或读取失败 → 不出框（不再用准星空气 DDA 终点格冒充选中）。
//     局限：当前形态是 1×1×1 全方块，非台阶/楼梯等异形真实轮廓，且覆盖层无游戏深度测试；
//     与原生完全一致需另做 Route A（原版 SelectionOverlayObject/材质接管）。
//   - 旁路（诊断保留）：WireframeQueue vtable 槽函数级 hook（仅写 __DATA_CONST 槽，不改 __TEXT），
//     旧 GLES 克隆通道已移除。
//   - 风格口径：标准方块选中描边框，颜色 + 粗细可调；粗细百分比 → 线宽 px（1–12px）。
//   - 红线：不写实体字段、不写游戏共享内存、不绕反作弊；失败即「不生效」，绝不闪退。
//
// 配置契约（键名固定，CalenorConsoleUI 辅助功能页按此读写）：
//   outline_enabled         Bool    默认 NO
//   outline_color_index     NSInteger 0–4，默认 0
//   outline_color_hex       String  默认 E8FBF9（6 位 RRGGBB，非法回退当前预设色）
//   outline_border_percent  Float   默认 0.08，钳 0.01–0.25（1%–25% → 线宽 1–12px）
//   outline_reach           Float   默认 5，钳 1–16（R86 起仅兼容保留，不再驱动 DDA）
//   outline_diag_capture    Bool    默认 NO；单次抓帧诊断开关（旧 WireframeQueue 旁路保留）
//   outline_debug_world_pos String  默认空；"x,y,z" 调试固定世界方块坐标，用于真机验证
//                             投影/配色/线宽链路；非游戏命中谓词。
//
// 运行时自采集（替代 probe09 PC 脚本，降级为备选）：
//   - 状态页快照 read-only dump idx2/3/4 槽函数入口地址 + 前 32 字节机器码 hex，供离线判语义；
//   - 单次抓帧入参快照（GPR x0–x7、FPU d0–d7 低 64 位）落状态页，用于判颜色/线宽寄存器或结构位置。
#ifndef CalenorSelectionOutline_h
#define CalenorSelectionOutline_h

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 当前诊断快照；仅在设置页 / 自检查询时构造（允许临时字典分配）。
/// 键契约：旧键保留兼容；R32 路线B 新增 vtable / 槽位 / thunk 命中计数键。
NSDictionary *CalenorSelectionOutlineSnapshot(void);

/// 设置保存后调用，刷新模块内缓存配置（UI 线程调用即可）。
void CalenorSelectionOutlineNotifyConfigChanged(void);

/// 惰性、幂等初始化：解析主程序 slide，安装 WireframeQueue vtable 槽位补丁。
void CalenorSelectionOutlineInstall(void);

/// 紧急恢复：还原 vtable 槽位、重置诊断状态；不触碰任何图集 / 资源字节。
void CalenorSelectionOutlineEmergencyRestore(void);

/// 卸载：还原槽位并重置诊断状态（幂等）。
void CalenorSelectionOutlineUninstall(void);

NS_ASSUME_NONNULL_END

#endif
