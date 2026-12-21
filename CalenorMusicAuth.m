// CalenorMusicAuth.m — M1 登录会话包
// 流程：WKWebView 打开 music.163.com/login（官方页，扫码/短信/滑块全部官方承接）
//   → WKHTTPCookieStoreObserver + 导航回调双通道检测 MUSIC_U（.163.com）
//   → 命中后收集 163 域全部 cookie 打包 → 仅存 Keychain → 关闭覆盖层
// 凭证红线：不 NSLog、不写 plist、不发任何第三方；webview 用非持久数据仓库，零本地残留。
#import "CalenorMusicAuth.h"
#import "CalenorTheme.h"
#import "CalenorNemCrypto.h"
#import <WebKit/WebKit.h>
#import <Security/Security.h>

static NSString *const kKCService = @"com.lumen.music.nem";
static NSString *const kKCAccount = @"nem_cookie";
static NSString *const kDefNick   = @"music_nickname_cache"; // 昵称/会员缓存非凭证，仅为冷启秒显
static NSString *const kDefVip    = @"music_viptype_cache";
static NSString *const kLoginURL  = @"https://music.163.com/login";
static NSString *const kAuthUA    = @"Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148 NeteaseMusic/9.0.0";

#pragma mark - 登录覆盖层（v1.9.0：扫码 / 验证码 两种方式并存）

@interface CalenorMusicLoginOverlay : UIView <WKHTTPCookieStoreObserver, WKNavigationDelegate, UITextFieldDelegate>
@property (nonatomic, copy) void (^completion)(BOOL);
@property (nonatomic, strong) WKWebView *web;
@property (nonatomic, assign) BOOL done;
// 验证码登录（原生表单）
@property (nonatomic, strong) UIView *captchaPane;
@property (nonatomic, strong) UIView *qrPane;
@property (nonatomic, strong) UITextField *phoneField;
@property (nonatomic, strong) UITextField *codeField;
@property (nonatomic, strong) UIButton *sendBtn;
@property (nonatomic, strong) UIButton *loginBtn;
@property (nonatomic, strong) UILabel *captchaHint;
@property (nonatomic, strong) NSTimer *countTimer;
@property (nonatomic, assign) NSInteger countdown;
@end

@implementation CalenorMusicLoginOverlay

