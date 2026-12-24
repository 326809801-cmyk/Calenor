// CalenorKillFX.m — R161 PvP 击杀特效
// 规则：只有本地玩家最后一击击杀其他玩家才触发；总开关默认关；只在本地屏幕/本地音频表现。
// 样式：0=蓝色星爆（蓝色客户端死亡爆炸外观）、1=钻石剑天降（真 3D 体素剑竖直砸下插地）、2=原版闪电（纯白+雷声）。
// 渲染：主线程 60Hz 更新状态并发布快照，渲染线程在 presentFramebuffer 钩子里直接写入口 FBO（世界坐标、深度测试、低开销）。
#import "CalenorKillFX.h"
#import "CalenorConfig.h"
#import "CalenorGameCamera.h"
#import "CalenorWLGeometry.h"
#import "MGGLESBlur.h"
#import "CalenorKillFXOverlay.h"
#import "CalenorSelectionOutline.h"
#import <AVFoundation/AVFoundation.h>
#import <OpenGLES/ES3/gl.h>
#import <OpenGLES/ES3/glext.h>
#import <OpenGLES/EAGL.h>
#import <QuartzCore/QuartzCore.h>
#import <simd/simd.h>
#include <stdatomic.h>
#include <math.h>
#include <string.h>
#include <stdlib.h>
#define INCBIN_SILENCE_BITCODE_WARNING
#import "incbin.h"

INCBIN(kfxThunder, "Calenor_resources/CalenorSfx/thunder.wav");

#define KFX_MAX_PARTICLES 320
#define KFX_MAX_VERTS     8192
#define KFX_STYLE_STAR    0
#define KFX_STYLE_SWORD   1
#define KFX_STYLE_LIGHT   2

#pragma mark - 数据结构

typedef struct {
    float x, y, z;
    float vx, vy, vz;
    float size;
    float life, maxlife;
    float r, g, b, a;
    float gravity, drag;
    float kind; // 1=soft glow, 2=diamond shard
} KFXLiveParticle;

typedef struct {
    float x, y, z, size;
    float r, g, b, a;
    float kind;
} KFXSnapParticle;

typedef struct {
    int active;
    int style;
    float elapsed, duration;
    float flashAlpha;
    float targetX, targetY, targetZ;
    float ringRadius, ringAlpha;
    float lightningStrength;
    float seedf;
    int flicker;
    simd_float4x4 viewProj;
    simd_float4x4 swordMVP;
    float eye[3];
    float camRight[3], camUp[3];
    float color[3];
    int particleCount;
    KFXSnapParticle particles[KFX_MAX_PARTICLES];
} KFXSnapshot;

typedef struct {
    float x, y, z;
    float r, g, b, a;
    float u, v;
    float kind;
} KFXVertex;

#pragma mark - 状态

static _Atomic int gActive = 0;
static _Atomic int gEnabledCfg = 0;
static _Atomic uint32_t gSeq = 0;
static KFXSnapshot gSnap;

static CADisplayLink *gLink = nil;
static CFTimeInterval gStartTime = 0.0, gLastTick = 0.0, gImpactTime = 0.72;
static int gStyle = KFX_STYLE_STAR;
static float gTargetX = 0, gTargetY = 0, gTargetZ = 0;
static float gDuration = 1.2f;
static float gElapsed = 0.0f;
static float gFlashAlpha = 0.0f;
static float gRingRadius = 0.0f, gRingAlpha = 0.0f;
static float gLightningStrength = 0.0f;
static float gSwordTipY = 0.0f;
static BOOL gSpawnedImpact = NO;
static float gColor[3] = {1, 1, 1};
static BOOL gSoundOn = YES;
static KFXLiveParticle gLive[KFX_MAX_PARTICLES];
static int gLiveCount = 0;
static AVAudioPlayer *gThunderPlayer = nil;
static BOOL gAudioBootstrapped = NO;
static int gLastStyle = -1;
static _Atomic int gLastTestResult = -1; // -1=未试 0=失败 1=成功
static _Atomic int gTestFailReason = 0;  // 1=未进世界 2=相机 3=未装钩子
static _Atomic uint32_t gTriggerCount = 0;
static _Atomic uint32_t gRenderCalls = 0;   // 进入 Render 且通过快照检查
static _Atomic uint32_t gDrawCalls = 0;    // 实际 glDrawArrays 次数
static _Atomic uint32_t gVertexCount = 0;  // 最近一次提交的顶点数
static _Atomic int gLastGLStatus = 0;      // 0=正常 1=建GL失败 2=绘制有GL错误 3=无深度仍画
static _Atomic int gLastRenderEntry = -999;
static _Atomic int gHookInstalled = 0;
static _Atomic int gLastRenderW = 0;
static _Atomic int gLastRenderH = 0;

// 渲染线程 GL 资源
static _Atomic int gGLReady = 0;
static GLuint gProg = 0, gVBODyn = 0, gVBOSword = 0, gVAO = 0;
static GLint gU_MVP = -1, gU_Clip = -1, gU_Alpha = -1, gU_ReversedZ = -1, gU_Tint = -1;
static KFXVertex *gDynVerts = NULL;
static KFXVertex *gSwordVerts = NULL;
static int gSwordVertCount = 0;

@interface CalenorKillFXDriver : NSObject
- (void)tick:(CADisplayLink *)link;
@end
static CalenorKillFXDriver *gDriver = nil;

static void KFXUpdateAndPublish(float dt);
static void KFXStopInternal(void);
static void KFXStopAudio(void);

#pragma mark - 工具

static inline float KFXClamp(float x, float lo, float hi) { return x < lo ? lo : (x > hi ? hi : x); }
static inline float KFXSmooth(float a, float b, float x) {
    float d = b - a; if (fabsf(d) < 1e-6f) return x >= b ? 1.0f : 0.0f;
    float t = KFXClamp((x - a) / d, 0.0f, 1.0f);
    return t * t * (3.0f - 2.0f * t);
}
static inline float KFXRand01(void) { return (float)arc4random_uniform(1000001u) / 1000000.0f; }
static inline float KFXHash01(uint32_t x) {
    x ^= x >> 16; x *= 0x7feb352du; x ^= x >> 15; x *= 0x846ca68bu; x ^= x >> 16;
    return (float)(x & 0xFFFFFFu) / 16777215.0f;
}
static simd_float4x4 KFXViewProj(CalenorWLCamera cam) {
    simd_float3 r = cam.cameraToWorld.columns[0].xyz;
    simd_float3 u = cam.cameraToWorld.columns[1].xyz;
    simd_float3 b = cam.cameraToWorld.columns[2].xyz;
    simd_float3 e = cam.cameraToWorld.columns[3].xyz;
    simd_float4x4 inv;
    inv.columns[0] = simd_make_float4(r.x, u.x, b.x, 0.0f);
    inv.columns[1] = simd_make_float4(r.y, u.y, b.y, 0.0f);
    inv.columns[2] = simd_make_float4(r.z, u.z, b.z, 0.0f);
    inv.columns[3] = simd_make_float4(-simd_dot(r, e), -simd_dot(u, e), -simd_dot(b, e), 1.0f);
    return simd_mul(cam.projection, inv);
}

static void KFXStopAudio(void);
static void KFXReadColor(void) {
    CalenorConfig *cfg = [CalenorConfig shared];
    NSString *hex = [cfg objectForKey:@"killfx_color" default:@"auto"];
    if (![hex isKindOfClass:NSString.class]) hex = @"auto";
    hex = hex.uppercaseString;
    float r = 1, g = 1, b = 1;
    if (![hex isEqualToString:@"AUTO"] && hex.length == 6) {
        unsigned int v = 0xFFFFFF;
        NSScanner *sc = [NSScanner scannerWithString:hex];
        if ([sc scanHexInt:&v]) {
            r = (float)((v >> 16) & 0xFF) / 255.0f;
            g = (float)((v >> 8) & 0xFF) / 255.0f;
            b = (float)(v & 0xFF) / 255.0f;
        }
    } else {
        if (gStyle == KFX_STYLE_STAR) { r = 0.36f; g = 0.72f; b = 1.0f; }
        else { r = 1.0f; g = 1.0f; b = 1.0f; }
    }
    if (gStyle == KFX_STYLE_LIGHT) { r = 1.0f; g = 1.0f; b = 1.0f; } // 闪电始终纯白
    gColor[0] = r; gColor[1] = g; gColor[2] = b;
    gEnabledCfg = [cfg boolForKey:@"killfx_on" default:NO] ? 1 : 0;
    gSoundOn = [cfg boolForKey:@"killfx_sound" default:YES];
    if (!gSoundOn) KFXStopAudio();
}

static void KFXPlayThunder(void) {
    if (!gSoundOn) return;
    if (!gAudioBootstrapped) {
        gAudioBootstrapped = YES;
        if (gkfxThunderSize > 0) {
            NSData *d = [NSData dataWithBytesNoCopy:(void *)gkfxThunderData length:gkfxThunderSize freeWhenDone:NO];
            gThunderPlayer = [[AVAudioPlayer alloc] initWithData:d error:NULL];
            gThunderPlayer.volume = 0.9f;
            gThunderPlayer.numberOfLoops = 0;
            [gThunderPlayer prepareToPlay];
        }
    }
    if (gThunderPlayer) { [gThunderPlayer setCurrentTime:0]; [gThunderPlayer play]; }
}
static void KFXStopAudio(void) {
    if (gThunderPlayer) { [gThunderPlayer stop]; [gThunderPlayer setCurrentTime:0]; }
}

