#import "ios/SystemTools.hpp"
#import "ios/AppLauncher.hpp"
#import "ios/HidInjector.hpp"
#import "ios/MdConfigWorkspace.hpp"
#import "ios/ScreenCapture.hpp"

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <ifaddrs.h>
#include <mach/mach.h>
#include <netinet/in.h>
#include <sstream>
#include <sys/select.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

@protocol AgyAuditAppProxyProto <NSObject>
- (NSString*)applicationIdentifier;
- (NSString*)localizedName;
- (NSString*)applicationType;
- (NSString*)signerIdentity;
- (BOOL)isProfileValidated;
@end

@protocol AgyAuditWorkspaceProto <NSObject>
+ (id)defaultWorkspace;
- (NSArray*)allInstalledApplications;
@end

namespace autoagent::ios {

namespace {

using namespace autoagent::core;

void CancellableWaitMs(int ms, const std::atomic<bool>& abortFlag) {
    int elapsed = 0;
    while (elapsed < ms && !abortFlag.load(std::memory_order_acquire)) {
        int slice = std::min(50, ms - elapsed);
        struct timespec ts {};
        ts.tv_sec = slice / 1000;
        ts.tv_nsec = static_cast<long>(slice % 1000) * 1000000L;
        nanosleep(&ts, nullptr);
        elapsed += slice;
    }
}

bool IsLocalPortListening(uint16_t port) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return false;
    int flags = fcntl(fd, F_GETFL, 0);
    fcntl(fd, F_SETFL, flags | O_NONBLOCK);

    struct sockaddr_in addr {};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(port);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);

    int rc = connect(fd, reinterpret_cast<struct sockaddr*>(&addr), sizeof(addr));
    bool openPort = false;
    if (rc == 0) {
        openPort = true;
    } else if (errno == EINPROGRESS) {
        fd_set wfds;
        FD_ZERO(&wfds);
        FD_SET(fd, &wfds);
        struct timeval tv {0, 35000}; // 35 ms
        if (select(fd + 1, nullptr, &wfds, nullptr, &tv) > 0) {
            int soErr = 0;
            socklen_t len = sizeof(soErr);
            if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &len) == 0 && soErr == 0) {
                openPort = true;
            }
        }
    }
    close(fd);
    return openPort;
}