- (instancetype)initWithFrame:(CGRect)frame completion:(void (^)(BOOL))completion {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    _completion = [completion copy];
    self.backgroundColor = [UIColor colorWithWhite:0 alpha:0.35];
    self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

    CGFloat w = MIN(frame.size.width * 0.72, 760.0);
    CGFloat h = MIN(frame.size.height * 0.84, 660.0);
    UIView *card = [[UIView alloc] initWithFrame:CGRectMake((frame.size.width - w) / 2.0,
                                                            (frame.size.height - h) / 2.0, w, h)];
    card.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin |
                            UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin;
    [[CalenorTheme shared] applyGlassToPanel:card];
    [self addSubview:card];

    UILabel *t = [[UILabel alloc] initWithFrame:CGRectMake(18, 12, w - 120, 22)];
    t.text = @"登录网易云账号";
    t.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    t.textColor = CalenorTheme.labelColor;
    [card addSubview:t];

    UILabel *s = [[UILabel alloc] initWithFrame:CGRectMake(18, 36, w - 36, 15)];
    s.text = @"扫码 / 手机验证码 · 官方接口 · 凭证仅存本机钥匙串";
    s.font = [UIFont systemFontOfSize:10.5];
    s.textColor = CalenorTheme.secondaryLabelColor;
    [card addSubview:s];

    UIButton *cancel = [UIButton buttonWithType:UIButtonTypeCustom];
    cancel.frame = CGRectMake(w - 52, 10, 36, 36);
    cancel.layer.cornerRadius = 10;
    cancel.backgroundColor = [UIColor colorWithWhite:0 alpha:0.06];
    [cancel setTitle:@"✕" forState:UIControlStateNormal];
    [cancel setTitleColor:[UIColor colorWithWhite:0.08 alpha:0.56] forState:UIControlStateNormal];
    cancel.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    [cancel addTarget:self action:@selector(cancelTapped) forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:cancel];

    // 方式切换（扫码登录 = 官方页 webview；验证码登录 = 原生表单）
    UISegmentedControl *seg = [[UISegmentedControl alloc] initWithItems:@[@"扫码登录", @"验证码登录"]];
    seg.frame = CGRectMake(16, 56, w - 32, 30);
    seg.selectedSegmentIndex = 0;
    if (@available(iOS 13.0, *)) seg.selectedSegmentTintColor = [[CalenorTheme shared] accentColor];
    [seg addTarget:self action:@selector(modeChanged:) forControlEvents:UIControlEventValueChanged];
    [card addSubview:seg];

    // —— 扫码面板（官方登录页：扫码/短信/滑块全部官方承接）——
    _qrPane = [[UIView alloc] initWithFrame:CGRectMake(10, 94, w - 20, h - 104)];
    _qrPane.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [card addSubview:_qrPane];
    WKWebViewConfiguration *cfg = [[WKWebViewConfiguration alloc] init];
    cfg.websiteDataStore = [WKWebsiteDataStore nonPersistentDataStore]; // 关键：凭证不落 webview 持久存储
    _web = [[WKWebView alloc] initWithFrame:CGRectMake(0, 0, _qrPane.bounds.size.width, _qrPane.bounds.size.height)
                               configuration:cfg];
    _web.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _web.layer.cornerRadius = CalenorTheme.radiusCard;
    if ([_web.layer respondsToSelector:@selector(setCornerCurve:)]) _web.layer.cornerCurve = kCACornerCurveContinuous;
    _web.layer.masksToBounds = YES;
    _web.navigationDelegate = self;
    _web.opaque = YES;
    [_qrPane addSubview:_web];
    [_web loadRequest:[NSURLRequest requestWithURL:[NSURL URLWithString:kLoginURL]]];
    [cfg.websiteDataStore.httpCookieStore addObserver:self];

    // —— 验证码面板（v1.9.0 新增：captcha/sent + login/cellphone，与扫码并存）——
    [self buildCaptchaPaneWithFrame:CGRectMake(10, 94, w - 20, h - 104)];
    return self;
}

