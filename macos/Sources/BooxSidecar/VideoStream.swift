import Foundation

enum VideoWire {
    static let maxPacket = 8 * 1024 * 1024
    static func append(_ value: UInt64, to data: inout Data) {
        var big = value.bigEndian
        withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
    }
    static func packet(_ payload: Data) -> Data {
        precondition(!payload.isEmpty && payload.count <= maxPacket)
        var length = UInt32(payload.count).bigEndian
        var result = withUnsafeBytes(of: &length) { Data($0) }
        result.append(payload)
        return result
    }
    static let heartbeat = packet(Data([0]))
    static func annexB(_ avcc: Data) -> Data? {
        var result = Data(), offset = 0
        while offset < avcc.count {
            guard avcc.count - offset >= 4 else { return nil }
            let size = avcc[offset..<offset + 4].reduce(0) { ($0 << 8) | Int($1) }
            offset += 4
            guard size > 0, size <= avcc.count - offset else { return nil }
            result.append(contentsOf: [0, 0, 0, 1])
            result.append(avcc[offset..<offset + size])
            offset += size
        }
        return result.isEmpty ? nil : result
    }
}

struct EncodedVideoFrame {
    let sequence: UInt64
    let timestamp: UInt64
    let sync: Bool
    let configuration: Data
    let nal: Data
    var packets: Data {
        var result = sync ? VideoWire.packet(Data([1]) + configuration) : Data()
        var frame = Data([2])
        VideoWire.append(sequence, to: &frame)
        VideoWire.append(timestamp, to: &frame)
        frame.append(sync ? 1 : 0)
        frame.append(nal)
        result.append(VideoWire.packet(frame))
        return result
    }
}

/// At most one send and one pending frame. A lost reference requires a sync frame.
final class VideoSubscriber {
    private let lock = NSLock()
    private var busy = false, stopped = false, needsSync = true
    private var pending: EncodedVideoFrame?
    private var pendingGap = false
    private let send: (Data, @escaping (Bool) -> Void) -> Void
    private let requestSync: () -> Void
    private let closeConnection: () -> Void
    init(send: @escaping (Data, @escaping (Bool) -> Void) -> Void,
         requestSync: @escaping () -> Void, close: @escaping () -> Void) {
        self.send = send; self.requestSync = requestSync; closeConnection = close
    }
    func offer(_ frame: EncodedVideoFrame) {
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        if needsSync && !frame.sync {
            let request = pending?.sync == true && !pendingGap
            if request { pendingGap = true }
            lock.unlock()
            if request { requestSync() }
            return
        }
        if busy {
            let lost = pending != nil && !frame.sync
            if lost { pending = nil; pendingGap = false; needsSync = true }
            else { pending = frame; pendingGap = false; if frame.sync { needsSync = true } }
            lock.unlock()
            if lost { requestSync() }
            return
        }
        busy = true
        if frame.sync { needsSync = false }
        lock.unlock()
        transmit(frame.packets)
    }
    func heartbeat() {
        lock.lock()
        guard !stopped, !busy else { lock.unlock(); return }
        busy = true
        lock.unlock()
        transmit(VideoWire.heartbeat)
    }
    private func transmit(_ data: Data) {
        send(data) { [weak self] success in
            guard let self else { return }
            if !success { self.stop(); return }
            self.lock.lock()
            let next = self.pending
            self.pending = nil
            let deliver = !self.stopped && next != nil && (!self.needsSync || next!.sync)
            if deliver, next!.sync { self.needsSync = self.pendingGap }
            self.pendingGap = false
            self.busy = deliver
            self.lock.unlock()
            if deliver, let next { self.transmit(next.packets) }
        }
    }
    func stop() {
        lock.lock()
        let close = !stopped
        stopped = true; pending = nil
        lock.unlock()
        if close { closeConnection() }
    }
}

final class VideoBroadcast {
    private let lock = NSLock()
    private var subscribers: [UUID: VideoSubscriber] = [:]
    private var closed = false
    private var frameCount: UInt64 = 0
    private let heartbeatTimer: DispatchSourceTimer
    var requestSync: (() -> Void)?
    var hasSubscribers: Bool { lock.lock(); defer { lock.unlock() }; return !closed && !subscribers.isEmpty }
    var encodedFrames: UInt64 { lock.lock(); defer { lock.unlock() }; return frameCount }
    init() {
        heartbeatTimer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "boox.video.heartbeat"))
        heartbeatTimer.schedule(deadline: .now() + 2, repeating: 2)
        heartbeatTimer.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock(); let targets = Array(self.subscribers.values); self.lock.unlock()
            targets.forEach { $0.heartbeat() }
        }
        heartbeatTimer.resume()
    }
    deinit { heartbeatTimer.cancel() }
    func subscribe(send: @escaping (Data, @escaping (Bool) -> Void) -> Void, close: @escaping () -> Void) -> UUID? {
        lock.lock()
        guard !closed, subscribers.count < 2 else { lock.unlock(); return nil }
        let id = UUID()
        subscribers[id] = VideoSubscriber(send: send, requestSync: { [weak self] in self?.requestSync?() }, close: close)
        lock.unlock()
        requestSync?()
        return id
    }
    func unsubscribe(_ id: UUID) {
        lock.lock(); let subscriber = subscribers.removeValue(forKey: id); lock.unlock()
        subscriber?.stop()
    }
    func publish(_ frame: EncodedVideoFrame) {
        lock.lock(); frameCount += 1; let targets = Array(subscribers.values); lock.unlock()
        targets.forEach { $0.offer(frame) }
    }
    func close() {
        lock.lock(); closed = true; let targets = Array(subscribers.values); subscribers.removeAll(); lock.unlock()
        heartbeatTimer.cancel()
        targets.forEach { $0.stop() }
    }
}
