// ============================================================
// QuickChatPanel.mm — R51 重做：输入 + 添加发言 + 已保存话术列表 + 调整悬浮按钮位置
// 设计：控制台已有「快捷发言」分区标题，面板内部不再重复标题；输入行/列表/状态行三段式。
// 行为：添加后立即持久化并保持悬浮按钮为「已放置」态（点一下直接发）；长按按钮或点「调整位置」进入定位。
// ============================================================
#import "QuickChatPanel.h"
#import "QuickChatDefines.h"
#import "QuickChatItem.h"
#import "QuickChatManager.h"
#import "CalenorTheme.h"
#import "CalenorUISfx.h"

static const CGFloat QCPanelRowH   = 40.0;
static const CGFloat QCPanelRowGap = 6.0;
static const CGFloat QCPanelInputH = 40.0;
static const NSInteger QCPanelSelectTagBase = 1000;
static const NSInteger QCPanelDeleteTagBase = 2000;
static const NSInteger QCPanelRowTagBase    = 50000;

@interface QuickChatPanel () <UITextFieldDelegate>
@property (nonatomic, strong) UITextField  *inputField;
@property (nonatomic, strong) UIButton     *addButton;
@property (nonatomic, strong) UILabel      *hintLabel;
@property (nonatomic, strong) UIButton     *adjustButton;
@property (nonatomic, strong) UIScrollView *listScrollView;
@property (nonatomic, strong) UILabel      *emptyLabel;
@property (nonatomic, copy)   NSArray<QuickChatItem *> *items;
@property (nonatomic, strong) NSMutableArray<UIView *> *rowViews;
@property (nonatomic, assign) NSUInteger    hintGeneration;
@end

@implementation QuickChatPanel

+ (instancetype)sectionView {
    return [[self alloc] initWithFrame:CGRectMake(0, 0, 300, 266)];
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.backgroundColor = UIColor.clearColor;
    _items = @[];
    _rowViews = [NSMutableArray array];
    [self buildViews];
    [self setupConstraints];
    [[NSNotificationCenter defaultCenter] addObserver:self
        selector:@selector(itemsDidChange)
        name:QuickChatItemsDidChangeNotification object:nil];
    [self reloadRow];
    return self;
}

- (void)dealloc { [[NSNotificationCenter defaultCenter] removeObserver:self]; }

#pragma mark - 构建

