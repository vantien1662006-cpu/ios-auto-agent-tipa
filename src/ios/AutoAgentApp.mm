#import "ios/SpiDynamic.hpp"

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <sys/select.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <unistd.h>

namespace {

constexpr uint16_t kLocalDaemonPort = 18661;

bool IsLocalDaemonReachable() {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return false;

    int flags = fcntl(fd, F_GETFL, 0);
    fcntl(fd, F_SETFL, flags | O_NONBLOCK);

    struct sockaddr_in addr {};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(kLocalDaemonPort);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);

    int rc = connect(fd, reinterpret_cast<struct sockaddr*>(&addr), sizeof(addr));
    bool ok = false;
    if (rc == 0) {
        ok = true;
    } else if (errno == EINPROGRESS) {
        fd_set wfds;
        FD_ZERO(&wfds);
        FD_SET(fd, &wfds);
        struct timeval tv {0, 220000}; // 220 ms timeout
        if (select(fd + 1, nullptr, &wfds, nullptr, &tv) > 0) {
            int soErr = 0;
            socklen_t len = sizeof(soErr);
            if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &len) == 0 && soErr == 0) {
                ok = true;
            }
        }
    }
    close(fd);
    return ok;
}

UIColor* Rgba(CGFloat r, CGFloat g, CGFloat b, CGFloat a = 1.0) {
    return [UIColor colorWithRed:(r / 255.0) green:(g / 255.0) blue:(b / 255.0) alpha:a];
}

} // namespace

@interface AutoAgentViewController : UIViewController <UITextFieldDelegate, UITextViewDelegate>
@property (nonatomic, strong) UIScrollView* scrollView;
@property (nonatomic, strong) UILabel* badgeLabel;
@property (nonatomic, strong) UILabel* telemetryLabel;
@property (nonatomic, strong) UITextView* goalTextView;
@property (nonatomic, strong) UIButton* runButton;
@property (nonatomic, strong) UIButton* stopButton;
@property (nonatomic, strong) UILabel* stepHeaderLabel;
@property (nonatomic, strong) UITextView* logTextView;

@property (nonatomic, strong) UISegmentedControl* providerSegment;
@property (nonatomic, strong) UITextField* apiKeyField;
@property (nonatomic, strong) UITextField* modelField;
@property (nonatomic, strong) UITextField* baseUrlField;
@property (nonatomic, strong) UITextField* maxStepsField;
@property (nonatomic, strong) UITextField* tgTokenField;
@property (nonatomic, strong) UITextField* tgChatIdField;

@property (nonatomic, strong) NSTimer* pollTimer;
@property (nonatomic, copy) NSString* lastRenderedLogDigest;
@property (nonatomic, assign) BOOL configLoadedOnce;
@end

@implementation AutoAgentViewController

