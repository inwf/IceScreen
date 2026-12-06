import Foundation

// swiftc -O Sources/IceCore/IdleDetector.swift scripts/benchmark-idle-detector.swift -o /tmp/idle-new
// git show 10292ea:Sources/IceCore/IdleDetector.swift > /tmp/IdleDetector.swift
// swiftc -O -D BASELINE_SAMPLER /tmp/IdleDetector.swift scripts/benchmark-idle-detector.swift -o /tmp/idle-old
@main
enum IdleDetectorBenchmark {
    enum Workload: String, CaseIterable {
        case still, caret, indicator, noise, scene
    }

    static func frames(_ workload: Workload, count: Int) -> [[UInt8]] {
        var seed: UInt64 = 20261206
        return (0..<64).map { frame in
            let indicator = (count / 2 + frame * 13) % count
            return (0..<count).map { index in
                let background = UInt8(32 + index % 192)
                switch workload {
                case .still: return background
                case .caret: return index == count / 2 + 5 && frame.isMultiple(of: 2) ? 255 : background
                case .indicator: return index == indicator ? 255 : background
                case .noise: return background + UInt8((index + frame) % 3)
                case .scene:
                    seed = seed &* 6364136223846793005 &+ 1
                    return UInt8(seed >> 56)
                }
            }
        }
    }

    static let width = 1920, height = 1080

    static func bgraFrame(_ samples: [UInt8], side: Int) -> [UInt8] {
        var pixels = [UInt8](repeating: 128, count: width * height * 4)
        for y in 0..<side {
            for x in 0..<side {
                let row = (2 * y + 1) * height / (2 * side)
                let col = (2 * x + 1) * width / (2 * side)
                let i = (row * width + col) * 4
                let value = samples[y * side + x]
                pixels[i] = value
                pixels[i + 1] = value
                pixels[i + 2] = value
            }
        }
        return pixels
    }

    @inline(never)
    static func sample(_ frame: [UInt8], width: Int, height: Int, bytesPerRow: Int, side: Int) -> [UInt8] {
        frame.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            #if BASELINE_SAMPLER
            // The pixel loop from StreamOutput.sample at the baseline revision.
            let pixels = bytes.baseAddress!.assumingMemoryBound(to: UInt8.self)
            var values: [UInt8] = []
            values.reserveCapacity(side * side)
            for y in 0..<side {
                for x in 0..<side {
                    let offset = min(height - 1, (2 * y + 1) * height / (2 * side)) * bytesPerRow
                        + min(width - 1, (2 * x + 1) * width / (2 * side)) * 4
                    values.append(UInt8((Int(pixels[offset]) + Int(pixels[offset + 1]) * 2 + Int(pixels[offset + 2])) / 4))
                }
            }
            return values
            #else
            return IdleDetector.luminanceSamples(fromBGRA: bytes, width: width, height: height,
                                                 bytesPerRow: bytesPerRow, sensitive: side == 64)
            #endif
        }
    }

    static func run(side: Int, workload: Workload, stage: String, iterations: Int,
                    samples: (Int) -> [UInt8]) {
        var detector = IdleDetector()
        detector.sensitive = side == 64
        for i in 0..<128 { _ = detector.observe(samples(i), at: Double(i)) }
        detector.reset()
        var checksum: UInt64 = 0
        let start = DispatchTime.now().uptimeNanoseconds
        for i in 0..<iterations {
            let idle = detector.observe(samples(i), at: Double(i))
            let flags = (idle ? 1 : 0) | (detector.didChange ? 2 : 0) | (detector.isInitialSample ? 4 : 0)
            checksum = checksum &* 31 &+ UInt64(flags)
        }
        let elapsed = DispatchTime.now().uptimeNanoseconds - start
        print("\(stage),\(side),\(workload.rawValue),\(Double(elapsed) / Double(iterations)),\(checksum)")
    }

    static func main() {
        print("stage,side,workload,ns_per_observation,checksum")
        for side in [32, 64] {
            for workload in Workload.allCases {
                let input = frames(workload, count: side * side)
                run(side: side, workload: workload, stage: "observe", iterations: 16384) {
                    input[$0 % input.count]
                }
                let images = input.prefix(8).map { bgraFrame($0, side: side) }
                for (image, expected) in zip(images, input) {
                    precondition(sample(image, width: width, height: height, bytesPerRow: width * 4, side: side) == expected)
                }
                run(side: side, workload: workload, stage: "sample+observe", iterations: 2048) {
                    sample(images[$0 % images.count], width: width, height: height, bytesPerRow: width * 4, side: side)
                }
            }
        }
    }
}
