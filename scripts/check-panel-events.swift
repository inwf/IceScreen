import AppKit
import CoreVideo
import ScreenCaptureKit
import QuartzCore
import SwiftUI
import IceCore
import ImageIO
import IOSurface
import UniformTypeIdentifiers
import Darwin
import Combine

// In-process AX queries can return untagged SwiftUI controls on macOS 26.
// Measure the actual control in the diagnostic build, then click it through AppKit.
final class SettingsControlMarkerView: NSView {
    var markerID = ""
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

struct SettingsControlMarker: NSViewRepresentable {
    static var openedURL: URL?
    let identifier: String

    func makeNSView(context: Context) -> SettingsControlMarkerView {
        let view = SettingsControlMarkerView(frame: .zero)
        view.markerID = identifier
        return view
    }

    func updateNSView(_ view: SettingsControlMarkerView, context: Context) {
        view.markerID = identifier
    }
}

@main
enum PanelEventChecks {
    @MainActor static func main() {
        setbuf(stdout, nil)
        if CommandLine.arguments.dropFirst().first == AppearanceImagePicker.argument {
            // Use the same subprocess boundary as Settings, without requiring
            // file panel interaction on a hosted macOS runner.
            if let path = ProcessInfo.processInfo.environment["ICESCREEN_TEST_PICKED_IMAGE"] {
                try! AppearanceImagePicker.sendSelection(URL(fileURLWithPath: path))
            } else {
                _ = FileHandle.standardInput.readDataToEndOfFile()
            }
            return
        }
        let application = NSApplication.shared
        if CommandLine.arguments.dropFirst().first == "--foreground-fixture" {
            runForegroundFixture(application)
            return
        }
        precondition(CommandLine.arguments.count == 5, "Pass the foreground application path, completion file, project directory, and check group.")
        precondition(FileManager.default.changeCurrentDirectoryPath(CommandLine.arguments[3]),
                     "The native checks require the project working directory.")
        application.setActivationPolicy(.accessory)
        application.finishLaunching()
        guard let screen = NSScreen.main else { fatalError("Panel checks require an active macOS graphical session.") }
        let group = CommandLine.arguments[4]
        if group != "background" { application.activate(ignoringOtherApps: true) }
        switch group {
        case "background": checkBackgroundPanels(application, screen: screen)
        case "controls": checkPanelControls(on: screen)
        case "resize": checkCornerResize(on: screen)
        case "capture": checkCaptureDetection(); checkCaptureRendering(in: screen.visibleFrame)
        case "transition":
            checkPreviewTransition(in: screen.visibleFrame)
            checkRegionCaptureTransition(in: screen.visibleFrame)
        case "appearance": checkAppearancePreview(in: screen.visibleFrame)
        case "language": checkLanguageSettings()
        case "settings": checkSettingsResourceLifetime()
        default: fatalError("Unknown panel check group \(group)")
        }
        try! "passed\n".write(toFile: CommandLine.arguments[2], atomically: true, encoding: .utf8)
    }

    @MainActor private static func checkPanelControls(on screen: NSScreen) {
        let frame = NSRect(x: screen.visibleFrame.midX - 90, y: screen.visibleFrame.midY - 70, width: 180, height: 140)
        let lower = makePanel(frame)
        let upper = makePanel(frame.offsetBy(dx: 20, dy: 20))
        defer { lower.close(); upper.close() }
        let point = NSPoint(x: frame.midX, y: frame.midY)
        let panels = [lower, upper]

        lower.orderFrontRegardless()
        upper.orderFrontRegardless()
        settle()
        let ids = panels.map { CGWindowID($0.windowNumber) }
        let snapshot = SourceGeometrySnapshot(windowIDs: Set(ids))
        for id in ids {
            let single = SourceGeometrySnapshot(windowIDs: [id])
            precondition(snapshot[id]?[kCGWindowOwnerPID as String] as? pid_t == getpid())
            precondition(single[id]?[kCGWindowNumber as String] as? CGWindowID == id)
        }
        let hitWindowNumber = NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0)
        let panelState = panels.map {
            "number=\($0.windowNumber), visible=\($0.isVisible), activeSpace=\($0.isOnActiveSpace), ignoresMouse=\($0.ignoresMouseEvents), frame=\($0.frame)"
        }.joined(separator: "; ")
        let orderedWindows = NSApp.orderedWindows.map { String($0.windowNumber) }.joined(separator: ",")
        precondition(PanelHitTesting.frontmost(at: point, among: panels) === upper,
                     "Visible NSPanel must receive hover actions. hit=\(hitWindowNumber), panels=[\(panelState)], ordered=[\(orderedWindows)]")
        lower.orderFrontRegardless()
        settle()
        precondition(PanelHitTesting.frontmost(at: point, among: panels) === lower, "Hover actions must follow actual window ordering.")
        lower.ignoresMouseEvents = true
        settle()
        precondition(PanelHitTesting.frontmost(at: point, among: panels) === upper, "Mouse-through panels must not swallow regular hover actions.")
        upper.orderOut(nil)
        settle()
        precondition(PanelHitTesting.frontmost(at: point, among: panels) == nil, "Hidden panels must not receive regular hover actions.")
        lower.ignoresMouseEvents = false
        settle()
        precondition(PanelHitTesting.frontmost(at: NSPoint(x: frame.minX - 20, y: frame.minY - 20), among: panels) == nil,
                     "Typing outside a panel must remain unaffected.")
        checkSurface(in: lower)
        print("Passed 5 native NSPanel hit-testing checks.")
    }

    @MainActor private static func runForegroundFixture(_ application: NSApplication) {
        application.setActivationPolicy(.regular)
        application.finishLaunching()
        guard let screen = NSScreen.main else { fatalError("The foreground fixture requires WindowServer.") }
        let window = NSWindow(contentRect: NSRect(x: screen.visibleFrame.midX - 260, y: screen.visibleFrame.midY - 180,
                                                 width: 520, height: 360),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "IceScreen foreground input checks"
        window.isReleasedWhenClosed = false
        window.makeKeyAndOrderFront(nil)
        application.activate(ignoringOtherApps: true)
        withExtendedLifetime(window) { application.run() }
    }

    @MainActor private static func wait(_ message: String, until condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(10)
        while !autoreleasepool(invoking: condition) {
            precondition(Date() < deadline, message)
            autoreleasepool { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        }
    }

    // These checks run from main(), outside NSApplication.run(). Dispatch the
    // queued WindowServer events that drive window exposure and occlusion.
    @MainActor private static func processWindowEvents(for seconds: TimeInterval) {
        let until = Date().addingTimeInterval(seconds)
        repeat {
            autoreleasepool {
                if let event = NSApp.nextEvent(matching: .any, until: until, inMode: .default, dequeue: true) {
                    NSApp.sendEvent(event)
                }
                NSApp.updateWindows()
            }
        } while Date() < until
    }

    @MainActor private static func checkBackgroundPanels(_ application: NSApplication, screen: NSScreen) {
        var foreground: NSRunningApplication?
        var launchError: Error?
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.arguments = ["--foreground-fixture"]
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: CommandLine.arguments[1]), configuration: configuration) { app, error in
            DispatchQueue.main.async { foreground = app; launchError = error }
        }
        wait("The foreground fixture did not launch.") { foreground != nil || launchError != nil }
        if let launchError { fatalError("Foreground fixture launch failed: \(launchError)") }
        guard let foreground else { fatalError("Missing foreground fixture process.") }
        defer {
            precondition(foreground.terminate(), "The foreground fixture must terminate after checks.")
            wait("The foreground fixture did not exit.") { foreground.isTerminated }
        }
        let pid = foreground.processIdentifier
        wait("The independent fixture must own foreground focus.") {
            NSWorkspace.shared.frontmostApplication?.processIdentifier == pid && !application.isActive
        }
        let frame = NSRect(x: screen.visibleFrame.midX - 180, y: screen.visibleFrame.midY - 120, width: 360, height: 240)
        let lower = makePanel(frame)
        let upper = makePanel(frame.offsetBy(dx: 20, dy: 20))
        defer { lower.close(); upper.close() }
        let panels = [lower, upper]
        func assertBackground() {
            precondition(!application.isActive && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                         "Background panel interaction must preserve the independent foreground process.")
            precondition(panels.allSatisfy { !$0.isKeyWindow && !$0.isMainWindow },
                         "Background panels must stay non-key and non-main.")
        }
        let point = NSPoint(x: frame.midX, y: frame.midY)
        lower.orderFrontRegardless()
        upper.orderFrontRegardless()
        wait("WindowServer must target the upper background panel.") {
            PanelHitTesting.frontmost(at: point, among: panels) === upper
        }
        assertBackground()
        lower.orderFrontRegardless()
        wait("Background hit testing must follow WindowServer ordering.") {
            PanelHitTesting.frontmost(at: point, among: panels) === lower
        }
        assertBackground()
        lower.ignoresMouseEvents = true
        wait("A mouse-through background panel must not consume the hit target.") {
            PanelHitTesting.frontmost(at: point, among: panels) === upper
        }
        assertBackground()
        upper.orderOut(nil)
        wait("Hidden and mouse-through background panels must not receive hover actions.") {
            PanelHitTesting.frontmost(at: point, among: panels) == nil
        }
        assertBackground()
        lower.ignoresMouseEvents = false
        let surface = PanelSurface(frame: NSRect(origin: .zero, size: frame.size))
        lower.contentView = surface
        surface.layoutSubtreeIfNeeded()
        var clicks = 0
        surface.onContentClick = { clicks += 1 }
        for hovered in [false, true] {
            surface.setHovered(hovered)
            surface.layoutSubtreeIfNeeded()
            let local = surface.convert(NSPoint(x: 180, y: 120), to: nil)
            precondition(surface.target(atWindowPoint: local) is PanelInput,
                         "Background content must target the real PanelInput.")
            func event(_ type: NSEvent.EventType) -> NSEvent {
                NSEvent.mouseEvent(with: type, location: local, modifierFlags: [],
                                   timestamp: ProcessInfo.processInfo.systemUptime,
                                   windowNumber: lower.windowNumber, context: nil, eventNumber: 0,
                                   clickCount: 1, pressure: 1)!
            }
            let before = clicks
            assertBackground()
            // 通过真实 AppKit 分发和事件跟踪检查点击；硬件输入另行验收。
            application.postEvent(event(.leftMouseUp), atStart: true)
            application.sendEvent(event(.leftMouseDown))
            precondition(clicks == before + 1, "A background first click must dispatch exactly once.")
            settle()
            assertBackground()
        }
        let outside = NSPoint(x: frame.minX - 30, y: frame.midY)
        precondition(PanelHitTesting.frontmost(at: outside, among: panels) == nil,
                     "Input outside background panels must not target them.")
        checkHintPlacement(in: lower, assertBackground: assertBackground)
        lower.orderOut(nil)
        settle()
        precondition(PanelHitTesting.frontmost(at: point, among: panels) == nil,
                     "Closing all background panels must release the WindowServer target.")
        assertBackground()
        print("Passed background WindowServer ordering, mouse-through, hiding, AppKit first-click dispatch, and foreground PID preservation checks.")
    }

