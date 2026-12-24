// CalenorSelectionOutline.m — R164 方块选中轮廓（真实 HitResult 驱动 + 自绘方块边线框）。
//
// 架构口径（覆盖 R20–R30 的 GLES program 克隆旁路）：
//   - 不再 hook glShaderSource/glLinkProgram/glUseProgram/glDraw*，不克隆 shader/program，
//     不另画一套 GLES 线框；也不依赖原版 selection_box 材质/原版 3D 形状（R164 起 ui3D.material
//     覆盖已强制撤销，轮廓完全由本模块的 8B 自绘覆盖层画出）。
//   - R86 主路线：只读 Level+0x4B8 → HitResult*（_pick 的真实输出，见下方静态链注释），
//     仅当 type=0（方块命中）时在该方块位置画边线框；空气/实体/读取失败不出框。
//     R84 的 ClientInstance+0xB30 是镜像类上的同名槽偏移误配，不是 _pick 的目标，已废弃。
//   - R164 修复：2D=可见棱（接近原版外观）/ 3D=全 12 边透视框，由 outline_mode_3d 切换（默认 2D）。
//   - 旁路（诊断保留）：WireframeQueue vtable 槽函数级 hook（R47 已证明与方块选中无关）。
//   - 红线：不写实体字段、不写游戏共享内存、不绕反作弊；任一步校验不过就跳过该槽，
//     最坏 = 不生效，绝不闪退。
//
// 静态地址来源：04_逆向证据/大体积原始dump/08_rtti_scan.json（probe08 RTTI 全量扫描，
// chained fixup 已解链；记录值为未加 slide 的静态 VA）。

#import "CalenorSelectionOutline.h"
#import "CalenorPerfLog.h"
#import "CalenorConfig.h"
#import "CalenorGameCamera.h"
#import "CalenorWLGeometry.h"
#import "CalenorLayerHost.h"
#import "CalenorResourceInjector.h"

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <simd/simd.h>
#import <math.h>
#import <stdio.h>
#import <mach/mach.h>
#import <mach/vm_map.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <pthread.h>
#import <stdint.h>
#import <string.h>
#import <unistd.h>

#pragma mark - 静态证据常量（sections.txt + 08_rtti_scan.json）

// __TEXT va=0x100000000 size=0xEA04000；__DATA_CONST va=0x10EA04000 size=0x930000
#define kTextVMAddr      0x100000000ULL
#define kTextVMSize     0xEA04000ULL
#define kDConstVMAddr   0x10EA04000ULL
#define kDConstVMSize   0x930000ULL

// WireframeQueue：typeinfo __name = "14WireframeQueue"（nameVA 0x10D185DCD）
#define kWqVtableVA     0x10EB8B3C0ULL
#define kWqTypeInfoVA   0x10EB8B3E8ULL
// 虚表槽（probe08 decode 后的 __TEXT 目标）：
//   +0x00 idx0 0x101B69914  Itanium 删除析构（deleting dtor）
//   +0x08 idx1 0x101B69968  完成析构（complete dtor）
//   +0x10 idx2 0x101B3C6BC  渲染/flush 候选（首个非 dtor 虚方法，路线B 主槽）
//   +0x18 idx3 0x101B3CCDC  候选虚方法
//   +0x20 idx4 0x101B3CD2C  候选虚方法
#define kWqRenderSlotIndex  2
#define kWqRenderSlotOff    0x10ULL
#define kWqRenderOrigVA     0x101B3C6BCULL

// 待判语义的三个非 dtor 槽（idx2/3/4）：槽偏移 0x10/0x18/0x20 + 取证静态函数 VA。
#define kWqSlotCount 3
static const uint64_t kWqSlotStaticVA[kWqSlotCount] = { 0x101B3C6BCULL, 0x101B3CCDCULL, 0x101B3CD2CULL };
// 机器码采集长度（字节，read-only 读 __TEXT 前段）。
#define kWqSlotCodeBytes 32

#pragma mark - 预设色 / 线宽映射

// 五预设色板：0 淡青带白（默认 E8FBF9）/ 1 青色 / 2 紫色 / 3 纯白 / 4 黑色。
static NSArray<NSString *> *CalenorOutlinePresetHexes(void) {
    return @[ @"3CE6E6", @"57E6D8", @"B79CFF", @"FFFFFF", @"1A1A1A" ];
}

#define kOutlineMinWidthPx 1
#define kOutlineMaxWidthPx 12

// 可达距离钳制（格；1 格 = 1 世界单位）。R86 起只作配置兼容/诊断保留，
// 目标方块一律来自游戏真实 HitResult，不再沿准星做空气 DDA。
#define kOutlineReachMin   1
#define kOutlineReachMax   16
// 真实 HitResult 合法性上界：正常选中距离 < 10 格，这里仅用于挡坏指针/旧数据。
#define kOutlineHitMaxDist 64.0f

