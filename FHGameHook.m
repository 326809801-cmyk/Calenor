// FHGameHook.m —— v6-R47：FishingHook slot91(0x2D8)+slot89(0x2C8)+0x2E0 探针；F0 宽相/窄相垫 + 真实位置速度吸附
//
// 目标：不放大、不还原、不写任何游戏内存；只收集真机 LR / 配对 / 退出路径证据，
//       为下一轮 R2（放大→判定→还原窗口）的 go/no-go 提供数据。
//
// 铁律：任何一步校验不过就跳过该槽。最坏情况 = 不生效，绝不闪退。
// 铁律：绝不调用 vm_region_64（实测在本进程必崩）。
// 铁律：除两个 vtable 槽位外，不写 actor+0x290、不写 *(actor+0x288)+0x18 等共享内存。

#import "FHGameHook.h"
#import "FHCommon.h"
#import "FHLog.h"
#import "CalenorPerfLog.h"

#import <Foundation/Foundation.h>
#import <mach/mach.h>
#import <mach/vm_map.h>
#import <mach-o/dyld.h>
#import <string.h>
#import <stdio.h>
#import <math.h>
#import <pthread.h>

// ─────────────────────────────────────────────────────────────
// 取证常量（全部来自对 minecraftpe 3.10.10 的实测，勿改）
// 依据：verify/PROBE_VERIFY.md §①、§3.2
// ─────────────────────────────────────────────────────────────

// __TEXT：maxprot = R-X (0x5)，不可写
#define FH_TEXT_VMADDR   0x100000000ULL
#define FH_TEXT_VMSIZE   0xEA04000ULL

// __DATA_CONST：maxprot = RW- (0x3)，可写 ← vtable 在这里
#define FH_DCONST_VMADDR 0x10EA04000ULL
#define FH_DCONST_VMSIZE 0x930000ULL

// FishingHook vtable（__DATA_CONST 内，实测类名 11FishingHook）
#define FH_VTABLE_VA     0x10EF0A6E0ULL
// slot 91 偏移
#define FH_SLOT91_OFF    0x2D8ULL
// slot 91 原函数（__TEXT 内，尾调用）
#define FH_SLOT91_ORIG_VA 0x106FB714CULL

// AABB 指针在 actor+0x290（仅保留取证定义；P1 不读不写）
#define FH_BOX_OFF       0x290ULL

// ─────────────────────────────────────────────────────────────
// v5-P1 还原槽常量（静态 VA，运行期地址 = VA + slide）
// 依据：R47 二进制对账（vtable 边界实测）
// ─────────────────────────────────────────────────────────────
// 关键更正：FishingHook vtable 0x10EF0A6E0 在 0x10EF0ABD0 即结束（下一张表是
// GetCollisionShapeActorProxy，长 0x4F0）。0x106CF9434（mov w0,#0; ret）在
// FishingHook 表内位于 +0x2E0；旧常量 0xD60 落在 0x10EF0B440 = LeashKnot 表
// （0x10EF0B160）+0x2E0，属于无关类。judge 0x572C 调用的也是 Level+0xD60
// （0x10742CB90 ldrb [x0+0x500]），从来不是 FishingHook+0xD60。
// 现更正为 +0x2E0，并加 typeinfo 类守卫，绝不再写无关 vtable。
#define FH_RESTORE_SLOT_OFF   0x2E0ULL
#define FH_RESTORE_ORIG_VA    0x106CF9434ULL
// FishingHook RTTI typeinfo 静态 VA（0x10EF0BD10 -> "11FishingHook"）；安装前按此校验类身份。
#define FH_VTABLE_TYPEINFO_VA 0x10EF0BD10ULL
// 参考常量（仅注释 / 日志校验用，不参与任何计算）：
//   判定函数 0x106FB55BC ~ 0x106FB60A0；外层 F 0x106FB64A8 ~ 0x106FB6E1C

// ─────────────────────────────────────────────────────────────
// v5-P3 slot89（vtable+0x2C8）寄存器路线常量（静态 VA，运行期 = VA + slide）
// 依据：verify/PROBE_P3.md 门①/门⑤/门⑥
// ─────────────────────────────────────────────────────────────
#define FH_SLOT89_VA        0x10EF0A9A8ULL  // vtable 0x10EF0A6E0 + 0x2C8
#define FH_SLOT89_ORIG_VA   0x106CF7688ULL  // 打补丁前从槽读出固化，禁止补丁后再读槽
#define FH_FILTER_LR        0x106FB5AC0ULL  // .5ABC blr 返回点（LR 过滤）
// P3.2 取证 LR（静态 VA；归一后与 FHProbeStaticLR 结果比较）。来源：verify/PROBE_P32.md A1/A4/B1
#define FH_JUDGE_LR_STATIC    0x106FB581CULL  // .5818 判定站点：候选列表在 entry_sp+0x18/+0x20
#define FH_SITE5914_LR_STATIC 0x106FB5914ULL // P3.4 口径复核：.5910 blr 调的是槽 0x158（judge_disasm 0x106fb590c 实测），
                                             // 而本插件 hook 的判定槽是 0x2D8 → S91 入口 LR 理论上不可能等于 .5914；
                                             // 该计数保留作"0x2D8 新调用点探测器"，常态=0，非零=出现结构性新调用路径，需立即上报取证

// ─────────────────────────────────────────────────────────────
// 【v5-R0 对照组开关】
//   FH_KILL_AABB = 1 → 完全不碰 AABB；FHBoxEnlarge 及其记录表被 #if 整体剥离
//   FH_KILL_AABB = 0 → 正常放大（v4 行为，P1 不使用）
// ─────────────────────────────────────────────────────────────
#define FH_KILL_AABB     1

// ─────────────────────────────────────────────────────────────
// P3.3 安全读：vm_read_overwrite Mach 只读 syscall。
// 不再安装崩溃信号 handler，不使用长跳转、信号动作或信号注册接口，
// 避免与游戏自身崩溃 handler 对撞；读失败只跳过该候选/字段。
// ─────────────────────────────────────────────────────────────

static kern_return_t FHSafeVmProtect(mach_vm_address_t addr, mach_vm_size_t size,
                                     vm_prot_t prot) {
    return vm_protect(mach_task_self(), (vm_address_t)addr, (vm_size_t)size,
                      FALSE, prot);
}

// 安装期槽位写：槽位地址已通过段归属、版本自检和页保护校验。
static int FHSafeWritePtr(void **slot, void *val) {
    if (!slot) return 0;
    *slot = val;
    return 1;
}

// 8 字节只读；KERN_SUCCESS 且读满 8 字节才算成功。
static int FHSafeReadU64(uint64_t addr, uint64_t *out) {
    if (out) *out = 0;
    if (addr < 0x1000ULL || (addr & 7ULL) != 0) return 0;

    uint64_t buf = 0;
    vm_size_t sz = 0;
    kern_return_t kr = vm_read_overwrite(mach_task_self(),
                                         (vm_address_t)addr,
                                         sizeof(buf),
                                         (vm_address_t)&buf, &sz);
    if (kr != KERN_SUCCESS || sz != sizeof(buf)) return 0;
    if (out) *out = buf;
    return 1;
}

static BOOL FHReadablePointer(uint64_t p) {
    return p >= 0x10000ULL && (p & 7ULL) == 0;
}

// 非对齐安全 8 字节只读：真实位置/速度三元组 P+0..8 / P+0x18..0x20 可能只 4 对齐（页面/堆对象尾部），
// FHSafeReadU64 的 8 对齐守卫会拒读；Mach VM 拷贝本身支持非对齐，故单列本 helper。
static int FHReadUnalignedU64(uint64_t addr, uint64_t *out) {
    if (out) *out = 0;
    if (addr < 0x1000ULL) return 0;
    uint64_t buf = 0;
    vm_size_t sz = 0;
    kern_return_t kr = vm_read_overwrite(mach_task_self(),
                                         (vm_address_t)addr,
                                         sizeof(buf),
                                         (vm_address_t)&buf, &sz);
    if (kr != KERN_SUCCESS || sz != sizeof(buf)) return 0;
    if (out) *out = buf;
    return 1;
}

// ── R47 二进制对账：FishingHook 真实位置/速度字段 ──────────────────────
// 证据（minecraftpe 3.10.10，静态 VA）：
//   0x1069B3A8C = ldr x0,[x0,#0x288]; ret               → 取位置/运动结构指针 P
//   judge 0x106FB566C..0x56A4：A = P+0 (Vec3)；B = A + (P+0x18) (Vec3)，作为钩子扫掠线段
//   0x106FB6268（物理）：读 P，更新 P+0x18 速度向量；0x106CDD388/0x106CDD364 写 P+0 位置
//   0x106FB2FCC 构造：+0x6F4=0.4f、+0x6F8=1.5f、+0x6FC=int 5 —— 是调参/状态字段，不是位置！
// 旧代码把 +0x6F4/+0x6F8/+0x6FC 当位置读/写，是 F-19 失效与写坏钩子形态的根因之一。
#define FH_HOOK_POS_PTR_OFF 0x288ULL
#define FH_HOOK_VEL_OFF     0x18ULL
static int FHReadHookState(uint64_t hook, float pos[3], float vel[3]) {
    if (!FHReadablePointer(hook)) return 0;
    uint64_t p = 0;
    if (!FHSafeReadU64(hook + FH_HOOK_POS_PTR_OFF, &p) || !FHReadablePointer(p)) return 0;
    uint64_t xy = 0, z = 0;
    if (!FHReadUnalignedU64(p, &xy)) return 0;
    if (!FHReadUnalignedU64(p + 8ULL, &z)) return 0;
    memcpy(&pos[0], &xy, 4);
    memcpy(&pos[1], (char *)&xy + 4, 4);
    memcpy(&pos[2], &z, 4);
    if (vel) {
        uint64_t vxy = 0, vz = 0;
        if (!FHReadUnalignedU64(p + FH_HOOK_VEL_OFF, &vxy)) return 0;
        if (!FHReadUnalignedU64(p + FH_HOOK_VEL_OFF + 8ULL, &vz)) return 0;
        memcpy(&vel[0], &vxy, 4);
        memcpy(&vel[1], (char *)&vxy + 4, 4);
        memcpy(&vel[2], &vz, 4);
    }
    return 1;
}
static int FHReadHookPos(uint64_t hook, float out[3]) {
    return FHReadHookState(hook, out, NULL);
}

// ─────────────────────────────────────────────────────────────
// AABB 记录表 + 放大函数：仅在 FH_KILL_AABB = 0（v4 行为）时参与编译。
// P1（FH_KILL_AABB = 1）下本节整体被 #if 剥离，二进制内不保留 AABB 写路径。
// ─────────────────────────────────────────────────────────────
#if !FH_KILL_AABB

#define FH_BOX_SLOTS 24

typedef struct {
    void *owner;     // this 指针
    float half[3];   // 原始半尺寸 (x,y,z)
    int   valid;
} FHBoxRec;

static FHBoxRec gBoxRecs[FH_BOX_SLOTS];
static int      gBoxRecCount = 0;
static int      gBoxLogBudget = 6;   // 只记前几次，避免刷屏

static FHBoxRec *FHBoxFind(void *owner) {
    for (int i = 0; i < FH_BOX_SLOTS; i++) {
        if (gBoxRecs[i].valid && gBoxRecs[i].owner == owner) return &gBoxRecs[i];
    }
    return NULL;
}

static FHBoxRec *FHBoxAdd(void *owner, const float half[3]) {
    int idx = -1;
    for (int i = 0; i < FH_BOX_SLOTS; i++) {
        if (!gBoxRecs[i].valid) { idx = i; break; }
    }
    if (idx < 0) {
        // 表满：整体清空后重来（安全降级，代价只是重新记录一次原始尺寸）
        for (int i = 0; i < FH_BOX_SLOTS; i++) gBoxRecs[i].valid = 0;
        gBoxRecCount = 0;
        idx = 0;
    }
    FHBoxRec *r = &gBoxRecs[idx];
    r->owner = owner;
    r->half[0] = half[0]; r->half[1] = half[1]; r->half[2] = half[2];
    r->valid = 1;
    gBoxRecCount++;
    return r;
}

// 放大 this+0x290 处的 AABB（6 个 float：min.xyz / max.xyz）
static void FHBoxEnlarge(void *this) {
    if (this == NULL) return;
    if (!FHEnabled()) return;

    float R = FHRange();
    if (!(R > 0.0f)) return;

    // 读 AABB 指针
    float *box = NULL;
    memcpy(&box, (char *)this + FH_BOX_OFF, sizeof(box));
    if (box == NULL) return;

    float mn[3], mx[3];
    memcpy(mn, box, sizeof(mn));
    memcpy(mx, box + 3, sizeof(mx));

    // 校验：有限、min<=max、尺寸不离谱
    for (int i = 0; i < 3; i++) {
        if (!isfinite(mn[i]) || !isfinite(mx[i])) return;
        if (mn[i] > mx[i]) return;
        if ((mx[i] - mn[i]) > 32.0f) return;   // 脏数据，放弃
    }

    // 取原始半尺寸
    FHBoxRec *rec = FHBoxFind(this);
    if (rec == NULL) {
        float half[3];
        for (int i = 0; i < 3; i++) {
            half[i] = (mx[i] - mn[i]) * 0.5f;
            if (half[i] < 0.0f) half[i] = 0.0f;
            if (half[i] > 8.0f) half[i] = 8.0f;   // 夹紧，防止异常
        }
        rec = FHBoxAdd(this, half);
        if (rec == NULL) return;
    }

    // 当前中心
    float c[3];
    for (int i = 0; i < 3; i++) c[i] = (mn[i] + mx[i]) * 0.5f;

    // 目标半尺寸 = 原始 + R
    float nh[3];
    for (int i = 0; i < 3; i++) nh[i] = rec->half[i] + R;

    float newMn[3], newMx[3];
    for (int i = 0; i < 3; i++) {
        newMn[i] = c[i] - nh[i];
        newMx[i] = c[i] + nh[i];
    }

    // 写入
    memcpy(box, newMn, sizeof(newMn));
    memcpy(box + 3, newMx, sizeof(newMx));

    // 读回校验
    float rbMn[3], rbMx[3];
    memcpy(rbMn, box, sizeof(rbMn));
    memcpy(rbMx, box + 3, sizeof(rbMx));
    int ok = 1;
    for (int i = 0; i < 3; i++) {
        if (fabsf(rbMn[i] - newMn[i]) > 1e-4f) ok = 0;
        if (fabsf(rbMx[i] - newMx[i]) > 1e-4f) ok = 0;
    }

    if (gBoxLogBudget > 0) {
        gBoxLogBudget--;
        FHLog(@"AABB 改前 min=(%.4f,%.4f,%.4f) max=(%.4f,%.4f,%.4f)",
              mn[0], mn[1], mn[2], mx[0], mx[1], mx[2]);
        FHLog(@"AABB 改后 min=(%.4f,%.4f,%.4f) max=(%.4f,%.4f,%.4f) 读回校验=%@",
              rbMn[0], rbMn[1], rbMn[2], rbMx[0], rbMx[1], rbMx[2],
              ok ? @"通过" : @"失败");
    }

    if (!ok) {
        // 读回不一致：还原，绝不留脏数据
        memcpy(box, mn, sizeof(mn));
        memcpy(box + 3, mx, sizeof(mx));
        FHLog(@"AABB 读回失败，已还原");
    }
}

#endif  // !FH_KILL_AABB

// ─────────────────────────────────────────────────────────────
// 槽位原函数指针与调用计数
// ─────────────────────────────────────────────────────────────

static void *(*gSlot91Orig)(void *) = NULL;
static unsigned char (*gRestoreOrig)(void *) = NULL;
// F-10：固化的原始槽函数（永不置 NULL）。OFF 卸载时把 vtable 槽写回该指针，
// 保证总开关关闭后槽位 == 补丁前原值，与原版逐字节一致；ON 重装时版本自检可再次通过。
static void *gSlot91OrigFrozen = NULL;
static unsigned char (*gRestoreOrigFrozen)(void *) = NULL;
static volatile int gHookCallCount = 0;

// ── P3.7 B2 射程式：slot91 返回体指纹 + 守卫式换入 ──
// 证据：judge_disasm .5818/.5D34/.5D6C slot91 返回值→x1，随后 vtable[0x230](x22, x1, 0)
// =实体抓取调用（fetchEntities），候选名单的上游就是该返回体。
// 机制：形状指纹成立且连续 5 次稳定才"武装"；武装后 R>0 时把返回指针换为扩盒副本
// （静态缓冲，原对象零触碰——保原版内存不变）。任何形状/delta 异常立即解除。
// 最坏=不生效不崩：换入的是合法 AABB，fetchEntities 只会多/少抓候选，不崩。
static volatile long long gS91FpSeq        = 0;   // 指纹序号
static volatile long long gFetchLastDelta  = 0;   // 上次 ret-this 偏移
static volatile int       gFetchShapeRun   = 0;   // 连续形状成立计数
static volatile int       gFetchSwapArmed  = 0;   // 换入武装标志（只读诊断，R32 起不再换入）
static volatile long long gFetchGuardTrip  = 0;   // 守卫解除次数

// 6 个 float 是否构成"可信 AABB"：有限、量级合理、三轴有真实体积且不过大
static int FHBoxPlausible(const float f[6]) {
    // R34：不再用 ±512 绝对坐标限制！Minecraft 世界坐标很容易超过 512，旧检查在远坐标区域
    // 会把合法查询盒判成非法并静默透传，表现就是“碰撞箱有时有效、走远就失效、滑杆调大没用”。
    for (int i = 0; i < 6; i++) {
        uint32_t b;
        memcpy(&b, &f[i], 4);
        if (((b >> 23) & 0xFF) == 0xFF) return 0;              // NaN/Inf
    }
    float ex = f[3] - f[0], ey = f[4] - f[1], ez = f[5] - f[2];
    if (!(ex >= 0.25f && ey >= 0.25f && ez >= 0.25f)) return 0; // 无体积/非有限 → 不是搜索盒
    if (!(ex <= 64.0f && ey <= 64.0f && ez <= 64.0f)) return 0; // 过大 → 不像鱼钩搜索盒
    return 1;
}

// ── P3.8 B2'' 射程式（真落点）：候选名单上游 = judge .57CC-.57EC slot0xF0 调用 ──
// 证据链：judge_disasm .5780/.578C/.57A0/.57AC 四条 fmov ±1.0 → x29-0x98/-0xA8（鱼钩位置±1 盒）
// → .57C8 0x10A93EFA0 构造 AABB 至 sp+0xA8 → .57CC 载 x21->vtable[0xF0]、x2=sp+0xA8
// → .57EC blr → .57F0 ldp x28,x25,[sp,#0x18] = 候选列表（entry_sp+0x18/+0x20 同源）。
// 机制：slot91 hook 判定站点懒安装（判定帧 prologue 保存 x21 于 entry_sp+0x1A8）；
// slot0xF0 hook 内 LR==0x106FB57F0 判别鱼抓取站点，R>0 且形状成立时换入扩盒副本（1+R 倍）。
// 原盒零触碰（x2 换为插件静态副本）；非该站点调用 100% 透传（Level 通用方法，物理/渲染零波及）。
#define FH_FISHFETCH_LR_STATIC 0x106FB57F0ULL   // slot0xF0 鱼抓取调用返回点（judge_disasm .57F0）
#define FH_LEVEL_VTABLE_SLOT   0xF0ULL          // x21(BlockSource) vtable 槽位
// P3.14 类身份守卫：x21 真判定对象经 slide=0x598000 校正后 = BlockSource（RTTI 名 11BlockSource）
#define FH_BLOCKSOURCE_VTABLE_VA 0x10EF5E9D8ULL  // BlockSource vtable 静态地址（运行期 = VA + slide）
// R47：BlockSource+0xF0 原函数锚点（0x1073D5D18 = fetchEntities 包装；0x1073D5D58 内部按 AABB 过滤实体并写候选表）。
// 安装时额外校验槽原值 == 此锚点，版本不符即放弃，绝不误挂其它方法。
#define FH_BLOCKSOURCE_FETCH_ORIG_VA 0x1073D5D18ULL
// R47 追踪吸附查询盒上限：6 格半宽（替代 R36 回滚的 32 格；既有足够捕获距离，又避免候选表爆炸+每帧 F18 扫描卡死）。
#define FH_HOMING_QUERY_HALF 6.0f
// 前置声明：FHFetchBoxHook 定义位置早于实现体
static BOOL FHProbeBudgetAllow(void);
static uint64_t FHProbeStaticLR(uint64_t rawLR);
static BOOL FHAddrInText(uint64_t va);
static BOOL FHAddrInDataConst(uint64_t va);
static void FHSafeReadCString(uint64_t addr, char *dst, size_t cap);
extern float gP3RadiusPos;   // 非静态全局（asm @PAGE 引用），实现在文件后部
// F0 宽相搜索盒：宽（X/Z 半宽）+ 高（Y 半高）缓存，由 FHGetF0BoxW/H 刷新；仅 C 侧读取，不进 asm。
static float gF0BoxW = 0.0f;
static float gF0BoxH = 0.0f;
// 穿体扫掠：上一 tick 钩子位置快照（扫掠膨胀基准）；扫掠膨胀累计帧/防护生效计数。
static float              gF0PrevHook[3]   = {0,0,0};
static int                gF0PrevHookOk    = 0;
static volatile long long gF0SweepFrames   = 0; // 扫掠膨胀实际生效的判定帧累计
static volatile long long gF0SweepGuardTripped = 0; // 位移超扫掠上限被截断的次数
static volatile long long gF0HomingQueryBumps = 0; // 追踪吸附把宽相查询盒扩到 6 格的帧数
// 双开关缓存（FHP3RefreshRadius 刷新；OFF 路径一条早退）。
static int gF0BoxOn  = 0;  // 开关A：碰撞箱增强（F0 宽高盒）
static int gHomingOn = 0;  // 开关B：追踪吸附（homing 暴力追击）
void *(*gSlotF0Orig)(void *, void *, void *, int, int) = NULL;   // 非静态：asm 包装 _FHFetchBoxHook2 需 @PAGE 引用
static volatile int         gSlotF0Installed = 0;   // P3.10：F0 槽现值==hook（每判定核对）
static volatile int         gSlotF0TryCount  = 0;   // 当前 vtable 的尝试次数（vtable 变更即重置）
static volatile uint64_t    gSlotF0VtableSeen = 0;  // P3.10：上次尝试安装的 vtable
static volatile long long   gBoxFitSeq       = 0;    // 鱼抓取站点指纹序号
static volatile long long   gSlotF0Total     = 0;    // P3.9：hook 总调用次数（区分"没调到"vs"LR 不匹配"）
static volatile void       *gSlot91LastThis  = NULL; // P3.9：最近一次 slot91 的 this（兜底判别 x1）
static volatile long long   gBoxLRHit        = 0;    // P3.9a：LR==.57F0 通道命中数
static volatile long long   gBoxThisHit      = 0;    // P3.9a：x1==鱼钩 this 通道命中数（LR 未中时）
// P3.9a 验尸快照：slot91 返回体最新失败样本 → 状态卡固定行（不再写日志流，规避保新弃旧冲刷）
static volatile long long   gAutopsySeq      = 0;
static volatile void       *gAutopsyPtr      = NULL;
static volatile uint64_t    gAutopsyW[6]     = {0};
static volatile int         gAutopsyOk[6]    = {0};
// P3.9a 判定帧上下文：x21 及其 vtable、F0 槽现值（每判定刷新，辅助判读 x21 对象身份）
static volatile uint64_t    gF0X21           = 0;
static volatile uint64_t    gF0X21Vtable     = 0;
static volatile uint64_t    gF0SlotCur       = 0;
// P3.11 扫描版：六候选槽 asm 纯透传计数（全局符号供 thunk @PAGE 引用；volatile 供状态卡读）
volatile long long gScanCount0 = 0;   // +0xE0
volatile long long gScanCount1 = 0;   // +0xE8
volatile long long gScanCount2 = 0;   // +0xF0
volatile long long gScanCount3 = 0;   // +0xF8
volatile long long gScanCount4 = 0;   // +0x100
volatile long long gScanCount5 = 0;   // +0x108
void *gScanOrig0 = NULL;
void *gScanOrig1 = NULL;
void *gScanOrig2 = NULL;
void *gScanOrig3 = NULL;
void *gScanOrig4 = NULL;
void *gScanOrig5 = NULL;
// 指针表：asm thunk 仍按符号名引用 gScanOrig0..5；C 侧按索引写时经此表，
// 不依赖六个独立全局变量在内存中相邻（编译器不保证相邻，直接 (&gScanOrig0)[i] 属越界假设）。
static void **gScanOrigPtrs[6] = {
    &gScanOrig0, &gScanOrig1, &gScanOrig2, &gScanOrig3, &gScanOrig4, &gScanOrig5
};
static volatile int      gScanMode        = 1;    // P3.11：扫描模式（1=六槽计数透传；F0 扩盒换入停用）
// P3.13 止血：F0 宽相盒现场装总开关。P3.12 真机首抛即闪退，唯一新增的 vtable 劫持就是
// "寄存器 x21 口径的 F0 现场装"——它只校验段归属(__DATA_CONST)+原函数在 __TEXT，
// 不校验类身份，若 x21 不是 Level/Region 对象就会劫持一个无关虚方法（签名不符 → 崩）。
// 该通道历史上从未被真机调用过（总=0），停用零损失；窄相垫通道不受影响。
static volatile int      gF0Enable        = 1;    // P3.14：1=F0 宽相盒现场装启用（已加 sret 透传 + BlockSource 类守卫）
static volatile int      gPadInstallEnable = 1;   // P3.14：1=窄相垫现场装启用（已证机械正确，装真实体）
static volatile long long gF0X21Last      = 0;    // 上次判定 x21
static volatile long long gF0X21Changes   = 0;    // x21 变更次数（判定间）
static volatile long long gF0VtLast       = 0;    // 上次判定 [x21]
static volatile long long gF0VtChanges    = 0;    // vtable 变更次数
static volatile long long gFrameSelfOK    = 0;    // 帧自检通过（帧[+0x1B0]==slot91 this）
static volatile long long gFrameSelfBad   = 0;    // 帧自检失败（读帧前提存疑）
static const uint64_t gScanSlots[6] = {0xE0, 0xE8, 0xF0, 0xF8, 0x100, 0x108};
static volatile int   gScanInstalled[6] = {0,0,0,0,0,0};
static volatile uint64_t gScanVtSeen     = 0;    // 扫描安装所用 vtable
static volatile long long   gBoxSwapCount    = 0;    // 换入次数
static volatile long long   gBoxGuardTrip    = 0;    // 形状失败次数（该站点读失败/非盒）
static volatile long long   gFetchShapeFail  = 0;    // P3.7 slot91 返回体指纹失败次数
static float                gFishBox[6]      = {0};  // 换入用扩盒副本

