#if os(macOS)
import AppKit
import SwiftUI
import IceCore

@MainActor
final class SettingsWindowState: ObservableObject {
    @Published var selection: SettingsPage? = .general {
        didSet { if selection != .appearance { images.cancelLoading() } }
    }
    @Published var showOriginal = false
    let images = AppearanceImageStore()
}

@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    private let model: ApplicationModel
    let state = SettingsWindowState()
    private(set) var window: NSWindow?
    private var savedFrame: NSRect?
    private let releaseDelay: Duration
    private lazy var lifetime = SettingsResourceLifetime(delay: releaseDelay) { [weak self] in
        self?.releaseResources()
    }
    private var pressureSource: DispatchSourceMemoryPressure?

    init(model: ApplicationModel, releaseDelay: Duration = SettingsResourceLifetime.defaultDelay) {
        self.model = model
        self.releaseDelay = releaseDelay
        super.init()
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let events = self.pressureSource?.data else { return }
                self.lifetime.memoryPressureChanged(isElevated: !events.intersection([.warning, .critical]).isEmpty)
            }
        }
        pressureSource = source
        source.resume()
    }

    deinit { pressureSource?.cancel() }

    func show() {
        model.rememberFrontmostApp()
        lifetime.opened()
        if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
        if window == nil {
            let created = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 820, height: 640),
                                   styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                   backing: .buffered, defer: false)
            if #unavailable(macOS 26.0) { created.backgroundColor = .windowBackgroundColor }
            created.toolbarStyle = .unified
            created.contentMinSize = NSSize(width: 740, height: 540)
            created.isReleasedWhenClosed = false
            created.delegate = self
            let settings = SettingsView(model: model, store: model.settings, state: state,
                                        chooseImage: { [weak self] in self?.chooseImage() })
            created.contentViewController = NSHostingController(rootView: settings)
            created.setFrameAutosaveName("IceScreen.Settings")
            if let savedFrame { created.setFrame(savedFrame, display: false) }
            else if !created.setFrameUsingName("IceScreen.Settings") { created.center() }
            window = created
        }
        updateTitle()
        if state.selection == .appearance { state.images.restoreIfNeeded() }
        model.checkPermissions()
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func chooseImage() {
        guard let window, window.isVisible, state.selection == .appearance,
              window.attachedSheet == nil else { return }
        let images = state.images
        if let pid = images.picker.processIdentifier {
            if let picker = NSRunningApplication(processIdentifier: pid) {
                NSApp.yieldActivation(to: picker)
                picker.activate(from: .current, options: [])
            }
            return
        }
        func pickerError() -> String {
            L10n.text("无法打开图片选择器。请重试，或从访达拖入图片。",
                      "Unable to open the image picker. Try again or drag an image from Finder.")
        }
        guard let executable = Bundle.main.executableURL else { images.error = pickerError(); return }
        do {
            try model.catalog.targets.launchPicker(images.picker) {
                if let id = Bundle.main.bundleIdentifier { NSApp.yieldActivation(toApplicationWithBundleIdentifier: id) }
                let arguments = [AppearanceImagePicker.argument, L10n.language.rawValue]
                try images.picker.start(executable: executable, arguments: arguments) { [weak self] result in
                    guard let self, self.window?.isVisible == true, self.state.selection == .appearance else { return }
                    switch result {
                    case .selected(let bookmark): self.state.images.load(.picked(bookmark))
                    case .cancelled: break
                    case .failed: self.state.images.error = pickerError()
                    }
                }
            }
        } catch { images.error = pickerError() }
    }

    func updateTitle() {
        window?.title = L10n.text("IceScreen 设置", "IceScreen Settings")
    }

    func windowWillClose(_ notification: Notification) {
        guard notification.object as AnyObject? === window else { return }
        savedFrame = window?.frame
        state.images.cancelLoading()
        model.hotkeys.recording = false
        lifetime.closed()
        NSApp.setActivationPolicy(.accessory)
    }

    private func releaseResources() {
        guard let window, !window.isVisible else { return }
        window.delegate = nil
        window.contentViewController = nil
        window.contentView = nil
        self.window = nil
        state.images.releaseDecodedImage()
        AppearanceSample.clearCache()
    }
}
#endif
