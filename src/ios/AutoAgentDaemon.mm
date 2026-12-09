#import "core/AgentProtocol.hpp"
#import "ios/AppLauncher.hpp"
#import "ios/HidInjector.hpp"
#import "ios/ScreenCapture.hpp"
#import "ios/SpiDynamic.hpp"

#import <Foundation/Foundation.h>

#include <arpa/inet.h>
#include <atomic>
#include <chrono>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <deque>
#include <fcntl.h>
#include <mutex>
#include <netinet/in.h>
#include <sstream>
#include <string>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <thread>
#include <unistd.h>
#include <vector>

namespace {

using namespace autoagent::core;
using namespace autoagent::ios;

constexpr uint16_t kDaemonPort = 18661;
constexpr const char* kLockFilePath = "/var/mobile/Library/Caches/com.vxnqr.autoagentd.pid";
constexpr const char* kConfigFilePath = "/var/mobile/Library/Preferences/com.vxnqr.autoagent.json";
constexpr uid_t kMobileUid = 501;
constexpr gid_t kMobileGid = 501;

struct DaemonState {
    std::mutex mutex;
    AgentConfig config;
    std::string runState = "idle"; // idle | running | done | failed | stopped
    std::string activeGoal;
    std::string lastResult;
    int currentStep = 0;
    int maxSteps = 25;
    std::deque<std::string> logs;
    bool jetsamImmune = false;

    std::atomic<bool> taskRunning{false};
    std::atomic<bool> abortFlag{false};
    std::atomic<bool> daemonShuttingDown{false};
    std::thread workerThread;

    std::atomic<uint64_t> telegramConfigEpoch{0};
    std::atomic<bool> telegramPollerActive{false};
};

DaemonState& State() {
    static DaemonState s;
    return s;
}

std::string NowTimeHHMMSS() {
    std::time_t t = std::time(nullptr);
    struct tm tmBuf {};
    localtime_r(&t, &tmBuf);
    char buf[16];
    std::snprintf(buf, sizeof(buf), "%02d:%02d:%02d", tmBuf.tm_hour, tmBuf.tm_min, tmBuf.tm_sec);
    return buf;
}

void AppendLog(const std::string& msg) {
    DaemonState& st = State();
    std::lock_guard<std::mutex> lk(st.mutex);
    std::string line = "[" + NowTimeHHMMSS() + "] " + msg;
    st.logs.push_back(std::move(line));
    while (st.logs.size() > 100) {
        st.logs.pop_front();
    }
}

void CancellableSleepMs(int totalMs, const std::atomic<bool>& cancelFlag) {
    int elapsed = 0;
    while (elapsed < totalMs && !cancelFlag.load(std::memory_order_acquire) &&
           !State().daemonShuttingDown.load(std::memory_order_acquire)) {
        int slice = std::min(50, totalMs - elapsed);
        struct timespec ts {};
        ts.tv_sec = slice / 1000;
        ts.tv_nsec = static_cast<long>(slice % 1000) * 1000000L;
        nanosleep(&ts, nullptr);
        elapsed += slice;
    }
}

bool LoadConfigFromDisk(AgentConfig& outCfg) {
    @autoreleasepool {
        NSString* path = [NSString stringWithUTF8String:kConfigFilePath];
        NSData* data = [NSData dataWithContentsOfFile:path];
        if (data == nil || data.length == 0) {
            return false;
        }
        std::string raw(static_cast<const char*>(data.bytes), data.length);
        JsonValue obj;
        std::string err;
        if (!ParseJson(raw, obj, err) || obj.type != JsonType::Object) {
            return false;
        }
        outCfg = AgentConfig::FromJson(obj, outCfg);
        return true;
    }
}

bool SaveConfigToDisk(const AgentConfig& cfg) {
    @autoreleasepool {
        std::string serialized = SerializeJson(cfg.ToJson(false));
        std::string tmpPath = std::string(kConfigFilePath) + ".tmp";
        int fd = open(tmpPath.c_str(), O_WRONLY | O_CREAT | O_TRUNC, 0600);
        if (fd < 0) {
            return false;
        }
        ssize_t written = write(fd, serialized.data(), serialized.size());
        close(fd);
        if (written != static_cast<ssize_t>(serialized.size())) {
            unlink(tmpPath.c_str());
            return false;
        }
        chmod(tmpPath.c_str(), 0600);
        return rename(tmpPath.c_str(), kConfigFilePath) == 0;
    }
}

struct HttpResponseData {
    int statusCode = 0;
    std::string body;
    std::string error;
};

HttpResponseData PerformHttpRequest(
    const std::string& urlStr,
    const std::string& method,
    const std::string& contentType,
    const std::string& bearerToken,
    NSData* bodyData,
    double timeoutSec,
    const std::atomic<bool>* cancelFlag) {
    HttpResponseData res;
    @autoreleasepool {
        NSString* urlNs = [NSString stringWithUTF8String:urlStr.c_str()];
        NSURL* url = urlNs ? [NSURL URLWithString:urlNs] : nil;
        if (url == nil) {
            res.error = "URL không hợp lệ";
            return res;
        }

        NSMutableURLRequest* req = [NSMutableURLRequest requestWithURL:url
                                                           cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                       timeoutInterval:timeoutSec];
        req.HTTPMethod = [NSString stringWithUTF8String:method.c_str()];
        if (!contentType.empty()) {
            [req setValue:[NSString stringWithUTF8String:contentType.c_str()] forHTTPHeaderField:@"Content-Type"];
        }
        if (!bearerToken.empty()) {
            NSString* auth = [NSString stringWithFormat:@"Bearer %s", bearerToken.c_str()];
            [req setValue:auth forHTTPHeaderField:@"Authorization"];
        }
        if (bodyData != nil) {
            req.HTTPBody = bodyData;
        }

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
            dispatch_time_t waitSlice = dispatch_time(DISPATCH_TIME_NOW, 150 * NSEC_PER_MSEC);
            if (dispatch_semaphore_wait(sem, waitSlice) == 0) {
                break;
            }
            if ((cancelFlag && cancelFlag->load(std::memory_order_acquire)) ||
                State().daemonShuttingDown.load(std::memory_order_acquire)) {
                [task cancel];
                dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC));
                res.error = "Đã hủy yêu cầu mạng";
                return res;
            }
        }

        if (httpResp != nil) {
            res.statusCode = static_cast<int>(httpResp.statusCode);
        }
        if (respData != nil && respData.length > 0) {
            res.body.assign(static_cast<const char*>(respData.bytes), respData.length);
        }
        if (respErr != nil && res.body.empty()) {
            const char* desc = [[respErr localizedDescription] UTF8String];
            res.error = desc ? std::string(desc) : "Lỗi kết nối mạng";
        }
    }
    return res;
}

