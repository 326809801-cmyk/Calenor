// CalenorDangoDialogs.m — DangoMusic v1.7.5（tag 93286a4）源码级 1:1 等价转译（命令式逐帧绘制）
// 对应源码分区（基线 v1.7.5，scratch/DangoMusic-175）：
//   common/ui/.../musicui/LoginDialog.kt(216) · musicui/PartyPage.kt(292)
//   common/core/.../party/ListenParty.kt · PartyProxy.kt · PartyTransport.kt（读取面最小静态镜像）
// 红线：不合并循环 / 不提取源码不存在的公共函数 / 不改调用顺序 / 不简化分支；写死坐标/尺寸/颜色/偏移/时序照搬；
//       保留全部矩阵 push/pop 与裁剪；每段标注 `// [MAP] <LoginDialog.kt|PartyPage.kt>:<起-止> <函数名>()（v1.7.5）`。
// 平台差异点（[DIFF] 就地标注，清单见 src/audit/映射-登录一起听.md）：
//   D-QR   无二维码登录后端（CalenorNemApi 无扫码登录接口）；UI 结构/尺寸/动画照源码，图片区画源码占位样式，
//          入口桥接项目既有登录承接（CalenorMusicAuth.presentLoginOnWindow:completion:，等价 Data.h DgAccount.openLoginFromView:）；
//          uploadQr/uploadLite 保留调用时序、空转。
//   D-PARTY 无 Firebase/房间后端；本文件内最小静态 DgListenParty（role=NONE、members 空、code 空），
//          创建/加入动作用 DgLibrary.showTemporaryStatus: 显示源码对应提示；离开/重同步/成员控制为保留时序的空转。
//   D-KEY  键盘路径 iOS 不可达；keyTyped 实现保留，宿主不路由。
//   D-INPUT code/proxy 输入框由宿主隐藏 UITextField 桥接；本类只维护焦点标志与 codeRect/proxyRect。
#import "CalenorDangoInternal.h"
#import "CalenorMusicAuth.h"
#import "CalenorUISfx.h" // -43 R15：登录成功 Success 落点（派对组排除不接）
#import <UIKit/UIKit.h>

// 取当前活动场景 keyWindow（与 CalenorOverlay.m CalenorActiveWindowScene 同口径；iOS 14+）
static UIWindow *DgActiveKeyWindow(void) {
    UIWindowScene *scene = nil;
    for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
        if ([s isKindOfClass:[UIWindowScene class]] &&
            s.activationState == UISceneActivationStateForegroundActive) { scene = (UIWindowScene *)s; break; }
    }
    if (!scene) {
        for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
            if ([s isKindOfClass:[UIWindowScene class]]) { scene = (UIWindowScene *)s; break; }
        }
    }
    if (!scene) return nil;
    for (UIWindow *w in scene.windows) if (w.isKeyWindow) return w;
    return scene.windows.firstObject;
}

// [DIFF D-QR] 源码二维码轮询登录；Calenor 无二维码后端 → 走项目既有官方登录承接页
// （CalenorMusicAuth.presentLoginOnWindow:completion:；成功后 refreshAll 等价 Data.m openLoginFromView: 完成回调）

NS_ASSUME_NONNULL_BEGIN

// ---------------------------------------------------------------- 源码常量镜像
// platform/Keys.kt:9-19 键码（LWJGL2 数值；iOS 无硬件键盘，保留用于不可达的 keyTyped 等价路径）
static const int DgKeyEscape     = 1;
static const int DgKeyBack       = 14;
static const int DgKeyReturn     = 28;
static const int DgKeyNumpadEnter = 156;
static const int DgKeyV          = 47;

// music/MusicSource.kt:9-10（v1.7.5）：NETEASE("netease","NetEase") QQ("qq","QQ Music") KUGOU("kugou","Kugou")
typedef NS_ENUM(NSInteger, DgMusicSource) {
    DgSourceNetEase = 0,
    DgSourceQQ      = 1,
    DgSourceKugou   = 2,
};

// music/NeteaseLogin.kt:30 State { IDLE, LOADING, WAITING, SCANNED, SUCCESS, EXPIRED, ERROR }
typedef NS_ENUM(NSInteger, DgLoginState) {
    DgLoginIdle = 0, DgLoginLoading, DgLoginWaiting, DgLoginScanned,
    DgLoginSuccess, DgLoginExpired, DgLoginError,
};

// party/ListenParty.kt:39 ListenParty.Role { NONE, HOST, MEMBER }
typedef NS_ENUM(NSInteger, DgPartyRole) {
    DgPartyRoleNone = 0, DgPartyRoleHost, DgPartyRoleMember,
};

// party/PartyProxy.kt:27 PartyProxy.Mode { SYSTEM, DIRECT, MANUAL }
typedef NS_ENUM(NSInteger, DgProxyMode) {
    DgProxySystem = 0, DgProxyDirect, DgProxyManual,
};

// party/PartyTransport.kt PartyTransport.Route { DIRECT, RELAY, RELAY_DOWN }
typedef NS_ENUM(NSInteger, DgPartyRoute) {
    DgPartyRouteDirect = 0, DgPartyRouteRelay, DgPartyRouteRelayDown,
};

static NSString *DgMusicSourceLabel(DgMusicSource s) { // MusicSource.label（MusicSource.kt:9-10）
    switch (s) {
        case DgSourceQQ:    return @"QQ Music";
        case DgSourceKugou: return @"Kugou";
        default:            return @"NetEase";
    }
}

// ================================================================================================
// [DIFF D-PARTY] party/ListenParty.kt:41 Member(uid, name, lastSeen, failedTrack) — 读取面最小镜像
// ================================================================================================
@interface DgPartyMember : NSObject
@property (nonatomic, copy)   NSString *uid;
@property (nonatomic, copy)   NSString *name;
@property (nonatomic, assign) int64_t  lastSeen;
@property (nonatomic, copy)   NSString *failedTrack;
@end
@implementation DgPartyMember
@end

// ---------------------------------------------------------------- PartyProxy.SystemInfo 读取面
@interface DgProxyInfo : NSObject
@property (nonatomic, copy, nullable) NSString *routeLabel;
@property (nonatomic, assign) BOOL pac;
@property (nonatomic, copy, nullable) NSString *error;
@end
@implementation DgProxyInfo
@end

// ================================================================================================
// [DIFF D-PARTY / D-PROXY] party/ListenParty.kt:28-70 + PartyProxy.kt 静态状态镜像（无后端，字段读取面照源码）
// 源码为 object 单例跨帧保留；本类同构为 +shared 单例。role 恒 NONE、members 空、code 空；
// transport 恒 Firebase 语义（transportIsServer=NO）、route 恒 DIRECT；Firebase.configured 恒 NO、
// ServerTransport.connected 恒 NO（源码 PartyPage.kt:54,59 分支读取面保留，分支不可达）。
// ================================================================================================
@interface DgListenParty : NSObject
+ (instancetype)shared;
@property (nonatomic, assign) DgPartyRole       role;
@property (nonatomic, copy)   NSString          *code;
@property (nonatomic, copy)   NSString          *hostName;
@property (nonatomic, copy)   NSString          *hostUid;
@property (nonatomic, copy)   NSString          *transportUid;
@property (nonatomic, copy)   NSArray<DgPartyMember *> *members;
@property (nonatomic, strong, nullable) NSNumber *memberControl; // Boolean?；旧版房主无此项 = nil
@property (nonatomic, copy)   NSString          *status;
@property (nonatomic, assign) BOOL              busy;
@property (nonatomic, assign) DgPartyRoute      route;
@property (nonatomic, assign) BOOL             transportIsServer; // transport === ServerTransport
@property (nonatomic, assign) BOOL             serverConnected;     // ServerTransport.connected
@property (nonatomic, assign) BOOL             firebaseConfigured; // Firebase.configured

