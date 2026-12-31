import Foundation
import CryptoKit
import Photos
import UniformTypeIdentifiers

enum PhotoBridgeError: Error, Sendable {
    case accessChanged, invalidSource, unsupportedCombination, creationFailed, uncertainCommit
}

/// Read visible originals and create new assets. Never update an existing asset.
/// A miss means no exact same-name original was found in the accessible subset.
enum PhotoBridge {
    private static let writer = Writer()

    private static func access() throws -> PHAuthorizationStatus {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else { throw PhotoBridgeError.accessChanged }
        return status
    }

    /// Narrow the search by media family and original name before requesting any
    /// bytes. Comparisons do not strip extensions, punctuation or diacritics.
    private struct Slot: Hashable {
        let name: String
        let video: Bool

        init(_ name: String, video: Bool) {
            self.name = name.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
            self.video = video
        }

        init(_ file: ImportFile) { self.init(file.name, video: file.item.isVideo) }

        init?(_ resource: PHAssetResource) {
            guard !resource.originalFilename.isEmpty else { return nil }
            switch resource.type {
            case .photo, .alternatePhoto: self.init(resource.originalFilename, video: false)
            case .video, .pairedVideo: self.init(resource.originalFilename, video: true)
            default: return nil // Exclude edits, adjustment bases, proxies and sidecars.
            }
        }
    }

    private struct Identity: Hashable {
        let slot: Slot
        let digest: String
    }

    private struct Evidence {
        var originals = Set<String>()
        var paired = Set<String>()
        var alternate = false
        var hasComponent: Bool { !originals.isEmpty || !paired.isEmpty || alternate }
    }

    static func check(_ units: [ImportUnit], progress: @escaping @Sendable (Int) -> Void) async throws -> KnownOriginals {
        try Task.checkCancellation()
        let initial = try access()
        guard !units.isEmpty else { return KnownOriginals() }

        var wanted = Set<Slot>()
        for unit in units {
            for file in unit.files where !file.name.isEmpty { wanted.insert(Slot(file)) }
        }
        guard !wanted.isEmpty else { return KnownOriginals(uncertain: Set(units.map(\.id))) }

        var pending: [Slot: [PHAssetResource]] = [:]
        let fetch = PHFetchOptions()
        fetch.includeHiddenAssets = false
        fetch.includeAllBurstAssets = true
        let assets = PHAsset.fetchAssets(with: fetch)
        for index in 0..<assets.count {
            try Task.checkCancellation()
            if index.isMultiple(of: 64) {
                guard try access() == initial else { throw PhotoBridgeError.accessChanged }
            }
            autoreleasepool {
                let asset = assets.object(at: index)
                guard !asset.isHidden, asset.mediaType == .image || asset.mediaType == .video else { return }
                for resource in PHAssetResource.assetResources(for: asset) {
                    guard let slot = Slot(resource), wanted.contains(slot) else { continue }
                    pending[slot, default: []].append(resource)
                }
            }
        }

        var unreadable = Set<Slot>()
        var evidence: [Identity: Evidence] = [:]
        var result = KnownOriginals()
        // Bound UI updates to roughly 100 per scan, including large archives.
        let interval = units.count <= 100 ? 1 : 16 * ((units.count + 1599) / 1600)
        for (index, unit) in units.enumerated() {
            try Task.checkCancellation()
            if index.isMultiple(of: interval) {
                guard try access() == initial else { throw PhotoBridgeError.accessChanged }
            }
            let primary = Identity(slot: Slot(unit.primary), digest: unit.primary.digest)
            let companion = unit.pairedVideo.map { Identity(slot: Slot($0), digest: $0.digest) }
            let slots = [primary.slot] + (companion.map { [$0.slot] } ?? [])
            // Even if many selected files share a name, hash each candidate only once.
            for slot in slots {
                guard let candidates = pending.removeValue(forKey: slot) else { continue }
                for resource in candidates {
                    guard let digest = try await ResourceDigest().read(resource) else {
                        unreadable.insert(slot)
                        continue
                    }
                    let key = Identity(slot: slot, digest: digest)
                    switch resource.type {
                    case .photo, .video:
                        evidence[key, default: Evidence()].originals.insert(resource.assetLocalIdentifier)
                    case .pairedVideo:
                        evidence[key, default: Evidence()].paired.insert(resource.assetLocalIdentifier)
                    default:
                        evidence[key, default: Evidence()].alternate = true
                    }
                }
            }

            let still = evidence[primary] ?? Evidence()
            let unknown = slots.contains { $0.name.isEmpty || unreadable.contains($0) }
            if let companion {
                let clip = evidence[companion] ?? Evidence()
                if !still.originals.isDisjoint(with: clip.paired) {
                    result.matches.insert(unit.id)
                } else if still.hasComponent || clip.hasComponent || unknown {
                    result.uncertain.insert(unit.id)
                }
            } else if !still.originals.isEmpty {
                result.matches.insert(unit.id)
            } else if still.hasComponent || unknown {
                result.uncertain.insert(unit.id)
            }
            let done = index + 1
            if done.isMultiple(of: interval) || done == units.count { progress(done) }
        }
        try Task.checkCancellation()
        guard try access() == initial else { throw PhotoBridgeError.accessChanged }
        result.uncertain.subtract(result.matches)
        return result
    }

