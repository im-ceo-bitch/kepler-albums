import Foundation
import Photos
import Combine
import CryptoKit

@MainActor
final class LibraryStore: NSObject, ObservableObject, PHPhotoLibraryChangeObserver {
    @Published private(set) var catalog: Catalog?
    @Published private(set) var busy = false
    @Published private(set) var scanned = 0
    @Published private(set) var revision = UUID()
    @Published private(set) var sessionID = UUID()
    @Published private(set) var authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @Published private(set) var pins = Set(UserDefaults.standard.stringArray(forKey: "favoriteAlbums") ?? [])
    @Published private(set) var deleting = false
    @Published private(set) var writing = false
    @Published var path: [String] = []
    @Published var notice: String?

    var viewerActive = false { didSet { if !viewerActive { scheduleRefresh() } } }
    var selecting = false { didSet { if !selecting { scheduleRefresh() } } }
    var collectionScope: String? { catalog == nil || preview ? nil : "photos" }
    var restricted: Bool { authorization == .denied || authorization == .restricted }
    var limited: Bool { authorization == .limited }
    private var started = false
    private var preview = false
    private var observing = false
    private var generation = 0
    private var task: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var needsPhotoUpdate = false
    private var checkVisibleAssets = false
    private var inBackground = false
    private var deletedHere = Set<String>()

    func restore() {
        guard !started else { return }
        started = true
        // Older builds remembered a Files bookmark. Never resolve that URL or
        // require a source decision on upgrade, even when Photos access is off.
        UserDefaults.standard.removeObject(forKey: "source")
        openPhotos()
    }

    private func cancelScan() {
        generation &+= 1
        timer?.cancel()
        timer = nil
        task?.cancel()
        task = nil
        busy = false
        scanned = 0
    }

    func openPhotos() {
        guard !preview, !busy else { return }
        timer?.cancel()
        timer = nil
        generation &+= 1
        let current = generation
        busy = true
        scanned = 0
        needsPhotoUpdate = false
        checkVisibleAssets = false
        let progress: @Sendable (Int) -> Void = { [weak self] count in
            guard count.isMultiple(of: 1024) else { return }
            Task { @MainActor [weak self] in
                guard let self, self.generation == current, self.busy, self.catalog == nil else { return }
                self.scanned = count
            }
        }
        task = Task { [weak self] in
            guard let self else { return }
            defer {
                if generation == current {
                    busy = false
                    task = nil
                    scheduleRefresh()
                }
            }
            var status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            if status == .notDetermined {
                status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            }
            guard generation == current, !Task.isCancelled else { return }
            if authorization != status, catalog != nil { discardSession() }
            authorization = status
            guard status == .authorized || status == .limited else {
                discardSession()
                return
            }
            observe(true)
            do {
                let source = try await MediaSources.photos(progress: progress)
                let (next, delta) = await Self.build(source, previous: catalog)
                try Task.checkCancellation()
                guard generation == current else { return }
                guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == status else {
                    reconcileAccess()
                    return
                }
                guard !writing else { needsPhotoUpdate = true; return }
                if let delta {
                    // A removed photo could have been hidden or permission revoked.
                    // Tear down stale navigation/viewer snapshots in that case only.
                    let lostAccess = !delta.removed.isSubset(of: deletedHere)
                    if (viewerActive || selecting) && !lostAccess {
                        if delta.changed { needsPhotoUpdate = true }
                        return
                    }
                    deletedHere.subtract(delta.removed)
                    guard delta.changed else { return }
                    if lostAccess {
                        resetPresentation()
                        ImagePipeline.shared.clear()
                    } else {
                        ImagePipeline.shared.invalidate(delta.removed.union(delta.edited))
                    }
                }
                // Only the first entry belongs to the catalog. TimelineIndex
                // validates a year, month or day pushed within All Items.
                if let id = path.first, !id.hasPrefix("source/personal/"), next.album(id: id) == nil {
                    path.removeAll()
                }
                catalog = next
                revision = UUID()
            } catch is CancellationError {
                return
            } catch {
                guard current == generation, !Task.isCancelled else { return }
                if PHPhotoLibrary.authorizationStatus(for: .readWrite) != status {
                    reconcileAccess()
                } else {
                    notice = L("Couldn’t open Photos. Try again.", "Не удалось открыть медиатеку. Повторите попытку.")
                }
            }
        }
    }

