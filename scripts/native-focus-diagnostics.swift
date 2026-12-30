import AppKit
import ApplicationServices
import IceCore

@MainActor
enum NativeFocusDiagnostics {
    private static var output: FileHandle?
    private static var phase = "startup"
    private(set) static var stage = "startup"
    private static var applications: [String: NSRunningApplication] = [:]
    private static weak var session: CaptureSession?
    private static weak var model: ApplicationModel?
    private static var currentSession: CaptureSession? { model?.sessions.first ?? session }
    static var captureFailure: String? { currentSession?.failure ?? currentSession?.surface.frameView.renderFailure }

    static func configure(at url: URL) throws {
        precondition(FileManager.default.createFile(atPath: url.path, contents: nil))
        output = try FileHandle(forWritingTo: url)
    }

    static func track(_ name: String, application: NSRunningApplication) {
        applications[name] = application
        snapshot("application_ready")
    }

    static func track(_ value: CaptureSession) {
        session = value
        snapshot("capture_session_ready")
    }

    static func track(_ value: ApplicationModel) {
        session = nil
        model = value
        begin("sibling_regions")
    }

    static func focus(_ target: SourceWindowTarget, using catalog: WindowCatalog) async throws {
        do { try await catalog.focus(target) }
        catch {
            event("focus_callback_failed", details: [
                "windowID": target.windowID, "resolution": target.resolutionState, "error": String(describing: error)
            ])
            throw error
        }
    }

    static func begin(_ name: String) {
        phase = name
        stage = "preparation"
        snapshot("begin")
    }

    static func step(_ name: String) {
        stage = name
        event("stage_begin")
    }

    // On successful cleanup, attribute any pending scenario failure to its original stage.
    static func restoringDesktop(_ cleanup: () async throws -> Void) async throws {
        let previous = (phase, stage)
        begin("restore_fixture_desktop")
        try await cleanup()
        (phase, stage) = previous
    }

    static func event(_ name: String, details: [String: Any] = [:]) {
        var record = details
        record["time"] = ISO8601DateFormatter().string(from: Date())
        record["uptime"] = ProcessInfo.processInfo.systemUptime
        record["phase"] = phase
        record["stage"] = stage
        record["event"] = name
        write(record)
    }

    static func accessibility(_ operation: String, element: AXUIElement, attribute: String,
                              status: AXError, value: CFTypeRef? = nil) {
        var pid: pid_t = 0
        let pidStatus = AXUIElementGetPid(element, &pid)
        var record: [String: Any] = [
            "time": ISO8601DateFormatter().string(from: Date()), "phase": phase,
            "stage": stage, "event": "accessibility", "operation": operation, "attribute": attribute,
            "status": status.rawValue, "pid": pid, "pidStatus": pidStatus.rawValue,
            "elementHash": CFHash(element)
        ]
        if let value = value as? String { record["value"] = value }
        else if let value = value as? NSNumber { record["value"] = value }
        write(record)
    }

    static func snapshot(_ event: String, file: StaticString = #file, line: UInt = #line) {
        var record: [String: Any] = [
            "time": ISO8601DateFormatter().string(from: Date()), "phase": phase,
            "stage": stage, "event": event, "file": String(describing: file), "line": line,
            "frontmostPID": NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0,
            "frontmostBundle": NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "unknown"
        ]
        let windows = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]] ?? []
        record["applications"] = applications.map { name, application -> [String: Any] in
            let root = AXUIElementCreateApplication(application.processIdentifier)
            AXUIElementSetMessagingTimeout(root, 0.05)
            var focused: CFTypeRef?, listed: CFTypeRef?
            let focusedStatus = AXUIElementCopyAttributeValue(root, kAXFocusedWindowAttribute as CFString, &focused)
            let listStatus = AXUIElementCopyAttributeValue(root, kAXWindowsAttribute as CFString, &listed)
            var state: [String: Any] = [
                "label": name, "pid": application.processIdentifier,
                "terminated": application.isTerminated, "hidden": application.isHidden, "active": application.isActive,
                "axFocusedStatus": focusedStatus.rawValue, "axWindowsStatus": listStatus.rawValue
            ]
            if let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() {
                state["focusedWindow"] = describe(unsafeBitCast(focused, to: AXUIElement.self))
            }
            state["axWindows"] = (listed as? [AXUIElement] ?? []).map(describe)
            state["serverWindows"] = windows.filter { $0[kCGWindowOwnerPID as String] as? pid_t == application.processIdentifier }
                .map { entry -> [String: Any] in
                    var window: [String: Any] = [
                        "id": entry[kCGWindowNumber as String] as? CGWindowID ?? 0,
                        "title": entry[kCGWindowName as String] as? String ?? "",
                        "onScreen": entry[kCGWindowIsOnscreen as String] as? Bool == true,
                        "bounds": entry[kCGWindowBounds as String] as? [String: Any] ?? [:]
                    ]
                    if let id = entry[kCGWindowNumber as String] as? CGWindowID {
                        do { window["spaces"] = try WindowActivation.spaceIDs(for: id) }
                        catch { window["spaceError"] = error.localizedDescription }
                    }
                    return window
                }
            return state
        }
        do { record["visibleSpaces"] = try WindowActivation.visibleSpaceIDs() }
        catch { record["spaceError"] = error.localizedDescription }
        if let model {
            record["sessionSources"] = model.sessions.map { $0.source.windowID }
            record["modelError"] = model.error
            record["tapEnabled"] = model.hotkeys.isActive
        }
        if let session = currentSession {
            record["panel"] = [
                "window": session.panel.windowNumber, "visible": session.panel.isVisible,
                "onActiveSpace": session.panel.isOnActiveSpace, "key": session.panel.isKeyWindow,
                "frame": NSStringFromRect(session.panel.frame), "sourceWindow": session.source.windowID,
                "status": session.status, "capturedFrame": session.hasCapturedFrame,
                "targetResolution": session.focusTarget.resolutionState,
                "renderer": session.surface.frameView.renderingState
            ]
        }
        write(record)
    }

    private static func write(_ record: [String: Any]) {
        let data = try! JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]) + Data([0x0a])
        try! output?.write(contentsOf: data)
        try! FileHandle.standardOutput.write(contentsOf: data)
    }

    private static func describe(_ element: AXUIElement) -> [String: Any] {
        AXUIElementSetMessagingTimeout(element, 0.05)
        var result: [String: Any] = [:]
        do { result["id"] = try WindowActivation.windowID(of: element) ?? 0 }
        catch { result["idError"] = error.localizedDescription }
        for attribute in [kAXTitleAttribute, kAXRoleAttribute, kAXMainAttribute, kAXMinimizedAttribute, "AXFullScreen"] {
            var value: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
            result[attribute + "Status"] = status.rawValue
            if let value = value as? String { result[attribute] = value }
            else if let value = value as? NSNumber { result[attribute] = value }
        }
        return result
    }
}
