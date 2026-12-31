import Foundation

/// Rebuilt from the current authorized source. No names, image contents or
/// previous source's media are consulted when reconstructing a memory.
struct MemoryIndex: Sendable {
    struct Details: Sendable {
        let subtitle: String
        let covers: [MediaItem]
    }

    let albums: [Album]
    let details: [String: Details]
    let today: String
    let usesFileDates: Bool

    private struct Day: Hashable {
        let year, month, day: Int
        init?(_ date: Date, in calendar: Calendar) {
            guard date.timeIntervalSinceReferenceDate.isFinite else { return nil }
            let parts = calendar.dateComponents([.era, .year, .month, .day], from: date)
            guard parts.era == 1, let year = parts.year, let month = parts.month,
                  let day = parts.day else { return nil }
            self.year = year
            self.month = month
            self.day = day
        }
    }

    init(items: [MediaItem], viewed: [String: Date], now: Date, calendar: Calendar) {
        // Use a civil calendar for anniversaries but the user's local day boundary.
        var civil = Calendar(identifier: .gregorian)
        civil.timeZone = calendar.timeZone
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: L("en_US", "ru_RU"))
        formatter.calendar = civil
        formatter.timeZone = civil.timeZone
        formatter.setLocalizedDateFormatFromTemplate("MMMMd")
        usesFileDates = items.contains { if case .file = $0.origin { return true }; return false }
        guard let current = Day(now, in: civil) else {
            today = ""
            albums = []
            details = [:]
            return
        }
        today = formatter.string(from: now)
        let dayStart = civil.startOfDay(for: now)
        let unseenBefore = civil.date(byAdding: .day, value: -90, to: now)
        let months: [String] = formatter.standaloneMonthSymbols
        var recorded = Set<String>()
        var days = [Int: Day]()
        var ordered = [Int]()
        ordered.reserveCapacity(items.count)
        for (i, item) in items.enumerated() {
            if i.isMultiple(of: 256) && Task.isCancelled { break }
            guard let date = item.date, date < dayStart,
                  item.isFavorite || (!item.isScreenshot && !item.isScreenRecording),
                  recorded.insert(item.id).inserted,
                  let dateKey = Day(date, in: civil) else { continue }
            days[i] = dateKey
            ordered.append(i)
        }
        ordered.sort {
            let a = items[$0], b = items[$1]
            if a.date == b.date { return a.id > b.id }
            return (a.date ?? .distantPast) > (b.date ?? .distantPast)
        }

        var anniversary = [Int]()
        var rediscover = [Int]()
        var favorites = [Int]()
        var years = [Int: [Int]]()
        var monthsInPast = [Int: [Int]]()
        for i in ordered {
            guard let day = days[i] else { continue }
            years[day.year, default: []].append(i)
            if day.year < current.year, day.month == current.month {
                monthsInPast[day.year, default: []].append(i)
                // Feb 29 remains in February highlights during common years,
                // never mislabelled as an anniversary on Feb 28 or March 1.
                if day.day == current.day { anniversary.append(i) }
            }
            if items[i].isFavorite { favorites.append(i) }
            if let viewedAt = viewed[items[i].id], let unseenBefore,
               viewedAt.timeIntervalSinceReferenceDate.isFinite, viewedAt <= unseenBefore {
                rediscover.append(i)
            }
        }

        // The grid always opens newest-first, independent of cover selection.
        // Use representative stills before video frames and avoid repeating art
        // across neighboring collections when several candidates are available.
        var output = [Album]()
        var descriptions = [String: Details]()
        var seen = Set<[Int]>()
        var usedArt = Set<Int>()
        func weight(_ i: Int) -> Int {
            let item = items[i]
            return (item.isFavorite ? 8 : 0) + (item.isVideo ? 0 : 4) +
                (item.isPortrait ? 2 : 0) + (item.isLivePhoto ? 1 : 0)
        }
        func append(_ key: String, _ title: String, _ caption: String, _ members: [Int]) {
            guard !members.isEmpty, seen.insert(members).inserted else { return }
            let album = Album(SourceAlbum(id: "memory/" + key, name: title, items: members.map { items[$0] }))
            let cover = members.max { a, b in
                let usedA = usedArt.contains(a), usedB = usedArt.contains(b)
                if usedA != usedB { return usedA }
                return weight(a) < weight(b)
            }
            var art = [MediaItem]()
            if let cover {
                usedArt.insert(cover)
                art.append(items[cover])
            }
            // Only displayed cards request pixels. Keep bounded alternatives in
            // case the preferred thumbnail is unavailable without a download.
            for i in [members.first, members[members.count / 2], members.last].compactMap({ $0 })
                where !art.contains(items[i]) {
                art.append(items[i])
            }
            output.append(album)
            descriptions[album.id] = Details(subtitle: caption, covers: art)
        }

        func span(_ members: [Int]) -> String {
            guard let first = members.first, let last = members.last,
                  let oldest = days[last]?.year, let newest = days[first]?.year else { return "" }
            return oldest == newest ? String(oldest) : "\(oldest)–\(newest)"
        }

        append("day/\(current.month)/\(current.day)", L("On this day", "В этот день"), span(anniversary), anniversary)
        append("rediscover", L("Worth revisiting", "Давно не открывали"),
               L("Last opened here 90+ days ago", "Здесь не смотрели 90 дней или дольше"), rediscover)
        append("favorites", L("Favorite moments", "Любимые моменты"), span(favorites), favorites)
        for year in years.keys.sorted(by: >) {
            if Task.isCancelled { break }
            guard let group = years[year] else { continue }
            if let month = monthsInPast[year], months.indices.contains(current.month - 1) {
                let title = months[current.month - 1].capitalized(with: formatter.locale) + " " + String(year)
                append("month/\(year)/\(current.month)", title, Self.yearsAgo(current.year - year), month)
                if month.count == group.count { continue }
            }

            // Pick up to one item per day across the year, avoiding a burst on
            // one date crowding out the rest. A single-date copy remains intact.
            var daily = [Int]()
            for i in group {
                if let previous = daily.last, days[previous] == days[i] {
                    if weight(i) > weight(previous) { daily[daily.count - 1] = i }
                } else { daily.append(i) }
            }
            let selection: [Int]
            if daily.count > 24 {
                selection = (0..<24).map { daily[$0 * (daily.count - 1) / 23] }
            } else if daily.count == 1 || group.count <= 24 {
                selection = group
            } else { selection = daily }
            let title = L("Moments from \(year)", "Моменты \(year) года")
            let caption = year == current.year ? L("This year", "В этом году") : ""
            append("year/\(year)", title, caption, selection)
        }
        albums = output
        details = descriptions
    }

    private static func yearsAgo(_ years: Int) -> String {
        if years == 1 { return L("A year ago", "Год назад") }
        let suffix: String
        switch (years % 100, years % 10) {
        case (11...14, _): suffix = "лет"
        case (_, 1): suffix = "год"
        case (_, 2...4): suffix = "года"
        default: suffix = "лет"
        }
        return L("\(years) years ago", "\(years) \(suffix) назад")
    }
}
