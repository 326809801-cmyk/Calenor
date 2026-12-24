#import "CalenorClientVAN.h"
#import "CalenorResourceInjector.h"
#import "CalenorDiag.h"
#import "CalenorVANRedirect.h"
#include <stdio.h>
#include <string.h>
#import "CalenorTheme.h"
#import "CalenorOverlay.h"
@interface CalenorToastView : UIView
+ (void)showToast:(NSString *)message isError:(BOOL)isError;
@end
#import "CalenorUISfx.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <objc/runtime.h>

static NSString * const kVANActiveKey = @"calenor_van_active";
static NSString * const kVANPendingKey = @"calenor_van_pending";
static NSString * const kVANBasePathKey = @"calenor_van_base_path";
static NSString * const kVANSelfTestKey = @"calenor_van_selftest";
static NSString * const kVANOriginalID = @"__original__";
static NSString * const kVANDefaultName = @"默认客户端";

// R158 稳定模式：客户端切换的 GOT/文件重定向默认关闭，避免在加载/游玩时触发未知闪退；
// 需要时把 config key `van_redirect_on` 设为 YES 再开启（仍保持 R157 的 PAC/auth 安全修补）。
static BOOL CLNVanRedirectEnabled(void) {
    // R167：默认改为路径重定向（YuChen 已验证同版游戏可行）；目录交换仅作显式关闭时的兜底。
    return [[CalenorConfig shared] boolForKey:@"van_redirect_on" default:YES];
}
// R167：切换客户端后不再自动清 storge/packcache（R160~R166 的 cleanGameCache 会把
// netease_general_setting / *_screen.json 等移走且不还原，用户看到“切回默认后选项被重置”）。
static BOOL CLNVanCleanCacheOnSwitch(void) {
    return [[CalenorConfig shared] boolForKey:@"van_clean_cache_on_switch" default:NO];
}

static BOOL CLNDirExists(NSString *p) {
    BOOL isDir = NO;
    return p.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:p isDirectory:&isDir] && isDir;
}

static BOOL CLNDirNonEmpty(NSString *p) {
    if (!CLNDirExists(p)) return NO;
    NSArray *items = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:p error:nil];
    return items.count > 0;
}

static NSDictionary *CLNReadJSONDict(NSString *p) {
    if (!p.length) return nil;
    NSData *d = [NSData dataWithContentsOfFile:p];
    if (!d) return nil;
    id o = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    return [o isKindOfClass:NSDictionary.class] ? (NSDictionary *)o : nil;
}

static BOOL CLNWriteJSONDict(NSDictionary *d, NSString *p) {
    if (!d || !p.length) return NO;
    NSData *data = [NSJSONSerialization dataWithJSONObject:d options:NSJSONWritingPrettyPrinted error:nil];
    if (!data) return NO;
    [[NSFileManager defaultManager] createDirectoryAtPath:[p stringByDeletingLastPathComponent]
                              withIntermediateDirectories:YES attributes:nil error:nil];
    return [data writeToFile:p options:NSDataWritingAtomic error:nil];
}

/// 读取资源包根目录的 manifest header.name：nil=没有 manifest；@""=有 manifest 但没写名字
static NSString *CLNManifestName(NSString *dir) {
    if (!CLNDirExists(dir)) return nil;
    for (NSString *mf in @[@"manifest.json", @"pack_manifest.json"]) {
        NSDictionary *d = CLNReadJSONDict([dir stringByAppendingPathComponent:mf]);
        if (!d) continue;
        NSDictionary *header = [d[@"header"] isKindOfClass:NSDictionary.class] ? d[@"header"] : nil;
        NSString *nm = [header[@"name"] isKindOfClass:NSString.class] ? header[@"name"] : nil;
        if (!nm.length) nm = [d[@"name"] isKindOfClass:NSString.class] ? d[@"name"] : nil;
        return nm.length ? nm : @"";
    }
    return nil;
}

__attribute__((unused)) static NSDictionary<NSString *, NSString *> *CLNSnapshotTree(NSString *root) {
    NSMutableDictionary<NSString *, NSString *> *out = [NSMutableDictionary dictionary];
    if (!CLNDirExists(root)) return out;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSDirectoryEnumerator *en = [fm enumeratorAtPath:root];
    NSString *rel;
    while ((rel = [en nextObject])) {
        NSString *full = [root stringByAppendingPathComponent:rel];
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:full isDirectory:&isDir] || isDir) continue;
        NSString *content = [NSString stringWithContentsOfFile:full encoding:NSUTF8StringEncoding error:nil] ?: @"";
        out[rel] = content;
    }
    return out;
}

@interface CalenorClientVANManager ()
- (NSString *)basePackDiagnostics;
- (void)syncRedirectOverlay;
- (NSString *)overlaySummary;
- (BOOL)legacyRestoreIfNeeded;
@end

@implementation CalenorClientVANManager

+ (instancetype)shared {
    static CalenorClientVANManager *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [CalenorClientVANManager new]; });
    return inst;
}

- (NSString *)documentsDir {
    return NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?: NSTemporaryDirectory();
}
- (NSString *)rootDir {
    NSString *d = [[self documentsDir] stringByAppendingPathComponent:@"CalenorVANs"];
    [[NSFileManager defaultManager] createDirectoryAtPath:d withIntermediateDirectories:YES attributes:nil error:nil];
    return d;
}
- (NSString *)packsDir {
    NSString *d = [[self rootDir] stringByAppendingPathComponent:@"packs"];
    [[NSFileManager defaultManager] createDirectoryAtPath:d withIntermediateDirectories:YES attributes:nil error:nil];
    return d;
}
- (NSString *)metaDir {
    NSString *d = [[self rootDir] stringByAppendingPathComponent:@"meta"];
    [[NSFileManager defaultManager] createDirectoryAtPath:d withIntermediateDirectories:YES attributes:nil error:nil];
    return d;
}
- (NSString *)trashDir {
    NSString *d = [[self rootDir] stringByAppendingPathComponent:@"_trash"];
    return d;
}
- (NSString *)originalDir { return [[self rootDir] stringByAppendingPathComponent:@"original_base"]; }
- (NSString *)journalPath { return [[self rootDir] stringByAppendingPathComponent:@"switch_journal.json"]; }

#pragma mark - 状态

- (NSString *)activeID {
    NSString *raw = [[NSUserDefaults standardUserDefaults] stringForKey:kVANActiveKey] ?: @"";
    return raw.length ? raw : kVANOriginalID;
}
- (NSString *)pendingID {
    return [[NSUserDefaults standardUserDefaults] stringForKey:kVANPendingKey] ?: @"";
}
- (BOOL)isUsingDefaultClient {
    return [[self activeID] isEqualToString:kVANOriginalID];
}

- (void)selectPendingPackID:(nullable NSString *)packID {
    @synchronized(self) {
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        NSString *active = [self activeID];
        if (!packID.length || [packID isEqualToString:active]) {
            [ud removeObjectForKey:kVANPendingKey];
        } else {
            [ud setObject:packID forKey:kVANPendingKey];
        }
        [ud synchronize];
    }
}

#pragma mark - 默认客户端（base）定位

static NSArray<NSString *> *CLNBasePackRoots(void) {
    NSString *home = NSHomeDirectory();
    NSMutableArray<NSString *> *roots = [NSMutableArray array];
    NSArray<NSString *> *rels = @[
        @"/Library/games/com.netease/resource_packs",
        @"/Documents/games/com.netease/resource_packs",
        @"/Library/Application Support/games/com.netease/resource_packs",
        @"/games/com.netease/resource_packs",
        @"/Library/games/com.netease/minecraftpe/resource_packs",
        @"/Documents/games/com.netease/minecraftpe/resource_packs"
    ];
    for (NSString *r in rels) {
        NSString *full = [home stringByAppendingPathComponent:r];
        if (![roots containsObject:full]) [roots addObject:full];
    }
    return roots;
}