JsonValue RunDeviceStatus() {
    JsonValue out = JsonValue::MakeObject();
    @autoreleasepool {
        NSProcessInfo* pi = [NSProcessInfo processInfo];
        double totalRamMb = static_cast<double>(pi.physicalMemory) / (1024.0 * 1024.0);
        out.Set("total_ram_mb", JsonValue::MakeNumber(std::round(totalRamMb)));
        out.Set("cpu_cores", JsonValue::MakeNumber(static_cast<double>(pi.activeProcessorCount)));
        out.Set("uptime_hours", JsonValue::MakeNumber(std::round((pi.systemUptime / 3600.0) * 10.0) / 10.0));

        const char* thermalStr = "Bình thường";
        switch (pi.thermalState) {
            case NSProcessInfoThermalStateNominal: thermalStr = "Mát / Bình thường"; break;
            case NSProcessInfoThermalStateFair: thermalStr = "Ấm nhẹ"; break;
            case NSProcessInfoThermalStateSerious: thermalStr = "Nóng (Serious)"; break;
            case NSProcessInfoThermalStateCritical: thermalStr = "Rất nóng (Critical)"; break;
        }
        out.Set("thermal_state", JsonValue::MakeString(thermalStr));

        // Mach VM RAM breakdown
        vm_size_t pageSize = 4096;
        host_page_size(mach_host_self(), &pageSize);
        vm_statistics64_data_t vmStats {};
        mach_msg_type_number_t count = HOST_VM_INFO64_COUNT;
        if (host_statistics64(mach_host_self(), HOST_VM_INFO64, reinterpret_cast<host_info64_t>(&vmStats), &count) == KERN_SUCCESS) {
            auto toMb = [pageSize](uint64_t pages) -> double {
                return std::round((static_cast<double>(pages) * static_cast<double>(pageSize)) / (1024.0 * 1024.0));
            };
            out.Set("ram_active_mb", JsonValue::MakeNumber(toMb(vmStats.active_count)));
            out.Set("ram_wired_mb", JsonValue::MakeNumber(toMb(vmStats.wire_count)));
            out.Set("ram_compressed_mb", JsonValue::MakeNumber(toMb(vmStats.compressor_page_count)));
            out.Set("ram_free_or_speculative_mb", JsonValue::MakeNumber(toMb(vmStats.free_count + vmStats.inactive_count)));
        }

        // Storage breakdown
        NSDictionary* fs = [[NSFileManager defaultManager] attributesOfFileSystemForPath:@"/var/mobile" error:nil];
        if (fs != nil) {
            double totalGb = [fs[NSFileSystemSize] doubleValue] / (1024.0 * 1024.0 * 1024.0);
            double freeGb = [fs[NSFileSystemFreeSize] doubleValue] / (1024.0 * 1024.0 * 1024.0);
            out.Set("storage_total_gb", JsonValue::MakeNumber(std::round(totalGb * 10.0) / 10.0));
            out.Set("storage_free_gb", JsonValue::MakeNumber(std::round(freeGb * 10.0) / 10.0));
            out.Set("storage_used_gb", JsonValue::MakeNumber(std::round((totalGb - freeGb) * 10.0) / 10.0));
        }

        // Battery & OS on main thread safe query
        __block float batLevel = -1.0f;
        __block UIDeviceBatteryState batState = UIDeviceBatteryStateUnknown;
        __block NSString* sysVer = @"16.6.1";
        auto readDeviceBlock = ^{
            UIDevice* dev = [UIDevice currentDevice];
            dev.batteryMonitoringEnabled = YES;
            batLevel = dev.batteryLevel;
            batState = dev.batteryState;
            sysVer = dev.systemVersion ?: @"16.6.1";
        };
        if ([NSThread isMainThread]) readDeviceBlock();
        else dispatch_sync(dispatch_get_main_queue(), readDeviceBlock);

        out.Set("ios_version", JsonValue::MakeString([sysVer UTF8String]));
        if (batLevel >= 0.0f) {
            out.Set("battery_percent", JsonValue::MakeNumber(std::round(batLevel * 100.0f)));
        }
        const char* bStateStr = "Không rõ";
        if (batState == UIDeviceBatteryStateCharging) bStateStr = "Đang sạc";
        else if (batState == UIDeviceBatteryStateFull) bStateStr = "Đầy 100%";
        else if (batState == UIDeviceBatteryStateUnplugged) bStateStr = "Đang dùng pin";
        out.Set("battery_state", JsonValue::MakeString(bStateStr));

        // Network interfaces
        JsonValue nets = JsonValue::MakeArray();
        struct ifaddrs* interfaces = nullptr;
        if (getifaddrs(&interfaces) == 0) {
            for (struct ifaddrs* cur = interfaces; cur != nullptr; cur = cur->ifa_next) {
                if (!cur->ifa_addr || cur->ifa_addr->sa_family != AF_INET) continue;
                std::string ifName(cur->ifa_name);
                if (ifName == "lo0") continue;
                char ipBuf[INET_ADDRSTRLEN] = {};
                auto* sin = reinterpret_cast<struct sockaddr_in*>(cur->ifa_addr);
                if (inet_ntop(AF_INET, &sin->sin_addr, ipBuf, sizeof(ipBuf))) {
                    JsonValue item = JsonValue::MakeObject();
                    item.Set("interface", JsonValue::MakeString(ifName));
                    item.Set("ip", JsonValue::MakeString(ipBuf));
                    nets.Push(std::move(item));
                }
            }
            freeifaddrs(interfaces);
        }
        out.Set("network_interfaces", std::move(nets));
    }
    return out;
}

