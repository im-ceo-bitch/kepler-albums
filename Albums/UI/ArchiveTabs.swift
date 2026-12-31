import SwiftUI
import UIKit

enum ArchiveTab: Hashable { case library, albums, memories, search }

/// This shell owns the short selection animation. Its children are already
/// constructed snapshots so ticking the symbol never triggers an index build.
private struct NativeBar<Library: View, Albums: View, Memories: View, Search: View>: View {
    @Binding var selection: ArchiveTab
    let library: Library
    let albums: Albums
    let memories: Memories
    let search: Search
    @Environment(\.scenePhase) private var scene
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var frame = FlowerMotion.frameCount

    private var active: Bool { selection == .memories && !reduced && scene == .active }
    private var icon: Image {
        let selected = FlowerTabArtwork.frame(reduced ? FlowerMotion.frameCount : frame)
        return selection == .memories ? Image(uiImage: selected).renderingMode(.original) :
            Image(uiImage: FlowerTabArtwork.template).renderingMode(.template)
    }

    var body: some View {
        TabView(selection: $selection) {
            Tab(L("Library", "Медиатека"), systemImage: "photo.on.rectangle", value: ArchiveTab.library) {
                library
            }
            Tab(L("Albums", "Альбомы"), systemImage: "rectangle.stack", value: ArchiveTab.albums) {
                albums
            }
            Tab(value: ArchiveTab.memories) {
                memories
            } label: {
                Label { Text(L("Memories", "Воспоминания")) } icon: { icon }
            }
            Tab(value: ArchiveTab.search, role: .search) { search }
        }
        .tabBarMinimizeBehavior(.onScrollDown)
        .tint(Style.accent)
        .sensoryFeedback(.selection, trigger: selection) { _, destination in destination == .memories }
        .task(id: selection) {
            guard active else { frame = FlowerMotion.frameCount; return }
            let start = CACurrentMediaTime()
            while !Task.isCancelled, active {
                let next = FlowerMotion.frame(elapsed: CACurrentMediaTime() - start)
                frame = next
                if next == FlowerMotion.frameCount { return }
                do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
            }
            if !Task.isCancelled { frame = FlowerMotion.frameCount }
        }
        .onChange(of: active) { _, allowed in
            if !allowed { frame = FlowerMotion.frameCount }
        }
    }
}

private struct DiscoveryDay: Equatable {
    let start: Date
    let zone: TimeZone
    var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = zone
        return value
    }
    init(now: Date = Date()) {
        var value = Calendar(identifier: .gregorian)
        zone = TimeZone.current
        value.timeZone = zone
        start = value.startOfDay(for: now)
    }
}

private struct IndexRefresh: Equatable {
    let day: DiscoveryDay
    let revision: UUID
}

private struct SearchRefresh: Equatable {
    let source: IndexRefresh
    let collections: UUID?
}

/// Use the cooperative executor for metadata grouping. No image or AV decoding
/// takes place here, and no work is scheduled for inaccessible sources.
private enum DiscoveryBuilder {
    static func timeline(_ items: [MediaItem], day: DiscoveryDay) async -> TimelineIndex {
        TimelineIndex(items: items, calendar: day.calendar)
    }
    static func search(_ items: [MediaItem], albums: [Album], day: DiscoveryDay) async -> ArchiveSearch {
        ArchiveSearch(items: items, albums: albums, now: Date(), calendar: day.calendar)
    }
    static func memories(_ items: [MediaItem], day: DiscoveryDay) async -> MemoryIndex {
        let now = Date()
        return MemoryIndex(items: items, viewed: [:], now: now, calendar: day.calendar)
    }
}

/// Navigation survives ordinary edits. A permission boundary discards this tree.
struct ArchiveTabs<Dashboard: View>: View {
    @ObservedObject var store: LibraryStore
    @ObservedObject var personal: PersonalAlbums
    @Binding var selection: ArchiveTab
    let catalog: Catalog
    let personalReady: Bool
    let dashboard: Dashboard

    @State private var day = DiscoveryDay()
    @State private var libraryPath: [String] = []
    @State private var memoryPath: [String] = []
    @State private var searchPath: [String] = []
    @State private var timeline: TimelineIndex?
    @State private var memories: MemoryIndex?
    @State private var search: ArchiveSearch?
    @State private var searchResult: Album?
    @State private var pulse = 0
    @State private var timelineFor: IndexRefresh?
    @State private var searchFor: SearchRefresh?
    @State private var memoriesFor: IndexRefresh?
    @Environment(\.scenePhase) private var scene

    private var all: [MediaItem] { catalog.automatic.first?.items ?? [] }
    private var named: [Album] { personalReady ? personal.albums : [] }
    private var refresh: IndexRefresh {
        IndexRefresh(day: day, revision: store.revision)
    }
    private var searchRefresh: SearchRefresh {
        SearchRefresh(source: refresh, collections: personalReady ? personal.revision : nil)
    }

