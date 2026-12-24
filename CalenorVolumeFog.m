// CalenorVolumeFog.m — R162 真 3D 体积雾（世界格锚定 raymarch + 深度遮挡，独立模块）
//
// 与 R160 雾片（CalenorFogGLES.m）的区别：
//   · R160 是“朝相机的 3D 雾片”，有深度测试但没有体积积分；
//   · 本模块是真正的体积光线步进（raymarch）：世界坐标 3D 密度场（8 世界单位一格的“世界格”哈希 +
//     可平铺 3D 噪声纹理 + 高度衰减），从相机按每个像素的世界射线步进 8/12/16 步，在入口 FBO 的场景深度处
//     截止——墙会挡住雾，近处雾也会盖在远处物体上；离屏半分辨率（低档 1/4）雾色/不透明度纹理后全屏合成。
//   · 世界格由主线程按玩家位置滚动：重叠格原样保留（世界坐标固定），新格按哈希生成并延迟淡入，
//     离开中心半径的旧格权重降到 0（旧雾淡出）。雾不随镜头移动、不追着相机。
//
// 安全边界：
//   · 不读取游戏内存/实体数据，不联网；相机只用 CalenorGameCameraCopyRawFrame（现有只读接口）；
//   · 入口 FBO 深度可能是 2D 纹理（直采）或 renderbuffer（同帧 blit 到自建深度纹理）。MSAA 下
//     renderbuffer 深度解析在 GLES3 上并非处处可用——blit 失败/报错/无深度附件/纹理异常时进入
//     “仅设计”回退：不绘制、不贴屏、不破坏游戏状态，状态行写明原因；约每 2 秒由主线程放行重探一次；
//   · 任何 GL 状态（FBO/视口/program/VAO/VBO/2D+3D 纹理/采样器/混合/深度/颜色掩码/各类开关）用完恢复；
//   · 仅当 ShouldRender=YES 时才进入钩子渲染路径；关闭/暂停/回退/无活跃雾格时零 GL 工作。
//   · 未编译、未真机验证（本环境无 clang/Theos）；详见 reports/VolumeFog_design.md。
#import "CalenorVolumeFog.h"
#import "MGGLESBlur.h"
#import "CalenorConfig.h"
#import "CalenorGameCamera.h"
#import "CalenorWLGeometry.h"
#import <OpenGLES/ES3/gl.h>
#import <OpenGLES/ES3/glext.h>
#import <OpenGLES/EAGL.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import <simd/simd.h>
#include <stdatomic.h>
#include <math.h>
#include <string.h>
#include <limits.h>
#include <stdlib.h>
#include <stdio.h>

// ---------------------------------------------------------------------------
// 常量
// ---------------------------------------------------------------------------
#define CVF_GRID_N          15      // 世界格 15×15（中心为玩家所在格）
#define CVF_GRID_TEX        16      // 上传到 GL 的纹理 16×16（第 15 行列复制第 14 行，方便线性过滤）
#define CVF_GRID_RADIUS     7       // 网格半宽（格）
#define CVF_CELL_SIZE       8.0f    // 每格 8 世界单位（格锚定）
#define CVF_FOG_RANGE       48.0f   // 最大 raymarch 距离（世界单位）
#define CVF_ACTIVE_RADIUS   36.0f   // 权重目标=1 的半径（世界单位）
#define CVF_OUTER_RADIUS    52.0f   // 权重目标=0 的半径；网格最小半宽≈56，外侧留 4 世界单位余量
#define CVF_CELL_IN_SEC     2.4f    // 新格淡入时长（秒）
#define CVF_CELL_OUT_SEC    4.0f    // 旧雾淡出时长（秒）
#define CVF_NOISE_SIZE      32      // 3D 噪声纹理 32³（周期晶格，可无缝平铺）
#define CVF_NOISE_BLOCKS    28.0f   // 一个噪声平铺周期对应的世界单位
#define CVF_REPROBE_TICKS   120     // 仅设计回退后约每 120 tick（60Hz 下 2 秒）重新探测一次深度
#define CVF_PERF_POLL_TICKS 30      // 每 30 tick 查一次 perf_mode（主线程）
#define CVF_MAX_VIEWPORT    8192    // 防御性上限（钩子已按 GL_MAX_TEXTURE_SIZE 校验）

// 深度可用性状态（写进原子量，状态行原样显示）
#define CVF_DEPTH_UNPROBED      0
#define CVF_DEPTH_TEXTURE       1   // 深度是纹理，直接采样
#define CVF_DEPTH_BLIT          2   // 深度是 renderbuffer，同帧 blit 到自建深度纹理成功
#define CVF_DEPTH_NO_ATTACH     3   // 仅设计：无深度附件
#define CVF_DEPTH_BLIT_FAIL     4   // 仅设计：renderbuffer blit 失败（含 MSAA 限制）
#define CVF_DEPTH_TEX_INVALID   5   // 仅设计：深度纹理异常（绑定/尺寸/层级不支持）
#define CVF_DEPTH_MSAA_TEX      6   // 仅设计：MSAA 附着的深度纹理不可直采
#define CVF_DEPTH_FBO_FAIL      7   // 仅设计：自建深度 FBO 不完整

// 渲染失败码（连续 3 次进入绕过）
#define CVF_FAIL_NONE    0
#define CVF_FAIL_SHADER  1
#define CVF_FAIL_TARGET  2
#define CVF_FAIL_DRAW    3

// 配置键
static NSString *const kCVFKeyOn       = @"fog_vol_on";
static NSString *const kCVFKeyQuality  = @"fog_vol_quality";
static NSString *const kCVFKeyDensity  = @"fog_vol_density"; // 可选：默认 0.38，钳制 0.05..1.20
static NSString *const kCVFKeyColor    = @"fog_vol_color";   // 可选：默认 D8E4F0
static NSString *const kCVFDefaultColor = @"D8E4F0";

// ---------------------------------------------------------------------------
// 数据结构
// ---------------------------------------------------------------------------
typedef struct {
    int ix, iz;            // 世界格坐标（固定）
    float density;         // 0..1 基础密度（世界格哈希，固定）
    float centerY;         // 世界坐标雾团/雾带中心高度（首次生成时锚定，之后固定）
    float halfThick;       // 垂直半厚度（世界单位）
    float fade;            // 0..1 当前权重（淡入/淡出）
    float target;          // 0..1 目标权重
    float delay;           // 新格淡入延迟（秒）
    float age;             // 已在网格中的时间（秒）
} CVFCell;

typedef struct {
    uint32_t valid;        // 1=相机有效且有活跃雾格；0=跳过渲染（零 GL 工作）
    float time;            // 秒（mod 3600，供世界锚定噪声缓慢漂移）
    float eye[3];          // 世界坐标相机位置
    float right[3];        // 相机基向量（cameraToWorld 三列）
    float up[3];
    float back[3];
    float projX, projY;    // 投影矩阵 m00、m11
    float projZ22, projZ32;// 投影矩阵 m22、m32（世界射线→场景深度换算用）
    float gridOrigin[2];   // 网格第 0 列/行的世界 XZ 起点
    float gridInv;         // 1 / (CVF_CELL_SIZE * CVF_GRID_TEX)
    float maxDist;
    float noiseScale;      // 1 / CVF_NOISE_BLOCKS
    float density;         // 全局消光系数
    float light[3];
    float shade[3];
    int steps;             // 8 / 12 / 16
    int resDiv;            // 4（低）或 2（中/高）
    float grid[CVF_GRID_TEX * CVF_GRID_TEX * 4]; // RGBA：密度、权重、中心Y、半厚度
} CVFSnapshot;

typedef struct {
    GLint readFBO, drawFBO;
    GLint viewport[4];
    GLint program, arrayBuffer, activeTexture, vao;
    GLint renderbuffer;
    GLint tex[3], tex3d[3], sampler[3];
    GLint blendSrcRGB, blendDstRGB, blendSrcA, blendDstA;
    GLint blendEqRGB, blendEqA;
    GLint depthFunc;
    GLboolean depthMask;
    GLboolean colorMask[4];
    GLboolean blend, depth, cull, scissor, stencil;
} CVFGLState;

typedef struct {
    int state;             // CVF_DEPTH_*
    GLuint tex;            // 可直接采样的深度纹理
    float uvOffset[2];     // 深度采样 UV 偏移（视口在附件中的位置）
    float uvScale[2];      // 深度采样 UV 缩放
    float lod;             // 纹理层级（通常 0）
    int attachType;
    int depthBits;
    int stencilBits;
    int samples;
    int glErr;
    int reversed;          // 1=反向 Z（游戏当前 GL_DEPTH_FUNC 为 GREATER/GEQUAL）
    int colorType;         // 入口 COLOR_ATTACHMENT0 的类型（R174）
    GLuint entryColorRB;   // 入口颜色 renderbuffer（R174；0=无）
} CVFDepthInfo;

// ---------------------------------------------------------------------------
// 原子共享状态（主线程写 / 渲染线程读）
// ---------------------------------------------------------------------------
static _Atomic uint32_t gSeq = 0;
static CVFSnapshot gSharedSnapshot;          // seqlock 保护
static _Atomic int gEnabled = 0;
static _Atomic int gPaused = 0;
static _Atomic int gBypassed = 0;
static _Atomic int gDesignOnly = 0;          // 1=深度不可用（仅设计回退）
static _Atomic int gHasFog = 0;              // 1=已发布有效快照且有活跃雾格
static _Atomic int gReleasePending = 0;
static _Atomic uint32_t gHookTicks = 0;
static _Atomic uint32_t gRenderFrames = 0;
static _Atomic int gFailures = 0;
static _Atomic int gLastFailCode = 0;
static _Atomic uint32_t gLastRenderUs = 0;
static _Atomic uint32_t gMaxRenderUs = 0;
static _Atomic uint32_t gActiveCells = 0;
static _Atomic int gDepthState = CVF_DEPTH_UNPROBED;
static _Atomic int gDepthAttach = 0;
static _Atomic int gDepthBits = 0;
static _Atomic int gDepthSamples = 0;
static _Atomic int gDepthErr = 0;
static _Atomic int gDepthReversed = 0;
static _Atomic int gProbeAttempts = 0;
static _Atomic int gLastEntryFBO = -1;
static _Atomic int gGLReady = 0;

// 仅渲染线程访问的 GL 资源
static GLuint gProgRay = 0, gProgComp = 0, gVAO = 0, gVBO = 0;
static GLuint gCellTex = 0, gNoiseTex3D = 0;
static GLuint gFogTex = 0, gFogFBO = 0;
static int gFogW = 0, gFogH = 0;
static GLuint gProgBlur = 0, gBlurTex = 0, gBlurFBO = 0;   // R175：Myopia 风格 5-tap 模糊 pass
static int gBlurW = 0, gBlurH = 0;
static GLint gU_BlurSrc = -1, gU_BlurStep = -1;
static GLuint gDepthTex = 0, gDepthFBO = 0;
static int gDepthW = 0, gDepthH = 0;
// R174：入口 FBO 是 MSAA 时，先把同名颜色/深度附件 blit 解到这两个单采样目标（尺寸=入口视口）
static GLuint gColorResolveTex = 0, gColorResolveFBO = 0;
static int gResolveW = 0, gResolveH = 0;
// R174：MSAA 解算用的"同名格式"单采样缓冲（颜色：renderbuffer 挂 COLOR_ATTACHMENT0；深度：深度-only FBO）。
// MSAA 的 glBlitFramebuffer 要求源/目标 internalFormat 一致，因此同名格式只能建成 renderbuffer。
static GLuint gMsaaColorRB = 0, gMsaaColorFBO = 0, gMsaaColorDepthRB = 0;
static GLuint gMsaaDepthRB = 0, gMsaaDepthFBO = 0;
static int gMsaaW = 0, gMsaaH = 0;
static GLenum gMsaaColorFmt = 0, gMsaaDepthFmt = 0;
static GLenum gDepthFmt = 0;
static GLuint gSamplerNearest = 0, gSamplerLinear = 0, gSamplerRepeat = 0;
static GLint gU_DepthTex = -1, gU_CellTex = -1, gU_NoiseTex = -1;
static GLint gU_DepthUVOffset = -1, gU_DepthUVScale = -1, gU_DepthLod = -1, gU_ReversedZ = -1;
static GLint gU_ProjXY = -1, gU_ProjZ = -1, gU_CamBasis = -1, gU_Eye = -1;
static GLint gU_GridOrigin = -1, gU_GridInv = -1, gU_MaxDist = -1, gU_Steps = -1, gU_Density = -1;
static GLint gU_FogLight = -1, gU_FogShade = -1, gU_NoiseScale = -1, gU_NoiseOffset = -1;
static GLint gU_FogTex = -1;
static GLint gU_SceneTex = -1, gU_UseScene = -1;

// 仅主线程访问的配置缓存与模拟状态
static BOOL gCfgOn = NO;
static int gQuality = 1;
static int gSteps = 12;
static int gResDiv = 2;
static float gDensity = 0.38f;
static float gBaseColor[3] = {0.847f, 0.894f, 0.941f};
static float gFogLight[3] = {0.89f, 0.92f, 0.93f};
static float gFogShade[3] = {0.51f, 0.60f, 0.77f};
static CVFCell gCells[CVF_GRID_N * CVF_GRID_N];
static int gCenterIx = INT_MAX, gCenterIz = INT_MAX;
static BOOL gGridReady = NO;
static BOOL gCamReady = NO;
static BOOL gPerfHold = NO;
static int gRetryTicks = 0;
static int gPerfPollTicks = 0;
static CFTimeInterval gLastTick = 0.0;

@interface CalenorVolumeFogDriver : NSObject
- (void)tick:(CADisplayLink *)link;
@end
static CalenorVolumeFogDriver *gDriver = nil;
static CADisplayLink *gLink = nil;
static BOOL gLifecycleObserved = NO;

static void CVFDriverTick(void);
static void CVFPublishEmpty(void);
static void CVFDestroyGL(void);
static void CVFLoadConfig(void);
static BOOL CVFReadSnapshot(CVFSnapshot *out);
static BOOL CVFEnsureDepthTarget(int w, int h, GLenum internalFmt);
static BOOL CVFEnsureResolveTargets(int w, int h);

#pragma mark - 基础工具

static inline float CVFClamp(float x, float lo, float hi) {
    return x < lo ? lo : (x > hi ? hi : x);
}

static inline int CVFFloorDiv(int a, int b) {
    int q = a / b;
    int r = a % b;
    return (r < 0) ? (q - 1) : q;
}