// PartyProxy 静态读取面（PartyProxy.kt:50,57,111,105）
@property (nonatomic, assign) DgProxyMode     proxyMode;
@property (nonatomic, copy)   NSString       *manualAddress;
@property (nonatomic, copy)   NSString       *manualError;
@property (nonatomic, assign) BOOL            fallbackActive;

- (void)probeServer;                                  // ListenParty.probeServer()
- (void)create;                                      // ListenParty.create()
- (void)join:(NSString *)input;                       // ListenParty.join(input)
- (void)leave;                                      // ListenParty.leave()
- (void)resync;                                     // ListenParty.resync()
- (void)applyMemberControlOn:(BOOL)on;                // ListenParty.setMemberControl(!on)（改名避免与 memberControl 属性 setter 冲突）
- (void)proxySet:(DgProxyMode)mode address:(nullable NSString *)address; // PartyProxy.set(m, address)
- (void)proxyRefreshAsync;                            // PartyProxy.refreshAsync()
- (nullable DgProxyInfo *)proxySystemInfo;           // PartyProxy.systemInfo()
- (nullable NSString *)proxyParseLabel;                // PartyProxy.parseAddress(addr)?.label
@end

@implementation DgListenParty
+ (instancetype)shared {
    static DgListenParty *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [DgListenParty new];
        s.role = DgPartyRoleNone;
        s.code = @"";
        s.hostName = @"";
        s.hostUid = @"";
        s.transportUid = @"";
        s.members = @[];
        s.memberControl = nil;
        s.status = @"";
        s.busy = NO;
        s.route = DgPartyRouteDirect;
        s.transportIsServer = NO;
        s.serverConnected = NO;
        s.firebaseConfigured = NO;
        s.proxyMode = DgProxyDirect;
        s.manualAddress = @"";
        s.manualError = @"";
        s.fallbackActive = NO;
    });
    return s;
}

// [MAP] ListenParty.kt:75-80 probeServer()：后台探测当前服务器能否一起听；无后端 → 空转（保留调用时序）
- (void)probeServer { /* [DIFF D-PARTY] 无 ServerTransport 探测线程，空转 */ }

// [MAP] ListenParty.kt:165-… create()：busy/status 前置语义；无 Firebase 后端 → 源码在途提示以临时状态 toast 等价
- (void)create {
    if (self.busy || self.role != DgPartyRoleNone) return; // :166 守卫（busy||role!=NONE）
    // [DIFF D-PARTY] 源码 status="正在创建房间…" + worker 开房；Calenor 无房间后端，不改变 role，
    // 仅用源码对应提示键走 Library 临时状态（Library.showTemporaryStatus，Library.kt:230-232 等价）
    [[DgLibrary shared] showTemporaryStatus:DgI18nMessage(@"正在创建房间…") durationMs:2500];
}

// [MAP] ListenParty.kt:210-… join(input)：trim/uppercase/空码守卫；提示 "正在加入 $c …"（源码字符串插值）
- (void)join:(NSString *)input {
    NSString *c = [[input stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]] uppercaseString];
    if (self.busy || self.role != DgPartyRoleNone || c.length == 0) return; // :211 守卫
    // [DIFF D-PARTY] 源码 worker 加入房间；此处不改 role，临时状态等价源码在途提示
    NSString *msg = [NSString stringWithFormat:@"正在加入 %@ …", c];
    [[DgLibrary shared] showTemporaryStatus:DgI18nMessage(msg) durationMs:2500];
}

// [MAP] ListenParty.kt leave() / resync() / setMemberControl()：无后端 → 保留时序空转（DIFF D-PARTY）
- (void)leave    { /* 无 Firebase 房间；源码离开清理成员/监听，此处空转 */ }
- (void)resync  { /* 无同步层；源码重拉远端状态，此处空转 */ }
- (void)applyMemberControlOn:(BOOL)on { (void)on; /* 无 Firebase 写权限通道；此处空转 */ }

