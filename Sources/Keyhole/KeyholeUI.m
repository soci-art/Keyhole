
#import "KeyholeUI.h"
#import "Keyhole.h"

#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import <math.h>

static NSString * const KHPillXDefaultsKey = @"com.sociart.keyhole.pill.x";
static NSString * const KHPillYDefaultsKey = @"com.sociart.keyhole.pill.y";

static UIColor *KHAccentGreen(void) { return [UIColor colorWithRed:0.19 green:0.80 blue:0.47 alpha:1.0]; }
static UIColor *KHAccentRed(void) { return [UIColor colorWithRed:1.00 green:0.34 blue:0.34 alpha:1.0]; }
static UIColor *KHAccentOrange(void) { return [UIColor colorWithRed:1.00 green:0.67 blue:0.20 alpha:1.0]; }
static UIColor *KHTextDim(void) { return [UIColor colorWithWhite:1.0 alpha:0.62]; }

#pragma mark - Pass-through views

@interface KHOverlayRootView : UIView
@end

@implementation KHOverlayRootView
/// The overlay window must never swallow touches meant for the host app.
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    return hit == self ? nil : hit;
}
@end

@interface KHOverlayWindow : UIWindow
@end

@implementation KHOverlayWindow
/// Never become key: the host app keeps its keyboard, status bar and focus.
- (BOOL)canBecomeKeyWindow {
    return NO;
}
@end

#pragma mark - Status row

@interface KHStatusRow : UIView
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *valueLabel;
- (instancetype)initWithTitle:(NSString *)title;
- (void)setValue:(NSString *)value color:(UIColor *)color;
@end

@implementation KHStatusRow

- (instancetype)initWithTitle:(NSString *)title {
    self = [super initWithFrame:CGRectZero];
    if (self) {
        self.translatesAutoresizingMaskIntoConstraints = NO;

        _titleLabel = [[UILabel alloc] init];
        _titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
        _titleLabel.text = title;
        _titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
        _titleLabel.textColor = KHTextDim();
        [_titleLabel setContentHuggingPriority:UILayoutPriorityDefaultHigh
                                      forAxis:UILayoutConstraintAxisHorizontal];
        [_titleLabel setContentCompressionResistancePriority:UILayoutPriorityDefaultHigh
                                                     forAxis:UILayoutConstraintAxisHorizontal];

        _valueLabel = [[UILabel alloc] init];
        _valueLabel.translatesAutoresizingMaskIntoConstraints = NO;
        _valueLabel.text = @"â";
        _valueLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
        _valueLabel.textColor = UIColor.whiteColor;
        _valueLabel.textAlignment = NSTextAlignmentRight;
        _valueLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        _valueLabel.numberOfLines = 1;
        [_valueLabel setContentCompressionResistancePriority:UILayoutPriorityDefaultLow
                                                    forAxis:UILayoutConstraintAxisHorizontal];

        UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[_titleLabel, _valueLabel]];
        stack.translatesAutoresizingMaskIntoConstraints = NO;
        stack.axis = UILayoutConstraintAxisHorizontal;
        stack.alignment = UIStackViewAlignmentCenter;
        stack.spacing = 10;
        [self addSubview:stack];

        [NSLayoutConstraint activateConstraints:@[
            [stack.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
            [stack.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
            [stack.topAnchor constraintEqualToAnchor:self.topAnchor],
            [stack.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
            [self.heightAnchor constraintGreaterThanOrEqualToConstant:20],
        ]];
    }
    return self;
}

- (void)setValue:(NSString *)value color:(UIColor *)color {
    self.valueLabel.text = value ?: @"â";
    self.valueLabel.textColor = color ?: UIColor.whiteColor;
}

@end

#pragma mark - Floating pill

@interface KHPillView : UIControl
@property (nonatomic, strong) UIVisualEffectView *blurView;
@property (nonatomic, strong) UIView *dotView;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *subtitleLabel;
- (void)setSubtitle:(NSString *)subtitle color:(UIColor *)color;
@end

@implementation KHPillView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.translatesAutoresizingMaskIntoConstraints = YES;

        _blurView = [[UIVisualEffectView alloc]
            initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemThickMaterialDark]];
        _blurView.translatesAutoresizingMaskIntoConstraints = NO;
        _blurView.userInteractionEnabled = NO;
        _blurView.layer.cornerCurve = kCACornerCurveContinuous;
        _blurView.clipsToBounds = YES;
        [self addSubview:_blurView];

        _dotView = [[UIView alloc] init];
        _dotView.translatesAutoresizingMaskIntoConstraints = NO;
        _dotView.backgroundColor = [UIColor colorWithWhite:0.7 alpha:1.0];
        _dotView.layer.cornerRadius = 4.5;
        _dotView.layer.cornerCurve = kCACornerCurveContinuous;

        _titleLabel = [[UILabel alloc] init];
        _titleLabel.text = @"Keyhole";
        _titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
        _titleLabel.textColor = UIColor.whiteColor;
        _titleLabel.lineBreakMode = NSLineBreakByClipping;
        _titleLabel.numberOfLines = 1;

        _subtitleLabel = [[UILabel alloc] init];
        _subtitleLabel.text = @"åå¤ä¸­â¦";
        _subtitleLabel.font = [UIFont systemFontOfSize:11 weight:UIFontWeightMedium];
        _subtitleLabel.textColor = KHTextDim();
        _subtitleLabel.numberOfLines = 1;

        UIStackView *labels = [[UIStackView alloc] initWithArrangedSubviews:@[_titleLabel, _subtitleLabel]];
        labels.axis = UILayoutConstraintAxisVertical;
        labels.alignment = UIStackViewAlignmentLeading;
        labels.spacing = 0;
        labels.translatesAutoresizingMaskIntoConstraints = NO;

        UIStackView *content = [[UIStackView alloc] initWithArrangedSubviews:@[_dotView, labels]];
        content.axis = UILayoutConstraintAxisHorizontal;
        content.alignment = UIStackViewAlignmentCenter;
        content.spacing = 8;
        content.translatesAutoresizingMaskIntoConstraints = NO;
        [_blurView.contentView addSubview:content];

        [NSLayoutConstraint activateConstraints:@[
            [_blurView.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
            [_blurView.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
            [_blurView.topAnchor constraintEqualToAnchor:self.topAnchor],
            [_blurView.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],

            [_dotView.widthAnchor constraintEqualToConstant:9],
            [_dotView.heightAnchor constraintEqualToConstant:9],

            [content.leadingAnchor constraintEqualToAnchor:_blurView.contentView.leadingAnchor constant:13],
            [content.trailingAnchor constraintEqualToAnchor:_blurView.contentView.trailingAnchor constant:-13],
            [content.topAnchor constraintEqualToAnchor:_blurView.contentView.topAnchor constant:8],
            [content.bottomAnchor constraintEqualToAnchor:_blurView.contentView.bottomAnchor constant:-8],
        ]];

        self.isAccessibilityElement = YES;
        self.accessibilityTraits = UIAccessibilityTraitButton;
        self.accessibilityLabel = @"Keyhole æ¢æµç¶æ";
        self.accessibilityValue = @"åå¤ä¸­";
        self.accessibilityHint = @"æå¼ Keyhole æ¢æµé¢æ¿";
    }
    return self;
}

- (void)setSubtitle:(NSString *)subtitle color:(UIColor *)color {
    self.subtitleLabel.text = subtitle;
    self.dotView.backgroundColor = color;
    self.accessibilityValue = subtitle;
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    self.alpha = highlighted ? 0.78 : 1.0;
}

- (BOOL)accessibilityActivate {
    [self sendActionsForControlEvents:UIControlEventTouchUpInside];
    return YES;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat radius = CGRectGetHeight(self.bounds) / 2.0;
    self.layer.cornerRadius = radius;
    self.blurView.layer.cornerRadius = radius;
    self.layer.shadowColor = UIColor.blackColor.CGColor;
    self.layer.shadowOpacity = 0.28;
    self.layer.shadowRadius = 10.0;
    self.layer.shadowOffset = CGSizeMake(0, 4);
    self.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:self.bounds
                                                      cornerRadius:radius].CGPath;
}

