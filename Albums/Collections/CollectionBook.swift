import Foundation

/// Only user-entered titles, generated UUIDs and opaque membership digests are persisted.
/// Source names, paths, PhotoKit identifiers and actual image data stay outside the book.
struct CollectionBook: Codable, Sendable, Equatable {
    struct Entry: Codable, Sendable, Equatable {
        let uuid: UUID
        var title: String
        var members: Set<Data>

        var sourceID: String { "personal/" + uuid.uuidString }
        var albumID: String { "source/" + sourceID }
    }

    enum Change: Sendable {
        case create(String)
        case rename(String, String)
        case delete(String)
        case add(String)
        case remove(String)
    }

    enum Problem: Error, Equatable {
        case invalidName, duplicate, missing, unsupported, badMembership, outdated
    }

    private(set) var version = 1
    private(set) var entries: [Entry] = []

    static func clean(_ name: String) -> String {
        name.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            .precomposedStringWithCanonicalMapping
    }

    static func folded(_ name: String) -> String {
        clean(name).folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    func check() throws {
        guard version == 1 else { throw Problem.unsupported }
        guard Set(entries.map(\.uuid)).count == entries.count else { throw Problem.duplicate }
        for entry in entries {
            _ = try validated(entry.title, except: entry.albumID)
            try Self.verify(entry.members)
        }
    }

    private static func verify(_ hashes: Set<Data>) throws {
        guard hashes.allSatisfy({ $0.count == 32 }) else { throw Problem.badMembership }
    }

    func validated(_ name: String, except current: String? = nil) throws -> String {
        let name = Self.clean(name)
        guard !name.isEmpty, name.count <= 64, name.utf8.count <= 1024,
              !name.contains("/"), !name.contains("\\"),
              name.unicodeScalars.allSatisfy({ $0.properties.generalCategory != .control }) else {
            throw Problem.invalidName
        }
        let key = Self.folded(name)
        guard !entries.contains(where: { $0.albumID != current && Self.folded($0.title) == key }) else {
            throw Problem.duplicate
        }
        return name
    }

    private func index(_ id: String) throws -> Int {
        guard let i = entries.firstIndex(where: { $0.albumID == id }) else { throw Problem.missing }
        return i
    }

    mutating func apply(_ change: Change, members: Set<Data> = []) throws {
        try Self.verify(members)
        switch change {
        case .create(let name):
            let entry = Entry(uuid: UUID(), title: try validated(name), members: members)
            entries.append(entry)
        case .rename(let id, let name):
            let i = try index(id)
            let title = try validated(name, except: id)
            entries[i].title = title
        case .delete(let id):
            let i = try index(id)
            entries.remove(at: i)
        case .add(let id):
            let i = try index(id)
            entries[i].members.formUnion(members)
        case .remove(let id):
            let i = try index(id)
            entries[i].members.subtract(members)
        }
    }

    /// Preserve the current catalog order. A hidden or temporarily unavailable asset
    /// disappears from this projection only. Removing other assets cannot erase it.
    func project(_ ordered: [MediaItem], keys: [String: Data]) -> [Album] {
        guard !entries.isEmpty else { return [] }
        var owners = [Data: [Int]]()
        for (index, entry) in entries.enumerated() {
            for member in entry.members { owners[member, default: []].append(index) }
        }
        var visible = Array(repeating: [MediaItem](), count: entries.count)
        var seen = Set<Data>()
        for item in ordered {
            guard let digest = keys[item.id], let groups = owners[digest], seen.insert(digest).inserted else { continue }
            for group in groups { visible[group].append(item) }
        }
        return entries.enumerated().map { i, entry in
            Album(SourceAlbum(id: entry.sourceID, name: entry.title, items: visible[i]))
        }
    }
}

/// A quick label is always a suggestion. A source hint requires actual membership
/// in a named source album or directory. No filenames take part in classification.
enum CollectionNames {
    static func suggestion(forSource title: String) -> String? {
        guard let last = title.split(separator: "/").last else { return nil }
        switch CollectionBook.folded(String(last)) {
        case "camera", "камера": return L("Camera", "Камера")
        case "telegram": return "Telegram"
        case "pinterest": return "Pinterest"
        case "whatsapp", "whatsapp images", "whatsapp video": return "WhatsApp"
        default: return nil
        }
    }

    static var quick: [String] { [L("Camera", "Камера"), "Telegram", "Pinterest", "WhatsApp"] }

    static func sourceHints(in albums: [Album]) -> [String: Set<String>] {
        var hints = [String: Set<String>]()
        for album in albums {
            guard let title = suggestion(forSource: album.title) else { continue }
            hints[title, default: []].formUnion(album.items.map(\.id))
        }
        return hints
    }
}

/// Recompute from the start of a sweep so reversing one's finger undoes only this gesture.
struct SelectionSweep {
    let original: IndexSet
    let start: Int
    let count: Int

    func updated(through end: Int) -> IndexSet {
        guard (0..<max(0, count)).contains(start) else { return original }
        let last = min(max(0, end), count - 1)
        let span = min(start, last)..<(max(start, last) + 1)
        var result = original
        if original.contains(start) { result.remove(integersIn: span) }
        else { result.insert(integersIn: span) }
        return result
    }
}
