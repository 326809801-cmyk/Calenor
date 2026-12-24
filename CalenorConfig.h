// CalenorConfig.h — 独立 plist 配置持久化（原子写 + 0.5s 防抖）。
// 设计：注入到宿主 App 后写入其沙盒 Documents/YiXiang_Tools/config.plist，
// 不污染宿主 NSUserDefaults 域；悬浮球位置首次回退读旧 FB_X/FB_Y（不删旧键）。
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

@interface CalenorConfig : NSObject

+ (instancetype)shared;

@property (nonatomic, copy, readonly) NSString *configDir;
@property (nonatomic, copy, readonly) NSString *plistPath;
// 宿主沙盒 Documents 目录（崩溃日志/preopen 落盘基准路径之一）。
@property (nonatomic, copy, readonly) NSString *documentsDir;
// R32：Files「我的 iPhone」根目录可见的 CalenorLogs 目录（/var/mobile/Documents/CalenorLogs）；
// 首次访问创建。崩溃日志 + preopen 标记双写到此目录。
+ (NSString *)logsDirectory;
// v1.9.1：配置变更版本号（每次写入自增；供热路径缓存判脏，避免每帧查字典）
@property (nonatomic, assign, readonly) NSUInteger configVersion;

- (nullable id)objectForKey:(NSString *)key default:(nullable id)def;
- (BOOL)boolForKey:(NSString *)key default:(BOOL)def;
- (CGFloat)floatForKey:(NSString *)key default:(CGFloat)def;
- (NSInteger)integerForKey:(NSString *)key default:(NSInteger)def;
- (void)setObject:(nullable id)value forKey:(NSString *)key;
- (void)setBool:(BOOL)value forKey:(NSString *)key;
- (void)setFloat:(CGFloat)value forKey:(NSString *)key;
- (void)setInteger:(NSInteger)value forKey:(NSString *)key;
- (void)saveNow;

// 全局开关
@property (nonatomic, assign) BOOL pluginDisabled;   // 完全禁用：constructor 短路，不显示/不 hook/不定时器
@property (nonatomic, assign) BOOL perfMode;         // 高性能模式：停动画、进一步降频
@property (nonatomic, assign) BOOL logEnabled;        // 设备端性能日志（默认关）

// R26 毛玻璃两档（配置键 ui_glass_tier，NSInteger）：
//   0 = 更通透（最薄系统材质 + 低蒙版 + 弱勾边/高光 + 阴影减淡）—— P2 拍板默认档
//   1 = 更磨砂（厚系统材质 + 奶雾蒙版 + 强勾边/高光 + 阴影加深）
// 仅在毛玻璃总开关 ui_glass_on 打开时生效；越界/脏值钳制回 0（最通透）。
@property (nonatomic, assign) NSInteger glassTier;

// FPS
@property (nonatomic, assign) BOOL fpsEnabled;
@property (nonatomic, assign) CGFloat fpsX;           // <0 表示未保存→用默认顶部居中
@property (nonatomic, assign) CGFloat fpsY;
@property (nonatomic, assign) CGFloat fpsScale;       // 0.8~2.2
@property (nonatomic, assign) CGFloat fpsRefreshHz;   // 0.5~2.0，默认 1.0

// CPS
@property (nonatomic, assign) BOOL cpsEnabled;
@property (nonatomic, assign) CGFloat cpsX;
@property (nonatomic, assign) CGFloat cpsY;
@property (nonatomic, assign) CGFloat cpsScale;       // 0.7~2.2
@property (nonatomic, assign) NSInteger cpsColorMode; // 0=炫彩查表(默认) 1=纯白

// 音乐窗
@property (nonatomic, assign) CGFloat musicX;
@property (nonatomic, assign) CGFloat musicY;

// v1.1.0 主面板 UI 偏好（仅界面状态，不影响注入/HUD 采集）
@property (nonatomic, assign) BOOL menuGlassOn;    // 主面板毛玻璃，默认 NO
@property (nonatomic, assign) BOOL menuSnowOn;     // 主面板飘雪偏好，默认 YES；雪随面板 show/dismiss 起停
@property (nonatomic, assign) CGFloat menuXRatio;  // 卡片中心 X / 屏幕宽；<=0 表示未保存
@property (nonatomic, assign) CGFloat menuYRatio;  // 卡片中心 Y / 屏幕高；<=0 表示未保存
@property (nonatomic, assign) CGFloat menuWRatio;  // 卡片宽比例（持久化通道，本轮按设备规则给默认）
@property (nonatomic, assign) CGFloat menuHRatio;  // 卡片高比例

