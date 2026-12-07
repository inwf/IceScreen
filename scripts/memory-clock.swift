import AppKit

@main
enum MemoryClock {
    @MainActor static func main() throws {
        guard CommandLine.arguments.count == 2 else { return }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        let window = NSWindow(contentRect: NSRect(x: 80, y: 120, width: 640, height: 360),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "IceScreen Memory Test Clock"
        let label = NSTextField(labelWithString: "00:00:00")
        label.font = .monospacedDigitSystemFont(ofSize: 42, weight: .regular)
        label.alignment = .center
        label.frame = CGRect(x: 20, y: 150, width: 600, height: 60)
        window.contentView?.addSubview(label)
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            label.stringValue = formatter.string(from: Date())
        }
        window.orderFrontRegardless()
        try "\(getpid()) \(window.windowNumber)\n".write(toFile: CommandLine.arguments[1], atomically: true, encoding: .utf8)
        withExtendedLifetime((window, timer)) { app.run() }
    }
}
