import SwiftUI

/// The enclosing search tab owns navigation. Keep the query when a person
/// inspects a result and returns, but never show a previous source's results.
struct ArchiveSearchScreen: View {
    let index: ArchiveSearch
    let openResult: (Album) -> Void

    private struct Request: Equatable {
        let source: UUID
        let text: String
    }

    @State private var query = ""
    @State private var answer: (request: Request, hits: ArchiveSearch.Matches)?
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        let request = Request(source: index.id, text: query.trimmingCharacters(in: .whitespacesAndNewlines))
        Group {
            if index.count == 0 {
                ContentUnavailableView(L("No photos or videos", "Нет фотографий и видео"),
                                       systemImage: "photo.on.rectangle")
            } else if request.text.isEmpty {
                suggestions
            } else if let answer, answer.request == request {
                if answer.hits.isEmpty {
                    ContentUnavailableView.search(text: request.text)
                } else {
                    results(answer.hits).id(request.text)
                }
            } else {
                SearchProgress()
            }
        }
        .navigationTitle(L("Search", "Поиск"))
        .searchable(text: $query, prompt: Text(index.hasFiles
            ? L("Date, album or file name", "Дата, альбом или имя файла")
            : L("Date, album or media type", "Дата, альбом или тип медиа")))
        .task(id: request) {
            guard request != answer?.request else { return }
            answer = nil
            guard !request.text.isEmpty, index.count > 0 else { return }
            do {
                try await Task.sleep(for: .milliseconds(150))
                let hits = try await index.search(request.text)
                try Task.checkCancellation()
                answer = (request, hits)
            } catch is CancellationError {
                return
            } catch {
                answer = nil
            }
        }
    }

    private var suggestions: some View {
        let years = index.suggestions.filter { $0.text.first?.isNumber == true }
        let kinds = index.suggestions.filter { $0.text.first?.isNumber != true }
        return List {
            if !years.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 8) {
                        ForEach(years) { year in
                            Button { query = year.text } label: {
                                VStack(alignment: .leading, spacing: 7) {
                                    if let item = index.yearCovers[year.text] {
                                        Cover(item: item)
                                            .id(item.id)
                                            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                                    }
                                    Text(verbatim: year.text).font(.headline.monospacedDigit())
                                        .lineLimit(1).minimumScaleFactor(0.8)
                                }
                                .frame(width: textSize.isAccessibilitySize ? 164 : 108)
                            }
                            .buttonStyle(CoverButtonStyle())
                            .accessibilityLabel(L("Search year ", "Найти за ") + year.text)
                        }
                    }
                    .padding(.horizontal, Style.page)
                }
                .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 10, trailing: 0))
                .listRowSeparator(.hidden)
            }
            if !kinds.isEmpty {
                Section {
                    ForEach(kinds) { shortcut in
                        Button {
                            query = shortcut.text
                        } label: {
                            HStack(spacing: Style.gap) {
                                Image(systemName: shortcut.symbol)
                                    .frame(width: 28).foregroundStyle(Style.accent)
                                Text(verbatim: shortcut.text).foregroundStyle(.primary)
                                Spacer(minLength: 6)
                                Image(systemName: "arrow.up.left").font(.footnote.bold())
                                    .foregroundStyle(.secondary)
                            }
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(shortcut.text)
                        .accessibilityHint(L("Sets the search text", "Подставляет текст в поиск"))
                    }
                } header: {
                    sectionHeading(L("Suggestions", "Подсказки"))
                } footer: {
                    if index.hasFiles {
                        Text(L("Folder search uses file dates, which may differ from capture dates.",
                               "Поиск по папке использует даты файлов. Они могут отличаться от дат съёмки."))
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            albumRows(index.albums)
        }
        .listStyle(.plain)
        .scrollDismissesKeyboard(.interactively)
    }

    private func results(_ hits: ArchiveSearch.Matches) -> some View {
        List {
            if let media = hits.media {
                Button { openResult(media) } label: {
                    VStack(alignment: .leading, spacing: Style.gap) {
                        HStack {
                            sectionHeading(L("Results", "Результаты"))
                            Spacer(minLength: 8)
                            Text(verbatim: media.items.count.formatted())
                                .font(.body.monospacedDigit()).foregroundStyle(.secondary)
                            arrow
                        }
                        // The preview and heading are one disclosure. Activating
                        // the group opens every match with normal album controls.
                        HStack(spacing: 2) {
                            ForEach(Array(media.items.prefix(textSize.isAccessibilitySize ? 2 : 3))) { item in
                                Cover(item: item).id(item.id).frame(maxWidth: .infinity)
                            }
                        }
                        .frame(maxWidth: media.items.count == 1 ? 200 : .infinity, alignment: .leading)
                        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                    }
                    .contentShape(Rectangle())
                    .padding(.vertical, 6)
                }
                .buttonStyle(CoverButtonStyle())
                .listRowSeparator(.hidden)
                .accessibilityLabel(L("Open all results", "Открыть все результаты"))
                .accessibilityValue(media.items.count.formatted())
                .accessibilityIdentifier("search.results")
            }
            albumRows(hits.albums)
        }
        .listStyle(.plain)
        .scrollDismissesKeyboard(.interactively)
    }

    @ViewBuilder private func albumRows(_ albums: [Album]) -> some View {
        if !albums.isEmpty {
            Section {
                ForEach(albums) { album in
                    Button { openResult(album) } label: {
                        HStack(spacing: Style.gap) {
                            if let item = album.items.first {
                                Cover(item: item)
                                    .id(item.id)
                                    .frame(width: 54, height: 54)
                                    .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                            }
                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: album.title).font(.headline)
                                    .lineLimit(textSize.isAccessibilitySize ? nil : 2).truncationMode(.middle)
                                Text(verbatim: album.items.count.formatted())
                                    .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 4)
                            arrow
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .combine)
                }
            } header: {
                sectionHeading(L("Albums", "Альбомы"))
            }
        }
    }

    private func sectionHeading(_ label: String) -> some View {
        Text(label).font(.title2.bold()).foregroundStyle(.primary)
            .textCase(nil).accessibilityAddTraits(.isHeader)
    }

    private var arrow: some View {
        Image(systemName: "chevron.forward").font(.footnote.bold())
            .foregroundStyle(.secondary).accessibilityHidden(true)
    }
}

private struct SearchProgress: View {
    @State private var visible = false
    var body: some View {
        Color.clear.overlay {
            if visible { ProgressView(L("Searching…", "Ищем…")) }
        }
        .task {
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            visible = true
        }
    }
}
