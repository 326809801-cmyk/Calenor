#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// R146 客户端切换管理：默认客户端（原版基础包）+ 导入 .van 客户端。
/// 所有切换走「日志 → 原子重命名 → 校验 → 失败回滚」流程，base 目录绝不留空。
@interface CalenorClientVANManager : NSObject
+ (instancetype)shared;

/// 当前生效客户端 ID（无记录/空串时归一为默认客户端 __original__）
- (NSString *)activeID;
/// 待应用客户端 ID（无则空串）
- (NSString *)pendingID;
@property (nonatomic, readonly) BOOL isUsingDefaultClient;

/// 列表行：第一项固定默认客户端，其后为已导入客户端（含当前生效但已移入 base 的包）
- (NSArray<NSDictionary<NSString *, id> *> *)clientRows;
- (nullable NSString *)displayNameForPackID:(NSString *)packID;

/// 已导入客户端列表（不含默认客户端；含当前生效包）
- (NSArray<NSDictionary<NSString *, id> *> *)packs;

- (void)selectPendingPackID:(nullable NSString *)packID;
- (NSDictionary<NSString *, id> *)importArchiveAtURL:(NSURL *)url;
- (NSDictionary<NSString *, id> *)deletePackID:(NSString *)packID;
- (NSDictionary<NSString *, id> *)restoreOriginal;

/// R153：启动最早期调用——还原旧版目录搬移残留、安装文件读取重定向、按 active 恢复 overlay
- (void)activateRedirectAtStartup;
/// 旧版（目录搬移）恢复：保留给兼容旧 journal
- (NSDictionary<NSString *, id> *)recoverInterruptedSwitch;
/// 应用待切换客户端（R153：只切文件读取重定向 overlay，不搬任何目录；失败保持当前客户端）
- (NSDictionary<NSString *, id> *)applyPendingIfNeeded;
/// 自检：验证路径映射规则 + 真实 fopen 重定向读取 + 槽位安装状态
- (NSDictionary<NSString *, id> *)runSwitchSelfTest;
/// 一键恢复默认客户端（修复）：只要 original_base 存在，就把当前 base 挪走并把 original_base 移回 base
- (NSDictionary<NSString *, id> *)forceRestoreOriginal;
/// 默认客户端（vanilla_netease）资源目录（运行时探测，不写死）
- (nullable NSString *)basePackPath;
/// 面板诊断报告：base 路径探测过程、各候选根目录条目、active/pending、自检结果
- (NSString *)diagnosticReport;
@end

@interface CalenorClientVANViewController : UIViewController <UIDocumentPickerDelegate>
@end

NS_ASSUME_NONNULL_END
