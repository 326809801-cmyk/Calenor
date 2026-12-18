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

// R89：按 MotionBlur(7).dylib 逆向报告重写的 GLES 后处理动态模糊 + 聚焦。
//   - Hook -[EAGLView presentFramebuffer]（method_setImplementation，保留原 IMP）；
//   - 入口 FBO → gCurFBO/gCurTex（glBlitFramebuffer 抓帧，不再用 glCopyTexSubImage2D）；
//   - 4 帧环形历史（半分辨率，gCurFBO 用 GL_LINEAR blit 写入；uH0/H1/H2 对应 N-1/N-2/N-3）；
//   - 着色器：原版局部运动遮罩 + 历史累积 + 16-tap 方向模糊 + 新增 16-tap 黄金角聚焦盘；
//   - gPostFBO 合成后 glBlitFramebuffer 写回入口 FBO，再调用原 present；
//   - 完整保存/恢复 GL 状态（READ/DRAW FBO、viewport、program、array buffer、active texture、
//     0..3 纹理/采样器绑定、colorMask、BLEND/DEPTH/CULL/SCISSOR/STENCIL、attrib 0..N-1）；
//   - 运动方向/强度来自 Calenor 主线程相机采样（MGRenderState 原子量），不做 32×32 回读，
//     避免每帧 GPU→CPU 同步卡顿；测试相位由 shader 合成方向，不依赖相机；
//   - 渲染线程只读原子量 + 只跑 GL，不分配内存、不碰 UIKit；失败自动跳过并升级 bypass，
//     由 MGBlurEngine 回退到 CABackdropLayer 覆盖层。
//
// 说明：原版 MotionBlur 的 32×32 glReadPixels 运动估计与报告 §3.1 推荐一致地改为相机驱动；
// 仍然保留 4 帧历史环、glBlitFramebuffer 抓帧/写回、完整 GL 状态保存与聚焦 shader。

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
"uniform sampler2D uCur;\n"
"uniform sampler2D uH0;\n"
"uniform sampler2D uH1;\n"
"uniform sampler2D uH2;\n"
"uniform float uMixStrength;\n"
"uniform vec2 uDir;\n"
"uniform float uDirIntensity;\n"
"uniform float uAspect;\n"
"uniform float uFocusEnabled;\n"
"uniform vec4 uFocus;\n"
"uniform vec2 uFocusParams;\n"
"float localMotion(vec2 uv){\n"
"  vec3 c = texture2D(uCur, uv).rgb;\n"
"  vec3 h = texture2D(uH0, uv).rgb;\n"
"  vec3 d = abs(c - h);\n"
"  float lum = dot(d, vec3(0.299, 0.587, 0.114));\n"
"  float chroma = length(d - vec3(lum));\n"
"  return lum * 0.7 + chroma * 0.3;\n"
"}\n"
"vec3 disk12(vec2 uv, float r){\n"
"  vec3 s = texture2D(uCur, uv).rgb;\n"
"  for (float fi = 1.0; fi <= 12.0; fi += 1.0) {\n"
"    float ang = fi * 2.39996323;\n"
"    float rad = sqrt(fi / 12.0) * r;\n"
"    vec2 off = vec2(cos(ang) / max(uAspect, 0.01), sin(ang)) * rad;\n"
"    s += texture2D(uCur, clamp(uv + off, vec2(0.0), vec2(1.0))).rgb;\n"
"  }\n"
"  return s / 13.0;\n"
"}\n"
"vec3 disk16(vec2 uv, float r){\n"
"  vec3 s = texture2D(uCur, uv).rgb;\n"
"  for (float fi = 1.0; fi <= 16.0; fi += 1.0) {\n"
"    float ang = fi * 2.39996323;\n"
"    float rad = sqrt(fi / 16.0) * r;\n"
"    vec2 off = vec2(cos(ang) / max(uAspect, 0.01), sin(ang)) * rad;\n"
"    s += texture2D(uCur, clamp(uv + off, vec2(0.0), vec2(1.0))).rgb;\n"
"  }\n"
"  return s / 17.0;\n"
"}\n"
"void main(){\n"
"  vec3 c = texture2D(uCur, vUV).rgb;\n"
"  vec3 h0 = texture2D(uH0, vUV).rgb;\n"
"  vec3 h1 = texture2D(uH1, vUV).rgb;\n"
"  vec3 h2 = texture2D(uH2, vUV).rgb;\n"
"  float md = 0.0;\n"
"  md += localMotion(vUV);\n"
"  md += localMotion(vUV + vec2(0.004, 0.0));\n"
"  md += localMotion(vUV - vec2(0.004, 0.0));\n"
"  md += localMotion(vUV + vec2(0.0, 0.006));\n"
"  md += localMotion(vUV - vec2(0.0, 0.006));\n"
"  md *= 0.2;\n"
"  float m = clamp((md - 0.004) / 0.035, 0.0, 1.0);\n"
"  float ic = clamp(uDirIntensity, 0.0, 1.0);\n"
"  // R93：动态模糊改用与聚焦同源的黄金角圆盘平均（不再叠方向拖影+历史糊成白雾）。\n"
"  float radius = 0.0040 + 0.036 * clamp(pow(max(ic, uMixStrength), 0.60), 0.0, 1.0);\n"
"  vec3 blurred = disk12(vUV, radius);\n"
"  vec2 dirOff = uDir * (0.006 * ic);\n"
"  vec3 dirSmear = texture2D(uCur, clamp(vUV + dirOff, vec2(0.0), vec2(1.0))).rgb;\n"
"  blurred = mix(blurred, dirSmear, 0.25);\n"
"  float blurAmt = clamp(pow(ic, 0.55) * 1.10, 0.0, 1.0) * m;\n"
"  vec3 base = mix(c, blurred, blurAmt);\n"
"  // 历史帧只做轻微残影（拖影感），不再大面积平均把画面洗白。\n"
"  vec3 histAvg = h0 * 0.55 + h1 * 0.30 + h2 * 0.15;\n"
"  float trail = clamp(pow(ic, 0.55), 0.0, 1.0) * m * 0.34;\n"
"  base = mix(base, histAvg, trail);\n"
"  if (uFocusEnabled > 0.5 && uFocusParams.x > 0.001) {\n"
"    vec2 q = (vUV - uFocus.xy) * vec2(uAspect, 1.0);\n"
"    float d = length(q);\n"
"    float lo = max(uFocus.z - uFocus.w, 0.0);\n"
"    float hi = max(uFocus.z + uFocus.w, 1e-4);\n"
"    float mask = smoothstep(lo, hi, d);\n"
"    vec3 fb = disk16(vUV, uFocusParams.y);\n"
"    base = mix(base, fb, mask * uFocusParams.x);\n"
"  }\n"
"  gl_FragColor = vec4(clamp(base, 0.0, 1.0), 1.0);\n"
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

