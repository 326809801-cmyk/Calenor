// CalenorResourceInjector.m — 资源注入引擎（从 YX_Tools 适配进 Calenor）。
// 关键适配：
//  1) 目标材质包目录运行时探测（不写死 3.7 FirstPatch 路径），支持手动切换候选；
//  2) 递归合并覆盖，而不是整目录替换 —— 小体积覆盖包不会弄丢原版其余贴图/UI；
//  3) 支持 MCPacks 下文件夹、.zip、.mcpack 三种输入，压缩包内置 zlib 解包；
//  4) 每次写入前把原文件移入备份并记录清单，可一键撤销上次注入；
//  5) 无日期锁、无 exit(0)、无悬浮球/自定义窗口/面板背景。
#import "CalenorResourceInjector.h"
#import <UIKit/UIKit.h>
#import <zlib.h>
#import <string.h>
#import <unistd.h>
#import <math.h>
#include <stdio.h>
#include <sys/stat.h>
#include <errno.h>

NSString * const CalenorResourceInjectorQueueDidChangeNotification = @"CalenorResourceInjectorQueueDidChange";

static NSString * const kRIQueueNamesKey      = @"MaterialPack_QueueNames";
static NSString * const kRIQueuePathsKey      = @"MaterialPack_QueuePaths";
static NSString * const kRIPluginNamesKey     = @"Plugin_QueueNames";
static NSString * const kRIPluginPathsKey     = @"Plugin_QueuePaths";
static NSString * const kRITargetOverrideKey  = @"CalenorResInjectTargetDir";
static NSString * const kRILastBackupResKey   = @"CalenorResInjectLastBackup.resource";
static NSString * const kRILastBackupPluginKey = @"CalenorResInjectLastBackup.plugin";
static NSString * const kRIResBackupStackKey    = @"CalenorResInjectBackupStack.resource";
static NSString * const kRIPluginBackupStackKey = @"CalenorResInjectBackupStack.plugin";
static NSString * const kRICacheBackupStackKey  = @"CalenorResInjectBackupStack.cache";
static NSString * const kRIAddedRegistryKey     = @"CalenorResInjectAddedRegistry"; // R121：记录所有注入新增文件，供恢复原版时精准清理

static NSString * const kRIDocsMCPacks     = @"MCPacks";
static NSString * const kRIDocsMCPPlugins  = @"MCP_plugins";
static NSString * const kRIDocsSkinPacks   = @"Skin_packs";
static NSString * const kRIBackupFolder    = @"CalenorResInjectorBackups";

static NSString * const kRIGameDataRel     = @"/Library/games/com.netease";
static NSString * const kRIResourceRel     = @"/Library/games/com.netease/resource_packs";
static NSString * const kRIPackcacheRel    = @"/Library/games/com.netease/packcache";
static NSString * const kRISkinRecordsRel  = @"/Library/games/com.netease/storge/stream/resource_management/skin_records";
static NSString * const kRISkinPacksRel    = @"/Library/games/com.netease/skin_packs";
static NSString * const kRIECPluginRel     = @"/b6a76e97-75fa-4f3f-82e3_behavior_packs_ec_nk_ui_beh";

static BOOL RIIsSkippedName(NSString *name, BOOL rootLevel) {
    if (!name.length) return YES;
    if ([name hasPrefix:@"."]) return YES;
    if ([name isEqualToString:@"__MACOSX"] || [name isEqualToString:@".git"]) return YES;
    if (rootLevel && ([name.lowercaseString isEqualToString:@"manifest.json"] || [name.lowercaseString isEqualToString:@"pack_manifest.json"])) return YES;
    return NO;
}

static BOOL RIIsDirectory(NSString *path) {
    BOOL isDir = NO;
    return path.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:path isDirectory:&isDir] && isDir;
}

static BOOL RIIsArchivePath(NSString *path) {
    NSString *ext = path.pathExtension.lowercaseString;
    return [ext isEqualToString:@"zip"] || [ext isEqualToString:@"mcpack"];
}

static BOOL RIPathInside(NSString *path, NSString *root) {
    if (!path.length || !root.length) return NO;
    NSString *stdRoot = [root stringByStandardizingPath];
    NSString *stdPath = [path stringByStandardizingPath];
    if ([stdPath isEqualToString:stdRoot]) return YES;
    NSString *prefix = [stdRoot hasSuffix:@"/"] ? stdRoot : [stdRoot stringByAppendingString:@"/"];
    return [stdPath hasPrefix:prefix];
}

static NSDictionary<NSString *, id> *RIMakeResult(BOOL ok, NSInteger success, NSInteger fail,
                                                  NSString *message, NSString *_Nullable backupDir) {
    NSMutableDictionary<NSString *, id> *d = [NSMutableDictionary dictionary];
    d[@"ok"] = @(ok);
    d[@"success"] = @(success);
    d[@"fail"] = @(fail);
    d[@"message"] = message ?: @"";
    if (backupDir.length) d[@"backupDir"] = backupDir;
    return d;
}

static NSString *RITimestampFolderName(void) {
    static NSDateFormatter *fmt = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fmt = [[NSDateFormatter alloc] init];
        fmt.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        fmt.dateFormat = @"yyyyMMdd-HHmmss-SSS";
    });
    @synchronized (fmt) {
        return [fmt stringFromDate:[NSDate date]];
    }
}

#pragma mark - 最小 ZIP 解包（stored / deflate，支持 .mcpack/.zip）

static uint16_t RIReadU16(const uint8_t *p) {
    return (uint16_t)((uint16_t)p[0] | ((uint16_t)p[1] << 8));
}

static uint32_t RIReadU32(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

// 返回干净相对路径；拒绝绝对路径 / ".." 穿越 / 空名。
static NSString *_Nullable RISanitizeZipEntry(NSString *raw) {
    if (!raw.length) return nil;
    NSString *s = [raw stringByReplacingOccurrencesOfString:@"\\" withString:@"/"];
    if ([s hasPrefix:@"/"]) return nil;
    if (!s.length) return nil;
    NSArray<NSString *> *parts = [s componentsSeparatedByString:@"/"];
    NSMutableArray<NSString *> *clean = [NSMutableArray array];
    for (NSString *p in parts) {
        if (!p.length || [p isEqualToString:@"."]) continue;
        if ([p isEqualToString:@".."]) return nil;
        [clean addObject:p];
    }
    if (clean.count == 0) return nil;
    return [clean componentsJoinedByString:@"/"];
}

// R160：扫描 zip 中央目录，优先找出 resource_packs/vanilla_netease/ 前缀；没有则返回 nil（按普通资源包整包解）。
static NSString * _Nullable RIFindVANZipPrefix(NSString *zipPath) {
    NSData *data = [NSData dataWithContentsOfFile:zipPath options:NSDataReadingMappedIfSafe error:nil];
    if (!data || data.length < 22) return nil;
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    NSUInteger len = data.length;
    NSUInteger searchStart = (len > 65557) ? (len - 65557) : 0;
    NSInteger eocd = -1;
    for (NSUInteger i = len - 22; ; i--) {
        if (RIReadU32(bytes + i) == 0x06054b50u) { eocd = (NSInteger)i; break; }
        if (i == searchStart) break;
    }
    if (eocd < 0) return nil;
    const uint8_t *e = bytes + eocd;
    uint16_t entries = RIReadU16(e + 10);
    uint32_t cdSize = RIReadU32(e + 12);
    uint32_t cdOff = RIReadU32(e + 16);
    if (entries == 0 || cdOff > len || cdSize > len - cdOff) return nil;
    NSUInteger pos = cdOff, cdEnd = (NSUInteger)cdOff + cdSize;
    NSString *fallback = nil;
    for (uint16_t i = 0; i < entries; i++) {
        if (pos + 46 > cdEnd || RIReadU32(bytes + pos) != 0x02014b50u) break;
        const uint8_t *c = bytes + pos;
        uint16_t nlen = RIReadU16(c + 28), elen = RIReadU16(c + 30), clen = RIReadU16(c + 32);
        if (pos + 46 + nlen + elen + clen > cdEnd) break;
        NSString *rawName = [[NSString alloc] initWithBytes:c + 46 length:nlen encoding:UTF8StringEncoding];
        if (!rawName) rawName = [[NSString alloc] initWithBytes:c + 46 length:nlen encoding:NSISOLatin1StringEncoding];
        pos += 46 + nlen + elen + clen;
        if (!rawName.length) continue;
        NSString *rel = RISanitizeZipEntry(rawName);
        NSRange r1 = [rel rangeOfString:@"resource_packs/vanilla_netease/"];
        if (r1.location != NSNotFound) {
            return [rel substringToIndex:r1.location + r1.length];
        }
        NSRange r2 = [rel rangeOfString:@"vanilla_netease/"];
        if (r2.location != NSNotFound && !fallback) {
            fallback = [rel substringToIndex:r2.location + r2.length];
        }
        if (([rel hasSuffix:@"/vanilla_netease"] || [rel isEqualToString:@"vanilla_netease"]) && !fallback) {
            fallback = [rel stringByAppendingString:@"/"];
        }
    }
    return fallback;
}

static BOOL RIExtractZipInternal(NSString *zipPath, NSString *destDir, NSString * _Nullable stripPrefix, NSError **error) {
    NSData *data = [NSData dataWithContentsOfFile:zipPath options:NSDataReadingMappedIfSafe error:error];
    if (!data || data.length < 22) {
        if (error) *error = [NSError errorWithDomain:@"CalenorResInject" code:1 userInfo:@{NSLocalizedDescriptionKey: @"无法读取压缩包"}];
        return NO;
    }
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    NSUInteger len = data.length;
    NSUInteger searchStart = (len > 65557) ? (len - 65557) : 0;
    NSInteger eocd = -1;
    for (NSUInteger i = len - 22; ; i--) {
        if (RIReadU32(bytes + i) == 0x06054b50u) { eocd = (NSInteger)i; break; }
        if (i == searchStart) break;
    }
    if (eocd < 0) {
        if (error) *error = [NSError errorWithDomain:@"CalenorResInject" code:2 userInfo:@{NSLocalizedDescriptionKey: @"不是有效的 zip/mcpack 压缩包"}];
        return NO;
    }
    const uint8_t *e = bytes + eocd;
    uint16_t entries = RIReadU16(e + 10);
    uint32_t cdSize = RIReadU32(e + 12);
    uint32_t cdOff = RIReadU32(e + 16);
    if (entries == 0 || cdOff > len || cdSize > len - cdOff) {
        if (error) *error = [NSError errorWithDomain:@"CalenorResInject" code:3 userInfo:@{NSLocalizedDescriptionKey: @"压缩包目录损坏或为空"}];
        return NO;
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm createDirectoryAtPath:destDir withIntermediateDirectories:YES attributes:nil error:error]) return NO;
    NSUInteger pos = cdOff;
    NSUInteger cdEnd = (NSUInteger)cdOff + cdSize;
    uint64_t totalOut = 0;
    const uint64_t kMaxTotal = 16ULL * 1024ULL * 1024ULL * 1024ULL;
    const uint64_t kMaxEntry = 3ULL * 1024ULL * 1024ULL * 1024ULL;
    NSUInteger extracted = 0;
    for (uint16_t i = 0; i < entries; i++) @autoreleasepool {
        if (pos + 46 > cdEnd || RIReadU32(bytes + pos) != 0x02014b50u) return NO;
        const uint8_t *c = bytes + pos;
        if (RIReadU16(c+8)&1) return NO;
        uint16_t method = RIReadU16(c + 10);
        uint32_t csize = RIReadU32(c + 20);
        uint32_t usize = RIReadU32(c + 24);
        uint16_t nlen = RIReadU16(c + 28);
        uint16_t elen = RIReadU16(c + 30);
        uint16_t clen = RIReadU16(c + 32);
        uint32_t localOff = RIReadU32(c + 42);
        if (pos + 46 + nlen + elen + clen > cdEnd) return NO;
        NSString *rawName = [[NSString alloc] initWithBytes:c + 46 length:nlen encoding:NSUTF8StringEncoding];
        if (!rawName) rawName = [[NSString alloc] initWithBytes:c + 46 length:nlen encoding:NSISOLatin1StringEncoding];
        pos += 46 + nlen + elen + clen;
        NSString *rel = RISanitizeZipEntry(rawName);
        if (!rel.length) { if ([rawName isEqual:@"./"]) continue; return NO; }
        if ([rel hasPrefix:@"__MACOSX/"] || [rel.lastPathComponent isEqualToString:@".DS_Store"]) continue;
        if (stripPrefix.length) {
            NSString *prefixDir = [stripPrefix hasSuffix:@"/"] ? [stripPrefix substringToIndex:stripPrefix.length - 1] : stripPrefix;
            if ([rel isEqualToString:prefixDir]) continue;
            if (![rel hasPrefix:stripPrefix]) continue;
            rel = [rel substringFromIndex:stripPrefix.length];
            if (!rel.length) continue;
        }
        NSString *dst = [destDir stringByAppendingPathComponent:rel];
        if ([rawName hasSuffix:@"/"]) {
            if (![fm createDirectoryAtPath:dst withIntermediateDirectories:YES attributes:nil error:nil]) return NO;
            continue;
        }
        if ((uint64_t)usize > kMaxEntry || totalOut + (uint64_t)usize > kMaxTotal) {
            if (error) *error = [NSError errorWithDomain:@"CalenorResInject" code:4 userInfo:@{NSLocalizedDescriptionKey: @"压缩包内容过大，已中止"}];
            return NO;
        }
        if ((uint64_t)localOff + 30 > len || RIReadU32(bytes + localOff) != 0x04034b50u) return NO;
        uint16_t lnlen = RIReadU16(bytes + localOff + 26);
        uint16_t lelen = RIReadU16(bytes + localOff + 28);
        uint64_t dataOff = (uint64_t)localOff + 30 + lnlen + lelen;
        if (dataOff > len || (uint64_t)csize > len - dataOff) return NO;
        NSString *parent = dst.stringByDeletingLastPathComponent;
        if (![fm createDirectoryAtPath:parent withIntermediateDirectories:YES attributes:nil error:nil]) return NO;
        FILE *fp = fopen(dst.fileSystemRepresentation, "wb");
        if (!fp) return NO;
        uint32_t crc = crc32(0L, Z_NULL, 0);
        uint64_t written = 0;
        BOOL writeOK = YES;
        const uint8_t *src = bytes + dataOff;
        if (method == 0) {
            if (usize != csize) { fclose(fp); return NO; }
            size_t remaining = csize;
            const uint8_t *p = src;
            while (remaining > 0) {
                size_t chunk = MIN(remaining, (size_t)(1u << 20));
                if (fwrite(p, 1, chunk, fp) != chunk) { writeOK = NO; break; }
                crc = crc32(crc, p, (uInt)chunk);
                p += chunk; remaining -= chunk; written += chunk;
            }
        } else if (method == 8) {
            z_stream zs; memset(&zs, 0, sizeof(zs));
            zs.next_in = (Bytef *)src; zs.avail_in = (uInt)csize;
            if (inflateInit2(&zs, -MAX_WBITS) != Z_OK) { fclose(fp); return NO; }
            uint8_t buf[1u << 16];
            int zr = Z_OK;
            while (zr == Z_OK) {
                zs.next_out = buf; zs.avail_out = sizeof(buf);
                zr = inflate(&zs, Z_NO_FLUSH);
                size_t have = sizeof(buf) - zs.avail_out;
                if (have) {
                    if (written + have > usize || fwrite(buf, 1, have, fp) != have) { writeOK = NO; break; }
                    crc = crc32(crc, buf, (uInt)have);
                    written += have;
                }
                if (zs.avail_in == 0 && zs.avail_out > 0) break;
            }
            inflateEnd(&zs);
            if (zr != Z_STREAM_END || written != usize) writeOK = NO;
        } else {
            fclose(fp);
            if (error) *error = [NSError errorWithDomain:@"CalenorResInject" code:5 userInfo:@{NSLocalizedDescriptionKey: @"材质包使用了不支持的压缩方式或已加密"}];
            return NO;
        }
        if (fclose(fp) != 0) writeOK = NO;
        if (!writeOK) { [fm removeItemAtPath:dst error:nil]; return NO; }
        if ((uint32_t)crc != RIReadU32(c+16)) { [fm removeItemAtPath:dst error:nil]; return NO; }
        totalOut += written;
        extracted++;
    }
    if (extracted == 0) {
        if (error) *error = [NSError errorWithDomain:@"CalenorResInject" code:6 userInfo:@{NSLocalizedDescriptionKey: @"压缩包里没有可用的资源文件"}];
        return NO;
    }
    return YES;
}