#pragma mark - 快照发布

static void KFXPublish(const KFXSnapshot *s) {
    uint32_t q = atomic_load_explicit(&gSeq, memory_order_relaxed);
    atomic_store_explicit(&gSeq, q | 1u, memory_order_release);
    if (s) gSnap = *s; else memset(&gSnap, 0, sizeof(gSnap));
    atomic_store_explicit(&gSeq, (q | 1u) + 1u, memory_order_release);
}
static BOOL KFXReadSnapshot(KFXSnapshot *out) {
    for (int i = 0; i < 4; i++) {
        uint32_t a = atomic_load_explicit(&gSeq, memory_order_acquire);
        if (a & 1u) continue;
        *out = gSnap;
        atomic_thread_fence(memory_order_acquire);
        if (a == atomic_load_explicit(&gSeq, memory_order_acquire)) return YES;
    }
    return NO;
}

#pragma mark - 粒子

static void KFXSpawnParticle(float x, float y, float z, float vx, float vy, float vz,
                             float size, float life, float r, float g, float b, float a,
                             float gravity, float drag, float kind) {
    if (gLiveCount >= KFX_MAX_PARTICLES) return;
    KFXLiveParticle *p = &gLive[gLiveCount++];
    p->x = x; p->y = y; p->z = z; p->vx = vx; p->vy = vy; p->vz = vz;
    p->size = size; p->life = life; p->maxlife = life;
    p->r = r; p->g = g; p->b = b; p->a = a;
    p->gravity = gravity; p->drag = drag; p->kind = kind;
}

static void KFXSpawnStarBurst(float x, float y, float z) {
    int n = 190; // 蓝色星爆默认中档：少于原版 300，避免满屏
    for (int i = 0; i < n; i++) {
        float ang = KFXRand01() * 6.2831853f;
        float up = KFXRand01();
        float sp = 1.6f + KFXRand01() * 5.2f;
        float vx = cosf(ang) * sp;
        float vz = sinf(ang) * sp;
        float vy = (up - 0.32f) * sp * 0.85f;
        float life = 1.8f + KFXRand01() * 1.5f;
        float sz = 0.22f + KFXRand01() * 0.45f;
        float bright = 0.65f + KFXRand01() * 0.35f;
        float r = gColor[0] * (0.72f + 0.28f * bright);
        float g = gColor[1] * (0.72f + 0.28f * bright);
        float b = gColor[2] * (0.72f + 0.28f * bright);
        KFXSpawnParticle(x + (KFXRand01()-0.5f)*1.2f, y + 0.6f + KFXRand01()*1.4f, z + (KFXRand01()-0.5f)*1.2f,
                         vx, vy, vz, sz, life, r, g, b, 0.95f, -1.1f, 0.965f, 1.0f);
    }
}

static void KFXSpawnSwordBurst(float x, float y, float z) {
    for (int i = 0; i < 58; i++) {
        float ang = KFXRand01() * 6.2831853f;
        float sp = 2.2f + KFXRand01() * 5.6f;
        float life = 0.85f + KFXRand01() * 0.9f;
        float sz = 0.10f + KFXRand01() * 0.22f;
        float w = 0.72f + KFXRand01() * 0.28f;
        KFXSpawnParticle(x + (KFXRand01()-0.5f)*0.7f, y + 0.35f + KFXRand01()*0.9f, z + (KFXRand01()-0.5f)*0.7f,
                         cosf(ang)*sp, 1.2f + KFXRand01()*3.8f, sinf(ang)*sp,
                         sz, life, (0.55f + 0.35f * gColor[0]) * w, (0.65f + 0.35f * gColor[1]) * w, (0.70f + 0.30f * gColor[2]) * w, 1.0f, -7.0f, 0.97f, 2.0f);
    }
    for (int i = 0; i < 78; i++) {
        float ang = KFXRand01() * 6.2831853f;
        float sp = 2.0f + KFXRand01() * 6.8f;
        float life = 0.45f + KFXRand01() * 0.8f;
        float sz = 0.06f + KFXRand01() * 0.14f;
        KFXSpawnParticle(x + (KFXRand01()-0.5f)*0.6f, y + 0.25f + KFXRand01()*1.0f, z + (KFXRand01()-0.5f)*0.6f,
                         cosf(ang)*sp, 0.8f + KFXRand01()*4.4f, sinf(ang)*sp,
                         sz, life, 0.55f + 0.45f * gColor[0], 0.55f + 0.45f * gColor[1], 0.55f + 0.45f * gColor[2], 1.0f, -5.0f, 0.955f, 1.0f);
    }
}

static void KFXSpawnLightningSparks(float x, float y, float z) {
    for (int i = 0; i < 70; i++) {
        float ang = KFXRand01() * 6.2831853f;
        float sp = 2.4f + KFXRand01() * 6.2f;
        float life = 0.45f + KFXRand01() * 0.85f;
        float sz = 0.06f + KFXRand01() * 0.14f;
        float up = KFXRand01();
        KFXSpawnParticle(x + (KFXRand01()-0.5f)*0.5f, y + 0.2f + KFXRand01()*0.8f, z + (KFXRand01()-0.5f)*0.5f,
                         cosf(ang)*sp, 0.5f + up*4.6f, sinf(ang)*sp,
                         sz, life, 1.0f, 1.0f, 1.0f, 1.0f, -5.2f, 0.95f, 1.0f);
    }
}

static void KFXUpdateParticles(float dt) {
    int w = 0;
    for (int i = 0; i < gLiveCount; i++) {
        KFXLiveParticle p = gLive[i];
        p.life -= dt;
        if (p.life <= 0.0f) continue;
        p.vx *= p.drag; p.vz *= p.drag;
        p.vy = p.vy * p.drag + p.gravity * dt;
        p.x += p.vx * dt; p.y += p.vy * dt; p.z += p.vz * dt;
        gLive[w++] = p;
    }
    gLiveCount = w;
}

#pragma mark - 主线程驱动

static void KFXImpactOccurs(void) {
    if (gStyle == KFX_STYLE_SWORD) {
        gSpawnedImpact = YES;
        gFlashAlpha = 0.42f;
        gRingRadius = 0.45f; gRingAlpha = 0.62f;
        gLightningStrength = 1.0f;
        KFXSpawnSwordBurst(gTargetX, gTargetY, gTargetZ);
    } else if (gStyle == KFX_STYLE_LIGHT) {
        gSpawnedImpact = YES;
        gFlashAlpha = 0.52f;
        gRingRadius = 0.55f; gRingAlpha = 0.60f;
        gLightningStrength = 1.0f;
        KFXSpawnLightningSparks(gTargetX, gTargetY, gTargetZ);
    } else if (gStyle == KFX_STYLE_STAR) {
        gSpawnedImpact = YES;
        gFlashAlpha = 0.16f;
        gRingRadius = 0.6f; gRingAlpha = 0.30f;
        gLightningStrength = 0.0f;
        KFXSpawnStarBurst(gTargetX, gTargetY, gTargetZ);
    }
}