@end

#pragma mark - Overlay view controller

@interface KeyholeOverlayViewController : UIViewController
@property (nonatomic, copy) void (^onPanelVisibilityChanged)(BOOL visible);
@property (nonatomic, assign, readonly) BOOL panelVisible;
- (void)setPanelVisible:(BOOL)visible;
@end

@interface KeyholeOverlayViewController ()
@property (nonatomic, strong) KHPillView *pill;
@property (nonatomic, strong) UIView *panel;
@property (nonatomic, strong) UIImageView *statusIcon;
@property (nonatomic, strong) UILabel *statusTitleLabel;
@property (nonatomic, strong) UILabel *statusDetailLabel;
@property (nonatomic, strong) KHStatusRow *rowDirect;
@property (nonatomic, strong) KHStatusRow *rowWiFi;
@property (nonatomic, strong) KHStatusRow *rowHotspot;
@property (nonatomic, strong) KHStatusRow *rowHook;
@property (nonatomic, strong) KHStatusRow *rowInterfaces;
@property (nonatomic, strong) UIButton *rerunButton;
@property (nonatomic, strong) UIButton *copyButton;
@property (nonatomic, strong) UIButton *detailsButton;
@property (nonatomic, strong) UITextView *logView;
@property (nonatomic, strong) UIStackView *contentStack;
@property (nonatomic, strong) NSLayoutConstraint *logHeightConstraint;
@property (nonatomic, assign, readwrite) BOOL panelVisible;
@property (nonatomic, assign) BOOL detailsExpanded;
@property (nonatomic, assign) BOOL draggingPill;
@property (nonatomic, assign) CGPoint dragStartCenter;
@property (nonatomic, assign) BOOL hasCustomPillPosition;
@property (nonatomic, assign) CGPoint normalizedPillCenter;
@property (nonatomic, assign) BOOL registered;
@end

@implementation KeyholeOverlayViewController

@synthesize panelVisible = _panelVisible;

