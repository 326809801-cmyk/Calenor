// ============================================================
// QuickChatPanel.mm
// 快捷发言 · 面板区块实现
// 输入框（设置区块同款玻璃白）+「添加快捷」按钮 + 当前话术提示行。
// 无列表、无编辑 / 删除按钮；录入后由 Manager 拉起悬浮胶囊进入定位编辑态。
// ============================================================
#import "QuickChatPanel.h"
#import "QuickChatDefines.h"
#import "QuickChatItem.h"
#import "QuickChatManager.h"
#import "CalenorTheme.h"
#import "CalenorUISfx.h"

@interface QuickChatPanel () <UITextFieldDelegate>
@property (nonatomic, strong) UILabel       *titleLabel;
@property (nonatomic, strong) UITextField   *inputField;
@property (nonatomic, strong) UIButton      *addButton;
@property (nonatomic, strong) UILabel       *hintLabel;
@property (nonatomic, strong) UILabel       *currentLabel;
@property (nonatomic, strong) UILabel       *guideLabel;
@end

@implementation QuickChatPanel

+ (instancetype)sectionView {
    QuickChatPanel *p = [[self alloc] initWithFrame:CGRectMake(0, 0, 300, 130)];
    return p;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.backgroundColor = UIColor.clearColor;
    [self buildViews];
    [self setupConstraints];

    [[NSNotificationCenter defaultCenter] addObserver:self
        selector:@selector(itemsDidChange)
        name:QuickChatItemsDidChangeNotification object:nil];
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
    _inputField.layer.cornerRadius = 12.0;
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
    _addButton.userInteractionEnabled = YES;
    [_addButton setTitle:@"添加快捷" forState:UIControlStateNormal];
    _addButton.titleLabel.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightMedium];
    [_addButton setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    _addButton.backgroundColor = [[CalenorTheme shared] accentColor];
    _addButton.layer.cornerRadius = 12.0;
    [_addButton addTarget:self action:@selector(addTapped)
         forControlEvents:UIControlEventTouchUpInside];
    _addButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:_addButton];

    _hintLabel = [[UILabel alloc] init];
    _hintLabel.font = [UIFont systemFontOfSize:12.0];
    _hintLabel.textColor = [UIColor colorWithRed:1.0 green:0.64 blue:0.24 alpha:1.0];
    _hintLabel.textAlignment = NSTextAlignmentLeft;
    _hintLabel.alpha = 0.0;
    _hintLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:_hintLabel];

    _currentLabel = [[UILabel alloc] init];
    _currentLabel.font = [UIFont systemFontOfSize:14.0];
    _currentLabel.textColor = CalenorTheme.labelColor;
    _currentLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    _currentLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:_currentLabel];

    _guideLabel = [[UILabel alloc] init];
    _guideLabel.font = [UIFont systemFontOfSize:11.0];
    _guideLabel.textColor = CalenorTheme.tertiaryLabelColor;
    _guideLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:_guideLabel];
}

- (void)setupConstraints {
    [NSLayoutConstraint activateConstraints:@[
        [_titleLabel.topAnchor constraintEqualToAnchor:self.topAnchor constant:4],
        [_titleLabel.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:2],
        [_titleLabel.heightAnchor constraintEqualToConstant:16],

        [_inputField.topAnchor constraintEqualToAnchor:_titleLabel.bottomAnchor constant:8],
        [_inputField.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [_inputField.heightAnchor constraintEqualToConstant:44],

        [_addButton.leadingAnchor constraintEqualToAnchor:_inputField.trailingAnchor constant:8],
        [_addButton.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [_addButton.widthAnchor constraintEqualToConstant:88],
        [_addButton.centerYAnchor constraintEqualToAnchor:_inputField.centerYAnchor],
        [_addButton.heightAnchor constraintEqualToAnchor:_inputField.heightAnchor],

        [_hintLabel.topAnchor constraintEqualToAnchor:_inputField.bottomAnchor constant:4],
        [_hintLabel.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [_hintLabel.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [_hintLabel.heightAnchor constraintEqualToConstant:16],

        [_currentLabel.topAnchor constraintEqualToAnchor:_hintLabel.bottomAnchor constant:2],
        [_currentLabel.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [_currentLabel.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [_currentLabel.heightAnchor constraintEqualToConstant:20],

        [_guideLabel.topAnchor constraintEqualToAnchor:_currentLabel.bottomAnchor constant:2],
        [_guideLabel.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [_guideLabel.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [_guideLabel.bottomAnchor constraintLessThanOrEqualToAnchor:self.bottomAnchor],
    ]];
    [self reloadRow];
}

- (CGFloat)preferredHeight {
    return 4 + 16 + 8 + 44 + 4 + 16 + 2 + 20 + 2 + 16 + 4;
}

- (CGSize)intrinsicContentSize {
    return CGSizeMake(UIViewNoIntrinsicMetric, [self preferredHeight]);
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
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [self addTapped];
    return YES;
}

- (void)showHint:(NSString *)text {
    _hintLabel.text = text;
    _hintLabel.alpha = 1.0;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [UIView animateWithDuration:0.3 animations:^{ self.hintLabel.alpha = 0.0; }];
    });
}

- (void)itemsDidChange {
    dispatch_async(dispatch_get_main_queue(), ^{ [self reloadRow]; });
}

- (void)reloadRow {
    QuickChatItem *item = [QuickChatManager shared].currentItem;
    if (item.text.length > 0) {
        _currentLabel.text = item.text;
        _guideLabel.text = @"拖动悬浮按钮定位，点「完成设置」保存位置";
    } else {
        _currentLabel.text = @"还没有话术";
        _guideLabel.text = @"输入后点「添加快捷」生成悬浮按钮";
    }
    [self invalidateIntrinsicContentSize];
}

@end
