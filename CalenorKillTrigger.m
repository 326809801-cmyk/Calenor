// CalenorKillTrigger.m — R175 击杀特效真实触发（T1：目标消失 + 攻击时间窗 + 距离/朝向门控）
// 说明：受击/攻击函数偏移尚未定位；这里只做只读实体扫描（同 CalenorInvisESP 的已验证路径），
// 仅在本地玩家攻击点击后的 0.85s 窗口内以 ~8Hz 扫描，窗口结束自动停链释放，不常驻。
#import "CalenorKillTrigger.h"
#import "CalenorConfig.h"
#import "CalenorGameCamera.h"
#import "CalenorWLGeometry.h"
#import "CalenorKillFX.h"
#import <QuartzCore/QuartzCore.h>
#import <simd/simd.h>
#import <mach/mach.h>
#include <stdatomic.h>
#include <math.h>
#include <string.h>

#define KTR_MAX_TARGETS 32

#pragma mark - 只读内存辅助（与 CalenorInvisESP 同源）

static BOOL KTRReadBytes(uint64_t addr, void *out, size_t size) {
    if (!addr || !out || size == 0) return NO;
    vm_size_t copied = 0;
    kern_return_t kr = vm_read_overwrite(mach_task_self(), (vm_address_t)addr, (vm_size_t)size,
                                         (vm_address_t)out, &copied);
    return kr == KERN_SUCCESS && copied == size;
}

static uint64_t KTRReadU64(uint64_t addr) {
    if (addr < 0x1000ULL || (addr & 7ULL) != 0) return 0;
    uint64_t v = 0;
    if (!KTRReadBytes(addr, &v, sizeof(v))) return 0;
    return v;
}

static BOOL KTRReadCString(uint64_t addr, char *dst, size_t cap) {
    if (!dst || cap == 0) return NO;
    dst[0] = '\0';
    if (addr < 0x1000ULL) return NO;
    size_t maxLen = cap - 1;
    if (maxLen > 56) maxLen = 56;
    size_t off = 0;
    while (off < maxLen) {
        char chunk[8] = {0};
        size_t want = (maxLen - off) < 8 ? (maxLen - off) : 8;
        if (!KTRReadBytes(addr + off, chunk, want)) break;
        for (size_t i = 0; i < want; i++) {
            if (chunk[i] == '\0') { dst[off + i] = '\0'; return YES; }
            dst[off + i] = chunk[i];
        }
        off += want;
    }
    dst[off] = '\0';
    return off > 0;
}

static NSString *KTRClassName(uint64_t obj, uint64_t base) {
    if (!obj || (obj & 7ULL) != 0) return nil;
    uint64_t vptr = KTRReadU64(obj);
    if (!vptr) return nil;
    if (vptr < base + 0xC000000ULL || vptr >= base + 0x120000000ULL) return nil;
    uint64_t ti = KTRReadU64(vptr - 8ULL);
    if (!ti) return nil;
    uint64_t namePtr = KTRReadU64(ti + 8ULL);
    if (!namePtr) return nil;
    char buf[56];
    if (!KTRReadCString(namePtr, buf, sizeof(buf)) || buf[0] == '\0') return nil;
    return [NSString stringWithUTF8String:buf];
}

static BOOL KTRIsPlayerClassName(NSString *cn) {
    if (!cn.length) return NO;
    if ([cn containsString:@"LocalPlayer"]) return NO;
    return [cn hasSuffix:@"Player"] || [cn containsString:@"Player"];
}

static BOOL KTRReadAABB(uint64_t entity, float center[3]) {
    uint64_t boxp = KTRReadU64(entity + 0x290ULL);
    if (!boxp) return NO;
    float b[6] = {0, 0, 0, 0, 0, 0};
    if (!KTRReadBytes(boxp, b, sizeof(b))) return NO;
    for (int i = 0; i < 6; i++) {
        if (!isfinite(b[i])) return NO;
    }
    for (int i = 0; i < 3; i++) {
        if (b[i] > b[i + 3]) return NO;
        float size = b[i + 3] - b[i];
        if (!(size >= 0.0f) || size > 16.0f) return NO;
        center[i] = 0.5f * (b[i] + b[i + 3]);
    }
    return YES;
}