// ── P3.11 扫描 thunk（asm）：计数后 br 原函数，全寄存器透传（仅用 x9/x10 临时寄存器）──
// 设计红线：任何签名/任何调用约定零行为差异；R 与换入逻辑结构性无关（纯计数）。
#define FH_SCAN_THUNK_ASM(IDX, CNT, ORIG) \
__asm__( \
".text\n" \
".globl _FHScanThunk" #IDX "\n" \
".align 2\n" \
"_FHScanThunk" #IDX ":\n" \
"    adrp x9, " #CNT "@PAGE\n" \
"    ldr  x10, [x9, " #CNT "@PAGEOFF]\n" \
"    add  x10, x10, #1\n" \
"    str  x10, [x9, " #CNT "@PAGEOFF]\n" \
"    adrp x9, " #ORIG "@PAGE\n" \
"    ldr  x10, [x9, " #ORIG "@PAGEOFF]\n" \
"    cbz  x10, 9f\n" \
"    br   x10\n" \
"9:  mov  x0, #0\n" \
"    ret\n" \
);
FH_SCAN_THUNK_ASM(0, _gScanCount0, _gScanOrig0)
FH_SCAN_THUNK_ASM(1, _gScanCount1, _gScanOrig1)
FH_SCAN_THUNK_ASM(2, _gScanCount2, _gScanOrig2)
FH_SCAN_THUNK_ASM(3, _gScanCount3, _gScanOrig3)
FH_SCAN_THUNK_ASM(4, _gScanCount4, _gScanOrig4)
FH_SCAN_THUNK_ASM(5, _gScanCount5, _gScanOrig5)
extern void FHScanThunk0(void);
extern void FHScanThunk1(void);
extern void FHScanThunk2(void);
extern void FHScanThunk3(void);
extern void FHScanThunk4(void);
extern void FHScanThunk5(void);
static void *const gScanThunks[6] = {
    (void *)&FHScanThunk0, (void *)&FHScanThunk1, (void *)&FHScanThunk2,
    (void *)&FHScanThunk3, (void *)&FHScanThunk4, (void *)&FHScanThunk5
};

// slot0xF0 替代逻辑（C 侧）：判别鱼抓取站点（LR==.57F0），R>0 且盒形状成立时换入扩盒副本（1+R 倍）。
// P3.14 关键修复：真正装进 vtable[0xF0] 的是下方 asm 包装 _FHFetchBoxHook2——它先在序言前捕获 x8(sret)，
//   再调本函数算新盒，最后透传 x8 尾调 orig。BlockSource vtable[0xF0] 经 x8 返回候选列表
//   （judge .57D4 add x8,sp,#0x18 → .57F0 ldp x28,x25,[sp,#0x18]），不透传 x8 会把返回体写到垃圾地址。
//   旧版 5 参 C 函数签名无法透传 x8（C 序言会把 x8 当 scratch 用），故必须拆成 asm 入口 + C 逻辑。
__attribute__((noinline, used))
static void *FHFetchBoxLogic(void *level, void *hookActor, void *box, uint64_t rawLR) {
    if (gSlotF0Orig == NULL) return box;
    // F-10 总开关 OFF：不换盒、不改入参，一路透传原版盒。
    if (!FHEnabled()) return box;
    long long total = ++gSlotF0Total;
    uint64_t lrVA = FHProbeStaticLR(rawLR);
    if (total <= 3) {
        if (FHProbeBudgetAllow())
            FHLog(@"F0采样#%lld rawLR=0x%llX staticVA=0x%llX level=%p actor=%p box=%p",
                  total, (unsigned long long)rawLR, (unsigned long long)lrVA,
                  level, hookActor, box);
    } else if (FHProbeBudgetAllow() && total % 2000 == 0) {
        FHLog(@"F0 总调用 %lld 次", total);
    }
    void *boxArg = box;
    int lrHit = (lrVA == FH_FISHFETCH_LR_STATIC);
    if (lrHit) gBoxLRHit++;
    // F-10 总开关：OFF 或宽/高都 <=0 时不换盒、不改入参，一路透传原版盒。
    // R36：追踪吸附不再把 BlockSource 查询盒扩到 32 格（候选列表巨大 + 每帧 F18 扫描会拖死游戏）。
    // R47：碰撞箱增强仍由 W/H 控制；追踪吸附只把宽相查询盒有界扩到 6 格（足以锁定并拉近 6 格内目标）。
    float queryHalfW = 0.0f, queryHalfH = 0.0f;
    if (gF0BoxOn) {
        queryHalfW = gF0BoxW;
        queryHalfH = gF0BoxH;
    }
    if (gHomingOn) {
        if (queryHalfW < FH_HOMING_QUERY_HALF) queryHalfW = FH_HOMING_QUERY_HALF;
        if (queryHalfH < FH_HOMING_QUERY_HALF) queryHalfH = FH_HOMING_QUERY_HALF;
        gF0HomingQueryBumps++;
    }
    if (lrHit && (queryHalfW > 0.0f || queryHalfH > 0.0f)) {
        long long seq = ++gBoxFitSeq;
        uint64_t w0 = 0, w1 = 0, w2 = 0;
        int ok = FHSafeReadU64((uint64_t)box, &w0);
        if (ok) ok = FHSafeReadU64((uint64_t)box + 8ULL, &w1);
        if (ok) ok = FHSafeReadU64((uint64_t)box + 16ULL, &w2);
        float f[6] = {0};
        if (ok) {
            memcpy(&f[0], &w0, 4);               memcpy(&f[1], (char *)&w0 + 4, 4);
            memcpy(&f[2], &w1, 4);               memcpy(&f[3], (char *)&w1 + 4, 4);
            memcpy(&f[4], &w2, 4);               memcpy(&f[5], (char *)&w2 + 4, 4);
        }
        int shape = ok && FHBoxPlausible(f);
        if (FHProbeBudgetAllow() && (seq <= 5 || seq % 200 == 0)) {
            FHLog(@"鱼盒#%lld 盒=[%.2f,%.2f,%.2f]-[%.2f,%.2f,%.2f] 形状=%d W=%.2f H=%.2f",
                  seq, f[0], f[1], f[2], f[3], f[4], f[5], shape,
                  (double)queryHalfW, (double)queryHalfH);
        }
        if (shape) {
            // 盒心不动；X/Z 半宽 = max(原半宽, gF0BoxW)，Y 半高 = max(原半高, gF0BoxH)。
            // 穿体扫掠：按钩子本 tick 位移量各轴膨胀查询盒（工程等价 segment-AABB），
            // 位移超 FH_F0_SWEEP_MAX 截断；零分配、纯标量增量。
            float cx = 0.5f * (f[0] + f[3]), cy = 0.5f * (f[1] + f[4]), cz = 0.5f * (f[2] + f[5]);
            float sweep[3] = {0.0f, 0.0f, 0.0f};
            float cur[3] = {0.0f, 0.0f, 0.0f};
            int curOk = FHReadHookPos((uint64_t)(uintptr_t)hookActor, cur);
            if (curOk && gF0PrevHookOk) {
                int swept = 0;
                for (int i = 0; i < 3; i++) {
                    float d = fabsf(cur[i] - gF0PrevHook[i]);
                    if (d > FH_F0_SWEEP_MAX) { d = FH_F0_SWEEP_MAX; gF0SweepGuardTripped++; }
                    sweep[i] = d;
                    if (sweep[i] > 0.001f) swept = 1;
                }
                if (swept) gF0SweepFrames++;
            }
            if (curOk) {
                memcpy(gF0PrevHook, cur, sizeof(gF0PrevHook));
                gF0PrevHookOk = 1;
            }
            float hx = fmaxf(0.5f * (f[3] - f[0]), queryHalfW) + sweep[0];
            float hy = fmaxf(0.5f * (f[4] - f[1]), queryHalfH) + sweep[1];
            float hz = fmaxf(0.5f * (f[5] - f[2]), queryHalfW) + sweep[2];
            gFishBox[0] = cx - hx; gFishBox[1] = cy - hy; gFishBox[2] = cz - hz;
            gFishBox[3] = cx + hx; gFishBox[4] = cy + hy; gFishBox[5] = cz + hz;
            boxArg = (void *)gFishBox;
            long long sc = ++gBoxSwapCount;
            if (FHProbeBudgetAllow() && (sc <= 3 || sc % 200 == 0)) {
                FHLog(@"鱼盒换入#%lld [%.2f..%.2f][%.2f..%.2f][%.2f..%.2f]（W=%.2f H=%.2f 扫掠=[%.2f,%.2f,%.2f]）",
                      sc, gFishBox[0], gFishBox[3], gFishBox[1], gFishBox[4],
                      gFishBox[2], gFishBox[5],
                      (double)queryHalfW, (double)queryHalfH,
                      (double)sweep[0], (double)sweep[1], (double)sweep[2]);
            }
        } else {
            gBoxGuardTrip++;
        }
    }
    return boxArg;
}

// asm 入口：序言前捕获全部调用者保存的入参寄存器 x0–x7 / x8(sret) / x30(LR) / v0–v7，
// 调 FHFetchBoxLogic 算新盒后逐一还原，再透传 x8 尾调 orig。
// AAPCS64 核对：x0–x7、x8、v0–v7 为调用者保存；C 助手可自由改写，
// 旧版只存 x0–x4/x8/x30，漏存 x5–x7 与 d0–d7 → 调 orig 时这些入参被 C 序言污染
// （嫌疑B，正面直抛候选为空的高嫌疑项）。
// 红线：非该站点 100% 透传；gSlotF0Orig==NULL 时 x0=0 返回（不跳 0）。
__asm__(
".text\n"
".globl _FHFetchBoxHook2\n"
".align 2\n"
"_FHFetchBoxHook2:\n"
"    stp   x0, x1, [sp, #-0xD0]!\n"
"    stp   x2, x3, [sp, #0x10]\n"
"    stp   x4, x5, [sp, #0x20]\n"
"    stp   x6, x7, [sp, #0x30]\n"
"    stp   x8, x30, [sp, #0x40]\n"
"    stp   q0, q1, [sp, #0x50]\n"
"    stp   q2, q3, [sp, #0x70]\n"
"    stp   q4, q5, [sp, #0x90]\n"
"    stp   q6, q7, [sp, #0xB0]\n"
"    mov   x3, x30\n"
"    bl    _FHFetchBoxLogic\n"
"    mov   x2, x0\n"
"    ldr   x30, [sp, #0x48]\n"
"    ldp   x0, x1, [sp]\n"
"    ldr   x3, [sp, #0x18]\n"
"    ldr   x4, [sp, #0x20]\n"
"    ldr   x5, [sp, #0x28]\n"
"    ldr   x6, [sp, #0x30]\n"
"    ldr   x7, [sp, #0x38]\n"
"    ldr   x8, [sp, #0x40]\n"
"    ldp   q0, q1, [sp, #0x50]\n"
"    ldp   q2, q3, [sp, #0x70]\n"
"    ldp   q4, q5, [sp, #0x90]\n"
"    ldp   q6, q7, [sp, #0xB0]\n"
"    add   sp, sp, #0xD0\n"
"    adrp  x16, _gSlotF0Orig@PAGE\n"
"    ldr   x16, [x16, _gSlotF0Orig@PAGEOFF]\n"
"    cbz   x16, 1f\n"
"    br    x16\n"
"1:  mov   x0, #0\n"
"    ret\n"
);
extern void FHFetchBoxHook2(void);

// ─────────────────────────────────────────────────────────────
// v5-P1 探针状态（进程内标志与计数；不写任何游戏内存）
// ─────────────────────────────────────────────────────────────

#define FH_PROBE_SLOTS 16

typedef struct {
    uint64_t lrVA;        // 静态返回地址（LR - slide），0 = 无效
    int      kind;        // 0 = slot91，1 = d60 还原槽
    long long count;      // 该 LR 累计次数
    int      seen;
    void    *firstThis;   // 首次观测时的 hook 入参（只读记录，不解引用）
    void    *firstThread; // 首次观测时的线程句柄（pthread_self，只读记录）
} FHProbeRec;

static FHProbeRec          gProbeRecs[FH_PROBE_SLOTS];
static volatile int        gProbePending  = 0;     // slot91 退出后等待首个 d60
static volatile long long  gPendingSeq    = 0;     // 待配对的 S91 序号
static volatile long long  gS91Seq         = 0;
static volatile long long  gD60CallCount   = 0;
static int64_t             gSlide          = 0;

// 配对 / 缺失计数（内存照常累加；落盘按去抖与预算闸门）
static volatile long long  gPairSuccessCount = 0;
static volatile long long  gPairMissingCount = 0;

// 证据日志总量预算：耗尽后新 LR / 里程碑 / 配对 / 缺失停止落盘，仅内存计数
static int  gProbeLogBudget = 2000;
static volatile int gBudgetWarned = 0;

static void *FHProbeThreadId(void) {
    return (void *)pthread_self();
}

// 预算闸门：允许则扣 1；首次耗尽落一条不受闸门约束的提示
static BOOL FHProbeBudgetAllow(void) {
    if (gProbeLogBudget > 0) {
        gProbeLogBudget--;
        return YES;
    }
    if (!gBudgetWarned) {
        gBudgetWarned = 1;
        FHLog(@"日志预算已用完，后续仅计数");
    }
    return NO;
}

// LR 校验归一：rawLR 由 hook 函数体第一条语句从 x30 取得（游戏 blr 返回地址）。
// 本 helper 不再读 x30（独立成帧后 x30 是调用它的 bl 下一条地址），只做 slide
// 换算与 __TEXT 区间校验；越界或为 0 返回 0。
__attribute__((noinline))
static uint64_t FHProbeStaticLR(uint64_t rawLR) {
    if (rawLR == 0) return 0;
    uint64_t va = (uint64_t)rawLR - (uint64_t)gSlide;
    if (va < FH_TEXT_VMADDR || va >= FH_TEXT_VMADDR + FH_TEXT_VMSIZE) return 0;
    return va;
}

// 16 项去重记录：新 LR 记一次完整日志；同 LR 累计计数；100/1000/10000 各汇总一行。
static void FHProbeRecordLR(int kind, uint64_t staticVA, const char *tag, void *this) {
    if (staticVA == 0) {
        if (FHProbeBudgetAllow()) {
            FHLog(@"%s LR无效（取值为 0 或不在 __TEXT [0x%llX, 0x%llX)）",
                  tag, (unsigned long long)FH_TEXT_VMADDR,
                  (unsigned long long)(FH_TEXT_VMADDR + FH_TEXT_VMSIZE));
        }
        return;
    }

    FHProbeRec *rec = NULL;
    for (int i = 0; i < FH_PROBE_SLOTS; i++) {
        if (gProbeRecs[i].seen && gProbeRecs[i].kind == kind &&
            gProbeRecs[i].lrVA == staticVA) {
            rec = &gProbeRecs[i];
            break;
        }
    }
    if (rec == NULL) {
        for (int i = 0; i < FH_PROBE_SLOTS; i++) {
            if (!gProbeRecs[i].seen) { rec = &gProbeRecs[i]; break; }
        }
        if (rec == NULL) {
            if (FHProbeBudgetAllow()) {
                FHLog(@"%s LR=0x%llX 去重表已满，本次仅累计不计新",
                      tag, (unsigned long long)staticVA);
            }
            return;
        }
        rec->seen = 1;
        rec->kind = kind;
        rec->lrVA = staticVA;
        rec->count = 0;
        rec->firstThis = this;
        rec->firstThread = FHProbeThreadId();
        if (FHProbeBudgetAllow()) {
            FHLog(@"%s LR=0x%llX this=%p（新返回地址）",
                  tag, (unsigned long long)staticVA, this);
        }
    }

    rec->count++;
    long long c = rec->count;
    if (c == 100 || c == 1000 || c == 10000) {
        if (FHProbeBudgetAllow()) {
            FHLog(@"%s LR=0x%llX 累计 %lld 次", tag, (unsigned long long)staticVA, c);
        }
    }
}

// ─────────────────────────────────────────────────────────────
// v5-P3 slot89 stub 共享全局（asm 与 C；安装期把 slide 换算固化，asm 内不做加法）
// ─────────────────────────────────────────────────────────────
uintptr_t              gP3FilterLR   = 0;      // 命中过滤 LR（运行期 = FH_FILTER_LR + slide）
uintptr_t              gP3Orig       = 0;      // 活动 orig 指针；极端残留态退回 frozen，不主动置 NULL（B1）
volatile void         *gP3OrigFrozen = NULL;  // 安装期固化的原始目标运行期地址，永不置 NULL（B1 双保险 C 侧）
volatile long long     gP3HitCount   = 0;      // stub 命中次数（候选数累加源）
volatile uint64_t      gP3LastId     = 0;      // 最近候选 id（x24，非实体指针）
volatile void         *gP3LastEntity = NULL;   // 最近候选实体指针（*(x21)，门⑥修正）
float                  gP3RadiusNeg  = 0.0f;   // -R（状态/兼容保留；asm 改用下方分轴 packed 全局）
float                  gP3RadiusPos  = 0.0f;   // +R（状态/兼容保留）
// R47 分轴窄相垫（judge 0x5AD8/0x5AE0/0x5AF0/0x5AF8 消费 d9–d12）：
//   d9 低32=-padX 高32=-padY；d10 低32=+padX 高32=+padY；s11=-padZ；s12=+padZ。
// 由 FHP3RefreshRadius 统一计算：碰撞箱增强 W→X/Z、H→Y，与主 R 路线取较大值；两处 thunk 写同一组值。
uint64_t               gPadNegXY     = 0;      // packed two floats (-padX, -padY)
uint64_t               gPadPosXY     = 0;      // packed two floats (+padX, +padY)
float                  gPadNegZ      = -0.3f;  // -padZ
float                  gPadPosZ      =  0.3f;  // +padZ
volatile long long     gP3TotalCount = 0;      // P3.2：slot89 无过滤总调用（命中/未命中都累计）
volatile uint64_t      gP3RawLR       = 0;     // P3.2：stub 入口最近一次原始 x30（采样去重，非逐次全量）
// B1 语义：gP3Orig==0 只会出现在“写槽/提权未生效”且 stub 未进入的状态；asm 两条路径均有
// cbz NULL 守卫（安全返回 w0=0，栈平衡）。回滚 3 次仍失败的残留态不走 NULL：退回 frozen
// 原函数纯透传、R 逻辑停用。最坏 = 判定少命中（谓词假），绝不跳地址 0 崩溃。

#define FH_CLASS_SLOTS 10
typedef struct {
    int      seen;
    long long count;
    long long hNotNull;
    void    *firstE;
    char     name[56];
} FHClassRec;

static FHClassRec             gClassRecs[FH_CLASS_SLOTS];
static volatile long long     gP3JudgSeq         = 0;  // 判定站点次数（真值候选平均分母）
static volatile long long     gP3LastCands       = 0;  // P3.4：最近一次判定的候选真值（读失败/校验不过记 0）
static volatile uint64_t      gP3LastEntrySp     = 0;  // P3.4：最近一次判定的 entry_sp（栈诊断基准）
static volatile uint64_t      gP3LastBeginRaw    = 0;  // P3.4：最近一次判定 entry_sp+0x18 原始值（读失败记 0）
static volatile uint64_t      gP3LastEndRaw      = 0;  // P3.4：最近一次判定 entry_sp+0x20 原始值（读失败记 0）
static volatile long long     gP3LastHitSnapshot = 0;  // 上一判定命中快照（仅日志对照）
static volatile long long     gP3CandidateSum    = 0;  // 真值候选数累计（算平均）
static volatile long long     gSite5914Count    = 0;  // P3.4 口径复核：S91 入口 LR==.5914 的次数；结构性常态 0（见 :65 注），仅作新调用点探测器
static volatile long long     gEntityScanned      = 0;  // 已安全遍历候选实体数
static volatile long long     gEntityHNotNull    = 0;  // 候选 [E+0x90] 非空次数
// F-11：Player 族 RTTI typeinfo 静态 VA（08_rtti_scan.json：Player/LocalPlayer/ServerPlayer）。
// 运行期 typeinfo = 静态 VA + slide；采样时按指针直比，零字符串分配、不新增循环。
static const uint64_t gPlayerTypeInfoStatic[3] = {
    0x10ef45378ULL,  // Player
    0x10ebad478ULL,  // LocalPlayer
    0x10ee92090ULL,  // ServerPlayer
};
static volatile long long gEntityPlayerFamily = 0;     // 候选中 Player 族计数（只读诊断）

// ── F-12/F-13 运行时自采集探针（只读；首判定帧采集一次，不逐帧循环、不分配）──
// ① 钩子自身字段窗口：this+0x6C0 起 16 字。R47 已确认 +0x6F4=0.4f、+0x6F8=1.5f、+0x6FC=int 5
//    均为调参/状态字段（不是位置）；真实位置/速度见 *(this+0x288) 的 P+0 / P+0x18。
#define FH_F12_WIN_N 16
static uint64_t gF12HookWin[FH_F12_WIN_N];
static int      gF12HookWinOk[FH_F12_WIN_N];
// ④ this+0x120 容器（07 报告 §1.1：+0x00 begin / +0x08 end / 元素 [6]）
static uint64_t gF12ContPtr = 0, gF12Begin = 0, gF12End = 0, gF12Elem6 = 0;
static char     gF12Elem6Name[56];
// ③ 最近候选实体：typeid 候选字（+0x0C 缓存小整数 / +0x18 字）+ RTTI 名
static uint64_t gF12LastCand = 0, gF12Cand0C = 0, gF12Cand18 = 0;
static char     gF12CandName[56];
// ② 宽相对象（x21/BlockSource）指针窗口 +0x00..+0x38（Player/实体列表候选指针）
static uint64_t gF12LevelWin[8];
static volatile int gF12Dumped = 0;
// F-13 速度倍率占位：速度向量偏移 / 速度更新函数入口真机确认前保持 1.0（不放大、不衰减）。
// 红线：落地后也只能函数级/寄存器级缩放，禁止写实体速度字段；方向不变、只改模长。
#define FH_SPEED_BOOST_DEFAULT 1.0f
static volatile float gSpeedBoost = FH_SPEED_BOOST_DEFAULT;

