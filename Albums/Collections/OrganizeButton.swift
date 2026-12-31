import SwiftUI

private struct SelectionSession: Identifiable {
    let id = UUID()
    let album: Album
    let ordered: [MediaItem]
    let oldestFirst: Bool
}

private struct AlbumBatch: Hashable {
    let id = UUID()
    let items: [MediaItem]
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
}

/// The callback crosses a modal dismissal. A stable box keeps the exact selection
/// instead of capturing a previous render's array in an onDismiss closure.
private final class PendingImport {
    var batch = [MediaItem]()
}

/// Mount this directly in a toolbar so the picker outlives any popup menu.
struct OrganizeButton: View {
    let album: Album
    @ObservedObject var personal: PersonalAlbums
    var importSelection: (([MediaItem]) -> Void)? = nil
    var oldestFirst = false
    var onSelecting: ((Bool) -> Void)? = nil
    @State private var session: SelectionSession?
    @State private var pending = PendingImport()

    var body: some View {
        Button {
            let ordered = oldestFirst ? Array(album.items.reversed()) : album.items
            pending.batch = []
            onSelecting?(true)
            session = SelectionSession(album: album, ordered: ordered, oldestFirst: oldestFirst)
        } label: {
            Label(L("Select", "Выбрать"), systemImage: "checkmark.circle").labelStyle(.iconOnly)
        }
        .accessibilityIdentifier("album.select")
        .disabled(!personal.ready && importSelection == nil)
        .fullScreenCover(item: $session, onDismiss: {
            onSelecting?(false)
            guard !pending.batch.isEmpty else { return }
            let batch = pending.batch
            pending.batch = []
            importSelection?(batch)
        }) { current in
            AlbumSelection(album: current.album, ordered: current.ordered, oldestFirst: current.oldestFirst,
                           personal: personal, canImport: importSelection != nil) { batch in
                pending.batch = batch
                session = nil
            }
        }
    }
}

private struct AlbumSelection: View {
    let album: Album
    let ordered: [MediaItem]
    let oldestFirst: Bool
    @ObservedObject var personal: PersonalAlbums
    let canImport: Bool
    let requestImport: ([MediaItem]) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selection = IndexSet()
    @State private var available: [MediaItem]?
    @State private var destination: AlbumBatch?
    @State private var rename = false
    @State private var title = ""
    @State private var deleting = false
    @State private var removing = false
    @State private var issue: String?

    private var custom: Bool { personal.album(id: album.id) != nil }
    private var items: [MediaItem] { available ?? ordered }
    private var adding: Bool { available != nil }
    private var selectedItems: [MediaItem] {
        let snapshot = items
        return selection.compactMap { snapshot.indices.contains($0) ? snapshot[$0] : nil }
    }
    private var heading: String {
        if selection.isEmpty { return adding ? L("Add items", "Добавить объекты") : album.title }
        return L("Selected ", "Выбрано ") + selection.count.formatted()
    }

