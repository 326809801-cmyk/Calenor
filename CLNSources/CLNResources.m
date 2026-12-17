#import "CLNResources.h"
#import "CLNGlassBridge.h"
#import <CoreText/CoreText.h>
#import <CoreImage/CoreImage.h>

static NSBundle *CLNLaunchBundle(void) {
    static NSBundle *bundle;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableArray<NSURL *> *candidates = [NSMutableArray array];
        const char *dylibPath = CLNDylibPath();
        if (dylibPath) {
            NSURL *dylibURL = [NSURL fileURLWithPath:[NSString stringWithUTF8String:dylibPath]];
            [candidates addObject:[[dylibURL URLByDeletingLastPathComponent]
                                   URLByAppendingPathComponent:@"CalenorLaunch.bundle"]];
        }
        [candidates addObject:[NSURL fileURLWithPath:@"/Library/MobileSubstrate/DynamicLibraries/CalenorLaunch.bundle"]];
        [candidates addObject:[NSURL fileURLWithPath:@"/var/jb/Library/MobileSubstrate/DynamicLibraries/CalenorLaunch.bundle"]];
        for (NSURL *url in candidates) {
            NSBundle *found = [NSBundle bundleWithURL:url];
            if (found) { bundle = found; return; }
        }
        bundle = [NSBundle mainBundle];
    });
    return bundle;
}

static NSString *gLastResourceError;

NSString *CLNLastResourceError(void) {
    return gLastResourceError;
}

NSURL *CLNResourceURL(NSString *name, NSString *extension) {
    NSURL *url = [CLNLaunchBundle() URLForResource:name withExtension:extension];
    if (url) { return url; }

    // bundle 没有 Info.plist 时 NSBundle 可能认不出来，直接按路径拼一次
    NSString *fileName = extension.length ? [name stringByAppendingPathExtension:extension] : name;
    const char *dylibPath = CLNDylibPath();
    NSMutableArray<NSString *> *dirs = [NSMutableArray array];
    if (dylibPath) {
        NSString *dir = [[NSString stringWithUTF8String:dylibPath] stringByDeletingLastPathComponent];
        [dirs addObject:[dir stringByAppendingPathComponent:@"CalenorLaunch.bundle"]];
        // R58：随 deb 安装的高清启动视频（原始 MP4 字节，安装目录直读，不占 dylib、不拷贝解压）
        [dirs addObject:[dir stringByAppendingPathComponent:@"CalenorLaunchVideos"]];
    }
    [dirs addObject:@"/Library/MobileSubstrate/DynamicLibraries/CalenorLaunch.bundle"];
    [dirs addObject:@"/Library/MobileSubstrate/DynamicLibraries/CalenorLaunchVideos"];
    [dirs addObject:@"/var/jb/Library/MobileSubstrate/DynamicLibraries/CalenorLaunch.bundle"];
    [dirs addObject:@"/var/jb/Library/MobileSubstrate/DynamicLibraries/CalenorLaunchVideos"];
    for (NSString *dir in dirs) {
        NSString *direct = [dir stringByAppendingPathComponent:fileName];
        if ([NSFileManager.defaultManager fileExistsAtPath:direct]) {
            return [NSURL fileURLWithPath:direct];
        }
    }
    return nil;
}

#pragma mark - 内嵌资源（链接时用 -sectcreate 塞进 __CLN 段，不依赖任何文件读取）

#import <mach-o/getsect.h>
#import <mach-o/loader.h>
#include <dlfcn.h>

