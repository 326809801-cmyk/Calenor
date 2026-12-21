// CalenorMusicWorkbench.m — 实现见头文件注释
#import "CalenorMusicWorkbench.h"
#import "CalenorNemApi.h"
#import "CalenorMusicAuth.h"
#import "CalenorPlayerEngine.h"
#import "CalenorPlaybackStore.h"
#import "CalenorIslandHUD.h"
#import "CalenorLyricSettingsView.h"
#import "CalenorNeteaseLoginView.h" // R26 F1/F2：设置 → 灵动岛选项下面 → 网易云账号页
#import "CalenorConfig.h"
#import "CalenorPerfLog.h"
#import "CalenorTheme.h"
#import "CalenorFontManager.h"
#import "CalenorVinylPlayerPopup.h" // v1.9.0：播放条封面/漫游模式 → 黑胶唱片弹窗
#import "CalenorUISfx.h"         // r6：选项点按音效
#import <objc/runtime.h>

// -43 R20 P0-5：设置入口 tap 计数（实现见 CalenorConsoleUI.m）
extern void CalenorNoteMusicSettingsTap(void);
#import <ImageIO/ImageIO.h>
// CalenorToastView 实现在 Calenor.m（同一 dylib），补声明即可链接。
@interface CalenorToastView : UIView
+ (void)showToast:(NSString *)message isError:(BOOL)error;
@end

// Dango 音乐面板观感参数集中管理；窗口默认 10pt 留白由材质组共享 frame 统一拥有。
static const CGFloat CalenorWbDangoSidebarWidth = 212.0;
static const CGFloat CalenorWbDangoPlaylistThumb = 16.0;
static const CGFloat CalenorWbDangoDetailCover = 96.0;
static const CGFloat CalenorWbDangoBarHeight = 84.0;
static const CGFloat CalenorWbDangoBarCover = 44.0;
static const CGFloat CalenorWbDangoBarCoverRadius = 13.0;
static const CGFloat CalenorWbDangoGridTarget = 150.0;
static const CGFloat CalenorWbDangoGridGap = 20.0;
static const CGFloat CalenorWbDangoBarCoverLeft = 70.0;

static NSString *CalenorWbFmtTime(NSTimeInterval t) {
    if (t <= 0 || t != t) return @"0:00";
    int s = (int)t;
    return [NSString stringWithFormat:@"%d:%02d", s / 60, s % 60];
}

// R47：音乐面板字体与歌词字体彻底解耦。
// 用户明确「歌词显示 → 歌词字体」只调 2D/3D 歌词，不是调音乐面板；
// 旧实现这里读 CalenorFontManager.currentDisplayName 并监听歌词字体通知，
// 导致改歌词字体时整个面板字体跟着变，造成“字体设置控制面板”的错觉。
static UIFont *CalenorWbUIFont(CGFloat size, UIFontWeight weight) {
    return [UIFont systemFontOfSize:size weight:weight];
}

// 时间/序号使用等宽数字；自定义字体不支持 monospaced design 时回退系统等宽数字。
static UIFont *CalenorWbMonoUIFont(CGFloat size, UIFontWeight weight) {
    UIFont *base = CalenorWbUIFont(size, weight);
    UIFontDescriptor *descriptor = [base.fontDescriptor fontDescriptorWithDesign:UIFontDescriptorSystemDesignMonospaced];
    if (descriptor) {
        UIFont *font = [UIFont fontWithDescriptor:descriptor size:size];
        if (font) return font;
    }
    return [UIFont monospacedDigitSystemFontOfSize:size weight:weight];
}

// R26 A5：设置页两个胶囊按钮的字体与音乐面板侧栏菜单行同源取值，本工程不另设一套字号/字重。
// 口径来源（只读引用，不在本文件复制参数体系）：
//   · CalenorDangoSidebar.m:172-173  导航行行高 35pt、标签 15pt、字体 DgFontMedium；:195 行距 2pt
//   · CalenorDangoCore.m:394-405     DgLabelFont：Medium → UIFontWeightMedium，字号原样、系统字体
static UIFont *CalenorWbSettingsMenuFont(void) {
    return [UIFont systemFontOfSize:15.0 weight:UIFontWeightMedium];
}

// 设置页使用固定行结构；Dynamic Type 放大时同步放大行高，避免文字穿到下一行。
static CGFloat CalenorWbDangoDynamicHeight(CGFloat base) {
    UIFont *font = [UIFont systemFontOfSize:14 weight:UIFontWeightRegular];
    UIFont *scaled = [[UIFontMetrics defaultMetrics] scaledFontForFont:font];
    return base * MAX(1.0, scaled.pointSize / 14.0);
}

// 选中块果冻与按钮缩放是独立微交互，只受性能模式/系统减少动态效果约束。
static BOOL CalenorWbMicroAnimationsAllowed(void) {
    return ![[CalenorConfig shared] perfMode] && !UIAccessibilityIsReduceMotionEnabled();
}

static NSString *CalenorWbCoverVariant(NSString *url, NSInteger side) {
    if (![url isKindOfClass:[NSString class]] || url.length == 0) return nil;
    NSString *u = url;
    if ([u hasPrefix:@"http://"]) u = [@"https://" stringByAppendingString:[u substringFromIndex:7]];
    NSString *sep = [u rangeOfString:@"?"].location == NSNotFound ? @"?" : @"&";
    return [u stringByAppendingFormat:@"%@param=%ldy%ld", sep, (long)side, (long)side];
}

// A2：按类型读取网易云字段，显式跳过 NSNull，避免阻断 ar/artists、al/album、dt/duration 回退。
static NSString *CalenorWbStringValue(id v) {
    return [v isKindOfClass:[NSString class]] ? (NSString *)v : nil;
}
static NSDictionary *CalenorWbDictionaryValue(id v) {
    return [v isKindOfClass:[NSDictionary class]] ? (NSDictionary *)v : nil;
}
static NSArray *CalenorWbArrayValue(id v) {
    return [v isKindOfClass:[NSArray class]] ? (NSArray *)v : nil;
}
static BOOL CalenorWbDoubleValue(id v, double *out) {
    if (!out) return NO;
    if (![v isKindOfClass:[NSNumber class]] && ![v isKindOfClass:[NSString class]]) return NO;
    double d = [v doubleValue];
    if (d != d || d > 1e18 || d < -1e18) return NO;
    *out = d;
    return YES;
}
static NSString *CalenorWbArtistText(NSDictionary *track) {
    if (![track isKindOfClass:[NSDictionary class]]) return @"";
    id ar = track[@"ar"];
    if (![ar isKindOfClass:[NSArray class]]) ar = track[@"artists"];
    if (![ar isKindOfClass:[NSArray class]]) return @"";
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (id a in (NSArray *)ar) {
        if (![a isKindOfClass:[NSDictionary class]]) continue;
        NSString *name = CalenorWbStringValue(((NSDictionary *)a)[@"name"]);
        if (name.length) [names addObject:name];
    }
    return [names componentsJoinedByString:@"/"];
}
static NSDictionary *CalenorWbAlbumDictionary(NSDictionary *track) {
    if (![track isKindOfClass:[NSDictionary class]]) return nil;
    id al = track[@"al"];
    NSDictionary *dict = CalenorWbDictionaryValue(al);
    if (dict) return dict;
    return CalenorWbDictionaryValue(track[@"album"]);
}
static NSString *CalenorWbAlbumName(NSDictionary *track) {
    NSDictionary *al = CalenorWbAlbumDictionary(track);
    return CalenorWbStringValue(al[@"name"]) ?: @"";
}
static double CalenorWbDurationMs(NSDictionary *track) {
    if (![track isKindOfClass:[NSDictionary class]]) return 0.0;
    double dt = 0.0, duration = 0.0;
    BOOL hasDt = CalenorWbDoubleValue(track[@"dt"], &dt);
    if (hasDt && dt > 0.0) return dt;
    if (CalenorWbDoubleValue(track[@"duration"], &duration)) return duration > 0.0 ? duration : 0.0;
    return hasDt && dt > 0.0 ? dt : 0.0;
}
static NSString *CalenorWbAnyCoverURL(NSDictionary *obj) {
    if (![obj isKindOfClass:[NSDictionary class]]) return nil;
    for (NSString *key in @[@"picUrl", @"coverImgUrl", @"img1v1Url"]) {
        NSString *v = CalenorWbStringValue(obj[key]);
        if (v.length) return v;
    }
    return nil;
}
static NSString *CalenorWbTrackCoverURL(NSDictionary *track) {
    if (![track isKindOfClass:[NSDictionary class]]) return nil;
    NSDictionary *al = CalenorWbAlbumDictionary(track);
    NSString *pic = CalenorWbAnyCoverURL(al);
    if (pic.length) return pic;
    return CalenorWbAnyCoverURL(track);
}
static void CalenorWbDangoGridMetrics(CGFloat W, NSInteger *outCols, CGFloat *outW, CGFloat *outMargin) {
    CGFloat gap = CalenorWbDangoGridGap;
    CGFloat target = CalenorWbDangoGridTarget;
    CGFloat safeW = MAX(1.0, W);
    NSInteger cols = MAX(1, (NSInteger)floor((safeW + gap) / (target + gap)));
    CGFloat cw = (safeW - gap * (cols - 1)) / cols;
    // 网格 124–188：不够宽先减列；过宽则先增列，仍超上限时按单列居中。
    while (cols > 1 && cw < 124.0) {
        cols--;
        cw = (safeW - gap * (cols - 1)) / cols;
    }
    while (cw > 188.0) {
        CGFloat next = (safeW - gap * cols) / (cols + 1);
        if (next < 124.0) break;
        cols++;
        cw = next;
    }
    CGFloat margin = 0.0;
    if (cw > 188.0) {
        cw = 188.0;
        if (cols == 1) margin = MAX(0.0, (safeW - cw) / 2.0);
    }
    if (outCols) *outCols = cols;
    if (outW) *outW = cw;
    if (outMargin) *outMargin = margin;
}

#pragma mark - 异步封面加载（NSCache 去重 + URL 比对防复用错乱）

// 切页清空 content 前，取消旧网格里所有在飞封面下载，避免快速切页堆积任务/解码。
static BOOL CalenorWbContainsFirstResponder(UIView *root) {
    if (!root) return NO;
    if ([root isFirstResponder]) return YES;
    for (UIView *v in root.subviews) if (CalenorWbContainsFirstResponder(v)) return YES;
    return NO;
}

static void CalenorWbCancelImageLoadsInView(UIView *root) {
    if (!root) return;
    if ([root isKindOfClass:[UIImageView class]]) {
        NSURLSessionDataTask *task = objc_getAssociatedObject(root, "wb_cover_task");
        if (task) [task cancel];
        objc_setAssociatedObject(root, "wb_cover_task", nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(root, "wb_cover_generation", nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    for (UIView *v in root.subviews) CalenorWbCancelImageLoadsInView(v);
}

static UIImage *CalenorWbDecodeThumbnail(NSData *data, CGFloat pointSize) {
    if (!data.length) return nil;
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!source) return [UIImage imageWithData:data];
    // R30 项 03（封面清晰度，@3x 隐患）：原来按 2x 写死（pixel=pointSize*2、scale:2.0），
    // 在 @3x 设备上会把 2x 像素当 3x 用 → 封面发虚。改为取屏幕真实 scale。
    // 当前目标设备 2732×2048@2x，screenScale=2.0，本改动在该设备上行为逐字节等价（零风险）。
    CGFloat screenScale = MAX(1.0, [UIScreen mainScreen].scale);
    size_t pixel = (size_t)MAX(32.0, pointSize * screenScale);
    NSDictionary *options = @{
        (id)kCGImageSourceCreateThumbnailFromImageIfAbsent: (id)kCFBooleanTrue,
        (id)kCGImageSourceCreateThumbnailFromImageAlways: (id)kCFBooleanTrue,
        (id)kCGImageSourceShouldCacheImmediately: (id)kCFBooleanTrue,
        (id)kCGImageSourceThumbnailMaxPixelSize: @(pixel)
    };
    CGImageRef cg = CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)options);
    UIImage *image = cg ? [UIImage imageWithCGImage:cg scale:screenScale orientation:UIImageOrientationUp] : [UIImage imageWithData:data];
    if (cg) CFRelease(cg);
    CFRelease(source);
    return image;
}

static void CalenorWbCoverApplyState(UIImageView *iv, NSString *state) {
    objc_setAssociatedObject(iv, @"wb_cover_state", state, OBJC_ASSOCIATION_COPY_NONATOMIC);
    CALayer *shimmer = objc_getAssociatedObject(iv, "wb_cover_shimmer");
    if (shimmer) { [shimmer removeFromSuperlayer]; objc_setAssociatedObject(iv, "wb_cover_shimmer", nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
    UIActivityIndicatorView *spinner = objc_getAssociatedObject(iv, "wb_cover_spinner");
    if (spinner) { [spinner removeFromSuperview]; objc_setAssociatedObject(iv, "wb_cover_spinner", nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
    BOOL padLandscape = [UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad &&
                         UIScreen.mainScreen.bounds.size.width > UIScreen.mainScreen.bounds.size.height;
    if ([state isEqualToString:@"loading"]) {
        iv.image = [UIImage systemImageNamed:@"music.note"];
        iv.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.35];
        iv.tintColor = CalenorTheme.tertiaryLabelColor;
        if (padLandscape && iv.bounds.size.width >= 40.0) {
            UIActivityIndicatorView *loading = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
            loading.color = [[CalenorTheme shared] accentColor];
            loading.translatesAutoresizingMaskIntoConstraints = NO;
            [iv addSubview:loading];
            [NSLayoutConstraint activateConstraints:@[
                [loading.trailingAnchor constraintEqualToAnchor:iv.trailingAnchor constant:-3.0],
                [loading.bottomAnchor constraintEqualToAnchor:iv.bottomAnchor constant:-3.0],
                [loading.widthAnchor constraintEqualToConstant:16],
                [loading.heightAnchor constraintEqualToConstant:16],
            ]];
            [loading startAnimating];
            objc_setAssociatedObject(iv, "wb_cover_spinner", loading, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    } else if ([state isEqualToString:@"failed"]) {
        iv.image = [UIImage systemImageNamed:@"music.note"];
        iv.backgroundColor = [UIColor colorWithWhite:0.92 alpha:0.55];
        iv.tintColor = CalenorTheme.secondaryLabelColor;
    } else if ([state isEqualToString:@"success"]) {
        // 成功态统一恢复浅底/中性 tint，避免复用自失败态时透出灰底。
        iv.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.35];
        iv.tintColor = CalenorTheme.tertiaryLabelColor;
    }
}

static void CalenorWbLoadImage(UIImageView *iv, NSString *url) {
    if (![url isKindOfClass:[NSString class]]) url = nil;
    if ([url hasPrefix:@"http://"]) url = [@"https://" stringByAppendingString:[url substringFromIndex:7]];
    static NSCache *cache = nil;
    static dispatch_queue_t decodeQueue = NULL;
    static NSURLSession *session = nil;
    static NSMutableDictionary<NSString *, NSDictionary *> *failures = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [[NSCache alloc] init]; cache.countLimit = 200; cache.totalCostLimit = 25 * 1024 * 1024; cache.delegate = [CalenorPerfLog shared];
        decodeQueue = dispatch_queue_create("com.calenor.cover.decode", DISPATCH_QUEUE_SERIAL);
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.timeoutIntervalForRequest = 15.0; cfg.timeoutIntervalForResource = 20.0; cfg.URLCache = nil;
        session = [NSURLSession sessionWithConfiguration:cfg];
        failures = [NSMutableDictionary dictionary];
    });
    NSNumber *generation = @(arc4random());
    __weak UIImageView *wiv = iv; // 不形成 task→block→iv→task 循环持有
    NSURLSessionDataTask *oldTask = objc_getAssociatedObject(iv, "wb_cover_task");
    // 同 URL 仍在下载：4Hz 播放通知/常驻页恢复不要取消重下；让原任务完成即可。
    if (url.length && oldTask.state == NSURLSessionTaskStateRunning &&
        [iv.accessibilityIdentifier isEqualToString:url]) return;
    [oldTask cancel];
    objc_setAssociatedObject(iv, "wb_cover_task", nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(iv, "wb_cover_generation", generation, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    iv.accessibilityIdentifier = url;
    NSString *successURL = objc_getAssociatedObject(iv, "wb_cover_success_url");
    if (url.length == 0) {
        objc_setAssociatedObject(iv, "wb_cover_success_url", nil, OBJC_ASSOCIATION_COPY_NONATOMIC);
        CalenorWbCoverApplyState(iv, @"success");
        iv.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.35];
        iv.tintColor = CalenorTheme.tertiaryLabelColor;
        iv.image = [UIImage systemImageNamed:@"music.note"];
        return;
    }
    if ([successURL isEqualToString:url] && iv.image != nil) { CalenorPerfRecordCacheEvent(YES, "cover"); return; }

    NSDictionary *failure = failures[url];
    NSTimeInterval failedAt = [failure[@"at"] doubleValue];
    NSInteger failureCount = [failure[@"count"] integerValue];
    if (failure && [[NSDate date] timeIntervalSince1970] - failedAt < 5.0 && failureCount >= 3) {
        CalenorWbCoverApplyState(iv, @"failed");
        return;
    }

    UIImage *hit = [cache objectForKey:url];
    if (hit) {
        CalenorPerfRecordCacheEvent(YES, "cover");
        objc_setAssociatedObject(iv, "wb_cover_success_url", url, OBJC_ASSOCIATION_COPY_NONATOMIC);
        CalenorWbCoverApplyState(iv, @"success");
        iv.image = hit;
        return;
    }
    CalenorPerfRecordCacheEvent(NO, "cover");
    CalenorWbCoverApplyState(iv, @"loading");
    // 解码尺寸跟随实际显示尺寸（旧实现固定 160pt：大网格/高分屏封面会先被缩小再放大，显示发糊）。
    CGFloat decodePoints = 160.0;
    CGFloat displayMax = MAX(iv.bounds.size.width, iv.bounds.size.height);
    if (isfinite(displayMax) && displayMax > 4.0) decodePoints = MIN(360.0, MAX(32.0, displayMax));
    NSURL *u = [NSURL URLWithString:url];
    if (!u) { CalenorWbCoverApplyState(iv, @"failed"); return; }
    NSURLRequest *request = [NSURLRequest requestWithURL:u cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:15.0];
    NSURLSessionDataTask *task = [session dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        @autoreleasepool {
            CalenorPerfRecordPoolDrain();
            BOOL permanent404 = ([response isKindOfClass:[NSHTTPURLResponse class]] && ((NSHTTPURLResponse *)response).statusCode == 404);
            if (!data || error) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    UIImageView *strongIV = wiv;
                    if (!strongIV) return; // 旧页面/单元格已销毁：不再回调
                    if (![objc_getAssociatedObject(strongIV, "wb_cover_generation") isEqual:generation]) return;
                    failures[url] = @{@"at": @([[NSDate date] timeIntervalSince1970]), @"count": @(failureCount + 1), @"permanent": @(permanent404)};
                    CalenorWbCoverApplyState(strongIV, @"failed");
                });
                return;
            }
            dispatch_async(decodeQueue, ^{
                if (!wiv) return; // 已离开当前页，省掉解码
                UIImage *img = CalenorWbDecodeThumbnail(data, decodePoints);
                dispatch_async(dispatch_get_main_queue(), ^{
                    UIImageView *strongIV = wiv;
                    if (!strongIV) return;
                    if (![objc_getAssociatedObject(strongIV, "wb_cover_generation") isEqual:generation]) return;
                    if (!img) {
                        failures[url] = @{@"at": @([[NSDate date] timeIntervalSince1970]), @"count": @(failureCount + 1), @"permanent": @(permanent404)};
                        CalenorWbCoverApplyState(strongIV, @"failed");
                        return;
                    }
                    size_t pw = CGImageGetWidth(img.CGImage), ph = CGImageGetHeight(img.CGImage);
                    double pixelBytes = (double)pw * (double)ph * 4.0;
                    NSUInteger cost = MIN((NSUInteger)pixelBytes, (NSUInteger)(25 * 1024 * 1024));
                    CalenorPerfRecordImageDecodeBytes(pixelBytes > 0 ? pixelBytes : (double)data.length);
                    [cache setObject:img forKey:url cost:cost];
                    [failures removeObjectForKey:url];
                    objc_setAssociatedObject(strongIV, "wb_cover_success_url", url, OBJC_ASSOCIATION_COPY_NONATOMIC);
                    CalenorWbCoverApplyState(strongIV, @"success");
                    strongIV.image = img;
                });
            });
        }
    }];
    objc_setAssociatedObject(iv, "wb_cover_task", task, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [task resume];
}

// A2：自管标签的非 Dango 歌曲行，layoutSubviews 按真实行高计算封面与两行文本，避免系统 subtitle cell 覆盖 frame。
@interface CalenorWbTrackCell : UITableViewCell
@property (nonatomic, strong, readonly) UIImageView *wbCover;
@property (nonatomic, strong, readonly) UILabel *wbTitle;
@property (nonatomic, strong, readonly) UILabel *wbSubtitle;
@property (nonatomic, strong, readonly) UILabel *wbDuration;
@end

@implementation CalenorWbTrackCell
- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
    self = [super initWithStyle:UITableViewCellStyleDefault reuseIdentifier:reuseIdentifier];
    if (!self) return nil;
    self.backgroundColor = UIColor.clearColor;
    self.selectionStyle = UITableViewCellSelectionStyleDefault;
    UIView *sel = [[UIView alloc] init];
    sel.backgroundColor = [[CalenorTheme shared] prefersGlassSelectionHighlight] ? [UIColor colorWithWhite:1.0 alpha:0.22] : [[CalenorTheme shared] accentSoftColor];
    sel.layer.cornerRadius = 10;
    sel.layer.masksToBounds = YES;
    self.selectedBackgroundView = sel;
    _wbCover = [[UIImageView alloc] init];
    _wbCover.contentMode = UIViewContentModeScaleAspectFill;
    _wbCover.clipsToBounds = YES;
    _wbCover.layer.cornerRadius = 10.0;
    if ([_wbCover.layer respondsToSelector:@selector(setCornerCurve:)]) _wbCover.layer.cornerCurve = kCACornerCurveContinuous;
    _wbCover.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.35];
    _wbCover.tintColor = CalenorTheme.tertiaryLabelColor;
    [self.contentView addSubview:_wbCover];
    _wbTitle = [[UILabel alloc] init];
    _wbTitle.textColor = CalenorTheme.labelColor;
    _wbTitle.numberOfLines = 1;
    _wbTitle.lineBreakMode = NSLineBreakByTruncatingTail;
    [self.contentView addSubview:_wbTitle];
    _wbSubtitle = [[UILabel alloc] init];
    _wbSubtitle.textColor = CalenorTheme.secondaryLabelColor;
    _wbSubtitle.numberOfLines = 1;
    _wbSubtitle.lineBreakMode = NSLineBreakByTruncatingTail;
    [self.contentView addSubview:_wbSubtitle];
    _wbDuration = [[UILabel alloc] init];
    _wbDuration.textColor = CalenorTheme.tertiaryLabelColor;
    _wbDuration.textAlignment = NSTextAlignmentRight;
    _wbDuration.numberOfLines = 1;
    [self.contentView addSubview:_wbDuration];
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat W = self.contentView.bounds.size.width;
    CGFloat rowH = self.contentView.bounds.size.height;
    if (W < 1.0 || rowH < 1.0) return;
    BOOL pad = ([UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad);
    CGFloat inset = 16.0;
    CGFloat maxCover = pad ? 64.0 : 48.0;
    CGFloat cover = MIN(MAX(24.0, rowH - 8.0), maxCover);
    cover = MIN(cover, MAX(1.0, rowH - 4.0));
    CGFloat coverX = inset;
    CGFloat coverY = (rowH - cover) / 2.0;
    _wbCover.frame = CGRectMake(coverX, coverY, cover, cover);
    CGFloat titleX = coverX + cover + 14.0;
    CGFloat durW = 56.0;
    CGFloat titleW = MAX(0.0, W - inset - durW - 8.0 - titleX);
    _wbDuration.frame = CGRectMake(W - inset - durW, (rowH - 20.0) / 2.0, durW, 20.0);
    CGFloat blockH = 40.0;
    CGFloat top = MAX(2.0, floor((rowH - blockH) / 2.0) + 3.0); // 歌名整体往下 3pt（收藏歌单详情可读性反馈）
    if (top + blockH > rowH - 2.0) top = MAX(2.0, rowH - blockH - 2.0);
    _wbTitle.frame = CGRectMake(titleX, top, titleW, 22.0);
    _wbSubtitle.frame = CGRectMake(titleX, top + 24.0, titleW, 16.0);
}
@end

#pragma mark - 工作台

typedef NS_ENUM(NSInteger, CalenorWbTab) {
    CalenorWbTabHome = 0, CalenorWbTabTop, CalenorWbTabHot, CalenorWbTabRecent,
    CalenorWbTabRadio, CalenorWbTabFM, CalenorWbTabRoam,          // v1.6.0：示例图原有入口补全
    CalenorWbTabAccount, CalenorWbTabFav, CalenorWbTabSettings,
    CalenorWbTabQueue // Dango：独立播放队列页（只查看 + 点歌播放）
};

@interface CalenorMusicWorkbench () <UITableViewDataSource, UITableViewDelegate, UITextFieldDelegate, UIScrollViewDelegate>
@property (nonatomic, strong) UIView *musicWindow;
@property (nonatomic, strong) UIView *sidebarPanel;
@property (nonatomic, strong) UIView *sidebarSearchBox;
@property (nonatomic, strong) UITextField *sidebarSearchField;
@property (nonatomic, strong) UILabel *sidebarPlaylistsTitle;
@property (nonatomic, strong) UIView *selectedPill;
@property (nonatomic, assign) BOOL usesDangoLayout;
@property (nonatomic, assign) BOOL lastDangoLayout;
@property (nonatomic, assign) BOOL hasRenderedPage;
@property (nonatomic, assign) CGFloat lastDangoContentWidth;
@property (nonatomic, assign) BOOL searchActive;
@property (nonatomic, strong) NSArray<NSString *> *recentSectionTitles;
@property (nonatomic, strong) NSArray<NSArray<NSDictionary *> *> *recentSections;
@property (nonatomic, assign) BOOL showingSearchHistory;
@property (nonatomic, assign) BOOL detailViewModeList;
@property (nonatomic, assign) BOOL wbLastNavNarrow;
@property (nonatomic, strong) NSArray *cachedHomePlaylists;
@property (nonatomic, assign) CFAbsoluteTime cachedHomeAt;
@property (nonatomic, strong) NSArray *cachedTopLists;
@property (nonatomic, assign) CFAbsoluteTime cachedTopAt;
@property (nonatomic, strong) UIView *cachedHomeHost;
@property (nonatomic, strong) UIView *cachedTopHost;
@property (nonatomic, assign) CGSize cachedHomeSize;
@property (nonatomic, assign) CGSize cachedTopSize;
@property (nonatomic, assign) CGSize lastNonDangoContentSize;
@property (nonatomic, assign) NSUInteger detailRequestSeq;
@property (nonatomic, assign) NSUInteger searchRequestSeq;
@property (nonatomic, assign) NSUInteger dataRequestSeq;
@property (nonatomic, assign) BOOL skipNextPageStash;
@property (nonatomic, assign) CFAbsoluteTime lastTabSwitchAt;
@property (nonatomic, assign) BOOL recentCoverFetching;
@property (nonatomic, assign) CalenorWbTab tabBeforeSettings;
@property (nonatomic, strong) NSDictionary *detailBeforeSettings;
@property (nonatomic, copy) NSString *searchBeforeSettings;
@property (nonatomic, copy) NSString *detailFilter;
@property (nonatomic, strong) NSArray<NSDictionary *> *allTracks;
@property (nonatomic, strong) NSArray<NSDictionary *> *mixedSearchItems;
@property (nonatomic, strong) UISegmentedControl *detailViewSwitch;
@property (nonatomic, strong) UITextField *detailFilterField;
@property (nonatomic, strong) UIScrollView *navScroll;
@property (nonatomic, strong) UIScrollView *playlistScroll;
@property (nonatomic, strong) UIScrollView *playScroll;
@property (nonatomic, strong) UIView *content;
@property (nonatomic, strong) CalenorLyricSettingsView *lyricsSettingsView; // P0-1：设置视图单例复用，避免反复进出重复建约束
@property (nonatomic, strong) UIScrollView *hudSettingsRight; // R96：设置页右侧滚动区引用，切分类时只重建右栏
@property (nonatomic, copy) NSArray<UIButton *> *hudCatButtons;
@property (nonatomic, strong) UIView *playerBar;
@property (nonatomic, assign) CalenorWbTab tab;
@property (nonatomic, assign) long long lastRecentTrackId; // v1.9.2.2：最近播放换歌才写盘（去 1Hz 重复）
@property (nonatomic, assign) long long lastListedTrackId; // v1.9.2.2：列表高亮换歌才 reloadData（去 1Hz 全表重载）
@property (nonatomic, assign) CalenorPlaybackState lastListedPlaybackState;
@property (nonatomic, strong, nullable) NSDictionary *detail;      // 打开中的歌单（详情模式）
@property (nonatomic, copy) NSArray<NSDictionary *> *accountLists; // 登录后缓存，账号/收藏分半
// 播放条控件
@property (nonatomic, strong) UIImageView *pbCover;
@property (nonatomic, strong) UILabel *pbTitle;
@property (nonatomic, strong) UILabel *pbArtist;
@property (nonatomic, strong) UILabel *pbLyric;
@property (nonatomic, strong) UIButton *pbPlayBtn;
@property (nonatomic, strong) UISlider *pbSlider;
@property (nonatomic, strong) UILabel *pbTime;
@property (nonatomic, strong) UILabel *pbTotalTime;
@property (nonatomic, strong) UIButton *pbHeartBtn;
@property (nonatomic, strong) UIButton *pbAddBtn;
@property (nonatomic, strong) UISlider *pbVolume;
@property (nonatomic, strong) UIButton *pbQueueBtn;
@property (nonatomic, strong) UIButton *pbMoreBtn;
@property (nonatomic, strong) UIView *pbMorePanel;
@property (nonatomic, strong) UIView *pbMoreContent;
@property (nonatomic, assign) NSInteger pbMoreTab;
@property (nonatomic, assign) BOOL pbSeeking;
// [r12-perf] 播放条时间/进度秒级去重：4Hz 通知里旧实现每次都拼两个字符串并 setText，
// 还会无条件给 UISlider 赋 maximumValue/value（触发图层重排）。
@property (nonatomic, assign) NSInteger pbLastSec;
@property (nonatomic, assign) NSInteger pbLastTotSec;
// 歌曲列表（详情/搜索/最近播放复用）
@property (nonatomic, strong) UITableView *trackTable;
@property (nonatomic, copy) NSArray<NSDictionary *> *tracks;
@property (nonatomic, copy, nullable) NSString *tracksTitle; // 列表来源名（播放队列标题）
// v1.6.1 修复：CalenorConsoleUI 以 10×10 初始 frame 创建本视图，真实尺寸由 autoresizing 拉伸得到；
// 旧版在 init 里就构建导航/内容/播放条内部布局 → 全部按 10pt 宽计算，真机上搜索框负宽、播放条控件错乱。
@property (nonatomic, assign) BOOL didInitialBuild;
// v1.7.0：HUD 设置页状态（图3 布局：左分类 / 右设置项 + 搜索）
@property (nonatomic, assign) NSInteger hudCat;        // 0=歌词显示 1=灵动岛
@property (nonatomic, assign) BOOL hudSplitLayout;
@property (nonatomic, assign) BOOL hudDetailOpen;
@property (nonatomic, assign) BOOL hudPresentation;
@property (nonatomic, assign) BOOL pendingHudPresentation;
@property (nonatomic, copy, nullable) NSString *hudSearch; // 设置项搜索过滤词
// r13：搜索三分栏（歌曲 / 歌手 / 歌单）。旧版只有歌曲 + 一条容易被忽略的歌单胶囊条。
@property (nonatomic, copy) NSArray<NSDictionary *> *searchSongs;
@property (nonatomic, copy) NSArray<NSDictionary *> *searchArtists;
@property (nonatomic, copy, nullable) NSArray<NSDictionary *> *searchPlaylists;
@property (nonatomic, copy, nullable) NSString *searchKeyword;
@property (nonatomic, assign) NSInteger searchScope;    // 0=歌曲 1=歌手 2=歌单
@property (nonatomic, assign) NSInteger searchPending;  // 未返回的请求数（用来显示“搜索中…”）
@property (nonatomic, strong, nullable) UISegmentedControl *searchSeg;
- (CGFloat)wbDangoListBottomInset;
@end

@implementation CalenorMusicWorkbench

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.backgroundColor = UIColor.clearColor;
    _tab = CalenorWbTabHome;
    _hudCat = 0; // 双栏默认打开歌词，与侧栏选中态一致
    _detailViewModeList = YES;
    _detailFilter = @"";
    _tabBeforeSettings = CalenorWbTabHome;
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(wbMemoryWarning:)
                                                 name:UIApplicationDidReceiveMemoryWarningNotification object:nil];

    _navScroll = [[UIScrollView alloc] init];
    _navScroll.showsVerticalScrollIndicator = NO;
    [self addSubview:_navScroll];

    _content = [[UIView alloc] init];
    _content.clipsToBounds = YES;
    [self addSubview:_content];

    [self buildPlayerBar];
    [self addSubview:_playerBar];

    // v1.6.1：初始内容（导航/首页/账号预拉）延迟到首次真实 layoutSubviews 再构建（见 layoutSubviews），
    // 保证所有内部布局按真实屏宽计算；本类 autoresizing 拉到全尺寸后自动触发一次 layoutSubviews。

    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(onPlaybackChanged:)
                                                 name:CalenorPlaybackStoreDidChangeNotification object:nil];
    // R47：不再监听歌词字体通知——面板字体固定系统字体，歌词字体只作用于 2D/3D 歌词与预览。
    return self;
}

- (void)dealloc { [[NSNotificationCenter defaultCenter] removeObserver:self]; }

- (CGFloat)wbFontWeight:(UIFont *)font {
    NSDictionary *traits = font.fontDescriptor.fontAttributes[UIFontDescriptorTraitsAttribute];
    NSNumber *weight = traits[UIFontWeightTrait];
    return weight ? weight.doubleValue : UIFontWeightRegular;
}

- (void)applyDangoFontsToView:(UIView *)view {
    if (!view) return;
    if ([view isKindOfClass:[UILabel class]]) {
        UILabel *label = (UILabel *)view;
        if (label.attributedText.length == 0) {
            BOOL mono = (label.tag == 0x8101 || label.tag == 0x8104 || label.tag == 0x7724 || label.tag == 0x7725);
            CGFloat weight = [self wbFontWeight:label.font];
            if (!mono && label.font.pointSize >= 20.0 && weight >= UIFontWeightBold) weight = UIFontWeightSemibold;
            UIFont *font = mono ? CalenorWbMonoUIFont(label.font.pointSize, weight)
                                : CalenorWbUIFont(label.font.pointSize, weight);
            label.font = label.adjustsFontForContentSizeCategory ? [[UIFontMetrics defaultMetrics] scaledFontForFont:font] : font;
        }
    } else if ([view isKindOfClass:[UIButton class]]) {
        UIButton *button = (UIButton *)view;
        if (button.titleLabel.font) {
            UIFont *font = CalenorWbUIFont(button.titleLabel.font.pointSize, [self wbFontWeight:button.titleLabel.font]);
            button.titleLabel.font = button.titleLabel.adjustsFontForContentSizeCategory ? [[UIFontMetrics defaultMetrics] scaledFontForFont:font] : font;
        }
    } else if ([view isKindOfClass:[UITextField class]]) {
        UITextField *field = (UITextField *)view;
        UIFont *font = CalenorWbUIFont(field.font.pointSize, [self wbFontWeight:field.font]);
        field.font = field.adjustsFontForContentSizeCategory ? [[UIFontMetrics defaultMetrics] scaledFontForFont:font] : font;
    } else if ([view isKindOfClass:[UISegmentedControl class]]) {
        UISegmentedControl *seg = (UISegmentedControl *)view;
        UIFont *font = CalenorWbUIFont(11, UIFontWeightRegular);
        [seg setTitleTextAttributes:@{NSFontAttributeName: font} forState:UIControlStateNormal];
        [seg setTitleTextAttributes:@{NSFontAttributeName: font} forState:UIControlStateSelected];
    }
    for (UIView *subview in view.subviews) [self applyDangoFontsToView:subview];
}

// 仅 iPad 横屏走 Dango 音乐面板；W>=480 强制 Dango，<480 才安全回退。
- (BOOL)dangoLayoutActive {
    return [UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad &&
           self.bounds.size.width >= 480.0 && self.bounds.size.width > self.bounds.size.height;
}

- (void)resetLayoutForModeChange {
    if (!_didInitialBuild) return;
    [self dismissMorePanel];
    [_musicWindow removeFromSuperview];
    [_navScroll removeFromSuperview];
    [_content removeFromSuperview];
    [_playerBar removeFromSuperview];
    [self addSubview:_navScroll];
    [self addSubview:_content];
    [self addSubview:_playerBar];
    _musicWindow = nil;
    _sidebarPanel = nil;
    _sidebarSearchBox = nil;
    _sidebarSearchField = nil;
    _sidebarPlaylistsTitle = nil;
    _selectedPill = nil;
    _detailViewSwitch = nil;
    _detailFilterField = nil;
    _didInitialBuild = NO;
    _hasRenderedPage = NO;
    self.lastNonDangoContentSize = CGSizeZero;
    [self invalidateCachedPages];
    [self.lyricsSettingsView detachFromSuperview]; // P0-1 第二轮：模式切换拆壳前先解挂复用设置视图
    [_navScroll.subviews makeObjectsPerformSelector:@selector(removeFromSuperview)];
    [_content.subviews makeObjectsPerformSelector:@selector(removeFromSuperview)];
}

- (void)layoutDangoShell {
    if (!_musicWindow) {
        _musicWindow = [[UIView alloc] initWithFrame:CGRectZero];
        _musicWindow.layer.cornerRadius = 30.0;
        _musicWindow.layer.masksToBounds = NO;
        [self addSubview:_musicWindow];

        _sidebarPanel = [[UIView alloc] initWithFrame:CGRectZero];
        _sidebarPanel.layer.cornerRadius = 22.0;
        _sidebarPanel.layer.masksToBounds = YES;
        [_musicWindow addSubview:_sidebarPanel];

        _selectedPill = [[UIView alloc] initWithFrame:CGRectZero];
        _selectedPill.layer.cornerRadius = 12.0;
        _selectedPill.backgroundColor = [[CalenorTheme shared] prefersGlassSelectionHighlight] ? [UIColor colorWithWhite:1.0 alpha:0.22] : [[CalenorTheme shared] accentSoftColor];
        _selectedPill.userInteractionEnabled = NO;
        [_sidebarPanel addSubview:_selectedPill];
        [_sidebarPanel addSubview:_navScroll];

        [_musicWindow addSubview:_content];
        [_musicWindow addSubview:_playerBar];
        // 外层窗口 frame/圆角/阴影/打开动画由 CalenorMenuPanel 与 CalenorTheme 统一拥有，
        // 黑胶页和 HUD 设置复用同一 frame；这里只做内容根容器，避免重复玻璃与二次留白。
        _musicWindow.backgroundColor = UIColor.clearColor;
        // R73：侧栏/底栏恢复原生液态玻璃，与设置区块/HUD 设置统一（用户要求同质化）。
        [[CalenorTheme shared] applyGlassToPanel:_sidebarPanel material:CalenorThemeMaterialSidebar];
        [[CalenorTheme shared] applyGlassToPanel:_playerBar material:CalenorThemeMaterialBar];
    }
    _musicWindow.frame = self.bounds;
    CGFloat winW = _musicWindow.bounds.size.width, winH = _musicWindow.bounds.size.height;
    BOOL settingsPage = (_tab == CalenorWbTabSettings);
    CGFloat sideW = settingsPage ? 176.0 : CalenorWbDangoSidebarWidth;
    _sidebarPanel.frame = CGRectMake(10, 10, sideW, winH - 20);
    // R32 C1：构建指纹页脚小字（低 alpha · 8pt），常驻侧栏底部，截图即可确认设备实际加载的 dylib。
    UILabel *fpLabel = [_sidebarPanel viewWithTag:0xD006];
    if (!fpLabel) {
        fpLabel = [[UILabel alloc] init];
        fpLabel.tag = 0xD006;
        fpLabel.text = @"R121·REVIEW";
        fpLabel.font = [UIFont systemFontOfSize:8.0 weight:UIFontWeightRegular];
        fpLabel.textColor = [CalenorTheme.secondaryLabelColor colorWithAlphaComponent:0.5];
        fpLabel.textAlignment = NSTextAlignmentCenter;
        [_sidebarPanel addSubview:fpLabel];
    }
    fpLabel.frame = CGRectMake(8.0, _sidebarPanel.bounds.size.height - 20.0, sideW - 16.0, 14.0);
    // R26 A1：设置页不渲染主音乐侧栏（Calenor Music / 主页 / 排行榜 … 那一整条），
    // 不保留占位或空白条；内容区占满窗口宽度。侧栏本体在其他页照常显示。
    _sidebarPanel.hidden = settingsPage;
    CGFloat contentX = settingsPage ? 10.0 : 10.0 + sideW + 18.0;
    _content.frame = CGRectMake(contentX, 24, winW - contentX - 24, winH - 24);
    _playerBar.frame = CGRectMake(contentX, winH - CalenorWbDangoBarHeight - 18.0, winW - contentX - 22.0, CalenorWbDangoBarHeight);
    _playerBar.hidden = (_tab == CalenorWbTabSettings);
    [[CalenorTheme shared] refreshChromeForPanel:_sidebarPanel];
    [[CalenorTheme shared] refreshChromeForPanel:_playerBar];
}

- (void)relayoutDangoContentIfNeeded {
    CGFloat width = _content.bounds.size.width;
    if (_lastDangoContentWidth == 0.0) { _lastDangoContentWidth = width; return; }
    if (fabs(width - _lastDangoContentWidth) < 1.0) return;
    _lastDangoContentWidth = width;
    if (self.detail) { [self buildDangoDetail]; return; }
    if (self.searchActive) { [self buildSearchShell]; return; }
    if (self.showingSearchHistory) { [self showSearchHistoryPage]; return; }
    if (_tab == CalenorWbTabSettings) { [self clearContent]; [self buildSettings]; return; }
    if (_tab == CalenorWbTabTop) {
        UIScrollView *list = (UIScrollView *)[_content viewWithTag:701];
        NSArray *items = objc_getAssociatedObject(list, "wb_top_items");
        if (list && items) [self layoutDangoTopList:items in:list];
        return;
    }
    if (_tab == CalenorWbTabHot) { [self clearContent]; [self buildHot]; return; }
    if (_tab == CalenorWbTabRadio) { [self clearContent]; [self buildRadio]; return; }
    if (_tab == CalenorWbTabFM) { [self clearContent]; [self buildFM]; return; }
    if (_tab == CalenorWbTabRoam) { [self clearContent]; [self buildRoam]; return; }
    if (_tab == CalenorWbTabQueue) { [self clearContent]; [self buildQueue]; return; }
    UIScrollView *grid = (UIScrollView *)[_content viewWithTag:700];
    if (grid) {
        NSArray *items = objc_getAssociatedObject(grid, "wb_grid_items");
        NSString *action = objc_getAssociatedObject(grid, "wb_grid_tap");
        if (items && action) {
            [grid.subviews makeObjectsPerformSelector:@selector(removeFromSuperview)];
            [self layoutGrid:items in:grid tapAction:NSSelectorFromString(action)];
        }
    }
    CalenorPanelPerfScopeEnter(CalenorPanelPerfTagReloadData);
    [self.trackTable reloadData];
    CalenorPanelPerfScopeExit(CalenorPanelPerfTagReloadData);
}

- (void)restoreLastDangoPage {
    NSString *page = [CalenorTheme shared].musicLastPage ?: @"";
    if ([page hasPrefix:@"playlist:"]) {
        long long pid = [[page substringFromIndex:[@"playlist:" length]] longLongValue];
        if (pid > 0) { [self openPlaylist:pid fallbackName:@"歌单"]; return; }
    }
    if ([page hasPrefix:@"search:"]) {
        NSString *encoded = [page substringFromIndex:[@"search:" length]];
        NSString *keyword = [encoded stringByRemovingPercentEncoding] ?: @"";
        if (keyword.length) {
            if (_sidebarSearchField) _sidebarSearchField.text = keyword;
            [self runSearch:keyword];
            return;
        }
    }
    if ([page isEqualToString:@"history"]) { [self showSearchHistoryPage]; return; }
    NSInteger savedTab = CalenorWbTabHome;
    if ([page hasPrefix:@"tab:"]) savedTab = [[page substringFromIndex:4] integerValue];
    if (savedTab < CalenorWbTabHome || savedTab > CalenorWbTabQueue) savedTab = CalenorWbTabHome;
    [self showTab:(CalenorWbTab)savedTab];
}

- (void)presentHudSettings {
    self.hudPresentation = YES;
    self.pendingHudPresentation = YES;
    _tabBeforeSettings = _tab;
    _playerBar.hidden = YES;
    if (_didInitialBuild) {
        self.pendingHudPresentation = NO;
        [self showTab:CalenorWbTabSettings];
        [self setNeedsLayout];
    } else {
        [self setNeedsLayout];
    }
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat W = self.bounds.size.width, H = self.bounds.size.height;
    BOOL dango = [self dangoLayoutActive];
    if (dango != _lastDangoLayout) {
        [self resetLayoutForModeChange];
        _lastDangoLayout = dango;
    }
    _usesDangoLayout = dango;
    if (dango) {
        [self layoutDangoShell];
        [self relayoutDangoContentIfNeeded];
        if (!_didInitialBuild && W > 100.0 && H > 100.0) {
            _didInitialBuild = YES;
            [self buildNav];
            if (self.pendingHudPresentation) {
                self.pendingHudPresentation = NO;
                [self showTab:CalenorWbTabSettings];
            } else {
                [self restoreLastDangoPage];
            }
            if ([CalenorMusicAuth shared].hasSession) {
                __weak typeof(self) wself = self;
                [[CalenorNemApi shared] userPlaylists:^(id result, NSError *error) {
                    __strong typeof(wself) self = wself;
                    if (!self || ![result isKindOfClass:[NSArray class]]) return;
                    self.accountLists = result;
                    [self buildNav];
                }];
            }
        } else {
            [self layoutNavItems];
        }
        [self layoutPlayerBarControls];
        return;
    }
    // 手机（含横屏宽 >700）永远使用窄图标栏 + 56pt 底栏；只有 iPad 宽屏才用 180–200pt 文字导航。
    // 旧实现仅按 W>=700 判定 regular，导致 iPhone 横屏被当成平板：左栏 180pt、底栏只有 ~39pt，
    // 播放条控件按 56pt 排布而被裁掉一半。
    BOOL phone = ([UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPhone);
    BOOL regular = (!phone && W >= 700.0);
    CGFloat navW = phone ? 58.0 : (regular ? MAX(180.0, MIN(200.0, W * 0.18)) : MAX(64.0, MIN(112.0, W * 0.14)));
    CGFloat barH = phone ? 56.0 : (regular ? MAX(56.0, MIN(64.0, H * 0.10)) : 56.0);
    // v1.7.0 修复（v1.6.1 时序 bug）：必须先把三个区域拉到真实尺寸，再懒构建内容——
    // 否则 buildHome/buildNav 按旧的 10pt bounds 计算，首页网格高度为负 → 真机“没有播放入口”。
    _navScroll.frame = CGRectMake(0, 0, navW, H - barH);
    _content.frame = CGRectMake(navW + 1, 0, W - navW - 1, H - barH);
    _playerBar.frame = CGRectMake(0, H - barH, W, barH);
    CGSize curContentSize = _content.bounds.size;
    if (_didInitialBuild && !CGSizeEqualToSize(self.lastNonDangoContentSize, curContentSize)) {
        BOOL needsRebuild = (self.tab == CalenorWbTabHome || self.tab == CalenorWbTabTop) && !self.detail &&
                            !self.searchActive && self.searchKeyword.length == 0 && !self.showingSearchHistory;
        self.lastNonDangoContentSize = curContentSize;
        if (needsRebuild) {
            [self invalidateCachedPages];
            self.skipNextPageStash = YES;
            [self showTab:self.tab];
            return;
        }
        [self invalidateCachedPages];
    } else if (!_didInitialBuild) {
        self.lastNonDangoContentSize = curContentSize;
    }
    BOOL splitHUD = (!phone && CGRectGetWidth(_content.bounds) >= 560.0 && CGRectGetHeight(_content.bounds) >= 360.0);
    if (_didInitialBuild && _tab == CalenorWbTabSettings && _hudSplitLayout != splitHUD) {
        BOOL returnToDetail = _hudSplitLayout || _hudDetailOpen;
        _hudSplitLayout = splitHUD;
        if (!splitHUD && returnToDetail) {
            if (_hudCat == 0) [self openLyricsSettings];
            else [self openIslandSettings];
        } else {
            [self clearContent];
            [self buildSettings];
        }
    }
    // 导航窄/宽档变化（旋转/分屏）时重建导航按钮，避免宽文字按钮塞进窄图标栏或反之。
    BOOL navNarrowNow = (navW < 100.0);
    if (_didInitialBuild && _wbLastNavNarrow != navNarrowNow) {
        _wbLastNavNarrow = navNarrowNow;
        [self buildNav];
    } else if (!_didInitialBuild) {
        _wbLastNavNarrow = navNarrowNow;
    }
    // v1.6.1：CalenorConsoleUI 以 10×10 创建本视图，真实尺寸到位后才首次构建（详见 didInitialBuild 注释）
    if (!_didInitialBuild && W > 100.0 && H > 100.0) {
        _didInitialBuild = YES;
        // v1.8.0：右上角「←」回退按钮删除——返回键由主面板标题栏接管（音乐整页唯一出口）
        [self buildNav];
        [self showTab:CalenorWbTabHome];
        // 登录后预拉账号歌单；冷启有凭证先做真实验证（M1 原行为保留）
        if ([CalenorMusicAuth shared].hasSession) {
            __weak typeof(self) wself = self;
            void (^fetch)(void) = ^{
                [[CalenorNemApi shared] userPlaylists:^(id result, NSError *error) {
                    __strong typeof(wself) self = wself;
                    if (!self || ![result isKindOfClass:[NSArray class]]) return;
                    self.accountLists = result;
                    [self buildNav];
                }];
            };
            if (![CalenorMusicAuth shared].verifiedThisLaunch) {
                [[CalenorMusicAuth shared] refreshAccountInfo:^(__unused BOOL ok) {
                    __strong typeof(wself) self = wself;
                    if (!self) return;
                    [self buildNav];
                    fetch();
                }];
            } else {
                fetch();
            }
        }
    }
    [self layoutPlayerBarControls]; // 播放条控件随真实宽度重排（iPhone 窄屏隐藏歌词/进度）
    // nav 子项随宽度重排
    [self layoutNavItems];
}

// v1.7.0 曾在工作台右上角放「←」；v1.8.0 音乐页独立整页后删除（返回键在主面板标题栏）。
- (void)backToConsoleTapped {
    if (self.onBackToConsole) self.onBackToConsole();
}

#pragma mark - 左导航（示例图：主页/排行榜/热搜/最近播放 + 账号歌单/收藏歌单 + 底部账号区）

static NSString *const kCalenorWbNavTag = @"nav";

- (NSArray<NSDictionary *> *)navSpec {
    return @[ // 顺序对齐示例图：主页/排行榜/热搜/最近播放/电台·播客/私人FM/私人漫游/账号歌单/收藏歌单
        @{@"t": @"主页",     @"i": @"house",            @"tab": @(CalenorWbTabHome)},
        @{@"t": @"排行榜",   @"i": @"chart.bar",         @"tab": @(CalenorWbTabTop)},
        @{@"t": @"主页热搜", @"i": @"flame",             @"tab": @(CalenorWbTabHot)}, // v1.9.0：热搜→主页热搜（对齐网易云侧栏）
        @{@"t": @"最近播放", @"i": @"clock",             @"tab": @(CalenorWbTabRecent)},
        @{@"t": @"电台·播客", @"i": @"dot.radiowaves.left.and.right", @"tab": @(CalenorWbTabRadio)},
        @{@"t": @"私人FM",   @"i": @"radio",             @"tab": @(CalenorWbTabFM)},
        @{@"t": @"私人漫游", @"i": @"safari",            @"tab": @(CalenorWbTabRoam)},
        @{@"t": @"账号歌单", @"i": @"person.crop.square", @"tab": @(CalenorWbTabAccount)},
        @{@"t": @"收藏歌单", @"i": @"heart",             @"tab": @(CalenorWbTabFav)},
        // v1.7.0：「HUD 设置」移出列表——按用户要求放到左下角独立入口（buildNav 底部）
    ];
}

- (NSArray<NSDictionary *> *)dangoNavSpec {
    return @[
        @{@"t": @"主页",       @"tab": @(CalenorWbTabHome)},
        @{@"t": @"排行榜",     @"tab": @(CalenorWbTabTop)},
        @{@"t": @"最近播放",   @"tab": @(CalenorWbTabRecent)},
    ];
}

- (NSArray<NSDictionary *> *)dangoExtraNavSpec {
    return @[
        @{@"t": @"热门",       @"tab": @(CalenorWbTabHot)},
        @{@"t": @"电台",       @"tab": @(CalenorWbTabRadio)},
        @{@"t": @"私人FM",     @"tab": @(CalenorWbTabFM)},
        @{@"t": @"漫游",       @"tab": @(CalenorWbTabRoam)},
    ];
}

- (NSArray<NSString *> *)dangoPlaceholderNavTitles {
    return @[@"一起听歌", @"云盘", @"播客"];
}

- (void)buildDangoNav {
    for (UIView *v in [_sidebarPanel.subviews copy]) {
        if (v != _navScroll && v != _selectedPill) [v removeFromSuperview];
    }
    _navScroll.delegate = self;
    _navScroll.showsVerticalScrollIndicator = YES;
    _navScroll.alwaysBounceVertical = YES;
    _playlistScroll = [[UIScrollView alloc] initWithFrame:CGRectZero];
    _playlistScroll.delegate = self;
    _playlistScroll.showsVerticalScrollIndicator = YES;
    _playlistScroll.alwaysBounceVertical = YES;
    [_sidebarPanel addSubview:_playlistScroll];
    _playScroll = [[UIScrollView alloc] initWithFrame:CGRectZero];
    _playScroll.delegate = self;
    _playScroll.showsVerticalScrollIndicator = NO;
    _playScroll.alwaysBounceVertical = YES;
    [_sidebarPanel addSubview:_playScroll];
    _sidebarSearchBox = [[UIView alloc] initWithFrame:CGRectZero];
    _sidebarSearchBox.layer.cornerRadius = 10.0;
    _sidebarSearchBox.layer.masksToBounds = YES;
    // P1-2：搜索栏不再写死白 α0.42 高透块，同步设置块液态玻璃（磨砂度仅比主面板厚一点点）。
    [CalenorTheme applySettingsBlockStyle:_sidebarSearchBox];
    [_sidebarPanel addSubview:_sidebarSearchBox];

    UIImageView *mag = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"magnifyingglass"]];
    mag.tintColor = CalenorTheme.tertiaryLabelColor;
    mag.frame = CGRectMake(10, 8, 16, 16);
    mag.userInteractionEnabled = NO;
    [_sidebarSearchBox addSubview:mag];

    _sidebarSearchField = [[UITextField alloc] initWithFrame:CGRectZero];
    _sidebarSearchField.font = CalenorWbUIFont(12.0, UIFontWeightRegular);
    _sidebarSearchField.textColor = CalenorTheme.labelColor;
    _sidebarSearchField.placeholder = @"搜索歌曲、歌手、歌单";
    _sidebarSearchField.tintColor = [[CalenorTheme shared] accentColor];
    _sidebarSearchField.returnKeyType = UIReturnKeySearch;
    _sidebarSearchField.delegate = self;
    _sidebarSearchField.rightViewMode = UITextFieldViewModeAlways;
    UIView *searchTools = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 64, 30)];
    UIButton *historyBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    historyBtn.frame = CGRectMake(0, 0, 30, 30);
    [historyBtn setImage:[UIImage systemImageNamed:@"clock"] forState:UIControlStateNormal];
    historyBtn.tintColor = CalenorTheme.secondaryLabelColor;
    [historyBtn addTarget:self action:@selector(showHistoryTapped) forControlEvents:UIControlEventTouchUpInside];
    [searchTools addSubview:historyBtn];
    UIButton *searchBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    searchBtn.frame = CGRectMake(34, 0, 30, 30);
    [searchBtn setImage:[UIImage systemImageNamed:@"arrow.right"] forState:UIControlStateNormal];
    searchBtn.tintColor = [[CalenorTheme shared] accentColor];
    [searchBtn addTarget:self action:@selector(sidebarSearchTapped) forControlEvents:UIControlEventTouchUpInside];
    [searchTools addSubview:searchBtn];
    _sidebarSearchField.rightView = searchTools;
    [_sidebarSearchBox addSubview:_sidebarSearchField];

    UILabel *sidebarTitle = [[UILabel alloc] initWithFrame:CGRectZero];
    sidebarTitle.text = @"Calenor Music";
    sidebarTitle.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    sidebarTitle.textColor = CalenorTheme.labelColor;
    sidebarTitle.tag = 0xD005;
    [_sidebarPanel addSubview:sidebarTitle];

    UILabel *discover = [[UILabel alloc] initWithFrame:CGRectZero];
    discover.text = @"发现音乐";
    discover.font = [UIFont systemFontOfSize:10 weight:UIFontWeightSemibold];
    discover.textColor = CalenorTheme.tertiaryLabelColor;
    discover.tag = 0xD001;
    [_sidebarPanel addSubview:discover];

    [_navScroll.subviews makeObjectsPerformSelector:@selector(removeFromSuperview)];
    CGFloat y = 0.0;
    for (NSDictionary *spec in [self dangoNavSpec]) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
        b.tag = [spec[@"tab"] integerValue] + 100;
        b.frame = CGRectMake(12, y, CalenorWbDangoSidebarWidth - 24.0, 30);
        [b setTitle:spec[@"t"] forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightMedium];
        b.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        b.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
        b.contentEdgeInsets = UIEdgeInsetsMake(12, 0, 0, 0);
        [b setTitleColor:CalenorTheme.labelColor forState:UIControlStateNormal];
        [b addTarget:self action:@selector(navTapped:) forControlEvents:UIControlEventTouchUpInside];
        [_navScroll addSubview:b];
        y += 32.0;
    }

    UILabel *playTitle = [[UILabel alloc] initWithFrame:CGRectZero];
    playTitle.text = @"播放";
    playTitle.font = [UIFont systemFontOfSize:10 weight:UIFontWeightSemibold];
    playTitle.textColor = CalenorTheme.tertiaryLabelColor;
    playTitle.tag = 0xD004;
    [_sidebarPanel addSubview:playTitle];

    [_playScroll.subviews makeObjectsPerformSelector:@selector(removeFromSuperview)];
    UIButton *queueRow = [UIButton buttonWithType:UIButtonTypeCustom];
    queueRow.tag = CalenorWbTabQueue + 100;
    queueRow.frame = CGRectMake(12, 0, CalenorWbDangoSidebarWidth - 24.0, 30);
    [queueRow setTitle:@"播放队列" forState:UIControlStateNormal];
    queueRow.titleLabel.font = CalenorWbUIFont(12, UIFontWeightMedium);
    queueRow.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    queueRow.contentEdgeInsets = UIEdgeInsetsMake(12, 0, 0, 0);
    [queueRow setTitleColor:CalenorTheme.labelColor forState:UIControlStateNormal];
    [queueRow addTarget:self action:@selector(navTapped:) forControlEvents:UIControlEventTouchUpInside];
    [_playScroll addSubview:queueRow];
    _playScroll.contentSize = CGSizeMake(CalenorWbDangoSidebarWidth - 24.0, 32.0);

    _sidebarPlaylistsTitle = [[UILabel alloc] initWithFrame:CGRectZero];
    _sidebarPlaylistsTitle.text = @"我的歌单";
    _sidebarPlaylistsTitle.font = [UIFont systemFontOfSize:10 weight:UIFontWeightSemibold];
    _sidebarPlaylistsTitle.textColor = CalenorTheme.tertiaryLabelColor;
    _sidebarPlaylistsTitle.tag = 0xD002;
    [_sidebarPanel addSubview:_sidebarPlaylistsTitle];

    [_playlistScroll.subviews makeObjectsPerformSelector:@selector(removeFromSuperview)];
    CGFloat py = 0.0;
    NSArray *libraryEntries = @[
        @{@"t": @"账号歌单", @"tab": @(CalenorWbTabAccount)},
        @{@"t": @"收藏歌单", @"tab": @(CalenorWbTabFav)},
    ];
    for (NSDictionary *entry in libraryEntries) {
        UIButton *row = [UIButton buttonWithType:UIButtonTypeCustom];
        row.tag = [entry[@"tab"] integerValue] + 100;
        row.frame = CGRectMake(12, py, CalenorWbDangoSidebarWidth - 24.0, 30);
        [row setTitle:entry[@"t"] forState:UIControlStateNormal];
        row.titleLabel.font = CalenorWbUIFont(12, UIFontWeightMedium);
        row.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
        row.contentEdgeInsets = UIEdgeInsetsMake(12, 0, 0, 0);
        [row setTitleColor:CalenorTheme.labelColor forState:UIControlStateNormal];
        [row addTarget:self action:@selector(navTapped:) forControlEvents:UIControlEventTouchUpInside];
        [_playlistScroll addSubview:row];
        py += 32.0;
    }

    NSArray *lists = self.accountLists ?: @[];
    CalenorMusicAuth *authForNav = [CalenorMusicAuth shared];
    for (NSDictionary *pl in lists) {
        UIButton *row = [UIButton buttonWithType:UIButtonTypeCustom];
        row.frame = CGRectMake(12, py, CalenorWbDangoSidebarWidth - 24.0, 28);
        row.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
        row.contentEdgeInsets = UIEdgeInsetsMake(34, 0, 0, 0);
        row.titleLabel.font = CalenorWbUIFont(11.5, UIFontWeightRegular);
        row.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        [row setTitle:([pl[@"name"] isKindOfClass:[NSString class]] ? pl[@"name"] : @"歌单") forState:UIControlStateNormal];
        [row setTitleColor:CalenorTheme.labelColor forState:UIControlStateNormal];
        UIImageView *thumb = [[UIImageView alloc] initWithFrame:CGRectMake(10, 6, CalenorWbDangoPlaylistThumb, CalenorWbDangoPlaylistThumb)];
        thumb.contentMode = UIViewContentModeScaleAspectFill;
        thumb.layer.cornerRadius = 4;
        thumb.layer.masksToBounds = YES;
        thumb.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.35];
        thumb.tintColor = CalenorTheme.tertiaryLabelColor;
        NSString *pic = [pl[@"picUrl"] isKindOfClass:[NSString class]] ? pl[@"picUrl"] : nil;
        NSInteger thumbReq = (NSInteger)ceil(CalenorWbDangoPlaylistThumb * MAX(1.0, UIScreen.mainScreen.scale));
        thumbReq = MAX(64, MIN(160, thumbReq));
        CalenorWbLoadImage(thumb, pic.length ? CalenorWbCoverVariant(pic, thumbReq) : nil);
        [row addSubview:thumb];
        objc_setAssociatedObject(row, "wb_sidebar_playlist", pl, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [row addTarget:self action:@selector(sidebarPlaylistTapped:) forControlEvents:UIControlEventTouchUpInside];
        [_playlistScroll addSubview:row];
        py += 30.0;
    }
    if (lists.count == 0) {
        UILabel *empty = [[UILabel alloc] initWithFrame:CGRectMake(12, py, CalenorWbDangoSidebarWidth - 24.0, 40)];
        empty.text = authForNav.hasSession ? @"暂无歌单" : @"登录后显示歌单";
        empty.font = CalenorWbUIFont(11, UIFontWeightRegular);
        empty.textColor = CalenorTheme.tertiaryLabelColor;
        empty.numberOfLines = 2;
        [_playlistScroll addSubview:empty];
        py += 48.0;
    }
    UIButton *shot = [UIButton buttonWithType:UIButtonTypeCustom];
    shot.tag = 997;
    shot.frame = CGRectMake(12, py + 6, CalenorWbDangoSidebarWidth - 24.0, 30);
    [shot setTitle:@"截图" forState:UIControlStateNormal];
    shot.titleLabel.font = CalenorWbUIFont(12, UIFontWeightMedium);
    shot.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    shot.contentEdgeInsets = UIEdgeInsetsMake(12, 0, 0, 0);
    [shot setTitleColor:CalenorTheme.labelColor forState:UIControlStateNormal];
    [shot addTarget:self action:@selector(screenshotTapped:) forControlEvents:UIControlEventTouchUpInside];
    [_playlistScroll addSubview:shot];
    py += 40.0;
    for (NSDictionary *entry in [self dangoExtraNavSpec]) {
        UIButton *row = [UIButton buttonWithType:UIButtonTypeCustom];
        row.tag = [entry[@"tab"] integerValue] + 100;
        row.frame = CGRectMake(12, py, CalenorWbDangoSidebarWidth - 24.0, 30);
        [row setTitle:entry[@"t"] forState:UIControlStateNormal];
        row.titleLabel.font = CalenorWbUIFont(12, UIFontWeightMedium);
        row.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
        row.contentEdgeInsets = UIEdgeInsetsMake(12, 0, 0, 0);
        [row setTitleColor:CalenorTheme.labelColor forState:UIControlStateNormal];
        [row addTarget:self action:@selector(navTapped:) forControlEvents:UIControlEventTouchUpInside];
        [_playlistScroll addSubview:row];
        py += 32.0;
    }
    for (NSString *title in [self dangoPlaceholderNavTitles]) {
        UIButton *row = [UIButton buttonWithType:UIButtonTypeCustom];
        row.frame = CGRectMake(12, py, CalenorWbDangoSidebarWidth - 24.0, 30);
        [row setTitle:title forState:UIControlStateNormal];
        row.titleLabel.font = CalenorWbUIFont(12, UIFontWeightRegular);
        row.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
        row.contentVerticalAlignment = UIControlContentVerticalAlignmentCenter;
        row.contentEdgeInsets = UIEdgeInsetsZero;
        [row setTitleColor:CalenorTheme.tertiaryLabelColor forState:UIControlStateNormal];
        objc_setAssociatedObject(row, "wb_placeholder_title", title, OBJC_ASSOCIATION_COPY_NONATOMIC);
        [row addTarget:self action:@selector(placeholderNavTapped:) forControlEvents:UIControlEventTouchUpInside];
        [_playlistScroll addSubview:row];
        py += 32.0;
    }
    _playlistScroll.contentSize = CGSizeMake(CalenorWbDangoSidebarWidth - 24.0, py + 8.0);
    _navScroll.contentSize = CGSizeMake(CalenorWbDangoSidebarWidth - 24.0, y + 8.0);

    UIButton *settings = [UIButton buttonWithType:UIButtonTypeCustom];
    settings.tag = 998;
    [settings setTitle:@"设置" forState:UIControlStateNormal];
    settings.titleLabel.font = CalenorWbUIFont(12, UIFontWeightMedium);
    settings.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    settings.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    settings.contentVerticalAlignment = UIControlContentVerticalAlignmentCenter;
    settings.contentEdgeInsets = UIEdgeInsetsZero;
    [settings setTitleColor:CalenorTheme.labelColor forState:UIControlStateNormal];
    settings.layer.cornerRadius = 10;
    [settings addTarget:self action:@selector(hudSettingsTapped) forControlEvents:UIControlEventTouchUpInside];
    [_sidebarPanel addSubview:settings];

    UILabel *accountTitle = [[UILabel alloc] initWithFrame:CGRectZero];
    accountTitle.text = @"账号";
    accountTitle.font = CalenorWbUIFont(10, UIFontWeightSemibold);
    accountTitle.textColor = CalenorTheme.tertiaryLabelColor;
    accountTitle.tag = 0xD003;
    [_sidebarPanel addSubview:accountTitle];

    UIButton *acct = [UIButton buttonWithType:UIButtonTypeCustom];
    acct.tag = 999;
    CalenorMusicAuth *auth = [CalenorMusicAuth shared];
    NSString *name = auth.hasSession ? (auth.nickname.length ? auth.nickname : @"已登录") : @"登录网易云";
    [acct setTitle:name forState:UIControlStateNormal];
    acct.titleLabel.font = CalenorWbUIFont(12, UIFontWeightMedium);
    acct.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    acct.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    acct.contentEdgeInsets = UIEdgeInsetsMake(12, 0, 0, 0);
    [acct setTitleColor:CalenorTheme.labelColor forState:UIControlStateNormal];
    acct.layer.cornerRadius = 12;
    acct.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    [acct addTarget:self action:@selector(accountTapped) forControlEvents:UIControlEventTouchUpInside];
    [_sidebarPanel addSubview:acct];
    [self applyDangoFontsToView:_sidebarPanel];
    [self layoutDangoNavItems];
}

- (void)layoutDangoNavItems {
    if (!_sidebarPanel) return;
    CGFloat W = _sidebarPanel.bounds.size.width, H = _sidebarPanel.bounds.size.height;
    _sidebarSearchBox.frame = CGRectMake(12, 12, W - 24, 32);
    // 字段高取字体真实 lineHeight（ascent+descent），在 32pt 框内垂直居中；不再写死 30pt 忽略度量。
    CGFloat searchFH = ceil(_sidebarSearchField.font.lineHeight);
    _sidebarSearchField.frame = CGRectMake(34, (32.0 - searchFH) / 2.0, W - 34 - 70, searchFH);
    UIView *sidebarTitle = [_sidebarPanel viewWithTag:0xD005];
    sidebarTitle.frame = CGRectMake(12, 50, W - 24, 18);
    UIView *discover = [_sidebarPanel viewWithTag:0xD001];
    discover.frame = CGRectMake(12, 76, W - 24, 12);

    CGFloat settingsY = H - 164.0;
    CGFloat navY = 94.0;
    CGFloat available = MAX(80.0, settingsY - navY - 84.0);
    CGFloat discoveryH = MAX(64.0, floor(available * 0.58));
    CGFloat playlistH = MAX(40.0, available - discoveryH);
    _navScroll.frame = CGRectMake(0, navY, W, discoveryH);

    UIView *playTitle = [_sidebarPanel viewWithTag:0xD004];
    CGFloat playTitleY = navY + discoveryH + 6.0;
    playTitle.frame = CGRectMake(12, playTitleY, W - 24, 12);
    _playScroll.frame = CGRectMake(0, playTitleY + 18.0, W, 32.0);

    UIView *playlistsTitle = [_sidebarPanel viewWithTag:0xD002];
    CGFloat playlistsTitleY = playTitleY + 54.0;
    playlistsTitle.frame = CGRectMake(12, playlistsTitleY, W - 24, 12);
    _playlistScroll.frame = CGRectMake(0, playlistsTitleY + 18.0, W, playlistH);

    UIButton *settings = (UIButton *)[_sidebarPanel viewWithTag:998];
    settings.frame = CGRectMake(12, settingsY, W - 24, 32);
    UIView *accountTitle = [_sidebarPanel viewWithTag:0xD003];
    accountTitle.frame = CGRectMake(12, H - 128, W - 24, 10);
    UIButton *acct = (UIButton *)[_sidebarPanel viewWithTag:999];
    acct.frame = CGRectMake(12, H - 112, W - 24, 40);
    [self updateSelectedPillAnimated:NO];
}

- (void)updateSelectedPillAnimated:(BOOL)animated {
    if (!_usesDangoLayout || !_selectedPill) return;
    CGRect target = CGRectZero;
    BOOL found = NO;
    UIScrollView *sourceScroll = nil;
    if (!self.searchActive && !self.detail) {
        NSMutableArray<UIScrollView *> *scrolls = [NSMutableArray arrayWithObject:_navScroll];
        if (_playScroll) [scrolls addObject:_playScroll];
        if (_playlistScroll) [scrolls addObject:_playlistScroll];
        for (UIScrollView *scroll in scrolls) {
            UIView *selected = [scroll viewWithTag:(NSInteger)_tab + 100];
            if (selected) { target = [selected convertRect:selected.bounds toView:_sidebarPanel]; sourceScroll = scroll; found = YES; break; }
        }
        if (!found && _tab == CalenorWbTabSettings) {
            UIButton *settings = (UIButton *)[_sidebarPanel viewWithTag:998];
            if (settings) {
                target = [settings convertRect:settings.bounds toView:_sidebarPanel];
                found = YES;
            }
        }
    } else if (self.detail) {
        long long pid = [self.detail[@"id"] respondsToSelector:@selector(longLongValue)] ? [self.detail[@"id"] longLongValue] : 0;
        NSMutableArray<UIScrollView *> *scrolls = [NSMutableArray arrayWithObject:_navScroll];
        if (_playScroll) [scrolls addObject:_playScroll];
        if (_playlistScroll) [scrolls addObject:_playlistScroll];
        for (UIScrollView *scroll in scrolls) {
            for (UIButton *row in scroll.subviews) {
                if (![row isKindOfClass:[UIButton class]]) continue;
                NSDictionary *pl = objc_getAssociatedObject(row, "wb_sidebar_playlist");
                if (pid > 0 && [pl[@"id"] respondsToSelector:@selector(longLongValue)] && [pl[@"id"] longLongValue] == pid) {
                    target = [row convertRect:row.bounds toView:_sidebarPanel];
                    sourceScroll = scroll;
                    found = YES;
                    break;
                }
            }
            if (found) break;
        }
    }
    if (found && sourceScroll) {
        CGRect visible = [sourceScroll convertRect:sourceScroll.bounds toView:_sidebarPanel];
        if (!CGRectIntersectsRect(target, visible)) found = NO;
        else target = CGRectIntersection(target, visible);
    }
    if (!found) {
        if (animated && CalenorWbMicroAnimationsAllowed()) [UIView animateWithDuration:0.18 animations:^{ self.selectedPill.alpha = 0.0; }];
        else _selectedPill.alpha = 0.0;
        return;
    }
    _selectedPill.alpha = 1.0;
    if (animated && CalenorWbMicroAnimationsAllowed()) {
        [UIView animateWithDuration:0.42 delay:0 usingSpringWithDamping:0.72 initialSpringVelocity:0.25 options:UIViewAnimationOptionBeginFromCurrentState animations:^{
            self.selectedPill.frame = target;
        } completion:nil];
    } else {
        _selectedPill.frame = target;
    }
}

- (void)showHistoryTapped {
    [CalenorUISfx play:CalenorSfxClick];
    [_sidebarSearchField resignFirstResponder];
    [self showSearchHistoryPage];
}

- (void)placeholderNavTapped:(UIButton *)sender {
    [CalenorUISfx play:CalenorSfxClick];
    NSString *title = objc_getAssociatedObject(sender, "wb_placeholder_title");
    [CalenorToastView showToast:[NSString stringWithFormat:@"%@暂未开放", title ?: @"该功能"] isError:NO];
}

- (void)screenshotTapped:(UIButton *)sender {
    [CalenorUISfx play:CalenorSfxClick];
    UIGraphicsBeginImageContextWithOptions(_musicWindow.bounds.size, NO, UIScreen.mainScreen.scale);
    [_musicWindow drawViewHierarchyInRect:_musicWindow.bounds afterScreenUpdates:YES];
    UIImage *image = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    if (!image) return;
    UIActivityViewController *activity = [[UIActivityViewController alloc] initWithActivityItems:@[image] applicationActivities:nil];
    if ([UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad) {
        activity.popoverPresentationController.sourceView = sender;
        activity.popoverPresentationController.sourceRect = sender.bounds;
    }
    UIViewController *presenter = self.window.rootViewController;
    while (presenter.presentedViewController) presenter = presenter.presentedViewController;
    [presenter presentViewController:activity animated:YES completion:nil];
}

- (void)sidebarSearchTapped {
    if (_usesDangoLayout) [CalenorUISfx play:CalenorSfxClick];
    [_sidebarSearchField resignFirstResponder];
    if (_sidebarSearchField.text.length) [self runSearch:_sidebarSearchField.text];
    else [self showSearchHistoryPage];
}

- (void)sidebarPlaylistTapped:(UIButton *)b {
    if (_usesDangoLayout) [CalenorUISfx play:CalenorSfxPage];
    NSDictionary *pl = objc_getAssociatedObject(b, "wb_sidebar_playlist");
    long long pid = [pl[@"id"] respondsToSelector:@selector(longLongValue)] ? [pl[@"id"] longLongValue] : 0;
    if (pid > 0) [self openPlaylist:pid fallbackName:([pl[@"name"] isKindOfClass:[NSString class]] ? pl[@"name"] : @"歌单")];
}

- (void)scrollViewDidScroll:(UIScrollView *)scrollView {
    if (scrollView == _navScroll || scrollView == _playScroll || scrollView == _playlistScroll) [self updateSelectedPillAnimated:NO];
}

- (void)buildNav {
    if (_usesDangoLayout) { [self buildDangoNav]; return; }
    [_navScroll.subviews makeObjectsPerformSelector:@selector(removeFromSuperview)];
    BOOL narrow = _navScroll.bounds.size.width < 100.0;
    // v1.8.0：宽导航改为纯文字列表（对齐参考图），窄导航保持图标。
    //（按钮位置由 tag 在 layoutNavItems 统一排布，这里不再维护 y 游标）
    for (NSDictionary *spec in [self navSpec]) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
        b.tag = [spec[@"tab"] integerValue] + 100;
        UIImageSymbolConfiguration *iconCfg = [UIImageSymbolConfiguration configurationWithPointSize:narrow ? 18.0 : 20.0 weight:UIImageSymbolWeightMedium];
        [b setImage:[UIImage systemImageNamed:spec[@"i"] withConfiguration:iconCfg] forState:UIControlStateNormal];
        if (!narrow) {
            [b setTitle:spec[@"t"] forState:UIControlStateNormal];
            b.titleLabel.font = [UIFont systemFontOfSize:15.5 weight:UIFontWeightMedium];
            b.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
            b.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
            b.contentEdgeInsets = UIEdgeInsetsMake(0, 14, 0, 10);
            b.imageEdgeInsets = UIEdgeInsetsMake(0, 0, 0, 10);
            b.titleEdgeInsets = UIEdgeInsetsMake(0, 0, 0, -10);
        }
        [b addTarget:self action:@selector(navTapped:) forControlEvents:UIControlEventTouchUpInside];
        b.accessibilityHint = spec[@"t"];
        [_navScroll addSubview:b];
    }
    // 底部账号区（示例图左下角头像+VIP）
    UIButton *acct = [UIButton buttonWithType:UIButtonTypeCustom];
    acct.tag = 999;
    CalenorMusicAuth *auth = [CalenorMusicAuth shared];
    NSString *name = auth.hasSession ? (auth.nickname.length ? auth.nickname : @"已登录") : @"登录网易云";
    if (narrow) {
        [acct setImage:[UIImage systemImageNamed:auth.hasSession ? @"person.crop.circle.fill" : @"person.crop.circle"] forState:UIControlStateNormal];
    } else {
        NSString *vip = (auth.hasSession && auth.vipType > 0) ? @" · 黑胶VIP" : @"";
        [acct setTitle:[NSString stringWithFormat:@"%@%@", name, vip] forState:UIControlStateNormal];
        acct.titleLabel.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightMedium];
        acct.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        acct.titleLabel.numberOfLines = 1;
        acct.titleLabel.adjustsFontSizeToFitWidth = YES;
        acct.titleLabel.minimumScaleFactor = 0.85;
        acct.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
        acct.contentEdgeInsets = UIEdgeInsetsMake(0, 14, 0, 0);
    }
    [acct addTarget:self action:@selector(accountTapped) forControlEvents:UIControlEventTouchUpInside];
    [_navScroll addSubview:acct];
    // v1.7.0：左下角「音乐 HUD 设置」独立入口（用户指定位置：左下角；账号区上方）
    UIButton *hud = [UIButton buttonWithType:UIButtonTypeCustom];
    hud.tag = 998;
    if (narrow) {
        [hud setImage:[UIImage systemImageNamed:@"slider.horizontal.3"] forState:UIControlStateNormal];
    } else {
        [hud setTitle:@"音乐 HUD 设置" forState:UIControlStateNormal];
        hud.titleLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
        hud.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        hud.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
        hud.contentEdgeInsets = UIEdgeInsetsMake(0, 14, 0, 0);
    }
    // r14 修复：旧实现固定 accentSoft 底+accent 字 = 未点也常年蓝色高亮（用户误以为被选中）。
    // 改为常态中性，仅当当前页就是 HUD 设置页时才高亮（状态由 layoutNavItems 统一刷新）。
    hud.backgroundColor = UIColor.clearColor;
    hud.tintColor = CalenorTheme.secondaryLabelColor;
    hud.layer.cornerRadius = 10;
    hud.layer.masksToBounds = YES;
    [hud setTitleColor:CalenorTheme.labelColor forState:UIControlStateNormal];
    [hud addTarget:self action:@selector(hudSettingsTapped) forControlEvents:UIControlEventTouchUpInside];
    [_navScroll addSubview:hud];
    [self layoutNavItems];
}

- (void)hudSettingsTapped {
    CalenorNoteMusicSettingsTap();
    if (_usesDangoLayout) [CalenorUISfx play:CalenorSfxPage];
    if (_usesDangoLayout && _tab != CalenorWbTabSettings) {
        _tabBeforeSettings = _tab;
        _detailBeforeSettings = self.detail;
        _searchBeforeSettings = self.searchKeyword;
    }
    [self showTab:CalenorWbTabSettings];
}

- (void)layoutNavItems {
    if (_usesDangoLayout) { [self layoutDangoNavItems]; return; }
    CGFloat W = _navScroll.bounds.size.width;
    BOOL narrow = W < 100.0;
    BOOL phoneNav = ([UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPhone);
    CGFloat y = phoneNav ? 6.0 : 11.0;
    CGFloat rowH = phoneNav ? 40.0 : (narrow ? 40.0 : 44.0);
    CGFloat gap = phoneNav ? 6.0 : (narrow ? 10.0 : 12.0);
    UIColor *accent = [[CalenorTheme shared] accentColor];
    for (UIView *v in _navScroll.subviews) {
        if (![v isKindOfClass:[UIButton class]]) continue;
        UIButton *b = (UIButton *)v;
        if (b.tag == 999 || b.tag == 998) continue; // 账号区与 HUD 设置入口单独排布
        NSInteger tabId = b.tag - 100;
        b.frame = CGRectMake(narrow ? 6 : 8, y, W - (narrow ? 12 : 16), rowH);
        b.layer.cornerRadius = narrow ? 11.0 : 12.0;
        b.layer.masksToBounds = YES;
        b.layer.borderWidth = 1.0;
        b.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.07].CGColor;
        BOOL sel = (tabId == (NSInteger)_tab) && !self.detail;
        BOOL glassSel = [[CalenorTheme shared] prefersGlassSelectionHighlight];
        UIColor *selColor = glassSel ? CalenorTheme.labelColor : accent;
        b.backgroundColor = sel ? (glassSel ? [UIColor colorWithWhite:1.0 alpha:0.22] : [[CalenorTheme shared] accentSoftColor])
                                : [UIColor colorWithWhite:1.0 alpha:0.055];
        b.tintColor = sel ? selColor : CalenorTheme.secondaryLabelColor;
        [b setTitleColor:sel ? selColor : CalenorTheme.labelColor forState:UIControlStateNormal];
        y += rowH + gap;
    }
    // v1.8.0 滚动修复：contentSize 必须覆盖底部固定区（HUD+账号）实际底边，
    // 否则矮屏（iPhone 横屏）时底部两项滚不到/回弹——正是“滑不动只显一半”的一类根因。
    UIButton *hud = (UIButton *)[_navScroll viewWithTag:998];
    UIButton *acct = (UIButton *)[_navScroll viewWithTag:999];
    CGFloat listBottom = y - gap; // y 在循环末尾多加了一次 gap，回退得到最后一个导航项底边
    CGFloat hudY = listBottom + 8.0;
    CGFloat acctY = hudY + rowH;
    if (hud) {
        hud.frame = CGRectMake(narrow ? 6 : 8, hudY, W - (narrow ? 12 : 16), rowH);
        // r14：HUD 入口只在真正停留在 HUD 设置页时高亮（未点=中性灰字/透明底）
        BOOL hudSel = ((NSInteger)_tab == (NSInteger)CalenorWbTabSettings) && !self.detail;
        BOOL glassSelH = [[CalenorTheme shared] prefersGlassSelectionHighlight];
        UIColor *hudSelColor = glassSelH ? CalenorTheme.labelColor : accent;
        hud.backgroundColor = hudSel ? (glassSelH ? [UIColor colorWithWhite:1.0 alpha:0.22] : [[CalenorTheme shared] accentSoftColor])
                                     : [UIColor colorWithWhite:1.0 alpha:0.055];
        hud.layer.borderWidth = 1.0;
        hud.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:glassSelH && hudSel ? 0.20 : 0.07].CGColor;
        hud.layer.cornerRadius = narrow ? 11.0 : 12.0;
        hud.tintColor = hudSel ? hudSelColor : CalenorTheme.secondaryLabelColor;
        [hud setTitleColor:(hudSel ? hudSelColor : CalenorTheme.labelColor) forState:UIControlStateNormal];
    }
    if (acct) {
        acct.frame = CGRectMake(narrow ? 6 : 8, acctY, W - (narrow ? 12 : 16), rowH);
        acct.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.055];
        acct.layer.borderWidth = 1.0;
        acct.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.07].CGColor;
        acct.layer.cornerRadius = narrow ? 11.0 : 12.0;
        acct.tintColor = accent;
        [acct setTitleColor:CalenorTheme.labelColor forState:UIControlStateNormal];
    }
    CGFloat bottomMost = acctY + rowH;
    _navScroll.contentSize = CGSizeMake(W, MAX(bottomMost + 12.0, _navScroll.bounds.size.height + 1.0));
    _navScroll.alwaysBounceVertical = YES; // v1.8.0：指示与回弹一致，滚动可用性自证
}

- (void)navTapped:(UIButton *)b {
    if (_usesDangoLayout) [CalenorUISfx play:CalenorSfxPage];
    CalenorWbTab target = (CalenorWbTab)(b.tag - 100);
    // R96：点当前已打开的分类不再整页 clearContent+build 重建（列表页/歌单详情仍需走各自返回链路）。
    if (target == self.tab && !self.detail && target != CalenorWbTabSettings) return;
    [self showTab:target];
}

- (void)accountTapped {
    if (_usesDangoLayout) [CalenorUISfx play:CalenorSfxPage];
    CalenorMusicAuth *auth = [CalenorMusicAuth shared];
    __weak typeof(self) wself = self;
    if (!auth.hasSession) {
        [auth presentLoginOnWindow:self.window completion:^(BOOL success) {
            __strong typeof(wself) self = wself;
            if (!self) return;
            if (success) {
                [self invalidateCachedPages];
                [[CalenorMusicAuth shared] refreshAccountInfo:^(__unused BOOL ok) {
                    [self buildNav];
                    [[CalenorNemApi shared] userPlaylists:^(id result, NSError *error) {
                        if ([result isKindOfClass:[NSArray class]]) { self.accountLists = result; [self buildNav]; }
                        if (self.tab == CalenorWbTabAccount || self.tab == CalenorWbTabFav) [self showTab:self.tab];
                    }];
                }];
            }
            [self buildNav];
        }];
    } else {
        // v1.9.1 防误触：已登录点击只进账号页；退出登录移到账号页底部（带确认弹窗）
        [self showTab:CalenorWbTabAccount];
    }
}

// v1.9.1：账号页底部「退出登录」按钮（复用工作台按钮样式，红色文字表破坏性操作）
- (void)buildAccountLogoutFooter {
    if (![CalenorMusicAuth shared].hasSession) return;
    CGFloat W = _content.bounds.size.width;
    CGFloat buttonY = _usesDangoLayout ? _content.bounds.size.height - 150.0 : _content.bounds.size.height - 56.0;
    UIScrollView *grid = (UIScrollView *)[_content viewWithTag:700];
    if ([grid isKindOfClass:[UIScrollView class]]) {
        CGRect gf = grid.frame;
        if (_usesDangoLayout) {
            gf.size.height = MAX(44.0, buttonY - 8.0 - CGRectGetMinY(gf));
            grid.contentInset = UIEdgeInsetsZero;
            grid.scrollIndicatorInsets = UIEdgeInsetsZero;
        } else gf.size.height -= 60.0;
        grid.frame = gf;
    }
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    b.frame = CGRectMake(20, buttonY, W - 40, 40);
    b.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleTopMargin;
    b.backgroundColor = [[CalenorTheme shared] accentSoftColor];
    b.layer.cornerRadius = 10;
    b.layer.masksToBounds = YES;
    b.titleLabel.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightMedium];
    [b setTitle:@"退出登录" forState:UIControlStateNormal];
    [b setTitleColor:[UIColor systemRedColor] forState:UIControlStateNormal];
    b.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    b.contentEdgeInsets = UIEdgeInsetsMake(0, 14, 0, 0);
    [b addTarget:self action:@selector(logoutTapped) forControlEvents:UIControlEventTouchUpInside];
    [_content addSubview:b];
}

- (void)logoutTapped {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"退出当前网易云账号？"
                                                                message:@"退出后需重新扫码或验证码登录"
                                                         preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) wself = self;
    [ac addAction:[UIAlertAction actionWithTitle:@"确认退出" style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction *a) {
        __strong typeof(wself) self = wself;
        if (!self) return;
        [[CalenorMusicAuth shared] logout];
        self.accountLists = nil;
        [self invalidateCachedPages];
        [self buildNav];
        [self showTab:CalenorWbTabHome];
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    UIViewController *vc = self.window.rootViewController;
    if (vc) [vc presentViewController:ac animated:YES completion:nil];
}

#pragma mark - 内容区切换

- (void)clearContent {
    // P0-1 第二轮：先把复用的歌词设置视图从旧滚动视图上解挂（解旧约束），再清 `_content` 子树，
    // 避免旧滚动视图离层时设置视图仍挂着指向旧 guide 的激活约束，下一轮 install 才清理。
    [self.lyricsSettingsView detachFromSuperview];
    CalenorWbCancelImageLoadsInView(_content); // 取消旧页所有在飞封面任务，防快速切页堆积
    [_content.subviews makeObjectsPerformSelector:@selector(removeFromSuperview)];
    self.trackTable = nil;
    self.hudSettingsRight = nil;
    self.hudCatButtons = nil;
}

#pragma mark - 手机 Home/Top 页面常驻（切页不重建整页）

- (UIView *)cacheHostForTab:(CalenorWbTab)tab {
    if (tab == CalenorWbTabHome) {
        if (!self.cachedHomeHost) {
            self.cachedHomeHost = [[UIView alloc] initWithFrame:CGRectZero];
            self.cachedHomeHost.backgroundColor = UIColor.clearColor;
        }
        return self.cachedHomeHost;
    }
    if (tab == CalenorWbTabTop) {
        if (!self.cachedTopHost) {
            self.cachedTopHost = [[UIView alloc] initWithFrame:CGRectZero];
            self.cachedTopHost.backgroundColor = UIColor.clearColor;
        }
        return self.cachedTopHost;
    }
    return nil;
}

- (void)invalidateCachedPages {
    if (self.cachedHomeHost) CalenorWbCancelImageLoadsInView(self.cachedHomeHost);
    if (self.cachedTopHost) CalenorWbCancelImageLoadsInView(self.cachedTopHost);
    self.cachedHomeHost = nil;
    self.cachedTopHost = nil;
    self.cachedHomeSize = CGSizeZero;
    self.cachedTopSize = CGSizeZero;
}

- (void)wbMemoryWarning:(__unused NSNotification *)note {
    // 内存警告时主动释放 Home/Top 常驻页（静态 NSCache 之外，cell 会强持有解码图）。
    [self invalidateCachedPages];
}

// 离开 Home/Top 前把当前子树挪进缓存宿主；切回来时原样移回，只做数据/布局增量刷新。
- (void)stashCurrentPageIfCacheable {
    if (self.skipNextPageStash) { self.skipNextPageStash = NO; return; }
    if (_usesDangoLayout || self.detail) return;
    if (self.tab != CalenorWbTabHome && self.tab != CalenorWbTabTop) return;
    if (self.searchKeyword.length > 0 || self.searchActive || self.showingSearchHistory) return;
    if (_content.subviews.count == 0) return;
    UIView *grid = [_content viewWithTag:700];
    if (![grid isKindOfClass:[UIScrollView class]]) return; // 只缓存真正的 Home/Top 网格页
    if (CalenorWbContainsFirstResponder(_content)) [_content endEditing:YES];
    UIView *host = [self cacheHostForTab:self.tab];
    if (!host) return;
    [host.subviews makeObjectsPerformSelector:@selector(removeFromSuperview)];
    NSArray<UIView *> *children = [_content.subviews copy];
    for (UIView *v in children) {
        CGRect f = v.frame;
        [v removeFromSuperview];
        v.frame = f;
        [host addSubview:v];
    }
    if (self.tab == CalenorWbTabHome) self.cachedHomeSize = _content.bounds.size;
    else self.cachedTopSize = _content.bounds.size;
}

- (void)layoutGridSubviewsIfNeededForTab:(CalenorWbTab)tab grid:(UIScrollView *)grid {
    if (!grid || _usesDangoLayout) return;
    // restore 回来的网格只做数据/复用刷新（layoutGrid 复用旧 cell），不再 clearContent 重建。
    if (tab == CalenorWbTabHome) [self loadHomeGrid:grid];
    else if (tab == CalenorWbTabTop) [self loadTopInto:grid];
}

- (BOOL)restoreCachedPageIfAvailable:(CalenorWbTab)tab {
    if (_usesDangoLayout) return NO;
    UIView *host = (tab == CalenorWbTabHome) ? self.cachedHomeHost : ((tab == CalenorWbTabTop) ? self.cachedTopHost : nil);
    if (!host || host.subviews.count == 0) return NO;
    CGSize cachedSize = (tab == CalenorWbTabHome) ? self.cachedHomeSize : self.cachedTopSize;
    if (!CGSizeEqualToSize(cachedSize, _content.bounds.size)) {
        // 旋转/分屏后旧 frame 不可信：丢弃缓存，按新尺寸重建（数据缓存仍在，不重新发网络）。
        CalenorWbCancelImageLoadsInView(host);
        if (tab == CalenorWbTabHome) self.cachedHomeHost = nil; else self.cachedTopHost = nil;
        return NO;
    }
    NSArray<UIView *> *children = [host.subviews copy];
    for (UIView *v in children) {
        CGRect f = v.frame;
        [v removeFromSuperview];
        v.frame = f;
        [_content addSubview:v];
    }
    return YES;
}

// R55：液态玻璃/毛玻璃开关变化后，音乐 HUD 设置（左侧「歌词显示/灵动岛」两枚分类卡 + 右侧全部设置块）
// 必须按上传版逻辑重新走 applySettingsBlockStyle/原生 UIGlassEffect 同步，不能停留在旧材质。
// 控制台 liquidGlassToggled: → refreshMusicWorkbenchR10 → 这里；只重建设置页，不动其它页滚动位置。
- (void)refreshThemeAppearance {
    if (!_didInitialBuild) return;
    [self invalidateCachedPages];
    if (_tab == CalenorWbTabSettings) {
        [self showTab:CalenorWbTabSettings];
    } else if ((_tab == CalenorWbTabHome || _tab == CalenorWbTabTop) && !self.detail &&
               !self.searchActive && self.searchKeyword.length == 0 && !self.showingSearchHistory) {
        self.skipNextPageStash = YES;
        [self showTab:_tab];
    } else {
        [self setNeedsLayout];
        [self layoutIfNeeded];
        [_content setNeedsDisplay];
    }
}

- (void)showTab:(CalenorWbTab)tab {
    CFAbsoluteTime __areaT0 = CACurrentMediaTime();
    CalenorPanelPerfActivityBegin(); // R32 PanelPerf3：切 tab 点击拉起采样窗口
    CalenorPanelPerfScopeEnter(CalenorPanelPerfTagSwitchTotal); // R32 PanelPerf3：切 tab 一次动作总耗时
    UIView *oldPage = nil;
    if (_usesDangoLayout) {
        [self dismissMorePanel];
        self.searchActive = NO;
        self.showingSearchHistory = NO;
        self.searchKeyword = nil;
        self.mixedSearchItems = @[];
        [CalenorTheme shared].musicLastPage = [NSString stringWithFormat:@"tab:%ld", (long)tab];
        // R91：Dango 面板切页不做全页快照转场（snapshotViewAfterScreenUpdates 对玻璃/大列表开销大）。
    }
    [self stashCurrentPageIfCacheable];
    self.detailRequestSeq += 1;
    self.searchRequestSeq += 1;
    self.dataRequestSeq += 1;
    self.searchKeyword = nil;
    self.searchPending = 0;
    self.searchSeg = nil;
    self.searchActive = NO;
    self.showingSearchHistory = NO;
    self.mixedSearchItems = @[];
    _tab = tab;
    _playerBar.hidden = (tab == CalenorWbTabSettings);
    [self setNeedsLayout];
    self.detail = nil;
    CalenorPanelPerfScopeEnter(CalenorPanelPerfTagPageBuild); // R32 PanelPerf3：新页内容构建段
    [self clearContent];
    [self layoutNavItems];
    switch (tab) {
        case CalenorWbTabHome:
            if ([self restoreCachedPageIfAvailable:tab]) {
                UIScrollView *restoredGrid = (UIScrollView *)[_content viewWithTag:700];
                if ([restoredGrid isKindOfClass:[UIScrollView class]]) {
                    [self layoutGridSubviewsIfNeededForTab:tab grid:restoredGrid];
                } else {
                    [self clearContent];
                    [self buildHome];
                }
            } else {
                [self buildHome];
            }
            break;
        case CalenorWbTabTop:
            if (_usesDangoLayout) {
                [self buildDangoTop];
            } else if ([self restoreCachedPageIfAvailable:tab]) {
                UIScrollView *restoredGrid = (UIScrollView *)[_content viewWithTag:700];
                if ([restoredGrid isKindOfClass:[UIScrollView class]]) {
                    [self layoutGridSubviewsIfNeededForTab:tab grid:restoredGrid];
                } else {
                    [self clearContent];
                    [self buildGridWithLoader:@selector(loadTopInto:) title:@"排行榜"];
                }
            } else {
                [self buildGridWithLoader:@selector(loadTopInto:) title:@"排行榜"];
            }
            break;
        case CalenorWbTabHot:      [self buildHot]; break;
        case CalenorWbTabRecent:   if (_usesDangoLayout) [self buildDangoRecent]; else { [self buildTrackList:[self recentTracks] title:@"最近播放"]; [self hydrateRecentCoversIfNeeded]; } break;
        case CalenorWbTabQueue:    [self buildQueue]; break;
        case CalenorWbTabRadio:    [self buildRadio]; break;
        case CalenorWbTabFM:       [self buildFM]; break;
        case CalenorWbTabRoam:     [self buildRoam]; break;
        case CalenorWbTabAccount:  [self buildGridWithLoader:@selector(loadAccountInto:) title:@"账号歌单"]; [self buildAccountLogoutFooter]; break;
        case CalenorWbTabFav:      [self buildGridWithLoader:@selector(loadFavInto:) title:@"收藏歌单"]; break;
        case CalenorWbTabSettings: [self buildSettings]; break;
    }
    if (_usesDangoLayout) [self applyDangoFontsToView:_content];
    CalenorPanelPerfScopeExit(CalenorPanelPerfTagPageBuild);
    CFAbsoluteTime __nowTab = CACurrentMediaTime();
    BOOL animateIn = (!_usesDangoLayout && _hasRenderedPage && [CalenorTheme shared].musicAnimationsEnabled
                      && (__nowTab - self.lastTabSwitchAt > 0.35));
    self.lastTabSwitchAt = __nowTab;
    if (oldPage && [CalenorTheme shared].musicAnimationsEnabled) {
        oldPage.frame = _content.frame;
        oldPage.userInteractionEnabled = NO;
        [_musicWindow insertSubview:oldPage belowSubview:_playerBar];
        _content.alpha = 0.0;
        _content.transform = CGAffineTransformMakeTranslation(-10.0, 0.0);
        [UIView animateWithDuration:CalenorTheme.musicPageTransitionDuration animations:^{
            self.content.alpha = 1.0;
            self.content.transform = CGAffineTransformIdentity;
            oldPage.alpha = 0.0;
            oldPage.transform = CGAffineTransformMakeTranslation(8.0, 0.0);
        } completion:^(BOOL finished) { [oldPage removeFromSuperview]; }];
    } else {
        [oldPage removeFromSuperview];
        _content.transform = CGAffineTransformIdentity;
        // 手机非 Dango 也统一短淡入；快速连点（<0.35s）不重复淡入，避免闪烁/加重卡顿。
        if (animateIn) {
            _content.alpha = 0.0;
            [UIView animateWithDuration:0.16 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
                self.content.alpha = 1.0;
            } completion:nil];
        } else {
            _content.alpha = 1.0;
        }
    }
    _hasRenderedPage = YES;
    CalenorPanelPerfScopeExit(CalenorPanelPerfTagSwitchTotal);

    CalenorPerfAreaRecord(CalenorPerfAreaMusicShow, "showTab", (CACurrentMediaTime() - __areaT0) * 1000.0);
}

// 空态/加载态/错误态统一小视图（诚实状态，不装死）
- (void)showPlaceholder:(NSString *)text in:(UIView *)host {
    UIView *card = [[UIView alloc] initWithFrame:host.bounds];
    card.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    card.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.57];
    card.layer.cornerRadius = 16.0;
    card.layer.masksToBounds = YES;
    [host addSubview:card];

    BOOL loading = [text containsString:@"加载"] || [text containsString:@"搜索中"];
    if (_usesDangoLayout && loading) {
        UIActivityIndicatorView *spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
        spinner.center = CGPointMake(CGRectGetMidX(host.bounds), CGRectGetMidY(host.bounds) - 22);
        spinner.color = [[CalenorTheme shared] accentColor];
        spinner.autoresizingMask = UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin;
        [spinner startAnimating];
        [card addSubview:spinner];
    } else {
        UIImageView *icon = [[UIImageView alloc] initWithFrame:CGRectMake(0, CGRectGetMidY(host.bounds) - 46, host.bounds.size.width, 28)];
        icon.contentMode = UIViewContentModeScaleAspectFit;
        icon.tintColor = CalenorTheme.secondaryLabelColor;
        icon.image = [UIImage systemImageNamed:(_usesDangoLayout && _tab == CalenorWbTabQueue) ? @"music.note" : (loading ? @"arrow.clockwise" : @"tray")];
        icon.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin;
        [card addSubview:icon];
    }

    UILabel *l = [[UILabel alloc] initWithFrame:CGRectMake(16, CGRectGetMidY(host.bounds) - 8, host.bounds.size.width - 32, 20)];
    l.text = text;
    l.textAlignment = NSTextAlignmentCenter;
    l.font = _usesDangoLayout ? CalenorWbUIFont(13, UIFontWeightMedium)
                              : [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    l.textColor = CalenorTheme.secondaryLabelColor;
    l.numberOfLines = 0;
    l.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin;
    [card addSubview:l];
}

#pragma mark - 主页（v1.8.0 对齐参考图：顶部搜索框 + 「欢迎来到 Lumen」+来源小字 + 推荐歌单网格）

- (void)buildHome {
    CGFloat W = _content.bounds.size.width;
    CGFloat refreshW = 32.0;
    CGFloat refreshX = W - 16.0 - refreshW;
    // 手机顶栏更紧凑：搜索框与刷新按钮提到 y=2，释放 16pt 垂直空间给歌单网格。
    if (!_usesDangoLayout) {
        // 搜索框（参考图顶部胶囊；宽内容居左，窄内容占满；不与右上刷新按钮重叠）
        CGFloat maxTFW = MAX(120.0, refreshX - 18.0 - 10.0);
        CGFloat tfW = MIN(320.0, MIN(maxTFW, MAX(180.0, W * 0.43)));
        UITextField *tf = [[UITextField alloc] initWithFrame:CGRectMake(18.0, 2.0, tfW, 32.0)];
        tf.placeholder = @"搜索歌曲 / 歌手 / 歌单";
        tf.font = [UIFont systemFontOfSize:13.5];
        tf.backgroundColor = [UIColor colorWithWhite:1 alpha:0.5];
        tf.layer.cornerRadius = CalenorTheme.radiusControl;
        tf.layer.masksToBounds = YES;
        tf.leftViewMode = UITextFieldViewModeAlways;
        UIImageView *mag = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"magnifyingglass"]];
        mag.tintColor = CalenorTheme.tertiaryLabelColor;
        mag.frame = CGRectMake(12, 8, 16, 16);
        UIView *lv = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 34, 32)];
        [lv addSubview:mag];
        tf.leftView = lv;
        tf.returnKeyType = UIReturnKeySearch;
        tf.delegate = self;
        tf.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        [_content addSubview:tf];
    }

    // v1.8.0（用户拍板）：删 24pt 大欢迎语；「欢迎来到 Calenor」小字 + 音乐来源放同一行，
    // 「推荐歌单」小标题紧随其下，网格起点从 140 提到 ~84，横屏一屏能多露出一整行封面。
    // v1.9.0：品牌名 Lumen → Calenor（用户口径），欢迎语去重、只留一句。
    CalenorMusicAuth *auth = [CalenorMusicAuth shared];
    BOOL dangoHome = _usesDangoLayout;
    // 窄屏（如 320pt 竖屏）同步收缩“网易云”来源标签，保证欢迎语与标签不重叠；Dango 保持原表头坐标。
    CGFloat srcW = dangoHome ? 110.0 : MIN(110.0, MAX(60.0, W * 0.28));
    CGFloat srcX = MAX(18.0, refreshX - 12.0 - srcW);
    CGFloat textW = dangoHome ? MAX(80.0, srcX - 12.0 - 18.0) : MAX(40.0, srcX - 12.0 - 18.0);
    CGFloat homeTopY = dangoHome ? 44.0 : 36.0;
    CGFloat homeSrcY = dangoHome ? 43.0 : 34.0;
    CGFloat homeSrcH = dangoHome ? 22.0 : 20.0;
    CGFloat homeSubY = dangoHome ? 64.0 : 54.0;
    CGFloat homeGridY = dangoHome ? 88.0 : 72.0;
    UILabel *welcome = [[UILabel alloc] initWithFrame:CGRectMake(18, homeTopY, textW, 16)];
    welcome.text = auth.hasSession && auth.nickname.length
        ? [NSString stringWithFormat:@"Welcome back, %@", auth.nickname] : @"Welcome to Calenor";
    welcome.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightMedium];
    welcome.textColor = CalenorTheme.secondaryLabelColor;
    welcome.lineBreakMode = NSLineBreakByTruncatingTail;
    [_content addSubview:welcome];

    welcome.frame = CGRectMake(18, homeTopY, textW, 16);
    UILabel *src = [[UILabel alloc] initWithFrame:CGRectMake(srcX, homeSrcY, srcW, homeSrcH)];
    src.text = @"网易云";
    src.font = [UIFont systemFontOfSize:11 weight:UIFontWeightSemibold];
    src.textColor = CalenorTheme.secondaryLabelColor;
    src.textAlignment = NSTextAlignmentCenter;
    src.backgroundColor = [[CalenorTheme shared] accentSoftColor];
    src.layer.cornerRadius = 8.0;
    src.layer.masksToBounds = YES;
    src.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
    [_content addSubview:src];

    UILabel *sub = [[UILabel alloc] initWithFrame:CGRectMake(18, homeSubY, textW, 16)];
    sub.text = @"推荐歌单";
    sub.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    sub.textColor = CalenorTheme.secondaryLabelColor;
    [_content addSubview:sub];

    UIScrollView *grid = [[UIScrollView alloc] initWithFrame:CGRectMake(0, homeGridY, W, MAX(1.0, _content.bounds.size.height - homeGridY - 12.0))];
    grid.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    grid.tag = 700;
    grid.alwaysBounceVertical = YES; // v1.8.0 滚动加固：网格始终可滚（即使只有一行），自证触摸未被吞
    [_content addSubview:grid];
    // v1.9.10：「换一批」——热门歌单池随机分类+随机偏移，每次点都是新一批
    UIButton *refresh = [UIButton buttonWithType:UIButtonTypeSystem];
    refresh.frame = CGRectMake(refreshX, dangoHome ? 42.0 : 2.0, refreshW, refreshW);
    refresh.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
    [refresh setImage:[UIImage systemImageNamed:@"arrow.clockwise"] forState:UIControlStateNormal];
    [refresh setTitleColor:[[CalenorTheme shared] accentColor] forState:UIControlStateNormal];
    refresh.backgroundColor = [[CalenorTheme shared] accentSoftColor];
    refresh.layer.cornerRadius = 11.0;
    if ([refresh.layer respondsToSelector:@selector(setCornerCurve:)]) refresh.layer.cornerCurve = kCACornerCurveContinuous;
    [refresh addTarget:self action:@selector(homeRefreshTapped) forControlEvents:UIControlEventTouchUpInside];
    [_content addSubview:refresh];
    [self loadHomeGrid:grid];
}

// v1.9.10：主页歌单网格加载（进入与「换一批」共用；API 层每次随机化）
- (void)loadHomeGrid:(UIScrollView *)grid {
    if (!grid || grid.superview != _content) return;
    NSArray *cached = [self.cachedHomePlaylists isKindOfClass:[NSArray class]] ? self.cachedHomePlaylists : nil;
    if (cached.count > 0 && CFAbsoluteTimeGetCurrent() - self.cachedHomeAt < 180.0) {
        // 常驻页复用：layoutGrid 复用旧 cell（仅更新 frame/标题/封面），不整页重建。
        BOOL canReuse = (objc_getAssociatedObject(grid, "wb_grid_items") != nil);
        if (!canReuse) [grid.subviews makeObjectsPerformSelector:@selector(removeFromSuperview)];
        [self layoutGrid:cached in:grid];
        return;
    }
    CalenorWbCancelImageLoadsInView(grid);
    objc_setAssociatedObject(grid, "wb_grid_items", nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(grid, "wb_grid_tap", nil, OBJC_ASSOCIATION_COPY_NONATOMIC);
    [grid.subviews makeObjectsPerformSelector:@selector(removeFromSuperview)];
    [self showPlaceholder:@"加载中…" in:grid];
    __weak typeof(self) wself = self;
    [[CalenorNemApi shared] recommendPlaylists:^(id result, NSError *error) {
        __strong typeof(wself) self = wself;
        if (!self) return;
        BOOL valid = [result isKindOfClass:[NSArray class]] && [(NSArray *)result count] > 0;
        if (valid) {
            self.cachedHomePlaylists = (NSArray *)result;
            self.cachedHomeAt = CFAbsoluteTimeGetCurrent();
        }
        // 过期页面/已切走：不碰旧 grid，也不让旧请求把结果糊到新页；缓存已更新供下次秒开。
        if (self.tab != CalenorWbTabHome || self.detail || grid.superview != self->_content) return;
        [grid.subviews makeObjectsPerformSelector:@selector(removeFromSuperview)];
        if (!valid) {
            [self showPlaceholder:error ? error.localizedDescription : @"暂无推荐内容" in:grid];
            return;
        }
        [self layoutGrid:(NSArray *)result in:grid];
    }];
}

- (void)homeRefreshTapped {
    if (self.tab != CalenorWbTabHome || self.detail) return;
    UIScrollView *grid = nil;
    for (UIView *v in _content.subviews) {
        if (v.tag == 700 && [v isKindOfClass:[UIScrollView class]]) { grid = (UIScrollView *)v; break; }
    }
    if (grid) {
        self.cachedHomeAt = 0.0; // 手动换一批：强制刷新
        [self loadHomeGrid:grid];
    }
}

- (CGFloat)wbDangoListBottomInset {
    // 底栏覆盖列表底部；按安全区补足 inset，避免最后一行滚不进安全区。
    return 112.0 + MAX(0.0, self.safeAreaInsets.bottom);
}

// 歌单封面网格：5 列（窄 3 列），封面 1:1 圆角 12 + 双行标题（示例图首页布局）
- (void)layoutGrid:(NSArray<NSDictionary *> *)items in:(UIScrollView *)grid {
    [self layoutGrid:items in:grid tapAction:@selector(playlistTapped:)];
}

- (void)layoutGrid:(NSArray<NSDictionary *> *)items in:(UIScrollView *)grid tapAction:(SEL)tapAction {
    objc_setAssociatedObject(grid, "wb_grid_items", items, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(grid, "wb_grid_tap", NSStringFromSelector(tapAction), OBJC_ASSOCIATION_COPY_NONATOMIC);
    if (_usesDangoLayout) {
        grid.contentInset = UIEdgeInsetsMake(0, 0, [self wbDangoListBottomInset], 0);
        grid.scrollIndicatorInsets = grid.contentInset;
        grid.showsVerticalScrollIndicator = YES;
    }
    CGFloat W = grid.bounds.size.width;
    BOOL dango = _usesDangoLayout;
    CGFloat gap = dango ? CalenorWbDangoGridGap : (W >= 700.0 ? 14.0 : 12.0);
    NSInteger cols = 1;
    CGFloat cw = W;
    CGFloat margin = 0.0;
    if (dango) {
        CalenorWbDangoGridMetrics(W, &cols, &cw, &margin);
    } else {
        BOOL regular = W >= 700.0;
        BOOL phoneLand = !regular && W >= 500.0;
        CGFloat coverMax = regular ? 130.0 : (phoneLand ? 110.0 : 80.0);
        margin = regular ? 16.0 : 12.0;
        NSInteger minCols = regular ? 5 : (phoneLand ? 6 : 3);
        NSInteger maxCols = regular ? 6 : (phoneLand ? 6 : 4);
        cols = MAX(minCols, MIN(maxCols, (NSInteger)floor((W - margin * 2.0 + gap) / (coverMax + gap))));
        cw = (W - margin * 2.0 - gap * (cols - 1)) / cols;
        cw = MIN(cw, coverMax);
        if (cw < 72.0 && cols > minCols) {
            cols--;
            cw = (W - margin * 2.0 - gap * (cols - 1)) / cols;
        }
    }
    CGFloat ch = dango ? cw + 46.0 : cw + 40.0;
    CGFloat y = dango ? 0.0 : 4.0;
    NSMutableDictionary<NSNumber *, UIView *> *oldCells = [NSMutableDictionary dictionary];
    for (UIView *old in grid.subviews) {
        if ([old isKindOfClass:[UIView class]] && old.tag >= 0 && old.tag < 1000 &&
            [old viewWithTag:10] && [old viewWithTag:11]) {
            oldCells[@(old.tag)] = old;
        }
    }
    NSInteger i = 0;
    for (NSDictionary *pl in items) {
        NSInteger row = i / cols, col = i % cols;
        CGRect f = CGRectMake(margin + col * (cw + gap), y + row * (ch + gap), cw, ch);
        UIView *cell = oldCells[@(i)];
        UIImageView *cov = nil;
        UILabel *name = nil;
        if (!cell) {
            cell = [[UIView alloc] initWithFrame:f];
            cov = [[UIImageView alloc] initWithFrame:CGRectMake(0, 0, cw, cw)];
            cov.tag = 10;
            cov.contentMode = UIViewContentModeScaleAspectFit;
            cov.layer.cornerRadius = dango ? 12.0 : (W >= 700.0 ? 12.0 : 10.0);
            cov.layer.masksToBounds = YES;
            cov.backgroundColor = [UIColor colorWithWhite:1 alpha:0.35];
            cov.tintColor = CalenorTheme.tertiaryLabelColor;
            [cell addSubview:cov];
            name = [[UILabel alloc] initWithFrame:CGRectMake(2, cw + 5, cw - 4, dango ? 30.0 : 34)];
            name.tag = 11;
            name.font = [UIFont systemFontOfSize:12];
            name.textColor = CalenorTheme.labelColor;
            name.numberOfLines = 2;
            name.lineBreakMode = NSLineBreakByTruncatingTail;
            [cell addSubview:name];
            UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:tapAction];
            [cell addGestureRecognizer:tap];
            [grid addSubview:cell];
        } else {
            cell.frame = f;
            cov = (UIImageView *)[cell viewWithTag:10];
            name = (UILabel *)[cell viewWithTag:11];
            cov.frame = CGRectMake(0, 0, cw, cw);
            cov.layer.cornerRadius = dango ? 12.0 : (W >= 700.0 ? 12.0 : 10.0);
            name.frame = CGRectMake(2, cw + 5, cw - 4, dango ? 30.0 : 34);
        }
        NSString *pic = CalenorWbAnyCoverURL(pl);
        NSInteger coverReq = (NSInteger)ceil(cw * MAX(1.0, UIScreen.mainScreen.scale));
        coverReq = MAX(120, MIN(640, coverReq));
        CalenorWbLoadImage(cov, pic.length ? CalenorWbCoverVariant(pic, coverReq) : nil);
        NSString *gridTitle = [pl[@"name"] isKindOfClass:[NSString class]] ? pl[@"name"] : @"";
        if (dango) {
            NSMutableParagraphStyle *ps = [[NSMutableParagraphStyle alloc] init];
            ps.lineSpacing = 3.0; // 12pt 字号 + 3pt 行距 = 15pt 行步进
            name.attributedText = [[NSAttributedString alloc] initWithString:gridTitle attributes:@{
                NSFontAttributeName: CalenorWbUIFont(12, UIFontWeightRegular),
                NSForegroundColorAttributeName: CalenorTheme.labelColor,
                NSParagraphStyleAttributeName: ps
            }];
        } else {
            name.text = gridTitle;
        }
        cell.tag = i;
        objc_setAssociatedObject(cell, "wb_playlist", pl, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        i++;
    }
    for (UIView *old in [grid.subviews copy]) {
        if ([old isKindOfClass:[UIView class]] && old.tag >= (NSInteger)items.count) {
            [old removeFromSuperview];
        }
    }
    NSInteger rows = (i + cols - 1) / cols;
    grid.contentSize = CGSizeMake(W, y + rows * (ch + gap) + 20);
}

- (void)playlistTapped:(UITapGestureRecognizer *)g {
    NSDictionary *pl = objc_getAssociatedObject(g.view, "wb_playlist");
    long long pid = [pl[@"id"] respondsToSelector:@selector(longLongValue)] ? [pl[@"id"] longLongValue] : 0;
    if (pid <= 0) return;
    [self openPlaylist:pid fallbackName:([pl[@"name"] isKindOfClass:[NSString class]] ? pl[@"name"] : @"歌单")];
}

#pragma mark - 榜单 / 账号 / 收藏（复用网格）

- (void)buildDangoTop {
    CGFloat W = _content.bounds.size.width;
    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(20, 16, W - 40, 24)];
    title.text = @"排行榜";
    title.font = CalenorWbUIFont(20, UIFontWeightBold);
    title.textColor = CalenorTheme.labelColor;
    [_content addSubview:title];
    UIScrollView *list = [[UIScrollView alloc] initWithFrame:CGRectMake(0, 48, W, _content.bounds.size.height - 48)];
    list.tag = 701;
    list.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    list.contentInset = UIEdgeInsetsMake(0, 0, [self wbDangoListBottomInset], 0);
    list.scrollIndicatorInsets = list.contentInset;
    list.showsVerticalScrollIndicator = YES;
    [_content addSubview:list];
    [self showPlaceholder:@"加载中…" in:list];
    __weak typeof(self) wself = self;
    [[CalenorNemApi shared] topLists:^(id result, NSError *error) {
        __strong typeof(wself) self = wself;
        if (!self || !list.superview) return;
        [list.subviews makeObjectsPerformSelector:@selector(removeFromSuperview)];
        if (![result isKindOfClass:[NSArray class]] || [result count] == 0) {
            [self showPlaceholder:error ? error.localizedDescription : @"榜单为空" in:list];
            return;
        }
        NSArray *items = result;
        objc_setAssociatedObject(list, "wb_top_items", items, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [self layoutDangoTopList:items in:list];
    }];
}

- (void)layoutDangoTopList:(NSArray<NSDictionary *> *)items in:(UIScrollView *)list {
    [list.subviews makeObjectsPerformSelector:@selector(removeFromSuperview)];
    CGFloat W = list.bounds.size.width;
    CGFloat y = 0.0;
    for (NSInteger i = 0; i < (NSInteger)items.count; i++) {
        NSDictionary *pl = items[i];
        UIButton *row = [UIButton buttonWithType:UIButtonTypeCustom];
        row.frame = CGRectMake(12, y + 4, W - 24, 60);
        row.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.28];
        row.layer.cornerRadius = 12;
        row.layer.masksToBounds = YES;
        row.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
        [row addTarget:self action:@selector(topPlaylistTapped:) forControlEvents:UIControlEventTouchUpInside];
        UILabel *rank = [[UILabel alloc] initWithFrame:CGRectMake(12, 18, 28, 24)];
        rank.text = [NSString stringWithFormat:@"%ld", (long)(i + 1)];
        rank.font = CalenorWbMonoUIFont(15, UIFontWeightBold);
        rank.textColor = (i < 3) ? [[CalenorTheme shared] accentColor] : CalenorTheme.tertiaryLabelColor;
        rank.textAlignment = NSTextAlignmentCenter;
        [row addSubview:rank];
        UIImageView *cover = [[UIImageView alloc] initWithFrame:CGRectMake(48, 8, 44, 44)];
        cover.contentMode = UIViewContentModeScaleAspectFill;
        cover.layer.cornerRadius = 8;
        cover.layer.masksToBounds = YES;
        cover.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.35];
        cover.tintColor = CalenorTheme.tertiaryLabelColor;
        NSString *pic = [pl[@"coverImgUrl"] isKindOfClass:[NSString class]] ? pl[@"coverImgUrl"] : nil;
        NSInteger hotReq = (NSInteger)ceil(44.0 * MAX(1.0, UIScreen.mainScreen.scale));
        hotReq = MAX(88, MIN(220, hotReq));
        CalenorWbLoadImage(cover, pic.length ? CalenorWbCoverVariant(pic, hotReq) : nil);
        [row addSubview:cover];
        UILabel *name = [[UILabel alloc] initWithFrame:CGRectMake(104, 9, MAX(80, W - 140), 22)];
        name.text = [pl[@"name"] isKindOfClass:[NSString class]] ? pl[@"name"] : @"榜单";
        name.font = CalenorWbUIFont(13, UIFontWeightSemibold);
        name.textColor = CalenorTheme.labelColor;
        name.lineBreakMode = NSLineBreakByTruncatingTail;
        [row addSubview:name];
        UILabel *meta = [[UILabel alloc] initWithFrame:CGRectMake(104, 33, MAX(80, W - 140), 16)];
        meta.text = [pl[@"description"] isKindOfClass:[NSString class]] ? pl[@"description"] : @"歌单";
        meta.font = CalenorWbUIFont(10.5, UIFontWeightRegular);
        meta.textColor = CalenorTheme.secondaryLabelColor;
        meta.lineBreakMode = NSLineBreakByTruncatingTail;
        [row addSubview:meta];
        objc_setAssociatedObject(row, "wb_top_playlist", pl, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [list addSubview:row];
        y += 68.0;
    }
    list.contentSize = CGSizeMake(W, y);
}

- (void)topPlaylistTapped:(UIButton *)button {
    [CalenorUISfx play:CalenorSfxClick];
    NSDictionary *pl = objc_getAssociatedObject(button, "wb_top_playlist");
    long long pid = [pl[@"id"] respondsToSelector:@selector(longLongValue)] ? [pl[@"id"] longLongValue] : 0;
    if (pid > 0) [self openPlaylist:pid fallbackName:([pl[@"name"] isKindOfClass:[NSString class]] ? pl[@"name"] : @"榜单")];
}

- (void)buildGridWithLoader:(SEL)loader title:(NSString *)title {
    CGFloat W = _content.bounds.size.width;
    CGFloat titleY = _usesDangoLayout ? 16.0 : 6.0;
    CGFloat gridY = _usesDangoLayout ? 48.0 : 34.0;
    UILabel *t = [[UILabel alloc] initWithFrame:CGRectMake(20, titleY, W - 40, 24)];
    t.text = title;
    t.font = [UIFont systemFontOfSize:20 weight:UIFontWeightBold];
    t.textColor = CalenorTheme.labelColor;
    t.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [_content addSubview:t];
    UIScrollView *grid = [[UIScrollView alloc] initWithFrame:CGRectMake(0, gridY, W, MAX(1.0, _content.bounds.size.height - gridY))];
    grid.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    grid.tag = 700;
    [_content addSubview:grid];
    [self showPlaceholder:@"加载中…" in:grid];
    if (![self respondsToSelector:loader]) return;
    IMP imp = [self methodForSelector:loader];
    ((void (*)(id, SEL, id))imp)(self, loader, grid);
}

- (void)loadTopInto:(UIScrollView *)grid {
    if (!grid || grid.superview != _content) return;
    NSArray *cached = [self.cachedTopLists isKindOfClass:[NSArray class]] ? self.cachedTopLists : nil;
    if (cached.count > 0 && CFAbsoluteTimeGetCurrent() - self.cachedTopAt < 180.0) {
        BOOL canReuse = (objc_getAssociatedObject(grid, "wb_grid_items") != nil);
        if (!canReuse) [grid.subviews makeObjectsPerformSelector:@selector(removeFromSuperview)];
        [self layoutGrid:cached in:grid];
        return;
    }
    CalenorWbCancelImageLoadsInView(grid);
    objc_setAssociatedObject(grid, "wb_grid_items", nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(grid, "wb_grid_tap", nil, OBJC_ASSOCIATION_COPY_NONATOMIC);
    [grid.subviews makeObjectsPerformSelector:@selector(removeFromSuperview)];
    __weak typeof(self) wself = self;
    [[CalenorNemApi shared] topLists:^(id result, NSError *error) {
        __strong typeof(wself) self = wself;
        if (!self) return;
        BOOL valid = [result isKindOfClass:[NSArray class]] && [(NSArray *)result count] > 0;
        if (valid) {
            self.cachedTopLists = (NSArray *)result;
            self.cachedTopAt = CFAbsoluteTimeGetCurrent();
        }
        if (self.tab != CalenorWbTabTop || self.detail || grid.superview != self->_content) return;
        [grid.subviews makeObjectsPerformSelector:@selector(removeFromSuperview)];
        if (!valid) {
            [self showPlaceholder:error ? error.localizedDescription : @"榜单为空" in:grid];
            return;
        }
        [self layoutGrid:(NSArray *)result in:grid];
    }];
}

// 账号歌单 = 我创建的；收藏歌单 = 他人创建我收藏的（按 creator 归属分半）
- (void)loadAccountInto:(UIScrollView *)grid { [self loadMineInto:grid wantMine:YES]; }
- (void)loadFavInto:(UIScrollView *)grid { [self loadMineInto:grid wantMine:NO]; }
- (void)loadMineInto:(UIScrollView *)grid wantMine:(BOOL)wantMine {
    if (!grid || grid.superview != _content) return;
    if (![CalenorMusicAuth shared].hasSession) {
        [grid.subviews makeObjectsPerformSelector:@selector(removeFromSuperview)];
        [self showPlaceholder:@"未登录：点左下角头像登录后展示" in:grid];
        return;
    }
    long long uid = [CalenorMusicAuth shared].accountId;
    CalenorWbTab expectedTab = wantMine ? CalenorWbTabAccount : CalenorWbTabFav;
    NSArray *src = self.accountLists;
    if (src.count == 0) {
        [grid.subviews makeObjectsPerformSelector:@selector(removeFromSuperview)];
        [self showPlaceholder:@"加载中…" in:grid];
        __weak typeof(self) wself = self;
        [[CalenorNemApi shared] userPlaylists:^(id result, NSError *error) {
            __strong typeof(wself) self = wself;
            if (!self) return;
            if ([result isKindOfClass:[NSArray class]]) {
                self.accountLists = result;
                // 原地重排当前 grid，不再 showTab 整页重建（避免二次转场/掉滚动/键盘类动画不一致）。
                if (self.tab == expectedTab && !self.detail && grid.superview == self->_content) {
                    [self loadMineInto:grid wantMine:wantMine];
                }
            } else if (self.tab == expectedTab && !self.detail && grid.superview == self->_content) {
                [grid.subviews makeObjectsPerformSelector:@selector(removeFromSuperview)];
                [self showPlaceholder:error ? error.localizedDescription : @"歌单为空" in:grid];
            }
        }];
        return;
    }
    NSMutableArray *mine = [NSMutableArray array];
    for (NSDictionary *pl in src) {
        id creator = pl[@"creator"];
        long long cid = ([creator isKindOfClass:[NSDictionary class]] &&
                         [creator[@"userId"] respondsToSelector:@selector(longLongValue)])
                        ? [creator[@"userId"] longLongValue] : -1;
        BOOL isMine = (cid == uid && uid > 0);
        if (isMine == wantMine) [mine addObject:pl];
    }
    [grid.subviews makeObjectsPerformSelector:@selector(removeFromSuperview)];
    if (mine.count == 0) { [self showPlaceholder:@"暂无内容" in:grid]; return; }
    [self layoutGrid:mine in:grid];
}

#pragma mark - 热搜

- (void)buildHot {
    CGFloat W = _content.bounds.size.width;
    UILabel *t = [[UILabel alloc] initWithFrame:CGRectMake(20, 16, W - 40, 24)];
    t.text = @"热搜";
    t.font = [UIFont systemFontOfSize:20 weight:UIFontWeightBold];
    t.textColor = CalenorTheme.labelColor;
    [_content addSubview:t];
    UIScrollView *sv = [[UIScrollView alloc] initWithFrame:CGRectMake(0, 48, W, _content.bounds.size.height - 48)];
    sv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    sv.tag = 700;
    if (_usesDangoLayout) {
        sv.contentInset = UIEdgeInsetsMake(0, 0, [self wbDangoListBottomInset], 0);
        sv.scrollIndicatorInsets = sv.contentInset;
        sv.showsVerticalScrollIndicator = YES;
    }
    [_content addSubview:sv];
    [self showPlaceholder:@"加载中…" in:sv];
    __weak typeof(self) wself = self;
    [[CalenorNemApi shared] hotSearch:^(id result, NSError *error) {
        __strong typeof(wself) self = wself;
        if (!self) return;
        [sv.subviews makeObjectsPerformSelector:@selector(removeFromSuperview)];
        if (![result isKindOfClass:[NSArray class]] || [result count] == 0) {
            [self showPlaceholder:error ? error.localizedDescription : @"暂无热搜" in:sv];
            return;
        }
        CGFloat x = 20, y = 8, mw = W - 40;
        for (NSDictionary *h in (NSArray *)result) {
            NSString *word = [h[@"searchWord"] isKindOfClass:[NSString class]] ? h[@"searchWord"] : nil;
            if (!word.length) continue;
            UIButton *chip = [UIButton buttonWithType:UIButtonTypeCustom];
            [chip setTitle:word forState:UIControlStateNormal];
            chip.titleLabel.font = [UIFont systemFontOfSize:13];
            [chip setTitleColor:CalenorTheme.labelColor forState:UIControlStateNormal];
            chip.backgroundColor = [UIColor colorWithWhite:1 alpha:0.45];
            chip.layer.cornerRadius = 15;
            chip.layer.masksToBounds = YES;
            CGSize fit = [chip sizeThatFits:CGSizeMake(CGFLOAT_MAX, 30)];
            CGFloat cw = MIN(fit.width + 24, mw);
            if (x + cw > mw + 20) { x = 20; y += 38; }
            chip.frame = CGRectMake(x, y, cw, 30);
            objc_setAssociatedObject(chip, "wb_word", word, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            [chip addTarget:self action:@selector(hotWordTapped:) forControlEvents:UIControlEventTouchUpInside];
            [sv addSubview:chip];
            x += cw + 10;
        }
        sv.contentSize = CGSizeMake(W, y + 46);
    }];
}

- (void)hotWordTapped:(UIButton *)b {
    NSString *word = objc_getAssociatedObject(b, "wb_word");
    if (word.length) [self runSearch:word];
}

#pragma mark - 电台·播客 / 私人FM / 私人漫游（v1.6.0 补全示例图原有入口）

- (void)buildRadio {
    CGFloat W = _content.bounds.size.width;
    UILabel *t = [[UILabel alloc] initWithFrame:CGRectMake(20, 16, W - 40, 24)];
    t.text = @"电台·播客";
    t.font = [UIFont systemFontOfSize:20 weight:UIFontWeightBold];
    t.textColor = CalenorTheme.labelColor;
    [_content addSubview:t];
    UIScrollView *grid = [[UIScrollView alloc] initWithFrame:CGRectMake(0, 48, W, _content.bounds.size.height - 48)];
    grid.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    grid.tag = 700;
    [_content addSubview:grid];
    [self showPlaceholder:@"加载中…" in:grid];
    __weak typeof(self) wself = self;
    [[CalenorNemApi shared] recommendRadios:^(id result, NSError *error) {
        __strong typeof(wself) self = wself;
        if (!self) return;
        [grid.subviews makeObjectsPerformSelector:@selector(removeFromSuperview)];
        if (![result isKindOfClass:[NSArray class]] || [result count] == 0) {
            // v1.9.0 修复「电台 404 直接抛错」：友好占位，不崩溃、不裸露错误码
            [self showPlaceholder:@"电台服务暂时打不开\n私人FM / 私人漫游不受影响\n稍后再来试试吧" in:grid];
            return;
        }
        [self layoutGrid:(NSArray *)result in:grid tapAction:@selector(radioTapped:)];
    }];
}

- (void)radioTapped:(UITapGestureRecognizer *)g {
    NSDictionary *radio = objc_getAssociatedObject(g.view, "wb_playlist");
    long long rid = [radio[@"id"] respondsToSelector:@selector(longLongValue)] ? [radio[@"id"] longLongValue] : 0;
    if (rid <= 0) return;
    self.dataRequestSeq += 1;
    NSUInteger dataSeq = self.dataRequestSeq;
    CalenorWbTab originTab = self.tab;
    [self clearContent];
    [self showPlaceholder:@"加载节目…" in:_content];
    NSString *rname = [radio[@"name"] isKindOfClass:[NSString class]] ? radio[@"name"] : @"电台";
    __weak typeof(self) wself = self;
    [[CalenorNemApi shared] radioPrograms:rid completion:^(id result, NSError *error) {
        __strong typeof(wself) self = wself;
        if (!self || dataSeq != self.dataRequestSeq || self.tab != originTab || self.detail) return;
        if (![result isKindOfClass:[NSArray class]] || [result count] == 0) {
            [self clearContent];
            // v1.9.0：节目拉取失败友好占位（含返回入口的提示），不再裸露 404
            [self showPlaceholder:@"这个电台的节目暂时拉不到\n（接口维护中，不是崩溃）\n点左侧导航去别处逛逛吧" in:_content];
            return;
        }
        [self buildTrackList:(NSArray *)result title:rname];
    }];
}

// 私人FM：每次进入拉一批（播放完不会自动续批——诚实标注，续批流式模式后续做）
- (void)buildFM {
    if (![CalenorMusicAuth shared].hasSession) {
        [self showPlaceholder:@"私人FM 需要登录：点左下角头像登录" in:_content];
        return;
    }
    [self showPlaceholder:@"FM 电波加载中…" in:_content];
    NSUInteger dataSeq = self.dataRequestSeq;
    __weak typeof(self) wself = self;
    [[CalenorNemApi shared] personalFM:^(id result, NSError *error) {
        __strong typeof(wself) self = wself;
        if (!self || dataSeq != self.dataRequestSeq || self.tab != CalenorWbTabFM || self.detail) return;
        if (![result isKindOfClass:[NSArray class]] || [result count] == 0) {
            [self clearContent];
            [self showPlaceholder:error ? error.localizedDescription : @"FM 暂无内容" in:_content];
            return;
        }
        [self buildTrackList:(NSArray *)result title:@"私人FM（本批播完不会自动续批）"];
    }];
}

// v1.9.0 私人漫游：参考网易云官方「私人漫游」改版为模式选择页——
// 三个核心模式（默认/熟悉/探索）+ 场景模式网格（14 个，官方场景的一半以上）；
// 点任一模式立刻以该模式起播，并跳转黑胶唱片弹窗；当前队列来源为漫游时，弹窗顶部可切模式。
+ (NSArray<NSString *> *)roamCoreModes {
    return @[@"默认模式", @"熟悉模式", @"探索模式"];
}

+ (NSArray<NSString *> *)roamSceneModes {
    // R51：完全回到 R26 源码的场景列表（17 项，5 列 × 4 行：3 行 5 个 + 末行 2 个）。
    // 之前保留的 R32E 35 项 + 图标 + NEW 角标不是 R26 UI，已整段移除。
    return @[@"伤感", @"运动", @"助眠", @"放松", @"欢快", @"治愈", @"专注", @"说唱",
             @"K-Pop", @"电音", @"下雨天", @"打游戏", @"摇滚", @"咖啡馆",
             @"洗澡", @"抒情情歌", @"DJ"];
}

+ (NSDictionary *)roamRequestForMode:(NSString *)mode {
    if ([mode isEqualToString:@"默认模式"]) {
        return @{@"path": @"/playmode/intelligence/list",
                 @"params": @{@"type": @"fromPlayOne", @"count": @100}};
    }
    if ([mode isEqualToString:@"熟悉模式"]) {
        return @{@"path": @"/user/playlist", @"params": @{}};
    }
    if ([mode isEqualToString:@"探索模式"]) {
        return @{@"path": @"/top/playlist",
                 @"params": @{@"limit": @30, @"offset": @0}};
    }
    // 场景：关键词搜索官方歌单。端点/参数值待报告 42 映射表细化；参数随场景名变化，
    // 不允许所有场景共用同一套固定结果。
    return @{@"path": @"/cloudsearch/get/web",
             @"params": @{@"type": @1000, @"keywords": mode ?: @"", @"limit": @12, @"offset": @0}};
}

+ (NSString *)roamModeDesc:(NSString *)mode {
    if ([mode isEqualToString:@"默认模式"]) return @"沿着目前喜好继续聆听";
    if ([mode isEqualToString:@"熟悉模式"]) return @"喜欢过的歌曲与相似推荐";
    if ([mode isEqualToString:@"探索模式"]) return @"偏好曲风与潜力好歌";
    return [NSString stringWithFormat:@"%@场景官方歌单精选", mode];
}

+ (UIButton *)roamSceneChipWithMode:(NSString *)mode frame:(CGRect)frame active:(BOOL)active {
    // R51：R26 纯文字场景 chip（无图标、无 NEW 角标），保留 R43 液态玻璃块与选中强调描边。
    UIButton *chip = [UIButton buttonWithType:UIButtonTypeCustom];
    chip.frame = frame;
    chip.layer.cornerRadius = 12.0;
    if ([chip.layer respondsToSelector:@selector(setCornerCurve:)]) chip.layer.cornerCurve = kCACornerCurveContinuous;
    chip.layer.masksToBounds = YES;
    [CalenorTheme applySettingsBlockStyle:chip];
    chip.backgroundColor = active ? [[[CalenorTheme shared] accentColor] colorWithAlphaComponent:0.18] : UIColor.clearColor;
    chip.layer.borderColor = (active ? [[CalenorTheme shared] accentColor] : [UIColor colorWithWhite:1.0 alpha:0.16]).CGColor;
    chip.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    chip.titleLabel.adjustsFontSizeToFitWidth = YES;
    chip.titleLabel.minimumScaleFactor = 0.78;
    chip.titleLabel.numberOfLines = 1;
    [chip setTitle:mode forState:UIControlStateNormal];
    [chip setTitleColor:active ? [[CalenorTheme shared] accentColor] : CalenorTheme.labelColor forState:UIControlStateNormal];
    return chip;
}

// R47：核心模式卡统一构造（音乐面板与黑胶漫游页共用；实现在此，Vinyl 侧用本地 category 声明调用）。
// 两行左对齐：模式名（15 Semibold）+ 说明（11 Regular），行距 2、垂直居中；玻璃样式沿用 R43 applySettingsBlockStyle。
+ (UIButton *)roamCoreCardWithMode:(NSString *)mode frame:(CGRect)frame active:(BOOL)active {
    UIButton *card = [UIButton buttonWithType:UIButtonTypeCustom];
    card.frame = frame;
    card.layer.cornerRadius = 14.0;
    if ([card.layer respondsToSelector:@selector(setCornerCurve:)]) card.layer.cornerCurve = kCACornerCurveContinuous;
    card.layer.masksToBounds = YES;
    [CalenorTheme applySettingsBlockStyle:card];
    card.backgroundColor = active ? [[[CalenorTheme shared] accentColor] colorWithAlphaComponent:0.18] : UIColor.clearColor;
    card.layer.borderColor = (active ? [[CalenorTheme shared] accentColor] : [UIColor colorWithWhite:1.0 alpha:0.16]).CGColor;
    card.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    card.contentVerticalAlignment = UIControlContentVerticalAlignmentCenter;
    card.contentEdgeInsets = UIEdgeInsetsMake(0, 16, 0, 14);
    NSString *desc = [self roamModeDesc:mode] ?: @"";
    NSString *title = [NSString stringWithFormat:@"%@\n%@", mode, desc];
    NSMutableParagraphStyle *ps = [[NSMutableParagraphStyle alloc] init];
    ps.lineSpacing = 2.0;
    ps.lineBreakMode = NSLineBreakByTruncatingTail;
    ps.alignment = NSTextAlignmentLeft;
    NSMutableAttributedString *attr = [[NSMutableAttributedString alloc] initWithString:title attributes:@{
        NSFontAttributeName: [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold],
        NSForegroundColorAttributeName: CalenorTheme.labelColor,
        NSParagraphStyleAttributeName: ps,
    }];
    if (desc.length > 0 && (NSInteger)title.length > (NSInteger)mode.length + 1) {
        [attr addAttributes:@{
            NSFontAttributeName: [UIFont systemFontOfSize:11 weight:UIFontWeightRegular],
            NSForegroundColorAttributeName: CalenorTheme.secondaryLabelColor,
            NSParagraphStyleAttributeName: ps,
        } range:NSMakeRange(mode.length + 1, desc.length)];
    }
    [card setAttributedTitle:attr forState:UIControlStateNormal];
    card.titleLabel.numberOfLines = 2;
    card.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    card.titleLabel.textAlignment = NSTextAlignmentLeft;
    return card;
}

// R47：漫游起播代际 + 同模式在飞去重。
//  · 快速连点同一模式：不重复发请求，完成回调合并到同一次结果；
//  · 加载中切到另一个模式：旧请求回调按代际全部作废，不弹旧模式失败 toast、不让旧结果覆盖新队列；
//  · 不再 stopAndRelease：新列表就绪前保留当前播放（对齐 R26 换播等待语义；网络失败不清空正在播的歌）。
static NSUInteger sCalenorRoamLaunchGen = 0;
static NSString *sCalenorRoamLaunchingMode = nil;
static void (^sCalenorRoamLaunchingDone)(BOOL) = nil;

// 按模式起播（黑胶弹窗顶部漫游选项与本页共用）：
//  默认=智能漫游列表；熟悉=我喜欢的音乐歌单；探索=官方推荐歌单随机一个；
//  场景=按关键词搜索官方歌单取第一个。全部真实官方数据，不伪造推荐结果。
+ (void)launchRoamMode:(NSString *)mode completion:(void (^)(BOOL ok))done {
    if (mode.length == 0) { if (done) done(NO); return; }
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self launchRoamMode:mode completion:done]; });
        return;
    }
    // 同一模式在飞：合并完成回调，避免连点重复请求/重复起播。
    if (sCalenorRoamLaunchingDone && [sCalenorRoamLaunchingMode isEqualToString:mode]) {
        if (!done) return;
        void (^prev)(BOOL) = sCalenorRoamLaunchingDone;
        void (^next)(BOOL) = [done copy];
        sCalenorRoamLaunchingDone = ^(BOOL ok) {
            if (prev) prev(ok);
            if (next) next(ok);
        };
        return;
    }
    // 新起播取代旧起播：代际 +1，旧请求回调/旧完成回调全部作废（不回调，避免误报失败/重复回退）。
    sCalenorRoamLaunchGen++;
    NSUInteger myGen = sCalenorRoamLaunchGen;
    sCalenorRoamLaunchingMode = [mode copy];
    sCalenorRoamLaunchingDone = done ? [done copy] : nil;

    void (^finish)(BOOL) = ^(BOOL ok) {
        if (myGen != sCalenorRoamLaunchGen) return; // 已被更新的模式取代：旧完成回调作废
        void (^cb)(BOOL) = sCalenorRoamLaunchingDone;
        sCalenorRoamLaunchingDone = nil;
        sCalenorRoamLaunchingMode = nil;
        if (cb) cb(ok);
    };

    [[CalenorConfig shared] setObject:mode forKey:@"roam_mode"];
    [[CalenorConfig shared] saveNow];
    // 退出上一次持续供曲（清去重集合/解绑断供回调），但保留当前播放直到新模式曲目就绪。
    [[CalenorRoamQueue shared] stop];
    CalenorNemApi *api = [CalenorNemApi shared];
    NSString *qTitle = [NSString stringWithFormat:@"私人漫游·%@", mode];

    void (^play)(NSArray *) = ^(NSArray *tracks){
        if (myGen != sCalenorRoamLaunchGen) return;
        if (![tracks isKindOfClass:[NSArray class]] || tracks.count == 0) { finish(NO); return; }
        // R26 语义：场景/探索从随机位置起播，默认/熟悉从第 0 首起播。
        NSUInteger start = 0;
        if (![mode isEqualToString:@"默认模式"] && ![mode isEqualToString:@"熟悉模式"]) {
            start = arc4random_uniform((uint32_t)MIN((NSUInteger)8, tracks.count));
        }
        [[CalenorPlayerEngine shared] playQueue:tracks startIndex:start queueTitle:qTitle];
        finish(YES);
    };
    // R32C/R47：漫游队列走全量接口（详情接口 tracks 只给首屏约 10 条，会让漫游一首就停）。
    // R47 API 优化：直接带 referenceTotal=200 —— 只需前 200 首时不再把 1000+ 首歌单整份翻完，
    // 大歌单 2 页即起播；同时保留 200 首上限（兼顾"够听"与内存）；全部官方数据。
    void (^playPlaylist)(long long) = ^(long long pid){
        if (myGen != sCalenorRoamLaunchGen) return;
        if (pid <= 0) { finish(NO); return; }
        [api playlistAllTracks:pid referenceTotal:200 completion:^(id all, NSError *ea) {
            if (myGen != sCalenorRoamLaunchGen) return;
            NSArray *arr = [all isKindOfClass:[NSArray class]] ? all : nil;
            if (!arr.count) { // 全量端点异常 → 退回详情首屏（保留旧可播行为）
                [api playlistDetail:pid completion:^(id pl, NSError *e2) {
                    if (myGen != sCalenorRoamLaunchGen) return;
                    play([pl isKindOfClass:[NSDictionary class]] ? pl[@"tracks"] : nil);
                }];
                return;
            }
            play(arr.count > 200 ? [arr subarrayWithRange:NSMakeRange(0, 200)] : arr);
        }];
    };
    if ([mode isEqualToString:@"默认模式"]) {
        // 默认模式走持续供曲队列：首批整批入队后只追加、不回绕；游标续批不重复。
        [[CalenorRoamQueue shared] startWithMode:mode completion:^(BOOL ok) {
            finish(ok);
        }];
        return;
    } else if ([mode isEqualToString:@"熟悉模式"]) {
        [api userPlaylists:^(id pls, NSError *e) {
            if (myGen != sCalenorRoamLaunchGen) return;
            NSDictionary *first = ([pls isKindOfClass:[NSArray class]] && [(NSArray *)pls count] > 0)
                ? [pls firstObject] : nil;
            long long pid = [first isKindOfClass:[NSDictionary class]] &&
                            [first[@"id"] respondsToSelector:@selector(longLongValue)]
                            ? [first[@"id"] longLongValue] : 0;
            if (pid <= 0) { finish(NO); return; }
            playPlaylist(pid);
        }];
    } else if ([mode isEqualToString:@"探索模式"]) {
        [api recommendPlaylists:^(id pls, NSError *e) {
            if (myGen != sCalenorRoamLaunchGen) return;
            NSArray *arr = [pls isKindOfClass:[NSArray class]] ? pls : @[];
            if (arr.count == 0) { finish(NO); return; }
            NSDictionary *pick = arr[arc4random_uniform((uint32_t)arr.count)];
            long long pid = [pick[@"id"] respondsToSelector:@selector(longLongValue)] ? [pick[@"id"] longLongValue] : 0;
            playPlaylist(pid);
        }];
    } else {
        [api searchPlaylists:mode page:0 completion:^(id pls, NSError *e) {
            if (myGen != sCalenorRoamLaunchGen) return;
            NSDictionary *pick = ([pls isKindOfClass:[NSArray class]] && [(NSArray *)pls count] > 0)
                ? [pls firstObject] : nil;
            long long pid = [pick isKindOfClass:[NSDictionary class]] &&
                            [pick[@"id"] respondsToSelector:@selector(longLongValue)]
                            ? [pick[@"id"] longLongValue] : 0;
            playPlaylist(pid);
        }];
    }
}

#pragma mark - 漫游接口探测

+ (NSArray<NSString *> *)roamProbeAllModes {
    return [[self roamCoreModes] arrayByAddingObjectsFromArray:[self roamSceneModes]];
}

+ (void)probeOneRoamMode:(NSString *)mode rowCompletion:(void (^)(NSDictionary *))rowDone {
    NSDictionary *req = [self roamRequestForMode:mode];
    NSString *path = req[@"path"] ?: @"";
    NSDictionary *params = [req[@"params"] isKindOfClass:[NSDictionary class]] ? req[@"params"] : @{};
    NSMutableArray *paramParts = [NSMutableArray array];
    for (NSString *k in params) [paramParts addObject:[NSString stringWithFormat:@"%@=%@", k, params[k]]];
    NSString *paramText = [paramParts componentsJoinedByString:@","];
    CalenorNemApi *api = [CalenorNemApi shared];
    void (^collect)(id, NSError *) = ^(id result, NSError *error) {
        NSArray *arr = [result isKindOfClass:[NSArray class]] ? result : nil;
        NSMutableArray<NSString *> *titles = [NSMutableArray array];
        NSUInteger take = MIN((NSUInteger)3, arr.count);
        for (NSUInteger i = 0; i < take; i++) {
            NSDictionary *d = arr[i];
            id n = [d isKindOfClass:[NSDictionary class]] ? d[@"name"] : nil;
            if ([n isKindOfClass:[NSString class]] && ((NSString *)n).length) [titles addObject:n];
        }
        NSInteger count = arr ? (NSInteger)arr.count : 0;
        NSString *http = error ? [NSString stringWithFormat:@"err %ld", (long)error.code] : @"200";
        NSString *code = error ? [NSString stringWithFormat:@"%ld", (long)error.code] : @"200";
        NSString *titleSig = [titles componentsJoinedByString:@"|"];
        NSString *verdict = error ? @"💥报错" : (count == 0 ? @"❌0 首" : @"✅正常");
        NSDictionary *row = @{
            @"name": mode,
            @"url": path,
            @"params": paramText,
            @"http": http,
            @"code": code,
            @"count": @(count),
            @"titles": [titles componentsJoinedByString:@"、"],
            @"signature": titleSig,
            @"verdict": verdict,
            @"error": error.localizedDescription ?: @""
        };
        rowDone(row);
    };
    if ([mode isEqualToString:@"默认模式"]) {
        [api privateRoam:collect];
    } else if ([mode isEqualToString:@"熟悉模式"]) {
        [api userPlaylists:collect];
    } else if ([mode isEqualToString:@"探索模式"]) {
        [api recommendPlaylists:collect];
    } else {
        [api searchPlaylists:mode page:0 completion:collect];
    }
}

static void CLNRoamProbeStep(NSUInteger idx, NSArray<NSString *> *modes, NSMutableArray<NSDictionary *> *rows, void (^done)(NSArray<NSDictionary *> *));

+ (void)runRoamProbe:(void (^)(NSArray<NSDictionary *> *))done {
    NSArray<NSString *> *modes = [self roamProbeAllModes];
    NSMutableArray<NSDictionary *> *rows = [NSMutableArray array];
    [CalenorNemApi roamProbeNote:[NSString stringWithFormat:@"probe start: %lu items", (unsigned long)modes.count]];
    CLNRoamProbeStep(0, modes, rows, done);
}

// 递归探测用 C 函数 + 上下文结构：避免 __block 自引用块触发 -Werror,-Warc-retain-cycles，
// 也不引入任何每项之外的开销（一行一项，项间 300ms 由 dispatch_after 串起来）。
static void CLNRoamProbeStep(NSUInteger idx, NSArray<NSString *> *modes, NSMutableArray<NSDictionary *> *rows, void (^done)(NSArray<NSDictionary *> *)) {
    if (idx >= modes.count) {
        // 跨项比对：非空且曲目签名完全一致 → 参数没生效。
        NSMutableDictionary<NSString *, NSMutableArray<NSNumber *> *> *sigMap = [NSMutableDictionary dictionary];
        for (NSUInteger i = 0; i < rows.count; i++) {
            NSString *sig = rows[i][@"signature"];
            if (sig.length == 0) continue;
            NSMutableArray *list = sigMap[sig] ?: [NSMutableArray array];
            [list addObject:@(i)];
            sigMap[sig] = list;
        }
        for (NSArray *list in sigMap.allValues) {
            if (list.count < 2) continue;
            for (NSNumber *n in list) {
                NSMutableDictionary *r = [rows[n.integerValue] mutableCopy];
                r[@"verdict"] = @"⚠️参数没生效";
                rows[n.integerValue] = r;
            }
        }
        if (done) done([rows copy]);
        return;
    }
    [CalenorMusicWorkbench probeOneRoamMode:modes[idx] rowCompletion:^(NSDictionary *row) {
        NSMutableDictionary *r = [row mutableCopy];
        r[@"index"] = @(idx + 1);
        [rows addObject:r];
        [CalenorNemApi roamProbeNote:[NSString stringWithFormat:@"#%lu %@ | %@ | %@ | http=%@ code=%@ count=%@ | %@ | %@",
            (unsigned long)idx + 1, r[@"name"], r[@"url"], r[@"params"], r[@"http"], r[@"code"], r[@"count"], r[@"titles"], r[@"verdict"]]];
        NSUInteger next = idx + 1;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.30 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            CLNRoamProbeStep(next, modes, rows, done);
        });
    }];
}

- (void)buildRoam {
    if (![CalenorMusicAuth shared].hasSession) {
        [self showPlaceholder:@"私人漫游需要登录：点左下角头像登录" in:_content];
        return;
    }
    [self clearContent];
    CGFloat W = _content.bounds.size.width;
    NSString *cur = [[CalenorConfig shared] objectForKey:@"roam_mode" default:@"默认模式"];

    // R51：按 R26 源码布局重做（标题 20Bold / 副标题 / 3 核心卡 / 17 场景纯文字网格 / 说明）。
    // 外层仅用透明滚动容器兜底手机矮屏，iPad 上内容高度不足一屏不产生滚动，视觉与 R26 完全一致。
    UIScrollView *scroll = [[UIScrollView alloc] initWithFrame:_content.bounds];
    scroll.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    scroll.contentInset = UIEdgeInsetsMake(0, 0, _usesDangoLayout ? [self wbDangoListBottomInset] : 20.0, 0);
    scroll.scrollIndicatorInsets = scroll.contentInset;
    scroll.showsVerticalScrollIndicator = NO;
    scroll.alwaysBounceVertical = YES;
    scroll.tag = 702;
    [_content addSubview:scroll];
    UIView *host = scroll;

    UILabel *t = [[UILabel alloc] initWithFrame:CGRectMake(20, 14, W - 40, 24)];
    t.text = @"私人漫游";
    t.font = [UIFont systemFontOfSize:20 weight:UIFontWeightBold];
    t.textColor = CalenorTheme.labelColor;
    [host addSubview:t];
    UILabel *sub = [[UILabel alloc] initWithFrame:CGRectMake(20, 40, W - 40, 14)];
    sub.text = [NSString stringWithFormat:@"当前：%@ · 点模式即播并跳转黑胶", cur];
    sub.font = [UIFont systemFontOfSize:11];
    sub.textColor = CalenorTheme.secondaryLabelColor;
    sub.lineBreakMode = NSLineBreakByTruncatingTail;
    [host addSubview:sub];

    // 三个核心模式卡（模式名 + 一句话说明）
    CGFloat y = 64.0;
    NSArray *cores = [CalenorMusicWorkbench roamCoreModes];
    for (NSString *mode in cores) {
        UIButton *card = [CalenorMusicWorkbench roamCoreCardWithMode:mode
                                                               frame:CGRectMake(20, y, W - 40, 58)
                                                              active:[cur isEqualToString:mode]];
        objc_setAssociatedObject(card, "wb_roam_mode", mode, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [card addTarget:self action:@selector(roamModeTapped:) forControlEvents:UIControlEventTouchUpInside];
        [host addSubview:card];
        y += 66.0;
    }

    // 场景模式网格（R26：17 项、5 列、纯文字、pad 12 / chip 46）
    UILabel *sec = [[UILabel alloc] initWithFrame:CGRectMake(20, y + 4, W - 40, 16)];
    sec.text = @"场景模式";
    sec.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    sec.textColor = CalenorTheme.secondaryLabelColor;
    [host addSubview:sec];
    y += 26.0;

    NSArray *scenes = [CalenorMusicWorkbench roamSceneModes];
    CGFloat pad = 12.0, chipW = (W - 40 - pad * 4) / 5.0, chipH = 46.0;
    for (NSUInteger i = 0; i < scenes.count; i++) {
        NSUInteger row = i / 5, col = i % 5;
        UIButton *chip = [CalenorMusicWorkbench roamSceneChipWithMode:scenes[i]
                                                               frame:CGRectMake(20 + (chipW + pad) * col, y + (chipH + pad) * row, chipW, chipH)
                                                              active:[cur isEqualToString:scenes[i]]];
        objc_setAssociatedObject(chip, "wb_roam_mode", scenes[i], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [chip addTarget:self action:@selector(roamModeTapped:) forControlEvents:UIControlEventTouchUpInside];
        [host addSubview:chip];
    }
    y += ((scenes.count + 4) / 5) * (chipH + pad) + 6.0;

    UILabel *note = [[UILabel alloc] initWithFrame:CGRectMake(20, y, W - 40, 28)];
    note.text = @"场景模式按关键词匹配官方歌单；播放中可点底部封面或灵动岛进黑胶唱片。";
    note.font = [UIFont systemFontOfSize:10.5];
    note.textColor = CalenorTheme.tertiaryLabelColor;
    note.numberOfLines = 2;
    note.lineBreakMode = NSLineBreakByWordWrapping;
    [host addSubview:note];

    scroll.contentSize = CGSizeMake(W, y + 28.0 + 16.0);
}

- (void)roamModeTapped:(UIButton *)b {
    NSString *mode = objc_getAssociatedObject(b, "wb_roam_mode");
    if (mode.length == 0) return;
    [CalenorToastView showToast:[NSString stringWithFormat:@"%@ · 准备中…", mode] isError:NO];
    [CalenorMusicWorkbench launchRoamMode:mode completion:^(BOOL ok) {
        if (ok) {
            [CalenorToastView showToast:[NSString stringWithFormat:@"私人漫游·%@ 已开始", mode] isError:NO];
            [[CalenorVinylPlayerPopup shared] show]; // v1.9.0：点模式即跳转黑胶唱片弹窗
            [self showTab:self.tab];            // 刷新当前模式高亮
        } else {
            [CalenorToastView showToast:[NSString stringWithFormat:@"%@启动失败，换个模式或稍后再试", mode] isError:YES];
        }
    }];
}

#pragma mark - 搜索

- (void)textFieldDidBeginEditing:(UITextField *)textField {
    if (_usesDangoLayout && textField == _sidebarSearchField && textField.text.length == 0 && !self.showingSearchHistory) {
        [self showSearchHistoryPage];
    }
}

- (BOOL)textFieldShouldReturn:(UITextField *)tf {
    [tf resignFirstResponder];
    if (tf.text.length) [self runSearch:tf.text];
    return YES;
}

- (NSArray<NSDictionary *> *)searchHistory {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSArray *raw = [defaults objectForKey:@"music_search_history_v1"];
    if (![raw isKindOfClass:[NSArray class]]) return @[];
    NSMutableArray *history = [NSMutableArray array];
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    for (NSDictionary *item in raw) {
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        NSString *text = item[@"text"];
        NSTimeInterval at = [item[@"at"] doubleValue];
        if (![text isKindOfClass:[NSString class]] || text.length == 0 || now - at > 2.0 * 24.0 * 60.0 * 60.0) continue;
        [history addObject:item];
    }
    if (history.count != [(NSArray *)raw count]) [defaults setObject:history forKey:@"music_search_history_v1"];
    return history;
}

- (void)rememberSearchKeyword:(NSString *)keyword {
    if (keyword.length == 0) return;
    NSMutableArray *history = [[self searchHistory] mutableCopy];
    [history filterUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSDictionary *item, NSDictionary *bindings) {
        return ![item[@"text"] isEqualToString:keyword];
    }]];
    [history insertObject:@{@"text": keyword, @"at": @([[NSDate date] timeIntervalSince1970])} atIndex:0];
    if (history.count > 20) [history removeObjectsInRange:NSMakeRange(20, history.count - 20)];
    [[NSUserDefaults standardUserDefaults] setObject:history forKey:@"music_search_history_v1"];
}

- (void)showSearchHistoryPage {
    self.searchRequestSeq += 1;
    [self clearContent];
    self.detail = nil;
    self.searchActive = NO;
    self.showingSearchHistory = YES;
    self.searchKeyword = nil;
    self.mixedSearchItems = @[];
    self.tracks = @[];
    [CalenorTheme shared].musicLastPage = @"history";
    [self layoutNavItems];
    CGFloat W = _content.bounds.size.width;
    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(24, 20, W - 160, 30)];
    title.text = @"搜索历史";
    title.font = [UIFont systemFontOfSize:22 weight:UIFontWeightBold];
    title.textColor = CalenorTheme.labelColor;
    [_content addSubview:title];
    UIButton *clear = [UIButton buttonWithType:UIButtonTypeSystem];
    clear.frame = CGRectMake(W - 120, 20, 96, 30);
    [clear setTitle:@"清空历史" forState:UIControlStateNormal];
    clear.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    [clear setTitleColor:[[CalenorTheme shared] accentColor] forState:UIControlStateNormal];
    [clear addTarget:self action:@selector(clearSearchHistory) forControlEvents:UIControlEventTouchUpInside];
    [_content addSubview:clear];
    NSArray *history = [self searchHistory];
    if (history.count == 0) {
        UIView *emptyHost = [[UIView alloc] initWithFrame:CGRectMake(0, 64, W, MAX(0, _content.bounds.size.height - 64))];
        emptyHost.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [_content addSubview:emptyHost];
        [self showPlaceholder:@"暂无搜索历史" in:emptyHost];
        [self applyDangoFontsToView:_content];
        return;
    }
    UIScrollView *scroll = [[UIScrollView alloc] initWithFrame:CGRectMake(0, 64, W, _content.bounds.size.height - 64)];
    scroll.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    scroll.contentInset = UIEdgeInsetsMake(0, 0, [self wbDangoListBottomInset], 0);
    scroll.showsVerticalScrollIndicator = YES;
    [_content addSubview:scroll];
    CGFloat x = 24, y = 8;
    for (NSDictionary *item in history) {
        UIButton *chip = [UIButton buttonWithType:UIButtonTypeCustom];
        [chip setTitle:item[@"text"] forState:UIControlStateNormal];
        chip.titleLabel.font = [UIFont systemFontOfSize:12];
        [chip setTitleColor:CalenorTheme.labelColor forState:UIControlStateNormal];
        chip.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.42];
        chip.layer.cornerRadius = 15;
        chip.contentEdgeInsets = UIEdgeInsetsMake(0, 14, 0, 14);
        CGSize fit = [chip sizeThatFits:CGSizeMake(CGFLOAT_MAX, 30)];
        CGFloat cw = MIN(fit.width, W - 48);
        if (x + cw > W - 24) { x = 24; y += 40; }
        chip.frame = CGRectMake(x, y, cw, 30);
        objc_setAssociatedObject(chip, "wb_history_word", item[@"text"], OBJC_ASSOCIATION_COPY_NONATOMIC);
        [chip addTarget:self action:@selector(historyTapped:) forControlEvents:UIControlEventTouchUpInside];
        [scroll addSubview:chip];
        x += cw + 10;
    }
    scroll.contentSize = CGSizeMake(W, y + 48);
    [self applyDangoFontsToView:_content];
}

- (void)clearSearchHistory {
    [CalenorUISfx play:CalenorSfxClick];
    [[NSUserDefaults standardUserDefaults] removeObjectForKey:@"music_search_history_v1"];
    [self showSearchHistoryPage];
}

- (void)historyTapped:(UIButton *)button {
    [CalenorUISfx play:CalenorSfxClick];
    NSString *word = objc_getAssociatedObject(button, "wb_history_word");
    if (_sidebarSearchField) _sidebarSearchField.text = word;
    if (word.length) [self runSearch:word];
}

- (void)runSearch:(NSString *)keywords {
    if (keywords.length == 0) return;
    [self stashCurrentPageIfCacheable];
    self.searchRequestSeq += 1;
    NSUInteger seq = self.searchRequestSeq;
    [self clearContent];
    self.detail = nil;
    self.searchKeyword = keywords;
    self.searchActive = _usesDangoLayout;
    self.showingSearchHistory = NO;
    if (_usesDangoLayout) {
        [self rememberSearchKeyword:keywords];
        NSString *encoded = [keywords stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLQueryAllowedCharacterSet] ?: @"";
        [CalenorTheme shared].musicLastPage = [@"search:" stringByAppendingString:encoded];
        [self layoutNavItems];
    }
    self.searchScope = 0;
    self.searchPending = 3;
    self.searchSongs = @[];
    self.searchArtists = @[];
    self.searchPlaylists = @[];
    self.mixedSearchItems = @[];
    self.tracks = @[];
    self.tracksTitle = nil;
    self.searchSeg = nil;
    [self buildSearchShell];
    __weak typeof(self) wself = self;
    // r13：三路并行（歌曲 / 歌手 / 歌单）。旧版只发 type=1 与 type=1000，
    // 歌手从未被查询，歌单又只是一条胶囊——用户看到的就是“只能搜出歌”。
    [[CalenorNemApi shared] searchSongs:keywords page:0 completion:^(id r, __unused NSError *e) {
        __strong typeof(wself) self = wself;
        if (!self || seq != self.searchRequestSeq || ![self.searchKeyword isEqualToString:keywords]) return; // 关键字/页面已换：丢弃旧结果
        if ([r isKindOfClass:[NSArray class]]) self.searchSongs = (NSArray *)r;
        [self yx_searchPartLoaded];
    }];
    [[CalenorNemApi shared] searchArtists:keywords page:0 completion:^(id r, __unused NSError *e) {
        __strong typeof(wself) self = wself;
        if (!self || seq != self.searchRequestSeq || ![self.searchKeyword isEqualToString:keywords]) return;
        if ([r isKindOfClass:[NSArray class]]) self.searchArtists = (NSArray *)r;
        [self yx_searchPartLoaded];
    }];
    [[CalenorNemApi shared] searchPlaylists:keywords page:0 completion:^(id r, __unused NSError *e) {
        __strong typeof(wself) self = wself;
        if (!self || seq != self.searchRequestSeq || ![self.searchKeyword isEqualToString:keywords]) return;
        if ([r isKindOfClass:[NSArray class]]) self.searchPlaylists = (NSArray *)r;
        [self yx_searchPartLoaded];
    }];
}

- (void)yx_searchPartLoaded {
    if (self.searchPending > 0) self.searchPending--;
    [self renderSearchResults];
}

// 搜索页骨架：Dango 为单一混合列表；旧版保留歌曲/歌手/歌单分段控件。
- (void)buildSearchShell {
    [self clearContent];
    CGFloat W = _content.bounds.size.width;
    UILabel *cap = [[UILabel alloc] initWithFrame:CGRectMake(20, 10, W - 40, 20)];
    cap.text = [NSString stringWithFormat:@"搜索：%@", self.searchKeyword];
    cap.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    cap.textColor = CalenorTheme.secondaryLabelColor;
    cap.lineBreakMode = NSLineBreakByTruncatingTail;
    [_content addSubview:cap];
    if (_usesDangoLayout) {
        self.searchSeg = nil;
        [self renderSearchResults];
        return;
    }
    cap.frame = CGRectMake(20, 6, W - 40, 20);

    UISegmentedControl *seg = [[UISegmentedControl alloc] initWithItems:@[@"歌曲", @"歌手", @"歌单"]];
    seg.frame = CGRectMake(20, 30, MIN(380.0, W - 40), 32);
    seg.selectedSegmentIndex = 0;
    seg.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    if (@available(iOS 13.0, *)) {
        BOOL glassSelSeg = [[CalenorTheme shared] prefersGlassSelectionHighlight];
        seg.selectedSegmentTintColor = glassSelSeg ? [UIColor colorWithWhite:1.0 alpha:0.22] : [[CalenorTheme shared] accentSoftColor];
        if (glassSelSeg) {
            [seg setTitleTextAttributes:@{NSForegroundColorAttributeName: CalenorTheme.labelColor} forState:UIControlStateSelected];
        }
    }
    [seg addTarget:self action:@selector(searchScopeChanged:) forControlEvents:UIControlEventValueChanged];
    [_content addSubview:seg];
    self.searchSeg = seg;
}

- (void)searchScopeChanged:(UISegmentedControl *)seg {
    self.searchScope = seg.selectedSegmentIndex;
    [self renderSearchResults];
}

- (void)buildSearchSuggestionsIn:(UIView *)host {
    UIView *card = [[UIView alloc] initWithFrame:host.bounds];
    card.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    card.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.42];
    card.layer.cornerRadius = 16;
    card.layer.masksToBounds = YES;
    [host addSubview:card];
    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(24, 28, host.bounds.size.width - 48, 24)];
    title.text = @"搜索建议";
    title.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    title.textColor = CalenorTheme.labelColor;
    [card addSubview:title];
    UILabel *sub = [[UILabel alloc] initWithFrame:CGRectMake(24, 56, host.bounds.size.width - 48, 18)];
    sub.text = @"热搜";
    sub.font = [UIFont systemFontOfSize:11 weight:UIFontWeightSemibold];
    sub.textColor = CalenorTheme.tertiaryLabelColor;
    [card addSubview:sub];
    UIActivityIndicatorView *spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    spinner.center = CGPointMake(CGRectGetMidX(host.bounds), CGRectGetMidY(host.bounds) + 24);
    spinner.color = [[CalenorTheme shared] accentColor];
    [spinner startAnimating];
    [card addSubview:spinner];
    __weak typeof(self) wself = self;
    [[CalenorNemApi shared] hotSearch:^(id result, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [spinner stopAnimating];
            [spinner removeFromSuperview];
            NSArray *hot = [result isKindOfClass:[NSArray class]] ? result : @[];
            if (error || hot.count == 0) {
                UILabel *empty = [[UILabel alloc] initWithFrame:CGRectMake(24, 92, host.bounds.size.width - 48, 24)];
                empty.text = @"暂无热搜";
                empty.font = [UIFont systemFontOfSize:13];
                empty.textColor = CalenorTheme.secondaryLabelColor;
                [card addSubview:empty];
                return;
            }
            UIScrollView *scroll = [[UIScrollView alloc] initWithFrame:CGRectMake(12, 82, host.bounds.size.width - 24, host.bounds.size.height - 94)];
            scroll.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            scroll.showsVerticalScrollIndicator = YES;
            if (_usesDangoLayout) {
                scroll.contentInset = UIEdgeInsetsMake(0, 0, [self wbDangoListBottomInset], 0);
                scroll.scrollIndicatorInsets = scroll.contentInset;
            }
            [card addSubview:scroll];
            CGFloat y = 4.0;
            NSInteger rank = 0;
            for (NSDictionary *item in hot) {
                if (![item isKindOfClass:[NSDictionary class]]) continue;
                NSString *word = [item[@"searchWord"] isKindOfClass:[NSString class]] ? item[@"searchWord"] : nil;
                if (word.length == 0) continue;
                rank++;
                UIButton *row = [UIButton buttonWithType:UIButtonTypeCustom];
                row.frame = CGRectMake(12, y, scroll.bounds.size.width - 24, 40);
                row.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
                row.contentEdgeInsets = UIEdgeInsetsMake(12, 0, 0, 0);
                [row setTitle:[NSString stringWithFormat:@"%ld  %@", (long)rank, word] forState:UIControlStateNormal];
                row.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
                row.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
                [row setTitleColor:CalenorTheme.labelColor forState:UIControlStateNormal];
                objc_setAssociatedObject(row, "wb_hot_word", word, OBJC_ASSOCIATION_COPY_NONATOMIC);
                [row addTarget:wself action:@selector(suggestionTapped:) forControlEvents:UIControlEventTouchUpInside];
                [scroll addSubview:row];
                y += 44.0;
            }
            scroll.contentSize = CGSizeMake(scroll.bounds.size.width, y + 8);
            [self applyDangoFontsToView:card];
        });
    }];
}

- (void)suggestionTapped:(UIButton *)button {
    [CalenorUISfx play:CalenorSfxClick];
    NSString *word = objc_getAssociatedObject(button, "wb_hot_word");
    if (_sidebarSearchField) _sidebarSearchField.text = word;
    if (word.length) [self runSearch:word];
}

- (void)renderDangoSearchResults {
    for (UIView *v in _content.subviews) {
        if (v.tag == 0x7A30) [v removeFromSuperview];
    }
    self.trackTable = nil;
    NSMutableArray<NSDictionary *> *items = [NSMutableArray array];
    [self.searchSongs enumerateObjectsUsingBlock:^(NSDictionary *song, NSUInteger idx, __unused BOOL *stop) {
        if ([song isKindOfClass:[NSDictionary class]]) [items addObject:@{@"kind": @"song", @"data": song, @"index": @(idx)}];
    }];
    [self.searchArtists enumerateObjectsUsingBlock:^(NSDictionary *artist, NSUInteger idx, __unused BOOL *stop) {
        if ([artist isKindOfClass:[NSDictionary class]]) [items addObject:@{@"kind": @"artist", @"data": artist, @"index": @(idx)}];
    }];
    [self.searchPlaylists enumerateObjectsUsingBlock:^(NSDictionary *playlist, NSUInteger idx, __unused BOOL *stop) {
        if ([playlist isKindOfClass:[NSDictionary class]]) [items addObject:@{@"kind": @"playlist", @"data": playlist, @"index": @(idx)}];
    }];
    self.mixedSearchItems = items;
    self.tracks = self.searchSongs;
    self.tracksTitle = [NSString stringWithFormat:@"搜索：%@", self.searchKeyword];

    CGFloat W = _content.bounds.size.width;
    UIView *body = [[UIView alloc] initWithFrame:CGRectMake(0, 38, W, _content.bounds.size.height - 38)];
    body.tag = 0x7A30;
    body.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [_content addSubview:body];
    if (items.count == 0) {
        if (self.searchPending > 0) [self showPlaceholder:@"搜索中…" in:body];
        else [self buildSearchSuggestionsIn:body];
        return;
    }
    UITableView *tv = [[UITableView alloc] initWithFrame:body.bounds style:UITableViewStylePlain];
    tv.dataSource = self;
    tv.delegate = self;
    tv.rowHeight = 44.0;
    tv.contentInset = UIEdgeInsetsMake(22.0, 0, [self wbDangoListBottomInset], 0);
    tv.scrollIndicatorInsets = tv.contentInset;
    tv.backgroundColor = UIColor.clearColor;
    tv.separatorStyle = UITableViewCellSeparatorStyleNone;
    tv.showsVerticalScrollIndicator = YES;
    tv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [body addSubview:tv];
    self.trackTable = tv;
    [tv reloadData]; [tv layoutIfNeeded]; // 数据到位后立即刷新布局，避免首帧行数/高度未失效、要下拉才刷出
    [self applyDangoFontsToView:_content];
}

// 单一渲染入口：三路结果谁先到都重画一次（幂等，便宜），切分段也是它。
- (void)renderSearchResults {
    if (_usesDangoLayout) { [self renderDangoSearchResults]; return; }
    if (self.searchKeyword.length == 0 || !self.searchSeg) return;
    [self.searchSeg setTitle:[NSString stringWithFormat:@"歌曲 %lu", (unsigned long)self.searchSongs.count] forSegmentAtIndex:0];
    [self.searchSeg setTitle:[NSString stringWithFormat:@"歌手 %lu", (unsigned long)self.searchArtists.count] forSegmentAtIndex:1];
    [self.searchSeg setTitle:[NSString stringWithFormat:@"歌单 %lu", (unsigned long)self.searchPlaylists.count] forSegmentAtIndex:2];

    for (UIView *v in _content.subviews) {
        if (v.tag == 0x7A30) [v removeFromSuperview];
    }
    self.trackTable = nil;
    CGFloat W = _content.bounds.size.width;
    UIView *body = [[UIView alloc] initWithFrame:CGRectMake(0, 70, W, _content.bounds.size.height - 70)];
    body.tag = 0x7A30;
    body.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [_content addSubview:body];

    NSInteger scope = self.searchScope;
    NSArray *data = (scope == 0) ? self.searchSongs
                   : ((scope == 1) ? self.searchArtists : self.searchPlaylists);
    if (data.count == 0) {
        if (self.searchPending > 0) [self showPlaceholder:@"搜索中…" in:body];
        else if (scope == 0) [self showPlaceholder:@"没有找到歌曲" in:body];
        else if (scope == 1) [self showPlaceholder:@"没有找到歌手\n换个关键词或去掉限定词试试" in:body];
        else [self showPlaceholder:@"没有找到歌单\n换个关键词或去掉限定词试试" in:body];
        return;
    }
    if (scope == 0) {
        self.tracks = self.searchSongs;
        self.tracksTitle = [NSString stringWithFormat:@"搜索：%@", self.searchKeyword];
        UITableView *tv = [[UITableView alloc] initWithFrame:body.bounds style:UITableViewStylePlain];
        tv.dataSource = self;
        tv.delegate = self;
        tv.rowHeight = ([UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad) ? 88.0 : 56.0;
        tv.contentInset = UIEdgeInsetsMake(12.0, 16.0, (([UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad) ? 64.0 : 56.0) + 8.0, 16.0);
        tv.scrollIndicatorInsets = tv.contentInset;
        tv.backgroundColor = UIColor.clearColor;
        tv.separatorStyle = UITableViewCellSeparatorStyleNone;
        tv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [body addSubview:tv];
        self.trackTable = tv;
        [tv reloadData]; [tv layoutIfNeeded];
    } else if (scope == 1) {
        [self buildArtistRows:self.searchArtists in:body];
    } else {
        UIScrollView *sv = [[UIScrollView alloc] initWithFrame:body.bounds];
        sv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        sv.showsVerticalScrollIndicator = NO;
        [body addSubview:sv];
        [self layoutGrid:self.searchPlaylists in:sv];
    }
}

// 歌手行：头像 + 名称（别名）+ 单曲/专辑数 → 点进该歌手歌曲列表
- (void)buildArtistRows:(NSArray<NSDictionary *> *)artists in:(UIView *)host {
    UIScrollView *sv = [[UIScrollView alloc] initWithFrame:host.bounds];
    sv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    sv.showsVerticalScrollIndicator = NO;
    [host addSubview:sv];
    CGFloat W = host.bounds.size.width;
    CGFloat y = 4.0;
    for (NSDictionary *a in artists) {
        if (![a isKindOfClass:[NSDictionary class]]) continue;
        NSString *name = [a[@"name"] isKindOfClass:[NSString class]] ? a[@"name"] : nil;
        if (name.length == 0) continue;
        UIButton *row = [UIButton buttonWithType:UIButtonTypeCustom];
        row.frame = CGRectMake(12, y, W - 24, 64);
        row.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.06];
        row.layer.cornerRadius = 12.0;
        row.layer.masksToBounds = YES;
        if ([row.layer respondsToSelector:@selector(setCornerCurve:)]) row.layer.cornerCurve = kCACornerCurveContinuous;

        UIImageView *av = [[UIImageView alloc] initWithFrame:CGRectMake(10, 10, CalenorWbDangoBarCover, CalenorWbDangoBarCover)];
        av.layer.cornerRadius = 22.0;
        av.layer.masksToBounds = YES;
        av.contentMode = UIViewContentModeScaleAspectFill;
        av.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.28];
        av.tintColor = CalenorTheme.tertiaryLabelColor;
        av.image = [UIImage systemImageNamed:@"person.fill"];
        av.userInteractionEnabled = NO;
        NSString *pic = [a[@"picUrl"] isKindOfClass:[NSString class]] ? a[@"picUrl"] : nil;
        if (pic.length) CalenorWbLoadImage(av, [pic stringByAppendingString:@"?param=88y88"]);
        [row addSubview:av];

        UILabel *nm = [[UILabel alloc] initWithFrame:CGRectMake(66, 11, W - 66 - 46, 24)];
        NSString *alias = @"";
        id al = a[@"alias"];
        if ([al isKindOfClass:[NSArray class]] && [(NSArray *)al count]) {
            alias = [NSString stringWithFormat:@"（%@）", [(NSArray *)al componentsJoinedByString:@"/"]];
        }
        nm.text = [name stringByAppendingString:alias];
        nm.font = [UIFont systemFontOfSize:15.5 weight:UIFontWeightSemibold];
        nm.textColor = CalenorTheme.labelColor;
        nm.lineBreakMode = NSLineBreakByTruncatingTail;
        [row addSubview:nm];

        UILabel *sub = [[UILabel alloc] initWithFrame:CGRectMake(66, 35, W - 66 - 46, 18)];
        long long songs = [a[@"musicCount"] respondsToSelector:@selector(longLongValue)] ? [a[@"musicCount"] longLongValue] : 0;
        long long albums = [a[@"albumSize"] respondsToSelector:@selector(longLongValue)] ? [a[@"albumSize"] longLongValue] : 0;
        if (songs <= 0 && [a[@"songCount"] respondsToSelector:@selector(longLongValue)]) songs = [a[@"songCount"] longLongValue];
        NSMutableArray *bits = [NSMutableArray arrayWithObject:@"歌手"];
        if (songs > 0) [bits addObject:[NSString stringWithFormat:@"%lld 首", songs]];
        if (albums > 0) [bits addObject:[NSString stringWithFormat:@"%lld 张专辑", albums]];
        sub.text = [bits componentsJoinedByString:@" · "];
        sub.font = [UIFont systemFontOfSize:11.5];
        sub.textColor = CalenorTheme.secondaryLabelColor;
        [row addSubview:sub];

        UIImageView *chev = [[UIImageView alloc] initWithFrame:CGRectMake(W - 24 - 30, 20, 24, 24)];
        chev.image = [UIImage systemImageNamed:@"chevron.right"];
        chev.tintColor = CalenorTheme.tertiaryLabelColor;
        chev.userInteractionEnabled = NO;
        [row addSubview:chev];

        objc_setAssociatedObject(row, "wb_artist", a, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [row addTarget:self action:@selector(yx_artistRowTapped:) forControlEvents:UIControlEventTouchUpInside];
        [sv addSubview:row];
        y += 72.0;
    }
    sv.contentSize = CGSizeMake(W, y + 8.0);
}

- (void)yx_artistRowTapped:(UIButton *)b {
    NSDictionary *a = objc_getAssociatedObject(b, "wb_artist");
    long long aid = [a[@"id"] respondsToSelector:@selector(longLongValue)] ? [a[@"id"] longLongValue] : 0;
    NSString *name = [a[@"name"] isKindOfClass:[NSString class]] ? a[@"name"] : @"歌手";
    if (aid <= 0) return;
    [self openArtist:aid name:name];
}

// 歌手页：拉该歌手歌曲（时间排序），直接进播放队列
- (void)openArtist:(long long)aid name:(NSString *)name {
    self.dataRequestSeq += 1;
    NSUInteger dataSeq = self.dataRequestSeq;
    [self clearContent];
    self.detail = nil;
    [self showPlaceholder:[NSString stringWithFormat:@"加载 %@ 的歌曲…", name] in:_content];
    __weak typeof(self) wself = self;
    [[CalenorNemApi shared] artistSongs:aid limit:50 offset:0 completion:^(id r, NSError *e) {
        __strong typeof(wself) self = wself;
        if (!self || dataSeq != self.dataRequestSeq || self.detail) return;
        [self clearContent];
        if (![r isKindOfClass:[NSArray class]] || [(NSArray *)r count] == 0) {
            [self showPlaceholder:(e ? e.localizedDescription : @"该歌手的歌曲暂时拉不到") in:_content];
            return;
        }
        [self buildTrackList:(NSArray *)r title:[NSString stringWithFormat:@"%@ · 歌曲", name]];
    }];
}

#pragma mark - 歌单详情（示例图：大封面 + 信息 + 播放按钮 + 曲目列表）

- (NSString *)detailViewModeKeyForPlaylist:(long long)pid {
    return pid > 0 ? [NSString stringWithFormat:@"music_detail_view_mode_%lld", pid] : @"music_detail_view_mode_global";
}

- (void)saveDetailViewMode {
    long long pid = [self.detail[@"id"] respondsToSelector:@selector(longLongValue)] ? [self.detail[@"id"] longLongValue] : 0;
    [[CalenorConfig shared] setBool:self.detailViewModeList forKey:[self detailViewModeKeyForPlaylist:pid]];
}

// R32P1：参考总数优先 trackIds.count，其次 trackCount；不响应 all 接口内的 count 字段。
static NSInteger WbReferenceTrackTotal(NSDictionary *pl) {
    if (![pl isKindOfClass:[NSDictionary class]]) return 0;
    NSArray *tids = pl[@"trackIds"];
    if ([tids isKindOfClass:[NSArray class]] && tids.count > 0) return (NSInteger)tids.count;
    if ([pl[@"trackCount"] respondsToSelector:@selector(integerValue)]) return [pl[@"trackCount"] integerValue];
    return 0;
}

// R32P1：曲目数文案。N<M 时必须显示「已加载 N / 共 M 首」，不骗用户；触顶 3000 标「已加载前 3000 首」。
static NSString *WbTrackCountLabel(NSDictionary *pl, NSInteger loaded) {
    NSInteger ref = WbReferenceTrackTotal(pl);
    if (loaded >= 3000) return @"已加载前 3000 首";
    if (ref > 0 && loaded < ref) return [NSString stringWithFormat:@"已加载 %ld / 共 %ld 首", (long)loaded, (long)ref];
    return [NSString stringWithFormat:@"%ld 首", (long)loaded];
}

- (void)openPlaylist:(long long)pid fallbackName:(NSString *)name {
    [self stashCurrentPageIfCacheable];
    self.detailRequestSeq += 1;
    NSUInteger detailSeq = self.detailRequestSeq;
    CalenorWbTab originTab = self.tab;
    self.searchRequestSeq += 1;
    self.searchKeyword = nil;
    self.searchPending = 0;
    self.searchActive = NO;
    [self clearContent];
    self.detail = @{}; // 进入详情模式（加载中）
    self.searchActive = NO;
    self.detailFilter = @"";
    self.detailViewModeList = [[CalenorConfig shared] boolForKey:[self detailViewModeKeyForPlaylist:pid] default:YES];
    if (_usesDangoLayout) {
        [CalenorTheme shared].musicLastPage = [NSString stringWithFormat:@"playlist:%lld", pid];
    }
    [self layoutNavItems];
    [self showPlaceholder:@"加载歌单…" in:_content];
    __weak typeof(self) wself = self;
    [[CalenorNemApi shared] playlistDetail:pid completion:^(id result, NSError *error) {
        __strong typeof(wself) self = wself;
        if (!self || detailSeq != self.detailRequestSeq || self.tab != originTab || self.detail == nil) return;
        if (![result isKindOfClass:[NSDictionary class]]) {
            [self clearContent];
            [self showPlaceholder:error ? error.localizedDescription : @"歌单加载失败" in:_content];
            return;
        }
        // r13：按 trackIds 官方顺序重排。playlist.tracks 在部分集群/超大歌单里会是抽样子集或
        // 与 trackIds 不一致，直接拿去当队列就会“听着像随机”。trackIds 是歌单真实排序，用它兜底。
        NSInteger refTotal = WbReferenceTrackTotal(result);
        NSInteger detailTracks = [result[@"tracks"] isKindOfClass:[NSArray class]] ? (NSInteger)[result[@"tracks"] count] : 0;
        NSInteger tidCount = [result[@"trackIds"] isKindOfClass:[NSArray class]] ? (NSInteger)[result[@"trackIds"] count] : 0;
        [CalenorNemApi playlistAuditNote:[NSString stringWithFormat:@"playlist pid=%lld ①trackCount=%ld ②trackIds=%ld detailTracks=%ld",
            pid, (long)refTotal, (long)tidCount, (long)detailTracks]];
        self.detail = [self yx_orderedPlaylistDetail:result];
        [self buildDetail];
        // R32D：详情接口的 tracks 只有首屏约 10 条（全量在 trackIds/trackCount），
        // 二级歌单页必须再拉全量把 tracks 覆盖掉，否则和首页歌单一样只显示十来首。
        // 覆盖前校验 pid 未变，防止用户已切走时把旧歌单的全量列表糊到新页面上。
        [[CalenorNemApi shared] playlistAllTracks:pid referenceTotal:refTotal completion:^(id all, NSError *ea) {
            __strong typeof(wself) sf = wself;
            if (!sf || detailSeq != sf.detailRequestSeq || sf.tab != originTab || sf.detail == nil) return;
            NSInteger fetched = [all isKindOfClass:[NSArray class]] ? (NSInteger)[all count] : 0;
            if (![all isKindOfClass:[NSArray class]] || fetched == 0) { // 异常就保留首屏
                [CalenorNemApi playlistAuditNote:[NSString stringWithFormat:@"playlist pid=%lld ③fetched=0 err=%@",
                    pid, ea.localizedDescription ?: @"empty"]];
                return;
            }
            id cur = sf.detail[@"id"];
            long long curPid = [cur respondsToSelector:@selector(longLongValue)] ? [cur longLongValue] : 0;
            if (curPid != pid) return;
            NSMutableDictionary *out = sf.detail ? [sf.detail mutableCopy] : [NSMutableDictionary dictionary];
            out[@"tracks"] = all;
            sf.detail = out;
            [sf buildDetail];
            NSInteger dataCount = (NSInteger)sf.tracks.count;
            [CalenorNemApi playlistAuditNote:[NSString stringWithFormat:@"playlist pid=%lld ③fetched=%ld ④data=%ld ⑤rows=%ld ①refTotal=%ld",
                pid, (long)fetched, (long)dataCount, (long)(sf.trackTable ? [sf.trackTable numberOfRowsInSection:0] : dataCount), (long)refTotal]];
        }];
    }];
}

// r13：歌单详情 → 队列顺序校正（trackIds 为准）。tracks 里缺的 id 不补拉，只保证已有曲目的相对顺序。
- (NSDictionary *)yx_orderedPlaylistDetail:(NSDictionary *)pl {
    if (![pl isKindOfClass:[NSDictionary class]]) return pl;
    NSArray *tracks = pl[@"tracks"];
    NSArray *tids = pl[@"trackIds"];
    if (![tracks isKindOfClass:[NSArray class]] || tracks.count == 0) return pl;
    if (![tids isKindOfClass:[NSArray class]] || tids.count == 0) return pl;

    NSMutableDictionary<NSNumber *, NSDictionary *> *byId = [NSMutableDictionary dictionary];
    for (NSDictionary *t in tracks) {
        id tid = t[@"id"];
        if ([tid respondsToSelector:@selector(longLongValue)]) byId[@([tid longLongValue])] = t;
    }
    NSMutableArray<NSDictionary *> *ordered = [NSMutableArray arrayWithCapacity:tracks.count];
    NSMutableSet<NSNumber *> *used = [NSMutableSet set];
    for (NSDictionary *ti in tids) {
        id tid = ti[@"id"];
        if (![tid respondsToSelector:@selector(longLongValue)]) continue;
        NSNumber *key = @([tid longLongValue]);
        NSDictionary *t = byId[key];
        if (t && ![used containsObject:key]) { [ordered addObject:t]; [used addObject:key]; }
    }
    // trackIds 里没有但 tracks 里有的（老接口字段不全）追加在尾部，不丢歌
    for (NSDictionary *t in tracks) {
        id tid = t[@"id"];
        if (![tid respondsToSelector:@selector(longLongValue)]) { [ordered addObject:t]; continue; }
        NSNumber *key = @([tid longLongValue]);
        if (![used containsObject:key]) { [ordered addObject:t]; [used addObject:key]; }
    }
    if (ordered.count == 0 || ordered.count != tracks.count) return pl; // 结构异常就原样用
    NSMutableDictionary *out = [pl mutableCopy];
    out[@"tracks"] = ordered;
    return out;
}

- (void)buildDangoDetail {
    [self clearContent];
    NSDictionary *pl = self.detail;
    CGFloat W = _content.bounds.size.width;
    BOOL narrowDetail = W < 520.0;
    CGFloat coverSize = CalenorWbDangoDetailCover;
    CGFloat coverX = narrowDetail ? 16.0 : 24.0;
    CGFloat coverY = narrowDetail ? 16.0 : 20.0;
    NSArray *sourceTracks = [pl[@"tracks"] isKindOfClass:[NSArray class]] ? pl[@"tracks"] : @[];
    self.allTracks = sourceTracks;
    self.tracks = sourceTracks;
    self.tracksTitle = [pl[@"name"] isKindOfClass:[NSString class]] ? pl[@"name"] : @"歌单";

    UIImageView *cov = [[UIImageView alloc] initWithFrame:CGRectMake(coverX, coverY, coverSize, coverSize)];
    cov.contentMode = UIViewContentModeScaleAspectFill;
    cov.layer.cornerRadius = 12;
    cov.layer.masksToBounds = YES;
    cov.backgroundColor = [UIColor colorWithWhite:1 alpha:0.35];
    cov.tintColor = CalenorTheme.tertiaryLabelColor;
    NSString *pic = [pl[@"coverImgUrl"] isKindOfClass:[NSString class]] ? pl[@"coverImgUrl"] : nil;
    CalenorWbLoadImage(cov, pic.length ? CalenorWbCoverVariant(pic, 300) : nil);
    [_content addSubview:cov];

    CGFloat ix = coverX + coverSize + (narrowDetail ? 12.0 : 18.0);
    UILabel *name = [[UILabel alloc] initWithFrame:CGRectMake(ix, narrowDetail ? 16.0 : 18.0, W - ix - (narrowDetail ? 16.0 : 24.0), narrowDetail ? 40.0 : 30.0)];
    name.text = self.tracksTitle;
    name.font = [UIFont systemFontOfSize:narrowDetail ? 18.0 : 22.0 weight:UIFontWeightBold];
    name.textColor = CalenorTheme.labelColor;
    name.numberOfLines = narrowDetail ? 2 : 1;
    name.lineBreakMode = NSLineBreakByTruncatingTail;
    [_content addSubview:name];

    UILabel *meta = [[UILabel alloc] initWithFrame:CGRectMake(ix, narrowDetail ? 58.0 : 50.0, W - ix - (narrowDetail ? 16.0 : 24.0), narrowDetail ? 28.0 : 16.0)];
    id creator = pl[@"creator"];
    NSString *creatorName = ([creator isKindOfClass:[NSDictionary class]] &&
                             [creator[@"nickname"] isKindOfClass:[NSString class]]) ? creator[@"nickname"] : @"网易云";
    meta.text = [NSString stringWithFormat:@"%@ · %@", creatorName, WbTrackCountLabel(pl, (NSInteger)sourceTracks.count)];
    meta.font = [UIFont systemFontOfSize:narrowDetail ? 10.0 : 11.0 weight:UIFontWeightSemibold];
    meta.textColor = CalenorTheme.secondaryLabelColor;
    meta.numberOfLines = narrowDetail ? 2 : 1;
    [_content addSubview:meta];

    UIButton *playAll = [UIButton buttonWithType:UIButtonTypeCustom];
    playAll.frame = CGRectMake(ix, narrowDetail ? 90.0 : 74.0, narrowDetail ? 96.0 : 104.0, 30);
    playAll.layer.cornerRadius = 15;
    playAll.layer.masksToBounds = YES;
    [playAll setImage:[UIImage systemImageNamed:@"play.fill"] forState:UIControlStateNormal];
    [playAll setTitle:@" 播放全部" forState:UIControlStateNormal];
    playAll.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    playAll.titleEdgeInsets = UIEdgeInsetsMake(2.0, 0.0, -2.0, 0.0);
    playAll.imageEdgeInsets = UIEdgeInsetsMake(2.0, 0.0, -2.0, 0.0);
    if ([[CalenorTheme shared] glassEnabled]) {
        BOOL glassSelPlay = [[CalenorTheme shared] prefersGlassSelectionHighlight];
        playAll.backgroundColor = UIColor.clearColor;
        UIColor *fg = glassSelPlay ? CalenorTheme.labelColor : [[CalenorTheme shared] accentColor];
        [playAll setTitleColor:fg forState:UIControlStateNormal];
        playAll.tintColor = fg;
        [[CalenorTheme shared] applyGlassToPanel:playAll material:CalenorThemeMaterialSettingsBlock];
    } else {
        playAll.backgroundColor = [[CalenorTheme shared] accentColor];
        [playAll setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        playAll.tintColor = UIColor.whiteColor;
    }
    [playAll addTarget:self action:@selector(playAllTapped) forControlEvents:UIControlEventTouchUpInside];
    [_content addSubview:playAll];

    CGFloat toolbarY = narrowDetail ? 132.0 : 122.0;
    CGFloat listY = narrowDetail ? 204.0 : 154.0;
    UITextField *filter = [[UITextField alloc] initWithFrame:narrowDetail
        ? CGRectMake(16, toolbarY, W - 32, 28)
        : CGRectMake(24, toolbarY, 150, 26)];
    filter.placeholder = @"筛选歌曲";
    filter.font = [UIFont systemFontOfSize:11.5];
    filter.textColor = CalenorTheme.labelColor;
    filter.tintColor = [[CalenorTheme shared] accentColor];
    filter.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.42];
    filter.layer.cornerRadius = 13;
    filter.layer.masksToBounds = YES;
    filter.leftViewMode = UITextFieldViewModeAlways;
    UIImageView *mag = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"magnifyingglass"]];
    mag.tintColor = CalenorTheme.tertiaryLabelColor;
    mag.frame = CGRectMake(9, 5, 16, 16);
    filter.leftView = mag;
    filter.text = self.detailFilter;
    [filter addTarget:self action:@selector(detailFilterChanged:) forControlEvents:UIControlEventEditingChanged];
    [_content addSubview:filter];
    self.detailFilterField = filter;

    UIButton *locate = [UIButton buttonWithType:UIButtonTypeCustom];
    CGFloat locateW = narrowDetail ? (W - 32.0 - 10.0 - (W < 360.0 ? 110.0 : 132.0)) : 100.0;
    locate.frame = narrowDetail
        ? CGRectMake(16, toolbarY + 36.0, locateW, 28)
        : CGRectMake(184, toolbarY, 100, 26);
    [locate setTitle:@"定位当前歌曲" forState:UIControlStateNormal];
    locate.titleLabel.font = [UIFont systemFontOfSize:narrowDetail ? 9.5 : 11.0 weight:UIFontWeightMedium];
    locate.titleLabel.adjustsFontSizeToFitWidth = YES;
    locate.titleLabel.minimumScaleFactor = 0.7;
    [locate setTitleColor:CalenorTheme.secondaryLabelColor forState:UIControlStateNormal];
    locate.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.42];
    locate.layer.cornerRadius = 13;
    locate.layer.masksToBounds = YES;
    [locate addTarget:self action:@selector(locateCurrentTrack) forControlEvents:UIControlEventTouchUpInside];
    [_content addSubview:locate];

    UISegmentedControl *viewSwitch = [[UISegmentedControl alloc] initWithItems:@[@"列表", @"封面墙"]];
    CGFloat switchW = narrowDetail ? (W < 360.0 ? 110.0 : 132.0) : 132.0;
    viewSwitch.frame = narrowDetail
        ? CGRectMake(W - 16.0 - switchW, toolbarY + 36.0, switchW, 28)
        : CGRectMake(W - 24 - 132, toolbarY, 132, 26);
    viewSwitch.selectedSegmentIndex = self.detailViewModeList ? 0 : 1;
    if (@available(iOS 13.0, *)) viewSwitch.selectedSegmentTintColor = [[CalenorTheme shared] prefersGlassSelectionHighlight] ? [UIColor colorWithWhite:1.0 alpha:0.22] : [[CalenorTheme shared] accentSoftColor];
    [viewSwitch addTarget:self action:@selector(detailViewChanged:) forControlEvents:UIControlEventValueChanged];
    [_content addSubview:viewSwitch];
    self.detailViewSwitch = viewSwitch;

    if (self.detailViewModeList) {
        UITableView *tv = [[UITableView alloc] initWithFrame:CGRectMake(0, listY, W, _content.bounds.size.height - listY)
                                                      style:UITableViewStylePlain];
        tv.dataSource = self;
        tv.delegate = self;
        tv.rowHeight = 44.0;
        tv.contentInset = UIEdgeInsetsMake(22.0, 0, [self wbDangoListBottomInset], 0);
        tv.scrollIndicatorInsets = tv.contentInset;
        tv.backgroundColor = UIColor.clearColor;
        tv.separatorStyle = UITableViewCellSeparatorStyleNone;
        tv.showsVerticalScrollIndicator = YES;
        tv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [_content addSubview:tv];
        self.trackTable = tv;
        [tv reloadData]; [tv layoutIfNeeded];
    } else {
        UIScrollView *grid = [[UIScrollView alloc] initWithFrame:CGRectMake(0, listY, W, _content.bounds.size.height - listY)];
        grid.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        grid.contentInset = UIEdgeInsetsMake(0, 0, [self wbDangoListBottomInset], 0);
        grid.scrollIndicatorInsets = grid.contentInset;
        grid.tag = 0xD100;
        [_content addSubview:grid];
        [self layoutTrackCoverWall:self.tracks in:grid];
    }
    [self applyDangoFontsToView:_content];
    [self updateSelectedPillAnimated:YES];
}

- (void)detailFilterChanged:(UITextField *)field {
    self.detailFilter = field.text ?: @"";
    NSMutableArray *filtered = [NSMutableArray array];
    NSString *key = self.detailFilter.lowercaseString;
    for (NSDictionary *track in self.allTracks) {
        if (![track isKindOfClass:[NSDictionary class]]) continue;
        NSString *title = CalenorWbStringValue(track[@"name"]) ?: @"";
        NSString *artists = CalenorWbArtistText(track);
        if (key.length == 0 || [title.lowercaseString containsString:key] || [artists.lowercaseString containsString:key]) {
            [filtered addObject:track];
        }
    }
    self.tracks = filtered;
    if (self.trackTable) {
        CalenorPanelPerfScopeEnter(CalenorPanelPerfTagReloadData);
        [self.trackTable reloadData];
        CalenorPanelPerfScopeExit(CalenorPanelPerfTagReloadData);
    }
    UIScrollView *grid = (UIScrollView *)[_content viewWithTag:0xD100];
    if (grid) {
        [grid.subviews makeObjectsPerformSelector:@selector(removeFromSuperview)];
        [self layoutTrackCoverWall:self.tracks in:grid];
    }
}

- (void)detailViewChanged:(UISegmentedControl *)seg {
    if (_usesDangoLayout) [CalenorUISfx play:CalenorSfxClick];
    self.detailViewModeList = (seg.selectedSegmentIndex == 0);
    [self saveDetailViewMode];
    [self buildDangoDetail];
}

- (void)locateCurrentTrack {
    CalenorPlaybackStore *s = [CalenorPlaybackStore shared];
    if (!self.detailViewModeList) {
        self.detailViewModeList = YES;
        [self saveDetailViewMode];
        [self buildDangoDetail];
    }
    NSInteger row = NSNotFound;
    for (NSInteger i = 0; i < (NSInteger)self.tracks.count; i++) {
        id tid = self.tracks[i][@"id"];
        if ([tid respondsToSelector:@selector(longLongValue)] && [tid longLongValue] == s.trackId) { row = i; break; }
    }
    if (row != NSNotFound && self.trackTable) {
        [self.trackTable scrollToRowAtIndexPath:[NSIndexPath indexPathForRow:row inSection:0]
                              atScrollPosition:UITableViewScrollPositionMiddle animated:YES];
    } else {
        [CalenorToastView showToast:@"当前歌曲不在这个列表里" isError:NO];
    }
}

- (void)layoutTrackCoverWall:(NSArray<NSDictionary *> *)tracks in:(UIScrollView *)grid {
    [grid.subviews makeObjectsPerformSelector:@selector(removeFromSuperview)];
    CGFloat W = grid.bounds.size.width;
    CGFloat gap = CalenorWbDangoGridGap;
    NSInteger cols = 1;
    CGFloat cw = W, margin = 0.0;
    CalenorWbDangoGridMetrics(W, &cols, &cw, &margin);
    CGFloat ch = cw + 46.0;
    for (NSInteger i = 0; i < (NSInteger)tracks.count; i++) {
        NSDictionary *track = tracks[i];
        NSInteger row = i / cols, col = i % cols;
        UIView *cell = [[UIView alloc] initWithFrame:CGRectMake(margin + col * (cw + gap), row * (ch + gap), cw, ch)];
        UIImageView *cover = [[UIImageView alloc] initWithFrame:CGRectMake(0, 0, cw, cw)];
        cover.contentMode = UIViewContentModeScaleAspectFill;
        cover.layer.cornerRadius = 12;
        cover.layer.masksToBounds = YES;
        cover.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.35];
        cover.tintColor = CalenorTheme.tertiaryLabelColor;
        NSString *pic = CalenorWbTrackCoverURL(track);
        CalenorWbLoadImage(cover, pic.length ? CalenorWbCoverVariant(pic, 300) : nil);
        [cell addSubview:cover];
        UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(2, cw + 5, cw - 4, 30)];
        title.font = [UIFont systemFontOfSize:12];
        title.textColor = CalenorTheme.labelColor;
        title.numberOfLines = 2;
        title.lineBreakMode = NSLineBreakByTruncatingTail;
        NSMutableParagraphStyle *ps = [[NSMutableParagraphStyle alloc] init];
        ps.lineSpacing = 3.0;
        title.attributedText = [[NSAttributedString alloc] initWithString:([track[@"name"] isKindOfClass:[NSString class]] ? track[@"name"] : @"未知曲目")
                                                               attributes:@{NSFontAttributeName: CalenorWbUIFont(12, UIFontWeightRegular),
                                                                            NSForegroundColorAttributeName: CalenorTheme.labelColor,
                                                                            NSParagraphStyleAttributeName: ps}];
        [cell addSubview:title];
        objc_setAssociatedObject(cell, "wb_track_index", @(i), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(trackCoverTapped:)];
        [cell addGestureRecognizer:tap];
        [grid addSubview:cell];
    }
    NSInteger rows = (tracks.count + cols - 1) / cols;
    grid.contentSize = CGSizeMake(W, rows * (ch + gap));
}

- (void)trackCoverTapped:(UITapGestureRecognizer *)g {
    if (_usesDangoLayout) [CalenorUISfx play:CalenorSfxClick];
    NSNumber *index = objc_getAssociatedObject(g.view, "wb_track_index");
    if (!index || index.integerValue >= (NSInteger)self.tracks.count) return;
    NSInteger playIndex = index.integerValue;
    NSArray *queue = self.tracks;
    if (self.allTracks.count) {
        long long tid = [self.tracks[playIndex][@"id"] longLongValue];
        for (NSInteger i = 0; i < (NSInteger)self.allTracks.count; i++) {
            if ([self.allTracks[i][@"id"] longLongValue] == tid) { queue = self.allTracks; playIndex = i; break; }
        }
    }
    [[CalenorPlayerEngine shared] playQueue:queue startIndex:playIndex queueTitle:self.tracksTitle];
}

- (void)buildDetail {
    if (_usesDangoLayout) { [self buildDangoDetail]; return; }
    [self clearContent];
    NSDictionary *pl = self.detail;
    CGFloat W = _content.bounds.size.width;

    // v1.8.0 对齐参考图2：顶部左上返回；封面「适中偏小」随内容宽自适应；右侧歌单信息列；下方歌曲列表。
    UIButton *back = [UIButton buttonWithType:UIButtonTypeCustom];
    back.frame = CGRectMake(12, 0, 66, 30);
    [back setImage:[UIImage systemImageNamed:@"chevron.left"] forState:UIControlStateNormal];
    [back setTitle:@" 返回" forState:UIControlStateNormal];
    back.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    [back setTitleColor:[[CalenorTheme shared] accentColor] forState:UIControlStateNormal];
    back.tintColor = [[CalenorTheme shared] accentColor];
    back.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    [back addTarget:self action:@selector(detailBack) forControlEvents:UIControlEventTouchUpInside];
    [_content addSubview:back];

    BOOL padDetail = ([UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad);
    CGFloat covS = padDetail ? 96.0 : MIN(64.0, MAX(56.0, W - 176.0));
    CGFloat covY = 30.0;
    UIImageView *cov = [[UIImageView alloc] initWithFrame:CGRectMake(20, covY, covS, covS)];
    cov.contentMode = UIViewContentModeScaleAspectFit;
    cov.layer.cornerRadius = 12;
    cov.layer.masksToBounds = YES;
    cov.backgroundColor = [UIColor colorWithWhite:1 alpha:0.35];
    cov.tintColor = CalenorTheme.tertiaryLabelColor;
    NSString *pic = [pl[@"coverImgUrl"] isKindOfClass:[NSString class]] ? pl[@"coverImgUrl"] : nil;
    CalenorWbLoadImage(cov, pic.length ? CalenorWbCoverVariant(pic, 300) : nil);
    [_content addSubview:cov];

    CGFloat ix = 20 + covS + 14.0;
    NSArray *tracks = [pl[@"tracks"] isKindOfClass:[NSArray class]] ? pl[@"tracks"] : @[];
    UILabel *name = [[UILabel alloc] initWithFrame:CGRectMake(ix, covY, W - ix - 20, 44)];
    name.text = [pl[@"name"] isKindOfClass:[NSString class]] ? pl[@"name"] : @"歌单";
    name.font = [UIFont systemFontOfSize:18 weight:UIFontWeightBold];
    name.textColor = CalenorTheme.labelColor;
    name.numberOfLines = 2;
    name.adjustsFontSizeToFitWidth = YES;
    name.minimumScaleFactor = 0.8;
    [_content addSubview:name];

    id creator = pl[@"creator"];
    NSString *creatorName = ([creator isKindOfClass:[NSDictionary class]] &&
                             [creator[@"nickname"] isKindOfClass:[NSString class]]) ? creator[@"nickname"] : nil;
    UILabel *meta = [[UILabel alloc] initWithFrame:CGRectMake(ix, covY + 44, W - ix - 20, 16)];
    meta.text = [NSString stringWithFormat:@"%@ · %@ · 顺序播放",
                 creatorName.length ? creatorName : @"网易云", WbTrackCountLabel(pl, (NSInteger)tracks.count)];
    meta.font = [UIFont systemFontOfSize:12];
    meta.textColor = CalenorTheme.secondaryLabelColor;
    [_content addSubview:meta];

    UIButton *playAll = [UIButton buttonWithType:UIButtonTypeCustom];
    playAll.frame = CGRectMake(ix, covY + 62, 116, 30);
    playAll.layer.cornerRadius = 15;
    playAll.layer.masksToBounds = YES;
    [playAll setImage:[UIImage systemImageNamed:@"play.fill"] forState:UIControlStateNormal];
    [playAll setTitle:@" 播放歌单" forState:UIControlStateNormal];
    playAll.titleLabel.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightSemibold];
    // 播放歌单胶囊文字/图标整体下移 2pt（哥反馈字略偏上）
    playAll.titleEdgeInsets = UIEdgeInsetsMake(2.0, 0.0, -2.0, 0.0);
    playAll.imageEdgeInsets = UIEdgeInsetsMake(2.0, 0.0, -2.0, 0.0);
    if ([[CalenorTheme shared] glassEnabled]) {
        // 播放歌单胶囊同步液态玻璃（不再是一整块纯强调色）
        playAll.backgroundColor = UIColor.clearColor;
        UIColor *playFG = [[CalenorTheme shared] prefersGlassSelectionHighlight] ? CalenorTheme.labelColor : [[CalenorTheme shared] accentColor];
        [playAll setTitleColor:playFG forState:UIControlStateNormal];
        playAll.tintColor = playFG;
        [[CalenorTheme shared] applyGlassToPanel:playAll material:CalenorThemeMaterialSettingsBlock];
    } else {
        playAll.backgroundColor = [[CalenorTheme shared] accentColor];
        [playAll setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        playAll.tintColor = UIColor.whiteColor;
    }
    [playAll addTarget:self action:@selector(playAllTapped) forControlEvents:UIControlEventTouchUpInside];
    [_content addSubview:playAll];

    self.allTracks = tracks;
    self.tracks = tracks;
    self.tracksTitle = name.text;
    CGFloat tvY = MAX(covY + covS, covY + 62 + 30) + 8.0;
    if (tvY > _content.bounds.size.height - 80.0) tvY = MAX(0.0, _content.bounds.size.height - 80.0);
    UITableView *tv = [[UITableView alloc] initWithFrame:
        CGRectMake(0, tvY, W, MAX(1.0, _content.bounds.size.height - tvY)) style:UITableViewStylePlain];
    tv.dataSource = self;
    tv.delegate = self;
    tv.rowHeight = 58; // 收藏/歌单详情：封面略大、行距略增（手机封面 48pt）
    tv.backgroundColor = UIColor.clearColor;
    tv.separatorStyle = UITableViewCellSeparatorStyleNone;
    tv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [_content addSubview:tv];
    self.trackTable = tv;
    [tv reloadData]; [tv layoutIfNeeded];
}

- (void)detailBack { [self showTab:self.tab]; }

- (void)playAllTapped {
    if (_usesDangoLayout) [CalenorUISfx play:CalenorSfxClick];
    NSArray *queue = (_usesDangoLayout && self.allTracks.count) ? self.allTracks : (self.tracks.count ? self.tracks : self.allTracks);
    if (queue.count) {
        [[CalenorPlayerEngine shared] playQueue:queue startIndex:0 queueTitle:self.tracksTitle];
    } else {
        [CalenorToastView showToast:@"播放列表为空，请稍后刷新歌单重试" isError:YES];
    }
}

- (void)buildQueue {
    CalenorPlayerEngine *engine = [CalenorPlayerEngine shared];
    NSArray *queue = [engine valueForKey:@"queue"];
    if (![queue isKindOfClass:[NSArray class]]) queue = @[];
    NSString *title = [CalenorPlaybackStore shared].queueTitle;
    [self buildTrackList:queue title:(title.length ? title : @"播放队列")];
}

#pragma mark - 歌曲列表（搜索/最近播放/队列复用同一表格）

- (void)buildTrackList:(NSArray<NSDictionary *> *)tracks title:(NSString *)title {
    [self clearContent];
    CGFloat W = _content.bounds.size.width;
    UILabel *t = [[UILabel alloc] initWithFrame:CGRectMake(20, 16, W - 40, 24)];
    t.text = title;
    t.font = [UIFont systemFontOfSize:_usesDangoLayout ? 22.0 : 20.0 weight:UIFontWeightBold];
    t.textColor = CalenorTheme.labelColor;
    [_content addSubview:t];
    if (tracks.count == 0) {
        if (_usesDangoLayout) {
            UIView *body = [[UIView alloc] initWithFrame:CGRectMake(0, 48, W, _content.bounds.size.height - 48)];
            body.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            [_content addSubview:body];
            [self showPlaceholder:(_tab == CalenorWbTabQueue ? @"播放队列为空" : @"暂无曲目") in:body];
        } else {
            [self showPlaceholder:(_tab == CalenorWbTabQueue ? @"播放队列为空" : @"暂无曲目") in:_content];
        }
        return;
    }
    self.allTracks = tracks;
    self.tracks = tracks;
    self.tracksTitle = title;
    UITableView *tv = [[UITableView alloc] initWithFrame:
        CGRectMake(0, 48, W, _content.bounds.size.height - 48) style:UITableViewStylePlain];
    tv.dataSource = self;
    tv.delegate = self;
    tv.rowHeight = _usesDangoLayout ? 44.0 : 52;
    if (_usesDangoLayout) {
        tv.contentInset = UIEdgeInsetsMake(22.0, 0, [self wbDangoListBottomInset], 0);
        tv.scrollIndicatorInsets = tv.contentInset;
        tv.showsVerticalScrollIndicator = YES;
    }
    tv.backgroundColor = UIColor.clearColor;
    tv.separatorStyle = UITableViewCellSeparatorStyleNone;
    tv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [_content addSubview:tv];
    self.trackTable = tv;
    [tv reloadData]; [tv layoutIfNeeded];
    if (_usesDangoLayout) [self applyDangoFontsToView:_content];
}

// 最近播放（本地 UserDefaults，cap 50；state=Playing 时由通知记录）
static NSString *const kCalenorWbRecent = @"music_recent_v1";
- (NSArray<NSDictionary *> *)recentTracks {
    id v = [[NSUserDefaults standardUserDefaults] objectForKey:kCalenorWbRecent];
    return [v isKindOfClass:[NSArray class]] ? v : @[];
}
- (void)recordRecent:(CalenorPlaybackStore *)s {
    if (s.trackId <= 0 || s.title.length == 0) return;
    if (self.lastRecentTrackId == s.trackId) return; // v1.9.2.2：同曲跳过——原 1Hz 每秒谓词过滤+数组拷贝+NSUserDefaults 写盘
    self.lastRecentTrackId = s.trackId;
    NSString *cover = [s.coverURL isKindOfClass:[NSString class]] ? s.coverURL : @"";
    NSDictionary *item = @{@"id": @(s.trackId), @"name": s.title,
                           @"ar": @[@{@"name": s.artist ?: @""}],
                           @"al": @{@"name": s.album ?: @"", @"picUrl": cover},
                           @"picUrl": cover,
                           @"dt": @(s.duration * 1000.0),
                           @"pt": @([[NSDate date] timeIntervalSince1970])};
    NSMutableArray *arr = [[self recentTracks] mutableCopy];
    [arr filterUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSDictionary *x, NSDictionary *b) {
        return [x[@"id"] longLongValue] != s.trackId;
    }]];
    [arr insertObject:item atIndex:0];
    if (arr.count > 50) [arr removeObjectsInRange:NSMakeRange(50, arr.count - 50)];
    [[NSUserDefaults standardUserDefaults] setObject:arr forKey:kCalenorWbRecent];
    if (_usesDangoLayout && _tab == CalenorWbTabRecent) {
        [self rebuildDangoRecentSections];
        CalenorPanelPerfScopeEnter(CalenorPanelPerfTagReloadData);
        [self.trackTable reloadData];
        CalenorPanelPerfScopeExit(CalenorPanelPerfTagReloadData);
    }
}

// 旧版最近播放记录没存封面：进入最近播放时按缺失的曲目 id 拉一次 song/detail 补齐并回写本地。
- (void)hydrateRecentCoversIfNeeded {
    if (self.recentCoverFetching) return;
    NSArray *arr = [self recentTracks];
    if (arr.count == 0) return;
    NSMutableArray<NSNumber *> *missing = [NSMutableArray array];
    NSMutableSet<NSNumber *> *seen = [NSMutableSet set];
    for (NSDictionary *t in arr) {
        if (![t isKindOfClass:[NSDictionary class]]) continue;
        if (CalenorWbTrackCoverURL(t).length > 0) continue;
        id tid = t[@"id"];
        if (![tid respondsToSelector:@selector(longLongValue)] || [tid longLongValue] <= 0) continue;
        NSNumber *key = @([tid longLongValue]);
        if ([seen containsObject:key]) continue;
        [seen addObject:key];
        [missing addObject:key];
        if (missing.count >= 50) break;
    }
    if (missing.count == 0) return;
    self.recentCoverFetching = YES;
    __weak typeof(self) wself = self;
    [[CalenorNemApi shared] songDetailIds:missing completion:^(id result, NSError *error) {
        __strong typeof(wself) self = wself;
        if (!self) return;
        self.recentCoverFetching = NO;
        if (![result isKindOfClass:[NSArray class]] || [(NSArray *)result count] == 0) return;
        NSMutableDictionary<NSNumber *, NSString *> *covers = [NSMutableDictionary dictionary];
        for (id item in (NSArray *)result) {
            if (![item isKindOfClass:[NSDictionary class]]) continue;
            NSString *pic = CalenorWbTrackCoverURL((NSDictionary *)item);
            id tid = ((NSDictionary *)item)[@"id"];
            if (pic.length && [tid respondsToSelector:@selector(longLongValue)]) covers[@([tid longLongValue])] = pic;
        }
        if (covers.count == 0) return;
        NSMutableArray *updated = [NSMutableArray array];
        BOOL changed = NO;
        for (id obj in [self recentTracks]) {
            if (![obj isKindOfClass:[NSDictionary class]]) { [updated addObject:obj]; continue; }
            NSMutableDictionary *m = [obj mutableCopy];
            id tid = m[@"id"];
            NSNumber *key = [tid respondsToSelector:@selector(longLongValue)] ? @([tid longLongValue]) : nil;
            NSString *pic = key ? covers[key] : nil;
            if (pic.length && CalenorWbTrackCoverURL(m).length == 0) {
                NSMutableDictionary *al = [m[@"al"] isKindOfClass:[NSDictionary class]] ? [m[@"al"] mutableCopy] : [NSMutableDictionary dictionary];
                al[@"picUrl"] = pic;
                m[@"al"] = al;
                m[@"picUrl"] = pic;
                changed = YES;
            }
            [updated addObject:m];
        }
        if (!changed) return;
        [[NSUserDefaults standardUserDefaults] setObject:[updated copy] forKey:kCalenorWbRecent];
        if (self.tab == CalenorWbTabRecent && !self.detail) {
            self.tracks = [updated copy];
            if (_usesDangoLayout) [self rebuildDangoRecentSections];
            if (self.trackTable) {
                CalenorPanelPerfScopeEnter(CalenorPanelPerfTagReloadData);
                [self.trackTable reloadData];
                CalenorPanelPerfScopeExit(CalenorPanelPerfTagReloadData);
            }
        }
    }];
}

- (void)buildDangoRecent {
    self.tracks = [self recentTracks];
    [self buildTrackList:self.tracks title:@"最近播放"];
    [self hydrateRecentCoversIfNeeded];
    [self rebuildDangoRecentSections];
    CalenorPanelPerfScopeEnter(CalenorPanelPerfTagReloadData);
    [self.trackTable reloadData];
    CalenorPanelPerfScopeExit(CalenorPanelPerfTagReloadData);
}

- (void)rebuildDangoRecentSections {
    NSMutableArray<NSMutableArray<NSDictionary *> *> *groups = [NSMutableArray arrayWithObjects:[NSMutableArray array], [NSMutableArray array], [NSMutableArray array], nil];
    NSCalendar *calendar = [NSCalendar currentCalendar];
    NSDate *now = [NSDate date];
    NSDate *today = [calendar startOfDayForDate:now];
    NSDate *yesterday = [calendar dateByAddingUnit:NSCalendarUnitDay value:-1 toDate:today options:0];
    NSArray *tracks = [[self recentTracks] sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSTimeInterval ta = [a[@"pt"] doubleValue], tb = [b[@"pt"] doubleValue];
        if (ta < tb) return NSOrderedDescending;
        if (ta > tb) return NSOrderedAscending;
        return NSOrderedSame;
    }];
    for (NSDictionary *track in tracks) {
        NSTimeInterval played = [track[@"pt"] doubleValue];
        NSInteger index = 2;
        if (played > 0 && played >= [today timeIntervalSince1970]) index = 0;
        else if (played > 0 && played >= [yesterday timeIntervalSince1970]) index = 1;
        [groups[index] addObject:track];
    }
    NSMutableArray<NSString *> *titles = [NSMutableArray array];
    NSMutableArray<NSArray<NSDictionary *> *> *sections = [NSMutableArray array];
    NSArray *names = @[@"今天", @"昨天", @"更早"];
    for (NSInteger i = 0; i < groups.count; i++) {
        if (groups[i].count == 0) continue;
        [titles addObject:names[i]];
        [sections addObject:groups[i]];
    }
    self.recentSectionTitles = titles;
    self.recentSections = sections;
}

#pragma mark - UITableView（曲目行：序号 + 封面缩略 + 歌名 + VIP 标记 + 歌手/专辑 + 时长）

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    if (_usesDangoLayout && _tab == CalenorWbTabRecent && !self.searchActive) {
        return self.recentSectionTitles.count > 0 ? self.recentSectionTitles.count : 1;
    }
    return 1;
}

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)section {
    if (_usesDangoLayout && self.searchActive) return self.mixedSearchItems.count;
    if (_usesDangoLayout && _tab == CalenorWbTabRecent && !self.searchActive) {
        return section < self.recentSections.count ? self.recentSections[section].count : 0;
    }
    return self.tracks.count;
}

- (CGFloat)tableView:(UITableView *)tableView heightForHeaderInSection:(NSInteger)section {
    if (_usesDangoLayout && _tab == CalenorWbTabRecent && !self.searchActive) return 34.0;
    return _usesDangoLayout ? 22.0 : 0.0;
}

- (UIView *)tableView:(UITableView *)tableView viewForHeaderInSection:(NSInteger)section {
    if (!_usesDangoLayout) return nil;
    if (_tab == CalenorWbTabRecent && !self.searchActive) {
        if (section >= self.recentSectionTitles.count) return nil;
        UIView *header = [[UIView alloc] initWithFrame:CGRectMake(0, 0, tableView.bounds.size.width, 34)];
        UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(12, 8, tableView.bounds.size.width - 24, 22)];
        label.text = self.recentSectionTitles[section];
        label.font = CalenorWbUIFont(13, UIFontWeightSemibold);
        label.textColor = CalenorTheme.labelColor;
        [header addSubview:label];
        return header;
    }
    UIView *header = [[UIView alloc] initWithFrame:CGRectMake(0, 0, tableView.bounds.size.width, 22)];
    NSArray *titles = @[@"#", @"歌名", @"歌手", @"时长"];
    NSArray *xs = @[@12, @54, @(MAX(180.0, tableView.bounds.size.width * 0.52)), @(tableView.bounds.size.width - 70)];
    NSArray *ws = @[@30, @(MAX(100.0, tableView.bounds.size.width * 0.40)), @(MAX(90.0, tableView.bounds.size.width * 0.30)), @58];
    for (NSInteger i = 0; i < titles.count; i++) {
        UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake([xs[i] doubleValue], 3, [ws[i] doubleValue], 16)];
        label.text = titles[i];
        label.font = (i == 0 || i == 3) ? CalenorWbMonoUIFont(10, UIFontWeightSemibold)
                                        : CalenorWbUIFont(10, UIFontWeightSemibold);
        label.textColor = CalenorTheme.tertiaryLabelColor;
        label.textAlignment = (i == 3) ? NSTextAlignmentRight : NSTextAlignmentLeft;
        [header addSubview:label];
    }
    return header;
}

- (NSString *)dangoArtistText:(NSDictionary *)track {
    id ar = track[@"ar"] ?: track[@"artists"];
    if (![ar isKindOfClass:[NSArray class]]) return @"";
    NSMutableArray *names = [NSMutableArray array];
    for (id a in (NSArray *)ar) {
        if ([a isKindOfClass:[NSDictionary class]] && [a[@"name"] isKindOfClass:[NSString class]]) [names addObject:a[@"name"]];
    }
    return [names componentsJoinedByString:@"/"];
}

- (UITableViewCell *)tableView:(UITableView *)tv dangoCellForRowAtIndexPath:(NSIndexPath *)ip {
    static NSString *cid = @"dangoTrack";
    UITableViewCell *c = [tv dequeueReusableCellWithIdentifier:cid];
    if (!c) {
        c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:cid];
        c.backgroundColor = UIColor.clearColor;
        c.selectionStyle = UITableViewCellSelectionStyleNone;
        UIView *bg = [[UIView alloc] init];
        bg.tag = 0x8100;
        bg.layer.cornerRadius = 10;
        bg.layer.masksToBounds = YES;
        c.backgroundView = bg;
        UIView *sel = [[UIView alloc] init];
        sel.backgroundColor = [[CalenorTheme shared] prefersGlassSelectionHighlight] ? [UIColor colorWithWhite:1.0 alpha:0.22] : [[CalenorTheme shared] accentSoftColor];
        sel.layer.cornerRadius = 10;
        sel.layer.masksToBounds = YES;
        c.selectedBackgroundView = sel;
        UIImageView *cover = [[UIImageView alloc] init];
        cover.tag = 0x8106;
        cover.contentMode = UIViewContentModeScaleAspectFill;
        cover.clipsToBounds = YES;
        cover.layer.cornerRadius = 8.0;
        if ([cover.layer respondsToSelector:@selector(setCornerCurve:)]) cover.layer.cornerCurve = kCACornerCurveContinuous;
        cover.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.35];
        cover.tintColor = CalenorTheme.tertiaryLabelColor;
        cover.userInteractionEnabled = NO;
        [c.contentView addSubview:cover];
        NSArray *tags = @[@0x8101, @0x8102, @0x8103, @0x8104];
        for (NSInteger i = 0; i < tags.count; i++) {
            UILabel *label = [[UILabel alloc] init];
            label.tag = [tags[i] integerValue];
            label.font = (i == 1) ? CalenorWbUIFont(14.0, UIFontWeightMedium)
                              : ((i == 0 || i == 3) ? CalenorWbMonoUIFont(11.0, UIFontWeightRegular)
                                                   : CalenorWbUIFont(11.5, UIFontWeightRegular));
            label.textColor = (i == 1) ? CalenorTheme.labelColor : CalenorTheme.secondaryLabelColor;
            label.lineBreakMode = NSLineBreakByTruncatingTail;
            label.textAlignment = (i == 3) ? NSTextAlignmentRight : ((i == 0) ? NSTextAlignmentCenter : NSTextAlignmentLeft);
            [c.contentView addSubview:label];
        }
        UIView *eq = [[UIView alloc] init];
        eq.tag = 0x8105;
        eq.userInteractionEnabled = NO;
        for (NSInteger i = 0; i < 3; i++) {
            UIView *bar = [[UIView alloc] init];
            bar.tag = 0x8110 + i;
            bar.backgroundColor = [[CalenorTheme shared] accentColor];
            bar.layer.cornerRadius = 1.5;
            [eq addSubview:bar];
        }
        [c.contentView addSubview:eq];
    }
    UIView *bg = (UIView *)c.backgroundView;
    UIImageView *cover = (UIImageView *)[c.contentView viewWithTag:0x8106];
    UILabel *num = (UILabel *)[c.contentView viewWithTag:0x8101];
    UILabel *title = (UILabel *)[c.contentView viewWithTag:0x8102];
    UILabel *artist = (UILabel *)[c.contentView viewWithTag:0x8103];
    UILabel *duration = (UILabel *)[c.contentView viewWithTag:0x8104];
    UIView *eq = (UIView *)[c.contentView viewWithTag:0x8105];
    CGFloat W = tv.bounds.size.width;
    CGFloat rowH = 44.0;
    CGFloat gap = 6.0;
    CGFloat inset = 12.0;
    BOOL large = ([UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad);
    CGFloat coverSide = MIN(MAX(24.0, rowH - 8.0), large ? 64.0 : 44.0);
    CGFloat numW = 24.0;
    CGFloat coverX = inset + numW + gap;
    CGFloat textX = coverX + coverSide + gap;
    CGFloat durationW = 48.0;
    CGFloat playW = 22.0;
    CGFloat durationX = W - inset - durationW;
    CGFloat playX = durationX - gap - playW;
    CGFloat textW = MAX(0.0, playX - gap - textX);
    num.frame = CGRectMake(inset, (rowH - 20.0) / 2.0, numW, 20.0);
    cover.frame = CGRectMake(coverX, (rowH - coverSide) / 2.0, coverSide, coverSide);
    duration.frame = CGRectMake(durationX, (rowH - 20.0) / 2.0, durationW, 20.0);
    eq.frame = CGRectMake(playX, (rowH - 20.0) / 2.0, playW, 20.0);
    if (W < 460.0) {
        // 窄内容宽：歌名/歌手两行；时长固定 48、播放态 22、列间 6。
        title.frame = CGRectMake(textX, 4.0, textW, 21.0);
        artist.frame = CGRectMake(textX, 24.0, textW, 16.0);
    } else {
        // 宽屏：歌名/歌手分列，中间列间 6。
        CGFloat split = MAX(0.0, textW - gap);
        CGFloat titleW = floor(split * 0.55);
        CGFloat artistW = MAX(0.0, split - titleW);
        title.frame = CGRectMake(textX, (rowH - 20.0) / 2.0, titleW, 20.0);
        artist.frame = CGRectMake(textX + titleW + gap, (rowH - 20.0) / 2.0, artistW, 20.0);
    }
    num.font = CalenorWbMonoUIFont(11.0, UIFontWeightRegular);
    title.font = CalenorWbUIFont(14.0, UIFontWeightMedium);
    artist.font = CalenorWbUIFont(11.5, UIFontWeightRegular);
    duration.font = CalenorWbMonoUIFont(11.0, UIFontWeightRegular);
    num.textColor = CalenorTheme.tertiaryLabelColor;
    title.textColor = CalenorTheme.labelColor;
    artist.textColor = CalenorTheme.secondaryLabelColor;
    duration.textColor = CalenorTheme.tertiaryLabelColor;
    num.text = @"";
    title.text = @"";
    artist.text = @"";
    duration.text = @"";
    for (UIView *bar in eq.subviews) {
        [bar.layer removeAllAnimations];
        bar.layer.transform = CATransform3DIdentity;
    }
    eq.hidden = YES;
    bg.backgroundColor = UIColor.clearColor;

    NSDictionary *track = nil;
    NSString *coverURL = nil;
    if (self.searchActive) {
        if (ip.row >= (NSInteger)self.mixedSearchItems.count) return c;
        NSDictionary *item = self.mixedSearchItems[ip.row];
        NSString *kind = CalenorWbStringValue(item[@"kind"]);
        NSDictionary *data = CalenorWbDictionaryValue(item[@"data"]) ?: @{};
        if ([kind isEqualToString:@"song"]) {
            track = data;
            num.text = [NSString stringWithFormat:@"%ld", (long)[item[@"index"] integerValue] + 1];
            title.text = CalenorWbStringValue(data[@"name"]) ?: @"未知曲目";
            artist.text = CalenorWbArtistText(data);
            double ms = CalenorWbDurationMs(data);
            NSInteger sec = (NSInteger)(ms / 1000.0);
            duration.text = sec > 0 ? [NSString stringWithFormat:@"%ld:%02ld", (long)(sec / 60), (long)(sec % 60)] : @"";
            coverURL = CalenorWbTrackCoverURL(data);
        } else if ([kind isEqualToString:@"artist"]) {
            num.text = @"歌手";
            num.font = CalenorWbMonoUIFont(9, UIFontWeightSemibold);
            title.text = CalenorWbStringValue(data[@"name"]) ?: @"未知歌手";
            artist.text = @"艺人";
            duration.text = @"";
            coverURL = CalenorWbAnyCoverURL(data);
        } else {
            num.text = @"歌单";
            num.font = CalenorWbMonoUIFont(9, UIFontWeightSemibold);
            title.text = CalenorWbStringValue(data[@"name"]) ?: @"未知歌单";
            artist.text = @"歌单";
            duration.text = @"";
            coverURL = CalenorWbAnyCoverURL(data);
        }
    } else {
        if (_tab == CalenorWbTabRecent && !self.searchActive) {
            if (ip.section >= (NSInteger)self.recentSections.count) return c;
            NSArray *section = self.recentSections[ip.section];
            if (ip.row >= (NSInteger)section.count) return c;
            track = section[ip.row];
        } else {
            if (ip.row >= (NSInteger)self.tracks.count) return c;
            track = self.tracks[ip.row];
        }
        if (![track isKindOfClass:[NSDictionary class]]) track = @{};
        num.text = [NSString stringWithFormat:@"%ld", (long)(ip.row + 1)];
        title.text = CalenorWbStringValue(track[@"name"]) ?: @"未知曲目";
        artist.text = CalenorWbArtistText(track);
        double ms = CalenorWbDurationMs(track);
        NSInteger sec = (NSInteger)(ms / 1000.0);
        duration.text = sec > 0 ? [NSString stringWithFormat:@"%ld:%02ld", (long)(sec / 60), (long)(sec % 60)] : @"";
        coverURL = CalenorWbTrackCoverURL(track);
    }
    NSInteger coverReq = MAX(80, (NSInteger)ceil(coverSide * MAX(1.0, UIScreen.mainScreen.scale)));
    // 不预置占位图：CalenorWbLoadImage 内部处理 loading/success/空 URL，并在同 URL 快速返回时保留成功图。
    CalenorWbLoadImage(cover, coverURL.length ? CalenorWbCoverVariant(coverURL, coverReq) : nil);
    if (track) {
        long long tid = [track[@"id"] respondsToSelector:@selector(longLongValue)] ? [track[@"id"] longLongValue] : 0;
        if (tid > 0 && tid == [CalenorPlaybackStore shared].trackId) {
            bg.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.58];
            eq.hidden = NO;
            NSArray *heights = @[@7, @16, @11];
            BOOL playing = [CalenorPlaybackStore shared].state == CalenorPlaybackStatePlaying;
            for (NSInteger i = 0; i < 3; i++) {
                UIView *bar = [eq viewWithTag:0x8110 + i];
                CGFloat h = [heights[(NSUInteger)i] doubleValue];
                bar.frame = CGRectMake(i * 8.0, 20.0 - h, 4.0, h);
                if (playing) {
                    CABasicAnimation *anim = [CABasicAnimation animationWithKeyPath:@"transform.scale.y"];
                    anim.fromValue = @0.35; anim.toValue = @1.0;
                    anim.duration = 0.42 + i * 0.11;
                    anim.autoreverses = YES;
                    anim.repeatCount = HUGE_VAL;
                    [bar.layer addAnimation:anim forKey:@"wb_eq"];
                }
            }
        }
    }
    return c;
}

- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    CGFloat h = tableView.rowHeight;
    if (!(h > 0.0)) h = _usesDangoLayout ? 44.0 : 52.0;
    return h;
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    if (_usesDangoLayout) return [self tableView:tv dangoCellForRowAtIndexPath:ip];
    static NSString *cid = @"trk";
    CalenorWbTrackCell *c = (CalenorWbTrackCell *)[tv dequeueReusableCellWithIdentifier:cid];
    if (!c) c = [[CalenorWbTrackCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:cid];
    if (ip.row < 0 || ip.row >= (NSInteger)self.tracks.count) return c;
    NSDictionary *t = self.tracks[(NSUInteger)ip.row];
    if (![t isKindOfClass:[NSDictionary class]]) t = @{};
    CGFloat rowH = [self tableView:tv heightForRowAtIndexPath:ip];
    if (!(rowH > 1.0)) rowH = tv.rowHeight > 1.0 ? tv.rowHeight : 52.0;
    BOOL pad = ([UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad);
    CGFloat coverSide = MIN(MAX(24.0, rowH - 8.0), pad ? 64.0 : 48.0);
    c.wbTitle.font = pad ? [UIFont systemFontOfSize:15.0 weight:UIFontWeightMedium]
                         : [UIFont systemFontOfSize:14.5 weight:UIFontWeightMedium];
    c.wbSubtitle.font = pad ? [UIFont systemFontOfSize:12.0] : [UIFont systemFontOfSize:11.5];
    c.wbDuration.font = [UIFont systemFontOfSize:11.5];
    // v1.8.0 对齐参考图2：序号 + 歌名，VIP 改为歌名后行内「VIP」小胶囊（原 "[VIP] " 文本前缀弃用）
    NSString *name = CalenorWbStringValue(t[@"name"]) ?: @"未知曲目";
    double feeValue = 0.0;
    long long fee = CalenorWbDoubleValue(t[@"fee"], &feeValue) ? (long long)feeValue : 0;
    BOOL vip = (fee == 1 || fee == 4);
    NSString *num = [NSString stringWithFormat:@"%2ld", (long)(ip.row + 1)];
    NSMutableAttributedString *as = nil;
    if (vip) {
        as = [[NSMutableAttributedString alloc] initWithString:[NSString stringWithFormat:@"%@  %@  VIP", num, name]];
        [as addAttribute:NSFontAttributeName value:c.wbTitle.font range:NSMakeRange(0, as.length)];
        [as addAttribute:NSForegroundColorAttributeName value:CalenorTheme.tertiaryLabelColor range:NSMakeRange(0, num.length)];
        NSRange vr = [as.string rangeOfString:@"VIP" options:NSBackwardsSearch];
        if (vr.location != NSNotFound) {
            [as addAttribute:NSFontAttributeName value:[UIFont systemFontOfSize:8.5 weight:UIFontWeightHeavy] range:vr];
            [as addAttribute:NSForegroundColorAttributeName value:[[CalenorTheme shared] accentColor] range:vr];
            [as addAttribute:NSBaselineOffsetAttributeName value:@(1.5) range:vr];
        }
    } else {
        as = [[NSMutableAttributedString alloc] initWithString:[NSString stringWithFormat:@"%@  %@", num, name]];
        [as addAttribute:NSFontAttributeName value:c.wbTitle.font range:NSMakeRange(0, as.length)];
        [as addAttribute:NSForegroundColorAttributeName value:CalenorTheme.tertiaryLabelColor range:NSMakeRange(0, num.length)];
    }
    c.wbTitle.attributedText = as;
    NSString *artists = CalenorWbArtistText(t);
    NSString *album = CalenorWbAlbumName(t);
    if (artists.length && album.length) c.wbSubtitle.text = [NSString stringWithFormat:@"%@ · %@", artists, album];
    else c.wbSubtitle.text = artists.length ? artists : album;
    double ms = CalenorWbDurationMs(t);
    int sec = (int)(ms / 1000.0);
    c.wbDuration.text = sec > 0 ? [NSString stringWithFormat:@"%d:%02d", sec / 60, sec % 60] : @"";
    NSString *pic = CalenorWbTrackCoverURL(t);
    NSInteger req = MAX(80, (NSInteger)ceil(coverSide * MAX(1.0, UIScreen.mainScreen.scale)));
    // 空 URL 也调用 CalenorWbLoadImage：取消旧任务、清 successURL 并恢复占位，避免复用串图。
    CalenorWbLoadImage(c.wbCover, pic.length ? CalenorWbCoverVariant(pic, req) : nil);
    return c;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    if (_usesDangoLayout) [CalenorUISfx play:CalenorSfxClick];
    [tv deselectRowAtIndexPath:ip animated:YES];
    if (_usesDangoLayout && self.searchActive) {
        if (ip.row >= (NSInteger)self.mixedSearchItems.count) return;
        NSDictionary *item = self.mixedSearchItems[ip.row];
        NSDictionary *data = item[@"data"];
        if ([item[@"kind"] isEqualToString:@"song"]) {
            NSInteger index = [item[@"index"] integerValue];
            if (index < (NSInteger)self.searchSongs.count) {
                [[CalenorPlayerEngine shared] playQueue:self.searchSongs startIndex:index queueTitle:self.tracksTitle];
            }
        } else if ([item[@"kind"] isEqualToString:@"artist"]) {
            long long aid = [data[@"id"] respondsToSelector:@selector(longLongValue)] ? [data[@"id"] longLongValue] : 0;
            if (aid > 0) [self openArtist:aid name:([data[@"name"] isKindOfClass:[NSString class]] ? data[@"name"] : @"歌手")];
        } else {
            long long pid = [data[@"id"] respondsToSelector:@selector(longLongValue)] ? [data[@"id"] longLongValue] : 0;
            if (pid > 0) [self openPlaylist:pid fallbackName:([data[@"name"] isKindOfClass:[NSString class]] ? data[@"name"] : @"歌单")];
        }
        return;
    }
    if (_usesDangoLayout && _tab == CalenorWbTabRecent) {
        if (ip.section >= (NSInteger)self.recentSections.count || ip.row >= (NSInteger)self.recentSections[ip.section].count) return;
        NSArray *queue = self.recentSections[ip.section];
        [[CalenorPlayerEngine shared] playQueue:queue startIndex:ip.row queueTitle:@"最近播放"];
        return;
    }
    if (ip.row < (NSInteger)self.tracks.count) {
        NSArray *queue = self.tracks;
        NSInteger index = ip.row;
        if (self.detail && self.allTracks.count) {
            id rowId = self.tracks[ip.row][@"id"];
            long long tid = [rowId respondsToSelector:@selector(longLongValue)] ? [rowId longLongValue] : 0;
            for (NSInteger i = 0; tid > 0 && i < (NSInteger)self.allTracks.count; i++) {
                id curId = self.allTracks[i][@"id"];
                if ([curId respondsToSelector:@selector(longLongValue)] && [curId longLongValue] == tid) { queue = self.allTracks; index = i; break; }
            }
        }
        if (queue.count > 0 && index >= 0 && index < (NSInteger)queue.count) {
            [[CalenorPlayerEngine shared] playQueue:queue startIndex:index queueTitle:self.tracksTitle];
        } else {
            [CalenorToastView showToast:@"播放列表为空，请稍后刷新歌单重试" isError:YES];
        }
    }
}

#pragma mark - HUD 设置（v1.7.0 图3 布局：左分类 / 右设置项 + 搜索 + 恢复默认；窄屏回退分类行→二级页）


// R85：全插件注释小字清理——递归隐藏/清空设置页里的小号说明文字（10.5pt 左右 + tertiary 色），保留标题/值/按钮。
static void CalenorWbStripAnnotationLabels(UIView *root) {
    if (!root) return;
    if ([root isKindOfClass:[UILabel class]]) {
        UILabel *l = (UILabel *)root;
        CGFloat ps = l.font.pointSize;
        if (ps > 8.0 && ps <= 11.2 && l.text.length > 0) {
            CGFloat r=0,g=0,b=0,a=0;
            if ([l.textColor getRed:&r green:&g blue:&b alpha:&a]) {
                UIColor *ter = CalenorTheme.tertiaryLabelColor;
                CGFloat tr=0,tg=0,tb=0,ta=0;
                if ([ter getRed:&tr green:&tg blue:&tb alpha:&ta] &&
                    fabs(r-tr)<0.08 && fabs(g-tg)<0.08 && fabs(b-tb)<0.08) {
                    l.hidden = YES; l.text = @"";
                }
            }
        }
        return;
    }
    for (UIView *v in [root.subviews copy]) CalenorWbStripAnnotationLabels(v);
}

- (void)buildSettings {
    CFAbsoluteTime __areaT0 = CACurrentMediaTime();
    CGFloat W = _content.bounds.size.width;
    CGFloat H = _content.bounds.size.height;
    BOOL phoneHud = ([UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPhone);
    self.hudSplitLayout = (!phoneHud && W >= 560.0 && H >= 360.0);
    self.hudDetailOpen = NO;
    if (!self.hudSearch) self.hudSearch = @"";
    UIButton *settingsBack = nil;
    if (_usesDangoLayout || self.hudPresentation) {
        // L4/R27：返回键复用与音乐面板二级页完全相同的 helper（settingsBackButton:），
        // 位置 hostW-54 / y6 / 44×38 与大小与其它音乐面板返回一致；点击走 settingsBack → 回音乐面板主页或上一级。
        // R30 项06：HUD 设置独立呈现（hudPresentation，无主面板标题栏接管）时右上角补回退键；
        // 嵌入式音乐页仍由主面板标题栏接管（v1.8.0 口径不变，不重复加键）。
        settingsBack = [self settingsBackButton:_content];
    }
    // 设置页不再挂当前播放大胶囊（不是设置项，且抢占首行空间）；仅保留右上返回键。
    if (settingsBack) [_content bringSubviewToFront:settingsBack];

    if (self.hudSplitLayout) {
        // R26 A1/A2/A3/A4 旧双层卡结构；R27 L1/L6：外层/内层只作透明定位锚点（frame 与 R26 一致，位置一个像素不动），
        // 两张分类卡片的表面由各自按钮走 G1（applySettingsBlockStyle:），选中态仍由 layoutHudCatSelection 上色。
        // R37：去掉音乐面板左侧导航栏；左侧直接放「歌词显示 / 灵动岛」两枚分类卡，
        // 右侧设置内容铺满剩余宽度（不再窄条居中留大块空白）。
        CGFloat topY = 16.0;
        CGFloat pad = 14.0;
        CGFloat cardW = 196.0;
        CGFloat cardH = 60.0;
        CGFloat cardGap = 10.0;
        NSArray<NSString *> *caps = @[@"歌词显示", @"灵动岛", @"网易云账号"];
        NSArray<NSString *> *capIcons = @[@"text.word.spacing", @"capsule", @"person.crop.circle"];
        NSMutableArray<UIButton *> *catButtons = [NSMutableArray arrayWithCapacity:caps.count];
        CGFloat ly = topY;
        for (NSUInteger i = 0; i < caps.count; i++) {
            UIButton *c = [UIButton buttonWithType:UIButtonTypeCustom];
            c.tag = 900 + (NSInteger)i;
            c.frame = CGRectMake(pad, ly, cardW, cardH);
            c.layer.cornerRadius = 14.0;
            c.layer.cornerCurve = kCACornerCurveContinuous;
            c.layer.masksToBounds = YES;
            c.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
            c.contentEdgeInsets = UIEdgeInsetsMake(0, 16, 0, 12);
            c.imageEdgeInsets = UIEdgeInsetsMake(0, 0, 0, 10);
            c.titleEdgeInsets = UIEdgeInsetsMake(0, 10, 0, -10);
            [c setImage:[UIImage systemImageNamed:capIcons[i]] forState:UIControlStateNormal];
            c.titleLabel.font = CalenorWbSettingsMenuFont();
            [c setTitle:caps[i] forState:UIControlStateNormal];
            [c addTarget:self action:@selector(hudCatTapped:) forControlEvents:UIControlEventTouchUpInside];
            [CalenorTheme applySettingsBlockStyle:c];
            [_content addSubview:c];
            [catButtons addObject:c];
            ly += cardH + cardGap;
        }
        self.hudCatButtons = catButtons;
        // —— 右侧：设置滚动区，铺满整个剩余宽度 ——
        CGFloat rightX = pad + cardW + 18.0;
        UIScrollView *right = [[UIScrollView alloc] initWithFrame:CGRectMake(rightX, topY, MAX(160.0, W - rightX - pad), H - topY - pad)];
        right.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        right.showsVerticalScrollIndicator = YES;
        right.alwaysBounceVertical = YES;
        if (_usesDangoLayout) {
            CGFloat bottomInset = (_playerBar.hidden ? 24.0 : 112.0) + MAX(0.0, self.safeAreaInsets.bottom);
            right.contentInset = UIEdgeInsetsMake(0, 0, bottomInset, 0);
            right.scrollIndicatorInsets = right.contentInset;
        }
        [_content addSubview:right];
        self.hudSettingsRight = right;
        if (self.hudCat == 0) {
            [self installLyricsSettingsDeferredInScrollView:right];
        } else if (self.hudCat == 2) {
            // R94：新增独立「网易云账号」页（从灵动岛设置移出）；无注释小字，直接展示登录/账号视图。
            UIView *host = [[UIView alloc] initWithFrame:right.bounds];
            host.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            [right addSubview:host];
            [CalenorNeteaseLoginView presentInView:host onClose:nil stateChanged:nil];
        } else {
            [self buildHudRows:right width:right.bounds.size.width];
        }
        [self layoutHudCatSelection];
    } else {
        // —— 窄屏（iPhone）：分类行 → 二级页（保留旧信息架构）——
        UIScrollView *sv = [[UIScrollView alloc] initWithFrame:_content.bounds];
        sv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [_content addSubview:sv];
        CGFloat y = 56;
        NSArray<NSDictionary *> *cats = @[
            @{@"t": @"歌词显示", @"s": @"2D 聊天栏 · 3D 空间 · 实时预览", @"i": @"text.word.spacing"},
            @{@"t": @"灵动岛", @"s": @"", @"i": @"capsule"},
            @{@"t": @"网易云账号", @"s": @"", @"i": @"person.crop.circle"},
        ];
        for (NSDictionary *c in cats) {
            UIButton *row = [UIButton buttonWithType:UIButtonTypeCustom];
            row.frame = CGRectMake(12, y, W - 24, 58);
            row.layer.cornerRadius = 12;
            row.layer.cornerCurve = kCACornerCurveContinuous;
            row.layer.masksToBounds = YES;
            // R27 G1：窄屏分类行同样走设置块玻璃 + 淡白描边，不再用白色 α0.35 实心糊。
            [CalenorTheme applySettingsBlockStyle:row];
            UIImageView *iv = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:c[@"i"]]];
            iv.tintColor = [[CalenorTheme shared] accentColor];
            iv.frame = CGRectMake(14, 18, 22, 22);
            [row addSubview:iv];
            UILabel *t = [[UILabel alloc] initWithFrame:CGRectMake(48, 10, W - 120, 20)];
            t.text = c[@"t"];
            t.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
            t.textColor = CalenorTheme.labelColor;
            [row addSubview:t];
            UILabel *s = [[UILabel alloc] initWithFrame:CGRectMake(48, 32, W - 120, 14)];
            s.text = @""; // R85：去掉注释小字
            s.hidden = YES;
            s.font = [UIFont systemFontOfSize:10.5];
            s.textColor = CalenorTheme.tertiaryLabelColor;
            [row addSubview:s];
            UIImageView *chev = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"chevron.right"]];
            chev.tintColor = CalenorTheme.tertiaryLabelColor;
            chev.frame = CGRectMake(W - 54, 21, 12, 16);
            [row addSubview:chev];
            NSString *title = c[@"t"];
            objc_setAssociatedObject(row, "wb_cat", title, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            [row addTarget:self action:@selector(settingsCatTapped:) forControlEvents:UIControlEventTouchUpInside];
            [sv addSubview:row];
            y += 66;
        }
        // R53：删除底部“版权/仅供学习”注释小字（用户明确要求，AI 味太重）；页面到分类行/底部留白即止。
        y += 18;
        sv.contentSize = CGSizeMake(W, y);
    }
    // R44：返回键必须在所有内容（尤其右侧滚动区）添加完之后再置顶；
    // 之前在前半段 bringSubviewToFront，随后创建的 right 滚动区盖住右上角返回键 → 点不到/点不动。
    if (settingsBack) [_content bringSubviewToFront:settingsBack];
    CalenorWbStripAnnotationLabels(_content);
    CalenorPerfAreaRecord(CalenorPerfAreaMusicTab, "buildSettings", (CACurrentMediaTime() - __areaT0) * 1000.0);
}

// 顶部当前播放 chip（示例图3 顶栏）；tag 0x8802 容器 / 0x8803 标题 / 0x8804 封面
// cy 由调用方定：宽屏分类页 8（顶部无返回按钮）；窄屏二级页 48（返回键下方）
- (void)buildNowPlayingChip:(CGFloat)cy {
    CGFloat W = _content.bounds.size.width;
    UIView *chip = [[UIView alloc] initWithFrame:CGRectMake(14, cy, W - 68, 38)];
    chip.tag = 0x8802;
    chip.backgroundColor = [UIColor colorWithWhite:1 alpha:0.30];
    chip.layer.cornerRadius = 19;
    chip.layer.masksToBounds = YES;
    CalenorThemeApplyLiquidFinish(chip, 19.0);
    UIImageView *cov = [[UIImageView alloc] initWithFrame:CGRectMake(5, 5, 28, 28)];
    cov.tag = 0x8804;
    cov.layer.cornerRadius = 6;
    cov.layer.masksToBounds = YES;
    cov.contentMode = UIViewContentModeScaleAspectFill;
    cov.backgroundColor = [UIColor colorWithWhite:1 alpha:0.4];
    cov.tintColor = CalenorTheme.tertiaryLabelColor;
    [chip addSubview:cov];
    UILabel *t = [[UILabel alloc] initWithFrame:CGRectMake(42, 0, W - 68 - 50, 38)];
    t.tag = 0x8803;
    t.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    t.textColor = CalenorTheme.labelColor;
    CalenorPlaybackStore *s = [CalenorPlaybackStore shared];
    // L3/R27：无播放内容时不显示「未在播放」字样（留空，仅保留封面音符图标）。
    t.text = s.title.length ? [NSString stringWithFormat:@"%@ - %@", s.title, s.artist ?: @""] : @"";
    [chip addSubview:t];
    [_content addSubview:chip];
    CalenorWbLoadImage(cov, s.coverURL.length ? s.coverURL : nil);
}

// R96：设置页内切「歌词显示 / 灵动岛 / 网易云账号」只重建右栏内容，不再整页 clearContent+buildSettings
// （日志 buildSettings 116ms / showTab 126ms 的主要来源；左栏分类卡和返回键保持不动）。
- (void)rebuildSettingsRightPane {
    UIScrollView *right = self.hudSettingsRight;
    if (!right) return;
    [right.subviews makeObjectsPerformSelector:@selector(removeFromSuperview)];
    right.contentOffset = CGPointZero;
    CGFloat w = MAX(160.0, right.bounds.size.width);
    if (self.hudCat == 0) {
        [self installLyricsSettingsDeferredInScrollView:right];
    } else if (self.hudCat == 2) {
        UIView *host = [[UIView alloc] initWithFrame:right.bounds];
        host.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [right addSubview:host];
        [CalenorNeteaseLoginView presentInView:host onClose:nil stateChanged:nil];
    } else {
        [self buildHudRows:right width:w];
    }
    if (_usesDangoLayout) [self applyDangoFontsToView:right];
    CalenorWbStripAnnotationLabels(right);
}

- (void)hudCatTapped:(UIButton *)b {
    NSInteger idx = b.tag - 900;
    if (idx < 0 || idx > 2) return;
    if (self.hudSplitLayout && self.hudSettingsRight && self.hudSettingsRight.superview) {
        if (idx == self.hudCat) { [self layoutHudCatSelection]; return; }
        self.hudCat = idx;
        [self rebuildSettingsRightPane];
        [self layoutHudCatSelection];
        return;
    }
    self.hudCat = idx;
    [self showTab:CalenorWbTabSettings]; // 窄屏：保留二级页重建路径
}

- (void)layoutHudCatSelection {
    NSArray<UIButton *> *btns = self.hudCatButtons;
    for (NSInteger i = 0; i < 3; i++) {
        UIButton *c = (i < (NSInteger)btns.count) ? btns[(NSUInteger)i] : (UIButton *)[_content viewWithTag:900 + i];
        if (![c isKindOfClass:[UIButton class]]) continue;
        BOOL sel = (self.hudCat == i);
        // 选中态：玻璃上叠一层很淡的强调色 + 强调描边/文字，而不是整块紫色
        c.backgroundColor = sel ? [[[CalenorTheme shared] accentColor] colorWithAlphaComponent:0.18] : UIColor.clearColor;
        c.layer.borderColor = (sel ? [[CalenorTheme shared] accentColor] : [UIColor colorWithWhite:1.0 alpha:0.16]).CGColor;
        [c setTitleColor:sel ? [[CalenorTheme shared] accentColor] : CalenorTheme.labelColor forState:UIControlStateNormal];
        c.tintColor = sel ? [[CalenorTheme shared] accentColor] : CalenorTheme.secondaryLabelColor;
    }
}

// 双栏灵动岛设置（歌词使用独立的 CalenorLyricSettingsView）
- (void)buildHudRows:(UIScrollView *)sv width:(CGFloat)rw {
    CGFloat searchH = 32.0;
    CGFloat rowsY = searchH + 14.0;
    // 搜索框只建一次（tag 0x8806），过滤只重建其下方的行容器（tag 0x8805）
    UITextField *tf = (UITextField *)[sv viewWithTag:0x8806];
    if (![tf isKindOfClass:[UITextField class]]) {
        tf = [[UITextField alloc] initWithFrame:CGRectMake(0, 4, rw, 32.0)];
        tf.tag = 0x8806;
        tf.placeholder = @"搜索";
        tf.font = [UIFont systemFontOfSize:13];
        tf.backgroundColor = UIColor.clearColor;
        tf.layer.cornerRadius = 10.0;
        tf.layer.cornerCurve = kCACornerCurveContinuous;
        tf.layer.masksToBounds = YES;
        [CalenorTheme applySettingsBlockStyle:tf];
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
        tf.text = self.hudSearch;
        tf.leftViewMode = UITextFieldViewModeAlways;
        UIImageView *mag = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"magnifyingglass"]];
        mag.tintColor = CalenorTheme.tertiaryLabelColor;
        mag.frame = CGRectMake(10, 8, 16, 16);
        UIView *lv = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 32, 34)];
        [lv addSubview:mag];
        tf.leftView = lv;
        tf.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        [tf addTarget:self action:@selector(hudSearchChanged:) forControlEvents:UIControlEventEditingChanged];
        [sv addSubview:tf];
    }
    UIView *rows = [sv viewWithTag:0x8805];
    if (!rows) {
        rows = [[UIView alloc] initWithFrame:CGRectMake(0, rowsY, rw, 0)];
        rows.tag = 0x8805;
        [sv addSubview:rows];
    } else {
        [rows.subviews makeObjectsPerformSelector:@selector(removeFromSuperview)];
    }
    CGFloat y = [self buildIslandRowsIn:rows width:rw y:4.0];
    rows.frame = CGRectMake(0, rowsY, rw, y + 8);
    sv.contentSize = CGSizeMake(rw, rowsY + y + 16.0);
}

- (void)hudSearchChanged:(UITextField *)tf {
    self.hudSearch = tf.text;
    UIScrollView *sv = (UIScrollView *)[tf superview];
    if (![sv isKindOfClass:[UIScrollView class]]) return;
    [self buildHudRows:sv width:sv.bounds.size.width]; // 行容器重建，搜索框保留焦点
}

- (void)settingsCatTapped:(UIButton *)b {
    NSString *cat = objc_getAssociatedObject(b, "wb_cat");
    // [r20-fix] 分类标题历史上叫「歌词显示」/「3D 歌词」两种，旧实现用全等比较 → 手机端点分类毫无反应。
    // 改为语义包含匹配，新增/改名分类也不会再“点不进去”。
    if (!cat.length) return;
    if ([cat containsString:@"歌词"]) [self openLyricsSettings];
    else if ([cat containsString:@"灵动岛"]) [self openIslandSettings];
    else if ([cat containsString:@"网易云"]) [self neteaseAccountTapped];
    // 播放条无独立设置，入口为展示说明（保持信息架构完整，不做假设置页）
}

- (UIButton *)settingsBackButton:(UIView *)host {
    UIButton *back = [UIButton buttonWithType:UIButtonTypeCustom];
    // R26 A8：窄屏二级页返回键同样统一到右上角（与宽屏设置页、控制台一致）。
    CGFloat hostW = host.bounds.size.width > 1.0 ? host.bounds.size.width : 480.0;
    // R45：与音乐面板/控制台返回键统一：18pt semibold chevron.left + accentColor + 无底无胶囊，右上角居中。
    back.frame = CGRectMake(hostW - 48.0, 4.0, 40.0, 40.0);
    back.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
    if (@available(iOS 13.0, *)) {
        UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:18.0
                                                                                         weight:UIImageSymbolWeightSemibold];
        [back setImage:[UIImage systemImageNamed:@"chevron.left" withConfiguration:cfg] forState:UIControlStateNormal];
    } else {
        [back setImage:[UIImage systemImageNamed:@"chevron.left"] forState:UIControlStateNormal];
    }
    back.accessibilityLabel = @"返回";
    back.backgroundColor = UIColor.clearColor;
    back.tintColor = [[CalenorTheme shared] accentColor];
    back.contentHorizontalAlignment = UIControlContentHorizontalAlignmentCenter;
    [back addTarget:self action:@selector(settingsBack) forControlEvents:UIControlEventTouchUpInside];
    [host addSubview:back];
    return back;
}

- (void)settingsBack {
    if (_usesDangoLayout) [CalenorUISfx play:CalenorSfxPage];
    if (self.hudPresentation) {
        self.hudPresentation = NO;
        if (self.onDismissHudSettings) self.onDismissHudSettings();
        return;
    }
    if (_usesDangoLayout && _tab == CalenorWbTabSettings) {
        long long pid = [_detailBeforeSettings[@"id"] respondsToSelector:@selector(longLongValue)] ? [_detailBeforeSettings[@"id"] longLongValue] : 0;
        if (pid > 0) {
            NSString *name = [_detailBeforeSettings[@"name"] isKindOfClass:[NSString class]] ? _detailBeforeSettings[@"name"] : @"歌单";
            _detailBeforeSettings = nil;
            _searchBeforeSettings = nil;
            [self openPlaylist:pid fallbackName:name];
            return;
        }
        if (_searchBeforeSettings.length) {
            NSString *keyword = [_searchBeforeSettings copy];
            _searchBeforeSettings = nil;
            _detailBeforeSettings = nil;
            if (_sidebarSearchField) _sidebarSearchField.text = keyword;
            [self runSearch:keyword];
            return;
        }
        CalenorWbTab target = _tabBeforeSettings;
        _detailBeforeSettings = nil;
        _searchBeforeSettings = nil;
        if (target != CalenorWbTabSettings) { [self showTab:target]; return; }
    }
    [self showTab:CalenorWbTabSettings];
}

#pragma mark - 窄屏 HUD 设置详情

- (void)openLyricsSettings {
    self.hudCat = 0;
    self.hudDetailOpen = YES;
    [self clearContent];
    [self settingsBackButton:_content];

    CGRect frame = _content.bounds;
    frame.origin.y += 44;
    frame.size.height = MAX(0, frame.size.height - 44);
    UIScrollView *scrollView = [[UIScrollView alloc] initWithFrame:frame];
    scrollView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [_content addSubview:scrollView];
    [self installLyricsSettingsInScrollView:scrollView];
}

// P0-1：歌词设置视图单例复用；installInScrollView 内部先解旧约束再挂新滚动视图。
- (void)installLyricsSettingsInScrollView:(UIScrollView *)sv {
    if (!self.lyricsSettingsView) {
        self.lyricsSettingsView = [[CalenorLyricSettingsView alloc] initWithFrame:CGRectZero];
    }
    [self.lyricsSettingsView installInScrollView:sv];
}

// R97：歌词设置页控件/约束很多（日志 buildSettings 116ms 的主要来源）。切到设置页或歌词分类时
// 先让左栏/分类卡/返回键立即出现，歌词设置树放到下一拍主队列再挂载；若用户已切走则跳过。
- (void)installLyricsSettingsDeferredInScrollView:(UIScrollView *)sv {
    __weak typeof(self) wself = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        __strong typeof(wself) self = wself;
        if (!self || self.hudSettingsRight != sv || self.hudCat != 0 || !sv.superview) return;
        [self installLyricsSettingsInScrollView:sv];
        if (self.usesDangoLayout) [self applyDangoFontsToView:sv];
        CalenorWbStripAnnotationLabels(sv);
    });
}

// 灵动岛全部设置行（v1.7.0 新增：大小/垂直位置/液态玻璃开关）
- (CGFloat)buildIslandRowsIn:(UIView *)sv width:(CGFloat)rw y:(CGFloat)y {
    CalenorConfig *cfg = [CalenorConfig shared];
    NSString *q = self.hudSearch;
    BOOL searching = (q.length > 0);
    BOOL (^match)(NSString *) = ^BOOL(NSString *t) {
        return !searching || [t localizedCaseInsensitiveContainsString:q];
    };
    if (!searching) {
        y = [self hudSectionHeader:@"常用" in:sv width:rw y:y];
        if (match(@"灵动岛开关")) { y = [self islandSwitchRowIn:sv width:rw y:y] + 8.0; }
        // R26 D5：播放歌词期间强制保持空闲态（只显示 FPS/延迟/时钟，不显示歌词）。
        if (match(@"歌词期间保持空闲")) { y = [self islandForceIdleRowIn:sv width:rw y:y] + 8.0; }
        // v1.8.0：灵动岛独立「液态玻璃」开关删除——随全插件「毛玻璃」总开关联动（视觉美化/首页）
        y = [self hudSectionHeader:@"全部" in:sv width:rw y:y];
    } else {
        y = [self hudSectionHeader:@"搜索结果" in:sv width:rw y:y];
        if (match(@"灵动岛开关")) { y = [self islandSwitchRowIn:sv width:rw y:y] + 8.0; }
        if (match(@"歌词期间保持空闲")) { y = [self islandForceIdleRowIn:sv width:rw y:y] + 8.0; }
    }
    if (match(@"灵动岛样式")) { y = [self islandStyleRowIn:sv width:rw y:y] + 8.0; }
    if (match(@"大小")) {
        UISlider *scaleSl = [self lyrSliderRow:sv y:y width:rw title:@"大小（0.75×–1.3×）"
                         min:0.75 max:1.3 value:[cfg floatForKey:@"ui_island_scale" default:1.0]
                      action:@selector(islandScaleChanged:) fmt:@"%.2f×"];
        y += (_usesDangoLayout ? ((UIView *)scaleSl.superview).frame.size.height : 56.0) + 8.0;
    }
    if (match(@"长度")) {
        // U-补：灵动岛胶囊长度系数 0.75–1.35，默认 1.0；HUD 侧重建胶囊时只读一次（CalenorIslandHUD.m:444）。
        UISlider *lenSl = [self lyrSliderRow:sv y:y width:rw title:@"长度（0.75×–1.35×）"
                         min:0.75 max:1.35 value:[cfg floatForKey:@"ui_island_length" default:1.0]
                      action:@selector(islandLengthChanged:) fmt:@"%.2f×"];
        y += (_usesDangoLayout ? ((UIView *)lenSl.superview).frame.size.height : 56.0) + 8.0;
    }
    if (match(@"垂直位置")) {
        // [r9-fix] 量程按屏幕高度给足。旧实现死写 0–60pt，滑杆拖到底胶囊也只下去 60 点，
        // 这就是"单位太小、调不到下面"的原因，不是滑杆精度不够，是上限被限死了。
        UIView *hostView = _content.window ? _content.window : _content;
        CGRect sb = hostView ? hostView.bounds : CGRectMake(0, 0, 768, 1024);
        CGFloat maxY = MAX(160.0, floor(sb.size.height * 0.72));
        CGFloat curY = MAX(0.0, MIN(maxY, [cfg floatForKey:@"ui_island_y" default:0]));
        UISlider *iySl = [self lyrSliderRow:sv y:y width:rw title:@"垂直位置（只影响灵动岛）"
                                       min:0 max:maxY value:curY
                                    action:@selector(islandYChanged:) fmt:@"%.0f pt"];
        // [r9-fix] 该滑杆的 −/+ 步进改成 6pt（通用行仍是 0.5，互不影响）
        objc_setAssociatedObject(iySl, "wb_fine_step", @(6.0), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        y += (_usesDangoLayout ? ((UIView *)iySl.superview).frame.size.height : 56.0) + 8.0;
    }
    // R94：网易云账号入口已移出灵动岛设置，改为「设置」主页独立分类「网易云账号」。
    y += 4.0;
    y = [self hudResetButtonIn:sv width:rw y:y action:@selector(islandResetTapped)];
    return y;
}

// R26 D5：强制空闲开关行。键 calenor_island_force_idle 走 standardUserDefaults（岛侧 CalenorIslandHUD.m:143 读取，
// 并已监听 NSUserDefaultsDidChangeNotification，写盘即时重判，无需重建窗口）。
- (CGFloat)islandForceIdleRowIn:(UIView *)sv width:(CGFloat)rw y:(CGFloat)y {
    BOOL pad = ([UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad);
    CGFloat rowH = _usesDangoLayout ? CalenorWbDangoDynamicHeight(64.0) : (pad ? 52.0 : 40.0);
    UIView *glassCard = [[UIView alloc] initWithFrame:CGRectMake(0, y, rw, rowH)];
    glassCard.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    glassCard.layer.cornerRadius = 14.0;
    glassCard.layer.cornerCurve = kCACornerCurveContinuous;
    glassCard.layer.masksToBounds = YES;
    [sv addSubview:glassCard];
    [CalenorTheme applySettingsBlockStyle:glassCard];

    CGFloat titleH = _usesDangoLayout ? MAX(24.0, rowH * 0.38) : 20;
    CGFloat subY = y + (_usesDangoLayout ? MAX(24.0, rowH * 0.42) : (pad ? 21.0 : 16.0));
    UILabel *t = [[UILabel alloc] initWithFrame:CGRectMake(12, y, rw - 110, titleH)];
    t.text = @"歌词期间保持空闲";
    t.font = [UIFont systemFontOfSize:14.5 weight:UIFontWeightMedium];
    t.textColor = CalenorTheme.labelColor;
    t.adjustsFontForContentSizeCategory = _usesDangoLayout;
    [sv addSubview:t];
    UILabel *s = [[UILabel alloc] initWithFrame:CGRectMake(12, subY, rw - 110, _usesDangoLayout ? MAX(24.0, y + rowH - subY - 4.0) : 14)];
    s.text = @""; // R73：删注释小字
    s.font = [UIFont systemFontOfSize:10.5];
    s.textColor = CalenorTheme.tertiaryLabelColor;
    s.numberOfLines = _usesDangoLayout ? 2 : 1;
    s.adjustsFontForContentSizeCategory = _usesDangoLayout;
    s.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [sv addSubview:s];
    UISwitch *sw = [[UISwitch alloc] init];
    sw.on = [[NSUserDefaults standardUserDefaults] boolForKey:@"calenor_island_force_idle"];
    [sw addTarget:self action:@selector(islandForceIdleChanged:) forControlEvents:UIControlEventValueChanged];
    // R30 项08：开关向左微调 8pt（右边距 25→33pt），避免顶出右缘；仅挪位，不重排行高/标签宽度。
    sw.frame = CGRectMake(rw - 84, y + (rowH - 31.0) * 0.5, 51, 31);
    sw.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
    [sv addSubview:sw];
    return y + rowH;
}

- (void)islandForceIdleChanged:(UISwitch *)sw {
    // 岛侧读 standardUserDefaults（不是 CalenorConfig plist），并已监听 NSUserDefaultsDidChangeNotification → 写盘即生效。
    [[NSUserDefaults standardUserDefaults] setBool:sw.isOn forKey:@"calenor_island_force_idle"];
    if (_usesDangoLayout) [CalenorUISfx play:(sw.isOn ? CalenorSfxOn : CalenorSfxOff)];
}

// R26 F1：网易云账号入口行。点进去是 CalenorNeteaseLoginView（已登录显示昵称/会员/UID/退出登录；未登录拉官方扫码）。
- (CGFloat)neteaseAccountRowIn:(UIView *)sv width:(CGFloat)rw y:(CGFloat)y {
    BOOL pad = ([UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad);
    CGFloat rowH = _usesDangoLayout ? CalenorWbDangoDynamicHeight(58.0) : (pad ? 52.0 : 40.0);
    UIButton *row = [UIButton buttonWithType:UIButtonTypeCustom];
    row.frame = CGRectMake(0, y, rw, rowH);
    row.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    row.backgroundColor = [UIColor clearColor];
    row.layer.cornerRadius = 14.0;
    row.layer.cornerCurve = kCACornerCurveContinuous;
    row.layer.masksToBounds = YES;
    [row addTarget:self action:@selector(neteaseAccountTapped) forControlEvents:UIControlEventTouchUpInside];
    [sv addSubview:row];
    [CalenorTheme applySettingsBlockStyle:row];

    UILabel *t = [[UILabel alloc] initWithFrame:CGRectMake(12, y, rw - 60, 20)];
    t.text = @"网易云账号";
    t.font = [UIFont systemFontOfSize:14.5 weight:UIFontWeightMedium];
    t.textColor = CalenorTheme.labelColor;
    t.adjustsFontForContentSizeCategory = _usesDangoLayout;
    [sv addSubview:t];

    BOOL logged = [CalenorMusicAuth shared].hasSession;
    NSString *detail = logged
        ? ([CalenorMusicAuth shared].nickname.length ? [CalenorMusicAuth shared].nickname : @"已登录")
        : @"未登录 · 点此扫码登录";
    UILabel *s = [[UILabel alloc] initWithFrame:CGRectMake(12, y + 21, rw - 60, 14)];
    s.text = detail;
    s.font = [UIFont systemFontOfSize:10.5];
    s.textColor = logged ? [[CalenorTheme shared] accentColor] : CalenorTheme.tertiaryLabelColor;
    s.adjustsFontForContentSizeCategory = _usesDangoLayout;
    s.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [sv addSubview:s];

    UIImageView *chev = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"chevron.right"]];
    chev.tintColor = CalenorTheme.tertiaryLabelColor;
    chev.frame = CGRectMake(rw - 26, y + (rowH - 16.0) * 0.5, 10, 16);
    chev.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
    [sv addSubview:chev];
    return y + rowH;
}

- (void)neteaseAccountTapped {
    if (_usesDangoLayout) [CalenorUISfx play:CalenorSfxPage];
    // 保持 hudCat=1（灵动岛设置），返回后回到原分类页，不会跳到歌词页。
    self.hudCat = 1;
    self.hudDetailOpen = YES;
    [self clearContent];
    [self settingsBackButton:_content];
    CGRect frame = _content.bounds;
    frame.origin.y += 48;
    frame.size.height = MAX(0, frame.size.height - 48);
    UIView *host = [[UIView alloc] initWithFrame:frame];
    host.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [_content addSubview:host];
    // onClose 传 nil：宿主已在右上角放了返回键，账号页不再重复画关闭按钮。
    [CalenorNeteaseLoginView presentInView:host onClose:nil stateChanged:nil];
}

// 灵动岛开关行（抽取复用）
- (CGFloat)islandSwitchRowIn:(UIView *)sv width:(CGFloat)rw y:(CGFloat)y {
    BOOL pad = ([UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad);
    // B2b/§11.6：手机行高 40（含一行 10.5pt 副标题，30pt 会压副标题）；iPad/dango 回退 R19。
    CGFloat rowH = _usesDangoLayout ? CalenorWbDangoDynamicHeight(64.0) : (pad ? 52.0 : 40.0);
    UIView *glassCard = [[UIView alloc] initWithFrame:CGRectMake(0, y, rw, rowH)];
    glassCard.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    glassCard.layer.cornerRadius = 14.0;
    glassCard.layer.cornerCurve = kCACornerCurveContinuous;
    glassCard.layer.masksToBounds = YES;
    [sv addSubview:glassCard];
    [CalenorTheme applySettingsBlockStyle:glassCard];

    CGFloat titleH = _usesDangoLayout ? MAX(24.0, rowH * 0.38) : 20;
    CGFloat subY = y + (_usesDangoLayout ? MAX(24.0, rowH * 0.42) : (pad ? 21.0 : 16.0));
    UILabel *t = [[UILabel alloc] initWithFrame:CGRectMake(12, y, rw - 110, titleH)];
    t.text = @"灵动岛开关";
    t.font = [UIFont systemFontOfSize:14.5 weight:UIFontWeightMedium];
    t.textColor = CalenorTheme.labelColor;
    t.adjustsFontForContentSizeCategory = _usesDangoLayout;
    [sv addSubview:t];
    UILabel *s = [[UILabel alloc] initWithFrame:CGRectMake(12, subY, rw - 110, _usesDangoLayout ? MAX(24.0, y + rowH - subY - 4.0) : 14)];
    s.text = @""; // R73：删注释小字
    s.font = [UIFont systemFontOfSize:10.5];
    s.textColor = CalenorTheme.tertiaryLabelColor;
    s.numberOfLines = _usesDangoLayout ? 2 : 1;
    s.adjustsFontForContentSizeCategory = _usesDangoLayout;
    s.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [sv addSubview:s];
    UISwitch *sw = [[UISwitch alloc] init];
    sw.on = [[CalenorConfig shared] boolForKey:@"ui_island_on" default:NO];
    [sw addTarget:self action:@selector(islandSwChanged:) forControlEvents:UIControlEventValueChanged];
    // R30 项08：开关向左微调 8pt（右边距 25→33pt），避免顶出右缘；仅挪位，不重排行高/标签宽度。
    sw.frame = CGRectMake(rw - 84, y + (rowH - 31.0) * 0.5, 51, 31);
    sw.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
    [sv addSubview:sw];
    return y + rowH;
}

// 灵动岛样式行（抽取复用）
- (CGFloat)islandStyleRowIn:(UIView *)sv width:(CGFloat)rw y:(CGFloat)y {
    BOOL pad = ([UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad);
    // B2b/§11.6：手机行高 30（段控件 28pt 可容纳）；iPad/dango 回退 R19。
    CGFloat rowH = _usesDangoLayout ? CalenorWbDangoDynamicHeight(48.0) : (pad ? 40.0 : 30.0);
    UIView *glassCard = [[UIView alloc] initWithFrame:CGRectMake(0, y, rw, rowH)];
    glassCard.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    glassCard.layer.cornerRadius = 14.0;
    glassCard.layer.cornerCurve = kCACornerCurveContinuous;
    glassCard.layer.masksToBounds = YES;
    [sv addSubview:glassCard];
    [CalenorTheme applySettingsBlockStyle:glassCard];

    UILabel *stl = [[UILabel alloc] initWithFrame:CGRectMake(12, y, MAX(100.0, rw - 260.0), _usesDangoLayout ? rowH : 24)];
    stl.text = @"灵动岛样式";
    stl.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    stl.textColor = CalenorTheme.labelColor;
    stl.adjustsFontForContentSizeCategory = _usesDangoLayout;
    [sv addSubview:stl];
    UISegmentedControl *seg = [[UISegmentedControl alloc] initWithItems:@[@"分离双胶囊", @"整体胶囊"]];
    seg.selectedSegmentIndex = [[CalenorConfig shared] integerForKey:@"ui_island_style" default:0];
    [seg addTarget:self action:@selector(islandStyleChanged:) forControlEvents:UIControlEventValueChanged];
    CGFloat segH = _usesDangoLayout ? 32 : 28;
    seg.frame = CGRectMake(rw - 250, y + (rowH - segH) * 0.5, 230, segH);
    seg.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
    [sv addSubview:seg];
    return y + rowH;
}

- (void)openIslandSettings {
    // [r9-fix] 同上：锁定分类=灵动岛，防止重建后回落成歌词行（这就是"调灵动岛却把歌词调歪"的真因）
    self.hudCat = 1;
    self.hudDetailOpen = YES;
    [self clearContent];
    CGFloat W = _content.bounds.size.width;
    UIScrollView *sv = [[UIScrollView alloc] initWithFrame:_content.bounds];
    sv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [_content addSubview:sv];
    [self settingsBackButton:sv];
    [self buildNowPlayingChip:48];
    // R20 第九轮：芯片高 38pt（48→86），行起始旧为 54，与芯片/“常用”标题叠在一起；下移到 96 留 10pt 间隙。
    CGFloat y = [self buildIslandRowsIn:sv width:W y:96];
    sv.contentSize = CGSizeMake(W, y + 8);
}

// v1.7.0 灵动岛新增动作
- (void)islandScaleChanged:(UISlider *)sl {
    [[CalenorConfig shared] setFloat:sl.value forKey:@"ui_island_scale"];
    [[CalenorConfig shared] saveNow];
    [self lyrSliderSync:sl];
    [[CalenorIslandHUD shared] reloadAppearance];
}
- (void)islandLengthChanged:(UISlider *)sl {
    float v = MAX(sl.minimumValue, MIN(sl.maximumValue, sl.value));
    [[CalenorConfig shared] setFloat:v forKey:@"ui_island_length"];
    [[CalenorConfig shared] saveNow];
    [self lyrSliderSync:sl];
    [[CalenorIslandHUD shared] reloadAppearance];
}
- (void)islandYChanged:(UISlider *)sl {
    // [r9-fix] 只写 ui_island_y，只刷灵动岛；与 lyr_y / lyr2_y 完全无关
    float v = MAX(sl.minimumValue, MIN(sl.maximumValue, sl.value));
    [[CalenorConfig shared] setFloat:v forKey:@"ui_island_y"];
    [[CalenorConfig shared] saveNow];
    [self lyrSliderSync:sl];
    [[CalenorIslandHUD shared] reloadAppearance];
}
- (void)islandResetTapped {
    CalenorConfig *cfg = [CalenorConfig shared];
    [cfg setFloat:1.0 forKey:@"ui_island_scale"];
    [cfg setFloat:1.0 forKey:@"ui_island_length"];
    [cfg setFloat:0.0 forKey:@"ui_island_y"];
    [cfg setInteger:0 forKey:@"ui_island_style"]; // v1.8.0：ui_island_glass 已随全局毛玻璃开关，不再单独恢复
    [cfg saveNow];
    [[CalenorIslandHUD shared] reloadAppearance];
    [self showTab:CalenorWbTabSettings];
}

#pragma mark - 灵动岛设置控件

- (UISlider *)lyrSliderRow:(UIView *)sv y:(CGFloat)y width:(CGFloat)w
                     title:(NSString *)title min:(float)min max:(float)max
                     value:(float)v action:(SEL)action fmt:(NSString *)fmt {
    BOOL pad = ([UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad);
    // B2b/§11.6：仅手机横屏（926×428 级）压榨留白；iPad/dango 分支回退 R19 基线常量。
    // 滑杆行含标签+滑杆+±步进按钮，行高不取建议 30pt（会切滑杆），手机取 44pt。
    CGFloat rowH = _usesDangoLayout ? CalenorWbDangoDynamicHeight(60.0) : (pad ? 52.0 : 44.0);
    UIView *row = [[UIView alloc] initWithFrame:CGRectMake(0, y, w, rowH)];
    row.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    row.layer.cornerRadius = 14.0;
    row.layer.cornerCurve = kCACornerCurveContinuous;
    row.layer.masksToBounds = YES;
    [sv addSubview:row];
    [CalenorTheme applySettingsBlockStyle:row];

    UILabel *t = [[UILabel alloc] init];
    t.translatesAutoresizingMaskIntoConstraints = NO;
    t.text = title;
    t.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    t.textColor = CalenorTheme.labelColor;
    t.lineBreakMode = NSLineBreakByTruncatingTail;
    [t setContentHuggingPriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    [row addSubview:t];

    UILabel *val = [[UILabel alloc] init];
    val.translatesAutoresizingMaskIntoConstraints = NO;
    val.text = [NSString stringWithFormat:fmt, v];
    val.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightRegular];
    val.textColor = [[CalenorTheme shared] accentColor];
    val.textAlignment = NSTextAlignmentRight;
    val.tag = 0x8801;
    objc_setAssociatedObject(val, "wb_fmt", fmt, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [row addSubview:val];

    UISlider *sl = [[UISlider alloc] init];
    sl.translatesAutoresizingMaskIntoConstraints = NO;
    sl.minimumValue = min;
    sl.maximumValue = max;
    sl.value = v;
    sl.minimumTrackTintColor = [[CalenorTheme shared] accentColor];
    [sl addTarget:self action:action forControlEvents:UIControlEventValueChanged];
    objc_setAssociatedObject(sl, "wb_val", val, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [row addSubview:sl];

    UIButton *minus = [UIButton buttonWithType:UIButtonTypeCustom];
    UIButton *plus = [UIButton buttonWithType:UIButtonTypeCustom];
    for (UIButton *fine in @[minus, plus]) {
        fine.translatesAutoresizingMaskIntoConstraints = NO;
        fine.backgroundColor = [[CalenorTheme shared] accentSoftColor];
        fine.layer.cornerRadius = 6.0;
        fine.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
        [fine setTitleColor:[[CalenorTheme shared] accentColor] forState:UIControlStateNormal];
        objc_setAssociatedObject(fine, "wb_fine_slider", sl, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [fine addTarget:self action:@selector(lyrFineAdjust:) forControlEvents:UIControlEventTouchUpInside];
        [row addSubview:fine];
    }
    [minus setTitle:@"−" forState:UIControlStateNormal];
    [plus setTitle:@"+" forState:UIControlStateNormal];
    objc_setAssociatedObject(minus, "wb_fine_delta", @(-0.5f), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(plus, "wb_fine_delta", @(0.5f), OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    [NSLayoutConstraint activateConstraints:@[
        [NSLayoutConstraint constraintWithItem:t attribute:NSLayoutAttributeLeading relatedBy:NSLayoutRelationEqual toItem:row attribute:NSLayoutAttributeLeading multiplier:1.0 constant:12.0],
        [NSLayoutConstraint constraintWithItem:t attribute:NSLayoutAttributeTop relatedBy:NSLayoutRelationEqual toItem:row attribute:NSLayoutAttributeTop multiplier:1.0 constant:6.0],
        [NSLayoutConstraint constraintWithItem:t attribute:NSLayoutAttributeTrailing relatedBy:NSLayoutRelationLessThanOrEqual toItem:val attribute:NSLayoutAttributeLeading multiplier:1.0 constant:-12.0],
        [NSLayoutConstraint constraintWithItem:val attribute:NSLayoutAttributeTrailing relatedBy:NSLayoutRelationEqual toItem:minus attribute:NSLayoutAttributeLeading multiplier:1.0 constant:-12.0],
        [NSLayoutConstraint constraintWithItem:val attribute:NSLayoutAttributeTop relatedBy:NSLayoutRelationEqual toItem:row attribute:NSLayoutAttributeTop multiplier:1.0 constant:6.0],
        [NSLayoutConstraint constraintWithItem:val attribute:NSLayoutAttributeWidth relatedBy:NSLayoutRelationEqual toItem:nil attribute:NSLayoutAttributeNotAnAttribute multiplier:1.0 constant:70.0],
        [NSLayoutConstraint constraintWithItem:plus attribute:NSLayoutAttributeTrailing relatedBy:NSLayoutRelationEqual toItem:row attribute:NSLayoutAttributeTrailing multiplier:1.0 constant:-12.0],
        [NSLayoutConstraint constraintWithItem:minus attribute:NSLayoutAttributeTrailing relatedBy:NSLayoutRelationEqual toItem:plus attribute:NSLayoutAttributeLeading multiplier:1.0 constant:-8.0],
        [NSLayoutConstraint constraintWithItem:plus attribute:NSLayoutAttributeWidth relatedBy:NSLayoutRelationEqual toItem:nil attribute:NSLayoutAttributeNotAnAttribute multiplier:1.0 constant:30.0],
        [NSLayoutConstraint constraintWithItem:plus attribute:NSLayoutAttributeHeight relatedBy:NSLayoutRelationEqual toItem:nil attribute:NSLayoutAttributeNotAnAttribute multiplier:1.0 constant:22.0],
        [NSLayoutConstraint constraintWithItem:minus attribute:NSLayoutAttributeWidth relatedBy:NSLayoutRelationEqual toItem:nil attribute:NSLayoutAttributeNotAnAttribute multiplier:1.0 constant:30.0],
        [NSLayoutConstraint constraintWithItem:minus attribute:NSLayoutAttributeHeight relatedBy:NSLayoutRelationEqual toItem:nil attribute:NSLayoutAttributeNotAnAttribute multiplier:1.0 constant:22.0],
        [NSLayoutConstraint constraintWithItem:plus attribute:NSLayoutAttributeCenterY relatedBy:NSLayoutRelationEqual toItem:row attribute:NSLayoutAttributeCenterY multiplier:1.0 constant:0.0],
        [NSLayoutConstraint constraintWithItem:minus attribute:NSLayoutAttributeCenterY relatedBy:NSLayoutRelationEqual toItem:row attribute:NSLayoutAttributeCenterY multiplier:1.0 constant:0.0],
        [NSLayoutConstraint constraintWithItem:sl attribute:NSLayoutAttributeLeading relatedBy:NSLayoutRelationEqual toItem:row attribute:NSLayoutAttributeLeading multiplier:1.0 constant:12.0],
        [NSLayoutConstraint constraintWithItem:sl attribute:NSLayoutAttributeTrailing relatedBy:NSLayoutRelationEqual toItem:row attribute:NSLayoutAttributeTrailing multiplier:1.0 constant:-12.0],
        [NSLayoutConstraint constraintWithItem:sl attribute:NSLayoutAttributeTop relatedBy:NSLayoutRelationEqual toItem:val attribute:NSLayoutAttributeBottom multiplier:1.0 constant:3.0],
        [NSLayoutConstraint constraintWithItem:sl attribute:NSLayoutAttributeBottom relatedBy:NSLayoutRelationEqual toItem:row attribute:NSLayoutAttributeBottom multiplier:1.0 constant:-4.0]
    ]];
    return sl;
}

- (void)lyrFineAdjust:(UIButton *)button {
    UISlider *sl = objc_getAssociatedObject(button, "wb_fine_slider");
    NSNumber *delta = objc_getAssociatedObject(button, "wb_fine_delta");
    if (![sl isKindOfClass:[UISlider class]] || !delta) return;
    // [r9-fix] 某一行可以给自己的滑杆指定步进（如灵动岛垂直位置 6pt），未指定才走通用的 0.5 档吸附
    NSNumber *step = objc_getAssociatedObject(sl, "wb_fine_step");
    float value;
    if (step) {
        float s = step.floatValue;
        value = sl.value + (delta.floatValue < 0 ? -s : s);
    } else {
        value = roundf((sl.value + delta.floatValue) * 2.0f) / 2.0f;
    }
    sl.value = MAX(sl.minimumValue, MIN(sl.maximumValue, value));
    [sl sendActionsForControlEvents:UIControlEventValueChanged];
}

- (void)lyrSliderSync:(UISlider *)sl {
    // v1.9.11 修复：只刷新本滑杆绑定的值标签（旧实现整页遍历 tag=0x8801 导致跨滑杆串值）
    UILabel *val = objc_getAssociatedObject(sl, "wb_val");
    if (!val || ![val isKindOfClass:[UILabel class]]) return;
    NSString *fmt = objc_getAssociatedObject(val, "wb_fmt");
    if (fmt) val.text = [NSString stringWithFormat:fmt, sl.value];
}

- (CGFloat)hudSectionHeader:(NSString *)t in:(UIView *)sv width:(CGFloat)rw y:(CGFloat)y {
    CGFloat h = _usesDangoLayout ? CalenorWbDangoDynamicHeight(24.0) : 18.0;
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(12, y, rw - 24, h)];
    label.text = t;
    label.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    label.textColor = CalenorTheme.secondaryLabelColor;
    label.adjustsFontForContentSizeCategory = _usesDangoLayout;
    [sv addSubview:label];
    // B2b/§11.6：标题左右/上下留白 12pt；dango 回退 R19 的 D(30)。
    return y + (_usesDangoLayout ? CalenorWbDangoDynamicHeight(30.0) : 22.0);
}

// 恢复默认按钮（抽取复用）
- (CGFloat)hudResetButtonIn:(UIView *)sv width:(CGFloat)rw y:(CGFloat)y action:(SEL)action {
    UIButton *reset = [UIButton buttonWithType:UIButtonTypeCustom];
    CGFloat buttonH = _usesDangoLayout ? CalenorWbDangoDynamicHeight(40.0) : 36.0;
    reset.frame = CGRectMake(12, y + 4, _usesDangoLayout ? 140 : 130, buttonH);
    reset.layer.cornerRadius = 18;
    reset.layer.masksToBounds = YES;
    reset.layer.borderWidth = 1;
    reset.layer.borderColor = [[CalenorTheme shared] accentColor].CGColor;
    [reset setTitle:@"恢复默认" forState:UIControlStateNormal];
    [reset setTitleColor:[[CalenorTheme shared] accentColor] forState:UIControlStateNormal];
    reset.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    [reset addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [sv addSubview:reset];
    return y + buttonH + 12.0;
}

- (UIView *)settingsRow:(UIScrollView *)sv y:(CGFloat)y title:(NSString *)title subtitle:(NSString *)subtitle {
    UILabel *t = [[UILabel alloc] initWithFrame:CGRectMake(20, y, sv.bounds.size.width - 110, 20)];
    t.text = title;
    t.font = [UIFont systemFontOfSize:14.5 weight:UIFontWeightMedium];
    t.textColor = CalenorTheme.labelColor;
    [sv addSubview:t];
    UILabel *s = [[UILabel alloc] initWithFrame:CGRectMake(20, y + 21, sv.bounds.size.width - 110, 14)];
    s.text = subtitle;
    s.font = [UIFont systemFontOfSize:10.5];
    s.textColor = CalenorTheme.tertiaryLabelColor;
    [sv addSubview:s];
    return t;
}

- (void)islandSwChanged:(UISwitch *)sw { [[CalenorIslandHUD shared] setEnabled:sw.isOn]; }
- (void)islandStyleChanged:(UISegmentedControl *)seg {
    [[CalenorConfig shared] setInteger:seg.selectedSegmentIndex forKey:@"ui_island_style"];
    [[CalenorIslandHUD shared] reloadAppearance];
}

#pragma mark - 底部播放条（订阅状态源；示例图底部结构：封面+信息+控制+进度）

- (void)pbCoverTapped {
    [[CalenorVinylPlayerPopup shared] show];
}

- (void)buildPlayerBar {
    _playerBar = [[UIView alloc] init];
    _playerBar.backgroundColor = [UIColor colorWithWhite:1 alpha:0.28];
    // 顶部发丝线
    UIView *hair = [[UIView alloc] initWithFrame:CGRectMake(0, 0, self.bounds.size.width, 0.5)];
    hair.tag = 0x7700;
    hair.backgroundColor = CalenorTheme.hairlineColor;
    hair.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [_playerBar addSubview:hair];

    _pbCover = [[UIImageView alloc] initWithFrame:CGRectMake(14, 12, 40, 40)];
    _pbCover.layer.cornerRadius = 8;
    _pbCover.layer.masksToBounds = YES;
    _pbCover.contentMode = UIViewContentModeScaleAspectFill;
    _pbCover.backgroundColor = [UIColor colorWithWhite:1 alpha:0.4];
    _pbCover.tintColor = CalenorTheme.tertiaryLabelColor;
    _pbCover.image = [UIImage systemImageNamed:@"music.note"];
    [_playerBar addSubview:_pbCover];
    // v1.9.0：点播放条封面 → 黑胶唱片播放弹窗（与灵动岛胶囊同入口）
    _pbCover.userInteractionEnabled = YES;
    UITapGestureRecognizer *pbTap = [[UITapGestureRecognizer alloc] initWithTarget:self
                                                                            action:@selector(pbCoverTapped)];
    [_pbCover addGestureRecognizer:pbTap];

    _pbTitle = [[UILabel alloc] init];
    _pbTitle.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightSemibold];
    _pbTitle.textColor = CalenorTheme.labelColor;
    _pbTitle.text = @"未在播放";
    _pbTitle.userInteractionEnabled = YES;
    [_pbTitle addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(pbCoverTapped)]];
    [_playerBar addSubview:_pbTitle];

    _pbArtist = [[UILabel alloc] init];
    _pbArtist.font = [UIFont systemFontOfSize:11];
    _pbArtist.textColor = CalenorTheme.secondaryLabelColor;
    [_playerBar addSubview:_pbArtist];

    _pbLyric = [[UILabel alloc] init];
    _pbLyric.font = [UIFont systemFontOfSize:10.5];
    _pbLyric.textColor = [[CalenorTheme shared] accentColor];
    _pbLyric.textAlignment = NSTextAlignmentRight;
    [_playerBar addSubview:_pbLyric];

    // 控制按钮（上一首 / 播放暂停 / 下一首）
    UIButton *prev = [self pbButton:@"backward.fill" action:@selector(pbPrev)];
    UIButton *play = [self pbButton:@"play.fill" action:@selector(pbPlayPause)];
    UIButton *next = [self pbButton:@"forward.fill" action:@selector(pbNext)];
    play.tag = 0x7701;
    prev.tag = 0x7702; next.tag = 0x7703;
    _pbPlayBtn = play;

    _pbHeartBtn = [self dangoBarButton:@"heart" action:@selector(pbHeartTapped)];
    _pbHeartBtn.tag = 0x7720;
    _pbAddBtn = [self dangoBarButton:@"plus" action:@selector(pbAddTapped)];
    _pbAddBtn.tag = 0x7721;
    _pbVolume = [[UISlider alloc] init];
    _pbVolume.minimumValue = 0.0; _pbVolume.maximumValue = 1.0;
    _pbVolume.value = [CalenorPlayerEngine shared].musicVolume;
    _pbVolume.minimumTrackTintColor = [[CalenorTheme shared] accentColor];
    _pbVolume.maximumTrackTintColor = [UIColor colorWithWhite:0 alpha:0.12];
    [_pbVolume addTarget:self action:@selector(pbVolumeChanged:) forControlEvents:UIControlEventValueChanged];
    [_pbVolume addTarget:self action:@selector(pbVolumeEnded:) forControlEvents:(UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel)];
    [_playerBar addSubview:_pbVolume];
    _pbQueueBtn = [self dangoBarButton:@"list.bullet" action:@selector(pbQueueTapped)];
    _pbQueueBtn.tag = 0x7722;
    _pbMoreBtn = [self dangoBarButton:@"slider.horizontal.3" action:@selector(pbMoreTapped)];
    _pbMoreBtn.tag = 0x7723;
    for (UIView *v in @[_pbHeartBtn, _pbAddBtn, _pbVolume, _pbQueueBtn, _pbMoreBtn]) v.hidden = YES;

    _pbSlider = [[UISlider alloc] init];
    _pbSlider.minimumTrackTintColor = [[CalenorTheme shared] accentColor];
    _pbSlider.maximumTrackTintColor = [UIColor colorWithWhite:0 alpha:0.12];
    [_pbSlider addTarget:self action:@selector(pbSeekBegan) forControlEvents:UIControlEventTouchDown];
    [_pbSlider addTarget:self action:@selector(pbSeekChanged:) forControlEvents:UIControlEventValueChanged];
    [_pbSlider addTarget:self action:@selector(pbSeekEnded:) forControlEvents:(UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel)];
    [_playerBar addSubview:_pbSlider];

    _pbTime = [[UILabel alloc] init];
    _pbTime.tag = 0x7724;
    _pbTime.font = [UIFont monospacedDigitSystemFontOfSize:10.5 weight:UIFontWeightRegular];
    _pbTime.textColor = CalenorTheme.tertiaryLabelColor;
    [_playerBar addSubview:_pbTime];
    _pbTotalTime = [[UILabel alloc] init];
    _pbTotalTime.tag = 0x7725;
    _pbTotalTime.font = [UIFont monospacedDigitSystemFontOfSize:10.5 weight:UIFontWeightRegular];
    _pbTotalTime.textColor = CalenorTheme.tertiaryLabelColor;
    _pbTotalTime.textAlignment = NSTextAlignmentRight;
    _pbTotalTime.hidden = YES;
    [_playerBar addSubview:_pbTotalTime];
    // 内部控件布局统一由 layoutPlayerBarControls 按真实宽度排（v1.6.1 修复 10pt 初始 frame 问题）
    CalenorThemeApplyLiquidFinish(_playerBar, 0.0); // v1.7.0：播放条液态玻璃收尾（顶部高光+亮边）
}

- (UIButton *)dangoBarButton:(NSString *)symbol action:(SEL)action {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    [b setImage:[UIImage systemImageNamed:symbol] forState:UIControlStateNormal];
    b.tintColor = CalenorTheme.secondaryLabelColor;
    b.layer.cornerRadius = 10;
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [b addTarget:self action:@selector(wbButtonClick:) forControlEvents:UIControlEventTouchUpInside];
    [b addTarget:self action:@selector(wbControlTouchDown:) forControlEvents:UIControlEventTouchDown];
    [b addTarget:self action:@selector(wbControlTouchUp:) forControlEvents:(UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel)];
    [_playerBar addSubview:b];
    return b;
}

- (void)wbButtonClick:(UIButton *)b {
    if (_usesDangoLayout) [CalenorUISfx play:CalenorSfxClick];
}

- (void)wbControlTouchDown:(UIButton *)b {
    if (CalenorWbMicroAnimationsAllowed()) [UIView animateWithDuration:0.12 animations:^{ b.transform = CGAffineTransformMakeScale(0.92, 0.92); }];
    else b.transform = CGAffineTransformIdentity;
}
- (void)wbControlTouchUp:(UIButton *)b {
    if (CalenorWbMicroAnimationsAllowed()) [UIView animateWithDuration:0.18 delay:0 usingSpringWithDamping:0.8 initialSpringVelocity:0 options:0 animations:^{ b.transform = CGAffineTransformIdentity; } completion:nil];
    else b.transform = CGAffineTransformIdentity;
}
- (void)ensureMusicLogin:(void (^)(BOOL))completion {
    if (!completion) return;
    CalenorMusicAuth *auth = [CalenorMusicAuth shared];
    if (auth.hasSession && auth.accountId > 0) { completion(YES); return; }
    __weak typeof(self) wself = self;
    [auth presentLoginOnWindow:self.window completion:^(BOOL success) {
        __strong typeof(wself) self = wself;
        if (!self) { completion(NO); return; }
        if (!success) { completion(NO); return; }
        [auth refreshAccountInfo:^(BOOL ok) { completion(ok); }];
    }];
}

- (void)pbHeartTapped {
    if (!_usesDangoLayout) {
        [CalenorToastView showToast:@"红心入口已保留，网易云收藏接口尚未接入" isError:NO];
        return;
    }
    if (_usesDangoLayout) [CalenorUISfx play:CalenorSfxClick];
    [self dismissMorePanel];
    long long songId = [CalenorPlaybackStore shared].trackId;
    if (songId <= 0) { [CalenorToastView showToast:@"当前没有可收藏的歌曲" isError:YES]; return; }
    __weak typeof(self) wself = self;
    [self ensureMusicLogin:^(BOOL ok) {
        __strong typeof(wself) self = wself;
        if (!self || !ok) return;
        self.pbHeartBtn.enabled = NO;
        [CalenorToastView showToast:@"正在加入我喜欢的音乐…" isError:NO];
        [[CalenorNemApi shared] likeSong:songId completion:^(__unused id result, NSError *error) {
            self.pbHeartBtn.enabled = YES;
            if (error) [CalenorToastView showToast:error.localizedDescription ?: @"收藏失败，请稍后重试" isError:YES];
            else [CalenorToastView showToast:@"已加入我喜欢的音乐" isError:NO];
        }];
    }];
}

- (void)pbAddTapped {
    if (!_usesDangoLayout) {
        [CalenorToastView showToast:@"加入歌单入口已保留，网易云歌单写入接口尚未接入" isError:NO];
        return;
    }
    if (_usesDangoLayout) [CalenorUISfx play:CalenorSfxClick];
    [self dismissMorePanel];
    long long songId = [CalenorPlaybackStore shared].trackId;
    if (songId <= 0) { [CalenorToastView showToast:@"当前没有可添加的歌曲" isError:YES]; return; }
    __weak typeof(self) wself = self;
    [self ensureMusicLogin:^(BOOL ok) {
        __strong typeof(wself) self = wself;
        if (!self || !ok) return;
        [CalenorToastView showToast:@"正在读取你的歌单…" isError:NO];
        [[CalenorNemApi shared] userPlaylists:^(id result, NSError *error) {
            if (error) {
                [CalenorToastView showToast:error.localizedDescription ?: @"读取歌单失败" isError:YES];
                return;
            }
            NSArray *lists = [result isKindOfClass:[NSArray class]] ? result : @[];
            long long uid = [CalenorMusicAuth shared].accountId;
            NSMutableArray<NSDictionary *> *owned = [NSMutableArray array];
            for (id item in lists) {
                if (![item isKindOfClass:[NSDictionary class]]) continue;
                NSDictionary *pl = item;
                long long pid = [pl[@"id"] respondsToSelector:@selector(longLongValue)] ? [pl[@"id"] longLongValue] : 0;
                if (pid <= 0) continue;
                id creator = pl[@"creator"];
                long long creatorId = ([creator isKindOfClass:[NSDictionary class]] && [creator[@"userId"] respondsToSelector:@selector(longLongValue)])
                    ? [creator[@"userId"] longLongValue] : 0;
                if (uid > 0 && creatorId != uid) continue;
                [owned addObject:pl];
            }
            if (owned.count == 0) {
                [CalenorToastView showToast:@"暂无可写入的歌单，请先在网易云创建" isError:YES];
                return;
            }
            UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"加入歌单" message:nil
                                                                     preferredStyle:UIAlertControllerStyleActionSheet];
            for (NSDictionary *pl in owned) {
                long long pid = [pl[@"id"] longLongValue];
                NSString *name = [pl[@"name"] isKindOfClass:[NSString class]] ? pl[@"name"] : @"未命名歌单";
                [sheet addAction:[UIAlertAction actionWithTitle:name style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action) {
                    [CalenorToastView showToast:[NSString stringWithFormat:@"正在加入《%@》…", name] isError:NO];
                    [[CalenorNemApi shared] addSongToPlaylist:pid songId:songId completion:^(__unused id addResult, NSError *addError) {
                        if (addError) [CalenorToastView showToast:addError.localizedDescription ?: @"加入歌单失败" isError:YES];
                        else [CalenorToastView showToast:[NSString stringWithFormat:@"已加入《%@》", name] isError:NO];
                    }];
                }]];
            }
            [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
            sheet.popoverPresentationController.sourceView = self.pbAddBtn.hidden ? self.playerBar : self.pbAddBtn;
            sheet.popoverPresentationController.sourceRect = (self.pbAddBtn.hidden ? self.playerBar.bounds : self.pbAddBtn.bounds);
            sheet.popoverPresentationController.permittedArrowDirections = UIPopoverArrowDirectionAny;
            UIViewController *presenter = self.window.rootViewController;
            while (presenter.presentedViewController) presenter = presenter.presentedViewController;
            [presenter presentViewController:sheet animated:YES completion:nil];
        }];
    }];
}
- (void)pbVolumeChanged:(UISlider *)slider {
    // R68：拖动中限频写增益（约 40Hz），不写盘；避免逐 tick 压 AVPlayer 音频管线造成滑块卡顿
    [[CalenorPlayerEngine shared] applyMusicVolumeLiveThrottled:slider.value force:NO];
}
- (void)pbVolumeEnded:(UISlider *)slider {
    [[CalenorPlayerEngine shared] applyMusicVolumeLiveThrottled:slider.value force:YES];
    [[CalenorPlayerEngine shared] persistMusicVolume];
}
- (void)pbQueueTapped {
    if (_usesDangoLayout) [self dismissMorePanel];
    [self showTab:CalenorWbTabQueue];
}
- (void)dismissMorePanel {
    [_pbMorePanel removeFromSuperview];
    _pbMorePanel = nil;
    _pbMoreContent = nil;
}
- (void)pbMoreTapped {
    if (_pbMorePanel) { [self dismissMorePanel]; return; }
    UIView *panel = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 300)];
    panel.layer.cornerRadius = 16;
    panel.layer.masksToBounds = YES;
    // R20：声音设置弹板属次级浮层，frost 填充+描边替代毛玻璃。
    [[CalenorTheme shared] applyVeilToPanel:panel material:CalenorThemeMaterialStandard];
    [_musicWindow addSubview:panel];
    _pbMorePanel = panel;

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(16, 10, 220, 24)];
    title.text = @"声音设置";
    title.font = CalenorWbUIFont(16, UIFontWeightSemibold);
    title.textColor = CalenorTheme.labelColor;
    [panel addSubview:title];
    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    close.frame = CGRectMake(276, 8, 32, 32);
    [close setImage:[UIImage systemImageNamed:@"xmark"] forState:UIControlStateNormal];
    close.tintColor = CalenorTheme.secondaryLabelColor;
    [close addTarget:self action:@selector(dismissMorePanel) forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:close];

    NSArray *tabItems = _usesDangoLayout ? @[@"均衡器", @"调音", @"音质", @"更多"] : @[@"均衡器", @"调音", @"音质"];
    UISegmentedControl *tabs = [[UISegmentedControl alloc] initWithItems:tabItems];
    tabs.frame = CGRectMake(12, 44, 296, 30);
    if (!_usesDangoLayout && self.pbMoreTab > 2) self.pbMoreTab = 0;
    tabs.selectedSegmentIndex = self.pbMoreTab;
    [tabs addTarget:self action:@selector(pbMoreTabChanged:) forControlEvents:UIControlEventValueChanged];
    [panel addSubview:tabs];
    _pbMoreContent = [[UIView alloc] initWithFrame:CGRectMake(8, 82, 304, 206)];
    [panel addSubview:_pbMoreContent];
    [self renderPbMoreContent];
    [self applyDangoFontsToView:panel];
    [self layoutMorePanel];
}
- (void)layoutMorePanel {
    if (!_pbMorePanel) return;
    CGFloat panelW = 320.0, panelH = 300.0;
    CGFloat x = CGRectGetMaxX(_playerBar.frame) - panelW - 8.0;
    CGFloat y = CGRectGetMinY(_playerBar.frame) - panelH - 10.0;
    _pbMorePanel.frame = CGRectMake(MAX(8.0, x), MAX(8.0, y), panelW, panelH);
}
- (void)pbMoreTabChanged:(UISegmentedControl *)tabs {
    self.pbMoreTab = tabs.selectedSegmentIndex;
    [self renderPbMoreContent];
}
- (void)renderPbMoreContent {
    if (!_pbMoreContent) return;
    [_pbMoreContent.subviews makeObjectsPerformSelector:@selector(removeFromSuperview)];
    CalenorConfig *cfg = [CalenorConfig shared];
    CGFloat W = _pbMoreContent.bounds.size.width;
    if (self.pbMoreTab == 0) {
        UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(8, 8, W - 16, 20)];
        label.text = @"均衡器预设";
        label.font = CalenorWbUIFont(12, UIFontWeightSemibold);
        label.textColor = CalenorTheme.secondaryLabelColor;
        [_pbMoreContent addSubview:label];
        UISegmentedControl *preset = [[UISegmentedControl alloc] initWithItems:@[@"原声", @"清澈人声", @"360°环绕"]];
        preset.frame = CGRectMake(8, 38, W - 16, 32);
        preset.selectedSegmentIndex = [cfg integerForKey:@"music_sound_preset" default:0];
        [preset addTarget:self action:@selector(pbEqPresetChanged:) forControlEvents:UIControlEventValueChanged];
        [_pbMoreContent addSubview:preset];
        UILabel *note = [[UILabel alloc] initWithFrame:CGRectMake(8, 86, W - 16, 70)];
        note.text = @"复用黑胶页的本地 DSP 预设，即时生效。\n360° 为立体声环绕，不是头部追踪。";
        note.font = CalenorWbUIFont(11, UIFontWeightRegular);
        note.textColor = CalenorTheme.tertiaryLabelColor;
        note.numberOfLines = 3;
        [_pbMoreContent addSubview:note];
    } else if (self.pbMoreTab == 1) {
        UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(8, 6, W - 80, 22)];
        label.text = @"空间声学";
        label.font = CalenorWbUIFont(13, UIFontWeightSemibold);
        label.textColor = CalenorTheme.labelColor;
        [_pbMoreContent addSubview:label];
        UISwitch *spatial = [[UISwitch alloc] initWithFrame:CGRectMake(W - 62, 2, 50, 30)];
        spatial.on = [cfg boolForKey:@"music_spatial_on" default:NO];
        [spatial addTarget:self action:@selector(pbSpatialChanged:) forControlEvents:UIControlEventValueChanged];
        [_pbMoreContent addSubview:spatial];
        UISegmentedControl *env = [[UISegmentedControl alloc] initWithItems:@[@"普通", @"洞穴", @"水下"]];
        env.frame = CGRectMake(8, 40, W - 16, 30);
        env.selectedSegmentIndex = [cfg integerForKey:@"music_spatial_env" default:0];
        [env addTarget:self action:@selector(pbEnvironmentChanged:) forControlEvents:UIControlEventValueChanged];
        [_pbMoreContent addSubview:env];
        UILabel *strength = [[UILabel alloc] initWithFrame:CGRectMake(8, 82, W - 16, 18)];
        strength.text = [NSString stringWithFormat:@"空间效果强度 · %d%%", (int)lround([cfg floatForKey:@"music_spatial_strength" default:0.55] * 100.0)];
        strength.font = CalenorWbUIFont(11, UIFontWeightRegular);
        strength.textColor = CalenorTheme.secondaryLabelColor;
        [_pbMoreContent addSubview:strength];
        UISlider *slider = [[UISlider alloc] initWithFrame:CGRectMake(8, 108, W - 16, 24)];
        slider.minimumValue = 0; slider.maximumValue = 1;
        slider.value = [cfg floatForKey:@"music_spatial_strength" default:0.55];
        slider.minimumTrackTintColor = [[CalenorTheme shared] accentColor];
        [slider addTarget:self action:@selector(pbStrengthChanged:) forControlEvents:UIControlEventValueChanged];
        [slider addTarget:self action:@selector(pbStrengthEnded:) forControlEvents:(UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel)];
        objc_setAssociatedObject(slider, "wb_strength_label", strength, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [_pbMoreContent addSubview:slider];
        UILabel *note = [[UILabel alloc] initWithFrame:CGRectMake(8, 146, W - 16, 42)];
        note.text = @"洞穴混响 / 水下低通，复用黑胶页空间声学逻辑。";
        note.font = CalenorWbUIFont(10.5, UIFontWeightRegular);
        note.textColor = CalenorTheme.tertiaryLabelColor;
        note.numberOfLines = 2;
        [_pbMoreContent addSubview:note];
    } else if (self.pbMoreTab == 2 || !_usesDangoLayout) {
        NSArray *names = @[@"标准", @"极高", @"无损", @"Hi-Res", @"母带全景声"];
        NSArray *keys = @[@"standard", @"exhigh", @"lossless", @"hires", @"jymaster"];
        NSString *current = [cfg objectForKey:@"music_quality" default:@"standard"];
        CGFloat gap = 6.0, bw = (W - 16 - gap * 2) / 3.0;
        for (NSInteger i = 0; i < (NSInteger)names.count; i++) {
            UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
            b.tag = 0x7740 + i;
            b.frame = CGRectMake(8 + (i % 3) * (bw + gap), 8 + (i / 3) * 40, bw, 32);
            [b setTitle:names[i] forState:UIControlStateNormal];
            b.titleLabel.font = CalenorWbUIFont(11, UIFontWeightMedium);
            b.layer.cornerRadius = 8;
            b.backgroundColor = [keys[i] isEqualToString:current]
                ? ([[CalenorTheme shared] prefersGlassSelectionHighlight] ? [UIColor colorWithWhite:1.0 alpha:0.22] : [[CalenorTheme shared] accentSoftColor])
                : [UIColor colorWithWhite:1 alpha:0.18];
            [b setTitleColor:CalenorTheme.labelColor forState:UIControlStateNormal];
            [b addTarget:self action:@selector(pbQualityTapped:) forControlEvents:UIControlEventTouchUpInside];
            [_pbMoreContent addSubview:b];
        }
        UILabel *note = [[UILabel alloc] initWithFrame:CGRectMake(8, 94, W - 16, 54)];
        note.text = @"音质由账号与曲目权益决定；切换后会按新档位重新请求当前歌曲。";
        note.font = CalenorWbUIFont(10.5, UIFontWeightRegular);
        note.textColor = CalenorTheme.tertiaryLabelColor;
        note.numberOfLines = 3;
        [_pbMoreContent addSubview:note];
    } else {
        NSArray *titles = @[@"加入我喜欢的音乐", @"加入歌单", @"播放队列"];
        NSArray *symbols = @[@"heart", @"plus.circle", @"list.bullet"];
        NSArray<NSString *> *actionNames = @[@"pbHeartTapped", @"pbAddTapped", @"pbQueueTapped"];
        for (NSInteger i = 0; i < (NSInteger)titles.count; i++) {
            UIButton *row = [UIButton buttonWithType:UIButtonTypeSystem];
            row.frame = CGRectMake(8, 6 + i * 52, W - 16, 44);
            row.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
            row.contentEdgeInsets = UIEdgeInsetsMake(0, 10, 0, 10);
            row.layer.cornerRadius = 10;
            row.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.20];
            [row setTitle:titles[i] forState:UIControlStateNormal];
            [row setImage:[UIImage systemImageNamed:symbols[i]] forState:UIControlStateNormal];
            row.titleLabel.font = CalenorWbUIFont(13, UIFontWeightMedium);
            row.tintColor = (i == 0) ? [UIColor systemRedColor] : CalenorTheme.labelColor;
            [row setTitleColor:CalenorTheme.labelColor forState:UIControlStateNormal];
            [row addTarget:self action:NSSelectorFromString(actionNames[i]) forControlEvents:UIControlEventTouchUpInside];
            [_pbMoreContent addSubview:row];
        }
        UILabel *note = [[UILabel alloc] initWithFrame:CGRectMake(10, 166, W - 20, 30)];
        note.text = @"窄屏底栏隐藏的收藏、歌单与队列入口集中在这里。";
        note.font = CalenorWbUIFont(10.5, UIFontWeightRegular);
        note.textColor = CalenorTheme.tertiaryLabelColor;
        note.numberOfLines = 2;
        [_pbMoreContent addSubview:note];
    }
    [self applyDangoFontsToView:_pbMoreContent];
}
- (void)pbEqPresetChanged:(UISegmentedControl *)control {
    [[CalenorConfig shared] setInteger:control.selectedSegmentIndex forKey:@"music_sound_preset"];
    [[CalenorConfig shared] saveNow];
    [[CalenorPlayerEngine shared] reloadAudioEffects];
}
- (void)pbSpatialChanged:(UISwitch *)control {
    [[CalenorConfig shared] setBool:control.on forKey:@"music_spatial_on"];
    [[CalenorConfig shared] saveNow];
    [[CalenorPlayerEngine shared] reloadAudioEffects];
}
- (void)pbEnvironmentChanged:(UISegmentedControl *)control {
    [[CalenorConfig shared] setInteger:control.selectedSegmentIndex forKey:@"music_spatial_env"];
    [[CalenorConfig shared] setBool:YES forKey:@"music_spatial_on"];
    [[CalenorConfig shared] saveNow];
    [[CalenorPlayerEngine shared] reloadAudioEffects];
    [self renderPbMoreContent];
}
- (void)pbStrengthChanged:(UISlider *)slider {
    UILabel *label = objc_getAssociatedObject(slider, "wb_strength_label");
    label.text = [NSString stringWithFormat:@"空间效果强度 · %d%%", (int)lround(slider.value * 100.0)];
    [[CalenorConfig shared] setFloat:slider.value forKey:@"music_spatial_strength"];
    [[CalenorPlayerEngine shared] reloadAudioEffects];
}
- (void)pbStrengthEnded:(UISlider *)slider { [[CalenorConfig shared] saveNow]; }
- (void)pbQualityTapped:(UIButton *)button {
    NSArray *keys = @[@"standard", @"exhigh", @"lossless", @"hires", @"jymaster"];
    NSArray *names = @[@"标准", @"极高", @"无损", @"Hi-Res", @"母带全景声"];
    NSInteger index = button.tag - 0x7740;
    if (index < 0 || index >= (NSInteger)keys.count) return;
    [[CalenorConfig shared] setObject:keys[index] forKey:@"music_quality"];
    [[CalenorConfig shared] saveNow];
    [[CalenorPlayerEngine shared] replayCurrentTrack];
    [CalenorToastView showToast:[NSString stringWithFormat:@"正在以「%@」重新请求当前曲", names[index]] isError:NO];
    [self renderPbMoreContent];
}

- (void)layoutDangoPlayerBarControls {
    CGFloat W = _playerBar.bounds.size.width;
    [[_playerBar viewWithTag:0x7700] setHidden:YES];
    _pbArtist.hidden = YES;
    _pbLyric.hidden = YES;
    BOOL compact = W < 720.0;
    BOOL medium = W >= 420.0 && W < 600.0;
    BOOL narrow = W < 420.0;
    CGFloat coverX = (narrow || medium) ? 14.0 : CalenorWbDangoBarCoverLeft;
    _pbCover.frame = CGRectMake(coverX, 20, CalenorWbDangoBarCover, CalenorWbDangoBarCover);
    _pbCover.layer.cornerRadius = CalenorWbDangoBarCoverRadius;
    CGFloat titleX = coverX + CalenorWbDangoBarCover + 8.0;

    UIButton *prev = (UIButton *)[_playerBar viewWithTag:0x7702];
    UIButton *play = (UIButton *)[_playerBar viewWithTag:0x7701];
    UIButton *next = (UIButton *)[_playerBar viewWithTag:0x7703];
    CGFloat playW = 44.0;
    play.backgroundColor = [[CalenorTheme shared] accentColor];
    play.layer.cornerRadius = playW * 0.5;
    play.tintColor = UIColor.whiteColor;

    _pbVolume.hidden = YES;
    _pbQueueBtn.hidden = YES;
    _pbMoreBtn.hidden = NO;
    _pbMoreBtn.frame = CGRectMake(W - 38, 16, 30, 30);
    _pbSlider.hidden = compact;
    _pbTime.hidden = compact;
    _pbTotalTime.hidden = compact;

    if (narrow) {
        // <420：封面 14 → 标题紧随 → 播放右侧 → more 最右；其余控制收进 more。
        CGFloat playX = W - 90.0;
        CGFloat titleW = MAX(24.0, playX - titleX - 8.0);
        _pbTitle.frame = CGRectMake(titleX, 20, titleW, 20);
        _pbTitle.font = CalenorWbUIFont(11.5, UIFontWeightSemibold);
        prev.hidden = YES; next.hidden = YES;
        play.frame = CGRectMake(playX, 20, playW, playW);
        _pbHeartBtn.hidden = YES; _pbAddBtn.hidden = YES;
    } else if (medium) {
        // 420–600：恢复 heart/add，但 Transport 仍靠右，避免 298pt 时的旧中心坐标重叠。
        CGFloat moreX = W - 38.0;
        CGFloat nextX = moreX - 38.0;
        CGFloat playX = nextX - playW;
        CGFloat prevX = playX - 34.0;
        CGFloat addX = prevX - 34.0;
        CGFloat heartX = addX - 34.0;
        CGFloat titleW = MIN(120.0, MAX(48.0, heartX - titleX - 10.0));
        _pbTitle.frame = CGRectMake(titleX, 20, titleW, 20);
        _pbTitle.font = CalenorWbUIFont(12.0, UIFontWeightSemibold);
        prev.hidden = NO; next.hidden = NO;
        prev.frame = CGRectMake(prevX, 26, 28, 28);
        play.frame = CGRectMake(playX, 20, playW, playW);
        next.frame = CGRectMake(nextX, 26, 28, 28);
        _pbHeartBtn.hidden = NO; _pbAddBtn.hidden = NO;
        _pbHeartBtn.frame = CGRectMake(heartX, 22, 26, 26);
        _pbHeartBtn.tintColor = [UIColor systemRedColor];
        _pbAddBtn.frame = CGRectMake(addX, 22, 26, 26);
        _pbAddBtn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.38];
        _pbAddBtn.layer.cornerRadius = CalenorWbDangoBarCoverRadius;
        _pbAddBtn.tintColor = CalenorTheme.labelColor;
    } else {
        // ≥600：维持原有宽屏布局。
        CGFloat cx = compact ? W * 0.53 : W * 0.54;
        CGFloat prevX = cx - (compact ? 54.0 : 62.0);
        CGFloat titleW = compact ? 64.0 : MIN(220.0, MAX(90.0, W * 0.16));
        _pbTitle.frame = CGRectMake(titleX, 20, titleW, 20);
        _pbTitle.font = CalenorWbUIFont(13.0, UIFontWeightSemibold);
        prev.hidden = NO; next.hidden = NO;
        prev.frame = CGRectMake(prevX, compact ? 28.0 : 26.0, compact ? 28.0 : 32.0, compact ? 28.0 : 32.0);
        play.frame = CGRectMake(cx - playW * 0.5, 20.0, playW, playW);
        next.frame = CGRectMake(cx + (compact ? 24.0 : 30.0), compact ? 28.0 : 26.0, compact ? 28.0 : 32.0, compact ? 28.0 : 32.0);
        BOOL showHeartAdd = titleX + titleW + 76.0 <= prevX - 8.0;
        _pbHeartBtn.hidden = !showHeartAdd;
        _pbAddBtn.hidden = !showHeartAdd;
        _pbHeartBtn.frame = CGRectMake(titleX + titleW + 8, 19, 26, 26);
        _pbHeartBtn.tintColor = [UIColor systemRedColor];
        _pbAddBtn.frame = CGRectMake(titleX + titleW + 38, 19, 26, 26);
        _pbAddBtn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.38];
        _pbAddBtn.layer.cornerRadius = CalenorWbDangoBarCoverRadius;
        _pbAddBtn.tintColor = CalenorTheme.labelColor;
        _pbVolume.hidden = compact;
        _pbVolume.frame = compact ? CGRectZero : CGRectMake(W - 230, 28, 70, 20);
        _pbQueueBtn.hidden = W < 480.0;
        _pbQueueBtn.frame = CGRectMake(compact ? W - 132 : W - 140, 16, 30, 30);
        _pbMoreBtn.frame = CGRectMake(compact ? W - 96 : W - 100, 16, 30, 30);
        _pbSlider.frame = CGRectMake(72, 65, W - 144, 16);
        _pbTime.frame = CGRectMake(titleX, 49, 52, 14);
        _pbTime.textAlignment = NSTextAlignmentLeft;
        _pbTotalTime.frame = CGRectMake(W - 124, 49, 52, 14);
        _pbTotalTime.textAlignment = NSTextAlignmentRight;
    }

    _pbTime.font = CalenorWbMonoUIFont(9.5, UIFontWeightRegular);
    _pbTotalTime.font = CalenorWbMonoUIFont(9.5, UIFontWeightRegular);
    _pbSlider.minimumTrackTintColor = [[CalenorTheme shared] accentColor];
    _pbSlider.maximumTrackTintColor = [UIColor colorWithWhite:0 alpha:0.12];
    [[CalenorTheme shared] applyGlassToPanel:_playerBar material:CalenorThemeMaterialBar];
    [self applyDangoFontsToView:_playerBar];
    [self layoutMorePanel];
}

// v1.6.1：播放条响应式布局——宽屏：封面+信息+歌词+进度+三按钮+时间；
// 窄屏（iPhone 竖屏，<480pt）：隐藏歌词与进度条，只留封面/双行信息/三按钮/时间，保证不重叠。
- (void)layoutPlayerBarControls {
    if (!_playerBar || _playerBar.bounds.size.width < 2.0) return;
    if (_usesDangoLayout) { [self layoutDangoPlayerBarControls]; return; }
    [[_playerBar viewWithTag:0x7700] setHidden:NO];
    _pbHeartBtn.hidden = YES; _pbAddBtn.hidden = YES; _pbVolume.hidden = YES; _pbQueueBtn.hidden = YES; _pbMoreBtn.hidden = YES;
    _pbTotalTime.hidden = YES;
    CGFloat W = _playerBar.bounds.size.width;
    BOOL narrow = (W < 480.0);
    _pbCover.frame = CGRectMake(14, 12, 40, 40);
    CGFloat infoX = 64.0;
    CGFloat infoW = narrow ? MAX(60.0, W - 200.0) : MAX(80.0, W * 0.30 - 64.0);
    _pbTitle.frame = CGRectMake(infoX, 6, infoW, 18);
    _pbArtist.frame = CGRectMake(infoX, 24, infoW, 14);
    _pbTime.frame = CGRectMake(infoX, 38, infoW, 14);
    _pbLyric.hidden = narrow;
    _pbSlider.hidden = narrow;
    UIButton *prev = (UIButton *)[_playerBar viewWithTag:0x7702];
    UIButton *play = (UIButton *)[_playerBar viewWithTag:0x7701];
    UIButton *next = (UIButton *)[_playerBar viewWithTag:0x7703];
    play.backgroundColor = UIColor.clearColor;
    prev.hidden = NO; next.hidden = NO;
    if (narrow) {
        CGFloat cx = W - 128.0;
        prev.frame = CGRectMake(cx, 16, 32, 32);
        play.frame = CGRectMake(cx + 38, 14, 36, 36);
        next.frame = CGRectMake(cx + 80, 16, 32, 32);
    } else {
        _pbLyric.frame = CGRectMake(W * 0.40, 14, W * 0.30, 16);
        _pbSlider.frame = CGRectMake(W * 0.40, 34, W * 0.30, 20);
        CGFloat cx = W * 0.72;
        prev.frame = CGRectMake(cx, 16, 32, 32);
        play.frame = CGRectMake(cx + 38, 14, 36, 36);
        next.frame = CGRectMake(cx + 80, 16, 32, 32);
    }
    CalenorThemeApplyLiquidFinish(_playerBar, 0.0); // v1.7.0：bounds 变化后收尾层跟随
    (void)prev; (void)play; (void)next;
}

- (UIButton *)pbButton:(NSString *)symbol action:(SEL)action {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    [b setImage:[UIImage systemImageNamed:symbol] forState:UIControlStateNormal];
    b.tintColor = CalenorTheme.labelColor;
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [b addTarget:self action:@selector(wbButtonClick:) forControlEvents:UIControlEventTouchUpInside];
    [_playerBar addSubview:b];
    return b;
}

- (void)pbPrev { [[CalenorPlayerEngine shared] previous]; }
- (void)pbNext { [[CalenorPlayerEngine shared] next]; }
- (void)pbPlayPause { [[CalenorPlayerEngine shared] togglePlayPause]; }

- (void)pbSeekBegan { self.pbSeeking = YES; }
- (void)pbSeekChanged:(UISlider *)sl {
    CalenorPlaybackStore *s = [CalenorPlaybackStore shared];
    if (_usesDangoLayout) {
        _pbTime.text = CalenorWbFmtTime(sl.value);
        _pbTotalTime.text = CalenorWbFmtTime(s.duration);
    } else {
        _pbTime.text = [NSString stringWithFormat:@"%@ / %@", CalenorWbFmtTime(sl.value), CalenorWbFmtTime(s.duration)];
    }
}
- (void)pbSeekEnded:(UISlider *)sl {
    self.pbSeeking = NO;
    [[CalenorPlayerEngine shared] seekTo:sl.value];
}

#pragma mark - 状态源订阅（唯一刷新入口）

- (void)onPlaybackChanged:(NSNotification *)n {
    CalenorPlaybackStore *s = [CalenorPlaybackStore shared];
    // 播放条
    NSString *t1 = s.title.length ? s.title : @"未在播放";
    if (![_pbTitle.text isEqualToString:t1]) _pbTitle.text = t1;              // v1.9.12d：4Hz 广播同值跳过
    if (![_pbArtist.text isEqualToString:(s.artist ?: @"")]) _pbArtist.text = s.artist ?: @"";
    if (![_pbLyric.text isEqualToString:(s.currentLyric ?: @"")]) _pbLyric.text = s.currentLyric ?: @"";
    // 空 URL 也走加载器：取消上一首未完成请求并复位占位，避免切歌后残留旧封面。
    CalenorWbLoadImage(_pbCover, s.coverURL.length ? s.coverURL : nil);
    NSString *sym = (s.state == CalenorPlaybackStatePlaying) ? @"pause.fill" : @"play.fill";
    if (![(_pbPlayBtn.currentImage.accessibilityIdentifier ?: @"") isEqualToString:sym]) { // 同态不重建系统图标
        UIImage *ic = [UIImage systemImageNamed:sym];
        ic.accessibilityIdentifier = sym;
        [_pbPlayBtn setImage:ic forState:UIControlStateNormal];
    }
    if (!self.pbSeeking) {
        // [r12-perf] 秒级去重 + 阈值赋值：4Hz 推送下进度只走 0.25s，旧实现每帧都重排滑块与重拼文本
        CGFloat mx = MAX(1.0, (float)s.duration);
        if (fabs(_pbSlider.maximumValue - mx) > 0.5) _pbSlider.maximumValue = mx;
        if (fabs(_pbSlider.value - (float)s.currentTime) > 0.25) _pbSlider.value = (float)s.currentTime;
        NSInteger cs = (NSInteger)s.currentTime;
        NSInteger ts = (NSInteger)s.duration;
        if (cs != _pbLastSec || ts != _pbLastTotSec || _pbTime.text.length == 0) {
            _pbLastSec = cs;
            _pbLastTotSec = ts;
            if (_usesDangoLayout) {
                _pbTime.text = CalenorWbFmtTime(s.currentTime);
                _pbTotalTime.text = CalenorWbFmtTime(s.duration);
            } else {
                _pbTime.text = [NSString stringWithFormat:@"%@ / %@", CalenorWbFmtTime(s.currentTime), CalenorWbFmtTime(s.duration)];
            }
        }
    }
    if (!_pbVolume.tracking && fabs(_pbVolume.value - [CalenorPlayerEngine shared].musicVolume) > 0.005) {
        _pbVolume.value = [CalenorPlayerEngine shared].musicVolume;
    }
    if (s.state == CalenorPlaybackStateFailed) {
        _pbTitle.text = s.lastError.length ? s.lastError : @"播放失败";
    }
    if (s.state == CalenorPlaybackStatePlaying) [self recordRecent:s];
    // v1.7.0：HUD 设置页顶部当前播放 chip 同步刷新
    UILabel *chipT = (UILabel *)[_content viewWithTag:0x8803];
    if ([chipT isKindOfClass:[UILabel class]]) {
        NSString *nextChip = s.title.length ? [NSString stringWithFormat:@"%@ - %@", s.title, s.artist ?: @""] : @"未在播放";
        if (![chipT.text isEqualToString:nextChip]) chipT.text = nextChip;
    }
    UIImageView *chipC = (UIImageView *)[_content viewWithTag:0x8804];
    if ([chipC isKindOfClass:[UIImageView class]]) {
        CalenorWbLoadImage(chipC, s.coverURL.length ? s.coverURL : nil);
    }
    // v1.9.2.2：列表高亮当前曲——仅换歌时整表刷新。
    // 原 1Hz reloadData 会打断用户滚动并全量重排可见行；换歌瞬间一次刷新足够（新页面构建时各自刷新）。
    if (self.trackTable && (s.trackId != self.lastListedTrackId || s.state != self.lastListedPlaybackState)) {
        self.lastListedTrackId = s.trackId;
        self.lastListedPlaybackState = s.state;
        CalenorPanelPerfScopeEnter(CalenorPanelPerfTagReloadData);
        [self.trackTable reloadData];
        CalenorPanelPerfScopeExit(CalenorPanelPerfTagReloadData);
    }
}

@end