static BOOL CalenorOutlineParseHex(NSString *hex, CGFloat *r, CGFloat *g, CGFloat *b) {
    NSString *s = [hex stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([s hasPrefix:@"#"]) s = [s substringFromIndex:1];
    if (s.length != 6) return NO;
    NSPredicate *pred = [NSPredicate predicateWithFormat:@"SELF MATCHES %@", @"^[0-9A-Fa-f]{6}$"];
    if (![pred evaluateWithObject:s]) return NO;
    unsigned int v = 0;
    [[NSScanner scannerWithString:s] scanHexInt:&v];
    *r = ((v >> 16) & 0xFF) / 255.0;
    *g = ((v >> 8) & 0xFF) / 255.0;
    *b = (v & 0xFF) / 255.0;
    return YES;
}

// 调试固定世界坐标解析 "x,y,z"（真机验证投影/配色/线宽链路；非游戏命中谓词）。
static BOOL OutlineParseWorldPos(NSString *s, simd_float3 *out) {
    if (![s isKindOfClass:[NSString class]]) return NO;
    NSArray<NSString *> *parts = [s componentsSeparatedByString:@","];
    if (parts.count != 3) return NO;
    float x = [parts[0] floatValue], y = [parts[1] floatValue], z = [parts[2] floatValue];
    if (!isfinite(x) || !isfinite(y) || !isfinite(z)) return NO;
    *out = (simd_float3){x, y, z};
    return YES;
}

// 粗细映射：1%–25% → 1–12px（标准选中描边框线宽口径）。
static int CalenorOutlineWidthPxFromPercent(CGFloat pct) {
    if (pct < 0.01) pct = 0.01;
    if (pct > 0.25) pct = 0.25;
    int px = kOutlineMinWidthPx +
             (int)round((pct - 0.01) / 0.24 * (kOutlineMaxWidthPx - kOutlineMinWidthPx));
    if (px < kOutlineMinWidthPx) px = kOutlineMinWidthPx;
    if (px > kOutlineMaxWidthPx) px = kOutlineMaxWidthPx;
    return px;
}

#pragma mark - 状态（配置/快照走锁；thunk 热路径只读自有 BSS）

static NSRecursiveLock *sLock = nil;
static BOOL sInstalled = NO;

// 配置缓存（UI 线程刷新；热路径读纯 C 缓存）
static BOOL sCfgEnabled = NO;
static BOOL sCfg3D = NO; // R164：由 outline_mode_3d 决定（默认 2D=可见棱）；YES=3D 全 12 边透视框（R125 曾硬编码 YES，已修）
static NSInteger sCfgColorIndex = 0;
static NSString *sCfgHex = @"E8FBF9";
static CGFloat sCfgBorder = 0.08;

// 热路径纯 C 缓存（无锁；标量/浮点竞争可接受，不做分配）
static volatile float sColorR = 0.91f;
static volatile float sColorG = 0.98f;
static volatile float sColorB = 0.98f;
static volatile float sColorA = 1.0f;
static volatile int   sWidthPx = 1;

// 8B 自绘覆盖层状态（主线程读写；快照经 sLock 回读）
static void OutlineOverlayStart(void);
static void OutlineOverlayStop(void);
static BOOL sOverlayActive = NO;
static volatile int sOverlayRunState = 0; // 1=主线程正在跑 CADisplayLink 0=已停
static volatile int sOverlayAttachOk = 0; // 1=canvas 已挂到共享承载窗

// R164：轮廓覆盖层实例（Uninstall 时经 stop 断开 CADisplayLink→target 循环引用后释放）。
@interface OutlineOverlayController : NSObject
@property (nonatomic, assign, readonly) BOOL running; // R164：CADisplayLink 是否在跑
@end
static OutlineOverlayController *sOverlay = nil;
// R164：已撤销的 R125 资源包材质覆盖记录数（诊断用，0=没动过）与最近一次执行状态文本。
static volatile long long sLegacyOverrideRestoredCount = 0;
static NSString *sLegacyOverrideStatus = @"none";
static NSString *sCameraStatusText = @"unknown";
// 目标方块诊断：热路径只写纯 C 坐标/状态码；字符串在 Snapshot 按需拼装，避免每帧堆分配。
static volatile int sTargetBlockKind = 0; // 0=none 1=block 2=hit_read_failed 3=hit_ptr_invalid
static volatile int sTargetBlockX = 0, sTargetBlockY = 0, sTargetBlockZ = 0;
static NSString *sTargetBlockText = @"none";
// R86 真实选中诊断（只读）：Level+0x4B8 → HitResult 指针/类型/面/距离/原因码/原始字节。
// 原因码：0=未判定 1=ok 2=world_null 3=ptr_read_fail 4=ptr_bad 5=body_read_fail
//         6=not_block 7=bad_face 8=bad_pos 9=too_far 10=bad_hitvec 11=hitvec_outside
static volatile int sHitWhy = 0;
static volatile uint64_t sHitPtr = 0;
static volatile int sHitReadOK = 0;
static volatile int sHitType = -1;
static volatile int sHitFace = -1;
static volatile float sHitDist = -1.0f;
static uint8_t sHitRaw[0x38];
static volatile int sHitRawValid = 0;
// R164 选中方块形状（只读 HitResult +0x08 的 WeakPtr<Block>&，与 +0x18 同 stride）：
// 0=形状未知（回退 1×1×1）1=完整方块 2=床 3=箱子 4=台阶 5=半砖 6=地毯 7=栅栏 8=栅栏门 9=活板门 10=门 11=墙 12=细体
static volatile int sHitShapeKind = 0;    // 0=未知（1×1×1 回退）1=完整方块 2=床 3=箱子 4=台阶 5=半砖 6=地毯 7=栅栏 8=栅栏门 9=活板门 10=门 11=墙
static volatile int sHitShapeSource = 0;  // 1=方块名 2=方块 ID 0=未知
static volatile int sHitBlockID = -1;     // 方块运行时数值 ID 低字节（诊断）
static volatile int sHitShapeFace = -1;   // 形状定向用面：优先 +0x1D 状态面，回退 +0x1C 命中面
static volatile int sHitFace2 = -1;       // HitResult+0x1D 状态面（0..5 才采信）
// R164：上一帧主视图真 9 条可见棱（投影成功的棱；供 3D 透视框区分虚实线）
static int sLastFrontEdgeCount = 0;
static volatile int sLastFrontEdgeValid = 0;
static BOOL      sLastFrontEdgeDrawn[12];
// 调试固定世界坐标 "x,y,z"（真机验证投影/配色/线宽链路；非游戏命中）。
static BOOL sDebugPosValid = NO;
static simd_float3 sDebugCenter = {0, 0, 0};
static NSString *sCfgDebugPos = @"";

// 可达格数（配置兼容/诊断快照；不再驱动 DDA）。
static int sReachBlocks = 5;

// 全链路自诊断浮层（outline_diag_overlay，默认关）：纯 C 帧态，热路径零分配，Snapshot 回读。
static BOOL sDiagOverlay = NO;
static volatile int   diagLinkAlive = 0;     // renderFrame 是否被调度到
static volatile int   diagAttachOk  = 0;     // 覆盖层是否已挂到承载窗
static volatile int   diagCamValid  = 0;     // 相机位姿/投影是否通过有效性校验
static volatile float diagEye[3]   = {0,0,0};
static volatile float diagFwd[3]   = {0,0,0};
static volatile float diagProjSX  = 0.0f;    // 投影矩阵 x 缩放因子（FOV 合理性代理）
static volatile float diagProjSY  = 0.0f;
static volatile float diagCornerMinX = 0, diagCornerMinY = 0;
static volatile float diagCornerMaxX = 0, diagCornerMaxY = 0;
static volatile long long diagFrameCount = 0;
static volatile int     diagDrawCalls = 0;
// R164：方块形状适配诊断（纯 C 帧态）：shape=形状类别（OutlineShapeKindName）/ hit2=HitResult+0x1D 状态面 /
// corner_out=投影失败的角点数 / draw3D=本帧是否 3D 绘制
static volatile int     diagShapeKind = 0;
static volatile int     diagHitFace2 = -1;
static volatile int     diagCornerOut = 0;
static volatile int     diagDraw3D = 0;

// 槽位补丁状态（thunk 命中/守卫计数由 asm 写入 gCalenorOutlineHits / GuardTrips，见下）
static volatile int       sHookReady = 0;
static volatile long long sInstallTries = 0;
static volatile long long sInstallFail = 0;
static BOOL sMainImageFound = NO;
static int64_t sSlide = 0;

static void **sWqSlotPtr = NULL;
static void  *sWqSlotOrig = NULL;
static uintptr_t sWqOrig = 0;
static uintptr_t sWqRuntimeVtable = 0;

// 诊断快照
static NSString *sFailReason = @"未初始化";
static NSString *sActiveRoute = @"unadapted";
static NSString *sDescriptor = @"none";
static NSString *sLastError = @"none";
static NSString *sBackend = @"unknown";
static NSUInteger sEmergencyRestoreCount = 0;
// 本路线不安装任何纹理上传钩子；固定 0 供自检/verify 负向核对。
static const int sTextureHooksInstalled = 0;

#pragma mark - thunk 共享全局（asm 引用，必须非静态）

uintptr_t          gCalenorOutlineOrig = 0;
uintptr_t          gCalenorOutlineRuntimeVtable = 0;
volatile long long gCalenorOutlineHits = 0;
volatile long long gCalenorOutlineGuardTrips = 0;

// 单次抓帧快照（插件 BSS；asm 按固定偏移写入，见下方结构体布局注释）：
//   0x00–0x38 x[8]  GPR x0–x7
//   0x40–0x78 v[8]  FPU d0–d7 低 64 位（高位未采，离线需再判）
//   0x80      captured 0/1
//   0x88      seq 抓拍序号
typedef struct {
    uint64_t x[8];
    uint64_t v[8];
    uint64_t captured;
    uint64_t seq;
} OutlineCapture;

volatile int    gOutlineCaptureArmed = 0;   // 抓帧闸：0=关（热路径单条 cbz 跳过）；1=下次入口抓拍一次
OutlineCapture  gOutlineCapture;            // 抓拍结果（只读快照来源，不回写游戏内存）

#pragma mark - 段归属 / 主程序定位

static BOOL OutlineInText(uint64_t va) {
    return va >= kTextVMAddr && va < kTextVMAddr + kTextVMSize;
}
static BOOL OutlineInDataConst(uint64_t va) {
    return va >= kDConstVMAddr && va < kDConstVMAddr + kDConstVMSize;
}

// read-only 读 __TEXT 机器码（vm_read_overwrite，不写目标页）；rtAddr 为运行期地址。
static BOOL OutlineSafeReadText(uint64_t rtAddr, int64_t slide, void *dst, size_t cap) {
    if (!dst || cap == 0) return NO;
    if (!OutlineInText(rtAddr - (uint64_t)slide)) return NO;
    vm_size_t sz = 0;
    kern_return_t kr = vm_read_overwrite(mach_task_self(), (vm_address_t)rtAddr,
                                         (vm_size_t)cap, (vm_address_t)dst, &sz);
    return kr == KERN_SUCCESS && sz == (vm_size_t)cap;
}


// R84：通用只读内存读取（HitResult 捕获用；失败返回 NO，不写目标）。
static BOOL OutlineSafeReadMem(uint64_t addr, void *dst, size_t cap) {
    if (!dst || cap == 0 || addr < 0x1000ULL) return NO;
    vm_size_t sz = 0;
    kern_return_t kr = vm_read_overwrite(mach_task_self(), (vm_address_t)addr,
                                         (vm_size_t)cap, (vm_address_t)dst, &sz);
    return kr == KERN_SUCCESS && sz == (vm_size_t)cap;
}

static NSString *OutlineHexDump(const void *buf, size_t n) {
    static const char h[] = "0123456789ABCDEF";
    NSMutableString *s = [NSMutableString stringWithCapacity:n * 2];
    const unsigned char *p = buf;
    for (size_t i = 0; i < n; i++) {
        [s appendFormat:@"%c%c", h[(p[i] >> 4) & 0xF], h[p[i] & 0xF]];
    }
    return s;
}

// 主程序镜像按名后缀 minecraftpe 定位（与 HookEngine 同口径；找不到返回 -1，不兜底）。
static int OutlineMainImageIndex(void) {
    uint32_t n = _dyld_image_count();
    for (uint32_t i = 0; i < n; i++) {
        const char *name = _dyld_get_image_name(i);
        if (!name) continue;
        size_t len = strlen(name);
        if (len >= 11 && strcmp(name + len - 11, "minecraftpe") == 0) return (int)i;
    }
    return -1;
}

#pragma mark - 后端探测（CAEAGLLayer / CAMetalLayer 运行时识别；只读诊断）

static NSString *OutlineDetectBackend(void) {
    // 后端探测只读遍历 UIWindow 图层；非主线程不碰 UIKit 场景树，留 unknown 待主线程再判。
    if (![NSThread isMainThread]) return @"unknown";
    Class eaglClass = NSClassFromString(@"CAEAGLLayer");
    Class metalClass = NSClassFromString(@"CAMetalLayer");
    __block BOOL sawEAGL = NO;
    __block BOOL sawMetal = NO;
    void (^scanLayer)(CALayer *) = ^(CALayer *layer) {
        if (!layer) return;
        if (eaglClass && [layer isKindOfClass:eaglClass]) sawEAGL = YES;
        if (metalClass && [layer isKindOfClass:metalClass]) sawMetal = YES;
    };
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *windowScene = (UIWindowScene *)scene;
        for (UIWindow *window in windowScene.windows) {
            scanLayer(window.layer);
            for (UIView *sub in window.subviews) {
                scanLayer(sub.layer);
                for (UIView *sub2 in sub.subviews) scanLayer(sub2.layer);
            }
        }
    }
    if (sawMetal) return @"metal";
    if (sawEAGL) return @"gles";
    return @"unknown";
}

#pragma mark - 槽位补丁（只写 __DATA_CONST 槽，COW；不改 __TEXT）

// thunk 声明（asm 定义于文件底部）。
extern void CalenorOutlineThunk(void);

__attribute__((unused)) static BOOL OutlineInstallVtableHook(int64_t slide) {
    if (!OutlineInDataConst(kWqVtableVA)) {
        sFailReason = @"vtable 静态地址不在 __DATA_CONST";
        return NO;
    }
    if (!OutlineInText(kWqRenderOrigVA)) {
        sFailReason = @"原函数静态地址不在 __TEXT";
        return NO;
    }

    uint64_t vtableRT = kWqVtableVA + (uint64_t)slide;
    void **slotPtr = (void **)(uintptr_t)(vtableRT + kWqRenderSlotOff);

    // 读槽现值（只读）。
    void *cur = *slotPtr;
    if (!cur) { sFailReason = @"槽现值为空"; return NO; }
    uint64_t curStatic = (uint64_t)(uintptr_t)cur - (uint64_t)slide;
    if (!OutlineInText(curStatic)) { sFailReason = @"槽现值不在 __TEXT"; return NO; }

    // 版本自检：槽内必须是取证原函数（防版本漂移 / 串表 / 误装）。
    if ((uint64_t)(uintptr_t)cur != kWqRenderOrigVA + (uint64_t)slide) {
        sFailReason = [NSString stringWithFormat:
                       @"版本自检不符：槽内=0x%llX 期望=0x%llX",
                       (uint64_t)(uintptr_t)cur, kWqRenderOrigVA + (uint64_t)slide];
        return NO;
    }

    // 形状抽查：vtable[0]/[1] 解码到 __TEXT（排除栈临时表 / 非类表误装）。
    uint64_t s0 = *(uint64_t *)(uintptr_t)vtableRT;
    uint64_t s8 = *(uint64_t *)(uintptr_t)(vtableRT + 8);
    if (!OutlineInText(s0 - (uint64_t)slide) || !OutlineInText(s8 - (uint64_t)slide)) {
        sFailReason = @"vtable 形状抽查失败（slot0/slot1 非 __TEXT 函数指针）";
        return NO;
    }

    // vm_protect 放开所在页写权限（VM_PROT_COW，写时复制，不影响共享映射）。
    mach_vm_size_t pageSize = (mach_vm_size_t)getpagesize();
    mach_vm_address_t pageAddr = (mach_vm_address_t)(vtableRT & ~(uint64_t)(pageSize - 1));
    kern_return_t kr = vm_protect(mach_task_self(), pageAddr, pageSize, FALSE,
                                  VM_PROT_READ | VM_PROT_WRITE);
    if (kr != KERN_SUCCESS) {
        sFailReason = @"vm_protect 放开写权限失败";
        return NO;
    }

    void *thunk = (void *)&CalenorOutlineThunk;
    sWqOrig = (uintptr_t)cur;
    gCalenorOutlineOrig = sWqOrig;
    gCalenorOutlineRuntimeVtable = vtableRT;

    *slotPtr = thunk;

    // 读回校验：不一致立即写回原值回滚。
    void *rb = *slotPtr;
    if (rb != thunk) {
        *slotPtr = cur;
        sWqOrig = 0;
        gCalenorOutlineOrig = 0;
        gCalenorOutlineRuntimeVtable = 0;
        sFailReason = @"读回校验不一致，已回滚";
        return NO;
    }

    sWqSlotPtr = slotPtr;
    sWqSlotOrig = cur;
    sWqRuntimeVtable = vtableRT;
    sHookReady = 1;
    return YES;
}

static void OutlineEmergencyRestoreLocked(void) {
    OutlineOverlayStop();
    if (sWqSlotPtr && sWqSlotOrig) {
        *sWqSlotPtr = sWqSlotOrig;
    }
    sWqSlotPtr = NULL;
    sWqSlotOrig = NULL;
    sWqOrig = 0;
    sWqRuntimeVtable = 0;
    gCalenorOutlineOrig = 0;
    gCalenorOutlineRuntimeVtable = 0;
    gOutlineCaptureArmed = 0;
    memset(&gOutlineCapture, 0, sizeof(gOutlineCapture));
    sHookReady = 0;
    ++sEmergencyRestoreCount;
}