// ── F-14/F-18 目标分类（只读采样骨架；选目标入口待真机 dump 绑定）──
// 口径（R32 宽口径）：玩家 + 生物都进候选池，玩家优先；其他实体（掉落物/画/盔甲架/投射物/载具等）不锁；
//       自身 LocalPlayer 始终排除。RTTI/类名识别失败的候选走 fallback 进生物级候选池，不丢弃。
//       类型判别走 RTTI typeinfo 直比 + 类名兜底。
typedef enum {
    FH_TGT_PLAYER = 0,   // Player / ServerPlayer（远端真人；第一优先）
    FH_TGT_MOB    = 1,   // Mob 及其子类（Monster/Animal/Creature 类名兜底；第二优先）
    FH_TGT_OTHER  = 2,   // 已知非目标实体：箭/船/画/盔甲架等：不锁
    FH_TGT_LOCAL  = 3,   // LocalPlayer（玩家自身；始终排除）
    FH_TGT_FB     = 4,   // 识别失败 fallback：入生物级候选池（容错，不丢弃）
    FH_TGT_ITEM   = 5    // R47：ItemActor（掉落物；追踪吸附第三优先，原版鱼钩也能收物品）
} FHTargetClass;

static const uint64_t gMobTypeInfoStatic   = 0x10ef0bcf8ULL;  // Mob（RTTI 实测 '3Mob'）
static const uint64_t gItemTypeInfoStatic  = 0x10ef31f10ULL;  // R47：ItemActor（RTTI 实测 '9ItemActor'）
__attribute__((unused))
static const uint64_t gActorTypeInfoStatic = 0x10eee6e78ULL;  // Actor（基类，单独出现归 OTHER；预留对账）

static volatile long long gSelPlayerSeen   = 0;   // 候选中远端真人玩家计数
static volatile long long gSelMobSeen      = 0;   // 候选中生物计数
static volatile long long gSelItemSeen     = 0;   // R47：候选中掉落物实体计数
static volatile long long gSelOtherSeen    = 0;   // 候选中其他实体计数
static volatile long long gSelLocalSeen    = 0;   // 候选中 LocalPlayer（自身）计数
static volatile long long gSelFallbackSeen = 0;   // 识别失败 fallback 入池计数
static volatile long long gSelCandUnreadable = 0; // 候选 vptr/typeinfo/名串读取失败被跳过（漏判留痕）
static volatile void      *gSelNearestPlayer = NULL;
static volatile void      *gSelNearestMob    = NULL;
static char               gSelPlayerName[56];
static char               gSelMobName[56];

// ── F-18 目标规则（宽口径）：玩家/生物(含 fallback)/物品入候选池，玩家优先，自身排除 ──
// 最近目标 O(1) 三层：玩家层 gF18TargetPlayer → 生物层 gF18TargetMob → 物品层 gF18TargetItem。
// 盒心 − 钩子位置 的距离² 比较（沿用已快照盒/位置，不新增循环）。
static volatile void      *gF18TargetPlayer = NULL;
static char               gF18TargetName[56];
static float              gF18TargetCenter[3];
static volatile float     gF18TargetDist2 = -1.0f;  // <0 = 位置/盒快照未闭合，距离未知
static volatile void      *gF18TargetMob   = NULL;  // 生物/fallback 层最近目标（玩家缺席时兜底）
static char               gF18MobName[56];
static float              gF18MobCenter[3];
static volatile float     gF18MobDist2 = -1.0f;
static volatile void      *gF18TargetItem  = NULL;  // R47：物品层最近目标（玩家/生物缺席时兜底）
static char               gF18ItemName[56];
static float              gF18ItemCenter[3];
static volatile float     gF18ItemDist2 = -1.0f;
// ❓ 候选位置字段偏移 / 钩子位置偏移未全部闭合，距离本轮不计算，占位 -1.0（预留）。
__attribute__((unused))
static volatile float     gSelNearestPlayerDist = -1.0f;
__attribute__((unused))
static volatile float     gSelNearestMobDist    = -1.0f;
// 最近候选 AABB 快照（actor+0x290 盒指针 → 6 float），供下一轮距离/位置对账。
static uint64_t gF12CandBoxPtr = 0;
static float    gF12CandBox[6];
static int      gF12CandBoxOk = 0;
// 钩子自身真实位置快照（P=*(hook+0x288)，P+0 起 Vec3；R47 二进制对账），供距离/吸附使用。
static float    gF12HookPos[3];
static int      gF12HookPosOk = 0;

// ── F-15 距离自适应锁定时机状态机（骨架；转向通道待 dump，本轮不接真实转向）──
enum {
    FH_LOCK_IDLE      = 0,  // 无目标
    FH_LOCK_STRAIGHT  = 1,  // 远距离：先沿准星直线飞一段
    FH_LOCK_CONVERGE  = 2   // 近距离立即锁 / 直线段结束后拐向目标
};
#define FH_NEAR_LOCK_DIST  3.0f    // ≤3 格立即锁；>3 格先直线（阈值待真机调）
#define FH_STRAIGHT_TICKS  8       // 远距离直线飞行 tick 数（≈0.4s @20tps）
static volatile int       gLockState       = FH_LOCK_IDLE;
static volatile long long gLockStraightTicks = 0;
static volatile long long gLockNearCount   = 0;
static volatile long long gLockFarCount    = 0;

// ── F-16 全向搜索无死角（骨架）：每判定帧全向枚举，无视钩子当前朝向 ──
// F0 抓取盒已三轴对称 ±R（无前后朝向偏置）；钩子朝向向量偏移/转向入口待 dump。
static volatile int       gOmniSearchOn = 0;
static volatile long long gOmniTicks    = 0;

// ── F-19 / R47 追踪吸附：真实写通道已按二进制闭合 ──────────────────────
// 证据：hook+0x288 → P；P+0 = 位置 Vec3，P+0x18 = 速度/位移 Vec3。
//   judge 0x106FB566C/0x106FB5684 用 A=P、B=A+(P+0x18) 作为扫掠线段做实体/方块判定；
//   物理 0x106FB6268 每 tick 读/写 P+0x18；0x106FB6E78 将 P/速度/朝向同步到引擎实体与鱼线渲染。
//   旧 +0x6F4/+0x6F8/+0x6FC 经构造 0x106FB2FCC 实测是 0.4f/1.5f/int 5 调参字段，写它会破坏钩子/卡死；
//   旧 +0x71C 经 0x106FB54B8 实测是计时器字段而非飞行态指针；judge 只在活钩 tick(F 0x106FB681C) 内调用，
//   故不再用 +0x71C 做门槛，改为 P 指针/坐标有效性 + 每竿熔断。
// R47 策略：每 tick 朝最近有效目标（玩家→生物/fallback→物品）移动 ≤1.5 格，进入 0.35 格停写交原版判定；
//   同步写 P+0x18 位移，保证判定扫掠段与渲染/鱼线同向；写前/写后校验 + 失败回滚，绝不瞬移/不做无界写。
#define FH19_WRITE_ALLOWED   1
#define FH19_RING_N          8
#define FH19_LOCK_RADIUS     1.0f    // 进入命中半径（格；阈值待真机调）
// 每 tick 位移上限（米/tick）：远大于玩家疾跑位移（见报告必中论证）；超限按方向截断，绝不整段瞬移。
#define FH19_MAX_STEP_M      5.0f
// 自愈熔断阈值：同一竿内 NaN/回滚/越界累计超过本次数 → 本竿剩余时间禁用 F-19。
#define FH19_FAULT_LIMIT     3
// 世界坐标合法边界：|x/y/z| < 3.0e7（MC 世界量级）；超出即本帧跳过透传，不写。
#define FH19_WORLD_BOUND     3.0e7f
// 帧数熔断：同一竿内追击累计超过本次数（≈15s @20tick/s）仍未进入命中半径 → 本竿停写透传，防死循环追击。
#define FH19_MAX_CHASE_FRAMES 300
// 写频降半：旧 F-19 用；R47 吸附每判定帧按限步写入（1.5 格/tick），不再隔帧。
#define FH19_WRITE_HALVE     0
// ── 变体编译开关（仅影响状态卡文案；旧 +0x6F4 snap 写入已从代码中移除）──
#ifndef FH19_SNAP_DEFAULT
#define FH19_SNAP_DEFAULT    0  // R47：旧 +0x6F4 直写已删除；追踪吸附统一走真实 P+0/P+0x18 限步通道
#endif
enum {
    FH19_IDLE    = 0,   // 无目标
    FH19_TRACK   = 1,   // 锁定目标，曲线追击
    FH19_LOCKED  = 2    // 已进入命中半径 / 强制命中
};
static volatile int       gF19On         = 0;
static volatile int       gF19State      = FH19_IDLE;
static volatile long long gF19Frames     = 0;
static volatile long long gF19LockCount  = 0;
static volatile void      *gF19Target    = NULL;
static char               gF19TargetName[56];
static float              gF19TargetCenter[3];
static float              gF19HookCenter[3];
static volatile float     gF19Dist2      = -1.0f;
// 多帧钩子位置环（首 N 判定帧只读采集）：记录真实位置 P+0 帧间差分，供真机对账扫掠/物理是否同源；零逐帧分配。
static float              gF19PosRing[FH19_RING_N][3];
static int                gF19PosRingOk[FH19_RING_N];
static int                gF19PosRingN   = 0;

// ── R32 暴力吸附写通道计数 / 快照（帧级追击，O(1) 单目标，无循环无分配）──
static volatile long long gF19WriteCount       = 0; // 成功写入次数（每判定帧）
static volatile long long gF19PassiveFrames    = 0; // 本帧透传：无目标 / 三重闸不过 / 熔断禁用
static volatile long long gF19WriteSkipNoTgt   = 0; // 无目标跳过
static volatile long long gF19WriteSkipBadCoord = 0; // 目标盒心/钩子坐标非法(NaN/Inf)跳过
static volatile long long gF19WriteRbFail      = 0; // 读回校验失败（已回滚）
static volatile long long gF19ClampCount      = 0; // 位移钳制次数（超上限按方向截断）
static volatile long long gF19FaultCount       = 0; // 本竿累计故障（NaN/回滚/越界）
static volatile long long gF19BreakerCount    = 0; // 熔断触发次数（跨竿累计）
static volatile int       gF19BreakerTripped  = 0; // 当前竿熔断禁用态：1=本竿剩余时间不再写
static float              gF19HookPos[3]       = {0,0,0}; // 写前钩子坐标只读快照
static int                gF19HookPosOk         = 0;
static int                gF19VerdictTier      = FH_TGT_OTHER; // 本帧目标判定类别（FHTargetClass）
// ── 帧数熔断 / 写频降半 / 取证字段 ──
static volatile long long gF19ChaseFrames      = 0; // 本竿累计追击帧（未入命中半径的帧数）
static volatile int       gF19FrameBreakerTripped = 0; // 本竿帧数熔断态：1=超帧停写透传
static volatile long long gF19FrameBreakerCount = 0; // 帧数熔断触发次数（跨竿累计）
static volatile long long gF19SrcRangeFail      = 0; // 源坐标校验失败（NaN/Inf/超世界边界）次数
static volatile int       gF19InLock          = 0; // 本帧是否处于命中半径内（1/0）
static volatile long long gF19HitFallbackWrite = 0; // 命中兜底写次数（C 通道设计上从不接，恒 0）
static volatile int       gF19WritePhase       = 0; // 写频降半相位（0=可写帧，1=跳过帧）

// ── homing 暴力追击（开关B；路线 a→b→c，逐帧重新瞄准最近目标、持续拐弯、越过即掉头）──
// a 首选：游戏自有的「钩子瞄准/目标点」字段，每帧更新为玩家位置，交游戏物理自己拐弯（无自定义坐标写，最不易卡死）。
// b 次选：速度向量字段每帧重定向向玩家，clamp 模长（保留原速率）。
// c 末选：位置 snap（现有 F-19 三处 float 直写）。
// 偏移静态闭合不了的保持 0，标注「需真机探针回收」；未闭合路线自动跳过，不盲写偏移。
__attribute__((unused))
static volatile uint64_t gHomingAimPointOff = 0; // 路线a：瞄准/目标点字段偏移（0=未闭合，需真机探针）
__attribute__((unused))
static volatile uint64_t gHomingVelOff      = 0; // 路线b：速度向量偏移（0=未闭合，需真机探针）
static volatile int       gHomingRoute      = 0; // 本帧实际走通路线：0=未干预 2=速度+位置（R47 唯一安全通道）
static volatile long long gHomingFrames     = 0; // 追击判定帧累计
static volatile long long gHomingReaims     = 0; // 每帧重新瞄准最近玩家/生物/物品次数
static volatile long long gHomingTurnarounds= 0; // 越过目标后掉头计数（距离由近变远且在近距带内）
static float              gF19PrevDist2     = -1.0f; // 上一帧距离²（掉头检测基准）
// 掉头判定近距带：上一帧距离² ≤ 此值才算「贴近后越过」，避免远距离漂移误判。
#define FH19_TURN_BAND_D2   16.0f
// R47 追踪吸附实参（二进制已闭合）：P+0 位置 / P+0x18 速度；单 tick 限步、停写半径、最大吸附距离。
#define FH_HOMING_MAX_STEP    1.5f   // 每 tick 最大位移（格）；20tps → 30 格/s
#define FH_HOMING_STOP_DIST   0.35f  // 距目标盒心 ≤ 此值停写，交原版窄相判定
#define FH_HOMING_MAX_RANGE   8.0f   // 最大吸附距离（格）；超出不写，防隔墙长距离拉扯
#define FH_HOMING_FAULT_LIMIT 3      // 同竿写回校验失败/非法坐标熔断阈值
static volatile long long gHomingWrites     = 0; // 成功写入 P/速度次数
static volatile long long gHomingWriteSkips = 0; // 距离超界/非法跳过次数
static volatile long long gHomingRbFails    = 0; // 读回校验失败回滚次数
// 旧 +0x71C 实测为计时器字段（0x106FB54B8），不是飞行态指针；保留常量仅作历史对照，不再作为门槛。
#define FH19_ACTIVE_OFF 0x71CULL

// ── F-19 旧接入点（R47 二进制对账后作废，保留常量仅避免符号/文档断链）──
// 旧假设 +0x6F4/+0x6F8/+0x6FC 是位置；实测构造 0x106FB2FCC 写入 0.4f/1.5f/int 5，是调参/状态字段。
// 旧假设 vtable+0x578/0x580 是 FishingHook 位置写槽；实测 FishingHook vtable 只到 +0x4E8，
//   0x10EF0A6E0+0x578=0x10EF0AC58 属 HangingActor vtable(+0x10)，对应函数按 int 读 +0x6F4。
// 真实位置/速度：P=*(hook+0x288)，P+0 位置、P+0x18 速度（见 FHReadHookState / FHF19Update）。
__attribute__((unused))
static volatile uint64_t gF19PosOffX = 0x6F4ULL, gF19PosOffY = 0x6F8ULL, gF19PosOffZ = 0x6FCULL;
// 接入点 B：每 tick 推进入口 = F 0x106FB64A8（非虚函数，由 Actor tick 调用；内部 0x681C 调 judge）。
//   judge 只在活钩 tick 中触发，追踪吸附直接在 judge 站点推进即可，无需再 hook tick 槽。
__attribute__((unused))
static volatile uint64_t gF19TickSlotOff = 0;
// 接入点 C：命中兜底字段偏移（钩子侧命中 actor 指针/状态，相对 hook 基址）。0 = 未定位。
//   原版命中记录链（证据 04 §5.1.5）：F 内 0x106FB6944 bl 0x106CDB590 取目标 actor →
//     0x106FB6968 取其 AABB → 写回 helper 0x106CD6DE8 / 0x106CDF420。
//   NetEase 代理方法：setFishHitActorServer / setFishHitActorClient（strings 524136 / 526463），
//     挂在 FishHookProxy vtable 0x10F091720（槽下标 ❓）。
//   ❓ 钩子侧命中 actor 指针字段偏移、代理方法槽位静态未闭合；兜底优先走原版判定自然成立。
__attribute__((unused))
static volatile uint64_t gF19HitFieldOff = 0;

// ── F-19 前置：直取通道 / 生命周期只读探头（偏移闭合前只记账，不枚举、不写内存）──
// 候选 RTTI vtable 静态 VA（08_rtti_scan.json 对账）；运行期 vptr = 静态 VA + slide。
#define FH19_KNOWN_VT_N 11
static const uint64_t gF19KnownVtStatic[FH19_KNOWN_VT_N] = {
    0x10ef5d180ULL,  // ActorManager
    0x10ef5eed0ULL,  // ActorManagerProxy
    0x10ef5ecf0ULL,  // ClientActorManagerProxy
    0x10ee90208ULL,  // ServerActorManagerProxy
    0x10ee92048ULL,  // Level（多继承次表 1）
    0x10ef5fdb8ULL,  // Level（多继承次表 2）
    0x10ef60e08ULL,  // Level（多继承次表 3）
    0x10ef60e78ULL,  // Level（多继承次表 4）
    0x10ebebd30ULL,  // VolumeEntityManager
    0x10ebeba00ULL,  // VolumeEntityManagerClient
    0x10ebf0e18ULL,  // World::WorldPlayerListTracker
};
__attribute__((unused))
static volatile uint64_t gF19DirectMatchVptr = 0;  // 首帧在 BlockSource 指针窗内命中的已知实体 vptr
__attribute__((unused))
static volatile int      gF19DirectMatchIdx = -1; // 命中下标；-1 = 未命中
__attribute__((unused))
static volatile uint64_t gF19DirectMatchObj = 0;  // 命中对象本体指针（直取链一级/二级）
__attribute__((unused))
static volatile int      gF19DirectMatchLevel = 0; // 命中层级：1=x21 窗直取；2=窗内指针再解一层
// 命中对象 +0x00..+0x38 指针窗（首帧只读；供真机沿 Level→ActorManager/Tracker 逐级对账）。
static uint64_t gF19ChainWin[8];
// 生命周期字段环（首 N 判定帧只读）：+0x724 倒计时 int / +0x73C 门控 bool / +0x720 double 态。
static int gF19LifeRingN = 0;
static int gF19LifeCountdown[FH19_RING_N];
static int gF19LifeGating[FH19_RING_N];
static double gF19LifeDouble[FH19_RING_N];
static BOOL                   gP3Slot89Installed = NO;
static BOOL                   gP3StackDumped     = NO;

extern void FHP3Stub(void);
extern void FHSlot91HookEntry(void);

// 手写 asm stub：未命中纯尾调用 br orig（零栈、x30 保持）；命中才 blr orig 并按 R 写 d9–d12。
// 禁写 d8/d13/x19–x28/x29/x30；暂存仅 x16/x17、v16/v17；x0（orig 返回谓词）全程保留。
__asm__(
".text\n"
".globl _FHP3Stub\n"
".align 2\n"
"_FHP3Stub:\n"
"    adrp  x17, _gP3TotalCount@PAGE\n"
"    ldr   x16, [x17, _gP3TotalCount@PAGEOFF]\n"
"    add   x16, x16, #1\n"
"    str   x16, [x17, _gP3TotalCount@PAGEOFF]\n"
"    adrp  x17, _gP3RawLR@PAGE\n"
"    str   x30, [x17, _gP3RawLR@PAGEOFF]\n"
"    adrp  x17, _gP3FilterLR@PAGE\n"
"    ldr   x17, [x17, _gP3FilterLR@PAGEOFF]\n"
"    cmp   x30, x17\n"
"    b.ne  2f\n"
"    stp   x0, x30, [sp, #-16]!\n"
"    adrp  x17, _gP3LastId@PAGE\n"
"    str   x24, [x17, _gP3LastId@PAGEOFF]\n"
"    ldr   x16, [x21]\n"
"    adrp  x17, _gP3LastEntity@PAGE\n"
"    str   x16, [x17, _gP3LastEntity@PAGEOFF]\n"
"    adrp  x17, _gP3HitCount@PAGE\n"
"    ldr   x16, [x17, _gP3HitCount@PAGEOFF]\n"
"    add   x16, x16, #1\n"
"    str   x16, [x17, _gP3HitCount@PAGEOFF]\n"
"    adrp  x16, _gP3Orig@PAGE\n"
"    ldr   x16, [x16, _gP3Orig@PAGEOFF]\n"
"    cbz   x16, 3f\n"
"    blr   x16\n"
"    adrp  x16, _gPadNegXY@PAGE\n"
"    ldr   d9, [x16, _gPadNegXY@PAGEOFF]\n"
"    adrp  x17, _gPadPosXY@PAGE\n"
"    ldr   d10, [x17, _gPadPosXY@PAGEOFF]\n"
"    adrp  x16, _gPadNegZ@PAGE\n"
"    ldr   s11, [x16, _gPadNegZ@PAGEOFF]\n"
"    adrp  x17, _gPadPosZ@PAGE\n"
"    ldr   s12, [x17, _gPadPosZ@PAGEOFF]\n"
"1:  ldp   x0, x30, [sp], #16\n"
"    ret\n"
"3:  ldp   x0, x30, [sp], #16\n"
"    mov   w0, #0\n"
"    ret\n"
"2:  adrp  x16, _gP3Orig@PAGE\n"
"    ldr   x16, [x16, _gP3Orig@PAGEOFF]\n"
"    cbz   x16, 4f\n"
"    br    x16\n"
"4:  mov   w0, #0\n"
"    ret\n"
);

// ─────────────────────────────────────────────────────────────
// P3.12 窄相垫（判定正主）：候选实体 vtable+0x158 现场装 thunk
//
// 事实链（disasm/judge_disasm.txt 全函数扫描，逐条可复核）：
//   .5844–.586C   d9–d12 装载 ±0.3（dup v9.2s / dup v10.2s / fmov s11 / fmov s12）
//   .5904–.5914   每个候选：x0=候选实体 → blr [vtable+0x158]（谓词，w0==0 → .5878 跳过该候选）
//   .5AD8/.5AE0/.5AF0/.5AF8   d9–d12 全函数唯一四处消费（候选盒 ±0.3 → 窄相求交盒）
//   全函数内 d9–d12 无第五处使用（仅 prologue/epilogue 保存恢复）→ 改写它只影响判定，
//   不碰物理 / 渲染 / 鱼线（.56EC 鱼线 clip 走 vtable[0x1A0]，与 d9–d12 无关）。
// 机制：thunk 先调原函数（保留其 w0 谓词语义），仅当返回地址 == .5914（判定站点）时
//   把 d9–d12 改写为 ±0.3·(1+R)；其余任何调用点 100% 纯尾调用原函数（零栈、零行为差异）。
//   R=0 → gPadEnable=0 → 一字不写，与原版逐位一致。
// 红线：不写实体字段；不碰 __TEXT（只写候选类 vtable 槽，位于 __DATA_CONST）。
// ─────────────────────────────────────────────────────────────
#define FH_PAD_SITE_STATIC  0x106FB5914ULL   // .5910 blr 返回点（判定站点）
#define FH_PAD_SLOT_OFF     0x158ULL         // 候选实体 vtable 槽
#define FH_PAD_MAX          8
#define FH_PAD_BASE         0.3f             // 原版窄相垫

uintptr_t        gPadSiteVA = 0;             // 运行期 .5914（安装期写入）
volatile int     gPadEnable = 0;             // R>0 才写垫
float            gPadNeg    = -FH_PAD_BASE;  // -0.3·(1+R)
float            gPadPos    =  FH_PAD_BASE;  // +0.3·(1+R)

#define FH_PAD_DECL(IDX) \
    void *gPadOrig##IDX = NULL; \
    volatile long long gPadHits##IDX = 0; \
    volatile long long gPadRet1_##IDX = 0; \
    volatile long long gPadRet0_##IDX = 0;
FH_PAD_DECL(0) FH_PAD_DECL(1) FH_PAD_DECL(2) FH_PAD_DECL(3)
FH_PAD_DECL(4) FH_PAD_DECL(5) FH_PAD_DECL(6) FH_PAD_DECL(7)

