// CalenorAttackParticles.m — R175 攻击粒子特效
// 结构：主线程 CADisplayLink 模拟并发布快照（seqlock）；渲染线程在 presentFramebuffer 钩子里读快照，
// 用独立 VAO/VBO/shader 画 billboard 粒子（世界坐标）。全部可降级：建 GL 失败/无相机→不画不崩。
#import "CalenorAttackParticles.h"
#import "CalenorConfig.h"
#import "CalenorGameCamera.h"
#import "CalenorWLGeometry.h"
#import "MGGLESBlur.h"
#import <OpenGLES/ES3/gl.h>
#import <OpenGLES/ES3/glext.h>
#import <OpenGLES/EAGL.h>
#import <QuartzCore/QuartzCore.h>
#import <simd/simd.h>
#include <stdatomic.h>
#include <math.h>
#include <string.h>
#include <stdlib.h>

#define AP_MAX 200

typedef struct {
    float x, y, z;
    float vx, vy, vz;
    float ox, oy, oz;   // 旋转模式中心
    float ang, angSpeed, radius;
    float size;
    float life, maxlife;
    float seed;
    int mode;
} APLive;

typedef struct {
    float x, y, z, size, rot, alpha, seed;
} APSnapParticle;

typedef struct {
    int active;
    int style;
    int count;
    float glow;
    simd_float4x4 viewProj;
    float camRight[3], camUp[3], camPos[3];
    APSnapParticle p[AP_MAX];
} APSnapshot;

typedef struct {
    float x, y, z;
    float u, v;
    float alpha, seed;
} APVertex;

#pragma mark - 状态

static _Atomic int gActive = 0;
static _Atomic int gEnabledCfg = 0;
static _Atomic uint32_t gSeq = 0;
static APSnapshot gSnap;

static CADisplayLink *gLink = nil;
static CFTimeInterval gLastTick = 0.0;
static float gElapsed = 0.0f;
static float gDuration = 1.2f;

static int gStyle = 0;       // 0 雪花 1 心形
static int gCount = 60;
static int gMode = 0;        // 0 下落 1 飘散 2 上升 3 旋转
static float gSizeMul = 1.0f;
static BOOL gGlow = YES;
static BOOL gFollow = YES;
static float gCenterX = 0, gCenterY = 0, gCenterZ = 0;

static APLive gLive[AP_MAX];
static int gLiveCount = 0;

static _Atomic uint32_t gBurstCalls = 0;
static _Atomic uint32_t gSpawnCount = 0;
static _Atomic uint32_t gRenderCalls = 0;
static _Atomic uint32_t gDrawCalls = 0;
static _Atomic int gLastVerts = 0;
static _Atomic int gLastGLStatus = 0;   // 0 正常 1 建GL失败 2 绘制有GL错误
static _Atomic int gLastFailReason = 0; // 1 配置关 2 相机不可用

// GL
static int gGLReady = 0;
static GLuint gProg = 0, gVAO = 0, gVBO = 0;
static GLint gU_VP = -1, gU_Style = -1, gU_Glow = -1;

static const char *kAPVS =
"#version 300 es\n"
"layout(location=0) in vec3 aPos;\n"
"layout(location=1) in vec2 aUv;\n"
"layout(location=2) in vec2 aParam;\n"
"uniform mat4 uViewProj;\n"
"out vec2 vUv;\n"
"out float vAlpha;\n"
"out float vSeed;\n"
"void main(){\n"
"  vUv=aUv; vAlpha=aParam.x; vSeed=aParam.y;\n"
"  gl_Position=uViewProj*vec4(aPos,1.0);\n"
"}\n";

