#!/usr/bin/env python3
"""R19 reproducible source/binary contract checks. No jailbroken device required."""
from __future__ import annotations
import argparse
import json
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


def objc_embedded_language() -> str:
    source = text("CalenorDangoLangTable.m")
    chunks = []
    for match in re.finditer(r'@"((?:\\.|[^"\\])*)"', source):
        try:
            chunks.append(json.loads('"' + match.group(1) + '"'))
        except json.JSONDecodeError as exc:
            raise AssertionError(f"invalid ObjC string escape: {exc}") from exc
    return "".join(chunks)


def smoothstep(edge0: float, edge1: float, value: float) -> float:
    t = max(0.0, min(1.0, (value - edge0) / (edge1 - edge0)))
    return t * t * (3.0 - 2.0 * t)


def source_checks() -> None:
    embedded = objc_embedded_language()
    table = {}
    for line in embedded.splitlines():
        if not line or line.startswith("#") or "\t" not in line:
            continue
        key, value = line.split("\t", 1)
        table[key] = value
    required = {
        "Home": "首页",
        "Charts": "排行榜",
        "Now Playing": "正在播放",
        "Settings": "设置",
        "Search songs...": "搜索歌曲…",
        "Recommended playlists": "推荐歌单",
    }
    for key, value in required.items():
        check(f"I18n {key}", table.get(key) == value, f"{table.get(key)!r}")
    check("I18n embedded table size", len(table) >= 450, f"entries={len(table)}")

    core = text("CalenorDangoCore.m")
    check("I18n dispatch_once", "static dispatch_once_t once" in core and "sI18nLock" in core)
    check("Text contrast secondary", "DgTextSecondary = {0.08f,0.08f,0.08f,0.78f}" in core)
    check("Text contrast tertiary", "DgTextTertiary  = {0.08f,0.08f,0.08f,0.56f}" in core)

    data = text("CalenorDangoData.m")
    check("Cover variant single-flight", "shouldDerive" in data and "[self.requested containsObject:key]" in data)
    check("Cover pending queue snapshot", "NSArray<NSDictionary *> *pend = [self.pending[plain] copy]" in data)
    check("Cover completion redraw notification", 'CalenorDangoCoverCacheDidChange' in data)
    cache_branch = data[data.index("- (UIImage *)cachedOrFetch:"):]
    check("Cache hit returns image", "return hit;" in cache_branch[: cache_branch.index("NSString *plain")])
    check("No unconditional per-hit main dispatch", "dispatch_async(dispatch_get_main_queue(), ^{ self.coverState" not in data)

    screen = text("CalenorDangoScreen.m")
    check("Single native scroll authority", "nativeScrollActive" in screen and "if (![self nativeScrollActive])" in screen)
    check("Settings independent drag", "dragByPoints:ldy" in screen)
    check("Proxy gesture disabled off native pages", "panGestureRecognizer.enabled != nativeEnabled" in screen)
    check("Cover observer invalidates signatures", "coverCacheDidChange" in screen and "self.lastSigC = 0" in screen)
    check("Glass material participates in hash", "s.materialTag" in screen and "lastMaterial" in screen)

    console = text("CalenorConsoleUI.m")
    check("HUD settings visible host", "s_musicAnchor.dangoView ?: _card" in console and "[host addSubview:ov]" in console)
    check("HUD settings close cleanup", "s_ovClearedOnExit = YES" in console)
    check("Focus console controls", all(x in console for x in ("motionFocusToggled:", "motionFocusRadiusChanged:", "motionFocusFeatherChanged:")))
    check("Performance mode preserves motion preference", "保留用户 masterEnabled 偏好" in console)

    theme = text("CalenorTheme.m")
    check("Glass follows panel resize", "fx.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight" in theme)
    check("Full system blur material", "UIBlurEffectStyleSystemThinMaterialLight" in theme)
    check("Four material opacity tokens", all(x in theme for x in ("offAlpha = 0.94", "offAlpha = 0.78", "offAlpha = 0.66", "offAlpha = 0.86")))
    check("Sidebar and bar differ", "musicBarVeilAlpha { return 0.24" in theme and "musicSidebarVeilAlpha { return 0.16" in theme)

    settings_h = text("MGSettings.h")
    settings_m = text("MGSettings.m")
    for token in ("focusEnabled", "focusRadius", "focusFeather"):
        check(f"MGSettings {token}", token in settings_h and token in settings_m)
    for key in ("motionglass.focus", "motionglass.focus_radius", "motionglass.focus_feather", "motionglass.intensity"):
        check(f"Persist {key}", key in settings_m)

    gles = text("MGGLESBlur.m")
    metal = text("MGMetalBlur.m")
    render_h = text("MGRenderState.h")
    render_m = text("MGRenderState.m")
    check("GLES no full texture realloc copy", "glCopyTexImage2D" not in gles and "glCopyTexSubImage2D" in gles)
    check("GLES adaptive low-resolution buffers", "renderbufferWidth / divisor" in gles and "MGRenderStateQualityDivisor()" in gles)
    check("GLES original-frame blend", "glBlendFuncSeparate(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA, GL_ZERO, GL_ONE)" in gles)
    check("Metal adaptive low-resolution buffers", "width / (NSUInteger)divisor" in metal and "gIntermediateQualityDivisor == divisor" in metal)
    check("Metal original-frame blend", "attachment.blendingEnabled = YES" in metal and "MTLBlendFactorOneMinusSourceAlpha" in metal)
    check("Metal composite params uploaded", "setFragmentBytes:&params" in metal)
    for backend_name, backend in (("GLES", gles), ("Metal", metal)):
        check(f"{backend_name} nine-tap kernel", "0.227027" in backend and "0.1945946" in backend)
        check(f"{backend_name} smooth focus mask", "smoothstep" in backend and "uFeather" in backend if backend_name == "GLES" else "params.feather" in backend)
        check(f"{backend_name} shared mix", "0.12 + 0.68" in backend)
    check("Focus atomically published", all(x in render_h and x in render_m for x in ("MGRenderStateFocusEnabled", "MGRenderStateFocusRadius", "MGRenderStateFocusFeather")))
    engine = text("MGBlurEngine.m")
    check("Adaptive quality atomically published", "MGRenderStateSetQualityDivisor" in render_h and "MGRenderStateQualityDivisor" in render_h and "gQualityDivisor" in render_m)
    check("Adaptive quality degrade and recover", "_qualityDivisor = 4" in engine and "_healthyFrameTime >= 10.0" in engine and "_severeFrameStrain < 2.0" in engine)

    camera_h = text("CalenorGameCameraCore.h")
    camera_c = text("CalenorGameCameraCore.c")
    welcome = text("CalenorDangoWelcome.m")
    check("Camera exports real player", "world, client, player" in camera_h and "frame.player = player" in camera_c)
    check("Welcome requires player", "frame.player != 0" in welcome and "CalenorGameCameraCopyFrame" in welcome)
    check("Welcome consecutive visible frames", "kWorldVisibleFrameRequirement = 12" in welcome and "_visibleReadyFrames++" in welcome)
    check("Welcome stable window", "kWorldEnterStableSeconds = 1.2" in welcome)
    check("Welcome pointer reset", all(x in welcome for x in ("_stablePlayer = 0", "stopWorldReadyProbe", "frame.player != _lastPlayer")))
    check("Welcome enters from right", "CGAffineTransformMakeTranslation(36.0, 0.0)" in welcome)

    auto = text("CalenorAutoClicker.m")
    check("Sustain mode holds began", "_syntheticDown && !_sustainSession" in auto and "!_syntheticDown && !_sustainSession" in auto)
    check("Sustain stop uses common release", "_sustainSession = NO" in auto and "endSyntheticTouchImmediately" in auto)
    check("Sustain cancellation fails safe", auto.count("sustainMode])") >= 2 and "持续按住必须 fail-safe" in auto)
    check("Sustain preference", 'ac_sustain_mode' in auto)
    sfx = text("CalenorUISfx.m")
    check("UI SFX first and repeated taps", "lastPlayedAt" in sfx and "now - self.lastPlayedAt < 0.04" in sfx and "if (pick == self.lastIdx) return" not in sfx)

    mod = text("CalenorMod.h")
    control = text("control")
    check("Version R19", "1.9.20-43-R19" in mod and "1.9.20.20261205R19" in mod and "Version: 1.9.20-43-R19" in control)