static inline float CVFHash01(int ix, int iz, uint32_t salt) {
    uint32_t h = ((uint32_t)ix * 374761393u) ^ ((uint32_t)iz * 668265263u) ^ (salt * 2246822519u);
    h ^= h >> 13;
    h *= 1274126177u;
    h ^= h >> 16;
    return (float)(h & 0xFFFFFFu) / 16777215.0f;
}

static inline uint32_t CVFWrapMod(int v, int p) {
    int m = v % p;
    return (uint32_t)(m < 0 ? m + p : m);
}

static float CVFLattice3(int x, int y, int z, int period, uint32_t salt) {
    uint32_t h = (CVFWrapMod(x, period) * 374761393u)
               ^ (CVFWrapMod(y, period) * 668265263u)
               ^ (CVFWrapMod(z, period) * 2246822519u)
               ^ salt;
    h ^= h >> 13;
    h *= 1274126177u;
    h ^= h >> 16;
    return (float)(h & 0xFFFFFFu) / 16777215.0f;
}

// 周期晶格值噪声（x/y/z 以“晶格数”为单位，period 为整数周期 → 纹理边界无缝平铺）
static float CVFPeriodicNoise3(float x, float y, float z, int period, uint32_t salt) {
    int ix = (int)floorf(x), iy = (int)floorf(y), iz = (int)floorf(z);
    float fx = x - (float)ix, fy = y - (float)iy, fz = z - (float)iz;
    float ux = fx * fx * (3.0f - 2.0f * fx);
    float uy = fy * fy * (3.0f - 2.0f * fy);
    float uz = fz * fz * (3.0f - 2.0f * fz);
    float c000 = CVFLattice3(ix,     iy,     iz,     period, salt);
    float c100 = CVFLattice3(ix + 1, iy,     iz,     period, salt);
    float c010 = CVFLattice3(ix,     iy + 1, iz,     period, salt);
    float c110 = CVFLattice3(ix + 1, iy + 1, iz,     period, salt);
    float c001 = CVFLattice3(ix,     iy,     iz + 1, period, salt);
    float c101 = CVFLattice3(ix + 1, iy,     iz + 1, period, salt);
    float c011 = CVFLattice3(ix,     iy + 1, iz + 1, period, salt);
    float c111 = CVFLattice3(ix + 1, iy + 1, iz + 1, period, salt);
    float x00 = c000 + (c100 - c000) * ux;
    float x10 = c010 + (c110 - c010) * ux;
    float x01 = c001 + (c101 - c001) * ux;
    float x11 = c011 + (c111 - c011) * ux;
    float y0 = x00 + (x10 - x00) * uy;
    float y1 = x01 + (x11 - x01) * uy;
    return y0 + (y1 - y0) * uz;
}

static void CVFComputeColors(const float base[3], float light[3], float shade[3]) {
    static const float warm[3] = {1.00f, 0.97f, 0.90f};
    static const float cool[3] = {0.56f, 0.64f, 0.78f};
    for (int i = 0; i < 3; i++) {
        light[i] = CVFClamp(base[i] * 0.70f + warm[i] * 0.30f, 0.0f, 1.0f);
        shade[i] = CVFClamp(base[i] * cool[i] + 0.035f, 0.0f, 1.0f);
    }
}

#pragma mark - 着色器（GLSL ES 3.00）

static const char *kCVFPostVS =
"#version 300 es\n"
"precision highp float;\n"
"layout(location = 0) in vec2 aPos;\n"
"out vec2 vUV;\n"
"void main(){\n"
"  vUV = aPos * 0.5 + 0.5;\n"
"  gl_Position = vec4(aPos, 0.0, 1.0);\n"
"}\n";

// 体积雾 raymarch：每像素重建世界射线，按入口 FBO 深度截止，8..16 步积分。
// 输出预乘（scatter, alpha=1-T），合成阶段用 ONE / ONE_MINUS_SRC_ALPHA 叠加。
static const char *kCVFRayFS =
"#version 300 es\n"
"precision highp float;\n"
"precision highp sampler2D;\n"
"precision highp sampler3D;\n"
"in vec2 vUV;\n"
"out vec4 fragColor;\n"
"uniform sampler2D uDepthTex;\n"
"uniform sampler2D uCellTex;\n"
"uniform sampler3D uNoiseTex;\n"
"uniform vec2 uDepthUVOffset;\n"
"uniform vec2 uDepthUVScale;\n"
"uniform float uDepthLod;\n"
"uniform float uReversedZ;\n"
"uniform vec2 uProjXY;\n"
"uniform vec2 uProjZ;\n"
"uniform mat3 uCamBasis;\n"
"uniform vec3 uEye;\n"
"uniform vec2 uGridOrigin;\n"
"uniform float uGridInv;\n"
"uniform float uMaxDist;\n"
"uniform int uSteps;\n"
"uniform float uDensity;\n"
"uniform vec3 uFogLight;\n"
"uniform vec3 uFogShade;\n"
"uniform float uNoiseScale;\n"
"uniform vec3 uNoiseOffset;\n"
"float cvfIgn(vec2 p){\n"
"  return fract(52.9829189 * fract(dot(p, vec2(0.06711056, 0.00583715))));\n"
"}\n"
"float cvfDensity(vec3 p, out float tint){\n"
"  tint = 0.5;\n"
"  vec2 guv = (p.xz - uGridOrigin) * uGridInv;\n"
"  vec4 c = texture(uCellTex, guv);\n"
"  float base = c.r * c.g;\n"
"  if (base <= 0.0005) return 0.0;\n"
"  float n = texture(uNoiseTex, p * uNoiseScale + uNoiseOffset).r;\n"
"  float hh = max(c.a, 0.25);\n"
"  float cy = c.b + (n - 0.5) * hh * 0.50;\n"
"  float dy = abs(p.y - cy) / hh;\n"
"  float prof = clamp(1.0 - dy * dy, 0.0, 1.0);\n"
"  prof = prof * prof * (3.0 - 2.0 * prof);\n"
"  float wisp = smoothstep(0.24, 0.76, n);\n"
"  tint = clamp(0.30 + 0.70 * n, 0.0, 1.0);\n"
"  return base * prof * (0.35 + 0.85 * wisp);\n"
"}\n"
"void main(){\n"
"  vec2 ndc = vUV * 2.0 - 1.0;\n"
"  vec3 dCam = vec3(ndc.x / uProjXY.x, ndc.y / uProjXY.y, -1.0);\n"
"  float rayLen = length(dCam);\n"
"  vec3 rd = normalize(uCamBasis * dCam);\n"
"  vec2 duv = clamp(uDepthUVOffset + vUV * uDepthUVScale, vec2(0.0), vec2(1.0));\n"
"  float d = clamp(textureLod(uDepthTex, duv, uDepthLod).r, 0.0, 1.0);\n"
"  if (uReversedZ > 0.5) d = 1.0 - d;\n"
"  float denom = min(d + uProjZ.x, -1e-6);\n"
"  float sceneS = uProjZ.y / denom;\n"
"  float sceneT = sceneS * rayLen;\n"
"  float tMax = min(sceneT, uMaxDist);\n"
"  const float tMin = 0.15;\n"
"  if (tMax <= tMin + 0.05) { fragColor = vec4(0.0); return; }\n"
"  int steps = uSteps;\n"
"  if (steps < 4) steps = 4;\n"
"  if (steps > 16) steps = 16;\n"
"  float dt = (tMax - tMin) / float(steps);\n"
"  float jitter = cvfIgn(gl_FragCoord.xy);\n"
"  float t = tMin + dt * jitter;\n"
"  vec3 scatter = vec3(0.0);\n"
"  float T = 1.0;\n"
"  for (int i = 0; i < 16; i++) {\n"
"    if (i >= steps) break;\n"
"    vec3 p = uEye + rd * t;\n"
"    float tint = 0.5;\n"
"    float dens = cvfDensity(p, tint);\n"
"    if (dens > 0.0005) {\n"
"      float a = 1.0 - exp(-dens * uDensity * dt);\n"
"      vec3 lit = mix(uFogShade, uFogLight, tint);\n"
"      scatter += T * a * lit;\n"
"      T *= (1.0 - a);\n"
"      if (T < 0.02) break;\n"
"    }\n"
"    t += dt;\n"
"  }\n"
"  fragColor = vec4(clamp(scatter, 0.0, 1.0), clamp(1.0 - T, 0.0, 1.0));\n"
"}\n";

static const char *kCVFCompFS =
"#version 300 es\n"
"precision highp float;\n"
"in vec2 vUV;\n"
"out vec4 fragColor;\n"
"uniform sampler2D uFogTex;\n"
"uniform sampler2D uSceneTex;\n"
"uniform float uUseScene;\n"
"void main(){\n"
"  vec4 fog = texture(uFogTex, vUV);\n"
"  if (uUseScene > 0.5) {\n"
"    vec3 scene = texture(uSceneTex, vUV).rgb;\n"
"    // 入口是 renderbuffer 颜色：必须读-混-写一次（入口 FBO 上没有场景颜色纹理可直接混）\n"
"    fragColor = vec4(scene * (1.0 - fog.a) + fog.rgb, 1.0);\n"
"  } else {\n"
"    fragColor = fog;\n"
"  }\n"
"}\n";

// R175：Myopia 风格 5-tap 高斯（权重 .227027/.316216/.070270，偏移 1.384615/3.230769 个 stepUV）
static const char *kCVFBlurFS =
"#version 300 es\n"
"precision highp float;\n"
"in vec2 vUV;\n"
"out vec4 fragColor;\n"
"uniform sampler2D uBlurSrc;\n"
"uniform vec2 uBlurStep;\n"
"void main(){\n"
"  vec4 c = texture(uBlurSrc, vUV) * 0.227027;\n"
"  c += texture(uBlurSrc, vUV + uBlurStep * 1.384615) * 0.316216;\n"
"  c += texture(uBlurSrc, vUV - uBlurStep * 1.384615) * 0.316216;\n"
"  c += texture(uBlurSrc, vUV + uBlurStep * 3.230769) * 0.070270;\n"
"  c += texture(uBlurSrc, vUV - uBlurStep * 3.230769) * 0.070270;\n"
"  fragColor = c;\n"
"}\n";

static GLuint CVFCompileShader(GLenum type, const char *src) {
    GLuint sh = glCreateShader(type);
    if (!sh) return 0;
    glShaderSource(sh, 1, &src, NULL);
    glCompileShader(sh);
    GLint ok = 0;
    glGetShaderiv(sh, GL_COMPILE_STATUS, &ok);
    if (!ok) {
        char log[512] = {0};
        glGetShaderInfoLog(sh, (GLsizei)sizeof(log), NULL, log);
        NSLog(@"[Calenor][VolFog] 着色器编译失败: %s", log);
        glDeleteShader(sh);
        return 0;
    }
    return sh;
}

static GLuint CVFBuildProgram(const char *vsSrc, const char *fsSrc) {
    GLuint vs = CVFCompileShader(GL_VERTEX_SHADER, vsSrc);
    if (!vs) return 0;
    GLuint fs = CVFCompileShader(GL_FRAGMENT_SHADER, fsSrc);
    if (!fs) { glDeleteShader(vs); return 0; }
    GLuint prog = glCreateProgram();
    if (!prog) { glDeleteShader(vs); glDeleteShader(fs); return 0; }
    glAttachShader(prog, vs);
    glAttachShader(prog, fs);
    glBindAttribLocation(prog, 0, "aPos");
    glLinkProgram(prog);
    GLint ok = 0;
    glGetProgramiv(prog, GL_LINK_STATUS, &ok);
    glDetachShader(prog, vs);
    glDetachShader(prog, fs);
    glDeleteShader(vs);
    glDeleteShader(fs);
    if (!ok) {
        char log[512] = {0};
        glGetProgramInfoLog(prog, (GLsizei)sizeof(log), NULL, log);
        NSLog(@"[Calenor][VolFog] 程序链接失败: %s", log);
        glDeleteProgram(prog);
        return 0;
    }
    return prog;
}

#pragma mark - GL 状态保存 / 恢复

