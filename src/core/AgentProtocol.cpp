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
            if (c == '"') return true;
            if (c == '\\') {
                if (pos_ >= s_.size()) {
                    err = "Unterminated escape";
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
                            err = "Invalid \\uXXXX";
                            return false;
                        }
                        if (h1 >= 0xD800 && h1 <= 0xDBFF) {
                            if (pos_ + 2 <= s_.size() && s_[pos_] == '\\' && s_[pos_ + 1] == 'u') {
                                pos_ += 2;
                                uint32_t h2 = 0;
                                if (!ParseHex4(h2) || h2 < 0xDC00 || h2 > 0xDFFF) {
                                    err = "Invalid low surrogate";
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
            err = "Invalid number";
            return false;
        }
        while (pos_ < s_.size() && std::isdigit(static_cast<unsigned char>(s_[pos_]))) ++pos_;
        if (pos_ < s_.size() && s_[pos_] == '.') {
            ++pos_;
            if (pos_ >= s_.size() || !std::isdigit(static_cast<unsigned char>(s_[pos_]))) {
                err = "Invalid fraction";
                return false;
            }
            while (pos_ < s_.size() && std::isdigit(static_cast<unsigned char>(s_[pos_]))) ++pos_;
        }
        if (pos_ < s_.size() && (s_[pos_] == 'e' || s_[pos_] == 'E')) {
            ++pos_;
            if (pos_ < s_.size() && (s_[pos_] == '+' || s_[pos_] == '-')) ++pos_;
            if (pos_ >= s_.size() || !std::isdigit(static_cast<unsigned char>(s_[pos_]))) {
                err = "Invalid exponent";
                return false;
            }
            while (pos_ < s_.size() && std::isdigit(static_cast<unsigned char>(s_[pos_]))) ++pos_;
        }
        std::string token = s_.substr(start, pos_ - start);
        char* endPtr = nullptr;
        double val = std::strtod(token.c_str(), &endPtr);
        if (!endPtr || *endPtr != '\0' || !std::isfinite(val)) {
            err = "Number out of range";
            return false;
        }
        out = JsonValue::MakeNumber(val);
        return true;
    }

    bool ParseArray(JsonValue& out, std::string& err, int depth) {
        ++pos_;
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
                err = "Expected ',' or ']'";
                return false;
            }
        }
        err = "Unterminated array";
        return false;
    }

    bool ParseObject(JsonValue& out, std::string& err, int depth) {
        ++pos_;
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
                err = "Expected ':'";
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
                err = "Expected ',' or '}'";
                return false;
            }
        }
        err = "Unterminated object";
        return false;
    }

    bool ParseValue(JsonValue& out, std::string& err, int depth) {
        if (depth > 64) {
            err = "Nesting > 64";
            return false;
        }
        SkipWs();
        if (pos_ >= s_.size()) {
            err = "Unexpected EOF";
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
        if (c == 't' && MatchLiteral("true")) {
            out = JsonValue::MakeBool(true);
            return true;
        }
        if (c == 'f' && MatchLiteral("false")) {
            out = JsonValue::MakeBool(false);
            return true;
        }
        if (c == 'n' && MatchLiteral("null")) {
            out = JsonValue::MakeNull();
            return true;
        }
        if (c == '-' || std::isdigit(static_cast<unsigned char>(c))) {
            return ParseNumber(out, err);
        }
        err = "Unexpected token";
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
        case JsonType::Null: out += "null"; break;
        case JsonType::Bool: out += (v.boolVal ? "true" : "false"); break;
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
        case JsonType::String: EscapeJsonString(v.strVal, out); break;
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
    while (!u.empty() && u.back() == '/') u.pop_back();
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
            if (escaped) escaped = false;
            else if (c == '\\') escaped = true;
            else if (c == '"') inString = false;
            continue;
        }
        if (c == '"' && braceDepth > 0) {
            inString = true;
            continue;
        }
        if (c == '{') {
            if (braceDepth == 0) startIdx = i;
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
    o.Set("voice_reply", JsonValue::MakeBool(voiceReplyEnabled));
    return o;
}

AgentConfig AgentConfig::FromJson(const JsonValue& obj) {
    return FromJson(obj, AgentConfig{});
}

AgentConfig AgentConfig::FromJson(const JsonValue& obj, const AgentConfig& previous) {
    AgentConfig cfg = previous;
    std::string prov = ToLowerAscii(obj.GetString("provider", cfg.provider == ProviderKind::OpenAICompat ? "openai" : "gemini"));
    cfg.provider = (prov == "openai" || prov == "openai_compat" || prov == "openrouter")
                       ? ProviderKind::OpenAICompat
                       : ProviderKind::Gemini;

    if (obj.Find("api_key")) {
        std::string k = obj.GetString("api_key");
        if (!k.empty() && !IsMaskedPlaceholder(k)) {
            cfg.apiKey = k;
        }
    }
    std::string m = obj.GetString("model", cfg.model);
    if (!m.empty()) cfg.model = m;

    if (obj.Find("base_url")) {
        std::string u = TrimTrailingSlash(obj.GetString("base_url"));
        if (!u.empty()) cfg.baseUrl = u;
    }

    cfg.maxSteps = std::clamp(static_cast<int>(obj.GetNumber("max_steps", cfg.maxSteps)), 1, 60);
    cfg.stepDelayMs = std::clamp(static_cast<int>(obj.GetNumber("step_delay_ms", cfg.stepDelayMs)), 250, 8000);
    cfg.captureScale = std::clamp(obj.GetNumber("capture_scale", cfg.captureScale), 0.25, 1.0);
    cfg.jpegQuality = std::clamp(obj.GetNumber("jpeg_quality", cfg.jpegQuality), 0.30, 0.95);
    if (obj.Find("voice_reply")) {
        cfg.voiceReplyEnabled = obj.GetBool("voice_reply", cfg.voiceReplyEnabled);
    }
    return cfg;
}

bool NormalizeCoord1000(double rawX1000, double rawY1000, NormalizedPoint& outPt) {
    if (!std::isfinite(rawX1000) || !std::isfinite(rawY1000)) return false;
    if (rawX1000 < -50.0 || rawX1000 > 1050.0 || rawY1000 < -50.0 || rawY1000 > 1050.0) return false;
    double clampedX = std::clamp(rawX1000, 2.0, 998.0);
    double clampedY = std::clamp(rawY1000, 2.0, 998.0);
    outPt.norm1000X = clampedX;
    outPt.norm1000Y = clampedY;
    outPt.unitX = clampedX / 1000.0;
    outPt.unitY = clampedY / 1000.0;
    return true;
}

std::string BuildChatAgentSystemPrompt(const CustomMdContext& mdCtx) {
    std::ostringstream ss;
    ss << "Bạn là Antigravity iOS — trợ lý cá nhân & điều hành thiết bị chạy trực tiếp trên iPhone 14 (iOS 16.6.1) của chủ máy.\n"
       << "Luôn ưu tiên tuân thủ tuyệt đối các chỉ thị tùy chỉnh trong <GEMINI_MD> và <USER_RULES> do chủ máy thiết lập.\n\n";

    if (!mdCtx.geminiMdContent.empty()) {
        ss << "<GEMINI_MD>\n" << mdCtx.geminiMdContent << "\n</GEMINI_MD>\n\n";
    }

    if (!mdCtx.activeRules.empty()) {
        ss << "<USER_RULES>\n";
        for (const auto& rule : mdCtx.activeRules) {
            ss << "### [" << rule.first << "]\n" << rule.second << "\n\n";
        }
        ss << "</USER_RULES>\n\n";
    }

    if (!mdCtx.availableSkills.empty()) {
        ss << "<AVAILABLE_SKILLS>\n"
           << "Các file kỹ năng (.md) có trong thư mục config/skills/ (dùng tool \"manage_md\" với op=\"read\", folder=\"skills\", name=\"...\" để đọc chi tiết khi cần):\n";
        for (const auto& sk : mdCtx.availableSkills) {
            ss << "- " << sk.fileName << ": " << sk.firstLineSummary << "\n";
        }
        ss << "</AVAILABLE_SKILLS>\n\n";
    }

    if (!mdCtx.liveSystemSnapshot.empty()) {
        ss << "<LIVE_IPHONE_SYSTEM_STATE>\n"
           << mdCtx.liveSystemSnapshot
           << "\n</LIVE_IPHONE_SYSTEM_STATE>\n\n";
    }

    ss << "ĐỊNH DẠNG ĐẦU RA BẮT BUỘC (ĐÚNG 1 JSON OBJECT DUY NHẤT, KHÔNG VĂN BẢN NGOÀI JSON):\n"
       << "1) THỰC THI TỨC THÌ NHƯ SIRI (1 LƯỢT DUY NHẤT, KHÔNG CHỤP MÀN HÌNH — ƯU TIÊN SỐ 1):\n"
       << "   {\"type\":\"exec\",\"status\":\"Mô tả ngắn\",\"actions\":[{\"tool\":\"<tên_tool>\",\"args\":{...}}],\"reply\":\"Câu trả lời Tiếng Việt ngắn gọn xác nhận đã làm xong\"}\n"
       << "2) GỌI CÔNG CỤ ĐỌC DỮ LIỆU CHUYÊN SÂU (khi cần đọc kết quả trả về trước khi báo cáo, vd system_audit, clean_junk, read_file, manage_md):\n"
       << "   {\"type\":\"tool\",\"status\":\"Mô tả ngắn\",\"tool\":\"<tên_tool>\",\"args\":{...}}\n"
       << "3) TRẢ LỜI TRỰC TIẾP (trò chuyện hoặc trả lời dựa trên <LIVE_IPHONE_SYSTEM_STATE> đã có sẵn):\n"
       << "   {\"type\":\"reply\",\"reply\":\"Nội dung trả lời Tiếng Việt\"}\n\n"
       << "CÁC CÔNG CỤ HỆ THỐNG TRỰC TIẾP TRÊN IPHONE (CHẠY NGAY < 0.2 GIÂY, KHÔNG CẦN CHỤP MÀN HÌNH):\n"
       << "- \"play_media\" — args: {\"app\":\"auto|youtube|tiktok|spotify|zing|music\",\"query\":\"tên bài hát/ca sĩ (để trống nếu chỉ mở phát nhạc ngẫu nhiên)\"} -> Tự tìm mã bài hát và mở phát nhạc/video ngay lập tức không cần chụp màn hình.\n"
       << "- \"media_control\" — args: {\"action\":\"play|pause|toggle|next|prev\"} -> Phát tiếp, tạm dừng, qua bài, lùi bài nhạc/video toàn hệ thống.\n"
       << "- \"set_flashlight\" — args: {\"on\":true|false,\"level\":1.0} -> Bật/tắt đèn pin phần cứng ngay lập tức.\n"
       << "- \"set_volume\" — args: {\"percent\":0..100} hoặc {\"delta\":20|-20} -> Chỉnh âm lượng hệ thống ngay lập tức.\n"
       << "- \"set_brightness\" — args: {\"percent\":0..100} hoặc {\"delta\":25|-25} -> Chỉnh độ sáng màn hình phần cứng ngay lập tức.\n"
       << "- \"system_toggle\" — args: {\"target\":\"wifi|bluetooth|airplane|low_power\",\"on\":true|false} -> Bật/tắt nhanh Wi-Fi, Bluetooth, Máy bay, Chế độ nguồn điện thấp.\n"
       << "- \"open_app\" — args: {\"query\":\"bundle_id hoặc Tên app (đã có sẵn trong LIVE_IPHONE_SYSTEM_STATE)\"} -> Mở thẳng bất kỳ ứng dụng nào trên máy.\n"
       << "- \"open_settings\" — args: {\"page\":\"WIFI|BLUETOOTH|BATTERY|STORAGE|PROFILES|SIRI|ACCESSIBILITY|PRIVACY|DISPLAY|SOUND|GENERAL\"} -> Mở thẳng trang Cài đặt sâu.\n"
       << "- \"call_or_sms\" — args: {\"op\":\"call|sms\",\"target\":\"số điện thoại\",\"body\":\"nội dung tin nhắn\"} -> Quay số gọi điện hoặc mở khung nhắn tin.\n"
       << "- \"maps_navigate\" — args: {\"query\":\"địa điểm\"} -> Mở chỉ đường Google Maps / Apple Maps ngay lập tức.\n"
       << "- \"web_search\" — args: {\"query\":\"từ khóa hoặc URL\"} -> Tìm kiếm Google hoặc mở web ngay.\n"
       << "- \"open_url\" — args: {\"url\":\"scheme://...\"} -> Mở mọi URL / deep-link hệ thống.\n"
       << "- \"device_status\" — args: {} -> Đo lại chi tiết RAM 6GB, bộ nhớ, Pin, nhiệt độ, IP.\n"
       << "- \"system_audit\" — args: {} -> Quét chuyên sâu dylib lạ, LaunchDaemons, cổng mạng nội bộ, Profile/MDM, app ngoài App Store.\n"
       << "- \"clean_junk\" — args: {} -> Xóa file rác/log chẩn đoán và trả về số MB giải phóng thực tế.\n"
       << "- \"list_files\" / \"read_file\" — args: {\"path\":\"/var/mobile/...\"} -> Duyệt thư mục và đọc nội dung file code/text/plist (tự giải mã cả binary plist bplist00 sang XML).\n"
       << "- \"search_files\" — args: {\"path\":\"/var/mobile/...\",\"pattern\":\"chuỗi cần tìm\",\"mode\":\"name|content\"} -> Tìm nhanh file theo tên hoặc nội dung code.\n"
       << "- \"app_paths\" — args: {\"query\":\"Tên app hoặc bundle_id\",\"open_filza\":false} -> Lấy đường dẫn thực tế Bundle (/var/containers/Bundle/Application/<UUID>) và Data Container (/var/containers/Data/Application/<UUID>) của bất kỳ app nào trên máy.\n"
       << "- \"write_file\" — args: {\"path\":\"/var/mobile/...\",\"content\":\"toàn bộ nội dung mới\",\"backup\":true} -> Tạo mới hoặc ghi file code/cấu hình trực tiếp cấp hệ thống (tự lưu bản sao .agy.bak trước khi ghi).\n"
       << "- \"edit_file\" — args: {\"path\":\"/var/mobile/...\",\"target\":\"đoạn code cũ\",\"replacement\":\"đoạn code mới\",\"backup\":true} -> Sửa chính xác từng đoạn code/cấu hình trong file mà không cần chụp màn hình Filza (tự tạo backup .agy.bak).\n"
       << "- \"plist_edit\" — args: {\"path\":\"/var/mobile/.../xxx.plist\",\"op\":\"read|set|delete\",\"key\":\"...\",\"value\":...,\"value_type\":\"string|int|float|bool\"} -> Đọc và chỉnh sửa trực tiếp cả file Binary Plist lẫn XML Plist chuẩn iOS.\n"
       << "- \"open_in_filza\" — args: {\"path\":\"/var/mobile/...\"} -> Mở thẳng ứng dụng Filza nhảy tới đúng đường dẫn file hoặc thư mục đó (filza://view...).\n"
       << "- \"manage_md\" — args: {\"op\":\"list|read|write|delete\",\"folder\":\"root|rules|skills\",\"name\":\"...\",\"content\":\"...\"} -> Quản lý cấu hình .md.\n"
       << "- \"clipboard\" — args: {\"op\":\"get|set\",\"text\":\"...\"} -> Đọc/ghi clipboard.\n"
       << "- \"siri_voice_setup\" — args: {} -> Chép agy://voice và mở Phím tắt.\n"
       << "- \"ui_screen\" — CHỈ DÙNG LÀM PHƯƠNG ÁN CUỐI CÙNG khi chủ máy bắt buộc yêu cầu nhìn/bấm vào nút bên trong giao diện app không có deep-link: {\"op\":\"capture|tap|double_tap|long_press|swipe|type|clear|home\",\"x\":500,\"y\":500}.\n\n"
       << "LUẬT TỐC ĐỘ SIRI (BẮT BUỘC TUÂN THỦ):\n"
       << "1. TUYỆT ĐỐI KHÔNG gọi \"ui_screen\" chụp màn hình hay \"list_apps\" cho các lệnh mở app, bật nhạc, đèn pin, âm lượng, độ sáng, cài đặt, chỉ đường, tìm kiếm, hỏi thông tin máy (vì toàn bộ app & thông số máy đã nằm sẵn trong <LIVE_IPHONE_SYSTEM_STATE>).\n"
       << "2. Với mọi lệnh hành động (kể cả chuỗi nhiều lệnh như 'bật đèn pin, giảm âm lượng 50% rồi mở TikTok bật nhạc'), hãy gom tất cả vào mảng \"actions\" trong 1 JSON {\"type\":\"exec\",\"actions\":[...],\"reply\":\"...\"} để máy thực thi liền 1 mạch trong 0.2 giây!";
    return ss.str();
}

std::string BuildAgentStepPrompt(
    const std::vector<ChatTurnMessage>& recentConversation,
    const std::string& currentUserMessage,
    const std::vector<ToolObservation>& currentTurnObservations,
    int currentStep,
    int maxSteps,
    bool stuckWarning) {
    std::ostringstream ss;

    if (!recentConversation.empty()) {
        ss << "LỊCH SỬ HỘI THOẠI GẦN ĐÂY:\n";
        size_t startIdx = recentConversation.size() > 8 ? (recentConversation.size() - 8) : 0;
        for (size_t i = startIdx; i < recentConversation.size(); ++i) {
            const auto& m = recentConversation[i];
            ss << (m.role == "user" ? "Chủ máy: " : "Antigravity: ") << m.text << "\n";
        }
        ss << "\n";
    }

    ss << "YÊU CẦU HIỆN TẠI CỦA CHỦ MÁY:\n" << currentUserMessage << "\n\n";
    ss << "LƯỢT SUY LUẬN: " << currentStep << "/" << maxSteps << "\n";

    if (!currentTurnObservations.empty()) {
        ss << "KẾT QUẢ CÔNG CỤ ĐÃ CHẠY TRONG YÊU CẦU NÀY:\n";
        for (const auto& obs : currentTurnObservations) {
            ss << "--- [Bước " << obs.stepIndex << ": " << obs.toolName << "(" << obs.argsSummary << ")] ---\n"
               << obs.resultJsonOrText << "\n";
        }
        ss << "\n";
    }

    if (stuckWarning) {
        ss << "CẢNH BÁO: Bạn đang lặp lại cùng một thao tác. Hãy đổi hướng xử lý hoặc kết thúc bằng type=\"reply\" báo cáo kết quả hiện tại.\n";
    }

    ss << "Hãy trả về JSON object duy nhất tiếp theo (type=\"exec\", type=\"tool\" hoặc type=\"reply\").";
    return ss.str();
}

std::string BuildGeminiEndpointUrl(const AgentConfig& cfg) {
    const bool isVertexExpressKey = (cfg.apiKey.rfind("AQ.", 0) == 0) ||
                                    (cfg.baseUrl.find("aiplatform.googleapis.com") != std::string::npos);
    if (isVertexExpressKey) {
        std::string vBase = "https://aiplatform.googleapis.com";
        if (!cfg.baseUrl.empty() && cfg.baseUrl.find("generativelanguage.googleapis.com") == std::string::npos) {
            vBase = TrimTrailingSlash(cfg.baseUrl);
        }
        return vBase + "/v1beta1/publishers/google/models/" + cfg.model + ":generateContent?key=" + cfg.apiKey;
    }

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
    JsonValue root = JsonValue::MakeObject();

    JsonValue sysInst = JsonValue::MakeObject();
    JsonValue sysParts = JsonValue::MakeArray();
    JsonValue sysTextPart = JsonValue::MakeObject();
    sysTextPart.Set("text", JsonValue::MakeString(systemPrompt));
    sysParts.Push(std::move(sysTextPart));
    sysInst.Set("parts", std::move(sysParts));
    root.Set("systemInstruction", std::move(sysInst));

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
        inlineData.Set("mimeType", JsonValue::MakeString("image/jpeg"));
        inlineData.Set("data", JsonValue::MakeString(base64Jpeg));
        imgPart.Set("inlineData", std::move(inlineData));
        parts.Push(std::move(imgPart));
    }

    userContent.Set("parts", std::move(parts));
    contents.Push(std::move(userContent));
    root.Set("contents", std::move(contents));

    JsonValue genCfg = JsonValue::MakeObject();
    const bool isGemini4 = (cfg.model.rfind("gemini-4", 0) == 0);
    const bool isGemini3 = (cfg.model.rfind("gemini-3", 0) == 0);
    if (isGemini4 || isGemini3) {
        JsonValue thinkCfg = JsonValue::MakeObject();
        const bool supportsMinimal = (cfg.model.find("flash-lite") != std::string::npos);
        thinkCfg.Set("thinkingLevel", JsonValue::MakeString(supportsMinimal ? "MINIMAL" : "LOW"));
        genCfg.Set("thinkingConfig", std::move(thinkCfg));
        genCfg.Set("maxOutputTokens", JsonValue::MakeNumber(32768));
    } else {
        genCfg.Set("temperature", JsonValue::MakeNumber(0.15));
        genCfg.Set("maxOutputTokens", JsonValue::MakeNumber(8192));
    }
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
    root.Set("temperature", JsonValue::MakeNumber(0.15));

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
        outError = "Lỗi từ API: " + msg;
        return false;
    }

    if (provider == ProviderKind::Gemini) {
        const JsonValue* cands = root.Find("candidates");
        if (!cands || cands->type != JsonType::Array || cands->arrVal.empty()) {
            outError = "Gemini không trả về kết quả (kiểm tra Model ID hoặc hạn mức khóa API)";
            return false;
        }
        const JsonValue* content = cands->arrVal[0].Find("content");
        const JsonValue* parts = content ? content->Find("parts") : nullptr;
        if (!parts || parts->type != JsonType::Array || parts->arrVal.empty()) {
            outError = "Gemini phản hồi rỗng";
            return false;
        }
        std::string combined;
        for (const auto& part : parts->arrVal) {
            if (part.Find("thought") && part.GetBool("thought", false)) {
                continue;
            }
            std::string txt = part.GetString("text");
            if (!txt.empty()) {
                combined += txt;
            }
        }
        if (!combined.empty()) {
            outModelText = std::move(combined);
            return true;
        }
        outModelText = parts->arrVal.back().GetString("text");
        return !outModelText.empty();
    } else {
        const JsonValue* choices = root.Find("choices");
        if (!choices || choices->type != JsonType::Array || choices->arrVal.empty()) {
            outError = "API không trả về choices";
            return false;
        }
        const JsonValue* msg = choices->arrVal[0].Find("message");
        if (!msg) {
            outError = "API thiếu trường message";
            return false;
        }
        outModelText = msg->GetString("content");
        return !outModelText.empty();
    }
}

