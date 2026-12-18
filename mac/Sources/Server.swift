import Foundation
import QuartzCore

// Wire format, Mac -> tablet: [u32 BE payload length][u8 flags, bit0 = keyframe][Annex-B payload]
// The flags byte is the message type: 0 = video frame, 1 = video keyframe,
// 2 = cursor position [u8 visible][u16 x][u16 y] (x, y in 1/65535 of the screen),
// 3 = cursor image [u16 width][u16 height][u16 hotspot x][u16 hotspot y][premultiplied RGBA],
// 4 = stream size [u16 width][u16 height], sent before the first keyframe of that size.
// Tablet -> Mac: 0x01 = video frame consumed (ack), 0x02 = keyframe request,
// 0x03 = touch [u8 phase: 0 down, 1 move, 2 up, 3 hover][u16 x][u16 y] (x, y in 1/65535 of the screen),
// 0x04 = scroll [i16 dx][i16 dy] (in 1/65535 of the screen).
final class Server {
    static let maxInFlight = 3
    static let maxInFlightForKeyframe = 6

    var onKeyframeNeeded: () -> Void = {}
    var onClientConnected: () -> Void = {}
    var onClientDisconnected: () -> Void = {}
    var onTouch: (_ phase: UInt8, _ x: Int, _ y: Int) -> Void = { _, _, _ in }
    var onScroll: (_ dx: Int, _ dy: Int) -> Void = { _, _ in }
    private(set) var sent = 0
    private(set) var dropped = 0
    private(set) var bytes = 0

    private let port: UInt16
    private let lock = NSLock()
    private var client: Int32 = -1
    private var inFlight = 0
    private var sendTimes: [Double] = []
    private var ackSum = 0.0
    private var ackCount = 0
    private var needKey = true
    private var keyRequested = false
    private var streamSize: Data?
    private var pendingCursor: Data?
    private var cursorQueued = false
    private let sendQueue = DispatchQueue(label: "send")

    init(port: UInt16) { self.port = port }

    var hasClient: Bool { lock.withLock { client >= 0 } }

    func takeStats() -> (sent: Int, dropped: Int, bytes: Int, ackMs: Double) {
        lock.withLock {
            defer { sent = 0; dropped = 0; bytes = 0; ackSum = 0; ackCount = 0 }
            return (sent, dropped, bytes, ackCount > 0 ? ackSum / Double(ackCount) * 1000 : 0)
        }
    }