static void CVFSaveState(CVFGLState *s) {
    memset(s, 0, sizeof(*s));
    glGetIntegerv(GL_READ_FRAMEBUFFER_BINDING, &s->readFBO);
    glGetIntegerv(GL_DRAW_FRAMEBUFFER_BINDING, &s->drawFBO);
    glGetIntegerv(GL_VIEWPORT, s->viewport);
    glGetIntegerv(GL_CURRENT_PROGRAM, &s->program);
    glGetIntegerv(GL_ARRAY_BUFFER_BINDING, &s->arrayBuffer);
    glGetIntegerv(GL_ACTIVE_TEXTURE, &s->activeTexture);
    glGetIntegerv(GL_VERTEX_ARRAY_BINDING, &s->vao);
    glGetIntegerv(GL_RENDERBUFFER_BINDING, &s->renderbuffer);
    for (int i = 0; i < 3; i++) {
        glActiveTexture(GL_TEXTURE0 + (GLenum)i);
        glGetIntegerv(GL_TEXTURE_BINDING_2D, &s->tex[i]);
        glGetIntegerv(GL_TEXTURE_BINDING_3D, &s->tex3d[i]);
        glGetIntegerv(GL_SAMPLER_BINDING, &s->sampler[i]);
    }
    glActiveTexture((GLenum)s->activeTexture);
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

static void CVFRestoreState(const CVFGLState *s) {
    glBindVertexArray((GLuint)s->vao);
    glBindBuffer(GL_ARRAY_BUFFER, (GLuint)s->arrayBuffer);
    glBindRenderbuffer(GL_RENDERBUFFER, (GLuint)s->renderbuffer);
    glUseProgram((GLuint)s->program);
    for (int i = 0; i < 3; i++) {
        glActiveTexture(GL_TEXTURE0 + (GLenum)i);
        glBindTexture(GL_TEXTURE_2D, (GLuint)s->tex[i]);
        glBindTexture(GL_TEXTURE_3D, (GLuint)s->tex3d[i]);
        glBindSampler((GLuint)i, (GLuint)s->sampler[i]);
    }
    glActiveTexture((GLenum)s->activeTexture);
    glBindFramebuffer(GL_READ_FRAMEBUFFER, (GLuint)s->readFBO);
    glBindFramebuffer(GL_DRAW_FRAMEBUFFER, (GLuint)s->drawFBO);
    glViewport(s->viewport[0], s->viewport[1], s->viewport[2], s->viewport[3]);
    glColorMask(s->colorMask[0], s->colorMask[1], s->colorMask[2], s->colorMask[3]);
    glDepthMask(s->depthMask);
    glDepthFunc((GLenum)s->depthFunc);
    glBlendEquationSeparate((GLenum)s->blendEqRGB, (GLenum)s->blendEqA);
    glBlendFuncSeparate((GLenum)s->blendSrcRGB, (GLenum)s->blendDstRGB,
                        (GLenum)s->blendSrcA, (GLenum)s->blendDstA);
    if (s->blend) glEnable(GL_BLEND); else glDisable(GL_BLEND);
    if (s->depth) glEnable(GL_DEPTH_TEST); else glDisable(GL_DEPTH_TEST);
    if (s->cull) glEnable(GL_CULL_FACE); else glDisable(GL_CULL_FACE);
    if (s->scissor) glEnable(GL_SCISSOR_TEST); else glDisable(GL_SCISSOR_TEST);
    if (s->stencil) glEnable(GL_STENCIL_TEST); else glDisable(GL_STENCIL_TEST);
}

static void CVFDrainErrors(void) {
    for (int i = 0; i < 16; i++) {
        if (glGetError() == GL_NO_ERROR) break;
    }
}

#pragma mark - 程序化纹理 / 采样器 / 离屏目标

// 32³ 可平铺 3D 噪声（R8，REPEAT+LINEAR）：三档周期晶格叠加，世界坐标采样，单次 texture 查表代替逐步哈希。
static GLuint CVFMakeNoise3DTexture(void) {
    const int S = CVF_NOISE_SIZE;
    size_t total = (size_t)S * (size_t)S * (size_t)S;
    uint8_t *data = (uint8_t *)malloc(total);
    if (!data) return 0;
    for (int z = 0; z < S; z++) {
        float wz = ((float)z + 0.5f) / (float)S;
        for (int y = 0; y < S; y++) {
            float wy = ((float)y + 0.5f) / (float)S;
            for (int x = 0; x < S; x++) {
                float wx = ((float)x + 0.5f) / (float)S;
                float n = 0.50f * CVFPeriodicNoise3(wx * 4.0f, wy * 4.0f, wz * 4.0f, 4, 0x9E3779B9u)
                        + 0.32f * CVFPeriodicNoise3(wx * 8.0f, wy * 8.0f, wz * 8.0f, 8, 0x85EBCA6Bu)
                        + 0.18f * CVFPeriodicNoise3(wx * 16.0f, wy * 16.0f, wz * 16.0f, 16, 0xC2B2AE35u);
                n = CVFClamp((n - 0.22f) / 0.56f, 0.0f, 1.0f);
                data[((size_t)z * (size_t)S + (size_t)y) * (size_t)S + (size_t)x] =
                    (uint8_t)lroundf(n * 255.0f);
            }
        }
    }
    GLuint tex = 0;
    glGenTextures(1, &tex);
    if (!tex) { free(data); return 0; }
    glActiveTexture(GL_TEXTURE0);
    glBindTexture(GL_TEXTURE_3D, tex);
    glTexParameteri(GL_TEXTURE_3D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_3D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_3D, GL_TEXTURE_WRAP_S, GL_REPEAT);
    glTexParameteri(GL_TEXTURE_3D, GL_TEXTURE_WRAP_T, GL_REPEAT);
    glTexParameteri(GL_TEXTURE_3D, GL_TEXTURE_WRAP_R, GL_REPEAT);
    glTexImage3D(GL_TEXTURE_3D, 0, GL_R8, S, S, S, 0, GL_RED, GL_UNSIGNED_BYTE, data);
    free(data);
    if (glGetError() != GL_NO_ERROR) {
        CVFDrainErrors();
        glDeleteTextures(1, &tex);
        return 0;
    }
    return tex;
}

static GLuint CVFMakeCellTexture(void) {
    GLuint tex = 0;
    glGenTextures(1, &tex);
    if (!tex) return 0;
    glActiveTexture(GL_TEXTURE0);
    glBindTexture(GL_TEXTURE_2D, tex);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    float zeros[CVF_GRID_TEX * CVF_GRID_TEX * 4];
    memset(zeros, 0, sizeof(zeros));
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA16F, CVF_GRID_TEX, CVF_GRID_TEX, 0, GL_RGBA, GL_FLOAT, zeros);
    if (glGetError() != GL_NO_ERROR) {
        CVFDrainErrors();
        glDeleteTextures(1, &tex);
        return 0;
    }
    return tex;
}

