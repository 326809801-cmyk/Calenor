// ============================================================
// QuickChatSender.mm
// 快捷发言 · 真实发送层实现（主程序逆向 + 运行期安全校验）
//
// 关键证据（minecraftpe 3.10.10 / UUID FFF6C31F-D057-3D25-B8D7-D1C298B2CF74）：
//   · 0x103D5C534：网易脚本 API `sendChatMsg` 的内部实现，签名 `void(const char *utf8)`。
//     调用链：0x103D5D7D4（注册回调）→ 0x103D5C534；内部与
//     ChatScreenController::_sendChatMessage（0x1011B20C0）→ 0x101809C3C 同源：
//     0x10860EAE0/0x108613688 取全局游戏上下文 → 聊天事件/过滤
//     → 0x1050A74C4 构造 TextPacket(type=Chat) → 经当前 ClientInstance 发包。
//   · 0x10860EAE0：全局上下文访问器，返回全局对象 0x10F905FF0（BSS）。
//   · 0x10F905FF0 + 0x38：当前活跃游戏上下文/ClientInstance 指针（未进入世界时为 0）。
//
// 安全边界：
//   1. 调用前校验主程序 UUID、函数序言字节、全局上下文/活跃对象指针；
//      任一不过即失败返回，不触碰未验证地址。
//   2. 全部内存读取走 vm_read_overwrite，不直接解引用来路不明的指针。
//   3. 发送是主线程同步调用；不跑重型探针、不阻塞、不弹窗。
// ============================================================
#import "QuickChatSender.h"
#import "QuickChatDefines.h"
#import <mach-o/loader.h>
#import <mach-o/dyld.h>
#import <mach/mach.h>
#import <mach/vm_map.h>
#import <string.h>
#import <stdlib.h>

#pragma mark - 主程序逆向锚点（未滑动 VA；运行期 = VA + slide）

// __TEXT 区间（静态，用于确认目标函数确实落在代码段）
static const uint64_t QCTextStartVA = 0x100000000ULL;
static const uint64_t QCTextEndVA   = 0x10EA04000ULL;
// __DATA_CONST + __DATA + BSS 区间（静态，用于确认 vtable / 全局对象归属）
static const uint64_t QCDataStartVA = 0x10EA04000ULL;
static const uint64_t QCDataEndVA   = 0x10FB44000ULL;

// 网易脚本 API `sendChatMsg` 内部实现：void sendChatMsg(const char *utf8)
static const uint64_t QCSendChatMsgVA = 0x103D5C534ULL;
// 全局游戏上下文访问器：返回 GlobalContext*（懒初始化）
static const uint64_t QCCtxAccessorVA = 0x10860EAE0ULL;
// 全局上下文对象（BSS）；+0x38 为当前活跃游戏上下文/ClientInstance 指针
static const uint64_t QCGlobalCtxVA   = 0x10F905FF0ULL;
static const uint64_t QCGlobalActiveOff = 0x38ULL;

// 函数序言字节指纹（防止版本不符时误调）
static const uint32_t QCSendPrologue[6] = {
    0xA9BB67FAu, 0xA9015FF8u, 0xA90257F6u, 0xA9034FF4u, 0xA9047BFDu, 0x910103FDu
};
static const uint32_t QCCtxAccessorPrologue[6] = {
    0xA9BE4FF4u, 0xA9017BFDu, 0x910043FDu, 0xF00397A8u, 0x91362108u, 0x08DFFD08u
};

#pragma mark - 安全内存读取（vm_read_overwrite）

/// 只读拷贝；要求读满 size 字节才算成功。绝不直接解引用未验证指针。
static BOOL qc_vm_read(uintptr_t addr, void *out, size_t size) {
    if (addr < 0x1000ULL || out == NULL || size == 0) return NO;
    vm_size_t got = 0;
    kern_return_t kr = vm_read_overwrite(mach_task_self(),
                                         (vm_address_t)addr,
                                         (vm_size_t)size,
                                         (vm_address_t)out,
                                         &got);
    return (kr == KERN_SUCCESS && got == size);
}

