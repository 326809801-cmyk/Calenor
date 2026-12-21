// FHGameHook.m —— slot91/d60/slot89 钩子 + F0 宽相盒/窄相垫 + F-19 追踪吸附（R106 起 snap 写 P+0）
//
// 当前写入面（均带守卫/读回/失败回滚，校验不过即跳过，最坏情况 = 不生效，绝不闪退）：
//   1) __DATA_CONST 中已校验的 vtable 槽指针（slot91 / slot89 / 候选 vtable+0x158 / BlockSource vtable+0xF0）；
//   2) F0 宽相查询盒：只把入参 x2 换成本插件静态副本 gFishBox，原盒零触碰；
//   3) 窄相分轴垫：仅在候选谓词返回后写寄存器 d9–d12（数值由 W/H 映射）；
//   4) F-19 位置 snap：仅写钩子 P=*(hook+0x288) 的 P+0 Vec3（写后读回校验，失败回滚上一帧）。
// 铁律：不写候选实体 AABB（actor+0x290 指向的共享 6-float 盒）、不写旧 +0x6F4 调参字段、
//       不写 __TEXT、不调用 vm_region_64（实测在本进程必崩）。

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

// 候选实体 AABB 指针在 actor+0x290（只读；6 个 float = min.xyz / max.xyz）
#define FH_BOX_OFF       0x290ULL

// ─────────────────────────────────────────────────────────────
// 还原槽常量（静态 VA，运行期地址 = VA + slide；R61 起该槽安装停用，仅留取证常量）
// 依据：PROBE_VERIFY.md §①-12 / §①-13 / §3.2
// ─────────────────────────────────────────────────────────────
// slot 0xD60（判定前 .67C8 与判定后 .68D4 都走这个槽；目标为谓词 mov w0,#0; ret）
#define FH_RESTORE_SLOT_OFF   0xD60ULL
#define FH_RESTORE_ORIG_VA    0x106CF9434ULL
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
// 候选 AABB 只读说明（旧 FHBoxEnlarge / FH_KILL_AABB 原地写路径已移除）
// 证据：候选实体盒指针 = *(actor+0x290)，6 个 float = min.xyz / max.xyz（F-12/F-18 只读链路已对账）。
// 旧 FHBoxEnlarge 会在 slot91 judge 期原地改共享实体盒；但 slot91 返回后到候选遍历结束之间
// 本插件没有可控且已证实的“判定后还原”调用点（旧 0xD60 还原槽经 R61 证实落在 LeashKnot 表外，已停用），
// 提前放大无法保证赛后还原，会污染物理/渲染/其他实体查询，故不恢复写路径；改为只读快照供 homing 使用。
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

// 非对齐安全 8 字节只读：钩子真实位置 P=*(hook+0x288) 的 Vec3 落在 P+0，只保证 4 字节对齐，
// FHSafeReadU64 的 8 对齐守卫会拒读；Mach VM 拷贝本身支持非对齐，故单列本 helper。
// （旧 +0x6F4/+0x6F8/+0x6FC 已证实是物理调参字段 0.4/1.5/int5，不是位置，不再参与读写。）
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

// R61：读钩子真实位置——P=*(hook+0x288)，位置在 P+0（Vec3）；旧的 +0x6F4/+0x6F8/+0x6FC 是
// 物理调参字段 0.4/1.5/int5，不是位置，导致 F0 扫掠恒为 0。本函数只读；写回点见 FHF19Update（写 P+0）。
static int FHReadHookPos(uint64_t hook, float out[3]) {
    if (!FHReadablePointer(hook)) return 0;
    uint64_t p = 0;
    if (!FHSafeReadU64(hook + 0x288ULL, &p) || !FHReadablePointer(p)) return 0;
    uint64_t xy = 0, z = 0;
    if (!FHReadUnalignedU64(p, &xy)) return 0;
    if (!FHReadUnalignedU64(p + 8ULL, &z)) return 0;
    memcpy(&out[0], &xy, 4);
    memcpy(&out[1], (char *)&xy + 4, 4);
    memcpy(&out[2], &z, 4);
    if (!isfinite(out[0]) || !isfinite(out[1]) || !isfinite(out[2])) return 0;
    return 1;
}

// 候选 AABB 只读：一次 vm_read_overwrite 读 6 个 float（min.xyz / max.xyz，24 字节）。
// 失败不触碰 out 之外的内存，调用方按“盒无效”降级。
static int FHSafeRead6Floats(uint64_t addr, float out[6]) {
    if (!out || !FHReadablePointer(addr)) return 0;
    uint64_t buf[3] = {0, 0, 0};
    vm_size_t sz = 0;
    kern_return_t kr = vm_read_overwrite(mach_task_self(),
                                         (vm_address_t)addr,
                                         sizeof(buf),
                                         (vm_address_t)buf, &sz);
    if (kr != KERN_SUCCESS || sz != sizeof(buf)) return 0;
    memcpy(out, buf, sizeof(buf));
    return 1;
}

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

// ── P3.7 B2 射程式：slot91 返回体指纹 + 守卫（只读诊断；换入通道已永久停用） ──
// 证据：judge_disasm .5818/.5D34/.5D6C slot91 返回值→x1，随后 vtable[0x230](x22, x1, 0)
// =实体抓取调用（fetchEntities），候选名单的上游就是该返回体。
// R32 证伪“返回体是 AABB”：slot91 原函数体为 `add x0,x0,#0x120`，返回 FishingHook 成员容器
// （begin/end 指针对），不是 6-float AABB；把返回指针换成扩盒副本会污染候选链，故永久停用。
// 下方指纹/武装/验尸计数仅作只读诊断，ret 始终透传 orig 返回值。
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
// 机制：slot0xF0 hook 由判定帧 asm 入口采集的寄存器 x21 判定站点懒安装（见 P3.12）；
// slot0xF0 hook 内 LR==0x106FB57F0 判别鱼抓取站点，碰撞箱增强开启且盒形状成立时按
// W/H 映射后的宽相半宽（≤4 格，另加穿体扫掠）换入扩盒副本。
// 原盒零触碰（x2 换为插件静态副本）；非该站点调用 100% 透传（BlockSource 通用方法，物理/渲染零波及）。
#define FH_FISHFETCH_LR_STATIC 0x106FB57F0ULL   // slot0xF0 鱼抓取调用返回点（judge_disasm .57F0）
#define FH_LEVEL_VTABLE_SLOT   0xF0ULL          // x21(BlockSource) vtable 槽位
// P3.14 类身份守卫：x21 真判定对象经 slide=0x598000 校正后 = BlockSource（RTTI 名 11BlockSource）
#define FH_BLOCKSOURCE_VTABLE_VA 0x10EF5E9D8ULL  // BlockSource vtable 静态地址（运行期 = VA + slide）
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
// R73：宽相查询半宽/半高（由 W/H 映射后 + pad 余量，封顶 4 格，避免大参数候选爆炸/穿过）
static volatile float gWideHalfX = 1.8f;
static volatile float gWideHalfY = 1.6f;
// 穿体扫掠：上一 tick 钩子位置快照（扫掠膨胀基准）；扫掠膨胀累计帧/防护生效计数。
static float              gF0PrevHook[3]   = {0,0,0};
static int                gF0PrevHookOk    = 0;
static volatile long long gF0SweepFrames   = 0; // 扫掠膨胀实际生效的判定帧累计
static volatile long long gF0SweepGuardTripped = 0; // 位移超扫掠上限被截断的次数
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
static volatile int      gPadInstallEnable = 1;   // R110：恢复候选 vtable+0x158 thunk 兜底（slot89 未命中/未装时仍能写 d9–d12 pad；与 slot89 同值双保险）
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

