#if os(macOS)
import AppKit
import ScreenCaptureKit
import IceCore

final class FrameMailbox: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: CVPixelBuffer?
    private var pending = false
    private var generation = 0
    @MainActor var deliver: ((CVPixelBuffer) -> Void)?

    func submit(_ buffer: CVPixelBuffer, generation: Int) {
        lock.lock()
        guard generation == self.generation else { lock.unlock(); return }
        latest = buffer
        let schedule = !pending
        pending = true
        lock.unlock()
        if schedule { DispatchQueue.main.async { [weak self] in self?.drain() } }
    }

    @MainActor private func drain() {
        lock.lock()
        let buffer = latest
        latest = nil
        pending = false
        lock.unlock()
        if let buffer { deliver?(buffer) }
    }

    func reset(to generation: Int) {
        lock.lock()
        self.generation = generation
        latest = nil
        lock.unlock()
    }
}

final class StreamOutput: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let mailbox = FrameMailbox()
    let queue = DispatchQueue(label: "org.icescreen.frames", qos: .userInteractive)
    @MainActor var onActivity: ((Bool, TimeInterval) -> Void)?
    @MainActor var onFailure: ((SCStream, Error) -> Void)?
    @MainActor private var generation = 0
    @MainActor private var detectionGeneration = 0

    // Only the serial frame queue accesses the fields below.
    private var activeStream: ObjectIdentifier?
    private var frameGeneration = 0
    private var samplingGeneration = 0
    private var detectIdle = false
    private var lastFrame: CVPixelBuffer?
    private var running = false
    private var sampling = FrameSampling()
    private var deferredSample: DispatchWorkItem?
    private var detector = IdleDetector()

    @MainActor func configureIdle(_ enabled: Bool, sensitive: Bool = false) {
        detectionGeneration += 1
        queue.async { [self, detectionGeneration] in
            detectIdle = enabled
            detector.sensitive = sensitive
            resetSampling(detectionGeneration)
            if enabled, running, let lastFrame { scheduleSample(lastFrame) }
        }
    }

    @MainActor func cropWillChange() {
        detectionGeneration += 1
        queue.async { [self, detectionGeneration] in
            lastFrame = nil
            resetSampling(detectionGeneration)
        }
    }

    @MainActor func setRunning(_ value: Bool, stream: SCStream? = nil) {
        generation += 1
        detectionGeneration += 1
        mailbox.reset(to: generation)
        let identifier = stream.map(ObjectIdentifier.init)
        queue.async { [self, generation, detectionGeneration] in
            activeStream = identifier
            frameGeneration = generation
            running = value
            lastFrame = nil
            resetSampling(detectionGeneration)
        }
    }

    private func resetSampling(_ generation: Int) {
        samplingGeneration = generation
        deferredSample?.cancel()
        deferredSample = nil
        sampling = FrameSampling()
        detector.reset()
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { [weak self] in self?.onFailure?(stream, error) }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard ObjectIdentifier(stream) == activeStream, running, type == .screen, let buffer = Self.completeFrame(sampleBuffer) else { return }
        acceptFrame(buffer)
    }

    static func completeFrame(_ sampleBuffer: CMSampleBuffer) -> CVPixelBuffer? {
        // Read just the status without bridging all attachment keys and dirty rectangles.
        guard sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false),
              let frameInfo = (attachments as NSArray).firstObject as? NSDictionary,
              let rawStatus = frameInfo[SCStreamFrameInfo.status.rawValue] as? Int,
              rawStatus == SCFrameStatus.complete.rawValue else { return nil }
        return sampleBuffer.imageBuffer
    }

    // 由帧队列调用；保留一个缓冲区以便在静止画面上开启检测时建立基准。
    func acceptFrame(_ buffer: CVPixelBuffer) {
        guard running else { return }
        mailbox.submit(buffer, generation: frameGeneration)
        lastFrame = buffer
        if detectIdle { scheduleSample(buffer) }
    }

    private func scheduleSample(_ buffer: CVPixelBuffer) {
        let now = ProcessInfo.processInfo.systemUptime
        switch sampling.receive(at: now) {
        case .sample: sample(buffer, at: now)
        case .pending: break
        case .schedule(let delay):
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.deferredSample = nil
                guard let buffer = self.lastFrame,
                      let time = self.sampling.flush(at: ProcessInfo.processInfo.systemUptime) else { return }
                self.sample(buffer, at: time)
            }
            deferredSample = work
            queue.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    private func sample(_ buffer: CVPixelBuffer, at now: TimeInterval) {
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let bytes = UnsafeRawBufferPointer(start: base, count: height * stride)
        let values = IdleDetector.luminanceSamples(fromBGRA: bytes, width: width, height: height,
                                                  bytesPerRow: stride, sensitive: detector.sensitive)
        _ = detector.observe(values, at: now)
        if detector.didChange {
            let initial = detector.isInitialSample
            DispatchQueue.main.async { [weak self, samplingGeneration] in
                guard let self, self.detectionGeneration == samplingGeneration else { return }
                self.onActivity?(initial, now)
            }
        }
    }
}

#endif
