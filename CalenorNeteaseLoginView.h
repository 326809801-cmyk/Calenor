// CalenorNeteaseLoginView.h — R26 F1/F2：「网易云」账号页（设置 → 灵动岛选项下面）
// 职责：已登录 → 展示真实账号信息 + 退出登录；未登录 → 拉起官方扫码登录页。
// 只依赖 CalenorMusicAuth 的真实接口（hasSession / nickname / vipType / accountId /
// presentLoginOnWindow:completion: / logout / refreshAccountInfo:），不另造登录逻辑。
// 凭证只由 CalenorMusicAuth 落到钥匙串；本文件不打印、不落盘任何凭证。
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 账号页状态变化回调（登录成功 / 退出登录 / 在线验证完成都会回调一次）。
typedef void (^CalenorNeteaseLoginStateChanged)(BOOL loggedIn);

@interface CalenorNeteaseLoginView : UIView

/// 账号页在容器里铺满；外部把它 addSubview 进任意容器即可，无需再设 frame。
/// @param onClose 传 nil 则不渲染右上角关闭按钮（宿主自己已有返回按钮时传 nil）。
- (instancetype)initWithFrame:(CGRect)frame
                      onClose:(nullable void (^)(void))onClose
                 stateChanged:(nullable CalenorNeteaseLoginStateChanged)stateChanged;

/// 重新读一次登录态并刷新界面（宿主在页面重新出现时调用）。
- (void)reload;

/// 便捷入口：把账号页铺满 container 并做淡入。
+ (instancetype)presentInView:(UIView *)container
                      onClose:(nullable void (^)(void))onClose
                 stateChanged:(nullable CalenorNeteaseLoginStateChanged)stateChanged;

@end

NS_ASSUME_NONNULL_END
