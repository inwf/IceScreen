#if os(macOS)
import AppKit
import ScreenCaptureKit
import CoreImage
import IOSurface
import Metal
import QuartzCore
import IceCore
import OSLog

final class FrameMailbox: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: CVPixelBuffer?
    private var pending = false
    private var enabled = true
    var deliver: ((CVPixelBuffer) -> Void)?

    func submit(_ buffer: CVPixelBuffer) {
        lock.lock()
        guard enabled else { lock.unlock(); return }
        latest = buffer
        let schedule = !pending
        pending = true
        lock.unlock()
        if schedule { DispatchQueue.main.async { [weak self] in self?.drain() } }
    }

    private func drain() {
        lock.lock()
        let buffer = latest
        latest = nil
        pending = false
        lock.unlock()
        if let buffer { deliver?(buffer) }
    }

    func setEnabled(_ value: Bool) {
        lock.lock()
        enabled = value
        if !value { latest = nil }
        lock.unlock()
    }
}

final class StreamOutput: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let mailbox = FrameMailbox()
    let queue = DispatchQueue(label: "org.icescreen.frames", qos: .userInteractive)
    var onActivity: ((Bool) -> Void)?
    var onFailure: ((SCStream, Error) -> Void)?
    private var detectIdle = false
    private var lastFrame: CVPixelBuffer?
    private var running = false
    private var lastSample: TimeInterval = 0
    private var detector = IdleDetector(threshold: 0.5)

    func configureIdle(_ enabled: Bool, sensitive: Bool = false) {
        queue.async { [self] in
            detectIdle = enabled
            detector.sensitive = sensitive
            detector.reset()
            lastSample = 0
            if enabled, running, let lastFrame { sample(lastFrame, at: ProcessInfo.processInfo.systemUptime) }
        }
    }

    func setRunning(_ value: Bool) {
        queue.async { [self] in running = value; detector.reset(); lastSample = 0; lastFrame = nil }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { [weak self] in self?.onFailure?(stream, error) }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard running, type == .screen, let buffer = Self.completeFrame(sampleBuffer) else { return }
        acceptFrame(buffer)
    }

    static func completeFrame(_ sampleBuffer: CMSampleBuffer) -> CVPixelBuffer? {
        // Read just the status without bridging all attachment keys and dirty rectangles.
        guard sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false),
              let frameInfo = (attachments as NSArray).firstObject as? NSDictionary,
              let rawStatus = frameInfo[SCStreamFrameInfo.status.rawValue] as? Int,
              rawStatus == SCFrameStatus.complete.rawValue else { return nil }
        return sampleBuffer.imageBuffer
    }

    // 由帧队列调用；保留一个缓冲区以便在静止画面上开启检测时建立基准。
    func acceptFrame(_ buffer: CVPixelBuffer) {
        guard running else { return }
        mailbox.submit(buffer)
        lastFrame = buffer
        guard detectIdle else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastSample >= 1 else { return }
        sample(buffer, at: now)
    }

    private func sample(_ buffer: CVPixelBuffer, at now: TimeInterval) {
        lastSample = now
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let bytes = UnsafeRawBufferPointer(start: base, count: height * stride)
        let values = IdleDetector.luminanceSamples(fromBGRA: bytes, width: width, height: height,
                                                  bytesPerRow: stride, sensitive: detector.sensitive)
        _ = detector.observe(values, at: now)
        if detector.didChange {
            let initial = detector.isInitialSample
            DispatchQueue.main.async { [weak self] in self?.onActivity?(initial) }
        }
    }
}

@MainActor
final class CapturePipeline {
    let source: SCWindow
    let output = StreamOutput()
    private let filter: SCContentFilter
    private var stream: SCStream?
    private var running = false
    private var desiredRunning = false
    private var revision = 0
    private var desiredConfig: SCStreamConfiguration?
    private var worker: Task<Void, Never>?
    private var disposed = false
    private var appliedRevision = -1
    private var lastConfiguration: ConfigurationKey?
    var onError: ((Error) -> Void)?

    private struct ConfigurationKey: Equatable {
        let viewport: Viewport
        let sourceSize: CGSize
        let pixels: CGSize
        let fps: Int
    }

    init(source: SCWindow) {
        self.source = source
        self.filter = SCContentFilter(desktopIndependentWindow: source)
        output.onFailure = { [weak self] stoppedStream, error in
            guard let self, !self.disposed, self.stream === stoppedStream else { return }
            self.running = false
            self.desiredRunning = false
            self.stream = nil
            self.appliedRevision = -1
            self.output.setRunning(false)
            self.output.mailbox.setEnabled(false)
            self.onError?(error)
        }
    }

