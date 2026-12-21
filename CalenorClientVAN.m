#import "CalenorClientVAN.h"
#import "CalenorResourceInjector.h"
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
static NSString * const kVANOriginalID = @"__original__";

static BOOL CLNDirExists(NSString *p) {
    BOOL isDir = NO;
    return p.length && [[NSFileManager defaultManager] fileExistsAtPath:p isDirectory:&isDir] && isDir;
}

@implementation CalenorClientVANManager

+ (instancetype)shared {
    static CalenorClientVANManager *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [CalenorClientVANManager new]; });
    return inst;
}
- (NSString *)rootDir {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?: NSTemporaryDirectory();
    NSString *d = [docs stringByAppendingPathComponent:@"CalenorVANs"];
    [[NSFileManager defaultManager] createDirectoryAtPath:d withIntermediateDirectories:YES attributes:nil error:nil];
    return d;
}
- (NSString *)packsDir {
    NSString *d = [[self rootDir] stringByAppendingPathComponent:@"packs"];
    [[NSFileManager defaultManager] createDirectoryAtPath:d withIntermediateDirectories:YES attributes:nil error:nil];
    return d;
}
- (NSString *)originalDir { return [[self rootDir] stringByAppendingPathComponent:@"original_base"]; }
- (NSString *)activeID { return [[NSUserDefaults standardUserDefaults] stringForKey:kVANActiveKey] ?: @""; }
- (NSString *)pendingID { return [[NSUserDefaults standardUserDefaults] stringForKey:kVANPendingKey] ?: @""; }
- (nullable NSString *)basePackPath {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSString *saved = [ud stringForKey:kVANBasePathKey];
    if (saved.length && CLNDirExists(saved)) return saved;
    NSArray<NSString *> *cands = [[CalenorResourceInjector shared] resourcePackCandidates];
    NSString *det = nil;
    // R141：优先明确含 vanilla_netease 的基础包，避免误换 FirstPatch/其它候选。
    for (NSString *c in cands) {
        NSString *ln = c.lastPathComponent.lowercaseString;
        if ([ln containsString:@"vanilla_netease"] || [ln isEqualToString:@"vanilla_netease"]) { det = c; break; }
    }
    if (!det.length) for (NSString *c in cands) {
        if ([c.lastPathComponent.lowercaseString containsString:@"vanilla"]) { det = c; break; }
    }
    if (!det.length) det = [[CalenorResourceInjector shared] detectedResourcePackDir];
    if (det.length) { [ud setObject:det forKey:kVANBasePathKey]; [ud synchronize]; return det; }
    return saved.length ? saved : nil;
}
- (NSArray<NSDictionary<NSString *, id> *> *)packs {
    NSString *dir = [self packsDir];
    NSArray<NSString *> *names = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:nil] ?: @[];
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *n in names) {
        if ([n hasPrefix:@"."]) continue;
        NSString *p = [dir stringByAppendingPathComponent:n];
        if (!CLNDirExists(p)) continue;
        NSData *d = [NSData dataWithContentsOfFile:[p stringByAppendingPathComponent:@"meta.json"]];
        id obj = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
        NSMutableDictionary *m = [obj isKindOfClass:NSDictionary.class] ? [obj mutableCopy] : [NSMutableDictionary dictionary];
        m[@"id"] = n;
        if (!m[@"name"]) m[@"name"] = n;
        [out addObject:m];
    }
    [out sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [(NSString *)a[@"name"] localizedStandardCompare:(NSString *)b[@"name"]];
    }];
    return out;
}
- (void)selectPendingPackID:(nullable NSString *)packID {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    if (packID.length) [ud setObject:packID forKey:kVANPendingKey]; else [ud removeObjectForKey:kVANPendingKey];
    [ud synchronize];
}
- (NSDictionary<NSString *, id> *)restoreOriginal {
    [self selectPendingPackID:kVANOriginalID];
    return @{@"ok": @YES, @"message": @"已选择原版基础包，完全退出游戏重开后生效"};
}
- (NSDictionary<NSString *, id> *)deletePackID:(NSString *)packID {
    if (!packID.length || [packID isEqualToString:kVANOriginalID]) return @{@"ok": @NO, @"message": @"不能删除原版记录"};
    if ([packID isEqualToString:[self activeID]]) return @{@"ok": @NO, @"message": @"当前正在使用的客户端不能删除，请先切换"};
    if ([packID isEqualToString:[self pendingID]]) [self selectPendingPackID:nil];
    NSString *p = [[self packsDir] stringByAppendingPathComponent:packID];
    NSError *err = nil;
    if (!CLNDirExists(p) || ![[NSFileManager defaultManager] removeItemAtPath:p error:&err])
        return @{@"ok": @NO, @"message": [NSString stringWithFormat:@"删除失败：%@", err.localizedDescription ?: @"目录不存在"]};
    return @{@"ok": @YES, @"message": @"客户端已删除"};
}
- (NSDictionary<NSString *, id> *)importArchiveAtURL:(NSURL *)url {
    @synchronized(self) {
    if (!url) return @{@"ok": @NO, @"message": @"没有选择文件"};
    NSString *name = url.lastPathComponent ?: @"";
    if (![[name.pathExtension lowercaseString] isEqualToString:@"van"])
        return @{@"ok": @NO, @"message": @"只支持 .van 客户端包"};
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSString *tmpZip = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"calenor_import_%@.van", NSUUID.UUID.UUIDString]];
    NSError *err = nil;
    BOOL copied = [[NSFileManager defaultManager] copyItemAtPath:url.path toPath:tmpZip error:&err];
    if (scoped) [url stopAccessingSecurityScopedResource];
    if (!copied) return @{@"ok": @NO, @"message": [NSString stringWithFormat:@"读取失败：%@", err.localizedDescription ?: @"无法复制"]};
    NSString *tmpDir = [[CalenorResourceInjector shared] extractVANArchiveAtPath:tmpZip error:&err];
    [[NSFileManager defaultManager] removeItemAtPath:tmpZip error:nil];
    if (!tmpDir.length) return @{@"ok": @NO, @"message": [NSString stringWithFormat:@"解包失败：%@", err.localizedDescription ?: @"不是有效 .van"]};
    NSString *root = [[CalenorResourceInjector shared] findVANPackRootInDirectory:tmpDir];
    if (!root.length || ![[CalenorResourceInjector shared] looksLikeVANPackRoot:root]) {
        [[NSFileManager defaultManager] removeItemAtPath:tmpDir error:nil];
        return @{@"ok": @NO, @"message": @"不是有效客户端 VAN：缺少 manifest.json / pack_manifest.json"};
    }
    NSString *packID = [NSUUID.UUID.UUIDString lowercaseString];
    NSString *dest = [[self packsDir] stringByAppendingPathComponent:packID];
    if (![[NSFileManager defaultManager] moveItemAtPath:root toPath:dest error:&err]) {
        [[NSFileManager defaultManager] removeItemAtPath:tmpDir error:nil];
        return @{@"ok": @NO, @"message": [NSString stringWithFormat:@"保存失败：%@", err.localizedDescription ?: @"空间不足？"]};
    }
    [[NSFileManager defaultManager] removeItemAtPath:tmpDir error:nil];
    NSString *displayName = [name stringByDeletingPathExtension];
    NSDictionary *manifest = nil;
    for (NSString *mf in @[@"manifest.json", @"pack_manifest.json"]) {
        NSData *md = [NSData dataWithContentsOfFile:[dest stringByAppendingPathComponent:mf]];
        id obj = md ? [NSJSONSerialization JSONObjectWithData:md options:0 error:nil] : nil;
        if ([obj isKindOfClass:NSDictionary.class]) {
            manifest = obj; break;
        }
    }
    NSDictionary *header = [manifest[@"header"] isKindOfClass:NSDictionary.class] ? manifest[@"header"] : nil;
    NSString *mn = [header[@"name"] isKindOfClass:NSString.class] ? header[@"name"] : nil;
    if (mn.length) displayName = mn;
    NSDictionary *meta = @{@"name": displayName ?: packID, @"version": [header[@"version"] isKindOfClass:NSString.class] ? header[@"version"] : @"",
                           @"size": @(0), @"created": @([[NSDate date] timeIntervalSince1970])};
    NSData *mdata = [NSJSONSerialization dataWithJSONObject:meta options:NSJSONWritingPrettyPrinted error:nil];
    if (mdata) [mdata writeToFile:[dest stringByAppendingPathComponent:@"meta.json"] options:NSDataWritingAtomic error:nil];
    return @{@"ok": @YES, @"message": [NSString stringWithFormat:@"已导入客户端：%@", displayName ?: packID], @"id": packID};
    }
}
- (NSDictionary<NSString *, id> *)applyPendingIfNeeded {
    @synchronized(self) {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSString *pending = [self pendingID];
    if (!pending.length) return @{@"ok": @YES, @"message": @"无待切换"};
    if ([pending isEqualToString:[self activeID]]) {
        [self selectPendingPackID:nil];
        return @{@"ok": @YES, @"message": @"已是当前客户端"};
    }
    NSString *base = [self basePackPath];
    if (!base.length) return @{@"ok": @NO, @"message": @"未找到基础资源包目录"};
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *orig = [self originalDir];
    NSString *packs = [self packsDir];
    NSString *src = [pending isEqualToString:kVANOriginalID] ? orig : [packs stringByAppendingPathComponent:pending];
    if (!CLNDirExists(src)) {
        [self selectPendingPackID:nil];
        return @{@"ok": @NO, @"message": @"目标客户端文件不存在，保持当前资源"};
    }
    // 首次切换先保护原版基础包；之后当前基础包归位到它对应的 packs/<activeID>。
    if (!CLNDirExists(orig)) {
        if (!CLNDirExists(base) || ![fm moveItemAtPath:base toPath:orig error:nil])
            return @{@"ok": @NO, @"message": @"备份原版基础包失败"};
    } else if (CLNDirExists(base)) {
        NSString *active = [self activeID];
        if (active.length && ![active isEqualToString:kVANOriginalID]) {
            NSString *dest = [packs stringByAppendingPathComponent:active];
            if (![fm fileExistsAtPath:dest]) [fm moveItemAtPath:base toPath:dest error:nil];
            else [fm moveItemAtPath:base toPath:[packs stringByAppendingPathComponent:[NSString stringWithFormat:@"old_%@", NSUUID.UUID.UUIDString]] error:nil];
        } else {
            [fm moveItemAtPath:base toPath:[packs stringByAppendingPathComponent:[NSString stringWithFormat:@"old_%@", NSUUID.UUID.UUIDString]] error:nil];
        }
    }
    NSError *err = nil;
    if (![fm moveItemAtPath:src toPath:base error:&err]) {
        // 尽力恢复原版，避免基础包空缺
        if (!CLNDirExists(base) && CLNDirExists(orig)) [fm moveItemAtPath:orig toPath:base error:nil];
        return @{@"ok": @NO, @"message": [NSString stringWithFormat:@"切换失败：%@", err.localizedDescription ?: @"写入失败"]};
    }
    [ud setObject:pending forKey:kVANActiveKey];
    [self selectPendingPackID:nil];
    NSDictionary *cacheRes = [[CalenorResourceInjector shared] cleanGameCache];
    NSLog(@"[CalenorVAN] switched to %@, cache=%d", pending, [cacheRes[@"ok"] boolValue]);
    return @{@"ok": @YES, @"message": @"客户端资源已切换"};
    }
}
@end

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
    [imp setTitle:@"导入 .van" forState:UIControlStateNormal];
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
    NSArray *packs = [m packs];
    _status.text = pending.length ? (([pending isEqualToString:kVANOriginalID] ? @"正在切换：原版基础包" : @"正在切换客户端…")) : (active.length ? (([active isEqualToString:kVANOriginalID] ? @"当前：原版基础包" : @"当前：已切换")) : @"当前：原版基础包");
    NSMutableArray *rows = [NSMutableArray array];
    [rows addObject:@{@"id": kVANOriginalID, @"name": @"原版基础包"}];
    [rows addObjectsFromArray:packs];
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
    if ([rid isEqualToString:m.activeID]) {
        [m selectPendingPackID:nil];
        [CalenorUISfx play:CalenorSfxClick];
        [self reload];
        return;
    }
    [m selectPendingPackID:rid];
    [CalenorUISfx play:CalenorSfxClick];
    [self reload];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary *res = [m applyPendingIfNeeded];
        dispatch_async(dispatch_get_main_queue(), ^{
            BOOL ok = [res[@"ok"] boolValue];
            NSString *msg = [res[@"message"] isKindOfClass:NSString.class] ? res[@"message"] : @"";
            [CalenorUISfx play:ok ? CalenorSfxSuccess : CalenorSfxOff];
            if (msg.length) [CalenorToastView showToast:ok ? @"客户端已切换，可直接启动游戏" : msg isError:!ok];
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
- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {}
@end
