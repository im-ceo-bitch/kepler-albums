import SwiftUI
import Photos

struct AlbumsHome: View {
    @ObservedObject var store: LibraryStore
    @StateObject private var personal = PersonalAlbums()
    @State private var personalSession: UUID?
    @State private var tab: ArchiveTab
    @State private var attemptedOpen = false
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openURL) private var openURL

    init(store: LibraryStore, initialTab: ArchiveTab = .albums) {
        self.store = store
        _tab = State(initialValue: initialTab)
    }

    var body: some View {
        Group {
            if let catalog = store.catalog {
                ArchiveTabs(store: store, personal: personal, selection: $tab, catalog: catalog,
                            personalReady: personalSession == store.sessionID,
                            dashboard: albumList(catalog))
                    // Keep the navigation stacks mounted during ordinary library updates.
                    // A permission change, by contrast, must discard all old snapshots.
                    .id(store.sessionID)
            } else {
                opening
            }
        }
        .environmentObject(store)
        .tint(Style.accent)
        .onChange(of: store.busy, initial: true) { _, busy in
            if busy || store.catalog != nil { attemptedOpen = true }
        }
        .task(id: store.revision) {
            let revision = store.revision
            await personal.bind(store.catalog, scope: store.collectionScope, session: store.sessionID)
            guard !Task.isCancelled, store.revision == revision else { return }
            personalSession = store.catalog == nil ? nil : store.sessionID
            leaveMissingCollection()
        }
        .onChange(of: personal.revision) { _, _ in
            if personal.ready, personalSession == store.sessionID { leaveMissingCollection() }
        }
        .onChange(of: store.path) { _, path in
            if path.isEmpty { store.scheduleRefresh() }
        }
        .alert(L("Albums", "Альбомы"), isPresented: Binding(
            get: { store.notice != nil },
            set: { if !$0 { store.notice = nil } }
        )) {
            Button(L("OK", "Хорошо")) { store.notice = nil }
        } message: { Text(store.notice ?? "") }
    }

    private func leaveMissingCollection() {
        guard let id = store.path.last, id.hasPrefix("source/personal/"),
              personal.album(id: id) == nil else { return }
        store.path.removeAll()
    }

    private func openSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
    }

    @ViewBuilder private var opening: some View {
        if store.restricted {
            ContentUnavailableView {
                Label(L("Photos access", "Доступ к медиатеке"), systemImage: "photo.on.rectangle")
            } description: {
                if store.authorization == .restricted {
                    Text(L("Photo access is restricted on this iPhone.",
                           "На этом iPhone установлен запрет на доступ к фотографиям."))
                } else {
                    Text(L("Allow Albums to access your photos and videos in Settings.",
                           "Разрешите Albums доступ к фото и видео в настройках iPhone."))
                }
            } actions: {
                if store.authorization == .denied {
                    Button(L("Open Settings", "Открыть настройки"), action: openSettings)
                        .buttonStyle(.borderedProminent)
                }
            }
        } else if store.busy || !attemptedOpen || store.authorization == .notDetermined {
            VStack(spacing: 14) {
                AlbumsLiveIcon(size: 64).accessibilityHidden(true)
                Text(L("Opening library", "Открываем медиатеку")).font(.headline)
                if store.scanned > 0 {
                    Text(L("Items · ", "Объектов · ") + store.scanned.formatted())
                        .monospacedDigit().foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
        } else {
            ContentUnavailableView {
                Label(L("Library unavailable", "Медиатека недоступна"), systemImage: "photo.on.rectangle")
            } actions: {
                Button(L("Try again", "Повторить")) { store.openPhotos() }
                    .buttonStyle(.bordered)
            }
        }
    }

    /// Keep the first cover stable. Pinned albums move next to All Items,
    /// retaining their relative order without repeating them in another section.
    static func orderedAlbums(in catalog: Catalog, personal: [Album], pinned: (Album) -> Bool) -> [Album] {
        var first = catalog.automatic.filter { $0.kind == .all }
        var others: [Album] = []
        for album in catalog.named + personal + catalog.automatic where album.kind != .all {
            if pinned(album) { first.append(album) }
            else { others.append(album) }
        }
        return first + others
    }

    private func albumList(_ catalog: Catalog) -> some View {
        let local = personalSession == store.sessionID ? personal.albums : []
        let albums = Self.orderedAlbums(in: catalog, personal: local, pinned: store.pinned)
        let column = GridItem(.flexible(), spacing: Style.gap, alignment: .top)
        let columns = Array(repeating: column, count: textSize.isAccessibilitySize ? 1 : 2)
        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if catalog.total == 0 {
                    ContentUnavailableView(
                        store.limited ? L("No accessible photos or videos", "Нет доступных фото и видео") :
                            L("No photos or videos", "Нет фотографий и видео"),
                        systemImage: "photo.on.rectangle"
                    ).padding(.vertical, 36)
                }
                LazyVGrid(columns: columns, alignment: .leading, spacing: 20) {
                    ForEach(albums) { album in
                        albumLink(album)
                    }
                }
                if let error = personal.loadError {
                    Text(error).font(.footnote).foregroundStyle(.secondary).padding(.top, 20)
                }
            }
            .padding(.horizontal, Style.page)
            .padding(.top, Style.gap)
            .padding(.bottom, 36)
        }
        .navigationTitle(L("Albums", "Альбомы"))
        .toolbar {
            if store.limited {
                ToolbarItem(placement: .topBarTrailing) {
                    LibraryAccessButton()
                }
            }
        }
    }

    private func albumLink(_ album: Album) -> some View {
        let pinned = store.pinned(album)
        return NavigationLink(value: album.id) {
            AlbumTile(album: album, pinned: pinned)
        }
        .buttonStyle(CoverButtonStyle())
        .contextMenu {
            if album.kind != .all {
                Button {
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.24)) { store.togglePin(album) }
                } label: {
                    Label(pinned ? L("Unpin album", "Открепить") : L("Pin album", "Закрепить"),
                          systemImage: pinned ? "pin.slash" : "pin")
                }
            }
            Button {
                if store.path.isEmpty { store.path.append(album.id) }
            } label: {
                Label(L("Open album", "Открыть альбом"), systemImage: "rectangle.stack")
            }
        }
    }
}
