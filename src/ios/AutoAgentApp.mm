#import "core/AgentProtocol.hpp"
#import "ios/HidInjector.hpp"
#import "ios/MdConfigWorkspace.hpp"
#import "ios/ScreenCapture.hpp"
#import "ios/SpiDynamic.hpp"
#import "ios/SystemTools.hpp"
#import "ios/VoiceAndAudioEngine.hpp"

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

#include <atomic>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

namespace {

using namespace autoagent::core;
using namespace autoagent::ios;

UIColor* AgyColor(CGFloat r, CGFloat g, CGFloat b, CGFloat a = 1.0) {
    return [UIColor colorWithRed:(r / 255.0) green:(g / 255.0) blue:(b / 255.0) alpha:a];
}

NSString* ToNs(const std::string& s) {
    return [NSString stringWithUTF8String:s.c_str()] ?: @"";
}

std::string ToStd(NSString* s) {
    if (s == nil) return "";
    const char* u = [s UTF8String];
    return u ? std::string(u) : "";
}

struct HttpResult {
    int statusCode = 0;
    std::string body;
    std::string error;
};

HttpResult CallLlmHttpOnce(
    const std::string& urlStr,
    const std::string& bearerToken,
    const std::string& jsonBody,
    const std::atomic<bool>& cancelFlag) {
    HttpResult res;
    @autoreleasepool {
        NSURL* url = [NSURL URLWithString:ToNs(urlStr)];
        if (url == nil) {
            res.error = "URL API không hợp lệ";
            return res;
        }

        NSMutableURLRequest* req = [NSMutableURLRequest requestWithURL:url
                                                           cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                       timeoutInterval:120.0];
        req.HTTPMethod = @"POST";
        [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        if (!bearerToken.empty()) {
            [req setValue:[NSString stringWithFormat:@"Bearer %s", bearerToken.c_str()]
       forHTTPHeaderField:@"Authorization"];
        }
        req.HTTPBody = [NSData dataWithBytes:jsonBody.data() length:jsonBody.size()];

        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        __block NSData* respData = nil;
        __block NSHTTPURLResponse* httpResp = nil;
        __block NSError* respErr = nil;

        NSURLSessionDataTask* task = [[NSURLSession sharedSession]
            dataTaskWithRequest:req
              completionHandler:^(NSData* d, NSURLResponse* r, NSError* e) {
                  respData = d;
                  if ([r isKindOfClass:[NSHTTPURLResponse class]]) {
                      httpResp = (NSHTTPURLResponse*)r;
                  }
                  respErr = e;
                  dispatch_semaphore_signal(sem);
              }];
        [task resume];

        while (true) {
            dispatch_time_t slice = dispatch_time(DISPATCH_TIME_NOW, 120 * NSEC_PER_MSEC);
            if (dispatch_semaphore_wait(sem, slice) == 0) break;
            if (cancelFlag.load(std::memory_order_acquire)) {
                [task cancel];
                dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 1 * NSEC_PER_SEC));
                res.error = "Đã dừng theo yêu cầu";
                return res;
            }
        }

        if (httpResp != nil) res.statusCode = static_cast<int>(httpResp.statusCode);
        if (respData != nil && respData.length > 0) {
            res.body.assign(static_cast<const char*>(respData.bytes), respData.length);
        }
        if (respErr != nil && res.body.empty()) {
            res.error = ToStd([respErr localizedDescription]);
        }
    }
    return res;
}

std::vector<std::string> SplitApiKeys(const std::string& rawKeys) {
    std::vector<std::string> keys;
    std::string cur;
    for (char c : rawKeys) {
        if (c == ',' || c == ';' || c == '\n' || c == '\r' || c == ' ') {
            if (!cur.empty()) {
                keys.push_back(cur);
                cur.clear();
            }
        } else {
            cur.push_back(c);
        }
    }
    if (!cur.empty()) keys.push_back(cur);
    if (keys.empty() && !rawKeys.empty()) keys.push_back(rawKeys);
    return keys;
}

bool IsQuotaOrRateLimitFailure(int httpStatus, const std::string& errOrBody) {
    if (httpStatus == 429) return true;
    return errOrBody.find("Quota exceeded") != std::string::npos ||
           errOrBody.find("exceeded your current quota") != std::string::npos ||
           errOrBody.find("RESOURCE_EXHAUSTED") != std::string::npos;
}

std::vector<std::string> BuildModelFallbackChain(const AgentConfig& cfg) {
    std::vector<std::string> chain;
    if (!cfg.model.empty()) chain.push_back(cfg.model);
    if (cfg.provider == ProviderKind::Gemini && cfg.apiKey.rfind("AQ.", 0) != 0) {
        const char* kFreeHighQuota[] = {"gemini-3.1-flash-lite", "gemini-3.5-flash-lite"};
        for (const char* m : kFreeHighQuota) {
            bool exists = false;
            for (const auto& existing : chain) {
                if (existing == m) {
                    exists = true;
                    break;
                }
            }
            if (!exists) chain.push_back(m);
        }
    }
    return chain;
}

HttpResult CallLlmHttp(
    const std::string& urlStr,
    const std::string& bearerToken,
    const std::string& jsonBody,
    const std::atomic<bool>& cancelFlag) {
    HttpResult res;
    for (int attempt = 0; attempt < 3; ++attempt) {
        res = CallLlmHttpOnce(urlStr, bearerToken, jsonBody, cancelFlag);
        if (cancelFlag.load(std::memory_order_acquire)) return res;
        const bool transientStatus = (res.statusCode == 502 || res.statusCode == 503 || res.statusCode == 504);
        if (!transientStatus) return res;
        for (int w = 0; w < 10 * (attempt + 1); ++w) {
            if (cancelFlag.load(std::memory_order_acquire)) return res;
            [NSThread sleepForTimeInterval:0.12];
        }
    }
    return res;
}

} // namespace

// ============================================================================
// 1. Full-Screen Markdown Editor (.md file editor for GEMINI.md / rules / skills)
// ============================================================================
@interface AgyMdEditorViewController : UIViewController
@property (nonatomic, copy) NSString* folderKey;
@property (nonatomic, copy) NSString* fileName;
@property (nonatomic, copy) void (^onSavedBlock)(void);
@property (nonatomic, strong) UITextView* editorView;
@property (nonatomic, strong) UILabel* infoLabel;
@end

@implementation AgyMdEditorViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = AgyColor(9, 11, 16);
    self.title = self.fileName;

    UIBarButtonItem* saveItem = [[UIBarButtonItem alloc] initWithTitle:@"Lưu"
                                                                 style:UIBarButtonItemStyleDone
                                                                target:self
                                                                action:@selector(onSaveTapped)];
    saveItem.tintColor = AgyColor(52, 211, 153);
    UIBarButtonItem* pasteItem = [[UIBarButtonItem alloc] initWithTitle:@"Dán"
                                                                  style:UIBarButtonItemStylePlain
                                                                 target:self
                                                                 action:@selector(onPasteTapped)];
    pasteItem.tintColor = AgyColor(56, 189, 248);
    self.navigationItem.rightBarButtonItems = @[saveItem, pasteItem];

    self.infoLabel = [[UILabel alloc] init];
    self.infoLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.infoLabel.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
    self.infoLabel.textColor = AgyColor(148, 163, 184);
    self.infoLabel.text = [NSString stringWithFormat:@"  config/%@/%@",
                           [self.folderKey isEqualToString:@"root"] ? @"" : self.folderKey,
                           self.fileName];
    [self.view addSubview:self.infoLabel];

    self.editorView = [[UITextView alloc] init];
    self.editorView.translatesAutoresizingMaskIntoConstraints = NO;
    self.editorView.backgroundColor = AgyColor(13, 17, 26);
    self.editorView.textColor = AgyColor(226, 232, 240);
    self.editorView.font = [UIFont monospacedSystemFontOfSize:13.5 weight:UIFontWeightRegular];
    self.editorView.autocorrectionType = UITextAutocorrectionTypeNo;
    self.editorView.autocapitalizationType = UITextAutocapitalizationTypeNone;
    self.editorView.smartQuotesType = UITextSmartQuotesTypeNo;
    self.editorView.smartDashesType = UITextSmartDashesTypeNo;
    self.editorView.keyboardDismissMode = UIScrollViewKeyboardDismissModeInteractive;
    self.editorView.textContainerInset = UIEdgeInsetsMake(12, 10, 24, 10);
    [self.view addSubview:self.editorView];

    UILayoutGuide* safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [self.infoLabel.topAnchor constraintEqualToAnchor:safe.topAnchor constant:4],
        [self.infoLabel.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:8],
        [self.infoLabel.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-8],
        [self.infoLabel.heightAnchor constraintEqualToConstant:22],

        [self.editorView.topAnchor constraintEqualToAnchor:self.infoLabel.bottomAnchor constant:4],
        [self.editorView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.editorView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.editorView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    ]];

    std::string body;
    if ([self.folderKey isEqualToString:@"root"]) {
        body = MdConfigWorkspace::Instance().ReadGeminiMd();
    } else {
        MdConfigWorkspace::Instance().ReadMdFile(ToStd(self.folderKey), ToStd(self.fileName), body);
    }
    self.editorView.text = ToNs(body);
}

- (void)onPasteTapped {
    NSString* clip = [UIPasteboard generalPasteboard].string;
    if (clip.length > 0) {
        [self.editorView replaceRange:self.editorView.selectedTextRange withText:clip];
    }
}

- (void)onSaveTapped {
    [self.view endEditing:YES];
    std::string err;
    bool ok = MdConfigWorkspace::Instance().WriteMdFile(
        ToStd(self.folderKey),
        ToStd(self.fileName),
        ToStd(self.editorView.text),
        err);
    if (!ok) {
        UIAlertController* ac = [UIAlertController alertControllerWithTitle:@"Lỗi lưu file"
                                                                    message:ToNs(err)
                                                             preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:@"Đóng" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:ac animated:YES completion:nil];
        return;
    }
    if (self.onSavedBlock) self.onSavedBlock();
    [self.navigationController popViewControllerAnimated:YES];
}

@end

// ============================================================================
// 2. .md Config Studio (Mirrors PC ~/.gemini/config: GEMINI.md | rules | skills)
// ============================================================================
@interface AgyMdStudioViewController : UIViewController <UITableViewDataSource, UITableViewDelegate, UIDocumentPickerDelegate>
@property (nonatomic, strong) UISegmentedControl* tabSegment;
@property (nonatomic, strong) UILabel* pathBannerLabel;
@property (nonatomic, strong) UIView* geminiContainer;
@property (nonatomic, strong) UITextView* geminiEditor;
@property (nonatomic, strong) UIView* listContainer;
@property (nonatomic, strong) UITableView* tableView;
@end

