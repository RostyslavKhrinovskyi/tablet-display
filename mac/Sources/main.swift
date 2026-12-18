import Foundation
import CoreGraphics
import CoreMedia
import ScreenCaptureKit
import QuartzCore

let usage = """
usage: tabletdisplay [--size WxH] [--no-hidpi] [--cursor-in-video] [--fps N] [--bitrate MBPS] [--port N] [--dump FILE.h264 --seconds N]
  --size     tablet resolution in pixels (default: read with `adb shell wm size`)
  --no-hidpi plain 1x display (default is HiDPI: sharp text, sizes selectable in System Settings)
  --cursor-in-video draw the cursor into the picture instead of sending it separately (slower cursor)
  --dump     write the encoded stream to a file instead of serving it (for testing)
"""

struct Options {
    var width = 0, height = 0
    var hidpi = true
    var cursorInVideo = false
    var fps = 60
    var bitrate = 20
    var port: UInt16 = 27183
    var dump: String?
    var seconds = 5
}

func parseOptions() -> Options {
    var o = Options()
    var args = CommandLine.arguments.dropFirst()
    func next() -> String {
        guard let v = args.popFirst() else { print(usage); exit(2) }
        return v
    }
    while let a = args.popFirst() {
        switch a {
        case "--size":
            let p = next().split(separator: "x").compactMap { Int($0) }
            guard p.count == 2 else { print(usage); exit(2) }
            o.width = p[0]; o.height = p[1]
        case "--no-hidpi": o.hidpi = false
        case "--cursor-in-video": o.cursorInVideo = true
        case "--fps": o.fps = Int(next()) ?? 60
        case "--bitrate": o.bitrate = Int(next()) ?? 20
        case "--port": o.port = UInt16(next()) ?? 27183
        case "--dump": o.dump = next()
        case "--seconds": o.seconds = Int(next()) ?? 5
        default: print(usage); exit(2)
        }
    }
    return o
}

let adbPath: String = {
    if let p = ProcessInfo.processInfo.environment["ADB"] { return p }
    for p in ["/opt/homebrew/bin/adb", "/usr/local/bin/adb"] where FileManager.default.isExecutableFile(atPath: p) { return p }
    return "adb"
}()

@discardableResult
func adb(_ args: [String]) -> (ok: Bool, out: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: adbPath.hasPrefix("/") ? adbPath : "/usr/bin/env")
    p.arguments = adbPath.hasPrefix("/") ? args : [adbPath] + args
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    do { try p.run() } catch { return (false, "") }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus == 0, String(decoding: data, as: UTF8.self))
}

func tabletSize() -> (Int, Int) {
    var said = false
    while true {
        let r = adb(["shell", "wm", "size"])
        if r.ok, let line = r.out.split(separator: "\n").last, let dims = line.split(separator: " ").last {
            let p = dims.split(separator: "x").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            if p.count == 2 { return (max(p[0], p[1]), min(p[0], p[1])) }
        }
        if !said { log("waiting for the tablet on adb to read its resolution (or pass --size WxH)"); said = true }
        sleep(1)
    }
}

func onUSB(serial: String) -> Bool {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/sbin/ioreg")
    p.arguments = ["-p", "IOUSB", "-l", "-w0"]
    let pipe = Pipe()
    p.standardOutput = pipe
    do { try p.run() } catch { return false }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return String(decoding: data, as: UTF8.self).contains("\"USB Serial Number\" = \"\(serial)\"")
}

let adbCheck = DispatchSemaphore(value: 0)

func keepAdbReverse(port: UInt16) {
    Thread {
        let rule = "tcp:\(port) tcp:\(port)"
        var ready = false
        var serial = ""
        var failures = 0
        var lastRestart = Date.distantPast
        var reportedOffUSB = false
        while true {
            let list = adb(["reverse", "--list"])
            let has = list.ok && list.out.contains(rule)
            let ok = has || adb(["reverse", "tcp:\(port)", "tcp:\(port)"]).ok
            if ok != ready { log(ok ? "adb reverse \(rule) set up" : "tablet not reachable over adb, retrying") }
            ready = ok
            if ok {
                failures = 0
                reportedOffUSB = false
                if serial.isEmpty {
                    let r = adb(["get-serialno"])
                    if r.ok { serial = r.out.trimmingCharacters(in: .whitespacesAndNewlines) }
                }
            } else if !serial.isEmpty {
                failures += 1
                if !onUSB(serial: serial) {
                    failures = 0
                    if !reportedOffUSB {
                        log("tablet is not on the Mac's USB bus: the cable or port dropped the connection; replug it")
                        reportedOffUSB = true
                    }
                } else if failures >= 2 && Date().timeIntervalSince(lastRestart) > 15 {
                    log("tablet is on USB but adb lost it; restarting the adb server")
                    adb(["kill-server"])
                    lastRestart = Date()
                    failures = 0
                    reportedOffUSB = false
                }
            }
            let recovering = !ok && Date().timeIntervalSince(lastRestart) < 8
            _ = adbCheck.wait(timeout: .now() + (ok ? 2 : recovering ? 0.3 : 1))
        }
    }.start()
}