void TelegramSendMessage(const std::string& token, const std::string& chatId, const std::string& text) {
    if (token.empty() || chatId.empty() || text.empty()) return;
    @autoreleasepool {
        JsonValue payload = JsonValue::MakeObject();
        payload.Set("chat_id", JsonValue::MakeString(chatId));
        payload.Set("text", JsonValue::MakeString(text));
        std::string jsonStr = SerializeJson(payload);
        NSData* body = [NSData dataWithBytes:jsonStr.data() length:jsonStr.size()];
        std::string url = "https://api.telegram.org/bot" + token + "/sendMessage";
        PerformHttpRequest(url, "POST", "application/json", "", body, 15.0, nullptr);
    }
}

void TelegramSendPhoto(const std::string& token, const std::string& chatId, NSData* jpegData, const std::string& caption) {
    if (token.empty() || chatId.empty() || jpegData == nil || jpegData.length == 0) return;
    @autoreleasepool {
        NSString* boundary = @"----AutoAgentBoundary7MA4YWxkTrZu0gW";
        NSMutableData* body = [NSMutableData dataWithCapacity:jpegData.length + 1024];

        auto appendStr = ^(NSString* s) {
            NSData* d = [s dataUsingEncoding:NSUTF8StringEncoding];
            if (d) [body appendData:d];
        };

        appendStr([NSString stringWithFormat:@"--%@\r\n", boundary]);
        appendStr(@"Content-Disposition: form-data; name=\"chat_id\"\r\n\r\n");
        appendStr([NSString stringWithFormat:@"%s\r\n", chatId.c_str()]);

        if (!caption.empty()) {
            NSString* capNs = [NSString stringWithUTF8String:caption.c_str()];
            if (capNs) {
                appendStr([NSString stringWithFormat:@"--%@\r\n", boundary]);
                appendStr(@"Content-Disposition: form-data; name=\"caption\"\r\n\r\n");
                appendStr([NSString stringWithFormat:@"%@\r\n", capNs]);
            }
        }

        appendStr([NSString stringWithFormat:@"--%@\r\n", boundary]);
        appendStr(@"Content-Disposition: form-data; name=\"photo\"; filename=\"screen.jpg\"\r\n");
        appendStr(@"Content-Type: image/jpeg\r\n\r\n");
        [body appendData:jpegData];
        appendStr([NSString stringWithFormat:@"\r\n--%@--\r\n", boundary]);

        std::string contentType = "multipart/form-data; boundary=" + std::string([boundary UTF8String]);
        std::string url = "https://api.telegram.org/bot" + token + "/sendPhoto";
        PerformHttpRequest(url, "POST", contentType, "", body, 25.0, nullptr);
    }
}

bool StartAgentTaskAsync(const std::string& goal, bool minimizeFirst, bool notifyTelegram, std::string& outErr);

