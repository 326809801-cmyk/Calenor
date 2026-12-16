// CalenorBuildInfo.h — P0 构建身份取证：运行时从当前已加载 dylib 的 Mach-O LC_UUID 读取标识。
// 不写死任何上一包 UUID；读取失败返回 unavailable，不抛异常、不崩。
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

#ifdef __cplusplus
extern "C" {
#endif

// 当前已加载 Calenor.dylib 的 LC_UUID（大写、连字符格式，如 XXXXXXXX-...）；取不到返回 "unavailable"。
const char *CalenorBuildInfoUUID(void);
// 镜像文件名（仅 basename）；取不到返回 "unavailable"。
const char *CalenorBuildInfoImageName(void);
// 镜像完整加载路径（dladdr dli_fname 原样）；取不到返回 "unavailable"。
const char *CalenorBuildInfoImageFullPath(void);
// 加载位置归类：system_injection（/Library/MobileSubstrate/…）/ app_bundle（含 .app/）/ other。
const char *CalenorBuildInfoImageLocation(void);
// 已加载镜像基址（含 ASLR slide），取不到返回 0。
unsigned long long CalenorBuildInfoImageSlide(void);

// 供自检快照使用：{ build_uuid, build_image_name, build_image_full_path, build_image_location, build_image_slide }。
NSDictionary<NSString *, id> *CalenorBuildInfoSnapshot(void);

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END