// [MAP] PartyProxy.kt:85-103 set(newMode, address)：持久化模式/地址、清 manualError、SYSTEM 触发探测；
// [DIFF D-PROXY] 无系统代理/手动代理后端，仅更新本地静态字段（等价源码字段写入面）
- (void)proxySet:(DgProxyMode)mode address:(nullable NSString *)address {
    self.proxyMode = mode;
    // PartyProxy.kt:87 manualAddress = address.trim().take(200)（所有模式都写；address 默认 manualAddress）
    NSString *addr = address ?: self.manualAddress;
    NSString *trimmed = [addr stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    self.manualAddress = trimmed.length > 200 ? [trimmed substringToIndex:200] : trimmed;
    self.fallbackActive = NO;   // :88 downUntil = 0L（fallback 窗口清零）
    self.manualError = @"";     // :90
    if (mode == DgProxySystem) [self proxyRefreshAsync]; // :102
}

// [MAP] PartyProxy.kt:120-… refreshAsync()：后台重探测系统代理；无后端 → 空转
- (void)proxyRefreshAsync { /* [DIFF D-PROXY] 空转 */ }

// [MAP] PartyProxy.kt:114-… systemInfo()：源码返回 SystemInfo?；静态镜像恒 nil（对应“尚未探测到”）
- (nullable DgProxyInfo *)proxySystemInfo { return nil; }

// [MAP] PartyProxy.kt:201-… parseAddress(text)?.label：无代理地址解析后端 → 恒 nil
- (nullable NSString *)proxyParseLabel { return nil; }
@end

// ================================================================================================
// [MAP] musicui/LoginDialog.kt:19-215 LoginDialog（v1.7.5）
// ================================================================================================
@interface DgLoginDialog ()
@property (nonatomic, weak)   DgScreen *screen;
@property (nonatomic, weak)   DgUi     *ui;
@property (nonatomic, strong) NSMutableArray<DgHit *> *hits; // LoginDialog.kt:21 本地命中表（不走 ui.hits 全局表）

// [MAP] LoginDialog.kt:23-32 companion object 静态字段（关掉再开还在；源码伴生对象跨实例保留）
@property (nonatomic, assign) BOOL              visible; // 契约 readonly（Internal.h:179）→ 扩展 readwrite；源码字段名 showing
@property (nonatomic, strong, nullable) UIImage *qrLoc;
@property (nonatomic, assign) int               qrUploaded;
@property (nonatomic, assign) DgMusicSource     provider;
@property (nonatomic, assign) DgMusicSource     uploadedProvider;
@property (nonatomic, strong, nullable) UIImage *liteLoc;
@property (nonatomic, assign) int               liteUploaded;

// [DIFF D-QR] 无 NeteaseLogin/NativeLogin 后端对象；源码 state/qrImage/qrVersion/message/liteImage/liteVersion/
// liteState 读取面用本地静态镜像承载，登录状态恒 Loading（源码 start() 后的在途态等价），SUCCESS 分支结构保留
@property (nonatomic, assign) DgLoginState      loginState;
@property (nonatomic, copy)   NSString          *nativeMessage;
@end

@implementation DgLoginDialog

// [MAP] LoginDialog.kt:19-21 构造：screen → ui；hits 本地命中表
- (instancetype)initWithScreen:(DgScreen *)screen {
    if (self = [super init]) {
        _screen = screen;
        _ui = screen.ui;
        _hits = [NSMutableArray array];
        _visible = NO;
        _qrLoc = nil;
        _qrUploaded = -1;
        _provider = DgSourceNetEase;       // MusicSources.selected（MusicSources.kt:38）；[DIFF] Calenor 单音源恒 NetEase
        _uploadedProvider = DgSourceNetEase;
        _liteLoc = nil;
        _liteUploaded = -1;
        _loginState = DgLoginIdle;
        _nativeMessage = @"";
    }
    return self;
}

// [MAP] LoginDialog.kt:36-40 native / state / image / dual 派生属性（读取面保留；native/dual 在单音源下不可达）
- (BOOL)isNative { return _provider != DgSourceNetEase; }
- (BOOL)isDual { return _provider == DgSourceKugou; }

// [MAP] LoginDialog.kt:42-46 open()：showing=true；provider=MusicSources.selected；native? NativeLogin.start : NeteaseLogin.start
- (void)open {
    _visible = YES;
    _provider = DgSourceNetEase; // [DIFF D-QR] MusicSources.selected 桥接：Calenor 仅网易云音源
    // [DIFF D-QR] 源码 NativeLogin.start(provider)/NeteaseLogin.start() 发起二维码轮询；无后端 → 状态置 Loading（在途）
    _loginState = DgLoginLoading;
}

// [MAP] LoginDialog.kt:48-51 close()：showing=false；native? NativeLogin.cancel : NeteaseLogin.cancel
- (void)close {
    _visible = NO;
    // [DIFF D-QR] 源码 cancel() 结束轮询/会话；无后端 → 空转（保留调用时序：close 先于 cancel 语义位置）
}

// R34：原生登录承接完成后必须关闭 Dango 登录层并刷新账号，否则二维码占位层会永远挡住。
- (void)bridgeLogin {
    __weak typeof(self) weakSelf = self;
    UIWindow *w = DgActiveKeyWindow();
    [[CalenorMusicAuth shared] presentLoginOnWindow:w completion:^(BOOL success) {
        DgLoginDialog *strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf->_visible = NO;
        strongSelf->_loginState = success ? DgLoginSuccess : DgLoginIdle;
        if (success) {
            [CalenorUISfx play:CalenorSfxSuccess];
            [[CalenorMusicAuth shared] refreshAccountInfo:^(BOOL ok) {
                (void)ok;
                [[DgLibrary shared] refreshAll];
                dispatch_async(dispatch_get_main_queue(), ^{
                    [[NSNotificationCenter defaultCenter] postNotificationName:@"CalenorDangoCoverCacheDidChange" object:nil];
                });
            }];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            [[NSNotificationCenter defaultCenter] postNotificationName:@"CalenorDangoCoverCacheDidChange" object:nil];
        });
    }];
}

// [MAP] LoginDialog.kt:54-63 uploadQr()：新二维码传成贴图；版本+音源未变则空转；旧贴图删除、重新上传
- (void)uploadQr {
    UIImage *img = nil; // [DIFF D-QR] image = native? NativeLogin.qrImage : NeteaseLogin.qrImage；恒 nil
    if (!img) return;   // :55 val img = image ?: return
    int version = 0;    // [DIFF] NativeLogin.qrVersion / NeteaseLogin.qrVersion；无后端恒 0
    if (version == _qrUploaded && _uploadedProvider == _provider) return; // :57
    // [DIFF D-QR] 源码 DangoClient.gfx.textures.delete(loc)；GL 贴图 → UIImage 等价：旧图释放
    _qrLoc = img;       // textures.upload("dango_qr", img) 等价：图片本体直接可画（DgCovers.upload 同口径）
    _qrUploaded = version;
    _uploadedProvider = _provider;
}

// [MAP] LoginDialog.kt:65-72 uploadLite()：酷狗概念版二维码贴图；liteVersion 未变则空转（dual 不可达，结构保留）
- (void)uploadLite {
    UIImage *liteImg = nil; // [DIFF D-QR] NativeLogin.liteImage；恒 nil
    if (!liteImg) return;    // :66
    if (0 == _liteUploaded) return; // :67 NativeLogin.liteVersion == liteUploaded
    _liteLoc = liteImg;
    _liteUploaded = 0;
}

// 本地命中登记（等价源码 `hits += bounds to { action }`；LoginDialog.kt:100/105/148/165/205）
- (void)addLocalHit:(CGRect)bounds action:(void (^)(void))action {
    DgHit *h = [DgHit new];
    h.bounds = bounds;
    h.key = nil;
    h.action = action;
    [_hits addObject:h];
}

