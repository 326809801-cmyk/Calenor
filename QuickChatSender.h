// ============================================================
// QuickChatSender.h
// 快捷发言 · 发送层（逆向锚点 + 只读自采集 + 发送钩子预留）
//
// 诚实边界（沉默铁律）：
//   1. 默认发送器为「未接入」状态：sendText 返回 NO 并给出一行说明，
//      绝不假装已发出；旧版调试桩（打日志冒充成功）已作废移除。
//   2. 设备端只读扫描主程序镜像符号表 + 字符串段，收集候选地址；
//      RTTI dump 挖出的虚表 / 槽位锚点在运行期做只读校验。
//   3. 实例获取路径与调用约定（this / 参数 / 返回）未独立复核前，
//      不主动调用任何游戏函数；复核通过后把验证过的调用注入 setSendHook。
// ============================================================
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 发送钩子：复核通过后注入。
/// 返回 YES = 已提交发送；NO = 失败（UI 层显示一行轻提示，不弹窗不阻塞）
typedef BOOL (^QCSendHook)(NSString *text);

@protocol QuickChatSending <NSObject>
/// 发送一句话（必须主线程调用）。
/// 失败时 *msgOut 给一行提示文案，可为 nil。
- (BOOL)sendText:(NSString *)text
         message:(NSString * _Nullable * _Nullable)msgOut;
@end

@interface QuickChatSender : NSObject

/// 默认实现：未接入探针发送器（只读锚点校验 + 候选自采集，不发消息）
+ (id<QuickChatSending>)defaultSender;

/// 注入真发送实现（复核通过后调用一次即可）
+ (void)setSendHook:(nullable QCSendHook)hook;

/// 诊断报告（状态页 / 日志直接取用）：
/// UUID 匹配、RTTI 锚点运行期校验、符号 / 字符串候选清单。
+ (NSString *)diagnosticReport;

/// 设备端自采集到的候选地址清单（只读）：
/// 元素字典键：kind(符号/字符串)、needle、detail、address(十六进制串)、
/// confidence(高/中)、section。供后续 setSendHook 接线，本层不据此主动调用游戏函数。
+ (NSArray<NSDictionary *> *)candidateAddresses;

@end

NS_ASSUME_NONNULL_END