@implementation AgyMdStudioViewController {
    std::vector<MdFileEntry> _entries;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = AgyColor(9, 11, 16);
    self.title = @"Cấu hình .md (Giống PC)";

    UIBarButtonItem* closeBtn = [[UIBarButtonItem alloc] initWithTitle:@"Đóng"
                                                                 style:UIBarButtonItemStylePlain
                                                                target:self
                                                                action:@selector(onCloseTapped)];
    closeBtn.tintColor = AgyColor(148, 163, 184);
    self.navigationItem.leftBarButtonItem = closeBtn;

    self.tabSegment = [[UISegmentedControl alloc] initWithItems:@[@"GEMINI.md", @"rules/*.md", @"skills/*.md"]];
    self.tabSegment.translatesAutoresizingMaskIntoConstraints = NO;
    self.tabSegment.selectedSegmentIndex = 0;
    self.tabSegment.backgroundColor = AgyColor(17, 22, 34);
    self.tabSegment.selectedSegmentTintColor = AgyColor(56, 189, 248);
    [self.tabSegment setTitleTextAttributes:@{NSForegroundColorAttributeName: AgyColor(203, 213, 225)} forState:UIControlStateNormal];
    [self.tabSegment setTitleTextAttributes:@{NSForegroundColorAttributeName: AgyColor(9, 11, 16), NSFontAttributeName: [UIFont systemFontOfSize:13 weight:UIFontWeightBold]} forState:UIControlStateSelected];
    [self.tabSegment addTarget:self action:@selector(onTabChanged) forControlEvents:UIControlEventValueChanged];
    [self.view addSubview:self.tabSegment];

    self.pathBannerLabel = [[UILabel alloc] init];
    self.pathBannerLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.pathBannerLabel.numberOfLines = 2;
    self.pathBannerLabel.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightRegular];
    self.pathBannerLabel.textColor = AgyColor(148, 163, 184);
    self.pathBannerLabel.text = @"Thư mục đồng bộ trong app Tệp (Files): Trên iPhone của tôi › Antigravity › config";
    [self.view addSubview:self.pathBannerLabel];

    // GEMINI.md inline editor pane
    self.geminiContainer = [[UIView alloc] init];
    self.geminiContainer.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.geminiContainer];

    self.geminiEditor = [[UITextView alloc] init];
    self.geminiEditor.translatesAutoresizingMaskIntoConstraints = NO;
    self.geminiEditor.backgroundColor = AgyColor(15, 20, 32);
    self.geminiEditor.textColor = AgyColor(226, 232, 240);
    self.geminiEditor.font = [UIFont monospacedSystemFontOfSize:13 weight:UIFontWeightRegular];
    self.geminiEditor.layer.cornerRadius = 12.0;
    self.geminiEditor.layer.borderWidth = 1.0;
    self.geminiEditor.layer.borderColor = AgyColor(30, 41, 59).CGColor;
    self.geminiEditor.autocorrectionType = UITextAutocorrectionTypeNo;
    self.geminiEditor.autocapitalizationType = UITextAutocapitalizationTypeNone;
    self.geminiEditor.keyboardDismissMode = UIScrollViewKeyboardDismissModeInteractive;
    self.geminiEditor.textContainerInset = UIEdgeInsetsMake(10, 10, 14, 10);
    [self.geminiContainer addSubview:self.geminiEditor];

    UIButton* saveGeminiBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    saveGeminiBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [saveGeminiBtn setTitle:@"💾 Lưu GEMINI.md (Áp dụng ngay cho mọi lượt chat)" forState:UIControlStateNormal];
    [saveGeminiBtn setTitleColor:AgyColor(6, 20, 14) forState:UIControlStateNormal];
    saveGeminiBtn.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightBold];
    saveGeminiBtn.backgroundColor = AgyColor(52, 211, 153);
    saveGeminiBtn.layer.cornerRadius = 10.0;
    [saveGeminiBtn addTarget:self action:@selector(onSaveGeminiTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.geminiContainer addSubview:saveGeminiBtn];

    // rules/ & skills/ list pane
    self.listContainer = [[UIView alloc] init];
    self.listContainer.translatesAutoresizingMaskIntoConstraints = NO;
    self.listContainer.hidden = YES;
    [self.view addSubview:self.listContainer];

    UIStackView* actionBar = [[UIStackView alloc] init];
    actionBar.translatesAutoresizingMaskIntoConstraints = NO;
    actionBar.axis = UILayoutConstraintAxisHorizontal;
    actionBar.spacing = 10.0;
    actionBar.distribution = UIStackViewDistributionFillEqually;

    UIButton* newFileBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [newFileBtn setTitle:@"＋ Tạo file .md mới" forState:UIControlStateNormal];
    [newFileBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    newFileBtn.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    newFileBtn.backgroundColor = AgyColor(14, 116, 144);
    newFileBtn.layer.cornerRadius = 9.0;
    [newFileBtn addTarget:self action:@selector(onNewMdFileTapped) forControlEvents:UIControlEventTouchUpInside];

    UIButton* importBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [importBtn setTitle:@"📥 Nhập .md từ Tệp" forState:UIControlStateNormal];
    [importBtn setTitleColor:AgyColor(186, 230, 253) forState:UIControlStateNormal];
    importBtn.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    importBtn.backgroundColor = AgyColor(30, 41, 59);
    importBtn.layer.cornerRadius = 9.0;
    [importBtn addTarget:self action:@selector(onImportMdTapped) forControlEvents:UIControlEventTouchUpInside];

    [actionBar addArrangedSubview:newFileBtn];
    [actionBar addArrangedSubview:importBtn];
    [self.listContainer addSubview:actionBar];

    self.tableView = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    self.tableView.translatesAutoresizingMaskIntoConstraints = NO;
    self.tableView.backgroundColor = AgyColor(9, 11, 16);
    self.tableView.separatorColor = AgyColor(30, 41, 59);
    self.tableView.dataSource = self;
    self.tableView.delegate = self;
    [self.listContainer addSubview:self.tableView];

    UILayoutGuide* safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [self.tabSegment.topAnchor constraintEqualToAnchor:safe.topAnchor constant:10],
        [self.tabSegment.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:14],
        [self.tabSegment.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-14],
        [self.tabSegment.heightAnchor constraintEqualToConstant:34],

        [self.pathBannerLabel.topAnchor constraintEqualToAnchor:self.tabSegment.bottomAnchor constant:8],
        [self.pathBannerLabel.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:16],
        [self.pathBannerLabel.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-16],

        [self.geminiContainer.topAnchor constraintEqualToAnchor:self.pathBannerLabel.bottomAnchor constant:10],
        [self.geminiContainer.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:14],
        [self.geminiContainer.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-14],
        [self.geminiContainer.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-12],

        [saveGeminiBtn.leadingAnchor constraintEqualToAnchor:self.geminiContainer.leadingAnchor],
        [saveGeminiBtn.trailingAnchor constraintEqualToAnchor:self.geminiContainer.trailingAnchor],
        [saveGeminiBtn.bottomAnchor constraintEqualToAnchor:self.geminiContainer.bottomAnchor],
        [saveGeminiBtn.heightAnchor constraintEqualToConstant:44],

        [self.geminiEditor.topAnchor constraintEqualToAnchor:self.geminiContainer.topAnchor],
        [self.geminiEditor.leadingAnchor constraintEqualToAnchor:self.geminiContainer.leadingAnchor],
        [self.geminiEditor.trailingAnchor constraintEqualToAnchor:self.geminiContainer.trailingAnchor],
        [self.geminiEditor.bottomAnchor constraintEqualToAnchor:saveGeminiBtn.topAnchor constant:-10],

        [self.listContainer.topAnchor constraintEqualToAnchor:self.pathBannerLabel.bottomAnchor constant:10],
        [self.listContainer.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:14],
        [self.listContainer.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-14],
        [self.listContainer.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-12],

        [actionBar.topAnchor constraintEqualToAnchor:self.listContainer.topAnchor],
        [actionBar.leadingAnchor constraintEqualToAnchor:self.listContainer.leadingAnchor],
        [actionBar.trailingAnchor constraintEqualToAnchor:self.listContainer.trailingAnchor],
        [actionBar.heightAnchor constraintEqualToConstant:40],

        [self.tableView.topAnchor constraintEqualToAnchor:actionBar.bottomAnchor constant:8],
        [self.tableView.leadingAnchor constraintEqualToAnchor:self.listContainer.leadingAnchor],
        [self.tableView.trailingAnchor constraintEqualToAnchor:self.listContainer.trailingAnchor],
        [self.tableView.bottomAnchor constraintEqualToAnchor:self.listContainer.bottomAnchor],
    ]];

    self.geminiEditor.text = ToNs(MdConfigWorkspace::Instance().ReadGeminiMd());
}

- (NSString*)activeFolderKey {
    if (self.tabSegment.selectedSegmentIndex == 1) return @"rules";
    if (self.tabSegment.selectedSegmentIndex == 2) return @"skills";
    return @"root";
}

- (void)onCloseTapped {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)onTabChanged {
    [self.view endEditing:YES];
    BOOL isRoot = (self.tabSegment.selectedSegmentIndex == 0);
    self.geminiContainer.hidden = !isRoot;
    self.listContainer.hidden = isRoot;
    if (isRoot) {
        self.geminiEditor.text = ToNs(MdConfigWorkspace::Instance().ReadGeminiMd());
    } else {
        [self reloadMdList];
    }
}

- (void)reloadMdList {
    _entries = MdConfigWorkspace::Instance().ListMdFiles(ToStd([self activeFolderKey]));
    [self.tableView reloadData];
}

- (void)onSaveGeminiTapped {
    [self.view endEditing:YES];
    std::string err;
    if (MdConfigWorkspace::Instance().WriteGeminiMd(ToStd(self.geminiEditor.text), err)) {
        UIAlertController* ac = [UIAlertController alertControllerWithTitle:@"Đã lưu GEMINI.md"
                                                                    message:@"Chỉ thị gốc đã được áp dụng tức thì cho Agent."
                                                             preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:ac animated:YES completion:nil];
    }
}

- (void)onNewMdFileTapped {
    NSString* folder = [self activeFolderKey];
    UIAlertController* ac = [UIAlertController alertControllerWithTitle:[NSString stringWithFormat:@"Tạo file mới trong %@/", folder]
                                                                message:@"Nhập tên file (ví dụ: argon_n2.md hoặc quy_tac_rieng.md)"
                                                         preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField* tf) {
        tf.placeholder = @"ten_file.md";
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
    }];
    [ac addAction:[UIAlertAction actionWithTitle:@"Hủy" style:UIAlertActionStyleCancel handler:nil]];
    [ac addAction:[UIAlertAction actionWithTitle:@"Tạo & Sửa" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction* action) {
        NSString* name = ac.textFields.firstObject.text ?: @"";
        if (name.length == 0) name = @"custom.md";
        if (![[name lowercaseString] hasSuffix:@".md"]) {
            name = [name stringByAppendingString:@".md"];
        }
        std::string err;
        std::string starter = "# " + ToStd(name) + "\n\n- Viết chỉ thị hoặc quy trình cho Antigravity tại đây.\n";
        MdConfigWorkspace::Instance().WriteMdFile(ToStd(folder), ToStd(name), starter, err);
        [self reloadMdList];
        [self openEditorForFolder:folder fileName:name];
    }]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)onImportMdTapped {
    UTType* mdType = [UTType typeWithFilenameExtension:@"md"] ?: UTTypePlainText;
    UIDocumentPickerViewController* picker = [[UIDocumentPickerViewController alloc]
        initForOpeningContentTypes:@[mdType, UTTypePlainText, UTTypeData]
                            asCopy:YES];
    picker.delegate = self;
    picker.allowsMultipleSelection = YES;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController*)controller didPickDocumentsAtURLs:(NSArray<NSURL*>*)urls {
    (void)controller;
    NSString* folder = [self activeFolderKey];
    for (NSURL* url in urls) {
        NSData* data = [NSData dataWithContentsOfURL:url];
        if (data == nil) continue;
        NSString* fname = url.lastPathComponent ?: @"imported.md";
        std::string content(static_cast<const char*>(data.bytes), data.length);
        std::string err;
        MdConfigWorkspace::Instance().WriteMdFile(ToStd(folder), ToStd(fname), content, err);
    }
    [self reloadMdList];
}

- (void)openEditorForFolder:(NSString*)folder fileName:(NSString*)fname {
    AgyMdEditorViewController* ed = [[AgyMdEditorViewController alloc] init];
    ed.folderKey = folder;
    ed.fileName = fname;
    __weak __typeof__(self) weakSelf = self;
    ed.onSavedBlock = ^{
        [weakSelf reloadMdList];
    };
    [self.navigationController pushViewController:ed animated:YES];
}

#pragma mark - UITableView

- (NSInteger)tableView:(UITableView*)tableView numberOfRowsInSection:(NSInteger)section {
    (void)tableView;
    (void)section;
    return static_cast<NSInteger>(_entries.size());
}

- (UITableViewCell*)tableView:(UITableView*)tableView cellForRowAtIndexPath:(NSIndexPath*)indexPath {
    UITableViewCell* cell = [tableView dequeueReusableCellWithIdentifier:@"MdCell"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"MdCell"];
        cell.backgroundColor = AgyColor(14, 18, 28);
        cell.textLabel.textColor = [UIColor whiteColor];
        cell.textLabel.font = [UIFont monospacedSystemFontOfSize:14 weight:UIFontWeightSemibold];
        cell.detailTextLabel.textColor = AgyColor(148, 163, 184);
        cell.detailTextLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightRegular];
    }

    const auto& item = _entries[static_cast<size_t>(indexPath.row)];
    double kb = std::max(0.1, static_cast<double>(item.sizeBytes) / 1024.0);
    cell.textLabel.text = [NSString stringWithFormat:@"📄 %@  (%.1f KB)", ToNs(item.fileName), kb];
    cell.detailTextLabel.text = ToNs(item.summaryLine);

    if ([[self activeFolderKey] isEqualToString:@"rules"]) {
        UISwitch* sw = [[UISwitch alloc] init];
        sw.onTintColor = AgyColor(56, 189, 248);
        sw.on = item.enabled;
        sw.tag = indexPath.row;
        [sw addTarget:self action:@selector(onRuleSwitchToggled:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = sw;
    } else {
        cell.accessoryView = nil;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    }
    return cell;
}

- (void)onRuleSwitchToggled:(UISwitch*)sender {
    size_t idx = static_cast<size_t>(sender.tag);
    if (idx >= _entries.size()) return;
    _entries[idx].enabled = sender.isOn;
    MdConfigWorkspace::Instance().SetRuleEnabled(_entries[idx].fileName, sender.isOn);
}

- (void)tableView:(UITableView*)tableView didSelectRowAtIndexPath:(NSIndexPath*)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    size_t idx = static_cast<size_t>(indexPath.row);
    if (idx >= _entries.size()) return;
    [self openEditorForFolder:[self activeFolderKey] fileName:ToNs(_entries[idx].fileName)];
}

- (BOOL)tableView:(UITableView*)tableView canEditRowAtIndexPath:(NSIndexPath*)indexPath {
    (void)tableView;
    (void)indexPath;
    return YES;
}

- (void)tableView:(UITableView*)tableView
    commitEditingStyle:(UITableViewCellEditingStyle)editingStyle
     forRowAtIndexPath:(NSIndexPath*)indexPath {
    (void)tableView;
    if (editingStyle == UITableViewCellEditingStyleDelete) {
        size_t idx = static_cast<size_t>(indexPath.row);
        if (idx < _entries.size()) {
            MdConfigWorkspace::Instance().DeleteMdFile(ToStd([self activeFolderKey]), _entries[idx].fileName);
            [self reloadMdList];
        }
    }
}

@end

// ============================================================================
// 3. Instant Zero-Timeout Settings Modal Sheet (API Key, Model, Voice & Siri)
// ============================================================================
@interface AgySettingsViewController : UIViewController
@property (nonatomic, copy) void (^onConfigSaved)(void);
@property (nonatomic, strong) UISegmentedControl* providerSeg;
@property (nonatomic, strong) UITextField* apiKeyField;
@property (nonatomic, strong) UITextField* modelField;
@property (nonatomic, strong) UITextField* baseUrlField;
@property (nonatomic, strong) UISwitch* voiceSwitch;
@end

