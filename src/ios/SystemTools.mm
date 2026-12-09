#import "ios/SystemTools.hpp"
#import "ios/AppLauncher.hpp"
#import "ios/HidInjector.hpp"
#import "ios/MdConfigWorkspace.hpp"
#import "ios/ScreenCapture.hpp"

#import <AVFoundation/AVFoundation.h>
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

#include <algorithm>
#include <arpa/inet.h>
#include <chrono>
#include <cmath>
#include <cstring>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <ifaddrs.h>
#include <mach/mach.h>
#include <mutex>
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
                    NSString* bid = [p applicationIdentifier] ?: @"";
                    if (bid.length == 0) continue;
                    BOOL isUser = [[p applicationType] isEqualToString:@"User"];
                    BOOL isAppleSys = [bid hasPrefix:@"com.apple."];
                    if (!isUser && isAppleSys) continue;
                    if (isUser) ++totalUserApps;

                    NSString* signer = [p respondsToSelector:@selector(signerIdentity)] ? ([p signerIdentity] ?: @"") : @"";
                    BOOL isAppStoreSigned = [signer containsString:@"Apple iPhone OS Application Signing"];
                    if (!isAppStoreSigned || !isUser) {
                        JsonValue item = JsonValue::MakeObject();
                        NSString* name = [p respondsToSelector:@selector(localizedName)] ? ([p localizedName] ?: bid) : bid;
                        item.Set("name", JsonValue::MakeString([name UTF8String]));
                        item.Set("bundle_id", JsonValue::MakeString([bid UTF8String]));
                        item.Set("install_mode", JsonValue::MakeString(isUser ? "User" : "System (TrollStore)"));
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
    if (pageUpper == "AIRPLANE") return "App-Prefs:root=AIRPLANE_MODE";
    return "App-Prefs:root=General";
}

std::string UrlEncodeUtf8(const std::string& raw) {
    @autoreleasepool {
        NSString* ns = [NSString stringWithUTF8String:raw.c_str()] ?: @"";
        NSString* enc = [ns stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet URLQueryAllowedCharacterSet]];
        const char* u = enc ? [enc UTF8String] : nullptr;
        return u ? std::string(u) : "";
    }
}

std::string FoldVietnameseAscii(const std::string& utf8) {
    @autoreleasepool {
        NSString* ns = [NSString stringWithUTF8String:utf8.c_str()];
        if (ns == nil) return "";
        NSString* folded = [ns stringByFoldingWithOptions:(NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch)
                                                   locale:[NSLocale localeWithLocaleIdentifier:@"vi_VN"]];
        folded = [folded stringByReplacingOccurrencesOfString:@"đ" withString:@"d"];
        folded = [folded stringByReplacingOccurrencesOfString:@"Đ" withString:@"d"];
        const char* u = [folded UTF8String];
        std::string s = u ? std::string(u) : "";
        // Trim & collapse spaces
        std::string out;
        bool prevSpace = true;
        for (unsigned char c : s) {
            if (c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == ',' || c == '.' || c == '!' || c == '?') {
                if (!prevSpace) {
                    out.push_back(' ');
                    prevSpace = true;
                }
            } else {
                if (c >= 'A' && c <= 'Z') c = static_cast<unsigned char>(c - 'A' + 'a');
                out.push_back(static_cast<char>(c));
                prevSpace = false;
            }
        }
        if (!out.empty() && out.back() == ' ') out.pop_back();
        return out;
    }
}

float GetHardwareBrightnessUnit() {
    static void* bbsHandle = dlopen("/System/Library/PrivateFrameworks/BackBoardServices.framework/BackBoardServices", RTLD_LAZY);
    using BKSGetFn = float (*)(void);
    static BKSGetFn getFn = bbsHandle ? reinterpret_cast<BKSGetFn>(dlsym(bbsHandle, "BKSDisplayBrightnessGetCurrent")) : nullptr;
    if (getFn) {
        float v = getFn();
        if (std::isfinite(v) && v >= 0.0f && v <= 1.0f) return v;
    }
    __block float uiVal = 0.5f;
    auto blk = ^{ uiVal = static_cast<float>([UIScreen mainScreen].brightness); };
    if ([NSThread isMainThread]) blk();
    else dispatch_sync(dispatch_get_main_queue(), blk);
    return std::clamp(uiVal, 0.0f, 1.0f);
}

bool SetHardwareBrightnessUnit(float unitVal) {
    float clamped = std::clamp(unitVal, 0.02f, 1.0f);
    static void* bbsHandle = dlopen("/System/Library/PrivateFrameworks/BackBoardServices.framework/BackBoardServices", RTLD_LAZY);
    using BKSSetFn = void (*)(float, int);
    static BKSSetFn setFn = bbsHandle ? reinterpret_cast<BKSSetFn>(dlsym(bbsHandle, "BKSDisplayBrightnessSet")) : nullptr;
    if (setFn) {
        setFn(clamped, 1);
    }
    auto blk = ^{ [UIScreen mainScreen].brightness = clamped; };
    if ([NSThread isMainThread]) blk();
    else dispatch_async(dispatch_get_main_queue(), blk);
    return true;
}

float GetSystemVolumeUnit() {
    @autoreleasepool {
        @try {
            dlopen("/System/Library/PrivateFrameworks/Celestial.framework/Celestial", RTLD_LAZY);
            dlopen("/System/Library/PrivateFrameworks/MediaExperience.framework/MediaExperience", RTLD_LAZY);
            Class cls = NSClassFromString(@"AVSystemController");
            SEL sharedSel = NSSelectorFromString(@"sharedAVSystemController");
            if (cls != Nil && [cls respondsToSelector:sharedSel]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
                id ctrl = [cls performSelector:sharedSel];
#pragma clang diagnostic pop
                SEL getSel = NSSelectorFromString(@"getVolume:forCategory:");
                if (ctrl != nil && [ctrl respondsToSelector:getSel]) {
                    NSMethodSignature* sig = [ctrl methodSignatureForSelector:getSel];
                    if (sig != nil) {
                        NSInvocation* inv = [NSInvocation invocationWithMethodSignature:sig];
                        [inv setTarget:ctrl];
                        [inv setSelector:getSel];
                        float vol = 0.5f;
                        float* pVol = &vol;
                        NSString* cat = @"Audio/Video";
                        [inv setArgument:&pVol atIndex:2];
                        [inv setArgument:&cat atIndex:3];
                        [inv invoke];
                        if (std::isfinite(vol) && vol >= 0.0f && vol <= 1.0f) return vol;
                    }
                }
            }
        } @catch (...) {}
        return [[AVAudioSession sharedInstance] outputVolume];
    }
}

bool SetSystemVolumeUnit(float unitVal) {
    float clamped = std::clamp(unitVal, 0.0f, 1.0f);
    @autoreleasepool {
        @try {
            dlopen("/System/Library/PrivateFrameworks/Celestial.framework/Celestial", RTLD_LAZY);
            dlopen("/System/Library/PrivateFrameworks/MediaExperience.framework/MediaExperience", RTLD_LAZY);
            Class cls = NSClassFromString(@"AVSystemController");
            SEL sharedSel = NSSelectorFromString(@"sharedAVSystemController");
            if (cls != Nil && [cls respondsToSelector:sharedSel]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
                id ctrl = [cls performSelector:sharedSel];
#pragma clang diagnostic pop
                SEL setSel = NSSelectorFromString(@"setVolumeTo:forCategory:");
                if (ctrl != nil && [ctrl respondsToSelector:setSel]) {
                    NSMethodSignature* sig = [ctrl methodSignatureForSelector:setSel];
                    if (sig != nil) {
                        NSArray<NSString*>* cats = @[@"Audio/Video", @"Ringtone"];
                        for (NSString* cat in cats) {
                            NSInvocation* inv = [NSInvocation invocationWithMethodSignature:sig];
                            [inv setTarget:ctrl];
                            [inv setSelector:setSel];
                            float v = clamped;
                            NSString* cArg = cat;
                            [inv setArgument:&v atIndex:2];
                            [inv setArgument:&cArg atIndex:3];
                            [inv invoke];
                        }
                        return true;
                    }
                }
            }
        } @catch (...) {}
    }
    return false;
}

