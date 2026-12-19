// FHCommon.m —— 全局设置与状态
#import "FHCommon.h"
#import "FHFloatWindow.h"
#import "FHGameHook.h"
#include <stdatomic.h>

// 热修 v2 持久化键：旧键 fh_hook_enabled / fh_hook_range / fh_p3_radius 一律不读不写，
// 杜绝旧存档残留 OFF 或 R=0 在新版语义下杀死增强链路。
static NSString *const kKeyEnabledV2 = @"fh_hook_enabled_v2";
static NSString *const kKeyRadiusV2    = @"fh_p3_radius_v2";
// F0 宽相盒宽/高（版本化新键；旧键不读，避免污染）。
static NSString *const kKeyF0BoxW     = @"fh_f0_box_w";
static NSString *const kKeyF0BoxH     = @"fh_f0_box_h";
// 双开关：碰撞箱增强默认开；追踪吸附默认关。
static NSString *const kKeyF0BoxOn     = @"fh_f0_box_enabled_v2"; // R111：新键避免旧存档关闭值导致碰撞箱无声关闭
static NSString *const kKeyHomingOn    = @"fh_homing_enabled_v2"; // R111：新键默认开，修复旧存档关闭导致吸附无效

static _Atomic bool  gEnabled = true;
// R32：范围只存一份后端半径 gRadius。旧版 gRange / gP3Radius 双份并存，
// 悬浮窗滑杆写 gRange、判定链读 gP3Radius → 调大无感（F-8 根因之一）。
// 两个读者（FHRange / FHP3Radius）、两个写者（FHSetRange / FHSetP3Radius）
// 全部落到同一原子变量，任一 UI 改值都真正传导到抓取判定。
static _Atomic float gRadius  = 0.0f;
// F0 宽相盒宽/高（X/Z 半宽、Y 半高），独立于窄相垫 R。
static _Atomic float gF0W     = FH_F0_W_DEFAULT;
static _Atomic float gF0H     = FH_F0_H_DEFAULT;
// 双开关：碰撞箱增强 ON；追踪吸附 OFF。
static _Atomic bool  gF0BoxOn  = true;
static _Atomic bool  gHomingOn = false;
static NSString *gStatus = nil;

static float FHClampRadius(float v) {
    // R=0 必须可达（= 与原版逐位一致的纯透传对照）；>0 才夹紧到 [FH_MIN_RANGE, FH_MAX_RANGE]。
    if (!(v > 0.0f)) return 0.0f;
    if (v < FH_MIN_RANGE) v = FH_MIN_RANGE;
    if (v > FH_MAX_RANGE) v = FH_MAX_RANGE;
    return v;
}

static float FHClampF0W(float v) {
    if (!(v > 0.0f)) v = FH_F0_W_DEFAULT;
    if (v < FH_F0_W_MIN) v = FH_F0_W_MIN;
    if (v > FH_F0_W_MAX) v = FH_F0_W_MAX;
    return v;
}

static float FHClampF0H(float v) {
    if (!(v > 0.0f)) v = FH_F0_H_DEFAULT;
    if (v < FH_F0_H_MIN) v = FH_F0_H_MIN;
    if (v > FH_F0_H_MAX) v = FH_F0_H_MAX;
    return v;
}

