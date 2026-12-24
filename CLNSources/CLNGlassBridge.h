#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

extern BOOL CLNSystemGlassEnabled;

UIVisualEffect * _Nullable CLNMakeSystemGlassEffect(BOOL clear);
UIVisualEffect * _Nullable CLNMakeSystemGlassEffectInteractive(BOOL clear, BOOL interactive);
UIVisualEffect * _Nullable CLNGlassContainerEffect(void);
const char * _Nullable CLNDylibPath(void);

NS_ASSUME_NONNULL_END
