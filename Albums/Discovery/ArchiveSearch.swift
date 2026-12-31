import Foundation

/// A snapshot of the selected source. All search material is ephemeral.
/// A file's last path component is searchable. PhotoKit identifiers and
/// paths outside the displayed album names are never used as search terms.
struct ArchiveSearch: Sendable {
    struct Matches: Sendable {
        let media: Album?
        let albums: [Album]
        var isEmpty: Bool { media == nil && albums.isEmpty }
    }

    struct Shortcut: Identifiable, Sendable {
        let text: String
        let symbol: String
        var id: String { text }
    }

    let id = UUID()
    let suggestions: [Shortcut]
    let yearCovers: [String: MediaItem]
    let albums: [Album]
    let count: Int
    let hasFiles: Bool

    private struct Row: Sendable {
        let item: MediaItem
        let name: String
        let day: Day?
        var memberships = [Int]()
    }

    private struct Day: Sendable {
        let year: Int
        let month: Int
        let day: Int

        init(_ year: Int = 0, _ month: Int = 0, _ day: Int = 0) {
            self.year = year
            self.month = month
            self.day = day
        }

        init?(_ date: Date, calendar: Calendar) {
            guard date.timeIntervalSinceReferenceDate.isFinite,
                  date >= .distantPast, date <= .distantFuture else { return nil }
            let parts = calendar.dateComponents([.year, .month, .day], from: date)
            guard let year = parts.year, let month = parts.month, let day = parts.day else { return nil }
            self.init(year, month, day)
        }

        /// Zero is a wildcard in a filter, never a value parsed from a date.
        func matches(_ candidate: Day?) -> Bool {
            guard let candidate else { return false }
            return (year == 0 || year == candidate.year)
                && (month == 0 || month == candidate.month)
                && (day == 0 || day == candidate.day)
        }
    }

    private let rows: [Row]
    private let titles: [String]
    private let years: Set<Int>
    private let today: Day?
    private let yesterday: Day?

    init(items: [MediaItem], albums: [Album], now: Date, calendar: Calendar) {
        let today = Day(now, calendar: calendar)
        let yesterday = calendar.date(byAdding: .day, value: -1, to: now).flatMap { Day($0, calendar: calendar) }
        self.today = today
        self.yesterday = yesterday
        var rows = [Row]()
        var positions = [String: Int]()
        var types = Set<CollectionKind>()
        var years = Set<Int>()
        var covers = [Int: MediaItem]()
        var hasToday = false
        var hasYesterday = false
        var files = false
        var hasUndated = false
        rows.reserveCapacity(items.count)
        positions.reserveCapacity(items.count)
        for (i, item) in items.enumerated() {
            if i.isMultiple(of: 128), Task.isCancelled { break }
            guard positions[item.id] == nil else { continue }
            positions[item.id] = rows.count
            let day = item.date.flatMap { Day($0, calendar: calendar) }
            if let day {
                if years.insert(day.year).inserted {
                    covers[day.year] = item
                } else if let previous = covers[day.year], !item.isScreenshot && !item.isVideo,
                          previous.isScreenshot || previous.isVideo {
                    covers[day.year] = item
                }
                if today?.matches(day) == true { hasToday = true }
                if yesterday?.matches(day) == true { hasYesterday = true }
            } else { hasUndated = true }
            var name = ""
            if case .file(let url) = item.origin {
                name = Self.fold(url.lastPathComponent)
                files = true
            }
            rows.append(Row(item: item, name: name, day: day))
            types.insert(item.isVideo ? .videos : .photos)
            if item.isFavorite { types.insert(.favorites) }
            if item.isLivePhoto { types.insert(.live) }
            if item.isScreenshot { types.insert(.screenshots) }
            if item.isScreenRecording { types.insert(.recordings) }
            if item.isPortrait { types.insert(.portraits) }
        }
        // Re-project named albums onto this exact visibility snapshot. A stale
        // membership must never reveal a revoked item, even as an album cover.
        var visible = [Album]()
        let prefix = "source/"
        var seen = Set<String>()
        for album in albums where album.kind == nil && seen.insert(album.id).inserted {
            if Task.isCancelled { break }
            guard album.id.hasPrefix(prefix) else { continue }
            var members = [MediaItem]()
            for item in album.items {
                guard let i = positions[item.id], rows[i].memberships.last != visible.count else { continue }
                rows[i].memberships.append(visible.count)
                members.append(rows[i].item)
            }
            guard !members.isEmpty else { continue }
            visible.append(Album(SourceAlbum(id: String(album.id.dropFirst(prefix.count)),
                                             name: album.title, items: members)))
        }
        self.years = years
        yearCovers = Dictionary(uniqueKeysWithValues: covers.map { (String($0.key), $0.value) })
        self.rows = rows
        self.albums = visible
        titles = visible.map { Self.fold($0.title) }
        count = rows.count
        hasFiles = files

        var choices = [Shortcut]()
        if hasToday { choices.append(Shortcut(text: L("Today", "Сегодня"), symbol: "calendar")) }
        if hasYesterday { choices.append(Shortcut(text: L("Yesterday", "Вчера"), symbol: "calendar")) }
        let order: [CollectionKind] = [.favorites, .videos, .screenshots, .live, .portraits, .recordings, .photos]
        for kind in order where types.contains(kind) {
            choices.append(Shortcut(text: kind.name, symbol: kind.symbol))
        }
        if hasUndated { choices.append(Shortcut(text: L("Undated", "Без даты"), symbol: "calendar")) }
        choices += years.sorted(by: >).map { Shortcut(text: String($0), symbol: "calendar") }
        suggestions = choices
    }