void FHLoadSettings(void) {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    // 总开关：v2 键缺失默认 ON；旧键不读。
    BOOL en = YES;
    if ([d objectForKey:kKeyEnabledV2]) {
        en = [d boolForKey:kKeyEnabledV2];
    }
    atomic_store(&gEnabled, en ? true : false);

    // 半径：v2 键缺失或 ==0 → 落默认 FH_DEFAULT_RADIUS 并写回；
    // 新语义下 ON+0 不合法，要原版请关总开关（OFF 承担纯透传语义）。
    float v = FH_DEFAULT_RADIUS;
    if ([d objectForKey:kKeyRadiusV2]) {
        v = [d floatForKey:kKeyRadiusV2];
    }
    if (!(v > 0.0f)) v = FH_DEFAULT_RADIUS;
    atomic_store(&gRadius, FHClampRadius(v));

    // F0 宽/高：键缺失或非法 → 落各自默认；旧档不迁移。
    float w = FH_F0_W_DEFAULT, h = FH_F0_H_DEFAULT;
    if ([d objectForKey:kKeyF0BoxW]) w = [d floatForKey:kKeyF0BoxW];
    if ([d objectForKey:kKeyF0BoxH]) h = [d floatForKey:kKeyF0BoxH];
    atomic_store(&gF0W, FHClampF0W(w));
    atomic_store(&gF0H, FHClampF0H(h));

    // 双开关：碰撞箱默认开；追踪吸附默认关。旧键不读。
    atomic_store(&gF0BoxOn, [d objectForKey:kKeyF0BoxOn] ? [d boolForKey:kKeyF0BoxOn] : true);
    atomic_store(&gHomingOn, [d objectForKey:kKeyHomingOn] ? [d boolForKey:kKeyHomingOn] : true); // R110：追踪吸附默认开（用户要求吸附生效）
    FHSaveSettings();
}

void FHSaveSettings(void) {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    [d setBool:atomic_load(&gEnabled) forKey:kKeyEnabledV2];
    [d setFloat:atomic_load(&gRadius) forKey:kKeyRadiusV2];
    [d setFloat:atomic_load(&gF0W) forKey:kKeyF0BoxW];
    [d setFloat:atomic_load(&gF0H) forKey:kKeyF0BoxH];
    [d setBool:atomic_load(&gF0BoxOn) forKey:kKeyF0BoxOn];
    [d setBool:atomic_load(&gHomingOn) forKey:kKeyHomingOn];
    [d synchronize];
}

BOOL FHEnabled(void) { return atomic_load(&gEnabled) ? YES : NO; }

void FHSetEnabled(BOOL v) {
    atomic_store(&gEnabled, v ? true : false);
    FHSaveSettings();
    FHGameHookRefresh();
}

float FHRange(void) { return atomic_load(&gRadius); }

void FHSetRange(float v) {
    atomic_store(&gRadius, FHClampRadius(v));
    FHSaveSettings();
    FHGameHookRefresh();
}

float FHP3Radius(void) { return atomic_load(&gRadius); }

void FHSetP3Radius(float v) {
    atomic_store(&gRadius, FHClampRadius(v));
    FHSaveSettings();
    FHGameHookRefresh();
}

float FHGetF0BoxW(void) { return atomic_load(&gF0W); }

void FHSetF0BoxW(float v) {
    atomic_store(&gF0W, FHClampF0W(v));
    FHSaveSettings();
    FHGameHookRefresh();
}

float FHGetF0BoxH(void) { return atomic_load(&gF0H); }

void FHSetF0BoxH(float v) {
    atomic_store(&gF0H, FHClampF0H(v));
    FHSaveSettings();
    FHGameHookRefresh();
}

BOOL FHF0BoxEnabled(void) { return atomic_load(&gF0BoxOn) ? YES : NO; }

void FHSetF0BoxEnabled(BOOL v) {
    atomic_store(&gF0BoxOn, v ? true : false);
    FHSaveSettings();
    FHGameHookRefresh();
}

BOOL FHHomingEnabled(void) { return atomic_load(&gHomingOn) ? YES : NO; }

void FHSetHomingEnabled(BOOL v) {
    atomic_store(&gHomingOn, v ? true : false);
    FHSaveSettings();
    FHGameHookRefresh();
}

NSString *FHStatusText(void) {
    @synchronized ([NSString class]) {
        NSString *base = gStatus ?: @"初始化中…";
        return [NSString stringWithFormat:@"开关=%@ · R=%.1f · %@",
                FHEnabled() ? @"开" : @"关", (double)FHRange(), base];
    }
}

void FHSetStatusText(NSString *s) {
    @synchronized ([NSString class]) { gStatus = [s copy]; }
    FHFloatWindowRefreshStatus();
}
