// CalenorDangoWelcome.m — A19/BK1 欢迎动画分区。
// F3 触发口径（HUD hook 信号 或 世界内渲染心跳复合信号，无眼位/绕轨/稳定窗宽松回退）：
//   ① 快源：运行时真实 hook 命中并收到明确 hud_screen（或已配置目标屏）创建/显示信号。
//   ② 复合源（独立可用）：渲染心跳活跃（renderHeartbeatActive：最近 ~0.5s 有 GLES 心跳或 Metal present）
//      ＋ 视角至少一次真实转动（相机 yaw/pitch 增量 或 MG 触摸旋转 latch touchRotationSeen）；
//      加载期相机静止不 latch。两源任一成立、持续 1.0s 后弹卡；无有效信号状态 waiting_world_signal，宁可不弹。
//   ③ 心跳是渲染线程常驻钩子（intensity 阈值只门控模糊工作量）；本门不再要求模糊 masterEnabled 开启，
//      也不自动开启 master。心跳/触摸旋转接口已落地在 MGBlurEngine.h，本文件只读消费。
//   ④ 卡体仍是原生 UIKit 卡（无铆钉外观、93 条池、糖果 hairline 全部保留），不做资源包 JSON 注入渲染；
//      welcome_json_embedded = 0。
// 性能：柔光/渐变 hairline/星尘 sprite 全局预渲染一次；本分区不使用常驻 CADisplayLink，动画由 UIView/CABasicAnimation + 计时器完成，淡出结束即清理。
#import "CalenorDangoWelcome.h"
#import "CalenorTheme.h"
#import "CalenorOverlay.h"
#import "CalenorGameCamera.h"
#import "CalenorWLGeometry.h" // R20：CalenorWLIsValidCamera 矩阵有限/正交校验
#import "CalenorConfig.h"   // R20：最近 8 条已弹文案索引持久化（避重）
#import "MGBlurEngine.h"   // F3：只读渲染心跳/触摸旋转状态（不改 MG）
#import "CalenorBuildInfo.h" // R32：登录页小字品牌显示名（只读 BuildInfo，不改 BuildInfo 模块）
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <stdint.h>
#import <math.h>
#import <string.h>
#import <dlfcn.h>
#import <mach/mach.h>

NS_ASSUME_NONNULL_BEGIN

// R25：欢迎卡生命周期单一状态机（任何时刻只有一个状态；定时器只在 Holding 有效）
typedef NS_ENUM(NSInteger, CalenorWelcomeState) {
    CalenorWelcomeStateIdle = 0,  // 还没进世界
    CalenorWelcomeStateArmed,     // 世界就绪，等玩家动一下
    CalenorWelcomeStateEntering,  // 淡入中
    CalenorWelcomeStateHolding,   // 停留中（淡出定时器唯一有效区间）
    CalenorWelcomeStateFading,    // 淡出中
    CalenorWelcomeStateDone,      // 展示已收尾的清理终态（R32：不再表示“本次启动只弹过一次”，离世界后可重新武装）
};

static const CGFloat kWelcomeInsetX = 16.0;
static const CGFloat kWelcomeInsetY = 24.0;
static const NSTimeInterval kWelcomeFadeInDuration = 0.45; // 右侧淡入 0.45s
static const NSTimeInterval kWelcomeHoldSeconds = 4.05;     // R32：总寿命硬定 5.0s（0.45 + 4.05 + 0.5）；R23 的 3.8s/2.85s 作废
static const NSTimeInterval kWelcomeFadeDuration = 0.5;   // 淡出 0.5s（硬数）
static const NSTimeInterval kWelcomeStayDuration = kWelcomeFadeInDuration + kWelcomeHoldSeconds; // 到淡出前的计时（淡入 + 停留）
static const NSTimeInterval kWelcomeTotalLifetime = kWelcomeFadeInDuration + kWelcomeHoldSeconds + kWelcomeFadeDuration; // 总时长 5.0s（含淡入淡出）
// R32：世界就绪连续可见帧数门槛——探针节拍 kWelcomeProbeHz 下连续 N 帧就绪且无加载屏幕名，才算“加载界面已关闭”。
static const NSUInteger kWelcomeReadyFrameThreshold = 5;
// 设备卡片尺寸倍率：iPad / iPhone 同比；R32-W4 手机侧由 0.90 上调到 1.02 整体放大，宽度另随屏宽自适应。
static const CGFloat kWelcomePadScale = 1.12;
static const CGFloat kWelcomePhoneScale = 1.02;
static const NSTimeInterval kWelcomeHudGateDelay = 0.25;     // R23：1.0 → 0.25s；玩家一动就弹，不再等满 1 秒
static const double kWelcomeProbeHz = 10.0;            // 修复轮：世界就绪探针节拍 10Hz（0.1s 量化；延迟窗误差 ≤0.1s）
static const NSTimeInterval kWelcomeEntryPollInterval = 0.5; // 入口轮询节拍（未弹卡期）；空闲释放后暂停
static const CGFloat kWelcomeVeilAlpha = 0.24; // R20-P0：浅色磨砂 veil ≤0.30；0.24 更通透，保证游戏背景透出
static const NSUInteger kWelcomeParticleCount = 12;
static const NSUInteger kWelcomeAmbientParticleCount = 6; // 周边环境粒子；卡内12+周边6=18 上限
// 唯一保留的目标 JSON 屏幕（仅作触发/可见性门控；卡片本身是 UIKit 覆盖层，不写进 JSON UI）。
static const char *kWelcomeTargetJsonScreen = "hud_screen";
// F2 复合信号：相机 yaw/pitch 单帧增量阈值（rad）；低于视为静止，加载期静止不误弹。
static const double kWelcomeRotationEps = 1.0e-4;

// CALayer 无 bringSublayerToFront：把子层移到兄弟列表末尾（最前），保证糖果点缀不被磨砂 veil/玻璃子层盖住。
static void WelcomeLayerBringFront(CALayer *parent, CALayer *child) {
    if (!parent || !child) return;
    NSMutableArray<CALayer *> *layers = [parent.sublayers mutableCopy];
    if (!layers) return;
    [layers removeObject:child];
    [layers addObject:child];
    parent.sublayers = layers;
}

#pragma mark - 屏幕信号（唯一真实 hook 门，无宽松回退）

// 候选符号：材料库无 Bedrock 二进制/符号 dump，以下为 mcpelauncher/已知 Bedrock 惯例名候选，
// mangled 拼写与成员 ABI 均未经真机符号核对；运行时 dlsym 探测，解析不到即不装 hook。
static const char *_Nullable kWelcomePushCandidates[] = {
    "_ZN11ScreenChooser10pushScreenERKNSt3__112basic_stringIcNS1_11char_traitsIcEENS1_11allocatorIcEEEE",
    "_ZN11ScreenChooser10pushScreenE10std::string",
    "_ZN11ScreenChooser10pushScreenEP10JsonScreen",
    "pushScreen", "showScreen", "setCurrentScreen",
};
static const char *_Nullable kWelcomePopCandidates[] = {
    "_ZN11ScreenChooser9popScreenEv", "popScreen", "closeScreen",
};
// 第二候选路线：JSON UI 引擎按 namespace 实例化屏幕入口（命中记 namespace_hook）。
static const char *_Nullable kWelcomeNamespaceCandidates[] = {
    "_ZN14ScreenUIEngine12createScreenERKNSt3__112basic_stringIcNS1_11char_traitsIcEENS1_11allocatorIcEEEE",
    "createScreen", "instantiateScreen",
};
// 底包实际 HUD 屏幕名候选集合；标题/暂停/进度/存档/登录页不在集合内。
static const char *_Nullable kWelcomeHudScreenNames[] = {
    "hud_screen", "hud", "hud_screen.game", "hud_screen.inventory",
};

// R32 要求1：加载/进度类屏幕名候选（世界尚未进入可玩画面）。命中即视为“加载界面未关闭”，硬门不放行。
static const char *_Nullable kWelcomeLoadingScreenNames[] = {
    "loading_screen", "progress_screen", "loading", "progress",
    "progress_bar_screen", "world_load_screen", "generating_screen", "wait_screen",
};
// R32 要求3：登录/主菜单类屏幕名候选（小字仅在这些屏幕显示；进世界或其它界面隐藏）。
static const char *_Nullable kWelcomeLoginMenuScreenNames[] = {
    "title_screen", "main_menu", "menu_screen", "login_screen", "home_screen",
    "play_screen", "worlds_screen", "world_list_screen", "settings_screen",
    "options_screen", "profile_screen", "friends_screen", "store_screen",
};

static char gWelcomeCurrentScreen[96] = {0};
static BOOL gWelcomePushHookInstalled = NO;
static BOOL gWelcomeNamespaceHookInstalled = NO;
static BOOL gWelcomeSubstrateAvailable = NO;
static char gWelcomeResolvedCandidate[96] = {0};

typedef void (*CalenorPushScreenFn)(void *self, void *arg);
static CalenorPushScreenFn gWelcomeOrigPush = NULL;
static CalenorPushScreenFn gWelcomeOrigPop = NULL;

static BOOL CalenorWelcomeReadablePointer(const void *p) {
    if (!p || (uintptr_t)p < 0x1000) return NO;
    vm_size_t copied = 0;
    uint8_t byte = 0;
    return vm_read_overwrite(mach_task_self(), (vm_address_t)(uintptr_t)p, 1,
                             (vm_address_t)(uintptr_t)&byte, &copied) == KERN_SUCCESS && copied == 1;
}

// 防御性识别可读 C 字符串：≤63 可见 ASCII/空格且在范围内遇 NUL。
static BOOL CalenorWelcomeLooksLikeCString(const char *s) {
    if (!CalenorWelcomeReadablePointer(s)) return NO;
    for (int i = 0; i < 64; i++) {
        char c = s[i];
        if (c == '\0') return i > 0;
        BOOL printable = (c >= 0x20 && c <= 0x7E);
        if (!printable) return NO;
    }
    return NO;
}

// 第二参兼容 const char* 与 const std::string&（libc++ 长串首字段为 char*）；读不出返回 nil，不臆测。
static NSString *CalenorWelcomeScreenNameFromArg(void *arg) {
    if (!CalenorWelcomeReadablePointer(arg)) return nil;
    const char *direct = (const char *)arg;
    if (CalenorWelcomeLooksLikeCString(direct)) return [NSString stringWithUTF8String:direct];
    uintptr_t inner = 0;
    vm_size_t copied = 0;
    if (vm_read_overwrite(mach_task_self(), (vm_address_t)(uintptr_t)arg, sizeof(inner),
                          (vm_address_t)(uintptr_t)&inner, &copied) == KERN_SUCCESS &&
        copied == sizeof(inner) && CalenorWelcomeLooksLikeCString((const char *)inner)) {
        return [NSString stringWithUTF8String:(const char *)inner];
    }
    return nil;
}

// 屏幕 hook 事件 → 主线程采样一次（事件驱动，降低入口轮询依赖）；空闲暂停态下恢复定时器。
static void CalenorWelcomeScreenHookEvent(void);