static BOOL CVFBuildSamplers(void) {
    glGenSamplers(1, &gSamplerNearest);
    glGenSamplers(1, &gSamplerLinear);
    glGenSamplers(1, &gSamplerRepeat);
    if (!gSamplerNearest || !gSamplerLinear || !gSamplerRepeat) return NO;
    // 深度纹理：最近邻 + 钳制，并强制关闭比较模式（避免游戏把深度纹理设成 shadow compare）
    glSamplerParameteri(gSamplerNearest, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    glSamplerParameteri(gSamplerNearest, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    glSamplerParameteri(gSamplerNearest, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glSamplerParameteri(gSamplerNearest, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    glSamplerParameteri(gSamplerNearest, GL_TEXTURE_WRAP_R, GL_CLAMP_TO_EDGE);
    glSamplerParameteri(gSamplerNearest, GL_TEXTURE_COMPARE_MODE, GL_NONE);
    // 雾格表 / 离屏雾色：线性 + 钳制
    glSamplerParameteri(gSamplerLinear, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
    glSamplerParameteri(gSamplerLinear, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    glSamplerParameteri(gSamplerLinear, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glSamplerParameteri(gSamplerLinear, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    glSamplerParameteri(gSamplerLinear, GL_TEXTURE_WRAP_R, GL_CLAMP_TO_EDGE);
    glSamplerParameteri(gSamplerLinear, GL_TEXTURE_COMPARE_MODE, GL_NONE);
    // 3D 噪声：线性 + 重复（与纹理自身参数一致）
    glSamplerParameteri(gSamplerRepeat, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
    glSamplerParameteri(gSamplerRepeat, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    glSamplerParameteri(gSamplerRepeat, GL_TEXTURE_WRAP_S, GL_REPEAT);
    glSamplerParameteri(gSamplerRepeat, GL_TEXTURE_WRAP_T, GL_REPEAT);
    glSamplerParameteri(gSamplerRepeat, GL_TEXTURE_WRAP_R, GL_REPEAT);
    glSamplerParameteri(gSamplerRepeat, GL_TEXTURE_COMPARE_MODE, GL_NONE);
    if (glGetError() != GL_NO_ERROR) {
        CVFDrainErrors();
        return NO;
    }
    return YES;
}

static BOOL CVFBuildGeometry(void) {
    static const GLfloat tri[6] = {-1.0f, -1.0f, 3.0f, -1.0f, -1.0f, 3.0f};
    glGenVertexArrays(1, &gVAO);
    if (!gVAO) return NO;
    glBindVertexArray(gVAO);
    glGenBuffers(1, &gVBO);
    if (!gVBO) {
        glBindVertexArray(0);
        return NO;
    }
    glBindBuffer(GL_ARRAY_BUFFER, gVBO);
    glBufferData(GL_ARRAY_BUFFER, (GLsizeiptr)sizeof(tri), tri, GL_STATIC_DRAW);
    glEnableVertexAttribArray(0);
    glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, (GLsizei)(2 * sizeof(GLfloat)), (const void *)0);
    glBindVertexArray(0);
    glBindBuffer(GL_ARRAY_BUFFER, 0);
    if (glGetError() != GL_NO_ERROR) {
        CVFDrainErrors();
        return NO;
    }
    return YES;
}

// 离屏雾色/alpha 目标：RGBA8（预乘 scatter + 覆盖率），LINEAR 采样用于升采样合成
static BOOL CVFEnsureFogTarget(int w, int h) {
    if (gFogTex && gFogFBO && gFogW == w && gFogH == h) return YES;
    if (gFogFBO) { glDeleteFramebuffers(1, &gFogFBO); gFogFBO = 0; }
    if (gFogTex) { glDeleteTextures(1, &gFogTex); gFogTex = 0; }
    gFogW = 0; gFogH = 0;
    if (gBlurFBO) { glDeleteFramebuffers(1, &gBlurFBO); gBlurFBO = 0; }
    if (gBlurTex) { glDeleteTextures(1, &gBlurTex); gBlurTex = 0; }
    gBlurW = 0; gBlurH = 0;
    GLuint tex = 0, fbo = 0;
    glActiveTexture(GL_TEXTURE0);
    glGenTextures(1, &tex);
    if (!tex) return NO;
    glBindTexture(GL_TEXTURE_2D, tex);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, w, h, 0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
    if (glGetError() != GL_NO_ERROR) {
        CVFDrainErrors();
        glDeleteTextures(1, &tex);
        return NO;
    }
    glGenFramebuffers(1, &fbo);
    if (!fbo) { glDeleteTextures(1, &tex); return NO; }
    glBindFramebuffer(GL_FRAMEBUFFER, fbo);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, tex, 0);
    GLenum st = glCheckFramebufferStatus(GL_FRAMEBUFFER);
    if (st != GL_FRAMEBUFFER_COMPLETE) {
        CVFDrainErrors();
        glBindFramebuffer(GL_FRAMEBUFFER, 0);
        glDeleteFramebuffers(1, &fbo);
        glDeleteTextures(1, &tex);
        return NO;
    }
    gFogTex = tex;
    gFogFBO = fbo;
    gFogW = w;
    gFogH = h;
    return YES;
}

// R175：模糊 ping-pong 目标（与雾目标同尺寸 RGBA8 LINEAR）
static BOOL CVFEnsureBlurTarget(int w, int h) {
    if (gBlurTex && gBlurFBO && gBlurW == w && gBlurH == h) return YES;
    if (gBlurFBO) { glDeleteFramebuffers(1, &gBlurFBO); gBlurFBO = 0; }
    if (gBlurTex) { glDeleteTextures(1, &gBlurTex); gBlurTex = 0; }
    gBlurW = 0; gBlurH = 0;
    GLuint tex = 0, fbo = 0;
    glActiveTexture(GL_TEXTURE0);
    glGenTextures(1, &tex);
    if (!tex) return NO;
    glBindTexture(GL_TEXTURE_2D, tex);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, w, h, 0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
    if (glGetError() != GL_NO_ERROR) {
        CVFDrainErrors();
        glDeleteTextures(1, &tex);
        return NO;
    }
    glGenFramebuffers(1, &fbo);
    if (!fbo) { glDeleteTextures(1, &tex); return NO; }
    glBindFramebuffer(GL_FRAMEBUFFER, fbo);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, tex, 0);
    GLenum st = glCheckFramebufferStatus(GL_FRAMEBUFFER);
    if (st != GL_FRAMEBUFFER_COMPLETE) {
        CVFDrainErrors();
        glBindFramebuffer(GL_FRAMEBUFFER, 0);
        glDeleteFramebuffers(1, &fbo);
        glDeleteTextures(1, &tex);
        return NO;
    }
    gBlurTex = tex;
    gBlurFBO = fbo;
    gBlurW = w;
    gBlurH = h;
    return YES;
}

// 自建单采样深度纹理 + FBO（R174：renderbuffer 深度路径的解算目标）。
// 说明：GLES3 的 MSAA 解算（glBlitFramebuffer）要求 DRAW FBO 是"单采样、且深度/模板不是 FBO 的纹理附件"，
// 所以不能直接把 GL_DEPTH24_STENCIL8 纹理挂上再解 MSAA；这里只建单通道深度纹理（DEPTH_COMPONENT24 /
// DEPTH_COMPONENT32F），由调用方用一个临时深度-only 缓冲先解 MSAA（如需要），再 blit 进本纹理。
static BOOL CVFEnsureDepthTarget(int w, int h, GLenum internalFmt) {
    if (gDepthTex && gDepthFBO && gDepthW == w && gDepthH == h && gDepthFmt == internalFmt) return YES;
    if (gDepthFBO) { glDeleteFramebuffers(1, &gDepthFBO); gDepthFBO = 0; }
    if (gDepthTex) { glDeleteTextures(1, &gDepthTex); gDepthTex = 0; }
    gDepthW = 0; gDepthH = 0; gDepthFmt = 0;
    GLenum format = GL_DEPTH_COMPONENT;
    GLenum type = GL_UNSIGNED_INT;
    if (internalFmt == GL_DEPTH_COMPONENT32F) type = GL_FLOAT;
    GLuint tex = 0, fbo = 0;
    glActiveTexture(GL_TEXTURE0);
    glGenTextures(1, &tex);
    if (!tex) return NO;
    glBindTexture(GL_TEXTURE_2D, tex);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    glTexImage2D(GL_TEXTURE_2D, 0, internalFmt, w, h, 0, format, type, NULL);
    if (glGetError() != GL_NO_ERROR) {
        CVFDrainErrors();
        glDeleteTextures(1, &tex);
        return NO;
    }
    glGenFramebuffers(1, &fbo);
    if (!fbo) { glDeleteTextures(1, &tex); return NO; }
    glBindFramebuffer(GL_FRAMEBUFFER, fbo);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_DEPTH_ATTACHMENT, GL_TEXTURE_2D, tex, 0);
    // 无颜色附件：显式把绘制缓冲设为 NONE，保证深度-only FBO 在 GLES3 下完整
    const GLenum none = GL_NONE;
    glDrawBuffers(1, &none);
    GLenum st = glCheckFramebufferStatus(GL_FRAMEBUFFER);
    if (st != GL_FRAMEBUFFER_COMPLETE) {
        CVFDrainErrors();
        glBindFramebuffer(GL_FRAMEBUFFER, 0);
        glDeleteFramebuffers(1, &fbo);
        glDeleteTextures(1, &tex);
        return NO;
    }
    gDepthTex = tex;
    gDepthFBO = fbo;
    gDepthW = w;
    gDepthH = h;
    gDepthFmt = internalFmt;
    return YES;
}

// R174：入口 FBO 颜色附件的单采样解算目标（RGBA8；入口是 renderbuffer 颜色时方便做读-混-写）。
static BOOL CVFEnsureResolveTargets(int w, int h) {
    if (gColorResolveFBO && gResolveW == w && gResolveH == h) return YES;
    if (gColorResolveFBO) { glDeleteFramebuffers(1, &gColorResolveFBO); gColorResolveFBO = 0; }
    if (gColorResolveTex) { glDeleteTextures(1, &gColorResolveTex); gColorResolveTex = 0; }
    gResolveW = 0; gResolveH = 0;
    GLuint ctex = 0, cfbo = 0;
    glActiveTexture(GL_TEXTURE0);
    glGenTextures(1, &ctex);
    if (!ctex) return NO;
    glBindTexture(GL_TEXTURE_2D, ctex);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, w, h, 0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
    if (glGetError() != GL_NO_ERROR) {
        CVFDrainErrors();
        glDeleteTextures(1, &ctex);
        return NO;
    }
    glGenFramebuffers(1, &cfbo);
    if (!cfbo) { glDeleteTextures(1, &ctex); return NO; }
    glBindFramebuffer(GL_FRAMEBUFFER, cfbo);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, ctex, 0);
    if (glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) {
        CVFDrainErrors();
        glBindFramebuffer(GL_FRAMEBUFFER, 0);
        glDeleteFramebuffers(1, &cfbo);
        glDeleteTextures(1, &ctex);
        return NO;
    }
    gColorResolveTex = ctex;
    gColorResolveFBO = cfbo;
    gResolveW = w;
    gResolveH = h;
    return YES;
}


// R174：MSAA 解算中间目标（单采样 renderbuffer，internalFormat 与源完全一致）。
// 依赖 GLES3 规范 §4.3.2：MSAA→单采样 的 glBlitFramebuffer 要求两侧 internalFormat 相同；且渲染到
// DEPTH_STENCIL 类型的纹理（或挂 FBO 的 renderbuffer）会触发 GL_INVALID_OPERATION，所以深度解算链为
//   入口(MSAA, 同名格式) → gMsaaDepthFBO(单采样 renderbuffer, 同名格式) → gDepthFBO(单采样深度纹理)。
// 颜色解算链同理：入口 → gMsaaColorFBO → gColorResolveTex。
static BOOL CVFEnsureMsaaTargets(int w, int h, GLenum srcColorFmt, GLenum srcDepthFmt) {
    if (gMsaaColorFBO && gMsaaDepthFBO && gMsaaW == w && gMsaaH == h &&
        gMsaaColorFmt == srcColorFmt && gMsaaDepthFmt == srcDepthFmt) return YES;
    if (gMsaaColorFBO) { glDeleteFramebuffers(1, &gMsaaColorFBO); gMsaaColorFBO = 0; }
    if (gMsaaColorRB) { glDeleteRenderbuffers(1, &gMsaaColorRB); gMsaaColorRB = 0; }
    if (gMsaaColorDepthRB) { glDeleteRenderbuffers(1, &gMsaaColorDepthRB); gMsaaColorDepthRB = 0; }
    if (gMsaaDepthFBO) { glDeleteFramebuffers(1, &gMsaaDepthFBO); gMsaaDepthFBO = 0; }
    if (gMsaaDepthRB) { glDeleteRenderbuffers(1, &gMsaaDepthRB); gMsaaDepthRB = 0; }
    gMsaaW = 0; gMsaaH = 0; gMsaaColorFmt = 0; gMsaaDepthFmt = 0;
    if (srcColorFmt == 0) srcColorFmt = GL_RGBA8;
    if (srcDepthFmt == 0) return NO;
    BOOL depthHasStencil = (srcDepthFmt == GL_DEPTH24_STENCIL8 || srcDepthFmt == GL_DEPTH32F_STENCIL8);

    // ---- 颜色目标 FBO（COLOR_ATTACHMENT0 = 同名 renderbuffer，DEPTH_ATTACHMENT = 单采样 24 位，只为完整） ----
    GLuint crb = 0, cdepth = 0, cfbo = 0;
    glGenRenderbuffers(1, &crb);
    if (!crb) goto fail;
    glBindRenderbuffer(GL_RENDERBUFFER, crb);
    glRenderbufferStorage(GL_RENDERBUFFER, srcColorFmt, w, h);
    if (glGetError() != GL_NO_ERROR) { CVFDrainErrors(); goto fail; }
    glGenRenderbuffers(1, &cdepth);
    if (cdepth) {
        glBindRenderbuffer(GL_RENDERBUFFER, cdepth);
        glRenderbufferStorage(GL_RENDERBUFFER, GL_DEPTH_COMPONENT24, w, h);
        if (glGetError() != GL_NO_ERROR) { CVFDrainErrors(); glDeleteRenderbuffers(1, &cdepth); cdepth = 0; }
    }
    glGenFramebuffers(1, &cfbo);
    if (!cfbo) goto fail;
    glBindFramebuffer(GL_FRAMEBUFFER, cfbo);
    glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, crb);
    if (cdepth) glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_DEPTH_ATTACHMENT, GL_RENDERBUFFER, cdepth);
    if (glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) { CVFDrainErrors(); goto fail; }
    gMsaaColorRB = crb; gMsaaColorDepthRB = cdepth; gMsaaColorFBO = cfbo; crb = 0; cdepth = 0; cfbo = 0;

    // ---- 深度目标 FBO（深度-only，同名格式 renderbuffer） ----
    {
        GLuint drb = 0, dfbo = 0;
        glGenRenderbuffers(1, &drb);
        if (!drb) goto fail;
        glBindRenderbuffer(GL_RENDERBUFFER, drb);
        glRenderbufferStorage(GL_RENDERBUFFER, srcDepthFmt, w, h);
        if (glGetError() != GL_NO_ERROR) { CVFDrainErrors(); glDeleteRenderbuffers(1, &drb); goto fail; }
        glGenFramebuffers(1, &dfbo);
        if (!dfbo) { glDeleteRenderbuffers(1, &drb); goto fail; }
        glBindFramebuffer(GL_FRAMEBUFFER, dfbo);
        glFramebufferRenderbuffer(GL_FRAMEBUFFER, depthHasStencil ? GL_DEPTH_STENCIL_ATTACHMENT : GL_DEPTH_ATTACHMENT,
                                  GL_RENDERBUFFER, drb);
        const GLenum none = GL_NONE;
        glDrawBuffers(1, &none);
        if (glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) {
            CVFDrainErrors();
            glDeleteFramebuffers(1, &dfbo);
            glDeleteRenderbuffers(1, &drb);
            goto fail;
        }
        gMsaaDepthRB = drb; gMsaaDepthFBO = dfbo;
    }
    gMsaaColorFmt = srcColorFmt;
    gMsaaDepthFmt = srcDepthFmt;
    gMsaaW = w;
    gMsaaH = h;
    return YES;
fail:
    if (cfbo) glDeleteFramebuffers(1, &cfbo);
    if (crb) glDeleteRenderbuffers(1, &crb);
    if (cdepth) glDeleteRenderbuffers(1, &cdepth);
    if (gMsaaColorFBO) { glDeleteFramebuffers(1, &gMsaaColorFBO); gMsaaColorFBO = 0; }
    if (gMsaaColorRB) { glDeleteRenderbuffers(1, &gMsaaColorRB); gMsaaColorRB = 0; }
    if (gMsaaColorDepthRB) { glDeleteRenderbuffers(1, &gMsaaColorDepthRB); gMsaaColorDepthRB = 0; }
    if (gMsaaDepthFBO) { glDeleteFramebuffers(1, &gMsaaDepthFBO); gMsaaDepthFBO = 0; }
    if (gMsaaDepthRB) { glDeleteRenderbuffers(1, &gMsaaDepthRB); gMsaaDepthRB = 0; }
    gMsaaW = 0; gMsaaH = 0; gMsaaColorFmt = 0; gMsaaDepthFmt = 0;
    return NO;
}

// R174：把入口 FBO 的 renderbuffer 附件解到可采样的单采样目标（深度纹理 / 颜色纹理）。
// 非 MSAA：入口 → gDepthFBO、入口 → gColorResolveFBO 各一次 blit；
// MSAA  ：入口 → 同名 renderbuffer 中间目标 → 可采样纹理（各两次 blit）。
static BOOL CVFResolveRenderbufferAttachments(int entryFBO, int vx, int vy, int w, int h, int samples,
                                              GLenum depthFmt, GLenum colorFmt, BOOL hasColor) {
    if (!CVFEnsureResolveTargets(w, h)) return NO;
    if (!CVFEnsureDepthTarget(w, h, GL_DEPTH_COMPONENT24)) return NO;
    if (samples > 0) {
        if (!CVFEnsureMsaaTargets(w, h, colorFmt, depthFmt)) return NO;
        if (hasColor) {
            glBindFramebuffer(GL_READ_FRAMEBUFFER, (GLuint)entryFBO);
            glBindFramebuffer(GL_DRAW_FRAMEBUFFER, gMsaaColorFBO);
            glBlitFramebuffer(vx, vy, vx + w, vy + h, 0, 0, w, h, GL_COLOR_BUFFER_BIT, GL_NEAREST);
            if (glGetError() != GL_NO_ERROR) { CVFDrainErrors(); return NO; }
            glBindFramebuffer(GL_READ_FRAMEBUFFER, gMsaaColorFBO);
            glBindFramebuffer(GL_DRAW_FRAMEBUFFER, gColorResolveFBO);
            glBlitFramebuffer(0, 0, w, h, 0, 0, w, h, GL_COLOR_BUFFER_BIT, GL_NEAREST);
            if (glGetError() != GL_NO_ERROR) { CVFDrainErrors(); return NO; }
        }
        glBindFramebuffer(GL_READ_FRAMEBUFFER, (GLuint)entryFBO);
        glBindFramebuffer(GL_DRAW_FRAMEBUFFER, gMsaaDepthFBO);
        glBlitFramebuffer(vx, vy, vx + w, vy + h, 0, 0, w, h, GL_DEPTH_BUFFER_BIT, GL_NEAREST);
        if (glGetError() != GL_NO_ERROR) { CVFDrainErrors(); return NO; }
        glBindFramebuffer(GL_READ_FRAMEBUFFER, gMsaaDepthFBO);
        glBindFramebuffer(GL_DRAW_FRAMEBUFFER, gDepthFBO);
        glBlitFramebuffer(0, 0, w, h, 0, 0, w, h, GL_DEPTH_BUFFER_BIT, GL_NEAREST);
        if (glGetError() != GL_NO_ERROR) { CVFDrainErrors(); return NO; }
    } else {
        glBindFramebuffer(GL_READ_FRAMEBUFFER, (GLuint)entryFBO);
        glBindFramebuffer(GL_DRAW_FRAMEBUFFER, gDepthFBO);
        glBlitFramebuffer(vx, vy, vx + w, vy + h, 0, 0, w, h, GL_DEPTH_BUFFER_BIT, GL_NEAREST);
        if (glGetError() != GL_NO_ERROR) { CVFDrainErrors(); return NO; }
        if (hasColor) {
            glBindFramebuffer(GL_READ_FRAMEBUFFER, (GLuint)entryFBO);
            glBindFramebuffer(GL_DRAW_FRAMEBUFFER, gColorResolveFBO);
            glBlitFramebuffer(vx, vy, vx + w, vy + h, 0, 0, w, h, GL_COLOR_BUFFER_BIT, GL_NEAREST);
            if (glGetError() != GL_NO_ERROR) { CVFDrainErrors(); return NO; }
        }
    }
    return YES;
}

static void CVFDestroyGL(void) {
    if (gProgRay) { glDeleteProgram(gProgRay); gProgRay = 0; }
    if (gProgComp) { glDeleteProgram(gProgComp); gProgComp = 0; }
    if (gProgBlur) { glDeleteProgram(gProgBlur); gProgBlur = 0; }
    if (gVBO) { glDeleteBuffers(1, &gVBO); gVBO = 0; }
    if (gVAO) { glDeleteVertexArrays(1, &gVAO); gVAO = 0; }
    if (gCellTex) { glDeleteTextures(1, &gCellTex); gCellTex = 0; }
    if (gNoiseTex3D) { glDeleteTextures(1, &gNoiseTex3D); gNoiseTex3D = 0; }
    if (gSamplerNearest) { glDeleteSamplers(1, &gSamplerNearest); gSamplerNearest = 0; }
    if (gSamplerLinear) { glDeleteSamplers(1, &gSamplerLinear); gSamplerLinear = 0; }
    if (gSamplerRepeat) { glDeleteSamplers(1, &gSamplerRepeat); gSamplerRepeat = 0; }
    if (gFogFBO) { glDeleteFramebuffers(1, &gFogFBO); gFogFBO = 0; }
    if (gFogTex) { glDeleteTextures(1, &gFogTex); gFogTex = 0; }
    gFogW = 0; gFogH = 0;
    if (gDepthFBO) { glDeleteFramebuffers(1, &gDepthFBO); gDepthFBO = 0; }
    if (gDepthTex) { glDeleteTextures(1, &gDepthTex); gDepthTex = 0; }
    gDepthW = 0; gDepthH = 0; gDepthFmt = 0;
    if (gColorResolveFBO) { glDeleteFramebuffers(1, &gColorResolveFBO); gColorResolveFBO = 0; }
    if (gColorResolveTex) { glDeleteTextures(1, &gColorResolveTex); gColorResolveTex = 0; }
    gResolveW = 0; gResolveH = 0;
    if (gMsaaColorFBO) { glDeleteFramebuffers(1, &gMsaaColorFBO); gMsaaColorFBO = 0; }
    if (gMsaaColorRB) { glDeleteRenderbuffers(1, &gMsaaColorRB); gMsaaColorRB = 0; }
    if (gMsaaColorDepthRB) { glDeleteRenderbuffers(1, &gMsaaColorDepthRB); gMsaaColorDepthRB = 0; }
    if (gMsaaDepthFBO) { glDeleteFramebuffers(1, &gMsaaDepthFBO); gMsaaDepthFBO = 0; }
    if (gMsaaDepthRB) { glDeleteRenderbuffers(1, &gMsaaDepthRB); gMsaaDepthRB = 0; }
    gMsaaW = 0; gMsaaH = 0; gMsaaColorFmt = 0; gMsaaDepthFmt = 0;
    gU_DepthTex = gU_CellTex = gU_NoiseTex = -1;
    gU_DepthUVOffset = gU_DepthUVScale = gU_DepthLod = gU_ReversedZ = -1;
    gU_ProjXY = gU_ProjZ = gU_CamBasis = gU_Eye = -1;
    gU_GridOrigin = gU_GridInv = gU_MaxDist = gU_Steps = gU_Density = -1;
    gU_FogLight = gU_FogShade = gU_NoiseScale = gU_NoiseOffset = -1;
    gU_FogTex = -1;
    gU_SceneTex = gU_UseScene = -1;
    gU_BlurSrc = gU_BlurStep = -1;
    atomic_store_explicit(&gGLReady, 0, memory_order_release);
}

static BOOL CVFEnsureGL(void) {
    if (atomic_load_explicit(&gGLReady, memory_order_acquire)) return YES;
    glActiveTexture(GL_TEXTURE0);
    gProgRay = CVFBuildProgram(kCVFPostVS, kCVFRayFS);
    if (!gProgRay) goto fail;
    gProgComp = CVFBuildProgram(kCVFPostVS, kCVFCompFS);
    if (!gProgComp) goto fail;
    gProgBlur = CVFBuildProgram(kCVFPostVS, kCVFBlurFS);
    if (!gProgBlur) goto fail;
    gU_DepthTex = glGetUniformLocation(gProgRay, "uDepthTex");
    gU_CellTex = glGetUniformLocation(gProgRay, "uCellTex");
    gU_NoiseTex = glGetUniformLocation(gProgRay, "uNoiseTex");
    gU_DepthUVOffset = glGetUniformLocation(gProgRay, "uDepthUVOffset");
    gU_DepthUVScale = glGetUniformLocation(gProgRay, "uDepthUVScale");
    gU_DepthLod = glGetUniformLocation(gProgRay, "uDepthLod");
    gU_ReversedZ = glGetUniformLocation(gProgRay, "uReversedZ");
    gU_ProjXY = glGetUniformLocation(gProgRay, "uProjXY");
    gU_ProjZ = glGetUniformLocation(gProgRay, "uProjZ");
    gU_CamBasis = glGetUniformLocation(gProgRay, "uCamBasis");
    gU_Eye = glGetUniformLocation(gProgRay, "uEye");
    gU_GridOrigin = glGetUniformLocation(gProgRay, "uGridOrigin");
    gU_GridInv = glGetUniformLocation(gProgRay, "uGridInv");
    gU_MaxDist = glGetUniformLocation(gProgRay, "uMaxDist");
    gU_Steps = glGetUniformLocation(gProgRay, "uSteps");
    gU_Density = glGetUniformLocation(gProgRay, "uDensity");
    gU_FogLight = glGetUniformLocation(gProgRay, "uFogLight");
    gU_FogShade = glGetUniformLocation(gProgRay, "uFogShade");
    gU_NoiseScale = glGetUniformLocation(gProgRay, "uNoiseScale");
    gU_NoiseOffset = glGetUniformLocation(gProgRay, "uNoiseOffset");
    gU_FogTex = glGetUniformLocation(gProgComp, "uFogTex");
    gU_SceneTex = glGetUniformLocation(gProgComp, "uSceneTex");
    gU_UseScene = glGetUniformLocation(gProgComp, "uUseScene");
    gU_BlurSrc = glGetUniformLocation(gProgBlur, "uBlurSrc");
    gU_BlurStep = glGetUniformLocation(gProgBlur, "uBlurStep");
    if (gU_DepthTex < 0 || gU_CellTex < 0 || gU_NoiseTex < 0 ||
        gU_DepthUVOffset < 0 || gU_DepthUVScale < 0 || gU_DepthLod < 0 || gU_ReversedZ < 0 ||
        gU_ProjXY < 0 || gU_ProjZ < 0 || gU_CamBasis < 0 || gU_Eye < 0 ||
        gU_GridOrigin < 0 || gU_GridInv < 0 || gU_MaxDist < 0 || gU_Steps < 0 || gU_Density < 0 ||
        gU_FogLight < 0 || gU_FogShade < 0 || gU_NoiseScale < 0 || gU_NoiseOffset < 0 ||
        gU_FogTex < 0 || gU_SceneTex < 0 || gU_UseScene < 0 ||
        gU_BlurSrc < 0 || gU_BlurStep < 0) {
        goto fail;
    }
    if (!CVFBuildGeometry()) goto fail;
    gCellTex = CVFMakeCellTexture();
    if (!gCellTex) goto fail;
    gNoiseTex3D = CVFMakeNoise3DTexture();
    if (!gNoiseTex3D) goto fail;
    if (!CVFBuildSamplers()) goto fail;
    if (glGetError() != GL_NO_ERROR) { CVFDrainErrors(); goto fail; }
    atomic_store_explicit(&gGLReady, 1, memory_order_release);
    return YES;
fail:
    CVFDestroyGL();
    return NO;
}

#pragma mark - 深度解析（纹理直采 / renderbuffer 同帧 blit / 仅设计回退）

static const char *CVFDepthStateText(int state) {
    switch (state) {
        case CVF_DEPTH_TEXTURE: return "可读(纹理直采)";
        case CVF_DEPTH_BLIT: return "可读(同帧blit)";
        case CVF_DEPTH_NO_ATTACH: return "不可用(仅设计:无深度附件)";
        case CVF_DEPTH_BLIT_FAIL: return "不可用(仅设计:renderbuffer blit失败)";
        case CVF_DEPTH_TEX_INVALID: return "不可用(仅设计:深度纹理异常)";
        case CVF_DEPTH_MSAA_TEX: return "不可用(仅设计:MSAA深度纹理不支持)";
        case CVF_DEPTH_FBO_FAIL: return "不可用(仅设计:自建深度FBO不完整)";
        default: return "未探测";
    }
}

static BOOL CVFResolveDepth(int entryFBO, int vx, int vy, int w, int h, BOOL reversed, CVFDepthInfo *info) {
    memset(info, 0, sizeof(*info));
    info->state = CVF_DEPTH_TEX_INVALID;
    info->depthBits = -1;
    info->stencilBits = -1;
    info->reversed = reversed ? 1 : 0;

    GLint attachType = GL_NONE, attachName = 0, depthBits = -1, stencilBits = -1;
    GLint colorType = GL_NONE, colorName = 0, colorRbSamples = 0;
    glBindFramebuffer(GL_READ_FRAMEBUFFER, (GLuint)entryFBO);
    glBindFramebuffer(GL_DRAW_FRAMEBUFFER, (GLuint)entryFBO);

    // R174：GL_SAMPLES 取的是"当前绑定 FBO"的采样数，两个方向都绑上入口 FBO 后读到的才是入口自己的。
    // 另外再查附件对象（renderbuffer）的 SAMPLES，两者任一 >0 就按 MSAA 处理（不猜）。
    GLint samples = 0;
    glGetIntegerv(GL_SAMPLES, &samples);
    if (glGetError() != GL_NO_ERROR) { CVFDrainErrors(); samples = 0; }

    // R174：先按 GL_DEPTH_ATTACHMENT 查（绝大多数引擎/FBO 用这个）；查不到（GL_INVALID_ENUM 或 GL_NONE）时再试
    // GL_DEPTH_STENCIL_ATTACHMENT（打包深度+模板的 FBO，如 iOS 默认 drawable）。
    glGetFramebufferAttachmentParameteriv(GL_READ_FRAMEBUFFER, GL_DEPTH_ATTACHMENT,
                                          GL_FRAMEBUFFER_ATTACHMENT_OBJECT_TYPE, &attachType);
    GLenum firstErr = glGetError();
    if (firstErr != GL_NO_ERROR) { CVFDrainErrors(); attachType = GL_NONE; }
    if (attachType == GL_NONE) {
        glGetFramebufferAttachmentParameteriv(GL_READ_FRAMEBUFFER, GL_DEPTH_STENCIL_ATTACHMENT,
                                              GL_FRAMEBUFFER_ATTACHMENT_OBJECT_TYPE, &attachType);
        if (glGetError() != GL_NO_ERROR) { CVFDrainErrors(); attachType = GL_NONE; }
        if (attachType != GL_NONE) {
            GLint nm = 0;
            glGetFramebufferAttachmentParameteriv(GL_READ_FRAMEBUFFER, GL_DEPTH_STENCIL_ATTACHMENT,
                                                  GL_FRAMEBUFFER_ATTACHMENT_OBJECT_NAME, &nm);
            if (glGetError() == GL_NO_ERROR) attachName = nm; else { CVFDrainErrors(); attachName = 0; }
            glGetFramebufferAttachmentParameteriv(GL_READ_FRAMEBUFFER, GL_DEPTH_STENCIL_ATTACHMENT,
                                                  GL_FRAMEBUFFER_ATTACHMENT_DEPTH_SIZE, &depthBits);
            if (glGetError() != GL_NO_ERROR) { CVFDrainErrors(); depthBits = -1; }
            glGetFramebufferAttachmentParameteriv(GL_READ_FRAMEBUFFER, GL_DEPTH_STENCIL_ATTACHMENT,
                                                  GL_FRAMEBUFFER_ATTACHMENT_STENCIL_SIZE, &stencilBits);
            if (glGetError() != GL_NO_ERROR) { CVFDrainErrors(); stencilBits = -1; }
        }
    }
    if (attachType == GL_TEXTURE || attachType == GL_RENDERBUFFER) {
        if (attachName == 0) {
            glGetFramebufferAttachmentParameteriv(GL_READ_FRAMEBUFFER, GL_DEPTH_ATTACHMENT,
                                                  GL_FRAMEBUFFER_ATTACHMENT_OBJECT_NAME, &attachName);
            if (glGetError() != GL_NO_ERROR) { CVFDrainErrors(); attachName = 0; }
        }
        glGetFramebufferAttachmentParameteriv(GL_READ_FRAMEBUFFER, GL_DEPTH_ATTACHMENT,
                                              GL_FRAMEBUFFER_ATTACHMENT_DEPTH_SIZE, &depthBits);
        if (glGetError() != GL_NO_ERROR) { CVFDrainErrors(); depthBits = -1; }
        glGetFramebufferAttachmentParameteriv(GL_READ_FRAMEBUFFER, GL_DEPTH_ATTACHMENT,
                                              GL_FRAMEBUFFER_ATTACHMENT_STENCIL_SIZE, &stencilBits);
        if (glGetError() != GL_NO_ERROR) { CVFDrainErrors(); stencilBits = -1; }
        if (attachType == GL_RENDERBUFFER && attachName > 0) {
            GLint oldRb = 0;
            glGetIntegerv(GL_RENDERBUFFER_BINDING, &oldRb);
            glBindRenderbuffer(GL_RENDERBUFFER, (GLuint)attachName);
            GLint rbs = 0;
            glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_SAMPLES, &rbs);
            if (glGetError() != GL_NO_ERROR) { CVFDrainErrors(); rbs = 0; }
            glBindRenderbuffer(GL_RENDERBUFFER, (GLuint)oldRb);
            if (rbs > samples) samples = rbs;
        }
    }
    glGetFramebufferAttachmentParameteriv(GL_READ_FRAMEBUFFER, GL_COLOR_ATTACHMENT0,
                                          GL_FRAMEBUFFER_ATTACHMENT_OBJECT_TYPE, &colorType);
    if (glGetError() != GL_NO_ERROR) { CVFDrainErrors(); colorType = GL_NONE; }
    if (colorType == GL_RENDERBUFFER || colorType == GL_TEXTURE) {
        glGetFramebufferAttachmentParameteriv(GL_READ_FRAMEBUFFER, GL_COLOR_ATTACHMENT0,
                                              GL_FRAMEBUFFER_ATTACHMENT_OBJECT_NAME, &colorName);
        if (glGetError() != GL_NO_ERROR) { CVFDrainErrors(); colorName = 0; }
        if (colorType == GL_RENDERBUFFER && colorName > 0) {
            GLint oldRb = 0;
            glGetIntegerv(GL_RENDERBUFFER_BINDING, &oldRb);
            glBindRenderbuffer(GL_RENDERBUFFER, (GLuint)colorName);
            glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_SAMPLES, &colorRbSamples);
            if (glGetError() != GL_NO_ERROR) { CVFDrainErrors(); colorRbSamples = 0; }
            glBindRenderbuffer(GL_RENDERBUFFER, (GLuint)oldRb);
            if (colorRbSamples > samples) samples = colorRbSamples;
        }
    }
    info->attachType = (int)attachType;
    info->depthBits = (int)depthBits;
    info->stencilBits = (int)stencilBits;
    info->samples = (int)samples;
    info->glErr = (int)firstErr;
    info->colorType = (int)colorType;
    info->entryColorRB = (colorType == GL_RENDERBUFFER) ? (GLuint)colorName : 0;

    if (attachType == GL_TEXTURE) {
        if (attachName == 0) { info->state = CVF_DEPTH_TEX_INVALID; return NO; }
        if (samples > 0) { info->state = CVF_DEPTH_MSAA_TEX; return NO; }
        GLint level = 0;
        glGetFramebufferAttachmentParameteriv(GL_READ_FRAMEBUFFER, GL_DEPTH_ATTACHMENT,
                                              GL_FRAMEBUFFER_ATTACHMENT_TEXTURE_LEVEL, &level);
        if (glGetError() != GL_NO_ERROR) { CVFDrainErrors(); level = 0; }
        if (level < 0) level = 0;
        // 临时绑定到 0 号单元查询层级尺寸（外层已保存状态，结束时统一恢复）
        glActiveTexture(GL_TEXTURE0);
        glBindTexture(GL_TEXTURE_2D, (GLuint)attachName);
        if (glGetError() != GL_NO_ERROR) { CVFDrainErrors(); info->state = CVF_DEPTH_TEX_INVALID; return NO; }
        GLint tw = 0, th = 0;
        glGetTexLevelParameteriv(GL_TEXTURE_2D, level, GL_TEXTURE_WIDTH, &tw);
        glGetTexLevelParameteriv(GL_TEXTURE_2D, level, GL_TEXTURE_HEIGHT, &th);
        if (glGetError() != GL_NO_ERROR) { CVFDrainErrors(); info->state = CVF_DEPTH_TEX_INVALID; return NO; }
        if (tw <= 0 || th <= 0 || vx < 0 || vy < 0 || w <= 0 || h <= 0 || vx + w > tw || vy + h > th) {
            info->state = CVF_DEPTH_TEX_INVALID;
            return NO;
        }
        info->tex = (GLuint)attachName;
        info->uvOffset[0] = (float)vx / (float)tw;
        info->uvOffset[1] = (float)vy / (float)th;
        info->uvScale[0] = (float)w / (float)tw;
        info->uvScale[1] = (float)h / (float)th;
        info->lod = (float)level;
        info->state = CVF_DEPTH_TEXTURE;
        return YES;
    }

    // R174：renderbuffer 附件（iOS 默认 drawable 与多数引擎的离屏目标都是这种）。
    // 走"同名格式单采样中间目标 → 单采样深度/颜色纹理"的统一解算（见 CVFResolveRenderbufferAttachments）：
    //   · 深度：入口 →（MSAA 时经同名 renderbuffer）→ gDepthFBO 的深度纹理，可供 shader 采样；
    //   · 颜色：入口 →（MSAA 时经同名 renderbuffer）→ gColorResolveTex，合成时做"读-混-写"。
    if (attachType == GL_RENDERBUFFER) {
        GLenum depthFmt = 0, colorFmt = 0;
        if (attachName > 0) {
            GLint oldRb = 0;
            glGetIntegerv(GL_RENDERBUFFER_BINDING, &oldRb);
            glBindRenderbuffer(GL_RENDERBUFFER, (GLuint)attachName);
            GLint df = 0;
            glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_INTERNAL_FORMAT, &df);
            if (glGetError() != GL_NO_ERROR) { CVFDrainErrors(); df = 0; }
            glBindRenderbuffer(GL_RENDERBUFFER, (GLuint)oldRb);
            depthFmt = (GLenum)df;
        }
        if (colorType == GL_RENDERBUFFER && colorName > 0) {
            GLint oldRb = 0;
            glGetIntegerv(GL_RENDERBUFFER_BINDING, &oldRb);
            glBindRenderbuffer(GL_RENDERBUFFER, (GLuint)colorName);
            GLint cf = 0;
            glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_INTERNAL_FORMAT, &cf);
            if (glGetError() != GL_NO_ERROR) { CVFDrainErrors(); cf = 0; }
            glBindRenderbuffer(GL_RENDERBUFFER, (GLuint)oldRb);
            colorFmt = (GLenum)cf;
        }
        if (depthFmt == 0) {
            info->state = CVF_DEPTH_BLIT_FAIL;
            return NO;
        }
        BOOL hasColor = (colorType == GL_RENDERBUFFER && colorName > 0);
        if (samples > 0 && !hasColor) {
            // MSAA 但颜色不是 renderbuffer（例如纹理）：这种组合无法做同名解算 → 仅设计回退（不猜）
            info->state = CVF_DEPTH_BLIT_FAIL;
            return NO;
        }
        if (!CVFResolveRenderbufferAttachments(entryFBO, vx, vy, w, h, (int)samples, depthFmt,
                                               colorFmt ? colorFmt : GL_RGBA8, hasColor)) {
            info->glErr = (int)glGetError();
            info->state = CVF_DEPTH_BLIT_FAIL;
            return NO;
        }
        info->tex = gDepthTex;
        info->uvOffset[0] = 0.0f; info->uvOffset[1] = 0.0f;
        info->uvScale[0] = 1.0f; info->uvScale[1] = 1.0f;
        info->lod = 0.0f;
        info->state = CVF_DEPTH_BLIT;
        return YES;
    }
    info->state = (attachType == GL_NONE) ? CVF_DEPTH_NO_ATTACH : CVF_DEPTH_TEX_INVALID;
    return NO;
}

