// ============================================================
// QuickChatManager.mm
// 快捷发言 · 数据层 + 协调器实现
// R47：多条话术持久化（QuickChatItems 数组）+ 当前选中下标；
// 添加 → 选中该条并让悬浮按钮进入拖拽编辑态 →「完成设置」存位；
// 悬浮按钮固定「快捷发言」，点一下直接把当前话术发到游戏聊天栏。
// ============================================================
#import "QuickChatManager.h"
#import "QuickChatDefines.h"
#import "QuickChatItem.h"
#import "QuickChatButton.h"
#import "QuickChatOverlay.h"
#import "CalenorUISfx.h"
#import <math.h>

@interface QuickChatManager ()
@property (nonatomic, strong) NSMutableArray<QuickChatItem *> *itemsM;
@property (nonatomic, assign, readwrite) NSInteger currentIndex;
@property (nonatomic, strong, nullable) QuickChatButton *capsule;
@property (nonatomic, strong, nullable) UIButton *doneButton;
@property (nonatomic, assign) BOOL installed;

- (void)loadItemsFromDefaults;
- (void)persist;
- (void)ensureCapsule;
- (void)refreshCapsuleDisplay;
- (CGPoint)defaultCapsuleCenter;
- (CGPoint)desiredCenterForItem:(QuickChatItem *)item;
- (CGPoint)clampCapsuleCenter:(CGPoint)c;
- (void)capsuleDidDrop:(QuickChatButton *)button center:(CGPoint)center;
- (void)showDoneButton;
- (void)hideDoneButton;
- (void)layoutDoneButton;
- (void)doneTapped;
- (void)orientationDidChange;
@end

@implementation QuickChatManager

+ (instancetype)shared {
    static QuickChatManager *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[self alloc] init]; });
    return s;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _itemsM = [NSMutableArray array];
        _currentIndex = 0;
        _sender = [QuickChatSender defaultSender];
    }
    return self;
}

- (NSArray<QuickChatItem *> *)items {
    return [self.itemsM copy];
}

- (nullable QuickChatItem *)currentItem {
    if (self.itemsM.count == 0) return nil;
    if (self.currentIndex < 0 || self.currentIndex >= (NSInteger)self.itemsM.count) return nil;
    return self.itemsM[(NSUInteger)self.currentIndex];
}

#pragma mark - 安装与恢复

- (void)installIfNeeded {
    if (self.installed) return;
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self installIfNeeded]; });
        return;
    }
    self.installed = YES;

    [self loadItemsFromDefaults];
    // R80：旧版本只要存过话术就自动挂快捷发言悬浮窗，导致未开启也压住登录/触控。
    // 现在默认不显示；只有用户主动开启/新添加话术才挂载。
    BOOL floatOn = [[NSUserDefaults standardUserDefaults] boolForKey:@"quickchat_float_enabled"];
    if (floatOn) {
        [QuickChatOverlay shared];
        [[QuickChatOverlay shared] attachToWindow:nil];
        [self ensureCapsule];
    }
    if (self.capsule) {
        // 恢复进来是常态（非编辑）；位置由持久化恢复。
        QuickChatItem *item = self.currentItem;
        CGPoint c = item ? [self desiredCenterForItem:item] : self.capsule.center;
        [self.capsule exitEditModeToCenter:c];
    }

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(orientationDidChange)
                                                 name:UIDeviceOrientationDidChangeNotification
                                               object:nil];

    NSLog(@"[QuickChat] 已安装，话术 %lu 条，当前第 %ld 条：%@",
          (unsigned long)self.itemsM.count, (long)self.currentIndex + 1,
          self.currentItem.text ?: @"（空）");
}

- (void)attachOverlayToWindow:(nullable UIWindow *)hostWindow {
    [self installIfNeeded];
    [[QuickChatOverlay shared] attachToWindow:hostWindow];
}

