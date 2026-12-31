import Foundation
import Combine
import CryptoKit
import Photos

/// One local file for each selected source. Hashes are scoped to the source too,
/// so the same file opened via a parent folder cannot inherit this folder's labels.
enum CollectionIdentity {
    static func scope(_ value: String) -> Data {
        Data(SHA256.hash(data: Data(("albums/source/v1/" + value).utf8)))
    }

    static func member(_ item: MediaItem, scope: Data) -> Data {
        let identity: String
        switch item.origin {
        case .photos: identity = item.id
        case .file(let url):
            // Re-indexing with a changed modification date should keep a label.
            // Paths are only hashed here, never written to the book.
            identity = "file:" + url.standardizedFileURL.absoluteString
        }
        var hash = SHA256()
        hash.update(data: scope)
        hash.update(data: Data(identity.utf8))
        return Data(hash.finalize())
    }
}

private struct PersonalSnapshot: Sendable {
    let file: URL
    let ordered: [MediaItem]
    let keys: [String: Data]
    let hints: [String: Set<String>]
    var book: CollectionBook
    var albums: [Album]
}

/// Single writer for all scenes. The UI sees a membership change only after its
/// protected, atomic write succeeds. A stale scene cannot overwrite another one.
private actor PersonalArchive {
    static let shared = PersonalArchive()

    private func read(_ file: URL) throws -> CollectionBook {
        let data: Data
        do {
            data = try Data(contentsOf: file)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return CollectionBook()
        }
        let book = try PropertyListDecoder().decode(CollectionBook.self, from: data)
        try book.check()
        return book
    }

    func load(_ catalog: Catalog, scope: String) throws -> PersonalSnapshot {
        let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: true)
        var directory = root.appendingPathComponent("PersonalAlbums", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try directory.setResourceValues(flags)

        let source = CollectionIdentity.scope(scope)
        let key = source.map { String(format: "%02x", $0) }.joined()
        let file = directory.appendingPathComponent(key).appendingPathExtension("plist")
        let book = try read(file)
        let ordered = catalog.automatic.first(where: { $0.kind == .all })?.items ?? []
        var keys = [String: Data]()
        keys.reserveCapacity(ordered.count)
        for (i, item) in ordered.enumerated() {
            if i.isMultiple(of: 128) { try Task.checkCancellation() }
            keys[item.id] = CollectionIdentity.member(item, scope: source)
        }
        return PersonalSnapshot(file: file, ordered: ordered, keys: keys,
                                hints: CollectionNames.sourceHints(in: catalog.named), book: book,
                                albums: book.project(ordered, keys: keys))
    }

    func commit(_ snapshot: PersonalSnapshot, change: CollectionBook.Change,
                selected: [MediaItem]) throws -> PersonalSnapshot {
        try Task.checkCancellation()
        guard try read(snapshot.file) == snapshot.book else { throw CollectionBook.Problem.outdated }
        var next = snapshot
        var hashes = Set<Data>()
        for media in selected {
            guard let key = snapshot.keys[media.id] else { throw CollectionBook.Problem.outdated }
            hashes.insert(key)
        }
        try next.book.apply(change, members: hashes)
        next.albums = next.book.project(snapshot.ordered, keys: snapshot.keys)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(next.book)
        try Task.checkCancellation()
        try data.write(to: snapshot.file, options: [.atomic, .completeFileProtection])
        return next
    }
}

@MainActor
final class PersonalAlbums: ObservableObject {
    @Published private(set) var albums = [Album]()
    @Published private(set) var ready = false
    @Published private(set) var revision = UUID()
    @Published private(set) var loadError: String?
    @Published private(set) var saving = false

    private var snapshot: PersonalSnapshot?
    private var binding = UUID()
    private var sessionID: UUID?

    var allItems: [MediaItem] { snapshot?.ordered ?? [] }

    func album(id: String) -> Album? { albums.first { $0.id == id } }

    func bind(_ catalog: Catalog?, scope: String?, session: UUID) async {
        let token = UUID()
        binding = token
        ready = false
        saving = false
        loadError = nil
        if sessionID != session || scope == nil || catalog == nil {
            albums = []
            revision = UUID()
        }
        sessionID = session
        snapshot = nil
        guard let catalog, let scope, !scope.isEmpty else { return }
        do {
            let loaded = try await PersonalArchive.shared.load(catalog, scope: scope)
            guard binding == token, !Task.isCancelled else { return }
            snapshot = loaded
            albums = loaded.albums
            ready = true
            revision = UUID()
        } catch {
            guard binding == token, !Task.isCancelled else { return }
            albums = []
            revision = UUID()
            loadError = L("Unlock your iPhone and reopen Albums to access personal albums.",
                          "Чтобы открыть личные альбомы, разблокируйте iPhone и снова откройте Albums.")
        }
    }

    func sourceSuggestions(_ selected: [MediaItem]) -> [String] {
        guard let snapshot, !selected.isEmpty else { return [] }
        return CollectionNames.quick.filter { label in
            guard let members = snapshot.hints[label] else { return false }
            return selected.allSatisfy { members.contains($0.id) }
        }
    }

    func save(_ change: CollectionBook.Change, selected: [MediaItem] = []) async throws {
        guard ready, !saving, let current = snapshot else { throw CollectionBook.Problem.outdated }
        let token = binding
        saving = true
        defer { if token == binding { saving = false } }
        let next = try await PersonalArchive.shared.commit(current, change: change, selected: selected)
        guard binding == token else { throw CollectionBook.Problem.outdated }
        snapshot = next
        albums = next.albums
        revision = UUID()
    }
}
