#import "ios/SpiDynamic.hpp"

#include <dlfcn.h>
#include <errno.h>
#include <mutex>
#include <signal.h>
#include <sys/stat.h>
#include <unistd.h>

extern char** environ;

namespace autoagent::ios {

namespace {

template <typename FnPtr>
void ResolveSym(void* handle, const char* name, FnPtr& outPtr) {
    void* addr = nullptr;
    if (handle != nullptr) {
        addr = dlsym(handle, name);
    }
    if (addr == nullptr) {
        addr = dlsym(RTLD_DEFAULT, name);
    }
    outPtr = reinterpret_cast<FnPtr>(addr);
}

} // namespace

const SpiSymbols& LoadSpi() {
    static SpiSymbols s;
    static std::once_flag once;
    std::call_once(once, []() {
        void* qc = dlopen("/System/Library/Frameworks/QuartzCore.framework/QuartzCore", RTLD_NOW | RTLD_GLOBAL);
        void* iokit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW | RTLD_GLOBAL);
        void* sbs = dlopen("/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices", RTLD_NOW | RTLD_GLOBAL);

        ResolveSym(qc, "CARenderServerRenderDisplay", s.CARenderServerRenderDisplay);
        ResolveSym(qc, "CARenderServerGetDirtyFrameCount", s.CARenderServerGetDirtyFrameCount);

        ResolveSym(iokit, "IOHIDEventSystemClientCreate", s.IOHIDEventSystemClientCreate);
        ResolveSym(iokit, "IOHIDEventSystemClientCreateWithType", s.IOHIDEventSystemClientCreateWithType);
        ResolveSym(iokit, "IOHIDEventSystemClientDispatchEvent", s.IOHIDEventSystemClientDispatchEvent);
        ResolveSym(iokit, "IOHIDEventSystemClientScheduleWithRunLoop", s.IOHIDEventSystemClientScheduleWithRunLoop);
        ResolveSym(iokit, "IOHIDEventSystemClientUnscheduleWithRunLoop", s.IOHIDEventSystemClientUnscheduleWithRunLoop);
        ResolveSym(iokit, "IOHIDEventSystemClientRegisterEventCallback", s.IOHIDEventSystemClientRegisterEventCallback);
        ResolveSym(iokit, "IOHIDEventSystemClientUnregisterEventCallback", s.IOHIDEventSystemClientUnregisterEventCallback);

        ResolveSym(iokit, "IOHIDEventCreateDigitizerEvent", s.IOHIDEventCreateDigitizerEvent);
        ResolveSym(iokit, "IOHIDEventCreateDigitizerFingerEvent", s.IOHIDEventCreateDigitizerFingerEvent);
        ResolveSym(iokit, "IOHIDEventCreateKeyboardEvent", s.IOHIDEventCreateKeyboardEvent);
        ResolveSym(iokit, "IOHIDEventSetIntegerValue", s.IOHIDEventSetIntegerValue);
        ResolveSym(iokit, "IOHIDEventGetIntegerValue", s.IOHIDEventGetIntegerValue);
        ResolveSym(iokit, "IOHIDEventSetFloatValue", s.IOHIDEventSetFloatValue);
        ResolveSym(iokit, "IOHIDEventSetSenderID", s.IOHIDEventSetSenderID);
        ResolveSym(iokit, "IOHIDEventAppendEvent", s.IOHIDEventAppendEvent);
        ResolveSym(iokit, "IOHIDEventGetType", s.IOHIDEventGetType);

        ResolveSym(sbs, "SBSLaunchApplicationWithIdentifier", s.SBSLaunchApplicationWithIdentifier);

        ResolveSym(nullptr, "memorystatus_control", s.memorystatus_control);
        ResolveSym(nullptr, "proc_track_dirty", s.proc_track_dirty);
        ResolveSym(nullptr, "posix_spawnattr_set_persona_np", s.posix_spawnattr_set_persona_np);
        ResolveSym(nullptr, "posix_spawnattr_set_persona_uid_np", s.posix_spawnattr_set_persona_uid_np);
        ResolveSym(nullptr, "posix_spawnattr_set_persona_gid_np", s.posix_spawnattr_set_persona_gid_np);
    });
    return s;
}