- (void)orientationDidChange {
    if (![NSThread isMainThread]) return;
    // 旋转后先让宿主/自建窗同步新尺寸并重新评估同场景可见宿主，再按新安全区钳制按钮。
    [[QuickChatOverlay shared] attachToWindow:nil];
    if (self.capsule) {
        QuickChatItem *item = self.currentItem;
        CGPoint c = item ? [self desiredCenterForItem:item] : self.capsule.center;
        self.capsule.center = [self clampCapsuleCenter:c];
    }
    [self layoutDoneButton];
}

#pragma mark - 持久化

- (void)loadItemsFromDefaults {
    [self.itemsM removeAllObjects];
    NSArray *saved = [[NSUserDefaults standardUserDefaults] arrayForKey:QCStorageKey];
    if ([saved isKindOfClass:[NSArray class]]) {
        for (id obj in saved) {
            if (![obj isKindOfClass:[NSDictionary class]]) continue;
            QuickChatItem *item = [QuickChatItem itemWithDictionary:(NSDictionary *)obj];
            if (item) [self.itemsM addObject:item];
        }
    }
    NSInteger idx = [[NSUserDefaults standardUserDefaults] integerForKey:QCQuickChatCurrentIndexKey];
    if (self.itemsM.count == 0) {
        idx = 0;
    } else if (idx < 0) {
        idx = 0;
    } else if (idx >= (NSInteger)self.itemsM.count) {
        idx = (NSInteger)self.itemsM.count - 1;
    }
    self.currentIndex = idx;
}

- (void)persist {
    NSMutableArray *arr = [NSMutableArray arrayWithCapacity:self.itemsM.count];
    for (QuickChatItem *item in self.itemsM) {
        [arr addObject:[item dictionaryValue]];
    }
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setObject:arr forKey:QCStorageKey];
    [ud setInteger:self.currentIndex forKey:QCQuickChatCurrentIndexKey];
    [ud synchronize];
}

- (NSString *)displayNameForItem:(QuickChatItem *)item {
    // R46：悬浮按钮固定显示“快捷发言”，不把具体话术暴露在屏幕上；点一下直接发送当前话术。
    return @"快捷发言";
}

#pragma mark - 添加 / 选中 / 删除

