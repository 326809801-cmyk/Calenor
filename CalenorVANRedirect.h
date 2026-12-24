// CalenorVANRedirect.h — R154 客户端切换：文件读取路径重定向（不搬游戏目录、不动 App 包）
// 原理：GOT/导入表重绑 fopen/freopen/open/openat/stat/lstat/access/faccessat/opendir/open_dprotected_np；
// 拦截路径里含 `resource_packs/vanilla_netease` 的访问（同时覆盖 App 包 `data/resource_packs/...`
// 与沙盒 `Library/games/com.netease/resource_packs/...` 两种形式）：
//   - 未设置 overlay（默认客户端）→ 全部原样放行，100% 原版；
//   - 设置了客户端 overlay 目录 → 先尝试 overlay 下的同名路径，失败/不存在自动回退原版路径。
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 安装文件读取重定向（幂等）。返回成功重绑的 GOT 槽数量；0 表示未生效（自动保持原版行为，不会崩）。
int CalenorVANRedirectInstall(void);

/// 已重绑 GOT 槽总数（自检/诊断用；未安装返回 0）
int CalenorVANRedirectSlotCount(void);

/// 设置客户端 overlay 目录（传 nil/空串 = 关闭重定向，恢复默认客户端）
void CalenorVANRedirectSetOverlay(const char *_Nullable dir);

/// 当前 overlay 目录（NULL 表示未开启重定向）
const char *_Nullable CalenorVANRedirectOverlay(void);

/// 诊断报告：各符号重绑槽数、overlay 路径
NSString *CalenorVANRedirectReport(void);

/// 自检用：直接走包装函数执行 fopen（验证重定向逻辑，不依赖主程序 GOT）
void *_Nullable CalenorVANRedirectTestFopen(const char *path, const char *mode);

/// 自检用：用显式 overlay 走包装函数执行 fopen；不读也不改全局 overlay，避免干扰游戏实时读取
void *_Nullable CalenorVANRedirectTestFopenWithOverlay(const char *path, const char *mode, const char *_Nullable overlayDir);

/// 纯函数（自检/诊断用）：把命中 vanilla_netease 的路径映射到 overlay 下；未命中或非法返回 nil
NSString *_Nullable CalenorVANRedirectMapPath(NSString *path, NSString *overlayDir);

NS_ASSUME_NONNULL_END
