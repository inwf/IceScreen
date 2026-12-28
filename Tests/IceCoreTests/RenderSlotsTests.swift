import XCTest
import IceCore

final class RenderSlotsTests: XCTestCase {
    func testSteadyStateDoesNotRequestMainThreadWork() {
        let slots = RenderSlots()
        for _ in 0..<100_000 {
            XCTAssertTrue(slots.tryBegin())
            XCTAssertFalse(slots.finish())
        }
    }

    func testFullQueueCoalescesPendingFramesAndRecovers() {
        let slots = RenderSlots()
        XCTAssertTrue(slots.tryBegin())
        XCTAssertTrue(slots.tryBegin())
        for _ in 0..<100 { XCTAssertFalse(slots.tryBegin()) }
        XCTAssertTrue(slots.finish())
        XCTAssertFalse(slots.finish())
        XCTAssertTrue(slots.tryBegin())
        XCTAssertFalse(slots.finish())
    }

    func testConcurrentCompletionsRequestOnlyOneRetry() {
        let slots = RenderSlots()
        XCTAssertTrue(slots.tryBegin())
        XCTAssertTrue(slots.tryBegin())
        XCTAssertFalse(slots.tryBegin())
        let retry = expectation(description: "One retry")
        retry.assertForOverFulfill = true
        DispatchQueue.concurrentPerform(iterations: 2) { _ in
            if slots.finish() { retry.fulfill() }
        }
        wait(for: [retry], timeout: 1)
        XCTAssertTrue(slots.tryBegin())
        XCTAssertFalse(slots.finish())
    }
}