    func configure(viewport: Viewport, sourceSize: CGSize, size: CGSize, scale: Double, fps: Int) {
        guard !disposed else { return }
        let pixels = CaptureSizing.pixels(points: size, scale: scale)
        let key = ConfigurationKey(viewport: viewport, sourceSize: sourceSize, pixels: pixels, fps: fps)
        guard lastConfiguration != key else { return }
        lastConfiguration = key
        let config = SCStreamConfiguration()
        config.width = Int(pixels.width)
        config.height = Int(pixels.height)
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        config.queueDepth = 3
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = false
        config.capturesAudio = false
        config.ignoreShadowsSingleWindow = true
        config.scalesToFit = true
        config.sourceRect = viewport == .full ? .zero : viewport.sourceRect(in: sourceSize)
        desiredConfig = config
        revision += 1
        reconcile()
    }

    func setRunning(_ value: Bool) {
        guard !disposed else { return }
        guard desiredRunning != value else { return }
        desiredRunning = value
        output.setRunning(value)
        output.mailbox.setEnabled(value)
        reconcile()
    }

    func close() {
        disposed = true
        desiredRunning = false
        output.setRunning(false)
        output.mailbox.setEnabled(false)
        output.mailbox.deliver = nil
        output.onActivity = nil
        reconcile()
    }

    private func reconcile() {
        guard worker == nil else { return }
        worker = Task { [self] in
            defer { worker = nil }
            do {
                while true {
                    if !desiredRunning {
                        if running, let stream {
                            try await stream.stopCapture()
                            running = false
                        }
                        stream = nil
                        appliedRevision = -1
                        if !desiredRunning { break }
                    }
                    guard let config = desiredConfig else { break }
                    let currentRevision = revision
                    if stream == nil {
                        let newStream = SCStream(filter: filter, configuration: config, delegate: output)
                        try newStream.addStreamOutput(output, type: .screen, sampleHandlerQueue: output.queue)
                        stream = newStream
                        appliedRevision = currentRevision
                    } else if appliedRevision != currentRevision {
                        try await stream?.updateConfiguration(config)
                        appliedRevision = currentRevision
                    }
                    if !running, desiredRunning {
                        if let starting = stream {
                            try await starting.startCapture()
                            running = stream === starting
                        }
                    }
                    if desiredRunning == running, appliedRevision == revision { break }
                }
            } catch {
                desiredRunning = false
                output.setRunning(false)
                output.mailbox.setEnabled(false)
                let failedStream = stream
                stream = nil
                appliedRevision = -1
                if running, let failedStream {
                    do { try await failedStream.stopCapture() }
                    catch { if !disposed { onError?(error) } }
                }
                running = false
                if !disposed { onError?(error) }
            }
        }
    }
}

@MainActor
private final class FrameRenderer {
    private static weak var active: FrameRenderer?
    static func shared() -> FrameRenderer {
        if let active { return active }
        let renderer = FrameRenderer()
        active = renderer
        return renderer
    }
    let device: MTLDevice
    let commands: MTLCommandQueue
    let context: CIContext
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    private init() {
        guard let gpu = MTLCreateSystemDefaultDevice(), let queue = gpu.makeCommandQueue() else {
            fatalError("IceScreen requires a Metal-capable Mac.")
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
    #endif
    private let inFlight = RenderSlots()
    private var frameGeneration = 0
    private var renderPending = false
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
        metalLayer.drawableSize = CGSize(width: max(2, bounds.width * scale), height: max(2, bounds.height * scale))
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
        let renderer = self.renderer ?? FrameRenderer.shared()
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
        if layer?.contents != nil { layer?.contents = nil }
        guard inFlight.tryBegin() else { renderPending = true; return }
        guard let drawable = metalLayer.nextDrawable(), let command = renderer.commands.makeCommandBuffer() else {
            _ = inFlight.finish()
            renderPending = true
            if renderRetry == nil {
                renderRetry = Task { [weak self] in
                    do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
                    guard let self else { return }
                    self.renderRetry = nil
                    if self.renderPending { self.render() }
                }
            }
            return
        }
        renderPending = false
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
                        self.renderFailure = failure
                        self.onRenderFailure?()
                    }
                    Self.log.error("Frame rendering failed: \(failure, privacy: .public)")
                } else if notifyFirstFrame { self.notifyRenderedFrame(generation) }
                if retry && self.renderPending { self.render() }
            }
        }
        command.present(drawable)
        command.commit()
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
