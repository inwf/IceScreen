#if os(macOS)
import AppKit
import Combine
import ScreenCaptureKit
import SwiftUI
import OSLog
import ApplicationServices
import IceCore

@MainActor
final class CaptureSession: NSObject, ObservableObject, Identifiable, NSWindowDelegate {
    private static let interactionLog = Logger(subsystem: "org.icescreen.app", category: "PanelInteraction")
    let id = UUID()
    var regionNumber: Int?
    var captureIntent: PanelCaptureIntent { regionNumber == nil ? .window : .region }
    var menuTitle: String {
        let base = appName + " — " + title
        guard let regionNumber else { return base }
        return base + " · " + L10n.text("区域 \(regionNumber)", "Region \(regionNumber)")
    }
    let source: SCWindow
    let focusTarget: SourceWindowTarget
    private(set) var pipeline: CapturePipeline
    let panel: FloatingPanel
    let surface: PanelSurface
    @Published private(set) var fps: Int
    @Published private(set) var viewport: Viewport
    @Published private var visibility = PanelVisibility()
    var paused: Bool { visibility.paused }
    var autoHidden: Bool { visibility.automaticallyHidden }
    @Published private(set) var idle = false
    private let settings: SettingsStore
    private var autoHideSubscription: AnyCancellable?
    @Published private(set) var autoHide: Bool {
        didSet {
            pointerMoved(to: NSEvent.mouseLocation)
            updateStatus()
        }
    }
    @Published var idleDetection: Bool { didSet { configureDetection() } }
    @Published var changeDetection: Bool { didSet { configureDetection() } }
    @Published var sensitiveDetection: Bool { didSet { configureDetection() } }
    @Published var enhanced: Bool { didSet { surface.frameView.enhanced = enhanced } }
    @Published private(set) var failure: String?
    var idleSeconds: Double
    var changeSeconds: Double
    var onDetection: ((DetectionEvent) -> Void)?
    var onDetectionEnabled: (() -> Void)?
    var onClose: ((CaptureSession) -> Void)?
    var onFocus: ((SourceWindowTarget) async throws -> Void)?
    var onPreview: (() -> Void)?
    var onFrameRate: ((String, Int) -> Void)?
    var onResize: ((Double) -> Void)?
    var onChange: (() -> Void)?
    var onMedia: ((MediaRequest) -> Void)?
    private(set) var hasCapturedFrame = false
    private(set) var stageInactive = false
    private(set) var mediaSnapshot: MediaSnapshot?
    private var mediaEnabled = true
    private(set) var mediaSeekEnabled = true
    private var resizeTask: Task<Void, Never>?
    private var regionTransition: RegionCaptureTransition?
    private var focusTask: Task<Void, Never>?
    private var previousWindow: SourceWindowTarget?
    private var returnTask: Task<Void, Never>?
    private var closeAfterFocus = false
    private var closed = false
    private var userIsResizing = false
    private var sourceSize: CGSize
    private var lastGeometryCheck: TimeInterval = 0
    private var sourcePaused = false
    private var preserveOnSourceFocus = false
    private var clickToFocus = false
    private var panelOpacity = 1.0
    private var triggerLabel = "fn"
    private var interactionDepth = 0
    private var magnificationGesture = PinchZoomGesture()
    private var detection = ContentDetection()
    private var detectionSuspended = true
    private var detectedChangeUntil: TimeInterval = 0
    private let hint = PanelHintPresenter()
    var currentSourceSize: CGSize { sourceSize }

    var title: String { source.title?.isEmpty == false ? source.title! : appName }
    var appName: String { source.owningApplication?.applicationName ?? "Window" }
    var bundleID: String { source.owningApplication?.bundleIdentifier ?? appName }
    var status: String {
        if let failure { return failure }
        if autoHidden { return L10n.text("鼠标穿透", "Pointer passes through") }
        if paused { return L10n.text("已暂停", "Paused") }
        if idle { return L10n.text("内容暂时没有变化", "Content is currently idle") }
        return "\(fps) FPS · \(String(format: "%.1f", viewport.magnification))×"
    }