/// 在 root 下按名字片段搜索目录（深度 ≤ maxDepth），优先精确 vanilla_netease + 带 manifest + 非空
static NSString *CLNFindDirNamedInRoot(NSString *root, NSString *needle, NSInteger maxDepth) {
    if (!CLNDirExists(root) || !needle.length) return nil;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSDirectoryEnumerator *en = [fm enumeratorAtPath:root];
    NSString *rel;
    NSInteger guard = 0;
    NSString *best = nil;
    NSInteger bestScore = -1;
    while ((rel = [en nextObject]) && guard++ < 4000) {
        if ([rel hasPrefix:@"."]) continue;
        NSArray<NSString *> *comps = [rel componentsSeparatedByString:@"/"];
        if ((NSInteger)comps.count > maxDepth) { [en skipDescendants]; continue; }
        NSString *ln = rel.lastPathComponent.lowercaseString;
        if (![ln containsString:needle]) continue;
        NSString *full = [root stringByAppendingPathComponent:rel];
        if (!CLNDirExists(full)) continue;
        NSInteger score = 0;
        if ([ln isEqualToString:@"vanilla_netease"]) score += 100;
        if (CLNManifestName(full) != nil) score += 50;
        if (CLNDirNonEmpty(full)) score += 10;
        if (score > bestScore) { bestScore = score; best = full; }
        if (score >= 160) break;
    }
    return best;
}

- (nullable NSString *)basePackPath {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    NSString *saved = [ud stringForKey:kVANBasePathKey];
    if (saved.length && CLNDirExists(saved) && CLNDirNonEmpty(saved)) {
        return saved;
    }
    NSString *best = nil;
    // 1) 名字含 vanilla_netease（各候选根目录，深度 ≤3）
    for (NSString *root in CLNBasePackRoots()) {
        best = CLNFindDirNamedInRoot(root, @"vanilla_netease", 3);
        if (best.length) break;
    }
    // 2) 退一步：名字含 vanilla
    if (!best.length) {
        for (NSString *root in CLNBasePackRoots()) {
            best = CLNFindDirNamedInRoot(root, @"vanilla", 3);
            if (best.length) break;
        }
    }
    // 3) 用资源注入器候选兜底（仅限 vanilla/base 名字）
    if (!best.length) {
        // R165：游戏自带资源包在 app bundle 里（data/resource_packs/vanilla_netease），本模块的目录交换只动沙盒；
    // 把 bundle 路径是否也存在写进诊断，便于判断“切了沙盒但游戏仍读 bundle”的情况。
    {
        NSString *res = NSBundle.mainBundle.resourcePath ?: @"";
        NSString *bp = [res stringByAppendingPathComponent:@"data/resource_packs/vanilla_netease"];
        [s appendFormat:@"bundleRes=%@\nbundlePack=%@ exists=%d manifest=%@\n",
         res, bp, CLNDirExists(bp) ? 1 : 0, CLNManifestName(bp) ?: @"(nil)"];
    }
    NSArray<NSString *> *cands = [[CalenorResourceInjector shared] resourcePackCandidates];
        CalenorDiagLog(@"VAN", @"候选根目录未命中 vanilla_*，注入器候选=%lu: %@", (unsigned long)cands.count, cands);
        for (NSString *c in cands) {
            NSString *ln = c.lastPathComponent.lowercaseString;
            if ([ln containsString:@"vanilla"] || [ln containsString:@"base"]) { best = c; break; }
        }
        if (!best.length) {
            NSString *det = [[CalenorResourceInjector shared] detectedResourcePackDir];
            if (det.length && CLNDirNonEmpty(det)) best = det;
        }
    }
    // 4) 整个沙盒根目录有界搜索（深度 ≤5；跳过插件自己的大目录）
    if (!best.length) {
        NSString *home = NSHomeDirectory();
        NSFileManager *fm = NSFileManager.defaultManager;
        NSDirectoryEnumerator *en = [fm enumeratorAtPath:home];
        NSString *rel; NSInteger guard = 0;
        while ((rel = [en nextObject]) && guard++ < 40000) {
            if ([rel hasPrefix:@"tmp"] || [rel hasPrefix:@"Documents/CalenorVANs"] ||
                [rel hasPrefix:@"Documents/MCPacks"] || [rel hasPrefix:@"Documents/MCP_plugins"] ||
                [rel hasPrefix:@"Documents/Skin_packs"] || [rel hasPrefix:@"Documents/Calenor"] ||
                [rel hasPrefix:@"Library/Caches"] || [rel hasPrefix:@"Library/Calenor"]) {
                [en skipDescendants]; continue;
            }
            NSArray<NSString *> *comps = [rel componentsSeparatedByString:@"/"];
            if (comps.count > 5) { [en skipDescendants]; continue; }
            NSString *ln = rel.lastPathComponent.lowercaseString;
            if (![ln containsString:@"vanilla_netease"] && ![ln containsString:@"vanilla"]) continue;
            NSString *full = [home stringByAppendingPathComponent:rel];
            if (!CLNDirExists(full)) continue;
            NSInteger score = 0;
            if ([ln isEqualToString:@"vanilla_netease"]) score += 100;
            if (CLNManifestName(full) != nil) score += 50;
            if (CLNDirNonEmpty(full)) score += 10;
            if (score > 5) { best = full; if (score >= 160) break; }
        }
    }
    if (best.length) {
        [ud setObject:best forKey:kVANBasePathKey];
        [ud synchronize];
        CalenorDiagLog(@"VAN", @"basePackPath 命中: %@", best);
        return best;
    }
    CalenorDiagLog(@"VAN", @"basePackPath 未命中。诊断:\n%@", [self basePackDiagnostics]);
    return nil;
}