// v1.2.0 视觉美化：两个“全屏效果”，独立于控制面板自身背景毛玻璃；关闭即销毁 window/渲染，不常驻耗电。
@property (nonatomic, assign) BOOL fxSnowOn;        // 全屏飘雪（位于所有悬浮窗最上层，但整窗触摸穿透），默认 NO

#pragma mark - 3D 歌词（启用状态由 CalenorLyricMode 管理）
@property (nonatomic, assign) CGFloat worldLyricsScale;  // 单字尺寸（世界单位）
@property (nonatomic, assign) CGFloat worldLyricsYaw;    // 整句绕世界 Y 轴朝向（弧度）
@property (nonatomic, assign) NSInteger worldLyricsColor;// 0 白 / 1 紫 / 2 青
@property (nonatomic, assign) BOOL worldLyricsGlow;      // 文字描边加强；LH1 默认关，不使用阴影离屏
@property (nonatomic, assign) CGFloat worldLyricsEnter;  // 入场缓动时长（秒）
@property (nonatomic, assign) CGFloat worldLyricsExit;   // 离场缓动时长（秒）
@property (nonatomic, assign) CGFloat worldLyricsBreath; // 呼吸周期（秒，0=关）
@property (nonatomic, assign) CGFloat worldLyricsFadeNear; // 景深淡出起点（世界单位）
@property (nonatomic, assign) CGFloat worldLyricsFadeFar;  // 景深淡出终点（超过即不提交）
@property (nonatomic, assign) CGFloat worldLyricsOffX;     // R5：水平偏移（方块，相机系右为正，钳制 ±6）
@property (nonatomic, assign) CGFloat worldLyricsOffY;     // R109：垂直手动偏移 ±6，默认 0=正对准星
@property (nonatomic, assign) CGFloat worldLyricsBaseDist; // R5：与玩家距离（方块，2...20）
@property (nonatomic, assign) CGFloat worldLyricsBlockHeight; // R4：世界字高（格），0.35...1.00，默认 0.60
@property (nonatomic, assign) CGFloat worldLyricsFollow;   // R109：已废弃（固定世界锁定，读取时忽略，保留键兼容）
@property (nonatomic, assign) BOOL worldLyricsRandomSpawn;  // 默认关：准星正中；开：六槽（左上/左中/左下/右上/右中/右下）随机
@property (nonatomic, assign) BOOL worldLyricsCameraLocked; // R157：默认 YES=本地固定相机（不随走路/转视角漂移）；NO=旧世界锁定
@property (nonatomic, assign) CGFloat worldLyricsRandomRange; // 随机位置范围 0...1（围绕准星缩放），默认 0.5
@property (nonatomic, assign) BOOL worldLyricsBreathOn; // LH1 默认关；开启后为连续缩放/浮动动画
/// 恢复排版与外观；不改互斥显示模式、也不改其它 HUD 设置。
- (void)resetLyricDisplayPreferences;

@property (nonatomic, assign) BOOL fxBlurOn;       // 全屏白色轻透毛玻璃（游戏画面之上、插件 HUD/面板之下，触摸穿透），默认 NO
@property (nonatomic, copy) NSString *fxSnowHex;    // 雪花颜色，RRGGBB 十六进制字符串；默认 FFFFFF

// v1.2.0 CPS 触屏精准统计：攻击(左)/放置(右)归一化热区（相对游戏全屏 window 的 bounds）；width<=0 视为未校准。
@property (nonatomic, assign) CGRect cpsLeftZone;
@property (nonatomic, assign) CGRect cpsRightZone;

// v1.2.0 面板布局迁移版本：低于 2 时一次性清掉 v1.1.0 落盘的旧默认宽/高比例，让本轮“微放大”默认值生效（不清拖动位置 x/y）。
@property (nonatomic, assign) NSInteger menuLayoutVer;

// 悬浮球位置（新 plist；首次回退旧 NSUserDefaults FB_X/FB_Y）
- (CGPoint)ballPosition; // CGPointZero 表示无任何保存
- (void)setBallPosition:(CGPoint)p;

@end

// 轻量日志：仅当 logEnabled=YES 时 NSLog，避免正常使用产生 I/O 开销。
void CalenorLog(NSString *format, ...);
BOOL CalenorLogEnabled(void);

NS_ASSUME_NONNULL_END
