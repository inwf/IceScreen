import AppKit
import Darwin
import IceCore
import ScreenCaptureKit

// Included only in the two offline measurement builds.
@MainActor
enum MemoryComparison {
    static func handlePermissionOrRelaunch(_ arguments: [String]) -> Bool {
        if arguments.count == 3, arguments[0] == "--measure-memory" { return false }
        if arguments.count == 2, ["--check-recording", "--request-recording"].contains(arguments[0]) {
            _ = NSApplication.shared
            let granted = CGPreflightScreenCaptureAccess() ||
                (arguments[0] == "--request-recording" && CGRequestScreenCaptureAccess())
            try? (granted ? "allowed" : "pending").write(toFile: arguments[1], atomically: true, encoding: .utf8)
        }
        return true
    }

    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    static func start(model: ApplicationModel) {
        let args = CommandLine.arguments
        let output = URL(fileURLWithPath: args[2], isDirectory: true)
        Task {
            do {
                guard let id = UInt32(args[3]), CGPreflightScreenCaptureAccess() else {
                    throw Failure("Screen recording permission or clock window ID missing.")
                }
                try await measure(model: model, id: id, output: output)
                try "passed".write(to: output.appendingPathComponent("status"), atomically: true, encoding: .utf8)
            } catch {
                try? error.localizedDescription.write(to: output.appendingPathComponent("error.txt"), atomically: true, encoding: .utf8)
            }
            NSApp.terminate(nil)
        }
    }

    private static func measure(model: ApplicationModel, id: UInt32, output: URL) async throws {
        model.settings.value = Preferences()
        var frames = 0
        var rows = "stage,sample,footprint_bytes,lifetime_peak_bytes,rss_bytes\n"
        func sample(_ stage: String, capturing: Bool) async throws {
            print(stage)
            try await Task.sleep(for: .seconds(5))
            let start = frames
            for i in 1...7 {
                try await Task.sleep(for: .seconds(1))
                if capturing {
                    guard let session = model.sessions.first, session.source.windowID == id,
                          session.hasCapturedFrame, !session.paused, !session.stageInactive,
                          !session.autoHidden, session.failure == nil, session.surface.frameView.renderFailure == nil,
                          session.enhanced == (stage == "enhanced") else { throw Failure("No active clock capture during \(stage).") }
                } else if !model.sessions.isEmpty { throw Failure("Expected zero panels during \(stage).") }
                var usage = rusage_info_v4()
                let status = withUnsafeMutablePointer(to: &usage) {
                    proc_pid_rusage(getpid(), RUSAGE_INFO_V4, UnsafeMutableRawPointer($0).assumingMemoryBound(to: rusage_info_t?.self))
                }
                guard status == 0 else { throw Failure("proc_pid_rusage failed: \(errno)") }
                rows += "\(stage),\(i),\(usage.ri_phys_footprint),\(usage.ri_lifetime_max_phys_footprint),\(usage.ri_resident_size)\n"
            }
            if capturing && frames - start < 2 { throw Failure("Clock frames stopped during \(stage).") }
            try rows.write(to: output.appendingPathComponent("samples.csv"), atomically: true, encoding: .utf8)
        }
        try await sample("idle", capturing: false)
        // Keep the session scoped to the capture stages so the harness releases it before measuring closure.
        do {
            model.receive(CaptureRequest(window: String(id)))
            for _ in 0..<150 where model.sessions.first?.hasCapturedFrame != true {
                if let error = model.error { throw Failure(error) }
                try await Task.sleep(for: .milliseconds(100))
            }
            guard let session = model.sessions.first, session.hasCapturedFrame else { throw Failure("Timed out waiting for the first clock frame.") }
            let deliver = session.pipeline.output.mailbox.deliver
            session.pipeline.output.mailbox.deliver = { frame in frames += 1; deliver?(frame) }
            try await sample("panel", capturing: true)
            session.toggleEnhanced()
            try await sample("enhanced", capturing: true)
            session.toggleEnhanced()
            try await sample("restored", capturing: true)
            model.closeAll()
        }
        try await sample("closed", capturing: false)
    }
}
