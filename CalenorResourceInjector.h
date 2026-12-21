// CalenorResourceInjector.h — 资源注入引擎（从 YX_Tools 适配进 Calenor）。
// 只做文件/队列/注入逻辑，不带独立窗口、悬浮球、日期锁或自定义面板背景；
// 所有可能写游戏目录的动作都先备份到 Documents/CalenorResInjectorBackups/<时间戳>/。
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSString * const CalenorResourceInjectorQueueDidChangeNotification;

@interface CalenorResourceInjector : NSObject

+ (instancetype)shared;

#pragma mark - 路径探测（运行时，禁止写死版本目录）

- (NSString *)documentsPath;
- (NSString *)gameDataRoot;
/// 运行时扫描 Library/games/com.netease/resource_packs 下带 pack_manifest.json 的目录；
/// 优先 FirstPatch/texture 基础包，其次版本号更高/更新时间更近的。找不到返回 nil。
- (nullable NSString *)detectedResourcePackDir;
/// R139：VAN 切换器复用压缩包解包/资源包根探测。
- (nullable NSString *)extractVANArchiveAtPath:(NSString *)zipPath error:(NSError **)error;
- (nullable NSString *)findVANPackRootInDirectory:(NSString *)dir;
- (BOOL)looksLikeVANPackRoot:(NSString *)dir;
- (NSArray<NSString *> *)resourcePackCandidates;
/// 用户手动切换目标目录（传 nil 恢复自动探测）；会持久化到 NSUserDefaults。
- (void)setPreferredResourcePackDir:(nullable NSString *)dir;
/// 在全部候选基础包目录间循环切换目标，返回新目标（无候选返回 nil）。
- (nullable NSString *)cyclePreferredResourcePackDir;
- (NSString *)ecPluginTargetDir;
- (nullable NSString *)bijidaoPluginTargetDir;
- (NSString *)skinRecordsDir;
- (NSString *)skinPacksDestDir;

#pragma mark - 扫描 Documents 目录

/// @c {name, path, iconPath?}
- (NSArray<NSDictionary<NSString *, id> *> *)scanResourcePacks;
- (NSArray<NSString *> *)scanPluginNames;
/// @c {name, path, isZip, previewPath?}
- (NSArray<NSDictionary<NSString *, id> *> *)scanSkins;
/// 游戏内皮肤记录槽位：@c {jsonPath, displayName}
- (NSArray<NSDictionary<NSString *, NSString *> *> *)skinSlots;

#pragma mark - 队列（沿用原 YX_Tools 的 NSUserDefaults 键，旧队列可继承）

- (NSArray<NSString *> *)resourceQueueNames;
- (NSArray<NSString *> *)resourceQueuePaths;
- (BOOL)addResourcePackToQueue:(NSString *)name path:(NSString *)path;
- (void)removeResourcePackFromQueueAtIndex:(NSUInteger)index;
- (void)clearResourceQueue;
/// R118：一键还原所有历史注入/缓存清理备份（含旧版本遗留备份），恢复原版文件；返回 {ok,success,fail,message}
- (NSDictionary<NSString *, id> *)restoreAllInjections;
/// R123：用安装包内置 vanilla+oreui 覆盖当前目标并清理已知注入新增文件（恢复原版资源）
- (NSDictionary<NSString *, id> *)restoreOriginalVanillaResources;
/// R125：插件内置开关——把原版 selection_box 材质/着色器覆写成青色，保留原版 3D 形状+深度；off 时恢复。
- (NSDictionary<NSString *, id> *)applyCyanSelectionOverrideEnabled:(BOOL)enabled colorHex:(nullable NSString *)hex;
/// R117：自动把 MCPacks 里所有资源包纳入优先队列；首次按自动评分从低到高排序（数组末位最高优先级）。
- (void)syncResourceQueueWithScannedPacks;
/// R117：手动调整优先级（队列数组 0=最低，末位=最高）。
- (void)moveResourceQueueItemFromIndex:(NSInteger)from toIndex:(NSInteger)to;
/// R117：获取资源包封面图标路径（文件夹取 pack_icon，压缩包自动提取并缓存）。
- (nullable NSString *)coverIconPathForPackPath:(NSString *)path;

- (NSArray<NSString *> *)pluginQueueNames;
- (NSArray<NSString *> *)pluginQueuePaths;
- (BOOL)addPluginToQueue:(NSString *)name path:(NSString *)path;
- (void)removePluginFromQueueAtIndex:(NSUInteger)index;
- (void)clearPluginQueue;

#pragma mark - 执行动作（同步文件操作；UI 侧放后台队列调用）

/// 返回 @c {ok, success, fail, message, backupDir?}
- (NSDictionary<NSString *, id> *)injectResourceQueue;
/// 撤销上一次资源包注入（按备份清单回滚新增/覆盖文件）。
- (NSDictionary<NSString *, id> *)undoLastResourceInjection;
/// 撤销上一次 MCP 插件注入。
- (NSDictionary<NSString *, id> *)undoLastPluginInjection;
- (NSDictionary<NSString *, id> *)cleanResourceTarget;
- (NSDictionary<NSString *, id> *)cleanGameCache;
- (NSDictionary<NSString *, id> *)injectPluginQueueToEC;
- (NSDictionary<NSString *, id> *)injectPluginQueueToBijidao;
- (NSDictionary<NSString *, id> *)injectPluginQueueToDirectory:(NSString *)targetDir;
- (NSDictionary<NSString *, id> *)injectSkinAtPath:(NSString *)skinPath
                                              isZip:(BOOL)isZip
                                    targetRecordPath:(NSString *)recordPath;

@end

NS_ASSUME_NONNULL_END
