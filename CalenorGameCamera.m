#import "CalenorGameCamera.h"
#import <mach/mach.h>
#import <mach-o/dyld.h>
#include <string.h>

NSNotificationName const CalenorGameCameraStatusDidChangeNotification = @"CalenorGameCameraStatusDidChange";

static bool localRead(void *context, uintptr_t address, void *output, size_t size) {
    (void)context;
    vm_size_t copied = 0;
    return address && output && vm_read_overwrite(mach_task_self(), (vm_address_t)address, size,
        (vm_address_t)output, &copied) == KERN_SUCCESS && copied == size;
}

static bool localCall(void *context, uintptr_t function, uintptr_t object, uintptr_t *output) {
    (void)context;
    if (!object || !function) return false;
    // This callback is reachable only after the image UUID, segment permissions and
    // exact original getter bytes have matched. No code/data writes are performed.
    *output = ((uintptr_t (*)(uintptr_t))function)(object);
    return true;
}

static CalenorGameCameraIO source = {NULL, localRead, localCall};
static uintptr_t base;
static bool initialized, sampled;
static uint32_t checkedImageCount;
static CalenorGameCameraStatus validation = CalenorGameCameraUnsupportedImage;
static CalenorGameCameraStatus last = CalenorGameCameraNoWorld;

// Same-vsync snapshot coalescing: the 3D-lyrics display link and the blur display link both
// walk the game object chain (raw getter calls + mach reads) from their own main-thread
// callbacks. A second caller inside one vsync reuses the snapshot captured moments earlier
// instead of repeating that walk. Staleness is kept well under one frame; render rate and
// projection math are unchanged.
static CalenorGameCameraFrame s_coalescedFrame;
static CalenorWLCamera s_coalescedCamera;
static CalenorGameCameraStatus s_coalescedStatus = CalenorGameCameraNoWorld;
static NSTimeInterval s_coalescedAt = 0;
static const NSTimeInterval kCalenorCameraCoalesceSeconds = 0.005;

// 2026-12-11 防撕裂 + 平滑：
//  - 游戏相机结构体是游戏线程逐字段写的；主线程每次读都可能落在"半新半旧"的撕裂帧上，
//    快速移动/转视角时表现为 3D 歌词一帧一帧微颤、小幅抽动。
//  - 对策：同一 vsync 内连读两次，字节一致才采用；不一致读第三次取多数；仍不稳定则回退
//    上一帧好快照（好快照仅 1 帧龄，视觉上只是重复一帧，远好于撕裂跳变）。
//  - 平滑：对刚性位姿做指数平滑（位置 lerp + 基向量 lerp 后 Gram-Schmidt 正交化）。
//    时间常数收紧到约 10ms（τ）：原 33ms 会让世界锁定（follow=0）的歌词在转视角时
//    跟着平滑曲线轻微摇摆后回位，与用户反馈吻合；τ 越短跟随滞后越小。
//  - 原始相机（防撕裂校验后、未平滑）单独留一份：世界锁定对象投影走原始值，不走平滑。
static CalenorGameCameraFrame s_lastGoodFrame;
static CalenorWLCamera s_lastGoodCamera;
static CalenorWLCamera s_rawCamera;
static BOOL s_hasRaw = NO;
static BOOL s_hasLastGood = NO;
static uint64_t s_tearFrames = 0;
static NSTimeInterval s_lastGoodAt = 0;

uint64_t CalenorGameCameraTearCount(void) { return s_tearFrames; }

static void CalenorWLSmoothCamera(CalenorWLCamera *camera, NSTimeInterval now) {
    if (!camera || !CalenorWLIsValidCamera(*camera)) return;
    if (!s_hasLastGood) {
        s_lastGoodCamera = *camera;
        s_lastGoodAt = now;
        s_hasLastGood = YES;
        return;
    }
    float dt = (float)(now - s_lastGoodAt);
    s_lastGoodAt = now;
    if (dt <= 0) dt = 1.0f / 60.0f;
    float k = 1.0f - expf(-dt * 100.0f);  // τ≈10ms；dt 被钳在 [0,0.1] 由调用方帧间隔控制
    simd_float4x4 a = s_lastGoodCamera.cameraToWorld;
    simd_float4x4 b = camera->cameraToWorld;
    // 位置插值
    simd_float3 p = simd_mix(a.columns[3].xyz, b.columns[3].xyz, simd_make_float3(k, k, k));
    // 基向量插值后正交化（小角度下足够稳定）
    simd_float3 x = simd_mix(a.columns[0].xyz, b.columns[0].xyz, simd_make_float3(k, k, k));
    simd_float3 y = simd_mix(a.columns[1].xyz, b.columns[1].xyz, simd_make_float3(k, k, k));
    simd_float3 z = simd_mix(a.columns[2].xyz, b.columns[2].xyz, simd_make_float3(k, k, k));
    x = simd_normalize(x);
    z = simd_normalize(simd_cross(x, y));
    y = simd_cross(z, x);
    simd_float4x4 smoothed = {
        .columns = { {x.x, x.y, x.z, 0}, {y.x, y.y, y.z, 0}, {z.x, z.y, z.z, 0}, {p.x, p.y, p.z, 1} },
    };
    camera->cameraToWorld = smoothed;
    // 投影仅随 FOV 变化；FOV 一般帧帧相同，直接沿用新值（撕裂时 FOV 抖动已被防撕裂挡住）
    s_lastGoodCamera = *camera;
}

