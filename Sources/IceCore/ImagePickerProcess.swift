import Foundation

/// One file picker per Settings window. The helper returns an in-memory
/// URL bookmark, so the main process never has to instantiate a file panel.
@MainActor
public final class ImagePickerProcess {
    public enum Response: Equatable, Sendable {
        case selected(Data)
        case cancelled
        case failed
    }

    private var child: Process?
    private var lifetime: FileHandle?
    public var processIdentifier: Int32? { child?.processIdentifier }

    public init() {}

    deinit { try? lifetime?.close() }

    public func start(executable: URL, arguments: [String], completion: @escaping @MainActor (Response) -> Void) throws {
        guard child == nil else { return }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        lifetime = input.fileHandleForWriting
        child = process

        // Drain while the helper is running. A bookmark may exceed the pipe's
        // capacity, so waiting for exit before reading can deadlock both ends.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let reader = output.fileHandleForReading
            let data: Data?
            do { data = try reader.readToEnd() ?? Data() }
            catch { data = nil }
            try? reader.close()
            process.waitUntilExit()
            let response: Response
            if process.terminationReason == .exit, process.terminationStatus == 0, let data {
                response = data.isEmpty ? .cancelled : .selected(data)
            } else {
                response = .failed
            }
            Task { @MainActor in
                guard let self, self.child === process else { return }
                self.cancel()
                completion(response)
            }
        }
    }

    public func cancel() {
        child = nil
        try? lifetime?.close()
        lifetime = nil
    }
}
