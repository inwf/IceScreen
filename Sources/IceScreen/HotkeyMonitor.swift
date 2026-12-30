#if os(macOS)
import AppKit
import ApplicationServices
import IceCore

@MainActor
final class HotkeyMonitor {
    var shortcut = Shortcut()
    var regionShortcut: Shortcut? = Shortcut().regionVariant
    var closeAllShortcut: Shortcut?
    var quickRegionCapture = true { didSet { if oldValue != quickRegionCapture { flushPendingClicks() } } }
    var quickCaptureModifiers: QuickCaptureModifiers = .function {
        didSet { if oldValue != quickCaptureModifiers { flushPendingClicks() } }
    }
    var quickCaptureWindow: ((CGPoint) -> CGWindowID?)?
    var triggerModifier: TriggerModifier = .function {
        didSet { functionGesture.reset(); taps.reset(); flushPendingClicks() }
    }
    var recording = false {
        didSet { functionGesture.reset(); taps.reset(); flushPendingClicks(); onGestureReset?() }
    }
    var onCapture: ((Bool) -> Void)?
    var onQuickRegion: ((CGPoint, CGWindowID) -> Void)?
    var onFunctionDoubleTap: (() -> Void)?
    var onCloseAll: (() -> Void)?
    var onHoverAction: ((HoverAction) -> Bool)?
    var onSpaceDown: (() -> Bool)?
    var onSpaceUp: (() -> Void)?
    var onSpaceCancel: (() -> Void)?
    var onEscape: (() -> Bool)?
    var onTrackpadGesture: ((NSEvent, CGPoint) -> Bool)?
    var onGestureReset: (() -> Void)?
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var motionTap: CFMachPort?
    private var motionSource: CFRunLoopSource?
    private var functionGesture = FunctionKeyGesture()
    private var consumedKeys: Set<UInt16> = []
    private var previewKeyHeld = false
    private var clicks = QuickCaptureClickGate<CGEvent>(interval: NSEvent.doubleClickInterval)
    private var clickTimer: Timer?
    private static let replayMarker: Int64 = 0x494345434C49434B
    private static let gestureTypes: Set<UInt32> = Set([
        NSEvent.EventType.gesture, .magnify, .beginGesture, .endGesture
    ].map { UInt32($0.rawValue) })
    private var taps = ModifierTapSequence(interval: NSEvent.doubleClickInterval)

    func apply(_ preferences: Preferences) {
        shortcut = preferences.shortcut
        regionShortcut = preferences.effectiveRegionShortcut
        closeAllShortcut = preferences.closeAllShortcut
        quickRegionCapture = preferences.quickRegionCapture
        quickCaptureModifiers = preferences.quickCaptureModifiers
        if triggerModifier != preferences.triggerModifier { triggerModifier = preferences.triggerModifier }
    }

    private func registerTap() {
        if taps.tap(at: ProcessInfo.processInfo.systemUptime) {
            DispatchQueue.main.async { [weak self] in self?.onFunctionDoubleTap?() }
        }
    }

    var isActive: Bool {
        guard let tap, CFMachPortIsValid(tap) else { return false }
        return CGEvent.tapIsEnabled(tap: tap)
    }

