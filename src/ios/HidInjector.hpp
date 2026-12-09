#pragma once

#import "ios/SpiDynamic.hpp"
#include <atomic>
#include <cstdint>
#include <functional>
#include <mutex>
#include <set>
#include <string>
#include <thread>

namespace autoagent::ios {

class HidInjector {
public:
    static HidInjector& Instance();

    bool Initialize(std::string& outError);
    void Shutdown();

    // Emergency kill-switch monitor (physical Volume Down press)
    void StartVolumeDownKillSwitch(std::function<void()> onVolumeDownPressed);
    void StopVolumeDownKillSwitch();

    // Guaranteed cleanup: lifts any active touch and releases all held HID keys
    void ResetAll();

    // Touch gestures in normalized [0.0 .. 1.0] physical LCD space
    bool Tap(double unitX, double unitY);
    bool DoubleTap(double unitX, double unitY);
    bool LongPress(double unitX, double unitY, int durationMs, const std::atomic<bool>& abortFlag);
    bool Swipe(double u1, double v1, double u2, double v2, int durationMs, const std::atomic<bool>& abortFlag);

    // Text & Hardware keys
    bool TypeUnicodeText(const std::string& utf8Text, bool submitEnter);
    bool ClearFocusedText();
    bool PressNamedKey(const std::string& keyName);
    bool PressHomeButton();
    bool WakeAndUnlockScreen();

private:
    HidInjector() = default;
    ~HidInjector();

    enum class TouchPhaseKind {
        Began,
        Moved,
        Ended
    };

    bool SendTouchFrameLocked(TouchPhaseKind phase, double unitX, double unitY);
    bool SendKeyStateLocked(uint32_t page, uint32_t usage, bool keyDown);
    static void SleepMs(int ms);
    static void HidMonitorCallback(void* target, void* refcon, IOHIDEventQueueRef queue, IOHIDEventRef event);

    mutable std::mutex mutex_;
    bool initialized_ = false;
    IOHIDEventSystemClientRef dispatchClient_ = nullptr;

    bool fingerDown_ = false;
    double lastUnitX_ = 0.5;
    double lastUnitY_ = 0.5;
    std::set<uint64_t> heldKeys_;

    // Monitor state
    std::atomic<bool> monitorRunning_{false};
    std::thread monitorThread_;
    CFRunLoopRef monitorRunLoop_ = nullptr;
    std::function<void()> onKillSwitch_;
};

} // namespace autoagent::ios