static void KFXUpdateAndPublish(float dt) {
    if (!atomic_load_explicit(&gActive, memory_order_acquire)) { return; }
    if (dt < 0.0f) dt = 0.0f;
    if (dt > 0.10f) dt = 0.10f;
    gElapsed += dt;
    if (gElapsed > gDuration) {
        KFXStopInternal();
        if (!atomic_load_explicit(&gEnabledCfg, memory_order_relaxed)) MGGLESBlurReleaseHookIfIdle();
        return;
    }

    CalenorWLCamera cam; CalenorGameCameraFrame fr;
    memset(&cam, 0, sizeof(cam)); memset(&fr, 0, sizeof(fr));
    CalenorGameCameraStatus st = CalenorGameCameraCopyRawFrame(&cam, &fr);
    BOOL camOK = (st == CalenorGameCameraReady && fr.world != 0 && CalenorWLIsValidCamera(cam));

    if (gStyle == KFX_STYLE_SWORD) {
        if (!gSpawnedImpact && gElapsed >= gImpactTime) KFXImpactOccurs();
        if (gElapsed < gImpactTime) {
            float p = gElapsed / (float)gImpactTime;
            float e = powf(p, 1.75f);
            gSwordTipY = gTargetY + 26.0f * (1.0f - e);
        } else {
            float t = gElapsed - (float)gImpactTime;
            gSwordTipY = gTargetY - 0.10f + 0.04f * sinf(t * 26.0f) * expf(-t * 10.0f);
        }
        if (gSpawnedImpact) {
            float t = gElapsed - (float)gImpactTime;
            gFlashAlpha = fmaxf(0.0f, 0.42f * (1.0f - t / 0.20f));
            gRingRadius = 0.45f + t * 5.0f;
            gRingAlpha = fmaxf(0.0f, 0.62f * (1.0f - t / 0.75f));
            gLightningStrength = fmaxf(0.0f, 1.0f - t / 0.52f);
        }
    } else if (gStyle == KFX_STYLE_LIGHT) {
        if (!gSpawnedImpact) KFXImpactOccurs();
        float t = gElapsed;
        gFlashAlpha = fmaxf(0.0f, 0.52f * (1.0f - t / 0.19f));
        gRingRadius = 0.55f + t * 5.2f;
        gRingAlpha = fmaxf(0.0f, 0.60f * (1.0f - t / 0.80f));
        gLightningStrength = fmaxf(0.0f, 1.0f - t / 0.62f);
    } else {
        if (!gSpawnedImpact) KFXImpactOccurs();
        float t = gElapsed;
        gFlashAlpha = fmaxf(0.0f, 0.16f * (1.0f - t / 0.16f));
        gRingRadius = 0.6f + t * 2.6f;
        gRingAlpha = fmaxf(0.0f, 0.30f * (1.0f - t / 1.0f));
        gLightningStrength = 0.0f;
    }
    KFXUpdateParticles(dt);

    KFXSnapshot s;
    memset(&s, 0, sizeof(s));
    s.active = camOK ? 1 : 0;
    s.style = gStyle;
    s.elapsed = gElapsed;
    s.duration = gDuration;
    s.flashAlpha = gFlashAlpha;
    s.targetX = gTargetX; s.targetY = gTargetY; s.targetZ = gTargetZ;
    s.ringRadius = gRingRadius; s.ringAlpha = gRingAlpha;
    s.lightningStrength = gLightningStrength;
    s.flicker = (int)(gElapsed * 18.0f);
    s.seedf = 7919.0f;
    if (camOK) {
        s.viewProj = KFXViewProj(cam);
        simd_float4x4 tr;
        tr.columns[0] = simd_make_float4(1,0,0,0);
        tr.columns[1] = simd_make_float4(0,1,0,0);
        tr.columns[2] = simd_make_float4(0,0,1,0);
        tr.columns[3] = simd_make_float4(gTargetX, gSwordTipY, gTargetZ, 1);
        s.swordMVP = simd_mul(s.viewProj, tr);
        simd_float3 eye = cam.cameraToWorld.columns[3].xyz;
        simd_float3 rr = cam.cameraToWorld.columns[0].xyz;
        simd_float3 uu = cam.cameraToWorld.columns[1].xyz;
        s.eye[0] = eye.x; s.eye[1] = eye.y; s.eye[2] = eye.z;
        s.camRight[0] = rr.x; s.camRight[1] = rr.y; s.camRight[2] = rr.z;
        s.camUp[0] = uu.x; s.camUp[1] = uu.y; s.camUp[2] = uu.z;
    }
    s.color[0] = gColor[0]; s.color[1] = gColor[1]; s.color[2] = gColor[2];
    int n = gLiveCount < KFX_MAX_PARTICLES ? gLiveCount : KFX_MAX_PARTICLES;
    for (int i = 0; i < n; i++) {
        const KFXLiveParticle *p = &gLive[i];
        float k = p->maxlife > 0.001f ? p->life / p->maxlife : 0.0f;
        KFXSnapParticle *sp = &s.particles[i];
        sp->x = p->x; sp->y = p->y; sp->z = p->z; sp->size = p->size;
        sp->r = p->r; sp->g = p->g; sp->b = p->b;
        sp->a = p->a * KFXClamp(k * 1.9f, 0.0f, 1.0f);
        sp->kind = p->kind;
    }
    s.particleCount = n;
    KFXPublish(&s);
}

@implementation CalenorKillFXDriver
- (void)tick:(CADisplayLink *)link {
    (void)link;
    if (!atomic_load_explicit(&gActive, memory_order_acquire)) return;
    CFTimeInterval now = CACurrentMediaTime();
    float dt = (float)(now - gLastTick);
    gLastTick = now;
    KFXUpdateAndPublish(dt);
}
@end

static void KFXStartLinkIfNeeded(void) {
    if (gLink) return;
    if (!gDriver) gDriver = [CalenorKillFXDriver new];
    gLink = [CADisplayLink displayLinkWithTarget:gDriver selector:@selector(tick:)];
    if (gLink) {
        if (@available(iOS 15.0, *)) gLink.preferredFrameRateRange = CAFrameRateRangeMake(30.0, 60.0, 60.0);
        else gLink.preferredFramesPerSecond = 60;
        [gLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    }
}

static void KFXStopInternal(void) {
    atomic_store_explicit(&gActive, 0, memory_order_release);
    CalenorKillFXOverlayStop();
    if (gLink) { [gLink invalidate]; gLink = nil; }
    gLiveCount = 0;
    gFlashAlpha = 0; gRingAlpha = 0; gLightningStrength = 0;
    KFXSnapshot s; memset(&s, 0, sizeof(s));
    KFXPublish(&s);
}

#pragma mark - 对外接口

BOOL CalenorKillFXShouldRender(void) {
    return atomic_load_explicit(&gActive, memory_order_acquire) != 0;
}

void CalenorKillFXRefreshConfig(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ CalenorKillFXRefreshConfig(); });
        return;
    }
    CalenorConfig *cfg = [CalenorConfig shared];
    NSInteger style = [cfg integerForKey:@"killfx_style" default:KFX_STYLE_STAR];
    if (style < 0 || style > 2) style = KFX_STYLE_STAR;
    gStyle = (int)style;
    KFXReadColor();
    if (atomic_load_explicit(&gEnabledCfg, memory_order_relaxed)) {
        MGGLESBlurInstall(); // 保证 presentFramebuffer 钩子已装，击杀特效不依赖雾开关
        // R167：构造期若 EAGLView 尚未就绪，1s / 3s 后各重试一次，避免“启用=1 但钩子=未装”。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (atomic_load_explicit(&gEnabledCfg, memory_order_relaxed) && !MGGLESBlurIsInstalled()) MGGLESBlurInstall();
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (atomic_load_explicit(&gEnabledCfg, memory_order_relaxed) && !MGGLESBlurIsInstalled()) MGGLESBlurInstall();
        });
    } else {
        if (atomic_load_explicit(&gActive, memory_order_acquire)) KFXStopInternal();
        KFXStopAudio();
        MGGLESBlurReleaseHookIfIdle();
    }
}

static void KFXTriggerInternal(float x, float y, float z, BOOL force) {
    if (!force && !atomic_load_explicit(&gEnabledCfg, memory_order_relaxed)) return;
    KFXStopInternal();
    CalenorConfig *cfg = [CalenorConfig shared];
    NSInteger style = [cfg integerForKey:@"killfx_style" default:KFX_STYLE_STAR];
    if (style < 0 || style > 2) style = KFX_STYLE_STAR;
    gStyle = (int)style;
    KFXReadColor();
    gTargetX = x; gTargetY = y; gTargetZ = z;
    gElapsed = 0.0f;
    gDuration = (gStyle == KFX_STYLE_STAR) ? 3.2f : (gStyle == KFX_STYLE_SWORD ? 2.8f : 1.2f);
    gFlashAlpha = 0; gRingRadius = 0; gRingAlpha = 0; gLightningStrength = 0;
    gSpawnedImpact = NO; gLiveCount = 0;
    atomic_store(&gRenderCalls, 0); atomic_store(&gDrawCalls, 0); atomic_store(&gVertexCount, 0);
    atomic_store(&gLastGLStatus, 0);
    gSwordTipY = y + 26.0f;
    gLastStyle = gStyle;
    BOOL hookOK = MGGLESBlurIsInstalled() || MGGLESBlurInstall();
    atomic_store_explicit(&gHookInstalled, hookOK ? 1 : 0, memory_order_relaxed);
    atomic_store_explicit(&gActive, 1, memory_order_release);
    atomic_fetch_add(&gTriggerCount, 1);
    // R165：若 presentFramebuffer 钩子从未被调用（RenderDragon/Metal 环境），用 UIKit 2D 投影后备保证可见。
    if (MGGLESBlurPresentHookCalls() == 0) {
        CalenorKillFXOverlayPlay(gStyle, gTargetX, gTargetY, gTargetZ, gDuration, gColor[0], gColor[1], gColor[2]);
    }
    if (gStyle == KFX_STYLE_SWORD) {
        // 落剑过程 0.72s；冲击时再闪/爆粒子；这里先给第一帧快照。
        gSwordTipY = y + 26.0f;
        gStartTime = CACurrentMediaTime();
        gLastTick = gStartTime;
        KFXStartLinkIfNeeded();
        KFXUpdateAndPublish(0.0f);
    } else {
        if (gStyle == KFX_STYLE_LIGHT) KFXPlayThunder();
        gStartTime = CACurrentMediaTime();
        gLastTick = gStartTime;
        KFXStartLinkIfNeeded();
        KFXUpdateAndPublish(0.0f);
    }
}

void CalenorKillFXTrigger(float x, float y, float z) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ CalenorKillFXTrigger(x, y, z); });
        return;
    }
    KFXTriggerInternal(x, y, z, NO);
}