static BOOL qc_read_u64(uintptr_t addr, uint64_t *out) {
    uint64_t v = 0;
    if (!qc_vm_read(addr, &v, sizeof(v))) return NO;
    if (out) *out = v;
    return YES;
}

#pragma mark - 主程序镜像与 UUID

static mach_header_64 *qc_exec_header(intptr_t *slideOut) {
    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; i++) {
        const struct mach_header *h = _dyld_get_image_header(i);
        if (h == NULL) continue;
        // 先按 mach_header 读 filetype；确认 64 位且为可执行主程序
        if (h->filetype != MH_EXECUTE) continue;
        if (h->magic != MH_MAGIC_64) continue;
        if (slideOut) *slideOut = _dyld_get_image_vmaddr_slide(i);
        return (mach_header_64 *)h;
    }
    return NULL;
}

static BOOL qc_read_uuid(const mach_header_64 *h, uint8_t out[16]) {
    if (h == NULL || h->magic != MH_MAGIC_64 || out == NULL) return NO;
    const uint8_t *p = (const uint8_t *)h + sizeof(struct mach_header_64);
    const uint8_t *end = p + h->sizeofcmds;
    for (uint32_t i = 0; i < h->ncmds; i++) {
        if (p + sizeof(struct load_command) > end) return NO;
        const struct load_command *lc = (const struct load_command *)p;
        if (lc->cmdsize < sizeof(struct load_command)) return NO;
        if (p + lc->cmdsize > end) return NO;
        if (lc->cmd == LC_UUID && lc->cmdsize >= sizeof(struct uuid_command)) {
            const struct uuid_command *uc = (const struct uuid_command *)p;
            memcpy(out, uc->uuid, 16);
            return YES;
        }
        p += lc->cmdsize;
    }
    return NO;
}

static NSString *qc_uuid_string(const uint8_t u[16]) {
    return [NSString stringWithFormat:
        @"%02X%02X%02X%02X-%02X%02X-%02X%02X-%02X%02X-%02X%02X%02X%02X%02X%02X",
        u[0], u[1], u[2], u[3], u[4], u[5], u[6], u[7],
        u[8], u[9], u[10], u[11], u[12], u[13], u[14], u[15]];
}

static BOOL qc_va_in_range(uint64_t staticVA, intptr_t slide, uint64_t lo, uint64_t hi) {
    if (staticVA < lo || staticVA >= hi) return NO;
    // 运行期地址只做范围判断；实际访问仍经 vm_read_overwrite
    uint64_t rt = staticVA + (uint64_t)slide;
    uint64_t rtLo = lo + (uint64_t)slide;
    uint64_t rtHi = hi + (uint64_t)slide;
    return (rt >= rtLo && rt < rtHi);
}

static BOOL qc_verify_prologue(uint64_t staticVA, intptr_t slide,
                               const uint32_t *expect, NSUInteger words) {
    if (expect == NULL || words == 0 || words > 8) return NO;
    if (!qc_va_in_range(staticVA, slide, QCTextStartVA, QCTextEndVA)) return NO;
    uint32_t buf[8] = {0};
    uintptr_t rt = (uintptr_t)(staticVA + (uint64_t)slide);
    if (!qc_vm_read(rt, buf, words * sizeof(uint32_t))) return NO;
    return memcmp(buf, expect, words * sizeof(uint32_t)) == 0;
}

#pragma mark - 真实发送路径解析与校验

typedef struct {
    BOOL      uuidOK;
    BOOL      prologueOK;
    BOOL      ctxOK;
    intptr_t  slide;
    uintptr_t sendFnRT;
    uintptr_t globalCtxRT;
    uintptr_t activeCtx;
    uintptr_t activeVtable;
    // ARC 下 C 结构体不能持有 strong 对象；失败文案只在当前调用栈内使用，
    // 由外层 autorelease pool 保证存活到提示展示前。
    __unsafe_unretained NSString *failure;   // nil = 就绪；非 nil = 展示给用户的失败原因
} QCSendPath;

