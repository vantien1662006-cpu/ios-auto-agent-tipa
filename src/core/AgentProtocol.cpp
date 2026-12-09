#include "core/AgentProtocol.hpp"

#include <algorithm>
#include <cctype>
#include <cstdio>
#include <cstdlib>
#include <sstream>

namespace autoagent::core {

namespace {

void AppendUtf8Codepoint(uint32_t cp, std::string& out) {
    if (cp <= 0x7F) {
        out.push_back(static_cast<char>(cp));
    } else if (cp <= 0x7FF) {
        out.push_back(static_cast<char>(0xC0 | ((cp >> 6) & 0x1F)));
        out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    } else if (cp <= 0xFFFF) {
        out.push_back(static_cast<char>(0xE0 | ((cp >> 12) & 0x0F)));
        out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
        out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    } else if (cp <= 0x10FFFF) {
        out.push_back(static_cast<char>(0xF0 | ((cp >> 18) & 0x07)));
        out.push_back(static_cast<char>(0x80 | ((cp >> 12) & 0x3F)));
        out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
        out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    }
}

class JsonParser {
public:
    explicit JsonParser(const std::string& src) : s_(src), pos_(0) {}

    bool ParseRoot(JsonValue& out, std::string& err) {
        SkipWs();
        if (!ParseValue(out, err, 0)) return false;
        SkipWs();
        if (pos_ != s_.size()) {
            err = "Trailing characters after JSON root at byte " + std::to_string(pos_);
            return false;
        }
        return true;
    }

private:
    const std::string& s_;
    size_t pos_;

    void SkipWs() {
        while (pos_ < s_.size()) {
            unsigned char c = static_cast<unsigned char>(s_[pos_]);
            if (c == ' ' || c == '\t' || c == '\r' || c == '\n') {
                ++pos_;
            } else {
                break;
            }
        }
    }

    bool MatchLiteral(const char* lit) {
        size_t i = 0;
        while (lit[i] != '\0') {
            if (pos_ + i >= s_.size() || s_[pos_ + i] != lit[i]) return false;
            ++i;
        }
        pos_ += i;
        return true;
    }

    bool ParseHex4(uint32_t& outHex) {
        if (pos_ + 4 > s_.size()) return false;
        uint32_t v = 0;
        for (size_t i = 0; i < 4; ++i) {
            char c = s_[pos_ + i];
            v <<= 4;
            if (c >= '0' && c <= '9') v |= static_cast<uint32_t>(c - '0');
            else if (c >= 'a' && c <= 'f') v |= static_cast<uint32_t>(10 + (c - 'a'));
            else if (c >= 'A' && c <= 'F') v |= static_cast<uint32_t>(10 + (c - 'A'));
            else return false;
        }
        pos_ += 4;
        outHex = v;
        return true;
    }

    bool ParseStringRaw(std::string& out, std::string& err) {
        if (pos_ >= s_.size() || s_[pos_] != '"') {
            err = "Expected '\"' at byte " + std::to_string(pos_);
            return false;
        }
        ++pos_;
        out.clear();
        while (pos_ < s_.size()) {
            char c = s_[pos_++];
            if (c == '"') {
                return true;
            }
            if (c == '\\') {
                if (pos_ >= s_.size()) {
                    err = "Unterminated escape in string";
                    return false;
                }
                char esc = s_[pos_++];
                switch (esc) {
                    case '"': out.push_back('"'); break;
                    case '\\': out.push_back('\\'); break;
                    case '/': out.push_back('/'); break;
                    case 'b': out.push_back('\b'); break;
                    case 'f': out.push_back('\f'); break;
                    case 'n': out.push_back('\n'); break;
                    case 'r': out.push_back('\r'); break;
                    case 't': out.push_back('\t'); break;
                    case 'u': {
                        uint32_t h1 = 0;
                        if (!ParseHex4(h1)) {
                            err = "Invalid \\uXXXX escape";
                            return false;
                        }
                        if (h1 >= 0xD800 && h1 <= 0xDBFF) {
                            if (pos_ + 2 <= s_.size() && s_[pos_] == '\\' && s_[pos_ + 1] == 'u') {
                                pos_ += 2;
                                uint32_t h2 = 0;
                                if (!ParseHex4(h2) || h2 < 0xDC00 || h2 > 0xDFFF) {
                                    err = "Invalid UTF-16 low surrogate";
                                    return false;
                                }
                                uint32_t cp = 0x10000 + (((h1 - 0xD800) << 10) | (h2 - 0xDC00));
                                AppendUtf8Codepoint(cp, out);
                            } else {
                                AppendUtf8Codepoint(0xFFFD, out);
                            }
                        } else {
                            AppendUtf8Codepoint(h1, out);
                        }
                        break;
                    }
                    default:
                        out.push_back(esc);
                        break;
                }
            } else {
                out.push_back(c);
            }
        }
        err = "Unterminated JSON string";
        return false;
    }

