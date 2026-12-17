#import "CLNGlassBridge.h"
#import <objc/message.h>
#import <dlfcn.h>
#import "CLNLog.h"

BOOL CLNSystemGlassEnabled = YES;

UIVisualEffect *CLNMakeSystemGlassEffect(BOOL clear) {
    return CLNMakeSystemGlassEffectInteractive(clear, NO);
}

UIVisualEffect *CLNMakeSystemGlassEffectInteractive(BOOL clear, BOOL interactive) {
    if (!CLNSystemGlassEnabled) { return nil; }
    // 不用 @available：UIGlassEffect 这个类本身只在 iOS 26+ 存在，
    // 运行时找不到就说明系统没有液态玻璃，直接回退自绘。
    Class cls = NSClassFromString(@"UIGlassEffect");
    if (cls == Nil || ![cls isSubclassOfClass:UIVisualEffect.class]) {
        CLNLog(@"UIGlassEffect 不存在，用自绘玻璃");
        return nil;
    }
    // UIGlassEffectStyle: Regular = 0, Clear = 1
    NSInteger style = clear ? 1 : 0;
    id effect = nil;
    SEL factory = NSSelectorFromString(@"effectWithStyle:");
    SEL initializer = NSSelectorFromString(@"initWithStyle:");
    if ([cls respondsToSelector:factory]) {
        id (*msgSend)(id, SEL, NSInteger) = (id (*)(id, SEL, NSInteger))objc_msgSend;
        effect = msgSend(cls, factory, style);
    } else if ([cls instancesRespondToSelector:initializer]) {
        id (*msgSend)(id, SEL, NSInteger) = (id (*)(id, SEL, NSInteger))objc_msgSend;
        effect = msgSend([cls alloc], initializer, style);
    }
    if (![effect isKindOfClass:UIVisualEffect.class]) {
        CLNLog(@"UIGlassEffect 创建失败，用自绘玻璃");
        return nil;
    }

    // iOS 26 的 setter，有就都设一遍；缺哪个跳过哪个，不会崩。
    // R57：interactive=YES 时触摸/相邻玻璃会产生液态高光反馈；悬浮胶囊用 YES。
    SEL setInteractive = NSSelectorFromString(@"setInteractive:");
    if ([effect respondsToSelector:setInteractive]) {
        void (*msgSend)(id, SEL, BOOL) = (void (*)(id, SEL, BOOL))objc_msgSend;
        msgSend(effect, setInteractive, interactive ? YES : NO);
    }
    // 不给 tint：系统默认的玻璃最能体现折射和高光，染色反而会变灰
    NSInteger major = NSProcessInfo.processInfo.operatingSystemVersion.majorVersion;
    CLNLog(@"UIGlassEffect 就绪（系统 %ld, style=%ld clear=%d interactive=%d）", (long)major, (long)style, clear, interactive);
    return (UIVisualEffect *)effect;
}

/// iOS 26 的玻璃容器：多个玻璃元素放进去才会互相折射。
/// 只有一个玻璃元素时不需要，所以这里只在拿得到的时候包一层，拿不到就原样返回。
UIVisualEffect *CLNGlassContainerEffect(void) {
    Class cls = NSClassFromString(@"UIGlassContainerEffect");
    if (cls == Nil || ![cls isSubclassOfClass:UIVisualEffect.class]) { return nil; }
    id effect = nil;
    if ([cls respondsToSelector:@selector(effect)]) {
        effect = ((id (*)(id, SEL))objc_msgSend)(cls, @selector(effect));
    }
    if (!effect) {
        effect = ((id (*)(id, SEL))objc_msgSend)([cls alloc], @selector(init));
    }
    if (![effect isKindOfClass:UIVisualEffect.class]) { return nil; }
    SEL setSpacing = NSSelectorFromString(@"setSpacing:");
    if ([effect respondsToSelector:setSpacing]) {
        void (*msgSend)(id, SEL, CGFloat) = (void (*)(id, SEL, CGFloat))objc_msgSend;
        msgSend(effect, setSpacing, 8.0);
    }
    return (UIVisualEffect *)effect;
}

const char *CLNDylibPath(void) {
    Dl_info info;
    if (dladdr((const void *)&CLNMakeSystemGlassEffect, &info) == 0 || info.dli_fname == NULL) {
        return NULL;
    }
    return info.dli_fname;
}