void RunAgentLoop(std::string goal, bool minimizeFirst, bool notifyTelegram) {
    struct CleanupGuard {
        ~CleanupGuard() {
            HidInjector::Instance().ResetAll();
            State().taskRunning.store(false, std::memory_order_release);
        }
    } guard;

    AgentConfig cfg;
    {
        std::lock_guard<std::mutex> lk(State().mutex);
        cfg = State().config;
    }

    if (cfg.apiKey.empty()) {
        std::lock_guard<std::mutex> lk(State().mutex);
        State().runState = "failed";
        State().lastResult = "Chưa nhập API Key trong mục Cấu hình";
        AppendLog("Lỗi: Chưa cấu hình API Key.");
        return;
    }

    AppendLog("Bắt đầu nhiệm vụ: " + goal);
    HidInjector::Instance().WakeAndUnlockScreen();

    if (minimizeFirst) {
        CancellableSleepMs(550, State().abortFlag);
        if (!State().abortFlag.load(std::memory_order_acquire)) {
            HidInjector::Instance().PressHomeButton();
            AppendLog("Đã thu nhỏ về màn hình chính để bắt đầu điều khiển.");
            CancellableSleepMs(750, State().abortFlag);
        }
    }

    const std::string appCatalog = AppLauncher::BuildCompactCatalogText(85);
    const std::string systemPrompt = BuildSystemPrompt(appCatalog);

    std::vector<StepRecord> history;
    std::vector<std::string> fingerprints;
    NSData* lastScreenshotData = nil;

    for (int step = 1; step <= cfg.maxSteps; ++step) {
        if (State().abortFlag.load(std::memory_order_acquire) ||
            State().daemonShuttingDown.load(std::memory_order_acquire)) {
            {
                std::lock_guard<std::mutex> lk(State().mutex);
                State().runState = "stopped";
                State().lastResult = "Đã dừng theo yêu cầu người dùng";
            }
            AppendLog("Đã dừng nhiệm vụ tại bước " + std::to_string(step));
            if (notifyTelegram) {
                TelegramSendMessage(cfg.telegramBotToken, cfg.telegramChatId, "⏹ Đã dừng Agent.");
            }
            return;
        }

        {
            std::lock_guard<std::mutex> lk(State().mutex);
            State().currentStep = step;
        }

        ScreenFrame frame;
        std::string capErr;
        if (!ScreenCapturerEngine::Instance().CaptureJpegFrame(cfg.captureScale, cfg.jpegQuality, frame, capErr)) {
            {
                std::lock_guard<std::mutex> lk(State().mutex);
                State().runState = "failed";
                State().lastResult = "Lỗi chụp màn hình: " + capErr;
            }
            AppendLog("Lỗi chụp màn hình: " + capErr);
            if (notifyTelegram) {
                TelegramSendMessage(cfg.telegramBotToken, cfg.telegramChatId, "❌ Lỗi chụp màn hình: " + capErr);
            }
            return;
        }
        lastScreenshotData = frame.jpegData;

        bool stuckWarn = IsRepeatedStuckLoop(fingerprints, 3);
        std::string userPrompt = BuildUserTurnPrompt(
            goal,
            step,
            cfg.maxSteps,
            frame.physicalWidthPx,
            frame.physicalHeightPx,
            history,
            stuckWarn);

        std::string reqBody;
        std::string endpointUrl;
        std::string bearer;
        if (cfg.provider == ProviderKind::OpenAICompat) {
            endpointUrl = BuildOpenAIEndpointUrl(cfg);
            reqBody = BuildOpenAIRequestJson(cfg, systemPrompt, userPrompt, frame.base64Jpeg);
            bearer = cfg.apiKey;
        } else {
            endpointUrl = BuildGeminiEndpointUrl(cfg);
            reqBody = BuildGeminiRequestJson(cfg, systemPrompt, userPrompt, frame.base64Jpeg);
        }

        NSData* reqData = [NSData dataWithBytes:reqBody.data() length:reqBody.size()];
        HttpResponseData httpRes = PerformHttpRequest(
            endpointUrl,
            "POST",
            "application/json",
            bearer,
            reqData,
            45.0,
            &State().abortFlag);

        if (State().abortFlag.load(std::memory_order_acquire)) {
            continue; // Loop header handles clean stop transition
        }

        if (!httpRes.error.empty() && httpRes.body.empty()) {
            {
                std::lock_guard<std::mutex> lk(State().mutex);
                State().runState = "failed";
                State().lastResult = "Lỗi mạng LLM: " + httpRes.error;
            }
            AppendLog("Lỗi gọi API: " + httpRes.error);
            if (notifyTelegram) {
                TelegramSendMessage(cfg.telegramBotToken, cfg.telegramChatId, "❌ Lỗi gọi LLM API: " + httpRes.error);
            }
            return;
        }

        std::string modelText;
        std::string extractErr;
        if (!ExtractLlmTextFromProviderResponse(cfg.provider, httpRes.body, modelText, extractErr)) {
            {
                std::lock_guard<std::mutex> lk(State().mutex);
                State().runState = "failed";
                State().lastResult = extractErr;
            }
            AppendLog(extractErr);
            if (notifyTelegram) {
                TelegramSendMessage(cfg.telegramBotToken, cfg.telegramChatId, "❌ " + extractErr);
            }
            return;
        }

        AgentAction act;
        std::string parseErr;
        if (!ParseActionJson(modelText, act, parseErr)) {
            AppendLog("[Bước " + std::to_string(step) + "] Model trả JSON lỗi (" + parseErr + "), thử bước kế.");
            history.push_back(StepRecord{step, "invalid_json", "", "Lỗi định dạng JSON: " + parseErr});
            CancellableSleepMs(400, State().abortFlag);
            continue;
        }

        fingerprints.push_back(act.Fingerprint());

        std::ostringstream stepDesc;
        stepDesc << act.ActionName();
        if (act.type == ActionType::Tap || act.type == ActionType::DoubleTap || act.type == ActionType::LongPress) {
            stepDesc << "(" << static_cast<int>(act.start.norm1000X) << "," << static_cast<int>(act.start.norm1000Y) << ")";
        } else if (act.type == ActionType::Swipe) {
            stepDesc << "(" << static_cast<int>(act.start.norm1000X) << "," << static_cast<int>(act.start.norm1000Y)
                     << "->" << static_cast<int>(act.end.norm1000X) << "," << static_cast<int>(act.end.norm1000Y) << ")";
        } else if (act.type == ActionType::TypeText) {
            stepDesc << "(\"" << act.text << "\")";
        } else if (act.type == ActionType::OpenApp) {
            stepDesc << "(" << (!act.bundleId.empty() ? act.bundleId : act.text) << ")";
        } else if (act.type == ActionType::OpenUrl) {
            stepDesc << "(" << act.url << ")";
        } else if (act.type == ActionType::PressKey) {
            stepDesc << "(" << act.key << ")";
        }

        AppendLog("[Bước " + std::to_string(step) + "] " + stepDesc.str() +
                  (act.thought.empty() ? "" : (" — " + act.thought)));

        if (act.type == ActionType::Done) {
            {
                std::lock_guard<std::mutex> lk(State().mutex);
                State().runState = "done";
                State().lastResult = act.result;
            }
            AppendLog("Hoàn thành: " + act.result);
            if (notifyTelegram) {
                ScreenFrame endFrame;
                std::string ignoreErr;
                if (ScreenCapturerEngine::Instance().CaptureJpegFrame(cfg.captureScale, cfg.jpegQuality, endFrame, ignoreErr)) {
                    TelegramSendPhoto(cfg.telegramBotToken, cfg.telegramChatId, endFrame.jpegData, "✅ Hoàn thành: " + act.result);
                } else {
                    TelegramSendMessage(cfg.telegramBotToken, cfg.telegramChatId, "✅ Hoàn thành: " + act.result);
                }
            }
            return;
        }

        if (act.type == ActionType::Fail) {
            {
                std::lock_guard<std::mutex> lk(State().mutex);
                State().runState = "failed";
                State().lastResult = act.result;
            }
            AppendLog("Dừng (không thể hoàn thành): " + act.result);
            if (notifyTelegram) {
                if (lastScreenshotData != nil) {
                    TelegramSendPhoto(cfg.telegramBotToken, cfg.telegramChatId, lastScreenshotData, "⚠️ Agent dừng: " + act.result);
                } else {
                    TelegramSendMessage(cfg.telegramBotToken, cfg.telegramChatId, "⚠️ Agent dừng: " + act.result);
                }
            }
            return;
        }

        std::string execNote = "OK";
        switch (act.type) {
            case ActionType::Tap:
                if (!HidInjector::Instance().Tap(act.start.unitX, act.start.unitY)) execNote = "HID tap thất bại";
                break;
            case ActionType::DoubleTap:
                if (!HidInjector::Instance().DoubleTap(act.start.unitX, act.start.unitY)) execNote = "HID double_tap thất bại";
                break;
            case ActionType::LongPress:
                if (!HidInjector::Instance().LongPress(act.start.unitX, act.start.unitY, act.durationMs, State().abortFlag))
                    execNote = "HID long_press thất bại";
                break;
            case ActionType::Swipe:
                if (!HidInjector::Instance().Swipe(act.start.unitX, act.start.unitY, act.end.unitX, act.end.unitY, act.durationMs, State().abortFlag))
                    execNote = "HID swipe thất bại";
                break;
            case ActionType::TypeText:
                if (!HidInjector::Instance().TypeUnicodeText(act.text, act.submit)) execNote = "Dán chữ Cmd+V thất bại";
                break;
            case ActionType::ClearText:
                if (!HidInjector::Instance().ClearFocusedText()) execNote = "Xóa ô nhập thất bại";
                break;
            case ActionType::PressKey:
                if (!HidInjector::Instance().PressNamedKey(act.key)) execNote = "Phím không hỗ trợ: " + act.key;
                break;
            case ActionType::OpenApp: {
                std::string resolvedBid;
                std::string appErr;
                if (AppLauncher::LaunchApp(act.bundleId, act.text, resolvedBid, appErr)) {
                    execNote = "Đã mở " + resolvedBid;
                } else {
                    execNote = "Lỗi mở app: " + appErr;
                    AppendLog("  -> " + execNote);
                }
                break;
            }
            case ActionType::OpenUrl: {
                std::string urlErr;
                if (AppLauncher::OpenUrlString(act.url, urlErr)) {
                    execNote = "Đã mở URL";
                } else {
                    execNote = urlErr;
                }
                break;
            }
            case ActionType::Home:
                HidInjector::Instance().PressHomeButton();
                break;
            case ActionType::Wait:
                CancellableSleepMs(act.durationMs, State().abortFlag);
                break;
            default:
                break;
        }

        history.push_back(StepRecord{step, stepDesc.str(), act.thought, execNote});

        if (act.type != ActionType::Wait) {
            CancellableSleepMs(cfg.stepDelayMs, State().abortFlag);
        }
    }

    {
        std::lock_guard<std::mutex> lk(State().mutex);
        State().runState = "failed";
        State().lastResult = "Đã chạm giới hạn tối đa " + std::to_string(cfg.maxSteps) + " bước";
    }
    AppendLog("Đã dừng do chạm giới hạn " + std::to_string(cfg.maxSteps) + " bước.");
    if (notifyTelegram) {
        TelegramSendMessage(cfg.telegramBotToken, cfg.telegramChatId,
                            "⏱ Đã dừng sau tối đa " + std::to_string(cfg.maxSteps) + " bước.");
    }
}