- (void)buildCaptchaPaneWithFrame:(CGRect)f {
    _captchaPane = [[UIView alloc] initWithFrame:f];
    _captchaPane.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _captchaPane.hidden = YES;
    _captchaPane.backgroundColor = [UIColor clearColor];
    _captchaPane.userInteractionEnabled = YES;
    // 表单挂到登录卡片（创建时 card 是 self 最后一个子视图）
    UIView *card = self.subviews.count ? self.subviews[self.subviews.count - 1] : nil;
    if ([card isKindOfClass:[UIView class]]) [card addSubview:_captchaPane];

    CGFloat pw = _captchaPane.bounds.size.width;
    _phoneField = [self borderedFieldWithFrame:CGRectMake(MAX(20, pw * 0.5 - 150), 28, 300, 38)
                                         placeholder:@"手机号" keyboard:UIKeyboardTypeNumberPad];
    [_captchaPane addSubview:_phoneField];
    _codeField = [self borderedFieldWithFrame:CGRectMake(_phoneField.frame.origin.x, 78, 186, 38)
                                     placeholder:@"验证码" keyboard:UIKeyboardTypeNumberPad];
    [_captchaPane addSubview:_codeField];

    _sendBtn = [UIButton buttonWithType:UIButtonTypeCustom];
    _sendBtn.frame = CGRectMake(_codeField.frame.origin.x + 196, 78, 104, 38);
    _sendBtn.layer.cornerRadius = 10;
    _sendBtn.backgroundColor = [[CalenorTheme shared] accentSoftColor];
    _sendBtn.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    [_sendBtn setTitle:@"发送验证码" forState:UIControlStateNormal];
    [_sendBtn setTitleColor:[[CalenorTheme shared] accentColor] forState:UIControlStateNormal];
    [_sendBtn addTarget:self action:@selector(sendCaptchaTapped) forControlEvents:UIControlEventTouchUpInside];
    [_captchaPane addSubview:_sendBtn];

    _loginBtn = [UIButton buttonWithType:UIButtonTypeCustom];
    _loginBtn.frame = CGRectMake(_phoneField.frame.origin.x, 134, 300, 42);
    _loginBtn.layer.cornerRadius = 12;
    _loginBtn.backgroundColor = [[CalenorTheme shared] accentColor];
    _loginBtn.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    [_loginBtn setTitle:@"登录" forState:UIControlStateNormal];
    [_loginBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    [_loginBtn addTarget:self action:@selector(captchaLoginTapped) forControlEvents:UIControlEventTouchUpInside];
    [_captchaPane addSubview:_loginBtn];

    _captchaHint = [[UILabel alloc] initWithFrame:CGRectMake(_phoneField.frame.origin.x, 186, 300, 40)];
    _captchaHint.numberOfLines = 2;
    _captchaHint.font = [UIFont systemFontOfSize:11];
    _captchaHint.textColor = CalenorTheme.secondaryLabelColor;
    _captchaHint.text = @"验证码登录走官方接口；未注册手机号验证通过后会自动注册。";
    [_captchaPane addSubview:_captchaHint];
}

- (UITextField *)borderedFieldWithFrame:(CGRect)frame placeholder:(NSString *)ph
                               keyboard:(UIKeyboardType)kb {
    UITextField *f = [[UITextField alloc] initWithFrame:frame];
    f.placeholder = ph;
    f.font = [UIFont systemFontOfSize:14];
    f.keyboardType = kb;
    f.backgroundColor = [UIColor colorWithWhite:1 alpha:0.5];
    f.layer.cornerRadius = 10;
    f.layer.masksToBounds = YES;
    f.delegate = self;
    f.tag = 0xA001;
    if (@available(iOS 13.0, *)) f.textColor = [UIColor labelColor];
    else f.textColor = [UIColor colorWithWhite:0.08 alpha:0.9];
    return f;
}

- (void)modeChanged:(UISegmentedControl *)seg {
    BOOL captcha = (seg.selectedSegmentIndex == 1);
    _qrPane.hidden = captcha;
    _captchaPane.hidden = !captcha;
    if (captcha) [_phoneField becomeFirstResponder];
    else { [_phoneField resignFirstResponder]; [_codeField resignFirstResponder]; }
}

- (void)dealloc {
    // 兜底：确保 observer 移除（finish 内已移除，此处幂等）
    [_web.configuration.websiteDataStore.httpCookieStore removeObserver:self];
    [_countTimer invalidate];
}

#pragma mark 成功检测（双通道：cookie 变更 + 每次导航完成）

- (void)cookiesDidChangeInCookieStore:(WKHTTPCookieStore *)cookieStore { [self checkLoginHit]; }
- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation { [self checkLoginHit]; }

- (void)checkLoginHit {
    if (_done) return;
    [_web.configuration.websiteDataStore.httpCookieStore getAllCookies:^(NSArray<NSHTTPCookie *> *cookies) {
        BOOL hit = NO;
        for (NSHTTPCookie *c in cookies) {
            if ([c.name isEqualToString:@"MUSIC_U"] && [c.domain containsString:@"163.com"]) { hit = YES; break; }
        }
        if (!hit || self.done) return;
        NSMutableArray *pairs = [NSMutableArray arrayWithCapacity:cookies.count];
        for (NSHTTPCookie *c in cookies) {
            if ([c.domain containsString:@"163.com"]) {
                [pairs addObject:[NSString stringWithFormat:@"%@=%@", c.name, c.value]];
            }
        }
        NSString *packed = [pairs componentsJoinedByString:@"; "];
        dispatch_async(dispatch_get_main_queue(), ^{ [self finish:YES cookie:packed]; });
    }];
}

- (void)finish:(BOOL)ok cookie:(NSString *)packed {
    if (_done) return;
    _done = YES;
    [_web.configuration.websiteDataStore.httpCookieStore removeObserver:self];
    [_web stopLoading];
    [_countTimer invalidate]; _countTimer = nil;
    if (ok && packed.length) [[CalenorMusicAuth shared] saveSessionCookie:packed];
    if (_completion) _completion(ok);
    [UIView animateWithDuration:0.2 animations:^{ self.alpha = 0.0; }
                     completion:^(__unused BOOL f) { [self removeFromSuperview]; }];
}

- (void)cancelTapped { [self finish:NO cookie:nil]; }

#pragma mark 验证码登录（v1.9.0）

- (void)sendCaptchaTapped {
    NSString *phone = [self digitsOnly:_phoneField.text];
    if (phone.length < 5 && phone.length != 0) phone = _phoneField.text; // 允许测试环境短号
    if (phone.length < 5) {
        _captchaHint.text = @"请先输入正确的手机号";
        return;
    }
    _sendBtn.enabled = NO;
    _captchaHint.text = @"验证码发送中…";
    [[CalenorMusicAuth shared] sendCaptcha:phone completion:^(BOOL ok, NSString *msg) {
        if (self.done) return;
        self.sendBtn.enabled = NO;
        if (ok) {
            self.captchaHint.text = (msg.length ? msg : @"验证码已发送，请查收短信");
            [self startCountdown];
        } else {
            self.captchaHint.text = (msg.length ? msg : @"发送失败，请稍后重试");
            self.sendBtn.enabled = YES;
        }
    }];
}

- (void)startCountdown {
    _countdown = 60;
    [_countTimer invalidate];
    _countTimer = [NSTimer timerWithTimeInterval:1.0 target:self selector:@selector(countTick)
                                         userInfo:nil repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:_countTimer forMode:NSRunLoopCommonModes];
    [self countTick];
}

- (void)countTick {
    if (_countdown <= 0) {
        [_countTimer invalidate]; _countTimer = nil;
        _sendBtn.enabled = YES;
        [_sendBtn setTitle:@"重新发送" forState:UIControlStateNormal];
        return;
    }
    [_sendBtn setTitle:[NSString stringWithFormat:@"%lds 后重发", (long)_countdown] forState:UIControlStateNormal];
    _countdown -= 1;
}

- (NSString *)digitsOnly:(NSString *)s {
    NSCharacterSet *nonDigits = [[NSCharacterSet decimalDigitCharacterSet] invertedSet];
    return [[s componentsSeparatedByCharactersInSet:nonDigits] componentsJoinedByString:@""];
}

- (void)captchaLoginTapped {
    NSString *phone = [self digitsOnly:_phoneField.text];
    NSString *code = [self digitsOnly:_codeField.text];
    if (phone.length < 5 || code.length < 4) {
        _captchaHint.text = @"请输入手机号和收到的验证码";
        return;
    }
    _loginBtn.enabled = NO;
    _captchaHint.text = @"正在登录…";
    [[CalenorMusicAuth shared] loginWithCaptcha:phone code:code completion:^(BOOL ok, NSString *msg) {
        if (self.done) return;
        self.loginBtn.enabled = YES;
        if (ok) {
            [self finish:YES cookie:nil]; // cookie 已在 loginWithCaptcha 内存好钥匙串
        } else {
            self.captchaHint.text = (msg.length ? msg : @"登录失败，请检查验证码");
        }
    }];
}

- (BOOL)textFieldShouldReturn:(UITextField *)tf { [tf resignFirstResponder]; return YES; }

@end

#pragma mark - 会话主体

@interface CalenorMusicAuth ()
@property (nonatomic, copy, readwrite, nullable) NSString *nickname;
@property (nonatomic, readwrite) NSInteger vipType;
@property (nonatomic, readwrite) long long accountId;
@property (nonatomic, readwrite) BOOL verifiedThisLaunch;
@property (nonatomic) BOOL cachedHasSession; // R34：内存缓存，避免 contentSig 每帧 SecItemCopyMatching
@property (nonatomic, copy, nullable) NSString *memoryCookie; // 重签环境 Keychain 失败时本次会话兜底（不落盘）
@end

@implementation CalenorMusicAuth

+ (instancetype)shared {
    static CalenorMusicAuth *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [CalenorMusicAuth new]; });
    return s;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
        _nickname = [d stringForKey:kDefNick];
        _vipType = [d integerForKey:kDefVip];
        _accountId = [[d objectForKey:@"music_account_id_cache"] respondsToSelector:@selector(longLongValue)]
                     ? [[d objectForKey:@"music_account_id_cache"] longLongValue] : 0;
        _cachedHasSession = [self sessionCookie].length > 0;
    }
    return self;
}

