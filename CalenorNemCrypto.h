// CalenorNemCrypto.h — M2 签名模块：网易云 weapi 参数加密（公开算法，独立可测）
// 算法（社区公开逆向结论，广泛用于 NeteaseCloudMusicApi 等开源项目）：
//   params     = base64( AES128CBC( base64( AES128CBC( json, nonce, iv ) ), secKey, iv ) )
//   encSecKey  = hex( RSA_raw( reverse(secKey), weapi 公钥 ) )   // 无填充模幂
// 自测：AES 用 NIST SP800-38A F.2.1 公开向量硬验证；RSA 做长度/确定性检查
// （离线无私钥无法做加解密闭环，weapi 联调归真机验收）。
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface CalenorNemCrypto : NSObject

// 对业务参数字典做 weapi 加密；返回 @{@"params":..., @"encSecKey":...}，失败 nil。
+ (nullable NSDictionary *)weapiEncrypt:(NSDictionary *)params;

// 启动自检：AES NIST 向量 + RSA 基本性质。返回 NO 表示加密链路异常，上层应禁用 weapi 并提示。
+ (BOOL)selfTest;

@end

NS_ASSUME_NONNULL_END
