#include "core/AgentProtocol.hpp"

#include <cmath>
#include <cstdio>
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
    // 1. Coordinate normalization
    {
        NormalizedPoint pt{};
        EXPECT_TRUE(NormalizeCoord1000(500.0, 250.0, pt));
        EXPECT_TRUE(std::fabs(pt.unitX - 0.500) < 1e-6);
        EXPECT_TRUE(std::fabs(pt.unitY - 0.250) < 1e-6);
        EXPECT_TRUE(!NormalizeCoord1000(std::numeric_limits<double>::quiet_NaN(), 500.0, pt));
        EXPECT_TRUE(!NormalizeCoord1000(2200.0, 500.0, pt));
    }

    // 2. Custom .md Workspace Prompt Injection (GEMINI.md + rules/*.md + skills/*.md)
    {
        CustomMdContext mdCtx;
        mdCtx.geminiMdContent = "Luôn xưng tôi - bạn.";
        mdCtx.activeRules.push_back({"argon_n2.md", "Đi thẳng vào số liệu kỹ thuật."});
        mdCtx.availableSkills.push_back({"quet_va_toi_uu_may.md", "Quy trình kiểm tra RAM và dọn file tạm"});

        std::string sys = BuildChatAgentSystemPrompt(mdCtx);
        EXPECT_TRUE(sys.find("<GEMINI_MD>") != std::string::npos);
        EXPECT_TRUE(sys.find("argon_n2.md") != std::string::npos);
        EXPECT_TRUE(sys.find("quet_va_toi_uu_may.md") != std::string::npos);
        EXPECT_TRUE(sys.find("manage_md") != std::string::npos);
    }

    // 3. ParseAgentTurnDecision: Tool Call & Direct Conversational Reply
    {
        std::string toolJson = R"(```json
        {
          "type": "tool",
          "thought": "Chủ máy yêu cầu quét kiểm tra toàn bộ máy",
          "status": "Đang quét an toàn hệ thống & dylib...",
          "tool": "system_audit",
          "args": {}
        }
        ```)";
        AgentTurnDecision d1;
        std::string err;
        EXPECT_TRUE(ParseAgentTurnDecision(toolJson, d1, err));
        EXPECT_TRUE(!d1.isFinalReply);
        EXPECT_TRUE(d1.toolName == "system_audit");
        EXPECT_TRUE(d1.statusLabel.find("quét") != std::string::npos);

        std::string replyJson = R"({
          "type": "reply",
          "thought": "Đã có đủ kết quả",
          "reply": "Máy iPhone 14 của bạn đang trống 48.2 GB và không phát hiện thư viện lạ."
        })";
        AgentTurnDecision d2;
        EXPECT_TRUE(ParseAgentTurnDecision(replyJson, d2, err));
        EXPECT_TRUE(d2.isFinalReply);
        EXPECT_TRUE(d2.replyText.find("48.2 GB") != std::string::npos);
    }

    // 4. StripMarkdownForSpeech for Vietnamese TTS
    {
        std::string cleaned = StripMarkdownForSpeech("**Kết quả**: `RAM` trống *1200 MB*");
        EXPECT_TRUE(cleaned == "Kết quả: RAM trống 1200 MB");
    }

    // 5. Gemini 2.5 Thinking parts skipping & secret masking round-trip
    {
        std::string geminiRaw = R"({
            "candidates": [{
                "content": {
                    "role": "model",
                    "parts": [
                        {"thought": true, "text": "Internal reasoning..."},
                        {"text": "{\"type\":\"tool\",\"tool\":\"device_status\",\"args\":{}}"}
                    ]
                }
            }]
        })";
        std::string extracted, err;
        EXPECT_TRUE(ExtractLlmTextFromProviderResponse(ProviderKind::Gemini, geminiRaw, extracted, err));
        AgentTurnDecision d;
        EXPECT_TRUE(ParseAgentTurnDecision(extracted, d, err));
        EXPECT_TRUE(!d.isFinalReply && d.toolName == "device_status");

        AgentConfig cfg;
        cfg.apiKey = "AIzaSyTestKey123456";
        cfg.model = "gemini-4-hydrogen";
        EXPECT_TRUE(BuildGeminiEndpointUrl(cfg) ==
                    "https://generativelanguage.googleapis.com/v1beta/models/gemini-4-hydrogen:generateContent?key=AIzaSyTestKey123456");

        // Verify native AQ.* (Antigravity / Vertex AI Express Mode) auto-routing + Gemini 4 Carbon
        AgentConfig aqCfg;
        aqCfg.apiKey = "AQ.Ab8RN6TestExpressKey";
        aqCfg.model = "gemini-4-carbon";
        EXPECT_TRUE(BuildGeminiEndpointUrl(aqCfg) ==
                    "https://aiplatform.googleapis.com/v1beta1/publishers/google/models/gemini-4-carbon:generateContent?key=AQ.Ab8RN6TestExpressKey");

        // Verify Gemini 4 LOW thinkingLevel & removal of deprecated temperature parameter
        std::string gem4Req = BuildGeminiRequestJson(cfg, "sys", "Hello", "");
        EXPECT_TRUE(gem4Req.find("\"thinkingLevel\":\"LOW\"") != std::string::npos);
        EXPECT_TRUE(gem4Req.find("\"maxOutputTokens\":32768") != std::string::npos);
        EXPECT_TRUE(gem4Req.find("\"temperature\"") == std::string::npos);

        // Verify Gemini 4 multi-part non-thought text concatenation & truncated JSON rejection
        std::string multiPartRaw = R"({
            "candidates": [{
                "content": {
                    "role": "model",
                    "parts": [
                        {"thought": true, "text": "Thinking..."},
                        {"text": "{\"type\":\"reply\",\"thought\":\"Chao hoi\",\"reply\":\"Ch"},
                        {"text": "ào bạn! Tôi là Antigravity iOS.\"}"}
                    ]
                }
            }]
        })";
        std::string multiExtracted;
        EXPECT_TRUE(ExtractLlmTextFromProviderResponse(ProviderKind::Gemini, multiPartRaw, multiExtracted, err));
        AgentTurnDecision multiDec;
        EXPECT_TRUE(ParseAgentTurnDecision(multiExtracted, multiDec, err));
        EXPECT_TRUE(multiDec.isFinalReply);
        EXPECT_TRUE(multiDec.replyText == "Chào bạn! Tôi là Antigravity iOS.");

        // Verify truncated JSON starting with '{' is rejected for retry instead of leaking raw JSON to UI
        AgentTurnDecision truncDec;
        std::string truncErr;
        EXPECT_TRUE(!ParseAgentTurnDecision("{\"type\":\"reply\",\"thought\":\"abc\",\"reply\":\"Ch", truncDec, truncErr));

        // Verify v3.0.0 Single-Trip Siri Instant Exec ("type": "exec" + batch "actions" + immediate "reply")
        std::string siriExecJson = R"({
            "type": "exec",
            "status": "Bật đèn pin và mở nhạc",
            "actions": [
                {"tool": "set_flashlight", "args": {"on": true}},
                {"tool": "play_media", "args": {"app": "youtube", "query": "Lạc Trôi"}}
            ],
            "reply": "Đã bật đèn pin và phát bài Lạc Trôi trên YouTube."
        })";
        AgentTurnDecision execDec;
        EXPECT_TRUE(ParseAgentTurnDecision(siriExecJson, execDec, err));
        EXPECT_TRUE(!execDec.isFinalReply);
        EXPECT_TRUE(execDec.finishAfterActions);
        EXPECT_TRUE(execDec.batchActions.size() == 2);
        EXPECT_TRUE(execDec.batchActions[0].toolName == "set_flashlight");
        EXPECT_TRUE(execDec.batchActions[1].toolName == "play_media");
        EXPECT_TRUE(execDec.replyText.find("Lạc Trôi") != std::string::npos);

        // Verify flash-lite uses MINIMAL thinkingLevel (<0.5s latency) while gemini-4 uses LOW
        AgentConfig liteCfg;
        liteCfg.model = "gemini-3.1-flash-lite";
        std::string liteReq = BuildGeminiRequestJson(liteCfg, "sys", "Bật đèn pin", "");
        EXPECT_TRUE(liteReq.find("\"thinkingLevel\":\"MINIMAL\"") != std::string::npos);

        // Verify <LIVE_IPHONE_SYSTEM_STATE> pre-injection into system prompt
        CustomMdContext liveCtx;
        liveCtx.liveSystemSnapshot = "- TikTok -> com.ss.iphone.ugc.Ame\n- Pin: 100%";
        std::string liveSys = BuildChatAgentSystemPrompt(liveCtx);
        EXPECT_TRUE(liveSys.find("<LIVE_IPHONE_SYSTEM_STATE>") != std::string::npos);
        EXPECT_TRUE(liveSys.find("com.ss.iphone.ugc.Ame") != std::string::npos);

        cfg.voiceReplyEnabled = true;
        JsonValue masked = cfg.ToJson(true);
        AgentConfig merged = AgentConfig::FromJson(masked, cfg);
        EXPECT_TRUE(merged.apiKey == "AIzaSyTestKey123456");
    }

    if (gFailures == 0) {
        std::printf("[PASS] All Antigravity iOS v2.0.0 chat, .md config, voice TTS, and tool protocol checks passed.\n");
        return 0;
    }
    std::fprintf(stderr, "[FAIL] %d check(s) failed.\n", gFailures);
    return 1;
}