    /// Called from a cancellable task outside the main actor. Media always keep
    /// the source order, even if a file is in several matching albums.
    func search(_ query: String) async throws -> Matches {
        try Task.checkCancellation()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let terms = Self.fold(trimmed).split { $0.isWhitespace || $0 == "," }.map(String.init)
        // Repeated terms should have no effect on an intersection. A long paste
        // must not allocate a titles-by-terms matrix or block cancellation.
        var distinct = Set<String>()
        let tokens = terms.filter { distinct.insert($0).inserted }
        guard !tokens.isEmpty else { return Matches(media: nil, albums: []) }
        var found = [Album]()
        for (i, title) in titles.enumerated() {
            if i.isMultiple(of: 64) { try Task.checkCancellation() }
            if tokens.allSatisfy({ title.contains($0) }) { found.append(albums[i]) }
        }
        let hasMonth = tokens.contains { Self.months[$0] != nil }
        var filters = [Filter]()
        let undated = zip(terms, terms.dropFirst()).contains { $0 == "без" && $1 == "даты" }
        for word in tokens {
            try Task.checkCancellation()
            if word == "undated" || (undated && (word == "без" || word == "даты")) {
                filters.append(.undated)
            } else if let date = dateFilter(word, hasMonth: hasMonth) {
                filters.append(.date(date))
            } else if let kind = Self.kinds[word] {
                filters.append(.kind(kind))
            } else if word == "screen" || word == "экрана" || word == "экран" {
                filters.append(.screen)
            } else {
                var matching = Set<Int>()
                for (i, title) in titles.enumerated() {
                    if i.isMultiple(of: 128) { try Task.checkCancellation() }
                    if title.contains(word) { matching.insert(i) }
                }
                if matching.isEmpty && !hasFiles {
                    return Matches(media: nil, albums: found)
                }
                filters.append(.text(word, matching))
            }
        }
        var media = [MediaItem]()
        for (i, row) in rows.enumerated() {
            if i.isMultiple(of: 128) { try Task.checkCancellation() }
            if filters.allSatisfy({ $0.accepts(row) }) { media.append(row.item) }
        }
        try Task.checkCancellation()
        let collection = media.isEmpty ? nil : Album(SourceAlbum(
            id: "search/" + UUID().uuidString, name: trimmed, items: media))
        return Matches(media: collection, albums: found)
    }

