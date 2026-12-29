#if os(macOS)
import AppKit
import UniformTypeIdentifiers
import IceCore

@MainActor
enum AppearanceImagePicker {
    static let argument = "--choose-appearance-image"

    // Enter before single-instance forwarding, menu creation or permission checks.
    static func run(language: AppLanguage) {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let panel = NSOpenPanel()
        panel.title = L10n.text("选择图片", "Choose image", language: language)
        panel.allowedContentTypes = [.image]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false

        // The parent closes this pipe on page changes, Settings close or exit.
        // Let AppKit dismiss the panel through its normal cancellation path.
        let parent = DispatchSource.makeReadSource(fileDescriptor: STDIN_FILENO, queue: .main)
        parent.setEventHandler {
            parent.cancel()
            panel.cancel(nil)
            // Settings can close while AppKit is still presenting the panel.
            // Do not depend on a completion handler in that case.
            app.terminate(nil)
        }
        DispatchQueue.main.async {
            app.activate(ignoringOtherApps: true)
            panel.begin { response in
                guard !parent.isCancelled else { return }
                parent.cancel()
                finish(selection: response == .OK ? panel.url : nil)
            }
            parent.resume()
        }
        app.run()
    }

    static func finish(selection: URL?) {
        let parentPID = getppid()
        if NSApp.isActive, parentPID != 1, let owner = NSRunningApplication(processIdentifier: parentPID) {
            NSApp.yieldActivation(to: owner)
            owner.activate(from: .current, options: [])
        }
        if let selection {
            do { try sendSelection(selection) }
            catch { exit(1) }
        }
        NSApp.terminate(nil)
    }

    static func sendSelection(_ url: URL) throws {
        defer { url.stopAccessingSecurityScopedResource() }
        // A default bookmark carries the temporary grant across processes.
        // Never store it on disk or send the image bytes.
        let bookmark = try url.bookmarkData(options: [])
        try FileHandle.standardOutput.write(contentsOf: bookmark)
    }
}
#endif