#pragma mark - 状态

typedef struct {
    uint64_t entity;
    float x, y, z;
} KTRTarget;

static _Atomic int gEnabled = 1;         // killfx_trigger_real，默认 YES
static _Atomic int gWindowActive = 0;
static _Atomic uint32_t gNoteCalls = 0;
static _Atomic uint32_t gScanCount = 0;
static _Atomic uint32_t gScanFail = 0;
static _Atomic uint32_t gDisappearSeen = 0;
static _Atomic uint32_t gTriggered = 0;
static _Atomic int gLastGate = 0;        // 0 无 1 时间窗外 2 距离 3 朝向 4 世界/相机未就绪 5 已触发
static _Atomic int gLastKnownCount = 0;

static KTRTarget gKnown[KTR_MAX_TARGETS];
static int gKnownCount = 0;
static CFTimeInterval gAttackTime = 0.0;
static CFTimeInterval gWindowEnd = 0.0;
static CFTimeInterval gNextScan = 0.0;
static BOOL gConsumed = NO;
static float gEye[3] = {0, 0, 0};
static float gFwd[3] = {0, 0, -1};
static uint64_t gWorld = 0, gPlayer = 0, gBase = 0;

static CADisplayLink *gLink = nil;

@interface CalenorKTRDriver : NSObject
- (void)ktrTick:(CADisplayLink *)link;
@end

static CalenorKTRDriver *gDriver = nil;
static void KTRTick(void);

@implementation CalenorKTRDriver
- (void)ktrTick:(CADisplayLink *)link {
    (void)link;
    if ([NSThread isMainThread]) KTRTick();
}
@end

static void KTRStopLink(void) {
    atomic_store_explicit(&gWindowActive, 0, memory_order_release);
    if (gLink) { [gLink invalidate]; gLink = nil; }
    gKnownCount = 0;
}

