#import "MGGLESBlur.h"
#import "MGRenderState.h"
#import "CalenorKillFX.h"
#import "CalenorVolumeFog.h"
#import "CalenorAttackParticles.h"
#import <OpenGLES/ES3/gl.h>
#import <OpenGLES/ES3/glext.h>
#import <OpenGLES/EAGL.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <stdatomic.h>
#import <math.h>
#import <string.h>
#import <UIKit/UIKit.h>

// ============================================================================
// L3/L4 重构：GLES 后处理动态模糊 + 聚焦（当前唯一有已验证帧输入/输出契约的通道）
//
// 输入/输出通道（与旧版一致，不猜地址）：
//   · Hook -[EAGLView presentFramebuffer]，在调用原 present 前拿到当前入口 FBO；
//   · 读取 oldFBO + 当前 viewport；要求 GLES3、非 MSAA、oldFBO != 0；
//   · 半分辨率（性能模式 1/4 分辨率）纹理池捕获当前帧 → 单次全屏合成直接写回 oldFBO。
//
// L3/L4 改动：
//   1. 去掉 4 帧历史环与历史 blit，不再把旧帧直接叠加，避免重影/鬼影；
//   2. 纹理池按 (宽, 高) 成对复用半分辨率/性能分辨率“输入+输出”纹理与 FBO，运行期不逐帧创建纹理；
//   3. 合成 pass 在降采样目标上执行（普通半分辨率 7 采样 / 性能 1/4 分辨率 5 采样），再 LINEAR 放大写回入口 FBO；
//      动态模糊按相机方向 + 角速度（shutterPx）做方向性加权采样；
//   4. 聚焦用径向距离场 + smoothstep，半径/羽化/强度独立，和动态模糊共用同一组采样；
//   5. 静止且未开聚焦时 MGRenderStateIsActive()=NO，钩子直接透传原帧、零 GL 工作；
//   6. 性能模式由 MGRenderState 传下来：分辨率 1/4、采样 5，而非关闭效果。
// 失败 3 次自动 bypass，由 MGBlurEngine 回退覆盖层；卸载请求在下一次渲染线程进入时释放 GL。
// ============================================================================

static const char *kMGBlurVS =
"attribute vec2 p;\n"
"attribute vec2 uv;\n"
"varying vec2 vUV;\n"
"void main(){\n"
"  vUV = uv;\n"
"  gl_Position = vec4(p, 0.0, 1.0);\n"
"}\n";

static const char *kMGBlurFS =
"precision mediump float;\n"
"varying vec2 vUV;\n"
"uniform sampler2D uSrc;\n"
"uniform float uAspect;\n"
"uniform vec2 uDir;\n"
"uniform float uMotion;\n"
"uniform float uShutter;\n"
"uniform float uFocusEnabled;\n"
"uniform vec4 uFocus;\n"
"uniform float uFocusIntensity;\n"
"uniform float uSamples;\n"
"void main(){\n"
"  vec2 uv = vUV;\n"
"  vec3 center = texture2D(uSrc, uv).rgb;\n"
"  vec2 rel = (uv - 0.5) * vec2(uAspect, 1.0);\n"
"  float d = length(rel);\n"
"  // 聚焦：径向距离场 + 两侧 smoothstep 柔和过渡（中心清晰、外围模糊，强度独立）。\n"
"  float radius = max(uFocus.z, 0.01);\n"
"  float feather = max(uFocus.w, 0.01);\n"
"  float lo = max(radius - feather, 0.0);\n"
"  float hi = max(radius + feather, 0.0001);\n"
"  float focusMask = (uFocusEnabled > 0.5) ? smoothstep(lo, hi, d) : 0.0;\n"
"  float focusWeight = focusMask * clamp(uFocusIntensity, 0.0, 1.0);\n"
"  // 动态模糊：中心更清晰（0.22 权重），向画面边缘自然增强；强度来自相机角速度。\n"
"  float edge = smoothstep(0.02, 0.50, d);\n"
"  float motionWeight = clamp(uMotion, 0.0, 1.0) * mix(0.22, 1.0, edge);\n"
"  float blurAmt = clamp(max(motionWeight, focusWeight), 0.0, 1.0);\n"
"  if (blurAmt <= 0.001) {\n"
"    gl_FragColor = vec4(center, 1.0);\n"
"  } else {\n"
"    vec2 motionDir = length(uDir) > 0.0001 ? normalize(uDir) : vec2(1.0, 0.0);\n"
"    vec2 radDir = d > 0.0001 ? normalize(rel) : vec2(0.0, 1.0);\n"
"    float safeAspect = max(uAspect, 0.01);\n"
"    vec2 motionUV = vec2(motionDir.x / safeAspect, motionDir.y);\n"
"    vec2 radUV = vec2(radDir.x / safeAspect, radDir.y);\n"
"    float shutter = clamp(uShutter, 0.0, 1.0);\n"
"    float baseLen = (0.006 + 0.040 * shutter) * (0.55 + 0.45 * blurAmt);\n"
"    float pairs = clamp(floor((uSamples - 1.0) * 0.5), 1.0, 4.0);\n"
"    vec3 accum = center;\n"
"    float wsum = 1.0;\n"
"    for (float fi = 1.0; fi <= 4.0; fi += 1.0) {\n"
"      if (fi <= pairs) {\n"
"        float t = fi / pairs;\n"
"        float ang = fi * 2.39996323;\n"
"        vec2 discUV = vec2(cos(ang) / safeAspect, sin(ang));\n"
"        // 动态模糊与聚焦共用同一组采样：方向权重与径向/盘面权重相加。\n"
"        vec2 dirUV = motionUV * motionWeight + radUV * focusWeight + discUV * (focusWeight * 0.65);\n"
"        vec2 off = dirUV * baseLen * t;\n"
"        float w = exp(-1.6 * t * t);\n"
"        accum += texture2D(uSrc, clamp(uv + off, vec2(0.0), vec2(1.0))).rgb * w;\n"
"        accum += texture2D(uSrc, clamp(uv - off, vec2(0.0), vec2(1.0))).rgb * w;\n"
"        wsum += 2.0 * w;\n"
"      }\n"
"    }\n"
"    vec3 blurred = accum / wsum;\n"
"    vec3 outc = mix(center, blurred, clamp(blurAmt * 0.95, 0.0, 0.95));\n"
"    gl_FragColor = vec4(clamp(outc, 0.0, 1.0), 1.0);\n"
"  }\n"
"}\n";

typedef struct {
    GLint enabled;
    GLint size;
    GLint type;
    GLint normalized;
    GLint stride;
    GLint buffer;
    void *pointer;
} MGAttribState;

typedef struct {
    GLint readFBO;
    GLint drawFBO;
    GLint viewport[4];
    GLint program;
    GLint arrayBuffer;
    GLint activeTexture;
    GLint renderbuffer;
    GLint tex[4];
    GLint sampler[4];
    GLboolean colorMask[4];
    GLboolean blend;
    GLboolean depth;
    GLboolean cull;
    GLboolean scissor;
    GLboolean stencil;
    int attribCount;
    MGAttribState attrib[16];
} MGGLState;