// thunk：暂存仅 x16/x17、v16/v17（调用者保存寄存器，判定函数在 .5910 不依赖它们跨 blr）；
// x0（orig 返回谓词）全程不碰；d9–d12 改写发生在 orig 返回之后，故不被 orig 的 epilogue 还原。
#define FH_PAD_THUNK_ASM(IDX) \
__asm__( \
".text\n" \
".globl _FHPadThunk" #IDX "\n" \
".align 2\n" \
"_FHPadThunk" #IDX ":\n" \
"    adrp  x17, _gPadSiteVA@PAGE\n" \
"    ldr   x17, [x17, _gPadSiteVA@PAGEOFF]\n" \
"    cmp   x30, x17\n" \
"    b.ne  2f\n" \
"    stp   x29, x30, [sp, #-16]!\n" \
"    adrp  x16, _gPadOrig" #IDX "@PAGE\n" \
"    ldr   x16, [x16, _gPadOrig" #IDX "@PAGEOFF]\n" \
"    cbz   x16, 3f\n" \
"    blr   x16\n" \
"    adrp  x17, _gPadHits" #IDX "@PAGE\n" \
"    ldr   x16, [x17, _gPadHits" #IDX "@PAGEOFF]\n" \
"    add   x16, x16, #1\n" \
"    str   x16, [x17, _gPadHits" #IDX "@PAGEOFF]\n" \
"    adrp  x17, _gPadRet1_" #IDX "@PAGE\n" \
"    cbz   w0, 6f\n" \
"    ldr   x16, [x17, _gPadRet1_" #IDX "@PAGEOFF]\n" \
"    add   x16, x16, #1\n" \
"    str   x16, [x17, _gPadRet1_" #IDX "@PAGEOFF]\n" \
"    b     7f\n" \
"6:  adrp  x17, _gPadRet0_" #IDX "@PAGE\n" \
"    ldr   x16, [x17, _gPadRet0_" #IDX "@PAGEOFF]\n" \
"    add   x16, x16, #1\n" \
"    str   x16, [x17, _gPadRet0_" #IDX "@PAGEOFF]\n" \
"7:  adrp  x16, _gPadEnable@PAGE\n" \
"    ldr   w17, [x16, _gPadEnable@PAGEOFF]\n" \
"    cbz   w17, 1f\n" \
"    adrp  x16, _gPadNegXY@PAGE\n" \
"    ldr   d9, [x16, _gPadNegXY@PAGEOFF]\n" \
"    adrp  x17, _gPadPosXY@PAGE\n" \
"    ldr   d10, [x17, _gPadPosXY@PAGEOFF]\n" \
"    adrp  x16, _gPadNegZ@PAGE\n" \
"    ldr   s11, [x16, _gPadNegZ@PAGEOFF]\n" \
"    adrp  x17, _gPadPosZ@PAGE\n" \
"    ldr   s12, [x17, _gPadPosZ@PAGEOFF]\n" \
"1:  ldp   x29, x30, [sp], #16\n" \
"    ret\n" \
"3:  ldp   x29, x30, [sp], #16\n" \
"    mov   w0, #0\n" \
"    ret\n" \
"2:  adrp  x16, _gPadOrig" #IDX "@PAGE\n" \
"    ldr   x16, [x16, _gPadOrig" #IDX "@PAGEOFF]\n" \
"    cbz   x16, 4f\n" \
"    br    x16\n" \
"4:  mov   w0, #0\n" \
"    ret\n" \
);
FH_PAD_THUNK_ASM(0) FH_PAD_THUNK_ASM(1) FH_PAD_THUNK_ASM(2) FH_PAD_THUNK_ASM(3)
FH_PAD_THUNK_ASM(4) FH_PAD_THUNK_ASM(5) FH_PAD_THUNK_ASM(6) FH_PAD_THUNK_ASM(7)

extern void FHPadThunk0(void); extern void FHPadThunk1(void);
extern void FHPadThunk2(void); extern void FHPadThunk3(void);
extern void FHPadThunk4(void); extern void FHPadThunk5(void);
extern void FHPadThunk6(void); extern void FHPadThunk7(void);

static void *const gPadThunks[FH_PAD_MAX] = {
    (void *)&FHPadThunk0, (void *)&FHPadThunk1, (void *)&FHPadThunk2, (void *)&FHPadThunk3,
    (void *)&FHPadThunk4, (void *)&FHPadThunk5, (void *)&FHPadThunk6, (void *)&FHPadThunk7
};
static void **const gPadOrigPtrs[FH_PAD_MAX] = {
    &gPadOrig0, &gPadOrig1, &gPadOrig2, &gPadOrig3,
    &gPadOrig4, &gPadOrig5, &gPadOrig6, &gPadOrig7
};
static volatile long long *const gPadHitsPtrs[FH_PAD_MAX] = {
    &gPadHits0, &gPadHits1, &gPadHits2, &gPadHits3,
    &gPadHits4, &gPadHits5, &gPadHits6, &gPadHits7
};
static volatile long long *const gPadRet1Ptrs[FH_PAD_MAX] = {
    &gPadRet1_0, &gPadRet1_1, &gPadRet1_2, &gPadRet1_3,
    &gPadRet1_4, &gPadRet1_5, &gPadRet1_6, &gPadRet1_7
};
static volatile long long *const gPadRet0Ptrs[FH_PAD_MAX] = {
    &gPadRet0_0, &gPadRet0_1, &gPadRet0_2, &gPadRet0_3,
    &gPadRet0_4, &gPadRet0_5, &gPadRet0_6, &gPadRet0_7
};
static volatile uint64_t  gPadVt[FH_PAD_MAX];
static volatile int       gPadInstalled[FH_PAD_MAX];
static char                gPadClassName[FH_PAD_MAX][56];  // 只读 RTTI 类名快照（嫌疑D 下一轮对账用）
static volatile long long gPadInstallTries = 0;
static volatile long long gPadInstallFail  = 0;
static volatile long long gPadVtOutRange   = 0;   // 候选 vtable 不在 __DATA_CONST
static volatile long long gPadSlotNotText  = 0;   // 槽现值不在 __TEXT
static volatile long long gPadCandSeen     = 0;   // 已检查候选数
// P3.12 判定帧双口径：寄存器 x21（真）与栈槽 +0x1A8（调用方 x21，P3.8–P3.11 误用）
static volatile uint64_t  gF0X21Stack      = 0;
static volatile long long gF0VtOutRange    = 0;   // F0 目标 vtable 不在 __DATA_CONST
static volatile long long gF0ClassGuardTrip= 0;   // P3.14 类身份守卫拦截（非 BlockSource vtable）

static uint64_t FHPackFloatPair(float lo, float hi) {
    uint32_t a = 0, b = 0;
    memcpy(&a, &lo, 4);
    memcpy(&b, &hi, 4);
    return (uint64_t)a | ((uint64_t)b << 32);
}

// R47：统一计算窄相垫（d9–d12）。主 R 路线保留原 0.3*(1+R)；碰撞箱增强 ON 时
// W→X/Z、H→Y（与主 R 取较大值），使“碰撞箱增强”卡片真正扩大实体命中 AABB 判定。
static void FHPadRefresh(void) {
    float R = FHEnabled() ? FHP3Radius() : 0.0f;
    if (!(R >= 0.0f)) R = 0.0f;
    if (R > FH_MAX_RANGE) R = FH_MAX_RANGE;
    float basePad = FH_PAD_BASE * (1.0f + R);   // R=0 → 原版 0.3
    if (!FHEnabled()) basePad = FH_PAD_BASE;
    float padX = basePad, padY = basePad, padZ = basePad;
    if (FHEnabled() && gF0BoxOn) {
        float W = gF0BoxW, H = gF0BoxH;
        if (!(W > FH_PAD_BASE)) W = FH_PAD_BASE;
        if (!(H > FH_PAD_BASE)) H = FH_PAD_BASE;
        if (W > FH_MAX_RANGE) W = FH_MAX_RANGE;
        if (H > FH_MAX_RANGE) H = FH_MAX_RANGE;
        if (W > padX) padX = W;
        if (W > padZ) padZ = W;
        if (H > padY) padY = H;
    }
    float negX = -padX, negY = -padY, posX = padX, posY = padY;
    gPadNegXY = FHPackFloatPair(negX, negY);
    gPadPosXY = FHPackFloatPair(posX, posY);
    gPadNegZ = -padZ;
    gPadPosZ = padZ;
    // 兼容旧日志/状态（X/Z 口径）
    gPadNeg = -padX;
    gPadPos = padX;
    // 未超出原版 ±0.3 时 thunk 一字不写，与原版逐位一致。
    gPadEnable = (padX > FH_PAD_BASE + 1e-4f || padY > FH_PAD_BASE + 1e-4f ||
                  padZ > FH_PAD_BASE + 1e-4f) ? 1 : 0;
}

// 候选类 vtable+0x158 现场装（段归属 → vtable 形状抽查 → vm_protect → 写 → 读回 → 失败回滚）
static void FHPadInstallForVtable(uint64_t vt) {
    // F-10 总开关：禁用时不现场装任何谓词 thunk，候选 vtable 保持原版。
    if (!FHEnabled()) return;
    if (!FHReadablePointer(vt)) return;
    if (!FHAddrInDataConst(vt - (uint64_t)gSlide)) { gPadVtOutRange++; return; }
    for (int i = 0; i < FH_PAD_MAX; i++) {
        if (gPadInstalled[i] && gPadVt[i] == vt) return;
    }
    uint64_t slotRT = vt + FH_PAD_SLOT_OFF;
    uint64_t cur = 0;
    if (!FHSafeReadU64(slotRT, &cur) || cur == 0) return;
    for (int i = 0; i < FH_PAD_MAX; i++) {
        if (gPadInstalled[i] && (uint64_t)(uintptr_t)gPadThunks[i] == cur) return;
    }
    uint64_t origStatic = cur - (uint64_t)gSlide;
    if (!FHAddrInText(origStatic)) { gPadSlotNotText++; return; }
    // vtable 形状抽查：slot0 / slot8 必须是 __TEXT 函数指针（排除"非类表"误装）
    uint64_t s0 = 0, s8 = 0;
    if (!FHSafeReadU64(vt, &s0) || !FHSafeReadU64(vt + 8ULL, &s8)) return;
    if (!FHAddrInText(s0 - (uint64_t)gSlide) || !FHAddrInText(s8 - (uint64_t)gSlide)) return;

    int idx = -1;
    for (int i = 0; i < FH_PAD_MAX; i++) { if (!gPadInstalled[i]) { idx = i; break; } }
    if (idx < 0) return;

    gPadInstallTries++;
    mach_vm_size_t pageSize = (mach_vm_size_t)getpagesize();
    mach_vm_address_t pageAddr = (mach_vm_address_t)(slotRT & ~(uint64_t)(pageSize - 1));
    if (FHSafeVmProtect(pageAddr, pageSize, VM_PROT_READ | VM_PROT_WRITE) != KERN_SUCCESS) {
        gPadInstallFail++;
        return;
    }
    *gPadOrigPtrs[idx] = (void *)(uintptr_t)cur;
    void **slotPtr = (void **)(uintptr_t)slotRT;
    int wrote = FHSafeWritePtr(slotPtr, (void *)gPadThunks[idx]);
    void *rbv = wrote ? *slotPtr : NULL;
    if (wrote && rbv == (void *)gPadThunks[idx]) {
        gPadVt[idx] = vt;
        gPadInstalled[idx] = 1;
        // 只读 RTTI 类名快照（嫌疑D 对账：装到了哪类实体；不写游戏内存）
        gPadClassName[idx][0] = '\0';
        uint64_t tiRaw = 0, npRaw = 0;
        if (FHSafeReadU64(vt - 8ULL, &tiRaw) && !(tiRaw >> 63)) {
            uint64_t ti = 0x100000000ULL + (tiRaw & 0xFFFFFFFFFFFFULL);
            if (FHSafeReadU64(ti + 8ULL, &npRaw) && !(npRaw >> 63)) {
                uint64_t np = 0x100000000ULL + (npRaw & 0xFFFFFFFFFFFFULL);
                FHSafeReadCString(np, gPadClassName[idx], 56);
            }
        }
        if (FHProbeBudgetAllow())
            FHLog(@"✓ 窄相垫 thunk#%d 就绪：vt=0x%llX orig=0x%llX 类=%s（R=%.2f 垫=±%.2f）",
                  idx, (unsigned long long)vt, (unsigned long long)origStatic,
                  gPadClassName[idx][0] ? gPadClassName[idx] : "?",
                  (double)FHP3Radius(), (double)gPadPos);
    } else {
        *gPadOrigPtrs[idx] = NULL;
        if (wrote) FHSafeWritePtr(slotPtr, (void *)(uintptr_t)cur);
        gPadInstallFail++;
    }
}

// F0（宽相 ±1.0 盒）现场装：vtable 必须在 __DATA_CONST（排除栈临时表）、orig 必须在 __TEXT；
// 同一时刻只保留一个活动 hook，vtable 变更时先回滚旧表再装新表（杜绝 orig 串表）。
static void FHF0InstallForVtable(uint64_t vt, uint64_t slotcur) {
    // F-10 总开关：禁用时不装 F0 宽相盒 hook，抓取逻辑不吸附。
    if (!FHEnabled()) return;
    if (vt == 0 || slotcur == 0) return;
    if (!FHAddrInDataConst(vt - (uint64_t)gSlide)) { gF0VtOutRange++; return; }
    // P3.14 类身份守卫：只允许 BlockSource（slide=0x598000 校正后的真判定对象）。
    // 历史死因（P3.8–P3.11）就是装到栈槽 x21 的无关对象上；此守卫把"装错对象"从根上掐死。
    if ((vt - (uint64_t)gSlide) != FH_BLOCKSOURCE_VTABLE_VA) { gF0ClassGuardTrip++; return; }
    if (slotcur == (uint64_t)(uintptr_t)&FHFetchBoxHook2) {
        if (gSlotF0VtableSeen == vt) gSlotF0Installed = 1;
        return;
    }
    uint64_t origStatic = slotcur - (uint64_t)gSlide;
    if (!FHAddrInText(origStatic)) { gSlotF0TryCount = 3; return; }
    // R47 版本锚点：BlockSource+0xF0 必须仍是 fetchEntities 包装 0x1073D5D18；否则不挂（fail-safe）。
    if (origStatic != FH_BLOCKSOURCE_FETCH_ORIG_VA) {
        gF0ClassGuardTrip++;
        if (FHProbeBudgetAllow())
            FHLog(@"F0 跳过：BlockSource+0xF0 原值 0x%llX ≠ 锚点 0x%llX（版本不符）",
                  (unsigned long long)origStatic,
                  (unsigned long long)FH_BLOCKSOURCE_FETCH_ORIG_VA);
        gSlotF0TryCount = 3;
        return;
    }

    mach_vm_size_t pageSize = (mach_vm_size_t)getpagesize();
    if (gSlotF0VtableSeen != 0 && gSlotF0VtableSeen != vt) {
        // vtable 变更：先回滚旧表（旧表仍在 __DATA_CONST，类表不会释放）
        uint64_t oldSlot = gSlotF0VtableSeen + FH_LEVEL_VTABLE_SLOT;
        mach_vm_address_t oldPage = (mach_vm_address_t)(oldSlot & ~(uint64_t)(pageSize - 1));
        if (gSlotF0Orig != NULL &&
            FHSafeVmProtect(oldPage, pageSize, VM_PROT_READ | VM_PROT_WRITE) == KERN_SUCCESS) {
            FHSafeWritePtr((void **)(uintptr_t)oldSlot, (void *)gSlotF0Orig);
        }
        if (FHProbeBudgetAllow())
            FHLog(@"F0：vtable 变更 0x%llX → 0x%llX，旧表已回滚",
                  (unsigned long long)gSlotF0VtableSeen, (unsigned long long)vt);
        gSlotF0Orig = NULL;
        gSlotF0Installed = 0;
        gSlotF0TryCount = 0;
    }
    gSlotF0VtableSeen = vt;
    if (gSlotF0TryCount >= 3) return;
    gSlotF0TryCount++;

    mach_vm_address_t pageAddr =
        (mach_vm_address_t)((vt + FH_LEVEL_VTABLE_SLOT) & ~(uint64_t)(pageSize - 1));
    if (FHSafeVmProtect(pageAddr, pageSize, VM_PROT_READ | VM_PROT_WRITE) != KERN_SUCCESS) return;
    gSlotF0Orig = (void *(*)(void *, void *, void *, int, int))(uintptr_t)slotcur;
    void **slotPtr = (void **)(uintptr_t)(vt + FH_LEVEL_VTABLE_SLOT);
    int wrote = FHSafeWritePtr(slotPtr, (void *)&FHFetchBoxHook2);
    void *rbv = wrote ? *slotPtr : NULL;
    if (wrote && rbv == (void *)&FHFetchBoxHook2) {
        gSlotF0Installed = 1;
        if (FHProbeBudgetAllow())
            FHLog(@"✓ slot0xF0 现场装成功（寄存器口径）：x21=0x%llX vtable=0x%llX orig=0x%llX",
                  (unsigned long long)gF0X21, (unsigned long long)vt, (unsigned long long)origStatic);
    } else {
        gSlotF0Orig = NULL;
        if (wrote) FHSafeWritePtr(slotPtr, (void *)(uintptr_t)slotcur);
    }
}

// R 写入 C 侧对齐对偶全局；R==0 时两个位模式均为 0，旧 stub 走不写 FP 分支（R47 后统一走 packed 垫）。
static void FHP3RefreshRadius(void) {
    float R = FHEnabled() ? FHP3Radius() : 0.0f;
    gP3RadiusNeg = -R;
    gP3RadiusPos = R;
    // F0 宽相盒宽/高：滑杆值（已在 FHCommon 侧夹紧）；OFF 落 0。
    if (FHEnabled()) {
        gF0BoxW = FHGetF0BoxW();
        gF0BoxH = FHGetF0BoxH();
        gF0BoxOn  = FHF0BoxEnabled() ? 1 : 0;
        gHomingOn = FHHomingEnabled() ? 1 : 0;
    } else {
        gF0BoxW = 0.0f;
        gF0BoxH = 0.0f;
        gF0BoxOn = 0;
        gHomingOn = 0;
    }
    FHPadRefresh();
}

// P3.3：短 C 字符串按 8 字节块走 vm_read_overwrite；上限 48 字节，失败返回空串。
static void FHSafeReadCString(uint64_t addr, char *dst, size_t cap) {
    if (!dst || cap == 0) return;
    dst[0] = '\0';
    if (addr < 0x1000ULL) return;

    size_t maxLen = cap - 1;
    if (maxLen > 48) maxLen = 48;
    size_t off = 0;

    while (off < maxLen) {
        char chunk[8] = {0};
        size_t want = maxLen - off < 8 ? maxLen - off : 8;
        vm_size_t sz = 0;
        kern_return_t kr = vm_read_overwrite(mach_task_self(),
                                             (vm_address_t)(addr + off),
                                             want,
                                             (vm_address_t)chunk, &sz);
        if (kr != KERN_SUCCESS || sz != want) break;

        size_t copy = sz < want ? (size_t)sz : want;
        for (size_t i = 0; i < copy; i++) {
            dst[off++] = chunk[i];
            if (chunk[i] == '\0') {
                dst[off - 1] = '\0';
                return;
            }
            if (off == maxLen) break;
        }
        if (copy < 8) break;
    }
    dst[off] = '\0';
}

static void FHClassRecord(const char *name, void *e, int hNotNull) {
    FHClassRec *rec = NULL;
    for (int i = 0; i < FH_CLASS_SLOTS; i++) {
        if (gClassRecs[i].seen && strncmp(gClassRecs[i].name, name ?: "", sizeof(gClassRecs[i].name)) == 0) {
            rec = &gClassRecs[i]; break;
        }
    }
    if (rec == NULL) {
        for (int i = 0; i < FH_CLASS_SLOTS; i++) {
            if (!gClassRecs[i].seen) { rec = &gClassRecs[i]; break; }
        }
        if (rec == NULL) return;
        rec->seen = 1;
        rec->count = 0;
        rec->hNotNull = 0;
        rec->firstE = e;
        strncpy(rec->name, name ?: "?", sizeof(rec->name) - 1);
        rec->name[sizeof(rec->name) - 1] = '\0';
    }
    rec->count++;
    rec->hNotNull += hNotNull ? 1 : 0;
    if (!rec->firstE) rec->firstE = e;
}

// 已知非目标实体名标记（掉落物/画/盔甲架/投射物/载具/钩子自身等）；命中即归 OTHER 不锁。
// 纯只读 strstr 匹配，零字符串分配。
static int FHIsOtherEntityName(const char *name) {
    if (!name) return 0;
    static const char *kOtherTokens[] = {
        "Item", "Arrow", "Painting", "ArmorStand", "Boat", "Minecart", "Tnt",
        "FallingBlock", "ExperienceOrb", "Egg", "Snowball", "EnderPearl",
        "Potion", "FishingHook", "FishingRod", "Fireball", "ShulkerBullet",
        "WitherSkull", "LeashKnot", "Marker", "AreaEffectCloud", "EvocationFangs",
        "EyeOfEnder", "Lightning", "Trident", "ItemStack"
    };
    for (size_t i = 0; i < sizeof(kOtherTokens) / sizeof(kOtherTokens[0]); i++) {
        if (strstr(name, kOtherTokens[i]) != NULL) return 1;
    }
    return 0;
}

// P3.2 候选链只读采样：E=*(x21 槽) → vptr=*E → typeinfo=*(vptr-8) → 名=*(typeinfo+8)；
// H=*(E+0x90) 只记录非空位模式，不解引用 H 指向的数组内部。
// F-14/F-18 实体分类（宽口径）：RTTI typeinfo 直比优先，类名兜底；
//   PLAYER=远端真人（第一优先）；MOB=生物；FB=识别失败 fallback（生物级入池，不丢弃）；
//   OTHER=已知非目标实体（不锁）；LOCAL=自身（始终排除）。纯只读判别，零字符串分配。
static FHTargetClass FHClassifyEntity(uint64_t typeinfo, const char *name) {
    uint64_t slide = (uint64_t)gSlide;
    int tiValid = (typeinfo != 0 && !(typeinfo >> 63));
    // typeinfo 解码一次，复用于本地/远端/生物三类直比；不重复掩码运算。
    uint64_t ti = 0;
    if (tiValid) ti = 0x100000000ULL + (typeinfo & 0xFFFFFFFFFFFFULL);
    int tiLocal = 0, tiRemote = 0, isMob = 0, isItem = 0;
    if (tiValid) {
        if (ti == gPlayerTypeInfoStatic[1] + slide) tiLocal = 1;          // LocalPlayer（自身）
        else if (ti == gPlayerTypeInfoStatic[0] + slide ||
                 ti == gPlayerTypeInfoStatic[2] + slide) tiRemote = 1;    // Player / ServerPlayer
        if (ti == gMobTypeInfoStatic + slide) isMob = 1;
        if (ti == gItemTypeInfoStatic + slide) isItem = 1;                // R47：ItemActor
    }
    int nameLocal = (name && strstr(name, "LocalPlayer") != NULL);
    int namePlayer = (name && strstr(name, "Player") != NULL);
    if (tiLocal || nameLocal) return FH_TGT_LOCAL;
    if (tiRemote || namePlayer) return FH_TGT_PLAYER;

    if (!isMob && name) {
        if (strstr(name, "Mob") || strstr(name, "Monster") ||
            strstr(name, "Animal") || strstr(name, "Creature")) isMob = 1;
    }
    if (isMob) return FH_TGT_MOB;

    // R47：掉落物（ItemActor）作为第三优先目标，供追踪吸附拉近；须在 OTHER 排除之前判定。
    if (!isItem && name && (strstr(name, "ItemActor") || strstr(name, "ItemEntity"))) isItem = 1;
    if (isItem) return FH_TGT_ITEM;

    // 已知非目标实体显式排除；其余识别失败（typeinfo 不可读 / 空名 / 无任何已知标记）
    // 走 fallback 入生物级候选池，避免"玩家有时候吸不上"的漏网丢弃。
    if (FHIsOtherEntityName(name)) return FH_TGT_OTHER;
    return FH_TGT_FB;
}

