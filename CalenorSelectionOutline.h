// CalenorSelectionOutline.h — R47 方块选中轮廓（真实选中渲染路径已定位，接通前不绘制任何轮廓）。
//
// R47 状态（覆盖 R32/R34 的 DDA 占位与 WireframeQueue vtable hook 口径）：
//   - 旧 8B「相机 + DDA 网格步进 + CAShapeLayer 白框」不是游戏真实选中方块，已整体删除；
//     本模块不再创建任何 UIView/CAShapeLayer/CADisplayLink，也不再做屏幕空间自绘投影。
//   - R32 的 WireframeQueue vtable hook 经二进制复核为误判：WireframeQueue 继承
//     IStructureWireframeQueue（typeinfo 0x10EB8B400 "24IStructureWireframeQueue"），
//     是结构方块/调试线框队列，不参与方块选中描边；该 slot 补丁已移除。
//   - 真实选中渲染链（已静态定位，尚未安装 hook）：
//       MFC::SelectionOverlayObject 帧对象（dragon::frameobject::Frame<...> 成员），
//       经 dragon::framerenderer::drawutils::extractAndDrawWithExclusion<
//           Transparent/Opaque, MFC::SelectionOverlayObject> 绘制；
//       渲染 pass：BlockSelectionOverlay / BlockSelectionOverlayBlockEntity；
//       材质：selection_overlay / selection_overlay_opaque / selection_overlay_double_sided /
//             selection_overlay_opaque_for_skeleton / selection_box；
//       命中数据：InGamePlayScreen::_pick(float) -> lambda vtable 0x10EACA2C0 slot+0x30
//                 (0x1010C1CCC) -> picker 0x1010B645C；块形状：BlockSelectionBoxComponent
//                 (minecraft:selection_box)。
//   - 安全口径：未通过真机验证的 hook 一律不装；不写 __TEXT/__DATA_CONST、不写游戏字段、
//     不创建覆盖层；开关打开时最坏结果 = 不生效（无白框、无闪退）。真实 AABB 捕获/换色/加粗
//     作为下一步接入，见 Snapshot 的 outline_next_step 与 .m 末尾证据注释。
//
// 配置契约（键名固定，CalenorConsoleUI 辅助功能页按此读写；R47 仍读取/校验并回显快照，
// 真实渲染钩子接通前不影响画面）：
//   outline_enabled         Bool    默认 NO
//   outline_color_index     NSInteger 0–4，默认 0
//   outline_color_hex       String  默认 E8FBF9（6 位 RRGGBB，非法回退当前预设色）
//   outline_border_percent  Float   默认 0.08，钳 0.01–0.25（1%–25% → 线宽 1–12px）
//   outline_reach           Float   默认 5，钳 1–16（旧 DDA 射线可达格数；保留键兼容）
//   outline_diag_capture    Bool    默认 NO（旧 thunk 抓帧开关；R47 无 thunk，保留键兼容）
//   outline_debug_world_pos String  默认空（旧调试固定坐标；保留键兼容）
//
// 快照契约（CalenorDangoSelfCheck / 状态页读取；旧键全部保留，新增键只增不改）：
//   - 旧键：outline_mode / outline_active_route / outline_program_clone_ready /
//     outline_shader_signature / outline_draw_intercepts / outline_color_applied /
//     outline_width_px / outline_last_error / outline_texture_hooks_installed /
//     outline_fail_reason / outline_emergency_restore_count 等；
//   - R47 新增：outline_revision / outline_dda_removed / outline_real_selection_ready /
//     outline_wireframequeue_is_structure / outline_wireframequeue_hooked /
//     outline_selection_renderer / outline_selection_passes / outline_selection_materials /
//     outline_pick_path / outline_next_step。
#ifndef CalenorSelectionOutline_h
#define CalenorSelectionOutline_h

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 当前诊断快照；仅在设置页 / 自检查询时构造（允许临时字典分配）。
/// 旧键保留兼容；R47 新增真实选中链路定位证据键（见文件头契约）。
NSDictionary *CalenorSelectionOutlineSnapshot(void);

/// 设置保存后调用，刷新模块内缓存配置（UI 线程调用即可）。
void CalenorSelectionOutlineNotifyConfigChanged(void);

/// 惰性、幂等初始化：读取配置并解析主程序 slide（只读诊断）；R47 不安装任何 hook/覆盖层。
void CalenorSelectionOutlineInstall(void);

/// 紧急恢复：重置诊断状态；R47 无 vtable 槽位/覆盖层可还原，幂等且无副作用。
void CalenorSelectionOutlineEmergencyRestore(void);

/// 卸载：重置诊断状态（幂等）；R47 无 hook/覆盖层可卸载。
void CalenorSelectionOutlineUninstall(void);

NS_ASSUME_NONNULL_END

#endif