static void OutlineInstallLocked(void) {
    sBackend = OutlineDetectBackend();

    int idx = OutlineMainImageIndex();
    sMainImageFound = idx >= 0;
    if (!sMainImageFound) {
        sActiveRoute = @"main_image_missing";
        sFailReason = @"主程序 minecraftpe 镜像未定位（无法解析 slide / vtable）";
        return;
    }
    sSlide = _dyld_get_image_vmaddr_slide((uint32_t)idx);

    if (!sCfgEnabled) {
        sActiveRoute = @"unadapted";
        sFailReason = @"已关闭";
        return;
    }

    sInstallTries++;
    // R86：自绘轮廓改读游戏真实选中 HitResult（Level+0x4B8 → 主 HitResult），
    // 仅在实际选中方块时按该方块画 AABB 12 边；不再用准星空气 DDA 终点格冒充选中。
    // 停用 R32 的 WireframeQueue vtable hook（R47 已证明它是结构方块线框，与方块选中无关）。
    sHookReady = 0;
    // R164：原版 selection_box 材质在本游戏版本里不再出框，且用户明确「不依赖原版 3D 形状/vanilla 材质」，
    // 路由改报真实主路线 outline_overlay_3d（值串兼容旧键 outline_active_route/outline_route/outline_mode）；
    // R164 之前这里写 vanilla_depth_fallback 且 Refresh 里 OutlineOverlayStart 被 (void) 后紧跟 Stop，
    // 覆盖层从未真正启动 = 「选中方块没有框」的两个直接回归点。
    sActiveRoute = @"outline_overlay_3d";
    sFailReason = @"就绪：HitResult(Level+0x4B8) 只读 + 自绘边线框（不依赖原版材质/原版形状）";
    sDescriptor = @"self_drawn_edge_box";
    // 注意：Install 可能在 constructor 加载线程（非主线程）执行，此处不触碰 UIKit/渲染；
    // 覆盖层启停一律走 OutlineOverlayStart/Stop，由其收敛到主线程（见下方）。
}

#pragma mark - 配置 / 快照 / 紧急恢复

// R164：撤销 R125 遗留的「原版 selection_box 材质覆盖」。旧版本往资源包里写 ui3D.material + 自写
// calenor_selection.fragment；用户要求轮廓不再依赖原版形状/vanilla 材质，这里只做「还原/删除」，
// 绝不启用任何覆盖（写文件动作只发生在主线程队列，且只针对确实存在的覆盖痕迹）。
// 路径口径与 CalenorResourceInjector 一致：资源包根 = $HOME/Library/games/com.netease/resource_packs，
// 注入器备份 = Documents/CalenorResInjectorBackups/OutlineOverride/ui3D.material.orig（与 CalenorResourceInjector 同口径）。
static NSString * const kOutlineLegacyMatRel  = @"materials/ui3D.material";
static NSString * const kOutlineLegacyFragRel = @"shaders/glsl/calenor_selection.fragment";
static NSString * const kOutlineLegacyFragRef = @"shaders/calenor_selection.fragment";
static NSString * const kOutlineLegacyOrigFragment = @"shaders/current_color.fragment";
static void OutlineRevertLegacyVanillaOverride(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            if ([sLegacyOverrideStatus isEqualToString:@"running"]) return;
            sLegacyOverrideStatus = @"running";
            NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
            BOOL applied = [ud boolForKey:@"calenor_outline_override_applied"];
            BOOL reverted = NO;
            NSFileManager *fm = [NSFileManager defaultManager];
            NSString *root = [NSHomeDirectory() stringByAppendingPathComponent:@"/Library/games/com.netease/resource_packs"];
            NSArray<NSString *> *packs = [fm contentsOfDirectoryAtPath:root error:nil] ?: @[];
            if (![packs isKindOfClass:[NSArray class]]) packs = @[];
            // 注入器备份目录 = Documents/CalenorResInjectorBackups（与 CalenorResourceInjector 同口径；环境变量 HOME 串出，不调目录枚举 API）
            NSString *backup = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/CalenorResInjectorBackups/OutlineOverride/ui3D.material.orig"];
            for (NSString *name in packs) {
                NSString *pack = [root stringByAppendingPathComponent:name];
                NSString *mat = [pack stringByAppendingPathComponent:kOutlineLegacyMatRel];
                NSString *frag = [pack stringByAppendingPathComponent:kOutlineLegacyFragRel];
                BOOL fragExists = [fm fileExistsAtPath:frag];
                BOOL matExists = [fm fileExistsAtPath:mat];
                if (!fragExists && !matExists && !applied) continue;
                // 只处理「确实被 R125 动过」的包：自写片元存在 / 材质引用了自写片元 / 全局标记还在且本包有材质
                if (!matTouched && !fragExists && !applied) continue;
                NSString *matData = matExists ? [NSString stringWithContentsOfFile:mat encoding:NSUTF8StringEncoding error:nil] : nil;
                BOOL matTouched = [matData containsString:kOutlineLegacyFragRef];
                // 1) 自写片元：直接删（本模块不再安装它）
                if (fragExists) { if ([fm removeItemAtPath:frag error:nil]) reverted = YES; }
                // 2) 有注入器备份：还原原版 ui3D.material（并消费备份）
                if (matTouched || fragExists || applied) {
                    if ([fm fileExistsAtPath:backup]) {
                        // 2a) 有注入器备份：还原原版 ui3D.material（并消费备份）
                        [fm removeItemAtPath:mat error:nil];
                        if ([fm copyItemAtPath:backup toPath:mat error:nil]) { reverted = YES; }
                        [fm removeItemAtPath:backup error:nil];
                    } else if (matTouched) {
                        // 2b) 无备份但材质被我们改过：把自写片元引用改回原版 current_color.fragment
                        NSString *fixed = [matData stringByReplacingOccurrencesOfString:kOutlineLegacyFragRef
                                                                             withString:kOutlineLegacyOrigFragment];
                        if (![fixed isEqualToString:matData] &&
                            [fixed writeToFile:mat atomically:YES encoding:NSUTF8StringEncoding error:nil]) {
                            reverted = YES;
                        }
                    } else if (matExists) {
                        // 2c) 包里只有我们加的痕迹（有 frag 或仅标记）：无备份可还原 → 删掉被改的材质，
                        //     让游戏回落到安装包内置范本（下次启动重解包 / 缺文件回退 vanilla）。
                        if ([fm removeItemAtPath:mat error:nil]) reverted = YES;
                    }
                }
            }
            if (applied) [ud setBool:NO forKey:@"calenor_outline_override_applied"];
            [ud synchronize];
            if (applied || reverted) {
                sLegacyOverrideRestoredCount++;
                sLegacyOverrideStatus = @"reverted";
            } else {
                sLegacyOverrideStatus = @"clean";
            }
        } @catch (NSException *e) {
            sLegacyOverrideStatus = @"error";
        }
    });
}

static void OutlineRefreshConfigLocked(void) {
    CalenorConfig *cfg = [CalenorConfig shared];
    sCfgEnabled = [cfg boolForKey:@"outline_enabled" default:YES]; // R164：修复默认启用（UI 开关一直显示 YES，核心却默认 NO → 首次安装永远不出框）
    // R164：恢复 2D/3D 由配置决定（默认 2D=可见棱；R125 曾硬编码 YES，导致 2D/3D 开关失效）。
    // 旧 UI 的 3D 开关写 outline_mode_3d；新 UI（报告里的 ConsoleUI diff）写 outline_display_3d：
    //   新键存在 → 以新键为准；不存在 → 回退旧键（旧版本用户已存的 3D=YES 仍生效）。
    if ([cfg objectForKey:@"outline_display_3d" default:nil] != nil) {
        sCfg3D = [cfg boolForKey:@"outline_display_3d" default:NO];
    } else {
        sCfg3D = [cfg boolForKey:@"outline_mode_3d" default:NO];
        // 迁移：旧 UI 的 outline_mode_3d 首次被读时同步到新键（之后新键存在即优先，旧键不再生效）。
        static BOOL sModeMigrated = NO;
        if (!sModeMigrated) { sModeMigrated = YES; [cfg setBool:sCfg3D forKey:@"outline_display_3d"]; }
    }
    sCfgColorIndex = [cfg integerForKey:@"outline_color_index" default:0];
    if (sCfgColorIndex < 0 || sCfgColorIndex >= (NSInteger)CalenorOutlinePresetHexes().count) {
        sCfgColorIndex = 0;
    }
    NSString *stored = [cfg objectForKey:@"outline_color_hex" default:CalenorOutlinePresetHexes()[0]];
    if ([stored isKindOfClass:[NSString class]] && [stored.uppercaseString isEqualToString:@"E8FBF9"]) stored = @"3CE6E6"; // R94：旧默认奶白迁移为青色
    NSString *fallback = CalenorOutlinePresetHexes()[(NSUInteger)sCfgColorIndex];
    NSString *hex = ([stored isKindOfClass:[NSString class]] && stored.length == 6) ? stored : fallback;
    CGFloat r, g, b;
    if (!CalenorOutlineParseHex(hex, &r, &g, &b)) hex = fallback;
    sCfgHex = hex;

    CGFloat pct = [cfg floatForKey:@"outline_border_percent" default:0.08];
    sCfgBorder = pct;
    sWidthPx = CalenorOutlineWidthPxFromPercent(pct);

    CGFloat reach = [cfg floatForKey:@"outline_reach" default:5.0];
    if (reach < kOutlineReachMin) reach = kOutlineReachMin;
    if (reach > kOutlineReachMax) reach = kOutlineReachMax;
    sReachBlocks = (int)roundf(reach);

    // 调试固定世界坐标（可选手动覆盖；缺省为空，走真实 HitResult）。
    NSString *dbgPos = [cfg objectForKey:@"outline_debug_world_pos" default:nil];
    sCfgDebugPos = [dbgPos isKindOfClass:[NSString class]] ? dbgPos : @"";
    sDebugPosValid = OutlineParseWorldPos(dbgPos, &sDebugCenter);

    // 单次抓帧诊断：仅在尚未抓拍时上闸；抓拍后 thunk 自动落闸，不重复采集。
    BOOL diagArm = [cfg boolForKey:@"outline_diag_capture" default:NO];
    if (diagArm && gOutlineCapture.captured == 0) {
        gOutlineCaptureArmed = 1;
    }

    // 全链路自诊断浮层开关（轮廓可见性确认前默认开；确认后可在配置置 outline_diag_overlay=NO 关闭）。
    sDiagOverlay = [cfg boolForKey:@"outline_diag_overlay" default:NO];

    // 纯 C 缓存：thunk/热路径直接读取，无需在渲染线程加锁。
    CGFloat rr, gg, bb;
    CalenorOutlineParseHex(hex, &rr, &gg, &bb);
    sColorR = (float)rr;
    sColorG = (float)gg;
    sColorB = (float)bb;
    sColorA = 1.0f;

    if (!sCfgEnabled) {
        OutlineOverlayStop();
        OutlineEmergencyRestoreLocked();
        sFailReason = @"已关闭";
        return;
    }
    // R164：R127 回归点修复——旧代码这里写 (void)OutlineOverlayStart; if (sOverlayActive) OutlineOverlayStop();
    // 覆盖层刚启动就被停掉，CADisplayLink 从未跑起来 =「选中方块没有框」。现在：开启即启动且保持运行。
    OutlineOverlayStart();
    // 确保路由状态是主路线（Install 失败/未跑过时补一次；不触碰 UIKit）。
    if (![sActiveRoute isEqualToString:@"outline_overlay_3d"]) OutlineInstallLocked();
    sFailReason = @"已启用：自绘方块边线框运行中（2D=可见棱 / 3D=12 边）";
}