// [MAP] LoginDialog.kt:74-150 draw()：遮罩 → dual 分支 → 单码窗口；SUCCESS 收尾
- (void)draw {
    DgContext *ctx = _ui.ctx;
    [_hits removeAllObjects]; // :76 hits.clear()
    DgLoginState state = _loginState;

    // :78-83 state == SUCCESS：关闭弹窗、cancel、Library.refreshAll()、return
    if (state == DgLoginSuccess) {
        _visible = NO;
        return;
    }

    // :85 全屏遮罩：drawShape(LayoutBounds(0,0,ui.lw,ui.lh), ShapeStyle(Color(0,0,0,0.45)))
    [ctx drawShape:DgB(0, 0, _ui.lw, _ui.lh) style:DgShape(DgC(0, 0, 0, 0.45f), 0)];

    if (self.isDual) { [self drawDual:state]; return; } // :86-89

    CGFloat w = 300.0f;  // :90
    CGFloat h = 372.0f; // :91
    CGRect box = DgB((_ui.lw - w) / 2.0f, (_ui.lh - h) / 2.0f, w, h); // :92
    [ctx drawGlass:box style:DgGlassWindow]; // :93 ctx.drawGlass(box, Theme.GLASS_WINDOW) → 项目毛玻璃槽

    // :95 标题：native? I18n("Log in")+" · "+I18n(provider.label) : I18n("Log in to NetEase")
    NSString *title;
    if (self.isNative) {
        title = [NSString stringWithFormat:@"%@ · %@", DgI18nText(@"Log in"),
                 DgI18nText(DgMusicSourceLabel(_provider))];
    } else {
        title = DgI18nText(@"Log in to NetEase");
    }
    [_ui text:title x:box.origin.x + 20.0f y:box.origin.y + 20.0f size:18.0f color:DgTextPrimary font:DgFontSemibold];

    // :97-100 关闭按钮：hover 底色 + "x" + 命中 close()
    CGRect closeB = DgB(DgRight(box) - 38.0f, box.origin.y + 14.0f, 24.0f, 24.0f);
    [ctx drawShape:closeB style:DgShape([_ui hover:closeB] ? DgCardHover : DgCard, 12.0f)];
    [_ui text:@"x" x:closeB.origin.x + 8.5f y:closeB.origin.y + 7.0f size:12.0f color:DgTextPrimary font:DgFontMedium];
    __weak typeof(self) weakSelf = self;
    [self addLocalHit:closeB action:^{ [weakSelf close]; }];

    // :102-104 二维码底框：qs=200；白底 expand(10,10) 圆角 14
    CGFloat qs = 200.0f;
    CGRect qrBox = DgB(box.origin.x + (w - qs) / 2.0f, box.origin.y + 60.0f, qs, qs);
    [ctx drawShape:DgExpand(qrBox, 10.0f, 10.0f) style:DgShape(DgC(1, 1, 1, 1), 14.0f)];

    // :105-111 showQr：image!=null && loc!=null && state ∈ {WAITING, SCANNED, EXPIRED}；EXPIRED 压透明度 0.2
    UIImage *loc = _qrLoc;
    UIImage *img = nil; // [DIFF D-QR] image 读取面
    BOOL showQr = (img != nil && loc != nil &&
                   (state == DgLoginWaiting || state == DgLoginScanned || state == DgLoginExpired));
    if (showQr) {
        [ctx pushOpacity:(state == DgLoginExpired) ? 0.2f : 1.0f];
        [ctx drawImage:qrBox image:loc];
        [ctx popOpacity];
    } else {
        // :113-116 占位文案：ERROR? (image!=null? "Login failed" : "获取二维码失败") : "正在获取二维码…"
        NSString *t;
        if (state == DgLoginError) {
            t = DgI18nText(img != nil ? @"Login failed" : @"获取二维码失败");
        } else {
            t = DgI18nText(@"正在获取二维码…");
        }
        [_ui text:t x:qrBox.origin.x + (qs - [_ui width:t size:13.0f]) / 2.0f
                y:qrBox.origin.y + qs / 2.0f - 6.0f size:13.0f color:DgC(0.33f, 0.33f, 0.33f, 1)];
    }

    // [DIFF D-QR] 源码二维码本身即登录入口；无扫码后端 → 占位区登记一个等价命中，桥接项目既有登录承接页
    // （等价 Data.h DgAccount.openLoginFromView: 入口；本弹窗上下文无 UIView，直接走 CalenorMusicAuth keyWindow 承接）
    [self addLocalHit:qrBox action:^{ [weakSelf bridgeLogin]; }];

    // :119-130 状态提示文案 msg（when state；WAITING 再按 provider 分支）
    NSString *msg;
    switch (state) {
        case DgLoginWaiting: {
            switch (_provider) {
                case DgSourceQQ:    msg = DgI18nText(@"Scan with the QQ Music app"); break;
                case DgSourceKugou: msg = DgI18nText(@"Scan with the Kugou Music app"); break;
                default:            msg = DgI18nText(@"打开手机网易云音乐 App 扫码"); break;
            }
            break;
        }
        case DgLoginScanned: {
            if (self.isNative && _nativeMessage.length > 0) msg = DgI18nText(_nativeMessage);
            else msg = DgI18nText(@"已扫码，请在手机上确认登录");
            break;
        }
        case DgLoginExpired: msg = DgI18nText(@"二维码已过期"); break;
        case DgLoginError:  msg = DgI18nText(@"出错了，请重试"); break;
        default:             msg = DgI18nText(@"请稍候…"); break;
    }

    // :131-135 msgColor：SCANNED 绿；ERROR/EXPIRED 红；其余主文本色
    DgColor msgColor;
    if (state == DgLoginScanned) msgColor = DgGreen;
    else if (state == DgLoginError || state == DgLoginExpired) msgColor = DgRed;
    else msgColor = DgTextPrimary;

    // :136 detail：native && ERROR && message 非空 → message，否则 msg
    NSString *detail;
    if (self.isNative && state == DgLoginError && _nativeMessage.length > 0) detail = DgI18nText(_nativeMessage);
    else detail = msg;

    // :137-140 detail 折行（w-24，12f）；多行间距 18、单行 24，行高 14，居中
    NSArray<NSString *> *lines = [_ui wrap2:detail maxW:w - 24.0f size:12.0f font:DgFontRegular];
    for (NSUInteger index = 0; index < lines.count; index++) {
        NSString *shown = lines[index];
        CGFloat topGap = (lines.count > 1) ? 18.0f : 24.0f;
        [_ui text:shown x:box.origin.x + (w - [_ui width:shown size:12.0f]) / 2.0f
                y:DgBottom(qrBox) + topGap + index * 14.0f size:12.0f color:msgColor];
    }

    // :142-149 EXPIRED/ERROR 刷新按钮：RED 圆角 14，宽=文案宽+28，高 28；命中重新 start
    if (state == DgLoginExpired || state == DgLoginError) {
        NSString *label = DgI18nText(@"Refresh QR");
        CGFloat bw = [_ui width:label size:12.0f font:DgFontMedium] + 28.0f;
        CGRect b = DgB(box.origin.x + (w - bw) / 2.0f, DgBottom(qrBox) + 48.0f, bw, 28.0f);
        [ctx drawShape:b style:DgShape(DgRed, 14.0f)];
        [_ui text:label x:b.origin.x + 14.0f y:b.origin.y + 9.0f size:12.0f color:DgTextPrimary font:DgFontMedium];
        [self addLocalHit:b action:^{
            // [DIFF D-QR] 源码 native? NativeLogin.start(provider) : NeteaseLogin.start() 重新拉码；
            // 无后端 → 复用既有登录承接入口
            [weakSelf bridgeLogin];
        }];
    }
}

// [MAP] LoginDialog.kt:153-207 drawDual(state)：酷狗双码并排（普通版/概念版）；dead 判定与双码都失效才给刷新
- (void)drawDual:(DgLoginState)state {
    DgContext *ctx = _ui.ctx;
    [self uploadLite]; // :155
    DgLoginState lite = DgLoginIdle; // [DIFF D-QR] NativeLogin.liteState 读取面；恒 Idle

    CGFloat w = 520.0f;  // :157
    CGFloat h = 392.0f;  // :158
    CGRect box = DgB((_ui.lw - w) / 2.0f, (_ui.lh - h) / 2.0f, w, h); // :159
    [ctx drawGlass:box style:DgGlassWindow]; // :160

    [_ui text:[NSString stringWithFormat:@"%@ · %@", DgI18nText(@"Log in"), DgI18nText(@"Kugou")]
            x:box.origin.x + 20.0f y:box.origin.y + 20.0f size:18.0f color:DgTextPrimary font:DgFontSemibold];

    CGRect closeB = DgB(DgRight(box) - 38.0f, box.origin.y + 14.0f, 24.0f, 24.0f);
    [ctx drawShape:closeB style:DgShape([_ui hover:closeB] ? DgCardHover : DgCard, 12.0f)];
    [_ui text:@"x" x:closeB.origin.x + 8.5f y:closeB.origin.y + 7.0f size:12.0f color:DgTextPrimary font:DgFontMedium];
    __weak typeof(self) weakSelf = self;
    [self addLocalHit:closeB action:^{ [weakSelf close]; }];

    CGFloat qs = 180.0f; // :167
    CGFloat gap = 70.0f; // :168
    CGFloat left = box.origin.x + (w - qs * 2.0f - gap) / 2.0f; // :169

    // :170-188 嵌套局部函数 slot(x, loc, img, slotState, label, note) → 等价私有方法 dualSlot:…
    // label/note 为源码原始 i18n 键，翻译在 slot 内部完成（对照 :183/:185）
    [self dualSlot:box x:left loc:_qrLoc img:nil state:state
              label:@"Scan with the Kugou Music app" note:@""];
    [self dualSlot:box x:left + qs + gap loc:_liteLoc img:nil state:lite
              label:@"Scan with Kugou Lite" note:@"Free VIP claimed for you every day"];

    // :193 dead(s) = EXPIRED || ERROR（lambda 等价内联判定，保留源码两处调用）
    BOOL (^dead)(DgLoginState) = ^BOOL(DgLoginState s) {
        return s == DgLoginExpired || s == DgLoginError;
    };

    // :194 底部出错说明 y = box.y + 66 + qs + 66
    CGFloat y = box.origin.y + 66.0f + qs + 66.0f;
    if (state == DgLoginError && _nativeMessage.length > 0) {
        NSArray<NSString *> *lines = [_ui wrap2:DgI18nText(_nativeMessage) maxW:w - 40.0f size:12.0f font:DgFontRegular];
        for (NSUInteger index = 0; index < lines.count; index++) {
            NSString *shown = lines[index];
            [_ui text:shown x:box.origin.x + (w - [_ui width:shown size:12.0f]) / 2.0f
                    y:y + index * 14.0f size:12.0f color:DgRed];
        }
    }

    // :199-206 两个码都 dead 才给刷新按钮：NativeLogin.start(provider)
    if (dead(state) && dead(lite)) {
        NSString *label = DgI18nText(@"Refresh QR");
        CGFloat bw = [_ui width:label size:12.0f font:DgFontMedium] + 28.0f;
        CGRect b = DgB(box.origin.x + (w - bw) / 2.0f, DgBottom(box) - 44.0f, bw, 28.0f);
        [ctx drawShape:b style:DgShape(DgRed, 14.0f)];
        [_ui text:label x:b.origin.x + 14.0f y:b.origin.y + 9.0f size:12.0f color:DgTextPrimary font:DgFontMedium];
        [self addLocalHit:b action:^{ [weakSelf bridgeLogin]; }]; // [DIFF D-QR]
    }
}