static BOOL RIExtractZip(NSString *zipPath, NSString *destDir, NSError **error) {
    return RIExtractZipInternal(zipPath, destDir, nil, error);
}

static BOOL RILooksLikePackRoot(NSString *dir) {
    if (!RIIsDirectory(dir)) return NO;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *markers = @[@"manifest.json", @"pack_manifest.json", @"textures", @"ui", @"sounds",
                                     @"models", @"entity", @"materials", @"particles", @"animations",
                                     @"animation_controllers", @"render_controllers", @"shaders", @"font", @"texts",
                                     @"subpacks", @"attachables", @"blocks.json", @"sounds.json", @"biomes_client.json",
                                     @"lighting", @"atmospherics", @"fog", @"sky_color", @"items", @"blocks", @"fogs", @"texture_sets", @"texture_arrays", @"definitions"];
    for (NSString *m in markers) {
        if ([fm fileExistsAtPath:[dir stringByAppendingPathComponent:m]]) return YES;
    }
    return NO;
}

/// 压缩包解包后可能多包一层同名目录；自动下钻找到真正的包根。

// R117：只从 zip 里提取 pack_icon.png/jpg（不整包解压），用于注入器列表显示材质包封面。
static NSString *RIExtractZipIconCached(NSString *zipPath) {
    if (!RIIsArchivePath(zipPath)) return nil;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *caches = [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject stringByAppendingPathComponent:@"CalenorRIIcons"];
    if (![fm createDirectoryAtPath:caches withIntermediateDirectories:YES attributes:nil error:nil]) return nil;
    NSDictionary *attrs = [fm attributesOfItemAtPath:zipPath error:nil];
    unsigned long long fsize = [attrs fileSize];
    NSString *key=[NSString stringWithFormat:@"%lu-%llu-%.6f",(unsigned long)zipPath.hash,fsize,[attrs[NSFileModificationDate] timeIntervalSince1970]];
    for (NSString *ext in @[@"png", @"jpg"]) {
        NSString *cand = [caches stringByAppendingPathComponent:[key stringByAppendingPathExtension:ext]];
        if ([fm fileExistsAtPath:cand]) return cand;
    }
    NSData *data = [NSData dataWithContentsOfFile:zipPath options:NSDataReadingMappedIfSafe error:nil];
    if (!data || data.length < 22) return nil;
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    NSUInteger len = data.length;
    NSUInteger searchStart = (len > 65557) ? (len - 65557) : 0;
    NSInteger eocd = -1;
    for (NSUInteger i = len - 22; ; i--) {
        if (RIReadU32(bytes + i) == 0x06054b50u) { eocd = (NSInteger)i; break; }
        if (i == searchStart) break;
    }
    if (eocd < 0) return nil;
    const uint8_t *e = bytes + eocd;
    uint16_t entries = RIReadU16(e + 10);
    uint32_t cdSize = RIReadU32(e + 12);
    uint32_t cdOff = RIReadU32(e + 16);
    if (entries == 0 || cdOff > len || cdSize > len - cdOff) return nil;
    NSUInteger pos = cdOff, cdEnd = (NSUInteger)cdOff + cdSize;
    for (uint16_t i = 0; i < entries; i++) {
        if (pos + 46 > cdEnd || RIReadU32(bytes + pos) != 0x02014b50u) break;
        const uint8_t *c = bytes + pos;
        uint16_t method = RIReadU16(c + 10);
        uint32_t csize = RIReadU32(c + 20), usize = RIReadU32(c + 24);
        uint16_t nlen = RIReadU16(c + 28), elen = RIReadU16(c + 30), clen = RIReadU16(c + 32);
        uint32_t localOff = RIReadU32(c + 42);
        if (pos + 46 + nlen + elen + clen > cdEnd) break;
        NSString *rawName = [[NSString alloc] initWithBytes:c + 46 length:nlen encoding:NSUTF8StringEncoding];
        if (!rawName) rawName = [[NSString alloc] initWithBytes:c + 46 length:nlen encoding:NSISOLatin1StringEncoding];
        pos += 46 + nlen + elen + clen;
        NSString *base = rawName.lastPathComponent.lowercaseString;
        if (!([base isEqualToString:@"pack_icon.png"] || [base isEqualToString:@"pack_icon.jpg"])) continue;
        if (usize == 0 || usize > 16ULL * 1024ULL * 1024ULL) continue;
        if ((uint64_t)localOff + 30 > len || RIReadU32(bytes + localOff) != 0x04034b50u) continue;
        uint16_t lnlen = RIReadU16(bytes + localOff + 26), lelen = RIReadU16(bytes + localOff + 28);
        uint64_t dataOff = (uint64_t)localOff + 30 + lnlen + lelen;
        if (dataOff > len || (uint64_t)csize > len - dataOff) continue;
        const uint8_t *src = bytes + dataOff;
        NSData *outData = nil;
        if (method == 0) {
            if (usize != csize) continue;
            outData = [NSData dataWithBytes:src length:csize];
        } else if (method == 8) {
            NSMutableData *out = [NSMutableData dataWithLength:usize];
            z_stream zs; memset(&zs, 0, sizeof(zs));
            zs.next_in = (Bytef *)src; zs.avail_in = (uInt)csize;
            zs.next_out = (Bytef *)out.mutableBytes; zs.avail_out = (uInt)usize;
            if (inflateInit2(&zs, -MAX_WBITS) != Z_OK) continue;
            int zr = inflate(&zs, Z_FINISH); uLong produced = zs.total_out; inflateEnd(&zs);
            if (zr != Z_STREAM_END || produced == 0) continue;
            out.length = (NSUInteger)produced; outData = out;
        } else continue;
        NSString *ext = [base.pathExtension isEqualToString:@"jpg"] ? @"jpg" : @"png";
        NSString *outPath = [caches stringByAppendingPathComponent:[key stringByAppendingPathExtension:ext]];
        if ([outData writeToFile:outPath options:NSDataWritingAtomic error:nil]) return outPath;
        return nil;
    }
    return nil;
}

static NSString *RIFindPackRootDepth(NSString *dir, int depth) {
    if (!RIIsDirectory(dir)) return nil;
    if (RILooksLikePackRoot(dir)) return dir;
    if (depth <= 0) return nil;
    NSArray<NSString *> *items = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:nil];
    NSMutableArray<NSString *> *dirs = [NSMutableArray array];
    for (NSString *item in items ?: @[]) {
        if ([item hasPrefix:@"."] || [item isEqualToString:@"__MACOSX"]) continue;
        NSString *full = [dir stringByAppendingPathComponent:item];
        if ([[[NSFileManager defaultManager] attributesOfItemAtPath:full error:nil][NSFileType] isEqual:NSFileTypeDirectory]) [dirs addObject:full];
    }
    for (NSString *d in dirs) {
        NSString *hit = RIFindPackRootDepth(d, depth - 1);
        if (hit) return hit;
    }
    return nil;
}
static NSString *RIFindPackRoot(NSString *extractedDir) {
    // R110：普通/国际版材质包常见“压缩包内多套一层/两层目录”，递归下钻最多 3 层再判定。
    return RIFindPackRootDepth(extractedDir, 3) ?: extractedDir;
}

// R110：自动优先级评分（越高越后合并、冲突时覆盖低优先级）。
// 显式 manifest priority > pack_manifest > manifest > 功能型内容(entity/render_controllers/ui/font...) > 纯贴图。
static NSInteger RIPackPriorityScore(NSString *packRoot, NSString *name) {
    if(!RIIsDirectory(packRoot) && RIIsArchivePath(packRoot)) {
        NSData *data=[NSData dataWithContentsOfFile:packRoot options:NSDataReadingMappedIfSafe error:nil];
        NSUInteger count=data.length; if(count<22)return 0;
        const uint8_t *b=data.bytes; NSUInteger off=count-22,limit=count>65557?count-65557:0;
        while(off>limit && RIReadU32(b+off)!=0x06054b50u)--off;
        if(RIReadU32(b+off)!=0x06054b50u)return 0;
        NSUInteger pos=RIReadU32(b+off+16),entries=RIReadU16(b+off+10);
        NSMutableSet *markers=[NSMutableSet set]; NSInteger points=0;
        for(NSUInteger i=0;i<entries;i++) @autoreleasepool {
            if(pos+46>off || RIReadU32(b+pos)!=0x02014b50u)return 0;
            NSUInteger len=RIReadU16(b+pos+28), next=pos+46+len+RIReadU16(b+pos+30)+RIReadU16(b+pos+32);
            if(next>off)return 0;
            NSString *path=[[NSString alloc] initWithBytes:b+pos+46 length:len encoding:NSUTF8StringEncoding]; pos=next;
            for(NSString *part in path.lowercaseString.pathComponents) if(![markers containsObject:part]) {
                if ([part isEqual:@"pack_manifest.json"]) points+=1000;
                else if ([part isEqual:@"manifest.json"]) points+=500;
                else if ([@[@"entity",@"render_controllers",@"attachables",@"animation_controllers",@"animations",@"shaders",@"lighting",@"atmospherics",@"materials",@"fogs",@"models",@"ui",@"font",@"texts",@"particles",@"sounds"] containsObject:part]) points+=30;
                else continue;
                [markers addObject:part];
            }
        }
        if ([markers containsObject:@"pack_manifest.json"] && [markers containsObject:@"manifest.json"]) points-=500;
        return points;
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    NSInteger score = 0;
    for (NSString *mf in @[@"pack_manifest.json", @"manifest.json"]) {
        NSString *mp = [packRoot stringByAppendingPathComponent:mf];
        if (![fm fileExistsAtPath:mp]) continue;
        score += [mf isEqualToString:@"pack_manifest.json"] ? 1000 : 500;
        NSData *d = [NSData dataWithContentsOfFile:mp];
        if (!d) break;
        id obj = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
        if ([obj isKindOfClass:[NSDictionary class]]) {
            NSDictionary *dict = (NSDictionary *)obj;
            for (NSString *pk in @[@"priority", @"pack_priority", @"inject_priority"]) {
                id v = dict[pk];
                if (!v) { id h = dict[@"header"]; if ([h isKindOfClass:[NSDictionary class]]) v = ((NSDictionary *)h)[pk]; }
                if ([v respondsToSelector:@selector(doubleValue)]) {
                    double pv = [v doubleValue];
                    if (isfinite(pv)) score += 10000 + (NSInteger)llround(fmax(-100000.,fmin(100000.,pv)) * 100.0);
                }
            }
        }
        break;
    }
    for (NSString *marker in @[@"entity", @"render_controllers", @"attachables", @"animation_controllers", @"animations",
                               @"shaders", @"lighting", @"atmospherics", @"materials", @"fogs", @"models", @"ui", @"font", @"texts", @"particles", @"sounds"]) {
        if ([fm fileExistsAtPath:[packRoot stringByAppendingPathComponent:marker]]) score += 30;
    }
    if ([name.lowercaseString containsString:@"hitbox"] || [name.lowercaseString containsString:@"碰撞"]) score += 20;
    if ([name.lowercaseString containsString:@"cape"] || [name.lowercaseString containsString:@"披风"]) score += 20;
    return score;
}

#pragma mark - 合并复制 + 备份/撤销记录

static BOOL RIBackupDestination(NSString *dst, NSString *backupFilesDir, NSString *rel,
                                NSMutableArray<NSString *> *replaced, NSError **error) {
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:dst]) return YES;
    NSString *bk = [backupFilesDir stringByAppendingPathComponent:rel];
    NSString *parent = bk.stringByDeletingLastPathComponent;
    if (![fm createDirectoryAtPath:parent withIntermediateDirectories:YES attributes:nil error:nil]) return NO;
    if ([fm fileExistsAtPath:bk]) {
        NSString *alt = [bk stringByAppendingFormat:@"-%08x", arc4random()];
        bk = alt;
    }
    if (![fm moveItemAtPath:dst toPath:bk error:error]) return NO;
    [replaced addObject:rel];
    return YES;
}

static BOOL RICopyFileWithBackup(NSString *src, NSString *dst, NSString *backupFilesDir, NSString *rel,
                                 NSMutableArray<NSString *> *added, NSMutableArray<NSString *> *replaced) {
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL existed = [fm fileExistsAtPath:dst];
    NSError *err = nil;
    if (existed && ([replaced containsObject:rel] || [added containsObject:rel])) {
        // R118：同一轮多包覆盖同一文件时，只保留最早（原版）那次备份，后续直接覆盖，避免重复 replaced 导致撤销失败
        [fm removeItemAtPath:dst error:nil];
    } else {
        if (!RIBackupDestination(dst, backupFilesDir, rel, replaced, &err)) return NO;
    }
    NSString *parent = dst.stringByDeletingLastPathComponent;
    if (![fm createDirectoryAtPath:parent withIntermediateDirectories:YES attributes:nil error:&err]) return NO;
    if (![fm copyItemAtPath:src toPath:dst error:&err]) return NO;
    if (!existed && ![replaced containsObject:rel] && ![added containsObject:rel]) [added addObject:rel];
    return YES;
}


