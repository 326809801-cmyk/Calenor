// CalenorNemCrypto.h — M2 签名模块：网易云 weapi 参数加密（公开算法，独立可测）
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface CalenorNemCrypto : NSObject

+ (nullable NSDictionary *)weapiEncrypt:(NSDictionary *)params;
+ (BOOL)selfTest;

@end

NS_ASSUME_NONNULL_END
