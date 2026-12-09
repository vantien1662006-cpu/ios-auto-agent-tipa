#import "ios/AppLauncher.hpp"
#import "ios/SpiDynamic.hpp"

#import <Foundation/Foundation.h>
#import <objc/runtime.h>

#include <algorithm>
#include <sstream>
#include <unordered_set>

@protocol AutoAgentLSAppProxyProto <NSObject>
- (NSString*)applicationIdentifier;
- (NSString*)localizedName;
- (NSString*)itemName;
- (NSString*)applicationType;
- (NSArray<NSString*>*)appTags;
- (NSURL*)bundleURL;
- (NSURL*)dataContainerURL;
- (BOOL)restricted;
@end

@protocol AutoAgentLSWorkspaceProto <NSObject>
+ (id)defaultWorkspace;
- (NSArray*)allInstalledApplications;
- (BOOL)openApplicationWithBundleID:(NSString*)bundleID;
- (BOOL)openSensitiveURL:(NSURL*)url withOptions:(NSDictionary*)options;
- (BOOL)openURL:(NSURL*)url withOptions:(NSDictionary*)options;
@end

namespace autoagent::ios {

namespace {

std::string NormalizeFold(NSString* str) {
    if (str == nil) return "";
    NSString* folded = [str stringByFoldingWithOptions:(NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch)
                                                locale:[NSLocale currentLocale]];
    const char* utf8 = [folded UTF8String];
    return utf8 ? std::string(utf8) : "";
}

std::string NormalizeStdFold(const std::string& utf8) {
    NSString* ns = [NSString stringWithUTF8String:utf8.c_str()];
    return NormalizeFold(ns);
}

std::string CompactAlnum(const std::string& s) {
    std::string out;
    out.reserve(s.size());
    for (unsigned char c : s) {
        if (c == ' ' || c == '-' || c == '_' || c == '.') continue;
        out.push_back(static_cast<char>(c));
    }
    return out;
}

id<AutoAgentLSWorkspaceProto> GetWorkspace() {
    Class cls = NSClassFromString(@"LSApplicationWorkspace");
    if (cls == Nil || ![cls respondsToSelector:@selector(defaultWorkspace)]) {
        return nil;
    }
    return [(id)cls defaultWorkspace];
}

const std::unordered_set<std::string>& AllowedSystemAppleApps() {
    static const std::unordered_set<std::string> kAllow = {
        "com.apple.mobilesafari",
        "com.apple.Preferences",
        "com.apple.AppStore",
        "com.apple.MobileSMS",
        "com.apple.mobilenotes",
        "com.apple.mobileslideshow",
        "com.apple.camera",
        "com.apple.DocumentsApp",
        "com.apple.shortcuts",
        "com.apple.mobiletimer",
        "com.apple.Maps",
        "com.apple.mobilemail",
        "com.apple.mobilecal",
        "com.apple.calculator",
        "com.apple.Music",
        "com.apple.reminders",
        "com.apple.weather",
        "com.apple.VoiceMemos",
        "com.apple.Health",
        "com.apple.Passbook",
        "com.apple.mobilephone",
        "com.opa334.TrollStore",
        "com.tigisoftware.Filza"
    };
    return kAllow;
}

std::string ResolveCommonAlias(const std::string& foldedQuery) {
    if (foldedQuery == "settings" || foldedQuery == "cai dat") return "com.apple.Preferences";
    if (foldedQuery == "safari" || foldedQuery == "trinh duyet") return "com.apple.mobilesafari";
    if (foldedQuery == "app store" || foldedQuery == "appstore") return "com.apple.AppStore";
    if (foldedQuery == "messages" || foldedQuery == "tin nhan" || foldedQuery == "imessage") return "com.apple.MobileSMS";
    if (foldedQuery == "notes" || foldedQuery == "ghi chu") return "com.apple.mobilenotes";
    if (foldedQuery == "photos" || foldedQuery == "anh") return "com.apple.mobileslideshow";
    if (foldedQuery == "files" || foldedQuery == "tep") return "com.apple.DocumentsApp";
    if (foldedQuery == "shortcuts" || foldedQuery == "phim tat") return "com.apple.shortcuts";
    if (foldedQuery == "phone" || foldedQuery == "dien thoai") return "com.apple.mobilephone";
    if (foldedQuery == "trollstore") return "com.opa334.TrollStore";
    if (foldedQuery == "filza") return "com.tigisoftware.Filza";
    return "";
}

} // namespace

std::vector<InstalledAppInfo> AppLauncher::ListVisibleApps() {
    std::vector<InstalledAppInfo> result;
    @autoreleasepool {
        id<AutoAgentLSWorkspaceProto> ws = GetWorkspace();
        if (ws == nil || ![ws respondsToSelector:@selector(allInstalledApplications)]) {
            return result;
        }

        NSArray* apps = [ws allInstalledApplications];
        const auto& sysAllow = AllowedSystemAppleApps();

        for (id rawProxy in apps) {
            id<AutoAgentLSAppProxyProto> proxy = rawProxy;
            if (![proxy respondsToSelector:@selector(applicationIdentifier)]) continue;

            NSString* bidNs = [proxy applicationIdentifier];
            if (bidNs == nil || bidNs.length == 0) continue;
            std::string bid([bidNs UTF8String]);

            // Skip our own controller UI to prevent self-looping unless explicitly launched by ID
            if (bid == "com.vxnqr.autoagent") continue;

            NSString* appType = [proxy respondsToSelector:@selector(applicationType)] ? [proxy applicationType] : @"";
            bool isUser = [appType isEqualToString:@"User"];
            bool isAppleSystem = (bid.rfind("com.apple.", 0) == 0);
            bool isTrollStoreSystem = (!isUser && !isAppleSystem);

            if ([proxy respondsToSelector:@selector(appTags)]) {
                NSArray<NSString*>* tags = [proxy appTags];
                if (isAppleSystem && [tags containsObject:@"hidden"]) continue;
            }

            // Keep all User apps, ALL non-Apple System apps (TrollStore apps like Filza, TrollFools, KSign, CopyLog...),
            // and allowlisted visible Apple system apps.
            if (!isUser && isAppleSystem && sysAllow.find(bid) == sysAllow.end()) {
                continue;
            }

            NSString* nameNs = nil;
            if ([proxy respondsToSelector:@selector(localizedName)]) {
                nameNs = [proxy localizedName];
            }
            if ((nameNs == nil || nameNs.length == 0) && [proxy respondsToSelector:@selector(itemName)]) {
                nameNs = [proxy itemName];
            }
            std::string name = (nameNs && nameNs.length > 0) ? std::string([nameNs UTF8String]) : bid;

            std::string bPath, dPath;
            if ([proxy respondsToSelector:@selector(bundleURL)]) {
                NSURL* u = [proxy bundleURL];
                if (u != nil && u.path != nil) bPath = [u.path UTF8String] ?: "";
            }
            if ([proxy respondsToSelector:@selector(dataContainerURL)]) {
                NSURL* u = [proxy dataContainerURL];
                if (u != nil && u.path != nil) dPath = [u.path UTF8String] ?: "";
            }

            result.push_back(InstalledAppInfo{name, bid, bPath, dPath, isUser, isTrollStoreSystem});
        }
    }

    std::sort(result.begin(), result.end(), [](const InstalledAppInfo& a, const InstalledAppInfo& b) {
        bool aNonApple = (a.isUserApp || a.isTrollStoreSystemApp);
        bool bNonApple = (b.isUserApp || b.isTrollStoreSystemApp);
        if (aNonApple != bNonApple) return aNonApple > bNonApple;
        return a.displayName < b.displayName;
    });
    return result;
}

std::string AppLauncher::BuildCompactCatalogText(size_t maxEntries) {
    auto apps = ListVisibleApps();
    std::ostringstream ss;
    size_t count = std::min(maxEntries, apps.size());
    for (size_t i = 0; i < count; ++i) {
        ss << "- " << apps[i].displayName << " -> " << apps[i].bundleId;
        if (apps[i].isTrollStoreSystemApp) ss << " [TrollStore/System]";
        ss << "\n";
    }
    return ss.str();
}

bool AppLauncher::FindAppInfo(const std::string& query, InstalledAppInfo& outInfo) {
    if (query.empty()) return false;
    auto apps = ListVisibleApps();
    std::string qFold = NormalizeStdFold(query);
    std::string aliasBid = ResolveCommonAlias(qFold);
    std::string qCompact = CompactAlnum(qFold);

    for (const auto& app : apps) {
        if (app.bundleId == query || (!aliasBid.empty() && app.bundleId == aliasBid)) {
            outInfo = app;
            return true;
        }
        std::string nFold = NormalizeStdFold(app.displayName);
        std::string bFold = NormalizeStdFold(app.bundleId);
        if (nFold == qFold || bFold == qFold || (!qCompact.empty() && CompactAlnum(nFold) == qCompact)) {
            outInfo = app;
            return true;
        }
    }
    for (const auto& app : apps) {
        std::string nFold = NormalizeStdFold(app.displayName);
        std::string bFold = NormalizeStdFold(app.bundleId);
        if (nFold.find(qFold) != std::string::npos || bFold.find(qFold) != std::string::npos ||
            (!qCompact.empty() && (CompactAlnum(nFold).find(qCompact) != std::string::npos ||
                                   CompactAlnum(bFold).find(qCompact) != std::string::npos))) {
            outInfo = app;
            return true;
        }
    }
    return false;
}

bool AppLauncher::LaunchApp(
    const std::string& bundleIdOrQuery,
    const std::string& fallbackNameQuery,
    std::string& outResolvedBundleId,
    std::string& outError) {
    @autoreleasepool {
        id<AutoAgentLSWorkspaceProto> ws = GetWorkspace();
        auto apps = ListVisibleApps();

        std::string targetBid;

        // 1. Check direct bundleId match or dotted bundle identifier format
        if (!bundleIdOrQuery.empty() && bundleIdOrQuery.find('.') != std::string::npos) {
            targetBid = bundleIdOrQuery;
        }

        // 2. Alias / Fuzzy name lookup across installed apps
        if (targetBid.empty()) {
            std::string qRaw = !fallbackNameQuery.empty() ? fallbackNameQuery : bundleIdOrQuery;
            std::string qFold = NormalizeStdFold(qRaw);

            targetBid = ResolveCommonAlias(qFold);

            if (targetBid.empty() && !qFold.empty()) {
                const std::string qCompact = CompactAlnum(qFold);
                // Exact folded or space-stripped display name match first (e.g. "tik tok" == "TikTok")
                for (const auto& app : apps) {
                    std::string nFold = NormalizeStdFold(app.displayName);
                    std::string bFold = NormalizeStdFold(app.bundleId);
                    if (nFold == qFold || bFold == qFold ||
                        (!qCompact.empty() && CompactAlnum(nFold) == qCompact)) {
                        targetBid = app.bundleId;
                        break;
                    }
                }
            }
            if (targetBid.empty() && !qFold.empty()) {
                const std::string qCompact = CompactAlnum(qFold);
                // Substring match (both normal and space-stripped)
                for (const auto& app : apps) {
                    std::string nFold = NormalizeStdFold(app.displayName);
                    std::string bFold = NormalizeStdFold(app.bundleId);
                    if (nFold.find(qFold) != std::string::npos ||
                        bFold.find(qFold) != std::string::npos ||
                        (!qCompact.empty() &&
                         (CompactAlnum(nFold).find(qCompact) != std::string::npos ||
                          CompactAlnum(bFold).find(qCompact) != std::string::npos))) {
                        targetBid = app.bundleId;
                        break;
                    }
                }
            }
        }

        if (targetBid.empty()) {
            outError = "Không tìm thấy ứng dụng khớp với '" +
                       (!fallbackNameQuery.empty() ? fallbackNameQuery : bundleIdOrQuery) + "'";
            return false;
        }

        outResolvedBundleId = targetBid;
        NSString* bidNs = [NSString stringWithUTF8String:targetBid.c_str()];

        if (ws != nil && [ws respondsToSelector:@selector(openApplicationWithBundleID:)]) {
            if ([ws openApplicationWithBundleID:bidNs]) {
                return true;
            }
        }

        const SpiSymbols& spi = LoadSpi();
        if (spi.SBSLaunchApplicationWithIdentifier != nullptr) {
            int rc = spi.SBSLaunchApplicationWithIdentifier((__bridge CFStringRef)bidNs, false);
            if (rc == 0) {
                return true;
            }
            outError = "SBSLaunchApplicationWithIdentifier trả lỗi " + std::to_string(rc) + " cho " + targetBid;
            return false;
        }

        outError = "openApplicationWithBundleID thất bại cho " + targetBid;
        return false;
    }
}

bool AppLauncher::OpenUrlString(const std::string& rawUrl, std::string& outError) {
    @autoreleasepool {
        std::string normalized = rawUrl;
        if (normalized.find("://") == std::string::npos) {
            normalized = "https://" + normalized;
        }
        NSString* urlNs = [NSString stringWithUTF8String:normalized.c_str()];
        NSURL* url = urlNs ? [NSURL URLWithString:urlNs] : nil;
        if (url == nil) {
            outError = "URL không hợp lệ: " + rawUrl;
            return false;
        }

        id<AutoAgentLSWorkspaceProto> ws = GetWorkspace();
        if (ws != nil) {
            if ([ws respondsToSelector:@selector(openSensitiveURL:withOptions:)]) {
                if ([ws openSensitiveURL:url withOptions:nil]) return true;
            }
            if ([ws respondsToSelector:@selector(openURL:withOptions:)]) {
                if ([ws openURL:url withOptions:nil]) return true;
            }
        }
        outError = "Không thể mở URL qua LSApplicationWorkspace: " + normalized;
        return false;
    }
}

} // namespace autoagent::ios
