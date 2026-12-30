import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

public struct FunctionKeyGesture: Sendable {
    private var pressedAt: TimeInterval?
    private var used = false

    public init() {}

    public mutating func flagsChanged(function: Bool, otherModifiers: Bool, at time: TimeInterval) -> Bool {
        if function {
            if pressedAt == nil { pressedAt = time; used = otherModifiers }
            else if otherModifiers { used = true }
            return false
        }
        defer { reset() }
        guard let pressedAt else { return false }
        return !used && !otherModifiers && (0...0.45).contains(time - pressedAt)
    }

    public mutating func consume() { if pressedAt != nil { used = true } }
    public mutating func reset() { pressedAt = nil; used = false }
}

public struct ModifierTapSequence: Sendable {
    public var interval: TimeInterval
    public private(set) var deadline: TimeInterval?
    public init(interval: TimeInterval = 0.3) { self.interval = interval }

    /// Only the second tap within the interval triggers an action.
    public mutating func tap(at time: TimeInterval) -> Bool {
        if let deadline, time <= deadline { self.deadline = nil; return true }
        deadline = time + interval
        return false
    }
    public mutating func reset() { deadline = nil }
}

public enum HoverAction: Equatable, Sendable {
    case frameRate, idleDetection, changeDetection, sensitiveDetection, zoomIn, zoomOut, resetZoom, seekBackward, seekForward, close

    public static func resolve(keyCode: UInt16, repeated: Bool) -> HoverAction? {
        switch keyCode {
        case 3: return repeated ? nil : .frameRate
        case 2: return repeated ? nil : .idleDetection
        case 8: return repeated ? nil : .changeDetection
        case 1: return repeated ? nil : .sensitiveDetection
        case 24, 69: return .zoomIn
        case 27, 78: return .zoomOut
        case 29, 82: return repeated ? nil : .resetZoom
        case 123: return .seekBackward
        case 124: return .seekForward
        case 51, 117: return repeated ? nil : .close
        default: return nil
        }
    }
}

public struct PanelVisibility: Equatable, Sendable {
    public private(set) var automaticallyHidden = false
    public var paused = false
    public var systemSleeping = false
    public var displaySleeping = false
    public var interacting = false
    public var autoHideOpacity: Double = 0

    public init() {}
    public var shouldCapture: Bool {
        (!automaticallyHidden || autoHideOpacity > 0) && !paused && !systemSleeping && !displaySleeping
    }

    public mutating func updatePointer(inside: Bool, autoHide: Bool) {
        automaticallyHidden = !interacting && autoHide && inside
    }
}

public enum PanelGeometry {
    public static func initialFrame(preferredWidth: Double, aspectRatio: Double, visibleFrame screen: CGRect,
                                    anchor: ZoomAnchor, offset: Int) -> CGRect {
        guard !screen.isEmpty, aspectRatio.isFinite, aspectRatio > 0 else { return .zero }
        let width = min(preferredWidth, screen.width * 0.8, screen.height * 0.8 * aspectRatio)
        let height = width / aspectRatio
        let point = anchor.point
        let step = CGFloat(offset % 5) * 16
        // Cascade toward the interior from each edge, including on displays
        // whose origin is above or to the left of the main display.
        let x = screen.minX + 24 + (screen.width - width - 48) * point.x + (point.x < 0.5 ? step : -step)
        let y = screen.minY + 24 + (screen.height - height - 48) * (1 - point.y) + (point.y > 0.5 ? step : -step)
        return CGRect(x: min(max(screen.minX, x), screen.maxX - width),
                      y: min(max(screen.minY, y), screen.maxY - height), width: width, height: height)
    }

    public static func fittedFrame(_ frame: CGRect, aspectRatio: Double, visibleFrame: CGRect) -> CGRect {
        guard aspectRatio.isFinite, aspectRatio > 0, visibleFrame.width > 0, visibleFrame.height > 0 else { return frame }
        let width = min(max(80, frame.width), visibleFrame.width, visibleFrame.height * aspectRatio)
        let height = width / aspectRatio
        return CGRect(x: min(max(frame.minX, visibleFrame.minX), visibleFrame.maxX - width),
                      y: min(max(frame.maxY - height, visibleFrame.minY), visibleFrame.maxY - height),
                      width: width, height: height)
    }
}

public struct PreviewGesture: Sendable {
    public private(set) var isPresented = false
    private var pressedAt: TimeInterval?
    public init() {}

    /// 轻按保持预览，长按松开关闭；再次按下关闭已有预览。
    @discardableResult public mutating func press(at time: TimeInterval) -> Bool {
        if isPresented { close(); return false }
        isPresented = true
        pressedAt = time
        return true
    }

    public mutating func release(at time: TimeInterval) {
        guard let pressedAt else { return }
        if time - pressedAt >= 0.25 { close() }
        else { self.pressedAt = nil }
    }

    public mutating func present() { isPresented = true; pressedAt = nil }
    public mutating func close() { isPresented = false; pressedAt = nil }
}

public struct PanelClickGesture: Sendable {
    private var origin: CGPoint?
    private var dragged = false
    public init() {}

    public mutating func begin(at point: CGPoint) { origin = point; dragged = false }
    @discardableResult public mutating func move(to point: CGPoint) -> Bool {
        guard let origin else { return false }
        if hypot(point.x - origin.x, point.y - origin.y) >= 4 { dragged = true }
        return dragged
    }
    public mutating func end(at point: CGPoint) -> Bool {
        guard origin != nil else { return false }
        move(to: point)
        let clicked = !dragged
        cancel()
        return clicked
    }
    public mutating func cancel() { origin = nil; dragged = false }
}
