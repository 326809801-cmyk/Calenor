// CalenorPanelBackdropBlur.m — R27 追加1：面板背后全局背景轻模糊（快照方案）。
// 逐条性能手段在代码里用 [P1]~[P10] 标注，对应 .h 与 R27 报告。

#import "CalenorPanelBackdropBlur.h"
#import "CalenorConfig.h"
#import <Accelerate/Accelerate.h>
#import <QuartzCore/QuartzCore.h>
#import <os/lock.h>
#import <stdatomic.h>
#import <dispatch/queue.h>

// —— 降采样系数 [P1] ——
// 2732×2048 → 约 546×410（1/5 尺度），像素数约 1/25。vImage 模糊开销 O(像素数)，
// 这是整条链路最大的一笔收益；模糊图本就没有高频细节，放大回原尺寸由 GPU 双线性采样，
// 观感与全分辨率模糊无差别，同时省掉「CPU 放大回 2732×2048」这一趟昂贵的合成。
// 交互期间（滚动/拖动）不会重捕获：本链路只在面板打开前截一次快照，关闭即 invalidate，
// 空闲时画面未变则命中 NSCache，不重新跑模糊。
static const CGFloat kDownsampleScale = 0.16; // 0.20→0.16：离屏像素量再降约 36%，vImage 只在更小位图上跑；放大回全屏由 GPU 双线性采样

// —— 模糊档位 [P2] ——
// 三次 box blur（kernel 宽度 w）叠加后的等效高斯 sigma ≈ sqrt((w*w-1)/4)。
//   轻：w=7  → sigma≈3.46px（1/5 尺度）≈ 全分辨率 17px ≈ 8.5pt —— 通透舒服的磨砂感
//   中：w=17 → sigma≈8.12px（1/5 尺度）≈ 全分辨率 41px ≈ 20pt —— 略厚，仍不重
static const uint32_t kBoxRadiusLight  = 3; // kernel = 2r+1 = 7
static const uint32_t kBoxRadiusMedium = 8; // kernel = 2r+1 = 17

// —— 磨砂奶白提亮 ——
// 纯模糊的游戏画面观感偏「糊」不像「磨砂玻璃」。这里把一个常量白偏置直接烤进模糊结果位图，
// 不额外挂一层全屏 CALayer（省一层全屏合成）。约 1ms，跑在后台。
static const uint8_t kFrostLift = 13; // 奶雾白偏置：16→13，轻磨砂不压暗背景；不额外挂全屏白层

// —— 超时降级阈值 [P10] ——
static const int64_t kBlurTimeoutNs = 50 * NSEC_PER_MSEC;

// —— generation token [P6] ——
// 面板每开一次自增；后台任务交付前比对，token 不匹配即整段丢弃，
// 保证「面板关闭后不允许后台还挂着模糊任务」。
static _Atomic(NSUInteger) gGeneration = 0;

#pragma mark - 预分配缓冲区 [P4]

// 三块 vImage 缓冲（src / tmp / dst）只按「1/4 尺寸」一次性分配，之后面板反复开关全部复用，
// 运行时零 malloc/free。
static void *gScratch[3] = { NULL, NULL, NULL };
static size_t gScratchCap[3] = { 0, 0, 0 };
static os_unfair_lock gScratchLock = OS_UNFAIR_LOCK_INIT;

static vImage_Buffer EnsureScratch(int idx, size_t width, size_t height) {
    size_t need = width * height * 4;
    os_unfair_lock_lock(&gScratchLock);
    if (gScratchCap[idx] < need) {
        void *resized = realloc(gScratch[idx], need);
        if (!resized) {
            os_unfair_lock_unlock(&gScratchLock);
            return (vImage_Buffer){ NULL, height, width, width * 4 };
        }
        gScratch[idx] = resized;
        gScratchCap[idx] = need;
    }
    vImage_Buffer b;
    b.data = gScratch[idx];
    b.width = width;
    b.height = height;
    b.rowBytes = width * 4;
    os_unfair_lock_unlock(&gScratchLock);
    return b;
}

// 静态 CGImage 格式描述（BGRA8888，预乘）。全进程只建一次，避免每次建格式对象。
static vImage_CGImageFormat *SharedBGRAFormat(void) {
    static vImage_CGImageFormat fmt;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        memset(&fmt, 0, sizeof(fmt));
        fmt.bitsPerComponent = 8;
        fmt.bitsPerPixel = 32;
        fmt.colorSpace = CGColorSpaceCreateDeviceRGB();
        fmt.bitmapInfo = (CGBitmapInfo)kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little;
        fmt.version = 0;
        fmt.decode = NULL;
        fmt.renderingIntent = kCGRenderingIntentDefault;
    });
    return &fmt;
}

