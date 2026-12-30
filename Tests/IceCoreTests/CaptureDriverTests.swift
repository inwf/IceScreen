import XCTest
@testable import IceCore

final class CaptureDriverTests: XCTestCase {
    private final class Stream {}
    private enum Failure: Error { case stopped }

    @MainActor
    private final class Fixture {
        var events = [String]()
        var streams = [Stream]()
        var onStart: (@MainActor (Stream) async throws -> Void)?
        var onUpdate: (() throws -> Void)?
        var onStop: (() throws -> Void)?
        lazy var driver = CaptureDriver<Stream, Int>(
            make: { [unowned self] value in
                events.append("make \(value)")
                let stream = Stream()
                streams.append(stream)
                return stream
            },
            start: { [unowned self] stream in events.append("start"); try await onStart?(stream) },
            update: { [unowned self] _, _, value in events.append("update \(value)"); try onUpdate?() },
            stop: { [unowned self] _ in events.append("stop"); try onStop?() },
            detach: { [unowned self] in events.append("detach") },
            report: { [unowned self] _ in events.append("error") })
    }

    @MainActor func testBurstStartsWithLatestSizeAndSkipsDuplicateUpdates() async {
        let f = Fixture()
        f.driver.setRunning(true)
        await f.driver.settle()
        XCTAssertTrue(f.events.isEmpty)
        for i in 1...1000 { f.driver.configure(i) }
        f.onStart = { [unowned f] _ in
            for i in 1001...2000 { f.driver.configure(i) }
        }
        await f.driver.settle()
        f.driver.configure(2000)
        await f.driver.settle()
        XCTAssertEqual(f.events, ["make 1000", "start", "update 2000"])
    }

    @MainActor func testCoalescedZoomPreservesIdleAndChangeDetectionOnAStaticStream() async {
        var detector = IdleDetector()
        var detection = ContentDetection()
        var updates = [Viewport]()
        let driver = CaptureDriver<Stream, Viewport>(
            make: { _ in Stream() }, start: { _ in },
            update: { _, previous, next in
                XCTAssertEqual(previous, .full)
                updates.append(next)
                detector.reset()
                detection.reset()
            },
            stop: { _ in }, detach: {}, report: { XCTFail(String(describing: $0)) })
        func frame(_ luminance: UInt8, at time: TimeInterval) -> DetectionEvent? {
            _ = detector.observe([luminance], at: time)
            return detection.activity(at: time, initial: detector.isInitialSample, changeAfter: 5)
        }
        driver.configure(.full)
        driver.setRunning(true)
        await driver.settle()
        XCTAssertNil(frame(0, at: 0))
        let zoomed = Viewport.full.zoomed(by: 1.25)
        driver.configure(zoomed)
        driver.configure(.full)
        await driver.settle()
        XCTAssertTrue(updates.isEmpty)
        XCTAssertEqual(detection.tick(at: 21, idleAfter: 20), .idle)
        XCTAssertEqual(frame(255, at: 22), .change)

        driver.configure(zoomed)
        await driver.settle()
        XCTAssertEqual(updates, [zoomed])
        XCTAssertNil(detection.tick(at: 43, idleAfter: 20))
        XCTAssertNil(frame(0, at: 44))
        XCTAssertTrue(detector.isInitialSample)
    }

    @MainActor func testPauseAndResumeWhileUpdatingRejectsOldFailures() async {
        let f = Fixture()
        f.driver.configure(1)
        f.driver.setRunning(true)
        await f.driver.settle()
        f.onUpdate = { [unowned f] in
            f.driver.setRunning(false)
            f.driver.setRunning(true)
            throw Failure.stopped
        }
        f.onStop = { [unowned f] in f.driver.configure(3); throw Failure.stopped }
        f.driver.configure(2)
        await f.driver.settle()
        f.driver.didStop(f.streams[0], error: Failure.stopped)
        XCTAssertEqual(f.events, ["make 1", "start", "update 2", "detach", "stop", "make 3", "start"])
        XCTAssertFalse(f.streams[0] === f.streams[1])
    }

    @MainActor func testDelegateAndStartFailureReportOnlyOnceAndAllowRetry() async {
        let f = Fixture()
        f.onStart = { [unowned f] stream in
            f.driver.didStop(stream, error: Failure.stopped)
            throw Failure.stopped
        }
        f.driver.configure(1)
        f.driver.setRunning(true)
        await f.driver.settle()
        f.onStart = nil
        f.driver.setRunning(true)
        await f.driver.settle()
        XCTAssertEqual(f.events, ["make 1", "start", "detach", "error", "make 1", "start"])
    }

    @MainActor func testSuspendedStartupCannotResurrectARetiredStream() async {
        let f = Fixture()
        var resume: CheckedContinuation<Void, Never>?
        await withCheckedContinuation { (started: CheckedContinuation<Void, Never>) in
            f.onStart = { _ in
                await withCheckedContinuation { continuation in
                    resume = continuation
                    started.resume()
                }
                throw Failure.stopped
            }
            f.driver.configure(1)
            f.driver.setRunning(true)
        }
        f.onStart = nil
        for size in 2...1_000 {
            f.driver.setRunning(false)
            f.driver.configure(size)
            f.driver.setRunning(true)
        }
        XCTAssertEqual(f.events, ["make 1", "start", "detach"])
        resume?.resume()
        await f.driver.settle()
        XCTAssertEqual(f.events, ["make 1", "start", "detach", "stop", "make 1000", "start"])
    }

    @MainActor func testUpdateFailureStopsBeforeRetrying() async {
        let f = Fixture()
        f.driver.configure(1)
        f.driver.setRunning(true)
        await f.driver.settle()
        f.onUpdate = { throw Failure.stopped }
        f.driver.configure(2)
        await f.driver.settle()
        f.driver.setRunning(true)
        await f.driver.settle()
        XCTAssertEqual(f.events, ["make 1", "start", "update 2", "detach", "error", "stop", "make 2", "start"])
    }

    @MainActor func testCloseDuringStartupIsFinal() async {
        let f = Fixture()
        f.onStart = { [unowned f] _ in f.driver.close() }
        f.driver.configure(1)
        f.driver.setRunning(true)
        await f.driver.settle()
        f.driver.close()
        f.driver.setRunning(true)
        f.driver.configure(2)
        await f.driver.settle()
        XCTAssertEqual(f.events, ["make 1", "start", "detach", "stop"])
    }
}
