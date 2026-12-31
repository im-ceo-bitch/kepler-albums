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

    fileprivate var pending: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancellation != nil
    }

    fileprivate func claimDelivery() -> Bool { take() != nil }
    func cancel() { take()?() }
    deinit { cancel() }
}

@MainActor
final class ImagePipeline {
    static let shared = ImagePipeline()

    private final class Listener {
        weak var ticket: ImageTicket?
        let completion: (UIImage?) -> Void

        init(_ ticket: ImageTicket, completion: @escaping (UIImage?) -> Void) {
            self.ticket = ticket
            self.completion = completion
        }

        func deliver(_ image: UIImage?) {
            if ticket?.claimDelivery() == true { completion(image) }
        }
    }

    @MainActor private final class Flight {
        let item: MediaItem
        let size: CGSize
        let mode: ImageMode
        var priority: ImageBudget.Priority
        var listeners: [UUID: Listener] = [:]
        var file: FilePreviewOperation?
        var photoID: PHImageRequestID?

        init(_ item: MediaItem, _ size: CGSize, _ mode: ImageMode, _ priority: ImageBudget.Priority) {
            self.item = item
            self.size = size
            self.mode = mode
            self.priority = priority
        }
    }

    private let photos = PHCachingImageManager()
    private let thumbnails = NSCache<NSString, UIImage>()
    private let files = OperationQueue()
    private var budget = ImageBudget()
    private var active: [String: Flight] = [:]
    private var warmPhotos: [(key: String, asset: PHAsset)] = []
    private var warmSize: CGSize = .zero
    private var observers: [NSObjectProtocol] = []
    private var generation: UInt = 0
    private var scheduled = false
    private var inBackground = false
    private var recovering = false
    private var recovery: Task<Void, Never>?

    private init() {
        files.name = "Albums.FilePreviews"
        files.maxConcurrentOperationCount = ImageBudget.fileSlots
        files.qualityOfService = .userInitiated
        thumbnails.countLimit = 512
        thumbnails.totalCostLimit = ImageBudget.cacheBytes
        observe(UIApplication.didReceiveMemoryWarningNotification) { $0.memoryPressure() }
        observe(UIApplication.didEnterBackgroundNotification) { pipeline in
            pipeline.inBackground = true
            pipeline.trim()
        }
        observe(UIApplication.willEnterForegroundNotification) { pipeline in
            pipeline.inBackground = false
            pipeline.schedule()
        }
    }

