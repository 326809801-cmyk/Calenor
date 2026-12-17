// ============================================================
// QuickChatPanel.mm
// 快捷发言 · 面板区块实现
// 输入框（设置区块同款玻璃白）+「添加发言」按钮 + 已保存话术列表。
// 列表每行：点文案选中为当前发送话术；点右侧「×」删除该条。
// 悬浮按钮固定显示「快捷发言」，点一下直接把当前话术发到游戏聊天栏。
// ============================================================
#import "QuickChatPanel.h"
#import "QuickChatDefines.h"
#import "QuickChatItem.h"
#import "QuickChatManager.h"
#import "CalenorTheme.h"
#import "CalenorUISfx.h"

static const CGFloat QCPanelRowHeight = 38.0;
static const CGFloat QCPanelRowGap    = 6.0;
static const CGFloat QCPanelInputH    = 38.0;
static const NSInteger QCPanelSelectTagBase = 1000;
static const NSInteger QCPanelDeleteTagBase = 2000;
static const NSInteger QCPanelRowTagBase    = 50000;

@interface QuickChatPanel () <UITextFieldDelegate>
@property (nonatomic, strong) UILabel       *titleLabel;
@property (nonatomic, strong) UITextField   *inputField;
@property (nonatomic, strong) UIButton      *addButton;
@property (nonatomic, strong) UILabel       *hintLabel;
@property (nonatomic, strong) UIScrollView  *listScrollView;
@property (nonatomic, strong) UILabel       *emptyLabel;
@property (nonatomic, copy)   NSArray<QuickChatItem *> *items;
@property (nonatomic, strong) NSMutableArray<UIView *> *rowViews;
@property (nonatomic, copy)   NSString      *defaultHint;
@property (nonatomic, assign) NSUInteger     hintGeneration;
@end

@implementation QuickChatPanel

+ (instancetype)sectionView {
    QuickChatPanel *p = [[self alloc] initWithFrame:CGRectMake(0, 0, 300, 266)];
    return p;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.backgroundColor = UIColor.clearColor;
    _items = @[];
    _rowViews = [NSMutableArray array];
    _defaultHint = @"选列表话术，点悬浮按钮直接发送";
    [self buildViews];
    [self setupConstraints];

    [[NSNotificationCenter defaultCenter] addObserver:self
        selector:@selector(itemsDidChange)
        name:QuickChatItemsDidChangeNotification object:nil];
    [self reloadRow];
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

#pragma mark - 构建

- (void)buildViews {
    _titleLabel = [[UILabel alloc] init];
    _titleLabel.text = @"快捷发言";
    _titleLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold];
    _titleLabel.textColor = CalenorTheme.labelColor;
    _titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:_titleLabel];

    // 输入框：设置区块同款玻璃白（白色半透明），文字走主题主文字色。
    _inputField = [[UITextField alloc] init];
    _inputField.placeholder = @"输入要说的话…";
    _inputField.font = [UIFont systemFontOfSize:14.0];
    _inputField.textColor = CalenorTheme.labelColor;
    _inputField.attributedPlaceholder =
        [[NSAttributedString alloc] initWithString:_inputField.placeholder
        attributes:@{NSForegroundColorAttributeName: CalenorTheme.tertiaryLabelColor}];
    _inputField.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.25];
    _inputField.layer.cornerRadius = 10.0;
    _inputField.returnKeyType = UIReturnKeyDone;
    _inputField.clearButtonMode = UITextFieldViewModeWhileEditing;
    _inputField.delegate = self;
    UIView *pad = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 10, 1)];
    pad.backgroundColor = UIColor.clearColor;
    _inputField.leftView = pad;
    _inputField.leftViewMode = UITextFieldViewModeAlways;
    _inputField.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:_inputField];

    // 明确的“添加发言”按钮（用户要求）
    _addButton = [UIButton buttonWithType:UIButtonTypeCustom];
    _addButton.userInteractionEnabled = YES;
    [_addButton setTitle:@"添加发言" forState:UIControlStateNormal];
    _addButton.titleLabel.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightMedium];
    [_addButton setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    _addButton.backgroundColor = [[CalenorTheme shared] accentColor];
    _addButton.layer.cornerRadius = 10.0;
    [_addButton addTarget:self action:@selector(addTapped)
         forControlEvents:UIControlEventTouchUpInside];
    _addButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:_addButton];

    _hintLabel = [[UILabel alloc] init];
    _hintLabel.text = _defaultHint;
    _hintLabel.font = [UIFont systemFontOfSize:11.5];
    _hintLabel.textColor = CalenorTheme.tertiaryLabelColor;
    _hintLabel.textAlignment = NSTextAlignmentLeft;
    _hintLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    _hintLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:_hintLabel];

    _listScrollView = [[UIScrollView alloc] init];
    _listScrollView.backgroundColor = UIColor.clearColor;
    _listScrollView.showsVerticalScrollIndicator = YES;
    _listScrollView.showsHorizontalScrollIndicator = NO;
    _listScrollView.alwaysBounceVertical = YES;
    _listScrollView.clipsToBounds = YES;
    _listScrollView.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:_listScrollView];

    _emptyLabel = [[UILabel alloc] init];
    _emptyLabel.text = @"还没有保存的话术\n输入后点「添加发言」";
    _emptyLabel.numberOfLines = 2;
    _emptyLabel.textAlignment = NSTextAlignmentCenter;
    _emptyLabel.font = [UIFont systemFontOfSize:12.0];
    _emptyLabel.textColor = CalenorTheme.tertiaryLabelColor;
    _emptyLabel.userInteractionEnabled = NO;
    [_listScrollView addSubview:_emptyLabel];
}

