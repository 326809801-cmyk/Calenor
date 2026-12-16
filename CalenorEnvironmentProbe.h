// CalenorEnvironmentProbe.h — r9 U6 水下/洞穴检测与自家引擎声学视觉仲裁。
// 红线：只读既有相机链指纹；未验证候选 getter 不调用、不写游戏内存、不 Hook。
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface CalenorEnvironmentProbe : NSObject
+ (instancetype)shared;
- (void)startIfNeeded;
@end

NS_ASSUME_NONNULL_END