    var body: some View {
        NavigationStack {
            Group {
                if items.isEmpty {
                    ContentUnavailableView {
                        Label(adding ? L("Everything is in this album", "Все объекты уже в альбоме") :
                                L("Empty album", "Пустой альбом"), systemImage: "rectangle.stack")
                    } description: {
                        if !adding { originalsStay }
                    } actions: {
                        if custom && !adding {
                            Button(L("Add items", "Добавить объекты"), action: openAvailable)
                                .buttonStyle(.bordered)
                        }
                    }
                } else {
                    SelectionGrid(items: items, selection: $selection).id(adding)
                }
            }
            .navigationTitle(heading)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbar }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if !items.isEmpty { actionBar }
            }
            .navigationDestination(item: $destination) { batch in
                AlbumDestination(personal: personal, batch: batch.items) { dismiss() }
            }
            .alert(L("Rename album", "Переименовать альбом"), isPresented: $rename) {
                TextField(L("Name", "Название"), text: $title)
                Button(L("Save", "Сохранить")) { save(.rename(album.id, title)) }
                Button(L("Cancel", "Отмена"), role: .cancel) {}
            }
            .confirmationDialog(L("Delete this local album?", "Удалить личный альбом?"),
                                isPresented: $deleting, titleVisibility: .visible) {
                Button(L("Delete album", "Удалить альбом"), role: .destructive) {
                    save(.delete(album.id))
                }
                Button(L("Cancel", "Отмена"), role: .cancel) {}
            } message: { originalsStay }
            .confirmationDialog(L("Remove the selection from this album?", "Убрать выбранное из альбома?"),
                                isPresented: $removing, titleVisibility: .visible) {
                Button(L("Remove from album", "Убрать из альбома"), role: .destructive) {
                    save(.remove(album.id), selectedItems)
                }
                Button(L("Cancel", "Отмена"), role: .cancel) {}
            } message: { originalsStay }
            .collectionIssue($issue)
        }
        .disabled(personal.saving)
        .interactiveDismissDisabled(personal.saving)
        .onChange(of: personal.ready) { _, ready in
            if !ready { dismiss() }
        }
    }

    private var originalsStay: some View {
        Text(L("Originals in Photos and Files will stay in place.",
               "Оригиналы в «Фото» и «Файлах» останутся на месте."))
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button {
                if adding {
                    selection = []
                    available = nil
                } else { dismiss() }
            } label: {
                Label(adding ? L("Back", "Назад") : L("Cancel", "Отмена"),
                      systemImage: adding ? "chevron.backward" : "xmark")
                    .labelStyle(.iconOnly)
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                if !items.isEmpty {
                    Button {
                        selection = selection.count == items.count ? [] : IndexSet(integersIn: items.indices)
                    } label: {
                        if selection.count == items.count {
                            Label(L("Deselect all", "Снять выделение"), systemImage: "circle")
                        } else {
                            Label(L("Select all", "Выбрать все"), systemImage: "checkmark.circle")
                        }
                    }
                }
                if custom && !adding {
                    if selection.isEmpty {
                        Button(action: openAvailable) {
                            Label(L("Add items", "Добавить объекты"), systemImage: "plus")
                        }
                        Button {
                            title = album.title
                            rename = true
                        } label: {
                            Label(L("Rename", "Переименовать"), systemImage: "pencil")
                        }
                        Button(role: .destructive) { deleting = true } label: {
                            Label(L("Delete album", "Удалить альбом"), systemImage: "trash")
                        }
                    } else {
                        Button(role: .destructive) { removing = true } label: {
                            Label(L("Remove from album", "Убрать из альбома"), systemImage: "minus.circle")
                        }
                    }
                }
            } label: { Image(systemName: "ellipsis") }
                .accessibilityLabel(L("Selection and album actions", "Выделение и действия с альбомом"))
                .disabled(adding && items.isEmpty)
        }
    }

    private var actionBar: some View {
        VStack(spacing: 10) {
            if selection.isEmpty {
                Text(L("Tap items or swipe across a row to select.",
                       "Коснитесь объекта или проведите пальцем по ряду."))
                    .foregroundStyle(.secondary).font(.footnote)
                    .multilineTextAlignment(.center)
                if custom && !adding {
                    Button(L("Add items", "Добавить объекты"), action: openAvailable)
                        .font(.headline).frame(minHeight: 44)
                }
            } else if adding {
                Button {
                    save(.add(album.id), selectedItems)
                } label: {
                    Text(L("Add to this album", "Добавить в этот альбом"))
                }.buttonStyle(SourceButtonStyle())
            } else {
                HStack(spacing: 12) {
                    if personal.ready {
                        Button {
                            destination = AlbumBatch(items: selectedItems)
                        } label: {
                            Text(L("Add to album", "В альбом"))
                        }.buttonStyle(SourceButtonStyle())
                    }
                    if canImport {
                        Button {
                            requestImport(selectedItems)
                        } label: {
                            Text(L("Save to Photos", "В «Фото»"))
                        }
                        .buttonStyle(SourceButtonStyle(primary: !personal.ready))
                        .accessibilityLabel(L("Import selected items to Photos", "Импортировать выбранное в «Фото»"))
                    }
                    if custom {
                        Button { removing = true } label: {
                            Image(systemName: "minus.circle").font(.title2)
                                .frame(minWidth: 44, minHeight: 44)
                        }
                        .accessibilityLabel(L("Remove from album", "Убрать из альбома"))
                    }
                }
            }
        }
        .padding(.horizontal, Style.page)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity)
        .background(.bar)
    }

    private func openAvailable() {
        let members = Set(album.items.map(\.id))
        selection = []
        let others = personal.allItems.filter { !members.contains($0.id) }
        available = oldestFirst ? Array(others.reversed()) : others
    }

    private func save(_ change: CollectionBook.Change, _ members: [MediaItem] = []) {
        Task { @MainActor in
            do {
                try await personal.save(change, selected: members)
                dismiss()
            } catch { issue = collectionIssueMessage(error) }
        }
    }
}

