#if os(macOS)
import AppKit
import Combine
import ScreenCaptureKit
import OSLog
import ApplicationServices
import IceCore

@MainActor
final class CaptureSession: NSObject, Identifiable, NSWindowDelegate {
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
    private(set) var fps: Int
    private(set) var viewport: Viewport
    private var visibility = PanelVisibility()
    var paused: Bool { visibility.paused }
    var autoHidden: Bool { visibility.automaticallyHidden }
    private(set) var idle = false
    private let settings: SettingsStore
    private var autoHideSubscription: AnyCancellable?
    private(set) var autoHide: Bool {
        didSet {
            pointerMoved(to: NSEvent.mouseLocation)
            updateStatus()
        }
    }
    var idleDetection: Bool { didSet { configureDetection() } }
    var changeDetection: Bool { didSet { configureDetection() } }
    var sensitiveDetection: Bool { didSet { configureDetection() } }
    var enhanced: Bool { didSet { surface.frameView.enhanced = enhanced } }
    private(set) var failure: String?
    var idleSeconds: Double
    var changeSeconds: Double
    var onDetection: ((DetectionEvent) -> Void)?
    var onDetectionEnabled: (() -> Void)?
    var onClose: ((CaptureSession) -> Void)?
    var onFocus: ((SourceWindowTarget) async throws -> Void)?
    var onPreview: (() -> Void)?
    var onFrameRate: ((String, Int) -> Void)?
    var onResize: ((Double) -> Void)?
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
        fps = preferences.fps(for: source.owningApplication?.bundleIdentifier ?? source.owningApplication?.applicationName ?? "Window")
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
        let rect = PanelGeometry.initialFrame(preferredWidth: preferences.preferredWidth, aspectRatio: ratio,
                                              visibleFrame: screen, anchor: preferences.panelPosition, offset: offset)
        panel = FloatingPanel(contentRect: rect, styleMask: [.borderless, .resizable, .nonactivatingPanel],
                              backing: .buffered, defer: false)
        surface = PanelSurface(frame: CGRect(origin: .zero, size: rect.size))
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
        bindPipeline()
        if idleDetection || changeDetection { configureDetection() }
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
        pipeline.output.onActivity = { [weak self] initial, now in
            guard let self, !self.closed, !self.detectionSuspended else { return }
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
            if self.viewport == viewport, sourceSize == source.frame.size {
                configureDetection()
            } else {
                setViewport(viewport, sourceSize: source.frame.size)
            }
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
            detectedChangeUntil = 0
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
        let hadMessage = idle || detectedChangeUntil > 0
        syncRunning()
        if hadMessage { updateStatus() }
    }

    func setViewport(_ value: Viewport, sourceSize updatedSize: CGSize? = nil) {
        let size = updatedSize ?? sourceSize
        let resized = size != sourceSize
        guard viewport != value || resized else { return }
        regionTransition?.finish()
        let oldRatio = viewport.rect.width / viewport.rect.height
        sourceSize = size
        viewport = value
        if idleDetection || changeDetection {
            detection.reset()
            idle = false
            detectedChangeUntil = 0
            pipeline.output.configureIdle(true, sensitive: sensitiveDetection, useLastFrame: false)
        }
        if resized || abs(oldRatio - value.rect.width / value.rect.height) > 0.00001 { fitPanelToContent() }
        configure()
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
        guard let visible = panel.screen?.visibleFrame ?? NSScreen.main?.visibleFrame else { return }
        let frame = PanelGeometry.fittedFrame(panel.frame, aspectRatio: ratio, visibleFrame: visible)
        panel.contentAspectRatio = CGSize(width: ratio, height: 1)
        panel.setFrame(frame, display: true)
    }

    func setFPS(_ value: Int) {
        guard fps != value, Preferences.frameRates.contains(value) else { return }
        fps = value
        configure()
        updateStatus()
    }

    func applyPreferences(_ value: Preferences, previous: Preferences? = nil) {
        if !value.clickToFocus { clearFocusReturn() }
        clickToFocus = value.clickToFocus
        mediaEnabled = value.mediaControls
        mediaSeekEnabled = value.mediaSeek
        if !mediaEnabled { mediaSnapshot = nil }
        if surface.clickToFocus != value.clickToFocus { surface.clickToFocus = value.clickToFocus }
        if surface.previewEnabled != value.quickLook { surface.previewEnabled = value.quickLook }
        surface.applyAppearance(value, enhanced: enhanced, updateDimming: previous?.dimOnHover != value.dimOnHover)
        panelOpacity = value.panelOpacity
        let autoHideOpacityChanged = visibility.autoHideOpacity != value.autoHideOpacity
        if autoHideOpacityChanged { visibility.autoHideOpacity = value.autoHideOpacity }
        if autoHidden {
            if autoHideOpacityChanged { applyAutoHidden(animated: false) }
        } else if previous?.panelOpacity != panelOpacity {
            panel.alphaValue = panelOpacity
        }
        if previous?.triggerModifier != value.triggerModifier { surface.triggerLabel = value.triggerModifier.display }
        if previous?.showOnFullscreenSpaces != value.showOnFullscreenSpaces {
            panel.collectionBehavior = value.showOnFullscreenSpaces ? [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary] : [.canJoinAllSpaces, .stationary]
        }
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
    func mediaAction(_ action: MediaAction) {
        guard let mediaSnapshot else { return }
        if case .seek(let position) = action {
            guard mediaSeekEnabled, mediaSnapshot.seekable, position.isFinite, let duration = mediaSnapshot.duration else { return }
            let clamped = min(duration, max(0, position))
            self.mediaSnapshot?.elapsed = clamped
            self.mediaSnapshot?.timestamp = Date().timeIntervalSince1970
            updateStatus()
            onMedia?(.control(id: mediaSnapshot.id, action: .seek(clamped)))
        } else {
            onMedia?(.control(id: mediaSnapshot.id, action: action))
        }
    }
    @discardableResult func seekMedia(relative seconds: Double) -> Bool {
        guard mediaSeekEnabled, let snapshot = mediaSnapshot,
              let position = snapshot.seekPosition(relative: seconds, at: Date().timeIntervalSince1970) else { return false }
        mediaAction(.seek(position)); return true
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
#endif
