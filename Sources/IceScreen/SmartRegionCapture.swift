#if os(macOS)
import AppKit
import ApplicationServices
import ScreenCaptureKit
import Vision
import IceCore

enum SmartRegionCapture {
    @MainActor static func detect(source: SCWindow, at point: CGPoint) async throws -> Viewport {
        let normalized = SmartCapture.normalized(point, in: source.frame)
        let semantic = try await accessibleRegions(pid: source.owningApplication?.processID, frame: source.frame, at: point)
        try Task.checkCancellation()
        let config = SCStreamConfiguration()
        let scale = min(1, 1280 / max(source.frame.width, source.frame.height))
        config.width = max(2, Int(source.frame.width * scale))
        config.height = max(2, Int(source.frame.height * scale))
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        let image = try await SCScreenshotManager.captureImage(
            contentFilter: SCContentFilter(desktopIndependentWindow: source), configuration: config)
        try Task.checkCancellation()
        return try await analyze(image, at: normalized, semantic: semantic)
    }

    // Nonisolated async work inherits cancellation and runs off the main actor.
    private static func analyze(_ image: CGImage, at normalized: CGPoint, semantic: [CaptureCandidate]) async throws -> Viewport {
        try Task.checkCancellation()
        let region = try SmartCapture.detected(at: normalized, semantic: semantic) {
            let request = VNDetectRectanglesRequest()
            request.maximumObservations = 24
            request.minimumConfidence = 0.65
            request.minimumAspectRatio = 0.08
            request.maximumAspectRatio = 1
            request.minimumSize = 0.06
            request.quadratureTolerance = 8
            try VNImageRequestHandler(cgImage: image).perform([request])
            return (request.results ?? []).map { CaptureCandidate(rect: SmartCapture.fromVision($0.boundingBox)) }
        }
        try Task.checkCancellation()
        guard let region else { return SmartCapture.select(at: normalized, candidates: []) }
        return trimLetterbox(image, selection: Viewport(rect: region), point: normalized)
    }

    private static func accessibleRegions(pid: pid_t?, frame: CGRect, at point: CGPoint) async throws -> [CaptureCandidate] {
        try Task.checkCancellation()
        guard AXIsProcessTrusted(), let pid else { return [] }
        let root = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root, 0.08)
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(root, Float(point.x), Float(point.y), &element) == .success else { return [] }
        let roles: Set<String> = ["AXImage", "AXVideo", "AXTable", "AXTextArea"]
        var result: [CaptureCandidate] = []
        for _ in 0..<8 {
            try Task.checkCancellation()
            guard let current = element else { break }
            AXUIElementSetMessagingTimeout(current, 0.08)
            var role: CFTypeRef?, position: CFTypeRef?, size: CFTypeRef?, parent: CFTypeRef?
            AXUIElementCopyAttributeValue(current, kAXRoleAttribute as CFString, &role)
            if roles.contains(role as? String ?? "") {
                AXUIElementCopyAttributeValue(current, kAXPositionAttribute as CFString, &position)
                AXUIElementCopyAttributeValue(current, kAXSizeAttribute as CFString, &size)
                if let position, let size, CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() {
                    var p = CGPoint.zero, s = CGSize.zero
                    if AXValueGetValue(unsafeBitCast(position, to: AXValue.self), .cgPoint, &p),
                       AXValueGetValue(unsafeBitCast(size, to: AXValue.self), .cgSize, &s) {
                        let rect = CGRect(origin: SmartCapture.normalized(p, in: frame),
                                          size: CGSize(width: s.width / frame.width, height: s.height / frame.height))
                        result.append(.init(rect: rect, semantic: true))
                    }
                }
            }
            guard AXUIElementCopyAttributeValue(current, kAXParentAttribute as CFString, &parent) == .success,
                  let parent, CFGetTypeID(parent) == AXUIElementGetTypeID() else { break }
            element = unsafeBitCast(parent, to: AXUIElement.self)
        }
        return result
    }

    private static func trimLetterbox(_ image: CGImage, selection: Viewport, point: CGPoint) -> Viewport {
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height)
        let drawn = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return selection }
        return SmartCapture.trimLetterbox(pixels, width: width, height: height, selection: selection, point: point)
    }
}
#endif
