#import "MGGLESBlur.h"
#import "MGRenderState.h"
#import "MGSettings.h"
#import "CalenorConfig.h"
#import "CalenorGameCamera.h"
#import <OpenGLES/ES2/gl.h>
#import <OpenGLES/EAGL.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <simd/simd.h>

// R83：真·渲染管线动态模糊 + 聚焦（思路来自 MotionBlur 插件的 GLES 后处理，不抄其 UI/二进制）：
//   Hook EAGLView -presentFramebuffer → 抓当前帧到纹理 → 4 帧环形历史 + 相机运动方向/强度
//   → 全屏着色器（历史累积 + 方向拖影 + 聚焦径向清晰区）直接画回游戏当前 framebuffer → 调原 present。
//   无 UIView 覆盖层、无材质 tint（白雾根源）、HUD/世界一起走真实后处理；聚焦中心保持原样，外围模糊。
//   找不到 EAGLView/presentFramebuffer 或 GL 出错时静默返回 NO/跳过，由 MGBlurEngine 回退 CABackdropLayer。

static IMP gOrigPresentFB = NULL;
static Class gEAGLViewClass = Nil;
static SEL gPresentSEL = NULL;
static BOOL gInstalled = NO;
static BOOL gInHook = NO;

static GLuint gProg = 0, gVBO = 0;
static GLint gAttrPos = -1, gAttrUV = -1;
static GLint uCur = -1, uH0 = -1, uH1 = -1, uH2 = -1;
static GLint uMixStrength = -1, uDir = -1, uDirIntensity = -1;
static GLint uFocusOn = -1, uFocusRadius = -1, uFocusFeather = -1, uFocusStrength = -1, uAspect = -1;
static GLuint gHistTex[4] = {0,0,0,0};
static int gHistIdx = -1;
static int gTexW = 0, gTexH = 0;
static BOOL gHistPrimed = NO;
static simd_float2 gPrevProjUV = {0,0};
static BOOL gPrevProjValid = NO;
static uintptr_t gPrevWorld = 0, gPrevClient = 0;
static float gSmoothDirX = 0, gSmoothDirY = 0, gSmoothDirI = 0;

static const char *kVS =
"attribute vec2 aPos; attribute vec2 aUV; varying vec2 vUV;\n"
"void main(){ vUV = aUV; gl_Position = vec4(aPos, 0.0, 1.0); }\n";

