// ============================================================
// QuickChatSender.h
// 快捷发言 · 真实发送层（主程序逆向锚点校验 + 网易 sendChatMsg 调用）
//
// 逆向结论（minecraftpe 3.10.10，UUID FFF6C31F-D057-3D25-B8D7-D1C298B2CF74）：
//   1. 网易脚本 API `sendChatMsg` 的注册回调（0x103D5D7D4）内部调用
//      0x103D5C534：`void sendChatMsg(const char *utf8)`。
//      该函数与 ChatScreenController::_sendChatMessage 共用同一套标准聊天发送链：
//      触发聊天事件 → 过滤 → 构造 TextPacket(type=Chat) → 经当前 ClientInstance 发包。
//   2. 调用前逐项校验：主程序 UUID、函数序言字节、全局上下文/活跃 ClientInstance 指针；
//      任一校验不过即返回失败并给一行提示，绝不调用未验证地址。
//   3. 不执行重型探针；tap 时仅做数次 vm_read_overwrite 只读校验后发起调用。
// ============================================================
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 发送钩子：可由上层整体替换默认实现。
/// 返回 YES = 已提交发送；NO = 失败（UI 层显示一行轻提示，不弹窗不阻塞）
typedef BOOL (^QCSendHook)(NSString *text);

@protocol QuickChatSending <NSObject>
/// 发送一句话（必须主线程调用）。
/// 失败时 *msgOut 给一行提示文案，可为 nil。
- (BOOL)sendText:(NSString *)text
         message:(NSString * _Nullable * _Nullable)msgOut;
@end

@interface QuickChatSender : NSObject

/// 默认实现：校验主程序 UUID / 函数序言 / 游戏上下文后调用游戏真实发送入口。
+ (id<QuickChatSending>)defaultSender;

/// 注入自定义发送实现（可选；不调用则使用默认真实发送）
+ (void)setSendHook:(nullable QCSendHook)hook;

/// 诊断报告（只读）：UUID、发送入口校验、游戏上下文状态、RTTI 锚点校验。
+ (NSString *)diagnosticReport;

/// 已知发送链锚点（只读，运行期地址 = 静态 VA + slide）：
/// 元素字典键：kind、needle、detail、address(十六进制串)、confidence、section。
+ (NSArray<NSDictionary *> *)candidateAddresses;

@end

NS_ASSUME_NONNULL_END
