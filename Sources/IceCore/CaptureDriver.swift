/// Serializes stream operations. A pause retires the stream immediately, even
/// if a resume arrives before start/update/stop has completed.
@MainActor
public final class CaptureDriver<Stream: AnyObject, Configuration: Equatable> {
    private let make: @MainActor (Configuration) throws -> Stream
    private let start: @MainActor (Stream) async throws -> Void
    private let changesCrop: @MainActor (Configuration, Configuration) -> Bool
    private let update: @MainActor (Stream, Configuration, Configuration) async throws -> Void
    private let stop: @MainActor (Stream) async throws -> Void
    private let detach: @MainActor () -> Void
    private let report: @MainActor (Error) -> Void
    private var current: Stream?
    private var retiring: Stream?
    private var requested: Configuration?
    private var applied: Configuration?
    private var isolateCrops = false
    private var mixedCrops = false
    private var running = false
    private var closed = false
    private var worker: Task<Void, Never>?

    public init(make: @escaping @MainActor (Configuration) throws -> Stream,
                start: @escaping @MainActor (Stream) async throws -> Void,
                changesCrop: @escaping @MainActor (Configuration, Configuration) -> Bool = { _, _ in false },
                update: @escaping @MainActor (Stream, Configuration, Configuration) async throws -> Void,
                stop: @escaping @MainActor (Stream) async throws -> Void,
                detach: @escaping @MainActor () -> Void, report: @escaping @MainActor (Error) -> Void) {
        self.make = make
        self.start = start
        self.changesCrop = changesCrop
        self.update = update
        self.stop = stop
        self.detach = detach
        self.report = report
    }

    public func configure(_ configuration: Configuration) {
        guard !closed, requested != configuration else { return }
        requested = configuration
        if running { schedule() }
    }

    public func setRunning(_ value: Bool) {
        guard !closed, value != running else { return }
        running = value
        if !value { retireCurrent() }
        schedule()
    }

    /// A stream updated in place can still deliver the old crop. When detection
    /// starts, retire it even if the configuration update is still suspended.
    public func setCropIsolation(_ enabled: Bool) {
        guard !closed, isolateCrops != enabled else { return }
        isolateCrops = enabled
        if enabled && mixedCrops {
            retireCurrent()
            schedule()
        }
    }

    private func retireCurrent() {
        guard let current else { return }
        retiring = current
        self.current = nil
        applied = nil
        mixedCrops = false
        detach()
    }

    public func close() {
        setRunning(false)
        closed = true
    }

    public func didStop(_ stream: Stream, error: Error) {
        guard stream === current else { return }
        current = nil
        applied = nil
        mixedCrops = false
        running = false
        detach()
        report(error)
    }

    private func schedule() {
        guard worker == nil else { return }
        worker = Task { [self] in
            defer { worker = nil }
            while true {
                if let old = retiring {
                    retiring = nil
                    // An intentional stop can race the system stopping the same stream.
                    try? await stop(old)
                    continue
                }
                guard running, let configuration = requested, configuration != applied else { return }
                if let previous = applied, changesCrop(previous, configuration) {
                    if isolateCrops {
                        retireCurrent()
                        continue
                    }
                    mixedCrops = true
                }
                let stream: Stream
                do {
                    stream = try current ?? make(configuration)
                } catch {
                    running = false
                    report(error)
                    continue
                }
                current = stream
                do {
                    if let previous = applied { try await update(stream, previous, configuration) }
                    else { try await start(stream) }
                    if current === stream { applied = configuration }
                } catch {
                    // The delegate may already have reported this failure, or
                    // the user may have requested a replacement while suspended.
                    guard current === stream else { continue }
                    setRunning(false)
                    report(error)
                }
            }
        }
    }

    func settle() async { await worker?.value }
}
