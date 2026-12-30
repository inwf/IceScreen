#if os(macOS)
import Foundation
import SwiftUI
import ImageIO
import CoreVideo
import IOSurface
import IceCore

struct AppearanceImage {
    let id = UUID()
    let name: String
    let pixels: CVPixelBuffer

    static func makeBuffer(width: Int, height: Int, colorSpace: CGColorSpace) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferCGImageCompatibilityKey: true,
                          kCVPixelBufferCGBitmapContextCompatibilityKey: true,
                          kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attributes, &buffer) == kCVReturnSuccess,
              let buffer else { return nil }
        CVBufferSetAttachment(buffer, kCVImageBufferCGColorSpaceKey, colorSpace, .shouldPropagate)
        if let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue(), let profile = colorSpace.copyICCData() {
            IOSurfaceSetValue(surface, kIOSurfaceICCProfile, profile)
        }
        return buffer
    }

    static func load(from url: URL) throws -> AppearanceImage {
        try Task.checkCancellation()
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            throw ImageError.unreadable
        }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let limit = AppearancePreviewSizing.thumbnailLimit(
            width: properties?[kCGImagePropertyPixelWidth] as? Int ?? 0,
            height: properties?[kCGImagePropertyPixelHeight] as? Int ?? 0,
            orientation: properties?[kCGImagePropertyOrientation] as? Int ?? 1)
        try Task.checkCancellation()
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: limit,
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary) else { throw ImageError.unreadable }
        try Task.checkCancellation()
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let buffer = makeBuffer(width: image.width, height: image.height, colorSpace: colorSpace) else { throw ImageError.allocation }
        guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { throw ImageError.allocation }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: image.width, height: image.height,
                                      bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                      space: colorSpace,
                                      bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue) else {
            throw ImageError.allocation
        }
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return AppearanceImage(name: url.lastPathComponent, pixels: buffer)
    }

    enum ImageError: LocalizedError {
        case unreadable, allocation
        var errorDescription: String? {
            switch self {
            case .unreadable: return L10n.text("无法解码这张图片。请选择可读取的 PNG、JPEG、HEIC 或其他系统支持的图片。", "Unable to decode this image. Choose a readable PNG, JPEG, HEIC, or another supported image format.")
            case .allocation: return L10n.text("无法分配图片预览所需的内存。", "Unable to allocate memory for the image preview.")
            }
        }
    }
}

@MainActor
final class AppearanceImageStore: ObservableObject {
    @Published private(set) var image: AppearanceImage?
    @Published private(set) var isLoading = false
    @Published var error: String?
    @Published private(set) var hasSelection = false
    enum Source: Sendable {
        case dropped(URL)
        case picked(Data)

        func resolve() throws -> URL {
            switch self {
            case .dropped(let url): return url
            case .picked(let bookmark):
                // AppearanceImage.load balances access for just the decode.
                var stale = false
                guard let url = try? URL(resolvingBookmarkData: bookmark,
                                         options: [.withoutImplicitStartAccessing, .withoutUI, .withoutMounting],
                                         relativeTo: nil, bookmarkDataIsStale: &stale), url.isFileURL else {
                    throw AppearanceImage.ImageError.unreadable
                }
                return url
            }
        }
    }

    // ImageIO can finish an in-progress decode after cancellation. Serialize
    // requests so rapid replacements never decode several large files at once.
    private actor Decoder {
        func decode(_ source: Source) throws -> AppearanceImage {
            try Task.checkCancellation()
            return try autoreleasepool { try AppearanceImage.load(from: source.resolve()) }
        }
    }
    let picker = ImagePickerProcess()
    private let decoder = Decoder()
    private var selectedSource: Source?
    private var task: Task<Void, Never>?

    func restoreIfNeeded() {
        guard image == nil, task == nil, picker.processIdentifier == nil, let selectedSource else { return }
        load(selectedSource)
    }

    func load(_ source: Source) {
        cancelLoading()
        error = nil
        isLoading = true
        task = Task(priority: .userInitiated) { [weak self, decoder] in
            do {
                let loaded = try await decoder.decode(source)
                guard !Task.isCancelled, let self else { return }
                image = loaded
                selectedSource = source
                hasSelection = true
            } catch {
                guard !Task.isCancelled else { return }
                self?.error = error.localizedDescription
            }
            self?.isLoading = false
            self?.task = nil
        }
    }

    func acceptDrop(_ urls: [URL]) -> Bool {
        guard urls.count == 1, let url = urls.first, url.isFileURL else { return false }
        load(.dropped(url))
        return true
    }

    func cancelLoading() {
        picker.cancel()
        task?.cancel()
        task = nil
        isLoading = false
    }

    func reset() {
        releaseDecodedImage()
        selectedSource = nil
        hasSelection = false
    }

    func releaseDecodedImage() {
        cancelLoading()
        image = nil
        error = nil
    }
}
#endif