- (UIStatusBarStyle)preferredStatusBarStyle {
    return UIStatusBarStyleLightContent;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = Rgba(11, 15, 25);

    UIToolbar* kbToolbar = [[UIToolbar alloc] initWithFrame:CGRectMake(0, 0, 320, 42)];
    kbToolbar.barStyle = UIBarStyleBlack;
    UIBarButtonItem* flex = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace target:nil action:nil];
    UIBarButtonItem* doneBtn = [[UIBarButtonItem alloc] initWithTitle:@"Ẩn bàn phím" style:UIBarButtonItemStyleDone target:self action:@selector(dismissKeyboard)];
    doneBtn.tintColor = Rgba(56, 189, 248);
    kbToolbar.items = @[flex, doneBtn];

    self.scrollView = [[UIScrollView alloc] init];
    self.scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    self.scrollView.keyboardDismissMode = UIScrollViewKeyboardDismissModeInteractive;
    [self.view addSubview:self.scrollView];

    UIStackView* rootStack = [[UIStackView alloc] init];
    rootStack.axis = UILayoutConstraintAxisVertical;
    rootStack.spacing = 14.0;
    rootStack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.scrollView addSubview:rootStack];

    UILayoutGuide* safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [self.scrollView.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [self.scrollView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.scrollView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.scrollView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],

        [rootStack.topAnchor constraintEqualToAnchor:self.scrollView.contentLayoutGuide.topAnchor constant:12.0],
        [rootStack.leadingAnchor constraintEqualToAnchor:self.scrollView.frameLayoutGuide.leadingAnchor constant:16.0],
        [rootStack.trailingAnchor constraintEqualToAnchor:self.scrollView.frameLayoutGuide.trailingAnchor constant:-16.0],
        [rootStack.bottomAnchor constraintEqualToAnchor:self.scrollView.contentLayoutGuide.bottomAnchor constant:-28.0],
    ]];

    // --- 1. Header & Daemon Health Card ---
    UIView* statusCard = [self makeCardView];
    UIStackView* statusStack = [self makeCardStackIn:statusCard];

    UIStackView* titleRow = [[UIStackView alloc] init];
    titleRow.axis = UILayoutConstraintAxisHorizontal;
    titleRow.alignment = UIStackViewAlignmentCenter;
    titleRow.distribution = UIStackViewDistributionEqualSpacing;

    UILabel* titleLbl = [[UILabel alloc] init];
    titleLbl.text = @"AutoAgent • iOS 16";
    titleLbl.textColor = [UIColor whiteColor];
    titleLbl.font = [UIFont systemFontOfSize:20 weight:UIFontWeightBold];

    self.badgeLabel = [[UILabel alloc] init];
    self.badgeLabel.text = @"  ● ĐANG KẾT NỐI  ";
    self.badgeLabel.textColor = Rgba(250, 204, 21);
    self.badgeLabel.backgroundColor = Rgba(250, 204, 21, 0.14);
    self.badgeLabel.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightBold];
    self.badgeLabel.layer.cornerRadius = 8.0;
    self.badgeLabel.layer.masksToBounds = YES;
    [self.badgeLabel.heightAnchor constraintEqualToConstant:24.0].active = YES;

    [titleRow addArrangedSubview:titleLbl];
    [titleRow addArrangedSubview:self.badgeLabel];
    [statusStack addArrangedSubview:titleRow];

    self.telemetryLabel = [[UILabel alloc] init];
    self.telemetryLabel.text = @"Đang kiểm tra tiến trình nền autoagentd...";
    self.telemetryLabel.textColor = Rgba(148, 163, 184);
    self.telemetryLabel.font = [UIFont monospacedSystemFontOfSize:11.5 weight:UIFontWeightRegular];
    self.telemetryLabel.numberOfLines = 0;
    [statusStack addArrangedSubview:self.telemetryLabel];

    UILabel* killSwitchTip = [[UILabel alloc] init];
    killSwitchTip.text = @"🛑 Phím cứng Giảm âm lượng = Dừng khẩn cấp mọi thao tác chạm.";
    killSwitchTip.textColor = Rgba(248, 113, 113);
    killSwitchTip.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    killSwitchTip.numberOfLines = 0;
    [statusStack addArrangedSubview:killSwitchTip];

    UIButton* spawnBtn = [self makeSecondaryButton:@"⚡ Bật / Khởi động lại Daemon nền" action:@selector(onSpawnDaemonTapped)];
    [statusStack addArrangedSubview:spawnBtn];
    [rootStack addArrangedSubview:statusCard];

    // --- 2. Autonomous Task Card ---
    UIView* taskCard = [self makeCardView];
    UIStackView* taskStack = [self makeCardStackIn:taskCard];

    [taskStack addArrangedSubview:[self makeSectionTitle:@"NHIỆM VỤ TỰ HÀNH"]];

    self.goalTextView = [[UITextView alloc] init];
    self.goalTextView.backgroundColor = Rgba(15, 23, 42);
    self.goalTextView.textColor = [UIColor whiteColor];
    self.goalTextView.font = [UIFont systemFontOfSize:15 weight:UIFontWeightRegular];
    self.goalTextView.layer.cornerRadius = 10.0;
    self.goalTextView.layer.borderWidth = 1.0;
    self.goalTextView.layer.borderColor = Rgba(51, 65, 85).CGColor;
    self.goalTextView.textContainerInset = UIEdgeInsetsMake(10, 8, 10, 8);
    self.goalTextView.text = @"Mở Safari vào trang google.com và tìm kiếm thời tiết TP.HCM hôm nay";
    self.goalTextView.inputAccessoryView = kbToolbar;
    [self.goalTextView.heightAnchor constraintEqualToConstant:88.0].active = YES;
    [taskStack addArrangedSubview:self.goalTextView];

    UIStackView* presetRow = [[UIStackView alloc] init];
    presetRow.axis = UILayoutConstraintAxisHorizontal;
    presetRow.spacing = 8.0;
    presetRow.distribution = UIStackViewDistributionFillEqually;
    [presetRow addArrangedSubview:[self makeChipButton:@"Safari tìm kiếm" tag:1]];
    [presetRow addArrangedSubview:[self makeChipButton:@"Tiết kiệm pin" tag:2]];
    [presetRow addArrangedSubview:[self makeChipButton:@"Tạo Ghi chú" tag:3]];
    [taskStack addArrangedSubview:presetRow];

    UIStackView* actionRow = [[UIStackView alloc] init];
    actionRow.axis = UILayoutConstraintAxisHorizontal;
    actionRow.spacing = 10.0;
    actionRow.distribution = UIStackViewDistributionFillEqually;

    self.runButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.runButton setTitle:@"▶ Chạy Agent" forState:UIControlStateNormal];
    [self.runButton setTitleColor:Rgba(6, 20, 14) forState:UIControlStateNormal];
    self.runButton.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightBold];
    self.runButton.backgroundColor = Rgba(16, 185, 129);
    self.runButton.layer.cornerRadius = 10.0;
    [self.runButton.heightAnchor constraintEqualToConstant:46.0].active = YES;
    [self.runButton addTarget:self action:@selector(onRunTapped) forControlEvents:UIControlEventTouchUpInside];

    self.stopButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.stopButton setTitle:@"■ Dừng Ngay" forState:UIControlStateNormal];
    [self.stopButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    self.stopButton.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightBold];
    self.stopButton.backgroundColor = Rgba(220, 38, 38);
    self.stopButton.layer.cornerRadius = 10.0;
    [self.stopButton.heightAnchor constraintEqualToConstant:46.0].active = YES;
    [self.stopButton addTarget:self action:@selector(onStopTapped) forControlEvents:UIControlEventTouchUpInside];

    [actionRow addArrangedSubview:self.runButton];
    [actionRow addArrangedSubview:self.stopButton];
    [taskStack addArrangedSubview:actionRow];
    [rootStack addArrangedSubview:taskCard];

    // --- 3. Live Step Console Card ---
    UIView* logCard = [self makeCardView];
    UIStackView* logStack = [self makeCardStackIn:logCard];

    self.stepHeaderLabel = [self makeSectionTitle:@"NHẬT KÝ THỰC THI (0/25)"];
    [logStack addArrangedSubview:self.stepHeaderLabel];

    self.logTextView = [[UITextView alloc] init];
    self.logTextView.editable = NO;
    self.logTextView.backgroundColor = Rgba(7, 10, 18);
    self.logTextView.textColor = Rgba(167, 243, 208);
    self.logTextView.font = [UIFont monospacedSystemFontOfSize:11.5 weight:UIFontWeightRegular];
    self.logTextView.layer.cornerRadius = 10.0;
    self.logTextView.layer.borderWidth = 1.0;
    self.logTextView.layer.borderColor = Rgba(30, 41, 59).CGColor;
    self.logTextView.textContainerInset = UIEdgeInsetsMake(8, 8, 8, 8);
    self.logTextView.text = @"Chờ kết nối daemon...";
    [self.logTextView.heightAnchor constraintEqualToConstant:175.0].active = YES;
    [logStack addArrangedSubview:self.logTextView];
    [rootStack addArrangedSubview:logCard];

    // --- 4. Brain & Telegram Config Card ---
    UIView* cfgCard = [self makeCardView];
    UIStackView* cfgStack = [self makeCardStackIn:cfgCard];

    [cfgStack addArrangedSubview:[self makeSectionTitle:@"CẤU HÌNH LLM VISION & TELEGRAM"]];

    self.providerSegment = [[UISegmentedControl alloc] initWithItems:@[@"Google Gemini", @"OpenAI / Tương thích"]];
    self.providerSegment.selectedSegmentIndex = 0;
    self.providerSegment.backgroundColor = Rgba(15, 23, 42);
    self.providerSegment.selectedSegmentTintColor = Rgba(56, 189, 248);
    [self.providerSegment setTitleTextAttributes:@{NSForegroundColorAttributeName: Rgba(203, 213, 225)} forState:UIControlStateNormal];
    [self.providerSegment setTitleTextAttributes:@{NSForegroundColorAttributeName: Rgba(11, 15, 25), NSFontAttributeName: [UIFont systemFontOfSize:13 weight:UIFontWeightBold]} forState:UIControlStateSelected];
    [self.providerSegment addTarget:self action:@selector(onProviderChanged) forControlEvents:UIControlEventValueChanged];
    [cfgStack addArrangedSubview:self.providerSegment];

    self.apiKeyField = [self makeTextField:@"API Key (Gemini AI Studio hoặc OpenAI)" secure:YES toolbar:kbToolbar];
    self.modelField = [self makeTextField:@"Model (vd: gemini-2.5-flash hoặc gpt-4.1-mini)" secure:NO toolbar:kbToolbar];
    self.modelField.text = @"gemini-2.5-flash";
    self.baseUrlField = [self makeTextField:@"Base URL" secure:NO toolbar:kbToolbar];
    self.baseUrlField.text = @"https://generativelanguage.googleapis.com";
    self.maxStepsField = [self makeTextField:@"Số bước tối đa mỗi nhiệm vụ (mặc định 25)" secure:NO toolbar:kbToolbar];
    self.maxStepsField.keyboardType = UIKeyboardTypeNumberPad;
    self.maxStepsField.text = @"25";

    self.tgTokenField = [self makeTextField:@"Telegram Bot Token (tùy chọn - ra lệnh từ xa)" secure:YES toolbar:kbToolbar];
    self.tgChatIdField = [self makeTextField:@"Telegram Chat ID của bạn (bắt buộc nếu bật Bot)" secure:NO toolbar:kbToolbar];
    self.tgChatIdField.keyboardType = UIKeyboardTypeNumbersAndPunctuation;

    [cfgStack addArrangedSubview:self.apiKeyField];
    [cfgStack addArrangedSubview:self.modelField];
    [cfgStack addArrangedSubview:self.baseUrlField];
    [cfgStack addArrangedSubview:self.maxStepsField];
    [cfgStack addArrangedSubview:self.tgTokenField];
    [cfgStack addArrangedSubview:self.tgChatIdField];

    UIButton* saveCfgBtn = [self makeSecondaryButton:@"💾 Lưu Cấu Hình Vào Daemon" action:@selector(onSaveConfigTapped)];
    saveCfgBtn.backgroundColor = Rgba(14, 116, 144);
    [saveCfgBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    [cfgStack addArrangedSubview:saveCfgBtn];

    UIButton* copyShortcutBtn = [self makeSecondaryButton:@"📋 Copy URL Dừng Nhanh (gán vào Phím tắt / Gõ mặt lưng)" action:@selector(onCopyStopUrlTapped)];
    [cfgStack addArrangedSubview:copyShortcutBtn];
    [rootStack addArrangedSubview:cfgCard];

    [self ensureDaemonStarted];
    self.pollTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 target:self selector:@selector(pollDaemonStatus) userInfo:nil repeats:YES];
}

