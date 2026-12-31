import Foundation

/// Newest-first order is shared by all zoom levels. A period only owns offsets,
/// so moving from years to days never copies the archive or re-reads originals.
struct TimelineIndex: Sendable {
    enum Scale: String, CaseIterable, Sendable {
        case years, months, days, all

        var name: String {
            switch self {
            case .years: return L("Years", "Годы")
            case .months: return L("Months", "Месяцы")
            case .days: return L("Days", "Дни")
            case .all: return L("All", "Все")
            }
        }
    }

    struct Period: Identifiable, Sendable {
        let id: String
        let scale: Scale
        let start: Date?
        let title: String
        let range: Range<Int>
        let lead: Int
        let second: Int?
        let third: Int?
    }

    let revision = UUID()
    let all: Album
    let years: [Period]
    let months: [Period]
    let days: [Period]
    private struct Location: Sendable {
        let scale: Scale
        let index: Int
    }
    private let byID: [String: Location]
    private let offsetByID: [String: Int]

    init(items: [MediaItem], calendar: Calendar) {
        let ordered = items.sorted { left, right in
            let a = Self.usable(left.date)
            let b = Self.usable(right.date)
            if a == b { return left.id > right.id }
            guard let a else { return false }
            guard let b else { return true }
            return a > b
        }
        all = Album(SourceAlbum(id: "time/all", name: L("Library", "Медиатека"), items: ordered))
        var offsets = [String: Int]()
        offsets.reserveCapacity(ordered.count)
        for (position, item) in ordered.enumerated() { offsets[item.id] = position }
        offsetByID = offsets
        years = Self.group(ordered, by: .years, calendar: calendar)
        months = Self.group(ordered, by: .months, calendar: calendar)
        days = Self.group(ordered, by: .days, calendar: calendar)
        var lookup = [String: Location]()
        lookup.reserveCapacity(years.count + months.count + days.count)
        for group in [years, months, days] {
            for (position, period) in group.enumerated() {
                lookup[period.id] = Location(scale: period.scale, index: position)
            }
        }
        byID = lookup
    }

    func album(id: String) -> Album? {
        if id == all.id { return all }
        guard let period = period(id: id) else { return nil }
        return Album(SourceAlbum(id: String(period.id.dropFirst("source/".count)),
                                 name: period.title, items: Array(all.items[period.range])), revision: revision)
    }

    func period(id: String?) -> Period? {
        guard let id, let location = byID[id] else { return nil }
        return periods(at: location.scale)[location.index]
    }
    func offset(itemID: String?) -> Int? { itemID.flatMap { offsetByID[$0] } }

    func periods(at scale: Scale) -> [Period] {
        switch scale {
        case .years: return years
        case .months: return months
        case .days: return days
        case .all: return []
        }
    }

    func containing(_ offset: Int, at scale: Scale) -> Period? {
        let groups = periods(at: scale)
        guard let i = Self.index(of: offset, in: groups) else { return nil }
        return groups[i]
    }

    /// Only dates represented by visible items appear in the date chooser.
    func children(of period: Period) -> ArraySlice<Period> {
        let groups: [Period]
        switch period.scale {
        case .years: groups = months
        case .months: groups = days
        default: return []
        }
        guard period.start != nil, let own = self.period(id: period.id), own.range == period.range,
              let first = Self.index(of: period.range.lowerBound, in: groups),
              let last = Self.index(of: period.range.upperBound - 1, in: groups) else { return [] }
        return groups[first...last]
    }

    private static func index(of offset: Int, in groups: [Period]) -> Int? {
        var lower = 0
        var upper = groups.count
        while lower < upper {
            let mid = lower + (upper - lower) / 2
            if groups[mid].range.upperBound <= offset { lower = mid + 1 }
            else { upper = mid }
        }
        return lower < groups.count && groups[lower].range.contains(offset) ? lower : nil
    }

    private static func usable(_ date: Date?) -> Date? {
        guard let date, date.timeIntervalSinceReferenceDate.isFinite,
              date >= .distantPast, date <= .distantFuture else { return nil }
        return date
    }

    private static func group(_ ordered: [MediaItem], by scale: Scale, calendar: Calendar) -> [Period] {
        let component: Calendar.Component
        let template: String
        switch scale {
        case .years: component = .year; template = "y"
        case .months: component = .month; template = "yMMMM"
        case .days: component = .day; template = "yMMMMd"
        case .all: return []
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: L("en", "ru"))
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.setLocalizedDateFormatFromTemplate(template)

        var result = [Period]()
        var lower = 0
        while lower < ordered.count {
            if Task.isCancelled { return [] }
            let date = usable(ordered[lower].date)
            let start = date.flatMap { calendar.dateInterval(of: component, for: $0)?.start }
            var upper = lower + 1
            // Use real calendar boundaries, including DST shifts and skipped days.
            if let start {
                while upper < ordered.count, let next = usable(ordered[upper].date), next >= start {
                    upper += 1
                }
            } else if let date {
                while upper < ordered.count, ordered[upper].date == date { upper += 1 }
            } else { upper = ordered.count }

            let identifier = start.map { String($0.timeIntervalSinceReferenceDate.bitPattern, radix: 16) }
                ?? date.map { "date-" + String($0.timeIntervalSinceReferenceDate.bitPattern, radix: 16) }
                ?? "undated"
            let title: String
            if let date {
                let text = formatter.string(from: date)
                title = text.prefix(1).uppercased() + String(text.dropFirst())
            } else { title = L("Undated", "Без даты") }

            let range = lower..<upper
            let lead = bestCover(in: range, ordered: ordered)
            let companions = extraCovers(in: range, except: lead)
            let period = Period(id: "source/time/" + scale.rawValue + "/" + identifier, scale: scale,
                                start: start ?? date, title: title, range: range, lead: lead,
                                second: companions.0, third: companions.1)
            result.append(period)
            lower = upper
        }
        return result
    }

    // Existing Photos signals can improve the cover without inspecting content.
    // The visual lead never changes chronological order inside the album.
    private static func bestCover(in range: Range<Int>, ordered: [MediaItem]) -> Int {
        var best = range.lowerBound
        var score = Int.min
        for offset in range {
            let item = ordered[offset]
            var value = item.isFavorite ? 8 : 0
            if item.isPortrait { value += 2 }
            if !item.isVideo { value += 1 }
            if item.isScreenshot || item.isScreenRecording { value -= 4 }
            if value > score { score = value; best = offset }
        }
        return best
    }

    private static func extraCovers(in range: Range<Int>, except lead: Int) -> (Int?, Int?) {
        guard range.count > 1 else { return (nil, nil) }
        let a = range.lowerBound
        let b = range.upperBound - 1
        if range.count == 2 { return (lead == a ? b : a, nil) }
        let middle = a + range.count / 2
        if lead == a { return (middle, b) }
        if lead == b { return (a, middle) }
        return (a, b)
    }
}
