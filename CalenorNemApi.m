// CalenorNemApi.m — 实现见头文件注释
#import "CalenorNemApi.h"
#import "CalenorNemCrypto.h"
#import "CalenorMusicAuth.h"
#import "CalenorConfig.h" // v1.9.0：音质档位（music_quality，仅 standard/exhigh）
#import "CalenorPlayerEngine.h"
#import "CalenorPlaybackStore.h"

NSString *const CalenorNemApiErrorDomain = @"com.yxtools.nemapi";

static NSString *const kBase = @"https://music.163.com";
static NSString *const kUA = @"Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148 NeteaseMusic/9.0.0";

@interface CalenorNemApi ()
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, strong) NSMutableSet<NSString *> *inflight; // 同接口去抖（in-flight 去重）
@property (nonatomic, strong) dispatch_queue_t workQueue;
// R32：漫游上下文解析（pid 优先「喜欢的音乐」；seed 取每日推荐首曲，兜底歌单首曲），privateRoam 与 RoamQueue 共用。
- (void)resolveRoamContext:(void (^)(long long pid, long long seed, NSArray *dailySongs, NSError *error))completion;
@end

// 闪退加固（R10 审计头号假设路径）：服务端数组可能混入 NSNull/非字典元素，
// 消费端直接 pl[@"key"] 会触发 unrecognized selector 崩溃。只保留字典元素；合法数据行为不变。
static NSArray *CalenorNemDictArray(id v) {
    if (![v isKindOfClass:[NSArray class]]) return @[];
    NSMutableArray *out = [NSMutableArray arrayWithCapacity:[v count]];
    for (id e in (NSArray *)v) if ([e isKindOfClass:[NSDictionary class]]) [out addObject:e];
    return out;
}

@implementation CalenorNemApi

static BOOL sCryptoOK = NO;
static BOOL sCryptoTested = NO;

+ (instancetype)shared {
    static CalenorNemApi *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [[CalenorNemApi alloc] init];
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration defaultSessionConfiguration];
        cfg.timeoutIntervalForRequest = 10.0;   // 性能红线：短超时，不挂死 UI
        cfg.timeoutIntervalForResource = 20.0;
        s.session = [NSURLSession sessionWithConfiguration:cfg];
        s.inflight = [NSMutableSet set];
        s.workQueue = dispatch_queue_create("com.yxtools.nemapi", DISPATCH_QUEUE_SERIAL);
    });
    return s;
}

+ (BOOL)cryptoSelfTestPassed {
    if (!sCryptoTested) { sCryptoOK = [CalenorNemCrypto selfTest]; sCryptoTested = YES; }
    return sCryptoOK;
}

static NSError *CalenorXErr(CalenorNemApiError code, NSString *msg) {
    return [NSError errorWithDomain:CalenorNemApiErrorDomain code:code
                           userInfo:@{NSLocalizedDescriptionKey: msg ?: @"未知错误"}];
}

#pragma mark - 失败取证（NemApi 专用轻量账本 + 落盘）

// 只记「异常路径」：HTTP 非 2xx / 业务 code 非 200·201·301·302 / JSON 结构异常 / 在飞去重丢弃 / 漫游步骤失败。
// 每条含：时刻 · path · http 状态 · 业务 code · 响应体前 200 字（已脱敏：凭证字段打码 + 控制字符归一）。
// 用途：真机「面板性能页 → 全量体检」直接读，不必连 Mac 抓包。热路径零开销（仅失败时分配）。
#define kCalenorNemFailRingCap 16
static NSMutableArray<NSString *> *sNemFailRing = nil;
static dispatch_queue_t sNemFailQueue = nil;
static NSString *sNemFailPath = nil;

static void CalenorNemFailInit(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sNemFailRing = [NSMutableArray arrayWithCapacity:kCalenorNemFailRingCap];
        sNemFailQueue = dispatch_queue_create("com.yxtools.nemapi.faillog", DISPATCH_QUEUE_SERIAL);
        NSString *dir = @"/var/mobile/Documents/CalenorLogs";
        [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL];
        sNemFailPath = [dir stringByAppendingPathComponent:@"calenor_nemapi_fail.log"];
    });
}

// 脱敏 + 截断：凭证类字段值打码，控制字符归一，最长 200 字。
static NSString *CalenorNemSanitize(NSString *raw) {
    if (![raw isKindOfClass:[NSString class]] || raw.length == 0) return @"";
    NSMutableString *s = [raw mutableCopy];
    for (NSString *k in @[@"MUSIC_U=", @"__csrf=", @"encSecKey=", @"MUSIC_A=", @"NMTID="]) {
        NSUInteger searchFrom = 0;
        while (searchFrom < s.length) {
            NSRange r = [s rangeOfString:k options:0 range:NSMakeRange(searchFrom, s.length - searchFrom)];
            if (r.location == NSNotFound) break;
            NSUInteger e = r.location + r.length, stop = e;
            while (stop < s.length) {
                unichar c = [s characterAtIndex:stop];
                if (c == '&' || c == '"' || c == ';' || c == ' ' || c == '\n') break;
                stop++;
            }
            NSString *repl = [k stringByAppendingString:@"***"];
            [s replaceCharactersInRange:NSMakeRange(r.location, stop - r.location) withString:repl];
            searchFrom = r.location + repl.length;
        }
    }
    NSUInteger n = MIN(s.length, (NSUInteger)200);
    NSMutableString *out = [NSMutableString stringWithCapacity:n + 1];
    for (NSUInteger i = 0; i < n; i++) {
        unichar c = [s characterAtIndex:i];
        if (c == '\n' || c == '\r' || c == '\t') [out appendString:@" "];
        else if (c < 0x20) [out appendString:@"·"];
        else [out appendFormat:@"%C", c];
    }
    if (s.length > n) [out appendString:@"…"];
    return out;
}

static void CalenorNemFailNote(NSString *path, NSInteger httpStatus, NSInteger bizCode, NSData *body) {
    CalenorNemFailInit();
    NSString *bodyStr = @"";
    if ([body isKindOfClass:[NSData class]] && body.length) {
        NSUInteger cut = MIN(body.length, (NSUInteger)400);
        NSData *head = [body subdataWithRange:NSMakeRange(0, cut)];
        bodyStr = [[NSString alloc] initWithData:head encoding:NSUTF8StringEncoding];
        if (!bodyStr) bodyStr = [[NSString alloc] initWithData:head encoding:NSISOLatin1StringEncoding]; // 非 UTF8 兜底
    }
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"HH:mm:ss";
    NSString *line = [NSString stringWithFormat:@"[%@] %@ · http=%ld code=%ld · %@",
                      [df stringFromDate:[NSDate date]], path ?: @"?", (long)httpStatus, (long)bizCode,
                      CalenorNemSanitize(bodyStr)];
    dispatch_async(sNemFailQueue, ^{
        [sNemFailRing insertObject:line atIndex:0];
        while (sNemFailRing.count > kCalenorNemFailRingCap) [sNemFailRing removeLastObject];
        // 落盘：追加；超 128KB 轮转为 .prev（只留一代，防无界增长）
        NSFileManager *fm = [NSFileManager defaultManager];
        NSDictionary *attr = [fm attributesOfItemAtPath:sNemFailPath error:NULL];
        if ([attr fileSize] > 128 * 1024) {
            NSString *prev = [sNemFailPath stringByAppendingString:@".prev"];
            [fm removeItemAtPath:prev error:NULL];
            [fm moveItemAtPath:sNemFailPath toPath:prev error:NULL];
        }
        NSString *out = [line stringByAppendingString:@"\n"];
        NSData *d = [out dataUsingEncoding:NSUTF8StringEncoding];
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:sNemFailPath];
        if (!fh) { [d writeToFile:sNemFailPath atomically:NO]; return; }
        @try { [fh seekToEndOfFile]; [fh writeData:d]; [fh closeFile]; } @catch (__unused NSException *e) {}
    });
}

