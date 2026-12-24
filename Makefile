# 基础配置
# 用户提供的 minecraftpe 为单一 arm64；不再输出工具链警告的 arm64e 切片。
ARCHS = arm64
TARGET = iphone:clang:latest:14.0
INSTALL_TARGET_PROCESSES = Yant Packs

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = Calenor
# [r6-build] Linux 交叉 clang19 关闭 clang modules（该工具链下 SDK modulemap 构建失败；非模块编译产物等价）
Calenor_USE_MODULES = 0
# v1.1.1-hotfix：应用户要求移除 CalenorMusicPanel.m（右侧音乐悬浮窗废弃、实机反馈关不掉）；源文件移至 ../deprecated_src/ 留存可恢复，后续在线音乐重构重做。
# v1.1.2-diag：hotfix 源码复制到 build_v5_diag 构建；仅加触控诊断页/一次性隐藏球实验/删 CPS 校准按钮，编译标识与产物名不变。
# v1.2.0-ui-preview.1（本目录 build_ui_preview）：新增 CalenorTheme（设计Token/液态玻璃四档）、CalenorConsoleUI（五页内容层）、
# CalenorVisualFX（实现 CalenorOverlay.h 预留的 CalenorVisualFXCenter/CalenorColorFromHex：全屏柔光飘雪+全屏浅白毛玻璃，穿透、默认关、关闭释放）。
# v1.2.0-ui-preview.2：新增 CalenorIslandHUD（灵动岛液态玻璃预览：分离双胶囊/整体胶囊、穿透、关闭释放）；
# CalenorTheme 加玻璃强度/紫色预设/转场开关；CalenorCPSHUD 精确模式；CalenorFPSHUD 看门狗；CalenorMenuPanel 音乐模式大面板。
# v1.3.0-m1：新增 CalenorMusicAuth（M1 登录会话包：官方登录页承接扫码/短信/滑块、MUSIC_U 检测、
# 凭证仅存 Keychain、退出清除、冷启恢复、/api/nuser/account/get 读真实昵称与会员）。
# 不再链接 Metal/MetalKit，不再使用静态截屏纹理冒充液态玻璃。
# r8：旧 2.5D CalenorSpatialLyrics 已从交付源码移除；PlaybackStore 歌词上下文与 NemApi 私人FM/漫游/电台播客保留。
# [B-merge] CalenorLaunch 1.2.0 启动动画（纯 ObjC，无 Swift）：CLN* 并入主 dylib。
Calenor_FILES = CalenorAttackParticles.m CalenorKillTrigger.m CalenorClientVAN.m CalenorDiag.m CalenorKillFX.m CalenorKillFXOverlay.m CalenorVolumeFog.m CalenorInvisESP.m CalenorResourceInjector.m CalenorVANRedirect.m CalenorResourceInjectorView.m CLNSources/CLNConfig.m CLNSources/CLNGlassBridge.m CLNSources/CLNResources.m CLNSources/CLNGlassView.m CLNSources/CLNGlassTextView.m CLNSources/CLNVideoView.m CLNSources/CLNLaunchController.m CLNSources/CLNLaunch.m CLNSources/CLNLaunchMain.m CLNSources/CLNLog.m Calenor.m CalenorBuildInfo.m CalenorCrashDump.m CalenorConfig.m CalenorOverlay.m CalenorFPSHUD.m CalenorCPSHUD.m CalenorMenuPanel.m CalenorTheme.m CalenorConsoleUI.m CalenorAutoClicker.m CalenorInputInjector.m CalenorVisualFX.m CalenorIslandHUD.m CalenorMusicAuth.m CalenorNemCrypto.m CalenorNemApi.m CalenorPlaybackStore.m CalenorPlayerEngine.m CalenorAudioDSP.m CalenorMusicWorkbench.m CalenorChatLyrics.m CalenorLyricMode.m CalenorVinylPlayerPopup.m CalenorUISfx.m CalenorFontManager.m CalenorFontData.m CalenorPerfLog.m CalenorLayerHost.m CalenorTouchDiag.m CalenorEnvironmentProbe.m CalenorGameCameraCore.c CalenorGameCamera.m CalenorWLGeometry.m CalenorWLTextView.m CalenorWorldLyrics.m CalenorLyricSettingsView.m CalenorEasing.m CalenorWorldLyricsModel.m CalenorLyricManager.m CalenorDangoCore.m CalenorDangoData.m CalenorDangoScreen.m CalenorDangoSidebar.m CalenorDangoBar.m CalenorDangoTracks.m CalenorDangoSettings.m CalenorDangoDialogs.m CalenorDangoLangTable.m CalenorDangoWelcome.m CalenorDangoSelfCheck.m CalenorSelectionOutline.m MGSettings.m MGTouchMotionSource.m MGRenderState.m MGBlurEngine.m MGGLESBlur.m MGMetalBlur.m CalenorNeteaseLoginView.m FHCommon.m FHGameHook.m FHLog.m FHEntry.m FHStatusStub.m FHDiag.m QuickChatButton.mm QuickChatItem.mm QuickChatManager.mm QuickChatOverlay.mm QuickChatPanel.mm QuickChatSender.mm
# Dango 转译：ui.hits 命中表每帧重建（prepareFrame removeAllObjects），hit 块捕获 self 为瞬态引用，
# 与源码 Kotlin 捕获 this 生命周期等价；-Werror 下该误报会阻断编译，按架构事实对该单文件关闭此单项警告（不改任何行为）。
# 其余文件恢复 -Warc-retain-cycles 告警可见性，不再全局静音。
Calenor_CFLAGS = -fobjc-arc -DGLES_SILENCE_DEPRECATION -ICLNSources -Wno-gnu-folding-constant
CalenorDangoCore.m_CFLAGS = -Wno-arc-retain-cycles
# Dango 转译统一：ui.hits 命中表每帧 prepareFrame removeAllObjects 重建，addHit 块捕获 self 为瞬态引用
#（与源码 Kotlin 捕获 this 生命周期等价），非 retain cycle；-Werror 下该误报会阻断编译，
# 故所有含 addHit 的 Dango 文件单文件关闭此单项警告（不改任何行为）。其余文件保持 -Warc-retain-cycles 可见性。
CalenorDangoBar.m_CFLAGS = -Wno-arc-retain-cycles
CalenorDangoDialogs.m_CFLAGS = -Wno-arc-retain-cycles
CalenorDangoScreen.m_CFLAGS = -Wno-arc-retain-cycles
CalenorDangoSettings.m_CFLAGS = -Wno-arc-retain-cycles
CalenorDangoSidebar.m_CFLAGS = -Wno-arc-retain-cycles
CalenorDangoTracks.m_CFLAGS = -Wno-arc-retain-cycles
# [B-merge] 视频/字体 -sectcreate 内嵌 __CLN 段（getsectiondata 运行时取，沙箱可读）；段只读。
# R71：内置 3 段高清启动视频与封面预览全部内嵌 __CLN 段——外部安装目录在 App 沙箱里不可读时，
# 也会从内嵌数据落到 App 缓存目录播放（这才是“自带视频切不了、封面看不见、只有本地视频能切”的根因）。
Calenor_LDFLAGS = -lz -Wl,-sectcreate,__CLN,__video,CalenorLaunch.bundle/calenor_launch.mov -Wl,-sectcreate,__CLN,__video1,Calenor_resources/LaunchVideos/launch_01.mp4 -Wl,-sectcreate,__CLN,__video2,Calenor_resources/LaunchVideos/launch_02.mp4 -Wl,-sectcreate,__CLN,__video3,Calenor_resources/LaunchVideos/launch_03.mp4 -Wl,-sectcreate,__CLN,__prev1,Calenor_resources/LaunchVideos/launch_01_preview.jpg -Wl,-sectcreate,__CLN,__prev2,Calenor_resources/LaunchVideos/launch_02_preview.jpg -Wl,-sectcreate,__CLN,__prev3,Calenor_resources/LaunchVideos/launch_03_preview.jpg -Wl,-sectcreate,__CLN,__font1,CalenorLaunch.bundle/CalenorSerif-Black.ttf -Wl,-sectcreate,__CLN,__font2,CalenorLaunch.bundle/CalenorLabel-SemiBold.otf -Wl,-segprot,__CLN,r--,r--
Calenor_CODESIGN_FLAGS = -Sentitlements.plist # [修复-BUILD] 保留交接包私有 API 所需 entitlement 配置
Calenor_FRAMEWORKS = UIKit QuartzCore AVFoundation WebKit Security MediaToolbox MediaPlayer PhotosUI CoreText CoreGraphics CoreMedia CoreFoundation ImageIO CoreImage OpenGLES Metal UniformTypeIdentifiers