    bool ParseNumber(JsonValue& out, std::string& err) {
        size_t start = pos_;
        if (s_[pos_] == '-') ++pos_;
        if (pos_ >= s_.size() || !std::isdigit(static_cast<unsigned char>(s_[pos_]))) {
            err = "Invalid number at byte " + std::to_string(start);
            return false;
        }
        while (pos_ < s_.size() && std::isdigit(static_cast<unsigned char>(s_[pos_]))) ++pos_;
        if (pos_ < s_.size() && s_[pos_] == '.') {
            ++pos_;
            if (pos_ >= s_.size() || !std::isdigit(static_cast<unsigned char>(s_[pos_]))) {
                err = "Invalid fractional number at byte " + std::to_string(start);
                return false;
            }
            while (pos_ < s_.size() && std::isdigit(static_cast<unsigned char>(s_[pos_]))) ++pos_;
        }
        if (pos_ < s_.size() && (s_[pos_] == 'e' || s_[pos_] == 'E')) {
            ++pos_;
            if (pos_ < s_.size() && (s_[pos_] == '+' || s_[pos_] == '-')) ++pos_;
            if (pos_ >= s_.size() || !std::isdigit(static_cast<unsigned char>(s_[pos_]))) {
                err = "Invalid exponent at byte " + std::to_string(start);
                return false;
            }
            while (pos_ < s_.size() && std::isdigit(static_cast<unsigned char>(s_[pos_]))) ++pos_;
        }
        std::string token = s_.substr(start, pos_ - start);
        char* endPtr = nullptr;
        double val = std::strtod(token.c_str(), &endPtr);
        if (!endPtr || *endPtr != '\0' || !std::isfinite(val)) {
            err = "Out-of-range JSON number: " + token;
            return false;
        }
        out = JsonValue::MakeNumber(val);
        return true;
    }

    bool ParseArray(JsonValue& out, std::string& err, int depth) {
        ++pos_; // '['
        out = JsonValue::MakeArray();
        SkipWs();
        if (pos_ < s_.size() && s_[pos_] == ']') {
            ++pos_;
            return true;
        }
        while (pos_ < s_.size()) {
            JsonValue elem;
            if (!ParseValue(elem, err, depth + 1)) return false;
            out.arrVal.push_back(std::move(elem));
            SkipWs();
            if (pos_ < s_.size() && s_[pos_] == ',') {
                ++pos_;
                SkipWs();
            } else if (pos_ < s_.size() && s_[pos_] == ']') {
                ++pos_;
                return true;
            } else {
                err = "Expected ',' or ']' in array at byte " + std::to_string(pos_);
                return false;
            }
        }
        err = "Unterminated JSON array";
        return false;
    }

    bool ParseObject(JsonValue& out, std::string& err, int depth) {
        ++pos_; // '{'
        out = JsonValue::MakeObject();
        SkipWs();
        if (pos_ < s_.size() && s_[pos_] == '}') {
            ++pos_;
            return true;
        }
        while (pos_ < s_.size()) {
            SkipWs();
            std::string key;
            if (!ParseStringRaw(key, err)) return false;
            SkipWs();
            if (pos_ >= s_.size() || s_[pos_] != ':') {
                err = "Expected ':' after object key at byte " + std::to_string(pos_);
                return false;
            }
            ++pos_;
            SkipWs();
            JsonValue val;
            if (!ParseValue(val, err, depth + 1)) return false;
            out.Set(key, std::move(val));
            SkipWs();
            if (pos_ < s_.size() && s_[pos_] == ',') {
                ++pos_;
                SkipWs();
            } else if (pos_ < s_.size() && s_[pos_] == '}') {
                ++pos_;
                return true;
            } else {
                err = "Expected ',' or '}' in object at byte " + std::to_string(pos_);
                return false;
            }
        }
        err = "Unterminated JSON object";
        return false;
    }

