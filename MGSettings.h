#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

@interface MGSettings : NSObject

@property (nonatomic, assign) BOOL masterEnabled;
@property (nonatomic, assign) double intensity;          // 动态模糊强度（相机运动拖影）
@property (nonatomic, assign) BOOL focusEnabled;
@property (nonatomic, assign) double focusRadius;       // 中心清晰区半径（半屏高归一）
@property (nonatomic, assign) double focusFeather;      // 清晰区边缘过渡宽度
@property (nonatomic, assign) double focusIntensity;    // 聚焦-only 外围模糊强度（可独立于动态模糊）
@property (nonatomic, assign) double sensitivity;
@property (nonatomic, assign) BOOL permanentlyDisabled;
@property (nonatomic, assign) BOOL initialVisualTestCompleted;
@property (nonatomic, assign) CGPoint ballPositionRatio;

+ (instancetype)sharedSettings;

@end