static void KTRStartLink(void) {
    if (gLink) return;
    if (!gDriver) gDriver = [CalenorKTRDriver new];
    gLink = [CADisplayLink displayLinkWithTarget:gDriver selector:@selector(ktrTick:)];
    if (@available(iOS 15.0, *)) gLink.preferredFrameRateRange = CAFrameRateRangeMake(6, 12, 8);
    else gLink.preferredFramesPerSecond = 8;
    [gLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
    atomic_store_explicit(&gWindowActive, 1, memory_order_release);
    gNextScan = 0.0;
}

#pragma mark - 实体扫描

/// 返回发现的目标数量（写入 out，最多 max 个）
static int KTRScan(uint64_t world, uint64_t player, uint64_t base, KTRTarget *out, int max) {
    atomic_fetch_add_explicit(&gScanCount, 1, memory_order_relaxed);
    if (!world || !base || !out || max <= 0) return 0;
    NSMutableDictionary<NSNumber *, NSString *> *found = [NSMutableDictionary dictionary];
    uint64_t holderVts[5] = {
        base + 0xef5d180ULL,   // ActorManager
        base + 0xef5eed0ULL,   // ActorManagerProxy
        base + 0xef5ecf0ULL,   // ClientActorManagerProxy
        base + 0xee90208ULL,   // ServerActorManagerProxy
        base + 0xebf0e18ULL    // World::WorldPlayerListTracker
    };
    NSMutableArray<NSNumber *> *holders = [NSMutableArray array];
    NSMutableSet<NSNumber *> *holderSeen = [NSMutableSet set];
    void (^addHolder)(uint64_t) = ^(uint64_t p) {
        if (!p || [holderSeen containsObject:@(p)] || holders.count >= 16) return;
        [holderSeen addObject:@(p)];
        [holders addObject:@(p)];
    };
    addHolder(world);
    NSMutableArray<NSNumber *> *l1Objs = [NSMutableArray array];
    for (uint64_t off = 0; off < 0xA00; off += 8) {
        uint64_t p = KTRReadU64(world + off);
        if (p < 0x100000000ULL || p >= 0x00007FFFFFFFFFFFULL) continue;
        uint64_t vt = KTRReadU64(p);
        if (!vt) continue;
        BOOL isHolder = NO;
        for (int i = 0; i < 5; i++) {
            if (vt == holderVts[i]) { addHolder(p); isHolder = YES; break; }
        }
        if (!isHolder && l1Objs.count < 32) [l1Objs addObject:@(p)];
    }
    for (NSNumber *on in l1Objs) {
        uint64_t obj = on.unsignedLongLongValue;
        for (uint64_t off = 0; off < 0x120; off += 8) {
            uint64_t p = KTRReadU64(obj + off);
            if (p < 0x100000000ULL || p >= 0x00007FFFFFFFFFFFULL) continue;
            uint64_t vt = KTRReadU64(p);
            if (!vt) continue;
            for (int i = 0; i < 5; i++) {
                if (vt == holderVts[i]) { addHolder(p); break; }
            }
        }
    }
    for (NSNumber *hn in holders) {
        uint64_t h = hn.unsignedLongLongValue;
        uint64_t maxOff = (h == world) ? 0xA00 : 0x320;
        for (uint64_t off = 0; off < maxOff; off += 8) {
            uint64_t p = KTRReadU64(h + off);
            if (p < 0x100000000ULL || p >= 0x00007FFFFFFFFFFFULL) continue;
            NSString *cn = KTRClassName(p, base);
            if (KTRIsPlayerClassName(cn)) { found[@(p)] = cn; }
            uint64_t e = KTRReadU64(h + off + 8);
            uint64_t cap = KTRReadU64(h + off + 16);
            if (e > p && ((e - p) % 8) == 0 && (e - p) <= 0x1000 && cap >= e && cap < 0x00007FFFFFFFFFFFULL) {
                NSUInteger n = (NSUInteger)((e - p) / 8);
                for (NSUInteger i = 0; i < n && i < 256; i++) {
                    uint64_t ep = KTRReadU64(p + (uint64_t)i * 8);
                    if (ep < 0x100000000ULL || ep >= 0x00007FFFFFFFFFFFULL) continue;
                    NSString *ecn = KTRClassName(ep, base);
                    if (KTRIsPlayerClassName(ecn)) { found[@(ep)] = ecn; }
                }
            }
        }
    }
    int cnt = 0;
    for (NSNumber *key in found) {
        uint64_t ent = key.unsignedLongLongValue;
        if (ent == player) continue;
        if (cnt >= max) break;
        float c[3];
        if (!KTRReadAABB(ent, c)) continue;
        out[cnt].entity = ent;
        out[cnt].x = c[0]; out[cnt].y = c[1]; out[cnt].z = c[2];
        cnt++;
    }
    atomic_store_explicit(&gLastKnownCount, cnt, memory_order_relaxed);
    return cnt;
}

#pragma mark - 主线程检测

static void KTRTick(void) {
    CFTimeInterval now = CACurrentMediaTime();
    if (!atomic_load_explicit(&gEnabled, memory_order_relaxed) || gKnownCount < 0) {
        KTRStopLink();
        return;
    }
    if (now > gWindowEnd + 0.15) {
        KTRStopLink();
        return;
    }
    if (now < gNextScan) return;
    gNextScan = now + 0.12;

    KTRTarget cur[KTR_MAX_TARGETS];
    int n = KTRScan(gWorld, gPlayer, gBase, cur, KTR_MAX_TARGETS);
    if (n <= 0 && gKnownCount > 0) atomic_fetch_add_explicit(&gScanFail, 1, memory_order_relaxed);

    // 1) 已知目标消失检测（只处理在本次扫描里不再出现的目标）
    if (!gConsumed && now - gAttackTime <= 0.85) {
        for (int i = 0; i < gKnownCount; i++) {
            BOOL still = NO;
            for (int j = 0; j < n; j++) {
                if (cur[j].entity == gKnown[i].entity) { still = YES; break; }
            }
            if (still) continue;
            atomic_fetch_add_explicit(&gDisappearSeen, 1, memory_order_relaxed);
            float dx = gKnown[i].x - gEye[0];
            float dy = gKnown[i].y - gEye[1];
            float dz = gKnown[i].z - gEye[2];
            float dist = sqrtf(dx * dx + dy * dy + dz * dz);
            if (dist > 14.0f || dist < 0.4f) { atomic_store(&gLastGate, 2); continue; }
            float inv = 1.0f / (dist > 0.0001f ? dist : 1.0f);
            float dot = gFwd[0] * dx * inv + gFwd[1] * dy * inv + gFwd[2] * dz * inv;
            if (dot < 0.1f) { atomic_store(&gLastGate, 3); continue; }
            CalenorKillFXTrigger(gKnown[i].x, gKnown[i].y + 1.0f, gKnown[i].z);
            gConsumed = YES;
            atomic_store(&gLastGate, 5);
            atomic_fetch_add_explicit(&gTriggered, 1, memory_order_relaxed);
            break;
        }
    }

    // 2) 用本次扫描结果替换候选集合
    gKnownCount = n > KTR_MAX_TARGETS ? KTR_MAX_TARGETS : n;
    for (int i = 0; i < gKnownCount; i++) gKnown[i] = cur[i];
}

#pragma mark - API

void CalenorKillTriggerRefreshConfig(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ CalenorKillTriggerRefreshConfig(); });
        return;
    }
    BOOL on = [[CalenorConfig shared] boolForKey:@"killfx_trigger_real" default:YES];
    BOOL was = atomic_exchange_explicit(&gEnabled, on ? 1 : 0, memory_order_release) != 0;
    if (!on && was) KTRStopLink();
}

