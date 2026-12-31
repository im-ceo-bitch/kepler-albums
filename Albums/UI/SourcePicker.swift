import SwiftUI
import UniformTypeIdentifiers
import Photos
import PhotosUI

struct FolderPicker: UIViewControllerRepresentable {
    let complete: (URL?) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(complete) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = false
        return picker
    }
    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let complete: (URL?) -> Void
        init(_ complete: @escaping (URL?) -> Void) { self.complete = complete }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            complete(urls.first)
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { complete(nil) }
    }
}

struct LimitedAccessButton: UIViewControllerRepresentable {
    let changed: () -> Void
    func makeUIViewController(context: Context) -> LimitedController {
        let controller = LimitedController()
        controller.changed = changed
        return controller
    }
    func updateUIViewController(_ controller: LimitedController, context: Context) {
        controller.changed = changed
    }

    final class LimitedController: UIViewController {
        var changed: (() -> Void)?
        override func loadView() {
            var config = UIButton.Configuration.plain()
            config.title = L("Manage selected photos", "Изменить выбор фото")
            config.baseForegroundColor = .label
            let button = UIButton(configuration: config)
            button.contentHorizontalAlignment = .leading
            button.addTarget(self, action: #selector(manage), for: .touchUpInside)
            view = button
        }
        @objc private func manage() {
            PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: self) { [weak self] _ in
                DispatchQueue.main.async { self?.changed?() }
            }
        }
    }
}

struct SourceSheet: View {
    enum Action { case photos, folder, reopen, refresh, forget }
    @ObservedObject var store: LibraryStore
    var historyChanged: () -> Void = {}
    let select: (Action) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var forget = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if store.restricted {
                        Button {
                            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                        } label: { Label(L("Photos access in Settings", "Доступ к «Фото» в настройках"), systemImage: "gear") }
                    } else {
                        Button { select(.photos) } label: {
                            row(L("Photos library", "Медиатека «Фото»"), "photo.on.rectangle", store.choice == .photos)
                        }
                    }
                    if store.limited {
                        LimitedAccessButton { if store.choice == .photos { store.refresh() } }
                            .frame(minHeight: 48)
                    }
                    if store.hasBookmark || store.choice == .folder {
                        Button { select(.reopen) } label: {
                            row(store.choice == .folder ? store.name : L("Last folder", "Последняя папка"),
                                "folder", store.choice == .folder)
                        }.disabled(!store.hasBookmark)
                    }
                    Button { select(.folder) } label: {
                        Label(L("Choose a folder", "Выбрать папку"), systemImage: "folder.badge.plus")
                    }
                } footer: {
                    Text(L("Open a folder in Files to browse it separately. Originals stay in place.",
                           "Выбранная папка открывается отдельно от «Фото». Оригиналы остаются на месте."))
                }
                Section {
                    Button { select(.refresh) } label: {
                        Label(L("Refresh", "Обновить"), systemImage: "arrow.clockwise")
                    }
                    if store.hasBookmark || store.choice == .folder {
                        Button(role: .destructive) { forget = true } label: {
                            Label(L("Forget folder", "Забыть папку"), systemImage: "folder.badge.minus")
                        }
                    }
                } footer: {
                    Text(L("Photos uses locally available previews. Files uses file dates. A Live Photo in Files can appear as two separate items.",
                           "В «Фото» используются доступные на устройстве миниатюры. В папке учитываются даты файлов. Live Photo там может отображаться как два отдельных объекта."))
                }
                HistoryOptions(changed: historyChanged)
            }
            .tint(.primary)
            .navigationTitle(L("Source", "Источник"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button(L("Done", "Готово")) { dismiss() } }
            }
            .confirmationDialog(L("Forget this folder?", "Забыть эту папку?"), isPresented: $forget,
                                titleVisibility: .visible) {
                Button(L("Forget folder", "Забыть папку"), role: .destructive) { select(.forget) }
                Button(L("Cancel", "Отмена"), role: .cancel) {}
            } message: {
                Text(L("Only the shortcut will be removed. All files stay in place.",
                       "Будет удалена только ссылка на папку. Все файлы останутся на месте."))
            }
        }
    }

    private func row(_ name: String, _ icon: String, _ selected: Bool) -> some View {
        HStack {
            Label(name, systemImage: icon)
            Spacer()
            if selected { Image(systemName: "checkmark").font(.body.bold()).foregroundStyle(Style.accent) }
        }.contentShape(Rectangle())
    }
}