// R47：单帧候选扫描上限（追踪吸附把宽相盒有界扩到 6 格后，避免大量实体的逐候选 vm_read 拖慢主线程）。
// 128 个候选 × ~15 次 vm_read 在 20tps 预算内；超过后本帧不再采样（仍保留已选最近目标，交原版判定）。
#define FH_F18_SCAN_MAX 128
static void FHSampleCandidateList(uint64_t begin, uint64_t end) {
    // R47：先清旧帧目标快照——即便本帧候选列表校验失败/为空，也绝不让 FHF19Update 读到上一帧的悬挂目标。
    gF18TargetPlayer = NULL;
    gF18TargetDist2 = -1.0f;
    gF18TargetName[0] = '\0';
    gF18TargetMob = NULL;
    gF18MobDist2 = -1.0f;
    gF18MobName[0] = '\0';
    gF18TargetItem = NULL;
    gF18ItemDist2 = -1.0f;
    gF18ItemName[0] = '\0';
    if (!FHReadablePointer(begin) || end < begin || (end - begin) % 8 != 0 ||
        end - begin > 0x100000ULL) {
        return;
    }
    long long scanned = 0;
    long long hNotNull = 0;
    // 循环不变量：钩子位置快照是否可用（帧内不变），提为局部量，避免逐候选读全局。
    const int hookPosOk = gF12HookPosOk;
    for (uint64_t slot = begin; slot < end; slot += 8) {
        if (scanned >= FH_F18_SCAN_MAX) break;
        uint64_t e = 0;
        if (!FHSafeReadU64(slot, &e) || !FHReadablePointer(e)) { gSelCandUnreadable++; continue; }

        uint64_t vptr = 0;
        if (!FHSafeReadU64(e, &vptr) || !FHReadablePointer(vptr)) { gSelCandUnreadable++; continue; }

        uint64_t typeinfo = 0;
        if (!FHSafeReadU64(vptr - 8ULL, &typeinfo) || !FHReadablePointer(typeinfo)) { gSelCandUnreadable++; continue; }

        uint64_t nameAddr = 0;
        if (!FHSafeReadU64(typeinfo + 8ULL, &nameAddr) || nameAddr < 0x1000ULL) { gSelCandUnreadable++; continue; }

        char name[56];
        FHSafeReadCString(nameAddr, name, sizeof(name));

        uint64_t h = 0;
        int hOk = FHSafeReadU64(e + 0x90ULL, &h);
        int hasH = hOk && h != 0;
        scanned++;
        if (hasH) hNotNull++;
        FHClassRecord(name, (void *)(uintptr_t)e, hasH);

        // F-14/F-18 分类（RTTI typeinfo 直比 + 类名兜底）；自身 LocalPlayer 始终排除。
        FHTargetClass tc = FHClassifyEntity(typeinfo, name);
        if (tc == FH_TGT_LOCAL) {
            gSelLocalSeen++;
        } else if (tc == FH_TGT_PLAYER) {
            gSelPlayerSeen++;
            gSelNearestPlayer = (void *)(uintptr_t)e;
            strncpy(gSelPlayerName, name, sizeof(gSelPlayerName) - 1);
            gSelPlayerName[sizeof(gSelPlayerName) - 1] = '\0';
            gEntityPlayerFamily++;
        } else if (tc == FH_TGT_MOB) {
            gSelMobSeen++;
            gSelNearestMob = (void *)(uintptr_t)e;
            strncpy(gSelMobName, name, sizeof(gSelMobName) - 1);
            gSelMobName[sizeof(gSelMobName) - 1] = '\0';
        } else if (tc == FH_TGT_ITEM) {
            gSelItemSeen++;
        } else if (tc == FH_TGT_FB) {
            gSelFallbackSeen++;   // 识别失败 fallback 入池（生物级），计数留痕
        } else {
            gSelOtherSeen++;
        }

        // F-12 ③：最近候选 typeid 候选字（+0x0C 缓存小整数 / +0x18 字）+ RTTI 名快照（只读）
        gF12LastCand = e;
        FHSafeReadU64(e + 0x0CULL, &gF12Cand0C);
        FHSafeReadU64(e + 0x18ULL, &gF12Cand18);
        strncpy(gF12CandName, name, sizeof(gF12CandName) - 1);
        gF12CandName[sizeof(gF12CandName) - 1] = '\0';

        // F-14 预留：最近候选 AABB 快照（actor+0x290 盒指针 → 6 float），供下一轮距离/位置对账
        uint64_t boxp = 0;
        gF12CandBoxOk = 0;
        if (FHSafeReadU64(e + FH_BOX_OFF, &boxp) && FHReadablePointer(boxp)) {
            gF12CandBoxPtr = boxp;
            uint64_t w0 = 0, w1 = 0, w2 = 0;
            if (FHSafeReadU64(boxp, &w0) && FHSafeReadU64(boxp + 8ULL, &w1) &&
                FHSafeReadU64(boxp + 16ULL, &w2)) {
                memcpy(&gF12CandBox[0], &w0, 4); memcpy(&gF12CandBox[1], (char *)&w0 + 4, 4);
                memcpy(&gF12CandBox[2], &w1, 4); memcpy(&gF12CandBox[3], (char *)&w1 + 4, 4);
                memcpy(&gF12CandBox[4], &w2, 4); memcpy(&gF12CandBox[5], (char *)&w2 + 4, 4);
                gF12CandBoxOk = 1;
            }
        }

        // F-18 宽口径：玩家入玩家层（第一优先）；生物/fallback 入生物层；物品入物品层（玩家/生物缺席时兜底）。
        // 盒心 − 钩子位置 的距离² 取最近；位置/盒快照未闭合时退化为列表顺序兜底（d2=-1 留痕）；
        // 不新增循环、不分配。
        int inPool = (tc == FH_TGT_PLAYER || tc == FH_TGT_MOB || tc == FH_TGT_FB || tc == FH_TGT_ITEM);
        if (inPool) {
            float center[3] = {0.0f, 0.0f, 0.0f};
            float d2 = -1.0f;
            int hasDist = 0;
            if (hookPosOk && gF12CandBoxOk) {
                center[0] = 0.5f * (gF12CandBox[0] + gF12CandBox[3]);
                center[1] = 0.5f * (gF12CandBox[1] + gF12CandBox[4]);
                center[2] = 0.5f * (gF12CandBox[2] + gF12CandBox[5]);
                float dx = center[0] - gF12HookPos[0];
                float dy = center[1] - gF12HookPos[1];
                float dz = center[2] - gF12HookPos[2];
                d2 = dx * dx + dy * dy + dz * dz;
                hasDist = 1;
            }
            if (tc == FH_TGT_PLAYER) {
                if (gF18TargetPlayer == NULL || (hasDist && (gF18TargetDist2 < 0.0f || d2 < gF18TargetDist2))) {
                    gF18TargetPlayer = (void *)(uintptr_t)e;
                    strncpy(gF18TargetName, name, sizeof(gF18TargetName) - 1);
                    gF18TargetName[sizeof(gF18TargetName) - 1] = '\0';
                    gF18TargetCenter[0] = center[0];
                    gF18TargetCenter[1] = center[1];
                    gF18TargetCenter[2] = center[2];
                    gF18TargetDist2 = hasDist ? d2 : -1.0f;
                }
            } else if (tc == FH_TGT_ITEM) {
                if (gF18TargetItem == NULL || (hasDist && (gF18ItemDist2 < 0.0f || d2 < gF18ItemDist2))) {
                    gF18TargetItem = (void *)(uintptr_t)e;
                    strncpy(gF18ItemName, name, sizeof(gF18ItemName) - 1);
                    gF18ItemName[sizeof(gF18ItemName) - 1] = '\0';
                    gF18ItemCenter[0] = center[0];
                    gF18ItemCenter[1] = center[1];
                    gF18ItemCenter[2] = center[2];
                    gF18ItemDist2 = hasDist ? d2 : -1.0f;
                }
            } else {
                if (gF18TargetMob == NULL || (hasDist && (gF18MobDist2 < 0.0f || d2 < gF18MobDist2))) {
                    gF18TargetMob = (void *)(uintptr_t)e;
                    strncpy(gF18MobName, name, sizeof(gF18MobName) - 1);
                    gF18MobName[sizeof(gF18MobName) - 1] = '\0';
                    gF18MobCenter[0] = center[0];
                    gF18MobCenter[1] = center[1];
                    gF18MobCenter[2] = center[2];
                    gF18MobDist2 = hasDist ? d2 : -1.0f;
                }
            }
        }
    }
    gEntityScanned += scanned;
    gEntityHNotNull += hNotNull;
}

// F-19 前置：已知实体 vtable 名表 / 运行期 vptr 匹配（只读对账用）。
static const char *FH19KnownVtName(int i) {
    switch (i) {
        case 0: return "ActorManager";
        case 1: return "ActorManagerProxy";
        case 2: return "ClientActorManagerProxy";
        case 3: return "ServerActorManagerProxy";
        case 4: case 5: case 6: case 7: return "Level";
        case 8: return "VolumeEntityManager";
        case 9: return "VolumeEntityManagerClient";
        case 10: return "WorldPlayerListTracker";
        default: return "?";
    }
}
static int FH19MatchKnownVtable(uint64_t vptrRuntime) {
    uint64_t slide = (uint64_t)gSlide;
    for (int i = 0; i < FH19_KNOWN_VT_N; i++) {
        if (vptrRuntime == gF19KnownVtStatic[i] + slide) return i;
    }
    return -1;
}

// F-12/F-13 自采集：首判定帧只读 dump 钩子字段窗 / 容器元素 / 宽相对象指针窗。
// 全程 vm_read_overwrite，不写任何游戏内存；只采集，不改判定、不改速度。
static void FHF12ProbeDump(void *thisActor, uint64_t x21) {
    if (gF12Dumped) return;
    gF12Dumped = 1;
    uint64_t hook = (uint64_t)(uintptr_t)thisActor;

    // ① 钩子字段窗 this+0x6C0 起 16 字
    for (int i = 0; i < FH_F12_WIN_N; i++) {
        uint64_t v = 0;
        gF12HookWinOk[i] = FHSafeReadU64(hook + 0x6C0ULL + (uint64_t)i * 8ULL, &v);
        gF12HookWin[i] = gF12HookWinOk[i] ? v : 0;
    }

    // R47：真实钩子位置锚点 P=*(hook+0x288) 的 P+0 Vec3（非 +0x6F4；后者实测为调参字段）。
    gF12HookPosOk = FHReadHookPos(hook, gF12HookPos);

    // ④ this+0x120 容器：begin/end + 元素[6] 的 vptr→typeinfo→类名
    uint64_t cont = 0;
    if (FHSafeReadU64(hook + 0x120ULL, &cont) && FHReadablePointer(cont)) {
        gF12ContPtr = cont;
        FHSafeReadU64(cont + 0x00, &gF12Begin);
        FHSafeReadU64(cont + 0x08, &gF12End);
        if (FHReadablePointer(gF12Begin) && gF12End > gF12Begin &&
            (gF12End - gF12Begin) / 8ULL >= 7) {
            FHSafeReadU64(gF12Begin + 6 * 8ULL, &gF12Elem6);
            if (FHReadablePointer(gF12Elem6)) {
                uint64_t vptr = 0, tiRaw = 0, npRaw = 0;
                if (FHSafeReadU64(gF12Elem6, &vptr) && FHReadablePointer(vptr) &&
                    FHSafeReadU64(vptr - 8ULL, &tiRaw) && !(tiRaw >> 63) &&
                    FHSafeReadU64(0x100000000ULL + (tiRaw & 0xFFFFFFFFFFFFULL) + 8ULL, &npRaw) &&
                    !(npRaw >> 63)) {
                    FHSafeReadCString(0x100000000ULL + (npRaw & 0xFFFFFFFFFFFFULL),
                                      gF12Elem6Name, sizeof(gF12Elem6Name));
                }
            }
        }
    }

    // ② 宽相对象（x21）+0x00..+0x38 指针窗
    if (FHReadablePointer(x21)) {
        for (int i = 0; i < 8; i++) {
            uint64_t v = 0;
            if (FHSafeReadU64(x21 + (uint64_t)i * 8ULL, &v)) gF12LevelWin[i] = v;
        }
        // 直取通道候选：两级只读对账（首帧 O(8)+O(8·8)，不枚举实体、不分配）。
        // 一级：x21 窗内指针本体即已知 Level/ActorManager/Tracker vtable 实体；
        // 二级：一级未命中时，对窗内指针再解一层 8 槽，沿 BlockSource→Level→Manager/Tracker 链找。
        for (int i = 0; i < 8 && gF19DirectMatchIdx < 0; i++) {
            uint64_t p = gF12LevelWin[i];
            if (!FHReadablePointer(p)) continue;
            uint64_t vp = 0;
            if (FHSafeReadU64(p, &vp) && FHReadablePointer(vp)) {
                int idx = FH19MatchKnownVtable(vp);
                if (idx >= 0) {
                    gF19DirectMatchVptr = vp;
                    gF19DirectMatchIdx = idx;
                    gF19DirectMatchObj = p;
                    gF19DirectMatchLevel = 1;
                }
            }
        }
        for (int i = 0; i < 8 && gF19DirectMatchIdx < 0; i++) {
            uint64_t p = gF12LevelWin[i];
            if (!FHReadablePointer(p)) continue;
            for (int j = 0; j < 8 && gF19DirectMatchIdx < 0; j++) {
                uint64_t q = 0;
                if (!FHSafeReadU64(p + (uint64_t)j * 8ULL, &q) || !FHReadablePointer(q)) continue;
                uint64_t vp = 0;
                if (FHSafeReadU64(q, &vp) && FHReadablePointer(vp)) {
                    int idx = FH19MatchKnownVtable(vp);
                    if (idx >= 0) {
                        gF19DirectMatchVptr = vp;
                        gF19DirectMatchIdx = idx;
                        gF19DirectMatchObj = q;
                        gF19DirectMatchLevel = 2;
                    }
                }
            }
        }
        // 命中对象指针窗快照（+0x00..+0x38）：供真机沿链下一级成员偏移对账。
        if (gF19DirectMatchIdx >= 0 && gF19DirectMatchObj != 0 &&
            FHReadablePointer(gF19DirectMatchObj)) {
            for (int i = 0; i < 8; i++) {
                uint64_t v = 0;
                if (FHSafeReadU64(gF19DirectMatchObj + (uint64_t)i * 8ULL, &v)) gF19ChainWin[i] = v;
            }
        }
    }
}

// F-18 选择策略（只读决策）：玩家层优先；无玩家 → 生物/fallback 层；其次物品层；都无 → OTHER。
static FHTargetClass FHSelectionPolicy(void) {
    if (gF18TargetPlayer != NULL) return FH_TGT_PLAYER;
    if (gF18TargetMob != NULL)    return FH_TGT_MOB;
    if (gF18TargetItem != NULL)   return FH_TGT_ITEM;
    return FH_TGT_OTHER;
}

static const char *FHTargetClassName(FHTargetClass c) {
    switch (c) {
        case FH_TGT_PLAYER: return "玩家";
        case FH_TGT_MOB:    return "生物";
        case FH_TGT_LOCAL:  return "自身";
        case FH_TGT_FB:     return "容错";
        case FH_TGT_ITEM:   return "物品";
        default:            return "其他";
    }
}

static const char *FHLockStateName(int s) {
    switch (s) {
        case FH_LOCK_STRAIGHT: return "直线飞";
        case FH_LOCK_CONVERGE: return "锁向";
        default:               return "空闲";
    }
}

// F-15 锁定时机状态机推进。hasTarget=是否存在候选；dist=候选距离（<0 表示位置未闭合、距离未知）。
// ❓ 每 tick 调用入口与真实距离字段未定位；本函数为可编译骨架，转向生效需待 dump 后接通道。
// 红线：状态切换只记账，不直接改钩子速度/鱼线走向。
__attribute__((unused))
static void FHLockStateUpdate(int hasTarget, float dist) {
    if (!FHEnabled()) { gLockState = FH_LOCK_IDLE; gLockStraightTicks = 0; return; }
    if (!hasTarget) { gLockState = FH_LOCK_IDLE; gLockStraightTicks = 0; return; }
    if (dist >= 0.0f && dist <= FH_NEAR_LOCK_DIST) {
        if (gLockState != FH_LOCK_CONVERGE) gLockNearCount++;
        gLockState = FH_LOCK_CONVERGE;
        gLockStraightTicks = 0;
    } else {
        gLockFarCount++;
        if (gLockState != FH_LOCK_STRAIGHT) {
            gLockState = FH_LOCK_STRAIGHT;
            gLockStraightTicks = 0;
        }
        gLockStraightTicks++;
        if (gLockStraightTicks >= FH_STRAIGHT_TICKS) gLockState = FH_LOCK_CONVERGE;
    }
}

// 三坐标有限性校验（NaN/Inf/超界不写）。
__attribute__((unused))
static int FHFinite3(const float v[3]) {
    for (int i = 0; i < 3; i++) {
        if (!isfinite(v[i])) return 0;
        if (v[i] > 512.0f || v[i] < -512.0f) return 0;
    }
    return 1;
}

// 世界边界 + 有限性校验：三坐标 NaN/Inf 或 |coord| >= FH19_WORLD_BOUND 即判非法。
// 写前同时校验目标盒心与钩子坐标；任一边不过 = 本帧透传，不写内存。
static int FH19CoordValidWorld(const float v[3]) {
    for (int i = 0; i < 3; i++) {
        if (!isfinite(v[i])) return 0;
        if (!(fabsf(v[i]) < FH19_WORLD_BOUND)) return 0;
    }
    return 1;
}

// 本竿 F-19 状态清零（收竿/命中/回收/离竿/开关 OFF 时调用；下一竿从干净状态开始）。
static void FHF19ResetCast(void) {
    gF19State = FH19_IDLE;
    gF19Target = NULL;
    gF19Dist2 = -1.0f;
    gF19TargetName[0] = '\0';
    gF19VerdictTier = FH_TGT_OTHER;
    gF19HookPosOk = 0;
    gF19FaultCount = 0;
    gF19BreakerTripped = 0;
    gF19TargetCenter[0] = gF19TargetCenter[1] = gF19TargetCenter[2] = 0.0f;
    gF19ChaseFrames = 0;
    gF19FrameBreakerTripped = 0;
    gF19InLock = 0;
    gF19WritePhase = 0;
    // homing 本竿态：路线复位、上一帧距离清空；累计帧/重新瞄准/掉头计数跨竿保留。
    gHomingRoute = 0;
    gF19PrevDist2 = -1.0f;
}

// 故障累计并按阈值熔断；返回 1=本竿已禁用 F-19。
static int FHF19BreakerOnFault(void) {
    gF19FaultCount++;
    if (!gF19BreakerTripped && gF19FaultCount > FH19_FAULT_LIMIT) {
        gF19BreakerTripped = 1;
        gF19BreakerCount++;
    }
    return gF19BreakerTripped;
}

// R47 追踪吸附推进（开关B）。hookThis=钩子实体指针（judge 站点 this）。
// 每判定帧由活钩 tick 内的 judge（slot91 站点）调用一次；O(1) 单目标、无循环、无分配。
// 写通道（二进制实证）：P=*(hook+0x288)；写 P+0 位置、P+0x18 速度/位移；不碰 +0x6F4/6F8/6FC、不碰渲染字段。
// 安全闸：目标有效 + 坐标有限/世界内 + 距离≤8格 + 单 tick ≤1.5格 + 写后读回校验/回滚 + 每竿熔断。
static void FHF19Update(void *hookThis) {
    if (!FHEnabled()) {
        gF19On = 0;
        FHF19ResetCast();
        return;
    }
    // 开关B「追踪吸附」关闭：整条 homing 链不干预，清本竿态、走原版判定。
    if (!gHomingOn) {
        gF19On = 0;
        FHF19ResetCast();
        gF19PassiveFrames++;
        return;
    }
    gF19On = 1;
    gF19Frames++;
    gHomingFrames++;

    uint64_t hook = (uint64_t)(uintptr_t)hookThis;
    if (!FHReadablePointer(hook)) { gF19PassiveFrames++; return; }

    // 只读采样环（R47：真实位置 P+0；+0x724/+0x73C 为 4 字节、+0x720 为 8 字节，走非对齐读避免对齐守卫漏采）。
    if (gF19PosRingN < FH19_RING_N) {
        float hp[3] = {0, 0, 0};
        if (FHReadHookPos(hook, hp)) {
            int i = gF19PosRingN;
            memcpy(gF19PosRing[i], hp, sizeof(gF19PosRing[i]));
            gF19PosRingOk[i] = 1;
            gF19PosRingN++;
            uint64_t cd = 0, gate = 0, dbl = 0;
            if (FHReadUnalignedU64(hook + 0x724ULL, &cd) &&
                FHReadUnalignedU64(hook + 0x73CULL, &gate) &&
                FHReadUnalignedU64(hook + 0x720ULL, &dbl)) {
                gF19LifeCountdown[i] = (int)(cd & 0xFFFFFFFFULL);
                gF19LifeGating[i] = (int)(gate & 0xFFULL);
                memcpy(&gF19LifeDouble[i], &dbl, 8);
                gF19LifeRingN = i + 1;
            }
        }
    }

    // 熔断：本竿写校验失败/非法坐标累计超阈值 → 本竿剩余时间不写，交原版判定。
    if (gF19BreakerTripped) {
        gF19PassiveFrames++;
        return;
    }

    // 目标层：玩家（第一优先）→ 生物/fallback → 物品（ItemActor）；各层取最近盒心。
    void *tgt = NULL;
    const float *srcCenter = NULL;
    const char *srcName = NULL;
    FHTargetClass tierClass = FH_TGT_OTHER;
    if (gF18TargetPlayer != NULL) {
        tgt = (void *)(uintptr_t)gF18TargetPlayer; srcCenter = gF18TargetCenter; srcName = gF18TargetName;
        tierClass = FH_TGT_PLAYER;
    } else if (gF18TargetMob != NULL) {
        tgt = (void *)(uintptr_t)gF18TargetMob; srcCenter = gF18MobCenter; srcName = gF18MobName;
        tierClass = FH_TGT_MOB;
    } else if (gF18TargetItem != NULL) {
        tgt = (void *)(uintptr_t)gF18TargetItem; srcCenter = gF18ItemCenter; srcName = gF18ItemName;
        tierClass = FH_TGT_ITEM;
    }
    // 闸② 目标存活：vptr/typeinfo 可读才采用；失效/悬挂指针不当目标。
    if (tgt != NULL) {
        uint64_t vp = 0, ti = 0;
        if (!FHSafeReadU64((uint64_t)(uintptr_t)tgt, &vp) || !FHReadablePointer(vp) ||
            !FHSafeReadU64(vp - 8ULL, &ti) || !FHReadablePointer(ti)) {
            tgt = NULL;
        }
    }
    gF19Target = tgt;
    if (gF19Target == NULL || srcCenter == NULL) {
        // 无目标 = 零干预：清状态走原版，不写任何内存。
        FHF19ResetCast();
        gF19WriteSkipNoTgt++;
        gF19PassiveFrames++;
        return;
    }
    memcpy(gF19TargetCenter, srcCenter, sizeof(gF19TargetCenter));
    strncpy(gF19TargetName, srcName ?: "?", sizeof(gF19TargetName) - 1);
    gF19TargetName[sizeof(gF19TargetName) - 1] = '\0';
    gF19VerdictTier = tierClass;
    gHomingReaims++;  // 每判定帧重新瞄准最近目标

    // 闸③ 真实钩子状态可读（P=*(hook+0x288)；位置 P+0、速度 P+0x18）；目标盒心/钩子坐标做有限性+世界边界校验。
    // 注：judge 仅在活钩 tick(F 0x106FB64A8→0x106FB681C) 内被调用，不再使用错误的 +0x71C 门槛。
    float hookVel[3] = {0.0f, 0.0f, 0.0f};
    gF19HookPosOk = FHReadHookState(hook, gF19HookPos, hookVel);
    if (!gF19HookPosOk) {
        gF19SrcRangeFail++;
        gF19PassiveFrames++;
        return;
    }
    int hookWorld = FH19CoordValidWorld(gF19HookPos);
    int tgtWorld  = FH19CoordValidWorld(gF19TargetCenter);
    if (!tgtWorld || !hookWorld) {
        gF19SrcRangeFail++;
        gF19WriteSkipBadCoord++;
        FHF19BreakerOnFault();
        gF19PassiveFrames++;
        return;
    }
    uint64_t p = 0;
    if (!FHSafeReadU64(hook + FH_HOOK_POS_PTR_OFF, &p) || !FHReadablePointer(p)) {
        gF19SrcRangeFail++;
        gF19PassiveFrames++;
        return;
    }
    // 写前防护：P 必须不在主程序只读镜像（__TEXT/__DATA_CONST），避免向只读页 memcpy 导致崩溃。
    {
        uint64_t pVA = p - (uint64_t)gSlide;
        if (pVA >= FH_TEXT_VMADDR && pVA < FH_DCONST_VMADDR + FH_DCONST_VMSIZE) {
            gF19SrcRangeFail++;
            gF19PassiveFrames++;
            return;
        }
    }

    float dx = gF19TargetCenter[0] - gF19HookPos[0];
    float dy = gF19TargetCenter[1] - gF19HookPos[1];
    float dz = gF19TargetCenter[2] - gF19HookPos[2];
    float d2 = dx * dx + dy * dy + dz * dz;
    float d = sqrtf(d2);
    if (!isfinite(d)) {
        FHF19BreakerOnFault();
        gF19PassiveFrames++;
        return;
    }
    // 钩子中心/距离快照（状态卡/取证字段）。
    memcpy(gF19HookCenter, gF19HookPos, sizeof(gF19HookCenter));
    gF19Dist2 = d2;
    // 掉头检测：上一帧在近距带内、本帧距离反而变大 → 记越过；下一帧继续朝当前目标收敛。
    if (gF19PrevDist2 >= 0.0f && gF19Dist2 > gF19PrevDist2 && gF19PrevDist2 <= FH19_TURN_BAND_D2) {
        gHomingTurnarounds++;
    }
    gF19PrevDist2 = gF19Dist2;
    int inLock = (d <= FH19_LOCK_RADIUS);
    gF19InLock = inLock;

    // 进入停写半径：状态置锁定，不再写内存；交原版窄相判定自然触发收竿/命中，避免抖动/过冲。
    if (d <= FH_HOMING_STOP_DIST) {
        if (gF19State != FH19_LOCKED) gF19LockCount++;
        gF19State = FH19_LOCKED;
        gF19ChaseFrames = 0;
        gF19PassiveFrames++;
        return;
    }
    if (inLock) {
        if (gF19State != FH19_LOCKED) gF19LockCount++;
        gF19ChaseFrames = 0;
    } else {
        gF19State = FH19_TRACK;
        gF19ChaseFrames++;
    }
    gF19FrameBreakerTripped = 0;

    // 最大吸附距离：超过 8 格不写（避免隔墙/远距离强制拉扯；宽相查询盒本身只扩到 6 格）。
    if (d > FH_HOMING_MAX_RANGE) {
        gHomingWriteSkips++;
        gF19PassiveFrames++;
        return;
    }

    // 限步朝目标盒心推进：每 tick ≤1.5 格，接近时按剩余距离收敛到 stop 半径，不过冲/不振荡。
    float remaining = d - FH_HOMING_STOP_DIST;
    if (remaining < 0.0f) remaining = 0.0f;
    float stepLen = (remaining > FH_HOMING_MAX_STEP) ? FH_HOMING_MAX_STEP : remaining;
    if (!(stepLen > 1e-4f)) {
        gF19PassiveFrames++;
        return;
    }
    if (remaining > FH_HOMING_MAX_STEP) gF19ClampCount++;
    float inv = 1.0f / d;
    float step[3] = { dx * inv * stepLen, dy * inv * stepLen, dz * inv * stepLen };
    float newPos[3] = { gF19HookPos[0] + step[0], gF19HookPos[1] + step[1], gF19HookPos[2] + step[2] };
    if (!FH19CoordValidWorld(newPos)) {
        FHF19BreakerOnFault();
        gF19PassiveFrames++;
        return;
    }

    // 写 P+0（位置）与 P+0x18（速度/位移）：与 judge 扫掠段、物理速度、引擎同步同源。
    // 写前快照 → 写 → 读回校验 → 不一致立即回滚并熔断；绝不写 +0x6F4/6F8/6FC、命中/收竿/渲染字段。
    float oldPos[3] = {gF19HookPos[0], gF19HookPos[1], gF19HookPos[2]};
    float oldVel[3] = {hookVel[0], hookVel[1], hookVel[2]};
    float newVel[3] = {step[0], step[1], step[2]};
    char *pb = (char *)(uintptr_t)p;
    memcpy(pb, newPos, sizeof(newPos));
    memcpy(pb + FH_HOOK_VEL_OFF, newVel, sizeof(newVel));

    float rbPos[3] = {0, 0, 0}, rbVel[3] = {0, 0, 0};
    int rbOk = FHReadHookState(hook, rbPos, rbVel);
    int match = rbOk &&
                fabsf(rbPos[0] - newPos[0]) < 1e-3f &&
                fabsf(rbPos[1] - newPos[1]) < 1e-3f &&
                fabsf(rbPos[2] - newPos[2]) < 1e-3f &&
                fabsf(rbVel[0] - newVel[0]) < 1e-3f &&
                fabsf(rbVel[1] - newVel[1]) < 1e-3f &&
                fabsf(rbVel[2] - newVel[2]) < 1e-3f;
    if (match) {
        gF19WriteCount++;
        gHomingWrites++;
        gHomingRoute = 2;
        memcpy(gF19HookPos, rbPos, sizeof(gF19HookPos));
        memcpy(gF19HookCenter, rbPos, sizeof(gF19HookCenter));
    } else {
        // 读回不一致：立即回滚上一帧位置/速度，绝不留脏数据；计入故障并走熔断。
        memcpy(pb, oldPos, sizeof(oldPos));
        memcpy(pb + FH_HOOK_VEL_OFF, oldVel, sizeof(oldVel));
        gF19WriteRbFail++;
        gHomingRbFails++;
        FHF19BreakerOnFault();
    }
}