typedef struct {
    GLuint tex;
    GLuint fbo;
    int texW;
    int texH;
} MGBlurPoolSlot;

#define MG_BLUR_POOL_SLOTS 4
#define MG_BLUR_POOL_PAIRS 2

static _Atomic int sPhysicalInstalled = 0;
static _Atomic int sActive = 0;
static _Atomic int sWantUninstall = 0;
static _Atomic int sReleasePending = 0;
static _Atomic int sBypassed = 0;
static _Atomic int sInHook = 0;
static _Atomic uint32_t sPresentHookCalls = 0; // R165：钩子被调用次数（0=游戏没走 EAGLView presentFramebuffer）
static _Atomic uint32_t sContextPresentHookCalls = 0; // R173：EAGLContext presentRenderbuffer: 调用次数
static _Atomic int sContextPresentInstalled = 0;
static Method sContextPresentMethod = NULL;
static IMP sContextPresentOrig = NULL;
static _Atomic int sLastHookHadCtx = 0;
static _Atomic int sLastHookFBO = -999;
// R174：presentRenderbuffer: 提前路径解析出的入口帧（-1=未解析成功）
static _Atomic int sLastContextFBO = -999;
static _Atomic int sLastContextW = 0;
static _Atomic int sLastContextH = 0;
static NSString *sLastInstallFail = nil; // R167：最近一次安装失败原因（主线程写/读）
static _Atomic int sFailCount = 0;

static Method sMethod = NULL;
static IMP sOrigIMP = NULL;
static SEL sContextSEL = NULL;
static IMP sContextIMP = NULL;
static void *sLastCtx = NULL;

static GLuint gProg = 0, gVBO = 0;
static GLint gAttrPos = -1, gAttrUV = -1;
static GLint uSrc = -1, uAspect = -1, uDir = -1, uMotion = -1, uShutter = -1;
static GLint uFocusEnabled = -1, uFocus = -1, uFocusIntensity = -1, uSamples = -1;

static MGBlurPoolSlot gPool[MG_BLUR_POOL_SLOTS];
static int gEvictPair = 0;

static void MGGLESPresentHook(id self, SEL _cmd);
static BOOL MGGLESContextPresentHook(id self, SEL _cmd, NSUInteger target);
static void MGDestroyAllGL(void);

static void MGCallOrig(id self, SEL _cmd) {
    IMP orig = sOrigIMP;
    if (orig) {
        ((void (*)(id, SEL))orig)(self, _cmd);
    }
}

static void MGForgetAllNames(void) {
    gProg = 0; gVBO = 0;
    gAttrPos = gAttrUV = -1;
    uSrc = uAspect = uDir = uMotion = uShutter = -1;
    uFocusEnabled = uFocus = uFocusIntensity = uSamples = -1;
    for (int i = 0; i < MG_BLUR_POOL_SLOTS; i++) {
        gPool[i].tex = 0;
        gPool[i].fbo = 0;
        gPool[i].texW = 0;
        gPool[i].texH = 0;
    }
    gEvictPair = 0;
}

static void MGDestroyPoolSlot(int index) {
    if (index < 0 || index >= MG_BLUR_POOL_SLOTS) return;
    MGBlurPoolSlot *slot = &gPool[index];
    if (slot->fbo) { glDeleteFramebuffers(1, &slot->fbo); slot->fbo = 0; }
    if (slot->tex) { glDeleteTextures(1, &slot->tex); slot->tex = 0; }
    slot->texW = 0;
    slot->texH = 0;
}

static void MGDestroyTextureResources(void) {
    for (int i = 0; i < MG_BLUR_POOL_SLOTS; i++) MGDestroyPoolSlot(i);
    gEvictPair = 0;
}

static void MGDestroyAllGL(void) {
    MGDestroyTextureResources();
    if (gVBO) { glDeleteBuffers(1, &gVBO); gVBO = 0; }
    if (gProg) { glDeleteProgram(gProg); gProg = 0; }
    gAttrPos = gAttrUV = -1;
    uSrc = uAspect = uDir = uMotion = uShutter = -1;
    uFocusEnabled = uFocus = uFocusIntensity = uSamples = -1;
}

static GLuint MGCompileShader(GLenum type, const char *src) {
    GLuint sh = glCreateShader(type);
    if (!sh) return 0;
    glShaderSource(sh, 1, &src, NULL);
    glCompileShader(sh);
    GLint ok = 0;
    glGetShaderiv(sh, GL_COMPILE_STATUS, &ok);
    if (!ok) {
        char log[256] = {0};
        glGetShaderInfoLog(sh, sizeof(log), NULL, log);
        NSLog(@"[Calenor][MGGLES] shader compile failed: %s", log);
        glDeleteShader(sh);
        return 0;
    }
    return sh;
}

static BOOL MGEnsureProgram(void) {
    if (gProg) return YES;
    GLuint vs = MGCompileShader(GL_VERTEX_SHADER, kMGBlurVS);
    GLuint fs = MGCompileShader(GL_FRAGMENT_SHADER, kMGBlurFS);
    if (!vs || !fs) {
        if (vs) glDeleteShader(vs);
        if (fs) glDeleteShader(fs);
        return NO;
    }
    GLuint prog = glCreateProgram();
    if (!prog) { glDeleteShader(vs); glDeleteShader(fs); return NO; }
    glAttachShader(prog, vs);
    glAttachShader(prog, fs);
    glBindAttribLocation(prog, 0, "p");
    glBindAttribLocation(prog, 1, "uv");
    glLinkProgram(prog);
    glDeleteShader(vs);
    glDeleteShader(fs);
    GLint ok = 0;
    glGetProgramiv(prog, GL_LINK_STATUS, &ok);
    if (!ok) {
        char log[256] = {0};
        glGetProgramInfoLog(prog, sizeof(log), NULL, log);
        NSLog(@"[Calenor][MGGLES] program link failed: %s", log);
        glDeleteProgram(prog);
        return NO;
    }
    gAttrPos = glGetAttribLocation(prog, "p");
    gAttrUV = glGetAttribLocation(prog, "uv");
    uSrc = glGetUniformLocation(prog, "uSrc");
    uAspect = glGetUniformLocation(prog, "uAspect");
    uDir = glGetUniformLocation(prog, "uDir");
    uMotion = glGetUniformLocation(prog, "uMotion");
    uShutter = glGetUniformLocation(prog, "uShutter");
    uFocusEnabled = glGetUniformLocation(prog, "uFocusEnabled");
    uFocus = glGetUniformLocation(prog, "uFocus");
    uFocusIntensity = glGetUniformLocation(prog, "uFocusIntensity");
    uSamples = glGetUniformLocation(prog, "uSamples");
    if (gAttrPos < 0 || gAttrUV < 0 || uSrc < 0 || uAspect < 0 || uDir < 0 ||
        uMotion < 0 || uShutter < 0 || uFocusEnabled < 0 || uFocus < 0 ||
        uFocusIntensity < 0 || uSamples < 0) {
        glDeleteProgram(prog);
        gAttrPos = gAttrUV = -1;
        uSrc = uAspect = uDir = uMotion = uShutter = -1;
        uFocusEnabled = uFocus = uFocusIntensity = uSamples = -1;
        return NO;
    }
    static const GLfloat verts[24] = {
        -1.0f, -1.0f, 0.0f, 0.0f,
         1.0f, -1.0f, 1.0f, 0.0f,
        -1.0f,  1.0f, 0.0f, 1.0f,
        -1.0f,  1.0f, 0.0f, 1.0f,
         1.0f, -1.0f, 1.0f, 0.0f,
         1.0f,  1.0f, 1.0f, 1.0f
    };
    GLuint vbo = 0;
    glGenBuffers(1, &vbo);
    if (!vbo) { glDeleteProgram(prog); return NO; }
    glBindBuffer(GL_ARRAY_BUFFER, vbo);
    glBufferData(GL_ARRAY_BUFFER, sizeof(verts), verts, GL_STATIC_DRAW);
    glBindBuffer(GL_ARRAY_BUFFER, 0);
    if (glGetError() != GL_NO_ERROR) {
        glDeleteBuffers(1, &vbo);
        glDeleteProgram(prog);
        return NO;
    }
    gVBO = vbo;
    gProg = prog;
    return YES;
}