static const char *kAPFS =
"#version 300 es\n"
"precision mediump float;\n"
"in vec2 vUv;\n"
"in float vAlpha;\n"
"in float vSeed;\n"
"uniform int uStyle;\n"
"uniform float uGlow;\n"
"out vec4 fragColor;\n"
"void main(){\n"
"  vec2 p=vUv;\n"
"  float r=length(p);\n"
"  if(r>1.05) discard;\n"
"  float sh=0.0;\n"
"  if(uStyle==0){\n"
"    float a=atan(p.y,p.x);\n"
"    float d=r*abs(sin(a*3.0));\n"
"    float ray=smoothstep(0.14,0.02,d)*smoothstep(1.0,0.80,r);\n"
"    float core=smoothstep(0.24,0.06,r);\n"
"    sh=clamp(ray+core,0.0,1.0);\n"
"  } else {\n"
"    vec2 q=vec2(p.x, (-p.y+0.12)/1.05);\n"
"    float f=pow(max(q.x*q.x+q.y*q.y-0.55,0.0),3.0)-q.x*q.x*q.y*q.y*q.y;\n"
"    sh=smoothstep(0.025,-0.025,f);\n"
"  }\n"
"  float glow=(1.0-sh)*exp(-r*r*3.5)*uGlow;\n"
"  float al=clamp(sh+glow*0.65,0.0,1.0)*vAlpha;\n"
"  vec3 col=mix(vec3(0.86,0.94,1.0), vec3(1.0), sh);\n"
"  fragColor=vec4(col,al);\n"
"}\n";

#pragma mark - 工具

static inline float APClamp(float x, float lo, float hi) { return x < lo ? lo : (x > hi ? hi : x); }
static inline float APRand01(void) { return (float)arc4random_uniform(1000001u) / 1000000.0f; }

static inline float APHash01(uint32_t x) {
    x ^= x >> 16; x *= 0x7feb352du; x ^= x >> 15; x *= 0x846ca68bu; x ^= x >> 16;
    return (float)(x & 0xFFFFFFu) / 16777215.0f;
}

