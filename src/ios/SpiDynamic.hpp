#pragma once

#import <CoreFoundation/CoreFoundation.h>
#import <IOSurface/IOSurfaceRef.h>
#include <cstdint>
#include <mach/mach.h>
#include <spawn.h>
#include <sys/types.h>

namespace autoagent::ios {

using IOHIDFloat = double;
using IOHIDEventOptionBits = uint32_t;
using IOHIDEventField = uint32_t;
using IOHIDDigitizerEventMask = uint32_t;
using IOHIDDigitizerTransducerType = uint32_t;
using IOHIDEventType = uint32_t;

using IOHIDEventSystemClientRef = struct __IOHIDEventSystemClient*;
using IOHIDEventQueueRef = void*;
using IOHIDEventRef = struct __IOHIDEvent*;

using IOHIDEventSystemClientEventCallback = void (*)(
    void* target,
    void* refcon,
    IOHIDEventQueueRef queue,
    IOHIDEventRef event);

// Verified Apple IOHID constants (IOHIDEventTypes.h)
constexpr uint32_t kHIDPage_KeyboardOrKeypad = 0x07;
constexpr uint32_t kHIDPage_Consumer = 0x0C;

constexpr uint32_t kHIDUsage_KeyboardA = 0x04;
constexpr uint32_t kHIDUsage_KeyboardC = 0x06;
constexpr uint32_t kHIDUsage_KeyboardV = 0x19;
constexpr uint32_t kHIDUsage_Keyboard1 = 0x1E;
constexpr uint32_t kHIDUsage_Keyboard0 = 0x27;
constexpr uint32_t kHIDUsage_KeyboardReturnOrEnter = 0x28;
constexpr uint32_t kHIDUsage_KeyboardEscape = 0x29;
constexpr uint32_t kHIDUsage_KeyboardDeleteOrBackspace = 0x2A;
constexpr uint32_t kHIDUsage_KeyboardTab = 0x2B;
constexpr uint32_t kHIDUsage_KeyboardSpacebar = 0x2C;
constexpr uint32_t kHIDUsage_KeyboardRightArrow = 0x4F;
constexpr uint32_t kHIDUsage_KeyboardLeftArrow = 0x50;
constexpr uint32_t kHIDUsage_KeyboardDownArrow = 0x51;
constexpr uint32_t kHIDUsage_KeyboardUpArrow = 0x52;
constexpr uint32_t kHIDUsage_KeyboardLeftShift = 0xE1;
constexpr uint32_t kHIDUsage_KeyboardLeftGUI = 0xE3;

constexpr uint32_t kHIDUsage_Csmr_Power = 0x30;
constexpr uint32_t kHIDUsage_Csmr_Menu = 0x40; // Home button
constexpr uint32_t kHIDUsage_Csmr_VolumeIncrement = 0xE9;
constexpr uint32_t kHIDUsage_Csmr_VolumeDecrement = 0xEA;
constexpr uint32_t kHIDUsage_Csmr_ACLock = 0x26B;
constexpr uint32_t kHIDUsage_Csmr_ACUnlock = 0x26C;

constexpr uint32_t kIOHIDEventTypeNULL = 0;
constexpr uint32_t kIOHIDEventTypeKeyboard = 3;
constexpr uint32_t kIOHIDEventTypeDigitizer = 11;

constexpr uint32_t kIOHIDDigitizerTransducerTypeFinger = 2;
constexpr uint32_t kIOHIDDigitizerTransducerTypeHand = 3;

constexpr uint32_t kIOHIDDigitizerEventRange = (1u << 0);
constexpr uint32_t kIOHIDDigitizerEventTouch = (1u << 1);
constexpr uint32_t kIOHIDDigitizerEventPosition = (1u << 2);
constexpr uint32_t kIOHIDDigitizerEventIdentity = (1u << 5);
constexpr uint32_t kIOHIDDigitizerEventAttribute = (1u << 6);
constexpr uint32_t kIOHIDDigitizerEventCancel = (1u << 7);

constexpr uint32_t kIOHIDEventFieldIsBuiltIn = (kIOHIDEventTypeNULL << 16) + 4;

constexpr uint32_t kIOHIDEventFieldKeyboardUsagePage = (kIOHIDEventTypeKeyboard << 16) + 0;
constexpr uint32_t kIOHIDEventFieldKeyboardUsage = (kIOHIDEventTypeKeyboard << 16) + 1;
constexpr uint32_t kIOHIDEventFieldKeyboardDown = (kIOHIDEventTypeKeyboard << 16) + 2;

constexpr uint32_t kIOHIDEventFieldDigitizerX = (kIOHIDEventTypeDigitizer << 16) + 0;
constexpr uint32_t kIOHIDEventFieldDigitizerMajorRadius = kIOHIDEventFieldDigitizerX + 20;
constexpr uint32_t kIOHIDEventFieldDigitizerMinorRadius = kIOHIDEventFieldDigitizerX + 21;
constexpr uint32_t kIOHIDEventFieldDigitizerIsDisplayIntegrated = kIOHIDEventFieldDigitizerMajorRadius + 5;

// Verified sender ID for synthetic HID dispatch on iOS 15 / 16.6.1
constexpr uint64_t kVerifiedHidSenderId = 0x8000000817319371ULL;

// Verified XNU kern_memorystatus.h constants
constexpr int32_t kJetsamPriorityCritical = 19;
constexpr uint32_t kMemorystatusCmdSetPriorityProperties = 2;
constexpr uint32_t kMemorystatusCmdSetJetsamHighWaterMark = 5;
constexpr uint32_t kMemorystatusCmdSetJetsamTaskLimit = 6;
constexpr uint32_t kMemorystatusCmdSetProcessIsManaged = 16;
constexpr uint32_t kMemorystatusCmdSetProcessIsFreezable = 18;

struct MemorystatusPriorityProperties {
    int32_t priority;
    uint64_t user_data;
};

constexpr uint32_t kPosixSpawnPersonaFlagsOverride = 1;

struct SpiSymbols {
    // QuartzCore
    void (*CARenderServerRenderDisplay)(kern_return_t, CFStringRef, IOSurfaceRef, int, int) = nullptr;
    CFIndex (*CARenderServerGetDirtyFrameCount)(void*) = nullptr;

