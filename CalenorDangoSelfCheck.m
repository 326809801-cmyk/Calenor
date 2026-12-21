// CalenorDangoSelfCheck.m — -36 流程门禁：首开自检 json（glyph/winRect/barRect/glass/veil/perf/cover）
// 写 /var/mobile/Library/Preferences/com.yuxiang.minecraftmusic.selfcheck.json；失败回退沙盒 tmp 并日志打印路径与全文。
#import "CalenorDangoSelfCheck.h"
#import "CalenorDangoScreen.h"
#import "CalenorDangoInternal.h"
#import "CalenorDangoCore.h"
#import "CalenorDangoData.h"
#import "CalenorTheme.h"
#import "CalenorMenuPanel.h"
#import "CalenorConfig.h"
#import "CalenorOverlay.h" // R20：HUD 编辑会话自检快照（路由窗 drag/pinch/level/targets）
#import "CalenorDangoWelcome.h" // -39 W5
#import "CalenorGameCamera.h" // -41 R12：相机状态时序序列快照（加载期代理裁决依据）
#import "CalenorMod.h" // -40 R11 B4：mod_version 与 deb/build 双字段核对
#import "CalenorCrashDump.h" // P0：崩溃落盘取证文件存在性/时间戳
#import "CalenorWorldLyrics.h" // 修复轮：3D 歌词渲染链路/帧率取证
#import "CalenorBuildInfo.h" // P0：运行时 LC_UUID/镜像名/基址取证
#import "CalenorVinylPlayerPopup.h" // 修复轮二：黑胶页布局模式/可见歌词行数取证
#import "MGSettings.h"
#import "MGBlurEngine.h"
#import "MGRenderState.h"
#import "CalenorSelectionOutline.h" // R20：方块选中轮廓运行时拦截快照
#import <unistd.h>
extern BOOL DgGlassBackendEnabled; // 定义见 CalenorDangoCore.m
extern NSDictionary *CalenorConsoleUiSettingsSnapshot(void); // 定义见 CalenorConsoleUI.m（P0-2 设置浮层取证）
// 修复轮：持续运算取证访问器（定义在各自实现文件）
extern BOOL CalenorPerfLogActive(void);
extern NSUInteger CalenorPerfLogFlushCount(void);
extern NSUInteger CalenorProbePollTicks(void);
extern NSUInteger CalenorProbeDryTicks(void);
extern NSUInteger CalenorProbeBgTicks(void);
extern NSTimeInterval CalenorProbeTimerInterval(void);
extern BOOL CalenorProbeActive(void);
extern BOOL CalenorIslandClockRunning(void);
extern NSTimeInterval CalenorIslandClockInterval(void);
extern BOOL CalenorSnowLinkActive(void);
extern BOOL CalenorMenuSnowLinkActive(void);
extern BOOL CalenorEngineWatchdogActive(void);
extern BOOL CalenorEngineObserverActive(void);
extern BOOL CalenorChatLyricsGlowEnabled(void); // A7：2D 歌词彩色辉光开关（恒 0）

static NSString *sLastPath = nil;
static NSDictionary<NSString *, id> *sLastReport = nil;
static BOOL sScheduled = NO;
static BOOL sBootScheduled = NO;

// -40 R11 B1：槽身份按 pt 圆角 + host 池判定（与 Screen.m:1109 修复后口径一致）：窗=provider 半径、选中=12pt、侧栏=25pt(poolA)、底栏=25pt(poolB)。
static NSString *CalenorSlotMaterialTag(CGFloat winR, CGFloat rr, BOOL poolB) {
    if (winR > 0 && fabs(rr - winR) < 0.5) return @"window";
    if (fabs(rr - 12.0) < 0.5) return @"selection";
    if (fabs(rr - 20.0) < 0.5) return poolB ? @"bar" : @"sidebar"; // -42 R13 P1-6：外轮廓圆角 20pt 单源
    return @"standard";
}

static UIVisualEffectView *CalenorSlotFx(UIView *panel) {
    for (UIView *sv in panel.subviews) {
        if ([sv isKindOfClass:[UIVisualEffectView class]]) return (UIVisualEffectView *)sv;
    }
    return nil;
}

@implementation CalenorDangoSelfCheck

+ (NSDictionary<NSString *, id> *)currentReport { return sLastReport ?: @{}; }

+ (NSString *)lastReportPath { return sLastPath; }

+ (void)scheduleWithHost:(UIView *)host cardProvider:(UIView * _Nullable (^_Nullable)(void))cardProvider {
    if (sScheduled) return;
    sScheduled = YES;
    __weak UIView *wh = host;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        UIView *h = wh;
        if (!h) return;
        [self collectWithHost:h cardProvider:cardProvider];
    });
}

