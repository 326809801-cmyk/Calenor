// CalenorDangoWelcome.h — 欢迎卡分区（仅保留单一世界欢迎卡实现：进入 HUD 世界后右下角玻璃欢迎卡，随机文案 + 星簇 + 糖果柔光）。
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface CalenorDangoWelcome : NSObject
+ (instancetype)shared;

// 由主入口单点调用一次；内部按既有游戏相机链探测世界进入，不 hook 游戏类、不 makeKeyWindow。
- (void)install;

// -39 W3/W5：最近一次欢迎卡尺寸实测（自检 welcome_card_width_vs_text_width 用；未展示过=0/NO）
@property (nonatomic, assign, readonly) CGFloat lastCardWidth;
@property (nonatomic, assign, readonly) CGFloat lastCardHeight;
@property (nonatomic, assign, readonly) CGFloat lastTextWidth;
@property (nonatomic, assign, readonly) NSInteger lastLineCount;
@property (nonatomic, assign, readonly) BOOL lastCardShown;

// -40 R11：登录窗口可见性 + 登录欢迎卡实测快照（自检 v5 login_window / login_card 用）
@property (nonatomic, assign, readonly) BOOL windowCreated;       // _window 是否已创建
@property (nonatomic, assign, readonly) BOOL windowHidden;       // 创建后 _window.hidden 实测
@property (nonatomic, assign, readonly) BOOL windowSceneSet;     // _window.windowScene 是否非空
@property (nonatomic, assign, readonly) CGFloat windowLevel;     // 窗口层级实测（boot 探针取证）
@property (nonatomic, assign, readonly) CGRect windowBounds;    // 窗口 bounds 实测（pt）
@property (nonatomic, assign, readonly) NSInteger cardTriggerCount;       // 世界欢迎卡触发次数（R2 去抖取证）
@property (nonatomic, assign, readonly) BOOL lastWorldCardFxOn;    // 世界进入随机短语卡 fx.effect 非 nil 快照
@property (nonatomic, assign, readonly) CGFloat lastWorldCardVeilAlpha;
// -42 R13 P1-8：卡B 去 latch 取证（武装位/进入边沿次数/最近触发 world 指针；cleanupCard 不复位武装位）
@property (nonatomic, assign, readonly) BOOL worldCardArmed;
@property (nonatomic, assign, readonly) NSUInteger worldEnterEdgeCount;
@property (nonatomic, assign, readonly) uintptr_t lastFiredWorldPtr;
// -43 R15：就绪信号取证（player proxy 仓内不可得，字段记 unavailable/-1 哨兵；不升格硬闸门）
@property (nonatomic, assign, readonly) NSTimeInterval cameraReadyTimestamp;
@property (nonatomic, assign, readonly) NSTimeInterval playerProxyTimestamp;
@property (nonatomic, assign, readonly) BOOL playerProxyNonzero;
@property (nonatomic, assign, readonly) NSTimeInterval playerProxyToTriggerMs;
@property (nonatomic, assign, readonly) NSTimeInterval cameraReadyToTriggerMs;
@property (nonatomic, copy, readonly, nullable) NSString *playerProxyKind;
@property (nonatomic, copy, readonly, nullable) NSString *suppressReasonDetail;
// R20-P0：唯一真实 hook 信号取证
@property (nonatomic, copy, readonly, nullable) NSString *worldEntrySignal;
// F2：触发来源取证（hud_screen_hook / namespace_hook / world_composite / no_confirmed_signal）
@property (nonatomic, copy, readonly, nullable) NSString *welcomeTriggerSource;
@property (nonatomic, copy, readonly, nullable) NSString *currentScreenName;
@property (nonatomic, assign, readonly) BOOL screenHookInstalled;
@property (nonatomic, assign, readonly) BOOL namespaceHookInstalled;
@property (nonatomic, assign, readonly) BOOL substrateAvailable;
@property (nonatomic, copy, readonly, nullable) NSString *resolvedCandidate;
@property (nonatomic, assign, readonly) NSTimeInterval welcomeTotalLifetimeS;   // 整体生命周期（含淡入淡出）= 5.0s
@property (nonatomic, assign, readonly) NSTimeInterval welcomeHudGateDelayS;     // HUD 屏幕激活后延迟 = 0.25s
// 修复轮：探针/粒子开销取证
@property (nonatomic, assign, readonly) double welcomeProbeHzCurrent;        // 世界就绪探针当前节拍（Hz）
@property (nonatomic, assign, readonly) BOOL welcomeIdleTickPaused;         // 释放后空闲：入口定时器已暂停
@property (nonatomic, assign, readonly) BOOL welcomeEntryTimerActive;    // 入口轮询定时器是否在跑
@property (nonatomic, assign, readonly) NSUInteger welcomeParticleAllocPerFrame; // 弹卡期每帧粒子分配（0=一次性建层）
@property (nonatomic, assign, readonly) NSUInteger welcomeParticleCountOneShot;  // 一次性建层粒子总数
// P0 单实现 / 屏幕生命周期 / 可见性取证
@property (nonatomic, assign, readonly) NSUInteger welcomeImplCount;          // 实际启用的欢迎卡实现数（=1）
@property (nonatomic, copy, readonly, nullable) NSString *welcomeTriggerScreen;  // 触发时当前屏幕名
@property (nonatomic, copy, readonly, nullable) NSString *welcomeTargetJsonScreen; // 目标 JSON 屏幕（仅门控，非内嵌）
@property (nonatomic, assign, readonly) BOOL welcomeJsonEmbedded;            // 0=UIKit 覆盖层，未写进 JSON UI
@property (nonatomic, copy, readonly, nullable) NSString *welcomeVisibleState; // hidden/entering/held/leaving/cancelled/released
@property (nonatomic, assign, readonly) NSTimeInterval welcomeHoldSeconds;  // 停留时长 = 4.05s（0.45 淡入 + 4.05 停留 + 0.5 淡出 = 5.0s）
@property (nonatomic, assign, readonly) NSInteger welcomeActualHoldMs;       // 实测停留毫秒（淡入完成→淡出开始），未走完=-1
@property (nonatomic, assign, readonly) NSUInteger welcomeActiveImplCount; // 在跑实现数 =1（单实例）
@property (nonatomic, copy, readonly, nullable) NSString *welcomeCancelReason; // 仅 background（锁定后唯一提前收尾路径）
@property (nonatomic, copy, readonly, nullable) NSString *welcomeGateState;  // waiting_world_signal/hud_screen_visible/composite_active/held
// F3 世界内复合信号取证（渲染心跳活跃 + 视角真实转动：相机增量 / MG 触摸旋转 latch；心跳常驻，无模糊 master 门控）
@property (nonatomic, assign, readonly) BOOL welcomeRenderHeartbeatSeen;
@property (nonatomic, assign, readonly) BOOL welcomeTouchRotationSeen;
@property (nonatomic, assign, readonly) BOOL welcomeCameraMovedOnce;
// R20：欢迎卡释放/玻璃风格/文案池取证（自检 welcome_card_released / welcome_card_glass / welcome_quote_* 用）
@property (nonatomic, assign, readonly) BOOL worldCardVisible;
@property (nonatomic, assign, readonly) NSInteger residualEffectViewCount;
@property (nonatomic, copy, readonly, nullable) NSString *lastWorldCardGlassStyle;
@property (nonatomic, assign, readonly) NSUInteger welcomeQuoteCount;
@property (nonatomic, assign, readonly) NSInteger welcomeQuoteRepeatDistance;
@property (nonatomic, copy, readonly, nullable) NSString *welcomeQuotePoolMode;
@end

NS_ASSUME_NONNULL_END