- (instancetype)init {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        _panelVisible = NO;
        _detailsExpanded = NO;
        _draggingPill = NO;
        _hasCustomPillPosition = NO;
        _normalizedPillCenter = CGPointMake(1.0, 0.0);
    }
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)loadView {
    KHOverlayRootView *root = [[KHOverlayRootView alloc] initWithFrame:CGRectZero];
    root.backgroundColor = UIColor.clearColor;
    root.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.view = root;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    [self loadPillPosition];
    [self buildPanel];
    [self buildPill];
    [self registerNotifications];
    self.panel.hidden = !self.panelVisible;
    [self refreshFromManager];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self refreshFromManager];
    KeyholeProbeSnapshot *snapshot = [Keyhole shared].snapshot;
    if (snapshot == nil && ![Keyhole shared].probing) {
        [[Keyhole shared] runProbeWithCompletion:nil];
    }
}

#pragma mark Building

- (void)registerNotifications {
    if (self.registered) {
        return;
    }
    self.registered = YES;
    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    [center addObserver:self
               selector:@selector(handleProbeDidStart:)
                   name:KeyholeProbeDidStartNotification
                 object:nil];
    [center addObserver:self
               selector:@selector(handleProbeDidFinish:)
                   name:KeyholeProbeDidFinishNotification
                 object:nil];
}