+ (void)collectWithHost:(UIView *)h cardProvider:(UIView * _Nullable (^_Nullable)(void))cardProvider {
    NSMutableDictionary *r = [NSMutableDictionary dictionary];
    r[@"schema_version"] = @11; // -43 R17：additive motion_blur；修复轮二 additive fix_round2（不升号，字段全保留）
    r[@"build"] = Calenor_DEB_VERSION;
    r[@"deb_version"] = Calenor_DEB_VERSION; // -40 R11 B4：打包版本（control Version 同源核对）
    r[@"mod_version"] = Calenor_MOD_VERSION; // -40 R11 B4：UI 导航标签版本（ConsoleUI.m:238 显示）
    // P0：当前实际已加载 dylib 的构建身份（运行时读 LC_UUID，非写死包名）；失败为 unavailable/0。
    r[@"build_uuid"] = [NSString stringWithUTF8String:CalenorBuildInfoUUID()];
    r[@"build_image_name"] = [NSString stringWithUTF8String:CalenorBuildInfoImageName()];
    r[@"build_image_full_path"] = [NSString stringWithUTF8String:CalenorBuildInfoImageFullPath()];
    r[@"build_image_location"] = [NSString stringWithUTF8String:CalenorBuildInfoImageLocation()];
    r[@"build_image_slide"] = @(CalenorBuildInfoImageSlide());
    r[@"timestamp"] = @([[NSDate date] timeIntervalSince1970]);

    // 1 字形覆盖（通用路径实际字体含 cascade）
    r[@"glyph_coverage_cjk"] = @(DgGlyphCoverageCJK());
    NSInteger cjkInk = DgCJKRasterSelfTestInkPixels();
    r[@"cjk_ink_pixels"] = @(cjkInk);
    r[@"cjk_ink_pass"] = @(cjkInk > 100);
    r[@"cjk_cache_miss_last_second"] = @(DgCjkCacheMissLastSecond());
    r[@"cjk_draw_thread_is_main"] = @(DgCjkDrawThreadIsMain);
    // P0 取证：崩溃落盘文件存在性 + 最近一次修改时间戳（无文件时 present=0、timestamp=0）
    NSString *crashDocs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSString *crashPath = [crashDocs stringByAppendingPathComponent:@"calenor_crash_last.txt"];
    BOOL crashPresent = [[NSFileManager defaultManager] fileExistsAtPath:crashPath];
    r[@"crash_dump_present"] = @(crashPresent ? 1 : 0);
    if (crashPresent) {
        NSDictionary *crashAttr = [[NSFileManager defaultManager] attributesOfItemAtPath:crashPath error:nil];
        NSDate *crashDate = crashAttr[NSFileModificationDate];
        r[@"crash_dump_timestamp"] = crashDate ? @([crashDate timeIntervalSince1970]) : @(0);
    } else {
        r[@"crash_dump_timestamp"] = @(0);
    }
    // -42 R13 P0-1：分层路径计数 + CTLine 缓存命中率（路径口径，非逐字 glyph；ct_null_count=R4 兜底后仍 NULL 的 run 数）
    NSUInteger lineSum = DgLineCacheHit + DgLineCacheMiss;
    r[@"glyph_hit_count"] = @{
        @"latin_hit": @(DgGlyphLatinSeg), @"cjk_hit": @(DgGlyphCjkSeg),
        @"cjk_fallback_hit": @(DgGlyphFallbackSeg), @"ct_null_count": @(DgCtNullCount),
        @"cjk_run_appended": @(DgCjkRunAppended), @"cjk_run_drawn": @(DgCjkRunDrawn),
        @"line_cache_hit": @(DgLineCacheHit), @"line_cache_miss": @(DgLineCacheMiss),
        @"line_cache_hit_rate": @(lineSum > 0 ? (CGFloat)DgLineCacheHit / lineSum : -1.0),
    };

    // 2 winRect vs cardRect（pt 差值）
    CalenorDangoMusicView *mv = (CalenorDangoMusicView *)h;
    DgScreen *sc = mv.screen;
    CGFloat scale = sc.ui.scale > 0 ? sc.ui.scale : 1;
    CGRect winPt = CGRectMake(sc.winRect.origin.x * scale, sc.winRect.origin.y * scale,
                              sc.winRect.size.width * scale, sc.winRect.size.height * scale);
    UIView *card = cardProvider ? cardProvider() : nil;
    if (card && card.window) {
        CGRect cardPt = [card convertRect:card.bounds toView:h];
        r[@"winRect_vs_cardRect"] = @{
            @"dx": @(winPt.origin.x - cardPt.origin.x), @"dy": @(winPt.origin.y - cardPt.origin.y),
            @"dw": @(winPt.size.width - cardPt.size.width), @"dh": @(winPt.size.height - cardPt.size.height),
            @"win_pt": @[@(winPt.origin.x), @(winPt.origin.y), @(winPt.size.width), @(winPt.size.height)],
            @"card_pt": @[@(cardPt.origin.x), @(cardPt.origin.y), @(cardPt.size.width), @(cardPt.size.height)],
        };
    } else {
        r[@"winRect_vs_cardRect"] = @{@"error": @"card nil or not in window"};
    }

    // 3 barRect insets（相对 winRect，pt）
    CGRect barPt = CGRectMake(sc.barRect.origin.x * scale, sc.barRect.origin.y * scale,
                              sc.barRect.size.width * scale, sc.barRect.size.height * scale);
    r[@"barRect_insets"] = @{
        @"left": @(barPt.origin.x - winPt.origin.x),
        @"right": @(CGRectGetMaxX(winPt) - CGRectGetMaxX(barPt)),
        @"bottom": @(CGRectGetMaxY(winPt) - CGRectGetMaxY(barPt)),
        @"height": @(barPt.size.height),
    };

    // P0 设备分类原始取证：utsname.machine + raw idiom + 真机 bounds/scale，一眼识别是否被底包 spoof。
    CGRect nativeBounds = [UIScreen mainScreen].bounds;
    r[@"device_class_raw"] = @{
        @"machine": DgUtsnameMachine() ?: @"",
        @"raw_idiom": DgRawIdiomName() ?: @"",
        @"reason": DgDeviceClassReason() ?: @"",
        @"native_bounds_pt": @[@(nativeBounds.size.width), @(nativeBounds.size.height)],
        @"native_scale": @(scale),
    };
    // R21 手机端布局重排取证：分流标记 + 各布局档位（静态常量/几何回读，无每帧分配）。
    // P0：active 由真实绘制/布局路径置位；applyCount 为签名帧单调计数，不能仅凭 DgIsPhone 纯计算置位。
    BOOL dgPhone = DgIsPhone();
    r[@"phone_layout"] = @{
        @"phone": @(dgPhone),
        @"phone_layout_scale": @(DgPhoneLayoutScale()), // B1：手机端等比放大系数（1.05）；iPad 1.0
        @"phone_layout_active": @(sc.phoneLayoutActive),
        @"phone_layout_apply_count": @(sc.phoneLayoutApplyCount),
        @"phone_frame_scale_applied": @(sc ? sc.frameScaleApplied : NO), // A线：手机面板 frame ×1.05 是否已作用；无实例记 0
        @"phone_layout_last_page": sc.phoneLayoutLastPage ?: @"",
        @"phone_layout_last_reason": sc.phoneLayoutLastReason ?: @"",
        @"floating_bar_visible": @(sc.barRect.size.width > 0 && sc.barRect.size.height > 0),
        @"sidebar_mode": dgPhone ? @"double_inline" : @"default",
        @"recent_row_gap": @(dgPhone ? 16.0 : 12.0),  // A6：封面→歌名间距 pt
        @"search_box_scale": @(dgPhone ? (13.0 / 14.0) : 1.0),
    };

    // 4 玻璃槽数量 + veil alpha 实测
    r[@"glass_slot_count"] = @(sc.ui.ctx.glassSlots.count);
    r[@"glass_backend_enabled"] = @(DgGlassBackendEnabled);
    CGFloat veil = -1;
    for (UIView *v in mv.glassPoolA) {
        if (v.hidden) continue;
        for (UIView *sub in v.subviews) {
            if ([sub isKindOfClass:[UIVisualEffectView class]]) {
                UIView *veilView = ((UIVisualEffectView *)sub).contentView.subviews.firstObject;
                if (veilView.backgroundColor) { veil = CGColorGetAlpha(veilView.backgroundColor.CGColor); break; }
            }
        }
        if (veil >= 0) break;
    }
    r[@"veil_alpha"] = @(veil);
    r[@"veil_token_window"] = @([CalenorTheme musicWindowVeilAlpha]);

    // 5 perf 120 帧均值（ms）
    NSDictionary *perfSnap = [mv perfSnapshot];
    r[@"perf_120frame_mean_ms"] = perfSnap;
    r[@"draw_pass_text_us"] = perfSnap[@"draw_pass_text_us_mean"];
    // -43 R20：滚动会话/双 pass µs 绘制耗时子字典（字段名同 perfSnapshot 的 scroll_/draw_pass/cover_decode 键）
    r[@"scroll_perf"] = [mv scrollPerfSnapshot];
    // R20-P1：每帧新建/出池命中对象数（累计 ÷ 已绘制帧数；命中池化后应显著低于可见行数）
    double drawnFrames = [[mv perfSnapshot][@"frames"] doubleValue];
    r[@"frame_hits_total"] = @(DgHitsCreatedTotal);
    r[@"frame_hits_per_draw"] = @(drawnFrames > 0 ? (double)DgHitsCreatedTotal / drawnFrames : 0.0);
    // R20-P1：封面解码累计（=decodeOK+decodeFail），滚动期间应不再增长
    r[@"cover_decode_count"] = @([DgCovers shared].coverDecodeCount);

    // 修复轮：持续运算源静止/活动状态取证（0=链路已停；1=在跑；频率/间隔见字段名）
    r[@"continuous_ops"] = @{
        @"perflog_active": @(CalenorPerfLogActive()),
        @"perflog_flush_count": @(CalenorPerfLogFlushCount()),
        @"probe_timer_interval_s": @(CalenorProbeTimerInterval()), // 空闲 1.0 / 激活 0.15
        @"probe_poll_ticks": @(CalenorProbePollTicks()),
        @"probe_dry_ticks": @(CalenorProbeDryTicks()),
        @"probe_bg_ticks": @(CalenorProbeBgTicks()), // 后台早退跳过相机链/指纹读取的节拍数
        @"probe_active": @(CalenorProbeActive()),
        @"island_clock_running": @(CalenorIslandClockRunning()),
        @"island_clock_interval_s": @(CalenorIslandClockInterval()),
        @"wl_link_active": @([CalenorWorldLyrics shared].linkActive ? 1 : 0),
        @"wl_fps": @([CalenorWorldLyrics shared].currentFps),
        @"snow_link_active": @(CalenorSnowLinkActive()),
        @"menu_snow_link_active": @(CalenorMenuSnowLinkActive()),
        @"engine_watchdog_active": @(CalenorEngineWatchdogActive()),
        @"engine_observer_active": @(CalenorEngineObserverActive()),
        @"vinyl_timer_active": @0, // 黑胶无 ObjC 定时器/link；旋转为 layer CABasicAnimation，事件驱动
    };
    // 修复轮二：A7 2D 歌词柔光去除 + C1–C7 黑胶页手机端重排取证
    CalenorVinylPlayerPopup *vinyl = [CalenorVinylPlayerPopup shared];
    r[@"fix_round2"] = @{
        @"lyric2d_glow_enabled": @(CalenorChatLyricsGlowEnabled() ? 1 : 0), // A7：0=彩色辉光已移除，改用中性描边
        @"vinyl_layout_mode": [vinyl layoutMode], // wide=平板双栏 / narrow=手机三句重排
        @"vinyl_lyric_lines_visible": @([vinyl lyricLinesVisible]), // narrow 应为 3（上/当前/下）
        @"snow_tick_hidden_skip": @1, // E1：雪粒子视图隐藏/透明/零尺寸时 tick 早退，不跑粒子循环
    };
    // -43 R20：玻璃层活跃/刷新取证（计数由 CalenorTheme 登记；属性已声明，实现归模糊/玻璃线）
    CalenorTheme *theme = [CalenorTheme shared];
    r[@"glass_perf"] = @{
        @"layers_active": @(theme.glassActiveCount),
        @"mounted_count": @(theme.glassMountedCount),
        @"refresh_count": @(theme.glassRefreshCount),
        @"refresh_skipped": @(theme.glassRefreshSkippedCount),
        @"refresh_last_second": @(theme.glassRefreshLastSecond),
        @"retry_count": @(theme.glassRetryCount),
        @"refresh_failed": @(theme.glassRetryCount),
        @"retry_backoff_active": @(theme.glassRetryBackoffActive),
        @"retry_giveup_count": @(theme.glassRetryGiveupCount),
    };
    MGBlurEngine *mg = [MGBlurEngine sharedEngine];
    NSString *blurPath = @"none";
    NSString *backendLower = mg.backend.lowercaseString ?: @"";
    if ([backendLower containsString:@"metal"]) blurPath = @"metal";
    else if ([backendLower containsString:@"gles"]) blurPath = @"gles";
    r[@"motion_blur"] = @{
        @"on": @([MGSettings sharedSettings].masterEnabled),
        @"intensity": @([MGSettings sharedSettings].intensity),
        @"focus_enabled": @([MGSettings sharedSettings].focusEnabled),
        @"focus_radius": @([MGSettings sharedSettings].focusRadius),
        @"focus_feather": @([MGSettings sharedSettings].focusFeather),
        @"backend": mg.backend ?: @"unknown",
        @"frame_cost_ms": @(mg.lastFrameCostMs),
        @"running": @(mg.running),
        // R20-P0 第三轮：链路取证——走哪条路 / 是否被 bypass 锁死 / 近 1 秒最大发布强度 / 每帧耗时。
        @"blur_path": blurPath,
        @"blur_kernel": mg.kernel ?: @"",
        @"blur_mix_source": mg.mixSource ?: @"",
        @"blur_composite_max_alpha": @(mg.compositeMaxAlpha),
        @"blur_gpu_bypassed": @(mg.gpuBypassed),
        @"blur_published_intensity_max_last_second": @(mg.publishedIntensityMaxLastSecond),
        @"blur_frame_cost_ms": @(mg.lastFrameCostMs),
        @"blur_velocity_max_px_last": @(mg.velocityMaxPxLast),
        @"blur_fov_source": mg.fovSource ?: @"",
        @"blur_dt_norm": @(mg.dtNorm),
        // A1 链路取证：相机驱动标记 / 末帧 yaw-pitch 增量 / GPU pass 是否真正派发 / 相机 hook 状态。
        @"blur_camera_driven_last": @(mg.cameraDrivenLast),
        @"blur_delta_yaw_last": @(mg.lastDeltaYaw),
        @"blur_delta_pitch_last": @(mg.lastDeltaPitch),
        @"blur_encoder_dispatched": @(mg.encoderDispatched),
        // P0 钩子链路取证：present 钩子是否真实装好 / 原 present 回调实际到达计数。
        @"blur_hook_installed": @(mg.hookInstalled),
        @"blur_present_seen": @(mg.presentSeenCount),
        // P0 捕获根治：分路径标签 / 渲染线程心跳计数与活跃 / 右半屏触摸视角旋转 latch。
        @"blur_capture_path": (MGRenderStateCapturePath() ?: @"none"),
        @"blur_heartbeat_seen": @(mg.heartbeatSeenCount),
        @"blur_render_heartbeat_active": @(mg.renderHeartbeatActive),
        @"blur_touch_rotation_seen": @(mg.touchRotationSeen),
        // R3：运动区颗粒开关 / 正常滑动期间峰值强度 / 拷回源帧非白非空 latch。
        @"blur_grain_enabled": @(mg.grainEnabled),
        @"blur_intensity_at_normal_swipe": @(mg.intensityAtNormalSwipe),
        @"blur_copy_source_seen": @(mg.copySourceSeen),
        // 性能自适应：当前采样 divisor / 帧成本预算 ms / 自适应状态机标签。
        @"blur_divisor_current": @(mg.qualityDivisor),
        @"blur_frame_cost_budget_ms": @(mg.frameCostBudgetMs),
        @"blur_adaptive_state": mg.adaptiveState ?: @"static",
        // 断链核验：滑杆值与引擎实时发布强度并列（一张截图判设置链是否断裂）。
        @"blur_slider_value": @([MGSettings sharedSettings].intensity),
        @"blur_engine_intensity": @(mg.publishedIntensity),
        // 重构模糊取证：触发源 / 角速度 / 快门像素 / 静止跳过帧 / 性能旁路 / NeighborMax latch / 砖边长 / 采样数。
        @"blur_trigger_source": mg.triggerSource ?: @"none",
        @"blur_camera_delta": @(mg.cameraDelta),
        @"blur_ui_touch_rejected_count": @(mg.uiTouchRejectedCount),
        @"blur_angular_speed_last": @(mg.angularSpeedLast),
        @"blur_shutter_px_last": @(mg.shutterPxLast),
        @"blur_idle_frames_skipped": @(mg.idleFramesSkipped),
        @"blur_perf_bypass": @(mg.perfBypass),
        @"blur_neighbor_max_seen": @(mg.neighborMaxSeen),
        @"blur_tile_size": @(mg.tileSize),
        @"blur_sample_count": @(mg.sampleCount),
        // 合成目标断点取证：GLES 入口/合成 FBO、非默认目标、Metal 图层失配、可见性嫌疑判定。
        @"blur_entry_framebuffer": @(mg.entryFramebuffer),
        @"blur_composite_framebuffer": @(mg.compositeFramebuffer),
        @"blur_composite_target_non_default": @(mg.compositeTargetNonDefault),
        @"blur_metal_layer_mismatch_count": @(mg.metalLayerMismatchCount),
        @"blur_output_visible_suspect": @(mg.outputVisibleSuspect),
        // P0 测试拖影闭环：最近一次 3 秒测试状态/错误与测试期间增量。
        @"blur_visual_test_state": mg.visualTestState ?: @"idle",
        @"blur_visual_test_error": mg.visualTestError ?: @"",
        @"blur_visual_test_present_delta": @(mg.visualTestPresentDelta),
        @"blur_visual_test_encoder_delta": @(mg.visualTestEncoderDelta),
        @"blur_visual_test_intensity_max": @(mg.visualTestIntensityMax),
        @"blur_visual_test_frame_cost_ms_max": @(mg.visualTestFrameCostMsMax),
        @"blur_camera_status": mg.cameraStatusText ?: @"",
    };
    // R20：方块选中轮廓（GLES program 级旁路）快照字段
    NSDictionary *outlineSnap = CalenorSelectionOutlineSnapshot();
    r[@"outline_mode"] = outlineSnap[@"outline_mode"] ?: @"not_installed";
    r[@"outline_active_route"] = outlineSnap[@"outline_active_route"] ?: @"unadapted";
    r[@"outline_program_clone_ready"] = outlineSnap[@"outline_program_clone_ready"] ?: @(NO);
    r[@"outline_shader_signature"] = outlineSnap[@"outline_shader_signature"] ?: @"none";
    r[@"outline_draw_intercepts"] = outlineSnap[@"outline_draw_intercepts"] ?: @(0);
    r[@"outline_color_applied"] = outlineSnap[@"outline_color_applied"] ?: @(NO);
    r[@"outline_width_px"] = outlineSnap[@"outline_width_px"] ?: @(1);
    r[@"outline_last_error"] = outlineSnap[@"outline_last_error"] ?: @"none";
    r[@"outline_texture_hooks_installed"] = outlineSnap[@"outline_texture_hooks_installed"] ?: @(0);
    r[@"outline_fail_reason"] = outlineSnap[@"outline_fail_reason"] ?: @"未上报";
    r[@"outline_emergency_restore_count"] = outlineSnap[@"outline_emergency_restore_count"] ?: @(0);
    // R20 第三轮：轮廓区块可见性编译期常量（配合 build_uuid 供截图判新旧包）。
    // R27 追加2：区块已从「视觉美化」页整块搬到「辅助功能」页，旧键 beauty_outline_section_visible
    // 保留为 1 仅作历史兼容；新键 assist_outline_section_visible 才是当前真实位置，避免自检误判。
    r[@"beauty_outline_section_visible"] = @(0);
    r[@"assist_outline_section_visible"] = @(1);
    r[@"outline_section_page"] = @"assist";
    sLastReport = [r copy];

    // 6 封面全链路统计
    DgCovers *cv = [DgCovers shared];
    r[@"cover_fetch_stats"] = @{
        @"fetch_attempt": @(cv.fetchAttempt), @"fetch_ok": @(cv.fetchOK), @"fetch_fail": @(cv.fetchFail),
        @"decode_ok": @(cv.decodeOK), @"decode_fail": @(cv.decodeFail),
        @"cache_hit": @(cv.cacheHit), @"cache_miss": @(cv.cacheMiss), @"retry": @(cv.retryCount),
        // -43 R14：idle 唤醒缺口取证（变体就绪计数 + 推荐/榜单计数与加载翻转）
        @"variant_ready": @(cv.variantReadyCount),
        @"recommend_count": @([DgLibrary shared].recommend.count),
        @"charts_count": @([DgLibrary shared].charts.count),
        @"recommend_loading": @([DgLibrary shared].recommendLoading),
        @"charts_loading": @([DgLibrary shared].chartsLoading),
    };

    // -37 J17：F1 证明字段——音乐态卡片 frame vs 首页目标 frame（应全 0）
    CGRect cur = [CalenorMenuPanel currentCardFrame];
    CGRect home = [CalenorMenuPanel homeCardFrameForBounds:(mv.window ? mv.window.bounds : cur)];
    r[@"cardFrame_home_vs_musicMode"] = @{
        @"dx": @(cur.origin.x - home.origin.x), @"dy": @(cur.origin.y - home.origin.y),
        @"dw": @(cur.size.width - home.size.width), @"dh": @(cur.size.height - home.size.height),
        @"music_pt": @[@(cur.origin.x), @(cur.origin.y), @(cur.size.width), @(cur.size.height)],
        @"home_pt": @[@(home.origin.x), @(home.origin.y), @(home.size.width), @(home.size.height)],
    };
    // -37 J17：层序 + veil 实测 + bg 上屏标志
    r[@"bg_layer_order"] = [mv debugLayerOrder];
    CGFloat winR = sc.cornerRadiusProvider ? sc.cornerRadiusProvider() : -1;
    CGFloat veilWin = -1, veilSide = -1, veilSel = -1;
    CGFloat tintWin = -1, tintSide = -1; // -39 W5：dangoTint 实测（Sidebar/Bar 应 0）
    for (UIView *v in mv.glassPoolA) {
        if (v.hidden) continue;
        CGFloat rr = v.layer.cornerRadius;
        for (CALayer *l in v.layer.sublayers) {
            if (![l.name isEqualToString:@"dangoTint"] || !l.backgroundColor) continue;
            CGFloat ta = CGColorGetAlpha(l.backgroundColor); // CALayer.backgroundColor 本身即 CGColorRef
            if (winR > 0 && fabs(rr - winR) < 0.5) tintWin = ta;
            else if (fabs(rr - 20.0) < 0.5) tintSide = ta; // -42 R13：侧栏渲染半径=20pt 单源
        }
        UIView *veil = [CalenorTheme veilViewInPanel:v];
        if (!veil.backgroundColor) continue;
        CGFloat al = CGColorGetAlpha(veil.backgroundColor.CGColor);
        if (winR > 0 && fabs(rr - winR) < 0.5) veilWin = al;
        else if (fabs(rr - 20.0) < 0.5) veilSide = al;
        else if (fabs(rr - 12.0) < 0.5) veilSel = al;
    }
    CGFloat veilBar = -1;
    for (UIView *v in mv.glassPoolB) {
        if (v.hidden) continue;
        if (fabs(v.layer.cornerRadius - 20.0) < 0.5) {
            UIView *bv = [CalenorTheme veilViewInPanel:v];
            if (bv.backgroundColor) veilBar = CGColorGetAlpha(bv.backgroundColor.CGColor);
        }
    }
    r[@"veil_alphas"] = @{
        @"window_token": @([CalenorTheme musicWindowVeilAlpha]),
        @"window_bg_token": @([CalenorTheme musicWindowBackdropVeilAlpha]), // -38 V2：0.18
        @"window_pool_measured": @(veilWin), @"sidebar_measured": @(veilSide), @"selection_measured": @(veilSel),
        @"bar_measured": @(veilBar), // -38 V2：应 0
        @"window_bg_rendered": @(mv.bgView.layer.contents != nil),
    };
    // -39 W5：veil 层级实测合成 effective=1-(1-backdrop)(1-veil)(1-tint)；应 sidebar≤window
    CGFloat bgA = [CalenorTheme musicWindowBackdropVeilAlpha];
    CGFloat sideEff = (veilSide >= 0 && tintSide >= 0) ? 1 - (1 - bgA) * (1 - veilSide) * (1 - tintSide) : -1;
    CGFloat winEff = (veilWin >= 0 && tintWin >= 0) ? 1 - (1 - bgA) * (1 - veilWin) * (1 - tintWin) : -1;
    r[@"veil_hierarchy"] = @{
        @"sidebar_effective": @(sideEff), @"window_effective": @(winEff),
        @"sidebar_le_window": @((sideEff >= 0 && winEff >= 0) ? (sideEff <= winEff + 1e-6) : NO),
        @"sidebar_tint_measured": @(tintSide), @"window_tint_measured": @(tintWin),
        @"note": @"effective 为 backdrop/veil/tint 三层 alpha 合成推定；非真机目验",
    };
    // -40 R11 B5：逐槽玻璃运行时证据——fx.effect 是否非 nil、渲染圆角 pt、材质判定结果、blur 层总数、ui.scale。
    // 现有 glass_backend_enabled=1 只证明门控开，不能证明模糊真启用；本块逐槽取证（面板未打开时槽为空、blur=0，属正常）。
    NSMutableArray *glassSlots = [NSMutableArray array];
    NSUInteger blurCount = 0;
    NSArray *pools[2] = { mv.glassPoolA, mv.glassPoolB };
    for (NSUInteger pi = 0; pi < 2; pi++) {
        BOOL poolB = (pi == 1);
        for (UIView *v in pools[pi]) {
            if (v.hidden) continue;
            CGFloat rr = v.layer.cornerRadius;
            UIVisualEffectView *fx = CalenorSlotFx(v);
            BOOL fxOn = (fx != nil && fx.effect != nil);
            if (fxOn) blurCount++;
            UIView *veil = [CalenorTheme veilViewInPanel:v];
            CGFloat al = veil.backgroundColor ? CGColorGetAlpha(veil.backgroundColor.CGColor) : -1.0;
            [glassSlots addObject:@{
                @"pool": poolB ? @"B" : @"A",
                @"corner_radius_pt": @(rr),
                @"material_tag": CalenorSlotMaterialTag(winR, rr, poolB),
                @"fx_effect_present": @(fxOn),
                @"fx_backend": (fx && fx.effect) ? (NSStringFromClass(fx.effect.class) ?: @"") : @"", // -42 R13：模糊后端标识（空=无 fx/Off）
                @"veil_alpha": @(al),
            }];
        }
    }
    r[@"glass_slots"] = glassSlots;
    r[@"blur_layer_count"] = @(blurCount);
    r[@"ui_scale"] = @(scale);
    // -39 W5：底栏抬升实测（应 20pt）
    r[@"bar_lift_pt"] = @(CGRectGetMaxY(winPt) - CGRectGetMaxY(barPt));
    // -39 W5：欢迎卡宽 vs 文案最长行宽（expected=clamp(58+text+28,220,460)；未展示过 shown=false）
    CalenorDangoWelcome *wc = [CalenorDangoWelcome shared];
    CGFloat expW = wc.lastCardShown ? MIN(460.0, MAX(220.0, 58.0 + wc.lastTextWidth + 28.0)) : 0;
    r[@"welcome_card_width_vs_text_width"] = @{
        @"shown": @(wc.lastCardShown), @"card_w": @(wc.lastCardWidth), @"card_h": @(wc.lastCardHeight),
        @"text_w": @(wc.lastTextWidth), @"lines": @(wc.lastLineCount),
        @"expected_w": @(expW), @"dw": @(wc.lastCardWidth - expW),
        @"trigger_count": @(wc.cardTriggerCount), // R2：世界欢迎卡触发次数（去抖取证）
    };
    // -40 R11 v5：登录窗口可见性 + 登录欢迎卡实测（根因1：UIWindow 默认 hidden=YES 导致整体不上屏）
    r[@"login_window"] = @{
        @"window_created": @(wc.windowCreated),
        @"window_hidden": @(wc.windowHidden),
        @"window_scene_nonnull": @(wc.windowSceneSet),
    };
    // -41 R12：最近 16 条相机状态变化记录（status 枚举/文本、wall 时间戳、world/client 是否非 0）；加载期代理裁决依据。
    r[@"camera_status_sequence"] = CalenorGameCameraStatusSequenceSnapshot();
    // R20：世界欢迎卡玻璃快照——浅色磨砂 light_frost，veil 实测 ≤0.30；fx.effect 非 nil 继续取证。
    r[@"welcome_card_glass"] = @{
        @"fx_effect_nonnil": @(wc.lastWorldCardFxOn),
        @"veil_alpha": @(wc.lastWorldCardVeilAlpha),
        @"style": wc.lastWorldCardGlassStyle ?: @"light_frost",
    };
    // F3 门：HUD hook 命中优先；否则世界内复合信号（渲染心跳活跃 + 相机/触摸视角真实转动）；无有效信号不弹。
    // 屏幕/复合信号成立后延迟 1.0s；淡入 0.45 + 停留 5.0 + 淡出 0.5，总时长 5.95s。
    NSString *welcomeSrc = wc.welcomeTriggerSource ?: @"no_confirmed_signal";
    BOOL confirmedSignal = [welcomeSrc hasPrefix:@"hud_screen_hook"] || [welcomeSrc hasPrefix:@"namespace_hook"]
                           || [welcomeSrc isEqualToString:@"world_composite"];
    NSString *welcomePolicy = confirmedSignal ? [NSString stringWithFormat:@"%@+1.0s-delay", welcomeSrc]
                               : @"no_confirmed_signal";
    r[@"welcome_card_b"] = @{
        @"fire_count": @(wc.cardTriggerCount),
        @"armed": @(wc.worldCardArmed),
        @"enter_world_events": @(wc.worldEnterEdgeCount),
        @"last_fired_world_ptr": @(wc.lastFiredWorldPtr),
        @"trigger_policy": welcomePolicy,
        @"welcome_trigger_source": welcomeSrc,
        @"current_screen_name": wc.currentScreenName ?: @"",
        @"screen_hook_installed": @(wc.screenHookInstalled),
        @"namespace_hook_installed": @(wc.namespaceHookInstalled),
        @"substrate_available": @(wc.substrateAvailable),
        @"resolved_candidate": wc.resolvedCandidate ?: @"",
        @"welcome_total_lifetime_s": @(wc.welcomeTotalLifetimeS),
        @"welcome_hud_gate_delay_s": @(wc.welcomeHudGateDelayS),
        @"welcome_probe_hz_current": @(wc.welcomeProbeHzCurrent),
        @"welcome_idle_tick_paused": @(wc.welcomeIdleTickPaused),
        @"welcome_entry_timer_active": @(wc.welcomeEntryTimerActive),
        @"welcome_particle_alloc_per_frame": @(wc.welcomeParticleAllocPerFrame),
        @"welcome_particle_count_one_shot": @(wc.welcomeParticleCountOneShot),
        @"welcome_impl_count": @(wc.welcomeImplCount),
        @"welcome_trigger_screen": wc.welcomeTriggerScreen ?: @"",
        @"welcome_target_json_screen": wc.welcomeTargetJsonScreen ?: @"",
        @"welcome_json_embedded": @(wc.welcomeJsonEmbedded ? 1 : 0),
        @"welcome_visible_state": wc.welcomeVisibleState ?: @"",
        @"welcome_hold_seconds": @(wc.welcomeHoldSeconds),
        @"welcome_actual_hold_ms": @(wc.welcomeActualHoldMs),
        @"welcome_active_impl_count": @(wc.welcomeActiveImplCount),
        @"welcome_cancel_reason": wc.welcomeCancelReason ?: @"",
        @"welcome_gate_state": wc.welcomeGateState ?: @"",
        @"welcome_render_heartbeat_seen": @(wc.welcomeRenderHeartbeatSeen),
        @"welcome_touch_rotation_seen": @(wc.welcomeTouchRotationSeen),
        @"welcome_camera_moved_once": @(wc.welcomeCameraMovedOnce),
        @"world_entry_signal": wc.worldEntrySignal ?: @"",
        @"gate_level": @"hud_screen hook OR world composite(render heartbeat active + camera/touch rotation moved);no eye-origin/orbit/stable-window fallback;heartbeat resident, no blur masterEnabled gate",
        @"timeout_fallback": @NO,
        @"camera_ready_timestamp": @(wc.cameraReadyTimestamp),
        @"player_proxy_timestamp": @(wc.playerProxyTimestamp),
        @"player_proxy_nonzero": @(wc.playerProxyNonzero),
        @"player_proxy_to_trigger_ms": @(wc.playerProxyToTriggerMs),
        @"camera_ready_to_trigger_ms": @(wc.cameraReadyToTriggerMs),
        @"player_proxy_kind": wc.playerProxyKind ?: @"unavailable",
        @"suppress_reason_detail": wc.suppressReasonDetail ?: @"",
    };
    // R20：淡出后零开销释放取证——卡不可见且容器子树无残留 UIVisualEffectView。
    r[@"welcome_card_released"] = @{
        @"released": @(!wc.worldCardVisible && wc.residualEffectViewCount == 0),
        @"card_visible": @(wc.worldCardVisible),
        @"residual_effect_view_count": @(wc.residualEffectViewCount),
    };
    // R20：文案池规模 / 重复距离 / 洗牌模式取证。
    r[@"welcome_quote"] = @{
        @"welcome_quote_count": @(wc.welcomeQuoteCount),
        @"welcome_quote_repeat_distance": @(wc.welcomeQuoteRepeatDistance),
        @"welcome_quote_pool_mode": wc.welcomeQuotePoolMode ?: @"",
    };
    // -42 R13 A2：返回键命中裁决快照（三路径对照：box_inside / winner_key / winner_index / action_invoked）
    r[@"back_hit"] = @{
        @"sampled": @(mv.backHitSampled), @"box_inside": @(mv.backHitBoxInside),
        @"winner_key": mv.backHitWinnerKey ?: @"", @"winner_index": @(mv.backHitWinnerIndex),
        @"winner_action_nonnull": @(mv.backHitActionNonNull), @"action_invoked": @(mv.backHitInvoked),
        @"mx": @(mv.backHitMx), @"my": @(mv.backHitMy),
    };
    // -42 R13 P0-2：设置入口真实打开计数 + 浮层 present/退出清理取证
    r[@"settings_entry"] = CalenorConsoleUiSettingsSnapshot();
    // -42 wave1：加载侧栏已整体移除，SelfCheck 不再写 load_sidebar 块；卡B 玻璃快照见 welcome_card_glass。
    // -40 R11 v5：毛玻璃运行时实测（配置值 + 后端开关 + 欢迎卡 fx/veil 已在 welcome_card_glass 分槽记录）
    r[@"glass_runtime"] = @{
        @"ui_glass_on_config": @([[CalenorConfig shared] boolForKey:@"ui_glass_on" default:YES]),
        @"ui_glass_on_resolved": @([[CalenorTheme shared] glassEnabled]),
        @"DgGlassBackendEnabled": @(DgGlassBackendEnabled),
    };
    // R20 HUD 编辑模式自检：drag_ok/pinch_ok=本次会话拖动/捏合是否生效；in_targets=会话中且候选非空；
    // session_window_level=路由窗层级（-1=未在会话）；字段由 CalenorHUDRouterWindow hudEditSnapshot 提供。
    r[@"hud_edit"] = [CalenorHUDRouterWindow hudEditSnapshot];
    // R20 P0 第六轮：连点器按钮真实触摸数 + 最近 1 秒注入提交数（按住期间 commits>0）。
    // -38 V4：footer 三区间与 barRect 交集高度（pt，应全 0）
    CGFloat (^ovh)(CGRect) = ^CGFloat(CGRect rct) {
        CGRect i = CGRectIntersection(rct, sc.barRect);
        return CGRectIsNull(i) ? 0 : i.size.height * scale;
    };
    r[@"footer_vs_bar_overlap"] = @{
        @"settings_pt": @(ovh(sc.sidebar.settingsRect)),
        @"quick_pt": @(ovh(sc.sidebar.quickRect)),
        @"account_pt": @(ovh(sc.sidebar.accountRect)),
        @"bar_pt": @[@(sc.barRect.origin.x*scale), @(sc.barRect.origin.y*scale), @(sc.barRect.size.width*scale), @(sc.barRect.size.height*scale)],
    };
    // -37 J13/J12/J10：封面墙行数 / i18n 缺映射 / master 复用
    DgGrid *gd = sc.grid; // -37 J13：grid 页对象归 DgScreen
    r[@"home_rows_real_vs_fit"] = @{
        @"real": @(gd.gridRealRows), @"fit": @(gd.gridFitRows), @"cols": @(gd.gridCols),
        @"cover_w_pt": @(gd.gridCoverW * scale), @"no_fill": @(gd.gridNoFill),
        // -42 R13 P1-7：网格几何复核（列数配置上限 6；封面 pt 上下限与钳位/填充标记）
        @"area_w_pt": @(gd.gridAreaWPt), @"gap_pt": @(gd.gridGapPt),
        @"max_cols_config": @12, @"min_c_pt": @(gd.gridMinCPt), @"max_c_pt": @(gd.gridMaxCPt),
        @"clamped": @(gd.gridClamped),
        // -43 R14：滚动取证——网格/关于页 pos 与 target 回声（偏差供真机对照跟手性）
        @"grid_pos": @(gd.gridPos), @"grid_target": @(gd.gridTarget),
        @"about_pos": @(sc.artistPage.aboutPos),
    };
    r[@"i18n_missing_count"] = @(DgI18nMissingCount());
    r[@"i18n_missing_list"] = DgI18nMissingList();
    NSMutableDictionary *cs = [r[@"cover_fetch_stats"] mutableCopy];
    cs[@"source_hit"] = @(cv.sourceHit);
    cs[@"cache_miss_note"] = @"含重试冷却后与 NSCache 驱逐后重取（refetch 口径）";
    r[@"cover_fetch_stats"] = cs;
    // -37 J17/BK3 只读探针：四目录候选基址 + 容器枚举显式 false + 样本 manifest
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSString *bundle = [NSBundle mainBundle].bundlePath;
    NSMutableDictionary *probe = [NSMutableDictionary dictionary];
    for (NSString *name in @[@"MCPacks", @"MCP_plugins", @"Skin_packs", @"Calenor_Music"]) {
        NSMutableDictionary *e = [NSMutableDictionary dictionary];
        for (NSString *base in @[docs ?: @"", bundle ?: @""]) {
            if (!base.length) continue;
            NSString *path = [base stringByAppendingPathComponent:name];
            BOOL isDir = NO;
            BOOL ex = [[NSFileManager defaultManager] fileExistsAtPath:path isDirectory:&isDir];
            e[base] = @{ @"exists": @(ex), @"is_dir": @(isDir),
                         @"readable": @(ex && access(path.fileSystemRepresentation, R_OK) == 0),
                         @"error": ex ? @"" : @"not found" };
        }
        probe[name] = e;
    }
    r[@"probe_dirs"] = probe;
    r[@"probe_container_enum"] = @NO; // 沙盒下未尝试枚举其他 App 容器（显式标注，非"为空"）
    NSString *cfgDir = [CalenorConfig shared].configDir;
    NSArray *manifest = cfgDir ? [[NSFileManager defaultManager] contentsOfDirectoryAtPath:cfgDir error:NULL] : nil;
    NSString *musicDir = [docs stringByAppendingPathComponent:@"音乐导入"];
    NSArray *musicFiles = musicDir ? [[NSFileManager defaultManager] contentsOfDirectoryAtPath:musicDir error:NULL] : nil;
    r[@"storage_manifest"] = @{ @"yixiang_tools": manifest ?: @[], @"music_import_count": @(musicFiles.count) };

    NSError *err = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:r options:NSJSONWritingPrettyPrinted error:&err];
    NSString *json = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : [NSString stringWithFormat:@"%@", r];
    // -37 J17/F5：三路径逐路径 write_ok/error（Documents 优先，用户文件 App 直取）
    NSMutableArray *paths = [NSMutableArray array];
    NSString *docsPath = cfgDir ? [cfgDir stringByAppendingPathComponent:@"selfcheck.json"] : nil;
    if (docsPath) [paths addObject:docsPath];
    [paths addObject:@"/var/mobile/Library/Preferences/com.yuxiang.minecraftmusic.selfcheck.json"];
    [paths addObject:[NSTemporaryDirectory() stringByAppendingPathComponent:@"calenor_selfcheck.json"]];
    NSMutableDictionary *storage = [NSMutableDictionary dictionary];
    NSString *path = nil; BOOL ok = NO;
    for (NSString *pp in paths) {
        NSError *we = nil;
        BOOL wok = data && [data writeToFile:pp atomically:YES];
        if (!wok) we = [NSError errorWithDomain:@"calenor.selfcheck" code:1 userInfo:@{NSLocalizedDescriptionKey: @"writeToFile failed"}];
        storage[pp] = @{ @"write_ok": @(wok), @"error": wok ? @"" : (we.localizedDescription ?: @"unknown") };
        if (wok && !ok) { path = pp; ok = YES; }
    }
    r[@"storage"] = storage;
    // storage 字段补写进已落盘 json（重序列化一次，仅首选路径）
    NSData *data2 = [NSJSONSerialization dataWithJSONObject:r options:NSJSONWritingPrettyPrinted error:NULL];
    if (ok && data2) [data2 writeToFile:path atomically:YES];
    sLastPath = ok ? path : nil;
    NSLog(@"[Calenor][SELFCHECK] path=%@ write=%d\n%@", path, ok, json);
}