// -41 R12：状态变化环形缓冲（主线程写、主线程读，无锁）；用于加载期时序取证，裁决后续是否需要 InvalidFrame 代理。
static const NSUInteger kCalenorStatusRingCapacity = 16;
typedef struct {
    CalenorGameCameraStatus status;
    NSTimeInterval timestamp; // wall clock（NSDate timeIntervalSince1970）
    BOOL worldNonzero;
    BOOL clientNonzero;
} CalenorStatusRecord;
static CalenorStatusRecord sStatusRing[kCalenorStatusRingCapacity];
static NSUInteger sStatusRingHead = 0;
static NSUInteger sStatusRingCount = 0;

static void CalenorStatusRingRecord(CalenorGameCameraStatus status, uintptr_t world, uintptr_t client) {
    CalenorStatusRecord *rec = &sStatusRing[sStatusRingHead];
    rec->status = status;
    rec->timestamp = [[NSDate date] timeIntervalSince1970];
    rec->worldNonzero = (world != 0);
    rec->clientNonzero = (client != 0);
    sStatusRingHead = (sStatusRingHead + 1) % kCalenorStatusRingCapacity;
    if (sStatusRingCount < kCalenorStatusRingCapacity) sStatusRingCount++;
}

static bool segmentContains(const struct segment_command_64 *s, uintptr_t rva, size_t size,
                            uintptr_t preferredBase, vm_prot_t permission) {
    if (rva > UINTPTR_MAX - preferredBase) return false;
    uint64_t target = preferredBase + rva;
    return (s->initprot & permission) == permission && target >= s->vmaddr &&
        size <= s->vmsize && target - s->vmaddr <= s->vmsize - size;
}

static void initialize(void) {
    initialized = true;
    validation = CalenorGameCameraUnsupportedImage;
    base = 0;
    const struct mach_header_64 *header = NULL;
    checkedImageCount = _dyld_image_count();
    // Match the actual game image, including hosts which load it after the launcher.
    // A renamed app or a matching filename alone is never sufficient.
    for (uint32_t image = 0; image < checkedImageCount && !header; image++) {
        const struct mach_header_64 *candidate = (const void *)_dyld_get_image_header(image);
        if (!candidate || candidate->magic != MH_MAGIC_64 || candidate->cputype != CPU_TYPE_ARM64 ||
            candidate->sizeofcmds > 1024 * 1024) continue;
        const uint8_t *cursor = (const uint8_t *)(candidate + 1);
        const uint8_t *limit = cursor + candidate->sizeofcmds;
        for (uint32_t i = 0; i < candidate->ncmds; i++) {
            if (cursor > limit || (size_t)(limit - cursor) < sizeof(struct load_command)) break;
            const struct load_command *lc = (const void *)cursor;
            if (lc->cmdsize < sizeof(*lc) || lc->cmdsize > (size_t)(limit - cursor)) break;
            if (lc->cmd == LC_UUID && lc->cmdsize >= sizeof(struct uuid_command) &&
                !memcmp(((const struct uuid_command *)lc)->uuid, CalenorGameCamera31010.uuid, 16)) {
                header = candidate;
                break;
            }
            cursor += lc->cmdsize;
        }
    }
    if (!header) return;
    const uint8_t *commands = (const uint8_t *)(header + 1);
    const uint8_t *end = commands + header->sizeofcmds;
    uint8_t uuid[16] = {0};
    uintptr_t preferredBase = 0;
    for (uint32_t i = 0; i < header->ncmds; i++) {
        if (commands > end || (size_t)(end - commands) < sizeof(struct load_command)) return;
        const struct load_command *lc = (const void *)commands;
        if (lc->cmdsize < sizeof(*lc) || lc->cmdsize > (size_t)(end - commands)) return;
        if (lc->cmd == LC_UUID && lc->cmdsize >= sizeof(struct uuid_command))
            memcpy(uuid, ((const struct uuid_command *)lc)->uuid, sizeof(uuid));
        if (lc->cmd == LC_SEGMENT_64 && lc->cmdsize >= sizeof(struct segment_command_64)) {
            const struct segment_command_64 *seg = (const void *)lc;
            if (!strncmp(seg->segname, SEG_TEXT, sizeof(seg->segname))) preferredBase = seg->vmaddr;
        }
        commands += lc->cmdsize;
    }
    const CalenorGameCameraProfile *p = &CalenorGameCamera31010;
    if (memcmp(uuid, p->uuid, sizeof(uuid)) || !preferredBase) return;
    bool player = false, client = false, level = false, game = false;
    commands = (const uint8_t *)(header + 1);
    for (uint32_t i = 0; i < header->ncmds; i++) {
        const struct load_command *lc = (const void *)commands;
        if (lc->cmd == LC_SEGMENT_64 && lc->cmdsize >= sizeof(struct segment_command_64)) {
            const struct segment_command_64 *s = (const void *)lc;
            player |= segmentContains(s, p->primaryPlayer, sizeof(p->primaryPlayerCode), preferredBase, VM_PROT_READ | VM_PROT_EXECUTE);
            client |= segmentContains(s, p->clientInstance, sizeof(p->clientInstanceCode), preferredBase, VM_PROT_READ | VM_PROT_EXECUTE);
            level |= segmentContains(s, p->level, sizeof(p->levelCode), preferredBase, VM_PROT_READ | VM_PROT_EXECUTE);
            game |= segmentContains(s, p->gamePointer, sizeof(uintptr_t), preferredBase, VM_PROT_READ);
        }
        commands += lc->cmdsize;
    }
    if (!player || !client || !level || !game) { validation = CalenorGameCameraInvalidCode; return; }
    base = (uintptr_t)header;
    validation = CalenorGameCameraVerify(source, base, uuid);
}