    @MainActor private static func renderedAXFrame(in host: NSView, identifier: String) -> NSRect {
        let deadline = Date().addingTimeInterval(10)
        var tree: [String] = []
        repeat {
            host.layoutSubtreeIfNeeded()
            var queue: [AnyObject] = [host]
            var visited = Set<ObjectIdentifier>()
            var index = 0
            tree.removeAll(keepingCapacity: true)
            while index < queue.count {
                let node = queue[index]
                index += 1
                guard visited.insert(ObjectIdentifier(node)).inserted else { continue }
                let full = node as? any NSAccessibilityProtocol
                let basic = node as? any NSAccessibilityElementProtocol
                let id = full?.accessibilityIdentifier() ?? basic?.accessibilityIdentifier?()
                let frame = full?.accessibilityFrame() ?? basic?.accessibilityFrame()
                if let frame, id == identifier, !frame.isEmpty { return frame }
                if tree.count < 80 {
                    tree.append("\(type(of: node)) id=\(id ?? "-") frame=\(frame.map(NSStringFromRect) ?? "-")")
                }
                queue += (full?.accessibilityChildren() ?? []).map { $0 as AnyObject }
                if let view = node as? NSView { queue += view.subviews.filter { !$0.isHiddenOrHasHiddenAncestor } }
            }
            processWindowEvents(for: 0.02)
        } while Date() < deadline
        print("AX lookup failed for \(identifier), window=\(host.window?.windowNumber ?? -1), visible=\(host.window?.isVisible == true), host=\(host.frame)\n" + tree.joined(separator: "\n"))
        preconditionFailure("Missing on-screen accessibility element: \(identifier)")
    }

