import AppKit
import CoreGraphics

final class CursorTracker {
    private let displayID: CGDirectDisplayID
    private let tabletWidth: Int
    private let server: Server
    private let timer = DispatchSource.makeTimerSource(queue: .main)
    private var lastPosition = Data()
    private var lastImage = Data()
    private var tick = 0

    init(displayID: CGDirectDisplayID, tabletWidth: Int, server: Server) {
        self.displayID = displayID
        self.tabletWidth = tabletWidth
        self.server = server
    }

    func start() {
        timer.schedule(deadline: .now(), repeating: .milliseconds(4), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in self?.poll() }
        timer.resume()
    }

    func resend() {
        DispatchQueue.main.async {
            self.lastPosition = Data()
            self.lastImage = Data()
        }
    }

    private func poll() {
        guard server.hasClient else { return }
        let bounds = CGDisplayBounds(displayID)
        guard bounds.width > 0, bounds.height > 0, let p = CGEvent(source: nil)?.location else { return }
        let x = (p.x - bounds.minX) / bounds.width, y = (p.y - bounds.minY) / bounds.height
        let inside = x >= 0 && x < 1 && y >= 0 && y < 1
        if inside && tick % 12 == 0 { sendImageIfChanged(scale: Double(tabletWidth) / bounds.width) }
        tick += 1
        let ux = inside ? Int(x * 65535) : 0, uy = inside ? Int(y * 65535) : 0
        let position = Data([inside ? 1 : 0, UInt8(ux >> 8), UInt8(ux & 255), UInt8(uy >> 8), UInt8(uy & 255)])
        if position != lastPosition {
            lastPosition = position
            server.sendCursorPosition(position)
        }
    }

    private func sendImageIfChanged(scale: Double) {
        guard let cursor = NSCursor.currentSystem else { return }
        let size = cursor.image.size
        let w = Int((size.width * scale).rounded()), h = Int((size.height * scale).rounded())
        guard w > 0, h > 0, w <= 1024, h <= 1024 else { return }
        var rect = CGRect(x: 0, y: 0, width: w, height: h)
        guard let image = cursor.image.cgImage(forProposedRect: &rect, context: nil, hints: nil),
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let pixels = ctx.data else { return }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let hx = Int((cursor.hotSpot.x * scale).rounded()), hy = Int((cursor.hotSpot.y * scale).rounded())
        var message = Data([UInt8(w >> 8), UInt8(w & 255), UInt8(h >> 8), UInt8(h & 255),
                            UInt8(hx >> 8 & 255), UInt8(hx & 255), UInt8(hy >> 8 & 255), UInt8(hy & 255)])
        message.append(Data(bytes: pixels, count: w * h * 4))
        if message != lastImage {
            lastImage = message
            server.sendCursorImage(message)
        }
    }
}
