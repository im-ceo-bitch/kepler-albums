import Foundation
import UniformTypeIdentifiers
import ImageIO

/// Retained by every file item, including items still shown by a viewer or being
/// decoded after a source switch. One balanced scope per selected directory.
private final class FolderLease {
    let root: URL

    init(_ root: URL) throws {
        guard root.isFileURL, root.startAccessingSecurityScopedResource() else {
            throw SourceReadError.folderPermission
        }
        self.root = root
    }

    deinit { root.stopAccessingSecurityScopedResource() }
}

enum FolderIndex {
    static func open(
        url: URL?, bookmark: Data?, scan: SourceScan,
        progress: @escaping @Sendable (Int) -> Void
    ) throws -> FolderResult {
        let root: URL
        var stale = false
        if let url {
            root = url
        } else if let bookmark {
            root = try URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
        } else {
            throw SourceReadError.folderPermission
        }
        try scan.check()
        let lease = try FolderLease(root)
        let coordinator = NSFileCoordinator(filePresenter: nil)
        try scan.coordinateWith(coordinator)
        var error: NSError?
        var result: Result<SourceSnapshot, Error>?
        coordinator.coordinate(readingItemAt: root, options: .immediatelyAvailableMetadataOnly, error: &error) { directory in
            result = Result { try read(root: directory, lease: lease, scan: scan, progress: progress) }
        }
        try scan.check()
        if let error { throw error }
        guard let result else { throw SourceReadError.unreadableFolder }
        let snapshot = try result.get()
        let saved: Data?
        if url != nil || stale {
            saved = try? lease.root.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
        } else {
            saved = bookmark
        }
        return FolderResult(snapshot: snapshot, name: root.lastPathComponent,
                            scope: "folder:" + root.standardizedFileURL.path, bookmark: saved)
    }

    private static let keys: Set<URLResourceKey> = [
        .isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .isAliasFileKey,
        .isReadableKey, .contentTypeKey, .creationDateKey, .contentModificationDateKey,
        .fileSizeKey, .ubiquitousItemDownloadingStatusKey
    ]

    /// This lower-level reader is also exercised with local sandbox fixtures.
    /// Only metadata is read. Dates in Files are file dates, not assumed capture dates.
    static func read(
        root: URL, lease: AnyObject, scan: SourceScan,
        progress: @Sendable (Int) -> Void
    ) throws -> SourceSnapshot {
        try scan.check()
        let directory = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isReadableKey])
        guard directory.isDirectory == true, directory.isSymbolicLink != true, directory.isReadable != false else {
            throw SourceReadError.unreadableFolder
        }
        var enumerationErrors = 0
        let rootPath = root.standardizedFileURL.path
        guard let cursor = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles, .skipsPackageDescendants],
            errorHandler: { _, _ in
                enumerationErrors += 1
                return !scan.isCancelled
            }
        ) else { throw SourceReadError.unreadableFolder }

        var snapshot = SourceSnapshot()
        var visited = 0
        var folders = [String: [MediaItem]]()
        let rootPrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        while true {
            try scan.check()
            let hasNext = autoreleasepool { () -> Bool in
                guard let file = cursor.nextObject() as? URL else { return false }
                do {
                    let info = try file.resourceValues(forKeys: keys)
                    if info.isDirectory == true && info.isSymbolicLink != true { return true }
                    visited += 1
                    if visited.isMultiple(of: 128) { progress(visited) }
                    guard info.isRegularFile == true, info.isSymbolicLink != true, info.isAliasFile != true else {
                        snapshot.skippedFiles += 1
                        return true
                    }
                    let path = file.standardizedFileURL.path
                    guard path.hasPrefix(rootPrefix), info.isReadable != false,
                          info.ubiquitousItemDownloadingStatus != .notDownloaded, info.fileSize != 0 else {
                        snapshot.readErrors += 1
                        return true
                    }
                    guard let type = info.contentType ?? UTType(filenameExtension: file.pathExtension),
                          let video = isVideo(type) else {
                        snapshot.skippedFiles += 1
                        return true
                    }
                    let date = info.contentModificationDate ?? info.creationDate
                    let version = "\(date?.timeIntervalSinceReferenceDate ?? 0):\(info.fileSize ?? -1)"
                    let item = MediaItem(id: "file:\(file.absoluteString)#\(version)", origin: .file(file),
                                         date: date, isVideo: video, accessLease: lease)
                    snapshot.items.append(item)
                    // Distinct similarly named folders stay distinct even when nested.
                    let relativePath = path.dropFirst(rootPrefix.count)
                    if let slash = relativePath.lastIndex(of: "/") {
                        folders[String(relativePath[..<slash]), default: []].append(item)
                    }
                } catch {
                    snapshot.readErrors += 1
                }
                return true
            }
            if !hasNext { break }
        }

        try scan.check()
        snapshot.readErrors += enumerationErrors
        if visited == 0 && snapshot.readErrors > 0 { throw SourceReadError.unreadableFolder }
        if visited == 0 || !visited.isMultiple(of: 128) { progress(visited) }
        snapshot.items.sort(by: SourceScan.newestFirst)
        for (relative, items) in folders {
            try scan.check()
            snapshot.albums.append(SourceAlbum(id: "directory:\(root.absoluteString)#\(relative)",
                                               name: relative, items: items.sorted(by: SourceScan.newestFirst)))
        }
        snapshot.albums.sort(by: SourceScan.byName)
        return snapshot
    }

    private static let imageTypes = Set(CGImageSourceCopyTypeIdentifiers() as? [String] ?? [])

    /// Reject sidecars and unsupported image UTIs without opening the originals.
    private static func isVideo(_ type: UTType) -> Bool? {
        if type.conforms(to: .movie) || type.conforms(to: .video) { return true }
        guard type.conforms(to: .image) else { return nil }
        if imageTypes.isEmpty || imageTypes.contains(type.identifier) || type.conforms(to: .rawImage) {
            return false
        }
        return nil
    }
}
