// CalenorSelectionOutline.h — R63 恢复 R46/R42 方块选中轮廓（8B 自绘：准星 DDA + AABB 12 边投影，颜色/粗细可调；WireframeQueue 误判 hook 已停用）。
//
// 架构口径（覆盖 R20–R30 的 GLES program 克隆旁路）：
//   - 不再 hook glShaderSource/glLinkProgram/glUseProgram/glDraw*，不克隆 shader/program，
//     不另画一套 GLES 线框；保留原版白色半透明高亮的原始几何与渲染路径。
//   - 8B 主路线（自绘 HUD 覆盖层）：复用已有相机读取链取相机位姿/投影，准星方向 DDA 网格步进
//     （≤16 格、步进 ≤96 次）求交目标方块，AABB 8 角投影到屏幕，CAShapeLayer 画 12 条描边线段；
//     颜色 / 粗细直接绑定配置项，不依赖游戏内部渲染函数，也不等游戏端命中坐标回传。
//     块源占用谓词（首个实心格判定）偏移尚未映射，当前走到 reach 终端格；映射后在 .m 内预留接口落地。
//   - 旁路（诊断保留）：WireframeQueue vtable 槽函数级 hook（仅写 __DATA_CONST 槽，不改 __TEXT），
//     thunk 尾调原函数并计数；旧 GLES 克隆通道已移除。
//   - 风格口径：标准方块选中描边框（选中方块后的常见描边样式），颜色 + 粗细可调；
//     粗细百分比 → 线宽 px（1–12px）。
//   - 红线：不写实体字段、不写游戏共享内存、不绕反作弊；失败即「不生效」，绝不闪退。
//
// 配置契约（键名固定，CalenorConsoleUI 视觉美化页按此读写）：
//   outline_enabled         Bool    默认 NO
//   outline_color_index     NSInteger 0–4，默认 0
//   outline_color_hex       String  默认 E8FBF9（6 位 RRGGBB，非法回退当前预设色）
//   outline_border_percent  Float   默认 0.08，钳 0.01–0.25（1%–25% → 线宽 1–12px）
//   outline_reach           Float   默认 5，钳 1–16（DDA 射线可达格数，世界单位=格）
//   outline_diag_capture    Bool    默认 NO；单次抓帧诊断开关：开后在下一次 thunk 入口
//                             抓拍一次 x0–x7 / d0–d7 入参到插件 BSS，随即自动关闸；
//                             只读采集，不写游戏字段/共享内存/__TEXT。
//   outline_debug_world_pos String  默认空；"x,y,z" 调试固定世界方块坐标，用于真机验证
//                             投影/配色/线宽链路；非游戏命中谓词，落点未定位前缺省不出框。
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