// 漫游等链路的步骤痕迹（只在失败/异常时记，正常不写）
static void CalenorNemTraceStep(NSString *step, NSString *detail) {
    CalenorNemFailNote([@"STEP " stringByAppendingString:step ?: @""], 0, 0,
                       [detail dataUsingEncoding:NSUTF8StringEncoding]);
}

+ (NSString *)failureReportText {
    CalenorNemFailInit();
    __block NSArray<NSString *> *snap = nil;
    dispatch_sync(sNemFailQueue, ^{ snap = [sNemFailRing copy]; });
    if (snap.count == 0) return @"\n◆ NemApi 失败取证（无异常记录）\n";
    NSMutableString *s = [NSMutableString stringWithFormat:@"\n◆ NemApi 失败取证（最近 %lu 条 · 落盘 %@）\n",
                          (unsigned long)snap.count, sNemFailPath];
    for (NSString *l in snap) [s appendFormat:@"  %@\n", l];
    return s;
}

+ (void)clearFailureLog {
    CalenorNemFailInit();
    dispatch_async(sNemFailQueue, ^{
        [sNemFailRing removeAllObjects];
        NSFileManager *fm = [NSFileManager defaultManager];
        [fm removeItemAtPath:sNemFailPath error:NULL];
        [fm removeItemAtPath:[sNemFailPath stringByAppendingString:@".prev"] error:NULL];
    });
}

// R32P1：歌单五数对账日志（独立于失败账本，只在歌单详情/列表装配时写一行）。
static NSString *sPlaylistAuditPath = nil;
+ (void)playlistAuditNote:(NSString *)line {
    if (![line isKindOfClass:[NSString class]] || line.length == 0) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *dir = @"/var/mobile/Documents/CalenorLogs";
        [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL];
        sPlaylistAuditPath = [dir stringByAppendingPathComponent:@"calenor_playlist_audit.log"];
    });
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"HH:mm:ss";
    NSString *stamp = [df stringFromDate:[NSDate date]];
    NSString *out = [NSString stringWithFormat:@"[%@] %@\n", stamp, line];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:sPlaylistAuditPath];
        if (!fh) { [out writeToFile:sPlaylistAuditPath atomically:NO encoding:NSUTF8StringEncoding error:NULL]; return; }
        @try { [fh seekToEndOfFile]; [fh writeData:[out dataUsingEncoding:NSUTF8StringEncoding]]; [fh closeFile]; } @catch (__unused NSException *e) {}
    });
}

// R32B：漫游探测日志（独立账本，不与歌单五数审计混写）。
static NSString *sRoamProbePath = nil;
+ (void)roamProbeNote:(NSString *)line {
    if (![line isKindOfClass:[NSString class]] || line.length == 0) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *dir = @"/var/mobile/Documents/CalenorLogs";
        [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL];
        sRoamProbePath = [dir stringByAppendingPathComponent:@"calenor_roam_probe.log"];
    });
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"HH:mm:ss";
    NSString *stamp = [df stringFromDate:[NSDate date]];
    NSString *out = [NSString stringWithFormat:@"[%@] %@\n", stamp, line];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:sRoamProbePath];
        if (!fh) { [out writeToFile:sRoamProbePath atomically:NO encoding:NSUTF8StringEncoding error:NULL]; return; }
        @try { [fh seekToEndOfFile]; [fh writeData:[out dataUsingEncoding:NSUTF8StringEncoding]]; [fh closeFile]; } @catch (__unused NSException *e) {}
    });
}

#pragma mark - 通用 weapi POST（超时/退避重试一次/同接口去重/凭证注入）

- (void)postWeapi:(NSString *)path params:(NSDictionary *)params needLogin:(BOOL)needLogin
       completion:(CalenorNemApiCompletion)completion {
    [self postWeapi:path params:params needLogin:needLogin retried:NO completion:completion];
}

- (void)postWeapi:(NSString *)path params:(NSDictionary *)params needLogin:(BOOL)needLogin
          retried:(BOOL)retried completion:(CalenorNemApiCompletion)completion {
    if (![[self class] cryptoSelfTestPassed]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(nil, CalenorXErr(CalenorNemApiErrorCryptoUnavailable, @"签名模块自检未通过"));
        });
        return;
    }
    NSString *cookie = [[CalenorMusicAuth shared] sessionCookie] ?: @"";
    if (needLogin && cookie.length == 0) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(nil, CalenorXErr(CalenorNemApiErrorNotLoggedIn, @"请先登录网易云账号"));
        });
        return;
    }
    // v1.8.0：weapi 约定要求携带 csrf_token（可空串）；从 cookie 的 __csrf 提取，无则空。
    NSString *csrf = @"";
    if (cookie.length) {
        NSRange r = [cookie rangeOfString:@"__csrf="];
        if (r.location != NSNotFound) {
            NSUInteger s = r.location + r.length, e = s;
            while (e < cookie.length && [cookie characterAtIndex:e] != ';') e++;
            csrf = [cookie substringWithRange:NSMakeRange(s, e - s)];
        }
    }
    NSMutableDictionary *p = [NSMutableDictionary dictionaryWithDictionary:params];
    if (p[@"csrf_token"] == nil) p[@"csrf_token"] = csrf;
    NSString *dedupKey = [NSString stringWithFormat:@"%@|%@", path, [@(p.hash) stringValue]];
    __block BOOL dup = NO;
    dispatch_sync(self.workQueue, ^{
        if ([self.inflight containsObject:dedupKey]) dup = YES; // 已在飞：丢弃本次（去抖）
        else [self.inflight addObject:dedupKey];
    });
    if (dup) {
        // R27 J3：这里原来是 `if (dup) return;` —— 在飞去重丢弃重复请求时**永不回调 completion**。
        // 后果：调用方的互斥锁（CalenorDangoData.m 的 adding / liking）永久停在 YES，
        // 之后每一次收藏/点赞都在入口处被 `if (self.adding) { completion(NO); return; }` 挡住，
        // 表现就是「收藏歌单也收藏不了，说收藏失败」且不会自愈（必须重启插件）。
        // 修法：丢弃重复请求时必须回调一个明确的错误，让调用方能释放锁。
        CalenorNemFailNote(path, 0, -3, nil); // 取证：在飞去重丢弃
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(nil, CalenorXErr(CalenorNemApiErrorInFlight, @"同一请求正在处理中"));
        });
        return;
    }

    NSDictionary *enc = [CalenorNemCrypto weapiEncrypt:p];
    if (!enc) {
        [self clearInflight:dedupKey];
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(nil, CalenorXErr(CalenorNemApiErrorCryptoUnavailable, @"参数签名失败"));
        });
        return;
    }
    NSString *body = [NSString stringWithFormat:@"params=%@&encSecKey=%@",
                      [self urlEncode:enc[@"params"]], [self urlEncode:enc[@"encSecKey"]]];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:
        [NSURL URLWithString:[NSString stringWithFormat:@"%@/weapi%@", kBase, path]]];
    req.HTTPMethod = @"POST";
    req.HTTPBody = [body dataUsingEncoding:NSUTF8StringEncoding];
    [req setValue:@"application/x-www-form-urlencoded" forHTTPHeaderField:@"Content-Type"];
    [req setValue:kUA forHTTPHeaderField:@"User-Agent"];
    [req setValue:kBase forHTTPHeaderField:@"Referer"];
    if (cookie.length) [req setValue:cookie forHTTPHeaderField:@"Cookie"]; // 凭证只进请求头

    __weak typeof(self) wself = self;
    [[self.session dataTaskWithRequest:req
                     completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        __strong typeof(wself) self = wself;
        [self clearInflight:dedupKey];
        NSInteger http = [resp isKindOfClass:[NSHTTPURLResponse class]] ? [(NSHTTPURLResponse *)resp statusCode] : 0;
        if (err || !data) {
            if (!retried) { // 指数退避重试一次（0.5s），仍失败才报错
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                               dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                    [self postWeapi:path params:p needLogin:needLogin retried:YES completion:completion];
                });
                return;
            }
            CalenorNemFailNote(path, http, -2, nil); // 取证：网络层失败（已重试）
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(nil, CalenorXErr(CalenorNemApiErrorNetwork, @"网络异常，请稍后重试"));
            });
            return;
        }
        // B18：JSON 解析固定在后台串行队列；主线程只接收回包后的状态赋值/UI 刷新。
        CFAbsoluteTime parseT0 = CFAbsoluteTimeGetCurrent();
        dispatch_async(self.workQueue, ^{
            NSDictionary *j = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
            NSTimeInterval parseMs = (CFAbsoluteTimeGetCurrent() - parseT0) * 1000.0;
            NSLog(@"[CalenorB18] NemApi weapi JSON parse=%.2fms budget=16.7ms", parseMs);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (![j isKindOfClass:[NSDictionary class]]) {
                    CalenorNemFailNote(path, http, -1, data); // 取证：HTTP 有回包但 JSON 结构异常
                    completion(nil, CalenorXErr(CalenorNemApiErrorProtocol, @"协议需要更新：响应结构异常"));
                    return;
                }
                NSInteger code = [j[@"code"] respondsToSelector:@selector(integerValue)] ? [j[@"code"] integerValue] : -1;
                if (code == 200 || code == 201) {
                    completion(j, nil);
                } else if (code == 301 || code == 302) { // 未登录/登录过期
                    CalenorNemFailNote(path, http, code, data); // 取证：登录态失效
                    completion(nil, CalenorXErr(CalenorNemApiErrorNotLoggedIn, @"登录状态失效，请重新登录"));
                } else {
                    CalenorNemFailNote(path, http, code, data); // 取证：业务 code 异常（含 400/403/-460 等）
                    completion(nil, CalenorXErr(CalenorNemApiErrorProtocol,
                        [NSString stringWithFormat:@"接口返回异常（code %ld）", (long)code]));
                }
            });
        });
    }] resume];
}

