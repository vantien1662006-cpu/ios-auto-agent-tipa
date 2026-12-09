# AutoAgent (.tipa) — Agent Tự Hành 100% Trên iPhone 14 (iOS 16.6.1 • TrollStore 2)

Gói ứng dụng **TrollStore 2 (`.tipa`)** chạy độc lập hoàn toàn trên iPhone mà không cần cắm hay bật máy tính:
- **`autoagentd` (Daemon nền miễn nhiễm Jetsam)**: Được `AutoAgent.app` khởi chạy qua `posix_spawn` persona root (`uid=0`) để khóa `JETSAM_PRIORITY_CRITICAL` + chống đóng băng (`SET_PROCESS_IS_FREEZABLE = 0`), sau đó hạ xuống phiên `mobile (501)` để giữ sống vĩnh viễn dưới nền kể cả khi mở game/app nặng.
- **Nhìn toàn màn hình thời gian thực**: Chụp trực tiếp bộ đệm phần cứng `CARenderServerRenderDisplay("LCD")` qua `IOSurface` + nén `ImageIO` JPEG (không phụ thuộc luồng UI).
- **Tự động chạm / vuốt / mở app / nhập Tiếng Việt**: Bơm sự kiện cảm ứng đa điểm và phím cứng qua `IOHIDEventSystemClientDispatchEvent` (`0x8000000817319371`), mở thẳng ứng dụng qua `LSApplicationWorkspace`, và dán chuỗi Tiếng Việt có dấu qua Clipboard nền + phím cứng `Cmd+V` (không bị bộ gõ Telex làm sai dấu).
- **Cầu dao dừng khẩn cấp phần cứng**: Nhấn **phím cứng Giảm âm lượng (Volume Down)** bất kỳ lúc nào để lập tức cắt vòng lặp Agent, nhấc toàn bộ điểm chạm ảo và hủy kết nối mạng đang chờ.
- **Điều khiển trực tiếp trên App, Phím tắt (Back Tap) hoặc Telegram Bot**: Hỗ trợ cả Google Gemini (`gemini-2.5-flash`) và mọi API tương thích OpenAI Vision.

## 1. Cài đặt TrollStore 2 trên iPhone 14 (iOS 16.6.1) *(nếu máy chưa cài)*

1. Tuyệt đối **tắt Tự động cập nhật iOS** (iOS `16.6.1` là mốc cuối cùng trên chip A15 còn lỗ hổng CoreTrust).
2. Đảm bảo trên iPhone có cài sẵn app **Mẹo (Tips)** của Apple, tạm tắt *Tìm iPhone (Find My)*, cắm cáp vào PC Windows và chạy **TrollRestore** (chọn thay thế `Tips`) → máy khởi động lại → mở app **Mẹo** bấm **Install TrollStore** → vào `TrollStore > Settings > Install Persistence Helper > Tips`.
3. Bật **Cài đặt > Quyền riêng tư & Bảo mật > Chế độ nhà phát triển (Developer Mode)** trên iPhone.

## 2. Biên dịch file `AutoAgent.tipa` qua GitHub Actions

1. Đẩy thư mục `ios-auto-agent-tipa` lên một repo GitHub (Private hoặc Public).
2. Vào tab **Actions** → chạy workflow **Build TrollStore AutoAgent TIPA** → tải gói `AutoAgent-TrollStore-Package` chứa `AutoAgent.tipa`.
3. Gửi `AutoAgent.tipa` sang iPhone → chọn **Mở bằng TrollStore** → **Install**.

## 3. Sử dụng trên iPhone 14

1. Mở **AutoAgent** trên màn hình chính → đợi 1 giây để đèn trạng thái báo `● SẴN SÀNG` (`Capture:OK • HID:OK • Jetsam:ON`).
2. Nhập **API Key** (ví dụ khóa Gemini từ Google AI Studio) → bấm **Lưu Cấu Hình Vào Daemon**.
3. Nhập việc cần làm (ví dụ: *"Mở Safari vào youtube.com tìm nhạc lofi chill và phát video đầu tiên"*) → bấm **▶ Chạy Agent**. App sẽ tự thu nhỏ về màn hình chính và thực hiện từng bước.
4. Muốn dừng bất kỳ lúc nào: nhấn **phím cứng Giảm âm lượng** bên hông máy (hoặc gán URL `http://127.0.0.1:18661/api/stop` vào *Chạm vào mặt sau / Back Tap*).

## 4. Kiểm thử lõi C++20 trên Windows

```powershell
$env:PATH = "C:\Users\Lenovo\.gemini\antigravity\scratch\MakDriverApp\w64devkit\bin;$env:PATH"
cmake -B build -G "MinGW Makefiles" -DCMAKE_BUILD_TYPE=Release
cmake --build build -j 4
.\build\verify_agent_core.exe
```