- (BOOL)addItemWithText:(NSString *)text
                 hint:(NSString * _Nullable * _Nullable)hintOut {
    if (![NSThread isMainThread]) {
        __block BOOL ok = NO;
        __block NSString *hint = nil;
        dispatch_sync(dispatch_get_main_queue(), ^{
            ok = [self addItemWithText:text hint:&hint];
        });
        if (hintOut) *hintOut = hint;
        return ok;
    }
    [self installIfNeeded];
    [[NSUserDefaults standardUserDefaults] setBool:YES forKey:@"quickchat_float_enabled"];
    [QuickChatOverlay shared];
    [[QuickChatOverlay shared] attachToWindow:nil];
    [self ensureCapsule];

    // 单行话术：换行/制表折叠为空格，裁剪首尾空白
    NSMutableString *m = [(text ?: @"") mutableCopy];
    [m replaceOccurrencesOfString:@"\r\n" withString:@" " options:0 range:NSMakeRange(0, m.length)];
    [m replaceOccurrencesOfString:@"\r" withString:@" " options:0 range:NSMakeRange(0, m.length)];
    [m replaceOccurrencesOfString:@"\n" withString:@" " options:0 range:NSMakeRange(0, m.length)];
    [m replaceOccurrencesOfString:@"\t" withString:@" " options:0 range:NSMakeRange(0, m.length)];
    NSString *trimmed = [m stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length == 0) {
        if (hintOut) *hintOut = @"先输入一句话再添加";
        return NO;
    }

    // 去重：已有同文案则直接选中它并进入定位编辑，不重复堆积
    for (NSUInteger i = 0; i < self.itemsM.count; i++) {
        QuickChatItem *existing = self.itemsM[i];
        if ([existing.text isEqualToString:trimmed]) {
            self.currentIndex = (NSInteger)i;
            [self persist];
            [self ensureCapsule];
            [self refreshCapsuleDisplay];
            // R51：添加/选中后保持“已放置”态，点悬浮按钮立即发送；定位改成长按或面板「调整位置」。
            QuickChatItem *cur = self.currentItem;
            if (self.capsule && cur) {
                CGPoint c = [self desiredCenterForItem:cur];
                [self.capsule exitEditModeToCenter:c];
            }
            [self hideDoneButton];
            [[NSNotificationCenter defaultCenter]
                postNotificationName:QuickChatItemsDidChangeNotification object:nil];
            return YES;
        }
    }

    QuickChatItem *item = [QuickChatItem itemWithText:trimmed];
    CGPoint c;
    if (self.itemsM.count == 0) {
        c = [self defaultCapsuleCenter];
    } else if (self.capsule) {
        c = [self clampCapsuleCenter:self.capsule.center];
    } else {
        c = [self defaultCapsuleCenter];
    }
    item.x = c.x;
    item.y = c.y;

    [self.itemsM addObject:item];
    self.currentIndex = (NSInteger)self.itemsM.count - 1;
    [self persist];

    [self ensureCapsule];
    [self refreshCapsuleDisplay];
    // R51：旧实现在这里自动 enterEditMode + showDoneButton，但 R47 的 overlay Auto Layout 又把按钮压成 0 尺寸，
    // 用户添加后既看不到「完成设置」，悬浮按钮又停在编辑态（点按被忽略）→ 表现就是“添加没用/点不动/发不出”。
    QuickChatItem *cur = self.currentItem;
    if (self.capsule && cur) {
        CGPoint c = [self desiredCenterForItem:cur];
        [self.capsule exitEditModeToCenter:c];
    }
    [self hideDoneButton];

    [[NSNotificationCenter defaultCenter]
        postNotificationName:QuickChatItemsDidChangeNotification object:nil];
    return YES;
}

- (void)beginEditingCapsule {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self beginEditingCapsule]; });
        return;
    }
    if (!self.currentItem) return;
    [self ensureCapsule];
    if (self.capsule) {
        [self.capsule enterEditMode];
        [self showDoneButton];
    }
}

- (BOOL)selectItemAtIndex:(NSInteger)index {
    if (![NSThread isMainThread]) {
        __block BOOL ok = NO;
        dispatch_sync(dispatch_get_main_queue(), ^{
            ok = [self selectItemAtIndex:index];
        });
        return ok;
    }
    if (index < 0 || index >= (NSInteger)self.itemsM.count) return NO;

    self.currentIndex = index;
    [self persist];

    [self ensureCapsule];
    QuickChatItem *item = self.currentItem;
    if (self.capsule && item) {
        CGPoint c = [self desiredCenterForItem:item];
        [self.capsule exitEditModeToCenter:c];
        [self capsuleDidDrop:self.capsule center:c];
    }
    [self hideDoneButton];

    [[NSNotificationCenter defaultCenter]
        postNotificationName:QuickChatItemsDidChangeNotification object:nil];
    return YES;
}