// [MAP] LoginDialog.kt:170-188 slot(x, loc, img, slotState, label, note)（drawDual 内局部函数，v1.7.5）
- (void)dualSlot:(CGRect)box x:(CGFloat)x loc:(nullable UIImage *)loc img:(nullable UIImage *)img
           state:(DgLoginState)slotState label:(NSString *)label note:(NSString *)note {
    DgContext *ctx = _ui.ctx;
    CGFloat qs = 180.0f;
    CGRect qrBox = DgB(x, box.origin.y + 66.0f, qs, qs); // :171
    [ctx drawShape:DgExpand(qrBox, 10.0f, 10.0f) style:DgShape(DgC(1, 1, 1, 1), 14.0f)];

    BOOL slotVisible = (img != nil && loc != nil && // :173-174
                    (slotState == DgLoginWaiting || slotState == DgLoginScanned || slotState == DgLoginExpired));
    if (slotVisible) {
        [ctx pushOpacity:(slotState == DgLoginExpired) ? 0.2f : 1.0f];
        [ctx drawImage:qrBox image:loc];
        [ctx popOpacity];
    } else {
        NSString *t = DgI18nText(slotState == DgLoginError ? @"获取二维码失败" : @"正在获取二维码…"); // :180
        [_ui text:t x:qrBox.origin.x + (qs - [_ui width:t size:13.0f]) / 2.0f
                y:qrBox.origin.y + qs / 2.0f - 6.0f size:13.0f color:DgC(0.33f, 0.33f, 0.33f, 1)];
    }

    // :183-184 槽位标题（居中，13 medium）；title = I18n.text(label)
    NSString *title = DgI18nText(label);
    [_ui text:title x:x + (qs - [_ui width:title size:13.0f font:DgFontMedium]) / 2.0f
                y:DgBottom(qrBox) + 20.0f size:13.0f color:DgTextPrimary font:DgFontMedium];
    // :185-187 副标题：SCANNED 绿，否则次级文本；空串不画
    NSString *sub = DgI18nText(slotState == DgLoginScanned ? @"已扫码，请在手机上确认登录" : note);
    if (sub.length > 0) {
        [_ui text:sub x:x + (qs - [_ui width:sub size:11.0f]) / 2.0f
                  y:DgBottom(qrBox) + 38.0f size:11.0f
                  color:(slotState == DgLoginScanned) ? DgGreen : DgTextSecondary];
    }
}

// [MAP] LoginDialog.kt:209-211 mouseClicked(mx, my, button)：左键命中首个 contains 的命中并执行
- (void)mouseClicked:(int)mx my:(int)my button:(int)button {
    if (button != 0) return;
    for (DgHit *h in _hits) {
        if (DgContainsInt(h.bounds, mx, my)) { if (h.action) h.action(); break; }
    }
}

// [MAP] LoginDialog.kt:213-215 keyTyped(keyCode)：ESCAPE → close()
// [DIFF D-KEY] iOS 无硬件键盘，宿主不路由；方法保留以对应源码分支（Internal 契约未暴露，私有保留）
- (void)keyTyped:(int)keyCode {
    if (keyCode == DgKeyEscape) [self close];
}

@end

// ================================================================================================
// [MAP] musicui/PartyPage.kt:19-291 PartyPage（v1.7.5）
// ================================================================================================
@interface DgPartyPage ()
@property (nonatomic, weak)   DgScreen *screen;
@property (nonatomic, weak)   DgUi     *ui;
// [MAP] PartyPage.kt:22-30 输入框 / 焦点 / 命中矩形（codeRect/proxyRect private set → 扩展类内 readwrite）
// codeFocused/proxyFocused 在 Internal.h 为 readwrite（契约 :189-190），不在扩展重复声明；
// codeRect/proxyRect 契约 readonly → 扩展内 readwrite 私有 setter（对应源码 private set）
@property (nonatomic, copy)   NSString *codeInput;
@property (nonatomic, assign) CGRect    codeRect;
@property (nonatomic, copy)   NSString *proxyInput;
@property (nonatomic, assign) CGRect    proxyRect;
@property (nonatomic, assign) int64_t   copiedAt;
@end

@implementation DgPartyPage

// [MAP] PartyPage.kt:19-31 构造与字段初始化
- (instancetype)initWithScreen:(DgScreen *)screen {
    if (self = [super init]) {
        _screen = screen;
        _ui = screen.ui;
        _codeInput = @"";
        _codeFocused = NO;
        _codeRect = CGRectZero;
        _proxyInput = @"";
        _proxyFocused = NO;
        _proxyRect = CGRectZero;
        _copiedAt = 0;
    }
    return self;
}