static void qc_resolve_send_path(QCSendPath *out) {
    if (out == NULL) return;
    out->uuidOK = NO;
    out->prologueOK = NO;
    out->ctxOK = NO;
    out->slide = 0;
    out->sendFnRT = 0;
    out->globalCtxRT = 0;
    out->activeCtx = 0;
    out->activeVtable = 0;
    out->failure = @"发送入口尚未就绪";

    intptr_t slide = 0;
    mach_header_64 *h = qc_exec_header(&slide);
    if (h == NULL) {
        out->failure = @"未找到主程序镜像";
        return;
    }
    out->slide = slide;

    uint8_t u[16] = {0};
    if (!qc_read_uuid(h, u)) {
        out->failure = @"读取主程序 UUID 失败";
        return;
    }
    NSString *actual = qc_uuid_string(u);
    out->uuidOK = [actual caseInsensitiveCompare:QCExpectedBundleUUID] == NSOrderedSame;
    if (!out->uuidOK) {
        out->failure = [NSString stringWithFormat:@"主程序版本不匹配（%@）", actual ?: @"未知"];
        return;
    }

    // 发送函数 + 上下文访问器序言校验
    BOOL sendOK = qc_verify_prologue(QCSendChatMsgVA, slide, QCSendPrologue, 6);
    BOOL ctxFnOK = qc_verify_prologue(QCCtxAccessorVA, slide, QCCtxAccessorPrologue, 6);
    out->prologueOK = (sendOK && ctxFnOK);
    if (!sendOK) {
        out->failure = @"发送入口校验失败（主程序版本不符）";
        return;
    }
    if (!ctxFnOK) {
        out->failure = @"游戏上下文入口校验失败（主程序版本不符）";
        return;
    }
    out->sendFnRT = (uintptr_t)(QCSendChatMsgVA + (uint64_t)slide);

    // 全局上下文对象位于主程序 BSS；先校验范围再只读
    if (!qc_va_in_range(QCGlobalCtxVA, slide, QCTextStartVA, QCDataEndVA)) {
        out->failure = @"全局上下文地址越界";
        return;
    }
    out->globalCtxRT = (uintptr_t)(QCGlobalCtxVA + (uint64_t)slide);

    // R90：先调用已校验序言的全局上下文访问器（触发懒初始化，返回全局对象指针），
    // 再读 +0x38 活跃上下文；若返回 0 则仍回退到 BSS 静态地址读取。
    uintptr_t activeBase = out->globalCtxRT;
    {
        uintptr_t accessorRT = (uintptr_t)(QCCtxAccessorVA + (uint64_t)slide);
        typedef uint64_t (*QCCtxAccessorReal)(void);
        uint64_t ret = ((QCCtxAccessorReal)accessorRT)();
        if (ret >= 0x10000ULL && (ret & 7ULL) == 0) activeBase = (uintptr_t)ret;
    }
    uint64_t active = 0;
    if (!qc_read_u64(activeBase + (uintptr_t)QCGlobalActiveOff, &active) || active == 0) {
        out->failure = @"请先进入游戏世界再发言";
        return;
    }
    if (active < 0x10000ULL || (active & 7ULL) != 0) {
        out->failure = @"请先进入游戏世界再发言";
        return;
    }
    uintptr_t activeRT = (uintptr_t)active;
    uint64_t vptr = 0;
    if (!qc_read_u64(activeRT, &vptr) || vptr == 0 || (vptr & 7ULL) != 0) {
        out->failure = @"游戏上下文暂不可用";
        return;
    }
    // 活跃对象应为游戏本体类：vtable 指针（减去 slide 后）落在主程序数据段内
    uint64_t staticVt = (uint64_t)vptr - (uint64_t)slide;
    if (staticVt < QCDataStartVA || staticVt >= QCDataEndVA) {
        out->failure = @"游戏上下文类型校验失败";
        return;
    }
    // 再确认 vtable 本身可读（避免悬挂指针）
    uint64_t firstSlot = 0;
    if (!qc_read_u64((uintptr_t)vptr, &firstSlot)) {
        out->failure = @"游戏上下文不可读";
        return;
    }
    // 0x108613688 会调用该上下文的 vtable slot 0x1F8 取当前会话对象；
    // 先校验该槽位确实指向主程序代码段，避免上下文类型不符时误调。
    uint64_t sessionGetter = 0;
    if (!qc_read_u64((uintptr_t)vptr + 0x1F8ULL, &sessionGetter) || sessionGetter == 0) {
        out->failure = @"游戏上下文接口不可用";
        return;
    }
    uint64_t staticGetter = sessionGetter - (uint64_t)slide;
    if (staticGetter < QCTextStartVA || staticGetter >= QCTextEndVA) {
        out->failure = @"游戏上下文接口校验失败";
        return;
    }
    out->activeCtx = activeRT;
    out->activeVtable = (uintptr_t)vptr;
    out->ctxOK = YES;
    out->failure = nil;
}