static void CalenorWelcomeHookPush(void *self, void *arg) {
    NSString *name = CalenorWelcomeScreenNameFromArg(arg);
    if (name.length > 0 && name.length < 64) {
        strncpy(gWelcomeCurrentScreen, name.UTF8String, sizeof(gWelcomeCurrentScreen) - 1);
        gWelcomeCurrentScreen[sizeof(gWelcomeCurrentScreen) - 1] = '\0';
    }
    if (gWelcomeOrigPush) gWelcomeOrigPush(self, arg);
    CalenorWelcomeScreenHookEvent();
}

static void CalenorWelcomeHookPop(void *self, void *arg) {
    gWelcomeCurrentScreen[0] = '\0';
    if (gWelcomeOrigPop) gWelcomeOrigPop(self, arg);
    CalenorWelcomeScreenHookEvent();
}

static __attribute__((unused)) BOOL CalenorWelcomeScreenIsHud(void) { // R23 保留诊断，不再参与触发判定
    if (!gWelcomePushHookInstalled && !gWelcomeNamespaceHookInstalled) return NO;
    NSString *name = [NSString stringWithUTF8String:gWelcomeCurrentScreen];
    if (name.length == 0) return NO;
    NSString *lower = name.lowercaseString;
    for (size_t i = 0; i < sizeof(kWelcomeHudScreenNames) / sizeof(kWelcomeHudScreenNames[0]); i++) {
        if ([lower isEqualToString:[NSString stringWithUTF8String:kWelcomeHudScreenNames[i]]]) return YES;
    }
    return [lower hasPrefix:@"hud_screen"];
}

// R32 要求1：加载/进度类屏幕判定。屏幕名缺失（hook 未装上）时返回 NO——不据此拦卡，改由连续就绪帧数门槛兜底。
static BOOL CalenorWelcomeScreenNameIsLoading(NSString *_Nullable name) {
    if (name.length == 0) return NO;
    NSString *lower = name.lowercaseString;
    for (size_t i = 0; i < sizeof(kWelcomeLoadingScreenNames) / sizeof(kWelcomeLoadingScreenNames[0]); i++) {
        if ([lower isEqualToString:[NSString stringWithUTF8String:kWelcomeLoadingScreenNames[i]]]) return YES;
    }
    return [lower containsString:@"loading"] || [lower containsString:@"progress"] || [lower containsString:@"generating"];
}

// R32 要求3：登录/主菜单类屏幕判定。屏幕名缺失时返回 NO（小字默认隐藏，避免漏到游戏画面里）。
static BOOL CalenorWelcomeScreenNameIsLoginMenu(NSString *_Nullable name) {
    if (name.length == 0) return NO;
    NSString *lower = name.lowercaseString;
    for (size_t i = 0; i < sizeof(kWelcomeLoginMenuScreenNames) / sizeof(kWelcomeLoginMenuScreenNames[0]); i++) {
        if ([lower isEqualToString:[NSString stringWithUTF8String:kWelcomeLoginMenuScreenNames[i]]]) return YES;
    }
    return [lower containsString:@"menu"] || [lower containsString:@"title"] || [lower containsString:@"login"];
}

// 当前采样屏幕名（gWelcomeCurrentScreen 空串 → nil）。
static NSString *_Nullable CalenorWelcomeCurrentScreenName(void) {
    NSString *name = [NSString stringWithUTF8String:gWelcomeCurrentScreen];
    return name.length > 0 ? name : nil;
}

// R32：品牌显示名。BuildInfo 未提供独立品牌访问器：取镜像名去扩展名，仅当为干净品牌词时采用；
// 取不到（unavailable）或带构建号/连字符时回退固定品牌名 @"Calenor"。只读 BuildInfo，不改其模块。
static NSString *CalenorWelcomeBrandDisplayName(void) {
    const char *img = CalenorBuildInfoImageName();
    NSString *stem = [[NSString stringWithUTF8String:(img ?: "")] stringByDeletingPathExtension];
    NSCharacterSet *bad = [NSCharacterSet characterSetWithCharactersInString:@"-_ ."];
    if (stem.length > 0 && ![stem isEqualToString:@"unavailable"] && [stem rangeOfCharacterFromSet:bad].location == NSNotFound) {
        return stem;
    }
    return @"Calenor";
}

// 动态取 Substrate（不强链接，缺库即降级）；逐候选 dlsym 探测，首个可解析者才装 hook。
static void CalenorWelcomeInstallScreenHooks(void) {
    void *sub = dlopen("/Library/Frameworks/CydiaSubstrate.framework/CydiaSubstrate", RTLD_NOW);
    if (!sub) sub = dlopen("CydiaSubstrate", RTLD_NOW);
    typedef void (*CalenorMsHookFn)(void *symbol, void *replace, void **result);
    CalenorMsHookFn msHook = sub ? (CalenorMsHookFn)dlsym(sub, "MSHookFunction") : NULL;
    if (!msHook) return;
    gWelcomeSubstrateAvailable = YES;

    for (size_t i = 0; i < sizeof(kWelcomePushCandidates) / sizeof(kWelcomePushCandidates[0]); i++) {
        void *addr = dlsym(RTLD_DEFAULT, kWelcomePushCandidates[i]);
        if (!addr) continue;
        msHook(addr, (void *)CalenorWelcomeHookPush, (void **)&gWelcomeOrigPush);
        gWelcomePushHookInstalled = YES;
        strncpy(gWelcomeResolvedCandidate, kWelcomePushCandidates[i], sizeof(gWelcomeResolvedCandidate) - 1);
        gWelcomeResolvedCandidate[sizeof(gWelcomeResolvedCandidate) - 1] = '\0';
        break;
    }
    for (size_t i = 0; i < sizeof(kWelcomePopCandidates) / sizeof(kWelcomePopCandidates[0]); i++) {
        void *addr = dlsym(RTLD_DEFAULT, kWelcomePopCandidates[i]);
        if (!addr) continue;
        msHook(addr, (void *)CalenorWelcomeHookPop, (void **)&gWelcomeOrigPop);
        break;
    }
    if (!gWelcomePushHookInstalled) {
        for (size_t i = 0; i < sizeof(kWelcomeNamespaceCandidates) / sizeof(kWelcomeNamespaceCandidates[0]); i++) {
            void *addr = dlsym(RTLD_DEFAULT, kWelcomeNamespaceCandidates[i]);
            if (!addr) continue;
            msHook(addr, (void *)CalenorWelcomeHookPush, (void **)&gWelcomeOrigPush);
            gWelcomeNamespaceHookInstalled = YES;
            strncpy(gWelcomeResolvedCandidate, kWelcomeNamespaceCandidates[i], sizeof(gWelcomeResolvedCandidate) - 1);
            gWelcomeResolvedCandidate[sizeof(gWelcomeResolvedCandidate) - 1] = '\0';
            break;
        }
    }
}

// HUD hook 触发来源：hud_screen_hook / namespace_hook（复合信号 world_composite 在实例方法内叠加判定）。
static __attribute__((unused)) NSString *CalenorWelcomeHudHookSource(void) { // R23 保留诊断标签
    if (gWelcomePushHookInstalled) return @"hud_screen_hook";
    if (gWelcomeNamespaceHookInstalled) return @"namespace_hook";
    return nil;
}


// R81：欢迎卡文案池只保留伤感文案（删掉 10 条欢迎/方块世界等非伤感文案 → 83 条）。
// 首帧零解码/零 IO：条目以 NSString 字面量内嵌源码，启动后仅在内存持有一份，不读资源文件。
static NSArray<NSString *> *CalenorWelcomePool(void) {
    static NSArray<NSString *> *pool = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        pool = @[
            @"愿得一人心",
            @"然而水过无痕",
            @"人各有心 心各有见",
            @"好景难遇 如你一般",
            @"你说冬天太冷 我说你的双眸像雪一样温柔",
            @"人与人究竟要多少涟漪才能细水长流",
            @"露水一世 贪你一瞬 便要你刻进这须臾",
            @"我与太多人的缘分朝生暮死如露水 唯独与你绵绵不绝如细流",
            @"大部分人 都只是我生命的玻璃窗上缓缓划过的雨水 但如果是你的话 我情愿我这一生都生活在雨季",
            @"谎言要用左耳听",
            @"承诺淡如清水",
            @"对视的那一秒 是否心跳也会共鸣",
            @"那永远的未尽之作 是一树等待雨的青梅",
            @"像玻璃纤维扎进心脏 剧痛又无形",
            @"你跟雪都有一个特点 易逝不见",
            @"新鲜感 终归不是爱",
            @"痛 但我无言",
            @"泪是无法临摹的雨季",
            @"回忆太痛了 可那里有你爱我的痕迹",
            @"很多事情都没有翻篇 只是在心里打了结",
            @"我的心上长了一颗丁香树 年年都有解不完的结",
            @"我们的缘 就像莫比乌斯环",
            @"人生南北多歧路 相逢一场已是春",
            @"怎么两清 怎么做回甲乙丙丁",
            @"眼泪就像碎镜 砸在桌面上映出我的痛苦",
            @"人和人的烙印太深是要掉眼泪的",
            @"一笺浸透茉莉的雨信 正停泊在我垂落的眼睫",
            @"你的瞳色 是我生命苦昼的永生花",
            @"潮湿的记忆 困在台北的雨季",
            @"是否能像一棵树一样坚毅又盎然",
            @"泪是最小的河 爱是最坚固的桥",
            @"没有星星的话 宇宙很孤单吧",
            @"我们站在不同纬度 也许同看过一场黎明",
            @"缘分在相识那一刻便用尽了",
            @"思念未停 你是我未寄出的第十一封信",
            @"我欲等你 何惧一两个春秋",
            @"没有我 你好像过的很开心",
            @"忘记所有的痛 就能得到幸福吗",
            @"到底要受多大的伤害 才能治好你的恋爱脑",
            @"最近好像不开心 好像又不止最近",
            @"为什么我这么喜欢睡觉 因为梦里有你",
            @"自己都委屈的要死 还要忍着情绪哄别人",
            @"那些我误以为特别的东西 其实别人也有份",
            @"失去你后 我开始抗拒一切爱",
            @"你的敷衍像一把利剑 杀死了我所有美好的热情",
            @"感情总是不尽人意 生活总是颠沛流离",
            @"如你所说煽情很假 但那就是我想说的",
            @"你说你喜欢我 包括我手上的疤吗",
            @"其实早睡几个小时 并不会错过什么消息",
            @"无话可说 眼泪和沉默代表一切",
            @"其实也没必要太用力去表达什么 大家都有眼睛 都有感受",
            @"想到世界如此辽阔 想到你我再无可能",
            @"你说永远的时候想过我们分开的那天吗",
            @"我在你心里 从未占过一席之地",
            @"你的话和冰一样冷",
            @"你出现的意义 只是为了给我一个教训吗",
            @"你的誓言就像蒲公英一样 风一吹就散",
            @"记忆是一生的回南天",
            @"眼泪是反重力的海",
            @"或许 失去比拥有更踏实",
            @"你一言不发 偏偏这场雨越下越大",
            @"如果情绪有天气 那我困在雨天里",
            @"短暂的陪伴 只是惩罚念旧的人",
            @"迟来的阳光救不了枯萎的向日葵",
            @"我来时即高傲又可爱 走时满是自卑和无奈",
            @"总要跟握不住的东西说再见",
            @"开心就好 不用在意我的感受 我没感受",
            @"明明什么都没做 却揽了所有错",
            @"山鸟与鱼不同路 从此山水不相逢",
            @"承诺只有听的人才会记得",
            @"我把青春耗在等你 你却连头也不回地离去",
            @"我们总以为清者自清 却忘了人言可畏",
            @"所有的热情都会在等待和失望中消失",
            @"永远太远了 明天你还在就好",
            @"文字表达不出太重的情感 你看 冬天又来了",
            @"今年冬天先落到我肩上的是雪还是你的外套",
            @"我也很难过 为什么没有当初认识你那样可爱了呢",
            @"那时候我们17岁 谈天说地许下海誓山盟",
            @"这份感情闹到最后 你是否也怀念当初我看向你眉眼带笑",
            @"没人知道你走过的那段路有多黑 他们只会轻描淡写的说你变了",
            @"现在的你真可怕 不爱社交 不爱说话 习惯发呆 变成了一个无趣的人",
            @"人和人的羁绊太浅了 浅到一个没解开的误会 那些建立关系的日夜一文不值",
            @"我怕说的太重伤你 所以我反复修改语气 试图让那些话变得轻飘飘的 可我的心里何止又只有那么一点点难过",
        ];
        NSCAssert(pool.count == 83, @"Calenor welcome pool must contain 83 sad phrases");
    });
    return pool;
}


