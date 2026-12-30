import Foundation

public struct MediaSnapshot: Codable, Equatable, Sendable {
    public var id: String
    public var pid: Int32
    public var bundleID: String
    public var parentBundleID: String?
    public var title: String
    public var duration: Double?
    public var elapsed: Double?
    public var timestamp: Double
    public var rate: Double
    public var canSeek: Bool
    public init(id: String, pid: Int32, bundleID: String, parentBundleID: String? = nil, title: String,
                duration: Double?, elapsed: Double?, timestamp: Double, rate: Double, canSeek: Bool) {
        self.id = id; self.pid = pid; self.bundleID = bundleID; self.parentBundleID = parentBundleID
        self.title = title; self.duration = duration; self.elapsed = elapsed; self.timestamp = timestamp
        self.rate = rate; self.canSeek = canSeek
    }
    public var playing: Bool { rate > 0 }
    public var seekable: Bool { canSeek && duration.map { $0.isFinite && $0 > 0 } == true && elapsed?.isFinite == true }
    public func position(at now: Double) -> Double {
        guard let elapsed, elapsed.isFinite, now.isFinite, timestamp.isFinite, rate.isFinite else { return 0 }
        let value = max(0, elapsed + max(0, now - timestamp) * max(0, rate))
        return min(value, duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? value)
    }
    public func seekPosition(relative seconds: Double, at now: Double) -> Double? {
        guard seekable, seconds.isFinite, let duration else { return nil }
        return min(duration, max(0, position(at: now) + seconds))
    }
    public static func match(_ values: [Self], pid: Int32, bundleID: String, title: String) -> Self? {
        let exact = values.filter { $0.pid == pid }
        let candidates = exact.isEmpty ? values.filter { $0.parentBundleID == bundleID || $0.bundleID == bundleID } : exact
        if candidates.count == 1 { return candidates[0] }
        let titled = candidates.filter { !$0.title.isEmpty && title.localizedCaseInsensitiveContains($0.title) }
        return titled.count == 1 ? titled[0] : nil
    }
}

/// Suppress repeated polls before encoding or waking the menu bar app.
/// A paused track's position is independent of its sample timestamp.
public struct MediaSnapshotFeed: Sendable {
    private var last: [MediaSnapshot]?
    public init() {}

    public mutating func reset() { last = nil }

    public mutating func changes(_ snapshots: [MediaSnapshot]) -> [MediaSnapshot]? {
        let ordered = snapshots.sorted { $0.id < $1.id }
        if let last, last.count == ordered.count, zip(last, ordered).allSatisfy({ old, new in
            var comparable = new
            if !new.playing { comparable.timestamp = old.timestamp }
            return comparable == old
        }) { return nil }
        last = ordered
        return ordered
    }
}

public struct MediaResponse: Codable, Sendable {
    public var snapshots: [MediaSnapshot]?
    public var error: String?
    public var errorCode: MediaServiceError?
    public init(snapshots: [MediaSnapshot]? = nil, error: String? = nil, errorCode: MediaServiceError? = nil) {
        self.snapshots = snapshots; self.error = error; self.errorCode = errorCode
    }
}

public enum MediaServiceError: String, Codable, Sendable, LocalizedError {
    case timeout, sourceEnded, unavailable, invalidRequest

    public var errorDescription: String? {
        switch self {
        case .timeout: return L10n.text("系统媒体服务没有响应。", "The system media service did not respond.")
        case .sourceEnded: return L10n.text("来源媒体已结束，请等待播放状态更新。", "The source media has ended. Wait for playback information to update.")
        case .unavailable: return L10n.text("当前系统的媒体控制接口不可用。", "The media control interface is unavailable on this system.")
        case .invalidRequest: return L10n.text("媒体控制请求格式错误。", "The media control request is malformed.")
        }
    }
}

public struct MediaSpaceGesture: Sendable {
    public private(set) var pressedAt: TimeInterval?
    public private(set) var previewing = false
    public init() {}
    public mutating func press(at time: TimeInterval) { pressedAt = time; previewing = false }
    public mutating func hold(at time: TimeInterval) -> Bool {
        guard let pressedAt, time - pressedAt >= 0.25, !previewing else { return false }
        previewing = true; return true
    }
    public mutating func release(at time: TimeInterval) -> Bool {
        defer { cancel() }
        guard let pressedAt else { return false }
        return !previewing && time - pressedAt < 0.25
    }
    public mutating func cancel() { pressedAt = nil; previewing = false }
}
