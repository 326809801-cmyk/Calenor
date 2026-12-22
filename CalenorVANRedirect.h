// CalenorVANRedirect.h — R154 客户端切换：文件读取路径重定向（不搬游戏目录、不动 App 包）
// 原理：解析主程序 Mach-O 的 LC_DYLD_CHAINED_FIXUPS 导入绑定表，精确改写绑定到
// fopen/open/open_dprotected_np/openat/stat/lstat/statfs/access/faccessat/opendir/__opendir2 的 GOT 槽；
// 改写前记录槽里原函数地址并链式调用（兼容其它插件已装的 Hook，如 libYuChen_Encryption）。
// 只拦截路径里含 `data/resource_packs/vanilla_netease` 的访问：
//   - 未设置 overlay（默认客户端）→ 全部原样放行，100% 原版；
//   - 设置了客户端 overlay 目录 → 先尝试 overlay 下的同名路径，失败/不存在自动回退原版路径。
//   - 核心槽缺失 → Available=NO，拒绝启用 overlay（自动降级回默认客户端）。
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 安装文件读取重定向（幂等）。返回成功重绑的 GOT 槽数量；0 表示未生效（自动保持原版行为，不会崩）。
int CalenorVANRedirectInstall(void);

/// 重定向是否可用（安装完成且核心槽 fopen/open 之一 + opendir 之一已接管）。
BOOL CalenorVANRedirectAvailable(void);

/// 设置客户端 overlay 目录（传 nil/空串 = 关闭重定向，恢复默认客户端）
void CalenorVANRedirectSetOverlay(const char *_Nullable dir);

/// 当前 overlay 目录（NULL 表示未开启重定向）
const char *_Nullable CalenorVANRedirectOverlay(void);

/// 诊断报告：各符号重绑槽数、链式接管计数、overlay 路径
NSString *CalenorVANRedirectReport(void);

/// 自检用：直接走包装函数执行 fopen（验证重定向逻辑，不依赖主程序 GOT）
void *_Nullable CalenorVANRedirectTestFopen(const char *path, const char *mode);

/// 纯函数（自检/诊断用）：把命中 vanilla_netease 的路径映射到 overlay 下；未命中或非法返回 nil
NSString *_Nullable CalenorVANRedirectMapPath(NSString *path, NSString *overlayDir);

NS_ASSUME_NONNULL_END