#pragma mark - UI Helpers

- (UIView*)makeCardView {
    UIView* card = [[UIView alloc] init];
    card.backgroundColor = Rgba(20, 27, 45);
    card.layer.cornerRadius = 14.0;
    card.layer.borderWidth = 1.0;
    card.layer.borderColor = Rgba(38, 50, 76).CGColor;
    return card;
}

- (UIStackView*)makeCardStackIn:(UIView*)card {
    UIStackView* st = [[UIStackView alloc] init];
    st.axis = UILayoutConstraintAxisVertical;
    st.spacing = 10.0;
    st.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:st];
    [NSLayoutConstraint activateConstraints:@[
        [st.topAnchor constraintEqualToAnchor:card.topAnchor constant:14.0],
        [st.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:14.0],
        [st.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-14.0],
        [st.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-14.0],
    ]];
    return st;
}

- (UILabel*)makeSectionTitle:(NSString*)text {
    UILabel* l = [[UILabel alloc] init];
    l.text = text;
    l.textColor = Rgba(56, 189, 248);
    l.font = [UIFont systemFontOfSize:12 weight:UIFontWeightBold];
    return l;
}

- (UITextField*)makeTextField:(NSString*)placeholder secure:(BOOL)secure toolbar:(UIToolbar*)toolbar {
    UITextField* tf = [[UITextField alloc] init];
    tf.backgroundColor = Rgba(15, 23, 42);
    tf.textColor = [UIColor whiteColor];
    tf.font = [UIFont systemFontOfSize:14 weight:UIFontWeightRegular];
    tf.attributedPlaceholder = [[NSAttributedString alloc] initWithString:placeholder
                                                               attributes:@{NSForegroundColorAttributeName: Rgba(100, 116, 139)}];
    tf.layer.cornerRadius = 9.0;
    tf.layer.borderWidth = 1.0;
    tf.layer.borderColor = Rgba(51, 65, 85).CGColor;
    tf.secureTextEntry = secure;
    tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
    tf.autocorrectionType = UITextAutocorrectionTypeNo;
    tf.clearButtonMode = UITextFieldViewModeWhileEditing;
    tf.leftView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 10, 38)];
    tf.leftViewMode = UITextFieldViewModeAlways;
    tf.inputAccessoryView = toolbar;
    tf.delegate = self;
    [tf.heightAnchor constraintEqualToConstant:40.0].active = YES;
    return tf;
}