    private func observe(_ name: Notification.Name, action: @escaping @MainActor @Sendable (ImagePipeline) -> Void) {
        observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) {
            [weak self] _ in
            MainActor.assumeIsolated {
                if let self { action(self) }
            }
        })
    }

    func request(_ item: MediaItem, pixels: CGSize, mode: ImageMode, speculative: Bool = false,
                 completion: @escaping (UIImage?) -> Void) -> ImageTicket {
        let size = ImageSizing.target(pixels, mode: mode)
        let key = identity(item, size, mode)
        if speculative && (recovering || inBackground) {
            return deferred(nil, completion: completion)
        }
        if mode == .thumbnail, let cached = thumbnails.object(forKey: key as NSString) {
            return deferred(cached, completion: completion)
        }

        let priority: ImageBudget.Priority = speculative ? .neighbor : (mode == .full ? .viewer : .visible)
        let flight = active[key] ?? enqueue(item, key, size, mode, priority)
        if priority.rawValue < flight.priority.rawValue {
            budget.promote(key, to: priority)
            flight.priority = priority
            flight.file?.queuePriority = priority == .viewer ? .veryHigh : .normal
        }
        let id = UUID()
        let ticket = ImageTicket { [weak self, weak flight] in
            Task { @MainActor in
                guard let self, let flight, self.active[key] === flight else { return }
                flight.listeners.removeValue(forKey: id)
                if flight.listeners.isEmpty {
                    self.discard(key)
                    self.schedule()
                }
            }
        }
        flight.listeners[id] = Listener(ticket, completion: completion)
        return ticket
    }

    private func deferred(_ image: UIImage?, completion: @escaping (UIImage?) -> Void) -> ImageTicket {
        let ticket = ImageTicket()
        let epoch = generation
        DispatchQueue.main.async { [weak ticket, weak self] in
            guard ticket?.claimDelivery() == true else { return }
            completion(self?.generation == epoch ? image : nil)
        }
        return ticket
    }

    /// Warming is speculative. A visible cell adopts in-flight file work
    /// rather than decoding again. Camera roll items use PhotoKit's own cache.
    func preheat(_ items: [MediaItem], pixels: CGSize, start: Bool) {
        guard !items.isEmpty, !start || (!recovering && !inBackground) else { return }
        let size = ImageSizing.target(pixels, mode: .thumbnail)
        if start, warmSize != size {
            stopWarming()
            warmSize = size
        }
        var added: [PHAsset] = []
        var removed: [PHAsset] = []
        let maxPhotos = ImageBudget.photoWindow(size)
        var warmFiles = active.values.lazy.filter { $0.priority == .preheat }.count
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
                    guard warmFiles < 16, !item.isVideo, active[key] == nil,
                          thumbnails.object(forKey: key as NSString) == nil else { continue }
                    _ = enqueue(item, key, size, .thumbnail, .preheat)
                    warmFiles += 1
                } else if active[key]?.priority == .preheat {
                    discard(key)
                }
            }
        }
        if !added.isEmpty || !removed.isEmpty {
            let options = photoOptions(.thumbnail)
            if !removed.isEmpty {
                photos.stopCachingImages(for: removed, targetSize: size, contentMode: .aspectFill, options: options)
            }
            if !added.isEmpty {
                photos.startCachingImages(for: added, targetSize: size, contentMode: .aspectFill, options: options)
            }
        }
        if !start { schedule() }
    }

    /// Invalidate a complete source, including cached results queued before
    /// revocation. A late callback must never satisfy a newer job for that ID.
    func clear() {
        generation &+= 1
        trim()
        for key in Array(active.keys) { discard(key, notify: true) }
    }

    private func memoryPressure() {
        recovering = true
        trim()
        recovery?.cancel()
        recovery = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            self?.recovering = false
            self?.schedule()
        }
        schedule()
    }

    private func stopWarming() {
        if !warmPhotos.isEmpty { photos.stopCachingImagesForAllAssets() }
        warmPhotos.removeAll(keepingCapacity: true)
        for key in active.compactMap({ $0.value.priority == .preheat ? $0.key : nil }) { discard(key) }
    }

    private func trim() {
        thumbnails.removeAllObjects()
        stopWarming()
        for key in active.compactMap({ $0.value.priority == .neighbor ? $0.key : nil }) {
            discard(key, notify: true)
        }
    }

    private func discard(_ key: String, notify: Bool = false) {
        guard let flight = active.removeValue(forKey: key) else { return }
        budget.remove(key)
        flight.file?.cancel()
        if let requestID = flight.photoID { photos.cancelImageRequest(requestID) }
        if notify, !flight.listeners.isEmpty {
            let listeners = flight.listeners
            DispatchQueue.main.async { listeners.values.forEach { $0.deliver(nil) } }
        }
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

    private func enqueue(_ item: MediaItem, _ key: String, _ size: CGSize, _ mode: ImageMode,
                         _ priority: ImageBudget.Priority) -> Flight {
        let flight = Flight(item, size, mode, priority)
        active[key] = flight
        let lane: ImageBudget.Lane
        switch item.origin {
        case .photos: lane = .photos
        case .file: lane = .files
        }
        budget.enqueue(.init(key: key, lane: lane, priority: priority, size: size))
        schedule()
        return flight
    }

    /// Consolidate requests from the current layout pass. This also avoids
    /// submitting a decode when a cell has already been reused by the next pass.
    private func schedule() {
        guard !scheduled, !inBackground, !active.isEmpty else { return }
        scheduled = true
        DispatchQueue.main.async { [weak self] in self?.drain() }
    }

    private func drain() {
        scheduled = false
        guard !inBackground else { return }
        while let key = budget.takeNext(constrained: recovering) {
            guard let flight = active[key] else { budget.remove(key); continue }
            if flight.priority != .preheat && !flight.listeners.values.contains(where: { $0.ticket?.pending == true }) {
                discard(key)
                continue
            }
            begin(flight, key: key)
        }
    }

    private func begin(_ flight: Flight, key: String) {
        let size = flight.size
        let mode = flight.mode
        let finish: @Sendable (UIImage?) -> Void = { [weak self, weak flight] image in
            DispatchQueue.main.async { [weak self, weak flight] in
                guard let self, let flight, self.active[key] === flight else { return }
                self.active.removeValue(forKey: key)
                self.budget.remove(key)
                self.schedule()
                if mode == .thumbnail, !self.recovering, !self.inBackground,
                   let image, let bitmap = image.cgImage {
                    let cost = bitmap.bytesPerRow * bitmap.height
                    if cost <= 4 * 1024 * 1024 {
                        self.thumbnails.setObject(image, forKey: key as NSString, cost: cost)
                    }
                }
                let epoch = self.generation
                for listener in flight.listeners.values {
                    listener.deliver(self.generation == epoch ? image : nil)
                }
            }
        }
        switch flight.item.origin {
        case .photos(let asset):
            flight.photoID = photos.requestImage(
                for: asset, targetSize: size, contentMode: mode == .thumbnail ? .aspectFill : .aspectFit,
                options: photoOptions(mode)
            ) { image, info in
                let cancelled = info?[PHImageCancelledKey] as? Bool == true
                finish(cancelled || info?[PHImageErrorKey] != nil ? nil : image)
            }
        case .file(let url):
            let operation = FilePreviewOperation(item: flight.item, url: url, size: size, mode: mode, finish: finish)
            operation.queuePriority = flight.priority.speculative ? .low : (mode == .full ? .veryHigh : .normal)
            flight.file = operation
            files.addOperation(operation)
        }
    }
}
