// ============================================================
// QuickChatSender.mm
// 快捷发言 · 发送层实现（只读探针 + RTTI 锚点校验 + 钩子预留）
//
// 逆向证据：04_逆向证据/大体积原始dump/08_rtti_scan.json（RTTI 虚表扫描）。
// 锚点均为未滑动 VA，运行期加 slide 换算；全部为只读，不调用游戏函数。
// ============================================================
#import "QuickChatSender.h"
#import "QuickChatDefines.h"
#import <mach-o/loader.h>
#import <mach-o/nlist.h>
#import <mach-o/dyld.h>
#import <mach/mach.h>
#import <mach/vm_map.h>
#import <string.h>

#pragma mark - C 层：主程序探测工具（只读）

static const uint64_t QCVAImageBase = 0x100000000ULL;   // arm64 PIE 标准 __TEXT vmaddr
static const uint64_t QCBoundsGuard = 0x20000000ULL;   // 512MB 越界保护

/// 找主可执行文件的 mach header（MH_EXECUTE，即 minecraftpe 本体）
static mach_header_64 *qc_exec_header(void) {
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        const struct mach_header *h = _dyld_get_image_header(i);
        if (h != NULL && h->filetype == MH_EXECUTE) {
            return (mach_header_64 *)h;
        }
    }
    return NULL;
}

static intptr_t qc_slide_of_header(const mach_header_64 *target) {
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        if ((const void *)target == (const void *)_dyld_get_image_header(i)) {
            return _dyld_get_image_vmaddr_slide(i);
        }
    }
    return 0;
}

