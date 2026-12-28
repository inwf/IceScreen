import Foundation

public enum AppearancePreviewSizing {
    public static let maximumSize = CGSize(width: 320, height: 180)

    /// ImageIO takes a single longest-edge limit, even for rotated images.
    /// Fit the displayed orientation into the preview at Retina resolution.
    public static func thumbnailLimit(width: Int, height: Int, orientation: Int) -> Int {
        let swapsAxes = (5...8).contains(orientation)
        let w = CGFloat(swapsAxes ? height : width)
        let h = CGFloat(swapsAxes ? width : height)
        let box = maximumSize
        guard w > 0, h > 0 else { return Int(box.width * 2) }
        let scale = min(1, box.width * 2 / w, box.height * 2 / h)
        return Int((max(w, h) * scale).rounded())
    }
}
