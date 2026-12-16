// CalenorMod.h — 我的世界音乐播放插件 · 定向魔改公共头（不改变 Theos 构建标识/产物名/LC_ID）
// 仅放跨模块通用定义与配置头；各模块内部接口在各自 *.h。
#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import "CalenorConfig.h"

// Expand a renamed class token before stringifying it for Objective-C reflection.
#define CLN_RUNTIME_CLASS_IMPL(T) @#T
#define CLN_RUNTIME_CLASS(T) CLN_RUNTIME_CLASS_IMPL(T)
#ifndef CLN_PRIVATE_CLASS_PREFIX
#define CLN_PRIVATE_CLASS_PREFIX @"Calenor"
#define CLN_PRIVATE_BALL_PREFIX @"FloatingBall"
#endif

// v1.1.2-diag：在 v1.1.1-hotfix 基础上仅做 P0 触控取证增量——
// ①面板内“触控诊断”只读页（窗口层级/keyWindow/球窗 hitTest 采样/hook 状态/手势列表，可复制）；
// ②“仅下次启动隐藏悬浮球”一次性 A/B 实验标记（启动消费后自动清回 NO，避免无入口死锁）；
// ③应用户要求删除 CPS 行左侧“校准”按钮（校准器与已存热区保留生效）；④球窗 hitTest 前 20 次 L5 日志。
// 红线不变：TWEAK_NAME=Calenor、产物 Calenor.dylib、ARCHS、LC_ID 与注入/Filter/Hook 入口均不改；
// 不做推测性球窗小窗化（须等真机 A/B 坐实根因 #1）；面板 UI 重做/在线音乐/歌词仍在后续版本。
// v1.1.3-clean：①应用户最终决定，资源注入器“UI 入口 + Calenor.m 底层全部代码（MainViewController/五大 VC/注入辅助/CalenorHUD/专属常量）”物理删除；
// ②关于页 QQ 号支持点按号码本身复制并轻提示（原有复制按钮保留）；③保留 v1.1.2 触控诊断页与一次性隐藏球实验、CPS 校准按钮删除。
// v1.2.0-ui-preview.1（build_ui_preview 分支）：面板内容层整体重构为五页控制台（首页/辅助功能/视觉美化/音乐占位/关于），
// 左侧窄导航 + 同一容器淡入位移转场；CalenorTheme 浅白液态玻璃四档；CalenorVisualFX 柔光飘雪/全屏毛玻璃实现（默认关、穿透、关闭释放）；
// 辅助功能页新增 FPS/CPS 大小滑杆（接既有 fpsScale/cpsScale 通道）。CPS 统计逻辑未改，触控 P0 未结案，未真机验收。
// v1.2.0-ui-preview.2：①液态玻璃对齐参考图（蒙版大幅减薄更透）+玻璃强度滑杆+强调色加紫罗兰（6 预设）；
// ②面板默认加大（iPad 0.88×0.80，旧默认存量值自动迁移）+改名"曜白控制台"+进入音乐页面板跳转放大（音乐模式）；
// ③关于页只留作者信息；④CPS 修复：精确模式（默认开）只统计校准热区内点击、未校准显示"--"，恢复两步校准入口；
// ⑤FPS 看门狗兜底刷新（修复偶发不刷新）+FPS/CPS 默认字号调大；⑥性能模式强化（关转场+粒子降帧，诚实标注只降插件开销）；
// ⑦音乐页升级为音乐 HUD 设置雏形：灵动岛液态玻璃预览（分离双胶囊/整体胶囊），标注来源网易云音乐版权归网易云音乐所有。
// v1.2.0-ui-preview.3（玻璃专项包，CPS/FPS/触控/窗口生命周期代码只读未动）：
// ①玻璃 Token 按 Muonium 浅白参考图重标定：veil 标准 0.10→0.08 / 轻透 0.16→0.14 / 通透 0.05→0.03，亮边 0.50→0.55，
//   内容卡 0.58→0.50，面板外遮罩 0.35→0.20；行标题加白色文字微阴影保暗底对比；灵动岛胶囊同向减薄对齐。
// ②产品显示名 Lumen（音乐模块 Lumen Music），仅用户可见层改名，工程标识 Calenor_* 不变；③音乐页分区改名「播放 HUD 设置」。
// v1.3.0-m1（M1 登录会话包）：①新增 CalenorMusicAuth——WKWebView 官方登录页（music.163.com/login，扫码/短信/滑块官方承接），
//   cookie observer+导航双通道检测 MUSIC_U，命中后 163 域 cookie 打包仅存 Keychain（非持久 web 数据仓库，零本地残留）；
//   退出登录删 Keychain 清缓存；冷启恢复+打开音乐页懒验证；/api/nuser/account/get 读真实昵称/会员，凭证失效自动清除不假装在线。
// ②音乐页「建设中」卡替换为「网易云账号」卡（登录/退出按钮、真实状态显示）。
// ③玻璃侧仍带 v4 参数（蒙版 0.06/0.03/0、内容卡白 0.10、遮罩 0.10、面板圆角 20、灵动岛 0.04）；Metal Liquid Glass 后续独立包。
// ④CPS/FPS/触控/窗口生命周期代码只读未动。
// v1.4.0-lg1（Metal 液态玻璃 A 方案）：CalenorLiquidGlass——静态截屏纹理+SDF 折射着色（非连续渲染，
//   三档+总开关+强度复用玻璃强度滑杆；截屏失败自动回退 CalenorTheme 系统材质；关面板即释放纹理）。
// v1.5.0-music（音乐内核 M2-M4 + 工作台）：CalenorNemCrypto（weapi 签名，NIST AES 自测）、
//   CalenorNemApi（超时/退避/去抖/凭证注入；推荐/榜单/热搜/搜索/账号歌单/歌单详情/歌曲URL/歌词）、
//   CalenorPlayerEngine（AVPlayer 状态机+mixWithOthers 混音+中断暂停+1Hz 节流）、
//   CalenorPlaybackStore（全局唯一播放状态源，含逐行歌词）、CalenorMusicWorkbench（左导航+内容+底部播放条，
//   结构按用户示例图复刻；登录/灵动岛设置内置；M1 懒验证保留）。
//   红线：标准音质、免费可播即播、无版权/VIP 曲目如实提示，绝不绕过；凭证只进请求头，禁日志。
// r8：旧 2.5D CalenorSpatialLyrics 已从交付源码移除；PlaybackStore 歌词上下文与 NemApi 私人FM/漫游/电台播客保留。
// v1.7.0-final（20261121 音乐 UI 最终版 + 液态玻璃根因修复）：
//  1. 修复 v1.6.1 懒构建时序 bug（先 showTab 后设 frame）——真机音乐页"没有播放入口"的元凶；
//  2. 液态玻璃根因修复：drawViewHierarchy 抓不到 MC 的 Metal 画面 → 改 CGWindowList 系统级截屏真折射；
//     失败不再永久降级（每次开面板重试）；回退路径追加 CSS 式液态收尾层（高光/亮边/内阴影）；
//  3. 玻璃强度滑杆全路径真实生效；灵动岛/悬浮球/播放条/设置 chip 全部上液态收尾；
//  4. 音乐工作台：右上角「←」退回控制台首页；首页「欢迎来到 Lumen·音乐来源·网易云」；详情页补 Coverflow 按钮（v1.9.0 已按用户要求移除）；
//  5. 音乐 HUD 设置按示例图3重做：左分类（3D 歌词/灵动岛）+ 右设置项（搜索实时过滤+常用+全部+恢复默认）+ 顶部当前播放；
//     入口移至工作台左下角；音乐设置与辅助功能彻底分流；
//  6. 灵动岛新增：大小缩放 0.75×–1.3×、垂直位置偏移、液态玻璃开关（开=液态质感，关=毛玻璃）；
//  7. 悬浮球播放音乐时显示专辑封面（空闲还原自定义头像）。
// 2026-11-23 r3：取消存活（fingerIndex 槽位 5、跟踪丢失模式、30s 防失控、逐击穿透门）、液态玻璃可用性放宽。
#define Calenor_DEB_VERSION @"1.9.20-53-R32E" // R32E：启动页触控/动画 + 漫游35项 + 歌单全量 + 浮岛底栏
#define Calenor_MOD_VERSION @"1.9.20.20261213R32E" // R32E：UI 导航标签版本