#pragma mark - RTTI 锚点校验（只读诊断；typeinfo 位于 vtable-8）

typedef struct {
    const char *name;
    uint64_t    vtableVA;   // 指向首个虚函数槽（对象 vptr）
    uint64_t    nameVA;     // RTTI 名串静态 VA
    NSInteger   slotCount;
    uint64_t    slots[6];
} QCAnchor;

static const QCAnchor QCAnchors[] = {
    // 发送侧 UI 控制器：slot3 = 0x1011B17A8 会调用 _sendChatMessage (0x1011B20C0)
    { "ChatScreenController",       0x10EADA1F0ULL, 0x10D0BB19AULL, 5,
        { 0x1011AFE40ULL, 0x1011AFE4CULL, 0x10110BBF8ULL, 0x1011B17A8ULL, 0x10110B87CULL } },
    { "ChatScreenController(子对象)", 0x10EADA3C0ULL, 0x10D0BB19AULL, 4,
        { 0x1011AFE44ULL, 0x1011AFE60ULL, 0, 0x1011B9594ULL } },
    { "ChatScreenControllerProxy",   0x10EADA3E0ULL, 0x10D0BB1B1ULL, 3,
        { 0x1011B9594ULL, 0x1011B9644ULL, 0x1011195C0ULL } },
    // 发送侧网络/包体系（证据链）
    { "ClientNetworkHandler",       0x10EB98A88ULL, 0x10D19E3E4ULL, 5,
        { 0x101DA82A8ULL, 0x101DA82ACULL, 0x101DE1F3CULL, 0x101DE1F40ULL, 0x101DE1F44ULL } },
    { "LegacyClientNetworkHandler", 0x10EB99340ULL, 0x10D19E431ULL, 5,
        { 0x101DCB4B0ULL, 0x101DCB4BCULL, 0x101DD7BE4ULL, 0x101DCBA64ULL, 0x101DCCA50ULL } },
    { "PacketSender(抽象)",          0x10F09EE18ULL, 0x10D6300C1ULL, 3,
        { 0, 0, 0x108B5B920ULL } },
    { "LoopbackPacketSender",       0x10ED5B0E0ULL, 0x10D6300AAULL, 5,
        { 0x104698238ULL, 0x104698284ULL, 0x10468E21CULL, 0x10468E22CULL, 0x10468E280ULL } },
    { "TextPacket",                 0x10EDB3538ULL, 0x10D6932BFULL, 5,
        { 0x10180A394ULL, 0x1050B67F4ULL, 0x1050A5D50ULL, 0x1050A5D58ULL, 0x1050A667CULL } },
};
static const NSUInteger QCAnchorCount = sizeof(QCAnchors) / sizeof(QCAnchors[0]);

typedef struct {
    BOOL      readable;
    BOOL      nameOK;
    NSInteger slotOK;
} QCAnchorResult;