- (UIButton*)makeSecondaryButton:(NSString*)title action:(SEL)sel {
    UIButton* b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:Rgba(186, 230, 253) forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    b.titleLabel.numberOfLines = 2;
    b.titleLabel.textAlignment = NSTextAlignmentCenter;
    b.backgroundColor = Rgba(30, 41, 59);
    b.layer.cornerRadius = 9.0;
    [b.heightAnchor constraintGreaterThanOrEqualToConstant:38.0].active = YES;
    [b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (UIButton*)makeChipButton:(NSString*)title tag:(NSInteger)tag {
    UIButton* b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:Rgba(203, 213, 225) forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightMedium];
    b.backgroundColor = Rgba(30, 41, 59);
    b.layer.cornerRadius = 7.0;
    b.tag = tag;
    [b.heightAnchor constraintEqualToConstant:30.0].active = YES;
    [b addTarget:self action:@selector(onPresetTapped:) forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (void)dismissKeyboard {
    [self.view endEditing:YES];
}

- (BOOL)textFieldShouldReturn:(UITextField*)textField {
    [textField resignFirstResponder];
    return YES;
}

#pragma mark - Daemon Lifecycle & RPC

- (void)ensureDaemonStarted {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        if (IsLocalDaemonReachable()) {
            [self fetchSavedConfigFromDaemon];
            return;
        }
        NSString* daemonPath = [[NSBundle mainBundle] pathForResource:@"autoagentd" ofType:nil];
        if (daemonPath == nil) {
            dispatch_async(dispatch_get_main_queue(), ^{
                self.telemetryLabel.text = @"Không tìm thấy binary autoagentd trong gói .tipa";
            });
            return;
        }

        chmod([daemonPath fileSystemRepresentation], 0755);
        pid_t pid = 0;
        int spawnErr = 0;
        bool ok = autoagent::ios::SpawnRootDaemonProcess([daemonPath fileSystemRepresentation], &pid, &spawnErr);
        usleep(350000);
        if (ok) {
            [self fetchSavedConfigFromDaemon];
        } else {
            dispatch_async(dispatch_get_main_queue(), ^{
                self.telemetryLabel.text = [NSString stringWithFormat:@"posix_spawn autoagentd lỗi errno=%d (cần cài qua TrollStore 2 + bật Developer Mode)", spawnErr];
            });
        }
    });
}

- (void)onSpawnDaemonTapped {
    [self sendRpcPath:@"/api/stop" method:@"POST" jsonBody:nil completion:^(__unused NSDictionary* d, __unused NSError* e) {
        [self ensureDaemonStarted];
    }];
}

- (void)sendRpcPath:(NSString*)path
             method:(NSString*)method
           jsonBody:(NSDictionary*)jsonObj
         completion:(void (^)(NSDictionary* resp, NSError* err))completion {
    NSURL* url = [NSURL URLWithString:[NSString stringWithFormat:@"http://127.0.0.1:%d%@", kLocalDaemonPort, path]];
    NSMutableURLRequest* req = [NSMutableURLRequest requestWithURL:url
                                                       cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                   timeoutInterval:3.5];
    req.HTTPMethod = method;
    if (jsonObj != nil) {
        [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        req.HTTPBody = [NSJSONSerialization dataWithJSONObject:jsonObj options:0 error:nil];
    }

    [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData* data, __unused NSURLResponse* response, NSError* error) {
        NSDictionary* parsed = nil;
        if (data != nil && data.length > 0) {
            id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if ([obj isKindOfClass:[NSDictionary class]]) {
                parsed = (NSDictionary*)obj;
            }
        }
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(parsed, error);
            });
        }
    }] resume];
}