// 槽函数入口 + 前段机器码 read-only dump（idx2/3/4；orig 静态 VA + slide，不读本插件 thunk）。
static NSDictionary *OutlineSlotDumpLocked(void) {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    uint64_t slide = (uint64_t)sSlide;
    for (int i = 0; i < kWqSlotCount; i++) {
        NSString *pfx = [NSString stringWithFormat:@"outline_slot%d_", i + 2];
        uint64_t staticVA = kWqSlotStaticVA[i];
        uint64_t rtFn = staticVA + slide;
        d[[pfx stringByAppendingString:@"static_va"]] = [NSString stringWithFormat:@"0x%llX", staticVA];
        d[[pfx stringByAppendingString:@"runtime_va"]] = [NSString stringWithFormat:@"0x%llX", rtFn];
        unsigned char code[kWqSlotCodeBytes];
        if (OutlineSafeReadText(rtFn, sSlide, code, sizeof(code))) {
            d[[pfx stringByAppendingString:@"code"]] = OutlineHexDump(code, sizeof(code));
        } else {
            d[[pfx stringByAppendingString:@"code"]] = @"<unreadable>";
        }
    }
    return d;
}

// 单次抓帧入参快照（GPR x0–x7、FPU d0–d7 低 64 位；插件 BSS，只读回读）。
static NSDictionary *OutlineCaptureDictLocked(void) {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    d[@"outline_diag_armed"] = @(gOutlineCaptureArmed);
    d[@"outline_diag_captured"] = @(gOutlineCapture.captured ? 1 : 0);
    d[@"outline_diag_seq"] = @(gOutlineCapture.seq);
    for (int i = 0; i < 8; i++) {
        d[[NSString stringWithFormat:@"outline_diag_x%d", i]] =
            [NSString stringWithFormat:@"0x%016llX", gOutlineCapture.x[i]];
        d[[NSString stringWithFormat:@"outline_diag_v%d", i]] =
            [NSString stringWithFormat:@"0x%016llX", gOutlineCapture.v[i]];
    }
    return d;
}

#pragma mark - 8B 自绘覆盖层（相机位姿 → 世界→屏幕投影 → 12 边描边；主路线）

// 方块 AABB 8 角：位序 bit0=X bit1=Y bit2=Z。
static simd_float3 OutlineAABBCorner(simd_float3 min, simd_float3 max, int i) {
    return (simd_float3){
        (i & 1) ? max.x : min.x,
        (i & 2) ? max.y : min.y,
        (i & 4) ? max.z : min.z,
    };
}

// 12 条边（角点索引对）。
static const int kOutlineEdges[12][2] = {
    {0, 1}, {2, 3}, {4, 5}, {6, 7}, // X 向
    {0, 2}, {1, 3}, {4, 6}, {5, 7}, // Y 向
    {0, 4}, {1, 5}, {2, 6}, {3, 7}, // Z 向
};
// R112：原版方块选中轮廓 = 立方体线框但只画可见棱（背面/底部被方块挡住的 3 条棱不显示，非透方块）。
// 每条棱相邻的两个面（面编号 0=下 1=上 2=北 3=南 4=西 5=东）；任一面朝相机则该棱可见。
static const int kOutlineEdgeFaces[12][2] = {
    {0, 2}, {1, 2}, {0, 3}, {1, 3}, // X 向 4 棱
    {0, 4}, {0, 5}, {1, 4}, {1, 5}, // Y 向 4 棱
    {2, 4}, {2, 5}, {3, 4}, {3, 5}, // Z 向 4 棱
};

// 帧级投影上下文：旋转基/转置/投影矩阵/眼位/视口每帧只算一次，避免 8 角重复重建矩阵。
typedef struct {
    simd_float3   eye;
    simd_float3x3 rotT;
    simd_float4x4 proj;
    CGSize        viewport;
} OutlineProjCtx;

static BOOL OutlineProjCtxMake(const CalenorWLCamera *cam, CGSize viewport, OutlineProjCtx *ctx) {
    simd_float3 eye = cam->cameraToWorld.columns[3].xyz;
    if (!isfinite(eye.x) || !isfinite(eye.y) || !isfinite(eye.z)) return NO;
    simd_float3x3 rot = (simd_float3x3){
        .columns = {cam->cameraToWorld.columns[0].xyz,
                    cam->cameraToWorld.columns[1].xyz,
                    cam->cameraToWorld.columns[2].xyz}};
    ctx->eye = eye;
    ctx->rotT = simd_transpose(rot);
    ctx->proj = cam->projection;
    ctx->viewport = viewport;
    return YES;
}

// 世界坐标 → 屏幕点（复用帧级上下文；相机约定与 CalenorWLGeometry 一致，相机看本地 -Z）。
static BOOL OutlineProjectCorner(const OutlineProjCtx *ctx, simd_float3 p, CGPoint *out) {
    if (!isfinite(p.x) || !isfinite(p.y) || !isfinite(p.z)) return NO;
    simd_float3 rel = p - ctx->eye;
    if (!isfinite(rel.x) || !isfinite(rel.y) || !isfinite(rel.z)) return NO;
    simd_float3 v = simd_mul(ctx->rotT, rel);
    simd_float4 clip = simd_mul(ctx->proj, simd_make_float4(v, 1.0f));
    if (!isfinite(clip.w) || clip.w <= 1e-4f) return NO;
    float ndcX = clip.x / clip.w, ndcY = clip.y / clip.w;
    if (fabsf(ndcX) > 1.001f || fabsf(ndcY) > 1.001f) return NO;
    out->x = (ndcX * 0.5f + 0.5f) * ctx->viewport.width;
    out->y = (1.0f - (ndcY * 0.5f + 0.5f)) * ctx->viewport.height;
    return YES;
}

static NSString *OutlineCameraStatusText(CalenorGameCameraStatus st) {
    switch (st) {
        case CalenorGameCameraReady:             return @"ready";
        case CalenorGameCameraUnsupportedImage:  return @"unsupported_image";
        case CalenorGameCameraInvalidCode:       return @"invalid_code";
        case CalenorGameCameraNoWorld:           return @"no_world";
        case CalenorGameCameraReadFailed:        return @"read_failed";
        case CalenorGameCameraInvalidFrame:      return @"invalid_frame";
    }
    return @"unknown";
}

// 准星方向：相机本地 -Z（cameraToWorld.columns[2] 为本地 +Z 背向，取反即前向）。
static simd_float3 OutlineCameraForward(CalenorWLCamera camera) {
    return simd_normalize(-camera.cameraToWorld.columns[2].xyz);
}

// R86：读取游戏真实选中结果（只读）。静态链：
//   InGamePlayScreen::_pick (0x1010B5418) 通过 [client vtable+0x5A0] 取 Level，
//   再调用 Level vtable+0xDF0 / +0xDF8：
//     MultiPlayerLevel/Level vtable+0xDF0 → 0x10742D060: ldr x0,[x0,#0x4B8]; ret
//     MultiPlayerLevel/Level vtable+0xDF8 → 0x10742D068: ldr x0,[x0,#0x4B8]; add x0,#0x88; ret
//   _pick 把主 HitResult 复制到 *(Level+0x4B8)，次结果复制到 *(Level+0x4B8)+0x88。
//   主 HitResult 偏移（block ctor 0x1082270E8 复核）：+0x18 type(0=block) / +0x1C face /
//   +0x20 BlockPos(3×int32) / +0x2C 命中点 Vec3。R84 误读 ClientInstance+0xB30，故永远对不上。
// 返回原因码（1=成功）；只读 2 次 vm_read_overwrite，无分配、无循环。
static int OutlineReadLiveBlockHit(uintptr_t world, simd_float3 eye,
                                   int *outX, int *outY, int *outZ) {
    sHitPtr = 0; sHitReadOK = 0; sHitType = -1; sHitFace = -1;
    sHitDist = -1.0f; sHitRawValid = 0; sHitFace2 = -1; diagHitFace2 = -1;
    sHitShapeKind = 0; sHitShapeSource = 0; sHitBlockID = -1; sHitShapeFace = -1;
    if (world < 0x1000ULL) return 2;

    uint64_t hrp = 0;
    if (!OutlineSafeReadMem((uint64_t)world + 0x4B8ULL, &hrp, sizeof(hrp))) return 3;
    sHitPtr = hrp;
    if (hrp < 0x1000ULL || (hrp & 7ULL) != 0) return 4;

    uint8_t hrb[0x38];
    memset(hrb, 0, sizeof(hrb));
    if (!OutlineSafeReadMem(hrp, hrb, sizeof(hrb))) return 5;
    sHitReadOK = 1;
    memcpy(sHitRaw, hrb, sizeof(hrb));
    sHitRawValid = 1;
    // R164：+0x1D 状态面（1 字节，0..5 才采信；只读同一份已读到的 0x38 字节，不新增读取）。
    {
        int v = (int)hrb[0x1D];
        sHitFace2 = (v >= 0 && v <= 5) ? v : -1;
        diagHitFace2 = sHitFace2;
    }

    int32_t type = 0, bx = 0, by = 0, bz = 0;
    memcpy(&type, hrb + 0x18, 4);
    uint8_t face = hrb[0x1C];
    memcpy(&bx, hrb + 0x20, 4);
    memcpy(&by, hrb + 0x24, 4);
    memcpy(&bz, hrb + 0x28, 4);
    float hx = 0, hy = 0, hz = 0;
    memcpy(&hx, hrb + 0x2C, 4);
    memcpy(&hy, hrb + 0x30, 4);
    memcpy(&hz, hrb + 0x34, 4);
    sHitType = type;
    sHitFace = (int)face;

    float dx = ((float)bx + 0.5f) - eye.x;
    float dy = ((float)by + 0.5f) - eye.y;
    float dz = ((float)bz + 0.5f) - eye.z;
    float dist = sqrtf(dx * dx + dy * dy + dz * dz);
    if (isfinite(dist)) sHitDist = dist;

    if (type != 0) return 6;
    if (face > 5) return 7;
    if (!isfinite(dist) || fabsf((float)bx) >= 3.0e7f || fabsf((float)by) >= 3.0e7f ||
        fabsf((float)bz) >= 3.0e7f) return 8;
    if (dist < 0.0f || dist > kOutlineHitMaxDist) return 9;
    if (!isfinite(hx) || !isfinite(hy) || !isfinite(hz)) return 10;
    // 命中点应落在目标方块附近；放宽到 ±3 格挡坏指针/错位，不拦正常命中。
    if (hx < (float)bx - 3.0f || hx > (float)bx + 4.0f ||
        hy < (float)by - 3.0f || hy > (float)by + 4.0f ||
        hz < (float)bz - 3.0f || hz > (float)bz + 4.0f) return 11;

    // R164：形状判定——本版 3.10.10 上「方块类名/名字/数值 ID」的只读来源尚未实测（任务要求不新增游戏偏移），
    // 所以此处保守回退 1×1×1（完整方块）；面（+0x1D→+0x1C）先记下，日后补上 ID/名字来源时直接喂给
    // OutlineResolveShapeKind。床/箱子/半砖等异形目前只能等这一格变绿后再启用（见报告「若不过」）。
    sHitShapeFace = (sHitFace2 >= 0) ? sHitFace2 : (int)face;
    sHitBlockID = -1;
    sHitShapeKind = kOutlineShapeFull;
    sHitShapeSource = 0;
    *outX = bx; *outY = by; *outZ = bz;
    return 1;
}