- (void)clearInflight:(NSString *)key {
    if (!key) return;
    dispatch_sync(self.workQueue, ^{ [self.inflight removeObject:key]; });
}

- (NSString *)urlEncode:(NSString *)s {
    NSCharacterSet *allow = [NSCharacterSet characterSetWithCharactersInString:
        @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"];
    return [s stringByAddingPercentEncodingWithAllowedCharacters:allow] ?: @"";
}

// r13：GET 旧端点（无签名/无 cookie 也可用的 /api/*）。用途只有一个——
// 当 weapi(cloudsearch) 在部分灰度集群返回空结构时兜底，避免“搜不到歌手/歌单”被静默吞掉。
- (void)getApi:(NSString *)path params:(NSDictionary *)params completion:(CalenorNemApiCompletion)completion {
    NSMutableArray<NSString *> *pairs = [NSMutableArray array];
    [params enumerateKeysAndObjectsUsingBlock:^(id k, id v, __unused BOOL *stop) {
        [pairs addObject:[NSString stringWithFormat:@"%@=%@", k, [self urlEncode:[v description]]]];
    }];
    NSString *urlStr = [NSString stringWithFormat:@"%@/api%@%@%@", kBase, path,
                        pairs.count ? @"?" : @"", [pairs componentsJoinedByString:@"&"]];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlStr]];
    req.HTTPMethod = @"GET";
    req.timeoutInterval = 10.0;
    [req setValue:kUA forHTTPHeaderField:@"User-Agent"];
    [req setValue:kBase forHTTPHeaderField:@"Referer"];
    NSString *cookie = [[CalenorMusicAuth shared] sessionCookie];
    if (cookie.length) [req setValue:cookie forHTTPHeaderField:@"Cookie"];
    [[self.session dataTaskWithRequest:req completionHandler:^(NSData *data, __unused NSURLResponse *resp, NSError *err) {
        // B18：同 postWeapi，JSON 解析留在后台队列，回调仍按头文件契约统一回主线程。
        dispatch_async(self.workQueue, ^{
            CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
            NSDictionary *j = (data && !err) ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
            NSLog(@"[CalenorB18] NemApi getApi JSON parse=%.2fms budget=16.7ms",
                  (CFAbsoluteTimeGetCurrent() - t0) * 1000.0);
            dispatch_async(dispatch_get_main_queue(), ^{
                if ([j isKindOfClass:[NSDictionary class]]) { completion(j, nil); return; }
                completion(nil, CalenorXErr(CalenorNemApiErrorNetwork, @"网络异常，请稍后重试"));
            });
        });
    }] resume];
}

// r13：搜索统一入口（type：1=歌曲 / 100=歌手 / 1000=歌单）。
// 先走 cloudsearch；结果为空（不是报错）也降级旧 /search/get —— 旧实现在“返回空结构”时
// 直接回调 @[]，导致歌手/歌单永远搜不出来。
- (void)yx_searchType:(NSInteger)type keywords:(NSString *)keywords page:(NSInteger)page
                limit:(NSInteger)limit keyPath:(NSString *)keyPath
           completion:(CalenorNemApiCompletion)completion {
    if (keywords.length == 0) { completion(@[], nil); return; }
    NSDictionary *params = @{@"s": keywords, @"type": @(type), @"limit": @(limit),
                             @"offset": @(MAX(0, page) * limit), @"total": @YES};
    __weak typeof(self) wself = self;
    [self postWeapi:@"/cloudsearch/get/web" params:params needLogin:NO completion:^(id result, NSError *error) {
        __strong typeof(wself) self = wself;
        if (!self) return;
        NSArray *arr = nil;
        if (!error && [result isKindOfClass:[NSDictionary class]]) {
            id r = result[@"result"];
            if ([r isKindOfClass:[NSDictionary class]]) arr = r[keyPath];
        }
        if ([arr isKindOfClass:[NSArray class]] && arr.count > 0) { completion(arr, nil); return; }
        [self getApi:@"/search/get" params:params completion:^(id r2, NSError *e2) {
            NSArray *a2 = nil;
            if (!e2 && [r2 isKindOfClass:[NSDictionary class]]) {
                id rr = r2[@"result"];
                if ([rr isKindOfClass:[NSDictionary class]]) a2 = rr[keyPath];
            }
            if ([a2 isKindOfClass:[NSArray class]]) { completion(a2, nil); return; }
            if (e2 || error) { completion(nil, e2 ?: error); return; }
            completion(@[], nil); // 真没有结果：交给 UI 显示“没有找到”
        }];
    }];
}

#pragma mark - 业务接口

- (void)recommendPlaylists:(CalenorNemApiCompletion)completion {
    // v1.9.10 修复"封面永远同一批"：改走热门歌单池 /top/playlist，
    // 随机分类 + 随机偏移——每次进入主页/点「换一批」都是新一批（对齐网易云体验）。
    static NSArray<NSString *> *cats;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cats = @[@"全部", @"华语", @"流行", @"摇滚", @"民谣", @"电子", @"说唱", @"古风", @"轻音乐"];
    });
    NSString *cat = cats[arc4random_uniform((uint32_t)cats.count)];
    NSInteger offset = (NSInteger)arc4random_uniform(100); // 随机翻页 0~99
    NSDictionary *params = @{@"cat": cat, @"order": @"hot", @"limit": @30, @"offset": @(offset)};
    [self postWeapi:@"/top/playlist" params:params needLogin:NO
         completion:^(id result, NSError *error) {
        if (!error) {
            NSArray *pl = CalenorNemDictArray([result isKindOfClass:[NSDictionary class]] ? result[@"playlists"] : nil);
            if (pl.count > 0) {
                completion(pl, nil);
                return;
            }
        }
        // 降级：个性化推荐固定池（端点不可用时至少有内容）
        [self postWeapi:@"/personalized/playlist"
                 params:@{@"limit": @30, @"offset": @0, @"total": @YES, @"n": @1000}
              needLogin:NO completion:^(id r2, NSError *e2) {
            if (e2) { completion(nil, e2); return; }
            completion(CalenorNemDictArray([r2 isKindOfClass:[NSDictionary class]] ? r2[@"result"] : nil), nil);
        }];
    }];
}

