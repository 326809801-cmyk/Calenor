#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

@interface MGSettings : NSObject

@property (nonatomic, assign) BOOL masterEnabled;
@property (nonatomic, assign) double intensity;
@property (nonatomic, assign) BOOL focusEnabled;
@property (nonatomic, assign) double focusRadius;
@property (nonatomic, assign) double focusFeather;
@property (nonatomic, assign) double focusIntensity;
@property (nonatomic, assign) double sensitivity;
@property (nonatomic, assign) BOOL permanentlyDisabled;
@property (nonatomic, assign) BOOL initialVisualTestCompleted;
@property (nonatomic, assign) CGPoint ballPositionRatio;

+ (instancetype)sharedSettings;

@end