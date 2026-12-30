import Foundation

public struct CaptureCandidate: Sendable {
    public let rect: CGRect
    public let semantic: Bool
    public init(rect: CGRect, semantic: Bool = false) { self.rect = rect; self.semantic = semantic }
}

public enum SmartCapture {
    public static func normalized(_ point: CGPoint, in frame: CGRect) -> CGPoint {
        guard !frame.isEmpty else { return CGPoint(x: 0.5, y: 0.5) }
        return CGPoint(x: (point.x - frame.minX) / frame.width, y: (point.y - frame.minY) / frame.height)
    }

    public static func select(at point: CGPoint, candidates: [CaptureCandidate]) -> Viewport {
        if let rect = detected(at: point, candidates: candidates) { return Viewport(rect: rect) }
        return Viewport(rect: CGRect(x: point.x - 0.125, y: point.y - 0.125, width: 0.25, height: 0.25))
    }
    public static func detected(at point: CGPoint, candidates: [CaptureCandidate]) -> CGRect? {
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        let bounds = unit.insetBy(dx: -0.01, dy: -0.01)
        var best: CaptureCandidate?
        for candidate in candidates {
            let r = candidate.rect
            guard r.minX.isFinite, r.minY.isFinite, r.width.isFinite, r.height.isFinite,
                  r.width >= 0.06, r.height >= 0.06, r.width * r.height < 0.94,
                  bounds.contains(r), r.contains(point) else { continue }
            if let current = best {
                if current.semantic != candidate.semantic {
                    if current.semantic { continue }
                } else if current.rect.width * current.rect.height >= r.width * r.height {
                    continue
                }
            }
            best = candidate
        }
        return best?.rect.intersection(unit)
    }

    // A valid accessibility element always outranks every Vision rectangle.
    public static func detected(at point: CGPoint, semantic: [CaptureCandidate],
                                vision: () throws -> [CaptureCandidate]) rethrows -> CGRect? {
        if let region = detected(at: point, candidates: semantic) { return region }
        return detected(at: point, candidates: try vision())
    }

    /// Scan the grayscale screenshot without copying rows or gathering columns.
    public static func trimLetterbox(_ pixels: [UInt8], width: Int, height: Int,
                                     selection: Viewport, point: CGPoint) -> Viewport {
        guard width > 0, height > 0, height <= pixels.count / width else { return selection }
        let r = selection.sourceRect(in: CGSize(width: width, height: height)).integral
        var left = max(0, Int(r.minX)), right = min(width - 1, Int(r.maxX) - 1)
        var top = max(0, Int(r.minY)), bottom = min(height - 1, Int(r.maxY) - 1)
        guard right - left > 20, bottom - top > 20 else { return selection }

        func uniform(start: Int, stride: Int, count: Int) -> Bool {
            // Preserve the original floor(99% * count) rule. Stop as soon as
            // neither black nor white can reach that many matching pixels.
            let allowed = count - Int(Double(count) * 0.99)
            var nonBlack = 0, nonWhite = 0
            var offset = 0
            if stride == 1 {
                // Skip solid runs in contiguous rows. Count any mixed block
                // pixel by pixel so isolated specks use the same threshold.
                while offset <= count - 16 {
                    let block = pixels.withUnsafeBytes {
                        $0.loadUnaligned(fromByteOffset: start + offset, as: SIMD16<UInt8>.self)
                    }
                    if block.max() <= 14 { nonWhite += 16 }
                    else if block.min() >= 242 { nonBlack += 16 }
                    else { break }
                    if nonBlack > allowed && nonWhite > allowed { return false }
                    offset += 16
                }
            }
            var index = start + offset * stride
            while offset < count {
                let value = pixels[index]
                nonBlack += value > 14 ? 1 : 0
                nonWhite += value < 242 ? 1 : 0
                if min(nonBlack, nonWhite) > allowed { return false }
                index += stride
                offset += 1
            }
            return true
        }

        func borders(start: Int, end: Int, step: Int, stride: Int, count: Int) -> (Int, Int) {
            let limit = (end - start) / step / 5
            var first = 0, last = 0
            while first < limit && uniform(start: start + first * step, stride: stride, count: count) { first += 1 }
            guard first >= 2, first < limit else { return (0, 0) }
            while last < limit && uniform(start: end - last * step, stride: stride, count: count) { last += 1 }
            guard last >= 2, last < limit, abs(first - last) <= max(3, (first + last) / 5) else { return (0, 0) }
            return (first, last)
        }

        let (t, b) = borders(start: top * width + left, end: bottom * width + left,
                             step: width, stride: 1, count: right - left + 1)
        top += t
        bottom -= b
        let (l, rr) = borders(start: top * width + left, end: top * width + right,
                              step: 1, stride: width, count: bottom - top + 1)
        left += l
        right -= rr
        let trimmed = CGRect(x: Double(left) / Double(width), y: Double(top) / Double(height),
                             width: Double(right - left + 1) / Double(width), height: Double(bottom - top + 1) / Double(height))
        guard trimmed != selection.rect, trimmed.contains(point) else { return selection }
        return Viewport(rect: trimmed)
    }

    public static func fromVision(_ rect: CGRect) -> CGRect {
        CGRect(x: rect.minX, y: 1 - rect.maxY, width: rect.width, height: rect.height)
    }
}
