#if os(macOS)
import AppKit

enum CaptureSelectionStyle {
    static let color = NSColor(srgbRed: 150.0 / 255, green: 156.0 / 255, blue: 213.0 / 255, alpha: 1)

    static func makeOutline() -> CALayer {
        let outline = CALayer()
        outline.borderColor = color.cgColor
        outline.borderWidth = 2
        return outline
    }
}
#endif