- (void)buildViews {
    _inputField = [[UITextField alloc] init];
    _inputField.placeholder = @"请输入要说的话";
    _inputField.font = [UIFont systemFontOfSize:14.0];
    _inputField.textColor = CalenorTheme.labelColor;
    _inputField.attributedPlaceholder =
        [[NSAttributedString alloc] initWithString:_inputField.placeholder
            attributes:@{NSForegroundColorAttributeName: CalenorTheme.tertiaryLabelColor}];
    // R93：输入框同步液态玻璃材质，替换原来的实心白底。
    _inputField.layer.cornerRadius = 10.0;
    _inputField.clipsToBounds = YES;
    _inputField.borderStyle = UITextBorderStyleNone;
    if ([[CalenorTheme shared] glassEnabled]) {
        _inputField.backgroundColor = UIColor.clearColor;
        [[CalenorTheme shared] applyGlassToPanel:_inputField material:CalenorThemeMaterialSettingsBlock];
    } else {
        _inputField.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.12];
        _inputField.layer.borderWidth = 0.5;
        _inputField.layer.borderColor = CalenorTheme.hairlineColor.CGColor;
    }
    _inputField.returnKeyType = UIReturnKeyDone;
    _inputField.clearButtonMode = UITextFieldViewModeWhileEditing;
    _inputField.delegate = self;
    UIView *pad = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 10, 1)];
    pad.backgroundColor = UIColor.clearColor;
    _inputField.leftView = pad;
    _inputField.leftViewMode = UITextFieldViewModeAlways;
    _inputField.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:_inputField];

    _addButton = [UIButton buttonWithType:UIButtonTypeCustom];
    [_addButton setTitle:@"添加发言" forState:UIControlStateNormal];
    _addButton.titleLabel.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightSemibold];
    BOOL qcGlass = [[CalenorTheme shared] glassEnabled];
    BOOL qcGlassSel = [[CalenorTheme shared] prefersGlassSelectionHighlight];
    [_addButton setTitleColor:(qcGlassSel ? CalenorTheme.labelColor : UIColor.whiteColor) forState:UIControlStateNormal];
    _addButton.layer.cornerRadius = 10.0;
    if (qcGlass) {
        // 与输入框/列表行统一液态玻璃，去掉原来的整块强调色蓝按钮
        _addButton.backgroundColor = UIColor.clearColor;
        [[CalenorTheme shared] applyGlassToPanel:_addButton material:CalenorThemeMaterialSettingsBlock];
    } else {
        _addButton.backgroundColor = [[CalenorTheme shared] accentColor];
    }
    [_addButton addTarget:self action:@selector(addTapped) forControlEvents:UIControlEventTouchUpInside];
    _addButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:_addButton];

    _hintLabel = [[UILabel alloc] init];
    _hintLabel.text = @""; // R93：去掉说明小字
    _hintLabel.hidden = YES;
    _hintLabel.font = [UIFont systemFontOfSize:11.5];
    _hintLabel.textColor = CalenorTheme.secondaryLabelColor;
    _hintLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    _hintLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:_hintLabel];

    _adjustButton = [UIButton buttonWithType:UIButtonTypeCustom];
    [_adjustButton setTitle:@"调整位置" forState:UIControlStateNormal];
    _adjustButton.titleLabel.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightMedium];
    [_adjustButton setTitleColor:([[CalenorTheme shared] prefersGlassSelectionHighlight] ? CalenorTheme.secondaryLabelColor : [[CalenorTheme shared] accentColor]) forState:UIControlStateNormal];
    _adjustButton.contentHorizontalAlignment = UIControlContentHorizontalAlignmentRight;
    [_adjustButton addTarget:self action:@selector(adjustTapped) forControlEvents:UIControlEventTouchUpInside];
    _adjustButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:_adjustButton];

    _listScrollView = [[UIScrollView alloc] init];
    _listScrollView.backgroundColor = UIColor.clearColor;
    _listScrollView.showsVerticalScrollIndicator = YES;
    _listScrollView.showsHorizontalScrollIndicator = NO;
    _listScrollView.alwaysBounceVertical = YES;
    _listScrollView.clipsToBounds = YES;
    _listScrollView.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:_listScrollView];

    _emptyLabel = [[UILabel alloc] init];
    _emptyLabel.text = @"还没有保存的话术"; // R93：去掉说明小字
    _emptyLabel.numberOfLines = 1;
    _emptyLabel.textAlignment = NSTextAlignmentCenter;
    _emptyLabel.font = [UIFont systemFontOfSize:12.0];
    _emptyLabel.textColor = CalenorTheme.tertiaryLabelColor;
    _emptyLabel.userInteractionEnabled = NO;
    [_listScrollView addSubview:_emptyLabel];
}