static _Atomic int sPhysicalInstalled = 0;
static _Atomic int sActive = 0;
static _Atomic int sWantUninstall = 0;
static _Atomic int sReleasePending = 0;
static _Atomic int sResetHistory = 0;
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
static GLint uCur = -1, uH0 = -1, uH1 = -1, uH2 = -1;
static GLint uMixStrength = -1, uDir = -1, uDirIntensity = -1;
static GLint uAspect = -1, uFocusEnabled = -1, uFocus = -1, uFocusParams = -1;

static GLuint gCurTex = 0, gCurFBO = 0;
static GLuint gPostTex = 0, gPostFBO = 0;
static GLuint gHistTex[4] = {0, 0, 0, 0};
static GLuint gHistFBO[4] = {0, 0, 0, 0};
static int gW = 0, gH = 0;
static int gHistW = 0, gHistH = 0;
static int gHistIdx = 0, gHistFilled = 0;
static int gWasActive = 0;

static void MGGLESPresentHook(id self, SEL _cmd);
static void MGDestroyTextureResources(void);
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
    uCur = uH0 = uH1 = uH2 = -1;
    uMixStrength = uDir = uDirIntensity = -1;
    uAspect = uFocusEnabled = uFocus = uFocusParams = -1;
    gCurTex = gCurFBO = gPostTex = gPostFBO = 0;
    for (int i = 0; i < 4; i++) { gHistTex[i] = 0; gHistFBO[i] = 0; }
    gW = gH = gHistW = gHistH = 0;
    gHistIdx = 0; gHistFilled = 0;
}