- (NSString *)basePackDiagnostics {
    NSMutableString *s = [NSMutableString string];
    [s appendFormat:@"home=%@\n", NSHomeDirectory()];
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    NSString *saved = [ud stringForKey:kVANBasePathKey];
    [s appendFormat:@"savedBase=%@ exists=%d\n", saved.length ? saved : @"(空)", (saved.length && CLNDirExists(saved)) ? 1 : 0];
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *root in CLNBasePackRoots()) {
        BOOL ex = CLNDirExists(root);
        [s appendFormat:@"root %@ exists=%d\n", root, ex ? 1 : 0];
        if (!ex) continue;
        NSArray<NSString *> *items = [[fm contentsOfDirectoryAtPath:root error:nil] ?: @[] sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
        [s appendFormat:@"  条目(%lu): ", (unsigned long)items.count];
        NSUInteger n = 0;
        for (NSString *it in items) {
            if (n++ >= 24) { [s appendString:@"…"]; break; }
            NSString *full = [root stringByAppendingPathComponent:it];
            BOOL dir = CLNDirExists(full);
            NSString *mn = dir ? CLNManifestName(full) : nil;
            [s appendFormat:@"%@%@%@ ", it, dir ? @"/" : @"", (mn.length ? [NSString stringWithFormat:@"(manifest=%@)", mn] : @"")];
        }
        [s appendString:@"\n"];
    }
    NSArray<NSString *> *cands = [[CalenorResourceInjector shared] resourcePackCandidates];
    [s appendFormat:@"注入器候选(%lu): %@\n", (unsigned long)cands.count, cands.count ? [cands componentsJoinedByString:@", "] : @"(空)"];
    NSString *gd = [NSHomeDirectory() stringByAppendingPathComponent:@"/Library/games/com.netease"];
    if (CLNDirExists(gd)) {
        NSArray<NSString *> *g = [[fm contentsOfDirectoryAtPath:gd error:nil] ?: @[] sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
        [s appendFormat:@"com.netease 条目: %@\n", [g componentsJoinedByString:@", "]];
    } else {
        [s appendString:@"Library/games/com.netease 不存在\n"];
    }
    return s;
}

- (NSString *)diagnosticReport {
    NSMutableString *s = [NSMutableString string];
    [s appendFormat:@"模式=路径重定向(默认) / 目录交换(仅 van_redirect_on=NO 显式关闭)\n"];
    [s appendString:CalenorVANRedirectReport()];
    [s appendString:@"说明：R158 稳定模式默认停用重定向；真实读取命中>0 才代表游戏实际经重定向读到包；auth/签名槽跳过是防 arm64e PAC 闪退。\n"];
    [s appendFormat:@"重定向开关 van_redirect_on=%d（默认开；关=目录交换） cleanCacheOnSwitch=%d\n", CLNVanRedirectEnabled() ? 1 : 0, CLNVanCleanCacheOnSwitch() ? 1 : 0];
    [s appendFormat:@"active=%@ pending=%@ 默认=%d\n", [self activeID], [self pendingID].length ? [self pendingID] : @"(无)", [self isUsingDefaultClient] ? 1 : 0];
    [s appendFormat:@"overlay=%@\n", [self overlaySummary]];
    BOOL legacy = CLNDirExists([self originalDir]) && CLNDirNonEmpty([self originalDir]);
    [s appendFormat:@"旧版original_base残留=%d\n", legacy ? 1 : 0];
    NSString *baseDbg = [self basePackPath] ?: @"(未找到)";
    [s appendFormat:@"base=%@\nbaseManifest=%@\nactiveMetaName=%@\norigManifest=%@\njournal=%d\n",
     baseDbg, CLNManifestName(baseDbg) ?: @"(nil)", [self displayNameForPackID:[self activeID]] ?: @"(nil)",
     CLNManifestName([self originalDir]) ?: @"(nil)", [[NSFileManager defaultManager] fileExistsAtPath:[self journalPath]] ? 1 : 0];
    NSArray<NSDictionary<NSString *, id> *> *ps = [self packs];
    [s appendFormat:@"已导入包(%lu): ", (unsigned long)ps.count];
    for (NSDictionary *p in ps) [s appendFormat:@"%@[%@] ", p[@"name"], p[@"id"]];
    [s appendString:@"\n"];
    NSDictionary *st = [[NSUserDefaults standardUserDefaults] dictionaryForKey:kVANSelfTestKey];
    if (st) [s appendFormat:@"自检 ok=%d detail=%@\n", [st[@"ok"] boolValue] ? 1 : 0, st[@"detail"] ?: @"-"];
    else [s appendString:@"自检 未运行\n"];
    return s;
}

#pragma mark - 元数据 / 列表

- (NSString *)metaPathForID:(NSString *)packID {
    return [[self metaDir] stringByAppendingPathComponent:[packID stringByAppendingPathExtension:@"json"]];
}

- (void)writeMeta:(NSDictionary *)meta forPackID:(NSString *)packID {
    NSMutableDictionary *m = [meta mutableCopy] ?: [NSMutableDictionary dictionary];
    m[@"id"] = packID;
    CLNWriteJSONDict(m, [self metaPathForID:packID]);
}

- (nullable NSString *)displayNameForPackID:(NSString *)packID {
    if (!packID.length) return nil;
    if ([packID isEqualToString:kVANOriginalID]) return kVANDefaultName;
    NSDictionary *meta = CLNReadJSONDict([self metaPathForID:packID]);
    if (!meta) {
        // 兼容旧版：meta.json 曾写在 packs/<id>/meta.json（首次启动迁移到 meta/）
        NSString *legacy = [[[self packsDir] stringByAppendingPathComponent:packID] stringByAppendingPathComponent:@"meta.json"];
        meta = CLNReadJSONDict(legacy);
        if (meta) [self writeMeta:meta forPackID:packID];
    }
    if (!meta && [packID isEqualToString:[self activeID]]) {
        // 兼容 R144：当前生效包的 meta.json 跟着包内容一起被移进了 base
        NSString *base = [self basePackPath];
        if (base.length) {
            NSDictionary *bm = CLNReadJSONDict([base stringByAppendingPathComponent:@"meta.json"]);
            if (bm) { meta = bm; [self writeMeta:bm forPackID:packID]; }
        }
    }
    NSString *nm = [meta[@"name"] isKindOfClass:NSString.class] ? meta[@"name"] : nil;
    return nm.length ? nm : packID;
}

- (NSArray<NSDictionary<NSString *, id> *> *)packs {
    @synchronized(self) {
        NSMutableDictionary<NSString *, NSDictionary *> *byID = [NSMutableDictionary dictionary];
        NSString *packsDir = [self packsDir];
        NSArray<NSString *> *names = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:packsDir error:nil] ?: @[];
        for (NSString *n in names) {
            if ([n hasPrefix:@"."] || [n hasPrefix:@"old_"]) continue;
            NSString *p = [packsDir stringByAppendingPathComponent:n];
            if (!CLNDirExists(p)) continue;
            NSString *disp = [self displayNameForPackID:n] ?: n;
            byID[n] = @{ @"id": n, @"name": disp };
        }
        NSString *active = [self activeID];
        if (![active isEqualToString:kVANOriginalID] && !byID[active]) {
            // 当前生效包已移入 base，但列表里必须仍然可见
            NSString *disp = [self displayNameForPackID:active] ?: active;
            byID[active] = @{ @"id": active, @"name": disp };
        }
        return [byID.allValues sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            return [(NSString *)a[@"name"] localizedStandardCompare:(NSString *)b[@"name"]];
        }];
    }
}

- (NSArray<NSDictionary<NSString *, id> *> *)clientRows {
    NSMutableArray<NSDictionary<NSString *, id> *> *rows = [NSMutableArray array];
    [rows addObject:@{ @"id": kVANOriginalID, @"name": kVANDefaultName }];
    [rows addObjectsFromArray:[self packs]];
    return rows;
}

#pragma mark - 切换核心（纯路径：真实切换与自检共用）