static UIBezierPath *CalenorFourPointStar(CGPoint center, CGFloat radius, CGFloat inner) {
    UIBezierPath *path = [UIBezierPath bezierPath];
    [path moveToPoint:CGPointMake(center.x, center.y - radius)];
    [path addLineToPoint:CGPointMake(center.x + inner, center.y - inner)];
    [path addLineToPoint:CGPointMake(center.x + radius, center.y)];
    [path addLineToPoint:CGPointMake(center.x + inner, center.y + inner)];
    [path addLineToPoint:CGPointMake(center.x, center.y + radius)];
    [path addLineToPoint:CGPointMake(center.x - inner, center.y + inner)];
    [path addLineToPoint:CGPointMake(center.x - radius, center.y)];
    [path addLineToPoint:CGPointMake(center.x - inner, center.y - inner)];
    [path closePath];
    return path;
}

@interface CalenorDangoWelcome () {
    UIWindow *_window;
    UIView *_card;
    NSArray<CALayer *> *_particles;
    CALayer *_cardGlow;                // R20-P0：标题后一层糖果径向柔光（预渲染 sprite，一次性动画）
    CAGradientLayer *_cardHairline;    // R32 P0-2：1pt 极淡白 hairline（α≈0.12）
    UIImage *_glowSprite;               // R20：径向柔光 sprite 预渲染缓存（一次）
    NSTimer *_entryTimer;
    NSTimer *_cardFadeTimer;
    uintptr_t _lastWorld;
    uintptr_t _lastClient;
    uintptr_t _lastPlayer;
    CADisplayLink *_worldReadyLink;
    NSUInteger _visibleReadyFrames;
    BOOL _inWorld; // 已确认 HUD 信号、卡B 已可弹/在世界
    BOOL _cardVisible;
    // R20：洗牌队列——洗一副索引依次弹出，用尽再洗；最近 8 条索引持久化，重启后仍避重。
    NSMutableArray<NSNumber *> *_shuffleQueue;
    NSMutableArray<NSNumber *> *_recentQuoteIndexes;
    NSInteger _lastFiredQuoteIndex;   // 上一次弹出的条目索引（repeat_distance 取证）
    NSInteger _repeatDistance;       // 本次与上次同条目的弹出距离；不足记 -1
    UIImage *_dustSprite;
    BOOL _worldCardFxOn;
    CGFloat _worldCardVeilAlpha;
    NSInteger _cardTriggerCount;       // R2：世界欢迎卡触发计数（自检取证）
    NSTimeInterval _hudGateSince; // 屏幕信号主门：HUD 屏幕激活起算的延迟窗（1.0s）
    // 卡B 去 latch——武装位与 _inWorld 拆分；退出世界/指针边沿重新武装；cleanupCard 不复位
    BOOL _worldCardArmed;
    BOOL _lastEntered;
    NSUInteger _worldEnterEdgeCount;
    uintptr_t _lastFiredWorld;
    BOOL _idleTickPaused;      // 修复轮：释放后入口定时器暂停（空闲零定时器）
    BOOL _worldCardShown;       // R32：当前世界会话已弹过卡（离世界即复位 NO；不再是进程级一次性锁）
    UILabel *_loginTagLabel;    // R32 要求3：登录/主菜单底部小字（宿主=欢迎窗 rootViewController.view）
    // P0：可见性/取消状态取证（hidden → entering → held → leaving/released）
    NSString *_welcomeVisibleState;
    NSString *_welcomeCancelReason;
    // F5 生命周期锁：一旦触发展示即锁定，HUD/相机/触摸信号掉线不再取消，仅真后台可提前收尾。
    BOOL _cardLocked;
    NSTimeInterval _holdStartTimestamp;   // 淡入完成（held 起点）实测时刻
    NSTimeInterval _holdEndTimestamp;      // 淡出开始实测时刻
    NSInteger _actualHoldMs;                // 实测停留毫秒（淡入完成→淡出开始）；未走完记 -1
    // F3：世界内复合信号取证（渲染心跳活跃 + 视角真实转动：相机增量 / MG 触摸旋转 latch）
    BOOL _cameraMovedOnce;
    BOOL _renderHeartbeatSeen;
    BOOL _touchRotationSeen;
    // R25 欢迎卡 A 方案：玩家"动过一次"的持久 latch。任一真实输入（触摸旋转 / 相机驱动 / 视角增量）
    // 一旦成立就永久为真——不再要求"持续转动满 0.25 秒"，那正是「有时候会、有时候不会」的根因。
    BOOL _playerInputSeen;
    float _lastProbeOrigin[3]; // R25：上一拍相机原点（玩家位置），用于"走路也算动过一次"
    BOOL _hasProbeOrigin;
    // R25：卡片生命周期单一状态机。定时器只在 Holding 生效，清理只认状态，避免定时器与清理同时动同一张卡
    // （即「寿命改 5 秒后出现 bug」的那个根因：窗口越长，定时器与后台/退世界清理撞车的概率越高）。
    CalenorWelcomeState _state;
}
// -39 W3/W5：自检可读的最近一次卡尺寸实测
@property (nonatomic, assign) CGFloat lastCardWidth;
@property (nonatomic, assign) CGFloat lastCardHeight;
@property (nonatomic, assign) CGFloat lastTextWidth;
@property (nonatomic, assign) NSInteger lastLineCount;
@property (nonatomic, assign) BOOL lastCardShown;
// -43 R15：就绪信号取证（无仓内 player proxy API；proxy 字段记 unavailable/-1 哨兵，不升格硬闸门）
@property (nonatomic, assign) NSTimeInterval cameraReadyTimestamp;
@property (nonatomic, assign) NSTimeInterval playerProxyTimestamp;
@property (nonatomic, assign) BOOL playerProxyNonzero;
@property (nonatomic, assign) NSTimeInterval playerProxyToTriggerMs;
@property (nonatomic, assign) NSTimeInterval cameraReadyToTriggerMs;
@property (nonatomic, copy) NSString *playerProxyKind;
@property (nonatomic, copy) NSString *suppressReasonDetail;
// R20-P0：唯一真实 hook 信号取证（来源/当前屏幕名/hook 安装状态/解析候选）
@property (nonatomic, copy) NSString *worldEntrySignal;
// R20-P0 第三版：屏幕信号主门取证（来源/当前屏幕名/hook 安装状态/解析候选）
@property (nonatomic, copy) NSString *welcomeTriggerSource;
@property (nonatomic, copy) NSString *currentScreenName;
@property (nonatomic, assign) BOOL screenHookInstalled;
@property (nonatomic, assign) BOOL namespaceHookInstalled;
@property (nonatomic, assign) BOOL substrateAvailable;
@property (nonatomic, copy) NSString *resolvedCandidate;
// R20：释放/风格/池规模取证（readwrite 回写，header 暴露 readonly）
@property (nonatomic, assign) BOOL worldCardVisible;
@property (nonatomic, assign) NSInteger residualEffectViewCount;
@property (nonatomic, copy, nullable) NSString *lastWorldCardGlassStyle;
@property (nonatomic, assign) NSUInteger welcomeQuoteCount;
@property (nonatomic, assign) NSInteger welcomeQuoteRepeatDistance;
@property (nonatomic, copy, nullable) NSString *welcomeQuotePoolMode;
- (void)onScreenHookEvent;
- (void)startEntryTimerIfNeeded;
- (void)pauseEntryTimer;
- (void)resumeEntryTimerIfIdle;
- (void)ensureLoginTagLabel;
- (void)updateLoginTagLabel;
@end

static void CalenorWelcomeScreenHookEvent(void) {
    if ([NSThread isMainThread]) {
        [[CalenorDangoWelcome shared] onScreenHookEvent];
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{ [[CalenorDangoWelcome shared] onScreenHookEvent]; });
    }
}

// 在面板子树里找玻璃 fx（UIVisualEffectView）；tag 为 Theme.m 文件内私有常量，按类定位等价。
static UIVisualEffectView *CalenorWelcomeFxInPanel(UIView *panel) {
    for (UIView *sv in panel.subviews) {
        if ([sv isKindOfClass:[UIVisualEffectView class]]) return (UIVisualEffectView *)sv;
    }
    return nil;
}

static CGFloat CalenorWelcomeVeilAlpha(UIView *panel) {
    UIView *veil = [CalenorTheme veilViewInPanel:panel];
    return veil.backgroundColor ? CGColorGetAlpha(veil.backgroundColor.CGColor) : -1.0;
}

// R1：穿透兜底——hitTest 一律返回 nil；配合 userInteractionEnabled=NO、不 makeKey（沿用 Calenor.m:262 悬浮球惯例）。
@interface CalenorWelcomeWindow : UIWindow
@end
@implementation CalenorWelcomeWindow
- (nullable UIView *)hitTest:(CGPoint)point withEvent:(nullable UIEvent *)event { return nil; }
@end

@implementation CalenorDangoWelcome

