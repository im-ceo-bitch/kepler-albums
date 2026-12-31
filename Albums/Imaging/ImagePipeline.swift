import Photos
import UIKit

/// A pending view owns its ticket. Reuse or deallocation revokes delivery
/// immediately, even if a result has already been posted to the main queue.
final class ImageTicket: @unchecked Sendable {
    private let lock = NSLock()
    private var cancellation: (() -> Void)?

    fileprivate init(_ cancellation: @escaping () -> Void = {}) {
        self.cancellation = cancellation
    }

    private func take() -> (() -> Void)? {
        lock.lock()
        defer { lock.unlock() }
        let action = cancellation
        cancellation = nil
        return action
    }

    fileprivate func claimDelivery() -> Bool { take() != nil }
    func cancel() { take()?() }
    deinit { cancel() }
}

@MainActor
final class ImagePipeline {
    static let shared = ImagePipeline()

    @MainActor private final class Flight {
        var listeners: [UUID: (UIImage?) -> Void] = [:]
        var file: FilePreviewOperation?
        var photoID: PHImageRequestID?
        var warming = false
    }

    private let photos = PHCachingImageManager()
    private let thumbnails = NSCache<NSString, UIImage>()
    private let files = OperationQueue()
    private var active: [String: Flight] = [:]
    private var warmPhotos: [(key: String, asset: PHAsset)] = []
    private var warmSize: CGSize = .zero
    private var memoryObserver: NSObjectProtocol?
    private var generation: UInt = 0