// 统一视觉常量：R5 主面板浅白液态玻璃；调试日志浮层保留深底例外。
static inline UIColor *CalenorPanelBackgroundColor(void) {
    return [UIColor colorWithRed:(244.0/255.0) green:(246.0/255.0) blue:(250.0/255.0) alpha:0.54];
}
static inline UIColor *CalenorPanelBorderColor(void) {
    return [UIColor colorWithWhite:1.0 alpha:0.12];
}
// v1.1.0 UI 专项统一强调色（克制青蓝，用于开关 onTint 与主按钮，不使用大面积紫）。
static inline UIColor *CalenorAccentColor(void) {
    return [UIColor colorWithRed:0.24 green:0.60 blue:0.92 alpha:1.0];
}
static inline UIColor *CalenorAccentStrongColor(void) {
    return [UIColor colorWithRed:0.15 green:0.40 blue:0.68 alpha:0.95];
}
// FPS/CPS 等悬浮文字的轻投影（文字绘制阴影，非 layer.shadow，避免离屏合成）。
static inline NSShadow *CalenorTextShadow(void) {
    NSShadow *s = [NSShadow new];
    s.shadowColor = [UIColor colorWithWhite:0 alpha:0.65];
    s.shadowOffset = CGSizeMake(0, 1);
    s.shadowBlurRadius = 1.0;
    return s;
}