#pragma mark - 渲染帧

static void CVFNoteRenderFailure(int code) {
    atomic_store_explicit(&gLastFailCode, code, memory_order_relaxed);
    int n = (int)atomic_load_explicit(&gFailures, memory_order_relaxed) + 1;
    atomic_store_explicit(&gFailures, n, memory_order_relaxed);
    if (n >= 3) atomic_store_explicit(&gBypassed, 1, memory_order_release);
}

static void CVFRenderFrame(const CVFSnapshot *s, int entryFBO, int vx, int vy, int w, int h, CFAbsoluteTime t0) {
    CVFGLState old;
    CVFSaveState(&old);

    BOOL ok = YES;
    int failCode = CVF_FAIL_NONE;
    if (!CVFEnsureGL()) { ok = NO; failCode = CVF_FAIL_SHADER; }
    if (ok) CVFDrainErrors();

    CVFDepthInfo di;
    memset(&di, 0, sizeof(di));
    if (ok) {
        BOOL reversed = (old.depthFunc == GL_GREATER || old.depthFunc == GL_GEQUAL);
        if (!CVFResolveDepth(entryFBO, vx, vy, w, h, reversed, &di)) ok = NO;
    }

    // 深度不可用 → 仅设计回退：记录状态并停止后续帧的 GL 工作，2 秒后由主线程再放行一次重探
    if (!ok && di.state >= CVF_DEPTH_NO_ATTACH) {
        atomic_store_explicit(&gDepthState, di.state, memory_order_relaxed);
        atomic_store_explicit(&gDepthAttach, di.attachType, memory_order_relaxed);
        atomic_store_explicit(&gDepthBits, di.depthBits, memory_order_relaxed);
        atomic_store_explicit(&gDepthSamples, di.samples, memory_order_relaxed);
        atomic_store_explicit(&gDepthErr, di.glErr, memory_order_relaxed);
        atomic_store_explicit(&gDepthReversed, di.reversed, memory_order_relaxed);
        atomic_store_explicit(&gLastEntryFBO, entryFBO, memory_order_relaxed);
        (void)atomic_fetch_add_explicit(&gProbeAttempts, 1, memory_order_relaxed);
        atomic_store_explicit(&gDesignOnly, 1, memory_order_release);
        CVFDrainErrors();
        CVFRestoreState(&old);
        return;
    }
    if (!ok) {
        CVFNoteRenderFailure(failCode != CVF_FAIL_NONE ? failCode : CVF_FAIL_SHADER);
        CVFDrainErrors();
        CVFRestoreState(&old);
        return;
    }

    // 深度可用：记录探测结果
    atomic_store_explicit(&gDepthState, di.state, memory_order_relaxed);
    atomic_store_explicit(&gDepthAttach, di.attachType, memory_order_relaxed);
    atomic_store_explicit(&gDepthBits, di.depthBits, memory_order_relaxed);
    atomic_store_explicit(&gDepthSamples, di.samples, memory_order_relaxed);
    atomic_store_explicit(&gDepthErr, di.glErr, memory_order_relaxed);
    atomic_store_explicit(&gDepthReversed, di.reversed, memory_order_relaxed);
    atomic_store_explicit(&gLastEntryFBO, entryFBO, memory_order_relaxed);
    (void)atomic_fetch_add_explicit(&gProbeAttempts, 1, memory_order_relaxed);

    int div = (s->resDiv == 4) ? 4 : 2;
    int fw = (w + div - 1) / div;
    int fh = (h + div - 1) / div;
    if (fw < 1) fw = 1;
    if (fh < 1) fh = 1;
    if (!CVFEnsureFogTarget(fw, fh)) {
        CVFNoteRenderFailure(CVF_FAIL_TARGET);
        CVFDrainErrors();
        CVFRestoreState(&old);
        return;
    }
    CVFDrainErrors();

    // ---- 1) 离屏 raymarch（半分辨率 / 低档 1/4 分辨率）----
    glDisable(GL_BLEND);
    glDisable(GL_DEPTH_TEST);
    glDisable(GL_CULL_FACE);
    glDisable(GL_SCISSOR_TEST);
    glDisable(GL_STENCIL_TEST);
    glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE);
    glDepthMask(GL_FALSE);

    glBindFramebuffer(GL_FRAMEBUFFER, gFogFBO);
    glViewport(0, 0, fw, fh);
    glUseProgram(gProgRay);

    glActiveTexture(GL_TEXTURE1);
    glBindTexture(GL_TEXTURE_2D, gCellTex);
    glBindSampler(1, gSamplerLinear);
    glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, CVF_GRID_TEX, CVF_GRID_TEX, GL_RGBA, GL_FLOAT, s->grid);

    glActiveTexture(GL_TEXTURE0);
    glBindTexture(GL_TEXTURE_2D, di.tex);
    glBindSampler(0, gSamplerNearest);
    glActiveTexture(GL_TEXTURE2);
    glBindTexture(GL_TEXTURE_3D, gNoiseTex3D);
    glBindSampler(2, gSamplerRepeat);

    glUniform1i(gU_DepthTex, 0);
    glUniform1i(gU_CellTex, 1);
    glUniform1i(gU_NoiseTex, 2);
    glUniform2f(gU_DepthUVOffset, di.uvOffset[0], di.uvOffset[1]);
    glUniform2f(gU_DepthUVScale, di.uvScale[0], di.uvScale[1]);
    glUniform1f(gU_DepthLod, di.lod);
    glUniform1f(gU_ReversedZ, di.reversed ? 1.0f : 0.0f);
    glUniform2f(gU_ProjXY, s->projX, s->projY);
    glUniform2f(gU_ProjZ, s->projZ22, s->projZ32);
    float basis[9] = {
        s->right[0], s->right[1], s->right[2],
        s->up[0], s->up[1], s->up[2],
        s->back[0], s->back[1], s->back[2]
    };
    glUniformMatrix3fv(gU_CamBasis, 1, GL_FALSE, basis);
    glUniform3f(gU_Eye, s->eye[0], s->eye[1], s->eye[2]);
    glUniform2f(gU_GridOrigin, s->gridOrigin[0], s->gridOrigin[1]);
    glUniform1f(gU_GridInv, s->gridInv);
    glUniform1f(gU_MaxDist, s->maxDist);
    glUniform1i(gU_Steps, s->steps);
    glUniform1f(gU_Density, s->density);
    glUniform3f(gU_FogLight, s->light[0], s->light[1], s->light[2]);
    glUniform3f(gU_FogShade, s->shade[0], s->shade[1], s->shade[2]);
    glUniform1f(gU_NoiseScale, s->noiseScale);
    glUniform3f(gU_NoiseOffset, s->time * 0.011f, s->time * 0.004f, s->time * 0.007f);

    glBindVertexArray(gVAO);
    glDrawArrays(GL_TRIANGLES, 0, 3);
    if (glGetError() != GL_NO_ERROR) {
        CVFDrainErrors();
        CVFNoteRenderFailure(CVF_FAIL_DRAW);
        CVFRestoreState(&old);
        return;
    }

    // ---- 1.5) R175：Myopia 风格 5-tap 高斯模糊（中/高档）：gFogTex → gBlurTex（水平）→ gFogTex（垂直） ----
    if (s->resDiv == 2 && CVFEnsureBlurTarget(fw, fh)) {
        BOOL blurOK = YES;
        glBindFramebuffer(GL_FRAMEBUFFER, gBlurFBO);
        glViewport(0, 0, fw, fh);
        glUseProgram(gProgBlur);
        glActiveTexture(GL_TEXTURE0);
        glBindTexture(GL_TEXTURE_2D, gFogTex);
        glBindSampler(0, gSamplerLinear);
        glUniform1i(gU_BlurSrc, 0);
        glUniform2f(gU_BlurStep, 1.0f / (float)fw, 0.0f);
        glBindVertexArray(gVAO);
        glDrawArrays(GL_TRIANGLES, 0, 3);
        if (glGetError() != GL_NO_ERROR) { CVFDrainErrors(); blurOK = NO; }
        if (blurOK) {
            glBindFramebuffer(GL_FRAMEBUFFER, gFogFBO);
            glViewport(0, 0, fw, fh);
            glActiveTexture(GL_TEXTURE0);
            glBindTexture(GL_TEXTURE_2D, gBlurTex);
            glBindSampler(0, gSamplerLinear);
            glUniform1i(gU_BlurSrc, 0);
            glUniform2f(gU_BlurStep, 0.0f, 1.0f / (float)fh);
            glDrawArrays(GL_TRIANGLES, 0, 3);
            if (glGetError() != GL_NO_ERROR) { CVFDrainErrors(); }
        }
        glBindTexture(GL_TEXTURE_2D, gFogTex);
    }

    // ---- 2) 全屏合成写回入口 FBO 视口 ----
    // R174：入口颜色附件是 renderbuffer 时（iOS 的常见形态）颜色本身不能被采样，直接用预乘混合
    // 只能把雾"叠"在入口已有内容上，但入口里还是场景颜色（同样的值）会被再叠一次变成双倍亮。
    // 因此 renderbuffer 颜色走"先解算到 gColorResolveTex，再在合成 shader 里 scene*(1-a)+fog"的读-混-写；
    // 纹理颜色才用原来的硬件混合（ONE / 1-SRC_ALPHA）。对 gFogFBO 的 alpha 也不污染入口 alpha。
    BOOL useSceneResolve = (di.colorType == GL_RENDERBUFFER && di.entryColorRB != 0 && gColorResolveFBO != 0);
    glBindFramebuffer(GL_FRAMEBUFFER, (GLuint)entryFBO);
    glViewport(vx, vy, w, h);
    glUseProgram(gProgComp);
    glActiveTexture(GL_TEXTURE0);
    glBindTexture(GL_TEXTURE_2D, gFogTex);
    glBindSampler(0, gSamplerLinear);
    glUniform1i(gU_FogTex, 0);
    if (useSceneResolve) {
        glActiveTexture(GL_TEXTURE1);
        glBindTexture(GL_TEXTURE_2D, gColorResolveTex);
        glBindSampler(1, gSamplerLinear);
        glUniform1i(gU_SceneTex, 1);
        glUniform1f(gU_UseScene, 1.0f);
        glDisable(GL_BLEND);
    } else {
        glUniform1f(gU_UseScene, 0.0f);
        glEnable(GL_BLEND);
        glBlendEquationSeparate(GL_FUNC_ADD, GL_FUNC_ADD);
        glBlendFuncSeparate(GL_ONE, GL_ONE_MINUS_SRC_ALPHA, GL_ZERO, GL_ONE);
    }
    glBindVertexArray(gVAO);
    glDrawArrays(GL_TRIANGLES, 0, 3);
    if (glGetError() != GL_NO_ERROR) {
        CVFDrainErrors();
        CVFNoteRenderFailure(CVF_FAIL_DRAW);
        CVFRestoreState(&old);
        return;
    }
    CVFRestoreState(&old);

    uint32_t us = (uint32_t)llround((CACurrentMediaTime() - t0) * 1000000.0);
    atomic_store_explicit(&gLastRenderUs, us, memory_order_relaxed);
    uint32_t prevMax = atomic_load_explicit(&gMaxRenderUs, memory_order_relaxed);
    if (us > prevMax) atomic_store_explicit(&gMaxRenderUs, us, memory_order_relaxed);
    atomic_store_explicit(&gFailures, 0, memory_order_relaxed);
    uint32_t rf = (uint32_t)atomic_fetch_add_explicit(&gRenderFrames, 1, memory_order_relaxed) + 1;
    if (rf == 1 || (rf % 120u) == 0u) {
        NSLog(@"[CalenorVolumeFog] render frame=%u entry=%d %dx%d depthState=%d cells=%u", rf, entryFBO, w, h,
              (int)atomic_load_explicit(&gDepthState, memory_order_relaxed), (unsigned)atomic_load_explicit(&gActiveCells, memory_order_relaxed));
    }
}