- (instancetype)init {
    self = [super init];
    if (self) {
        _worldCardArmed = YES; // 卡B 初始武装，首次进入世界可弹
        _playerProxyTimestamp = -1.0;
        _playerProxyToTriggerMs = -1.0;
        _cameraReadyToTriggerMs = -1.0;
        _playerProxyKind = @"validated primaryPlayer";
        _suppressReasonDetail = @"";
        _lastWorldCardGlassStyle = @"light_frost";
        // F3 门：HUD hook 信号 或 世界内复合信号（渲染心跳活跃 + 视角真实转动）；无信号不弹，无眼位/绕轨/稳定窗回退。
        _worldEntrySignal = @"R32 gate: camera world-ready + player input latch + loading screen closed (non-loading screen + 5 consecutive ready frames); fires every world entry, no process-level one-shot lock";
        _welcomeTriggerSource = @"no_confirmed_signal";
        _currentScreenName = @"";
        _screenHookInstalled = NO;
        _namespaceHookInstalled = NO;
        _substrateAvailable = NO;
        _resolvedCandidate = @"";
        _welcomeVisibleState = @"hidden";
        _welcomeCancelReason = @"";
        _cardLocked = NO;
        _holdStartTimestamp = 0.0;
        _holdEndTimestamp = 0.0;
        _actualHoldMs = -1;
        _cameraMovedOnce = NO;
        _renderHeartbeatSeen = NO;
        _touchRotationSeen = NO;
        _playerInputSeen = NO; // R25 A 方案：玩家"动过一次"latch
        _hasProbeOrigin = NO;
        _worldCardShown = NO;  // R32：无进程级一次性锁；初始未弹
        _loginTagLabel = nil;
        _state = CalenorWelcomeStateIdle; // R25：单一状态机起点
        // R20：文案池规模 + 洗牌队列（最近 8 条持久化避重）
        NSArray<NSString *> *pool = CalenorWelcomePool();
        _welcomeQuoteCount = pool.count;
        _welcomeQuotePoolMode = @"shuffle_queue_persist12_norepeat";
        _repeatDistance = -1;
        _lastFiredQuoteIndex = -1;
        _recentQuoteIndexes = [NSMutableArray array];
        _shuffleQueue = [NSMutableArray array];
        NSArray *saved = [[CalenorConfig shared] objectForKey:@"welcome_quote_recent12" default:nil];
        if (![saved isKindOfClass:[NSArray class]]) {
            saved = [[CalenorConfig shared] objectForKey:@"welcome_quote_recent8" default:nil]; // 兼容旧窗口
        }
        if ([saved isKindOfClass:[NSArray class]]) {
            for (id v in saved) {
                if (![v isKindOfClass:[NSNumber class]]) continue;
                NSInteger idx = [v integerValue];
                if (idx >= 0 && idx < (NSInteger)pool.count) [_recentQuoteIndexes addObject:@(idx)]; // 池变小后丢弃越界旧索引
            }
        }
        while (_recentQuoteIndexes.count > 12) [_recentQuoteIndexes removeObjectAtIndex:0];
        [self refillShuffleQueue];
    }
    return self;
}

// 重建洗牌队列：剔除持久化的最近 8 条；用尽或兜底时重来。仅在弹卡/初始化时调用，零逐帧开销。
- (void)refillShuffleQueue {
    NSUInteger poolCount = CalenorWelcomePool().count;
    NSMutableSet<NSNumber *> *recent = [NSMutableSet setWithArray:_recentQuoteIndexes];
    NSMutableArray<NSNumber *> *candidates = [NSMutableArray array];
    for (NSUInteger i = 0; i < poolCount; i++) {
        NSNumber *n = @(i);
        if (![recent containsObject:n]) [candidates addObject:n];
    }
    if (candidates.count == 0) { // 池小于避重窗口的兜底：保留最近 1 条之外重新洗牌
        [_recentQuoteIndexes removeAllObjects];
        for (NSUInteger i = 0; i < poolCount; i++) [candidates addObject:@(i)];
    }
    // 去掉上次刚弹的条目（防止洗牌把同一句放队尾导致连播）
    if (_lastFiredQuoteIndex >= 0 && candidates.count > 1) {
        NSNumber *last = @(_lastFiredQuoteIndex);
        NSUInteger pos = [candidates indexOfObject:last];
        if (pos != NSNotFound) [candidates removeObjectAtIndex:pos];
    }
    // Fisher–Yates 洗牌（arc4random_uniform）
    for (NSInteger i = (NSInteger)candidates.count - 1; i > 0; i--) {
        NSInteger j = (NSInteger)arc4random_uniform((uint32_t)(i + 1));
        [candidates exchangeObjectAtIndex:i withObjectAtIndex:j];
    }
    _shuffleQueue = candidates;
}

+ (instancetype)shared {
    static CalenorDangoWelcome *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ inst = [[CalenorDangoWelcome alloc] init]; });
    return inst;
}

- (void)install {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self install]; });
        return;
    }
    [self startEntryTimerIfNeeded];

    // -41 R12 卡B：订阅相机状态变化通知（GameCamera.m:118 已发、原无消费者）；通知到达即采样一次，
    // 消除 0.5s 轮询节拍造成的最多 0.5s 延迟；守卫仍 Ready && world!=0 && client!=0，以当帧 CopyCamera 输出为准。
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(onCameraStatusDidChange:)
                                                 name:CalenorGameCameraStatusDidChangeNotification
                                               object:nil];
    // 真后台：取消在弹卡片并收尾；生命周期锁定后仅此一路径可提前收尾，失活/HUD 切换/信号掉线均不取消。
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserver:self selector:@selector(onAppDidEnterBackground:) name:UIApplicationDidEnterBackgroundNotification object:nil];

    // F2：运行时多候选探测屏幕切换 hook；解析不到不装、不崩，HUD 快源不可用，转由世界内复合信号判定。
    CalenorWelcomeInstallScreenHooks();
    _screenHookInstalled = gWelcomePushHookInstalled;
    _namespaceHookInstalled = gWelcomeNamespaceHookInstalled;
    _substrateAvailable = gWelcomeSubstrateAvailable;
    _resolvedCandidate = [NSString stringWithUTF8String:gWelcomeResolvedCandidate];
    // install 阶段不主动拉取 MG 复合状态；首轮采样再由 currentTriggerSource 判定。
    _welcomeTriggerSource = @"no_confirmed_signal";
}

- (void)startEntryTimerIfNeeded {
    if (_entryTimer) return;
    _idleTickPaused = NO;
    __weak typeof(self) weakSelf = self;
    _entryTimer = [NSTimer scheduledTimerWithTimeInterval:kWelcomeEntryPollInterval repeats:YES block:^(__unused NSTimer *timer) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        // 世界内且卡已释放：隔 tick 采样（等效 1Hz）；其余时段 0.5s 节拍。
        static NSUInteger skip = 0;
        if (strongSelf->_inWorld && !strongSelf->_card) { if ((skip++ & 1) == 0) return; }
        else skip = 0;
        [strongSelf sampleWorldEntry];
    }];
    [[NSRunLoop mainRunLoop] addTimer:_entryTimer forMode:NSRunLoopCommonModes];
}

- (void)pauseEntryTimer {
    [_entryTimer invalidate];
    _entryTimer = nil;
    _idleTickPaused = YES;
}

- (void)resumeEntryTimerIfIdle {
    if (_idleTickPaused && !_entryTimer) [self startEntryTimerIfNeeded];
}

- (void)onScreenHookEvent {
    [self resumeEntryTimerIfIdle];
    [self sampleWorldEntry];
}

// -41 R12：相机状态变化通知 → 立即采样一次（通知在主线程事件流内发出；sampleWorldEntry 内部仍当帧 CopyCamera 取 world/client）。
- (void)onCameraStatusDidChange:(__unused NSNotification *)note {
    // 始终异步回到下一轮 main runloop，避免 CopyFrame 的状态通知重入采样/显示帧探针。
    dispatch_async(dispatch_get_main_queue(), ^{
        [self resumeEntryTimerIfIdle];
        [self sampleWorldEntry];
    });
}

// 真后台：在弹卡片立即取消收尾；生命周期锁定后这是唯一可提前收尾的外部路径。
- (void)onAppDidEnterBackground:(__unused NSNotification *)note { [self cancelCardWithReason:@"background"]; }

- (void)cancelCardWithReason:(NSString *)reason {
    if (!_cardVisible && !_card) return;
    _welcomeCancelReason = reason ?: @"cancelled";
    _welcomeVisibleState = @"cancelled";
    [self cleanupCard];
}

#pragma mark - 世界进入探测

- (void)stopWorldReadyProbe {
    [_worldReadyLink invalidate];
    _worldReadyLink = nil;
    _visibleReadyFrames = 0;
}

- (void)beginWorldReadyProbeWithFrame:(const CalenorGameCameraFrame *)frame {
    [self stopWorldReadyProbe];
    _hudGateSince = 0.0;
    _visibleReadyFrames = 0;
    _worldReadyLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(worldReadyProbeTick)];
    if ([_worldReadyLink respondsToSelector:@selector(setPreferredFramesPerSecond:)]) {
        _worldReadyLink.preferredFramesPerSecond = kWelcomeProbeHz;
    }
    [_worldReadyLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
}

// R20-P0：相机基础就绪 = Ready + 三类指针非空 + 矩阵有限/正交（仅作真实 HUD 门内的配套 sanity，不单独构成触发）。
static BOOL CalenorWelcomeCameraReady(CalenorGameCameraStatus status, const CalenorGameCameraFrame *frame, CalenorWLCamera camera) {
    if (status != CalenorGameCameraReady) return NO;
    if (frame->world == 0 || frame->client == 0 || frame->player == 0) return NO;
    return CalenorWLIsValidCamera(camera);
}

// R23：HUD 屏幕不再作为触发门（用户要求）。
// 旧逻辑只要 JSON 屏幕 == hud_screen 就放行 → 加载画面也算 HUD 屏幕，卡就在 loading 阶段弹出来。
// 保留本函数只为诊断标签，一律返回 NO；触发改由「世界就绪 + 玩家真的动了一下」的复合信号决定。
- (BOOL)screenGateActive {
    return NO;
}

// F3 世界内复合信号（独立于 HUD hook，可单独可用）：① 渲染心跳活跃（最近 ~0.5s 有 GLES 心跳或 Metal present）
// ② 视角至少一次真实转动（相机 yaw/pitch 增量 或 MG 触摸旋转 latch）。只读 MG 状态接口，不改 MG。
// 心跳为渲染线程常驻钩子，不再要求模糊 masterEnabled；本门也不自动开启 master。
- (BOOL)compositeWorldSignalActive {
    MGBlurEngine *mg = [MGBlurEngine sharedEngine];
    BOOL heartbeat = mg.renderHeartbeatActive;
    if (heartbeat) _renderHeartbeatSeen = YES;
    BOOL touchRotated = mg.touchRotationSeen;
    if (touchRotated) _touchRotationSeen = YES;
    BOOL cameraRotated = mg.cameraDrivenLast
        || fabs(mg.lastDeltaYaw) > kWelcomeRotationEps
        || fabs(mg.lastDeltaPitch) > kWelcomeRotationEps;
    if (cameraRotated) _cameraMovedOnce = YES;
    return heartbeat && (touchRotated || cameraRotated);
}