bool SetHardwareFlashlight(bool turnOn, float level, std::string& outErr) {
    @autoreleasepool {
        AVCaptureDevice* dev = [AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeVideo];
        if (dev == nil || ![dev hasTorch]) {
            outErr = "Thiết bị không có đèn Flash/Torch";
            return false;
        }
        NSError* err = nil;
        if (![dev lockForConfiguration:&err]) {
            outErr = err ? [[err localizedDescription] UTF8String] : "Không khóa được đèn Flash";
            return false;
        }
        bool ok = true;
        if (turnOn) {
            float lvl = std::clamp(level, 0.1f, 1.0f);
            ok = [dev setTorchModeOnWithLevel:lvl error:&err];
        } else {
            dev.torchMode = AVCaptureTorchModeOff;
        }
        [dev unlockForConfiguration];
        if (!ok && err != nil) {
            outErr = [[err localizedDescription] UTF8String];
        }
        return ok;
    }
}

bool SendGlobalMediaRemoteCommand(const std::string& action) {
    static void* mrHandle = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_LAZY);
    using MRSendFn = unsigned char (*)(uint32_t, void*);
    static MRSendFn sendFn = mrHandle ? reinterpret_cast<MRSendFn>(dlsym(mrHandle, "MRMediaRemoteSendCommand")) : nullptr;
    if (!sendFn) return false;

    uint32_t cmd = 2; // kMRTogglePlayPause
    if (action == "play" || action == "resume") cmd = 0;      // kMRPlay
    else if (action == "pause" || action == "stop") cmd = 1;  // kMRPause
    else if (action == "next" || action == "skip") cmd = 4;   // kMRNextTrack
    else if (action == "prev" || action == "previous" || action == "back") cmd = 5; // kMRPreviousTrack
    sendFn(cmd, nullptr);
    return true;
}

std::string ResolveTopYouTubeVideoId(const std::string& query, const std::atomic<bool>& abortFlag) {
    if (query.empty()) return "";
    std::string foundId;
    @autoreleasepool {
        std::string urlStr = "https://www.youtube.com/results?search_query=" + UrlEncodeUtf8(query);
        NSURL* url = [NSURL URLWithString:[NSString stringWithUTF8String:urlStr.c_str()]];
        if (url == nil) return "";

        NSMutableURLRequest* req = [NSMutableURLRequest requestWithURL:url
                                                           cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                       timeoutInterval:2.2];
        [req setValue:@"Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"
   forHTTPHeaderField:@"User-Agent"];

        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        __block NSData* data = nil;
        NSURLSessionDataTask* task = [[NSURLSession sharedSession]
            dataTaskWithRequest:req
              completionHandler:^(NSData* d, __unused NSURLResponse* r, __unused NSError* e) {
                  data = d;
                  dispatch_semaphore_signal(sem);
              }];
        [task resume];

        for (int i = 0; i < 22; ++i) {
            if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC)) == 0) break;
            if (abortFlag.load(std::memory_order_acquire)) {
                [task cancel];
                return "";
            }
        }

        if (data != nil && data.length > 32) {
            std::string html(static_cast<const char*>(data.bytes), std::min<size_t>(data.length, 450000));
            const std::string needle = "\"videoId\":\"";
            size_t pos = html.find(needle);
            while (pos != std::string::npos) {
                size_t idStart = pos + needle.size();
                if (idStart + 11 <= html.size() && html[idStart + 11] == '"') {
                    bool valid = true;
                    for (size_t k = 0; k < 11; ++k) {
                        char ch = html[idStart + k];
                        bool okChar = (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') ||
                                      (ch >= '0' && ch <= '9') || ch == '_' || ch == '-';
                        if (!okChar) {
                            valid = false;
                            break;
                        }
                    }
                    if (valid) {
                        foundId = html.substr(idStart, 11);
                        break;
                    }
                }
                pos = html.find(needle, idStart);
            }
        }
    }
    return foundId;
}

bool TrySystemRadioOrPowerToggle(const std::string& target, bool turnOn, std::string& outMethod) {
    @autoreleasepool {
        @try {
            if (target == "low_power") {
                dlopen("/System/Library/PrivateFrameworks/LowPowerMode.framework/LowPowerMode", RTLD_LAZY);
                Class cls = NSClassFromString(@"_PMLowPowerMode");
                if (cls == Nil) cls = NSClassFromString(@"_CDBatterySaver");
                SEL sharedSel = [cls respondsToSelector:NSSelectorFromString(@"sharedInstance")]
                                    ? NSSelectorFromString(@"sharedInstance")
                                    : NSSelectorFromString(@"batterySaver");
                if (cls != Nil && [cls respondsToSelector:sharedSel]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
                    id inst = [cls performSelector:sharedSel];
#pragma clang diagnostic pop
                    SEL setSel = NSSelectorFromString(@"setPowerMode:fromSource:");
                    if (inst != nil && [inst respondsToSelector:setSel]) {
                        NSMethodSignature* sig = [inst methodSignatureForSelector:setSel];
                        NSInvocation* inv = [NSInvocation invocationWithMethodSignature:sig];
                        [inv setTarget:inst];
                        [inv setSelector:setSel];
                        NSInteger mode = turnOn ? 1 : 0;
                        NSString* src = @"SpringBoard";
                        [inv setArgument:&mode atIndex:2];
                        [inv setArgument:&src atIndex:3];
                        [inv invoke];
                        outMethod = "LowPowerMode SPI";
                        return true;
                    }
                }
            } else if (target == "airplane") {
                dlopen("/System/Library/PrivateFrameworks/AppSupport.framework/AppSupport", RTLD_LAZY);
                Class cls = NSClassFromString(@"RadiosPreferences");
                if (cls != Nil) {
                    id prefs = [[cls alloc] init];
                    SEL setSel = NSSelectorFromString(@"setAirplaneMode:");
                    if (prefs != nil && [prefs respondsToSelector:setSel]) {
                        NSMethodSignature* sig = [prefs methodSignatureForSelector:setSel];
                        NSInvocation* inv = [NSInvocation invocationWithMethodSignature:sig];
                        [inv setTarget:prefs];
                        [inv setSelector:setSel];
                        BOOL val = turnOn ? YES : NO;
                        [inv setArgument:&val atIndex:2];
                        [inv invoke];
                        SEL syncSel = NSSelectorFromString(@"synchronize");
                        if ([prefs respondsToSelector:syncSel]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
                            [prefs performSelector:syncSel];
#pragma clang diagnostic pop
                        }
                        outMethod = "RadiosPreferences SPI";
                        return true;
                    }
                }
            } else if (target == "bluetooth") {
                dlopen("/System/Library/PrivateFrameworks/BluetoothManager.framework/BluetoothManager", RTLD_LAZY);
                Class cls = NSClassFromString(@"BluetoothManager");
                SEL sharedSel = NSSelectorFromString(@"sharedInstance");
                if (cls != Nil && [cls respondsToSelector:sharedSel]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
                    id bt = [cls performSelector:sharedSel];
#pragma clang diagnostic pop
                    if (bt != nil) {
                        for (NSString* selName in @[@"setEnabled:", @"setPowered:"]) {
                            SEL s = NSSelectorFromString(selName);
                            if ([bt respondsToSelector:s]) {
                                NSMethodSignature* sig = [bt methodSignatureForSelector:s];
                                NSInvocation* inv = [NSInvocation invocationWithMethodSignature:sig];
                                [inv setTarget:bt];
                                [inv setSelector:s];
                                BOOL val = turnOn ? YES : NO;
                                [inv setArgument:&val atIndex:2];
                                [inv invoke];
                            }
                        }
                        outMethod = "BluetoothManager SPI";
                        return true;
                    }
                }
            } else if (target == "wifi") {
                void* wf = dlopen("/System/Library/PrivateFrameworks/MobileWiFi.framework/MobileWiFi", RTLD_LAZY);
                using CreateFn = CFTypeRef (*)(CFAllocatorRef, int);
                using SetPowFn = void (*)(CFTypeRef, unsigned char);
                auto createFn = wf ? reinterpret_cast<CreateFn>(dlsym(wf, "WiFiManagerClientCreate")) : nullptr;
                auto setPowFn = wf ? reinterpret_cast<SetPowFn>(dlsym(wf, "WiFiManagerClientSetPower")) : nullptr;
                if (createFn && setPowFn) {
                    CFTypeRef mgr = createFn(kCFAllocatorDefault, 0);
                    if (mgr != nullptr) {
                        setPowFn(mgr, turnOn ? 1 : 0);
                        CFRelease(mgr);
                        outMethod = "MobileWiFi SPI";
                        return true;
                    }
                }
            }
        } @catch (...) {}
    }
    return false;
}