    private nonisolated static func build(_ snapshot: SourceSnapshot, previous: Catalog?) async -> (Catalog, CatalogDelta?) {
        let next = Catalog(snapshot)
        return (next, previous.map { CatalogDelta(from: $0, to: next, stamp: { $0.imageRevision }) })
    }

    private func resetPresentation() {
        checkVisibleAssets = false
        viewerActive = false
        selecting = false
        path.removeAll()
        sessionID = UUID()
    }

    private func discardSession() {
        observe(false)
        resetPresentation()
        deletedHere.removeAll()
        ImagePipeline.shared.clear()
        catalog = nil
        revision = UUID()
    }

    private func pinKey(_ id: String) -> String {
        Data(SHA256.hash(data: Data(id.utf8))).base64EncodedString()
    }

    func pinned(_ album: Album) -> Bool { pins.contains(pinKey(album.id)) }

    func togglePin(_ album: Album) {
        let key = pinKey(album.id)
        if !pins.insert(key).inserted { pins.remove(key) }
        UserDefaults.standard.set(Array(pins), forKey: "favoriteAlbums")
    }

    func enteredBackground() {
        guard started, !preview else { return }
        inBackground = true
        timer?.cancel()
        timer = nil
    }

    func becameActive() {
        guard started, !preview else { return }
        let resumed = inBackground
        inBackground = false
        // Changes can arrive during suspension. Check once on return, even if
        // permission is unchanged or a viewer still holds the previous catalog.
        if resumed && observing {
            needsPhotoUpdate = true
            checkVisibleAssets = true
        }
        // The initial system prompt itself produces an activation callback.
        if busy && authorization == .notDetermined { return }
        reconcileAccess()
    }

    private func reconcileAccess() {
        let next = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if authorization != next {
            cancelScan()
            authorization = next
            discardSession()
            if next == .authorized || next == .limited { openPhotos() }
        } else if limited || needsPhotoUpdate {
            // A limited selection can shrink without changing PHAuthorizationStatus.
            needsPhotoUpdate = true
            checkVisibleAssets = checkVisibleAssets || limited
            scheduleRefresh()
        } else if catalog == nil && next == .authorized && !busy {
            openPhotos()
        }
    }

    private func observe(_ enabled: Bool) {
        guard observing != enabled else { return }
        observing = enabled
        if enabled { PHPhotoLibrary.shared().register(self) }
        else { PHPhotoLibrary.shared().unregisterChangeObserver(self) }
    }

    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor [weak self] in
            guard let self, self.observing else { return }
            self.needsPhotoUpdate = true
            self.checkVisibleAssets = self.checkVisibleAssets || self.limited
            self.scheduleRefresh()
        }
    }

    func scheduleRefresh() {
        guard !inBackground, needsPhotoUpdate, !busy, !writing, observing, timer == nil else { return }
        guard (!viewerActive && !selecting) || checkVisibleAssets else { return }
        timer = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            guard let self else { return }
            self.timer = nil
            guard self.needsPhotoUpdate, !self.busy, !self.writing, self.observing,
                  (!self.viewerActive && !self.selecting) || self.checkVisibleAssets else { return }
            self.openPhotos()
        }
    }

    func deleteFromLibrary(_ items: [MediaItem]) async throws -> Bool {
        try await edit(.delete, items: items)
    }

    func setFavorite(_ value: Bool, for items: [MediaItem]) async throws -> Bool {
        try await edit(.favorite(value), items: items)
    }

    private func edit(_ action: PhotoMutations.Action, items: [MediaItem]) async throws -> Bool {
        guard !writing else { throw LibraryWriteError.busy }
        guard !preview, catalog != nil, observing else { throw LibraryWriteError.permission }
        let session = sessionID
        writing = true
        if case .delete = action { deleting = true }
        if busy { cancelScan(); needsPhotoUpdate = true }
        defer {
            writing = false
            deleting = false
            scheduleRefresh()
        }
        do {
            let success = try await PhotoMutations.perform(action, items: items)
            guard success, session == sessionID else { return false }
            if case .delete = action {
                let removed = Set(items.map(\.id))
                deletedHere.formUnion(removed)
                ImagePipeline.shared.invalidate(removed)
            }
            needsPhotoUpdate = true
            return true
        } catch {
            needsPhotoUpdate = true
            throw error
        }
    }
}

#if DEBUG && targetEnvironment(simulator)
extension LibraryStore {
    convenience init(previewCatalog: Catalog, title: String) {
        self.init()
        started = true
        preview = true
        authorization = .authorized
        catalog = previewCatalog
    }
}
#endif