// [MAP] PartyPage.kt:33-148 draw(area)
- (void)draw:(CGRect)area {
    DgListenParty *party = [DgListenParty shared];
    DgContext *ctx = _ui.ctx;
    __weak typeof(self) weakSelf = self;
    CGFloat x = area.origin.x;            // :35
    CGFloat y = area.origin.y;            // :36 var y
    DgPartyRole role = party.role;        // :37

    // :38 标题 "Listen Together" 22 display
    [_ui text:DgI18nText(@"Listen Together") x:x y:y size:22.0f color:DgTextPrimary font:DgFontDisplay];

    // :39-48 副标题 sub（when role；HOST/MEMBER 分支读取面保留，静态 NONE 不可达）
    NSString *sub;
    switch (role) {
        case DgPartyRoleHost: {
            BOOL mc = party.memberControl != nil && party.memberControl.boolValue;
            sub = mc ? DgI18nText(@"You are the host · everyone in the room can pick songs and control playback")
                     : DgI18nText(@"You are the host · everyone in the room follows your music");
            break;
        }
        case DgPartyRoleMember: {
            NSString *tail;
            if (party.memberControl == nil) tail = DgI18nText(@" · the host's mod is older, only the host can control playback");
            else if (party.memberControl.boolValue) tail = DgI18nText(@" · you can pick songs and control playback too");
            else tail = DgI18nText(@" · the host turned off member control");
            sub = [DgI18nText(@"Following ") stringByAppendingString:party.hostName];
            sub = [sub stringByAppendingString:tail];
            break;
        }
        default:
            sub = DgI18nText(@"Play the same song in sync with friends who also have this mod");
            break;
    }
    [_ui text:sub x:x y:y + 30.0f size:11.0f color:DgTextSecondary font:DgFontSemibold]; // :49
    y += 66.0f; // :50

    // :53 不在房间里：后台探测当前服务器能否直接一起听
    if (role == DgPartyRoleNone) [party probeServer];

    // :54 viaServer = role==NONE ? ServerTransport.connected : transport === ServerTransport
    BOOL viaServer = (role == DgPartyRoleNone) ? party.serverConnected : party.transportIsServer;
    if (viaServer) { // :55-58
        NSString *t = (role == DgPartyRoleNone)
            ? DgI18nText(@"This server supports Listen Together directly. No Firebase or proxy needed.")
            : DgI18nText(@"Syncing through the current server");
        [_ui text:t x:x y:y size:12.0f color:DgTextSecondary font:DgFontMedium];
        y += 28.0f;
    } else if (!party.firebaseConfigured) { // :59-63
        [_ui text:DgI18nText(@"Listen Together is not set up (missing firebase.properties)")
                x:x y:y size:12.0f color:DgRed font:DgFontMedium];
        y += 28.0f;
    }

    if (role == DgPartyRoleNone) { // :65 不在房间：创建/加入/连接方式
        // :66 创建房间 pill：busy? "Working..." : "Create a room"，glyph "♬"
        NSString *createLabel = party.busy ? DgI18nText(@"Working...") : DgI18nText(@"Create a room");
        [_ui pill:DgB(x, y, 190.0f, 38.0f) fill:DgRed label:createLabel glyph:@"♬" action:^{
            [party create]; // ListenParty.create()
        }];
        y += 62.0f; // :67

        // :68-69 加入提示小标
        [_ui text:DgI18nText(@"OR JOIN WITH A ROOM CODE") x:x y:y size:10.0f color:DgTextTertiary font:DgFontSemibold];
        y += 18.0f;

        // :70-78 房间码输入框
        _codeRect = DgB(x, y, 190.0f, 38.0f);
        [_ui card:_codeRect color:(_codeFocused ? DgCardHover : DgCard) radius:12.0f];
        if (_codeFocused) {
            [ctx drawShape:_codeRect style:DgShapeBorder(DgColorTransparent, 12.0f, 1.0f, DgRed)]; // :72
        }
        NSString *caret = (_codeFocused && DgCaretVisible()) ? @"|" : @""; // :73
        if (_codeInput.length == 0 && !_codeFocused) { // :74-75
            [_ui text:DgI18nText(@"ROOM CODE") x:_codeRect.origin.x + 14.0f y:_codeRect.origin.y + 12.0f
                 size:14.0f color:DgTextTertiary font:DgFontSemibold];
        } else { // :77
            [_ui text:[_codeInput stringByAppendingString:caret] x:_codeRect.origin.x + 14.0f
                    y:_codeRect.origin.y + 10.0f size:18.0f color:DgTextPrimary font:DgFontDisplay];
        }

        // :79-83 命中 party.code（契约约定 key；源码为 bounds 引用相等）；聚焦时清侧栏/搜索过滤焦点
        [_ui addHit:_codeRect key:@"party.code" action:^{
            weakSelf.codeFocused = YES;
            weakSelf.screen.sidebar.searchFocused = NO;
            weakSelf.screen.tracks.filterFocused = NO;
        }];

        // :84-87 加入 pill：90x38，白 12% 底，Join → 失焦 + join(codeInput)
        [_ui pill:DgB(DgRight(_codeRect) + 10.0f, y, 90.0f, 38.0f)
            fill:DgC(1, 1, 1, 0.12f) label:DgI18nText(@"Join") glyph:nil action:^{
            weakSelf.codeFocused = NO;
            [party join:weakSelf.codeInput];
        }];
        y += 56.0f; // :88
        y = [self drawConnection:x top:y]; // :89
    } else {
        // :91-101 已在房间：房间码大字 + 复制按钮（静态 NONE 不可达，结构/坐标/文案照源码保留）
        [_ui text:DgI18nText(@"ROOM CODE") x:x y:y size:10.0f color:DgTextTertiary font:DgFontSemibold];
        y += 16.0f;
        NSString *code = party.code;
        [_ui text:code x:x y:y size:40.0f color:DgTextPrimary font:DgFontDisplay];
        CGFloat cw = [_ui width:code size:40.0f font:DgFontDisplay];
        BOOL copied = (DgNowMillis() - _copiedAt) < 1500; // :96
        [_ui pill:DgB(x + cw + 18.0f, y + 8.0f, 80.0f, 28.0f)
            fill:DgC(1, 1, 1, 0.12f) label:(copied ? DgI18nText(@"Copied") : DgI18nText(@"Copy")) glyph:nil action:^{
            // :98 DangoClient.platform.clipboard = code → UIPasteboard 等价
            [UIPasteboard generalPasteboard].string = code;
            weakSelf.copiedAt = DgNowMillis();
        }];
        y += 66.0f;

        // :103-105 房间成员计数
        NSArray<DgPartyMember *> *list = party.members;
        NSString *countTitle = [DgI18nText(@"IN THIS ROOM · ") stringByAppendingFormat:@"%lu", (unsigned long)list.count];
        [_ui text:countTitle x:x y:y size:10.0f color:DgTextTertiary font:DgFontSemibold];
        y += 18.0f;

        // :106-122 成员列表（take 10）；失败行高 52、普通 34；头像/首字母/名字/失败提示/房主徽标
        DgTrack *currentTrack = [DgPlayer shared].current;
        NSString *currentKey = currentTrack.key ?: @"";
        for (NSUInteger i = 0; i < list.count && i < 10; i++) {
            DgPartyMember *m = list[i];
            BOOL failed = (m.failedTrack.length > 0 && [m.failedTrack isEqualToString:currentKey]); // :107
            CGRect row = DgB(x, y, 320.0f, failed ? 52.0f : 34.0f); // :108
            [_ui card:row color:DgCard radius:10.0f];
            CGRect av = DgB(row.origin.x + 8.0f, row.origin.y + 6.0f, 22.0f, 22.0f); // :110
            [ctx drawShape:av style:DgShape([m.uid isEqualToString:party.hostUid] ? DgRed : DgTrackColor, 11.0f)];
            NSString *initial = m.name.length > 0 ? [[m.name substringToIndex:1] uppercaseString] : @"";
            [_ui icon:initial cx:av.origin.x + 11.0f cy:av.origin.y + 11.0f size:11.0f color:DgTextPrimary]; // :112

            NSString *label = [m.name stringByAppendingString:
                [m.uid isEqualToString:party.transportUid] ? DgI18nText(@"  (you)") : @""];
            [_ui text:[_ui trim:label maxW:200.0f size:12.0f] x:DgRight(av) + 10.0f
                    y:row.origin.y + 11.0f size:12.0f color:DgTextPrimary font:DgFontMedium];
            if (failed) { // :115
                [_ui text:DgI18nText(@"Unable to play this song") x:DgRight(av) + 10.0f
                        y:row.origin.y + 32.0f size:10.0f color:DgRed];
            }
            if ([m.uid isEqualToString:party.hostUid]) { // :116-120 房主徽标
                CGRect hb = DgB(DgRight(row) - 54.0f, row.origin.y + 8.0f, 44.0f, 18.0f);
                [ctx drawShape:hb style:DgShape(DgColorA(DgRed, 0.25f), 9.0f)]; // :118 RED.copy(a=0.25)
                NSString *hostTag = DgI18nText(@"HOST");
                [_ui text:hostTag x:hb.origin.x + (hb.size.width - [_ui width:hostTag size:9.0f font:DgFontSemibold]) / 2.0f
                        y:hb.origin.y + 5.0f size:9.0f color:DgRed font:DgFontSemibold];
            }
            y += row.size.height + 6.0f; // :121
        }
        y += 10.0f; // :123

        // :124-126 离开房间 pill（HOST 文案 "Close room"，否则 "Leave room"）
        [_ui pill:DgB(x, y, 140.0f, 34.0f) fill:DgC(1, 1, 1, 0.12f)
            label:(role == DgPartyRoleHost ? DgI18nText(@"Close room") : DgI18nText(@"Leave room")) glyph:nil
            action:^{ [party leave]; }];
        if (role == DgPartyRoleMember) { // :127-129 成员重同步 pill
            [_ui pill:DgB(x + 150.0f, y, 120.0f, 34.0f) fill:DgC(1, 1, 1, 0.12f)
                label:DgI18nText(@"Resync") glyph:@"↻" action:^{ [party resync]; }];
        }
        y += 50.0f; // :130

        if (role == DgPartyRoleHost) { // :131-138 成员控制开关（HOST 可见）
            BOOL on = party.memberControl != nil && party.memberControl.boolValue;
            CGRect sw = DgB(x, y, 40.0f, 22.0f);
            [_ui toggleSwitch:sw on:on clip:area key:@"party.memberControl" action:^{
                [party applyMemberControlOn:!on];
            }];
            [_ui text:DgI18nText(@"Let members control playback") x:DgRight(sw) + 12.0f
                    y:y + 5.0f size:12.0f color:DgTextPrimary font:DgFontMedium];
            y += 36.0f;
        }
    }

    // :141-145 状态/错误长文（最多折两行，16 行高，RED）
    NSString *st = DgI18nMessage(party.status);
    CGFloat wrapMax = MIN(DgRight(area) - x, 560.0f);
    NSArray<NSString *> *stLines = [_ui wrap2:st maxW:wrapMax size:12.0f font:DgFontMedium];
    for (NSUInteger i = 0; i < stLines.count; i++) {
        [_ui text:stLines[i] x:x y:y + i * 16.0f size:12.0f color:DgRed font:DgFontMedium];
    }

    // :146-147 底部免责说明
    [_ui text:DgI18nText(@"Everyone streams from their own music account. VIP and region permissions apply to each member.")
            x:x y:DgBottom(area) - 20.0f size:10.0f color:DgTextTertiary];
}