- (void)fetchSavedConfigFromDaemon {
    [self sendRpcPath:@"/api/config" method:@"GET" jsonBody:nil completion:^(NSDictionary* cfg, NSError* err) {
        if (err != nil || cfg == nil) return;
        self.configLoadedOnce = YES;

        NSString* prov = cfg[@"provider"];
        self.providerSegment.selectedSegmentIndex = ([prov isEqualToString:@"openai"]) ? 1 : 0;

        if ([cfg[@"model"] isKindOfClass:[NSString class]] && [cfg[@"model"] length] > 0) {
            self.modelField.text = cfg[@"model"];
        }
        if ([cfg[@"base_url"] isKindOfClass:[NSString class]] && [cfg[@"base_url"] length] > 0) {
            self.baseUrlField.text = cfg[@"base_url"];
        }
        if (cfg[@"max_steps"] != nil) {
            self.maxStepsField.text = [NSString stringWithFormat:@"%d", [cfg[@"max_steps"] intValue]];
        }
        if ([cfg[@"has_api_key"] boolValue]) {
            self.apiKeyField.placeholder = @"Đã lưu API Key (để trống nếu giữ nguyên)";
        }
        if ([cfg[@"has_telegram_token"] boolValue]) {
            self.tgTokenField.placeholder = @"Đã lưu Bot Token (để trống nếu giữ nguyên)";
        }
        if ([cfg[@"telegram_chat_id"] isKindOfClass:[NSString class]]) {
            self.tgChatIdField.text = cfg[@"telegram_chat_id"];
        }
    }];
}

