import XCTest
@testable import IceCore

final class FrameSamplingTests: XCTestCase {
    func testStaticFinalFrameKeepsItsTimeAndOnlyOneWakeup() {
        var sampling = FrameSampling()
        XCTAssertEqual(sampling.receive(at: 0), .sample)
        XCTAssertEqual(sampling.receive(at: 0.25), .schedule(after: 0.75))
        for i in 1...10_000 {
            XCTAssertEqual(sampling.receive(at: 0.25 + Double(i) / 20_000), .pending)
        }
        XCTAssertEqual(sampling.flush(at: 1.2), 0.75)
        XCTAssertNil(sampling.flush(at: 2))
        XCTAssertEqual(sampling.receive(at: 100), .sample)
    }

    func testContinuousFramesStayBoundedAndResetDropsOldSamples() {
        var sampling = FrameSampling()
        for second in 0..<120 {
            let time = Double(second)
            if second == 0 { XCTAssertEqual(sampling.receive(at: time), .sample) }
            XCTAssertEqual(sampling.receive(at: time + 0.125), .schedule(after: 0.875))
            for i in 9...63 { XCTAssertEqual(sampling.receive(at: time + Double(i) / 64), .pending) }
            XCTAssertEqual(sampling.flush(at: time + 1), time + 63.0 / 64)
        }
        XCTAssertEqual(sampling.receive(at: 120.5), .schedule(after: 0.5))
        sampling = FrameSampling()
        XCTAssertNil(sampling.flush(at: 121))
        XCTAssertEqual(sampling.receive(at: 121), .sample)
        XCTAssertEqual(sampling.receive(at: 122), .sample)
    }
}