- (BOOL)hasSession { return _cachedHasSession; }

#pragma mark Keychain（凭证唯一存放处）

- (NSString *)sessionCookie {
    NSDictionary *q = @{(__bridge id)kSecClass:       (__bridge id)kSecClassGenericPassword,
                        (__bridge id)kSecAttrService:  kKCService,
                        (__bridge id)kSecAttrAccount:  kKCAccount,
                        (__bridge id)kSecReturnData:   @YES,
                        (__bridge id)kSecMatchLimit:   (__bridge id)kSecMatchLimitOne};
    CFTypeRef out = NULL;
    if (SecItemCopyMatching((__bridge CFDictionaryRef)q, &out) == errSecSuccess && out) {
        NSString *kc = [[NSString alloc] initWithData:(__bridge_transfer NSData *)out encoding:NSUTF8StringEncoding];
        if (kc.length) return kc;
    }
    // 部分重签/签名环境 Keychain 写入失败（-34018）；本次进程仍用内存凭证，避免刚登录就“掉登录”。
    return self.memoryCookie;
}

- (void)saveSessionCookie:(NSString *)cookie {
    if (!cookie.length) return;
    [self deleteKeychainItem];
    NSDictionary *q = @{(__bridge id)kSecClass:          (__bridge id)kSecClassGenericPassword,
                        (__bridge id)kSecAttrService:     kKCService,
                        (__bridge id)kSecAttrAccount:     kKCAccount,
                        (__bridge id)kSecAttrAccessible:  (__bridge id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
                        (__bridge id)kSecValueData:       [cookie dataUsingEncoding:NSUTF8StringEncoding]};
    // v1.9.0：写入结果打点（只记 OSStatus 状态码，绝不记凭证内容）——
    // 若真机持续 errSecMissingEntitlement(-34018) 可据此定位“登录态丢失”是否为钥匙串写入失败
    self.memoryCookie = [cookie copy];
    OSStatus st = SecItemAdd((__bridge CFDictionaryRef)q, NULL);
    if (st != errSecSuccess) {
        NSLog(@"[CalenorMusicAuth] saveSessionCookie SecItemAdd status=%d（凭证未落盘，本次会话改用内存凭证）", (int)st);
    }
    _cachedHasSession = YES;
    _verifiedThisLaunch = NO;
}

- (void)deleteKeychainItem {
    NSDictionary *q = @{(__bridge id)kSecClass:       (__bridge id)kSecClassGenericPassword,
                        (__bridge id)kSecAttrService:  kKCService,
                        (__bridge id)kSecAttrAccount:  kKCAccount};
    SecItemDelete((__bridge CFDictionaryRef)q);
    self.memoryCookie = nil;
    _cachedHasSession = NO;
}

- (void)logout {
    [self deleteKeychainItem];
    _nickname = nil;
    _vipType = 0;
    _accountId = 0;
    _verifiedThisLaunch = NO;
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    [d removeObjectForKey:kDefNick];
    [d removeObjectForKey:kDefVip];
    [d removeObjectForKey:@"music_account_id_cache"];
}

#pragma mark 登录页弹出

- (void)presentLoginOnWindow:(UIWindow *)window completion:(void (^)(BOOL))completion {
    if (!window) { if (completion) completion(NO); return; }
    CalenorMusicLoginOverlay *ov = [[CalenorMusicLoginOverlay alloc] initWithFrame:window.bounds completion:completion];
    ov.alpha = 0.0;
    [window addSubview:ov];
    [UIView animateWithDuration:0.2 animations:^{ ov.alpha = 1.0; }];
}

#pragma mark 在线验证 + 真实账号信息（web 接口，带 Cookie 即可，无需签名）

- (void)refreshAccountInfo:(void (^)(BOOL))completion {
    NSString *cookie = [self sessionCookie];
    if (!cookie.length) { if (completion) completion(NO); return; }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://music.163.com/api/nuser/account/get"]];
    req.timeoutInterval = 10.0;
    [req setValue:cookie forHTTPHeaderField:@"Cookie"];
    [req setValue:@"https://music.163.com" forHTTPHeaderField:@"Referer"];
    // v1.9.0：补 UA（部分风控下无 UA 会回 406/Cheating，被旧逻辑误判为凭证失效）
    [req setValue:kAuthUA forHTTPHeaderField:@"User-Agent"];
    [[[NSURLSession sharedSession] dataTaskWithRequest:req
                                     completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        BOOL ok = NO;
        if (!err && data) {
            NSDictionary *j = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
            id prof = [j isKindOfClass:[NSDictionary class]] ? j[@"profile"] : nil;
            if ([prof isKindOfClass:[NSDictionary class]]) {
                self.nickname = [prof[@"nickname"] isKindOfClass:[NSString class]] ? prof[@"nickname"] : @"网易云用户";
                self.vipType = [prof[@"vipType"] respondsToSelector:@selector(integerValue)] ? [prof[@"vipType"] integerValue] : 0;
                id acct = [j isKindOfClass:[NSDictionary class]] ? j[@"account"] : nil;
                if ([acct isKindOfClass:[NSDictionary class]] && [acct[@"id"] respondsToSelector:@selector(longLongValue)]) {
                    _accountId = [acct[@"id"] longLongValue];
                    [[NSUserDefaults standardUserDefaults] setObject:@(_accountId) forKey:@"music_account_id_cache"];
                }
                NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
                [d setObject:self.nickname forKey:kDefNick];
                [d setInteger:self.vipType forKey:kDefVip];
                self.verifiedThisLaunch = YES;
                ok = YES;
            } else if (j != nil) {
                // v1.9.0 修复「重开面板/重启游戏登录失效、反复扫码」：
                // 旧逻辑只要返回无 profile 就 logout 清钥匙串——风控(406)、限频、临时异常都会被
                // 误判成凭证失效，一次失败即销毁会话。现在仅当服务端明确表示未登录(code 301)
                // 才清除凭证；其余情况保留会话下次再验。
                NSInteger code = [j[@"code"] respondsToSelector:@selector(integerValue)] ? [j[@"code"] integerValue] : 0;
                if (code == 301 || code == -2) {
                    [self logout]; // 明确未登录/凭证失效：诚实清除
                }
                // 其他错误码：保留会话，等待下次验证（ok=NO 由 UI 提示“暂时无法验证”）
            }
            // 网络错误（err）时保留会话，下次再验
        }
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(ok); });
    }] resume];
}