static QCAnchorResult qc_verify_anchor(const QCAnchor *a, intptr_t slide) {
    QCAnchorResult r = { NO, NO, 0 };
    if (a == NULL) return r;
    if (a->vtableVA < QCDataStartVA || a->vtableVA >= QCDataEndVA) return r;
    uintptr_t vtRT = (uintptr_t)(a->vtableVA + (uint64_t)slide);
    uint64_t ti = 0;
    if (!qc_read_u64(vtRT - 8ULL, &ti) || ti == 0) return r;
    r.readable = YES;

    uint64_t namePtr = 0;
    if (qc_read_u64((uintptr_t)ti + 8ULL, &namePtr)) {
        uint64_t expect = a->nameVA + (uint64_t)slide;
        r.nameOK = (namePtr == expect);
    }
    for (NSInteger s = 0; s < a->slotCount && s < 6; s++) {
        if (a->slots[s] == 0) continue;
        uint64_t slotPtr = 0;
        if (!qc_read_u64(vtRT + (uintptr_t)s * 8ULL, &slotPtr)) continue;
        uint64_t staticSlot = slotPtr - (uint64_t)slide;
        if (slotPtr != 0 && staticSlot >= QCTextStartVA && staticSlot < QCTextEndVA) {
            r.slotOK++;
        }
    }
    return r;
}

#pragma mark - 文本清洗