- (UIButton *)chromeButtonWithTitle:(NSString *)title color:(UIColor *)color {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.translatesAutoresizingMaskIntoConstraints = NO;
    button.backgroundColor = color;
    [button setTitle:title forState:UIControlStateNormal];
    [button setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    button.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    button.layer.cornerRadius = 12;
    button.layer.cornerCurve = kCACornerCurveContinuous;
    [button.heightAnchor constraintEqualToConstant:40].active = YES;
    return button;
}

- (void)buildPanel {
    self.panel = [[UIView alloc] initWithFrame:CGRectZero];
    self.panel.backgroundColor = UIColor.clearColor;
    self.panel.layer.cornerRadius = 24;
    self.panel.layer.cornerCurve = kCACornerCurveContinuous;
    self.panel.layer.borderWidth = 1;
    self.panel.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.14].CGColor;
    self.panel.clipsToBounds = YES;
    self.panel.hidden = YES;
    [self.view addSubview:self.panel];

    UIVisualEffectView *blur = [[UIVisualEffectView alloc]
        initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterialDark]];
    blur.translatesAutoresizingMaskIntoConstraints = NO;
    [self.panel addSubview:blur];
    [NSLayoutConstraint activateConstraints:@[
        [blur.leadingAnchor constraintEqualToAnchor:self.panel.leadingAnchor],
        [blur.trailingAnchor constraintEqualToAnchor:self.panel.trailingAnchor],
        [blur.topAnchor constraintEqualToAnchor:self.panel.topAnchor],
        [blur.bottomAnchor constraintEqualToAnchor:self.panel.bottomAnchor],
    ]];

    UIScrollView *scrollView = [[UIScrollView alloc] initWithFrame:CGRectZero];
    scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    scrollView.backgroundColor = UIColor.clearColor;
    scrollView.showsVerticalScrollIndicator = YES;
    scrollView.alwaysBounceVertical = NO;
    scrollView.delaysContentTouches = NO;
    scrollView.directionalLockEnabled = YES;
    [blur.contentView addSubview:scrollView];
    [NSLayoutConstraint activateConstraints:@[
        [scrollView.leadingAnchor constraintEqualToAnchor:blur.contentView.leadingAnchor],
        [scrollView.trailingAnchor constraintEqualToAnchor:blur.contentView.trailingAnchor],
        [scrollView.topAnchor constraintEqualToAnchor:blur.contentView.topAnchor],
        [scrollView.bottomAnchor constraintEqualToAnchor:blur.contentView.bottomAnchor],
    ]];

    UIStackView *stack = [[UIStackView alloc] init];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.alignment = UIStackViewAlignmentFill;
    stack.spacing = 10;
    self.contentStack = stack;
    [scrollView addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:scrollView.contentLayoutGuide.leadingAnchor constant:18],
        [stack.trailingAnchor constraintEqualToAnchor:scrollView.contentLayoutGuide.trailingAnchor constant:-18],
        [stack.topAnchor constraintEqualToAnchor:scrollView.contentLayoutGuide.topAnchor constant:16],
        [stack.bottomAnchor constraintEqualToAnchor:scrollView.contentLayoutGuide.bottomAnchor constant:-16],
        [stack.widthAnchor constraintEqualToAnchor:scrollView.frameLayoutGuide.widthAnchor constant:-36],
    ]];

    // Header
    UILabel *title = [[UILabel alloc] init];
    title.text = @"Keyhole";
    title.font = [UIFont systemFontOfSize:18 weight:UIFontWeightBold];
    title.textColor = UIColor.whiteColor;

    UILabel *version = [[UILabel alloc] init];
    version.text = [@"v" stringByAppendingString:KeyholeVersionString];
    version.font = [UIFont systemFontOfSize:11 weight:UIFontWeightMedium];
    version.textColor = [UIColor colorWithWhite:1.0 alpha:0.46];

    UIView *spacer = [[UIView alloc] init];
    [spacer setContentHuggingPriority:UILayoutPriorityDefaultLow
                              forAxis:UILayoutConstraintAxisHorizontal];

    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    close.translatesAutoresizingMaskIntoConstraints = NO;
    [close setImage:[UIImage systemImageNamed:@"xmark"] forState:UIControlStateNormal];
    close.tintColor = [UIColor colorWithWhite:1.0 alpha:0.70];
    close.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.09];
    close.layer.cornerRadius = 22;
    close.layer.cornerCurve = kCACornerCurveContinuous;
    [close addTarget:self action:@selector(handleClose) forControlEvents:UIControlEventTouchUpInside];
    [NSLayoutConstraint activateConstraints:@[
        [close.widthAnchor constraintEqualToConstant:44],
        [close.heightAnchor constraintEqualToConstant:44],
    ]];
    close.accessibilityLabel = @"å³é­ Keyhole é¢æ¿";

    UIStackView *header = [[UIStackView alloc] initWithArrangedSubviews:@[title, version, spacer, close]];
    header.axis = UILayoutConstraintAxisHorizontal;
    header.alignment = UIStackViewAlignmentCenter;
    header.spacing = 8;
    [stack addArrangedSubview:header];

    // Headline status
    self.statusIcon = [[UIImageView alloc] init];
    self.statusIcon.translatesAutoresizingMaskIntoConstraints = NO;
    self.statusIcon.contentMode = UIViewContentModeScaleAspectFit;
    self.statusIcon.tintColor = KHAccentOrange();
    self.statusIcon.image = [UIImage systemImageNamed:@"ellipsis.circle.fill"];
    [NSLayoutConstraint activateConstraints:@[
        [self.statusIcon.widthAnchor constraintEqualToConstant:38],
        [self.statusIcon.heightAnchor constraintEqualToConstant:38],
    ]];

    self.statusTitleLabel = [[UILabel alloc] init];
    self.statusTitleLabel.text = @"åå¤ä¸­â¦";
    self.statusTitleLabel.font = [UIFont systemFontOfSize:23 weight:UIFontWeightBold];
    self.statusTitleLabel.textColor = UIColor.whiteColor;
    self.statusTitleLabel.numberOfLines = 1;
    self.statusTitleLabel.adjustsFontSizeToFitWidth = YES;
    self.statusTitleLabel.minimumScaleFactor = 0.78;

    self.statusDetailLabel = [[UILabel alloc] init];
    self.statusDetailLabel.text = @"Keyhole æ­£å¨æ£æ¥ç½ç»ä¸ 62078 ééã";
    self.statusDetailLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightRegular];
    self.statusDetailLabel.textColor = KHTextDim();
    self.statusDetailLabel.numberOfLines = 2;

    UIStackView *statusText = [[UIStackView alloc] initWithArrangedSubviews:@[
        self.statusTitleLabel, self.statusDetailLabel
    ]];
    statusText.axis = UILayoutConstraintAxisVertical;
    statusText.alignment = UIStackViewAlignmentLeading;
    statusText.spacing = 2;

    UIStackView *status = [[UIStackView alloc] initWithArrangedSubviews:@[self.statusIcon, statusText]];
    status.axis = UILayoutConstraintAxisHorizontal;
    status.alignment = UIStackViewAlignmentCenter;
    status.spacing = 11;
    [stack addArrangedSubview:status];

    UIView *divider = [[UIView alloc] init];
    divider.translatesAutoresizingMaskIntoConstraints = NO;
    divider.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.11];
    [divider.heightAnchor constraintEqualToConstant:1].active = YES;
    [stack addArrangedSubview:divider];

    // Probe fields
    self.rowDirect = [[KHStatusRow alloc] initWithTitle:@"ç´è¿éé"];
    self.rowWiFi = [[KHStatusRow alloc] initWithTitle:@"Wi-Fi (en0)"];
    self.rowHotspot = [[KHStatusRow alloc] initWithTitle:@"ä¸ªäººç­ç¹ (bridge)"];
    self.rowHook = [[KHStatusRow alloc] initWithTitle:@"connect hook"];
    self.rowInterfaces = [[KHStatusRow alloc] initWithTitle:@"åéæ¥å£"];
    [stack addArrangedSubview:self.rowDirect];
    [stack addArrangedSubview:self.rowWiFi];
    [stack addArrangedSubview:self.rowHotspot];
    [stack addArrangedSubview:self.rowHook];
    [stack addArrangedSubview:self.rowInterfaces];

    // Actions
    self.rerunButton = [self chromeButtonWithTitle:@"éæ°æ¢æµ" color:KHAccentGreen()];
    [self.rerunButton addTarget:self action:@selector(handleRerun) forControlEvents:UIControlEventTouchUpInside];
    self.copyButton = [self chromeButtonWithTitle:@"å¤å¶æ¥å¿" color:[UIColor colorWithWhite:1.0 alpha:0.12]];
    [self.copyButton addTarget:self action:@selector(handleCopy) forControlEvents:UIControlEventTouchUpInside];
    self.detailsButton = [self chromeButtonWithTitle:@"æ¥çè¯¦æ" color:[UIColor colorWithWhite:1.0 alpha:0.12]];
    [self.detailsButton addTarget:self action:@selector(handleDetails) forControlEvents:UIControlEventTouchUpInside];

    UIStackView *actions = [[UIStackView alloc] initWithArrangedSubviews:@[
        self.rerunButton, self.copyButton, self.detailsButton
    ]];
    actions.axis = UILayoutConstraintAxisHorizontal;
    actions.alignment = UIStackViewAlignmentFill;
    actions.distribution = UIStackViewDistributionFillEqually;
    actions.spacing = 8;
    [stack addArrangedSubview:actions];

    // Log
    self.logView = [[UITextView alloc] initWithFrame:CGRectZero];
    self.logView.translatesAutoresizingMaskIntoConstraints = NO;
    self.logView.editable = NO;
    self.logView.selectable = YES;
    self.logView.scrollEnabled = YES;
    self.logView.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.26];
    self.logView.textColor = [UIColor colorWithWhite:1.0 alpha:0.74];
    self.logView.font = [UIFont monospacedSystemFontOfSize:10 weight:UIFontWeightRegular];
    self.logView.textContainerInset = UIEdgeInsetsMake(8, 8, 8, 8);
    self.logView.layer.cornerRadius = 10;
    self.logView.layer.cornerCurve = kCACornerCurveContinuous;
    self.logView.hidden = YES;
    self.logView.text = @"";
    self.logHeightConstraint = [self.logView.heightAnchor constraintEqualToConstant:0];
    self.logHeightConstraint.active = YES;
    [stack addArrangedSubview:self.logView];
}

