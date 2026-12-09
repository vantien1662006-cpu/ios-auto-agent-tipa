#pragma once

#include <cmath>
#include <cstdint>
#include <string>
#include <unordered_map>
#include <vector>

namespace autoagent::core {

// ---------------------------------------------------------------------------
// Minimal RFC-8259 JSON Value & Parser/Serializer (UTF-8 & Vietnamese safe)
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
// Agent Configuration & Action Model
// ---------------------------------------------------------------------------
enum class ProviderKind {
    Gemini,
    OpenAICompat
};

struct AgentConfig {
    ProviderKind provider = ProviderKind::Gemini;
    std::string apiKey;
    std::string model = "gemini-2.5-flash";
    std::string baseUrl = "https://generativelanguage.googleapis.com";
    int maxSteps = 25;
    int stepDelayMs = 1100;
    double captureScale = 0.50;
    double jpegQuality = 0.72;
    std::string telegramBotToken;
    std::string telegramChatId;

    JsonValue ToJson(bool maskSecrets = false) const;
    static AgentConfig FromJson(const JsonValue& obj, const AgentConfig& previous);
    static AgentConfig FromJson(const JsonValue& obj);
};

enum class ActionType {
    Tap,
    DoubleTap,
    LongPress,
    Swipe,
    TypeText,
    ClearText,
    PressKey,
    OpenApp,
    OpenUrl,
    Home,
    Wait,
    Done,
    Fail
};

struct NormalizedPoint {
    double norm1000X = 500.0; // [0..1000]
    double norm1000Y = 500.0; // [0..1000]
    double unitX = 0.5;       // [0..1] physical LCD digitizer space
    double unitY = 0.5;       // [0..1] physical LCD digitizer space
};

struct AgentAction {
    ActionType type = ActionType::Fail;
    std::string thought;
    NormalizedPoint start;
    NormalizedPoint end;
    int durationMs = 350;
    std::string text;
    bool submit = false;
    std::string bundleId;
    std::string url;
    std::string key;
    std::string result;

    std::string ActionName() const;
    std::string Fingerprint() const;
};

struct StepRecord {
    int stepIndex = 0;
    std::string actionSummary;
    std::string thought;
    std::string executionNote;
};

// Coordinate conversion: [0..1000] Vision LLM space -> safe clamped [0.002..0.998] HID digitizer unit space.
// Coordinate system: top-left origin (0, 0) = top-left physical LCD; +X right, +Y down.
bool NormalizeCoord1000(double rawX1000, double rawY1000, NormalizedPoint& outPt);

std::string BuildSystemPrompt(const std::string& installedAppsCatalog);

std::string BuildUserTurnPrompt(
    const std::string& goal,
    int currentStep,
    int maxSteps,
    int screenWidthPx,
    int screenHeightPx,
    const std::vector<StepRecord>& history,
    bool stuckLoopWarning);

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

bool ParseActionJson(
    const std::string& rawModelText,
    AgentAction& outAction,
    std::string& outError);

bool IsRepeatedStuckLoop(const std::vector<std::string>& recentFingerprints, int threshold = 3);

} // namespace autoagent::core
