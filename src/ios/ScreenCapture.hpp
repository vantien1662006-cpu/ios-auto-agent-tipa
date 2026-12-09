#pragma once

#import <Foundation/Foundation.h>
#import <IOSurface/IOSurfaceRef.h>
#include <mutex>
#include <string>

namespace autoagent::ios {

struct ScreenFrame {
    int physicalWidthPx = 0;
    int physicalHeightPx = 0;
    int encodedWidthPx = 0;
    int encodedHeightPx = 0;
    NSData* jpegData = nil;
    std::string base64Jpeg;
};

class ScreenCapturerEngine {
public:
    static ScreenCapturerEngine& Instance();

    void SetHintDimensions(int widthPx, int heightPx);
    bool Initialize(std::string& outError);
    void Shutdown();

    int PhysicalWidth() const { return widthPx_; }
    int PhysicalHeight() const { return heightPx_; }

    bool CaptureJpegFrame(double scale, double jpegQuality, ScreenFrame& outFrame, std::string& outError);

private:
    ScreenCapturerEngine() = default;
    ~ScreenCapturerEngine();

    mutable std::mutex mutex_;
    bool initialized_ = false;
    int widthPx_ = 1170;
    int heightPx_ = 2532;
    size_t bytesPerRow_ = 0;
    IOSurfaceRef surface_ = nullptr;
};

} // namespace autoagent::ios