// R25 欢迎卡 A 方案：玩家"动过一次"就永久成立（latch）。
// 旧门要求「渲染心跳活跃 且 视角持续转动满 0.25 秒」，玩家转一下停一下就永远凑不满 → 时灵时不灵。
// 现在：任一真实输入成立过一次即放行，且不依赖渲染心跳。来源三选一：
//   ① 触摸旋转 latch（mg.touchRotationSeen）
//   ② 相机被游戏驱动（mg.cameraDrivenLast）或视角增量超阈值
//   ③ 玩家位置变化（走/跳）——由 worldReadyProbeTick 用相机原点差分置位 _playerInputSeen
- (BOOL)playerInputSeen {
    if (_playerInputSeen) return YES;
    MGBlurEngine *mg = [MGBlurEngine sharedEngine];
    if (mg.touchRotationSeen) { _touchRotationSeen = YES; _playerInputSeen = YES; return YES; }
    BOOL cameraRotated = mg.cameraDrivenLast
        || fabs(mg.lastDeltaYaw) > kWelcomeRotationEps
        || fabs(mg.lastDeltaPitch) > kWelcomeRotationEps;
    if (cameraRotated) { _cameraMovedOnce = YES; _playerInputSeen = YES; return YES; }
    return NO;
}

// 实际触发来源（R25 A 方案）：只看玩家输入闩锁，不再依赖 HUD 屏幕门或渲染心跳。
- (NSString *)currentTriggerSource {
    if ([self playerInputSeen]) return @"player_input";
    return @"world_ready_waiting_input";
}

- (void)worldReadyProbeTick {
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) {
        _visibleReadyFrames = 0;
        return;
    }
    CalenorWLCamera camera = {0};
    CalenorGameCameraFrame frame = {0};
    CalenorGameCameraStatus status = CalenorGameCameraCopyFrame(&camera, &frame);
    BOOL ready = CalenorWelcomeCameraReady(status, &frame, camera);
    _currentScreenName = [NSString stringWithUTF8String:gWelcomeCurrentScreen];
    // R25 单一状态机：只有 Armed 状态允许探针继续；其它状态一律收摊，避免与淡出定时器/清理打架。
    if (_state != CalenorWelcomeStateArmed) { [self stopWorldReadyProbe]; return; }
    // 世界掉线（退出世界 / 切后台 / 指针失效）→ 退回轮询重新武装
    if (!ready) {
        _hudGateSince = 0.0;
        _hasProbeOrigin = NO; // 世界掉线后原点不可信，重新取基准
        [self stopWorldReadyProbe];
        [self sampleWorldEntry];
        return;
    }
    // R32 要求1：「加载界面已关闭」硬门。当前屏幕为加载/进度类 → 帧数清零、不放行；
    // 屏幕名缺失（hook 未装上）时不据此拦截，改由下面的连续就绪帧数门槛兜底。
    NSString *screenName = CalenorWelcomeCurrentScreenName();
    if (CalenorWelcomeScreenNameIsLoading(screenName)) {
        _visibleReadyFrames = 0;
        self.suppressReasonDetail = @"loading_screen_open";
        return;
    }
    _visibleReadyFrames++;
    // 连续 N 帧就绪且无加载屏幕名才算真正可见（N=kWelcomeReadyFrameThreshold，探针 10Hz ≈ 0.5s 去抖）。
    if (_visibleReadyFrames < kWelcomeReadyFrameThreshold) {
        self.suppressReasonDetail = @"waiting_visible_frames";
        return;
    }
    // R25 A 方案补充：玩家位置变化（走/跳/被推）也算"动过一次"，不必非得转视角。
    // 阈值 2cm（平方 0.0004），避开浮点抖动造成的假阳性。
    if (_hasProbeOrigin) {
        float dx = frame.origin[0] - _lastProbeOrigin[0];
        float dy = frame.origin[1] - _lastProbeOrigin[1];
        float dz = frame.origin[2] - _lastProbeOrigin[2];
        if (dx * dx + dy * dy + dz * dz > 0.0004f) _playerInputSeen = YES;
    }
    _lastProbeOrigin[0] = frame.origin[0];
    _lastProbeOrigin[1] = frame.origin[1];
    _lastProbeOrigin[2] = frame.origin[2];
    _hasProbeOrigin = YES;
    // R32 触发三条件齐备：①世界就绪（相机 Ready + 指针非空 + 矩阵有效）②玩家动过一次 ③加载界面已关闭
    // （非加载/进度屏 + 连续 N 帧可见）。三者齐备的瞬间立即弹卡。
    if (![self playerInputSeen]) {
        self.suppressReasonDetail = @"waiting_player_input";
        return;
    }
    [self fireWorldCardWithFrame:frame];
}

- (void)fireWorldCardWithFrame:(CalenorGameCameraFrame)frame {
    [self stopWorldReadyProbe];
    if (!_worldCardArmed || _cardVisible || _state != CalenorWelcomeStateArmed) return;
    _worldCardArmed = NO;
    _worldCardShown = YES; // R32：仅标记“当前世界会话已弹”，离世界即复位；不再是进程级一次性锁
    _lastFiredWorld = frame.world;
    _inWorld = YES;
    self.cameraReadyToTriggerMs = (CACurrentMediaTime() - self.cameraReadyTimestamp) * 1000.0;
    self.playerProxyToTriggerMs = self.playerProxyTimestamp > 0 ? (CACurrentMediaTime() - self.playerProxyTimestamp) * 1000.0 : -1.0;
    self.suppressReasonDetail = @"";
    _welcomeCancelReason = @"";
    _welcomeVisibleState = @"entering";
    _state = CalenorWelcomeStateEntering; // R25 状态机：进入淡入
    [self showWelcomeCard];
}

- (void)sampleWorldEntry {
    // F5 生命周期锁：卡片一旦触发即锁定展示；后续 HUD/相机/触摸信号掉线、屏幕切换都不再取消/清理，
    // 仅真后台 onAppDidEnterBackground 可提前收尾。
    if (_cardLocked) {
        _currentScreenName = [NSString stringWithUTF8String:gWelcomeCurrentScreen];
        [self updateLoginTagLabel];
        return;
    }
    CalenorWLCamera camera = {0};
    CalenorGameCameraFrame frame = {0};
    CalenorGameCameraStatus status = CalenorGameCameraCopyFrame(&camera, &frame);
    BOOL base = CalenorWelcomeCameraReady(status, &frame, camera);
    NSString *screenName = CalenorWelcomeCurrentScreenName();
    BOOL menuScreen = CalenorWelcomeScreenNameIsLoginMenu(screenName);
    // R32 要求1/2：进入世界 = 相机世界就绪 且 当前不在登录/主菜单屏；加载/进度屏由探针内的“加载界面已关闭”硬门拦截。
    BOOL entered = base && !menuScreen;
    _currentScreenName = screenName ?: @"";
    _welcomeTriggerSource = [self currentTriggerSource];

    if (entered) {
        BOOL edge = !_lastEntered;
        BOOL ptrEdge = frame.world != _lastWorld || frame.client != _lastClient || frame.player != _lastPlayer;
        if (edge || ptrEdge) {
            [self stopWorldReadyProbe];
            // R25 状态机：只有空闲/终态才允许清理残留卡；展示中/淡出中一律不碰（由状态机自己走完）
            if ((_state == CalenorWelcomeStateIdle || _state == CalenorWelcomeStateDone) && _card) [self cleanupCard];
            _worldCardArmed = YES;
            _state = CalenorWelcomeStateArmed; // R25 状态机：世界就绪，等玩家动一下
            _inWorld = NO;
            self.cameraReadyTimestamp = CACurrentMediaTime();
            self.playerProxyTimestamp = -1.0;
        }
        if (edge) _worldEnterEdgeCount++;
        _lastEntered = YES;
        _inWorld = YES;
        _lastWorld = frame.world;
        _lastClient = frame.client;
        _lastPlayer = frame.player;
        self.playerProxyNonzero = YES;
        if (self.playerProxyTimestamp < 0) self.playerProxyTimestamp = CACurrentMediaTime();
        if (_worldCardArmed && !_cardVisible && !_worldReadyLink) {
            [self beginWorldReadyProbeWithFrame:&frame];
        }
    } else {
        // R32 要求2：离开世界（相机 status 回落到 NoWorld/掉线/指针失效，或屏幕切回标题/主菜单）→
        // 重置世界卡锁（_worldCardShown、_worldCardArmed）并重新武装世界就绪探针；下次进世界再次满足
        // 「世界就绪 + 玩家动过 + 加载界面关闭」立即弹。进程重启后自然属首次进世界，同样会弹。
        [self stopWorldReadyProbe];
        _lastEntered = NO;
        _inWorld = NO;
        _worldCardArmed = YES;
        _worldCardShown = NO;        // 解除进程级一次性锁
        _playerInputSeen = NO;       // 玩家输入 latch 随离世界复位，下次进世界需重新动过
        _hasProbeOrigin = NO;
        if (_state == CalenorWelcomeStateArmed || _state == CalenorWelcomeStateIdle) _state = CalenorWelcomeStateIdle;
        _hudGateSince = 0.0;
        _cameraMovedOnce = NO;
        _renderHeartbeatSeen = NO;
        _touchRotationSeen = NO;
        _lastWorld = 0;
        _lastClient = 0;
        _lastPlayer = 0;
        self.playerProxyNonzero = NO;
        self.playerProxyTimestamp = -1.0;
        self.suppressReasonDetail = base ? @"menu_screen" : @"world_not_ready";
        [self ensureWindow];
    }
    [self updateLoginTagLabel];
}

#pragma mark - 窗口与固定小字

- (void)ensureWindow {
    if (_window) return;
    CGRect bounds = CalenorScreenBounds(nil);
    _window = [[CalenorWelcomeWindow alloc] initWithFrame:bounds];
    _window.windowLevel = UIWindowLevelStatusBar + 10.0; // 游戏之上、灵动岛(+20)之下
    _window.backgroundColor = [UIColor clearColor];
    _window.userInteractionEnabled = NO;
    UIViewController *vc = [[UIViewController alloc] init];
    vc.view.backgroundColor = [UIColor clearColor];
    _window.rootViewController = vc;
    if (@available(iOS 13.0, *)) _window.windowScene = CalenorActiveWindowScene();
    CalenorNeuterWindowGates(_window);
    // -40 R11 根因1：UIWindow 默认 hidden=YES；不显式置 NO，rootViewController 视图（登录卡/小字）整体不上屏。
    // 注：未调用 makeKeyAndVisible（与既有分区"不 makeKeyWindow"约定一致）；若真机仍不上屏，回退方案见改动说明【假设】A1。
    _window.hidden = NO;
    // R1：启动 0.5s 时机 scene 可能未 active；scene 为 nil 时挂一次性激活重试（参照 Calenor.m:267-274 boot observer 思路）。
    if (@available(iOS 13.0, *)) {
        if (!_window.windowScene) {
            NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
            [nc addObserver:self selector:@selector(reattachScene) name:UISceneDidActivateNotification object:nil];
            [nc addObserver:self selector:@selector(reattachScene) name:UIApplicationDidBecomeActiveNotification object:nil];
        }
    }
    [self ensureLoginTagLabel];
    [self updateLoginTagLabel];
}