JsonValue ExecutePlayMedia(const JsonValue& args, const std::atomic<bool>& abortFlag) {
    JsonValue r = JsonValue::MakeObject();
    std::string app = FoldVietnameseAscii(args.GetString("app", "auto"));
    std::string query = args.GetString("query", args.GetString("song", args.GetString("text")));

    std::string qFold = FoldVietnameseAscii(query);
    const bool genericMusicOnly = (qFold.empty() || qFold == "nhac" || qFold == "bai nhac" ||
                                   qFold == "bai hat" || qFold == "music" || qFold == "bai nhac toi nghe");

    // 1. TikTok direct fast path (0 screenshots!)
    if (app.find("tik") != std::string::npos) {
        std::string bid, err;
        if (genericMusicOnly) {
            bool ok = AppLauncher::LaunchApp("TikTok", "TikTok", bid, err);
            r.Set("ok", JsonValue::MakeBool(ok));
            r.Set("app", JsonValue::MakeString("TikTok"));
            r.Set("mode", JsonValue::MakeString("direct_launch_autoplay"));
            if (!ok) r.Set("error", JsonValue::MakeString(err));
            return r;
        }
        std::string enc = UrlEncodeUtf8(query);
        std::string errUrl;
        bool opened = AppLauncher::OpenUrlString("snssdk1180://search?keyword=" + enc, errUrl) ||
                      AppLauncher::OpenUrlString("snssdk1233://search?keyword=" + enc, errUrl) ||
                      AppLauncher::LaunchApp("TikTok", "TikTok", bid, errUrl);
        r.Set("ok", JsonValue::MakeBool(opened));
        r.Set("app", JsonValue::MakeString("TikTok"));
        r.Set("query", JsonValue::MakeString(query));
        return r;
    }

    // 2. Spotify / Zing MP3 / Apple Music direct schemes
    if (app.find("spotify") != std::string::npos) {
        std::string err, bid;
        bool ok = genericMusicOnly
                      ? AppLauncher::LaunchApp("Spotify", "Spotify", bid, err)
                      : (AppLauncher::OpenUrlString("spotify:search:" + UrlEncodeUtf8(query), err) ||
                         AppLauncher::LaunchApp("Spotify", "Spotify", bid, err));
        r.Set("ok", JsonValue::MakeBool(ok));
        r.Set("app", JsonValue::MakeString("Spotify"));
        return r;
    }
    if (app.find("zing") != std::string::npos) {
        std::string err, bid;
        bool ok = genericMusicOnly
                      ? AppLauncher::LaunchApp("Zing MP3", "Zing MP3", bid, err)
                      : (AppLauncher::OpenUrlString("zingmp3://search?q=" + UrlEncodeUtf8(query), err) ||
                         AppLauncher::LaunchApp("Zing MP3", "Zing MP3", bid, err));
        r.Set("ok", JsonValue::MakeBool(ok));
        r.Set("app", JsonValue::MakeString("Zing MP3"));
        return r;
    }
    if (app == "music" || app == "apple music") {
        std::string err, bid;
        bool ok = AppLauncher::LaunchApp("com.apple.Music", "Music", bid, err);
        SendGlobalMediaRemoteCommand("play");
        r.Set("ok", JsonValue::MakeBool(ok));
        r.Set("app", JsonValue::MakeString("Apple Music"));
        return r;
    }

    // 3. Generic "play music" with no song name -> resume global player or open YouTube/TikTok
    if (genericMusicOnly) {
        if (app.find("you") != std::string::npos) {
            std::string bid, err;
            bool ok = AppLauncher::LaunchApp("YouTube", "YouTube", bid, err) ||
                      AppLauncher::OpenUrlString("https://m.youtube.com", err);
            r.Set("ok", JsonValue::MakeBool(ok));
            r.Set("app", JsonValue::MakeString("YouTube"));
            return r;
        }
        SendGlobalMediaRemoteCommand("play");
        r.Set("ok", JsonValue::MakeBool(true));
        r.Set("mode", JsonValue::MakeString("media_remote_resume"));
        return r;
    }

    // 4. Specific song/video query -> resolve exact YouTube videoId in ~300ms & auto-play via youtube://watch?v=ID
    std::string videoId = ResolveTopYouTubeVideoId(query, abortFlag);
    std::string err;
    bool opened = false;
    if (!videoId.empty()) {
        opened = AppLauncher::OpenUrlString("youtube://watch?v=" + videoId, err);
        if (!opened) {
            opened = AppLauncher::OpenUrlString("https://m.youtube.com/watch?v=" + videoId, err);
        }
    } else {
        std::string enc = UrlEncodeUtf8(query);
        opened = AppLauncher::OpenUrlString("youtube://results?search_query=" + enc, err);
        if (!opened) {
            opened = AppLauncher::OpenUrlString("https://m.youtube.com/results?search_query=" + enc, err);
        }
    }
    r.Set("ok", JsonValue::MakeBool(opened));
    r.Set("app", JsonValue::MakeString("YouTube"));
    r.Set("query", JsonValue::MakeString(query));
    if (!videoId.empty()) r.Set("video_id", JsonValue::MakeString(videoId));
    return r;
}

int ExtractFirstPercentageOrInt(const std::string& s) {
    int val = -1;
    for (size_t i = 0; i < s.size(); ++i) {
        if (s[i] >= '0' && s[i] <= '9') {
            val = 0;
            while (i < s.size() && s[i] >= '0' && s[i] <= '9') {
                val = val * 10 + (s[i] - '0');
                if (val > 1000) break;
                ++i;
            }
            break;
        }
    }
    return val;
}