static GLuint MGMakeTexture(int w, int h) {
    GLuint tex = 0;
    glGenTextures(1, &tex);
    if (!tex) return 0;
    glBindTexture(GL_TEXTURE_2D, tex);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, w, h, 0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
    if (glGetError() != GL_NO_ERROR) {
        glDeleteTextures(1, &tex);
        return 0;
    }
    return tex;
}

static GLuint MGMakeFBO(GLuint tex) {
    if (!tex) return 0;
    GLuint fbo = 0;
    glGenFramebuffers(1, &fbo);
    if (!fbo) return 0;
    glBindFramebuffer(GL_FRAMEBUFFER, fbo);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, tex, 0);
    GLenum status = glCheckFramebufferStatus(GL_FRAMEBUFFER);
    if (status != GL_FRAMEBUFFER_COMPLETE) {
        glBindFramebuffer(GL_FRAMEBUFFER, 0);
        glDeleteFramebuffers(1, &fbo);
        return 0;
    }
    return fbo;
}

// 纹理池：按 2 个纹理为一对（src=当前帧降采样，dst=合成输出）复用；最多保留
// 普通半分辨率与性能 1/4 分辨率两对，运行期不逐帧 glGenTextures / glTexImage2D。
static BOOL MGEnsurePoolPair(int w, int h, int divisor, int *outSrc, int *outDst) {
    int targetW = (w + divisor - 1) / divisor;
    int targetH = (h + divisor - 1) / divisor;
    if (targetW < 1) targetW = 1;
    if (targetH < 1) targetH = 1;
    for (int pair = 0; pair < MG_BLUR_POOL_PAIRS; pair++) {
        int i0 = pair * 2, i1 = i0 + 1;
        if (gPool[i0].tex && gPool[i0].fbo && gPool[i1].tex && gPool[i1].fbo &&
            gPool[i0].texW == targetW && gPool[i0].texH == targetH &&
            gPool[i1].texW == targetW && gPool[i1].texH == targetH) {
            if (outSrc) *outSrc = i0;
            if (outDst) *outDst = i1;
            return YES;
        }
    }
    int victimPair = -1;
    for (int pair = 0; pair < MG_BLUR_POOL_PAIRS; pair++) {
        int i0 = pair * 2, i1 = i0 + 1;
        if (!gPool[i0].tex || !gPool[i0].fbo || !gPool[i1].tex || !gPool[i1].fbo) {
            victimPair = pair;
            break;
        }
    }
    if (victimPair < 0) {
        victimPair = gEvictPair % MG_BLUR_POOL_PAIRS;
        gEvictPair = (gEvictPair + 1) % MG_BLUR_POOL_PAIRS;
    }
    int i0 = victimPair * 2, i1 = i0 + 1;
    MGDestroyPoolSlot(i0);
    MGDestroyPoolSlot(i1);
    GLuint tex0 = MGMakeTexture(targetW, targetH);
    GLuint fbo0 = MGMakeFBO(tex0);
    GLuint tex1 = MGMakeTexture(targetW, targetH);
    GLuint fbo1 = MGMakeFBO(tex1);
    if (!tex0 || !fbo0 || !tex1 || !fbo1) {
        if (fbo0) glDeleteFramebuffers(1, &fbo0);
        if (tex0) glDeleteTextures(1, &tex0);
        if (fbo1) glDeleteFramebuffers(1, &fbo1);
        if (tex1) glDeleteTextures(1, &tex1);
        return NO;
    }
    gPool[i0].tex = tex0; gPool[i0].fbo = fbo0; gPool[i0].texW = targetW; gPool[i0].texH = targetH;
    gPool[i1].tex = tex1; gPool[i1].fbo = fbo1; gPool[i1].texW = targetW; gPool[i1].texH = targetH;
    if (outSrc) *outSrc = i0;
    if (outDst) *outDst = i1;
    return YES;
}

static void MGSaveGLState(MGGLState *s) {
    memset(s, 0, sizeof(*s));
    glGetIntegerv(GL_READ_FRAMEBUFFER_BINDING, &s->readFBO);
    glGetIntegerv(GL_DRAW_FRAMEBUFFER_BINDING, &s->drawFBO);
    glGetIntegerv(GL_VIEWPORT, s->viewport);
    glGetIntegerv(GL_CURRENT_PROGRAM, &s->program);
    glGetIntegerv(GL_ARRAY_BUFFER_BINDING, &s->arrayBuffer);
    glGetIntegerv(GL_ACTIVE_TEXTURE, &s->activeTexture);
    glGetIntegerv(GL_RENDERBUFFER_BINDING, &s->renderbuffer);
    for (int i = 0; i < 4; i++) {
        glActiveTexture(GL_TEXTURE0 + (GLenum)i);
        glGetIntegerv(GL_TEXTURE_BINDING_2D, &s->tex[i]);
        glGetIntegerv(GL_SAMPLER_BINDING, &s->sampler[i]);
    }
    glGetBooleanv(GL_COLOR_WRITEMASK, s->colorMask);
    s->blend = glIsEnabled(GL_BLEND);
    s->depth = glIsEnabled(GL_DEPTH_TEST);
    s->cull = glIsEnabled(GL_CULL_FACE);
    s->scissor = glIsEnabled(GL_SCISSOR_TEST);
    s->stencil = glIsEnabled(GL_STENCIL_TEST);
    GLint maxAttribs = 0;
    glGetIntegerv(GL_MAX_VERTEX_ATTRIBS, &maxAttribs);
    if (maxAttribs < 1) maxAttribs = 8;
    if (maxAttribs > 16) maxAttribs = 16;
    s->attribCount = (int)maxAttribs;
    for (int i = 0; i < s->attribCount; i++) {
        MGAttribState *a = &s->attrib[i];
        glGetVertexAttribiv((GLuint)i, GL_VERTEX_ATTRIB_ARRAY_ENABLED, &a->enabled);
        glGetVertexAttribiv((GLuint)i, GL_VERTEX_ATTRIB_ARRAY_SIZE, &a->size);
        glGetVertexAttribiv((GLuint)i, GL_VERTEX_ATTRIB_ARRAY_TYPE, &a->type);
        glGetVertexAttribiv((GLuint)i, GL_VERTEX_ATTRIB_ARRAY_NORMALIZED, &a->normalized);
        glGetVertexAttribiv((GLuint)i, GL_VERTEX_ATTRIB_ARRAY_STRIDE, &a->stride);
        glGetVertexAttribiv((GLuint)i, GL_VERTEX_ATTRIB_ARRAY_BUFFER_BINDING, &a->buffer);
        a->pointer = NULL;
        glGetVertexAttribPointerv((GLuint)i, GL_VERTEX_ATTRIB_ARRAY_POINTER, &a->pointer);
    }
}

