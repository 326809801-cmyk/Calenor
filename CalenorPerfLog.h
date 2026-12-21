// CalenorPerfLog.h — r6 性能运行日志 v2：纯性能开销数据 + 开销定位。
// 两条通道：
//   汇总行（10 秒一行）：FPS/掉帧/主线程 hang 次数/sendEvent 分桶/连点提交耗时/状态推送次数/
//                       内存驻留与增量/当时特效开关快照（雪·毛玻璃·性能模式·歌词·连点器）
//   事件行（即时）：慢段（>1ms 的模块段：歌词换行/3D帧/黑胶刷新/飘雪帧…，同名 1 秒去重）
//                   主线程 HANG（>100ms，附特效快照）
// 开关默认关；所有记录点在关闭时 early-return，热路径零成本。
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface CalenorPerfLog : NSObject <NSCacheDelegate>
+ (instancetype)shared;
+ (void)setEnabled:(BOOL)on;          // 开=启动采样（幂等）；关=停止并写尾行
+ (BOOL)isEnabled;
- (void)recordSendEventCost:(NSTimeInterval)seconds;  // CPS HUD sendEvent 旁路耗时（分桶）
- (void)recordClickSubmitCost:(NSTimeInterval)seconds; // 连点合成提交耗时（按下→提交返回）
- (void)recordSlowSegment:(const char *)name ms:(double)ms; // 慢段事件（name 传 C 字面量，>1ms 记行）
+ (void)markSlow:(const char *)name from:(CFTimeInterval)t0; // 便捷入口：内部算耗时+判阈值+判开关
+ (void)noteEnginePush;               // CalenorPlayerEngine pushState 计数（汇总行输出 次/10s）

// r8.1 L1/L2：模块 scope 账本与挂起窗重建。关闭时全部 early-return，热路径只读静态 BOOL。
typedef NS_ENUM(NSInteger, CalenorPerfModule) {
    CalenorPerfModulePanel = 0,
    CalenorPerfModuleLyrics,
    CalenorPerfModuleHUD,
    CalenorPerfModuleIsland,
    CalenorPerfModuleGlass,
    CalenorPerfModuleCover,
    CalenorPerfModuleCache,
    CalenorPerfModuleInput,
    CalenorPerfModuleRotation,
    CalenorPerfModulePush,
    CalenorPerfModuleKVO
};

void CalenorPerfScopeEnter(CalenorPerfModule module, const char *name);
void CalenorPerfScopeExit(CalenorPerfModule module, const char *name);
void CalenorPerfRecordCacheEvent(BOOL hit, const char *source);
void CalenorPerfRecordImageDecodeBytes(double bytes);
void CalenorPerfRecordPoolDrain(void);
void CalenorPerfRecordLayerWrite(const char *name);
void CalenorPerfRecordShadow(const char *name);
void CalenorPerfRecordRasterize(const char *name);
void CalenorPerfRecordDisplayLink(const char *name);
void CalenorPerfRecordCacheEviction(void);
void CalenorPerfNoteEnvironment(const char *state, const char *sourceStatus);

+ (NSString *)logFilePath;            // 沙盒 Documents/yx_perf.log
+ (void)resetLogFileHandle;           // r12：清空/删除日志后必须调用，复位常驻写句柄