bool StartAgentTaskAsync(const std::string& goal, bool minimizeFirst, bool notifyTelegram, std::string& outErr) {
    if (goal.empty()) {
        outErr = "Nhiệm vụ không được để trống";
        return false;
    }

    DaemonState& st = State();
    if (st.taskRunning.exchange(true, std::memory_order_acq_rel)) {
        outErr = "Agent đang bận thực thi một nhiệm vụ khác";
        return false;
    }

    if (st.workerThread.joinable()) {
        st.workerThread.join();
    }

    st.abortFlag.store(false, std::memory_order_release);
    {
        std::lock_guard<std::mutex> lk(st.mutex);
        st.runState = "running";
        st.activeGoal = goal;
        st.lastResult.clear();
        st.currentStep = 0;
        st.maxSteps = st.config.maxSteps;
    }

    st.workerThread = std::thread(RunAgentLoop, goal, minimizeFirst, notifyTelegram);
    return true;
}

void RequestEmergencyStop(const char* reason) {
    DaemonState& st = State();
    bool wasRunning = st.taskRunning.load(std::memory_order_acquire);
    st.abortFlag.store(true, std::memory_order_release);
    HidInjector::Instance().ResetAll();
    if (wasRunning && reason) {
        AppendLog(reason);
    }
}