static const char *kFS =
"precision mediump float;\n"
"varying vec2 vUV;\n"
"uniform sampler2D uCur; uniform sampler2D uH0; uniform sampler2D uH1; uniform sampler2D uH2;\n"
"uniform float uMixStrength; uniform vec2 uDir; uniform float uDirIntensity;\n"
"uniform float uFocusOn; uniform float uFocusRadius; uniform float uFocusFeather; uniform float uFocusStrength; uniform float uAspect;\n"
"float localMotion(vec2 uv){\n"
"  vec3 c = texture2D(uCur, uv).rgb; vec3 h = texture2D(uH0, uv).rgb;\n"
"  vec3 d = abs(c - h); float lum = dot(d, vec3(0.299,0.587,0.114)); float chr = length(d - vec3(lum));\n"
"  return lum * 0.7 + chr * 0.3;\n"
"}\n"
"void main(){\n"
"  vec3 c = texture2D(uCur, vUV).rgb;\n"
"  vec3 h0 = texture2D(uH0, vUV).rgb; vec3 h1 = texture2D(uH1, vUV).rgb; vec3 h2 = texture2D(uH2, vUV).rgb;\n"
"  float md = (localMotion(vUV) + localMotion(vUV + vec2(0.006,0.0)) + localMotion(vUV - vec2(0.006,0.0))\n"
"            + localMotion(vUV + vec2(0.0,0.008)) + localMotion(vUV - vec2(0.0,0.008))) * 0.2;\n"
"  float m = clamp((md - 0.012) / 0.070, 0.0, 1.0);\n"
"  vec3 hist = h0 * 0.55 + h1 * 0.30 + h2 * 0.15;\n"
"  vec3 accum = mix(c, hist, 0.42 + 0.18 * m);\n"
"  // 方向拖影：8-tap 沿相机运动方向（轻微，不糊成一片）\n"
"  vec3 dirBlur = vec3(0.0);\n"
"  vec2 stepV = uDir * uDirIntensity * 0.030;\n"
"  for (int i = 0; i < 8; i++) {\n"
"    float t = (float(i) / 7.0 - 0.5) * 2.0;\n"
"    dirBlur += texture2D(uCur, clamp(vUV + stepV * t, vec2(0.0), vec2(1.0))).rgb;\n"
"  }\n"
"  dirBlur *= 0.125;\n"
"  vec3 dynBlur = mix(accum, dirBlur, clamp(uDirIntensity * 1.35, 0.0, 1.0));\n"
"  // 聚焦：中心完全清晰，外围各向同性模糊（8 方向 + 中心）\n"
"  float r = 0.0032 + 0.0060 * clamp(uFocusStrength, 0.0, 1.0);\n"
"  vec3 iso = c * 0.28;\n"
"  iso += texture2D(uCur, clamp(vUV + vec2( r, 0.0), vec2(0.0), vec2(1.0))).rgb * 0.09;\n"
"  iso += texture2D(uCur, clamp(vUV + vec2(-r, 0.0), vec2(0.0), vec2(1.0))).rgb * 0.09;\n"
"  iso += texture2D(uCur, clamp(vUV + vec2(0.0,  r), vec2(0.0), vec2(1.0))).rgb * 0.09;\n"
"  iso += texture2D(uCur, clamp(vUV + vec2(0.0, -r), vec2(0.0), vec2(1.0))).rgb * 0.09;\n"
"  iso += texture2D(uCur, clamp(vUV + vec2( r,  r), vec2(0.0), vec2(1.0))).rgb * 0.09;\n"
"  iso += texture2D(uCur, clamp(vUV + vec2(-r,  r), vec2(0.0), vec2(1.0))).rgb * 0.09;\n"
"  iso += texture2D(uCur, clamp(vUV + vec2( r, -r), vec2(0.0), vec2(1.0))).rgb * 0.09;\n"
"  iso += texture2D(uCur, clamp(vUV + vec2(-r, -r), vec2(0.0), vec2(1.0))).rgb * 0.09;\n"
"  vec2 q = (vUV - 0.5) * 2.0; q.x *= uAspect;\n"
"  float dist = length(q);\n"
"  float edge = smoothstep(max(0.0, uFocusRadius - uFocusFeather), uFocusRadius + uFocusFeather, dist);\n"
"  float mo = clamp(uMixStrength * (0.35 + 0.65 * m), 0.0, 1.0);\n"
"  vec3 outCol;\n"
"  if (uFocusOn > 0.5) {\n"
"    float amt = edge * clamp(0.40 + 0.60 * uFocusStrength, 0.0, 1.0);\n"
"    vec3 pb = mix(iso, dynBlur, 0.22 * mo);\n"
"    outCol = mix(c, pb, amt);\n"
"  } else {\n"
"    outCol = mix(c, dynBlur, mo);\n"
"  }\n"
"  gl_FragColor = vec4(outCol, 1.0);\n"
"}\n";

static GLuint compileShader(GLenum type, const char *src) {
    GLuint s = glCreateShader(type);
    if (!s) return 0;
    glShaderSource(s, 1, &src, NULL);
    glCompileShader(s);
    GLint ok = 0; glGetShaderiv(s, GL_COMPILE_STATUS, &ok);
    if (!ok) {
        char log[256] = {0}; glGetShaderInfoLog(s, sizeof(log), NULL, log);
        NSLog(@"[Calenor][MGGLES] shader compile failed: %s", log);
        glDeleteShader(s); return 0;
    }
    return s;
}

static BOOL ensureProgram(void) {
    if (gProg) return YES;
    GLuint vs = compileShader(GL_VERTEX_SHADER, kVS);
    GLuint fs = compileShader(GL_FRAGMENT_SHADER, kFS);
    if (!vs || !fs) { if (vs) glDeleteShader(vs); if (fs) glDeleteShader(fs); return NO; }
    gProg = glCreateProgram();
    glAttachShader(gProg, vs); glAttachShader(gProg, fs);
    glBindAttribLocation(gProg, 0, "aPos");
    glBindAttribLocation(gProg, 1, "aUV");
    glLinkProgram(gProg);
    glDeleteShader(vs); glDeleteShader(fs);
    GLint ok = 0; glGetProgramiv(gProg, GL_LINK_STATUS, &ok);
    if (!ok) {
        char log[256] = {0}; glGetProgramInfoLog(gProg, sizeof(log), NULL, log);
        NSLog(@"[Calenor][MGGLES] program link failed: %s", log);
        glDeleteProgram(gProg); gProg = 0; return NO;
    }
    gAttrPos = glGetAttribLocation(gProg, "aPos");
    gAttrUV = glGetAttribLocation(gProg, "aUV");
    uCur = glGetUniformLocation(gProg, "uCur");
    uH0 = glGetUniformLocation(gProg, "uH0");
    uH1 = glGetUniformLocation(gProg, "uH1");
    uH2 = glGetUniformLocation(gProg, "uH2");
    uMixStrength = glGetUniformLocation(gProg, "uMixStrength");
    uDir = glGetUniformLocation(gProg, "uDir");
    uDirIntensity = glGetUniformLocation(gProg, "uDirIntensity");
    uFocusOn = glGetUniformLocation(gProg, "uFocusOn");
    uFocusRadius = glGetUniformLocation(gProg, "uFocusRadius");
    uFocusFeather = glGetUniformLocation(gProg, "uFocusFeather");
    uFocusStrength = glGetUniformLocation(gProg, "uFocusStrength");
    uAspect = glGetUniformLocation(gProg, "uAspect");
    if (gAttrPos < 0 || gAttrUV < 0) { glDeleteProgram(gProg); gProg = 0; return NO; }
    static const GLfloat verts[16] = {
        -1,-1, 0,0,   1,-1, 1,0,   -1,1, 0,1,   1,1, 1,1
    };
    glGenBuffers(1, &gVBO);
    glBindBuffer(GL_ARRAY_BUFFER, gVBO);
    glBufferData(GL_ARRAY_BUFFER, sizeof(verts), verts, GL_STATIC_DRAW);
    glBindBuffer(GL_ARRAY_BUFFER, 0);
    return YES;
}