// ===== R32 面板性能自采样（独立于 yx_perf.log 的 1s 滚动窗口账本）=====
// 开关由滚动/点击/切页活动自动拉起：活动开始即采，停止活动 0.5s 后自动关；
// 关闭路径只做一条静态 BOOL 读 + ret，不触碰任何缓冲；统计量全部预分配标量，
// 字符串格式化只在窗口快照（1s tick / 自动停）时发生，热路径零分配。
typedef NS_ENUM(NSInteger, CalenorPanelPerfTag) {
    CalenorPanelPerfTagCellBuild = 0,
    CalenorPanelPerfTagGlassApply,
    CalenorPanelPerfTagGlassHealthy,
    CalenorPanelPerfTagGlassSignature,
    CalenorPanelPerfTagChromeRefresh,
    CalenorPanelPerfTagShadowSignature,
    CalenorPanelPerfTagReloadData,
    CalenorPanelPerfTagLayoutIfNeeded,
    CalenorPanelPerfTagCoverDecode,
    CalenorPanelPerfTagCoverDerive,
    CalenorPanelPerfTagRowRender,
    CalenorPanelPerfTagGridCell,
    CalenorPanelPerfTagClickRoute,
    CalenorPanelPerfTagPageSwitch,
    CalenorPanelPerfTagSwitchTotal,  // R32 PanelPerf3：一次切换动作总耗时（点击→页面稳定）
    CalenorPanelPerfTagPageBuild,    // R32 PanelPerf3：页面 / 列表构建段
    CalenorPanelPerfTagFrameDone,     // R32 PanelPerf3：单帧绘制完成（仅采样窗口内有效）
    // P0-3 细粒度桩：路由/动作/页面准备 与 帧布局/帧提交 两段拆分
    CalenorPanelPerfTagRouteResolve, // 命中裁决与分发（点击坐标→命中表裁决 winner）
    CalenorPanelPerfTagRouteAction,   // 命中动作闭包执行（hit.action()）
    CalenorPanelPerfTagPagePrepare,   // 页面状态/焦点/过滤准备
    CalenorPanelPerfTagFrameLayout,   // 帧布局：prepareFrame + 输入同步 + 代理滚动
    CalenorPanelPerfTagFrameCommit,   // 帧提交：签名失效 + 内容/底栏重绘 + 背景层
    // 面板深挖分段：歌单网格 cell 拆段 + 页面缓存 / 宿主显示 / 音量拖动
    CalenorPanelPerfTagGridCoverFetch,   // gridCell：封面取图 / 派生等待
    CalenorPanelPerfTagGridCoverDraw,    // gridCell：drawCover 绘制
    CalenorPanelPerfTagGridTextWrap,     // gridCell：标题换行（wrap 查询）
    CalenorPanelPerfTagGridPlaceholder,  // gridCell：三态占位绘制
    CalenorPanelPerfTagPageCacheHit,     // 页面缓存命中
    CalenorPanelPerfTagPageCacheMiss,    // 页面缓存未命中
    CalenorPanelPerfTagHostShowForce,    // 宿主强制显示 / 补帧
    CalenorPanelPerfTagVolumeDrag,       // 音量滑块拖动
    CalenorPanelPerfTagCount
};

void CalenorPanelPerfActivityBegin(void);                       // 滚动/点击/切页活动开始（幂等，重置闲时计时）
void CalenorPanelPerfActivityEnd(void);                         // 活动结束（重置 0.5s 闲时自动关计时）
void CalenorPanelPerfScopeEnter(CalenorPanelPerfTag tag);       // 进入热点段（采样关：早退零开销）
void CalenorPanelPerfScopeExit(CalenorPanelPerfTag tag);        // 离开热点段
+ (NSString *)panelPerfFilePath;                                 // CalenorLogs/calenor_panel_perf.txt
+ (NSString *)panelPerfReportText;                                // 读取最新 Top10 快照文本（无记录返回占位）

// R32 PanelPerf4：常开环形事件流水（不依赖滚动/点击触发），记录开关落 config `panel_perf_record_on`，默认开。
+ (BOOL)panelPerfRecordOn;                                        // 记录开关状态（默认 YES）
+ (void)setPanelPerfRecordOn:(BOOL)on;                            // 切换记录开关并落 config
// R32 判决性对照实验：一次性短路全部诊断开销（6 子系统计时 / 触摸 7 阶段 / 玻璃健康计数 /
// 环形流水 / 死停看门狗 / 5s 落盘）。面板打开时读一次配置 `panel_diag_all_off` 进静态快照，
// 热路径各入口只读该 BOOL，不每帧碰配置字典；为 YES 时上述链路全部早退。
+ (void)refreshDiagSnapshot;
+ (void)panelPerfMarkRecentStall;                                 // 把最近 3 秒环形缓冲原样落盘为带时间戳的独立段
+ (NSString *)panelPerfSelfTestReport;                           // 包内自查：模拟打点 + 读回，校验环形缓冲/间隙链路自洽

