#import "ios/HidInjector.hpp"

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#include <algorithm>
#include <cmath>
#include <mach/mach_time.h>
#include <time.h>

namespace autoagent::ios {

namespace {

double ClampUnit(double v) {
    if (!std::isfinite(v)) return 0.5;
    return std::clamp(v, 0.002, 0.998);
}

double SmoothSinCurve(double a, double b, double t) {
    double clampedT = std::clamp(t, 0.0, 1.0);
    double s = std::sin(std::sin(clampedT * M_PI * 0.5) * clampedT * M_PI * 0.5);
    return a + (b - a) * s;
}

} // namespace

HidInjector& HidInjector::Instance() {
    static HidInjector inst;
    return inst;
}

HidInjector::~HidInjector() {
    Shutdown();
}

void HidInjector::SleepMs(int ms) {
    if (ms <= 0) return;
    struct timespec ts {};
    ts.tv_sec = ms / 1000;
    ts.tv_nsec = static_cast<long>(ms % 1000) * 1000000L;
    nanosleep(&ts, nullptr);
}

bool HidInjector::Initialize(std::string& outError) {
    std::lock_guard<std::mutex> lk(mutex_);
    if (initialized_ && dispatchClient_ != nullptr) {
        return true;
    }

    const SpiSymbols& spi = LoadSpi();
    if (!spi.HasHidInjection()) {
        outError = "Thiếu các hàm IOHIDEvent SPI trong IOKit";
        return false;
    }

    dispatchClient_ = spi.IOHIDEventSystemClientCreate(kCFAllocatorDefault);
    if (dispatchClient_ == nullptr) {
        outError = "IOHIDEventSystemClientCreate trả về null (kiểm tra entitlement hid.client.event-dispatch)";
        return false;
    }

    initialized_ = true;
    return true;
}

void HidInjector::Shutdown() {
    StopVolumeDownKillSwitch();
    ResetAll();

    std::lock_guard<std::mutex> lk(mutex_);
    if (dispatchClient_ != nullptr) {
        CFRelease(dispatchClient_);
        dispatchClient_ = nullptr;
    }
    initialized_ = false;
}

bool HidInjector::SendTouchFrameLocked(TouchPhaseKind phase, double unitX, double unitY) {
    if (!initialized_ || dispatchClient_ == nullptr) {
        return false;
    }

    const SpiSymbols& spi = LoadSpi();
    const double x = ClampUnit(unitX);
    const double y = ClampUnit(unitY);
    const uint64_t now = mach_absolute_time();

    const boolean_t isTouching = (phase != TouchPhaseKind::Ended) ? 1 : 0;
    uint32_t eventMask = 0;
    if (phase == TouchPhaseKind::Began || phase == TouchPhaseKind::Ended) {
        eventMask = kIOHIDDigitizerEventTouch | kIOHIDDigitizerEventIdentity;
    } else {
        eventMask = kIOHIDDigitizerEventPosition | kIOHIDDigitizerEventAttribute;
    }

    IOHIDEventRef handEvent = spi.IOHIDEventCreateDigitizerEvent(
        kCFAllocatorDefault,
        now,
        kIOHIDDigitizerTransducerTypeHand,
        0,
        0,
        eventMask,
        0,
        0.0,
        0.0,
        0.0,
        0.0,
        0.0,
        0,
        isTouching,
        0);

    if (handEvent == nullptr) {
        return false;
    }

    spi.IOHIDEventSetIntegerValue(handEvent, kIOHIDEventFieldIsBuiltIn, 1);
    spi.IOHIDEventSetIntegerValue(handEvent, kIOHIDEventFieldDigitizerIsDisplayIntegrated, 1);

    constexpr uint32_t kFingerId = 2;
    const double radius = isTouching ? 5.0 : 0.0;

    IOHIDEventRef fingerEvent = spi.IOHIDEventCreateDigitizerFingerEvent(
        kCFAllocatorDefault,
        now,
        kFingerId,
        kFingerId,
        eventMask,
        x,
        y,
        0.0,
        0.0,
        90.0,
        isTouching,
        isTouching,
        0);

    if (fingerEvent != nullptr) {
        spi.IOHIDEventSetFloatValue(fingerEvent, kIOHIDEventFieldDigitizerMinorRadius, radius);
        spi.IOHIDEventSetFloatValue(fingerEvent, kIOHIDEventFieldDigitizerMajorRadius, radius);
        spi.IOHIDEventAppendEvent(handEvent, fingerEvent, 0);
        CFRelease(fingerEvent);
    }

    spi.IOHIDEventSetSenderID(handEvent, kVerifiedHidSenderId);
    spi.IOHIDEventSystemClientDispatchEvent(dispatchClient_, handEvent);
    CFRelease(handEvent);

    fingerDown_ = (isTouching != 0);
    lastUnitX_ = x;
    lastUnitY_ = y;
    return true;
}

bool HidInjector::SendKeyStateLocked(uint32_t page, uint32_t usage, bool keyDown) {
    if (!initialized_ || dispatchClient_ == nullptr) {
        return false;
    }

    const SpiSymbols& spi = LoadSpi();
    IOHIDEventRef ev = spi.IOHIDEventCreateKeyboardEvent(
        kCFAllocatorDefault,
        mach_absolute_time(),
        page,
        usage,
        keyDown ? 1 : 0,
        0);

    if (ev == nullptr) {
        return false;
    }

    spi.IOHIDEventSetSenderID(ev, kVerifiedHidSenderId);
    spi.IOHIDEventSystemClientDispatchEvent(dispatchClient_, ev);
    CFRelease(ev);

    uint64_t packed = (static_cast<uint64_t>(page) << 32) | static_cast<uint64_t>(usage);
    if (keyDown) {
        heldKeys_.insert(packed);
    } else {
        heldKeys_.erase(packed);
    }
    return true;
}

void HidInjector::ResetAll() {
    std::lock_guard<std::mutex> lk(mutex_);
    if (!initialized_ || dispatchClient_ == nullptr) {
        fingerDown_ = false;
        heldKeys_.clear();
        return;
    }

    if (fingerDown_) {
        SendTouchFrameLocked(TouchPhaseKind::Ended, lastUnitX_, lastUnitY_);
    }

    std::set<uint64_t> activeCopy = heldKeys_;
    for (uint64_t packed : activeCopy) {
        uint32_t page = static_cast<uint32_t>(packed >> 32);
        uint32_t usage = static_cast<uint32_t>(packed & 0xFFFFFFFFULL);
        SendKeyStateLocked(page, usage, false);
    }
    heldKeys_.clear();
}

bool HidInjector::Tap(double unitX, double unitY) {
    std::string err;
    if (!Initialize(err)) return false;

    {
        std::lock_guard<std::mutex> lk(mutex_);
        if (!SendTouchFrameLocked(TouchPhaseKind::Began, unitX, unitY)) return false;
    }
    SleepMs(55);
    {
        std::lock_guard<std::mutex> lk(mutex_);
        return SendTouchFrameLocked(TouchPhaseKind::Ended, unitX, unitY);
    }
}

bool HidInjector::DoubleTap(double unitX, double unitY) {
    if (!Tap(unitX, unitY)) return false;
    SleepMs(130);
    return Tap(unitX, unitY);
}

bool HidInjector::LongPress(double unitX, double unitY, int durationMs, const std::atomic<bool>& abortFlag) {
    std::string err;
    if (!Initialize(err)) return false;

    int clampedMs = std::clamp(durationMs, 200, 4000);
    {
        std::lock_guard<std::mutex> lk(mutex_);
        if (!SendTouchFrameLocked(TouchPhaseKind::Began, unitX, unitY)) return false;
    }

    int elapsed = 0;
    while (elapsed < clampedMs && !abortFlag.load(std::memory_order_acquire)) {
        int slice = std::min(50, clampedMs - elapsed);
        SleepMs(slice);
        elapsed += slice;
    }

    std::lock_guard<std::mutex> lk(mutex_);
    return SendTouchFrameLocked(TouchPhaseKind::Ended, unitX, unitY);
}

bool HidInjector::Swipe(
    double u1,
    double v1,
    double u2,
    double v2,
    int durationMs,
    const std::atomic<bool>& abortFlag) {
    std::string err;
    if (!Initialize(err)) return false;

    int totalMs = std::clamp(durationMs, 80, 3000);
    constexpr int kStepMs = 16;
    int steps = std::max(4, totalMs / kStepMs);

    {
        std::lock_guard<std::mutex> lk(mutex_);
        if (!SendTouchFrameLocked(TouchPhaseKind::Began, u1, v1)) return false;
    }

    double curU = u1;
    double curV = v1;
    for (int i = 1; i <= steps; ++i) {
        if (abortFlag.load(std::memory_order_acquire)) {
            break;
        }
        SleepMs(kStepMs);
        double t = static_cast<double>(i) / static_cast<double>(steps);
        curU = SmoothSinCurve(u1, u2, t);
        curV = SmoothSinCurve(v1, v2, t);
        std::lock_guard<std::mutex> lk(mutex_);
        SendTouchFrameLocked(TouchPhaseKind::Moved, curU, curV);
    }

    SleepMs(20);
    std::lock_guard<std::mutex> lk(mutex_);
    return SendTouchFrameLocked(TouchPhaseKind::Ended, curU, curV);
}

bool HidInjector::TypeUnicodeText(const std::string& utf8Text, bool submitEnter) {
    if (utf8Text.empty()) return false;
    std::string err;
    if (!Initialize(err)) return false;

    @autoreleasepool {
        NSString* nsText = [NSString stringWithUTF8String:utf8Text.c_str()];
        if (nsText == nil) return false;
        [UIPasteboard generalPasteboard].string = nsText;
    }

    // Allow pasteboardd synchronization before hardware Cmd+V
    SleepMs(55);

    {
        std::lock_guard<std::mutex> lk(mutex_);
        SendKeyStateLocked(kHIDPage_KeyboardOrKeypad, kHIDUsage_KeyboardLeftGUI, true);
    }
    SleepMs(20);
    {
        std::lock_guard<std::mutex> lk(mutex_);
        SendKeyStateLocked(kHIDPage_KeyboardOrKeypad, kHIDUsage_KeyboardV, true);
    }
    SleepMs(45);
    {
        std::lock_guard<std::mutex> lk(mutex_);
        SendKeyStateLocked(kHIDPage_KeyboardOrKeypad, kHIDUsage_KeyboardV, false);
    }
    SleepMs(15);
    {
        std::lock_guard<std::mutex> lk(mutex_);
        SendKeyStateLocked(kHIDPage_KeyboardOrKeypad, kHIDUsage_KeyboardLeftGUI, false);
    }

    if (submitEnter) {
        SleepMs(95);
        PressNamedKey("enter");
    }
    return true;
}

bool HidInjector::ClearFocusedText() {
    std::string err;
    if (!Initialize(err)) return false;

    {
        std::lock_guard<std::mutex> lk(mutex_);
        SendKeyStateLocked(kHIDPage_KeyboardOrKeypad, kHIDUsage_KeyboardLeftGUI, true);
    }
    SleepMs(20);
    {
        std::lock_guard<std::mutex> lk(mutex_);
        SendKeyStateLocked(kHIDPage_KeyboardOrKeypad, kHIDUsage_KeyboardA, true);
    }
    SleepMs(40);
    {
        std::lock_guard<std::mutex> lk(mutex_);
        SendKeyStateLocked(kHIDPage_KeyboardOrKeypad, kHIDUsage_KeyboardA, false);
        SendKeyStateLocked(kHIDPage_KeyboardOrKeypad, kHIDUsage_KeyboardLeftGUI, false);
    }
    SleepMs(45);
    return PressNamedKey("backspace");
}

bool HidInjector::PressNamedKey(const std::string& keyName) {
    std::string err;
    if (!Initialize(err)) return false;

    uint32_t page = kHIDPage_KeyboardOrKeypad;
    uint32_t usage = 0;

    if (keyName == "enter" || keyName == "return") {
        usage = kHIDUsage_KeyboardReturnOrEnter;
    } else if (keyName == "backspace" || keyName == "delete") {
        usage = kHIDUsage_KeyboardDeleteOrBackspace;
    } else if (keyName == "escape" || keyName == "esc") {
        usage = kHIDUsage_KeyboardEscape;
    } else if (keyName == "tab") {
        usage = kHIDUsage_KeyboardTab;
    } else if (keyName == "space") {
        usage = kHIDUsage_KeyboardSpacebar;
    } else if (keyName == "up") {
        usage = kHIDUsage_KeyboardUpArrow;
    } else if (keyName == "down") {
        usage = kHIDUsage_KeyboardDownArrow;
    } else if (keyName == "left") {
        usage = kHIDUsage_KeyboardLeftArrow;
    } else if (keyName == "right") {
        usage = kHIDUsage_KeyboardRightArrow;
    } else if (keyName == "home") {
        page = kHIDPage_Consumer;
        usage = kHIDUsage_Csmr_Menu;
    } else if (keyName == "lock") {
        page = kHIDPage_Consumer;
        usage = kHIDUsage_Csmr_ACLock;
    } else if (keyName == "unlock") {
        page = kHIDPage_Consumer;
        usage = kHIDUsage_Csmr_ACUnlock;
    } else if (keyName == "volume_up") {
        page = kHIDPage_Consumer;
        usage = kHIDUsage_Csmr_VolumeIncrement;
    } else {
        return false;
    }

    {
        std::lock_guard<std::mutex> lk(mutex_);
        if (!SendKeyStateLocked(page, usage, true)) return false;
    }
    SleepMs(50);
    {
        std::lock_guard<std::mutex> lk(mutex_);
        return SendKeyStateLocked(page, usage, false);
    }
}

bool HidInjector::PressHomeButton() {
    return PressNamedKey("home");
}

bool HidInjector::WakeAndUnlockScreen() {
    return PressNamedKey("unlock");
}

void HidInjector::HidMonitorCallback(
    void* target,
    void* /*refcon*/,
    IOHIDEventQueueRef /*queue*/,
    IOHIDEventRef event) {
    if (!target || !event) return;
    const SpiSymbols& spi = LoadSpi();
    if (!spi.IOHIDEventGetType || !spi.IOHIDEventGetIntegerValue) return;

    if (spi.IOHIDEventGetType(event) == kIOHIDEventTypeKeyboard) {
        CFIndex page = spi.IOHIDEventGetIntegerValue(event, kIOHIDEventFieldKeyboardUsagePage);
        CFIndex usage = spi.IOHIDEventGetIntegerValue(event, kIOHIDEventFieldKeyboardUsage);
        CFIndex down = spi.IOHIDEventGetIntegerValue(event, kIOHIDEventFieldKeyboardDown);

        // Physical Volume Down button triggers immediate hardware kill-switch
        if (page == static_cast<CFIndex>(kHIDPage_Consumer) &&
            usage == static_cast<CFIndex>(kHIDUsage_Csmr_VolumeDecrement) &&
            down != 0) {
            auto* self = static_cast<HidInjector*>(target);
            if (self->onKillSwitch_) {
                self->onKillSwitch_();
            }
        }
    }
}

void HidInjector::StartVolumeDownKillSwitch(std::function<void()> onVolumeDownPressed) {
    StopVolumeDownKillSwitch();

    const SpiSymbols& spi = LoadSpi();
    if (!spi.IOHIDEventSystemClientScheduleWithRunLoop ||
        !spi.IOHIDEventSystemClientRegisterEventCallback) {
        return;
    }

    onKillSwitch_ = std::move(onVolumeDownPressed);
    monitorRunning_.store(true, std::memory_order_release);

    monitorThread_ = std::thread([this]() {
        @autoreleasepool {
            const SpiSymbols& s = LoadSpi();
            IOHIDEventSystemClientRef monClient = nullptr;
            if (s.IOHIDEventSystemClientCreateWithType) {
                monClient = s.IOHIDEventSystemClientCreateWithType(kCFAllocatorDefault, 1 /* Monitor */, nullptr);
            }
            if (monClient == nullptr && s.IOHIDEventSystemClientCreate) {
                monClient = s.IOHIDEventSystemClientCreate(kCFAllocatorDefault);
            }
            if (monClient == nullptr) {
                monitorRunning_.store(false, std::memory_order_release);
                return;
            }

            CFRunLoopRef rl = CFRunLoopGetCurrent();
            {
                std::lock_guard<std::mutex> lk(mutex_);
                monitorRunLoop_ = rl;
            }

            s.IOHIDEventSystemClientScheduleWithRunLoop(monClient, rl, kCFRunLoopDefaultMode);
            s.IOHIDEventSystemClientRegisterEventCallback(monClient, &HidInjector::HidMonitorCallback, this, nullptr);

            while (monitorRunning_.load(std::memory_order_acquire)) {
                CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.5, false);
            }

            if (s.IOHIDEventSystemClientUnregisterEventCallback) {
                s.IOHIDEventSystemClientUnregisterEventCallback(monClient);
            }
            if (s.IOHIDEventSystemClientUnscheduleWithRunLoop) {
                s.IOHIDEventSystemClientUnscheduleWithRunLoop(monClient, rl, kCFRunLoopDefaultMode);
            }
            CFRelease(monClient);

            std::lock_guard<std::mutex> lk(mutex_);
            monitorRunLoop_ = nullptr;
        }
    });
}

void HidInjector::StopVolumeDownKillSwitch() {
    monitorRunning_.store(false, std::memory_order_release);
    {
        std::lock_guard<std::mutex> lk(mutex_);
        if (monitorRunLoop_ != nullptr) {
            CFRunLoopStop(monitorRunLoop_);
        }
    }
    if (monitorThread_.joinable()) {
        monitorThread_.join();
    }
}

} // namespace autoagent::ios
