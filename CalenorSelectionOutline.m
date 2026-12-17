// CalenorSelectionOutline.m — R47：移除 DDA 假白框与误判的 WireframeQueue hook；
// 真实选中方块渲染链已静态定位，但尚未安全接通，本版本不绘制任何轮廓（零假框、零闪退面）。
//
// 口径（覆盖 R32/R34 的 8B DDA 主路线 + WireframeQueue 旁路）：
//   1) 旧 8B「相机 + DDA 网格步进 + CAShapeLayer 12 边」不是游戏真实选中方块：
//      DDA 无块源占用谓词（恒 NO），只会沿准星画到 reach 终端格，属于错误占位白框；
//      R47 已整体删除覆盖层、CADisplayLink、投影与 DDA 代码，开启开关也不会绘制任何假轮廓。
//   2) R32 的 WireframeQueue vtable hook 经重新逆向确认是误判：
//      - 0x10EB8B3C0 vtable 的 typeinfo 0x10EB8B3E8 = "14WireframeQueue"，
//        且为 __si_class_type_info（BIND 9），基类指针 0x10EB8B3F8 -> 0x10EB8B400 =
//        "24IStructureWireframeQueue"（0x10D185DDE）。它是结构方块/调试线框队列，不是选中轮廓。
//      - slot idx2 0x101B3C6BC 接收两个 Vec3*（AABB min/max）与一个查询键，读取 4 个
//        mce::Color 常量（0x10D9E2FD0 青 / 0x10D9E2FC0 绿 / 0x10D9E2FB0 红 / 0x10DEF1A48 白），
//        把 AABB 各向外扩 0.005/0.02 批量生成 12 条粗线；idx3/idx4 仅是清理/判空，非渲染槽。
//        轴线配色 + 外扩线框与游戏选中描边（selection_overlay*）无关，故移除该补丁。
//   3) 真实选中渲染链（已定位，未装 hook）：
//      - 帧对象：MFC::SelectionOverlayObject，随 dragon::frameobject::Frame<...> 提交；
//        RTTI 证据：0x10D3C3ADF / 0x10D3C5253（Transparent）、0x10D456BD5 / 0x10D458EE5（Opaque）
//        的 extractAndDrawWithExclusion<..., MFC::SelectionOverlayObject>。
//      - 渲染 pass：BlockSelectionOverlay（0x10E1C1E3F）、BlockSelectionOverlayBlockEntity
//        （0x10E1C1609），在帧渲染资源初始化函数 0x10380E900 内注册（0x10380E964/0x10380EAA8、
//        0x10380FC74/0x10380FCB4）。
//      - 材质/着色器：selection_overlay 系列 0x10E175A54..0x10E175B67（材料初始化
//        0x1023DAF74..0x1023DB15C），shaders/selection_box.vertex 0x10E1C378D、
//        shaders/uv_selection_overlay.vertex 0x10E1C15D0。
//      - 命中数据：InGamePlayScreen::_pick(float) @0x1010B5418 构造 std::function lambda
//        (__func vtable 0x10EACA2C0，operator() 槽 +0x30 = 0x1010C1CCC，尾调 picker
//        0x1010B645C)；结果由 0x1010D3CB4 里的虚调用写出两个 HitResult（结果结构 +0x20/+0xA8，
//        各 0x88 字节），再经 LocalPlayer vtable +0xDF0/+0xDF8 回写；
//        HitResultContainer::LocalPlayerContainer typeinfo 0x10ECEFE28、vtable 0x10ECEFE00、
//        push 方法 0x103EDC534（每条 0x110 = 2×0x88）。
//      - 块选中形状：BlockSelectionBoxComponent / BlockSelectionBoxDescription
//        (minecraft:selection_box，origin/size 以 1/16 格为单位)，注册点 0x107F41188/0x107F4127C。
//   4) 安全红线：未经过真机验证的内部 hook 一律不装；不写 __TEXT / __DATA_CONST，不写游戏字段，
//      不绕反作弊，不创建覆盖层；最坏结果 = 开启后不生效（无白框、无闪退）。
//
// 下一步（详见文件末尾“R47 逆向证据与接入路径”注释）：
//   优先定位并 hook MFC::SelectionOverlayObject 的构建/绘制（在它读取真实 AABB/矩阵处捕获，
//   并覆写材质颜色/线宽）；备选是 hook _pick lambda vtable 0x10EACA2F0 捕获真实 HitResult，
//   再用 BlockSelectionBoxComponent 取真实 AABB。接通前保持本文件「不绘制」状态。

