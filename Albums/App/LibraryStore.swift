import Foundation
import Photos
import Combine
import CryptoKit

enum SourceChoice: String, Sendable {
    case photos, folder
}

private enum LocalBookmark {
    private static func location() throws -> URL {
        let dir = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: true)
        return dir.appendingPathComponent("selected-folder.bookmark")
    }
    static func read() -> Data? { try? Data(contentsOf: location()) }
    static func replace(_ data: Data?) throws {
        var path = try location()
        if let data {
            try data.write(to: path, options: [.atomic, .completeFileProtection])
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try path.setResourceValues(values)
        } else if FileManager.default.fileExists(atPath: path.path) {
            try FileManager.default.removeItem(at: path)
        }
    }
}

private struct LoadedSource {
    let scope: String
    let choice: SourceChoice
    let name: String
    let bookmark: Data?
    let catalog: Catalog
}

@MainActor
final class LibraryStore: NSObject, ObservableObject, PHPhotoLibraryChangeObserver {
    @Published private(set) var catalog: Catalog?
    @Published private(set) var choice: SourceChoice?
    @Published private(set) var name = ""
    @Published private(set) var hasBookmark = false
    @Published private(set) var loading: SourceChoice?
    @Published private(set) var scanned = 0
    @Published private(set) var revision = UUID()
    @Published private(set) var authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @Published private(set) var pins = Set(UserDefaults.standard.stringArray(forKey: "favoriteAlbums") ?? [])
    @Published var path: [String] = []
    @Published var notice: String?
    @Published var picker = false

    var detailActive = false
    private(set) var collectionScope: String?
    private let defaults = UserDefaults.standard
    private var task: Task<Void, Never>?
    private var generation = 0
    private var timer: Task<Void, Never>?
    private var observing = false
    private var needsPhotoUpdate = false
    private var started = false
    private var folderToken: Data?

    var busy: Bool { loading != nil }
    var restricted: Bool { authorization == .denied || authorization == .restricted }
    var limited: Bool { authorization == .limited }

    func restore() {
        guard !started else { return }
        started = true
        folderToken = LocalBookmark.read()
        hasBookmark = folderToken != nil
        let last = defaults.string(forKey: "source")
        if last == SourceChoice.folder.rawValue, hasBookmark {
            openFolder()
        } else if last == SourceChoice.photos.rawValue, authorization == .authorized || limited {
            openPhotos()
        }
    }

    func openPhotos() { start(.photos, url: nil) }
    func openFolder(_ url: URL? = nil) { start(.folder, url: url) }

    func refresh() {
        if choice == .photos { openPhotos() }
        if choice == .folder {
            if hasBookmark { openFolder() } else { picker = true }
        }
    }

    func cancel() {
        generation += 1
        task?.cancel()
        task = nil
        loading = nil
        scanned = 0
        reconcileObserver()
        if limited && choice == .photos { needsPhotoUpdate = true }
        scheduleRefresh()
    }

    private func reconcileObserver() {
        observePhotos(choice == .photos)
        if choice != .photos { needsPhotoUpdate = false }
    }

    func forgetFolder() {
        if loading == .folder { cancel() }
        if choice == .folder { reset() }
        hasBookmark = false
        folderToken = nil
        do { try LocalBookmark.replace(nil) }
        catch { notice = L("Could not remove the saved shortcut.", "Не удалось удалить ссылку на папку.") }
    }

    private func start(_ target: SourceChoice, url: URL?) {
        cancel()
        timer?.cancel()
        let current = generation
        let token = folderToken
        scanned = 0
        loading = target
        notice = nil

        let progress: @Sendable (Int) -> Void = { [weak self] count in
            Task { @MainActor [weak self] in
                guard let self, self.generation == current, self.busy else { return }
                self.scanned = count
            }
        }
        task = Task { [weak self] in
            guard let self else { return }
            defer {
                if current == generation {
                    loading = nil
                    task = nil
                    reconcileObserver()
                    if needsPhotoUpdate { scheduleRefresh() }
                }
            }
            do {
                let result: LoadedSource
                switch target {
                case .photos:
                    var auth = PHPhotoLibrary.authorizationStatus(for: .readWrite)
                    if auth == .notDetermined {
                        auth = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
                    }
                    try Task.checkCancellation()
                    authorization = auth
                    guard auth == .authorized || auth == .limited else { throw SourceReadError.photosPermission }
                    observePhotos(true)
                    needsPhotoUpdate = false
                    let snapshot = try await MediaSources.photos(progress: progress)
                    let index = await Self.build(snapshot)
                    try Task.checkCancellation()
                    guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == auth else {
                        throw SourceReadError.photosPermission
                    }
                    result = LoadedSource(scope: "photos", choice: .photos, name: L("Photos", "Фото"), bookmark: nil, catalog: index)
                case .folder:
                    let folder = try await MediaSources.folder(url: url, bookmark: token, progress: progress)
                    let index = await Self.build(folder.snapshot)
                    result = LoadedSource(scope: folder.scope, choice: .folder, name: folder.name, bookmark: folder.bookmark, catalog: index)
                }
                try Task.checkCancellation()
                guard current == generation else { return }
                accept(result)
            } catch is CancellationError {
                return
            } catch {
                guard current == generation, !Task.isCancelled else { return }
                if target == .photos {
                    authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
                    if choice == .photos { reset() }
                    notice = restricted
                        ? L("Access to Photos is disabled. You can still choose a folder.", "Доступ к «Фото» закрыт. Можно выбрать папку или изменить доступ в настройках.")
                        : L("Photos changed while opening. Try again.", "Медиатека изменилась. Попробуйте ещё раз.")
                } else {
                    if choice == .folder && url == nil { reset() }
                    notice = L("The folder is unavailable. Choose a local folder again.", "Нет доступа к папке. Выберите локальную папку ещё раз.")
                }
            }
        }
    }