    private enum Filter {
        case date(Day)
        case undated
        case kind(CollectionKind)
        case screen
        case text(String, Set<Int>)

        func accepts(_ row: Row) -> Bool {
            switch self {
            case .date(let date): return date.matches(row.day)
            case .undated: return row.day == nil
            case .screen: return row.item.isScreenshot || row.item.isScreenRecording
            case .text(let word, let albums):
                return row.memberships.contains(where: albums.contains) || row.name.contains(word)
            case .kind(let kind):
                switch kind {
                case .all: return true
                case .favorites: return row.item.isFavorite
                case .videos: return row.item.isVideo
                case .photos: return !row.item.isVideo
                case .screenshots: return row.item.isScreenshot
                case .recordings: return row.item.isScreenRecording
                case .live: return row.item.isLivePhoto
                case .portraits: return row.item.isPortrait
                }
            }
        }
    }

    private static func fold(_ source: String) -> String {
        source.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive],
                       locale: Locale(identifier: "en_US_POSIX"))
    }

    // Exact tokens distinguish a four-digit year from the year inside a filename.
    // Numbers with zero-valued components must never match a whole month by accident.
    private func dateFilter(_ word: String, hasMonth: Bool) -> Day? {
        if word == "today" || word == "сегодня" { return today }
        if word == "yesterday" || word == "вчера" { return yesterday }
        if let month = Self.months[word] { return Day(0, month) }
        guard word.first?.isNumber == true else { return nil }
        let parts = word.split(omittingEmptySubsequences: false) { ".-/".contains($0) }
        guard parts.count <= 3, parts.allSatisfy({ !$0.isEmpty && $0.count <= 4 && $0.allSatisfy(\.isNumber) })
        else { return nil }
        let values = parts.compactMap { Int($0) }
        guard values.count == parts.count, values.allSatisfy({ $0 > 0 }) else { return nil }
        if parts.count == 1 {
            // Prefer real years from this source. A bare camera sequence like
            // 5799 can still locate IMG_5799 in a library without that year.
            if word == String(values[0]), years.contains(values[0]) || (hasMonth && word.count == 4) {
                return Day(values[0])
            }
            if hasMonth && word.count <= 2 { return Day(0, 0, values[0]) }
        } else if parts.count == 2 {
            if parts[0].count == 4 { return Day(values[0], values[1]) }
            if parts[1].count == 4 { return Day(values[1], values[0]) }
        } else if parts[0].count == 4 {
            return Day(values[0], values[1], values[2])
        } else if parts[2].count == 4 {
            return Day(values[2], values[1], values[0])
        }
        return nil
    }

    private static let months: [String: Int] = {
        let labels = [
            "january jan январь января янв", "february feb февраль февраля фев",
            "march mar март марта мар", "april apr апрель апреля апр",
            "may май мая", "june jun июнь июня июн", "july jul июль июля июл",
            "august aug август августа авг", "september sep sept сентябрь сентября сен сент",
            "october oct октябрь октября окт", "november nov ноябрь ноября ноя",
            "december dec декабрь декабря дек"
        ]
        var result = [String: Int]()
        for (i, names) in labels.enumerated() {
            for name in names.split(separator: " ") { result[fold(String(name))] = i + 1 }
        }
        return result
    }()

    private static let kinds: [String: CollectionKind] = {
        let names: [(CollectionKind, String)] = [
            (.favorites, "favorites favorite favourites favourite избранное избранные"),
            (.photos, "photo photos фото фотографии фотография"),
            (.videos, "video videos видео ролик ролики"),
            (.screenshots, "screenshot screenshots скриншот скриншоты скрин скрины снимок снимки"),
            (.recordings, "recording recordings screenrecording screenrecordings запись записи"),
            (.live, "live livephoto livephotos живые"),
            (.portraits, "portrait portraits портрет портреты")
        ]
        var result = [String: CollectionKind]()
        for (kind, labels) in names {
            for name in labels.split(separator: " ") { result[fold(String(name))] = kind }
        }
        return result
    }()
}