// slot0xF0 替代逻辑（C 侧）：判别鱼抓取站点（LR==.57F0），碰撞箱增强 ON 且盒形状成立时
// 按 W/H 映射后的宽相半宽（+ 穿体扫掠）换入静态扩盒副本；OFF/形状失败则原盒直通。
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
    // 查询盒只由「碰撞箱增强」开关和宽/高控制。
    float queryHalfW = 0.0f, queryHalfH = 0.0f;
    if (gF0BoxOn) {
        // R73：宽相查询盒不再直接用 W/H（8 格会候选爆炸/判定异常），改用映射后的宽相半宽（≤4 格）。
        queryHalfW = fmaxf(1.2f, fminf(gWideHalfX, 4.0f));
        queryHalfH = fmaxf(1.2f, fminf(gWideHalfY, 4.0f));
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
            // 盒心不动；X/Z 半宽 = max(原半宽, queryHalfW)，Y 半高 = max(原半高, queryHalfH)。
            // 该盒只用于筛取候选，不改最终线段-盒判定；窄相判定另由 d9–d12 分轴垫增强。
            // 穿体扫掠：按钩子本 tick 位移量各轴膨胀查询盒（工程等价 segment-AABB），
            // 位移超 FH_F0_SWEEP_MAX 截断；零分配、纯标量增量。
            float cx = 0.5f * (f[0] + f[3]), cy = 0.5f * (f[1] + f[4]), cz = 0.5f * (f[2] + f[5]);
            float sweep[3] = {0.0f, 0.0f, 0.0f};
            float cur[3] = {0.0f, 0.0f, 0.0f};
            int curOk = FHReadHookPos((uint64_t)(uintptr_t)hookActor, cur);
            static uintptr_t lastActor;
            if (!curOk || lastActor != (uintptr_t)hookActor) gF0PrevHookOk = 0;
            lastActor = (uintptr_t)hookActor;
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
// 探针状态（进程内标志与计数；本区只读采集，不改游戏状态）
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
float                  gP3RadiusNeg  = 0.0f;   // -R（v9.2s / s11）
float                  gP3RadiusPos  = 0.0f;   // +R（v10.2s / s12）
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
// ① 钩子自身字段窗口：this+0x6C0 起 16 字。已知锚点：+0x720 double 态、+0x724 倒计时 int、
//    +0x73C bool；+0x6F4/+0x6F8/+0x6FC 已证实是物理调参字段（0.4/1.5/int5），仅保留原始 dump 作证，
//    真实位置统一走 FHReadHookPos（P=*(hook+0x288), P+0）；速度向量偏移未闭合，整窗 dump 对账。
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
    FH_TGT_OTHER  = 2,   // 已知非目标实体：物品/箭/船/画/盔甲架等：不锁
    FH_TGT_LOCAL  = 3,   // LocalPlayer（玩家自身；始终排除）
    FH_TGT_FB     = 4    // 识别失败 fallback：入生物级候选池（容错，不丢弃）
} FHTargetClass;

static const uint64_t gMobTypeInfoStatic   = 0x10ef0bcf8ULL;  // Mob（08_rtti_scan.json 已对账）
__attribute__((unused))
static const uint64_t gActorTypeInfoStatic = 0x10eee6e78ULL;  // Actor（基类，单独出现归 OTHER；预留对账）

static volatile long long gSelPlayerSeen   = 0;   // 候选中远端真人玩家计数
static volatile long long gSelMobSeen      = 0;   // 候选中生物计数
static volatile long long gSelOtherSeen    = 0;   // 候选中其他实体计数
static volatile long long gSelLocalSeen    = 0;   // 候选中 LocalPlayer（自身）计数
static volatile long long gSelFallbackSeen = 0;   // 识别失败 fallback 入池计数
static volatile long long gSelCandUnreadable = 0; // 候选 vptr/typeinfo/名串读取失败被跳过（漏判留痕）
static volatile void      *gSelNearestPlayer = NULL;
static volatile void      *gSelNearestMob    = NULL;
static char               gSelPlayerName[56];
static char               gSelMobName[56];

// ── F-18 目标规则（宽口径）：玩家/生物(含 fallback)入候选池，玩家优先排序，自身排除 ──
// 最近目标 O(1) 双层：玩家层 gF18TargetPlayer 优先；无玩家时取生物层 gF18TargetMob。
// 盒心 − 钩子位置 的距离² 比较（沿用已快照盒/位置）；同时快照目标 AABB 半尺寸供 F-19 homing 用。
static volatile void      *gF18TargetPlayer = NULL;
static char               gF18TargetName[56];
static float              gF18TargetCenter[3];
static float              gF18TargetHalf[3];       // 目标 AABB 半尺寸（x/y/z，0=无有效盒）
static volatile int       gF18TargetBoxOk = 0;
static volatile float     gF18TargetDist2 = -1.0f;  // <0 = 位置/盒快照未闭合，距离未知
static volatile void      *gF18TargetMob   = NULL;  // 生物/fallback 层最近目标（玩家缺席时兜底）
static char               gF18MobName[56];
static float              gF18MobCenter[3];
static float              gF18MobHalf[3];
static volatile int       gF18MobBoxOk = 0;
static volatile float     gF18MobDist2 = -1.0f;
// 最近候选 AABB 快照（actor+0x290 盒指针 → 6 float），供状态卡对账。
static uint64_t gF12CandBoxPtr = 0;
static float    gF12CandBox[6];
static int      gF12CandBoxOk = 0;
// 每判定帧候选 AABB 只读记录（最近一帧最多留存 FH_CAND_BOX_SLOTS 个，诊断+验证目标半盒；不写实体内存）。
#define FH_CAND_BOX_SLOTS 8
typedef struct {
    uint64_t entity;
    float    center[3];
    float    half[3];
    int      valid;
} FHCandBoxRec;
static FHCandBoxRec gCandBoxRecs[FH_CAND_BOX_SLOTS];
static volatile long long gCandBoxRecorded = 0; // 扫描中成功记录 AABB 的候选数（跨帧累计）
static volatile long long gCandBoxBad      = 0; // AABB 读失败/形状非法跳过数（跨帧累计）
// 钩子自身位置快照（R61：P=*(hook+0x288) 的 P+0；旧的 +0x6F4 是调参字段，不作位置）。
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

// ── F-19 数据驱动强制吸附（R106：写通道已闭合到 P=*(hook+0x288) 的 P+0 Vec3）──
// 路线：每判定帧取 F-18 最近目标（玩家优先，盒心+目标 AABB 半尺寸）→ 钩子坐标 snap 朝盒心推进；
//   碰撞箱增强 ON 且目标盒有效时带 AABB 半径/提前量：接近到盒面外 0.15 格停住、方向仍指盒心。
// R32 暴力吸附授权：轨迹畸形乱走可接受；不做插值/惯性，帧级直写。
// 写范围红线：仅钩子自身 P+0 三个 float；不写速度字段、不写命中状态、不写候选实体 AABB、
//   不写旧 +0x6F4/+0x6F8/+0x6FC 调参字段、不碰 __TEXT、不做全局扫描。
//   写前有限性/世界边界校验 + 写后读回校验，失败回滚上一帧坐标。
// ❓ 未闭合：命中兜底字段偏移与代理槽位仍未定位（兜底设计上不接，交原版判定）。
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
// 写频降半：1=隔帧写入（每两判定帧写一次），0=每帧写。判定/校验/记账每帧照常。
#define FH19_WRITE_HALVE     0
// ── 变体编译开关 ──────────────────────────────────────────────
// R106 定盘：坐标 snap 默认开（FH19_SNAP_DEFAULT=1，写 P+0）；命中兜底禁用（设计上从不接 C 通道）。
// 需关闭 snap 做纯原版追击对照时编译加 -DFH19_SNAP_DEFAULT=0；状态卡按实际宏打印变体标签。
#ifndef FH19_SNAP_DEFAULT
#define FH19_SNAP_DEFAULT    1  // R106：真实位置通道已闭合(P=*(hook+0x288), 坐标 P+0)，恢复追踪吸附 snap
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
// 目标 AABB 半径/提前量（开关A ON 且目标盒有效时生效；OFF/无效时全 0 → 退回纯盒心 snap）
#define FH19_BOX_LEAD        0.05f   // R107：盒外提前量 0.15→0.05（贴盒面，扩大进入判定盒的重叠窗口）
#define FH19_BOX_HALF_MAX    8.0f    // 单轴半尺寸夹紧上限（格）
static float              gF19TargetHalf[3] = {0, 0, 0};
static volatile int       gF19TargetBoxOk = 0;     // 1=本帧使用目标 AABB 半径/提前量
static volatile float     gF19BoxRadius   = 0.0f;  // 沿“盒心→钩子”方向的 AABB 表面半径（格）
static volatile float     gF19BoxGap      = -1.0f; // 钩子到盒面沿该方向距离（>0=盒外）
static volatile long long gF19BoxLeadClamp = 0;    // 因盒外提前量截停/保持的次数（跨帧累计）
// 多帧钩子位置环（首 N 判定帧只读采集）：R61 已证实真实位置在 P+0；保留帧间差分对账证据，
// 零逐帧分配。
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
static volatile int       gHomingRoute      = 0; // 本帧实际走通路线：0=未干预 1=a 2=b 3=c
static volatile long long gHomingFrames     = 0; // 追击判定帧累计
static volatile long long gHomingReaims     = 0; // 每帧重新瞄准最近玩家/生物次数
static volatile long long gHomingTurnarounds= 0; // 越过目标后掉头计数（距离由近变远且在近距带内）
static float              gF19PrevDist2     = -1.0f; // 上一帧距离²（掉头检测基准）
// 掉头判定近距带：上一帧距离² ≤ 此值才算「贴近后越过」，避免远距离漂移误判。
#define FH19_TURN_BAND_D2   16.0f
// 钩子生命周期锚点（只读）：+0x71C 指针态（active 期非空，过期/回收清空；语义 ❓ 待真机对账）。
#define FH19_ACTIVE_OFF 0x71CULL

