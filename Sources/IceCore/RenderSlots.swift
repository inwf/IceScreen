import Foundation

/// The main thread submits up to two drawables. A Metal completion only needs
/// to wake it when a newer frame arrived while both slots were occupied.
public final class RenderSlots: @unchecked Sendable {
    private let lock = NSLock()
    private var active = 0
    private var waiting = false

    public init() {}

    public func tryBegin() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard active < 2 else {
            waiting = true
            return false
        }
        active += 1
        waiting = false
        return true
    }

    public func finish() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        precondition(active > 0)
        active -= 1
        let retry = waiting
        waiting = false
        return retry
    }
}