func makeVirtualDisplay(_ o: Options) -> CGVirtualDisplay? {
    let desc = CGVirtualDisplayDescriptor()
    desc.queue = DispatchQueue.main
    desc.name = "Tablet"
    let modes = displayModes(o)
    desc.maxPixelsWide = UInt32(modes.map { $0.width * (o.hidpi ? 2 : 1) }.max()!)
    desc.maxPixelsHigh = UInt32(modes.map { $0.height * (o.hidpi ? 2 : 1) }.max()!)
    desc.sizeInMillimeters = CGSize(width: Double(o.width) * 25.4 / 270, height: Double(o.height) * 25.4 / 270)
    desc.vendorID = 0x7AB1
    desc.productID = 0x0001
    desc.serialNum = 0x0001
    desc.terminationHandler = { _, _ in log("virtual display was terminated by the system") }
    let display = CGVirtualDisplay(descriptor: desc)
    let settings = CGVirtualDisplaySettings()
    settings.hiDPI = o.hidpi ? 1 : 0
    settings.modes = modes.map {
        CGVirtualDisplayMode(width: UInt32($0.width), height: UInt32($0.height), refreshRate: Double(o.fps))
    }
    guard let display, display.displayID != 0, display.apply(settings) else { return nil }
    selectNativeMode(display.displayID, o)
    return display
}

func displayModes(_ o: Options) -> [(width: Int, height: Int)] {
    guard o.hidpi else { return [(o.width, o.height)] }
    return [0.767, 0.863, 1.0, 1.169, 1.333].map { f in
        let w = f == 1.0 ? o.width / 2 : Int((Double(o.width / 2) * f / 8).rounded()) * 8
        let h = f == 1.0 ? o.height / 2 : Int((Double(w) * Double(o.height) / Double(o.width) / 2).rounded()) * 2
        return (w, h)
    }
}

func selectNativeMode(_ id: CGDirectDisplayID, _ o: Options) {
    let pointsWide = o.hidpi ? o.width / 2 : o.width
    let options = [String(kCGDisplayShowDuplicateLowResolutionModes): true] as CFDictionary
    for _ in 0..<20 {
        let modes = (CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode]) ?? []
        if o.hidpi, !modes.isEmpty, let current = CGDisplayCopyDisplayMode(id), current.pixelWidth > current.width {
            log("virtual display looks like \(current.width)x\(current.height) (HiDPI); change it in System Settings > Displays")
            return
        }
        if let mode = modes.first(where: { $0.pixelWidth == o.width && $0.pixelHeight == o.height && $0.width == pointsWide }) {
            var config: CGDisplayConfigRef?
            CGBeginDisplayConfiguration(&config)
            CGConfigureDisplayWithDisplayMode(config, id, mode, nil)
            if CGCompleteDisplayConfiguration(config, .forSession) == .success { return }
        }
        usleep(100_000)
    }
    log("could not switch the virtual display to \(o.width)x\(o.height); pick it in System Settings > Displays")
}

final class Capture: NSObject, SCStreamOutput, SCStreamDelegate {
    let queue = DispatchQueue(label: "capture", qos: .userInteractive)
    private let displayID: CGDirectDisplayID
    private let o: Options
    private let encoder: Encoder
    private let active: () -> Bool
    private let onStreamSize: (Int, Int) -> Void
    private var configured = (0, 0)
    private var stream: SCStream?
    private var lastBuffer: CVPixelBuffer?
    private var forceKey = true
    private var encoding = 0
    private var lastEncodeStart = 0.0
    private let maxEncoding = 2
    private var waiting: (CVPixelBuffer, CMTime)?
    private var lastFrameTime = 0.0
    private var refinements = 0
    private let maxRefinements = 3
    private lazy var refineTimer = DispatchSource.makeTimerSource(queue: queue)
    private var captured = 0
    private var captureLagSum = 0.0
    private let counterLock = NSLock()

    init(displayID: CGDirectDisplayID, options: Options, encoder: Encoder, active: @escaping () -> Bool,
         onStreamSize: @escaping (Int, Int) -> Void) {
        self.onStreamSize = onStreamSize
        self.displayID = displayID
        self.o = options
        self.encoder = encoder
        self.active = active
    }