static void MGRestoreGLState(const MGGLState *s) {
    for (int i = 0; i < s->attribCount; i++) {
        const MGAttribState *a = &s->attrib[i];
        if (a->enabled) {
            glEnableVertexAttribArray((GLuint)i);
            glBindBuffer(GL_ARRAY_BUFFER, (GLuint)a->buffer);
            glVertexAttribPointer((GLuint)i, a->size, (GLenum)a->type,
                                  a->normalized ? GL_TRUE : GL_FALSE,
                                  a->stride, a->pointer);
        } else {
            glDisableVertexAttribArray((GLuint)i);
        }
    }
    glBindFramebuffer(GL_READ_FRAMEBUFFER, (GLuint)s->readFBO);
    glBindFramebuffer(GL_DRAW_FRAMEBUFFER, (GLuint)s->drawFBO);
    glViewport(s->viewport[0], s->viewport[1], s->viewport[2], s->viewport[3]);
    glUseProgram((GLuint)s->program);
    glBindBuffer(GL_ARRAY_BUFFER, (GLuint)s->arrayBuffer);
    glBindRenderbuffer(GL_RENDERBUFFER, (GLuint)s->renderbuffer);
    for (int i = 0; i < 4; i++) {
        glActiveTexture(GL_TEXTURE0 + (GLenum)i);
        glBindTexture(GL_TEXTURE_2D, (GLuint)s->tex[i]);
        glBindSampler((GLuint)i, (GLuint)s->sampler[i]);
    }
    glActiveTexture((GLenum)s->activeTexture);
    glColorMask(s->colorMask[0], s->colorMask[1], s->colorMask[2], s->colorMask[3]);
    if (s->blend) glEnable(GL_BLEND); else glDisable(GL_BLEND);
    if (s->depth) glEnable(GL_DEPTH_TEST); else glDisable(GL_DEPTH_TEST);
    if (s->cull) glEnable(GL_CULL_FACE); else glDisable(GL_CULL_FACE);
    if (s->scissor) glEnable(GL_SCISSOR_TEST); else glDisable(GL_SCISSOR_TEST);
    if (s->stencil) glEnable(GL_STENCIL_TEST); else glDisable(GL_STENCIL_TEST);
}

static void MGDrainGLErrors(void) {
    for (int i = 0; i < 16; i++) {
        if (glGetError() == GL_NO_ERROR) break;
    }
}

static void MGNoteFailure(void) {
    int fails = atomic_fetch_add_explicit(&sFailCount, 1, memory_order_relaxed) + 1;
    if (fails >= 3) atomic_store_explicit(&sBypassed, 1, memory_order_release);
}

// R174：帧钩子（presentRenderbuffer: 提前路径）。
// R173 的兜底在 present 调用"之后"取 GL_DRAW_FRAMEBUFFER_BINDING：而渲染器在 present 前通常把目标
// renderbuffer 绑到自己的 FBO 上，present 返回时 FBO 可能已解绑/换绑 → 入口 FBO=0、深度附件已没了。
// 现在改为在调用原 present 之前：
//   1) 用 [ctx renderbuffer] 拿本次要 present 的 renderbuffer（presentRenderbuffer: 的 target 默认
//      GL_RENDERBUFFER，system 实现按当前绑定的 renderbuffer 的 target 解释，故传 GL_RENDERBUFFER 查出来）；
//   2) 依次在 READ / DRAW 绑定里找"COLOR_ATTACHMENT0 就是这个 renderbuffer"的那个 FBO；
//   3) 在该 FBO 上、该 renderbuffer 自己的像素尺寸(renderbufferWidth/Height)内画雾/击杀特效；
//   4) 完整恢复 GL 状态（含 renderbuffer 绑定与 default framebuffer 区分）后再调用原 present。
// 找不到时保持透传（零 GL 工作），不猜 FBO 0。
static BOOL MGResolveRenderbufferFBO(EAGLContext *ctx, int *outFBO, int *outW, int *outH) {
    if (!ctx) return NO;
    SEL rbSel = NSSelectorFromString(@"renderbuffer");
    if (!rbSel || ![ctx respondsToSelector:rbSel]) return NO;
    // EAGLContext.renderbuffer 声明为 - (GLuint)renderbuffer，返回标量：
    // 用 objc_msgSend 的 NSUInteger 返回版本取，避免 performSelector 对整型返回的未定义行为。
    typedef NSUInteger (*MGRbFn)(id, SEL);
    GLint rb = (GLint)((MGRbFn)objc_msgSend)(ctx, rbSel);
    if (rb <= 0) return NO;

    GLint oldRead = 0, oldDraw = 0, oldRbBinding = 0;
    glGetIntegerv(GL_READ_FRAMEBUFFER_BINDING, &oldRead);
    glGetIntegerv(GL_DRAW_FRAMEBUFFER_BINDING, &oldDraw);
    glGetIntegerv(GL_RENDERBUFFER_BINDING, &oldRbBinding);

    int foundFBO = -1;
    for (int pass = 0; pass < 2 && foundFBO < 0; pass++) {
        GLuint fbo = (GLuint)(pass == 0 ? oldDraw : oldRead);
        if (fbo == 0) continue; // 默认帧缓冲不可能挂 GL 的 renderbuffer 对象
        glBindFramebuffer(GL_FRAMEBUFFER, fbo);
        GLint attachType = GL_NONE, attachName = 0;
        glGetFramebufferAttachmentParameteriv(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0,
                                              GL_FRAMEBUFFER_ATTACHMENT_OBJECT_TYPE, &attachType);
        if (glGetError() != GL_NO_ERROR) continue;
        if (attachType != GL_RENDERBUFFER) continue;
        glGetFramebufferAttachmentParameteriv(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0,
                                              GL_FRAMEBUFFER_ATTACHMENT_OBJECT_NAME, &attachName);
        if (glGetError() != GL_NO_ERROR) continue;
        if (attachName == rb) foundFBO = (int)fbo;
    }
    glBindFramebuffer(GL_READ_FRAMEBUFFER, (GLuint)oldRead);
    glBindFramebuffer(GL_DRAW_FRAMEBUFFER, (GLuint)oldDraw);
    if (foundFBO < 0) return NO;

    // renderbuffer 像素尺寸（drawable 尺寸；view 的 backing 尺寸是 2x 的话这里才是真值）
    glBindRenderbuffer(GL_RENDERBUFFER, (GLuint)rb);
    GLint rw = 0, rh = 0;
    glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_WIDTH, &rw);
    glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_HEIGHT, &rh);
    glBindRenderbuffer(GL_RENDERBUFFER, (GLuint)oldRbBinding);
    for (int i = 0; i < 8; i++) { if (glGetError() == GL_NO_ERROR) break; }
    if (rw < 2 || rh < 2) return NO;
    *outFBO = foundFBO;
    *outW = (int)rw;
    *outH = (int)rh;
    return YES;
}