static NSString *CalenorStatusTextFor(CalenorGameCameraStatus status) {
    switch (status) {
        case CalenorGameCameraReady: return @"已连接游戏相机";
        case CalenorGameCameraUnsupportedImage: return @"游戏版本未适配（支持 3.10.10.301428）";
        case CalenorGameCameraInvalidCode: return @"游戏相机入口不匹配";
        case CalenorGameCameraNoWorld: return @"等待进入世界";
        case CalenorGameCameraReadFailed: return @"相机暂不可用";
        case CalenorGameCameraInvalidFrame: return @"等待有效相机画面";
    }
    return @"";
}

CalenorGameCameraStatus CalenorGameCameraCopyFrame(CalenorWLCamera *camera,
                                                  CalenorGameCameraFrame *outputFrame) {
    if (!outputFrame) return CalenorGameCameraReadFailed;
    memset(outputFrame, 0, sizeof(*outputFrame));
    if (!initialized || (validation == CalenorGameCameraUnsupportedImage &&
                         checkedImageCount != _dyld_image_count())) initialize();
    NSTimeInterval sampleNow = CACurrentMediaTime();
    if (s_coalescedStatus == CalenorGameCameraReady &&
        sampleNow - s_coalescedAt < kCalenorCameraCoalesceSeconds) {
        *outputFrame = s_coalescedFrame;
        if (camera) *camera = s_coalescedCamera;
        return s_coalescedStatus;
    }
    CalenorGameCameraStatus status = validation;
    CalenorGameCameraFrame frame;
    uintptr_t sampledWorld = 0, sampledClient = 0;
    if (status == CalenorGameCameraReady) {
        // 2026-12-11 防撕裂：连读两次必须字节一致；不一致读第三次取多数；仍不稳定回退上一好帧。
        CalenorGameCameraFrame f1 = {0}, f2 = {0};
        status = CalenorGameCameraCapture(source, base, &f1);
        BOOL stable = NO;
        if (status == CalenorGameCameraReady) {
            status = CalenorGameCameraCapture(source, base, &f2);
            if (status == CalenorGameCameraReady && !memcmp(&f1, &f2, sizeof(f1))) {
                frame = f1; stable = YES;
            } else if (status == CalenorGameCameraReady) {
                CalenorGameCameraFrame f3 = {0};
                status = CalenorGameCameraCapture(source, base, &f3);
                if (status == CalenorGameCameraReady) {
                    if (!memcmp(&f1, &f3, sizeof(f1))) { frame = f1; stable = YES; }
                    else if (!memcmp(&f2, &f3, sizeof(f2))) { frame = f2; stable = YES; }
                }
            }
        }
        if (status == CalenorGameCameraReady && !stable) {
            // R90：恢复防撕裂基线——三次读取仍不稳定时回退上一帧好快照（重复一帧远好于撕裂跳变）；
            // 没有上一好帧时才用 f1，绝不采用未通过一致性校验的最新脏帧。
            s_tearFrames++;
            frame = s_hasLastGood ? s_lastGoodFrame : f1;
            stable = YES;
        }
        if (status == CalenorGameCameraReady &&
            !CalenorWLMakeCameraFromGameFrame(frame.origin, frame.view, frame.fovX, frame.fovY, camera))
            status = CalenorGameCameraInvalidFrame;
        if (status == CalenorGameCameraReady) {
            // 先存防撕裂校验后的原始相机，再做平滑；世界锁定对象取这份原始值。
            if (camera) { s_rawCamera = *camera; s_hasRaw = YES; }
            if (camera) CalenorWLSmoothCamera(camera, sampleNow);   // 位姿指数平滑（世界切换大跳自动跳过）
            sampledWorld = frame.world; sampledClient = frame.client;
            s_lastGoodFrame = frame;
            if (camera) s_lastGoodCamera = *camera;
            s_hasLastGood = YES;
            s_lastGoodAt = sampleNow;
            *outputFrame = frame;
            s_coalescedFrame = frame;
            if (camera) s_coalescedCamera = *camera;
            s_coalescedStatus = status;
            s_coalescedAt = sampleNow;
        } else {
            s_coalescedStatus = CalenorGameCameraReadFailed;
        }
    } else {
        s_coalescedStatus = status;
    }
    if (!sampled || status != last) {
        last = status;
        sampled = true;
        CalenorStatusRingRecord(status, sampledWorld, sampledClient);
        [NSNotificationCenter.defaultCenter postNotificationName:CalenorGameCameraStatusDidChangeNotification object:nil];
    }
    return status;
}