bool IsProtectedReadOnlyRootFsPath(const std::string& path) {
    if (path.empty() || path[0] != '/') return true;
    const char* kBlockedPrefixes[] = {
        "/System/", "/sbin/", "/usr/sbin/", "/usr/bin/", "/bin/", "/dev/", "/cores/"
    };
    for (const char* p : kBlockedPrefixes) {
        if (path.rfind(p, 0) == 0 || path == std::string(p).substr(0, std::strlen(p) - 1)) {
            return true;
        }
    }
    return false;
}

bool OpenPathInFilza(const std::string& fsPath, std::string& outUrlUsed, std::string& outErr) {
    @autoreleasepool {
        std::string clean = fsPath.empty() ? "/var/mobile" : fsPath;
        if (clean[0] != '/') clean = "/" + clean;
        NSString* nsPath = [NSString stringWithUTF8String:clean.c_str()] ?: @"/var/mobile";
        NSMutableCharacterSet* allowed = [[NSCharacterSet URLPathAllowedCharacterSet] mutableCopy];
        [allowed addCharactersInString:@"/"];
        NSString* encPath = [nsPath stringByAddingPercentEncodingWithAllowedCharacters:allowed] ?: nsPath;
        outUrlUsed = std::string("filza://view") + ([encPath UTF8String] ?: "/var/mobile");
        if (AppLauncher::OpenUrlString(outUrlUsed, outErr)) {
            return true;
        }
        std::string bid;
        return AppLauncher::LaunchApp("com.tigisoftware.Filza", "Filza", bid, outErr);
    }
}

} // namespace

std::string SystemToolsExecutor::BuildLiveSystemSnapshot() {
    static std::mutex sCacheMu;
    static std::string sCachedApps;
    static std::chrono::steady_clock::time_point sLastAppScan{};

    std::string appsCatalog;
    {
        std::lock_guard<std::mutex> lk(sCacheMu);
        auto now = std::chrono::steady_clock::now();
        if (sCachedApps.empty() || std::chrono::duration_cast<std::chrono::seconds>(now - sLastAppScan).count() > 30) {
            sCachedApps = AppLauncher::BuildCompactCatalogText(180);
            sLastAppScan = now;
        }
        appsCatalog = sCachedApps;
    }

    JsonValue st = RunDeviceStatus();
    int brightPct = static_cast<int>(std::round(GetHardwareBrightnessUnit() * 100.0f));
    int volPct = static_cast<int>(std::round(GetSystemVolumeUnit() * 100.0f));
    bool torchOn = false;
    bool lowPower = false;
    std::string nowTimeStr;

    @autoreleasepool {
        AVCaptureDevice* dev = [AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeVideo];
        if (dev != nil && [dev hasTorch]) torchOn = dev.isTorchActive;
        lowPower = [[NSProcessInfo processInfo] isLowPowerModeEnabled];

        NSDateFormatter* fmt = [[NSDateFormatter alloc] init];
        fmt.locale = [NSLocale localeWithLocaleIdentifier:@"vi_VN"];
        fmt.dateFormat = @"EEEE, dd/MM/yyyy HH:mm:ss";
        nowTimeStr = [[fmt stringFromDate:[NSDate date]] UTF8String] ?: "";
    }

    std::ostringstream ss;
    ss << "- Thời gian hiện tại trên máy: " << nowTimeStr << "\n"
       << "- Hệ điều hành: iOS " << st.GetString("ios_version", "16.6.1")
       << " | Uptime: " << st.GetNumber("uptime_hours", 0) << " giờ"
       << " | Nhiệt độ: " << st.GetString("thermal_state", "Bình thường") << "\n"
       << "- Pin: " << static_cast<int>(st.GetNumber("battery_percent", 100)) << "% ("
       << st.GetString("battery_state", "") << ")"
       << " | Tiết kiệm pin: " << (lowPower ? "ĐANG BẬT" : "TẮT") << "\n"
       << "- RAM thực tế (" << static_cast<int>(st.GetNumber("total_ram_mb", 6144)) << " MB): "
       << "Active " << static_cast<int>(st.GetNumber("ram_active_mb", 0)) << " MB, "
       << "Wired " << static_cast<int>(st.GetNumber("ram_wired_mb", 0)) << " MB, "
       << "Compressed " << static_cast<int>(st.GetNumber("ram_compressed_mb", 0)) << " MB, "
       << "Trống/Khả dụng " << static_cast<int>(st.GetNumber("ram_free_or_speculative_mb", 0)) << " MB\n"
       << "- Bộ nhớ trong: Trống " << st.GetNumber("storage_free_gb", 0) << " GB / Tổng "
       << st.GetNumber("storage_total_gb", 0) << " GB\n"
       << "- Độ sáng màn hình: " << brightPct << "% | Âm lượng: " << volPct
       << "% | Đèn pin: " << (torchOn ? "ĐANG BẬT" : "TẮT") << "\n"
       << "- DANH SÁCH TOÀN BỘ ỨNG DỤNG TRÊN MÁY (Tên -> bundle_id):\n"
       << appsCatalog;
    return ss.str();
}