private struct AlbumDestination: View {
    @ObservedObject var personal: PersonalAlbums
    let batch: [MediaItem]
    let finish: () -> Void
    @State private var name = ""
    @State private var issue: String?
    @FocusState private var editingName: Bool

    var body: some View {
        let hints = personal.sourceSuggestions(batch)
        let existing = Set(personal.albums.map { CollectionBook.folded($0.title) })
        let quick = CollectionNames.quick.filter { !existing.contains(CollectionBook.folded($0)) }
        return List {
            Section {
                TextField(L("Album name", "Название альбома"), text: $name)
                    .textInputAutocapitalization(.sentences)
                    .submitLabel(.done)
                    .focused($editingName)
                    .onSubmit { editingName = false }
                if !quick.isEmpty {
                    Menu {
                        ForEach(quick, id: \.self) { label in
                            Button { name = label } label: { Text(verbatim: label) }
                        }
                    } label: {
                        Label(L("Choose a name", "Выбрать название"), systemImage: "text.badge.plus")
                    }
                }
                Button { save(.create(name)) } label: {
                    Label(L("Create and add", "Создать и добавить"), systemImage: "plus.circle")
                        .font(.headline)
                }.disabled(CollectionBook.clean(name).isEmpty)
            } header: {
                Text(L("New album", "Новый альбом"))
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L("Albums stay on this device for the current source. Originals are unchanged.",
                           "Альбомы хранятся на этом устройстве для выбранного источника. Оригиналы не изменятся."))
                    if !hints.isEmpty {
                        Text(L("Also in source albums · ", "Есть в альбомах источника · ") +
                             hints.joined(separator: ", "))
                    }
                }
            }

            if !personal.albums.isEmpty {
                Section(L("Personal albums", "Личные альбомы")) {
                    ForEach(personal.albums) { target in
                        destination(target)
                    }
                }
            }
        }
        .navigationTitle(L("Add to album", "Добавить в альбом"))
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .toolbar {
            if personal.saving {
                ToolbarItem(placement: .topBarTrailing) { ProgressView() }
            }
        }
        .collectionIssue($issue)
    }

    private func destination(_ album: Album) -> some View {
        let members = Set(album.items.map(\.id))
        let included = batch.allSatisfy { members.contains($0.id) }
        return Button {
            save(.add(album.id))
        } label: {
            HStack(spacing: 12) {
                if let cover = album.items.first {
                    Cover(item: cover).id(cover.id)
                        .frame(width: 54, height: 54)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                } else {
                    Image(systemName: "rectangle.stack")
                        .frame(width: 54, height: 54)
                        .background(Style.quiet, in: RoundedRectangle(cornerRadius: 12))
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: album.title).font(.headline).lineLimit(2)
                    Text(included ? L("Already added", "Уже добавлено") : album.items.count.formatted())
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: included ? "checkmark" : "plus").foregroundStyle(.secondary)
            }
        }
        .disabled(included)
    }

    private func save(_ change: CollectionBook.Change) {
        editingName = false
        Task { @MainActor in
            do {
                try await personal.save(change, selected: batch)
                finish()
            } catch { issue = collectionIssueMessage(error) }
        }
    }
}

private extension View {
    func collectionIssue(_ issue: Binding<String?>) -> some View {
        alert(L("Couldn’t save changes", "Не удалось сохранить изменения"),
              isPresented: Binding(get: { issue.wrappedValue != nil },
                                   set: { if !$0 { issue.wrappedValue = nil } })) {
            Button(L("OK", "Хорошо"), role: .cancel) { issue.wrappedValue = nil }
        } message: {
            Text(issue.wrappedValue ?? "")
        }
    }
}

private func collectionIssueMessage(_ error: Error) -> String {
    switch error as? CollectionBook.Problem {
    case .invalidName:
        return L("Use 1–64 characters and avoid slashes.",
                 "Введите от 1 до 64 символов без косых черт.")
    case .duplicate:
        return L("An album already uses that name.", "Альбом с таким названием уже есть.")
    case .missing, .outdated:
        return L("The source changed. Close the picker and refresh the source.",
                 "Источник изменился. Закройте выбор и обновите источник.")
    default:
        return L("Check free space and try again.", "Проверьте свободное место и повторите попытку.")
    }
}