// ── F-19 接入点（写回通道 R106 已闭合；其余偏移真机闭合前保持 0/NULL）──
// 接入点 A：钩子坐标写回 = P=*(hook+0x288) 的 P+0（Vec3 三个 float）；每帧写前校验、写后读回，
//   不一致立即回滚上一帧并计入故障熔断。
//   旧写回 +0x6F4/+0x6F8/+0x6FC 已废弃：R61 证实那是物理调参字段（0.4/1.5/int5），不是位置，严禁恢复。
//   历史证据（游戏内部候选位置写槽，非本插件写回点）：vtable+0x578 → fn 0x106FB7A1C
//     （读 +0x4E0/+0x6F4、写 +0x6F4，bl 0x106CDF43C/0x106CD3D30）；兄弟 +0x580 → 0x106FB7AEC。
// 接入点 B：每 tick 推进入口（FishingHook vtable 槽偏移）。0 = 未定位；当前仅 judge 帧推进。
//   逐 tick 行为链 = F 0x106FB64A8–0x106FB6E1C（内部非虚函数，不在任何 vtable/数据指针表，证据 04 §3）；
//   候选 FH vtable 覆写簇槽：+0x60 0x106FB3160 / +0x68 0x106FB31A4 / +0x80 0x106FB31F8 /
//     +0x578 0x106FB7A1C / +0x580 0x106FB7AEC；系统侧 ActorNormalTick::_tickEach 地址未解析。
//   真机：逐槽包装记 LR + 触发时机，回溯到 F/judge/54B8/6180 即可把槽映射为 tick 入口。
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
"    str   x30, [sp, #-16]!\n"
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
"    adrp  x16, _gPadEnable@PAGE\n"
"    ldr   w17, [x16, _gPadEnable@PAGEOFF]\n"
"    cbz   w17, 1f\n"
"    adrp  x16, _gPadNegXY@PAGE\n"
"    ldr   d9, [x16, _gPadNegXY@PAGEOFF]\n"
"    adrp  x17, _gPadPosXY@PAGE\n"
"    ldr   d10, [x17, _gPadPosXY@PAGEOFF]\n"
"    adrp  x16, _gPadNegZ@PAGE\n"
"    ldr   s11, [x16, _gPadNegZ@PAGEOFF]\n"
"    adrp  x17, _gPadPosZ@PAGE\n"
"    ldr   s12, [x17, _gPadPosZ@PAGEOFF]\n"
"1:  ldr   x30, [sp], #16\n"
"    ret\n"
"3:  ldr   x30, [sp], #16\n"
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
volatile int     gPadEnable = 0;             // 需要扩盒才写垫（默认 OFF 纯透传）
float            gPadNeg    = -FH_PAD_BASE;  // 兼容旧日志（X/Z 半宽负值）
float            gPadPos    =  FH_PAD_BASE;  // 兼容旧日志（X/Z 半宽正值）
// R61：分轴窄相垫（judge 0x5AD8/0x5AE0/0x5AF0/0x5AF8 消费 d9–d12）：
//   d9  = packed(-padX, -padY)；d10 = packed(+padX, +padY)；s11 = -padZ；s12 = +padZ。
//   碰撞箱增强 ON 时 W→X/Z、H→Y 直接生效；OFF 时退回 判定半径 R 的 0.3*(1+R)。
uint64_t         gPadNegXY  = 0;
uint64_t         gPadPosXY  = 0;
float            gPadNegZ   = -FH_PAD_BASE;
float            gPadPosZ   =  FH_PAD_BASE;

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

static inline uint64_t FHPackFloatPair(float a, float b) {
    uint32_t ua = 0, ub = 0;
    memcpy(&ua, &a, 4);
    memcpy(&ub, &b, 4);
    return (uint64_t)ua | ((uint64_t)ub << 32);
}

// R61：修复“碰撞箱宽度/高度调大几乎无感、极大时无效、从人身边穿过去”：
//   旧实现 W/H 只扩 F0 宽相候选查询盒，真正的窄相判定仍用 判定半径 R 的 ±0.3*(1+R)，
//   所以候选变多但钩子自身判定盒没变大（R=4 时仅 ±1.5），W/H 滑杆调到上限也无效；
//   R47 曾把 W/H 映射到分轴 d9–d12，但同包夹带 homing 写 P、restore slot 等高风险改动导致崩溃/失效。
//   本轮沿用已验证的 thunk 安装/回滚机制，仅把写进 d9–d12 的数值改成分轴 W/H；
//   总开关 OFF 或 R=0 时 gPadEnable=0，thunk 一字不写、纯透传原版候选。
// Per-judge limits, not per-display-frame. Never access defaults in the hot path.
static int sFHStep100=300, sFHGain100=85;
static int sFHReason=0, sFH91=0;
static int sFHRange100=-1, sFHLastStep100=0, sFHLastBox100[3];
static inline void FHNoteStop(int code) { __atomic_store_n(&sFHReason,code,__ATOMIC_RELAXED); }
float FHTuneValue(int index) {
    return .01f * __atomic_load_n(index ? &sFHGain100 : &sFHStep100,__ATOMIC_RELAXED);
}
static void FHApplyTune(int index, float value) {
    if (!isfinite(value)) return;
    int q=(int)lroundf(100*fmaxf(index?.15f:.25f,fminf(index?1.f:5.f,value)));
    __atomic_store_n(index ? &sFHGain100 : &sFHStep100,q,__ATOMIC_RELAXED);
}
void FHChangeTune(int index, float value) {
    FHApplyTune(index,value);
    [[NSUserDefaults standardUserDefaults] setFloat:FHTuneValue(index) forKey:index?@"fh_gain121":@"fh_step121"];
}
static float FHAxisPad(float value) {
    // 0.5..4 maps monotonically to a pad of 0.30..2.10.
    return fminf(2.10f,.30f + fmaxf(0.f,value-.5f)*(1.8f/3.5f));
}
static void FHPadRefresh(void) {
    // 计算本帧窄相垫：总开关 OFF/R=0 时退回原版 ±0.3，gPadEnable=0。
    float R = FHEnabled() ? FHP3Radius() : 0.0f;
    if (!(R >= 0.0f)) R = 0.0f;
    if (R > FH_MAX_RANGE) R = FH_MAX_RANGE;
    float basePad = (R > 0.0f) ? (FH_PAD_BASE * (1.0f + R)) : FH_PAD_BASE;
    if (basePad > 2.10f) basePad = 2.10f;
    float padX = basePad, padY = basePad, padZ = basePad;
    if (FHEnabled() && FHF0BoxEnabled()) {
        float W = FHGetF0BoxW();
        float H = FHGetF0BoxH();
        if (!(W > 0.0f)) W = FH_F0_W_DEFAULT;
        if (!(H > 0.0f)) H = FH_F0_H_DEFAULT;
        if (W > FH_MAX_RANGE) W = FH_MAX_RANGE;
        if (H > FH_MAX_RANGE) H = FH_MAX_RANGE;
        // R107：碰撞箱增强 ON 时，W/H 是窄相 pad 的唯一映射源（旧实现先用默认 R=4 算 basePad=1.5，
        // 再取 max → 默认 W=3/H=2 的映射永远被 basePad 盖住，滑杆调小/调中间几乎无感）。
        // 映射：W/H 1..4 → pad 0.30..2.10（每 +1 → +0.60）；默认 W=3→1.50、H=2→0.90：
        // 目标 AABB 半宽约 0.3~0.9，命中盒总宽约 3.6~4.2 格，达到用户要求的 3–4 格碰撞箱。
        // 宽相查询 = pad + 1.8 余量（1.5~4.0），保证 3–4 格外候选能被宽相捞到，不再“调大无感”。
        float mappedW = FHAxisPad(W);
        float mappedH = FHAxisPad(H);
        padX = mappedW; padZ = mappedW; padY = mappedH;
        gWideHalfX = fminf(fmaxf(padX + 1.8f, 1.5f), 4.0f);
        gWideHalfY = fminf(fmaxf(padY + 1.8f, 1.5f), 4.0f);
    }
    gPadNegXY = FHPackFloatPair(-padX, -padY);
    gPadPosXY = FHPackFloatPair( padX,  padY);
    gPadNegZ  = -padZ;
    gPadPosZ  =  padZ;
    gPadNeg = -padX;
    gPadPos =  padX;
    gPadEnable = (padX > FH_PAD_BASE + 1e-4f || padY > FH_PAD_BASE + 1e-4f || padZ > FH_PAD_BASE + 1e-4f) ? 1 : 0;
}