- (void)buildPill {
    self.pill = [[KHPillView alloc] initWithFrame:CGRectMake(0, 0, 168, 50)];
    [self.view addSubview:self.pill];

    [self.pill addTarget:self
                  action:@selector(handlePillTap)
        forControlEvents:UIControlEventTouchUpInside];

    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self
                                                                          action:@selector(handlePillPan:)];
    pan.maximumNumberOfTouches = 1;
    [self.pill addGestureRecognizer:pan];
}

- (void)loadPillPosition {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if ([defaults objectForKey:KHPillXDefaultsKey] != nil) {
        self.hasCustomPillPosition = YES;
        self.normalizedPillCenter = CGPointMake([defaults doubleForKey:KHPillXDefaultsKey],
                                                [defaults doubleForKey:KHPillYDefaultsKey]);
        self.normalizedPillCenter.x = MAX(0.0, MIN(1.0, self.normalizedPillCenter.x));
        self.normalizedPillCenter.y = MAX(0.0, MIN(1.0, self.normalizedPillCenter.y));
    }
}

- (void)savePillPosition {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setDouble:self.normalizedPillCenter.x forKey:KHPillXDefaultsKey];
    [defaults setDouble:self.normalizedPillCenter.y forKey:KHPillYDefaultsKey];
}

#pragma mark Layout

- (UIEdgeInsets)safeInsets {
    UIEdgeInsets insets = self.view.safeAreaInsets;
    if (insets.top <= 0.0 && insets.bottom <= 0.0 && self.view.window != nil) {
        insets = self.view.window.safeAreaInsets;
    }
    return insets;
}

- (CGRect)safeRect {
    UIEdgeInsets insets = [self safeInsets];
    CGRect bounds = self.view.bounds;
    return CGRectMake(insets.left,
                      insets.top,
                      MAX(1.0, bounds.size.width - insets.left - insets.right),
                      MAX(1.0, bounds.size.height - insets.top - insets.bottom));
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self layoutPanelIfNeeded];
    if (!self.draggingPill) {
        [self layoutPill];
    }
}

- (void)layoutPanelIfNeeded {
    if (self.panel.hidden) {
        return;
    }
    CGRect bounds = self.view.bounds;
    UIEdgeInsets insets = [self safeInsets];
    CGFloat maxWidth = MIN(360.0, bounds.size.width - 24.0);
    CGFloat maxHeight = bounds.size.height - insets.top - insets.bottom - 24.0;
    if (maxWidth <= 0.0 || maxHeight <= 0.0) {
        return;
    }

    // Force a real width first so the scroll view's content guide resolves the
    // stack width; then read the stack's laid-out height. UIScrollView itself
    // has no intrinsic height, so fitting the panel directly would yield 0.
    self.panel.frame = CGRectMake(0, 0, maxWidth, 100.0);
    [self.panel layoutIfNeeded];
    [self.contentStack layoutIfNeeded];
    CGFloat stackHeight = CGRectGetHeight(self.contentStack.frame);
    if (stackHeight <= 1.0) {
        CGSize fitting = [self.contentStack
            systemLayoutSizeFittingSize:CGSizeMake(MAX(1.0, maxWidth - 36.0), UILayoutFittingCompressedSize.height)
            withHorizontalFittingPriority:UILayoutPriorityRequired
            verticalFittingPriority:UILayoutPriorityFittingSizeLevel];
        stackHeight = fitting.height;
    }
    CGFloat contentHeight = stackHeight + 32.0;
    CGFloat height = MAX(140.0, MIN(ceil(contentHeight), maxHeight));
    CGFloat x = round((bounds.size.width - maxWidth) / 2.0);
    CGFloat availableHeight = bounds.size.height - insets.top - insets.bottom;
    CGFloat y = round(insets.top + (availableHeight - height) / 2.0);
    self.panel.frame = CGRectMake(x, y, maxWidth, height);
}

