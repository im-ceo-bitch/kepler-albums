import Foundation
import Photos

struct FolderResult: Sendable {
    let snapshot: SourceSnapshot
    let name: String
    let scope: String
    /// Persist only after the UI accepts this snapshot. A provider can refuse persistence.
    let bookmark: Data?
}

enum SourceReadError: Error {
    case photosPermission, folderPermission, unreadableFolder
}

/// File coordination and PhotoKit fetches are blocking. Keep them off both the main
/// thread and Swift's cooperative pool. At most one source is enumerated at a time.
enum MediaSources {
    private static let worker = DispatchQueue(label: "Albums.SourceScan", qos: .userInitiated)

    static func photos(progress: @escaping @Sendable (Int) -> Void) async throws -> SourceSnapshot {
        try await run { scan in
            try PhotoIndex.read(scan: scan, progress: progress)
        }
    }

    static func folder(url: URL?, bookmark: Data?, progress: @escaping @Sendable (Int) -> Void) async throws -> FolderResult {
        try await run { scan in
            try FolderIndex.open(url: url, bookmark: bookmark, scan: scan, progress: progress)
        }
    }

    private static func run<Value: Sendable>(
        _ work: @escaping @Sendable (SourceScan) throws -> Value
    ) async throws -> Value {
        let scan = SourceScan()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let value: Value = try await withCheckedThrowingContinuation { continuation in
                worker.async {
                    let result = Result<Value, Error> {
                        try scan.check()
                        let output = try work(scan)
                        try scan.check()
                        return output
                    }
                    continuation.resume(with: result)
                }
            }
            try Task.checkCancellation()
            return value
        } onCancel: {
            scan.cancel()
        }
    }
}

/// Observation from the queue and cancellation from the calling task are synchronized.
final class SourceScan: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    private var coordinator: NSFileCoordinator?

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    func check() throws {
        if isCancelled { throw CancellationError() }
    }

    func coordinateWith(_ coordinator: NSFileCoordinator) throws {
        lock.lock()
        defer { lock.unlock() }
        if stopped { throw CancellationError() }
        self.coordinator = coordinator
    }

    func cancel() {
        lock.lock()
        stopped = true
        let active = coordinator
        lock.unlock()
        active?.cancel()
    }

    static func newestFirst(_ lhs: MediaItem, _ rhs: MediaItem) -> Bool {
        let a = lhs.date ?? .distantPast
        let b = rhs.date ?? .distantPast
        return a == b ? lhs.id > rhs.id : a > b
    }

    static func byName(_ lhs: SourceAlbum, _ rhs: SourceAlbum) -> Bool {
        let order = lhs.name.localizedStandardCompare(rhs.name)
        return order == .orderedSame ? lhs.id < rhs.id : order == .orderedAscending
    }
}

private enum PhotoIndex {
    static func read(scan: SourceScan, progress: @Sendable (Int) -> Void) throws -> SourceSnapshot {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else { throw SourceReadError.photosPermission }

        let options = PHFetchOptions()
        options.includeAssetSourceTypes = [.typeUserLibrary, .typeiTunesSynced, .typeCloudShared]
        options.includeHiddenAssets = false
        options.includeAllBurstAssets = true
        options.predicate = NSPredicate(format: "mediaType == %d OR mediaType == %d",
                                        PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue)
        let assets = PHAsset.fetchAssets(with: options)
        var result = SourceSnapshot()
        result.items.reserveCapacity(assets.count)
        try walk(assets, scan: scan, progress: progress) { asset in
            guard !asset.isHidden else { return }
            let video = asset.mediaType == .video
            let types = asset.mediaSubtypes
            result.items.append(MediaItem(
                id: "photos:" + asset.localIdentifier,
                origin: .photos(asset),
                date: asset.creationDate,
                isVideo: video,
                duration: video && asset.duration > 0 ? asset.duration : nil,
                isFavorite: asset.isFavorite,
                isScreenshot: types.contains(.photoScreenshot),
                isScreenRecording: types.contains(.videoScreenRecording),
                isLivePhoto: types.contains(.photoLive),
                isPortrait: types.contains(.photoDepthEffect)
            ))
        }
        result.items.sort(by: SourceScan.newestFirst)
        try scan.check()

        // Never infer app of origin from a filename. A named album's actual membership
        // is intersected with the visible library, even if Photos changes mid-scan.
        if status == .authorized && !result.items.isEmpty {
            var library: [String: Int] = [:]
            library.reserveCapacity(result.items.count)
            for (index, item) in result.items.enumerated() {
                if case .photos(let asset) = item.origin { library[asset.localIdentifier] = index }
            }
            let albums = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
            for index in 0..<albums.count {
                try scan.check()
                try autoreleasepool {
                    let album = albums.object(at: index)
                    guard let title = album.localizedTitle, !title.isEmpty else { return }
                    let members = PHAsset.fetchAssets(in: album, options: options)
                    var positions: [Int] = []
                    try walk(members, scan: scan, progress: { _ in }) { member in
                        if let position = library[member.localIdentifier] { positions.append(position) }
                    }
                    guard !positions.isEmpty else { return }
                    let items = positions.sorted().map { result.items[$0] }
                    result.albums.append(SourceAlbum(id: "album:" + album.localIdentifier, name: title, items: items))
                }
            }
            result.albums.sort(by: SourceScan.byName)
        }
        guard status == PHPhotoLibrary.authorizationStatus(for: .readWrite) else {
            throw SourceReadError.photosPermission
        }
        return result
    }

    private static func walk(
        _ assets: PHFetchResult<PHAsset>, scan: SourceScan,
        progress: @Sendable (Int) -> Void, visit: (PHAsset) -> Void
    ) throws {
        for base in stride(from: 0, to: assets.count, by: 128) {
            try scan.check()
            let end = min(base + 128, assets.count)
            autoreleasepool {
                for index in base..<end { visit(assets.object(at: index)) }
            }
            progress(end)
        }
    }
}
