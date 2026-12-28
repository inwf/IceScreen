import Foundation

// swiftc -O -whole-module-optimization Sources/IceCore/{Viewport,SmartCapture}.swift scripts/benchmark-smart-capture.swift -o /tmp/trim
// To compare an older scan, compile with -D BASELINE and include a Baseline type
// exposing the same trimLetterbox(_:width:height:selection:point:) method.
// Measures only the border scan on decoded grayscale pixels, excluding screen capture and Vision.
@main
enum BorderBenchmark {
    static let width = 1280, height = 720
    static let selection = Viewport(rect: CGRect(x: 0.05, y: 0.05, width: 0.9, height: 0.9))

    @inline(never)
    static func scan(_ pixels: [UInt8], at point: CGPoint) -> CGRect {
        #if BASELINE
        return Baseline.trimLetterbox(pixels, width: width, height: height, selection: selection, point: point).rect
        #else
        return SmartCapture.trimLetterbox(pixels, width: width, height: height, selection: selection, point: point).rect
        #endif
    }

    static func main() {
        for (name, side, top, fill, iterations) in [
            ("content", 0, 0, 0, 20000), ("letterbox", 0, 60, 0, 500),
            ("pillarbox", 100, 0, 255, 500), ("mixed", 80, 48, 14, 500), ("blank", 0, 0, 255, 200)
        ] {
            var pixels = [UInt8](repeating: UInt8(fill), count: width * height)
            if name != "blank" {
                for y in (36 + top)..<(height - 36 - top) {
                    for x in (64 + side)..<(width - 64 - side) {
                        pixels[y * width + x] = UInt8(truncatingIfNeeded: x &* 17 &+ y &* 73)
                    }
                }
            }
            var checksum = 0.0
            let start = DispatchTime.now().uptimeNanoseconds
            for i in 0..<iterations {
                let rect = scan(pixels, at: CGPoint(x: i.isMultiple(of: 8) ? 0.06 : 0.5, y: 0.5))
                checksum += rect.minX + 3 * rect.minY + 5 * rect.width + 7 * rect.height
            }
            let elapsed = DispatchTime.now().uptimeNanoseconds - start
            print("\(name),\(Double(elapsed) / Double(iterations)),\(checksum)")
        }
    }
}