- (void)layoutPill {
    CGSize fit = [self.pill systemLayoutSizeFittingSize:UILayoutFittingCompressedSize];
    CGFloat width = MAX(154.0, ceil(fit.width));
    CGFloat height = MAX(48.0, ceil(fit.height));
    CGRect safe = [self safeRect];

    CGPoint center;
    if (self.hasCustomPillPosition) {
        center.x = CGRectGetMinX(safe) + self.normalizedPillCenter.x * MAX(0.0, CGRectGetWidth(safe) - width) + width / 2.0;
        center.y = CGRectGetMinY(safe) + self.normalizedPillCenter.y * MAX(0.0, CGRectGetHeight(safe) - height) + height / 2.0;
    } else {
        center.x = CGRectGetMaxX(safe) - 12.0 - width / 2.0;
        center.y = CGRectGetMinY(safe) + 10.0 + height / 2.0;
    }
    center = [self clampedPillCenter:center size:CGSizeMake(width, height)];
    self.pill.bounds = CGRectMake(0, 0, width, height);
    self.pill.center = center;
    [self.pill setNeedsLayout];
}

- (CGPoint)clampedPillCenter:(CGPoint)center size:(CGSize)size {
    CGRect safe = [self safeRect];
    CGFloat halfW = size.width / 2.0;
    CGFloat halfH = size.height / 2.0;
    center.x = MAX(CGRectGetMinX(safe) + halfW, MIN(CGRectGetMaxX(safe) - halfW, center.x));
    center.y = MAX(CGRectGetMinY(safe) + halfH, MIN(CGRectGetMaxY(safe) - halfH, center.y));
    return center;
}

#pragma mark Panel visibility

- (void)setPanelVisible:(BOOL)visible {
    (void)self.view;
    if (self.panelVisible == visible) {
        return;
    }
    _panelVisible = visible;
    self.panel.hidden = !visible;
    if (visible) {
        [self refreshFromManager];
        KeyholeProbeSnapshot *snapshot = [Keyhole shared].snapshot;
        NSTimeInterval age = snapshot == nil
            ? INFINITY
            : [NSDate date].timeIntervalSince1970 - snapshot.timestamp;
        if (age > 10.0) {
            [[Keyhole shared] runProbeWithCompletion:nil];
        }
        [self.view setNeedsLayout];
    }
    if (self.onPanelVisibilityChanged) {
        self.onPanelVisibilityChanged(visible);
    }
}

#pragma mark State updates

- (void)refreshFromManager {
    Keyhole *keyhole = [Keyhole shared];
    KeyholeProbeSnapshot *snapshot = keyhole.snapshot;
    if (keyhole.probing) {
        [self applyProbeStart];
        return;
    }
    if (snapshot.valid) {
        [self applySnapshot:snapshot];
    } else {
        [self applyInvalid];
    }
}

- (void)applyInvalid {
    self.statusIcon.image = [UIImage systemImageNamed:@"questionmark.circle.fill"];
    self.statusIcon.tintColor = [UIColor colorWithWhite:0.72 alpha:1.0];
    self.statusTitleLabel.text = @"å°æªæ¢æµ";
    self.statusDetailLabel.text = @"ç¹å»âéæ°æ¢æµâæ£æ¥å½åç½ç»è½å¦ç´è¿ lockdownd 62078ã";
    [self.pill setSubtitle:@"ç¹å»æå¼" color:[UIColor colorWithWhite:0.72 alpha:1.0]];
    [self.rowDirect setValue:@"â" color:KHTextDim()];
    [self.rowWiFi setValue:@"â" color:KHTextDim()];
    [self.rowHotspot setValue:@"â" color:KHTextDim()];
    [self.rowInterfaces setValue:@"â" color:KHTextDim()];
    [self updateHookRow];
    self.rerunButton.enabled = YES;
    self.rerunButton.alpha = 1.0;
    self.logView.text = @"";
    [self.view setNeedsLayout];
}

- (void)applyProbeStart {
    self.statusIcon.image = [UIImage systemImageNamed:@"ellipsis.circle.fill"];
    self.statusIcon.tintColor = KHAccentOrange();
    self.statusTitleLabel.text = @"æ­£å¨æ¢æµâ¦";
    self.statusDetailLabel.text = @"æµè¯ mapped-IPv6 + lo0 æºå°åè·¯å¾ï¼éå¸¸ 1â3 ç§ã";
    [self.pill setSubtitle:@"æ¢æµä¸­â¦" color:KHAccentOrange()];
    [self.rowDirect setValue:@"æ£æµä¸­â¦" color:KHAccentOrange()];
    [self.rowWiFi setValue:@"â¦" color:KHTextDim()];
    [self.rowHotspot setValue:@"â¦" color:KHTextDim()];
    [self.rowInterfaces setValue:@"â¦" color:KHTextDim()];
    [self updateHookRow];
    self.rerunButton.enabled = NO;
    self.rerunButton.alpha = 0.55;
    [self.view setNeedsLayout];
}

