// CalenorMusicAuth.h — M1 登录会话包：官方登录页承接 + Keychain 凭证管理
// 红线：凭证只存 Keychain，禁进日志/plist/第三方；会员状态读真实账号，不写死。
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface CalenorMusicAuth : NSObject
+ (instancetype)shared;

@property (nonatomic, readonly) BOOL hasSession;                 // Keychain 是否存在凭证
@property (nonatomic, copy, readonly, nullable) NSString *nickname;  // 真实账号昵称（验证后）
@property (nonatomic, readonly) NSInteger vipType;               // 真实账号会员类型（0=非会员）
@property (nonatomic, readonly) long long accountId;             // 真实账号 uid（0=未验证；拉账号歌单用）
@property (nonatomic, readonly) BOOL verifiedThisLaunch;         // 本次启动是否已在线验证过

// 供后续 API 层（M2 起）使用；调用方不得打印。
- (nullable NSString *)sessionCookie;

// 弹出官方登录页（扫码 + 验证码两标签，v1.9.0）；成功检测 MUSIC_U 后自动收凭证。
- (void)presentLoginOnWindow:(UIWindow *)window completion:(void (^)(BOOL success))completion;

// 退出登录：删 Keychain + 清昵称缓存（登录 webview 用非持久 store，无本地 cookie 残留）。
- (void)logout;

// 在线验证会话有效性并拉取真实昵称/会员；凭证失效时自动清除并回调 NO。
- (void)refreshAccountInfo:(void (^)(BOOL ok))completion;

// v1.9.0 验证码登录（官方接口）：发送验证码 / 验证码换会话（MUSIC_U 只落钥匙链）
- (void)sendCaptcha:(NSString *)phone completion:(void (^)(BOOL ok, NSString *msg))completion;
- (void)loginWithCaptcha:(NSString *)phone code:(NSString *)code
              completion:(void (^)(BOOL ok, NSString *msg))completion;

// 登录成功时由覆盖层调用（内部接口）。
- (void)saveSessionCookie:(NSString *)cookie;

@end

NS_ASSUME_NONNULL_END
