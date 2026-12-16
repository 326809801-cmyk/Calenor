// CalenorDangoScreen.h — Dango 1:1 音乐面板宿主（iPad 横屏专用；手机/竖屏分支不使用）
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// 全屏覆盖视图：源码 MusicScreen 的 iOS 宿主（分层命令式绘制 + 触控映射 + 输入桥接）
@class DgScreen;
@interface CalenorDangoMusicView : UIView
@property (nonatomic, strong, readonly) UIView *bgView; // -37 J17 自检 bg 上屏标志
@property (nonatomic, strong, readonly) NSMutableArray *glassPoolB; // -38 V2 自检底栏 veil
- (void)updateBgLayer:(CGRect)win; // -37 F2/F3：背景静态层更新（cover|尺寸 缓存键）
- (NSArray<NSString *> *)debugLayerOrder; // -37 J17：自检层序
@property (nonatomic, strong, readonly) DgScreen *screen; // -36 自检读取
@property (nonatomic, strong, readonly) NSMutableArray *glassPoolA; // -36 自检 veil 实测
- (NSDictionary *)perfSnapshot; // -36 自检 perf 均值
- (NSDictionary *)scrollPerfSnapshot; // -43 R20：滚动会话/绘制耗时子字典
// -42 R13 A2：返回键命中裁决取证（back_hit）
@property (nonatomic, readonly) BOOL backHitSampled, backHitBoxInside, backHitActionNonNull, backHitInvoked;
@property (nonatomic, copy, readonly) NSString *backHitWinnerKey;
@property (nonatomic, readonly) NSInteger backHitWinnerIndex;
@property (nonatomic, readonly) CGFloat backHitMx, backHitMy;
@property (nonatomic, copy, nullable) void (^onClose)(void);
- (void)openPanelSettings; // -35 A25：HUD「音乐面板设置」行入口（内部前置校验+降级）
// R25 需求2：返回/切页转场开始前调用。立刻停掉绘制循环、隐藏并从窗口摘下本视图，
// 避免「旧音乐面板还挂在 window 上、新页面同时淡入」造成两层内容叠在一起（穿模）与转场卡顿。
- (void)prepareForTeardown;
@end

// 控制台音乐页锚点：占据页面容器，负责把全屏面板挂到控制台所在 window；
// 锚点被控制台移除/重建时自动撤下面板（保持手机与 iPad 竖屏分支不变）。
@interface CalenorDangoPageAnchor : UIView
@property (nonatomic, copy, nullable) void (^onBackToConsole)(void);
@property (nonatomic, copy, nullable) void (^onOpenHudSettings)(void); // -35 A25：透传宿主 HUD 设置入口
@property (nonatomic, strong, nullable, readonly) CalenorDangoMusicView *dangoView;
// 【用户覆盖项②】控制台卡片视图：音乐面板窗口 frame 与其同源（共用同一 frame 源）
@property (nonatomic, weak, nullable) UIView *cardView;
// R25 需求2：控制台开始切页/返回时调用 —— 立刻撤下全屏音乐面板，不等锚点 dealloc。
- (void)teardownForPageTransition;
@end

NS_ASSUME_NONNULL_END