void StartTelegramPollerIfConfigured() {
    DaemonState& st = State();
    uint64_t myEpoch = st.telegramConfigEpoch.fetch_add(1, std::memory_order_acq_rel) + 1;

    std::string token;
    std::string allowedChat;
    {
        std::lock_guard<std::mutex> lk(st.mutex);
        token = st.config.telegramBotToken;
        allowedChat = st.config.telegramChatId;
    }

    if (token.empty() || allowedChat.empty()) {
        st.telegramPollerActive.store(false, std::memory_order_release);
        return;
    }

    std::thread([myEpoch, token, allowedChat]() {
        State().telegramPollerActive.store(true, std::memory_order_release);
        AppendLog("Telegram Bot điều khiển từ xa đã bật cho chat_id=" + allowedChat);
        long long lastUpdateId = 0;

        while (!State().daemonShuttingDown.load(std::memory_order_acquire) &&
               State().telegramConfigEpoch.load(std::memory_order_acquire) == myEpoch) {
            std::string url = "https://api.telegram.org/bot" + token +
                              "/getUpdates?timeout=20&offset=" + std::to_string(lastUpdateId + 1);
            HttpResponseData res = PerformHttpRequest(url, "GET", "", "", nil, 28.0, nullptr);
            if (State().daemonShuttingDown.load(std::memory_order_acquire) ||
                State().telegramConfigEpoch.load(std::memory_order_acquire) != myEpoch) {
                break;
            }

            if (res.statusCode != 200 || res.body.empty()) {
                CancellableSleepMs(3000, State().daemonShuttingDown);
                continue;
            }

            JsonValue root;
            std::string err;
            if (!ParseJson(res.body, root, err)) {
                CancellableSleepMs(2000, State().daemonShuttingDown);
                continue;
            }

            const JsonValue* arr = root.Find("result");
            if (!arr || arr->type != JsonType::Array) continue;

            for (const auto& upd : arr->arrVal) {
                long long uid = static_cast<long long>(upd.GetNumber("update_id", 0));
                if (uid > lastUpdateId) lastUpdateId = uid;

                const JsonValue* msg = upd.Find("message");
                if (!msg) continue;
                const JsonValue* chat = msg->Find("chat");
                if (!chat) continue;

                std::string incomingChatId;
                const JsonValue* idVal = chat->Find("id");
                if (idVal && idVal->type == JsonType::Number) {
                    char idBuf[32];
                    std::snprintf(idBuf, sizeof(idBuf), "%lld", static_cast<long long>(idVal->numVal));
                    incomingChatId = idBuf;
                } else if (idVal && idVal->type == JsonType::String) {
                    incomingChatId = idVal->strVal;
                }

                // Strict authorization check: ignore any message not from owner's chat_id
                if (incomingChatId != allowedChat) {
                    continue;
                }

                std::string txt = msg->GetString("text");
                if (txt.empty()) continue;

                if (txt == "/stop") {
                    RequestEmergencyStop("Dừng từ lệnh /stop trên Telegram");
                    TelegramSendMessage(token, allowedChat, "⏹ Đã gửi lệnh dừng khẩn cấp.");
                } else if (txt == "/status") {
                    std::string stStr;
                    std::string goalStr;
                    int step = 0, maxS = 0;
                    {
                        std::lock_guard<std::mutex> lk(State().mutex);
                        stStr = State().runState;
                        goalStr = State().activeGoal;
                        step = State().currentStep;
                        maxS = State().maxSteps;
                    }
                    TelegramSendMessage(token, allowedChat,
                                        "📱 Trạng thái: " + stStr + "\nBước: " +
                                        std::to_string(step) + "/" + std::to_string(maxS) +
                                        (goalStr.empty() ? "" : ("\nNhiệm vụ: " + goalStr)));
                } else if (txt == "/shot") {
                    ScreenFrame f;
                    std::string capErr;
                    if (ScreenCapturerEngine::Instance().CaptureJpegFrame(0.55, 0.78, f, capErr)) {
                        TelegramSendPhoto(token, allowedChat, f.jpegData, "📸 Màn hình hiện tại");
                    } else {
                        TelegramSendMessage(token, allowedChat, "❌ Lỗi chụp màn hình: " + capErr);
                    }
                } else {
                    std::string taskGoal = txt;
                    if (taskGoal.rfind("/run ", 0) == 0) {
                        taskGoal = taskGoal.substr(5);
                    } else if (taskGoal == "/start" || taskGoal == "/help") {
                        TelegramSendMessage(token, allowedChat,
                                            "AutoAgent iPhone 14 (iOS 16.6.1)\n"
                                            "- Nhắn trực tiếp yêu cầu để chạy Agent\n"
                                            "- /shot : Chụp màn hình hiện tại\n"
                                            "- /status : Xem trạng thái\n"
                                            "- /stop : Dừng ngay lập tức");
                        continue;
                    }
                    std::string startErr;
                    if (StartAgentTaskAsync(taskGoal, false, true, startErr)) {
                        TelegramSendMessage(token, allowedChat, "▶️ Đang thực hiện: " + taskGoal);
                    } else {
                        TelegramSendMessage(token, allowedChat, "⚠️ " + startErr);
                    }
                }
            }
        }
    }).detach();
}

