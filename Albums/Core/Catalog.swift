import Foundation

/// The interface ships in Russian and English in this milestone. Localized
/// Home Screen labels have their own independent, larger coverage matrix.
private let inRussian = Bundle.main.preferredLocalizations.first?
    .split(separator: "-").first == "ru"

func L(_ english: String, _ russian: String) -> String {
    inRussian ? russian : english
}

enum CollectionKind: String, CaseIterable, Sendable {
    case all, favorites, photos, videos, screenshots, recordings, live, portraits
    var name: String {
        switch self {
        case .all: return L("All items", "Все объекты")
        case .favorites: return L("Favorites", "Избранное")
        case .photos: return L("Photos", "Фотографии")
        case .videos: return L("Videos", "Видео")
        case .screenshots: return L("Screenshots", "Снимки экрана")
        case .recordings: return L("Screen Recordings", "Записи экрана")
        case .live: return "Live Photos"
        case .portraits: return L("Portraits", "Портреты")
        }
    }
    var symbol: String {
        switch self {
        case .all: return "square.stack.fill"
        case .favorites: return "heart.fill"
        case .photos: return "photo.fill"
        case .videos: return "video.fill"
        case .screenshots: return "camera.viewfinder"
        case .recordings: return "record.circle"
        case .live: return "livephoto"
        case .portraits: return "person.crop.rectangle"
        }
    }
}

struct Album: Identifiable, Sendable {
    let id: String
    let title: String
    let kind: CollectionKind?
    let items: [MediaItem]

    init(_ kind: CollectionKind, _ items: [MediaItem]) {
        self.id = "automatic/" + kind.rawValue
        self.kind = kind
        self.title = kind.name
        self.items = items
    }

    init(_ source: SourceAlbum) {
        id = "source/" + source.id
        title = source.name
        kind = nil
        items = source.items
    }

    func matches(_ query: String) -> Bool {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty || title.range(
            of: text, options: [.caseInsensitive, .diacriticInsensitive],
            locale: .autoupdatingCurrent
        ) != nil
    }
}

struct Catalog: Sendable {
    let automatic: [Album]
    let named: [Album]
    let skippedFiles: Int
    let readErrors: Int
    var total: Int { automatic.first?.items.count ?? 0 }

    // Materialize membership once. Albums may overlap; "All" is never the sum of counts.
    init(_ source: SourceSnapshot) {
        var groups: [CollectionKind: [MediaItem]] = [:]
        groups[.all] = source.items
        for item in source.items {
            groups[item.isVideo ? .videos : .photos, default: []].append(item)
            if item.isFavorite { groups[.favorites, default: []].append(item) }
            if item.isScreenshot { groups[.screenshots, default: []].append(item) }
            if item.isScreenRecording { groups[.recordings, default: []].append(item) }
            if item.isLivePhoto { groups[.live, default: []].append(item) }
            if item.isPortrait { groups[.portraits, default: []].append(item) }
        }
        automatic = CollectionKind.allCases.compactMap { kind in
            guard let members = groups[kind], !members.isEmpty else { return nil }
            if (kind == .photos || kind == .videos), members.count == source.items.count { return nil }
            return Album(kind, members)
        }
        var unique = Set<String>()
        named = source.albums.filter {
            !$0.items.isEmpty && unique.insert($0.id).inserted
        }.map(Album.init).sorted { lhs, rhs in
            let result = lhs.title.localizedStandardCompare(rhs.title)
            return result == .orderedSame ? lhs.id < rhs.id : result == .orderedAscending
        }
        skippedFiles = source.skippedFiles
        readErrors = source.readErrors
    }

    func album(id: String) -> Album? {
        automatic.first { $0.id == id } ?? named.first { $0.id == id }
    }
}

/// Keep the row under the user's fingers across a column or orientation change.
enum GridMath {
    static let densities = [2, 3, 5, 9]
    static func columns(_ current: Int, larger: Bool) -> Int {
        let origin = densities.firstIndex(of: current) ?? 1
        return densities[min(max(0, origin + (larger ? -1 : 1)), densities.count - 1)]
    }

    static func anchorOffset(index: Int, columns: Int, stride: Double, fraction: Double,
                             screenY: Double, minimum: Double, maximum: Double) -> Double {
        let row = max(0, index) / max(1, columns)
        let y = (Double(row) + min(max(0, fraction), 1)) * stride - screenY
        return max(minimum, min(maximum, y))
    }
}