// 候选类 vtable+0x158 现场装（段归属 → vtable 形状抽查 → vm_protect → 写 → 读回 → 失败回滚）
static void FHPadInstallForVtable(uint64_t vt) {
    // F-10 总开关：禁用时不现场装任何谓词 thunk，候选 vtable 保持原版。
    if (!FHEnabled()) return;
    if (!gPadInstallEnable) return; // R107：双写源去重，只保留 slot89 stub 写 d9–d12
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
    if (FHProbeBudgetAllow()) FHLog(@"窄相分轴垫：X/Z=±%.2f Y=±%.2f（碰撞箱 %@ W=%.2f H=%.2f）",
        (double)gPadPos, (double)gPadPosZ, FHF0BoxEnabled() ? @"开" : @"关",
        (double)FHGetF0BoxW(), (double)FHGetF0BoxH());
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

// R 写入 C 侧对齐对偶全局；R==0 时两个位模式均为 0，stub 走不写 FP 分支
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
    int tiLocal = 0, tiRemote = 0, isMob = 0;
    if (tiValid) {
        if (ti == gPlayerTypeInfoStatic[1] + slide) tiLocal = 1;          // LocalPlayer（自身）
        else if (ti == gPlayerTypeInfoStatic[0] + slide ||
                 ti == gPlayerTypeInfoStatic[2] + slide) tiRemote = 1;    // Player / ServerPlayer
        if (ti == gMobTypeInfoStatic + slide) isMob = 1;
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

    // 已知非目标实体显式排除；其余识别失败（typeinfo 不可读 / 空名 / 无任何已知标记）
    // 走 fallback 入生物级候选池，避免"玩家有时候吸不上"的漏网丢弃。
    if (FHIsOtherEntityName(name)) return FH_TGT_OTHER;
    return FH_TGT_FB;
}

// 候选 AABB（6 float: min.xyz / max.xyz）合理性校验，并输出盒心与半尺寸。
// 通过条件：6 值有限、min<=max、三轴边长 0..64 格；半尺寸夹紧到 0..FH19_BOX_HALF_MAX。
static int FHCandBoxCenterHalf(const float b[6], float center[3], float half[3]) {
    for (int i = 0; i < 6; i++) {
        uint32_t bits;
        memcpy(&bits, &b[i], 4);
        if (((bits >> 23) & 0xFF) == 0xFF) return 0; // NaN/Inf
    }
    for (int i = 0; i < 3; i++) {
        if (b[i] > b[i + 3]) return 0;
        float size = b[i + 3] - b[i];
        if (!(size >= 0.0f) || !(size <= 64.0f)) return 0;
        if (center) center[i] = 0.5f * (b[i] + b[i + 3]);
        if (half) {
            float h = 0.5f * size;
            if (h > FH19_BOX_HALF_MAX) h = FH19_BOX_HALF_MAX;
            half[i] = h;
        }
    }
    return 1;
}

static void FHSampleCandidateList(uint64_t begin, uint64_t end) {
    if (!FHReadablePointer(begin) || end < begin || (end - begin) % 8 != 0 ||
        end - begin > 0x100000ULL) {
        return;
    }
    // F-18：每判定帧重新挑选最近目标（玩家层优先，生物/fallback 层兜底）；旧帧快照先清，避免跨帧悬挂。
    gF18TargetPlayer = NULL;
    gF18TargetDist2 = -1.0f;
    gF18TargetName[0] = '\0';
    gF18TargetHalf[0] = gF18TargetHalf[1] = gF18TargetHalf[2] = 0.0f;
    gF18TargetBoxOk = 0;
    gF18TargetMob = NULL;
    gF18MobDist2 = -1.0f;
    gF18MobName[0] = '\0';
    gF18MobHalf[0] = gF18MobHalf[1] = gF18MobHalf[2] = 0.0f;
    gF18MobBoxOk = 0;
    for (int i = 0; i < FH_CAND_BOX_SLOTS; i++) gCandBoxRecs[i].valid = 0;
    int boxRecNext = 0;
    long long scanned = 0;
    long long hNotNull = 0;
    // 循环不变量：钩子位置快照是否可用（帧内不变），提为局部量，避免逐候选读全局。
    const int hookPosOk = gF12HookPosOk;
    for (uint64_t slot = begin; slot < end; slot += 8) {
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

        // 候选 AABB 只读快照（actor+0x290 盒指针 → 6 float）：每个候选都读一次；
        // 校验后算盒心/半尺寸，供 F-18 选最近目标与 F-19 homing 半径/提前量使用。
        // 红线：只读，不写实体内存（旧 FHBoxEnlarge 原地写路径已移除）。
        uint64_t boxp = 0;
        gF12CandBoxOk = 0;
        float candCenter[3] = {0.0f, 0.0f, 0.0f};
        float candHalf[3]   = {0.0f, 0.0f, 0.0f};
        int candBoxOk = 0;
        if (FHSafeReadU64(e + FH_BOX_OFF, &boxp) && FHReadablePointer(boxp)) {
            gF12CandBoxPtr = boxp;
            float boxf[6] = {0, 0, 0, 0, 0, 0};
            if (FHSafeRead6Floats(boxp, boxf)) {
                memcpy(gF12CandBox, boxf, sizeof(gF12CandBox));
                if (FHCandBoxCenterHalf(boxf, candCenter, candHalf)) {
                    gF12CandBoxOk = 1;
                    candBoxOk = 1;
                    gCandBoxRecorded++;
                    if (boxRecNext < FH_CAND_BOX_SLOTS) {
                        FHCandBoxRec *cr = &gCandBoxRecs[boxRecNext++];
                        cr->entity = e;
                        cr->center[0] = candCenter[0];
                        cr->center[1] = candCenter[1];
                        cr->center[2] = candCenter[2];
                        cr->half[0] = candHalf[0];
                        cr->half[1] = candHalf[1];
                        cr->half[2] = candHalf[2];
                        cr->valid = 1;
                    }
                } else {
                    gCandBoxBad++;
                }
            } else {
                gCandBoxBad++;
            }
        } else {
            gCandBoxBad++;
        }

        // F-18 宽口径：玩家入玩家层（第一优先）；生物/fallback 入生物层（玩家缺席时兜底）。
        // 盒心 − 钩子位置 的距离² 取最近；位置/盒快照未闭合时退化为列表顺序兜底（d2=-1 留痕）；
        // 不新增循环、不分配。目标半尺寸随选中目标一起快照，供 F-19 估算 AABB 半径/提前量。
        int inPool = (tc == FH_TGT_PLAYER || tc == FH_TGT_MOB || tc == FH_TGT_FB);
        if (inPool && candBoxOk && hookPosOk && candHalf[0] > .0001f &&
            candHalf[1] > .0001f && candHalf[2] > .0001f) {
            float center[3] = {0.0f, 0.0f, 0.0f};
            float half[3]   = {0.0f, 0.0f, 0.0f};
            float d2 = -1.0f;
            int hasDist = 0;
            if (candBoxOk) {
                center[0] = candCenter[0];
                center[1] = candCenter[1];
                center[2] = candCenter[2];
                half[0] = candHalf[0];
                half[1] = candHalf[1];
                half[2] = candHalf[2];
                if (hookPosOk) {
                    float dx = center[0] - gF12HookPos[0];
                    float dy = center[1] - gF12HookPos[1];
                    float dz = center[2] - gF12HookPos[2];
                    d2 = dx * dx + dy * dy + dz * dz;
                    hasDist = 1;
                }
            }
            int boxOk = candBoxOk ? 1 : 0;
            if (tc == FH_TGT_PLAYER) {
                if (gF18TargetPlayer == NULL || (hasDist && (gF18TargetDist2 < 0.0f || d2 < gF18TargetDist2))) {
                    gF18TargetPlayer = (void *)(uintptr_t)e;
                    strncpy(gF18TargetName, name, sizeof(gF18TargetName) - 1);
                    gF18TargetName[sizeof(gF18TargetName) - 1] = '\0';
                    gF18TargetCenter[0] = center[0];
                    gF18TargetCenter[1] = center[1];
                    gF18TargetCenter[2] = center[2];
                    gF18TargetHalf[0] = half[0];
                    gF18TargetHalf[1] = half[1];
                    gF18TargetHalf[2] = half[2];
                    gF18TargetBoxOk = boxOk;
                    gF18TargetDist2 = hasDist ? d2 : -1.0f;
                }
            } else {
                if (gF18TargetMob == NULL || (hasDist && (gF18MobDist2 < 0.0f || d2 < gF18MobDist2))) {
                    gF18TargetMob = (void *)(uintptr_t)e;
                    strncpy(gF18MobName, name, sizeof(gF18MobName) - 1);
                    gF18MobName[sizeof(gF18MobName) - 1] = '\0';
                    gF18MobCenter[0] = center[0];
                    gF18MobCenter[1] = center[1];
                    gF18MobCenter[2] = center[2];
                    gF18MobHalf[0] = half[0];
                    gF18MobHalf[1] = half[1];
                    gF18MobHalf[2] = half[2];
                    gF18MobBoxOk = boxOk;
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

    // 钩子真实位置（R61：P=*(hook+0x288) 的 P+0 Vec3；旧的 +0x6F4 是调参字段，不作位置）。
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

// F-18 选择策略（只读决策骨架）：玩家层优先；无玩家 → 生物/fallback 层；都无 → OTHER。
// ❓ 游戏目标选择入口（fetchEntities 谓词 / 锁定目标指针）静态未定位，本函数只产出应选类别诊断，
//    不回写候选顺序、不改谓词、不写实体字段。
static FHTargetClass FHSelectionPolicy(void) {
    if (gF18TargetPlayer != NULL) return FH_TGT_PLAYER;
    if (gF18TargetMob != NULL)     return FH_TGT_MOB;
    return FH_TGT_OTHER;
}

static const char *FHTargetClassName(FHTargetClass c) {
    switch (c) {
        case FH_TGT_PLAYER: return "玩家";
        case FH_TGT_MOB:    return "生物";
        case FH_TGT_LOCAL:  return "自身";
        case FH_TGT_FB:     return "容错";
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
typedef struct { uintptr_t hook, target; float rel[3], center[3], half[3]; int valid; } FHContact;
static FHContact sFHContact;
static void FHF19ResetCast(void) {
    sFHContact=(FHContact){0};
    __atomic_store_n(&sFHRange100,-1,__ATOMIC_RELAXED);
    __atomic_store_n(&sFHLastStep100,0,__ATOMIC_RELAXED);
    gF19State = FH19_IDLE;
    gF19Target = NULL;
    gF19Dist2 = -1.0f;
    gF19TargetName[0] = '\0';
    gF19VerdictTier = FH_TGT_OTHER;
    gF19HookPosOk = 0;
    gF19FaultCount = 0;
    gF19BreakerTripped = 0;
    gF19TargetCenter[0] = gF19TargetCenter[1] = gF19TargetCenter[2] = 0.0f;
    gF19TargetHalf[0] = gF19TargetHalf[1] = gF19TargetHalf[2] = 0.0f;
    gF19TargetBoxOk = 0;
    gF19BoxRadius = 0.0f;
    gF19BoxGap = -1.0f;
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
    if (!gF19BreakerTripped && gF19FaultCount >= FH19_FAULT_LIMIT) {
        gF19BreakerTripped = 1;
        gF19BreakerCount++;
    }
    return gF19BreakerTripped;
}

// 沿“盒心→钩子”单位方向 dirFromCenter 求 AABB 表面半径（格）。
// half 任一轴非正/非有限 → 返回 0，调用方退回纯盒心 snap（不盲算）。
static float FH19BoxRadiusAlong(const float half[3], const float dirFromCenter[3]) {
    float inv[3];
    for (int i = 0; i < 3; i++) {
        if (!isfinite(half[i]) || !(half[i] > 1e-4f)) return 0.0f;
        float h = half[i];
        if (h > FH19_BOX_HALF_MAX + 2.1f) return 0.f;
        inv[i] = 1.0f / h;
    }
    float vx = fabsf(dirFromCenter[0]) * inv[0];
    float vy = fabsf(dirFromCenter[1]) * inv[1];
    float vz = fabsf(dirFromCenter[2]) * inv[2];
    float m = fmaxf(vx, fmaxf(vy, vz));
    if (!(m > 1e-6f)) return 0.0f;
    float r = 1.0f / m;
    if (!isfinite(r) || r < 0.0f) return 0.0f;
    return r;
}

// F-19 强制吸附推进（R106 写 P+0；本轮加目标 AABB 半径/提前量）。hookThis=钩子实体指针（judge 站点 this）。
// 每判定帧调用一次，O(1) 单目标，无循环、无分配。写范围红线：仅钩子 P=*(hook+0x288) 的 P+0 三个 float；
// 不写速度/命中/实体 AABB/旧 +0x6F4 字段；任一闸不过 = 整条路径透传原版，不写任何内存。
// Swept segment vs moving box in relative space. Use max extents at both ends.
// Result is the entering face, not the far side after a fast crossing.
static inline __attribute__((unused)) int FHEntryFace(const FHContact *h,const float *r,const float *extent,int *sign) {
    float lo=0.f,hi=1.f; int face=-1;
    for(int i=0;i<3;i++) {
        float a=h->rel[i], v=r[i]-a, e=fmaxf(h->half[i],extent[i]);
        if(fabsf(v)<1e-6f) { if(fabsf(a)>e)return -1; continue; }
        float t0=(-e-a)/v,t1=(e-a)/v;
        float nearT=fminf(t0,t1), farT=fmaxf(t0,t1);
        if(nearT>lo || (nearT==lo && face<0)) { lo=nearT; face=i; *sign=v>0?-1:1; }
        hi=fminf(hi,farT); if(lo>hi)return -1;
    }
    return face;
}
static void FHF19Update(void *hookThis) {
    FHContact prior=sFHContact;
    sFHContact.valid=0;
    (void)prior;
    if (prior.hook && prior.hook!=(uintptr_t)hookThis) FHF19ResetCast();
    sFHContact.hook=(uintptr_t)hookThis;
    FHNoteStop(1);
    __atomic_store_n(&sFHLastStep100,0,__ATOMIC_RELAXED);
    if (!FHEnabled()) {
        gF19On = 0;
        FHF19ResetCast();
        return;
    }
    // 开关B「追踪吸附」关闭：整条 homing 链不干预，清本竿态、走原版判定。
    // 开关A（碰撞箱增强）负责 F0 宽相盒/窄相 d9–d12 垫，并在本函数内门控目标 AABB 半径/提前量：
    // 开关A OFF 时 gF19TargetBoxOk=0，homing 退回旧版纯盒心 snap。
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

    // 生命周期环只读（首 N 帧采集，供真机差分对账；不参与写决策）。
    if (gF19PosRingN < FH19_RING_N) {
        float hp[3] = {0,0,0};
        if (FHReadHookPos(hook, hp)) {
            int i = gF19PosRingN;
            memcpy(gF19PosRing[i], hp, sizeof(gF19PosRing[i]));
            gF19PosRingOk[i] = 1;
            gF19PosRingN++;
            uint64_t cd = 0, gate = 0, dbl = 0;
            if (FHSafeReadU64(hook + 0x724ULL, &cd) &&
                FHSafeReadU64(hook + 0x73CULL, &gate) &&
                FHSafeReadU64(hook + 0x720ULL, &dbl)) {
                gF19LifeCountdown[i] = (int)(cd & 0xFFFFFFFFULL);
                gF19LifeGating[i] = (int)(gate & 0xFFULL);
                memcpy(&gF19LifeDouble[i], &dbl, 8);
                gF19LifeRingN = i + 1;
            }
        }
    }

    // R36：恢复 +0x71C 飞行态门槛；关闭/收竿后不再往钩子实体写位置（之前无门槛直写导致卡死/变形）。
    uint64_t activeRaw = 0;
    int activeOk = FHReadUnalignedU64(hook + FH19_ACTIVE_OFF, &activeRaw);
    if (!activeOk || activeRaw == 0) {
        FHF19ResetCast();
        gF19PassiveFrames++;
        return;
    }

    // ── 熔断禁用：本竿已熔断 → 全程透传原版，不再写 ──
    if (gF19BreakerTripped) {
        FHNoteStop(2);
        gF19PassiveFrames++;
        return;
    }

    // 玩家层优先；无玩家时取生物/fallback 层兜底。
    int useMobTier = (gF18TargetPlayer == NULL && gF18TargetMob != NULL);
    void *tgt = (void *)(uintptr_t)(useMobTier ? gF18TargetMob : gF18TargetPlayer);

    // ── 闸② 目标存活：vptr/typeinfo 可读才采用；失效/悬挂指针不当目标 ──
    if (tgt != NULL) {
        uint64_t vp = 0, ti = 0;
        if (!FHSafeReadU64((uint64_t)(uintptr_t)tgt, &vp) || !FHReadablePointer(vp) ||
            !FHSafeReadU64(vp - 8ULL, &ti) || !FHReadablePointer(ti)) {
            tgt = NULL;
        }
    }
    gF19Target = tgt;
    if (gF19Target == NULL) {
        // 无目标 = 零干预：清状态走原版，不写任何内存。
        FHNoteStop(3);
        FHF19ResetCast();
        gF19WriteSkipNoTgt++;
        gF19PassiveFrames++;
        return;
    }
    const float *srcCenter = useMobTier ? gF18MobCenter : gF18TargetCenter;
    const char  *srcName   = useMobTier ? gF18MobName   : gF18TargetName;
    float srcDist2 = useMobTier ? gF18MobDist2 : gF18TargetDist2;
    memcpy(gF19TargetCenter, srcCenter, sizeof(gF19TargetCenter));
    strncpy(gF19TargetName, srcName, sizeof(gF19TargetName) - 1);
    gF19TargetName[sizeof(gF19TargetName) - 1] = '\0';
    gF19VerdictTier = useMobTier ? FH_TGT_MOB : FH_TGT_PLAYER;
    gHomingReaims++;  // 每判定帧重新瞄准最近玩家/生物（玩家层优先）

    // Homing without extension still must respect the real body.
    const float *srcHalf = useMobTier ? gF18MobHalf : gF18TargetHalf;
    int useBox = useMobTier ? gF18MobBoxOk : gF18TargetBoxOk;
    if (!useBox) { FHNoteStop(4); return; }
    for (int i = 0; i < 3; i++) {
        float h = useBox ? srcHalf[i] : 0.0f;
        if (!isfinite(h) || h < 0.0f) h = 0.0f;
        if (h > FH19_BOX_HALF_MAX) h = FH19_BOX_HALF_MAX;
        if (h<=.0001f || h>=FH19_BOX_HALF_MAX) { FHNoteStop(4); return; }
        float pad=gF0BoxOn?FHAxisPad(i==1?gF0BoxH:gF0BoxW):0.f;
        gF19TargetHalf[i] = h+pad;
        __atomic_store_n(&sFHLastBox100[i],(int)lroundf(100*(h+pad)),__ATOMIC_RELAXED);
    }
    gF19TargetBoxOk = useBox && (gF19TargetHalf[0] > 0.0f ||
                                gF19TargetHalf[1] > 0.0f ||
                                gF19TargetHalf[2] > 0.0f);

    // 闸③ 钩子坐标三 float 可读；目标盒心/钩子坐标均做有限性 + 世界边界双校验。
    // 任一边非法（NaN/Inf/超 3.0e7）→ 本帧透传，不写任何内存。
    gF19HookPosOk = FHReadHookPos(hook, gF19HookPos);
    int hookWorld = gF19HookPosOk && FH19CoordValidWorld(gF19HookPos);
    int tgtWorld  = FH19CoordValidWorld(gF19TargetCenter);
    // R34：检查本帧目标距离 srcDist2；旧代码读上一帧/重置后的 gF19Dist2(-1) → 每竿必熔断、追踪吸附永不生效。
    // R34：目标盒/钩子距离暂时读不到（srcDist2<0）只是本帧无数据，不计故障；否则玩家 AABB 尚未
    // 解析出来的第一帧就会熔断。只有坐标非法（NaN/超界）才累计故障。
    if (!isfinite(srcDist2) || srcDist2 < 0.0f) {
        gF19SrcRangeFail++;
        gF19PassiveFrames++;
        return;
    }
    if (!tgtWorld || !hookWorld) {
        gF19SrcRangeFail++;
        gF19WriteSkipBadCoord++;
        FHF19BreakerOnFault();
        gF19PassiveFrames++;
        return;
    }

    // 钩子中心：优先环内最新帧；缺快照则沿用 F-12 首帧位置。
    if (gF19PosRingN > 0 && gF19PosRingOk[gF19PosRingN - 1]) {
        int last = gF19PosRingN - 1;
        gF19HookCenter[0] = gF19PosRing[last][0];
        gF19HookCenter[1] = gF19PosRing[last][1];
        gF19HookCenter[2] = gF19PosRing[last][2];
    } else if (gF12HookPosOk) {
        memcpy(gF19HookCenter, gF12HookPos, sizeof(gF19HookCenter));
    }

    gF19Dist2 = srcDist2;
    // 掉头检测：上一帧在近距带内、本帧距离反而变大 → 判定越过目标，记掉头；下一帧继续朝当前目标拐弯追。
    if (gF19PrevDist2 >= 0.0f && gF19Dist2 > gF19PrevDist2 && gF19PrevDist2 <= FH19_TURN_BAND_D2) {
        gHomingTurnarounds++;
    }
    gF19PrevDist2 = gF19Dist2;

    // 方向向量先算一次，供 AABB 半径/状态机/三条 homing 路线复用；热路径无循环、无堆分配。
    float dx = gF19TargetCenter[0] - gF19HookPos[0];
    float dy = gF19TargetCenter[1] - gF19HookPos[1];
    float dz = gF19TargetCenter[2] - gF19HookPos[2];
    float d = sqrtf(dx * dx + dy * dy + dz * dz);
    if (!isfinite(d)) {
        FHF19BreakerOnFault();
        gF19PassiveFrames++;
        return;
    }
    __atomic_store_n(&sFHRange100,(int)lroundf(100*fminf(999,d)),__ATOMIC_RELAXED);
    if (d > 12.f) { FHNoteStop(5); FHF19ResetCast(); return; }
    // AABB 半径：沿“盒心→钩子”方向求盒面距离；gap>0 表示钩子在盒外。
    // 目标始终取盒心，半径/提前量只决定停在盒外哪里，不改瞄准方向。
    float boxRadius = 0.0f;
    if (gF19TargetBoxOk && d > 1e-6f) {
        float invd = 1.0f / d;
        float dirFromCenter[3] = {-dx * invd, -dy * invd, -dz * invd};
        boxRadius = FH19BoxRadiusAlong(gF19TargetHalf, dirFromCenter);
    }
    if (!(boxRadius > 0.0f)) boxRadius = 0.0f;
    gF19BoxRadius = boxRadius;
    gF19BoxGap = d - boxRadius;
    int boxActive = (gF19TargetBoxOk && boxRadius > 0.0f);

    // 命中半径叠加目标 AABB 半径：钩子到盒面 ≤ FH19_LOCK_RADIUS 即算入半径（状态卡口径）。
    float lockDist = FH19_LOCK_RADIUS + (boxActive ? boxRadius : 0.0f);
    int inLock = (d <= lockDist);
    gF19InLock = inLock;
    if (inLock) {
        if (gF19State != FH19_LOCKED) gF19LockCount++;
        gF19State = FH19_LOCKED;
        gF19ChaseFrames = 0;  // 已入命中半径：追击帧清零
    } else {
        gF19State = FH19_TRACK;
        gF19ChaseFrames++;
    }

    // 帧数熔断：homing 定盘要求「永不放弃直到命中或收竿」，300 帧熔断不再停写；
    // 追击帧仅作状态卡留痕（FH19_MAX_CHASE_FRAMES 常量保留供回溯对照）。
    // 数据安全闸仍为故障熔断（NaN/回滚/越界，FH19_FAULT_LIMIT=3），不放松。
    gF19FrameBreakerTripped = 0;

    // ── 写频降半：隔帧写入；判定/校验/记账每帧照常 ──
    gF19WritePhase ^= 1;
#if FH19_WRITE_HALVE
    if (gF19WritePhase != 0) {
        gF19PassiveFrames++;
        return;
    }
#endif

    // homing 路线 a→b→c：方向向量 dx/dy/dz/d 已在状态机前算好并复用；热路径无循环、无堆分配。
    gHomingRoute = 0;

    // ── 路线 a（首选）：写游戏自有的「瞄准/目标点」字段，交游戏物理自己拐弯 ──
    // 偏移 gHomingAimPointOff 静态未闭合（0=未定位，需真机探针回收）；闭合前跳过，不盲写偏移。
    if (gHomingAimPointOff != 0) {
        char *ab = (char *)(uintptr_t)hook;
        memcpy(ab + gHomingAimPointOff, gF19TargetCenter, sizeof(gF19TargetCenter));
        gHomingRoute = 1;
    }

    // ── 路线 b（次选）：速度向量重定向向玩家，保留原速率（模长不衰减、方向不变原则的反向实现）──
    // 偏移 gHomingVelOff 静态未闭合（0=未定位，需真机探针回收）；闭合前跳过。
    if (gHomingRoute == 0 && gHomingVelOff != 0) {
        char *vb = (char *)(uintptr_t)hook;
        float vel[3] = {0.0f, 0.0f, 0.0f};
        memcpy(vel, vb + gHomingVelOff, sizeof(vel));
        float mag = sqrtf(vel[0] * vel[0] + vel[1] * vel[1] + vel[2] * vel[2]);
        if (mag > 1e-6f && d > 1e-6f) {
            float inv = 1.0f / d;
            float nv[3] = {dx * inv, dy * inv, dz * inv};
            float wv[3] = {nv[0] * mag, nv[1] * mag, nv[2] * mag};
            memcpy(vb + gHomingVelOff, wv, sizeof(wv));
            gHomingRoute = 2;
        }
    }

    // ── 路线 c（末选）：位置 snap（R106 默认开，写 P+0；可 -DFH19_SNAP_DEFAULT=0 关闭）──
#if FH19_SNAP_DEFAULT && FH19_WRITE_ALLOWED
    {
        if (gHomingRoute != 0) return;
        float rel[3]={-dx,-dy,-dz};
        float limit=fminf(FH19_MAX_STEP_M,FHTuneValue(0));
        float gain=FHTuneValue(1);
        int same=prior.valid && prior.hook==hook && prior.target==(uintptr_t)tgt;
        for(int i=0;i<3 && same;i++) if(fabsf(prior.center[i]-gF19TargetCenter[i])>8.f) same=0;
        int sign=1, face=same?FHEntryFace(&prior,rel,gF19TargetHalf,&sign):-1;
        float step[3]={0,0,0};
        if(face>=0 || !boxActive || d<=boxRadius+FH19_BOX_LEAD) {
            if(face<0) {
                float best=-INFINITY;
                for(int i=0;i<3;i++) {
                    float gap=fabsf(rel[i])-gF19TargetHalf[i];
                    if(gap>best){best=gap;face=i;sign=rel[i]<0?-1:1;}
                }
            }
            if(face<0){ FHNoteStop(4); return; }
            for(int i=0;i<3;i++) {
                float h=gF19TargetHalf[i];
                float goal=i==face ? sign*(h+FH19_BOX_LEAD) : fminf(h,fmaxf(-h,rel[i]));
                step[i]=goal-rel[i];
            }
            gF19BoxLeadClamp++;
        } else {
            float travel=fminf(limit,(d-boxRadius-FH19_BOX_LEAD)*gain);
            for(int i=0;i<3;i++) step[i]=-rel[i]*(travel/d);
        }
        float length=sqrtf(step[0]*step[0]+step[1]*step[1]+step[2]*step[2]);
        if(!isfinite(length)||length>limit+.0001f){ gF19ClampCount++; FHNoteStop(6); return; }
        float newPos[3]; int outside=0;
        for(int i=0;i<3;i++) {
            newPos[i]=gF19HookPos[i]+step[i];
            if(fabsf(newPos[i]-gF19TargetCenter[i])>gF19TargetHalf[i]) outside=1;
        }
        if(!outside){ FHNoteStop(6); return; }
        sFHContact.hook=hook; sFHContact.target=(uintptr_t)tgt;
        for(int i=0;i<3;i++) {
            sFHContact.center[i]=gF19TargetCenter[i];
            sFHContact.half[i]=gF19TargetHalf[i];
            sFHContact.rel[i]=newPos[i]-gF19TargetCenter[i];
        }
        if(length<.0001f){sFHContact.valid=1; FHNoteStop(7); return;}
        FHNoteStop(8);
        // R34：newPos 是世界坐标，必须用世界边界(3e7)校验；世界坐标常见超过 ±512，
        // 旧 ±512 守卫会每帧判非法并熔断，导致位置 snap 永远写不出。
        if (!FH19CoordValidWorld(newPos)) {
            FHF19BreakerOnFault();
            gF19PassiveFrames++;
            return;
        }

        float prev[3];
        memcpy(prev, gF19HookPos, sizeof(prev));
        // R106：R61 已证实真实位置在 P=*(hook+0x288) 的 P+0（Vec3）；旧的 hook+0x6F4 是物理调参字段，
        // 之前写它等于写空气/写坏调参，读回必不一致。现在只写 P+0 并读回校验。
        uint64_t posBase = 0;
        if (!FHSafeReadU64(hook + 0x288ULL, &posBase) || !FHReadablePointer(posBase)) {
            FHF19BreakerOnFault();
            gF19PassiveFrames++;
            return;
        }
        char *base = (char *)(uintptr_t)posBase;
        memcpy(base + 0, &newPos[0], 4);
        memcpy(base + 4, &newPos[1], 4);
        memcpy(base + 8, &newPos[2], 4);

        float rb[3] = {0,0,0};
        int rbOk = FHReadHookPos(hook, rb);
        int match = rbOk &&
                    fabsf(rb[0] - newPos[0]) < 1e-3f &&
                    fabsf(rb[1] - newPos[1]) < 1e-3f &&
                    fabsf(rb[2] - newPos[2]) < 1e-3f;
        if (match) {
            sFHContact.valid=1; FHNoteStop(0);
            __atomic_store_n(&sFHLastStep100,(int)lroundf(length*100),__ATOMIC_RELAXED);
            gF19WriteCount++;
            memcpy(gF19HookPos, rb, sizeof(rb));
            if (gHomingRoute == 0) gHomingRoute = 3;
        } else {
            // 读回不一致：回滚上一帧坐标，绝不留脏数据；计入故障并走熔断。
            memcpy(base + 0, &prev[0], 4);
            memcpy(base + 4, &prev[1], 4);
            memcpy(base + 8, &prev[2], 4);
            FHNoteStop(9);
            gF19WriteRbFail++;
            FHF19BreakerOnFault();
        }
    }
    // ── 命中兜底：设计上永不接 ──
    // F-19 只做坐标追击，绝不写命中 actor / 收竿 / 状态字段；追到目标 AABB 后交原版线段-盒判定。
    // 钩子侧命中 actor 指针偏移、代理方法槽位静态未闭合；gF19HitFallbackWrite 恒 0 供状态卡取证。
#endif
}

// 接入点 B（每 tick 推进入口）：真机从 FishingHook vtable 槽簇映射出 tick 槽
// （周期性触发、LR 回溯到 F 0x106FB64A8）前不安装任何槽（gF19TickSlotOff=0）。
// 当前唯一驱动入口是 slot91 judge 站点（FHSlot91HookImpl → FHF19Update）。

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
    // R63：性能面板的「鱼钩判定」计数挂在真实 slot91 判定入口（每次判定都会经过），
    // 日志计数即真实活跃度（旧的 tick 占位入口已移除）。
    CalenorPerfNoteFishhook();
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
        // Reject stale targets even if either read fails or the list is empty.
        gF18TargetPlayer = NULL; gF18TargetMob = NULL;
        gF18TargetBoxOk = gF18MobBoxOk = 0;
        gF18TargetDist2 = gF18MobDist2 = -1.f;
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
        // F-18/F-19：判定帧推进强制吸附（R106：仅写钩子 P=*(hook+0x288) 的 P+0 Vec3）。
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
// slot 0xD60 还原槽替代函数：无条件透传原谓词返回值，再做探针记录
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
    FHLog(@"✓ slot91 段归属校验通过：vtable/slot91 在 __DATA_CONST，原函数在 __TEXT");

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

    FHLog(@"✓ slot91 安装成功（判定入口：探针 + F-19 驱动）");
    return YES;
}

// slot 0xD60 还原槽安装：与 slot91 同一模板，互相独立。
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
    FHLog(@"✓ d60 段归属校验通过：vtable/还原槽 在 __DATA_CONST，原函数在 __TEXT");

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
    FHLog(@"✓ slot89 段归属校验通过：槽在 __DATA_CONST，原函数在 __TEXT");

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

    // d60（vtable+0xD60）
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
    gP3Slot89Installed=NO;
    sFH91=0;
    FHF19ResetCast();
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
    NSUserDefaults *settings121=NSUserDefaults.standardUserDefaults;
    if ([settings121 objectForKey:@"fh_step121"]) FHApplyTune(0,[settings121 floatForKey:@"fh_step121"]);
    if ([settings121 objectForKey:@"fh_gain121"]) FHApplyTune(1,[settings121 floatForKey:@"fh_gain121"]);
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

    FHLog(@"──────── v6-R31-FH-QC：F0 宽相盒放大(sret 透传) + BlockSource 类守卫 + 窄相垫 · 安装开始 ────────");
    FHLog(@"方案：F0=gF0Enable=%d · 窄相垫安装=gPadInstallEnable=%d · BlockSource vtable=0x%llX",
          (int)gF0Enable, (int)gPadInstallEnable, (unsigned long long)FH_BLOCKSOURCE_VTABLE_VA);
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
    FHLog(@"窄相垫站点 .5914 运行期=0x%llX · R=%.2f · 垫=±%.2f · 使能=%d",
          (unsigned long long)gPadSiteVA, (double)FHP3Radius(),
          (double)gPadPos, gPadEnable);
    FHLog(@"主程序 slide = 0x%llX", (unsigned long long)slide);

    // 三个槽位互相独立：任一自检/安装失败只跳过该槽，不影响其它
    BOOL ok91  = FHInstallSlot91(slide);
    BOOL okD60 = NO; // R61：旧 +0xD60 落在 LeashKnot(0x10EF0B160)+0x2E0，非 FishingHook，停用以避免误写 vtable；恢复逻辑暂不需要
    (void)FHInstallRestoreD60;
    BOOL ok89  = FHInstallSlot89(slide);

    sFH91=ok91;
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

NSString *FHCompactReport(void) {
    long long hits=0; int pads=0;
    for(int i=0;i<FH_PAD_MAX;i++){hits+=*gPadHitsPtrs[i]; pads+=!!gPadInstalled[i];}
    NSArray *reason=@[@"已读回",@"未追踪/数据不足",@"故障熔断",@"无目标",@"无效盒",@"超距",@"步长或精度限制",@"表面保持",@"坐标通道失败",@"读回不符"];
    int why=__atomic_load_n(&sFHReason,__ATOMIC_RELAXED);
    if (why<0 || (NSUInteger)why>=reason.count) why=1;
    float pair[2]; uint64_t packed=gPadPosXY; memcpy(pair,&packed,sizeof(pair));
    return [NSString stringWithFormat:@"91 %@ · 判定 %lld  候选 %lld\n89 %@ · 站点 %lld / %lld\n候选垫 %d · 调用 %lld\nF0 %d · 总计 %lld  符合 %lld  换盒 %lld\n类拒绝 %lld  盒拒绝 %lld\n垫 %.2f / %.2f · 距离 %.2f\n上次半轴 %.2f / %.2f / %.2f\nP+0 读回 %lld  失败 %lld\n步长 %.2f · 熔断 %lld · %@",
        sFH91?@"已装":@"未装",(long long)gP3JudgSeq,(long long)gP3LastCands,
        gP3Slot89Installed?@"已装":@"未装",(long long)gP3HitCount,(long long)gP3TotalCount,
        pads,hits,(int)gSlotF0Installed,(long long)gSlotF0Total,(long long)gBoxLRHit,(long long)gBoxSwapCount,
        (long long)gF0ClassGuardTrip,(long long)gBoxGuardTrip,pair[0],pair[1],.01*__atomic_load_n(&sFHRange100,__ATOMIC_RELAXED),
        .01*__atomic_load_n(&sFHLastBox100[0],__ATOMIC_RELAXED),.01*__atomic_load_n(&sFHLastBox100[1],__ATOMIC_RELAXED),.01*__atomic_load_n(&sFHLastBox100[2],__ATOMIC_RELAXED),
        (long long)gF19WriteCount,(long long)gF19WriteRbFail,.01*__atomic_load_n(&sFHLastStep100,__ATOMIC_RELAXED),
        (long long)gF19BreakerCount,reason[(NSUInteger)why]];
}

NSString *FHGameHookStatus(void) {
    NSString *prefix = [NSString stringWithFormat:@"开关=%@ · R=%.1f",
                        FHEnabled() ? @"开" : @"关", (double)FHP3Radius()];
    if (gInstalled) {
        return [NSString stringWithFormat:
                @"%@ · v6-R31-FH-QC · slot91 调用 %d 次 · d60 调用 %lld 次 · 待配对=%d · %@",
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
        [s appendFormat:@"P3.14：开关A碰撞箱=%s · F0=%d · 宽(X/Z)=%.2f · 高(Y)=%.2f · 窄相垫安装=%d · BlockSource类守卫拦截=%lld\n",
                         gF0BoxOn ? "开" : "关", (int)gF0Enable, (double)gF0BoxW, (double)gF0BoxH,
                         (int)gPadInstallEnable, (long long)gF0ClassGuardTrip];
        [s appendFormat:@"  穿体扫掠：膨胀生效帧=%lld · 位移截断=%lld · 防护态=%s\n",
                         (long long)gF0SweepFrames, (long long)gF0SweepGuardTripped,
                         (gF0BoxOn && (gF0BoxW > 0.0f || gF0BoxH > 0.0f)) ? "生效" : "关闭"];
        long long hits = 0, r1 = 0, r0 = 0;
        int n = 0;
        for (int i = 0; i < FH_PAD_MAX; i++) {
            if (!gPadInstalled[i]) continue;
            n++;
            hits += *gPadHitsPtrs[i];
            r1   += *gPadRet1Ptrs[i];
            r0   += *gPadRet0Ptrs[i];
        }
        [s appendFormat:@"P3.12 窄相垫：R=%.2f · 垫=±%.2f · 使能=%d · 已装=%d/%d · 尝试=%lld 失败=%lld\n",
                         (double)FHP3Radius(), (double)gPadPos, gPadEnable, n, FH_PAD_MAX,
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

    // F-14/F-18 目标分类（宽口径：玩家/生物/fallback 入池，玩家优先；自身/其他排除）
    [s appendFormat:@"F-18 分类：玩家=%lld · 生物=%lld · 容错入池=%lld · 自身=%lld · 其他=%lld · 读取失败跳过=%lld\n",
                    (long long)gSelPlayerSeen, (long long)gSelMobSeen,
                    (long long)gSelFallbackSeen, (long long)gSelLocalSeen,
                    (long long)gSelOtherSeen, (long long)gSelCandUnreadable];
    [s appendFormat:@"F-18 玩家层=%p(%s) · 距²=%.2f · 半盒=(%.2f,%.2f,%.2f) 盒=%s\n",
                    gF18TargetPlayer, gF18TargetName[0] ? gF18TargetName : "?",
                    (double)gF18TargetDist2,
                    (double)gF18TargetHalf[0], (double)gF18TargetHalf[1], (double)gF18TargetHalf[2],
                    gF18TargetBoxOk ? "有效" : "无"];
    [s appendFormat:@"F-18 生物层=%p(%s) · 距²=%.2f · 半盒=(%.2f,%.2f,%.2f) 盒=%s · 策略应选=%s\n",
                    gF18TargetMob, gF18MobName[0] ? gF18MobName : "?",
                    (double)gF18MobDist2,
                    (double)gF18MobHalf[0], (double)gF18MobHalf[1], (double)gF18MobHalf[2],
                    gF18MobBoxOk ? "有效" : "无", FHTargetClassName(FHSelectionPolicy())];
    [s appendFormat:@"F-18 候选AABB记录：有效累计=%lld · 非法/缺盒=%lld\n",
                    (long long)gCandBoxRecorded, (long long)gCandBoxBad];
    // F-19 强制吸附（R106：写 P+0 Vec3，读回校验；本轮：叠加目标 AABB 半径/提前量）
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
        [s appendFormat:@"  目标坐标(盒心+0x290)=(%.2f, %.2f, %.2f) · 钩子坐标(写前,P+0)=(%s%.2f, %.2f, %.2f)\n",
                        (double)gF19TargetCenter[0], (double)gF19TargetCenter[1], (double)gF19TargetCenter[2],
                        gF19HookPosOk ? "" : "缺读 ",
                        (double)gF19HookPos[0], (double)gF19HookPos[1], (double)gF19HookPos[2]];
        [s appendFormat:@"  目标AABB：盒=%s · 半盒=(%.2f,%.2f,%.2f) · 半径=%.2f · 钩到盒面=%.2f · 提前量=%.2f · 截停保持=%lld\n",
                        gF19TargetBoxOk ? "有效" : "无/开关A关",
                        (double)gF19TargetHalf[0], (double)gF19TargetHalf[1], (double)gF19TargetHalf[2],
                        (double)gF19BoxRadius, (double)gF19BoxGap,
                        (double)FH19_BOX_LEAD, (long long)gF19BoxLeadClamp];
        [s appendFormat:@"  写回：成功=%lld · 跳过无目标=%lld · 跳过坐标非法=%lld · 读回失败回滚=%lld · 位移钳制=%lld\n",
                        (long long)gF19WriteCount, (long long)gF19WriteSkipNoTgt,
                        (long long)gF19WriteSkipBadCoord, (long long)gF19WriteRbFail,
                        (long long)gF19ClampCount];
        [s appendFormat:@"  熔断：本竿%s · 故障累计=%lld · 熔断触发=%lld · 透传帧=%lld\n",
                        gF19BreakerTripped ? "禁用" : "启用",
                        (long long)gF19FaultCount, (long long)gF19BreakerCount,
                        (long long)gF19PassiveFrames];
        // homing 暴力追击：开关B状态 + 实际走通路线 + 重新瞄准/掉头计数。
        const char *hRoute = gHomingRoute == 1 ? "a·瞄准点" :
                             gHomingRoute == 2 ? "b·速度" :
                             gHomingRoute == 3 ? "c·位置snap" : "未干预";
        [s appendFormat:@"  homing：开关B=%s · 开关A(盒半径)=%s · 路线=%s · 追击帧=%lld · 重新瞄准=%lld · 掉头=%lld\n",
                        gHomingOn ? "开" : "关", gF0BoxOn ? "开" : "关", hRoute,
                        (long long)gHomingFrames, (long long)gHomingReaims,
                        (long long)gHomingTurnarounds];
        // ── 取证字段：本帧入半径 / 命中兜底写 / 源坐标校验失败 / 追击累计帧 / 帧数熔断 / 变体 ──
        [s appendFormat:@"  取证：本帧入半径=%d · 命中兜底写=%lld · 源坐标校验失败=%lld · 追击帧=%lld · 帧数熔断=%s(触发%lld)\n",
                        gF19InLock, (long long)gF19HitFallbackWrite,
                        (long long)gF19SrcRangeFail, (long long)gF19ChaseFrames,
                        gF19FrameBreakerTripped ? "禁用" : "启用",
                        (long long)gF19FrameBreakerCount];
#if FH19_SNAP_DEFAULT
        [s appendFormat:@"  变体：snap 开（坐标追击 · 命中兜底禁用）\n"];
#else
        [s appendFormat:@"  变体：snap 关（F0 宽盒为主力 · 纯原版追击）\n"];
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
            [s appendFormat:@"  钩位置(P+0): %.3f %.3f %.3f\n",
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
        for (int i = 0; i < FH_CAND_BOX_SLOTS; i++) {
            if (!gCandBoxRecs[i].valid) continue;
            [s appendFormat:@"  候选盒[%d] 实体=%p 心=(%.2f,%.2f,%.2f) 半=(%.2f,%.2f,%.2f)\n",
                            i, (void *)(uintptr_t)gCandBoxRecs[i].entity,
                            (double)gCandBoxRecs[i].center[0], (double)gCandBoxRecs[i].center[1],
                            (double)gCandBoxRecs[i].center[2],
                            (double)gCandBoxRecs[i].half[0], (double)gCandBoxRecs[i].half[1],
                            (double)gCandBoxRecs[i].half[2]];
        }
        if (gF19PosRingN > 0) {
            [s appendFormat:@"  F-19 位置环 %d/%d 帧（P+0，差分对账用）：\n",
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