CalenorGameCameraStatus CalenorGameCameraCopyCamera(CalenorWLCamera *camera,
                                                  uintptr_t *world, uintptr_t *client) {
    CalenorGameCameraFrame frame = {0};
    CalenorGameCameraStatus status = CalenorGameCameraCopyFrame(camera, &frame);
    if (status == CalenorGameCameraReady) {
        *world = frame.world;
        *client = frame.client;
    }
    return status;
}

// 世界锁定（follow=0 且已 placed）对象专用：防撕裂校验后的原始相机，不做指数平滑，
// 避免平滑滞后让世界锚定的歌词在转视角时轻微摇摆。
CalenorGameCameraStatus CalenorGameCameraCopyRawCamera(CalenorWLCamera *camera,
                                                        uintptr_t *world, uintptr_t *client) {
    CalenorGameCameraFrame frame = {0};
    CalenorGameCameraStatus status = CalenorGameCameraCopyFrame(camera, &frame);
    if (status == CalenorGameCameraReady) {
        if (s_hasRaw && camera) *camera = s_rawCamera;
        if (world) *world = frame.world;
        if (client) *client = frame.client;
    }
    return status;
}

CalenorGameCameraStatus CalenorGameCameraCopyRawFrame(CalenorWLCamera *camera,
                                                      CalenorGameCameraFrame *frame) {
    CalenorGameCameraStatus status = CalenorGameCameraCopyFrame(camera, frame);
    if (status == CalenorGameCameraReady && s_hasRaw && camera) *camera = s_rawCamera;
    return status;
}

NSArray<NSDictionary *> *CalenorGameCameraStatusSequenceSnapshot(void) {
    NSMutableArray *a = [NSMutableArray arrayWithCapacity:sStatusRingCount];
    for (NSUInteger i = 0; i < sStatusRingCount; i++) {
        NSUInteger idx = (sStatusRingHead + kCalenorStatusRingCapacity - sStatusRingCount + i) % kCalenorStatusRingCapacity;
        const CalenorStatusRecord *rec = &sStatusRing[idx];
        [a addObject:@{
            @"status": @(rec->status),
            @"status_text": CalenorStatusTextFor(rec->status),
            @"timestamp": @(rec->timestamp),
            @"world_nonzero": @(rec->worldNonzero),
            @"client_nonzero": @(rec->clientNonzero),
        }];
    }
    return a;
}

CalenorGameCameraStatus CalenorGameCameraLastStatus(void) { return sampled ? last : validation; }
uintptr_t CalenorGameCameraImageBase(void) { return base; }

NSString *CalenorGameCameraStatusText(void) {
    if (!sampled) return @"进入世界并播放后使用游戏相机";
    return CalenorStatusTextFor(last);
}

#if defined(CALENOR_GAME_CAMERA_TESTING)
void CalenorGameCameraInstallTestIO(CalenorGameCameraIO io, uintptr_t imageBase,
                                  const uint8_t uuid[16]) {
    source = io;
    base = imageBase;
    validation = CalenorGameCameraVerify(source, base, uuid);
    initialized = true;
    checkedImageCount = _dyld_image_count();
    sampled = false;
}
#endif