#pragma mark - 登录页底部小字（R32 要求3）

// 懒建底部小字；宿主 = 本插件欢迎窗 rootViewController.view（与世界卡同一悬浮穿透窗，不另建宿主窗、不改 Overlay/LayerHost）。
- (void)ensureLoginTagLabel {
    if (_loginTagLabel) return;
    UIView *host = _window.rootViewController.view;
    if (!host) return;
    BOOL pad = UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad;
    UILabel *label = [[UILabel alloc] init];
    label.text = [NSString stringWithFormat:@"欢迎您使用 %@", CalenorWelcomeBrandDisplayName()];
    label.font = [UIFont systemFontOfSize:pad ? 12.0 : 11.0 weight:UIFontWeightRegular];
    label.textColor = [UIColor colorWithWhite:1.0 alpha:0.55]; // 半透明灰白
    label.textAlignment = NSTextAlignmentCenter;
    label.numberOfLines = 1;
    label.userInteractionEnabled = NO; // 小字不拦截触摸；整窗 hitTest 恒 nil 穿透
    [label sizeToFit];
    CGFloat sideInset = pad ? 24.0 : 16.0;
    CGFloat bottomPad = pad ? 28.0 : 20.0;
    CGFloat hostH = host.bounds.size.height;
    CGFloat y = hostH - label.bounds.size.height - bottomPad;
    if (@available(iOS 11.0, *)) y -= _window.safeAreaInsets.bottom;
    label.frame = CGRectMake(sideInset, MAX(8.0, y),
                             MAX(0.0, host.bounds.size.width - 2.0 * sideInset),
                             label.bounds.size.height);
    label.autoresizingMask = UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleWidth;
    label.hidden = YES;
    [host addSubview:label];
    _loginTagLabel = label;
}

// 显隐判定：仅登录/主菜单类屏幕显示；进世界、其它界面或屏幕名缺失（hook 未采样到）一律隐藏。
- (void)updateLoginTagLabel {
    NSString *screenName = CalenorWelcomeCurrentScreenName();
    BOOL show = CalenorWelcomeScreenNameIsLoginMenu(screenName);
    if (!show) { _loginTagLabel.hidden = YES; return; }
    [self ensureWindow];
    [self ensureLoginTagLabel];
    _loginTagLabel.hidden = NO;
}

#pragma mark - 登录欢迎卡（-40 R11）

- (BOOL)windowCreated { return _window != nil; }
- (BOOL)windowHidden { return _window ? _window.hidden : YES; }
- (BOOL)windowSceneSet { return _window.windowScene != nil; }
- (CGFloat)windowLevel { return _window ? _window.windowLevel : 0.0; }
- (CGRect)windowBounds { return _window ? _window.bounds : CGRectZero; }
- (NSInteger)cardTriggerCount { return _cardTriggerCount; }
- (BOOL)worldCardArmed { return _worldCardArmed; }
- (NSUInteger)worldEnterEdgeCount { return _worldEnterEdgeCount; }
- (uintptr_t)lastFiredWorldPtr { return _lastFiredWorld; }

// R1：scene 就绪重试——激活通知到达后补绑 windowScene；成功即注销两个一次性观察。
- (void)reattachScene {
    if (!_window) return;
    if (@available(iOS 13.0, *)) {
        if (!_window.windowScene) _window.windowScene = CalenorActiveWindowScene();
        if (_window.windowScene) {
            NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
            [nc removeObserver:self name:UISceneDidActivateNotification object:nil];
            [nc removeObserver:self name:UIApplicationDidBecomeActiveNotification object:nil];
        }
    }
    _window.hidden = NO;
    [self updateLoginTagLabel];
}
- (BOOL)lastWorldCardFxOn { return _worldCardFxOn; }
- (CGFloat)lastWorldCardVeilAlpha { return _worldCardVeilAlpha; }
- (BOOL)worldCardVisible { return _cardVisible; }
- (nullable NSString *)lastWorldCardGlassStyle { return _lastWorldCardGlassStyle; }
- (NSUInteger)welcomeQuoteCount { return _welcomeQuoteCount; }
- (NSInteger)welcomeQuoteRepeatDistance { return _repeatDistance; }
- (nullable NSString *)welcomeQuotePoolMode { return _welcomeQuotePoolMode; }

#pragma mark - 欢迎卡

- (UIImage *)dustSprite {
    if (_dustSprite) return _dustSprite;
    CGSize size = CGSizeMake(32.0, 32.0);
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size];
    _dustSprite = [renderer imageWithActions:^(UIGraphicsImageRendererContext *renderContext) {
        CGContextRef cg = renderContext.CGContext;
        NSArray *colors = @[
            (__bridge id)[UIColor colorWithRed:1.00 green:0.82 blue:0.95 alpha:1.0].CGColor,
            (__bridge id)[UIColor colorWithRed:0.72 green:0.58 blue:1.00 alpha:0.55].CGColor,
            (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor,
        ];
        CGGradientRef gradient = CGGradientCreateWithColors(nil, (__bridge CFArrayRef)colors, NULL);
        CGPoint center = CGPointMake(16.0, 16.0);
        CGContextDrawRadialGradient(cg, gradient, center, 0.0, center, 16.0,
                                    kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation);
        CGGradientRelease(gradient);
    }];
    return _dustSprite;
}

// R20-P0：标题后一层糖果径向柔光 sprite（accent → 粉 → 薄荷，中心低透 → 边缘透明）；预渲染一次缓存。
- (UIImage *)glowSprite {
    if (_glowSprite) return _glowSprite;
    CGSize size = CGSizeMake(96.0, 96.0);
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = 2.0;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:fmt];
    // R32 P0-2：柔光改白色径向渐变，去掉 accent 彩色晕光。
    CGFloat ar = 1.0, ag = 1.0, ab = 1.0;
    _glowSprite = [renderer imageWithActions:^(UIGraphicsImageRendererContext *renderContext) {
        CGContextRef cg = renderContext.CGContext;
        NSArray *colors = @[
            (__bridge id)[UIColor colorWithRed:ar green:ag blue:ab alpha:0.30].CGColor,
            (__bridge id)[UIColor colorWithRed:1.00 green:1.00 blue:1.00 alpha:0.14].CGColor,
            (__bridge id)[UIColor colorWithRed:1.00 green:1.00 blue:1.00 alpha:0.0].CGColor,
        ];
        CGGradientRef g = CGGradientCreateWithColors(nil, (__bridge CFArrayRef)colors, NULL);
        CGPoint c = CGPointMake(48.0, 48.0);
        CGContextDrawRadialGradient(cg, g, c, 0.0, c, 48.0,
                                    kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation);
        CGGradientRelease(g);
    }];
    return _glowSprite;
}

- (void)addGlowToCard {
    CGFloat margin = 10.0;
    _cardGlow = [CALayer layer];
    _cardGlow.frame = CGRectInset(_card.bounds, -margin, -margin);
    _cardGlow.contents = (__bridge id)[self glowSprite].CGImage;
    _cardGlow.contentsGravity = kCAGravityResizeAspect;
    _cardGlow.opacity = 0.0;
    _cardGlow.compositingFilter = @"screenBlendMode";
    [_card.layer insertSublayer:_cardGlow atIndex:0];
    // 一次性淡入（不重复、不逐帧计算）；淡出随卡整体动画，释放时移除。
    CABasicAnimation *pulse = [CABasicAnimation animationWithKeyPath:@"opacity"];
    pulse.fromValue = @(0.0);
    pulse.toValue = @(0.12);
    pulse.duration = 0.45;
    [_cardGlow addAnimation:pulse forKey:@"welcome-glow-pulse"];
}

// R32 P0-2：外圈 hairline 改极淡白（α≈0.12），去掉 accent→粉→薄荷彩色描边；CAGradientLayer 圆角描边 mask，配置一次、无逐帧绘制。
- (void)addHairlineToCard {
    _cardHairline = [CAGradientLayer layer];
    _cardHairline.frame = _card.bounds;
    UIColor *white = [UIColor colorWithWhite:1.0 alpha:1.0];
    _cardHairline.colors = @[(id)white.CGColor, (id)white.CGColor, (id)white.CGColor];
    _cardHairline.locations = @[@0.0, @0.5, @1.0];
    CAShapeLayer *mask = [CAShapeLayer layer];
    mask.frame = _card.bounds;
    mask.path = [UIBezierPath bezierPathWithRoundedRect:CGRectInset(_card.bounds, 0.5, 0.5) cornerRadius:16.0].CGPath;
    mask.fillColor = nil;
    mask.strokeColor = [UIColor blackColor].CGColor;
    mask.lineWidth = 1.0;
    _cardHairline.mask = mask;
    _cardHairline.opacity = 0.12;
    [_card.layer addSublayer:_cardHairline];
}

- (NSString *)nextQuote {
    NSArray<NSString *> *pool = CalenorWelcomePool();
    if (pool.count == 0) return @"";
    if (_shuffleQueue.count == 0) [self refillShuffleQueue];
    NSNumber *idx = _shuffleQueue.lastObject;
    [_shuffleQueue removeLastObject];
    NSInteger i = idx.integerValue;
    if (i < 0 || i >= (NSInteger)pool.count || (i == _lastFiredQuoteIndex && _shuffleQueue.count > 0)) {
        if (_shuffleQueue.count == 0) [self refillShuffleQueue];
        idx = _shuffleQueue.lastObject; [_shuffleQueue removeLastObject];
        i = idx.integerValue;
    }

    // repeat_distance：本次与上次同条目的弹出距离；recent 窗口内查不到记 -1。
    if (_lastFiredQuoteIndex < 0) {
        _repeatDistance = -1;
    } else if (i == _lastFiredQuoteIndex) {
        _repeatDistance = 1;
    } else {
        _repeatDistance = -1;
        for (NSInteger k = (NSInteger)_recentQuoteIndexes.count - 1; k >= 0; k--) {
            if (_recentQuoteIndexes[k].integerValue == i) {
                _repeatDistance = (NSInteger)(_recentQuoteIndexes.count - k);
                break;
            }
        }
    }
    _lastFiredQuoteIndex = i;

    // 写入最近 12 条并持久化（避重窗口 8→12；仅弹卡时一次，零逐帧开销）。
    [_recentQuoteIndexes removeObject:idx];
    [_recentQuoteIndexes addObject:idx];
    while (_recentQuoteIndexes.count > 12) [_recentQuoteIndexes removeObjectAtIndex:0];
    [[CalenorConfig shared] setObject:[_recentQuoteIndexes copy] forKey:@"welcome_quote_recent12"];
    return pool[i];
}

