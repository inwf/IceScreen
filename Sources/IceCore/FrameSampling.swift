import Foundation

/// Sample immediately after silence. For a burst, keep one deadline and the
/// latest frame time, since a static source may never send another frame.
public struct FrameSampling: Sendable {
    public enum Decision: Equatable, Sendable {
        case sample
        case schedule(after: TimeInterval)
        case pending
    }

    private var next: TimeInterval?
    private var pending: TimeInterval?

    public init() {}

    public mutating func receive(at time: TimeInterval) -> Decision {
        if pending != nil {
            pending = time
            return .pending
        }
        if let next, time < next {
            pending = time
            return .schedule(after: next - time)
        }
        next = time + 1
        return .sample
    }

    public mutating func flush(at time: TimeInterval) -> TimeInterval? {
        guard let pending else { return nil }
        self.pending = nil
        next = time + 1
        return pending
    }
}