- (void)pollDaemonStatus {
    [self sendRpcPath:@"/api/status" method:@"GET" jsonBody:nil completion:^(NSDictionary* st, NSError* err) {
        if (err != nil || st == nil || ![st[@"ok"] boolValue]) {
            self.badgeLabel.text = @"  ● OFFLINE  ";
            self.badgeLabel.textColor = Rgba(248, 113, 113);
            self.badgeLabel.backgroundColor = Rgba(248, 113, 113, 0.15);
            return;
        }

        if (!self.configLoadedOnce) {
            [self fetchSavedConfigFromDaemon];
        }

        BOOL running = [st[@"running"] boolValue];
        NSString* stateStr = st[@"state"] ?: @"idle";
        if (running) {
            self.badgeLabel.text = @"  ● ĐANG CHẠY  ";
            self.badgeLabel.textColor = Rgba(52, 211, 153);
            self.badgeLabel.backgroundColor = Rgba(16, 185, 129, 0.18);
        } else if ([stateStr isEqualToString:@"failed"]) {
            self.badgeLabel.text = @"  ● LỖI / DỪNG  ";
            self.badgeLabel.textColor = Rgba(251, 146, 60);
            self.badgeLabel.backgroundColor = Rgba(251, 146, 60, 0.16);
        } else {
            self.badgeLabel.text = @"  ● SẴN SÀNG  ";
            self.badgeLabel.textColor = Rgba(56, 189, 248);
            self.badgeLabel.backgroundColor = Rgba(56, 189, 248, 0.15);
        }

        int pid = [st[@"pid"] intValue];
        int sw = [st[@"screen_w"] intValue];
        int sh = [st[@"screen_h"] intValue];
        BOOL capOk = [st[@"spi_capture"] boolValue];
        BOOL hidOk = [st[@"spi_hid"] boolValue];
        BOOL jetsam = [st[@"jetsam_immune"] boolValue];
        BOOL tgOn = [st[@"telegram_active"] boolValue];

        self.telemetryLabel.text = [NSString stringWithFormat:@"PID %d • LCD %dx%d • Capture:%@ • HID:%@ • Jetsam:%@ • TG:%@",
                                    pid, sw, sh,
                                    capOk ? @"OK" : @"ERR",
                                    hidOk ? @"OK" : @"ERR",
                                    jetsam ? @"ON" : @"OFF",
                                    tgOn ? @"ON" : @"OFF"];

        int curStep = [st[@"current_step"] intValue];
        int maxSteps = [st[@"max_steps"] intValue];
        NSString* lastRes = st[@"last_result"] ?: @"";
        self.stepHeaderLabel.text = [NSString stringWithFormat:@"NHẬT KÝ THỰC THI (%d/%d) %@",
                                     curStep, maxSteps,
                                     lastRes.length > 0 ? [NSString stringWithFormat:@"• %@", lastRes] : @""];

        NSArray* logs = st[@"logs"];
        if ([logs isKindOfClass:[NSArray class]]) {
            NSString* joined = [logs componentsJoinedByString:@"\n"];
            if (![joined isEqualToString:self.lastRenderedLogDigest]) {
                self.lastRenderedLogDigest = joined;
                self.logTextView.text = joined.length > 0 ? joined : @"Sẵn sàng nhận lệnh.";
                if (self.logTextView.text.length > 2) {
                    NSRange bottom = NSMakeRange(self.logTextView.text.length - 1, 1);
                    [self.logTextView scrollRangeToVisible:bottom];
                }
            }
        }
    }];
}