- (NSDictionary<NSString *, id> *)clnSwitchPending:(NSString *)pending
                                       activeBefore:(NSString *)activeBefore
                                               base:(NSString *)base
                                               orig:(NSString *)orig
                                              packs:(NSString *)packs
                                              trash:(NSString *)trash
                                            journal:(NSString *)journalPath {
    NSFileManager *fm = NSFileManager.defaultManager;
    if (!pending.length) return @{ @"ok": @YES, @"message": @"无待切换", @"active": activeBefore };
    if ([pending isEqualToString:activeBefore]) return @{ @"ok": @YES, @"message": @"已是当前客户端", @"active": activeBefore };
    if ([pending rangeOfString:@"/"].location != NSNotFound || [pending isEqualToString:@"."] || [pending isEqualToString:@".."])
        return @{ @"ok": @NO, @"message": @"客户端标识无效，保持当前资源", @"active": activeBefore };

    BOOL toOriginal = [pending isEqualToString:kVANOriginalID];
    if (!base.length) return @{ @"ok": @NO, @"message": @"未找到默认客户端资源目录，保持当前资源", @"active": activeBefore };
    if (!CLNDirExists(base)) {
        // base 缺失先尝试恢复，绝不把游戏留在空 base
        if (CLNDirExists(orig)) [fm moveItemAtPath:orig toPath:base error:nil];
        if (!CLNDirExists(base)) {
            NSString *packDir = [packs stringByAppendingPathComponent:activeBefore];
            if (![activeBefore isEqualToString:kVANOriginalID] && CLNDirExists(packDir)) {
                [fm moveItemAtPath:packDir toPath:base error:nil];
            }
        }
        if (!CLNDirExists(base)) return @{ @"ok": @NO, @"message": @"默认客户端资源目录不存在，已停止切换", @"active": activeBefore };
    }

    NSString *src = toOriginal ? orig : [packs stringByAppendingPathComponent:pending];
    if (toOriginal) {
        if (!CLNDirExists(orig)) {
            if (![activeBefore isEqualToString:kVANOriginalID]) {
                // 当前 base 是导入包，却没有 original_base 备份：不能把 active 改成默认来“假装切回”。
                return @{ @"ok": @NO, @"message": @"默认客户端备份不存在（original_base 缺失），未切回；请先保留当前客户端或重装默认资源", @"active": activeBefore };
            }
            // 还没切过 / 已经恢复过：base 就是默认客户端 → 幂等成功
            return @{ @"ok": @YES, @"message": @"客户端已切换（当前为默认客户端）", @"active": kVANOriginalID, @"verified": @YES, @"manifest": CLNManifestName(base) ?: @"" };
        }
        if (!CLNDirNonEmpty(orig) || CLNManifestName(orig) == nil) return @{ @"ok": @NO, @"message": @"默认客户端备份不完整（缺少 manifest），保持当前资源", @"active": activeBefore };
    } else {
        if (!CLNDirExists(src)) return @{ @"ok": @NO, @"message": @"目标客户端文件不存在，保持当前资源", @"active": activeBefore };
        if (CLNManifestName(src) == nil) return @{ @"ok": @NO, @"message": @"客户端包结构不完整（缺少 manifest），保持当前资源", @"active": activeBefore };
    }
    NSString *expectedName = CLNManifestName(toOriginal ? orig : src);

    // 规划移动步骤
    NSMutableArray<NSDictionary *> *steps = [NSMutableArray array];
    NSString *trashStamp = [NSString stringWithFormat:@"old_%@", NSUUID.UUID.UUIDString];
    if (toOriginal) {
        // 当前生效的是导入包：base 归位到 packs/<active>，默认备份移回 base
        NSString *dest = [packs stringByAppendingPathComponent:activeBefore];
        if ([activeBefore isEqualToString:kVANOriginalID] || [activeBefore hasPrefix:@"__legacy"] || CLNDirExists(dest)) {
            dest = [trash stringByAppendingPathComponent:trashStamp];
        }
        if (CLNDirExists(dest)) dest = [trash stringByAppendingPathComponent:[NSString stringWithFormat:@"old_%@", NSUUID.UUID.UUIDString]];
        [steps addObject:@{ @"from": base, @"to": dest }];
        [steps addObject:@{ @"from": orig, @"to": base }];
    } else {
        if (!CLNDirExists(orig)) {
            // 首次切换只允许从“默认客户端”出发；若当前已是导入包却没有默认备份，绝不能拿它冒充默认。
            if (![activeBefore isEqualToString:kVANOriginalID]) {
                return @{ @"ok": @NO, @"message": @"默认客户端备份缺失（original_base 缺失），不能把当前导入包当默认备份；请先保留当前客户端或恢复默认备份", @"active": activeBefore };
            }
            // 从默认出发：当前 base 备份为 original_base
            [steps addObject:@{ @"from": base, @"to": orig }];
        } else {
            NSString *dest = [packs stringByAppendingPathComponent:activeBefore];
            if ([activeBefore isEqualToString:kVANOriginalID] || [activeBefore hasPrefix:@"__legacy"] || CLNDirExists(dest)) {
                dest = [trash stringByAppendingPathComponent:trashStamp];
            }
            [steps addObject:@{ @"from": base, @"to": dest }];
        }
        [steps addObject:@{ @"from": src, @"to": base }];
    }

    [fm createDirectoryAtPath:packs withIntermediateDirectories:YES attributes:nil error:nil];
    [fm createDirectoryAtPath:trash withIntermediateDirectories:YES attributes:nil error:nil];
    [fm createDirectoryAtPath:[orig stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:nil];

    NSDictionary *journal = @{
        @"v": @1,
        @"time": @([[NSDate date] timeIntervalSince1970]),
        @"pending": pending,
        @"activeBefore": activeBefore,
        @"base": base,
        @"orig": orig,
        @"steps": steps
    };
    CLNWriteJSONDict(journal, journalPath);

    // 执行移动
    NSMutableArray<NSDictionary *> *done = [NSMutableArray array];
    NSError *err = nil;
    BOOL failed = NO;
    for (NSDictionary *st in steps) {
        NSString *from = st[@"from"];
        NSString *to = st[@"to"];
        [fm createDirectoryAtPath:[to stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:nil];
        if (!CLNDirExists(from)) {
            failed = YES;
            err = [NSError errorWithDomain:@"CalenorVAN" code:10 userInfo:@{ NSLocalizedDescriptionKey: [NSString stringWithFormat:@"源目录不存在（%@）", from.lastPathComponent] }];
            break;
        }
        if (CLNDirExists(to)) {
            failed = YES;
            err = [NSError errorWithDomain:@"CalenorVAN" code:11 userInfo:@{ NSLocalizedDescriptionKey: [NSString stringWithFormat:@"目标目录已存在（%@）", to.lastPathComponent] }];
            break;
        }
        if (![fm moveItemAtPath:from toPath:to error:&err]) { failed = YES; break; }
        [done addObject:st];
    }

    // 校验：base 必须存在、非空，且（切到导入包时）manifest 名称与切换前源目录一致
    BOOL verified = NO;
    NSString *actualName = nil;
    if (!failed) {
        if (CLNDirExists(base) && CLNDirNonEmpty(base)) {
            actualName = CLNManifestName(base);
            if (toOriginal) {
                verified = YES;
            } else if (actualName != nil && (expectedName.length == 0 || [actualName isEqualToString:expectedName])) {
                verified = YES;
            }
        }
        if (!verified) {
            failed = YES;
            err = [NSError errorWithDomain:@"CalenorVAN" code:12 userInfo:@{ NSLocalizedDescriptionKey: @"切换后校验未通过" }];
        }
    }

    if (failed) {
        NSInteger rollbackFail = 0;
        for (NSInteger i = (NSInteger)done.count - 1; i >= 0; i--) {
            NSString *from = done[(NSUInteger)i][@"from"];
            NSString *to = done[(NSUInteger)i][@"to"];
            if (CLNDirExists(to) && !CLNDirExists(from)) {
                [fm createDirectoryAtPath:[from stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:nil];
                if (![fm moveItemAtPath:to toPath:from error:nil]) rollbackFail++;
            }
        }
        if (!CLNDirExists(base) && CLNDirExists(orig)) [fm moveItemAtPath:orig toPath:base error:nil];
        [fm removeItemAtPath:journalPath error:nil];
        NSString *why = err.localizedDescription ?: @"未知错误";
        NSString *msg = [NSString stringWithFormat:@"切换失败：%@", why];
        if (rollbackFail > 0) msg = [msg stringByAppendingString:@"（部分目录回滚失败，已保留备份）"];
        CalenorDiagLog(@"VAN", @"switch %@→%@ 失败: %@ (rollbackFail=%ld)", activeBefore, pending, why, (long)rollbackFail);
        NSLog(@"[CalenorVAN] switch %@ → %@ FAILED: %@ (rollbackFail=%ld)", activeBefore, pending, why, (long)rollbackFail);
        return @{ @"ok": @NO, @"message": msg, @"active": activeBefore };
    }

    [fm removeItemAtPath:journalPath error:nil];
    NSString *okMsg = toOriginal ? @"客户端已切换（当前为默认客户端）" : @"客户端已切换";
    CalenorDiagLog(@"VAN", @"switch %@→%@ OK base=%@ manifest=%@", activeBefore, pending, base, actualName ?: @"-");
    NSLog(@"[CalenorVAN] switch %@ → %@ OK base=%@ manifest=%@", activeBefore, pending, base, actualName ?: @"-");
    return @{ @"ok": @YES, @"message": okMsg, @"active": pending, @"verified": @YES, @"manifest": actualName ?: @"", @"base": base };
}

- (NSDictionary<NSString *, id> *)clnRecoverWithBase:(NSString *)base
                                                orig:(NSString *)orig
                                               packs:(NSString *)packs
                                             journal:(NSString *)journalPath {
    NSFileManager *fm = NSFileManager.defaultManager;
    BOOL recovered = NO;
    NSDictionary *j = CLNReadJSONDict(journalPath);
    if (j) {
        NSArray *steps = [j[@"steps"] isKindOfClass:NSArray.class] ? j[@"steps"] : @[];
        NSInteger rolled = 0, failed = 0;
        for (NSInteger i = (NSInteger)steps.count - 1; i >= 0; i--) {
            id si = steps[(NSUInteger)i];
            if (![si isKindOfClass:NSDictionary.class]) continue;
            NSDictionary *st = (NSDictionary *)si;
            NSString *from = [st[@"from"] isKindOfClass:NSString.class] ? st[@"from"] : nil;
            NSString *to = [st[@"to"] isKindOfClass:NSString.class] ? st[@"to"] : nil;
            if (!from.length || !to.length) continue;
            if (CLNDirExists(to) && !CLNDirExists(from)) {
                [fm createDirectoryAtPath:[from stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:nil];
                if ([fm moveItemAtPath:to toPath:from error:nil]) rolled++; else failed++;
            }
        }
        [fm removeItemAtPath:journalPath error:nil];
        recovered = YES;
        CalenorDiagLog(@"VAN", @"recover journal: rolled=%ld failed=%ld", (long)rolled, (long)failed);
        NSLog(@"[CalenorVAN] recover: rolled=%ld failed=%ld", (long)rolled, (long)failed);
    }
    BOOL repaired = NO;
    BOOL repairedFromOrig = NO;
    NSString *repairedActive = kVANOriginalID;
    if (base.length && !CLNDirExists(base)) {
        if (CLNDirExists(orig) && CLNDirNonEmpty(orig)) {
            if ([fm moveItemAtPath:orig toPath:base error:nil]) { repaired = YES; repairedFromOrig = YES; }
        } else if (CLNDirNonEmpty(orig)) {
            // 备份残缺（有目录但没内容）不能当默认恢复
        } else {
            NSString *active = [self activeID];
            NSString *packDir = [packs stringByAppendingPathComponent:active];
            if (![active isEqualToString:kVANOriginalID] && CLNDirExists(packDir)) {
                if ([fm moveItemAtPath:packDir toPath:base error:nil]) {
                    repaired = YES; repairedFromOrig = NO; repairedActive = active;
                }
            }
        }
        if (repaired) {
            NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
            [ud setObject:repairedActive forKey:kVANActiveKey];
            [ud removeObjectForKey:kVANPendingKey];
            [ud synchronize];
            NSLog(@"[CalenorVAN] recover: base 缺失，已恢复目录；active=%@ fromOrig=%d", repairedActive, repairedFromOrig ? 1 : 0);
        }
    }
    return @{ @"ok": @(base.length && CLNDirExists(base)),
              @"recovered": @(recovered),
              @"repaired": @(repaired),
              @"message": recovered ? @"已恢复上次中断的切换" : (repaired ? @"已恢复默认客户端目录" : @"无需恢复") };
}

- (NSDictionary<NSString *, id> *)recoverInterruptedSwitch {
    @synchronized(self) {
        NSString *base = [self basePackPath] ?: @"";
        NSDictionary *res = [self clnRecoverWithBase:base orig:[self originalDir] packs:[self packsDir] journal:[self journalPath]];
        if (![res[@"ok"] boolValue] && !base.length) {
            // 找不到 base 时也记录一笔
            NSMutableDictionary *m = [res mutableCopy];
            m[@"message"] = @"未找到默认客户端目录，无法恢复";
            return m;
        }
        return res;
    }
}

- (void)syncRedirectOverlay {
    if (!CLNVanRedirectEnabled()) {
        CalenorVANRedirectSetOverlay(NULL);
        return;
    }
    NSString *active = [self activeID];
    if ([active isEqualToString:kVANOriginalID]) {
        CalenorVANRedirectSetOverlay(NULL);
        return;
    }
    NSString *packDir = [[self packsDir] stringByAppendingPathComponent:active];
    if (CLNDirExists(packDir) && CLNDirNonEmpty(packDir)) {
        CalenorVANRedirectSetOverlay(packDir.fileSystemRepresentation);
    } else {
        NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
        [ud setObject:kVANOriginalID forKey:kVANActiveKey];
        [ud removeObjectForKey:kVANPendingKey];
        [ud synchronize];
        CalenorVANRedirectSetOverlay(NULL);
        CalenorDiagLog(@"VAN", @"active=%@ 客户端包目录不存在，已回退默认客户端", active);
    }
}

- (NSString *)overlaySummary {
    const char *ov = CalenorVANRedirectOverlay();
    return (ov && *ov) ? [NSString stringWithUTF8String:ov] : @"(关闭/默认客户端)";
}

- (NSDictionary<NSString *, id> *)applyPendingIfNeeded {
    @synchronized(self) {
        NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
        NSString *pending = [self pendingID];
        NSString *active = [self activeID];
        if (!pending.length) {
            [self syncRedirectOverlay];
            return @{ @"ok": @YES, @"message": @"无待切换", @"active": active };
        }
        CalenorDiagLog(@"VAN", @"apply 开始 pending=%@ active=%@ redirect=%d", pending, active, CLNVanRedirectEnabled() ? 1 : 0);
        if ([pending isEqualToString:active]) {
            [ud removeObjectForKey:kVANPendingKey];
            [ud synchronize];
            [self syncRedirectOverlay];
            return @{ @"ok": @YES, @"message": @"已是当前客户端", @"active": active };
        }

        if (!CLNVanRedirectEnabled()) {
            // R160：默认稳定模式不装 GOT 重定向；改用可回滚目录交换（只动沙盒 resource_packs/vanilla_netease）。
            // 旧版 R153~R159 默认关闭重定向后 apply 直接拒绝，所以“切换”看起来是空壳；这里改走真实交换。
            NSString *base = [self basePackPath];
            if (!base.length || !CLNDirExists(base)) {
                [ud removeObjectForKey:kVANPendingKey];
                [ud synchronize];
                CalenorDiagLog(@"VAN", @"apply 失败：未找到游戏资源包目录 base=%@", base ?: @"(nil)");
                return @{ @"ok": @NO, @"message": @"未找到游戏资源包目录，无法切换（诊断页看 basePackPath）", @"active": active };
            }
            NSDictionary *res = [self clnSwitchPending:pending activeBefore:active base:base orig:[self originalDir]
                                                 packs:[self packsDir] trash:[self trashDir] journal:[self journalPath]];
            if (![res[@"ok"] boolValue]) {
                CalenorDiagLog(@"VAN", @"apply 目录交换失败: %@", res[@"message"] ?: @"");
                return res;
            }
            [ud setObject:pending forKey:kVANActiveKey];
            [ud removeObjectForKey:kVANPendingKey];
            [ud synchronize];
            [self syncRedirectOverlay];
            NSDictionary *cacheRes = CLNVanCleanCacheOnSwitch() ? [[CalenorResourceInjector shared] cleanGameCache]
                                                                 : @{ @"ok": @NO, @"message": @"已关闭（防止误清游戏设置）" };
            BOOL toOriginal = [pending isEqualToString:kVANOriginalID];
            NSString *msg = toOriginal ? @"已切回默认客户端，重启游戏后生效" : @"客户端已切换，重启游戏后生效";
            CalenorDiagLog(@"VAN", @"apply(目录交换) 成功 active=%@ cache=%d base=%@", [self activeID], [cacheRes[@"ok"] boolValue] ? 1 : 0, base);
            NSLog(@"[CalenorVAN] apply(dirswap) OK active=%@ cache=%d", [self activeID], [cacheRes[@"ok"] boolValue] ? 1 : 0);
            return @{ @"ok": @YES, @"message": msg, @"active": [self activeID], @"verified": @YES };
        }

        // 以下为显式开启 van_redirect_on=YES 时的路径重定向模式（原 R153/R154 行为）。
        if (![pending isEqualToString:kVANOriginalID]) {
            if (CalenorVANRedirectSlotCount() <= 0) {
                [ud removeObjectForKey:kVANPendingKey];
                [ud synchronize];
                CalenorDiagLog(@"VAN", @"apply 失败：文件读取重定向未安装（slot=0），保持当前客户端 active=%@", active);
                return @{ @"ok": @NO, @"message": @"文件读取重定向未安装（系统限制或安全页），未切换，保持当前客户端", @"active": active };
            }
            NSString *packDir = [[self packsDir] stringByAppendingPathComponent:pending];
            if (!CLNDirExists(packDir) || !CLNDirNonEmpty(packDir)) {
                [ud removeObjectForKey:kVANPendingKey];
                [ud synchronize];
                CalenorDiagLog(@"VAN", @"apply 失败：客户端包目录不存在 %@", packDir);
                return @{ @"ok": @NO, @"message": @"目标客户端文件不存在，保持当前资源", @"active": active };
            }
            if (CLNManifestName(packDir) == nil) {
                [ud removeObjectForKey:kVANPendingKey];
                [ud synchronize];
                CalenorDiagLog(@"VAN", @"apply 失败：客户端包缺少 manifest %@", packDir);
                return @{ @"ok": @NO, @"message": @"客户端包结构不完整（缺少 manifest），保持当前资源", @"active": active };
            }
        }
        [ud setObject:pending forKey:kVANActiveKey];
        [ud removeObjectForKey:kVANPendingKey];
        [ud synchronize];
        [self syncRedirectOverlay];
        NSDictionary *cacheRes = CLNVanCleanCacheOnSwitch() ? [[CalenorResourceInjector shared] cleanGameCache]
                                                             : @{ @"ok": @NO, @"message": @"已关闭（防止误清游戏设置）" };
        CalenorDiagLog(@"VAN", @"apply 成功 active=%@（路径重定向）overlay=%@ cache=%d", [self activeID], [self overlaySummary], [cacheRes[@"ok"] boolValue] ? 1 : 0);
        NSLog(@"[CalenorVAN] apply OK active=%@ redirect=%@ cache=%d", [self activeID], [self overlaySummary], [cacheRes[@"ok"] boolValue] ? 1 : 0);
        return @{ @"ok": @YES, @"message": ([pending isEqualToString:kVANOriginalID] ? @"客户端已切换（当前为默认客户端）" : @"客户端已切换（启动游戏前生效）"), @"active": [self activeID] };
    }
}

- (BOOL)legacyRestoreIfNeeded {
    NSString *orig = [self originalDir];
    if (!CLNDirExists(orig) || !CLNDirNonEmpty(orig)) return NO;
    NSString *base = [self basePackPath];
    if (!base.length) {
        CalenorDiagLog(@"VAN", @"发现旧版 original_base，但未定位到被替换目录，暂不自动搬回（诊断页可看详情）");
        return NO;
    }
    NSString *active = [self activeID];
    // R162：active 已是默认时，base 就是当前默认包；遗留的 original_base 是陈年备份，不能拿它覆盖当前 base。
    if ([active isEqualToString:kVANOriginalID]) {
        CalenorDiagLog(@"VAN", @"legacyRestore 跳过：active 已是默认，遗留 original_base 不自动覆盖当前 base");
        return NO;
    }
    // R160：目录交换模式下，active 是导入包、base 就是该包、original_base 是默认备份，这是正常状态，绝不能当旧残留还原。
    if (![active isEqualToString:kVANOriginalID] && CLNDirExists(base) && CLNDirNonEmpty(base)) {
        NSString *gotName = CLNManifestName(base);
        NSDictionary *activeMeta = CLNReadJSONDict([self metaPathForID:active]);
        NSString *wantName = [activeMeta[@"name"] isKindOfClass:NSString.class] ? activeMeta[@"name"] : nil;
        BOOL nameOK = (gotName != nil) && (gotName.length == 0 || wantName.length == 0 || [gotName isEqualToString:wantName]);
        if (nameOK) {
            CalenorDiagLog(@"VAN", @"legacyRestore 跳过：当前为目录交换正常态 active=%@ base=%@ manifest=%@", active, base, gotName);
            return NO;
        }
        CalenorDiagLog(@"VAN", @"legacyRestore 注意：active=%@ 但 base manifest=%@ 与 meta name=%@ 不一致，按旧残留处理", active, gotName ?: @"(nil)", wantName ?: @"(nil)");
    }
    NSString *activeBefore = [active isEqualToString:kVANOriginalID] ? @"__legacy_previous__" : active;
    NSDictionary *res = [self clnSwitchPending:kVANOriginalID activeBefore:activeBefore base:base
                                          orig:orig packs:[self packsDir] trash:[self trashDir] journal:[self journalPath]];
    if ([res[@"ok"] boolValue]) {
        NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
        [ud setObject:kVANOriginalID forKey:kVANActiveKey];
        [ud removeObjectForKey:kVANPendingKey];
        [ud synchronize];
        CalenorDiagLog(@"VAN", @"legacy restore 成功：旧版搬移残留已还原 base=%@", base);
        NSLog(@"[CalenorVAN] legacy restore OK base=%@", base);
        return YES;
    }
    CalenorDiagLog(@"VAN", @"legacy restore 失败: %@", res[@"message"] ?: @"");
    return NO;
}

- (void)activateRedirectAtStartup {
    @synchronized(self) {
        // R162：启动时无条件做一次幂等恢复（有 journal 回滚；无 journal 只修复 base 缺失），不再以 journal 存在为前提。
        [self recoverInterruptedSwitch];
        // R163：启动时绝不自动做 legacy 还原——否则 active=导入包、base 已是该包时可能因 meta/manifest 不一致被静默换回默认，表现为“看似切换成功，重启却还是默认”。只保留诊断页“一键恢复默认”手动兜底。
        if (CLNDirExists([self originalDir]) && CLNDirNonEmpty([self originalDir])) {
            CalenorDiagLog(@"VAN", @"启动时检测到 original_base 残留，但不自动还原（active=%@）", [self activeID]);
        }
        BOOL redirectEnabled = CLNVanRedirectEnabled();
        int slots = redirectEnabled ? CalenorVANRedirectInstall() : 0;
        if (!redirectEnabled) CalenorVANRedirectSetOverlay(NULL);
        NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
        if ([ud stringForKey:kVANPendingKey].length) {
            [ud removeObjectForKey:kVANPendingKey];
            [ud synchronize];
        }
        [self syncRedirectOverlay];
        CalenorDiagLog(@"VAN", @"activateRedirectAtStartup: 稳定模式=%@ 槽=%d active=%@ overlay=%@",
                       redirectEnabled ? @"关(默认)" : @"开", slots, [self activeID], [self overlaySummary]);
        NSLog(@"[CalenorVAN] redirect enabled=%d installed slots=%d active=%@ overlay=%@",
              redirectEnabled ? 1 : 0, slots, [self activeID], [self overlaySummary]);
    }
}

#pragma mark - 导入 / 删除 / 恢复默认

- (NSDictionary<NSString *, id> *)restoreOriginal {
    [self selectPendingPackID:kVANOriginalID];
    return @{ @"ok": @YES, @"message": @"已选择默认客户端" };
}

- (NSDictionary<NSString *, id> *)importArchiveAtURL:(NSURL *)url {
    @synchronized(self) {
        if (!url) return @{ @"ok": @NO, @"message": @"没有选择文件" };
        NSString *name = url.lastPathComponent ?: @"";
        // R160：不再用扩展名一刀切（用户导入的客户端包可能叫 .zip/.JJS/.VAN/其他）；是 zip 就解，不是 zip 会明确报错。
        BOOL scoped = [url startAccessingSecurityScopedResource];
        NSString *tmpZip = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"calenor_import_%@.jjs", NSUUID.UUID.UUIDString]];
        NSError *err = nil;
        BOOL copied = [[NSFileManager defaultManager] copyItemAtPath:url.path toPath:tmpZip error:&err];
        if (scoped) [url stopAccessingSecurityScopedResource];
        if (!copied) return @{ @"ok": @NO, @"message": [NSString stringWithFormat:@"读取失败：%@", err.localizedDescription ?: @"无法复制"] };
        NSString *tmpDir = [[CalenorResourceInjector shared] extractVANArchiveAtPath:tmpZip error:&err];
        [[NSFileManager defaultManager] removeItemAtPath:tmpZip error:nil];
        if (!tmpDir.length) return @{ @"ok": @NO, @"message": [NSString stringWithFormat:@"导入失败：%@（客户端包后缀 .jjs，小写）", err.localizedDescription ?: @"不是有效的压缩包"] };
        NSString *root = [[CalenorResourceInjector shared] findVANPackRootInDirectory:tmpDir];
        if (!root.length || ![[CalenorResourceInjector shared] looksLikeVANPackRoot:root]) {
            [[NSFileManager defaultManager] removeItemAtPath:tmpDir error:nil];
            return @{ @"ok": @NO, @"message": @"导入失败：压缩包里没有找到客户端资源包（缺少 manifest.json / pack_manifest.json）" };
        }
        NSString *packID = [NSUUID.UUID.UUIDString lowercaseString];
        NSString *dest = [[self packsDir] stringByAppendingPathComponent:packID];
        if (![[NSFileManager defaultManager] moveItemAtPath:root toPath:dest error:&err]) {
            [[NSFileManager defaultManager] removeItemAtPath:tmpDir error:nil];
            return @{ @"ok": @NO, @"message": [NSString stringWithFormat:@"保存失败：%@", err.localizedDescription ?: @"空间不足？"] };
        }
        [[NSFileManager defaultManager] removeItemAtPath:tmpDir error:nil];
        NSString *displayName = [name stringByDeletingPathExtension];
        NSString *mn = CLNManifestName(dest);
        if (mn.length) displayName = mn;
        NSString *version = @"";
        for (NSString *mf in @[@"manifest.json", @"pack_manifest.json"]) {
            NSDictionary *md = CLNReadJSONDict([dest stringByAppendingPathComponent:mf]);
            NSDictionary *header = [md[@"header"] isKindOfClass:NSDictionary.class] ? md[@"header"] : nil;
            NSString *v = [header[@"version"] isKindOfClass:NSString.class] ? header[@"version"] : nil;
            if (v.length) version = v;
            if (md) break;
        }
        NSDictionary *meta = @{ @"name": displayName.length ? displayName : packID, @"version": version ?: @"",
                                @"source": name ?: @"", @"created": @([[NSDate date] timeIntervalSince1970]) };
        [self writeMeta:meta forPackID:packID];
        CalenorDiagLog(@"VAN", @"import ok id=%@ name=%@", packID, meta[@"name"]);
        NSLog(@"[CalenorVAN] import ok id=%@ name=%@", packID, meta[@"name"]);
        return @{ @"ok": @YES, @"message": [NSString stringWithFormat:@"已导入客户端：%@", meta[@"name"]], @"id": packID };
    }
}

- (NSDictionary<NSString *, id> *)deletePackID:(NSString *)packID {
    @synchronized(self) {
        if (!packID.length || [packID isEqualToString:kVANOriginalID]) return @{ @"ok": @NO, @"message": @"默认客户端不能删除" };
        if ([packID rangeOfString:@"/"].location != NSNotFound) return @{ @"ok": @NO, @"message": @"客户端标识无效" };
        if ([packID isEqualToString:[self activeID]]) return @{ @"ok": @NO, @"message": @"当前正在使用的客户端不能删除，请先切换到默认客户端" };
        if ([packID isEqualToString:[self pendingID]]) [self selectPendingPackID:nil];
        NSString *p = [[self packsDir] stringByAppendingPathComponent:packID];
        NSString *mp = [self metaPathForID:packID];
        NSFileManager *fm = NSFileManager.defaultManager;
        NSError *err = nil;
        BOOL had = CLNDirExists(p);
        if (had && ![fm removeItemAtPath:p error:&err]) {
            return @{ @"ok": @NO, @"message": [NSString stringWithFormat:@"删除失败：%@", err.localizedDescription ?: @"目录无法删除"] };
        }
        [fm removeItemAtPath:mp error:nil];
        CalenorDiagLog(@"VAN", @"delete ok id=%@", packID);
        return @{ @"ok": @YES, @"message": @"客户端已删除" };
    }
}

- (NSDictionary<NSString *, id> *)forceRestoreOriginal {
    @synchronized(self) {
        NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
        CalenorVANRedirectSetOverlay(NULL);
        NSString *active = [self activeID];
        NSString *base = [self basePackPath];
        // R162：重定向模式下 base 始终是默认包、没有 original_base；直接清 overlay/active 即可恢复默认，不做目录交换。
        if (CLNVanRedirectEnabled()) {
            [ud setObject:kVANOriginalID forKey:kVANActiveKey];
            [ud removeObjectForKey:kVANPendingKey];
            [ud synchronize];
            [self syncRedirectOverlay];
            if (CLNVanCleanCacheOnSwitch()) [[CalenorResourceInjector shared] cleanGameCache];
            CalenorDiagLog(@"VAN", @"forceRestoreOriginal(重定向模式) 成功：已清 overlay 并回到默认");
            return @{ @"ok": @YES, @"message": @"已恢复默认客户端" };
        }
        // R160：目录交换态 → 用同一个事务交换回默认客户端（base 回 packs/active，original_base 回 base）。
        if (![active isEqualToString:kVANOriginalID] && base.length && CLNDirExists(base)) {
            NSDictionary *res = [self clnSwitchPending:kVANOriginalID activeBefore:active base:base
                                                  orig:[self originalDir] packs:[self packsDir]
                                                 trash:[self trashDir] journal:[self journalPath]];
            if ([res[@"ok"] boolValue]) {
                [ud setObject:kVANOriginalID forKey:kVANActiveKey];
                [ud removeObjectForKey:kVANPendingKey];
                [ud synchronize];
                [self syncRedirectOverlay];
                if (CLNVanCleanCacheOnSwitch()) [[CalenorResourceInjector shared] cleanGameCache];
                CalenorDiagLog(@"VAN", @"forceRestoreOriginal(目录交换) 成功 base=%@", base);
                return @{ @"ok": @YES, @"message": @"已恢复默认客户端" };
            }
            CalenorDiagLog(@"VAN", @"forceRestoreOriginal 目录交换失败: %@", res[@"message"] ?: @"");
        }
        BOOL legacy = [self legacyRestoreIfNeeded];
        if (![active isEqualToString:kVANOriginalID] && !legacy) {
            CalenorDiagLog(@"VAN", @"forceRestoreOriginal 失败：original_base 缺失且无法还原 active=%@", active);
            return @{ @"ok": @NO, @"message": @"恢复失败：未找到默认客户端备份（original_base）", @"active": active };
        }
        [ud setObject:kVANOriginalID forKey:kVANActiveKey];
        [ud removeObjectForKey:kVANPendingKey];
        [ud synchronize];
        [self syncRedirectOverlay];
        if (CLNVanCleanCacheOnSwitch()) [[CalenorResourceInjector shared] cleanGameCache];
        CalenorDiagLog(@"VAN", @"forceRestoreOriginal: 已切回默认客户端（重定向已关）legacy还原=%d", legacy ? 1 : 0);
        return @{ @"ok": @YES, @"message": @"已恢复默认客户端" };
    }
}

#pragma mark - 自检

- (NSDictionary<NSString *, id> *)runSwitchSelfTest {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray<NSString *> *log = [NSMutableArray array];
    __block BOOL allOK = YES;
    void (^record)(BOOL, NSString *) = ^(BOOL cond, NSString *label) {
        if (!cond) allOK = NO;
        [log addObject:[NSString stringWithFormat:@"%@:%@", label, cond ? @"OK" : @"FAIL"]];
    };
    NSString *fakeRoot = @"/fake/container/minecraftpe.app";
    NSString *ov = [NSTemporaryDirectory() stringByAppendingPathComponent:@"calenor_van_selftest_overlay"];
    [fm removeItemAtPath:ov error:nil];
    [fm createDirectoryAtPath:[ov stringByAppendingPathComponent:@"textures/ui"] withIntermediateDirectories:YES attributes:nil error:nil];
    [@"client" writeToFile:[ov stringByAppendingPathComponent:@"textures/ui/icon.png"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
    NSString *abs = [NSString stringWithFormat:@"%@/data/resource_packs/vanilla_netease/textures/ui/icon.png", fakeRoot];
    NSString *rel = @"data/resource_packs/vanilla_netease/textures/ui/icon.png";
    NSString *dir = [NSString stringWithFormat:@"%@/data/resource_packs/vanilla_netease", fakeRoot];
    NSString *sandbox = @"/var/mobile/Containers/Data/Application/TEST/Library/games/com.netease/resource_packs/vanilla_netease/textures/ui/icon.png";
    NSString *expect = [ov stringByAppendingPathComponent:@"textures/ui/icon.png"];
    NSString *mAbs = CalenorVANRedirectMapPath(abs, ov);
    NSString *mRel = CalenorVANRedirectMapPath(rel, ov);
    NSString *mDir = CalenorVANRedirectMapPath(dir, ov);
    NSString *mSandbox = CalenorVANRedirectMapPath(sandbox, ov);
    record([mAbs isEqualToString:expect], @"App包路径映射");
    record([mRel isEqualToString:expect], @"相对路径映射");
    record([mDir isEqualToString:ov], @"目录映射");
    record([mSandbox isEqualToString:expect], @"沙盒路径映射");
    record(CalenorVANRedirectMapPath(@"/tmp/other/foo.txt", ov) == nil, @"非目标路径不拦截");
    record(CalenorVANRedirectMapPath(@"/x/data/resource_packs/vanilla_netease_extra/a", ov) == nil, @"前缀误判拒绝");
    record(CalenorVANRedirectMapPath(@"data/resource_packs/vanilla_netease/../secret", ov) == nil, @"越界..拒绝");
    record(CalenorVANRedirectMapPath(abs, @"") == nil, @"overlay空不生效");
    // R154：用显式 overlay 测包装 fopen，不再临时改全局 overlay（避免干扰游戏实时读资源）
    void *fv = CalenorVANRedirectTestFopenWithOverlay(rel.UTF8String, "rb", ov.fileSystemRepresentation);
    char buf[32] = {0};
    BOOL readOK = NO;
    if (fv) {
        FILE *f = (FILE *)fv;
        size_t n = fread(buf, 1, sizeof(buf) - 1, f);
        fclose(f);
        readOK = (n == 6 && strncmp(buf, "client", 6) == 0);
    }
    record(readOK, @"fopen重定向读客户端");
    int slots = CalenorVANRedirectSlotCount();
    if (CLNVanRedirectEnabled()) {
        record(slots > 0, [NSString stringWithFormat:@"GOT槽已安装(%d)", slots]);
    } else {
        record(YES, @"稳定模式：重定向默认关闭");
    }
    record(CalenorVANRedirectReport().length > 0, @"重定向报告可读");
    [fm removeItemAtPath:ov error:nil];
    NSDictionary *result = @{ @"ok": @(allOK), @"detail": [log componentsJoinedByString:@"; "], @"time": @([[NSDate date] timeIntervalSince1970]) };
    [[NSUserDefaults standardUserDefaults] setObject:result forKey:kVANSelfTestKey];
    [[NSUserDefaults standardUserDefaults] synchronize];
    CalenorDiagLog(@"VAN", @"selftest %@: %@", allOK ? @"PASS" : @"FAIL", result[@"detail"]);
    NSLog(@"[CalenorVAN] selftest %@: %@", allOK ? @"PASS" : @"FAIL", result[@"detail"]);
    return result;
}

@end

#pragma mark - 旧独立页（保留给外部调用，启动页已合并到启动视频设置页）

@interface CalenorClientVANViewController () {
    UIScrollView *_scroll;
    UIStackView *_stack;
    UILabel *_status;
}
@end
@implementation CalenorClientVANViewController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithWhite:0 alpha:0.30];
    UIView *panel = [[UIView alloc] initWithFrame:CGRectInset(self.view.bounds, 24, 36)];
    panel.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    panel.backgroundColor = CalenorTheme.cardFillColor;
    panel.layer.cornerRadius = 26;
    panel.layer.masksToBounds = YES;
    [CalenorTheme applySettingsBlockStyle:panel];
    [self.view addSubview:panel];
    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(22, 20, 200, 28)];
    title.text = @"客户端资源";
    title.font = [UIFont systemFontOfSize:20 weight:UIFontWeightBold];
    title.textColor = CalenorTheme.labelColor;
    [panel addSubview:title];
    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    close.frame = CGRectMake(panel.bounds.size.width - 74, 16, 56, 36);
    close.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
    [close setTitle:@"完成" forState:UIControlStateNormal];
    close.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    [close addTarget:self action:@selector(closeTapped) forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:close];
    UIButton *imp = [UIButton buttonWithType:UIButtonTypeSystem];
    imp.frame = CGRectMake(22, 58, 110, 34);
    [imp setTitle:@"导入 .JJS" forState:UIControlStateNormal];
    imp.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    imp.backgroundColor = [[CalenorTheme shared] accentSoftColor];
    imp.layer.cornerRadius = 10;
    [imp addTarget:self action:@selector(importTapped) forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:imp];
    _status = [[UILabel alloc] initWithFrame:CGRectMake(140, 62, panel.bounds.size.width - 162, 24)];
    _status.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    _status.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightMedium];
    _status.textColor = CalenorTheme.secondaryLabelColor;
    [panel addSubview:_status];
    _scroll = [[UIScrollView alloc] initWithFrame:CGRectMake(0, 104, panel.bounds.size.width, panel.bounds.size.height - 104)];
    _scroll.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [panel addSubview:_scroll];
    _stack = [[UIStackView alloc] initWithFrame:CGRectMake(14, 0, _scroll.bounds.size.width - 28, 10)];
    _stack.axis = UILayoutConstraintAxisVertical;
    _stack.spacing = 10;
    _stack.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [_scroll addSubview:_stack];
    [self reload];
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    UIView *panel = self.view.subviews.firstObject;
    _scroll.frame = CGRectMake(0, 104, panel.bounds.size.width, panel.bounds.size.height - 104);
    _stack.frame = CGRectMake(14, 0, _scroll.bounds.size.width - 28, MAX(1, _stack.bounds.size.height));
}
- (void)closeTapped { [self dismissViewControllerAnimated:YES completion:nil]; }
- (void)reload {
    for (UIView *v in _stack.arrangedSubviews.copy) { [_stack removeArrangedSubview:v]; [v removeFromSuperview]; }
    CalenorClientVANManager *m = [CalenorClientVANManager shared];
    NSString *active = m.activeID, *pending = m.pendingID;
    NSArray *rows = [m clientRows];
    _status.text = pending.length ? @"正在切换…" : @"";
    _status.text = [_status.text stringByAppendingString:[NSString stringWithFormat:@"当前：%@", [m displayNameForPackID:active] ?: @"默认客户端"]];
    for (NSDictionary *r in rows) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
        b.frame = CGRectMake(0, 0, 1, 54);
        b.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
        b.contentEdgeInsets = UIEdgeInsetsMake(0, 14, 0, 14);
        NSString *rid = r[@"id"];
        NSString *tag = [rid isEqualToString:pending] ? @"  切换中" : ([rid isEqualToString:active] ? @"  当前" : @"");
        [b setTitle:[NSString stringWithFormat:@"%@%@", r[@"name"], tag] forState:UIControlStateNormal];
        [b setTitleColor:CalenorTheme.labelColor forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
        b.backgroundColor = CalenorTheme.cardFillColor;
        b.layer.cornerRadius = 12;
        b.layer.borderWidth = 0.5;
        b.layer.borderColor = CalenorTheme.hairlineColor.CGColor;
        objc_setAssociatedObject(b, "vanid", rid, OBJC_ASSOCIATION_COPY_NONATOMIC);
        [b addTarget:self action:@selector(rowTapped:) forControlEvents:UIControlEventTouchUpInside];
        [_stack addArrangedSubview:b];
    }
    _stack.frame = CGRectMake(14, 0, _scroll.bounds.size.width - 28, MAX(1, rows.count * 64));
    _scroll.contentSize = CGSizeMake(_scroll.bounds.size.width, MAX(_scroll.bounds.size.height, rows.count * 64 + 16));
}
- (void)rowTapped:(UIButton *)b {
    NSString *rid = objc_getAssociatedObject(b, "vanid");
    if (!rid.length) return;
    CalenorClientVANManager *m = [CalenorClientVANManager shared];
    [m selectPendingPackID:[rid isEqualToString:m.activeID] ? nil : rid];
    [CalenorUISfx play:CalenorSfxClick];
    [self reload];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary *res = [m applyPendingIfNeeded];
        dispatch_async(dispatch_get_main_queue(), ^{
            BOOL ok = [res[@"ok"] boolValue];
            NSString *msg = [res[@"message"] isKindOfClass:NSString.class] ? res[@"message"] : @"";
            [CalenorUISfx play:ok ? CalenorSfxSuccess : CalenorSfxOff];
            if (msg.length) [CalenorToastView showToast:msg isError:!ok];
            [self reload];
        });
    });
}
- (void)importTapped {
    UIDocumentPickerViewController *p = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeData] asCopy:YES];
    p.delegate = self;
    [self presentViewController:p animated:YES completion:nil];
}
- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    (void)controller;
    NSURL *u = urls.firstObject;
    if (!u) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary *res = [[CalenorClientVANManager shared] importArchiveAtURL:u];
        dispatch_async(dispatch_get_main_queue(), ^{
            NSString *msg = [res[@"message"] isKindOfClass:NSString.class] ? res[@"message"] : @"";
            if (msg.length) [CalenorToastView showToast:msg isError:![res[@"ok"] boolValue]];
            [CalenorUISfx play:[res[@"ok"] boolValue] ? CalenorSfxSuccess : CalenorSfxOff];
            [self reload];
        });
    });
}
- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller { (void)controller; }
@end
