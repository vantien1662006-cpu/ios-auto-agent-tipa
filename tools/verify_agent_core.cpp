#include "core/AgentProtocol.hpp"

#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <iostream>
#include <limits>
#include <string>
#include <vector>

using namespace autoagent::core;

namespace {

int gFailures = 0;

void Check(bool cond, const char* expr, int line) {
    if (!cond) {
        std::fprintf(stderr, "[FAIL] Line %d: %s\n", line, expr);
        ++gFailures;
    }
}

#define EXPECT_TRUE(expr) Check((expr), #expr, __LINE__)

} // namespace

int main() {
    // 1. Test Coordinate Normalization & NaN/Out-of-bounds Rejection
    {
        NormalizedPoint pt{};
        EXPECT_TRUE(NormalizeCoord1000(500.0, 250.0, pt));
        EXPECT_TRUE(std::fabs(pt.unitX - 0.500) < 1e-6);
        EXPECT_TRUE(std::fabs(pt.unitY - 0.250) < 1e-6);

        // Edge clamping to safe digitizer glass margin [0.002 .. 0.998]
        EXPECT_TRUE(NormalizeCoord1000(0.0, 1000.0, pt));
        EXPECT_TRUE(std::fabs(pt.unitX - 0.002) < 1e-6);
        EXPECT_TRUE(std::fabs(pt.unitY - 0.998) < 1e-6);

        // Reject NaN, Inf, and absurd coordinates
        EXPECT_TRUE(!NormalizeCoord1000(std::numeric_limits<double>::quiet_NaN(), 500.0, pt));
        EXPECT_TRUE(!NormalizeCoord1000(500.0, std::numeric_limits<double>::infinity(), pt));
        EXPECT_TRUE(!NormalizeCoord1000(2500.0, 500.0, pt));
        EXPECT_TRUE(!NormalizeCoord1000(-200.0, 500.0, pt));
    }

    // 2. Test Vietnamese UTF-8 + UTF-16 Surrogate Pair JSON Parsing & Code-Fence Extraction
    {
        std::string noisyLlm =
            "Đây là bước tiếp theo:\n```json\n"
            "{\n"
            "  \"thought\": \"Nhập tìm kiếm Tiếng Việt có dấu \\ud83d\\udcf1\",\n"
            "  \"action\": \"type_text\",\n"
            "  \"text\": \"Thời tiết TP. Hồ Chí Minh hôm nay\",\n"
            "  \"submit\": true\n"
            "}\n```\n";

        AgentAction act;
        std::string err;
        EXPECT_TRUE(ParseActionJson(noisyLlm, act, err));
        EXPECT_TRUE(act.type == ActionType::TypeText);
        EXPECT_TRUE(act.text == "Thời tiết TP. Hồ Chí Minh hôm nay");
        EXPECT_TRUE(act.submit == true);
        EXPECT_TRUE(act.thought.find("📱") != std::string::npos);
    }

    // 3. Test All Action Types & Validation Guards
    {
        AgentAction act;
        std::string err;

        EXPECT_TRUE(ParseActionJson(R"({"action":"tap","x":410,"y":820,"thought":"Bấm nút Tìm"})", act, err));
        EXPECT_TRUE(act.type == ActionType::Tap && std::fabs(act.start.unitX - 0.41) < 1e-6);

        EXPECT_TRUE(ParseActionJson(R"({"action":"swipe","x":500,"y":780,"x2":500,"y2":220,"duration_ms":400})", act, err));
        EXPECT_TRUE(act.type == ActionType::Swipe && act.durationMs == 400);

        EXPECT_TRUE(ParseActionJson(R"({"action":"open_app","bundle_id":"com.apple.mobilesafari","text":"Safari"})", act, err));
        EXPECT_TRUE(act.type == ActionType::OpenApp && act.bundleId == "com.apple.mobilesafari");

        EXPECT_TRUE(ParseActionJson(R"({"action":"done","result":"Đã bật Chế độ nguồn điện thấp"})", act, err));
        EXPECT_TRUE(act.type == ActionType::Done && act.result == "Đã bật Chế độ nguồn điện thấp");

        // Missing coordinates on tap must fail cleanly
        EXPECT_TRUE(!ParseActionJson(R"({"action":"tap","x":500})", act, err));
        // Empty text on type_text must fail cleanly
        EXPECT_TRUE(!ParseActionJson(R"({"action":"type_text","text":""})", act, err));
    }

    // 4. Test Gemini 2.5 Thinking Response Extraction (skips internal thought parts)
    {
        std::string geminiRaw = R"({
            "candidates": [{
                "content": {
                    "role": "model",
                    "parts": [
                        {"thought": true, "text": "Internal reasoning trace..."},
                        {"text": "{\"thought\":\"Mở Cài đặt\",\"action\":\"open_app\",\"bundle_id\":\"com.apple.Preferences\"}"}
                    ]
                }
            }]
        })";

        std::string extracted, err;
        EXPECT_TRUE(ExtractLlmTextFromProviderResponse(ProviderKind::Gemini, geminiRaw, extracted, err));
        AgentAction act;
        EXPECT_TRUE(ParseActionJson(extracted, act, err));
        EXPECT_TRUE(act.type == ActionType::OpenApp && act.bundleId == "com.apple.Preferences");
    }

    // 5. Test OpenAI Vision Request & Response Round-Trip
    {
        AgentConfig cfg;
        cfg.provider = ProviderKind::OpenAICompat;
        cfg.apiKey = "sk-test-1234567890";
        cfg.model = "gpt-4.1-mini";
        cfg.baseUrl = "https://api.openai.com/v1/";

        EXPECT_TRUE(BuildOpenAIEndpointUrl(cfg) == "https://api.openai.com/v1/chat/completions");
        std::string reqJson = BuildOpenAIRequestJson(cfg, "SYS", "USER", "AAAA");
        JsonValue parsedReq;
        std::string err;
        EXPECT_TRUE(ParseJson(reqJson, parsedReq, err));
        EXPECT_TRUE(parsedReq.GetString("model") == "gpt-4.1-mini");

        // Secret masking round-trip must preserve existing real API key
        JsonValue masked = cfg.ToJson(true);
        EXPECT_TRUE(masked.GetString("api_key") != cfg.apiKey);
        AgentConfig merged = AgentConfig::FromJson(masked, cfg);
        EXPECT_TRUE(merged.apiKey == "sk-test-1234567890");
    }

    // 6. Test Stuck-Loop Detector (quantized 20/1000 coordinate jitter bucket)
    {
        AgentAction a1, a2, a3;
        std::string err;
        ParseActionJson(R"({"action":"tap","x":502,"y":304})", a1, err);
        ParseActionJson(R"({"action":"tap","x":509,"y":311})", a2, err);
        ParseActionJson(R"({"action":"tap","x":505,"y":301})", a3, err);

        std::vector<std::string> fps = {a1.Fingerprint(), a2.Fingerprint(), a3.Fingerprint()};
        EXPECT_TRUE(IsRepeatedStuckLoop(fps, 3));
    }

    if (gFailures == 0) {
        std::printf("[PASS] All AutoAgent core protocol, coordinate, UTF-8/Vietnamese JSON, and loop-guard checks passed.\n");
        return 0;
    }
    std::fprintf(stderr, "[FAIL] %d check(s) failed.\n", gFailures);
    return 1;
}