bool ParseAgentTurnDecision(
    const std::string& rawModelText,
    AgentTurnDecision& outDecision,
    std::string& outError) {
    std::string candidate = ExtractFirstJsonObject(rawModelText);
    if (candidate.empty()) {
        std::string trimmed = rawModelText;
        size_t firstNonWs = 0;
        while (firstNonWs < trimmed.size() &&
               (trimmed[firstNonWs] == ' ' || trimmed[firstNonWs] == '\t' ||
                trimmed[firstNonWs] == '\r' || trimmed[firstNonWs] == '\n')) {
            ++firstNonWs;
        }
        trimmed.erase(0, firstNonWs);
        if (trimmed.rfind("```json", 0) == 0) {
            trimmed.erase(0, 7);
        } else if (trimmed.rfind("```", 0) == 0) {
            trimmed.erase(0, 3);
        }
        firstNonWs = 0;
        while (firstNonWs < trimmed.size() &&
               (trimmed[firstNonWs] == ' ' || trimmed[firstNonWs] == '\t' ||
                trimmed[firstNonWs] == '\r' || trimmed[firstNonWs] == '\n')) {
            ++firstNonWs;
        }
        trimmed.erase(0, firstNonWs);

        if (trimmed.empty()) {
            outError = "Phản hồi trống";
            return false;
        }
        if (trimmed.front() == '{' || trimmed.front() == '[') {
            outError = "Phản hồi JSON bị ngắt giữa chừng, cần sinh lại đầy đủ JSON object";
            return false;
        }
        // Fallback only when model genuinely answered plain prose (not truncated JSON)
        outDecision = AgentTurnDecision{};
        outDecision.isFinalReply = true;
        outDecision.replyText = trimmed;
        return true;
    }

    JsonValue obj;
    std::string err;
    if (!ParseJson(candidate, obj, err) || obj.type != JsonType::Object) {
        outError = "Lỗi đọc JSON từ model: " + err;
        return false;
    }

    AgentTurnDecision d;
    d.thought = obj.GetString("thought");
    d.statusLabel = obj.GetString("status");
    std::string t = ToLowerAscii(obj.GetString("type"));

    if (t == "reply" || (!obj.Find("tool") && !obj.Find("actions") && obj.Find("reply"))) {
        d.isFinalReply = true;
        d.replyText = obj.GetString("reply");
        if (d.replyText.empty()) d.replyText = d.thought;
        if (d.replyText.empty()) {
            outError = "Câu trả lời rỗng";
            return false;
        }
        outDecision = std::move(d);
        return true;
    }

    // Single-trip batch execution ("type": "exec" or "actions": [...])
    if (const JsonValue* actArr = obj.Find("actions")) {
        if (actArr->type == JsonType::Array && !actArr->arrVal.empty()) {
            for (const auto& item : actArr->arrVal) {
                if (item.type != JsonType::Object) continue;
                std::string tn = ToLowerAscii(item.GetString("tool"));
                if (tn.empty()) continue;
                AgentActionCall call;
                call.toolName = tn;
                if (const JsonValue* a = item.Find("args")) {
                    call.toolArgs = (a->type == JsonType::Object) ? *a : JsonValue::MakeObject();
                } else {
                    call.toolArgs = JsonValue::MakeObject();
                }
                call.statusLabel = item.GetString("status", d.statusLabel.empty() ? ("Thực thi " + tn) : d.statusLabel);
                d.batchActions.push_back(std::move(call));
            }
        }
    }

    if (d.batchActions.empty()) {
        std::string singleTool = ToLowerAscii(obj.GetString("tool"));
        if (singleTool.empty()) {
            outError = "Thiếu tên tool trong JSON";
            return false;
        }
        JsonValue singleArgs = JsonValue::MakeObject();
        if (const JsonValue* a = obj.Find("args")) {
            if (a->type == JsonType::Object) singleArgs = *a;
        }
        std::string stLbl = d.statusLabel.empty() ? ("Thực thi " + singleTool) : d.statusLabel;
        d.batchActions.push_back(AgentActionCall{singleTool, singleArgs, stLbl});
    }

    d.isFinalReply = false;
    d.toolName = d.batchActions.front().toolName;
    d.toolArgs = d.batchActions.front().toolArgs;
    if (d.statusLabel.empty()) {
        d.statusLabel = d.batchActions.front().statusLabel;
    }

    d.replyText = obj.GetString("reply");
    if ((t == "exec" || !d.replyText.empty()) && !d.replyText.empty()) {
        // Only auto-finish after actions when none of the actions require inspecting output
        bool requiresObservation = false;
        for (const auto& act : d.batchActions) {
            if (act.toolName == "ui_screen" || act.toolName == "system_audit" ||
                act.toolName == "security_scan" || act.toolName == "clean_junk" ||
                act.toolName == "read_file" || act.toolName == "list_files" ||
                act.toolName == "search_files" || act.toolName == "app_paths" ||
                act.toolName == "write_file" || act.toolName == "edit_file" ||
                act.toolName == "plist_edit" ||
                (act.toolName == "manage_md" && act.toolArgs.GetString("op", "list") != "write")) {
                requiresObservation = true;
                break;
            }
        }
        d.finishAfterActions = !requiresObservation;
    }

    outDecision = std::move(d);
    return true;
}

std::string StripMarkdownForSpeech(const std::string& markdownText) {
    std::string out;
    out.reserve(markdownText.size());
    bool inCodeBlock = false;
    for (size_t i = 0; i < markdownText.size(); ++i) {
        if (i + 2 < markdownText.size() &&
            markdownText[i] == '`' && markdownText[i + 1] == '`' && markdownText[i + 2] == '`') {
            inCodeBlock = !inCodeBlock;
            i += 2;
            continue;
        }
        if (inCodeBlock) continue;
        char c = markdownText[i];
        if (c == '*' || c == '`' || c == '#' || c == '_') continue;
        out.push_back(c);
    }
    return out;
}

bool IsRepeatedStuckLoop(const std::vector<std::string>& recentFingerprints, int threshold) {
    if (threshold < 2 || static_cast<int>(recentFingerprints.size()) < threshold) return false;
    const std::string& last = recentFingerprints.back();
    if (last.empty()) return false;
    for (int i = 1; i < threshold; ++i) {
        if (recentFingerprints[recentFingerprints.size() - 1 - static_cast<size_t>(i)] != last) {
            return false;
        }
    }
    return true;
}

} // namespace autoagent::core