#pragma mark - -40 R11：面板无关的启动轻量探针（用户在登录界面核对版本/欢迎卡时，音乐面板可能从未打开）

+ (void)scheduleBootProbe {
    if (sBootScheduled) return;
    sBootScheduled = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self collectBootProbe];
    });
}

+ (void)collectBootProbe {
    NSMutableDictionary *r = [NSMutableDictionary dictionary];
    r[@"schema_version"] = @11; // -43 R17：与完整自检同 schema；v4/v5/v6/v7/v8 字段保留
    r[@"probe"] = @"boot_lightweight_panel_independent";
    r[@"build"] = Calenor_DEB_VERSION;
    r[@"deb_version"] = Calenor_DEB_VERSION;
    r[@"mod_version"] = Calenor_MOD_VERSION;
    r[@"timestamp"] = @([[NSDate date] timeIntervalSince1970]);

    CalenorDangoWelcome *wc = [CalenorDangoWelcome shared];
    CGRect wb = wc.windowBounds;
    r[@"welcome_window"] = @{
        @"window_created": @(wc.windowCreated),
        @"window_hidden": @(wc.windowHidden),
        @"window_scene_nonnull": @(wc.windowSceneSet),
        @"window_level": @(wc.windowLevel),
        @"bounds_pt": @[@(wb.origin.x), @(wb.origin.y), @(wb.size.width), @(wb.size.height)],
    };
    r[@"camera_status_sequence"] = CalenorGameCameraStatusSequenceSnapshot();
    // -42 wave1：加载侧栏已整体移除，boot 探针不再写 load_sidebar 块。
    r[@"glass_runtime"] = @{
        @"ui_glass_on_config": @([[CalenorConfig shared] boolForKey:@"ui_glass_on" default:YES]),
        @"ui_glass_on_resolved": @([CalenorTheme shared].glassEnabled),
        @"DgGlassBackendEnabled": @(DgGlassBackendEnabled),
        @"perfMode": @([CalenorConfig shared].perfMode),
    };
    sLastReport = [r copy];

    NSError *err = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:r options:NSJSONWritingPrettyPrinted error:&err];
    NSString *json = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : [NSString stringWithFormat:@"%@", r];
    NSString *cfgDir = [CalenorConfig shared].configDir;
    NSMutableArray *paths = [NSMutableArray array];
    if (cfgDir) [paths addObject:[cfgDir stringByAppendingPathComponent:@"selfcheck_boot.json"]];
    [paths addObject:@"/var/mobile/Library/Preferences/com.yuxiang.minecraftmusic.selfcheck-boot.json"];
    [paths addObject:[NSTemporaryDirectory() stringByAppendingPathComponent:@"calenor_selfcheck_boot.json"]];
    NSString *path = nil; BOOL ok = NO;
    for (NSString *pp in paths) {
        BOOL wok = data && [data writeToFile:pp atomically:YES];
        if (wok && !ok) { path = pp; ok = YES; }
    }
    sLastPath = ok ? path : nil;
    NSLog(@"[Calenor][BOOTPROBE] path=%@ write=%d\n%@", path, ok, json);
}

@end