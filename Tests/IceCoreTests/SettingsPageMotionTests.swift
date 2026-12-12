import XCTest
@testable import IceCore

final class SettingsPageMotionTests: XCTestCase {
    func testSeparatePressesAndSystemRepeatsUseTheKeyCadence() {
        var arrows = SettingsArrowSequence()
        XCTAssertNil(arrows.interval(at: 1, systemRepeat: nil))
        XCTAssertEqual(arrows.interval(at: 1.05, systemRepeat: nil)!, 0.05, accuracy: 1e-10)
        XCTAssertNil(arrows.interval(at: 2, systemRepeat: nil))
        XCTAssertEqual(arrows.interval(at: 2.45, systemRepeat: 0.04), 0.04)
        XCTAssertEqual(arrows.interval(at: 2.49, systemRepeat: 0.03)!, 0.03, accuracy: 1e-10)
        XCTAssertNil(arrows.interval(at: nil, systemRepeat: nil))
        XCTAssertNil(arrows.interval(at: 2.50, systemRepeat: nil))
        XCTAssertEqual(arrows.interval(at: 2.50, systemRepeat: nil), 0)

        XCTAssertEqual(SettingsPageMotion(keyboard: false, reduceMotion: false).sidebarDuration, 0.28)
        XCTAssertEqual(SettingsPageMotion(keyboard: true, reduceMotion: false).sidebarDuration, 0.19)
        XCTAssertEqual(SettingsPageMotion(keyboard: true, reduceMotion: false, arrowInterval: 0).sidebarDuration, 0.025)
        XCTAssertEqual(SettingsPageMotion(keyboard: true, reduceMotion: false, arrowInterval: 0.05).sidebarDuration, 0.075, accuracy: 1e-10)
        XCTAssertEqual(SettingsPageMotion(keyboard: true, reduceMotion: false, arrowInterval: 0.18).sidebarDuration, 0.27)
        XCTAssertEqual(SettingsPageMotion(keyboard: true, reduceMotion: true, arrowInterval: 0.04).sidebarDuration, 0.15)
    }

    func testHoldingEitherArrowKeepsCruisingUntilRepeatsStop() {
        // After the initial key delay the first step has settled. Sample the
        // moving frames between repeat events, including both sides of each handoff.
        for interval in [1.0 / 60, 1.0 / 30, 0.04, 0.08, 0.10] {
            for step in [-28.0, 28.0] {
                var arrows = SettingsArrowSequence()
                XCTAssertNil(arrows.interval(at: 0, systemRepeat: nil))
                var start = CGRect(x: 0, y: 200, width: 200, height: 24)
                var target = start
                var velocity: CGFloat?
                for index in 0..<5 {
                    let timestamp = 0.5 + Double(index) * interval
                    let cadence = arrows.interval(at: timestamp, systemRepeat: interval)
                    let motion = SettingsPageMotion(keyboard: true, reduceMotion: false, arrowInterval: cadence)
                    target = target.offsetBy(dx: 0, dy: step)
                    let frames = motion.frames(from: start, to: target, velocity: velocity)
                    let dt = motion.sidebarDuration / Double(frames.count - 1)
                    let handoff = Int((interval / dt).rounded())
                    XCTAssertEqual(frames.first, start)
                    XCTAssertEqual(frames.last, target)
                    let speeds = zip(frames, frames.dropFirst()).map { ($1.midY - $0.midY) / dt }
                    let cruise = step / interval
                    let moving = speeds[(index == 0 ? 3 * handoff / 4 : 0)..<handoff]
                    XCTAssertLessThan(moving.map { abs($0 / cruise - 1) }.max()!, 0.02)
                    XCTAssertLessThan(abs(speeds.last! / cruise), 0.06)
                    start = frames[handoff]
                    velocity = CGFloat(speeds[handoff - 1])
                }
            }
        }
    }

    func testSameDirectionRetargetCarriesSpeedInBothCoordinateDirections() {
        let motion = SettingsPageMotion(keyboard: true, reduceMotion: false, arrowInterval: 0.05)
        let start = CGRect(x: 4, y: 150, width: 184, height: 33)
        for targetY in [90.0, 210.0] {
            let target = CGRect(x: 4, y: targetY, width: 184, height: 24)
            let velocity = (target.midY - start.midY) / motion.sidebarDuration
            let frames = motion.frames(from: start, to: target, velocity: velocity)
            let step = motion.sidebarDuration / Double(frames.count - 1)
            let initialVelocity = (frames[1].midY - frames[0].midY) / step
            XCTAssertEqual(initialVelocity, velocity, accuracy: abs(velocity) * 0.04)
            for incoming in [velocity, velocity * 8, -velocity, 0] {
                let path = motion.frames(from: start, to: target, velocity: incoming)
                XCTAssertEqual(path.first, start)
                XCTAssertEqual(path.last, target)
                for (a, b) in zip(path, path.dropFirst()) {
                    XCTAssertGreaterThanOrEqual((b.midY - a.midY) * velocity, 0)
                    XCTAssertLessThanOrEqual(b.height, a.height)
                    XCTAssertGreaterThanOrEqual(b.height, target.height)
                }
            }
        }
    }

    func testBurstThroughAllRowsHandsOffTheCurrentFrameAndSettlesAtTheLastRow() {
        let rows = (0..<7).map { index in
            CGRect(x: 4, y: 28 * index + (index == 6 ? 16 : 0), width: 212, height: 24)
        }
        for interval in [0.02, 1.0 / 30, 0.075, 0.15] {
            for order in [rows, Array(rows.reversed())] {
                var visible = order[0]
                var velocity: CGFloat?
                for (index, target) in order.dropFirst().enumerated() {
                    let motion = SettingsPageMotion(keyboard: true, reduceMotion: false, arrowInterval: index == 0 ? nil : interval)
                    let path = motion.frames(from: visible, to: target, velocity: velocity)
                    XCTAssertEqual(path.first, visible)
                    XCTAssertEqual(path.last, target)
                    if index > 0 {
                        XCTAssertTrue(path.allSatisfy { $0.height <= max(visible.height, target.height) + 1e-10 })
                    }
                    let last = path.count - 1
                    let sample = min(Double(last), interval / motion.sidebarDuration * Double(last))
                    let i = min(Int(sample), last - 1)
                    let a = path[i], b = path[i + 1], t = sample - Double(i)
                    let previousY = visible.midY
                    visible = CGRect(x: a.minX, y: a.minY + (b.minY - a.minY) * t, width: a.width,
                                     height: a.height + (b.height - a.height) * t)
                    velocity = sample == Double(last) ? nil : (b.midY - a.midY) * Double(last) / motion.sidebarDuration
                    XCTAssertGreaterThanOrEqual((visible.midY - previousY) * (target.midY - previousY), 0)
                }
            }
        }
    }
}