static NSData *CLNEmbeddedData(NSString *fileName) {
    const char *section = NULL;
    if ([fileName isEqualToString:@"calenor_launch.mov"]) {
        section = "__video";
    } else if ([fileName isEqualToString:@"launch_01.mp4"]) {
        section = "__video1";
    } else if ([fileName isEqualToString:@"launch_02.mp4"]) {
        section = "__video2";
    } else if ([fileName isEqualToString:@"launch_03.mp4"]) {
        section = "__video3";
    } else if ([fileName isEqualToString:@"launch_01_preview.jpg"]) {
        section = "__prev1";
    } else if ([fileName isEqualToString:@"launch_02_preview.jpg"]) {
        section = "__prev2";
    } else if ([fileName isEqualToString:@"launch_03_preview.jpg"]) {
        section = "__prev3";
    } else if ([fileName isEqualToString:@"CalenorSerif-Black.ttf"]) {
        section = "__font1";
    } else if ([fileName isEqualToString:@"CalenorLabel-SemiBold.otf"]) {
        section = "__font2";
    }
    if (!section) { return nil; }

    // ld64.lld 不提供 _mh_execute_header，用 dladdr 拿到本镜像基址（就是 mach header）
    Dl_info info;
    if (dladdr((const void *)&CLNEmbeddedData, &info) == 0 || info.dli_fbase == NULL) { return nil; }
    const struct mach_header_64 *header = (const struct mach_header_64 *)info.dli_fbase;

    unsigned long size = 0;
    uint8_t *bytes = getsectiondata(header, "__CLN", section, &size);
    if (!bytes || size == 0) { return nil; }
    return [NSData dataWithBytesNoCopy:bytes length:size freeWhenDone:NO];
}


NSData *CLNResourceData(NSString *name, NSString *extension) {
    NSString *fileName = extension.length ? [name stringByAppendingPathExtension:extension] : name;
    NSURL *url = CLNResourceURL(name, extension);
    if (url) {
        NSData *data = [NSData dataWithContentsOfURL:url];
        if (data.length > 0) { return data; }
        gLastResourceError = [NSString stringWithFormat:@"bundle 里的 %@ 读不出来", fileName];
    }
    NSData *embedded = CLNEmbeddedData(fileName);
    if (embedded.length > 0) { return embedded; }
    gLastResourceError = [NSString stringWithFormat:@"%@ 既不在 bundle 里也没有内嵌副本", fileName];
    return nil;
}

NSURL *CLNVideoFileURL(NSString *name, NSString *extension) {
    NSString *fileName = extension.length ? [name stringByAppendingPathExtension:extension] : name;

    // R71：内置 launch_01/02/03 优先用内嵌字节落到 App 缓存目录——外部安装目录在沙箱里可能不可读，
    // 之前只有自定义本地视频能切、自带视频/封面全失败，就是因为直接 AVPlayer 读不到外部路径。
    BOOL builtin = [fileName hasPrefix:@"launch_0"] && [fileName hasSuffix:@".mp4"];
    if (builtin) {
        NSData *emb = CLNEmbeddedData(fileName);
        if (emb.length > 0) {
            NSString *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
            if (caches) {
                NSString *dir = [caches stringByAppendingPathComponent:@"CalenorLaunch"];
                [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL];
                NSString *path = [dir stringByAppendingPathComponent:fileName];
                NSNumber *existing = [NSFileManager.defaultManager attributesOfItemAtPath:path error:NULL][NSFileSize];
                if (!existing || existing.unsignedLongLongValue != emb.length) {
                    if ([emb writeToFile:path options:NSDataWritingAtomic error:NULL]) {
                        return [NSURL fileURLWithPath:path];
                    }
                } else {
                    return [NSURL fileURLWithPath:path];
                }
            }
        }
    }

    // 1) bundle 里的原文件能读就直接用，省一次拷贝
    NSURL *url = CLNResourceURL(name, extension);
    if (url && [NSFileManager.defaultManager isReadableFileAtPath:url.path]) {
        NSData *probe = [NSData dataWithContentsOfURL:url options:NSDataReadingMappedIfSafe error:NULL];
        if (probe.length > 0) { return url; }
    }

    // 2) 读不到：把内嵌数据写进 App 自己的缓存目录
    NSData *data = CLNEmbeddedData(fileName);
    if (data.length == 0) {
        gLastResourceError = [NSString stringWithFormat:@"视频 %@ 没有内嵌副本", fileName];
        return nil;
    }
    NSString *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
    if (!caches) {
        gLastResourceError = @"拿不到缓存目录";
        return nil;
    }
    NSString *dir = [caches stringByAppendingPathComponent:@"CalenorLaunch"];
    NSError *error = nil;
    [NSFileManager.defaultManager createDirectoryAtPath:dir
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:&error];
    NSString *path = [dir stringByAppendingPathComponent:fileName];
    NSNumber *existing = [NSFileManager.defaultManager attributesOfItemAtPath:path error:NULL][NSFileSize];
    if (!existing || existing.unsignedLongLongValue != data.length) {
        if (![data writeToFile:path options:NSDataWritingAtomic error:&error]) {
            gLastResourceError = [NSString stringWithFormat:@"写缓存失败：%@", error.localizedDescription];
            return nil;
        }
    }
    return [NSURL fileURLWithPath:path];
}


