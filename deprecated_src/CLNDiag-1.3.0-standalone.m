// Calenor 诊断版（带崩溃记忆）
//
// 思路：屏幕在 1 秒内就没了，所以诊断信息不能只显示在屏幕上，必须落盘。
//   · 构造函数里用 POSIX 直接写文件（不碰 ObjC、不建 UI），写下「dylib 已加载」
//   · 每一步开始前先写文件再执行，崩在哪一步，文件里就停在那一行
//   · 下一次启动时发现上一轮没跑完，就把上一轮的日志原样显示在屏幕上，
//     并且不再跑任何有风险的步骤 —— 这时就可以截图了
//
// 也就是说：第一次打开会闪退，第二次打开就能看到死在哪一步。

#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreText/CoreText.h>
#import <CoreImage/CoreImage.h>
#import <objc/message.h>
#import <dlfcn.h>
#include <fcntl.h>
#include <unistd.h>
#include <string.h>

#pragma mark - 落盘日志（纯 POSIX，构造函数里也能安全调用）

static const char *kCurrentName = "CalenorDiag.current.log";
static const char *kCrashedName = "CalenorDiag.crashed.log";

static const char *DiagPath(const char *name) {
    static char buffers[4][256];
    static int index;
    char *buffer = buffers[index++ % 4];
    snprintf(buffer, 256, "/var/mobile/Library/Logs/%s", name);
    return buffer;
}

static int DiagOpenLog(void) {
    static int fd = -1;
    if (fd >= 0) { return fd; }
    fd = open(DiagPath(kCurrentName), O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0) {
        static char fallback[256];
        snprintf(fallback, sizeof(fallback), "/tmp/%s", kCurrentName);
        fd = open(fallback, O_WRONLY | O_CREAT | O_APPEND, 0644);
    }
    return fd;
}

static void DiagWrite(const char *format, ...) {
    char line[512];
    va_list args;
    va_start(args, format);
    vsnprintf(line, sizeof(line) - 2, format, args);
    va_end(args);
    size_t length = strlen(line);
    line[length] = '\n';
    line[length + 1] = '\0';
    int fd = DiagOpenLog();
    if (fd >= 0) { write(fd, line, length + 1); }
}

static char *DiagReadWholeFile(const char *path) {
    int fd = open(path, O_RDONLY);
    if (fd < 0) { return NULL; }
    off_t size = lseek(fd, 0, SEEK_END);
    if (size <= 0 || size > 256 * 1024) { close(fd); return NULL; }
    lseek(fd, 0, SEEK_SET);
    char *buffer = (char *)malloc((size_t)size + 1);
    ssize_t got = read(fd, buffer, (size_t)size);
    close(fd);
    if (got <= 0) { free(buffer); return NULL; }
    buffer[got] = '\0';
    return buffer;
}

/// 上一轮没跑到「全部通过」就退出，把它挪到 crashed.log，下次启动显示出来
static void DiagArchivePreviousRun(void) {
    const char *current = DiagPath(kCurrentName);
    if (access(current, F_OK) != 0) { return; }
    char *content = DiagReadWholeFile(current);
    BOOL finished = content != NULL && strstr(content, "全部通过") != NULL;
    if (content) { free(content); }
    if (finished) {
        unlink(current);
    } else {
        const char *crashed = DiagPath(kCrashedName);
        unlink(crashed);
        rename(current, crashed);
    }
}

#pragma mark - 屏幕日志

static UIWindow *gWindow;
static UITextView *gTextView;
static NSMutableArray<NSString *> *gLines;
static NSMutableArray *gKeepAlive;

static void DiagLog(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *line = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);

    DiagWrite("%s", line.UTF8String);
    NSLog(@"[CalenorDiag] %@", line);

    if (!gLines) { return; }
    [gLines addObject:line];
    gTextView.text = [gLines componentsJoinedByString:@"\n"];
}

#pragma mark - 资源

static NSURL *DiagBundleURL(NSString *fileName) {
    Dl_info info;
    if (dladdr((const void *)&DiagBundleURL, &info) == 0 || info.dli_fname == NULL) { return nil; }
    NSString *dir = [[NSString stringWithUTF8String:info.dli_fname] stringByDeletingLastPathComponent];
    NSString *path = [[dir stringByAppendingPathComponent:@"CalenorLaunch.bundle"] stringByAppendingPathComponent:fileName];
    return [NSFileManager.defaultManager fileExistsAtPath:path] ? [NSURL fileURLWithPath:path] : nil;
}

#pragma mark - 界面

@interface DiagViewController : UIViewController
@property (nonatomic, copy) void (^onContinue)(void);
@property (nonatomic) BOOL showsContinueButton;
@end