static BOOL MGGLESContextPresentHook(id self, SEL _cmd, NSUInteger target) {
    atomic_fetch_add_explicit(&sContextPresentHookCalls, 1, memory_order_relaxed);
    if (atomic_load_explicit(&sPresentHookCalls, memory_order_relaxed) == 0 &&
        atomic_load_explicit(&sPhysicalInstalled, memory_order_acquire) &&
        atomic_exchange_explicit(&sInHook, 1, memory_order_acq_rel) == 0) {
        EAGLContext *ctx = (EAGLContext *)self;
        [EAGLContext setCurrentContext:ctx];
        CalenorVolumeFogHousekeep();
        MGRenderStateMarkPresentSeen();
        BOOL volfogWanted = CalenorVolumeFogShouldRender();
        BOOL killfxWanted = CalenorKillFXShouldRender();
        BOOL apWanted = CalenorAttackParticlesShouldRender();
        if (volfogWanted || killfxWanted || apWanted) {
            int fbo = -1, w = 0, h = 0;
            if (MGResolveRenderbufferFBO(ctx, &fbo, &w, &h)) {
                atomic_store_explicit(&sLastContextFBO, fbo, memory_order_relaxed);
                atomic_store_explicit(&sLastContextW, w, memory_order_relaxed);
                atomic_store_explicit(&sLastContextH, h, memory_order_relaxed);
                MGGLState saved;
                MGSaveGLState(&saved);
                if (volfogWanted) {
                    CalenorVolumeFogNoteValidPath();
                    CalenorVolumeFogRender(fbo, 0, 0, w, h);
                }
                if (killfxWanted) {
                    CalenorKillFXRender(fbo, 0, 0, w, h);
                }
                if (apWanted) {
                    CalenorAttackParticlesRender(fbo, 0, 0, w, h);
                }
                MGRestoreGLState(&saved);
            } else {
                atomic_store_explicit(&sLastContextFBO, -1, memory_order_relaxed);
            }
        }
        atomic_store_explicit(&sInHook, 0, memory_order_release);
    }
    IMP orig = sContextPresentOrig;
    if (orig) return ((BOOL (*)(id, SEL, NSUInteger))orig)(self, _cmd, target);
    return NO;
}

static BOOL MGInstallContextPresentHook(void) {
    if (atomic_load_explicit(&sContextPresentInstalled, memory_order_acquire)) return YES;
    Class cls = NSClassFromString(@"EAGLContext");
    if (!cls) return NO;
    Method m = class_getInstanceMethod(cls, sel_registerName("presentRenderbuffer:"));
    if (!m) return NO;
    IMP orig = method_getImplementation(m);
    if (orig == (IMP)MGGLESContextPresentHook) {
        atomic_store_explicit(&sContextPresentInstalled, 1, memory_order_release);
        return YES;
    }
    sContextPresentMethod = m;
    sContextPresentOrig = orig;
    method_setImplementation(m, (IMP)MGGLESContextPresentHook);
    atomic_store_explicit(&sContextPresentInstalled, 1, memory_order_release);
    return YES;
}

