import AVFoundation
import CoreMedia
import CryptoKit
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Reads one original without caching the original, decoding a full image,
/// changing the asset, or guessing that two similar filenames form a Live Photo.
enum FileInspector {
    enum Failure: Error {
        case unavailable, changed, invalidMedia, metadataTimeout
    }

    private struct Metadata: Sendable {
        let type: String
        let captured: Date?
        let liveID: String?
    }

    private struct Revision: Equatable {
        let size: Int64
        let identity: String
        let modified: Date?
        let type: String?
    }

    private static let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "Albums.OriginalInspection"
        queue.qualityOfService = .utility
        queue.maxConcurrentOperationCount = 2
        return queue
    }()

    static func inspect(_ item: MediaItem) async throws -> ImportFile {
        try Task.checkCancellation()
        guard case .file(let url) = item.origin else { throw Failure.unavailable }
        let scan = SourceScan()
        return try await withTaskCancellationHandler {
            let file: ImportFile = try await withCheckedThrowingContinuation { continuation in
                queue.addOperation {
                    let result = Result {
                        try autoreleasepool {
                            try coordinatedRead(item, url: url, scan: scan)
                        }
                    }
                    continuation.resume(with: result)
                }
            }
            try Task.checkCancellation()
            return file
        } onCancel: {
            scan.cancel()
        }
    }

    /// A last inexpensive check immediately before handing the URL to Photos.
    /// Fresh stat fields also catch replacement with equal length and mtime.
    static func validate(_ file: ImportFile) throws {
        try Task.checkCancellation()
        guard case .file(let url) = file.item.origin, file.url == url else { throw Failure.changed }
        try withExtendedLifetime(file.item.accessLease) {
            let current = try revision(url, item: file.item)
            guard current.size == file.bytes, current.identity == file.fileIdentity else {
                throw Failure.changed
            }
        }
    }

    private static func coordinatedRead(_ item: MediaItem, url: URL, scan: SourceScan) throws -> ImportFile {
        defer { withExtendedLifetime(item.accessLease) {} }
        try scan.check()
        let initial = try revision(url, item: item)
        let coordinator = NSFileCoordinator(filePresenter: nil)
        try scan.coordinateWith(coordinator)
        var error: NSError?
        var result: Result<ImportFile, Error>?
        coordinator.coordinate(readingItemAt: url, options: .withoutChanges, error: &error) { actual in
            result = Result {
                try scan.check()
                guard url.standardizedFileURL == actual.standardizedFileURL,
                      try revision(actual, item: item) == initial else { throw Failure.changed }
                let metadata: Metadata
                if item.isVideo {
                    metadata = try movie(at: actual, type: initial.type, item: item, scan: scan)
                } else {
                    metadata = try photo(at: actual)
                }
                let digest = try fingerprint(actual, revision: initial, scan: scan)
                guard try revision(url, item: item) == initial else { throw Failure.changed }
                return ImportFile(item: item, url: url, bytes: initial.size, digest: digest,
                                  captured: metadata.captured, liveID: metadata.liveID,
                                  fileIdentity: initial.identity, typeIdentifier: metadata.type)
            }
        }
        try scan.check()
        if let error { throw error }
        guard let result else { throw Failure.unavailable }
        return try result.get()
    }

    private static func revision(_ url: URL, item: MediaItem) throws -> Revision {
        guard url.isFileURL else { throw Failure.unavailable }
        var status = stat()
        let code = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return Int32(-1) }
            return Darwin.lstat(path, &status)
        }
        guard code == 0, status.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), status.st_size > 0 else {
            throw Failure.unavailable
        }
        // A URL obtained from the directory enumerator has prefetched resource values.
        // Do not accidentally compare the original cache to itself during revalidation.
        var refreshed = url
        refreshed.removeAllCachedResourceValues()
        let values = try refreshed.resourceValues(forKeys: [
            .isReadableKey, .isAliasFileKey, .contentModificationDateKey,
            .creationDateKey, .contentTypeKey, .ubiquitousItemDownloadingStatusKey
        ])
        guard values.isReadable != false, values.isAliasFile != true,
              values.ubiquitousItemDownloadingStatus != .notDownloaded else { throw Failure.unavailable }
        let date = values.contentModificationDate ?? values.creationDate
        guard item.date == date else { throw Failure.changed }
        if item.id.hasPrefix("file:") {
            // FolderIndex embeds the observed file length after the final colon.
            guard let length = item.id.split(separator: ":").last.flatMap({ Int64($0) }),
                  length == -1 || length == status.st_size else { throw Failure.changed }
        }
        return Revision(size: Int64(status.st_size), identity: identity(status), modified: date,
                        type: values.contentType?.identifier)
    }

    private static func identity(_ status: stat) -> String {
        let changed = status.st_ctimespec
        return "\(status.st_dev):\(status.st_ino):\(changed.tv_sec):\(changed.tv_nsec)"
    }

    private static func fingerprint(_ url: URL, revision: Revision, scan: SourceScan) throws -> String {
        try scan.check()
        let fd = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return Int32(-1) }
            return Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        }
        guard fd >= 0 else { throw Failure.unavailable }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var status = stat()
        guard fstat(fd, &status) == 0, identity(status) == revision.identity else { throw Failure.changed }

        var total: Int64 = 0
        var hash = SHA256()
        while true {
            try scan.check()
            let count = try autoreleasepool { () -> Int in
                guard let bytes = try handle.read(upToCount: 512 * 1024), !bytes.isEmpty else { return 0 }
                hash.update(data: bytes)
                return bytes.count
            }
            if count == 0 { break }
            total += Int64(count)
            guard total <= revision.size else { throw Failure.changed }
        }
        guard total == revision.size, fstat(fd, &status) == 0, identity(status) == revision.identity else {
            throw Failure.changed
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func photo(at url: URL) throws -> Metadata {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options),
              let rawType = CGImageSourceGetType(source),
              let type = UTType(rawType as String), type.conforms(to: .image),
              CGImageSourceGetCount(source) > 0,
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              (info[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0 > 0,
              (info[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0 > 0 else {
            throw Failure.invalidMedia
        }
        let preview: [CFString: Any] = [
            kCGImageSourceThumbnailMaxPixelSize: 32,
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard CGImageSourceCreateThumbnailAtIndex(source, 0, preview as CFDictionary) != nil,
              CGImageSourceGetStatusAtIndex(source, 0) != .statusInvalidData,
              CGImageSourceGetStatusAtIndex(source, 0) != .statusUnexpectedEOF else {
            throw Failure.invalidMedia
        }

        let apple = info[kCGImagePropertyMakerAppleDictionary] as? NSDictionary
        let marker = apple?["17"] ?? apple?[NSNumber(value: 17)]
        let liveID = marker.map { CaptureMetadata.normalizedID($0 as? String) ?? "" }
        let exif = info[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let original = CaptureMetadata.exifDate(exif?[kCGImagePropertyExifDateTimeOriginal] as? String,
                                offset: exif?[kCGImagePropertyExifOffsetTimeOriginal] as? String,
                                fraction: exif?[kCGImagePropertyExifSubsecTimeOriginal] as? String)
        let captured = original ?? CaptureMetadata.exifDate(exif?[kCGImagePropertyExifDateTimeDigitized] as? String,
                                            offset: exif?[kCGImagePropertyExifOffsetTimeDigitized] as? String,
                                            fraction: exif?[kCGImagePropertyExifSubsecTimeDigitized] as? String)
        return Metadata(type: type.identifier, captured: captured, liveID: liveID)
    }

    /// The worker waits (never the main thread or a Swift executor), keeping
    /// the coordinated read open until AVFoundation finishes loading metadata.
    private final class MovieRead: @unchecked Sendable {
        let done = DispatchSemaphore(value: 0)
        var result: Result<Metadata, Error>?
    }

    private static func movie(at url: URL, type: String?, item: MediaItem, scan: SourceScan) throws -> Metadata {
        let box = MovieRead()
        let task = Task.detached(priority: .utility) {
            defer { withExtendedLifetime(item.accessLease) { _ = box.done.signal() } }
            do {
                box.result = .success(try await movieMetadata(at: url, type: type))
            } catch {
                box.result = .failure(error)
            }
        }
        let deadline = DispatchTime.now() + 30
        while box.done.wait(timeout: .now() + .milliseconds(50)) == .timedOut {
            if scan.isCancelled || DispatchTime.now() >= deadline {
                task.cancel()
                try scan.check()
                throw Failure.metadataTimeout
            }
        }
        try scan.check()
        guard let result = box.result else { throw Failure.invalidMedia }
        return try result.get()
    }

    private static func movieMetadata(at url: URL, type: String?) async throws -> Metadata {
        try Task.checkCancellation()
        let asset = AVURLAsset(url: url, options: [
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
        ])
        let (playable, duration, protected) = try await asset.load(.isPlayable, .duration, .hasProtectedContent)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard playable, !protected, duration.seconds.isFinite, duration.seconds > 0,
              !videoTracks.isEmpty else { throw Failure.invalidMedia }

        try Task.checkCancellation()
        var captured: Date?
        if let dateItem = try? await asset.load(.creationDate) {
            captured = try? await dateItem.load(.dateValue)
            if captured == nil, let text = try? await dateItem.load(.stringValue) {
                let formatter = ISO8601DateFormatter()
                captured = formatter.date(from: text)
                if captured == nil {
                    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                    captured = formatter.date(from: text)
                }
            }
        }
        let metadata = try await asset.load(.metadata)
        let ids = metadata.filter { $0.identifier == .quickTimeMetadataContentIdentifier }
        let format = type ?? UTType(filenameExtension: url.pathExtension)?.identifier ?? UTType.movie.identifier
        // nil denotes an ordinary video. An empty string marks a movie for
        // review when it claims a pairing but cannot prove that association.
        var liveID: String?
        if !ids.isEmpty {
            liveID = ""
            if ids.count == 1, let raw = try? await ids[0].load(.stringValue),
               let id = CaptureMetadata.normalizedID(raw), (try? await hasStillImageMarker(asset)) == true {
                liveID = id
            }
        }
        try Task.checkCancellation()
        return Metadata(type: format, captured: captured, liveID: liveID)
    }

    private static func hasStillImageMarker(_ asset: AVAsset) async throws -> Bool {
        let tracks = try await asset.loadTracks(withMediaType: .metadata)
        let marker = "com.apple.quicktime.still-image-time"
        for track in tracks {
            try Task.checkCancellation()
            for description in try await track.load(.formatDescriptions) {
                guard let keys = CMMetadataFormatDescriptionGetIdentifiers(description) as? [String] else { continue }
                if keys.contains("mdta/" + marker) || keys.contains(marker) { return true }
            }
        }
        return false
    }
}
