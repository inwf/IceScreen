/// The last external app is a fallback when Settings or its file picker is in front.
/// A live external target always takes precedence over this history.
@MainActor
public final class CaptureTargetHistory {
    private weak var picker: ImagePickerProcess?
    private var launchingPicker = false
    public private(set) var lastExternalPID: Int32?
    public var pickerPID: Int32? { picker?.processIdentifier }

    public init() {}

    public func launchPicker(_ picker: ImagePickerProcess, start: () throws -> Void) rethrows {
        // Process.run can service activation notifications before the child PID is available.
        self.picker = picker
        launchingPicker = true
        defer { launchingPicker = false }
        try start()
    }

    public func remember(_ externalPID: Int32?, frontmostPID: Int32?) {
        guard let externalPID, externalPID == frontmostPID, !launchingPicker, pickerPID == nil else { return }
        lastExternalPID = externalPID
    }

    public func preferredPID(externalPID: Int32?) -> Int32? {
        if let externalPID, externalPID != pickerPID { return externalPID }
        return lastExternalPID
    }

    public func didTerminate(_ pid: Int32) {
        if lastExternalPID == pid { lastExternalPID = nil }
    }
}
