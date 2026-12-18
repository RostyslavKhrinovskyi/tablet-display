import AppKit
import CoreGraphics
import QuartzCore

final class TouchInput {
    private static let doubleTapDistance: CGFloat = 20

    private let displayID: CGDirectDisplayID
    private let queue = DispatchQueue(label: "touch", qos: .userInteractive)
    private let source = CGEventSource(stateID: .hidSystemState)
    private var pressed = false
    private var last = CGPoint.zero
    private var clicks: Int64 = 1
    private var lastDownTime = 0.0
    private var lastDown = CGPoint.zero
    private var scrollRest = CGPoint.zero

    init(displayID: CGDirectDisplayID) {
        self.displayID = displayID
        source?.localEventsSuppressionInterval = 0
    }

    func touch(phase: UInt8, x: Int, y: Int) {
        queue.async {
            let b = CGDisplayBounds(self.displayID)
            guard b.width > 0, b.height > 0 else { return }
            var p = CGPoint(x: min(b.minX + CGFloat(x) / 65535 * b.width, b.maxX - 1),
                            y: min(b.minY + CGFloat(y) / 65535 * b.height, b.maxY - 1))
            switch phase {
            case 0 where !self.pressed:
                let now = CACurrentMediaTime()
                let near = abs(p.x - self.lastDown.x) < TouchInput.doubleTapDistance
                    && abs(p.y - self.lastDown.y) < TouchInput.doubleTapDistance
                if now - self.lastDownTime < NSEvent.doubleClickInterval && near {
                    self.clicks += 1
                    p = self.lastDown
                } else {
                    self.clicks = 1
                }
                self.lastDownTime = now
                self.lastDown = p
                self.pressed = true
                self.post(.mouseMoved, p)
                self.post(.leftMouseDown, p)
            case 1 where self.pressed:
                self.post(.leftMouseDragged, p)
            case 2 where self.pressed:
                self.pressed = false
                self.post(.leftMouseUp, self.clicks > 1 ? self.lastDown : p)
            case 3 where !self.pressed:
                self.scrollRest = .zero
                self.post(.mouseMoved, p)
            default:
                break
            }
        }
    }

    func scroll(dx: Int, dy: Int) {
        queue.async {
            let b = CGDisplayBounds(self.displayID)
            self.scrollRest.x += CGFloat(dx) / 65535 * b.width
            self.scrollRest.y += CGFloat(dy) / 65535 * b.height
            let sx = Int32(self.scrollRest.x.rounded(.towardZero)), sy = Int32(self.scrollRest.y.rounded(.towardZero))
            guard sx != 0 || sy != 0 else { return }
            self.scrollRest.x -= CGFloat(sx)
            self.scrollRest.y -= CGFloat(sy)
            CGEvent(scrollWheelEvent2Source: self.source, units: .pixel, wheelCount: 2, wheel1: sy, wheel2: sx, wheel3: 0)?
                .post(tap: .cghidEventTap)
        }
    }

    func release() {
        queue.async {
            guard self.pressed else { return }
            self.pressed = false
            self.post(.leftMouseUp, self.last)
        }
    }

    private func post(_ type: CGEventType, _ p: CGPoint) {
        guard let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: .left) else { return }
        if type != .mouseMoved { e.setIntegerValueField(.mouseEventClickState, value: clicks) }
        e.post(tap: .cghidEventTap)
        last = p
    }
}
