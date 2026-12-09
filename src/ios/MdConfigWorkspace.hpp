#pragma once

#include "core/AgentProtocol.hpp"
#include <string>
#include <vector>

namespace autoagent::ios {

struct MdFileEntry {
    std::string fileName;
    std::string fullPath;
    size_t sizeBytes = 0;
    bool enabled = true;
    std::string summaryLine;
};

class MdConfigWorkspace {
public:
    static MdConfigWorkspace& Instance();

    void EnsureInitialized();
    std::string RootConfigDir() const;

    // Instant local settings persistence (zero network / zero socket timeout)
    core::AgentConfig LoadSettings();
    bool SaveSettings(const core::AgentConfig& cfg, std::string& outError);

    // GEMINI.md
    std::string ReadGeminiMd();
    bool WriteGeminiMd(const std::string& content, std::string& outError);

    // folder = "rules" or "skills"
    std::vector<MdFileEntry> ListMdFiles(const std::string& folder);
    bool ReadMdFile(const std::string& folder, const std::string& fileName, std::string& outContent);
    bool WriteMdFile(const std::string& folder, const std::string& fileName, const std::string& content, std::string& outError);
    bool DeleteMdFile(const std::string& folder, const std::string& fileName);

    bool IsRuleEnabled(const std::string& fileName);
    void SetRuleEnabled(const std::string& fileName, bool enabled);

    core::CustomMdContext BuildActivePromptContext();

private:
    MdConfigWorkspace() = default;
    std::string SanitizeMdFileName(const std::string& rawName) const;
    std::string FolderPath(const std::string& folder) const;

    bool initialized_ = false;
    std::string rootDir_;
};

} // namespace autoagent::ios