- (BOOL)deleteItemAtIndex:(NSInteger)index {
    if (![NSThread isMainThread]) {
        __block BOOL ok = NO;
        dispatch_sync(dispatch_get_main_queue(), ^{
            ok = [self deleteItemAtIndex:index];
        });
        return ok;
    }
    if (index < 0 || index >= (NSInteger)self.itemsM.count) return NO;

    [self.itemsM removeObjectAtIndex:(NSUInteger)index];

    if (self.itemsM.count == 0) {
        self.currentIndex = 0;
        [self persist];
        if (self.capsule) {
            [self.capsule removeFromSuperview];
            self.capsule = nil;
        }
        [self hideDoneButton];
        [[NSNotificationCenter defaultCenter]
            postNotificationName:QuickChatItemsDidChangeNotification object:nil];
        return YES;
    }

    if (index < self.currentIndex) self.currentIndex -= 1;
    if (self.currentIndex >= (NSInteger)self.itemsM.count) {
        self.currentIndex = (NSInteger)self.itemsM.count - 1;
    }
    if (self.currentIndex < 0) self.currentIndex = 0;
    [self persist];

    [self ensureCapsule];
    [self refreshCapsuleDisplay];
    QuickChatItem *item = self.currentItem;
    if (self.capsule && item) {
        CGPoint c = [self desiredCenterForItem:item];
        [self.capsule exitEditModeToCenter:c];
    }
    [self hideDoneButton];

    [[NSNotificationCenter defaultCenter]
        postNotificationName:QuickChatItemsDidChangeNotification object:nil];
    return YES;
}

#pragma mark - 胶囊

- (void)ensureCapsule {
    if (self.capsule) return;
    QuickChatItem *item = self.currentItem;
    if (!item) return;

    QuickChatButton *b = [QuickChatButton buttonWithItem:item
                                             displayText:[self displayNameForItem:item]];
    __weak typeof(self) ws = self;
    b.onTap  = ^(QuickChatButton *btn) { [ws sendCurrent]; };
    b.onDrop = ^(QuickChatButton *btn, CGPoint c) { [ws capsuleDidDrop:btn center:c]; };
    b.onBeginEdit = ^(QuickChatButton *btn) { [ws beginEditingCapsule]; };

    self.capsule = b;
    [[QuickChatOverlay shared] addSubviewTopmost:b];
    b.center = [self desiredCenterForItem:item];
}

- (void)refreshCapsuleDisplay {
    QuickChatButton *b = self.capsule;
    if (!b) return;
    QuickChatItem *item = self.currentItem;
    [b applyDisplayText:[self displayNameForItem:item]];
    if (item) {
        b.center = [self desiredCenterForItem:item];
    }
}

- (CGPoint)defaultCapsuleCenter {
    UIView *sv = [QuickChatOverlay shared].container;
    UIEdgeInsets sa = sv ? sv.safeAreaInsets : UIEdgeInsetsZero;
    CGSize bs = sv ? sv.bounds.size : [UIScreen mainScreen].bounds.size;
    CGSize sz = self.capsule ? self.capsule.bounds.size
                             : [QuickChatButton sizeForDisplayText:@"快捷发言"];
    CGFloat w = MAX(sz.width, 108.0);
    CGFloat h = QCButtonH;
    CGFloat x = bs.width - sa.right - QCScreenMargin - w / 2.0;
    CGFloat y = sa.top + QCScreenMargin + h / 2.0 + 64.0;
    CGPoint c = CGPointMake(x, y);
    return [self clampCapsuleCenter:c];
}

/// 条目中心坐标；无效/未初始化坐标回落到默认位置，并钳制到屏幕安全区。
- (CGPoint)desiredCenterForItem:(QuickChatItem *)item {
    if (!item) return [self defaultCapsuleCenter];
    CGPoint c = CGPointMake(item.x, item.y);
    if (!isfinite(c.x) || !isfinite(c.y) || (c.x == 0.0 && c.y == 0.0)) {
        c = [self defaultCapsuleCenter];
    } else {
        c = [self clampCapsuleCenter:c];
    }
    item.x = c.x;
    item.y = c.y;
    return c;
}