- (void)setupConstraints {
    [NSLayoutConstraint activateConstraints:@[
        [_inputField.topAnchor constraintEqualToAnchor:self.topAnchor constant:2],
        [_inputField.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [_inputField.heightAnchor constraintEqualToConstant:QCPanelInputH],

        [_addButton.leadingAnchor constraintEqualToAnchor:_inputField.trailingAnchor constant:8],
        [_addButton.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [_addButton.widthAnchor constraintEqualToConstant:88],
        [_addButton.centerYAnchor constraintEqualToAnchor:_inputField.centerYAnchor],
        [_addButton.heightAnchor constraintEqualToConstant:QCPanelInputH],

        [_hintLabel.topAnchor constraintEqualToAnchor:_inputField.bottomAnchor constant:7],
        [_hintLabel.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:2],
        [_hintLabel.heightAnchor constraintEqualToConstant:16],

        [_adjustButton.leadingAnchor constraintEqualToAnchor:_hintLabel.trailingAnchor constant:8],
        [_adjustButton.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-2],
        [_adjustButton.centerYAnchor constraintEqualToAnchor:_hintLabel.centerYAnchor],
        [_adjustButton.widthAnchor constraintEqualToConstant:62],
        [_adjustButton.heightAnchor constraintEqualToConstant:20],

        [_listScrollView.topAnchor constraintEqualToAnchor:_hintLabel.bottomAnchor constant:5],
        [_listScrollView.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [_listScrollView.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [_listScrollView.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
    ]];
}

- (CGFloat)preferredHeight { return 266.0; }
- (CGSize)intrinsicContentSize { return CGSizeMake(UIViewNoIntrinsicMetric, [self preferredHeight]); }

- (void)layoutSubviews {
    [super layoutSubviews];
    [self layoutList];
}

#pragma mark - 列表

- (void)layoutList {
    CGFloat w = self.listScrollView.bounds.size.width;
    if (w <= 0.0) w = self.bounds.size.width;
    if (w <= 0.0) w = 300.0;
    CGFloat h = self.listScrollView.bounds.size.height;
    CGFloat y = 0.0;
    for (UIView *row in self.rowViews) {
        row.frame = CGRectMake(0.0, y, w, QCPanelRowH);
        NSInteger idx = row.tag - QCPanelRowTagBase;
        UIView *select = [row viewWithTag:(QCPanelSelectTagBase + idx)];
        UIView *del = [row viewWithTag:(QCPanelDeleteTagBase + idx)];
        CGFloat delW = 36.0;
        select.frame = CGRectMake(0.0, 0.0, MAX(0.0, w - delW - 6.0), QCPanelRowH);
        del.frame = CGRectMake(w - delW, 0.0, delW, QCPanelRowH);
        y += QCPanelRowH + QCPanelRowGap;
    }
    CGFloat contentH = self.rowViews.count > 0 ? (y - QCPanelRowGap) : 0.0;
    self.listScrollView.contentSize = CGSizeMake(w, MAX(contentH, h));
    self.emptyLabel.frame = CGRectMake(0.0, 6.0, w, MAX(48.0, h - 6.0));
}

- (void)itemsDidChange {
    dispatch_async(dispatch_get_main_queue(), ^{ [self reloadRow]; });
}

- (void)reloadRow {
    QuickChatManager *mgr = [QuickChatManager shared];
    NSArray<QuickChatItem *> *items = [mgr items] ?: @[];
    self.items = items;
    NSInteger currentIndex = mgr.currentIndex;

    for (UIView *v in self.rowViews) [v removeFromSuperview];
    [self.rowViews removeAllObjects];
    self.emptyLabel.hidden = (items.count > 0);
    self.adjustButton.hidden = (items.count == 0);

    UIColor *accent = [[CalenorTheme shared] accentColor];
    BOOL qcGlass = [[CalenorTheme shared] glassEnabled];
    BOOL qcGlassSel = [[CalenorTheme shared] prefersGlassSelectionHighlight];
    for (NSUInteger i = 0; i < items.count; i++) {
        QuickChatItem *item = items[i];
        BOOL isCurrent = ((NSInteger)i == currentIndex);

        UIView *row = [[UIView alloc] initWithFrame:CGRectZero];
        row.tag = QCPanelRowTagBase + (NSInteger)i;
        row.backgroundColor = UIColor.clearColor;

        UIButton *select = [UIButton buttonWithType:UIButtonTypeCustom];
        select.tag = QCPanelSelectTagBase + (NSInteger)i;
        select.userInteractionEnabled = YES;
        [select setTitle:item.text forState:UIControlStateNormal];
        [select setTitleColor:(qcGlassSel ? CalenorTheme.labelColor : (isCurrent ? accent : CalenorTheme.labelColor)) forState:UIControlStateNormal];
        select.titleLabel.font = [UIFont systemFontOfSize:13.5 weight:(isCurrent ? UIFontWeightSemibold : UIFontWeightRegular)];
        select.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        select.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
        select.contentEdgeInsets = UIEdgeInsetsMake(0, 12, 0, 8);
        select.layer.cornerRadius = 10.0;
        select.layer.masksToBounds = YES;
        if (qcGlass) {
            // 所有话术行同一液态玻璃；当前话术用半透明高亮，不再加蓝色描边
            select.backgroundColor = isCurrent ? [UIColor colorWithWhite:1.0 alpha:0.22] : UIColor.clearColor;
            select.layer.borderWidth = 0.0;
            [[CalenorTheme shared] applyGlassToPanel:select material:CalenorThemeMaterialSettingsBlock];
        } else {
            select.backgroundColor = [UIColor colorWithWhite:1.0 alpha:(isCurrent ? 0.42 : 0.18)];
            select.layer.borderWidth = isCurrent ? 1.5 : 0.5;
            select.layer.borderColor = (isCurrent ? accent : [UIColor colorWithWhite:0.0 alpha:0.08]).CGColor;
        }
        select.accessibilityLabel = item.text;
        select.accessibilityValue = isCurrent ? @"当前发送话术" : @"点击选为当前话术";
        [select addTarget:self action:@selector(rowSelectTapped:) forControlEvents:UIControlEventTouchUpInside];
        [row addSubview:select];

        UIButton *del = [UIButton buttonWithType:UIButtonTypeCustom];
        del.tag = QCPanelDeleteTagBase + (NSInteger)i;
        del.userInteractionEnabled = YES;
        [del setTitle:@"×" forState:UIControlStateNormal];
        [del setTitleColor:(qcGlassSel ? CalenorTheme.labelColor : [UIColor colorWithRed:1.0 green:0.35 blue:0.33 alpha:1.0]) forState:UIControlStateNormal];
        del.titleLabel.font = [UIFont systemFontOfSize:19.0 weight:UIFontWeightMedium];
        del.layer.cornerRadius = 10.0;
        if (qcGlass) {
            del.backgroundColor = UIColor.clearColor;
            [[CalenorTheme shared] applyGlassToPanel:del material:CalenorThemeMaterialSettingsBlock];
        } else {
            del.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.16];
        }
        del.accessibilityLabel = @"删除该话术";
        [del addTarget:self action:@selector(rowDeleteTapped:) forControlEvents:UIControlEventTouchUpInside];
        [row addSubview:del];

        [self.rowViews addObject:row];
        [self.listScrollView addSubview:row];
    }
    [self setNeedsLayout];
    [self layoutIfNeeded];
    [self layoutList];
}

#pragma mark - 事件

- (void)addTapped {
    // R93：不再提示“先输入一句话/已保存…”等小字；空输入直接忽略，有字就存进下面列表。
    NSString *raw = _inputField.text ?: @"";
    NSString *trimmed = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length == 0) return;
    NSString *hint = nil;
    BOOL ok = [[QuickChatManager shared] addItemWithText:trimmed hint:&hint];
    if (!ok) return;
    [CalenorUISfx play:CalenorSfxClick];
    _inputField.text = @"";
    [_inputField resignFirstResponder];
    [self reloadRow];
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [self addTapped];
    return YES;
}

- (void)rowSelectTapped:(UIButton *)sender {
    NSInteger idx = sender.tag - QCPanelSelectTagBase;
    if ([[QuickChatManager shared] selectItemAtIndex:idx]) {
        [CalenorUISfx play:CalenorSfxClick];
        [self reloadRow];
        [self showHint:@"已切换当前话术，点悬浮按钮发送" isError:NO];
    }
}

- (void)rowDeleteTapped:(UIButton *)sender {
    NSInteger idx = sender.tag - QCPanelDeleteTagBase;
    if ([[QuickChatManager shared] deleteItemAtIndex:idx]) {
        [CalenorUISfx play:CalenorSfxClick];
        [self reloadRow];
        [self showHint:@"已删除该话术" isError:NO];
    }
}

- (void)adjustTapped {
    if ([[QuickChatManager shared] items].count == 0) return;
    [CalenorUISfx play:CalenorSfxClick];
    [[QuickChatManager shared] beginEditingCapsule];
    [self showHint:@"拖动悬浮按钮到合适位置，点上方「完成设置」保存" isError:NO];
}

#pragma mark - 提示行

- (void)showHint:(NSString *)text isError:(BOOL)isError {
    (void)text; (void)isError;
    _hintLabel.hidden = YES; // R93：快捷发言区不再显示任何提示小字
}

@end
