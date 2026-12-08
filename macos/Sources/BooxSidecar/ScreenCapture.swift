import AppKit
import ScreenCaptureKit
import CoreImage

struct CapturedFrame {
    let jpeg: Data
    let width: Int
    let height: Int
    var encodingMilliseconds: Double = 0
}

final class CapturedFrameHandoff {
    private let lock = NSLock()
    private var latest: CapturedFrame?
    private var scheduled = false
    func offer(_ frame: CapturedFrame) -> Bool {
        lock.lock(); defer { lock.unlock() }
        latest = frame
        let submit = !scheduled
        scheduled = true
        return submit
    }
    func take() -> CapturedFrame? {
        lock.lock(); defer { lock.unlock() }
        let value = latest; latest = nil; scheduled = false
        return value
    }
}

final class ScreenCapture: NSObject, SCStreamOutput, SCStreamDelegate {
    private var stream: SCStream?
    private let queue = DispatchQueue(label: "boox.capture", qos: .userInitiated)
    private let jpegQueue = DispatchQueue(label: "boox.jpeg", qos: .userInitiated)
    private let lock = NSLock()
    private let context = CIContext(options: [.cacheIntermediates: false])
    private var maxWidth = 1600
    private var grayscale = true
    private var jpegQuality = 0.70
    private var jpegFPS = 60
    private var active = false, jpegScheduled = false
    private var lastRaw: RawVideoFrame?
    private var jpegRequestedAt: TimeInterval = 0, lastJPEGAt: TimeInterval = 0
    private var lastJPEGTimestamp = CMTime.invalid
    private var encoders: [String: VideoEncoder] = [:]
    private var size = (width: 0, height: 0)
    var dimensions: (width: Int, height: Int) { lock.lock(); defer { lock.unlock() }; return size }
    var videoFrames: UInt64 { lock.lock(); defer { lock.unlock() }; return encoders.values.reduce(0) { $0 + $1.broadcast.encodedFrames } }
    var onFrame: ((CapturedFrame) -> Void)?
    var onError: ((String) -> Void)?
    var onVideoError: ((String) -> Void)?

    func start(displayID: CGDirectDisplayID, fps: Int, maxWidth: Int, grayscale: Bool, jpegQuality: Double = 0.70) async throws {
        self.maxWidth = maxWidth
        self.grayscale = grayscale
        self.jpegQuality = jpegQuality
        jpegFPS = fps
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw NSError(domain: "BooxSidecar", code: 1, userInfo: [NSLocalizedDescriptionKey: "Selected display is no longer connected."])
        }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        // SCDisplay dimensions may be logical points on a HiDPI desktop.
        // Respect the underlying mode so the full 2480×1860 option is available.
        let mode = CGDisplayCopyDisplayMode(displayID)
        let pixelWidth = mode?.pixelWidth ?? display.width
        let pixelHeight = mode?.pixelHeight ?? display.height
        let scale = min(1.0, Double(maxWidth) / Double(pixelWidth))
        config.width = max(2, Int(Double(pixelWidth) * scale) & ~1)
        config.height = max(2, Int(Double(pixelHeight) * scale) & ~1)
        config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        config.queueDepth = 3
        config.showsCursor = true
        config.capturesAudio = false
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.colorSpaceName = CGColorSpace.itur_709
        lock.withLock { size = (config.width, config.height); active = true }
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        self.stream = stream
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await stream.startCapture()
    }

    func stop() async {
        let previous = lock.withLock { () -> [VideoEncoder] in
            active = false; lastRaw = nil; let result = Array(encoders.values); encoders.removeAll(); return result
        }
        previous.forEach { $0.stop() }
        if let stream { try? await stream.stopCapture() }
        stream = nil
    }

    func video(codec: String, bitrate: Int, captureSession: String) throws -> VideoBroadcast {
        lock.lock(); let existing = encoders[codec]; let current = active; let dimensions = size; let raw = lastRaw; lock.unlock()
        if let existing, !existing.isStopped { return existing.broadcast }
        guard current else { throw NSError(domain: "BOOXSidecar.Video", code: 1, userInfo: [NSLocalizedDescriptionKey: "Capture is not active."]) }
        let encoder = try VideoEncoder(codec: codec, width: dimensions.width, height: dimensions.height,
            grayscale: grayscale, bitrate: bitrate, captureSession: captureSession)
        encoder.onError = { [weak self] text in self?.onVideoError?(text) }
        lock.lock(); encoders[codec] = encoder; lock.unlock()
        if let raw { encoder.submit(raw) }
        return encoder.broadcast
    }

    func requestJPEG() {
        lock.lock(); jpegRequestedAt = ProcessInfo.processInfo.systemUptime; lock.unlock()
        scheduleJPEG()
    }

    func updateJPEG(fps: Int, quality: Double) {
        lock.lock(); jpegFPS = fps; jpegQuality = quality; lock.unlock()
    }
    func updateVideoBitrate(_ bitrate: Int) {
        lock.lock(); let targets = Array(encoders.values); lock.unlock()
        targets.forEach { $0.updateBitrate(bitrate) }
    }

    private func scheduleJPEG() {
        lock.lock()
        guard active, !jpegScheduled, let raw = lastRaw,
              ProcessInfo.processInfo.systemUptime - jpegRequestedAt < 1,
              CMTimeCompare(raw.timestamp, lastJPEGTimestamp) != 0 else { lock.unlock(); return }
        jpegScheduled = true
        let delay = max(0, 1 / Double(jpegFPS) - (ProcessInfo.processInfo.systemUptime - lastJPEGAt))
        lock.unlock()
        jpegQueue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.encodeJPEG() }
    }

    private func encodeJPEG() {
        lock.lock()
        guard active, let raw = lastRaw else { jpegScheduled = false; lock.unlock(); return }
        lastJPEGTimestamp = raw.timestamp; lastJPEGAt = ProcessInfo.processInfo.systemUptime
        let quality = jpegQuality
        lock.unlock()
        autoreleasepool {
            let start = CFAbsoluteTimeGetCurrent()
            var image = CIImage(cvPixelBuffer: raw.buffer)
            if grayscale { image = image.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0]) }
            if let jpeg = context.jpegRepresentation(of: image, colorSpace: CGColorSpaceCreateDeviceRGB(),
                options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: quality]) {
                lock.lock(); let current = active; lock.unlock()
                if current { onFrame?(CapturedFrame(jpeg: jpeg, width: Int(image.extent.width), height: Int(image.extent.height),
                    encodingMilliseconds: (CFAbsoluteTimeGetCurrent() - start) * 1000)) }
            }
        }
        lock.lock(); jpegScheduled = false; lock.unlock()
        scheduleJPEG()
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) { onError?(error.localizedDescription) }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let status = attachments.first?[.status] as? Int, status == SCFrameStatus.complete.rawValue,
              let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let raw = RawVideoFrame(buffer: buffer, timestamp: CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        lock.lock()
        guard active else { lock.unlock(); return }
        lastRaw = raw; let targets = Array(encoders.values); lock.unlock()
        targets.forEach { $0.submit(raw) }
        scheduleJPEG()
    }
}