    @discardableResult
    func start() -> Bool {
        if isActive { return true }
        if tap != nil { stop() }
        var mask = [CGEventType.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .leftMouseUp,
                    .leftMouseDragged]
            .reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        for type in Self.gestureTypes { mask |= CGEventMask(1) << type }
        let callback: CGEventTapCallBack = { proxy, type, event, context in
            guard let context else { return Unmanaged.passUnretained(event) }
            return MainActor.assumeIsolated {
                let monitor = Unmanaged<HotkeyMonitor>.fromOpaque(context).takeUnretainedValue()
                return monitor.handle(type: type, event: event, proxy: proxy) ? nil : Unmanaged.passUnretained(event)
            }
        }
        // Motion and scroll only interrupt pending clicks. Create this tap
        // first so the main tap is inserted upstream and never sees its replay.
        let context = Unmanaged.passUnretained(self).toOpaque()
        let motionMask = [CGEventType.mouseMoved, .rightMouseDown, .otherMouseDown, .scrollWheel]
            .reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        // This tap is deliberately disabled between clicks. Its disable notifications
        // must never reset the keyboard tap or issue another disable request.
        let motionCallback: CGEventTapCallBack = { proxy, type, event, context in
            guard type != .tapDisabledByTimeout, type != .tapDisabledByUserInput, let context else {
                return Unmanaged.passUnretained(event)
            }
            return MainActor.assumeIsolated {
                let monitor = Unmanaged<HotkeyMonitor>.fromOpaque(context).takeUnretainedValue()
                guard monitor.clicks.deadline != nil else { return Unmanaged.passUnretained(event) }
                return monitor.handle(type: type, event: event, proxy: proxy) ? nil : Unmanaged.passUnretained(event)
            }
        }
        let motion = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                       options: .defaultTap, eventsOfInterest: motionMask,
                                       callback: motionCallback, userInfo: context)
        if let motion { CGEvent.tapEnable(tap: motion, enable: false) }
        else { mask |= motionMask }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                         options: .defaultTap, eventsOfInterest: mask,
                                         callback: callback, userInfo: context) else {
            if let motion { CFMachPortInvalidate(motion) }
            return false
        }
        if let motion {
            motionTap = motion
            let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, motion, 0)
            motionSource = source
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        }
        self.tap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        self.source = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        guard isActive else { stop(); return false }
        return true
    }

    func stop() {
        onGestureReset?()
        replay(clicks.reset())
        updateClickTimer()
        if let tap { CGEvent.tapEnable(tap: tap, enable: false); CFMachPortInvalidate(tap) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let motionTap { CFMachPortInvalidate(motionTap) }
        if let motionSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), motionSource, .commonModes) }
        motionTap = nil; motionSource = nil
        tap = nil; source = nil
        functionGesture.reset()
        consumedKeys.removeAll()
        if previewKeyHeld { onSpaceCancel?(); previewKeyHeld = false }
        taps.reset()
    }

    private func flushPendingClicks() {
        replay(clicks.flush())
        updateClickTimer()
    }

    private func replay(_ events: [CGEvent], proxy: CGEventTapProxy? = nil) {
        for event in events {
            if let proxy { event.tapPostEvent(proxy) }
            else {
                event.setIntegerValueField(.eventSourceUserData, value: Self.replayMarker)
                event.post(tap: .cgSessionEventTap)
            }
        }
    }

    private func updateClickTimer() {
        let needsMotion = clicks.deadline != nil
        if let motionTap, CGEvent.tapIsEnabled(tap: motionTap) != needsMotion {
            CGEvent.tapEnable(tap: motionTap, enable: needsMotion)
        }
        clickTimer?.invalidate()
        clickTimer = nil
        guard let deadline = clicks.deadline else { return }
        let timer = Timer(timeInterval: max(0, deadline - ProcessInfo.processInfo.systemUptime), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.replay(self.clicks.expire(at: ProcessInfo.processInfo.systemUptime))
                self.updateClickTimer()
            }
        }
        clickTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func handle(type: CGEventType, event: CGEvent, proxy: CGEventTapProxy) -> Bool {
        if type == .mouseMoved && clicks.deadline == nil { return false }
        if event.getIntegerValueField(.eventSourceUserData) == Self.replayMarker { return false }
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            onGestureReset?()
            replay(clicks.reset(), proxy: proxy)
            updateClickTimer()
            functionGesture.reset()
            consumedKeys.removeAll()
            if previewKeyHeld { onSpaceCancel?(); previewKeyHeld = false }
            taps.reset()
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return false
        }
        if Self.gestureTypes.contains(type.rawValue) {
            guard !recording, onTrackpadGesture != nil || clicks.deadline != nil, let gesture = NSEvent(cgEvent: event) else { return false }
            // 普通触摸也使用 gesture 类型，不能打断正在判定的触控板双击。
            if gesture.type == .magnify, clicks.deadline != nil {
                replay(clicks.flush(), proxy: proxy)
                updateClickTimer()
            }
            return onTrackpadGesture?(gesture, NSEvent.mouseLocation) ?? false
        }
        let flags = event.flags
        let function = flags.contains(.maskSecondaryFn)
        let triggerFlag: CGEventFlags
        switch triggerModifier {
        case .function: triggerFlag = .maskSecondaryFn
        case .shift: triggerFlag = .maskShift
        case .control: triggerFlag = .maskControl
        case .option: triggerFlag = .maskAlternate
        case .command: triggerFlag = .maskCommand
        }
        let triggerHeld = flags.contains(triggerFlag)
        let otherFlags: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift, .maskSecondaryFn]
        let otherModifiers = !flags.intersection(otherFlags.subtracting(triggerFlag)).isEmpty
        let input: QuickCaptureClickGate<CGEvent>.Input
        switch type {
        case .leftMouseDown: input = .down
        case .leftMouseUp: input = .up
        case .leftMouseDragged: input = .dragged
        case .mouseMoved: input = .moved
        default: input = .interrupt
        }
        let previousDeadline = clicks.deadline
        let held = QuickCaptureModifiers(command: flags.contains(.maskCommand), option: flags.contains(.maskAlternate),
                                         control: flags.contains(.maskControl), shift: flags.contains(.maskShift), function: function)
        var eligible = !recording && quickRegionCapture && quickCaptureModifiers.matches(held)
        let hit = eligible && type == .leftMouseDown ? quickCaptureWindow?(event.location) : nil
        if type == .leftMouseDown { eligible = hit != nil }
        let decision = clicks.handle(input, event: event.copy()!, at: ProcessInfo.processInfo.systemUptime,
                                     position: event.location, eligible: eligible,
                                     clickCount: Int(event.getIntegerValueField(.mouseEventClickState)))
        #if SOURCE_FOCUS_DIAGNOSTICS
        if type == .leftMouseDown || type == .leftMouseUp || !decision.replay.isEmpty {
            NativeFocusDiagnostics.event("quick_capture_input", details: [
                "type": type.rawValue, "modifiers": held.display, "eligible": eligible,
                "count": event.getIntegerValueField(.mouseEventClickState), "hit": hit ?? 0,
                "consumed": decision.consume, "capture": decision.capture, "replayed": decision.replay.count
            ])
        }
        #endif
        replay(decision.replay, proxy: proxy)
        if clicks.deadline != previousDeadline { updateClickTimer() }
        if decision.capture, let hit {
            let point = event.location
            DispatchQueue.main.async { [weak self] in self?.onQuickRegion?(point, hit) }
        }
        if type == .leftMouseDown, triggerHeld {
            functionGesture.consume()
            taps.reset()
        }
        if decision.consume { return true }
        let code = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        if type == .keyUp {
            let consumed = consumedKeys.remove(code) != nil
            if code == 49, previewKeyHeld {
                previewKeyHeld = false
                onSpaceUp?()
            }
            return consumed
        }
        guard !recording else { return false }
        if type == .flagsChanged {
            if otherModifiers { taps.reset() }
            if functionGesture.flagsChanged(function: triggerHeld, otherModifiers: otherModifiers,
                                            at: ProcessInfo.processInfo.systemUptime) {
                registerTap()
            }
            return false
        }
        guard type == .keyDown else { return false }
        functionGesture.consume()
        taps.reset()
        let repeated = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        if code == 53, !repeated, onEscape?() == true { consumedKeys.insert(code); return true }
        func matches(_ key: Shortcut?) -> Bool {
            key?.matches(keyCode: code, command: flags.contains(.maskCommand), option: flags.contains(.maskAlternate),
                         control: flags.contains(.maskControl), function: function, shift: flags.contains(.maskShift)) == true
        }
        if matches(closeAllShortcut) {
            if !repeated { DispatchQueue.main.async { [weak self] in self?.onCloseAll?() } }
            consumedKeys.insert(code)
            return true
        }
        let region = matches(regionShortcut)
        if region || matches(shortcut) {
            if !repeated {
                DispatchQueue.main.async { [weak self] in self?.onCapture?(region) }
            }
            consumedKeys.insert(code)
            return true
        }
        if code == 49, flags.intersection(otherFlags).isEmpty {
            if consumedKeys.contains(code) { return true }
            if !repeated, onSpaceDown?() == true {
                previewKeyHeld = true
                consumedKeys.insert(code)
                return true
            }
        }
        // macOS 为方向键自身附加 secondaryFn，不能把它当成用户按住 fn。
        let hoverModifiers: CGEventFlags = code == 123 || code == 124
            ? [.maskCommand, .maskAlternate, .maskControl]
            : [.maskCommand, .maskAlternate, .maskControl, .maskSecondaryFn]
        if flags.intersection(hoverModifiers).isEmpty,
           let action = HoverAction.resolve(keyCode: code, repeated: repeated), onHoverAction?(action) == true {
            consumedKeys.insert(code)
            return true
        }
        return repeated && consumedKeys.contains(code)
    }
}
#endif