// 接入点 B（每 tick 推进入口）预留 C 侧入口：真机从 FishingHook vtable 槽簇映射出 tick 槽
// （周期性触发、LR 回溯到 F 0x106FB64A8）后，thunk 序言采集 this/LR、尾调 orig，再调本函数；
// 未闭合前 gF19TickSlotOff=0，不安装任何槽。当前仅 judge 站点经 FHF19Update 记账推进。
__attribute__((unused))
static void FHF19TickEntry(void *hookThis) {
    CalenorPerfSubsysBegin(CalenorPerfSubsysHook); // DeepDiag：鱼钩判定子系统预算
    CalenorPerfNoteFishhook(); // DeepDiag：鱼钩判定计数
    FHF19Update(hookThis);
    CalenorPerfSubsysEnd(CalenorPerfSubsysHook);
}

// slot89 最近一次原始 LR 走现有去重表归一记录；采样为区间最近值，非逐次全量。
static void FHP3ConsumeStubLR(void *this) {
    uint64_t raw = gP3RawLR;
    if (raw != 0) {
        FHProbeRecordLR(2, FHProbeStaticLR(raw), "S89", this);
    }
}

// P3.3：仅首个判定触发一次，逐 8 字节 dump entry_sp±0x40，供核对 begin/end 实际偏移。
// 每格均经 vm_read_overwrite；失败只记 fail，不回溯、不补解引用。
// P3.4：1200 字符单行拆 4 条短行（头行 entry_sp/slide + 3 条槽值行，每行 ≤200 字符），
// 规避日志查看卡 120 字符/行截断把单条 dump 砍掉大半的问题；行间无顺序依赖，丢了某行不影响其余行判读。
static void FHDumpJudgeStack(uint64_t entrySp) {
    if (gP3StackDumped) return;
    gP3StackDumped = YES;

    char line[240];
    FHLog(@"P3.4 首判栈诊断 entry_sp=0x%llX slide=0x%llX（下接②③④行）",
          (unsigned long long)entrySp, (unsigned long long)gSlide);

    // 17 格按 6/6/5 分 3 行；每格最长约 28 字符，6 格 ≈168 + 前缀 < 200
    // delta 顺序与 P3.3 一致：-0x40…-0x8、0、+0x8…+0x40
    static const int kDeltas[17] = {
        -0x40, -0x38, -0x30, -0x28, -0x20, -0x18, -0x10, -0x08,
        0x00,
        0x08, 0x10, 0x18, 0x20, 0x28, 0x30, 0x38, 0x40
    };
    int idx = 0;
    for (int part = 0; part < 3; part++) {
        size_t off = 0;
        int n = snprintf(line + off, sizeof(line) - off, "P3.4 栈诊断%s：",
                         part == 0 ? "②" : (part == 1 ? "③" : "④"));
        if (n > 0 && (size_t)n < sizeof(line) - off) off += (size_t)n;
        int cells = (part < 2) ? 6 : 5;
        for (int k = 0; k < cells && idx < 17; k++, idx++) {
            int delta = kDeltas[idx];
            uint64_t addr = entrySp + (uint64_t)(int64_t)delta;
            uint64_t val = 0;
            int ok = FHSafeReadU64(addr, &val);
            const char *sign = delta < 0 ? "-" : "+";
            uint64_t absDelta = delta < 0 ? (uint64_t)(-(int64_t)delta) : (uint64_t)delta;
            n = snprintf(line + off, sizeof(line) - off,
                         " [%s0x%X]=0x%llX/%s",
                         sign, (unsigned int)absDelta,
                         (unsigned long long)val, ok ? "ok" : "fail");
            if (n > 0 && (size_t)n < sizeof(line) - off) off += (size_t)n;
        }
        FHLog(@"%s", line);
    }
}

// ─────────────────────────────────────────────────────────────
// slot 91 替代函数：纯透传 + 入口 LR 探针 + 退出置配对标志
// ─────────────────────────────────────────────────────────────

__attribute__((noinline, used))
static void *FHSlot91HookImpl(void *this, uint64_t rawLR, uint64_t entrySp, uint64_t x21Reg) {
    // F-10 总开关 OFF：防御性透传——不计数、不采样、不现场装，直接尾调 orig。
    // （正常路径 OFF 时槽位已被 FHTeardownAll 还原，本闸双保险。）
    if (!FHEnabled()) {
        if (gSlot91Orig != NULL) return gSlot91Orig(this);
        return NULL;
    }
    // rawLR / entrySp 由 _FHSlot91HookEntry 在函数序言之前采集（PROBE_P32 A1）；
    // begin/end 只能从 entry_sp+0x18/+0x20 读，禁止在本 helper 里读当前 sp。
    gSlot91LastThis = this;   // P3.9：供 FHFetchBoxHook 兜底判别（x1 == 鱼钩 this）

    // 配对缺失：上一次 slot91 退出后，直到本次 slot91 入口都没等到首个 d60。
    if (gProbePending) {
        gPairMissingCount++;
        if (FHProbeBudgetAllow()) {
            if (gPairMissingCount <= 10) {
                FHLog(@"配对缺失 S91#%lld this=%p 线程=%p（slot91 退出后未等到首个 d60 还原槽）",
                      gPendingSeq, this, FHProbeThreadId());
            } else if (gPairMissingCount % 100 == 0) {
                FHLog(@"配对缺失累计 %lld 次", gPairMissingCount);
            }
        }
        gProbePending = 0;
    }

    // LR 校验归一（rawLR 已在函数第一条语句取得）
    uint64_t lrVA = FHProbeStaticLR(rawLR);
    FHProbeRecordLR(0, lrVA, "S91", this);
    FHP3ConsumeStubLR(this);

    int judgeSite = (lrVA == FH_JUDGE_LR_STATIC);
    if (lrVA == FH_SITE5914_LR_STATIC) {
        gSite5914Count++;
    }

    long long p3Cands = 0;
    long long p3Hits = gP3HitCount;
    uint64_t begin = 0, end = 0;
    if (judgeSite) {
        FHDumpJudgeStack(entrySp);
        // P3.4：原始值先行记录（读失败记 0，与 dump 行的 ok/fail 互证），校验放行才计候选
        gP3JudgSeq++;
        gP3LastEntrySp = entrySp;
        int rb = FHSafeReadU64(entrySp + 0x18ULL, &begin);
        int re = FHSafeReadU64(entrySp + 0x20ULL, &end);
        gP3LastBeginRaw = rb ? begin : 0;
        gP3LastEndRaw   = re ? end : 0;
        // R34：F-18 最近目标必须用本帧钩子坐标（旧代码只首帧采样，钩子飞走后距离全错）。
        gF12HookPosOk = FHReadHookPos((uint64_t)(uintptr_t)this, gF12HookPos);
        if (rb && re &&
            end >= begin && (end - begin) % 8ULL == 0 &&
            end - begin <= 0x100000ULL) {
            p3Cands = (long long)((end - begin) / 8ULL);
            FHSampleCandidateList(begin, end);
        }
        gP3LastCands = p3Cands;
        gP3CandidateSum += p3Cands;
        // F-12/F-13 只读自采集：首判定帧 dump 一次钩子字段窗/容器元素/宽相对象指针窗
        FHF12ProbeDump(this, x21Reg);
        // F-16 全向搜索：每判定帧计一次全向枚举 tick；缓存半径 gP3RadiusPos（OFF/R=0 已由
        // FHP3RefreshRadius 落 0），避免帧内重复 atomic 读 FHEnabled()+FHP3Radius()。
        gOmniSearchOn = (gP3RadiusPos > 0.0f) ? 1 : 0;
        gOmniTicks++;
        // F-18/F-19：判定帧推进强制吸附（R32 暴力路径：帧级 snap 到目标盒心；仅写三处位置 float）。
        FHF19Update(this);
    }
    // ── P3.12 判定帧上下文（寄存器口径）+ F0 现场装 + 窄相垫现场装 ──
    // P3.12 修正：entry_sp+0x1A8 是 prologue `stp x22,x21,[sp,#0x1A0]` 保存的【调用方 x21】，
    //   全函数内该槽再无写入（judge_disasm 全部 sp/x29 基址 store 扫描确认）→ P3.8–P3.11 三轮
    //   把 F0 hook 装在了无关对象上（"已挂✓ 但总=0"由此而来）。.5818 时刻 x21 仍是 .56B0 的值
    //   （.56B0–.5818 区间内 x21 无其他写点），故改用 asm 入口采集的寄存器值。
    // 帧自检：帧[+0x1B0]（prologue stp x20,x19 的 x20）应 == slot91 的 this——注意它验的是调用方 x20，
    //   只能证明帧基址对，不能证明 x21 口径（历史误判点）。
    if (judgeSite) {
        uint64_t x21dbg = x21Reg, vtdbg = 0, slotcur = 0, x20frame = 0, x21stack = 0;
        int frameOK = (FHSafeReadU64(entrySp + 0x1B0ULL, &x20frame) &&
                       x20frame == (uint64_t)(uintptr_t)this);
        if (frameOK) gFrameSelfOK++; else gFrameSelfBad++;
        FHSafeReadU64(entrySp + 0x1A8ULL, &x21stack);
        gF0X21Stack = x21stack;
        if (FHReadablePointer(x21dbg) &&
            FHSafeReadU64(x21dbg, &vtdbg) && FHReadablePointer(vtdbg)) {
            gF0X21 = x21dbg;
            gF0X21Vtable = vtdbg;
            if (gF0X21Last != 0 && x21dbg != (uint64_t)gF0X21Last) gF0X21Changes++;
            gF0X21Last = x21dbg;
            if (gF0VtLast != 0 && vtdbg != (uint64_t)gF0VtLast) gF0VtChanges++;
            gF0VtLast = vtdbg;
            if (FHSafeReadU64(vtdbg + FH_LEVEL_VTABLE_SLOT, &slotcur) && slotcur)
                gF0SlotCur = slotcur;
            if (gScanMode) {
                // 扫描装：vtable 变更即重置全槽重试预算
                if (vtdbg != gScanVtSeen) {
                    if (gScanVtSeen != 0 && FHProbeBudgetAllow())
                        FHLog(@"F0 扫描：vtable 变更 0x%llX → 0x%llX，扫描槽重置",
                              (unsigned long long)gScanVtSeen, (unsigned long long)vtdbg);
                    gScanVtSeen = vtdbg;
                    for (int i = 0; i < 6; i++) gScanInstalled[i] = 0;
                }
                for (int i = 0; i < 6; i++) {
                    if (gScanInstalled[i]) continue;
                    uint64_t slotRT = vtdbg + gScanSlots[i];
                    uint64_t cur = 0;
                    if (!FHSafeReadU64(slotRT, &cur) || !FHReadablePointer(cur) ||
                        cur == (uint64_t)(uintptr_t)gScanThunks[i])
                        continue;
                    uint64_t origStatic = cur - (uint64_t)gSlide;
                    if (!FHAddrInText(origStatic)) continue;
                    mach_vm_size_t pageSize = (mach_vm_size_t)getpagesize();
                    mach_vm_address_t pageAddr =
                        (mach_vm_address_t)(slotRT & ~(uint64_t)(pageSize - 1));
                    kern_return_t kr = FHSafeVmProtect(pageAddr, pageSize,
                                                       VM_PROT_READ | VM_PROT_WRITE);
                    if (kr != KERN_SUCCESS) continue;
                    *gScanOrigPtrs[i] = (void *)(uintptr_t)cur;
                    int wrote = FHSafeWritePtr((void **)(uintptr_t)slotRT,
                                               (void *)gScanThunks[i]);
                    void *rbv = wrote ? *(void **)(uintptr_t)slotRT : NULL;
                    if (wrote && rbv == (void *)gScanThunks[i]) {
                        gScanInstalled[i] = 1;
                        if (FHProbeBudgetAllow())
                            FHLog(@"✓ 扫描槽 +%llX 计数 thunk 就绪（orig=0x%llX）",
                                  (unsigned long long)gScanSlots[i],
                                  (unsigned long long)origStatic);
                    } else {
                        *gScanOrigPtrs[i] = NULL;
                        if (wrote) FHSafeWritePtr((void **)(uintptr_t)slotRT, (void *)cur);
                    }
                }
            } else if (gF0Enable) {
                // 非扫描模式：F0 现场装（__DATA_CONST 守卫 + BlockSource 类守卫 + 单活动 hook + 换表先回滚）
                FHF0InstallForVtable(vtdbg, slotcur);
            }
        }
        // 窄相垫现场装：逐候选把 vtable+0x158 换成 thunk（仅判定站点写 d9–d12，其余纯尾调用）
        // 复用本帧前面已读过的 begin/end，不再对 entrySp+0x18/+0x20 重复发起 vm_read
        if (gPadSiteVA != 0 && gPadInstallEnable && begin != 0 && end >= begin &&
            (end - begin) % 8ULL == 0 && (end - begin) <= 0x100000ULL) {
            for (uint64_t s = begin; s < end; s += 8) {
                uint64_t cand = 0, vp = 0;
                if (!FHSafeReadU64(s, &cand) || !FHReadablePointer(cand)) continue;
                if (!FHSafeReadU64(cand, &vp) || !FHReadablePointer(vp)) continue;
                gPadCandSeen++;
                FHPadInstallForVtable(vp);
            }
        }
    }
    gP3LastHitSnapshot = p3Hits;

    if (judgeSite && FHProbeBudgetAllow() &&
        (gP3JudgSeq <= 20 || gP3JudgSeq % 100 == 0)) {
        FHLog(@"判定#%lld 候选(真值)=%lld slot89总=%lld 命中累计=%lld S91LR=.5914=%lld(口径见⑤m复核) R=%.2f 上候选实体=%p id=%llu",
              gP3JudgSeq, p3Cands, (long long)gP3TotalCount, p3Hits,
              (long long)gSite5914Count, (double)gP3RadiusPos,
              (void *)gP3LastEntity, (unsigned long long)gP3LastId);
    }

    int n = ++gHookCallCount;
    if (n == 1) {
        if (FHProbeBudgetAllow()) {
            FHLog(@"★ slot91 hook 被调用（第 1 次），this=%p 线程=%p", this, FHProbeThreadId());
        }
    } else if (n == 100 || n == 1000 || n == 10000) {
        if (FHProbeBudgetAllow()) FHLog(@"slot91 hook 累计调用 %d 次", n);
    }

    void *ret = NULL;
    if (gSlot91Orig != NULL) {
        ret = gSlot91Orig(this);
    } else {
        FHLog(@"✗ slot91 原函数指针为 NULL，返回 NULL");
    }

    // ── P3.7 B2 射程式：slot91 返回体 = fetchEntities 实参（.5830/.5D54/.5D8C 三处消费）──
    // 红线约束：只对判定站点（LR=.581C）生效——slot0x2D8 若为通用虚方法，物理/渲染等其他
    // 消费方的调用一律纯透传，保外观/物理零偏差。R=0 时判定站点也纯透传（零写入零换入）。
    if (judgeSite && ret != NULL && ret != this) {
        uint64_t w0 = 0, w1 = 0, w2 = 0;
        int ok = FHSafeReadU64((uint64_t)ret, &w0);
        if (ok) ok = FHSafeReadU64((uint64_t)ret + 8ULL, &w1);
        if (ok) ok = FHSafeReadU64((uint64_t)ret + 16ULL, &w2);
        float f[6] = {0};
        if (ok) {
            memcpy(&f[0], &w0, 4);  memcpy(&f[1], (char *)&w0 + 4, 4);   // min.x min.y
            memcpy(&f[2], &w1, 4);  memcpy(&f[3], (char *)&w1 + 4, 4);   // min.z max.x
            memcpy(&f[4], &w2, 4);  memcpy(&f[5], (char *)&w2 + 4, 4);   // max.y max.z
        }
        int shape = ok && FHBoxPlausible(f);
        long long fpSeq = ++gS91FpSeq;
        long long delta = (long long)((char *)ret - (char *)this);
        if (FHProbeBudgetAllow() && (fpSeq <= 5 || fpSeq % 200 == 0)) {
            FHLog(@"指纹#%lld ret=%p delta=%lld 盒=[%.2f,%.2f,%.2f]-[%.2f,%.2f,%.2f] 形状=%d R=%.2f 武装=%d",
                  fpSeq, ret, delta,
                  f[0], f[1], f[2], f[3], f[4], f[5],
                  shape, (double)gP3RadiusPos, gFetchSwapArmed);
        }
        if (shape) {
            if (delta == gFetchLastDelta) {
                if (gFetchShapeRun < 5) gFetchShapeRun++;
                if (gFetchShapeRun >= 5 && !gFetchSwapArmed) {
                    gFetchSwapArmed = 1;
                    if (FHProbeBudgetAllow())
                        FHLog(@"守卫：指纹连续 5 次成立（delta=%lld 稳定），换入武装", delta);
                }
            } else {
                if (gFetchSwapArmed) {
                    gFetchSwapArmed = 0;
                    gFetchGuardTrip++;
                    if (FHProbeBudgetAllow())
                        FHLog(@"守卫：delta 变化 %lld→%lld，换入解除（累计 %lld 次）",
                              gFetchLastDelta, delta, gFetchGuardTrip);
                }
                gFetchShapeRun = 1;
                gFetchLastDelta = delta;
            }
        } else {
            if (gFetchSwapArmed) {
                gFetchSwapArmed = 0;
                gFetchGuardTrip++;
                if (FHProbeBudgetAllow())
                    FHLog(@"守卫：形状异常（读失败或非盒），换入解除（累计 %lld 次）", gFetchGuardTrip);
            }
            gFetchShapeRun = 0;
            // P3.9a 验尸置顶化：不再写日志流（保新弃旧会把早期行冲出显示区），改为
            // 最新失败快照进状态卡固定行（48 字节 hex+float），跟判定走永远可见。
            long long fails = ++gFetchShapeFail;
            gAutopsyPtr = ret;
            gAutopsySeq = fails;
            for (int i = 0; i < 6; i++) {
                uint64_t w = 0;
                int ok = FHSafeReadU64((uint64_t)ret + (uint64_t)(i * 8), &w);
                gAutopsyOk[i] = ok;
                gAutopsyW[i] = ok ? w : 0xDEADBEEFDEADBEEFULL;
            }
            if (FHProbeBudgetAllow() && (fails == 1 || fails % 50 == 0))
                FHLog(@"指纹失败累计 %lld 次（验尸快照在状态卡验尸行）", fails);
        }
        // 嫌疑C 修复（R32）：slot91 原函数体为 `add x0,x0,#0x120`，返回的是
        // FishingHook 成员容器（begin/end 指针对），不是 6-float AABB；旧模型把返回体
        // 当盒、武装后换入 gFetchBox 静态副本，等于把容器实参换成浮点数组 → 候选链被污染，
        // 正面直抛易落空。本通道永久停用返回体换入：ret 始终为 orig 返回值，纯透传；
        // 上方指纹/武装/验尸计数仅作只读诊断，不再改写任何返回指针。
        (void)gFetchSwapArmed;
    }

    // 退出前置配对标志与序号（进程内标志，不写游戏内存）
    gS91Seq++;
    gPendingSeq = gS91Seq;
    gProbePending = 1;
    return ret;
}

// slot91 入口 asm：序言前同时保存 x30 与 sp，再尾调用 C 实现；entry_sp 不经过 C 帧调整。
__asm__(
".text\n"
".globl _FHSlot91HookEntry\n"
".align 2\n"
"_FHSlot91HookEntry:\n"
"    mov  x1, x30\n"
"    mov  x2, sp\n"
"    mov  x3, x21\n"   // P3.12：.5818 时刻 x21 仍是 .56B0 的值（区间内无其他写点）= .57CC blr 的目标对象
"    b    _FHSlot91HookImpl\n"
);

// ─────────────────────────────────────────────────────────────
// FishingHook vtable+0x2E0（0x106CF9434，mov w0,#0; ret）还原槽替代函数：无条件透传原谓词返回值并记录
// ─────────────────────────────────────────────────────────────

