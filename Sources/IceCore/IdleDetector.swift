import Foundation

public struct IdleDetector: Sendable {
    public var threshold: TimeInterval
    public var tolerance: Double
    public var sensitive = false
    public private(set) var didChange = false
    public private(set) var isInitialSample = false
    private var previous: [UInt8] = []
    private var recentChangeIndex = 0
    private var lastChange: TimeInterval?

    public init(threshold: TimeInterval = 20, tolerance: Double = 2) {
        self.threshold = threshold
        self.tolerance = tolerance
    }

    public mutating func reset() { previous = []; lastChange = nil; didChange = false; isInitialSample = false }

    public mutating func observe(_ luminance: [UInt8], at time: TimeInterval) -> Bool {
        didChange = false
        isInitialSample = false
        guard !luminance.isEmpty else { return false }
        if lastChange == nil || previous.count != luminance.count {
            previous = luminance
            recentChangeIndex = 0
            lastChange = time
            didChange = true
            isInitialSample = true
            return false
        }
        // Check the last moving pixel first for carets, spinners and embedded video.
        if sensitive && abs(Int(previous[recentChangeIndex]) - Int(luminance[recentChangeIndex])) >= 12 {
            didChange = true
        } else if let index = changedSample(in: luminance) {
            recentChangeIndex = index
            didChange = true
        }
        if didChange { previous = luminance; lastChange = time }
        return time - (lastChange ?? time) >= threshold
    }

    private func changedSample(in luminance: [UInt8]) -> Int? {
        previous.withUnsafeBytes { before in
            luminance.withUnsafeBytes { after in changedSample(before: before, after: after) }
        }
    }

    private func changedSample(before: UnsafeRawBufferPointer, after: UnsafeRawBufferPointer) -> Int? {
        let count = before.count
        var total = 0.0
        let width = SIMD16<UInt8>.scalarCount
        var offset = 0
        while offset <= count - width {
            let block = min(256, (count - offset) / width * width)
            let end = offset + block
            if memcmp(before.baseAddress! + offset, after.baseAddress! + offset, block) == 0 {
                offset = end
                continue
            }
            var sums = SIMD16<UInt16>.zero
            while offset < end {
                let a = before.loadUnaligned(fromByteOffset: offset, as: SIMD16<UInt8>.self)
                let b = after.loadUnaligned(fromByteOffset: offset, as: SIMD16<UInt8>.self)
                let delta = pointwiseMax(a, b) &- pointwiseMin(a, b)
                if sensitive && delta.max() >= 12 {
                    return offset + (0..<width).first(where: { delta[$0] >= 12 })!
                }
                sums &+= SIMD16<UInt16>(truncatingIfNeeded: delta)
                offset += width
            }
            // At most 256 * 255 per block; the partial sum bounds the full-frame mean.
            total += Double(sums.wrappedSum())
            if total / Double(count) > tolerance { return recentChangeIndex }
        }
        for i in offset..<count {
            let delta = abs(Int(before[i]) - Int(after[i]))
            if sensitive && delta >= 12 { return i }
            total += Double(delta)
        }
        return total / Double(count) > tolerance ? recentChangeIndex : nil
    }

    public func isIdle(at time: TimeInterval) -> Bool {
        guard let lastChange else { return false }
        return time - lastChange >= threshold
    }

    public static func luminanceSamples(fromBGRA pixels: UnsafeRawBufferPointer, width: Int, height: Int,
                                        bytesPerRow: Int, sensitive: Bool) -> [UInt8] {
        guard width > 0, height > 0, width <= bytesPerRow / 4, height <= pixels.count / bytesPerRow else { return [] }
        let side = sensitive ? 64 : 32
        return withUnsafeTemporaryAllocation(of: Int.self, capacity: side) { columns in
            for x in 0..<side {
                columns[x] = ((2 * x + 1) * width / (2 * side)) * 4
            }
            return Array(unsafeUninitializedCapacity: side * side) { samples, initialized in
                for y in 0..<side {
                    let row = ((2 * y + 1) * height / (2 * side)) * bytesPerRow
                    for x in 0..<side {
                        let i = row + columns[x]
                        samples[y * side + x] = UInt8((Int(pixels[i]) + 2 * Int(pixels[i + 1]) + Int(pixels[i + 2])) / 4)
                    }
                }
                initialized = side * side
            }
        }
    }
}

public enum DetectionEvent: String, Sendable { case idle, change }

public struct ContentDetection: Sendable {
    private var lastActivity: TimeInterval?
    public private(set) var isIdle = false
    public init() {}
    public mutating func reset() { lastActivity = nil; isIdle = false }

    public mutating func activity(at time: TimeInterval, initial: Bool, changeAfter: TimeInterval) -> DetectionEvent? {
        let changed = !initial && lastActivity.map { time - $0 >= changeAfter } == true
        lastActivity = time
        isIdle = false
        return changed ? .change : nil
    }

    public mutating func tick(at time: TimeInterval, idleAfter: TimeInterval) -> DetectionEvent? {
        guard let lastActivity, time - lastActivity >= idleAfter, !isIdle else { return nil }
        isIdle = true
        return .idle
    }
}
