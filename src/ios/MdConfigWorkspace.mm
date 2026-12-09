#import "ios/MdConfigWorkspace.hpp"

#import <Foundation/Foundation.h>
#include <algorithm>
#include <sstream>
#include <sys/stat.h>

namespace autoagent::ios {

namespace {

NSString* const kDefaultsSettingsKey = @"com.vxnqr.antigravity.settings_json";
NSString* const kDefaultsDisabledRulesKey = @"com.vxnqr.antigravity.disabled_rules";

std::string ExtractFirstNonEmptySummary(const std::string& content) {
    std::istringstream ss(content);
    std::string line;
    while (std::getline(ss, line)) {
        while (!line.empty() && (line.front() == '#' || line.front() == ' ' || line.front() == '-' || line.front() == '\r')) {
            line.erase(line.begin());
        }
        while (!line.empty() && (line.back() == '\r' || line.back() == ' ')) {
            line.pop_back();
        }
        if (!line.empty() && line != "---") {
            if (line.size() > 110) line = line.substr(0, 110) + "...";
            return line;
        }
    }
    return "Tài liệu Markdown tùy chỉnh";
}

bool WriteUtf8FileAtomic(NSString* targetPath, const std::string& content, std::string& outErr) {
    if (targetPath == nil) {
        outErr = "Đường dẫn file trống";
        return false;
    }
    NSData* data = [NSData dataWithBytes:content.data() length:content.size()];
    NSError* nsErr = nil;
    BOOL ok = [data writeToFile:targetPath options:NSDataWritingAtomic error:&nsErr];
    if (!ok) {
        const char* desc = nsErr ? [[nsErr localizedDescription] UTF8String] : nullptr;
        outErr = desc ? std::string(desc) : "Không thể ghi file xuống bộ nhớ";
        return false;
    }
    return true;
}

} // namespace

MdConfigWorkspace& MdConfigWorkspace::Instance() {
    static MdConfigWorkspace inst;
    return inst;
}

void MdConfigWorkspace::EnsureInitialized() {
    if (initialized_ && !rootDir_.empty()) return;

    @autoreleasepool {
        NSFileManager* fm = [NSFileManager defaultManager];
        NSArray<NSString*>* docDirs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
        NSString* baseDoc = (docDirs.count > 0) ? docDirs.firstObject : @"/var/mobile/Documents";

        // Ensure writable directory even under no-container platform-application
        NSString* candidate = [baseDoc stringByAppendingPathComponent:@"config"];
        NSError* dirErr = nil;
        if (![fm createDirectoryAtPath:candidate withIntermediateDirectories:YES attributes:nil error:&dirErr]) {
            candidate = @"/var/mobile/Library/Preferences/AntigravityConfig";
            [fm createDirectoryAtPath:candidate withIntermediateDirectories:YES attributes:nil error:nil];
        }

        NSString* rulesDir = [candidate stringByAppendingPathComponent:@"rules"];
        NSString* skillsDir = [candidate stringByAppendingPathComponent:@"skills"];
        [fm createDirectoryAtPath:rulesDir withIntermediateDirectories:YES attributes:nil error:nil];
        [fm createDirectoryAtPath:skillsDir withIntermediateDirectories:YES attributes:nil error:nil];

        rootDir_ = std::string([candidate UTF8String]);

        // Seed default GEMINI.md if missing
        NSString* geminiPath = [candidate stringByAppendingPathComponent:@"GEMINI.md"];
        if (![fm fileExistsAtPath:geminiPath]) {
            std::string seedGemini =
                "# GEMINI.md — Chỉ Thị Hệ Thống Tùy Chỉnh (iPhone 14)\n\n"
                "- Bạn là trợ lý riêng chạy trực tiếp trên iPhone 14 (iOS 16.6.1) của chủ máy.\n"
                "- Trả lời bằng Tiếng Việt tự nhiên, gãy gọn, đi thẳng vào kết quả thực tế.\n"
                "- Khi chủ máy yêu cầu kiểm tra máy, dọn rác, mở ứng dụng hay thao tác màn hình: chủ động chạy công cụ tương ứng ngay lập tức, không hỏi lại rườm rà.\n"
                "- Bạn có thể sửa trực tiếp file GEMINI.md này hoặc thêm các file .md trong tab Rules / Skills bất kỳ lúc nào.\n";
            std::string ignore;
            WriteUtf8FileAtomic(geminiPath, seedGemini, ignore);
        }

        // Seed default rule .md if rules/ is empty
        NSArray* existingRules = [fm contentsOfDirectoryAtPath:rulesDir error:nil];
        if (existingRules == nil || existingRules.count == 0) {
            NSString* r1 = [rulesDir stringByAppendingPathComponent:@"tro_ly_giong_noi_vi.md"];
            std::string seedRule =
                "# Quy Tắc Trợ Lý & Điều Hành iPhone\n\n"
                "1. Xưng hô thân thiện ('tôi' - 'bạn'), câu chữ rõ ràng dễ nghe khi đọc qua giọng nói Tiếng Việt.\n"
                "2. Luôn dùng số liệu đo thực tế từ thiết bị (RAM, GB trống, % pin, danh sách tiến trình/thư viện) thay vì suy đoán.\n"
                "3. Khi điều khiển màn hình ứng dụng khác, kiểm tra kỹ ảnh chụp màn hình từng bước trước khi bấm.\n";
            std::string ignore;
            WriteUtf8FileAtomic(r1, seedRule, ignore);
        }

        // Seed default skills .md if skills/ is empty
        NSArray* existingSkills = [fm contentsOfDirectoryAtPath:skillsDir error:nil];
        if (existingSkills == nil || existingSkills.count == 0) {
            NSString* s1 = [skillsDir stringByAppendingPathComponent:@"quet_va_toi_uu_may.md"];
            std::string seedSkill1 =
                "# Quy Trình Quét An Toàn & Tối Ưu Hóa iPhone (iOS 16.6.1)\n\n"
                "Khi chủ máy yêu cầu quét kiểm tra máy hoặc tối ưu hiệu năng:\n"
                "1. Gọi `system_audit` để kiểm tra toàn bộ thư viện `.dylib` nạp thêm, `LaunchDaemons`, các cổng mạng nội bộ đang lắng nghe, cấu hình Profile/MDM và danh sách app cài bên ngoài App Store.\n"
                "2. Gọi `device_status` để đo chính xác dung lượng RAM 6GB (Active, Wired, Compressed, Free), bộ nhớ trong và trạng thái nhiệt/pin.\n"
                "3. Nếu chủ máy muốn làm sạch bộ nhớ, gọi `clean_junk` để xóa log chẩn đoán `.ips` cũ và file tạm.\n"
                "4. Tổng hợp báo cáo ngắn gọn theo từng mục: Mức độ an toàn, Các thành phần can thiệp phát hiện được, và Tình trạng tài nguyên máy.\n";
            std::string ignore;
            WriteUtf8FileAtomic(s1, seedSkill1, ignore);

            NSString* s2 = [skillsDir stringByAppendingPathComponent:@"thay_the_siri_tieng_viet.md"];
            std::string seedSkill2 =
                "# Thiết Lập Gọi Trợ Lý Giọng Nói Tiếng Việt Thay Siri\n\n"
                "Ứng dụng đăng ký sẵn URL scheme `agy://voice` (mở thẳng chế độ nghe Tiếng Việt tự động và trả lời bằng giọng nói Tiếng Việt).\n"
                "Khi chủ máy muốn gắn nút gọi nhanh thay Siri:\n"
                "1. Gọi công cụ `siri_voice_setup` để chép sẵn `agy://voice` vào Clipboard và mở ứng dụng Phím tắt (Shortcuts).\n"
                "2. Hướng dẫn chủ máy tạo 1 Phím tắt tên là `Trợ lý` có hành động duy nhất `Mở URL: agy://voice`, sau đó gắn vào `Cài đặt > Trợ năng > Cảm ứng > Chạm vào mặt sau (Chạm hai lần)` hoặc gọi bằng khẩu lệnh Siri.\n";
            WriteUtf8FileAtomic(s2, seedSkill2, ignore);
        }

        initialized_ = true;
    }
}

std::string MdConfigWorkspace::RootConfigDir() const {
    return rootDir_;
}

std::string MdConfigWorkspace::SanitizeMdFileName(const std::string& rawName) const {
    std::string clean;
    for (char c : rawName) {
        if (c == '/' || c == '\\' || c == ':' || c == '\0') continue;
        clean.push_back(c);
    }
    while (!clean.empty() && (clean.front() == '.' || clean.front() == ' ')) {
        clean.erase(clean.begin());
    }
    if (clean.empty()) clean = "custom_rule.md";
    if (clean.size() < 3 || clean.substr(clean.size() - 3) != ".md") {
        clean += ".md";
    }
    return clean;
}

std::string MdConfigWorkspace::FolderPath(const std::string& folder) const {
    if (folder == "rules") return rootDir_ + "/rules";
    if (folder == "skills") return rootDir_ + "/skills";
    return rootDir_;
}

core::AgentConfig MdConfigWorkspace::LoadSettings() {
    EnsureInitialized();
    core::AgentConfig cfg;
    @autoreleasepool {
        NSString* filePath = [[NSString stringWithUTF8String:rootDir_.c_str()] stringByAppendingPathComponent:@"settings.json"];
        NSData* data = [NSData dataWithContentsOfFile:filePath];
        if (data == nil || data.length == 0) {
            NSString* cached = [[NSUserDefaults standardUserDefaults] stringForKey:kDefaultsSettingsKey];
            if (cached != nil && cached.length > 0) {
                data = [cached dataUsingEncoding:NSUTF8StringEncoding];
            }
        }
        if (data != nil && data.length > 0) {
            std::string raw(static_cast<const char*>(data.bytes), data.length);
            core::JsonValue obj;
            std::string err;
            if (core::ParseJson(raw, obj, err) && obj.type == core::JsonType::Object) {
                cfg = core::AgentConfig::FromJson(obj, cfg);
            }
        }
    }
    return cfg;
}

bool MdConfigWorkspace::SaveSettings(const core::AgentConfig& cfg, std::string& outError) {
    EnsureInitialized();
    @autoreleasepool {
        std::string serialized = core::SerializeJson(cfg.ToJson(false));
        NSString* nsJson = [NSString stringWithUTF8String:serialized.c_str()];
        if (nsJson != nil) {
            [[NSUserDefaults standardUserDefaults] setObject:nsJson forKey:kDefaultsSettingsKey];
            [[NSUserDefaults standardUserDefaults] synchronize];
        }

        NSString* filePath = [[NSString stringWithUTF8String:rootDir_.c_str()] stringByAppendingPathComponent:@"settings.json"];
        std::string fileErr;
        bool diskOk = WriteUtf8FileAtomic(filePath, serialized, fileErr);
        if (!diskOk && nsJson == nil) {
            outError = fileErr;
            return false;
        }
        chmod([filePath fileSystemRepresentation], 0600);
        return true;
    }
}

std::string MdConfigWorkspace::ReadGeminiMd() {
    EnsureInitialized();
    std::string content;
    ReadMdFile("root", "GEMINI.md", content);
    return content;
}

bool MdConfigWorkspace::WriteGeminiMd(const std::string& content, std::string& outError) {
    EnsureInitialized();
    @autoreleasepool {
        NSString* path = [[NSString stringWithUTF8String:rootDir_.c_str()] stringByAppendingPathComponent:@"GEMINI.md"];
        return WriteUtf8FileAtomic(path, content, outError);
    }
}

bool MdConfigWorkspace::IsRuleEnabled(const std::string& fileName) {
    @autoreleasepool {
        NSArray<NSString*>* disabled = [[NSUserDefaults standardUserDefaults] stringArrayForKey:kDefaultsDisabledRulesKey];
        if (disabled == nil) return true;
        NSString* nsName = [NSString stringWithUTF8String:fileName.c_str()];
        return nsName ? ![disabled containsObject:nsName] : true;
    }
}

void MdConfigWorkspace::SetRuleEnabled(const std::string& fileName, bool enabled) {
    @autoreleasepool {
        NSString* nsName = [NSString stringWithUTF8String:fileName.c_str()];
        if (nsName == nil) return;
        NSMutableArray<NSString*>* arr = [[[NSUserDefaults standardUserDefaults] stringArrayForKey:kDefaultsDisabledRulesKey] mutableCopy];
        if (arr == nil) arr = [NSMutableArray array];
        if (enabled) {
            [arr removeObject:nsName];
        } else if (![arr containsObject:nsName]) {
            [arr addObject:nsName];
        }
        [[NSUserDefaults standardUserDefaults] setObject:arr forKey:kDefaultsDisabledRulesKey];
        [[NSUserDefaults standardUserDefaults] synchronize];
    }
}

std::vector<MdFileEntry> MdConfigWorkspace::ListMdFiles(const std::string& folder) {
    EnsureInitialized();
    std::vector<MdFileEntry> out;
    @autoreleasepool {
        std::string dirStr = FolderPath(folder);
        NSString* dirNs = [NSString stringWithUTF8String:dirStr.c_str()];
        NSFileManager* fm = [NSFileManager defaultManager];
        NSArray<NSString*>* items = [fm contentsOfDirectoryAtPath:dirNs error:nil];
        for (NSString* item in items) {
            if (![[item lowercaseString] hasSuffix:@".md"]) continue;
            NSString* fullNs = [dirNs stringByAppendingPathComponent:item];
            NSDictionary* attrs = [fm attributesOfItemAtPath:fullNs error:nil];
            size_t sz = attrs ? static_cast<size_t>([attrs fileSize]) : 0;

            std::string fname([item UTF8String]);
            std::string body;
            NSData* d = [NSData dataWithContentsOfFile:fullNs];
            if (d && d.length > 0) {
                body.assign(static_cast<const char*>(d.bytes), std::min<size_t>(d.length, 512));
            }
            bool en = (folder == "rules") ? IsRuleEnabled(fname) : true;
            out.push_back(MdFileEntry{
                fname,
                std::string([fullNs UTF8String]),
                sz,
                en,
                ExtractFirstNonEmptySummary(body)
            });
        }
    }
    std::sort(out.begin(), out.end(), [](const MdFileEntry& a, const MdFileEntry& b) {
        return a.fileName < b.fileName;
    });
    return out;
}

bool MdConfigWorkspace::ReadMdFile(const std::string& folder, const std::string& fileName, std::string& outContent) {
    EnsureInitialized();
    @autoreleasepool {
        std::string dirStr = FolderPath(folder);
        std::string cleanName = (folder == "root" && fileName == "GEMINI.md") ? "GEMINI.md" : SanitizeMdFileName(fileName);
        NSString* fullNs = [[NSString stringWithUTF8String:dirStr.c_str()]
            stringByAppendingPathComponent:[NSString stringWithUTF8String:cleanName.c_str()]];
        NSData* d = [NSData dataWithContentsOfFile:fullNs];
        if (d == nil) return false;
        outContent.assign(static_cast<const char*>(d.bytes), d.length);
        return true;
    }
}

bool MdConfigWorkspace::WriteMdFile(
    const std::string& folder,
    const std::string& fileName,
    const std::string& content,
    std::string& outError) {
    EnsureInitialized();
    if (folder == "root" || fileName == "GEMINI.md") {
        return WriteGeminiMd(content, outError);
    }
    @autoreleasepool {
        std::string dirStr = FolderPath(folder);
        std::string cleanName = SanitizeMdFileName(fileName);
        NSString* fullNs = [[NSString stringWithUTF8String:dirStr.c_str()]
            stringByAppendingPathComponent:[NSString stringWithUTF8String:cleanName.c_str()]];
        return WriteUtf8FileAtomic(fullNs, content, outError);
    }
}

bool MdConfigWorkspace::DeleteMdFile(const std::string& folder, const std::string& fileName) {
    EnsureInitialized();
    if (folder == "root") return false;
    @autoreleasepool {
        std::string dirStr = FolderPath(folder);
        std::string cleanName = SanitizeMdFileName(fileName);
        NSString* fullNs = [[NSString stringWithUTF8String:dirStr.c_str()]
            stringByAppendingPathComponent:[NSString stringWithUTF8String:cleanName.c_str()]];
        return [[NSFileManager defaultManager] removeItemAtPath:fullNs error:nil];
    }
}

core::CustomMdContext MdConfigWorkspace::BuildActivePromptContext() {
    EnsureInitialized();
    core::CustomMdContext ctx;
    ctx.geminiMdContent = ReadGeminiMd();

    auto ruleEntries = ListMdFiles("rules");
    for (const auto& r : ruleEntries) {
        if (!r.enabled) continue;
        std::string body;
        if (ReadMdFile("rules", r.fileName, body) && !body.empty()) {
            ctx.activeRules.emplace_back(r.fileName, std::move(body));
        }
    }

    auto skillEntries = ListMdFiles("skills");
    for (const auto& s : skillEntries) {
        ctx.availableSkills.push_back(core::SkillSummaryItem{s.fileName, s.summaryLine});
    }
    return ctx;
}

} // namespace autoagent::ios