static simd_float4x4 APViewProj(CalenorWLCamera cam) {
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

static void APPublish(const APSnapshot *s) {
    uint32_t seq = atomic_load_explicit(&gSeq, memory_order_relaxed);
    atomic_store_explicit(&gSeq, seq + 1u, memory_order_release);
    gSnap = *s;
    atomic_store_explicit(&gSeq, seq + 2u, memory_order_release);
}

static BOOL APReadSnapshot(APSnapshot *out) {
    for (int attempt = 0; attempt < 4; attempt++) {
        uint32_t s0 = atomic_load_explicit(&gSeq, memory_order_acquire);
        if (s0 & 1u) continue;
        *out = gSnap;
        atomic_thread_fence(memory_order_acquire);
        uint32_t s1 = atomic_load_explicit(&gSeq, memory_order_acquire);
        if (s0 == s1) return YES;
    }
    return NO;
}

static void APBuildSnapshot(void) {
    APSnapshot s;
    memset(&s, 0, sizeof(s));
    s.active = atomic_load_explicit(&gActive, memory_order_relaxed);
    s.style = gStyle;
    s.glow = gGlow ? 1.0f : 0.0f;
    int n = 0;
    float rotBase = gElapsed * 0.8f;
    for (int i = 0; i < gLiveCount && i < AP_MAX; i++) {
        APLive *l = &gLive[i];
        if (l->life <= 0.0f) continue;
        float t = l->maxlife > 0.0001f ? (l->life / l->maxlife) : 0.0f; // 1→0
        float appear = (1.0f - t) < 0.12f ? ((1.0f - t) / 0.12f) : 1.0f;
        float fade = t > 0.25f ? 1.0f : (t / 0.25f);
        APSnapParticle *p = &s.p[n++];
        p->x = l->x; p->y = l->y; p->z = l->z;
        p->size = l->size;
        p->rot = l->seed * 6.2831853f + rotBase;
        p->alpha = APClamp(appear * fade, 0.0f, 1.0f);
        p->seed = l->seed;
    }
    s.count = n;

    CalenorWLCamera cam; CalenorGameCameraFrame fr;
    memset(&cam, 0, sizeof(cam)); memset(&fr, 0, sizeof(fr));
    if (CalenorGameCameraCopyRawFrame(&cam, &fr) == CalenorGameCameraReady &&
        fr.world != 0 && CalenorWLIsValidCamera(cam)) {
        simd_float3 r = cam.cameraToWorld.columns[0].xyz;
        simd_float3 u = cam.cameraToWorld.columns[1].xyz;
        simd_float3 e = cam.cameraToWorld.columns[3].xyz;
        s.camRight[0] = r.x; s.camRight[1] = r.y; s.camRight[2] = r.z;
        s.camUp[0] = u.x; s.camUp[1] = u.y; s.camUp[2] = u.z;
        s.camPos[0] = e.x; s.camPos[1] = e.y; s.camPos[2] = e.z;
        s.viewProj = APViewProj(cam);
    } else {
        s.active = 0;
        s.count = 0;
    }
    APPublish(&s);
}

static void APStopInternal(void) {
    atomic_store_explicit(&gActive, 0, memory_order_release);
    gLiveCount = 0;
    gElapsed = 0.0f;
    if (gLink) { [gLink invalidate]; gLink = nil; }
    gLastTick = 0.0;
    APSnapshot s; memset(&s, 0, sizeof(s));
    APPublish(&s);
}

static void APTick(void) {
    if (!atomic_load_explicit(&gActive, memory_order_relaxed)) { APStopInternal(); return; }
    CFTimeInterval now = CACurrentMediaTime();
    float dt = gLastTick > 0.0 ? (float)(now - gLastTick) : (1.0f / 30.0f);
    dt = APClamp(dt, 0.004f, 0.1f);
    gLastTick = now;
    gElapsed += dt;

    for (int i = 0; i < gLiveCount; i++) {
        APLive *l = &gLive[i];
        l->life -= dt;
        if (l->mode == 0) {            // 下落：轻微重力 + 横向漂移
            l->vy -= 1.6f * dt;
            l->x += l->vx * dt; l->y += l->vy * dt; l->z += l->vz * dt;
        } else if (l->mode == 1) {     // 飘散：阻尼外扩
            float damp = 1.0f - 0.55f * dt;
            l->vx *= damp; l->vy *= damp; l->vz *= damp;
            l->x += l->vx * dt; l->y += l->vy * dt; l->z += l->vz * dt;
        } else if (l->mode == 2) {     // 上升：向上加速
            l->vy += 0.9f * dt;
            l->x += l->vx * dt; l->y += l->vy * dt; l->z += l->vz * dt;
        } else {                        // 旋转：绕中心公转 + 自转
            l->ang += l->angSpeed * dt;
            l->x = l->ox + cosf(l->ang) * l->radius;
            l->z = l->oz + sinf(l->ang) * l->radius;
            l->y += l->vy * dt;
        }
        if (l->life <= 0.0f) {
            gLive[i] = gLive[gLiveCount - 1];
            gLiveCount -= 1;
            i -= 1;
        }
    }
    if (gElapsed >= gDuration || gLiveCount <= 0) {
        BOOL enabled = atomic_load_explicit(&gEnabledCfg, memory_order_relaxed) != 0;
        APStopInternal();
        if (!enabled) MGGLESBlurReleaseHookIfIdle();
        return;
    }
    APBuildSnapshot();
}

@interface CalenorAPDriver : NSObject
- (void)apTick:(CADisplayLink *)link;
@end

static CalenorAPDriver *gDriver = nil;

@implementation CalenorAPDriver
- (void)apTick:(CADisplayLink *)link {
    (void)link;
    if ([NSThread isMainThread]) APTick();
}
@end

static void APStartLinkIfNeeded(void) {
    if (gLink) return;
    if (!gDriver) gDriver = [CalenorAPDriver new];
    gLink = [CADisplayLink displayLinkWithTarget:gDriver selector:@selector(apTick:)];
    if (@available(iOS 15.0, *)) gLink.preferredFrameRateRange = CAFrameRateRangeMake(20, 30, 30);
    else gLink.preferredFramesPerSecond = 30;
    [gLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
    gLastTick = 0.0;
}

#pragma mark - GL

static BOOL APBuildGL(void) {
    GLuint vs = glCreateShader(GL_VERTEX_SHADER);
    glShaderSource(vs, 1, &kAPVS, NULL); glCompileShader(vs);
    GLint ok = 0; glGetShaderiv(vs, GL_COMPILE_STATUS, &ok);
    if (!ok) { glDeleteShader(vs); atomic_store(&gLastGLStatus, 1); return NO; }

    GLuint fs = glCreateShader(GL_FRAGMENT_SHADER);
    glShaderSource(fs, 1, &kAPFS, NULL); glCompileShader(fs);
    glGetShaderiv(fs, GL_COMPILE_STATUS, &ok);
    if (!ok) { glDeleteShader(vs); glDeleteShader(fs); atomic_store(&gLastGLStatus, 1); return NO; }

    GLuint prog = glCreateProgram();
    glAttachShader(prog, vs); glAttachShader(prog, fs);
    glLinkProgram(prog);
    glGetProgramiv(prog, GL_LINK_STATUS, &ok);
    glDeleteShader(vs); glDeleteShader(fs);
    if (!ok) { glDeleteProgram(prog); atomic_store(&gLastGLStatus, 1); return NO; }

    gProg = prog;
    gU_VP = glGetUniformLocation(gProg, "uViewProj");
    gU_Style = glGetUniformLocation(gProg, "uStyle");
    gU_Glow = glGetUniformLocation(gProg, "uGlow");
    glGenVertexArrays(1, &gVAO);
    glGenBuffers(1, &gVBO);
    if (!gVAO || !gVBO) { atomic_store(&gLastGLStatus, 1); return NO; }
    gGLReady = 1;
    atomic_store(&gLastGLStatus, 0);
    return YES;
}

#pragma mark - API

BOOL CalenorAttackParticlesShouldRender(void) {
    return atomic_load_explicit(&gActive, memory_order_relaxed) != 0;
}

void CalenorAttackParticlesRender(int entryFBO, int vx, int vy, int w, int h) {
    (void)entryFBO; (void)vx; (void)vy; (void)w; (void)h;
    APSnapshot s;
    if (!APReadSnapshot(&s) || !s.active || s.count <= 0) return;
    atomic_fetch_add_explicit(&gRenderCalls, 1, memory_order_relaxed);
    if (!gGLReady) {
        if (!APBuildGL()) return;
    }

    APVertex verts[AP_MAX * 6];
    int n = 0;
    int maxP = s.count < AP_MAX ? s.count : AP_MAX;
    for (int i = 0; i < maxP; i++) {
        const APSnapParticle *p = &s.p[i];
        float sz = p->size;
        if (sz <= 0.0001f) continue;
        float c = cosf(p->rot), si = sinf(p->rot);
        float rx = s.camRight[0] * sz, ry = s.camRight[1] * sz, rz = s.camRight[2] * sz;
        float ux = s.camUp[0] * sz, uy = s.camUp[1] * sz, uz = s.camUp[2] * sz;
        static const float kCU[6] = {-1, -1, 1,  1, -1, 1};
        static const float kCV[6] = { 1, -1, 1,  1, -1, -1};
        for (int k = 0; k < 6; k++) {
            float a = kCU[k] * c - kCV[k] * si;
            float b = kCU[k] * si + kCV[k] * c;
            APVertex *vtx = &verts[n++];
            vtx->x = p->x + rx * a + ux * b;
            vtx->y = p->y + ry * a + uy * b;
            vtx->z = p->z + rz * a + uz * b;
            vtx->u = kCU[k]; vtx->v = kCV[k];
            vtx->alpha = p->alpha;
            vtx->seed = p->seed;
        }
    }
    if (n <= 0) return;

    GLboolean enDepth = glIsEnabled(GL_DEPTH_TEST);
    GLboolean enBlend = glIsEnabled(GL_BLEND);
    GLboolean enCull = glIsEnabled(GL_CULL_FACE);
    GLboolean enScis = glIsEnabled(GL_SCISSOR_TEST);
    GLboolean dmask = GL_TRUE; glGetBooleanv(GL_DEPTH_WRITEMASK, &dmask);
    GLboolean cmask[4] = {GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE};
    glGetBooleanv(GL_COLOR_WRITEMASK, cmask);
    GLint prevProg = 0, prevVAO = 0;
    glGetIntegerv(GL_CURRENT_PROGRAM, &prevProg);
    glGetIntegerv(GL_VERTEX_ARRAY_BINDING, &prevVAO);
    GLint pSrc = GL_ONE, pDst = GL_ZERO, pSrcA = GL_ONE, pDstA = GL_ZERO, pEq = GL_FUNC_ADD;
    glGetIntegerv(GL_BLEND_SRC_RGB, &pSrc);
    glGetIntegerv(GL_BLEND_DST_RGB, &pDst);
    glGetIntegerv(GL_BLEND_SRC_ALPHA, &pSrcA);
    glGetIntegerv(GL_BLEND_DST_ALPHA, &pDstA);
    glGetIntegerv(GL_BLEND_EQUATION_RGB, &pEq);

    glDisable(GL_DEPTH_TEST);
    glDepthMask(GL_FALSE);
    glDisable(GL_CULL_FACE);
    glDisable(GL_SCISSOR_TEST);
    glEnable(GL_BLEND);
    glBlendEquation(GL_FUNC_ADD);
    glBlendFuncSeparate(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA, GL_ONE, GL_ONE_MINUS_SRC_ALPHA);
    glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE);

    glUseProgram(gProg);
    if (gU_VP >= 0) glUniformMatrix4fv(gU_VP, 1, GL_FALSE, (const GLfloat *)&s.viewProj);
    if (gU_Style >= 0) glUniform1i(gU_Style, s.style);
    if (gU_Glow >= 0) glUniform1f(gU_Glow, s.glow);

    glBindVertexArray(gVAO);
    glBindBuffer(GL_ARRAY_BUFFER, gVBO);
    glBufferData(GL_ARRAY_BUFFER, (GLsizeiptr)(n * sizeof(APVertex)), verts, GL_STREAM_DRAW);
    glEnableVertexAttribArray(0);
    glEnableVertexAttribArray(1);
    glEnableVertexAttribArray(2);
    glVertexAttribPointer(0, 3, GL_FLOAT, GL_FALSE, (GLsizei)sizeof(APVertex), (const void *)0);
    glVertexAttribPointer(1, 2, GL_FLOAT, GL_FALSE, (GLsizei)sizeof(APVertex), (const void *)12);
    glVertexAttribPointer(2, 2, GL_FLOAT, GL_FALSE, (GLsizei)sizeof(APVertex), (const void *)20);
    glDrawArrays(GL_TRIANGLES, 0, n);
    glDisableVertexAttribArray(0);
    glDisableVertexAttribArray(1);
    glDisableVertexAttribArray(2);
    glBindBuffer(GL_ARRAY_BUFFER, 0);
    glBindVertexArray((GLuint)prevVAO);
    glUseProgram((GLuint)prevProg);

    glBlendEquation((GLenum)((pEq == GL_FUNC_SUBTRACT || pEq == GL_FUNC_REVERSE_SUBTRACT) ? pEq : GL_FUNC_ADD));
    glBlendFuncSeparate((GLenum)pSrc, (GLenum)pDst, (GLenum)pSrcA, (GLenum)pDstA);
    glColorMask(cmask[0], cmask[1], cmask[2], cmask[3]);
    glDepthMask(dmask);
    if (enDepth) glEnable(GL_DEPTH_TEST); else glDisable(GL_DEPTH_TEST);
    if (enBlend) glEnable(GL_BLEND); else glDisable(GL_BLEND);
    if (enCull) glEnable(GL_CULL_FACE); else glDisable(GL_CULL_FACE);
    if (enScis) glEnable(GL_SCISSOR_TEST); else glDisable(GL_SCISSOR_TEST);

    GLenum err = glGetError();
    if (err != GL_NO_ERROR) atomic_store(&gLastGLStatus, 2);
    atomic_fetch_add_explicit(&gDrawCalls, 1, memory_order_relaxed);
    atomic_store_explicit(&gLastVerts, n, memory_order_relaxed);
}

void CalenorAttackParticlesRefreshConfig(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ CalenorAttackParticlesRefreshConfig(); });
        return;
    }
    CalenorConfig *cfg = [CalenorConfig shared];
    BOOL on = [cfg boolForKey:@"particle_on" default:NO];
    gStyle = (int)[cfg integerForKey:@"particle_style" default:0];
    if (gStyle < 0 || gStyle > 1) gStyle = 0;
    NSInteger cnt = [cfg integerForKey:@"particle_count" default:60];
    if (cnt < 20) cnt = 20;
    if (cnt > AP_MAX) cnt = AP_MAX;
    gCount = (int)cnt;
    gSizeMul = APClamp((float)[cfg floatForKey:@"particle_size" default:1.0], 0.5f, 2.5f);
    gMode = (int)[cfg integerForKey:@"particle_mode" default:0];
    if (gMode < 0 || gMode > 3) gMode = 0;
    gDuration = APClamp((float)[cfg floatForKey:@"particle_duration" default:1.2], 0.4f, 3.0f);
    gGlow = [cfg boolForKey:@"particle_glow" default:YES];
    gFollow = [cfg boolForKey:@"particle_follow" default:YES];
    atomic_store_explicit(&gEnabledCfg, on ? 1 : 0, memory_order_release);
    if (!on) CalenorAttackParticlesStop();
}