    private nonisolated static func build(_ snapshot: SourceSnapshot) async -> Catalog {
        Catalog(snapshot)
    }

    private func accept(_ result: LoadedSource) {
        detailActive = false
        let changedSource = choice != result.choice || result.choice == .folder
        if changedSource { path.removeAll() }
        observePhotos(result.choice == .photos)
        if result.choice == .folder {
            needsPhotoUpdate = false
            folderToken = result.bookmark
            hasBookmark = folderToken != nil
            do { try LocalBookmark.replace(result.bookmark) }
            catch {
                try? LocalBookmark.replace(nil)
                folderToken = nil
                hasBookmark = false
            }
            if !hasBookmark {
                notice = L("This folder must be selected again next time.", "При следующем запуске папку понадобится выбрать заново.")
            }
        }
        if result.choice == .photos, let id = path.last, !id.hasPrefix("source/personal/"),
           result.catalog.album(id: id) == nil {
            path.removeAll()
        }
        ImagePipeline.shared.clear()
        choice = result.choice
        name = result.name
        collectionScope = result.scope
        catalog = result.catalog
        revision = UUID()
        defaults.set(result.choice.rawValue, forKey: "source")
    }

    private func reset() {
        detailActive = false
        path.removeAll()
        ImagePipeline.shared.clear()
        catalog = nil
        collectionScope = nil
        revision = UUID()
        name = ""
        choice = nil
        defaults.removeObject(forKey: "source")
        observePhotos(false)
        needsPhotoUpdate = false
    }

    // A pinned folder's path or an album's private title must not appear in preferences.
    private func pinKey(_ id: String) -> String {
        Data(SHA256.hash(data: Data(id.utf8))).base64EncodedString()
    }

    func pinned(_ album: Album) -> Bool { pins.contains(pinKey(album.id)) }
    func togglePin(_ album: Album) {
        let key = pinKey(album.id)
        if !pins.insert(key).inserted { pins.remove(key) }
        defaults.set(Array(pins), forKey: "favoriteAlbums")
    }

    func becameActive() {
        let last = authorization
        authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard started else { return }
        if choice == .photos {
            if restricted || authorization == .notDetermined {
                if loading != .folder { cancel() }
                reset()
            } else if last != authorization {
                reset()
                if loading != .folder { openPhotos() }
            } else if needsPhotoUpdate { scheduleRefresh() }
        } else if choice == nil, last != authorization, !busy, authorization == .authorized || limited {
            openPhotos()
        }
    }

    private func observePhotos(_ enabled: Bool) {
        guard observing != enabled else { return }
        observing = enabled
        if enabled { PHPhotoLibrary.shared().register(self) }
        else { PHPhotoLibrary.shared().unregisterChangeObserver(self) }
    }

    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor [weak self] in
            guard let self, self.choice == .photos || self.loading == .photos else { return }
            self.needsPhotoUpdate = true
            self.scheduleRefresh()
        }
    }

    func scheduleRefresh() {
        guard needsPhotoUpdate, !busy, choice == .photos else { return }
        // Do not interrupt playback for an unrelated new photo. A limited-library
        // change can be a revocation, so update that case even inside an album.
        guard (path.isEmpty && !detailActive) || limited else { return }
        timer?.cancel()
        timer = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
            guard let self, !busy, choice == .photos, needsPhotoUpdate,
                  (path.isEmpty && !detailActive) || limited else { return }
            openPhotos()
        }
    }
}

#if DEBUG && targetEnvironment(simulator)
extension LibraryStore {
    /// An isolated in-memory source for simulator tests. No saved bookmark,
    /// last source, PhotoKit observer or personal collection gets installed.
    convenience init(previewCatalog: Catalog, title: String) {
        self.init()
        started = true
        choice = .folder
        name = title
        catalog = previewCatalog
    }
}
#endif