    func start(attempt: Int = 0) {
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { content, error in
            guard let display = content?.displays.first(where: { $0.displayID == self.displayID }) else {
                if let error { log("ScreenCaptureKit: \(error.localizedDescription)") }
                if attempt < 20 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.start(attempt: attempt + 1) }
                } else {
                    log("virtual display not found by ScreenCaptureKit"); exit(1)
                }
                return
            }
            let size = self.streamSize()
            let cfg = self.configuration(size)
            let stream = SCStream(filter: SCContentFilter(display: display, excludingWindows: []), configuration: cfg, delegate: self)
            do {
                try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.queue)
            } catch {
                log("addStreamOutput failed: \(error)"); exit(1)
            }
            stream.startCapture { error in
                if let error {
                    log("startCapture failed: \(error.localizedDescription)")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.start() }
                } else {
                    log("capturing display \(self.displayID) at \(size.0)x\(size.1) \(self.o.fps) fps")
                }
            }
            DispatchQueue.main.async {
                self.stream = stream
                self.configured = size
            }
        }
    }

    private func streamSize() -> (Int, Int) {
        guard let mode = CGDisplayCopyDisplayMode(displayID), mode.pixelWidth < o.width else { return (o.width, o.height) }
        return (mode.pixelWidth & ~1, mode.pixelHeight & ~1)
    }

    private func configuration(_ size: (Int, Int)) -> SCStreamConfiguration {
        let cfg = SCStreamConfiguration()
        cfg.width = size.0
        cfg.height = size.1
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(o.fps))
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        cfg.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        cfg.colorSpaceName = CGColorSpace.sRGB
        cfg.showsCursor = o.cursorInVideo || o.dump != nil
        cfg.queueDepth = 5
        return cfg
    }

    func followDisplayMode() {
        let size = streamSize()
        guard let stream, size != configured else { return }
        configured = size
        stream.updateConfiguration(configuration(size)) { error in
            if let error { log("could not change the stream size: \(error.localizedDescription)") }
        }
    }

    func startRefining() {
        refineTimer.schedule(deadline: .now() + 1, repeating: .milliseconds(100))
        refineTimer.setEventHandler { [weak self] in self?.refine() }
        refineTimer.resume()
    }

    private func refine() {
        guard let b = lastBuffer, active(), encoding == 0, refinements < maxRefinements,
              CACurrentMediaTime() - lastFrameTime > 0.1 else { return }
        refinements += 1
        encode(b, CMClockGetTime(CMClockGetHostTimeClock()))
    }

    func stop(_ done: @escaping () -> Void) {
        guard let stream else { return done() }
        stream.stopCapture { _ in done() }
    }

    func requestKeyframe() {
        queue.async {
            self.forceKey = true
            if let b = self.lastBuffer, self.active() { self.encode(b, CMClockGetTime(CMClockGetHostTimeClock())) }
        }
    }

    func takeCaptured() -> (frames: Int, lagMs: Double) {
        counterLock.withLock {
            defer { captured = 0; captureLagSum = 0 }
            return (captured, captured > 0 ? captureLagSum / Double(captured) * 1000 : 0)
        }
    }

    private func encode(_ pb: CVPixelBuffer, _ pts: CMTime) {
        let now = CACurrentMediaTime()
        if encoding >= maxEncoding && now - lastEncodeStart < 1 {
            waiting = (pb, pts)
            return
        }
        if encoding >= maxEncoding { encoding = 0 }
        let width = CVPixelBufferGetWidth(pb), height = CVPixelBufferGetHeight(pb)
        if width != encoder.width || height != encoder.height {
            do { try encoder.configure(width: width, height: height) } catch { log("\(error)"); exit(1) }
            onStreamSize(width, height)
            forceKey = true
        }
        encoding += 1
        lastEncodeStart = now
        let key = forceKey
        forceKey = false
        encoder.encode(pb, pts: pts, forceKey: key) { [weak self] in
            guard let self else { return }
            self.queue.async {
                self.encoding = max(0, self.encoding - 1)
                if let (b, t) = self.waiting {
                    self.waiting = nil
                    self.encode(b, t)
                }
            }
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let info = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = info.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let pb = sb.imageBuffer else { return }
        let lag = CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock())) - CMTimeGetSeconds(sb.presentationTimeStamp)
        counterLock.withLock { captured += 1; captureLagSum += lag }
        lastBuffer = pb
        lastFrameTime = CACurrentMediaTime()
        refinements = 0
        if active() { encode(pb, sb.presentationTimeStamp) }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        log("capture stopped: \(error.localizedDescription); restarting")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.start() }
    }
}

// MARK: - main

setvbuf(stdout, nil, _IOLBF, 0)
signal(SIGPIPE, SIG_IGN)
var opts = parseOptions()

if !CGPreflightScreenCaptureAccess() {
    CGRequestScreenCaptureAccess()
    log("""
    Screen Recording permission is missing.
      Open System Settings > Privacy & Security > Screen & System Audio Recording,
      turn on the app you run this from (Terminal, iTerm, ...), quit and reopen that app, then run again.
    """)
    exit(1)
}