/// 折叠换行/回车为空格并裁剪首尾空白（聊天栏为单行）。
static NSString *qc_sanitize_text(NSString *text) {
    if (text == nil || ![text isKindOfClass:[NSString class]]) return @"";
    NSMutableString *s = [text mutableCopy];
    [s replaceOccurrencesOfString:@"\r\n" withString:@" " options:0 range:NSMakeRange(0, s.length)];
    [s replaceOccurrencesOfString:@"\r" withString:@" " options:0 range:NSMakeRange(0, s.length)];
    [s replaceOccurrencesOfString:@"\n" withString:@" " options:0 range:NSMakeRange(0, s.length)];
    [s replaceOccurrencesOfString:@"\t" withString:@" " options:0 range:NSMakeRange(0, s.length)];
    return [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

/// 按 UTF-8 字符边界截断到 maxBytes 内；非法字节直接截断。
static NSData * _Nullable qc_truncate_utf8(NSData *data, NSUInteger maxBytes) {
    if (data.length == 0) return nil;
    if (data.length <= maxBytes) return data;
    const uint8_t *b = (const uint8_t *)data.bytes;
    NSUInteger i = 0, lastGood = 0;
    while (i < data.length) {
        uint8_t c = b[i];
        NSUInteger need = 1;
        if ((c & 0x80) == 0) {
            need = 1;
        } else if ((c & 0xE0) == 0xC0) {
            need = 2;
        } else if ((c & 0xF0) == 0xE0) {
            need = 3;
        } else if ((c & 0xF8) == 0xF0) {
            need = 4;
        } else {
            i++; // 非法首字节，跳过
            continue;
        }
        if (i + need > data.length || i + need > maxBytes) break;
        BOOL contOK = YES;
        for (NSUInteger k = 1; k < need; k++) {
            if ((b[i + k] & 0xC0) != 0x80) { contOK = NO; break; }
        }
        if (!contOK) { i++; continue; }
        i += need;
        lastGood = i;
    }
    if (lastGood == 0) return nil;
    return [data subdataWithRange:NSMakeRange(0, lastGood)];
}

#pragma mark - 发送器

static QCSendHook qc_send_hook = nil;

@interface QCGameSender : NSObject <QuickChatSending>
@end

@implementation QCGameSender

- (BOOL)sendText:(NSString *)text
         message:(NSString * _Nullable * _Nullable)msgOut {
    if (msgOut) *msgOut = nil;

    // 发送入口依赖游戏主线程对象与 UI/事件系统
    if (![NSThread isMainThread]) {
        if (msgOut) *msgOut = @"内部错误：发送未在主线程";
        return NO;
    }

    // 已注入验证过的实现 → 全权交给它
    if (qc_send_hook != nil) {
        return qc_send_hook(text ?: @"");
    }

    NSString *clean = qc_sanitize_text(text);
    if (clean.length == 0) {
        if (msgOut) *msgOut = @"先输入一句话";
        return NO;
    }

    NSData *utf8 = [clean dataUsingEncoding:NSUTF8StringEncoding];
    if (utf8.length == 0) {
        if (msgOut) *msgOut = @"话术编码无效";
        return NO;
    }
    NSData *capped = qc_truncate_utf8(utf8, QCMaxPhraseUTF8Bytes);
    if (capped == nil || capped.length == 0) {
        if (msgOut) *msgOut = @"话术过长";
        return NO;
    }

    // 轻量只读校验：UUID + 序言 + 全局上下文（不跑重型探针）
    QCSendPath env;
    qc_resolve_send_path(&env);
    if (env.failure != nil || !env.ctxOK || env.sendFnRT == 0) {
        if (msgOut) *msgOut = env.failure ?: @"发送入口不可用";
        NSLog(@"[QuickChat] 发送前置校验未通过：%@", env.failure ?: @"未知");
        return NO;
    }

    char cbuf[256];
    memset(cbuf, 0, sizeof(cbuf));
    if (capped.length >= sizeof(cbuf)) {
        if (msgOut) *msgOut = @"话术过长";
        return NO;
    }
    memcpy(cbuf, capped.bytes, capped.length);
    cbuf[capped.length] = '\0';

    static BOOL sInFlight = NO;
    if (sInFlight) {
        if (msgOut) *msgOut = @"正在发送，请稍候";
        return NO;
    }
    sInFlight = YES;

    BOOL ok = NO;
    @try {
        // 已校验：0x103D5C534 的序言 + 主程序 UUID + 活跃上下文
        typedef void (*QCSendChatMsgFn)(const char *);
        QCSendChatMsgFn fn = (QCSendChatMsgFn)env.sendFnRT;
        fn(cbuf);
        ok = YES;
    } @catch (NSException *e) {
        NSLog(@"[QuickChat] 发送异常已拦截：%@", e.reason);
        if (msgOut) *msgOut = @"发送异常，请重试";
        ok = NO;
    } @finally {
        sInFlight = NO;
    }

    if (ok) {
        NSLog(@"[QuickChat] 已提交游戏聊天发送（%lu 字节）", (unsigned long)capped.length);
    }
    return ok;
}

@end

#pragma mark - 对外入口

@implementation QuickChatSender

+ (id<QuickChatSending>)defaultSender {
    return [[QCGameSender alloc] init];
}

+ (void)setSendHook:(nullable QCSendHook)hook {
    qc_send_hook = [hook copy];
    NSLog(@"[QuickChat] 发送钩子已%@", hook ? @"注入" : @"清除");
}

+ (NSString *)diagnosticReport {
    NSMutableString *r = [NSMutableString string];
    [r appendFormat:@"— QuickChat 诊断报告（%@）—\n",
        [NSDateFormatter localizedStringFromDate:[NSDate date]
                                       dateStyle:NSDateFormatterMediumStyle
                                       timeStyle:NSDateFormatterMediumStyle]];

    // 先取 UUID / slide 基础信息
    intptr_t slide = 0;
    mach_header_64 *h = qc_exec_header(&slide);
    uint8_t u[16] = {0};
    BOOL uuidRead = (h != NULL) && qc_read_uuid(h, u);
    NSString *actual = uuidRead ? qc_uuid_string(u) : nil;
    BOOL uuidOK = uuidRead && [actual caseInsensitiveCompare:QCExpectedBundleUUID] == NSOrderedSame;
    [r appendFormat:@"① 主程序 UUID：期望 %@\n", QCExpectedBundleUUID];
    [r appendFormat:@"   实际 %@  匹配:%@  slide=0x%llX\n",
        actual ?: @"<读取失败>", uuidOK ? @"✅" : @"❌ 版本不符，全部锚点作废",
        (unsigned long long)slide];

    // 真实发送路径状态
    QCSendPath env;
    qc_resolve_send_path(&env);
    [r appendFormat:@"② 真实发送入口（网易 sendChatMsg 内部函数）\n"];
    [r appendFormat:@"   静态 VA 0x%llX → 运行期 0x%llX  序言校验:%@\n",
        (unsigned long long)QCSendChatMsgVA,
        (unsigned long long)(QCSendChatMsgVA + (uint64_t)slide),
        env.prologueOK ? @"✅" : @"❌"];
    [r appendFormat:@"   签名 void(const char *utf8)；全局上下文 0x%llX+slide=0x%llX\n",
        (unsigned long long)QCGlobalCtxVA, (unsigned long long)env.globalCtxRT];
    if (env.ctxOK) {
        [r appendFormat:@"   活跃上下文:%@  vtable=0x%llX\n", @"✅", (unsigned long long)env.activeVtable];
    } else {
        [r appendFormat:@"   活跃上下文:%@（%@）\n", @"❌", env.failure ?: @"未就绪"];
    }

    // RTTI 锚点（typeinfo 位于 vptr-8）
    [r appendFormat:@"③ RTTI 锚点（运行期只读校验，typeinfo=vtable-8）\n"];
    for (NSUInteger i = 0; i < QCAnchorCount; i++) {
        const QCAnchor *a = &QCAnchors[i];
        QCAnchorResult res = qc_verify_anchor(a, slide);
        NSString *flag = (res.readable && res.nameOK) ? @"✅" : @"❌";
        [r appendFormat:@"   %@ %@  虚表 0x%llX  名串:%@  槽位 %ld/%ld\n",
            flag, [NSString stringWithUTF8String:a->name],
            (unsigned long long)a->vtableVA,
            res.nameOK ? @"✔" : @"✘",
            (long)res.slotOK, (long)a->slotCount];
    }

    [r appendFormat:@"④ 结论：默认发送器调用 0x%llX（序言+UUID+上下文校验通过后）；\n",
        (unsigned long long)QCSendChatMsgVA];
    [r appendString:@"   若发送仍失败，先看②的失败原因；未进入世界时 +0x38 为 0 属于正常保护。\n"];
    [r appendString:@"   ChatScreenController::_sendChatMessage=0x1011B20C0（slot3=0x1011B17A8）\n"];
    [r appendString:@"   作为逆向对照证据保留：同一套 TextPacket 发送链。\n"];
    return r;
}

+ (NSArray<NSDictionary *> *)candidateAddresses {
    intptr_t slide = 0;
    mach_header_64 *h = qc_exec_header(&slide);
    intptr_t useSlide = h ? slide : 0;

    NSMutableArray<NSDictionary *> *out = [NSMutableArray array];
    void (^add)(NSString *, NSString *, NSString *, uint64_t, NSString *, NSString *) =
        ^(NSString *kind, NSString *needle, NSString *detail, uint64_t va, NSString *sect, NSString *conf) {
        uint64_t rt = va + (uint64_t)useSlide;
        [out addObject:@{
            @"kind": kind,
            @"needle": needle,
            @"detail": detail,
            @"address": [NSString stringWithFormat:@"0x%llX", (unsigned long long)rt],
            @"section": sect,
            @"confidence": conf,
        }];
    };

    add(@"函数", @"sendChatMsg", @"网易脚本 API sendChatMsg 内部实现 void(const char*)", QCSendChatMsgVA, @"__TEXT.__text", @"高");
    add(@"函数", @"_sendChatMessage", @"ChatScreenController::_sendChatMessage()", 0x1011B20C0ULL, @"__TEXT.__text", @"高");
    add(@"函数", @"_sendChatMessage(slot3)", @"ChatScreenController vtable slot3 → _sendChatMessage", 0x1011B17A8ULL, @"__TEXT.__text", @"高");
    add(@"函数", @"GlobalContext", @"全局上下文访问器（懒初始化）", QCCtxAccessorVA, @"__TEXT.__text", @"高");
    add(@"全局", @"GlobalContext", @"全局上下文对象；+0x38 为活跃上下文/ClientInstance", QCGlobalCtxVA, @"__DATA(BSS)", @"高");
    add(@"虚表", @"ChatScreenController", @"ChatScreenController 主虚表", 0x10EADA1F0ULL, @"__DATA_CONST.__const", @"高");
    add(@"虚表", @"TextPacket", @"TextPacket 虚表（type=Chat 文本包）", 0x10EDB3538ULL, @"__DATA_CONST.__const", @"高");
    add(@"虚表", @"ClientNetworkHandler", @"ClientNetworkHandler 虚表", 0x10EB98A88ULL, @"__DATA_CONST.__const", @"中");
    add(@"虚表", @"ClientInstance", @"ClientInstance 主虚表", 0x10EA92370ULL, @"__DATA_CONST.__const", @"中");
    return [out copy];
}

@end