- (void)showWelcomeCard {
    [self ensureWindow];
    [self cleanupCard];

    // R20-P0：按第一个空格拆两行；无空格则单行（文案池停顿一律用空格，不再裁标点）。
    NSString *raw = [self nextQuote];
    NSString *line1 = raw;
    NSString *line2 = nil;
    NSRange sep = [raw rangeOfString:@" "];
    if (sep.location != NSNotFound && sep.location > 0 && sep.location + 1 < raw.length) {
        line1 = [raw substringToIndex:sep.location];
        line2 = [raw substringFromIndex:sep.location + 1];
    }
    BOOL pad = UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad;
    // R32-W4：手机自适应——宽度随屏宽比例、长文案允许换行（行数设上限）、宽高整体放大一点。
    CGRect bounds = CalenorScreenBounds(nil);
    CGFloat bottomInset = kWelcomeInsetY;
    if (@available(iOS 11.0, *)) bottomInset += _window.safeAreaInsets.bottom;
    CGFloat safeMaxWidth = bounds.size.width - 2.0 * kWelcomeInsetX;
    CGFloat safeMaxHeight = bounds.size.height - bottomInset - kWelcomeInsetY;

    // 首行略大 semibold（主文字 labelColor）；次行 secondary 色、regular。
    CGFloat size1 = pad ? 18.0 : 16.0;
    CGFloat size2 = pad ? 14.0 : 12.5;
    UIFont *f1 = [UIFont systemFontOfSize:size1 weight:UIFontWeightSemibold];
    UIFont *f2 = line2 ? [UIFont systemFontOfSize:size2 weight:UIFontWeightRegular] : nil;
    CGFloat textX = pad ? 66.0 : 52.0;
    CGFloat rightPad = pad ? 26.0 : 20.0;
    CGFloat starSide = pad ? 52.0 : 40.0;
    CGFloat minWidth = pad ? 260.0 : 210.0;
    // 宽度随屏幕自适应：取屏宽比例，并设硬上限防过长。
    CGFloat maxWidth = MIN(safeMaxWidth, bounds.size.width * (pad ? 0.66 : 0.84));
    maxWidth = MIN(maxWidth, pad ? 560.0 : 430.0);
    CGFloat availTextW = MAX(1.0, maxWidth - textX - rightPad);
    NSInteger maxLines = 4; // 长文案行数上限：卡片可变长，但设上限防过高

    // 换行测量：每行按可用宽度折行，行数设上限。
    CGFloat l1h = ceil(f1.lineHeight);
    CGFloat l2h = f2 ? ceil(f2.lineHeight) : 0.0;
    CGRect r1 = [line1 boundingRectWithSize:CGSizeMake(availTextW, CGFLOAT_MAX)
                                    options:NSStringDrawingUsesLineFragmentOrigin
                                 attributes:@{NSFontAttributeName:f1} context:nil];
    NSInteger n1 = MAX(1, (NSInteger)ceil(r1.size.height / l1h));
    n1 = MIN(n1, maxLines);
    CGFloat w1 = ceil(MIN(r1.size.width, availTextW));
    CGFloat w2 = 0.0; NSInteger n2 = 0;
    if (line2) {
        CGRect r2 = [line2 boundingRectWithSize:CGSizeMake(availTextW, CGFLOAT_MAX)
                                        options:NSStringDrawingUsesLineFragmentOrigin
                                     attributes:@{NSFontAttributeName:f2} context:nil];
        n2 = MAX(1, (NSInteger)ceil(r2.size.height / l2h));
        n2 = MIN(n2, maxLines);
        w2 = ceil(MIN(r2.size.width, availTextW));
    }
    CGFloat longest = MAX(w1, w2);
    CGFloat h1 = n1 * l1h;                 // 首行折行后的总高
    CGFloat h2 = f2 ? n2 * l2h : 0.0;      // 次行折行后的总高
    CGFloat vPad = pad ? 32.0 : 26.0;
    CGFloat textBlockH = h1 + (line2 ? h2 + 4.0 : 0.0);
    CGFloat width = MIN(maxWidth, MAX(minWidth, textX + longest + rightPad));
    CGFloat height = textBlockH + vPad;
    NSInteger lineCount = n1 + n2;

    // 设备倍率：iPad / iPhone 同比放大；随后钳制在安全区内，不越界。
    CGFloat sizeScale = pad ? kWelcomePadScale : kWelcomePhoneScale;
    width *= sizeScale;
    height *= sizeScale;
    width = MIN(width, safeMaxWidth);
    height = MIN(height, MAX(0.0, safeMaxHeight));
    self.lastCardWidth = width; self.lastCardHeight = height; self.lastTextWidth = longest;
    self.lastLineCount = lineCount; self.lastCardShown = YES;
    CGRect frame = CGRectMake(bounds.size.width - width - kWelcomeInsetX,
                              bounds.size.height - height - bottomInset,
                              width, height);

    _card = [[UIView alloc] initWithFrame:frame];
    _card.userInteractionEnabled = NO;
    _card.backgroundColor = [UIColor clearColor];
    // 16pt 圆角浅色磨砂卡；masksToBounds=NO 以容纳低开销淡白投影。
    _card.layer.cornerRadius = 16.0;
    _card.layer.masksToBounds = NO;
    // R32 P0-2：外圈糖果投影改极淡白（α≈0.12），去掉 accent 青蓝/紫彩色环。
    _card.layer.shadowColor = [UIColor colorWithWhite:1.0 alpha:1.0].CGColor;
    _card.layer.shadowOpacity = 0.12;
    _card.layer.shadowRadius = 10.0;
    _card.layer.shadowOffset = CGSizeZero;
    _card.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:_card.bounds cornerRadius:16.0].CGPath;
    _cardTriggerCount++;
    // R20-P0：浅色磨砂——复用 Theme 玻璃 API 取 blur；veil 0.24（≤0.30）更通透，游戏背景透出。
    // 不改 Theme.m；若真机仍偏实，下调 kWelcomeVeilAlpha 即可。文字用近黑 labelColor 维持对比（不整块加白）。
    [[CalenorTheme shared] applyGlassToPanel:_card];
    UIView *wveil = [CalenorTheme veilViewInPanel:_card];
    wveil.backgroundColor = [UIColor colorWithRed:0.957 green:0.965 blue:0.980 alpha:kWelcomeVeilAlpha];
    // 世界欢迎卡玻璃实测快照（展示时采集，卡释放后保留供自检）
    UIVisualEffectView *worldFx = CalenorWelcomeFxInPanel(_card);
    _worldCardFxOn = (worldFx != nil && worldFx.effect != nil);
    _worldCardVeilAlpha = CalenorWelcomeVeilAlpha(_card);
    _lastWorldCardGlassStyle = @"light_frost";

    // 标题后一层糖果径向柔光（预渲染 sprite；CALayer 一次性淡入淡出，低开销）。
    [self addGlowToCard];
    // R32 P0-2：1pt 极淡白 hairline（α≈0.12；圆角描边 mask）。
    [self addHairlineToCard];

    CAShapeLayer *stars = [CAShapeLayer layer];
    stars.frame = CGRectMake(pad ? 14.0 : 10.0, (height - starSide) / 2.0, starSide, starSide);
    UIBezierPath *starPath = [UIBezierPath bezierPath];
    CGFloat su = starSide / 44.0;
    [starPath appendPath:CalenorFourPointStar(CGPointMake(22.0 * su, 22.0 * su), 13.0 * su, 3.8 * su)];
    [starPath appendPath:CalenorFourPointStar(CGPointMake(35.0 * su, 12.0 * su), 5.0 * su, 1.6 * su)];
    [starPath appendPath:CalenorFourPointStar(CGPointMake(10.0 * su, 34.0 * su), 4.5 * su, 1.4 * su)];
    stars.path = starPath.CGPath;
    stars.fillColor = [CalenorTheme shared].accentColor.CGColor;
    stars.opacity = 0.85;
    [_card.layer addSublayer:stars];

    // 两行左对齐，长文案允许换行（行数上限由上方测量控制），文字不再被截断。
    CGFloat textWidth = width - textX - rightPad;
    CGFloat blockY = (height - textBlockH) / 2.0;
    UILabel *quote1 = [[UILabel alloc] initWithFrame:CGRectMake(textX, blockY, textWidth, h1)];
    quote1.text = line1;
    quote1.numberOfLines = 0;
    quote1.lineBreakMode = NSLineBreakByWordWrapping;
    quote1.font = f1;
    quote1.textColor = [CalenorTheme labelColor];
    quote1.textAlignment = NSTextAlignmentLeft;
    [_card addSubview:quote1];
    if (line2) {
        UILabel *quote2 = [[UILabel alloc] initWithFrame:CGRectMake(textX, blockY + h1 + 2.0, textWidth, h2)];
        quote2.text = line2;
        quote2.numberOfLines = 0;
        quote2.lineBreakMode = NSLineBreakByWordWrapping;
        quote2.font = f2;
        quote2.textColor = [CalenorTheme secondaryLabelColor];
        quote2.textAlignment = NSTextAlignmentLeft;
        [_card addSubview:quote2];
    }

    [self addParticlesToCard:frame];

    // 糖果点缀提到内容层之上，避免被磨砂 veil/玻璃子层盖住：柔光 → 星簇 → 渐变描边最前。
    WelcomeLayerBringFront(_card.layer, _cardGlow);
    WelcomeLayerBringFront(_card.layer, stars);
    WelcomeLayerBringFront(_card.layer, _cardHairline);

    [_window.rootViewController.view addSubview:_card];
    _cardVisible = YES;
    _cardLocked = YES; // F5：触发即锁定生命周期，后续信号掉线/屏幕切换不再取消。
    _holdStartTimestamp = 0.0;
    _holdEndTimestamp = 0.0;
    _actualHoldMs = -1;

    _card.alpha = 0.0;
    _card.transform = CGAffineTransformMakeTranslation(36.0, 0.0); // 从右侧淡入，不遮挡加载过程
    _state = CalenorWelcomeStateEntering; // R25 状态机：cleanupCard 之后再确认一次进入态
    [UIView animateWithDuration:kWelcomeFadeInDuration delay:0.0 options:UIViewAnimationOptionCurveEaseOut animations:^{
        self->_card.alpha = 1.0;
        self->_card.transform = CGAffineTransformIdentity;
    } completion:^(__unused BOOL finished) {
        // R25 状态机：淡入完成才进入 Holding，淡出定时器只在这个状态创建（唯一创建点）
        if (self->_state != CalenorWelcomeStateEntering) return; // 期间被强制清理过 → 不再起定时器
        self->_state = CalenorWelcomeStateHolding;
        self->_welcomeVisibleState = @"held";
        self->_holdStartTimestamp = CACurrentMediaTime(); // 实测停留起点（淡入完成）
        __weak typeof(self) weakSelf = self;
        self->_cardFadeTimer = [NSTimer scheduledTimerWithTimeInterval:kWelcomeHoldSeconds repeats:NO block:^(__unused NSTimer *timer) {
            [weakSelf beginCardFadeOut];
        }];
        [[NSRunLoop mainRunLoop] addTimer:self->_cardFadeTimer forMode:NSRunLoopCommonModes]; // -37 J19：UITracking 下不延后
    }];
}