    var body: some View {
        NativeBar(selection: $selection, library: libraryRoot, albums: albumRoot,
                  memories: memoriesRoot, search: searchRoot)
            .onChange(of: selection) { _, next in
                if next == .memories { pulse &+= 1 }
            }
            .onChange(of: searchPath) { _, path in
                if path.isEmpty { searchResult = nil }
            }
            .onChange(of: scene) { _, phase in
                if phase == .active { refreshDay() }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
                refreshDay()
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                releaseHiddenIndexes()
            }
            // The album dashboard can open without indexing three other tabs.
            // Switching away cancels unfinished work. Completed indexes survive
            // tab switches until their inputs change or iOS requests memory.
            .task(id: selection == .library ? refresh : nil) { await prepareTimeline() }
            .task(id: selection == .memories ? refresh : nil) { await prepareMemories() }
            .task(id: selection == .search ? searchRefresh : nil) { await prepareSearch() }
            .onChange(of: personal.revision) { _, _ in
                if personal.ready, let current = searchPath.last, current.hasPrefix("source/personal/"),
                   personal.album(id: current) == nil { searchPath.removeAll() }
            }
    }

    private func releaseHiddenIndexes() {
        if selection != .library && libraryPath.isEmpty { timeline = nil; timelineFor = nil }
        if selection != .memories && memoryPath.isEmpty { memories = nil; memoriesFor = nil }
        if selection != .search && searchPath.isEmpty { search = nil; searchFor = nil }
    }

    private func prepareTimeline() async {
        let expected = refresh
        guard selection == .library, timelineFor != expected else { return }
        let snapshot = await DiscoveryBuilder.timeline(all, day: expected.day)
        guard !Task.isCancelled, expected == refresh, selection == .library else { return }
        if let id = libraryPath.last, snapshot.period(id: id) == nil { libraryPath.removeAll() }
        timeline = snapshot
        timelineFor = expected
    }

    private func prepareMemories() async {
        let expected = refresh
        guard selection == .memories, memoriesFor != expected else { return }
        let snapshot = await DiscoveryBuilder.memories(all, day: expected.day)
        guard !Task.isCancelled, expected == refresh, selection == .memories else { return }
        if let id = memoryPath.last, !snapshot.albums.contains(where: { $0.id == id }) {
            memoryPath.removeAll()
        }
        memories = snapshot
        memoriesFor = expected
    }

    private func prepareSearch() async {
        let expected = searchRefresh
        guard selection == .search, searchFor != expected else { return }
        let groups = catalog.automatic + catalog.named + named
        let snapshot = await DiscoveryBuilder.search(all, albums: groups, day: expected.source.day)
        guard !Task.isCancelled, selection == .search, expected == searchRefresh else { return }
        if let previous = searchResult, searchPath.last == previous.id {
            // Re-evaluate the original query against the new authorized catalog.
            // Keep the navigation identity stable while the result set changes.
            var replacement: Album?
            if previous.id.hasPrefix("source/search/") {
                if let hits = try? await snapshot.search(previous.title), let media = hits.media {
                    replacement = Album(SourceAlbum(id: String(previous.id.dropFirst("source/".count)),
                                                    name: previous.title, items: media.items))
                }
            } else {
                replacement = snapshot.albums.first { $0.id == previous.id }
            }
            guard !Task.isCancelled, selection == .search, expected == searchRefresh else { return }
            if searchPath.last == previous.id {
                if let replacement { searchResult = replacement }
                else { searchPath.removeAll() }
            }
        }
        search = snapshot
        searchFor = expected
    }

    private func refreshDay() {
        let next = DiscoveryDay()
        guard next != day else { return }
        day = next
        if !libraryPath.isEmpty, timeline?.period(id: libraryPath.last) != nil {
            libraryPath.removeAll()
        }
    }

    private var albumRoot: some View {
        NavigationStack(path: $store.path) {
            dashboard.navigationDestination(for: String.self) { id in
                detail(catalog.album(id: id) ?? named.first { $0.id == id })
            }
        }
    }

    private var libraryRoot: some View {
        NavigationStack(path: $libraryPath) {
            Group {
                if let timeline {
                    TimelineScreen(index: timeline, personal: personal,
                                   openPeriod: { libraryPath.append($0) })
                } else { loading }
            }
            .toolbar {
                if store.limited {
                    ToolbarItem(placement: .topBarLeading) { LibraryAccessButton() }
                }
            }
            .navigationDestination(for: String.self) { id in detail(timeline?.album(id: id)) }
        }
    }

    private var memoriesRoot: some View {
        NavigationStack(path: $memoryPath) {
            Group {
                if let memories { MemoriesScreen(index: memories, pulse: pulse) }
                else { loading }
            }
            .navigationDestination(for: String.self) { id in detail(memories?.albums.first { $0.id == id }) }
        }
    }

    private var searchRoot: some View {
        NavigationStack(path: $searchPath) {
            Group {
                if let search {
                    ArchiveSearchScreen(index: search) { album in
                        guard searchPath.isEmpty else { return }
                        searchResult = album
                        searchPath.append(album.id)
                    }
                } else { loading }
            }
            .navigationDestination(for: String.self) { id in
                if id.hasPrefix("source/personal/") { detail(personal.album(id: id)) }
                else { detail(searchResult?.id == id ? searchResult : nil) }
            }
        }
    }

    private var loading: some View {
        ProgressView(L("Preparing…", "Подготовка…")).controlSize(.large)
    }

    @ViewBuilder private func detail(_ album: Album?) -> some View {
        if let album {
            AlbumScreen(album: album, personal: personal)
                .toolbar(.hidden, for: .tabBar)
        } else {
            ContentUnavailableView(L("Album unavailable", "Альбом недоступен"), systemImage: "rectangle.stack")
        }
    }
}