__attribute__((noinline))
static unsigned char FHRestoreD60Hook(void *this) {
    // 第一条语句：在任何 bl / 可能占用 x30 的代码之前取游戏 blr 返回地址
    uint64_t rawLR;
    __asm__ volatile("mov %0, x30" : "=r"(rawLR));

    // F-10 总开关 OFF：防御性透传 orig 谓词，不计数、不配队。
    if (!FHEnabled()) {
        if (gRestoreOrig != NULL) return gRestoreOrig(this);
        return 0;
    }

    gD60CallCount++;

    // LR 校验归一（rawLR 已在函数第一条语句取得）
    uint64_t lrVA = FHProbeStaticLR(rawLR);

    // 先调原函数，透传其返回值（w0 语义不得改变）
    unsigned char ret = 0;
    if (gRestoreOrig != NULL) {
        ret = gRestoreOrig(this);
    } else {
        FHLog(@"✗ d60 原函数指针为 NULL，返回 0 并记日志");
        ret = 0;
    }

    FHProbeRecordLR(1, lrVA, "d60", this);

    // 配对只认 slot91 之后的第一个 d60；其余 d60 仅累计计数
    if (gProbePending) {
        gPairSuccessCount++;
        if (FHProbeBudgetAllow()) {
            if (gPairSuccessCount <= 10) {
                FHLog(@"配对成功 S91#%lld → d60 LR=0x%llX this=%p 线程=%p",
                      gPendingSeq, (unsigned long long)lrVA, this, FHProbeThreadId());
            } else if (gPairSuccessCount % 100 == 0) {
                FHLog(@"配对成功累计 %lld 次", gPairSuccessCount);
            }
        }
        gProbePending = 0;
    }
    return ret;
}

// ─────────────────────────────────────────────────────────────
// 安装
// ─────────────────────────────────────────────────────────────

static BOOL gInstalled = NO;
static NSString *gStatus = @"未安装";

static BOOL FHAddrInDataConst(uint64_t va) {
    return (va >= FH_DCONST_VMADDR) && (va < FH_DCONST_VMADDR + FH_DCONST_VMSIZE);
}

static BOOL FHAddrInText(uint64_t va) {
    return (va >= FH_TEXT_VMADDR) && (va < FH_TEXT_VMADDR + FH_TEXT_VMSIZE);
}

// R47 类身份守卫：FishingHook vtable 必须满足 (vt-slide)==0x10EF0A6E0 且 vtable[-1] 解出的 typeinfo
// == 0x10EF0BD10+slide（RTTI "11FishingHook"）。锚点漂移/装错类时一律跳过，绝不写无关 vtable。
static BOOL FHIsFishingHookVtable(uint64_t vtRuntime) {
    if (vtRuntime == 0) return NO;
    uint64_t vtStatic = vtRuntime - (uint64_t)gSlide;
    if (vtStatic != FH_VTABLE_VA) return NO;
    uint64_t tiRaw = 0;
    if (!FHSafeReadU64(vtRuntime - 8ULL, &tiRaw)) return NO;
    if (tiRaw >> 63) return NO;
    uint64_t ti = 0x100000000ULL + (tiRaw & 0xFFFFFFFFFFFFULL);
    return (ti == FH_VTABLE_TYPEINFO_VA + (uint64_t)gSlide) ? YES : NO;
}

// slot91 安装：原 R0 八步模板，自检/写失败只跳过本槽，不影响 d60。
static BOOL FHInstallSlot91(int64_t slide) {
    // 段归属校验
    uint64_t vtableVA = FH_VTABLE_VA;
    uint64_t slotVA   = vtableVA + FH_SLOT91_OFF;
    if (!FHAddrInDataConst(vtableVA)) {
        FHLog(@"✗ slot91：vtable 不在 __DATA_CONST（VA=0x%llX）",
              (unsigned long long)vtableVA);
        return NO;
    }
    if (!FHAddrInDataConst(slotVA)) {
        FHLog(@"✗ slot91：slot91 不在 __DATA_CONST（VA=0x%llX）",
              (unsigned long long)slotVA);
        return NO;
    }
    uint64_t origVA = FH_SLOT91_ORIG_VA;
    if (!FHAddrInText(origVA)) {
        FHLog(@"✗ slot91：原函数不在 __TEXT（VA=0x%llX）",
              (unsigned long long)origVA);
        return NO;
    }
    if (!FHIsFishingHookVtable(vtableVA + (uint64_t)slide)) {
        FHLog(@"✗ slot91：FishingHook 类身份守卫失败（vtable=0x%llX）—— 跳过不写",
              (unsigned long long)(vtableVA + (uint64_t)slide));
        return NO;
    }
    FHLog(@"✓ slot91 段归属/类身份校验通过：FishingHook vtable/slot91 在 __DATA_CONST，原函数在 __TEXT");

    // 换算运行期地址
    uint64_t slotRT  = slotVA  + (uint64_t)slide;
    uint64_t origRT  = origVA  + (uint64_t)slide;
    FHLog(@"slot91 运行期地址 = 0x%llX", (unsigned long long)slotRT);
    FHLog(@"slot91 原函数运行期地址 = 0x%llX", (unsigned long long)origRT);

    // 读槽当前值（只读）
    void **slotPtr = (void **)(uintptr_t)slotRT;
    void *cur = *(void **)slotPtr;
    FHLog(@"slot91 替换前指针 = %p（期望 0x%llX）", cur, (unsigned long long)origRT);

    // 版本自检：当前值必须等于取证到的原函数；不等就跳过本槽、不写
    if ((uint64_t)(uintptr_t)cur != origRT) {
        FHLog(@"✗ slot91 版本自检不符：实际=%p 期望=0x%llX —— 跳过该槽，不写内存",
              cur, (unsigned long long)origRT);
        return NO;
    }
    FHLog(@"✓ slot91 版本自检通过：当前值 = 取证原函数");

    // vm_protect 放开所在页写权限（带护栏）
    mach_vm_size_t pageSize = (mach_vm_size_t)getpagesize();
    mach_vm_address_t pageAddr = (mach_vm_address_t)(slotRT & ~(uint64_t)(pageSize - 1));
    FHLog(@"slot91 vm_protect 目标页 = 0x%llX size=0x%llX prot=RW(0x3)",
          (unsigned long long)pageAddr, (unsigned long long)pageSize);

    kern_return_t kr = FHSafeVmProtect(pageAddr, pageSize,
                                       VM_PROT_READ | VM_PROT_WRITE);
    FHLog(@"slot91 vm_protect 返回值 = %d（0=成功，1=失败）", (int)kr);
    if (kr != KERN_SUCCESS) {
        FHLog(@"✗ slot91 vm_protect 失败 —— 跳过该槽，不写内存");
        return NO;
    }

    // 写槽位（带护栏）
    gSlot91Orig = (void *(*)(void *))(uintptr_t)origRT;
    gSlot91OrigFrozen = (void *)origRT;   // F-10：固化原值，OFF 卸载时写回
    void *newVal = (void *)(uintptr_t)&FHSlot91HookEntry;
    FHLog(@"slot91 替换后指针 = %p", newVal);

    int wrote = FHSafeWritePtr(slotPtr, newVal);
    if (!wrote) {
        gSlot91Orig = NULL;
        FHLog(@"✗ slot91 写槽位被拦截（页仍不可写）—— 未改动内存，跳过");
        return NO;
    }

    // 读回校验：不一致立即写回原值回滚
    void *rb = *(void **)slotPtr;
    FHLog(@"slot91 读回 = %p（期望 %p）", rb, newVal);
    if (rb != newVal) {
        int rbOk = 0;
        for (int attempt = 1; attempt <= 3; attempt++) {
            if (FHSafeWritePtr(slotPtr, cur)) { rbOk = 1; break; }
        }
        gSlot91Orig = NULL;
        if (rbOk) {
            FHLog(@"✗ slot91 读回校验不一致，已回滚（回滚重试 ≤3 次成功）");
        } else {
            FHLog(@"✗✗ 回滚未成功，槽位可能悬空（slot91，已重试 3 次）");
        }
        return NO;
    }

    FHLog(@"✓ slot91 安装成功（纯透传探针）");
    return YES;
}

// FishingHook vtable+0x2E0 还原槽安装（R47 更正自错的 +0xD60）：与 slot91 同一模板，含 FishingHook 类身份守卫。
static BOOL FHInstallRestoreD60(int64_t slide) {
    // 段归属校验
    uint64_t vtableVA = FH_VTABLE_VA;
    uint64_t slotVA   = vtableVA + FH_RESTORE_SLOT_OFF;
    if (!FHAddrInDataConst(vtableVA)) {
        FHLog(@"✗ d60：vtable 不在 __DATA_CONST（VA=0x%llX）",
              (unsigned long long)vtableVA);
        return NO;
    }
    if (!FHAddrInDataConst(slotVA)) {
        FHLog(@"✗ d60：还原槽不在 __DATA_CONST（VA=0x%llX）",
              (unsigned long long)slotVA);
        return NO;
    }
    uint64_t origVA = FH_RESTORE_ORIG_VA;
    if (!FHAddrInText(origVA)) {
        FHLog(@"✗ d60：原函数不在 __TEXT（VA=0x%llX）",
              (unsigned long long)origVA);
        return NO;
    }
    if (!FHIsFishingHookVtable(vtableVA + (uint64_t)slide)) {
        FHLog(@"✗ d60：FishingHook 类身份守卫失败（vtable=0x%llX）—— 跳过不写",
              (unsigned long long)(vtableVA + (uint64_t)slide));
        return NO;
    }
    FHLog(@"✓ d60 段归属/类身份校验通过：FishingHook vtable/+0x2E0 在 __DATA_CONST，原函数在 __TEXT");

    // 换算运行期地址
    uint64_t slotRT  = slotVA  + (uint64_t)slide;
    uint64_t origRT  = origVA  + (uint64_t)slide;
    FHLog(@"d60 还原槽运行期地址 = 0x%llX", (unsigned long long)slotRT);
    FHLog(@"d60 原函数运行期地址 = 0x%llX", (unsigned long long)origRT);

    // 读槽当前值（只读）
    void **slotPtr = (void **)(uintptr_t)slotRT;
    void *cur = *(void **)slotPtr;
    FHLog(@"d60 替换前指针 = %p（期望 0x%llX）", cur, (unsigned long long)origRT);

    // 版本自检：槽内值必须 == 取证原函数 + slide；不等就跳过本槽、不写
    if ((uint64_t)(uintptr_t)cur != origRT) {
        FHLog(@"✗ d60 版本自检不符：实际=%p 期望=0x%llX —— 跳过该槽，不写内存",
              cur, (unsigned long long)origRT);
        return NO;
    }
    FHLog(@"✓ d60 版本自检通过：当前值 = 取证原函数");

    // vm_protect 放开所在页写权限；与 slot91 通常不同页，单独提权，失败重试一次
    mach_vm_size_t pageSize = (mach_vm_size_t)getpagesize();
    mach_vm_address_t pageAddr = (mach_vm_address_t)(slotRT & ~(uint64_t)(pageSize - 1));
    FHLog(@"d60 vm_protect 目标页 = 0x%llX size=0x%llX prot=RW(0x3)",
          (unsigned long long)pageAddr, (unsigned long long)pageSize);

    kern_return_t kr = FHSafeVmProtect(pageAddr, pageSize,
                                       VM_PROT_READ | VM_PROT_WRITE);
    if (kr != KERN_SUCCESS) {
        FHLog(@"d60 vm_protect 首次失败 kr=%d，重试一次", (int)kr);
        kr = FHSafeVmProtect(pageAddr, pageSize, VM_PROT_READ | VM_PROT_WRITE);
    }
    FHLog(@"d60 vm_protect 返回值 = %d（0=成功，1=失败）", (int)kr);
    if (kr != KERN_SUCCESS) {
        FHLog(@"✗ d60 vm_protect 失败 —— 跳过该槽，不写内存");
        return NO;
    }

    // 写槽位（带护栏）
    gRestoreOrig = (unsigned char (*)(void *))(uintptr_t)origRT;
    gRestoreOrigFrozen = gRestoreOrig;   // F-10：固化原值，OFF 卸载时写回
    void *newVal = (void *)(uintptr_t)&FHRestoreD60Hook;
    FHLog(@"d60 替换后指针 = %p", newVal);

    int wrote = FHSafeWritePtr(slotPtr, newVal);
    if (!wrote) {
        gRestoreOrig = NULL;
        FHLog(@"✗ d60 写槽位被拦截（页仍不可写）—— 未改动内存，跳过");
        return NO;
    }

    // 读回校验：不一致立即写回原值回滚
    void *rb = *(void **)slotPtr;
    FHLog(@"d60 读回 = %p（期望 %p）", rb, newVal);
    if (rb != newVal) {
        int rbOk = 0;
        for (int attempt = 1; attempt <= 3; attempt++) {
            if (FHSafeWritePtr(slotPtr, cur)) { rbOk = 1; break; }
        }
        gRestoreOrig = NULL;
        if (rbOk) {
            FHLog(@"✗ d60 读回校验不一致，已回滚（回滚重试 ≤3 次成功）");
        } else {
            FHLog(@"✗✗ 回滚未成功，槽位可能悬空（d60，已重试 3 次）");
        }
        return NO;
    }

    FHLog(@"✓ d60 还原槽安装成功（纯透传，探针只读）");
    return YES;
}

// slot89（vtable+0x2C8）P3 寄存器路线安装：与 slot91/d60 独立，失败只跳过本槽。
// orig 指针在写槽之前从槽读出并固化（门⑤）；版本自检不符则不写。
static BOOL FHInstallSlot89(int64_t slide) {
    uint64_t slotVA = FH_SLOT89_VA;
    if (!FHAddrInDataConst(slotVA)) {
        FHLog(@"✗ slot89：槽不在 __DATA_CONST（VA=0x%llX）",
              (unsigned long long)slotVA);
        return NO;
    }
    uint64_t origVA = FH_SLOT89_ORIG_VA;
    if (!FHAddrInText(origVA)) {
        FHLog(@"✗ slot89：原函数不在 __TEXT（VA=0x%llX）",
              (unsigned long long)origVA);
        return NO;
    }
    if (!FHIsFishingHookVtable(FH_VTABLE_VA + (uint64_t)slide)) {
        FHLog(@"✗ slot89：FishingHook 类身份守卫失败 —— 跳过不写");
        return NO;
    }
    FHLog(@"✓ slot89 段归属/类身份校验通过：FishingHook 槽在 __DATA_CONST，原函数在 __TEXT");

    uint64_t slotRT = slotVA + (uint64_t)slide;
    uint64_t origRT = origVA + (uint64_t)slide;
    FHLog(@"slot89 运行期地址 = 0x%llX", (unsigned long long)slotRT);
    FHLog(@"slot89 原函数运行期地址 = 0x%llX", (unsigned long long)origRT);

    void **slotPtr = (void **)(uintptr_t)slotRT;
    void *cur = *(void **)slotPtr;
    FHLog(@"slot89 替换前指针 = %p（期望 0x%llX）", cur, (unsigned long long)origRT);

    if ((uint64_t)(uintptr_t)cur != origRT) {
        FHLog(@"✗ slot89 版本自检不符：实际=%p 期望=0x%llX —— 跳过该槽，不写内存",
              cur, (unsigned long long)origRT);
        return NO;
    }
    FHLog(@"✓ slot89 版本自检通过：当前值 = 取证原函数");

    // 补丁前固化 orig 与命中过滤 LR（运行期值，asm 内不再做 slide 加法）
    // frozen 永不置 NULL：回滚残留态退化为透传该原函数（B1）
    gP3OrigFrozen = (void *)origRT;
    gP3Orig = (uintptr_t)origRT;
    gP3FilterLR = (uintptr_t)(FH_FILTER_LR + (uint64_t)slide);

    mach_vm_size_t pageSize = (mach_vm_size_t)getpagesize();
    mach_vm_address_t pageAddr = (mach_vm_address_t)(slotRT & ~(uint64_t)(pageSize - 1));
    FHLog(@"slot89 vm_protect 目标页 = 0x%llX size=0x%llX prot=RW(0x3)",
          (unsigned long long)pageAddr, (unsigned long long)pageSize);

    kern_return_t kr = FHSafeVmProtect(pageAddr, pageSize,
                                       VM_PROT_READ | VM_PROT_WRITE);
    FHLog(@"slot89 vm_protect 返回值 = %d（0=成功，1=失败）", (int)kr);
    if (kr != KERN_SUCCESS) {
        gP3Orig = 0;
        gP3FilterLR = 0;
        FHLog(@"✗ slot89 vm_protect 失败 —— 跳过该槽，不写内存");
        return NO;
    }

    void *newVal = (void *)&FHP3Stub;
    FHLog(@"slot89 替换后指针 = %p", newVal);

    int wrote = FHSafeWritePtr(slotPtr, newVal);
    if (!wrote) {
        gP3Orig = 0;
        gP3FilterLR = 0;
        FHLog(@"✗ slot89 写槽位被拦截（页仍不可写）—— 未改动内存，跳过");
        return NO;
    }

    void *rb = *(void **)slotPtr;
    FHLog(@"slot89 读回 = %p（期望 %p）", rb, newVal);
    if (rb != newVal) {
        int rbOk = 0;
        for (int attempt = 1; attempt <= 3; attempt++) {
            if (FHSafeWritePtr(slotPtr, cur)) { rbOk = 1; break; }
        }
        gP3FilterLR = 0;
        if (rbOk) {
            gP3Orig = 0;
            FHLog(@"✗ slot89 读回校验不一致，已回滚（回滚重试 ≤3 次成功）");
        } else {
            // B1：不清 NULL——槽可能仍指向 stub；退回 frozen 原函数纯透传，R 逻辑停用。
            // 最坏 = 该槽谓词统一返回假（判定少命中），绝不跳地址 0。
            gP3Orig = (uintptr_t)gP3OrigFrozen;
            gP3RadiusNeg = 0.0f;
            gP3RadiusPos = 0.0f;
            FHLog(@"✗✗ 回滚未成功，slot89 可能悬空——stub 已退化为纯透传原函数（R 逻辑停用）");
        }
        return NO;
    }

    gP3Slot89Installed = YES;
    FHLog(@"✓ slot89 安装成功（R=%.2f；未命中纯尾透传，命中才写 d9–d12）",
          (double)gP3RadiusPos);
    return YES;
}

// F-10 卸载：把所有已被本插件改写的 vtable 槽写回固化原值，清安装态。
// 红线：只写 __DATA_CONST 槽指针；不碰 __TEXT、不写实体字段。OFF 后槽位 == 补丁前原值。
static void FHRestoreSlotPtr(uint64_t slotRT, void *orig) {
    if (!orig || slotRT == 0) return;
    mach_vm_size_t pageSize = (mach_vm_size_t)getpagesize();
    mach_vm_address_t pageAddr = (mach_vm_address_t)(slotRT & ~(uint64_t)(pageSize - 1));
    if (FHSafeVmProtect(pageAddr, pageSize, VM_PROT_READ | VM_PROT_WRITE) != KERN_SUCCESS) return;
    FHSafeWritePtr((void **)(uintptr_t)slotRT, orig);
}

static void FHTeardownAll(void) {
    int64_t slide = gSlide;

    // F-10 OFF 无残留：除回滚 vtable 槽位外，同步清零判定/搜索/垫写等运行态标志，
    // 避免关闭后 stale 标志在状态卡或下次 ON 初期被误读。入口仍有 FHEnabled() 双保险。
    gOmniSearchOn = 0;
    gLockState = FH_LOCK_IDLE;
    gLockStraightTicks = 0;
    gPadEnable = 0;
    gF0BoxW = 0.0f;
    gF0BoxH = 0.0f;
    gF0PrevHookOk = 0;

    // slot91（vtable+0x2D8）
    if (gSlot91OrigFrozen) {
        uint64_t slotRT = FH_VTABLE_VA + FH_SLOT91_OFF + (uint64_t)slide;
        void **p = (void **)(uintptr_t)slotRT;
        if (FHReadablePointer((uint64_t)p) && *p == (void *)&FHSlot91HookEntry)
            FHRestoreSlotPtr(slotRT, gSlot91OrigFrozen);
    }
    gSlot91Orig = NULL;

    // d60（R47：FishingHook vtable+0x2E0；旧 +0xD60 实为 LeashKnot 槽，已废弃）
    if (gRestoreOrigFrozen) {
        uint64_t slotRT = FH_VTABLE_VA + FH_RESTORE_SLOT_OFF + (uint64_t)slide;
        void **p = (void **)(uintptr_t)slotRT;
        if (FHReadablePointer((uint64_t)p) && *p == (void *)&FHRestoreD60Hook)
            FHRestoreSlotPtr(slotRT, (void *)gRestoreOrigFrozen);
    }
    gRestoreOrig = NULL;

    // slot89（vtable+0x2C8）
    if (gP3OrigFrozen != NULL) {
        uint64_t slotRT = FH_SLOT89_VA + (uint64_t)slide;
        void **p = (void **)(uintptr_t)slotRT;
        if (FHReadablePointer((uint64_t)p) && *p == (void *)&FHP3Stub)
            FHRestoreSlotPtr(slotRT, (void *)gP3OrigFrozen);
    }
    gP3Orig = 0;
    gP3FilterLR = 0;

    // 窄相垫 thunk（逐候选 vtable+0x158）
    for (int i = 0; i < FH_PAD_MAX; i++) {
        if (!gPadInstalled[i]) continue;
        uint64_t slotRT = gPadVt[i] + FH_PAD_SLOT_OFF;
        void **p = (void **)(uintptr_t)slotRT;
        if (FHReadablePointer((uint64_t)p) && *p == gPadThunks[i])
            FHRestoreSlotPtr(slotRT, *gPadOrigPtrs[i]);
        gPadInstalled[i] = 0;
        gPadVt[i] = 0;
        *gPadOrigPtrs[i] = NULL;
    }

    // F0 宽相盒（BlockSource vtable+0xF0）
    if (gSlotF0VtableSeen != 0 && gSlotF0Orig != NULL) {
        uint64_t slotRT = gSlotF0VtableSeen + FH_LEVEL_VTABLE_SLOT;
        void **p = (void **)(uintptr_t)slotRT;
        if (FHReadablePointer((uint64_t)p) && *p == (void *)&FHFetchBoxHook2)
            FHRestoreSlotPtr(slotRT, (void *)gSlotF0Orig);
        gSlotF0Orig = NULL;
    }
    gSlotF0Installed = 0;
    gSlotF0VtableSeen = 0;

    // 扫描六槽（当前 gScanMode=0 不装；循环兜底，防历史残留）
    for (int i = 0; i < 6; i++) {
        if (!gScanInstalled[i]) continue;
        uint64_t slotRT = gScanVtSeen + gScanSlots[i];
        void **p = (void **)(uintptr_t)slotRT;
        if (FHReadablePointer((uint64_t)p) && *p == gScanThunks[i])
            FHRestoreSlotPtr(slotRT, *gScanOrigPtrs[i]);
        gScanInstalled[i] = 0;
        *gScanOrigPtrs[i] = NULL;
    }
    gScanVtSeen = 0;

    gInstalled = NO;
}