@implementation AgySettingsViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = AgyColor(11, 15, 24);
    self.title = @"Cài đặt Khóa & Giọng nói";

    UIBarButtonItem* closeItem = [[UIBarButtonItem alloc] initWithTitle:@"Đóng"
                                                                  style:UIBarButtonItemStylePlain
                                                                 target:self
                                                                 action:@selector(onClose)];
    closeItem.tintColor = AgyColor(148, 163, 184);
    self.navigationItem.leftBarButtonItem = closeItem;

    UIBarButtonItem* saveItem = [[UIBarButtonItem alloc] initWithTitle:@"Lưu"
                                                                 style:UIBarButtonItemStyleDone
                                                                target:self
                                                                action:@selector(onSave)];
    saveItem.tintColor = AgyColor(52, 211, 153);
    self.navigationItem.rightBarButtonItem = saveItem;

    UIScrollView* scroll = [[UIScrollView alloc] init];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.keyboardDismissMode = UIScrollViewKeyboardDismissModeInteractive;
    [self.view addSubview:scroll];

    UIStackView* stack = [[UIStackView alloc] init];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 12.0;
    [scroll addSubview:stack];

    UILayoutGuide* safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [scroll.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],

        [stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:16],
        [stack.leadingAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.leadingAnchor constant:16],
        [stack.trailingAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.trailingAnchor constant:-16],
        [stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-28],
    ]];

    AgentConfig cfg = MdConfigWorkspace::Instance().LoadSettings();

    self.providerSeg = [[UISegmentedControl alloc] initWithItems:@[@"Google Gemini (Antigravity)", @"OpenAI / Tương thích"]];
    self.providerSeg.selectedSegmentIndex = (cfg.provider == ProviderKind::OpenAICompat) ? 1 : 0;
    self.providerSeg.backgroundColor = AgyColor(18, 24, 38);
    self.providerSeg.selectedSegmentTintColor = AgyColor(56, 189, 248);
    [self.providerSeg setTitleTextAttributes:@{NSForegroundColorAttributeName: AgyColor(203, 213, 225)} forState:UIControlStateNormal];
    [self.providerSeg setTitleTextAttributes:@{NSForegroundColorAttributeName: AgyColor(9, 11, 16), NSFontAttributeName: [UIFont systemFontOfSize:12.5 weight:UIFontWeightBold]} forState:UIControlStateSelected];
    [self.providerSeg addTarget:self action:@selector(onProviderChanged) forControlEvents:UIControlEventValueChanged];
    [stack addArrangedSubview:self.providerSeg];

    self.apiKeyField = [self makeInput:(!cfg.apiKey.empty() ? @"Đã lưu Key (nhập mới để đổi)" : @"Dán Key AQ.... (Antigravity) hoặc AIza...") secure:YES];
    [stack addArrangedSubview:self.apiKeyField];

    UIStackView* keyBtnRow = [[UIStackView alloc] init];
    keyBtnRow.axis = UILayoutConstraintAxisHorizontal;
    keyBtnRow.spacing = 8;
    keyBtnRow.distribution = UIStackViewDistributionFillEqually;

    UIButton* pasteKeyBtn = [self makeBtn:@"📋 Dán Key từ Clipboard" bg:AgyColor(30, 41, 59) action:@selector(onPasteKey)];
    UIButton* getKeyBtn = [self makeBtn:@"🔑 Mở trang lấy Key" bg:AgyColor(30, 41, 59) action:@selector(onOpenAiStudio)];
    [keyBtnRow addArrangedSubview:pasteKeyBtn];
    [keyBtnRow addArrangedSubview:getKeyBtn];
    [stack addArrangedSubview:keyBtnRow];

    self.modelField = [self makeInput:@"Model (vd: gemini-4-carbon)" secure:NO];
    self.modelField.text = ToNs(cfg.model);
    [stack addArrangedSubview:self.modelField];

    UIStackView* modelChips1 = [[UIStackView alloc] init];
    modelChips1.axis = UILayoutConstraintAxisHorizontal;
    modelChips1.spacing = 6;
    modelChips1.distribution = UIStackViewDistributionFillEqually;
    [modelChips1 addArrangedSubview:[self makeModelChip:@"gemini-4-carbon"]];
    [modelChips1 addArrangedSubview:[self makeModelChip:@"gemini-4-argon"]];
    [stack addArrangedSubview:modelChips1];

    UIStackView* modelChips2 = [[UIStackView alloc] init];
    modelChips2.axis = UILayoutConstraintAxisHorizontal;
    modelChips2.spacing = 6;
    modelChips2.distribution = UIStackViewDistributionFillEqually;
    [modelChips2 addArrangedSubview:[self makeModelChip:@"gemini-4-neon"]];
    [modelChips2 addArrangedSubview:[self makeModelChip:@"gemini-4-hydrogen"]];
    [stack addArrangedSubview:modelChips2];

    UIStackView* modelChips3 = [[UIStackView alloc] init];
    modelChips3.axis = UILayoutConstraintAxisHorizontal;
    modelChips3.spacing = 6;
    modelChips3.distribution = UIStackViewDistributionFillEqually;
    [modelChips3 addArrangedSubview:[self makeModelChip:@"gemini-3.5-flash-lite"]];
    [modelChips3 addArrangedSubview:[self makeModelChip:@"gemini-3.1-flash-lite"]];
    [stack addArrangedSubview:modelChips3];

    UILabel* keyHint = [[UILabel alloc] init];
    keyHint.text = @"💡 Key AIza* miễn phí: gemini-4-hydrogen (20 lượt/ngày) — khi hết 20 lượt app tự chuyển mượt sang gemini-3.5-flash-lite & 3.1-flash-lite (1.500 lượt/ngày). Có thể dán nhiều key cách nhau dấu phẩy (,).";
    keyHint.textColor = AgyColor(148, 163, 184);
    keyHint.font = [UIFont systemFontOfSize:11.5];
    keyHint.numberOfLines = 0;
    [stack addArrangedSubview:keyHint];

    self.baseUrlField = [self makeInput:@"Base URL" secure:NO];
    self.baseUrlField.text = ToNs(cfg.baseUrl);
    [stack addArrangedSubview:self.baseUrlField];

    UIView* voiceRow = [[UIView alloc] init];
    voiceRow.backgroundColor = AgyColor(18, 24, 38);
    voiceRow.layer.cornerRadius = 10;
    [voiceRow.heightAnchor constraintEqualToConstant:48].active = YES;

    UILabel* vLbl = [[UILabel alloc] init];
    vLbl.translatesAutoresizingMaskIntoConstraints = NO;
    vLbl.text = @"🔊 Tự động đọc câu trả lời bằng Tiếng Việt";
    vLbl.textColor = [UIColor whiteColor];
    vLbl.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightMedium];

    self.voiceSwitch = [[UISwitch alloc] init];
    self.voiceSwitch.translatesAutoresizingMaskIntoConstraints = NO;
    self.voiceSwitch.onTintColor = AgyColor(52, 211, 153);
    self.voiceSwitch.on = cfg.voiceReplyEnabled;

    [voiceRow addSubview:vLbl];
    [voiceRow addSubview:self.voiceSwitch];
    [NSLayoutConstraint activateConstraints:@[
        [vLbl.leadingAnchor constraintEqualToAnchor:voiceRow.leadingAnchor constant:12],
        [vLbl.centerYAnchor constraintEqualToAnchor:voiceRow.centerYAnchor],
        [self.voiceSwitch.trailingAnchor constraintEqualToAnchor:voiceRow.trailingAnchor constant:-12],
        [self.voiceSwitch.centerYAnchor constraintEqualToAnchor:voiceRow.centerYAnchor],
    ]];
    [stack addArrangedSubview:voiceRow];

    UIButton* siriBtn = [self makeBtn:@"🎙 Gắn làm Trợ lý Tiếng Việt thay Siri (Copy agy://voice & mở Phím tắt)"
                                   bg:AgyColor(14, 116, 144)
                               action:@selector(onSetupSiriShortcut)];
    [siriBtn.heightAnchor constraintGreaterThanOrEqualToConstant:46].active = YES;
    [stack addArrangedSubview:siriBtn];

    UIButton* bigSaveBtn = [self makeBtn:@"💾 Lưu Cấu Hình Ngay (Trực tiếp, 0ms)"
                                      bg:AgyColor(16, 185, 129)
                                  action:@selector(onSave)];
    [bigSaveBtn setTitleColor:AgyColor(6, 20, 14) forState:UIControlStateNormal];
    bigSaveBtn.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightBold];
    [bigSaveBtn.heightAnchor constraintEqualToConstant:46].active = YES;
    [stack addArrangedSubview:bigSaveBtn];
}

- (UITextField*)makeInput:(NSString*)ph secure:(BOOL)sec {
    UITextField* tf = [[UITextField alloc] init];
    tf.backgroundColor = AgyColor(18, 24, 38);
    tf.textColor = [UIColor whiteColor];
    tf.font = [UIFont systemFontOfSize:14];
    tf.attributedPlaceholder = [[NSAttributedString alloc] initWithString:ph
                                                               attributes:@{NSForegroundColorAttributeName: AgyColor(100, 116, 139)}];
    tf.layer.cornerRadius = 10;
    tf.layer.borderWidth = 1;
    tf.layer.borderColor = AgyColor(38, 50, 76).CGColor;
    tf.secureTextEntry = sec;
    tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
    tf.autocorrectionType = UITextAutocorrectionTypeNo;
    tf.clearButtonMode = UITextFieldViewModeWhileEditing;
    tf.leftView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 12, 42)];
    tf.leftViewMode = UITextFieldViewModeAlways;
    [tf.heightAnchor constraintEqualToConstant:42].active = YES;
    return tf;
}