    // IOKit HID
    IOHIDEventSystemClientRef (*IOHIDEventSystemClientCreate)(CFAllocatorRef) = nullptr;
    IOHIDEventSystemClientRef (*IOHIDEventSystemClientCreateWithType)(CFAllocatorRef, int, CFDictionaryRef) = nullptr;
    void (*IOHIDEventSystemClientDispatchEvent)(IOHIDEventSystemClientRef, IOHIDEventRef) = nullptr;
    void (*IOHIDEventSystemClientScheduleWithRunLoop)(IOHIDEventSystemClientRef, CFRunLoopRef, CFStringRef) = nullptr;
    void (*IOHIDEventSystemClientUnscheduleWithRunLoop)(IOHIDEventSystemClientRef, CFRunLoopRef, CFStringRef) = nullptr;
    void (*IOHIDEventSystemClientRegisterEventCallback)(IOHIDEventSystemClientRef, IOHIDEventSystemClientEventCallback, void*, void*) = nullptr;
    void (*IOHIDEventSystemClientUnregisterEventCallback)(IOHIDEventSystemClientRef) = nullptr;

    IOHIDEventRef (*IOHIDEventCreateDigitizerEvent)(
        CFAllocatorRef, uint64_t, IOHIDDigitizerTransducerType, uint32_t, uint32_t,
        IOHIDDigitizerEventMask, uint32_t, IOHIDFloat, IOHIDFloat, IOHIDFloat,
        IOHIDFloat, IOHIDFloat, boolean_t, boolean_t, uint32_t) = nullptr;

    IOHIDEventRef (*IOHIDEventCreateDigitizerFingerEvent)(
        CFAllocatorRef, uint64_t, uint32_t, uint32_t, IOHIDDigitizerEventMask,
        IOHIDFloat, IOHIDFloat, IOHIDFloat, IOHIDFloat, IOHIDFloat,
        boolean_t, boolean_t, IOHIDEventOptionBits) = nullptr;

    IOHIDEventRef (*IOHIDEventCreateKeyboardEvent)(
        CFAllocatorRef, uint64_t, uint32_t, uint32_t, boolean_t, uint32_t) = nullptr;

    void (*IOHIDEventSetIntegerValue)(IOHIDEventRef, IOHIDEventField, CFIndex) = nullptr;
    CFIndex (*IOHIDEventGetIntegerValue)(IOHIDEventRef, IOHIDEventField) = nullptr;
    void (*IOHIDEventSetFloatValue)(IOHIDEventRef, IOHIDEventField, IOHIDFloat) = nullptr;
    void (*IOHIDEventSetSenderID)(IOHIDEventRef, uint64_t) = nullptr;
    void (*IOHIDEventAppendEvent)(IOHIDEventRef, IOHIDEventRef, uint32_t) = nullptr;
    IOHIDEventType (*IOHIDEventGetType)(IOHIDEventRef) = nullptr;

    // SpringBoardServices
    int (*SBSLaunchApplicationWithIdentifier)(CFStringRef, Boolean) = nullptr;

    // libsystem_kernel (Jetsam & Persona)
    int (*memorystatus_control)(uint32_t, int32_t, uint32_t, void*, size_t) = nullptr;
    int (*proc_track_dirty)(pid_t, uint32_t) = nullptr;
    int (*posix_spawnattr_set_persona_np)(const posix_spawnattr_t* __restrict, uid_t, uint32_t) = nullptr;
    int (*posix_spawnattr_set_persona_uid_np)(const posix_spawnattr_t* __restrict, uid_t) = nullptr;
    int (*posix_spawnattr_set_persona_gid_np)(const posix_spawnattr_t* __restrict, uid_t) = nullptr;

    bool HasScreenCapture() const {
        return CARenderServerRenderDisplay != nullptr;
    }

    bool HasHidInjection() const {
        return IOHIDEventSystemClientCreate != nullptr &&
               IOHIDEventSystemClientDispatchEvent != nullptr &&
               IOHIDEventCreateDigitizerEvent != nullptr &&
               IOHIDEventCreateDigitizerFingerEvent != nullptr &&
               IOHIDEventCreateKeyboardEvent != nullptr &&
               IOHIDEventSetIntegerValue != nullptr &&
               IOHIDEventSetFloatValue != nullptr &&
               IOHIDEventSetSenderID != nullptr &&
               IOHIDEventAppendEvent != nullptr;
    }

    bool HasPersonaSpawn() const {
        return posix_spawnattr_set_persona_np != nullptr &&
               posix_spawnattr_set_persona_uid_np != nullptr &&
               posix_spawnattr_set_persona_gid_np != nullptr;
    }
};

const SpiSymbols& LoadSpi();
bool ApplyJetsamImmunity(pid_t pid);
bool SpawnRootDaemonProcess(
    const char* executablePath,
    bool forceReplace,
    int screenWidthPx,
    int screenHeightPx,
    pid_t* outPid,
    int* outErrno);

} // namespace autoagent::ios