    bool ParseValue(JsonValue& out, std::string& err, int depth) {
        if (depth > 64) {
            err = "JSON nesting depth exceeded 64";
            return false;
        }
        SkipWs();
        if (pos_ >= s_.size()) {
            err = "Unexpected end of JSON input";
            return false;
        }
        char c = s_[pos_];
        if (c == '"') {
            std::string str;
            if (!ParseStringRaw(str, err)) return false;
            out = JsonValue::MakeString(std::move(str));
            return true;
        }
        if (c == '{') return ParseObject(out, err, depth);
        if (c == '[') return ParseArray(out, err, depth);
        if (c == 't') {
            if (MatchLiteral("true")) {
                out = JsonValue::MakeBool(true);
                return true;
            }
        } else if (c == 'f') {
            if (MatchLiteral("false")) {
                out = JsonValue::MakeBool(false);
                return true;
            }
        } else if (c == 'n') {
            if (MatchLiteral("null")) {
                out = JsonValue::MakeNull();
                return true;
            }
        } else if (c == '-' || std::isdigit(static_cast<unsigned char>(c))) {
            return ParseNumber(out, err);
        }
        err = std::string("Unexpected token at byte ") + std::to_string(pos_);
        return false;
    }
};

void EscapeJsonString(const std::string& s, std::string& out) {
    out.push_back('"');
    for (unsigned char c : s) {
        switch (c) {
            case '"': out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\b': out += "\\b"; break;
            case '\f': out += "\\f"; break;
            case '\n': out += "\\n"; break;
            case '\r': out += "\\r"; break;
            case '\t': out += "\\t"; break;
            default:
                if (c < 0x20) {
                    char buf[8];
                    std::snprintf(buf, sizeof(buf), "\\u%04x", static_cast<unsigned int>(c));
                    out += buf;
                } else {
                    out.push_back(static_cast<char>(c));
                }
                break;
        }
    }
    out.push_back('"');
}

void SerializeImpl(const JsonValue& v, std::string& out) {
    switch (v.type) {
        case JsonType::Null:
            out += "null";
            break;
        case JsonType::Bool:
            out += (v.boolVal ? "true" : "false");
            break;
        case JsonType::Number: {
            if (!std::isfinite(v.numVal)) {
                out += "0";
            } else {
                double intPart = 0.0;
                if (std::modf(v.numVal, &intPart) == 0.0 &&
                    v.numVal >= -9007199254740992.0 && v.numVal <= 9007199254740992.0) {
                    char buf[32];
                    std::snprintf(buf, sizeof(buf), "%lld", static_cast<long long>(v.numVal));
                    out += buf;
                } else {
                    char buf[64];
                    std::snprintf(buf, sizeof(buf), "%.6g", v.numVal);
                    out += buf;
                }
            }
            break;
        }
        case JsonType::String:
            EscapeJsonString(v.strVal, out);
            break;
        case JsonType::Array:
            out.push_back('[');
            for (size_t i = 0; i < v.arrVal.size(); ++i) {
                if (i > 0) out.push_back(',');
                SerializeImpl(v.arrVal[i], out);
            }
            out.push_back(']');
            break;
        case JsonType::Object:
            out.push_back('{');
            for (size_t i = 0; i < v.objVal.size(); ++i) {
                if (i > 0) out.push_back(',');
                EscapeJsonString(v.objVal[i].first, out);
                out.push_back(':');
                SerializeImpl(v.objVal[i].second, out);
            }
            out.push_back('}');
            break;
    }
}

std::string ToLowerAscii(std::string s) {
    for (char& c : s) {
        if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
    }
    return s;
}

std::string TrimTrailingSlash(std::string u) {
    while (!u.empty() && u.back() == '/') {
        u.pop_back();
    }
    return u;
}

std::string MaskSecretString(const std::string& secret) {
    if (secret.empty()) return "";
    if (secret.size() <= 8) return "********";
    return secret.substr(0, 4) + "..." + secret.substr(secret.size() - 4);
}

bool IsMaskedPlaceholder(const std::string& s) {
    return s == "********" || (s.size() <= 16 && s.find("...") != std::string::npos);
}

} // namespace

bool ParseJson(const std::string& input, JsonValue& outValue, std::string& outError) {
    JsonParser p(input);
    return p.ParseRoot(outValue, outError);
}

std::string SerializeJson(const JsonValue& value) {
    std::string out;
    out.reserve(512);
    SerializeImpl(value, out);
    return out;
}

std::string ExtractFirstJsonObject(const std::string& rawText) {
    bool inString = false;
    bool escaped = false;
    int braceDepth = 0;
    size_t startIdx = std::string::npos;

    for (size_t i = 0; i < rawText.size(); ++i) {
        char c = rawText[i];
        if (inString) {
            if (escaped) {
                escaped = false;
            } else if (c == '\\') {
                escaped = true;
            } else if (c == '"') {
                inString = false;
            }
            continue;
        }

        if (c == '"' && braceDepth > 0) {
            inString = true;
            continue;
        }

        if (c == '{') {
            if (braceDepth == 0) {
                startIdx = i;
            }
            ++braceDepth;
        } else if (c == '}') {
            if (braceDepth > 0) {
                --braceDepth;
                if (braceDepth == 0 && startIdx != std::string::npos) {
                    return rawText.substr(startIdx, i - startIdx + 1);
                }
            }
        }
    }
    return "";
}

JsonValue AgentConfig::ToJson(bool maskSecrets) const {
    JsonValue o = JsonValue::MakeObject();
    o.Set("provider", JsonValue::MakeString(provider == ProviderKind::OpenAICompat ? "openai" : "gemini"));
    o.Set("api_key", JsonValue::MakeString(maskSecrets ? MaskSecretString(apiKey) : apiKey));
    o.Set("has_api_key", JsonValue::MakeBool(!apiKey.empty()));
    o.Set("model", JsonValue::MakeString(model));
    o.Set("base_url", JsonValue::MakeString(baseUrl));
    o.Set("max_steps", JsonValue::MakeNumber(maxSteps));
    o.Set("step_delay_ms", JsonValue::MakeNumber(stepDelayMs));
    o.Set("capture_scale", JsonValue::MakeNumber(captureScale));
    o.Set("jpeg_quality", JsonValue::MakeNumber(jpegQuality));
    o.Set("telegram_bot_token", JsonValue::MakeString(maskSecrets ? MaskSecretString(telegramBotToken) : telegramBotToken));
    o.Set("has_telegram_token", JsonValue::MakeBool(!telegramBotToken.empty()));
    o.Set("telegram_chat_id", JsonValue::MakeString(telegramChatId));
    return o;
}

AgentConfig AgentConfig::FromJson(const JsonValue& obj) {
    return FromJson(obj, AgentConfig{});
}

AgentConfig AgentConfig::FromJson(const JsonValue& obj, const AgentConfig& previous) {
    AgentConfig cfg = previous;
    std::string prov = ToLowerAscii(obj.GetString("provider", cfg.provider == ProviderKind::OpenAICompat ? "openai" : "gemini"));
    if (prov == "openai" || prov == "openai_compat" || prov == "openrouter") {
        cfg.provider = ProviderKind::OpenAICompat;
    } else {
        cfg.provider = ProviderKind::Gemini;
    }

    if (obj.Find("api_key")) {
        std::string k = obj.GetString("api_key");
        if (!IsMaskedPlaceholder(k)) {
            cfg.apiKey = k;
        }
    }

    std::string m = obj.GetString("model", cfg.model);
    if (!m.empty()) cfg.model = m;

    if (obj.Find("base_url")) {
        std::string u = TrimTrailingSlash(obj.GetString("base_url"));
        if (!u.empty()) {
            cfg.baseUrl = u;
        } else {
            cfg.baseUrl = (cfg.provider == ProviderKind::OpenAICompat)
                              ? "https://api.openai.com/v1"
                              : "https://generativelanguage.googleapis.com";
        }
    }

    cfg.maxSteps = std::clamp(static_cast<int>(obj.GetNumber("max_steps", cfg.maxSteps)), 1, 100);
    cfg.stepDelayMs = std::clamp(static_cast<int>(obj.GetNumber("step_delay_ms", cfg.stepDelayMs)), 250, 10000);
    cfg.captureScale = std::clamp(obj.GetNumber("capture_scale", cfg.captureScale), 0.25, 1.0);
    cfg.jpegQuality = std::clamp(obj.GetNumber("jpeg_quality", cfg.jpegQuality), 0.30, 0.95);

    if (obj.Find("telegram_bot_token")) {
        std::string t = obj.GetString("telegram_bot_token");
        if (!IsMaskedPlaceholder(t)) {
            cfg.telegramBotToken = t;
        }
    }
    if (obj.Find("telegram_chat_id")) {
        cfg.telegramChatId = obj.GetString("telegram_chat_id");
    }
    return cfg;
}

bool NormalizeCoord1000(double rawX1000, double rawY1000, NormalizedPoint& outPt) {
    if (!std::isfinite(rawX1000) || !std::isfinite(rawY1000)) {
        return false;
    }
    if (rawX1000 < -50.0 || rawX1000 > 1050.0 || rawY1000 < -50.0 || rawY1000 > 1050.0) {
        return false;
    }
    double clampedX = std::clamp(rawX1000, 2.0, 998.0);
    double clampedY = std::clamp(rawY1000, 2.0, 998.0);
    outPt.norm1000X = clampedX;
    outPt.norm1000Y = clampedY;
    outPt.unitX = clampedX / 1000.0;
    outPt.unitY = clampedY / 1000.0;
    return true;
}

std::string AgentAction::ActionName() const {
    switch (type) {
        case ActionType::Tap: return "tap";
        case ActionType::DoubleTap: return "double_tap";
        case ActionType::LongPress: return "long_press";
        case ActionType::Swipe: return "swipe";
        case ActionType::TypeText: return "type_text";
        case ActionType::ClearText: return "clear_text";
        case ActionType::PressKey: return "press_key";
        case ActionType::OpenApp: return "open_app";
        case ActionType::OpenUrl: return "open_url";
        case ActionType::Home: return "home";
        case ActionType::Wait: return "wait";
        case ActionType::Done: return "done";
        case ActionType::Fail: return "fail";
    }
    return "fail";
}

std::string AgentAction::Fingerprint() const {
    char buf[192];
    switch (type) {
        case ActionType::Tap:
        case ActionType::DoubleTap:
        case ActionType::LongPress:
            // Quantize to 20/1000 grid buckets to catch jittered repeated taps on the same dead spot
            std::snprintf(buf, sizeof(buf), "%s:%d:%d",
                          ActionName().c_str(),
                          static_cast<int>(start.norm1000X / 20.0),
                          static_cast<int>(start.norm1000Y / 20.0));
            return buf;
        case ActionType::Swipe:
            std::snprintf(buf, sizeof(buf), "swipe:%d:%d->%d:%d",
                          static_cast<int>(start.norm1000X / 40.0),
                          static_cast<int>(start.norm1000Y / 40.0),
                          static_cast<int>(end.norm1000X / 40.0),
                          static_cast<int>(end.norm1000Y / 40.0));
            return buf;
        case ActionType::TypeText:
            return "type:" + text;
        case ActionType::OpenApp:
            return "open_app:" + bundleId + ":" + text;
        case ActionType::OpenUrl:
            return "open_url:" + url;
        default:
            return ActionName() + ":" + key;
    }
}

std::string BuildSystemPrompt(const std::string& installedAppsCatalog) {
    std::ostringstream ss;
    ss << "Bạn là AutoAgent chạy trực tiếp trên iPhone 14 (iOS 16.6.1).\n"
       << "Mỗi lượt bạn nhận ảnh chụp màn hình hiện tại và mục tiêu của người dùng, và PHẢI trả về ĐÚNG MỘT JSON object duy nhất (không markdown, không giải thích ngoài JSON).\n\n"
       << "HỆ TỌA ĐỘ CHUẨN HÓA [0..1000]:\n"
       << "- Gốc (0, 0) là góc trên bên trái màn hình; (1000, 1000) là góc dưới bên phải.\n"
       << "- Vùng tai thỏ / thanh trạng thái trên cùng là y < 55 (tránh chạm trừ khi cần cuộn lên đầu trang).\n"
       << "- Thanh Home bar dưới cùng là y > 965.\n"
       << "- Vuốt quay lại (Back trên iOS): action=\"swipe\", x=20, y=500, x2=380, y2=500.\n"
       << "- Cuộn xuống xem nội dung bên dưới: action=\"swipe\", x=500, y=760, x2=500, y2=240.\n\n"
       << "DANH SÁCH ACTION HỢP LỆ:\n"
       << "1. {\"thought\":\"...\",\"action\":\"tap\",\"x\":500,\"y\":420}\n"
       << "2. {\"thought\":\"...\",\"action\":\"double_tap\",\"x\":500,\"y\":420}\n"
       << "3. {\"thought\":\"...\",\"action\":\"long_press\",\"x\":500,\"y\":420,\"duration_ms\":900}\n"
       << "4. {\"thought\":\"...\",\"action\":\"swipe\",\"x\":500,\"y\":760,\"x2\":500,\"y2\":240,\"duration_ms\":360}\n"
       << "5. {\"thought\":\"...\",\"action\":\"type_text\",\"text\":\"nội dung tiếng Việt hoặc URL\",\"submit\":true} (CHỈ gọi sau khi ô nhập liệu đã được tap và con trỏ/bàn phím đã hiện).\n"
       << "6. {\"thought\":\"...\",\"action\":\"clear_text\"} (xóa toàn bộ chữ trong ô đang focus).\n"
       << "7. {\"thought\":\"...\",\"action\":\"press_key\",\"key\":\"enter|backspace|escape|space|tab|up|down|left|right\"}\n"
       << "8. {\"thought\":\"...\",\"action\":\"open_app\",\"bundle_id\":\"com.apple.mobilesafari\",\"text\":\"Safari\"} (ưu tiên mở thẳng app bằng open_app thay vì lướt màn hình chính tìm icon).\n"
       << "9. {\"thought\":\"...\",\"action\":\"open_url\",\"url\":\"https://...\"}\n"
       << "10. {\"thought\":\"...\",\"action\":\"home\"}\n"
       << "11. {\"thought\":\"...\",\"action\":\"wait\",\"duration_ms\":1500}\n"
       << "12. {\"thought\":\"...\",\"action\":\"done\",\"result\":\"Tóm tắt kết quả đã hoàn thành\"}\n"
       << "13. {\"thought\":\"...\",\"action\":\"fail\",\"result\":\"Lý do không thể tiếp tục (ví dụ cần mật khẩu/2FA/mã xác minh)\"}\n\n"
       << "QUY TẮC BẮT BUỘC:\n"
       << "- Nếu gặp hộp thoại mã xác minh bảo mật, xác thực 2 lớp, hoặc màn hình thanh toán tiền thật: dừng ngay với action=\"fail\" và báo người dùng xử lý.\n"
       << "- Không chạm vào nút 'Dừng Ngay' của AutoAgent trừ khi nhiệm vụ yêu cầu.\n";

    if (!installedAppsCatalog.empty()) {
        ss << "\nCÁC APP ĐÃ CÀI TRÊN MÁY (Tên -> bundle_id):\n" << installedAppsCatalog << "\n";
    }
    return ss.str();
}

std::string BuildUserTurnPrompt(
    const std::string& goal,
    int currentStep,
    int maxSteps,
    int screenWidthPx,
    int screenHeightPx,
    const std::vector<StepRecord>& history,
    bool stuckLoopWarning) {
    std::ostringstream ss;
    ss << "MỤC TIÊU: " << goal << "\n"
       << "BƯỚC HIỆN TẠI: " << currentStep << "/" << maxSteps
       << " | Độ phân giải LCD gốc: " << screenWidthPx << "x" << screenHeightPx << " px.\n";

    if (!history.empty()) {
        ss << "LỊCH SỬ CÁC BƯỚC GẦN NHẤT:\n";
        size_t startIdx = history.size() > 8 ? (history.size() - 8) : 0;
        for (size_t i = startIdx; i < history.size(); ++i) {
            const auto& h = history[i];
            ss << "- Bước " << h.stepIndex << ": " << h.actionSummary;
            if (!h.executionNote.empty()) {
                ss << " -> " << h.executionNote;
            }
            ss << "\n";
        }
    }

    if (stuckLoopWarning) {
        ss << "CẢNH BÁO LẶP: Bạn vừa lặp lại cùng một thao tác nhiều lần mà màn hình không đổi. "
           << "Hãy đổi hướng tiếp cận (ví dụ dùng open_app, open_url, vuốt cuộn, hoặc chạm vị trí khác), hoặc trả về action=\"fail\" nếu bị kẹt.\n";
    }

    ss << "Quan sát ảnh màn hình đính kèm và trả về JSON cho hành động duy nhất tiếp theo.";
    return ss.str();
}

std::string BuildGeminiEndpointUrl(const AgentConfig& cfg) {
    std::string base = TrimTrailingSlash(cfg.baseUrl.empty()
                                             ? "https://generativelanguage.googleapis.com"
                                             : cfg.baseUrl);
    return base + "/v1beta/models/" + cfg.model + ":generateContent?key=" + cfg.apiKey;
}

std::string BuildOpenAIEndpointUrl(const AgentConfig& cfg) {
    std::string base = TrimTrailingSlash(cfg.baseUrl.empty()
                                             ? "https://api.openai.com/v1"
                                             : cfg.baseUrl);
    if (base.size() >= 17 && base.substr(base.size() - 17) == "/chat/completions") {
        return base;
    }
    return base + "/chat/completions";
}

std::string BuildGeminiRequestJson(
    const AgentConfig& cfg,
    const std::string& systemPrompt,
    const std::string& userPrompt,
    const std::string& base64Jpeg) {
    (void)cfg;
    JsonValue root = JsonValue::MakeObject();

    JsonValue sysInst = JsonValue::MakeObject();
    JsonValue sysParts = JsonValue::MakeArray();
    JsonValue sysTextPart = JsonValue::MakeObject();
    sysTextPart.Set("text", JsonValue::MakeString(systemPrompt));
    sysParts.Push(std::move(sysTextPart));
    sysInst.Set("parts", std::move(sysParts));
    root.Set("system_instruction", std::move(sysInst));

    JsonValue contents = JsonValue::MakeArray();
    JsonValue userContent = JsonValue::MakeObject();
    userContent.Set("role", JsonValue::MakeString("user"));

    JsonValue parts = JsonValue::MakeArray();
    JsonValue textPart = JsonValue::MakeObject();
    textPart.Set("text", JsonValue::MakeString(userPrompt));
    parts.Push(std::move(textPart));

    if (!base64Jpeg.empty()) {
        JsonValue imgPart = JsonValue::MakeObject();
        JsonValue inlineData = JsonValue::MakeObject();
        inlineData.Set("mime_type", JsonValue::MakeString("image/jpeg"));
        inlineData.Set("data", JsonValue::MakeString(base64Jpeg));
        imgPart.Set("inline_data", std::move(inlineData));
        parts.Push(std::move(imgPart));
    }

    userContent.Set("parts", std::move(parts));
    contents.Push(std::move(userContent));
    root.Set("contents", std::move(contents));

    JsonValue genCfg = JsonValue::MakeObject();
    genCfg.Set("temperature", JsonValue::MakeNumber(0.1));
    genCfg.Set("responseMimeType", JsonValue::MakeString("application/json"));
    root.Set("generationConfig", std::move(genCfg));

    return SerializeJson(root);
}

std::string BuildOpenAIRequestJson(
    const AgentConfig& cfg,
    const std::string& systemPrompt,
    const std::string& userPrompt,
    const std::string& base64Jpeg) {
    JsonValue root = JsonValue::MakeObject();
    root.Set("model", JsonValue::MakeString(cfg.model));
    root.Set("temperature", JsonValue::MakeNumber(0.1));

    JsonValue messages = JsonValue::MakeArray();

    JsonValue sysMsg = JsonValue::MakeObject();
    sysMsg.Set("role", JsonValue::MakeString("system"));
    sysMsg.Set("content", JsonValue::MakeString(systemPrompt));
    messages.Push(std::move(sysMsg));

    JsonValue userMsg = JsonValue::MakeObject();
    userMsg.Set("role", JsonValue::MakeString("user"));

    JsonValue contentArr = JsonValue::MakeArray();
    JsonValue txtObj = JsonValue::MakeObject();
    txtObj.Set("type", JsonValue::MakeString("text"));
    txtObj.Set("text", JsonValue::MakeString(userPrompt));
    contentArr.Push(std::move(txtObj));

    if (!base64Jpeg.empty()) {
        JsonValue imgObj = JsonValue::MakeObject();
        imgObj.Set("type", JsonValue::MakeString("image_url"));
        JsonValue urlObj = JsonValue::MakeObject();
        urlObj.Set("url", JsonValue::MakeString("data:image/jpeg;base64," + base64Jpeg));
        imgObj.Set("image_url", std::move(urlObj));
        contentArr.Push(std::move(imgObj));
    }

    userMsg.Set("content", std::move(contentArr));
    messages.Push(std::move(userMsg));
    root.Set("messages", std::move(messages));

    return SerializeJson(root);
}

bool ExtractLlmTextFromProviderResponse(
    ProviderKind provider,
    const std::string& rawHttpBody,
    std::string& outModelText,
    std::string& outError) {
    JsonValue root;
    std::string parseErr;
    if (!ParseJson(rawHttpBody, root, parseErr)) {
        outError = "Phản hồi API không phải JSON hợp lệ: " + parseErr;
        return false;
    }

    if (const JsonValue* errObj = root.Find("error")) {
        std::string msg = errObj->GetString("message", SerializeJson(*errObj));
        outError = "Lỗi từ LLM API: " + msg;
        return false;
    }

    if (provider == ProviderKind::Gemini) {
        const JsonValue* cands = root.Find("candidates");
        if (!cands || cands->type != JsonType::Array || cands->arrVal.empty()) {
            outError = "Gemini không trả về candidates nào";
            return false;
        }
        const JsonValue* content = cands->arrVal[0].Find("content");
        const JsonValue* parts = content ? content->Find("parts") : nullptr;
        if (!parts || parts->type != JsonType::Array || parts->arrVal.empty()) {
            outError = "Gemini candidate thiếu content.parts";
            return false;
        }
        for (const auto& part : parts->arrVal) {
            if (part.Find("thought") && part.GetBool("thought", false)) {
                continue; // skip internal thinking part on Gemini 2.5+ thinking models
            }
            std::string txt = part.GetString("text");
            if (!txt.empty()) {
                outModelText = txt;
                return true;
            }
        }
        outModelText = parts->arrVal.back().GetString("text");
        if (outModelText.empty()) {
            outError = "Gemini trả về text rỗng";
            return false;
        }
        return true;
    } else {
        const JsonValue* choices = root.Find("choices");
        if (!choices || choices->type != JsonType::Array || choices->arrVal.empty()) {
            outError = "OpenAI API không trả về choices";
            return false;
        }
        const JsonValue* msg = choices->arrVal[0].Find("message");
        if (!msg) {
            outError = "OpenAI choice thiếu message";
            return false;
        }
        outModelText = msg->GetString("content");
        if (outModelText.empty()) {
            outError = "OpenAI message.content rỗng";
            return false;
        }
        return true;
    }
}

bool ParseActionJson(
    const std::string& rawModelText,
    AgentAction& outAction,
    std::string& outError) {
    std::string candidate = ExtractFirstJsonObject(rawModelText);
    if (candidate.empty()) {
        outError = "Không tìm thấy JSON object trong câu trả lời của model";
        return false;
    }

    JsonValue obj;
    std::string jsonErr;
    if (!ParseJson(candidate, obj, jsonErr) || obj.type != JsonType::Object) {
        outError = "Lỗi parse Action JSON: " + jsonErr;
        return false;
    }

    AgentAction act;
    act.thought = obj.GetString("thought");
    act.text = obj.GetString("text");
    act.submit = obj.GetBool("submit", false);
    act.bundleId = obj.GetString("bundle_id");
    act.url = obj.GetString("url");
    act.key = ToLowerAscii(obj.GetString("key"));
    act.result = obj.GetString("result");

    std::string name = ToLowerAscii(obj.GetString("action"));
    if (name == "tap" || name == "click") {
        act.type = ActionType::Tap;
        if (!obj.Find("x") || !obj.Find("y") ||
            !NormalizeCoord1000(obj.GetNumber("x", NAN), obj.GetNumber("y", NAN), act.start)) {
            outError = "Action tap thiếu hoặc sai tọa độ (x, y)";
            return false;
        }
    } else if (name == "double_tap" || name == "doubletap") {
        act.type = ActionType::DoubleTap;
        if (!obj.Find("x") || !obj.Find("y") ||
            !NormalizeCoord1000(obj.GetNumber("x", NAN), obj.GetNumber("y", NAN), act.start)) {
            outError = "Action double_tap thiếu hoặc sai tọa độ (x, y)";
            return false;
        }
    } else if (name == "long_press" || name == "longpress") {
        act.type = ActionType::LongPress;
        if (!obj.Find("x") || !obj.Find("y") ||
            !NormalizeCoord1000(obj.GetNumber("x", NAN), obj.GetNumber("y", NAN), act.start)) {
            outError = "Action long_press thiếu hoặc sai tọa độ (x, y)";
            return false;
        }
        act.durationMs = std::clamp(static_cast<int>(obj.GetNumber("duration_ms", 900.0)), 200, 4000);
    } else if (name == "swipe" || name == "scroll" || name == "drag") {
        act.type = ActionType::Swipe;
        if (!obj.Find("x") || !obj.Find("y") || !obj.Find("x2") || !obj.Find("y2") ||
            !NormalizeCoord1000(obj.GetNumber("x", NAN), obj.GetNumber("y", NAN), act.start) ||
            !NormalizeCoord1000(obj.GetNumber("x2", NAN), obj.GetNumber("y2", NAN), act.end)) {
            outError = "Action swipe thiếu hoặc sai tọa độ (x, y, x2, y2)";
            return false;
        }
        act.durationMs = std::clamp(static_cast<int>(obj.GetNumber("duration_ms", 360.0)), 80, 3000);
    } else if (name == "type_text" || name == "type" || name == "input") {
        act.type = ActionType::TypeText;
        if (act.text.empty()) {
            outError = "Action type_text có chuỗi text rỗng";
            return false;
        }
    } else if (name == "clear_text" || name == "clear") {
        act.type = ActionType::ClearText;
    } else if (name == "press_key" || name == "key") {
        act.type = ActionType::PressKey;
        if (act.key.empty()) {
            outError = "Action press_key thiếu trường key";
            return false;
        }
    } else if (name == "open_app" || name == "launch_app") {
        act.type = ActionType::OpenApp;
        if (act.bundleId.empty() && act.text.empty()) {
            outError = "Action open_app cần bundle_id hoặc text (tên app)";
            return false;
        }
    } else if (name == "open_url") {
        act.type = ActionType::OpenUrl;
        if (act.url.empty()) {
            outError = "Action open_url thiếu trường url";
            return false;
        }
    } else if (name == "home") {
        act.type = ActionType::Home;
    } else if (name == "wait" || name == "sleep") {
        act.type = ActionType::Wait;
        act.durationMs = std::clamp(static_cast<int>(obj.GetNumber("duration_ms", 1500.0)), 200, 10000);
    } else if (name == "done" || name == "finish" || name == "complete") {
        act.type = ActionType::Done;
        if (act.result.empty()) act.result = act.thought;
    } else if (name == "fail" || name == "error" || name == "abort") {
        act.type = ActionType::Fail;
        if (act.result.empty()) act.result = act.thought;
    } else {
        outError = "Action không xác định: '" + name + "'";
        return false;
    }

    outAction = std::move(act);
    return true;
}

bool IsRepeatedStuckLoop(const std::vector<std::string>& recentFingerprints, int threshold) {
    if (threshold < 2 || static_cast<int>(recentFingerprints.size()) < threshold) {
        return false;
    }
    const std::string& last = recentFingerprints.back();
    if (last.empty() || last.rfind("wait", 0) == 0) {
        return false;
    }
    for (int i = 1; i < threshold; ++i) {
        if (recentFingerprints[recentFingerprints.size() - 1 - static_cast<size_t>(i)] != last) {
            return false;
        }
    }
    return true;
}

} // namespace autoagent::core
