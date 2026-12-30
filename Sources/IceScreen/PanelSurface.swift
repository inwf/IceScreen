#if os(macOS)
import AppKit
import SwiftUI
import IceCore

@MainActor
final class PanelSurface: NSView {
    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    let frameView = FrameView(frame: .zero)
    private let input = PanelInput(frame: .zero)
    private let resizeInput = PanelResizeHandle(frame: .zero)
    private let chromeState = PanelChromeState()
    var sourceAppName: String? {
        didSet {
            chromeState.value.sourceAppName = sourceAppName
            updateHint()
        }
    }
    private var controls: PanelChromeHost?
    private let dim = PanelDimView()
    private var statusMessage: String?
    private var tracking: NSTrackingArea?
    private(set) var isHovered = false
    private var detectionEnabled = false
    private var idle = false
    var onContentClick: (() -> Void)? { didSet { input.onClick = onContentClick } }
    var showHints = true { didSet { updateHint() } }
    var triggerLabel = "fn" { didSet { updateHint() } }
    var clickToFocus = true { didSet { updateHint() } }
    var previewEnabled = true { didSet { updateHint() } }
    var dimOnHover = true { didSet { updateHint() } }
    var hoverBlur: Double = Preferences().hoverBlur { didSet { dim.strength = hoverBlur } }
    weak var owner: CaptureSession? { didSet { input.owner = owner; resizeInput.owner = owner } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.cornerRadius = 12
        clipsToBounds = false
        layer?.masksToBounds = false
        frameView.layer?.cornerRadius = 12
        frameView.layer?.masksToBounds = true
        dim.wantsLayer = true
        dim.layer?.cornerRadius = 12
        dim.layer?.masksToBounds = true
        addSubview(frameView)
        addSubview(input)
        addSubview(dim)
        addSubview(resizeInput)
        chromeState.perform = { [weak self] action in self?.perform(action) }
        chromeState.seek = { [weak self] in self?.owner?.mediaAction(.seek($0)) }
        chromeState.seeking = { [weak self] active in
            if active { self?.owner?.beginInteraction() } else { self?.owner?.endInteraction() }
        }
        updateHint()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }
    func applyAppearance(_ value: Preferences, enhanced: Bool, updateDimming: Bool = true) {
        if chromeState.value.language != value.language {
            chromeState.value.language = value.language
            resizeInput.updateLocalization()
            updateHint()
        }
        if layer?.cornerRadius != CGFloat(value.cornerRadius) {
            layer?.cornerRadius = value.cornerRadius
            frameView.layer?.cornerRadius = value.cornerRadius
            dim.layer?.cornerRadius = value.cornerRadius
        }
        frameView.enhancement = .init(enabled: enhanced, contrast: value.contrastStrength, sharpness: value.sharpnessStrength)
        if showHints != value.showHoverHints { showHints = value.showHoverHints }
        if updateDimming, dimOnHover != value.dimOnHover { dimOnHover = value.dimOnHover }
        if hoverBlur != value.hoverBlur { hoverBlur = value.hoverBlur }
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard tracking == nil else { return }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect,
                                                       .enabledDuringMouseDrag], owner: self)
        tracking = area
        addTrackingArea(area)
    }
    override func mouseEntered(with event: NSEvent) { owner?.pointerMoved(to: NSEvent.mouseLocation) }
    override func mouseExited(with event: NSEvent) { owner?.pointerMoved(to: NSEvent.mouseLocation) }
    override func layout() {
        super.layout()
        frameView.frame = bounds
        input.frame = frameView.frame
        dim.frame = bounds
        controls?.frame = bounds
        let resize = chromeState.regions(in: bounds.size).first { $0.id == .resize }
        resizeInput.frame = resize?.frame ?? .zero
        resizeInput.isHidden = resize == nil
    }
    private func updateControls() {
        var value = chromeState.value
        value.hovered = isHovered
        value.detection = detectionEnabled
        value.idle = idle
        value.showHints = showHints
        value.clickToFocus = clickToFocus
        value.previewEnabled = previewEnabled
        value.message = statusMessage
        if let owner {
            value.fps = owner.fps
            value.changeDetection = owner.changeDetection
            value.threshold = owner.changeDetection ? owner.changeSeconds : owner.idleSeconds
            value.zoomed = owner.viewport.magnification > 1.001
            value.media = owner.mediaSnapshot
            value.mediaSeek = owner.mediaSeekEnabled
            value.stageInactive = owner.stageInactive
        }
        // An ordinary panel can display its first frame without loading SwiftUI.
        if controls == nil && (value.hovered || value.detection || value.message != nil) {
            let host = PanelChromeHost(state: chromeState)
            controls = host
            host.frame = bounds
            addSubview(host)
        }
        if value != chromeState.value {
            needsLayout = true
            if value.hovered != chromeState.value.hovered && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                withAnimation(.easeInOut(duration: 0.16)) { chromeState.value = value }
            } else { chromeState.value = value }
        }
    }
    func update(idle: Bool, detection: Bool, message: String?) {
        detectionEnabled = detection
        self.idle = idle
        statusMessage = message ?? (idle ? L10n.text("内容暂时没有变化", "Content is currently idle") : nil)
        updateControls()
    }
    func setHovered(_ value: Bool) {
        guard isHovered != value else { return }
        isHovered = value
        updateHint()
    }

    private func updateHint() {
        updateControls()
        dim.setVisible(isHovered && dimOnHover)
        input.toolTip = sourceAppName ?? ((clickToFocus ? L10n.text("单击切换来源与上一个窗口 · ", "Click to switch between the source and previous window · ") : "") + L10n.text("双击返回并关闭 · 双击 \(triggerLabel) 切换自动隐藏 · Delete 关闭", "Double-click to focus & close · Double-tap \(triggerLabel) to toggle auto-hide · Delete to close"))
        needsLayout = true
    }
    override func hitTest(_ point: NSPoint) -> NSView? {
        target(at: convert(point, from: superview))
    }
    func target(atWindowPoint point: NSPoint) -> NSView? {
        target(at: convert(point, from: nil))
    }
    func cancelGesture() { input.cancelGesture(); owner?.endMagnification() }
    func control(atWindowPoint point: NSPoint) -> PanelAction? {
        guard let controls else { return nil }
        return controls.region(at: controls.convert(point, from: nil))?.id
    }
    private func target(at local: NSPoint) -> NSView? {
        guard !isHidden, bounds.contains(local) else { return nil }
        guard let controls else { return input }
        layoutSubtreeIfNeeded()
        if controls.region(at: controls.convert(local, from: self))?.id == .resize { return resizeInput }
        return controls.hitTest(local) ?? input
    }
    private func perform(_ action: PanelAction) {
        switch action {
        case .close: owner?.close()
        case .frameRate: owner?.showFrameRateMenu()
        case .threshold: owner?.showThresholdMenu()
        case .detection: showDetectionMenu()
        case .resize: break
        case .playPause: owner?.mediaAction(.toggle)
        case .previousTrack: owner?.mediaAction(.previous)
        case .nextTrack: owner?.mediaAction(.next)
        case .seek: break
        case .returnSource: owner?.focusSource()
        }
    }
    @objc private func showDetectionMenu() {
        owner?.beginInteraction()
        defer { owner?.endInteraction() }
        guard let rect = chromeState.regions(in: bounds.size).first(where: { $0.id == .detection })?.frame else { return }
        owner?.detectionMenu().popUp(positioning: nil, at: CGPoint(x: rect.minX, y: rect.maxY + 4), in: self)
    }
}