#pragma mark v1.9.0 验证码登录（官方接口：captcha/sent + login/cellphone）

// weapi POST（登录场景专用：不需要登录态，需捕获 Set-Cookie 回包）
- (void)weapiPost:(NSString *)path params:(NSDictionary *)params
       completion:(void (^)(NSDictionary *json, NSString *setCookies))completion {
    NSDictionary *enc = [CalenorNemCrypto weapiEncrypt:params];
    if (!enc) {
        if (completion) completion(nil, nil);
        return;
    }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:
        [NSURL URLWithString:[@"https://music.163.com/weapi/" stringByAppendingString:path]]];
    req.HTTPMethod = @"POST";
    req.timeoutInterval = 12.0;
    [req setValue:kAuthUA forHTTPHeaderField:@"User-Agent"];
    [req setValue:@"https://music.163.com" forHTTPHeaderField:@"Referer"];
    [req setValue:@"application/x-www-form-urlencoded" forHTTPHeaderField:@"Content-Type"];
    NSCharacterSet *pct = [NSCharacterSet alphanumericCharacterSet];
    req.HTTPBody = [[NSString stringWithFormat:@"params=%@&encSecKey=%@",
        [enc[@"params"] stringByAddingPercentEncodingWithAllowedCharacters:pct] ?: @"",
        [enc[@"encSecKey"] stringByAddingPercentEncodingWithAllowedCharacters:pct] ?: @""]
        dataUsingEncoding:NSUTF8StringEncoding];
    [[[NSURLSession sessionWithConfiguration:[NSURLSessionConfiguration ephemeralSessionConfiguration]]
      dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        NSDictionary *j = nil;
        NSString *cookies = nil;
        if (!err && data) j = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
        if ([resp isKindOfClass:[NSHTTPURLResponse class]]) {
            NSDictionary *h = [(NSHTTPURLResponse *)resp allHeaderFields];
            id sc = h[@"Set-Cookie"] ?: h[@"set-cookie"];
            if ([sc isKindOfClass:[NSString class]] && [(NSString *)sc length] > 0) {
                // 多条 Set-Cookie 常被合并为 "a=1; Path=/, b=2; Path=/"：拆开重组
                NSMutableArray *pairs = [NSMutableArray array];
                for (NSString *seg in [(NSString *)sc componentsSeparatedByString:@","]) {
                    NSString *kv = [[seg componentsSeparatedByString:@";"].firstObject
                                    stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
                    if (kv.length > 0 && [kv containsString:@"="]) [pairs addObject:kv];
                }
                cookies = [pairs componentsJoinedByString:@"; "];
            } else if ([sc isKindOfClass:[NSArray class]]) {
                NSMutableArray *pairs = [NSMutableArray array];
                for (NSString *one in (NSArray *)sc) {
                    for (NSString *seg in [one componentsSeparatedByString:@","]) {
                        NSString *kv = [[seg componentsSeparatedByString:@";"].firstObject
                                        stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
                        if (kv.length > 0 && [kv containsString:@"="]) [pairs addObject:kv];
                    }
                }
                cookies = [pairs componentsJoinedByString:@"; "];
            }
        }
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(j, cookies); });
    }] resume];
}

