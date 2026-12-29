import Foundation

enum IconFile {
    static func read(_ url: URL, consume: (UnsafeRawBufferPointer) -> Void) throws {
        guard let stream = InputStream(url: url) else { throw CocoaError(.fileReadUnknown) }
        stream.open()
        defer { stream.close() }
        try withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 8192) { buffer in
            while true {
                let count = stream.read(buffer.baseAddress!, maxLength: buffer.count)
                if count == 0 { return }
                guard count > 0 else { throw stream.streamError ?? CocoaError(.fileReadUnknown) }
                consume(UnsafeRawBufferPointer(start: buffer.baseAddress, count: count))
            }
        }
    }
}

#if os(macOS)
import AppKit
import CoreServices
import CryptoKit
import OSLog

enum ApplicationIdentity {
    private static let ownBundleID = Bundle.main.bundleIdentifier

    // The picker runs the same app with a different PID. Its activation can
    // arrive after the picker has already been dismissed.
    static func isIceScreen(processID: pid_t, bundleID: String?) -> Bool {
        if processID == getpid() { return true }
        if let ownID = ownBundleID, !ownID.isEmpty,
           let bundleID, !bundleID.isEmpty { return bundleID == ownID }
        // A development build may run without an app bundle.
        guard let executable = Bundle.main.executableURL else { return false }
        return NSRunningApplication(processIdentifier: processID)?.executableURL == executable
    }

    static func externalPID(_ app: NSRunningApplication?) -> pid_t? {
        guard let app, !app.isTerminated, app.processIdentifier > 0,
              !isIceScreen(processID: app.processIdentifier, bundleID: app.bundleIdentifier) else { return nil }
        return app.processIdentifier
    }

    @MainActor static func prepare() {
        let bundle = Bundle.main
        guard bundle.bundleURL.pathExtension == "app" else { return }
        guard let iconName = bundle.object(forInfoDictionaryKey: "CFBundleIconFile") as? String,
              let iconURL = bundle.url(forResource: iconName, withExtension: "icns"),
              let image = NSImage(contentsOf: iconURL) else {
            preconditionFailure("Application bundle is missing its declared icon")
        }
        NSApp.applicationIconImage = image

        // 图标可在版本号和安装路径不变时替换，内容摘要用于失效系统注册缓存。
        let iconDigest: String?
        do {
            var hasher = SHA256()
            try IconFile.read(iconURL) { hasher.update(bufferPointer: $0) }
            iconDigest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        } catch {
            iconDigest = nil
        }
        let identity = iconDigest.map { digest in
            [bundle.bundleURL.resolvingSymlinksInPath().path,
             bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
             iconName, digest]
        }
        let defaults = UserDefaults.standard
        let key = "IceScreen.registeredApplicationIdentity"
        if let identity, defaults.stringArray(forKey: key) == identity { return }
        // 更新当前应用的系统注册信息；成功后记录，避免每次启动重复注册。
        let status = LSRegisterURL(bundle.bundleURL as CFURL, true)
        if status == noErr, let identity {
            defaults.set(identity, forKey: key)
        } else {
            Logger(subsystem: "org.icescreen.app", category: "ApplicationIdentity")
                .error("Application registration failed with status \(status)")
        }
    }
}
#endif