static BOOL qc_read_uuid(const mach_header_64 *h, uint8_t out[16]) {
    if (h == NULL || h->magic != MH_MAGIC_64) return NO;
    const uint8_t *p = (const uint8_t *)h + sizeof(struct mach_header_64);
    for (uint32_t i = 0; i < h->ncmds; i++) {
        const struct load_command *lc = (const struct load_command *)p;
        if (lc->cmd == LC_UUID) {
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

/// 越界保护：addr 是否落在主程序镜像可读区间内
static BOOL qc_in_bounds(uintptr_t addr, uintptr_t imgBase) {
    return addr >= imgBase && addr < imgBase + QCBoundsGuard;
}

/// 读取 8 字节指针；越界返回 0
static uint64_t qc_read_u64(uintptr_t addr, uintptr_t imgBase) {
    if (!qc_in_bounds(addr, imgBase) || (addr & 7ULL) != 0) return 0;
    // R40：改用 vm_read_overwrite 安全读；旧实现直接解引用硬编码 RTTI 虚表，遇到未映射页
    // 或版本差异时点一下快捷发言就 SIGSEGV 闪退。
    uint64_t val = 0;
    vm_size_t sz = 0;
    kern_return_t kr = vm_read_overwrite(mach_task_self(), (vm_address_t)addr,
                                         sizeof(val), (vm_address_t)&val, &sz);
    if (kr != KERN_SUCCESS || sz != sizeof(val)) return 0;
    return val;
}

/// chained fixup / 运行期指针解析：raw 为 0 返回 0；已是运行期指针直接用，
/// 否则低 36 位解码为未滑动 VA 再加 slide。
static uintptr_t qc_resolve_ptr(uint64_t raw, uintptr_t imgBase, intptr_t slide) {
    if (raw == 0) return 0;
    if (raw >= imgBase) return (uintptr_t)raw;
    uint64_t low = raw & 0xFFFFFFFFFULL;
    if (low == 0) return 0;
    return (uintptr_t)(low - QCVAImageBase) + imgBase + (uintptr_t)slide;
}

#pragma mark - RTTI 锚点表（来自 08_rtti_scan.json，未滑动 VA）

typedef struct {
    const char   *name;        // 类名（报告展示用）
    uintptr_t     vtableVA;    // 虚表未滑动 VA
    uintptr_t     nameVA;      // RTTI 名串未滑动 VA（0 = 不校验名串）
    NSInteger     slotCount;
    uintptr_t     slots[6];    // 槽位函数未滑动 VA（0 = 空槽）
} QCAnchor;

static const QCAnchor QCAnchors[] = {
    // 发送侧候选 1：聊天控制器（UI 兜底路线）
    { "ChatScreenController(主虚表)", 0x10EADA1F0, 0x10D0BB19A, 5,
        { 0x1011AFE40, 0x1011AFE4C, 0x10110BBF8, 0x1011B17A8, 0x10110B87C, 0 } },
    { "ChatScreenController(子对象)", 0x10EADA3C0, 0x10D0BB19A, 4,
        { 0x1011AFE44, 0x1011AFE60, 0, 0x1011B9594, 0, 0 } },
    { "ChatScreenControllerProxy",   0x10EADA3E0, 0x10D0BB1B1, 3,
        { 0x1011B9594, 0x1011B9644, 0x1011195C0, 0, 0, 0 } },
    // 发送侧候选 2：网络处理器 / 发包器
    { "ClientNetworkHandler",        0x10EB98A88, 0x10D19E3E4, 5,
        { 0x101DA82A8, 0x101DA82AC, 0x101DE1F3C, 0x101DE1F40, 0x101DE1F44, 0 } },
    { "LegacyClientNetworkHandler", 0x10EB99340, 0x10D19E431, 5,
        { 0x101DCB4B0, 0x101DCB4BC, 0x101DD7BE4, 0x101DCBA64, 0x101DCCA50, 0 } },
    { "PacketSender(抽象)",          0x10F09EE18, 0x10D6300C1, 3,
        { 0, 0, 0x108B5B920, 0x108B5B924, 0x108B5B928, 0 } },
    { "LoopbackPacketSender",        0x10ED5B0E0, 0x10D6300AA, 5,
        { 0x104698238, 0x104698284, 0x10468E21C, 0x10468E22C, 0x10468E280, 0 } },
    { "FakePacketSender",             0x10F09ED90, 0x10DA8E7DE, 5,
        { 0x108B5B888, 0x108B5B88C, 0x108B5B8A0, 0x108B5B8A8, 0x108B5B8AC, 0 } },
    // 发送侧候选 3：TextPacket 类体系
    { "TextPacket",                   0x10EDB3538, 0x10D6932BF, 5,
        { 0x10180A394, 0x1050B67F4, 0x1050A5D50, 0x1050A5D58, 0x1050A667C, 0 } },
};
static const NSUInteger QCAnchorCount =
    sizeof(QCAnchors) / sizeof(QCAnchors[0]);

#pragma mark - 设备端只读自采集：关键词

static const char * const QC_SYMBOL_NEEDLES[] = {
    "sendChatMessage", "ChatScreenController", "TextPacket", "ChatPacket",
    "ClientNetworkHandler", "LegacyClientNetworkHandler", "PacketSender",
    "LoopbackPacketSender", "FakePacketSender", "PacketHandlerDispatcher",
    "NeEvent", "EventHook", "NetworkIdentifier", NULL
};
static const char * const QC_STRING_NEEDLES[] = {
    "sendChatMessage", "sendChatMsg", "TextPacket", "ChatPacket", "NeEvent",
    "ServerText", "accessibility.chat", NULL
};

static const char *qc_match_needle(const char *s, const char * const needles[]) {
    if (!s) return NULL;
    for (int i = 0; needles[i] != NULL; i++) {
        if (strstr(s, needles[i]) != NULL) return needles[i];
    }
    return NULL;
}

static void qc_enumerate_symbols(mach_header_64 *h, intptr_t slide,
                                 void (^cb)(const char *name, uintptr_t runtimeAddr)) {
    if (h == NULL || cb == NULL) return;
    const uint8_t *base = (const uint8_t *)h;
    const uint8_t *p = base + sizeof(struct mach_header_64);
    const struct symtab_command *symtab = NULL;
    for (uint32_t i = 0; i < h->ncmds; i++) {
        const struct load_command *lc = (const struct load_command *)p;
        if (lc->cmd == LC_SYMTAB) { symtab = (const struct symtab_command *)p; break; }
        p += lc->cmdsize;
    }
    if (symtab == NULL) return;

    const struct nlist_64 *nl = (const struct nlist_64 *)(base + symtab->symoff);
    const char *strs = (const char *)(base + symtab->stroff);
    for (uint32_t i = 0; i < symtab->nsyms; i++) {
        if ((nl[i].n_type & N_TYPE) != N_SECT) continue;
        const char *s = strs + nl[i].n_un.n_strx;
        if (s == NULL || *s == '\0') continue;
        cb(s, (uintptr_t)nl[i].n_value + (uintptr_t)slide);
    }
}

static BOOL qc_is_string_section(const char *sect) {
    return strcmp(sect, "__cstring") == 0 ||
           strcmp(sect, "__objc_methname") == 0 ||
           strcmp(sect, "__objc_classname") == 0 ||
           strcmp(sect, "__const") == 0;
}

static void qc_enumerate_string_sections(mach_header_64 *h, intptr_t slide,
                                         void (^cb)(const char *sect, const char *str, uintptr_t runtimeAddr)) {
    if (h == NULL || cb == NULL) return;
    const uint8_t *base = (const uint8_t *)h;
    const uint8_t *p = base + sizeof(struct mach_header_64);
    for (uint32_t i = 0; i < h->ncmds; i++) {
        const struct load_command *lc = (const struct load_command *)p;
        if (lc->cmd == LC_SEGMENT_64) {
            const segment_command_64 *seg = (const segment_command_64 *)p;
            const section_64 *sect = (const section_64 *)((const uint8_t *)seg + sizeof(segment_command_64));
            for (uint32_t j = 0; j < seg->nsects; j++, sect++) {
                if (!qc_is_string_section(sect->sectname)) continue;
                const uint8_t *start = base + sect->offset;
                const uint8_t *end = start + sect->size;
                if (start < base || end <= start) continue;
                const uint8_t *cur = start;
                while (cur < end) {
                    size_t avail = (size_t)(end - cur);
                    size_t len = strnlen((const char *)cur, avail);
                    if (len > 0 && len < 256) {
                        uintptr_t addr = sect->addr + (uintptr_t)slide + (uintptr_t)(cur - start);
                        cb(sect->sectname, (const char *)cur, addr);
                    }
                    cur += len + 1;
                }
            }
        }
        p += lc->cmdsize;
    }
}

#pragma mark - 发送钩子存储

static QCSendHook qc_send_hook = nil;

#pragma mark - 探针发送器（未接入：只读校验 + 候选自采集，不发消息）

@interface QCProbeSender : NSObject <QuickChatSending>
- (void)probeOnce;
- (NSString *)probeReport;
- (NSArray<NSDictionary *> *)candidates;
@end

@implementation QCProbeSender {
    BOOL      _probed;
    BOOL      _uuidOK;
    NSString *_uuidActual;
    NSMutableArray<NSDictionary *> *_anchorResults;
    NSMutableArray<NSDictionary *> *_candidates;
}

- (void)probeOnce {
    if (_probed) return;
    _probed = YES;
    _anchorResults = [NSMutableArray array];
    _candidates = [NSMutableArray array];
    @try {
        mach_header_64 *h = qc_exec_header();
        if (h == NULL) return;

        uint8_t u[16];
        _uuidOK = qc_read_uuid(h, u);
        if (_uuidOK) _uuidActual = qc_uuid_string(u);

        if (_uuidOK && [_uuidActual isEqualToString:QCExpectedBundleUUID]) {
            [self verifyAnchors:h slide:qc_slide_of_header(h)];
        }
        [self collectCandidatesWithHeader:h slide:qc_slide_of_header(h)];
    } @catch (NSException *e) {
        NSLog(@"[QuickChat][探针] 异常已拦截：%@", e.reason);
    }

    NSLog(@"[QuickChat][探针] UUID匹配:%@ 锚点:%lu 候选:%lu",
          _uuidOK && [_uuidActual isEqualToString:QCExpectedBundleUUID] ? @"YES" : @"NO",
          (unsigned long)_anchorResults.count, (unsigned long)_candidates.count);
}

/// 运行期只读校验每条锚点：虚表可读 → typeinfo 槽 → 名串槽比对；槽位函数指针落在代码区。
- (void)verifyAnchors:(mach_header_64 *)h slide:(intptr_t)slide {
    uintptr_t imgBase = (uintptr_t)h;
    for (NSUInteger i = 0; i < QCAnchorCount; i++) {
        const QCAnchor *a = &QCAnchors[i];
        uintptr_t vtable = imgBase + (a->vtableVA - QCVAImageBase);
        BOOL readable = qc_in_bounds(vtable, imgBase);
        BOOL nameOK = NO;
        NSUInteger slotOK = 0;

        if (readable) {
            // 虚表 +8 = typeinfo 槽
            uint64_t tiRaw = qc_read_u64(vtable + 8, imgBase);
            uintptr_t typeinfo = qc_resolve_ptr(tiRaw, imgBase, slide);
            if (a->nameVA != 0 && typeinfo != 0) {
                uint64_t nameRaw = qc_read_u64(typeinfo + 8, imgBase);
                uintptr_t namePtr = qc_resolve_ptr(nameRaw, imgBase, slide);
                uintptr_t nameExpect = imgBase + (a->nameVA - QCVAImageBase);
                nameOK = (namePtr == nameExpect);
            } else if (a->nameVA == 0) {
                nameOK = YES;
            }
            for (NSInteger s = 0; s < a->slotCount; s++) {
                if (a->slots[s] == 0) continue;
                uint64_t slotRaw = qc_read_u64(vtable + (uintptr_t)s * 8, imgBase);
                uintptr_t slotFn = qc_resolve_ptr(slotRaw, imgBase, slide);
                if (qc_in_bounds(slotFn, imgBase)) slotOK++;
            }
        }

        [_anchorResults addObject:@{
            @"name": [NSString stringWithUTF8String:a->name],
            @"vtable": [NSString stringWithFormat:@"0x%llX", (unsigned long long)a->vtableVA],
            @"readable": @(readable),
            @"nameOK": @(nameOK),
            @"slotOK": @(slotOK),
            @"slotCount": @(a->slotCount),
        }];
    }
}

- (void)collectCandidatesWithHeader:(mach_header_64 *)h slide:(intptr_t)slide {
    NSMutableSet *keys = [NSMutableSet set];
    if (h == NULL) return;

    void (^add)(NSString *, NSString *, NSString *, uintptr_t, NSString *, BOOL) =
        ^(NSString *kind, NSString *needle, NSString *detail, uintptr_t addr, NSString *sect, BOOL high) {
        if (addr == 0) return;
        NSString *key = [NSString stringWithFormat:@"%@|%llu", kind, (unsigned long long)addr];
        if ([keys containsObject:key]) return;
        [keys addObject:key];
        [_candidates addObject:@{
            @"kind": kind,
            @"needle": needle,
            @"detail": detail,
            @"section": sect ?: @"",
            @"address": [NSString stringWithFormat:@"0x%llx", (unsigned long long)addr],
            @"confidence": high ? @"高" : @"中",
        }];
    };

    qc_enumerate_symbols(h, slide, ^(const char *name, uintptr_t runtimeAddr) {
        const char *needle = qc_match_needle(name, QC_SYMBOL_NEEDLES);
        if (needle == NULL) return;
        BOOL high = (strstr(name, "sendChatMessage") != NULL);
        add(@"符号", [NSString stringWithUTF8String:needle],
            [NSString stringWithUTF8String:name], runtimeAddr, @"symtab", high);
    });

    qc_enumerate_string_sections(h, slide, ^(const char *sect, const char *str, uintptr_t runtimeAddr) {
        const char *needle = qc_match_needle(str, QC_STRING_NEEDLES);
        if (needle == NULL) return;
        NSString *snippet = [NSString stringWithUTF8String:str];
        if (snippet.length > 64) snippet = [snippet substringToIndex:64];
        add(@"字符串", [NSString stringWithUTF8String:needle], snippet, runtimeAddr,
            [NSString stringWithUTF8String:sect], NO);
    });
}

- (BOOL)sendText:(NSString *)text
         message:(NSString * _Nullable * _Nullable)msgOut {
    // R40：发送入口本来就没接入；点一下黑胶囊时旧代码先跑 probeOnce 去读一堆硬编码 RTTI 地址，
    // 某些版本页不可读直接闪退。这里不再触发探针，只返回明确失败提示（诊断报告仍可单独打开）。
    if (![NSThread isMainThread]) {
        if (msgOut) *msgOut = @"内部错误：发送未在主线程";
        return NO;
    }

    // 已注入验证过的实现 → 全权交给它
    if (qc_send_hook != nil) {
        return qc_send_hook(text);
    }

    // 未接入：诚实返回失败，绝不假装成功（旧调试桩已作废）。
    if (msgOut) *msgOut = @"发送入口未接入：候选锚点已登记，待真机动态定位实例与调用约定";
    return NO;
}

- (NSString *)probeReport {
    [self probeOnce];

    NSMutableString *r = [NSMutableString string];
    [r appendFormat:@"— QuickChat 诊断报告（%@）—\n",
        [NSDateFormatter localizedStringFromDate:[NSDate date]
                                       dateStyle:NSDateFormatterMediumStyle
                                       timeStyle:NSDateFormatterMediumStyle]];
    [r appendFormat:@"① 主程序UUID : 期望 %@\n", QCExpectedBundleUUID];
    [r appendFormat:@"               实际 %@  匹配:%@\n",
        _uuidActual ?: @"<读取失败>",
        (_uuidOK && [_uuidActual isEqualToString:QCExpectedBundleUUID]) ? @"✅" : @"❌ 版本不对，全部锚点作废"];

    [r appendFormat:@"② RTTI 锚点表（运行期只读校验）\n"];
    for (NSDictionary *a in _anchorResults) {
        NSString *flag = ([a[@"readable"] boolValue] && [a[@"nameOK"] boolValue]) ? @"✅" : @"❌";
        [r appendFormat:@"   %@ %@  虚表 %@  名串:%@  槽位 %@/%@\n",
            flag, a[@"name"], a[@"vtable"],
            [a[@"nameOK"] boolValue] ? @"✔" : @"✘",
            a[@"slotOK"], a[@"slotCount"]];
    }

    [r appendFormat:@"③ 设备端自采集候选（符号/字符串，运行期地址）：共 %lu 条\n",
        (unsigned long)_candidates.count];
    NSUInteger shown = MIN(_candidates.count, (NSUInteger)40);
    for (NSUInteger i = 0; i < shown; i++) {
        NSDictionary *c = _candidates[i];
        [r appendFormat:@"   [%@|%@] %@ → %@  <%@>\n",
            c[@"confidence"], c[@"kind"], c[@"needle"], c[@"address"], c[@"detail"]];
    }
    if (_candidates.count > shown) {
        [r appendFormat:@"   …其余 %lu 条略\n", (unsigned long)(_candidates.count - shown)];
    }

    [r appendString:@"④ 结论：发送入口未接入。上述锚点/候选均为静态线索；\n"];
    [r appendString:@"   实例获取与调用约定（this/参数/返回）须真机动态复核，复核通过后注入 setSendHook。\n"];
    return r;
}

- (NSArray<NSDictionary *> *)candidates {
    return [_candidates copy] ?: @[];
}

@end

#pragma mark - 对外入口

@implementation QuickChatSender

+ (id<QuickChatSending>)defaultSender {
    return [[QCProbeSender alloc] init];
}

+ (void)setSendHook:(nullable QCSendHook)hook {
    qc_send_hook = [hook copy];
    NSLog(@"[QuickChat] 发送钩子已%@", hook ? @"注入" : @"清除");
}

+ (NSString *)diagnosticReport {
    QCProbeSender *s = [[QCProbeSender alloc] init];
    return [s probeReport];
}

+ (NSArray<NSDictionary *> *)candidateAddresses {
    QCProbeSender *s = [[QCProbeSender alloc] init];
    [s probeOnce];
    return [s candidates];
}

@end