// ---------------------------------------------------------------------------
// Localhost HTTP/1.1 RPC Server (127.0.0.1:18661)
// ---------------------------------------------------------------------------
void SendHttpResponse(int clientFd, int status, const char* statusText, const char* contentType, const void* body, size_t bodyLen) {
    char header[512];
    int hLen = std::snprintf(
        header,
        sizeof(header),
        "HTTP/1.1 %d %s\r\n"
        "Content-Type: %s\r\n"
        "Content-Length: %zu\r\n"
        "Connection: close\r\n"
        "Cache-Control: no-store\r\n\r\n",
        status,
        statusText,
        contentType,
        bodyLen);

    if (hLen > 0) {
        send(clientFd, header, static_cast<size_t>(hLen), 0);
    }
    size_t sent = 0;
    const char* ptr = static_cast<const char*>(body);
    while (sent < bodyLen) {
        ssize_t n = send(clientFd, ptr + sent, bodyLen - sent, 0);
        if (n <= 0) break;
        sent += static_cast<size_t>(n);
    }
}

void SendJson(int clientFd, int status, const JsonValue& val) {
    std::string s = SerializeJson(val);
    SendHttpResponse(clientFd, status, (status == 200 ? "OK" : "Bad Request"), "application/json; charset=utf-8", s.data(), s.size());
}