// 源图校验和：最便宜的对齐字累加（FNV-1a 变体）。683×512×4 ≈ 1.4MB → 约 0.3ms，且在后台线程算。
// 作用：面板反复开关时若游戏画面没变则命中缓存不重算；画面变了则必须重算，避免贴出一张旧背景。
static uint32_t ChecksumOfBuffer(const void *data, size_t bytes) {
    const uint32_t *p = (const uint32_t *)data;
    size_t n = bytes / sizeof(uint32_t);
    uint32_t h = 2166136261u;
    for (size_t i = 0; i < n; i++) {
        h ^= p[i];
        h *= 16777619u;
    }
    return h;
}

// [审查修复] 模糊串行队列：scratch[0/1/2] 为进程级复用缓冲，原先提交到 global 并发队列，
// 面板快速二次开关时两个模糊块可能并发写同一缓冲（vImage 数据竞争）。改为专用高 QoS 串行队列，
// 既消除并发写，又保留 P4 运行时零 malloc/free 的复用设计。
static dispatch_queue_t CalenorBlurWorkQueue(void) {
    static dispatch_queue_t q = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
        q = dispatch_queue_create("com.calenor.panelbackdrop.blur", attr);
    });
    return q;
}

// 快照是否为空/纯色：GL/Metal drawable 不进 UIKit 层级时，层级快照只会落到清除底色上，
// 解码后是一张近纯色图。这种图没有可模糊的内容，必须整条丢弃：不进模糊、不入缓存、不上屏，
// 避免把一张平涂（提亮后偏灰/偏蓝）当成磨砂背景贴出去，也避免它被 NSCache 毒化后续每次开关。
// 大步长采样，开销可忽略；阈值保守：真实游戏画面（天空/方块/地形）通道极差与方差远高于此。
static BOOL BufferIsNearFlat(const vImage_Buffer *buf) {
    size_t w = buf->width, h = buf->height;
    if (w < 4 || h < 4 || !buf->data) return YES;
    size_t step = MAX(4, w / 32);
    uint64_t sum[3] = {0}, sumSq[3] = {0};
    size_t count = 0;
    uint8_t lo[3] = {255, 255, 255}, hi[3] = {0};
    for (size_t y = 0; y < h; y += step) {
        const uint8_t *row = (const uint8_t *)buf->data + y * buf->rowBytes;
        for (size_t x = 0; x < w; x += step) {
            const uint8_t *px = row + x * 4;
            for (int c = 0; c < 3; c++) {
                uint32_t v = px[c];
                sum[c] += v;
                sumSq[c] += (uint64_t)v * v;
                if (v < lo[c]) lo[c] = (uint8_t)v;
                if (v > hi[c]) hi[c] = (uint8_t)v;
            }
            count++;
        }
    }
    if (count == 0) return YES;
    for (int c = 0; c < 3; c++) {
        double mean = (double)sum[c] / (double)count;
        double variance = (double)sumSq[c] / (double)count - mean * mean;
        if ((hi[c] - lo[c]) >= 8 || variance >= 4.0) return NO;
    }
    return YES;
}

// 磨砂奶白提亮：每个通道加常量并饱和截断。约 1ms，后台线程。
static void ApplyFrostLift(vImage_Buffer *buf, uint8_t lift) {
    for (size_t y = 0; y < buf->height; y++) {
        uint8_t *row = (uint8_t *)buf->data + y * buf->rowBytes;
        for (size_t x = 0; x < buf->width; x++) {
            uint8_t *px = row + x * 4;
            px[0] = (uint8_t)MIN(255, (int)px[0] + (int)lift);
            px[1] = (uint8_t)MIN(255, (int)px[1] + (int)lift);
            px[2] = (uint8_t)MIN(255, (int)px[2] + (int)lift);
        }
    }
}

#pragma mark - 快照 + 降采样 [P1][P9]

// 唯一允许的主线程开销：对宿主窗口做一次 afterScreenUpdates:NO 的层级快照。
// 输出直接就是 1/5 尺寸 —— 降采样与截屏在同一次绘制里完成，没有第二次全屏缩放。
static CGImageRef CopyDownsampledSnapshot(UIWindow *host, size_t *outW, size_t *outH) CF_RETURNS_RETAINED {
    if (!host || host.bounds.size.width < 2 || host.bounds.size.height < 2) return NULL;
    CGRect b = host.bounds;
    size_t tw = (size_t)MAX(16.0, floor(b.size.width * kDownsampleScale));
    size_t th = (size_t)MAX(16.0, floor(b.size.height * kDownsampleScale));
    if (outW) *outW = tw;
    if (outH) *outH = th;

    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = 1.0;  // 目标像素 = 我们要的真实像素数，不再乘屏幕 scale
    fmt.opaque = YES; // 省掉 alpha 混合开销
    UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake((CGFloat)tw, (CGFloat)th)
                                                                      format:fmt];
    UIImage *img = [r imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        CGContextRef cg = ctx.CGContext;
        // 把整窗层级按 1/5 缩放绘进约 546×410 的位图。
        // afterScreenUpdates:NO —— 不强制重排/重绘，直接读当前已提交内容，是最便宜的一条路径。
        CGContextSaveGState(cg);
        CGContextScaleCTM(cg, kDownsampleScale, kDownsampleScale);
        [host drawViewHierarchyInRect:b afterScreenUpdates:NO];
        CGContextRestoreGState(cg);
    }];
    if (!img || !img.CGImage) return NULL;
    return CGImageRetain(img.CGImage);
}