- (void)sendCaptcha:(NSString *)phone completion:(void (^)(BOOL ok, NSString *msg))completion {
    if (phone.length < 5) { if (completion) completion(NO, @"手机号格式不正确"); return; }
    [self weapiPost:@"captcha/sent" params:@{@"phone": phone, @"ctcode": @"86"}
         completion:^(NSDictionary *j, __unused NSString *sc) {
        NSInteger code = [j[@"code"] respondsToSelector:@selector(integerValue)] ? [j[@"code"] integerValue] : 0;
        if (code == 200 || code == 0) {
            if (completion) completion(YES, @"验证码已发送，请查收短信");
        } else if (code == 405) {
            if (completion) completion(NO, @"发送过于频繁，请稍后再试");
        } else if (code == 400) {
            if (completion) completion(NO, @"手机号格式不正确");
        } else {
            if (completion) completion(NO, [NSString stringWithFormat:@"发送失败（code %ld），请稍后再试", (long)code]);
        }
    }];
}

- (void)loginWithCaptcha:(NSString *)phone code:(NSString *)code completion:(void (^)(BOOL ok, NSString *msg))completion {
    if (phone.length < 5 || code.length < 4) { if (completion) completion(NO, @"请输入手机号和验证码"); return; }
    [self weapiPost:@"login/cellphone"
             params:@{@"phone": phone, @"countrycode": @"86", @"captcha": code, @"rememberLogin": @YES}
         completion:^(NSDictionary *j, NSString *sc) {
        NSInteger rcode = [j[@"code"] respondsToSelector:@selector(integerValue)] ? [j[@"code"] integerValue] : 0;
        BOOL hasCookie = ([sc rangeOfString:@"MUSIC_U"].location != NSNotFound);
        if (rcode == 200 && hasCookie) {
            [self saveSessionCookie:sc]; // 只存钥匙串，不进日志/plist
            if (completion) completion(YES, nil);
        } else if (rcode == 502) {
            if (completion) completion(NO, @"验证码错误或已过期，请重试");
        } else if (!hasCookie) {
            if (completion) completion(NO, @"服务端未下发登录凭证，请改用扫码登录");
        } else {
            if (completion) completion(NO, [NSString stringWithFormat:@"登录失败（code %ld）", (long)rcode]);
        }
    }];
}

@end