    static func save(_ unit: ImportUnit) async throws -> String {
        try await writer.save(unit)
    }

    private actor Writer {
        private var pendingDigests = Set<String>()

        func save(_ unit: ImportUnit) async throws -> String {
            try Task.checkCancellation()
            let permission = try PhotoBridge.access()
            let files = unit.files
            guard files.allSatisfy({ $0.url.isFileURL && !$0.name.isEmpty && $0.bytes > 0 }) else {
                throw PhotoBridgeError.invalidSource
            }
            var types: [PHAssetResourceType] = [unit.primary.item.isVideo ? .video : .photo]
            if let movie = unit.pairedVideo {
                guard let identifier = unit.primary.liveID, !identifier.isEmpty,
                      identifier == movie.liveID, !unit.primary.item.isVideo, movie.item.isVideo,
                      movie.url != unit.primary.url else { throw PhotoBridgeError.invalidSource }
                types.append(.pairedVideo)
            } else if unit.primary.liveID != nil {
                throw PhotoBridgeError.invalidSource
            }
            guard PHAssetCreationRequest.supportsAssetResourceTypes(types.map { NSNumber(value: $0.rawValue) }) else {
                throw PhotoBridgeError.unsupportedCombination
            }
            let keys = Set(files.map(\.digest))
            guard keys.count == files.count, pendingDigests.isDisjoint(with: keys) else {
                throw PhotoBridgeError.invalidSource
            }
            pendingDigests.formUnion(keys)
            defer { pendingDigests.subtract(keys) }
            return try await Transaction(unit, types: types, permission: permission).perform()
        }
    }

    /// Keep both file read intents and their folder leases alive until Photos
    /// completes its copy. The synchronous commit runs on a dedicated worker.
    private final class Transaction: @unchecked Sendable {
        private static let queue: OperationQueue = {
            let queue = OperationQueue()
            queue.name = "Albums.Import.PhotoKit"
            queue.maxConcurrentOperationCount = 1
            queue.qualityOfService = .userInitiated
            return queue
        }()

        private let files: [ImportFile]
        private let types: [PHAssetResourceType]
        private let permission: PHAuthorizationStatus
        private let coordinator = NSFileCoordinator(filePresenter: nil)
        private let intents: [NSFileAccessIntent]
        private let lock = NSLock()
        private var cancelled = false
        private var submitted = false
        private var pending: CheckedContinuation<String, Error>?

        init(_ unit: ImportUnit, types: [PHAssetResourceType], permission: PHAuthorizationStatus) {
            files = unit.files
            self.types = types
            self.permission = permission
            intents = unit.files.map { NSFileAccessIntent.readingIntent(with: $0.url, options: .withoutChanges) }
        }

