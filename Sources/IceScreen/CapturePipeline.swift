#if os(macOS)
import ScreenCaptureKit
import IceCore

@MainActor
final class CapturePipeline {
    let output = StreamOutput()
    private let filter: SCContentFilter
    var onError: ((Error) -> Void)?

    private struct Configuration: Equatable {
        let crop: CGRect
        let pixels: CGSize
        let fps: Int

        func make() -> SCStreamConfiguration {
            let config = SCStreamConfiguration()
            config.width = Int(pixels.width)
            config.height = Int(pixels.height)
            config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
            config.queueDepth = 3
            config.pixelFormat = kCVPixelFormatType_32BGRA
            config.showsCursor = false
            config.capturesAudio = false
            config.ignoreShadowsSingleWindow = true
            config.scalesToFit = true
            config.sourceRect = crop
            return config
        }
    }

    private lazy var driver = CaptureDriver<SCStream, Configuration>(
        make: { [filter, output] configuration in
            let stream = SCStream(filter: filter, configuration: configuration.make(), delegate: output)
            try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: output.queue)
            output.setRunning(true, stream: stream)
            return stream
        },
        start: { try await $0.startCapture() },
        update: { try await $0.updateConfiguration($1.make()) },
        stop: { try await $0.stopCapture() },
        detach: { [output] in output.setRunning(false) },
        report: { [weak self] in self?.onError?($0) })

    init(source: SCWindow) {
        filter = SCContentFilter(desktopIndependentWindow: source)
        output.onFailure = { [weak self] stream, error in
            self?.driver.didStop(stream, error: error)
        }
    }

    func configure(viewport: Viewport, sourceSize: CGSize, size: CGSize, scale: Double, fps: Int) {
        driver.configure(Configuration(crop: viewport == .full ? .zero : viewport.sourceRect(in: sourceSize),
                                       pixels: CaptureSizing.pixels(points: size, scale: scale), fps: fps))
    }

    func setRunning(_ value: Bool) { driver.setRunning(value) }

    func close() {
        driver.close()
        output.mailbox.deliver = nil
        output.onActivity = nil
        output.onFailure = nil
    }
}
#endif