#pragma mark - 渲染线程对外接口

BOOL CalenorVolumeFogShouldRender(void) {
    return atomic_load_explicit(&gEnabled, memory_order_acquire) != 0 &&
           atomic_load_explicit(&gPaused, memory_order_acquire) == 0 &&
           atomic_load_explicit(&gBypassed, memory_order_acquire) == 0 &&
           atomic_load_explicit(&gDesignOnly, memory_order_acquire) == 0;
}

void CalenorVolumeFogNoteValidPath(void) {
    if (atomic_load_explicit(&gEnabled, memory_order_acquire) != 0 &&
        atomic_load_explicit(&gPaused, memory_order_acquire) == 0) {
        (void)atomic_fetch_add_explicit(&gHookTicks, 1, memory_order_relaxed);
    }
}

void CalenorVolumeFogRender(int entryFBO, int vx, int vy, int w, int h) {
    if (!CalenorVolumeFogShouldRender()) return;
    if (entryFBO < 0 || vx < 0 || vy < 0 || w < 4 || h < 4 ||
        w > CVF_MAX_VIEWPORT || h > CVF_MAX_VIEWPORT) return;
    CVFSnapshot s;
    if (!CVFReadSnapshot(&s) || !s.valid) return;
    CFAbsoluteTime t0 = CACurrentMediaTime();
    CVFRenderFrame(&s, entryFBO, vx, vy, w, h, t0);
}

