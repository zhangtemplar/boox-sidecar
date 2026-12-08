#!/usr/bin/env swift
// Synthetic hardware encoder check. Does not capture a screen or store video.
import Foundation
import VideoToolbox
import CoreVideo

final class EncoderOutput {
    private let condition = NSCondition()
    private var completed = 0
    private var encoded = 0
    private var bytes = 0
    private var errors: [Int32] = []

    func record(_ status: OSStatus, _ sample: CMSampleBuffer?) {
        condition.lock()
        defer { condition.unlock() }
        completed += 1
        if status == noErr, let sample {
            encoded += 1
            bytes += CMSampleBufferGetTotalSampleSize(sample)
        } else { errors.append(status) }
        condition.broadcast()
    }

    func result(expected: Int) -> [String: Any] {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(5)
        while completed < expected, condition.wait(until: deadline) { }
        return ["callbacks": completed, "encoded_frames": encoded,
                "compressed_bytes": bytes, "callback_errors": errors]
    }
}

func probe(codec: CMVideoCodecType, name: String, width: Int32, height: Int32) -> [String: Any] {
    let output = EncoderOutput()
    var session: VTCompressionSession?
    let spec = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary
    let attributes = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                      kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
    let created = VTCompressionSessionCreate(
        allocator: kCFAllocatorDefault, width: width, height: height, codecType: codec,
        encoderSpecification: spec, imageBufferAttributes: attributes,
        compressedDataAllocator: nil, outputCallback: { ref, _, status, _, sample in
            guard let ref else { return }
            Unmanaged<EncoderOutput>.fromOpaque(ref).takeUnretainedValue().record(status, sample)
        }, refcon: Unmanaged.passUnretained(output).toOpaque(), compressionSessionOut: &session)
    var report: [String: Any] = ["codec": name, "width": width, "height": height,
                                "create_status": created, "requested_fps": 60]
    guard created == noErr, let session else { return report }
    defer { VTCompressionSessionInvalidate(session) }

    let properties: [(CFString, CFTypeRef)] = [
        (kVTCompressionPropertyKey_RealTime, kCFBooleanTrue),
        (kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse),
        (kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: 60)),
        (kVTCompressionPropertyKey_AverageBitRate, NSNumber(value: 20_000_000)),
        (kVTCompressionPropertyKey_MaxFrameDelayCount, NSNumber(value: 1)),
        (kVTCompressionPropertyKey_ProfileLevel,
         codec == kCMVideoCodecType_H264 ? kVTProfileLevel_H264_High_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel)
    ]
    var settings: [String: Int32] = [:]
    for (key, value) in properties {
        settings[key as String] = VTSessionSetProperty(session, key: key, value: value)
    }
    report["setting_statuses"] = settings
    report["prepare_status"] = VTCompressionSessionPrepareToEncodeFrames(session)
    var hardware: Unmanaged<CFTypeRef>?
    report["hardware_property_status"] = VTSessionCopyProperty(
        session, key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
        allocator: kCFAllocatorDefault, valueOut: &hardware)
    report["hardware_accelerated"] = (hardware?.takeRetainedValue() as? NSNumber)?.boolValue ?? false
    guard let pool = VTCompressionSessionGetPixelBufferPool(session) else {
        report["error"] = "Encoder did not provide a pixel buffer pool."
        return report
    }

    var submitted = 0
    var submissionErrors: [Int32] = []
    for index in 0..<8 {
        var buffer: CVPixelBuffer?
        let allocated = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer)
        guard allocated == kCVReturnSuccess, let buffer else {
            submissionErrors.append(allocated)
            break
        }
        guard CVPixelBufferGetPlaneCount(buffer) == 2,
              CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
              CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else {
            report["error"] = "Encoder pool did not provide a lockable NV12 buffer."
            break
        }
        guard let y = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
              let uv = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else {
            CVPixelBufferUnlockBaseAddress(buffer, [])
            report["error"] = "Encoder pool did not provide accessible NV12 planes."
            break
        }
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        memset(y, 16, yStride * CVPixelBufferGetHeightOfPlane(buffer, 0))
        memset(uv, 128, CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) * CVPixelBufferGetHeightOfPlane(buffer, 1))
        // A moving white rectangle provides genuine changes in otherwise gray frames.
        for row in 0..<64 { memset(y.advanced(by: row * yStride + index * 64), 235, 64) }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        let status = VTCompressionSessionEncodeFrame(
            session, imageBuffer: buffer,
            presentationTimeStamp: CMTime(value: Int64(index), timescale: 60),
            duration: CMTime(value: 1, timescale: 60), frameProperties: nil,
            sourceFrameRefcon: nil, infoFlagsOut: nil)
        if status == noErr { submitted += 1 } else { submissionErrors.append(status) }
    }
    report["submitted_frames"] = submitted
    report["submission_errors"] = submissionErrors
    report["complete_status"] = VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
    report.merge(output.result(expected: submitted)) { _, latest in latest }
    return report
}

let reports = [(kCMVideoCodecType_H264, "H.264"), (kCMVideoCodecType_HEVC, "HEVC")].flatMap { codec, name in
    [(Int32(3200), Int32(2400)), (Int32(2400), Int32(3200))].map { width, height in
        probe(codec: codec, name: name, width: width, height: height)
    }
}
let report: [String: Any] = [
    "scope": "Eight synthetic grayscale frames per case; verifies hardware encoding, not sustained 60 FPS or tablet decoding.",
    "results": reports
]
let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
print(String(decoding: data, as: UTF8.self))
