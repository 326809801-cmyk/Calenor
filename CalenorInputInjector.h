// CalenorInputInjector.h — [修复-AC] 连点器真实 HID 输入边界
// 仅负责构造/提交事件；“已提交”不代表游戏已消费，诊断文案不得伪报点击成功。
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

// absolutePoint：UIKit 当前方向下的屏幕点（BackBoard/_enqueueHIDEvent 路线）。
// normalizedPoint：同一位置归一化到屏幕 0~1（旧 IOHIDSystem 路线）。
- (BOOL)submitPhase:(CalenorInjectedTouchPhase)phase
      absolutePoint:(CGPoint)absolutePoint
    normalizedPoint:(CGPoint)normalizedPoint
         identifier:(uint32_t)identifier
         gameWindow:(UIWindow *)gameWindow;
@end

NS_ASSUME_NONNULL_END
