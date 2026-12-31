import SwiftUI
import Photos

struct AlbumsHome: View {
    @ObservedObject var store: LibraryStore
    @StateObject private var personal = PersonalAlbums()
    @State private var personalRevision: UUID?
    @State private var request: ImportSelection?
    @State private var sources = false
    @State private var pending: SourceSheet.Action?
    @State private var query = ""
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openURL) private var openURL

    var body: some View {
        NavigationStack(path: $store.path) {
            Group {
                if let catalog = store.catalog {
                    dashboard(catalog)
                        .navigationTitle(L("Albums", "Альбомы"))
                        .toolbar {
                            if store.choice == .folder, let all = catalog.automatic.first(where: { $0.kind == .all }),
                               !all.items.isEmpty {
                                ToolbarItem(placement: .topBarTrailing) {
                                    Button { request = ImportSelection(items: all.items) } label: {
                                        Image(systemName: "square.and.arrow.down")
                                    }
                                    .accessibilityLabel(L("Import folder into Photos", "Импортировать папку в «Фото»"))
                                    .accessibilityIdentifier("folder.import")
                                    .disabled(store.busy)
                                }
                            }
                            ToolbarItem(placement: .topBarTrailing) {
                                Button { sources = true } label: { Image(systemName: "ellipsis") }
                                    .accessibilityLabel(L("Manage sources", "Управление источниками"))
                                    .disabled(store.busy)
                            }
                        }
                } else if !store.busy {
                    welcome
                } else { Color(uiColor: .systemBackground) }
            }
            .navigationDestination(for: String.self) { id in
                if let album = store.catalog?.album(id: id) ?? currentPersonal.first(where: { $0.id == id }) {
                    AlbumScreen(album: album, personal: personal, importSelection: importAction)
                        .id(store.revision)
                }
            }
        }
        .tint(.primary)
        .task(id: store.revision) {
            let expected = store.revision
            await personal.bind(store.catalog, scope: store.collectionScope)
            if !Task.isCancelled && store.revision == expected {
                personalRevision = expected
                leaveMissingCollection()
            }
        }
        .onChange(of: personal.revision) { _, _ in
            if personal.ready { leaveMissingCollection() }
        }
        .sheet(item: $request) { selection in
            ImportSheet(items: selection.items)
        }
        .onChange(of: store.path) { _, path in
            if path.isEmpty { store.scheduleRefresh() }
        }
        .onChange(of: store.choice) { _, _ in query = "" }
        .onChange(of: store.revision) { _, _ in
            if store.choice == .folder { query = "" }
        }
        .sheet(isPresented: $sources, onDismiss: runSelection) {
            SourceSheet(store: store) { action in
                pending = action
                sources = false
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $store.picker) {
            FolderPicker { url in
                store.picker = false
                if let url { store.openFolder(url) }
            }.ignoresSafeArea()
        }
        .overlay {
            if let source = store.loading, store.catalog == nil || store.choice != source || source == .folder {
                progress(source)
            }
        }
        .alert(L("Albums", "Альбомы"), isPresented: Binding(
            get: { store.notice != nil },
            set: { if !$0 { store.notice = nil } }
        )) {
            Button(L("OK", "Хорошо")) { store.notice = nil }
        } message: { Text(store.notice ?? "") }
    }

    private var currentPersonal: [Album] {
        personalRevision == store.revision ? personal.albums : []
    }

    private var importAction: (([MediaItem]) -> Void)? {
        guard store.choice == .folder else { return nil }
        return { items in request = ImportSelection(items: items) }
    }

    private func leaveMissingCollection() {
        guard let id = store.path.last, id.hasPrefix("source/personal/"),
              personal.album(id: id) == nil else { return }
        store.path.removeAll()
    }

    private func runSelection() {
        guard let next = pending else { return }
        pending = nil
        switch next {
        case .photos: store.openPhotos()
        case .folder: store.picker = true
        case .reopen: store.openFolder()
        case .refresh: store.refresh()
        case .forget: store.forgetFolder()
        }
    }

    private var welcome: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(spacing: 16) {
                    Spacer(minLength: 22)
                    Image("Lavender").resizable().frame(width: 110, height: 110)
                        .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 28, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
                        }
                        .accessibilityHidden(true)
                    Text(L("Albums", "Альбомы"))
                        .font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                    Text(L("Open your photo library or choose a folder in Files. Your originals stay in place.",
                           "Откройте медиатеку или выберите папку в «Файлах». Оригиналы останутся на месте."))
                        .font(.body).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 10)
                    Spacer(minLength: 44)
                    VStack(spacing: Style.gap) {
                        if store.restricted {
                            Button {
                                if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                            } label: {
                                Label(L("Photos access in Settings", "Доступ к «Фото» в настройках"), systemImage: "gear")
                            }.buttonStyle(SourceButtonStyle(primary: false))
                        } else {
                            Button { store.openPhotos() } label: {
                                Label(L("Open Photos", "Открыть «Фото»"), systemImage: "photo.on.rectangle")
                            }.buttonStyle(SourceButtonStyle())
                        }
                        Button { store.picker = true } label: {
                            Label(L("Choose a folder", "Выбрать папку"), systemImage: "folder")
                        }.buttonStyle(SourceButtonStyle(primary: store.restricted))
                        if store.hasBookmark {
                            Button(L("Reopen last folder", "Открыть последнюю папку")) { store.openFolder() }
                                .font(.headline).frame(minHeight: 44)
                            Button(L("Forget folder", "Забыть папку")) { store.forgetFolder() }
                                .foregroundStyle(.secondary).frame(minHeight: 44)
                        }
                    }
                    .padding(.bottom, 26)
                }
                .padding(.horizontal, 24)
                .frame(maxWidth: 520)
                .frame(minHeight: proxy.size.height)
                .frame(maxWidth: .infinity)
            }.scrollBounceBehavior(.basedOnSize)
        }
    }

    private func progress(_ source: SourceChoice) -> some View {
        VStack(spacing: 16) {
            ProgressView().controlSize(.large)
            Text(source == .photos ? L("Opening Photos", "Открываем медиатеку") :
                                      L("Reading folder", "Читаем папку"))
                .font(.title2.bold()).multilineTextAlignment(.center)
            Text(store.scanned == 0 ? L("Preparing…", "Подготовка…") :
                    L("Checked ", "Проверено ") + store.scanned.formatted())
                .foregroundStyle(.secondary).monospacedDigit()
            Button(L("Cancel", "Отмена")) { store.cancel() }
                .buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.large)
                .tint(.primary).padding(.top, 6)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(uiColor: .systemBackground).ignoresSafeArea())
        .accessibilityAddTraits(.isModal)
    }

    private func dashboard(_ catalog: Catalog) -> some View {
        let albums = catalog.automatic + catalog.named + currentPersonal
        let first = albums.filter { $0.kind == .all || store.pinned($0) || $0.kind == .favorites }
        let remaining = Set(first.map(\.id))
        let named = catalog.named.filter { !remaining.contains($0.id) }
        let types = catalog.automatic.filter { !remaining.contains($0.id) }
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                Button { sources = true } label: {
                    HStack(spacing: 6) {
                        Image(systemName: store.choice == .folder ? "folder" : "photo.on.rectangle")
                        Text(verbatim: store.name).lineLimit(1).truncationMode(.middle)
                        Image(systemName: "chevron.down").font(.caption2.bold())
                        Spacer(minLength: 12)
                        if store.busy { ProgressView() }
                        if store.choice == .photos && store.limited {
                            Text(L("Limited", "Частичный доступ")).font(.caption)
                        }
                    }
                    .font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                    .frame(minHeight: 44).contentShape(Rectangle())
                }.buttonStyle(.plain).disabled(store.busy)
                if catalog.total == 0 {
                    ContentUnavailableView {
                        Label(L("No photos or videos", "Нет фотографий и видео"), systemImage: "photo.on.rectangle")
                    } description: {
                        Text(L("Try a different source or check access.", "Выберите другой источник или проверьте доступ."))
                    } actions: {
                        Button(L("Choose source", "Выбрать источник")) { sources = true }.buttonStyle(.bordered)
                    }.padding(.vertical, 40)
                } else if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    tiles(first)
                    albumSection(L("Personal albums", "Личные альбомы"),
                                 currentPersonal.filter { !remaining.contains($0.id) })
                    albumSection(store.choice == .folder ? L("Folders", "Папки") :
                                 L("Albums in Photos", "Альбомы в «Фото»"), named)
                    albumSection(L("Media Types", "Типы медиафайлов"), types)
                } else {
                    let results = albums.filter { $0.matches(query) }
                    if results.isEmpty {
                        ContentUnavailableView.search(text: query).padding(.vertical, 60)
                    } else { tiles(results) }
                }
                if let error = personal.loadError {
                    Text(error).font(.footnote).foregroundStyle(.secondary).padding(.top, 20)
                }
                if catalog.readErrors > 0 || catalog.skippedFiles > 0 {
                    VStack(alignment: .leading, spacing: 4) {
                        if catalog.readErrors > 0 {
                            Text(L("Unavailable items · ", "Недоступные объекты · ") + catalog.readErrors.formatted())
                        }
                        if catalog.skippedFiles > 0 {
                            Text(L("Other files skipped · ", "Пропущено других файлов · ") + catalog.skippedFiles.formatted())
                        }
                    }
                    .font(.footnote).foregroundStyle(.secondary).padding(.top, 28)
                }
            }
            .id(store.revision)
            .padding(.horizontal, Style.page).padding(.bottom, 36)
        }
        .scrollDismissesKeyboard(.immediately)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .automatic),
                    prompt: Text(L("Find an album", "Найти альбом")))
    }

    @ViewBuilder private func albumSection(_ title: String, _ albums: [Album]) -> some View {
        if !albums.isEmpty {
            Text(title).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                .padding(.top, 30).padding(.bottom, Style.gap)
            tiles(albums)
        }
    }

    private func tiles(_ albums: [Album]) -> some View {
        let columns = Array(repeating: GridItem(.flexible(), spacing: Style.gap, alignment: .top),
                            count: textSize.isAccessibilitySize ? 1 : 2)
        return LazyVGrid(columns: columns, alignment: .leading, spacing: 20) {
            ForEach(albums) { album in
                let pinned = store.pinned(album)
                NavigationLink(value: album.id) {
                    AlbumTile(album: album, pinned: pinned, folder: store.choice == .folder)
                }
                .buttonStyle(CoverButtonStyle())
                .contextMenu {
                    if album.kind != .all && album.kind != .favorites {
                        Button {
                            withAnimation(reduceMotion ? nil : .snappy(duration: 0.24)) {
                                store.togglePin(album)
                            }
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
    }
}