void CalenorAttackParticlesStop(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ CalenorAttackParticlesStop(); });
        return;
    }
    APStopInternal();
}

void CalenorAttackParticlesBurst(float x, float y, float z) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ CalenorAttackParticlesBurst(x, y, z); });
        return;
    }
    atomic_fetch_add_explicit(&gBurstCalls, 1, memory_order_relaxed);
    if (!atomic_load_explicit(&gEnabledCfg, memory_order_relaxed)) {
        atomic_store(&gLastFailReason, 1);
        return;
    }

    // 位置：follow=YES 或调用方传 0 时取相机前方 2.4m
    float cx = x, cy = y, cz = z;
    if (gFollow || (x == 0.0f && y == 0.0f && z == 0.0f)) {
        CalenorWLCamera cam; CalenorGameCameraFrame fr;
        memset(&cam, 0, sizeof(cam)); memset(&fr, 0, sizeof(fr));
        if (CalenorGameCameraCopyRawFrame(&cam, &fr) != CalenorGameCameraReady ||
            fr.world == 0 || !CalenorWLIsValidCamera(cam)) {
            atomic_store(&gLastFailReason, 2);
            return;
        }
        simd_float3 e = cam.cameraToWorld.columns[3].xyz;
        simd_float3 fwd = -cam.cameraToWorld.columns[2].xyz;
        cx = e.x + fwd.x * 2.4f;
        cy = e.y + fwd.y * 2.4f - 0.15f;
        cz = e.z + fwd.z * 2.4f;
    }
    gCenterX = cx; gCenterY = cy; gCenterZ = cz;
    atomic_store(&gLastFailReason, 0);

    if (!atomic_load_explicit(&gActive, memory_order_relaxed)) {
        gElapsed = 0.0f;
        gLiveCount = 0;
        atomic_store_explicit(&gActive, 1, memory_order_release);
    }

    int want = gCount - gLiveCount;
    if (want <= 0) { APBuildSnapshot(); APStartLinkIfNeeded(); return; }
    if (want > AP_MAX - gLiveCount) want = AP_MAX - gLiveCount;

    for (int i = 0; i < want; i++) {
        APLive *l = &gLive[gLiveCount++];
        memset(l, 0, sizeof(*l));
        float a = APRand01() * 6.2831853f;
        float rad = APRand01() * 0.85f;
        float h = (APRand01() - 0.5f) * 1.0f;
        l->x = cx + cosf(a) * rad;
        l->y = cy + h;
        l->z = cz + sinf(a) * rad;
        l->ox = cx; l->oy = cy; l->oz = cz;
        l->seed = APHash01((uint32_t)(i * 2654435761u + (uint32_t)(gElapsed * 1000.0f)));
        float baseSize = (gStyle == 1 ? 0.24f : 0.19f) * gSizeMul;
        l->size = baseSize * (0.65f + 0.7f * l->seed);
        l->maxlife = gDuration * (0.65f + 0.5f * APRand01());
        l->life = l->maxlife;
        l->mode = gMode;
        if (gMode == 0) {              // 下落
            l->vx = (APRand01() - 0.5f) * 0.5f;
            l->vy = -0.2f - APRand01() * 0.8f;
            l->vz = (APRand01() - 0.5f) * 0.5f;
        } else if (gMode == 1) {       // 飘散
            float sp = 0.8f + APRand01() * 1.6f;
            l->vx = cosf(a) * sp; l->vy = (APRand01() - 0.35f) * 1.0f; l->vz = sinf(a) * sp;
        } else if (gMode == 2) {       // 上升
            l->vx = (APRand01() - 0.5f) * 0.35f;
            l->vy = 0.7f + APRand01() * 1.1f;
            l->vz = (APRand01() - 0.5f) * 0.35f;
        } else {                        // 旋转
            l->radius = 0.25f + APRand01() * 0.85f;
            l->ang = a;
            l->angSpeed = (APRand01() < 0.5f ? -1.0f : 1.0f) * (0.9f + APRand01() * 1.4f);
            l->vy = (APRand01() - 0.5f) * 0.35f;
            l->x = cx + cosf(l->ang) * l->radius;
            l->z = cz + sinf(l->ang) * l->radius;
        }
    }
    atomic_fetch_add_explicit(&gSpawnCount, (uint32_t)want, memory_order_relaxed);
    APBuildSnapshot();
    APStartLinkIfNeeded();
}

NSString *CalenorAttackParticlesStatusReport(void) {
    return [NSString stringWithFormat:@"攻击粒子: 开关%@ 运行%@ 触发%u 生成%u 渲染%u 绘制%u 顶点%d GL状态%d(%@) 失败原因%d",
            atomic_load(&gEnabledCfg) ? @"开" : @"关",
            atomic_load(&gActive) ? @"中" : @"停",
            atomic_load(&gBurstCalls), atomic_load(&gSpawnCount),
            atomic_load(&gRenderCalls), atomic_load(&gDrawCalls),
            atomic_load(&gLastVerts), atomic_load(&gLastGLStatus),
            (atomic_load(&gLastGLStatus) == 0 ? @"正常" : (atomic_load(&gLastGLStatus) == 1 ? @"建GL失败" : @"绘制GL错误")),
            atomic_load(&gLastFailReason)];
}

void CalenorAttackParticlesResetDiagnostics(void) {
    atomic_store(&gBurstCalls, 0);
    atomic_store(&gSpawnCount, 0);
    atomic_store(&gRenderCalls, 0);
    atomic_store(&gDrawCalls, 0);
    atomic_store(&gLastVerts, 0);
    atomic_store(&gLastFailReason, 0);
}