static void MGGLESPresentHook(id self, SEL _cmd) {
    atomic_fetch_add_explicit(&sPresentHookCalls, 1, memory_order_relaxed);
    if (!atomic_load_explicit(&sPhysicalInstalled, memory_order_acquire)) {
        MGCallOrig(self, _cmd);
        return;
    }
    if (atomic_exchange_explicit(&sInHook, 1, memory_order_acq_rel) != 0) {
        MGCallOrig(self, _cmd);
        return;
    }

    // R155：体积雾独立开关；与动态模糊共用同一个 presentFramebuffer 钩子，绝不二次替换 IMP。
    BOOL killfxWanted = CalenorKillFXShouldRender();
    BOOL volfogWanted = CalenorVolumeFogShouldRender();
    BOOL apWanted = CalenorAttackParticlesShouldRender();

    EAGLContext *ctx = nil;
    if (sContextIMP && sContextSEL) {
        void *ctxRaw = ((void *(*)(id, SEL))sContextIMP)(self, sContextSEL);
        if (ctxRaw) ctx = (__bridge EAGLContext *)ctxRaw;
    }
    if (!ctx) ctx = [EAGLContext currentContext]; // R170：无 view.context 时的回退

    // 卸载请求：在渲染线程持有上下文时释放 GL 并还原 IMP（主线程不碰 GL 删除）。
    // 若体积雾仍在用同一钩子，则取消卸载，只让动态模糊停用。
    if (atomic_load_explicit(&sWantUninstall, memory_order_acquire)) {
        if (CalenorVolumeFogIsEnabled() || killfxWanted || apWanted) {
            atomic_store_explicit(&sWantUninstall, 0, memory_order_release);
        } else {
            if (ctx) {
                [EAGLContext setCurrentContext:ctx];
                void *ctxPtr = (__bridge void *)ctx;
                if (sLastCtx == ctxPtr) MGDestroyAllGL();
                else MGForgetAllNames();
                sLastCtx = NULL;
                // R155：体积雾 GL 资源也只能在渲染线程、上下文 current 时释放
                CalenorVolumeFogHousekeep();
                CalenorVolumeFogReleaseGL();
            } else {
                MGForgetAllNames();
            }
            Method m = sMethod;
            IMP orig = sOrigIMP;
            if (m && orig && method_getImplementation(m) == (IMP)MGGLESPresentHook) {
                method_setImplementation(m, orig);
            }
            sMethod = NULL;
            sOrigIMP = NULL;
            atomic_store_explicit(&sPhysicalInstalled, 0, memory_order_release);
            atomic_store_explicit(&sWantUninstall, 0, memory_order_release);
            atomic_store_explicit(&sActive, 0, memory_order_release);
            if (orig) ((void (*)(id, SEL))orig)(self, _cmd);
            atomic_store_explicit(&sInHook, 0, memory_order_release);
            return;
        }
    }

    if (!ctx) {
        MGCallOrig(self, _cmd);
        atomic_store_explicit(&sInHook, 0, memory_order_release);
        return;
    }
    atomic_store_explicit(&sLastHookHadCtx, 1, memory_order_relaxed);
    [EAGLContext setCurrentContext:ctx];
    CalenorVolumeFogHousekeep();
    MGRenderStateMarkPresentSeen();

    BOOL active = atomic_load_explicit(&sActive, memory_order_acquire) != 0 &&
                  atomic_load_explicit(&sBypassed, memory_order_acquire) == 0 &&
                  !MGRenderStateIsBypassed() && MGRenderStateIsActive();
    if (!active && !killfxWanted && !volfogWanted && !apWanted) {
        MGCallOrig(self, _cmd);
        atomic_store_explicit(&sInHook, 0, memory_order_release);
        return;
    }

    GLint oldFBO = 0;
    glGetIntegerv(GL_DRAW_FRAMEBUFFER_BINDING, &oldFBO);
    atomic_store_explicit(&sLastHookFBO, (int)oldFBO, memory_order_relaxed);
    GLint samples = 0;
    glGetIntegerv(GL_SAMPLES, &samples);
    GLint vp[4] = {0, 0, 0, 0};
    glGetIntegerv(GL_VIEWPORT, vp);
    GLint major = 0;
    glGetIntegerv(GL_MAJOR_VERSION, &major);
    GLint maxTex = 0;
    glGetIntegerv(GL_MAX_TEXTURE_SIZE, &maxTex);
    MGDrainGLErrors();

    int vx = vp[0], vy = vp[1], w = vp[2], h = vp[3];
    BOOL glBaseOK = (major >= 3 && w >= 2 && h >= 2 && maxTex > 0 && w <= maxTex && h <= maxTex);
    if (!glBaseOK) {
        MGCallOrig(self, _cmd);
        atomic_store_explicit(&sInHook, 0, memory_order_release);
        return;
    }
    if (volfogWanted) {
        CalenorVolumeFogNoteValidPath();
    }
    // R160：入口 FBO=0 或 MSAA 时，动态模糊通道不能做颜色拷贝；但体积雾改成直接写入口 FBO，
    // 不再依赖颜色/深度拷贝。旧逻辑会在这里把雾一起挡掉，6.4 秒后回退成屏幕 CALayer 贴图雾。
    if (oldFBO == 0 || samples > 0) {
        if (volfogWanted) {
            CalenorVolumeFogRender((int)oldFBO, vx, vy, w, h);
        }
        if (killfxWanted) {
            CalenorKillFXRender((int)oldFBO, vx, vy, w, h);
        }
        if (apWanted) {
            CalenorAttackParticlesRender((int)oldFBO, vx, vy, w, h);
        }
        MGCallOrig(self, _cmd);
        atomic_store_explicit(&sInHook, 0, memory_order_release);
        return;
    }

    // ---- 读取相机运动 / 聚焦参数（全部原子量；渲染线程不做 ObjC/堆分配） ----
    double intensity = MGRenderStateIntensity();
    double testPhase = MGRenderStateTestPhase();
    double dirX = 1.0, dirY = 0.0, motion = 0.0, shutter = 0.0;
    if (testPhase >= 0.0) {
        double ang = testPhase * 2.0 * M_PI;
        dirX = cos(ang);
        dirY = sin(ang);
        motion = 1.0;
        shutter = 0.85;
    } else if (intensity > 0.001) {
        dirX = MGRenderStateDirectionX();
        dirY = MGRenderStateDirectionY();
        double mag = hypot(dirX, dirY);
        if (mag < 1e-4) {
            double rx = MGRenderStateDeltaYaw() * MGRenderStateFocalX() * MGRenderStateAspect();
            double ry = MGRenderStateDeltaPitch() * MGRenderStateFocalY();
            dirX = -rx;
            dirY = -ry;
            mag = hypot(dirX, dirY);
        }
        if (mag > 1e-5) {
            dirX /= mag;
            dirY /= mag;
        } else {
            dirX = 1.0;
            dirY = 0.0;
        }
        motion = intensity;
        if (!isfinite(motion) || motion < 0.0) motion = 0.0;
        if (motion > 1.0) motion = 1.0;
        shutter = MGRenderStateShutterPxLast();
        if (!isfinite(shutter) || shutter < 0.18) shutter = fmax(0.35, motion * 0.75);
        if (shutter < 0.0) shutter = 0.0;
        if (shutter > 1.0) shutter = 1.0;
    }
    if (!isfinite(dirX) || !isfinite(dirY)) { dirX = 1.0; dirY = 0.0; }

    double focusIntensity = MGRenderStateFocusIntensity();
    BOOL focusActive = MGRenderStateFocusEnabled() && focusIntensity > 0.001;
    double focusRadius = MGRenderStateFocusRadius();
    double focusFeather = MGRenderStateFocusFeather();
    if (!isfinite(focusRadius)) focusRadius = 0.15;
    if (focusRadius < 0.01) focusRadius = 0.01;
    if (focusRadius > 0.60) focusRadius = 0.60;
    if (!isfinite(focusFeather)) focusFeather = 0.06;
    if (focusFeather < 0.01) focusFeather = 0.01;
    if (focusFeather > 0.30) focusFeather = 0.30;
    if (!isfinite(focusIntensity) || focusIntensity < 0.0) focusIntensity = 0.0;
    if (focusIntensity > 1.0) focusIntensity = 1.0;

    if (!active || (motion <= 0.001 && !focusActive)) active = NO;
    if (!active && !killfxWanted && !volfogWanted && !apWanted) {
        MGCallOrig(self, _cmd);
        atomic_store_explicit(&sInHook, 0, memory_order_release);
        return;
    }

    MGGLState saved;
    MGSaveGLState(&saved);

    if (active) {
    void *ctxPtr = (__bridge void *)ctx;
    BOOL ok = YES;
    if (sLastCtx != ctxPtr) {
        MGForgetAllNames();
        sLastCtx = ctxPtr;
    }
    if (atomic_exchange_explicit(&sReleasePending, 0, memory_order_acq_rel)) {
        MGDestroyAllGL();
        sLastCtx = ctxPtr;
    }
    if (!MGEnsureProgram()) ok = NO;

    BOOL perf = MGRenderStateBlurPerformanceMode();
    int divisor = perf ? 4 : 2;
    int sampleCount = perf ? 5 : 7;
    int publishedSamples = MGRenderStateBlurSampleCount();
    if (publishedSamples >= 5 && publishedSamples <= 9) sampleCount = publishedSamples;
    int srcSlot = -1, dstSlot = -1;
    if (ok && !MGEnsurePoolPair(w, h, divisor, &srcSlot, &dstSlot)) ok = NO;

    BOOL failed = NO;
    if (ok && srcSlot >= 0 && dstSlot >= 0) {
        MGBlurPoolSlot *src = &gPool[srcSlot];
        MGBlurPoolSlot *dst = &gPool[dstSlot];
        // 进入自定义 pass 前统一测试态：关混合/深度/剔除/裁剪/模板，全颜色写。
        glDisable(GL_BLEND);
        glDisable(GL_DEPTH_TEST);
        glDisable(GL_CULL_FACE);
        glDisable(GL_SCISSOR_TEST);
        glDisable(GL_STENCIL_TEST);
        glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE);

        // 1) 捕获入口 FBO 视口区域 → 纹理池输入槽（普通半分辨率 / 性能 1/4，LINEAR 降采样）。
        glBindFramebuffer(GL_READ_FRAMEBUFFER, (GLuint)oldFBO);
        glBindFramebuffer(GL_DRAW_FRAMEBUFFER, src->fbo);
        glBlitFramebuffer(vx, vy, vx + w, vy + h, 0, 0, src->texW, src->texH,
                          GL_COLOR_BUFFER_BIT, GL_LINEAR);
        if (glGetError() != GL_NO_ERROR) {
            MGDrainGLErrors();
            failed = YES;
        }

        // 2) 单次降采样合成：输出槽同分辨率；动态模糊+聚焦共用 5/7/9 采样，不跑全分辨率 fragment shader。
        if (!failed) {
            glBindFramebuffer(GL_FRAMEBUFFER, dst->fbo);
            glViewport(0, 0, dst->texW, dst->texH);
            glUseProgram(gProg);
            glActiveTexture(GL_TEXTURE0);
            glBindTexture(GL_TEXTURE_2D, src->tex);
            glBindSampler(0, 0);
            glUniform1i(uSrc, 0);
            float aspect = h > 0 ? (float)w / (float)h : 1.0f;
            glUniform1f(uAspect, aspect);
            glUniform2f(uDir, (float)dirX, (float)dirY);
            glUniform1f(uMotion, (float)motion);
            glUniform1f(uShutter, (float)shutter);
            glUniform1f(uFocusEnabled, focusActive ? 1.0f : 0.0f);
            glUniform4f(uFocus, 0.5f, 0.5f, (float)focusRadius, (float)focusFeather);
            glUniform1f(uFocusIntensity, (float)focusIntensity);
            glUniform1f(uSamples, (float)sampleCount);

            glBindBuffer(GL_ARRAY_BUFFER, gVBO);
            glEnableVertexAttribArray((GLuint)gAttrPos);
            glVertexAttribPointer((GLuint)gAttrPos, 2, GL_FLOAT, GL_FALSE, 16, (const void *)0);
            glEnableVertexAttribArray((GLuint)gAttrUV);
            glVertexAttribPointer((GLuint)gAttrUV, 2, GL_FLOAT, GL_FALSE, 16, (const void *)8);
            glDrawArrays(GL_TRIANGLES, 0, 6);
            GLenum derr = glGetError();
            glDisableVertexAttribArray((GLuint)gAttrPos);
            glDisableVertexAttribArray((GLuint)gAttrUV);
            if (derr != GL_NO_ERROR) {
                MGDrainGLErrors();
                failed = YES;
            }
        }

        // 3) 单次 LINEAR 放大写回入口 FBO 视口（GPU 拷贝，不再全屏采样）。
        if (!failed) {
            glBindFramebuffer(GL_READ_FRAMEBUFFER, dst->fbo);
            glBindFramebuffer(GL_DRAW_FRAMEBUFFER, (GLuint)oldFBO);
            glBlitFramebuffer(0, 0, dst->texW, dst->texH, vx, vy, vx + w, vy + h,
                              GL_COLOR_BUFFER_BIT, GL_LINEAR);
            if (glGetError() != GL_NO_ERROR) {
                MGDrainGLErrors();
                failed = YES;
            }
        }
        if (!failed) {
            atomic_store_explicit(&sFailCount, 0, memory_order_relaxed);
            MGRenderStateSetEncoderDispatched(YES);
            MGRenderStateMarkHeartbeat();
            MGRenderStateSetEntryFramebuffer((int)oldFBO);
            MGRenderStateSetCompositeFramebuffer((int)oldFBO);
            MGRenderStateSetCompositeTargetNonDefault(oldFBO != 0);
        } else {
            MGNoteFailure();
        }
    } else {
        MGNoteFailure();
    }
    } // if (active)

    if (volfogWanted) {
        CalenorVolumeFogRender((int)oldFBO, vx, vy, w, h);
    }
    if (killfxWanted) {
        CalenorKillFXRender((int)oldFBO, vx, vy, w, h);
    }
    if (apWanted) {
        CalenorAttackParticlesRender((int)oldFBO, vx, vy, w, h);
    }

    MGRestoreGLState(&saved);
    MGCallOrig(self, _cmd);
    atomic_store_explicit(&sInHook, 0, memory_order_release);
}