#pragma mark - R118 保守 JSON 深度合并（对象/数组按 key 合，标量冲突高优先级胜）

static NSString *RIID121(id v) {
    if ([v isKindOfClass:NSString.class]) return [@"s:" stringByAppendingString:v];
    if ([v isKindOfClass:NSNumber.class]) return [NSString stringWithFormat:@"%c:%@",CFGetTypeID((__bridge CFTypeRef)v)==CFBooleanGetTypeID()?'b':'n',v];
    return @"null";
}
// R137：只有真正需要“解决冲突合并”的 JSON 才深度合并；字体/UI/文本/粒子/光影等一律整文件高优先级覆盖。
static BOOL RIMergeableJSONPath(NSString *rel) {
    if (![rel isKindOfClass:NSString.class] || !rel.length) return NO;
    NSString *l = rel.lowercaseString;
    if (![l hasSuffix:@".json"]) return NO;
    // 明确禁止合并的目录：字体、界面、语言文本、粒子、光影/材质
    NSArray<NSString *> *deny = @[@"font/", @"fonts/", @"ui/", @"texts/", @"languages/",
                                  @"shaders/", @"materials/", @"lighting/", @"atmospherics/", @"fogs/"];
    for (NSString *p in deny) if ([l hasPrefix:p]) return NO;
    // 允许合并：实体/模型/动画/渲染控制器/附着物/粒子（平砍粒子等经常冲突）+ 方块与贴图注册表
    NSArray<NSString *> *allow = @[@"entity/", @"attachables/", @"render_controllers/", @"animation_controllers/",
                                   @"animations/", @"models/", @"particles/"];
    for (NSString *p in allow) if ([l hasPrefix:p]) return YES;
    NSString *last = l.lastPathComponent;
    if ([last isEqualToString:@"blocks.json"] || [last isEqualToString:@"terrain_texture.json"] ||
        [last isEqualToString:@"item_texture.json"] || [last isEqualToString:@"flipbook_textures.json"] ||
        [last isEqualToString:@"sound_definitions.json"]) return YES;
    return NO;
}

static id _Nullable RIDeepMergeJSON(id base, id overlay, NSInteger *conflicts) {
    if (!overlay) return base;
    if (!base) return overlay;
    if ([base isKindOfClass:[NSDictionary class]] && [overlay isKindOfClass:[NSDictionary class]]) {
        NSMutableDictionary *out = [base mutableCopy];
        for (id key in (NSDictionary *)overlay) {
            id ov = ((NSDictionary *)overlay)[key];
            id bv = out[key];
            if (!bv) { out[key] = ov; continue; }
            if (![bv isKindOfClass:NSArray.class] && ![bv isKindOfClass:NSDictionary.class] &&
                ![ov isKindOfClass:NSArray.class] && ![ov isKindOfClass:NSDictionary.class] && [RIID121(bv) isEqual:RIID121(ov)]) continue;
            if ([ov isKindOfClass:NSArray.class] && [bv isKindOfClass:NSArray.class]) {
                // Vectors, ordered transforms, colours and version numbers are not sets.
                NSString *k=[key lowercaseString];
                if ([k containsString:@"color"] || [@[@"origin",@"size",@"scale",@"pivot",@"uv",@"rotation",@"position",@"offset",@"format_version",@"version",@"bounds",@"normal"] containsObject:k]) {
                    if (![bv isEqual:ov]) { out[key]=ov; (*conflicts)++; } continue;
                }
            }
            if (([bv isKindOfClass:[NSDictionary class]] && [ov isKindOfClass:[NSDictionary class]]) ||
                ([bv isKindOfClass:[NSArray class]] && [ov isKindOfClass:[NSArray class]])) {
                id merged = RIDeepMergeJSON(bv, ov, conflicts);
                if (merged) out[key] = merged;
            } else if ([bv isKindOfClass:[NSNumber class]] && [ov isKindOfClass:[NSNumber class]]) {
                out[key] = ov; // 数字冲突高优先级覆盖（含 format_version 等）
                (*conflicts)++;
            } else {
                (*conflicts)++; // 标量/类型冲突：高优先级覆盖
                out[key] = ov;
            }
        }
        return out;
    }
    if ([base isKindOfClass:[NSArray class]] && [overlay isKindOfClass:[NSArray class]]) {
        NSArray *ba = base, *oa = overlay;
        // 优先按 identifier/name/id/path/uuid 唯一键合并数组里的字典元素（如 render_controllers/UI 定义）
        NSArray<NSString *> *candidateKeys = @[@"identifier", @"name", @"id", @"path", @"uuid"];
        NSString *sharedKey = nil;
        BOOL allDict = YES;
        for (id x in ba) if (![x isKindOfClass:[NSDictionary class]]) { allDict = NO; break; }
        if (allDict) for (id x in oa) if (![x isKindOfClass:[NSDictionary class]]) { allDict = NO; break; }
        if (allDict) {
            for (NSString *k in candidateKeys) {
                BOOL ok = YES;
                for (NSDictionary *d in ba) { id v = d[k]; if (![v isKindOfClass:[NSString class]] && ![v isKindOfClass:[NSNumber class]]) { ok = NO; break; } }
                if (!ok) continue;
                for (NSDictionary *d in oa) { id v = d[k]; if (![v isKindOfClass:[NSString class]] && ![v isKindOfClass:[NSNumber class]]) { ok = NO; break; } }
                if (ok) { sharedKey = k; break; }
            }
        }
        if (sharedKey) {
            NSMutableArray *out = [ba mutableCopy];
            NSMutableDictionary<NSString *, NSNumber *> *indexByKey = [NSMutableDictionary dictionary];
            for (NSUInteger i = 0; i < out.count; i++) {
                id v = ((NSDictionary *)out[i])[sharedKey];
                if (v) indexByKey[RIID121(v)] = @(i);
            }
            for (NSDictionary *od in oa) {
                id v = od[sharedKey];
                if (!v) { [out addObject:od]; continue; }
                NSNumber *idx = indexByKey[RIID121(v)];
                if (idx) {
                    id merged = RIDeepMergeJSON(out[idx.unsignedIntegerValue], od, conflicts);
                    if (merged) out[idx.unsignedIntegerValue] = merged;
                } else {
                    indexByKey[RIID121(v)] = @(out.count);
                    [out addObject:od];
                }
            }
            return out;
        }
        // 原始值数组（如 render_controllers 字符串列表）：并集去重，保留两边内容
        BOOL allPrimitives = YES;
        for (id x in ba) if ([x isKindOfClass:[NSDictionary class]] || [x isKindOfClass:[NSArray class]]) { allPrimitives = NO; break; }
        if (allPrimitives) for (id x in oa) if ([x isKindOfClass:[NSDictionary class]] || [x isKindOfClass:[NSArray class]]) { allPrimitives = NO; break; }
        if (allPrimitives) {
            NSMutableArray *out=[NSMutableArray array];
            NSMutableSet *seen=[NSMutableSet set];
            for (NSArray *batch in @[ba,oa]) for(id v in batch) {
                NSString *k=RIID121(v); if (![seen containsObject:k]) { [seen addObject:k]; [out addObject:v]; }
            }
            return out;
        }
        // Mixed string + conditional render controller lists: merge named conditions, preserve order.
        BOOL controllers=YES; NSMutableArray *joined=[NSMutableArray array]; NSMutableDictionary *indices=[NSMutableDictionary dictionary];
        for (NSArray *batch in @[ba,oa]) for (id v in batch) {
            BOOL conditional=[v isKindOfClass:NSDictionary.class] && [v count]==1;
            id key=conditional?[[v allKeys] firstObject]:v;
            if (![key isKindOfClass:NSString.class] || ![key hasPrefix:@"controller.render."]) { controllers=NO; break; }
            NSNumber *n=indices[key];
            if (!n) { indices[key]=@(joined.count); [joined addObject:v]; }
            else if (![joined[n.unsignedIntegerValue] isEqual:v]) { joined[n.unsignedIntegerValue]=v; }
        }
        if(controllers) {
            for(id v in ba) { id key=[v isKindOfClass:NSString.class]?v:[[v allKeys] firstObject];
                if(![joined[[indices[key] unsignedIntegerValue]] isEqual:v]) (*conflicts)++;
            }
            return joined;
        }
        // 其它数组结构无法安全合并：整体按高优先级覆盖并记冲突
        if (![ba isEqual:oa]) (*conflicts)++;
        return oa;
    }
    if ([base isEqual:overlay]) return base;
    (*conflicts)++;
    return overlay; // 根类型不一致：高优先级覆盖
}

static BOOL RIMergeJSONFileWithBackup(NSString *src, NSString *dst, NSString *backupFilesDir, NSString *rel,
                                      NSMutableArray<NSString *> *replaced, NSInteger *conflictsOut) {
    if (!RIMergeableJSONPath(rel)) return NO;
    if (![[src pathExtension].lowercaseString isEqualToString:@"json"]) return NO;
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:dst]) return NO;
    NSData *sd = [NSData dataWithContentsOfFile:src];
    NSData *dd = [NSData dataWithContentsOfFile:dst];
    if (!sd || !dd) return NO;
    id so = [NSJSONSerialization JSONObjectWithData:sd options:0 error:nil];
    id dobj = [NSJSONSerialization JSONObjectWithData:dd options:0 error:nil];
    if (!so || !dobj) return NO;
    // 仅处理根容器为 object/array 的合法 JSON；其它/损坏 JSON 走普通文件覆盖兜底
    if (!([so isKindOfClass:[NSDictionary class]] || [so isKindOfClass:[NSArray class]])) return NO;
    if (!([dobj isKindOfClass:[NSDictionary class]] || [dobj isKindOfClass:[NSArray class]])) return NO;
    NSInteger conflicts = 0;
    id merged = RIDeepMergeJSON(dobj, so, &conflicts);
    if (!merged) return NO;
    NSData *outData = [NSJSONSerialization dataWithJSONObject:merged options:0 error:nil];
    if (!outData) return NO;
    NSString *tmp = [dst stringByAppendingString:@".calenor_merge_tmp"];
    if (![outData writeToFile:tmp options:NSDataWritingAtomic error:nil]) return NO;
    NSError *err = nil;
    BOOL alreadyBacked = [replaced containsObject:rel];
    if (alreadyBacked) {
        [fm removeItemAtPath:dst error:nil];
    } else if (!RIBackupDestination(dst, backupFilesDir, rel, replaced, &err)) {
        [fm removeItemAtPath:tmp error:nil];
        return NO;
    }
    if (![fm moveItemAtPath:tmp toPath:dst error:&err]) {
        // 写回失败：尽力恢复原文件，避免丢失原版
        if (!alreadyBacked) {
            NSString *bk = [backupFilesDir stringByAppendingPathComponent:rel];
            if ([fm fileExistsAtPath:bk]) [fm moveItemAtPath:bk toPath:dst error:nil];
        }
        [fm removeItemAtPath:tmp error:nil];
        return NO;
    }
    if (conflictsOut) *conflictsOut += conflicts;
    return YES;
}

/// 递归合并 src 到 dst：目录只合并不整体替换，同名文件先备份再覆盖，绝不丢原版其余文件。
static void RIMergeDirectory(NSString *srcDir, NSString *dstDir, NSString *backupFilesDir, NSString *relPrefix,
                             BOOL rootLevel, NSMutableArray<NSString *> *added, NSMutableArray<NSString *> *replaced,
                             NSInteger *success, NSInteger *fail,
                             NSInteger *jsonMerged, NSInteger *jsonConflicts) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:srcDir error:nil];
    if (!items) { (*fail)++; return; }
    if (![fm fileExistsAtPath:dstDir]) {
        [fm createDirectoryAtPath:dstDir withIntermediateDirectories:YES attributes:nil error:nil];
    }
    for (NSString *item in items) {
        if (RIIsSkippedName(item, rootLevel)) continue;
        NSString *src = [srcDir stringByAppendingPathComponent:item];
        NSString *dst = [dstDir stringByAppendingPathComponent:item];
        NSString *rel = relPrefix.length ? [relPrefix stringByAppendingPathComponent:item] : item;
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:src isDirectory:&isDir]) continue;
        // 符号链接不跟随、不注入，避免越界读到游戏沙盒外。
        NSDictionary *attrs = [fm attributesOfItemAtPath:src error:nil];
        if ([attrs[NSFileType] isEqual:NSFileTypeSymbolicLink]) continue;
        if (isDir) {
            BOOL dstIsDir = NO;
            if ([fm fileExistsAtPath:dst isDirectory:&dstIsDir] && !dstIsDir) {
                NSError *err = nil;
                if (!RIBackupDestination(dst, backupFilesDir, rel, replaced, &err)) { (*fail)++; continue; }
            }
            RIMergeDirectory(src, dst, backupFilesDir, rel, NO, added, replaced, success, fail, jsonMerged, jsonConflicts);
        } else {
            BOOL mergedJSON = NO;
            if (jsonMerged && [[item pathExtension].lowercaseString isEqualToString:@"json"] && [fm fileExistsAtPath:dst]) {
                mergedJSON = RIMergeJSONFileWithBackup(src, dst, backupFilesDir, rel, replaced, jsonConflicts);
                if (mergedJSON) (*jsonMerged)++;
            }
            if (mergedJSON) { (*success)++; }
            else if (RICopyFileWithBackup(src, dst, backupFilesDir, rel, added, replaced)) { (*success)++; }
            else { (*fail)++; }
        }
    }
}

static void RIWriteMeta(NSString *backupDir, NSString *kind, NSString *target,
                        NSArray<NSString *> *added, NSArray<NSString *> *replaced) {
    NSDictionary *meta = @{@"kind": kind ?: @"", @"target": target ?: @"",
                           @"added": added ?: @[], @"replaced": replaced ?: @[],
                           @"time": @([[NSDate date] timeIntervalSince1970])};
    NSData *data = [NSJSONSerialization dataWithJSONObject:meta options:NSJSONWritingPrettyPrinted error:nil];
    if (data) [data writeToFile:[backupDir stringByAppendingPathComponent:@"meta.json"] options:NSDataWritingAtomic error:nil];
}