final class PanelDimView: NSView {
    override var isFlipped: Bool { true }
    private var top: NSHostingView<PanelEdgeScrim>?
    private var bottom: NSHostingView<PanelEdgeScrim>?
    var strength: Double = Preferences().hoverBlur {
        didSet {
            guard strength != oldValue else { return }
            top?.rootView = PanelEdgeScrim(top: true, strength: strength)
            bottom?.rootView = PanelEdgeScrim(top: false, strength: strength)
        }
    }
    func setVisible(_ visible: Bool) {
        if visible, top == nil {
            let top = NSHostingView(rootView: PanelEdgeScrim(top: true, strength: strength))
            let bottom = NSHostingView(rootView: PanelEdgeScrim(top: false, strength: strength))
            top.sizingOptions = []
            bottom.sizingOptions = []
            self.top = top
            self.bottom = bottom
            addSubview(top)
            addSubview(bottom)
            needsLayout = true
        }
        isHidden = !visible
    }
    override func layout() {
        super.layout()
        let height = min(52, bounds.height * 0.25)
        top?.frame = CGRect(x: 0, y: 0, width: bounds.width, height: height)
        bottom?.frame = CGRect(x: 0, y: bounds.height - height, width: bounds.width, height: height)
    }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

@MainActor
final class PanelInput: NSControl {
    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    weak var owner: CaptureSession?
    var onClick: (() -> Void)?
    private var start: CGPoint?
    private var moving = false
    private var clickGesture = PanelClickGesture()
    private var interacting = false
    private var doubleClick = false
    private var resetOnDoubleClick = false
    private var dragEvent: NSEvent?
    private var selection: CGRect?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var acceptsFirstResponder: Bool { false }
    override var needsPanelToBecomeKey: Bool { false }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        cancelGesture()
        dragEvent = event
        clickGesture.begin(at: event.locationInWindow)
        doubleClick = event.clickCount == 2
        if doubleClick { owner?.cancelPendingReturn() }
        resetOnDoubleClick = event.modifierFlags.contains(.command)
        owner?.beginInteraction()
        interacting = true
        if event.clickCount == 2 {
            moving = false
        } else if event.modifierFlags.contains(.command) {
            start = convert(event.locationInWindow, from: nil)
        } else { moving = true }
        guard interacting else { return }
        defer { cancelGesture() }
        // 在非激活面板内跟踪完整手势；移动和框选不会触发单击。
        window.trackEvents(matching: [.leftMouseDragged, .leftMouseUp], timeout: 0.1, mode: .eventTracking) { next, stop in
            guard self.interacting, window.isVisible, !window.ignoresMouseEvents else {
                stop.pointee = true
                return
            }
            guard let next else {
                if NSEvent.pressedMouseButtons & 1 == 0 { stop.pointee = true }
                return
            }
            if next.type == .leftMouseUp {
                self.mouseUp(with: next)
                stop.pointee = true
            } else {
                self.mouseDragged(with: next)
                if !self.interacting { stop.pointee = true }
            }
        }
    }
    override func mouseDragged(with event: NSEvent) {
        guard clickGesture.move(to: event.locationInWindow) else { return }
        if moving {
            moving = false
            defer { cancelGesture() }
            if let dragEvent { window?.performDrag(with: dragEvent) }
            return
        }
        guard let start else { return }
        let end = convert(event.locationInWindow, from: nil)
        selection = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                           width: abs(end.x - start.x), height: abs(end.y - start.y)).intersection(bounds)
        needsDisplay = true
    }
    override func mouseUp(with event: NSEvent) {
        defer { cancelGesture() }
        if clickGesture.end(at: event.locationInWindow), start == nil {
            if doubleClick { owner?.doubleClicked(reset: resetOnDoubleClick) }
            else { onClick?() }
        }
        guard let selection, selection.width >= 6, selection.height >= 6, let owner else { return }
        owner.setViewport(owner.viewport.selecting(CGRect(x: selection.minX / bounds.width,
            y: selection.minY / bounds.height, width: selection.width / bounds.width, height: selection.height / bounds.height)))
    }

    func cancelGesture() {
        clickGesture.cancel()
        start = nil; moving = false; dragEvent = nil; selection = nil
        needsDisplay = true
        if interacting { interacting = false; owner?.endInteraction() }
    }
    override func scrollWheel(with event: NSEvent) {
        guard let owner else { return }
        if event.modifierFlags.contains(.command) {
            let point = convert(event.locationInWindow, from: nil)
            owner.setViewport(owner.viewport.zoomed(by: exp(Double(event.scrollingDeltaY) * 0.015),
                around: CGPoint(x: point.x / bounds.width, y: point.y / bounds.height)))
        } else {
            let multiplier = event.hasPreciseScrollingDeltas ? 1.0 : 12.0
            owner.setViewport(owner.viewport.panned(x: -Double(event.scrollingDeltaX) * multiplier / bounds.width,
                                                    y: -Double(event.scrollingDeltaY) * multiplier / bounds.height))
        }
    }
    override func magnify(with event: NSEvent) {
        owner?.magnify(with: event)
    }
    override func rightMouseDown(with event: NSEvent) {
        guard let menu = owner?.makeMenu() else { return }
        owner?.beginInteraction()
        defer { owner?.endInteraction() }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }
    override func draw(_ dirtyRect: NSRect) {
        if let selection {
            CaptureSelectionStyle.color.withAlphaComponent(0.18).setFill(); selection.fill()
            CaptureSelectionStyle.color.setStroke(); NSBezierPath(rect: selection).stroke()
        }
    }
}
#endif