JsonValue RunSystemAudit() {
    JsonValue out = JsonValue::MakeObject();
    @autoreleasepool {
        NSFileManager* fm = [NSFileManager defaultManager];

        // 1. Check dynamic library injection directories
        NSArray<NSString*>* dylibDirs = @[
            @"/Library/MobileSubstrate/DynamicLibraries",
            @"/var/jb/Library/MobileSubstrate/DynamicLibraries",
            @"/usr/lib/TweakInject"
        ];
        JsonValue foundDylibs = JsonValue::MakeArray();
        for (NSString* dir in dylibDirs) {
            NSArray<NSString*>* files = [fm contentsOfDirectoryAtPath:dir error:nil];
            for (NSString* f in files) {
                if ([[f lowercaseString] hasSuffix:@".dylib"]) {
                    foundDylibs.Push(JsonValue::MakeString(std::string([[dir stringByAppendingPathComponent:f] UTF8String])));
                }
            }
        }
        out.Set("injected_dylibs", std::move(foundDylibs));

        const char* dyldEnv = std::getenv("DYLD_INSERT_LIBRARIES");
        out.Set("dyld_insert_env", JsonValue::MakeString(dyldEnv ? dyldEnv : ""));

        // 2. Check third-party LaunchDaemons
        NSArray<NSString*>* daemonDirs = @[
            @"/Library/LaunchDaemons",
            @"/var/jb/Library/LaunchDaemons"
        ];
        JsonValue foundDaemons = JsonValue::MakeArray();
        for (NSString* dir in daemonDirs) {
            NSArray<NSString*>* files = [fm contentsOfDirectoryAtPath:dir error:nil];
            for (NSString* f in files) {
                foundDaemons.Push(JsonValue::MakeString(std::string([[dir stringByAppendingPathComponent:f] UTF8String])));
            }
        }
        out.Set("custom_launch_daemons", std::move(foundDaemons));

        // 3. Check sensitive local TCP ports
        struct PortProbe { uint16_t port; const char* desc; };
        const PortProbe probes[] = {
            {22, "SSH"},
            {2222, "SSH-Alt"},
            {5900, "VNC"},
            {5901, "TrollVNC"},
            {8080, "Local-HTTP-Proxy"},
            {27042, "Frida-Server"}
        };
        JsonValue openPorts = JsonValue::MakeArray();
        for (const auto& pr : probes) {
            if (IsLocalPortListening(pr.port)) {
                JsonValue pObj = JsonValue::MakeObject();
                pObj.Set("port", JsonValue::MakeNumber(pr.port));
                pObj.Set("service", JsonValue::MakeString(pr.desc));
                openPorts.Push(std::move(pObj));
            }
        }
        out.Set("open_local_ports", std::move(openPorts));

        // 4. Check MDM / Configuration Profiles folder
        NSString* profDir = @"/private/var/containers/Shared/SystemGroup/systemgroup.com.apple.configurationprofiles/Library/ConfigurationProfiles";
        NSArray<NSString*>* profFiles = [fm contentsOfDirectoryAtPath:profDir error:nil];
        JsonValue profilesArr = JsonValue::MakeArray();
        for (NSString* pf in profFiles) {
            if ([pf hasSuffix:@".plist"] || [pf hasSuffix:@".stub"]) {
                profilesArr.Push(JsonValue::MakeString(std::string([pf UTF8String])));
            }
        }
        out.Set("configuration_profile_records", std::move(profilesArr));

        // 5. Audit Sideloaded / TrollStore / Non-AppStore User Apps
        JsonValue sideloadedApps = JsonValue::MakeArray();
        int totalUserApps = 0;
        Class wsCls = NSClassFromString(@"LSApplicationWorkspace");
        if (wsCls != Nil && [wsCls respondsToSelector:@selector(defaultWorkspace)]) {
            id<AgyAuditWorkspaceProto> ws = [(id)wsCls defaultWorkspace];
            if (ws && [ws respondsToSelector:@selector(allInstalledApplications)]) {
                NSArray* all = [ws allInstalledApplications];
                for (id raw in all) {
                    id<AgyAuditAppProxyProto> p = raw;
                    if (![p respondsToSelector:@selector(applicationType)]) continue;
                    if (![[p applicationType] isEqualToString:@"User"]) continue;
                    ++totalUserApps;

                    NSString* signer = [p respondsToSelector:@selector(signerIdentity)] ? ([p signerIdentity] ?: @"") : @"";
                    BOOL isAppStoreSigned = [signer containsString:@"Apple iPhone OS Application Signing"];
                    if (!isAppStoreSigned) {
                        JsonValue item = JsonValue::MakeObject();
                        NSString* bid = [p applicationIdentifier] ?: @"";
                        NSString* name = [p respondsToSelector:@selector(localizedName)] ? ([p localizedName] ?: bid) : bid;
                        item.Set("name", JsonValue::MakeString([name UTF8String]));
                        item.Set("bundle_id", JsonValue::MakeString([bid UTF8String]));
                        item.Set("signer", JsonValue::MakeString(signer.length > 0 ? [signer UTF8String] : "Unsigned / CoreTrust (TrollStore)"));
                        sideloadedApps.Push(std::move(item));
                    }
                }
            }
        }
        out.Set("total_user_apps", JsonValue::MakeNumber(totalUserApps));
        out.Set("non_appstore_or_trollstore_apps", std::move(sideloadedApps));
    }
    return out;
}