void CalenorKillTriggerNoteAttack(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ CalenorKillTriggerNoteAttack(); });
        return;
    }
    atomic_fetch_add_explicit(&gNoteCalls, 1, memory_order_relaxed);
    if (!atomic_load_explicit(&gEnabled, memory_order_relaxed)) return;
    // killfx 总开关未开时不扫描（零额外开销）
    if (![[CalenorConfig shared] boolForKey:@"killfx_on" default:NO]) return;

    CalenorWLCamera cam; CalenorGameCameraFrame fr;
    memset(&cam, 0, sizeof(cam)); memset(&fr, 0, sizeof(fr));
    uint64_t base = (uint64_t)CalenorGameCameraImageBase();
    if (CalenorGameCameraCopyRawFrame(&cam, &fr) != CalenorGameCameraReady ||
        fr.world == 0 || fr.player == 0 || base == 0 || !CalenorWLIsValidCamera(cam)) {
        atomic_store(&gLastGate, 4);
        return;
    }
    simd_float3 e = cam.cameraToWorld.columns[3].xyz;
    simd_float3 f = -cam.cameraToWorld.columns[2].xyz;
    gEye[0] = e.x; gEye[1] = e.y; gEye[2] = e.z;
    gFwd[0] = f.x; gFwd[1] = f.y; gFwd[2] = f.z;
    gWorld = (uint64_t)fr.world;
    gPlayer = (uint64_t)fr.player;
    gBase = base;
    gAttackTime = CACurrentMediaTime();
    gWindowEnd = gAttackTime + 0.85;
    gConsumed = NO;
    atomic_store(&gLastGate, 0);

    gKnownCount = KTRScan(gWorld, gPlayer, gBase, gKnown, KTR_MAX_TARGETS);
    if (gKnownCount <= 0) { atomic_store(&gLastGate, 4); return; }
    KTRStartLink();
}

void CalenorKillTriggerStop(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ CalenorKillTriggerStop(); });
        return;
    }
    KTRStopLink();
}

NSString *CalenorKillTriggerStatusReport(void) {
    return [NSString stringWithFormat:@"击杀归属触发: 开关%@ 窗口%@ 攻击%u 扫描%u 消失%u 触发%u 候选%d 门控%d",
            atomic_load(&gEnabled) ? @"开" : @"关",
            atomic_load(&gWindowActive) ? @"中" : @"停",
            atomic_load(&gNoteCalls), atomic_load(&gScanCount),
            atomic_load(&gDisappearSeen), atomic_load(&gTriggered),
            atomic_load(&gLastKnownCount), atomic_load(&gLastGate)];
}

void CalenorKillTriggerResetDiagnostics(void) {
    atomic_store(&gNoteCalls, 0);
    atomic_store(&gScanCount, 0);
    atomic_store(&gScanFail, 0);
    atomic_store(&gDisappearSeen, 0);
    atomic_store(&gTriggered, 0);
    atomic_store(&gLastGate, 0);
}