BOOL CalenorKillFXTest(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ CalenorKillFXTest(); });
        return NO;
    }
    CalenorWLCamera cam; CalenorGameCameraFrame fr;
    memset(&cam, 0, sizeof(cam)); memset(&fr, 0, sizeof(fr));
    CalenorGameCameraStatus st = CalenorGameCameraCopyRawFrame(&cam, &fr);
    if (st != CalenorGameCameraReady || fr.world == 0 || !CalenorWLIsValidCamera(cam)) {
        atomic_store(&gLastTestResult, 0);
        atomic_store(&gTestFailReason, (st != CalenorGameCameraReady) ? 2 : 1);
        return NO;
    }
    simd_float3 eye = cam.cameraToWorld.columns[3].xyz;
    simd_float3 back = cam.cameraToWorld.columns[2].xyz;
    simd_float3 fwd = -back;
    float tx = eye.x + fwd.x * 4.5f;
    float ty = eye.y - 1.62f; // 脚底高度（地面），不再用眼睛高度
    float tz = eye.z + fwd.z * 4.5f;
    // R165：若准星正指着方块，落点改到方块顶面中心（和选中轮廓同一真实 HitResult），避免落点悬空/穿进墙里。
    int hbx = 0, hby = 0, hbz = 0;
    if (CalenorSelectionCurrentBlock(&hbx, &hby, &hbz)) {
        tx = (float)hbx + 0.5f;
        ty = (float)hby + 1.0f + 0.01f;
        tz = (float)hbz + 0.5f;
    }
    KFXTriggerInternal(tx, ty, tz, YES);
    BOOL ok = atomic_load_explicit(&gActive, memory_order_acquire) != 0;
    atomic_store(&gLastTestResult, ok ? 1 : 0);
    NSLog(@"[CalenorKillFX] preview trigger ok=%d active=%d style=%d", ok, atomic_load(&gActive), gStyle);
    if (!ok) atomic_store(&gTestFailReason, 3);
    return ok;
}

void CalenorKillFXStop(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ CalenorKillFXStop(); });
        return;
    }
    KFXStopInternal();
    KFXStopAudio();
}

NSString *CalenorKillFXStatusReport(void) {
    NSString *style = gStyle == KFX_STYLE_STAR ? @"蓝色星爆" : (gStyle == KFX_STYLE_SWORD ? @"钻石剑天降" : @"原版闪电");
    CalenorWLCamera cam; CalenorGameCameraFrame fr;
    memset(&cam, 0, sizeof(cam)); memset(&fr, 0, sizeof(fr));
    CalenorGameCameraStatus st = CalenorGameCameraCopyRawFrame(&cam, &fr);
    BOOL camOK = (st == CalenorGameCameraReady && fr.world != 0 && CalenorWLIsValidCamera(cam));
    int test = atomic_load(&gLastTestResult);
    int reason = atomic_load(&gTestFailReason);
    NSString *testText = (test < 0) ? @"未试" : (test ? @"成功" : [NSString stringWithFormat:@"失败(%d:%@)", reason,
        reason == 1 ? @"未进世界" : (reason == 2 ? @"相机未就绪" : @"钩子/触发失败")]);
    int glst = atomic_load(&gLastGLStatus);
    NSString *glText = glst == 0 ? @"正常" : (glst == 1 ? @"建GL失败" : (glst == 2 ? @"绘制GL错误" : @"无深度"));
    return [NSString stringWithFormat:@"击杀特效[启用=%d 样式=%@ 激活=%d 粒子=%d 雷声=%d 相机=%@ 钩子=%@ 性能模式=%d 上次预览=%@ 触发次数=%u 渲染调用=%u 绘制=%u 顶点=%u GL=%@ 入口FBO=%d 尺寸=%dx%d 前端钩子调用=%lu 后备层=%d]",
            atomic_load_explicit(&gEnabledCfg, memory_order_relaxed) ? 1 : 0, style,
            atomic_load_explicit(&gActive, memory_order_acquire) ? 1 : 0, gLiveCount, gSoundOn ? 1 : 0,
            camOK ? @"就绪" : @"等待世界",
            (atomic_load(&gHookInstalled) || MGGLESBlurIsInstalled()) ? @"已装" : @"未装",
            [CalenorConfig shared].perfMode ? 1 : 0,
            testText, (unsigned)atomic_load(&gTriggerCount),
            (unsigned)atomic_load(&gRenderCalls), (unsigned)atomic_load(&gDrawCalls),
            (unsigned)atomic_load(&gVertexCount), glText,
            atomic_load(&gLastRenderEntry), atomic_load(&gLastRenderW), atomic_load(&gLastRenderH),
            (unsigned long)MGGLESBlurPresentHookCalls(), CalenorKillFXOverlayActive() ? 1 : 0];
}

#pragma mark - GL 渲染

static const char *kKFXVS =
"attribute vec3 aPos;\n"
"attribute vec4 aColor;\n"
"attribute vec2 aUV;\n"
"attribute float aKind;\n"
"uniform mat4 uMVP;\n"
"uniform float uClip;\n"
"uniform float uGlobalAlpha;\n"
"uniform float uReversedZ;\n"
"uniform vec3 uTint;\n"
"varying vec4 vColor;\n"
"varying vec2 vUV;\n"
"varying float vKind;\n"
"void main(){\n"
"  vColor = vec4(aColor.rgb * uTint, aColor.a * uGlobalAlpha);\n"
"  vUV = aUV;\n"
"  vKind = aKind;\n"
"  if (uClip > 0.5) { gl_Position = vec4(aPos.xy, 0.0, 1.0); }\n"
"  else {\n"
"    vec4 clip = uMVP * vec4(aPos, 1.0);\n"
"    if (clip.w <= 0.02) { gl_Position = vec4(2.0, 2.0, 2.0, 1.0); }\n"
"    else {\n"
"      if (uReversedZ > 0.5) { clip.z = clip.w - clip.z; }\n"
"      else { clip.z = 2.0 * clip.z - clip.w; }\n"
"      gl_Position = clip;\n"
"    }\n"
"  }\n"
"}\n";

static const char *kKFXFS =
"precision mediump float;\n"
"varying vec4 vColor;\n"
"varying vec2 vUV;\n"
"varying float vKind;\n"
"void main(){\n"
"  float a = vColor.a;\n"
"  if (vKind > 1.5) {\n"
"    float d = abs(vUV.x) + abs(vUV.y);\n"
"    if (d > 1.0) discard;\n"
"    a *= smoothstep(1.0, 0.72, d);\n"
"  } else if (vKind > 0.5) {\n"
"    float d = length(vUV);\n"
"    if (d > 1.0) discard;\n"
"    float g = 1.0 - d;\n"
"    a *= g * g;\n"
"  }\n"
"  if (a <= 0.003) discard;\n"
"  gl_FragColor = vec4(vColor.rgb * a, a);\n"
"}\n";

static GLuint KFXCompile(GLenum type, const char *src) {
    GLuint sh = glCreateShader(type); if (!sh) return 0;
    glShaderSource(sh, 1, &src, NULL); glCompileShader(sh);
    GLint ok = 0; glGetShaderiv(sh, GL_COMPILE_STATUS, &ok);
    if (!ok) { glDeleteShader(sh); return 0; }
    return sh;
}

static void KFXDestroyGL(void) {
    if (gVAO) { glDeleteVertexArrays(1, &gVAO); gVAO = 0; }
    if (gVBODyn) { glDeleteBuffers(1, &gVBODyn); gVBODyn = 0; }
    if (gVBOSword) { glDeleteBuffers(1, &gVBOSword); gVBOSword = 0; }
    if (gProg) { glDeleteProgram(gProg); gProg = 0; }
    atomic_store_explicit(&gGLReady, 0, memory_order_release);
}

static void KFXAddVert(KFXVertex *arr, int *n, int max, float x, float y, float z,
                       float r, float g, float b, float a, float u, float v, float kind) {
    if (*n >= max) return;
    KFXVertex *q = &arr[(*n)++];
    q->x = x; q->y = y; q->z = z;
    q->r = r; q->g = g; q->b = b; q->a = a;
    q->u = u; q->v = v; q->kind = kind;
}

