#if os(macOS)
import AppKit
import CoreVideo
import CoreImage
import IOSurface
import Metal
import QuartzCore
import IceCore
import OSLog

@MainActor
private final class FrameRenderer {
    private static weak var active: FrameRenderer?
    static func shared() -> FrameRenderer? {
        if let active { return active }
        let renderer = FrameRenderer()
        active = renderer
        return renderer
    }
    let device: MTLDevice
    let commands: MTLCommandQueue
    let context: CIContext
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    private init?() {
        guard let gpu = MTLCreateSystemDefaultDevice(), let queue = gpu.makeCommandQueue() else {
            return nil
        }
        device = gpu
        commands = queue
        context = CIContext(mtlDevice: gpu, options: [.cacheIntermediates: false])
    }
}

@MainActor
final class FrameView: NSView {
    private static let log = Logger(subsystem: "org.icescreen.app", category: "FrameRenderer")
    struct Enhancement: Equatable, Sendable {
        var enabled = false
        var contrast = Preferences().contrastStrength
        var sharpness = Preferences().sharpnessStrength

        func image(from source: CIImage, at size: CGSize) -> CIImage {
            var image = source
            if enabled && contrast > 0 {
                image = image.applyingFilter("CIColorControls", parameters: [kCIInputContrastKey: 1 + 0.4 * contrast])
            }
            if enabled && sharpness > 0 {
                image = image.applyingFilter("CISharpenLuminance", parameters: [kCIInputSharpnessKey: 1.3 * sharpness])
            }
            return image.transformed(by: CGAffineTransform(scaleX: size.width / image.extent.width,
                                                           y: size.height / image.extent.height))
        }
    }
    private var metalLayer: CAMetalLayer?
    private var renderer: FrameRenderer?
    private var captureSurface: IOSurfaceRef?
    private var current: CVPixelBuffer?
    private var stillFrame: AppearancePreviewFrame?
    #if PANEL_EVENT_DIAGNOSTICS
    var simulateStillRenderFailure = false
    var simulateMetalUnavailable = false
    #endif
    private let inFlight = RenderSlots()
    private var frameGeneration = 0
    private var renderPending = false
    private static let retryDelays = [16, 64, 250]
    private var retryCount = 0
    private var metalUnavailableUntil: TimeInterval = 0
    private var renderRetry: Task<Void, Never>?
    private(set) var renderFailure: String?
    var transitionBackingScale: CGFloat? { didSet { updateSize() } }
    var onFirstFrameRendered: (() -> Void)?
    var onRenderFailure: (() -> Void)?
    var enhancement = Enhancement() { didSet { if oldValue != enhancement { render() } } }
    var enhanced: Bool {
        get { enhancement.enabled }
        set { enhancement.enabled = newValue }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer = CALayer()
        layer?.isOpaque = true
        layer?.contentsGravity = .resize
        layer?.actions = ["contents": NSNull()]
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func layout() { super.layout(); updateSize(); render() }
    override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); updateSize(); render() }

    private func updateSize() {
        guard let metalLayer else { return }
        let scale = transitionBackingScale ?? window?.backingScaleFactor ?? 2
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metalLayer.frame = layer?.bounds ?? bounds
        metalLayer.contentsScale = scale
        let pixels = CaptureSizing.pixels(points: bounds.size, scale: scale)
        if metalLayer.drawableSize != pixels { metalLayer.drawableSize = pixels }
        CATransaction.commit()
    }

    // ScreenCaptureKit supplies the final crop and size. Core Animation can composite
    // a tagged BGRA surface directly, without a second set of Metal drawables.
    func displayCapture(_ buffer: CVPixelBuffer) {
        stillFrame = nil
        displaySurface(buffer)
    }

    private func displaySurface(_ buffer: CVPixelBuffer) {
        let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue()
        if let surface, CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
           IOSurfaceCopyValue(surface, kIOSurfaceColorSpace) != nil || IOSurfaceCopyValue(surface, kIOSurfaceICCProfile) != nil {
            captureSurface = surface
        } else { captureSurface = nil }
        current = buffer
        // Replace the previous source immediately, even if enhancement takes
        // time or fails. Only the requested render should signal completion.
        if stillFrame != nil { layer?.contents = captureSurface }
        render()
    }

    func display(_ buffer: CVPixelBuffer) { stillFrame = nil; captureSurface = nil; current = buffer; render() }

    func displayStill(_ buffer: CVPixelBuffer) {
        frameGeneration += 1
        releaseMetal()
        renderFailure = nil
        stillFrame = AppearancePreviewFrame(buffer)
        displaySurface(buffer)
    }

    func redraw() { render() }
    func releaseFrame() {
        frameGeneration += 1
        current = nil
        stillFrame = nil
        captureSurface = nil
        layer?.contents = nil
        releaseMetal()
        renderFailure = nil
    }

    private func releaseMetal() {
        metalUnavailableUntil = 0
        retryCount = 0
        renderPending = false
        renderRetry?.cancel()
        renderRetry = nil
        metalLayer?.removeFromSuperlayer()
        metalLayer = nil
        renderer = nil
    }

    var renderingState: String {
        "windowVisible=\(window?.isVisible == true), windowAlpha=\(window?.alphaValue ?? 0), bounds=\(bounds), drawableSize=\(metalLayer?.drawableSize ?? .zero), pending=\(renderPending), error=\(renderFailure ?? "none")"
    }

    private func render() {
        guard let current, let window, window.isVisible, window.alphaValue > 0,
              bounds.width > 0, bounds.height > 0 else { return }
        let filtering = enhanced && (enhancement.contrast > 0 || enhancement.sharpness > 0)
        if let captureSurface, !filtering {
            if metalLayer != nil {
                frameGeneration += 1
                releaseMetal()
            }
            metalUnavailableUntil = 0
            renderFailure = nil
            presentContents(captureSurface)
            return
        }
        if let stillFrame {
            let scale = window.backingScaleFactor
            let size = CGSize(width: max(2, (bounds.width * scale).rounded()), height: max(2, (bounds.height * scale).rounded()))
            stillFrame.render(at: size, enhancement: enhancement) { [weak self, weak stillFrame, enhancement] image in
                guard let self, let stillFrame, self.stillFrame === stillFrame,
                      self.enhancement == enhancement, self.window?.isVisible == true else { return }
                #if PANEL_EVENT_DIAGNOSTICS
                let image = self.simulateStillRenderFailure ? nil : image
                #endif
                guard let image else {
                    self.layer?.contents = self.captureSurface
                    self.renderFailure = L10n.text("无法绘制外观预览。", "The appearance preview could not be rendered.")
                    self.onRenderFailure?()
                    return
                }
                self.renderFailure = nil
                self.presentContents(image)
            }
            return
        }
        if metalUnavailableUntil > 0, ProcessInfo.processInfo.systemUptime < metalUnavailableUntil {
            presentOriginal()
            return
        }
        #if PANEL_EVENT_DIAGNOSTICS
        if simulateMetalUnavailable { fallBackToOriginal(); return }
        #endif
        guard let renderer = self.renderer ?? FrameRenderer.shared() else {
            fallBackToOriginal()
            return
        }
        self.renderer = renderer
        if metalLayer == nil {
            let metal = CAMetalLayer()
            metal.device = renderer.device
            metal.pixelFormat = .bgra8Unorm
            metal.framebufferOnly = false
            metal.maximumDrawableCount = 2
            layer?.addSublayer(metal)
            metalLayer = metal
            updateSize()
        }
        guard let metalLayer else { return }
        let opaque = layer?.isOpaque == true
        if metalLayer.isOpaque != opaque { metalLayer.isOpaque = opaque }
        guard renderRetry == nil else { return }
        guard inFlight.tryBegin() else { renderPending = true; return }
        guard let drawable = metalLayer.nextDrawable(), let command = renderer.commands.makeCommandBuffer() else {
            _ = inFlight.finish()
            guard retryCount < Self.retryDelays.count else { fallBackToOriginal(); return }
            let delay = Self.retryDelays[retryCount]
            retryCount += 1
            renderPending = true
            renderRetry = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                guard let self else { return }
                self.renderRetry = nil
                if self.renderPending { self.render() }
            }
            return
        }
        retryCount = 0
        metalUnavailableUntil = 0
        renderPending = false
        renderFailure = nil
        if layer?.contents != nil { layer?.contents = nil }
        let target = metalLayer.drawableSize
        let image = enhancement.image(from: CIImage(cvPixelBuffer: current), at: target)
        renderer.context.render(image, to: drawable.texture, commandBuffer: command,
                                bounds: CGRect(origin: .zero, size: target), colorSpace: renderer.colorSpace)
        let slots = inFlight
        let generation = frameGeneration
        let notifyFirstFrame = onFirstFrameRendered != nil
        command.addCompletedHandler { [weak self] command in
            let retry = slots.finish()
            let completed = command.status == .completed
            guard !completed || retry || notifyFirstFrame else { return }
            let failure = completed ? nil : (command.error?.localizedDescription
                ?? "Metal command ended with status \(command.status.rawValue).")
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if let failure {
                    if self.frameGeneration == generation {
                        self.fallBackToOriginal()
                    }
                    Self.log.error("Frame rendering failed: \(failure, privacy: .public)")
                } else if notifyFirstFrame { self.notifyRenderedFrame(generation) }
                if retry && self.renderPending { self.render() }
            }
        }
        command.present(drawable)
        command.commit()
    }

    private func fallBackToOriginal() {
        frameGeneration += 1
        releaseMetal()
        // Retry only when a new frame or redraw arrives after the cooldown.
        metalUnavailableUntil = ProcessInfo.processInfo.systemUptime + 2
        presentOriginal()
    }

    private func presentOriginal() {
        if let current, CVPixelBufferGetPixelFormatType(current) == kCVPixelFormatType_32BGRA,
           let surface = CVPixelBufferGetIOSurface(current)?.takeUnretainedValue() {
            presentContents(surface)
        } else if renderFailure == nil {
            renderFailure = L10n.text("无法绘制捕获画面。", "The captured frame could not be rendered.")
            onRenderFailure?()
        }
    }

    private func presentContents(_ contents: AnyObject) {
        guard onFirstFrameRendered != nil else { layer?.contents = contents; return }
        let generation = frameGeneration
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { [weak self] in
            Task { @MainActor in self?.notifyRenderedFrame(generation) }
        }
        layer?.contents = contents
        CATransaction.commit()
    }

    private func notifyRenderedFrame(_ generation: Int) {
        guard frameGeneration == generation else { return }
        let callback = onFirstFrameRendered
        onFirstFrameRendered = nil
        callback?()
    }
}
#endif