- (CGPoint)clampCapsuleCenter:(CGPoint)c {
    UIView *sv = [QuickChatOverlay shared].container;
    if (!sv) return c;
    UIEdgeInsets sa = sv.safeAreaInsets;
    CGRect b = sv.bounds;
    CGSize sz = self.capsule ? self.capsule.bounds.size
                             : [QuickChatButton sizeForDisplayText:@"快捷发言"];
    CGFloat hw = MAX(sz.width, 108.0) / 2.0;
    CGFloat hh = QCButtonH / 2.0;
    CGFloat minX = sa.left + QCScreenMargin + hw;
    CGFloat maxX = b.size.width - sa.right - QCScreenMargin - hw;
    CGFloat minY = sa.top + QCScreenMargin + hh;
    CGFloat maxY = b.size.height - sa.bottom - QCScreenMargin - hh;
    if (minX > maxX) minX = maxX = b.size.width / 2.0;
    if (minY > maxY) minY = maxY = b.size.height / 2.0;
    return CGPointMake(MIN(MAX(c.x, minX), maxX), MIN(MAX(c.y, minY), maxY));
}

- (void)capsuleDidDrop:(QuickChatButton *)button center:(CGPoint)center {
    (void)button;
    QuickChatItem *item = self.currentItem;
    if (!item) return;
    CGPoint clamped = [self clampCapsuleCenter:center];
    item.x = clamped.x;
    item.y = clamped.y;
    [self persist];
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setDouble:clamped.x forKey:QCEntryXKey];
    [ud setDouble:clamped.y forKey:QCEntryYKey];
}

#pragma mark - 「完成设置」按钮

- (void)showDoneButton {
    if (!self.doneButton) {
        UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
        btn.userInteractionEnabled = YES;
        [btn setTitle:QCDoneButtonTitle forState:UIControlStateNormal];
        btn.titleLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightSemibold];
        [btn setTitleColor:QCButtonTitleColor() forState:UIControlStateNormal];
        btn.backgroundColor = QCButtonBackgroundColor();
        btn.layer.cornerRadius = QCDoneButtonH / 2.0;
        btn.layer.shadowColor = UIColor.blackColor.CGColor;
        btn.layer.shadowRadius = QCShadowRadius;
        btn.layer.shadowOpacity = QCShadowOpacity;
        btn.layer.shadowOffset = QCShadowOffset;
        [btn addTarget:self action:@selector(doneTapped)
          forControlEvents:UIControlEventTouchUpInside];
        self.doneButton = btn;
        [[QuickChatOverlay shared] addSubviewTopmost:btn];
    }
    self.doneButton.hidden = NO;
    [self layoutDoneButton];
}

- (void)hideDoneButton {
    self.doneButton.hidden = YES;
}

- (void)layoutDoneButton {
    UIButton *btn = self.doneButton;
    if (!btn) return;
    UIView *sv = [QuickChatOverlay shared].container;
    if (!sv) return;
    UIEdgeInsets sa = sv.safeAreaInsets;
    btn.bounds = CGRectMake(0, 0, QCDoneButtonWidth, QCDoneButtonH);
    btn.center = CGPointMake(sv.bounds.size.width / 2.0,
                              sa.top + QCDoneButtonTopInset + QCDoneButtonH / 2.0);
}

- (void)doneTapped {
    [CalenorUISfx play:CalenorSfxClick];
    QuickChatButton *b = self.capsule;
    if (b) {
        CGPoint c = [self clampCapsuleCenter:b.center];
        [b exitEditModeToCenter:c];
        [self capsuleDidDrop:b center:c];
    }
    [self hideDoneButton];
}

#pragma mark - 发送

- (void)sendCurrent {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self sendCurrent]; });
        return;
    }
    QuickChatItem *item = self.currentItem;
    if (item == nil || item.text.length == 0) {
        [[QuickChatOverlay shared] showToast:@"先输入一句话"];
        return;
    }
    [CalenorUISfx play:CalenorSfxClick];

    NSString *msg = nil;
    BOOL ok = [self.sender sendText:item.text message:&msg];
    if (!ok) {
        [[QuickChatOverlay shared] showToast:msg ?: @"发送失败"];
    } else {
        [[QuickChatOverlay shared] showToast:@"已发送"];
    }
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

@end
