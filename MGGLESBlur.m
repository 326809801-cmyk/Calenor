#import "MGGLESBlur.h"
#import "MGRenderState.h"
#import <OpenGLES/ES3/gl.h>
#import <OpenGLES/ES3/glext.h>
#import <OpenGLES/EAGL.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <stdatomic.h>
#import <math.h>
#import <string.h>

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

static void MGGLESPresentHook(id self, SEL _cmd) {
    if (!atomic_load_explicit(&sPhysicalInstalled, memory_order_acquire)) {
        MGCallOrig(self, _cmd);
        return;
    }
    if (atomic_exchange_explicit(&sInHook, 1, memory_order_acq_rel) != 0) {
        MGCallOrig(self, _cmd);
        return;
    }

    EAGLContext *ctx = nil;
    if (sContextIMP && sContextSEL) {
        void *ctxRaw = ((void *(*)(id, SEL))sContextIMP)(self, sContextSEL);
        if (ctxRaw) ctx = (__bridge EAGLContext *)ctxRaw;
    }

    // 卸载请求：在渲染线程持有上下文时释放 GL 并还原 IMP（主线程不碰 GL 删除）。
    if (atomic_load_explicit(&sWantUninstall, memory_order_acquire)) {
        if (ctx) {
            [EAGLContext setCurrentContext:ctx];
            void *ctxPtr = (__bridge void *)ctx;
            if (sLastCtx == ctxPtr) MGDestroyAllGL();
            else MGForgetAllNames();
            sLastCtx = NULL;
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

    if (!ctx) {
        MGCallOrig(self, _cmd);
        atomic_store_explicit(&sInHook, 0, memory_order_release);
        return;
    }
    [EAGLContext setCurrentContext:ctx];
    MGRenderStateMarkPresentSeen();

    BOOL active = atomic_load_explicit(&sActive, memory_order_acquire) != 0 &&
                  atomic_load_explicit(&sBypassed, memory_order_acquire) == 0 &&
                  !MGRenderStateIsBypassed() && MGRenderStateIsActive();
    if (!active) {
        MGCallOrig(self, _cmd);
        atomic_store_explicit(&sInHook, 0, memory_order_release);
        return;
    }

    GLint oldFBO = 0;
    glGetIntegerv(GL_DRAW_FRAMEBUFFER_BINDING, &oldFBO);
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
    if (oldFBO == 0 || samples > 0 || major < 3 || w < 2 || h < 2 ||
        maxTex <= 0 || w > maxTex || h > maxTex) {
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

    if (motion <= 0.001 && !focusActive) {
        MGCallOrig(self, _cmd);
        atomic_store_explicit(&sInHook, 0, memory_order_release);
        return;
    }

    MGGLState saved;
    MGSaveGLState(&saved);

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

    MGRestoreGLState(&saved);
    MGCallOrig(self, _cmd);
    atomic_store_explicit(&sInHook, 0, memory_order_release);
}

BOOL MGGLESBlurInstall(void) {
    if (![NSThread isMainThread]) return NO;
    if (atomic_load_explicit(&sPhysicalInstalled, memory_order_acquire)) {
        atomic_store_explicit(&sWantUninstall, 0, memory_order_release);
        return YES;
    }
    Class cls = NSClassFromString(@"EAGLView");
    if (!cls) {
        MGRenderStateSetStatus(@"动态模糊：未找到 EAGLView，回退覆盖层");
        return NO;
    }
    SEL sel = sel_registerName("presentFramebuffer");
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) {
        MGRenderStateSetStatus(@"动态模糊：presentFramebuffer 方法缺失，回退覆盖层");
        return NO;
    }
    SEL ctxSel = NSSelectorFromString(@"context");
    IMP ctxIMP = ctxSel ? class_getMethodImplementation(cls, ctxSel) : NULL;
    if (!ctxIMP) {
        MGRenderStateSetStatus(@"动态模糊：EAGLView.context 缺失，回退覆盖层");
        return NO;
    }
    IMP orig = method_getImplementation(m);
    if (orig == (IMP)MGGLESPresentHook) {
        atomic_store_explicit(&sPhysicalInstalled, 1, memory_order_release);
        atomic_store_explicit(&sWantUninstall, 0, memory_order_release);
        return YES;
    }
    const char *enc = method_getTypeEncoding(m);
    if (enc && enc[0] != 'v') {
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
    MGRenderStateSetStatus(@"动态模糊就绪：GLES 半分辨率池 + 单次合成（7 采样 / 性能 5 采样）");
    return YES;
}

void MGGLESBlurUninstall(void) {
    if (!atomic_load_explicit(&sPhysicalInstalled, memory_order_acquire)) return;
    atomic_store_explicit(&sActive, 0, memory_order_release);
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