#pragma mark - R164 方块形状适配（AABB 高度/形状；拿不到类别回退 1×1×1）

// 方块状态面枚举（原版 mayPlace / 朝向）：0=下 1=上 2=北(-Z) 3=南(+Z) 4=西(-X) 5=东(+X)，与 HitResult+0x1C 同口径。
// 形状分类只做「明确类别」（床/箱子/台阶/半砖/地毯/栅栏/栅栏门/活板门/门/墙）；其余一律完整方块 1×1×1。
enum {
    kOutlineShapeFull = 1, kOutlineShapeBed, kOutlineShapeChest, kOutlineShapeSlab, kOutlineShapeHalf,
    kOutlineShapeCarpet, kOutlineShapeFence, kOutlineShapeFenceGate, kOutlineShapeTrapdoor,
    kOutlineShapeDoor, kOutlineShapeWall,
};

static simd_float3 OutlineV3(float x, float y, float z) { return (simd_float3){x, y, z}; }

// 方块面（0=下 1=上 2=北 3=南 4=西 5=东）→ 轴向 (0=X 1=Y 2=Z) 与符号（+1=正方向面）。未知面返回 NO。
static BOOL OutlineFaceAxis(int face, int *axis, float *sgn) {
    switch (face) {
        case 0: *axis = 1; *sgn = -1.0f; return YES;
        case 1: *axis = 1; *sgn =  1.0f; return YES;
        case 2: *axis = 2; *sgn = -1.0f; return YES;
        case 3: *axis = 2; *sgn =  1.0f; return YES;
        case 4: *axis = 0; *sgn = -1.0f; return YES;
        case 5: *axis = 0; *sgn =  1.0f; return YES;
        default: return NO;
    }
}

// 把「贴在轴低侧」的扁平盒（lo[axis]=0, hi[axis]=厚）翻到该面一侧；正方向面（上/南/东）镜像到 hi..1，负方向面不动。
static void OutlineMirrorBoxTowardFace(simd_float3 *lo, simd_float3 *hi, int axis, float sgn) {
    if (sgn <= 0) return;
    float l = 1.0f - (*hi).x, h = 1.0f - (*lo).x;
    if (axis == 0) { (*lo).x = l; (*hi).x = h; return; }
    if (axis == 1) { (*lo).y = l; (*hi).y = h; return; }
    (*lo).z = l; (*hi).z = h;
}

// 由「形状类别 + HitResult 面」给出方块局部坐标（原点=方块最小角，Y 朝上，0..1）内的 AABB。
static void OutlineShapeAABB(int kind, int face, simd_float3 *outMin, simd_float3 *outMax) {
    simd_float3 lo = {0, 0, 0}, hi = {1, 1, 1};
    int axis = 1; float sgn = 1.0f;
    BOOL faceOk = (face >= 0 && face <= 5) && OutlineFaceAxis(face, &axis, &sgn);
    switch (kind) {
        case kOutlineShapeBed:        // 床：高 9/16，床垫在下
            hi.y = 9.0f / 16.0f;
            break;
        case kOutlineShapeChest:      // 箱子：略缩 14/16 见方、贴地（单箱）
            lo = OutlineV3(1.0f / 16, 0, 1.0f / 16);
            hi = OutlineV3(15.0f / 16, 14.0f / 16, 15.0f / 16);
            break;
        case kOutlineShapeSlab:       // 台阶：半格高；命中面是上/下 → 按该面一侧（上半砖翻到顶）
        case kOutlineShapeHalf:       // 半砖：半格
            hi.y = 0.5f;
            if (faceOk && axis == 1) OutlineMirrorBoxTowardFace(&lo, &hi, 1, sgn);
            break;
        case kOutlineShapeCarpet:     // 地毯：1/16 高
            hi.y = 1.0f / 16.0f;
            break;
        case kOutlineShapeFence:      // 栅栏/栅栏门：柱体 4/16 宽、满高（连接件不展开）
        case kOutlineShapeFenceGate:
            lo = OutlineV3(6.0f / 16, 0, 6.0f / 16);
            hi = OutlineV3(10.0f / 16, 1.0f, 10.0f / 16);
            break;
        case kOutlineShapeTrapdoor:   // 活板门：3/16 厚；面=上/下 → 水平盖板（下/上）、面=侧面 → 竖板（只按面定位置）
            if (faceOk && axis != 1) {
                if (axis == 0) { hi.x = 3.0f / 16.0f; OutlineMirrorBoxTowardFace(&lo, &hi, 0, sgn); }
                else { hi.z = 3.0f / 16.0f; OutlineMirrorBoxTowardFace(&lo, &hi, 2, sgn); }
            } else {
                hi.y = 3.0f / 16.0f;
                if (faceOk) OutlineMirrorBoxTowardFace(&lo, &hi, 1, sgn);
            }
            break;
        case kOutlineShapeDoor:       // 门：3/16 厚竖板；面=侧面 时按面定向，否则保守 X 向
            if (faceOk && axis == 2) { hi.z = 3.0f / 16.0f; OutlineMirrorBoxTowardFace(&lo, &hi, 2, sgn); }
            else { hi.x = 3.0f / 16.0f; if (faceOk && axis == 0) OutlineMirrorBoxTowardFace(&lo, &hi, 0, sgn); }
            break;
        case kOutlineShapeWall:       // 墙：柱体 8/16 宽、满高
            lo = OutlineV3(4.0f / 16, 0, 4.0f / 16);
            hi = OutlineV3(12.0f / 16, 1.0f, 12.0f / 16);
            break;
        default:                      // 完整方块 / 形状未知：1×1×1 保守回退
            break;
    }
    if (outMin) *outMin = lo;
    if (outMax) *outMax = hi;
}

// 方块名关键字（只读 Block 的名字/状态名；读不到就返回 0 → 回退 1×1×1）。
// 来源：基岩版 1.20 资源包/网易汉化命名（bed_* / chest / *_slab / *_stairs / carpet_* / *_fence*/ *_trapdoor /
// *_door / barrel / shulker_box；中文 床/箱/台阶/楼梯/地毯/栅栏门/栅栏/活板门/门/桶/潜影盒）。
// 顺序固定：先长词后短词（栅栏门→栅栏、活板门→门、楼梯→台阶），避免误命中；楼梯一律不缩（回退 1×1×1）。
static int OutlineClassifyByName(NSString *name) {
    if (![name isKindOfClass:[NSString class]] || !name.length) return 0;
    NSString *raw = name.lowercaseString;
    NSString *n = raw;
    NSRange r = [n rangeOfString:@"name="];
    if (r.location != NSNotFound) n = [n substringFromIndex:NSMaxRange(r)];
    r = [n rangeOfString:@"frame="];
    if (r.location != NSNotFound) n = [n substringToIndex:r.location];
    if ([n containsString:@"stairs"] || [raw containsString:@"楼梯"]) return 0; // 楼梯不缩，回退 1×1×1
    if ([n containsString:@"fence_gate"] || [n containsString:@"fencegate"] || [raw containsString:@"栅栏门"]) return kOutlineShapeFenceGate;
    if ([n containsString:@"fence"] || [raw containsString:@"栅栏"]) return kOutlineShapeFence;
    if ([n containsString:@"trapdoor"] || [raw containsString:@"活板门"]) return kOutlineShapeTrapdoor;
    if ([n containsString:@"slab"]) return kOutlineShapeHalf;
    if ([n containsString:@"carpet"]) return kOutlineShapeCarpet;
    if ([n hasPrefix:@"bed_"] || [n hasPrefix:@"bed"] && [n containsString:@"_"]) return kOutlineShapeBed; // bed_0/bed_head/bed_foot
    if ([n containsString:@"chest"] || [n containsString:@"barrel"] || [n containsString:@"shulker"]) return kOutlineShapeChest;
    if ([n hasSuffix:@"_door"] || [n containsString:@"_door_"]) return kOutlineShapeDoor;
    if ([raw containsString:@"地毯"]) return kOutlineShapeCarpet;
    if ([raw containsString:@"台阶"]) return kOutlineShapeSlab;
    if ([raw containsString:@"箱子"] || [raw containsString:@"木桶"] || [raw containsString:@"潜影盒"]) return kOutlineShapeChest;
    if ([raw containsString:@"门"]) return kOutlineShapeDoor;
    if ([raw containsString:@"床"]) return kOutlineShapeBed;
    return 0;
}

// 基岩版方块 ID：只收跨版本稳定的旧数值 ID（床 26 / 箱子 54 / 台阶 43,44,182 / 地毯 171,85；置信度中，
// 真机以名字为准，ID 只作名字读不到时的补充；未经本机 dump 复核）。
static int OutlineClassifyBlockId(int id) {
    switch (id) {
        case 26:  return kOutlineShapeBed;
        case 54:  return kOutlineShapeChest;
        case 43:  case 44: case 182: case 181: case 158: return kOutlineShapeHalf;
        case 171: case 85: return kOutlineShapeCarpet;
        default: return 0;
    }
}

static const char *OutlineShapeKindName(int kind) {
    switch (kind) {
        case kOutlineShapeFull: return "full";
        case kOutlineShapeBed: return "bed";
        case kOutlineShapeChest: return "chest";
        case kOutlineShapeSlab: return "slab";
        case kOutlineShapeHalf: return "half";
        case kOutlineShapeCarpet: return "carpet";
        case kOutlineShapeFence: return "fence";
        case kOutlineShapeFenceGate: return "fence_gate";
        case kOutlineShapeTrapdoor: return "trapdoor";
        case kOutlineShapeDoor: return "door";
        case kOutlineShapeWall: return "wall";
        default: return "unknown";
    }
}

// R164：形状判定入口。输入：Block 状态名/描述名（只读字符串，NULL=没读到）+ 方块 ID 低字节；
// 输出 kind（0=未知→调用方 1×1×1）与来源（1=名字 2=ID 0=无）。
static int OutlineResolveShapeKind(const char *nsName, const char *nsDesc, int blockId, int *outSource) {
    if (outSource) *outSource = 0;
    int k = 0;
    if (nsName) k = OutlineClassifyByName([NSString stringWithUTF8String:nsName]);
    if (!k && nsDesc) k = OutlineClassifyByName([NSString stringWithUTF8String:nsDesc]);
    if (k) { if (outSource) *outSource = 1; return k; }
    k = OutlineClassifyBlockId(blockId);
    if (k) { if (outSource) *outSource = 2; }
    return k;
}


@interface OutlineOverlayController : NSObject
@property (nonatomic, strong) UIView *canvas;
@property (nonatomic, strong) CAShapeLayer *edgeLayer;   // 目标方块描边
@property (nonatomic, strong) CAShapeLayer *testLayer;    // 中心测试框（验证图层管线）
@property (nonatomic, strong) CATextLayer *diagText;      // 全链路诊断文本
@property (nonatomic, strong) CADisplayLink *link;
// 描边色/线宽缓存：仅在配置变更后首帧写图层，避免每帧构造 UIColor 与重复写层属性。
@property (nonatomic, assign) BOOL  colorApplied;
@property (nonatomic, assign) float lastR, lastG, lastB, lastA;
@property (nonatomic, assign) int   lastWidth;
@end