- (void)topLists:(CalenorNemApiCompletion)completion {
    [self postWeapi:@"/toplist" params:@{} needLogin:NO completion:^(id result, NSError *error) {
        if (error) { completion(nil, error); return; }
        completion(CalenorNemDictArray([result isKindOfClass:[NSDictionary class]] ? result[@"list"] : nil), nil);
    }];
}

- (void)searchSongs:(NSString *)keywords page:(NSInteger)page completion:(CalenorNemApiCompletion)completion {
    // r13：改走统一入口（cloudsearch → 空结果/失败降级 /search/get），旧的“只在报错时降级”
    // 会漏掉“返回空结构”这一种灰度情况。
    [self yx_searchType:1 keywords:keywords page:page limit:30 keyPath:@"songs" completion:completion];
}

// r13 新增：歌手搜索（type=100）。旧版只查 type=1，所以永远只有歌。
- (void)searchArtists:(NSString *)keywords page:(NSInteger)page completion:(CalenorNemApiCompletion)completion {
    [self yx_searchType:100 keywords:keywords page:page limit:12 keyPath:@"artists" completion:completion];
}

// r13：歌单搜索（type=1000）。去掉旧的 “关键词 + 空格 + 歌单” 后缀——
// 实测该后缀会把查询变成另一个词条（搜“稻香 歌单”返回的是名字带“歌单”的歌），
// 且部分集群因此返回空；直接用原关键词 type=1000 命中率更高。
- (void)searchPlaylists:(NSString *)keywords page:(NSInteger)page completion:(CalenorNemApiCompletion)completion {
    [self yx_searchType:1000 keywords:keywords page:page limit:12 keyPath:@"playlists" completion:completion];
}

// r13 新增：歌手歌曲列表。/v1/artist/songs 的 songs 在顶层（不是 result.songs），
// 这里两种结构都兼容，weapi 失败再走 GET 旧端点。
- (void)artistSongs:(long long)artistId limit:(NSInteger)limit offset:(NSInteger)offset completion:(CalenorNemApiCompletion)completion {
    if (artistId <= 0) { completion(@[], nil); return; }
    NSInteger lim = (limit <= 0 || limit > 200) ? 50 : limit;
    // 不传 order：服务端默认按热度排（与官方歌手页「热门」一致）；传 time 会变成最新发布倒序。
    NSDictionary *params = @{@"id": @(artistId), @"limit": @(lim),
                             @"offset": @(MAX(0, offset))};
    __weak typeof(self) wself = self;
    [self postWeapi:@"/v1/artist/songs" params:params needLogin:NO completion:^(id result, NSError *error) {
        __strong typeof(wself) self = wself;
        if (!self) return;
        NSArray *songs = nil;
        if (!error && [result isKindOfClass:[NSDictionary class]]) {
            id a = result[@"songs"];
            if (![a isKindOfClass:[NSArray class]]) {
                id r = result[@"result"];
                if ([r isKindOfClass:[NSDictionary class]]) a = r[@"songs"];
            }
            if ([a isKindOfClass:[NSArray class]]) songs = a;
        }
        if (songs.count > 0) { completion(songs, nil); return; }
        [self getApi:@"/v1/artist/songs" params:params completion:^(id r2, NSError *e2) {
            NSArray *a2 = nil;
            if (!e2 && [r2 isKindOfClass:[NSDictionary class]]) {
                id a = r2[@"songs"];
                if (![a isKindOfClass:[NSArray class]]) {
                    id r = r2[@"result"];
                    if ([r isKindOfClass:[NSDictionary class]]) a = r[@"songs"];
                }
                if ([a isKindOfClass:[NSArray class]]) a2 = a;
            }
            if ([a2 isKindOfClass:[NSArray class]]) { completion(a2, nil); return; }
            completion(nil, e2 ?: error);
        }];
    }];
}

- (void)userPlaylists:(CalenorNemApiCompletion)completion {
    long long uid = [CalenorMusicAuth shared].accountId;
    if (uid <= 0) { completion(nil, CalenorXErr(CalenorNemApiErrorNotLoggedIn, @"请先登录网易云账号")); return; }
    [self postWeapi:@"/user/playlist"
             params:@{@"uid": @(uid), @"limit": @30, @"offset": @0, @"includeVideo": @YES}
          needLogin:YES completion:^(id result, NSError *error) {
        if (error) { completion(nil, error); return; }
        completion(CalenorNemDictArray([result isKindOfClass:[NSDictionary class]] ? result[@"playlist"] : nil), nil);
    }];
}

- (void)likeSong:(long long)songId completion:(CalenorNemApiCompletion)completion {
    [self likeSong:songId like:YES completion:completion];
}

// Dango 1:1 转译新增：红心开关（/radio/like，like 参数原样透传官方接口）。
- (void)likeSong:(long long)songId like:(BOOL)like completion:(CalenorNemApiCompletion)completion {
    if (songId <= 0) { completion(nil, CalenorXErr(CalenorNemApiErrorProtocol, @"歌曲 id 无效")); return; }
    [self postWeapi:@"/radio/like"
             params:@{@"trackId": @(songId), @"like": @(like)}
          needLogin:YES completion:^(id result, NSError *error) {
        if (error) { completion(nil, error); return; }
        completion(result ?: @{}, nil);
    }];
}

// Dango 1:1 转译新增：我喜欢的音乐 id 列表（/song/like/list → ids）。
- (void)likedSongIds:(CalenorNemApiCompletion)completion {
    long long uid = [CalenorMusicAuth shared].accountId;
    if (uid <= 0) { completion(nil, CalenorXErr(CalenorNemApiErrorNotLoggedIn, @"需要登录")); return; }
    [self postWeapi:@"/song/like/list"
             params:@{@"uid": @(uid)}
          needLogin:YES completion:^(id result, NSError *error) {
        if (error) { completion(nil, error); return; }
        NSArray *ids = [result isKindOfClass:[NSDictionary class]] ? result[@"ids"] : nil;
        completion([ids isKindOfClass:[NSArray class]] ? ids : @[], nil);
    }];
}

- (void)addSongToPlaylist:(long long)playlistId songId:(long long)songId completion:(CalenorNemApiCompletion)completion {
    if (playlistId <= 0 || songId <= 0) {
        completion(nil, CalenorXErr(CalenorNemApiErrorProtocol, @"歌单或歌曲 id 无效"));
        return;
    }
    [self postWeapi:@"/playlist/tracks"
             params:@{@"op": @"add", @"pid": @(playlistId), @"tracks": [NSString stringWithFormat:@"%lld", songId]}
          needLogin:YES completion:^(id result, NSError *error) {
        if (error) { completion(nil, error); return; }
        completion(result ?: @{}, nil);
    }];
}

- (void)playlistDetail:(long long)playlistId completion:(CalenorNemApiCompletion)completion {
    if (playlistId <= 0) { completion(nil, CalenorXErr(CalenorNemApiErrorProtocol, @"歌单 id 无效")); return; }
    [self postWeapi:@"/v6/playlist/detail"
             params:@{@"id": @(playlistId), @"n": @100000, @"s": @8}
          needLogin:NO completion:^(id result, NSError *error) {
        if (error) { completion(nil, error); return; }
        id pl = [result isKindOfClass:[NSDictionary class]] ? result[@"playlist"] : nil;
        completion([pl isKindOfClass:[NSDictionary class]] ? pl : nil, nil);
    }];
}

// P0-2：歌单全量曲目分页续载。/playlist/track/all 按 limit/offset 分页。
// R32P1 终止条件重写：只认「空页 / 重复页 / 达到参考总数 / 3000 首硬上限 / 页数上限」，
// 不再拿响应里的 count 字段和累计条数比较（该字段可能是本页条数或被服务端压成小值，会导致第一页就停）。
- (void)playlistAllTracks:(long long)playlistId completion:(CalenorNemApiCompletion)completion {
    [self playlistAllTracks:playlistId referenceTotal:0 completion:completion];
}