#pragma mark - 实现
// Commit only complete per-path results. Keep an immutable copy of every original.
static BOOL RIPath121(NSString *root, NSString *rel) {
    if (!root.length || ![rel isKindOfClass:NSString.class] || !rel.length || ![RISanitizeZipEntry(rel) isEqual:rel]) return NO;
    NSString *path=root;
    for (NSString *component in rel.pathComponents) {
        path=[path stringByAppendingPathComponent:component]; struct stat info;
        if (lstat(path.fileSystemRepresentation,&info)==0) { if(S_ISLNK(info.st_mode)) return NO; }
        else if(errno!=ENOENT) return NO;
    }
    return YES;
}
static BOOL RITarget121(NSString *root, NSString *t) {
    if (![t isKindOfClass:NSString.class] || !t.length || !RIIsDirectory(t)) return NO;
    return [t.stringByDeletingLastPathComponent.stringByStandardizingPath isEqual:root.stringByStandardizingPath] && RIPath121(root,t.lastPathComponent);
}
static BOOL RICopy121(NSString *src, NSString *dst) {
    NSFileManager *fm=NSFileManager.defaultManager;
    NSString *dir=dst.stringByDeletingLastPathComponent;
    if (![fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil]) return NO;
    NSString *tmp=[dir stringByAppendingPathComponent:[@".ri-" stringByAppendingString:NSUUID.UUID.UUIDString]];
    if ([fm copyItemAtPath:src toPath:tmp error:nil] && rename(tmp.fileSystemRepresentation,dst.fileSystemRepresentation)==0) return YES;
    [fm removeItemAtPath:tmp error:nil]; return NO;
}
static BOOL RIPlan121(NSString *src, NSString *prefix, NSMutableDictionary *plan, NSInteger *skips) {
    NSFileManager *fm=NSFileManager.defaultManager;
    NSArray *items=[fm contentsOfDirectoryAtPath:src error:nil]; if (!items || prefix.pathComponents.count>48) return NO;
    for(NSString *name in items) @autoreleasepool {
        if (RIIsSkippedName(name,!prefix.length)) { (*skips)++;continue; }
        NSString *rel=prefix.length?[prefix stringByAppendingPathComponent:name]:name;
        NSString *path=[src stringByAppendingPathComponent:name];
        NSString *kind=[fm attributesOfItemAtPath:path error:nil][NSFileType];
        if ([kind isEqual:NSFileTypeDirectory]) { if(!RIPlan121(path,rel,plan,skips))return NO; continue; }
        if (![kind isEqual:NSFileTypeRegular]) return NO;
        if (!plan[rel]) plan[rel]=[NSMutableArray array];
        [plan[rel] addObject:path];
    }
    return YES;
}
// JSON parse failure means opaque file priority. IO or serialization failure aborts instead.
// 检测两个 JSON 是否有真正的内容冲突（同 key 标量不同 / 同 identifier 元素不同 / 数组覆盖）
static BOOL RIJSONHasConflict(id base, id overlay) {
    if (!base || !overlay) return NO;
    if ([base isKindOfClass:NSDictionary.class] && [overlay isKindOfClass:NSDictionary.class]) {
        for (id k in (NSDictionary *)overlay) {
            id bv = ((NSDictionary *)base)[k], ov = ((NSDictionary *)overlay)[k];
            if (!bv) continue;
            if (RIJSONHasConflict(bv, ov)) return YES;
            if (![bv isKindOfClass:NSDictionary.class] && ![bv isKindOfClass:NSArray.class] &&
                ![ov isKindOfClass:NSDictionary.class] && ![ov isKindOfClass:NSArray.class] && ![bv isEqual:ov]) return YES;
        }
        return NO;
    }
    if ([base isKindOfClass:NSArray.class] && [overlay isKindOfClass:NSArray.class]) {
        if ([base isEqual:overlay]) return NO;
        return YES;
    }
    if (![base isEqual:overlay]) return YES;
    return NO;
}

static BOOL RICompose121(NSString *dst, NSString *rel, NSArray *sources, NSString *out, BOOL merge, NSInteger *merges, NSInteger *conflicts, NSInteger *overwrites) {
    NSFileManager *fm=NSFileManager.defaultManager;
    NSString *input=[fm fileExistsAtPath:dst]?dst:nil;
    id object=nil;
    BOOL json=merge && RIMergeableJSONPath(rel) && [dst.pathExtension.lowercaseString isEqual:@"json"];
    for(NSString *src in sources) @autoreleasepool {
        if (!input) { input=src; continue; }
        if (json) {
            NSData *sd=[NSData dataWithContentsOfFile:src options:NSDataReadingMappedIfSafe error:nil];
            NSData *bd=object?nil:[NSData dataWithContentsOfFile:input options:NSDataReadingMappedIfSafe error:nil];
            if(!sd || (!object && !bd)) return NO;
            id base=object?:[NSJSONSerialization JSONObjectWithData:bd options:0 error:nil];
            id top=[NSJSONSerialization JSONObjectWithData:sd options:0 error:nil];
            if (base && top) {
                // R138：只有合并白名单 + 检测到实际冲突/重叠才深度合并；否则按高优先级整体覆盖。
                BOOL conflict = RIJSONHasConflict(base, top);
                if (conflict || [top isKindOfClass:NSDictionary.class]) {
                    object=RIDeepMergeJSON(base,top,conflicts); if(!object)return NO;
                    (*merges)++; continue;
                }
                object=nil; input=src; (*overwrites)++; continue;
            }
        }
        object=nil; input=src; (*overwrites)++;
    }
    if (![fm createDirectoryAtPath:out.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil])return NO;
    if(object) return [[NSJSONSerialization dataWithJSONObject:object options:0 error:nil] writeToFile:out options:NSDataWritingAtomic error:nil];
    return input && [fm copyItemAtPath:input toPath:out error:nil];
}


@implementation CalenorResourceInjector

+ (instancetype)shared {
    static CalenorResourceInjector *inst = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [[CalenorResourceInjector alloc] init]; });
    return inst;
}

- (NSString *)documentsPath {
    static NSString *path = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        path = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?: NSTemporaryDirectory();
    });
    return path;
}

- (NSString *)documentsFolder:(NSString *)name {
    NSString *dir = [[self documentsPath] stringByAppendingPathComponent:name];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}

- (NSString *)backupRoot {
    NSString *dir = [[self documentsPath] stringByAppendingPathComponent:kRIBackupFolder];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}

- (NSString *)gameDataRoot { return [NSHomeDirectory() stringByAppendingPathComponent:kRIGameDataRel]; }
- (NSString *)resourcePacksRoot { return [NSHomeDirectory() stringByAppendingPathComponent:kRIResourceRel]; }
- (NSString *)packcacheRoot { return [NSHomeDirectory() stringByAppendingPathComponent:kRIPackcacheRel]; }
- (NSString *)skinRecordsDir { return [NSHomeDirectory() stringByAppendingPathComponent:kRISkinRecordsRel]; }
- (NSString *)skinPacksDestDir { return [NSHomeDirectory() stringByAppendingPathComponent:kRISkinPacksRel]; }

- (NSInteger)riScoreForPackDir:(NSString *)dir name:(NSString *)name {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSInteger score = 0;
    if ([fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"pack_manifest.json"]]) score += 1000;
    if ([fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"manifest.json"]]) score += 80;
    NSString *lower = name.lowercaseString;
    if ([lower containsString:@"firstpatch"]) score += 300;
    if ([lower containsString:@"texture"]) score += 120;
    if ([lower containsString:@"_res_"]) score += 120;
    if ([lower containsString:@"vanilla"] || [lower containsString:@"base"]) score += 60;
    // 版本号前缀：3.10.10 → 31010，越大越新
    NSInteger major = 0, minor = 0, patch = 0;
    NSArray<NSString *> *segs = [lower componentsSeparatedByString:@"_"];
    if (segs.count > 0) {
        NSArray<NSString *> *nums = [segs[0] componentsSeparatedByString:@"."];
        if (nums.count >= 2) {
            major = [nums[0] integerValue];
            minor = [nums[1] integerValue];
            if (nums.count >= 3) patch = [nums[2] integerValue];
            if (major > 0 && minor >= 0) score += major * 1000 + minor * 10 + MIN(patch, 9);
        }
    }
    NSDictionary *attrs = [fm attributesOfItemAtPath:dir error:nil];
    NSDate *mdate = attrs[NSFileModificationDate];
    if (mdate) score += (NSInteger)MIN(50.0, MAX(0.0, [mdate timeIntervalSince1970] / 1.0e9));
    return score;
}

- (NSArray<NSString *> *)riSortedBasePackCandidates {
    NSString *root = [self resourcePacksRoot];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *names = [fm contentsOfDirectoryAtPath:root error:nil] ?: @[];
    NSMutableArray<NSDictionary *> *scored = [NSMutableArray array];
    for (NSString *name in names) {
        if ([name hasPrefix:@"."]) continue;
        NSString *full = [root stringByAppendingPathComponent:name];
        if (!RIIsDirectory(full)) continue;
        BOOL hasPackManifest = [fm fileExistsAtPath:[full stringByAppendingPathComponent:@"pack_manifest.json"]];
        BOOL hasManifest = [fm fileExistsAtPath:[full stringByAppendingPathComponent:@"manifest.json"]];
        NSString *lowerName = name.lowercaseString;
        BOOL looksBase = [lowerName containsString:@"firstpatch"] || [lowerName containsString:@"texture"] || [lowerName containsString:@"_res_"];
        if (!hasPackManifest && !hasManifest && !looksBase) continue;
        [scored addObject:@{@"path": full, @"score": @([self riScoreForPackDir:full name:name]), @"name": name}];
    }
    [scored sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSInteger sa = [a[@"score"] integerValue], sb = [b[@"score"] integerValue];
        if (sa != sb) return sa > sb ? NSOrderedAscending : NSOrderedDescending;
        return [(NSString *)b[@"name"] compare:(NSString *)a[@"name"]];
    }];
    NSMutableArray<NSString *> *out = [NSMutableArray arrayWithCapacity:scored.count];
    for (NSDictionary *d in scored) [out addObject:d[@"path"]];
    return out;
}

- (NSArray<NSString *> *)resourcePackCandidates {
    NSString *root = [self resourcePacksRoot];
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    NSString *override = [[NSUserDefaults standardUserDefaults] stringForKey:kRITargetOverrideKey];
    if (override.length && RIIsDirectory(override) && RIPathInside(override, root)) {
        [candidates addObject:override];
    }
    for (NSString *path in [self riSortedBasePackCandidates]) {
        if (![candidates containsObject:path]) [candidates addObject:path];
    }
    return candidates;
}

- (nullable NSString *)extractVANArchiveAtPath:(NSString *)zipPath error:(NSError **)error {
    NSString *tmp = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"CalenorVAN-%@", NSUUID.UUID.UUIDString]];
    // R160：客户端包可能是一整份 IPA/ZIP（Payload/minecraftpe.app/data/resource_packs/vanilla_netease/），
    // 只抽出这一个资源包目录，避免把几百 MB 主程序也解到临时目录。普通资源包 zip 仍走整包解包。
    NSString *prefix = RIFindVANZipPrefix(zipPath);
    if (!RIExtractZipInternal(zipPath, tmp, prefix, error)) {
        [[NSFileManager defaultManager] removeItemAtPath:tmp error:nil];
        return nil;
    }
    return tmp;
}
- (nullable NSString *)findVANPackRootInDirectory:(NSString *)dir {
    return RIFindPackRootDepth(dir, 8) ?: RIFindPackRoot(dir);
}
- (BOOL)looksLikeVANPackRoot:(NSString *)dir {
    if (!dir.length || !RIIsDirectory(dir)) return NO;
    return RILooksLikePackRoot(dir);
}

- (nullable NSString *)detectedResourcePackDir {
    return [self resourcePackCandidates].firstObject;
}

- (nullable NSString *)cyclePreferredResourcePackDir {
    NSArray<NSString *> *base = [self riSortedBasePackCandidates];
    if (base.count == 0) return nil;
    NSString *current = [self detectedResourcePackDir];
    NSUInteger idx = current.length ? [base indexOfObject:current] : NSNotFound;
    NSUInteger next = (idx == NSNotFound) ? 0 : (idx + 1) % base.count;
    NSString *dir = base[next];
    [self setPreferredResourcePackDir:dir];
    return dir;
}

- (void)setPreferredResourcePackDir:(nullable NSString *)dir {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    if (dir.length) [ud setObject:dir forKey:kRITargetOverrideKey];
    else [ud removeObjectForKey:kRITargetOverrideKey];
    [ud synchronize];
    NSLog(@"[Calenor][ResInject] 目标材质包目录切换为: %@", dir ?: @"自动");
}

- (NSString *)ecPluginTargetDir {
    NSString *root = [self packcacheRoot];
    NSString *fixed = [root stringByAppendingPathComponent:kRIECPluginRel];
    NSFileManager *fm = [NSFileManager defaultManager];
    if ([fm fileExistsAtPath:fixed isDirectory:NULL]) return fixed;
    NSArray<NSString *> *names = [fm contentsOfDirectoryAtPath:root error:nil] ?: @[];
    for (NSString *name in names) {
        if ([name containsString:@"ec_nk_ui_beh"]) {
            NSString *full = [root stringByAppendingPathComponent:name];
            if (RIIsDirectory(full)) return full;
        }
    }
    return fixed;
}

static NSString *_Nullable RIFindFolderContainingFile(NSString *rootPath, NSString *fileName) {
    if (!RIIsDirectory(rootPath) || !fileName.length) return nil;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSDirectoryEnumerator *en = [fm enumeratorAtPath:rootPath];
    NSString *rel;
    while ((rel = [en nextObject])) {
        if (![rel.lastPathComponent isEqualToString:fileName]) continue;
        NSString *full = [rootPath stringByAppendingPathComponent:rel];
        return full.stringByDeletingLastPathComponent;
    }
    return nil;
}

- (nullable NSString *)bijidaoPluginTargetDir {
    return RIFindFolderContainingFile([self packcacheRoot], @"HudAddonScript.mcp");
}

#pragma mark 扫描