#import "CalenorSelectionOutline.h"
#import "CalenorConfig.h"

#import <Foundation/Foundation.h>
#import <dispatch/dispatch.h>
#import <mach/mach.h>
#import <mach/vm_map.h>
#import <mach-o/dyld.h>
#import <math.h>
#import <stdint.h>
#import <string.h>

#pragma mark - 静态证据常量（均重新对上传主程序 minecraftpe 校验）

// __TEXT va=0x100000000 size=0xEA04000；__DATA_CONST va=0x10EA04000
#define kTextVMAddr      0x100000000ULL
#define kTextVMSize      0xEA04000ULL

// WireframeQueue（仅保留只读诊断；R47 已确认它是结构线框队列，不再安装任何槽位补丁）：
//   vtable 0x10EB8B3C0；typeinfo 0x10EB8B3E8 ("14WireframeQueue")；
//   基类 typeinfo 0x10EB8B400 ("24IStructureWireframeQueue")；
//   slot idx2/3/4 = 0x101B3C6BC / 0x101B3CCDC / 0x101B3CD2C。
#define kWqVtableVA       0x10EB8B3C0ULL
#define kWqTypeInfoVA     0x10EB8B3E8ULL
#define kWqBaseTypeInfoVA 0x10EB8B400ULL
#define kWqSlotCount      3
static const uint64_t kWqSlotStaticVA[kWqSlotCount] = {
    0x101B3C6BCULL, 0x101B3CCDCULL, 0x101B3CD2CULL
};
#define kWqSlotCodeBytes  32

#pragma mark - 预设色 / 线宽映射（配置契约保持不变）

// 五预设色板：0 淡青带白（默认 E8FBF9）/ 1 青色 / 2 紫色 / 3 纯白 / 4 黑色。
static NSArray<NSString *> *CalenorOutlinePresetHexes(void) {
    return @[ @"E8FBF9", @"57E6D8", @"B79CFF", @"FFFFFF", @"1A1A1A" ];
}

#define kOutlineMinWidthPx 1
#define kOutlineMaxWidthPx 12

// 可达距离钳制（旧 DDA 口径；保留配置键与合法性校验）。
#define kOutlineReachMin   1
#define kOutlineReachMax   16

