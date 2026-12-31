import CryptoKit
import Foundation
import SwiftUI

/// Process-local writer for the optional "Haven't seen in a while" collection.
/// Hashing and all protected-file access stay off the UI thread.
actor ViewingHistory {
    static let shared = ViewingHistory()
    static let preference = "saveLocalViewingDates"
    private var book: ViewingLog?
    private var pending: Task<Void, Never>?
    private var dirty = false
    private(set) var revision: UInt64 = 0
    private var enabled: Bool { UserDefaults.standard.object(forKey: Self.preference) as? Bool ?? true }

    private func location() throws -> URL {
        let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: true)
        var folder = root.appendingPathComponent("ViewingDates", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        return folder.appendingPathComponent("dates-v1.plist")
    }

    private static func digest(_ id: String) -> Data {
        Data(SHA256.hash(data: Data(("albums/view/v1/" + id).utf8)))
    }

    private func load() throws {
        if book != nil { return }
        let file = try location()
        do { book = try PropertyListDecoder().decode(ViewingLog.self, from: Data(contentsOf: file)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { book = ViewingLog() }
    }

    func visibleDates(for items: [MediaItem], at date: Date) throws -> [String: Date] {
        guard enabled else { return [:] }
        try load()
        return try book?.visibleDates(items, at: date, key: Self.digest) ?? [:]
    }

    func record(_ id: String, at date: Date) {
        guard enabled else { return }
        do { try load() } catch { return } // Never replace an unreadable protected file.
        book?.record(Self.digest(id), at: date)
        revision &+= 1
        dirty = true
        guard pending == nil else { return }
        pending = Task {
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            flush()
        }
    }

    func flush() {
        pending?.cancel()
        pending = nil
        guard dirty, let book else { return }
        do {
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            try encoder.encode(book).write(to: location(), options: [.atomic, .completeFileProtection])
            dirty = false
        } catch {
            // Leave the last valid file alone and retry on the next save.
        }
    }

    func erase() throws {
        let url = try location()
        do { try FileManager.default.removeItem(at: url) }
        catch let error as CocoaError where error.code == .fileNoSuchFile { }
        pending?.cancel()
        pending = nil
        book = ViewingLog()
        revision &+= 1
        dirty = false
    }
}

struct HistoryOptions: View {
    @AppStorage(ViewingHistory.preference) private var enabled = true
    @State private var confirmation = false
    @State private var busy = false
    @State private var failure = false
    var changed: () -> Void

    var body: some View {
        Section {
            Toggle(L("Remember viewing dates", "Запоминать даты просмотров"), isOn: $enabled)
                .onChange(of: enabled) { _, _ in changed() }
            Button(L("Clear viewing history", "Очистить историю просмотров"), role: .destructive) {
                confirmation = true
            }
            .confirmationDialog(L("Clear viewing history?", "Очистить историю просмотров?"),
                                isPresented: $confirmation, titleVisibility: .visible) {
                Button(L("Clear history", "Очистить историю"), role: .destructive) {
                    busy = true
                    Task {
                        defer { busy = false }
                        do {
                            try await ViewingHistory.shared.erase()
                            changed()
                        } catch { failure = true }
                    }
                }
                Button(L("Cancel", "Отмена"), role: .cancel) {}
            } message: {
                Text(L("Photos, albums and import records will stay in place.",
                       "Фото, альбомы и история импорта сохранятся."))
            }
            .alert(L("Could not clear history. Try again.", "Не удалось очистить историю. Повторите попытку."),
                   isPresented: $failure) { Button(L("OK", "Хорошо")) {} }
        } header: {
            Text(L("Memories", "Воспоминания"))
        } footer: {
            Text(L("Albums keeps the last full-screen view date on this device to rediscover older photos. Turning this off pauses recording and hides that collection.",
                   "Дата последнего полноэкранного просмотра хранится на устройстве и помогает найти давно забытые кадры. При отключении запись останавливается, а подборка скрывается."))
        }.disabled(busy)
    }
}