// [MAP] PartyPage.kt:154-256 drawConnection(x, top)：连接方式（系统代理/直连/手动）；返回下一 y
- (CGFloat)drawConnection:(CGFloat)x top:(CGFloat)top {
    DgListenParty *party = [DgListenParty shared];
    DgContext *ctx = _ui.ctx;
    CGFloat y = top; // :155

    [_ui text:DgI18nText(@"CONNECTION") x:x y:y size:10.0f color:DgTextTertiary font:DgFontSemibold]; // :156
    y += 18.0f; // :157

    DgProxyMode mode = party.proxyMode; // :158
    CGFloat px = x; // :159

    // :160-164 options = [(SYSTEM,"System proxy"), (DIRECT,"Direct"), (MANUAL,"Manual")]
    struct DgProxyOption { DgProxyMode mode; NSString *label; };
    const struct DgProxyOption options[] = {
        { DgProxySystem, DgI18nText(@"System proxy") },
        { DgProxyDirect, DgI18nText(@"Direct") },
        { DgProxyManual, DgI18nText(@"Manual") },
    };

    // :165-173 三个模式 pill；选中 RED，否则白 12%；命中清代理焦点，切 MANUAL 且当前非 MANUAL 时带入已存地址
    for (NSUInteger oi = 0; oi < 3; oi++) {
        DgProxyMode m = options[oi].mode;
        NSString *label = options[oi].label;
        CGFloat w = [_ui width:label size:12.0f font:DgFontSemibold] + 28.0f;
        __weak typeof(self) weakSelf = self;
        [_ui pill:DgB(px, y, w, 28.0f) fill:(m == mode ? DgRed : DgC(1, 1, 1, 0.12f)) label:label glyph:nil action:^{
            weakSelf.proxyFocused = NO;
            if (m == DgProxyManual && mode != m) weakSelf.proxyInput = party.manualAddress;
            [party proxySet:m address:nil];
        }];
        px += w + 8.0f; // :172
    }

    // :174-179 SYSTEM 模式：Re-detect pill（refreshAsync）
    if (mode == DgProxySystem) {
        NSString *label = DgI18nText(@"Re-detect");
        [_ui pill:DgB(px + 4.0f, y, [_ui width:label size:12.0f font:DgFontSemibold] + 28.0f, 28.0f)
            fill:DgC(1, 1, 1, 0.06f) label:label glyph:@"↻" action:^{ [party proxyRefreshAsync]; }];
    }
    y += 38.0f; // :180

    NSString *note = @""; // :182
    BOOL warn = NO;       // :183

    // :184-241 when mode：DIRECT / SYSTEM / MANUAL 三分支（SYSTEM/MANUAL 静态不可达，判定链与字段读取保留）
    if (mode == DgProxyDirect) {
        note = DgI18nText(@"Connecting directly"); // :185
    } else if (mode == DgProxySystem) {
        DgProxyInfo *info = [party proxySystemInfo]; // :187
        NSString *route = info.routeLabel;           // :188
        if (info == nil) { // :190
            note = DgI18nText(@"Detecting system proxy...");
        } else if (party.fallbackActive && route != nil) { // :191-194
            note = [DgI18nText(@"System proxy unreachable, connecting directly for now: ") stringByAppendingString:route];
            warn = YES;
        } else if (route != nil) { // :195-196
            note = [DgI18nText(@"Using system proxy ") stringByAppendingString:route];
            if (info.pac) note = [note stringByAppendingString:DgI18nText(@" (PAC script ignored)")];
        } else if (info.pac) { // :197-200
            note = DgI18nText(@"System uses a PAC script, which is not supported. Connecting directly; choose Manual to enter the proxy address.");
            warn = YES;
        } else if (info.error != nil) { // :201-204
            note = [DgI18nText(@"Could not read system proxy, connecting directly: ") stringByAppendingString:info.error];
            warn = YES;
        } else { // :205
            note = DgI18nText(@"No system proxy found, connecting directly");
        }
    } else { // :208 MANUAL
        _proxyRect = DgB(x, y, 260.0f, 32.0f); // :209
        [_ui card:_proxyRect color:(_proxyFocused ? DgCardHover : DgCard) radius:10.0f];
        if (_proxyFocused) { // :211
            [ctx drawShape:_proxyRect style:DgShapeBorder(DgColorTransparent, 10.0f, 1.0f, DgRed)];
        }
        NSString *shown = _proxyFocused ? _proxyInput : party.manualAddress; // :212
        if (shown.length == 0 && !_proxyFocused) { // :213-214
            [_ui text:DgI18nText(@"Proxy address, e.g. 127.0.0.1:7890") x:_proxyRect.origin.x + 12.0f
                    y:_proxyRect.origin.y + 10.0f size:12.0f color:DgTextTertiary font:DgFontMedium];
        } else { // :216-217
            NSString *caret = (_proxyFocused && DgCaretVisible()) ? @"|" : @"";
            [_ui text:[[_ui trim:shown maxW:230.0f size:13.0f] stringByAppendingString:caret]
                x:_proxyRect.origin.x + 12.0f y:_proxyRect.origin.y + 9.0f size:13.0f
                color:DgTextPrimary font:DgFontMedium];
        }

        // :219-225 命中 party.proxy；聚焦时把已存地址带入 proxyInput，清 code/侧栏/过滤焦点
        __weak typeof(self) weakSelf = self;
        [_ui addHit:_proxyRect key:@"party.proxy" action:^{
            if (!weakSelf.proxyFocused) weakSelf.proxyInput = party.manualAddress;
            weakSelf.proxyFocused = YES;
            weakSelf.codeFocused = NO;
            weakSelf.screen.sidebar.searchFocused = NO;
            weakSelf.screen.tracks.filterFocused = NO;
        }];
        y += 40.0f; // :226

        NSString *addr = party.manualAddress; // :227
        NSString *parseLabel = [party proxyParseLabel]; // :230/238 parseAddress(addr)?.label
        if (addr.length == 0) { // :229
            note = DgI18nText(@"Enter the proxy address and press Enter");
        } else if (parseLabel == nil) { // :230-233
            note = DgI18nText(@"Invalid proxy address");
            warn = YES;
        } else if (party.manualError.length > 0) { // :234-237
            note = [DgI18nText(@"Cannot reach proxy ") stringByAppendingString:party.manualError];
            warn = YES;
        } else { // :238
            note = [DgI18nText(@"Using proxy ") stringByAppendingString:(parseLabel ?: @"")];
        }
    }

    // :242 连接方式备注：trim 560，11；warn 红，否则次级
    [_ui text:[_ui trim:note maxW:560.0f size:11.0f] x:x y:y size:11.0f
        color:warn ? DgRed : DgTextSecondary font:DgFontMedium];
    y += 16.0f; // :243

    // :245-249 中转线路说明 transport.route
    NSString *server;
    switch (party.route) {
        case DgPartyRouteRelay:      server = DgI18nText(@"Server: via relay"); break;
        case DgPartyRouteRelayDown:  server = DgI18nText(@"Server: relay unavailable, connecting to Firebase directly for now"); break;
        default:                     server = @""; break;
    }
    if (server.length > 0) { // :250-253
        [_ui text:[_ui trim:server maxW:560.0f size:11.0f] x:x y:y size:11.0f color:DgTextSecondary font:DgFontMedium];
        y += 16.0f;
    }

    // :254 连接方式免责说明；:255 返回 y+24
    [_ui text:DgI18nText(@"Only used for Listen Together. Music sources are not affected.") x:x y:y size:10.0f color:DgTextTertiary];
    return y + 24.0f;
}