    init(source: SCWindow, viewport: Viewport, settings: SettingsStore, offset: Int) {
        self.settings = settings
        let preferences = settings.value
        self.source = source
        self.focusTarget = SourceWindowTarget(source)
        self.sourceSize = source.frame.size
        self.viewport = viewport
        fps = preferences.fps(for: source.owningApplication?.bundleIdentifier ?? "")
        autoHide = preferences.autoHide
        idleDetection = preferences.idleDetection
        changeDetection = preferences.changeDetection
        sensitiveDetection = preferences.sensitiveDetection
        enhanced = preferences.enhanceContrast
        idleSeconds = preferences.idleSeconds
        changeSeconds = preferences.changeSeconds
        pipeline = CapturePipeline(source: source)
        let ratio = (source.frame.width * viewport.rect.width) / (source.frame.height * viewport.rect.height)
        let screen = NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1280, height: 800)
        let width = min(preferences.preferredWidth, screen.width * 0.8, screen.height * 0.8 * ratio)
        let size = CGSize(width: width, height: width / ratio)
        let anchor = preferences.panelPosition.point
        let rect = CGRect(x: screen.minX + 24 + (screen.width - width - 48) * anchor.x - CGFloat(offset % 5) * 16,
                          y: screen.minY + 24 + (screen.height - size.height - 48) * (1 - anchor.y) + CGFloat(offset % 5) * 16,
                          width: size.width, height: size.height)
        panel = FloatingPanel(contentRect: rect, styleMask: [.borderless, .resizable, .nonactivatingPanel],
                              backing: .buffered, defer: false)
        surface = PanelSurface(frame: CGRect(origin: .zero, size: size))
        super.init()
        panel.title = "IceScreen · \(title)"
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.isMovableByWindowBackground = false
        panel.hasShadow = true
        panel.minSize = CGSize(width: 80, height: 40)
        panel.contentAspectRatio = CGSize(width: ratio, height: 1)
        panel.contentView = surface
        panel.delegate = self
        surface.owner = self
        surface.sourceAppName = focusTarget.application?.localizedName ?? source.owningApplication?.applicationName
        surface.onContentClick = { [weak self] in self?.clicked() }
        applyPreferences(preferences)
        autoHideSubscription = settings.$value.map(\.autoHide).removeDuplicates().dropFirst().sink { [weak self] enabled in
            self?.autoHide = enabled
        }
        surface.frameView.enhanced = enhanced
        bindPipeline()
        configureDetection()
        updateStatus()
    }

    private func bindPipeline() {
        pipeline.output.mailbox.deliver = { [weak self] buffer in
            guard let self, !self.closed else { return }
            self.surface.frameView.displayCapture(buffer)
            if !self.hasCapturedFrame {
                self.hasCapturedFrame = true
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.closed else { return }
                    self.refreshSourceState()
                }
            }
        }
        pipeline.output.onActivity = { [weak self] initial in
            guard let self, !self.closed, !self.detectionSuspended else { return }
            let now = ProcessInfo.processInfo.systemUptime
            let changed = self.detection.activity(at: now, initial: initial, changeAfter: self.changeSeconds) == .change
            let wasIdle = self.idle
            self.idle = false
            if changed && self.changeDetection {
                self.detectedChangeUntil = now + 3
                self.onDetection?(.change)
            }
            if wasIdle || (changed && self.changeDetection) { self.updateStatus() }
        }
        pipeline.onError = { [weak self] error in
            guard let self else { return }
            self.failure = error.localizedDescription
            self.visibility.paused = true
            self.syncRunning()
            self.updateStatus()
        }
    }

    func start(transition: RegionCaptureTransition? = nil) {
        if let transition {
            if shouldCapture, !autoHidden {
                regionTransition = transition
                transition.attach(to: surface) { [weak self, weak transition] in
                    if self?.regionTransition === transition { self?.regionTransition = nil }
                }
            } else { transition.finish() }
        }
        panel.orderFrontRegardless()
        regionTransition?.window.order(.above, relativeTo: panel.windowNumber)
        configure()
        syncRunning()
        pointerMoved(to: NSEvent.mouseLocation)
    }

    func reuse(source: SCWindow, viewport: Viewport, transition: RegionCaptureTransition?) {
        regionTransition?.finish()
        if let transition {
            // SCStream's in-place configuration update can still deliver the old crop.
            // A fresh output mailbox ties the first rendered frame to this selection.
            pipeline.close()
            pipeline = CapturePipeline(source: source)
            hasCapturedFrame = false
            bindPipeline()
            pipeline.output.configureIdle(idleDetection || changeDetection, sensitive: sensitiveDetection)
            setViewport(viewport, sourceSize: source.frame.size)
            if paused { togglePaused() }
            start(transition: transition)
        } else {
            setViewport(viewport)
            if paused { togglePaused() }
            panel.orderFrontRegardless()
        }
    }

    private func configure() {
        surface.layoutSubtreeIfNeeded()
        pipeline.configure(viewport: viewport, sourceSize: sourceSize, size: surface.frameView.bounds.size,
                           scale: panel.backingScaleFactor, fps: fps)
    }

    private var shouldCapture: Bool { !closed && !sourcePaused && !stageInactive && visibility.shouldCapture }

    func dismissPendingRegionOutline() {
        if regionTransition?.isRevealed == false { regionTransition?.finish() }
    }

    private func syncRunning() {
        let running = shouldCapture
        if !running { regionTransition?.finish() }
        if detectionSuspended == running {
            detectionSuspended = !running
            detection.reset()
            idle = false
        }
        pipeline.setRunning(running)
    }

    private func configureDetection() {
        detection.reset()
        idle = false
        detectedChangeUntil = 0
        pipeline.output.configureIdle(idleDetection || changeDetection, sensitive: sensitiveDetection)
        if idleDetection || changeDetection { onDetectionEnabled?() }
        updateStatus()
    }

    func suspend(_ value: Bool, display: Bool) {
        if value { surface.cancelGesture() }
        if display { visibility.displaySleeping = value } else { visibility.systemSleeping = value }
        let wasIdle = idle
        syncRunning()
        // The first frame after wake sees a reset detector and won't clear an old idle message.
        if wasIdle != idle { updateStatus() }
    }

    func setViewport(_ value: Viewport, sourceSize updatedSize: CGSize? = nil) {
        let size = updatedSize ?? sourceSize
        let resized = size != sourceSize
        guard viewport != value || resized else { return }
        regionTransition?.finish()
        let oldRatio = viewport.rect.width / viewport.rect.height
        sourceSize = size
        viewport = value
        configureDetection()
        if resized || abs(oldRatio - value.rect.width / value.rect.height) > 0.00001 { fitPanelToContent() }
        configure()
        idle = false
        updateStatus()
    }

    func beginMagnification(at screenPoint: NSPoint) {
        guard !closed, panel.isVisible, !panel.ignoresMouseEvents, !autoHidden, !stageInactive,
              surface.bounds.width > 0, surface.bounds.height > 0 else { return }
        endMagnification()
        let point = surface.convert(panel.convertPoint(fromScreen: screenPoint), from: nil)
        magnificationGesture.begin(viewport: viewport,
            anchor: CGPoint(x: point.x / surface.bounds.width, y: point.y / surface.bounds.height))
        beginInteraction()
    }

    func changeMagnification(by amount: Double) {
        guard !closed, panel.isVisible, !stageInactive,
              let value = magnificationGesture.change(by: amount) else { return }
        setViewport(value)
    }

    func endMagnification() {
        guard magnificationGesture.isActive else { return }
        magnificationGesture.end()
        endInteraction()
    }

    func magnify(with event: NSEvent) {
        if event.phase.contains(.began) || !magnificationGesture.isActive {
            beginMagnification(at: panel.convertPoint(toScreen: event.locationInWindow))
        }
        if !event.phase.contains(.cancelled) { changeMagnification(by: Double(event.magnification)) }
        if !event.phase.intersection([.ended, .cancelled]).isEmpty { endMagnification() }
    }

    private func fitPanelToContent() {
        let value = viewport
        let ratio = (sourceSize.width * value.rect.width) / (sourceSize.height * value.rect.height)
        let visible = panel.screen?.visibleFrame ?? NSScreen.main!.visibleFrame
        let frame = PanelGeometry.fittedFrame(panel.frame, aspectRatio: ratio, visibleFrame: visible)
        panel.contentAspectRatio = CGSize(width: ratio, height: 1)
        panel.setFrame(frame, display: true)
    }

    func setFPS(_ value: Int) {
        guard Preferences.frameRates.contains(value) else { return }
        fps = value
        configure()
        updateStatus()
    }

    func applyPreferences(_ value: Preferences) {
        if !value.clickToFocus { clearFocusReturn() }
        clickToFocus = value.clickToFocus
        mediaEnabled = value.mediaControls
        mediaSeekEnabled = value.mediaSeek
        if !mediaEnabled { mediaSnapshot = nil }
        surface.clickToFocus = value.clickToFocus
        surface.previewEnabled = value.quickLook
        surface.applyAppearance(value, enhanced: enhanced)
        panelOpacity = value.panelOpacity
        let autoHideOpacityChanged = visibility.autoHideOpacity != value.autoHideOpacity
        visibility.autoHideOpacity = value.autoHideOpacity
        if autoHidden {
            if autoHideOpacityChanged { applyAutoHidden(animated: false) }
        } else {
            panel.alphaValue = panelOpacity
        }
        triggerLabel = value.triggerModifier.display
        surface.triggerLabel = triggerLabel
        panel.collectionBehavior = value.showOnFullscreenSpaces ? [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary] : [.canJoinAllSpaces, .stationary]
        updateStatus()
    }

    func updateMedia(_ snapshots: [MediaSnapshot]) {
        let match = mediaEnabled && !snapshots.isEmpty
            ? MediaSnapshot.match(snapshots, pid: source.owningApplication?.processID ?? 0, bundleID: bundleID, title: title)
            : nil
        guard match != mediaSnapshot else { return }
        mediaSnapshot = match
        if surface.isHovered { updateStatus() }
    }
    func mediaAction(_ action: String, position: Double? = nil) {
        guard let mediaSnapshot else { return }
        if action == "seek", (!mediaSeekEnabled || !mediaSnapshot.seekable) { return }
        onMedia?(.init(id: mediaSnapshot.id, action: action, position: position))
        if action == "seek", let position, position.isFinite {
            self.mediaSnapshot?.elapsed = min(mediaSnapshot.duration ?? position, max(0, position))
            self.mediaSnapshot?.timestamp = Date().timeIntervalSince1970
            updateStatus()
        }
    }
    @discardableResult func seekMedia(relative seconds: Double) -> Bool {
        guard mediaSeekEnabled, let snapshot = mediaSnapshot,
              let position = snapshot.seekPosition(relative: seconds, at: Date().timeIntervalSince1970) else { return false }
        mediaAction("seek", position: position); return true
    }
    func showHint(_ text: String) { hint.show(text, over: panel) }

    func sourceFocusChanged(windowID: CGWindowID?, behavior: SourceFocusBehavior) {
        let focused = windowID == source.windowID
        if !focused && focusTask == nil { preserveOnSourceFocus = false }
        if focused && behavior == .close && !preserveOnSourceFocus { close(); return }
        let pause = focused && behavior == .pause
        guard sourcePaused != pause else { return }
        sourcePaused = pause
        syncRunning()
        updateStatus()
    }

    func clicked() {
        Self.interactionLog.debug("Content click: enabled=\(self.clickToFocus), closed=\(self.closed)")
        guard clickToFocus, !closed else { return }
        let current = SourceWindowTarget.frontmost()
        if let previousWindow, focusTarget.matches(current) || (focusTask != nil && previousWindow.matches(current)) {
            scheduleReturn(to: previousWindow)
        } else if focusTask == nil {
            clearFocusReturn()
            previousWindow = focusTarget.matches(current) ? nil : current
            requestFocus(closeAfter: false)
        }
    }

    private func clearFocusReturn() {
        returnTask?.cancel()
        returnTask = nil
        previousWindow = nil
    }

    private func scheduleReturn(to previous: SourceWindowTarget) {
        guard returnTask == nil, let onFocus else { return }
        let outbound = focusTask
        returnTask = Task { [weak self] in
            defer {
                if !Task.isCancelled {
                    self?.previousWindow = nil
                    self?.returnTask = nil
                }
            }
            do {
                // Give a double-click on the source a chance to focus and close without jumping away first.
                try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval))
                await outbound?.value
                try Task.checkCancellation()
                guard let self, self.previousWindow === previous else { return }
                guard self.focusTarget.matches(SourceWindowTarget.frontmost()) else { return }
                guard !previous.retainedWindowWasClosed() else {
                    self.showHint(L10n.text("上一个窗口已关闭", "Previous window closed"))
                    return
                }
                try await onFocus(previous)
            } catch {
                if !Task.isCancelled && !(error is CancellationError) {
                    self?.showHint(L10n.text("无法返回上一个窗口", "Couldn’t return to the previous window"))
                    Self.interactionLog.error("Previous window focus failed: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
    }

    func cancelPendingReturn() {
        returnTask?.cancel()
        returnTask = nil
    }

    func doubleClicked(reset: Bool) {
        if reset { resetZoom() }
        else {
            clearFocusReturn()
            requestFocus(closeAfter: true)
        }
    }

    func showFrameRateMenu() {
        beginInteraction()
        defer { endInteraction() }
        let point = surface.convert(panel.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
        frameRateMenu().popUp(positioning: nil, at: point, in: surface)
    }

    func showThresholdMenu() {
        beginInteraction()
        defer { endInteraction() }
        let menu = NSMenu()
        let current = changeDetection ? changeSeconds : idleSeconds
        for seconds in [2, 5, 10, 20, 30, 60, 120] {
            let item = NSMenuItem(title: L10n.text("\(seconds) 秒", "\(seconds) seconds"), action: #selector(chooseThreshold(_:)), keyEquivalent: "")
            item.target = self; item.tag = seconds
            item.state = current == Double(seconds) ? .on : .off
            menu.addItem(item)
        }
        let point = surface.convert(panel.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
        menu.popUp(positioning: nil, at: point, in: surface)
    }

    @objc private func chooseThreshold(_ sender: NSMenuItem) {
        if changeDetection { changeSeconds = Double(sender.tag) }
        else { idleSeconds = Double(sender.tag) }
        configureDetection()
    }

    @objc func togglePaused() {
        visibility.paused.toggle()
        failure = nil
        syncRunning()
        updateStatus()
    }

    @objc func toggleIdle() { idleDetection.toggle() }
    @objc func toggleChangeDetection() { changeDetection.toggle() }
    @objc func toggleSensitiveDetection() { sensitiveDetection.toggle() }
    @objc func toggleHoverDim() { surface.dimOnHover.toggle() }
    @objc func toggleEnhanced() { enhanced.toggle(); updateStatus() }
    @objc func toggleAutoHide() {
        settings.value.autoHide.toggle()
        hint.show(autoHide ? L10n.text("自动隐藏已开启", "Auto-hide enabled") : L10n.text("自动隐藏已关闭", "Auto-hide disabled"), over: panel, duration: 1.6)
    }
    @objc func focusSource() {
        clearFocusReturn()
        requestFocus(closeAfter: false)
    }
    private func requestFocus(closeAfter: Bool) {
        guard !closed, let onFocus else { return }
        preserveOnSourceFocus = true
        closeAfterFocus = closeAfterFocus || closeAfter
        guard focusTask == nil else { return }
        failure = nil
        updateStatus()
        focusTask = Task { [weak self] in
            guard let self else { return }
            defer { self.focusTask = nil; self.closeAfterFocus = false }
            do {
                try await onFocus(self.focusTarget)
                try Task.checkCancellation()
                self.refreshSourceState()
                Self.interactionLog.debug("Source window focus confirmed")
                if self.closeAfterFocus { self.close() }
            } catch {
                self.clearFocusReturn()
                self.preserveOnSourceFocus = false
                if !Task.isCancelled && !(error is CancellationError) {
                    self.failure = error.localizedDescription
                    self.updateStatus()
                    Self.interactionLog.error("Source window focus failed: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
    }
    @objc func showPreview() { onPreview?() }
    @objc func resetZoom() { setViewport(.full) }
    @objc func zoomIn() { setViewport(viewport.zoomed(by: 1.25)) }
    @objc func zoomOut() { setViewport(viewport.zoomed(by: 0.8)) }

    func pointerMoved(to point: CGPoint) {
        guard !closed else { return }
        let inside = panel.frame.contains(point)
        surface.setHovered(inside)
        var updated = visibility
        updated.updatePointer(inside: inside, autoHide: autoHide)
        guard updated.automaticallyHidden != autoHidden else { return }
        visibility = updated
        applyAutoHidden()
    }

    private func applyAutoHidden(animated: Bool = true) {
        regionTransition?.finish()
        let value = autoHidden
        let opacity = value ? visibility.autoHideOpacity : panelOpacity
        panel.ignoresMouseEvents = value
        NSAnimationContext.runAnimationGroup { context in
            context.duration = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0.12 : 0
            panel.animator().alphaValue = opacity
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.panel.alphaValue > 0, !self.closed else { return }
                self.surface.frameView.redraw()
            }
        }
        syncRunning()
        if value && opacity == 0 { surface.frameView.releaseFrame() }
        updateStatus()
    }

    func beginInteraction() {
        interactionDepth += 1
        visibility.interacting = true
        pointerMoved(to: NSEvent.mouseLocation)
    }
    func endInteraction() {
        interactionDepth = max(0, interactionDepth - 1)
        visibility.interacting = interactionDepth > 0
        pointerMoved(to: NSEvent.mouseLocation)
    }

    func needsGeometryCheck(at now: TimeInterval) -> Bool {
        !closed && !visibility.systemSleeping && !visibility.displaySleeping && now - lastGeometryCheck >= 2
    }

    func tick(at now: TimeInterval) {
        if detectedChangeUntil > 0, now >= detectedChangeUntil { detectedChangeUntil = 0; updateStatus() }
        guard idleDetection, !detectionSuspended else { return }
        if detection.tick(at: now, idleAfter: idleSeconds) == .idle {
            idle = true
            updateStatus()
            onDetection?(.idle)
        }
    }

    func refreshSourceState(using snapshot: SourceGeometrySnapshot? = nil) {
        guard !closed else { return }
        let geometry = snapshot ?? SourceGeometrySnapshot(windowIDs: [source.windowID])
        lastGeometryCheck = geometry.capturedAt
        let entry: [String: Any]
        do {
            guard let validated = try focusTarget.validate(in: geometry) else { return }
            entry = validated
        } catch is SourceFocusPending {
            return
        } catch {
            Self.interactionLog.error("Source window validation failed: \(error.localizedDescription, privacy: .public)")
            close()
            return
        }
        guard let bounds = entry[kCGWindowBounds as String] as? [String: Any],
              let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary), frame.width > 0, frame.height > 0 else { return }
        let enabled = geometry.stageManagerEnabled
        var fullSize = sourceSize
        let possibleThumbnail = enabled && StageManagerGeometry.isThumbnailShape(frame, screens: geometry.screens)
        if possibleThumbnail, let pid = source.owningApplication?.processID {
            do {
                let element = try SourceWindowRecovery.element(pid: pid, id: source.windowID)
                fullSize = try SourceWindowRecovery.frame(element).size
            } catch {
                fullSize = frame.size
                Self.interactionLog.debug("Stage geometry unavailable: \(error.localizedDescription, privacy: .public)")
            }
        }
        let inactive = enabled && StageManagerGeometry.isInactive(enabled: enabled, frame: frame, fullSize: fullSize,
                                                      screens: geometry.screens)
        if stageInactive != inactive {
            stageInactive = inactive
            syncRunning()
            updateStatus()
        }
        guard !inactive else { return }
        if sourceSize != frame.size { sourceSize = frame.size; fitPanelToContent(); configure() }
    }

    func updateStatus() {
        surface.update(idle: idle, detection: idleDetection || changeDetection,
                       message: failure ?? (stageInactive ? L10n.text("来源窗口位于台前调度的其他分组\n返回来源窗口后继续捕获", "Source is in another Stage Manager group\nReturn to the source to resume capture") :
                           (paused || sourcePaused ? L10n.text("捕获已暂停", "Capture paused") : (detectedChangeUntil > 0 ? L10n.text("检测到新的画面变化", "New content changes detected") : nil))))
        onChange?()
    }

    @objc func close() {
        clearFocusReturn()
        focusTask?.cancel()
        guard !closed else { return }
        closed = true
        regionTransition?.finish()
        autoHideSubscription?.cancel()
        hint.close()
        resizeTask?.cancel()
        pipeline.close()
        surface.frameView.releaseFrame()
        panel.orderOut(nil)
        panel.close()
        onClose?(self)
    }

    func windowWillClose(_ notification: Notification) { close() }
    func windowDidMove(_ notification: Notification) {
        if regionTransition?.isRevealed == true { regionTransition?.finish() }
    }
    func windowWillStartLiveResize(_ notification: Notification) {
        regionTransition?.finish()
        userIsResizing = true
        beginInteraction()
    }
    func windowDidEndLiveResize(_ notification: Notification) {
        userIsResizing = false
        onResize?(Double(panel.frame.width))
        configure()
        endInteraction()
    }
    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        let ratio = (sourceSize.width * viewport.rect.width) / (sourceSize.height * viewport.rect.height)
        if abs(frameSize.height - panel.frame.height) * ratio > abs(frameSize.width - panel.frame.width) {
            return CGSize(width: frameSize.height * ratio, height: frameSize.height)
        }
        return CGSize(width: frameSize.width, height: frameSize.width / ratio)
    }
    func windowDidResize(_ notification: Notification) {
        if regionTransition?.isRevealed == true { regionTransition?.finish() }
        guard !userIsResizing else { return }
        resizeTask?.cancel()
        resizeTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(140)) } catch { return }
            self?.configure()
        }
    }
    func windowDidChangeBackingProperties(_ notification: Notification) { configure() }

    func beginHandleResize() {
        resizeTask?.cancel()
        userIsResizing = true
        beginInteraction()
    }

    func endHandleResize() {
        userIsResizing = false
        if !closed { onResize?(Double(panel.frame.width)); configure() }
        endInteraction()
    }

    @objc func chooseFPS(_ sender: NSMenuItem) { onFrameRate?(bundleID, sender.tag) }

    private func frameRateMenu() -> NSMenu {
        let menu = NSMenu()
        for rate in Preferences.frameRates {
            let item = NSMenuItem(title: "\(rate) FPS", action: #selector(chooseFPS(_:)), keyEquivalent: "")
            item.target = self; item.tag = rate; item.state = fps == rate ? .on : .off
            menu.addItem(item)
        }
        return menu
    }

    func detectionMenu() -> NSMenu {
        let menu = NSMenu()
        let heading = NSMenuItem(title: L10n.text("内容检测", "Content detection"), action: nil, keyEquivalent: "")
        heading.isEnabled = false
        menu.addItem(heading)
        for (title, action, enabled) in [
            (L10n.text("空闲提醒 · D", "Idle notification · D"), #selector(toggleIdle), idleDetection),
            (L10n.text("变化提醒 · C", "Change notification · C"), #selector(toggleChangeDetection), changeDetection),
            (L10n.text("细微变化 · S", "Subtle changes · S"), #selector(toggleSensitiveDetection), sensitiveDetection)
        ] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.state = enabled ? .on : .off
            menu.addItem(item)
        }
        return menu
    }

    func makeMenu() -> NSMenu {
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector, checked: Bool? = nil) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            if let checked { item.state = checked ? .on : .off }
            menu.addItem(item)
        }
        add(L10n.text("定位来源窗口", "Focus source window"), #selector(focusSource))
        if surface.previewEnabled { add(L10n.text("预览来源窗口", "Preview source window"), #selector(showPreview)) }
        add(paused ? L10n.text("继续捕获", "Resume capture") : L10n.text("暂停捕获", "Pause capture"), #selector(togglePaused))
        add(L10n.text("恢复完整画面", "Restore full view"), #selector(resetZoom))
        let fpsItem = NSMenuItem(title: L10n.text("应用帧率", "App frame rate"), action: nil, keyEquivalent: "")
        fpsItem.submenu = frameRateMenu()
        menu.addItem(fpsItem)
        menu.addItem(.separator())
        add(L10n.text("鼠标移入时自动隐藏", "Auto-hide on hover"), #selector(toggleAutoHide), checked: autoHide)
        add(L10n.text("悬停时控件周围变暗", "Dim around controls on hover"), #selector(toggleHoverDim), checked: surface.dimOnHover)
        add(L10n.text("检测内容空闲", "Detect idle content"), #selector(toggleIdle), checked: idleDetection)
        add(L10n.text("检测画面变化", "Detect content changes"), #selector(toggleChangeDetection), checked: changeDetection)
        add(L10n.text("检测细微变化", "Detect subtle changes"), #selector(toggleSensitiveDetection), checked: sensitiveDetection)
        add(L10n.text("增强对比度和清晰度", "Enhance contrast and clarity"), #selector(toggleEnhanced), checked: enhanced)
        menu.addItem(.separator())
        add(L10n.text("关闭浮窗", "Close panel"), #selector(close))
        return menu
    }
}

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
        chromeState.seek = { [weak self] in self?.owner?.mediaAction("seek", position: $0) }
        chromeState.seeking = { [weak self] active in
            if active { self?.owner?.beginInteraction() } else { self?.owner?.endInteraction() }
        }
        updateHint()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }
    func applyAppearance(_ value: Preferences, enhanced: Bool) {
        if chromeState.value.language != value.language {
            chromeState.value.language = value.language
            resizeInput.updateLocalization()
            updateHint()
        }
        layer?.cornerRadius = value.cornerRadius
        frameView.layer?.cornerRadius = value.cornerRadius
        dim.layer?.cornerRadius = value.cornerRadius
        frameView.enhancement = .init(enabled: enhanced, contrast: value.contrastStrength, sharpness: value.sharpnessStrength)
        if showHints != value.showHoverHints { showHints = value.showHoverHints }
        if dimOnHover != value.dimOnHover { dimOnHover = value.dimOnHover }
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
            if value.hovered != chromeState.value.hovered && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                withAnimation(.easeInOut(duration: 0.16)) { chromeState.value = value }
            } else { chromeState.value = value }
        }
    }
    func update(idle: Bool, detection: Bool, message: String?) {
        detectionEnabled = detection
        if chromeState.value.idle != idle { chromeState.value.idle = idle }
        statusMessage = message ?? (idle ? L10n.text("内容暂时没有变化", "Content is currently idle") : nil)
        updateHint()
        needsLayout = true
    }
    func setHovered(_ value: Bool) {
        guard isHovered != value else { return }
        isHovered = value
        updateHint()
        needsLayout = true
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
        case .playPause: owner?.mediaAction("toggle")
        case .previousTrack: owner?.mediaAction("previous")
        case .nextTrack: owner?.mediaAction("next")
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