static void KFXAddBox(KFXVertex *arr, int *n, int max,
                      float x0,float y0,float z0,float x1,float y1,float z1,
                      float r,float g,float b) {
    // 6 faces, premultiplied color via alpha=1; face shading multiplier
    const float sh[6] = {1.0f, 0.70f, 0.62f, 0.48f, 0.84f, 0.42f};
    // front +z
    float rr=r,gg=g,bb=b; float s=sh[0];
    KFXAddVert(arr,n,max,x0,y0,z1,rr*s,gg*s,bb*s,1,0,0,0); KFXAddVert(arr,n,max,x1,y0,z1,rr*s,gg*s,bb*s,1,0,0,0); KFXAddVert(arr,n,max,x1,y1,z1,rr*s,gg*s,bb*s,1,0,0,0);
    KFXAddVert(arr,n,max,x0,y0,z1,rr*s,gg*s,bb*s,1,0,0,0); KFXAddVert(arr,n,max,x1,y1,z1,rr*s,gg*s,bb*s,1,0,0,0); KFXAddVert(arr,n,max,x0,y1,z1,rr*s,gg*s,bb*s,1,0,0,0);
    // back -z
    s=sh[1];
    KFXAddVert(arr,n,max,x1,y0,z0,rr*s,gg*s,bb*s,1,0,0,0); KFXAddVert(arr,n,max,x0,y0,z0,rr*s,gg*s,bb*s,1,0,0,0); KFXAddVert(arr,n,max,x0,y1,z0,rr*s,gg*s,bb*s,1,0,0,0);
    KFXAddVert(arr,n,max,x1,y0,z0,rr*s,gg*s,bb*s,1,0,0,0); KFXAddVert(arr,n,max,x0,y1,z0,rr*s,gg*s,bb*s,1,0,0,0); KFXAddVert(arr,n,max,x1,y1,z0,rr*s,gg*s,bb*s,1,0,0,0);
    // +x
    s=sh[2];
    KFXAddVert(arr,n,max,x1,y0,z1,rr*s,gg*s,bb*s,1,0,0,0); KFXAddVert(arr,n,max,x1,y0,z0,rr*s,gg*s,bb*s,1,0,0,0); KFXAddVert(arr,n,max,x1,y1,z0,rr*s,gg*s,bb*s,1,0,0,0);
    KFXAddVert(arr,n,max,x1,y0,z1,rr*s,gg*s,bb*s,1,0,0,0); KFXAddVert(arr,n,max,x1,y1,z0,rr*s,gg*s,bb*s,1,0,0,0); KFXAddVert(arr,n,max,x1,y1,z1,rr*s,gg*s,bb*s,1,0,0,0);
    // -x
    s=sh[3];
    KFXAddVert(arr,n,max,x0,y0,z0,rr*s,gg*s,bb*s,1,0,0,0); KFXAddVert(arr,n,max,x0,y0,z1,rr*s,gg*s,bb*s,1,0,0,0); KFXAddVert(arr,n,max,x0,y1,z1,rr*s,gg*s,bb*s,1,0,0,0);
    KFXAddVert(arr,n,max,x0,y0,z0,rr*s,gg*s,bb*s,1,0,0,0); KFXAddVert(arr,n,max,x0,y1,z1,rr*s,gg*s,bb*s,1,0,0,0); KFXAddVert(arr,n,max,x0,y1,z0,rr*s,gg*s,bb*s,1,0,0,0);
    // +y
    s=sh[4];
    KFXAddVert(arr,n,max,x0,y1,z1,rr*s,gg*s,bb*s,1,0,0,0); KFXAddVert(arr,n,max,x1,y1,z1,rr*s,gg*s,bb*s,1,0,0,0); KFXAddVert(arr,n,max,x1,y1,z0,rr*s,gg*s,bb*s,1,0,0,0);
    KFXAddVert(arr,n,max,x0,y1,z1,rr*s,gg*s,bb*s,1,0,0,0); KFXAddVert(arr,n,max,x1,y1,z0,rr*s,gg*s,bb*s,1,0,0,0); KFXAddVert(arr,n,max,x0,y1,z0,rr*s,gg*s,bb*s,1,0,0,0);
    // -y
    s=sh[5];
    KFXAddVert(arr,n,max,x0,y0,z0,rr*s,gg*s,bb*s,1,0,0,0); KFXAddVert(arr,n,max,x1,y0,z0,rr*s,gg*s,bb*s,1,0,0,0); KFXAddVert(arr,n,max,x1,y0,z1,rr*s,gg*s,bb*s,1,0,0,0);
    KFXAddVert(arr,n,max,x0,y0,z0,rr*s,gg*s,bb*s,1,0,0,0); KFXAddVert(arr,n,max,x1,y0,z1,rr*s,gg*s,bb*s,1,0,0,0); KFXAddVert(arr,n,max,x0,y0,z1,rr*s,gg*s,bb*s,1,0,0,0);
}

static int KFXBuildSwordMesh(void) {
    static const char *rows[16] = {
        ".......KK.......",
        "......KCCK......",
        "......KCWK......",
        "......KCWK......",
        "......KCWK......",
        "......KCWK......",
        "......KCWK......",
        "......KCWK......",
        "......KCWK......",
        ".....KKCCKK.....",
        "..KKKKKCCKKKKK..",
        "..KGKKKKKKKKGK..",
        "......KGGK......",
        "......KGGK......",
        "......KGGK......",
        "......KHHK......"
    };
    if (!gSwordVerts) gSwordVerts = (KFXVertex *)calloc(4096, sizeof(KFXVertex));
    if (!gSwordVerts) return 0;
    int n = 0;
    const float PIX = 3.0f / 16.0f;
    const float TH = PIX * 1.15f;
    for (int r = 0; r < 16; r++) {
        const char *row = rows[r];
        size_t len = strlen(row);
        for (int c = 0; c < 16 && c < (int)len; c++) {
            char ch = row[c];
            if (ch == '.') continue;
            float cr = 0.2f, cg = 0.85f, cb = 0.95f;
            if (ch == 'K') { cr = 0.05f; cg = 0.06f; cb = 0.09f; }
            else if (ch == 'C') { cr = 0.18f; cg = 0.80f; cb = 0.94f; }
            else if (ch == 'W') { cr = 0.74f; cg = 0.98f; cb = 1.0f; }
            else if (ch == 'G') { cr = 0.28f; cg = 0.20f; cb = 0.13f; }
            else if (ch == 'H') { cr = 0.46f; cg = 0.34f; cb = 0.22f; }
            float x0 = (c - 7.5f) * PIX - PIX * 0.5f;
            float x1 = x0 + PIX;
            float y0 = r * PIX;
            float y1 = y0 + PIX;
            float z0 = -TH * 0.5f, z1 = TH * 0.5f;
            KFXAddBox(gSwordVerts, &n, 4096, x0, y0, z0, x1, y1, z1, cr, cg, cb);
        }
    }
    return n;
}

static BOOL KFXEnsureGL(void) {
    if (atomic_load_explicit(&gGLReady, memory_order_acquire)) return YES;
    const char *attrs[4] = {"aPos","aColor","aUV","aKind"};
    GLuint vs = KFXCompile(GL_VERTEX_SHADER, kKFXVS);
    GLuint fs = KFXCompile(GL_FRAGMENT_SHADER, kKFXFS);
    if (!vs || !fs) { if (vs) glDeleteShader(vs); if (fs) glDeleteShader(fs); return NO; }
    gProg = glCreateProgram();
    if (!gProg) { glDeleteShader(vs); glDeleteShader(fs); return NO; }
    glAttachShader(gProg, vs); glAttachShader(gProg, fs);
    for (int i = 0; i < 4; i++) glBindAttribLocation(gProg, (GLuint)i, attrs[i]);
    glLinkProgram(gProg);
    glDetachShader(gProg, vs); glDetachShader(gProg, fs); glDeleteShader(vs); glDeleteShader(fs);
    GLint ok = 0; glGetProgramiv(gProg, GL_LINK_STATUS, &ok);
    if (!ok) { glDeleteProgram(gProg); gProg = 0; return NO; }
    gU_MVP = glGetUniformLocation(gProg, "uMVP");
    gU_Clip = glGetUniformLocation(gProg, "uClip");
    gU_Alpha = glGetUniformLocation(gProg, "uGlobalAlpha");
    gU_ReversedZ = glGetUniformLocation(gProg, "uReversedZ");
    gU_Tint = glGetUniformLocation(gProg, "uTint");
    glGenBuffers(1, &gVBODyn);
    glGenBuffers(1, &gVBOSword);
    if (!gVBODyn || !gVBOSword) { KFXDestroyGL(); return NO; }
    // R174：独立 VAO，不再借用游戏的 VAO 0（游戏的默认 VAO 属性状态会被这里的
    // glVertexAttribPointer 覆盖，且 KFXGLState 的保存/恢复也管不到 VAO 0 的属性数组。
    glGenVertexArrays(1, &gVAO);
    if (!gVAO) { KFXDestroyGL(); return NO; }
    gSwordVertCount = KFXBuildSwordMesh();
    if (gSwordVertCount > 0 && gSwordVerts) {
        glBindBuffer(GL_ARRAY_BUFFER, gVBOSword);
        glBufferData(GL_ARRAY_BUFFER, (GLsizeiptr)(gSwordVertCount * (int)sizeof(KFXVertex)), gSwordVerts, GL_STATIC_DRAW);
    }
    if (!gDynVerts) gDynVerts = (KFXVertex *)calloc(KFX_MAX_VERTS, sizeof(KFXVertex));
    if (!gDynVerts) { KFXDestroyGL(); return NO; }
    atomic_store_explicit(&gGLReady, 1, memory_order_release);
    return YES;
}

typedef struct {
    GLint readFBO, drawFBO, viewport[4], program, arrayBuffer, activeTexture, vao;
    GLint blendSrcRGB, blendDstRGB, blendSrcA, blendDstA, blendEqRGB, blendEqA, depthFunc;
    GLboolean depthMask, colorMask[4], blend, depth, cull, scissor, stencil;
} KFXGLState;