    private init() {
        files.name = "Albums.FilePreviews"
        files.maxConcurrentOperationCount = 2
        files.qualityOfService = .userInitiated
        thumbnails.countLimit = 512
        thumbnails.totalCostLimit = 36 * 1024 * 1024
        memoryObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.trim() }
        }
    }

    func request(_ item: MediaItem, pixels: CGSize, mode: ImageMode,
                 completion: @escaping (UIImage?) -> Void) -> ImageTicket {
        let size = ImageSizing.target(pixels, mode: mode)
        let key = identity(item, size, mode)
        if mode == .thumbnail, let cached = thumbnails.object(forKey: key as NSString) {
            let ticket = ImageTicket()
            let epoch = generation
            DispatchQueue.main.async { [weak ticket, weak self] in
                guard ticket?.claimDelivery() == true else { return }
                completion(self?.generation == epoch ? cached : nil)
            }
            return ticket
        }

        let flight = active[key] ?? begin(item, key, size, mode, warming: false)
        flight.warming = false
        flight.file?.queuePriority = mode == .full ? .veryHigh : .normal
        let id = UUID()
        let ticket = ImageTicket { [weak self, weak flight] in
            Task { @MainActor in
                guard let self, let flight, self.active[key] === flight else { return }
                flight.listeners.removeValue(forKey: id)
                if flight.listeners.isEmpty { self.discard(key) }
            }
        }
        flight.listeners[id] = { [weak ticket] result in
            if ticket?.claimDelivery() == true { completion(result) }
        }
        return ticket
    }

    /// Warming is speculative. A visible cell adopts in-flight file work
    /// rather than decoding again. Camera roll items use PhotoKit's own cache.
    func preheat(_ items: [MediaItem], pixels: CGSize, start: Bool) {
        guard !items.isEmpty else { return }
        let size = ImageSizing.target(pixels, mode: .thumbnail)
        if start, warmSize != size {
            photos.stopCachingImagesForAllAssets()
            warmPhotos.removeAll(keepingCapacity: true)
            warmSize = size
        }
        var added: [PHAsset] = []
        var removed: [PHAsset] = []
        let maxPhotos = min(72, max(4, 12_582_912 / Int(size.width * size.height * 4)))
        var warmFiles = active.values.lazy.filter { $0.warming }.count
        for item in items {
            let key = identity(item, size, .thumbnail)
            switch item.origin {
            case .photos(let asset):
                guard size == warmSize else { continue }
                if let index = warmPhotos.firstIndex(where: { $0.key == key }) {
                    if !start { removed.append(warmPhotos.remove(at: index).asset) }
                } else if start, added.count < maxPhotos {
                    if warmPhotos.count == maxPhotos {
                        removed.append(warmPhotos.removeFirst().asset)
                    }
                    warmPhotos.append((key, asset))
                    added.append(asset)
                }
            case .file:
                if start {
                    guard warmFiles < 16, active[key] == nil,
                          thumbnails.object(forKey: key as NSString) == nil else { continue }
                    _ = begin(item, key, size, .thumbnail, warming: true)
                    warmFiles += 1
                } else if active[key]?.warming == true {
                    discard(key)
                }
            }
        }
        let options = photoOptions(.thumbnail)
        if !removed.isEmpty {
            photos.stopCachingImages(for: removed, targetSize: size, contentMode: .aspectFill, options: options)
        }
        if !added.isEmpty {
            photos.startCachingImages(for: added, targetSize: size, contentMode: .aspectFill, options: options)
        }
    }

    /// Invalidate a complete source, including cached results queued before
    /// revocation. A late callback must never satisfy a newer job for that ID.
    func clear() {
        generation &+= 1
        trim()
        for key in Array(active.keys) {
            let listeners = active[key]?.listeners
            discard(key)
            DispatchQueue.main.async { listeners?.values.forEach { $0(nil) } }
        }
    }

    private func trim() {
        thumbnails.removeAllObjects()
        photos.stopCachingImagesForAllAssets()
        warmPhotos.removeAll()
        for key in active.compactMap({ $0.value.warming ? $0.key : nil }) { discard(key) }
    }

    private func discard(_ key: String) {
        guard let flight = active.removeValue(forKey: key) else { return }
        flight.file?.cancel()
        if let requestID = flight.photoID { photos.cancelImageRequest(requestID) }
    }

    private func identity(_ item: MediaItem, _ size: CGSize, _ mode: ImageMode) -> String {
        let version: Date?
        switch item.origin {
        case .photos(let asset): version = asset.modificationDate
        case .file: version = item.date
        }
        let revision = version?.timeIntervalSinceReferenceDate.bitPattern ?? 0
        return "\(mode).\(Int(size.width))x\(Int(size.height)).\(revision).\(item.id)"
    }

    private func photoOptions(_ mode: ImageMode) -> PHImageRequestOptions {
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = false
        options.isSynchronous = false
        options.deliveryMode = .highQualityFormat
        options.resizeMode = mode == .thumbnail ? .fast : .exact
        options.version = .current
        return options
    }

    private func begin(_ item: MediaItem, _ key: String, _ size: CGSize, _ mode: ImageMode,
                       warming: Bool) -> Flight {
        let flight = Flight()
        flight.warming = warming
        active[key] = flight
        // Always enqueue, even for a synchronous PhotoKit cache hit, so the
        // caller has time to retain the ticket and finish configuring its cell.
        let finish: @Sendable (UIImage?) -> Void = { [weak self, weak flight] image in
            DispatchQueue.main.async { [weak self, weak flight] in
                guard let self, let flight, self.active[key] === flight else { return }
                self.active.removeValue(forKey: key)
                if mode == .thumbnail, let image, let bitmap = image.cgImage {
                    let cost = bitmap.bytesPerRow * bitmap.height
                    if cost <= 4 * 1024 * 1024 {
                        self.thumbnails.setObject(image, forKey: key as NSString, cost: cost)
                    }
                }
                for listener in flight.listeners.values { listener(image) }
            }
        }
        switch item.origin {
        case .photos(let asset):
            flight.photoID = photos.requestImage(
                for: asset, targetSize: size, contentMode: mode == .thumbnail ? .aspectFill : .aspectFit,
                options: photoOptions(mode)
            ) { image, _ in finish(image) }
        case .file(let url):
            let operation = FilePreviewOperation(item: item, url: url, size: size, mode: mode, finish: finish)
            operation.queuePriority = warming ? .low : (mode == .full ? .veryHigh : .normal)
            flight.file = operation
            files.addOperation(operation)
        }
        return flight
    }
}
