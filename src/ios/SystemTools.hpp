#pragma once

#include "core/AgentProtocol.hpp"
#import <Foundation/Foundation.h>
#include <atomic>
#include <string>

namespace autoagent::ios {

struct ToolExecutionOutput {
    std::string resultJsonOrText;
    std::string attachedBase64Jpeg;
    NSData* attachedJpegData = nil;
};

class SystemToolsExecutor {
public:
    static std::string BuildLiveSystemSnapshot();

    static bool TryInstantLocalSiriReflex(
        const std::string& rawUserText,
        const core::AgentConfig& cfg,
        const std::atomic<bool>& abortFlag,
        std::string& outStatusPill,
        std::string& outReplyText);

    static ToolExecutionOutput ExecuteTool(
        const std::string& toolName,
        const core::JsonValue& args,
        const core::AgentConfig& cfg,
        const std::atomic<bool>& abortFlag);
};

} // namespace autoagent::ios