#pragma mark - User Actions

- (void)onProviderChanged {
    if (self.providerSegment.selectedSegmentIndex == 0) {
        self.baseUrlField.text = @"https://generativelanguage.googleapis.com";
        if ([self.modelField.text hasPrefix:@"gpt"]) {
            self.modelField.text = @"gemini-2.5-flash";
        }
    } else {
        self.baseUrlField.text = @"https://api.openai.com/v1";
        if ([self.modelField.text hasPrefix:@"gemini"]) {
            self.modelField.text = @"gpt-4.1-mini";
        }
    }
}

- (void)onPresetTapped:(UIButton*)sender {
    if (sender.tag == 1) {
        self.goalTextView.text = @"Mở Safari vào google.com tìm kiếm thời tiết TP.HCM hôm nay";
    } else if (sender.tag == 2) {
        self.goalTextView.text = @"Mở ứng dụng Cài đặt, vào mục Pin và bật Chế độ nguồn điện thấp";
    } else if (sender.tag == 3) {
        self.goalTextView.text = @"Mở ứng dụng Ghi chú, tạo một ghi chú mới và gõ nội dung: Danh sách việc cần làm hôm nay";
    }
}

- (NSDictionary*)collectConfigDictionary {
    NSMutableDictionary* d = [NSMutableDictionary dictionary];
    d[@"provider"] = (self.providerSegment.selectedSegmentIndex == 1) ? @"openai" : @"gemini";
    if (self.apiKeyField.text.length > 0) {
        d[@"api_key"] = self.apiKeyField.text;
    }
    if (self.modelField.text.length > 0) {
        d[@"model"] = self.modelField.text;
    }
    if (self.baseUrlField.text.length > 0) {
        d[@"base_url"] = self.baseUrlField.text;
    }
    int maxS = [self.maxStepsField.text intValue];
    if (maxS > 0) {
        d[@"max_steps"] = @(maxS);
    }
    if (self.tgTokenField.text.length > 0) {
        d[@"telegram_bot_token"] = self.tgTokenField.text;
    }
    d[@"telegram_chat_id"] = self.tgChatIdField.text ?: @"";
    return d;
}

