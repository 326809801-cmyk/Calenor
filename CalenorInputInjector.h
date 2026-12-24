// CalenorInputInjector.h — [修复-AC] 连点器真实 HID 输入边界
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(uint32_t, CalenorInjectedTouchPhase) {
    CalenorInjectedTouchPhaseBegan = 0,
    CalenorInjectedTouchPhaseEnded = 1,
};

@interface CalenorInputInjector : NSObject
+ (instancetype)shared;

@property (nonatomic, copy, readonly) NSString *backendName;
@property (nonatomic, copy, readonly) NSString *lastError;
@property (nonatomic, assign, readonly) NSUInteger submittedEventCount;

- (BOOL)submitPhase:(CalenorInjectedTouchPhase)phase
      absolutePoint:(CGPoint)absolutePoint
    normalizedPoint:(CGPoint)normalizedPoint
         identifier:(uint32_t)identifier
         gameWindow:(UIWindow *)gameWindow;
@end

NS_ASSUME_NONNULL_END
