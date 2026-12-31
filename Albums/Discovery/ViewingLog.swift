import Foundation

/// One timestamp per opaque 256-bit key. Neither file locations nor PhotoKit
/// identifiers belong in this property list. Never derive dates for unseen items.
struct ViewingLog: Codable, Equatable, Sendable {
    private var entries: [Data: Date] = [:]
    var count: Int { entries.count }
    static let maxEntries = 50_000

    mutating func record(_ key: Data, at date: Date) {
        guard key.count == 32, date.timeIntervalSinceReferenceDate.isFinite else { return }
        entries[key] = date
        if entries.count > Self.maxEntries {
            let oldest = entries.sorted { $0.value < $1.value }.prefix(Self.maxEntries / 10)
            for entry in oldest { entries.removeValue(forKey: entry.key) }
        }
    }

    func date(for key: Data, asOf now: Date) -> Date? {
        guard key.count == 32, let value = entries[key], value <= now else { return nil }
        return value
    }

    func visibleDates(_ items: [MediaItem], at now: Date, key: (String) -> Data) throws -> [String: Date] {
        guard !entries.isEmpty else { return [:] }
        var visible = [String: Date]()
        for (offset, item) in items.enumerated() {
            if offset.isMultiple(of: 64) { try Task.checkCancellation() }
            if let date = date(for: key(item.id), asOf: now) { visible[item.id] = date }
        }
        return visible
    }
}