- (void)playlistAllTracks:(long long)playlistId referenceTotal:(NSInteger)referenceTotal completion:(CalenorNemApiCompletion)completion {
    if (playlistId <= 0) { completion(nil, CalenorXErr(CalenorNemApiErrorProtocol, @"歌单 id 无效")); return; }
    const NSInteger kLimit = 100;
    const NSInteger kMaxPages = 30;   // 3000 首 / 100 每页
    const NSInteger kMaxTotal = 3000; // 超大歌单硬上限
    NSMutableArray *all = [NSMutableArray array];
    NSMutableSet<NSNumber *> *allIds = [NSMutableSet set]; // 跨页按 trackId 去重（同名不同 id 不合并）
    __weak typeof(self) wself = self;
    __block NSInteger page = 0;
    __block NSSet<NSNumber *> *prevPageIds = nil;
    void (^fetchPage)(void);
    __block void (^nextPage)(void);
    fetchPage = ^{
        __strong typeof(wself) self = wself; if (!self) { completion(nil, CalenorXErr(CalenorNemApiErrorNetwork, @"网络异常")); return; }
        NSInteger offset = (NSInteger)all.count;
        [self postWeapi:@"/playlist/track/all"
                 params:@{@"id": @(playlistId), @"limit": @(kLimit), @"offset": @(offset)}
               needLogin:NO completion:^(id result, NSError *error) {
            if (error) { completion(all.count ? [all copy] : nil, error); return; }
            NSArray *songs = CalenorNemDictArray([result isKindOfClass:[NSDictionary class]] ? result[@"songs"] : nil);
            NSMutableSet<NSNumber *> *pageIds = [NSMutableSet set];
            NSMutableArray *fresh = [NSMutableArray array];
            for (id item in songs) {
                if (![item isKindOfClass:[NSDictionary class]]) continue;
                id sid = item[@"id"];
                if (![sid respondsToSelector:@selector(longLongValue)]) continue;
                NSNumber *key = @([sid longLongValue]);
                if ([allIds containsObject:key]) continue;
                [allIds addObject:key];
                [pageIds addObject:key];
                [fresh addObject:item];
            }
            [all addObjectsFromArray:fresh];
            page++;
            BOOL emptyPage = (songs.count == 0);
            BOOL dupPage = (prevPageIds != nil && [pageIds isEqualToSet:prevPageIds]); // 服务端忽略 offset → 回同一批
            BOOL reachedTotal = (referenceTotal > 0 && (NSInteger)all.count >= referenceTotal);
            BOOL reachedCap = ((NSInteger)all.count >= kMaxTotal || page >= kMaxPages);
            prevPageIds = [pageIds copy];
            BOOL done = emptyPage || dupPage || reachedTotal || reachedCap;
            if (done) { completion([all copy], nil); return; }
            nextPage();
        }];
    };
    nextPage = fetchPage;
    fetchPage();
}

- (void)songURLs:(NSArray<NSNumber *> *)songIds completion:(CalenorNemApiCompletion)completion {
    if (songIds.count == 0) { completion(@[], nil); return; }
    // 分批 100 个一批（接口上限）；当前 UI 场景单批够用，超长列表上层自行分批
    NSArray *batch = songIds.count > 100 ? [songIds subarrayWithRange:NSMakeRange(0, 100)] : songIds;
    // v1.8.0 修复播放失败：官方 weapi 的 ids 为 JSON 字符串（"[id,id]"）而非数组，数组形式服务端拒绝。
    // v1.9.4：音质档位扩展为 5 档（standard/exhigh/lossless/hires/jymaster 母带全景声）。
    // 地址由服务端按账号权益下发：无权益时服务端自动降档或返回不可播（上层如实提示），
    // 不做任何越权请求。jymaster 的可播性取决于账号权益与曲目支持，需真机验证。
    NSString *quality = [[CalenorConfig shared] objectForKey:@"music_quality" default:@"standard"];
    if (![quality isKindOfClass:[NSString class]] ||
        ![@[@"standard", @"exhigh", @"lossless", @"hires", @"jymaster"] containsObject:quality]) {
        quality = @"standard";
    }
    NSMutableArray *idStrs = [NSMutableArray array];
    for (NSNumber *n in batch) [idStrs addObject:[n stringValue]];
    [self postWeapi:@"/song/enhance/player/url/v1"
             params:@{@"ids": [NSString stringWithFormat:@"[%@]", [idStrs componentsJoinedByString:@","]],
                      @"level": quality, @"encodeType": @"flac"}
          needLogin:NO completion:^(id result, NSError *error) {
        if (error) { completion(nil, error); return; }
        completion(CalenorNemDictArray([result isKindOfClass:[NSDictionary class]] ? result[@"data"] : nil), nil);
    }];
}

- (void)hotSearch:(CalenorNemApiCompletion)completion {
    // v1.9.10 修复"主页热搜空白"：/search/hot 可能在部分账号灰度失效，
    // 加 /hotsearchlist/get/web 兜底（两者字段均为 searchWord）。
    [self postWeapi:@"/search/hot" params:@{@"type": @1111} needLogin:NO
         completion:^(id result, NSError *error) {
        id r = [result isKindOfClass:[NSDictionary class]] ? result[@"result"] : nil;
        NSArray *hots = [r isKindOfClass:[NSDictionary class]] ? (r[@"hots"] ?: @[]) : @[];
        if (!error && [hots isKindOfClass:[NSArray class]] && [hots count] > 0) {
            completion(hots, nil);
            return;
        }
        [self postWeapi:@"/hotsearchlist/get/web" params:@{} needLogin:NO
             completion:^(id r2, NSError *e2) {
            if (e2) { completion(nil, e2); return; }
            id rd = [r2 isKindOfClass:[NSDictionary class]] ? (r2[@"data"] ?: r2[@"result"]) : nil;
            if ([rd isKindOfClass:[NSDictionary class]]) rd = rd[@"data"];
            completion([rd isKindOfClass:[NSArray class]] ? rd : @[], nil);
        }];
    }];
}

- (void)lyric:(long long)songId completion:(CalenorNemApiCompletion)completion {
    if (songId <= 0) { completion(nil, nil); return; }
    [self postWeapi:@"/song/lyric"
             params:@{@"id": @(songId), @"lv": @(-1), @"kv": @(-1), @"tv": @(-1)}
          needLogin:NO completion:^(id result, NSError *error) {
        if (error) { completion(nil, nil); return; } // 歌词失败不打断播放，静默降级
        completion([result isKindOfClass:[NSDictionary class]] ? result : nil, nil);
    }];
}

- (void)personalFM:(CalenorNemApiCompletion)completion {
    [self postWeapi:@"/v1/radio/get" params:@{} needLogin:YES completion:^(id result, NSError *error) {
        if (error) { completion(nil, error); return; }
        completion(CalenorNemDictArray([result isKindOfClass:[NSDictionary class]] ? result[@"data"] : nil), nil);
    }];
}

