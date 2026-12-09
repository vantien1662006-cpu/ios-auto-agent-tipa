#import "ios/ScreenCapture.hpp"
#import "ios/SpiDynamic.hpp"

#import <CoreGraphics/CoreGraphics.h>
#import <IOSurface/IOSurfaceRef.h>
#import <ImageIO/ImageIO.h>
#import <objc/runtime.h>

#include <algorithm>
#include <cmath>

@protocol AutoAgentCADisplayProto <NSObject>
+ (id)mainDisplay;
- (CGRect)bounds;
@end

namespace autoagent::ios {

ScreenCapturerEngine& ScreenCapturerEngine::Instance() {
    static ScreenCapturerEngine inst;
    return inst;
}

ScreenCapturerEngine::~ScreenCapturerEngine() {
    Shutdown();
}

void ScreenCapturerEngine::SetHintDimensions(int widthPx, int heightPx) {
    std::lock_guard<std::mutex> lk(mutex_);
    if (widthPx >= 320 && heightPx >= 480) {
        int w = widthPx;
        int h = heightPx;
        if (w > h) std::swap(w, h);
        widthPx_ = w;
        heightPx_ = h;
    }
}

bool ScreenCapturerEngine::Initialize(std::string& outError) {
    std::lock_guard<std::mutex> lk(mutex_);
    if (initialized_ && surface_ != nullptr) {
        return true;
    }

    const SpiSymbols& spi = LoadSpi();
    if (!spi.HasScreenCapture()) {
        outError = "Thiếu symbol CARenderServerRenderDisplay trong QuartzCore";
        return false;
    }

    // Query QuartzCore CADisplay directly (safe inside headless CLI daemon without UIApplicationMain!)
    Class caDisplayCls = NSClassFromString(@"CADisplay");
    if (caDisplayCls != Nil && [caDisplayCls respondsToSelector:@selector(mainDisplay)]) {
        id<AutoAgentCADisplayProto> disp = [(id)caDisplayCls mainDisplay];
        if (disp != nil && [disp respondsToSelector:@selector(bounds)]) {
            CGRect b = [disp bounds];
            if (b.size.width >= 320.0 && b.size.height >= 480.0) {
                int w = static_cast<int>(std::lround(b.size.width));
                int h = static_cast<int>(std::lround(b.size.height));
                if (w > h) std::swap(w, h);
                widthPx_ = w;
                heightPx_ = h;
            }
        }
    }

    if (widthPx_ < 320 || heightPx_ < 480) {
        widthPx_ = 1170;
        heightPx_ = 2532;
    }

    constexpr int kBytesPerElement = 4;
    constexpr unsigned int kPixelFormatBGRA = 0x42475241U; // 'BGRA'
    bytesPerRow_ = IOSurfaceAlignProperty(kIOSurfaceBytesPerRow, static_cast<size_t>(widthPx_ * kBytesPerElement));
    size_t allocSize = bytesPerRow_ * static_cast<size_t>(heightPx_);

    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CFPropertyListRef csPlist = cs ? CGColorSpaceCopyPropertyList(cs) : nullptr;
    if (cs) CGColorSpaceRelease(cs);

    NSMutableDictionary* props = [@{
        (__bridge NSString*)kIOSurfaceWidth : @(widthPx_),
        (__bridge NSString*)kIOSurfaceHeight : @(heightPx_),
        (__bridge NSString*)kIOSurfaceBytesPerElement : @(kBytesPerElement),
        (__bridge NSString*)kIOSurfaceBytesPerRow : @(bytesPerRow_),
        (__bridge NSString*)kIOSurfaceAllocSize : @(allocSize),
        (__bridge NSString*)kIOSurfacePixelFormat : @(kPixelFormatBGRA),
    } mutableCopy];

    if (csPlist != nullptr) {
        props[@"IOSurfaceColorSpace"] = CFBridgingRelease(csPlist);
    }

    surface_ = IOSurfaceCreate((__bridge CFDictionaryRef)props);
    if (surface_ == nullptr) {
        outError = "IOSurfaceCreate thất bại (kiểm tra entitlement IOSurface / no-container)";
        return false;
    }

    initialized_ = true;
    return true;
}

void ScreenCapturerEngine::Shutdown() {
    std::lock_guard<std::mutex> lk(mutex_);
    if (surface_ != nullptr) {
        CFRelease(surface_);
        surface_ = nullptr;
    }
    initialized_ = false;
}

bool ScreenCapturerEngine::CaptureJpegFrame(
    double scale,
    double jpegQuality,
    ScreenFrame& outFrame,
    std::string& outError) {
    @autoreleasepool {
        if (!Initialize(outError)) {
            return false;
        }

        std::lock_guard<std::mutex> lk(mutex_);
        const SpiSymbols& spi = LoadSpi();

        spi.CARenderServerRenderDisplay(0, CFSTR("LCD"), surface_, 0, 0);

        uint32_t seed = 0;
        kern_return_t lockRc = IOSurfaceLock(surface_, kIOSurfaceLockReadOnly, &seed);
        if (lockRc != KERN_SUCCESS) {
            outError = "IOSurfaceLock thất bại: " + std::to_string(lockRc);
            return false;
        }

        void* baseAddr = IOSurfaceGetBaseAddress(surface_);
        if (baseAddr == nullptr) {
            IOSurfaceUnlock(surface_, kIOSurfaceLockReadOnly, &seed);
            outError = "IOSurfaceGetBaseAddress trả về null";
            return false;
        }

        CGColorSpaceRef colorSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGBitmapInfo bitmapInfo = static_cast<CGBitmapInfo>(kCGBitmapByteOrder32Little) |
                                  static_cast<CGBitmapInfo>(kCGImageAlphaPremultipliedFirst);

        CGContextRef srcCtx = CGBitmapContextCreate(
            baseAddr,
            static_cast<size_t>(widthPx_),
            static_cast<size_t>(heightPx_),
            8,
            bytesPerRow_,
            colorSpace,
            bitmapInfo);

        CGImageRef fullImage = srcCtx ? CGBitmapContextCreateImage(srcCtx) : nullptr;
        if (srcCtx) CGContextRelease(srcCtx);

        double clampedScale = std::clamp(scale, 0.25, 1.0);
        int dstW = std::max(160, static_cast<int>(std::lround(widthPx_ * clampedScale)));
        int dstH = std::max(240, static_cast<int>(std::lround(heightPx_ * clampedScale)));

        CGImageRef targetImage = nullptr;
        if (fullImage != nullptr) {
            if (dstW == widthPx_ && dstH == heightPx_) {
                targetImage = CGImageCreateCopy(fullImage);
            } else {
                size_t dstRowBytes = static_cast<size_t>(dstW) * 4;
                CGContextRef dstCtx = CGBitmapContextCreate(
                    nullptr,
                    static_cast<size_t>(dstW),
                    static_cast<size_t>(dstH),
                    8,
                    dstRowBytes,
                    colorSpace,
                    bitmapInfo);
                if (dstCtx != nullptr) {
                    CGContextSetInterpolationQuality(dstCtx, kCGInterpolationMedium);
                    CGContextDrawImage(dstCtx, CGRectMake(0, 0, dstW, dstH), fullImage);
                    targetImage = CGBitmapContextCreateImage(dstCtx);
                    CGContextRelease(dstCtx);
                }
            }
            CGImageRelease(fullImage);
        }

        IOSurfaceUnlock(surface_, kIOSurfaceLockReadOnly, &seed);
        if (colorSpace) CGColorSpaceRelease(colorSpace);

        if (targetImage == nullptr) {
            outError = "Không thể tạo CGImage từ framebuffer LCD";
            return false;
        }

        NSMutableData* jpegMut = [NSMutableData dataWithCapacity:128 * 1024];
        CGImageDestinationRef dest = CGImageDestinationCreateWithData(
            (__bridge CFMutableDataRef)jpegMut,
            CFSTR("public.jpeg"),
            1,
            nullptr);

        if (dest == nullptr) {
            CGImageRelease(targetImage);
            outError = "CGImageDestinationCreateWithData (public.jpeg) thất bại";
            return false;
        }

        double q = std::clamp(jpegQuality, 0.30, 0.95);
        NSDictionary* opts = @{
            (__bridge NSString*)kCGImageDestinationLossyCompressionQuality : @(q)
        };
        CGImageDestinationAddImage(dest, targetImage, (__bridge CFDictionaryRef)opts);
        bool encodedOk = CGImageDestinationFinalize(dest);

        CFRelease(dest);
        CGImageRelease(targetImage);

        if (!encodedOk || jpegMut.length == 0) {
            outError = "Mã hóa JPEG màn hình thất bại";
            return false;
        }

        NSString* b64 = [jpegMut base64EncodedStringWithOptions:0];
        outFrame.physicalWidthPx = widthPx_;
        outFrame.physicalHeightPx = heightPx_;
        outFrame.encodedWidthPx = dstW;
        outFrame.encodedHeightPx = dstH;
        outFrame.jpegData = [jpegMut copy];
        outFrame.base64Jpeg = b64 ? std::string([b64 UTF8String]) : "";
        return !outFrame.base64Jpeg.empty();
    }
}

} // namespace autoagent::ios