static void destroyGLResources(void) {
    if (gHistTex[0] || gHistTex[1] || gHistTex[2] || gHistTex[3]) {
        glDeleteTextures(4, gHistTex);
        gHistTex[0]=gHistTex[1]=gHistTex[2]=gHistTex[3]=0;
    }
    if (gVBO) { glDeleteBuffers(1, &gVBO); gVBO = 0; }
    if (gProg) { glDeleteProgram(gProg); gProg = 0; }
    gTexW = gTexH = 0; gHistIdx = -1; gHistPrimed = NO;
    gPrevProjValid = NO; gPrevWorld = 0; gPrevClient = 0;
    gSmoothDirX = gSmoothDirY = gSmoothDirI = 0;
}

static BOOL ensureTextures(int w, int h) {
    if (w < 8 || h < 8 || w > 8192 || h > 8192) return NO;
    if (gTexW == w && gTexH == h && gHistTex[0]) return YES;
    destroyGLResources();
    glGenTextures(4, gHistTex);
    for (int i = 0; i < 4; i++) {
        glBindTexture(GL_TEXTURE_2D, gHistTex[i]);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
        glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, w, h, 0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
    }
    gTexW = w; gTexH = h; gHistIdx = -1; gHistPrimed = NO;
    return YES;
}

static void updateMotionFromCamera(float *outX, float *outY, float *outI) {
    *outX = gSmoothDirX; *outY = gSmoothDirY; *outI = gSmoothDirI;
    CalenorWLCamera cam; uintptr_t world = 0, client = 0;
    if (CalenorGameCameraCopyRawCamera(&cam, &world, &client) != CalenorGameCameraReady) {
        gPrevProjValid = NO; return;
    }
    if (!CalenorWLIsValidCamera(cam)) { gPrevProjValid = NO; return; }
    if (gPrevWorld != world || gPrevClient != client) {
        gPrevWorld = world; gPrevClient = client; gPrevProjValid = NO;
        gSmoothDirX = gSmoothDirY = gSmoothDirI = 0; *outI = 0;
    }
    simd_float3 eye = cam.cameraToWorld.columns[3].xyz;
    simd_float3 fwd = -cam.cameraToWorld.columns[2].xyz;
    simd_float4 wp = simd_mul(cam.projection, simd_mul(cam.cameraToWorld, simd_make_float4(eye + fwd * 6.0f, 1.0f)));
    if (fabsf(wp.w) < 1e-4f) { gPrevProjValid = NO; return; }
    simd_float2 uv = simd_make_float2(wp.x / wp.w * 0.5f + 0.5f, wp.y / wp.w * 0.5f + 0.5f);
    if (gPrevProjValid) {
        simd_float2 d = uv - gPrevProjUV;
        float len = sqrtf(d.x * d.x + d.y * d.y);
        if (isfinite(len) && len < 0.4f) {
            if (len > 1e-5f) {
                gSmoothDirX += (d.x / len - gSmoothDirX) * 0.35f;
                gSmoothDirY += (d.y / len - gSmoothDirY) * 0.35f;
            }
            float targetI = fminf(1.0f, len * 26.0f);
            gSmoothDirI += (targetI - gSmoothDirI) * 0.30f;
        }
    }
    gPrevProjUV = uv; gPrevProjValid = YES;
    *outX = gSmoothDirX; *outY = gSmoothDirY; *outI = gSmoothDirI;
}