JsonValue RunCleanJunk() {
    JsonValue out = JsonValue::MakeObject();
    @autoreleasepool {
        NSFileManager* fm = [NSFileManager defaultManager];
        uint64_t freedBytes = 0;
        int removedFiles = 0;

        NSArray<NSString*>* targetDirs = @[
            NSTemporaryDirectory() ?: @"/tmp",
            @"/var/mobile/Library/Logs/CrashReporter",
            @"/private/var/tmp"
        ];

        for (NSString* dir in targetDirs) {
            NSArray<NSString*>* items = [fm contentsOfDirectoryAtPath:dir error:nil];
            for (NSString* item in items) {
                NSString* lower = [item lowercaseString];
                bool safeToClean = [dir isEqualToString:NSTemporaryDirectory()] ||
                                   [lower hasSuffix:@".ips"] ||
                                   [lower hasSuffix:@".synced"] ||
                                   [lower hasSuffix:@".tmp"] ||
                                   [lower hasSuffix:@".log"];
                if (!safeToClean) continue;

                NSString* full = [dir stringByAppendingPathComponent:item];
                NSDictionary* attrs = [fm attributesOfItemAtPath:full error:nil];
                uint64_t sz = attrs ? [attrs fileSize] : 0;
                if ([fm removeItemAtPath:full error:nil]) {
                    freedBytes += sz;
                    ++removedFiles;
                }
            }
        }

        [[NSURLCache sharedURLCache] removeAllCachedResponses];
        double freedMb = std::round((static_cast<double>(freedBytes) / (1024.0 * 1024.0)) * 100.0) / 100.0;
        out.Set("ok", JsonValue::MakeBool(true));
        out.Set("removed_files_count", JsonValue::MakeNumber(removedFiles));
        out.Set("freed_mb", JsonValue::MakeNumber(freedMb));
        out.Set("freed_bytes", JsonValue::MakeNumber(static_cast<double>(freedBytes)));
    }
    return out;
}

std::string MapSettingsPageToPrefsUrl(const std::string& pageUpper) {
    if (pageUpper == "WIFI") return "App-Prefs:root=WIFI";
    if (pageUpper == "BLUETOOTH") return "App-Prefs:root=Bluetooth";
    if (pageUpper == "BATTERY" || pageUpper == "BATTERY_USAGE") return "App-Prefs:root=BATTERY_USAGE";
    if (pageUpper == "STORAGE") return "App-Prefs:root=General&path=STORAGE_MGMT";
    if (pageUpper == "PROFILES") return "App-Prefs:root=General&path=ManagedConfigurationList";
    if (pageUpper == "SIRI") return "App-Prefs:root=SIRI";
    if (pageUpper == "ACCESSIBILITY") return "App-Prefs:root=ACCESSIBILITY";
    if (pageUpper == "PRIVACY") return "App-Prefs:root=Privacy";
    if (pageUpper == "DISPLAY") return "App-Prefs:root=DISPLAY";
    if (pageUpper == "SOUND") return "App-Prefs:root=Sounds";
    return "App-Prefs:root=General";
}

} // namespace