// R32：漫游上下文解析（privateRoam / RoamQueue 共用）。
// ① /user/playlist 取 owned 歌单做 playlistId（优先「我喜欢的音乐」）
// ② /v3/discovery/recommend/songs 取每日推荐首曲做种子（取不到→用①歌单首曲兜底）
- (void)resolveRoamContext:(void (^)(long long pid, long long seed, NSArray *dailySongs, NSError *error))completion {
    CalenorNemApi *api = self;
    [self postWeapi:@"/user/playlist"
             params:@{@"uid": @([CalenorMusicAuth shared].accountId), @"limit": @50,
                      @"offset": @0, @"includeVideo": @NO}
          needLogin:YES completion:^(id pl, NSError *ple) {
        if (ple) { CalenorNemTraceStep(@"roam/① user/playlist 失败", ple.localizedDescription); completion(0, 0, @[], ple); return; }
        NSArray *pls = [pl isKindOfClass:[NSDictionary class]] ? CalenorNemDictArray(pl[@"playlist"]) : @[];
        long long pid = 0;
        for (NSDictionary *one in pls) {
            id nm = one[@"name"];
            if ([nm isKindOfClass:[NSString class]] && [nm rangeOfString:@"喜欢的音乐"].location != NSNotFound &&
                [one[@"id"] respondsToSelector:@selector(longLongValue)]) {
                pid = [one[@"id"] longLongValue];
                break;
            }
        }
        if (pid <= 0) {
            long long myUid = [CalenorMusicAuth shared].accountId;
            for (NSDictionary *one in pls) {
                if (![one[@"id"] respondsToSelector:@selector(longLongValue)]) continue;
                id own = one[@"userId"];
                if (![own respondsToSelector:@selector(longLongValue)] || [own longLongValue] == myUid) {
                    pid = [one[@"id"] longLongValue];
                    break;
                }
            }
        }
        if (pid <= 0) {
            CalenorNemTraceStep(@"roam/① 无可用歌单",
                                [NSString stringWithFormat:@"uid=%lld playlists=%lu",
                                 [CalenorMusicAuth shared].accountId, (unsigned long)pls.count]);
            completion(0, 0, @[], CalenorXErr(CalenorNemApiErrorProtocol, @"漫游需要歌单信息（账号下没有可用歌单）"));
            return;
        }
        [api postWeapi:@"/v3/discovery/recommend/songs" params:@{} needLogin:YES completion:^(id result, NSError *error) {
            id data = [result isKindOfClass:[NSDictionary class]] ? result[@"data"] : nil;
            NSArray *songs = [data isKindOfClass:[NSDictionary class]] ? CalenorNemDictArray(data[@"dailySongs"]) : @[];
            id first = songs.count ? songs.firstObject : nil;
            __block long long seed = ([first isKindOfClass:[NSDictionary class]] && [first[@"id"] respondsToSelector:@selector(longLongValue)])
                            ? [first[@"id"] longLongValue] : 0;
            if (seed > 0) { completion(pid, seed, songs, nil); return; }
            CalenorNemTraceStep(@"roam/② 每日推荐无种子→歌单首曲", error.localizedDescription);
            [api playlistDetail:pid completion:^(id pl2, NSError *e4) {
                NSArray *tr = [pl2 isKindOfClass:[NSDictionary class]] ? CalenorNemDictArray(pl2[@"tracks"]) : @[];
                id f2 = tr.count ? tr.firstObject : nil;
                seed = ([f2 isKindOfClass:[NSDictionary class]] && [f2[@"id"] respondsToSelector:@selector(longLongValue)])
                     ? [f2[@"id"] longLongValue] : 0;
                if (seed > 0) { completion(pid, seed, songs, nil); return; }
                CalenorNemTraceStep(@"roam/② 歌单首曲也无", e4.localizedDescription);
                completion(pid, 0, songs, CalenorXErr(CalenorNemApiErrorProtocol, @"漫游暂无可播曲目：稍后重试或换模式"));
            }];
        }];
    }];
}

- (void)privateRoam:(CalenorNemApiCompletion)completion {
    // R32C 修复（私人漫游打不开）：三步链全走官方 weapi
    //   ① /user/playlist                 取 owned 歌单做 playlistId（优先「我喜欢的音乐」）
    //   ② /v3/discovery/recommend/songs  取每日推荐首曲做种子（取不到→用①歌单首曲兜底）
    //   ③ /playmode/intelligence/list    songId+playlistId+startMusicId+count=100 取漫游列表
    // 旧实现三处硬伤：③ 的 count 写死 1（只回 1 首，播完即停）；②失败直接整体失败；③回空直接整体失败。
    // 现在：②可降级到歌单首曲做种子；③回空/失败降级为「每日推荐整批」→「歌单前 100 首」，全部官方数据不伪造。
    CalenorNemApi *api = self;
    __block void (^askIntelligence)(long long seedId) = nil;
    __block void (^queueFallback)(void) = nil;
    __block long long pid = 0;
    __block NSArray *daily = @[];

    queueFallback = ^{
        if (daily.count > 0) { completion(daily, nil); return; }
        if (pid <= 0) { completion(nil, CalenorXErr(CalenorNemApiErrorProtocol, @"漫游需要歌单信息（请先登录并确保账号有歌单）")); return; }
        [api playlistAllTracks:pid completion:^(id tracks, NSError *e3) {
            NSArray *arr = [tracks isKindOfClass:[NSArray class]] ? tracks : @[];
            if (arr.count == 0) {
                CalenorNemTraceStep(@"roam/兜底 歌单也为空", e3.localizedDescription);
                completion(nil, CalenorXErr(CalenorNemApiErrorProtocol, @"漫游暂无可播曲目：稍后重试或换模式"));
                return;
            }
            completion(arr.count > 100 ? [arr subarrayWithRange:NSMakeRange(0, 100)] : arr, nil);
        }];
    };

    askIntelligence = ^(long long seedId) {
        CalenorNemTraceStep(@"roam/③ intelligence/list", [NSString stringWithFormat:@"seed=%lld pid=%lld", seedId, pid]);
        [api postWeapi:@"/playmode/intelligence/list"
                params:@{@"songId": @(seedId), @"type": @"fromPlayOne",
                         @"playlistId": @(pid), @"startMusicId": @(seedId), @"count": @100}
             needLogin:YES completion:^(id r2, NSError *e2) {
            if (e2) { CalenorNemTraceStep(@"roam/③ 失败→兜底", e2.localizedDescription); queueFallback(); return; }
            id d2 = [r2 isKindOfClass:[NSDictionary class]] ? r2[@"data"] : nil;
            id list = [d2 isKindOfClass:[NSArray class]] ? d2
                     : ([d2 isKindOfClass:[NSDictionary class]] ? d2[@"list"] : nil);
            NSMutableArray *out = [NSMutableArray array];
            if ([list isKindOfClass:[NSArray class]]) {
                for (id item in (NSArray *)list) {
                    if (![item isKindOfClass:[NSDictionary class]]) continue;
                    id si = item[@"songInfo"]; // 漫游条目可能包一层 {songInfo: {...}}，拍平成 song 结构
                    [out addObject:[si isKindOfClass:[NSDictionary class]] ? si : item];
                }
            }
            if (out.count == 0) { CalenorNemTraceStep(@"roam/③ 空列表→兜底", nil); queueFallback(); return; }
            completion([out copy], nil);
        }];
    };

    [self resolveRoamContext:^(long long p, long long seed, NSArray *d, NSError *e) {
        if (e) { completion(nil, e); return; }
        pid = p; daily = d;
        if (seed > 0) { askIntelligence(seed); return; }
        queueFallback();
    }];
}