bool SystemToolsExecutor::TryInstantLocalSiriReflex(
    const std::string& rawUserText,
    const core::AgentConfig& cfg,
    const std::atomic<bool>& abortFlag,
    std::string& outStatusPill,
    std::string& outReplyText) {
    (void)cfg;
    if (rawUserText.empty() || rawUserText.size() > 120) return false;
    std::string f = FoldVietnameseAscii(rawUserText);
    if (f.empty()) return false;

    // Defer complex multi-clause / conditional / file / audit queries to the LLM
    const char* kComplexGuards[] = {
        "nhung", "tai sao", "vi sao", "huong dan", "giai thich", "neu ",
        ".md", "gemini.md", "dylib", "virus", "virut", "quet", "kiem tra an toan", "quote"
    };
    for (const char* g : kComplexGuards) {
        if (f.find(g) != std::string::npos) return false;
    }

    // 1. Flashlight (3ms!)
    if (f.find("den pin") != std::string::npos || f.find("den flash") != std::string::npos) {
        bool turnOff = (f.find("tat ") != std::string::npos || f == "tat den pin");
        bool turnOn = (f.find("bat ") != std::string::npos || f.find("mo ") != std::string::npos);
        if (turnOn || turnOff) {
            std::string err;
            if (SetHardwareFlashlight(!turnOff, 1.0f, err)) {
                outStatusPill = !turnOff ? "Bật đèn pin phần cứng (0ms)" : "Tắt đèn pin phần cứng (0ms)";
                outReplyText = !turnOff ? "Đã bật đèn pin." : "Đã tắt đèn pin.";
                return true;
            }
        }
    }

    // 2. Global Media playback control (3ms!)
    if (f == "dung nhac" || f == "tam dung nhac" || f == "tat nhac" || f == "tam dung") {
        SendGlobalMediaRemoteCommand("pause");
        outStatusPill = "Tạm dừng phát nhạc toàn hệ thống (0ms)";
        outReplyText = "Đã tạm dừng nhạc.";
        return true;
    }
    if (f == "tiep tuc nhac" || f == "phat tiep" || f == "tiep tuc phat") {
        SendGlobalMediaRemoteCommand("play");
        outStatusPill = "Tiếp tục phát nhạc (0ms)";
        outReplyText = "Đã tiếp tục phát nhạc.";
        return true;
    }
    if (f == "qua bai" || f == "bai tiep theo" || f == "next bai" || f == "chuyen bai") {
        SendGlobalMediaRemoteCommand("next");
        outStatusPill = "Chuyển bài tiếp theo (0ms)";
        outReplyText = "Đã chuyển sang bài tiếp theo.";
        return true;
    }
    if (f == "lui bai" || f == "bai truoc" || f == "quay lai bai truoc") {
        SendGlobalMediaRemoteCommand("prev");
        outStatusPill = "Quay lại bài trước (0ms)";
        outReplyText = "Đã quay lại bài trước.";
        return true;
    }

    // 3. System Volume (4ms!)
    if (f.find("am luong") != std::string::npos || f == "tat tieng" || f == "to tieng len" || f == "nho tieng xuong") {
        int pct = ExtractFirstPercentageOrInt(f);
        float newVol = GetSystemVolumeUnit();
        if (f == "tat tieng") newVol = 0.0f;
        else if (f.find("max") != std::string::npos || f.find("toi da") != std::string::npos || f.find("het co") != std::string::npos) newVol = 1.0f;
        else if (pct >= 0 && pct <= 100) newVol = static_cast<float>(pct) / 100.0f;
        else if (f.find("tang") != std::string::npos || f.find("to ") != std::string::npos) newVol = std::min(1.0f, newVol + 0.20f);
        else if (f.find("giam") != std::string::npos || f.find("nho ") != std::string::npos) newVol = std::max(0.0f, newVol - 0.20f);
        else return false;

        SetSystemVolumeUnit(newVol);
        int finalPct = static_cast<int>(std::round(newVol * 100.0f));
        outStatusPill = "Chỉnh âm lượng hệ thống -> " + std::to_string(finalPct) + "% (0ms)";
        outReplyText = "Đã chỉnh âm lượng lên " + std::to_string(finalPct) + "%.";
        return true;
    }

    // 4. Hardware Screen Brightness (4ms!)
    if (f.find("do sang") != std::string::npos || f == "max sang" || f == "sang toi da") {
        int pct = ExtractFirstPercentageOrInt(f);
        float newBr = GetHardwareBrightnessUnit();
        if (f.find("max") != std::string::npos || f.find("toi da") != std::string::npos || f.find("het co") != std::string::npos) newBr = 1.0f;
        else if (pct >= 0 && pct <= 100) newBr = static_cast<float>(pct) / 100.0f;
        else if (f.find("tang") != std::string::npos) newBr = std::min(1.0f, newBr + 0.25f);
        else if (f.find("giam") != std::string::npos || f.find("ha ") != std::string::npos) newBr = std::max(0.05f, newBr - 0.25f);
        else return false;

        SetHardwareBrightnessUnit(newBr);
        int finalPct = static_cast<int>(std::round(newBr * 100.0f));
        outStatusPill = "Chỉnh độ sáng phần cứng -> " + std::to_string(finalPct) + "% (0ms)";
        outReplyText = "Đã chỉnh độ sáng màn hình " + std::to_string(finalPct) + "%.";
        return true;
    }

    // 5. Instant TikTok + Music or Direct Song Play (0 screenshots!)
    if (f.find("tik tok") != std::string::npos || f.find("tiktok") != std::string::npos) {
        if (f.find("va ") == std::string::npos || f.find("nhac") != std::string::npos) {
            std::string bid, err;
            if (AppLauncher::LaunchApp("TikTok", "TikTok", bid, err)) {
                outStatusPill = "Mở thẳng TikTok phát ngay (0 chụp màn hình)";
                outReplyText = "Đã mở TikTok cho bạn.";
                return true;
            }
        }
    }

    // "bật bài <tên bài>" / "phát bài <tên bài>" / "nghe bài <tên bài>"
    const char* kSongPrefixes[] = {"bat bai hat ", "bat bai ", "phat bai hat ", "phat bai ", "mo bai hat ", "mo bai ", "nghe bai "};
    for (const char* pref : kSongPrefixes) {
        size_t pLen = std::strlen(pref);
        if (f.rfind(pref, 0) == 0 && f.size() > pLen + 1) {
            // Extract song query from original UTF-8 string preserving Vietnamese accents
            std::string songQuery = f.substr(pLen);
            JsonValue mArgs = JsonValue::MakeObject();
            mArgs.Set("app", JsonValue::MakeString("youtube"));
            mArgs.Set("query", JsonValue::MakeString(songQuery));
            JsonValue mRes = ExecutePlayMedia(mArgs, abortFlag);
            if (mRes.GetBool("ok", false)) {
                outStatusPill = "Mở YouTube phát thẳng '" + songQuery + "' (0 chụp màn hình)";
                outReplyText = "Đã mở YouTube và bật bài " + songQuery + " cho bạn.";
                return true;
            }
        }
    }

    // 6. Simple Single-App Launch: "mở <tên app>" (with no secondary task clause)
    if ((f.rfind("mo ung dung ", 0) == 0 || f.rfind("mo app ", 0) == 0 || f.rfind("mo ", 0) == 0) &&
        f.find(" va ") == std::string::npos && f.find(" roi ") == std::string::npos &&
        f.find(" tim ") == std::string::npos && f.find(" nhan ") == std::string::npos &&
        f.find(" gui ") == std::string::npos && f.find(" bat ") == std::string::npos) {
        std::string appName = f;
        if (appName.rfind("mo ung dung ", 0) == 0) appName.erase(0, 12);
        else if (appName.rfind("mo app ", 0) == 0) appName.erase(0, 7);
        else appName.erase(0, 3);
        if (appName.size() > 5 && appName.substr(appName.size() - 5) == " giup") appName.erase(appName.size() - 5);
        if (appName.size() > 8 && appName.substr(appName.size() - 8) == " cho toi") appName.erase(appName.size() - 8);

        if (!appName.empty() && appName.size() <= 32) {
            std::string bid, err;
            if (AppLauncher::LaunchApp(appName, appName, bid, err)) {
                outStatusPill = "Mở thẳng " + bid + " (0ms)";
                outReplyText = "Đã mở " + appName + ".";
                return true;
            }
        }
    }

    // 7. Instant Time / Junk Clean
    if (f == "may gio roi" || f == "bay gio la may gio" || f == "hom nay ngay may") {
        @autoreleasepool {
            NSDateFormatter* fmt = [[NSDateFormatter alloc] init];
            fmt.locale = [NSLocale localeWithLocaleIdentifier:@"vi_VN"];
            fmt.dateFormat = @"HH:mm, EEEE 'ngày' dd/MM/yyyy";
            std::string tStr = [[fmt stringFromDate:[NSDate date]] UTF8String] ?: "";
            outStatusPill = "Đọc đồng hồ hệ thống (0ms)";
            outReplyText = "Bây giờ là " + tStr + ".";
            return true;
        }
    }
    if (f == "don rac" || f == "don sach rac" || f == "don bo nho dem") {
        JsonValue cj = RunCleanJunk();
        std::ostringstream rs;
        rs << "Đã dọn sạch " << static_cast<int>(cj.GetNumber("removed_files_count", 0))
           << " file tạm & log rác, giải phóng " << cj.GetNumber("freed_mb", 0.0) << " MB.";
        outStatusPill = "Dọn rác hệ thống trực tiếp (15ms)";
        outReplyText = rs.str();
        return true;
    }

    return false;
}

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

    if (toolName == "set_flashlight" || toolName == "flashlight") {
        bool turnOn = args.GetBool("on", true);
        float level = static_cast<float>(args.GetNumber("level", 1.0));
        std::string err;
        bool ok = SetHardwareFlashlight(turnOn, level, err);
        JsonValue r = JsonValue::MakeObject();
        r.Set("ok", JsonValue::MakeBool(ok));
        r.Set("flashlight_on", JsonValue::MakeBool(turnOn));
        if (!ok) r.Set("error", JsonValue::MakeString(err));
        out.resultJsonOrText = SerializeJson(r);
        return out;
    }

    if (toolName == "set_brightness" || toolName == "brightness") {
        float targetUnit = GetHardwareBrightnessUnit();
        if (args.Find("percent")) {
            targetUnit = static_cast<float>(args.GetNumber("percent", 70.0)) / 100.0f;
        } else if (args.Find("delta")) {
            targetUnit += static_cast<float>(args.GetNumber("delta", 0.0)) / 100.0f;
        }
        SetHardwareBrightnessUnit(targetUnit);
        JsonValue r = JsonValue::MakeObject();
        r.Set("ok", JsonValue::MakeBool(true));
        r.Set("brightness_percent", JsonValue::MakeNumber(std::round( std::clamp(targetUnit, 0.02f, 1.0f) * 100.0f )));
        out.resultJsonOrText = SerializeJson(r);
        return out;
    }

    if (toolName == "set_volume" || toolName == "volume") {
        float targetUnit = GetSystemVolumeUnit();
        if (args.GetBool("mute", false)) {
            targetUnit = 0.0f;
        } else if (args.Find("percent")) {
            targetUnit = static_cast<float>(args.GetNumber("percent", 60.0)) / 100.0f;
        } else if (args.Find("delta")) {
            targetUnit += static_cast<float>(args.GetNumber("delta", 0.0)) / 100.0f;
        }
        bool ok = SetSystemVolumeUnit(targetUnit);
        JsonValue r = JsonValue::MakeObject();
        r.Set("ok", JsonValue::MakeBool(ok));
        r.Set("volume_percent", JsonValue::MakeNumber(std::round(std::clamp(targetUnit, 0.0f, 1.0f) * 100.0f)));
        out.resultJsonOrText = SerializeJson(r);
        return out;
    }

    if (toolName == "media_control") {
        std::string action = FoldVietnameseAscii(args.GetString("action", "toggle"));
        bool ok = SendGlobalMediaRemoteCommand(action);
        JsonValue r = JsonValue::MakeObject();
        r.Set("ok", JsonValue::MakeBool(ok));
        r.Set("action", JsonValue::MakeString(action));
        out.resultJsonOrText = SerializeJson(r);
        return out;
    }

    if (toolName == "play_media" || toolName == "play_music") {
        out.resultJsonOrText = SerializeJson(ExecutePlayMedia(args, abortFlag));
        return out;
    }

    if (toolName == "system_toggle") {
        std::string target = FoldVietnameseAscii(args.GetString("target", "wifi"));
        bool turnOn = args.GetBool("on", true);
        std::string method;
        bool directOk = TrySystemRadioOrPowerToggle(target, turnOn, method);
        JsonValue r = JsonValue::MakeObject();
        if (directOk) {
            r.Set("ok", JsonValue::MakeBool(true));
            r.Set("target", JsonValue::MakeString(target));
            r.Set("on", JsonValue::MakeBool(turnOn));
            r.Set("method", JsonValue::MakeString(method));
        } else {
            std::string page = "GENERAL";
            if (target.find("wifi") != std::string::npos) page = "WIFI";
            else if (target.find("blue") != std::string::npos) page = "BLUETOOTH";
            else if (target.find("power") != std::string::npos || target.find("pin") != std::string::npos) page = "BATTERY";
            else if (target.find("air") != std::string::npos) page = "AIRPLANE";
            std::string err;
            bool opened = AppLauncher::OpenUrlString(MapSettingsPageToPrefsUrl(page), err);
            r.Set("ok", JsonValue::MakeBool(opened));
            r.Set("opened_settings_fallback", JsonValue::MakeString(page));
        }
        out.resultJsonOrText = SerializeJson(r);
        return out;
    }

    if (toolName == "call_or_sms") {
        std::string op = FoldVietnameseAscii(args.GetString("op", "call"));
        std::string target = args.GetString("target", args.GetString("phone"));
        std::string digits;
        for (char c : target) {
            if ((c >= '0' && c <= '9') || c == '+' || c == '*' || c == '#') digits.push_back(c);
        }
        std::string url = (op == "sms")
                              ? ("sms:" + digits + "&body=" + UrlEncodeUtf8(args.GetString("body")))
                              : ("tel://" + digits);
        std::string err;
        bool ok = !digits.empty() && AppLauncher::OpenUrlString(url, err);
        JsonValue r = JsonValue::MakeObject();
        r.Set("ok", JsonValue::MakeBool(ok));
        if (!ok) r.Set("error", JsonValue::MakeString(err.empty() ? "Thiếu số điện thoại" : err));
        out.resultJsonOrText = SerializeJson(r);
        return out;
    }

    if (toolName == "maps_navigate") {
        std::string q = args.GetString("query", args.GetString("destination"));
        std::string enc = UrlEncodeUtf8(q);
        std::string err;
        bool ok = AppLauncher::OpenUrlString("comgooglemaps://?q=" + enc + "&directionsmode=driving", err);
        if (!ok) {
            ok = AppLauncher::OpenUrlString("http://maps.apple.com/?q=" + enc + "&dirflg=d", err);
        }
        JsonValue r = JsonValue::MakeObject();
        r.Set("ok", JsonValue::MakeBool(ok));
        r.Set("destination", JsonValue::MakeString(q));
        out.resultJsonOrText = SerializeJson(r);
        return out;
    }

    if (toolName == "web_search") {
        std::string q = args.GetString("query", args.GetString("url"));
        std::string url = (q.rfind("http://", 0) == 0 || q.rfind("https://", 0) == 0)
                              ? q
                              : ("https://www.google.com/search?q=" + UrlEncodeUtf8(q));
        std::string err;
        bool ok = AppLauncher::OpenUrlString(url, err);
        JsonValue r = JsonValue::MakeObject();
        r.Set("ok", JsonValue::MakeBool(ok));
        r.Set("url", JsonValue::MakeString(url));
        out.resultJsonOrText = SerializeJson(r);
        return out;
    }

    if (toolName == "open_app") {
        std::string query = args.GetString("query", args.GetString("bundle_id", args.GetString("text")));
        std::string resolvedBid, err;
        JsonValue r = JsonValue::MakeObject();
        if (AppLauncher::LaunchApp(query, query, resolvedBid, err)) {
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
            } else if (d.length >= 8 && std::memcmp(d.bytes, "bplist00", 8) == 0) {
                // Auto-decode binary .plist into clean XML plist text just like Filza Plist Viewer!
                NSPropertyListFormat fmt = NSPropertyListBinaryFormat_v1_0;
                NSError* pErr = nil;
                id plistObj = [NSPropertyListSerialization propertyListWithData:d
                                                                        options:NSPropertyListImmutable
                                                                         format:&fmt
                                                                          error:&pErr];
                NSData* xmlData = plistObj
                                      ? [NSPropertyListSerialization dataWithPropertyList:plistObj
                                                                                   format:NSPropertyListXMLFormat_v1_0
                                                                                  options:0
                                                                                    error:&pErr]
                                      : nil;
                if (xmlData != nil) {
                    size_t cap = std::min<size_t>(xmlData.length, 24000);
                    std::string content(static_cast<const char*>(xmlData.bytes), cap);
                    r.Set("ok", JsonValue::MakeBool(true));
                    r.Set("format", JsonValue::MakeString("binary_plist_decoded_to_xml"));
                    r.Set("size", JsonValue::MakeNumber(static_cast<double>(d.length)));
                    r.Set("content", JsonValue::MakeString(content));
                } else {
                    r.Set("ok", JsonValue::MakeBool(false));
                    r.Set("error", JsonValue::MakeString("Không giải mã được binary plist"));
                }
            } else {
                size_t offset = static_cast<size_t>(std::max(0.0, args.GetNumber("offset", 0.0)));
                if (offset > d.length) offset = d.length;
                size_t cap = std::min<size_t>(d.length - offset, 24000);
                std::string content(static_cast<const char*>(d.bytes) + offset, cap);
                r.Set("ok", JsonValue::MakeBool(true));
                r.Set("size", JsonValue::MakeNumber(static_cast<double>(d.length)));
                r.Set("truncated", JsonValue::MakeBool((offset + cap) < d.length));
                r.Set("content", JsonValue::MakeString(content));
            }
        }
        out.resultJsonOrText = SerializeJson(r);
        return out;
    }

    if (toolName == "app_paths") {
        std::string q = args.GetString("query", args.GetString("bundle_id", args.GetString("app")));
        bool openFilza = args.GetBool("open_filza", false);
        InstalledAppInfo info;
        JsonValue r = JsonValue::MakeObject();
        if (!AppLauncher::FindAppInfo(q, info)) {
            r.Set("ok", JsonValue::MakeBool(false));
            r.Set("error", JsonValue::MakeString("Không tìm thấy ứng dụng: " + q));
        } else {
            r.Set("ok", JsonValue::MakeBool(true));
            r.Set("name", JsonValue::MakeString(info.displayName));
            r.Set("bundle_id", JsonValue::MakeString(info.bundleId));
            r.Set("bundle_path", JsonValue::MakeString(info.bundlePath));
            r.Set("data_container_path", JsonValue::MakeString(info.dataContainerPath));
            r.Set("install_type", JsonValue::MakeString(info.isTrollStoreSystemApp ? "TrollStore/System" : (info.isUserApp ? "User" : "AppleSystem")));
            if (openFilza) {
                std::string targetDir = !info.dataContainerPath.empty() ? info.dataContainerPath : info.bundlePath;
                std::string urlUsed, fErr;
                r.Set("opened_in_filza", JsonValue::MakeBool(OpenPathInFilza(targetDir, urlUsed, fErr)));
            }
        }
        out.resultJsonOrText = SerializeJson(r);
        return out;
    }

    if (toolName == "open_in_filza" || toolName == "filza_open") {
        std::string path = args.GetString("path", "/var/mobile");
        std::string urlUsed, err;
        bool ok = OpenPathInFilza(path, urlUsed, err);
        JsonValue r = JsonValue::MakeObject();
        r.Set("ok", JsonValue::MakeBool(ok));
        r.Set("path", JsonValue::MakeString(path));
        r.Set("filza_url", JsonValue::MakeString(urlUsed));
        if (!ok) r.Set("error", JsonValue::MakeString(err));
        out.resultJsonOrText = SerializeJson(r);
        return out;
    }

    if (toolName == "search_files") {
        std::string rootPath = args.GetString("path", "/var/mobile");
        std::string pattern = args.GetString("pattern", args.GetString("query"));
        std::string mode = FoldVietnameseAscii(args.GetString("mode", "name"));
        JsonValue r = JsonValue::MakeObject();
        if (pattern.empty()) {
            r.Set("ok", JsonValue::MakeBool(false));
            r.Set("error", JsonValue::MakeString("Thiếu pattern cần tìm"));
            out.resultJsonOrText = SerializeJson(r);
            return out;
        }
        @autoreleasepool {
            NSString* nsRoot = [NSString stringWithUTF8String:rootPath.c_str()];
            NSString* nsPat = [[NSString stringWithUTF8String:pattern.c_str()] lowercaseString] ?: @"";
            NSFileManager* fm = [NSFileManager defaultManager];
            NSDirectoryEnumerator* enumerator = nsRoot ? [fm enumeratorAtPath:nsRoot] : nil;
            if (enumerator == nil) {
                r.Set("ok", JsonValue::MakeBool(false));
                r.Set("error", JsonValue::MakeString("Không mở được thư mục: " + rootPath));
            } else {
                JsonValue matches = JsonValue::MakeArray();
                int scanned = 0;
                int found = 0;
                NSString* rel = nil;
                while ((rel = [enumerator nextObject]) != nil) {
                    if (abortFlag.load(std::memory_order_acquire)) break;
                    if (++scanned > 2000 || found >= 60) break;
                    if (enumerator.level > 6) {
                        [enumerator skipDescendants];
                        continue;
                    }
                    NSString* full = [nsRoot stringByAppendingPathComponent:rel];
                    if (mode == "content") {
                        NSDictionary* attrs = enumerator.fileAttributes;
                        if (![attrs[NSFileType] isEqualToString:NSFileTypeRegular]) continue;
                        if ([attrs fileSize] > 1024 * 1024) continue;
                        NSData* d = [NSData dataWithContentsOfFile:full];
                        if (d == nil || (d.length >= 8 && std::memcmp(d.bytes, "bplist00", 8) == 0)) continue;
                        NSString* text = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
                        if (text != nil && [[text lowercaseString] containsString:nsPat]) {
                            matches.Push(JsonValue::MakeString([full UTF8String]));
                            ++found;
                        }
                    } else {
                        if ([[rel lowercaseString] containsString:nsPat]) {
                            matches.Push(JsonValue::MakeString([full UTF8String]));
                            ++found;
                        }
                    }
                }
                r.Set("ok", JsonValue::MakeBool(true));
                r.Set("scanned_entries", JsonValue::MakeNumber(scanned));
                r.Set("matches", std::move(matches));
            }
        }
        out.resultJsonOrText = SerializeJson(r);
        return out;
    }

    if (toolName == "write_file") {
        std::string fpath = args.GetString("path");
        std::string content = args.GetString("content");
        bool keepBackup = args.GetBool("backup", true);
        JsonValue r = JsonValue::MakeObject();
        if (IsProtectedReadOnlyRootFsPath(fpath)) {
            r.Set("ok", JsonValue::MakeBool(false));
            r.Set("error", JsonValue::MakeString("Đường dẫn thuộc phân vùng hệ thống chỉ đọc SSV của iOS 16: " + fpath));
            out.resultJsonOrText = SerializeJson(r);
            return out;
        }
        @autoreleasepool {
            NSString* nsPath = [NSString stringWithUTF8String:fpath.c_str()];
            NSFileManager* fm = [NSFileManager defaultManager];
            NSString* parentDir = [nsPath stringByDeletingLastPathComponent];
            if (parentDir.length > 0) {
                [fm createDirectoryAtPath:parentDir withIntermediateDirectories:YES attributes:nil error:nil];
            }
            if (keepBackup && [fm fileExistsAtPath:nsPath]) {
                NSString* bakPath = [nsPath stringByAppendingString:@".agy.bak"];
                [fm removeItemAtPath:bakPath error:nil];
                [fm copyItemAtPath:nsPath toPath:bakPath error:nil];
                r.Set("backup_path", JsonValue::MakeString([bakPath UTF8String]));
            }
            NSData* outData = [NSData dataWithBytes:content.data() length:content.size()];
            NSError* wErr = nil;
            BOOL ok = [outData writeToFile:nsPath options:NSDataWritingAtomic error:&wErr];
            r.Set("ok", JsonValue::MakeBool(ok));
            r.Set("bytes_written", JsonValue::MakeNumber(static_cast<double>(content.size())));
            if (!ok) {
                r.Set("error", JsonValue::MakeString(wErr ? [[wErr localizedDescription] UTF8String] : "Không ghi được file"));
            }
        }
        out.resultJsonOrText = SerializeJson(r);
        return out;
    }

    if (toolName == "edit_file") {
        std::string fpath = args.GetString("path");
        std::string target = args.GetString("target");
        std::string replacement = args.GetString("replacement");
        bool keepBackup = args.GetBool("backup", true);
        JsonValue r = JsonValue::MakeObject();
        if (IsProtectedReadOnlyRootFsPath(fpath) || target.empty()) {
            r.Set("ok", JsonValue::MakeBool(false));
            r.Set("error", JsonValue::MakeString(target.empty() ? "Chuỗi target cần thay thế không được rỗng" : ("Phân vùng chỉ đọc: " + fpath)));
            out.resultJsonOrText = SerializeJson(r);
            return out;
        }
        @autoreleasepool {
            NSString* nsPath = [NSString stringWithUTF8String:fpath.c_str()];
            NSData* d = nsPath ? [NSData dataWithContentsOfFile:nsPath] : nil;
            if (d == nil) {
                r.Set("ok", JsonValue::MakeBool(false));
                r.Set("error", JsonValue::MakeString("Không đọc được file cần sửa: " + fpath));
            } else {
                std::string body(static_cast<const char*>(d.bytes), d.length);
                size_t count = 0;
                size_t pos = 0;
                while ((pos = body.find(target, pos)) != std::string::npos) {
                    body.replace(pos, target.size(), replacement);
                    pos += replacement.size();
                    ++count;
                }
                if (count == 0) {
                    r.Set("ok", JsonValue::MakeBool(false));
                    r.Set("error", JsonValue::MakeString("Không tìm thấy đoạn code target khớp chính xác trong file"));
                } else {
                    NSFileManager* fm = [NSFileManager defaultManager];
                    if (keepBackup) {
                        NSString* bakPath = [nsPath stringByAppendingString:@".agy.bak"];
                        [fm removeItemAtPath:bakPath error:nil];
                        [fm copyItemAtPath:nsPath toPath:bakPath error:nil];
                        r.Set("backup_path", JsonValue::MakeString([bakPath UTF8String]));
                    }
                    NSData* outData = [NSData dataWithBytes:body.data() length:body.size()];
                    NSError* wErr = nil;
                    BOOL ok = [outData writeToFile:nsPath options:NSDataWritingAtomic error:&wErr];
                    r.Set("ok", JsonValue::MakeBool(ok));
                    r.Set("replacements_count", JsonValue::MakeNumber(static_cast<double>(count)));
                    r.Set("new_size_bytes", JsonValue::MakeNumber(static_cast<double>(body.size())));
                    if (!ok) {
                        r.Set("error", JsonValue::MakeString(wErr ? [[wErr localizedDescription] UTF8String] : "Lỗi ghi file"));
                    }
                }
            }
        }
        out.resultJsonOrText = SerializeJson(r);
        return out;
    }

    if (toolName == "plist_edit") {
        std::string fpath = args.GetString("path");
        std::string op = FoldVietnameseAscii(args.GetString("op", "read"));
        std::string key = args.GetString("key");
        JsonValue r = JsonValue::MakeObject();
        @autoreleasepool {
            NSString* nsPath = [NSString stringWithUTF8String:fpath.c_str()];
            NSData* d = nsPath ? [NSData dataWithContentsOfFile:nsPath] : nil;
            if (d == nil) {
                r.Set("ok", JsonValue::MakeBool(false));
                r.Set("error", JsonValue::MakeString("Không đọc được file plist: " + fpath));
                out.resultJsonOrText = SerializeJson(r);
                return out;
            }
            NSPropertyListFormat origFmt = NSPropertyListXMLFormat_v1_0;
            NSError* pErr = nil;
            id rootObj = [NSPropertyListSerialization propertyListWithData:d
                                                                   options:NSPropertyListMutableContainersAndLeaves
                                                                    format:&origFmt
                                                                     error:&pErr];
            if (rootObj == nil) {
                r.Set("ok", JsonValue::MakeBool(false));
                r.Set("error", JsonValue::MakeString(pErr ? [[pErr localizedDescription] UTF8String] : "Plist không hợp lệ"));
                out.resultJsonOrText = SerializeJson(r);
                return out;
            }

            if (op == "set" || op == "delete") {
                if (IsProtectedReadOnlyRootFsPath(fpath) || ![rootObj isKindOfClass:[NSMutableDictionary class]] || key.empty()) {
                    r.Set("ok", JsonValue::MakeBool(false));
                    r.Set("error", JsonValue::MakeString("Cần key hợp lệ trên NSDictionary plist thuộc phân vùng ghi được"));
                    out.resultJsonOrText = SerializeJson(r);
                    return out;
                }
                NSMutableDictionary* dict = (NSMutableDictionary*)rootObj;
                NSString* nsKey = [NSString stringWithUTF8String:key.c_str()];
                if (op == "delete") {
                    [dict removeObjectForKey:nsKey];
                } else {
                    std::string vType = FoldVietnameseAscii(args.GetString("value_type", "string"));
                    if (vType == "bool" || vType == "boolean") {
                        dict[nsKey] = @(args.GetBool("value", false));
                    } else if (vType == "int" || vType == "integer") {
                        dict[nsKey] = @(static_cast<long long>(args.GetNumber("value", 0)));
                    } else if (vType == "float" || vType == "number") {
                        dict[nsKey] = @(args.GetNumber("value", 0.0));
                    } else {
                        std::string vStr = args.GetString("value");
                        dict[nsKey] = [NSString stringWithUTF8String:vStr.c_str()] ?: @"";
                    }
                }
                NSFileManager* fm = [NSFileManager defaultManager];
                NSString* bakPath = [nsPath stringByAppendingString:@".agy.bak"];
                [fm removeItemAtPath:bakPath error:nil];
                [fm copyItemAtPath:nsPath toPath:bakPath error:nil];

                NSData* saved = [NSPropertyListSerialization dataWithPropertyList:dict
                                                                           format:origFmt
                                                                          options:0
                                                                            error:&pErr];
                BOOL ok = (saved != nil) && [saved writeToFile:nsPath options:NSDataWritingAtomic error:&pErr];
                r.Set("ok", JsonValue::MakeBool(ok));
                r.Set("backup_path", JsonValue::MakeString([bakPath UTF8String]));
                if (!ok && pErr) r.Set("error", JsonValue::MakeString([[pErr localizedDescription] UTF8String]));
            } else {
                NSData* xmlData = [NSPropertyListSerialization dataWithPropertyList:rootObj
                                                                             format:NSPropertyListXMLFormat_v1_0
                                                                            options:0
                                                                              error:&pErr];
                size_t cap = xmlData ? std::min<size_t>(xmlData.length, 24000) : 0;
                std::string xmlStr = xmlData ? std::string(static_cast<const char*>(xmlData.bytes), cap) : "";
                r.Set("ok", JsonValue::MakeBool(xmlData != nil));
                r.Set("original_format", JsonValue::MakeString(origFmt == NSPropertyListBinaryFormat_v1_0 ? "binary" : "xml"));
                r.Set("xml_content", JsonValue::MakeString(xmlStr));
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