if opts.width == 0 { (opts.width, opts.height) = tabletSize() }
opts.width &= ~1
opts.height &= ~1
log("tablet \(opts.width)x\(opts.height), hidpi \(opts.hidpi ? "on" : "off"), \(opts.fps) fps, \(opts.bitrate) Mbps")

guard let virtualDisplay = makeVirtualDisplay(opts) else {
    log("could not create the virtual display (CGVirtualDisplay)")
    exit(1)
}
log("virtual display \(virtualDisplay.displayID) created")

let server = Server(port: opts.port)
var dumpFile: FileHandle?
var encodedFrames = 0
var totalFrames = 0
let statsLock = NSLock()

let encoder = Encoder(fps: opts.fps, bitrateMbps: opts.bitrate) { data, key in
    statsLock.withLock { encodedFrames += 1; totalFrames += 1 }
    if let f = dumpFile { f.write(data) } else { server.send(data, key: key) }
}

let capture = Capture(displayID: virtualDisplay.displayID, options: opts, encoder: encoder,
                      active: { dumpFile != nil || server.hasClient },
                      onStreamSize: { width, height in
                          log("stream size \(width)x\(height)")
                          server.setStreamSize(width: width, height: height)
                      })
let cursor = CursorTracker(displayID: virtualDisplay.displayID, tabletWidth: opts.width, server: server)
let touch = TouchInput(displayID: virtualDisplay.displayID)

func shutdown(code: Int32) -> Never {
    let done = DispatchSemaphore(value: 0)
    capture.stop { done.signal() }
    _ = done.wait(timeout: .now() + 2)
    encoder.invalidate()
    try? dumpFile?.close()
    withExtendedLifetime(virtualDisplay) {}
    log("virtual display removed")
    exit(code)
}

var signalSources: [DispatchSourceSignal] = []
for sig in [SIGINT, SIGTERM, SIGHUP] {
    signal(sig, SIG_IGN)
    let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    src.setEventHandler { shutdown(code: 0) }
    src.resume()
    signalSources.append(src)
}

if let path = opts.dump {
    FileManager.default.createFile(atPath: path, contents: nil)
    dumpFile = FileHandle(forWritingAtPath: path)
    DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(opts.seconds + 2)) {
        log("wrote \(totalFrames) frames to \(path)")
        shutdown(code: 0)
    }
} else {
    server.onKeyframeNeeded = { capture.requestKeyframe() }
    server.onClientDisconnected = { touch.release(); adbCheck.signal() }
    server.onTouch = { touch.touch(phase: $0, x: $1, y: $2) }
    server.onScroll = { touch.scroll(dx: $0, dy: $1) }
    if !CGPreflightPostEventAccess() {
        CGRequestPostEventAccess()
        log("""
        Accessibility permission is missing, so touches on the tablet do nothing. The picture still works.
          Open System Settings > Privacy & Security > Accessibility,
          turn on the app you run this from (Terminal, iTerm, ...), quit and reopen that app, then run again.
        """)
    }
    if !opts.cursorInVideo {
        server.onClientConnected = { cursor.resend() }
        cursor.start()
    }
    do { try server.start() } catch { log("\(error)"); exit(1) }
    log("listening on 127.0.0.1:\(opts.port)")
    keepAdbReverse(port: opts.port)
}

capture.start()
if opts.dump == nil { capture.startRefining() }

let modeTimer = DispatchSource.makeTimerSource(queue: .main)
modeTimer.schedule(deadline: .now() + 1, repeating: 1)
modeTimer.setEventHandler { capture.followDisplayMode() }
modeTimer.resume()

let statsTimer = DispatchSource.makeTimerSource(queue: .main)
statsTimer.schedule(deadline: .now() + 5, repeating: 5)
statsTimer.setEventHandler {
    let cap = capture.takeCaptured()
    let encMs = encoder.takeLatencyMs()
    let enc = statsLock.withLock { defer { encodedFrames = 0 }; return encodedFrames }
    if dumpFile != nil {
        log(String(format: "capture %.1f fps | encode %.1f fps", Double(cap.frames) / 5, Double(enc) / 5))
        return
    }
    let s = server.takeStats()
    log(String(format: "capture %.1f fps | sent %.1f fps | dropped %d | %.1f Mbps | ms: capture %.1f encode %.1f to-tablet %.1f | tablet %@",
               Double(cap.frames) / 5, Double(s.sent) / 5, s.dropped, Double(s.bytes) * 8 / 5 / 1_000_000,
               cap.lagMs, encMs, s.ackMs, server.hasClient ? "connected" : "not connected"))
}
statsTimer.resume()

dispatchMain()
