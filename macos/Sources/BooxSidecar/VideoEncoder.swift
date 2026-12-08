import Foundation
import CoreImage
import VideoToolbox

struct RawVideoFrame {
    let buffer: CVPixelBuffer
    let timestamp: CMTime
}

/// Hardware encoding with a latest-frame mailbox and at most three submissions.
final class VideoEncoder {
    let broadcast = VideoBroadcast()
    private let queue = DispatchQueue(label: "boox.video.encode", qos: .userInitiated)
    private let lock = NSLock()
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace = CGColorSpace(name: CGColorSpace.itur_709)!
    private var session: VTCompressionSession?
    private var latest: RawVideoFrame?, last: RawVideoFrame?
    private var scheduled = false, stopped = false, forceSync = false
    private var inFlight: [UInt64: Date] = [:]
    private var sequence: UInt64 = 0
    private var encodedSequence: UInt64 = 0
    private var lastTimestamp: UInt64 = 0
    private var watchdog: DispatchSourceTimer?
    private let codec: String, captureSession: String
    private let width: Int, height: Int, grayscale: Bool
    var onError: ((String) -> Void)?
    var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }

    init(codec: String, width: Int, height: Int, grayscale: Bool, bitrate: Int, captureSession: String) throws {
        guard ["h264", "hevc"].contains(codec), width > 0, height > 0,
              width <= 8192, height <= 8192, width % 2 == 0, height % 2 == 0,
              width * height <= 8_000_000 else { throw Self.failure("Unsupported video dimensions or codec.") }
        self.codec = codec; self.width = width; self.height = height
        self.grayscale = grayscale; self.captureSession = captureSession
        let attributes = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                          kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        var specification: [CFString: Any] = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true]
        if codec == "h264" { specification[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true }
        func create() -> OSStatus {
            VTCompressionSessionCreate(allocator: kCFAllocatorDefault, width: Int32(width), height: Int32(height),
                codecType: codec == "h264" ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC,
                encoderSpecification: specification as CFDictionary, imageBufferAttributes: attributes,
                compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &session)
        }
        var status = create()
        if status != noErr, codec == "h264" {
            specification.removeValue(forKey: kVTVideoEncoderSpecification_EnableLowLatencyRateControl)
            status = create()
        }
        guard status == noErr, let session else { throw Self.failure("Hardware \(codec) encoder unavailable (\(status)).") }
        let settings: [(CFString, CFTypeRef)] = [
            (kVTCompressionPropertyKey_RealTime, kCFBooleanTrue),
            (kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse),
            (kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: 60)),
            (kVTCompressionPropertyKey_AverageBitRate, NSNumber(value: bitrate)),
            (kVTCompressionPropertyKey_MaxKeyFrameInterval, NSNumber(value: 60)),
            (kVTCompressionPropertyKey_ProfileLevel, codec == "h264" ? kVTProfileLevel_H264_Main_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel),
            (kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2),
            (kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2),
            (kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        ]
        for (key, value) in settings {
            status = VTSessionSetProperty(session, key: key, value: value)
            if status != noErr, key == kVTCompressionPropertyKey_AllowFrameReordering || key == kVTCompressionPropertyKey_ProfileLevel {
                VTCompressionSessionInvalidate(session)
                throw Self.failure("Required video setting \(key) unavailable (\(status)).")
            }
        }
        status = VTCompressionSessionPrepareToEncodeFrames(session)
        guard status == noErr else { VTCompressionSessionInvalidate(session); throw Self.failure("Hardware encoder preparation failed (\(status)).") }
        broadcast.requestSync = { [weak self] in self?.requestSync() }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            guard let self, let oldest = self.inFlight.values.min(), Date().timeIntervalSince(oldest) > 5 else { return }
            self.fail("Hardware video encoder stopped producing frames.")
        }
        timer.resume(); watchdog = timer
    }
    deinit { watchdog?.cancel(); if let session { VTCompressionSessionInvalidate(session) } }
    private static func failure(_ text: String) -> NSError {
        NSError(domain: "BOOXSidecar.Video", code: 1, userInfo: [NSLocalizedDescriptionKey: text])
    }
    func submit(_ frame: RawVideoFrame) {
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        last = frame
        if broadcast.hasSubscribers { latest = frame }
        lock.unlock()
        schedule()
    }
    private func requestSync() {
        lock.lock(); forceSync = true; if latest == nil { latest = last }; lock.unlock()
        schedule()
    }
    private func schedule() {
        lock.lock()
        guard !stopped, !scheduled, latest != nil else { lock.unlock(); return }
        scheduled = true
        lock.unlock()
        queue.async { [weak self] in self?.encodeLatest() }
    }
    private func encodeLatest() {
        lock.lock(); scheduled = false
        guard !stopped, inFlight.count < 3, let raw = latest, let session else { lock.unlock(); return }
        latest = nil; let sync = forceSync; forceSync = false; lock.unlock()
        guard broadcast.hasSubscribers, let pool = VTCompressionSessionGetPixelBufferPool(session) else { return }
        autoreleasepool {
            var output: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &output) == kCVReturnSuccess,
                  let output else { fail("Could not allocate a video buffer."); return }
            var image = CIImage(cvPixelBuffer: raw.buffer)
            if grayscale { image = image.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0]) }
            context.render(image, to: output, bounds: CGRect(x: 0, y: 0, width: width, height: height), colorSpace: colorSpace)
            CVBufferSetAttachment(output, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(output, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(output, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
            let seconds = CMTimeGetSeconds(raw.timestamp)
            let clock = seconds.isFinite && seconds >= 0 ? seconds : ProcessInfo.processInfo.systemUptime
            let timestamp = max(UInt64(clock * 1_000_000), lastTimestamp + 1)
            lastTimestamp = timestamp; sequence += 1
            let id = sequence
            inFlight[id] = Date()
            let properties = sync ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
            let result = VTCompressionSessionEncodeFrame(session, imageBuffer: output,
                presentationTimeStamp: CMTime(value: Int64(timestamp), timescale: 1_000_000), duration: .invalid,
                frameProperties: properties, infoFlagsOut: nil) { [weak self] status, flags, sample in
                    self?.queue.async { [weak self] in self?.complete(id: id, timestamp: timestamp, status: status, flags: flags, sample: sample) }
                }
            if result != noErr { inFlight.removeValue(forKey: id); fail("Video encoding failed (\(result)).") }
        }
        schedule()
    }
    private func complete(id: UInt64, timestamp: UInt64, status: OSStatus, flags: VTEncodeInfoFlags, sample: CMSampleBuffer?) {
        inFlight.removeValue(forKey: id)
        lock.lock(); let ended = stopped; lock.unlock()
        guard !ended else { return }
        defer { schedule() }
        if status == noErr && flags.contains(.frameDropped) {
            requestSync()
            return
        }
        guard status == noErr, let sample else { fail("Hardware video output failed (\(status))."); return }
        guard let block = CMSampleBufferGetDataBuffer(sample), let format = CMSampleBufferGetFormatDescription(sample) else {
            fail("Missing video output data."); return
        }
        let length = CMBlockBufferGetDataLength(block)
        guard length > 0, length <= VideoWire.maxPacket - 18 else { fail("Video frame exceeds the stream limit."); return }
        var avcc = Data(count: length)
        let copied = avcc.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!) }
        guard copied == kCMBlockBufferNoErr, let nal = VideoWire.annexB(avcc), nal.count <= VideoWire.maxPacket - 18 else {
            fail("Invalid encoded video frame."); return
        }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let sync = attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool != true
        guard let configuration = configuration(format), configuration.count < 65536 else { fail("Missing video codec configuration."); return }
        encodedSequence += 1
        broadcast.publish(EncodedVideoFrame(sequence: encodedSequence, timestamp: timestamp, sync: sync, configuration: configuration, nal: nal))
    }
    private func configuration(_ format: CMFormatDescription) -> Data? {
        var sets: [Data] = []
        for index in 0..<(codec == "h264" ? 2 : 3) {
            var pointer: UnsafePointer<UInt8>?, size = 0
            let result = codec == "h264"
                ? CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: index, parameterSetPointerOut: &pointer,
                    parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                : CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: index, parameterSetPointerOut: &pointer,
                    parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
            guard result == noErr, let pointer, size > 0, size < 16384 else { return nil }
            sets.append(Data([0, 0, 0, 1]) + Data(bytes: pointer, count: size))
        }
        let csd = codec == "h264" ? sets : [sets.reduce(Data(), +)]
        return try? JSONSerialization.data(withJSONObject: ["version": 1, "codec": codec, "width": width, "height": height,
            "capture_session": captureSession, "csd": csd.map { $0.base64EncodedString() }], options: [.sortedKeys])
    }
    private func fail(_ message: String) { onError?(message); stop() }
    func updateBitrate(_ bitrate: Int) {
        queue.async { [weak self] in
            guard let self, let session = self.session else { return }
            _ = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrate))
        }
    }
    func stop() {
        lock.lock(); let first = !stopped; stopped = true; latest = nil; last = nil; lock.unlock()
        guard first else { return }
        broadcast.close()
        queue.async { [weak self] in
            guard let self else { return }
            self.watchdog?.cancel(); self.watchdog = nil
            if let session = self.session { VTCompressionSessionInvalidate(session); self.session = nil }
            self.inFlight.removeAll()
        }
    }
}