- (NSArray<NSDictionary<NSString *, id> *> *)scanResourcePacks {
    NSString *dir = [self documentsFolder:kRIDocsMCPacks];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:dir error:nil] ?: @[];
    NSMutableArray<NSDictionary<NSString *, id> *> *out = [NSMutableArray array];
    for (NSString *item in items) {
        if ([item hasPrefix:@"."] || [item isEqualToString:@"README.txt"]) continue;
        NSString *full = [dir stringByAppendingPathComponent:item];
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:full isDirectory:&isDir]) continue;
        if ([[fm attributesOfItemAtPath:full error:nil][NSFileType] isEqual:NSFileTypeSymbolicLink]) continue;
        if (isDir) {
            NSString *nested=RIFindPackRoot(full);
            NSString *iconPath=[nested stringByAppendingPathComponent:@"pack_icon.png"];
            if (![fm fileExistsAtPath:iconPath]) iconPath=[nested stringByAppendingPathComponent:@"pack_icon.jpg"];
            NSMutableDictionary *d = [NSMutableDictionary dictionary];
            d[@"name"] = item; d[@"path"] = full; d[@"isArchive"] = @NO;
            d[@"score"] = @(RIPackPriorityScore(nested, item));
            if ([fm fileExistsAtPath:iconPath]) d[@"iconPath"] = iconPath;
            [out addObject:d];
        } else if (RIIsArchivePath(item)) {
            NSMutableDictionary *d = [NSMutableDictionary dictionary];
            d[@"name"] = item; d[@"path"] = full; d[@"isArchive"] = @YES;
            d[@"score"] = @(RIPackPriorityScore(full, item));
            NSString *ic = RIExtractZipIconCached(full);
            if (ic.length) d[@"iconPath"] = ic;
            [out addObject:d];
        }
    }
    [out sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [(NSString *)a[@"name"] localizedStandardCompare:(NSString *)b[@"name"]];
    }];
    return out;
}

- (NSArray<NSString *> *)scanPluginNames {
    NSString *dir = [self documentsFolder:kRIDocsMCPPlugins];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:dir error:nil] ?: @[];
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (NSString *item in items) {
        if ([item hasPrefix:@"."]) continue;
        if (RIIsDirectory([dir stringByAppendingPathComponent:item])) [out addObject:item];
    }
    [out sortUsingSelector:@selector(localizedStandardCompare:)];
    return out;
}

- (NSArray<NSDictionary<NSString *, id> *> *)scanSkins {
    NSString *dir = [self documentsFolder:kRIDocsSkinPacks];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:dir error:nil] ?: @[];
    NSMutableArray<NSDictionary<NSString *, id> *> *out = [NSMutableArray array];
    for (NSString *file in items) {
        if ([file hasPrefix:@"."]) continue;
        NSString *ext = file.pathExtension.lowercaseString;
        if (![ext isEqualToString:@"png"] && ![ext isEqualToString:@"zip"]) continue;
        NSString *full = [dir stringByAppendingPathComponent:file];
        NSMutableDictionary *d = [NSMutableDictionary dictionary];
        d[@"name"] = file; d[@"path"] = full; d[@"isZip"] = @([ext isEqualToString:@"zip"]);
        if ([ext isEqualToString:@"png"]) d[@"previewPath"] = full;
        [out addObject:d];
    }
    [out sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [(NSString *)a[@"name"] localizedStandardCompare:(NSString *)b[@"name"]];
    }];
    return out;
}

- (NSArray<NSDictionary<NSString *, NSString *> *> *)skinSlots {
    NSString *dir = [self skinRecordsDir];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:dir error:nil] ?: @[];
    NSMutableArray<NSDictionary<NSString *, NSString *> *> *out = [NSMutableArray array];
    for (NSString *file in items) {
        if (![file.pathExtension.lowercaseString isEqualToString:@"json"]) continue;
        NSString *full = [dir stringByAppendingPathComponent:file];
        NSData *data = [NSData dataWithContentsOfFile:full];
        if (!data) continue;
        id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![obj isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *json = (NSDictionary *)obj;
        NSString *displayName = [json[@"name"] isKindOfClass:[NSString class]] && [(NSString *)json[@"name"] length]
            ? (NSString *)json[@"name"] : file;
        [out addObject:@{@"jsonPath": full, @"displayName": displayName}];
    }
    [out sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [(NSString *)a[@"displayName"] localizedStandardCompare:(NSString *)b[@"displayName"]];
    }];
    return out;
}

#pragma mark 队列

- (void)riPostQueueChange {
    void (^post)(void)=^{ [[NSNotificationCenter defaultCenter] postNotificationName:CalenorResourceInjectorQueueDidChangeNotification object:self]; };
    if (NSThread.isMainThread) post(); else dispatch_async(dispatch_get_main_queue(),post);
}

- (NSArray<NSString *> *)riQueueNamesForKey:(NSString *)key {
    NSArray *a = [[NSUserDefaults standardUserDefaults] arrayForKey:key];
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (id v in a ?: @[]) if ([v isKindOfClass:[NSString class]]) [out addObject:(NSString *)v];
    return out;
}

- (NSArray<NSString *> *)riQueuePathsForKey:(NSString *)key {
    NSArray *a = [[NSUserDefaults standardUserDefaults] arrayForKey:key];
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (id v in a ?: @[]) if ([v isKindOfClass:[NSString class]]) [out addObject:(NSString *)v];
    return out;
}

- (void)riSaveQueueNames:(NSArray<NSString *> *)names paths:(NSArray<NSString *> *)paths
                 namesKey:(NSString *)nk pathsKey:(NSString *)pk {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setObject:names ?: @[] forKey:nk];
    [ud setObject:paths ?: @[] forKey:pk];
    // NSUserDefaults persists asynchronously. Do not stall the drag callback.
    [self riPostQueueChange];
}

- (NSArray<NSString *> *)resourceQueueNames { return [self riQueueNamesForKey:kRIQueueNamesKey]; }
- (NSArray<NSString *> *)resourceQueuePaths { return [self riQueuePathsForKey:kRIQueuePathsKey]; }

- (BOOL)addResourcePackToQueue:(NSString *)name path:(NSString *)path {
    if (!name.length || !path.length) return NO;
    NSMutableArray<NSString *> *names = [[self resourceQueueNames] mutableCopy];
    NSMutableArray<NSString *> *paths = [[self resourceQueuePaths] mutableCopy];
    if ([names containsObject:name]) return NO;
    [names addObject:name]; [paths addObject:path];
    [self riSaveQueueNames:names paths:paths namesKey:kRIQueueNamesKey pathsKey:kRIQueuePathsKey];
    return YES;
}

- (void)removeResourcePackFromQueueAtIndex:(NSUInteger)index {
    NSMutableArray<NSString *> *names = [[self resourceQueueNames] mutableCopy];
    NSMutableArray<NSString *> *paths = [[self resourceQueuePaths] mutableCopy];
    if (index >= names.count || index >= paths.count) return;
    [names removeObjectAtIndex:index]; [paths removeObjectAtIndex:index];
    [self riSaveQueueNames:names paths:paths namesKey:kRIQueueNamesKey pathsKey:kRIQueuePathsKey];
}

- (void)clearResourceQueue {
    [self riSaveQueueNames:@[] paths:@[] namesKey:kRIQueueNamesKey pathsKey:kRIQueuePathsKey];
}

// R117：自动把所有扫描到的资源包纳入优先队列；首次按自动评分从低到高排（末位最高优先级），保留用户手动顺序并追加新包。
- (void)syncResourceQueueWithScannedPacks {
    [self riSync121:[self scanResourcePacks]];
}
- (void)riSync121:(NSArray<NSDictionary<NSString *, id> *> *)packs {
    NSMutableDictionary<NSString *, NSDictionary<NSString *, id> *> *byPath = [NSMutableDictionary dictionary];
    for (NSDictionary *p in packs) if ([p[@"path"] isKindOfClass:[NSString class]]) byPath[p[@"path"]] = p;
    NSArray<NSString *> *oldPaths = [self resourceQueuePaths];
    NSArray<NSString *> *oldNames = [self resourceQueueNames];
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (NSUInteger i = 0; i < oldPaths.count; i++) {
        NSString *p = oldPaths[i];
        if (!byPath[p] || [paths containsObject:p]) continue;
        NSString *n=byPath[p][@"name"] ?: p.lastPathComponent;
        [paths addObject:p]; [names addObject:n];
    }
    NSMutableArray<NSDictionary<NSString *, id> *> *missing = [NSMutableArray array];
    for (NSDictionary *p in packs) if (![paths containsObject:p[@"path"]]) [missing addObject:p];
    // 首次/新增包按自动评分升序（低→高，末位覆盖前面）排；以后新包也按评分排并追加到末尾附近
    [missing sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSInteger sa = [a[@"score"] integerValue], sb = [b[@"score"] integerValue];
        if (sa != sb) return sa < sb ? NSOrderedAscending : NSOrderedDescending;
        return [(NSString *)a[@"name"] localizedStandardCompare:(NSString *)b[@"name"]];
    }];
    for(NSDictionary *p in missing) {
        NSUInteger at=0;
        while(at<paths.count && [byPath[paths[at]][@"score"] integerValue]<=[p[@"score"] integerValue]) at++;
        [paths insertObject:p[@"path"] atIndex:at]; [names insertObject:p[@"name"] atIndex:at];
    }
    if (![paths isEqualToArray:oldPaths] || ![names isEqualToArray:oldNames]) {
        [self riSaveQueueNames:names paths:paths namesKey:kRIQueueNamesKey pathsKey:kRIQueuePathsKey];
    }
}

- (void)moveResourceQueueItemFromIndex:(NSInteger)from toIndex:(NSInteger)to {
    NSMutableArray<NSString *> *names = [[self resourceQueueNames] mutableCopy];
    NSMutableArray<NSString *> *paths = [[self resourceQueuePaths] mutableCopy];
    NSInteger n = (NSInteger)paths.count;
    if (from < 0 || from >= n || to < 0 || to >= n || from == to) return;
    if (names.count != paths.count || from >= (NSInteger)names.count) return;
    NSString *pn = names[(NSUInteger)from], *pp = paths[(NSUInteger)from];
    [names removeObjectAtIndex:(NSUInteger)from]; [paths removeObjectAtIndex:(NSUInteger)from];
    [names insertObject:pn atIndex:(NSUInteger)to]; [paths insertObject:pp atIndex:(NSUInteger)to];
    [self riSaveQueueNames:names paths:paths namesKey:kRIQueueNamesKey pathsKey:kRIQueuePathsKey];
}

- (nullable NSString *)coverIconPathForPackPath:(NSString *)path {
    if (![path isKindOfClass:[NSString class]] || path.length == 0) return nil;
    BOOL isDir = NO;
    if ([[NSFileManager defaultManager] fileExistsAtPath:path isDirectory:&isDir] && isDir) {
        for (NSString *n in @[@"pack_icon.png", @"pack_icon.jpg"]) {
            NSString *ic = [path stringByAppendingPathComponent:n];
            if ([[NSFileManager defaultManager] fileExistsAtPath:ic]) return ic;
        }
        return nil;
    }
    return RIExtractZipIconCached(path);
}

- (NSArray<NSString *> *)pluginQueueNames { return [self riQueueNamesForKey:kRIPluginNamesKey]; }
- (NSArray<NSString *> *)pluginQueuePaths { return [self riQueuePathsForKey:kRIPluginPathsKey]; }

- (BOOL)addPluginToQueue:(NSString *)name path:(NSString *)path {
    if (!name.length || !path.length) return NO;
    NSMutableArray<NSString *> *names = [[self pluginQueueNames] mutableCopy];
    NSMutableArray<NSString *> *paths = [[self pluginQueuePaths] mutableCopy];
    if ([names containsObject:name]) return NO;
    [names addObject:name]; [paths addObject:path];
    [self riSaveQueueNames:names paths:paths namesKey:kRIPluginNamesKey pathsKey:kRIPluginPathsKey];
    return YES;
}

- (void)removePluginFromQueueAtIndex:(NSUInteger)index {
    NSMutableArray<NSString *> *names = [[self pluginQueueNames] mutableCopy];
    NSMutableArray<NSString *> *paths = [[self pluginQueuePaths] mutableCopy];
    if (index >= names.count || index >= paths.count) return;
    [names removeObjectAtIndex:index]; [paths removeObjectAtIndex:index];
    [self riSaveQueueNames:names paths:paths namesKey:kRIPluginNamesKey pathsKey:kRIPluginPathsKey];
}

- (void)clearPluginQueue {
    [self riSaveQueueNames:@[] paths:@[] namesKey:kRIPluginNamesKey pathsKey:kRIPluginPathsKey];
}

#pragma mark 备份 / 撤销

- (NSString *)riNewBackupDir {
    NSString *dir = [[self backupRoot] stringByAppendingPathComponent:RITimestampFolderName()];
    NSFileManager *fm = [NSFileManager defaultManager];
    if ([fm fileExistsAtPath:dir]) dir = [dir stringByAppendingFormat:@"-%08x", arc4random()];
    [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}

- (NSArray<NSString *> *)riBackupStackForKey:(NSString *)key {
    id v = [[NSUserDefaults standardUserDefaults] arrayForKey:key];
    if (![v isKindOfClass:[NSArray class]]) return @[];
    NSMutableArray *out = [NSMutableArray array];
    for (id x in (NSArray *)v) if ([x isKindOfClass:[NSString class]] && [(NSString *)x length]) [out addObject:x];
    return out;
}

- (void)riPushBackupDir:(NSString *)dir forStackKey:(NSString *)key {
    if (!dir.length || !key.length) return;
    NSMutableArray<NSString *> *stack = [[self riBackupStackForKey:key] mutableCopy];
    [stack removeObject:dir];
    [stack addObject:dir];
    [[NSUserDefaults standardUserDefaults] setObject:stack forKey:key];
    [[NSUserDefaults standardUserDefaults] synchronize];
}

- (void)riPopBackupDir:(NSString *)dir forStackKey:(NSString *)key {
    if (!dir.length || !key.length) return;
    NSMutableArray<NSString *> *stack = [[self riBackupStackForKey:key] mutableCopy];
    [stack removeObject:dir];
    [[NSUserDefaults standardUserDefaults] setObject:stack forKey:key];
    [[NSUserDefaults standardUserDefaults] synchronize];
}

// 在 backupRoot 里找最新一个指定 kind 的备份（兼容 R115/R116 遗留备份、旧版本未写入栈的情况）
- (nullable NSString *)riNewestBackupDirOfKind:(NSString *)kind {
    NSString *root = [self backupRoot];
    NSArray<NSString *> *names = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:root error:nil] ?: @[];
    NSArray<NSString *> *sorted = [names sortedArrayUsingSelector:@selector(compare:)];
    for (NSString *name in [sorted reverseObjectEnumerator]) {
        NSString *dir = [root stringByAppendingPathComponent:name];
        if (!RIIsDirectory(dir)) continue;
        NSData *md = [NSData dataWithContentsOfFile:[dir stringByAppendingPathComponent:@"meta.json"]];
        id obj = md ? [NSJSONSerialization JSONObjectWithData:md options:0 error:nil] : nil;
        if (![obj isKindOfClass:[NSDictionary class]]) continue;
        NSString *k = ((NSDictionary *)obj)[@"kind"];
        if (kind.length == 0 || [k isEqualToString:kind]) return dir;
    }
    return nil;
}