static void KFXSaveState(KFXGLState *s) {
    memset(s, 0, sizeof(*s));
    glGetIntegerv(GL_READ_FRAMEBUFFER_BINDING, &s->readFBO);
    glGetIntegerv(GL_DRAW_FRAMEBUFFER_BINDING, &s->drawFBO);
    glGetIntegerv(GL_VIEWPORT, s->viewport);
    glGetIntegerv(GL_CURRENT_PROGRAM, &s->program);
    glGetIntegerv(GL_ARRAY_BUFFER_BINDING, &s->arrayBuffer);
    glGetIntegerv(GL_ACTIVE_TEXTURE, &s->activeTexture);
    glGetIntegerv(GL_VERTEX_ARRAY_BINDING, &s->vao);
    glGetIntegerv(GL_BLEND_SRC_RGB, &s->blendSrcRGB);
    glGetIntegerv(GL_BLEND_DST_RGB, &s->blendDstRGB);
    glGetIntegerv(GL_BLEND_SRC_ALPHA, &s->blendSrcA);
    glGetIntegerv(GL_BLEND_DST_ALPHA, &s->blendDstA);
    glGetIntegerv(GL_BLEND_EQUATION_RGB, &s->blendEqRGB);
    glGetIntegerv(GL_BLEND_EQUATION_ALPHA, &s->blendEqA);
    glGetIntegerv(GL_DEPTH_FUNC, &s->depthFunc);
    glGetBooleanv(GL_DEPTH_WRITEMASK, &s->depthMask);
    glGetBooleanv(GL_COLOR_WRITEMASK, s->colorMask);
    s->blend = glIsEnabled(GL_BLEND);
    s->depth = glIsEnabled(GL_DEPTH_TEST);
    s->cull = glIsEnabled(GL_CULL_FACE);
    s->scissor = glIsEnabled(GL_SCISSOR_TEST);
    s->stencil = glIsEnabled(GL_STENCIL_TEST);
}
static void KFXRestoreState(const KFXGLState *s) {
    glBindVertexArray((GLuint)s->vao);
    glBindBuffer(GL_ARRAY_BUFFER, (GLuint)s->arrayBuffer);
    glUseProgram((GLuint)s->program);
    glActiveTexture((GLenum)s->activeTexture);
    glBindFramebuffer(GL_READ_FRAMEBUFFER, (GLuint)s->readFBO);
    glBindFramebuffer(GL_DRAW_FRAMEBUFFER, (GLuint)s->drawFBO);
    glViewport(s->viewport[0], s->viewport[1], s->viewport[2], s->viewport[3]);
    glColorMask(s->colorMask[0], s->colorMask[1], s->colorMask[2], s->colorMask[3]);
    glDepthMask(s->depthMask);
    glDepthFunc((GLenum)s->depthFunc);
    glBlendEquationSeparate((GLenum)s->blendEqRGB, (GLenum)s->blendEqA);
    glBlendFuncSeparate((GLenum)s->blendSrcRGB, (GLenum)s->blendDstRGB, (GLenum)s->blendSrcA, (GLenum)s->blendDstA);
    if (s->blend) glEnable(GL_BLEND); else glDisable(GL_BLEND);
    if (s->depth) glEnable(GL_DEPTH_TEST); else glDisable(GL_DEPTH_TEST);
    if (s->cull) glEnable(GL_CULL_FACE); else glDisable(GL_CULL_FACE);
    if (s->scissor) glEnable(GL_SCISSOR_TEST); else glDisable(GL_SCISSOR_TEST);
    if (s->stencil) glEnable(GL_STENCIL_TEST); else glDisable(GL_STENCIL_TEST);
}

static void KFXFlushBatch(const KFXVertex *verts, int count, const simd_float4x4 *mvp, int clip, float alpha) {
    if (count <= 0 || !verts) return;
    glBindBuffer(GL_ARRAY_BUFFER, gVBODyn);
    glBufferData(GL_ARRAY_BUFFER, (GLsizeiptr)(count * (int)sizeof(KFXVertex)), verts, GL_DYNAMIC_DRAW);
    glEnableVertexAttribArray(0); glVertexAttribPointer(0, 3, GL_FLOAT, GL_FALSE, (GLsizei)sizeof(KFXVertex), (const void *)0);
    glEnableVertexAttribArray(1); glVertexAttribPointer(1, 4, GL_FLOAT, GL_FALSE, (GLsizei)sizeof(KFXVertex), (const void *)(3 * sizeof(float)));
    glEnableVertexAttribArray(2); glVertexAttribPointer(2, 2, GL_FLOAT, GL_FALSE, (GLsizei)sizeof(KFXVertex), (const void *)(7 * sizeof(float)));
    glEnableVertexAttribArray(3); glVertexAttribPointer(3, 1, GL_FLOAT, GL_FALSE, (GLsizei)sizeof(KFXVertex), (const void *)(9 * sizeof(float)));
    if (mvp) glUniformMatrix4fv(gU_MVP, 1, GL_FALSE, (const GLfloat *)mvp);
    glUniform1f(gU_Clip, clip ? 1.0f : 0.0f);
    glUniform1f(gU_Alpha, alpha);
    glDrawArrays(GL_TRIANGLES, 0, count);
    atomic_fetch_add(&gDrawCalls, 1);
    atomic_fetch_add(&gVertexCount, (uint32_t)count);
    GLenum e = glGetError();
    if (e != GL_NO_ERROR) atomic_store(&gLastGLStatus, 2);
    glDisableVertexAttribArray(0); glDisableVertexAttribArray(1);
    glDisableVertexAttribArray(2); glDisableVertexAttribArray(3);
}

static int KFXAddRibbon(KFXVertex *arr, int n, simd_float3 a, simd_float3 b, float width,
                        float r, float g, float bl, float alpha, simd_float3 eye, simd_float3 camRight) {
    simd_float3 dir = b - a;
    if (simd_length(dir) < 1e-4f) return n;
    simd_float3 mid = (a + b) * 0.5f;
    simd_float3 side = simd_cross(dir, eye - mid);
    if (simd_length(side) < 1e-4f) side = camRight;
    side = simd_normalize(side) * (width * 0.5f);
    simd_float3 p0 = a - side, p1 = a + side, p2 = b + side, p3 = b - side;
    KFXAddVert(arr,&n,KFX_MAX_VERTS,p0.x,p0.y,p0.z,r,g,bl,alpha,0,0,0);
    KFXAddVert(arr,&n,KFX_MAX_VERTS,p1.x,p1.y,p1.z,r,g,bl,alpha,0,0,0);
    KFXAddVert(arr,&n,KFX_MAX_VERTS,p2.x,p2.y,p2.z,r,g,bl,alpha,0,0,0);
    KFXAddVert(arr,&n,KFX_MAX_VERTS,p0.x,p0.y,p0.z,r,g,bl,alpha,0,0,0);
    KFXAddVert(arr,&n,KFX_MAX_VERTS,p2.x,p2.y,p2.z,r,g,bl,alpha,0,0,0);
    KFXAddVert(arr,&n,KFX_MAX_VERTS,p3.x,p3.y,p3.z,r,g,bl,alpha,0,0,0);
    return n;
}

static int KFXAddBolt(KFXVertex *arr, int n, simd_float3 start, simd_float3 end, int segs, float jitter,
                      float width, float r, float g, float bl, float alpha, uint32_t seed,
                      simd_float3 eye, simd_float3 camRight) {
    simd_float3 pts[12];
    if (segs > 10) segs = 10;
    pts[0] = start;
    for (int i = 1; i < segs; i++) {
        float f = (float)i / (float)segs;
        uint32_t h1 = seed + (uint32_t)i * 2654435761u;
        uint32_t h2 = seed + (uint32_t)i * 40503u + 97u;
        float jx = (KFXHash01(h1) - 0.5f) * 2.0f * jitter;
        float jz = (KFXHash01(h2) - 0.5f) * 2.0f * jitter;
        simd_float3 p = start + (end - start) * f;
        p.x += jx; p.z += jz;
        pts[i] = p;
    }
    pts[segs] = end;
    for (int i = 0; i < segs; i++) {
        n = KFXAddRibbon(arr, n, pts[i], pts[i+1], width, r, g, bl, alpha, eye, camRight);
    }
    // branches
    int bi = segs / 2;
    for (int k = 0; k < 2; k++) {
        uint32_t hb = seed + 131u + (uint32_t)k * 733u;
        simd_float3 bp = pts[bi + k];
        simd_float3 be = bp + simd_make_float3((KFXHash01(hb)-0.5f)*4.0f, -1.0f - KFXHash01(hb+7u)*1.6f, (KFXHash01(hb+13u)-0.5f)*4.0f);
        n = KFXAddRibbon(arr, n, bp, be, width * 0.72f, r, g, bl, alpha * 0.8f, eye, camRight);
    }
    return n;
}