static void hookPresentFramebuffer(id self, SEL _cmd) {
    if (gOrigPresentFB == NULL) return;
    if (gInHook) { ((void (*)(id, SEL))gOrigPresentFB)(self, _cmd); return; }
    MGSettings *settings = [MGSettings sharedSettings];
    BOOL master = settings.masterEnabled && ![CalenorConfig shared].perfMode;
    BOOL anyFocus = settings.focusEnabled && settings.focusIntensity > 0.001;
    if (!master || (!anyFocus && settings.intensity <= 0.002)) {
        ((void (*)(id, SEL))gOrigPresentFB)(self, _cmd);
        return;
    }
    gInHook = YES;
    EAGLContext *ctx = [EAGLContext currentContext];
    if (!ctx) { gInHook = NO; ((void (*)(id, SEL))gOrigPresentFB)(self, _cmd); return; }

    // ---- 保存 GL 状态 ----
    GLint prevFBO = 0, prevViewport[4] = {0,0,0,0}, prevProg = 0, prevVBO = 0, prevActiveTex = 0, prevTex = 0;
    GLboolean prevBlend = glIsEnabled(GL_BLEND), prevDepth = glIsEnabled(GL_DEPTH_TEST);
    GLboolean prevScissor = glIsEnabled(GL_SCISSOR_TEST), prevCull = glIsEnabled(GL_CULL_FACE);
    GLboolean cm[4] = {GL_TRUE,GL_TRUE,GL_TRUE,GL_TRUE};
    glGetIntegerv(GL_FRAMEBUFFER_BINDING, &prevFBO);
    glGetIntegerv(GL_VIEWPORT, prevViewport);
    glGetIntegerv(GL_CURRENT_PROGRAM, &prevProg);
    glGetIntegerv(GL_ARRAY_BUFFER_BINDING, &prevVBO);
    glGetIntegerv(GL_ACTIVE_TEXTURE, &prevActiveTex);
    glActiveTexture(GL_TEXTURE0);
    glGetIntegerv(GL_TEXTURE_BINDING_2D, &prevTex);
    glGetBooleanv(GL_COLOR_WRITEMASK, cm);

    int w = prevViewport[2], h = prevViewport[3];
    BOOL ok = ensureProgram() && ensureTextures(w, h);
    if (ok) {
        @try {
            // 1) 抓当前游戏帧到下一张历史纹理（不新建 FBO；glCopyTexSubImage2D 直接读当前 framebuffer）
            int next = (gHistIdx + 1 + 4) & 3;
            glActiveTexture(GL_TEXTURE0);
            glBindTexture(GL_TEXTURE_2D, gHistTex[next]);
            while (glGetError() != GL_NO_ERROR) {}
            glCopyTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, 0, 0, w, h);
            if (glGetError() == GL_NO_ERROR) {
                gHistIdx = next;
                int i0 = gHistIdx;
                int i1 = (gHistIdx + 3) & 3;
                int i2 = (gHistIdx + 2) & 3;
                int i3 = (gHistIdx + 1) & 3;
                // 2) 参数
                float dirX = 0, dirY = 0, dirI = 0;
                updateMotionFromCamera(&dirX, &dirY, &dirI);
                float strength = (float)fmax(0.0, fmin(1.0, settings.intensity));
                float mixStrength = strength > 0.002f ? fmaxf(0.35f, strength) : 0.0f;
                float motionI = dirI * mixStrength;
                if (!gHistPrimed) { motionI = 0.0f; }
                // 3) 画回游戏当前 framebuffer（不切 FBO）
                glBindFramebuffer(GL_FRAMEBUFFER, (GLuint)prevFBO);
                glViewport(0, 0, w, h);
                glDisable(GL_BLEND); glDisable(GL_DEPTH_TEST); glDisable(GL_SCISSOR_TEST); glDisable(GL_CULL_FACE);
                glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE);
                glUseProgram(gProg);
                glActiveTexture(GL_TEXTURE0); glBindTexture(GL_TEXTURE_2D, gHistTex[i0]); glUniform1i(uCur, 0);
                glActiveTexture(GL_TEXTURE1); glBindTexture(GL_TEXTURE_2D, gHistTex[i1]); glUniform1i(uH0, 1);
                glActiveTexture(GL_TEXTURE2); glBindTexture(GL_TEXTURE_2D, gHistTex[i2]); glUniform1i(uH1, 2);
                glActiveTexture(GL_TEXTURE3); glBindTexture(GL_TEXTURE_2D, gHistTex[i3]); glUniform1i(uH2, 3);
                glActiveTexture(GL_TEXTURE0);
                glUniform1f(uMixStrength, mixStrength);
                glUniform2f(uDir, dirX, dirY);
                glUniform1f(uDirIntensity, motionI);
                glUniform1f(uFocusOn, settings.focusEnabled ? 1.0f : 0.0f);
                glUniform1f(uFocusRadius, (float)fmax(0.01, fmin(0.60, settings.focusRadius)));
                glUniform1f(uFocusFeather, (float)fmax(0.01, fmin(0.30, settings.focusFeather)));
                glUniform1f(uFocusStrength, (float)fmax(0.0, fmin(1.0, settings.focusIntensity)));
                glUniform1f(uAspect, h > 0 ? (float)w / (float)h : 1.0f);
                glBindBuffer(GL_ARRAY_BUFFER, gVBO);
                glEnableVertexAttribArray((GLuint)gAttrPos);
                glVertexAttribPointer((GLuint)gAttrPos, 2, GL_FLOAT, GL_FALSE, 16, (const void *)0);
                glEnableVertexAttribArray((GLuint)gAttrUV);
                glVertexAttribPointer((GLuint)gAttrUV, 2, GL_FLOAT, GL_FALSE, 16, (const void *)8);
                glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
                glDisableVertexAttribArray((GLuint)gAttrPos);
                glDisableVertexAttribArray((GLuint)gAttrUV);
                gHistPrimed = YES;
            }
        } @catch (__unused NSException *e) { }
    }

    // ---- 恢复 GL 状态 ----
    if (prevVBO) glBindBuffer(GL_ARRAY_BUFFER, (GLuint)prevVBO);
    if (prevProg) glUseProgram((GLuint)prevProg);
    glActiveTexture(GL_TEXTURE0);
    glBindTexture(GL_TEXTURE_2D, (GLuint)prevTex);
    glActiveTexture((GLenum)prevActiveTex);
    glViewport(prevViewport[0], prevViewport[1], prevViewport[2], prevViewport[3]);
    if (prevBlend) glEnable(GL_BLEND); else glDisable(GL_BLEND);
    if (prevDepth) glEnable(GL_DEPTH_TEST); else glDisable(GL_DEPTH_TEST);
    if (prevScissor) glEnable(GL_SCISSOR_TEST); else glDisable(GL_SCISSOR_TEST);
    if (prevCull) glEnable(GL_CULL_FACE); else glDisable(GL_CULL_FACE);
    glColorMask(cm[0], cm[1], cm[2], cm[3]);
    glBindFramebuffer(GL_FRAMEBUFFER, (GLuint)prevFBO);

    gInHook = NO;
    ((void (*)(id, SEL))gOrigPresentFB)(self, _cmd);
}