// P0-3 主线程心跳看门狗：主线程每 runloop 迭代/每帧调一次 beat（原子自增，关记录静态 BOOL 早退）；
// 独立看门狗线程每 10ms 比对心跳，停滞 ≥50ms 记一次真死停（起止时间 + 前后打点标签）。
void CalenorPerfHeartbeatBeat(void);

// ===== DeepDiag 全量深诊套件（关闭=静态 BOOL 早退；落盘/排序/格式化全部隔离出帧路径）=====
// 子系统预算：6 子系统每段 Begin/End 计时，1s 聚合计数/avg/max，不进帧路径。
typedef NS_ENUM(NSInteger, CalenorPerfSubsys) {
    CalenorPerfSubsysGlass = 0,
    CalenorPerfSubsysOutline,
    CalenorPerfSubsysHook,
    CalenorPerfSubsysBlur,
    CalenorPerfSubsysHUD,
    CalenorPerfSubsysSampler,
    CalenorPerfSubsysCount
};
void CalenorPerfSubsysBegin(CalenorPerfSubsys subsys);
void CalenorPerfSubsysEnd(CalenorPerfSubsys subsys);

void CalenorPerfFrameMs(double ms);                       // 帧时长上报（五桶直方图 + 卡帧占比）
void CalenorPerfTouchStage(int stage);                    // 触摸全链路阶段标记（0=began 1=hitTest 2=route 3=rebuild 4=layout 5=draw 6=commit）
void CalenorPerfScrollCellNew(void);                      // 滚动：新建 cell 计数
void CalenorPerfScrollCellReuse(void);                    // 滚动：复用 cell 计数
void CalenorPerfScrollFrameMs(double ms);                  // 滚动：滚动期最大单帧耗时
void CalenorPerfNoteFishhook(void);                       // 鱼钩判定计数
void CalenorPerfNoteOutline(void);                        // 轮廓绘制计数
void CalenorPerfNoteGlassCooldown(void);                  // 玻璃冷却命中计数
void CalenorPerfNoteGlassGiveup(void);                    // 玻璃 giveup 终态计数
void CalenorPerfNoteGlassHealthFail(void);                // 玻璃健康检查失败计数

// ===== R66：液态玻璃深度账单 + 面板/控制台区域开销 + 面板内帧率 =====
// 目标：不只看到「glass 慢」，还要看到慢在哪一相（创建/赋值/蒙版层/阴影/静态收尾/健康检查/同步）、
// 哪一类材质（主面板/侧栏/选中/底栏/设置块/音乐槽/启动页）以及原生折射面积。
typedef NS_ENUM(NSInteger, CalenorGlassPhase) {
    CalenorGlassPhaseSignature = 0,   // 签名计算/比对
    CalenorGlassPhaseEffectLookup,    // 取原生/回退 UIVisualEffect（含缓存命中）
    CalenorGlassPhaseEffectAssign,    // fx.effect = ...
    CalenorGlassPhaseLayers,          // 圆角/veil/顶高光/描边写入
    CalenorGlassPhaseChrome,          // refreshChrome 总耗时（阴影/高光/路径）
    CalenorGlassPhaseLiquidFinish,    // 静态液态收尾层（gloss/内阴影/specular 边）
    CalenorGlassPhaseHealth,          // 健康挂载检查
    CalenorGlassPhaseOffPath,         // 玻璃关闭实底路径
    CalenorGlassPhaseDangoSync,       // 音乐面板槽位同步（syncGlass）
    CalenorGlassPhaseLaunchCreate,    // 启动页 CLNGlassView/TextView 创建
    CalenorGlassPhaseCount
};
typedef NS_ENUM(NSInteger, CalenorGlassSurfaceKind) {
    CalenorGlassNative = 0,           // 原生 UIGlassEffect Clear
    CalenorGlassBlurFallback = 1,     // UIBlurEffect 回退
    CalenorGlassOff = 2               // 无实时模糊/关闭
};
// material: 0 Standard / 1 Sidebar / 2 Selection / 3 Bar / 4 SettingsBlock / 5 DangoSlot / 6 Launch / 7 Other
void CalenorPerfGlassRecord(int phase, int material, int kind, double ms, double w, double h);
void CalenorPerfGlassSurface(int material, int kind, double areaPt2, int layers);