- (void)addParticlesToCard:(CGRect)cardFrame {
    NSMutableArray<CALayer *> *particles = [NSMutableArray arrayWithCapacity:kWelcomeParticleCount];
    UIImage *sprite = [self dustSprite];
    for (NSUInteger i = 0; i < kWelcomeParticleCount; i++) {
        CALayer *layer = [CALayer layer];
        CGFloat side = 6.0 + (arc4random_uniform(5) / 4.0); // 6..10pt
        layer.frame = CGRectMake(58.0 + arc4random_uniform((uint32_t)MAX(1.0, cardFrame.size.width - 86.0)),
                                 10.0 + arc4random_uniform((uint32_t)MAX(1.0, cardFrame.size.height - 20.0)), // -39 W3：随卡高
                                 side, side);
        layer.contents = (__bridge id)sprite.CGImage;
        layer.contentsGravity = kCAGravityResizeAspect;
        layer.opacity = 0.35 + (arc4random_uniform(20) / 100.0); // -43 R15：opacity≤0.55（彩光仅卡B，低开销）
        layer.compositingFilter = @"screenBlendMode"; // 加色混合柔光，避免廉价实色点
        [_card.layer addSublayer:layer];
        [particles addObject:layer];

        CGPoint drift = CGPointMake((CGFloat)(arc4random_uniform(17) - 8), -(CGFloat)(4 + arc4random_uniform(5)));
        CABasicAnimation *fade = [CABasicAnimation animationWithKeyPath:@"opacity"];
        fade.fromValue = @(layer.opacity);
        fade.toValue = @(0.12);
        fade.duration = kWelcomeStayDuration;
        CABasicAnimation *move = [CABasicAnimation animationWithKeyPath:@"position"];
        move.fromValue = [NSValue valueWithCGPoint:layer.position];
        move.toValue = [NSValue valueWithCGPoint:CGPointMake(layer.position.x + drift.x, layer.position.y + drift.y)];
        move.duration = kWelcomeStayDuration;
        [layer addAnimation:fade forKey:@"welcome-fade"];
        [layer addAnimation:move forKey:@"welcome-move"];
    }
    // -43 R16：卡片周边 ≤6 环境粒子；无 displayLink，CALayer 一次性漂移/淡出，释放即移除。
    UIView *ambientHost = _window.rootViewController.view;
    CGRect ambientBounds = ambientHost.bounds;
    for (NSUInteger i = 0; i < kWelcomeAmbientParticleCount; i++) {
        CALayer *layer = [CALayer layer];
        CGFloat side = 5.0 + (arc4random_uniform(4) / 3.0);
        CGFloat x = 0.0, y = 0.0;
        switch (arc4random_uniform(4)) {
            case 0: x = cardFrame.origin.x - 14.0 + arc4random_uniform(10); y = cardFrame.origin.y + arc4random_uniform((uint32_t)MAX(1.0, cardFrame.size.height)); break;
            case 1: x = cardFrame.origin.x + cardFrame.size.width + 4.0 + arc4random_uniform(10); y = cardFrame.origin.y + arc4random_uniform((uint32_t)MAX(1.0, cardFrame.size.height)); break;
            case 2: x = cardFrame.origin.x + arc4random_uniform((uint32_t)MAX(1.0, cardFrame.size.width)); y = cardFrame.origin.y - 14.0 + arc4random_uniform(10); break;
            default: x = cardFrame.origin.x + arc4random_uniform((uint32_t)MAX(1.0, cardFrame.size.width)); y = cardFrame.origin.y + cardFrame.size.height + 4.0 + arc4random_uniform(10); break;
        }
        x = MAX(side, MIN(ambientBounds.size.width - side, x));
        y = MAX(side, MIN(ambientBounds.size.height - side, y));
        layer.frame = CGRectMake(x, y, side, side);
        layer.contents = (__bridge id)sprite.CGImage;
        layer.contentsGravity = kCAGravityResizeAspect;
        layer.opacity = 0.25 + (arc4random_uniform(20) / 100.0); // ≤0.45，低于卡内粒子
        layer.compositingFilter = @"screenBlendMode";
        [ambientHost.layer addSublayer:layer];
        [particles addObject:layer];

        CGPoint drift = CGPointMake((CGFloat)(arc4random_uniform(13) - 6), -(CGFloat)(3 + arc4random_uniform(4)));
        CABasicAnimation *fade = [CABasicAnimation animationWithKeyPath:@"opacity"];
        fade.fromValue = @(layer.opacity);
        fade.toValue = @(0.10);
        fade.duration = kWelcomeStayDuration;
        CABasicAnimation *move = [CABasicAnimation animationWithKeyPath:@"position"];
        move.fromValue = [NSValue valueWithCGPoint:layer.position];
        move.toValue = [NSValue valueWithCGPoint:CGPointMake(layer.position.x + drift.x, layer.position.y + drift.y)];
        move.duration = kWelcomeStayDuration;
        [layer addAnimation:fade forKey:@"welcome-ambient-fade"];
        [layer addAnimation:move forKey:@"welcome-ambient-move"];
    }
    _particles = [particles copy];
}

- (NSTimeInterval)welcomeTotalLifetimeS { return kWelcomeTotalLifetime; }
- (NSTimeInterval)welcomeHudGateDelayS { return kWelcomeHudGateDelay; }
- (double)welcomeProbeHzCurrent { return _worldReadyLink ? kWelcomeProbeHz : 0.0; }
- (BOOL)welcomeIdleTickPaused { return _idleTickPaused; }
- (BOOL)welcomeEntryTimerActive { return _entryTimer != nil; }
- (NSUInteger)welcomeParticleAllocPerFrame { return 0; }
- (NSUInteger)welcomeParticleCountOneShot { return kWelcomeParticleCount + kWelcomeAmbientParticleCount; }
- (NSUInteger)welcomeImplCount { return 1; }
- (nullable NSString *)welcomeTriggerScreen { return _currentScreenName ?: @""; }
- (nullable NSString *)welcomeTargetJsonScreen { return [NSString stringWithUTF8String:kWelcomeTargetJsonScreen]; }
- (BOOL)welcomeJsonEmbedded { return NO; }
- (nullable NSString *)welcomeVisibleState { return _welcomeVisibleState ?: @"hidden"; }
- (NSTimeInterval)welcomeHoldSeconds { return kWelcomeHoldSeconds; }
- (NSUInteger)welcomeActiveImplCount { return 1; }
- (NSInteger)welcomeActualHoldMs { return _actualHoldMs; }
- (nullable NSString *)welcomeCancelReason { return _welcomeCancelReason ?: @""; }
- (nullable NSString *)welcomeGateState {
    if (_cardVisible) return @"held";
    if ([self screenGateActive]) return @"hud_screen_visible";
    if ([self compositeWorldSignalActive]) return @"composite_active";
    return @"waiting_world_signal";
}
- (BOOL)welcomeRenderHeartbeatSeen {
    return _renderHeartbeatSeen || [MGBlurEngine sharedEngine].renderHeartbeatActive;
}
- (BOOL)welcomeTouchRotationSeen {
    return _touchRotationSeen || [MGBlurEngine sharedEngine].touchRotationSeen;
}
- (BOOL)welcomeCameraMovedOnce { return _cameraMovedOnce; }

- (void)beginCardFadeOut {
    // R25 状态机：只有 Holding 才允许开始淡出。定时器到点时若卡片已被强制清理（后台/退世界），
    // 状态已不是 Holding → 直接返回，不再对已释放的卡发动画（这就是「寿命改 5 秒后出现 bug」的根因）。
    if (_state != CalenorWelcomeStateHolding) return;
    _state = CalenorWelcomeStateFading;
    // 实测停留：淡入完成（held 起点）→ 淡出开始；不拿常量 5.0 冒充实测。
    _holdEndTimestamp = CACurrentMediaTime();
    if (_holdStartTimestamp > 0.0) {
        _actualHoldMs = (NSInteger)round((_holdEndTimestamp - _holdStartTimestamp) * 1000.0);
    } else {
        _actualHoldMs = -1;
    }
    _welcomeVisibleState = @"leaving";
    __weak typeof(self) weakSelf = self;
    [UIView animateWithDuration:kWelcomeFadeDuration delay:0.0 options:UIViewAnimationOptionCurveEaseIn animations:^{
        CalenorDangoWelcome *strongSelf = weakSelf;
        strongSelf->_card.alpha = 0.0;
    } completion:^(__unused BOOL finished) {
        CalenorDangoWelcome *strongSelf = weakSelf;
        if (!strongSelf) return;
        // R25 状态机：淡出动画结束时若已不是 Fading（期间被强制清理过），不再重复清理
        if (strongSelf->_state == CalenorWelcomeStateFading) [strongSelf cleanupCard];
        // R32：不再按“本次启动已弹过”暂停入口定时器；保留 0.5s 轮询，下次进世界可再次探测触发。
    }];
}

// 释放后扫描欢迎窗容器子树，统计残留 UIVisualEffectView（自检 welcome_card_released 用）。
- (NSInteger)countResidualEffectViews {
    UIView *host = _window.rootViewController.view;
    if (!host) return 0;
    NSInteger count = 0;
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:host];
    while (stack.count) {
        UIView *v = stack.lastObject;
        [stack removeLastObject];
        if ([v isKindOfClass:[UIVisualEffectView class]]) count++;
        [stack addObjectsFromArray:v.subviews];
    }
    return count;
}

- (void)cleanupCard {
    [_cardFadeTimer invalidate];
    _cardFadeTimer = nil;
    // 粒子层（卡内 + 周边环境）
    [_particles makeObjectsPerformSelector:@selector(removeFromSuperlayer)];
    _particles = nil;
    // 标题后糖果柔光层
    [_cardGlow removeFromSuperlayer];
    _cardGlow = nil;
    // 1pt 糖果渐变 hairline（含其描边 mask 子层随层释放）
    [_cardHairline removeFromSuperlayer];
    _cardHairline = nil;

    if (_card) {
        [_card.layer removeAllAnimations]; // 清残留 opacity/漂移/柔光动画
        // 显式移除玻璃 effect view 与其 veil 子层，不保留隐藏的 UIVisualEffectView。
        for (UIView *sv in [_card.subviews copy]) {
            if ([sv isKindOfClass:[UIVisualEffectView class]]) {
                UIVisualEffectView *fx = (UIVisualEffectView *)sv;
                [fx.contentView.subviews makeObjectsPerformSelector:@selector(removeFromSuperview)];
                [fx removeFromSuperview];
            }
        }
        _card.layer.shadowOpacity = 0.0;
        _card.layer.shadowPath = nil;
        [_card removeFromSuperview];
        _card = nil;
    }
    _cardVisible = NO;
    // R32：F5 生命周期锁只保护“展示期间”；卡片一旦移除即释放锁，允许下次进世界重新探测触发。
    _cardLocked = NO;
    // R32：清理后回到空闲态（Done 仅保留枚举兼容，不再作为“本次启动只弹一次”的终态）；
    // 迟到的定时器/动画回调仍由各自状态门挡掉。
    _state = CalenorWelcomeStateIdle;
    if (![_welcomeVisibleState isEqualToString:@"cancelled"]) _welcomeVisibleState = @"released";
    self.residualEffectViewCount = [self countResidualEffectViews];
}

@end

NS_ASSUME_NONNULL_END
