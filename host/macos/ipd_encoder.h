// H.264 encoder settings shared by the host (src/platform/macos_shim.m) and the tools here
// (stream_sample.m, ltr_check.m), so the tools measure the stream the host really sends.
#pragma once
#import <Foundation/Foundation.h>
#import <VideoToolbox/VideoToolbox.h>

static inline BOOL ipdSetProp(VTCompressionSessionRef s, CFStringRef key, CFTypeRef value) {
    OSStatus st = VTSessionSetProperty(s, key, value);
    if (st != noErr) fprintf(stderr, "VideoToolbox: property %s rejected (%d)\n", [(__bridge NSString *)key UTF8String], (int)st);
    return st == noErr;
}

static inline void ipdSetBitrate(VTCompressionSessionRef e, uint32_t kbps) {
    ipdSetProp(e, kVTCompressionPropertyKey_AverageBitRate, (__bridge CFTypeRef)@(kbps * 1000));
    ipdSetProp(e, kVTCompressionPropertyKey_DataRateLimits, (__bridge CFTypeRef)@[@(kbps * 1000 / 8 * 3 / 2), @1]);
}

static inline BOOL ipdConfigureEncoder(VTCompressionSessionRef e, uint32_t fps, uint32_t kbps, BOOL lowLatency) {
    ipdSetProp(e, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
    ipdSetProp(e, kVTCompressionPropertyKey_ProfileLevel,
            lowLatency ? kVTProfileLevel_H264_ConstrainedHigh_AutoLevel : kVTProfileLevel_H264_High_AutoLevel);
    ipdSetProp(e, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
    ipdSetProp(e, kVTCompressionPropertyKey_MaxKeyFrameInterval, (__bridge CFTypeRef)@(fps * 60));
    ipdSetProp(e, kVTCompressionPropertyKey_ExpectedFrameRate, (__bridge CFTypeRef)@(fps));
    ipdSetBitrate(e, kbps);
    if (!lowLatency) {
        ipdSetProp(e, kVTCompressionPropertyKey_MaxFrameDelayCount, (__bridge CFTypeRef)@0);
        return NO;
    }
    if (@available(macOS 12.0, *)) {
        return VTSessionSetProperty(e, kVTCompressionPropertyKey_EnableLTR, kCFBooleanTrue) == noErr;
    }
    return NO;
}