#pragma mark - 缓存 [P5]

static NSCache<NSString *, NSArray *> *gCache(void) {
    static NSCache *c;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        c = [[NSCache alloc] init];
        c.name = @"CalenorPanelBackdropBlur.cache";
        c.countLimit = 4;
        c.totalCostLimit = 8 * 1024 * 1024;
        // [P5] 内存告警清缓存
        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidReceiveMemoryWarningNotification
                                                          object:nil
                                                           queue:nil
                                                      usingBlock:^(NSNotification * _Nonnull note) {
            (void)note;
            [gCache() removeAllObjects];
        }];
    });
    return c;
}

#pragma mark -

@implementation CalenorPanelBackdropBlur

#pragma mark - 配置

+ (BOOL)isEnabled {
    return [[CalenorConfig shared] boolForKey:@"panel_backdrop_blur_on" default:YES];
}

+ (NSInteger)tier {
    NSInteger t = [[CalenorConfig shared] integerForKey:@"panel_backdrop_blur_tier" default:1];
    if (t < 0 || t > 1) t = 1; // 两档，越界回「中」
    return t;
}

#pragma mark - generation token [P6]

+ (NSUInteger)currentGeneration {
    return atomic_load(&gGeneration);
}

+ (void)invalidate {
    // 只需自增 token：在途任务交付时发现不匹配就自行丢弃。
    // vImage 卷积没有取消点，不去做「真 cancel」—— token 机制已经保证关闭后不会有任何东西上屏。
    atomic_fetch_add(&gGeneration, 1);
}

+ (void)purgeCache {
    [gCache() removeAllObjects];
}

#pragma mark - 后台模糊 [P2][P3][P4][P10]

// 全程后台线程。src 已由调用方解码进 scratch[0]；返回新的 CGImage（调用者 release）。
+ (CGImageRef)newBlurredImageFromSrc:(vImage_Buffer *)src
                                w:(size_t)w
                                h:(size_t)h
                           radius:(uint32_t)radius CF_RETURNS_RETAINED {
    vImage_Error err = kvImageNoError;
    @try {
        vImage_Buffer tmp = EnsureScratch(1, w, h);
        vImage_Buffer dst = EnsureScratch(2, w, h);
        if (!src->data || !tmp.data || !dst.data) return NULL;

        // vImage 接收奇数核宽。边缘延拓保留 BGRA 源图颜色与 alpha。
        uint32_t kernelWidth = radius * 2 + 1;
        vImage_Flags flags = kvImageEdgeExtend | kvImageDoNotTile;

        // [P2] 三次 box blur 近似高斯：src → tmp → dst → tmp，最终结果落在 tmp。
        err = vImageBoxConvolve_ARGB8888(src, &tmp, NULL, 0, 0, kernelWidth, kernelWidth, NULL, flags);
        if (err != kvImageNoError) return NULL;
        err = vImageBoxConvolve_ARGB8888(&tmp, &dst, NULL, 0, 0, kernelWidth, kernelWidth, NULL, flags);
        if (err != kvImageNoError) return NULL;
        err = vImageBoxConvolve_ARGB8888(&dst, &tmp, NULL, 0, 0, kernelWidth, kernelWidth, NULL, flags);
        if (err != kvImageNoError) return NULL;

        ApplyFrostLift(&tmp, kFrostLift);

        // vImageCreateCGImageFromBuffer 会拷走数据，scratch 仍然归我们复用
        return vImageCreateCGImageFromBuffer(&tmp, SharedBGRAFormat(), NULL, NULL, kvImageNoFlags, &err);
    } @catch (NSException *e) {
        // [P10] 任何异常都不能把面板卡住，放弃模糊，回退到未模糊的降采样图
        return NULL;
    }
}

#pragma mark - 入口