void FHGameHookInstall(void) {
    if (gInstalled) {
        FHLog(@"Install：已安装过，跳过（幂等）");
        return;
    }
    // F-10 总开关 OFF：加载期不安装任何 hook，所有 vtable 槽保持原版，纯透传对照态。
    if (!FHEnabled()) {
        FHLog(@"总开关 OFF：不安装任何 hook（slot91/d60/slot89/垫/F0 均保持原版）");
        gStatus = @"OFF 纯透传（未安装）";
        return;
    }

    FHLog(@"──────── v6-R47-FH-QC：BlockSource F0 宽相盒 + 窄相分轴垫(W/H) + 真实P位置/速度吸附 · 安装开始 ────────");
    FHLog(@"方案：F0=gF0Enable=%d · 窄相垫安装=gPadInstallEnable=%d · BlockSource vtable=0x%llX · FishingHook typeinfo=0x%llX",
          (int)gF0Enable, (int)gPadInstallEnable, (unsigned long long)FH_BLOCKSOURCE_VTABLE_VA,
          (unsigned long long)FH_VTABLE_TYPEINFO_VA);
    FHLog(@"vtable 所在段：__DATA_CONST [0x%llX, 0x%llX) maxprot=RW-(0x3)",
          (unsigned long long)FH_DCONST_VMADDR,
          (unsigned long long)(FH_DCONST_VMADDR + FH_DCONST_VMSIZE));

    // R 对偶全局在安装前刷新（R=0 时 stub 不写任何 FP 寄存器，等同 R0 透传）
    FHP3RefreshRadius();

    // 取主程序 slide（_dyld 接口，纯读，安全）
    int64_t slide = _dyld_get_image_vmaddr_slide(0);
    gSlide = slide;
    // P3.12：判定站点运行期地址（thunk 内 LR 比对用）+ 停用六槽扫描、启用 F0 宽相扩盒通道
    gPadSiteVA = (uintptr_t)(FH_PAD_SITE_STATIC + (uint64_t)slide);
    gScanMode  = 0;
    FHPadRefresh();
    FHLog(@"窄相垫站点 .5914 运行期=0x%llX · R=%.2f · 垫X/Z=%.2f Y=%.2f · 使能=%d",
          (unsigned long long)gPadSiteVA, (double)FHP3Radius(),
          (double)gPadPos, (double)gPadPosZ, gPadEnable);
    FHLog(@"主程序 slide = 0x%llX", (unsigned long long)slide);

    // 三个槽位互相独立：任一自检/安装失败只跳过该槽，不影响其它
    BOOL ok91  = FHInstallSlot91(slide);
    BOOL okD60 = FHInstallRestoreD60(slide);
    BOOL ok89  = FHInstallSlot89(slide);

    gInstalled = ok91 || okD60 || ok89;
    NSMutableArray *parts = [NSMutableArray array];
    if (ok91)  [parts addObject:@"slot91"];
    if (okD60) [parts addObject:@"d60"];
    if (ok89)  [parts addObject:@"slot89(P3)"];
    if (parts.count > 0) {
        gStatus = [NSString stringWithFormat:
                   @"已安装（%@ / slide=0x%llX）",
                   [parts componentsJoinedByString:@" + "], (unsigned long long)slide];
    } else {
        gStatus = @"失败：三个槽位自检/安装均未生效（未写内存）";
    }

    FHLog(@"✓ 安装结束：slot91=%@ d60=%@ slot89=%@",
          ok91 ? @"成功" : @"跳过", okD60 ? @"成功" : @"跳过",
          ok89 ? @"成功" : @"跳过");
    FHLog(@"──────── v5-P3 寄存器路线安装结束 ────────");
}

void FHGameHookRefresh(void) {
    if (!FHEnabled()) {
        // F-10：OFF → 卸载全部已装槽位、垫回原版 ±0.3、R 对偶清零；行为等价原版。
        FHTeardownAll();
        FHP3RefreshRadius();
        FHLog(@"Refresh：总开关 OFF → 已卸载全部 hook、垫回原版，等价原版");
        return;
    }
    FHP3RefreshRadius();
    // ON 且静态槽尚未安装时补装；懒装通道（垫/F0）在判定帧按现行守卫自行恢复。
    if (!gInstalled) {
        FHGameHookInstall();
        FHLog(@"重装完成：安装态=%d · %@", gInstalled ? 1 : 0, gStatus);
    }
    FHLog(@"Refresh：P3 R=%.2f 原R=%.2f 开关=%@",
          (double)gP3RadiusPos, FHRange(), FHEnabled() ? @"开" : @"关");
}

BOOL FHGameHookInstalled(void) { return gInstalled; }

NSString *FHGameHookStatus(void) {
    NSString *prefix = [NSString stringWithFormat:@"开关=%@ · R=%.1f",
                        FHEnabled() ? @"开" : @"关", (double)FHP3Radius()];
    if (gInstalled) {
        return [NSString stringWithFormat:
                @"%@ · v6-R47-FH-QC · slot91 调用 %d 次 · d60(+0x2E0) 调用 %lld 次 · 待配对=%d · %@",
                prefix, (int)gHookCallCount, (long long)gD60CallCount,
                gProbePending ? 1 : 0, gStatus];
    }
    return [NSString stringWithFormat:@"%@ · 未安装：%@", prefix, gStatus];
}

// P1.2 日志查看卡只读统计：纯读自有静态变量，不写游戏内存、不调 VM API
NSString *FHGameHookProbeSummary(void) {
    NSMutableString *s = [NSMutableString string];
    [s appendFormat:@"状态：%@ · slide 0x%llX\n",
                     gStatus, (unsigned long long)gSlide];
    // P3.6 置顶：真机实测状态卡 label 高度裁剪会把排在 LR 表之后的内容挤掉——重点数据必须最先出现
    [s appendFormat:@"最近判定：序号=%lld · 候选(真值)=%lld · entry_sp=0x%llX\n",
                    (long long)gP3JudgSeq, (long long)gP3LastCands,
                    (unsigned long long)gP3LastEntrySp];
    [s appendFormat:@"最近判定 +0x18=0x%llX · +0x20=0x%llX（读失败记 0，与 dump ok/fail 互证）\n",
                    (unsigned long long)gP3LastBeginRaw,
                    (unsigned long long)gP3LastEndRaw];
    // ── P3.12 窄相垫（本轮主判读项，置顶防裁剪）──
    {
        [s appendFormat:@"P3.14：开关A碰撞箱=%s · F0=%d · 宽(X/Z)=%.2f · 高(Y)=%.2f · 窄相有效垫X/Z=%.2f Y=%.2f · 宽相垫安装=%d · BlockSource类守卫拦截=%lld\n",
                         gF0BoxOn ? "开" : "关", (int)gF0Enable, (double)gF0BoxW, (double)gF0BoxH,
                         (double)gPadPos, (double)gPadPosZ,
                         (int)gPadInstallEnable, (long long)gF0ClassGuardTrip];
        [s appendFormat:@"  穿体扫掠(真实P位置)：膨胀生效帧=%lld · 位移截断=%lld · 防护态=%s · 吸附查询扩6格帧=%lld\n",
                         (long long)gF0SweepFrames, (long long)gF0SweepGuardTripped,
                         (gF0BoxOn && (gF0BoxW > 0.0f || gF0BoxH > 0.0f)) ? "生效" : "关闭",
                         (long long)gF0HomingQueryBumps];
        long long hits = 0, r1 = 0, r0 = 0;
        int n = 0;
        for (int i = 0; i < FH_PAD_MAX; i++) {
            if (!gPadInstalled[i]) continue;
            n++;
            hits += *gPadHitsPtrs[i];
            r1   += *gPadRet1Ptrs[i];
            r0   += *gPadRet0Ptrs[i];
        }
        [s appendFormat:@"P3.12 窄相垫：R=%.2f · 垫X/Z=±%.2f · 垫Y=±%.2f · 使能=%d · 已装=%d/%d · 尝试=%lld 失败=%lld\n",
                         (double)FHP3Radius(), (double)gPadPos, (double)gPadPosZ, gPadEnable, n, FH_PAD_MAX,
                         (long long)gPadInstallTries, (long long)gPadInstallFail];
        [s appendFormat:@"P3.12 垫统计：候选检查=%lld · 站点命中=%lld · 谓词1=%lld · 谓词0=%lld · vt域外=%lld · 槽非TEXT=%lld\n",
                         (long long)gPadCandSeen, hits, r1, r0,
                         (long long)gPadVtOutRange, (long long)gPadSlotNotText];
        for (int i = 0; i < FH_PAD_MAX; i++) {
            if (!gPadInstalled[i]) continue;
            const char *cn = gPadClassName[i][0] ? gPadClassName[i] : "?";
            [s appendFormat:@"  垫[%d] vt=0x%llX 类=%s 命中=%lld 谓词1/0=%lld/%lld\n",
                             i, (unsigned long long)gPadVt[i], cn,
                             (long long)*gPadHitsPtrs[i],
                             (long long)*gPadRet1Ptrs[i], (long long)*gPadRet0Ptrs[i]];
        }
    }
    // P3.9a 验尸快照（最新 slot91 返回体指纹失败样本，固定行永远可见）
    if (gAutopsySeq > 0) {
        [s appendFormat:@"验尸#%lld ret=%p · slot91 返回体 48B\n",
                         (long long)gAutopsySeq, gAutopsyPtr];
        [s appendFormat:@"验尸hex: %016llX %016llX %016llX\n",
                         gAutopsyW[0], gAutopsyW[1], gAutopsyW[2]];
        [s appendFormat:@"验尸hex: %016llX %016llX %016llX\n",
                         gAutopsyW[3], gAutopsyW[4], gAutopsyW[5]];
        float af[12];
        memcpy(af, (const void *)gAutopsyW, sizeof(af));
        [s appendFormat:@"验尸f: %.4g %.4g %.4g %.4g %.4g %.4g\n",
                         af[0], af[1], af[2], af[3], af[4], af[5]];
        [s appendFormat:@"验尸f: %.4g %.4g %.4g %.4g %.4g %.4g\n",
                         af[6], af[7], af[8], af[9], af[10], af[11]];
    }
    [s appendFormat:@"slot91 调用 %d · d60 调用 %lld\n",                     (int)gHookCallCount, (long long)gD60CallCount];
    [s appendFormat:@"P3.10 鱼盒：装=%d(试%d) 总=%lld · LR命中=%lld · x1命中=%lld · 换入=%lld · 形败=%lld\n",
                     gSlotF0Installed, gSlotF0TryCount,
                     (long long)gSlotF0Total, (long long)gBoxLRHit,
                     (long long)gBoxThisHit, (long long)gBoxSwapCount,
                     (long long)gBoxGuardTrip];
    [s appendFormat:@"判定帧: entry_sp=0x%llX · x21(寄存器)=0x%llX(%@) · vt=0x%llX\n",
                     (unsigned long long)gP3LastEntrySp,
                     (unsigned long long)gF0X21,
                     (gF0X21 >= 0x1600000000ULL && gF0X21 < 0x1900000000ULL)
                         ? @"栈?" : @"堆?",
                     (unsigned long long)gF0X21Vtable];
    [s appendFormat:@"旧口径 x21(栈槽+0x1A8)=0x%llX（调用方 x21；P3.8–P3.11 误装对象）· F0 vt域外=%lld\n",
                     (unsigned long long)gF0X21Stack, (long long)gF0VtOutRange];
    [s appendFormat:@"稳定性: x21变更=%lld · vt变更=%lld · 帧自检 ✓%lld/✗%lld · 扫描模式=%d\n",
                     (long long)gF0X21Changes, (long long)gF0VtChanges,
                     (long long)gFrameSelfOK, (long long)gFrameSelfBad,
                     gScanMode];
    [s appendFormat:@"扫描: E0=%lld E8=%lld F0=%lld F8=%lld X100=%lld X108=%lld\n",
                     gScanCount0, gScanCount1, gScanCount2,
                     gScanCount3, gScanCount4, gScanCount5];
    [s appendFormat:@"配对成功 %lld · 配对缺失 %lld · pending %d · 日志预算剩余 %d\n",
                     (long long)gPairSuccessCount, (long long)gPairMissingCount,
                     gProbePending ? 1 : 0, gProbeLogBudget];
    if (!gInstalled) {
        [s appendString:@"探针未生效（状态见上），卡上数据仅安装期信息\n"];
    }
    [s appendString:@"LR 去重表（S89 按计数前 8）：\n"];
    int shown = 0;
    NSMutableArray *s89Indexes = [NSMutableArray array];
    for (int i = 0; i < FH_PROBE_SLOTS; i++) {
        if (!gProbeRecs[i].seen) continue;
        if (gProbeRecs[i].kind == 2) {
            [s89Indexes addObject:@(i)];
            continue;
        }
        const char *kind = gProbeRecs[i].kind == 0 ? "S91" : "d60";
        [s appendFormat:@"  [%s] VA=0x%llX 次数=%lld this=%p 线程=%p\n",
                         kind, (unsigned long long)gProbeRecs[i].lrVA,
                         gProbeRecs[i].count, gProbeRecs[i].firstThis,
                         gProbeRecs[i].firstThread];
        shown++;
    }
    [s89Indexes sortUsingComparator:^NSComparisonResult(NSNumber *a, NSNumber *b) {
        long long ca = gProbeRecs[a.intValue].count;
        long long cb = gProbeRecs[b.intValue].count;
        return cb < ca ? NSOrderedAscending : (cb > ca ? NSOrderedDescending : NSOrderedSame);
    }];
    int s89Shown = 0;
    for (NSNumber *idx in s89Indexes) {
        if (s89Shown >= 8) break;
        int i = idx.intValue;
        [s appendFormat:@"  [S89] VA=0x%llX 次数=%lld this=%p 线程=%p\n",
                         (unsigned long long)gProbeRecs[i].lrVA,
                         gProbeRecs[i].count, gProbeRecs[i].firstThis,
                         gProbeRecs[i].firstThread];
        shown++;
        s89Shown++;
    }
    if (shown == 0) [s appendString:@"  （暂无 LR 记录）\n"];

    double avgCands = gP3JudgSeq > 0
        ? (double)gP3CandidateSum / (double)gP3JudgSeq : 0.0;
    double hRate = gEntityScanned > 0
        ? (double)gEntityHNotNull / (double)gEntityScanned * 100.0 : 0.0;
    [s appendFormat:@"P3 slot89：%@ · R=%.2f · 总调用=%lld · 命中累计=%lld · 判定=%lld · 平均候选=%.2f · 最近实体=%p id=%llu\n",
                    gP3Slot89Installed ? @"已装" : @"未装",
                    (double)gP3RadiusPos, (long long)gP3TotalCount,
                    (long long)gP3HitCount, (long long)gP3JudgSeq, avgCands,
                    (void *)gP3LastEntity, (unsigned long long)gP3LastId];
    [s appendFormat:@"P3.4 分段复核：S91LR=.5914 计数=%lld（结构性常态 0，非零=0x2D8 新调用点）· 候选实体扫描=%lld · [E+0x90] 非空率=%.1f%%\n",
                    (long long)gSite5914Count, (long long)gEntityScanned, hRate];
    // F-11：候选列表里 Player 族出现次数（只读；>0 说明玩家已进宽相候选集，=0 说明被前置链/过滤挡在列表外）
    [s appendFormat:@"F-11 候选族：Player/LocalPlayer/ServerPlayer 进入候选=%lld（总扫描=%lld）\n",
                    (long long)gEntityPlayerFamily, (long long)gEntityScanned];

    // F-14/F-18 目标分类（R47 宽口径：玩家/生物/fallback/物品入池，玩家优先；自身/其他排除）
    [s appendFormat:@"F-18 分类：玩家=%lld · 生物=%lld · 物品=%lld · 容错入池=%lld · 自身=%lld · 其他=%lld · 读取失败跳过=%lld\n",
                    (long long)gSelPlayerSeen, (long long)gSelMobSeen, (long long)gSelItemSeen,
                    (long long)gSelFallbackSeen, (long long)gSelLocalSeen,
                    (long long)gSelOtherSeen, (long long)gSelCandUnreadable];
    [s appendFormat:@"F-18 玩家层=%p(%s) · 距²=%.2f\n",
                    gF18TargetPlayer, gF18TargetName[0] ? gF18TargetName : "?",
                    (double)gF18TargetDist2];
    [s appendFormat:@"F-18 生物层=%p(%s) · 距²=%.2f · 物品层=%p(%s) 距²=%.2f · 策略应选=%s\n",
                    gF18TargetMob, gF18MobName[0] ? gF18MobName : "?",
                    (double)gF18MobDist2,
                    gF18TargetItem, gF18ItemName[0] ? gF18ItemName : "?",
                    (double)gF18ItemDist2, FHTargetClassName(FHSelectionPolicy())];
    // F-19 / R47 追踪吸附（真实 P+0 位置 / P+0x18 速度限步推进；写后读回校验/回滚/熔断）
    {
        const char *f19State = gF19State == FH19_LOCKED ? "命中" :
                               gF19State == FH19_TRACK  ? "追踪" : "空闲";
        const char *f19Passive = gF19BreakerTripped ? "熔断禁用" :
                                 gF19FrameBreakerTripped ? "超帧停写" :
                                 gF19Target == NULL ? "无目标透传" : "主动追击";
        [s appendFormat:@"F-19 吸附：on=%d · 状态=%s · 帧=%lld · 进入半径=%lld · 判定=%s · 本帧=%s · 目标=%p(%s) 距²=%.2f\n",
                        gF19On, f19State, (long long)gF19Frames,
                        (long long)gF19LockCount, FHTargetClassName(gF19VerdictTier),
                        f19Passive, gF19Target, gF19TargetName[0] ? gF19TargetName : "?",
                        (double)gF19Dist2];
        [s appendFormat:@"  目标坐标(盒心+0x290)=(%.2f, %.2f, %.2f) · 钩子坐标(真实P+0)=(%s%.2f, %.2f, %.2f)\n",
                        (double)gF19TargetCenter[0], (double)gF19TargetCenter[1], (double)gF19TargetCenter[2],
                        gF19HookPosOk ? "" : "缺读 ",
                        (double)gF19HookPos[0], (double)gF19HookPos[1], (double)gF19HookPos[2]];
        [s appendFormat:@"  写回(P+0位置/P+0x18速度)：成功=%lld · 跳过无目标=%lld · 跳过坐标非法=%lld · 读回失败回滚=%lld · 位移钳制=%lld\n",
                        (long long)gF19WriteCount, (long long)gF19WriteSkipNoTgt,
                        (long long)gF19WriteSkipBadCoord, (long long)gF19WriteRbFail,
                        (long long)gF19ClampCount];
        [s appendFormat:@"  熔断：本竿%s · 故障累计=%lld · 熔断触发=%lld · 透传帧=%lld\n",
                        gF19BreakerTripped ? "禁用" : "启用",
                        (long long)gF19FaultCount, (long long)gF19BreakerCount,
                        (long long)gF19PassiveFrames];
        // homing 追击：开关B状态 + 实际写通路线 + 重新瞄准/掉头计数。
        const char *hRoute = gHomingRoute == 1 ? "a·瞄准点" :
                             gHomingRoute == 2 ? "b·位置+速度" :
                             gHomingRoute == 3 ? "c·旧snap(已停用)" : "未干预";
        [s appendFormat:@"  homing：开关B=%s · 路线=%s · 追击帧=%lld · 重新瞄准=%lld · 掉头=%lld · 写成功=%lld 远跳=%lld 回滚=%lld\n",
                        gHomingOn ? "开" : "关", hRoute, (long long)gHomingFrames,
                        (long long)gHomingReaims, (long long)gHomingTurnarounds,
                        (long long)gHomingWrites, (long long)gHomingWriteSkips,
                        (long long)gHomingRbFails];
        // ── 取证字段：本帧入半径 / 命中兜底写 / 源坐标校验失败 / 追击累计帧 / 帧数熔断 / 变体 ──
        [s appendFormat:@"  取证：本帧入半径=%d · 命中兜底写=%lld · 源坐标校验失败=%lld · 追击帧=%lld · 帧数熔断=%s(触发%lld)\n",
                        gF19InLock, (long long)gF19HitFallbackWrite,
                        (long long)gF19SrcRangeFail, (long long)gF19ChaseFrames,
                        gF19FrameBreakerTripped ? "禁用" : "启用",
                        (long long)gF19FrameBreakerCount];
#if FH19_SNAP_DEFAULT
        [s appendFormat:@"  变体：旧 snap=开（R47 已停用 +0x6F4 写入；实际走 P+0/P+0x18 限步吸附）\n"];
#else
        [s appendFormat:@"  变体：R47 安全吸附（P+0 位置 + P+0x18 速度；≤1.5格/tick、停0.35格、回滚熔断；无旧 +0x6F4 写入）\n"];
#endif
        [s appendFormat:@"F-19 直取候选：%s · 层级=%d · obj=0x%llX · vptr=0x%llX\n",
                        gF19DirectMatchIdx >= 0 ? FH19KnownVtName(gF19DirectMatchIdx) : "未命中",
                        gF19DirectMatchLevel, (unsigned long long)gF19DirectMatchObj,
                        (unsigned long long)gF19DirectMatchVptr];
    }
    // F-15 距离自适应锁定时机（状态机骨架；转向通道待接）
    [s appendFormat:@"F-15 锁定时机：状态=%s · 直线tick=%lld · 近距离锁=%lld · 远距离飞=%lld\n",
                    FHLockStateName(gLockState), (long long)gLockStraightTicks,
                    (long long)gLockNearCount, (long long)gLockFarCount];
    // F-16 全向搜索（盒已三轴对称；朝向角偏移/转向入口待 dump）
    [s appendFormat:@"F-16 全向搜索：on=%d · 全向枚举tick=%lld\n", gOmniSearchOn, (long long)gOmniTicks];

    [s appendString:@"候选类名 top10（只读采样；解析失败降级指针记录）：\n"];
    int classShown = 0;
    for (int i = 0; i < FH_CLASS_SLOTS; i++) {
        if (!gClassRecs[i].seen) continue;
        double cr = gClassRecs[i].count > 0
            ? (double)gClassRecs[i].hNotNull / (double)gClassRecs[i].count * 100.0 : 0.0;
        [s appendFormat:@"  [%s] 次数=%lld · H非空=%.1f%% · 首实体=%p\n",
                         gClassRecs[i].name, gClassRecs[i].count, cr, gClassRecs[i].firstE];
        classShown++;
    }
    if (classShown == 0) [s appendString:@"  （暂无候选类名采样）\n"];

    // F-12/F-13 自采集快照（只读 dump；未采集到记 0/占位）
    [s appendFormat:@"F-13 速度倍率占位=%.2f（1.0=未加速；速度偏移/更新函数确认后接函数级缩放）\n",
                    (double)gSpeedBoost];
    if (gF12Dumped) {
        for (int i = 0; i < FH_F12_WIN_N; i++) {
            if (!gF12HookWinOk[i]) continue;
            float lo = 0, hi = 0;
            memcpy(&lo, &gF12HookWin[i], 4);
            memcpy(&hi, (char *)&gF12HookWin[i] + 4, 4);
            [s appendFormat:@"  钩+0x%03X: %016llX  f=%.4g/%.4g\n",
                            0x6C0 + i * 8, (unsigned long long)gF12HookWin[i], lo, hi];
        }
        [s appendFormat:@"F-12④ 容器: this+0x120=%p begin=%p end=%p 元素[6]=%p(%s)\n",
                        (void *)gF12ContPtr, (void *)gF12Begin, (void *)gF12End,
                        (void *)gF12Elem6, gF12Elem6Name[0] ? gF12Elem6Name : "?"];
        if (gF12HookPosOk) {
            [s appendFormat:@"  钩位置(真实P+0): %.3f %.3f %.3f\n",
                            gF12HookPos[0], gF12HookPos[1], gF12HookPos[2]];
        }
        [s appendFormat:@"F-12③ 最近候选=%p +0x0C=0x%llX +0x18=0x%llX [%s]\n",
                        (void *)gF12LastCand, (unsigned long long)gF12Cand0C,
                        (unsigned long long)gF12Cand18, gF12CandName[0] ? gF12CandName : "?"];
        if (gF12CandBoxOk) {
            [s appendFormat:@"  候选盒(+0x290)=%p [%.2f..%.2f][%.2f..%.2f][%.2f..%.2f]\n",
                            (void *)gF12CandBoxPtr,
                            gF12CandBox[0], gF12CandBox[3], gF12CandBox[1],
                            gF12CandBox[4], gF12CandBox[2], gF12CandBox[5]];
        }
        if (gF19PosRingN > 0) {
            [s appendFormat:@"  F-19 位置环 %d/%d 帧（真实 P+0 位置，差分对账用）：\n",
                            gF19PosRingN, FH19_RING_N];
            for (int i = 0; i < gF19PosRingN; i++) {
                if (!gF19PosRingOk[i]) continue;
                [s appendFormat:@"    [%d] %.3f %.3f %.3f\n", i,
                                gF19PosRing[i][0], gF19PosRing[i][1], gF19PosRing[i][2]];
            }
        }
        if (gF19LifeRingN > 0) {
            [s appendFormat:@"  F-19 生命周期环 %d/%d 帧（+0x724 倒计时 / +0x73C 门控 / +0x720 double）：\n",
                            gF19LifeRingN, FH19_RING_N];
            for (int i = 0; i < gF19LifeRingN; i++) {
                [s appendFormat:@"    [%d] cd=%d · gate=%d · dbl=%.4g\n", i,
                                gF19LifeCountdown[i], gF19LifeGating[i], gF19LifeDouble[i]];
            }
        }
        for (int i = 0; i < 8; i++) {
            [s appendFormat:@"  x21+0x%02X: %016llX\n", i * 8, (unsigned long long)gF12LevelWin[i]];
        }
        if (gF19DirectMatchIdx >= 0) {
            [s appendFormat:@"  直取命中对象窗 obj=0x%llX（层级%d）：\n",
                            (unsigned long long)gF19DirectMatchObj, gF19DirectMatchLevel];
            for (int i = 0; i < 8; i++) {
                [s appendFormat:@"    obj+0x%02X: %016llX\n", i * 8, (unsigned long long)gF19ChainWin[i]];
            }
        }
    } else {
        [s appendString:@"F-12 探针：尚未采集（首判定帧后出现）\n"];
    }
    return s;
}