ToolExecutionOutput SystemToolsExecutor::ExecuteTool(
    const std::string& toolName,
    const core::JsonValue& args,
    const core::AgentConfig& cfg,
    const std::atomic<bool>& abortFlag) {
    ToolExecutionOutput out;

    if (toolName == "device_status") {
        out.resultJsonOrText = SerializeJson(RunDeviceStatus());
        return out;
    }

    if (toolName == "system_audit" || toolName == "security_scan") {
        out.resultJsonOrText = SerializeJson(RunSystemAudit());
        return out;
    }

    if (toolName == "clean_junk") {
        out.resultJsonOrText = SerializeJson(RunCleanJunk());
        return out;
    }

    if (toolName == "list_apps") {
        out.resultJsonOrText = AppLauncher::BuildCompactCatalogText(120);
        if (out.resultJsonOrText.empty()) {
            out.resultJsonOrText = "Không đọc được danh sách ứng dụng.";
        }
        return out;
    }

    if (toolName == "open_app") {
        std::string query = args.GetString("query", args.GetString("bundle_id", args.GetString("text")));
        std::string resolvedBid, err;
        JsonValue r = JsonValue::MakeObject();
        if (AppLauncher::LaunchApp(query, query, resolvedBid, err)) {
            CancellableWaitMs(800, abortFlag);
            r.Set("ok", JsonValue::MakeBool(true));
            r.Set("launched_bundle_id", JsonValue::MakeString(resolvedBid));
        } else {
            r.Set("ok", JsonValue::MakeBool(false));
            r.Set("error", JsonValue::MakeString(err));
        }
        out.resultJsonOrText = SerializeJson(r);
        return out;
    }

    if (toolName == "open_settings") {
        std::string page = args.GetString("page", "GENERAL");
        for (char& c : page) {
            if (c >= 'a' && c <= 'z') c = static_cast<char>(c - 'a' + 'A');
        }
        std::string prefsUrl = MapSettingsPageToPrefsUrl(page);
        std::string err;
        bool ok = AppLauncher::OpenUrlString(prefsUrl, err);
        if (!ok) {
            std::string bid;
            ok = AppLauncher::LaunchApp("com.apple.Preferences", "Cài đặt", bid, err);
        }
        CancellableWaitMs(850, abortFlag);
        JsonValue r = JsonValue::MakeObject();
        r.Set("ok", JsonValue::MakeBool(ok));
        r.Set("opened", JsonValue::MakeString(prefsUrl));
        if (!ok) r.Set("error", JsonValue::MakeString(err));
        out.resultJsonOrText = SerializeJson(r);
        return out;
    }

    if (toolName == "open_url") {
        std::string url = args.GetString("url");
        std::string err;
        bool ok = AppLauncher::OpenUrlString(url, err);
        CancellableWaitMs(850, abortFlag);
        JsonValue r = JsonValue::MakeObject();
        r.Set("ok", JsonValue::MakeBool(ok));
        if (!ok) r.Set("error", JsonValue::MakeString(err));
        out.resultJsonOrText = SerializeJson(r);
        return out;
    }

    if (toolName == "list_files") {
        std::string dirPath = args.GetString("path", MdConfigWorkspace::Instance().RootConfigDir());
        JsonValue r = JsonValue::MakeObject();
        @autoreleasepool {
            NSString* nsDir = [NSString stringWithUTF8String:dirPath.c_str()];
            NSFileManager* fm = [NSFileManager defaultManager];
            NSError* err = nil;
            NSArray<NSString*>* items = [fm contentsOfDirectoryAtPath:nsDir error:&err];
            if (items == nil) {
                r.Set("ok", JsonValue::MakeBool(false));
                r.Set("error", JsonValue::MakeString(err ? [[err localizedDescription] UTF8String] : "Không đọc được thư mục"));
            } else {
                r.Set("ok", JsonValue::MakeBool(true));
                JsonValue arr = JsonValue::MakeArray();
                NSUInteger limit = std::min<NSUInteger>(items.count, 80);
                for (NSUInteger i = 0; i < limit; ++i) {
                    NSString* name = items[i];
                    NSString* full = [nsDir stringByAppendingPathComponent:name];
                    NSDictionary* a = [fm attributesOfItemAtPath:full error:nil];
                    JsonValue entry = JsonValue::MakeObject();
                    entry.Set("name", JsonValue::MakeString([name UTF8String]));
                    entry.Set("size", JsonValue::MakeNumber(a ? static_cast<double>([a fileSize]) : 0.0));
                    entry.Set("type", JsonValue::MakeString([a[NSFileType] isEqualToString:NSFileTypeDirectory] ? "dir" : "file"));
                    arr.Push(std::move(entry));
                }
                r.Set("entries", std::move(arr));
            }
        }
        out.resultJsonOrText = SerializeJson(r);
        return out;
    }

    if (toolName == "read_file") {
        std::string fpath = args.GetString("path");
        JsonValue r = JsonValue::MakeObject();
        @autoreleasepool {
            NSString* nsPath = [NSString stringWithUTF8String:fpath.c_str()];
            NSData* d = nsPath ? [NSData dataWithContentsOfFile:nsPath] : nil;
            if (d == nil) {
                r.Set("ok", JsonValue::MakeBool(false));
                r.Set("error", JsonValue::MakeString("Không thể đọc file: " + fpath));
            } else {
                size_t cap = std::min<size_t>(d.length, 12000);
                std::string content(static_cast<const char*>(d.bytes), cap);
                r.Set("ok", JsonValue::MakeBool(true));
                r.Set("size", JsonValue::MakeNumber(static_cast<double>(d.length)));
                r.Set("content", JsonValue::MakeString(content));
            }
        }
        out.resultJsonOrText = SerializeJson(r);
        return out;
    }

    if (toolName == "manage_md") {
        std::string op = args.GetString("op", "list");
        std::string folder = args.GetString("folder", "rules");
        std::string name = args.GetString("name", "GEMINI.md");
        JsonValue r = JsonValue::MakeObject();

        if (op == "list") {
            r.Set("ok", JsonValue::MakeBool(true));
            r.Set("config_dir", JsonValue::MakeString(MdConfigWorkspace::Instance().RootConfigDir()));
            JsonValue rulesArr = JsonValue::MakeArray();
            for (const auto& e : MdConfigWorkspace::Instance().ListMdFiles("rules")) {
                JsonValue o = JsonValue::MakeObject();
                o.Set("name", JsonValue::MakeString(e.fileName));
                o.Set("enabled", JsonValue::MakeBool(e.enabled));
                o.Set("size", JsonValue::MakeNumber(static_cast<double>(e.sizeBytes)));
                rulesArr.Push(std::move(o));
            }
            JsonValue skillsArr = JsonValue::MakeArray();
            for (const auto& e : MdConfigWorkspace::Instance().ListMdFiles("skills")) {
                JsonValue o = JsonValue::MakeObject();
                o.Set("name", JsonValue::MakeString(e.fileName));
                o.Set("size", JsonValue::MakeNumber(static_cast<double>(e.sizeBytes)));
                skillsArr.Push(std::move(o));
            }
            r.Set("gemini_md_exists", JsonValue::MakeBool(!MdConfigWorkspace::Instance().ReadGeminiMd().empty()));
            r.Set("rules", std::move(rulesArr));
            r.Set("skills", std::move(skillsArr));
        } else if (op == "read") {
            std::string body;
            bool ok = (folder == "root" || name == "GEMINI.md")
                          ? !(body = MdConfigWorkspace::Instance().ReadGeminiMd()).empty()
                          : MdConfigWorkspace::Instance().ReadMdFile(folder, name, body);
            r.Set("ok", JsonValue::MakeBool(ok));
            r.Set("content", JsonValue::MakeString(body));
        } else if (op == "write") {
            std::string content = args.GetString("content");
            std::string err;
            bool ok = MdConfigWorkspace::Instance().WriteMdFile(folder, name, content, err);
            r.Set("ok", JsonValue::MakeBool(ok));
            if (!ok) r.Set("error", JsonValue::MakeString(err));
        } else if (op == "delete") {
            bool ok = MdConfigWorkspace::Instance().DeleteMdFile(folder, name);
            r.Set("ok", JsonValue::MakeBool(ok));
        }
        out.resultJsonOrText = SerializeJson(r);
        return out;
    }

    if (toolName == "clipboard") {
        std::string op = args.GetString("op", "get");
        JsonValue r = JsonValue::MakeObject();
        @autoreleasepool {
            if (op == "set") {
                std::string txt = args.GetString("text");
                NSString* ns = [NSString stringWithUTF8String:txt.c_str()];
                [UIPasteboard generalPasteboard].string = ns ?: @"";
                r.Set("ok", JsonValue::MakeBool(true));
            } else {
                NSString* cur = [UIPasteboard generalPasteboard].string ?: @"";
                r.Set("ok", JsonValue::MakeBool(true));
                r.Set("text", JsonValue::MakeString([cur UTF8String]));
            }
        }
        out.resultJsonOrText = SerializeJson(r);
        return out;
    }

    if (toolName == "siri_voice_setup") {
        @autoreleasepool {
            [UIPasteboard generalPasteboard].string = @"agy://voice";
        }
        std::string err;
        bool opened = AppLauncher::OpenUrlString("shortcuts://create-shortcut", err);
        if (!opened) {
            std::string bid;
            opened = AppLauncher::LaunchApp("com.apple.shortcuts", "Phím tắt", bid, err);
        }
        JsonValue r = JsonValue::MakeObject();
        r.Set("ok", JsonValue::MakeBool(true));
        r.Set("copied_url", JsonValue::MakeString("agy://voice"));
        r.Set("shortcuts_opened", JsonValue::MakeBool(opened));
        out.resultJsonOrText = SerializeJson(r);
        return out;
    }

    if (toolName == "ui_screen") {
        std::string op = args.GetString("op", "capture");
        JsonValue r = JsonValue::MakeObject();

        bool gestureOk = true;
        if (op == "tap" || op == "double_tap" || op == "long_press") {
            NormalizedPoint pt{};
            if (!NormalizeCoord1000(args.GetNumber("x", NAN), args.GetNumber("y", NAN), pt)) {
                r.Set("ok", JsonValue::MakeBool(false));
                r.Set("error", JsonValue::MakeString("Tọa độ (x,y) không hợp lệ"));
                out.resultJsonOrText = SerializeJson(r);
                return out;
            }
            if (op == "tap") gestureOk = HidInjector::Instance().Tap(pt.unitX, pt.unitY);
            else if (op == "double_tap") gestureOk = HidInjector::Instance().DoubleTap(pt.unitX, pt.unitY);
            else gestureOk = HidInjector::Instance().LongPress(pt.unitX, pt.unitY, static_cast<int>(args.GetNumber("duration_ms", 900)), abortFlag);
            CancellableWaitMs(cfg.stepDelayMs, abortFlag);
        } else if (op == "swipe") {
            NormalizedPoint p1{}, p2{};
            if (!NormalizeCoord1000(args.GetNumber("x", NAN), args.GetNumber("y", NAN), p1) ||
                !NormalizeCoord1000(args.GetNumber("x2", NAN), args.GetNumber("y2", NAN), p2)) {
                r.Set("ok", JsonValue::MakeBool(false));
                r.Set("error", JsonValue::MakeString("Tọa độ vuốt (x,y,x2,y2) không hợp lệ"));
                out.resultJsonOrText = SerializeJson(r);
                return out;
            }
            int dur = static_cast<int>(args.GetNumber("duration_ms", 360));
            gestureOk = HidInjector::Instance().Swipe(p1.unitX, p1.unitY, p2.unitX, p2.unitY, dur, abortFlag);
            CancellableWaitMs(cfg.stepDelayMs, abortFlag);
        } else if (op == "type") {
            std::string txt = args.GetString("text");
            bool submit = args.GetBool("submit", false);
            gestureOk = HidInjector::Instance().TypeUnicodeText(txt, submit);
            CancellableWaitMs(cfg.stepDelayMs, abortFlag);
        } else if (op == "clear") {
            gestureOk = HidInjector::Instance().ClearFocusedText();
            CancellableWaitMs(400, abortFlag);
        } else if (op == "home") {
            gestureOk = HidInjector::Instance().PressHomeButton();
            CancellableWaitMs(750, abortFlag);
        } else {
            int wMs = std::clamp(static_cast<int>(args.GetNumber("wait_ms", 500)), 0, 5000);
            if (wMs > 0) CancellableWaitMs(wMs, abortFlag);
        }

        // Capture fresh LCD frame after the UI gesture so the model sees the updated screen
        ScreenFrame frame;
        std::string capErr;
        if (ScreenCapturerEngine::Instance().CaptureJpegFrame(cfg.captureScale, cfg.jpegQuality, frame, capErr)) {
            out.attachedBase64Jpeg = std::move(frame.base64Jpeg);
            out.attachedJpegData = frame.jpegData;
            r.Set("ok", JsonValue::MakeBool(gestureOk));
            r.Set("screen_captured", JsonValue::MakeBool(true));
            r.Set("lcd_resolution", JsonValue::MakeString(std::to_string(frame.physicalWidthPx) + "x" + std::to_string(frame.physicalHeightPx)));
        } else {
            r.Set("ok", JsonValue::MakeBool(false));
            r.Set("error", JsonValue::MakeString(capErr));
        }
        out.resultJsonOrText = SerializeJson(r);
        return out;
    }

    JsonValue unknown = JsonValue::MakeObject();
    unknown.Set("ok", JsonValue::MakeBool(false));
    unknown.Set("error", JsonValue::MakeString("Tool không tồn tại: " + toolName));
    out.resultJsonOrText = SerializeJson(unknown);
    return out;
}

} // namespace autoagent::ios
