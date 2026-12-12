import Foundation

public struct SettingsPageMotion: Sendable {
    public let keyboard: Bool
    public let reduceMotion: Bool
    private let arrowInterval: TimeInterval?
    fileprivate static let singleKeyDuration: TimeInterval = 0.19

    public init(keyboard: Bool, reduceMotion: Bool, arrowInterval: TimeInterval? = nil) {
        self.keyboard = keyboard
        self.reduceMotion = reduceMotion
        self.arrowInterval = keyboard ? arrowInterval : nil
    }

    public var sidebarDuration: TimeInterval {
        if reduceMotion { return 0.15 }
        if let arrowInterval { return min(0.27, max(0.025, arrowInterval * 1.5)) }
        return keyboard ? Self.singleKeyDuration : 0.28
    }

    public var isRepeatingArrow: Bool { arrowInterval != nil }

    public func frames(from start: CGRect, to end: CGRect, velocity: CGFloat?) -> [CGRect] {
        let distance = end.midY - start.midY
        let slope: CGFloat?
        if arrowInterval == nil { slope = nil }
        else if let velocity, distance != 0 { slope = min(3, max(0, velocity * sidebarDuration / distance)) }
        else { slope = 0 }
        // Include exact samples at both ramp boundaries and the repeat time.
        let steps = slope == nil ? 32 : 48
        return (0...steps).map {
            Self.selectionFrame(from: start, to: end, at: CGFloat($0) / CGFloat(steps), initialSlope: slope)
        }
    }

    // The leading edge leaves first and the trailing edge arrives last. Cap the
    // stretch even when jumping across all seven rows, including the section gap.
    public static func selectionFrame(from start: CGRect, to end: CGRect, at progress: CGFloat) -> CGRect {
        selectionFrame(from: start, to: end, at: progress, initialSlope: nil)
    }

    private static func selectionFrame(from start: CGRect, to end: CGRect, at progress: CGFloat, initialSlope: CGFloat?) -> CGRect {
        if progress <= 0 || start == end { return start }
        if progress >= 1 { return end }
        func ease(_ value: CGFloat) -> CGFloat {
            let t = min(1, max(0, value))
            return t * t * (3 - 2 * t)
        }
        let travel: CGFloat
        let height: CGFloat
        if let initialSlope {
            // A repeat arrives at 2/3 of the animation. Match the incoming
            // speed, cruise through that handoff, then brake only if uninterrupted.
            // The two ramps each contribute half their duration at cruise speed.
            let ramp: CGFloat = 5 / 12
            let brake: CGFloat = 1 / 4
            let cruise = (1 - initialSlope * ramp / 2) / (1 - (ramp + brake) / 2)
            if progress < ramp {
                travel = progress * (initialSlope + (cruise - initialSlope) * progress / (2 * ramp))
            } else if progress <= 1 - brake {
                travel = 1 - cruise * (1 - progress - brake / 2)
            } else {
                let remaining = 1 - progress
                travel = 1 - cruise * remaining * remaining / (2 * brake)
            }
            height = start.height + (end.height - start.height) * travel
        } else {
            let leading = ease(progress / 0.85)
            let trailing = ease((progress - 0.15) / 0.85)
            travel = (leading + trailing) / 2
            let restingHeight = start.height + (end.height - start.height) * travel
            let stretch = min(abs(end.midY - start.midY), restingHeight * 2) * (leading - trailing)
            let pulse = sin(.pi * progress)
            height = (restingHeight + stretch) * (1 - 0.15 * pulse * pulse)
        }
        func mix(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * travel }
        let width = mix(start.width, end.width)
        return CGRect(x: mix(start.midX, end.midX) - width / 2,
                      y: mix(start.midY, end.midY) - height / 2, width: width, height: height)
    }
}

public struct SettingsArrowSequence: Sendable {
    private var lastPress: TimeInterval?

    public init() {}

    public mutating func interval(at press: TimeInterval?, systemRepeat: TimeInterval?) -> TimeInterval? {
        defer { lastPress = press }
        guard let press else { return nil }
        // The first repeat follows the system key delay. Subsequent event
        // timestamps can bunch together while a detail page is being rendered.
        if let systemRepeat, systemRepeat > 0 { return systemRepeat }
        if let lastPress {
            let elapsed = press - lastPress
            if (0..<SettingsPageMotion.singleKeyDuration).contains(elapsed) { return elapsed }
        }
        return nil
    }
}