static BOOL CalenorOutlineParseHex(NSString *hex, CGFloat *r, CGFloat *g, CGFloat *b) {
    if (![hex isKindOfClass:[NSString class]]) return NO;
    NSString *s = [hex stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([s hasPrefix:@"#"]) s = [s substringFromIndex:1];
    if (s.length != 6) return NO;
    NSPredicate *pred = [NSPredicate predicateWithFormat:@"SELF MATCHES %@", @"^[0-9A-Fa-f]{6}$"];
    if (![pred evaluateWithObject:s]) return NO;
    unsigned int v = 0;
    [[NSScanner scannerWithString:s] scanHexInt:&v];
    *r = ((v >> 16) & 0xFF) / 255.0;
    *g = ((v >> 8) & 0xFF) / 255.0;
    *b = (v & 0xFF) / 255.0;
    return YES;
}

// 粗细映射：1%–25% → 1–12px（配置口径保留；真实渲染器接通后直接用作线宽/材质参数）。
static int CalenorOutlineWidthPxFromPercent(CGFloat pct) {
    if (pct < 0.01) pct = 0.01;
    if (pct > 0.25) pct = 0.25;
    int px = kOutlineMinWidthPx +
             (int)round((pct - 0.01) / 0.24 * (kOutlineMaxWidthPx - kOutlineMinWidthPx));
    if (px < kOutlineMinWidthPx) px = kOutlineMinWidthPx;
    if (px > kOutlineMaxWidthPx) px = kOutlineMaxWidthPx;
    return px;
}

#pragma mark - 状态

static NSRecursiveLock *sLock = nil;
static BOOL sInstalled = NO;

// 配置缓存（UI 线程刷新；快照读取）
static BOOL sCfgEnabled = NO;
static NSInteger sCfgColorIndex = 0;
static NSString *sCfgHex = @"E8FBF9";
static CGFloat sCfgBorder = 0.08;
static CGFloat sCfgReach = 5.0;
static NSString *sCfgDebugPos = @"";
static BOOL sDiagCaptureCfg = NO;
static BOOL sDiagOverlayCfg = NO;
static int sWidthPx = 1;

// 主程序定位（只读诊断）
static BOOL sMainImageFound = NO;
static int64_t sSlide = 0;
static long long sInstallTries = 0;
static long long sInstallFail = 0;
static NSUInteger sEmergencyRestoreCount = 0;

// 快照文本
static NSString *sFailReason = @"未初始化";
static NSString *sActiveRoute = @"unadapted";
static NSString *sDescriptor = @"none";
static NSString *sLastError = @"none";
static NSString *sBackend = @"not_sampled";

// 本路线不安装任何纹理上传钩子；固定 0 供自检/verify 负向核对。
static const int sTextureHooksInstalled = 0;

#pragma mark - 段归属 / 主程序定位 / 只读代码读取

static BOOL OutlineInText(uint64_t va) {
    return va >= kTextVMAddr && va < kTextVMAddr + kTextVMSize;
}

// read-only 读 __TEXT 机器码（vm_read_overwrite，不写目标页）；rtAddr 为运行期地址。
static BOOL OutlineSafeReadText(uint64_t rtAddr, int64_t slide, void *dst, size_t cap) {
    if (!dst || cap == 0) return NO;
    if (!OutlineInText(rtAddr - (uint64_t)slide)) return NO;
    vm_size_t sz = 0;
    kern_return_t kr = vm_read_overwrite(mach_task_self(), (vm_address_t)rtAddr,
                                         (vm_size_t)cap, (vm_address_t)dst, &sz);
    return kr == KERN_SUCCESS && sz == (vm_size_t)cap;
}

static NSString *OutlineHexDump(const void *buf, size_t n) {
    static const char h[] = "0123456789ABCDEF";
    NSMutableString *s = [NSMutableString stringWithCapacity:n * 2];
    const unsigned char *p = buf;
    for (size_t i = 0; i < n; i++) {
        [s appendFormat:@"%c%c", h[(p[i] >> 4) & 0xF], h[p[i] & 0xF]];
    }
    return s;
}

// 主程序镜像按名后缀 minecraftpe 定位（与 HookEngine 同口径；找不到返回 -1，不兜底）。
static int OutlineMainImageIndex(void) {
    uint32_t n = _dyld_image_count();
    for (uint32_t i = 0; i < n; i++) {
        const char *name = _dyld_get_image_name(i);
        if (!name) continue;
        size_t len = strlen(name);
        if (len >= 11 && strcmp(name + len - 11, "minecraftpe") == 0) return (int)i;
    }
    return -1;
}

#pragma mark - 配置 / 适配状态（R47：不安装任何 hook，不创建任何覆盖层）

// 只读定位主程序 slide，供快照/只读槽位 dump 使用；不写目标内存。
static void OutlineLocateImageLocked(void) {
    int idx = OutlineMainImageIndex();
    sMainImageFound = (idx >= 0);
    sSlide = sMainImageFound ? (int64_t)_dyld_get_image_vmaddr_slide((uint32_t)idx) : 0;
}

static void OutlineRefreshConfigLocked(void) {
    CalenorConfig *cfg = [CalenorConfig shared];
    sCfgEnabled = [cfg boolForKey:@"outline_enabled" default:NO];
    sCfgColorIndex = [cfg integerForKey:@"outline_color_index" default:0];
    if (sCfgColorIndex < 0 || sCfgColorIndex >= (NSInteger)CalenorOutlinePresetHexes().count) {
        sCfgColorIndex = 0;
    }
    NSString *stored = [cfg objectForKey:@"outline_color_hex" default:CalenorOutlinePresetHexes()[0]];
    NSString *fallback = CalenorOutlinePresetHexes()[(NSUInteger)sCfgColorIndex];
    NSString *hex = ([stored isKindOfClass:[NSString class]] && stored.length == 6) ? stored : fallback;
    CGFloat rr = 0, gg = 0, bb = 0;
    if (!CalenorOutlineParseHex(hex, &rr, &gg, &bb)) hex = fallback;
    (void)rr; (void)gg; (void)bb; // 仅校验 HEX 合法性；像素值由真实渲染器接通后消费
    sCfgHex = hex;

    CGFloat pct = [cfg floatForKey:@"outline_border_percent" default:0.08];
    sCfgBorder = pct;
    sWidthPx = CalenorOutlineWidthPxFromPercent(pct);

    CGFloat reach = [cfg floatForKey:@"outline_reach" default:5.0];
    if (reach < kOutlineReachMin) reach = kOutlineReachMin;
    if (reach > kOutlineReachMax) reach = kOutlineReachMax;
    sCfgReach = reach;

    NSString *dbgPos = [cfg objectForKey:@"outline_debug_world_pos" default:nil];
    sCfgDebugPos = [dbgPos isKindOfClass:[NSString class]] ? dbgPos : @"";

    sDiagCaptureCfg = [cfg boolForKey:@"outline_diag_capture" default:NO];
    sDiagOverlayCfg = [cfg boolForKey:@"outline_diag_overlay" default:NO];

    // 关闭时仍只读解析 slide，保证状态页/自检能核对静态地址与镜像定位。
    OutlineLocateImageLocked();
    sDescriptor = @"none";
    sBackend = @"not_sampled";

    if (!sCfgEnabled) {
        sActiveRoute = @"unadapted";
        sLastError = @"disabled";
        sFailReason = @"已关闭（R47 已删除 DDA 假白框与误判的 WireframeQueue hook；不绘制任何轮廓）";
        return;
    }

    sInstallTries++;
    sInstallFail++;
    sActiveRoute = @"unadapted_real_selection_not_hooked";
    sLastError = @"real_selection_not_hooked";
    if (!sMainImageFound) {
        sFailReason = @"主程序 minecraftpe 镜像未定位（无法解析 slide / 静态地址）；R47 不绘制任何轮廓";
        return;
    }
    // R47：真实选中渲染链已定位但尚未安装 hook；不开覆盖层、不画占位白框。
    // 下一步接入点见文件末尾“R47 逆向证据与接入路径”。
    sFailReason = @"真实选中方块轮廓未接通：已移除 DDA 假白框与误判的 WireframeQueue hook；"
                  @"待接入 MFC::SelectionOverlayObject（或 _pick HitResult + BlockSelectionBoxComponent）后生效，"
                  @"当前不绘制任何轮廓";
}

// 槽函数入口 + 前段机器码 read-only dump（idx2/3/4；仅诊断，不安装、不调用、不写目标内存）。
static NSDictionary *OutlineSlotDumpLocked(void) {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    uint64_t slide = (uint64_t)sSlide;
    for (int i = 0; i < kWqSlotCount; i++) {
        NSString *pfx = [NSString stringWithFormat:@"outline_slot%d_", i + 2];
        uint64_t staticVA = kWqSlotStaticVA[i];
        uint64_t rtFn = staticVA + slide;
        d[[pfx stringByAppendingString:@"static_va"]] = [NSString stringWithFormat:@"0x%llX", staticVA];
        d[[pfx stringByAppendingString:@"runtime_va"]] = [NSString stringWithFormat:@"0x%llX", rtFn];
        unsigned char code[kWqSlotCodeBytes];
        if (sMainImageFound && sSlide >= 0 && OutlineSafeReadText(rtFn, sSlide, code, sizeof(code))) {
            d[[pfx stringByAppendingString:@"code"]] = OutlineHexDump(code, sizeof(code));
        } else {
            d[[pfx stringByAppendingString:@"code"]] = @"<unreadable>";
        }
    }
    return d;
}

// 旧抓帧键保留兼容：R47 无 thunk，恒为 0/全零。
static NSDictionary *OutlineCaptureDictLocked(void) {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    d[@"outline_diag_armed"] = @(0);
    d[@"outline_diag_captured"] = @(0);
    d[@"outline_diag_seq"] = @(0);
    for (int i = 0; i < 8; i++) {
        d[[NSString stringWithFormat:@"outline_diag_x%d", i]] = @"0x0000000000000000";
        d[[NSString stringWithFormat:@"outline_diag_v%d", i]] = @"0x0000000000000000";
    }
    return d;
}

#pragma mark - 公开 API

NSDictionary *CalenorSelectionOutlineSnapshot(void) {
    CalenorSelectionOutlineInstall();
    @synchronized(sLock) {
        NSMutableDictionary *snap = [NSMutableDictionary dictionaryWithDictionary:@{
            // 旧键保留兼容（UI / 自检按此读写）；准确反映 R47 未适配状态
            @"outline_mode": @"not_installed",
            @"outline_active_route": sActiveRoute ?: @"unadapted",
            @"outline_program_clone_ready": @(NO),
            @"outline_shader_signature": sDescriptor ?: @"none",
            @"outline_draw_intercepts": @(0),
            @"outline_color_applied": @(NO),
            @"outline_width_px": @(sWidthPx),
            @"outline_style": @"selection_box",
            @"outline_color_hex": sCfgHex ?: @"E8FBF9",
            @"outline_color_index": @(sCfgColorIndex),
            @"outline_border_percent": @((double)sCfgBorder),
            @"outline_route": @"disabled",
            @"outline_overlay_active": @(0),
            @"outline_camera_status": @"not_sampled",
            @"outline_target_block": @"none",
            @"outline_dda_steps": @(0),
            @"outline_reach": @(sCfgReach),
            // 全链路自诊断旧键：R47 不采样相机/不绘制，恒 0
            @"outline_diag_link_alive": @(0),
            @"outline_diag_attach_ok": @(0),
            @"outline_diag_cam_valid": @(0),
            @"outline_diag_frame": @(0),
            @"outline_diag_draws": @(0),
            @"outline_diag_dda": @(0),
            @"outline_diag_solid": @(0),
            @"outline_diag_corner_x": @"0..0",
            @"outline_diag_corner_y": @"0..0",
            @"outline_diag_capture_cfg": @(sDiagCaptureCfg ? 1 : 0),
            @"outline_diag_overlay_cfg": @(sDiagOverlayCfg ? 1 : 0),
            @"outline_debug_world_pos": sCfgDebugPos ?: @"",
            @"outline_last_error": sLastError ?: @"none",
            @"outline_texture_hooks_installed": @(sTextureHooksInstalled),
            @"outline_emergency_restore_count": @(sEmergencyRestoreCount),
            @"outline_fail_reason": sFailReason ?: @"未上报",
            @"outline_backend": sBackend ?: @"not_sampled",
            @"outline_hooks_resolved": @(0),
            @"outline_hooks_total": @(0),
            @"outline_file_hooks_resolved": @(0),
            @"outline_file_hooks_total": @(0),
            @"outline_sources_captured": @(0),
            @"outline_programs_seen": @(0),
            @"outline_candidates_matched": @(0),
            @"outline_last_descriptor": @"none",
            // 旧 WireframeQueue 取证键保留只读兼容；R47 明确标注未 hook、且为结构线框队列
            @"outline_vtable_static_va": [NSString stringWithFormat:@"0x%llX", kWqVtableVA],
            @"outline_slot_index": @2,
            @"outline_orig_fn_static_va": [NSString stringWithFormat:@"0x%llX", kWqSlotStaticVA[0]],
            @"outline_thunk_hits": @(0),
            @"outline_class_guard_trips": @(0),
            @"outline_main_image_found": @(sMainImageFound),
            @"outline_install_tries": @(sInstallTries),
            @"outline_install_fail": @(sInstallFail),
            @"outline_slide": @(sSlide),
            @"outline_installed": @(sInstalled),
            // R47 新增：真实选中链定位结论 + 假框移除确认（供自检/下一轮接入核对）
            @"outline_revision": @"R47",
            @"outline_dda_removed": @(1),
            @"outline_real_selection_ready": @(0),
            @"outline_wireframequeue_is_structure": @(1),
            @"outline_wireframequeue_hooked": @(0),
            @"outline_wireframequeue_typeinfo_va": [NSString stringWithFormat:@"0x%llX", kWqTypeInfoVA],
            @"outline_wireframequeue_base_typeinfo_va": [NSString stringWithFormat:@"0x%llX", kWqBaseTypeInfoVA],
            @"outline_selection_renderer": @"MFC::SelectionOverlayObject via dragon::framerenderer::drawutils::extractAndDrawWithExclusion<Transparent/Opaque, MFC::SelectionOverlayObject>",
            @"outline_selection_passes": @"BlockSelectionOverlay / BlockSelectionOverlayBlockEntity",
            @"outline_selection_materials": @"selection_overlay, selection_overlay_opaque, selection_overlay_double_sided, selection_overlay_opaque_for_skeleton, selection_box",
            @"outline_pick_path": @"InGamePlayScreen::_pick(float) 0x1010B5418 -> lambda vtable 0x10EACA2C0+0x30 (0x1010C1CCC) -> picker 0x1010B645C",
            @"outline_next_step": @"locate MFC::SelectionOverlayObject build/draw to capture real AABB and override color/width; fallback: hook _pick lambda (0x10EACA2F0) HitResult + BlockSelectionBoxComponent",
        }];
        [snap addEntriesFromDictionary:OutlineSlotDumpLocked()];
        [snap addEntriesFromDictionary:OutlineCaptureDictLocked()];
        return snap;
    }
}

void CalenorSelectionOutlineEmergencyRestore(void) {
    CalenorSelectionOutlineInstall();
    @synchronized(sLock) {
        sActiveRoute = @"unadapted";
        sDescriptor = @"none";
        sLastError = @"emergency_restore";
        sFailReason = @"已紧急恢复：R47 无 vtable 槽位/覆盖层可还原（本版本不绘制任何轮廓）";
        ++sEmergencyRestoreCount;
    }
}

void CalenorSelectionOutlineNotifyConfigChanged(void) {
    CalenorSelectionOutlineInstall();
    @synchronized(sLock) {
        OutlineRefreshConfigLocked();
    }
}

#pragma mark - 安装 / 卸载

void CalenorSelectionOutlineInstall(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sLock = [[NSRecursiveLock alloc] init];
        @synchronized(sLock) {
            // 冷启动读取已保存配置并定位主程序 slide（只读）；R47 不安装 hook、不创建覆盖层。
            OutlineRefreshConfigLocked();
        }
        sInstalled = YES;
    });
}

