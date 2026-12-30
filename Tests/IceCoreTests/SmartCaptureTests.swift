import XCTest
@testable import IceCore

final class SmartCaptureTests: XCTestCase {
    func testQuickCaptureOnDisplayWithNegativeOrigin() {
        let frame = CGRect(x: -1800, y: -500, width: 1200, height: 800)
        let point = SmartCapture.normalized(CGPoint(x: -1500, y: 100), in: frame)
        XCTAssertEqual(point, CGPoint(x: 0.25, y: 0.75))
        XCTAssertEqual(SmartCapture.select(at: point, candidates: []).sourceRect(in: frame.size),
                       CGRect(x: 150, y: 500, width: 300, height: 200))
    }

    func testSemanticBoundaryWinsOverNestedVideoRectangles() {
        let outer = CGRect(x: 0.1, y: 0.2, width: 0.8, height: 0.6)
        let result = SmartCapture.select(at: CGPoint(x: 0.5, y: 0.5), candidates: [
            .init(rect: CGRect(x: 0.3, y: 0.3, width: 0.3, height: 0.3)),
            .init(rect: outer, semantic: true),
            .init(rect: CGRect(x: 0, y: 0, width: 1, height: 1), semantic: true)
        ])
        XCTAssertEqual(result.rect.minX, outer.minX, accuracy: 0.000001)
        XCTAssertEqual(result.rect.minY, outer.minY, accuracy: 0.000001)
        XCTAssertEqual(result.rect.width, outer.width, accuracy: 0.000001)
        XCTAssertEqual(result.rect.height, outer.height, accuracy: 0.000001)
    }
    func testOnlyBoundaryUnderPointerIsChosen() {
        let result = SmartCapture.select(at: CGPoint(x: 0.95, y: 0.05), candidates: [
            .init(rect: CGRect(x: 0.2, y: 0.2, width: 0.6, height: 0.6)),
            .init(rect: CGRect(x: 0, y: 0, width: 0.99, height: 0.99))
        ])
        XCTAssertEqual(result.rect, CGRect(x: 0.75, y: 0, width: 0.25, height: 0.25))
    }
    func testVisionCoordinatesFlipVertically() {
        let result = SmartCapture.fromVision(CGRect(x: 0.1, y: 0.1, width: 0.6, height: 0.2))
        XCTAssertEqual(result.minY, 0.7, accuracy: 0.00001)
        XCTAssertEqual(result.width, 0.6)
    }

    func testVisionRunsOnlyWhenNoAccessibleRegionQualifies() {
        let point = CGPoint(x: 0.5, y: 0.5)
        let image = CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
        let larger = CGRect(x: 0.125, y: 0.125, width: 0.75, height: 0.75)
        var scans = 0
        func vision() -> [CaptureCandidate] {
            scans += 1
            return [.init(rect: larger)]
        }
        let match = SmartCapture.detected(at: point, semantic: [.init(rect: image, semantic: true)], vision: vision)
        XCTAssertEqual(match, image)
        XCTAssertEqual(scans, 0)
        let invalid = [CaptureCandidate(rect: .zero, semantic: true), .init(rect: Viewport.full.rect, semantic: true)]
        XCTAssertEqual(SmartCapture.detected(at: point, semantic: invalid, vision: vision), larger)
        XCTAssertEqual(scans, 1)
        XCTAssertNil(SmartCapture.detected(at: point, semantic: []) { [] })
    }

    func testEqualAreaKeepsFirstCandidateAndLargerSemanticRegionWins() {
        let first = CGRect(x: 0.125, y: 0.25, width: 0.5, height: 0.5)
        let second = first.offsetBy(dx: 0.125, dy: 0)
        let larger = CGRect(x: 0.125, y: 0.125, width: 0.75, height: 0.75)
        let point = CGPoint(x: 0.5, y: 0.5)
        let tied = [CaptureCandidate(rect: first, semantic: true), .init(rect: second, semantic: true)]
        XCTAssertEqual(SmartCapture.detected(at: point, candidates: tied), first)
        XCTAssertEqual(SmartCapture.detected(at: point, candidates: tied + [.init(rect: larger, semantic: true)]), larger)
    }

    func testSymmetricBordersAndPointerProtection() {
        let width = 100, height = 80
        var pixels = [UInt8](repeating: 14, count: width * height)
        for y in 6..<74 {
            for x in 0..<width { pixels[y * width + x] = (8..<92).contains(x) ? 128 : 242 }
        }
        func trim(_ point: CGPoint) -> Viewport {
            SmartCapture.trimLetterbox(pixels, width: width, height: height, selection: .full, point: point)
        }
        let center = CGPoint(x: 0.5, y: 0.5)
        let expected = Viewport(rect: CGRect(x: 0.08, y: 0.075, width: 0.84, height: 0.85))
        XCTAssertEqual(trim(center), expected)
        XCTAssertEqual(trim(CGPoint(x: 0.01, y: 0.5)), .full)
        pixels[98] = 15
        XCTAssertEqual(trim(center), expected, "One outlier in a 100-pixel row is allowed.")
        pixels[1] = 255
        XCTAssertEqual(trim(center).rect.height, 1, "Two outliers must prevent vertical cropping.")
    }

    func testBlankAsymmetricAndShortBuffersRemainUncropped() {
        let point = CGPoint(x: 0.5, y: 0.5)
        func trim(_ pixels: [UInt8]) -> Viewport {
            SmartCapture.trimLetterbox(pixels, width: 101, height: 60, selection: .full, point: point)
        }
        XCTAssertEqual(trim([]), .full)
        XCTAssertEqual(trim([UInt8](repeating: 0, count: 101 * 60)), .full)
        var pixels = [UInt8](repeating: 255, count: 101 * 60)
        for y in 2..<51 {
            for x in 0..<101 { pixels[y * 101 + x] = 130 }
        }
        XCTAssertEqual(trim(pixels), .full)
    }
}