NSString *CLNRegisterFont(NSString *fileName) {
    static NSMutableDictionary<NSString *, id> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSMutableDictionary dictionary]; });

    id cached = cache[fileName];
    if (cached) { return cached == NSNull.null ? nil : cached; }

    NSString *base = fileName.stringByDeletingPathExtension;
    NSString *extension = fileName.pathExtension;
    NSData *data = CLNResourceData(base, extension);
    NSString *name = nil;
    if (data) {
        CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)data);
        if (provider) {
            CGFontRef font = CGFontCreateWithDataProvider(provider);
            if (font) {
                CTFontManagerRegisterGraphicsFont(font, NULL);
                name = (__bridge_transfer NSString *)CGFontCopyPostScriptName(font);
                CGFontRelease(font);
            }
            CGDataProviderRelease(provider);
        }
    }
    cache[fileName] = name ?: (id)NSNull.null;
    return name;
}

UIImage *CLNBlurredBackdrop(UIImage *image,
                            CGSize targetSize,
                            CGFloat anchorY,
                            CGFloat blurRatio,
                            CGFloat brightness,
                            CGFloat saturation) {
    if (targetSize.width <= 1 || targetSize.height <= 1) { return nil; }

    // 底图最终只是背景虚化，按最长边 1600 渲染再放大，省一半以上内存
    CGFloat shrink = MIN(1.0, 1600.0 / MAX(targetSize.width, targetSize.height));
    CGSize renderSize = CGSizeMake(targetSize.width * shrink, targetSize.height * shrink);

    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = 1;
    format.opaque = YES;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:renderSize format:format];
    UIImage *composed = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        CGSize imageSize = image.size;
        CGFloat scale = MAX(renderSize.width / imageSize.width, renderSize.height / imageSize.height);
        CGFloat width = imageSize.width * scale;
        CGFloat height = imageSize.height * scale;
        [image drawInRect:CGRectMake((renderSize.width - width) * 0.5,
                                     (renderSize.height - height) * anchorY,
                                     width, height)];
    }];
    if (!composed.CGImage) { return nil; }

    CIImage *input = [CIImage imageWithCGImage:composed.CGImage];
    CIImage *output = [[input imageByClampingToExtent]
        imageByApplyingFilter:@"CIGaussianBlur"
           withInputParameters:@{ kCIInputRadiusKey: @(renderSize.height * blurRatio) }];
    if (brightness != 0 || saturation != 1) {
        output = [output imageByApplyingFilter:@"CIColorControls"
                            withInputParameters:@{
                                kCIInputBrightnessKey: @(brightness),
                                kCIInputSaturationKey: @(saturation)
                            }];
    }
    static CIContext *context;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ context = [CIContext contextWithOptions:nil]; });
    CGImageRef result = [context createCGImage:output fromRect:input.extent];
    if (!result) { return nil; }
    UIImage *backdrop = [UIImage imageWithCGImage:result];
    CGImageRelease(result);
    return backdrop;
}