- (UIButton*)makeBtn:(NSString*)title bg:(UIColor*)bg action:(SEL)sel {
    UIButton* b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
    b.titleLabel.numberOfLines = 2;
    b.titleLabel.textAlignment = NSTextAlignmentCenter;
    b.backgroundColor = bg;
    b.layer.cornerRadius = 10;
    [b.heightAnchor constraintGreaterThanOrEqualToConstant:38].active = YES;
    [b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (UIButton*)makeModelChip:(NSString*)name {
    UIButton* b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:name forState:UIControlStateNormal];
    [b setTitleColor:AgyColor(186, 230, 253) forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont monospacedSystemFontOfSize:10.5 weight:UIFontWeightMedium];
    b.backgroundColor = AgyColor(23, 31, 48);
    b.layer.cornerRadius = 7;
    [b.heightAnchor constraintEqualToConstant:30].active = YES;
    [b addTarget:self action:@selector(onModelChipTapped:) forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (void)onModelChipTapped:(UIButton*)sender {
    self.modelField.text = [sender titleForState:UIControlStateNormal];
}

- (void)onProviderChanged {
    if (self.providerSeg.selectedSegmentIndex == 0) {
        self.baseUrlField.text = @"https://generativelanguage.googleapis.com";
        if ([self.modelField.text hasPrefix:@"gpt"]) self.modelField.text = @"gemini-4-carbon";
    } else {
        self.baseUrlField.text = @"https://api.openai.com/v1";
        if ([self.modelField.text hasPrefix:@"gemini"]) self.modelField.text = @"gpt-4.1-mini";
    }
}

- (void)onPasteKey {
    NSString* clip = [[UIPasteboard generalPasteboard].string stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (clip.length > 0) {
        self.apiKeyField.text = clip;
        if ([clip hasPrefix:@"AIza"]) {
            self.modelField.text = @"gemini-3.1-flash-lite";
        } else if ([clip hasPrefix:@"AQ."]) {
            self.modelField.text = @"gemini-4-carbon";
        }
    }
}

- (void)onOpenAiStudio {
    [[UIApplication sharedApplication] openURL:[NSURL URLWithString:@"https://aistudio.google.com/app/api-keys"]
                                       options:@{}
                             completionHandler:nil];
}

- (void)onSetupSiriShortcut {
    [UIPasteboard generalPasteboard].string = @"agy://voice";
    UIAlertController* ac = [UIAlertController
        alertControllerWithTitle:@"Đã copy agy://voice"
                         message:@"1. Trong ứng dụng Phím tắt (Shortcuts), tạo phím tắt mới tên là 'Trợ lý'.\n"
                                 @"2. Thêm hành động 'Mở URL' và dán agy://voice.\n"
                                 @"3. Từ giờ bạn nói 'Hey Siri, Trợ lý' hoặc gán vào Cài đặt > Trợ năng > Cảm ứng > Chạm vào mặt sau là máy tự bật Mic nghe Tiếng Việt và thực thi lệnh ngay!"
                  preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"Mở app Phím tắt ngay" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction* a) {
        [[UIApplication sharedApplication] openURL:[NSURL URLWithString:@"shortcuts://create-shortcut"] options:@{} completionHandler:nil];
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"Đóng" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)onClose {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)onSave {
    [self.view endEditing:YES];
    AgentConfig cfg = MdConfigWorkspace::Instance().LoadSettings();
    cfg.provider = (self.providerSeg.selectedSegmentIndex == 1) ? ProviderKind::OpenAICompat : ProviderKind::Gemini;

    NSString* typedKey = [self.apiKeyField.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (typedKey.length > 0) {
        cfg.apiKey = ToStd(typedKey);
    }
    NSString* typedModel = [self.modelField.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (typedModel.length > 0) {
        cfg.model = ToStd(typedModel);
    }
    NSString* typedUrl = [self.baseUrlField.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (typedUrl.length > 0) {
        cfg.baseUrl = ToStd(typedUrl);
    }
    cfg.voiceReplyEnabled = self.voiceSwitch.isOn;

    std::string err;
    if (!MdConfigWorkspace::Instance().SaveSettings(cfg, err)) {
        UIAlertController* ac = [UIAlertController alertControllerWithTitle:@"Lỗi" message:ToNs(err) preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:@"Đóng" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:ac animated:YES completion:nil];
        return;
    }

    if (self.onConfigSaved) self.onConfigSaved();
    [self dismissViewControllerAnimated:YES completion:nil];
}

@end

// ============================================================================
// 4. Selectable Chat TextView + Side Question Modal Sheet
// ============================================================================
@interface AgyActionButton : UIButton
@property (nonatomic, copy) void (^tapHandler)(AgyActionButton* sender);
@end

@implementation AgyActionButton
+ (instancetype)buttonWithTitle:(NSString*)title handler:(void (^)(AgyActionButton* sender))handler {
    AgyActionButton* b = [AgyActionButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:AgyColor(148, 163, 184) forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightSemibold];
    b.backgroundColor = AgyColor(18, 25, 39);
    b.layer.cornerRadius = 7;
    b.layer.borderWidth = 1;
    b.layer.borderColor = AgyColor(30, 41, 59).CGColor;
    b.contentEdgeInsets = UIEdgeInsetsMake(4, 8, 4, 8);
    b.tapHandler = handler;
    [b addTarget:b action:@selector(onSelfTapped) forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (void)onSelfTapped {
    if (self.tapHandler) self.tapHandler(self);
}
@end

@interface AgySelectableChatTextView : UITextView
@property (nonatomic, copy) void (^onQuoteSelection)(NSString* text);
@property (nonatomic, copy) void (^onSideQuestionSelection)(NSString* text);
- (NSString*)selectedOrFullText;
@end

@implementation AgySelectableChatTextView
- (NSString*)selectedOrFullText {
    NSString* full = self.text ?: @"";
    NSRange r = self.selectedRange;
    if (r.location != NSNotFound && r.length > 0 && NSMaxRange(r) <= full.length) {
        NSString* sub = [[full substringWithRange:r]
            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (sub.length > 0) return sub;
    }
    return [full stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}
@end

@interface AgySideQuestionViewController : UIViewController <UITextFieldDelegate>
@property (nonatomic, copy) NSString* quotedSnippet;
@property (nonatomic, strong) UIScrollView* scrollView;
@property (nonatomic, strong) UIStackView* qaStack;
@property (nonatomic, strong) UITextField* questionField;
@property (nonatomic, strong) UIButton* askButton;
@property (nonatomic, strong) NSLayoutConstraint* bottomConstraint;
- (void)setMainContext:(const std::vector<ChatTurnMessage>&)ctx;
@end

@implementation AgySideQuestionViewController {
    std::shared_ptr<std::atomic<bool>> _cancelToken;
    std::vector<ChatTurnMessage> _mainContextSnapshot;
    std::vector<ChatTurnMessage> _sideHistory;
    bool _busy;
}

- (void)setMainContext:(const std::vector<ChatTurnMessage>&)ctx {
    _mainContextSnapshot = ctx;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    _cancelToken = std::make_shared<std::atomic<bool>>(false);
    _busy = false;

    self.view.backgroundColor = AgyColor(10, 14, 22);
    self.title = @"💬 Side Question";

    UIBarButtonItem* closeItem = [[UIBarButtonItem alloc] initWithTitle:@"Đóng"
                                                                  style:UIBarButtonItemStyleDone
                                                                 target:self
                                                                 action:@selector(onClose)];
    closeItem.tintColor = AgyColor(56, 189, 248);
    self.navigationItem.leftBarButtonItem = closeItem;

    UIView* quoteCard = [[UIView alloc] init];
    quoteCard.translatesAutoresizingMaskIntoConstraints = NO;
    quoteCard.backgroundColor = AgyColor(17, 25, 40);
    quoteCard.layer.cornerRadius = 11;
    quoteCard.layer.borderWidth = 1;
    quoteCard.layer.borderColor = AgyColor(38, 56, 84).CGColor;
    [self.view addSubview:quoteCard];

    UILabel* quoteLbl = [[UILabel alloc] init];
    quoteLbl.translatesAutoresizingMaskIntoConstraints = NO;
    NSString* cleanQuote = self.quotedSnippet.length > 0 ? self.quotedSnippet : @"(Hỏi nhanh ngoài luồng chính)";
    quoteLbl.text = [NSString stringWithFormat:@"❝ %@", cleanQuote];
    quoteLbl.textColor = AgyColor(186, 230, 253);
    quoteLbl.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightMedium];
    quoteLbl.numberOfLines = 4;
    [quoteCard addSubview:quoteLbl];

    self.scrollView = [[UIScrollView alloc] init];
    self.scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    self.scrollView.keyboardDismissMode = UIScrollViewKeyboardDismissModeInteractive;
    self.scrollView.alwaysBounceVertical = YES;
    [self.view addSubview:self.scrollView];

    self.qaStack = [[UIStackView alloc] init];
    self.qaStack.translatesAutoresizingMaskIntoConstraints = NO;
    self.qaStack.axis = UILayoutConstraintAxisVertical;
    self.qaStack.spacing = 10;
    [self.scrollView addSubview:self.qaStack];

    UILabel* hintLbl = [[UILabel alloc] init];
    hintLbl.text = @"Nhánh hỏi phụ độc lập: câu hỏi ở đây dùng để giải thích hoặc tra cứu nhanh về đoạn trích dẫn mà không làm loãng lịch sử cuộc trò chuyện chính.";
    hintLbl.textColor = AgyColor(100, 116, 139);
    hintLbl.font = [UIFont systemFontOfSize:12.5];
    hintLbl.numberOfLines = 0;
    [self.qaStack addArrangedSubview:hintLbl];

    UIView* inputBar = [[UIView alloc] init];
    inputBar.translatesAutoresizingMaskIntoConstraints = NO;
    inputBar.backgroundColor = AgyColor(14, 19, 30);
    [self.view addSubview:inputBar];

    self.questionField = [[UITextField alloc] init];
    self.questionField.translatesAutoresizingMaskIntoConstraints = NO;
    self.questionField.backgroundColor = AgyColor(20, 27, 42);
    self.questionField.textColor = [UIColor whiteColor];
    self.questionField.font = [UIFont systemFontOfSize:14.5];
    self.questionField.layer.cornerRadius = 18;
    self.questionField.layer.borderWidth = 1;
    self.questionField.layer.borderColor = AgyColor(40, 54, 82).CGColor;
    self.questionField.attributedPlaceholder = [[NSAttributedString alloc]
        initWithString:@"Đặt câu hỏi phụ về đoạn này..."
            attributes:@{NSForegroundColorAttributeName: AgyColor(100, 116, 139)}];
    self.questionField.leftView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 12, 36)];
    self.questionField.leftViewMode = UITextFieldViewModeAlways;
    self.questionField.returnKeyType = UIReturnKeySend;
    self.questionField.delegate = self;
    [inputBar addSubview:self.questionField];

    self.askButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.askButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self.askButton setTitle:@"Hỏi" forState:UIControlStateNormal];
    [self.askButton setTitleColor:AgyColor(6, 18, 28) forState:UIControlStateNormal];
    self.askButton.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightBold];
    self.askButton.backgroundColor = AgyColor(56, 189, 248);
    self.askButton.layer.cornerRadius = 18;
    [self.askButton addTarget:self action:@selector(onAskTapped) forControlEvents:UIControlEventTouchUpInside];
    [inputBar addSubview:self.askButton];

    UILayoutGuide* safe = self.view.safeAreaLayoutGuide;
    self.bottomConstraint = [inputBar.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor];

    [NSLayoutConstraint activateConstraints:@[
        [quoteCard.topAnchor constraintEqualToAnchor:safe.topAnchor constant:10],
        [quoteCard.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:14],
        [quoteCard.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-14],

        [quoteLbl.topAnchor constraintEqualToAnchor:quoteCard.topAnchor constant:9],
        [quoteLbl.bottomAnchor constraintEqualToAnchor:quoteCard.bottomAnchor constant:-9],
        [quoteLbl.leadingAnchor constraintEqualToAnchor:quoteCard.leadingAnchor constant:11],
        [quoteLbl.trailingAnchor constraintEqualToAnchor:quoteCard.trailingAnchor constant:-11],

        [self.scrollView.topAnchor constraintEqualToAnchor:quoteCard.bottomAnchor constant:8],
        [self.scrollView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.scrollView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.scrollView.bottomAnchor constraintEqualToAnchor:inputBar.topAnchor],

        [self.qaStack.topAnchor constraintEqualToAnchor:self.scrollView.contentLayoutGuide.topAnchor constant:10],
        [self.qaStack.leadingAnchor constraintEqualToAnchor:self.scrollView.frameLayoutGuide.leadingAnchor constant:14],
        [self.qaStack.trailingAnchor constraintEqualToAnchor:self.scrollView.frameLayoutGuide.trailingAnchor constant:-14],
        [self.qaStack.bottomAnchor constraintEqualToAnchor:self.scrollView.contentLayoutGuide.bottomAnchor constant:-14],

        [inputBar.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [inputBar.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        self.bottomConstraint,
        [inputBar.heightAnchor constraintEqualToConstant:54],

        [self.questionField.leadingAnchor constraintEqualToAnchor:inputBar.leadingAnchor constant:12],
        [self.questionField.centerYAnchor constraintEqualToAnchor:inputBar.centerYAnchor],
        [self.questionField.heightAnchor constraintEqualToConstant:38],
        [self.questionField.trailingAnchor constraintEqualToAnchor:self.askButton.leadingAnchor constant:-8],

        [self.askButton.trailingAnchor constraintEqualToAnchor:inputBar.trailingAnchor constant:-12],
        [self.askButton.centerYAnchor constraintEqualToAnchor:inputBar.centerYAnchor],
        [self.askButton.widthAnchor constraintEqualToConstant:58],
        [self.askButton.heightAnchor constraintEqualToConstant:38],
    ]];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(onKbChanged:)
                                                 name:UIKeyboardWillChangeFrameNotification
                                               object:nil];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self.questionField becomeFirstResponder];
}

- (void)dealloc {
    if (_cancelToken) _cancelToken->store(true, std::memory_order_release);
}

- (void)onClose {
    if (_cancelToken) _cancelToken->store(true, std::memory_order_release);
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)onKbChanged:(NSNotification*)note {
    CGRect endFrame = [note.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue];
    CGRect localEnd = [self.view convertRect:endFrame fromView:nil];
    CGFloat safeBottom = self.view.safeAreaInsets.bottom;
    CGFloat overlap = std::max<CGFloat>(0.0, self.view.bounds.size.height - localEnd.origin.y - safeBottom);
    self.bottomConstraint.constant = -overlap;
    [self.view layoutIfNeeded];
}

- (BOOL)textFieldShouldReturn:(UITextField*)textField {
    (void)textField;
    [self onAskTapped];
    return NO;
}

- (UITextView*)appendSideBubble:(NSString*)text isUser:(BOOL)isUser {
    UIView* box = [[UIView alloc] init];
    box.backgroundColor = isUser ? AgyColor(30, 41, 59) : AgyColor(16, 22, 35);
    box.layer.cornerRadius = 12;
    box.layer.borderWidth = isUser ? 0 : 1;
    box.layer.borderColor = AgyColor(28, 38, 58).CGColor;

    UITextView* tv = [[UITextView alloc] init];
    tv.translatesAutoresizingMaskIntoConstraints = NO;
    tv.scrollEnabled = NO;
    tv.editable = NO;
    tv.selectable = YES;
    tv.backgroundColor = [UIColor clearColor];
    tv.textColor = isUser ? [UIColor whiteColor] : AgyColor(226, 232, 240);
    tv.font = [UIFont systemFontOfSize:14.5];
    tv.textContainerInset = UIEdgeInsetsZero;
    tv.textContainer.lineFragmentPadding = 0;
    tv.text = text;
    [box addSubview:tv];

    [NSLayoutConstraint activateConstraints:@[
        [tv.topAnchor constraintEqualToAnchor:box.topAnchor constant:10],
        [tv.bottomAnchor constraintEqualToAnchor:box.bottomAnchor constant:-10],
        [tv.leadingAnchor constraintEqualToAnchor:box.leadingAnchor constant:12],
        [tv.trailingAnchor constraintEqualToAnchor:box.trailingAnchor constant:-12],
    ]];

    [self.qaStack addArrangedSubview:box];
    [self.view layoutIfNeeded];
    CGFloat off = self.scrollView.contentSize.height - self.scrollView.bounds.size.height;
    if (off > 0) [self.scrollView setContentOffset:CGPointMake(0, off) animated:YES];
    return tv;
}

- (void)onAskTapped {
    if (_busy) return;
    NSString* q = [self.questionField.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (q.length == 0) return;

    AgentConfig cfg = MdConfigWorkspace::Instance().LoadSettings();
    if (cfg.apiKey.empty()) {
        [self appendSideBubble:@"⚠️ Chưa nhập API Key trong mục Cài đặt (⚙)." isUser:NO];
        return;
    }

    self.questionField.text = @"";
    _busy = true;
    self.askButton.enabled = NO;
    [self appendSideBubble:q isUser:YES];
    UITextView* ansTv = [self appendSideBubble:@"Đang trả lời câu hỏi phụ..." isUser:NO];

    std::string qStd = ToStd(q);
    std::string quoteStd = ToStd(self.quotedSnippet ?: @"");
    std::vector<ChatTurnMessage> mainSnap = _mainContextSnapshot;
    std::vector<ChatTurnMessage> sideSnap = _sideHistory;
    auto token = _cancelToken;
    __weak __typeof__(self) weakSelf = self;

    std::thread([weakSelf, token, cfg, qStd, quoteStd, mainSnap, sideSnap, ansTv]() {
        std::string sys =
            "Bạn là Antigravity đang trả lời một Side Question (câu hỏi nhánh phụ độc lập) trên iPhone của chủ máy. "
            "Hãy giải thích trực diện, ngắn gọn, chính xác bằng Tiếng Việt dựa trên đoạn trích dẫn và ngữ cảnh. "
            "KHÔNG gọi tool, luôn trả về duy nhất 1 JSON object hợp lệ: {\"type\":\"reply\",\"reply\":\"...\"}.";

        std::string prompt;
        if (!quoteStd.empty()) {
            prompt += "ĐOẠN ĐANG ĐƯỢC TRÍCH DẪN:\n\"\"\"\n" + quoteStd + "\n\"\"\"\n\n";
        }
        if (!mainSnap.empty()) {
            prompt += "NGỮ CẢNH GẦN ĐÂY Ở LUỒNG CHÍNH:\n";
            size_t startIdx = mainSnap.size() > 4 ? (mainSnap.size() - 4) : 0;
            for (size_t i = startIdx; i < mainSnap.size(); ++i) {
                prompt += "[" + mainSnap[i].role + "]: " + mainSnap[i].text + "\n";
            }
            prompt += "\n";
        }
        if (!sideSnap.empty()) {
            prompt += "CÁC CÂU HỎI PHỤ TRƯỚC ĐÓ:\n";
            for (const auto& m : sideSnap) {
                prompt += "[" + m.role + "]: " + m.text + "\n";
            }
            prompt += "\n";
        }
        prompt += "CÂU HỎI PHỤ HIỆN TẠI: " + qStd + "\nTrả về JSON {\"type\":\"reply\",\"reply\":\"...\"}:";

        std::string answerText;
        std::vector<std::string> keys = SplitApiKeys(cfg.apiKey);
        std::vector<std::string> models = BuildModelFallbackChain(cfg);
        bool answered = false;

        for (const auto& mName : models) {
            if (answered) break;
            for (const auto& kVal : keys) {
                if (answered) break;
                AgentConfig tryCfg = cfg;
                tryCfg.model = mName;
                tryCfg.apiKey = kVal;
                std::string url = (tryCfg.provider == ProviderKind::OpenAICompat)
                                      ? BuildOpenAIEndpointUrl(tryCfg)
                                      : BuildGeminiEndpointUrl(tryCfg);
                std::string bearer = (tryCfg.provider == ProviderKind::OpenAICompat) ? tryCfg.apiKey : "";
                std::string reqBody = (tryCfg.provider == ProviderKind::OpenAICompat)
                                          ? BuildOpenAIRequestJson(tryCfg, sys, prompt, "")
                                          : BuildGeminiRequestJson(tryCfg, sys, prompt, "");

                bool quotaHit = false;
                for (int tries = 0; tries < 2; ++tries) {
                    HttpResult hr = CallLlmHttp(url, bearer, reqBody, *token);
                    if (token->load(std::memory_order_acquire)) return;
                    if (IsQuotaOrRateLimitFailure(hr.statusCode, hr.body)) {
                        quotaHit = true;
                        break;
                    }
                    if (!hr.error.empty() && hr.body.empty()) {
                        answerText = "⚠️ Lỗi mạng: " + hr.error;
                        break;
                    }
                    std::string modelTxt, extErr;
                    if (!ExtractLlmTextFromProviderResponse(tryCfg.provider, hr.body, modelTxt, extErr)) {
                        if (IsQuotaOrRateLimitFailure(hr.statusCode, extErr)) {
                            quotaHit = true;
                        } else {
                            answerText = "⚠️ " + extErr;
                        }
                        break;
                    }
                    AgentTurnDecision dec;
                    std::string pErr;
                    if (ParseAgentTurnDecision(modelTxt, dec, pErr) && !dec.replyText.empty()) {
                        answerText = dec.replyText;
                        answered = true;
                        break;
                    }
                }
                if (!quotaHit && !answered && !answerText.empty()) break;
            }
        }
        if (answerText.empty()) {
            answerText = "⚠️ Đã hết hạn mức hoặc phản hồi bị ngắt, vui lòng thử lại.";
        }

        NSString* nsAns = ToNs(answerText);
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong __typeof__(weakSelf) s = weakSelf;
            if (!s) return;
            ansTv.text = nsAns;
            s->_busy = false;
            s.askButton.enabled = YES;
            s->_sideHistory.push_back(ChatTurnMessage{"user", qStd});
            s->_sideHistory.push_back(ChatTurnMessage{"assistant", answerText});
            [s.view layoutIfNeeded];
        });
    }).detach();
}

@end

// ============================================================================
// 5. Main Antigravity Conversational Chat Canvas ViewController
// ============================================================================
@interface AgyAssistantCardRefs : NSObject
@property (nonatomic, strong) UIView* cardView;
@property (nonatomic, strong) UIStackView* stepsStack;
@property (nonatomic, strong) UIImageView* previewImageView;
@property (nonatomic, strong) AgySelectableChatTextView* replyTextView;
@property (nonatomic, strong) UIView* actionsRow;
@end
@implementation AgyAssistantCardRefs
@end

@interface AgyChatViewController : UIViewController <UITextViewDelegate>
@property (nonatomic, strong) UIButton* modelPillBtn;
@property (nonatomic, strong) UIButton* ttsToggleBtn;
@property (nonatomic, strong) UIScrollView* chatScroll;
@property (nonatomic, strong) UIStackView* messagesStack;
@property (nonatomic, strong) UIView* welcomeHeroView;

@property (nonatomic, strong) UIView* composerContainer;
@property (nonatomic, strong) NSLayoutConstraint* composerBottomConstraint;
@property (nonatomic, strong) UIView* quoteBannerView;
@property (nonatomic, strong) UILabel* quotePreviewLabel;
@property (nonatomic, copy) NSString* activeQuotedText;
@property (nonatomic, strong) UITextView* inputTextView;
@property (nonatomic, strong) UILabel* inputPlaceholder;
@property (nonatomic, strong) UIButton* micButton;
@property (nonatomic, strong) UIButton* sendStopButton;

- (void)triggerHandsFreeVoiceTurn;
- (void)submitExternalQuery:(NSString*)query;
@end

@implementation AgyChatViewController {
    std::vector<ChatTurnMessage> _conversation;
    std::atomic<bool> _agentRunning;
    std::atomic<bool> _abortFlag;
    std::thread _agentThread;
}

- (UIStatusBarStyle)preferredStatusBarStyle {
    return UIStatusBarStyleLightContent;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    _agentRunning.store(false, std::memory_order_relaxed);
    _abortFlag.store(false, std::memory_order_relaxed);
    self.view.backgroundColor = AgyColor(9, 11, 16);

    MdConfigWorkspace::Instance().EnsureInitialized();
    ApplyJetsamImmunity(getpid());

    __weak __typeof__(self) weakOwner = self;
    HidInjector::Instance().StartVolumeDownKillSwitch([weakOwner]() {
        __strong __typeof__(weakOwner) strongOwner = weakOwner;
        if (strongOwner && strongOwner->_agentRunning.load(std::memory_order_acquire)) {
            strongOwner->_abortFlag.store(true, std::memory_order_release);
            HidInjector::Instance().ResetAll();
        }
    });

    [self buildHeaderBar];
    [self buildComposerBar];
    [self buildChatTimeline];
    [self refreshHeaderState];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(onKeyboardFrameWillChange:)
                                                 name:UIKeyboardWillChangeFrameNotification
                                               object:nil];
}

- (void)buildHeaderBar {
    UIView* header = [[UIView alloc] init];
    header.translatesAutoresizingMaskIntoConstraints = NO;
    header.backgroundColor = AgyColor(12, 15, 23);
    header.tag = 9001;
    [self.view addSubview:header];

    UIView* border = [[UIView alloc] init];
    border.translatesAutoresizingMaskIntoConstraints = NO;
    border.backgroundColor = AgyColor(26, 34, 52);
    [header addSubview:border];

    UILabel* brand = [[UILabel alloc] init];
    brand.translatesAutoresizingMaskIntoConstraints = NO;
    brand.text = @"✦ Antigravity";
    brand.textColor = [UIColor whiteColor];
    brand.font = [UIFont systemFontOfSize:15.5 weight:UIFontWeightBold];
    [brand setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [brand setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [header addSubview:brand];

    self.modelPillBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    self.modelPillBtn.translatesAutoresizingMaskIntoConstraints = NO;
    self.modelPillBtn.backgroundColor = AgyColor(22, 30, 46);
    self.modelPillBtn.layer.cornerRadius = 11;
    [self.modelPillBtn setTitleColor:AgyColor(125, 211, 252) forState:UIControlStateNormal];
    self.modelPillBtn.titleLabel.font = [UIFont monospacedSystemFontOfSize:10.5 weight:UIFontWeightSemibold];
    self.modelPillBtn.titleLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
    self.modelPillBtn.contentEdgeInsets = UIEdgeInsetsMake(4, 7, 4, 7);
    [self.modelPillBtn setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    [self.modelPillBtn addTarget:self action:@selector(openSettingsSheet) forControlEvents:UIControlEventTouchUpInside];
    [header addSubview:self.modelPillBtn];

    UIStackView* rightBtns = [[UIStackView alloc] init];
    rightBtns.translatesAutoresizingMaskIntoConstraints = NO;
    rightBtns.axis = UILayoutConstraintAxisHorizontal;
    rightBtns.spacing = 4;
    [rightBtns setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

    UIButton* mdBtn = [self makeTopPillButton:@"📄 .md" action:@selector(openMdStudio)];
    self.ttsToggleBtn = [self makeTopPillButton:@"🔊" action:@selector(toggleVoiceReply)];
    UIButton* clearBtn = [self makeTopPillButton:@"＋" action:@selector(clearChatTapped)];
    UIButton* gearBtn = [self makeTopPillButton:@"⚙" action:@selector(openSettingsSheet)];

    [rightBtns addArrangedSubview:mdBtn];
    [rightBtns addArrangedSubview:self.ttsToggleBtn];
    [rightBtns addArrangedSubview:clearBtn];
    [rightBtns addArrangedSubview:gearBtn];
    [header addSubview:rightBtns];

    UILayoutGuide* safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [header.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [header.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [header.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [header.heightAnchor constraintEqualToConstant:50],

        [border.leadingAnchor constraintEqualToAnchor:header.leadingAnchor],
        [border.trailingAnchor constraintEqualToAnchor:header.trailingAnchor],
        [border.bottomAnchor constraintEqualToAnchor:header.bottomAnchor],
        [border.heightAnchor constraintEqualToConstant:1],

        [brand.leadingAnchor constraintEqualToAnchor:header.leadingAnchor constant:10],
        [brand.centerYAnchor constraintEqualToAnchor:header.centerYAnchor],

        [self.modelPillBtn.leadingAnchor constraintEqualToAnchor:brand.trailingAnchor constant:6],
        [self.modelPillBtn.centerYAnchor constraintEqualToAnchor:header.centerYAnchor],
        [self.modelPillBtn.widthAnchor constraintLessThanOrEqualToConstant:92],
        [self.modelPillBtn.trailingAnchor constraintLessThanOrEqualToAnchor:rightBtns.leadingAnchor constant:-6],

        [rightBtns.trailingAnchor constraintEqualToAnchor:header.trailingAnchor constant:-10],
        [rightBtns.centerYAnchor constraintEqualToAnchor:header.centerYAnchor],
    ]];
}

- (UIButton*)makeTopPillButton:(NSString*)title action:(SEL)sel {
    UIButton* b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:AgyColor(226, 232, 240) forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
    b.backgroundColor = AgyColor(22, 30, 46);
    b.layer.cornerRadius = 9;
    b.contentEdgeInsets = UIEdgeInsetsMake(6, 7, 6, 7);
    [b setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [b setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (void)buildComposerBar {
    self.composerContainer = [[UIView alloc] init];
    self.composerContainer.translatesAutoresizingMaskIntoConstraints = NO;
    self.composerContainer.backgroundColor = AgyColor(12, 16, 25);
    [self.view addSubview:self.composerContainer];

    UIView* topLine = [[UIView alloc] init];
    topLine.translatesAutoresizingMaskIntoConstraints = NO;
    topLine.backgroundColor = AgyColor(26, 35, 54);
    [self.composerContainer addSubview:topLine];

    UIStackView* composerVStack = [[UIStackView alloc] init];
    composerVStack.translatesAutoresizingMaskIntoConstraints = NO;
    composerVStack.axis = UILayoutConstraintAxisVertical;
    composerVStack.spacing = 6;
    [self.composerContainer addSubview:composerVStack];

    // Antigravity @[Quote] attachment banner (hidden until user quotes text)
    self.quoteBannerView = [[UIView alloc] init];
    self.quoteBannerView.translatesAutoresizingMaskIntoConstraints = NO;
    self.quoteBannerView.backgroundColor = AgyColor(17, 26, 42);
    self.quoteBannerView.layer.cornerRadius = 11;
    self.quoteBannerView.layer.borderWidth = 1;
    self.quoteBannerView.layer.borderColor = AgyColor(38, 62, 94).CGColor;
    self.quoteBannerView.hidden = YES;

    UIView* quoteAccent = [[UIView alloc] init];
    quoteAccent.translatesAutoresizingMaskIntoConstraints = NO;
    quoteAccent.backgroundColor = AgyColor(56, 189, 248);
    quoteAccent.layer.cornerRadius = 1.5;
    [self.quoteBannerView addSubview:quoteAccent];

    self.quotePreviewLabel = [[UILabel alloc] init];
    self.quotePreviewLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.quotePreviewLabel.textColor = AgyColor(186, 230, 253);
    self.quotePreviewLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightMedium];
    self.quotePreviewLabel.numberOfLines = 2;
    [self.quoteBannerView addSubview:self.quotePreviewLabel];

    UIButton* clearQuoteBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    clearQuoteBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [clearQuoteBtn setTitle:@"✕" forState:UIControlStateNormal];
    [clearQuoteBtn setTitleColor:AgyColor(148, 163, 184) forState:UIControlStateNormal];
    clearQuoteBtn.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightBold];
    [clearQuoteBtn addTarget:self action:@selector(clearActiveQuote) forControlEvents:UIControlEventTouchUpInside];
    [self.quoteBannerView addSubview:clearQuoteBtn];

    [NSLayoutConstraint activateConstraints:@[
        [quoteAccent.leadingAnchor constraintEqualToAnchor:self.quoteBannerView.leadingAnchor constant:9],
        [quoteAccent.topAnchor constraintEqualToAnchor:self.quoteBannerView.topAnchor constant:7],
        [quoteAccent.bottomAnchor constraintEqualToAnchor:self.quoteBannerView.bottomAnchor constant:-7],
        [quoteAccent.widthAnchor constraintEqualToConstant:3],

        [self.quotePreviewLabel.leadingAnchor constraintEqualToAnchor:quoteAccent.trailingAnchor constant:8],
        [self.quotePreviewLabel.topAnchor constraintEqualToAnchor:self.quoteBannerView.topAnchor constant:7],
        [self.quotePreviewLabel.bottomAnchor constraintEqualToAnchor:self.quoteBannerView.bottomAnchor constant:-7],
        [self.quotePreviewLabel.trailingAnchor constraintEqualToAnchor:clearQuoteBtn.leadingAnchor constant:-6],

        [clearQuoteBtn.trailingAnchor constraintEqualToAnchor:self.quoteBannerView.trailingAnchor constant:-6],
        [clearQuoteBtn.centerYAnchor constraintEqualToAnchor:self.quoteBannerView.centerYAnchor],
        [clearQuoteBtn.widthAnchor constraintEqualToConstant:28],
        [clearQuoteBtn.heightAnchor constraintEqualToConstant:28],
    ]];
    [composerVStack addArrangedSubview:self.quoteBannerView];

    UIView* inputRow = [[UIView alloc] init];
    inputRow.translatesAutoresizingMaskIntoConstraints = NO;
    [composerVStack addArrangedSubview:inputRow];

    UIView* pillBox = [[UIView alloc] init];
    pillBox.translatesAutoresizingMaskIntoConstraints = NO;
    pillBox.backgroundColor = AgyColor(19, 25, 38);
    pillBox.layer.cornerRadius = 20;
    pillBox.layer.borderWidth = 1;
    pillBox.layer.borderColor = AgyColor(38, 52, 79).CGColor;
    [inputRow addSubview:pillBox];

    self.inputTextView = [[UITextView alloc] init];
    self.inputTextView.translatesAutoresizingMaskIntoConstraints = NO;
    self.inputTextView.backgroundColor = [UIColor clearColor];
    self.inputTextView.textColor = [UIColor whiteColor];
    self.inputTextView.font = [UIFont systemFontOfSize:15];
    self.inputTextView.scrollEnabled = YES;
    self.inputTextView.delegate = self;
    self.inputTextView.textContainerInset = UIEdgeInsetsMake(9, 6, 9, 6);
    [pillBox addSubview:self.inputTextView];

    self.inputPlaceholder = [[UILabel alloc] init];
    self.inputPlaceholder.translatesAutoresizingMaskIntoConstraints = NO;
    self.inputPlaceholder.text = @"Nhắn yêu cầu hoặc bấm 🎙 nói Tiếng Việt...";
    self.inputPlaceholder.textColor = AgyColor(100, 116, 139);
    self.inputPlaceholder.font = [UIFont systemFontOfSize:14.5];
    [pillBox addSubview:self.inputPlaceholder];

    self.micButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.micButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self.micButton setTitle:@"🎙" forState:UIControlStateNormal];
    self.micButton.titleLabel.font = [UIFont systemFontOfSize:18];
    self.micButton.backgroundColor = AgyColor(28, 37, 56);
    self.micButton.layer.cornerRadius = 18;
    [self.micButton addTarget:self action:@selector(onMicTapped) forControlEvents:UIControlEventTouchUpInside];
    [inputRow addSubview:self.micButton];

    self.sendStopButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.sendStopButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self.sendStopButton setTitle:@"↑" forState:UIControlStateNormal];
    [self.sendStopButton setTitleColor:AgyColor(6, 18, 28) forState:UIControlStateNormal];
    self.sendStopButton.titleLabel.font = [UIFont systemFontOfSize:18 weight:UIFontWeightBold];
    self.sendStopButton.backgroundColor = AgyColor(56, 189, 248);
    self.sendStopButton.layer.cornerRadius = 18;
    [self.sendStopButton addTarget:self action:@selector(onSendOrStopTapped) forControlEvents:UIControlEventTouchUpInside];
    [inputRow addSubview:self.sendStopButton];

    UILayoutGuide* safe = self.view.safeAreaLayoutGuide;
    self.composerBottomConstraint = [self.composerContainer.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor];

    [NSLayoutConstraint activateConstraints:@[
        [self.composerContainer.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.composerContainer.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        self.composerBottomConstraint,

        [topLine.topAnchor constraintEqualToAnchor:self.composerContainer.topAnchor],
        [topLine.leadingAnchor constraintEqualToAnchor:self.composerContainer.leadingAnchor],
        [topLine.trailingAnchor constraintEqualToAnchor:self.composerContainer.trailingAnchor],
        [topLine.heightAnchor constraintEqualToConstant:1],

        [composerVStack.topAnchor constraintEqualToAnchor:self.composerContainer.topAnchor constant:8],
        [composerVStack.bottomAnchor constraintEqualToAnchor:self.composerContainer.bottomAnchor constant:-9],
        [composerVStack.leadingAnchor constraintEqualToAnchor:self.composerContainer.leadingAnchor constant:12],
        [composerVStack.trailingAnchor constraintEqualToAnchor:self.composerContainer.trailingAnchor constant:-12],

        [self.micButton.leadingAnchor constraintEqualToAnchor:inputRow.leadingAnchor],
        [self.micButton.bottomAnchor constraintEqualToAnchor:inputRow.bottomAnchor constant:-2],
        [self.micButton.widthAnchor constraintEqualToConstant:36],
        [self.micButton.heightAnchor constraintEqualToConstant:36],

        [self.sendStopButton.trailingAnchor constraintEqualToAnchor:inputRow.trailingAnchor],
        [self.sendStopButton.bottomAnchor constraintEqualToAnchor:inputRow.bottomAnchor constant:-2],
        [self.sendStopButton.widthAnchor constraintEqualToConstant:36],
        [self.sendStopButton.heightAnchor constraintEqualToConstant:36],

        [pillBox.topAnchor constraintEqualToAnchor:inputRow.topAnchor],
        [pillBox.bottomAnchor constraintEqualToAnchor:inputRow.bottomAnchor],
        [pillBox.leadingAnchor constraintEqualToAnchor:self.micButton.trailingAnchor constant:8],
        [pillBox.trailingAnchor constraintEqualToAnchor:self.sendStopButton.leadingAnchor constant:-8],
        [pillBox.heightAnchor constraintGreaterThanOrEqualToConstant:40],
        [pillBox.heightAnchor constraintLessThanOrEqualToConstant:110],

        [self.inputTextView.topAnchor constraintEqualToAnchor:pillBox.topAnchor],
        [self.inputTextView.bottomAnchor constraintEqualToAnchor:pillBox.bottomAnchor],
        [self.inputTextView.leadingAnchor constraintEqualToAnchor:pillBox.leadingAnchor constant:8],
        [self.inputTextView.trailingAnchor constraintEqualToAnchor:pillBox.trailingAnchor constant:-8],
        [self.inputTextView.heightAnchor constraintEqualToConstant:40],

        [self.inputPlaceholder.leadingAnchor constraintEqualToAnchor:pillBox.leadingAnchor constant:14],
        [self.inputPlaceholder.centerYAnchor constraintEqualToAnchor:pillBox.centerYAnchor],
    ]];
}

- (void)attachQuoteToComposer:(NSString*)rawSnippet {
    NSString* clean = [rawSnippet stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (clean.length == 0) return;
    if (clean.length > 600) {
        clean = [[clean substringToIndex:600] stringByAppendingString:@"..."];
    }
    self.activeQuotedText = clean;
    NSString* singleLine = [[clean componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]] componentsJoinedByString:@" "];
    self.quotePreviewLabel.text = [NSString stringWithFormat:@"@[Quote]: %@", singleLine];
    self.quoteBannerView.hidden = NO;
    [self.inputTextView becomeFirstResponder];
}

- (void)clearActiveQuote {
    self.activeQuotedText = nil;
    self.quotePreviewLabel.text = @"";
    self.quoteBannerView.hidden = YES;
}

- (void)openSideQuestionWithSnippet:(NSString*)rawSnippet {
    [self.view endEditing:YES];
    NSString* clean = [rawSnippet stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    AgySideQuestionViewController* sideVc = [[AgySideQuestionViewController alloc] init];
    sideVc.quotedSnippet = clean;
    [sideVc setMainContext:_conversation];
    UINavigationController* nav = [[UINavigationController alloc] initWithRootViewController:sideVc];
    nav.navigationBar.barStyle = UIBarStyleBlack;
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)buildChatTimeline {
    UIView* header = [self.view viewWithTag:9001];

    self.chatScroll = [[UIScrollView alloc] init];
    self.chatScroll.translatesAutoresizingMaskIntoConstraints = NO;
    self.chatScroll.keyboardDismissMode = UIScrollViewKeyboardDismissModeInteractive;
    self.chatScroll.alwaysBounceVertical = YES;
    [self.view addSubview:self.chatScroll];

    self.messagesStack = [[UIStackView alloc] init];
    self.messagesStack.translatesAutoresizingMaskIntoConstraints = NO;
    self.messagesStack.axis = UILayoutConstraintAxisVertical;
    self.messagesStack.spacing = 14.0;
    [self.chatScroll addSubview:self.messagesStack];

    [NSLayoutConstraint activateConstraints:@[
        [self.chatScroll.topAnchor constraintEqualToAnchor:header.bottomAnchor],
        [self.chatScroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.chatScroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.chatScroll.bottomAnchor constraintEqualToAnchor:self.composerContainer.topAnchor],

        [self.messagesStack.topAnchor constraintEqualToAnchor:self.chatScroll.contentLayoutGuide.topAnchor constant:16],
        [self.messagesStack.leadingAnchor constraintEqualToAnchor:self.chatScroll.frameLayoutGuide.leadingAnchor constant:14],
        [self.messagesStack.trailingAnchor constraintEqualToAnchor:self.chatScroll.frameLayoutGuide.trailingAnchor constant:-14],
        [self.messagesStack.bottomAnchor constraintEqualToAnchor:self.chatScroll.contentLayoutGuide.bottomAnchor constant:-18],
    ]];

    [self buildWelcomeHero];
}

- (void)buildWelcomeHero {
    self.welcomeHeroView = [[UIView alloc] init];
    UIStackView* st = [[UIStackView alloc] init];
    st.translatesAutoresizingMaskIntoConstraints = NO;
    st.axis = UILayoutConstraintAxisVertical;
    st.spacing = 10;
    [self.welcomeHeroView addSubview:st];

    [NSLayoutConstraint activateConstraints:@[
        [st.topAnchor constraintEqualToAnchor:self.welcomeHeroView.topAnchor constant:18],
        [st.leadingAnchor constraintEqualToAnchor:self.welcomeHeroView.leadingAnchor],
        [st.trailingAnchor constraintEqualToAnchor:self.welcomeHeroView.trailingAnchor],
        [st.bottomAnchor constraintEqualToAnchor:self.welcomeHeroView.bottomAnchor constant:-8],
    ]];

    UILabel* heroTitle = [[UILabel alloc] init];
    heroTitle.text = @"✦ Xin chào, tôi có thể làm gì trên iPhone của bạn?";
    heroTitle.textColor = [UIColor whiteColor];
    heroTitle.font = [UIFont systemFontOfSize:19 weight:UIFontWeightBold];
    heroTitle.numberOfLines = 0;
    [st addArrangedSubview:heroTitle];

    UILabel* heroSub = [[UILabel alloc] init];
    heroSub.text = @"Trợ lý Siri Tiếng Việt tức thì (0 chụp màn hình): nắm sẵn toàn bộ hệ thống & ứng dụng trên máy, điều khiển phần cứng (đèn pin, âm lượng, độ sáng, nhạc, Wi-Fi/Tiết kiệm pin), quét máy chuyên sâu và chỉnh file .md.";
    heroSub.textColor = AgyColor(148, 163, 184);
    heroSub.font = [UIFont systemFontOfSize:13.5];
    heroSub.numberOfLines = 0;
    [st addArrangedSubview:heroSub];

    NSArray<NSString*>* prompts = @[
        @"🎵 Mở YouTube và bật bài Nơi này có anh Sơn Tùng",
        @"🔦 Bật đèn pin, chỉnh âm lượng 70% và độ sáng màn hình 80%",
        @"🛡 Quét kiểm tra toàn bộ máy xem có dylib lạ, daemon ngầm hay cổng mở bất thường không",
        @"🧹 Dọn sạch bộ nhớ đệm và file rác chẩn đoán ngay",
        @"🎙 Thiết lập gọi trợ lý giọng nói Tiếng Việt thay cho Siri"
    ];

    for (NSString* p in prompts) {
        UIButton* card = [UIButton buttonWithType:UIButtonTypeSystem];
        [card setTitle:p forState:UIControlStateNormal];
        [card setTitleColor:AgyColor(226, 232, 240) forState:UIControlStateNormal];
        card.titleLabel.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightMedium];
        card.titleLabel.numberOfLines = 0;
        card.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
        card.contentEdgeInsets = UIEdgeInsetsMake(12, 14, 12, 14);
        card.backgroundColor = AgyColor(16, 22, 35);
        card.layer.cornerRadius = 12;
        card.layer.borderWidth = 1;
        card.layer.borderColor = AgyColor(30, 41, 59).CGColor;
        [card addTarget:self action:@selector(onStarterPromptTapped:) forControlEvents:UIControlEventTouchUpInside];
        [st addArrangedSubview:card];
    }

    [self.messagesStack addArrangedSubview:self.welcomeHeroView];
}

#pragma mark - Header & Navigation Actions

- (void)refreshHeaderState {
    AgentConfig cfg = MdConfigWorkspace::Instance().LoadSettings();
    NSString* modelText = @"⚠ Nhập Key";
    if (!cfg.apiKey.empty()) {
        std::string badge = cfg.model;
        if (badge.rfind("gemini-", 0) == 0 && badge.size() > 7) {
            badge = badge.substr(7);
        }
        modelText = ToNs(badge);
    }
    [self.modelPillBtn setTitle:modelText forState:UIControlStateNormal];
    [self.ttsToggleBtn setTitle:(cfg.voiceReplyEnabled ? @"🔊" : @"🔇") forState:UIControlStateNormal];
}

- (void)openMdStudio {
    [self.view endEditing:YES];
    AgyMdStudioViewController* studio = [[AgyMdStudioViewController alloc] init];
    UINavigationController* nav = [[UINavigationController alloc] initWithRootViewController:studio];
    nav.navigationBar.barStyle = UIBarStyleBlack;
    nav.navigationBar.tintColor = AgyColor(56, 189, 248);
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)openSettingsSheet {
    [self.view endEditing:YES];
    AgySettingsViewController* vc = [[AgySettingsViewController alloc] init];
    __weak __typeof__(self) weakSelf = self;
    vc.onConfigSaved = ^{
        [weakSelf refreshHeaderState];
    };
    UINavigationController* nav = [[UINavigationController alloc] initWithRootViewController:vc];
    nav.navigationBar.barStyle = UIBarStyleBlack;
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)toggleVoiceReply {
    AgentConfig cfg = MdConfigWorkspace::Instance().LoadSettings();
    cfg.voiceReplyEnabled = !cfg.voiceReplyEnabled;
    std::string err;
    MdConfigWorkspace::Instance().SaveSettings(cfg, err);
    if (!cfg.voiceReplyEnabled) {
        VoiceAndAudioEngine::Instance().StopSpeaking();
    }
    [self refreshHeaderState];
}

- (void)clearChatTapped {
    if (_agentRunning.load(std::memory_order_acquire)) {
        _abortFlag.store(true, std::memory_order_release);
    }
    VoiceAndAudioEngine::Instance().StopSpeaking();
    [self clearActiveQuote];
    _conversation.clear();
    for (UIView* sub in [self.messagesStack.arrangedSubviews copy]) {
        [self.messagesStack removeArrangedSubview:sub];
        [sub removeFromSuperview];
    }
    [self buildWelcomeHero];
}

- (void)onStarterPromptTapped:(UIButton*)sender {
    NSString* prompt = [sender titleForState:UIControlStateNormal];
    if (prompt.length > 2) {
        [self submitUserPrompt:prompt spokenInput:NO];
    }
}

#pragma mark - Keyboard & Input Handling

- (void)textViewDidChange:(UITextView*)textView {
    if (textView == self.inputTextView) {
        self.inputPlaceholder.hidden = (textView.text.length > 0);
    }
}

- (UIMenu*)textView:(UITextView*)textView
    editMenuForTextInRange:(NSRange)range
          suggestedActions:(NSArray<UIMenuElement*>*)suggestedActions API_AVAILABLE(ios(16.0)) {
    if ([textView isKindOfClass:[AgySelectableChatTextView class]] &&
        range.location != NSNotFound && range.length > 0 &&
        NSMaxRange(range) <= textView.text.length) {
        NSString* sel = [[textView.text substringWithRange:range]
            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (sel.length > 0) {
            AgySelectableChatTextView* chatTv = (AgySelectableChatTextView*)textView;
            UIAction* quoteAct = [UIAction actionWithTitle:@"❝ Quote"
                                                     image:nil
                                                identifier:nil
                                                   handler:^(__unused UIAction* action) {
                if (chatTv.onQuoteSelection) chatTv.onQuoteSelection(sel);
            }];
            UIAction* sideAct = [UIAction actionWithTitle:@"💬 Side Question"
                                                    image:nil
                                               identifier:nil
                                                  handler:^(__unused UIAction* action) {
                if (chatTv.onSideQuestionSelection) chatTv.onSideQuestionSelection(sel);
            }];
            NSMutableArray<UIMenuElement*>* merged = [NSMutableArray arrayWithObjects:quoteAct, sideAct, nil];
            if (suggestedActions != nil) {
                [merged addObjectsFromArray:suggestedActions];
            }
            return [UIMenu menuWithChildren:merged];
        }
    }
    return [UIMenu menuWithChildren:(suggestedActions ?: @[])];
}

- (void)onKeyboardFrameWillChange:(NSNotification*)note {
    NSDictionary* info = note.userInfo;
    CGRect endFrame = [info[UIKeyboardFrameEndUserInfoKey] CGRectValue];
    CGRect localEnd = [self.view convertRect:endFrame fromView:nil];
    NSTimeInterval dur = [info[UIKeyboardAnimationDurationUserInfoKey] doubleValue];

    CGFloat safeBottom = self.view.safeAreaInsets.bottom;
    CGFloat overlap = std::max<CGFloat>(0.0, self.view.bounds.size.height - localEnd.origin.y - safeBottom);
    self.composerBottomConstraint.constant = -overlap;

    [UIView animateWithDuration:(dur > 0 ? dur : 0.25) animations:^{
        [self.view layoutIfNeeded];
    }];
}

#pragma mark - Vietnamese Voice Input (Siri Replacement)

- (void)onMicTapped {
    if (VoiceAndAudioEngine::Instance().IsListening()) {
        VoiceAndAudioEngine::Instance().StopListening(true);
        self.micButton.backgroundColor = AgyColor(28, 37, 56);
        return;
    }
    [self triggerHandsFreeVoiceTurn];
}

- (void)triggerHandsFreeVoiceTurn {
    [self.view endEditing:YES];
    UIImpactFeedbackGenerator* gen = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
    [gen impactOccurred];

    self.micButton.backgroundColor = AgyColor(220, 38, 38);
    self.inputPlaceholder.hidden = YES;
    self.inputTextView.text = @"Đang nghe Tiếng Việt...";

    __weak __typeof__(self) weakSelf = self;
    VoiceAndAudioEngine::Instance().StartListeningVietnamese(
        [weakSelf](const std::string& partial) {
            __strong __typeof__(weakSelf) s = weakSelf;
            if (!s) return;
            s.inputTextView.text = ToNs(partial);
            s.inputPlaceholder.hidden = (s.inputTextView.text.length > 0);
        },
        [weakSelf](const std::string& finalText) {
            __strong __typeof__(weakSelf) s = weakSelf;
            if (!s) return;
            s.micButton.backgroundColor = AgyColor(28, 37, 56);
            NSString* nsFinal = [ToNs(finalText) stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            s.inputTextView.text = @"";
            s.inputPlaceholder.hidden = NO;
            if (nsFinal.length > 0) {
                [s submitUserPrompt:nsFinal spokenInput:YES];
            }
        },
        [weakSelf](const std::string& errText) {
            __strong __typeof__(weakSelf) s = weakSelf;
            if (!s) return;
            s.micButton.backgroundColor = AgyColor(28, 37, 56);
            s.inputTextView.text = @"";
            s.inputPlaceholder.hidden = NO;
            [s appendSystemNoticeBubble:ToNs("🎙 " + errText)];
        });
}

- (void)submitExternalQuery:(NSString*)query {
    if (query.length > 0) {
        [self submitUserPrompt:query spokenInput:YES];
    }
}

#pragma mark - Chat Bubbles & Multi-Tool Agent Execution

- (void)onSendOrStopTapped {
    if (_agentRunning.load(std::memory_order_acquire)) {
        _abortFlag.store(true, std::memory_order_release);
        HidInjector::Instance().ResetAll();
        return;
    }

    if (VoiceAndAudioEngine::Instance().IsListening()) {
        VoiceAndAudioEngine::Instance().StopListening(false);
        self.micButton.backgroundColor = AgyColor(28, 37, 56);
    }

    NSString* text = [self.inputTextView.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (text.length == 0) return;

    self.inputTextView.text = @"";
    self.inputPlaceholder.hidden = NO;
    [self.view endEditing:YES];
    [self submitUserPrompt:text spokenInput:NO];
}

- (void)setRunningUiState:(BOOL)running {
    if (running) {
        [self.sendStopButton setTitle:@"■" forState:UIControlStateNormal];
        [self.sendStopButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        self.sendStopButton.backgroundColor = AgyColor(220, 38, 38);
    } else {
        [self.sendStopButton setTitle:@"↑" forState:UIControlStateNormal];
        [self.sendStopButton setTitleColor:AgyColor(6, 18, 28) forState:UIControlStateNormal];
        self.sendStopButton.backgroundColor = AgyColor(56, 189, 248);
    }
}

- (void)scrollToBottomAnimated:(BOOL)animated {
    [self.view layoutIfNeeded];
    CGFloat offsetY = self.chatScroll.contentSize.height - self.chatScroll.bounds.size.height + self.chatScroll.contentInset.bottom;
    if (offsetY > 0) {
        [self.chatScroll setContentOffset:CGPointMake(0, offsetY) animated:animated];
    }
}

- (void)flashButtonCopied:(UIButton*)btn originalTitle:(NSString*)origTitle {
    [btn setTitle:@"✓ Đã chép" forState:UIControlStateNormal];
    [btn setTitleColor:AgyColor(52, 211, 153) forState:UIControlStateNormal];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1100 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        [btn setTitle:origTitle forState:UIControlStateNormal];
        [btn setTitleColor:AgyColor(148, 163, 184) forState:UIControlStateNormal];
    });
}

- (void)appendUserBubble:(NSString*)text quotedText:(NSString*)quotedText {
    if (self.welcomeHeroView != nil) {
        [self.messagesStack removeArrangedSubview:self.welcomeHeroView];
        [self.welcomeHeroView removeFromSuperview];
        self.welcomeHeroView = nil;
    }

    UIView* row = [[UIView alloc] init];

    UIView* bubble = [[UIView alloc] init];
    bubble.translatesAutoresizingMaskIntoConstraints = NO;
    bubble.backgroundColor = AgyColor(30, 41, 59);
    bubble.layer.cornerRadius = 16;
    [row addSubview:bubble];

    UIStackView* bStack = [[UIStackView alloc] init];
    bStack.translatesAutoresizingMaskIntoConstraints = NO;
    bStack.axis = UILayoutConstraintAxisVertical;
    bStack.spacing = 6;
    [bubble addSubview:bStack];

    if (quotedText.length > 0) {
        UIView* qBox = [[UIView alloc] init];
        qBox.backgroundColor = AgyColor(19, 28, 44);
        qBox.layer.cornerRadius = 8;
        qBox.layer.borderWidth = 1;
        qBox.layer.borderColor = AgyColor(45, 68, 102).CGColor;

        UILabel* qLbl = [[UILabel alloc] init];
        qLbl.translatesAutoresizingMaskIntoConstraints = NO;
        qLbl.text = [NSString stringWithFormat:@"❝ %@", quotedText];
        qLbl.textColor = AgyColor(186, 230, 253);
        qLbl.font = [UIFont systemFontOfSize:12.5];
        qLbl.numberOfLines = 3;
        [qBox addSubview:qLbl];

        [NSLayoutConstraint activateConstraints:@[
            [qLbl.topAnchor constraintEqualToAnchor:qBox.topAnchor constant:6],
            [qLbl.bottomAnchor constraintEqualToAnchor:qBox.bottomAnchor constant:-6],
            [qLbl.leadingAnchor constraintEqualToAnchor:qBox.leadingAnchor constant:9],
            [qLbl.trailingAnchor constraintEqualToAnchor:qBox.trailingAnchor constant:-9],
        ]];
        [bStack addArrangedSubview:qBox];
    }

    __weak __typeof__(self) weakSelf = self;
    AgySelectableChatTextView* tv = [[AgySelectableChatTextView alloc] init];
    tv.scrollEnabled = NO;
    tv.editable = NO;
    tv.selectable = YES;
    tv.delegate = self;
    tv.backgroundColor = [UIColor clearColor];
    tv.textColor = [UIColor whiteColor];
    tv.font = [UIFont systemFontOfSize:15];
    tv.textContainerInset = UIEdgeInsetsZero;
    tv.textContainer.lineFragmentPadding = 0;
    tv.text = text;
    tv.onQuoteSelection = ^(NSString* sel) {
        [weakSelf attachQuoteToComposer:sel];
    };
    tv.onSideQuestionSelection = ^(NSString* sel) {
        [weakSelf openSideQuestionWithSnippet:sel];
    };
    [bStack addArrangedSubview:tv];

    UIStackView* userActions = [[UIStackView alloc] init];
    userActions.translatesAutoresizingMaskIntoConstraints = NO;
    userActions.axis = UILayoutConstraintAxisHorizontal;
    userActions.spacing = 6;
    [row addSubview:userActions];

    NSString* promptCopy = [text copy];
    __weak AgySelectableChatTextView* weakTv = tv;

    AgyActionButton* copyBtn = [AgyActionButton buttonWithTitle:@"📋 Sao chép" handler:^(AgyActionButton* sender) {
        NSString* target = [weakTv selectedOrFullText];
        if (target.length == 0) target = promptCopy;
        [UIPasteboard generalPasteboard].string = target;
        [weakSelf flashButtonCopied:sender originalTitle:@"📋 Sao chép"];
    }];
    AgyActionButton* quoteBtn = [AgyActionButton buttonWithTitle:@"❝ Quote" handler:^(__unused AgyActionButton* sender) {
        NSString* target = [weakTv selectedOrFullText];
        [weakSelf attachQuoteToComposer:(target.length > 0 ? target : promptCopy)];
    }];
    AgyActionButton* reuseBtn = [AgyActionButton buttonWithTitle:@"✎ Sửa lại" handler:^(__unused AgyActionButton* sender) {
        __strong __typeof__(weakSelf) s = weakSelf;
        if (!s) return;
        s.inputTextView.text = promptCopy;
        s.inputPlaceholder.hidden = (promptCopy.length > 0);
        [s.inputTextView becomeFirstResponder];
    }];

    [userActions addArrangedSubview:copyBtn];
    [userActions addArrangedSubview:quoteBtn];
    [userActions addArrangedSubview:reuseBtn];

    [NSLayoutConstraint activateConstraints:@[
        [bubble.topAnchor constraintEqualToAnchor:row.topAnchor],
        [bubble.trailingAnchor constraintEqualToAnchor:row.trailingAnchor],
        [bubble.leadingAnchor constraintGreaterThanOrEqualToAnchor:row.leadingAnchor constant:44],

        [bStack.topAnchor constraintEqualToAnchor:bubble.topAnchor constant:10],
        [bStack.bottomAnchor constraintEqualToAnchor:bubble.bottomAnchor constant:-10],
        [bStack.leadingAnchor constraintEqualToAnchor:bubble.leadingAnchor constant:14],
        [bStack.trailingAnchor constraintEqualToAnchor:bubble.trailingAnchor constant:-14],

        [userActions.topAnchor constraintEqualToAnchor:bubble.bottomAnchor constant:5],
        [userActions.trailingAnchor constraintEqualToAnchor:row.trailingAnchor],
        [userActions.bottomAnchor constraintEqualToAnchor:row.bottomAnchor],
    ]];

    [self.messagesStack addArrangedSubview:row];
    [self scrollToBottomAnimated:YES];
}

- (void)appendSystemNoticeBubble:(NSString*)text {
    UILabel* l = [[UILabel alloc] init];
    l.text = text;
    l.textColor = AgyColor(248, 113, 113);
    l.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    l.numberOfLines = 0;
    [self.messagesStack addArrangedSubview:l];
    [self scrollToBottomAnimated:YES];
}

- (AgyAssistantCardRefs*)appendAssistantCard {
    AgyAssistantCardRefs* refs = [[AgyAssistantCardRefs alloc] init];

    UIView* card = [[UIView alloc] init];
    card.backgroundColor = AgyColor(15, 20, 31);
    card.layer.cornerRadius = 16;
    card.layer.borderWidth = 1;
    card.layer.borderColor = AgyColor(28, 38, 58).CGColor;

    UIStackView* inner = [[UIStackView alloc] init];
    inner.translatesAutoresizingMaskIntoConstraints = NO;
    inner.axis = UILayoutConstraintAxisVertical;
    inner.spacing = 8;
    [card addSubview:inner];

    [NSLayoutConstraint activateConstraints:@[
        [inner.topAnchor constraintEqualToAnchor:card.topAnchor constant:12],
        [inner.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-12],
        [inner.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:13],
        [inner.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-13],
    ]];

    UILabel* head = [[UILabel alloc] init];
    head.text = @"✦ Antigravity";
    head.textColor = AgyColor(56, 189, 248);
    head.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightBold];
    [inner addArrangedSubview:head];

    UIStackView* stepsStack = [[UIStackView alloc] init];
    stepsStack.axis = UILayoutConstraintAxisVertical;
    stepsStack.spacing = 5;
    stepsStack.hidden = YES;
    [inner addArrangedSubview:stepsStack];

    UIImageView* imgView = [[UIImageView alloc] init];
    imgView.contentMode = UIViewContentModeScaleAspectFit;
    imgView.layer.cornerRadius = 10;
    imgView.layer.masksToBounds = YES;
    imgView.hidden = YES;
    [imgView.heightAnchor constraintEqualToConstant:190].active = YES;
    [inner addArrangedSubview:imgView];

    __weak __typeof__(self) weakSelf = self;
    AgySelectableChatTextView* tv = [[AgySelectableChatTextView alloc] init];
    tv.scrollEnabled = NO;
    tv.editable = NO;
    tv.selectable = YES;
    tv.delegate = self;
    tv.backgroundColor = [UIColor clearColor];
    tv.textColor = AgyColor(226, 232, 240);
    tv.font = [UIFont systemFontOfSize:15 weight:UIFontWeightRegular];
    tv.textContainerInset = UIEdgeInsetsZero;
    tv.textContainer.lineFragmentPadding = 0;
    tv.text = @"Đang suy nghĩ...";
    tv.onQuoteSelection = ^(NSString* sel) {
        [weakSelf attachQuoteToComposer:sel];
    };
    tv.onSideQuestionSelection = ^(NSString* sel) {
        [weakSelf openSideQuestionWithSnippet:sel];
    };
    [inner addArrangedSubview:tv];

    UIView* actionsWrap = [[UIView alloc] init];
    actionsWrap.hidden = YES;

    UIStackView* actRow = [[UIStackView alloc] init];
    actRow.translatesAutoresizingMaskIntoConstraints = NO;
    actRow.axis = UILayoutConstraintAxisHorizontal;
    actRow.spacing = 6;
    [actionsWrap addSubview:actRow];

    __weak AgySelectableChatTextView* weakTv = tv;
    AgyActionButton* copyReplyBtn = [AgyActionButton buttonWithTitle:@"📋 Sao chép" handler:^(AgyActionButton* sender) {
        NSString* target = [weakTv selectedOrFullText];
        if (target.length > 0) {
            [UIPasteboard generalPasteboard].string = target;
            [weakSelf flashButtonCopied:sender originalTitle:@"📋 Sao chép"];
        }
    }];
    AgyActionButton* quoteReplyBtn = [AgyActionButton buttonWithTitle:@"❝ Quote" handler:^(__unused AgyActionButton* sender) {
        NSString* target = [weakTv selectedOrFullText];
        if (target.length > 0) [weakSelf attachQuoteToComposer:target];
    }];
    AgyActionButton* sideQBtn = [AgyActionButton buttonWithTitle:@"💬 Side Question" handler:^(__unused AgyActionButton* sender) {
        NSString* target = [weakTv selectedOrFullText];
        [weakSelf openSideQuestionWithSnippet:target];
    }];

    [actRow addArrangedSubview:copyReplyBtn];
    [actRow addArrangedSubview:quoteReplyBtn];
    [actRow addArrangedSubview:sideQBtn];

    [NSLayoutConstraint activateConstraints:@[
        [actRow.topAnchor constraintEqualToAnchor:actionsWrap.topAnchor constant:2],
        [actRow.bottomAnchor constraintEqualToAnchor:actionsWrap.bottomAnchor],
        [actRow.leadingAnchor constraintEqualToAnchor:actionsWrap.leadingAnchor],
        [actRow.trailingAnchor constraintLessThanOrEqualToAnchor:actionsWrap.trailingAnchor],
    ]];
    [inner addArrangedSubview:actionsWrap];

    [self.messagesStack addArrangedSubview:card];
    [self scrollToBottomAnimated:YES];

    refs.cardView = card;
    refs.stepsStack = stepsStack;
    refs.previewImageView = imgView;
    refs.replyTextView = tv;
    refs.actionsRow = actionsWrap;
    return refs;
}

- (void)addToolPill:(NSString*)text toCard:(AgyAssistantCardRefs*)refs {
    refs.stepsStack.hidden = NO;
    UIView* pill = [[UIView alloc] init];
    pill.backgroundColor = AgyColor(22, 30, 48);
    pill.layer.cornerRadius = 8;

    UILabel* l = [[UILabel alloc] init];
    l.translatesAutoresizingMaskIntoConstraints = NO;
    l.text = text;
    l.textColor = AgyColor(167, 243, 208);
    l.font = [UIFont monospacedSystemFontOfSize:11.5 weight:UIFontWeightMedium];
    l.numberOfLines = 2;
    [pill addSubview:l];

    [NSLayoutConstraint activateConstraints:@[
        [l.topAnchor constraintEqualToAnchor:pill.topAnchor constant:6],
        [l.bottomAnchor constraintEqualToAnchor:pill.bottomAnchor constant:-6],
        [l.leadingAnchor constraintEqualToAnchor:pill.leadingAnchor constant:9],
        [l.trailingAnchor constraintEqualToAnchor:pill.trailingAnchor constant:-9],
    ]];

    [refs.stepsStack addArrangedSubview:pill];
    [self scrollToBottomAnimated:YES];
}

- (void)submitUserPrompt:(NSString*)userNs spokenInput:(BOOL)spokenInput {
    AgentConfig cfg = MdConfigWorkspace::Instance().LoadSettings();
    if (cfg.apiKey.empty()) {
        [self openSettingsSheet];
        return;
    }

    if (_agentRunning.exchange(true, std::memory_order_acq_rel)) {
        return;
    }
    if (_agentThread.joinable()) {
        _agentThread.join();
    }

    VoiceAndAudioEngine::Instance().StopSpeaking();
    VoiceAndAudioEngine::Instance().StartBackgroundKeepAlive();

    NSString* attachedQuote = [self.activeQuotedText copy];
    [self clearActiveQuote];

    [self appendUserBubble:userNs quotedText:attachedQuote];
    AgyAssistantCardRefs* cardRefs = [self appendAssistantCard];
    [self setRunningUiState:YES];

    std::string userMsg = ToStd(userNs);
    if (attachedQuote.length > 0) {
        userMsg = "[Trích dẫn @[Quote]]:\n\"\"\"\n" + ToStd(attachedQuote) + "\n\"\"\"\n\n" + userMsg;
    }
    std::vector<ChatTurnMessage> historySnapshot = _conversation;
    CustomMdContext mdCtx = MdConfigWorkspace::Instance().BuildActivePromptContext();
    _abortFlag.store(false, std::memory_order_release);

    bool hasAttachedQuote = (attachedQuote.length > 0);
    __weak __typeof__(self) weakSelf = self;
    _agentThread = std::thread([self, weakSelf, cfg, mdCtx, historySnapshot, userMsg, hasAttachedQuote, cardRefs, spokenInput]() {
        struct TurnCleanup {
            AgyChatViewController* owner;
            ~TurnCleanup() {
                HidInjector::Instance().ResetAll();
                VoiceAndAudioEngine::Instance().StopBackgroundKeepAlive();
                owner->_agentRunning.store(false, std::memory_order_release);
            }
        } cleanup{self};

        std::string finalAnswer;

        // 0. Zero-Latency Local Vietnamese Siri Reflex (< 20ms, zero network wait, zero screenshots!)
        if (!hasAttachedQuote) {
            std::string reflexPill, reflexReply;
            if (SystemToolsExecutor::TryInstantLocalSiriReflex(userMsg, cfg, self->_abortFlag, reflexPill, reflexReply)) {
                NSString* nsPill = ToNs("⚡ " + reflexPill);
                dispatch_async(dispatch_get_main_queue(), ^{
                    __strong __typeof__(weakSelf) s = weakSelf;
                    if (s) [s addToolPill:nsPill toCard:cardRefs];
                });
                finalAnswer = std::move(reflexReply);
            }
        }

        CustomMdContext liveMdCtx = mdCtx;
        if (finalAnswer.empty()) {
            liveMdCtx.liveSystemSnapshot = SystemToolsExecutor::BuildLiveSystemSnapshot();
        }
        const std::string sysPrompt = finalAnswer.empty() ? BuildChatAgentSystemPrompt(liveMdCtx) : "";
        std::vector<ToolObservation> observations;
        std::vector<std::string> fingerprints;
        std::string latestJpegB64;
        AgentConfig activeCfg = cfg;
        std::vector<std::string> candidateKeys = SplitApiKeys(cfg.apiKey);
        std::vector<std::string> candidateModels = BuildModelFallbackChain(cfg);
        size_t activeKeyIdx = 0;
        size_t activeModelIdx = 0;
        bool announcedFallback = false;

        for (int step = 1; finalAnswer.empty() && step <= activeCfg.maxSteps; ++step) {
            if (self->_abortFlag.load(std::memory_order_acquire)) {
                finalAnswer = "⏹ Đã dừng thực thi theo yêu cầu của bạn.";
                break;
            }

            bool stuck = IsRepeatedStuckLoop(fingerprints, 3);
            std::string stepPrompt = BuildAgentStepPrompt(
                historySnapshot,
                userMsg,
                observations,
                step,
                activeCfg.maxSteps,
                stuck);

            HttpResult httpRes;
            std::string modelText, extractErr;
            AgentTurnDecision decision;
            std::string parseErr;
            bool turnParsedOk = false;

            while (activeModelIdx < candidateModels.size()) {
                activeCfg.model = candidateModels[activeModelIdx];
                activeCfg.apiKey = candidateKeys[activeKeyIdx];

                std::string url = (activeCfg.provider == ProviderKind::OpenAICompat)
                                      ? BuildOpenAIEndpointUrl(activeCfg)
                                      : BuildGeminiEndpointUrl(activeCfg);
                std::string bearer = (activeCfg.provider == ProviderKind::OpenAICompat) ? activeCfg.apiKey : "";
                std::string reqBody = (activeCfg.provider == ProviderKind::OpenAICompat)
                                          ? BuildOpenAIRequestJson(activeCfg, sysPrompt, stepPrompt, latestJpegB64)
                                          : BuildGeminiRequestJson(activeCfg, sysPrompt, stepPrompt, latestJpegB64);

                bool quotaExhaustedOnCurrent = false;
                modelText.clear();
                extractErr.clear();

                for (int genTry = 0; genTry < 2; ++genTry) {
                    httpRes = CallLlmHttp(url, bearer, reqBody, self->_abortFlag);
                    if (self->_abortFlag.load(std::memory_order_acquire)) break;
                    if (IsQuotaOrRateLimitFailure(httpRes.statusCode, httpRes.body)) {
                        quotaExhaustedOnCurrent = true;
                        break;
                    }
                    if (!httpRes.error.empty() && httpRes.body.empty()) break;
                    if (!ExtractLlmTextFromProviderResponse(activeCfg.provider, httpRes.body, modelText, extractErr)) {
                        if (IsQuotaOrRateLimitFailure(httpRes.statusCode, extractErr)) {
                            quotaExhaustedOnCurrent = true;
                        }
                        break;
                    }
                    if (ParseAgentTurnDecision(modelText, decision, parseErr)) {
                        turnParsedOk = true;
                        break;
                    }
                }

                if (self->_abortFlag.load(std::memory_order_acquire) || turnParsedOk) break;

                if (quotaExhaustedOnCurrent) {
                    if (activeKeyIdx + 1 < candidateKeys.size()) {
                        ++activeKeyIdx;
                        continue;
                    }
                    if (activeModelIdx + 1 < candidateModels.size()) {
                        activeKeyIdx = 0;
                        ++activeModelIdx;
                        std::string nextModel = candidateModels[activeModelIdx];
                        if (!announcedFallback) {
                            announcedFallback = true;
                            NSString* fbPill = ToNs("⚡ Hết 20 lượt miễn phí/ngày của " + cfg.model +
                                                    " → tự chuyển sang " + nextModel);
                            dispatch_async(dispatch_get_main_queue(), ^{
                                __strong __typeof__(weakSelf) s = weakSelf;
                                if (s) [s addToolPill:fbPill toCard:cardRefs];
                            });
                        }
                        continue;
                    }
                }
                break;
            }
            latestJpegB64.clear(); // Only attach screenshot to the immediate turn following its capture

            if (self->_abortFlag.load(std::memory_order_acquire)) {
                finalAnswer = "⏹ Đã dừng thực thi.";
                break;
            }

            if (!httpRes.error.empty() && httpRes.body.empty()) {
                finalAnswer = "⚠️ Lỗi kết nối mạng: " + httpRes.error;
                break;
            }

            if (!extractErr.empty() && !turnParsedOk && modelText.empty()) {
                finalAnswer = "⚠️ " + extractErr;
                break;
            }

            if (!turnParsedOk) {
                observations.push_back(ToolObservation{step, "format_error", "", "JSON không hợp lệ: " + parseErr, ""});
                continue;
            }

            if (decision.isFinalReply) {
                finalAnswer = decision.replyText;
                break;
            }

            bool allActionsOk = true;
            for (const auto& actionItem : decision.batchActions) {
                if (self->_abortFlag.load(std::memory_order_acquire)) break;

                std::string argsStr = SerializeJson(actionItem.toolArgs);
                fingerprints.push_back(actionItem.toolName + ":" + argsStr);

                std::string lbl = actionItem.statusLabel.empty() ? decision.statusLabel : actionItem.statusLabel;
                NSString* pillText = ToNs("⚡ " + lbl + "  [" + actionItem.toolName + "]");
                dispatch_async(dispatch_get_main_queue(), ^{
                    __strong __typeof__(weakSelf) s = weakSelf;
                    if (s) {
                        [s addToolPill:pillText toCard:cardRefs];
                        cardRefs.replyTextView.text = @"Đang thực thi trực tiếp...";
                    }
                });

                ToolExecutionOutput toolOut = SystemToolsExecutor::ExecuteTool(
                    actionItem.toolName,
                    actionItem.toolArgs,
                    activeCfg,
                    self->_abortFlag);

                if (toolOut.resultJsonOrText.find("\"ok\":false") != std::string::npos) {
                    allActionsOk = false;
                }

                if (!toolOut.attachedBase64Jpeg.empty()) {
                    latestJpegB64 = toolOut.attachedBase64Jpeg;
                }
                if (toolOut.attachedJpegData != nil) {
                    UIImage* snapImg = [UIImage imageWithData:toolOut.attachedJpegData];
                    if (snapImg != nil) {
                        dispatch_async(dispatch_get_main_queue(), ^{
                            cardRefs.previewImageView.image = snapImg;
                            cardRefs.previewImageView.hidden = NO;
                        });
                    }
                }

                observations.push_back(ToolObservation{
                    step,
                    actionItem.toolName,
                    argsStr,
                    toolOut.resultJsonOrText,
                    ""
                });
            }

            // Single-trip Siri Instant Exec: finish immediately with reply without a 2nd LLM network wait!
            if (decision.finishAfterActions && allActionsOk && !decision.replyText.empty()) {
                finalAnswer = decision.replyText;
                break;
            }
        }

        if (finalAnswer.empty()) {
            finalAnswer = "Đã thực hiện tối đa số bước cho phép (" + std::to_string(cfg.maxSteps) + " bước).";
        }

        NSString* nsFinal = ToNs(finalAnswer);
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong __typeof__(weakSelf) s = weakSelf;
            if (!s) return;
            cardRefs.replyTextView.text = nsFinal;
            cardRefs.actionsRow.hidden = NO;
            [s setRunningUiState:NO];
            [s refreshHeaderState];
            [s scrollToBottomAnimated:YES];

            s->_conversation.push_back(ChatTurnMessage{"user", userMsg});
            s->_conversation.push_back(ChatTurnMessage{"assistant", finalAnswer});
            while (s->_conversation.size() > 20) {
                s->_conversation.erase(s->_conversation.begin());
            }

            if (cfg.voiceReplyEnabled || spokenInput) {
                VoiceAndAudioEngine::Instance().SpeakVietnamese(finalAnswer);
            }
        });
    });
}

@end

// ============================================================================
// 5. AppDelegate with URL Scheme Deep-Linking (agy://voice & agy://ask?q=...)
// ============================================================================
@interface AutoAgentAppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow* window;
@property (nonatomic, strong) AgyChatViewController* chatController;
@end

@implementation AutoAgentAppDelegate

- (BOOL)application:(UIApplication*)application didFinishLaunchingWithOptions:(NSDictionary*)launchOptions {
    (void)application;
    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    self.chatController = [[AgyChatViewController alloc] init];
    self.window.rootViewController = self.chatController;
    [self.window makeKeyAndVisible];

    NSURL* launchUrl = launchOptions[UIApplicationLaunchOptionsURLKey];
    if (launchUrl != nil) {
        [self handleIncomingUrl:launchUrl];
    }
    return YES;
}

- (BOOL)application:(UIApplication*)app openURL:(NSURL*)url options:(NSDictionary<UIApplicationOpenURLOptionsKey,id>*)options {
    (void)app;
    (void)options;
    return [self handleIncomingUrl:url];
}

- (BOOL)handleIncomingUrl:(NSURL*)url {
    if (url == nil) return NO;
    NSString* host = [url.host lowercaseString] ?: @"";
    if ([host isEqualToString:@"voice"]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            [self.chatController triggerHandsFreeVoiceTurn];
        });
        return YES;
    }
    if ([host isEqualToString:@"ask"]) {
        NSURLComponents* comps = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
        for (NSURLQueryItem* item in comps.queryItems) {
            if ([item.name isEqualToString:@"q"] && item.value.length > 0) {
                NSString* q = item.value;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                    [self.chatController submitExternalQuery:q];
                });
                return YES;
            }
        }
    }
    return NO;
}

@end

int main(int argc, char* argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([AutoAgentAppDelegate class]));
    }
}
