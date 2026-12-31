import AVFoundation
import ImageIO
import UIKit

/// One bounded OperationQueue slot covers the coordinated read and decode.
/// Retaining the item keeps its folder's security scope alive for the read.
final class FilePreviewOperation: Operation, @unchecked Sendable {
    private let item: MediaItem
    private let url: URL
    private let size: CGSize
    private let mode: ImageMode
    private let finish: @Sendable (UIImage?) -> Void
    private let lock = NSLock()
    private var coordinator: NSFileCoordinator?
    private var videoTask: Task<Void, Never>?

    init(item: MediaItem, url: URL, size: CGSize, mode: ImageMode,
         finish: @escaping @Sendable (UIImage?) -> Void) {
        self.item = item
        self.url = url
        self.size = size
        self.mode = mode
        self.finish = finish
        super.init()
    }

    override func cancel() {
        super.cancel()
        lock.lock()
        let pendingRead = coordinator
        let frame = videoTask
        lock.unlock()
        pendingRead?.cancel()
        frame?.cancel()
    }

    override func main() {
        autoreleasepool {
            guard !isCancelled else { return }
            let result = readPreview()
            if !isCancelled { finish(result) }
        }
    }

    private func readPreview() -> UIImage? {
        guard canRead(url) else { return nil }
        let reader = NSFileCoordinator(filePresenter: nil)
        lock.lock()
        coordinator = reader
        lock.unlock()
        defer {
            lock.lock()
            coordinator = nil
            lock.unlock()
        }
        guard !isCancelled else { return nil }
        var error: NSError?
        var image: UIImage?
        reader.coordinate(readingItemAt: url, options: .withoutChanges, error: &error) { actualURL in
            guard !self.isCancelled, self.canRead(actualURL) else { return }
            let bitmap = self.item.isVideo ? self.videoFrame(actualURL) : self.downsample(actualURL)
            if let bitmap, !self.isCancelled { image = UIImage(cgImage: bitmap) }
        }
        return error == nil ? image : nil
    }

    private func canRead(_ location: URL) -> Bool {
        guard location.isFileURL,
              let attributes = try? location.resourceValues(forKeys: [
                .isRegularFileKey, .isSymbolicLinkKey, .ubiquitousItemDownloadingStatusKey
              ]) else { return false }
        return attributes.isRegularFile == true && attributes.isSymbolicLink != true
            && attributes.ubiquitousItemDownloadingStatus != .notDownloaded
    }

    private func downsample(_ location: URL) -> CGImage? {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(location as CFURL, sourceOptions as CFDictionary),
              CGImageSourceGetCount(source) > 0, !isCancelled else { return nil }
        let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let width = (info?[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue ?? 0
        let height = (info?[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue ?? 0
        let orientation = (info?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        let rotated = (5...8).contains(orientation)
        let dimensions = CGSize(width: rotated ? height : width, height: rotated ? width : height)
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: ImageSizing.maxImageEdge(
                source: dimensions, target: size, mode: mode
            )
        ]
        guard !isCancelled else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private func videoFrame(_ location: URL) -> CGImage? {
        let edge = max(size.width, size.height)
        let posterSize = mode == .thumbnail
            ? CGSize(width: min(1280, edge * 2), height: min(1280, edge * 2)) : size
        let frame = PosterFrame(url: location, size: posterSize)
        let task = Task.detached(priority: .userInitiated) { [item] in
            defer { withExtendedLifetime(item.accessLease) { _ = frame.ready.signal() } }
            await withTaskCancellationHandler {
                await frame.generate()
            } onCancel: {
                frame.cancel()
            }
        }
        lock.lock()
        videoTask = task
        lock.unlock()
        if isCancelled { task.cancel() }
        // NSFileCoordinator's accessor must remain open for AVFoundation. Only
        // a dedicated file worker waits here, never the main or Swift task pool.
        let state = frame.ready.wait(timeout: .now() + 10)
        lock.lock()
        videoTask = nil
        lock.unlock()
        guard state == .success else {
            task.cancel()
            return nil
        }
        return frame.bitmap
    }

    /// One generator per request. The worker finishes configuration before
    /// publishing this object. Cancellation is the sole concurrent operation,
    /// and the bitmap is read only after the semaphore reports completion.
    private final class PosterFrame: @unchecked Sendable {
        let ready = DispatchSemaphore(value: 0)
        private let generator: AVAssetImageGenerator
        private(set) var bitmap: CGImage?

        init(url: URL, size: CGSize) {
            let asset = AVURLAsset(url: url, options: [
                AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
            ])
            generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = size
        }

        func generate() async {
            guard !Task.isCancelled else { return }
            if let result = try? await generator.image(at: .zero), !Task.isCancelled {
                bitmap = result.image
            }
        }

        func cancel() {
            generator.cancelAllCGImageGeneration()
        }
    }
}
