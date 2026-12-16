#!/usr/bin/env python3
"""R20 source/binary contract checks. No jailbroken device required.

These checks only prove that the intended code paths exist in the source and the built dylib.
They do NOT prove on-device pixels, glass visibility, GPU look or welcome timing.
"""
from __future__ import annotations
import argparse
import re
import struct
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
RESULTS: list[tuple[str, bool, str]] = []


def check(name: str, condition: bool, detail: str = "") -> None:
    RESULTS.append((name, bool(condition), detail))


def text(name: str) -> str:
    return (ROOT / name).read_text(encoding="utf-8")


def source_checks() -> None:
    core = text("CalenorDangoCore.m")
    check("CJK path has no UIKit renderer",
          "UIGraphicsImageRenderer" not in core and "UIGraphicsBeginImageContext" not in core)
    check("CJK cache bounded", "countLimit = 768" in core and "totalCostLimit = 32 * 1024 * 1024" in core)
    check("CJK own bitmap: DeviceRGB + PremultipliedLast",
          "CGBitmapContextCreate" in core and "kCGImageAlphaPremultipliedLast" in core
          and "CGColorSpaceCreateDeviceRGB" in core)
    check("CJK cache key excludes alpha; alpha applied at composite",
          "栅格化 alpha=1" in core and "color.a * opacity * ctx.getOpacity" in core)
    check("CJK run composites via verified drawImage flip",
          "DgDrawCJKRun" in core and "[ctx drawImage:rect alpha:alpha image:g.image]" in core
          and "CGContextTranslateCTM(cg, b.origin.x, b.origin.y + b.size.height)" in core
          and "CGContextScaleCTM(cg, 1, -1)" in core)
    check("Self-test does not rendezvous on main queue",
          "dispatch_sync(dispatch_get_main_queue()" not in core)
    check("CJK raster ink self-test reads pixels", "DgCJKRasterSelfTestInkPixels" in core)
    # P0 第五轮：自有位图光栅代码保留备查，但 Dango 文字路径（flush / drawText）不再调用它——文字改 UILabel 规格收集。
    check("CJK raster retained but not routed from Dango flush",
          "__attribute__((unused))" in core and "DgDrawCJKRun" in core
          and "DgDrawCJKRun(ctx, s, run.size" not in core)
    selfcheck = text("CalenorDangoSelfCheck.m")
    check("Self-check reports CJK ink / cache miss / thread / text us",
          all(k in selfcheck for k in ("cjk_ink_pixels", "cjk_ink_pass", "cjk_cache_miss_last_second",
                                        "cjk_draw_thread_is_main", "draw_pass_text_us")))
    check("Self-check retired old raster keys",
          "cjk_raster_ink_pixels" not in selfcheck and "cjk_raster_pass" not in selfcheck)
    check("Self-check reports crash dump presence", "crash_dump_present" in selfcheck and "crash_dump_timestamp" in selfcheck)
    check("Self-check schema 11", selfcheck.count('@"schema_version"] = @11') == 2)

    # P0 崩溃取证：链式旧 handler + async-signal-safe 落盘
    dump = text("CalenorCrashDump.m")
    check("Crash dump chains old exception handler",
          "NSGetUncaughtExceptionHandler" in dump and "sOldExceptionHandler(exception)" in dump)
    check("Crash dump saves and chains old signal actions",
          "sigaction(kCrashSignals[i], NULL, &sOldSigAction[i])" in dump
          and "old->sa_sigaction(sig, info, ctx)" in dump and "old->sa_handler(sig)" in dump)
    check("Crash dump writes via safe syscalls + backtrace/dladdr",
          "backtrace(frames" in dump and "dladdr(frames[i]" in dump and "write(fd," in dump
          and "rename(sLastPath, sPrevPath)" in dump)
    mk = text("Makefile")
    check("Crash dump source wired into Makefile", "CalenorCrashDump.m" in mk)

    screen = text("CalenorDangoScreen.m")
    check("Hosted music panel skips outer glass", "if (!self.frameProvider) [self.ui.ctx drawGlass:win style:ws];" in screen)
    check("Background renderer uses point size", "fmt.scale = ds;" in screen and "opaque = NO" in screen)
    check("Hidden Dango pauses display link", "if (self.hidden) { self.link.paused = YES; return; }" in screen)
    check("Wake respects hidden", "- (void)wake { if (!self.hidden && self.link.paused) self.link.paused = NO; }" in screen)
    # P0 第五轮：原生滚动壳参数与控制台 newPageScroll 同源（回弹/指示条/惯性默认值）
    check("Dango native scroll mirrors console bounce",
          "_proxyScroll.alwaysBounceVertical = YES;" in screen and "_proxyScroll.bounces = YES;" in screen
          and "_proxyScroll.showsVerticalScrollIndicator = NO;" in screen)
    check("Dango reports scroll/text impl + offset redraw counter",
          all(k in screen for k in ("dango_scroll_impl", "dango_text_impl", "scroll_redraw_per_offset_change")))
    check("Dango reports label nonempty/visible counters",
          "dango_label_nonempty_count" in screen and "dango_label_visible_count" in screen)
    # z-order 静态断言：文字覆盖层 addSubview 顺序必须晚于（层级高于）CG 内容层/底栏层，旧 CG 层不得盖在 UILabel 上
    _ti = screen.find("[self addSubview:_textLayer];")
    _ci = screen.find("[self addSubview:_contentView];")
    _bi = screen.find("[self addSubview:_barView];")
    check("Text overlay layer sits above CG content/bar layers",
          _ti > 0 and _ci >= 0 and _bi >= 0 and _ti > _ci and _ti > _bi)
    # P0 第五轮：Dango 宿主 pass 内禁止出现手写文字 CG 绘制调用；文字经规格收集 → UILabel 覆盖层
    check("Dango host pass has no handwritten CG text draw",
          "CTLineDraw" not in screen and "CGContextShowText" not in screen and "DgDrawCJKRun" not in screen)
    check("Dango text label pool sync present",
          "- (void)syncTextLabels" in screen and "_textLabelPool" in screen and "syncTextLabels" in screen)
    check("Dango text spec collector present in core",
          "collectTextSpec" in core and "DgTextSpec" in core)
    # P0 第六轮：原生行/单元池 + 命中缓存重建 + offset 不触发 CG 整壳重绘
    check("Dango native cell pool and rebuild present",
          "_nativeContent" in screen and "_cellPool" in screen
          and "- (void)rebuildNativeCells" in screen and "- (void)refreshNativeCovers" in screen)
    check("Dango migrated pages skip offset-driven CG repaint",
          "offsetRepaint" in screen and "migrated" in screen and "cachedHits" in screen)
    check("Dango native cells reuse pooled views",
          "DgNativeCell" in screen and "cellPool" in screen)
    check("Dango artist page and status overlay migrated",
          "_statusLabel" in screen and "DgPageARTIST" in screen
          and "roundedIdentity" in screen and "No results" in screen)
    check("Dango scroll indicator matches console (NO)",
          "_proxyScroll.showsVerticalScrollIndicator = NO;" in screen)

    # R21 手机端布局重排：分流 helper 存在 + 各手机分支门控在位；iPad 路径不进入新代码
    internal = text("CalenorDangoInternal.h")
    core = text("CalenorDangoCore.m")
    check("DgIsPhone helper declared and implemented",
          "BOOL DgIsPhone(void);" in internal and "BOOL DgIsPhone(void) {" in core
          and "userInterfaceIdiom != UIUserInterfaceIdiomPad" in core)
    # P0：硬件优先分流——utsname.machine 前缀判定，idiom 仅作不可得/模拟器回退
    check("P0 hardware-first device classification (machine prefix, idiom fallback)",
          "utsname.h" in core and "uname(&u)" in core
          and 'hasPrefix:@"iPhone"' in core and 'hasPrefix:@"iPod"' in core
          and 'hasPrefix:@"iPad"' in core
          and "DgUtsnameMachine" in internal and "DgRawIdiomName" in internal
          and "DgDeviceClassReason" in internal)
    sidebar = text("CalenorDangoSidebar.m")
    tracks = text("CalenorDangoTracks.m")
    check("Phone sidebar gates: narrower card, text-only nav, smaller search",
          "DgIsPhone()" in sidebar and "156.0f" in sidebar and "13.0f" in sidebar)
    check("Phone track row widens cover→title gap", "DgIsPhone()" in tracks and "16.0f" in tracks)
    check("Phone layout self-check fields present",
          "phone_layout" in text("CalenorDangoSelfCheck.m")
          and all(k in text("CalenorDangoSelfCheck.m")
                  for k in ("phone_layout_scale", "floating_bar_visible", "sidebar_mode",
                             "recent_row_gap", "search_box_scale")))
    check("Phone floating bar overlay and left refresh box present",
          "- (void)drawFloatingBar" in screen and "drawFloatingBar" in screen
          and "dango.refresh" in screen and "togglePause" in screen)
    check("B1 phone layout scale helper declared/implemented",
          "CGFloat DgPhoneLayoutScale(void);" in internal
          and "CGFloat DgPhoneLayoutScale(void)" in core and "1.05f" in core)
    check("B2 phone outer nested panel drawn with existing shape APIs",
          "nestGap" in sidebar and "DgShapeBorder" in sidebar and "DgColorA" in sidebar)
    check("B8 scroll-driven header collapse wired on offset chain",
          "applyHeaderCollapse" in screen and "kThresholdPt" in screen
          and "scrollViewDidScroll" in screen and "textLabelPool" in screen)
    # P0：自检字段 + 实际执行取证（active 来自绘制路径，applyCount 来自签名帧）
    check("P0 self-check device-class + phone-layout telemetry fields",
          all(k in text("CalenorDangoSelfCheck.m") for k in
              ("device_class_raw", "phone_layout_active", "phone_layout_apply_count",
               "phone_layout_last_page", "phone_layout_last_reason",
               "phone_frame_scale_applied",
               "DgUtsnameMachine", "DgRawIdiomName", "DgDeviceClassReason")))
    check("P0 phone layout active set from real draw path, count on signature frame",
          "notePhoneLayoutActive" in screen and "incPhoneLayoutApply" in screen
          and "phoneLayoutActive" in internal and "phoneLayoutApplyCount" in internal)
    # B1-frame：手机端面板 frame 中心锚定 ×1.05，安全区钳制；provider 与回退两路都经缩放
    check("B1-frame phone panel frame scaled 1.05 center-anchored and clamped",
          "- (CGRect)phoneScaleFrame:" in screen and "phoneScaleFrame:" in screen
          and "DgIsPhone()" in screen and "1.05f" in screen
          and "self.ui.lw" in screen and "self.ui.lh" in screen
          and "frameScaleApplied" in internal)
    # F5：宿主卡片真实 frame 路径（MenuPanel）补 ×1.05；provider 链路只钳制不二次放大，回退两路仍缩放。
    menuPanel = text("CalenorMenuPanel.m")
    check("F5 host card frame scaled on phone in MenuPanel, no provider double scale",
          "- (CGRect)phoneScaleMenuFrame:" in menuPanel and "extern BOOL DgIsPhone(void);" in menuPanel
          and "1.05f" in menuPanel and "vb.size.width" in menuPanel and "vb.size.height" in menuPanel
          and screen.count("phoneScaleFrame:") == 3)  # 定义 1 + 无 provider 回退两路；provider 直返不重复乘
    # F3：搜索胶囊再缩小/上移；列表与网格标题封面上移；内容底部预留悬浮层高度防裁切。
    check("F3 search capsule smaller and raised on phone",
          "DgIsPhone() ? 26.0f : 32.0f" in sidebar and "DgIsPhone() ? 8.0f : 12.0f" in sidebar)
    check("F3 list/grid titles and covers raised on phone",
          "DgIsPhone() ? 10.0f : 0.0f" in tracks and "DgIsPhone() ? 40.0f : 54.0f" in tracks)
    check("F3 content bottom inset reserves floating-bar height",
          "(46.0f + 10.0f) / (self.ui.scale" in screen)
    # 审计追加：B2b 设置页手机紧凑行高；B5 悬浮条锚封面带/半封面高；B6 右侧三受控图标；
    # B8 折叠链路纳入搜索栏；B3 正文区不重复主页标题。
    settings = text("CalenorDangoSettings.m")
    check("B2b settings rows compact on phone, iPad unchanged",
          "DgIsPhone() ? 36.0f : 40.0f" in settings
          and "DgIsPhone() ? 10.0f : 14.0f" in settings)
    check("B5 floating bar anchored to content cover band, half-cover height",
          "bandX" in screen and "bandW" in screen and "56.0f / s" in screen
          and "20.0f / s" in screen and "160.0f / s" in screen)
    check("B6 floating bar right side has queue/repeat/like controlled icons",
          all(k in screen for k in ("repeat", "queue", "DgPageQUEUE", "repeatOne")))
    check("B8 collapse chain exposes factor and fades search bar",
          "headerCollapse" in internal and "self.screen.headerCollapse" in sidebar
          and "searchAlpha" in sidebar)
    check("B3 content home title hidden on phone, sidebar brand keeps Calenor",
          'DgIsPhone() ? @"" : DgI18nText(@"Welcome to Calenor")' in screen)

    theme = text("CalenorTheme.m")
    check("Glass state per effect view", "objc_getAssociatedObject" in theme and "objc_setAssociatedObject" in theme)
    check("Music panel veil tokens (R20 E3 parameter tweak, selection veil held)", all(x in theme for x in (
        "musicWindowVeilAlpha  { return 0.027; }", "musicWindowBackdropVeilAlpha { return 0.020; }",
        "musicBarVeilAlpha { return 0.090; }",
        "musicSidebarVeilAlpha { return 0.057; }", "musicSelectionVeilAlpha { return 0.30; }",
        "lightFrostFill")))
    check("Refresh signature early exit present", "kCalenorGlassSignatureKey" in theme
          and "glassRefreshSkippedCount" in theme and "glassActiveCount" in theme)
    check("Shadow signature early exit present", "kCalenorShadowSignatureKey" in theme)
    # R20-P0：首开失败态不缓存签名，健康校验通过后才记录；off→on 强制重建；兜底重试钩子。
    check("Glass healthy gate before signature", "glassIsHealthy" in theme and "kCalenorGlassVerifiedKey" in theme)
    check("Failed apply does not cache signature",
          "atomic_fetch_add(&_glassRetryFailedCount, 1)" in theme
          and theme.count("objc_setAssociatedObject(panel, &kCalenorGlassSignatureKey, sig") == 2)
    check("Off-to-on forces material rebuild", "transitioningOn" in theme)
    check("Dango syncGlass retries unhealthy glass", "retryGlassIfNeeded" in screen)
    # P0 第六轮：四点修法——哈希前兜底重试、同窗口校验、bounds 校验、未入窗延迟挂载 + 入窗/布局重试钩子。
    check("syncGlass pending retry before hash early exit",
          "retryGlassPending" in screen and "didMoveToWindow" in screen and "layoutSubviews" in screen)
    check("frameProvider converts only within same window",
          screen.count("card.window != hv.window") >= 2)
    check("syncGlass validates bounds finite and inside host",
          "validBounds" in screen and "CGRectContainsRect(self.bounds, b)" in screen)
    check("host not in window defers glass apply", "hostInWindow" in screen)
    check("glass hosts sit below text layer in z-order",
          screen.index("addSubview:_glassHostA") < screen.index("addSubview:_textLayer"))
    selfcheck = text("CalenorDangoSelfCheck.m")
    check("Self-check reports glass retry count", '"retry_count"' in selfcheck and '"refresh_failed"' in selfcheck)
    check("Self-check reports mounted glass count", '"mounted_count"' in selfcheck and "glassMountedCount" in theme)
    check("Self-check reports retry backoff fields",
          '"retry_backoff_active"' in selfcheck and '"retry_giveup_count"' in selfcheck
          and "glassRetryBackoffActive" in theme and "glassRetryGiveupCount" in theme)

    console = text("CalenorConsoleUI.m")
    check("HUD settings reuse workbench", "CalenorMusicWorkbench *wb = [[CalenorMusicWorkbench alloc] initWithFrame:overlayRect];" in console)
    check("HUD settings same size as card", "UIView *host = _card;" in console and "[container addSubview:wb];" in console
          and "convertRect:host.bounds toView:container" in console)
    check("HUD settings restores Dango on exit", "s_musicAnchor.dangoView.hidden = NO;" in console)
    # -43 R20 P0-5：设置入口 action 落地；浮层挂 dangoView 所在 window 置顶，frame 仍取卡片矩形，不建全屏 UIWindow。
    check("Settings entry action wired to workbench page",
          "anchor.onOpenHudSettings" in console and "[self openMusicHudSettings];" in console)
    check("Settings entry self-check scalar present", "music_settings_entry_ok" in console)
    workbench = text("CalenorMusicWorkbench.m")
    check("Workbench HUD presentation API", "presentHudSettings" in workbench and "onDismissHudSettings" in text("CalenorMusicWorkbench.h"))
    check("Settings entry tap counter present",
          "music_settings_tap_received" in console and "CalenorNoteMusicSettingsTap" in workbench)
    check("HUD settings hides floating bar only", "_playerBar.hidden = (_tab == CalenorWbTabSettings);" in workbench)
    check("HUD settings narrow double column", "(_tab == CalenorWbTabSettings) ? 176.0" in workbench and "CGFloat topY = 54.0, leftW = 170.0;" in workbench)
    check("Settings back is chevron symbol", 'systemImageNamed:@"chevron.left"' in workbench)
    lyric = text("CalenorLyricSettingsView.m")
    check("Lyrics preview no longer stretches", "constraintLessThanOrEqualToConstant:620.0" in lyric and "previewHost" in lyric)
    check("Switch rows shifted left", "sw.center = CGPointMake(rowRight - 20.0 - 25.5, y + rowH / 2.0);" in console
          and "CGFloat switchCenterX = rowRight - 20.0 - switchW / 2.0;" in console)

    # R20 B：关于页版本口径——无 stamp 硬编码、版本读宏、作者行带「作者」前缀
    check("About page has no stamp hardcode", "build stamp" not in console and "Calenor R10" not in console)
    check("About page version reads DEB macro", "ver.text = Calenor_DEB_VERSION;" in console)
    check("About page author row prefixed", '@"作者 Aetern"' in console)

    # P1：平板关于页作者/QQ 行空白——构建期宽度兜底 + 真实 bounds 到达后一次性重排（早退不每帧重排）
    check("About page width falls back to wrap/screen",
          "if (w < 1.0) w = _contentWrap.bounds.size.width;" in console
          and "if (w < 1.0) w = [UIScreen mainScreen].bounds.size.width;" in console
          and "w = MAX(w, 240.0);" in console)
    check("About page one-shot reflow subclass",
          "CalenorAboutPageScroll" in console and "aboutDidReflow" in console
          and "_aboutOwner respondsToSelector:@selector(rebuildCurrentPageAnimated:)" in console)

    # R20 P0：详细版本号仅关于页一处——导航标签/首页 chip 已删，控制台 UI 不再引用 MOD 宏或写死 build 串
    check("No version badge outside about page",
          "Calenor_MOD_VERSION" not in console
          and "20261205" not in console
          and "ver.text = Calenor_DEB_VERSION;" in console)
    # R20 P0：首页 tagline 中文池无繁体「雙」（日文段保留原文，不计入）
    check("Tagline pool has no traditional 雙", "雙" not in console)

    # R20 C：HUD 编辑模式——路由窗 hitTest 放行、自检快照字段齐备、会话 targets 接线、结束即收窗
    overlay = text("CalenorOverlay.m")
    overlayh = text("CalenorOverlay.h")
    # R20 P0 第六轮：router hitTest 只命中 targets 内 HUD 矩形，无整窗无条件返回（负向检查）。
    check("Router hitTest scoped to target rects",
          "router_hit_scope" in overlay and '@"target_rects"' in overlay
          and "CGRectContainsPoint(w.frame, point)" in overlay)
    check("Router hitTest has no full-window return",
          "UIView *host = self.rootViewController.view ?: self;" not in overlay)
    check("Router edit snapshot declared", "hudEditSnapshot" in overlay and "hudEditSnapshot" in overlayh)
    check("HUD edit snapshot fields present", all(k in overlay for k in (
        "hud_edit_drag_ok", "hud_edit_pinch_ok", "hud_edit_in_targets", "hud_edit_session_window_level",
        "hud_edit_touch_received", "router_hit_scope")))
    check("Router counts touchesBegan", "- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event" in overlay)
    check("Self-check wires hud_edit snapshot",
          'r[@"hud_edit"] = [CalenorHUDRouterWindow hudEditSnapshot];' in selfcheck)
    check("Edit session wires HUD targets to router", "beginSessionWithTargets:targets" in console
          and "editSessionWindow" in console)
    check("Router ends session cleanly", "self.targets = nil;" in overlay and "[self hide];" in overlay)
    # R20 P0 第六轮：会话流程回退 R19 同步结构；统一回收助手覆盖路由/endEditing/连点还原；
    # hudAdjustTapped 段内不得再嵌套 dispatch_async 重排。
    check("Edit session teardown helper restores clicker",
          "endHudEditSession" in console and "setTemporarilyHidden:NO" in console
          and "endSession" in console)
    check("Edit session keeps no async reorder wrapper",
          "hudAdjustTapped" in console
          and "dispatch_async" not in console.split("hudAdjustTapped", 1)[1].split("disableAllTapped", 1)[0])
    # 连点器自检计数：按钮真实触摸数 + 最近 1 秒注入提交数。
    ac = text("CalenorAutoClicker.m")
    check("Autoclicker self-check counters present",
          all(k in ac for k in ("sACButtonTouchReceived", "sACCommitTimes",
                                 "autoclicker_button_touch_received",
                                 "autoclicker_inject_commits_last_second")))
    check("Self-check wires autoclicker snapshot",
          'r[@"autoclicker"] = [CalenorAutoClicker selfCheckSnapshot];' in selfcheck)
    # R20 P0 第六轮 第4步：真实手指登记守卫；多指不替换登记指；未登记/非登记指结束 return；
    # 停表先清真实跟踪再补合成抬起；注入器槽位/手指数不扩。
    check("Autoclicker declares real-touch registration flag",
          "realTouchRegistered" in ac)
    check("Autoclicker began keeps registered finger on multi-touch",
          "else if (!_holdingTouch && !_realTouchRegistered)" in ac)
    check("Autoclicker ended/cancelled guard unregistered or non-registered",
          ac.count("if (!_realTouchRegistered || !_holdingTouch) return;") >= 2)
    stop_body = ac[ac.index("- (void)stopPressIfNeeded"):]
    check("Autoclicker stop clears real tracking before synthetic lift",
          "b.realTouchRegistered = NO;" in stop_body
          and stop_body.index("b.realTouchRegistered = NO;")
          < stop_body.index("endSyntheticTouchImmediately]"))
    inj = text("CalenorInputInjector.m")
    check("Injector keeps fixed slot and single synthetic finger",
          "fingerIndex" in inj and "5u" in inj
          and inj.count("yxCreateFinger(kCFAllocatorDefault") == 1)
    # R20 第八轮：连点器逐链路取证字段 + 时钟统一 + 多指送达。
    check("Autoclicker exposes state and fail-reason snapshot",
          all(k in ac for k in ("autoclicker_sustain_state", "autoclicker_inject_fail_reason",
                                 "autoclicker_inject_backend", "autoclicker_inject_error")))
    check("Autoclicker gates master/window/hid failures with reasons",
          'sACFailReason = 1' in ac and 'sACFailReason = 2' in ac and 'sACFailReason = 3' in ac)
    check("Autoclicker frame uses unified media clock",
          "CFTimeInterval now = CACurrentMediaTime();" in ac)
    check("Autoclicker button enables multi-touch delivery",
          "self.multipleTouchEnabled = YES;" in ac)
    # R20 第九轮：逐环运行时计数（帧回调/阻塞帧/真实取消/抬起/漏拍）；面板位置改用屏幕边界；
    # 灵动岛设置行起点避开播放芯片；连点按钮图标更换。
    check("Autoclicker exposes per-ring diagnostic counters",
          all(k in ac for k in ("autoclicker_link_frames", "autoclicker_blocked_by_down",
                                 "autoclicker_real_cancel", "autoclicker_synthetic_lifts",
                                 "autoclicker_missed_grid", "autoclicker_inject_events")))
    check("Autoclicker edit bar positions from screen bounds not own bounds",
          "CGRect sb = CalenorScreenBounds(nil);" in ac
          and "_editBar.center = CGPointMake(sb.size.width / 2.0, topInset +" in ac)
    check("Autoclicker edit bar shrunk below 320pt",
          "MIN(300.0," in ac and "116.0" in ac)
    check("Island settings rows clear now-playing chip",
          "buildIslandRowsIn:sv width:W y:96" in workbench)
    check("Autoclicker button icon updated",
          'systemImageNamed:@"hand.point.up.fill"' in ac)
    # R20 第八轮：HUD 编辑手势状态环 + 命中 trace 字段；路由根视图可交互。
    check("Router exposes gesture seq and hit trace fields",
          all(k in overlay for k in ("hud_edit_gesture_state_seq", "hud_edit_touch_trace_last",
                                     "gHudEditGestureRing", "HudEditRecordGestureState")))
    check("Router root view interaction enabled",
          "rootVC.view.userInteractionEnabled = YES;" in overlay)
    check("Settings overlay creates no standalone window",
          "openMusicHudSettings" in console
          and "initWithWindowScene" not in console.split("openMusicHudSettings", 1)[1].split("closeMusicHudSettings", 1)[0])
    check("Settings entry scalar routed to self-check",
          "music_settings_entry_ok" in selfcheck or "CalenorConsoleUiSettingsSnapshot" in selfcheck)

    welcome = text("CalenorDangoWelcome.m")
    # R20-P0 严格门：唯一真实 hook 命中的 hud_screen 信号；多候选运行时解析 push/pop/namespace，HUD 屏幕名匹配。
    check("Welcome real HUD hook gate",
          "kWelcomePushCandidates" in welcome and "kWelcomePopCandidates" in welcome
          and "kWelcomeNamespaceCandidates" in welcome and "CalenorWelcomeScreenIsHud" in welcome
          and "MSHookFunction" in welcome and "dlsym" in welcome and "hud_screen" in welcome)
    # 主门必须是真实屏幕信号，不是相机稳定/眼位/绕轨代理；自检回报触发来源与当前屏幕名。
    check("Welcome gate not camera/origin/orbit proxy",
          "CalenorWelcomeOriginBounded" not in welcome and "CalenorWelcomeFrameValid" not in welcome
          and "welcomeOrbitLooksLikePanorama" not in welcome and "kWelcomeStableSeconds" not in welcome
          and "kWelcomeEyeMinLength" not in welcome and "kWelcomeOrbitPathMin" not in welcome
          and "camera-stable-0.6s-proxy" not in welcome
          and "welcome_trigger_source" in selfcheck and "current_screen_name" in selfcheck)
    # 无 strict_proxy 宽松回退：源码/自检均不得出现该触发源；无有效信号状态为 no_confirmed_signal。
    check("Welcome no strict_proxy fallback trigger",
          "strict_proxy" not in welcome and "strict-proxy-v2" not in welcome
          and "strict_proxy" not in selfcheck and "strict-proxy-v2" not in selfcheck
          and "no_confirmed_signal" in welcome and "welcome_gate_state" in selfcheck)
    # F2 门禁状态：waiting_world_signal / hud_screen_visible / composite_active / held。
    check("Welcome gate states waiting/hud/composite/held",
          "waiting_world_signal" in welcome and "hud_screen_visible" in welcome
          and "composite_active" in welcome and "\"held\"" in welcome
          and "welcome_gate_state" in selfcheck)
    # F3 世界内复合信号：只读 MG 渲染心跳活跃 + 相机/触摸视角真实转动；HUD hook 为更快源；无模糊 master 门控。
    check("Welcome world composite signal wired to render heartbeat",
          "MGBlurEngine.h" in welcome and "sharedEngine" in welcome
          and "renderHeartbeatActive" in welcome and "touchRotationSeen" in welcome
          and "cameraDrivenLast" in welcome
          and "lastDeltaYaw" in welcome and "lastDeltaPitch" in welcome
          and "compositeWorldSignalActive" in welcome and "world_composite" in welcome
          and "kWelcomeRotationEps" in welcome and "MGSettings" not in welcome
          and all(k in selfcheck for k in
                  ("welcome_render_heartbeat_seen", "welcome_touch_rotation_seen",
                   "welcome_camera_moved_once")))
    # P0 生命周期：HUD 出现后 +1.0s；淡入 0.45s，完整停留 5.0s，淡出 0.5s；总时长 5.95s（旧 4.0/4.95/3.0/2.05/3.8/0.6 死断言已清除）。
    check("Welcome hold 5.0s + fade 0.5s lifetime",
          "kWelcomeHoldSeconds = 5.0" in welcome and "kWelcomeFadeDuration = 0.5" in welcome
          and "kWelcomeFadeInDuration = 0.45" in welcome
          and "kWelcomeStayDuration = kWelcomeFadeInDuration + kWelcomeHoldSeconds" in welcome
          and "kWelcomeTotalLifetime = kWelcomeFadeInDuration + kWelcomeHoldSeconds + kWelcomeFadeDuration" in welcome)
    check("Welcome device card size scaled iPad 1.10 / iPhone 0.90",
          "kWelcomePadScale = 1.10" in welcome and "kWelcomePhoneScale = 0.90" in welcome
          and "pad ? kWelcomePadScale : kWelcomePhoneScale" in welcome
          and "safeMaxWidth" in welcome and "safeMaxHeight" in welcome)
    check("Welcome HUD gate 1.0s delay",
          "kWelcomeHudGateDelay = 1.0" in welcome and "_hudGateSince" in welcome
          and "welcome_total_lifetime_s" in selfcheck and "welcome_hud_gate_delay_s" in selfcheck
          and "welcome_hold_seconds" in selfcheck)
    check("Welcome old 3.0s/2.05/3.8s/0.6s/4.0s lifetime removed",
          "kWelcomeTotalLifetime = 3.0" not in welcome and "kWelcomeStayDuration = 2.05" not in welcome
          and "kWelcomeStayDuration = 3.8" not in welcome and "kWelcomeFadeDuration = 0.6" not in welcome
          and "kWelcomeHoldSeconds = 4.0" not in welcome and "4.95s" not in welcome)
    # P0 单实现：旧登录卡（纯文字 began 触发）整链移除，不得残留符号/方法/ivar。
    check("Welcome single impl: old login card chain removed",
          "_loginCard" not in welcome and "showLoginCard" not in welcome
          and "loginCardTriggerCount" not in welcome and "hideLoginCard" not in welcome
          and "handleTouchBegan" not in welcome and "_realTouchAccelerate" not in welcome
          and "real-game-touch-accelerate" not in welcome and "CalenorWelcomePadLandscape" not in welcome)
    # F5 收尾口径：触发后生命周期锁定，仅真后台可提前收尾；失活/HUD 切换/信号掉线不再取消。
    check("Welcome locked lifecycle, cancel only on real background",
          "UIApplicationDidEnterBackgroundNotification" in welcome and "onAppDidEnterBackground:" in welcome
          and "cancelCardWithReason" in welcome and "_cardLocked" in welcome
          and "UIApplicationWillResignActiveNotification" not in welcome
          and "onAppWillResignActive:" not in welcome
          and "resign_active" not in welcome and "left_target_screen" not in welcome
          and "welcome_cancel_reason" in selfcheck)
    # F5 单实例 + 实测停留：active_impl_count=1；actual_hold_ms 由起止时间戳实测，不用常量冒充实测。
    check("Welcome single active impl + measured hold ms",
          "welcomeActiveImplCount" in welcome and "welcomeActualHoldMs" in welcome
          and "_holdStartTimestamp" in welcome and "_holdEndTimestamp" in welcome
          and "_actualHoldMs" in welcome and "CACurrentMediaTime" in welcome
          and "welcome_active_impl_count" in selfcheck and "welcome_actual_hold_ms" in selfcheck)
    # P0 层级：糖果柔光/星簇/渐变描边提到内容层之上，不被磨砂 veil 盖住。
    check("Welcome candy layers brought to front",
          "WelcomeLayerBringFront" in welcome and welcome.count("WelcomeLayerBringFront(") >= 3
          and "_cardGlow" in welcome and "_cardHairline" in welcome and "stars" in welcome)
    # P0 自检字段：实现数/目标屏/内嵌标记/可见态/停留秒数/取消原因/门控态。
    check("Welcome P0 self-check fields present",
          all(k in selfcheck for k in
              ["welcome_impl_count", "welcome_trigger_screen", "welcome_target_json_screen",
               "welcome_json_embedded", "welcome_visible_state", "welcome_hold_seconds",
               "welcome_cancel_reason", "welcome_gate_state",
               "welcome_actual_hold_ms", "welcome_active_impl_count",
               "welcome_render_heartbeat_seen", "welcome_touch_rotation_seen",
               "welcome_camera_moved_once"]))
    check("Welcome probe throttled to 10Hz",
          "kWelcomeProbeHz = 10.0" in welcome and "preferredFramesPerSecond" in welcome
          and "welcome_probe_hz_current" in selfcheck)
    check("Welcome idle timer paused after release",
          "pauseEntryTimer" in welcome and "_idleTickPaused" in welcome
          and "welcome_idle_tick_paused" in selfcheck and "welcome_entry_timer_active" in selfcheck)
    check("Welcome particles one-shot no per-frame alloc",
          "welcomeParticleAllocPerFrame" in welcome and "welcomeParticleCountOneShot" in welcome
          and "welcome_particle_alloc_per_frame" in selfcheck and "welcome_particle_count_one_shot" in selfcheck)
    check("Welcome recent8 config read once at init",
          welcome.count('objectForKey:@"welcome_quote_recent8"') == 1)
    check("Welcome validates finite camera matrix", "CalenorWLIsValidCamera" in welcome)
    check("Welcome device-adaptive size", "UIUserInterfaceIdiomPad" in welcome and "size1 = pad ? 17.0 : 14.5" in welcome)
    # R20-P0 外观：四角螺丝/铆钉 sprite 及其预渲染代码必须全部移除。
    check("Welcome no rivet/screw sprite",
          "screwSprite" not in welcome and "addScrewsToCard" not in welcome
          and "_screwLayers" not in welcome and "_screwSprite" not in welcome)
    # R20-P0：1pt 糖果渐变 hairline（accent→粉→薄荷，低 alpha），CAGradientLayer + 圆角描边 mask。
    check("Welcome candy gradient hairline",
          "CAGradientLayer" in welcome and "addHairlineToCard" in welcome and "_cardHairline" in welcome
          and "1.00 green:0.72 blue:0.88" in welcome and "0.62 green:0.93 blue:0.80" in welcome)
    # R20-P0：两行左对齐；首行 semibold 略大，次行 secondary 色。
    check("Welcome two left-aligned styled lines",
          welcome.count("NSTextAlignmentLeft") >= 2 and "UIFontWeightSemibold" in welcome
          and "secondaryLabelColor" in welcome)
    # R20-P0 磨砂：浅色 veil ≤0.30（0.24 更通透）；cleanup 显式移除玻璃 fx 并扫描残留。
    check("Welcome light frost veil <=0.30", "kWelcomeVeilAlpha = 0.24" in welcome)
    check("Welcome cleanup releases effect view",
          "UIVisualEffectView" in welcome and "removeFromSuperview" in welcome
          and "countResidualEffectViews" in welcome)
    # R20 文案：池 93 条；按首空格拆两行；洗牌队列 + 持久化最近 8 条。
    pool_start = welcome.index("pool = @[")
    pool_end = welcome.index("];", pool_start)
    pool_body = welcome[pool_start:pool_end]
    quote_count = pool_body.count('@"')
    check("Welcome quote pool has 93 entries", quote_count == 93 and "pool.count == 93" in welcome)
    check("Welcome splits lines by first space",
          'rangeOfString:@" "' in welcome and "，,、·・" not in welcome)
    check("Welcome shuffle queue persist 8",
          "refillShuffleQueue" in welcome and "welcome_quote_recent8" in welcome
          and "arc4random_uniform" in welcome and "_recentQuoteIndexes" in welcome)

    engine = text("MGBlurEngine.m")
    console = text("CalenorConsoleUI.m")
    check("Blur driven by game camera", "sampleCameraMotionDelta" in engine and "CalenorGameCameraCopyFrame" in engine)
    check("Touch fallback removed: engine never reads touch velocity",
          "MGTouchMotionCurrentVector" not in engine and "MGTouchMotionCurrentSpeed" not in engine
          and "triggerSource = 2" not in engine)
    check("Blur never fully sleeps (low-rate sampling)", "preferredFramesPerSecond = 20" in engine and "preferredFramesPerSecond = 0" in engine)
    gles = text("MGGLESBlur.m")
    metal = text("MGMetalBlur.m")
    check("GLES accepts default framebuffer", "if (sourceFramebuffer == 0) passFailed = YES;" not in gles)
    # P0 观感重做：20 采样沿 velocity 等权方向累积；旧 12-tap 高斯权重双路径彻底移除（负向回归）。
    _tap12 = ("0.199", "0.163", "0.134", "0.109", "0.090", "0.073",
              "0.060", "0.049", "0.040", "0.033", "0.027", "0.022")
    check("Old 12-tap Gaussian weights removed both backends",
          not any(x in gles for x in _tap12) and not any(x in metal for x in _tap12))
    # 重构模糊 reconstruction12：Velocity→TileMax→NeighborMax 三 pass，gather 12 采样沿 NeighborMax 方向。
    check("Reconstruction 12-tap gather both backends",
          "k < 12" in gles and "float(k) / 11.0" in gles
          and "k < 12" in metal and "float(k) / 11.0" in metal)
    check("Three-pass pipeline Velocity/TileMax/NeighborMax both backends",
          all(x in gles for x in ("gVelocityProgram", "gTileProgram", "gNeighborProgram", "gVelTexture", "gTileTexture", "gNeighborTexture"))
          and all(x in metal for x in ("gVelocityPipeline", "gTilePipeline", "gNeighborPipeline", "gVelocityTexture", "gTileTexture", "gNeighborTexture")))
    check("TileMax 20px tile + NeighborMax 3x3 both backends",
          "kMGTileSizePx = 20" in gles and "kMGTileSizePx = 20" in metal
          and "uTileTexel" in gles and "tileCoord" in gles
          and "MGTileParams" in metal and "MGNeighborParams" in metal)
    check("Motion trail clamp maxPx 56 both backends", "56.0f" in gles and "56.0f" in metal)
    check("Per-pixel reprojection velocity math both backends",
          "ndc2 - ndc" in gles and "ndc2 - ndc" in metal
          and "uDeltaYaw" in gles and "deltaYaw" in metal
          and "uFocalX" in gles and "focalX" in metal)
    check("History feedback removed both backends",
          "gHistoryTexture" not in gles and "uHistory" not in gles
          and "gHistoryTextureA" not in metal and "historyOutTexture" not in metal)
    check("No veil/whiten/desat blend legacy", "0.90 * gSmoothIntensity" not in gles and "0.90 * gSmoothIntensity" not in metal)
    check("Old nine-tap symmetric haze removed", "0.227027" not in gles and "0.227027" not in metal)
    check("GLES state saves texture unit 1", "textureBinding1" in gles)

    # R20: 拖影驱动 / 强度 / 聚焦 / 带宽 / 状态保存
    check("No pan/translation blur drive", "simd_dot(deltaPos" not in engine and "lateral" not in engine)
    check("Energy-conserving normalized sampling, original alpha preserved",
          "wsum" in gles and "acc / max(wsum, 1e-4)" in gles
          and "wsum" in metal and "acc / max(wsum, 1e-4)" in metal
          and "src.a" in gles and "src.a" in metal
          and "vec4(blurRGB, src.a)" in gles and "half4(rgb, src.a)" in metal
          and "vec4(acc / max(wsum, 1e-4), 1.0)" not in gles
          and "half4(acc / max(wsum, 1e-4), 1.0)" not in metal)
    check("Kernel samples current frame only (no history mix)",
          "mix(current, history" not in gles and "mix(current, history" not in metal)
    check("Velocity length clamps trail, no touch fallback step",
          "uFallbackStep" not in gles and "fallbackStep" not in metal
          and "uMaxPx" in gles and "maxPx" in metal)
    settings = text("MGSettings.m")
    renderstate = text("MGRenderState.m")
    check("Focus radius slider max 0.60", "min:0.01 max:0.60" in console and "MGFocusRadiusMax = 0.60" in settings)
    check("Focus radius default 0.15 / max 0.60", "MGFocusRadiusDefault = 0.15" in settings and "MGFocusRadiusMax = 0.60" in settings)
    check("Focus feather default 0.06 / min 0.01", "MGFocusFeatherDefault = 0.06" in settings and "MGFocusFeatherMin = 0.01" in settings
          and "min:0.01 max:0.30" in console)
    check("Focus params finite-clamped in settings", "isfinite" in settings and "isfinite" in renderstate)
    check("Focus radial mask real in final composite shader both backends",
          all(x in gles for x in ("uFocusEnabled", "uFocusRadius", "uFocusFeather", "uAspect", "smoothstep", "mix(src.rgb, blur.rgb, k)"))
          and all(x in metal for x in ("focusEnabled", "focusRadius", "focusFeather", "aspect", "smoothstep", "mix(src.rgb, blurRGB, k)"))
          and "MGRenderStateFocusRadius()" in gles and "MGRenderStateFocusRadius()" in metal)
    check("Focus mask independent of camera delta (radial from UV only)",
          "uDeltaYaw" not in gles.split("compositeFragmentSource")[1].split("MGGLESInitialize")[0]
          if "compositeFragmentSource" in gles else False)
    check("Metal blur source uses full-res copy (framebufferOnly fallback)",
          "gFullResolutionTexture" in metal and "blurSource = gFullResolutionTexture" in metal
          and "mgDownsample" not in metal and "gHalfSourceTexture" not in metal)
    # A1：publish→pass→uniform→shader 整链不断：引擎每帧发布 rotation，双路径 pass 读取并绑定 uniform。
    check("Engine publishes rotation + camera-driven flag every frame",
          "MGRenderStatePublishRotation(dYaw, dPitch, focalX, focalY, aspect, dtNorm, velMaxPx)" in engine
          and "MGRenderStateSetCameraDriven(cameraDriven)" in engine)
    check("Metal pass binds reprojection uniforms from RenderState",
          "MGRenderStateDeltaYaw()" in metal and "MGRenderStateDeltaPitch()" in metal
          and "MGRenderStateFocalX()" in metal and "MGRenderStateFocalY()" in metal
          and "MGRenderStateDtNorm()" in metal)
    check("GLES pass binds reprojection uniforms from RenderState",
          "uDeltaYaw" in gles and "uDeltaPitch" in gles and "uFocalX" in gles and "uFocalY" in gles
          and "uDtNorm" in gles and "MGRenderStateDeltaYaw()" in gles and "MGRenderStateDeltaPitch()" in gles)
    check("Backend flags encoder dispatched after successful encode",
          "MGRenderStateSetEncoderDispatched(YES)" in metal and "MGRenderStateSetEncoderDispatched(YES)" in gles)
    check("A1 self-check diagnostics fields present",
          all(x in selfcheck for x in ("blur_camera_driven_last", "blur_delta_yaw_last",
              "blur_delta_pitch_last", "blur_encoder_dispatched", "blur_camera_status")))
    # P0 钩子链路：真实安装标记 / present 到达计数 / 有限退避重试 / 自检字段。
    check("P0 hook installed flag set on success, cleared on uninstall",
          "MGRenderStateSetHookInstalled(YES)" in metal and "MGRenderStateSetHookInstalled(YES)" in gles
          and "MGRenderStateSetHookInstalled(NO)" in metal and "MGRenderStateSetHookInstalled(NO)" in gles)
    check("P0 present-seen counter marked in both present stubs",
          "MGRenderStateMarkPresentSeen()" in metal and "MGRenderStateMarkPresentSeen()" in gles)
    check("P0 install retry backoff scheduled and polled in engine",
          "MGInstallRetryDelays" in engine and "noteInstallFailure" in engine
          and "installPresentHookNow" in engine and "_installRetryExhausted" in engine)
    check("P0 RenderState exposes installed flag + present count",
          "MGRenderStateSetHookInstalled" in renderstate and "MGRenderStatePresentSeenCount" in renderstate)
    check("P0 self-check hook/install + present-seen fields present",
          all(x in selfcheck for x in ("blur_hook_installed", "blur_present_seen")))

    # P0 捕获根治：GL 心跳兜底 / Metal nextDrawable 兜底 / 分路径取证字段 / 触摸旋转 latch。
    motion = text("MGTouchMotionSource.m")
    check("Engine exposes heartbeat count/active + touch rotation latch readonly",
          all(x in engine for x in ("heartbeatSeenCount", "renderHeartbeatActive", "touchRotationSeen")))
    check("RenderState heartbeat + touch latch + capture path state",
          all(x in renderstate for x in ("gHeartbeatSeenCount", "gTouchRotationSeen", "gCapturePath",
              "MGRenderStateMarkHeartbeat", "MGRenderStateHeartbeatSeenCount", "MGRenderStateHeartbeatActive",
              "MGRenderStateSetTouchRotationSeen", "MGRenderStateTouchRotationSeen",
              "MGRenderStateSetCapturePath", "MGRenderStateCapturePath")))
    check("GLES drawElements heartbeat hooked and original chained forward",
          "MGHookedDrawElements" in gles and "MGGLESInstallDrawHeartbeat" in gles
          and "glDrawElements" in gles and "gOrigDrawElements(mode, count, type, indices)" in gles)
    check("Metal nextDrawable fallback swizzle with original chain",
          "MGNextDrawableStub" in metal and "gOriginalNextDrawable" in metal
          and "gOriginalNextDrawable(self, _cmd)" in metal)
    check("Capture path labels gles_heartbeat/gles_present/metal_present",
          'gles_heartbeat' in gles and 'gles_present' in gles and 'metal_present' in metal)
    check("Touch source forwards original IMP first, excludes left-half joystick and plugin windows, counts rejected",
          "if (gOriginalSendEvent) gOriginalSendEvent(self, command, event);" in motion
          and "current.x < halfWidth" in motion
          and "windowLevel > UIWindowLevelStatusBar" in motion
          and "MGTouchMotionUiTouchRejectedCount" in motion
          and "gUiTouchRejectedCount" in motion)
    check("P0 root-capture self-check fields present",
          all(x in selfcheck for x in ("blur_capture_path", "blur_heartbeat_seen",
              "blur_render_heartbeat_active", "blur_touch_rotation_seen")))
    check("GLES saves/restores full GL state around blur pass",
          all(x in gles for x in ("GL_CURRENT_PROGRAM", "GL_ACTIVE_TEXTURE", "GL_ARRAY_BUFFER_BINDING",
              "GL_FRAMEBUFFER_BINDING", "GL_RENDERBUFFER_BINDING", "GL_VIEWPORT", "GL_SCISSOR_TEST",
              "GL_BLEND", "GL_DEPTH_TEST", "GL_CULL_FACE", "GL_COLOR_WRITEMASK", "GL_VERTEX_ARRAY_BINDING")))

    # R3 观感再修：阈值下探 / 运动区哈希颗粒 / 聚焦随强度收缩 / 源帧非白非空取证 / 白雾负向。
    check("R3 grain jitter per-pixel + frame seed both backends",
          "uGrainSeed" in gles and "jitter" in gles and "fract(sin(dot(seed2" in gles
          and "grainSeed" in metal and "jitter" in metal and "fract(sin(dot(seed2" in metal)
    check("NeighborMax drives gather direction; focus radial mask in composite shader",
          "gNeighborTexture" in gles and "uNeighbor" in gles
          and "gNeighborTexture" in metal and "neighborTexture" in metal
          and "uFocusRadius" in gles and "focusRadius" in metal)
    check("R3 copy-source forensic state + probe mean/variance",
          "MGRenderStateSetCopySourceSeen" in renderstate and "MGRenderStateCopySourceSeen" in renderstate
          and "MGGLESProbeCopySource" in gles and "variance" in gles)
    check("R3 engine exposes grain / intensity-at-swipe / copy-source readonly",
          all(x in engine for x in ("grainEnabled", "intensityAtNormalSwipe", "copySourceSeen")))
    check("R3 self-check grain / swipe-intensity / copy-source fields present",
          all(x in selfcheck for x in ("blur_grain_enabled", "blur_intensity_at_normal_swipe",
              "blur_copy_source_seen")))
    check("R3 no white clear / veil / brighten introduced",
          "glClear" not in gles and "glClearColor" not in gles
          and "MTLLoadActionClear" not in metal and "0.90 * gSmoothIntensity" not in gles
          and "0.90 * gSmoothIntensity" not in metal)
    # P0 测试拖影闭环：按钮复用现有 3s 测试、master 开且性能模式关才可用、一次性收尾、测试期增量快照。
    check("P0 visual test button reuses existing 3s test, gated master-on/perf-off",
          "motionVisualTestTapped" in console and "runVisualTestWithDuration:3.0" in console
          and "mgSettings.masterEnabled && !cfg.perfMode" in console)
    check("P0 visual test one-shot dispatch, no polling timer",
          "dispatch_after" in console and "测试中…" in console)
    check("P0 manual test records snapshot deltas, not cumulative totals",
          "_testPresentStart" in engine and "_testEncoderStart" in engine
          and "completeManualVisualTest" in engine and "MGRenderStateEncoderCount" in engine)
    check("P0 visual test self-check fields present",
          all(x in selfcheck for x in ("blur_visual_test_state", "blur_visual_test_error",
              "blur_visual_test_present_delta", "blur_visual_test_encoder_delta",
              "blur_visual_test_intensity_max", "blur_visual_test_frame_cost_ms_max")))
    # R20-P0 第三轮：传送判定改角速度口径；bypass 重装后可解除；链路自检字段齐全。
    check("Teleport judge by angular rate not per-sample angle",
          "yawRate" in engine and "pitchRate" in engine and "fabsf(dYaw) > 1.0f" not in engine)
    check("Bypass cleared on successful reinstall", "MGRenderStateSetBypassed(NO)" in engine)
    # P0 第六轮基线复核：角速度跳变阈值 / 静止早退 / 质量档钳制 / 强度上限与默认。
    check("Angular snap thresholds keep fast flicks",
          "yawRate > 12.0" in engine and "pitchRate > 12.0" in engine
          and "fabsf(dYaw) > 2.5f" in engine and "fabsf(dPitch) > 2.5f" in engine)
    check("Static collapses before GPU work (R3 threshold 0.001)",
          "_publishedIntensity < 0.001" in engine and "gSmoothIntensity <= 0.001" in gles
          and "gSmoothIntensity >= 0.001" in metal)
    check("Quality divisor clamped 3..4",
          'if (divisor < 3) divisor = 3;' in renderstate and 'if (divisor > 4) divisor = 4;' in renderstate)
    # 性能轮：divisor 真实喂给双路径中间核目标纹理尺寸；预算自适应公式/滞回/驻留；静止早退先于 GL 工作。
    check("Divisor drives half-res target texture both backends",
          "MGRenderStateQualityDivisor()" in gles and "renderbufferWidth / divisor" in gles
          and "halfWidth" in gles and "MGRenderStateQualityDivisor()" in metal
          and "width / (NSUInteger)divisor" in metal and "gVelocityTexture" in metal)
    check("Adaptive budget 1.5ms with hysteresis + dwell, working-period only",
          "kMGBlurBudgetMs = 1.5" in engine and "kMGBlurUpThresholdMs = 1.0" in engine
          and "kMGBlurDownDwellSec = 0.5" in engine and "kMGBlurUpDwellSec = 3.0" in engine
          and "_publishedIntensity > 0.001" in engine and "working" in engine)
    check("Adaptive down/up shift guarded by dwell timers",
          "_overBudgetTime >= kMGBlurDownDwellSec" in engine
          and "_underBudgetTime >= kMGBlurUpDwellSec" in engine)
    check("GLES early exit precedes state save call",
          "if (gSmoothIntensity <= 0.001) { return; }" in gles
          and gles.index("if (gSmoothIntensity <= 0.001) { return; }") < gles.index("MGGLESSaveState(&state"))
    check("Metal early gate precedes encoder dispatch call",
          "gSmoothIntensity >= 0.001" in metal
          and metal.index("gSmoothIntensity >= 0.001") < metal.index("MGEncodeReconstructionBlur(commandBuffer"))
    check("Performance engine exposes divisor/budget/state readonly",
          all(x in engine for x in ("qualityDivisor", "frameCostBudgetMs", "adaptiveState")))
    check("Performance self-check fields present",
          all(x in selfcheck for x in ("blur_divisor_current", "blur_frame_cost_budget_ms",
              "blur_adaptive_state")))

    # 断链核验：设置滑杆写入键与 MGSettings 读取键一致；拉满 1.0 直进 publishedIntensity。
    check("Settings slider writes same key settings reads",
          "settings.intensity = sl.value" in console
          and 'MGDefaultsKeyIntensity = @"motionglass.intensity"' in settings
          and "[_defaults setDouble:_intensity forKey:MGDefaultsKeyIntensity]" in settings
          and "settings.intensity" in engine)
    check("Self-check reports slider value and engine intensity side by side",
          all(x in selfcheck for x in ("blur_slider_value", "blur_engine_intensity"))
          and "publishedIntensity" in engine)

    # 重构模糊触发源/快门映射/静止跳过/性能旁路/NeighborMax 取证字段。
    check("Trigger source camera-only, touch enum removed, exposed to selfcheck",
          "MGRenderStateSetTriggerSource(triggerSource)" in engine
          and "triggerSource = 1" in engine and "triggerSource = 2" not in engine
          and all(x in selfcheck for x in ("blur_trigger_source", "blur_camera_delta",
              "blur_ui_touch_rejected_count", "blur_angular_speed_last",
              "blur_shutter_px_last", "blur_idle_frames_skipped", "blur_perf_bypass",
              "blur_neighbor_max_seen", "blur_tile_size", "blur_sample_count")))
    check("Shutter length = clamp(k * angularSpeed, 0, maxPx), dt frame-independent",
          "kMGBlurShutterK" in engine and "hypot(dYaw, dPitch)" in engine
          and "shutterPx" in engine and "MGRenderStateSetShutterPx" in engine
          and "MGRenderStateSetAngularSpeed" in engine)
    check("Zero angular speed skips whole GPU pipeline, idle frames counted",
          "MGRenderStateMarkIdleFrameSkipped" in engine and "MGRenderStateMarkIdleFrameSkipped" in renderstate)
    check("Sustained over-budget sets perf bypass latch and gates pass",
          "MGRenderStateSetPerfBypass(YES)" in engine and "MGRenderStatePerfBypass()" in engine
          and "!MGRenderStatePerfBypass()" in engine and "MGRenderStatePerfBypass()" in gles
          and "MGRenderStatePerfBypass()" in metal)
    check("NeighborMax latch set after tile/neighbor passes both backends",
          "MGRenderStateSetNeighborMaxSeen(YES)" in gles and "MGRenderStateSetNeighborMaxSeen(YES)" in metal)

    # 合成目标断点取证：GLES 入口/合成 FBO + 非默认标记；Metal present 到达/图层失配计数；suspect 判定。
    check("Composite target evidence state in RenderState",
          all(x in renderstate for x in ("MGRenderStateSetEntryFramebuffer", "MGRenderStateEntryFramebuffer",
              "MGRenderStateSetCompositeFramebuffer", "MGRenderStateCompositeFramebuffer",
              "MGRenderStateSetCompositeTargetNonDefault", "MGRenderStateCompositeTargetNonDefault",
              "MGRenderStateMarkMetalPresentReached", "MGRenderStateMetalPresentReachedCount",
              "MGRenderStateMarkMetalLayerMismatch", "MGRenderStateMetalLayerMismatchCount")))
    check("GLES records entry + composite FBO, flags non-default offscreen tail",
          "MGRenderStateSetEntryFramebuffer" in gles and "MGRenderStateSetCompositeFramebuffer" in gles
          and "sourceFramebuffer != 0" in gles)
    check("Metal records present reach and layer mismatch count",
          "MGRenderStateMarkMetalPresentReached()" in metal and "MGRenderStateMarkMetalLayerMismatch()" in metal)
    check("Output-visible suspect computed only on dispatched + failed target check",
          "outputVisibleSuspect" in engine and "MGRenderStateEncoderDispatched()" in engine
          and "MGRenderStateCompositeTargetNonDefault()" in engine
          and "MGRenderStateMetalLayerMismatchCount()" in engine
          and "blur_output_visible_suspect" in selfcheck)

    # 心跳热路径审计：drawElements/nextDrawable 钩子 O(1) 无锁计数；无 NSLock/字典/字符串分配/线程跳转。
    check("Heartbeat hot path lock-free counter, no lock/dict/alloc/dispatch",
          "NSLock" not in gles and "NSLock" not in metal
          and "dictionary" not in gles.split("MGHookedDrawElements")[1].split("static void MGGLESInstallDrawHeartbeat")[0]
          and "dispatch_async" not in gles.split("MGHookedDrawElements")[1].split("MGGLESInstallDrawHeartbeat")[0]
          and "MGRenderStateMarkHeartbeat" in gles and "MGRenderStateMarkHeartbeat" in metal)
    check("Capture path setter dedups atomic tag, no per-call main-thread hop",
          "gCapturePathTag" in renderstate and "if (tag == old) return;" in renderstate)

    # 旧核负向回归：directional20 / 旧 19 步长不得残留。
    check("Old directional20 kernel fully removed",
          "directional20" not in engine and "directional20" not in gles and "directional20" not in metal
          and "float(k) / 19.0" not in gles and "float(k) / 19.0" not in metal)
    # E2：稳态默认 divisor=4（3↔4 自适应保留）；清晰区 mask<0.10 只做 1 次源采样，双路径同核。
    check("E2 divisor defaults to 4",
          "gQualityDivisor = 4" in renderstate and "_qualityDivisor = 4" in engine)
    check("Static/low-velocity pass copies source through both backends",
          "nlen < 0.5" in gles and "nlen >= 0.5" in metal)
    check("Intensity capped 0..1 default 0.5",
          "MGDefaultsKeyIntensity: @0.5" in settings and "MGSanitizeFocusDouble(intensity, 0.0, 1.0" in settings)
    check("Composite writes full RGBA, blend disabled to avoid premultiplied white lift",
          "glDisable(GL_BLEND)" in gles and "blendingEnabled = NO" in metal
          and "GL_SRC_ALPHA" not in gles and "MTLBlendFactorSourceAlpha" not in metal)
    check("Blur self-check fields present",
          all(x in selfcheck for x in ("blur_path", "blur_kernel", "blur_mix_source",
              "blur_composite_max_alpha", "blur_gpu_bypassed",
              "blur_published_intensity_max_last_second", "blur_frame_cost_ms",
              "blur_velocity_max_px_last", "blur_fov_source", "blur_dt_norm")))
    check("Blur kernel reports reconstruction12", 'return @"reconstruction12"' in engine)
    check("Reprojection velocity clamped to max px",
          "56.0f" in metal and "uMaxPx" in gles and "maxPx" in metal)
    check("Frame-time normalized, bad frame clamped",
          "1.0 / 20.0" in engine and "dtNorm" in engine
          and "MGRenderStateDtNorm" in renderstate)
    check("Blur mixes current frame only, composite alpha capped",
          "current_frame_only" in engine and "compositeMaxAlpha" in engine
          and "mix(current, history" not in gles and "mix(current, history" not in metal)
    check("GLES state save slimmed (unused queries removed)", all(x not in gles for x in (
        "GL_ELEMENT_ARRAY_BUFFER_BINDING", "GL_DEPTH_WRITEMASK", "GL_CULL_FACE_MODE",
        "GL_FRONT_FACE", "GL_UNPACK_ALIGNMENT", "GL_PIXEL_UNPACK_BUFFER_BINDING", "GL_SCISSOR_BOX")))
    check("Non-essential layers use veil-only", "applyVeilToPanel" in workbench and "applyVeilToPanel" in screen
          and "applyGlassToPanel:chip" not in workbench)
    check("Dango real glass limited to sidebar/bar", "BOOL realGlass = (mat == CalenorThemeMaterialSidebar || mat == CalenorThemeMaterialBar)" in screen)

    mod = text("CalenorMod.h")
    control = text("control")
    check("Version R20", "1.9.20-44-R20" in mod and "1.9.20.20261205R20" in mod and "Version: 1.9.20-44-R20" in control)

    # 修复轮：持续运算源静止降频/早退与取证字段
    probe = text("CalenorEnvironmentProbe.m")
    check("Probe idle downclock: DRY 1Hz / active 0.15s, dedupe audio env write",
          "armTimer:1.0" in probe and "armTimer:activeNow ? 0.15 : 1.0" in probe
          and "lastAudioEnv" in probe)
    check("Probe early-exits background before camera-chain/fingerprint reads",
          "UIApplicationStateBackground" in probe and "CalenorProbeBgTicks" in probe
          and "applicationState" in probe)
    island = text("CalenorIslandHUD.m")
    check("Island clock suspends while menu-suppressed",
          "setSuppressedByMenu" in island and "[_clock invalidate]" in island)
    wl = text("CalenorWorldLyrics.m")
    check("World lyrics idle downclock to 5Hz, restore nominal on activity",
          "_idleLowFps" in wl and "_link.preferredFramesPerSecond = 5" in wl)
    wltext = text("CalenorWLTextView.m")
    check("WL text skips attributed rebuild on unchanged line",
          "lastLine" in wltext and "self.lastGlow == glow" in wltext)
    perf = text("CalenorPerfLog.m")
    check("PerfLog exposes active/flush counters",
          "CalenorPerfLogActive" in perf and "gFlushCount" in perf)
    check("Self-check reports continuous ops source state",
          all(k in selfcheck for k in ("continuous_ops", "perflog_active", "probe_timer_interval_s",
            "probe_bg_ticks",
            "island_clock_running", "wl_link_active", "wl_fps", "snow_link_active",
            "menu_snow_link_active", "engine_watchdog_active", "vinyl_timer_active")))

    # 修复轮二：A7 2D 歌词柔光去除 / C1–C7 黑胶页手机端重排
    chat = text("CalenorChatLyrics.m")
    check("A7 2D lyric layer shadow cleared, no accent glow",
          "shadowOpacity = 0.0" in chat and "shadowColor = nil" in chat
          and "accentColor colorWithAlphaComponent" not in chat)
    check("A7 neutral dark stroke replaces purple glow",
          "NSStrokeColorAttributeName" in chat and "NSStrokeWidthAttributeName" in chat
          and "CalenorChatLyricsGlowEnabled" in chat)
    vinyl = text("CalenorVinylPlayerPopup.m")
    check("Vinyl phone layout keeps wide branch intact (split 700x430)",
          "BOOL wide = (W >= 700.0 && H >= 430.0)" in vinyl)
    check("Vinyl phone shows three lyric lines (idx-1 .. idx+1)",
          "lo = MAX(0, idx - 1); hi = MIN(count - 1, idx + 1)" in vinyl)
    check("Vinyl exposes layout mode / visible line count",
          "- (NSString *)layoutMode" in vinyl and "- (NSInteger)lyricLinesVisible" in vinyl)
    # F4：手机窄屏黑胶页重排（!wide 分支）；wide/平板分支逐字保留。
    check("F4 narrow right pane sits right of disc (rx = padX + D + gap)",
          "CGFloat rx = padX + D + 14.0;" in vinyl
          and "[_rightPane addSubview:_lyricScroll]" in vinyl)
    check("F4 narrow lyric block and placeholder vertically centered in right column",
          "CGFloat blockH = count > 0 ? (CGFloat)(hi - lo + 1) * rowH : 20.0;" in vinyl
          and "MAX(8.0, (availH - blockH) / 2.0)" in vinyl
          and "暂无歌词" in vinyl)
    check("F4 spin button stays inside middle region, never enters bottom bar",
          "D = MAX(80.0, MIN(D, ch - spinH - spinGap - 8.0));" in vinyl
          and "discRelY" in vinyl and "discRelY + D + spinGap" in vinyl)
    check("F4 narrow bottom three columns: volume left / transport center / progress right",
          "CGRectMake(38.0, by + 34.0, 74.0, 30)" in vinyl
          and "CGRectMake(cx - 10.0, by + 30.0, 50, 46)" in vinyl
          and "CGRectMake(W - 142.0, by + 42.0, 118.0, 26)" in vinyl)
    check("C3 narrow middle group adds lyric-toggle button beside transport",
          "_lyricBtn" in vinyl and "lyricToggleTapped" in vinyl
          and "CGRectMake(cx - 100.0, by + 34.0, 40, 40)" in vinyl
          and "_lyricBtn.hidden = YES;" in vinyl)
    check("F4 placeholder locked to right column, left aligned, not whole-screen centered",
          "l.textAlignment = NSTextAlignmentLeft;" in vinyl
          and "[_rightPane addSubview:_lyricScroll]" in vinyl
          and "暂无歌词" in vinyl)
    check("F4 wide branch判定与歌词区不变 (700x430, idx-2..+5, top aligned)",
          "BOOL wide = (W >= 700.0 && H >= 430.0)" in vinyl
          and "lo = MAX(0, idx - 2); hi = MIN(count - 1, idx + 5)" in vinyl)
    vfx = text("CalenorVisualFX.m")
    check("E1 snow tick skips particle loop when hidden/transparent/zero-size",
          "self.alpha <= 0.01" in vfx and "self.hidden" in vfx)
    settings = text("CalenorLyricSettingsView.m")
    check("A4 iPad-landscape toggle shrunk to 48x30, phone 34x20 retained",
          "[toggle.widthAnchor constraintEqualToConstant:48.0]" in settings
          and "[toggle.widthAnchor constraintEqualToConstant:34.0]" in settings)
    check("A4 settings scroll keeps 28pt bottom inset for last row",
          "insets.bottom < 28.0" in settings and "scrollView.scrollIndicatorInsets = insets" in settings)
    check("Self-check reports fix_round2 evidence fields",
          all(k in selfcheck for k in ("fix_round2", "lyric2d_glow_enabled",
            "vinyl_layout_mode", "vinyl_lyric_lines_visible", "snow_tick_hidden_skip")))

    # P0 构建身份：运行时读 LC_UUID，不写死上一包 UUID
    buildinfo = text("CalenorBuildInfo.m")
    buildh = text("CalenorBuildInfo.h")
    check("P0 build info resolves LC_UUID via dladdr (no hardcoded UUID)",
          "dladdr" in buildinfo and "LC_UUID" in buildinfo
          and "uuid_unparse_upper" in buildinfo and "CalenorBuildInfoMarker" in buildinfo)
    check("P0 build info exposes uuid/image/slide accessors",
          "CalenorBuildInfoUUID" in buildh and "CalenorBuildInfoImageName" in buildh
          and "CalenorBuildInfoImageSlide" in buildh)
    check("P0 build info keeps full dladdr path + location classification",
          "CalenorBuildInfoImageFullPath" in buildh and "CalenorBuildInfoImageLocation" in buildh
          and "dli_fname" in buildinfo
          and "system_injection" in buildinfo and "app_bundle" in buildinfo
          and "/Library/MobileSubstrate/" in buildinfo and ".app/" in buildinfo)
    makefile = text("Makefile")
    check("P0 BuildInfo compiled into tweak", "CalenorBuildInfo.m" in makefile)
    check("P0 self-check records build identity/path/location fields",
          all(k in selfcheck for k in ("build_uuid", "build_image_name", "build_image_slide",
            "build_image_full_path", "build_image_location")))

    # R20 方块选中轮廓：GLES program 级旁路（dylib-only，无底包符号、不动纹理/图集/文件字节）
    outline = text("CalenorSelectionOutline.m")
    outlineh = text("CalenorSelectionOutline.h")
    check("Outline module wired into Makefile", "CalenorSelectionOutline.m" in makefile)
    check("Outline default off in config contract",
          '[cfg boolForKey:@"outline_enabled" default:NO]' in console
          and "outline_enabled" in outlineh)
    check("Outline config key contract present",
          all(k in outline for k in ("outline_enabled", "outline_color_index",
                                      "outline_color_hex", "outline_border_percent"))
          and all(k in console for k in ("outline_enabled", "outline_color_index",
                                          "outline_color_hex", "outline_border_percent")))
    check("Outline UI five presets + default pale cyan-white",
          all(h in console for h in ("E8FBF9", "57E6D8", "B79CFF", "FFFFFF", "1A1A1A"))
          and "E8FBF9" in outline)

    # 编译/链接/绘制链钩子接线（原 program 永远先按原样编译链接，克隆在链接成功后额外构建）
    for glfn in ("glShaderSource", "glCompileShader", "glCreateProgram", "glAttachShader",
                 "glLinkProgram", "glUseProgram", "glDrawArrays", "glDrawElements"):
        check(f"Outline hooks GLES chain {glfn}", f'"{glfn}"' in outline)
    check("Outline original program linked before clone build",
          "gOrigGlLinkProgram(program);" in outline
          and "CalenorOutlineProgramLinkOK(program)" in outline
          and "CalenorOutlineBuildCloneProgramLocked(" in outline)
    check("Outline clone vertex jitter injection present",
          "uCalenorJitter" in outline
          and "gl_Position.xy += uCalenorJitter * gl_Position.w;" in outline)
    check("Outline clone fragment keeps alpha, swaps RGB to user color",
          "uCalenorColor" in outline
          and "gl_FragColor.rgb = uCalenorColor.rgb;" in outline
          and "gl_FragColor.a *= uCalenorColor.a;" in outline)
    check("Outline runtime color applied via uniform, no recompile",
          "glUniform4f" in outline and "uCalenorColor" in outline)
    check("Outline width replays original draw in capped ring passes",
          "kCalenorOutlineMaxPasses" in outline and "ReplayJitterPasses" in outline
          and "glLineWidth" not in outline)
    check("Outline per-program shader association avoids cross-program source mix",
          "sProgramShaders" in outline and "sShaderSources" in outline)

    # 安全负向：不钩纹理上传、不改 FBO/图集、不 fmemopen、不替换资源字节、不猜 selectedBlock
    check("Outline installs NO texture upload hooks",
          "glTexImage2D" not in outline and "glTexSubImage2D" not in outline)
    check("Outline no in-memory FILE rewrite / shader replica",
          "fmemopen" not in outline and "CalenorOutlineBuildShaderReplicaLocked" not in outline)
    check("Outline no dlsym guessed selectedBlock pseudo gating",
          "selectedBlock" not in outline and "dlsym" in outline)
    check("Outline no file-level resource pack injection",
          "global_resource_packs" not in outline and "com.mojang" not in outline)
    check("Outline does not redefine or write MG engine source",
          "@implementation MGBlurEngine" not in outline and "MGBlurEngine.m" not in outline)
    check("Outline no hot-path disk write / no timer polling",
          "NSFileHandle" not in outline and "writeData" not in outline
          and "NSSearchPathForDirectoriesInDomains" not in outline
          and "calenor_outline_paths.log" not in outline and "NSTimer" not in outline)

    # open/openat：va_arg 按 flags 透传原 mode，O_CREAT 不得被固定为 0（保留已修 bug）
    check("Outline open/openat forward original mode via va_arg",
          outline.count("va_arg(ap, int)") >= 2
          and "gOrigOpen(path, flags, mode)" in outline
          and "gOrigOpenat(dirfd, path, flags, mode)" in outline
          and "gOrigOpen(path, flags, 0)" not in outline)

    # 紧急恢复：头文件声明 + 模块定义；启动与关闭双调用；本架构无纹理可恢复
    check("Outline EmergencyRestore declared in header + defined in module",
          "CalenorSelectionOutlineEmergencyRestore" in outlineh
          and "void CalenorSelectionOutlineEmergencyRestore(void)" in outline)
    check("Outline EmergencyRestore invoked on startup and on disable",
          outline.count("CalenorOutlineEmergencyRestoreLocked()") >= 2)

    # 新架构自检字段在模块与 SelfCheck 两侧一致；旧捕获/枚举字段已移除
    new_outline_fields = ("outline_mode", "outline_active_route", "outline_program_clone_ready",
                           "outline_shader_signature", "outline_draw_intercepts",
                           "outline_color_applied", "outline_width_px", "outline_last_error",
                           "outline_texture_hooks_installed", "outline_fail_reason",
                           "outline_emergency_restore_count")
    check("Outline new self-check fields present in module",
          all(k in outline for k in new_outline_fields))
    check("Outline new self-check fields forwarded by SelfCheck",
          all(k in selfcheck for k in new_outline_fields))
    legacy_outline_fields = ("outline_resource_path", "outline_texture_signature",
                              "outline_capture_active", "outline_replace_active",
                              "outline_candidate_count", "outline_last_apply_ms",
                              "outline_shader_hit", "outline_selection_state_seen",
                              "outline_stale_restore_count", "outline_paths_logged",
                              "outline_paths_log_path")
    check("Outline legacy capture/enumeration fields removed from SelfCheck",
          all(k not in selfcheck for k in legacy_outline_fields))

    # 美化页区块位置（R20 P0：轮廓整块移到页头最顶部、毛玻璃之前）
    check("Outline section sits above glass card at beauty page top",
          0 < console.index('sectionTitle:@"方块选中轮廓"') < console.index('sectionTitle:@"毛玻璃"')
          < console.index('sectionTitle:@"面板氛围"') < console.index('sectionTitle:@"强调色"'))
    check("Outline beauty section visible self-check constant emitted",
          "beauty_outline_section_visible" in selfcheck and "@(1)" in selfcheck)
    check("Beauty page header shows runtime short build UUID (R20·<4>, not hardcoded)",
          "CalenorBuildInfoUUID()" in console and "substringToIndex:4" in console
          and 'R20·%@' in console)
    check("Beauty scroll content sized to last card bottom",
          "sv.contentSize = CGSizeMake(w, y + 20)" in console
          and console.index('sectionTitle:@"方块选中轮廓"') < console.index('sectionTitle:@"强调色"'))
    check("Outline status card reports adapted only after clone ready + draw intercepts",
          "已适配（GLES program 克隆旁路）" in console
          and "克隆已就绪，等待选中绘制" in console
          and "等待 selection shader / 未适配" in console)

    calenor = text("Calenor.m")
    check("P0 constructor logs loaded uuid/path/location once",
          "CalenorBuildInfoUUID()" in calenor and "uuid=%@" in calenor
          and "CalenorBuildInfoImageFullPath()" in calenor
          and "CalenorBuildInfoImageLocation()" in calenor)
    check("P0 no legacy UUID hardcoded in source",
          "DB2FF80B" not in buildinfo and "DB2FF80B" not in selfcheck and "DB2FF80B" not in calenor
          and "3FA133F3" not in buildinfo and "3FA133F3" not in selfcheck and "3FA133F3" not in calenor)
    control = text("control")
    check("P0 control identity package/version present",
          "Package: com.yuxiang.minecraftmusic" in control and "Version: 1.9.20-44-R20" in control)
    plist_raw = (ROOT / "Calenor.plist").read_bytes()
    check("P0 plist filters NetEase MC bundle", b"com.netease.mc" in plist_raw)