- (void)setupConstraints {
    [NSLayoutConstraint activateConstraints:@[
        [_titleLabel.topAnchor constraintEqualToAnchor:self.topAnchor constant:0],
        [_titleLabel.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:2],
        [_titleLabel.heightAnchor constraintEqualToConstant:16],

        [_inputField.topAnchor constraintEqualToAnchor:_titleLabel.bottomAnchor constant:6],
        [_inputField.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [_inputField.heightAnchor constraintEqualToConstant:QCPanelInputH],

        [_addButton.leadingAnchor constraintEqualToAnchor:_inputField.trailingAnchor constant:8],
        [_addButton.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [_addButton.widthAnchor constraintEqualToConstant:88],
        [_addButton.centerYAnchor constraintEqualToAnchor:_inputField.centerYAnchor],
        [_addButton.heightAnchor constraintEqualToConstant:QCPanelInputH],

        [_hintLabel.topAnchor constraintEqualToAnchor:_inputField.bottomAnchor constant:4],
        [_hintLabel.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:2],
        [_hintLabel.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-2],
        [_hintLabel.heightAnchor constraintEqualToConstant:14],

        [_listScrollView.topAnchor constraintEqualToAnchor:_hintLabel.bottomAnchor constant:3],
        [_listScrollView.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [_listScrollView.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [_listScrollView.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
    ]];
}

- (CGFloat)preferredHeight {
    return 266.0;
}

- (CGSize)intrinsicContentSize {
    return CGSizeMake(UIViewNoIntrinsicMetric, [self preferredHeight]);
}

- (void)layoutSubviews {
    [super layoutSubviews];
    [self layoutList];
}

#pragma mark - 列表布局

- (void)layoutList {
    CGFloat w = self.listScrollView.bounds.size.width;
    if (w <= 0.0) w = self.bounds.size.width;
    if (w <= 0.0) w = 300.0;
    CGFloat h = self.listScrollView.bounds.size.height;

    CGFloat y = 0.0;
    for (UIView *row in self.rowViews) {
        row.frame = CGRectMake(0.0, y, w, QCPanelRowHeight);
        NSInteger idx = row.tag - QCPanelRowTagBase;
        UIView *select = [row viewWithTag:(QCPanelSelectTagBase + idx)];
        UIView *del = [row viewWithTag:(QCPanelDeleteTagBase + idx)];
        CGFloat delW = 36.0;
        select.frame = CGRectMake(0.0, 0.0, MAX(0.0, w - delW - 6.0), QCPanelRowHeight);
        del.frame = CGRectMake(w - delW, 0.0, delW, QCPanelRowHeight);
        y += QCPanelRowHeight + QCPanelRowGap;
    }
    CGFloat contentH = self.rowViews.count > 0 ? (y - QCPanelRowGap) : 0.0;
    self.listScrollView.contentSize = CGSizeMake(w, MAX(contentH, h));
    self.emptyLabel.frame = CGRectMake(0.0, 0.0, w, MAX(h, 56.0));
}

#pragma mark - 列表刷新

- (void)itemsDidChange {
    dispatch_async(dispatch_get_main_queue(), ^{ [self reloadRow]; });
}

- (void)reloadRow {
    QuickChatManager *mgr = [QuickChatManager shared];
    NSArray<QuickChatItem *> *items = [mgr items] ?: @[];
    self.items = items;
    NSInteger currentIndex = mgr.currentIndex;

    for (UIView *v in self.rowViews) {
        [v removeFromSuperview];
    }
    [self.rowViews removeAllObjects];

    self.emptyLabel.hidden = (items.count > 0);

    UIColor *accent = [[CalenorTheme shared] accentColor];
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
        [select setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        select.titleLabel.font = [UIFont systemFontOfSize:13.5 weight:(isCurrent ? UIFontWeightSemibold : UIFontWeightRegular)];
        select.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        select.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
        select.contentEdgeInsets = UIEdgeInsetsMake(0, 12, 0, 8);
        select.backgroundColor = [UIColor colorWithWhite:1.0 alpha:(isCurrent ? 0.30 : 0.13)];
        select.layer.cornerRadius = 10.0;
        select.layer.masksToBounds = YES;
        select.layer.borderWidth = isCurrent ? 1.5 : 0.0;
        select.layer.borderColor = isCurrent ? accent.CGColor : UIColor.clearColor.CGColor;
        select.accessibilityLabel = item.text;
        select.accessibilityValue = isCurrent ? @"当前发送话术" : @"点击选为当前话术";
        [select addTarget:self action:@selector(rowSelectTapped:)
         forControlEvents:UIControlEventTouchUpInside];
        [row addSubview:select];

        UIButton *del = [UIButton buttonWithType:UIButtonTypeCustom];
        del.tag = QCPanelDeleteTagBase + (NSInteger)i;
        del.userInteractionEnabled = YES;
        [del setTitle:@"×" forState:UIControlStateNormal];
        [del setTitleColor:[UIColor colorWithRed:1.0 green:0.46 blue:0.44 alpha:1.0]
                  forState:UIControlStateNormal];
        del.titleLabel.font = [UIFont systemFontOfSize:18.0 weight:UIFontWeightSemibold];
        del.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.10];
        del.layer.cornerRadius = 10.0;
        del.accessibilityLabel = @"删除该话术";
        [del addTarget:self action:@selector(rowDeleteTapped:)
      forControlEvents:UIControlEventTouchUpInside];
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
    NSString *hint = nil;
    BOOL ok = [[QuickChatManager shared]
        addItemWithText:_inputField.text ?: @"" hint:&hint];
    if (!ok) {
        [self showHint:hint ?: @"添加失败"];
        return;
    }
    [CalenorUISfx play:CalenorSfxClick];
    _inputField.text = nil;
    [_inputField resignFirstResponder];
    [self reloadRow];
    [self showDefaultHint];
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
    }
}

- (void)rowDeleteTapped:(UIButton *)sender {
    NSInteger idx = sender.tag - QCPanelDeleteTagBase;
    if ([[QuickChatManager shared] deleteItemAtIndex:idx]) {
        [CalenorUISfx play:CalenorSfxClick];
        [self reloadRow];
    }
}

#pragma mark - 提示行

- (void)showDefaultHint {
    self.hintGeneration += 1;
    _hintLabel.text = _defaultHint;
    _hintLabel.textColor = CalenorTheme.tertiaryLabelColor;
    _hintLabel.alpha = 1.0;
}

- (void)showHint:(NSString *)text {
    self.hintGeneration += 1;
    NSUInteger gen = self.hintGeneration;
    _hintLabel.text = text;
    _hintLabel.textColor = [UIColor colorWithRed:1.0 green:0.64 blue:0.24 alpha:1.0];
    _hintLabel.alpha = 1.0;
    __weak typeof(self) ws = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.2 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (!ws || ws.hintGeneration != gen) return;
        [ws showDefaultHint];
    });
}

@end
