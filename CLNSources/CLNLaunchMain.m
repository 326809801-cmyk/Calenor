#import <UIKit/UIKit.h>
#import "CLNLaunchAPI.h"
#import "CLNLog.h"

__attribute__((constructor)) static void CLNLaunchBootstrap(void) {
    @autoreleasepool {
        [NSNotificationCenter.defaultCenter
            addObserverForName:UIApplicationDidFinishLaunchingNotification
                        object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *note) {
            CLNLog(@"收到 didFinishLaunching");
            CLNLaunchShow();
        }];
    }
}