- (void)applySnapshot:(KeyholeProbeSnapshot *)snapshot {
    BOOL passed = snapshot.directReachable;
    UIColor *statusColor = passed ? KHAccentGreen() : KHAccentRed();

    self.statusIcon.image = [UIImage systemImageNamed:passed ? @"checkmark.circle.fill" : @"xmark.circle.fill"];
    self.statusIcon.tintColor = statusColor;
    self.statusTitleLabel.text = snapshot.statusTitle;
    self.statusDetailLabel.text = snapshot.statusDetail;
    [self.pill setSubtitle:passed ? @"æ¢æµéè¿" : @"æ¢æµæªéè¿" color:statusColor];

    [self.rowDirect setValue:passed ? @"éè¿" : @"æªéè¿" color:statusColor];

    BOOL hasWiFi = NO;
    BOOL hasHotspot = NO;
    for (NSString *candidate in snapshot.candidates) {
        if ([candidate hasPrefix:@"en0 "]) hasWiFi = YES;
        if ([candidate hasPrefix:@"bridge"]) hasHotspot = YES;
    }
    if (snapshot.wifiDirect) {
        [self.rowWiFi setValue:@"éè¿" color:KHAccentGreen()];
    } else if (hasWiFi) {
        [self.rowWiFi setValue:@"æªéè¿" color:KHAccentRed()];
    } else {
        [self.rowWiFi setValue:@"ä¸å¯ç¨" color:KHTextDim()];
    }
    if (snapshot.hotspotBridgeDirect) {
        [self.rowHotspot setValue:@"éè¿" color:KHAccentGreen()];
    } else if (hasHotspot) {
        [self.rowHotspot setValue:@"æªéè¿" color:KHAccentRed()];
    } else {
        [self.rowHotspot setValue:@"ä¸å¯ç¨" color:KHTextDim()];
    }

    [self updateHookRow];

    NSString *interfaces = snapshot.candidates.count > 0
        ? [snapshot.candidates componentsJoinedByString:@", "]
        : @"æ åéæ¥å£";
    [self.rowInterfaces setValue:interfaces color:[UIColor colorWithWhite:1.0 alpha:0.88]];

    self.logView.text = snapshot.log;
    self.logView.contentOffset = CGPointZero;
    self.rerunButton.enabled = YES;
    self.rerunButton.alpha = 1.0;
    [self.view setNeedsLayout];
}

- (void)updateHookRow {
    Keyhole *keyhole = [Keyhole shared];
    if (!keyhole.hookInstalled) {
        [self.rowHook setValue:@"æªå¯ç¨" color:KHAccentRed()];
        return;
    }
    NSUInteger attempts = keyhole.rerouteAttemptCount;
    NSString *text = attempts > 0
        ? [NSString stringWithFormat:@"å·²å¯ç¨ Â· æ¥ç®¡ %lu æ¬¡", (unsigned long)attempts]
        : @"å·²å¯ç¨";
    [self.rowHook setValue:text color:KHAccentGreen()];
}

#pragma mark Actions

- (void)handleProbeDidStart:(NSNotification *)notification {
    [self applyProbeStart];
}

- (void)handleProbeDidFinish:(NSNotification *)notification {
    KeyholeProbeSnapshot *snapshot = [notification.object isKindOfClass:KeyholeProbeSnapshot.class]
        ? notification.object : [Keyhole shared].snapshot;
    if (snapshot.valid) {
        [self applySnapshot:snapshot];
    } else {
        [self applyInvalid];
    }
}

- (void)handleRerun {
    [[Keyhole shared] runProbeWithCompletion:nil];
}

- (void)handleCopy {
    KeyholeProbeSnapshot *snapshot = [Keyhole shared].snapshot;
    NSString *text = snapshot.log.length > 0 ? snapshot.log : @"[Keyhole] å°æªçææ¢æµæ¥å¿";
    UIPasteboard.generalPasteboard.string = text;
    [self.copyButton setTitle:@"å·²å¤å¶" forState:UIControlStateNormal];
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [weakSelf.copyButton setTitle:@"å¤å¶æ¥å¿" forState:UIControlStateNormal];
    });
}

- (void)handleDetails {
    self.detailsExpanded = !self.detailsExpanded;
    self.logView.hidden = !self.detailsExpanded;
    self.logHeightConstraint.constant = self.detailsExpanded ? 164.0 : 0.0;
    [self.detailsButton setTitle:self.detailsExpanded ? @"æ¶èµ·è¯¦æ" : @"æ¥çè¯¦æ"
                        forState:UIControlStateNormal];
    if (self.detailsExpanded) {
        self.logView.contentOffset = CGPointZero;
    }
    [self.view setNeedsLayout];
}

- (void)handleClose {
    [self setPanelVisible:NO];
}

- (void)handlePillTap {
    [self setPanelVisible:!self.panelVisible];
}

- (void)handlePillPan:(UIPanGestureRecognizer *)gesture {
    CGPoint translation = [gesture translationInView:self.view];
    if (gesture.state == UIGestureRecognizerStateBegan) {
        self.draggingPill = YES;
        self.dragStartCenter = self.pill.center;
        return;
    }
    if (gesture.state == UIGestureRecognizerStateChanged) {
        CGPoint center = CGPointMake(self.dragStartCenter.x + translation.x,
                                     self.dragStartCenter.y + translation.y);
        center = [self clampedPillCenter:center size:self.pill.bounds.size];
        self.pill.center = center;
        return;
    }

    if (gesture.state == UIGestureRecognizerStateEnded ||
        gesture.state == UIGestureRecognizerStateCancelled) {
        CGRect safe = [self safeRect];
        CGSize size = self.pill.bounds.size;
        CGFloat spanX = MAX(1.0, CGRectGetWidth(safe) - size.width);
        CGFloat spanY = MAX(1.0, CGRectGetHeight(safe) - size.height);
        self.normalizedPillCenter = CGPointMake(
            (self.pill.center.x - size.width / 2.0 - CGRectGetMinX(safe)) / spanX,
            (self.pill.center.y - size.height / 2.0 - CGRectGetMinY(safe)) / spanY);
        self.normalizedPillCenter.x = MAX(0.0, MIN(1.0, self.normalizedPillCenter.x));
        self.normalizedPillCenter.y = MAX(0.0, MIN(1.0, self.normalizedPillCenter.y));
        self.hasCustomPillPosition = YES;
        self.draggingPill = NO;
        [self savePillPosition];
        [self.view setNeedsLayout];
    }
}

