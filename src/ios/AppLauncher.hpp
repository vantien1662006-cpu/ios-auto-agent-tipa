#pragma once

#include <string>
#include <vector>

namespace autoagent::ios {

struct InstalledAppInfo {
    std::string displayName;
    std::string bundleId;
    bool isUserApp = false;
};

class AppLauncher {
public:
    static std::vector<InstalledAppInfo> ListVisibleApps();
    static std::string BuildCompactCatalogText(size_t maxEntries = 80);

    // Launches by exact bundleId or fuzzy displayName/alias; writes resolved bundleId to outResolvedBundleId
    static bool LaunchApp(
        const std::string& bundleIdOrQuery,
        const std::string& fallbackNameQuery,
        std::string& outResolvedBundleId,
        std::string& outError);

    static bool OpenUrlString(const std::string& rawUrl, std::string& outError);
};

} // namespace autoagent::ios