- (void)onSaveConfigTapped {
    [self dismissKeyboard];
    NSDictionary* payload = [self collectConfigDictionary];
    [self sendRpcPath:@"/api/config" method:@"POST" jsonBody:payload completion:^(NSDictionary* resp, NSError* err) {
        if (err != nil || ![resp[@"ok"] boolValue]) {
            [self showAlert:@"Lỗi lưu cấu hình" message:err.localizedDescription ?: (resp[@"error"] ?: @"Daemon chưa chạy")];
            return;
        }
        self.apiKeyField.text = @"";
        self.tgTokenField.text = @"";
        [self fetchSavedConfigFromDaemon];
        [self showAlert:@"Đã lưu" message:@"Cấu hình Brain & Telegram đã được cập nhật vào autoagentd."];
    }];
}

- (void)onRunTapped {
    [self dismissKeyboard];
    NSString* goal = [self.goalTextView.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (goal.length == 0) {
        [self showAlert:@"Thiếu nhiệm vụ" message:@"Hãy nhập việc bạn muốn Agent tự làm trên iPhone."];
        return;
    }

    // Auto-sync any typed API key/model edits before launching the run
    NSDictionary* cfgPayload = [self collectConfigDictionary];
    [self sendRpcPath:@"/api/config" method:@"POST" jsonBody:cfgPayload completion:^(__unused NSDictionary* cResp, __unused NSError* cErr) {
        NSDictionary* runPayload = @{
            @"goal": goal,
            @"minimize_first": @YES
        };
        [self sendRpcPath:@"/api/run" method:@"POST" jsonBody:runPayload completion:^(NSDictionary* resp, NSError* err) {
            if (err != nil || ![resp[@"ok"] boolValue]) {
                [self showAlert:@"Không thể chạy Agent" message:resp[@"error"] ?: (err.localizedDescription ?: @"Kiểm tra daemon")];
            }
        }];
    }];
}

- (void)onStopTapped {
    [self sendRpcPath:@"/api/stop" method:@"POST" jsonBody:nil completion:nil];
}

- (void)onCopyStopUrlTapped {
    [UIPasteboard generalPasteboard].string = @"http://127.0.0.1:18661/api/stop";
    [self showAlert:@"Đã copy URL" message:@"Đã chép http://127.0.0.1:18661/api/stop.\nBạn có thể tạo Phím tắt 'Lấy nội dung của URL' rồi gán vào Cài đặt > Trợ năng > Cảm ứng > Chạm vào mặt sau."];
}

- (void)showAlert:(NSString*)title message:(NSString*)msg {
    UIAlertController* ac = [UIAlertController alertControllerWithTitle:title message:msg preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"Đóng" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

@end

@interface AutoAgentAppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow* window;
@end

@implementation AutoAgentAppDelegate
- (BOOL)application:(UIApplication*)application didFinishLaunchingWithOptions:(NSDictionary*)launchOptions {
    (void)application;
    (void)launchOptions;
    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    self.window.rootViewController = [[AutoAgentViewController alloc] init];
    [self.window makeKeyAndVisible];
    return YES;
}
@end

int main(int argc, char* argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([AutoAgentAppDelegate class]));
    }
}