@end

#pragma mark - Window ownership

@interface KeyholeUI ()
@property (nonatomic, strong, nullable) KHOverlayWindow *window;
@property (nonatomic, strong, nullable) KeyholeOverlayViewController *overlay;
@property (nonatomic, assign) BOOL installed;
@property (nonatomic, assign) BOOL pendingShowPanel;
@property (nonatomic, assign, readwrite) BOOL panelVisible;
@end

@implementation KeyholeUI

+ (instancetype)shared {
    static KeyholeUI *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[KeyholeUI alloc] init];
    });
    return instance;
}

- (void)install {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self install];
        });
        return;
    }
    if (!self.installed) {
        self.installed = YES;
        NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
        if (@available(iOS 13.0, *)) {
            [center addObserver:self
                       selector:@selector(handleSceneDidActivate:)
                           name:UISceneDidActivateNotification
                         object:nil];
            [center addObserver:self
                       selector:@selector(handleSceneDidDisconnect:)
                           name:UISceneDidDisconnectNotification
                         object:nil];
        }
        [center addObserver:self
                   selector:@selector(handleWindowDidBecomeKey:)
                       name:UIWindowDidBecomeKeyNotification
                     object:nil];
    }
    [self attachIfPossible];
    if (self.window == nil) {
        __weak typeof(self) weakSelf = self;
        for (NSNumber *delay in @[@0.25, @0.8, @1.6]) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [weakSelf attachIfPossible];
            });
        }
    }
}

- (nullable UIWindowScene *)activeWindowScene {
    if (@available(iOS 13.0, *)) {
        UIWindowScene *activeScene = nil;
        UIWindowScene *keyWindowScene = nil;
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class]) {
                continue;
            }
            UIWindowScene *windowScene = (UIWindowScene *)scene;
            if (windowScene.activationState == UISceneActivationStateForegroundActive) {
                activeScene = windowScene;
            }
            for (UIWindow *window in windowScene.windows) {
                if (window != self.window && window.isKeyWindow) {
                    keyWindowScene = windowScene;
                    break;
                }
            }
        }
        return keyWindowScene ?: activeScene;
    }
    return nil;
}

- (void)attachIfPossible {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self attachIfPossible];
        });
        return;
    }
    UIWindowScene *scene = [self activeWindowScene];
    if (self.window != nil) {
        if (scene != nil && self.window.windowScene != scene) {
            self.window.windowScene = scene;
        }
        return;
    }
    if (scene == nil) {
        return;
    }

    KeyholeOverlayViewController *overlay = [[KeyholeOverlayViewController alloc] init];
    KHOverlayWindow *window = [[KHOverlayWindow alloc] initWithWindowScene:scene];
    window.windowLevel = UIWindowLevelAlert + 5.0;
    window.backgroundColor = UIColor.clearColor;
    window.rootViewController = overlay;
    window.hidden = NO;

    __weak typeof(self) weakSelf = self;
    overlay.onPanelVisibilityChanged = ^(BOOL visible) {
        weakSelf.panelVisible = visible;
    };

    self.overlay = overlay;
    self.window = window;
    self.panelVisible = NO;

    if (self.pendingShowPanel) {
        self.pendingShowPanel = NO;
        [overlay setPanelVisible:YES];
    }
}

- (void)handleSceneDidActivate:(NSNotification *)notification {
    [self attachIfPossible];
}

- (void)handleSceneDidDisconnect:(NSNotification *)notification {
    if (self.window == nil || notification.object != self.window.windowScene) {
        return;
    }
    self.overlay.onPanelVisibilityChanged = nil;
    self.window.hidden = YES;
    self.window = nil;
    self.overlay = nil;
    self.panelVisible = NO;
}

- (void)handleWindowDidBecomeKey:(NSNotification *)notification {
    [self attachIfPossible];
}

- (void)showPanel {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self showPanel];
        });
        return;
    }
    if (self.overlay == nil) {
        self.pendingShowPanel = YES;
        [self install];
        return;
    }
    [self.overlay setPanelVisible:YES];
}

- (void)hidePanel {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self hidePanel];
        });
        return;
    }
    self.pendingShowPanel = NO;
    [self.overlay setPanelVisible:NO];
}

- (void)togglePanel {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self togglePanel];
        });
        return;
    }
    if (self.overlay == nil) {
        [self showPanel];
        return;
    }
    [self.overlay setPanelVisible:!self.overlay.panelVisible];
}

@end