@implementation OutlineOverlayController

- (BOOL)running { return self.link != nil; }

- (void)ensureCanvas {
    if (self.canvas) return;
    self.canvas = [UIView new];
    self.canvas.opaque = NO;
    self.canvas.userInteractionEnabled = NO;
    self.canvas.accessibilityElementsHidden = YES;
    self.canvas.clipsToBounds = YES;
    self.canvas.accessibilityIdentifier = @"calenor.outline.canvas";

    self.edgeLayer = [CAShapeLayer layer];
    self.edgeLayer.fillColor = [UIColor clearColor].CGColor;
    self.edgeLayer.lineJoin = kCALineJoinRound;
    self.edgeLayer.lineCap = kCALineCapRound;
    // 禁隐式动画：每帧直接写 path/描边色/线宽，不走 CALayer 动画补间。
    self.edgeLayer.actions = @{ @"path": [NSNull null], @"strokeColor": [NSNull null],
                                @"lineWidth": [NSNull null], @"hidden": [NSNull null] };

    self.testLayer = [CAShapeLayer layer];
    self.testLayer.fillColor = [UIColor clearColor].CGColor;
    self.testLayer.lineJoin = kCALineJoinRound;
    self.testLayer.actions = @{ @"path": [NSNull null], @"strokeColor": [NSNull null] };

    self.diagText = [CATextLayer layer];
    self.diagText.fontSize = 10.0;
    self.diagText.foregroundColor = [UIColor colorWithRed:1 green:1 blue:1 alpha:0.95].CGColor;
    self.diagText.backgroundColor = [UIColor colorWithRed:0 green:0 blue:0 alpha:0.55].CGColor;
    self.diagText.alignmentMode = kCAAlignmentLeft;
    self.diagText.wrapped = YES;
    self.diagText.contentsScale = UIScreen.mainScreen.scale;
    self.diagText.hidden = YES;

    [self.canvas.layer addSublayer:self.edgeLayer];
    [self.canvas.layer addSublayer:self.testLayer];
    [self.canvas.layer addSublayer:self.diagText];
}

- (void)attachCanvasNow {
    if (!self.canvas) return;
    [[CalenorLayerHost shared] attachView:self.canvas];
    diagAttachOk = 1;
}

- (void)sceneBecameActive:(__unused NSNotification *)note {
    // R34：dylib constructor 里启动时 UIWindowScene 还没就绪，CalenorLayerHost 会建出无 scene 的窗；
    // scene 激活后重新 attachView 让 ensureWindow 绑定 scene，避免覆盖层永不上屏。
    __weak typeof(self) wself = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        __strong typeof(wself) self = wself;
        if (self && self.link) { [self attachCanvasNow]; sOverlayAttachOk = 1; }
    });
}

- (void)start {
    if (self.link) {
        [self attachCanvasNow];
        return;
    }
    [self ensureCanvas];
    [self attachCanvasNow];
    [[NSNotificationCenter defaultCenter] removeObserver:self name:UISceneDidActivateNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(sceneBecameActive:) name:UISceneDidActivateNotification object:nil];
    // scene 可能稍后才出现：启动后再兜底补挂一次。
    __weak typeof(self) wself = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(wself) self = wself;
        if (self && self.link) [self attachCanvasNow];
    });
    self.link = [CADisplayLink displayLinkWithTarget:self selector:@selector(renderFrame:)];
    self.link.preferredFramesPerSecond = 60;
    [self.link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}

- (void)stop {
    [[NSNotificationCenter defaultCenter] removeObserver:self name:UISceneDidActivateNotification object:nil];
    [self.link invalidate];
    self.link = nil;
    if (self.canvas.superview) [[CalenorLayerHost shared] detachView:self.canvas];
    self.edgeLayer.path = nil;
    self.testLayer.path = nil;
    diagAttachOk = 0;
    diagLinkAlive = 0;
    sOverlayAttachOk = 0;
    sOverlayRunState = 0;
}

// 中心测试框：与相机/DDA 无关，只要覆盖层上屏就应看到，用于判定“图层管线是否通”。
- (void)drawTestBox:(CGSize)viewport {
    CGFloat side = MAX(40.0, MIN(viewport.width, viewport.height) * 0.12);
    CGRect r = CGRectMake(viewport.width * 0.5 - side * 0.5,
                          viewport.height * 0.5 - side * 0.5, side, side);
    CGMutablePathRef p = CGPathCreateMutable();
    CGPathAddRect(p, NULL, r);
    // R42：CALayer.path 的 getter 返回 +0 借用引用，不能手动 CGPathRelease(old)：
    // 旧代码在替换 path 后再 release 旧值 = 二次释放，堆被破坏，随后 autorelease pool pop 时 SIGSEGV。
    self.testLayer.path = p;
    CGPathRelease(p);
    self.testLayer.strokeColor = [UIColor colorWithRed:1.0 green:0.2 blue:0.55 alpha:1.0].CGColor;
    self.testLayer.lineWidth = 2.0;
}