    func start() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure("socket() failed") }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard ok == 0, listen(fd, 4) == 0 else { throw Failure("cannot listen on 127.0.0.1:\(port) (already in use?)") }
        Thread { self.acceptLoop(fd) }.start()
    }

    private func acceptLoop(_ listener: Int32) {
        while true {
            let c = accept(listener, nil, nil)
            if c < 0 { continue }
            var one: Int32 = 1
            setsockopt(c, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            var timeout = timeval(tv_sec: 2, tv_usec: 0)
            setsockopt(c, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            let size: Data? = lock.withLock {
                if client >= 0 { shutdown(client, SHUT_RDWR) }
                client = c
                inFlight = 0
                sendTimes.removeAll()
                needKey = true
                keyRequested = true
                return streamSize
            }
            log("tablet connected")
            if let size { write(c, type: 4, size) }
            onClientConnected()
            onKeyframeNeeded()
            Thread { self.readLoop(c) }.start()
        }
    }

    private func readLoop(_ c: Int32) {
        var buf = [UInt8](repeating: 0, count: 256)
        var message: [UInt8] = []
        var expected = 0
        while true {
            let n = read(c, &buf, buf.count)
            if n <= 0 { break }
            var wantKey = false
            var inputs: [[UInt8]] = []
            lock.withLock {
                guard client == c else { return }
                for b in buf[0..<n] {
                    if expected > 0 {
                        message.append(b)
                        if message.count == expected { inputs.append(message); expected = 0 }
                        continue
                    }
                    switch b {
                    case 1:
                        inFlight = max(0, inFlight - 1)
                        if !sendTimes.isEmpty { ackSum += CACurrentMediaTime() - sendTimes.removeFirst(); ackCount += 1 }
                    case 2: needKey = true; keyRequested = false
                    case 3: message = [b]; expected = 6
                    case 4: message = [b]; expected = 5
                    default: break
                    }
                }
                if needKey && !keyRequested && inFlight < Server.maxInFlight { keyRequested = true; wantKey = true }
            }
            if wantKey { onKeyframeNeeded() }
            for m in inputs {
                func u16(_ i: Int) -> Int { Int(m[i]) << 8 | Int(m[i + 1]) }
                if m[0] == 3 {
                    onTouch(m[1], u16(2), u16(4))
                } else {
                    onScroll(Int(Int16(truncatingIfNeeded: u16(1))), Int(Int16(truncatingIfNeeded: u16(3))))
                }
            }
        }
        disconnect(c)
    }

    private func disconnect(_ c: Int32) {
        let wasCurrent: Bool = lock.withLock {
            guard client == c else { return false }
            client = -1
            return true
        }
        shutdown(c, SHUT_RDWR)
        sendQueue.async { close(c) }
        if wasCurrent {
            log("tablet disconnected")
            onClientDisconnected()
        }
    }

    func send(_ frame: Data, key: Bool) {
        var requestKey = false
        let target: Int32? = lock.withLock {
            guard client >= 0 else { return nil }
            let limit = key ? Server.maxInFlightForKeyframe : Server.maxInFlight
            if inFlight >= limit || (needKey && !key) {
                dropped += 1
                if !needKey { needKey = true; keyRequested = false }
                if !keyRequested && inFlight < Server.maxInFlight { keyRequested = true; requestKey = true }
                return nil
            }
            if key { needKey = false; keyRequested = false }
            inFlight += 1
            sendTimes.append(CACurrentMediaTime())
            sent += 1
            bytes += frame.count + 5
            return client
        }
        if requestKey { onKeyframeNeeded() }
        guard let c = target else { return }

        write(c, type: key ? 1 : 0, frame)
    }

    func setStreamSize(width: Int, height: Int) {
        let payload = Data([UInt8(width >> 8), UInt8(width & 255), UInt8(height >> 8), UInt8(height & 255)])
        let c: Int32 = lock.withLock {
            streamSize = payload
            needKey = true
            keyRequested = true
            return client
        }
        if c >= 0 { write(c, type: 4, payload) }
    }

    func sendCursorImage(_ image: Data) {
        let c = lock.withLock { client }
        if c >= 0 { write(c, type: 3, image) }
    }

    func sendCursorPosition(_ position: Data) {
        let queued: Bool = lock.withLock {
            pendingCursor = position
            defer { cursorQueued = true }
            return cursorQueued
        }
        if queued { return }
        sendQueue.async {
            let (c, payload): (Int32, Data?) = self.lock.withLock {
                self.cursorQueued = false
                return (self.client, self.pendingCursor)
            }
            guard c >= 0, let payload else { return }
            if !Server.writeAll(c, Server.header(type: 2, length: payload.count) + payload) { self.disconnect(c) }
        }
    }

    private func write(_ c: Int32, type: UInt8, _ payload: Data) {
        let header = Server.header(type: type, length: payload.count)
        sendQueue.async {
            if !(Server.writeAll(c, header) && Server.writeAll(c, payload)) { self.disconnect(c) }
        }
    }

    private static func header(type: UInt8, length: Int) -> Data {
        Data([UInt8(length >> 24 & 255), UInt8(length >> 16 & 255), UInt8(length >> 8 & 255), UInt8(length & 255), type])
    }

    private static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            var off = 0
            while off < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + off, raw.count - off)
                if n <= 0 { return false }
                off += n
            }
            return true
        }
    }
}