// [MAP] PartyPage.kt:259-263 commitProxy()：代理框有焦点才提交；失焦 + PartyProxy.set(MANUAL, proxyInput)
- (void)commitProxy {
    if (!_proxyFocused) return; // :260
    _proxyFocused = NO;
    [[DgListenParty shared] proxySet:DgProxyManual address:_proxyInput];
}

// [MAP] PartyPage.kt:266-291 keyTyped(typedChar, keyCode): Boolean；返回 YES=按键被吃掉
// [DIFF D-KEY] iOS 无硬件键盘、无 ctrlDown；宿主输入法桥接走 codeInput/proxyInput 直接赋值，本方法保留对照分支
static BOOL DgPartyIsLetterDigit(unichar c) {
    return [[NSCharacterSet alphanumericCharacterSet] characterIsMember:c];
}

- (BOOL)keyTyped:(unichar)ch keyCode:(int)keyCode {
    DgListenParty *party = [DgListenParty shared];
    if (_proxyFocused) { // :267-277
        if (keyCode == DgKeyEscape) {                 // :269
            _proxyFocused = NO;
        } else if (keyCode == DgKeyReturn || keyCode == DgKeyNumpadEnter) { // :270
            [self commitProxy];
        } else if (keyCode == DgKeyBack) {            // :271
            if (_proxyInput.length > 0) _proxyInput = [_proxyInput substringToIndex:_proxyInput.length - 1];
        } else if (NO && keyCode == DgKeyV) {         // :272-273 ctrlDown && V（[DIFF] ctrlDown 平台不可达）
            NSString *clip = [UIPasteboard generalPasteboard].string ?: @"";
            NSMutableString *filtered = [NSMutableString string];
            for (NSUInteger i = 0; i < clip.length && filtered.length < 200; i++) {
                unichar c = [clip characterAtIndex:i];
                if (c >= 33 && c <= 126) [filtered appendFormat:@"%C", c];
            }
            _proxyInput = filtered;
        } else if (ch >= 33 && ch <= 126) {           // :274
            NSString *appended = [_proxyInput stringByAppendingString:[NSString stringWithCharacters:&ch length:1]];
            _proxyInput = appended.length > 200 ? [appended substringToIndex:200] : appended;
        }
        return YES;
    }
    if (!_codeFocused) return NO; // :278

    if (keyCode == DgKeyEscape) {                     // :280
        _codeFocused = NO;
    } else if (keyCode == DgKeyReturn || keyCode == DgKeyNumpadEnter) { // :281-284
        _codeFocused = NO;
        [party join:_codeInput];
    } else if (keyCode == DgKeyBack) {                 // :285
        if (_codeInput.length > 0) _codeInput = [_codeInput substringToIndex:_codeInput.length - 1];
    } else if (NO && keyCode == DgKeyV) {             // :286-287 ctrlDown && V（[DIFF] ctrlDown 不可达）
        NSString *clip = [UIPasteboard generalPasteboard].string ?: @"";
        NSMutableString *filtered = [NSMutableString string];
        for (NSUInteger i = 0; i < clip.length; i++) {
            unichar c = [clip characterAtIndex:i];
            if (DgPartyIsLetterDigit(c) || c == '-') [filtered appendFormat:@"%C", c];
        }
        _codeInput = [[filtered uppercaseString] substringToIndex:MIN((NSUInteger)8, filtered.length)];
    } else if ((DgPartyIsLetterDigit(ch) || ch == '-') && ch < 128) { // :288
        NSString *one = [[NSString stringWithCharacters:&ch length:1] uppercaseString];
        NSString *appended = [_codeInput stringByAppendingString:one];
        _codeInput = appended.length > 8 ? [appended substringToIndex:8] : appended;
    }
    return YES; // :290
}

@end

NS_ASSUME_NONNULL_END