# r7：CalenorLayerHost —— 2D/3D 歌词共享承载窗（同层合并，减少一个全屏透明窗与一条事件路由链）
# r6：附带字体随 deb 安装到 /Library/MobileSubstrate/DynamicLibraries/CalenorFonts/（懒注册，不进 dylib）
after-stage::
	$(ECHO_NOTHING)mkdir -p "$(THEOS_STAGING_DIR)/Library/MobileSubstrate/DynamicLibraries/CalenorFonts"$(ECHO_END)
	$(ECHO_NOTHING)cp Calenor_resources/CalenorFonts/*.ttf "$(THEOS_STAGING_DIR)/Library/MobileSubstrate/DynamicLibraries/CalenorFonts/"$(ECHO_END)
	$(ECHO_NOTHING)mkdir -p "$(THEOS_STAGING_DIR)/Library/MobileSubstrate/DynamicLibraries/CalenorDangoLang"$(ECHO_END)
	$(ECHO_NOTHING)cp Calenor_resources/DangoLang/zh_cn.tsv "$(THEOS_STAGING_DIR)/Library/MobileSubstrate/DynamicLibraries/CalenorDangoLang/"$(ECHO_END)
# R58：随 deb 安装 3 段高清启动视频（原始 MP4 字节直拷，不转码、不压缩；dylib 不膨胀）
	$(ECHO_NOTHING)mkdir -p "$(THEOS_STAGING_DIR)/Library/MobileSubstrate/DynamicLibraries/CalenorLaunchVideos"$(ECHO_END)
	$(ECHO_NOTHING)cp Calenor_resources/LaunchVideos/*.mp4 Calenor_resources/LaunchVideos/*_preview.jpg "$(THEOS_STAGING_DIR)/Library/MobileSubstrate/DynamicLibraries/CalenorLaunchVideos/"$(ECHO_END)

# r6：云盘挂载 umask 全 0777——dm.pl 拒收 DEBIAN 目录 777 权限，打包前统一修正
before-package::
	@find "$(THEOS_STAGING_DIR)" -type d -exec chmod 0755 {} \; 2>/dev/null || true
	@find "$(THEOS_STAGING_DIR)" -type f -exec chmod 0644 {} \; 2>/dev/null || true

include $(THEOS_MAKE_PATH)/tweak.mk