BOOL MGGLESBlurInstall(void) {
    if (gInstalled) return YES;
    if (![NSThread isMainThread]) return NO;
    Class cls = NSClassFromString(@"EAGLView");
    SEL sel = NSSelectorFromString(@"presentFramebuffer");
    if (!cls || !sel) { MGRenderStateSetStatus(@"动态模糊：未找到 EAGLView/presentFramebuffer，回退覆盖层"); return NO; }
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) { MGRenderStateSetStatus(@"动态模糊：presentFramebuffer 方法缺失，回退覆盖层"); return NO; }
    IMP orig = method_getImplementation(m);
    if (!orig || orig == (IMP)hookPresentFramebuffer) return NO;
    gOrigPresentFB = orig;
    gEAGLViewClass = cls;
    gPresentSEL = sel;
    method_setImplementation(m, (IMP)hookPresentFramebuffer);
    gInstalled = YES;
    MGRenderStateSetHookInstalled(YES);
    MGRenderStateSetPath(@"gles_postprocess");
    MGRenderStateSetStatus(@"动态模糊就绪：GLES 后处理（历史拖影 + 聚焦）");
    return YES;
}

void MGGLESBlurUninstall(void) {
    if (!gInstalled) return;
    if (gEAGLViewClass && gPresentSEL && gOrigPresentFB) {
        Method m = class_getInstanceMethod(gEAGLViewClass, gPresentSEL);
        if (m) method_setImplementation(m, gOrigPresentFB);
    }
    gInstalled = NO; gOrigPresentFB = NULL;
    EAGLContext *ctx = [EAGLContext currentContext];
    if (ctx) {
        EAGLContext *old = [EAGLContext currentContext];
        [EAGLContext setCurrentContext:ctx];
        destroyGLResources();
        [EAGLContext setCurrentContext:old];
    }
    MGRenderStateSetHookInstalled(NO);
    MGRenderStateSetStatus(@"动态模糊已关闭");
}