static void KFXAddBillboard(KFXVertex *arr, int *n, float x, float y, float z, float size,
                            float r, float g, float b, float a, float kind, simd_float3 camRight, simd_float3 camUp) {
    simd_float3 c = simd_make_float3(x, y, z);
    simd_float3 rr = camRight * size;
    simd_float3 uu = camUp * size;
    simd_float3 p0 = c - rr - uu, p1 = c + rr - uu, p2 = c + rr + uu, p3 = c - rr + uu;
    KFXAddVert(arr,n,KFX_MAX_VERTS,p0.x,p0.y,p0.z,r,g,b,a,-1,-1,kind);
    KFXAddVert(arr,n,KFX_MAX_VERTS,p1.x,p1.y,p1.z,r,g,b,a, 1,-1,kind);
    KFXAddVert(arr,n,KFX_MAX_VERTS,p2.x,p2.y,p2.z,r,g,b,a, 1, 1,kind);
    KFXAddVert(arr,n,KFX_MAX_VERTS,p0.x,p0.y,p0.z,r,g,b,a,-1,-1,kind);
    KFXAddVert(arr,n,KFX_MAX_VERTS,p2.x,p2.y,p2.z,r,g,b,a, 1, 1,kind);
    KFXAddVert(arr,n,KFX_MAX_VERTS,p3.x,p3.y,p3.z,r,g,b,a,-1, 1,kind);
}

static void KFXAddRing(KFXVertex *arr, int *n, float tx, float ty, float tz, float radius, float alpha, float r, float g, float b) {
    if (radius <= 0.01f || alpha <= 0.01f) return;
    int segs = 40;
    float inR = fmaxf(0.0f, radius - 0.055f);
    float outR = radius + 0.055f;
    for (int i = 0; i < segs; i++) {
        float a0 = 6.2831853f * (float)i / (float)segs;
        float a1 = 6.2831853f * (float)(i+1) / (float)segs;
        float c0 = cosf(a0), s0 = sinf(a0), c1 = cosf(a1), s1 = sinf(a1);
        float x00 = tx + c0*inR, z00 = tz + s0*inR;
        float x01 = tx + c1*inR, z01 = tz + s1*inR;
        float x10 = tx + c0*outR, z10 = tz + s0*outR;
        float x11 = tx + c1*outR, z11 = tz + s1*outR;
        float yy = ty + 0.03f;
        KFXAddVert(arr,n,KFX_MAX_VERTS,x00,yy,z00,r,g,b,alpha,0,0,0);
        KFXAddVert(arr,n,KFX_MAX_VERTS,x10,yy,z10,r,g,b,alpha,0,0,0);
        KFXAddVert(arr,n,KFX_MAX_VERTS,x11,yy,z11,r,g,b,alpha,0,0,0);
        KFXAddVert(arr,n,KFX_MAX_VERTS,x00,yy,z00,r,g,b,alpha,0,0,0);
        KFXAddVert(arr,n,KFX_MAX_VERTS,x11,yy,z11,r,g,b,alpha,0,0,0);
        KFXAddVert(arr,n,KFX_MAX_VERTS,x01,yy,z01,r,g,b,alpha,0,0,0);
    }
}

static void KFXAddClipRect(KFXVertex *arr, int *n, float x0, float y0, float x1, float y1,
                           float r, float g, float b, float a, int w, int h) {
    float cx0 = (x0 / (float)w) * 2.0f - 1.0f, cx1 = (x1 / (float)w) * 2.0f - 1.0f;
    float cy0 = 1.0f - (y0 / (float)h) * 2.0f, cy1 = 1.0f - (y1 / (float)h) * 2.0f;
    KFXAddVert(arr,n,KFX_MAX_VERTS,cx0,cy0,0,r,g,b,a,0,0,0);
    KFXAddVert(arr,n,KFX_MAX_VERTS,cx1,cy0,0,r,g,b,a,0,0,0);
    KFXAddVert(arr,n,KFX_MAX_VERTS,cx1,cy1,0,r,g,b,a,0,0,0);
    KFXAddVert(arr,n,KFX_MAX_VERTS,cx0,cy0,0,r,g,b,a,0,0,0);
    KFXAddVert(arr,n,KFX_MAX_VERTS,cx1,cy1,0,r,g,b,a,0,0,0);
    KFXAddVert(arr,n,KFX_MAX_VERTS,cx0,cy1,0,r,g,b,a,0,0,0);
}

static int KFXAddKillText(KFXVertex *arr, int n, int w, int h, float alpha) {
    if (alpha <= 0.01f) return n;
    static const char *glyphK[7] = {"10001","10010","10100","11000","10100","10010","10001"};
    static const char *glyphI[7] = {"11111","00100","00100","00100","00100","00100","11111"};
    static const char *glyphL[7] = {"10000","10000","10000","10000","10000","10000","11111"};
    const char *letters[4] = {"K","I","L","L"};
    float unit = (float)h * 0.0105f;
    float totalW = (4.0f * 5.0f + 3.0f) * unit;
    float x0 = ((float)w - totalW) * 0.5f;
    float y0 = (float)h * 0.115f;
    float gap = unit * 0.26f;
    for (int li = 0; li < 4; li++) {
        const char **rows = (letters[li][0] == 'K') ? glyphK : ((letters[li][0] == 'I') ? glyphI : glyphL);
        for (int r = 0; r < 7; r++) {
            const char *row = rows[r];
            for (int c = 0; c < 5; c++) {
                if (row[c] != '1') continue;
                float px = x0 + (li * 6 + c) * unit;
                float py = y0 + r * unit;
                KFXAddClipRect(arr,&n,px,py,px+unit,py+unit, 1.0f,1.0f,1.0f, alpha, w, h);
            }
        }
    }
    return n;
}