typedef NS_ENUM(NSInteger, CalenorPerfArea) {
    CalenorPerfAreaConsolePage = 0,   // 主页控制台：单页构建 rebuildPage/buildPage
    CalenorPerfAreaConsoleChrome,     // 主页控制台：nav/标题/chrome 重建
    CalenorPerfAreaConsoleSync,       // 主页控制台：syncFromConfig/整页重建
    CalenorPerfAreaMenuShow,          // 控制台面板 show/卡片/视觉恢复
    CalenorPerfAreaMenuCard,          // 面板卡片 frame/chrome 重排
    CalenorPerfAreaMenuVisual,        // 面板玻璃/背景视觉恢复
    CalenorPerfAreaMusicShow,         // 音乐面板 show/tab 切换总耗时
    CalenorPerfAreaMusicTab,          // 音乐面板单页构建
    CalenorPerfAreaDangoGlassSync,    // 音乐面板槽位同步（与玻璃阶段互补）
    CalenorPerfAreaHUDOverlay,        // HUD 设置浮层开/关/构建
    CalenorPerfAreaLaunchReveal,      // 启动页点击铺开/退场段
    CalenorPerfAreaChartsBuild, CalenorPerfAreaChartsText, CalenorPerfAreaCoverDecode,
    CalenorPerfAreaChartsGlass, CalenorPerfAreaGridText, CalenorPerfAreaUIKitDraw,
    CalenorPerfAreaCount
};
void CalenorPerfAreaRecord(int area, const char *label, double ms);
// 面板可见性：用于分离「游戏内」与「面板打开期间」的 FPS/掉帧/最大帧
void CalenorPerfPanelVisible(int area, BOOL visible);


// R34 交互→重绘黑匣子：抓“点了选项但没触发重绘/首帧延迟大”的漏刷问题。
void CalenorPerfUiAction(const char *name, int linkPaused, int sigChanged);
void CalenorPerfUiPaintNow(int forced);
// R107：音量拖动会话（帧耗时 / UI 值 vs 引擎值 / 音频写入耗时），供「音量跟手」验收取证。
void CalenorPerfVolumeDragBegin(void);
void CalenorPerfVolumeDragEnd(void);
void CalenorPerfVolumeDragFrame(double frameMs, float uiVol, float engVol);
void CalenorPerfVolumeAudioWrite(double ms);
// R34 真实绘制遍耗时（drawRect 内 pass1/pass2，补 frameTick 外绘制耗时盲区）。
void CalenorPerfDrawPass(int pass, double ms);

+ (NSString *)panelPerfHealthReport;                       // 一键体检快照（窗口/层级/约束/玻璃/鱼钩/轮廓/内存）

// B：清空面板诊断记录——清内存环形缓冲/账本/直方图/死停/各计数台账，并删除 CalenorLogs 下相关落盘文件。
// 不动记录开关与看门狗定时器；仅在用户从面板「清空记录」确认后调用，不在热路径。
+ (void)clearAllRecords;
@end

// r16：sendEvent 桩热路径用的 C 级开关快照（纯内存读，不走 dispatch_once/单例/字典）。
// 旧实现每个触摸事件都要 CalenorLogEnabled() → 单例 + 配置字典读，是"不跟手"的软件侧放大器之一。
// __attribute__((visibility("hidden")))：仅供本 dylib 内部跨编译单元调用，
// 不进导出符号表（保证与 r15 的 115 项公开 ABI 逐项一致）。
__attribute__((visibility("hidden"))) BOOL CalenorPerfLogIsOn(void);

NS_ASSUME_NONNULL_END
