// CalenorBuildInfo.m — P0 构建身份取证实现（轻量 C/ObjC 混编，仅在首次访问时解析一次，无持续运算）。
#import "CalenorBuildInfo.h"
#import <dlfcn.h>
#import <mach-o/loader.h>
#import <uuid/uuid.h>
#import <string.h>
#import <stdint.h>

static NSString *gBuildUUID = nil;
static NSString *gBuildImageName = nil;
static NSString *gBuildFullPath = nil;
static NSString *gBuildLocation = nil;
static unsigned long long gBuildSlide = 0;
static dispatch_once_t gBuildInfoOnce;

// 本镜像内的占位符号：dladdr 用它反查当前已加载 dylib 的基址与路径。
void CalenorBuildInfoMarker(void) {}

// 按完整加载路径归类：系统注入目录 / App bundle 内嵌 / 其它。
static NSString *CalenorBuildClassifyPath(NSString *path) {
    if (!path.length) return @"other";
    if ([path hasPrefix:@"/Library/MobileSubstrate/"]) return @"system_injection";
    if ([path containsString:@".app/"]) return @"app_bundle";
    return @"other";
}

static void CalenorBuildInfoCollect(void) {
    gBuildUUID = @"unavailable";
    gBuildImageName = @"unavailable";
    gBuildFullPath = @"unavailable";
    gBuildLocation = @"other";
    gBuildSlide = 0;

    Dl_info info;
    if (!dladdr((const void *)&CalenorBuildInfoMarker, &info)) return;
    if (info.dli_fbase) gBuildSlide = (unsigned long long)(uintptr_t)info.dli_fbase;

    // 完整加载路径（取证优先：本轮需要定谳 dylib 实际从哪被加载）。
    NSString *full = info.dli_fname ? [NSString stringWithUTF8String:info.dli_fname] : nil;
    if (full.length) {
        gBuildFullPath = full;
        NSString *slash = [full lastPathComponent];
        if (slash.length) gBuildImageName = slash;
    }
    gBuildLocation = CalenorBuildClassifyPath(gBuildFullPath);

    const struct mach_header_64 *hdr = (const struct mach_header_64 *)info.dli_fbase;
    if (!hdr) return;
    const struct load_command *lc = (const struct load_command *)((const char *)hdr + sizeof(struct mach_header_64));
    for (uint32_t i = 0; i < hdr->ncmds; i++) {
        if (lc->cmd == LC_UUID) {
            const struct uuid_command *uuidCmd = (const struct uuid_command *)lc;
            char uuidBuf[37];
            uuid_unparse_upper(uuidCmd->uuid, uuidBuf);
            gBuildUUID = [NSString stringWithUTF8String:uuidBuf];
            break;
        }
        lc = (const struct load_command *)((const char *)lc + lc->cmdsize);
    }
}

const char *CalenorBuildInfoUUID(void) {
    dispatch_once(&gBuildInfoOnce, ^{ CalenorBuildInfoCollect(); });
    return gBuildUUID.UTF8String ?: "unavailable";
}

const char *CalenorBuildInfoImageName(void) {
    dispatch_once(&gBuildInfoOnce, ^{ CalenorBuildInfoCollect(); });
    return gBuildImageName.UTF8String ?: "unavailable";
}

const char *CalenorBuildInfoImageFullPath(void) {
    dispatch_once(&gBuildInfoOnce, ^{ CalenorBuildInfoCollect(); });
    return gBuildFullPath.UTF8String ?: "unavailable";
}

const char *CalenorBuildInfoImageLocation(void) {
    dispatch_once(&gBuildInfoOnce, ^{ CalenorBuildInfoCollect(); });
    return gBuildLocation.UTF8String ?: "other";
}

unsigned long long CalenorBuildInfoImageSlide(void) {
    dispatch_once(&gBuildInfoOnce, ^{ CalenorBuildInfoCollect(); });
    return gBuildSlide;
}

NSDictionary<NSString *, id> *CalenorBuildInfoSnapshot(void) {
    return @{
        @"build_uuid": [NSString stringWithUTF8String:CalenorBuildInfoUUID()],
        @"build_image_name": [NSString stringWithUTF8String:CalenorBuildInfoImageName()],
        @"build_image_full_path": [NSString stringWithUTF8String:CalenorBuildInfoImageFullPath()],
        @"build_image_location": [NSString stringWithUTF8String:CalenorBuildInfoImageLocation()],
        @"build_image_slide": @(CalenorBuildInfoImageSlide()),
    };
}