// 对单个有 meta.json 的备份执行恢复（用 move 把备份文件还原；成功返回 ok=YES 时删除该备份目录）
- (NSDictionary<NSString *, id> *)riUndoBackupDir:(NSString *)backupDir label:(NSString *)label {
    if (!backupDir.length || !RIIsDirectory(backupDir)) {
        return RIMakeResult(NO, 0, 0, [NSString stringWithFormat:@"没有可撤销的%@注入记录", label], nil);
    }
    NSData *metaData = [NSData dataWithContentsOfFile:[backupDir stringByAppendingPathComponent:@"meta.json"]];
    id obj = metaData ? [NSJSONSerialization JSONObjectWithData:metaData options:0 error:nil] : nil;
    if (![obj isKindOfClass:[NSDictionary class]]) {
        return RIMakeResult(NO, 0, 0, @"撤销记录损坏，无法恢复", backupDir);
    }
    NSDictionary *meta = (NSDictionary *)obj;
    NSString *target = [meta[@"target"] isKindOfClass:[NSString class]] ? meta[@"target"] : @"";
    NSArray<NSString *> *added = [meta[@"added"] isKindOfClass:[NSArray class]] ? meta[@"added"] : @[];
    NSArray<NSString *> *replaced = [meta[@"replaced"] isKindOfClass:[NSArray class]] ? meta[@"replaced"] : @[];
    if (!target.length) return RIMakeResult(NO, 0, 0, @"撤销记录缺少目标目录", backupDir);
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *filesDir = [backupDir stringByAppendingPathComponent:@"files"];
    NSInteger okCount = 0, failCount = 0;
    if (!RITarget121(self.backupRoot,backupDir)) return RIMakeResult(NO,0,1,@"备份目录不正确",nil);
    BOOL resource=[meta[@"kind"] isEqual:@"resource"];
    BOOL plugin=[meta[@"kind"] isEqual:@"plugin"];
    if (!(resource && RITarget121(self.resourcePacksRoot,target)) &&
        !(plugin && RIPathInside(target,self.packcacheRoot) && ![target isEqual:self.packcacheRoot] && RIIsDirectory(target)))
        return RIMakeResult(NO,0,1,@"目标已变化，保留备份",backupDir);
    NSSet *newPaths=[NSSet setWithArray:added];
    for(NSArray *batch in @[added,replaced]) for(id rel in batch) {
        if (!RIPath121(target,rel) || RIIsDirectory([target stringByAppendingPathComponent:rel])) return RIMakeResult(NO,0,1,@"目录结构不一致，已停止还原",backupDir);
        if (batch==replaced && ![newPaths containsObject:rel] &&
            (!RIPath121(filesDir,rel) || ![[fm attributesOfItemAtPath:[filesDir stringByAppendingPathComponent:rel] error:nil][NSFileType] isEqual:NSFileTypeRegular]))
            return RIMakeResult(NO,0,1,@"原文件备份缺失，已停止还原",backupDir);
    }
    NSMutableSet<NSString *> *seenAdded = [NSMutableSet set];
    for (id v in added) {
        if (![v isKindOfClass:[NSString class]]) continue;
        NSString *rel = (NSString *)v;
        if ([seenAdded containsObject:rel]) continue; // R118：旧备份可能有重复条目，去重避免误报失败
        [seenAdded addObject:rel];
        NSString *dst = [target stringByAppendingPathComponent:rel];
        if (!RIPathInside(dst, target)) continue;
        if ([fm fileExistsAtPath:dst]) {
            NSError *err = nil;
            if ([fm removeItemAtPath:dst error:&err]) okCount++; else failCount++;
        }
    }
    NSMutableSet<NSString *> *seenReplaced = [NSMutableSet set];
    for (id v in replaced) {
        if (![v isKindOfClass:[NSString class]]) continue;
        NSString *rel = (NSString *)v;
        if ([seenAdded containsObject:rel] || [seenReplaced containsObject:rel]) continue;
        [seenReplaced addObject:rel];
        NSString *bk = [filesDir stringByAppendingPathComponent:rel];
        NSString *dst = [target stringByAppendingPathComponent:rel];
        if (!RIPathInside(dst, target)) continue;
        if (![fm fileExistsAtPath:bk]) {
            // 备份文件不在（可能是同一文件多次覆盖或已被人工移动）：记失败，不静默当成功
            failCount++;
            continue;
        }
        if (RICopy121(bk,dst)) okCount++; else failCount++;
    }
    if (failCount==0 && ![fm removeItemAtPath:backupDir error:nil]) failCount++;
    if (failCount==0 && resource && added.count) {
        NSMutableArray *keep=[NSMutableArray array];
        for(NSDictionary *record in [self riAddedRegistry]) {
            if ([record[@"target"] isEqual:target] && [newPaths containsObject:record[@"rel"]]) continue;
            [keep addObject:record];
        }
        [NSUserDefaults.standardUserDefaults setObject:keep forKey:kRIAddedRegistryKey];
    }
    NSString *msg = [NSString stringWithFormat:@"撤销完成：恢复/移除 %ld 项，失败 %ld 项", (long)okCount, (long)failCount];
    NSLog(@"[Calenor][ResInject] %@ (%@)", msg, backupDir);
    return RIMakeResult(failCount == 0, okCount, failCount, msg, backupDir);
}

- (NSDictionary<NSString *, id> *)riUndoBackupForKey:(NSString *)key stackKey:(NSString *)stackKey kind:(NSString *)kind label:(NSString *)label {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSString *backupDir = nil;
    NSArray<NSString *> *stack = [self riBackupStackForKey:stackKey];
    if (stack.count > 0 && RIIsDirectory(stack.lastObject)) backupDir = stack.lastObject;
    if (!backupDir.length) {
        NSString *legacy = [ud stringForKey:key];
        if (legacy.length && RIIsDirectory(legacy)) backupDir = legacy;
    }
    if (!backupDir.length) backupDir = [self riNewestBackupDirOfKind:kind];
    if (!backupDir.length) return RIMakeResult(NO, 0, 0, [NSString stringWithFormat:@"没有可撤销的%@注入记录", label], nil);
    NSDictionary *res = [self riUndoBackupDir:backupDir label:label];
    if ([res[@"ok"] boolValue]) {
        [self riPopBackupDir:backupDir forStackKey:stackKey];
        NSString *legacy = [ud stringForKey:key];
        if (legacy.length && [legacy isEqualToString:backupDir]) {
            [ud removeObjectForKey:key]; [ud synchronize];
        }
    }
    return res;
}

- (NSDictionary<NSString *, id> *)undoLastResourceInjection {
    return [self riUndoBackupForKey:kRILastBackupResKey stackKey:kRIResBackupStackKey kind:@"resource" label:@"资源包"];
}

- (NSDictionary<NSString *, id> *)undoLastPluginInjection {
    return [self riUndoBackupForKey:kRILastBackupPluginKey stackKey:kRIPluginBackupStackKey kind:@"plugin" label:@"MCP 插件"];
}

// R118：一键还原全部历史备份（资源注入 / 插件注入 / 清理缓存备份，含旧版本遗留目录）。
- (NSDictionary<NSString *, id> *)restoreAllInjections {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *root = [self backupRoot];
    NSMutableOrderedSet<NSString *> *dirs = [NSMutableOrderedSet orderedSet];
    for (NSString *k in @[kRIResBackupStackKey, kRIPluginBackupStackKey, kRICacheBackupStackKey]) {
        for (NSString *d in [self riBackupStackForKey:k]) if (RIIsDirectory(d)) [dirs addObject:d];
    }
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    for (NSString *k in @[kRILastBackupResKey, kRILastBackupPluginKey]) {
        NSString *d = [ud stringForKey:k];
        if (d.length && RIIsDirectory(d)) [dirs addObject:d];
    }
    NSArray<NSString *> *names = [fm contentsOfDirectoryAtPath:root error:nil] ?: @[];
    NSArray<NSString *> *sorted = [names sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        return [b compare:a]; // 时间戳目录名倒序：新→旧
    }];
    for (NSString *n in sorted) {
        NSString *d = [root stringByAppendingPathComponent:n];
        if (RIIsDirectory(d)) [dirs addObject:d];
    }
    NSArray<NSString *> *ordered = dirs.array;
    // 按目录名倒序处理（新的先还原；无时间戳名的按当前顺序兜底）
    ordered = [ordered sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        return [b.lastPathComponent compare:a.lastPathComponent];
    }];
    NSInteger restored = 0, removed = 0, failed = 0;
    NSMutableArray<NSString *> *failNotes = [NSMutableArray array];
    for (NSString *dir in ordered) {
        if (!RIIsDirectory(dir)) continue;
        NSString *metaPath = [dir stringByAppendingPathComponent:@"meta.json"];
        if ([fm fileExistsAtPath:metaPath]) {
            NSData *md = [NSData dataWithContentsOfFile:metaPath];
            id obj = md ? [NSJSONSerialization JSONObjectWithData:md options:0 error:nil] : nil;
            if ([obj isKindOfClass:[NSDictionary class]]) {
                NSString *label = [((NSDictionary *)obj)[@"kind"] isEqualToString:@"plugin"] ? @"MCP 插件" : @"资源包";
                NSDictionary *r = [self riUndoBackupDir:dir label:label];
                restored += [r[@"success"] integerValue];
                failed += [r[@"fail"] integerValue];
                if (![r[@"ok"] boolValue]) return RIMakeResult(NO,restored,MAX((NSInteger)1,failed),@"还原中断，后续备份已保留",dir);
                removed++;
                continue;
            }
            // meta 损坏：保留目录，计失败
            return RIMakeResult(NO,restored,failed+1,@"备份记录损坏，未继续覆盖",dir);
        }
        // 无 meta：清理缓存时移走的原版/缓存文件，按相对 gameDataRoot 路径放回缺失位置
        if (![[self riBackupStackForKey:kRICacheBackupStackKey] containsObject:dir])
            return RIMakeResult(NO,restored,1,@"无法辨认旧备份，已保留现场",dir);
        NSDirectoryEnumerator *en = [fm enumeratorAtPath:dir];
        NSString *relPath;
        BOOL anyLeft = NO;
        while ((relPath = [en nextObject])) {
            if (!([relPath isEqual:@"packcache"] || [relPath isEqual:@"storge"] || [relPath hasPrefix:@"packcache/"] || [relPath hasPrefix:@"storge/"]) || !RIPath121(self.gameDataRoot,relPath) || !RIPath121(dir,relPath))
                return RIMakeResult(NO,restored,1,@"缓存路径不正确，已停止",dir);
            NSString *src = [dir stringByAppendingPathComponent:relPath];
            BOOL isDir = NO;
            if (![fm fileExistsAtPath:src isDirectory:&isDir] || isDir) continue;
            NSString *dst = [[self gameDataRoot] stringByAppendingPathComponent:relPath];
            if ([fm fileExistsAtPath:dst]) { anyLeft = YES; continue; } // 已存在不覆盖
            NSString *parent = dst.stringByDeletingLastPathComponent;
            if (![fm fileExistsAtPath:parent]) [fm createDirectoryAtPath:parent withIntermediateDirectories:YES attributes:nil error:nil];
            NSError *err = nil;
            if ([fm moveItemAtPath:src toPath:dst error:&err]) restored++; else { failed++; anyLeft = YES; }
        }
        if (anyLeft) return RIMakeResult(NO,restored,MAX((NSInteger)1,failed),@"缓存已有新版本，旧副本保留",dir);
        if (!anyLeft) { [fm removeItemAtPath:dir error:nil]; removed++; }
    }
    for (NSString *k in @[kRIResBackupStackKey, kRIPluginBackupStackKey, kRICacheBackupStackKey]) {
        [ud removeObjectForKey:k];
    }
    for (NSString *k in @[kRILastBackupResKey, kRILastBackupPluginKey, kRIAddedRegistryKey]) [ud removeObjectForKey:k];
    [ud synchronize];
    NSString *msg = [NSString stringWithFormat:@"全部还原完成：恢复/移除 %ld 项，清理 %ld 个备份目录，失败 %ld 项", (long)restored, (long)removed, (long)failed];
    if (failNotes.count) msg = [msg stringByAppendingFormat:@"（未完成：%@）", [failNotes componentsJoinedByString:@", "]];
    NSLog(@"[Calenor][ResInject] %@", msg);
    return RIMakeResult(failed == 0, restored + removed, failed, msg, nil);
}

- (NSArray<NSDictionary<NSString *, NSString *> *> *)riAddedRegistry {
    id v = [[NSUserDefaults standardUserDefaults] arrayForKey:kRIAddedRegistryKey];
    if (![v isKindOfClass:[NSArray class]]) return @[];
    NSMutableArray *out = [NSMutableArray array];
    for (id x in (NSArray *)v) if ([x isKindOfClass:NSDictionary.class] && [x[@"target"] isKindOfClass:NSString.class] && [x[@"rel"] isKindOfClass:NSString.class]) [out addObject:x];
    return out;
}

- (void)riRegisterAddedFiles:(NSArray<NSString *> *)added forTarget:(NSString *)target {
    if (!target.length || added.count == 0) return;
    NSMutableArray *reg = [[self riAddedRegistry] mutableCopy];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (NSDictionary *d in reg) [seen addObject:[NSString stringWithFormat:@"%@|%@", d[@"target"] ?: @"", d[@"rel"] ?: @""]];
    BOOL changed = NO;
    for (NSString *rel in added) {
        if (![rel isKindOfClass:[NSString class]] || !rel.length) continue;
        NSString *key = [NSString stringWithFormat:@"%@|%@", target, rel];
        if ([seen containsObject:key]) continue;
        [seen addObject:key];
        [reg addObject:@{@"target": target, @"rel": rel}];
        changed = YES;
    }
    if (changed) {
        [[NSUserDefaults standardUserDefaults] setObject:reg forKey:kRIAddedRegistryKey];
        [[NSUserDefaults standardUserDefaults] synchronize];
    }
}