+ (void)captureFromHostWindow:(UIWindow *)host
                   completion:(void (^)(UIImage *_Nullable, NSUInteger))completion {
    if (!completion) return;
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self captureFromHostWindow:host completion:completion];
        });
        return;
    }

    // [P6] 懒加载：开关关闭时整条链路零开销，连 generation 都不动、连快照都不截。
    if (![self isEnabled] || !host) {
        completion(nil, [self currentGeneration]);
        return;
    }

    NSUInteger gen = atomic_fetch_add(&gGeneration, 1) + 1;
    uint32_t radius = ([self tier] == 1) ? kBoxRadiusMedium : kBoxRadiusLight;

    // [P9] 快照必须在面板加进窗口「之前」截，调用方 CalenorMenuPanel.show 保证顺序。
    size_t w = 0, h = 0;
    CGImageRef src = CopyDownsampledSnapshot(host, &w, &h);
    if (!src || w == 0 || h == 0) {
        completion(nil, gen);
        return;
    }

    // [P5] 缓存 key：屏幕尺寸 + 模糊半径
    NSString *key = [NSString stringWithFormat:@"%zux%zu.r%u", w, h, radius];

    // 降级兜底图（未模糊的 1/4 降采样图）：仅当解码到真实画面、但 vImage 模糊失败时使用；
    // 空/纯色快照不兜底，超时路径也不再用它（见下方 settle/超时说明）。
    UIImage *fallback = [UIImage imageWithCGImage:src scale:1.0 orientation:UIImageOrientationUp];

    __block BOOL settled = NO;
    __block BOOL hasImage = NO;
    NSLock *lock = [[NSLock alloc] init];
    void (^settle)(UIImage *) = ^(UIImage *img) {
        [lock lock];
        BOOL already = settled;
        BOOL previousHasImage = hasImage;
        if (img) { hasImage = YES; settled = YES; }
        else if (!previousHasImage) { settled = YES; } // nil 兜底不挡随后到达的真结果
        [lock unlock];
        if (already && !img) return; // 已有图，迟到的 nil 不覆盖
        // [P6] generation 不匹配 = 面板已关闭/已重开，本次结果整段丢弃
        if ([CalenorPanelBackdropBlur currentGeneration] != gen) {
            completion(nil, gen);
            return;
        }
        completion(img, gen);
    };

    // [P3] 全程后台队列，主线程此后不再参与任何计算；[审查修复] 走专用串行队列，避免复用 scratch 缓冲并发写。
    dispatch_async(CalenorBlurWorkQueue(), ^{
        UIImage *out = nil;
        BOOL flat = NO;
        @try {
            // 源图解码进预分配缓冲（[P4] 复用，不新分配）
            vImage_Buffer srcB = EnsureScratch(0, w, h);
            if (srcB.data) {
                vImage_Error err = vImageBuffer_InitWithCGImage(&srcB, SharedBGRAFormat(), NULL, src, kvImageNoAllocate);
                if (err == kvImageNoError) {
                    // 空/纯色快照（GL/Metal drawable 没被层级快照取到）：不模糊、不入缓存、不上屏。
                    flat = BufferIsNearFlat(&srcB);
                    if (!flat) {
                        uint32_t sum = ChecksumOfBuffer(srcB.data, srcB.rowBytes * srcB.height);
                        NSArray *hit = [gCache() objectForKey:key];
                        if (hit.count == 2 && [hit[1] unsignedIntValue] == sum) {
                            out = hit[0]; // [P5] 面板反复开关 + 游戏画面未变 → 不重算
                        } else {
                            CGImageRef blurred = [self newBlurredImageFromSrc:&srcB w:w h:h radius:radius];
                            if (blurred) {
                                out = [UIImage imageWithCGImage:blurred scale:1.0 orientation:UIImageOrientationUp];
                                CGImageRelease(blurred);
                                if (out) [gCache() setObject:@[out, @(sum)] forKey:key cost:(NSUInteger)(w * h * 4)];
                            }
                        }
                    }
                }
            }
        } @catch (NSException *e) {
            out = nil;
        }
        CGImageRelease(src);
        // 仅在「确实取到真实画面但 vImage 失败」时才降级用未模糊降采样图；空/纯色快照不兜底上屏。
        if (!out && !flat) out = fallback;
        dispatch_async(dispatch_get_main_queue(), ^{ settle(out); });
    });

    // [P10] 超时保护：本入口全程异步，show 不等待本回调，面板打开不会被本功能卡住。
    // 超时不再预先塞未模糊的 1/4 拉伸图：那不是模糊效果，且 settled 置位后会把随后才算好的
    // 真模糊结果永久丢掉（即「降采样拉伸看不出模糊」的掩盖路径）。超时即不挂背景图；真结果
    // 稍后到达且 generation 仍有效时，后台块回调照常补上（settle 允许 nil 被后续图覆盖）。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, kBlurTimeoutNs), dispatch_get_main_queue(), ^{
        settle(nil);
    });
}

@end