@implementation DiagViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithWhite:0.10 alpha:1.0];

    gTextView = [[UITextView alloc] initWithFrame:self.view.bounds];
    gTextView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    gTextView.editable = NO;
    gTextView.backgroundColor = UIColor.clearColor;
    gTextView.textColor = UIColor.whiteColor;
    gTextView.font = [UIFont monospacedSystemFontOfSize:14 weight:UIFontWeightRegular];
    gTextView.contentInset = UIEdgeInsetsMake(56, 20, 20, 20);
    gTextView.text = @"";
    [self.view addSubview:gTextView];

    if (self.showsContinueButton) {
        UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
        button.frame = CGRectMake(20, CGRectGetHeight(self.view.bounds) - 90, CGRectGetWidth(self.view.bounds) - 40, 54);
        button.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleTopMargin;
        button.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.16];
        button.layer.cornerRadius = 27;
        [button setTitle:@"点这里继续测试" forState:UIControlStateNormal];
        [button setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        [button addTarget:self action:@selector(tapped) forControlEvents:UIControlEventTouchUpInside];
        [self.view addSubview:button];
    }
}

- (void)tapped {
    if (self.onContinue) { self.onContinue(); }
}

@end

#pragma mark - 步骤

typedef void (^DiagBlock)(void);

static NSArray<NSDictionary *> *gSteps;
static NSUInteger gNext;

static void DiagRunNext(void) {
    if (gNext >= gSteps.count) {
        DiagLog(@"—— 全部通过，没有一步崩 ——");
        return;
    }
    NSDictionary *step = gSteps[gNext];
    NSString *title = step[@"title"];
    DiagBlock block = step[@"block"];
    NSUInteger index = gNext + 1;
    gNext += 1;

    DiagLog(@"%lu. %@ …", (unsigned long)index, title);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        @try {
            block();
            DiagLog(@"    ✓ %@", title);
        } @catch (NSException *exception) {
            DiagLog(@"    ✗ %@ 抛异常 %@: %@", title, exception.name, exception.reason);
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            DiagRunNext();
        });
    });
}

static void DiagBuildSteps(void) {
    gSteps = @[
        @{ @"title": @"注册字体", @"block": ^{
            NSURL *url = DiagBundleURL(@"CalenorSerif-Black.ttf");
            if (!url) { DiagLog(@"    bundle 里没找到字体"); return; }
            NSData *data = [NSData dataWithContentsOfURL:url];
            CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)data);
            CGFontRef font = CGFontCreateWithDataProvider(provider);
            BOOL ok = CTFontManagerRegisterGraphicsFont(font, NULL);
            NSString *name = (__bridge_transfer NSString *)CGFontCopyPostScriptName(font);
            DiagLog(@"    字体 %@ %@", name, ok ? @"注册成功" : @"注册失败");
            CGFontRelease(font);
            CGDataProviderRelease(provider);
        }},
        @{ @"title": @"UIBlurEffect 模糊玻璃", @"block": ^{
            UIVisualEffectView *view = [[UIVisualEffectView alloc]
                initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialLight]];
            view.frame = CGRectMake(40, 420, 320, 64);
            view.layer.cornerRadius = 32;
            view.clipsToBounds = YES;
            [gWindow.rootViewController.view addSubview:view];
            [gKeepAlive addObject:view];
        }},
        @{ @"title": @"UIGlassEffect 系统玻璃", @"block": ^{
            Class cls = NSClassFromString(@"UIGlassEffect");
            if (!cls) { DiagLog(@"    这个类不存在（系统低于 iOS 26）"); return; }
            DiagLog(@"    找到 UIGlassEffect，开始创建");
            id (*msgSend)(id, SEL, NSInteger) = (id (*)(id, SEL, NSInteger))objc_msgSend;
            id effect = msgSend(cls, NSSelectorFromString(@"effectWithStyle:"), 1);
            if (!effect) { DiagLog(@"    创建出来是空的"); return; }
            UIVisualEffectView *view = [[UIVisualEffectView alloc] initWithEffect:effect];
            view.frame = CGRectMake(40, 500, 320, 64);
            view.layer.cornerRadius = 32;
            view.clipsToBounds = YES;
            [gWindow.rootViewController.view addSubview:view];
            [gKeepAlive addObject:view];
            DiagLog(@"    系统玻璃已创建并显示");
        }},
        @{ @"title": @"玻璃字渲染", @"block": ^{
            CGSize size = CGSizeMake(420, 110);
            UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
            format.scale = 3;
            format.opaque = NO;
            UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:format];
            UIImage *image = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
                [@"Calenor" drawAtPoint:CGPointZero
                         withAttributes:@{
                             NSFontAttributeName: [UIFont systemFontOfSize:72 weight:UIFontWeightBlack],
                             NSForegroundColorAttributeName: UIColor.whiteColor
                         }];
            }];
            UIImageView *view = [[UIImageView alloc] initWithImage:image];
            view.frame = CGRectMake(40, 580, size.width, size.height);
            [gWindow.rootViewController.view addSubview:view];
            [gKeepAlive addObject:view];
        }},
        @{ @"title": @"视频播放器", @"block": ^{
            NSURL *url = DiagBundleURL(@"calenor_launch.mov");
            if (!url) { DiagLog(@"    bundle 里没找到视频"); return; }
            AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
            AVQueuePlayer *player = [AVQueuePlayer queuePlayerWithItems:@[[AVPlayerItem playerItemWithAsset:asset]]];
            AVPlayerLayer *layer = [AVPlayerLayer playerLayerWithPlayer:player];
            layer.frame = CGRectMake(400, 420, 320, 180);
            [gWindow.rootViewController.view.layer addSublayer:layer];
            [player play];
            [gKeepAlive addObject:player];
            [gKeepAlive addObject:layer];
        }},
        @{ @"title": @"取视频首帧", @"block": ^{
            NSURL *url = DiagBundleURL(@"calenor_launch.mov");
            if (!url) { DiagLog(@"    bundle 里没找到视频"); return; }
            AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
            AVAssetImageGenerator *generator = [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
            generator.appliesPreferredTrackTransform = YES;
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                NSError *error = nil;
                CGImageRef image = [generator copyCGImageAtTime:CMTimeMakeWithSeconds(2.5, 600)
                                                     actualTime:NULL
                                                          error:&error];
                if (image) {
                    DiagLog(@"    取到首帧 %zux%zu", CGImageGetWidth(image), CGImageGetHeight(image));
                    CGImageRelease(image);
                } else {
                    DiagLog(@"    取帧失败：%@", error.localizedDescription);
                }
            });
        }},
        @{ @"title": @"CoreImage 模糊", @"block": ^{
            UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(400, 225)];
            UIImage *source = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
                [UIColor.systemOrangeColor setFill];
                UIRectFill(CGRectMake(0, 0, 400, 225));
            }];
            CIImage *input = [CIImage imageWithCGImage:source.CGImage];
            CIImage *output = [[input imageByClampingToExtent]
                imageByApplyingFilter:@"CIGaussianBlur"
                   withInputParameters:@{ kCIInputRadiusKey: @(20) }];
            CIContext *context = [CIContext contextWithOptions:nil];
            CGImageRef result = [context createCGImage:output fromRect:input.extent];
            if (result) {
                DiagLog(@"    模糊成功 %zux%zu", CGImageGetWidth(result), CGImageGetHeight(result));
                CGImageRelease(result);
            } else {
                DiagLog(@"    模糊失败");
            }
        }},
    ];
}

