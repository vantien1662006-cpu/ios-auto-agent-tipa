#pragma once

#include <cmath>
#include <cstdint>
#include <string>
#include <utility>
#include <vector>

namespace autoagent::core {

// ---------------------------------------------------------------------------
// RFC-8259 JSON Value & Parser/Serializer (UTF-8 & Vietnamese safe)
// ---------------------------------------------------------------------------
enum class JsonType {
    Null,
    Bool,
    Number,
    String,
    Array,
    Object
};

struct JsonValue {
    JsonType type = JsonType::Null;
    bool boolVal = false;
    double numVal = 0.0;
    std::string strVal;
    std::vector<JsonValue> arrVal;
    std::vector<std::pair<std::string, JsonValue>> objVal;

    static JsonValue MakeNull() { return JsonValue{}; }
    static JsonValue MakeBool(bool b) {
        JsonValue v;
        v.type = JsonType::Bool;
        v.boolVal = b;
        return v;
    }
    static JsonValue MakeNumber(double n) {
        JsonValue v;
        v.type = JsonType::Number;
        v.numVal = std::isfinite(n) ? n : 0.0;
        return v;
    }
    static JsonValue MakeString(std::string s) {
        JsonValue v;
        v.type = JsonType::String;
        v.strVal = std::move(s);
        return v;
    }
    static JsonValue MakeArray() {
        JsonValue v;
        v.type = JsonType::Array;
        return v;
    }
    static JsonValue MakeObject() {
        JsonValue v;
        v.type = JsonType::Object;
        return v;
    }

    void Push(JsonValue item) {
        if (type == JsonType::Array) {
            arrVal.push_back(std::move(item));
        }
    }

    void Set(const std::string& key, JsonValue val) {
        if (type != JsonType::Object) return;
        for (auto& kv : objVal) {
            if (kv.first == key) {
                kv.second = std::move(val);
                return;
            }
        }
        objVal.emplace_back(key, std::move(val));
    }

    const JsonValue* Find(const std::string& key) const {
        if (type != JsonType::Object) return nullptr;
        for (const auto& kv : objVal) {
            if (kv.first == key) return &kv.second;
        }
        return nullptr;
    }

    std::string GetString(const std::string& key, const std::string& def = "") const {
        const JsonValue* v = Find(key);
        if (!v) return def;
        if (v->type == JsonType::String) return v->strVal;
        return def;
    }

    double GetNumber(const std::string& key, double def = 0.0) const {
        const JsonValue* v = Find(key);
        if (!v) return def;
        if (v->type == JsonType::Number && std::isfinite(v->numVal)) return v->numVal;
        if (v->type == JsonType::String) {
            try {
                double parsed = std::stod(v->strVal);
                return std::isfinite(parsed) ? parsed : def;
            } catch (...) {
                return def;
            }
        }
        return def;
    }

    bool GetBool(const std::string& key, bool def = false) const {
        const JsonValue* v = Find(key);
        if (!v) return def;
        if (v->type == JsonType::Bool) return v->boolVal;
        if (v->type == JsonType::Number) return v->numVal != 0.0;
        if (v->type == JsonType::String) {
            return (v->strVal == "true" || v->strVal == "1" || v->strVal == "yes");
        }
        return def;
    }
};

bool ParseJson(const std::string& input, JsonValue& outValue, std::string& outError);
std::string SerializeJson(const JsonValue& value);
std::string ExtractFirstJsonObject(const std::string& rawText);

// ---------------------------------------------------------------------------
// Configuration & Coordinate Helpers
// ---------------------------------------------------------------------------
enum class ProviderKind {
    Gemini,
    OpenAICompat
};

struct AgentConfig {
    ProviderKind provider = ProviderKind::Gemini;
    std::string apiKey;
    std::string model = "gemini-4-carbon";
    std::string baseUrl = "https://generativelanguage.googleapis.com";
    int maxSteps = 18;
    int stepDelayMs = 950;
    double captureScale = 0.50;
    double jpegQuality = 0.72;
    bool voiceReplyEnabled = true;

    JsonValue ToJson(bool maskSecrets = false) const;
    static AgentConfig FromJson(const JsonValue& obj, const AgentConfig& previous);
    static AgentConfig FromJson(const JsonValue& obj);
};

struct NormalizedPoint {
    double norm1000X = 500.0;
    double norm1000Y = 500.0;
    double unitX = 0.5;
    double unitY = 0.5;
};

bool NormalizeCoord1000(double rawX1000, double rawY1000, NormalizedPoint& outPt);

// ---------------------------------------------------------------------------
// Conversational Multi-Tool Chat Agent Protocol
// ---------------------------------------------------------------------------
struct ChatTurnMessage {
    std::string role; // "user" | "assistant"
    std::string text;
};

struct ToolObservation {
    int stepIndex = 0;
    std::string toolName;
    std::string argsSummary;
    std::string resultJsonOrText;
    std::string attachedBase64Jpeg; // Non-empty when a screen capture was produced
};

struct AgentActionCall {
    std::string toolName;
    JsonValue toolArgs;
    std::string statusLabel;
};

struct AgentTurnDecision {
    bool isFinalReply = false;
    bool finishAfterActions = false;
    std::string thought;
    std::string statusLabel; // Short Vietnamese status badge for UI
    std::string replyText;   // Populated when isFinalReply == true or finishAfterActions == true
    std::string toolName;    // Primary/first tool name
    JsonValue toolArgs;      // Primary/first tool arguments
    std::vector<AgentActionCall> batchActions;
};

struct SkillSummaryItem {
    std::string fileName;
    std::string firstLineSummary;
};

struct CustomMdContext {
    std::string geminiMdContent;
    std::vector<std::pair<std::string, std::string>> activeRules; // (filename, content)
    std::vector<SkillSummaryItem> availableSkills;
    std::string liveSystemSnapshot; // Real-time iPhone hardware state + all installed apps & bundle IDs
};

std::string BuildChatAgentSystemPrompt(const CustomMdContext& mdCtx = CustomMdContext{});

std::string BuildAgentStepPrompt(
    const std::vector<ChatTurnMessage>& recentConversation,
    const std::string& currentUserMessage,
    const std::vector<ToolObservation>& currentTurnObservations,
    int currentStep,
    int maxSteps,
    bool stuckWarning);

std::string BuildGeminiEndpointUrl(const AgentConfig& cfg);
std::string BuildOpenAIEndpointUrl(const AgentConfig& cfg);

std::string BuildGeminiRequestJson(
    const AgentConfig& cfg,
    const std::string& systemPrompt,
    const std::string& userPrompt,
    const std::string& base64Jpeg);

std::string BuildOpenAIRequestJson(
    const AgentConfig& cfg,
    const std::string& systemPrompt,
    const std::string& userPrompt,
    const std::string& base64Jpeg);

bool ExtractLlmTextFromProviderResponse(
    ProviderKind provider,
    const std::string& rawHttpBody,
    std::string& outModelText,
    std::string& outError);

bool ParseAgentTurnDecision(
    const std::string& rawModelText,
    AgentTurnDecision& outDecision,
    std::string& outError);

std::string StripMarkdownForSpeech(const std::string& markdownText);
bool IsRepeatedStuckLoop(const std::vector<std::string>& recentFingerprints, int threshold = 3);

} // namespace autoagent::core