void CalenorVolumeFogHousekeep(void) {
    if (atomic_exchange_explicit(&gReleasePending, 0, memory_order_acq_rel) != 0) {
        CVFDestroyGL();
    }
}

void CalenorVolumeFogReleaseGL(void) {
    CVFDestroyGL();
}

#pragma mark - 快照发布（主线程写 / 渲染线程读）

static void CVFPublish(const CVFSnapshot *s) {
    uint32_t q = atomic_load_explicit(&gSeq, memory_order_relaxed);
    atomic_store_explicit(&gSeq, q | 1u, memory_order_release);
    if (s) gSharedSnapshot = *s;
    else memset(&gSharedSnapshot, 0, sizeof(gSharedSnapshot));
    atomic_store_explicit(&gSeq, (q | 1u) + 1u, memory_order_release);
    atomic_store_explicit(&gHasFog, (s && s->valid) ? 1 : 0, memory_order_release);
}

static void CVFPublishEmpty(void) {
    CVFSnapshot z;
    memset(&z, 0, sizeof(z));
    atomic_store_explicit(&gActiveCells, 0, memory_order_relaxed);
    CVFPublish(&z);
}

static BOOL CVFReadSnapshot(CVFSnapshot *out) {
    if (!out) return NO;
    for (int attempt = 0; attempt < 4; attempt++) {
        uint32_t q1 = atomic_load_explicit(&gSeq, memory_order_acquire);
        if (q1 & 1u) continue;
        *out = gSharedSnapshot;
        atomic_thread_fence(memory_order_acquire);
        uint32_t q2 = atomic_load_explicit(&gSeq, memory_order_acquire);
        if (q1 == q2) return YES;
    }
    return NO;
}

#pragma mark - 主线程：世界格模拟与快照

// 世界格按格坐标哈希初始化：密度、雾团/雾带（中心高度、厚度）固定；中心高度以首次生成时的
// 玩家脚底高度 footY 为地面参考（不读取地形/实体），之后随格子固定在世界上，不随镜头移动。
static void CVFSeedCell(CVFCell *c, int ix, int iz, float footY) {
    memset(c, 0, sizeof(*c));
    c->ix = ix;
    c->iz = iz;
    float r0 = CVFHash01(ix, iz, 137u);
    float cluster = CVFHash01(CVFFloorDiv(ix, 2), CVFFloorDiv(iz, 2), 307u);
    float score = 0.55f * r0 + 0.45f * cluster;
    float r1 = CVFHash01(ix, iz, 211u);
    if (score < 0.34f) {
        c->density = 0.0f;                  // 空档格：留出雾之间的空隙
        c->centerY = footY + 2.0f;
        c->halfThick = 2.0f;
    } else {
        float strength = CVFClamp((score - 0.34f) / 0.66f, 0.0f, 1.0f);
        c->density = 0.35f + 0.65f * strength;
        if (r1 < 0.24f) {
            // 雾带：位置偏高、更薄，靠世界 3D 噪声拉出长条
            c->centerY = footY + 4.5f + CVFHash01(ix, iz, 401u) * 6.5f;
            c->halfThick = 1.3f + CVFHash01(ix, iz, 409u) * 1.2f;
        } else {
            // 雾团：贴地、较厚
            c->centerY = footY + 1.1f + CVFHash01(ix, iz, 419u) * 2.6f;
            c->halfThick = 2.2f + CVFHash01(ix, iz, 421u) * 2.0f;
        }
    }
    c->delay = 0.15f + CVFHash01(ix, iz, 431u) * 0.85f;
    c->fade = 0.0f;
    c->target = 0.0f;
    c->age = 0.0f;
}

// 返回活跃格数（density>0 且 fade>0.01）
static int CVFGridUpdate(float eyeX, float eyeZ, float footY, float dt) {
    int cix = (int)floorf(eyeX / CVF_CELL_SIZE);
    int ciz = (int)floorf(eyeZ / CVF_CELL_SIZE);
    if (!gGridReady || cix != gCenterIx || ciz != gCenterIz) {
        static CVFCell oldCells[CVF_GRID_N * CVF_GRID_N];
        int oldCix = gCenterIx, oldCiz = gCenterIz;
        BOOL hadGrid = gGridReady;
        if (hadGrid) memcpy(oldCells, gCells, sizeof(gCells));
        for (int gz = 0; gz < CVF_GRID_N; gz++) {
            for (int gx = 0; gx < CVF_GRID_N; gx++) {
                int ix = cix - CVF_GRID_RADIUS + gx;
                int iz = ciz - CVF_GRID_RADIUS + gz;
                CVFCell *dst = &gCells[gz * CVF_GRID_N + gx];
                BOOL carried = NO;
                if (hadGrid) {
                    int ogx = ix - (oldCix - CVF_GRID_RADIUS);
                    int ogz = iz - (oldCiz - CVF_GRID_RADIUS);
                    if (ogx >= 0 && ogx < CVF_GRID_N && ogz >= 0 && ogz < CVF_GRID_N) {
                        *dst = oldCells[ogz * CVF_GRID_N + ogx]; // 重叠格原样保留：世界坐标固定
                        carried = YES;
                    }
                }
                if (!carried) CVFSeedCell(dst, ix, iz, footY);   // 新格：世界哈希 + 延迟淡入
            }
        }
        gCenterIx = cix;
        gCenterIz = ciz;
        gGridReady = YES;
    }
    float originX = (float)(gCenterIx - CVF_GRID_RADIUS) * CVF_CELL_SIZE;
    float originZ = (float)(gCenterIz - CVF_GRID_RADIUS) * CVF_CELL_SIZE;
    float fadeInStep = dt / CVF_CELL_IN_SEC;
    float fadeOutStep = dt / CVF_CELL_OUT_SEC;
    int activeCount = 0;
    for (int gz = 0; gz < CVF_GRID_N; gz++) {
        for (int gx = 0; gx < CVF_GRID_N; gx++) {
            CVFCell *c = &gCells[gz * CVF_GRID_N + gx];
            c->age += dt;
            float cx = originX + ((float)gx + 0.5f) * CVF_CELL_SIZE;
            float cz = originZ + ((float)gz + 0.5f) * CVF_CELL_SIZE;
            float dx = cx - eyeX, dz = cz - eyeZ;
            float dist = sqrtf(dx * dx + dz * dz);
            float target = (CVF_OUTER_RADIUS - dist) / (CVF_OUTER_RADIUS - CVF_ACTIVE_RADIUS);
            target = CVFClamp(target, 0.0f, 1.0f);
            target = target * target * (3.0f - 2.0f * target);
            if (c->density <= 0.0f) target = 0.0f;
            c->target = target;
            if (target > c->fade) {
                if (c->age >= c->delay) c->fade = fminf(target, c->fade + fadeInStep);
            } else if (target < c->fade) {
                c->fade = fmaxf(target, c->fade - fadeOutStep);
            }
            if (c->density > 0.0f && c->fade > 0.01f) activeCount++;
        }
    }
    return activeCount;
}

static void CVFDriverTick(void) {
    if (!atomic_load_explicit(&gEnabled, memory_order_acquire)) return;
    if (atomic_load_explicit(&gPaused, memory_order_acquire)) { CVFPublishEmpty(); return; }
    if (atomic_load_explicit(&gBypassed, memory_order_acquire)) { CVFPublishEmpty(); return; }

    // 性能模式：每 0.5 秒查一次，开启期间不更新、不出版本（零渲染），关闭后自动恢复
    gPerfPollTicks++;
    if (gPerfPollTicks >= CVF_PERF_POLL_TICKS) {
        gPerfPollTicks = 0;
        gPerfHold = [[CalenorConfig shared] perfMode] ? YES : NO;
    }
    if (gPerfHold) { CVFPublishEmpty(); return; }

    // 深度仅设计回退：约每 2 秒放行一次重新探测（只探测一次，失败立刻再回退）
    gRetryTicks++;
    if (gRetryTicks >= CVF_REPROBE_TICKS) {
        gRetryTicks = 0;
        if (atomic_load_explicit(&gDesignOnly, memory_order_acquire) &&
            !atomic_load_explicit(&gBypassed, memory_order_acquire)) {
            atomic_store_explicit(&gDesignOnly, 0, memory_order_release);
        }
    }

    CFTimeInterval now = CACurrentMediaTime();
    float dt = (float)(now - gLastTick);
    gLastTick = now;
    if (!(dt >= 0.0f)) dt = 0.0f;
    if (dt > 0.20f) dt = 0.20f;

    CalenorWLCamera cam;
    CalenorGameCameraFrame fr;
    memset(&cam, 0, sizeof(cam));
    memset(&fr, 0, sizeof(fr));
    // 只用原始（未平滑）相机；防撕裂与链校验由现有 CalenorGameCameraCopyRawFrame 负责
    CalenorGameCameraStatus st = CalenorGameCameraCopyRawFrame(&cam, &fr);
    if (st != CalenorGameCameraReady || fr.world == 0) {
        gCamReady = NO;
        CVFPublishEmpty();
        return;
    }
    simd_float4x4 pose = cam.cameraToWorld;
    simd_float3 eye = pose.columns[3].xyz;
    if (!isfinite(eye.x) || !isfinite(eye.y) || !isfinite(eye.z) || !CalenorWLIsValidCamera(cam)) {
        gCamReady = NO;
        CVFPublishEmpty();
        return;
    }
    // 现有投影约定（CalenorWLMakeCameraFromGameFrame）：m22≈-far/(far-near)、m32≈near*m22<0
    if (!(cam.projection.columns[2].z < -0.25f) || !(cam.projection.columns[3].z < -1e-5f)) {
        gCamReady = NO;
        CVFPublishEmpty();
        return;
    }
    gCamReady = YES;

    // 脚底参考高度（与 R160 雾片一致），只在格子首次生成时用于锚定高度
    float footY = eye.y - 1.62f;
    int activeCount = CVFGridUpdate(eye.x, eye.z, footY, dt);
    atomic_store_explicit(&gActiveCells, (uint32_t)activeCount, memory_order_relaxed);
    if (activeCount <= 0) { CVFPublishEmpty(); return; }

    CVFSnapshot s;
    memset(&s, 0, sizeof(s));
    s.valid = 1;
    s.time = fmodf((float)now, 3600.0f);
    s.eye[0] = eye.x; s.eye[1] = eye.y; s.eye[2] = eye.z;
    simd_float3 cr = pose.columns[0].xyz;
    simd_float3 cu = pose.columns[1].xyz;
    simd_float3 cb = pose.columns[2].xyz;
    s.right[0] = cr.x; s.right[1] = cr.y; s.right[2] = cr.z;
    s.up[0] = cu.x; s.up[1] = cu.y; s.up[2] = cu.z;
    s.back[0] = cb.x; s.back[1] = cb.y; s.back[2] = cb.z;
    s.projX = cam.projection.columns[0].x;
    s.projY = cam.projection.columns[1].y;
    s.projZ22 = cam.projection.columns[2].z;
    s.projZ32 = cam.projection.columns[3].z;
    s.gridOrigin[0] = (float)(gCenterIx - CVF_GRID_RADIUS) * CVF_CELL_SIZE;
    s.gridOrigin[1] = (float)(gCenterIz - CVF_GRID_RADIUS) * CVF_CELL_SIZE;
    s.gridInv = 1.0f / (CVF_CELL_SIZE * (float)CVF_GRID_TEX);
    s.maxDist = CVF_FOG_RANGE;
    s.noiseScale = 1.0f / CVF_NOISE_BLOCKS;
    s.density = gDensity;
    for (int i = 0; i < 3; i++) {
        s.light[i] = gFogLight[i];
        s.shade[i] = gFogShade[i];
    }
    s.steps = gSteps;
    s.resDiv = gResDiv;
    float *dst = s.grid;
    for (int tz = 0; tz < CVF_GRID_TEX; tz++) {
        int gz = tz < CVF_GRID_N ? tz : CVF_GRID_N - 1;
        for (int tx = 0; tx < CVF_GRID_TEX; tx++) {
            int gx = tx < CVF_GRID_N ? tx : CVF_GRID_N - 1;
            const CVFCell *c = &gCells[gz * CVF_GRID_N + gx];
            float *o = dst + (tz * CVF_GRID_TEX + tx) * 4;
            o[0] = c->density;
            o[1] = (c->density > 0.0f) ? c->fade : 0.0f;
            o[2] = c->centerY;
            o[3] = c->halfThick;
        }
    }
    CVFPublish(&s);
}

#pragma mark - 配置