static void MGDestroyTextureResources(void) {
    if (gCurFBO) { glDeleteFramebuffers(1, &gCurFBO); gCurFBO = 0; }
    if (gPostFBO) { glDeleteFramebuffers(1, &gPostFBO); gPostFBO = 0; }
    if (gCurTex) { glDeleteTextures(1, &gCurTex); gCurTex = 0; }
    if (gPostTex) { glDeleteTextures(1, &gPostTex); gPostTex = 0; }
    for (int i = 0; i < 4; i++) {
        if (gHistFBO[i]) { glDeleteFramebuffers(1, &gHistFBO[i]); gHistFBO[i] = 0; }
        if (gHistTex[i]) { glDeleteTextures(1, &gHistTex[i]); gHistTex[i] = 0; }
    }
    gW = gH = gHistW = gHistH = 0;
    gHistIdx = 0; gHistFilled = 0;
}

static void MGDestroyAllGL(void) {
    MGDestroyTextureResources();
    if (gVBO) { glDeleteBuffers(1, &gVBO); gVBO = 0; }
    if (gProg) { glDeleteProgram(gProg); gProg = 0; }
    gAttrPos = gAttrUV = -1;
    uCur = uH0 = uH1 = uH2 = -1;
    uMixStrength = uDir = uDirIntensity = -1;
    uAspect = uFocusEnabled = uFocus = uFocusParams = -1;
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
    uCur = glGetUniformLocation(prog, "uCur");
    uH0 = glGetUniformLocation(prog, "uH0");
    uH1 = glGetUniformLocation(prog, "uH1");
    uH2 = glGetUniformLocation(prog, "uH2");
    uMixStrength = glGetUniformLocation(prog, "uMixStrength");
    uDir = glGetUniformLocation(prog, "uDir");
    uDirIntensity = glGetUniformLocation(prog, "uDirIntensity");
    uAspect = glGetUniformLocation(prog, "uAspect");
    uFocusEnabled = glGetUniformLocation(prog, "uFocusEnabled");
    uFocus = glGetUniformLocation(prog, "uFocus");
    uFocusParams = glGetUniformLocation(prog, "uFocusParams");
    if (gAttrPos < 0 || gAttrUV < 0 || uCur < 0 || uH0 < 0 || uH1 < 0 || uH2 < 0 ||
        uMixStrength < 0 || uDir < 0 || uDirIntensity < 0 || uAspect < 0 ||
        uFocusEnabled < 0 || uFocus < 0 || uFocusParams < 0) {
        glDeleteProgram(prog);
        gAttrPos = gAttrUV = -1;
        uCur = uH0 = uH1 = uH2 = -1;
        uMixStrength = uDir = uDirIntensity = -1;
        uAspect = uFocusEnabled = uFocus = uFocusParams = -1;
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

static BOOL MGEnsureTextureResources(int w, int h) {
    if (gCurFBO && gPostFBO && gHistFBO[0] && gHistFBO[1] && gHistFBO[2] && gHistFBO[3] &&
        gCurTex && gPostTex && gHistTex[0] && gHistTex[1] && gHistTex[2] && gHistTex[3] &&
        gW == w && gH == h) {
        return YES;
    }
    MGDestroyTextureResources();
    int hw = (w + 1) / 2;
    int hh = (h + 1) / 2;
    if (hw < 1) hw = 1;
    if (hh < 1) hh = 1;
    gCurTex = MGMakeTexture(w, h);
    gCurFBO = MGMakeFBO(gCurTex);
    gPostTex = MGMakeTexture(w, h);
    gPostFBO = MGMakeFBO(gPostTex);
    for (int i = 0; i < 4; i++) {
        gHistTex[i] = MGMakeTexture(hw, hh);
        gHistFBO[i] = MGMakeFBO(gHistTex[i]);
    }
    BOOL ok = (gCurTex && gCurFBO && gPostTex && gPostFBO &&
               gHistTex[0] && gHistTex[1] && gHistTex[2] && gHistTex[3] &&
               gHistFBO[0] && gHistFBO[1] && gHistFBO[2] && gHistFBO[3]);
    if (!ok) {
        MGDestroyTextureResources();
        return NO;
    }
    gW = w; gH = h;
    gHistW = hw; gHistH = hh;
    gHistIdx = 0; gHistFilled = 0;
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
    if (active && gWasActive == 0) {
        gHistIdx = 0;
        gHistFilled = 0;
    }
    gWasActive = active ? 1 : 0;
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
    if (atomic_exchange_explicit(&sResetHistory, 0, memory_order_acq_rel)) {
        gHistIdx = 0;
        gHistFilled = 0;
    }
    if (!MGEnsureProgram()) ok = NO;
    if (ok && !MGEnsureTextureResources(w, h)) ok = NO;

    BOOL failed = NO;
    if (ok) {
        // ---- 读取相机运动/聚焦（全部原子量；渲染线程不做 ObjC/堆分配） ----
        double intensity = MGRenderStateIntensity();
        double testPhase = MGRenderStateTestPhase();
        double dirX = 0.0, dirY = 0.0, dirI = 0.0, mixS = 0.0;
        if (testPhase >= 0.0) {
            double ang = testPhase * 2.0 * M_PI;
            dirX = cos(ang);
            dirY = sin(ang);
            dirI = 1.0;
            mixS = 0.8;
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
                dirX = 0.0;
                dirY = 0.0;
            }
            double ic = intensity < 0.0 ? 0.0 : (intensity > 1.0 ? 1.0 : intensity);
            dirI = ic * 1.35;
            if (dirI > 1.0) dirI = 1.0;
            mixS = pow(ic, 0.65);
        }
        double focusEnabled = (MGRenderStateFocusEnabled() && MGRenderStateFocusIntensity() > 0.001) ? 1.0 : 0.0;
        double focusRadius = MGRenderStateFocusRadius();
        double focusFeather = MGRenderStateFocusFeather();
        double focusIntensity = MGRenderStateFocusIntensity();
        if (!isfinite(focusRadius)) focusRadius = 0.22;
        if (focusRadius < 0.01) focusRadius = 0.01;
        if (focusRadius > 0.60) focusRadius = 0.60;
        if (!isfinite(focusFeather)) focusFeather = 0.045;
        if (focusFeather < 0.01) focusFeather = 0.01;
        if (focusFeather > 0.30) focusFeather = 0.30;
        if (!isfinite(focusIntensity)) focusIntensity = 0.0;
        if (focusIntensity < 0.0) focusIntensity = 0.0;
        if (focusIntensity > 1.0) focusIntensity = 1.0;
        float focusBlurRadius = (float)(0.008 + 0.034 * focusIntensity);

        // 进入自定义 pass 前统一测试态：关混合/深度/剔除/裁剪/模板，全颜色写。
        glDisable(GL_BLEND);
        glDisable(GL_DEPTH_TEST);
        glDisable(GL_CULL_FACE);
        glDisable(GL_SCISSOR_TEST);
        glDisable(GL_STENCIL_TEST);
        glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE);

        // 1) 抓帧：入口 FBO（视口区域）→ gCurFBO（全视口纹理，原点 0,0）。
        glBindFramebuffer(GL_READ_FRAMEBUFFER, (GLuint)oldFBO);
        glBindFramebuffer(GL_DRAW_FRAMEBUFFER, gCurFBO);
        glBlitFramebuffer(vx, vy, vx + w, vy + h, 0, 0, w, h, GL_COLOR_BUFFER_BIT, GL_NEAREST);
        GLenum err = glGetError();
        if (err != GL_NO_ERROR) {
            MGDrainGLErrors();
            failed = YES;
        }

        if (err == GL_NO_ERROR) {
            // 2) 历史满 4 帧才合成（预热期只写历史，原样透传）。
            if (gHistFilled >= 4) {
                glBindFramebuffer(GL_FRAMEBUFFER, gPostFBO);
                glViewport(0, 0, w, h);
                glUseProgram(gProg);
                glActiveTexture(GL_TEXTURE0);
                glBindTexture(GL_TEXTURE_2D, gCurTex);
                glBindSampler(0, 0);
                glUniform1i(uCur, 0);
                int i0 = (gHistIdx + 3) & 3;
                int i1 = (gHistIdx + 2) & 3;
                int i2 = (gHistIdx + 1) & 3;
                glActiveTexture(GL_TEXTURE1);
                glBindTexture(GL_TEXTURE_2D, gHistTex[i0]);
                glBindSampler(1, 0);
                glUniform1i(uH0, 1);
                glActiveTexture(GL_TEXTURE2);
                glBindTexture(GL_TEXTURE_2D, gHistTex[i1]);
                glBindSampler(2, 0);
                glUniform1i(uH1, 2);
                glActiveTexture(GL_TEXTURE3);
                glBindTexture(GL_TEXTURE_2D, gHistTex[i2]);
                glBindSampler(3, 0);
                glUniform1i(uH2, 3);
                glActiveTexture(GL_TEXTURE0);
                glUniform1f(uMixStrength, (float)mixS);
                glUniform2f(uDir, (float)dirX, (float)dirY);
                glUniform1f(uDirIntensity, (float)dirI);
                float aspect = h > 0 ? (float)w / (float)h : 1.0f;
                glUniform1f(uAspect, aspect);
                glUniform1f(uFocusEnabled, (float)focusEnabled);
                // R100：旧实现把半径/过渡再乘 0.5，默认 0.15→清晰区只剩 7.5% 屏高，看起来像全屏模糊；
                // 现在直接按半屏高归一进入 shader，清晰区与三个滑杆的变化肉眼可见。
                glUniform4f(uFocus, 0.5f, 0.5f, (float)focusRadius, (float)focusFeather);
                glUniform2f(uFocusParams, (float)focusIntensity, focusBlurRadius);

                glBindBuffer(GL_ARRAY_BUFFER, gVBO);
                glEnableVertexAttribArray((GLuint)gAttrPos);
                glVertexAttribPointer((GLuint)gAttrPos, 2, GL_FLOAT, GL_FALSE, 16, (const void *)0);
                glEnableVertexAttribArray((GLuint)gAttrUV);
                glVertexAttribPointer((GLuint)gAttrUV, 2, GL_FLOAT, GL_FALSE, 16, (const void *)8);
                glDrawArrays(GL_TRIANGLES, 0, 6);
                GLenum derr = glGetError();
                glDisableVertexAttribArray((GLuint)gAttrPos);
                glDisableVertexAttribArray((GLuint)gAttrUV);
                if (derr == GL_NO_ERROR) {
                    glBindFramebuffer(GL_READ_FRAMEBUFFER, gPostFBO);
                    glBindFramebuffer(GL_DRAW_FRAMEBUFFER, (GLuint)oldFBO);
                    glBlitFramebuffer(0, 0, w, h, vx, vy, vx + w, vy + h,
                                      GL_COLOR_BUFFER_BIT, GL_NEAREST);
                    if (glGetError() == GL_NO_ERROR) {
                        atomic_store_explicit(&sFailCount, 0, memory_order_relaxed);
                        MGRenderStateSetEncoderDispatched(YES);
                        MGRenderStateMarkHeartbeat();
                        MGRenderStateSetEntryFramebuffer((int)oldFBO);
                        MGRenderStateSetCompositeFramebuffer((int)gPostFBO);
                        MGRenderStateSetCompositeTargetNonDefault(oldFBO != 0);
                    } else {
                        MGDrainGLErrors();
                        failed = YES;
                    }
                } else {
                    MGDrainGLErrors();
                    failed = YES;
                }
            }
            // 3) 历史环更新：raw gCurFBO → gHistFBO[idx]（半分辨率，LINEAR 降采样）。
            glBindFramebuffer(GL_READ_FRAMEBUFFER, gCurFBO);
            glBindFramebuffer(GL_DRAW_FRAMEBUFFER, gHistFBO[gHistIdx]);
            glBlitFramebuffer(0, 0, w, h, 0, 0, gHistW, gHistH, GL_COLOR_BUFFER_BIT, GL_LINEAR);
            if (glGetError() != GL_NO_ERROR) {
                MGDrainGLErrors();
                gHistIdx = 0;
                gHistFilled = 0;
                failed = YES;
            } else {
                gHistIdx = (gHistIdx + 1) & 3;
                if (gHistFilled < 4) gHistFilled++;
            }
        }
        if (failed) {
            int fails = atomic_fetch_add_explicit(&sFailCount, 1, memory_order_relaxed) + 1;
            if (fails >= 3) atomic_store_explicit(&sBypassed, 1, memory_order_release);
        }
    } else {
        int fails = atomic_fetch_add_explicit(&sFailCount, 1, memory_order_relaxed) + 1;
        if (fails >= 3) atomic_store_explicit(&sBypassed, 1, memory_order_release);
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
        // 已经是我们自己的钩子（例如上一次懒卸载未落地的竞态）：补记原 IMP 不可得，直接复用。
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
    MGRenderStateSetStatus(@"动态模糊就绪：GLES 后处理（4 帧历史 + 方向拖影 + 聚焦）");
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
        int prev = atomic_exchange_explicit(&sActive, 1, memory_order_acq_rel);
        if (prev == 0) atomic_store_explicit(&sResetHistory, 1, memory_order_release);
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
    atomic_store_explicit(&sResetHistory, 1, memory_order_release);
}