BOOL MGGLESBlurInstall(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ MGGLESBlurInstall(); });
        return NO;
    }
    if (atomic_load_explicit(&sPhysicalInstalled, memory_order_acquire)) {
        atomic_store_explicit(&sWantUninstall, 0, memory_order_release);
        return YES;
    }
    Class cls = NSClassFromString(@"EAGLView");
    if (!cls) {
        sLastInstallFail = @"未找到 EAGLView";
        MGRenderStateSetStatus(@"动态模糊：未找到 EAGLView，回退覆盖层");
        return NO;
    }
    SEL sel = sel_registerName("presentFramebuffer");
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) {
        sLastInstallFail = @"presentFramebuffer 方法缺失";
        MGRenderStateSetStatus(@"动态模糊：presentFramebuffer 方法缺失，回退覆盖层");
        return NO;
    }
    // R170：OpenGL 渲染器已确认。EAGLView 没有 context 方法时不再拒绝安装：
    // presentFramebuffer 时先尝试取 view.context，取不到就用 [EAGLContext currentContext]。
    SEL ctxSel = NSSelectorFromString(@"context");
    Method ctxMethod = ctxSel ? class_getInstanceMethod(cls, ctxSel) : NULL;
    IMP ctxIMP = ctxMethod ? method_getImplementation(ctxMethod) : NULL;
    IMP orig = method_getImplementation(m);
    if (orig == (IMP)MGGLESPresentHook) {
        atomic_store_explicit(&sPhysicalInstalled, 1, memory_order_release);
        atomic_store_explicit(&sWantUninstall, 0, memory_order_release);
        return YES;
    }
    const char *enc = method_getTypeEncoding(m);
    if (enc && enc[0] != 'v') {
        sLastInstallFail = [NSString stringWithFormat:@"presentFramebuffer 返回类型异常(%s)", enc ?: "?"];
        MGRenderStateSetStatus(@"动态模糊：presentFramebuffer 返回类型异常，回退覆盖层");
        return NO;
    }
    sMethod = m;
    sOrigIMP = orig;
    sContextSEL = ctxSel;
    sContextIMP = ctxIMP;
    method_setImplementation(m, (IMP)MGGLESPresentHook);
    atomic_store_explicit(&sPhysicalInstalled, 1, memory_order_release);
    atomic_store_explicit(&sWantUninstall, 0, memory_order_release);
    atomic_store_explicit(&sBypassed, 0, memory_order_release);
    atomic_store_explicit(&sFailCount, 0, memory_order_release);
    MGRenderStateSetHookInstalled(YES);
    MGRenderStateSetPath(@"gles_postprocess");
    sLastInstallFail = nil;
    MGInstallContextPresentHook();
    MGRenderStateSetStatus(@"动态模糊就绪：GLES 半分辨率池 + 单次合成（7 采样 / 性能 5 采样）");
    return YES;
}