- (void)renderFrame:(CADisplayLink *)link {
    // 关闭态静态 BOOL 早退：不读相机、不碰矩阵/图层，零分配、零循环、零矩阵运算。
    if (!sCfgEnabled) return;
    // 防御：CADisplayLink 已挂主 RunLoop；非主线程回调直接跳过，不触碰 UIKit/图层。
    if (![NSThread isMainThread]) return;
    CGSize viewport = self.canvas.bounds.size;
    if (viewport.width < 2 || viewport.height < 2) return;
    CalenorPerfSubsysBegin(CalenorPerfSubsysOutline); // DeepDiag：轮廓子系统预算
    CalenorPerfNoteOutline(); // DeepDiag：轮廓绘制计数

    diagLinkAlive = 1;
    diagFrameCount++;
    diagDrawCalls = 0;
    diagCornerOut = 0;

    // ① 中心测试框只在诊断模式下绘制（默认关，避免常驻粉色框）。
    if (sDiagOverlay) {
        [self drawTestBox:viewport];
        diagDrawCalls++;
    }
    self.testLayer.hidden = !sDiagOverlay;

    CalenorWLCamera camera;
    uintptr_t world = 0, client = 0;
    CalenorGameCameraStatus st = CalenorGameCameraCopyRawCamera(&camera, &world, &client);
    sCameraStatusText = OutlineCameraStatusText(st);

    BOOL camReady = (st == CalenorGameCameraReady);
    BOOL camValid = camReady && CalenorWLIsValidCamera(camera);
    diagCamValid = camValid ? 1 : 0;

    simd_float3 min = {0, 0, 0}, max = {1, 1, 1};
    BOOL hasTarget = NO;
    BOOL edgeVisible = NO;

    if (camValid) {
        simd_float3 eye = camera.cameraToWorld.columns[3].xyz;
        simd_float3 fwd = OutlineCameraForward(camera);
        diagEye[0] = eye.x; diagEye[1] = eye.y; diagEye[2] = eye.z;
        diagFwd[0] = fwd.x; diagFwd[1] = fwd.y; diagFwd[2] = fwd.z;
        diagProjSX = camera.projection.columns[0].x;
        diagProjSY = camera.projection.columns[1].y;

        int shapeKind = kOutlineShapeFull; // R164：未知形状回退 1×1×1（OutlineResolveShapeKind 的保守回退）
        int shapeFace = -1;

        // 目标方块解析：R86 只认游戏真实 HitResult（Level+0x4B8 → 主 HitResult），
        // 指向方块才画；指向空气/实体/未读到 → 一律不出框（彻底停用空气 DDA 终点框）。
        // 调试固定坐标仍作手动覆盖（outline_debug_world_pos，默认空）。
        if (sDebugPosValid) {
            int bx = (int)roundf(sDebugCenter.x);
            int by = (int)roundf(sDebugCenter.y);
            int bz = (int)roundf(sDebugCenter.z);
            min = simd_make_float3((float)bx, (float)by, (float)bz);
            max = min + simd_make_float3(1.0f, 1.0f, 1.0f);
            hasTarget = YES;
            sTargetBlockKind = 1;
            sTargetBlockX = bx; sTargetBlockY = by; sTargetBlockZ = bz;
            sHitWhy = 1;
        } else {
            int hbx = 0, hby = 0, hbz = 0;
            int hitRes = OutlineReadLiveBlockHit(world, eye, &hbx, &hby, &hbz);
            sHitWhy = hitRes;
            if (hitRes == 1) {
                // R164：形状适配——按方块类别给局部 AABB（床 9/16、箱子 14/16、半砖半格…）；
                // 拿不到类别（当前 HitResult 解析到的类别=完整方块/未知）→ 1×1×1 回退。
                shapeKind = (sHitShapeKind > 0 && sHitShapeKind <= kOutlineShapeWall) ? sHitShapeKind : kOutlineShapeFull;
                shapeFace = sHitShapeFace;
                simd_float3 lo, hi;
                OutlineShapeAABB(shapeKind, shapeFace, &lo, &hi);
                min = simd_make_float3((float)hbx + lo.x, (float)hby + lo.y, (float)hbz + lo.z);
                max = simd_make_float3((float)hbx + hi.x, (float)hby + hi.y, (float)hbz + hi.z);
                hasTarget = YES;
                sTargetBlockKind = 1;
                sTargetBlockX = hbx; sTargetBlockY = hby; sTargetBlockZ = hbz;
            } else if (hitRes == 6) {
                // 真实 HitResult 可读，但不是方块命中（空气/实体）→ 本就不该出框。
                sTargetBlockKind = 0;
                sTargetBlockX = 0; sTargetBlockY = 0; sTargetBlockZ = 0;
            } else {
                // 链断了/指针无效/字段异常 → 标读失败；不拿空气 DDA 冒充选中框。
                sTargetBlockKind = 2;
                sTargetBlockX = 0; sTargetBlockY = 0; sTargetBlockZ = 0;
            }
        }
        diagShapeKind = shapeKind;

        if (hasTarget) {
            // 帧级投影上下文只构造一次（旋转基/转置/投影/眼位/视口），8 角复用。
            OutlineProjCtx ctx;
            if (OutlineProjCtxMake(&camera, viewport, &ctx)) {
                CGPoint pts[8];
                BOOL ptOk[8];
                BOOL allOk = YES;
                float minX = 1e9f, minY = 1e9f, maxX = -1e9f, maxY = -1e9f;
                for (int i = 0; i < 8; i++) {
                    CGPoint q;
                    ptOk[i] = OutlineProjectCorner(&ctx, OutlineAABBCorner(min, max, i), &q);
                    if (!ptOk[i]) { diagCornerOut++; q = (CGPoint){0, 0}; }
                    pts[i] = q;
                    if (ptOk[i]) {
                        if (q.x < minX) minX = q.x; if (q.x > maxX) maxX = q.x;
                        if (q.y < minY) minY = q.y; if (q.y > maxY) maxY = q.y;
                    }
                }
                // R164：3D 透视框允许个别角点出屏/近平面（只画能投影的棱），不再一票否决所有角点；
                // 2D 可见棱仍要求 8 角全可投（接近原版，出屏就收窄）。
                if (sCfg3D) {
                    int okCount = 0;
                    for (int i = 0; i < 8; i++) if (ptOk[i]) okCount++;
                    allOk = okCount >= 2;
                } else {
                    allOk = YES;
                    for (int i = 0; i < 8; i++) if (!ptOk[i]) { allOk = NO; break; }
                }
                // 选中框必须在准星下：真实选中的方块必然覆盖屏幕中心；若缓存的旧 HitResult
                // 在转向后不再覆盖中心（例如 _pick 未覆盖旧值的帧），按过期处理、不出框。
                // 调试固定坐标跳过此校验（它本来就不在地图准星上）。
                if (allOk && !sDebugPosValid) {
                    const CGFloat margin = 8.0f;
                    CGFloat cx = viewport.width * 0.5f, cy = viewport.height * 0.5f;
                    if (cx < minX - margin || cx > maxX + margin ||
                        cy < minY - margin || cy > maxY + margin) {
                        allOk = NO;
                    }
                }
                if (allOk) {
                    diagCornerMinX = minX; diagCornerMinY = minY;
                    diagCornerMaxX = maxX; diagCornerMaxY = maxY;

                    // 可见面表：按方块 AABB（形状适配后的真实盒子）判断哪些面朝相机。
                    simd_float3 eye = ctx.eye;
                    BOOL inside = eye.x > min.x && eye.x < max.x && eye.y > min.y && eye.y < max.y && eye.z > min.z && eye.z < max.z;
                    BOOL faceVisible[6];
                    if (inside) {
                        faceVisible[0] = faceVisible[1] = faceVisible[2] = faceVisible[3] = faceVisible[4] = faceVisible[5] = YES;
                    } else {
                        faceVisible[0] = eye.y < min.y; // down  (-Y)
                        faceVisible[1] = eye.y > max.y; // up    (+Y)
                        faceVisible[2] = eye.z < min.z; // north (-Z)
                        faceVisible[3] = eye.z > max.z; // south (+Z)
                        faceVisible[4] = eye.x < min.x; // west  (-X)
                        faceVisible[5] = eye.x > max.x; // east  (+X)
                    }
                    BOOL edgeFront[12];
                    int frontCount = 0;
                    for (int e = 0; e < 12; e++) {
                        int fa = kOutlineEdgeFaces[e][0], fb = kOutlineEdgeFaces[e][1];
                        edgeFront[e] = (faceVisible[fa] || faceVisible[fb]) && ptOk[kOutlineEdges[e][0]] && ptOk[kOutlineEdges[e][1]];
                        if (edgeFront[e]) frontCount++;
                    }

                    CGMutablePathRef path = CGPathCreateMutable();
                    if (sCfg3D) {
                        // R164：3D = 全 12 边透视框（用户明确要 3D 正常工作，不能退化成 2D）：
                        // 能投影出两个端点的棱全部画实线（含被盒子挡住的 3 条），与 R125 之前的老 3D 口径一致。
                        for (int e = 0; e < 12; e++) {
                            int a = kOutlineEdges[e][0], b = kOutlineEdges[e][1];
                            if (!ptOk[a] || !ptOk[b]) continue;
                            CGPathMoveToPoint(path, NULL, pts[a].x, pts[a].y);
                            CGPathAddLineToPoint(path, NULL, pts[b].x, pts[b].y);
                        }
                    } else {
                        // R112：2D = 只画「可见棱」（外圈 6 条 + 内圈 3 条 ≈ 原版外观），被盒子挡住的 3 条不画。
                        for (int e = 0; e < 12; e++) {
                            if (!edgeFront[e]) continue;
                            CGPathMoveToPoint(path, NULL, pts[kOutlineEdges[e][0]].x, pts[kOutlineEdges[e][0]].y);
                            CGPathAddLineToPoint(path, NULL, pts[kOutlineEdges[e][1]].x, pts[kOutlineEdges[e][1]].y);
                        }
                    }
                    // 同上：不 release 旧 path（layer 自己管理引用），只释放我们 create 出来的 +1（R42 修复不变）。
                    self.edgeLayer.path = path;
                    CGPathRelease(path);
                    diagDrawCalls++;
                    diagDraw3D = sCfg3D ? 1 : 0;
                    if (sCfg3D) {
                        int total = 0;
                        for (int e = 0; e < 12; e++) if (ptOk[kOutlineEdges[e][0]] && ptOk[kOutlineEdges[e][1]]) total++;
                        sLastFrontEdgeCount = total;
                    } else {
                        sLastFrontEdgeCount = frontCount;
                    }
                    sLastFrontEdgeValid = 1;
                    for (int e = 0; e < 12; e++) sLastFrontEdgeDrawn[e] = edgeFront[e];

                    // 描边色/线宽：值未变则不重建 UIColor、不重复写层属性（仅配置变更后首帧落层）。
                    if (!self.colorApplied || self.lastR != sColorR || self.lastG != sColorG ||
                        self.lastB != sColorB || self.lastA != sColorA) {
                        UIColor *stroke = [UIColor colorWithRed:sColorR green:sColorG blue:sColorB alpha:sColorA];
                        self.edgeLayer.strokeColor = stroke.CGColor;
                        self.lastR = sColorR; self.lastG = sColorG; self.lastB = sColorB; self.lastA = sColorA;
                        self.colorApplied = YES;
                    }
                    // 线宽：2D 接近原版细线（px 换算成 pt，R110）；3D 用配置线宽（px→pt，至少 1pt），更醒目。
                    int effW = sWidthPx;
                    CGFloat sc = MAX(1.0, UIScreen.mainScreen.scale);
                    if (!sCfg3D) {
                        effW = (int)MAX(1, lround(sWidthPx * 0.72 / sc));
                    } else {
                        effW = (int)MAX(1, lround(sWidthPx / sc));
                    }
                    if (self.lastWidth != effW) {
                        self.edgeLayer.lineWidth = (CGFloat)effW;
                        self.lastWidth = effW;
                    }
                    self.edgeLayer.lineJoin = sCfg3D ? kCALineJoinRound : kCALineJoinMiter;
                    self.edgeLayer.lineCap = sCfg3D ? kCALineCapRound : kCALineCapButt;
                    edgeVisible = YES;
                }
            }
        }
    }
    if (!edgeVisible) {
        sLastFrontEdgeValid = 0;
        sLastFrontEdgeCount = 0;
        for (int e = 0; e < 12; e++) sLastFrontEdgeDrawn[e] = NO;
    }
    // 任一环节未就绪：隐藏目标描边，测试框仍保留。
    self.edgeLayer.hidden = !edgeVisible;
    [self renderDiag:viewport];
    CalenorPerfSubsysEnd(CalenorPerfSubsysOutline);
}

// 诊断浮层文本：仅在 outline_diag_overlay 开启时拼装（diag 模式一次字符串分配）。
- (void)renderDiag:(CGSize)viewport {
    if (!sDiagOverlay) { self.diagText.hidden = YES; return; }
    char buf[960];
    snprintf(buf, sizeof(buf),
             "link=%d attach=%d run=%d frame=%lld draws=%d mode=%s\n"
             "cam=%s valid=%d projSX=%.2f projSY=%.2f\n"
             "eye=%.1f,%.1f,%.1f fwd=%.2f,%.2f,%.2f\n"
             "hit why=%d read=%d type=%d face=%d face2=%d dist=%.1f\n"
             "shape=%s face=%d corners_out=%d front=%d\n"
             "target=%d,%d,%d ptr=0x%llX\n"
             "corners X[%.0f,%.0f] Y[%.0f,%.0f]",
             diagLinkAlive, diagAttachOk, sOverlayRunState, diagFrameCount, diagDrawCalls,
             sCfg3D ? "3D-12edge" : "2D-visible",
             [sCameraStatusText UTF8String], diagCamValid, diagProjSX, diagProjSY,
             diagEye[0], diagEye[1], diagEye[2],
             diagFwd[0], diagFwd[1], diagFwd[2],
             sHitWhy, sHitReadOK, sHitType, sHitFace, sHitFace2, sHitDist,
             OutlineShapeKindName(diagShapeKind), sHitShapeFace, diagCornerOut, sLastFrontEdgeCount,
             sTargetBlockX, sTargetBlockY, sTargetBlockZ, (unsigned long long)sHitPtr,
             diagCornerMinX, diagCornerMaxX, diagCornerMinY, diagCornerMaxY);
    self.diagText.string = [NSString stringWithCString:buf encoding:NSUTF8StringEncoding];
    self.diagText.frame = CGRectMake(8.0, 8.0, viewport.width - 16.0, 150.0);
    self.diagText.hidden = NO;
}

@end

// 所有 UIView / CAShapeLayer / UIWindow / CADisplayLink 操作必须收敛到主线程；
// Install/EmergencyRestore 可能在 constructor 加载线程触发，此处统一派发。
static void OutlineOverlayDispatchMain(void (^block)(void)) {
    if ([NSThread isMainThread]) { block(); return; }
    dispatch_async(dispatch_get_main_queue(), block);
}

// R164：启动/保持覆盖层（必须在主线程跑 CADisplayLink、在共享承载窗上挂 canvas）。
// 旧代码 Start 后紧跟 Stop（覆盖层启动即被停），这里改成「已启用 → 启动并保持」。
// 另：若承载窗还没有 scene（冷启动早期），LayerHost 会在 sceneBecameActive 时补绑，我们这边也定一次时兜底。
static void OutlineOverlayStart(void) {
    OutlineOverlayDispatchMain(^{
        if (!sOverlay) { sOverlay = [OutlineOverlayController new]; }
        [sOverlay start];
        sOverlayRunState = sOverlay.running ? 1 : 0;
        sOverlayAttachOk = diagAttachOk;
        if (!sOverlay.running) sOverlayRunState = 0;
    });
    sOverlayActive = YES;
}

static void OutlineOverlayStop(void) {
    OutlineOverlayDispatchMain(^{
        [sOverlay stop];
        sOverlayRunState = 0;
        sOverlayAttachOk = 0;
    });
    sOverlayActive = NO;
    sCameraStatusText = @"unknown";
    sTargetBlockKind = 0;
    sLastFrontEdgeValid = 0;
}