// 收集所有可确认的“注入新增文件”路径（来源：新增登记 + 所有备份 meta.added），用于恢复原版时清掉残留孤立文件
- (NSMutableSet<NSString *> *)riCollectKnownAddedAbsolutePathsForTargets:(NSSet<NSString *> *)targets {
    NSMutableSet<NSString *> *paths = [NSMutableSet set];
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSDictionary *d in [self riAddedRegistry]) {
        NSString *t = d[@"target"], *rel = d[@"rel"];
        if (!t.length || !rel.length) continue;
        if (targets && ![targets containsObject:t]) continue;
        NSString *p = [t stringByAppendingPathComponent:rel];
        if (RIPathInside(p, t)) [paths addObject:p];
    }
    NSString *root = [self backupRoot];
    NSArray<NSString *> *names = [fm contentsOfDirectoryAtPath:root error:nil] ?: @[];
    for (NSString *name in names) {
        NSString *dir = [root stringByAppendingPathComponent:name];
        if (!RIIsDirectory(dir)) continue;
        NSData *md = [NSData dataWithContentsOfFile:[dir stringByAppendingPathComponent:@"meta.json"]];
        id obj = md ? [NSJSONSerialization JSONObjectWithData:md options:0 error:nil] : nil;
        if (![obj isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *meta = (NSDictionary *)obj;
        if (![meta[@"kind"] isEqualToString:@"resource"]) continue;
        NSString *t = [meta[@"target"] isKindOfClass:[NSString class]] ? meta[@"target"] : @"";
        if (!t.length) continue;
        if (targets && ![targets containsObject:t]) continue;
        NSArray *added = [meta[@"added"] isKindOfClass:[NSArray class]] ? meta[@"added"] : @[];
        for (id v in added) {
            if (![v isKindOfClass:[NSString class]]) continue;
            NSString *rel = (NSString *)v;
            NSString *p = [t stringByAppendingPathComponent:rel];
            if (RIPathInside(p, t)) [paths addObject:p];
        }
    }
    return paths;
}

- (NSDictionary<NSString *, id> *)restoreOriginalVanillaResources {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *target = [self detectedResourcePackDir];
    if (!target.length || !RITarget121(self.resourcePacksRoot, target)) {
        return RIMakeResult(NO, 0, 0, @"未找到游戏材质包目录，无法恢复原版", nil);
    }
    NSString *bundle = [NSBundle mainBundle].bundlePath;
    NSMutableArray<NSString *> *roots = [NSMutableArray array];
    for (NSString *r in @[[bundle stringByAppendingPathComponent:@"data/resource_packs/vanilla"],
                          [bundle stringByAppendingPathComponent:@"data/resource_packs/oreui"]]) {
        if (RIIsDirectory(r)) [roots addObject:r];
    }
    if (roots.count == 0) return RIMakeResult(NO, 0, 1, @"安装包内未找到内置原版资源目录", nil);
    // 先精准清理有记录的注入新增文件（备份 meta.added + 登记表），再覆盖回原版。
    NSMutableSet<NSString *> *known = [self riCollectKnownAddedAbsolutePathsForTargets:[NSSet setWithObject:target]];
    NSInteger removed = 0;
    for (NSString *p in known) {
        if ([fm fileExistsAtPath:p] && [fm removeItemAtPath:p error:nil]) removed++;
    }
    NSDictionary *res = [self riCommit121:roots target:target removing:@[] vanilla:YES];
    BOOL ok = [res[@"ok"] boolValue];
    NSInteger success = [res[@"success"] integerValue], fail = [res[@"fail"] integerValue];
    NSString *msg = [NSString stringWithFormat:@"恢复原版资源：%@；清理注入新增 %ld 个，请完全退出游戏重开",
                     res[@"message"] ?: (ok ? @"完成" : @"失败"), (long)removed];
    return RIMakeResult(ok, success, fail, msg, nil);
}

- (NSDictionary<NSString *, id> *)applyCyanSelectionOverrideEnabled:(BOOL)enabled colorHex:(NSString *)hex {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *target = [self detectedResourcePackDir];
    if (!target.length || !RITarget121(self.resourcePacksRoot, target)) {
        return RIMakeResult(NO, 0, 0, @"未找到游戏材质包目录，无法切换轮廓", nil);
    }
    NSString *backup = [[self backupRoot] stringByAppendingPathComponent:@"OutlineOverride"];
    NSString *matRel = @"materials/ui3D.material";
    NSString *fragRel = @"shaders/glsl/calenor_selection.fragment";
    NSString *matDst = [target stringByAppendingPathComponent:matRel];
    NSString *fragDst = [target stringByAppendingPathComponent:fragRel];
    NSString *matBak = [backup stringByAppendingPathComponent:@"ui3D.material.orig"];
    NSString *fragBak = [backup stringByAppendingPathComponent:@"calenor_selection.fragment.orig"];
    if (!enabled) {
        BOOL ok = YES;
        if ([fm fileExistsAtPath:matBak]) {
            [fm createDirectoryAtPath:matDst.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
            ok = [fm copyItemAtPath:matBak toPath:matDst error:nil];
            [fm removeItemAtPath:matBak error:nil];
        }
        if ([fm fileExistsAtPath:fragBak]) {
            [fm createDirectoryAtPath:fragDst.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
            [fm copyItemAtPath:fragBak toPath:fragDst error:nil];
            [fm removeItemAtPath:fragBak error:nil];
        } else if ([fm fileExistsAtPath:fragDst]) {
            [fm removeItemAtPath:fragDst error:nil];
        }
        [[NSUserDefaults standardUserDefaults] setBool:NO forKey:@"calenor_outline_override_applied"];
        [[NSUserDefaults standardUserDefaults] synchronize];
        return RIMakeResult(ok, ok ? 1 : 0, ok ? 0 : 1, ok ? @"青色选中轮廓已关闭（恢复原版材质，请重启游戏生效）" : @"恢复原版选中材质失败", nil);
    }
    // 读取安装包内置原版 ui3D.material
    NSString *srcMat = [[NSBundle mainBundle].bundlePath stringByAppendingPathComponent:@"data/resource_packs/vanilla/materials/ui3D.material"];
    NSString *orig = [NSString stringWithContentsOfFile:srcMat encoding:NSUTF8StringEncoding error:nil];
    if (!orig.length) return RIMakeResult(NO, 0, 1, @"读取内置 ui3D.material 失败", nil);
    NSRange selRange = [orig rangeOfString:@"\"selection_box\""];
    if (selRange.location == NSNotFound) return RIMakeResult(NO, 0, 1, @"内置 ui3D.material 缺少 selection_box", nil);
    NSUInteger searchStart = selRange.location;
    NSRange tailRange = [orig rangeOfString:@"\"cracks_overlay" options:0 range:NSMakeRange(searchStart, orig.length - searchStart)];
    NSUInteger blockEnd = tailRange.location != NSNotFound ? tailRange.location : orig.length;
    NSRange blockRange = NSMakeRange(searchStart, blockEnd - searchStart);
    NSRange fragRange = [orig rangeOfString:@"\"fragmentShader\": \"shaders/current_color.fragment\"" options:0 range:blockRange];
    if (fragRange.location == NSNotFound) return RIMakeResult(NO, 0, 1, @"selection_box 材质结构不匹配", nil);
    NSString *modified = [orig stringByReplacingCharactersInRange:fragRange withString:@"\"fragmentShader\": \"shaders/calenor_selection.fragment\""];
    // backup once
    [fm createDirectoryAtPath:backup withIntermediateDirectories:YES attributes:nil error:nil];
    if ([fm fileExistsAtPath:matDst] && ![fm fileExistsAtPath:matBak]) [fm copyItemAtPath:matDst toPath:matBak error:nil];
    if ([fm fileExistsAtPath:fragDst] && ![fm fileExistsAtPath:fragBak]) [fm copyItemAtPath:fragDst toPath:fragBak error:nil];
    if (![fm createDirectoryAtPath:matDst.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil] ||
        ![modified writeToFile:matDst atomically:YES encoding:NSUTF8StringEncoding error:nil]) {
        return RIMakeResult(NO, 0, 1, @"写入 ui3D.material 失败", nil);
    }
    CGFloat r = 0.235, g = 0.902, b = 0.902;
    NSString *clean = [hex ?: @"3CE6E6" stringByReplacingOccurrencesOfString:@"#" withString:@""];
    unsigned int v = 0;
    if (clean.length == 6 && [[NSScanner scannerWithString:clean] scanHexInt:&v]) {
        r = ((v >> 16) & 255) / 255.0; g = ((v >> 8) & 255) / 255.0; b = (v & 255) / 255.0;
    }
    NSString *frag = [NSString stringWithFormat:
        @"// __multiversion__\n"
         "// Calenor R125 built-in cyan selection box; original 3D shape/depth preserved.\n"
         "#include \"fragmentVersionSimple.h\"\n"
         "void main()\n{\n    gl_FragColor = vec4(%.4f, %.4f, %.4f, 0.95);\n}\n", r, g, b];
    if (![fm createDirectoryAtPath:fragDst.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil] ||
        ![frag writeToFile:fragDst atomically:YES encoding:NSUTF8StringEncoding error:nil]) {
        return RIMakeResult(NO, 0, 1, @"写入 selection fragment 失败", nil);
    }
    [[NSUserDefaults standardUserDefaults] setBool:YES forKey:@"calenor_outline_override_applied"];
    [[NSUserDefaults standardUserDefaults] synchronize];
    return RIMakeResult(YES, 1, 0, @"青色 3D 原版形状轮廓已启用（请完全退出游戏重开生效）", nil);
}

#pragma mark 资源包注入

- (NSDictionary *)riCommit121:(NSArray<NSString *> *)roots target:(NSString *)target removing:(NSArray<NSString *> *)remove vanilla:(BOOL)vanilla {
    if (!RITarget121(self.resourcePacksRoot,target)) return RIMakeResult(NO,0,1,@"目标包已变化",nil);
    NSFileManager *fm=NSFileManager.defaultManager;
    NSMutableDictionary *plan=[NSMutableDictionary dictionary];
    NSInteger skipped=0,merged=0,conflicts=0,overwrites=0,deleted=0;
    for (NSString *src in roots) if(!RIPlan121(src,@"",plan,&skipped)) return RIMakeResult(NO,0,1,@"资源读取失败，未写入",nil);
    if(!plan.count)return RIMakeResult(NO,0,1,@"没有可用文件",nil);
    NSInteger writes=plan.count;
    for(NSString *rel in remove) if(!plan[rel] && !RIIsSkippedName(rel,YES))plan[rel]=@[];
    NSString *dir=[self riNewBackupDir];
    if(!RITarget121(self.backupRoot,dir))return RIMakeResult(NO,0,1,@"无法创建备份",nil);
    NSString *bk=[dir stringByAppendingPathComponent:@"files"], *stage=[dir stringByAppendingPathComponent:@"prepared"];
    NSMutableArray *added=[NSMutableArray array],*replaced=[NSMutableArray array];
    NSArray *paths=[plan.allKeys sortedArrayUsingSelector:@selector(compare:)];
    BOOL ready=YES;
    for(NSString *rel in paths) @autoreleasepool {
        NSString *dst=[target stringByAppendingPathComponent:rel],*out=[stage stringByAppendingPathComponent:rel];
        if(!RIPath121(target,rel) || RIIsDirectory(dst) || [fm fileExistsAtPath:out] || ([fm fileExistsAtPath:dst] && ![[fm attributesOfItemAtPath:dst error:nil][NSFileType] isEqual:NSFileTypeRegular])) { ready=NO; break; }
        if ([fm fileExistsAtPath:dst]) {
            if (!RICopy121(dst,[bk stringByAppendingPathComponent:rel])) {ready=NO;break;}
            [replaced addObject:rel];
        } else if ([plan[rel] count]) [added addObject:rel];
        if ([plan[rel] count] && !RICompose121(dst,rel,plan[rel],out,!vanilla,&merged,&conflicts,&overwrites)) {ready=NO;break;}
    }
    if(ready) RIWriteMeta(dir,@"resource",target,added,replaced);
    if(!ready || ![fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"meta.json"]]) {
        [fm removeItemAtPath:dir error:nil]; return RIMakeResult(NO,0,1,@"备份或合并失败，原文件未改动",nil);
    }
    [self riPushBackupDir:dir forStackKey:kRIResBackupStackKey];
    for(NSString *rel in paths) @autoreleasepool {
        NSString *dst=[target stringByAppendingPathComponent:rel];
        BOOL ok=RIPath121(target,rel);
        if(ok && [plan[rel] count]) {
            NSString *out=[stage stringByAppendingPathComponent:rel];
            ok=[fm createDirectoryAtPath:dst.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil] && rename(out.fileSystemRepresentation,dst.fileSystemRepresentation)==0;
        } else if(ok && [fm fileExistsAtPath:dst]) { ok=[fm removeItemAtPath:dst error:nil]; if(ok)deleted++; }
        if(!ok){
            NSDictionary *rolled=[self riUndoBackupDir:dir label:@"资源包"];
            BOOL restored=[rolled[@"ok"] boolValue];
            if(restored) [self riPopBackupDir:dir forStackKey:kRIResBackupStackKey];
            return RIMakeResult(NO,0,1,restored?@"写入失败，已回滚":@"回滚未完成，已保留备份",restored?nil:dir);
        }
    }
    [fm removeItemAtPath:stage error:nil];
    if(vanilla) {
        [self riPopBackupDir:dir forStackKey:kRIResBackupStackKey];
        if(![fm removeItemAtPath:dir error:nil]) return RIMakeResult(NO,0,1,@"原版已写入，临时备份未清理",dir);
    } else {
        [self riRegisterAddedFiles:added forTarget:target];
        [NSUserDefaults.standardUserDefaults setObject:dir forKey:kRILastBackupResKey];
    }
    NSString *summary=[NSString stringWithFormat:@"合并 %ld · 冲突 %ld · 覆盖 %ld · 跳过 %ld",(long)merged,(long)conflicts,(long)overwrites,(long)skipped];
    NSMutableDictionary *result=[RIMakeResult(YES,writes,0,summary,vanilla?nil:dir) mutableCopy];
    result[@"jsonMerged"]=@(merged); result[@"jsonConflicts"]=@(conflicts); result[@"overwrites"]=@(overwrites); result[@"skipped"]=@(skipped); result[@"deleted"]=@(deleted);
    return result;
}

- (NSDictionary<NSString *, id> *)injectResourceQueue {
    [self syncResourceQueueWithScannedPacks];
    NSArray<NSString *> *paths = [self resourceQueuePaths];
    if (paths.count == 0) return RIMakeResult(NO, 0, 0, @"没有可注入的资源包", nil);
    NSString *target = [self detectedResourcePackDir];
    if (!target.length) {
        return RIMakeResult(NO, 0, 0, @"未找到游戏材质包目录（resource_packs 下没有带清单的包目录）", nil);
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *docs = [self documentsFolder:kRIDocsMCPacks];
    NSInteger fail = 0;
    NSMutableArray<NSDictionary *> *resolved = [NSMutableArray array];
    NSInteger order = 0;
    for (NSString *src in paths) {
        if (![src isKindOfClass:[NSString class]] || !src.length) { fail++; continue; }
        if (!RIPathInside(src, docs) || ![src.stringByDeletingLastPathComponent isEqual:docs] || !RIPath121(docs,src.lastPathComponent) || ![fm fileExistsAtPath:src]) { fail++; continue; }
        NSString *tempDir = nil;
        NSString *packRoot = src;
        NSError *err = nil;
        if (RIIsArchivePath(src)) {
            tempDir = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"CalenorResInject-%@", [[NSUUID UUID] UUIDString]]];
            if (!RIExtractZip(src, tempDir, &err)) {
                NSLog(@"[Calenor][ResInject] 解包失败 %@: %@", src.lastPathComponent, err.localizedDescription);
                fail++;
                if (tempDir.length) [fm removeItemAtPath:tempDir error:nil];
                continue;
            }
            packRoot = RIFindPackRoot(tempDir);
        } else if (!RIIsDirectory(src)) {
            fail++;
            continue;
        } else {
            packRoot = RIFindPackRoot(src);
        }
        if (!RILooksLikePackRoot(packRoot)) {
            NSLog(@"[Calenor][ResInject] 不是有效资源包: %@", src.lastPathComponent);
            fail++;
            if (tempDir.length) [fm removeItemAtPath:tempDir error:nil];
            continue;
        }
        NSInteger score = RIPackPriorityScore(packRoot, src.lastPathComponent);
        [resolved addObject:@{@"src": src, @"packRoot": packRoot, @"tempDir": tempDir ?: @"",
                              @"score": @(score), @"order": @(order++)}];
    }
    if (resolved.count == 0) {
        NSString *msg = fail > 0 ? @"注入失败：没有可用的材质包（请检查格式）" : @"注入完成：没有可写入的文件";
        return RIMakeResult(NO, 0, fail, msg, nil);
    }
    // R117：严格按队列顺序合并（数组 0=最低 → 末位=最高；UI 拖/上下调整后的手动顺序优先）。
    // 自动优先级在 syncResourceQueueWithScannedPacks 首次入队时已按评分排好；这里不再重排覆盖用户手动顺序。
    [resolved sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSInteger oa = [a[@"order"] integerValue], ob = [b[@"order"] integerValue];
        return oa < ob ? NSOrderedAscending : (oa > ob ? NSOrderedDescending : NSOrderedSame);
    }];
    NSDictionary *result=fail?RIMakeResult(NO,0,fail,@"有资源包无法读取，未写入",nil):
        [self riCommit121:[resolved valueForKey:@"packRoot"] target:target removing:@[] vanilla:NO];
    for(NSDictionary *entry in resolved){ NSString *tmp=entry[@"tempDir"]; if(tmp.length)[fm removeItemAtPath:tmp error:nil]; }
    if ([result[@"ok"] boolValue]) {
        // R133：注入后自动清一次贴图/材质缓存，避免大退重进后图集缓存与基础包不一致出现黑紫块（已备份，可还原）
        NSDictionary *cacheRes = [self cleanGameCache];
        if ([cacheRes[@"ok"] boolValue]) {
            NSMutableDictionary *m = [result mutableCopy];
            NSString *base = [result[@"message"] isKindOfClass:[NSString class]] ? result[@"message"] : @"注入完成";
            m[@"message"] = [base stringByAppendingString:@"；已自动清理贴图缓存（备份可还原）"];
            result = m;
        }
    }
    return result;
}