void HandleHttpClient(int clientFd) {
    struct timeval tv {};
    tv.tv_sec = 5;
    setsockopt(clientFd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(clientFd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    std::string rawReq;
    rawReq.reserve(4096);
    char buf[2048];
    size_t headerEnd = std::string::npos;
    size_t contentLength = 0;

    while (rawReq.size() < 256 * 1024) {
        ssize_t n = recv(clientFd, buf, sizeof(buf), 0);
        if (n <= 0) break;
        rawReq.append(buf, static_cast<size_t>(n));
        if (headerEnd == std::string::npos) {
            headerEnd = rawReq.find("\r\n\r\n");
            if (headerEnd != std::string::npos) {
                std::string headers = rawReq.substr(0, headerEnd);
                size_t clPos = headers.find("Content-Length:");
                if (clPos == std::string::npos) clPos = headers.find("content-length:");
                if (clPos != std::string::npos) {
                    contentLength = static_cast<size_t>(std::strtoul(headers.c_str() + clPos + 15, nullptr, 10));
                }
            }
        }
        if (headerEnd != std::string::npos && rawReq.size() >= headerEnd + 4 + contentLength) {
            break;
        }
    }

    if (headerEnd == std::string::npos) {
        close(clientFd);
        return;
    }

    size_t lineEnd = rawReq.find("\r\n");
    std::string reqLine = rawReq.substr(0, lineEnd);
    std::istringstream ls(reqLine);
    std::string method, path;
    ls >> method >> path;

    size_t qPos = path.find('?');
    if (qPos != std::string::npos) path = path.substr(0, qPos);

    std::string body = rawReq.substr(headerEnd + 4, contentLength);

    if (method == "GET" && path == "/api/status") {
        const SpiSymbols& spi = LoadSpi();
        std::string initErr;
        ScreenCapturerEngine::Instance().Initialize(initErr);
        HidInjector::Instance().Initialize(initErr);

        JsonValue o = JsonValue::MakeObject();
        o.Set("ok", JsonValue::MakeBool(true));
        o.Set("pid", JsonValue::MakeNumber(getpid()));
        o.Set("uid", JsonValue::MakeNumber(getuid()));
        o.Set("spi_capture", JsonValue::MakeBool(spi.HasScreenCapture()));
        o.Set("spi_hid", JsonValue::MakeBool(spi.HasHidInjection()));
        o.Set("screen_w", JsonValue::MakeNumber(ScreenCapturerEngine::Instance().PhysicalWidth()));
        o.Set("screen_h", JsonValue::MakeNumber(ScreenCapturerEngine::Instance().PhysicalHeight()));
        o.Set("telegram_active", JsonValue::MakeBool(State().telegramPollerActive.load(std::memory_order_acquire)));

        {
            std::lock_guard<std::mutex> lk(State().mutex);
            o.Set("jetsam_immune", JsonValue::MakeBool(State().jetsamImmune));
            o.Set("state", JsonValue::MakeString(State().runState));
            o.Set("running", JsonValue::MakeBool(State().taskRunning.load(std::memory_order_acquire)));
            o.Set("goal", JsonValue::MakeString(State().activeGoal));
            o.Set("current_step", JsonValue::MakeNumber(State().currentStep));
            o.Set("max_steps", JsonValue::MakeNumber(State().maxSteps));
            o.Set("last_result", JsonValue::MakeString(State().lastResult));
            o.Set("has_api_key", JsonValue::MakeBool(!State().config.apiKey.empty()));
            o.Set("provider", JsonValue::MakeString(State().config.provider == ProviderKind::OpenAICompat ? "openai" : "gemini"));
            o.Set("model", JsonValue::MakeString(State().config.model));

            JsonValue logArr = JsonValue::MakeArray();
            for (const auto& l : State().logs) {
                logArr.Push(JsonValue::MakeString(l));
            }
            o.Set("logs", std::move(logArr));
        }
        SendJson(clientFd, 200, o);
    } else if (method == "GET" && path == "/api/config") {
        JsonValue cfgJson;
        {
            std::lock_guard<std::mutex> lk(State().mutex);
            cfgJson = State().config.ToJson(true);
        }
        SendJson(clientFd, 200, cfgJson);
    } else if (method == "POST" && path == "/api/config") {
        JsonValue incoming;
        std::string err;
        if (!ParseJson(body, incoming, err) || incoming.type != JsonType::Object) {
            JsonValue resp = JsonValue::MakeObject();
            resp.Set("ok", JsonValue::MakeBool(false));
            resp.Set("error", JsonValue::MakeString("JSON cấu hình không hợp lệ"));
            SendJson(clientFd, 400, resp);
        } else {
            bool tgChanged = false;
            AgentConfig updated;
            {
                std::lock_guard<std::mutex> lk(State().mutex);
                std::string oldTok = State().config.telegramBotToken;
                std::string oldChat = State().config.telegramChatId;
                State().config = AgentConfig::FromJson(incoming, State().config);
                updated = State().config;
                tgChanged = (updated.telegramBotToken != oldTok || updated.telegramChatId != oldChat);
            }
            bool saved = SaveConfigToDisk(updated);
            AppendLog(saved ? "Đã lưu cấu hình mới." : "Cảnh báo: Không thể ghi file cấu hình xuống đĩa.");
            if (tgChanged) {
                StartTelegramPollerIfConfigured();
            }
            JsonValue resp = JsonValue::MakeObject();
            resp.Set("ok", JsonValue::MakeBool(true));
            resp.Set("saved", JsonValue::MakeBool(saved));
            resp.Set("config", updated.ToJson(true));
            SendJson(clientFd, 200, resp);
        }
    } else if (method == "POST" && path == "/api/run") {
        JsonValue req;
        std::string err;
        ParseJson(body, req, err);
        std::string goal = (req.type == JsonType::Object) ? req.GetString("goal") : body;
        bool minimizeFirst = (req.type == JsonType::Object) ? req.GetBool("minimize_first", true) : true;

        std::string startErr;
        JsonValue resp = JsonValue::MakeObject();
        if (StartAgentTaskAsync(goal, minimizeFirst, false, startErr)) {
            resp.Set("ok", JsonValue::MakeBool(true));
            SendJson(clientFd, 200, resp);
        } else {
            resp.Set("ok", JsonValue::MakeBool(false));
            resp.Set("error", JsonValue::MakeString(startErr));
            SendJson(clientFd, 400, resp);
        }
    } else if ((method == "POST" || method == "GET") && path == "/api/stop") {
        RequestEmergencyStop("Đã dừng từ nút Dừng / Shortcut");
        JsonValue resp = JsonValue::MakeObject();
        resp.Set("ok", JsonValue::MakeBool(true));
        SendJson(clientFd, 200, resp);
    } else if (method == "GET" && path == "/api/screenshot") {
        ScreenFrame frame;
        std::string capErr;
        if (ScreenCapturerEngine::Instance().CaptureJpegFrame(0.50, 0.75, frame, capErr) && frame.jpegData != nil) {
            SendHttpResponse(clientFd, 200, "OK", "image/jpeg", frame.jpegData.bytes, frame.jpegData.length);
        } else {
            JsonValue resp = JsonValue::MakeObject();
            resp.Set("ok", JsonValue::MakeBool(false));
            resp.Set("error", JsonValue::MakeString(capErr));
            SendJson(clientFd, 500, resp);
        }
    } else if (method == "GET" && path == "/api/apps") {
        auto apps = AppLauncher::ListVisibleApps();
        JsonValue arr = JsonValue::MakeArray();
        for (const auto& a : apps) {
            JsonValue item = JsonValue::MakeObject();
            item.Set("name", JsonValue::MakeString(a.displayName));
            item.Set("bundle_id", JsonValue::MakeString(a.bundleId));
            item.Set("user_app", JsonValue::MakeBool(a.isUserApp));
            arr.Push(std::move(item));
        }
        JsonValue resp = JsonValue::MakeObject();
        resp.Set("ok", JsonValue::MakeBool(true));
        resp.Set("apps", std::move(arr));
        SendJson(clientFd, 200, resp);
    } else {
        JsonValue resp = JsonValue::MakeObject();
        resp.Set("ok", JsonValue::MakeBool(false));
        resp.Set("error", JsonValue::MakeString("Endpoint không tồn tại"));
        SendJson(clientFd, 404, resp);
    }

    close(clientFd);
}

int gServerSocket = -1;

void SignalHandler(int /*sig*/) {
    State().daemonShuttingDown.store(true, std::memory_order_release);
    State().abortFlag.store(true, std::memory_order_release);
    if (gServerSocket >= 0) {
        close(gServerSocket);
        gServerSocket = -1;
    }
    CFRunLoopStop(CFRunLoopGetMain());
}

void MonitorExecutableDelete(const char* execPath) {
    if (!execPath || execPath[0] != '/') return;
    int fd = open(execPath, O_EVTONLY);
    if (fd < 0) return;

    static dispatch_source_t src = dispatch_source_create(
        DISPATCH_SOURCE_TYPE_VNODE,
        static_cast<uintptr_t>(fd),
        DISPATCH_VNODE_DELETE,
        dispatch_get_main_queue());

    dispatch_source_set_event_handler(src, ^{
        SignalHandler(SIGTERM);
    });
    dispatch_resume(src);
}

} // namespace

int main(int argc, const char* argv[]) {
    signal(SIGPIPE, SIG_IGN);
    signal(SIGTERM, SignalHandler);
    signal(SIGINT, SignalHandler);

    // 1. Apply kernel Jetsam / freeze immunity while UID == 0 (root)
    bool jetsamOk = false;
    if (getuid() == 0) {
        jetsamOk = ApplyJetsamImmunity(getpid());
        // Drop to mobile (501:501) in strict gid-then-uid order so UIKit/Pasteboard/CFNetwork Mach services attach cleanly
        setgid(kMobileGid);
        setuid(kMobileUid);
    }
    setenv("HOME", "/var/mobile", 1);
    setenv("CFFIXED_USER_HOME", "/var/mobile", 1);
    setenv("USER", "mobile", 1);

    // 2. Singleton file lock
    int lockFd = open(kLockFilePath, O_RDWR | O_CREAT, 0644);
    if (lockFd >= 0) {
        struct flock fl {};
        fl.l_type = F_WRLCK;
        fl.l_whence = SEEK_SET;
        if (fcntl(lockFd, F_SETLK, &fl) == -1) {
            close(lockFd);
            return 0; // Another instance is already serving
        }
        (void)ftruncate(lockFd, 0);
        char pidBuf[24];
        int pLen = std::snprintf(pidBuf, sizeof(pidBuf), "%d\n", getpid());
        if (pLen > 0) (void)write(lockFd, pidBuf, static_cast<size_t>(pLen));
    }

    if (argc > 0) {
        MonitorExecutableDelete(argv[0]);
    }

    // 3. Bind localhost RPC socket (127.0.0.1:18661)
    gServerSocket = socket(AF_INET, SOCK_STREAM, 0);
    if (gServerSocket < 0) {
        return 1;
    }
    int yes = 1;
    setsockopt(gServerSocket, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));

    struct sockaddr_in addr {};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(kDaemonPort);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);

    if (bind(gServerSocket, reinterpret_cast<struct sockaddr*>(&addr), sizeof(addr)) != 0 ||
        listen(gServerSocket, 16) != 0) {
        close(gServerSocket);
        return 1;
    }

    // 4. Load config & arm subsystems
    {
        std::lock_guard<std::mutex> lk(State().mutex);
        State().jetsamImmune = jetsamOk;
        LoadConfigFromDisk(State().config);
    }

    @autoreleasepool {
        std::string capErr, hidErr;
        bool capOk = ScreenCapturerEngine::Instance().Initialize(capErr);
        bool hidOk = HidInjector::Instance().Initialize(hidErr);

        AppendLog(std::string("autoagentd khởi động (PID ") + std::to_string(getpid()) +
                  ", UID " + std::to_string(getuid()) +
                  ", Jetsam=" + (jetsamOk ? "ON" : "OFF") +
                  ", Capture=" + (capOk ? "OK" : capErr) +
                  ", HID=" + (hidOk ? "OK" : hidErr) + ")");

        HidInjector::Instance().StartVolumeDownKillSwitch([]() {
            RequestEmergencyStop("🛑 Đã dừng khẩn cấp bằng phím cứng Giảm âm lượng!");
        });

        StartTelegramPollerIfConfigured();
    }

    // 5. Accept HTTP connections on background thread while keeping main CFRunLoop alive
    std::thread acceptThread([]() {
        while (!State().daemonShuttingDown.load(std::memory_order_acquire)) {
            struct sockaddr_in clientAddr {};
            socklen_t clientLen = sizeof(clientAddr);
            int cfd = accept(gServerSocket, reinterpret_cast<struct sockaddr*>(&clientAddr), &clientLen);
            if (cfd < 0) {
                if (State().daemonShuttingDown.load(std::memory_order_acquire)) break;
                continue;
            }
            std::thread(HandleHttpClient, cfd).detach();
        }
    });

    CFRunLoopRun();

    State().daemonShuttingDown.store(true, std::memory_order_release);
    State().abortFlag.store(true, std::memory_order_release);
    if (gServerSocket >= 0) {
        close(gServerSocket);
        gServerSocket = -1;
    }
    if (acceptThread.joinable()) {
        acceptThread.join();
    }
    if (State().workerThread.joinable()) {
        State().workerThread.join();
    }
    HidInjector::Instance().Shutdown();
    ScreenCapturerEngine::Instance().Shutdown();
    return 0;
}
