#import <UIKit/UIKit.h>
#import "CLNLaunchAPI.h"
#import "CLNLog.h"

/// App 启动完成就把启动页盖上去；它自己在最上层，等用户点「启动游戏」再撤掉，
/// 底下就是游戏原生的「点击屏幕登录」页。
///
/// 构造函数里只做一件事——注册通知观察者。不写日志、不碰 NSBundle、不建任何 UI，
/// 避免在 ObjC 运行库和 UIKit 还没就绪的阶段出岔子。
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