#pragma mark - 入口

static UIWindow *DiagMakeWindow(void) {
    UIWindowScene *scene = nil;
    for (UIScene *candidate in UIApplication.sharedApplication.connectedScenes) {
        if ([candidate isKindOfClass:[UIWindowScene class]]) { scene = (UIWindowScene *)candidate; break; }
    }
    UIWindow *window = scene ? [[UIWindow alloc] initWithWindowScene:scene]
                             : [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    window.windowLevel = UIWindowLevelNormal + 199;
    window.backgroundColor = [UIColor colorWithWhite:0.10 alpha:1.0];
    return window;
}

/// 安全模式：上一轮崩了，这轮只把日志显示出来，不跑任何有风险的步骤
static void DiagShowCrashedLog(void) {
    char *content = DiagReadWholeFile(DiagPath(kCrashedName));
    NSString *log = content ? [NSString stringWithUTF8String:content] : @"(读不到上一轮的日志)";
    if (content) { free(content); }

    gLines = [NSMutableArray array];
    gKeepAlive = [NSMutableArray array];

    DiagViewController *controller = [[DiagViewController alloc] init];
    controller.showsContinueButton = YES;
    controller.onContinue = ^{
        unlink(DiagPath(kCrashedName));
        gNext = 0;
        gLines = [NSMutableArray array];
        DiagLog(@"重新开始测试");
        DiagBuildSteps();
        DiagRunNext();
    };

    UIWindow *window = DiagMakeWindow();
    window.rootViewController = controller;
    window.hidden = NO;
    gWindow = window;

    DiagLog(@"上一轮没跑完，日志如下：");
    DiagLog(@"——————");
    for (NSString *line in [log componentsSeparatedByString:@"\n"]) {
        [gLines addObject:line];
    }
    gTextView.text = [gLines componentsJoinedByString:@"\n"];
}

static void DiagStart(void) {
    if (access(DiagPath(kCrashedName), F_OK) == 0) {
        DiagShowCrashedLog();
        return;
    }

    gLines = [NSMutableArray array];
    gKeepAlive = [NSMutableArray array];

    UIWindow *window = DiagMakeWindow();
    window.rootViewController = [[DiagViewController alloc] init];
    window.hidden = NO;
    gWindow = window;

    DiagLog(@"Calenor 诊断版");
    DiagLog(@"系统 %@", UIDevice.currentDevice.systemVersion);
    DiagLog(@"");
    DiagBuildSteps();
    DiagRunNext();
}

__attribute__((constructor)) static void DiagBootstrap(void) {
    DiagArchivePreviousRun();
    DiagWrite("dylib 已加载（构造函数执行完毕）");
    @autoreleasepool {
        [NSNotificationCenter.defaultCenter
            addObserverForName:UIApplicationDidFinishLaunchingNotification
                        object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *note) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                @try {
                    DiagStart();
                } @catch (NSException *exception) {
                    DiagWrite("启动失败 %s: %s", exception.name.UTF8String, exception.reason.UTF8String);
                }
            });
        }];
    }
}
