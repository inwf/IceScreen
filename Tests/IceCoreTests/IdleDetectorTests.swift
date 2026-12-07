import XCTest
@testable import IceCore

final class IdleDetectorTests: XCTestCase {
    func testBlockAndTailDecisionsMatchScalarMeanAndPeak() {
        for count in [1, 15, 16, 17, 255, 256, 257, 1024, 4096] {
            let baseline = [UInt8](repeating: 0, count: count)
            for peak: UInt8 in [2, 11, 12, 255] {
                for index in Set([0, count / 2, count - 1]) {
                    var next = [UInt8](repeating: 2, count: count)
                    next[index] = peak
                    let mean = Double(next.reduce(0) { $0 + Int($1) }) / Double(count)
                    for tolerance in [mean.nextDown, mean, mean.nextUp, .nan, .infinity, -1] {
                        for sensitive in [false, true] {
                            var detector = IdleDetector(threshold: 5, tolerance: tolerance)
                            detector.sensitive = sensitive
                            _ = detector.observe(baseline, at: 0)
                            let expected = mean > tolerance || (sensitive && peak >= 12)
                            XCTAssertEqual(detector.observe(next, at: 5), !expected)
                            XCTAssertEqual(detector.didChange, expected)
                            XCTAssertFalse(detector.isInitialSample)
                            // Returning to the first image also checks which baseline was retained.
                            _ = detector.observe(baseline, at: 6)
                            XCTAssertEqual(detector.didChange, expected)
                        }
                    }
                }
            }
        }
        var detector = IdleDetector(tolerance: 254)
        _ = detector.observe(Array(repeating: 255, count: 257), at: 0)
        _ = detector.observe(Array(repeating: 0, count: 257), at: 1)
        XCTAssertTrue(detector.didChange)
    }

    func testSampleGridMatchesReferenceWithPaddingAndSmallFrames() {
        for (width, height, stride) in [(1, 1, 4), (3, 7, 16), (133, 95, 576)] {
            let pixels = (0..<(height * stride)).map { UInt8(truncatingIfNeeded: ($0 * 79) ^ ($0 >> 3)) }
            for side in [32, 64] {
                var expected: [UInt8] = []
                for y in 0..<side {
                    for x in 0..<side {
                        let row = min(height - 1, (2 * y + 1) * height / (2 * side))
                        let col = min(width - 1, (2 * x + 1) * width / (2 * side))
                        let i = row * stride + 4 * col
                        expected.append(UInt8((Int(pixels[i]) + 2 * Int(pixels[i + 1]) + Int(pixels[i + 2])) / 4))
                    }
                }
                let actual = pixels.withUnsafeBytes {
                    IdleDetector.luminanceSamples(fromBGRA: $0, width: width, height: height,
                                                  bytesPerRow: stride, sensitive: side == 64)
                }
                XCTAssertEqual(actual, expected)
            }
        }
    }

    func testStopsChangingThenResumes() {
        var detector = IdleDetector(threshold: 20)
        XCTAssertFalse(detector.observe([30, 60, 90], at: 100))
        XCTAssertFalse(detector.observe([30, 60, 90], at: 119))
        XCTAssertTrue(detector.observe([30, 60, 90], at: 120))
        XCTAssertFalse(detector.observe([60, 90, 120], at: 121))
        XCTAssertFalse(detector.isIdle(at: 140))
        XCTAssertTrue(detector.isIdle(at: 141))
    }

    func testIdleWhenScreenCaptureStopsProducingIdenticalFrames() {
        var detector = IdleDetector(threshold: 10)
        XCTAssertFalse(detector.observe([100, 100], at: 5))
        XCTAssertTrue(detector.isIdle(at: 15))
        detector.reset()
        XCTAssertFalse(detector.isIdle(at: 100))
    }

    func testSmallNoiseIgnoredButAccumulatedDriftIsDetected() {
        var detector = IdleDetector(threshold: 5, tolerance: 2)
        XCTAssertFalse(detector.observe([100, 100], at: 0))
        XCTAssertTrue(detector.observe([101, 102], at: 5))
        XCTAssertFalse(detector.observe([104, 105], at: 6))
    }

    func testResolutionChangeRestartsObservation() {
        var detector = IdleDetector(threshold: 5)
        XCTAssertFalse(detector.observe([50], at: 0))
        XCTAssertFalse(detector.observe([50, 50], at: 20))
        XCTAssertFalse(detector.observe([], at: 30))
    }

    func testSensitiveDetectionSeesSmallMovingIndicator() {
        let baseline = Array(repeating: UInt8(100), count: 1024)
        var changed = baseline
        changed[400] = 160
        var normal = IdleDetector()
        var sensitive = IdleDetector()
        sensitive.sensitive = true
        _ = normal.observe(baseline, at: 0)
        _ = sensitive.observe(baseline, at: 0)
        XCTAssertTrue(sensitive.isInitialSample)
        _ = normal.observe(changed, at: 1)
        _ = sensitive.observe(changed, at: 1)
        XCTAssertFalse(normal.didChange)
        XCTAssertTrue(sensitive.didChange)
        XCTAssertFalse(sensitive.isInitialSample)
    }

    func testSensitiveProbeTracksNewLocationsAndSmallerGrids() {
        var detector = IdleDetector()
        detector.sensitive = true
        var frame = [UInt8](repeating: 40, count: 4096)
        _ = detector.observe(frame, at: 0)
        for index in [4095, 4095, 400, 400] {
            frame[index] ^= 255
            _ = detector.observe(frame, at: 1)
            XCTAssertTrue(detector.didChange)
        }
        for _ in 0..<2 {
            _ = detector.observe([40], at: 2)
            XCTAssertTrue(detector.isInitialSample)
            _ = detector.observe([40], at: 3)
            XCTAssertFalse(detector.didChange)
            detector.reset()
        }
    }

    func testDetectionReportsOneIdleEventAndQualifyingChange() {
        var detection = ContentDetection()
        XCTAssertNil(detection.tick(at: 100, idleAfter: 10))
        XCTAssertNil(detection.activity(at: 100, initial: true, changeAfter: 5))
        XCTAssertEqual(detection.tick(at: 110, idleAfter: 10), .idle)
        XCTAssertNil(detection.tick(at: 111, idleAfter: 10))
        XCTAssertEqual(detection.activity(at: 112, initial: false, changeAfter: 5), .change)
        XCTAssertFalse(detection.isIdle)
        XCTAssertNil(detection.activity(at: 113, initial: false, changeAfter: 5))
        XCTAssertNil(detection.tick(at: 122, idleAfter: 10))
        XCTAssertEqual(detection.tick(at: 123, idleAfter: 10), .idle)
    }

    func testCaptureResumeAndResolutionChangesEstablishNewBaseline() {
        var detection = ContentDetection()
        _ = detection.activity(at: 1, initial: true, changeAfter: 5)
        detection.reset()
        XCTAssertNil(detection.tick(at: 100, idleAfter: 10))
        XCTAssertNil(detection.activity(at: 100, initial: true, changeAfter: 5))
        XCTAssertNil(detection.activity(at: 200, initial: true, changeAfter: 5))
        XCTAssertNil(detection.tick(at: 209, idleAfter: 10))
        XCTAssertEqual(detection.tick(at: 210, idleAfter: 10), .idle)
    }
}
