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

    init(store: LibraryStore, initialTab: ArchiveTab = .library) {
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

    private func albumList(_ catalog: Catalog) -> some View {
        let local = personalSession == store.sessionID ? personal.albums : []
        let covers = catalog.automatic.filter { $0.kind == .all || $0.kind == .favorites || store.pinned($0) }
        let types = catalog.automatic.filter { $0.kind != .all && $0.kind != .favorites && !store.pinned($0) }
        let pinned = (catalog.named + local).filter { store.pinned($0) }
        let named = catalog.named.filter { !store.pinned($0) }
        let unpinnedLocal = local.filter { !store.pinned($0) }
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if catalog.total == 0 {
                    ContentUnavailableView(
                        store.limited ? L("No accessible photos or videos", "Нет доступных фото и видео") :
                            L("No photos or videos", "Нет фотографий и видео"),
                        systemImage: "photo.on.rectangle"
                    ).padding(.vertical, 36)
                }
                // Put Photos albums in a single grid, including the first row.
                // A library with one named album now shows it next to All Items.
                tiles(covers + pinned + named)
                if !unpinnedLocal.isEmpty {
                    sectionTitle(L("Personal albums", "Личные альбомы"))
                    tiles(unpinnedLocal)
                }
                if !types.isEmpty {
                    sectionTitle(L("Media Types", "Типы медиафайлов"))
                    ForEach(types) { album in
                        albumLink(album) { row(album, showCover: false) }
                        if types.last?.id != album.id { Divider().padding(.leading, 40) }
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

    private func sectionTitle(_ title: String) -> some View {
        Text(title).font(.title2.bold()).accessibilityAddTraits(.isHeader)
            .padding(.top, 26).padding(.bottom, Style.gap)
    }

    @ViewBuilder private func tiles(_ albums: [Album]) -> some View {
        if albums.count == 1, let only = albums.first {
            albumLink(only) { row(only, showCover: true) }
        } else if !albums.isEmpty {
            let size: GridItem.Size = textSize.isAccessibilitySize ? .flexible() : .adaptive(minimum: 136)
            LazyVGrid(columns: [GridItem(size, spacing: Style.gap, alignment: .top)],
                      alignment: .leading, spacing: 20) {
                ForEach(albums) { album in
                    albumLink(album) {
                        AlbumTile(album: album, pinned: store.pinned(album), folder: false)
                    }
                }
            }
        }
    }

    private func row(_ album: Album, showCover: Bool) -> some View {
        HStack(spacing: Style.gap) {
            if showCover, let item = album.items.first {
                Cover(item: item).id(item.id)
                    .frame(width: 64, height: 64)
                    .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
            } else {
                Image(systemName: album.kind?.symbol ?? "rectangle.stack")
                    .font(.title3).foregroundStyle(Style.accent).frame(width: 28)
            }
            Text(verbatim: album.title)
                .font(showCover ? .headline : .body)
                .foregroundStyle(.primary)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(verbatim: album.items.count.formatted())
                .monospacedDigit().foregroundStyle(.secondary)
            Image(systemName: "chevron.forward").font(.footnote.bold()).foregroundStyle(.tertiary)
        }
        .frame(minHeight: 48)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private func albumLink<Content: View>(_ album: Album, @ViewBuilder label: () -> Content) -> some View {
        NavigationLink(value: album.id, label: label)
            .buttonStyle(CoverButtonStyle())
            .contextMenu {
                if album.kind != .all && album.kind != .favorites {
                    let pinned = store.pinned(album)
                    Button {
                        withAnimation(reduceMotion ? nil : .snappy(duration: 0.24)) { store.togglePin(album) }
                    } label: {
                        Label(pinned ? L("Unpin album", "Открепить") : L("Pin album", "Закрепить"),
                              systemImage: pinned ? "pin.slash" : "pin")
                    }
                }
                Button { store.path.append(album.id) } label: {
                    Label(L("Open album", "Открыть альбом"), systemImage: "rectangle.stack")
                }
            }
    }
}