// R32 持续供曲批次：智能漫游列表（count=100），客户端按 exclude 过滤；失败/空走每日推荐→歌单前 100 首兜底。
- (void)roamBatchWithSeedPlaylistId:(long long)pid seedSongId:(long long)seed
                     excludeSongIds:(nullable NSSet<NSNumber *> *)exclude
                         completion:(CalenorNemApiCompletion)completion {
    CalenorNemApi *api = self;
    NSSet<NSNumber *> *ex = exclude ?: [NSSet set];

    // 客户端去重过滤（接口无 exclude 参数）
    void (^emitFiltered)(NSArray *) = ^(NSArray *raw) {
        NSMutableArray *out = [NSMutableArray array];
        for (id item in raw) {
            if (![item isKindOfClass:[NSDictionary class]]) continue;
            id sid = item[@"id"];
            if (![sid respondsToSelector:@selector(longLongValue)]) continue;
            if ([ex containsObject:@([sid longLongValue])]) continue;
            [out addObject:item];
        }
        completion([out copy], nil);
    };
    void (^fallbackPlaylist)(void) = ^{
        if (pid <= 0) { completion(nil, CalenorXErr(CalenorNemApiErrorProtocol, @"漫游需要歌单信息（请先登录并确保账号有歌单）")); return; }
        [api playlistAllTracks:pid completion:^(id all, NSError *e3) {
            NSArray *arr = [all isKindOfClass:[NSArray class]] ? all : @[];
            if (arr.count == 0) {
                CalenorNemTraceStep(@"roam/batch 歌单兜底也为空", e3.localizedDescription);
                completion(nil, CalenorXErr(CalenorNemApiErrorProtocol, @"漫游暂无可播曲目：稍后重试或换模式"));
                return;
            }
            emitFiltered(arr.count > 100 ? [arr subarrayWithRange:NSMakeRange(0, 100)] : arr);
        }];
    };
    void (^fallbackDaily)(void) = ^{
        [api postWeapi:@"/v3/discovery/recommend/songs" params:@{} needLogin:YES completion:^(id r, NSError *e) {
            if (e) { CalenorNemTraceStep(@"roam/batch 每日推荐失败", e.localizedDescription); fallbackPlaylist(); return; }
            id data = [r isKindOfClass:[NSDictionary class]] ? r[@"data"] : nil;
            NSArray *songs = [data isKindOfClass:[NSDictionary class]] ? CalenorNemDictArray(data[@"dailySongs"]) : @[];
            if (songs.count > 0) { emitFiltered(songs); return; }
            CalenorNemTraceStep(@"roam/batch 每日推荐为空", nil);
            fallbackPlaylist();
        }];
    };

    if (seed > 0 && pid > 0) {
        CalenorNemTraceStep(@"roam/batch intelligence/list", [NSString stringWithFormat:@"seed=%lld pid=%lld", seed, pid]);
        [api postWeapi:@"/playmode/intelligence/list"
                params:@{@"songId": @(seed), @"type": @"fromPlayOne",
                         @"playlistId": @(pid), @"startMusicId": @(seed), @"count": @100}
             needLogin:YES completion:^(id r2, NSError *e2) {
            if (e2) { CalenorNemTraceStep(@"roam/batch 失败→每日推荐", e2.localizedDescription); fallbackDaily(); return; }
            id d2 = [r2 isKindOfClass:[NSDictionary class]] ? r2[@"data"] : nil;
            id list = [d2 isKindOfClass:[NSArray class]] ? d2
                     : ([d2 isKindOfClass:[NSDictionary class]] ? d2[@"list"] : nil);
            NSMutableArray *out = [NSMutableArray array];
            if ([list isKindOfClass:[NSArray class]]) {
                for (id item in (NSArray *)list) {
                    if (![item isKindOfClass:[NSDictionary class]]) continue;
                    id si = item[@"songInfo"];
                    [out addObject:[si isKindOfClass:[NSDictionary class]] ? si : item];
                }
            }
            if (out.count == 0) { CalenorNemTraceStep(@"roam/batch 空列表→每日推荐", nil); fallbackDaily(); return; }
            emitFiltered(out);
        }];
    } else {
        fallbackDaily();
    }
}

- (void)recommendRadios:(CalenorNemApiCompletion)completion {
    // v1.9.0 修复真机 404：/dj/personalize/recommend 部分环境不可用，失败降级 /dj/hot/v1（热门电台）。
    [self postWeapi:@"/dj/personalize/recommend"
             params:@{@"limit": @30, @"offset": @0} needLogin:NO
         completion:^(id result, NSError *error) {
        if (!error) {
            id d = [result isKindOfClass:[NSDictionary class]] ? result[@"data"] : nil;
            if ([d isKindOfClass:[NSArray class]] && [(NSArray *)d count] > 0) { completion(d, nil); return; }
        }
        [self postWeapi:@"/dj/hot/v1" params:@{@"limit": @30, @"offset": @0} needLogin:NO
             completion:^(id r2, NSError *e2) {
            id d2 = [r2 isKindOfClass:[NSDictionary class]] ? r2[@"data"] : nil;
            NSArray *radios = [d2 isKindOfClass:[NSDictionary class]] ? d2[@"djRadios"] : nil;
            if (![radios isKindOfClass:[NSArray class]]) radios = [d2 isKindOfClass:[NSArray class]] ? d2 : @[];
            if (e2 && radios.count == 0) { completion(nil, e2); return; }
            completion(radios, nil);
        }];
    }];
}

- (void)radioPrograms:(long long)radioId completion:(CalenorNemApiCompletion)completion {
    if (radioId <= 0) { completion(nil, CalenorXErr(CalenorNemApiErrorProtocol, @"电台 id 无效")); return; }
    [self postWeapi:@"/dj/program/byradio"
             params:@{@"radioId": @(radioId), @"limit": @100, @"offset": @0, @"asc": @NO}
          needLogin:NO completion:^(id result, NSError *error) {
        if (error) { completion(nil, error); return; }
        NSArray *programs = [result isKindOfClass:[NSDictionary class]] ? result[@"programs"] : nil;
        NSMutableArray *out = [NSMutableArray array];
        if ([programs isKindOfClass:[NSArray class]]) {
            for (id p in programs) {
                if (![p isKindOfClass:[NSDictionary class]]) continue;
                id ms = p[@"mainSong"];
                if ([ms isKindOfClass:[NSDictionary class]]) [out addObject:ms];
            }
        }
        completion(out, nil);
    }];
}

@end

#pragma mark - CalenorRoamQueue（私人漫游持续供曲队列）

static const NSInteger kRoamPrefetchThreshold = 3;  // 剩余 ≤3 首后台预取下一批
static const NSInteger kRoamFirstBatchSize = 10;      // 首批进队列的曲目数
static const NSInteger kRoamMaxRetry = 2;             // 单批失败/为空重试次数
static const NSTimeInterval kRoamRetryBackoff[] = {0.4, 0.8};

@interface CalenorRoamQueue ()
@property (nonatomic, assign, readwrite) BOOL active;
@property (nonatomic, assign, readwrite) NSInteger fedCount;
@property (nonatomic, assign, readwrite) NSInteger batchCount;
@property (nonatomic, assign, readwrite) NSInteger dupSkippedCount;
@property (nonatomic, copy, readwrite, nullable) NSString *statusText;
@property (nonatomic, copy, nullable) NSString *mode;
@property (nonatomic, assign) long long pid;
@property (nonatomic, assign) long long seed;
@property (nonatomic, strong) NSMutableSet<NSNumber *> *playedIds;  // 已播/已在队列的去重集合
@property (nonatomic, strong) NSMutableSet<NSNumber *> *queuedIds;
@property (nonatomic, assign) BOOL pending;       // 一批请求在飞
@property (nonatomic, assign) BOOL starved;        // 队尾断供，等追加后再 next
@property (nonatomic, assign) NSInteger retry;
@property (nonatomic, copy, nullable) void (^startCompletion)(BOOL ok);
@end

@implementation CalenorRoamQueue

+ (instancetype)shared {
    static CalenorRoamQueue *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [[CalenorRoamQueue alloc] init];
        s.playedIds = [NSMutableSet set];
        s.queuedIds = [NSMutableSet set];
    });
    return s;
}

- (void)startWithMode:(NSString *)mode { [self startWithMode:mode completion:nil]; }

- (void)startWithMode:(NSString *)mode completion:(void (^)(BOOL))done {
    [self stop]; // 清旧会话，避免串台
    if (mode.length == 0) { if (done) done(NO); return; }
    self.mode = mode;
    self.startCompletion = done;
    self.active = YES;

    __weak typeof(self) wself = self;
    // ① 解析 pid/seed（复用 privateRoam 的上下文逻辑）
    [[CalenorNemApi shared] resolveRoamContext:^(long long pid, long long seed, NSArray *dailySongs, NSError *err) {
        __strong typeof(wself) s = wself;
        if (!s) return;
        if (err || pid <= 0) {
            CalenorNemTraceStep(@"roam/启动 上下文解析失败", err.localizedDescription);
            [s stop];
            return;
        }
        s.pid = pid;
        s.seed = seed;
        (void)dailySongs; // 批次接口内部自带每日推荐兜底
        [s fetchInitialBatch];
    }];
}