void MGGLESBlurUninstall(void) {
    if (!atomic_load_explicit(&sPhysicalInstalled, memory_order_acquire)) return;
    atomic_store_explicit(&sActive, 0, memory_order_release);
    // R155：体积雾还在用同一钩子时不卸载，避免把体积雾的 presentFramebuffer 钩子一起拆掉。
    if (CalenorVolumeFogIsEnabled() || CalenorKillFXShouldRender() || CalenorAttackParticlesShouldRender()) {
        return;
    }
    atomic_store_explicit(&sWantUninstall, 1, memory_order_release);
    MGRenderStateSetHookInstalled(NO);
}

BOOL MGGLESBlurIsInstalled(void) {
    return atomic_load_explicit(&sPhysicalInstalled, memory_order_acquire) &&
           !atomic_load_explicit(&sWantUninstall, memory_order_acquire);
}

BOOL MGGLESBlurIsActive(void) {
    return MGGLESBlurIsInstalled() &&
           atomic_load_explicit(&sActive, memory_order_acquire) &&
           !atomic_load_explicit(&sBypassed, memory_order_acquire);
}

BOOL MGGLESBlurIsBypassed(void) {
    return atomic_load_explicit(&sBypassed, memory_order_acquire) != 0;
}

void MGGLESBlurSetActive(BOOL active) {
    if (active) {
        atomic_store_explicit(&sWantUninstall, 0, memory_order_release);
        atomic_store_explicit(&sActive, 1, memory_order_release);
    } else {
        atomic_store_explicit(&sActive, 0, memory_order_release);
    }
}

void MGGLESBlurRequestReleaseResources(void) {
    if (atomic_load_explicit(&sPhysicalInstalled, memory_order_acquire)) {
        atomic_store_explicit(&sReleasePending, 1, memory_order_release);
    }
}

void MGGLESBlurResetHistory(void) {
    // 新版只用当前帧（无历史环），保留符号兼容旧调用方。
}

// ---- R155：体积雾共用钩子的开关与空闲释放 ----


void MGGLESBlurReleaseHookIfIdle(void) {
    if (!atomic_load_explicit(&sPhysicalInstalled, memory_order_acquire)) return;
    if (atomic_load_explicit(&sActive, memory_order_acquire)) return;
    if (CalenorVolumeFogIsEnabled()) return;
    if (CalenorKillFXShouldRender()) return;
    if (CalenorAttackParticlesShouldRender()) return;
    atomic_store_explicit(&sWantUninstall, 1, memory_order_release);
    MGRenderStateSetHookInstalled(NO);
}


static void MGScanViewsForRenderer(UIView *v, NSMutableSet<NSString *> *found, int depth) {
    if (!v || depth > 12 || found.count > 24) return;
    NSString *cn = NSStringFromClass(v.class);
    if (cn.length && ([cn containsString:@"MTKView"] || [cn containsString:@"EAGLView"] || [cn containsString:@"GLKView"] || [cn containsString:@"Metal"])) {
        [found addObject:cn];
    }
    NSString *ln = NSStringFromClass(v.layer.class);
    if ([ln containsString:@"Metal"] || [ln containsString:@"CAMetalLayer"]) [found addObject:ln];
    for (UIView *sub in v.subviews) MGScanViewsForRenderer(sub, found, depth + 1);
}

NSString *MGGLESBlurRenderBackendReport(void) {
    if (![NSThread isMainThread]) return @"渲染后端诊断[请在主线程调用]";
    // R167：用户在诊断页查看时，若钩子还没装但 EAGLView 已在，立刻补装一次（并记录失败原因）。
    if (!atomic_load_explicit(&sPhysicalInstalled, memory_order_acquire)) {
        MGGLESBlurInstall();
    }
    Class cls = NSClassFromString(@"EAGLView");
    BOOL clsOK = (cls != Nil);
    BOOL selOK = clsOK && (class_getInstanceMethod(cls, sel_registerName("presentFramebuffer")) != NULL);
    BOOL ctxOK = clsOK && (class_getInstanceMethod(cls, sel_registerName("context")) != NULL);
    NSMutableSet<NSString *> *found = [NSMutableSet set];
    for (UIWindow *w in UIApplication.sharedApplication.windows) MGScanViewsForRenderer(w, found, 0);
    NSString *views = found.count ? [[found allObjects] componentsJoinedByString:@","] : @"(未发现 EAGLView/MTKView)";
    return [NSString stringWithFormat:@"渲染后端[EAGLView=%@ presentFramebuffer=%@ context=%@ 已装=%@ 钩子调用=%u 上次有ctx=%d 上次FBO=%d 安装失败=%@ contextPresent=%@ 调用=%u 兜底FBO=%d 兜底尺寸=%dx%d 视图类=%@]",
            clsOK ? @"有" : @"无", selOK ? @"有" : @"无", ctxOK ? @"有" : @"无",
            atomic_load_explicit(&sPhysicalInstalled, memory_order_acquire) ? @"是" : @"否",
            (unsigned)atomic_load_explicit(&sPresentHookCalls, memory_order_relaxed),
            atomic_load_explicit(&sLastHookHadCtx, memory_order_relaxed),
            atomic_load_explicit(&sLastHookFBO, memory_order_relaxed),
            sLastInstallFail ?: @"(无)",
            atomic_load_explicit(&sContextPresentInstalled, memory_order_acquire) ? @"是" : @"否",
            (unsigned)atomic_load_explicit(&sContextPresentHookCalls, memory_order_relaxed),
            atomic_load_explicit(&sLastContextFBO, memory_order_relaxed),
            atomic_load_explicit(&sLastContextW, memory_order_relaxed),
            atomic_load_explicit(&sLastContextH, memory_order_relaxed),
            views];
}


NSUInteger MGGLESBlurPresentHookCalls(void) {
    return (NSUInteger)atomic_load_explicit(&sPresentHookCalls, memory_order_relaxed);
}


void MGGLESBlurResetDiagnostics(void) {
    atomic_store_explicit(&sPresentHookCalls, 0, memory_order_relaxed);
    atomic_store_explicit(&sContextPresentHookCalls, 0, memory_order_relaxed);
    atomic_store_explicit(&sLastHookHadCtx, 0, memory_order_relaxed);
    atomic_store_explicit(&sLastHookFBO, -999, memory_order_relaxed);
    atomic_store_explicit(&sLastContextFBO, -999, memory_order_relaxed);
    atomic_store_explicit(&sLastContextW, 0, memory_order_relaxed);
    atomic_store_explicit(&sLastContextH, 0, memory_order_relaxed);
}
