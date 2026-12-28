import XCTest
import IceCore

final class AppearancePreviewSizingTests: XCTestCase {
    func testThumbnailsFitTheRetinaPreviewAfterOrientation() {
        for orientation in 1...4 {
            XCTAssertEqual(AppearancePreviewSizing.thumbnailLimit(width: 1600, height: 800, orientation: orientation), 640)
        }
        for orientation in 5...8 {
            XCTAssertEqual(AppearancePreviewSizing.thumbnailLimit(width: 1600, height: 800, orientation: orientation), 360)
        }
        XCTAssertEqual(AppearancePreviewSizing.thumbnailLimit(width: 3000, height: 3000, orientation: 1), 360)
        XCTAssertEqual(AppearancePreviewSizing.thumbnailLimit(width: 4000, height: 3000, orientation: 1), 480)
    }

    func testSmallImagesAndMissingDimensions() {
        XCTAssertEqual(AppearancePreviewSizing.thumbnailLimit(width: 120, height: 80, orientation: 1), 120)
        XCTAssertEqual(AppearancePreviewSizing.thumbnailLimit(width: 0, height: 0, orientation: 1), 640)
    }
}