void CalenorKillFXRender(int entryFBO, int vx, int vy, int w, int h) {
    if (!CalenorKillFXShouldRender()) return;
    if (w < 4 || h < 4) return;
    KFXSnapshot s;
    if (!KFXReadSnapshot(&s) || !s.active) return;

    KFXGLState old;
    KFXSaveState(&old);
    if (!KFXEnsureGL()) {
        atomic_store(&gLastGLStatus, 1);
        KFXRestoreState(&old);
        return;
    }
    atomic_store(&gLastRenderEntry, entryFBO);
    atomic_store(&gLastRenderW, w);
    atomic_store(&gLastRenderH, h);
    atomic_fetch_add(&gRenderCalls, 1);
    for (int i = 0; i < 16; i++) { if (glGetError() == GL_NO_ERROR) break; }

    glBindFramebuffer(GL_FRAMEBUFFER, (GLuint)entryFBO);
    glViewport(vx, vy, w, h);
    GLint depthType = GL_NONE;
    GLenum depthAttach = (entryFBO == 0) ? GL_DEPTH : GL_DEPTH_ATTACHMENT; // GLES3 默认帧缓冲规则
    glGetFramebufferAttachmentParameteriv(GL_READ_FRAMEBUFFER, depthAttach, GL_FRAMEBUFFER_ATTACHMENT_OBJECT_TYPE, &depthType);
    if (glGetError() != GL_NO_ERROR) { while (glGetError() != GL_NO_ERROR) {} depthType = GL_NONE; }
    BOOL useDepth = (depthType != GL_NONE);
    GLint df = GL_LEQUAL;
    glGetIntegerv(GL_DEPTH_FUNC, &df);
    if (glGetError() != GL_NO_ERROR) { while (glGetError() != GL_NO_ERROR) {} df = GL_LEQUAL; }
    BOOL reversed = (df == GL_GREATER || df == GL_GEQUAL);

    glDisable(GL_CULL_FACE);
    glDisable(GL_SCISSOR_TEST);
    glDisable(GL_STENCIL_TEST);
    glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE);
    glEnable(GL_BLEND);
    glBlendEquationSeparate(GL_FUNC_ADD, GL_FUNC_ADD);
    glDepthMask(GL_FALSE);
    if (useDepth) { glEnable(GL_DEPTH_TEST); glDepthFunc(reversed ? GL_GEQUAL : GL_LEQUAL); }
    else { glDisable(GL_DEPTH_TEST); atomic_store(&gLastGLStatus, 3); }
    glUseProgram(gProg);
    glBindVertexArray(gVAO);
    glUniform1f(gU_ReversedZ, reversed ? 1.0f : 0.0f);
    glUniform3f(gU_Tint, 1.0f, 1.0f, 1.0f);

    // 1) 钻石剑（不透明/半透明正常混合，深度测试）
    if (s.style == KFX_STYLE_SWORD && gSwordVertCount > 0) {
        float fade = 1.0f;
        if (s.elapsed > s.duration - 0.35f) fade = KFXClamp((s.duration - s.elapsed) / 0.35f, 0.0f, 1.0f);
        glBlendFunc(GL_ONE, GL_ONE_MINUS_SRC_ALPHA); // premultiplied
        glDepthMask(GL_TRUE); // 体素剑需要自身深度遮挡，画完恢复
        glUniform3f(gU_Tint, s.color[0], s.color[1], s.color[2]);
        glBindBuffer(GL_ARRAY_BUFFER, gVBOSword);
        glEnableVertexAttribArray(0); glVertexAttribPointer(0, 3, GL_FLOAT, GL_FALSE, (GLsizei)sizeof(KFXVertex), (const void *)0);
        glEnableVertexAttribArray(1); glVertexAttribPointer(1, 4, GL_FLOAT, GL_FALSE, (GLsizei)sizeof(KFXVertex), (const void *)(3 * sizeof(float)));
        glEnableVertexAttribArray(2); glVertexAttribPointer(2, 2, GL_FLOAT, GL_FALSE, (GLsizei)sizeof(KFXVertex), (const void *)(7 * sizeof(float)));
        glEnableVertexAttribArray(3); glVertexAttribPointer(3, 1, GL_FLOAT, GL_FALSE, (GLsizei)sizeof(KFXVertex), (const void *)(9 * sizeof(float)));
        glUniformMatrix4fv(gU_MVP, 1, GL_FALSE, (const GLfloat *)&s.swordMVP);
        glUniform1f(gU_Clip, 0.0f);
        glUniform1f(gU_Alpha, fade);
        glDrawArrays(GL_TRIANGLES, 0, gSwordVertCount);
        atomic_fetch_add(&gDrawCalls, 1);
        atomic_fetch_add(&gVertexCount, (uint32_t)gSwordVertCount);
        GLenum se = glGetError();
        if (se != GL_NO_ERROR) atomic_store(&gLastGLStatus, 2);
        glDisableVertexAttribArray(0); glDisableVertexAttribArray(1);
        glDisableVertexAttribArray(2); glDisableVertexAttribArray(3);
        glDepthMask(GL_FALSE);
        glUniform3f(gU_Tint, 1.0f, 1.0f, 1.0f);
    }

    // 2) 世界空间叠加特效（闪电、环、粒子）
    int vn = 0;
    simd_float3 eye = simd_make_float3(s.eye[0], s.eye[1], s.eye[2]);
    simd_float3 camRight = simd_make_float3(s.camRight[0], s.camRight[1], s.camRight[2]);
    simd_float3 camUp = simd_make_float3(s.camUp[0], s.camUp[1], s.camUp[2]);
    simd_float3 tgt = simd_make_float3(s.targetX, s.targetY, s.targetZ);
    if (s.lightningStrength > 0.01f) {
        uint32_t seed = (uint32_t)(s.flicker * 2246822519u + 19u);
        float st = s.lightningStrength;
        simd_float3 top = simd_make_float3(tgt.x + 2.0f, tgt.y + 30.0f, tgt.z - 1.0f);
        simd_float3 bot = simd_make_float3(tgt.x, tgt.y + 0.08f, tgt.z);
        vn = KFXAddBolt(gDynVerts, vn, top, bot, 8, 1.15f, 0.16f, 1, 1, 1, 0.95f * st, seed, eye, camRight);
        simd_float3 top2 = simd_make_float3(tgt.x - 2.6f, tgt.y + 28.0f, tgt.z + 1.8f);
        vn = KFXAddBolt(gDynVerts, vn, top2, bot, 7, 1.4f, 0.10f, 1, 1, 1, 0.72f * st, seed + 911u, eye, camRight);
        for (int k = 0; k < 8; k++) {
            float ang = 0.785398f * (float)k + 0.2f;
            float len = 2.8f + KFXHash01(seed + (uint32_t)k * 97u) * 3.4f;
            simd_float3 e = simd_make_float3(tgt.x + cosf(ang) * len, tgt.y + 0.06f, tgt.z + sinf(ang) * len);
            vn = KFXAddBolt(gDynVerts, vn, simd_make_float3(tgt.x, tgt.y + 0.06f, tgt.z), e, 5, 0.55f, 0.075f, 1, 1, 1, 0.75f * st, seed + 1777u + (uint32_t)k * 31u, eye, camRight);
        }
    }
    if (s.ringAlpha > 0.01f) {
        float rr = (s.style == KFX_STYLE_LIGHT) ? 1.0f : s.color[0];
        float rg = (s.style == KFX_STYLE_LIGHT) ? 1.0f : s.color[1];
        float rb = (s.style == KFX_STYLE_LIGHT) ? 1.0f : s.color[2];
        KFXAddRing(gDynVerts, &vn, tgt.x, tgt.y, tgt.z, s.ringRadius, s.ringAlpha, rr, rg, rb);
    }
    int pc = s.particleCount < KFX_MAX_PARTICLES ? s.particleCount : KFX_MAX_PARTICLES;
    for (int i = 0; i < pc; i++) {
        const KFXSnapParticle *p = &s.particles[i];
        if (p->a <= 0.004f) continue;
        KFXAddBillboard(gDynVerts, &vn, p->x, p->y, p->z, p->size, p->r, p->g, p->b, p->a, p->kind, camRight, camUp);
    }
    if (vn > 0 && vn <= KFX_MAX_VERTS) {
        glBlendFunc(GL_ONE, GL_ONE); // additive premultiplied
        KFXFlushBatch(gDynVerts, vn, &s.viewProj, 0, 1.0f);
    }

    // 3) 破屏白闪（全屏叠加，短促）+ R164.2：首 0.18s 无论相机/深度/投影如何，至少叠一层很淡的全屏辉光，保证“有声也一定有色”的可验证底线
    {
        float early = (s.style == KFX_STYLE_STAR) ? 0.06f : 0.10f;
        float ea = (s.elapsed < 0.18f) ? (early * (1.0f - s.elapsed / 0.18f)) : 0.0f;
        if (ea > 0.004f) {
            int bn = 0;
            KFXAddVert(gDynVerts,&bn,KFX_MAX_VERTS,-1,-1,0,1,1,1,ea,0,0,0);
            KFXAddVert(gDynVerts,&bn,KFX_MAX_VERTS, 1,-1,0,1,1,1,ea,0,0,0);
            KFXAddVert(gDynVerts,&bn,KFX_MAX_VERTS, 1, 1,0,1,1,1,ea,0,0,0);
            KFXAddVert(gDynVerts,&bn,KFX_MAX_VERTS,-1,-1,0,1,1,1,ea,0,0,0);
            KFXAddVert(gDynVerts,&bn,KFX_MAX_VERTS, 1, 1,0,1,1,1,ea,0,0,0);
            KFXAddVert(gDynVerts,&bn,KFX_MAX_VERTS,-1, 1,0,1,1,1,ea,0,0,0);
            glDisable(GL_DEPTH_TEST);
            glBlendFunc(GL_ONE, GL_ONE);
            KFXFlushBatch(gDynVerts, bn, &s.viewProj, 1, 1.0f);
        }
    }
    if (s.flashAlpha > 0.004f) {
        int fn = 0;
        float a = s.flashAlpha;
        KFXAddVert(gDynVerts,&fn,KFX_MAX_VERTS,-1,-1,0,1,1,1,a,0,0,0);
        KFXAddVert(gDynVerts,&fn,KFX_MAX_VERTS, 1,-1,0,1,1,1,a,0,0,0);
        KFXAddVert(gDynVerts,&fn,KFX_MAX_VERTS, 1, 1,0,1,1,1,a,0,0,0);
        KFXAddVert(gDynVerts,&fn,KFX_MAX_VERTS,-1,-1,0,1,1,1,a,0,0,0);
        KFXAddVert(gDynVerts,&fn,KFX_MAX_VERTS, 1, 1,0,1,1,1,a,0,0,0);
        KFXAddVert(gDynVerts,&fn,KFX_MAX_VERTS,-1, 1,0,1,1,1,a,0,0,0);
        glDisable(GL_DEPTH_TEST);
        glBlendFunc(GL_ONE, GL_ONE);
        KFXFlushBatch(gDynVerts, fn, &s.viewProj, 1, 1.0f);
    }

    // 4) KILL 像素字（剑/闪电出现稍晚；星爆略早；纯白 + 淡黑描边）
    {
        float t0 = (s.style == KFX_STYLE_STAR) ? 0.55f : (s.style == KFX_STYLE_LIGHT ? 0.42f : 0.82f);
        float t1 = s.duration - 0.28f;
        if (t1 < t0 + 0.20f) t1 = t0 + 0.20f;
        float ta = 0.0f;
        if (s.elapsed > t0 && s.elapsed < t1) {
            float inA = KFXClamp((s.elapsed - t0) / 0.14f, 0.0f, 1.0f);
            float outA = KFXClamp((t1 - s.elapsed) / 0.30f, 0.0f, 1.0f);
            ta = fminf(inA, outA) * 0.92f;
        }
        if (ta > 0.01f) {
            int tn = 0;
            tn = KFXAddKillText(gDynVerts, tn, w, h, ta);
            if (tn > 0) {
                glDisable(GL_DEPTH_TEST);
                glBlendFunc(GL_ONE, GL_ONE);
                KFXFlushBatch(gDynVerts, tn, &s.viewProj, 1, 1.0f);
            }
        }
    }

    KFXRestoreState(&old);
}


void CalenorKillFXResetDiagnostics(void) {
    atomic_store(&gTriggerCount, 0);
    atomic_store(&gRenderCalls, 0);
    atomic_store(&gDrawCalls, 0);
    atomic_store(&gVertexCount, 0);
    atomic_store(&gLastGLStatus, 0);
    atomic_store(&gLastRenderEntry, -999);
    atomic_store(&gLastRenderW, 0);
    atomic_store(&gLastRenderH, 0);
    atomic_store(&gLastTestResult, -1);
    atomic_store(&gTestFailReason, 0);
    atomic_store(&gHookInstalled, 0);
}
