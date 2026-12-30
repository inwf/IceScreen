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
        var changesCrop: (Int, Int) -> Bool = { _, _ in false }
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
            changesCrop: { [unowned self] in changesCrop($0, $1) },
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

    @MainActor func testCoalescedZoomAndLateOldFramesPreserveStaticCropDetection() async throws {
        var detector = IdleDetector()
        var detection = ContentDetection()
        var active: Stream?
        var retired: Stream?
        var events = [DetectionEvent]()
        var samples = [Bool]()
        func frame(_ stream: Stream, _ luminance: UInt8, at time: TimeInterval) {
            guard stream === active else { return }
            _ = detector.observe([luminance], at: time)
            guard detector.didChange else { return }
            samples.append(detector.isInitialSample)
            if let event = detection.activity(at: time, initial: detector.isInitialSample, changeAfter: 1) {
                events.append(event)
            }
        }
        let driver = CaptureDriver<Stream, Viewport>(
            make: { _ in
                let stream = Stream()
                active = stream
                return stream
            },
            start: { stream in
                if let retired {
                    frame(retired, 255, at: 24)
                    // B's only frame arrives before start returns.
                    frame(stream, 0, at: 25)
                }
            },
            changesCrop: { $0 != $1 },
            update: { _, _, _ in XCTFail("Detection cannot identify crops on a shared stream") },
            stop: { stream in
                await Task.yield()
                frame(stream, 255, at: 23)
            },
            detach: {
                retired = active
                active = nil
                detector.reset()
                detection.reset()
            },
            report: { XCTFail(String(describing: $0)) })
        driver.setCropIsolation(true)
        driver.configure(.full)
        driver.setRunning(true)
        await driver.settle()
        let original = try XCTUnwrap(active)
        frame(original, 0, at: 0)
        let zoomed = Viewport.full.zoomed(by: 1.25)
        driver.configure(zoomed)
        driver.configure(.full)
        await driver.settle()
        XCTAssertTrue(active === original)
        XCTAssertEqual(detection.tick(at: 21, idleAfter: 20), .idle)
        frame(original, 255, at: 22)
        XCTAssertEqual(events, [.change])

        driver.configure(zoomed)
        await driver.settle()
        XCTAssertFalse(active === original)
        frame(original, 255, at: 26)
        XCTAssertEqual(samples, [true, false, true])
        XCTAssertEqual(events, [.change])
        XCTAssertNil(detection.tick(at: 44.9, idleAfter: 20))
        XCTAssertEqual(detection.tick(at: 45, idleAfter: 20), .idle)
        frame(try XCTUnwrap(active), 255, at: 46)
        XCTAssertEqual(events, [.change, .change])
    }

    @MainActor func testEnablingDetectionDuringAnInPlaceCropRetiresOnlyTheMixedStream() async {
        let f = Fixture()
        f.driver.configure(1)
        f.driver.setRunning(true)
        await f.driver.settle()
        f.changesCrop = { old, new in old == 1 && new == 2 }
        f.onUpdate = { [unowned f] in f.driver.setCropIsolation(true) }
        f.driver.configure(2)
        await f.driver.settle()
        XCTAssertEqual(f.events, ["make 1", "start", "update 2", "detach", "stop", "make 2", "start"])
        f.driver.setCropIsolation(false)
        f.driver.setCropIsolation(true)
        f.driver.configure(3) // Same crop as 2, different output settings.
        await f.driver.settle()
        XCTAssertEqual(f.events.suffix(2), ["start", "update 3"])
        XCTAssertEqual(f.streams.count, 2)
    }

    @MainActor func testEnablingDetectionAfterPanningStartsWithAnUnambiguousCrop() async {
        let f = Fixture()
        f.changesCrop = { $0 != $1 }
        f.driver.configure(1)
        f.driver.setRunning(true)
        await f.driver.settle()
        f.driver.configure(2)
        await f.driver.settle()
        XCTAssertEqual(f.events, ["make 1", "start", "update 2"])

        f.driver.setCropIsolation(true)
        XCTAssertEqual(f.events.last, "detach")
        await f.driver.settle()
        XCTAssertEqual(f.events.suffix(3), ["stop", "make 2", "start"])

        f.onStop = { [unowned f] in
            for crop in 4...100 { f.driver.configure(crop) }
        }
        f.driver.configure(3)
        await f.driver.settle()
        XCTAssertEqual(f.events.suffix(4), ["detach", "stop", "make 100", "start"])
        XCTAssertEqual(f.streams.count, 3)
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
