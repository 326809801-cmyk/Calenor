// ============================================================
// QuickChatManager.mm
// 快捷发言 · 数据层 + 协调器实现
// 流程：面板录入「添加快捷」→ 胶囊进入拖拽编辑态 → 中上方「完成设置」存位；
// 常态胶囊点按一次发一次。持久化：QuickChatItems（数组至多 1 条）+ 胶囊位置键。
// ============================================================
#import "QuickChatManager.h"
#import "QuickChatDefines.h"
#import "QuickChatItem.h"
#import "QuickChatButton.h"
#import "QuickChatOverlay.h"
#import "CalenorUISfx.h"

@interface QuickChatManager ()
@property (nonatomic, strong) NSMutableArray<QuickChatItem *> *itemsM;
@property (nonatomic, strong, nullable) QuickChatButton *capsule;
@property (nonatomic, strong, nullable) UIButton *doneButton;
@property (nonatomic, assign) BOOL installed;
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
        _sender = [QuickChatSender defaultSender];
    }
    return self;
}

- (NSArray<QuickChatItem *> *)items {
    return [self.itemsM copy];
}

- (nullable QuickChatItem *)currentItem {
    return self.itemsM.firstObject;
}

#pragma mark - 安装与恢复

- (void)installIfNeeded {
    if (self.installed) return;
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self installIfNeeded]; });
        return;
    }
    self.installed = YES;

    [QuickChatOverlay shared];
    [[QuickChatOverlay shared] attachToWindow:nil];

    [self loadItemsFromDefaults];
    [self ensureCapsule];
    if (self.capsule) {
        // 恢复进来是常态（非编辑）；位置由持久化恢复。
        [self.capsule exitEditModeToCenter:self.capsule.center];
    }

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(orientationDidChange)
                                                 name:UIDeviceOrientationDidChangeNotification
                                               object:nil];

    NSLog(@"[QuickChat] 已安装，槽位话术 %@", self.currentItem.text ?: @"（空）");
}

- (void)attachOverlayToWindow:(nullable UIWindow *)hostWindow {
    [self installIfNeeded];
    [[QuickChatOverlay shared] attachToWindow:hostWindow];
}

- (void)orientationDidChange {
    if (![NSThread isMainThread]) return;
    if (self.capsule) {
        self.capsule.center = [self clampCapsuleCenter:self.capsule.center];
    }
    [self layoutDoneButton];
}

#pragma mark - 持久化

- (void)loadItemsFromDefaults {
    NSArray *saved = [[NSUserDefaults standardUserDefaults] arrayForKey:QCStorageKey];
    if (saved == nil) return;
    for (NSDictionary *d in saved) {
        QuickChatItem *item = [QuickChatItem itemWithDictionary:d];
        if (item) { [self.itemsM addObject:item]; break; }
    }
}

- (void)persist {
    NSMutableArray *arr = [NSMutableArray arrayWithCapacity:self.itemsM.count];
    for (QuickChatItem *item in self.itemsM) {
        [arr addObject:[item dictionaryValue]];
    }
    [[NSUserDefaults standardUserDefaults] setObject:arr forKey:QCStorageKey];
    [[NSUserDefaults standardUserDefaults] synchronize];
}

- (NSString *)displayNameForItem:(QuickChatItem *)item {
    // R46：悬浮按钮固定显示“快捷发言”，不把具体话术暴露在屏幕上；点一下直接发送当前话术。
    return @"快捷发言";
}

#pragma mark - 录入（单槽替换）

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

    NSString *trimmed = [text stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length == 0) {
        if (hintOut) *hintOut = @"先输入一句话再添加";
        return NO;
    }

    [self.itemsM removeAllObjects];

    UIView *container = [QuickChatOverlay shared].container;
    UIEdgeInsets sa = container.safeAreaInsets;
    CGFloat h = QCButtonH;
    CGFloat w = [QuickChatButton sizeForDisplayText:trimmed].width;
    CGFloat bx = container.bounds.size.width - sa.right - QCScreenMargin - w / 2.0;
    CGFloat by = sa.top + QCScreenMargin + h / 2.0 + 64.0;

    QuickChatItem *item = [QuickChatItem itemWithText:trimmed];
    item.x = bx;
    item.y = by;
    [self.itemsM addObject:item];
    [self persist];

    [self ensureCapsule];
    [self refreshCapsuleDisplay];
    [self.capsule enterEditMode];
    [self showDoneButton];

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

    self.capsule = b;
    [[QuickChatOverlay shared] addSubviewTopmost:b];
    b.center = [self clampCapsuleCenter:b.center];
}

- (void)refreshCapsuleDisplay {
    QuickChatButton *b = self.capsule;
    if (!b) return;
    QuickChatItem *item = self.currentItem;
    [b applyDisplayText:[self displayNameForItem:item]];
    b.center = [self clampCapsuleCenter:b.center];
}

- (CGPoint)clampCapsuleCenter:(CGPoint)c {
    UIView *sv = [QuickChatOverlay shared].container;
    if (!sv) return c;
    UIEdgeInsets sa = sv.safeAreaInsets;
    CGRect b = sv.bounds;
    CGFloat hw = self.capsule.bounds.size.width / 2.0;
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
    QuickChatItem *item = self.currentItem;
    if (!item) return;
    item.x = center.x;
    item.y = center.y;
    [self persist];
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setDouble:center.x forKey:QCEntryXKey];
    [ud setDouble:center.y forKey:QCEntryYKey];
}

#pragma mark - 「完成设置」按钮

- (void)showDoneButton {
    if (!self.doneButton) {
        UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
        btn.userInteractionEnabled = YES;
        [btn setTitle:QCDoneButtonTitle forState:UIControlStateNormal];
        btn.titleLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightSemibold];
        [btn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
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
    if (item.text.length == 0) {
        [[QuickChatOverlay shared] showToast:@"先输入一句话"];
        return;
    }
    [CalenorUISfx play:CalenorSfxClick];

    NSString *msg = nil;
    BOOL ok = [self.sender sendText:item.text message:&msg];
    if (!ok) {
        [[QuickChatOverlay shared] showToast:msg ?: @"发送失败"];
    }
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

@end