static void CVFLoadConfig(void) {
    CalenorConfig *cfg = [CalenorConfig shared];
    gCfgOn = [cfg boolForKey:kCVFKeyOn default:NO] ? YES : NO;
    NSInteger q = [cfg integerForKey:kCVFKeyQuality default:1];
    if (q < 0) q = 0;
    if (q > 2) q = 2;
    gQuality = (int)q;
    gSteps = (gQuality == 0) ? 8 : (gQuality == 1 ? 12 : 16);
    gResDiv = (gQuality == 0) ? 4 : 2;
    float dens = (float)[cfg floatForKey:kCVFKeyDensity default:0.38f];
    if (!isfinite(dens)) dens = 0.38f;
    gDensity = CVFClamp(dens, 0.05f, 1.20f);
    id hexObj = [cfg objectForKey:kCVFKeyColor default:kCVFDefaultColor];
    NSString *hex = [hexObj isKindOfClass:[NSString class]] ? (NSString *)hexObj : kCVFDefaultColor;
    if (hex.length != 6) hex = kCVFDefaultColor;
    unsigned int v = 0xD8E4F0u;
    NSScanner *sc = [NSScanner scannerWithString:hex];
    if (![sc scanHexInt:&v]) v = 0xD8E4F0u;
    gBaseColor[0] = (float)((v >> 16) & 0xFFu) / 255.0f;
    gBaseColor[1] = (float)((v >> 8) & 0xFFu) / 255.0f;
    gBaseColor[2] = (float)(v & 0xFFu) / 255.0f;
    CVFComputeColors(gBaseColor, gFogLight, gFogShade);
}

#pragma mark - 主线程：生命周期与对外接口

static void CVFInstallLifecycleObservers(void) {
    if (gLifecycleObserved) return;
    gLifecycleObserved = YES;
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    // 前后台自动暂停/恢复（模块自包含，不依赖调用方接线）
    [nc addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:[NSOperationQueue mainQueue]
                usingBlock:^(__unused NSNotification *note) { CalenorVolumeFogSetPaused(YES); }];
    [nc addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:[NSOperationQueue mainQueue]
                usingBlock:^(__unused NSNotification *note) { CalenorVolumeFogSetPaused(NO); }];
    // 内存告警：下一次渲染线程进入时释放 GL 资源（之后按需重建）
    [nc addObserverForName:UIApplicationDidReceiveMemoryWarningNotification object:nil queue:[NSOperationQueue mainQueue]
                usingBlock:^(__unused NSNotification *note) {
                    if (atomic_load_explicit(&gEnabled, memory_order_acquire)) {
                        atomic_store_explicit(&gReleasePending, 1, memory_order_release);
                    }
                }];
}

static int gCVFHookRetry = 0;
static BOOL CVFStartInternal(void) {
    if (!MGGLESBlurInstall()) {
        // R167：启动早期 EAGLView 尚未就绪时，按 1s 间隔重试最多 3 次
        if (gCVFHookRetry < 3) {
            gCVFHookRetry++;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if ([[CalenorConfig shared] boolForKey:kCVFKeyOn default:NO]) (void)CalenorVolumeFogStart();
            });
        }
        return NO;
    }
    gCVFHookRetry = 0;
    if (!gDriver) gDriver = [CalenorVolumeFogDriver new];
    if (!gLink) {
        gLink = [CADisplayLink displayLinkWithTarget:gDriver selector:@selector(tick:)];
        if (gLink) {
            if (@available(iOS 15.0, *)) {
                gLink.preferredFrameRateRange = CAFrameRateRangeMake(30.0, 60.0, 60.0);
            } else {
                gLink.preferredFramesPerSecond = 60;
            }
            [gLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
        }
    }
    if (!gLink) {
        MGGLESBlurReleaseHookIfIdle();
        return NO;
    }
    CVFInstallLifecycleObservers();

    atomic_store_explicit(&gEnabled, 1, memory_order_release);
    atomic_store_explicit(&gPaused, 0, memory_order_release);
    atomic_store_explicit(&gBypassed, 0, memory_order_release);
    atomic_store_explicit(&gDesignOnly, 0, memory_order_release);
    atomic_store_explicit(&gFailures, 0, memory_order_relaxed);
    atomic_store_explicit(&gLastFailCode, CVF_FAIL_NONE, memory_order_relaxed);
    atomic_store_explicit(&gHookTicks, 0, memory_order_relaxed);
    atomic_store_explicit(&gRenderFrames, 0, memory_order_relaxed);
    atomic_store_explicit(&gLastRenderUs, 0, memory_order_relaxed);
    atomic_store_explicit(&gMaxRenderUs, 0, memory_order_relaxed);
    atomic_store_explicit(&gProbeAttempts, 0, memory_order_relaxed);
    atomic_store_explicit(&gDepthState, CVF_DEPTH_UNPROBED, memory_order_relaxed);
    atomic_store_explicit(&gDepthAttach, 0, memory_order_relaxed);
    atomic_store_explicit(&gDepthBits, 0, memory_order_relaxed);
    atomic_store_explicit(&gDepthSamples, 0, memory_order_relaxed);
    atomic_store_explicit(&gDepthErr, 0, memory_order_relaxed);
    atomic_store_explicit(&gDepthReversed, 0, memory_order_relaxed);
    atomic_store_explicit(&gLastEntryFBO, -1, memory_order_relaxed);
    atomic_store_explicit(&gActiveCells, 0, memory_order_relaxed);
    gGridReady = NO;
    gCenterIx = INT_MAX;
    gCenterIz = INT_MAX;
    gCamReady = NO;
    gPerfHold = NO;
    gRetryTicks = 0;
    gPerfPollTicks = 0;
    gLastTick = CACurrentMediaTime() - 0.10; // 首帧 dt 至少 0.1，保证雾格在第一帧就开始淡入
    CVFDriverTick();
    NSLog(@"[CalenorVolumeFog] start ok=1 quality=%d steps=%d resDiv=%d density=%.2f", gQuality, gSteps, gResDiv, gDensity);
    gLink.paused = NO;
    return YES;
}

BOOL CalenorVolumeFogStart(void) {
    if (![NSThread isMainThread]) return NO;
    CVFLoadConfig();
    if (!gCfgOn) {
        if (atomic_load_explicit(&gEnabled, memory_order_acquire)) CalenorVolumeFogStop();
        return NO;
    }
    if (atomic_load_explicit(&gEnabled, memory_order_acquire)) {
        // 已经在跑：重装钩子（若曾被卸载）并重新放行探测
        (void)MGGLESBlurInstall();
        atomic_store_explicit(&gDesignOnly, 0, memory_order_release);
        atomic_store_explicit(&gBypassed, 0, memory_order_release);
        atomic_store_explicit(&gFailures, 0, memory_order_relaxed);
        return YES;
    }
    return CVFStartInternal();
}

void CalenorVolumeFogStop(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ CalenorVolumeFogStop(); });
        return;
    }
    atomic_store_explicit(&gEnabled, 0, memory_order_release);
    atomic_store_explicit(&gPaused, 1, memory_order_release);
    gCamReady = NO;
    if (gLink) { [gLink invalidate]; gLink = nil; }
    CVFPublishEmpty();
    atomic_store_explicit(&gReleasePending, 1, memory_order_release);
    MGGLESBlurReleaseHookIfIdle();
}

void CalenorVolumeFogReload(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ CalenorVolumeFogReload(); });
        return;
    }
    CVFLoadConfig();
    if (gCfgOn) {
        if (!atomic_load_explicit(&gEnabled, memory_order_acquire)) {
            (void)CVFStartInternal();
        } else {
            (void)MGGLESBlurInstall();
            atomic_store_explicit(&gDesignOnly, 0, memory_order_release);
            atomic_store_explicit(&gBypassed, 0, memory_order_release);
            atomic_store_explicit(&gFailures, 0, memory_order_relaxed);
            atomic_store_explicit(&gLastFailCode, CVF_FAIL_NONE, memory_order_relaxed);
            gRetryTicks = 0;
        }
    } else if (atomic_load_explicit(&gEnabled, memory_order_acquire)) {
        CalenorVolumeFogStop();
    }
}

void CalenorVolumeFogSetPaused(BOOL paused) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ CalenorVolumeFogSetPaused(paused); });
        return;
    }
    if (!atomic_load_explicit(&gEnabled, memory_order_acquire)) return;
    if (paused) {
        atomic_store_explicit(&gPaused, 1, memory_order_release);
        if (gLink) gLink.paused = YES;
        CVFPublishEmpty();
    } else {
        gLastTick = CACurrentMediaTime();
        atomic_store_explicit(&gPaused, 0, memory_order_release);
        if (gLink) gLink.paused = NO;
    }
}

BOOL CalenorVolumeFogIsEnabled(void) { return atomic_load_explicit(&gEnabled, memory_order_acquire) != 0; }
BOOL CalenorVolumeFogIsPaused(void) { return atomic_load_explicit(&gPaused, memory_order_acquire) != 0; }
BOOL CalenorVolumeFogIsBypassed(void) { return atomic_load_explicit(&gBypassed, memory_order_acquire) != 0; }
BOOL CalenorVolumeFogIsActive(void) {
    return atomic_load_explicit(&gEnabled, memory_order_acquire) != 0 &&
           atomic_load_explicit(&gPaused, memory_order_acquire) == 0 &&
           atomic_load_explicit(&gBypassed, memory_order_acquire) == 0 &&
           atomic_load_explicit(&gDesignOnly, memory_order_acquire) == 0;
}
NSUInteger CalenorVolumeFogHookTickCount(void) {
    return (NSUInteger)atomic_load_explicit(&gHookTicks, memory_order_relaxed);
}
NSUInteger CalenorVolumeFogRenderFrameCount(void) {
    return (NSUInteger)atomic_load_explicit(&gRenderFrames, memory_order_relaxed);
}

NSString *CalenorVolumeFogStatusReport(void) {
    int enabled = atomic_load_explicit(&gEnabled, memory_order_acquire) ? 1 : 0;
    int paused = atomic_load_explicit(&gPaused, memory_order_acquire) ? 1 : 0;
    int bypassed = atomic_load_explicit(&gBypassed, memory_order_acquire) ? 1 : 0;
    int designOnly = atomic_load_explicit(&gDesignOnly, memory_order_acquire) ? 1 : 0;
    int depthState = (int)atomic_load_explicit(&gDepthState, memory_order_relaxed);
    int depthOK = (depthState == CVF_DEPTH_TEXTURE || depthState == CVF_DEPTH_BLIT) ? 1 : 0;
    const char *depthText = CVFDepthStateText(depthState);
    int attach = (int)atomic_load_explicit(&gDepthAttach, memory_order_relaxed);
    int bits = (int)atomic_load_explicit(&gDepthBits, memory_order_relaxed);
    int samples = (int)atomic_load_explicit(&gDepthSamples, memory_order_relaxed);
    int derr = (int)atomic_load_explicit(&gDepthErr, memory_order_relaxed);
    int rev = (int)atomic_load_explicit(&gDepthReversed, memory_order_relaxed);
    unsigned hooks = (unsigned)atomic_load_explicit(&gHookTicks, memory_order_relaxed);
    unsigned frames = (unsigned)atomic_load_explicit(&gRenderFrames, memory_order_relaxed);
    int probes = (int)atomic_load_explicit(&gProbeAttempts, memory_order_relaxed);
    int fails = (int)atomic_load_explicit(&gFailures, memory_order_relaxed);
    int failCode = (int)atomic_load_explicit(&gLastFailCode, memory_order_relaxed);
    unsigned lastUs = (unsigned)atomic_load_explicit(&gLastRenderUs, memory_order_relaxed);
    unsigned maxUs = (unsigned)atomic_load_explicit(&gMaxRenderUs, memory_order_relaxed);
    unsigned cells = (unsigned)atomic_load_explicit(&gActiveCells, memory_order_relaxed);
    int entryFBO = (int)atomic_load_explicit(&gLastEntryFBO, memory_order_relaxed);
    int glReady = atomic_load_explicit(&gGLReady, memory_order_acquire) ? 1 : 0;
    int perfHold = gPerfHold ? 1 : 0; // 性能模式开启期间：不更新、不渲染
    const char *qname = (gQuality == 0) ? "低" : (gQuality == 1 ? "中" : "高");
    char hex[8];
    snprintf(hex, sizeof(hex), "%02X%02X%02X",
             (int)lroundf(CVFClamp(gBaseColor[0], 0.0f, 1.0f) * 255.0f),
             (int)lroundf(CVFClamp(gBaseColor[1], 0.0f, 1.0f) * 255.0f),
             (int)lroundf(CVFClamp(gBaseColor[2], 0.0f, 1.0f) * 255.0f));
    NSString *depthStr = [NSString stringWithUTF8String:CVFDepthStateText(depthState)];
    NSString *qStr = [NSString stringWithUTF8String:qname];
    NSString *hexStr = [NSString stringWithUTF8String:hex];
    return [NSString stringWithFormat:
            @"3D体积雾[开启=%d 暂停=%d 绕过=%d 仅设计=%d 性能模式=%d 深度可用=%d(%@) 深度探针=attach=%d bits=%d samples=%d err=%d 反向Z=%d 钩子帧=%u 渲染帧=%u 探测=%d 失败=%d(码=%d) 耗时=%u/%uus(提交) 步数档位=%@(Q=%d 步数=%d 分辨率=1/%d) 世界格数=%u/%d 相机=%@ 入口FBO=%d 资源=%@ MSAA=%d 解算目标=%@ 规格=世界格%.0f 距离=%.0f 颜色=%@ 密度=%.2f]",
            enabled, paused, bypassed, designOnly, perfHold, depthOK, depthStr,
            attach, bits, samples, derr, rev, hooks, frames, probes, fails, failCode,
            lastUs, maxUs, qStr, gQuality, gSteps, gResDiv, cells, CVF_GRID_N * CVF_GRID_N,
            gCamReady ? @"就绪" : @"等待世界", entryFBO, glReady ? @"已建" : @"未建",
            samples, (gColorResolveFBO ? @"有" : @"无"),
            CVF_CELL_SIZE, CVF_FOG_RANGE, hexStr, gDensity];
}

#pragma mark - DisplayLink 驱动

@implementation CalenorVolumeFogDriver
- (void)tick:(CADisplayLink *)link {
    (void)link;
    if (!atomic_load_explicit(&gEnabled, memory_order_acquire)) return;
    CVFDriverTick();
}
@end


void CalenorVolumeFogResetDiagnostics(void) {
    atomic_store_explicit(&gHookTicks, 0, memory_order_relaxed);
    atomic_store_explicit(&gRenderFrames, 0, memory_order_relaxed);
    atomic_store_explicit(&gFailures, 0, memory_order_relaxed);
    atomic_store_explicit(&gLastFailCode, 0, memory_order_relaxed);
    atomic_store_explicit(&gLastRenderUs, 0, memory_order_relaxed);
    atomic_store_explicit(&gMaxRenderUs, 0, memory_order_relaxed);
    atomic_store_explicit(&gProbeAttempts, 0, memory_order_relaxed);
    atomic_store_explicit(&gLastEntryFBO, -1, memory_order_relaxed);
}
