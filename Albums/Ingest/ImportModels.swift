import Foundation

/// A bounded, immutable description of the original. Neither paths nor the
/// contents of user media are written to the import journal.
struct ImportFile: Sendable {
    let item: MediaItem
    let url: URL
    let bytes: Int64
    let digest: String
    let captured: Date?
    let liveID: String?
    var fileIdentity: String? = nil
    var typeIdentifier: String? = nil
    var name: String { url.lastPathComponent }
}

struct ImportUnit: Identifiable, Sendable {
    let primary: ImportFile
    var pairedVideo: ImportFile? = nil
    var id: String {
        if let video = pairedVideo { return "live-" + primary.digest + "-" + video.digest }
        return (primary.item.isVideo ? "video-" : "photo-") + primary.digest
    }
    var files: [ImportFile] { [primary] + (pairedVideo.map { [$0] } ?? []) }
    var bytes: Int64 { primary.bytes + (pairedVideo?.bytes ?? 0) }
}

struct KnownOriginals: Sendable {
    var matches: Set<String> = []
    var uncertain: Set<String> = []
}
