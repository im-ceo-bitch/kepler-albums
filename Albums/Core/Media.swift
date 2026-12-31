import Foundation
#if canImport(Photos)
import Photos
#endif

enum MediaOrigin {
    #if canImport(Photos)
    case photos(PHAsset)
    #endif
    case file(URL)
}

struct MediaItem: Identifiable, Hashable, @unchecked Sendable {
    let id: String
    let origin: MediaOrigin
    let date: Date?
    let isVideo: Bool
    var duration: TimeInterval? = nil
    var isFavorite = false
    var isScreenshot = false
    var isScreenRecording = false
    var isLivePhoto = false
    var isPortrait = false
    // Strong reference to the access scope for a file, including during async requests.
    var accessLease: AnyObject? = nil

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

struct SourceAlbum: Identifiable, Sendable {
    let id: String
    let name: String
    let items: [MediaItem]
}

struct SourceSnapshot: Sendable {
    var items: [MediaItem] = []
    var albums: [SourceAlbum] = []
    var skippedFiles: Int = 0
    var readErrors: Int = 0
}
