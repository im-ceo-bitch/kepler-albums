import Photos
import UIKit

extension MediaItem {
    var imageRevision: UInt64 {
        let modified: Date?
        switch origin {
        case .photos(let asset): modified = asset.modificationDate
        case .file: modified = date
        }
        return modified?.timeIntervalSinceReferenceDate.bitPattern ?? 0
    }
}

/// First try a high-quality, local PhotoKit rendition. When it lives in
/// iCloud a grid tile can still use a small local proxy. Only a viewer may
/// initiate a download, and a failed attempt never retries indefinitely.
enum PhotoRequestStage: Equatable {
    case local, localProxy, cloud

    func fallback(mode: ImageMode, visibleViewer: Bool) -> Self? {
        guard self == .local else { return nil }
        if mode == .thumbnail { return .localProxy }
        return visibleViewer ? .cloud : nil
    }
}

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
        let isViewer: Bool
        let onCloudOnly: (() -> Void)?
        let completion: (UIImage?) -> Void

        init(_ ticket: ImageTicket, isViewer: Bool, onCloudOnly: (() -> Void)?, completion: @escaping (UIImage?) -> Void) {
            self.ticket = ticket
            self.isViewer = isViewer
            self.onCloudOnly = onCloudOnly
            self.completion = completion
        }

        func deliver(_ image: UIImage?, cloudOnly: Bool = false) {
            guard ticket?.claimDelivery() == true else { return }
            if cloudOnly { onCloudOnly?() }
            completion(image)
        }
    }

    /// Pending main-queue deliveries keep the same object as the cache.
    /// Invalidating a revision also revokes results already queued for display.
    private final class Preview: NSObject {
        let itemID: String
        let key: NSString
        var image: UIImage?

        init(itemID: String, key: String, image: UIImage?) {
            self.itemID = itemID
            self.key = key as NSString
            self.image = image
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
        var cloudTask: Task<Void, Never>?

        var hasViewer: Bool {
            listeners.values.contains { $0.isViewer && $0.ticket?.pending == true }
        }

        init(_ item: MediaItem, _ size: CGSize, _ mode: ImageMode, _ priority: ImageBudget.Priority) {
            self.item = item
            self.size = size
            self.mode = mode
            self.priority = priority
        }
    }

    private let photos = PHCachingImageManager()
    private let thumbnails = NSCache<NSString, Preview>()
    private let previews = NSHashTable<Preview>.weakObjects()
    private let files = OperationQueue()
    private var budget = ImageBudget()
    private var active: [String: Flight] = [:]
    private var warmPhotos: [(key: String, itemID: String, asset: PHAsset)] = []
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
                 onCloudOnly: (() -> Void)? = nil,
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
                if flight.listeners.isEmpty || (flight.cloudTask != nil && !flight.hasViewer) {
                    self.discard(key, notify: true)
                    self.schedule()
                }
            }
        }
        flight.listeners[id] = Listener(ticket, isViewer: priority == .viewer, onCloudOnly: onCloudOnly,
                                        completion: completion)
        return ticket
    }

    private func deferred(_ preview: Preview?, completion: @escaping (UIImage?) -> Void) -> ImageTicket {
        let ticket = ImageTicket()
        let epoch = generation
        DispatchQueue.main.async { [weak ticket, weak self] in
            guard ticket?.claimDelivery() == true else { return }
            completion(self?.generation == epoch ? preview?.image : nil)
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
                    warmPhotos.append((key, item.id, asset))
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

    /// Same-library edits and deletions need not blank every other visible
    /// tile or cancel an unrelated open photo on a library refresh.
    func invalidate(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        for preview in previews.allObjects where ids.contains(preview.itemID) {
            preview.image = nil
            thumbnails.removeObject(forKey: preview.key)
        }
        for key in active.compactMap({ ids.contains($0.value.item.id) ? $0.key : nil }) {
            discard(key, notify: true)
        }
        let removed = warmPhotos.filter { ids.contains($0.itemID) }
        if !removed.isEmpty {
            warmPhotos.removeAll { ids.contains($0.itemID) }
            photos.stopCachingImages(for: removed.map { $0.asset }, targetSize: warmSize,
                                     contentMode: .aspectFill, options: photoOptions(.thumbnail))
        }
        schedule()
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
        flight.cloudTask?.cancel()
        if let requestID = flight.photoID { photos.cancelImageRequest(requestID) }
        if notify, !flight.listeners.isEmpty {
            let listeners = flight.listeners
            DispatchQueue.main.async { listeners.values.forEach { $0.deliver(nil) } }
        }
    }

    private func identity(_ item: MediaItem, _ size: CGSize, _ mode: ImageMode) -> String {
        "\(mode).\(Int(size.width))x\(Int(size.height)).\(item.imageRevision).\(item.id)"
    }

    private func photoOptions(_ mode: ImageMode, stage: PhotoRequestStage = .local) -> PHImageRequestOptions {
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = stage == .cloud
        options.isSynchronous = false
        options.deliveryMode = stage == .localProxy ? .fastFormat : .highQualityFormat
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
        switch flight.item.origin {
        case .photos(let asset):
            requestPhoto(asset, flight: flight, key: key, stage: .local)
        case .file(let url):
            let operation = FilePreviewOperation(item: flight.item, url: url, size: flight.size, mode: flight.mode) {
                [weak self, weak flight] image in
                DispatchQueue.main.async { [weak self, weak flight] in
                    guard let self, let flight else { return }
                    self.finish(flight, key: key, image: image)
                }
            }
            operation.queuePriority = flight.priority.speculative ? .low : (flight.mode == .full ? .veryHigh : .normal)
            flight.file = operation
            files.addOperation(operation)
        }
    }

    private func requestPhoto(_ asset: PHAsset, flight: Flight, key: String, stage: PhotoRequestStage) {
        flight.photoID = photos.requestImage(
            for: asset, targetSize: flight.size, contentMode: flight.mode == .thumbnail ? .aspectFill : .aspectFit,
            options: photoOptions(flight.mode, stage: stage)
        ) { [weak self, weak flight] image, info in
            let cancelled = info?[PHImageCancelledKey] as? Bool == true
            let failed = info?[PHImageErrorKey] != nil
            let inCloud = info?[PHImageResultIsInCloudKey] as? Bool == true
            DispatchQueue.main.async { [weak self, weak flight] in
                guard let self, let flight, self.active[key] === flight else { return }
                flight.photoID = nil
                if !cancelled, image == nil, inCloud,
                   let next = stage.fallback(mode: flight.mode, visibleViewer: flight.hasViewer) {
                    if next == .cloud {
                        self.scheduleDownload(flight, key: key)
                    } else {
                        self.requestPhoto(asset, flight: flight, key: key, stage: next)
                    }
                    return
                }
                let result = cancelled || failed ? nil : image
                self.finish(flight, key: key, image: result, cache: stage != .localProxy,
                            cloudOnly: !cancelled && result == nil && (inCloud || stage == .localProxy))
            }
        }
    }

    private func scheduleDownload(_ flight: Flight, key: String) {
        // A brief swipe past an offloaded photo shouldn't fetch its original.
        // Release the admission slot even if PhotoKit stops responding offline.
        flight.cloudTask = Task { [weak self, weak flight] in
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            guard let self, let flight, self.active[key] === flight,
                  case .photos(let asset) = flight.item.origin else { return }
            guard flight.hasViewer, !self.inBackground else {
                self.discard(key, notify: true)
                self.schedule()
                return
            }
            self.requestPhoto(asset, flight: flight, key: key, stage: .cloud)
            do { try await Task.sleep(for: .seconds(45)) } catch { return }
            guard self.active[key] === flight else { return }
            self.discard(key, notify: true)
            self.schedule()
        }
    }

    private func finish(_ flight: Flight, key: String, image: UIImage?, cache: Bool = true,
                        cloudOnly: Bool = false) {
        guard active[key] === flight else { return }
        active.removeValue(forKey: key)
        budget.remove(key)
        flight.cloudTask?.cancel()
        schedule()
        let preview = Preview(itemID: flight.item.id, key: key, image: image)
        previews.add(preview)
        if cache, flight.mode == .thumbnail, !recovering, !inBackground,
           let bitmap = image?.cgImage, bitmap.height > 0, bitmap.bytesPerRow <= 4 * 1024 * 1024 / bitmap.height {
            thumbnails.setObject(preview, forKey: preview.key, cost: bitmap.bytesPerRow * bitmap.height)
        }
        let epoch = generation
        for listener in flight.listeners.values {
            listener.deliver(generation == epoch ? preview.image : nil, cloudOnly: cloudOnly)
        }
    }
}
