import SwiftUI

struct ImportSheet: View {
    let items: [MediaItem]
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene
    @Environment(\.openURL) private var openURL
    @StateObject private var session = ImportSession()
    @State private var confirming = false

    var body: some View {
        NavigationStack {
            List {
                if session.busy || batchSucceeded {
                    ImportFlower(completed: batchSucceeded)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 0, trailing: 0))
                }
                switch session.phase {
                case .idle:
                    introduction
                    notice
                    checkButton
                case .reading, .writing:
                    status
                case .review:
                    if let plan = session.plan { review(plan) }
                case .finished:
                    if let report = session.result {
                        summary(report)
                        notice
                        if report.stop != nil || !report.problems.isEmpty { checkButton }
                    }
                }
            }
            .navigationTitle(L("Import to Photos", "Импорт в «Фото»"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(session.phase == .finished ? L("Done", "Готово") : L("Close", "Закрыть")) { dismiss() }
                        .disabled(session.busy)
                }
            }
        }
        .interactiveDismissDisabled(session.busy)
        .onChange(of: scene) { _, state in
            if state == .background {
                confirming = false
                session.didEnterBackground()
            }
        }
        .onDisappear { session.pause() }
    }

    private var batchSucceeded: Bool {
        guard session.phase == .finished, let report = session.result,
              let plan = session.plan else { return false }
        return report.stop == nil && report.saved > 0 && report.problems.isEmpty &&
            plan.holds.isEmpty && report.saved == plan.units.count
    }

    private var introduction: some View {
        Section {
            LabeledContent(L("Selected files", "Выбрано файлов"), value: items.count.formatted())
        } header: {
            Label(L("From Files", "Из «Файлов»"), systemImage: "folder")
        } footer: {
            Text(L("Albums will check for copies and Live Photo pairs before you decide what to save. Keep the app open during the check.",
                   "Проверим повторы и пары Live Photo. Вы решите, сохранять ли файлы, после проверки. Пока она идёт, оставьте приложение открытым."))
        }
    }

    private var checkButton: some View {
        Section {
            Button { session.check(items) } label: {
                Label(L("Check files", "Проверить файлы"), systemImage: "doc.text.magnifyingglass")
            }.accessibilityIdentifier("import.check")
        } footer: {
            Text(L("Photos access is used to compare available originals. Nothing is added during this step.",
                   "Доступ к «Фото» нужен для сравнения с доступными оригиналами. При проверке ничего не добавляется."))
        }
    }

    @ViewBuilder private var notice: some View {
        if let issue = session.issue {
            Section {
                Text(issue.description)
                if issue == .access {
                    Button(L("Open Settings", "Открыть настройки")) {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }
                }
            }
        }
    }

    private var status: some View {
        Section {
            switch session.progress {
            case .reading(let n, let count):
                meter(L("Reading originals", "Чтение оригиналов"), n, count)
            case .checking(let n, let count):
                meter(L("Checking Photos", "Проверка в «Фото»"), n, count)
            case .saving(let n, let count):
                meter(L("Saving to Photos", "Сохранение в «Фото»"), n, count)
            case nil:
                HStack(spacing: 14) {
                    Text(L("Preparing…", "Подготовка…"))
                }
            }
            Button(session.stopping ? L("Stopping…", "Останавливаем…") : L("Pause", "Приостановить")) {
                session.pause()
            }.disabled(session.stopping)
        } footer: {
            Text(L("Keep Albums open. A save already in progress may finish after pausing. Check again to continue.",
                   "Оставьте «Альбомы» открытыми. Уже начатая запись может завершиться после паузы. Для продолжения повторите проверку."))
        }
    }

    private func meter(_ title: String, _ n: Int, _ total: Int) -> some View {
        ProgressView(value: Double(n), total: Double(max(1, total))) {
            Text(title).font(.headline)
        } currentValueLabel: {
            Text(verbatim: n.formatted() + " / " + total.formatted()).monospacedDigit()
        }.padding(.vertical, 8).tint(Style.accent)
    }

    @ViewBuilder private func review(_ plan: ImportPlan) -> some View {
        Section {
            let count = plan.units.count
            LabeledContent(L("Still photos", "Фотографии"), value: (count - plan.liveCount - plan.videoCount).formatted())
            LabeledContent("Live Photos", value: plan.liveCount.formatted())
            LabeledContent(L("Videos", "Видео"), value: plan.videoCount.formatted())
            if !plan.units.isEmpty {
                NavigationLink {
                    List(plan.units) { unit in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: unit.primary.name).lineLimit(2).truncationMode(.middle)
                            if let paired = unit.pairedVideo {
                                Text(verbatim: paired.name).foregroundStyle(.secondary)
                            }
                            Text(bytes(unit.bytes)).font(.footnote).foregroundStyle(.secondary)
                        }
                    }.navigationTitle(L("Ready to save", "К сохранению"))
                } label: {
                    LabeledContent(L("Total items", "Всего объектов"), value: count.formatted())
                }
            }
        } header: {
            Text(L("Ready to save", "К сохранению"))
        } footer: {
            if plan.liveCount > 0 {
                Text(L("Each verified pair is saved as one Live Photo.",
                       "Каждая подтверждённая пара сохраняется как один объект Live Photo."))
            }
        }
        held(plan.holds, title: L("Skipped files", "Пропущено файлов"))
        if !plan.units.isEmpty {
            Section {
                LabeledContent(L("Originals", "Оригиналы"), value: bytes(plan.bytes))
                LabeledContent(L("Available on iPhone", "Доступно на iPhone"),
                               value: session.available.map(bytes) ?? "—")
            } footer: {
                if !session.canSave {
                    Text(ImportStop.space.description + " " +
                         L("Allow another 512 MiB or select fewer files.", "Нужен запас 512 МиБ. Можно выбрать меньше файлов."))
                }
            }
            Section {
                if plan.limited {
                    Label(L("Limited access. Only selected items in Photos were checked.",
                            "Частичный доступ. Проверены только разрешённые объекты в «Фото»."),
                          systemImage: "exclamationmark.triangle")
                }
                Text(L("Only accessible originals with the same filename are compared by content. Renamed or hidden copies may be missed.",
                       "Сверяем содержимое доступных оригиналов с именами из выбора. Переименованные и скрытые копии могут остаться незамеченными."))
                    .font(.subheadline).foregroundStyle(.secondary)
                Button { confirming = true } label: {
                    Label(L("Save to Photos", "Сохранить в «Фото»"), systemImage: "square.and.arrow.down")
                }
                .disabled(!session.canSave)
                .accessibilityIdentifier("import.review.save")
                .confirmationDialog(L("Add items to Photos?", "Добавить объекты в «Фото»?"),
                                    isPresented: $confirming, titleVisibility: .visible) {
                    Button(L("Save", "Сохранить") + " · " + plan.units.count.formatted()) { session.save() }
                    Button(L("Cancel", "Отмена"), role: .cancel) {}
                } message: {
                    Text(safety)
                }
                if !session.canSave {
                    Button(L("Check again", "Проверить ещё раз")) { session.check(items) }
                }
            } footer: { Text(safety) }
        } else {
            Section { Text(L("No new items ready to save.", "Новых объектов для сохранения нет.")) }
        }
    }

    private var safety: String {
        L("Originals stay in Files. If iCloud Photos is on, iOS can sync the new copies to iCloud and your other devices.",
          "Оригиналы останутся в «Файлах». Если включено «Фото iCloud», iOS может отправить копии в iCloud и на другие устройства.")
    }

    @ViewBuilder private func summary(_ result: WriteReport) -> some View {
        Section {
            LabeledContent(L("Added to Photos", "Добавлено в «Фото»"), value: result.saved.formatted())
            if let plan = session.plan, result.attempted < plan.units.count {
                LabeledContent(L("Remaining", "Осталось"), value: (plan.units.count - result.attempted).formatted())
            }
        } footer: {
            Text(L("Original files are unchanged.", "Исходные файлы остались на месте."))
        }
        held(result.problems, title: L("Save issues", "Проблемы при записи"))
        if let plan = session.plan {
            held(plan.holds, title: L("Skipped during review", "Пропущено при проверке"))
        }
    }

    @ViewBuilder private func held(_ files: [ImportHold], title: String) -> some View {
        if !files.isEmpty {
            Section {
                NavigationLink {
                    List(files) { file in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: file.name).lineLimit(2).truncationMode(.middle)
                            Text(file.reason.title).font(.footnote).foregroundStyle(.secondary)
                        }
                    }.navigationTitle(title)
                } label: {
                    LabeledContent(title, value: files.count.formatted())
                }
            }
        }
    }

    private func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }
}