- (void)stop {
    self.active = NO;
    self.pending = NO;
    self.starved = NO;
    self.retry = 0;
    CalenorPlayerEngine *eng = [CalenorPlayerEngine shared];
    eng.queueStarvedHandler = nil;
    eng.loopQueue = YES; // 退出持续漫游，回到默认列表循环
    [self.playedIds removeAllObjects];
    [self.queuedIds removeAllObjects];
    self.pid = 0;
    self.seed = 0;
    self.mode = nil;
    self.fedCount = 0;
    self.batchCount = 0;
    self.dupSkippedCount = 0;
    self.statusText = nil;
    [[NSNotificationCenter defaultCenter] removeObserver:self name:CalenorPlaybackStoreDidChangeNotification object:nil];
    void (^done)(BOOL) = self.startCompletion;
    self.startCompletion = nil;
    if (done) done(NO); // 未完成即停：回调 NO，避免外部互斥锁挂起
}

#pragma mark - 批次取歌

// 首批：playQueue 整体入队（索引归 0）；首批余下曲目只追加，不动当前曲。
- (void)fetchInitialBatch {
    if (!self.active) return;
    self.pending = YES;
    self.retry = 0;
    NSSet<NSNumber *> *exclude = [self.playedIds setByAddingObjectsFromSet:self.queuedIds];
    __weak typeof(self) wself = self;
    [[CalenorNemApi shared] roamBatchWithSeedPlaylistId:self.pid seedSongId:self.seed
                                         excludeSongIds:exclude
                                             completion:^(NSArray *tracks, NSError *err) {
        __strong typeof(wself) s = wself;
        if (!s) return;
        s.pending = NO;
        if (!s.active) return;
        if (err || tracks.count == 0) { [s handleBatchFailure:err initial:YES]; return; }
        NSArray *fresh = [s dedupeTracks:tracks];
        if (fresh.count == 0) { [s handleBatchFailure:err initial:YES]; return; }

        NSArray *first = fresh.count > kRoamFirstBatchSize
            ? [fresh subarrayWithRange:NSMakeRange(0, kRoamFirstBatchSize)] : fresh;
        CalenorPlayerEngine *eng = [CalenorPlayerEngine shared];
        eng.loopQueue = NO;
        eng.queueStarvedHandler = ^{ [wself onStarved]; };
        [eng playQueue:first startIndex:0
            queueTitle:[NSString stringWithFormat:@"私人漫游·%@", s.mode ?: @"默认模式"]];
        [s registerStoreObserver];

        if (fresh.count > first.count) {
            NSArray *tail = [fresh subarrayWithRange:NSMakeRange(first.count, fresh.count - first.count)];
            [s appendTracksToQueue:tail];
        } else {
            s.fedCount += (NSInteger)first.count;
        }
        s.batchCount++;
        [s refreshSeedFromBatch:fresh];
        [s finishStart:YES];
    }];
}

// 续批：只追加；若此前队尾断供，追加成功后由供曲方再调一次 next。
- (void)fetchNextBatch {
    if (!self.active || self.pending) return;
    self.pending = YES;
    self.retry = 0;
    NSSet<NSNumber *> *exclude = [self.playedIds setByAddingObjectsFromSet:self.queuedIds];
    __weak typeof(self) wself = self;
    [[CalenorNemApi shared] roamBatchWithSeedPlaylistId:self.pid seedSongId:self.seed
                                         excludeSongIds:exclude
                                             completion:^(NSArray *tracks, NSError *err) {
        __strong typeof(wself) s = wself;
        if (!s) return;
        s.pending = NO;
        if (!s.active) return;
        if (err || tracks.count == 0) { [s handleBatchFailure:err initial:NO]; return; }
        NSArray *fresh = [s dedupeTracks:tracks];
        if (fresh.count == 0) { [s handleBatchFailure:err initial:NO]; return; }
        [s appendTracksToQueue:fresh];
        s.batchCount++;
        if (s.starved) {
            s.starved = NO;
            [[CalenorPlayerEngine shared] next];
        }
    }];
}

- (void)handleBatchFailure:(NSError *)err initial:(BOOL)initial {
    if (self.retry < kRoamMaxRetry) {
        self.retry++;
        NSTimeInterval delay = kRoamRetryBackoff[self.retry - 1];
        __weak typeof(self) wself = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            __strong typeof(wself) s = wself;
            if (!s || !s.active) return;
            // 用队列内另一首作新 seed 再试，避免同一失效种子反复空回
            [s rotateSeedFromQueue];
            if (initial) [s fetchInitialBatch]; else [s fetchNextBatch];
        });
        return;
    }
    CalenorNemTraceStep(initial ? @"roam/首批 供曲枯竭" : @"roam/续批 取歌失败跳过", err.localizedDescription);
    if (initial) {
        // 首批即空：停止供曲链路；现有队列（若有）继续播放，不断链。
        [self stop];
    }
    // 续批失败：跳过该批，保留活动态，等下一次曲目变更触发预取；不整链断掉。
}

- (void)onStarved {
    if (!self.active) return;
    self.starved = YES;
    [self fetchNextBatch];
}

// 曲目变更驱动：剩余 ≤3 首预取；不做每帧轮询。
- (void)supplyIfNeeded {
    if (!self.active || self.pending) return;
    CalenorPlayerEngine *eng = [CalenorPlayerEngine shared];
    NSInteger remaining = eng.queueCount - eng.currentIndex - 1;
    if (remaining <= kRoamPrefetchThreshold) [self fetchNextBatch];
}

#pragma mark - 去重 / 种子 / 状态

// 返回未播且未在队列的新曲目；同步登记 queuedIds 并统计去重跳过数。
- (NSArray<NSDictionary *> *)dedupeTracks:(NSArray *)tracks {
    NSMutableArray<NSDictionary *> *fresh = [NSMutableArray array];
    for (id item in tracks) {
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        id sid = item[@"id"];
        if (![sid respondsToSelector:@selector(longLongValue)]) continue;
        NSNumber *key = @([sid longLongValue]);
        if ([self.playedIds containsObject:key] || [self.queuedIds containsObject:key]) {
            self.dupSkippedCount++;
            continue;
        }
        [self.queuedIds addObject:key];
        [fresh addObject:item];
    }
    return [fresh copy];
}

- (void)appendTracksToQueue:(NSArray<NSDictionary *> *)tracks {
    NSArray *fresh = [self dedupeTracks:tracks];
    if (fresh.count == 0) return;
    if ([[CalenorPlayerEngine shared] appendTracks:fresh]) {
        self.fedCount += (NSInteger)fresh.count;
        [self refreshSeedFromBatch:fresh];
    }
}

// 续批 seed 滚动为上一批最后一首（网易云智能漫游同款滚种子）。
- (void)refreshSeedFromBatch:(NSArray *)batch {
    NSDictionary *last = batch.lastObject;
    if ([last isKindOfClass:[NSDictionary class]] && [last[@"id"] respondsToSelector:@selector(longLongValue)]) {
        self.seed = [last[@"id"] longLongValue];
    }
}

// 重试换 seed：从当前队列里取一首非当前曲的 id；取不到则保持原 seed。
- (void)rotateSeedFromQueue {
    CalenorPlayerEngine *eng = [CalenorPlayerEngine shared];
    NSArray<NSDictionary *> *q = eng.currentQueue;
    NSInteger cur = eng.currentIndex;
    if (q.count == 0) return;
    NSInteger pick = (cur + 1 < (NSInteger)q.count) ? cur + 1 : 0;
    NSDictionary *t = q[pick];
    if ([t[@"id"] respondsToSelector:@selector(longLongValue)]) self.seed = [t[@"id"] longLongValue];
}

- (void)registerStoreObserver {
    [[NSNotificationCenter defaultCenter] addObserver:self
                                           selector:@selector(onStoreChanged:)
                                               name:CalenorPlaybackStoreDidChangeNotification object:nil];
}

- (void)onStoreChanged:(NSNotification *)note {
    CalenorPlaybackStore *st = [CalenorPlaybackStore shared];
    if (st.trackId > 0) [self.playedIds addObject:@(st.trackId)];
    if (self.active) [self supplyIfNeeded];
}

- (void)finishStart:(BOOL)ok {
    void (^done)(BOOL) = self.startCompletion;
    self.startCompletion = nil;
    self.statusText = ok ? [NSString stringWithFormat:@"持续供曲中 · 已供 %ld 首", (long)self.fedCount] : nil;
    if (done) done(ok);
}

@end