void CalenorSelectionOutlineUninstall(void) {
    @synchronized(sLock) {
        sActiveRoute = @"unadapted";
        sDescriptor = @"none";
        sLastError = @"uninstalled";
        sFailReason = @"已卸载：R47 无 hook/覆盖层可卸载（本版本不绘制任何轮廓）";
        sInstalled = NO;
    }
}

#pragma mark - R47 逆向证据与接入路径（离线复核记录）
//
// 复核对象：上传主程序 minecraftpe（arm64 Mach-O，__TEXT VM 0x100000000 size 0xEA04000，
// __DATA_CONST VM 0x10EA04000；LC_DYLD_CHAINED_FIXUPS 位于 __LINKEDIT 起始，BIND9 =
// __ZTVN10__cxxabiv120__si_class_type_infoE，BIND10 = __ZTVN10__cxxabiv117__class_type_infoE）。
//
// A. WireframeQueue（0x10EB8B3C0）为何不是选中轮廓：
//    - typeinfo 0x10EB8B3E8 = {si_class_type_info, "14WireframeQueue", base 0x10EB8B400}；
//      0x10EB8B400 = {class_type_info, "24IStructureWireframeQueue"} -> 结构方块线框接口。
//    - vtable 槽：idx0 0x101B69914 / idx1 0x101B69968（析构）；
//      idx2 0x101B3C6BC（读 X2/X3 两个 Vec3* 作 AABB，读取 0x10D9E2FB0 红 / 0x10D9E2FC0 绿 /
//      0x10D9E2FD0 青 / 0x10DEF1A48 白，经 0x107C0E800 -> 0x10C057F18 打包为颜色，按 ±0.005/±0.02
//      外扩生成 12 边粗线几何；调用 0x101BF4500 查表）；
//      idx3 0x101B3CCDC（清理 this+8 的容器/共享指针）；idx4 0x101B3CD2C（判 this+8 非空）。
//    - 结论：结构/调试线框构建器，不参与方块选中；R32 对其 idx2 的 hook 属误判，已移除。
//
// B. 真实方块选中渲染链：
//    - 帧对象：MFC::SelectionOverlayObject。
//      RTTI 名（__const）：0x10D3C3ADF / 0x10D3C5253 = extractAndDrawWithExclusion<
//      DFC::defaultpasses::Transparent, MFC::SelectionOverlayObject>；0x10D456BD5 / 0x10D458EE5
//      为 Opaque 版。Transparent __func vtable 位于 0x10ECD5138（operator() 槽 +0x30 = 0x10392FC30），
//      Opaque 同类 vtable 位于 0x10ECD51B8 一带。
//    - 渲染 pass：BlockSelectionOverlay (0x10E1C1E3F)、BlockSelectionOverlayBlockEntity
//      (0x10E1C1609)；在帧渲染资源初始化 0x10380E900 中注册（0x10380E964/0x10380EAA8 与
//      0x10380FC74/0x10380FCB4 的 ADRP+ADD 精确命中字符串）。
//    - 材质/着色器：材料初始化 0x1023DAF74..0x1023DB15C 依次注册
//      selection_overlay_block_entity.skinning (0x1A10)、...skinning_color (0x1A40)、
//      selection_overlay (0x1A70)、selection_overlay_opaque (0x1AA0)、
//      selection_overlay_opaque_for_skeleton (0x1AD0)、selection_overlay_double_sided (0x1B00)、
//      selection_box (0x1BC0)；着色器名 shaders/selection_box.vertex (0x10E1C378D)、
//      shaders/uv_selection_overlay.vertex (0x10E1C15D0) 在 0x103919244/0x103919274、
//      0x10380C32C 引用。
//    - 命中/拾取：InGamePlayScreen::_pick(float) @0x1010B5418 创建 lambda（typeinfo 0x10EACA308，
//      名 0x10D0AB3D3 "NSt3__110__function6__funcIZN16InGamePlayScreen5_pickEfE3$_0..."；
//      __func vtable 0x10EACA2C0；operator() 槽 0x10EACA2F0 -> 0x1010C1CCC，尾调 picker
//      0x1010B645C）。_pick 在 0x1010B55F8 调 0x1010D3CB4 生成结果结构：+0x20 与 +0xA8 各为
//      0x88 字节 HitResult；0x1010D3CB4 在 0x1010D3FC4 经 [X20+0x40] vtable +0x30 调 operator()，
//      X4=&结果+0x20、X5=&结果+0xA8。结果回写 LocalPlayer vtable +0xDF0/+0xDF8。
//      HitResultContainer::LocalPlayerContainer：typeinfo 0x10ECEFE28（si，基类
//      IHitResultContainer 0x10ECEFE40），vtable 0x10ECEFE00，push 方法 0x103EDC534
//      （元素 0x110 字节 = 2×0x88）。
//    - 块选中形状：BlockSelectionBoxDescription / BlockSelectionBoxComponent
//      (minecraft:selection_box；origin/size 以 1/16 格为单位，合法范围 -8..8 / 0..16 / -8..8)，
//      相关注册/解析 0x107F41188、0x107F4127C、0x107F7E024、0x107FB46F8；存储 vtable 0x10F045F88。
//
// C. 接续步骤（建议顺序）：
//    1) 在 0x10392FC30（Transparent 版 extractAndDrawWithExclusion 的 operator()）及 Opaque 对应
//       函数内定位 MFC::SelectionOverlayObject 的 draw/矩阵写入点：该处必持有真实选中 AABB
//       （或已变换到世界坐标的 unit-cube 矩阵）。抓到后即可选择：
//         (a) 不改游戏行为，仅把真实 AABB/矩阵复制到插件 BSS，复用已有相机投影画 12 边描边；
//         (b) 在材质 uniform 写入点覆写颜色/线宽，让游戏自己以用户配色绘制。
//    2) 备选：hook 0x10EACA2C0 vtable +0x30（0x10EACA2F0，__DATA_CONST COW，可写）拦截 picker，
//       原函数返回后从保存的 X3/X4 读取真实 block/entity HitResult；再按 hit block pos 通过
//       BlockSelectionBoxComponent / BlockSource 取真实 AABB。注意 HitResult 含 shared_ptr
//       （+0x40 等），跨线程仅可在同步 thunk 内做只读快照，不可延后持有。
//    3) 任何新 hook 必须保留：镜像/槽值/机器码自检、__DATA_CONST COW 写回校验、失败即不生效；
//       严禁恢复 DDA 占位白框。