def algorithm_contracts() -> None:
    radius, feather = 0.14, 0.12
    check("Focus center remains clear", smoothstep(radius, radius + feather, 0.0) == 0.0)
    check("Focus outer mask reaches one", smoothstep(radius, radius + feather, radius + feather) == 1.0)
    check("Focus midpoint natural", abs(smoothstep(radius, radius + feather, radius + feather / 2.0) - 0.5) < 1e-9)

    class WelcomeModel:
        def __init__(self) -> None:
            self.frames = 0
            self.elapsed = 0.0
            self.identity = None
            self.fired = False
        def sample(self, ready: bool, identity, dt: float) -> None:
            if not ready:
                self.frames, self.elapsed, self.identity, self.fired = 0, 0.0, None, False
                return
            if identity != self.identity:
                self.frames, self.elapsed, self.identity, self.fired = 0, 0.0, identity, False
            if self.fired:
                return
            self.frames += 1
            self.elapsed += dt
            if self.frames >= 12 and self.elapsed >= 1.2:
                self.fired = True
    model = WelcomeModel()
    for _ in range(11):
        model.sample(True, (1, 2, 3), 0.1)
    check("Welcome does not fire on early frames", not model.fired)
    model.sample(True, (1, 2, 3), 0.1)
    check("Welcome fires after stable visible frames", model.fired)
    model = WelcomeModel()
    for _ in range(20):
        model.sample(True, (1, 2, 3), 0.1)
    model.sample(True, (1, 2, 4), 0.1)
    check("Welcome player change resets fired state", not model.fired and model.frames == 1)
    model.sample(False, None, 0.1)
    check("Welcome world exit resets", model.frames == 0 and model.identity is None)


def binary_checks(path: Path) -> None:
    if not path.exists():
        check("Dylib exists", False, str(path))
        return
    data = path.read_bytes()
    valid_header = len(data) >= 8
    if valid_header:
        magic, cpu = struct.unpack_from("<Ii", data, 0)
        valid_header = magic == 0xFEEDFACF and cpu == 0x0100000C
    check("Dylib thin arm64 Mach-O", valid_header, f"bytes={len(data)}")
    for key in (b"1.9.20-43-R19", b"motionglass.focus_radius", b"CalenorDangoCoverCacheDidChange"):
        check(f"Dylib embeds {key.decode()}", key in data)


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--dylib", type=Path, default=ROOT / ".theos/obj/Calenor.dylib")
    parser.add_argument("--skip-binary", action="store_true")
    args = parser.parse_args()
    source_checks()
    algorithm_contracts()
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