        func perform() async throws -> String {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let run = lock.withLock {
                        guard !cancelled else { return false }
                        pending = continuation
                        return true
                    }
                    guard run else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    coordinator.coordinate(with: intents, queue: Self.queue) { [self] error in
                        let reply = lock.withLock { () -> CheckedContinuation<String, Error>? in
                            defer { pending = nil }
                            return pending
                        }
                        guard let reply else { return }
                        reply.resume(with: Result { try commit(error) })
                    }
                }
            } onCancel: { [self] in
                cancel()
            }
        }

        private func cancel() {
            lock.lock()
            guard !submitted else { lock.unlock(); return }
            cancelled = true
            let reply = pending
            pending = nil
            lock.unlock()
            coordinator.cancel()
            reply?.resume(throwing: CancellationError())
        }

        private func commit(_ error: Error?) throws -> String {
            guard error == nil else { throw PhotoBridgeError.invalidSource }
            let urls = intents.map(\.url)
            for (file, url) in zip(files, urls) {
                guard url.standardizedFileURL == file.url.standardizedFileURL else {
                    throw PhotoBridgeError.invalidSource
                }
                do { try FileInspector.validate(file) }
                catch { throw PhotoBridgeError.invalidSource }
            }
            guard try PhotoBridge.access() == permission else { throw PhotoBridgeError.accessChanged }
            try lock.withLock {
                guard !cancelled else { throw CancellationError() }
                submitted = true
            }
            // Cancellation stops at this boundary. The caller must journal the
            // actual commit outcome even if the user stops the rest of the batch.
            var identifier: String?
            do {
                try PHPhotoLibrary.shared().performChangesAndWait { [self] in
                    let request = PHAssetCreationRequest.forAsset()
                    if let date = files.compactMap(\.captured).first { request.creationDate = date }
                    for index in files.indices {
                        let file = files[index]
                        let options = PHAssetResourceCreationOptions()
                        options.originalFilename = file.name
                        options.shouldMoveFile = false
                        if let uti = file.typeIdentifier {
                            if #available(iOS 26, *) { options.contentType = UTType(uti) }
                            else { options.uniformTypeIdentifier = uti }
                        }
                        request.addResource(with: types[index], fileURL: urls[index], options: options)
                    }
                    identifier = request.placeholderForCreatedAsset?.localIdentifier
                }
            } catch {
                throw PhotoBridgeError.creationFailed
            }
            guard let identifier, !identifier.isEmpty else { throw PhotoBridgeError.uncertainCommit }
            return identifier
        }
    }
}

/// PhotoKit delivers chunks and its final callback on the same serial queue.
/// Only the request ID and cancellation state are shared with the calling task.
private final class ResourceDigest: @unchecked Sendable {
    private let lock = NSLock()
    private let manager = PHAssetResourceManager.default()
    private var requestID: PHAssetResourceDataRequestID?
    private var cancelled = false
    private var finished = false
    private var hash = SHA256()
    private var receivedData = false

    func read(_ resource: PHAssetResource) async throws -> String? {
        let digest: String? = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return await withCheckedContinuation { reply in
                let options = PHAssetResourceRequestOptions()
                options.isNetworkAccessAllowed = false
                let id = manager.requestData(for: resource, options: options) { [self] bytes in
                    if !bytes.isEmpty {
                        hash.update(data: bytes)
                        receivedData = true
                    }
                } completionHandler: { [self] error in
                    lock.withLock {
                        requestID = nil
                        finished = true
                    }
                    guard error == nil, receivedData else {
                        reply.resume(returning: nil)
                        return
                    }
                    reply.resume(returning: hash.finalize().map { String(format: "%02x", $0) }.joined())
                }
                let stop = lock.withLock {
                    guard !finished else { return false }
                    requestID = id
                    return cancelled
                }
                if stop { manager.cancelDataRequest(id) }
            }
        } onCancel: { [self] in
            let id = lock.withLock {
                cancelled = true
                return requestID
            }
            if let id { manager.cancelDataRequest(id) }
        }
        try Task.checkCancellation()
        return digest
    }
}