NSDictionary *CalenorSelectionOutlineSnapshot(void) {
    CalenorSelectionOutlineInstall();
    @synchronized(sLock) {
        // 目标方块字符串按需拼装（热路径不分配）：1=block "x,y,z"，2=hit_read_failed，0=none。
        if (sTargetBlockKind == 1) {
            sTargetBlockText = [NSString stringWithFormat:@"%d,%d,%d",
                                sTargetBlockX, sTargetBlockY, sTargetBlockZ];
        } else if (sTargetBlockKind == 2) {
            sTargetBlockText = @"hit_read_failed";
        } else {
            sTargetBlockText = @"none";
        }
        NSMutableDictionary *snap = [NSMutableDictionary dictionaryWithDictionary:@{
            // 旧键保留兼容（UI / 自检按此读写）
            @"outline_mode": sCfgEnabled ? @"self_drawn_overlay" : @"off",
            @"outline_active_route": sActiveRoute,
            @"outline_program_clone_ready": @(sHookReady),
            @"outline_shader_signature": sDescriptor ?: @"none",
            @"outline_draw_intercepts": @(gCalenorOutlineHits),
            @"outline_color_applied": @0,
            @"outline_width_px": @(sWidthPx),
            // 标准方块选中描边框（颜色 + 粗细可调；直接绑定配置项）
            @"outline_style": @"selection_box",
            @"outline_color_hex": sCfgHex,
            // 自绘覆盖层状态
            @"outline_route": sActiveRoute,
            @"outline_overlay_active": @(sOverlayActive ? 1 : 0),
            @"outline_camera_status": sCameraStatusText,
            @"outline_target_block": sTargetBlockText ?: @"none",
            @"outline_target_source": sDebugPosValid ? @"debug_pos" : @"level+0x4B8",
            // R86 真实选中 HitResult 只读诊断（Level+0x4B8 → HitResult*）
            @"outline_mode_3d": @(sCfg3D ? 1 : 0),
            // R164 新增（旧键全部保留）：覆盖层真实运行态、形状适配、旧材质覆盖撤销状态
            @"outline_overlay_running": @(sOverlayRunState),
            @"outline_overlay_attached": @(sOverlayAttachOk),
            @"outline_shape_kind": @(diagShapeKind),
            @"outline_shape_name": [NSString stringWithUTF8String:OutlineShapeKindName(diagShapeKind)],
            @"outline_shape_face": @(sHitShapeFace),
            @"outline_hit_face2": @(sHitFace2),
            @"outline_edges_drawn": @(sLastFrontEdgeCount),
            @"outline_legacy_override_restored": @(sLegacyOverrideRestoredCount),
            @"outline_legacy_override_status": sLegacyOverrideStatus ?: @"none",
            @"outline_hit_why": @(sHitWhy),
            @"outline_hit_read_ok": @(sHitReadOK),
            @"outline_hit_type": @(sHitType),
            @"outline_hit_face": @(sHitFace),
            @"outline_hit_ptr": [NSString stringWithFormat:@"0x%llX", (unsigned long long)sHitPtr],
            @"outline_hit_dist": [NSString stringWithFormat:@"%.2f", sHitDist],
            @"outline_hit_hex": sHitRawValid ? OutlineHexDump(sHitRaw, sizeof(sHitRaw)) : @"none",
            @"outline_dda_steps": @(0),
            @"outline_reach": @(sReachBlocks),
            // 全链路自诊断（只读回读；与 diag 浮层同源）
            @"outline_diag_link_alive": @(diagLinkAlive),
            @"outline_diag_attach_ok": @(diagAttachOk),
            @"outline_diag_cam_valid": @(diagCamValid),
            @"outline_diag_frame": @(diagFrameCount),
            @"outline_diag_draws": @(diagDrawCalls),
            @"outline_diag_dda": @(0),
            @"outline_diag_solid": @(0),
            @"outline_diag_corner_x": [NSString stringWithFormat:@"%.0f..%.0f", diagCornerMinX, diagCornerMaxX],
            @"outline_diag_corner_y": [NSString stringWithFormat:@"%.0f..%.0f", diagCornerMinY, diagCornerMaxY],
            @"outline_debug_world_pos": sCfgDebugPos ?: @"",
            @"outline_last_error": sLastError ?: @"none",
            @"outline_texture_hooks_installed": @(sTextureHooksInstalled),
            @"outline_emergency_restore_count": @(sEmergencyRestoreCount),
            @"outline_fail_reason": sFailReason ?: @"未上报",
            @"outline_backend": sBackend ?: @"unknown",
            @"outline_hooks_resolved": @(0),
            @"outline_hooks_total": @(1),
            @"outline_file_hooks_resolved": @(0),
            @"outline_file_hooks_total": @(0),
            @"outline_sources_captured": @(0),
            @"outline_programs_seen": @(0),
            @"outline_candidates_matched": @(0),
            @"outline_last_descriptor": sDescriptor ?: @"none",
            // R32 路线B 新增取证键
            @"outline_vtable_static_va": [NSString stringWithFormat:@"0x%llX", kWqVtableVA],
            @"outline_slot_index": @(kWqRenderSlotIndex),
            @"outline_orig_fn_static_va": [NSString stringWithFormat:@"0x%llX", kWqRenderOrigVA],
            @"outline_thunk_hits": @(gCalenorOutlineHits),
            @"outline_class_guard_trips": @(gCalenorOutlineGuardTrips),
            @"outline_main_image_found": @(sMainImageFound),
            @"outline_install_tries": @(sInstallTries),
            @"outline_install_fail": @(sInstallFail),
            @"outline_slide": @(sSlide),
        }];
        [snap addEntriesFromDictionary:OutlineSlotDumpLocked()];
        [snap addEntriesFromDictionary:OutlineCaptureDictLocked()];
        return snap;
    }
}

void CalenorSelectionOutlineEmergencyRestore(void) {
    CalenorSelectionOutlineInstall();
    @synchronized(sLock) {
        OutlineEmergencyRestoreLocked();
    }
}

void CalenorSelectionOutlineNotifyConfigChanged(void) {
    // R164：用户改了轮廓开关/颜色/线宽/2D-3D → 立刻刷新缓存并让覆盖层按新状态启停/改样式。
    // 旧代码这里只读了一下 on/hex 就 (void) 丢掉，等于改了配置也不立即生效；现在刷新并即时应用。
    // 资源包侧只做「撤销 R125 残留」（下面），不会再写入任何轮廓材质/片元。
    CalenorSelectionOutlineInstall();
    @synchronized(sLock) {
        OutlineRefreshConfigLocked();
    }
    // R164：用户显式改轮廓配置时，顺手撤销 R125 写进资源包的 selection_box 材质覆盖（只还原/删除，不启用）。
    if (![sLegacyOverrideStatus isEqualToString:@"reverted"]) OutlineRevertLegacyVanillaOverride();
}

#pragma mark - 安装 / 卸载

void CalenorSelectionOutlineInstall(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sLock = [[NSRecursiveLock alloc] init];
        @synchronized(sLock) {
            // R34：冷启动读取已保存配置并恢复覆盖层（旧代码只安装 hook，不读配置/不启动覆盖层）。
            OutlineRefreshConfigLocked();
        }
        // R164：冷启动不碰任何资源文件（框架/文件写入只放在用户显式改配置的 NotifyConfigChanged）。
        // 若检测到 R125 遗留的材质覆盖标记，提醒：下次在设置里改一下轮廓开关/颜色即可还原。
        if ([[NSUserDefaults standardUserDefaults] boolForKey:@"calenor_outline_override_applied"]) {
            sLegacyOverrideStatus = @"pending_notify";
        }
        sInstalled = YES;
    });
}

void CalenorSelectionOutlineUninstall(void) {
    @synchronized(sLock) {
        OutlineEmergencyRestoreLocked();
        // R164：停掉 CADisplayLink 后释放覆盖层实例（旧代码只停不释放，实例常驻）。
        OutlineOverlayDispatchMain(^{
            sOverlay = nil;
        });
        sInstalled = NO;
    }
}

#pragma mark - thunk（arm64 汇编：计数 → 类身份守卫 → 尾调原函数；热路径零多余循环）
//
// 约定：
//   - x0 = this；守卫比对 *(void**)x0 与解析出的运行期 vtable；不一致仍尾调 orig，不改行为。
//   - 不写调用者保存寄存器以外的任何状态；x0–x7、d0–d7 入参原样保留，x30 保持。
//   - 原函数经 gCalenorOutlineOrig 尾调用（br，不压栈）。
//   - 单次抓帧：gOutlineCaptureArmed=0 时仅一条 cbz 跳过，不增加每帧开销；上闸后本次入口
//     把 x0–x7 / d0–d7 低 64 位写入插件 BSS（gOutlineCapture，布局见上方结构体注释），随即落闸。

__asm__(
".text\n"
".globl _CalenorOutlineThunk\n"
".align 2\n"
"_CalenorOutlineThunk:\n"
// —— 单次抓帧诊断（armed=0 跳过）——
"    adrp  x17, _gOutlineCaptureArmed@PAGE\n"
"    ldr   w16, [x17, _gOutlineCaptureArmed@PAGEOFF]\n"
"    cbz   w16, 4f\n"
"    str   wzr, [x17, _gOutlineCaptureArmed@PAGEOFF]\n"
"    adrp  x17, _gOutlineCapture@PAGE\n"
"    add   x17, x17, _gOutlineCapture@PAGEOFF\n"
"    str   x0, [x17, #0x00]\n"
"    str   x1, [x17, #0x08]\n"
"    str   x2, [x17, #0x10]\n"
"    str   x3, [x17, #0x18]\n"
"    str   x4, [x17, #0x20]\n"
"    str   x5, [x17, #0x28]\n"
"    str   x6, [x17, #0x30]\n"
"    str   x7, [x17, #0x38]\n"
"    fmov  x16, d0\n"
"    str   x16, [x17, #0x40]\n"
"    fmov  x16, d1\n"
"    str   x16, [x17, #0x48]\n"
"    fmov  x16, d2\n"
"    str   x16, [x17, #0x50]\n"
"    fmov  x16, d3\n"
"    str   x16, [x17, #0x58]\n"
"    fmov  x16, d4\n"
"    str   x16, [x17, #0x60]\n"
"    fmov  x16, d5\n"
"    str   x16, [x17, #0x68]\n"
"    fmov  x16, d6\n"
"    str   x16, [x17, #0x70]\n"
"    fmov  x16, d7\n"
"    str   x16, [x17, #0x78]\n"
"    mov   x16, #1\n"
"    str   x16, [x17, #0x80]\n"
"    ldr   x16, [x17, #0x88]\n"
"    add   x16, x16, #1\n"
"    str   x16, [x17, #0x88]\n"
"4:  adrp  x17, _gCalenorOutlineHits@PAGE\n"
"    ldr   x16, [x17, _gCalenorOutlineHits@PAGEOFF]\n"
"    add   x16, x16, #1\n"
"    str   x16, [x17, _gCalenorOutlineHits@PAGEOFF]\n"
"    adrp  x17, _gCalenorOutlineRuntimeVtable@PAGE\n"
"    ldr   x16, [x17, _gCalenorOutlineRuntimeVtable@PAGEOFF]\n"
"    cbz   x16, 2f\n"
"    ldr   x17, [x0]\n"
"    cmp   x17, x16\n"
"    b.eq  1f\n"
"    adrp  x17, _gCalenorOutlineGuardTrips@PAGE\n"
"    ldr   x16, [x17, _gCalenorOutlineGuardTrips@PAGEOFF]\n"
"    add   x16, x16, #1\n"
"    str   x16, [x17, _gCalenorOutlineGuardTrips@PAGEOFF]\n"
"1:  adrp  x16, _gCalenorOutlineOrig@PAGE\n"
"    ldr   x16, [x16, _gCalenorOutlineOrig@PAGEOFF]\n"
"    cbz   x16, 3f\n"
"    br    x16\n"
"2:  adrp  x16, _gCalenorOutlineOrig@PAGE\n"
"    ldr   x16, [x16, _gCalenorOutlineOrig@PAGEOFF]\n"
"    cbz   x16, 3f\n"
"    br    x16\n"
"3:  mov   w0, #0\n"
"    ret\n"
);


int CalenorSelectionCurrentBlock(int *outX, int *outY, int *outZ) {
    CalenorWLCamera cam; uintptr_t world = 0, client = 0;
    if (CalenorGameCameraCopyRawCamera(&cam, &world, &client) != CalenorGameCameraReady) return 0;
    simd_float3 eye = cam.cameraToWorld.columns[3].xyz;
    int bx = 0, by = 0, bz = 0;
    if (OutlineReadLiveBlockHit(world, eye, &bx, &by, &bz) != 1) return 0;
    if (outX) *outX = bx;
    if (outY) *outY = by;
    if (outZ) *outZ = bz;
    return 1;
}