    @MainActor private static func clickSettingsControl(in window: NSWindow, identifier: String) {
        let host = window.contentView!
        func find(_ view: NSView) -> NSRect? {
            guard !view.isHiddenOrHasHiddenAncestor else { return nil }
            if let marker = view as? SettingsControlMarkerView, marker.markerID == identifier,
               marker.window === window {
                // On macOS 14+ an unclipped view's visibleRect can span its entire
                // hosting column. Only the part inside the control is clickable.
                let visible = marker.bounds.intersection(marker.visibleRect)
                guard !visible.isEmpty else { return nil }
                return marker.convert(visible, to: nil)
            }
            for child in view.subviews {
                if let frame = find(child) { return frame }
            }
            return nil
        }
        // Let the incoming page settle before activating its control.
        processWindowEvents(for: 0.3)
        let deadline = Date().addingTimeInterval(10)
        repeat {
            host.layoutSubtreeIfNeeded()
            if let frame = find(host) {
                precondition(window.isVisible && window.frame.intersects(window.convertToScreen(frame)),
                             "The selected page must expose \(identifier) in the settings window.")
                let point = NSPoint(x: frame.midX, y: frame.midY)
                guard let hit = host.hitTest(host.superview?.convert(point, from: nil) ?? point) else {
                    preconditionFailure("The settings window did not receive input at \(identifier) \(frame).")
                }
                print("Settings control \(identifier) frame=\(frame) hit=\(type(of: hit))")
                // Native buttons track the physical pointer when handling mouseDown.
                // Use AppKit's activation API so the check can leave the cursor alone.
                var candidate: NSView? = hit
                while let view = candidate {
                    if let button = view as? NSButton {
                        precondition(button.isEnabled)
                        button.performClick(nil)
                        return
                    }
                    candidate = view.superview
                }
                // A plain SwiftUI button may be drawn directly by the hosting view.
                func mouse(_ type: NSEvent.EventType) -> NSEvent {
                    NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                       timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                       context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)!
                }
                let down = mouse(.leftMouseDown)
                NSApp.postEvent(mouse(.leftMouseUp), atStart: true)
                NSApp.sendEvent(down)
                processWindowEvents(for: 0.1)
                return
            }
            processWindowEvents(for: 0.02)
        } while Date() < deadline
        preconditionFailure("Missing rendered settings control marker: \(identifier)")
    }

    @MainActor private static func checkHintPlacement(in source: FloatingPanel, assertBackground: () -> Void) {
        let presenter = PanelHintPresenter()
        let original = source.frame
        defer { presenter.close(); source.alphaValue = 1; source.setFrame(original, display: true) }
        func checkCentered() {
            guard let hint = presenter.panel, let host = hint.contentView else { fatalError("Missing hint window.") }
            precondition(hint.parent === source, "AppKit must move the hint together with its source during a drag.")
            host.layoutSubtreeIfNeeded()
            precondition(hint.frame == source.contentRect(forFrameRect: source.frame), "Hint host must follow the source content frame.")
            precondition(host.frame.size == hint.frame.size && !host.isOpaque, "The transparent hosting view must fill its window.")
            precondition(hint.ignoresMouseEvents && !hint.canBecomeKey && !hint.isKeyWindow && !hint.isMainWindow,
                         "Hints must remain mouse-through and nonactivating.")
            precondition(PanelHitTesting.frontmost(at: NSPoint(x: source.frame.midX, y: source.frame.midY), among: [source]) === source,
                         "The hint must leave WindowServer hit testing on its source.")
            let rendered = renderedAXFrame(in: host, identifier: "panel.hint")
            precondition(abs(rendered.midX - source.frame.midX) < 2 && abs(rendered.midY - source.frame.midY) < 2,
                         "The rendered hint must be centered over its source: \(rendered), source: \(source.frame).")
            precondition(source.frame.insetBy(dx: -1, dy: -1).contains(rendered), "The rendered hint must fit inside the source.")
            assertBackground()
        }
        for message in ["自动隐藏已开启", "自动隐藏已关闭", "Auto-hide enabled", "Auto-hide disabled",
                        "无法调整来源进度，请检查系统设置中的自动化权限。", "Unable to seek in the source. Check Automation permission in System Settings."] {
            // Placement and multi-screen checks own the fixture lifetime, independent of dismissal.
            presenter.show(message, over: source, duration: 120)
            settle()
            checkCentered()
        }
        let existing = presenter.panel!
        for size in [NSSize(width: 180, height: 140), NSSize(width: 80, height: 40), NSSize(width: 440, height: 280)] {
            source.setFrame(NSRect(x: original.minX + 24, y: original.minY + 16, width: size.width, height: size.height), display: true)
            settle()
            precondition(presenter.panel === existing, "Moving and resizing must update the existing hint.")
            checkCentered()
        }
        for screen in NSScreen.screens {
            let visible = screen.visibleFrame
            for origin in [visible.origin, CGPoint(x: visible.maxX - source.frame.width, y: visible.maxY - source.frame.height)] {
                source.setFrameOrigin(origin)
                settle()
                checkCentered()
            }
        }
        source.alphaValue = 0
        precondition(existing.isVisible && existing.alphaValue > 0, "Auto-hiding the source must keep its hint readable.")
        presenter.show("替换提示", over: source)
        precondition(existing.parent == nil && !existing.isVisible && presenter.panel !== existing, "A replacement must detach and dismiss the previous hint.")
        presenter.close()
        precondition(presenter.panel == nil)
        let closing = makePanel(original)
        closing.orderFrontRegardless()
        presenter.show("Auto-hide enabled", over: closing)
        let orphan = presenter.panel!
        closing.close()
        precondition(presenter.panel == nil && !orphan.isVisible, "Closing the source must dismiss its hint immediately.")
        print("Passed native bilingual hint centering, movement, resizing, replacement, and input isolation checks.")
    }

    @MainActor private static func checkLanguageSettings() {
        let previousLanguage = L10n.language
        let suite = "org.icescreen.tests.language.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            defaults.removePersistentDomain(forName: suite)
            L10n.language = previousLanguage
        }
        let truncated = Data("{".utf8)
        defaults.set(truncated, forKey: "IceScreen.preferences.v1")
        precondition(SettingsStore(defaults: defaults).value == Preferences())
        precondition(defaults.data(forKey: "IceScreen.preferences.v1") == truncated)
        defaults.set(Data(#"{"panelOpacity":0.73,"autoHideOpacity":0.28}"#.utf8), forKey: "IceScreen.preferences.v1")
        let store = SettingsStore(defaults: defaults)
        precondition(store.value.language == .chinese && L10n.language == .chinese)
        let surface = PanelSurface(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        surface.setHovered(true)
        let chrome = surface.subviews.compactMap { $0 as? PanelChromeHost }.first!
        let resize = surface.subviews.compactMap { $0 as? PanelResizeHandle }.first!
        let sourceName = "终端 Terminal"
        surface.sourceAppName = sourceName
        let input = surface.subviews.compactMap { $0 as? PanelInput }.first!
        for width in [80, 189, 190, 239, 240, 320] {
            let size = CGSize(width: width, height: 180)
            if let label = chrome.state.sourceNameFrame(in: size) {
                precondition(!chrome.state.regions(in: size).contains { $0.frame.intersects(label) })
            }
        }
        precondition(chrome.state.sourceNameFrame(in: surface.bounds.size) != nil)
        surface.setHovered(false)
        precondition(chrome.state.sourceNameFrame(in: surface.bounds.size) == nil)
        surface.setHovered(true)
        let subscription = store.$value.sink { preferences in
            precondition(L10n.language == preferences.language, "Published settings must already use the selected language.")
            surface.applyAppearance(preferences, enhanced: false)
        }
        defer { subscription.cancel() }
        let regions = chrome.state.regions(in: surface.bounds.size).map(\.frame)
        for language in [AppLanguage.english, .chinese, .english] {
            let sidebarTitles = SettingsPage.allCases.map { $0.title(in: language) }
            let expected = language == .english
                ? ["General", "Shortcuts", "Panels", "Appearance", "Media", "Detection & Automation", "About"]
                : ["通用", "快捷键", "浮窗", "外观", "媒体", "检测与自动化", "关于"]
            precondition(sidebarTitles == expected, "Settings rows must use their explicit language, independently of the previous one.")
            store.value.language = language
            precondition(chrome.state.value.language == language, "Existing panel chrome must update language immediately.")
            precondition(chrome.state.value.sourceAppName == sourceName && input.toolTip == sourceName,
                         "The hover label and tooltip must preserve the source application's name.")
            precondition(chrome.state.regions(in: surface.bounds.size).map(\.frame) == regions,
                         "Language changes must preserve control targeting geometry.")
            precondition(chrome.state.detectionTitle == (language == .english ? "Disabled" : "未启用"))
            precondition(resize.toolTip == (language == .english ? "Drag to resize panel" : "拖动调整浮窗大小"))
            precondition(PanelAction.close.label == (language == .english ? "Close panel" : "关闭浮窗"))
            precondition(SettingsStore(defaults: defaults).value.language == language, "Language must survive reloading saved preferences.")
            precondition(store.value.panelOpacity == 0.73 && store.value.autoHideOpacity == 0.28)
        }
        let english = AppearanceSample.image(dark: false, language: .english)
        precondition(AppearanceSample.image(dark: false, language: .english) === english)
        precondition(AppearanceSample.image(dark: false, language: .chinese) !== english)
        precondition(AppearanceSample.image(dark: false, language: .english) !== english,
                     "The preview cache must keep only the latest language and appearance.")
        print("Passed native language persistence, live panel translation, and control geometry checks.")
    }

    @MainActor private static func checkSettingsResourceLifetime() {
        let previousLanguage = L10n.language
        let suite = "org.icescreen.tests.settings-lifetime.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let store = SettingsStore(defaults: defaults)
        store.value.language = .english
        store.value.autoHideOpacity = 0.27
        store.value.shortcut = Shortcut(keyCode: 12, option: true, control: true, function: false, label: "Q")
        let model = ApplicationModel(settings: store)
        let controller = SettingsWindowController(model: model, releaseDelay: .milliseconds(300))
        defer {
            controller.window?.close()
            model.shutdown()
            defaults.removePersistentDomain(forName: suite)
            L10n.language = previousLanguage
        }
        controller.state.selection = .appearance
        controller.state.showOriginal = true
        let monitor = model.hotkeys
        let hotkeysActive = model.hotkeysActive
        let expectedPreferences = store.value
        var frame = NSRect.zero
        weak var originalWindow: NSWindow?
        weak var originalHost: NSViewController?
        weak var originalPreview: AppearancePreviewView?
        autoreleasepool {
            controller.show()
            originalWindow = controller.window
            originalHost = controller.window?.contentViewController
            wait("Settings must construct the actual appearance preview.") { preview(in: controller.window?.contentView) != nil }
            originalPreview = preview(in: controller.window?.contentView)
            controller.window!.close()
            controller.show()
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        precondition(controller.window === originalWindow && controller.window!.isVisible,
                     "Reopening must cancel cleanup and reuse the settings window.")
        let images = controller.state.images
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("预览 \(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: file) }
        let sample = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 80, pixelsHigh: 60, bitsPerSample: 8,
                                      samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                      colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        memset(sample.bitmapData!, 255, sample.bytesPerRow * sample.pixelsHigh)
        try! sample.representation(using: .png, properties: [:])!.write(to: file)
        setenv("ICESCREEN_TEST_PICKED_IMAGE", file.path, 1)
        controller.chooseImage()
        unsetenv("ICESCREEN_TEST_PICKED_IMAGE")
        wait("The picker must exit before Settings shows the selected image.") {
            images.picker.processIdentifier == nil && images.image?.name == file.lastPathComponent
        }
        controller.chooseImage()
        let pickerPID = images.picker.processIdentifier!
        precondition(controller.window?.attachedSheet == nil && pickerPID != getpid())
        controller.state.selection = .general
        wait("Leaving Appearance must stop the picker.") { kill(pickerPID, 0) == -1 && errno == ESRCH }
        controller.state.selection = .appearance
        controller.chooseImage()
        let closingPID = images.picker.processIdentifier!
        autoreleasepool {
            let window = controller.window!
            let screen = window.screen!
            let visible = screen.visibleFrame
            // Exercise a non-maximized frame that fits the runner's 1024 × 674 pt desktop too.
            let requested = NSRect(x: visible.minX + 24, y: visible.minY + 12,
                                   width: min(840, visible.width - 48), height: min(600, visible.height - 24))
            window.setFrame(window.constrainFrameRect(requested, to: screen), display: true)
            window.contentView?.layoutSubtreeIfNeeded()
            processWindowEvents(for: 0.1)
            frame = window.frame
            print("Closing settings: requested=\(requested), actual=\(frame), visibleFrame=\(visible)")
            window.close()
        }
        wait("Closed settings must release their window, hosting controller, and preview.") {
            controller.window == nil && originalWindow == nil && originalHost == nil && originalPreview == nil
        }
        wait("Closing Settings must stop the picker.") { kill(closingPID, 0) == -1 && errno == ESRCH }
        precondition(images.image == nil && images.hasSelection && images.picker.processIdentifier == nil)
        precondition(model.hotkeys === monitor && model.hotkeysActive == hotkeysActive,
                     "Releasing settings must preserve the shortcut monitor.")
        precondition(model.hotkeys.shortcut == expectedPreferences.shortcut && !model.hotkeys.recording)
        precondition(SettingsStore(defaults: defaults).value == expectedPreferences,
                     "Releasing settings must preserve every saved preference.")
        controller.show()
        wait("Reopening must reload the selected image without reopening the picker.") {
            images.image?.name == file.lastPathComponent && images.picker.processIdentifier == nil
        }
        images.reset()
        wait("Rebuilt settings must construct the appearance preview.") { preview(in: controller.window?.contentView) != nil }
        controller.window!.contentView?.layoutSubtreeIfNeeded()
        processWindowEvents(for: 0.1)
        let restored = controller.window!.frame
        print("Rebuilt settings: beforeClose=\(frame), restored=\(restored)")
        precondition(restored == frame, "Rebuilt settings must restore the actual window geometry before closing.")
        precondition(controller.state.selection == .appearance && controller.state.showOriginal,
                     "Rebuilt settings must restore the selected page and comparison mode.")
        precondition(controller.window!.title == "IceScreen Settings")
        for language in [AppLanguage.chinese, .english] {
            store.value.language = language
            controller.updateTitle()
            precondition(controller.window!.title == (language == .english ? "IceScreen Settings" : "IceScreen 设置"))
            precondition(model.hotkeys.shortcut == expectedPreferences.shortcut)
        }
        checkSettingsPageTransitions(controller, store: store)
        let retainedSample = AppearanceSample.image(dark: false, language: .english)
        AppearanceSample.clearCache()
        precondition(AppearanceSample.image(dark: false, language: .english) !== retainedSample,
                     "Clearing sample caches must create new buffers on demand.")
        let panel = makePanel(CGRect(x: frame.minX, y: frame.minY, width: 320, height: 180))
        let liveView = FrameView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        panel.contentView = liveView
        panel.orderFrontRegardless()
        var rendered = false
        liveView.onFirstFrameRendered = { rendered = true }
        liveView.display(retainedSample)
        wait("A retained frame must still render after settings cache cleanup.") { rendered }
        liveView.releaseFrame()
        panel.close()
        print("Passed native settings release, reopen cancellation, window and preview disposal, state restoration, shortcut persistence, bilingual titles, and shared rendering checks.")
    }

    @MainActor private static func preview(in view: NSView?) -> AppearancePreviewView? {
        if let result = view as? AppearancePreviewView { return result }
        for child in view?.subviews ?? [] {
            if let result = preview(in: child) { return result }
        }
        return nil
    }

    @MainActor private static func checkSettingsPageTransitions(_ controller: SettingsWindowController, store: SettingsStore) {
        let window = controller.window!
        func markers(in view: NSView) -> [SettingsRowAnchor.Marker] {
            if let marker = view as? SettingsRowAnchor.Marker { return [marker] }
            return view.subviews.flatMap(markers(in:))
        }
        func anchor(_ page: SettingsPage) -> SettingsRowAnchor.Marker {
            func find() -> SettingsRowAnchor.Marker? {
                markers(in: window.contentView!).first { $0.page == page && $0.row?.window === window }
            }
            wait("Missing a real settings sidebar row for \(page).") { find() != nil }
            return find()!
        }
        func table(for marker: NSView) -> NSTableView {
            var ancestor = marker.superview
            while let view = ancestor {
                if let table = view as? NSTableView { return table }
                ancestor = view.superview
            }
            preconditionFailure("The settings sidebar must use the native selection and keyboard handler.")
        }
        func choose(_ page: SettingsPage) {
            let marker = anchor(page)
            let list = table(for: marker)
            let index = list.row(for: marker)
            precondition(index >= 0)
            list.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
            wait("Selecting a native row must update the settings page.") { controller.state.selection == page }
        }
        func selectionAnimation(_ row: NSTableRowView) -> CAKeyframeAnimation? {
            row.layer?.animation(forKey: "IceScreen.settings.selection") as? CAKeyframeAnimation
        }
        func sendArrow(down: Bool, repeating: Bool = false, at timestamp: TimeInterval = ProcessInfo.processInfo.systemUptime) {
            let characters = down ? "\u{f701}" : "\u{f700}"
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.function, .numericPad],
                                         timestamp: timestamp, windowNumber: window.windowNumber, context: nil,
                                         characters: characters, charactersIgnoringModifiers: characters,
                                         isARepeat: repeating, keyCode: down ? 125 : 126)!
            NSApp.postEvent(event, atStart: true)
            guard let next = NSApp.nextEvent(matching: .keyDown, until: Date(timeIntervalSinceNow: 1), inMode: .default, dequeue: true) else {
                preconditionFailure("The settings window must receive the posted arrow key.")
            }
            NSApp.sendEvent(next)
        }

        let pointer = SettingsPageMotion(keyboard: false, reduceMotion: false)
        let keyboard = SettingsPageMotion(keyboard: true, reduceMotion: false)
        let reduced = SettingsPageMotion(keyboard: false, reduceMotion: true)
        precondition(keyboard.sidebarDuration < pointer.sidebarDuration && reduced.sidebarDuration == 0.15)
        precondition(pointer.detailAnimation == .easeInOut(duration: 0.12)
                     && keyboard.detailAnimation == .easeInOut(duration: 0.09),
                     "The detail crossfade must start immediately for both pointer and keyboard selection.")
        precondition(reduced.detailAnimation == .easeInOut(duration: 0.15)
                     && SettingsPageMotion(keyboard: true, reduceMotion: true).detailAnimation == reduced.detailAnimation)
        choose(.general)
        let first = anchor(.general)
        let last = anchor(.about)
        let list = table(for: first)
        let origin = first.row!, destination = last.row!
        let from = list.convert(origin.bounds, from: origin), to = list.convert(destination.bounds, from: destination)
        precondition(SettingsPageMotion.selectionFrame(from: from, to: to, at: 0) == from)
        precondition(SettingsPageMotion.selectionFrame(from: from, to: to, at: 1) == to)
        let middle = SettingsPageMotion.selectionFrame(from: from, to: to, at: 0.5)
        precondition(middle.midY > min(from.midY, to.midY) && middle.midY < max(from.midY, to.midY))
        precondition(middle.height > min(from.height, to.height))
        let motion = first.sidebar!
        motion.stop()
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            // Step the real layer clock. First-frame and interruption checks
            // must not depend on the WindowServer or a busy runner's frame rate.
            let clock = list.layer!
            let speed = clock.speed, offset = clock.timeOffset
            let now = clock.convertTime(CACurrentMediaTime(), from: nil)
            clock.speed = 0
            clock.timeOffset = now
            defer { motion.stop(); clock.timeOffset = offset; clock.speed = speed }
            choose(.about)
            guard let leg = selectionAnimation(destination) else { preconditionFailure("Missing native row animation.") }
            precondition(list.convert(destination.bounds, from: destination) == to && list.selectedRow == list.row(for: last),
                         "Animation must leave target geometry and selection at their real coordinates.")
            func inList(_ frame: CGRect, of row: NSTableRowView) -> CGRect {
                let layer = row.layer!
                return list.convert(row.convertFromLayer(layer.convert(frame, from: layer.superlayer)), from: row)
            }
            func keyframe(_ row: NSTableRowView, _ animation: CAKeyframeAnimation, at index: Int = 0) -> CGRect {
                let layer = row.layer!, sample = CALayer()
                sample.bounds = layer.bounds
                sample.anchorPoint = layer.anchorPoint
                sample.position = layer.position
                sample.transform = (animation.values![index] as! NSValue).caTransform3DValue
                return inList(sample.frame, of: row)
            }
            func coincides(_ a: CGRect, _ b: CGRect) -> Bool {
                [a.minX - b.minX, a.minY - b.minY, a.maxX - b.maxX, a.maxY - b.maxY]
                    .allSatisfy { abs($0) * window.backingScaleFactor < 1 }
            }
            precondition(coincides(keyframe(destination, leg), from), "The first frame must match the real source row.")
            CATransaction.flush()
            clock.timeOffset = now + leg.duration * 0.5
            CATransaction.flush()
            wait("The native selection must reach its intervening presentation frame.") {
                guard let visible = destination.layer?.presentation() else { return false }
                return coincides(inList(visible.frame, of: destination), middle)
            }
            let interrupted = inList(destination.layer!.presentation()!.frame, of: destination)
            choose(.general)
            guard let returning = selectionAnimation(origin) else { preconditionFailure("Missing return from the current frame.") }
            precondition(coincides(keyframe(origin, returning), interrupted) && selectionAnimation(destination) == nil,
                         "Reversing must take over the existing motion with one moving row.")
            motion.stop()
            AppearanceSample.clearCache()
            let appearance = anchor(.appearance).row!
            let target = list.convert(appearance.bounds, from: appearance)
            let appearanceStart = clock.timeOffset
            choose(.appearance)
            wait("Entering Appearance must present its original sample while the sidebar is in flight.") {
                guard let contents = preview(in: window.contentView)?.surface.frameView.layer?.contents else { return false }
                return CFGetTypeID(contents as CFTypeRef) == IOSurfaceGetTypeID()
            }
            guard let arrival = selectionAnimation(appearance) else { preconditionFailure("Appearance lost its sidebar transition.") }
            precondition(coincides(keyframe(appearance, arrival), from))
            CATransaction.flush()
            clock.timeOffset = appearanceStart + arrival.duration * 0.5
            CATransaction.flush()
            let halfway = SettingsPageMotion.selectionFrame(from: from, to: target, at: 0.5)
            wait("The Appearance highlight must travel through its intermediate frame.") {
                guard let visible = appearance.layer?.presentation() else { return false }
                return coincides(inList(visible.frame, of: appearance), halfway)
            }
            choose(.general)
            precondition(coincides(keyframe(origin, selectionAnimation(origin)!), halfway))

            motion.stop()
            CATransaction.flush()
            precondition(window.makeFirstResponder(list))
            var shown = from
            var timestamp = ProcessInfo.processInfo.systemUptime
            for down in [true, false] {
                let pages = down ? SettingsPage.allCases : Array(SettingsPage.allCases.reversed())
                for (index, page) in pages.dropFirst().enumerated() {
                    let repeating = index > 0
                    let interval = repeating ? NSEvent.keyRepeatInterval : 0.04
                    timestamp += interval
                    sendArrow(down: down, repeating: repeating, at: timestamp)
                    wait("An arrow must select the next real page immediately.") { controller.state.selection == page }
                    let row = anchor(page).row!
                    let target = list.convert(row.bounds, from: row)
                    guard let leg = selectionAnimation(row) else {
                        precondition(coincides(shown, target), "Only a highlight already at its target can settle immediately.")
                        shown = target
                        continue
                    }
                    let firstStep = down && index == 0
                    let expected = SettingsPageMotion(keyboard: true, reduceMotion: false, arrowInterval: firstStep ? nil : interval)
                    precondition(abs(leg.duration - expected.sidebarDuration) < 0.0001)
                    precondition(coincides(keyframe(row, leg), shown), "Repeated arrows must take over the visible highlight.")
                    let steps = leg.values!.count - 1
                    let sample = firstStep ? steps / 2 : steps * 2 / 3
                    let mid = keyframe(row, leg, at: sample)
                    if !firstStep {
                        let before = keyframe(row, leg, at: sample - 1)
                        let after = keyframe(row, leg, at: sample + 1)
                        precondition(abs((mid.midY - before.midY) - (after.midY - mid.midY)) < 0.001,
                                     "The native highlight must cruise through the repeat boundary.")
                        precondition(mid.height <= max(shown.height, target.height) + 0.01)
                        precondition(mid.midY >= min(shown.midY, target.midY) - 0.01 && mid.midY <= max(shown.midY, target.midY) + 0.01)
                    }
                    CATransaction.flush()
                    clock.timeOffset += leg.duration * Double(sample) / Double(steps)
                    CATransaction.flush()
                    wait("The retargeted highlight must actually reach the sampled frame.") {
                        guard let visible = row.layer?.presentation() else { return false }
                        return coincides(inList(visible.frame, of: row), mid)
                    }
                    shown = inList(row.layer!.presentation()!.frame, of: row)
                }
            }
        } else {
            choose(.about)
        }
        choose(.media)
        choose(.about)
        SettingsControlMarker.openedURL = nil
        clickSettingsControl(in: window, identifier: "about.github")
        wait("After rapid selection the About link must open the project page.") {
            SettingsControlMarker.openedURL?.absoluteString == "https://github.com/inwf/IceScreen"
        }
        choose(.general)
        motion.move(from: .about, to: .general, motion: reduced)
        precondition(selectionAnimation(origin) == nil && selectionAnimation(destination) == nil)
        precondition(window.makeFirstResponder(list))
        sendArrow(down: true)
        wait("Down Arrow must navigate from General to Shortcuts.") { controller.state.selection == .keyboard }
        sendArrow(down: true)
        wait("The sidebar must retain arrow navigation during the transition.") { controller.state.selection == .floatingWindows }
        for language in [AppLanguage.chinese, .english] {
            store.value.language = language
            processWindowEvents(for: 0.05)
            let selected = anchor(.floatingWindows)
            let rebuilt = table(for: selected)
            precondition(controller.state.selection == .floatingWindows && rebuilt.selectedRow == rebuilt.row(for: selected))
            precondition(selectionAnimation(selected.row!) == nil, "A language rebuild must settle the native highlight.")
        }
        store.value.cornerRadius = 3
        precondition(window.makeFirstResponder(table(for: anchor(.floatingWindows))))
        sendArrow(down: true)
        wait("Down Arrow must reopen Appearance.") { controller.state.selection == .appearance }
        clickSettingsControl(in: window, identifier: "appearance.default.cornerRadius")
        wait("The Appearance button must reset the corner radius after keyboard navigation.") {
            store.value.cornerRadius == Preferences().cornerRadius
        }
        print("Passed settings sidebar geometry, Appearance navigation and reversal, detail animation timing, controls, reduced motion, keyboard repeats, and bilingual checks.")
    }

    @MainActor private static func checkAppearancePreview(in screen: NSRect) {
        let window = NSWindow(contentRect: NSRect(x: screen.midX - 220, y: screen.midY - 110, width: 440, height: 220),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let controller = AppearancePreviewController()
        window.contentViewController = controller
        window.setContentSize(NSSize(width: 440, height: 220))
        let preview = controller.preview
        defer { preview.releasePreview(); window.close() }
        var preferences = Preferences()
        preferences.cornerRadius = 30
        preferences.panelTransparency = 0.6
        preferences.enhanceContrast = true
        preferences.contrastStrength = 0.37
        preferences.sharpnessStrength = 0.81
        preferences.hoverBlur = 0.8
        var rendered = false
        func waitForPreview(_ stage: String) {
            let deadline = ProcessInfo.processInfo.systemUptime + 10
            while !rendered {
                let view = preview.surface.frameView
                precondition(view.renderFailure == nil && ProcessInfo.processInfo.systemUptime < deadline,
                             "\(stage): \(view.renderingState), preview=\(preview.bounds), surface=\(preview.surface.frame), hidden=\(preview.isHiddenOrHasHiddenAncestor), occlusion=\(window.occlusionState.rawValue)")
                processWindowEvents(for: 0.02)
            }
        }
        preview.surface.frameView.onFirstFrameRendered = { rendered = true }
        preview.update(preferences, original: false, dark: false)
        preview.layoutSubtreeIfNeeded()
        settle()
        precondition(!rendered && !window.isVisible, "Prepare the static sample while its window is still hidden.")
        window.orderFrontRegardless()
        waitForPreview("Ordering in the preloaded preview must render its sample without a tab change")

        for cycle in 1...2 {
            window.orderOut(nil)
            processWindowEvents(for: 0.1)
            precondition(!window.isVisible && preview.window === window)
            rendered = false
            preview.surface.frameView.onFirstFrameRendered = { rendered = true }
            window.orderFrontRegardless()
            waitForPreview("Reopening the same preview must repaint its cached sample (cycle \(cycle))")
        }

        preview.isHidden = true
        settle()
        rendered = false
        preview.surface.frameView.onFirstFrameRendered = { rendered = true }
        preview.isHidden = false
        waitForPreview("Revealing the preview tab must repaint its static frame")
        precondition(preview.surface.layer!.cornerRadius == 30 && abs(preview.surface.alphaValue - 0.4) < 0.001)
        precondition(preview.surface.frameView.layer!.cornerRadius == 30 && preview.surface.frameView.layer!.masksToBounds,
                     "The preview image must retain the requested corner clipping.")
        precondition(preview.surface.frameView.enhanced && preview.surface.hoverBlur == 0.8)
        precondition(preview.surface.frameView.enhancement.contrast == 0.37 && preview.surface.frameView.enhancement.sharpness == 0.81)
        let contentPoint = preview.convert(CGPoint(x: preview.bounds.midX, y: preview.bounds.midY), to: preview.superview)
        precondition(preview.hitTest(contentPoint) === preview, "Preview content must not route to floating-window gestures.")
        precondition(!preview.mouseDownCanMoveWindow, "Preview content must not start dragging the settings window.")
        func hover(_ inside: Bool) {
            let event = NSEvent.enterExitEvent(with: inside ? .mouseEntered : .mouseExited,
                                              location: .zero, modifierFlags: [], timestamp: 0,
                                              windowNumber: window.windowNumber, context: nil,
                                              eventNumber: 0, trackingNumber: 0, userData: nil)!
            if inside { preview.mouseEntered(with: event) } else { preview.mouseExited(with: event) }
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            precondition(preview.pointerInside == inside)
        }
        hover(true)
        let shade = preview.surface.subviews.compactMap { $0 as? PanelDimView }.first!
        precondition(!shade.isHidden, "Pointer entry must show the configured edge shade without a toggle.")
        preferences.dimOnHover = false
        preview.update(preferences, original: false, dark: false)
        precondition(shade.isHidden, "Disabling the shade while hovered must update the preview immediately.")
        preferences.autoHide = true
        preview.update(preferences, original: false, dark: false)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        precondition(preview.surface.alphaValue == 0, "Auto-hide must hide the entire sample under the pointer.")
        precondition(!preview.trackingAreas.isEmpty, "The stationary parent must retain hover tracking while the sample is invisible.")
        for (transparency, expectedAlpha) in [(0.72, 0.28), (0.0, 1.0), (1.0, 0.0), (0.85, 0.15)] {
            preferences.autoHideTransparency = transparency
            preview.update(preferences, original: false, dark: false)
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            precondition(abs(preview.surface.alphaValue - expectedAlpha) < 0.001,
                         "The hovered preview must render the selected transparency.")
        }
        hover(false)
        precondition(abs(preview.surface.alphaValue - 0.4) < 0.001, "Pointer exit must restore the selected opacity.")
        preferences.autoHide = false
        preferences.autoHideTransparency = 1
        preview.update(preferences, original: false, dark: false, mode: .hidden)
        precondition(preview.surface.alphaValue == 0 && !preview.pointerInside, "Hidden transparency must preview without hover or auto-hide.")
        preferences.dimOnHover = true
        preferences.autoHide = true
        preview.update(preferences, original: false, dark: false, mode: .edges)
        precondition(!shade.isHidden && abs(preview.surface.alphaValue - 0.4) < 0.001, "Edge editing must show the controls even when auto-hide is enabled.")
        hover(true)
        preview.update(preferences, original: false, dark: false, mode: .normal)
        precondition(shade.isHidden && abs(preview.surface.alphaValue - 0.4) < 0.001, "Normal editing must override actual hover.")
        preview.update(preferences, original: false, dark: false)
        precondition(preview.surface.alphaValue == 0, "Ending the override must restore actual hover.")
        hover(false)
        preferences.autoHide = false
        preview.update(preferences, original: true, dark: false)
        precondition(!preview.surface.frameView.enhanced && preferences.enhanceContrast,
                     "Comparing the original must leave the actual preference enabled.")
        precondition(preview.surface.frameView.enhancement.contrast == 0.37 && preview.surface.frameView.enhancement.sharpness == 0.81,
                     "Original comparison must preserve both configured enhancement strengths.")
        preview.update(preferences, original: false, dark: true)
        precondition(preview.surface.frameView.enhanced)
        window.setContentSize(NSSize(width: 480, height: 220))
        preview.layoutSubtreeIfNeeded()
        precondition(preview.bounds.contains(preview.surface.frame), "Resizing must retain the full sample inside the preview.")
        checkImportedAppearance(in: preview, preferences: preferences)
        print("Passed native appearance rendering, pointer hover and hiding, image decoding, live settings, and input isolation checks.")
    }

    @MainActor private static func checkImportedAppearance(in preview: AppearancePreviewView, preferences: Preferences) {
        let folder = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/tmp/appearance-\(UUID().uuidString)")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let png = folder.appendingPathComponent("sample.png")
            let context = CGContext(data: nil, width: 1600, height: 800, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.clear(CGRect(x: 0, y: 0, width: 1600, height: 800))
            context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 800, height: 800))
            let destination = CGImageDestinationCreateWithURL(png as CFURL, UTType.png.identifier as CFString, 1, nil)!
            CGImageDestinationAddImage(destination, context.makeImage()!, nil)
            precondition(CGImageDestinationFinalize(destination))
            let image = try AppearanceImage.load(from: png)
            precondition(CVPixelBufferGetWidth(image.pixels) == 640 && CVPixelBufferGetHeight(image.pixels) == 320,
                         "Imported images must be downsampled without changing their aspect ratio.")
            CVPixelBufferLockBaseAddress(image.pixels, .readOnly)
            let bytes = CVPixelBufferGetBaseAddress(image.pixels)!.assumingMemoryBound(to: UInt8.self)
            let row = CVPixelBufferGetBytesPerRow(image.pixels) * 160
            precondition(bytes[row + 128 * 4 + 2] == 255 && bytes[row + 128 * 4 + 3] == 255)
            precondition(bytes[row + 560 * 4 + 3] == 0, "PNG alpha must survive decoding.")
            CVPixelBufferUnlockBaseAddress(image.pixels, .readOnly)
            var rendered = false
            preview.surface.frameView.onFirstFrameRendered = { rendered = true }
            preview.update(preferences, original: false, dark: false, image: image)
            preview.layoutSubtreeIfNeeded()
            let deadline = Date().addingTimeInterval(3)
            while !rendered {
                precondition(preview.surface.frameView.renderFailure == nil, preview.surface.frameView.renderingState)
                precondition(Date() < deadline, "The enhanced imported preview must render. \(preview.surface.frameView.renderingState)")
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            precondition(abs(preview.surface.frame.width / preview.surface.frame.height - 2) < 0.001)
            precondition(preview.surface.frameView.layer!.isOpaque == false)
            let layer = preview.surface.frameView.layer!
            precondition(CFGetTypeID(layer.contents! as CFTypeRef) == CGImage.typeID
                         && layer.sublayers?.contains(where: { $0 is CAMetalLayer }) != true,
                         "The enhanced preview must present its prepared image without a window drawable.")
            preview.update(preferences, original: true, dark: false, image: image)
            precondition(layer.contents as AnyObject? === CVPixelBufferGetIOSurface(image.pixels)!.takeUnretainedValue(),
                         "Compare original must immediately display the decoded image.")
            preview.update(preferences, original: false, dark: true, image: image)
            preview.layoutSubtreeIfNeeded()
            precondition(abs(preview.surface.frame.width / preview.surface.frame.height - 2) < 0.001,
                         "An appearance change must keep the imported image.")
            let sample = AppearanceSample.image(dark: true, language: preferences.language)
            let originalSample = CVPixelBufferGetIOSurface(sample)!.takeUnretainedValue()
            #if PANEL_EVENT_DIAGNOSTICS
            preview.surface.frameView.simulateStillRenderFailure = true
            #endif
            preview.update(preferences, original: false, dark: true)
            precondition(layer.contents as AnyObject? === originalSample,
                         "Reset must replace the imported image before enhancement finishes.")
            preview.layoutSubtreeIfNeeded()
            precondition(abs(preview.surface.frame.width / preview.surface.frame.height - 16.0 / 9) < 0.001,
                         "Restoring the example must restore its original aspect ratio.")
            #if PANEL_EVENT_DIAGNOSTICS
            wait("The preview must report failed enhancement.") { preview.surface.frameView.renderFailure != nil }
            precondition(layer.contents as AnyObject? === originalSample,
                         "Failed enhancement must leave the new sample visible.")
            preview.surface.frameView.simulateStillRenderFailure = false
            #endif
            preview.update(preferences, original: false, dark: false)
            wait("A later enhancement must replace the original sample.") {
                guard let contents = layer.contents else { return false }
                return preview.surface.frameView.renderFailure == nil && CFGetTypeID(contents as CFTypeRef) == CGImage.typeID
            }
            let rotated = folder.appendingPathComponent("portrait.jpg")
            let jpeg = CGImageDestinationCreateWithURL(rotated as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
            CGImageDestinationAddImage(jpeg, context.makeImage()!, [kCGImagePropertyOrientation: 6] as CFDictionary)
            precondition(CGImageDestinationFinalize(jpeg))
            let portrait = try AppearanceImage.load(from: rotated)
            precondition(CVPixelBufferGetWidth(portrait.pixels) == 180 && CVPixelBufferGetHeight(portrait.pixels) == 360,
                         "Image import must honor EXIF orientation.")
            let invalid = folder.appendingPathComponent("invalid.png")
            try Data("invalid image".utf8).write(to: invalid)
            do {
                _ = try AppearanceImage.load(from: invalid)
                fatalError("Unreadable images must return an actionable error.")
            } catch AppearanceImage.ImageError.unreadable {}
            let images = AppearanceImageStore()
            precondition(!images.acceptDrop([]) && !images.acceptDrop([png, rotated]))
            precondition(!images.acceptDrop([URL(string: "https://example.org/image.png")!]))
            precondition(!images.isLoading && !images.hasSelection)
            images.load(.dropped(invalid))
            precondition(images.acceptDrop([png]))
            wait("The imported preview must finish decoding.") { !images.isLoading }
            precondition(images.error == nil && images.image?.name == png.lastPathComponent && images.hasSelection)
            let originalID = images.image!.id
            images.load(.picked(Data("invalid bookmark".utf8)))
            wait("An invalid file bookmark must fail without replacing the preview.") { !images.isLoading }
            precondition(images.error != nil && images.image?.id == originalID)

            images.releaseDecodedImage()
            precondition(images.image == nil && images.hasSelection, "Cache cleanup must preserve the selected file reference.")
            images.restoreIfNeeded()
            wait("The selected preview must decode again after cleanup.") { !images.isLoading }
            precondition(images.error == nil && images.image?.id != originalID && images.image != nil)
            precondition(CVPixelBufferGetWidth(images.image!.pixels) == 640)
            images.releaseDecodedImage()
            images.restoreIfNeeded()
            images.reset()
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            precondition(images.image == nil && !images.hasSelection && !images.isLoading,
                         "A cancelled restore must not repopulate a reset preview.")
        } catch { fatalError("Appearance import check failed: \(error)") }
    }

    @MainActor private static func checkPreviewTransition(in screen: NSRect) {
        let rect = NSRect(x: screen.midX - 160, y: screen.midY - 100, width: 320, height: 200)
        var buffer: CVPixelBuffer?
        precondition(CVPixelBufferCreate(kCFAllocatorDefault, 320, 200, kCVPixelFormatType_32BGRA,
                                        nil, &buffer) == kCVReturnSuccess)
        let pixels = buffer!
        CVPixelBufferLockBaseAddress(pixels, [])
        memset(CVPixelBufferGetBaseAddress(pixels)!, 255, CVPixelBufferGetBytesPerRow(pixels) * 200)
        CVPixelBufferUnlockBaseAddress(pixels, [])
        func wait(_ condition: () -> Bool) {
            let deadline = Date().addingTimeInterval(3)
            while !condition() {
                precondition(Date() < deadline, "Timed out waiting for the real preview renderer or transition.")
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
        }

        let panel = CGRect(x: screen.maxX - 120, y: screen.minY + 20, width: 96, height: 60)
        let origin = PreviewTransitionLayout(panel: panel, previewSize: rect.size, viewport: .full)!
        let opening = PreviewPresentation(contentRect: rect, origin: origin, reduceMotion: false)
        defer { opening.dispose() }
        opening.start()
        precondition(!opening.isRevealed && opening.clipView.layer!.opacity == 0,
                     "The preview must remain transparent until its first rendered frame.")
        let tagged = AppearanceImage.makeBuffer(width: 320, height: 200, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)!
        opening.frameView.displayCapture(tagged)
        wait { opening.isRevealed }
        precondition(opening.frameView.layer?.contents as AnyObject? === CVPixelBufferGetIOSurface(tagged)!.takeUnretainedValue()
                     && opening.frameView.layer?.sublayers?.contains(where: { $0 is CAMetalLayer }) != true,
                     "The preview must present a tagged capture directly.")
        precondition(!opening.window.isKeyWindow && !opening.window.canBecomeKey,
                     "Preview animation must not acquire keyboard focus.")
        let clip = opening.clipView.layer!
        let size = (clip.animation(forKey: "preview.bounds.size") as? CAKeyframeAnimation)?.values?.first as? NSValue
        guard let start = size?.sizeValue,
              let route = (clip.animation(forKey: "preview.position") as? CAKeyframeAnimation)?.values as? [NSValue],
              route.count == 3 else {
            preconditionFailure("The opening must travel through an overshoot point.")
        }
        precondition(start == panel.size && opening.window.frame.contains(panel))
        let container = opening.clipView.superview!
        let thumbnail = container.convertToLayer(container.convert(opening.window.convertFromScreen(panel), from: nil))
        let panelPosition = CGPoint(x: thumbnail.minX + thumbnail.width * clip.anchorPoint.x,
                                    y: thumbnail.minY + thumbnail.height * clip.anchorPoint.y)
        precondition(route[0].pointValue == panelPosition, "The preview must start at the panel's screen position.")
        precondition(route[1].pointValue == PreviewTransitionLayout.overshoot(from: route[0].pointValue, to: route[2].pointValue)
                     && route[1].pointValue != route[2].pointValue, "Overshoot must follow the incoming direction.")
        let fixedFrame = opening.window.frame
        settle()
        precondition(opening.window.frame == fixedFrame && opening.frameView.bounds.size == rect.size,
                     "Preview animation must preserve window and drawable dimensions.")
        var dismissed = false
        opening.dismiss(animated: true) { dismissed = true }
        precondition(opening.window.ignoresMouseEvents, "A fading preview must immediately release mouse input.")
        let returning = clip.animation(forKey: "preview.bounds.size") as? CABasicAnimation
        let position = clip.animation(forKey: "preview.position") as? CABasicAnimation
        precondition((returning?.toValue as? NSValue)?.sizeValue == panel.size
                     && (position?.toValue as? NSValue)?.pointValue == panelPosition,
                     "Closing during the opening must target the original panel.")

        let replacement = PreviewPresentation(contentRect: rect, origin: origin, reduceMotion: true)
        defer { replacement.dispose() }
        replacement.start()
        replacement.frameView.displayCapture(pixels)
        wait { replacement.isRevealed }
        precondition(replacement.frameView.layer?.sublayers?.contains(where: { $0 is CAMetalLayer }) == true,
                     "Untagged preview frames must retain the Metal fallback.")
        precondition(replacement.clipView.layer!.animation(forKey: "preview.position") == nil
                     && replacement.clipView.layer!.animation(forKey: "preview.transform") == nil
                     && replacement.frameView.layer!.animation(forKey: "preview.transform") == nil,
                     "Reduced motion must reveal without changing position or scale.")
        wait { dismissed }
        precondition(!opening.window.isVisible && replacement.window.isVisible,
                     "Completing an old dismissal must not close the new preview.")

        let cancelled = PreviewPresentation(contentRect: rect, origin: origin)
        cancelled.start()
        cancelled.dismiss(animated: true) {}
        cancelled.frameView.displayCapture(tagged)
        settle()
        precondition(!cancelled.window.isVisible && !cancelled.isRevealed,
                     "Cancelling before the first frame must not reveal a late preview.")
        print("Passed native preview first-frame, panel transition, cancellation, replacement, and reduced-motion checks.")
    }

    @MainActor private static func checkRegionCaptureTransition(in screen: NSRect) {
        let source = CGRect(x: screen.minX + 24, y: screen.minY + 24, width: 320, height: 192)
        let target = makePanel(CGRect(x: screen.maxX - 216, y: screen.maxY - 176, width: 192, height: 128))
        let surface = PanelSurface(frame: CGRect(origin: .zero, size: target.frame.size))
        target.contentView = surface
        target.orderFrontRegardless()
        defer { target.close() }
        surface.layoutSubtreeIfNeeded()
        let view = surface.frameView
        let destination = target.convertToScreen(surface.convert(surface.bounds, to: nil))
        let selector = RegionSelector()
        var result: RegionSelector.Selection?
        let top = NSScreen.screens.first!.frame.maxY
        let sourceFrame = CGRect(x: source.minX, y: top - source.maxY, width: source.width, height: source.height)
        selector.select(frame: sourceFrame) {
            result = $0
        }
        let picker = NSApp.windows.first { $0.isVisible && $0.contentView is RegionSurface }!
        let drag = picker.contentView as! RegionSurface
        let raw = CGRect(x: 315, y: 186, width: 5, height: 6)
        let selected = picker.convertToScreen(drag.convert(raw, to: nil))
        func event(_ type: NSEvent.EventType, _ point: CGPoint, in view: RegionSurface) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: [], timestamp: 0,
                               windowNumber: view.window!.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        drag.mouseDown(with: event(.leftMouseDown, CGPoint(x: raw.maxX, y: raw.maxY), in: drag))
        drag.mouseUp(with: event(.leftMouseUp, CGPoint(x: raw.minX, y: raw.minY), in: drag))
        guard let result else { preconditionFailure("Releasing a valid reverse drag must commit a region.") }
        let opening = result.transition
        defer { opening.finish() }
        precondition(!selector.isPresented && !picker.isVisible && opening.window.ignoresMouseEvents
                     && !opening.window.canBecomeKey && !opening.window.isKeyWindow)
        precondition(drag.outline.superlayer === opening.window.contentView?.layer,
                     "Releasing the pointer must transfer the same selection outline.")
        precondition(result.viewport.sourceRect(in: source.size).width > raw.width,
                     "The selected edge must exercise minimum crop clamping.")

        var buffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        precondition(CVPixelBufferCreate(nil, 192, 128, kCVPixelFormatType_32BGRA, attributes, &buffer) == kCVReturnSuccess)
        let pixels = buffer!
        let ioSurface = CVPixelBufferGetIOSurface(pixels)!.takeUnretainedValue()
        IOSurfaceSetValue(ioSurface, kIOSurfaceICCProfile, CGColorSpace(name: CGColorSpace.sRGB)!.copyICCData()!)
        var staleCallback = false
        view.onFirstFrameRendered = { staleCallback = true }
        view.displayCapture(pixels)
        var finished = 0
        opening.attach(to: surface) { finished += 1 }
        CATransaction.flush()
        processWindowEvents(for: 0.05)
        precondition(!staleCallback && !opening.isRevealed && drag.outline.opacity == 1,
                     "Committing a queued frame from the previous region must leave the outline waiting.")
        let center = CGPoint(x: destination.midX, y: destination.midY)
        wait("The real panel must still receive pointer input while waiting for a frame.") {
            NSWindow.windowNumber(at: center, belowWindowWithWindowNumber: 0) == target.windowNumber
                && surface.target(atWindowPoint: target.convertPoint(fromScreen: center)) is PanelInput
        }
        let clock = opening.window.contentView!.layer!
        let speed = clock.speed, offset = clock.timeOffset
        let now = clock.convertTime(CACurrentMediaTime(), from: nil)
        clock.speed = 0
        clock.timeOffset = now
        view.displayCapture(pixels)
        wait("A fresh IOSurface must reveal the selected region.") { opening.isRevealed }
        let expected = PreviewTransitionLayout(panel: destination, previewSize: source.size, viewport: result.viewport)!
        func checkPreviewOrigin() {
            let origin = QuickLookPreview.transitionOrigin(for: surface, previewSize: source.size, viewport: result.viewport)
            precondition(origin?.thumbnail == expected.thumbnail && origin?.image == expected.image,
                         "Space preview must open and return at the floating panel, preserving the selected crop.")
        }
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let canvas = opening.window.contentView!
            let clip = view.superview!.layer!
            guard view.window === opening.window, let leg = clip.animation(forKey: "region.transform") as? CABasicAnimation,
                  let initial = (leg.fromValue as? NSValue)?.caTransform3DValue else {
                preconditionFailure("The real frame view must travel on the click-through window.")
            }
            precondition(opening.window.frame.origin != target.frame.origin)
            checkPreviewOrigin()
            let sample = CALayer()
            sample.bounds = clip.bounds
            sample.position = clip.position
            sample.anchorPoint = clip.anchorPoint
            sample.transform = initial
            let first = opening.window.convertToScreen(canvas.convert(canvas.convertFromLayer(sample.frame), to: nil))
            precondition(abs(first.minX - selected.minX) < 0.01 && abs(first.minY - selected.minY) < 0.01
                         && abs(first.width - raw.width) < 0.01 && abs(first.height - raw.height) < 0.01)
            precondition(view.layer?.animation(forKey: "region.transform") != nil && leg.duration == 0.32)
        }
        clock.timeOffset = offset
        clock.speed = speed
        wait("The frame must return to the real floating panel.") { opening.isFinished }
        precondition(finished == 1 && view.superview === surface && !opening.window.isVisible
                     && target.convertToScreen(view.convert(view.bounds, to: nil)) == destination)
        checkPreviewOrigin()

        let quickCrop = Viewport(rect: CGRect(x: 0.125, y: 0.25, width: 0.5, height: 0.375))
        guard let interrupted = RegionCaptureTransition(quickCapture: quickCrop, in: sourceFrame) else {
            preconditionFailure("A quick capture on a visible screen must create a region transition.")
        }
        let quickStart = CGRect(x: source.minX + 40, y: source.minY + 72, width: 160, height: 72)
        precondition(interrupted.window.frame == quickStart.insetBy(dx: -2, dy: -2) && interrupted.window.ignoresMouseEvents,
                     "Quick capture must begin at the detected area and preserve pointer input.")
        interrupted.attach(to: surface) {}
        view.displayCapture(pixels)
        wait("The next selection must be interruptible during its flight.") { interrupted.isRevealed }
        interrupted.finish()
        let reduced = RegionCaptureTransition(selection: selected, crop: selected, outline: CALayer(), reduceMotion: true)
        reduced.attach(to: surface) {}
        defer { reduced.finish() }
        CATransaction.flush()
        processWindowEvents(for: 0.35)
        precondition(!reduced.isRevealed && !interrupted.window.isVisible)
        view.displayCapture(pixels)
        wait("Reduced motion must reveal the new frame in place.") { reduced.isRevealed }
        precondition(view.superview === surface && view.layer?.animation(forKey: "region.transform") == nil)
        wait("The in-place fade must complete.") { reduced.isFinished }
        precondition(surface.layer?.opacity == 1 && view.layer?.contents as AnyObject? === ioSurface)

        let pendingOutline = CALayer()
        let pending = RegionCaptureTransition(selection: selected, crop: selected, outline: pendingOutline)
        let background = target.backgroundColor
        var completions = 0
        pending.attach(to: surface) { completions += 1 }
        precondition(surface.layer?.opacity == 0 && pending.window.isVisible)
        wait("A suspended stream must not leave the real panel transparent.") { pending.isFinished }
        precondition(!pending.window.isVisible && pendingOutline.superlayer == nil && surface.layer?.opacity == 1
                     && target.backgroundColor == background && view.onFirstFrameRendered == nil && view.onRenderFailure == nil)
        view.displayCapture(pixels)
        CATransaction.flush()
        processWindowEvents(for: 0.05)
        pending.finish()
        precondition(completions == 1 && !pending.isRevealed && view.superview === surface
                     && view.layer?.contents as AnyObject? === ioSurface,
                     "A late frame must display in place without restarting the transition.")
        var cancelled = false
        selector.select(frame: sourceFrame) { cancelled = $0 == nil }
        let second = NSApp.windows.first { $0.isVisible && $0.contentView is RegionSurface }!
        let partial = second.contentView as! RegionSurface
        partial.mouseDown(with: event(.leftMouseDown, .zero, in: partial))
        partial.mouseDragged(with: event(.leftMouseDragged, CGPoint(x: 20, y: 30), in: partial))
        let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                      windowNumber: second.windowNumber, context: nil, characters: "\u{1b}",
                                      charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)!
        partial.keyDown(with: escape)
        precondition(cancelled && !selector.isPresented && !second.isVisible)
        print("Passed region selection release, quick capture origin, crop mapping, stale-frame rejection, live-view handoff, cancellation and reduced-motion checks.")
    }

    @MainActor private static func checkCaptureDetection() {
        func buffer(_ value: UInt8) -> CVPixelBuffer {
            var result: CVPixelBuffer?
            precondition(CVPixelBufferCreate(kCFAllocatorDefault, 64, 64, kCVPixelFormatType_32BGRA, nil, &result) == kCVReturnSuccess)
            let pixelBuffer = result!
            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            memset(CVPixelBufferGetBaseAddress(pixelBuffer)!, Int32(value), CVPixelBufferGetBytesPerRow(pixelBuffer) * 64)
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
            return pixelBuffer
        }
        let output = StreamOutput()
        var events: [Bool] = []
        output.onActivity = { initial, _ in events.append(initial) }
        let first = NSObject(), second = NSObject()
        let a = ObjectIdentifier(first), b = ObjectIdentifier(second)
        output.setStream(a)
        let original = buffer(80)
        var format: CMVideoFormatDescription?
        precondition(CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: original,
                                                                 formatDescriptionOut: &format) == noErr)
        var sample: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        precondition(CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: original,
            formatDescription: format!, sampleTiming: &timing, sampleBufferOut: &sample) == noErr)
        precondition(StreamOutput.completeFrame(sample!) == nil)
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample!, createIfNecessary: true)!
        let frameInfo = (attachments as NSArray).firstObject as! NSMutableDictionary
        frameInfo[SCStreamFrameInfo.status.rawValue] = SCFrameStatus.idle.rawValue
        precondition(StreamOutput.completeFrame(sample!) == nil)
        frameInfo[SCStreamFrameInfo.status.rawValue] = SCFrameStatus.complete.rawValue
        precondition(StreamOutput.completeFrame(sample!) === original)
        output.queue.sync { output.acceptFrame(original, from: a) }
        output.configureIdle(true)
        output.queue.sync {}
        settle()
        precondition(events == [true], "Enabling detection on a static frame must establish a baseline immediately.")
        let changed = buffer(180)
        output.queue.sync { output.acceptFrame(changed, from: a) }
        RunLoop.main.run(until: Date().addingTimeInterval(1.2))
        precondition(events == [true, false], "The first change after enabling detection must be reported as a change.")
        output.setStream(nil)
        output.queue.sync { output.acceptFrame(changed, from: a) }
        output.setStream(b)
        output.queue.sync { output.acceptFrame(changed, from: a) }
        settle()
        precondition(events == [true, false], "Late frames must not seed the new crop.")
        output.queue.sync { output.acceptFrame(original, from: b) }
        settle()
        precondition(events == [true, false, true], "The only frame of a static crop must establish its baseline.")
        output.queue.sync { output.acceptFrame(changed, from: a) }
        RunLoop.main.run(until: Date().addingTimeInterval(1.1))
        precondition(events.count == 3, "A retired stream must not trigger a change in the new crop.")
        output.queue.sync {
            output.acceptFrame(original, from: b)
            output.acceptFrame(changed, from: b)
        }
        output.setStream(nil)
        output.queue.sync { output.acceptFrame(original, from: b) }
        RunLoop.main.run(until: Date().addingTimeInterval(1.1))
        precondition(events.count == 3, "Stopped capture must not deliver detection events.")
        print("Passed native pixel-buffer baseline, change, and stopped-capture checks.")
    }

    @MainActor private static func checkCaptureRendering(in screen: CGRect) {
        let panel = makePanel(CGRect(x: screen.midX, y: screen.midY, width: 160, height: 120))
        let view = FrameView(frame: NSRect(x: 0, y: 0, width: 160, height: 120))
        panel.contentView = view
        panel.orderFrontRegardless()
        defer { panel.close() }
        var buffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        precondition(CVPixelBufferCreate(nil, 160, 120, kCVPixelFormatType_32BGRA, attributes, &buffer) == kCVReturnSuccess)
        let pixels = buffer!
        let surface = CVPixelBufferGetIOSurface(pixels)!.takeUnretainedValue()
        IOSurfaceSetValue(surface, kIOSurfaceICCProfile, CGColorSpace(name: CGColorSpace.sRGB)!.copyICCData()!)
        view.displayCapture(pixels)
        precondition(view.layer?.contents as AnyObject? === surface)
        func usesMetal() -> Bool { view.layer?.sublayers?.contains { $0 is CAMetalLayer } == true }
        precondition(!usesMetal())
        var rendered = false
        view.onFirstFrameRendered = { rendered = true }
        view.enhanced = true
        wait("Enabling enhancement must render the retained capture frame.") { rendered }
        precondition(usesMetal())
        view.enhanced = false
        precondition(!usesMetal() && view.layer?.contents as AnyObject? === surface)
        #if PANEL_EVENT_DIAGNOSTICS
        view.simulateMetalUnavailable = true
        view.enhanced = true
        precondition(!usesMetal() && view.layer?.contents as AnyObject? === surface,
                     "Keep the original visible when enhancement is unavailable.")
        view.simulateMetalUnavailable = false
        view.enhanced = false
        #endif
        view.releaseFrame()
        precondition(view.layer?.contents == nil && !usesMetal())
    }

    @MainActor private static func checkSurface(in panel: FloatingPanel) {
        panel.setContentSize(NSSize(width: 360, height: 240))
        let surface = PanelSurface(frame: NSRect(x: 0, y: 0, width: 360, height: 240))
        panel.contentView = surface
        surface.layoutSubtreeIfNeeded()

        func hit(_ x: CGFloat, _ y: CGFloat) -> NSView? {
            surface.hitTest(surface.convert(NSPoint(x: x, y: y), to: surface.superview))
        }
        func checkButton(_ x: CGFloat, _ y: CGFloat, _ action: PanelAction) {
            surface.layoutSubtreeIfNeeded()
            settle()
            let point = surface.convert(NSPoint(x: x, y: y), to: nil)
            precondition(surface.control(atWindowPoint: point) == action, "Wrong floating panel action.")
            guard let control = hit(x, y), !(control is PanelInput) else {
                fatalError("Expected a native control target at \(x), \(y).")
            }
            precondition(surface.target(atWindowPoint: point) === control,
                         "Window-coordinate targeting must preserve native button handling.")
        }

        let detectionOnly = PanelSurface(frame: surface.frame)
        detectionOnly.update(idle: false, detection: true, message: nil)
        precondition(detectionOnly.subviews.contains { $0 is PanelChromeHost })
        let messageOnly = PanelSurface(frame: surface.frame)
        messageOnly.update(idle: false, detection: false, message: "Paused")
        precondition(messageOnly.subviews.contains { $0 is PanelChromeHost })
        precondition(hit(24, 24) is PanelInput, "Hidden controls must leave content interactive.")
        precondition(surface.layer!.masksToBounds == false,
                     "The glass control hierarchy must remain outside the content clipping layer.")
        precondition(surface.frameView.layer!.masksToBounds,
                     "Capture content must still be clipped to its rounded shape.")
        precondition(!surface.subviews.contains { $0 is PanelChromeHost } &&
                     surface.subviews.compactMap { $0 as? PanelDimView }.allSatisfy { $0.subviews.isEmpty },
                     "Ordinary capture must not create hidden SwiftUI controls or edge gradients.")
        surface.setHovered(true)
        guard let chrome = surface.subviews.compactMap({ $0 as? PanelChromeHost }).first else {
            fatalError("Missing floating control host.")
        }
        precondition(!chrome.isOpaque && !chrome.clipsToBounds,
                     "The glass host must preserve transparency and the effect edges.")
        checkButton(24, 24, .close)
        checkButton(340, 19, .detection)
        checkButton(65, 19, .frameRate)
        precondition(hit(24, 216) is PanelInput, "The lower-left content must receive clicks.")
        checkButton(345, 225, .resize)
        for message in ["捕获已暂停", "Capture paused", "来源窗口位于台前调度的其他分组\n返回来源窗口后继续捕获",
                        "Source is in another Stage Manager group\nReturn to the source to resume capture"] {
            chrome.state.value.message = message
            chrome.state.value.stageInactive = false
            settle()
            let rendered = renderedAXFrame(in: chrome, identifier: "panel.status")
            precondition(abs(rendered.midX - panel.frame.midX) < 2 && abs(rendered.midY - panel.frame.midY) < 2,
                         "Status text must render at the panel center.")
            for size in [CGSize(width: 180, height: 140), CGSize(width: 360, height: 240)] {
                chrome.state.value.stageInactive = true
                let layout = chrome.state.messageLayout(in: size)
                let action = chrome.state.regions(in: size).first { $0.id == .returnSource }!.frame
                precondition(!layout.message.intersects(action) && layout.message.maxY + 8 <= action.minY,
                             "Multiline status messages must remain clear of the return button.")
                precondition(layout.message.union(action).midY == size.height / 2)
            }
            settle()
            let actionFrame = renderedAXFrame(in: chrome, identifier: "panel.returnSource")
            let statusFrame = renderedAXFrame(in: chrome, identifier: "panel.status")
            precondition(!statusFrame.intersects(actionFrame), "Rendered status text and return control must not overlap.")
            let button = chrome.state.regions(in: surface.bounds.size).first { $0.id == .returnSource }!.frame
            checkButton(button.midX, button.midY, .returnSource)
        }
        chrome.state.value.message = nil
        chrome.state.value.stageInactive = false
        surface.update(idle: false, detection: true, message: nil)
        checkButton(120, 19, .threshold)
        surface.update(idle: false, detection: false, message: nil)
        guard let content = hit(180, 120) as? PanelInput else { fatalError("The hint must not intercept content clicks.") }
        precondition(content.acceptsFirstMouse(for: nil), "Content must accept the first click.")
        precondition(!content.mouseDownCanMoveWindow, "Content must own mouse-down and mouse-up delivery.")
        precondition(!content.needsPanelToBecomeKey && !panel.canBecomeKey,
                     "Content clicks must work while the floating panel stays non-key.")
        let target = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 240, height: 120),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        target.isReleasedWhenClosed = false
        defer { target.close() }
        surface.onContentClick = { target.makeKeyAndOrderFront(nil) }
        func event(_ type: NSEvent.EventType, at point: NSPoint = NSPoint(x: 180, y: 120),
                   clickCount: Int = 1, modifiers: NSEvent.ModifierFlags = []) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: surface.convert(point, to: nil), modifierFlags: modifiers,
                               timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: panel.windowNumber, context: nil, eventNumber: 0,
                               clickCount: clickCount, pressure: 1)!
        }
        for hovered in [false, true] {
            surface.setHovered(hovered)
            for point in [NSPoint(x: 70, y: 58), NSPoint(x: 180, y: 120), NSPoint(x: 290, y: 184), NSPoint(x: 24, y: 216)] {
                NSApp.postEvent(event(.leftMouseUp, at: point), atStart: true)
                NSApp.sendEvent(event(.leftMouseDown, at: point))
                precondition(target.isVisible, "A content click must focus its destination when tracking completes.")
                target.orderOut(nil)
            }
        }
        NSApp.postEvent(event(.leftMouseUp, at: NSPoint(x: 182, y: 121)), atStart: true)
        NSApp.postEvent(event(.leftMouseDragged, at: NSPoint(x: 181, y: 121)), atStart: true)
        NSApp.sendEvent(event(.leftMouseDown))
        precondition(target.isVisible, "Small pointer jitter must still focus the destination.")
        target.orderOut(nil)
        NSApp.postEvent(event(.leftMouseUp, clickCount: 2), atStart: true)
        NSApp.sendEvent(event(.leftMouseDown, clickCount: 2))
        precondition(!target.isVisible, "The second click must not duplicate the single-click action.")
        NSApp.postEvent(event(.leftMouseUp, at: NSPoint(x: 240, y: 170), modifiers: [.command]), atStart: true)
        NSApp.postEvent(event(.leftMouseDragged, at: NSPoint(x: 240, y: 170), modifiers: [.command]), atStart: true)
        NSApp.sendEvent(event(.leftMouseDown, modifiers: [.command]))
        precondition(!target.isVisible, "Region selection must not focus the destination.")
        let cancel = Timer(timeInterval: 0.01, repeats: false) { _ in
            MainActor.assumeIsolated { panel.orderOut(nil) }
        }
        RunLoop.main.add(cancel, forMode: .eventTracking)
        NSApp.sendEvent(event(.leftMouseDown))
        panel.orderFrontRegardless()
        NSApp.sendEvent(event(.leftMouseUp))
        precondition(!target.isVisible, "Hiding a panel must cancel the pending click.")
        surface.setHovered(true)
        surface.layoutSubtreeIfNeeded()
        for shade in surface.subviews.compactMap({ $0 as? PanelDimView }) {
            let center = CGPoint(x: shade.bounds.midX, y: shade.bounds.midY)
            precondition(shade.subviews.count == 2 && shade.subviews.allSatisfy { !$0.frame.contains(center) },
                         "Hover shading must leave the center of the capture untouched.")
            precondition(shade.hitTest(center) == nil, "Edge effects must not intercept content input.")
        }
        precondition(hit(-1, 120) == nil, "Points outside the surface must not receive input.")
        surface.isHidden = true
        precondition(hit(180, 120) == nil, "Hidden surfaces must not receive input.")
        surface.isHidden = false

        surface.previewEnabled = false
        precondition(hit(24, 216) is PanelInput, "The lower-left content must remain interactive.")
        checkButton(345, 225, .resize)
        panel.setContentSize(NSSize(width: 120, height: 80))
        surface.layoutSubtreeIfNeeded()
        checkButton(24, 24, .close)
        checkButton(96, 24, .detection)
        precondition(hit(65, 19) is PanelInput, "Compact panels must preserve content between the corner controls.")
        for size in [NSSize(width: 70, height: 180), NSSize(width: 320, height: 30)] {
            panel.setContentSize(size)
            surface.layoutSubtreeIfNeeded()
            let center = surface.convert(CGPoint(x: size.width / 2, y: size.height / 2), to: nil)
            precondition(surface.control(atWindowPoint: center) == nil,
                         "Very narrow content must not be covered by overlapping controls.")
            precondition(surface.target(atWindowPoint: center) is PanelInput)
        }

        panel.setContentSize(NSSize(width: 360, height: 240))
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 360, height: 240))
        panel.contentView = container
        surface.frame = NSRect(x: 30, y: 40, width: 120, height: 80)
        container.addSubview(surface)
        checkButton(24, 24, .close)
        checkButton(96, 24, .detection)
        print("Passed native control targeting, first-click acceptance, compact layout, and flipped-coordinate checks.")
    }

    @MainActor private static func checkCornerResize(on screen: NSScreen) {
        let visible = screen.visibleFrame
        // Leave room for the entire gesture, including the final right and bottom edges.
        let unit = floor(min(120, (visible.width - 32) / 3, (visible.height - 22) / 2))
        let frame = NSRect(x: floor(visible.midX - (3 * unit + 30) / 2),
                           y: floor(visible.midY - (2 * unit - 20) / 2), width: 3 * unit, height: 2 * unit)
        let panel = makePanel(frame)
        defer { panel.close() }
        let surface = PanelSurface(frame: NSRect(origin: .zero, size: frame.size))
        var contentClicks = 0
        surface.onContentClick = { contentClicks += 1 }
        panel.contentView = surface
        surface.setHovered(true)
        panel.orderFrontRegardless()
        processWindowEvents(for: 0.1)
        surface.layoutSubtreeIfNeeded()
        guard let handle = surface.subviews.compactMap({ $0 as? PanelResizeHandle }).first,
              !handle.isHidden, !handle.bounds.isEmpty else { fatalError("Missing visible resize handle.") }
        let handlePoint = NSPoint(x: surface.bounds.maxX - 15, y: surface.bounds.maxY - 15)
        let local = surface.convert(handlePoint, to: nil)
        let start = panel.convertPoint(toScreen: local)
        wait("WindowServer must target the resize fixture before the drag.") {
            NSWindow.windowNumber(at: start, belowWindowWithWindowNumber: 0) == panel.windowNumber
        }
        precondition(surface.control(atWindowPoint: local) == .resize &&
                     surface.hitTest(surface.convert(handlePoint, to: surface.superview)) === handle,
                     "The drag must start on the native resize handle.")
        let original = panel.frame
        let end = NSPoint(x: start.x + 30, y: start.y - 20)
        let expected = NSRect(x: original.minX, y: original.minY - 20,
                              width: original.width + 30, height: original.height + 20)
        print("Resize window \(panel.windowNumber) frame=\(original) visibleFrame=\(visible) handle=\(handle.frame)")
        precondition(visible.contains(expected), "The resize fixture must have space to grow.")
        @MainActor func event(_ type: NSEvent.EventType, at screenPoint: NSPoint) -> NSEvent {
            let point = panel.convertPoint(fromScreen: screenPoint)
            print("Resize \(type) screen=\(screenPoint) window=\(point) frame=\(panel.frame)")
            return NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                      timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                                      context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)!
        }
        let down = event(.leftMouseDown, at: start)
        NSApp.postEvent(event(.leftMouseDragged, at: end), atStart: true)
        // A resize moves the window's bottom edge. Construct the release from its screen
        // point while tracking, after the drag has changed the window coordinate system.
        var frameBeforeRelease: NSRect?
        @MainActor func postRelease() {
            guard frameBeforeRelease == nil else { return }
            frameBeforeRelease = panel.frame
            NSApp.postEvent(event(.leftMouseUp, at: end), atStart: true)
        }
        let observer = NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification,
                                                             object: panel, queue: nil) { _ in
            MainActor.assumeIsolated { if panel.frame != original { postRelease() } }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        // Also end tracking if the event was misrouted and the window never grew.
        let fallback = Timer(timeInterval: 0.05, repeats: false) { _ in MainActor.assumeIsolated { postRelease() } }
        RunLoop.main.add(fallback, forMode: .eventTracking)
        NSApp.sendEvent(down)
        fallback.invalidate()
        print("Resize before release=\(String(describing: frameBeforeRelease)) final=\(panel.frame) expected=\(expected) contentClicks=\(contentClicks)")
        precondition((frameBeforeRelease?.width ?? 0) > original.width && (frameBeforeRelease?.height ?? 0) > original.height,
                     "Dragging the corner handle outward must enlarge the panel before release.")
        precondition(abs(panel.frame.width - expected.width) < 1 && abs(panel.frame.height - expected.height) < 1,
                     "Releasing at the same screen point must preserve the dragged size.")
        precondition(abs(panel.frame.minX - original.minX) < 1 && abs(panel.frame.maxY - original.maxY) < 1,
                     "Corner resizing must keep the top-left corner fixed.")
        precondition(abs(panel.frame.width / panel.frame.height - original.width / original.height) < 0.01,
                     "Corner resizing must preserve the content aspect ratio.")
        precondition(contentClicks == 0, "Resizing must not activate the content destination.")
        print("Passed native corner resize tracking, release, anchoring, aspect ratio, and input isolation checks.")
    }

    @MainActor private static func makePanel(_ frame: NSRect) -> FloatingPanel {
        let panel = FloatingPanel(contentRect: frame, styleMask: [.borderless, .resizable, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.isMovableByWindowBackground = false
        panel.acceptsMouseMovedEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        let content = NSView(frame: NSRect(origin: .zero, size: frame.size))
        content.wantsLayer = true
        content.layer?.backgroundColor = NSColor.white.cgColor
        panel.contentView = content
        return panel
    }

    @MainActor private static func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
}