bool ApplyJetsamImmunity(pid_t pid) {
    const SpiSymbols& spi = LoadSpi();
    if (!spi.memorystatus_control) {
        return false;
    }

    MemorystatusPriorityProperties props{kJetsamPriorityCritical, 0};
    int rc1 = spi.memorystatus_control(kMemorystatusCmdSetPriorityProperties, pid, 0, &props, sizeof(props));
    int rc2 = spi.memorystatus_control(kMemorystatusCmdSetJetsamHighWaterMark, pid, static_cast<uint32_t>(-1), nullptr, 0);
    int rc3 = spi.memorystatus_control(kMemorystatusCmdSetJetsamTaskLimit, pid, 0x400 /* 1024 MB */, nullptr, 0);
    int rc4 = spi.memorystatus_control(kMemorystatusCmdSetProcessIsManaged, pid, 0, nullptr, 0);
    int rc5 = spi.memorystatus_control(kMemorystatusCmdSetProcessIsFreezable, pid, 0, nullptr, 0);
    (void)rc2;
    (void)rc4;
    if (spi.proc_track_dirty) {
        spi.proc_track_dirty(pid, 0);
    }
    return (rc1 == 0 || rc3 == 0 || rc5 == 0);
}

bool SpawnRootDaemonProcess(
    const char* executablePath,
    bool forceReplace,
    int screenWidthPx,
    int screenHeightPx,
    pid_t* outPid,
    int* outErrno) {
    if (!executablePath) {
        if (outErrno) *outErrno = EINVAL;
        return false;
    }

    struct stat st {};
    if (stat(executablePath, &st) != 0 || !(st.st_mode & S_IFREG)) {
        if (outErrno) *outErrno = ENOENT;
        return false;
    }

    const SpiSymbols& spi = LoadSpi();
    posix_spawnattr_t attr;
    int rc = posix_spawnattr_init(&attr);
    if (rc != 0) {
        if (outErrno) *outErrno = rc;
        return false;
    }

    sigset_t emptyMask;
    sigemptyset(&emptyMask);
    posix_spawnattr_setsigmask(&attr, &emptyMask);
    posix_spawnattr_setpgroup(&attr, 0);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETPGROUP);

    if (spi.HasPersonaSpawn()) {
        spi.posix_spawnattr_set_persona_np(&attr, 99, kPosixSpawnPersonaFlagsOverride);
        spi.posix_spawnattr_set_persona_uid_np(&attr, 0);
        spi.posix_spawnattr_set_persona_gid_np(&attr, 0);
    }

    char wBuf[24];
    char hBuf[24];
    snprintf(wBuf, sizeof(wBuf), "%d", screenWidthPx > 0 ? screenWidthPx : 1170);
    snprintf(hBuf, sizeof(hBuf), "%d", screenHeightPx > 0 ? screenHeightPx : 2532);

    char* argvReplace[] = {
        const_cast<char*>(executablePath),
        const_cast<char*>("--daemon"),
        const_cast<char*>("--replace"),
        const_cast<char*>("--width"),
        wBuf,
        const_cast<char*>("--height"),
        hBuf,
        nullptr
    };

    char* argvNormal[] = {
        const_cast<char*>(executablePath),
        const_cast<char*>("--daemon"),
        const_cast<char*>("--width"),
        wBuf,
        const_cast<char*>("--height"),
        hBuf,
        nullptr
    };

    pid_t pid = 0;
    rc = posix_spawn(&pid, executablePath, nullptr, &attr, forceReplace ? argvReplace : argvNormal, environ);
    posix_spawnattr_destroy(&attr);

    if (rc != 0) {
        if (outErrno) *outErrno = rc;
        return false;
    }

    if (outPid) *outPid = pid;
    if (outErrno) *outErrno = 0;
    return true;
}

} // namespace autoagent::ios