- (NSDictionary<NSString *, id> *)riCleanFilesMatchingPatterns:(NSArray<NSString *> *)patterns {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *gameRoot = [self gameDataRoot];
    NSMutableArray<NSRegularExpression *> *regexes = [NSMutableArray array];
    for (NSString *p in patterns) {
        NSRegularExpression *r = [NSRegularExpression regularExpressionWithPattern:p options:NSRegularExpressionCaseInsensitive error:nil];
        if (r) [regexes addObject:r];
    }
    NSMutableArray<NSString *> *toMove = [NSMutableArray array];
    // R121：清理缓存绝不扫描 resource_packs（旧实现会把基础材质包里的 ui_common/textures_list 原版文件移走，导致花屏/残留更严重）
    for (NSString *sub in @[@"packcache", @"storge"]) {
        NSString *root = [gameRoot stringByAppendingPathComponent:sub];
        if (!RIIsDirectory(root)) continue;
        NSDirectoryEnumerator *en = [fm enumeratorAtPath:root];
        NSString *rel;
        while ((rel = [en nextObject])) {
            NSString *name = rel.lastPathComponent.lowercaseString;
            if (!name.length) continue;
            NSString *full = [root stringByAppendingPathComponent:rel];
            BOOL isDir = NO;
            if (![fm fileExistsAtPath:full isDirectory:&isDir] || isDir) continue;
            for (NSRegularExpression *re in regexes) {
                if ([re numberOfMatchesInString:name options:0 range:NSMakeRange(0, name.length)] > 0) {
                    [toMove addObject:full];
                    break;
                }
            }
        }
    }
    if (toMove.count == 0) return RIMakeResult(YES, 0, 0, @"没有需要清理的缓存文件", nil);
    NSString *backupDir = [self riNewBackupDir];
    NSInteger okCount = 0, failCount = 0;
    for (NSString *path in toMove) {
        if (!RIPathInside(path, gameRoot) || ![fm fileExistsAtPath:path]) continue;
        NSString *rel = [path substringFromIndex:gameRoot.length];
        while ([rel hasPrefix:@"/"]) rel = [rel substringFromIndex:1];
        NSString *bk = [backupDir stringByAppendingPathComponent:rel];
        [fm createDirectoryAtPath:bk.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
        if ([fm moveItemAtPath:path toPath:bk error:nil]) okCount++; else failCount++;
    }
    if (okCount == 0) {
        [fm removeItemAtPath:backupDir error:nil];
        backupDir = nil;
    } else {
        [self riPushBackupDir:backupDir forStackKey:kRICacheBackupStackKey];
    }
    NSString *msg = [NSString stringWithFormat:@"缓存清理完成：移走 %ld 个文件（已备份），失败 %ld 个", (long)okCount, (long)failCount];
    return RIMakeResult(failCount == 0, okCount, failCount, msg, backupDir);
}

- (NSDictionary<NSString *, id> *)cleanGameCache {
    NSArray<NSString *> *patterns = @[
        @"entity.*\\.json", @".*fancy.*\\.json", @".*sad.*\\.json", @".*fold_menu.*\\.json",
        @"player.*\\.animation.*\\.json", @".*player.*\\.animation_controllers.*\\.json",
        @".*stand_player\\.animation_controllers\\.root\\.v1.*\\.json",
        @".*terrain.*\\.material", @".*entity.*\\.material", @".*sad.*\\.material", @".*fancy.*\\.material",
        @".*_screen\\.json", @".*_section\\.json", @"_ui_defs\\.json",
        @"blockInfoBtn\\.json", @"command_block_screen\\.json", @"enchanting_screen.*\\.json", @"inventory_screen.*\\.json",
        @"netease_chat_screen\\.json", @"netease_general_setting\\.json", @"player_tips\\.json", @"progress_screen\\.json",
        @"report_screen\\.json", @"skin_transform_btn\\.json", @"start_screen\\.json", @"textures_list\\.json", @"ui_common\\.json",
        @"vip_enter_screen\\.json", @".*v_pause_component.*\\.zip", @"3\\.7_v_ui.*",
        @"btn_.*\\.png", @"cs_.*\\.png", @"friends.*\\.png", @"hint\\.png", @"name_btn\\.png", @"panorama_.*\\.png", @"sh_.*\\.png"
    ];
    return [self riCleanFilesMatchingPatterns:patterns];
}

- (NSDictionary<NSString *, id> *)cleanResourceTarget {
    // 不再整目录删除基础材质包！清理行为收敛为“撤销上次资源包注入”，避免把原版贴图清空导致游戏花屏。
    return [self undoLastResourceInjection];
}

#pragma mark MCP 插件注入

- (NSDictionary<NSString *, id> *)injectPluginQueueToDirectory:(NSString *)targetDir {
    NSArray<NSString *> *paths = [self pluginQueuePaths];
    if (paths.count == 0) return RIMakeResult(NO, 0, 0, @"MCP 插件队列为空", nil);
    if (!targetDir.length || !RIIsDirectory(targetDir)) {
        return RIMakeResult(NO, 0, 0, @"目标插件目录不存在", nil);
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *backupDir = [self riNewBackupDir];
    NSString *filesDir = [backupDir stringByAppendingPathComponent:@"files"];
    NSMutableArray<NSString *> *added = [NSMutableArray array];
    NSMutableArray<NSString *> *replaced = [NSMutableArray array];
    NSInteger success = 0, fail = 0;
    // contexts.json 让游戏重建插件上下文：先备份再移除，撤销时可恢复。
    NSString *contextPath = [targetDir stringByAppendingPathComponent:@"contexts.json"];
    if ([fm fileExistsAtPath:contextPath]) {
        NSError *err = nil;
        if (RIBackupDestination(contextPath, filesDir, @"contexts.json", replaced, &err)) success++;
    }
    NSString *docs = [self documentsPath];
    for (NSString *src in paths) {
        if (![src isKindOfClass:[NSString class]] || !src.length) { fail++; continue; }
        if (!RIPathInside(src, docs) || !RIIsDirectory(src)) { fail++; continue; }
        RIMergeDirectory(src, targetDir, filesDir, @"", NO, added, replaced, &success, &fail, NULL, NULL);
    }
    NSString *msg;
    if (success > 0) {
        RIWriteMeta(backupDir, @"plugin", targetDir, added, replaced);
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        [ud setObject:backupDir forKey:kRILastBackupPluginKey];
        [self riPushBackupDir:backupDir forStackKey:kRIPluginBackupStackKey];
        [ud synchronize];
        msg = [NSString stringWithFormat:@"MCP 注入完成：写入 %ld 项，失败 %ld 项", (long)success, (long)fail];
    } else {
        [fm removeItemAtPath:backupDir error:nil];
        backupDir = nil;
        msg = @"MCP 注入失败：没有写入任何文件";
    }
    NSLog(@"[Calenor][ResInject] %@ → %@", msg, targetDir.lastPathComponent);
    return RIMakeResult(success > 0 && fail == 0, success, fail, msg, backupDir);
}

- (NSDictionary<NSString *, id> *)injectPluginQueueToEC {
    if ([self pluginQueuePaths].count == 0) return RIMakeResult(NO, 0, 0, @"MCP 插件队列为空", nil);
    NSString *target = [self ecPluginTargetDir];
    if (!RIIsDirectory(target)) return RIMakeResult(NO, 0, 0, @"EC 目标目录不存在", nil);
    return [self injectPluginQueueToDirectory:target];
}

- (NSDictionary<NSString *, id> *)injectPluginQueueToBijidao {
    if ([self pluginQueuePaths].count == 0) return RIMakeResult(NO, 0, 0, @"MCP 插件队列为空", nil);
    NSString *found = [self bijidaoPluginTargetDir];
    if (!found.length) return RIMakeResult(NO, 0, 0, @"未找到布吉岛插件目录（HudAddonScript.mcp）", nil);
    return [self injectPluginQueueToDirectory:found];
}

#pragma mark 皮肤注入

- (NSDictionary<NSString *, id> *)injectSkinAtPath:(NSString *)skinPath
                                              isZip:(BOOL)isZip
                                    targetRecordPath:(NSString *)recordPath {
    NSFileManager *fm = [NSFileManager defaultManager];
    if (!skinPath.length || ![fm fileExistsAtPath:skinPath]) return RIMakeResult(NO, 0, 0, @"皮肤文件不存在", nil);
    if (!recordPath.length || !RIPathInside(recordPath, [self skinRecordsDir])) return RIMakeResult(NO, 0, 0, @"皮肤记录槽位无效", nil);
    NSData *jsonData = [NSData dataWithContentsOfFile:recordPath];
    if (!jsonData) return RIMakeResult(NO, 0, 0, @"读取皮肤记录失败", nil);
    id obj = [NSJSONSerialization JSONObjectWithData:jsonData options:NSJSONReadingMutableContainers error:nil];
    if (![obj isKindOfClass:[NSMutableDictionary class]]) return RIMakeResult(NO, 0, 0, @"解析皮肤记录失败", nil);
    NSMutableDictionary *json = (NSMutableDictionary *)obj;
    NSString *oldPath = [json[@"path"] isKindOfClass:[NSString class]] ? json[@"path"] : @"";
    NSString *oldBase = [[oldPath lastPathComponent] stringByDeletingPathExtension];
    if (!oldBase.length) return RIMakeResult(NO, 0, 0, @"皮肤记录缺少原文件名", nil);
    NSString *newFileName = [NSString stringWithFormat:@"%@.%@", oldBase, isZip ? @"zip" : @"png"];
    NSString *destDir = [self skinPacksDestDir];
    if (![fm createDirectoryAtPath:destDir withIntermediateDirectories:YES attributes:nil error:nil])
        return RIMakeResult(NO, 0, 0, @"无法创建皮肤目录", nil);
    NSString *destPath = [destDir stringByAppendingPathComponent:newFileName];
    NSString *backupDir = [self riNewBackupDir];
    NSString *filesDir = [backupDir stringByAppendingPathComponent:@"files"];
    NSMutableArray<NSString *> *added = [NSMutableArray array];
    NSMutableArray<NSString *> *replaced = [NSMutableArray array];
    if (!RICopyFileWithBackup(skinPath, destPath, filesDir, newFileName, added, replaced)) {
        [fm removeItemAtPath:backupDir error:nil];
        return RIMakeResult(NO, 0, 0, @"复制皮肤文件失败", nil);
    }
    json[@"path"] = newFileName;
    json[@"is_pack"] = @(isZip);
    NSData *newData = [NSJSONSerialization dataWithJSONObject:json options:NSJSONWritingPrettyPrinted error:nil];
    if (!newData || ![newData writeToFile:recordPath options:NSDataWritingAtomic error:nil]) {
        [fm removeItemAtPath:destPath error:nil];
        if (replaced.count > 0) {
            NSString *bk = [filesDir stringByAppendingPathComponent:newFileName];
            if ([fm fileExistsAtPath:bk]) [fm moveItemAtPath:bk toPath:destPath error:nil];
        }
        [fm removeItemAtPath:backupDir error:nil];
        return RIMakeResult(NO, 0, 0, @"更新皮肤记录失败", nil);
    }
    [fm removeItemAtPath:backupDir error:nil]; // 皮肤只替换目标槽位文件，失败已回滚，无需保留大文件备份
    NSLog(@"[Calenor][ResInject] 皮肤注入成功: %@ → %@", skinPath.lastPathComponent, newFileName);
    return RIMakeResult(YES, 1, 0, @"皮肤注入成功", nil);
}

@end
