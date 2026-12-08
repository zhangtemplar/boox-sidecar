import Foundation
import CoreVideo
import CoreMedia

@main struct VideoTests {
    static func expect(_ condition: Bool, _ message: String) {
        if !condition { fatalError(message) }
    }
    static func frame(_ id: UInt64, sync: Bool) -> EncodedVideoFrame {
        EncodedVideoFrame(sequence: id, timestamp: id * 16667, sync: sync,
                          configuration: Data("{}".utf8), nal: Data([0, 0, 0, 1, sync ? 0x65 : 0x41]))
    }
    static func main() throws {
        let max = DeviceProfile.noteMax.geometry(portrait: false)
        expect(max.width == 1600 && max.height == 1200 && max.pixelWidth == 3200 && max.pixelHeight == 2400, "Native landscape geometry")
        let portrait = DeviceProfile.noteMax.geometry(portrait: true)
        expect(portrait.pixelWidth == 2400 && portrait.pixelHeight == 3200, "Native portrait geometry")
        expect(DeviceProfile.noteAir4C.geometry(portrait: true).width == 620, "Preserve Air4 C portrait UI scale")
        expect(VideoWire.annexB(Data([0, 0, 0, 2, 0x65, 0x88, 0, 0, 0, 1, 0x06])) == Data([0, 0, 0, 1, 0x65, 0x88, 0, 0, 0, 1, 0x06]), "Multiple NAL conversion")
        for malformed in [Data(), Data([0]), Data([0, 0, 0, 0]), Data([0, 0, 0, 9, 1]), Data([255, 255, 255, 255])] {
            expect(VideoWire.annexB(malformed) == nil, "Reject malformed/truncated NAL lengths")
        }
        let wire = frame(1, sync: true).packets
        expect(wire[4] == 1 && wire[11] == 2, "Configuration must precede sync access unit")
        var sent: [Data] = [], completions: [(Bool) -> Void] = []
        var requests = 0, closes = 0
        let subscriber = VideoSubscriber(send: { sent.append($0); completions.append($1) }, requestSync: { requests += 1 }, close: { closes += 1 })
        subscriber.offer(frame(1, sync: false))
        expect(sent.isEmpty, "New clients must await sync frame")
        subscriber.offer(frame(1, sync: true)); subscriber.offer(frame(2, sync: false)); subscriber.offer(frame(3, sync: false))
        subscriber.offer(frame(4, sync: false)); subscriber.heartbeat()
        expect(sent.count == 1 && requests == 1, "Slow clients bound pending work and request recovery")
        completions.removeFirst()(true)
        expect(sent.count == 1, "Never send predicted frames after losing a reference")
        subscriber.offer(frame(5, sync: true))
        expect(sent.count == 2, "Recover from next sync frame")
        completions.removeFirst()(false); subscriber.stop()
        expect(closes == 1, "Close failed stream once")
        var delayed: [Data] = [], finish: [(Bool) -> Void] = []
        let recovery = VideoSubscriber(send: { delayed.append($0); finish.append($1) }, requestSync: {}, close: {})
        recovery.offer(frame(1, sync: true)); recovery.offer(frame(2, sync: false)); recovery.offer(frame(3, sync: false))
        recovery.offer(frame(4, sync: true)); recovery.offer(frame(5, sync: false))
        finish.removeFirst()(true)
        expect(delayed.count == 2, "Queued sync frame may be delivered despite subsequent lost frames")
        recovery.offer(frame(6, sync: false)); finish.removeFirst()(true)
        expect(delayed.count == 2, "A lost frame after queued sync still requires another sync")
        recovery.offer(frame(7, sync: true)); finish.removeFirst()(true); recovery.offer(frame(8, sync: false))
        expect(delayed.count == 4, "Reference chain resumes only after complete recovery")
        recovery.stop()
        let broadcast = VideoBroadcast()
        for _ in 0..<2 { expect(broadcast.subscribe(send: { _, done in done(true) }, close: {}) != nil, "Accept bounded subscriptions") }
        expect(broadcast.subscribe(send: { _, done in done(true) }, close: {}) == nil, "Reject excess subscriptions")
        broadcast.close()
        print("PASS: device geometry, binary framing, bounded sends, reference recovery and subscription limits")
        if CommandLine.arguments.contains("--hardware") { try hardware() }
    }
    static func hardware() throws {
        for codec in ["h264", "hevc"] {
            for (width, height) in [(3200, 2400), (2400, 3200)] {
                let encoder = try VideoEncoder(codec: codec, width: width, height: height, grayscale: true, bitrate: 20_000_000, captureSession: "test-session")
                let ready = DispatchSemaphore(value: 0)
                let lock = NSLock()
                var packets: Data?, error: String?
                encoder.onError = { message in lock.lock(); error = message; lock.unlock(); ready.signal() }
                let id = encoder.broadcast.subscribe(send: { data, done in
                    if data.count > 5 && data[4] == 1 { lock.lock(); packets = data; lock.unlock(); ready.signal() }
                    done(true)
                }, close: {})!
                var buffer: CVPixelBuffer?
                let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
                expect(CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attributes, &buffer) == kCVReturnSuccess, "Synthetic buffer allocation")
                let source = buffer!
                CVPixelBufferLockBaseAddress(source, [])
                let stride = CVPixelBufferGetBytesPerRow(source)
                for y in 0..<height {
                    let row = CVPixelBufferGetBaseAddress(source)!.advanced(by: y * stride).assumingMemoryBound(to: UInt32.self)
                    for x in 0..<width { row[x] = x < width / 2 ? 0xffff0000 : 0xff00ff00 }
                }
                CVPixelBufferUnlockBaseAddress(source, [])
                encoder.submit(RawVideoFrame(buffer: source, timestamp: CMTime(value: 1, timescale: 60)))
                expect(ready.wait(timeout: .now() + 10) == .success, "Native hardware encoder must produce initial sync frame")
                lock.lock(); let result = packets; let failure = error; lock.unlock()
                expect(failure == nil && result != nil, "Hardware grayscale conversion/encode failed: \(failure ?? "no output")")
                let bytes = result!
                let length = bytes.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
                let json = try JSONSerialization.jsonObject(with: bytes[5..<4 + length]) as! [String: Any]
                expect(json["width"] as? Int == width && json["height"] as? Int == height && json["codec"] as? String == codec, "Native codec configuration")
                expect(bytes[4 + length + 4] == 2, "Configuration and sync frame must be delivered atomically")
                encoder.broadcast.unsubscribe(id); encoder.stop()
                print("PASS: \(codec) native \(width)x\(height) GPU grayscale conversion and hardware encoding")
            }
        }
    }
}