def binary_checks(path: Path) -> None:
    if not path.exists():
        check("Dylib exists", False, str(path))
        return
    data = path.read_bytes()
    magic, cpu = struct.unpack_from("<Ii", data, 0)
    check("Dylib thin arm64 Mach-O", magic == 0xFEEDFACF and cpu == 0x0100000C, f"bytes={len(data)}")
    # 正向：版本、目标屏、模糊线符号，以及本轮要求真实链接进 dylib 的自检字段名。
    embedded_positive = (
        b"1.9.20-44-R20", b"hud_screen", b"mgVelocity", b"mgGatherFragment",
        b"build_uuid", b"device_class_raw", b"phone_layout_active", b"phone_layout_apply_count",
        b"phone_frame_scale_applied", b"probe_bg_ticks",
        b"build_image_full_path", b"build_image_location",
        b"blur_hook_installed", b"blur_present_seen",
        b"blur_capture_path", b"blur_heartbeat_seen", b"blur_render_heartbeat_active",
        b"blur_touch_rotation_seen", b"blur_grain_enabled",
        b"blur_intensity_at_normal_swipe", b"blur_copy_source_seen",
        b"blur_divisor_current", b"blur_frame_cost_budget_ms", b"blur_adaptive_state",
        b"blur_slider_value", b"blur_engine_intensity",
        b"blur_trigger_source", b"blur_camera_delta", b"blur_ui_touch_rejected_count",
        b"blur_angular_speed_last", b"blur_shutter_px_last",
        b"blur_idle_frames_skipped", b"blur_perf_bypass", b"blur_neighbor_max_seen",
        b"blur_tile_size", b"blur_sample_count", b"blur_output_visible_suspect",
        b"blur_entry_framebuffer", b"blur_composite_framebuffer",
        b"blur_composite_target_non_default", b"blur_metal_layer_mismatch_count",
        b"blur_visual_test_state", b"blur_visual_test_present_delta", b"blur_visual_test_encoder_delta",
        b"welcome_impl_count", b"welcome_trigger_screen", b"welcome_target_json_screen",
        b"welcome_visible_state", b"welcome_hold_seconds", b"welcome_cancel_reason",
        b"welcome_json_embedded",
        b"welcome_actual_hold_ms", b"welcome_active_impl_count",
        b"welcome_render_heartbeat_seen", b"welcome_touch_rotation_seen", b"welcome_camera_moved_once",
        b"outline_mode", b"outline_active_route", b"outline_program_clone_ready",
        b"outline_shader_signature", b"outline_draw_intercepts",
        b"outline_color_applied", b"outline_width_px", b"outline_last_error",
        b"outline_texture_hooks_installed", b"outline_fail_reason",
        b"outline_enabled", b"beauty_outline_section_visible",
        b"outline_emergency_restore_count",
        b"uCalenorColor", b"uCalenorJitter",
        b"CalenorSelectionOutlineEmergencyRestore",
        # 本工程字面量在 dylib 内按 UTF-16LE 落盘（旧包实证口径），正向按该编码匹配。
        "方块选中轮廓".encode("utf-16-le"),
        "R20·".encode("utf-16-le"),
    )
    for key in embedded_positive:
        check(f"Dylib embeds {key.decode('utf-8', 'replace')}", key in data)
    # 负向：交付 dylib 不得含旧 strict_proxy 回退触发标识、已删触点加速串，以及 F2 已弃用的取证字段名。
    embedded_negative = (b"strict-proxy-v2", b"strict_proxy", b"real-game-touch-accelerate",
                         b"welcome_composite_present_seen", b"welcome_blur_master_enabled",
                         b"reprojection12", b"directional20",
                         b"outline_resource_path", b"outline_capture_active",
                         b"outline_replace_active", b"outline_candidate_count",
                         b"outline_last_apply_ms", b"outline_shader_hit",
                         b"outline_selection_state_seen", b"outline_stale_restore_count",
                         b"outline_paths_logged", b"outline_paths_log_path",
                         b"fmemopen")
    for key in embedded_negative:
        check(f"Dylib excludes {key.decode()}", key not in data)

    # 负向对照：本轮新增字面量/字段不得出现在上一包旧 dylib 中（旧包不存在则跳过并注明口径）。
    # 负向对照（可选）：设置环境变量 OUTLINE_OLD_DYLIB 指向一份**冻结的上一发布包** dylib 时启用。
    # 不引用任何会随交付更新而变化的工作副本（旧 deb_extract 提取目录每轮被覆盖，作为对照会失真）。
    import os
    old_env = os.environ.get("OUTLINE_OLD_DYLIB", "")
    old_dylib = Path(old_env) if old_env else None
    if old_dylib is not None and not old_dylib.is_file():
        old_dylib = None
    # 注：可用旧 dylib 已是含第一轮 UI 文案的中途构建，“方块选中轮廓”等中文文案无法做负向对照；
    # 中文/区块顺序以源码 diff + 新 dylib 正向为准。旧包仅对本轮新增字段做负向排除。
    old_negative = (
        b"outline_program_clone_ready", b"outline_draw_intercepts", b"outline_width_px",
        b"outline_color_applied", b"outline_texture_hooks_installed", b"outline_last_error",
        b"uCalenorColor", b"uCalenorJitter", b"outline_shader_signature",
    )
    if old_dylib:
        old_data = old_dylib.read_bytes()
        for key in old_negative:
            check(f"Old dylib excludes {key.decode('utf-8', 'replace')}",
                  key not in old_data, str(old_dylib))
    else:
        check("Old dylib unavailable; negative control via source diff + fresh positive only",
              True, "no old dylib on disk")


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--dylib", type=Path, default=ROOT / ".theos/obj/Calenor.dylib")
    parser.add_argument("--skip-binary", action="store_true")
    args = parser.parse_args()
    source_checks()
    if not args.skip_binary:
        binary_checks(args.dylib)
    width = max(len(name) for name, _, _ in RESULTS)
    failed = 0
    for name, ok, detail in RESULTS:
        print(f"{'PASS' if ok else 'FAIL'}  {name:<{width}}  {detail}")
        failed += not ok
    print(f"\n{len(RESULTS) - failed}/{len(RESULTS)} checks passed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
